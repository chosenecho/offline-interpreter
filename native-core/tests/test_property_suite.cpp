#include <algorithm>
#include <atomic>
#include <chrono>
#include <cmath>
#include <cstdint>
#include <deque>
#include <fstream>
#include <iostream>
#include <limits>
#include <memory>
#include <mutex>
#include <set>
#include <string>
#include <thread>
#include <unordered_set>
#include <vector>

#include "offline_ai/audio_dsp.h"
#include "offline_ai/core_session.h"
#include "offline_ai/inference_scheduler.h"
#include "offline_ai/kokoro_tts_engine.h"
#include "offline_ai/llama_shared.h"
#include "offline_ai/mic_frontend.h"
#include "offline_ai/qwen3asr_engine.h"
#include "offline_ai/sentence_committer.h"
#include "offline_ai/silero_vad_engine.h"
#include "offline_ai/speaker_clusterer.h"
#include "offline_ai/text_processing.h"
#include "offline_ai/transcript_assembler.h"
#include "offline_ai/utf8_utils.h"
#include "offline_ai/vad_endpoint.h"
#include "pbt_mini.h"

using namespace offline_ai;

namespace {

bool is_valid_utf8_strict(const std::string& s) {
    size_t i = 0;
    const size_t n = s.size();
    while (i < n) {
        const unsigned char c0 = static_cast<unsigned char>(s[i]);
        if (c0 < 0x80) {
            ++i;
        } else if ((c0 & 0xE0) == 0xC0) {
            if (i + 1 >= n) return false;
            const unsigned char c1 = static_cast<unsigned char>(s[i + 1]);
            if ((c1 & 0xC0) != 0x80) return false;
            const uint32_t cp = ((static_cast<uint32_t>(c0 & 0x1F) << 6) | (c1 & 0x3F));
            if (cp < 0x80) return false;
            i += 2;
        } else if ((c0 & 0xF0) == 0xE0) {
            if (i + 2 >= n) return false;
            const unsigned char c1 = static_cast<unsigned char>(s[i + 1]);
            const unsigned char c2 = static_cast<unsigned char>(s[i + 2]);
            if ((c1 & 0xC0) != 0x80 || (c2 & 0xC0) != 0x80) return false;
            const uint32_t cp = ((static_cast<uint32_t>(c0 & 0x0F) << 12) |
                                 (static_cast<uint32_t>(c1 & 0x3F) << 6) | (c2 & 0x3F));
            if (cp < 0x800 || (cp >= 0xD800 && cp <= 0xDFFF)) return false;
            i += 3;
        } else if ((c0 & 0xF8) == 0xF0) {
            if (i + 3 >= n) return false;
            const unsigned char c1 = static_cast<unsigned char>(s[i + 1]);
            const unsigned char c2 = static_cast<unsigned char>(s[i + 2]);
            const unsigned char c3 = static_cast<unsigned char>(s[i + 3]);
            if ((c1 & 0xC0) != 0x80 || (c2 & 0xC0) != 0x80 || (c3 & 0xC0) != 0x80) return false;
            const uint32_t cp = ((static_cast<uint32_t>(c0 & 0x07) << 18) |
                                 (static_cast<uint32_t>(c1 & 0x3F) << 12) |
                                 (static_cast<uint32_t>(c2 & 0x3F) << 6) | (c3 & 0x3F));
            if (cp < 0x10000 || cp > 0x10FFFF) return false;
            i += 4;
        } else {
            return false;
        }
    }
    return true;
}

std::string normalize_alnum_lower(const std::string& s) {
    std::string out;
    for (unsigned char c : s) {
        if (std::isalnum(c)) out.push_back(static_cast<char>(std::tolower(c)));
    }
    return out;
}

// ============================================================================
// Property 1: SentenceCommitter
//   Historical bugs covered:
//   - Boundary echo after P3 soft-reset / valley split
//   - Timestamp backtrack or out-of-range [0, audio_dur]
//   - Abbreviation/decimal mid-sentence premature commit (Dr. Smith, 3.5%)
//   - Dropped trailing sentence on flush_final
// ============================================================================
void prop_sentence_committer() {
    static const std::vector<std::string> kEnSentences = {
        "Harvard just released a new study on artificial intelligence.",
        "According to Dr. Smith, productivity dropped by 3.5 percent yesterday.",
        "Wait, is there a real limit here?",
        "We discussed U.S. policy and distillation at scale!",
        "Every model company trains on 12.5 billion tokens each quarter.",
        "That engineering workflow changed completely in 2026.",
        "Let us examine the exact telemetry numbers right now.",
        "Mr. Jensen replied immediately without hesitation.",
    };
    static const std::vector<std::string> kZhSentences = {
        "\xE4\xBB\x8A\xE5\xA4\xA9\xE7\x9A\x84\xE5\x90\xAC\xE8\xAF\x81\xE4\xBC\x9A\xE8\xAE\xA8\xE8\xAE\xBA\xE4\xBA\x86\xE5\xB9\xB3\xE5\x9D\x87" "3.5%\xE7\x9A\x84\xE5\xA2\x9E\xE9\x95\xBF\xE3\x80\x82",
        "\xE8\xBF\x99\xE9\x87\x8C\xE6\x9C\x89\xE4\xBB\x80\xE4\xB9\x88\xE9\x99\x90\xE5\x88\xB6\xE5\x90\x97\xEF\xBC\x9F",
        "\xE6\x88\x91\xE4\xBB\xAC\xE5\xBF\x85\xE9\xA1\xBB\xE7\xAB\x8B\xE5\x8D\xB3\xE5\xBB\xBA\xE7\xAB\x8B\xE5\xAE\x89\xE5\x85\xA8\xE6\x8A\xA4\xE6\xA0\x8F\xEF\xBC\x81",
        "\xE7\xB3\xBB\xE7\xBB\x9F\xE5\xBB\xB6\xE8\xBF\x9F\xE7\xA8\xB3\xE5\xAE\x9A\xE5\x9C\xA8" "1.25\xE7\xA7\x92\xE4\xBB\xA5\xE5\x86\x85\xE3\x80\x82",
    };

    pbt::run_property("P1_SentenceCommitter_Monotonic_NoEcho_NoDrop", 300, [&](pbt::Rng& rng, int) {
        const bool zh = rng.coin(0.35);
        const auto& pool = zh ? kZhSentences : kEnSentences;
        const size_t n_sent = std::min(pool.size(), rng.next_size(2, 5));
        std::vector<std::string> chosen;
        std::unordered_set<size_t> used_idx;
        while (chosen.size() < n_sent) {
            const size_t idx = rng.next_size(0, pool.size() - 1);
            if (used_idx.insert(idx).second) chosen.push_back(pool[idx]);
        }

        SentenceCommitter committer(1);
        std::vector<CommittedSentence> all_committed;
        double stream_sec = 0.0;
        double total_audio_sec = 0.0;
        std::string cur_buffer;

        for (size_t s = 0; s < chosen.size(); ++s) {
            const std::string& sent = chosen[s];
            const size_t steps = rng.next_size(2, 5);
            for (size_t k = 1; k <= steps; ++k) {
                stream_sec += rng.next_double(0.35, 1.1);
                total_audio_sec = committer.base_time_sec() + stream_sec;

                // Reveal prefix aligned to valid UTF-8 boundary
                size_t cut = (sent.size() * k) / steps;
                while (cut < sent.size() && (static_cast<unsigned char>(sent[cut]) & 0xC0) == 0x80) {
                    ++cut;
                }
                std::string partial = cur_buffer + ((cur_buffer.empty() || zh) ? "" : " ") + sent.substr(0, cut);
                // Inject occasional ASR tail jitter on non-final partial steps
                if (k < steps && rng.coin(0.35)) {
                    partial += zh ? "\xE5\x95\x8A" : " uh";
                }

                const auto upd = committer.on_partial(partial, stream_sec);
                for (const auto& cs : upd.committed) {
                    PBT_CHECK_MSG(!utf8::trim(cs.text).empty(), "Committed sentence must be non-empty");
                    PBT_CHECK_MSG(cs.start_sec >= -1e-6, "start_sec negative");
                    PBT_CHECK_MSG(cs.end_sec >= cs.start_sec - 1e-6, "end_sec < start_sec");
                    PBT_CHECK_MSG(cs.end_sec <= total_audio_sec + 1e-4, "end_sec exceeds total audio");
                    if (!all_committed.empty()) {
                        PBT_CHECK_MSG(cs.sentence_idx == all_committed.back().sentence_idx + 1,
                                      "sentence_idx not strictly sequential");
                        PBT_CHECK_MSG(cs.start_sec >= all_committed.back().end_sec - 1e-4,
                                      "Timestamp backtracked across committed sentences");
                        PBT_CHECK_MSG(normalize_alnum_lower(cs.text) != normalize_alnum_lower(all_committed.back().text) ||
                                      normalize_alnum_lower(cs.text).empty(),
                                      "Adjacent boundary echo committed");
                    }
                    all_committed.push_back(cs);
                }
            }
            if (!cur_buffer.empty() && !zh) cur_buffer += " ";
            cur_buffer += sent;

            // Occasionally simulate a P3 soft-reset rebase mid-utterance with echoed tail words
            if (s + 1 < chosen.size() && committer.committed_count() > 0 && rng.coin(0.45)) {
                const std::string last_sent = all_committed.back().text;
                const double rebase_sec = total_audio_sec;
                committer.rebase_after_soft_reset(rebase_sec, last_sent);
                stream_sec = 0.25;
                total_audio_sec = committer.base_time_sec() + stream_sec;
                // Re-inject echoed tail of last committed sentence before next sentence arrives
                cur_buffer = rng.coin(0.5) ? last_sent : "";
                if (!cur_buffer.empty()) {
                    const auto echo_upd = committer.on_partial(cur_buffer, stream_sec);
                    for (const auto& cs : echo_upd.committed) {
                        PBT_CHECK_MSG(normalize_alnum_lower(cs.text) != normalize_alnum_lower(last_sent) ||
                                      normalize_alnum_lower(cs.text).empty(),
                                      "Soft-reset boundary echo leaked through");
                        all_committed.push_back(cs);
                    }
                }
            }
        }

        stream_sec += rng.next_double(0.3, 0.9);
        total_audio_sec = committer.base_time_sec() + stream_sec;
        const auto fin = committer.flush_final(cur_buffer, stream_sec);
        for (const auto& cs : fin.committed) {
            PBT_CHECK_MSG(!utf8::trim(cs.text).empty(), "Final committed sentence empty");
            PBT_CHECK_MSG(cs.start_sec >= -1e-6 && cs.end_sec >= cs.start_sec - 1e-6, "Invalid final bounds");
            PBT_CHECK_MSG(cs.end_sec <= total_audio_sec + 1e-4, "Final end_sec exceeds audio duration");
            if (!all_committed.empty()) {
                PBT_CHECK_MSG(cs.sentence_idx == all_committed.back().sentence_idx + 1, "Final idx jump");
                PBT_CHECK_MSG(cs.start_sec >= all_committed.back().end_sec - 1e-4, "Final timestamp backtrack");
            }
            all_committed.push_back(cs);
        }
        PBT_CHECK_MSG(!all_committed.empty(), "At least one sentence must commit by flush_final");
    });
}

// ============================================================================
// Property 2: ClauseSplitter & TextNormalizer
//   Historical bugs covered:
//   - ef7064d: TTS splitting decimals ("3.5%"), Chinese decimal/percent reading
//   - Invalid UTF-8 or empty clauses
// ============================================================================
void prop_clause_splitter_and_normalizer() {
    pbt::run_property("P2_ClauseSplitter_DecimalSafe_TextNormalizer", 300, [&](pbt::Rng& rng, int) {
        const int a = rng.next_int(0, 999);
        const int b = rng.next_int(0, 99);
        const std::string dec = std::to_string(a) + "." + std::to_string(b);
        const bool pct = rng.coin(0.5);
        const std::string num_tok = pct ? (dec + "%") : dec;

        const std::string sample = rng.coin(0.5)
            ? ("Productivity changed by " + num_tok + " according to Dr. Smith, and " +
               rng.mixed_utf8(4, 24) + ".")
            : ("\xE6\x95\x88\xE7\x8E\x87\xE5\x8F\x98\xE5\x8C\x96\xE4\xBA\x86" + num_tok +
               "\xEF\xBC\x8C\xE5\x8F\xA6\xE5\xA4\x96" + rng.mixed_utf8(4, 24) + "\xE3\x80\x82");

        const int min_chars = rng.next_int(2, 16);
        const auto clauses = ClauseSplitter::split_for_streaming(sample, min_chars);
        PBT_CHECK_MSG(!clauses.empty(), "Non-empty input produced 0 clauses");
        for (size_t i = 0; i < clauses.size(); ++i) {
            PBT_CHECK_MSG(!utf8::trim(clauses[i]).empty(), "Empty clause emitted");
            PBT_CHECK_MSG(is_valid_utf8_strict(clauses[i]), "Invalid UTF-8 in clause");
            if (i + 1 < clauses.size()) {
                const std::string cur = utf8::trim_end(clauses[i]);
                const std::string nxt = utf8::trim_start(clauses[i + 1]);
                const bool split_decimal =
                    cur.size() >= 2 && cur.back() == '.' &&
                    std::isdigit(static_cast<unsigned char>(cur[cur.size() - 2])) &&
                    !nxt.empty() && std::isdigit(static_cast<unsigned char>(nxt.front()));
                PBT_CHECK_MSG(!split_decimal, "Decimal was split across clauses: " + cur + " | " + nxt);
            }
        }

        const std::string norm_zh = TextNormalizer::normalize(sample, "zh");
        const std::string norm_en = TextNormalizer::normalize(sample, "en");
        PBT_CHECK_MSG(is_valid_utf8_strict(norm_zh), "norm_zh invalid UTF-8");
        PBT_CHECK_MSG(is_valid_utf8_strict(norm_en), "norm_en invalid UTF-8");
        const std::string zh_num = TextNormalizer::read_number_zh(dec);
        PBT_CHECK_MSG(!zh_num.empty() && is_valid_utf8_strict(zh_num), "read_number_zh failed for " + dec);
    });
}

// ============================================================================
// Property 3: SpeakerClusterer & SelfVoiceMatcher
//   Historical bugs covered:
//   - Short/noisy slice poisoning stable centroid
//   - Orphan speaker IDs after AHC / user merge
//   - Orthogonal speakers collapsing to 1 cluster
//   - Scale sensitivity in cosine similarity
// ============================================================================
void prop_speaker_clusterer_and_matcher() {
    pbt::run_property("P3_SpeakerClusterer_NoOrphans_CentroidPurity", 250, [&](pbt::Rng& rng, int) {
        constexpr size_t kDim = 64;
        const int max_spk = rng.next_int(2, 6);
        SpeakerClusterer clusterer(max_spk);

        // Build orthogonal basis vectors for distinct speakers
        std::vector<std::vector<float>> bases(static_cast<size_t>(max_spk), std::vector<float>(kDim, 0.0f));
        const size_t block = kDim / static_cast<size_t>(max_spk);
        for (int s = 0; s < max_spk; ++s) {
            for (size_t i = 0; i < block; ++i) {
                bases[static_cast<size_t>(s)][static_cast<size_t>(s) * block + i] =
                    rng.coin(0.5) ? 1.0f : -1.0f;
            }
            bases[static_cast<size_t>(s)] = SelfVoiceMatcher::l2_normalize(bases[static_cast<size_t>(s)]);
        }

        // Scale invariance check on SelfVoiceMatcher
        const float s1 = rng.next_float(0.05f, 20.0f);
        const float s2 = rng.next_float(0.05f, 20.0f);
        std::vector<float> v1 = bases[0];
        std::vector<float> v2 = rng.perturbed_unit_vector(bases[0], 0.12f);
        const float sim_orig = SelfVoiceMatcher::cosine_similarity(v1, v2);
        std::vector<float> sv1 = v1, sv2 = v2;
        for (float& x : sv1) x *= s1;
        for (float& x : sv2) x *= s2;
        const float sim_scaled = SelfVoiceMatcher::cosine_similarity(sv1, sv2);
        PBT_CHECK_MSG(std::fabs(sim_orig - sim_scaled) < 1e-4f, "Cosine similarity not scale invariant");
        PBT_CHECK_MSG(sim_orig >= -1.0001f && sim_orig <= 1.0001f, "Cosine out of [-1, 1]");

        // Orthogonal clean pair never collapses to 1 cluster
        {
            SpeakerClusterer pair_c(4);
            const auto o1 = pair_c.assign_other_speaker(1, bases[0], 3.0f, 0.0f, false, true);
            const auto o2 = pair_c.assign_other_speaker(2, bases[1], 3.0f, 0.0f, false, true);
            PBT_CHECK_MSG(!o1.speaker_id.empty() && !o2.speaker_id.empty(), "Clean orthogonal speakers unassigned");
            PBT_CHECK_MSG(o1.speaker_id != o2.speaker_id, "Orthogonal speakers collapsed into same cluster");
        }

        // Randomized online stream with short noisy slices, renames, merges, AHC, and snapshot/restore
        TranscriptAssembler assembler;
        const int n_steps = rng.next_int(15, 40);
        for (int step = 0; step < n_steps; ++step) {
            const int spk = rng.next_int(0, max_spk - 1);
            const bool is_short_noisy = rng.coin(0.30);
            const float dur = is_short_noisy ? rng.next_float(0.25f, 1.15f) : rng.next_float(1.6f, 5.5f);
            const float noise = is_short_noisy ? 0.55f : 0.06f;
            const auto emb = rng.perturbed_unit_vector(bases[static_cast<size_t>(spk)], noise);

            const int64_t card_id = assembler.allocate_record_id();
            const auto out = clusterer.assign_other_speaker(
                card_id, emb, dur, is_short_noisy ? 0.25f : 0.0f, is_short_noisy, !is_short_noisy);
            PBT_CHECK_MSG(clusterer.speaker_count() <= max_spk, "Speaker count exceeded max_speakers");

            if (!out.revisions.empty()) {
                assembler.apply_speaker_revisions(out.revisions);
            }

            CommitSentenceParams p;
            p.card_id = card_id;
            p.role = SpeakerRole::Other;
            p.speaker_id = out.speaker_id;
            p.lang = "en";
            p.sentence_text = "Sentence " + std::to_string(step) + ".";
            p.sentence_idx = 0;
            p.now_ms = static_cast<int64_t>(step + 1) * 1000;
            p.captured_at_ms = p.now_ms;
            p.should_translate = false;
            assembler.commit_sentence_to_card(p);

            // Occasional user rename or merge
            const auto profiles = clusterer.profile_list();
            if (profiles.size() >= 2 && rng.coin(0.18)) {
                const size_t i_from = rng.next_size(0, profiles.size() - 1);
                size_t i_into = rng.next_size(0, profiles.size() - 1);
                if (i_into == i_from) i_into = (i_from + 1) % profiles.size();
                if (clusterer.merge_speakers(profiles[i_from].id, profiles[i_into].id)) {
                    assembler.apply_speaker_revisions({{profiles[i_from].id, profiles[i_into].id}});
                }
            } else if (!profiles.empty() && rng.coin(0.15)) {
                clusterer.rename_speaker(profiles[0].id, "Guest_" + std::to_string(step));
            }

            // Invariant: zero orphan speakers across all cards & sentences
            const auto active_profiles = clusterer.profile_list();
            std::unordered_set<std::string> valid_ids;
            for (const auto& pr : active_profiles) valid_ids.insert(pr.id);
            for (const auto& card : assembler.subtitles()) {
                if (!card.speaker_id.empty()) {
                    PBT_CHECK_MSG(valid_ids.count(card.speaker_id) == 1,
                                  "Orphan card speaker_id: " + card.speaker_id);
                }
                for (const auto& s : card.sentences) {
                    if (!s.speaker_id.empty()) {
                        PBT_CHECK_MSG(valid_ids.count(s.speaker_id) == 1,
                                      "Orphan sentence speaker_id: " + s.speaker_id);
                    }
                }
            }
        }

        // Snapshot/restore exact round-trip invariant
        const auto snap = clusterer.snapshot();
        const auto before = clusterer.profile_list();
        clusterer.reset();
        PBT_CHECK(clusterer.speaker_count() == 0);
        clusterer.restore(snap);
        const auto after = clusterer.profile_list();
        PBT_CHECK_MSG(before.size() == after.size(), "Snapshot restore changed profile count");
        for (size_t i = 0; i < before.size(); ++i) {
            PBT_CHECK(before[i].id == after[i].id && before[i].custom_name == after[i].custom_name &&
                      before[i].sample_count == after[i].sample_count);
        }
    });
}

// ============================================================================
// Property 4: TranscriptAssembler State Machine (with ddmin shrinking)
//   Historical bugs covered:
//   - Card timestamp order inversions
//   - Clear <-> Undo exact bijection
//   - Speaker revision propagation & hold/flush consistency
// ============================================================================
struct AssemblerOp {
    enum Kind {
        UpsertPartial,
        CommitSentenceSame,
        CommitSentenceNew,
        CommitTurn,
        FlushHeld,
        ApplyTranslation,
        FinishLive,
        SpeakerRev,
        ClearRestore,
    } kind;
    int speaker_slot = 0;
    int text_idx = 0;
    int dt_ms = 500;
    bool self_role = false;
    bool final_chunk = true;
};

void run_assembler_ops(const std::vector<AssemblerOp>& ops) {
    static const std::vector<std::string> kSpk = {"A", "B", "C"};
    static const std::vector<std::string> kTexts = {
        "Hello world.",
        "Second clause here.",
        "Third remark in hearing!",
        "Wait, is there a limit?",
        "\xE8\xBF\x99\xE6\x98\xAF\xE4\xB8\x80\xE5\x8F\xA5\xE4\xB8\xAD\xE6\x96\x87\xE3\x80\x82",
    };

    TranscriptAssembler asmbl(180);
    int64_t now_ms = 1000;
    int64_t live_card_id = 0;
    int sent_idx = 0;
    std::vector<Utterance> pending_utts;

    auto verify_invariants = [&]() {
        const auto& subs = asmbl.subtitles();
        std::unordered_set<int64_t> ids;
        int64_t prev_ts = std::numeric_limits<int64_t>::min();
        for (const auto& c : subs) {
            PBT_CHECK_MSG(ids.insert(c.id).second, "Duplicate subtitle card id");
            if (!c.is_streaming_asr && c.timestamp_ms > 0) {
                PBT_CHECK_MSG(c.timestamp_ms >= prev_ts, "Card timestamp inverted");
                prev_ts = c.timestamp_ms;
            }
        }
    };

    for (const auto& op : ops) {
        now_ms += std::max(50, op.dt_ms);
        const std::string& spk = kSpk[static_cast<size_t>(op.speaker_slot % 3)];
        const std::string& txt = kTexts[static_cast<size_t>(op.text_idx % kTexts.size())];

        switch (op.kind) {
            case AssemblerOp::UpsertPartial: {
                if (live_card_id == 0) {
                    live_card_id = asmbl.allocate_record_id();
                    sent_idx = 0;
                }
                asmbl.upsert_live_tail(live_card_id, txt, "en", now_ms, true);
                break;
            }
            case AssemblerOp::CommitSentenceSame: {
                if (live_card_id == 0) {
                    live_card_id = asmbl.allocate_record_id();
                    sent_idx = 0;
                }
                CommitSentenceParams p;
                p.card_id = live_card_id;
                p.is_new_card = false;
                p.role = op.self_role ? SpeakerRole::Self : SpeakerRole::Other;
                p.speaker_id = op.self_role ? "" : spk;
                p.lang = "en";
                p.sentence_text = txt;
                p.sentence_idx = sent_idx++;
                p.should_translate = !op.self_role;
                p.captured_at_ms = now_ms;
                p.now_ms = now_ms;
                const auto res = asmbl.commit_sentence_to_card(p);
                if (res.utterance.has_value()) pending_utts.push_back(*res.utterance);
                break;
            }
            case AssemblerOp::CommitSentenceNew: {
                const int64_t prev_id = live_card_id;
                live_card_id = asmbl.allocate_record_id();
                sent_idx = 0;
                CommitSentenceParams p;
                p.card_id = live_card_id;
                p.is_new_card = true;
                p.prev_card_id = prev_id;
                p.role = op.self_role ? SpeakerRole::Self : SpeakerRole::Other;
                p.speaker_id = op.self_role ? "" : spk;
                p.lang = "en";
                p.sentence_text = txt;
                p.sentence_idx = sent_idx++;
                p.should_translate = !op.self_role;
                p.captured_at_ms = now_ms;
                p.now_ms = now_ms;
                const auto res = asmbl.commit_sentence_to_card(p);
                if (res.utterance.has_value()) pending_utts.push_back(*res.utterance);
                break;
            }
            case AssemblerOp::CommitTurn: {
                if (!pending_utts.empty()) {
                    const auto& u = pending_utts.back();
                    std::string merged;
                    asmbl.merge_continuation_into_sentence(u.record_id, u.sentence_idx, txt, 2.0, now_ms, 80, 20, merged);
                }
                break;
            }
            case AssemblerOp::FlushHeld: {
                if (live_card_id != 0) {
                    asmbl.backfill_card_speaker(live_card_id, spk);
                }
                break;
            }
            case AssemblerOp::ApplyTranslation: {
                if (!pending_utts.empty()) {
                    const Utterance u = pending_utts.front();
                    if (op.final_chunk) pending_utts.erase(pending_utts.begin());
                    TranslationChunk ch;
                    ch.utterance_id = u.utterance_id;
                    ch.record_id = u.record_id;
                    ch.sentence_idx = u.sentence_idx;
                    ch.text = "\xE7\xBF\xBB\xE8\xAF\x91\xE7\xBB\x93\xE6\x9E\x9C";
                    ch.final = op.final_chunk;
                    ch.translate_ms = 220;
                    asmbl.apply_translation_chunk(ch, now_ms);
                }
                break;
            }
            case AssemblerOp::FinishLive: {
                if (live_card_id != 0) {
                    asmbl.finish_live_card(live_card_id);
                    live_card_id = 0;
                    sent_idx = 0;
                }
                break;
            }
            case AssemblerOp::SpeakerRev: {
                asmbl.apply_speaker_revisions({{"B", "A"}});
                for (const auto& c : asmbl.subtitles()) {
                    PBT_CHECK_MSG(c.speaker_id != "B", "Speaker revision missed card");
                    for (const auto& s : c.sentences) {
                        PBT_CHECK_MSG(s.speaker_id != "B", "Speaker revision missed sentence");
                    }
                }
                break;
            }
            case AssemblerOp::ClearRestore: {
                const auto snapshot = asmbl.subtitles();
                const auto cleared = asmbl.clear_all();
                PBT_CHECK(cleared.size() == snapshot.size());
                PBT_CHECK(asmbl.subtitles().empty());
                asmbl.load_records(cleared);
                const auto& restored = asmbl.subtitles();
                PBT_CHECK(restored.size() == snapshot.size());
                for (size_t i = 0; i < snapshot.size(); ++i) {
                    PBT_CHECK(restored[i].id == snapshot[i].id &&
                              restored[i].original_text == snapshot[i].original_text &&
                              restored[i].speaker_id == snapshot[i].speaker_id);
                }
                live_card_id = 0;
                sent_idx = 0;
                pending_utts.clear();
                break;
            }
        }
        verify_invariants();
    }
}

void prop_transcript_assembler_state_machine() {
    pbt::run_property("P4_TranscriptAssembler_StateMachine_Bijection", 250, [&](pbt::Rng& rng, int) {
        const size_t n_ops = rng.next_size(15, 45);
        std::vector<AssemblerOp> ops;
        ops.reserve(n_ops);
        for (size_t i = 0; i < n_ops; ++i) {
            AssemblerOp op;
            op.kind = static_cast<AssemblerOp::Kind>(rng.next_int(0, 8));
            op.speaker_slot = rng.next_int(0, 2);
            op.text_idx = rng.next_int(0, 4);
            op.dt_ms = rng.next_int(60, 1800);
            op.self_role = rng.coin(0.15);
            op.final_chunk = rng.coin(0.75);
            ops.push_back(op);
        }
        try {
            run_assembler_ops(ops);
        } catch (const pbt::PropertyFailure& e) {
            auto shrunk = pbt::shrink_sequence(ops, [](const std::vector<AssemblerOp>& cand) {
                try {
                    run_assembler_ops(cand);
                    return false;
                } catch (...) {
                    return true;
                }
            });
            throw pbt::PropertyFailure(std::string(e.what()) + " (shrunk ops=" + std::to_string(shrunk.size()) + ")");
        }
    });
}

// ============================================================================
// Property 5: VadHysteresis & VadEndpoint
//   Historical bugs covered:
//   - Missing Silero-VAD dual-threshold hysteresis (neg_threshold) chopping speaker audio
//   - Valley split out-of-range index
//   - Malformed PCM/WAV byte buffer crash
// ============================================================================
void prop_vad_hysteresis_and_endpoint() {
    pbt::run_property("P5_VadHysteresis_DualThreshold_And_Endpoint", 300, [&](pbt::Rng& rng, int) {
        const float thr = rng.next_float(0.25f, 0.85f);
        const float neg_thr = std::max(thr - 0.15f, 0.01f);
        const int min_sp = rng.next_int(1, 5) * 512;
        const int min_sil = rng.next_int(1, 6) * 512;
        VadHysteresis h(thr, min_sp, min_sil);

        // Enter speech via >= thr
        for (int i = 0; i < (min_sp / 512) + 1; ++i) {
            h.update(std::min(1.0f, thr + rng.next_float(0.0f, 0.15f)), 512);
        }
        PBT_CHECK_MSG(h.is_triggered(), "Failed to trigger above threshold");

        // Any sequence strictly in [neg_thr, thr) must NEVER drop triggered state
        const int hold_steps = rng.next_int(5, 25);
        for (int i = 0; i < hold_steps; ++i) {
            const float p = rng.next_float(neg_thr + 1e-4f, thr);
            PBT_CHECK_MSG(h.update(p, 512), "Dual-threshold hysteresis dropped prematurely");
        }

        // Sustained silence strictly below neg_thr MUST turn off triggered state
        for (int i = 0; i < (min_sil / 512) + 1; ++i) {
            const float p = rng.next_float(0.0f, std::max(0.0f, neg_thr - 1e-4f));
            h.update(p, 512);
        }
        PBT_CHECK_MSG(!h.is_triggered(), "Hysteresis failed to release below neg_threshold");

        // VadEndpoint + find_trailing_pause_valley + decode_pcm_or_wav fuzz
        VadEndpoint ep;
        const size_t total_samples = rng.next_size(3200, 48000);
        std::vector<float> pcm(total_samples, 0.0f);
        const float amp = rng.next_float(0.02f, 0.4f);
        for (size_t i = 0; i < total_samples; ++i) {
            pcm[i] = amp * std::sin(2.0f * 3.1415926f * 300.0f * static_cast<float>(i) / 16000.0f);
        }
        const size_t min_keep = std::min(total_samples / 2, size_t{5600});
        const int valley = VadEndpoint::find_trailing_pause_valley(pcm, min_keep);
        PBT_CHECK_MSG(valley == -1 || (valley >= static_cast<int>(min_keep) && valley < static_cast<int>(total_samples)),
                      "Valley cut out of legal range");

        size_t pos = 0;
        while (pos < total_samples) {
            const size_t chunk = std::min(total_samples - pos, rng.next_size(64, 2048));
            ep.accept_endpoint_frame(pcm.data() + pos, chunk, rng.coin(0.3));
            PBT_CHECK_MSG(ep.peek_ring_copy().size() <= VadEndpoint::kMaxEndpointSamples,
                          "VadEndpoint ring exceeded safety cap");
            pos += chunk;
        }

        const std::string garbage = rng.raw_bytes(0, 128);
        std::vector<float> decoded;
        (void)VadEndpoint::decode_pcm_or_wav(
            reinterpret_cast<const uint8_t*>(garbage.data()), garbage.size(), decoded);
        for (float v : decoded) {
            PBT_CHECK_MSG(std::isfinite(v) && v >= -1.01f && v <= 1.01f, "Decoded PCM out of range");
        }
    });
}

// ============================================================================
// Property 6: MicFrontend (BoundedInt16RingBuffer + MicSignalProcessor)
//   Historical bugs covered:
//   - RT OHAudio callback overflow / framing bugs
//   - DC offset drift, room-noise pumping, and far-field clipping
// ============================================================================
void prop_mic_frontend_ring_and_agc() {
    pbt::run_property("P6_MicFrontend_RingOracle_And_AgcBounds", 300, [&](pbt::Rng& rng, int) {
        // 6a. Exact FIFO + overflow drop oracle against std::deque
        const size_t cap = rng.next_size(64, 4096);
        BoundedInt16RingBuffer ring(cap);
        std::deque<int16_t> oracle;

        const int steps = rng.next_int(20, 80);
        for (int s = 0; s < steps; ++s) {
            if (rng.coin(0.6)) {
                const size_t n = rng.next_size(1, cap + 128);
                std::vector<int16_t> in(n);
                for (size_t i = 0; i < n; ++i) in[i] = static_cast<int16_t>(rng.next_int(-32768, 32767));
                const size_t dropped = ring.push(in.data(), n);
                size_t expected_drop = 0;
                for (int16_t v : in) oracle.push_back(v);
                while (oracle.size() > cap) {
                    oracle.pop_front();
                    ++expected_drop;
                }
                PBT_CHECK_MSG(dropped == expected_drop, "Ring overflow drop count mismatch");
                PBT_CHECK_MSG(ring.size() == oracle.size() && ring.size() <= cap, "Ring size mismatch");
            } else {
                const size_t want = rng.next_size(1, 640);
                std::vector<int16_t> out(want, 0);
                const bool ok = ring.pop_exact(out.data(), want);
                PBT_CHECK_MSG(ok == (oracle.size() >= want), "pop_exact availability mismatch");
                if (ok) {
                    for (size_t i = 0; i < want; ++i) {
                        PBT_CHECK_MSG(out[i] == oracle.front(), "FIFO sample mismatch");
                        oracle.pop_front();
                    }
                }
            }
        }

        // 6b. Signal processor bounds & DC rejection & silence gate
        MicSignalProcessor proc;
        constexpr size_t kFrame = 640;
        int16_t in_buf[kFrame];
        float out_buf[kFrame];

        // Quiet ambient silence must never pump AGC above 1.0x
        for (int f = 0; f < 10; ++f) {
            for (size_t i = 0; i < kFrame; ++i) in_buf[i] = static_cast<int16_t>(rng.next_int(-80, 80));
            const auto st = proc.process_i16_to_f32(in_buf, out_buf, kFrame);
            PBT_CHECK_MSG(st.agc_gain <= 1.001f, "AGC pumped quiet ambient noise");
        }

        // Constant DC offset decays near 0
        proc.reset();
        const int16_t dc_val = static_cast<int16_t>(rng.next_int(-16000, 16000));
        for (size_t i = 0; i < kFrame; ++i) in_buf[i] = dc_val;
        MicFrameStats dc_st;
        for (int f = 0; f < 20; ++f) {
            dc_st = proc.process_i16_to_f32(in_buf, out_buf, kFrame);
        }
        PBT_CHECK_MSG(dc_st.raw_rms < 0.01f, "DC blocker failed to reject constant offset");

        // Arbitrary extreme PCM (including INT16_MIN/MAX): finite & hard-bounded [-0.98, 0.98]
        proc.reset();
        for (int f = 0; f < 12; ++f) {
            const int mode = rng.next_int(0, 2);
            for (size_t i = 0; i < kFrame; ++i) {
                if (mode == 0) in_buf[i] = static_cast<int16_t>(rng.next_int(-32768, 32767));
                else if (mode == 1) in_buf[i] = static_cast<int16_t>(rng.next_int(-600, 600));
                else in_buf[i] = rng.coin(0.5) ? static_cast<int16_t>(-32768) : static_cast<int16_t>(32767);
            }
            const auto st = proc.process_i16_to_f32(in_buf, out_buf, kFrame);
            PBT_CHECK_MSG(std::isfinite(st.raw_rms) && std::isfinite(st.out_rms) &&
                          st.agc_gain >= 1.0f - 1e-4f && st.agc_gain <= MicSignalProcessor::kMaxAgcGain + 1e-4f,
                          "AGC gain out of [1.0, 4.5]");
            for (size_t i = 0; i < kFrame; ++i) {
                PBT_CHECK_MSG(std::isfinite(out_buf[i]) &&
                              out_buf[i] >= -MicSignalProcessor::kPeakClipLimit - 1e-6f &&
                              out_buf[i] <= MicSignalProcessor::kPeakClipLimit + 1e-6f,
                              "Output PCM clipped/non-finite");
            }
        }
    });
}

// ============================================================================
// Property 7: HyMtPromptBuilder & RoutingPolicy
//   Historical bugs covered:
//   - 9391726: Hy-MT3 single-turn prompt format
//   - 98de268: Translate only current utterance
//   - Prompt echo/leak sanitization & self-voice/same-lang translation suppression
// ============================================================================
void prop_hymt_prompt_and_routing() {
    static const std::vector<std::string> kLangs = {"zh", "en", "ja", "ko", "fr", "de", "es"};
    pbt::run_property("P7_HyMtPrompt_Sanitizer_And_RoutingPolicy", 300, [&](pbt::Rng& rng, int) {
        const std::string src = utf8::trim(rng.mixed_utf8(2, 40));
        const std::string tgt = rng.pick(kLangs);
        if (!src.empty()) {
            const std::string prompt = HyMtPromptBuilder::build_direct_prompt(src, tgt);
            PBT_CHECK_MSG(prompt.find(src) != std::string::npos, "Prompt dropped source utterance");
            PBT_CHECK_MSG(is_valid_utf8_strict(prompt), "Prompt invalid UTF-8");
        }

        // Canonical leaked prompt forms must be flagged or stripped
        const std::string think_wrapped = "<think>" + rng.mixed_utf8(2, 20) + "</think>" + src;
        const std::string cleaned = HyMtPromptBuilder::sanitize_output(think_wrapped);
        PBT_CHECK_MSG(cleaned.find("<think>") == std::string::npos &&
                      cleaned.find("</think>") == std::string::npos,
                      "sanitize_output leaked <think> tags");

        const std::string leak_sample =
            "Translate the following segment into Chinese, without additional explanation.\n\n" + src;
        PBT_CHECK_MSG(HyMtPromptBuilder::has_echoed_prompt(leak_sample), "Missed canonical English prompt leak");

        // RoutingPolicy invariants: same-language or high-confidence Self must never translate
        const SensitivityConfig sens = SensitivityConfig::from_id(
            rng.pick(std::vector<std::string>{"STRICT", "STANDARD", "RELAXED"}));
        const auto same_lang = RoutingPolicy::decide(
            tgt, LanguageBasis::Model, rng.next_float(0.5f, 6.0f), std::nullopt, tgt, false, sens);
        PBT_CHECK_MSG(!same_lang.should_translate, "Same-language utterance should not translate");

        const auto high_self = RoutingPolicy::decide(
            "en", LanguageBasis::Model, 2.5f, sens.high_threshold + 0.05f, "zh", true, sens);
        PBT_CHECK_MSG(high_self.role == SpeakerRole::Self && !high_self.should_translate,
                      "High-confidence Self voiceprint should not translate");
    });
}

// ============================================================================
// Property 8: UTF-8 Streaming Prefix & Qwen3AsrEngine::parse_asr_output
//   Historical bugs covered:
//   - Partial multibyte UTF-8 splits causing garbled characters
//   - <think> blocks / missing or malformed <asr_text> metadata
// ============================================================================
void prop_utf8_and_asr_parser() {
    pbt::run_property("P8_Utf8Prefix_And_AsrParser_Fuzz", 400, [&](pbt::Rng& rng, int) {
        // 8a. Valid UTF-8 fed byte-by-byte / random chunk sizes reconstructs exact string with valid chunks
        const std::string orig = rng.mixed_utf8(1, 60);
        std::string pending;
        std::string rebuilt;
        size_t pos = 0;
        while (pos < orig.size()) {
            const size_t step = std::min(orig.size() - pos, rng.next_size(1, 5));
            pending.append(orig, pos, step);
            pos += step;
            const std::string before = pending;
            const std::string chunk = take_valid_utf8_prefix(pending);
            PBT_CHECK_MSG(chunk + pending == before, "take_valid_utf8_prefix lost/corrupted bytes");
            PBT_CHECK_MSG(is_valid_utf8_strict(chunk), "Emitted partial chunk is not valid UTF-8");
            rebuilt += chunk;
        }
        PBT_CHECK_MSG(pending.empty() && rebuilt == orig, "Streaming UTF-8 reconstruction mismatch");

        // 8b. Arbitrary raw bytes must never crash take_valid_utf8_prefix or parse_asr_output
        std::string fuzz = rng.raw_bytes(0, 128);
        const std::string fuzz_before = fuzz;
        const std::string fuzz_pref = take_valid_utf8_prefix(fuzz);
        PBT_CHECK_MSG(fuzz_pref + fuzz == fuzz_before, "Raw-byte partition broke conservation");

        std::string out_lang, out_text;
        const std::string wrapped = (rng.coin(0.5) ? ("<think>" + rng.mixed_utf8(0, 15) + "</think>") : "") +
                                    (rng.coin(0.5) ? ("language English<asr_text>" + orig) : fuzz_before);
        Qwen3AsrEngine::parse_asr_output(wrapped, rng.coin(0.3) ? "English" : "", out_lang, out_text);
        PBT_CHECK_MSG(out_text.find("<think>") == std::string::npos, "parse_asr_output leaked <think>");
    });
}

// ============================================================================
// Property 9: AudioDsp (WhisperMelExtractor incremental == full, preprocess bounds)
//   Historical bugs covered:
//   - Incremental vs full Mel drift & upcoming mixed-radix 400-pt FFT equivalence
// ============================================================================
void prop_audio_dsp_mel_and_preprocess() {
    static const WhisperMelExtractor mel_ext;
    pbt::run_property("P9_AudioDsp_MixedRadixFFT_And_IncrementalMel", 100, [&](pbt::Rng& rng, int) {
        // 9a. Direct mathematical equivalence of mixed-radix 16x25 400-pt FFT vs exact O(N^2) reference DFT
        float frame400[400];
        for (int i = 0; i < 400; ++i) frame400[i] = rng.next_float(-1.0f, 1.0f);
        float fft_pow[201];
        mel_ext.compute_power_spec_400(frame400, fft_pow);
        // Check 12 random frequency bins across [0, 200] including DC (0) and Nyquist (200)
        for (int c = 0; c < 12; ++c) {
            const int k = (c == 0) ? 0 : ((c == 1) ? 200 : rng.next_int(1, 199));
            double re = 0.0, im = 0.0;
            for (int n = 0; n < 400; ++n) {
                const double ang = 2.0 * 3.14159265358979323846 * static_cast<double>(k * n) / 400.0;
                re += static_cast<double>(frame400[n]) * std::cos(ang);
                im -= static_cast<double>(frame400[n]) * std::sin(ang);
            }
            const double ref_p = re * re + im * im;
            const double err = std::fabs(static_cast<double>(fft_pow[k]) - ref_p);
            const double tol = 1e-3 * std::max(1.0, ref_p);
            PBT_CHECK_MSG(err < tol, "400-pt mixed-radix FFT mismatch at bin " + std::to_string(k));
        }

        // 9b. Full vs incremental Mel equivalence + slice extraction
        const size_t n = rng.next_size(400, 12800);  // 25ms..800ms
        std::vector<float> pcm(n, 0.0f);
        const float f1 = rng.next_float(120.0f, 3400.0f);
        const float amp = rng.next_float(0.005f, 0.8f);
        for (size_t i = 0; i < n; ++i) {
            pcm[i] = amp * std::sin(2.0f * 3.14159265f * f1 * static_cast<float>(i) / 16000.0f) +
                     rng.next_float(-0.02f, 0.02f);
        }

        // preprocess_utterance_audio bounds
        const auto clean = preprocess_utterance_audio(pcm.data(), pcm.size(), 0.08f, 0.5f, 8.0f);
        PBT_CHECK_MSG(clean.size() == pcm.size(), "preprocess length changed");
        for (float v : clean) {
            PBT_CHECK_MSG(std::isfinite(v) && v >= -1.0001f && v <= 1.0001f, "preprocess out of bounds");
        }

        // Full vs incremental Mel equivalence across random chunk boundaries
        int full_frames = 0;
        const auto full_mel = mel_ext.compute(pcm.data(), pcm.size(), full_frames);
        PBT_CHECK(full_frames > 0);

        std::vector<float> raw_cache;
        int cached_frames = 0;
        int inc_frames = 0;
        std::vector<float> inc_mel;
        const size_t n_chunks = rng.next_size(2, 6);
        size_t cur_len = 0;
        for (size_t c = 1; c <= n_chunks; ++c) {
            cur_len = (c == n_chunks) ? n : std::max<size_t>(cur_len + 160, (n * c) / n_chunks);
            cur_len = std::min(cur_len, n);
            inc_mel = mel_ext.compute_incremental(pcm.data(), cur_len, raw_cache, cached_frames, inc_frames);
        }
        PBT_CHECK_MSG(inc_frames == full_frames && inc_mel.size() == full_mel.size(),
                      "Incremental Mel frame count mismatch");
        float max_diff = 0.0f;
        for (size_t i = 0; i < full_mel.size(); ++i) {
            PBT_CHECK_MSG(std::isfinite(full_mel[i]) && std::isfinite(inc_mel[i]), "Non-finite Mel bin");
            const float d = std::fabs(full_mel[i] - inc_mel[i]);
            if (d > max_diff) max_diff = d;
        }
        PBT_CHECK_MSG(max_diff < 1e-4f, "Incremental vs full Mel max_diff=" + std::to_string(max_diff));
    });
}

// ============================================================================
// Property 10: CoreSession Multi-Threaded Lifecycle Fencing (TSan Stress)
//   Historical bugs covered:
//   - 95cfa3b: Session/capture/playback lifecycle races & stale epoch callbacks
// ============================================================================
class MockStressAudioInput final : public AudioInputAdapter {
public:
    ~MockStressAudioInput() override { stop_capture(); }

