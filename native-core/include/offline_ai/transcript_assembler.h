#pragma once

#include <cstdint>
#include <optional>
#include <string>
#include <unordered_map>
#include <vector>

#include "offline_ai/speaker_clusterer.h"
#include "offline_ai/text_processing.h"

namespace offline_ai {

struct StageLatency {
    int64_t asr_ms = 0, speaker_ms = 0, translate_ms = 0, total_subtitle_ms = 0;
    std::optional<double> translate_tokens_per_sec;
    std::optional<int64_t> total_audio_ttfa_ms;
    bool valid = false;
};

struct SubtitleSentence {
    int idx = 0;
    std::string source, translation, state = "translating", speaker_id;
    double start_sec = 0.0, end_sec = 0.0;
    int64_t utterance_id = 0;
};

struct SubtitleCard {
    int64_t id = 0;
    SpeakerRole role = SpeakerRole::Other;
    std::string detected_lang = "und", original_text, speaker_id, unstable_tail;
    std::optional<std::string> translated_text;
    bool is_translating = false, is_streaming_asr = false;
    std::optional<int64_t> latency_ms;
    StageLatency stage_latency;
    int64_t timestamp_ms = 0;
    std::vector<SubtitleSentence> sentences;
};

struct Utterance {
    int64_t utterance_id = 0, record_id = 0;
    int sentence_idx = -1;
    int64_t run_epoch = 0, record_serial = 0, capture_serial = 0, playback_serial = 0;
    std::string text, source_lang, target_lang_code, base_prev_translation;
    int64_t captured_at_ms = 0, asr_ms = 0, speaker_ms = 0;
};

struct TranslationChunk {
    int64_t utterance_id = 0, record_id = 0;
    int sentence_idx = -1;
    std::string text;
    bool final = false, echoed_prompt = false;
    int64_t translate_ms = 0;
    std::optional<double> tokens_per_sec;
};

struct CommitSentenceParams {
    int64_t card_id = 0, prev_card_id = 0;
    bool is_new_card = false, should_translate = true, is_final_turn_end = false;
    SpeakerRole role = SpeakerRole::Other;
    std::string speaker_id, lang = "und", sentence_text, target_lang_code = "zh", remaining_tail;
    int sentence_idx = 0;
    double start_sec = 0.0, end_sec = 0.0;
    int64_t run_epoch = 0, record_serial = 0, capture_serial = 0, playback_serial = 0;
    int64_t captured_at_ms = 0, asr_ms = 0, speaker_ms = 0, now_ms = 0;
};

struct CommitSentenceResult {
    int64_t record_id = 0;
    std::optional<Utterance> utterance;
    bool subtitles_changed = false;
};

struct SessionClearSnapshot {
    std::vector<SubtitleCard> subtitles;
    SpeakerClusterSnapshot speaker_snapshot;
};

class TranscriptAssembler {
public:
    explicit TranscriptAssembler(int64_t /*hold_delay_ms*/ = 180) {}

    static std::string join_original_text(const std::string& prev_text, const std::string& next_text);
    static bool is_closed_sentence(const std::string& text);

    int64_t allocate_record_id() { return id_counter_++; }
    const std::vector<SubtitleCard>& subtitles() const { return subtitles_; }
    std::vector<SubtitleCard>& mutable_subtitles() { return subtitles_; }

    bool discard_live_partial(int64_t item_id);
    bool upsert_live_tail(int64_t card_id, const std::string& uncommitted_text,
                          const std::string& default_lang, int64_t now_ms, bool force = false);

    CommitSentenceResult commit_sentence_to_card(const CommitSentenceParams& params);
    bool finish_live_card(int64_t card_id);
    bool backfill_card_speaker(int64_t card_id, const std::string& speaker_id);
    bool is_card_at_tail(int64_t card_id) const;
    size_t card_char_count(int64_t card_id) const;
    bool merge_continuation_into_sentence(
        int64_t card_id, int sentence_idx, const std::string& extra_source,
        double new_end_sec, int64_t new_captured_at_ms, int64_t add_asr_ms,
        int64_t add_speaker_ms, std::string& out_merged_source);

    bool apply_translation_chunk(const TranslationChunk& chunk, int64_t now_ms);
    bool mark_translation_failed(int64_t utterance_id, int64_t record_id, int sentence_idx = -1);
    bool apply_speaker_revisions(const std::vector<SpeakerRevision>& revisions);

    std::vector<SubtitleCard> clear_all();
    void load_records(const std::vector<SubtitleCard>& records);
    std::string find_card_speaker(int64_t card_id) const;

private:
    struct UtteranceMeta { int64_t captured_at_ms = 0, asr_ms = 0, speaker_ms = 0; };

    int find_index_by_id(int64_t id) const;
    static SubtitleSentence* find_sentence(SubtitleCard& card, int64_t utterance_id, int sentence_idx);
    static std::string join_sentence_sources(const std::vector<SubtitleSentence>& sentences);
    static std::string join_sentence_translations(const std::vector<SubtitleSentence>& sentences);
    static bool has_translating_sentence(const SubtitleCard& card);

    std::vector<SubtitleCard> subtitles_;
    int64_t id_counter_ = 1, utterance_counter_ = 1;
    std::unordered_map<int64_t, int64_t> last_partial_ui_ms_;
    std::unordered_map<int64_t, UtteranceMeta> utterance_meta_;
};

}  // namespace offline_ai
