#include "offline_ai/text_processing.h"

#include <algorithm>
#include <cstdio>
#include <unordered_set>

#include "offline_ai/utf8_utils.h"

namespace offline_ai {

namespace {

const char* kZhDigits[10] = {"零", "一", "二", "三", "四", "五", "六", "七", "八", "九"};
const char* kZhUnits[4] = {"", "十", "百", "千"};
const char* kZhGroups[4] = {"", "万", "亿", "万亿"};

std::string read_group_zh(const std::string& grp4) {
    std::string s;
    bool zero = false;
    for (int i = 0; i < 4; ++i) {
        const int d = grp4[static_cast<size_t>(i)] - '0';
        if (d == 0) {
            zero = !s.empty();
            continue;
        }
        if (zero) {
            s += "零";
            zero = false;
        }
        s += kZhDigits[d];
        s += kZhUnits[3 - i];
    }
    return s;
}

bool contains_any(const std::string& s, const std::vector<std::string>& needles) {
    for (const auto& n : needles) {
        if (s.find(n) != std::string::npos) return true;
    }
    return false;
}

bool is_strong_clause_punct(uint32_t cp) {
    return cp == 0x3002 /* 。 */ || cp == 0xFF01 /* ！ */ || cp == 0xFF1F /* ？ */ ||
           cp == 0xFF1B /* ； */ || cp == '.' || cp == '!' || cp == '?' || cp == ';' || cp == '\n';
}

bool is_comma_cp(uint32_t cp) {
    return cp == 0xFF0C /* ， */ || cp == ',';
}

bool is_clause_non_terminal_mark(const std::string& text, size_t byte_pos, uint32_t cp, size_t cp_bytes) {
    if (cp != '.' && cp != ',') return false;
    const uint32_t prev = byte_pos > 0 ? utf8::prev_cp(text, byte_pos) : 0;
    const uint32_t next = (byte_pos + cp_bytes < text.size()) ? utf8::peek_cp(text, byte_pos + cp_bytes) : 0;
    if (utf8::is_ascii_digit(prev) && utf8::is_ascii_digit(next)) {
        return true;
    }
    if (cp == '.' && utf8::is_ascii_alpha(prev) && utf8::is_ascii_alpha(next)) {
        return true;
    }
    return false;
}

bool has_han_char(const std::string& s) {
    size_t pos = 0;
    while (pos < s.size()) {
        if (utf8::is_han_cp(utf8::next_cp(s, pos))) return true;
    }
    return false;
}

std::vector<std::string> split_long_sentence_by_comma(const std::string& sentence) {
    const std::string trimmed = utf8::trim(sentence);
    if (trimmed.empty()) return {};
    const bool is_cjk = has_han_char(trimmed);
    const size_t max_len = is_cjk ? 48 : 120;
    const size_t min_sub = is_cjk ? 16 : 40;
    const size_t total_chars = utf8::char_count(trimmed);
    if (total_chars <= max_len) {
        return {trimmed};
    }

    std::vector<std::string> pieces;
    size_t start_byte = 0;
    size_t start_char = 0;
    size_t pos = 0;
    size_t cur_char = 0;
    while (pos < trimmed.size()) {
        size_t cp_bytes = 0;
        const uint32_t cp = utf8::peek_cp(trimmed, pos, &cp_bytes);
        const size_t next_pos = pos + cp_bytes;
        const size_t next_char = cur_char + 1;
        if (is_comma_cp(cp) && !is_clause_non_terminal_mark(trimmed, pos, cp, cp_bytes) &&
            (next_char - start_char) >= min_sub && (total_chars - next_char) >= min_sub) {
            const std::string part = utf8::trim(trimmed.substr(start_byte, next_pos - start_byte));
            if (!part.empty()) {
                pieces.push_back(part);
                start_byte = next_pos;
                start_char = next_char;
            }
        }
        pos = next_pos;
        cur_char = next_char;
    }
    const std::string tail = utf8::trim(trimmed.substr(start_byte));
    if (!tail.empty()) {
        pieces.push_back(tail);
    }
    return pieces;
}

// Strip one leading echoed prompt/speaker label matching GENERIC_PREFIX_RE from HyMtPromptBuilder.ets.
std::string strip_one_generic_prefix(const std::string& input) {
    const std::string s = utf8::trim_start(input);
    if (s.empty()) return s;

    auto consume_colon_ws = [&](size_t pos) -> std::string {
        while (pos < s.size()) {
            size_t nb = 0;
            const uint32_t cp = utf8::peek_cp(s, pos, &nb);
            if (!utf8::is_ws_cp(cp)) break;
            pos += nb;
        }
        if (pos < s.size()) {
            size_t nb = 0;
            const uint32_t cp = utf8::peek_cp(s, pos, &nb);
            if (cp == ':' || cp == 0xFF1A /* ： */) {
                pos += nb;
            }
        }
        return utf8::trim_start(s.substr(pos));
    };

    // Pattern 1: [(【] (说话人 [A-F] | 我 | 对方) [)】]
    size_t b0 = 0;
    const uint32_t open_cp = utf8::peek_cp(s, 0, &b0);
    if (open_cp == '(' || open_cp == '[' || open_cp == 0x3010 /* 【 */) {
        size_t p = b0;
        while (p < s.size() && utf8::is_ws_cp(utf8::peek_cp(s, p))) {
            utf8::next_cp(s, p);
        }
        bool inner_ok = false;
        const std::string spk_lit = "说话人";
        if (utf8::starts_with(s.substr(p), spk_lit)) {
            p += spk_lit.size();
            while (p < s.size() && utf8::is_ws_cp(utf8::peek_cp(s, p))) utf8::next_cp(s, p);
            if (p < s.size() && s[p] >= 'A' && s[p] <= 'F') {
                p += 1;
                inner_ok = true;
            }
        } else if (utf8::starts_with(s.substr(p), "我")) {
            p += std::string("我").size();
            inner_ok = true;
        } else if (utf8::starts_with(s.substr(p), "对方")) {
            p += std::string("对方").size();
            inner_ok = true;
        }
        if (inner_ok) {
            while (p < s.size() && utf8::is_ws_cp(utf8::peek_cp(s, p))) utf8::next_cp(s, p);
            size_t cb = 0;
            const uint32_t close_cp = utf8::peek_cp(s, p, &cb);
            if (close_cp == ')' || close_cp == ']' || close_cp == 0x3011 /* 】 */) {
                return consume_colon_ws(p + cb);
            }
        }
    }

    // Pattern 2: 说话人 [A-F]
    const std::string spk_lit = "说话人";
    if (utf8::starts_with(s, spk_lit)) {
        size_t p = spk_lit.size();
        while (p < s.size() && utf8::is_ws_cp(utf8::peek_cp(s, p))) utf8::next_cp(s, p);
        if (p < s.size() && s[p] >= 'A' && s[p] <= 'F') {
            return consume_colon_ws(p + 1);
        }
    }

    // Pattern 3: simple literals
    static const char* kSimpleLabels[] = {"翻译结果", "待翻译文本", "译文"};
    for (const char* lbl : kSimpleLabels) {
        const std::string lit(lbl);
        if (utf8::starts_with(s, lit)) {
            return consume_colon_ws(lit.size());
        }
    }

    // Pattern 4: 前文参考 (optional parenthesized note)
    const std::string prev_ref = "前文参考";
    if (utf8::starts_with(s, prev_ref)) {
        size_t p = prev_ref.size();
        size_t nb = 0;
        const uint32_t cp = utf8::peek_cp(s, p, &nb);
        if (cp == '(' || cp == 0xFF08 /* （ */) {
            size_t q = p + nb;
            while (q < s.size()) {
                size_t qb = 0;
                const uint32_t qcp = utf8::peek_cp(s, q, &qb);
                q += qb;
                if (qcp == ')' || qcp == 0xFF09 /* ） */) {
                    p = q;
                    break;
                }
            }
        }
        return consume_colon_ws(p);
    }

    // Pattern 5: 仅作语境 / 仅做语境 + up to 16 non-colon/newline chars
    static const char* kCtxLabels[] = {"仅作语境", "仅做语境"};
    for (const char* lbl : kCtxLabels) {
        const std::string lit(lbl);
        if (utf8::starts_with(s, lit)) {
            size_t p = lit.size();
            int extra = 0;
            while (p < s.size() && extra < 16) {
                size_t nb = 0;
                const uint32_t cp = utf8::peek_cp(s, p, &nb);
                if (cp == ':' || cp == 0xFF1A || cp == '\n') break;
                p += nb;
                ++extra;
            }
            return consume_colon_ws(p);
        }
    }

    return s;
}

}  // namespace

std::string normalize_source_lang_lock(const std::string& raw) {
    const std::string key = utf8::ascii_tolower(utf8::trim(raw));
    static const std::unordered_set<std::string> kAllowed = {
        "auto", "zh", "en", "ja", "ko", "yue", "fr", "de", "es", "ru", "pt", "it", "th", "vi"
    };
    return kAllowed.count(key) ? key : "auto";
}

std::string map_qwen3_language_to_code(const std::string& lang_name) {
    const std::string key = utf8::ascii_tolower(utf8::trim(lang_name));
    if (key == "chinese" || key == "mandarin" || key == "zh") return "zh";
    if (key == "english" || key == "en") return "en";
    if (key == "cantonese" || key == "yue") return "yue";
    if (key == "japanese" || key == "ja") return "ja";
    if (key == "korean" || key == "ko") return "ko";
    if (key == "french" || key == "fr") return "fr";
    if (key == "german" || key == "de") return "de";
    if (key == "spanish" || key == "es") return "es";
    if (key == "russian" || key == "ru") return "ru";
    if (key == "portuguese" || key == "pt") return "pt";
    if (key == "italian" || key == "it") return "it";
    if (key == "thai" || key == "th") return "th";
    if (key == "vietnamese" || key == "vi") return "vi";
    if (key == "arabic" || key == "ar") return "ar";
    if (key == "indonesian" || key == "id") return "id";
    if (key == "turkish" || key == "tr") return "tr";
    if (key == "hindi" || key == "hi") return "hi";
    if (key == "malay" || key == "ms") return "ms";
    if (key == "dutch" || key == "nl") return "nl";
    if (key == "swedish" || key == "sv") return "sv";
    if (key == "danish" || key == "da") return "da";
    if (key == "finnish" || key == "fi") return "fi";
    if (key == "polish" || key == "pl") return "pl";
    if (key == "czech" || key == "cs") return "cs";
    if (key == "filipino" || key == "fil") return "fil";
    if (key == "persian" || key == "fa") return "fa";
    if (key == "greek" || key == "el") return "el";
    if (key == "romanian" || key == "ro") return "ro";
    if (key == "hungarian" || key == "hu") return "hu";
    if (key == "macedonian" || key == "mk") return "mk";
    return "";
}

std::string map_lang_code_to_qwen3_tts(const std::string& lang_code) {
    const std::string c = utf8::ascii_tolower(utf8::trim(lang_code));
    if (c == "zh") return "chinese";
    if (c == "en") return "english";
    if (c == "ja") return "japanese";
    if (c == "ko") return "korean";
    if (c == "fr") return "french";
    if (c == "de") return "german";
    if (c == "es") return "spanish";
    if (c == "ru") return "russian";
    if (c == "pt") return "portuguese";
    if (c == "it") return "italian";
    return "auto";
}

bool is_qwen3_tts_supported_lang(const std::string& lang_code) {
    const std::string c = utf8::ascii_tolower(utf8::trim(lang_code));
    return c == "zh" || c == "en" || c == "ja" || c == "ko" || c == "fr" ||
           c == "de" || c == "es" || c == "ru" || c == "pt" || c == "it";
}

std::string language_display_name(const std::string& lang_code) {
    const std::string c = utf8::ascii_tolower(utf8::trim(lang_code));
    if (c == "zh") return "中文";
    if (c == "en") return "英语";
    if (c == "ja") return "日语";
    if (c == "ko") return "韩语";
    if (c == "yue") return "粤语";
    if (c == "fr") return "法语";
    if (c == "de") return "德语";
    if (c == "es") return "西班牙语";
    if (c == "ru") return "俄语";
    if (c == "pt") return "葡萄牙语";
    if (c == "it") return "意大利语";
    if (c == "th") return "泰语";
    if (c == "vi") return "越南语";
    return "中文";
}

std::string detect_text_language(const std::string& text, const std::string& locked_lang) {
    if (locked_lang != "auto" && !locked_lang.empty()) {
        return locked_lang;
    }
    int cjk = 0;
    int kana = 0;
    int hangul = 0;
    int latin = 0;
    bool other_script = false;
    int yue_markers = 0;
    bool mandarin_marker = false;

    static const std::unordered_set<uint32_t> kYueSet = {
        0x5605 /* 嘅 */, 0x55BA /* 喺 */, 0x5497 /* 咗 */, 0x4F62 /* 佢 */, 0x5187 /* 冇 */,
        0x5514 /* 唔 */, 0x5572 /* 啲 */, 0x54A9 /* 咩 */, 0x560E /* 㗎 */, 0x5587 /* 喇 */,
        0x5622 /* 嘢 */, 0x569F /* 嚟 */, 0x7793 /* 瞓 */
    };
    static const std::unordered_set<uint32_t> kMandarinSet = {
        0x8FD9 /* 这 */, 0x5417 /* 吗 */, 0x4EEC /* 们 */, 0x8BF4 /* 说 */,
        0x8BF7 /* 请 */, 0x8C22 /* 谢 */, 0x8FD8 /* 还 */
    };

    size_t pos = 0;
    while (pos < text.size()) {
        const uint32_t code = utf8::next_cp(text, pos);
        if (kMandarinSet.count(code)) {
            mandarin_marker = true;
        }
        if (utf8::is_kana_cp(code)) {
            kana += 1;
        } else if (utf8::is_hangul_cp(code)) {
            hangul += 1;
        } else if (utf8::is_han_cp(code)) {
            cjk += 1;
            if (kYueSet.count(code)) {
                yue_markers += 1;
            }
        } else if (utf8::is_ascii_alpha(code)) {
            latin += 1;
        } else if (code > 0x7F && code != 0x00A0 && !(code >= 0x2000 && code <= 0x206F) &&
                   !(code >= 0x3000 && code <= 0x303F) && !(code >= 0x30FB && code <= 0x30FE) &&
                   !(code >= 0xFF01 && code <= 0xFF20) && !(code >= 0xFF3B && code <= 0xFF40) &&
                   !(code >= 0xFF5B && code <= 0xFF65)) {
            other_script = true;
        }
    }

    if (other_script || (latin > 0 && cjk + kana + hangul > 0) || (hangul > 0 && kana > 0)) {
        return "und";
    }
    if (hangul > 0) {
        return (hangul >= 2 && cjk == 0) ? "ko" : "und";
    }
    if (kana > 0) {
        return (kana >= 2 && kana * 3 >= cjk && !mandarin_marker && yue_markers == 0) ? "ja" : "und";
    }
    if (cjk > 0) {
        if (yue_markers >= 1) {
            return mandarin_marker ? "und" : "yue";
        }
        if (mandarin_marker || cjk >= 2) {
            return "zh";
        }
        return "und";
    }
    if (latin > 0) {
        static const std::unordered_set<std::string> kEnAnchors = {
            "the", "and", "is", "are", "was", "were", "that", "this", "with", "for", "from",
            "have", "has", "had", "not", "but", "you", "your", "they", "we", "our", "would",
            "should", "could", "what", "when", "where", "why", "which", "about", "into",
            "there", "here", "everyone", "hello", "please", "yes", "no", "okay", "sir", "mr",
            "in", "of", "to", "on", "it"
        };
        std::string cur;
        for (size_t i = 0; i <= text.size(); ++i) {
            const char ch = (i < text.size()) ? text[i] : ' ';
            if ((ch >= 'A' && ch <= 'Z') || (ch >= 'a' && ch <= 'z')) {
                cur.push_back((ch >= 'A' && ch <= 'Z') ? static_cast<char>(ch - 'A' + 'a') : ch);
            } else {
                if (!cur.empty()) {
                    if (kEnAnchors.count(cur)) return "en";
                    cur.clear();
                }
            }
        }
    }
    return "und";
}

// ---- TextNormalizer ----

std::string TextNormalizer::read_integer_zh(const std::string& digits) {
    size_t start = 0;
    while (start + 1 < digits.size() && digits[start] == '0') {
        ++start;
    }
    const std::string trimmed = digits.substr(start);
    if (trimmed.empty() || trimmed == "0") {
        return "零";
    }
    if (trimmed.size() > 16) {
        std::string spelled;
        for (char c : trimmed) {
            if (c >= '0' && c <= '9') spelled += kZhDigits[c - '0'];
        }
        return spelled;
    }
    std::vector<std::string> groups;
    for (size_t end = trimmed.size(); end > 0;) {
        const size_t beg = end > 4 ? (end - 4) : 0;
        groups.insert(groups.begin(), trimmed.substr(beg, end - beg));
        end = beg;
    }
    std::string result;
    bool pending_zero = false;
    for (size_t g = 0; g < groups.size(); ++g) {
        std::string grp = groups[g];
        if (grp.size() < 4) grp = std::string(4 - grp.size(), '0') + grp;
        const size_t group_idx = groups.size() - 1 - g;
        if (grp == "0000") {
            pending_zero = !result.empty();
            continue;
        }
        if (!result.empty() && (pending_zero || grp[0] == '0')) {
            result += "零";
        }
        pending_zero = false;
        result += read_group_zh(grp);
        if (group_idx < 4) result += kZhGroups[group_idx];
    }
    const std::string yi_shi = "一十";
    if (utf8::starts_with(result, yi_shi)) {
        result = result.substr(std::string("一").size());
    }
    return result;
}

std::string TextNormalizer::read_number_zh(const std::string& num) {
    const size_t dot = num.find('.');
    const std::string int_part = (dot != std::string::npos) ? num.substr(0, dot) : num;
    const std::string frac = (dot != std::string::npos) ? num.substr(dot + 1) : "";
    std::string result = read_integer_zh(int_part);
    if (!frac.empty()) {
        result += "点";
        for (char c : frac) {
            if (c >= '0' && c <= '9') result += kZhDigits[c - '0'];
        }
    }
    return result;
}

std::string TextNormalizer::normalize(const std::string& text, const std::string& lang_code) {
    // 1. Strip thousands separators: (\d),(?=\d{3}(?!\d))
    std::string out;
    out.reserve(text.size());
    for (size_t i = 0; i < text.size(); ++i) {
        if (text[i] == ',' && i > 0 && std::isdigit(static_cast<unsigned char>(text[i - 1])) &&
            i + 3 < text.size() &&
            std::isdigit(static_cast<unsigned char>(text[i + 1])) &&
            std::isdigit(static_cast<unsigned char>(text[i + 2])) &&
            std::isdigit(static_cast<unsigned char>(text[i + 3])) &&
            (i + 4 >= text.size() || !std::isdigit(static_cast<unsigned char>(text[i + 4])))) {
            continue;
        }
        out.push_back(text[i]);
    }

    if (lang_code != "zh" && lang_code != "yue") {
        return out;
    }

    // 2. Percentages: (\d+(?:\.\d+)?)\s*[%％] -> 百分之 + read_number_zh
    std::string pct;
    pct.reserve(out.size() * 2);
    for (size_t i = 0; i < out.size();) {
        if (std::isdigit(static_cast<unsigned char>(out[i]))) {
            size_t j = i;
            while (j < out.size() && std::isdigit(static_cast<unsigned char>(out[j]))) ++j;
            if (j + 1 < out.size() && out[j] == '.' && std::isdigit(static_cast<unsigned char>(out[j + 1]))) {
                ++j;
                while (j < out.size() && std::isdigit(static_cast<unsigned char>(out[j]))) ++j;
            }
            size_t k = j;
            while (k < out.size() && (out[k] == ' ' || out[k] == '\t')) ++k;
            size_t pct_len = 0;
            if (k < out.size() && out[k] == '%') {
                pct_len = 1;
            } else if (k + 2 < out.size() &&
                       static_cast<unsigned char>(out[k]) == 0xEF &&
                       static_cast<unsigned char>(out[k + 1]) == 0xBC &&
                       static_cast<unsigned char>(out[k + 2]) == 0x85 /* ％ */) {
                pct_len = 3;
            }
            if (pct_len > 0) {
                pct += "百分之";
                pct += read_number_zh(out.substr(i, j - i));
                i = k + pct_len;
                continue;
            }
        }
        pct.push_back(out[i]);
        ++i;
    }

    // 3. Decimals: (\d+)\.(\d+) -> read_number_zh
    std::string final_out;
    final_out.reserve(pct.size() * 2);
    for (size_t i = 0; i < pct.size();) {
        if (std::isdigit(static_cast<unsigned char>(pct[i]))) {
            size_t j = i;
            while (j < pct.size() && std::isdigit(static_cast<unsigned char>(pct[j]))) ++j;
            if (j + 1 < pct.size() && pct[j] == '.' && std::isdigit(static_cast<unsigned char>(pct[j + 1]))) {
                size_t k = j + 1;
                while (k < pct.size() && std::isdigit(static_cast<unsigned char>(pct[k]))) ++k;
                final_out += read_number_zh(pct.substr(i, k - i));
                i = k;
                continue;
            }
        }
        final_out.push_back(pct[i]);
        ++i;
    }
    return final_out;
}

// ---- ClauseSplitter ----

std::vector<std::string> ClauseSplitter::split_for_streaming(const std::string& text, int min_chars) {
    const std::string trimmed = utf8::trim(text);
    if (trimmed.empty()) return {};

    std::vector<std::string> raw;
    std::string current;
    size_t pos = 0;
    while (pos < trimmed.size()) {
        size_t nb = 0;
        const uint32_t cp = utf8::peek_cp(trimmed, pos, &nb);
        current.append(trimmed, pos, nb);
        if (is_strong_clause_punct(cp) && !is_clause_non_terminal_mark(trimmed, pos, cp, nb)) {
            const std::string piece = utf8::trim(current);
            if (!piece.empty()) {
                for (auto& sub : split_long_sentence_by_comma(piece)) {
                    raw.push_back(std::move(sub));
                }
            }
            current.clear();
        }
        pos += nb;
    }
    const std::string rem = utf8::trim(current);
    if (!rem.empty()) {
        for (auto& sub : split_long_sentence_by_comma(rem)) {
            raw.push_back(std::move(sub));
        }
    }
    if (raw.empty()) return {};

    std::vector<std::string> merged;
    const size_t min_c = static_cast<size_t>(std::max(1, min_chars));
    for (const auto& seg : raw) {
        if (!merged.empty() && utf8::char_count(merged.back()) < min_c) {
            merged.back() += seg;
        } else {
            merged.push_back(seg);
        }
    }
    if (merged.size() > 1 && utf8::char_count(merged.back()) < 4) {
        std::string tail = std::move(merged.back());
        merged.pop_back();
        merged.back() += tail;
    }
    return merged;
}

int ClauseSplitter::find_ready_clause_end(
    const std::string& full_text,
    size_t from_byte_idx,
    const std::string& lang_code
) {
    if (from_byte_idx >= full_text.size()) return -1;
    const std::string slice = full_text.substr(from_byte_idx);
    const bool is_cjk = (lang_code == "zh" || lang_code == "ja" || lang_code == "yue");
    const size_t min_strong_chars = is_cjk ? 6 : 16;
    const size_t total_chars = utf8::char_count(slice);
    if (total_chars < min_strong_chars) return -1;

    size_t pos = 0;
    size_t char_idx = 0;
    while (pos < slice.size()) {
        size_t nb = 0;
        const uint32_t cp = utf8::peek_cp(slice, pos, &nb);
        if (char_idx + 1 >= min_strong_chars && is_strong_clause_punct(cp)) {
            if (cp == '.' && pos + nb == slice.size() && pos > 0 &&
                utf8::is_ascii_digit(utf8::prev_cp(slice, pos))) {
                return -1;
            }
            if (!is_clause_non_terminal_mark(slice, pos, cp, nb)) {
                return static_cast<int>(from_byte_idx + pos + nb);
            }
        }
        pos += nb;
        ++char_idx;
    }

    const size_t comma_threshold = is_cjk ? 18 : 48;
    if (total_chars < comma_threshold) return -1;

    pos = 0;
    char_idx = 0;
    while (pos < slice.size()) {
        size_t nb = 0;
        const uint32_t cp = utf8::peek_cp(slice, pos, &nb);
        if (char_idx + 1 >= comma_threshold && is_comma_cp(cp) &&
            !is_clause_non_terminal_mark(slice, pos, cp, nb) &&
            !(pos + nb == slice.size() && pos > 0 && utf8::is_ascii_digit(utf8::prev_cp(slice, pos)))) {
            return static_cast<int>(from_byte_idx + pos + nb);
        }
        pos += nb;
        ++char_idx;
    }
    return -1;
}

// ---- HyMtPromptBuilder ----

std::string HyMtPromptBuilder::build_direct_prompt(
    const std::string& source_text,
    const std::string& target_lang_code
) {
    return "将以下文本翻译为" + language_display_name(target_lang_code) +
           "，注意只需要输出翻译后的结果，不要额外解释：\n\n" + utf8::trim(source_text);
}

bool HyMtPromptBuilder::has_echoed_prompt(const std::string& raw_output) {
    static const std::vector<std::string> kMarkers = {
        "前文参考", "待翻译文本", "仅作语境", "仅做语境", "参考上面的信息", "不需要翻译上文", "勿译"
    };
    return contains_any(raw_output, kMarkers);
}

std::string HyMtPromptBuilder::sanitize_output(const std::string& raw_output) {
    std::string cleaned = utf8::trim(raw_output);
    const std::string marker = "待翻译文本";
    const size_t idx = cleaned.rfind(marker);
    if (idx != std::string::npos) {
        cleaned = cleaned.substr(idx);
    }
    for (int i = 0; i < 3; ++i) {
        std::string next = utf8::trim(strip_one_generic_prefix(cleaned));
        if (next == cleaned) break;
        cleaned = std::move(next);
    }
    return cleaned;
}

// ---- RoutingPolicy ----

SensitivityConfig SensitivityConfig::from_id(const std::string& id) {
    const std::string u = utf8::ascii_tolower(utf8::trim(id));
    if (u == "loose") return {"LOOSE", 0.62f, 0.45f};
    if (u == "strict") return {"STRICT", 0.48f, 0.35f};
    return {"STANDARD", 0.55f, 0.40f};
}

RoutingDecision RoutingPolicy::decide(
    const std::string& detected_lang,
    LanguageBasis lang_basis,
    float clean_duration_sec,
    std::optional<float> self_similarity,
    const std::string& target_lang_code,
    bool voiceprint_active,
    const SensitivityConfig& sensitivity
) {
    const bool language_trusted =
        lang_basis == LanguageBasis::Manual ||
        lang_basis == LanguageBasis::Model ||
        lang_basis == LanguageBasis::Script;
    return decide_from_fields(
        detected_lang,
        target_lang_code,
        clean_duration_sec,
        self_similarity,
        voiceprint_active,
        sensitivity,
        language_trusted
    );
}

RoutingDecision RoutingPolicy::decide_from_fields(
    const std::string& detected_lang,
    const std::string& target_lang_code,
    float clean_duration_sec,
    std::optional<float> similarity,
    bool voiceprint_enabled,
    const SensitivityConfig& sensitivity,
    bool language_trusted
) {
    constexpr float kMinDurationForSvSec = 0.80f;
    const std::string det = utf8::ascii_tolower(utf8::trim(detected_lang));
    const std::string tgt = utf8::ascii_tolower(utf8::trim(target_lang_code));
    const bool same_lang = language_trusted && det != "und" && !det.empty() && det == tgt;

    if (!voiceprint_enabled || !similarity.has_value()) {
        if (same_lang) {
            return {SpeakerRole::Self, similarity, "LID降级: 目标语一致", false};
        }
        return {SpeakerRole::Other, similarity, "LID降级: 外语(" + detected_lang + ")", true};
    }

    const float sim = *similarity;
    if (clean_duration_sec < kMinDurationForSvSec && same_lang) {
        return {SpeakerRole::Self, similarity, "短句+目标语一致防误播", false};
    }

    char buf[64];
    if (sim >= sensitivity.high_threshold) {
        std::snprintf(buf, sizeof(buf), "CAM++高置信本人(%.2f)", sim);
        return {SpeakerRole::Self, similarity, buf, false};
    }

    if (sim >= sensitivity.low_threshold) {
        if (same_lang) {
            return {SpeakerRole::Self, similarity, "灰区+LID一致判本人", false};
        }
        return {SpeakerRole::Other, similarity, "灰区+外语(" + detected_lang + ")判对方", true};
    }

    if (same_lang) {
        return {SpeakerRole::Other, similarity, "对方已为目标语，仅记字幕", false};
    }
    std::snprintf(buf, sizeof(buf), "CAM++判定对方(%.2f)", sim);
    return {SpeakerRole::Other, similarity, buf, true};
}

}  // namespace offline_ai
