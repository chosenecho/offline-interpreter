#include "offline_ai/sentence_committer.h"

#include <algorithm>
#include <cmath>
#include <unordered_set>
#include <utility>

#include "offline_ai/utf8_utils.h"

namespace offline_ai {
namespace {

const std::unordered_set<std::string>& abbreviations() {
    static const std::unordered_set<std::string> k = {
        "mr","mrs","ms","mister","dr","prof","sr","jr","st","vs","etc","inc","ltd","co","corp","no","fig",
        "vol","approx","dept","est","gov","gen","sen","rep","jan","feb","mar","apr","jun","jul","aug",
        "sep","sept","oct","nov","dec","u.s","u.s.a","u.k","e.g","i.e","ph.d","a.m","p.m","m.d","b.c","a.d"
    };
    return k;
}

const std::unordered_set<std::string>& strict_dangling_words() {
    static const std::unordered_set<std::string> k = {
        "mister","the","a","an","of","to","for","with","and","or","but","whether","because","which","who",
        "where","when","if","while","although","though","unless","until","from","into","what","uh","um",
        "very","just","it's","he's","she's","we're","they're","there's","that's","what's",
        "million","billion","thousand","hundred","my","your","our","their","his","her","these","those"
    };
    return k;
}

const std::unordered_set<std::string>& extended_dangling_words() {
    static const std::unordered_set<std::string> k = {
        "that","this","before","after","in","on","at","about","as","so","than",
        "is","are","was","were","be","been","have","has","had","do","does","did","how","one"
    };
    return k;
}

struct TokenSpan { std::string norm; size_t start = 0, end = 0; bool is_cjk = false; };

std::vector<TokenSpan> tokenize_with_spans(const std::string& text, size_t max_tokens = 100000) {
    std::vector<TokenSpan> out;
    std::string buf;
    size_t buf_start = 0, pos = 0;
    while (pos < text.size() && out.size() < max_tokens) {
        size_t nb = 0;
        const uint32_t cp = utf8::peek_cp(text, pos, &nb);
        if (utf8::is_cjk_cp(cp)) {
            if (!buf.empty()) {
                out.push_back({utf8::ascii_tolower(buf), buf_start, pos, false});
                buf.clear();
                if (out.size() >= max_tokens) break;
            }
            out.push_back({text.substr(pos, nb), pos, pos + nb, true});
        } else if (utf8::is_latin_word_cp(cp)) {
            if (buf.empty()) buf_start = pos;
            buf.append(text, pos, nb);
        } else if (!buf.empty()) {
            out.push_back({utf8::ascii_tolower(buf), buf_start, pos, false});
            buf.clear();
        }
        pos += nb;
    }
    if (!buf.empty() && out.size() < max_tokens) out.push_back({utf8::ascii_tolower(buf), buf_start, pos, false});
    return out;
}

std::vector<std::string> normalize_token_list(const std::string& text) {
    auto spans = tokenize_with_spans(text);
    std::vector<std::string> out;
    out.reserve(spans.size());
    for (auto& s : spans) out.push_back(std::move(s.norm));
    return out;
}

std::pair<int, int> count_sentence_units(const std::string& text) {
    int cjk = 0, lat = 0;
    bool in_lat = false;
    for (size_t pos = 0; pos < text.size();) {
        const uint32_t cp = utf8::next_cp(text, pos);
        if (utf8::is_cjk_cp(cp)) { ++cjk; in_lat = false; }
        else if (utf8::is_latin_word_cp(cp)) { if (!in_lat) { ++lat; in_lat = true; } }
        else in_lat = false;
    }
    return {lat, cjk};
}

bool meets_min_sentence_length(const std::string& text) {
    const auto [lat, cjk] = count_sentence_units(text);
    return lat >= 4 || cjk >= 6 || (lat * 2 + cjk) >= 8;
}

bool is_non_boundary_dot(const std::string& slice, size_t dot_pos, const std::string& full, size_t abs_dot) {
    const uint32_t prev = dot_pos > 0 ? utf8::prev_cp(slice, dot_pos) : 0;
    const uint32_t next = (abs_dot + 1 < full.size()) ? utf8::peek_cp(full, abs_dot + 1) : 0;
    if ((utf8::is_ascii_digit(prev) && utf8::is_ascii_digit(next)) || next == '.' || utf8::is_ascii_alpha(next))
        return true;
    size_t st = dot_pos;
    while (st > 0 && (utf8::is_ascii_alpha(static_cast<unsigned char>(slice[st - 1])) || slice[st - 1] == '.')) --st;
    const std::string tok = utf8::ascii_tolower(slice.substr(st, dot_pos - st));
    if (tok.empty()) return false;
    if (abbreviations().count(tok)) return true;
    if (tok.size() == 1 && tok[0] >= 'a' && tok[0] <= 'z' && next == ' ' && abs_dot + 2 < full.size()) {
        const char before = st > 0 ? slice[st - 1] : '\0', after = full[abs_dot + 2];
        if (after >= 'A' && after <= 'Z' && (before == '\0' || before == ' ')) return true;
    }
    return false;
}

size_t skip_ws(const std::string& s, size_t p) {
    while (p < s.size()) {
        size_t nb = 0;
        if (!utf8::is_ws_cp(utf8::peek_cp(s, p, &nb))) break;
        p += nb;
    }
    return p;
}

size_t word_safe_lcp_bytes(const std::string& a, const std::string& b) {
    size_t pa = 0, pb = 0;
    while (pa < a.size() && pb < b.size()) {
        size_t na = 0, nb = 0;
        if (utf8::peek_cp(a, pa, &na) != utf8::peek_cp(b, pb, &nb) || na != nb) break;
        pa += na; pb += nb;
    }
    if (pa == 0 || (pa == a.size() && pa == b.size())) return pa;
    if (utf8::is_latin_word_cp(utf8::prev_cp(a, pa)) &&
        ((pa < a.size() && utf8::is_latin_word_cp(utf8::peek_cp(a, pa))) ||
         (pa < b.size() && utf8::is_latin_word_cp(utf8::peek_cp(b, pa))))) {
        while (pa > 0) {
            size_t ps = 0;
            if (!utf8::is_latin_word_cp(utf8::prev_cp(a, pa, &ps))) break;
            pa = ps;
        }
    }
    return pa;
}

bool ends_with_dangling_cjk(const std::string& s) {
    if (s.empty()) return false;
    static const std::unordered_set<std::string> k1 = {"的","地","得","和","与","或","及","但","当","在","把","被","对","给","向","从","以","而"};
    static const std::unordered_set<std::string> k2 = {"但是","不过","因为","所以","如果","虽然","而且","并且","或者","关于","对于","通过","由于","为了"};
    size_t p1 = s.size();
    if (!utf8::is_cjk_cp(utf8::prev_cp(s, s.size(), &p1))) return false;
    if (k1.count(s.substr(p1))) return true;
    if (p1 > 0) {
        size_t p2 = p1;
        if (utf8::is_cjk_cp(utf8::prev_cp(s, p1, &p2)) && k2.count(s.substr(p2))) return true;
    }
    return false;
}

bool ends_with_dangling_word(const std::string& candidate, bool strict_terminal_only = true) {
    size_t end = candidate.size();
    bool saw_qe = false;
    while (end > 0) {
        size_t ps = 0;
        const uint32_t cp = utf8::prev_cp(candidate, end, &ps);
        if (cp == '?' || cp == '!' || cp == 0xFF1F || cp == 0xFF01) { saw_qe = true; end = ps; }
        else if (utf8::is_ws_cp(cp) || utf8::is_terminal_punct_cp(cp) || utf8::is_closing_wrapper_cp(cp) ||
                 cp == ']' || cp == ',' || cp == 0xFF0C || cp == ':' || cp == 0xFF1A || cp == 0x3001) end = ps;
        else break;
    }
    if (saw_qe || end == 0) return false;
    if (ends_with_dangling_cjk(candidate.substr(0, end))) return true;
    size_t st = end;
    while (st > 0 && (utf8::is_ascii_alpha(static_cast<unsigned char>(candidate[st - 1])) || candidate[st - 1] == '\'')) --st;
    if (st == end) return false;
    const std::string w = utf8::ascii_tolower(candidate.substr(st, end - st));
    return strict_dangling_words().count(w) || (!strict_terminal_only && extended_dangling_words().count(w));
}

std::vector<size_t> find_sentence_end_offsets(
    const std::string& slice, const std::string& full, size_t slice_off, bool min_len, bool mid_strict) {
    std::vector<size_t> ends;
    size_t seg_start = 0, i = 0;
    while (i < slice.size()) {
        size_t nb = 0;
        const uint32_t cp = utf8::peek_cp(slice, i, &nb);
        if (!utf8::is_terminal_punct_cp(cp) || (cp == '.' && is_non_boundary_dot(slice, i, full, slice_off + i))) {
            i += nb; continue;
        }
        size_t end = i + nb;
        while (end < slice.size()) {
            size_t eb = 0; const uint32_t c = utf8::peek_cp(slice, end, &eb);
            if (c == '!' || c == '?' || c == 0xFF01 || c == 0xFF1F) end += eb; else break;
        }
        while (end < slice.size()) {
            size_t eb = 0;
            if (utf8::is_closing_wrapper_cp(utf8::peek_cp(slice, end, &eb))) end += eb; else break;
        }
        if (mid_strict && skip_ws(slice, end) >= slice.size()) { i = end; continue; }
        const std::string cand = utf8::trim(slice.substr(seg_start, end - seg_start));
        if (!cand.empty() && (!min_len || meets_min_sentence_length(cand)) &&
            (!mid_strict || !ends_with_dangling_word(cand, true))) {
            ends.push_back(end);
            seg_start = skip_ws(slice, end);
        }
        i = end;
    }
    return ends;
}

bool is_generic_stopword(const std::string& tok) {
    static const std::unordered_set<std::string> k = {
        "the","and","for","you","are","was","has","had","not","but","all","can","out","one","two","now",
        "how","who","why","its","our","his","her","this","that","with","from","they","them","have","will",
        "been","were","what","when","then","than","into","over","also","just","very","well","yeah","okay"
    };
    return k.count(tok) > 0;
}

bool is_tiny_function_word(const std::string& tok) {
    static const std::unordered_set<std::string> k = {
        "a","an","to","of","in","on","at","by","or","as","is","it","be","do","so","if","we","he","me"
    };
    return k.count(tok) > 0;
}

size_t find_long_clause_comma_end(const std::string& agreed_tail, const std::string& full_text, size_t slice_off) {
    const auto [tot_lat, tot_cjk] = count_sentence_units(agreed_tail);
    if (tot_lat < 34 && tot_cjk < 56) return 0;
    static const std::unordered_set<std::string> kCoord = {"and","but","so","however","whereas","then","or"};
    static const std::unordered_set<std::string> kPrep = {"on","in","to","for","of","with","from","about","at","by","into","over","under"};
    static const std::unordered_set<std::string> kSubord = {"when","if","although","though","because","since","while","unless"};
    static const char* kCjkCoord[] = {"并且","但是","不过","而且","所以","然后","同时","另外"};

    const auto lead = tokenize_with_spans(agreed_tail, 1);
    const bool starts_sub = !lead.empty() && kSubord.count(lead[0].norm) > 0;
    size_t best_pref = 0, best_fb = 0;
    for (size_t i = 0; i < agreed_tail.size();) {
        size_t nb = 0;
        const uint32_t cp = utf8::peek_cp(agreed_tail, i, &nb);
        const size_t cand = i + nb;
        if (cp != ',' && cp != ';' && cp != 0xFF0C && cp != 0xFF1B) { i = cand; continue; }
        if (cp == ',' && i > 0 && cand < agreed_tail.size() &&
            utf8::is_ascii_digit(utf8::prev_cp(agreed_tail, i)) &&
            utf8::is_ascii_digit(utf8::peek_cp(agreed_tail, cand))) { i = cand; continue; }
        const std::string pre = utf8::trim(agreed_tail.substr(0, cand));
        const auto [pl, pc] = count_sentence_units(pre);
        if ((pl >= 19 || pc >= 30) && !(starts_sub && pl < 24 && pc < 36) && !ends_with_dangling_word(pre, false)) {
            const size_t abs_after = slice_off + cand;
            const std::string suf = abs_after < full_text.size() ? utf8::trim(full_text.substr(abs_after)) : "";
            const auto [sl, sc] = count_sentence_units(suf);
            if (sl >= 10 || sc >= 14) {
                bool cjk_coord = false;
                for (const char* kw : kCjkCoord) if (utf8::starts_with(suf, kw)) { cjk_coord = true; break; }
                const auto nt = tokenize_with_spans(suf, 2);
                bool blocked = false;
                if (!nt.empty() && kCoord.count(nt[0].norm)) {
                    if (nt[0].norm == "but") {
                        const std::string low = utf8::ascii_tolower(pre);
                        if (low.find("not just") != std::string::npos || low.find("not only") != std::string::npos)
                            blocked = true;
                    }
                    if (nt.size() >= 2 && kPrep.count(nt[1].norm)) blocked = true;
                }
                if (cp == ';' || cp == 0xFF1B || cjk_coord || (!blocked && !nt.empty() && kCoord.count(nt[0].norm)))
                    best_pref = cand;
                else if (tot_lat >= 54 || tot_cjk >= 88) best_fb = cand;
            }
        }
        i = cand;
    }
    return best_pref > 0 ? best_pref : best_fb;
}

double estimate_acoustic_boundary(double last_end, double prev_ref, double abs_sec,
                                  const std::string& before, const std::string& trailing) {
    const double span = std::max(0.1, abs_sec - last_end), hop = std::max(0.2, abs_sec - prev_ref);
    const auto [pl, pc] = count_sentence_units(before);
    const auto [tl, tc] = count_sentence_units(trailing);
    const double pu = pl + pc * 0.72, tu = tl + tc * 0.72;
    if (tu <= 0.1) return abs_sec;
    const double min_b = std::min(abs_sec, last_end + std::min(0.40, span * 0.5));
    const double tot = std::max(1.0, pu + tu);
    if (hop <= 2.5) {
        const double rate = std::max(0.18, std::min(0.85, span / tot));
        const double tail_s = std::min(std::max(0.0, hop - 0.10), tu * rate);
        return std::max(std::max(min_b, std::min(abs_sec, prev_ref)), abs_sec - tail_s);
    }
    return std::min(abs_sec, std::max(min_b, last_end + span * (pu / tot)));
}

std::string extract_tail_after_committed(const std::string& committed, const std::string& final_text) {
    if (committed.empty()) return utf8::trim(final_text);
    if (utf8::starts_with(final_text, committed)) return utf8::trim(final_text.substr(committed.size()));
    const std::string tc = utf8::trim(committed), tf = utf8::trim(final_text);
    if (utf8::starts_with(tf, tc)) return utf8::trim(tf.substr(tc.size()));
    const size_t n_tok = normalize_token_list(tc).size();
    if (n_tok == 0) return tf;
    const auto spans = tokenize_with_spans(tf, n_tok);
    if (spans.size() < n_tok) return "";
    size_t cut = spans[n_tok - 1].end;
    while (cut < tf.size()) {
        size_t eb = 0; const uint32_t c = utf8::peek_cp(tf, cut, &eb);
        if (utf8::is_terminal_punct_cp(c) || utf8::is_closing_wrapper_cp(c)) cut += eb; else break;
    }
    return utf8::trim(tf.substr(cut));
}

}  // namespace

bool SentenceCommitter::is_tail_syntactically_incomplete(const std::string& text) {
    const std::string t = utf8::trim(text);
    if (t.empty()) return false;
    size_t end = t.size();
    while (end > 0) {
        size_t ps = 0; const uint32_t cp = utf8::prev_cp(t, end, &ps);
        if (utf8::is_closing_wrapper_cp(cp) || utf8::is_ws_cp(cp)) end = ps; else break;
    }
    if (end == 0) return false;
    size_t ls = end;
    const uint32_t lcp = utf8::prev_cp(t, end, &ls);
    if (lcp == ',' || lcp == 0xFF0C || lcp == ':' || lcp == 0xFF1A || lcp == 0x3001 ||
        lcp == ';' || lcp == 0xFF1B || lcp == '-') return true;
    const bool term = utf8::is_terminal_punct_cp(lcp) && !(lcp == '.' && is_non_boundary_dot(t, ls, t, ls));
    return !term || ends_with_dangling_word(t, false);
}

bool SentenceCommitter::has_internal_sentence_boundary(const std::string& tail) {
    if (tail.size() < 6) return false;
    for (size_t i = 0; i < tail.size();) {
        size_t nb = 0;
        const uint32_t cp = utf8::peek_cp(tail, i, &nb);
        if (!utf8::is_terminal_punct_cp(cp) || (cp == '.' && is_non_boundary_dot(tail, i, tail, i))) {
            i += nb; continue;
        }
        size_t after = i + nb;
        while (after < tail.size()) {
            size_t eb = 0; const uint32_t ec = utf8::peek_cp(tail, after, &eb);
            if (utf8::is_terminal_punct_cp(ec) || utf8::is_closing_wrapper_cp(ec) || utf8::is_ws_cp(ec)) after += eb;
            else break;
        }
        int content = 0;
        for (size_t s = after; s < tail.size() && content < 2;) {
            const uint32_t sc = utf8::next_cp(tail, s);
            if (utf8::is_latin_word_cp(sc) || utf8::is_cjk_cp(sc)) ++content;
        }
        if (content >= 2) return true;
        i = after;
    }
    return false;
}

SoftResetHint SentenceCommitter::get_soft_reset_hint() const {
    const double est = (last_committed_boundary_est_sec_ > base_time_sec_) ? last_committed_boundary_est_sec_ : last_committed_end_sec_;
    const double floor_s = std::max(base_time_sec_ + 0.5, est - 0.45);
    const double min_s = std::min(est, last_committed_boundary_min_sec_ > base_time_sec_ ? std::max(floor_s, last_committed_boundary_min_sec_) : floor_s);
    const double max_s = std::max(min_s, std::min(last_committed_end_sec_ + 0.30, est + 0.30));
    return {est, min_s, max_s};
}

void SentenceCommitter::rebase_after_soft_reset(double new_base_sec, const std::string& last_committed_sentence) {
    base_time_sec_ = std::max(base_time_sec_, new_base_sec);
    last_committed_end_sec_ = std::max(last_committed_end_sec_, base_time_sec_);
    last_committed_boundary_est_sec_ = std::max(last_committed_boundary_est_sec_, base_time_sec_);
    last_committed_boundary_min_sec_ = std::max(last_committed_boundary_min_sec_, base_time_sec_);
    committed_text_.clear(); stripped_echo_prefix_.clear(); prev_live_text_.clear();
    prev_live_audio_sec_ = base_time_sec_;
    first_seen_punct_map_.clear();
    ++soft_reset_count_;
    seed_boundary_echo(last_committed_sentence);
}

void SentenceCommitter::seed_boundary_echo(const std::string& last_committed_sentence) {
    const auto toks = normalize_token_list(last_committed_sentence);
    soft_reset_tail_words_.clear();
    if (!toks.empty()) {
        const size_t st = toks.size() > 20 ? (toks.size() - 20) : 0;
        soft_reset_tail_words_.assign(toks.begin() + static_cast<ptrdiff_t>(st), toks.end());
    }
}

SentenceCommitter::EchoStripResult SentenceCommitter::strip_soft_reset_boundary_echo(const std::string& text) const {
    if (soft_reset_tail_words_.empty() || text.empty()) return {"", text};
    auto skip_pw = [&](size_t off) {
        while (off < text.size()) {
            size_t eb = 0; const uint32_t c = utf8::peek_cp(text, off, &eb);
            if (utf8::is_terminal_punct_cp(c) || utf8::is_closing_wrapper_cp(c) || c == ',' || c == 0xFF0C) off += eb;
            else break;
        }
        return skip_ws(text, off);
    };

    struct Cand { size_t pos, bytes, chars; bool is_comma; };
    std::vector<Cand> cands;
    for (size_t pos = 0, ch = 0; pos < text.size() && ch < 128; ++ch) {
        size_t nb = 0; const uint32_t cp = utf8::peek_cp(text, pos, &nb);
        if (utf8::is_terminal_punct_cp(cp)) {
            if (!(cp == '.' && is_non_boundary_dot(text, pos, text, pos))) { cands.push_back({pos, nb, ch, false}); break; }
        } else if ((cp == ',' || cp == 0xFF0C) && cands.size() < 2) {
            cands.push_back({pos, nb, ch, true});
        }
        pos += nb;
    }

    // Rule A: Punctuation-delimited exact tail suffix echo (1-20 tokens)
    for (auto it = cands.rbegin(); it != cands.rend(); ++it) {
        const auto sp = tokenize_with_spans(text.substr(0, it->pos), 24);
        const size_t n = sp.size();
        if (n < 1 || n > 20 || n > soft_reset_tail_words_.size()) continue;
        bool ok = true;
        const size_t off = soft_reset_tail_words_.size() - n;
        for (size_t k = 0; k < n; ++k) if (sp[k].norm != soft_reset_tail_words_[off + k]) { ok = false; break; }
        const bool single_ok = (n == 1) && (sp[0].is_cjk || (sp[0].norm.size() >= 4 && !is_generic_stopword(sp[0].norm)));
        if (ok && (!it->is_comma || n >= 2 || single_ok)) {
            size_t after = skip_pw(it->pos + it->bytes);
            const auto ns = tokenize_with_spans(text.substr(after), 1);
            if (!ns.empty() && ns[0].start == 0 && ns[0].norm == soft_reset_tail_words_.back()) {
                const size_t re = after + ns[0].end;
                if (re < text.size()) {
                    size_t rnb = 0; const uint32_t rc = utf8::peek_cp(text, re, &rnb);
                    if (rc == ',' || rc == 0xFF0C || utf8::is_terminal_punct_cp(rc)) after = skip_pw(re + rnb);
                }
            }
            return {text.substr(0, after), text.substr(after)};
        }
    }

    // Rule B: Unpunctuated suffix-to-prefix echo (2-8 tokens)
    const auto lead = tokenize_with_spans(text, 10);
    for (size_t k = std::min<size_t>(8, std::min(lead.size(), soft_reset_tail_words_.size())); k >= 2; --k) {
        bool ok = true;
        const size_t off = soft_reset_tail_words_.size() - k;
        for (size_t j = 0; j < k; ++j) if (lead[j].norm != soft_reset_tail_words_[off + j]) { ok = false; break; }
        if (!ok) continue;
        if (k == 2 && !lead[0].is_cjk && !lead[1].is_cjk &&
            (lead[0].norm.size() + lead[1].norm.size() < 5 ||
             (is_tiny_function_word(lead[0].norm) && is_tiny_function_word(lead[1].norm)))) continue;
        const size_t after = skip_pw(lead[k - 1].end);
        return {text.substr(0, after), text.substr(after)};
    }

    // Rule C: Acoustic-mangled 2-3 lead words ending with distinctive tail token + punct
    if (!cands.empty() && cands[0].chars <= 28) {
        const auto sp = tokenize_with_spans(text.substr(0, cands[0].pos), 4);
        const size_t after = skip_pw(cands[0].pos + cands[0].bytes);
        if (sp.size() >= 2 && sp.size() <= 3 && after < text.size()) {
            const auto& last_p = sp.back();
            const std::string& tl = soft_reset_tail_words_.back();
            if ((last_p.is_cjk || (tl.size() >= 3 && !is_generic_stopword(tl))) && last_p.norm == tl)
                return {text.substr(0, after), text.substr(after)};
        }
    }
    return {"", text};
}

SentenceCommitter::EchoStripResult SentenceCommitter::resolve_echo_prefix(const std::string& trimmed_start) const {
    if (committed_text_.empty() && !soft_reset_tail_words_.empty())
        return strip_soft_reset_boundary_echo(trimmed_start);
    if (!stripped_echo_prefix_.empty() && utf8::starts_with(trimmed_start, stripped_echo_prefix_))
        return {stripped_echo_prefix_, utf8::trim_start(trimmed_start.substr(stripped_echo_prefix_.size()))};
    return {"", trimmed_start};
}

std::string SentenceCommitter::extract_live_preview_tail(const std::string& raw_live_text) const {
    const std::string clean = resolve_echo_prefix(utf8::trim_start(raw_live_text)).cleaned_text;
    if (committed_text_.empty()) return clean;
    if (utf8::starts_with(clean, committed_text_)) return utf8::trim_start(clean.substr(committed_text_.size()));
    const std::string tc = utf8::trim(committed_text_);
    return utf8::starts_with(clean, tc) ? utf8::trim_start(clean.substr(tc.size())) : "";
}

SentenceCommitUpdate SentenceCommitter::on_partial(const std::string& raw_live_text, double stream_audio_sec) {
    const double abs_sec = base_time_sec_ + std::max(0.0, stream_audio_sec);
    const EchoStripResult er = resolve_echo_prefix(utf8::trim_start(raw_live_text));
    if (committed_text_.empty() && !soft_reset_tail_words_.empty()) stripped_echo_prefix_ = er.stripped_prefix;
    const std::string& live = er.cleaned_text;
    if (live.empty()) return {{}, committed_text_, ""};

    const size_t base_off = utf8::starts_with(live, committed_text_) ? committed_text_.size() : 0;
    const double prev_ref = (prev_live_audio_sec_ > base_time_sec_) ? prev_live_audio_sec_ : base_time_sec_;
    for (size_t pe : find_sentence_end_offsets(live.substr(base_off), live, base_off, false, false)) {
        const size_t abs_end = base_off + pe;
        if (!first_seen_punct_map_.count(abs_end)) {
            first_seen_punct_map_[abs_end] = {
                abs_sec, prev_ref,
                estimate_acoustic_boundary(last_committed_end_sec_, prev_ref, abs_sec,
                                           utf8::trim(live.substr(base_off, pe)), utf8::trim(live.substr(abs_end)))
            };
        }
    }

    std::vector<CommittedSentence> newly;
    if (!prev_live_text_.empty() && utf8::starts_with(live, committed_text_)) {
        const size_t agreed_len = std::max(committed_text_.size(), word_safe_lcp_bytes(prev_live_text_, live));
        const std::string agreed_tail = live.substr(committed_text_.size(), agreed_len - committed_text_.size());
        auto confirmed = find_sentence_end_offsets(agreed_tail, live, committed_text_.size(), true, true);
        bool from_comma = false;
        if (confirmed.empty()) {
            if (const size_t ce = find_long_clause_comma_end(agreed_tail, live, committed_text_.size()); ce > 0) {
                confirmed.push_back(ce); from_comma = true;
            }
        }
        struct BatchItem { std::string text; size_t abs_end; double raw_end; };
        std::vector<BatchItem> batch;
        size_t ls = 0, base_len = committed_text_.size();
        for (size_t e : confirmed) {
            const std::string st = utf8::trim(agreed_tail.substr(ls, e - ls));
            ls = e;
            if (st.empty()) continue;
            const size_t ae = base_len + e;
            auto it = first_seen_punct_map_.find(ae);
            double est = 0.0;
            if (it != first_seen_punct_map_.end()) est = std::min(abs_sec, it->second.est_boundary_sec);
            else {
                est = estimate_acoustic_boundary(last_committed_end_sec_, prev_ref, abs_sec, st, utf8::trim(live.substr(ae)));
                if (from_comma) first_seen_punct_map_[ae] = {abs_sec, prev_ref, est};
            }
            batch.push_back({st, ae, est});
        }

        if (!batch.empty()) {
            for (size_t idx = 0; idx < batch.size();) {
                size_t re = idx;
                while (re + 1 < batch.size() && std::abs(batch[re + 1].raw_end - batch[idx].raw_end) < 0.35) ++re;
                const double span_s = last_committed_end_sec_;
                const double min_inc = (re == idx) ? 0.1 : (0.2 * static_cast<double>(re - idx + 1));
                const double span_e = std::max(span_s + min_inc, batch[re].raw_end);
                double chars = 0.0;
                for (size_t j = idx; j <= re; ++j) chars += std::max<size_t>(1, utf8::char_count(batch[j].text));
                double cur = span_s;
                for (size_t j = idx; j <= re; ++j) {
                    const double frac = static_cast<double>(std::max<size_t>(1, utf8::char_count(batch[j].text))) / chars;
                    const double e_sec = (j == re) ? span_e : std::min(span_e, cur + (span_e - span_s) * frac);
                    newly.push_back({turn_id_, next_sentence_idx_++, batch[j].text, cur, std::max(cur + 0.1, e_sec)});
                    cur = e_sec;
                    committed_text_ = live.substr(0, batch[j].abs_end);
                    last_committed_end_sec_ = e_sec;
                }
                idx = re + 1;
            }
            last_commit_was_terminal_ = !from_comma;
            auto it = first_seen_punct_map_.find(batch.back().abs_end);
            last_committed_boundary_est_sec_ = it != first_seen_punct_map_.end() ? it->second.est_boundary_sec : last_committed_end_sec_;
            last_committed_boundary_min_sec_ = it != first_seen_punct_map_.end() ? it->second.prev_step_sec
                                                                                 : std::max(base_time_sec_, last_committed_end_sec_ - 0.85);
            soft_reset_tail_words_.clear();
        }
    }

    prev_live_text_ = live;
    prev_live_audio_sec_ = abs_sec;
    const std::string uncomm = utf8::starts_with(live, committed_text_)
                                   ? utf8::trim_start(live.substr(committed_text_.size()))
                                   : extract_tail_after_committed(committed_text_, live);
    return {std::move(newly), committed_text_, uncomm};
}

SentenceCommitUpdate SentenceCommitter::flush_final(const std::string& raw_final_text, double final_audio_sec) {
    const EchoStripResult er = resolve_echo_prefix(utf8::trim(raw_final_text));
    if (committed_text_.empty() && !soft_reset_tail_words_.empty()) stripped_echo_prefix_ = er.stripped_prefix;
    const std::string tail = extract_tail_after_committed(committed_text_, utf8::trim(er.cleaned_text));
    if (tail.empty()) return {{}, committed_text_, ""};

    std::vector<std::string> parts;
    size_t cur = 0;
    for (size_t eo : find_sentence_end_offsets(tail, tail, 0, true, false)) {
        if (const std::string s = utf8::trim(tail.substr(cur, eo - cur)); !s.empty()) parts.push_back(s);
        cur = eo;
    }
    if (const std::string left = utf8::trim(tail.substr(cur)); !left.empty()) {
        if (!parts.empty() && !meets_min_sentence_length(left)) parts.back() = utf8::trim(parts.back() + " " + left);
        else parts.push_back(left);
    }
    if (parts.empty()) parts.push_back(tail);
    if (parts.size() > 1) {
        auto is_short = [](const std::string& s) { const auto [l, c] = count_sentence_units(s); return l < 6 && c < 12; };
        auto fits = [](const std::string& a, const std::string& b) {
            const auto [la, ca] = count_sentence_units(a); const auto [lb, cb] = count_sentence_units(b);
            return (la + lb) <= 28 && (ca + cb) <= 55;
        };
        std::vector<std::string> merged;
        for (auto& p : parts) {
            if (!merged.empty() && (is_short(merged.back()) || is_short(p)) && fits(merged.back(), p))
                merged.back() = utf8::trim(merged.back() + " " + p);
            else merged.push_back(std::move(p));
        }
        parts = std::move(merged);
    }

    std::vector<CommittedSentence> committed;
    const double s0 = last_committed_end_sec_, s1 = std::max(s0 + 0.1, final_audio_sec);
    double tot_c = 0.0;
    for (const auto& p : parts) tot_c += std::max<size_t>(1, utf8::char_count(p));
    double cs = s0;
    for (size_t i = 0; i < parts.size(); ++i) {
        const double frac = static_cast<double>(std::max<size_t>(1, utf8::char_count(parts[i]))) / tot_c;
        const double es = (i + 1 == parts.size()) ? s1 : std::min(s1, cs + (s1 - s0) * frac);
        committed.push_back({turn_id_, next_sentence_idx_++, parts[i], cs, std::max(cs + 0.05, es)});
        cs = es;
    }
    committed_text_ = committed_text_.empty() ? tail : utf8::trim(committed_text_ + " " + tail);
    last_committed_end_sec_ = s1;
    return {std::move(committed), committed_text_, ""};
}

}  // namespace offline_ai
