#include "offline_ai/transcript_assembler.h"

#include <algorithm>

#include "offline_ai/sentence_committer.h"
#include "offline_ai/utf8_utils.h"

namespace offline_ai {

std::string TranscriptAssembler::join_original_text(const std::string& prev_text, const std::string& next_text) {
    const std::string prev = utf8::trim(prev_text), next = utf8::trim(next_text);
    if (prev.empty()) return next;
    if (next.empty()) return prev;
    const char l = prev.back(), f = next.front();
    const bool need_sp = std::isalnum(static_cast<unsigned char>(l)) || std::isalnum(static_cast<unsigned char>(f)) ||
                         l == ',' || l == ';' || l == ':' || l == '.' || l == '!' || l == '?';
    return need_sp ? (prev + " " + next) : (prev + next);
}

bool TranscriptAssembler::is_closed_sentence(const std::string& text) {
    const std::string t = utf8::trim(text);
    return !t.empty() && utf8::is_terminal_punct_cp(utf8::prev_cp(t, t.size()));
}

int TranscriptAssembler::find_index_by_id(int64_t id) const {
    for (size_t i = 0; i < subtitles_.size(); ++i) if (subtitles_[i].id == id) return static_cast<int>(i);
    return -1;
}

SubtitleSentence* TranscriptAssembler::find_sentence(SubtitleCard& card, int64_t utt_id, int sent_idx) {
    if (utt_id > 0) for (auto& s : card.sentences) if (s.utterance_id == utt_id) return &s;
    for (auto& s : card.sentences) if (s.idx == sent_idx) return &s;
    return nullptr;
}

std::string TranscriptAssembler::join_sentence_sources(const std::vector<SubtitleSentence>& sentences) {
    std::string acc;
    for (const auto& s : sentences) acc = join_original_text(acc, s.source);
    return acc;
}

std::string TranscriptAssembler::join_sentence_translations(const std::vector<SubtitleSentence>& sentences) {
    std::string acc;
    for (const auto& s : sentences) {
        const std::string t = utf8::trim(s.translation);
        if (!t.empty()) acc = acc.empty() ? t : join_original_text(acc, t);
    }
    return acc;
}

bool TranscriptAssembler::has_translating_sentence(const SubtitleCard& card) {
    for (const auto& s : card.sentences) if (s.state == "translating") return true;
    return false;
}

bool TranscriptAssembler::discard_live_partial(int64_t item_id) {
    last_partial_ui_ms_.erase(item_id);
    const size_t prev = subtitles_.size();
    subtitles_.erase(std::remove_if(subtitles_.begin(), subtitles_.end(),
                                    [item_id](const SubtitleCard& c) { return c.id == item_id; }), subtitles_.end());
    return subtitles_.size() != prev;
}

bool TranscriptAssembler::upsert_live_tail(int64_t card_id, const std::string& uncommitted_text,
                                           const std::string& default_lang, int64_t now_ms, bool force) {
    const std::string tail = utf8::trim_start(uncommitted_text);
    const int idx = find_index_by_id(card_id);
    if (idx < 0) {
        if (tail.empty()) return false;
        SubtitleCard rec;
        rec.id = card_id; rec.role = SpeakerRole::Other; rec.detected_lang = default_lang;
        rec.timestamp_ms = now_ms; rec.unstable_tail = tail; rec.is_streaming_asr = true;
        subtitles_.push_back(std::move(rec));
        last_partial_ui_ms_[card_id] = now_ms;
        return true;
    }
    const int64_t prev_ui = last_partial_ui_ms_.count(card_id) ? last_partial_ui_ms_[card_id] : 0;
    auto& rec = subtitles_[static_cast<size_t>(idx)];
    if (!force && now_ms - prev_ui < 45 && rec.is_streaming_asr) return false;
    last_partial_ui_ms_[card_id] = now_ms;
    rec.unstable_tail = tail;
    rec.is_streaming_asr = true;
    if (!default_lang.empty() && default_lang != "und") rec.detected_lang = default_lang;
    return true;
}

CommitSentenceResult TranscriptAssembler::commit_sentence_to_card(const CommitSentenceParams& params) {
    const std::string clean = utf8::trim(params.sentence_text);
    if (clean.empty()) return {params.card_id, std::nullopt, false};
    if (params.is_new_card && params.prev_card_id > 0 && params.prev_card_id != params.card_id)
        finish_live_card(params.prev_card_id);

    auto insert_card = [&](SubtitleCard&& card) -> int {
        if (params.is_new_card && params.prev_card_id > 0 && params.prev_card_id != card.id) {
            const int prev_idx = find_index_by_id(params.prev_card_id);
            if (prev_idx >= 0) {
                size_t pos = static_cast<size_t>(prev_idx + 1);
                while (pos < subtitles_.size() && !subtitles_[pos].is_streaming_asr &&
                       subtitles_[pos].timestamp_ms <= card.timestamp_ms) ++pos;
                if (pos < subtitles_.size()) {
                    subtitles_.insert(subtitles_.begin() + static_cast<ptrdiff_t>(pos), std::move(card));
                    return static_cast<int>(pos);
                }
            }
        }
        subtitles_.push_back(std::move(card));
        return static_cast<int>(subtitles_.size()) - 1;
    };

    if (params.role == SpeakerRole::Self) {
        const int idx = find_index_by_id(params.card_id);
        if (idx >= 0 && subtitles_[static_cast<size_t>(idx)].sentences.empty() &&
            subtitles_[static_cast<size_t>(idx)].role != SpeakerRole::Self) {
            auto& sc = subtitles_[static_cast<size_t>(idx)];
            sc.role = SpeakerRole::Self; sc.detected_lang = params.lang; sc.original_text = clean;
            sc.unstable_tail.clear(); sc.is_streaming_asr = false; sc.is_translating = false; sc.speaker_id.clear();
            return {sc.id, std::nullopt, true};
        }
        const int64_t sid = (idx >= 0) ? allocate_record_id() : params.card_id;
        SubtitleCard sc;
        sc.id = sid; sc.role = SpeakerRole::Self; sc.detected_lang = params.lang;
        sc.original_text = clean; sc.timestamp_ms = params.now_ms > 0 ? params.now_ms : params.captured_at_ms;
        insert_card(std::move(sc));
        return {sid, std::nullopt, true};
    }

    int idx = find_index_by_id(params.card_id);
    if (idx < 0) {
        SubtitleCard card;
        card.id = params.card_id; card.role = SpeakerRole::Other; card.detected_lang = params.lang;
        card.is_translating = params.should_translate; card.speaker_id = params.speaker_id;
        card.timestamp_ms = params.now_ms > 0 ? params.now_ms : params.captured_at_ms;
        idx = insert_card(std::move(card));
    } else {
        auto& card = subtitles_[static_cast<size_t>(idx)];
        card.role = SpeakerRole::Other;
        if (!params.lang.empty() && params.lang != "und") card.detected_lang = params.lang;
        if (!params.speaker_id.empty()) card.speaker_id = params.speaker_id;
    }

    auto& card = subtitles_[static_cast<size_t>(idx)];
    int sidx = params.sentence_idx;
    if (!card.sentences.empty() && sidx <= card.sentences.back().idx) sidx = card.sentences.back().idx + 1;

    std::optional<Utterance> utt;
    int64_t utt_id = 0;
    if (params.should_translate) {
        utt_id = utterance_counter_++;
        utterance_meta_[utt_id] = {params.captured_at_ms, params.asr_ms, params.speaker_ms};
        Utterance u;
        u.utterance_id = utt_id; u.record_id = card.id; u.sentence_idx = sidx;
        u.run_epoch = params.run_epoch; u.record_serial = params.record_serial;
        u.capture_serial = params.capture_serial; u.playback_serial = params.playback_serial;
        u.text = clean; u.source_lang = params.lang; u.target_lang_code = params.target_lang_code;
        u.captured_at_ms = params.captured_at_ms; u.asr_ms = params.asr_ms; u.speaker_ms = params.speaker_ms;
        utt = std::move(u);
    }

    SubtitleSentence sent{sidx, clean, "", params.should_translate ? "translating" : "done",
                          card.speaker_id, params.start_sec, params.end_sec, utt_id};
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
    if (!card.sentences.empty()) card.is_translating = has_translating_sentence(card);
    return true;
}

bool TranscriptAssembler::backfill_card_speaker(int64_t card_id, const std::string& speaker_id) {
    const int idx = find_index_by_id(card_id);
    if (idx < 0) return false;
    auto& card = subtitles_[static_cast<size_t>(idx)];
    bool changed = false;
    if (card.speaker_id.empty()) { card.speaker_id = speaker_id; changed = true; }
    for (auto& s : card.sentences) if (s.speaker_id.empty()) { s.speaker_id = speaker_id; changed = true; }
    return changed;
}

bool TranscriptAssembler::is_card_at_tail(int64_t card_id) const {
    if (card_id <= 0) return false;
    for (int i = static_cast<int>(subtitles_.size()) - 1; i >= 0; --i) {
        const auto& c = subtitles_[static_cast<size_t>(i)];
        if (c.is_streaming_asr && c.sentences.empty() && utf8::trim(c.original_text).empty()) continue;
        return c.id == card_id;
    }
    return false;
}

size_t TranscriptAssembler::card_char_count(int64_t card_id) const {
    const int idx = find_index_by_id(card_id);
    return idx < 0 ? 0 : utf8::char_count(subtitles_[static_cast<size_t>(idx)].original_text);
}

bool TranscriptAssembler::merge_continuation_into_sentence(
    int64_t card_id, int sentence_idx, const std::string& extra_source, double new_end_sec,
    int64_t new_captured_at_ms, int64_t add_asr_ms, int64_t add_speaker_ms, std::string& out_merged_source) {
    const std::string extra = utf8::trim(extra_source);
    const int idx = extra.empty() ? -1 : find_index_by_id(card_id);
    if (idx < 0) return false;
    auto& card = subtitles_[static_cast<size_t>(idx)];
    SubtitleSentence* sp = find_sentence(card, 0, sentence_idx);
    if (!sp) return false;
    std::string base = utf8::trim(sp->source), probe = base;
    const bool stripped_dot = !probe.empty() && probe.back() == '.' && (probe.size() < 2 || probe[probe.size() - 2] != '.');
    if (stripped_dot) { probe.pop_back(); probe = utf8::trim(probe); }
    auto is_w = [](char c) { return (c >= 'A' && c <= 'Z') || (c >= 'a' && c <= 'z') || c == '\''; };
    size_t bs = probe.size(), ee = 0;
    while (bs > 0 && is_w(probe[bs - 1])) --bs;
    while (ee < extra.size() && is_w(extra[ee])) ++ee;
    if (bs < probe.size() && ee > 0 &&
        utf8::ascii_tolower(probe.substr(bs)) == utf8::ascii_tolower(extra.substr(0, ee))) {
        base = utf8::trim(probe.substr(0, bs));
    } else if (stripped_dot && (SentenceCommitter::is_tail_syntactically_incomplete(base) ||
                                (!extra.empty() && std::islower(static_cast<unsigned char>(extra[0]))))) {
        base = probe;
    }
    sp->source = join_original_text(base, extra);
    sp->end_sec = std::max(sp->end_sec, new_end_sec);
    sp->state = "translating";
    if (sp->utterance_id > 0) {
        auto it = utterance_meta_.find(sp->utterance_id);
        if (it != utterance_meta_.end()) {
            it->second.captured_at_ms = std::max(it->second.captured_at_ms, new_captured_at_ms);
            it->second.asr_ms += add_asr_ms; it->second.speaker_ms += add_speaker_ms;
        }
    }
    card.original_text = join_sentence_sources(card.sentences);
    card.is_translating = has_translating_sentence(card);
    out_merged_source = sp->source;
    return true;
}

bool TranscriptAssembler::apply_translation_chunk(const TranslationChunk& chunk, int64_t now_ms) {
    const int idx = find_index_by_id(chunk.record_id);
    if (idx < 0) { if (chunk.final) utterance_meta_.erase(chunk.utterance_id); return false; }
    auto& rec = subtitles_[static_cast<size_t>(idx)];
    const auto mit = utterance_meta_.find(chunk.utterance_id);
    const bool has_meta = (mit != utterance_meta_.end());
    const UtteranceMeta meta = has_meta ? mit->second : UtteranceMeta{};
    SubtitleSentence* target = (chunk.sentence_idx >= 0 && !rec.sentences.empty())
                                   ? find_sentence(rec, chunk.utterance_id, chunk.sentence_idx) : nullptr;
    const int64_t throttle_key = target ? chunk.utterance_id : chunk.record_id;
    if (!chunk.final) {
        const int64_t prev_ui = last_partial_ui_ms_.count(throttle_key) ? last_partial_ui_ms_[throttle_key] : 0;
        if (now_ms - prev_ui < 40) return false;
        last_partial_ui_ms_[throttle_key] = now_ms;
        if (target) { target->translation = chunk.text; rec.translated_text = join_sentence_translations(rec.sentences); }
        else { rec.translated_text = chunk.text; }
        return true;
    }
    last_partial_ui_ms_.erase(throttle_key);
    utterance_meta_.erase(chunk.utterance_id);
    if (target) {
        target->translation = chunk.text; target->state = "done";
        const std::string merged = join_sentence_translations(rec.sentences);
        if (merged.empty()) rec.translated_text.reset(); else rec.translated_text = merged;
        rec.is_translating = has_translating_sentence(rec);
    } else {
        rec.translated_text = chunk.text; rec.is_translating = false;
    }
    const int64_t total_ms = std::max<int64_t>(0, now_ms - (has_meta ? meta.captured_at_ms : rec.timestamp_ms));
    rec.latency_ms = total_ms;
    rec.stage_latency = {has_meta ? meta.asr_ms : 0, has_meta ? meta.speaker_ms : 0,
                         chunk.translate_ms, total_ms, chunk.tokens_per_sec, std::nullopt, true};
    return true;
}

bool TranscriptAssembler::mark_translation_failed(int64_t utterance_id, int64_t record_id, int sentence_idx) {
    utterance_meta_.erase(utterance_id);
    const int idx = find_index_by_id(record_id);
    if (idx < 0) return false;
    auto& rec = subtitles_[static_cast<size_t>(idx)];
    if (sentence_idx >= 0 && !rec.sentences.empty()) {
        if (auto* s = find_sentence(rec, utterance_id, sentence_idx)) s->state = "failed";
        rec.is_translating = has_translating_sentence(rec);
    } else {
        rec.is_translating = false;
    }
    return true;
}

bool TranscriptAssembler::apply_speaker_revisions(const std::vector<SpeakerRevision>& revisions) {
    bool changed = false;
    for (const auto& ev : revisions) {
        for (auto& card : subtitles_) {
            if (card.speaker_id == ev.from_id) { card.speaker_id = ev.into_id; changed = true; }
            for (auto& s : card.sentences) if (s.speaker_id == ev.from_id) { s.speaker_id = ev.into_id; changed = true; }
        }
    }
    return changed;
}

std::vector<SubtitleCard> TranscriptAssembler::clear_all() {
    last_partial_ui_ms_.clear(); utterance_meta_.clear();
    std::vector<SubtitleCard> prev = std::move(subtitles_);
    subtitles_.clear();
    return prev;
}

void TranscriptAssembler::load_records(const std::vector<SubtitleCard>& records) {
    last_partial_ui_ms_.clear(); utterance_meta_.clear();
    subtitles_ = records;
    int64_t max_id = 0;
    for (const auto& r : subtitles_) max_id = std::max(max_id, r.id);
    id_counter_ = std::max(id_counter_, max_id + 1);
}

std::string TranscriptAssembler::find_card_speaker(int64_t card_id) const {
    const int idx = find_index_by_id(card_id);
    return idx >= 0 ? subtitles_[static_cast<size_t>(idx)].speaker_id : "";
}

}  // namespace offline_ai
