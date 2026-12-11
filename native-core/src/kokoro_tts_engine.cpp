#include "offline_ai/kokoro_tts_engine.h"

#include <algorithm>
#include <cctype>
#include <chrono>
#include <cmath>
#include <cstring>
#include <fstream>
#include <unordered_set>

#include "offline_ai/platform_hooks.h"
#include "offline_ai/text_processing.h"
#include "offline_ai/utf8_utils.h"

namespace offline_ai {
namespace {

constexpr const char* kEnDig[10] = {"zero", "one", "two", "three", "four", "five", "six", "seven", "eight", "nine"};

std::string read_under_1000_en(int n) {
    static const char* kOnes[] = {"", "one", "two", "three", "four", "five", "six", "seven", "eight", "nine",
                                  "ten", "eleven", "twelve", "thirteen", "fourteen", "fifteen", "sixteen",
                                  "seventeen", "eighteen", "nineteen"};
    static const char* kTens[] = {"", "", "twenty", "thirty", "forty", "fifty", "sixty", "seventy", "eighty", "ninety"};
    std::string out;
    if (n >= 100) { out += kOnes[n / 100]; out += " hundred"; n %= 100; if (n > 0) out += " "; }
    if (n >= 20) { out += kTens[n / 10]; if (n % 10 > 0) { out += " "; out += kOnes[n % 10]; } }
    else if (n > 0) out += kOnes[n];
    return out;
}

std::string read_integer_en(const std::string& digits) {
    size_t st = 0;
    while (st + 1 < digits.size() && digits[st] == '0') ++st;
    const std::string s = digits.substr(st);
    if (s.empty() || s == "0") return "zero";
    if (s.size() > 12) {
        std::string out;
        for (char c : s) if (c >= '0' && c <= '9') { if (!out.empty()) out += " "; out += kEnDig[c - '0']; }
        return out;
    }
    long long val = 0;
    for (char c : s) if (c >= '0' && c <= '9') val = val * 10 + (c - '0');
    if (val == 0) return "zero";
    static const struct { long long div; const char* name; } kScales[] = {
        {1000000000LL, "billion"}, {1000000LL, "million"}, {1000LL, "thousand"}, {1LL, ""}
    };
    std::string out;
    for (const auto& sc : kScales) {
        if (val >= sc.div) {
            if (!out.empty()) out += " ";
            out += read_under_1000_en(static_cast<int>(val / sc.div));
            val %= sc.div;
            if (sc.name[0]) { out += " "; out += sc.name; }
        }
    }
    return out;
}

std::string read_number_en(const std::string& num) {
    const size_t dot = num.find('.');
    if (dot == std::string::npos) return read_integer_en(num);
    std::string out = read_integer_en(num.substr(0, dot)) + " point";
    for (size_t i = dot + 1; i < num.size(); ++i)
        if (num[i] >= '0' && num[i] <= '9') { out += " "; out += kEnDig[num[i] - '0']; }
    return out;
}

std::string read_digits_zh_literal(const std::string& digits) {
    static const char* kZhDig[10] = {"零", "一", "二", "三", "四", "五", "六", "七", "八", "九"};
    std::string out;
    for (char c : digits) if (c >= '0' && c <= '9') out += kZhDig[c - '0'];
    return out;
}

bool is_dash_cp(uint32_t cp) {
    return cp == '-' || cp == 0x2013 || cp == 0x2014 || cp == 0x2015 || cp == 0x2500 || cp == 0xFF0D;
}

bool is_punct_before_unary_minus(uint32_t cp) {
    return cp == ',' || cp == '.' || cp == '!' || cp == '?' || cp == ';' || cp == ':' ||
           cp == '(' || cp == '[' || cp == '{' || cp == '"' || cp == '\'' ||
           cp == 0xFF0C || cp == 0x3002 || cp == 0xFF01 || cp == 0xFF1F || cp == 0xFF1B ||
           cp == 0xFF1A || cp == 0x3001 || cp == 0xFF08 || cp == 0x3010 || cp == 0x201C || cp == 0x300A;
}

bool text_contains_han(const std::string& s) {
    for (size_t pos = 0; pos < s.size();) if (utf8::is_han_cp(utf8::next_cp(s, pos))) return true;
    return false;
}

// Fullwidth ASCII -> ASCII + contextual dash normalization so "--"/"——"/"-" never speaks Matcha's "减".
std::string normalize_fullwidth_and_dashes(const std::string& text, bool is_zh) {
    std::string ascii;
    ascii.reserve(text.size());
    for (size_t pos = 0; pos < text.size();) {
        const size_t st = pos;
        const uint32_t cp = utf8::next_cp(text, pos);
        if (cp >= 0xFF10 && cp <= 0xFF19) ascii.push_back(static_cast<char>('0' + (cp - 0xFF10)));
        else if (cp >= 0xFF21 && cp <= 0xFF3A) ascii.push_back(static_cast<char>('A' + (cp - 0xFF21)));
        else if (cp >= 0xFF41 && cp <= 0xFF5A) ascii.push_back(static_cast<char>('a' + (cp - 0xFF41)));
        else ascii.append(text, st, pos - st);
    }

    std::vector<size_t> offs;
    std::vector<uint32_t> cps;
    offs.reserve(ascii.size() + 1); cps.reserve(ascii.size());
    for (size_t pos = 0; pos < ascii.size();) { offs.push_back(pos); cps.push_back(utf8::next_cp(ascii, pos)); }
    offs.push_back(ascii.size());

    const size_t n = cps.size();
    std::string out;
    out.reserve(ascii.size() + 16);
    auto prev_nw = [&](size_t i) -> uint32_t {
        for (size_t k = i; k > 0; --k) if (!utf8::is_ws_cp(cps[k - 1])) return cps[k - 1];
        return 0;
    };
    auto next_nw = [&](size_t i) -> uint32_t {
        for (size_t k = i; k < n; ++k) if (!utf8::is_ws_cp(cps[k])) return cps[k];
        return 0;
    };
    auto emit_comma = [&]() {
        while (!out.empty() && (out.back() == ' ' || out.back() == '\t')) out.pop_back();
        if (!out.empty() && !is_punct_before_unary_minus(utf8::prev_cp(out, out.size())))
            out += is_zh ? "，" : ", ";
    };

    for (size_t i = 0; i < n;) {
        const uint32_t cp = cps[i];
        if (!is_dash_cp(cp)) { out.append(ascii, offs[i], offs[i + 1] - offs[i]); ++i; continue; }
        size_t j = i;
        while (j < n && is_dash_cp(cps[j])) ++j;
        const uint32_t ip = (i > 0) ? cps[i - 1] : 0, in = (j < n) ? cps[j] : 0;
        const bool is_sep = (j - i >= 2) || cp == 0x2014 || cp == 0x2015 || cp == 0x2500;
        if (is_sep) {
            if (prev_nw(i) && next_nw(j)) emit_comma();
            if (is_zh) while (j < n && (cps[j] == ' ' || cps[j] == '\t')) ++j;
        } else if (utf8::is_ascii_digit(ip) && utf8::is_ascii_digit(in)) {
            out += is_zh ? "到" : " to ";
        } else if (utf8::is_ascii_digit(in) &&
                   (ip == 0 || utf8::is_ws_cp(ip) || is_punct_before_unary_minus(ip) || utf8::is_han_cp(ip))) {
            out += is_zh ? "负" : "minus ";
        } else if (utf8::is_han_cp(ip) && utf8::is_han_cp(in)) {
            // Drop single hyphen inside transliterated Chinese names (e.g. 多德-弗兰克)
        } else if ((utf8::is_ascii_alpha(ip) || utf8::is_ascii_digit(ip)) &&
                   (utf8::is_ascii_alpha(in) || utf8::is_ascii_digit(in))) {
            out.push_back(' ');
        } else if (prev_nw(i) && next_nw(j) && (utf8::is_ws_cp(ip) || utf8::is_ws_cp(in) || cp == 0x2013)) {
            emit_comma();
            if (is_zh) while (j < n && (cps[j] == ' ' || cps[j] == '\t')) ++j;
        }
        i = j;
    }
    return out;
}

bool is_utf8_lit(const std::string& s, size_t off, const char* lit, size_t len) {
    return off + len <= s.size() && std::memcmp(s.data() + off, lit, len) == 0;
}

std::string normalize_remaining_numbers_zh(const std::string& text) {
    std::string out;
    out.reserve(text.size() * 2);
    for (size_t i = 0; i < text.size();) {
        if (!std::isdigit(static_cast<unsigned char>(text[i]))) { out.push_back(text[i++]); continue; }
        size_t j = i;
        while (j < text.size() && std::isdigit(static_cast<unsigned char>(text[j]))) ++j;
        const std::string num = text.substr(i, j - i);
        const bool is_year4 = (num.size() == 4 && ((num[0] == '1' && num[1] == '9') || (num[0] == '2' && num[1] == '0')));
        const bool by_year = (num.size() == 4 && is_utf8_lit(text, j, "\xE5\xB9\xB4" /* 年 */, 3));
        const bool by_dao_yr = is_year4 && is_utf8_lit(text, j, "\xE5\x88\xB0" /* 到 */, 3) && j + 7 <= text.size() &&
                               std::isdigit(static_cast<unsigned char>(text[j + 3])) &&
                               std::isdigit(static_cast<unsigned char>(text[j + 4])) &&
                               std::isdigit(static_cast<unsigned char>(text[j + 5])) &&
                               std::isdigit(static_cast<unsigned char>(text[j + 6]));
        const bool after_dao_yr = is_year4 && i >= 7 && is_utf8_lit(text, i - 3, "\xE5\x88\xB0" /* 到 */, 3) &&
                                  std::isdigit(static_cast<unsigned char>(text[i - 7])) &&
                                  std::isdigit(static_cast<unsigned char>(text[i - 6])) &&
                                  std::isdigit(static_cast<unsigned char>(text[i - 5])) &&
                                  std::isdigit(static_cast<unsigned char>(text[i - 4]));
        out += (by_year || by_dao_yr || after_dao_yr || (num.size() >= 6 && num[0] == '0'))
                   ? read_digits_zh_literal(num)
                   : TextNormalizer::read_integer_zh(num);
        i = j;
    }
    return out;
}

std::string normalize_numbers_en(const std::string& text) {
    std::string out;
    out.reserve(text.size() * 2);
    for (size_t i = 0; i < text.size();) {
        const bool is_dollar = (text[i] == '$' && i + 1 < text.size() && std::isdigit(static_cast<unsigned char>(text[i + 1])));
        const size_t ns = is_dollar ? (i + 1) : i;
        if (!std::isdigit(static_cast<unsigned char>(text[ns]))) { out.push_back(text[i++]); continue; }
        size_t j = ns;
        while (j < text.size() && std::isdigit(static_cast<unsigned char>(text[j]))) ++j;
        if (j + 1 < text.size() && text[j] == '.' && std::isdigit(static_cast<unsigned char>(text[j + 1]))) {
            ++j;
            while (j < text.size() && std::isdigit(static_cast<unsigned char>(text[j]))) ++j;
        }
        size_t k = j;
        while (k < text.size() && (text[k] == ' ' || text[k] == '\t')) ++k;
        const bool is_pct = (k < text.size() && text[k] == '%');
        if (!out.empty() && std::isalnum(static_cast<unsigned char>(out.back()))) out.push_back(' ');
        out += read_number_en(text.substr(ns, j - ns));
        if (is_pct) { out += " percent"; i = k + 1; }
        else if (is_dollar) {
            const std::string rest = utf8::ascii_tolower(utf8::trim(text.substr(j, std::min<size_t>(16, text.size() - j))));
            if (!utf8::starts_with(rest, "billion") && !utf8::starts_with(rest, "million") &&
                !utf8::starts_with(rest, "thousand") && !utf8::starts_with(rest, "dollar"))
                out += " dollars";
            i = j;
        } else { i = j; }
        if (i < text.size() && std::isalnum(static_cast<unsigned char>(text[i]))) out.push_back(' ');
    }
    return out;
}

// Matcha-icefall-zh-en safe punctuation whitelist: ONLY ',', '.', '!', '?', ';' are clean silence markers.
// Untrained tokens ':' (3), '—' (8 -> "减"), '"' (10 -> "杠"), '(' (11 -> "圆"), '“'/'”' (13/14) are forbidden.
const char* map_punct_to_matcha(uint32_t cp) {
    switch (cp) {
        case ',': case 0xFF0C: case 0x3001: case ':': case 0xFF1A:
        case 0x2026: case 0x2014: case 0x2013: case 0x2015: case '~': case 0xFF5E: return ",";
        case '.': case 0x3002: return ".";
        case '!': case 0xFF01: return "!";
        case '?': case 0xFF1F: return "?";
        case ';': case 0xFF1B: return ";";
        default: return "";
    }
}

void radix2_ifft_1024(float* re, float* im) {
    constexpr int N = 1024;
    for (int i = 1, j = 0; i < N; ++i) {
        int bit = N >> 1;
        for (; j & bit; bit >>= 1) j ^= bit;
        j ^= bit;
        if (i < j) { std::swap(re[i], re[j]); std::swap(im[i], im[j]); }
    }
    constexpr double kTwoPi = 6.283185307179586476925286766559;
    for (int len = 2; len <= N; len <<= 1) {
        const double ang = kTwoPi / static_cast<double>(len);
        const float wre = static_cast<float>(std::cos(ang)), wim = static_cast<float>(std::sin(ang));
        const int half = len >> 1;
        for (int i = 0; i < N; i += len) {
            float wr = 1.0f, wi = 0.0f;
            for (int k = 0; k < half; ++k) {
                const int u = i + k, v = u + half;
                const float vr = re[v] * wr - im[v] * wi, vi = re[v] * wi + im[v] * wr;
                re[v] = re[u] - vr; im[v] = im[u] - vi;
                re[u] += vr; im[u] += vi;
                const float nw = wr * wre - wi * wim;
                wi = wr * wim + wi * wre; wr = nw;
            }
        }
    }
    constexpr float kInvN = 1.0f / static_cast<float>(N);
    for (int i = 0; i < N; ++i) re[i] *= kInvN;
}

void trim_and_fade_matcha_pcm(std::vector<float>& pcm, int sr, bool is_first, bool is_last) {
    if (pcm.empty() || sr <= 0) return;
    const size_t win = std::max<size_t>(1, static_cast<size_t>(sr / 200)), n = pcm.size();
    constexpr float kThresh = 0.0020f;
    auto rms = [&](size_t s) -> float {
        const size_t e = std::min(n, s + win);
        double acc = 0.0;
        for (size_t i = s; i < e; ++i) acc += static_cast<double>(pcm[i]) * pcm[i];
        return static_cast<float>(std::sqrt(acc / static_cast<double>(std::max<size_t>(1, e - s))));
    };
    size_t first = n;
    for (size_t off = 0; off < n; off += win) if (rms(off) >= kThresh) { first = off; break; }
    if (first >= n) return;
    size_t last = n;
    for (size_t off = n; off > first;) {
        const size_t s = off > win ? (off - win) : 0;
        if (rms(s) >= kThresh) { last = off; break; }
        off = s;
    }
    const size_t h_pad = static_cast<size_t>((sr * (is_first ? 30 : 20)) / 1000);
    const size_t t_pad = static_cast<size_t>((sr * (is_last ? 65 : 40)) / 1000);
    const size_t ts = first > h_pad ? (first - h_pad) : 0, te = std::min(n, last + t_pad);
    if (te <= ts + win) return;
    if (ts > 0 || te < n) pcm.assign(pcm.begin() + static_cast<ptrdiff_t>(ts), pcm.begin() + static_cast<ptrdiff_t>(te));

    constexpr double kPi = 3.14159265358979323846;
    const size_t fi = std::min(pcm.size() / 4, static_cast<size_t>((sr * 8) / 1000));
    const size_t fo = std::min(pcm.size() / 4, static_cast<size_t>((sr * 12) / 1000));
    for (size_t i = 0; i < fi; ++i) pcm[i] *= static_cast<float>(0.5 * (1.0 - std::cos(kPi * i / fi)));
    for (size_t i = 0; i < fo; ++i) pcm[pcm.size() - 1 - i] *= static_cast<float>(0.5 * (1.0 - std::cos(kPi * i / fo)));
}

}  // namespace

void FlatLexicon::finalize() {
    if (entries_.empty()) return;
    std::stable_sort(entries_.begin(), entries_.end(),
                     [this](const Entry& a, const Entry& b) { return key_of(a) < key_of(b); });
    size_t w = 0;
    for (size_t i = 0; i < entries_.size(); ++i) {
        if (w > 0 && key_of(entries_[w - 1]) == key_of(entries_[i])) entries_[w - 1] = entries_[i];
        else entries_[w++] = entries_[i];
    }
    entries_.resize(w);
    entries_.shrink_to_fit(); key_blob_.shrink_to_fit(); val_blob_.shrink_to_fit();
}

bool FlatLexicon::find(std::string_view key, const uint16_t*& out_ids, size_t& out_len) const {
    auto it = std::lower_bound(entries_.begin(), entries_.end(), key,
                               [this](const Entry& e, std::string_view k) { return key_of(e) < k; });
    if (it == entries_.end() || key_of(*it) != key) return false;
    out_ids = val_blob_.data() + it->val_off;
    out_len = it->val_len;
    return true;
}

bool KokoroTtsEngine::is_supported_lang(const std::string& lang_code) {
    const std::string c = utf8::ascii_tolower(utf8::trim(lang_code));
    return c == "zh" || c == "en" || c == "zh-cn" || c == "en-us" || c == "auto";
}

std::string KokoroTtsEngine::preprocess_text(const std::string& text, const std::string& lang_code) {
    const std::string lc = utf8::ascii_tolower(utf8::trim(lang_code));
    const bool is_zh = (lc == "zh" || lc == "zh-cn") || ((lc.empty() || lc == "auto") && text_contains_han(text));
    const bool is_en = (lc == "en" || lc == "en-us") || ((lc.empty() || lc == "auto") && !is_zh);
    const std::string norm = TextNormalizer::normalize(normalize_fullwidth_and_dashes(text, is_zh), is_zh ? "zh" : lc);
    if (is_zh) return normalize_remaining_numbers_zh(norm);
    if (is_en) return normalize_numbers_en(norm);
    return norm;
}

void KokoroTtsEngine::vocos_istft_1024_hop256(
    const float* mag, const float* cx, const float* cy, int n_bins, int n_frames, std::vector<float>& out_pcm) {
    out_pcm.clear();
    constexpr int kNfft = 1024, kHop = 256, kPad = kNfft / 2;
    if (!mag || !cx || !cy || n_bins < kNfft / 2 + 1 || n_frames <= 0) return;
    static const std::vector<float> kHann = []() {
        std::vector<float> w(kNfft);
        for (int n = 0; n < kNfft; ++n)
            w[static_cast<size_t>(n)] = static_cast<float>(0.5 * (1.0 - std::cos(6.283185307179586476925286766559 * n / kNfft)));
        return w;
    }();
    const size_t full = static_cast<size_t>(kNfft) + static_cast<size_t>(n_frames - 1) * kHop;
    if (full <= static_cast<size_t>(2 * kPad)) return;
    std::vector<float> y(full, 0.0f), wsum(full, 0.0f);
    float re[kNfft], im[kNfft];
    for (int t = 0; t < n_frames; ++t) {
        for (int k = 0; k <= kNfft / 2; ++k) {
            const size_t idx = static_cast<size_t>(k) * static_cast<size_t>(n_frames) + static_cast<size_t>(t);
            re[k] = mag[idx] * cx[idx]; im[k] = mag[idx] * cy[idx];
        }
        for (int k = 1; k < kNfft / 2; ++k) { re[kNfft - k] = re[k]; im[kNfft - k] = -im[k]; }
        radix2_ifft_1024(re, im);
        const size_t base = static_cast<size_t>(t) * kHop;
        for (int n = 0; n < kNfft; ++n) {
            const float w = kHann[static_cast<size_t>(n)];
            y[base + static_cast<size_t>(n)] += re[n] * w;
            wsum[base + static_cast<size_t>(n)] += w * w;
        }
    }
    const size_t trimmed = full - static_cast<size_t>(2 * kPad);
    out_pcm.resize(trimmed);
    for (size_t i = 0; i < trimmed; ++i) {
        const float ws = wsum[i + kPad];
        out_pcm[i] = std::max(-1.0f, std::min(1.0f, ws > 1e-8f ? (y[i + kPad] / ws) : 0.0f));
    }
}

bool KokoroTtsEngine::load_tokens(const std::string& path, std::string& err) {
    std::ifstream ifs(path);
    if (!ifs.is_open()) { err = "Cannot open TTS tokens.txt: " + path; return false; }
    token_to_id_.clear(); split_punct_ids_.clear();
    std::string line;
    while (std::getline(ifs, line)) {
        if (!line.empty() && line.back() == '\r') line.pop_back();
        if (line.empty()) continue;
        if (line.size() >= 3 && line[0] == ' ' && line[1] == ' ') {
            space_token_id_ = std::atoi(line.c_str() + 2);
            token_to_id_[" "] = space_token_id_;
            continue;
        }
        const size_t sp = line.rfind(' ');
        if (sp != std::string::npos && sp > 0) token_to_id_[line.substr(0, sp)] = std::atoi(line.c_str() + sp + 1);
    }
    if (token_to_id_.empty()) { err = "Empty TTS tokens.txt: " + path; return false; }
    for (const char* p : {";", ",", ".", "!", "?"}) {
        auto it = token_to_id_.find(p);
        if (it != token_to_id_.end()) split_punct_ids_.insert(static_cast<int64_t>(it->second));
    }
    return true;
}

bool KokoroTtsEngine::load_lexicon(const std::string& path, FlatLexicon& out_lex, bool lower, std::string& err) {
    std::ifstream ifs(path);
    if (!ifs.is_open()) { err = "Cannot open TTS lexicon: " + path; return false; }
    out_lex.clear();
    out_lex.reserve(lower ? 180000u : 70000u, lower ? 2200000u : 800000u, lower ? 1400000u : 500000u);
    std::string line;
    std::vector<int32_t> ids;
    while (std::getline(ifs, line)) {
        if (!line.empty() && line.back() == '\r') line.pop_back();
        const size_t sp = line.find(' ');
        if (sp == std::string::npos || sp == 0) continue;
        std::string key = lower ? utf8::ascii_tolower(line.substr(0, sp)) : line.substr(0, sp);
        ids.clear();
        for (size_t p = sp + 1; p < line.size();) {
            while (p < line.size() && line[p] == ' ') ++p;
            size_t e = p;
            while (e < line.size() && line[e] != ' ') ++e;
            if (e > p) {
                auto it = token_to_id_.find(line.substr(p, e - p));
                if (it != token_to_id_.end()) ids.push_back(it->second);
            }
            p = e;
        }
        if (!ids.empty()) out_lex.add_unsorted(key, ids.data(), ids.size());
    }
    out_lex.finalize();
    return true;
}

bool KokoroTtsEngine::init(const std::string& acoustic_onnx_path, const std::string& vocos_onnx_path,
                           const std::string& tokens_txt_path, const std::string& lexicon_zh_path,
                           const std::string& lexicon_en_path, int num_threads, std::string& err) {
    std::lock_guard<std::mutex> lk(mu_);
    release();
    restore_active_heap_mode();
    PlatformHooks::instance().apply_thread_qos(ThreadQosClass::Default);
    const auto t0 = std::chrono::steady_clock::now();

    if (!load_tokens(tokens_txt_path, err) ||
        (!lexicon_zh_path.empty() && !load_lexicon(lexicon_zh_path, zh_lex_, false, err)) ||
        (!lexicon_en_path.empty() && !load_lexicon(lexicon_en_path, en_lex_, true, err))) {
        release(); return false;
    }
    const int threads = std::max(1, std::min(num_threads > 0 ? num_threads : 2, 2));
    if (!ort_.init(acoustic_onnx_path, threads, err, /*allow_spinning=*/false, /*low_memory=*/true,
                   /*cache_opt_graph=*/true, /*shrink_arena_mode=*/0) ||
        !vocos_ort_.init(vocos_onnx_path, threads, err, /*allow_spinning=*/false, /*low_memory=*/true,
                         /*cache_opt_graph=*/true, /*shrink_arena_mode=*/0)) {
        err = "Failed to load Matcha/Vocos ONNX: " + err;
        release(); return false;
    }
    sample_rate_ = 16000;
    backend_label_ = "Matcha-TTS + Vocos 16kHz (FP32)";
    ready_ = true;
    trim_native_heap();
    const int64_t ms = std::chrono::duration_cast<std::chrono::milliseconds>(std::chrono::steady_clock::now() - t0).count();
    log_info("KokoroTts", "Initialized %s in %lldms (sr=%d zh=%zu en=%zu threads=%d)",
             backend_label_.c_str(), static_cast<long long>(ms), sample_rate_, zh_lex_.size(), en_lex_.size(), threads);
    return true;
}

bool KokoroTtsEngine::init_vocab_only_for_test(
    const std::string& tokens_txt_path, const std::string& lexicon_zh_path,
    const std::string& lexicon_en_path, bool /*matcha_mode*/, std::string& err) {
    std::lock_guard<std::mutex> lk(mu_);
    release();
    if (!load_tokens(tokens_txt_path, err) ||
        (!lexicon_zh_path.empty() && !load_lexicon(lexicon_zh_path, zh_lex_, false, err)) ||
        (!lexicon_en_path.empty() && !load_lexicon(lexicon_en_path, en_lex_, true, err))) {
        release(); return false;
    }
    sample_rate_ = 16000;
    return true;
}

void KokoroTtsEngine::release() {
    const bool was_ready = ready_;
    ort_.release(); vocos_ort_.release();
    sample_rate_ = 16000; ready_ = false; backend_label_ = "未初始化";
    token_to_id_.clear(); split_punct_ids_.clear(); zh_lex_.clear(); en_lex_.clear();
    if (was_ready) trim_native_heap(true);
}

void KokoroTtsEngine::append_english_word_tokens(std::string_view raw_word, std::vector<int64_t>& out) const {
    if (raw_word.empty()) return;
    const std::string low = utf8::ascii_tolower(std::string(raw_word));
    auto append = [&](const uint16_t* ids, size_t n) {
        for (size_t i = 0; i < n; ++i) out.push_back(static_cast<int64_t>(ids[i]));
    };
    auto push_sym = [&](const char* sym) {
        auto it = token_to_id_.find(sym);
        if (it != token_to_id_.end()) out.push_back(it->second);
    };
    auto spell_letters = [&]() {
        bool any = false;
        const uint16_t* ids = nullptr; size_t n = 0;
        for (char c : low) {
            if (c >= 'a' && c <= 'z' && en_lex_.find(std::string_view(&c, 1), ids, n)) {
                if (any) out.push_back(space_token_id_);
                append(ids, n);
                any = true;
            }
        }
    };

    static const std::unordered_set<std::string> kAcronyms = {
        "ai","gpu","npu","cpu","llm","api","sdk","tts","asr","gdp","ram","usb","ceo","cfo","cto",
        "rtx","amd","tsmc","fbi","cia","ipo","usd","soc","vpn","url","sql","mcp","hbm","dram","vram","asic","fpga"
    };
    const bool all_upper = raw_word.size() >= 2 && raw_word.size() <= 4 &&
                           std::all_of(raw_word.begin(), raw_word.end(), [](char c) { return c >= 'A' && c <= 'Z'; });
    if (all_upper && kAcronyms.count(low)) { spell_letters(); return; }

    const uint16_t* ids = nullptr; size_t n = 0;
    if (en_lex_.find(low, ids, n)) { append(ids, n); return; }

    auto try_stem = [&](size_t strip, const char* s1, const char* s2 = nullptr) -> bool {
        if (low.size() <= strip + 1) return false;
        if (!en_lex_.find(std::string_view(low.data(), low.size() - strip), ids, n)) return false;
        append(ids, n);
        if (s1) push_sym(s1);
        if (s2) push_sym(s2);
        return true;
    };
    if (low.size() > 3 && low.compare(low.size() - 2, 2, "'s") == 0 && try_stem(2, "z")) return;
    if (low.size() > 4 && low.compare(low.size() - 2, 2, "es") == 0) {
        if (en_lex_.find(std::string_view(low.data(), low.size() - 1), ids, n) ||
            en_lex_.find(std::string_view(low.data(), low.size() - 2), ids, n)) {
            append(ids, n);
            const uint16_t last = n > 0 ? ids[n - 1] : 0;
            auto is_sibilant = [&](const char* s) {
                auto it = token_to_id_.find(s);
                return it != token_to_id_.end() && static_cast<uint16_t>(it->second) == last;
            };
            if (is_sibilant("s") || is_sibilant("z") || is_sibilant("\xCA\x83") || is_sibilant("\xCA\x92") ||
                is_sibilant("\xCA\xA7") || is_sibilant("\xCA\xA4")) push_sym("\xC9\xAA");
            push_sym("z");
            return;
        }
    }
    if (low.size() > 3 && low.back() == 's' && try_stem(1, "z")) return;
    if (low.size() > 5 && low.compare(low.size() - 3, 3, "ing") == 0 && try_stem(3, "\xC9\xAA", "\xC5\x8B")) return;
    if (low.size() > 4 && low.compare(low.size() - 2, 2, "ed") == 0 && try_stem(2, "d")) return;
    if (low.size() > 4 && low.compare(low.size() - 2, 2, "ly") == 0 && try_stem(2, "l", "i")) return;
    spell_letters();
}

std::vector<std::vector<int64_t>> KokoroTtsEngine::text_to_token_chunks(
    const std::string& text, const std::string& lang_code, size_t max_inner_tokens) const {
    const std::string pre = preprocess_text(text, lang_code);
    if (pre.empty()) return {};

    std::vector<size_t> offs; std::vector<uint32_t> cps;
    offs.reserve(pre.size() + 1); cps.reserve(pre.size());
    for (size_t pos = 0; pos < pre.size();) { offs.push_back(pos); cps.push_back(utf8::next_cp(pre, pos)); }
    offs.push_back(pre.size());

    auto tok_id = [&](const char* s) -> int64_t {
        auto it = token_to_id_.find(s);
        return it != token_to_id_.end() ? static_cast<int64_t>(it->second) : -1;
    };
    const int64_t pid_dot = tok_id("."), pid_excl = tok_id("!"), pid_q = tok_id("?");
    auto is_term = [&](int64_t id) { return id >= 0 && (id == pid_dot || id == pid_excl || id == pid_q); };

    std::vector<int64_t> all;
    all.reserve(cps.size() * 3);
    bool prev_en = false;
    for (size_t i = 0; i < cps.size();) {
        const uint32_t cp = cps[i];
        if (utf8::is_han_cp(cp)) {
            if (prev_en && !all.empty() && all.back() != space_token_id_ && !split_punct_ids_.count(all.back()))
                all.push_back(space_token_id_);
            bool ok = false;
            for (size_t len = std::min<size_t>(8, cps.size() - i); len >= 1; --len) {
                const uint16_t* ids = nullptr; size_t n = 0;
                if (zh_lex_.find({pre.data() + offs[i], offs[i + len] - offs[i]}, ids, n)) {
                    for (size_t k = 0; k < n; ++k) all.push_back(static_cast<int64_t>(ids[k]));
                    i += len; ok = true; break;
                }
            }
            if (!ok) ++i;
            prev_en = false;
        } else if (utf8::is_ascii_alpha(cp)) {
            size_t j = i + 1;
            while (j < cps.size() && (utf8::is_ascii_alpha(cps[j]) ||
                                      (cps[j] == '\'' && j + 1 < cps.size() && utf8::is_ascii_alpha(cps[j + 1])))) ++j;
            if (!all.empty() && all.back() != space_token_id_ && !split_punct_ids_.count(all.back()))
                all.push_back(space_token_id_);
            append_english_word_tokens({pre.data() + offs[i], offs[j] - offs[i]}, all);
            i = j; prev_en = true;
        } else if (utf8::is_ws_cp(cp) || cp == '/') {
            if (prev_en && !all.empty() && all.back() != space_token_id_ && !split_punct_ids_.count(all.back()))
                all.push_back(space_token_id_);
            ++i;
        } else {
            const char* ptok = map_punct_to_matcha(cp);
            if (ptok[0]) {
                const int64_t pid = tok_id(ptok);
                if (pid >= 0) {
                    while (!all.empty() && all.back() == space_token_id_) all.pop_back();
                    if (!all.empty()) {
                        if (split_punct_ids_.count(all.back()) && split_punct_ids_.count(pid)) {
                            if (is_term(pid) && !is_term(all.back())) all.back() = pid;
                        } else { all.push_back(pid); }
                    }
                }
            }
            prev_en = false; ++i;
        }
    }

    while (!all.empty() && (all.front() == space_token_id_ || split_punct_ids_.count(all.front()))) all.erase(all.begin());
    while (!all.empty() && all.back() == space_token_id_) all.pop_back();
    if (all.empty()) return {};

    // Clause-aware Matcha chunking with mandatory terminal EOS anchor ('.'/'!'/'?').
    std::vector<std::vector<int64_t>> clauses, grouped, out;
    std::vector<int64_t> cur;
    for (int64_t id : all) {
        if (cur.empty() && id == space_token_id_) continue;
        cur.push_back(id);
        if (split_punct_ids_.count(id)) { clauses.push_back(std::move(cur)); cur.clear(); }
    }
    if (!cur.empty()) clauses.push_back(std::move(cur));

    const size_t limit = std::max<size_t>(24, std::min<size_t>(max_inner_tokens, 508));
    constexpr size_t kMinTok = 8;
    const size_t hard_lim = std::max<size_t>(limit + 20, 64);
    for (auto& cl : clauses) {
        if (!cur.empty() && cur.size() >= kMinTok && cur.size() + cl.size() > limit) {
            grouped.push_back(std::move(cur)); cur = std::move(cl);
        } else { cur.insert(cur.end(), cl.begin(), cl.end()); }
    }
    if (!cur.empty()) {
        if (!grouped.empty() && cur.size() < kMinTok && grouped.back().size() + cur.size() <= limit + kMinTok)
            grouped.back().insert(grouped.back().end(), cur.begin(), cur.end());
        else grouped.push_back(std::move(cur));
    }

    for (auto& ch : grouped) {
        for (size_t p = 0; p < ch.size();) {
            size_t take = ch.size() - p;
            if (take > hard_lim) {
                take = hard_lim;
                for (size_t k = p + hard_lim; k > p + hard_lim / 2; --k)
                    if (ch[k - 1] == space_token_id_) { take = k - p; break; }
            }
            std::vector<int64_t> piece(ch.begin() + static_cast<ptrdiff_t>(p), ch.begin() + static_cast<ptrdiff_t>(p + take));
            p += take;
            while (p < ch.size() && ch[p] == space_token_id_) ++p;
            while (!piece.empty() && piece.front() == space_token_id_) piece.erase(piece.begin());
            while (!piece.empty() && piece.back() == space_token_id_) piece.pop_back();
            if (piece.empty()) continue;
            if (pid_dot >= 0 && !is_term(piece.back())) {
                if (split_punct_ids_.count(piece.back())) piece.back() = pid_dot;
                else piece.push_back(pid_dot);
            }
            out.push_back(std::move(piece));
        }
    }
    return out;
}

KokoroTtsResult KokoroTtsEngine::synthesize_stream(
    const std::string& text, const std::string& lang_code, const std::string& /*speaker_key*/,
    float speed, const KokoroChunkCallback& on_chunk, std::atomic<bool>* cancel_flag) {
    KokoroTtsResult res;
    std::lock_guard<std::mutex> lk(mu_);
    if (!ready_) { res.error = "Matcha-TTS engine not initialized"; return res; }
    ScopedTrace tr("KokoroTts::synthesize");
    PlatformHooks::instance().apply_thread_qos(ThreadQosClass::Default);
    const auto t0 = std::chrono::steady_clock::now();
    res.backend = backend_label_; res.sample_rate = sample_rate_;

    const auto tg0 = std::chrono::steady_clock::now();
    const auto chunks = text_to_token_chunks(text, lang_code, 44u);
    res.g2p_ms = std::chrono::duration_cast<std::chrono::milliseconds>(std::chrono::steady_clock::now() - tg0).count();
    if (chunks.empty()) { res.error = "TTS G2P produced 0 tokens"; return res; }

    const float clamped_speed = std::max(0.7f, std::min(1.5f, speed));
    const float length_scale = std::max(0.95f, std::min(1.40f, 1.14f / clamped_speed));
    for (size_t ci = 0; ci < chunks.size(); ++ci) {
        if (cancel_flag && cancel_flag->load(std::memory_order_acquire)) { res.cancelled = true; break; }
        const auto& inner = chunks[ci];
        res.num_tokens += static_cast<int>(inner.size());
        const auto ts0 = std::chrono::steady_clock::now();
        std::vector<float> mel, mag, cx, cy, pcm;
        int n_frames = 0, n_bins = 0;
        std::string run_err;
        if (!ort_.run_matcha_acoustic(inner.data(), inner.size(), 0.667f, length_scale, mel, n_frames, run_err)) {
            res.error = "Matcha acoustic inference failed: " + run_err; break;
        }
        if (!vocos_ort_.run_vocos_16k(mel.data(), n_frames, mag, cx, cy, n_bins, run_err)) {
            res.error = "Vocos inference failed: " + run_err; break;
        }
        vocos_istft_1024_hop256(mag.data(), cx.data(), cy.data(), n_bins, n_frames, pcm);
        trim_and_fade_matcha_pcm(pcm, sample_rate_, ci == 0, ci + 1 == chunks.size());
        res.synth_ms += std::chrono::duration_cast<std::chrono::milliseconds>(std::chrono::steady_clock::now() - ts0).count();
        res.num_samples += static_cast<int>(pcm.size());
        if (on_chunk) {
            if (!on_chunk(pcm.data(), pcm.size(), static_cast<int>(ci), ci + 1 == chunks.size())) {
                res.cancelled = true; break;
            }
        } else {
            res.pcm.insert(res.pcm.end(), pcm.begin(), pcm.end());
        }
    }
    res.total_ms = std::chrono::duration_cast<std::chrono::milliseconds>(std::chrono::steady_clock::now() - t0).count();
    return res;
}

}  // namespace offline_ai
