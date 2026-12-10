#include "offline_ai/transcript_assembler.h"

#include <algorithm>
#include <unordered_set>

#include "offline_ai/utf8_utils.h"

namespace offline_ai {

namespace {

constexpr size_t kHoldMaxChars = 140;
constexpr int64_t kMergeMaxGapMs = 1200;
constexpr size_t kMaxMergePrevChars = 150;

bool starts_with_continuation(const std::string& next_trim) {
    if (next_trim.empty()) return false;
    if (next_trim[0] >= 'a' && next_trim[0] <= 'z') return true;

    // Leading Title-case linking word followed by word boundary
    size_t len = 0;
    while (len < next_trim.size() &&
           ((next_trim[len] >= 'A' && next_trim[len] <= 'Z') ||
            (next_trim[len] >= 'a' && next_trim[len] <= 'z'))) {
        ++len;
    }
    if (len == 0) return false;
    if (len < next_trim.size() &&
        (std::isdigit(static_cast<unsigned char>(next_trim[len])) || next_trim[len] == '_')) {
        return false;
    }
    const std::string word = next_trim.substr(0, len);
    static const std::unordered_set<std::string> kLinkingWords = {
        "Of", "And", "Or", "But", "That", "Which", "Who", "Where", "When", "Because",
        "So", "To", "For", "With", "In", "On", "At", "As", "Than", "From", "Into", "By", "About"
    };
    return kLinkingWords.count(word) > 0;
}

}  // namespace

TranscriptAssembler::TranscriptAssembler(int64_t hold_delay_ms) : hold_delay_ms_(hold_delay_ms) {}

bool TranscriptAssembler::should_merge_with_previous(
    const SubtitleCard* prev,
    SpeakerRole role,
    const std::string& speaker_id,
    int64_t gap_ms,
    const std::string& prev_cause,
    const std::string& next_text
) {
    if (!prev || prev->role != role || prev->speaker_id != speaker_id) return false;
    if (gap_ms < 0 || gap_ms >= kMergeMaxGapMs) return false;
    const std::string text = utf8::trim(prev->original_text);
    const size_t chars = utf8::char_count(text);
    if (chars == 0 || chars >= kMaxMergePrevChars) return false;
    if (!is_closed_sentence(text)) return true;
    const std::string next_trim = utf8::trim(next_text);
    if (prev_cause == "maxLength" && gap_ms <= 350 && !next_trim.empty() && starts_with_continuation(next_trim)) {
        return true;
    }
    return false;
}

std::string TranscriptAssembler::join_original_text(const std::string& prev_text, const std::string& next_text) {
    const std::string prev = utf8::trim(prev_text);
    const std::string next = utf8::trim(next_text);
    if (prev.empty()) return next;
    if (next.empty()) return prev;
    const char last_ch = prev.back();
    const char first_ch = next.front();
    const bool prev_needs =
        std::isalnum(static_cast<unsigned char>(last_ch)) ||
        last_ch == ',' || last_ch == ';' || last_ch == ':' ||
        last_ch == '.' || last_ch == '!' || last_ch == '?';
    const bool next_needs = std::isalnum(static_cast<unsigned char>(first_ch));
    return (prev_needs || next_needs) ? (prev + " " + next) : (prev + next);
}

bool TranscriptAssembler::is_closed_sentence(const std::string& text) {
    const std::string trimmed = utf8::trim(text);
    if (trimmed.empty()) return false;
    const uint32_t last_cp = utf8::prev_cp(trimmed, trimmed.size());
    return utf8::is_terminal_punct_cp(last_cp);
}

void TranscriptAssembler::reset_timing() {
    last_turn_end_ms_ = 0;
    last_turn_capture_ = -1;
    last_turn_cause_ = "silence";
}

int TranscriptAssembler::find_index_by_id(int64_t id) const {
    for (size_t i = 0; i < subtitles_.size(); ++i) {
        if (subtitles_[i].id == id) return static_cast<int>(i);
    }
    return -1;
}

SubtitleCard* TranscriptAssembler::find_previous_committed(int64_t exclude_id) {
    for (int i = static_cast<int>(subtitles_.size()) - 1; i >= 0; --i) {
        auto& rec = subtitles_[static_cast<size_t>(i)];
        if (rec.id != exclude_id && !rec.is_streaming_asr) {
            return &rec;
        }
    }
    return nullptr;
}

std::string TranscriptAssembler::join_sentence_sources(const std::vector<SubtitleSentence>& sentences) {
    std::string acc;
    for (const auto& s : sentences) {
        acc = join_original_text(acc, s.source);
    }
    return acc;
}

std::string TranscriptAssembler::join_sentence_translations(const std::vector<SubtitleSentence>& sentences) {
    std::string acc;
    for (const auto& s : sentences) {
        const std::string t = utf8::trim(s.translation);
        if (!t.empty()) {
            acc = acc.empty() ? t : join_original_text(acc, t);
        }
    }
    return acc;
}

bool TranscriptAssembler::has_translating_sentence(const SubtitleCard& card) {
    for (const auto& s : card.sentences) {
        if (s.state == "translating") return true;
    }
    return false;
}

bool TranscriptAssembler::upsert_live_partial(
    int64_t item_id,
    const std::string& text,
    const std::string& default_lang,
    int64_t now_ms,
    const std::string& unstable_tail,
    bool is_streaming_asr,
    bool force
) {
    if (utf8::trim(text).empty() && utf8::trim(unstable_tail).empty()) {
        return false;
    }
    const int idx = find_index_by_id(item_id);
    if (idx < 0) {
        SubtitleCard rec;
        rec.id = item_id;
        rec.role = SpeakerRole::Other;
        rec.detected_lang = default_lang;
        rec.original_text = text;
        rec.is_translating = !is_streaming_asr;
        rec.timestamp_ms = now_ms;
        rec.unstable_tail = unstable_tail;
        rec.is_streaming_asr = is_streaming_asr;
        subtitles_.push_back(std::move(rec));
        last_partial_ui_ms_[item_id] = now_ms;
        return true;
    }
    const int64_t prev_ui = last_partial_ui_ms_.count(item_id) ? last_partial_ui_ms_[item_id] : 0;
    auto& rec = subtitles_[static_cast<size_t>(idx)];
    if (force || now_ms - prev_ui >= 45 || rec.is_streaming_asr != is_streaming_asr) {
        last_partial_ui_ms_[item_id] = now_ms;
        rec.original_text = text;
        rec.unstable_tail = unstable_tail;
        rec.is_streaming_asr = is_streaming_asr;
        rec.is_translating = !is_streaming_asr;
    }
    return false;
}

bool TranscriptAssembler::upsert_live_translation_preview(
    int64_t item_id,
    const std::string& translated_preview,
    int64_t now_ms,
    bool force
) {
    const std::string clean = utf8::trim(translated_preview);
    if (clean.empty()) return false;
    const int idx = find_index_by_id(item_id);
    if (idx < 0 || !subtitles_[static_cast<size_t>(idx)].is_streaming_asr) return false;
    auto& rec = subtitles_[static_cast<size_t>(idx)];
    const int64_t prev_ui = last_partial_ui_ms_.count(item_id) ? last_partial_ui_ms_[item_id] : 0;
    if (force || now_ms - prev_ui >= 45 || !rec.translated_text.has_value()) {
        last_partial_ui_ms_[item_id] = now_ms;
        rec.translated_text = clean;
        return true;
    }
    return false;
}

bool TranscriptAssembler::discard_live_partial(int64_t item_id) {
    last_partial_ui_ms_.erase(item_id);
    const size_t prev_len = subtitles_.size();
    subtitles_.erase(
        std::remove_if(subtitles_.begin(), subtitles_.end(),
                       [item_id](const SubtitleCard& c) { return c.id == item_id; }),
        subtitles_.end()
    );
    return subtitles_.size() != prev_len;
}

bool TranscriptAssembler::upsert_live_tail(
    int64_t card_id,
    const std::string& uncommitted_text,
    const std::string& default_lang,
    int64_t now_ms,
    bool force
) {
    const std::string clean_tail = utf8::trim_start(uncommitted_text);
    const int idx = find_index_by_id(card_id);
    if (idx < 0) {
        if (clean_tail.empty()) return false;
        SubtitleCard rec;
        rec.id = card_id;
        rec.role = SpeakerRole::Other;
        rec.detected_lang = default_lang;
        rec.timestamp_ms = now_ms;
        rec.unstable_tail = clean_tail;
        rec.is_streaming_asr = true;
        subtitles_.push_back(std::move(rec));
        last_partial_ui_ms_[card_id] = now_ms;
        return true;
    }
    const int64_t prev_ui = last_partial_ui_ms_.count(card_id) ? last_partial_ui_ms_[card_id] : 0;
    auto& rec = subtitles_[static_cast<size_t>(idx)];
    if (force || now_ms - prev_ui >= 45 || !rec.is_streaming_asr) {
        last_partial_ui_ms_[card_id] = now_ms;
        rec.unstable_tail = clean_tail;
        rec.is_streaming_asr = true;
        if (!default_lang.empty() && default_lang != "und") {
            rec.detected_lang = default_lang;
        }
        return true;
    }
    return false;
}

CommitSentenceResult TranscriptAssembler::commit_sentence_to_card(const CommitSentenceParams& params) {
    const std::string clean_sentence = utf8::trim(params.sentence_text);
    if (clean_sentence.empty()) {
        return {params.card_id, std::nullopt, false};
    }

    if (params.is_new_card && params.prev_card_id > 0 && params.prev_card_id != params.card_id) {
        finish_live_card(params.prev_card_id);
    }

    if (params.role == SpeakerRole::Self) {
        const int idx = find_index_by_id(params.card_id);
        if (idx >= 0 && subtitles_[static_cast<size_t>(idx)].sentences.empty() &&
            subtitles_[static_cast<size_t>(idx)].role != SpeakerRole::Self) {
            auto& self_card = subtitles_[static_cast<size_t>(idx)];
            self_card.role = SpeakerRole::Self;
            self_card.detected_lang = params.lang;
            self_card.original_text = clean_sentence;
            self_card.unstable_tail.clear();
            self_card.is_streaming_asr = false;
            self_card.is_translating = false;
            self_card.speaker_id.clear();
            return {self_card.id, std::nullopt, true};
        }
        const int64_t self_id = (idx >= 0) ? allocate_record_id() : params.card_id;
        SubtitleCard self_card;
        self_card.id = self_id;
        self_card.role = SpeakerRole::Self;
        self_card.detected_lang = params.lang;
        self_card.original_text = clean_sentence;
        self_card.timestamp_ms = params.now_ms > 0 ? params.now_ms : params.captured_at_ms;
        subtitles_.push_back(std::move(self_card));
        return {self_id, std::nullopt, true};
    }

    int idx = find_index_by_id(params.card_id);
    if (idx < 0) {
        SubtitleCard card;
        card.id = params.card_id;
        card.role = SpeakerRole::Other;
        card.detected_lang = params.lang;
        card.is_translating = params.should_translate;
        card.speaker_id = params.speaker_id;
        card.timestamp_ms = params.now_ms > 0 ? params.now_ms : params.captured_at_ms;
        subtitles_.push_back(std::move(card));
        idx = static_cast<int>(subtitles_.size()) - 1;
    } else {
        auto& card = subtitles_[static_cast<size_t>(idx)];
        card.role = SpeakerRole::Other;
        if (!params.lang.empty() && params.lang != "und") {
            card.detected_lang = params.lang;
        }
        if (!params.speaker_id.empty()) {
            card.speaker_id = params.speaker_id;
        }
    }

    auto& card = subtitles_[static_cast<size_t>(idx)];
    std::optional<Utterance> utt;
    int64_t utt_id = 0;
    if (params.should_translate) {
        utt_id = utterance_counter_++;
        utterance_meta_[utt_id] = {"", params.captured_at_ms, params.asr_ms, params.speaker_ms};
        Utterance u;
        u.utterance_id = utt_id;
        u.record_id = card.id;
        u.sentence_idx = params.sentence_idx;
        u.run_epoch = params.run_epoch;
        u.capture_serial = params.capture_serial;
        u.text = clean_sentence;
        u.source_lang = params.lang;
        u.target_lang_code = params.target_lang_code;
        u.captured_at_ms = params.captured_at_ms;
        u.asr_ms = params.asr_ms;
        u.speaker_ms = params.speaker_ms;
        utt = std::move(u);
    }

    SubtitleSentence sent;
    sent.idx = params.sentence_idx;
    sent.source = clean_sentence;
    sent.state = params.should_translate ? "translating" : "done";
    sent.speaker_id = card.speaker_id;
    sent.start_sec = params.start_sec;
    sent.end_sec = params.end_sec;
    sent.utterance_id = utt_id;
    card.sentences.push_back(std::move(sent));
    card.original_text = join_sentence_sources(card.sentences);
    card.unstable_tail = params.is_final_turn_end ? "" : utf8::trim_start(params.remaining_tail);
    card.is_streaming_asr = !params.is_final_turn_end;
    card.is_translating = has_translating_sentence(card);
    return {card.id, std::move(utt), true};
}

bool TranscriptAssembler::finish_live_card(int64_t card_id) {
    last_partial_ui_ms_.erase(card_id);
    const int idx = find_index_by_id(card_id);
    if (idx < 0) return false;
    auto& card = subtitles_[static_cast<size_t>(idx)];
    if (card.sentences.empty() && utf8::trim(card.original_text).empty()) {
        subtitles_.erase(subtitles_.begin() + idx);
        return true;
    }
    card.unstable_tail.clear();
    card.is_streaming_asr = false;
    if (!card.sentences.empty()) {
        card.is_translating = has_translating_sentence(card);
    }
    return true;
}

bool TranscriptAssembler::backfill_card_speaker(int64_t card_id, const std::string& speaker_id) {
    const int idx = find_index_by_id(card_id);
    if (idx < 0) return false;
    auto& card = subtitles_[static_cast<size_t>(idx)];
    bool changed = false;
    if (card.speaker_id.empty()) {
        card.speaker_id = speaker_id;
        changed = true;
    }
    for (auto& s : card.sentences) {
        if (s.speaker_id.empty()) {
            s.speaker_id = speaker_id;
            changed = true;
        }
    }
    return changed;
}

Utterance TranscriptAssembler::build_utterance(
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
) {
    const int64_t utt_id = utterance_counter_++;
    utterance_meta_[utt_id] = {base_prev_translation, captured_at_ms, asr_ms, speaker_ms};
    Utterance u;
    u.utterance_id = utt_id;
    u.record_id = record_id;
    u.sentence_idx = -1;
    u.run_epoch = run_epoch;
    u.capture_serial = capture_serial;
    u.text = text;
    u.source_lang = source_lang;
    u.target_lang_code = target_lang_code;
    u.captured_at_ms = captured_at_ms;
    u.asr_ms = asr_ms;
    u.speaker_ms = speaker_ms;
    u.base_prev_translation = base_prev_translation;
    return u;
}

std::optional<Utterance> TranscriptAssembler::consume_held(const HeldFragment& h) {
    const int idx = find_index_by_id(h.record_id);
    if (idx < 0) return std::nullopt;
    const auto& rec = subtitles_[static_cast<size_t>(idx)];
    return build_utterance(
        rec.id, h.run_epoch, h.capture_serial, rec.original_text,
        h.source_lang, h.target_lang_code, h.captured_at_ms, h.asr_ms, h.speaker_ms, ""
    );
}

CommitTurnResult TranscriptAssembler::commit_turn(const CommitTurnParams& params) {
    last_partial_ui_ms_.erase(params.item_id);
    const int64_t gap_from_prev_ms =
        (last_turn_capture_ == params.capture_serial && last_turn_end_ms_ > 0)
            ? std::max<int64_t>(0, (params.turn_captured_at_ms - params.turn_dur_ms) - last_turn_end_ms_)
            : 99999;
    const std::string prev_cause = last_turn_cause_;
    last_turn_end_ms_ = params.turn_captured_at_ms;
    last_turn_capture_ = params.capture_serial;
    last_turn_cause_ = params.cause.empty() ? "silence" : params.cause;

    const int existing_idx = find_index_by_id(params.item_id);
    const bool has_existing_live = (existing_idx >= 0);
    SubtitleCard* prev_record = find_previous_committed(params.item_id);
    const bool merge_into_prev = !has_existing_live && should_merge_with_previous(
        prev_record, params.role, params.speaker_id, gap_from_prev_ms, prev_cause, params.text
    );

    // 1. Absorb into currently held same-speaker unclosed fragment
    if (held_.has_value() && merge_into_prev && prev_record &&
        held_->record_id == prev_record->id && params.should_translate) {
        prev_record->original_text = join_original_text(prev_record->original_text, params.text);
        prev_record->is_translating = true;
        if (prev_record->detected_lang == "und" && params.lang != "und") {
            prev_record->detected_lang = params.lang;
        }
        held_->run_epoch = params.run_epoch;
        held_->capture_serial = params.capture_serial;
        held_->target_lang_code = params.target_lang_code;
        held_->captured_at_ms = params.turn_captured_at_ms;
        held_->asr_ms += params.asr_ms;
        held_->speaker_ms += params.speaker_ms;
        if (held_->source_lang == "und" && params.lang != "und") {
            held_->source_lang = params.lang;
        }
        held_->armed_at_ms = params.now_ms > 0 ? params.now_ms : params.turn_captured_at_ms;

        if (is_closed_sentence(prev_record->original_text) ||
            utf8::char_count(prev_record->original_text) >= kHoldMaxChars ||
            params.pause_tail || hold_delay_ms_ <= 0) {
            auto flushed_now = consume_held(*held_);
            held_.reset();
            return {std::nullopt, std::move(flushed_now), true};
        }
        return {std::nullopt, std::nullopt, true};
    }

    // 2. Flush any previously held fragment before committing this turn
    std::optional<Utterance> flushed_held = flush_held();
    // Re-resolve indices after potential changes (none removed, just safe)
    prev_record = find_previous_committed(params.item_id);

    int active_idx = -1;
    std::string base_prev_translation;
    if (merge_into_prev && prev_record) {
        prev_record->original_text = join_original_text(prev_record->original_text, params.text);
        prev_record->is_translating = params.should_translate;
        if (prev_record->translated_text.has_value()) {
            base_prev_translation = *prev_record->translated_text;
        }
        active_idx = find_index_by_id(prev_record->id);
    } else if (existing_idx >= 0) {
        auto& existing = subtitles_[static_cast<size_t>(existing_idx)];
        existing.role = params.role;
        existing.detected_lang = params.lang;
        existing.original_text = params.text;
        existing.unstable_tail.clear();
        existing.is_streaming_asr = false;
        existing.is_translating = params.should_translate;
        existing.speaker_id = params.speaker_id;
        active_idx = existing_idx;
    } else {
        SubtitleCard rec;
        rec.id = params.item_id;
        rec.role = params.role;
        rec.detected_lang = params.lang;
        rec.original_text = params.text;
        rec.is_translating = params.should_translate;
        rec.speaker_id = params.speaker_id;
        rec.timestamp_ms = params.now_ms > 0 ? params.now_ms : params.turn_captured_at_ms;
        subtitles_.push_back(std::move(rec));
        active_idx = static_cast<int>(subtitles_.size()) - 1;
    }

    if (params.role == SpeakerRole::Self || !params.should_translate) {
        return {std::move(flushed_held), std::nullopt, true};
    }

    const auto& active = subtitles_[static_cast<size_t>(active_idx)];
    const bool can_hold =
        base_prev_translation.empty() &&
        !merge_into_prev &&
        !params.pause_tail &&
        params.cause != "maxLength" &&
        hold_delay_ms_ > 0 &&
        !is_closed_sentence(active.original_text) &&
        utf8::char_count(active.original_text) < kHoldMaxChars;

    if (can_hold) {
        HeldFragment hf;
        hf.record_id = active.id;
        hf.run_epoch = params.run_epoch;
        hf.capture_serial = params.capture_serial;
        hf.source_lang = params.lang;
        hf.target_lang_code = params.target_lang_code;
        hf.captured_at_ms = params.turn_captured_at_ms;
        hf.asr_ms = params.asr_ms;
        hf.speaker_ms = params.speaker_ms;
        hf.armed_at_ms = params.now_ms > 0 ? params.now_ms : params.turn_captured_at_ms;
        held_ = hf;
        return {std::move(flushed_held), std::nullopt, true};
    }

    const std::string text_to_translate = (merge_into_prev && prev_record) ? params.text : active.original_text;
    Utterance utt = build_utterance(
        active.id, params.run_epoch, params.capture_serial, text_to_translate,
        params.lang, params.target_lang_code, params.turn_captured_at_ms,
        params.asr_ms, params.speaker_ms, base_prev_translation
    );
    return {std::move(flushed_held), std::move(utt), true};
}

std::optional<Utterance> TranscriptAssembler::flush_held() {
    if (!held_.has_value()) return std::nullopt;
    const HeldFragment h = *held_;
    held_.reset();
    return consume_held(h);
}

std::optional<Utterance> TranscriptAssembler::flush_held_if_expired(int64_t now_ms) {
    if (!held_.has_value() || hold_delay_ms_ <= 0) return std::nullopt;
    if (now_ms - held_->armed_at_ms >= hold_delay_ms_) {
        return flush_held();
    }
    return std::nullopt;
}

void TranscriptAssembler::cancel_held() {
    held_.reset();
}

bool TranscriptAssembler::apply_translation_chunk(const TranslationChunk& chunk, int64_t now_ms) {
    const int idx = find_index_by_id(chunk.record_id);
    if (idx < 0) {
        if (chunk.final) utterance_meta_.erase(chunk.utterance_id);
        return false;
    }
    auto& record = subtitles_[static_cast<size_t>(idx)];
    const auto meta_it = utterance_meta_.find(chunk.utterance_id);
    const bool has_meta = (meta_it != utterance_meta_.end());
    const UtteranceMeta meta = has_meta ? meta_it->second : UtteranceMeta{};

    if (chunk.sentence_idx >= 0 && !record.sentences.empty()) {
        SubtitleSentence* target_sent = nullptr;
        for (auto& s : record.sentences) {
            if (s.utterance_id == chunk.utterance_id || s.idx == chunk.sentence_idx) {
                target_sent = &s;
                break;
            }
        }
        if (target_sent) {
            if (!chunk.final) {
                const int64_t prev_ui = last_partial_ui_ms_.count(chunk.utterance_id)
                                            ? last_partial_ui_ms_[chunk.utterance_id]
                                            : 0;
                if (now_ms - prev_ui >= 40) {
                    last_partial_ui_ms_[chunk.utterance_id] = now_ms;
                    target_sent->translation = chunk.text;
                    record.translated_text = join_sentence_translations(record.sentences);
                    return true;
                }
                return false;
            }
            last_partial_ui_ms_.erase(chunk.utterance_id);
            utterance_meta_.erase(chunk.utterance_id);
            target_sent->translation = chunk.text;
            target_sent->state = "done";
            const std::string merged = join_sentence_translations(record.sentences);
            if (merged.empty()) record.translated_text.reset();
            else record.translated_text = merged;
            record.is_translating = has_translating_sentence(record);
            const int64_t captured_at = has_meta ? meta.captured_at_ms : record.timestamp_ms;
            const int64_t total_sub_ms = std::max<int64_t>(0, now_ms - captured_at);
            record.latency_ms = total_sub_ms;
            record.stage_latency = {
                has_meta ? meta.asr_ms : 0,
                has_meta ? meta.speaker_ms : 0,
                chunk.translate_ms,
                chunk.tokens_per_sec,
                total_sub_ms,
                std::nullopt,
                true
            };
            return true;
        }
    }

    const std::string full_translation =
        !meta.base_prev_translation.empty() ? (meta.base_prev_translation + " " + chunk.text) : chunk.text;
    if (!chunk.final) {
        const int64_t prev_ui = last_partial_ui_ms_.count(chunk.record_id) ? last_partial_ui_ms_[chunk.record_id] : 0;
        if (now_ms - prev_ui >= 40) {
            last_partial_ui_ms_[chunk.record_id] = now_ms;
            record.translated_text = full_translation;
            return true;
        }
        return false;
    }

    last_partial_ui_ms_.erase(chunk.record_id);
    utterance_meta_.erase(chunk.utterance_id);
    const int64_t captured_at = has_meta ? meta.captured_at_ms : record.timestamp_ms;
    const int64_t total_sub_ms = std::max<int64_t>(0, now_ms - captured_at);
    record.translated_text = full_translation;
    record.is_translating = false;
    record.latency_ms = total_sub_ms;
    record.stage_latency = {
        has_meta ? meta.asr_ms : 0,
        has_meta ? meta.speaker_ms : 0,
        chunk.translate_ms,
        chunk.tokens_per_sec,
        total_sub_ms,
        std::nullopt,
        true
    };
    return true;
}

bool TranscriptAssembler::mark_translation_failed(int64_t utterance_id, int64_t record_id, int sentence_idx) {
    utterance_meta_.erase(utterance_id);
    const int idx = find_index_by_id(record_id);
    if (idx < 0) return false;
    auto& record = subtitles_[static_cast<size_t>(idx)];
    if (sentence_idx >= 0 && !record.sentences.empty()) {
        for (auto& s : record.sentences) {
            if (s.utterance_id == utterance_id || s.idx == sentence_idx) {
                s.state = "failed";
                break;
            }
        }
        record.is_translating = has_translating_sentence(record);
        return true;
    }
    record.is_translating = false;
    return true;
}

bool TranscriptAssembler::apply_speaker_revisions(const std::vector<SpeakerRevision>& revisions) {
    if (revisions.empty()) return false;
    bool changed = false;
    for (const auto& ev : revisions) {
        for (auto& card : subtitles_) {
            if (card.speaker_id == ev.from_id) {
                card.speaker_id = ev.into_id;
                changed = true;
            }
            for (auto& s : card.sentences) {
                if (s.speaker_id == ev.from_id) {
                    s.speaker_id = ev.into_id;
                    changed = true;
                }
            }
        }
    }
    return changed;
}

std::vector<SubtitleCard> TranscriptAssembler::clear_all() {
    cancel_held();
    last_partial_ui_ms_.clear();
    utterance_meta_.clear();
    reset_timing();
    std::vector<SubtitleCard> prev = std::move(subtitles_);
    subtitles_.clear();
    return prev;
}

void TranscriptAssembler::load_records(const std::vector<SubtitleCard>& records) {
    cancel_held();
    last_partial_ui_ms_.clear();
    utterance_meta_.clear();
    reset_timing();
    subtitles_ = records;
    int64_t max_id = 0;
    for (const auto& r : subtitles_) {
        if (r.id > max_id) max_id = r.id;
    }
    id_counter_ = std::max(id_counter_, max_id + 1);
}

std::string TranscriptAssembler::find_card_speaker(int64_t card_id) const {
    for (int i = static_cast<int>(subtitles_.size()) - 1; i >= 0; --i) {
        if (subtitles_[static_cast<size_t>(i)].id == card_id) {
            return subtitles_[static_cast<size_t>(i)].speaker_id;
        }
    }
    return "";
}

}  // namespace offline_ai
