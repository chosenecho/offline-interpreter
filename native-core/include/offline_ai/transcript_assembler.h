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
    int64_t asr_ms = 0;
    int64_t speaker_ms = 0;
    int64_t translate_ms = 0;
    std::optional<double> translate_tokens_per_sec;
    int64_t total_subtitle_ms = 0;
    std::optional<int64_t> total_audio_ttfa_ms;
    bool valid = false;
};

struct SubtitleSentence {
    int idx = 0;
    std::string source;
    std::string translation;
    std::string state = "translating";  // "translating" | "done" | "failed"
    std::string speaker_id;             // empty == null
    double start_sec = 0.0;
    double end_sec = 0.0;
    int64_t utterance_id = 0;
};

struct SubtitleCard {
    int64_t id = 0;
    SpeakerRole role = SpeakerRole::Other;
    std::string detected_lang = "und";
    std::string original_text;
    std::optional<std::string> translated_text;
    bool is_translating = false;
    std::string speaker_id;  // empty == null
    std::optional<int64_t> latency_ms;
    StageLatency stage_latency;
    int64_t timestamp_ms = 0;
    std::string unstable_tail;
    bool is_streaming_asr = false;
    std::vector<SubtitleSentence> sentences;
};

struct Utterance {
    int64_t utterance_id = 0;
    int64_t record_id = 0;
    int sentence_idx = -1;  // -1 == unset
    int64_t run_epoch = 0;
    int64_t capture_serial = 0;
    std::string text;
    std::string source_lang;
    std::string target_lang_code;
    int64_t captured_at_ms = 0;
    int64_t asr_ms = 0;
    int64_t speaker_ms = 0;
    std::string base_prev_translation;
};

struct TranslationChunk {
    int64_t utterance_id = 0;
    int64_t record_id = 0;
    int sentence_idx = -1;
    std::string text;
    bool final = false;
    int64_t translate_ms = 0;
    bool echoed_prompt = false;
    std::optional<double> tokens_per_sec;
};

struct CommitSentenceParams {
    int64_t card_id = 0;
    bool is_new_card = false;
    int64_t prev_card_id = 0;
    SpeakerRole role = SpeakerRole::Other;
    std::string speaker_id;
    std::string lang = "und";
    std::string sentence_text;
    int sentence_idx = 0;
    double start_sec = 0.0;
    double end_sec = 0.0;
    bool should_translate = true;
    int64_t run_epoch = 0;
    int64_t capture_serial = 0;
    std::string target_lang_code = "zh";
    int64_t captured_at_ms = 0;
    int64_t asr_ms = 0;
    int64_t speaker_ms = 0;
    std::string remaining_tail;
    bool is_final_turn_end = false;
    int64_t now_ms = 0;
};

struct CommitSentenceResult {
    int64_t record_id = 0;
    std::optional<Utterance> utterance;
    bool subtitles_changed = false;
};

struct CommitTurnParams {
    int64_t item_id = 0;
    std::string text;
    std::string lang = "und";
    int64_t asr_ms = 0;
    SpeakerRole role = SpeakerRole::Other;
    bool should_translate = true;
    std::string speaker_id;
    int64_t run_epoch = 0;
    int64_t capture_serial = 0;
    std::string target_lang_code = "zh";
    int64_t turn_dur_ms = 0;
    int64_t turn_captured_at_ms = 0;
    int64_t speaker_ms = 0;
    bool pause_tail = false;
    std::string cause = "silence";
    int64_t now_ms = 0;
};

struct CommitTurnResult {
    std::optional<Utterance> flushed_held;
    std::optional<Utterance> emitted;
    bool subtitles_changed = false;
};

struct SessionClearSnapshot {
    std::vector<SubtitleCard> subtitles;
    SpeakerClusterSnapshot speaker_snapshot;
};

// 1:1 C++17 port of TranscriptAssembler.ets
class TranscriptAssembler {
public:
    explicit TranscriptAssembler(int64_t hold_delay_ms = 180);