    AudioRouteStatus query_route_info() override {
        return {"MockMic", true, true};
    }

    bool start_capture(std::function<void(const float* pcm, size_t n)> on_frame) override {
        std::lock_guard<std::mutex> lk(life_mu_);
        stop_capture_locked();
        active_.store(true, std::memory_order_release);
        worker_ = std::thread([this, cb = std::move(on_frame)]() {
            std::vector<float> frame(640, 0.0f);
            int k = 0;
            while (active_.load(std::memory_order_acquire)) {
                const float amp = ((k / 4) % 2 == 0) ? 0.08f : 0.0f;
                for (size_t i = 0; i < frame.size(); ++i) {
                    frame[i] = amp * std::sin(0.15f * static_cast<float>(i + k));
                }
                if (cb) cb(frame.data(), frame.size());
                ++k;
                std::this_thread::sleep_for(std::chrono::milliseconds(1));
            }
        });
        return true;
    }

    bool stop_capture() override {
        active_.store(false, std::memory_order_release);
        std::lock_guard<std::mutex> lk(life_mu_);
        stop_capture_locked();
        return true;
    }

    void cancel_pending_capture() override {
        active_.store(false, std::memory_order_release);
    }

    bool record_clip(int, std::function<void(float, float)>, std::vector<float>&) override {
        return false;
    }

private:
    void stop_capture_locked() {
        active_.store(false, std::memory_order_release);
        if (worker_.joinable() && worker_.get_id() != std::this_thread::get_id()) {
            worker_.join();
        }
    }

