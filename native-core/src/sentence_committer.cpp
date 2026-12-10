#include "offline_ai/sentence_committer.h"

#include <algorithm>
#include <cmath>
#include <unordered_set>
#include <utility>

#include "offline_ai/utf8_utils.h"

namespace offline_ai {

namespace {

constexpr int kMinEnglishWords = 3;
constexpr int kMinCjkChars = 4;

const std::unordered_set<std::string>& abbreviations() {
    static const std::unordered_set<std::string> kSet = {
        "mr", "mrs", "ms", "mister", "dr", "prof", "sr", "jr", "st",
        "vs", "etc", "inc", "ltd", "co", "corp", "no", "fig",
        "vol", "approx", "dept", "est", "gov", "gen", "sen", "rep",
        "jan", "feb", "mar", "apr", "jun", "jul", "aug", "sep", "sept", "oct", "nov", "dec",
        "u.s", "u.s.a", "u.k", "e.g", "i.e", "ph.d", "a.m", "p.m", "m.d", "b.c", "a.d"
    };
    return kSet;
}

const std::unordered_set<std::string>& dangling_words() {
    static const std::unordered_set<std::string> kSet = {
        "mister", "the", "a", "an", "of", "to", "for", "with",
        "and", "or", "but", "whether", "because", "which", "who",
        "it's", "he's", "she's", "we're", "they're", "there's",
        "million", "billion", "thousand", "hundred",
        "my", "your", "our", "their", "his", "her", "this", "these", "those"
    };
    return kSet;
}

std::pair<int, int> count_sentence_units(const std::string& text) {
    int cjk_count = 0;
    int latin_words = 0;
    bool in_latin = false;
    size_t pos = 0;
    while (pos < text.size()) {
        const uint32_t cp = utf8::next_cp(text, pos);
        if (utf8::is_cjk_cp(cp)) {
            ++cjk_count;
            in_latin = false;
        } else if (utf8::is_latin_word_cp(cp)) {
            if (!in_latin) {
                ++latin_words;
                in_latin = true;
            }
        } else {
            in_latin = false;
        }
    }
    return {latin_words, cjk_count};
}

bool meets_min_sentence_length(const std::string& text) {
    const auto [latin_words, cjk_chars] = count_sentence_units(text);
    return latin_words >= kMinEnglishWords || cjk_chars >= kMinCjkChars || (latin_words * 2 + cjk_chars) >= 6;
}

bool is_non_boundary_dot(
    const std::string& slice,
    size_t dot_byte_pos,
    const std::string& full_text,
    size_t abs_dot_byte_pos
) {
    const uint32_t prev_cp = dot_byte_pos > 0 ? utf8::prev_cp(slice, dot_byte_pos) : 0;
    const uint32_t next_cp = (abs_dot_byte_pos + 1 < full_text.size())
                                 ? utf8::peek_cp(full_text, abs_dot_byte_pos + 1)
                                 : 0;

    if (utf8::is_ascii_digit(prev_cp) && utf8::is_ascii_digit(next_cp)) {
        return true;
    }
    if (next_cp == '.') {
        return true;
    }
    if (utf8::is_ascii_alpha(next_cp)) {
        return true;
    }

    size_t start = dot_byte_pos;
    while (start > 0) {
        const char c = slice[start - 1];
        if ((c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') || c == '.') {
            --start;
        } else {
            break;
        }
    }
    const std::string token = utf8::ascii_tolower(slice.substr(start, dot_byte_pos - start));
    if (token.empty()) return false;
    if (abbreviations().count(token) > 0) return true;

    if (token.size() == 1 && token[0] >= 'a' && token[0] <= 'z') {
        const char char_before = start > 0 ? slice[start - 1] : '\0';
        if (next_cp == ' ' && abs_dot_byte_pos + 2 < full_text.size()) {
            const char after_space = full_text[abs_dot_byte_pos + 2];
            if (after_space >= 'A' && after_space <= 'Z' && (char_before == '\0' || char_before == ' ')) {
                return true;
            }
        }
    }
    return false;
}

size_t word_safe_lcp_bytes(const std::string& a, const std::string& b) {
    size_t pos_a = 0;
    size_t pos_b = 0;
    while (pos_a < a.size() && pos_b < b.size()) {
        size_t nb_a = 0;
        size_t nb_b = 0;
        const uint32_t cp_a = utf8::peek_cp(a, pos_a, &nb_a);
        const uint32_t cp_b = utf8::peek_cp(b, pos_b, &nb_b);
        if (cp_a != cp_b || nb_a != nb_b) break;
        pos_a += nb_a;
        pos_b += nb_b;
    }
    size_t i = pos_a;
    if (i == 0 || (i == a.size() && i == b.size())) {
        return i;
    }
    const uint32_t prev = utf8::prev_cp(a, i);
    const bool diverged_mid_word =
        utf8::is_latin_word_cp(prev) &&
        ((i < a.size() && utf8::is_latin_word_cp(utf8::peek_cp(a, i))) ||
         (i < b.size() && utf8::is_latin_word_cp(utf8::peek_cp(b, i))));
    if (diverged_mid_word) {
        while (i > 0) {
            size_t ps = 0;
            const uint32_t pcp = utf8::prev_cp(a, i, &ps);
            if (!utf8::is_latin_word_cp(pcp)) break;
            i = ps;
        }
    }
    return i;
}

bool ends_with_dangling_word(const std::string& candidate) {
    size_t end = candidate.size();
    while (end > 0) {
        size_t ps = 0;
        const uint32_t cp = utf8::prev_cp(candidate, end, &ps);
        if (utf8::is_ws_cp(cp) || utf8::is_terminal_punct_cp(cp) || utf8::is_closing_wrapper_cp(cp) || cp == ']') {
            end = ps;
        } else {
            break;
        }
    }
    size_t start = end;
    while (start > 0) {
        const char c = candidate[start - 1];
        if ((c >= 'A' && c <= 'Z') || (c >= 'a' && c <= 'z') || c == '\'') {
            --start;
        } else {
            break;
        }
    }
    if (start == end) return false;
    const std::string word = utf8::ascii_tolower(candidate.substr(start, end - start));
    return dangling_words().count(word) > 0;
}

std::vector<size_t> find_sentence_end_offsets(
    const std::string& slice,
    const std::string& full_text,
    size_t slice_start_offset,
    bool enforce_min_length,
    bool mid_stream_strict
) {
    std::vector<size_t> ends;
    size_t seg_start = 0;
    size_t i = 0;
    while (i < slice.size()) {
        size_t nb = 0;
        const uint32_t cp = utf8::peek_cp(slice, i, &nb);
        if (!utf8::is_terminal_punct_cp(cp)) {
            i += nb;
            continue;
        }
        const size_t abs_idx = slice_start_offset + i;
        if (cp == '.' && is_non_boundary_dot(slice, i, full_text, abs_idx)) {
            i += nb;
            continue;
        }
        size_t end_idx = i + nb;
        while (end_idx < slice.size()) {
            size_t eb = 0;
            const uint32_t ecp = utf8::peek_cp(slice, end_idx, &eb);
            if (ecp == '!' || ecp == '?' || ecp == 0xFF01 || ecp == 0xFF1F) {
                end_idx += eb;
            } else {
                break;
            }
        }
        while (end_idx < slice.size()) {
            size_t eb = 0;
            const uint32_t ecp = utf8::peek_cp(slice, end_idx, &eb);
            if (utf8::is_closing_wrapper_cp(ecp)) {
                end_idx += eb;
            } else {
                break;
            }
        }

        if (mid_stream_strict) {
            size_t after_ws = end_idx;
            while (after_ws < slice.size()) {
                size_t wb = 0;
                const uint32_t wcp = utf8::peek_cp(slice, after_ws, &wb);
                if (!utf8::is_ws_cp(wcp)) break;
                after_ws += wb;
            }
            if (after_ws >= slice.size()) {
                i = end_idx;
                continue;
            }
        }

        const std::string candidate = utf8::trim(slice.substr(seg_start, end_idx - seg_start));
        if (!candidate.empty() &&
            (!enforce_min_length || meets_min_sentence_length(candidate)) &&
            (!mid_stream_strict || !ends_with_dangling_word(candidate))) {
            ends.push_back(end_idx);
            seg_start = end_idx;
            while (seg_start < slice.size()) {
                size_t wb = 0;
                const uint32_t wcp = utf8::peek_cp(slice, seg_start, &wb);
                if (!utf8::is_ws_cp(wcp)) break;
                seg_start += wb;
            }
        }
        i = end_idx;
    }
    return ends;
}

std::vector<std::string> normalize_token_list(const std::string& text) {
    std::vector<std::string> out;
    std::string buf;
    size_t pos = 0;
    while (pos < text.size()) {
        size_t nb = 0;
        const uint32_t cp = utf8::peek_cp(text, pos, &nb);
        if (utf8::is_cjk_cp(cp)) {
            if (!buf.empty()) {
                out.push_back(utf8::ascii_tolower(buf));
                buf.clear();
            }
            out.push_back(text.substr(pos, nb));
        } else if (utf8::is_latin_word_cp(cp)) {
            buf.append(text, pos, nb);
        } else if (!buf.empty()) {
            out.push_back(utf8::ascii_tolower(buf));
            buf.clear();
        }
        pos += nb;
    }
    if (!buf.empty()) {
        out.push_back(utf8::ascii_tolower(buf));
    }
    return out;
}

std::string extract_tail_after_committed(const std::string& committed_text, const std::string& final_text) {
    if (committed_text.empty()) {
        return utf8::trim(final_text);
    }
    if (utf8::starts_with(final_text, committed_text)) {
        return utf8::trim(final_text.substr(committed_text.size()));
    }
    const std::string trimmed_committed = utf8::trim(committed_text);
    const std::string trimmed_final = utf8::trim(final_text);
    if (utf8::starts_with(trimmed_final, trimmed_committed)) {
        return utf8::trim(trimmed_final.substr(trimmed_committed.size()));
    }
    const std::vector<std::string> committed_tokens = normalize_token_list(trimmed_committed);
    if (committed_tokens.empty()) {
        return trimmed_final;
    }

    size_t skipped = 0;
    bool in_latin = false;
    size_t cut_pos = 0;
    size_t pos = 0;
    while (pos < trimmed_final.size()) {
        size_t nb = 0;
        const uint32_t cp = utf8::peek_cp(trimmed_final, pos, &nb);
        if (utf8::is_cjk_cp(cp)) {
            if (in_latin) in_latin = false;
            ++skipped;
            cut_pos = pos + nb;
            if (skipped >= committed_tokens.size()) break;
        } else if (utf8::is_latin_word_cp(cp)) {
            if (!in_latin) {
                in_latin = true;
                ++skipped;
            }
            cut_pos = pos + nb;
        } else {
            if (in_latin) {
                in_latin = false;
                if (skipped >= committed_tokens.size()) {
                    cut_pos = pos;
                    while (cut_pos < trimmed_final.size()) {
                        size_t eb = 0;
                        const uint32_t ecp = utf8::peek_cp(trimmed_final, cut_pos, &eb);
                        if (utf8::is_terminal_punct_cp(ecp) || utf8::is_closing_wrapper_cp(ecp)) {
                            cut_pos += eb;
                        } else {
                            break;
                        }
                    }
                    break;
                }
            }
        }
        pos += nb;
    }
    if (skipped < committed_tokens.size()) {
        return "";
    }
    while (cut_pos < trimmed_final.size()) {
        size_t eb = 0;
        const uint32_t ecp = utf8::peek_cp(trimmed_final, cut_pos, &eb);
        if (utf8::is_terminal_punct_cp(ecp) || utf8::is_closing_wrapper_cp(ecp)) {
            cut_pos += eb;
        } else {
            break;
        }
    }
    return utf8::trim(trimmed_final.substr(cut_pos));
}

struct PendingBatchItem {
    std::string text;
    size_t abs_end = 0;
    double raw_end_sec = 0.0;
};

}  // namespace

SentenceCommitter::SentenceCommitter(int turn_id) : turn_id_(turn_id) {}

SoftResetHint SentenceCommitter::get_soft_reset_hint() const {
    const double est = (last_committed_boundary_est_sec_ > base_time_sec_)
                           ? last_committed_boundary_est_sec_
                           : last_committed_end_sec_;
    const double min_cand = (last_committed_boundary_min_sec_ > base_time_sec_)
                                ? last_committed_boundary_min_sec_
                                : (est - 0.45);
    const double min_search = std::max(base_time_sec_ + 0.5, std::min(min_cand, est - 0.45));
    const double max_search = std::min(last_committed_end_sec_ + 0.10, est + 0.20);
    return {est, min_search, std::max(min_search, max_search)};
}

void SentenceCommitter::rebase_after_soft_reset(
    double new_base_sec,
    const std::string& last_committed_sentence
) {
    base_time_sec_ = std::max(base_time_sec_, new_base_sec);
    last_committed_end_sec_ = base_time_sec_;
    last_committed_boundary_est_sec_ = base_time_sec_;
    last_committed_boundary_min_sec_ = base_time_sec_;
    committed_text_.clear();
    stripped_echo_prefix_.clear();
    prev_live_text_.clear();
    prev_live_audio_sec_ = base_time_sec_;
    first_seen_punct_map_.clear();
    ++soft_reset_count_;
    const std::vector<std::string> tail_tokens = normalize_token_list(last_committed_sentence);
    soft_reset_tail_words_.clear();
    if (!tail_tokens.empty()) {
        const size_t start = tail_tokens.size() > 5 ? (tail_tokens.size() - 5) : 0;
        soft_reset_tail_words_.assign(tail_tokens.begin() + static_cast<ptrdiff_t>(start), tail_tokens.end());
    }
}

SentenceCommitter::EchoStripResult SentenceCommitter::strip_soft_reset_boundary_echo(
    const std::string& text
) const {
    if (soft_reset_tail_words_.empty() || text.empty()) {
        return {"", text};
    }
    size_t pos = 0;
    size_t chars = 0;
    size_t punct_pos = std::string::npos;
    size_t punct_bytes = 0;
    bool is_comma_punct = false;
    while (pos < text.size() && chars < 48) {
        size_t nb = 0;
        const uint32_t cp = utf8::peek_cp(text, pos, &nb);
        if (utf8::is_terminal_punct_cp(cp)) {
            punct_pos = pos;
            punct_bytes = nb;
            is_comma_punct = false;
            break;
        }
        if (cp == ',' || cp == 0xFF0C /* ， */) {
            punct_pos = pos;
            punct_bytes = nb;
            is_comma_punct = true;
            break;
        }
        pos += nb;
        ++chars;
    }
    if (punct_pos == std::string::npos) {
        return {"", text};
    }

    size_t after_end = punct_pos + punct_bytes;
    while (after_end < text.size()) {
        size_t eb = 0;
        const uint32_t ecp = utf8::peek_cp(text, after_end, &eb);
        if (utf8::is_terminal_punct_cp(ecp) || utf8::is_closing_wrapper_cp(ecp)) {
            after_end += eb;
        } else {
            break;
        }
    }

    const std::vector<std::string> prefix_tokens = normalize_token_list(text.substr(0, punct_pos));
    const size_t min_tokens = is_comma_punct ? 2 : 1;
    if (prefix_tokens.size() < min_tokens || prefix_tokens.size() > 4 ||
        prefix_tokens.size() > soft_reset_tail_words_.size()) {
        return {"", text};
    }
    const size_t offset = soft_reset_tail_words_.size() - prefix_tokens.size();
    for (size_t k = 0; k < prefix_tokens.size(); ++k) {
        if (prefix_tokens[k] != soft_reset_tail_words_[offset + k]) {
            return {"", text};
        }
    }
    while (after_end < text.size()) {
        size_t wb = 0;
        const uint32_t wcp = utf8::peek_cp(text, after_end, &wb);
        if (!utf8::is_ws_cp(wcp)) break;
        after_end += wb;
    }
    return {text.substr(0, after_end), text.substr(after_end)};
}

std::string SentenceCommitter::remove_boundary_echo_prefix(
    const std::string& trimmed_start,
    bool update_stored
) {
    if (!committed_text_.empty()) {
        if (!stripped_echo_prefix_.empty() && utf8::starts_with(trimmed_start, stripped_echo_prefix_)) {
            return utf8::trim_start(trimmed_start.substr(stripped_echo_prefix_.size()));
        }
        return trimmed_start;
    }
    if (!soft_reset_tail_words_.empty()) {
        const EchoStripResult stripped = strip_soft_reset_boundary_echo(trimmed_start);
        if (update_stored) {
            stripped_echo_prefix_ = stripped.stripped_prefix;
        }
        return stripped.cleaned_text;
    }
    if (!stripped_echo_prefix_.empty() && utf8::starts_with(trimmed_start, stripped_echo_prefix_)) {
        return utf8::trim_start(trimmed_start.substr(stripped_echo_prefix_.size()));
    }
    return trimmed_start;
}

std::string SentenceCommitter::remove_boundary_echo_prefix_const(const std::string& trimmed_start) const {
    if (!committed_text_.empty()) {
        if (!stripped_echo_prefix_.empty() && utf8::starts_with(trimmed_start, stripped_echo_prefix_)) {
            return utf8::trim_start(trimmed_start.substr(stripped_echo_prefix_.size()));
        }
        return trimmed_start;
    }
    if (!soft_reset_tail_words_.empty()) {
        return strip_soft_reset_boundary_echo(trimmed_start).cleaned_text;
    }
    if (!stripped_echo_prefix_.empty() && utf8::starts_with(trimmed_start, stripped_echo_prefix_)) {
        return utf8::trim_start(trimmed_start.substr(stripped_echo_prefix_.size()));
    }
    return trimmed_start;
}

std::string SentenceCommitter::extract_live_preview_tail(const std::string& raw_live_text) const {
    const std::string clean_full = remove_boundary_echo_prefix_const(utf8::trim_start(raw_live_text));
    if (committed_text_.empty()) return clean_full;
    if (utf8::starts_with(clean_full, committed_text_)) {
        return utf8::trim_start(clean_full.substr(committed_text_.size()));
    }
    const std::string trim_committed = utf8::trim(committed_text_);
    if (utf8::starts_with(clean_full, trim_committed)) {
        return utf8::trim_start(clean_full.substr(trim_committed.size()));
    }
    return "";
}

SentenceCommitUpdate SentenceCommitter::on_partial(
    const std::string& raw_live_text,
    double stream_audio_sec
) {
    const double abs_audio_sec = base_time_sec_ + std::max(0.0, stream_audio_sec);
    const std::string live_text = remove_boundary_echo_prefix(utf8::trim_start(raw_live_text), true);
    if (live_text.empty()) {
        return {{}, committed_text_, ""};
    }

    const size_t base_offset = utf8::starts_with(live_text, committed_text_) ? committed_text_.size() : 0;

    // 1. Record first-seen audio timestamps & acoustic boundary estimates for punctuation marks.
    const std::vector<size_t> preview_ends = find_sentence_end_offsets(
        live_text.substr(base_offset),
        live_text,
        base_offset,
        false,
        false
    );
    const double prev_ref_sec = (prev_live_audio_sec_ > base_time_sec_) ? prev_live_audio_sec_ : base_time_sec_;
    const double hop_span_sec = std::max(0.2, abs_audio_sec - prev_ref_sec);
    for (size_t pe : preview_ends) {
        const size_t abs_end = base_offset + pe;
        if (first_seen_punct_map_.find(abs_end) == first_seen_punct_map_.end()) {
            const std::string trailing = utf8::trim(live_text.substr(abs_end));
            const auto [latin_cnt, cjk_cnt] = count_sentence_units(trailing);
            const double est_tail_sec = latin_cnt * 0.28 + cjk_cnt * 0.20;
            const double clamped_tail_sec = std::min(std::max(0.0, hop_span_sec - 0.10), est_tail_sec);
            const double est_boundary_sec = std::max(last_committed_end_sec_, abs_audio_sec - clamped_tail_sec);
            first_seen_punct_map_[abs_end] = {abs_audio_sec, prev_ref_sec, est_boundary_sec};
        }
    }

    // 2. LocalAgreement-2 across consecutive partials
    std::vector<CommittedSentence> newly_committed;
    if (!prev_live_text_.empty() && utf8::starts_with(live_text, committed_text_)) {
        const size_t lcp_len = word_safe_lcp_bytes(prev_live_text_, live_text);
        const size_t agreed_len = std::max(committed_text_.size(), lcp_len);
        const std::string agreed_tail = live_text.substr(committed_text_.size(), agreed_len - committed_text_.size());

        const std::vector<size_t> confirmed_ends = find_sentence_end_offsets(
            agreed_tail,
            live_text,
            committed_text_.size(),
            true,
            true
        );

        std::vector<PendingBatchItem> batch;
        size_t local_start = 0;
        const size_t base_committed_len = committed_text_.size();
        for (size_t end_in_tail : confirmed_ends) {
            const std::string sent_text = utf8::trim(agreed_tail.substr(local_start, end_in_tail - local_start));
            local_start = end_in_tail;
            if (sent_text.empty()) continue;
            const size_t abs_end = base_committed_len + end_in_tail;
            const auto obs_it = first_seen_punct_map_.find(abs_end);
            const double fallback_sec = (prev_live_audio_sec_ > base_time_sec_) ? prev_live_audio_sec_ : abs_audio_sec;
            const double raw_end_sec = std::min(
                abs_audio_sec,
                obs_it != first_seen_punct_map_.end() ? obs_it->second.first_seen_sec : fallback_sec
            );
            batch.push_back({sent_text, abs_end, raw_end_sec});
        }

        if (batch.size() == 1) {
            const auto& item = batch[0];
            const double start_sec = last_committed_end_sec_;
            const double end_sec = std::max(start_sec + 0.1, item.raw_end_sec);
            newly_committed.push_back({turn_id_, next_sentence_idx_++, item.text, start_sec, end_sec});
            committed_text_ = live_text.substr(0, item.abs_end);
            last_committed_end_sec_ = end_sec;
            const auto last_obs = first_seen_punct_map_.find(item.abs_end);
            last_committed_boundary_est_sec_ =
                last_obs != first_seen_punct_map_.end() ? last_obs->second.est_boundary_sec : end_sec;
            last_committed_boundary_min_sec_ =
                last_obs != first_seen_punct_map_.end() ? last_obs->second.prev_step_sec
                                                        : std::max(base_time_sec_, end_sec - 0.5);
            soft_reset_tail_words_.clear();
        } else if (batch.size() > 1) {
            size_t idx = 0;
            while (idx < batch.size()) {
                size_t run_end = idx;
                while (run_end + 1 < batch.size() &&
                       std::abs(batch[run_end + 1].raw_end_sec - batch[idx].raw_end_sec) < 0.35) {
                    ++run_end;
                }
                const double span_start = last_committed_end_sec_;
                const double span_end = std::max(
                    span_start + 0.2 * static_cast<double>(run_end - idx + 1),
                    batch[run_end].raw_end_sec
                );
                const double span_dur = span_end - span_start;
                double run_chars = 0.0;
                for (size_t j = idx; j <= run_end; ++j) {
                    run_chars += static_cast<double>(std::max<size_t>(1, utf8::char_count(batch[j].text)));
                }
                double cur_sec = span_start;
                for (size_t j = idx; j <= run_end; ++j) {
                    const bool is_last_in_run = (j == run_end);
                    const double frac = static_cast<double>(std::max<size_t>(1, utf8::char_count(batch[j].text))) / run_chars;
                    const double end_sec = is_last_in_run ? span_end : std::min(span_end, cur_sec + span_dur * frac);
                    newly_committed.push_back({
                        turn_id_,
                        next_sentence_idx_++,
                        batch[j].text,
                        cur_sec,
                        std::max(cur_sec + 0.1, end_sec)
                    });
                    cur_sec = end_sec;
                    committed_text_ = live_text.substr(0, batch[j].abs_end);
                    last_committed_end_sec_ = end_sec;
                }
                idx = run_end + 1;
            }
            const auto& last_item = batch.back();
            const auto last_obs = first_seen_punct_map_.find(last_item.abs_end);
            last_committed_boundary_est_sec_ =
                last_obs != first_seen_punct_map_.end() ? last_obs->second.est_boundary_sec : last_committed_end_sec_;
            last_committed_boundary_min_sec_ =
                last_obs != first_seen_punct_map_.end() ? last_obs->second.prev_step_sec
                                                        : std::max(base_time_sec_, last_committed_end_sec_ - 0.5);
            soft_reset_tail_words_.clear();
        }
    }

    prev_live_text_ = live_text;
    prev_live_audio_sec_ = abs_audio_sec;

    const std::string uncommitted = utf8::starts_with(live_text, committed_text_)
                                        ? utf8::trim_start(live_text.substr(committed_text_.size()))
                                        : extract_tail_after_committed(committed_text_, live_text);
    return {std::move(newly_committed), committed_text_, uncommitted};
}

SentenceCommitUpdate SentenceCommitter::flush_final(
    const std::string& raw_final_text,
    double final_audio_sec
) {
    const std::string clean_final = utf8::trim(remove_boundary_echo_prefix(utf8::trim(raw_final_text), true));
    const std::string tail = extract_tail_after_committed(committed_text_, clean_final);
    if (tail.empty()) {
        return {{}, committed_text_, ""};
    }

    const std::vector<size_t> end_offsets = find_sentence_end_offsets(tail, tail, 0, true, false);
    std::vector<std::string> parts;
    size_t cursor = 0;
    for (size_t eo : end_offsets) {
        const std::string seg = utf8::trim(tail.substr(cursor, eo - cursor));
        if (!seg.empty()) parts.push_back(seg);
        cursor = eo;
    }
    const std::string leftover = utf8::trim(tail.substr(cursor));
    if (!leftover.empty()) {
        if (!parts.empty() && !meets_min_sentence_length(leftover)) {
            parts.back() = utf8::trim(parts.back() + " " + leftover);
        } else {
            parts.push_back(leftover);
        }
    }
    if (parts.empty()) {
        parts.push_back(tail);
    }

    std::vector<CommittedSentence> committed;
    const double span_start = last_committed_end_sec_;
    const double span_end = std::max(span_start + 0.1, final_audio_sec);
    const double total_dur = span_end - span_start;
    double total_chars = 0.0;
    for (const auto& p : parts) {
        total_chars += static_cast<double>(std::max<size_t>(1, utf8::char_count(p)));
    }

    double cursor_sec = span_start;
    for (size_t i = 0; i < parts.size(); ++i) {
        const bool is_last = (i + 1 == parts.size());
        const double frac = static_cast<double>(std::max<size_t>(1, utf8::char_count(parts[i]))) / total_chars;
        const double end_sec = is_last ? span_end : std::min(span_end, cursor_sec + total_dur * frac);
        committed.push_back({
            turn_id_,
            next_sentence_idx_++,
            parts[i],
            cursor_sec,
            std::max(cursor_sec + 0.05, end_sec)
        });
        cursor_sec = end_sec;
    }

    committed_text_ = committed_text_.empty() ? tail : utf8::trim(committed_text_ + " " + tail);
    last_committed_end_sec_ = span_end;
    return {std::move(committed), committed_text_, ""};
}

}  // namespace offline_ai