    static bool should_merge_with_previous(
        const SubtitleCard* prev,
        SpeakerRole role,
        const std::string& speaker_id,
        int64_t gap_ms,
        const std::string& prev_cause = "silence",
        const std::string& next_text = ""
    );

    static std::string join_original_text(const std::string& prev_text, const std::string& next_text);
    static bool is_closed_sentence(const std::string& text);

    int64_t allocate_record_id() { return id_counter_++; }
    const std::vector<SubtitleCard>& subtitles() const { return subtitles_; }
    std::vector<SubtitleCard>& mutable_subtitles() { return subtitles_; }

    void reset_timing();

    bool upsert_live_partial(
        int64_t item_id,
        const std::string& text,
        const std::string& default_lang,
        int64_t now_ms,
        const std::string& unstable_tail = "",
        bool is_streaming_asr = false,
        bool force = false
    );

    bool upsert_live_translation_preview(
        int64_t item_id,
        const std::string& translated_preview,
        int64_t now_ms,
        bool force = false
    );

    bool discard_live_partial(int64_t item_id);

    bool upsert_live_tail(
        int64_t card_id,
        const std::string& uncommitted_text,
        const std::string& default_lang,
        int64_t now_ms,
        bool force = false
    );

    CommitSentenceResult commit_sentence_to_card(const CommitSentenceParams& params);
    bool finish_live_card(int64_t card_id);
    bool backfill_card_speaker(int64_t card_id, const std::string& speaker_id);

    CommitTurnResult commit_turn(const CommitTurnParams& params);
    std::optional<Utterance> flush_held();
    std::optional<Utterance> flush_held_if_expired(int64_t now_ms);
    void cancel_held();
    bool has_held() const { return held_.has_value(); }

    bool apply_translation_chunk(const TranslationChunk& chunk, int64_t now_ms);
    bool mark_translation_failed(int64_t utterance_id, int64_t record_id, int sentence_idx = -1);
    bool apply_speaker_revisions(const std::vector<SpeakerRevision>& revisions);

    std::vector<SubtitleCard> clear_all();
    void load_records(const std::vector<SubtitleCard>& records);
    std::string find_card_speaker(int64_t card_id) const;

private:
    struct HeldFragment {
        int64_t record_id = 0;
        int64_t run_epoch = 0;
        int64_t capture_serial = 0;
        std::string source_lang;
        std::string target_lang_code;
        int64_t captured_at_ms = 0;
        int64_t asr_ms = 0;
        int64_t speaker_ms = 0;
        int64_t armed_at_ms = 0;
    };

    struct UtteranceMeta {
        std::string base_prev_translation;
        int64_t captured_at_ms = 0;
        int64_t asr_ms = 0;
        int64_t speaker_ms = 0;
    };

    int find_index_by_id(int64_t id) const;
    SubtitleCard* find_previous_committed(int64_t exclude_id);
    static std::string join_sentence_sources(const std::vector<SubtitleSentence>& sentences);
    static std::string join_sentence_translations(const std::vector<SubtitleSentence>& sentences);
    static bool has_translating_sentence(const SubtitleCard& card);
    Utterance build_utterance(
        int64_t record_id,
        int64_t run_epoch,
        int64_t capture_serial,
        const std::string& text,
        const std::string& source_lang,
        const std::string& target_lang_code,
        int64_t captured_at_ms,
        int64_t asr_ms,
        int64_t speaker_ms,
        const std::string& base_prev_translation
    );
    std::optional<Utterance> consume_held(const HeldFragment& h);

    int64_t hold_delay_ms_ = 180;
    std::vector<SubtitleCard> subtitles_;
    int64_t id_counter_ = 1;
    int64_t utterance_counter_ = 1;
    int64_t last_turn_end_ms_ = 0;
    int64_t last_turn_capture_ = -1;
    std::string last_turn_cause_ = "silence";
    std::optional<HeldFragment> held_;
    std::unordered_map<int64_t, int64_t> last_partial_ui_ms_;
    std::unordered_map<int64_t, UtteranceMeta> utterance_meta_;
};

}  // namespace offline_ai
