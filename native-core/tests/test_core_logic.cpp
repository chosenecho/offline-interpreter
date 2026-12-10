#include <cassert>
#include <cmath>
#include <cstring>
#include <iostream>
#include <memory>
#include <string>
#include <vector>

#include "offline_ai/core_session.h"
#include "offline_ai/sentence_committer.h"
#include "offline_ai/speaker_clusterer.h"
#include "offline_ai/text_processing.h"
#include "offline_ai/transcript_assembler.h"
#include "offline_ai/utf8_utils.h"
#include "offline_ai/vad_endpoint.h"

using namespace offline_ai;

namespace {

SpeakerExtractOut mock_campp_extract(const float* samples, size_t n) {
    double mean = 0.0;
    for (size_t i = 0; i < n; ++i) mean += samples[i];
    if (n > 0) mean /= static_cast<double>(n);
    std::vector<float> emb = (mean >= 0.0) ? std::vector<float>{1.0f, 0.0f, 0.0f, 0.0f}
                                           : std::vector<float>{0.0f, 1.0f, 0.0f, 0.0f};
    return {emb, static_cast<float>(n) / 16000.0f, false, true};
}

void test_self_multi_anchor_and_gray_zone() {
    const auto sens = SensitivityConfig::from_id("STANDARD");
    const std::vector<float> zh_anchor = {1, 0, 0, 0};
    const std::vector<float> en_anchor = {0, 1, 0, 0};
    const std::vector<float> probe_en = {0.1f, 0.99f, 0, 0};

    const auto max_sim = SelfVoiceMatcher::max_anchor_similarity(probe_en, {zh_anchor, en_anchor});
    assert(max_sim.has_value() && *max_sim > 0.95f);

    const auto dec_self = RoutingPolicy::decide_from_fields("en", "zh", 2.4f, max_sim, true, sens);
    assert(dec_self.role == SpeakerRole::Self);
    assert(!dec_self.should_translate);

    const auto gray_self = RoutingPolicy::decide_from_fields("zh", "zh", 2.0f, 0.46f, true, sens);
    assert(gray_self.role == SpeakerRole::Self);
    assert(!gray_self.should_translate);

    const auto gray_other = RoutingPolicy::decide_from_fields("en", "zh", 2.0f, 0.46f, true, sens);
    assert(gray_other.role == SpeakerRole::Other);
    assert(gray_other.should_translate);
    std::cout << "[PASS] test_self_multi_anchor_and_gray_zone\n";
}

void test_speaker_clusterer_fast_gating_and_ahc_merge() {
    SpeakerClusterer tracker(6, 1.2f, 0.58f, 0.44f);
    const std::vector<float> emb_a = {1, 0, 0, 0, 0, 0, 0, 0};
    const std::vector<float> emb_b = {0, 1, 0, 0, 0, 0, 0, 0};
    const std::vector<float> emb_c = {0, 0, 1, 0, 0, 0, 0, 0};

    assert(tracker.assign_other_speaker(1, emb_a, 2.2f, 0.0f, false).speaker_id == "A");
    assert(tracker.assign_other_speaker(2, emb_c, 0.6f, 0.0f, true).speaker_id == "A");
    assert(tracker.speaker_count() == 1);
    assert(tracker.assign_other_speaker(3, emb_c, 2.5f, 0.45f, false).speaker_id == "A");
    assert(tracker.speaker_count() == 1);
    assert(tracker.assign_other_speaker(4, emb_b, 2.2f, 0.0f, false).speaker_id == "B");
    assert(tracker.speaker_count() == 2);

    // Cosine 0.52 (< 0.58 matchThreshold, < 0.68 AHC) stays distinct A and B
    SpeakerClusterer distinct(6, 1.2f, 0.58f, 0.44f);
    distinct.assign_other_speaker(20, {1, 0, 0, 0}, 2.2f, 0.0f, false);
    const auto d_res = distinct.assign_other_speaker(
        21, {0.52f, std::sqrt(1.0f - 0.52f * 0.52f), 0, 0}, 2.2f, 0.0f, false
    );
    assert(d_res.speaker_id == "B");
    assert(distinct.speaker_count() == 2);

    assert(tracker.rename_speaker("A", "Alex"));
    assert(tracker.display_name_for("A") == "Alex");

    const auto snap = tracker.snapshot();
    assert(tracker.merge_speakers("B", "A"));
    assert(tracker.speaker_count() == 1);

    tracker.restore(snap);
    assert(tracker.speaker_count() == 2);
    assert(tracker.display_name_for("A") == "Alex");

    // Slow-track AHC merge when cosine >= 0.68
    SpeakerClusterer tracker_ahc(6, 1.2f, 0.78f, 0.44f);
    tracker_ahc.assign_other_speaker(10, {1.0f, 0, 0, 0}, 2.5f, 0.0f, false);
    const auto split_res = tracker_ahc.assign_other_speaker(
        11, {0.68f, std::sqrt(1.0f - 0.68f * 0.68f), 0, 0}, 2.5f, 0.0f, false
    );
    assert(split_res.revisions.size() == 1);
    assert(split_res.speaker_id == "A");
    assert(tracker_ahc.speaker_count() == 1);

    // Ghost speaker C guard when k=2 (best=0.55 vs sec=0.35, margin 0.20 >= 0.15)
    SpeakerClusterer ghost_guard(6, 1.4f, 0.56f, 0.45f);
    ghost_guard.assign_other_speaker(1, {1, 0, 0, 0}, 2.5f, 0, false);
    ghost_guard.assign_other_speaker(2, {0, 1, 0, 0}, 2.5f, 0, false);
    const std::vector<float> excited_a = {0.55f, 0.35f, std::sqrt(1.0f - 0.55f * 0.55f - 0.35f * 0.35f), 0};
    const auto g_out = ghost_guard.assign_other_speaker(3, excited_a, 2.0f, 0, false);
    assert(g_out.speaker_id == "A");
    assert(ghost_guard.speaker_count() == 2);
    std::cout << "[PASS] test_speaker_clusterer_fast_gating_and_ahc_merge\n";
}

void test_same_speaker_continuation_and_hymt_prompt() {
    SubtitleCard unclosed;
    unclosed.id = 1;
    unclosed.role = SpeakerRole::Other;
    unclosed.original_text = "我觉得这个方案其实";
    unclosed.speaker_id = "A";

    SubtitleCard closed;
    closed.id = 2;
    closed.role = SpeakerRole::Other;
    closed.original_text = "我觉得这个方案可以。";
    closed.speaker_id = "A";

    assert(TranscriptAssembler::should_merge_with_previous(&unclosed, SpeakerRole::Other, "A", 600));
    assert(!TranscriptAssembler::should_merge_with_previous(&unclosed, SpeakerRole::Other, "B", 600));
    assert(!TranscriptAssembler::should_merge_with_previous(&unclosed, SpeakerRole::Other, "A", 1500));
    assert(!TranscriptAssembler::should_merge_with_previous(&closed, SpeakerRole::Other, "A", 400));

    const std::string p1 = HyMtPromptBuilder::build_direct_prompt("Hello world.", "zh");
    const std::string p2 = HyMtPromptBuilder::build_direct_prompt("I agree with him.", "zh");
    const std::string p_fr = HyMtPromptBuilder::build_direct_prompt("Hello world.", "fr");
    const std::string expected_prefix = "将以下文本翻译为中文，注意只需要输出翻译后的结果，不要额外解释：";
    assert(utf8::starts_with(p1, expected_prefix));
    assert(p1.find("参考上面的信息") == std::string::npos);
    assert(utf8::starts_with(p2, expected_prefix));
    assert(p2.find("Hello world.") == std::string::npos);
    assert(utf8::starts_with(p_fr, "将以下文本翻译为法语"));

    assert(HyMtPromptBuilder::has_echoed_prompt("仅作语境，勿译：Hello"));
    assert(HyMtPromptBuilder::has_echoed_prompt("仅做语境：Hello"));
    assert(HyMtPromptBuilder::has_echoed_prompt("参考上面的信息，把下面的文本翻译成中文"));
    assert(HyMtPromptBuilder::sanitize_output("[说话人 B]：我同意他的看法。") == "我同意他的看法。");
    assert(HyMtPromptBuilder::sanitize_output("前文译文\n待翻译文本：我也同意。") == "我也同意。");
    assert(HyMtPromptBuilder::sanitize_output("译文：我也同意。") == "我也同意。");

    const std::string screenshot_leak =
        "但哈佛大学刚刚发布了一项关于职场中人工智能的新研究，作为一名人工智能工程师，我真的感到震惊。\n\n"
        "待翻译文本:\n我把我能找到的所有内容都浓缩进了这个视频里。所以我想看看人工智能是如何让工作变慢的。";
    assert(HyMtPromptBuilder::has_echoed_prompt(screenshot_leak));
    assert(HyMtPromptBuilder::sanitize_output(screenshot_leak) ==
           "我把我能找到的所有内容都浓缩进了这个视频里。所以我想看看人工智能是如何让工作变慢的。");
    std::cout << "[PASS] test_same_speaker_continuation_and_hymt_prompt\n";
}

void test_text_lid_clause_splitter_and_normalizer() {
    assert(detect_text_language("你好，今天开会吗？", "auto") == "zh");
    assert(detect_text_language("今天下午三点开会", "auto") == "zh");
    assert(detect_text_language("Hello everyone, let us begin.", "auto") == "en");
    assert(detect_text_language("Nvidia sales records in May", "auto") == "en");
    assert(detect_text_language("おはようございます", "auto") == "ja");
    assert(detect_text_language("안녕하세요 반갑습니다", "auto") == "ko");
    assert(detect_text_language("Hello", "ja") == "ja");
    assert(normalize_source_lang_lock("FR") == "fr");
    assert(normalize_source_lang_lock("DE") == "de");
    assert(normalize_source_lang_lock("unknown") == "auto");
    assert(TranscriptAssembler::join_original_text("put them on the.", "sell list") == "put them on the. sell list");
    assert(TranscriptAssembler::join_original_text("今天下午", "三点开会") == "今天下午三点开会");

    const auto clauses = ClauseSplitter::split_for_streaming(
        "大家好，欢迎来到今天的鸿蒙原生架构评审会议。我们先看一下端侧延迟数据。"
    );
    assert(clauses.size() == 2);
    assert(ClauseSplitter::split_for_streaming("苹果、香蕉、橘子，还有西瓜、葡萄。").size() == 1);
    assert(ClauseSplitter::find_ready_clause_end("苹果、香蕉、橘子，很好吃", 0, "zh") == -1);
    assert(ClauseSplitter::find_ready_clause_end("你好世界，今天天气不错。", 0, "zh") > 0);

    // Decimal & thousands guards
    assert(ClauseSplitter::split_for_streaming("英伟达这个季度营收增长了1.6亿美元，超出预期。").size() == 1);
    assert(ClauseSplitter::split_for_streaming("Revenue grew by 1.6 billion dollars this quarter.").size() == 1);
    assert(ClauseSplitter::find_ready_clause_end("英伟达这个季度营收增长了1.", 0, "zh") == -1);
    assert(ClauseSplitter::find_ready_clause_end("英伟达这个季度营收增长了1.6亿", 0, "zh") == -1);

    assert(TextNormalizer::normalize("营收增长了1.6亿美元。", "zh") == "营收增长了一点六亿美元。");
    assert(TextNormalizer::normalize("增长3.5%，共计1,600万。", "zh") == "增长百分之三点五，共计1600万。");
    assert(TextNormalizer::normalize("提升到12.05倍", "zh") == "提升到十二点零五倍");
    assert(TextNormalizer::read_integer_zh("10005") == "一万零五");
    assert(TextNormalizer::read_integer_zh("1005") == "一千零五");
    assert(TextNormalizer::read_integer_zh("100000000") == "一亿");
    assert(TextNormalizer::read_number_zh("0.75") == "零点七五");
    assert(TextNormalizer::normalize("Revenue was $1,600,000.", "en") == "Revenue was $1600000.");

    // Qwen3 TTS supported language flags
    assert(is_qwen3_tts_supported_lang("zh"));
    assert(is_qwen3_tts_supported_lang("en"));
    assert(is_qwen3_tts_supported_lang("ja"));
    assert(is_qwen3_tts_supported_lang("ko"));
    assert(is_qwen3_tts_supported_lang("it"));
    assert(!is_qwen3_tts_supported_lang("th"));
    assert(!is_qwen3_tts_supported_lang("vi"));

    // Qwen3 ASR language mapping & model LID routing
    assert(map_qwen3_language_to_code("Chinese") == "zh");
    assert(map_qwen3_language_to_code(" english ") == "en");
    assert(map_qwen3_language_to_code("Japanese") == "ja");
    assert(map_qwen3_language_to_code("Korean") == "ko");
    assert(map_qwen3_language_to_code("Cantonese") == "yue");
    assert(map_qwen3_language_to_code("French") == "fr");
    assert(map_qwen3_language_to_code("German") == "de");
    assert(map_qwen3_language_to_code("Spanish") == "es");
    assert(map_qwen3_language_to_code("Russian") == "ru");
    assert(map_qwen3_language_to_code("Portuguese") == "pt");
    assert(map_qwen3_language_to_code("Italian") == "it");
    assert(map_qwen3_language_to_code("Thai") == "th");
    assert(map_qwen3_language_to_code("Vietnamese") == "vi");
    assert(map_qwen3_language_to_code("").empty());
    assert(map_qwen3_language_to_code("Klingon").empty());

    const auto sens = SensitivityConfig::from_id("STANDARD");
    // Tentative 'en' never vetoes translation
    const auto tent_dec = RoutingPolicy::decide("en", LanguageBasis::Tentative, 2.0f, 0.22f, "en", true, sens);
    assert(tent_dec.role == SpeakerRole::Other && tent_dec.should_translate);
    // Model-reported LID is trusted
    const auto same_lang_other = RoutingPolicy::decide("en", LanguageBasis::Model, 2.0f, 0.20f, "en", true, sens);
    assert(same_lang_other.role == SpeakerRole::Other && !same_lang_other.should_translate);
    const auto diff_lang_other = RoutingPolicy::decide("en", LanguageBasis::Model, 2.0f, 0.20f, "zh", true, sens);
    assert(diff_lang_other.role == SpeakerRole::Other && diff_lang_other.should_translate);
    const auto fallback_self = RoutingPolicy::decide("en", LanguageBasis::Model, 2.0f, 0.20f, "en", false, sens);
    assert(fallback_self.role == SpeakerRole::Self && !fallback_self.should_translate);
    std::cout << "[PASS] test_text_lid_clause_splitter_and_normalizer\n";
}

void test_vad_endpoint_and_pcm_wav_decode() {
    const std::vector<float> voice(3200, 0.2f);
    const std::vector<float> silence(3200, 0.0f);

    // 1. Streaming endpoint lossless invariant
    VadEndpoint ep;
    size_t streamed = 0;
    bool started = false;
    bool ended = false;
    size_t end_len = 0;

    auto feed = [&](const std::vector<float>& f) {
        const auto t = ep.accept_endpoint_frame(f.data(), f.size(), false);
        if (t.started) {
            started = true;
            streamed += t.pre_roll_audio.size();
        }
        if (!t.live_frame.empty()) streamed += t.live_frame.size();
        if (t.ended) {
            ended = true;
            end_len = t.end_audio.size();
        }
    };
    feed(silence);
    for (int i = 0; i < 4; ++i) feed(voice);
    for (int i = 0; i < 6; ++i) feed(silence);
    assert(started && ended);
    assert(streamed == end_len);

    // 2. Pause tail drain
    ep.accept_endpoint_frame(voice.data(), voice.size(), false);
    ep.accept_endpoint_frame(voice.data(), voice.size(), false);
    const auto tail = ep.drain_pause_tail();
    assert(tail.size() >= 6400);

    // 3. 10s watchdog trailing pause valley split avoids mid-speech chop
    VadEndpoint wd;
    WatchdogTickResult max_tick;
    for (int i = 0; i < 40; ++i) wd.accept_watchdog_frame(voice.data(), voice.size(), false);
    wd.accept_watchdog_frame(silence.data(), silence.size(), false);
    wd.accept_watchdog_frame(silence.data(), silence.size(), false);
    for (int i = 0; i < 10; ++i) {
        const auto t = wd.accept_watchdog_frame(voice.data(), voice.size(), false);
        if (!t.flush_audio.empty()) {
            max_tick = t;
            break;
        }
    }
    assert(!max_tick.flush_audio.empty());
    assert(max_tick.flush_cause == "maxLength");
    assert(max_tick.flush_audio.size() < 160000);

    // 4. Raw PCM16LE & 44-byte WAV decode
    int16_t raw_i16[4] = {16384, -16384, 0, 32767};
    std::vector<float> decoded;
    assert(VadEndpoint::decode_pcm_or_wav(reinterpret_cast<const uint8_t*>(raw_i16), sizeof(raw_i16), decoded));
    assert(decoded.size() == 4);
    assert(std::abs(decoded[0] - 0.5f) < 0.001f);
    assert(std::abs(decoded[1] + 0.5f) < 0.001f);

    uint8_t wav[48] = {};
    std::memcpy(wav + 0, "RIFF", 4);
    std::memcpy(wav + 8, "WAVE", 4);
    std::memcpy(wav + 12, "fmt ", 4);
    uint32_t fmt_sz = 16;
    std::memcpy(wav + 16, &fmt_sz, 4);
    std::memcpy(wav + 36, "data", 4);
    uint32_t data_sz = 4;
    std::memcpy(wav + 40, &data_sz, 4);
    int16_t s0 = 16384;
    int16_t s1 = -8192;
    std::memcpy(wav + 44, &s0, 2);
    std::memcpy(wav + 46, &s1, 2);
    assert(VadEndpoint::decode_pcm_or_wav(wav, sizeof(wav), decoded));
    assert(decoded.size() == 2);
    assert(std::abs(decoded[0] - 0.5f) < 0.001f);
    assert(std::abs(decoded[1] + 0.25f) < 0.001f);
    std::cout << "[PASS] test_vad_endpoint_and_pcm_wav_decode\n";
}

void test_campp_sliding_window_and_sentence_split() {
    SpeakerClusterer clusterer;

    // 1. Pure single speaker stays 1 turn
    SpeakerSegmentSlice pure_seg;
    pure_seg.segment_id = 10;
    pure_seg.start_ms = 0;
    pure_seg.end_ms = 6000;
    pure_seg.samples.assign(96000, 0.2f);
    pure_seg.cause = "silence";
    const auto pure_out = SpeakerSwitchAnalyzer::split_by_speaker_change(true, clusterer, pure_seg, mock_campp_extract);
    assert(pure_out.size() == 1);
    assert(pure_out[0].segment_id == 10);

    // 2. Glued A (3.0s) + 120ms valley + B (3.0s) splits near 3.0s
    std::vector<float> glued(96000, 0.0f);
    std::fill(glued.begin(), glued.begin() + 47000, 0.2f);
    std::fill(glued.begin() + 49000, glued.end(), -0.2f);
    SpeakerSegmentSlice glued_seg;
    glued_seg.segment_id = 11;
    glued_seg.start_ms = 1000;
    glued_seg.end_ms = 7000;
    glued_seg.samples = glued;
    glued_seg.cause = "maxLength";
    const auto split_out = SpeakerSwitchAnalyzer::split_by_speaker_change(true, clusterer, glued_seg, mock_campp_extract);
    assert(split_out.size() == 2);
    assert(split_out[0].segment_id == 11);
    assert(split_out[0].cause == "speakerSwitch");
    assert(split_out[1].cause == "maxLength");
    assert(split_out[0].samples.size() + split_out[1].samples.size() == glued.size());
    assert(std::abs(static_cast<int64_t>(split_out[0].samples.size()) - 48000) <= 6400);

    // 3. Mid-stream probe
    assert(SpeakerSwitchAnalyzer::probe_mid_stream_speaker_switch(true, clusterer, pure_seg.samples.data(), pure_seg.samples.size(), mock_campp_extract) == 0);
    const size_t probe_cut = SpeakerSwitchAnalyzer::probe_mid_stream_speaker_switch(true, clusterer, glued.data(), glued.size(), mock_campp_extract);
    assert(probe_cut > 0 && std::abs(static_cast<int64_t>(probe_cut) - 48000) <= 6400);

    // 4. Sentence-boundary card split guard
    clusterer.assign_other_speaker(1, {1, 0, 0, 0}, 2.0f, 0.0f, false, true);
    SpeakerAnalysis short_b{1, {0, 1, 0, 0}, std::nullopt, 0.8f, 0.0f, false, 10};
    // 0.8s < 0.85s with only 1 cluster -> must NOT split
    assert(!SpeakerSwitchAnalyzer::should_split_sentence_card(true, clusterer, "A", short_b));
    SpeakerAnalysis long_a{1, {1, 0, 0, 0}, std::nullopt, 2.0f, 0.0f, false, 10};
    assert(!SpeakerSwitchAnalyzer::should_split_sentence_card(true, clusterer, "A", long_a));
    SpeakerAnalysis long_b{1, {0, 1, 0, 0}, std::nullopt, 2.0f, 0.0f, false, 10};
    assert(SpeakerSwitchAnalyzer::should_split_sentence_card(true, clusterer, "A", long_b));
    std::cout << "[PASS] test_campp_sliding_window_and_sentence_split\n";
}

void test_sentence_committer_guards_and_soft_reset() {
    // 1. Dangling / chunk-end synthetic period guard
    SentenceCommitter c(1);
    assert(c.on_partial("I believe every model company does distillation, whether it's.", 3.0).committed.empty());
    assert(c.on_partial("I believe every model company does distillation, whether it's.", 3.8).committed.empty());

    // 2. Full multi-sentence streaming flow with Dr., Mister., 3.5, U.S., commas
    SentenceCommitter c1(10);
    assert(c1.on_partial("Harvard just released a new study on artificial intelligence in the workplace. According to", 4.5).committed.empty());
    const auto u1 = c1.on_partial(
        "Harvard just released a new study on artificial intelligence in the workplace. According to Dr. Smith, productivity dropped by 3.5",
        5.8
    );
    assert(u1.committed.size() == 1);
    assert(u1.committed[0].text == "Harvard just released a new study on artificial intelligence in the workplace.");
    assert(std::abs(u1.committed[0].start_sec - 0.0) < 0.01);
    assert(std::abs(u1.committed[0].end_sec - 4.5) < 0.01);
    assert(utf8::starts_with(u1.uncommitted_text, "According to Dr. Smith"));

    assert(c1.on_partial(
        "Harvard just released a new study on artificial intelligence in the workplace. According to Dr. Smith and Mister. Peter, productivity dropped by 3.5 percent across the U.S. market, and teams saw slower review cycles",
        9.2
    ).committed.empty());

    assert(c1.on_partial(
        "Harvard just released a new study on artificial intelligence in the workplace. According to Dr. Smith and Mister. Peter, productivity dropped by 3.5 percent across the U.S. market. So we checked",
        11.0
    ).committed.empty());

    const auto u4 = c1.on_partial(
        "Harvard just released a new study on artificial intelligence in the workplace. According to Dr. Smith and Mister. Peter, productivity dropped by 3.5 percent across the U.S. market. So we checked the data closely.",
        12.0
    );
    assert(u4.committed.size() == 1);
    assert(u4.committed[0].text == "According to Dr. Smith and Mister. Peter, productivity dropped by 3.5 percent across the U.S. market.");
    assert(std::abs(u4.committed[0].start_sec - 4.5) < 0.01);
    assert(std::abs(u4.committed[0].end_sec - 11.0) < 0.01);

    const auto uf = c1.flush_final(
        "Harvard just released a new study on artificial intelligence in the workplace.  According to Dr. Smith and Mister. Peter, productivity dropped by 3.5 percent across the U.S. market. So we checked the data closely.",
        13.5
    );
    assert(uf.committed.size() == 1);
    assert(uf.committed[0].text == "So we checked the data closely.");
    assert(std::abs(uf.committed[0].end_sec - 13.5) < 0.01);

    // 3. Multi-sentence catchup proportional timestamps
    SentenceCommitter c_batch(11);
    c_batch.on_partial("First full sentence here. Second longer sentence in the batch. Third", 9.0);
    const auto b_out = c_batch.on_partial("First full sentence here. Second longer sentence in the batch. Third sentence starts", 10.0);
    assert(b_out.committed.size() == 2);
    assert((b_out.committed[0].end_sec - b_out.committed[0].start_sec) > 2.5);
    assert((b_out.committed[1].end_sec - b_out.committed[1].start_sec) > 3.0);

    // 4. Min-length guard & Chinese sentence commit
    SentenceCommitter c2(2);
    c2.on_partial("Perfect. Let us run the benchmark now. Next", 2.0);
    const auto m2 = c2.on_partial("Perfect. Let us run the benchmark now. Next step", 3.0);
    assert(m2.committed.size() == 1);
    assert(m2.committed[0].text == "Perfect. Let us run the benchmark now.");

    SentenceCommitter c_zh(3);
    c_zh.on_partial("今天天气真不错。我们出去", 2.0);
    const auto m_zh = c_zh.on_partial("今天天气真不错。我们出去散步吧。", 3.2);
    assert(m_zh.committed.size() == 1);
    assert(m_zh.committed[0].text == "今天天气真不错。");

    // 5. P3 soft reset hint, rebase, English & Chinese echo stripping
    SentenceCommitter comm(99);
    comm.on_partial("We built the fastest AI computer in the", 8.0);
    comm.on_partial("We built the fastest AI computer in the world. Now let me", 9.4);
    const auto sr1 = comm.on_partial("We built the fastest AI computer in the world. Now let me explain why.", 10.6);
    assert(sr1.committed.size() == 1 && sr1.committed[0].sentence_idx == 0);
    const auto hint = comm.get_soft_reset_hint();
    assert(hint.est_boundary_sec < 9.4 && hint.est_boundary_sec >= 8.0);
    assert(hint.min_search_sec <= hint.est_boundary_sec && hint.max_search_sec >= hint.est_boundary_sec);

    comm.rebase_after_soft_reset(8.5, sr1.committed[0].text);
    assert(comm.soft_reset_count() == 1);
    assert(std::abs(comm.base_time_sec() - 8.5) < 0.001);
    assert(comm.committed_text().empty());
    assert(comm.extract_live_preview_tail("the world. Now let") == "Now let");

    const auto r1 = comm.on_partial("the world. Now let me explain why. Next", 2.2);
    assert(r1.committed.empty());
    assert(r1.uncommitted_text == "Now let me explain why. Next");

    const auto r2 = comm.on_partial("the world. Now let me explain why. Next we scale.", 3.4);
    assert(r2.committed.size() == 1);
    assert(r2.committed[0].sentence_idx == 1);
    assert(r2.committed[0].text == "Now let me explain why.");
    assert(std::abs(r2.committed[0].start_sec - 8.5) < 0.01);
    assert(std::abs(r2.committed[0].end_sec - 10.7) < 0.01);
    assert(comm.native_committed_prefix() == "the world. Now let me explain why.");
    assert(comm.extract_live_preview_tail("the world. Now let me explain why. Next we scale") == "Next we scale");

    const auto rf = comm.flush_final("the world. Now let me explain why. Next we scale up fast.", 13.0);
    assert(rf.committed.size() == 1);
    assert(rf.committed[0].sentence_idx == 2);
    assert(rf.committed[0].text == "Next we scale up fast.");
    assert(std::abs(rf.committed[0].end_sec - 13.0) < 0.01);

    SentenceCommitter zh_comm(100);
    zh_comm.rebase_after_soft_reset(9.0, "我们研发了全球最快的芯片。");
    assert(zh_comm.extract_live_preview_tail("芯片。接下来介绍架构") == "接下来介绍架构");
    const auto zhf = zh_comm.flush_final("芯片。接下来介绍端侧架构。", 12.0);
    assert(zhf.committed.size() == 1);
    assert(zhf.committed[0].text == "接下来介绍端侧架构。");
    std::cout << "[PASS] test_sentence_committer_guards_and_soft_reset\n";
}

void test_transcript_assembler_hold_live_and_sentences() {
    // 1. Hold + merge + speaker switch flush + pause tail
    TranscriptAssembler a(500);
    CommitTurnParams p1;
    p1.item_id = 1; p1.text = "put them on the"; p1.lang = "en"; p1.asr_ms = 120;
    p1.role = SpeakerRole::Other; p1.should_translate = true; p1.speaker_id = "A";
    p1.capture_serial = 1; p1.turn_dur_ms = 1200; p1.turn_captured_at_ms = 10000; p1.speaker_ms = 30;
    const auto c1 = a.commit_turn(p1);
    assert(!c1.emitted.has_value() && !c1.flushed_held.has_value());

    CommitTurnParams p2 = p1;
    p2.item_id = 2; p2.text = "sell list in June."; p2.asr_ms = 140;
    p2.turn_dur_ms = 1000; p2.turn_captured_at_ms = 11200; p2.speaker_ms = 25;
    const auto c2 = a.commit_turn(p2);
    assert(c2.emitted.has_value());
    assert(c2.emitted->text == "put them on the sell list in June.");
    assert(c2.emitted->asr_ms == 260);
    assert(a.subtitles().size() == 1);

    CommitTurnParams p3 = p1;
    p3.item_id = 3; p3.text = "We investigated"; p3.turn_dur_ms = 900; p3.turn_captured_at_ms = 13000;
    assert(!a.commit_turn(p3).emitted.has_value());

    CommitTurnParams p4 = p1;
    p4.item_id = 4; p4.text = "Yes sir."; p4.speaker_id = "B"; p4.turn_dur_ms = 700; p4.turn_captured_at_ms = 13900;
    const auto c4 = a.commit_turn(p4);
    assert(c4.flushed_held.has_value() && c4.flushed_held->text == "We investigated");
    assert(c4.emitted.has_value() && c4.emitted->text == "Yes sir.");

    CommitTurnParams p5 = p4;
    p5.item_id = 5; p5.text = "Tail fragment"; p5.turn_captured_at_ms = 17000; p5.pause_tail = true;
    assert(a.commit_turn(p5).emitted.has_value());

    // 2. Live partial & sentence-level assembler + card split + SELF card
    TranscriptAssembler s(0);
    const int64_t card1 = s.allocate_record_id();
    assert(s.upsert_live_tail(card1, "Harvard released", "en", 1000, true));
    assert(s.subtitles().size() == 1 && s.subtitles()[0].unstable_tail == "Harvard released");

    CommitSentenceParams sp0;
    sp0.card_id = card1; sp0.role = SpeakerRole::Other; sp0.speaker_id = "A"; sp0.lang = "en";
    sp0.sentence_text = "Harvard released a new study."; sp0.sentence_idx = 0; sp0.start_sec = 0; sp0.end_sec = 2.5;
    sp0.should_translate = true; sp0.captured_at_ms = 2500; sp0.asr_ms = 180; sp0.speaker_ms = 35;
    sp0.remaining_tail = "It was surprising"; sp0.is_final_turn_end = false;
    const auto r0 = s.commit_sentence_to_card(sp0);
    assert(r0.utterance.has_value());
    assert(s.subtitles()[0].sentences.size() == 1);
    assert(s.subtitles()[0].sentences[0].state == "translating");
    assert(s.subtitles()[0].unstable_tail == "It was surprising");

    TranslationChunk tc;
    tc.utterance_id = r0.utterance->utterance_id;
    tc.record_id = card1;
    tc.sentence_idx = 0;
    tc.text = "哈佛发布了一项新研究。";
    tc.final = true;
    tc.translate_ms = 850;
    assert(s.apply_translation_chunk(tc, 3400));
    assert(s.subtitles()[0].sentences[0].state == "done");
    assert(s.subtitles()[0].translated_text.value_or("") == "哈佛发布了一项新研究。");

    const int64_t card2 = s.allocate_record_id();
    CommitSentenceParams sp1 = sp0;
    sp1.card_id = card2; sp1.is_new_card = true; sp1.prev_card_id = card1; sp1.speaker_id = "B";
    sp1.sentence_text = "Thanks for sharing that update."; sp1.sentence_idx = 1;
    sp1.remaining_tail = ""; sp1.is_final_turn_end = true;
    assert(s.commit_sentence_to_card(sp1).utterance.has_value());
    assert(s.subtitles().size() == 2);
    assert(!s.subtitles()[0].is_streaming_asr && s.subtitles()[0].unstable_tail.empty());
    assert(s.subtitles()[1].speaker_id == "B");

    const int64_t self_id = s.allocate_record_id();
    CommitSentenceParams sp_self = sp1;
    sp_self.card_id = self_id; sp_self.prev_card_id = card2; sp_self.role = SpeakerRole::Self;
    sp_self.speaker_id = ""; sp_self.lang = "zh"; sp_self.sentence_text = "好的，我明白了。";
    sp_self.should_translate = false; sp_self.sentence_idx = 2;
    assert(!s.commit_sentence_to_card(sp_self).utterance.has_value());
    assert(s.subtitles().size() == 3 && s.subtitles()[2].role == SpeakerRole::Self);

    // 3. MaxLength continuation merge vs silence new paragraph
    SubtitleCard prev_max;
    prev_max.id = 20; prev_max.role = SpeakerRole::Other; prev_max.speaker_id = "spk_a";
    prev_max.original_text = "We have deep expertise across the entire spectrum.";
    assert(TranscriptAssembler::should_merge_with_previous(&prev_max, SpeakerRole::Other, "spk_a", 50, "maxLength", "Of technology and business that we need."));
    assert(!TranscriptAssembler::should_merge_with_previous(&prev_max, SpeakerRole::Other, "spk_a", 50, "silence", "Of course we should start a new topic."));
    std::cout << "[PASS] test_transcript_assembler_hold_live_and_sentences\n";
}

void test_core_session_state_undo_and_json() {
    InferenceScheduler sched;
    CoreSession session(nullptr, nullptr, &sched);
    std::vector<SessionEvent> events;
    session.set_event_callback([&](const SessionEvent& ev) {
        events.push_back(ev);
    });

    SubtitleCard c;
    c.id = 1;
    c.role = SpeakerRole::Other;
    c.detected_lang = "en";
    c.original_text = "Hello team.";
    c.translated_text = "大家好。";
    c.speaker_id = "A";
    c.timestamp_ms = 1700000000000;
    c.sentences.push_back({0, "Hello team.", "大家好。", "done", "A", 0.0, 1.5, 1});

    SpeakerProfile sp{"A", "说话人 A", "", 0, 1};
    session.load_session_records({c}, {sp});
    assert(session.current_subtitles().size() == 1);
    assert(session.current_speakers().size() == 1);

    assert(session.rename_speaker("A", "Alex"));
    assert(session.current_speakers()[0].display_name() == "Alex");

    const std::string sub_json = session.current_subtitles_json();
    assert(sub_json.find("\"originalText\":\"Hello team.\"") != std::string::npos);
    assert(sub_json.find("\"translatedText\":\"大家好。\"") != std::string::npos);

    assert(!session.clear_subtitles_with_undo().empty());
    assert(session.current_subtitles().empty());
    assert(session.undo_clear_subtitles());
    assert(session.current_subtitles().size() == 1);

    session.release_all();
    sched.shutdown();
    std::cout << "[PASS] test_core_session_state_undo_and_json\n";
}

}  // namespace

int main() {
    test_self_multi_anchor_and_gray_zone();
    test_speaker_clusterer_fast_gating_and_ahc_merge();
    test_same_speaker_continuation_and_hymt_prompt();
    test_text_lid_clause_splitter_and_normalizer();
    test_vad_endpoint_and_pcm_wav_decode();
    test_campp_sliding_window_and_sentence_split();
    test_sentence_committer_guards_and_soft_reset();
    test_transcript_assembler_hold_live_and_sentences();
    test_core_session_state_undo_and_json();
    std::cout << "ALL CORE-LOGIC C++17 UNIT TESTS PASSED (9/9 SUITES)\n";
    return 0;
}