    std::mutex life_mu_;
    std::atomic<bool> active_{false};
    std::thread worker_;
};

class MockStressAudioOutput final : public AudioOutputAdapter {
public:
    int64_t start_stream(int, float, bool) override { return ++tok_; }
    void push_pcm_int16(int64_t, const int16_t*, size_t) override {}
    bool end_and_wait_drain(int64_t) override { return true; }
    void abort_all() override {}

private:
    std::atomic<int64_t> tok_{0};
};

void prop_core_session_concurrency_fencing() {
    pbt::run_property("P10_CoreSession_LifecycleFencing_TSan", 20, [&](pbt::Rng& rng, int) {
        auto in = std::make_shared<MockStressAudioInput>();
        auto out = std::make_shared<MockStressAudioOutput>();
        CoreSession session(in, out);

        std::atomic<int> event_count{0};
        session.set_event_callback([&](const SessionEvent&) {
            event_count.fetch_add(1, std::memory_order_relaxed);
        });

        // Pre-seed a couple of records so clear/undo/rename/merge exercise real state
        SubtitleCard seed_card;
        seed_card.id = 1;
        seed_card.speaker_id = "A";
        seed_card.original_text = "Seed sentence.";
        seed_card.timestamp_ms = 1000;
        SpeakerProfile seed_spk{"A", "Speaker A", "", 0, 1};
        session.load_session_records({seed_card}, {seed_spk});

        const uint64_t seed_a = rng.next_u64();
        const uint64_t seed_b = rng.next_u64();

        auto worker_fn = [&](uint64_t s) {
            pbt::Rng r(s);
            for (int i = 0; i < 20; ++i) {
                switch (r.next_int(0, 8)) {
                    case 0: session.start_mic("sess"); break;
                    case 1: session.set_paused(r.coin(0.5)); break;
                    case 2: session.stop(); break;
                    case 3: (void)session.clear_subtitles_with_undo(); break;
                    case 4: (void)session.undo_clear_subtitles(); break;
                    case 5: session.cancel_playback(); break;
                    case 6: {
                        SessionConfig cfg;
                        cfg.muted = r.coin(0.5);
                        cfg.thermal_tier = r.coin(0.2) ? "HOT" : "NORMAL";
                        cfg.vad_preset_id = r.coin(0.5) ? "FAST" : "BALANCED";
                        session.update_config(cfg);
                        break;
                    }
                    case 7: session.rename_speaker("A", "Ren" + std::to_string(i)); break;
                    case 8: {
                        std::vector<float> pcm(640, 0.03f);
                        session.push_audio(pcm.data(), pcm.size());
                        break;
                    }
                }
            }
        };

        std::thread t1(worker_fn, seed_a);
        std::thread t2(worker_fn, seed_b);
        t1.join();
        t2.join();

        session.stop();
        session.wait_for_inference_idle();
        PBT_CHECK_MSG(!session.is_running() && !session.is_paused(), "Session still active after final stop()");

        // Verify stop() fenced late push_audio calls (must be no-ops when stopped)
        const auto subs_before = session.current_subtitles();
        std::vector<float> late_pcm(6400, 0.2f);
        session.push_audio(late_pcm.data(), late_pcm.size());
        session.wait_for_inference_idle();
        const auto subs_after = session.current_subtitles();
        PBT_CHECK_MSG(subs_before.size() == subs_after.size(), "Late audio mutated stopped session");
        session.release_all();
    });
}

// ============================================================================
// Property 11: Slow-Speech Adaptive VAD + SoftReset-Synced Ring + Card Merge
// ============================================================================
void prop_slow_speech_and_vad_softreset_invariants() {
    pbt::run_property("P11_SlowSpeech_VadSoftReset_Invariants", 200, [](pbt::Rng& rng, int) {
        // 1. Adaptive VAD grace monotonically delays silence endpoint without exceeding safety cap
        VadEndpoint ep;
        const char* presets[] = {"FAST", "BALANCED", "LONG"};
        ep.set_preset(VadPresetConfig::from_id(presets[rng.next_int(0, 2)]));
        const float grace = rng.next_float(0.0f, 1.5f);
        std::vector<float> voice(640, 0.07f);
        std::vector<float> sil(640, 0.0f);
        int64_t ver = 0;
        for (int i = 0; i < 20; ++i) {
            auto t = ep.accept_endpoint_frame(voice.data(), voice.size(), false, grace);
            if (t.started) ver = ep.window_version();
        }
        const size_t before_shed = ep.peek_ring_copy().size();
        const size_t shed = static_cast<size_t>(rng.next_int(0, static_cast<int>(before_shed)));
        const bool ok_shed = ep.consume_committed_prefix(ver, shed);
        const size_t after_shed = ep.peek_ring_copy().size();
        if (ok_shed) {
            PBT_CHECK_MSG(after_shed + shed == before_shed, "consume_committed_prefix size mismatch");
            PBT_CHECK_MSG(after_shed > 8000, "consume_committed_prefix violated min keep invariant");
        } else {
            PBT_CHECK_MSG(after_shed == before_shed, "Rejected consume_committed_prefix mutated ring");
        }

        // Feed silence strictly shorter than (min_silence_sec + grace - 0.12s): must NOT prematurely end
        const int safe_sil_frames = std::max(0, static_cast<int>(
            ((ep.preset().min_silence_sec + grace) - 0.12f) / 0.04f));
        for (int i = 0; i < safe_sil_frames; ++i) {
            auto t = ep.accept_endpoint_frame(sil.data(), sil.size(), false, grace);
            PBT_CHECK_MSG(!t.ended, "VadEndpoint prematurely ended inside adaptive grace window");
        }

        // 2. Slow-speech rate-adaptive SentenceCommitter timestamps stay strictly monotonic
        SentenceCommitter sc(rng.next_int(1, 500));
        const double wpm_sec = rng.next_float(0.22f, 0.75f);  // Fast 270 WPM to very slow 80 WPM
        double cur_sec = 0.0;
        double prev_end = 0.0;
        std::string acc;
        const int n_sents = rng.next_int(2, 5);
        for (int s = 0; s < n_sents; ++s) {
            const int n_words = rng.next_int(4, 10);
            for (int w = 0; w < n_words; ++w) {
                if (!acc.empty()) acc += " ";
                acc += (w == 0) ? "System" : "detail";
                cur_sec += wpm_sec;
                if (w == n_words - 1) acc += ".";
                const auto u = sc.on_partial(acc, cur_sec);
                for (const auto& cs : u.committed) {
                    PBT_CHECK_MSG(cs.start_sec + 1e-6 >= prev_end, "Slow-speech commit start_sec backtracked");
                    PBT_CHECK_MSG(cs.end_sec >= cs.start_sec, "Slow-speech commit end_sec < start_sec");
                    PBT_CHECK_MSG(cs.end_sec <= cur_sec + 0.25, "Slow-speech commit end_sec exceeded audio");
                    prev_end = cs.end_sec;
                }
            }
        }
        const auto fin = sc.flush_final(acc, cur_sec);
        for (const auto& cs : fin.committed) {
            PBT_CHECK_MSG(cs.start_sec + 1e-6 >= prev_end, "Slow-speech flush start_sec backtracked");
            PBT_CHECK_MSG(cs.end_sec >= cs.start_sec, "Slow-speech flush end_sec < start_sec");
            prev_end = cs.end_sec;
        }
    });
}

// ============================================================================
// Property 12: Matcha-TTS Zero Phantom Tokens & Dash/Punct Normalization
//   Historical bugs covered:
//   - Bug #23: pad_id=0 / untrained punct emitting phantom "个/呃" syllable
//   - Bug #29: "--"/"——"/"-" spoken as "减", ":" stutter, quotes/parens spoken as "杠/圆/仓/购"
// ============================================================================
static bool init_matcha_test_engine(KokoroTtsEngine& eng) {
    const std::string p_tok = "/tmp/pbt_matcha_tokens.txt";
    const std::string p_zh  = "/tmp/pbt_matcha_zh.txt";
    const std::string p_en  = "/tmp/pbt_matcha_en.txt";
    {
        std::ofstream f(p_tok);
        f << "  1\n; 2\n: 3\n, 4\n. 5\n! 6\n? 7\n\xE2\x80\x94 8\n\xE2\x80\xA6 9\n"
             "\" 10\n( 11\n) 12\n\xE2\x80\x9C 13\n\xE2\x80\x9D 14\n"
             "s 50\nz 55\nt 56\nd 57\nl 58\ni 59\n\xC9\xAA 75\n\xC5\x8B 79\n"
             "wo3 100\nxi1 101\nwang4 102\nguo2 103\nhui4 104\nduo1 105\nde2 106\n"
             "fu2 107\nlan2 108\nke4 109\nshuo1 110\nhao3 111\nde5 112\nji4 113\nshu4 114\n"
             "fu4 115\nwu3 116\ndu4 117\ner4 118\nqian1 119\nwan4 120\nling2 121\n";
    }
    {
        std::ofstream f(p_zh);
        f << "我 wo3\n希 xi1\n望 wang4\n国 guo2\n会 hui4\n多 duo1\n德 de2\n弗 fu2\n"
             "兰 lan2\n克 ke4\n说 shuo1\n好 hao3\n的 de5\n技 ji4\n术 shu4\n"
             "负 fu4\n五 wu3\n度 du4\n二 er4\n千 qian1\n万 wan4\n零 ling2\n";
    }
    {
        std::ofstream f(p_en);
        f << "enhance \xC9\xAA s\nbox \xC9\xAA s\ncat t\ndog d\nquiet t\nplay i\n";
    }
    std::string err;
    return eng.init_vocab_only_for_test(p_tok, p_zh, p_en, true, err);
}

void prop_matcha_tts_no_phantom_and_dash_norm() {
    KokoroTtsEngine eng;
    PBT_CHECK_MSG(init_matcha_test_engine(eng), "Failed to init test Matcha vocab");

    static const std::vector<std::string> kZhWords = {"我", "希望", "国会", "多德", "弗兰克", "技术", "好的"};
    static const std::vector<std::string> kSeps = {
        "--", "---", "\xE2\x80\x94\xE2\x80\x94", "\xE2\x80\x94", "-", ":", "\xEF\xBC\x9A",
        "\"", "\xE2\x80\x9C", "\xE2\x80\x9D", "(", ")", "\xEF\xBC\x88", "\xEF\xBC\x89", "...", "\xE2\x80\xA6"
    };

    pbt::run_property("P12_MatchaTts_NoPhantomPunct_And_DashNormalization", 300, [&](pbt::Rng& rng, int) {
        std::string raw;
        const int parts = rng.next_int(2, 6);
        for (int i = 0; i < parts; ++i) {
            if (i > 0) raw += rng.pick(kSeps);
            raw += rng.pick(kZhWords);
            if (rng.coin(0.25)) raw += "2024-2026";
            if (rng.coin(0.2)) raw += "\xEF\xBC\x92\xEF\xBC\x90\xEF\xBC\x92\xEF\xBC\x96";  // fullwidth 2026
            if (rng.coin(0.2)) raw += " --5";
        }
        const std::string lang = rng.coin(0.35) ? "auto" : "zh";
        const std::string norm = KokoroTtsEngine::preprocess_text(raw, lang);
        PBT_CHECK_MSG(is_valid_utf8_strict(norm), "preprocess_text produced invalid UTF-8");
        PBT_CHECK_MSG(norm.find("--") == std::string::npos, "Double dash leaked into preprocess_text: " + norm);
        PBT_CHECK_MSG(norm.find("\xE2\x80\x94") == std::string::npos, "Em-dash leaked into preprocess_text: " + norm);
        PBT_CHECK_MSG(norm.find("\xE5\x87\x8F") == std::string::npos, "Dash erroneously turned into '减': " + norm);
        PBT_CHECK_MSG(norm.find("\xEF\xBC\x92") == std::string::npos, "Fullwidth digit not folded: " + norm);

        const auto chunks = eng.text_to_token_chunks(raw, lang, static_cast<size_t>(rng.next_int(16, 48)));
        for (const auto& ch : chunks) {
            PBT_CHECK_MSG(!ch.empty(), "Empty token chunk emitted");
            for (int64_t tid : ch) {
                PBT_CHECK_MSG(tid != 0, "Forbidden pad_id=0 emitted (causes phantom '个/呃')");
                PBT_CHECK_MSG(tid != 3 && !(tid >= 8 && tid <= 14),
                              "Untrained phantom punct token emitted: " + std::to_string(tid));
            }
        }
        // Pure punctuation/dash noise must produce zero chunks
        std::string noise;
        for (int i = 0; i < rng.next_int(1, 6); ++i) noise += rng.pick(kSeps) + " ";
        PBT_CHECK_MSG(eng.text_to_token_chunks(noise, lang, 44).empty(), "Pure punct produced non-empty chunks");
    });
}

// ============================================================================
// Property 13: Matcha-TTS Chunking, EOS Anchor, Spacing & EN Inflection Backoff
//   Historical bugs covered:
//   - Bug #28/#29: Slurred/dropped end characters when chunk lacks '.'/'!'/'?' EOS anchor
//   - Bug #29: Stacked punct, leading space/punct, missing ZH<->EN space, OOV EN inflections
// ============================================================================
void prop_matcha_tts_chunking_eos_and_spacing() {
    KokoroTtsEngine eng;
    PBT_CHECK_MSG(init_matcha_test_engine(eng), "Failed to init test Matcha vocab");

    static const std::vector<std::string> kZhClauses = {
        "我希望国会多德弗兰克", "我说技术好的", "多德弗兰克技术", "国会希望技术好的"
    };
    static const std::vector<std::string> kEnInflected = {
        "enhances", "boxes", "cats", "dogs", "quietly", "playing", "played"
    };
    static const std::vector<std::string> kEnds = {"", "，", ",", "；", "。", "！", "？", "!"};

    pbt::run_property("P13_MatchaTts_Chunking_EosAnchor_And_Spacing", 250, [&](pbt::Rng& rng, int) {
        std::string text;
        const int n_cl = rng.next_int(1, 6);
        for (int i = 0; i < n_cl; ++i) {
            if (rng.coin(0.5)) {
                text += rng.pick(kZhClauses);
                if (rng.coin(0.45)) text += rng.pick(kEnInflected) + "好的";
            } else {
                text += rng.pick(kEnInflected) + " " + rng.pick(kEnInflected);
            }
            text += rng.pick(kEnds);
        }
        const size_t max_tok = static_cast<size_t>(rng.next_int(14, 48));
        const auto chunks = eng.text_to_token_chunks(text, "zh", max_tok);
        PBT_CHECK_MSG(!chunks.empty(), "Non-empty speech text produced 0 chunks: " + text);
        for (const auto& ch : chunks) {
            PBT_CHECK_MSG(ch.size() >= 2, "Degenerate 1-token chunk (orphan punct)");
            PBT_CHECK_MSG(ch.front() >= 50, "Chunk starts with space/punct id=" + std::to_string(ch.front()));
            PBT_CHECK_MSG(ch.back() == 5 || ch.back() == 6 || ch.back() == 7,
                          "Chunk missing terminal EOS anchor (. ! ?), back=" + std::to_string(ch.back()));
            bool has_speech = false;
            for (size_t i = 0; i < ch.size(); ++i) {
                PBT_CHECK_MSG(ch[i] != 0, "Zero pad token in chunk");
                if (ch[i] >= 50) has_speech = true;
                if (i > 0) {
                    const bool prev_p = (ch[i - 1] >= 2 && ch[i - 1] <= 7);
                    const bool cur_p  = (ch[i] >= 2 && ch[i] <= 7);
                    PBT_CHECK_MSG(!(prev_p && cur_p), "Stacked consecutive punctuation tokens in chunk");
                    PBT_CHECK_MSG(!(ch[i - 1] == 1 && ch[i] == 1), "Double space token in chunk");
                    const bool prev_zh = (ch[i - 1] >= 100);
                    const bool cur_en  = (ch[i] >= 50 && ch[i] < 100);
                    const bool prev_en = (ch[i - 1] >= 50 && ch[i - 1] < 100);
                    const bool cur_zh  = (ch[i] >= 100);
                    PBT_CHECK_MSG(!(prev_zh && cur_en) && !(prev_en && cur_zh),
                                  "Missing space token across ZH<->EN boundary");
                }
            }
            PBT_CHECK_MSG(has_speech, "Chunk has no speech phonemes");
        }
    });
}

// ============================================================================
// Property 14: Vocos 16kHz ISTFT & Soft-Limiter Mathematical Invariants
//   Historical bugs covered:
//   - Bugs #21-#23/#28: Vocos ISTFT length/NaN/clipping/scaling correctness
// ============================================================================
void prop_vocos_istft_and_soft_limiter() {
    pbt::run_property("P14_VocosIstft_EnergyBounds_And_ExactLength", 150, [](pbt::Rng& rng, int) {
        constexpr int kBins = 513;
        const int frames = rng.next_int(0, 24);
        std::vector<float> mag(static_cast<size_t>(kBins) * static_cast<size_t>(std::max(1, frames)), 0.0f);
        std::vector<float> cx(mag.size(), 1.0f), cy(mag.size(), 0.0f);
        for (int b = 0; b < kBins; ++b) {
            if (!rng.coin(0.08)) continue;
            const float amp = rng.next_float(0.0f, 32.0f);
            const float ph = rng.next_float(-3.14159f, 3.14159f);
            for (int t = 0; t < frames; ++t) {
                const size_t idx = static_cast<size_t>(b) * static_cast<size_t>(frames) + static_cast<size_t>(t);
                mag[idx] = amp; cx[idx] = std::cos(ph); cy[idx] = std::sin(ph);
            }
        }
        std::vector<float> pcm;
        KokoroTtsEngine::vocos_istft_1024_hop256(mag.data(), cx.data(), cy.data(), kBins, frames, pcm);
        if (frames < 2) {
            PBT_CHECK_MSG(pcm.empty(), "frames < 2 must produce empty PCM");
            return;
        }
        PBT_CHECK_MSG(pcm.size() == static_cast<size_t>((frames - 1) * 256), "ISTFT exact length mismatch");
        for (float v : pcm) {
            PBT_CHECK_MSG(std::isfinite(v) && v >= -1.0f && v <= 1.0f, "ISTFT output non-finite or out of [-1, 1]");
        }

        // Linearity check in the unclipped linear region (|v| < 0.99 after scaling)
        const float k = rng.next_float(0.25f, 0.90f);
        std::vector<float> mag_scaled(mag.size()), pcm_scaled;
        for (size_t i = 0; i < mag.size(); ++i) mag_scaled[i] = mag[i] * k;
        KokoroTtsEngine::vocos_istft_1024_hop256(mag_scaled.data(), cx.data(), cy.data(), kBins, frames, pcm_scaled);
        PBT_CHECK_MSG(pcm_scaled.size() == pcm.size(), "Scaled ISTFT length mismatch");
        for (size_t i = 0; i < pcm.size(); i += 17) {
            if (std::fabs(pcm[i]) < 0.95f && std::fabs(pcm_scaled[i]) < 0.95f) {
                const float err = std::fabs(pcm_scaled[i] - pcm[i] * k);
                PBT_CHECK_MSG(err <= 1e-3f + 1e-4f * std::fabs(pcm_scaled[i]), "ISTFT linearity violation");
            }
        }

        // Zero magnitude -> identically zero PCM
        std::vector<float> zmag(mag.size(), 0.0f), zpcm;
        KokoroTtsEngine::vocos_istft_1024_hop256(zmag.data(), cx.data(), cy.data(), kBins, frames, zpcm);
        for (float v : zpcm) PBT_CHECK_MSG(v == 0.0f, "Zero mag produced non-zero PCM");

        // Soft limiter strictly bounds arbitrary hot signals into [-1, 1] and preserves sign
        std::vector<float> hot = pcm;
        const float gain = rng.next_float(2.0f, 10.0f);
        std::vector<float> pre = hot;
        soft_limit_inplace(hot.data(), hot.size(), gain);
        for (size_t i = 0; i < hot.size(); ++i) {
            PBT_CHECK_MSG(std::isfinite(hot[i]) && hot[i] >= -1.0f && hot[i] <= 1.0f, "soft_limit_inplace out of [-1,1]");
            if (pre[i] > 1e-5f) PBT_CHECK_MSG(hot[i] >= 0.0f, "soft_limit flipped positive sign");
            if (pre[i] < -1e-5f) PBT_CHECK_MSG(hot[i] <= 0.0f, "soft_limit flipped negative sign");
        }
    });
}

// ============================================================================
// Property 15: SentenceCommitter Anti-Fragmentation (fluency_v1 + fluency_v2)
//   Historical bugs covered:
//   - Bugs #16/#17/#28: Valid finite-verb endings ("clouds are.") blocked into maxLenCuts;
//     dangling prepositions ("with.", "to.") splitting mid-sentence; correlative "not just ..., but ..."
//     severed by comma guard.
// ============================================================================
void prop_sentence_committer_antifrag_fluency_v2() {
    static const std::vector<std::string> kValidVerbEndings = {
        "depending upon where those data centers and clouds are.",
        "which is exactly what those large engineering teams have.",
        "and that is why these enterprise customers actually did.",
        "which shows how much our domestic suppliers can.",
    };
    static const std::vector<std::string> kStrictDanglingEndings = {
        "that he shared this sensitive information with.",
        "we need to make sure our products go to.",
        "this policy affects the global supply of.",
        "they built the entire platform specifically for.",
        "we stayed fully focused on the competition because.",
    };
    static const std::vector<std::string> kFollowups = {
        "I think you need to review the exact numbers",
        "We also see strong demand from enterprise buyers",
        "Now let us turn to the next important question",
    };

    pbt::run_property("P15_SentenceCommitter_AntiFragmentation_FluencyV2", 250, [](pbt::Rng& rng, int trial) {
        // 1. Valid finite-verb sentence ending MUST commit cleanly (never trapped into maxLenCut)
        {
            SentenceCommitter sc(trial * 3 + 1);
            const std::string sent = "These modern systems operate reliably " + rng.pick(kValidVerbEndings);
            const std::string follow = rng.pick(kFollowups);
            sc.on_partial(sent + " " + follow.substr(0, 12), 6.0);
            const auto u = sc.on_partial(sent + " " + follow, 8.0);
            PBT_CHECK_MSG(u.committed.size() == 1 && u.committed[0].text == sent,
                          "Valid verb-ending sentence was erroneously blocked: " + sent);
        }
        // 2. Strict dangling preposition/conjunction ending MUST NOT commit mid-stream
        {
            SentenceCommitter sc(trial * 3 + 2);
            const std::string bad = "You are completely aware " + rng.pick(kStrictDanglingEndings);
            sc.on_partial(bad + " Chinese", 4.0);
            const auto u = sc.on_partial(bad + " Chinese companies operating globally", 6.0);
            PBT_CHECK_MSG(u.committed.empty(), "Dangling tail erroneously committed mid-stream: " + bad);
        }
        // 3. Correlative "not just ..., but ..." and ", and/but/or + prep" MUST NOT be severed mid-clause
        {
            SentenceCommitter sc(trial * 3 + 3);
            const std::string corr =
                "We are in an existential competition with overseas rivals across every layer of compute, "
                "not just on artificial intelligence chips, but on so many aspects of what makes modern industry function";
            sc.on_partial(corr, 12.0);
            const auto u = sc.on_partial(corr + " reliably today", 14.0);
            PBT_CHECK_MSG(u.committed.empty(), "Correlative 'not just ..., but' severed prematurely");
        }
    });
}

// ============================================================================
// Property 16: Silence Gate, Energy Windowing & Scheduler Lossless MT
//   Historical bugs covered:
//   - Bugs #15/#24-#27: Idle/silence CPU burn, scheduler priority inversion or dropped MT tasks
// ============================================================================
void prop_silence_gate_and_scheduler_invariants() {
    pbt::run_property("P16_SilenceGate_AudioDsp_And_Scheduler_LosslessMT", 120, [](pbt::Rng& rng, int) {
        // 1. max_window_rms_20ms & highest_energy_window_start exact bounds
        const size_t n = static_cast<size_t>(rng.next_int(160, 16000));
        std::vector<float> buf(n, 0.0f);
        const bool is_silent = rng.coin(0.35);
        const float amp = is_silent ? rng.next_float(0.0f, 0.002f) : rng.next_float(0.05f, 0.5f);
        const size_t burst_pos = rng.next_int(0, static_cast<int>(n) - 1);
        const size_t burst_len = std::min(n - burst_pos, static_cast<size_t>(rng.next_int(320, 3200)));
        for (size_t i = 0; i < burst_len; ++i) {
            buf[burst_pos + i] = amp * std::sin(0.11f * static_cast<float>(i));
        }
        const float mrms = max_window_rms_20ms(buf.data(), buf.size());
        PBT_CHECK_MSG(std::isfinite(mrms) && mrms >= 0.0f, "Invalid max_window_rms_20ms");
        if (is_silent) {
            PBT_CHECK_MSG(mrms < 0.0045f, "Quiet noise tripped silence RMS gate");
        } else if (burst_len >= 320) {
            PBT_CHECK_MSG(mrms > 0.02f, "Speech burst missed by max_window_rms_20ms");
        }
        const size_t win = static_cast<size_t>(rng.next_int(320, 4800));
        const size_t best_start = highest_energy_window_start(buf.data(), buf.size(), win, 320);
        if (buf.size() <= win) {
            PBT_CHECK_MSG(best_start == 0, "best_start non-zero when buf <= win");
        } else {
            PBT_CHECK_MSG(best_start + win <= buf.size(), "best_start + win exceeded buffer");
        }
    });

    // 2. InferenceScheduler lossless Translate lane under replaceable ASR bursts (20 trials under TSan)
    pbt::run_property("P16b_Scheduler_LosslessTranslate_Under_AsrBursts", 20, [](pbt::Rng& rng, int) {
        InferenceScheduler sched;
        const int n_mt = rng.next_int(6, 16);
        std::atomic<int> mt_done{0};
        std::atomic<int> asr_done{0};
        std::vector<int> mt_order;
        std::mutex ord_mu;

        for (int i = 0; i < n_mt; ++i) {
            sched.submit(InferenceScheduler::Lane::Translate, InferenceScheduler::Priority::Normal, "mt",
                         [&, i](const InferenceScheduler::TaskContext&) {
                             { std::lock_guard<std::mutex> lk(ord_mu); mt_order.push_back(i); }
                             mt_done.fetch_add(1, std::memory_order_relaxed);
                         });
            // Interleave replaceable partial ASR bursts on Asr lane (must never drop Translate tasks!)
            sched.submit(InferenceScheduler::Lane::Asr, InferenceScheduler::Priority::Normal, "asr_p",
                         [&](const InferenceScheduler::TaskContext&) {
                             asr_done.fetch_add(1, std::memory_order_relaxed);
                         }, "asr_partial");
        }
        sched.shutdown();
        PBT_CHECK_MSG(mt_done.load() == n_mt, "Translate lane dropped a task!");
        PBT_CHECK_MSG(static_cast<int>(mt_order.size()) == n_mt, "Translate order vector mismatch");
        for (int i = 0; i < n_mt; ++i) {
            PBT_CHECK_MSG(mt_order[static_cast<size_t>(i)] == i, "Translate FIFO order violated");
        }
        PBT_CHECK_MSG(asr_done.load() >= 1, "ASR lane failed to run latest replaceable task");
    });
}

// ============================================================================
// Property 17: LlamaShared AsrExecLockGuard Preemption vs Cooperative Yield (TSan)
//   Historical bugs covered:
//   - Bugs #24-#27: Streaming ASR partials starving Hy-MT3 mid-sentence; deadlocks/races on llama_exec_mu
// ============================================================================
void prop_llama_shared_asr_lock_tsan() {
    pbt::run_property("P17_LlamaShared_AsrExecLock_NonPreemptive_TSan", 30, [](pbt::Rng& rng, int) {
        // 1. Non-preemptive guard (is_final=false) MUST NEVER increment llama_asr_waiting()
        {
            PBT_CHECK_MSG(llama_asr_waiting().load(std::memory_order_acquire) == 0, "Stale llama_asr_waiting before test");
            AsrExecLockGuard g(false);
            PBT_CHECK_MSG(llama_asr_waiting().load(std::memory_order_acquire) == 0,
                          "Non-preemptive ASR partial guard erroneously raised llama_asr_waiting()");
        }
        // 2. Concurrent stress: final ASR guards (preempt=true), partial ASR guards (preempt=false), and MT waiters
        std::atomic<int> in_cs{0};
        std::atomic<bool> overlap_detected{false};
        const int iters = rng.next_int(10, 25);

        auto asr_worker = [&](bool is_final) {
            for (int i = 0; i < iters; ++i) {
                AsrExecLockGuard g(is_final);
                if (in_cs.fetch_add(1, std::memory_order_acq_rel) != 0) overlap_detected.store(true);
                if (is_final) {
                    if (llama_asr_waiting().load(std::memory_order_acquire) <= 0) overlap_detected.store(true);
                }
                std::this_thread::yield();
                in_cs.fetch_sub(1, std::memory_order_acq_rel);
            }
        };
        auto mt_worker = [&]() {
            for (int i = 0; i < iters; ++i) {
                std::unique_lock<std::mutex> lk(llama_exec_mu());
                llama_turn_cv().wait(lk, []() { return llama_asr_waiting().load(std::memory_order_acquire) <= 0; });
                if (in_cs.fetch_add(1, std::memory_order_acq_rel) != 0) overlap_detected.store(true);
                std::this_thread::yield();
                in_cs.fetch_sub(1, std::memory_order_acq_rel);
            }
        };

        std::thread t1(asr_worker, true);
        std::thread t2(asr_worker, false);
        std::thread t3(mt_worker);
        t1.join(); t2.join(); t3.join();

        PBT_CHECK_MSG(!overlap_detected.load(), "Mutual exclusion or waiting counter violated under AsrExecLockGuard");
        PBT_CHECK_MSG(llama_asr_waiting().load(std::memory_order_acquire) == 0,
                      "llama_asr_waiting leaked non-zero after threads joined");
    });
}

// ============================================================================
// Property 18: Cross-Turn Continuation Merge, Bridge Dedup & Internal Boundary Check
//   Historical bugs covered:
//   - Bugs #4/#5/#9/#17: Mid-sentence interruptions, repeated bridge words ("That."+"That you"),
//     erroneous dangling period stripping vs intact sentence period preservation.
// ============================================================================
void prop_cross_turn_merge_and_internal_boundary() {
    static const std::vector<std::string> kBridgeWords = {"That", "Which", "Where", "Because", "When", "And"};
    static const std::vector<std::string> kDanglingPreps = {"with", "to", "for", "of", "in", "from"};
    static const std::vector<std::string> kCompleteNouns = {"fencing", "system", "market", "policy", "chip"};

    pbt::run_property("P18_CrossTurn_Merge_BridgeDedup_And_InternalBoundary", 250, [](pbt::Rng& rng, int) {
        // 1. Repeated bridge word ("To ensure two things. That." + "That you...") deduplicates cleanly
        {
            const std::string bw = rng.pick(kBridgeWords);
            TranscriptAssembler ta(0);
            const int64_t cid = ta.allocate_record_id();
            CommitSentenceParams p;
            p.card_id = cid; p.role = SpeakerRole::Other; p.speaker_id = "A"; p.lang = "en";
            p.sentence_text = "To ensure two things. " + bw + ".";
            p.sentence_idx = 0; p.should_translate = true; p.end_sec = 2.0;
            const auto r = ta.commit_sentence_to_card(p);
            std::string merged;
            PBT_CHECK_MSG(ta.merge_continuation_into_sentence(
                cid, r.utterance->sentence_idx, bw + " you protect security.", 4.0, 4000, 50, 10, merged),
                "Bridge dedup merge failed");
            const std::string expected = "To ensure two things. " + bw + " you protect security.";
            PBT_CHECK_MSG(merged == expected, "Bridge dedup mismatch: got '" + merged + "' vs '" + expected + "'");
        }
        // 2. Dangling preposition before period ("... with." + "Chinese companies.") strips erroneous period
        {
            const std::string prep = rng.pick(kDanglingPreps);
            TranscriptAssembler ta(0);
            const int64_t cid = ta.allocate_record_id();
            CommitSentenceParams p;
            p.card_id = cid; p.role = SpeakerRole::Other; p.speaker_id = "B"; p.lang = "en";
            p.sentence_text = "He shared this data " + prep + ".";
            p.sentence_idx = 0; p.should_translate = true; p.end_sec = 2.0;
            const auto r = ta.commit_sentence_to_card(p);
            std::string merged;
            PBT_CHECK_MSG(ta.merge_continuation_into_sentence(
                cid, r.utterance->sentence_idx, "Overseas partners.", 4.0, 4000, 50, 10, merged),
                "Dangling period merge failed");
            PBT_CHECK_MSG(merged == "He shared this data " + prep + " Overseas partners.",
                          "Dangling period not stripped: " + merged);
        }
        // 3. Complete sentence + new capitalized sentence keeps its period intact
        {
            const std::string noun = rng.pick(kCompleteNouns);
            TranscriptAssembler ta(0);
            const int64_t cid = ta.allocate_record_id();
            CommitSentenceParams p;
            p.card_id = cid; p.role = SpeakerRole::Other; p.speaker_id = "C"; p.lang = "en";
            p.sentence_text = "Testing the " + noun + ".";
            p.sentence_idx = 0; p.should_translate = true; p.end_sec = 2.0;
            const auto r = ta.commit_sentence_to_card(p);
            std::string merged;
            PBT_CHECK_MSG(ta.merge_continuation_into_sentence(
                cid, r.utterance->sentence_idx, "Next sentence arrives.", 4.0, 4000, 50, 10, merged),
                "Complete sentence merge failed");
            PBT_CHECK_MSG(merged == "Testing the " + noun + ". Next sentence arrives.",
                          "Valid sentence period erroneously stripped: " + merged);
        }
        // 4. has_internal_sentence_boundary detects multi-sentence tails, ignores decimals & abbreviations
        PBT_CHECK_MSG(SentenceCommitter::has_internal_sentence_boundary("We built it. Then we shipped."),
                      "Missed real internal sentence boundary");
        PBT_CHECK_MSG(!SentenceCommitter::has_internal_sentence_boundary("Dr. Smith reported 3.5 percent growth"),
                      "False positive internal boundary on Dr. / decimal");
    });
}

}  // namespace

int main() {
    prop_sentence_committer();
    prop_clause_splitter_and_normalizer();
    prop_speaker_clusterer_and_matcher();
    prop_transcript_assembler_state_machine();
    prop_vad_hysteresis_and_endpoint();
    prop_mic_frontend_ring_and_agc();
    prop_hymt_prompt_and_routing();
    prop_utf8_and_asr_parser();
    prop_audio_dsp_mel_and_preprocess();
    prop_core_session_concurrency_fencing();
    prop_slow_speech_and_vad_softreset_invariants();
    prop_matcha_tts_no_phantom_and_dash_norm();
    prop_matcha_tts_chunking_eos_and_spacing();
    prop_vocos_istft_and_soft_limiter();
    prop_sentence_committer_antifrag_fluency_v2();
    prop_silence_gate_and_scheduler_invariants();
    prop_llama_shared_asr_lock_tsan();
    prop_cross_turn_merge_and_internal_boundary();
    std::cout << "ALL 18 PROPERTY-BASED TEST SUITES PASSED!\n";
    return 0;
}
