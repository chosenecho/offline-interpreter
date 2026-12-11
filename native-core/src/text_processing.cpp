#include "offline_ai/text_processing.h"

#include <algorithm>
#include <cstdio>
#include <unordered_map>
#include <unordered_set>

#include "offline_ai/llama_shared.h"
#include "offline_ai/utf8_utils.h"

namespace offline_ai {
namespace {

constexpr const char* kZhDigits[10] = {"零", "一", "二", "三", "四", "五", "六", "七", "八", "九"};
constexpr const char* kZhUnits[4] = {"", "十", "百", "千"};
constexpr const char* kZhGroups[4] = {"", "万", "亿", "万亿"};

std::string read_group_zh(const std::string& grp4) {
    std::string s;
    bool zero = false;
    for (int i = 0; i < 4; ++i) {
        const int d = grp4[static_cast<size_t>(i)] - '0';
        if (d == 0) { zero = !s.empty(); continue; }
        if (zero) { s += "零"; zero = false; }
        s += kZhDigits[d]; s += kZhUnits[3 - i];
    }
    return s;
}

bool is_strong_clause_punct(uint32_t cp) {
    return cp == 0x3002 || cp == 0xFF01 || cp == 0xFF1F || cp == 0xFF1B ||
           cp == '.' || cp == '!' || cp == '?' || cp == ';' || cp == '\n';
}

bool is_non_terminal_dot_or_comma(const std::string& text, size_t byte_pos, uint32_t cp, size_t cp_bytes) {
    if (cp != '.' && cp != ',') return false;
    const uint32_t prev = byte_pos > 0 ? utf8::prev_cp(text, byte_pos) : 0;
    const uint32_t next = (byte_pos + cp_bytes < text.size()) ? utf8::peek_cp(text, byte_pos + cp_bytes) : 0;
    return (utf8::is_ascii_digit(prev) && utf8::is_ascii_digit(next)) ||
           (cp == '.' && utf8::is_ascii_alpha(prev) && utf8::is_ascii_alpha(next));
}

bool has_han(const std::string& s) {
    for (size_t pos = 0; pos < s.size();) if (utf8::is_han_cp(utf8::next_cp(s, pos))) return true;
    return false;
}

std::vector<std::string> split_long_sentence_by_comma(const std::string& sentence) {
    const std::string trimmed = utf8::trim(sentence);
    if (trimmed.empty()) return {};
    const bool is_cjk = has_han(trimmed);
    const size_t max_len = is_cjk ? 56 : 140, min_sub = is_cjk ? 18 : 48;
    const size_t total = utf8::char_count(trimmed);
    if (total <= max_len) return {trimmed};
    std::vector<std::string> out;
    size_t sb = 0, sc = 0, pos = 0, cur = 0;
    while (pos < trimmed.size()) {
        size_t nb = 0;
        const uint32_t cp = utf8::peek_cp(trimmed, pos, &nb);
        const size_t np = pos + nb, nc = cur + 1;
        if ((cp == ',' || cp == 0xFF0C) && !is_non_terminal_dot_or_comma(trimmed, pos, cp, nb) &&
            (nc - sc) >= min_sub && (total - nc) >= min_sub) {
            const std::string part = utf8::trim(trimmed.substr(sb, np - sb));
            if (!part.empty()) { out.push_back(part); sb = np; sc = nc; }
        }
        pos = np; cur = nc;
    }
    const std::string tail = utf8::trim(trimmed.substr(sb));
    if (!tail.empty()) out.push_back(tail);
    return out;
}

std::string strip_one_generic_prefix(const std::string& input) {
    const std::string s = utf8::trim_start(input);
    if (s.empty()) return s;
    auto consume_colon_ws = [&](size_t pos) -> std::string {
        while (pos < s.size() && utf8::is_ws_cp(utf8::peek_cp(s, pos))) utf8::next_cp(s, pos);
        size_t nb = 0;
        const uint32_t cp = pos < s.size() ? utf8::peek_cp(s, pos, &nb) : 0;
        if (cp == ':' || cp == 0xFF1A) pos += nb;
        return utf8::trim_start(s.substr(pos));
    };

    size_t b0 = 0;
    const uint32_t open = utf8::peek_cp(s, 0, &b0);
    if (open == '(' || open == '[' || open == 0x3010) {
        size_t p = b0;
        while (p < s.size() && utf8::is_ws_cp(utf8::peek_cp(s, p))) utf8::next_cp(s, p);
        bool ok = false;
        const std::string spk = "说话人";
        if (utf8::starts_with(s.substr(p), spk)) {
            p += spk.size();
            while (p < s.size() && utf8::is_ws_cp(utf8::peek_cp(s, p))) utf8::next_cp(s, p);
            if (p < s.size() && s[p] >= 'A' && s[p] <= 'F') { ++p; ok = true; }
        } else if (utf8::starts_with(s.substr(p), "我")) { p += std::string("我").size(); ok = true; }
        else if (utf8::starts_with(s.substr(p), "对方")) { p += std::string("对方").size(); ok = true; }
        if (ok) {
            while (p < s.size() && utf8::is_ws_cp(utf8::peek_cp(s, p))) utf8::next_cp(s, p);
            size_t cb = 0;
            const uint32_t close = utf8::peek_cp(s, p, &cb);
            if (close == ')' || close == ']' || close == 0x3011) return consume_colon_ws(p + cb);
        }
    }
    const std::string spk = "说话人";
    if (utf8::starts_with(s, spk)) {
        size_t p = spk.size();
        while (p < s.size() && utf8::is_ws_cp(utf8::peek_cp(s, p))) utf8::next_cp(s, p);
        if (p < s.size() && s[p] >= 'A' && s[p] <= 'F') return consume_colon_ws(p + 1);
    }
    for (const char* lbl : {"翻译结果", "待翻译文本", "译文"}) {
        const std::string lit(lbl);
        if (utf8::starts_with(s, lit)) return consume_colon_ws(lit.size());
    }
    const std::string prev_ref = "前文参考";
    if (utf8::starts_with(s, prev_ref)) {
        size_t p = prev_ref.size(), nb = 0;
        const uint32_t cp = utf8::peek_cp(s, p, &nb);
        if (cp == '(' || cp == 0xFF08) {
            for (size_t q = p + nb; q < s.size();) {
                const uint32_t qc = utf8::next_cp(s, q);
                if (qc == ')' || qc == 0xFF09) { p = q; break; }
            }
        }
        return consume_colon_ws(p);
    }
    for (const char* lbl : {"仅作语境", "仅做语境"}) {
        const std::string lit(lbl);
        if (utf8::starts_with(s, lit)) {
            size_t p = lit.size();
            for (int extra = 0; p < s.size() && extra < 16; ++extra) {
                size_t nb = 0;
                const uint32_t cp = utf8::peek_cp(s, p, &nb);
                if (cp == ':' || cp == 0xFF1A || cp == '\n') break;
                p += nb;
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
        "auto","zh","en","ja","ko","yue","fr","de","es","ru","pt","it","th","vi"
    };
    return kAllowed.count(key) ? key : "auto";
}

std::string map_qwen3_language_to_code(const std::string& lang_name) {
    static const std::unordered_map<std::string, const char*> kMap = {
        {"chinese","zh"}, {"mandarin","zh"}, {"zh","zh"}, {"english","en"}, {"en","en"},
        {"cantonese","yue"}, {"yue","yue"}, {"japanese","ja"}, {"ja","ja"}, {"korean","ko"}, {"ko","ko"},
        {"french","fr"}, {"fr","fr"}, {"german","de"}, {"de","de"}, {"spanish","es"}, {"es","es"},
        {"russian","ru"}, {"ru","ru"}, {"portuguese","pt"}, {"pt","pt"}, {"italian","it"}, {"it","it"},
        {"thai","th"}, {"th","th"}, {"vietnamese","vi"}, {"vi","vi"}, {"arabic","ar"}, {"ar","ar"},
        {"indonesian","id"}, {"id","id"}, {"turkish","tr"}, {"tr","tr"}, {"hindi","hi"}, {"hi","hi"},
        {"malay","ms"}, {"ms","ms"}, {"dutch","nl"}, {"nl","nl"}, {"swedish","sv"}, {"sv","sv"},
        {"danish","da"}, {"da","da"}, {"finnish","fi"}, {"fi","fi"}, {"polish","pl"}, {"pl","pl"},
        {"czech","cs"}, {"cs","cs"}, {"filipino","fil"}, {"fil","fil"}, {"persian","fa"}, {"fa","fa"},
        {"greek","el"}, {"el","el"}, {"romanian","ro"}, {"ro","ro"}, {"hungarian","hu"}, {"hu","hu"},
        {"macedonian","mk"}, {"mk","mk"},
    };
    auto it = kMap.find(utf8::ascii_tolower(utf8::trim(lang_name)));
    return it != kMap.end() ? it->second : "";
}

std::string language_display_name(const std::string& lang_code) {
    static const std::unordered_map<std::string, const char*> kNames = {
        {"zh","中文"}, {"en","英语"}, {"ja","日语"}, {"ko","韩语"}, {"yue","粤语"},
        {"fr","法语"}, {"de","德语"}, {"es","西班牙语"}, {"ru","俄语"}, {"pt","葡萄牙语"},
        {"it","意大利语"}, {"th","泰语"}, {"vi","越南语"},
    };
    auto it = kNames.find(utf8::ascii_tolower(utf8::trim(lang_code)));
    return it != kNames.end() ? it->second : "中文";
}

std::string detect_text_language(const std::string& text, const std::string& locked_lang) {
    if (locked_lang != "auto" && !locked_lang.empty()) return locked_lang;
    int cjk = 0, kana = 0, hangul = 0, latin = 0, yue = 0;
    bool other = false, mand = false;
    static const std::unordered_set<uint32_t> kYue = {0x5605,0x55BA,0x5497,0x4F62,0x5187,0x5514,0x5572,0x54A9,0x560E,0x5587,0x5622,0x569F,0x7793};
    static const std::unordered_set<uint32_t> kMand = {0x8FD9,0x5417,0x4EEC,0x8BF4,0x8BF7,0x8C22,0x8FD8};
    for (size_t pos = 0; pos < text.size();) {
        const uint32_t c = utf8::next_cp(text, pos);
        if (kMand.count(c)) mand = true;
        if (utf8::is_kana_cp(c)) ++kana;
        else if (utf8::is_hangul_cp(c)) ++hangul;
        else if (utf8::is_han_cp(c)) { ++cjk; if (kYue.count(c)) ++yue; }
        else if (utf8::is_ascii_alpha(c)) ++latin;
        else if (c > 0x7F && c != 0x00A0 && !(c >= 0x2000 && c <= 0x206F) && !(c >= 0x3000 && c <= 0x303F) &&
                 !(c >= 0x30FB && c <= 0x30FE) && !(c >= 0xFF01 && c <= 0xFF20) &&
                 !(c >= 0xFF3B && c <= 0xFF40) && !(c >= 0xFF5B && c <= 0xFF65)) other = true;
    }
    if (other || (latin > 0 && cjk + kana + hangul > 0) || (hangul > 0 && kana > 0)) return "und";
    if (hangul > 0) return (hangul >= 2 && cjk == 0) ? "ko" : "und";
    if (kana > 0) return (kana >= 2 && kana * 3 >= cjk && !mand && yue == 0) ? "ja" : "und";
    if (cjk > 0) return yue >= 1 ? (mand ? "und" : "yue") : ((mand || cjk >= 2) ? "zh" : "und");
    if (latin > 0) {
        static const std::unordered_set<std::string> kEn = {
            "the","and","is","are","was","were","that","this","with","for","from","have","has","had",
            "not","but","you","your","they","we","our","would","should","could","what","when","where",
            "why","which","about","into","there","here","everyone","hello","please","yes","no","okay",
            "sir","mr","in","of","to","on","it"
        };
        std::string cur;
        for (size_t i = 0; i <= text.size(); ++i) {
            const char ch = i < text.size() ? text[i] : ' ';
            if ((ch >= 'A' && ch <= 'Z') || (ch >= 'a' && ch <= 'z'))
                cur.push_back(ch >= 'A' && ch <= 'Z' ? static_cast<char>(ch - 'A' + 'a') : ch);
            else if (!cur.empty()) { if (kEn.count(cur)) return "en"; cur.clear(); }
        }
    }
    return "und";
}

std::string TextNormalizer::read_integer_zh(const std::string& digits) {
    size_t st = 0;
    while (st + 1 < digits.size() && digits[st] == '0') ++st;
    const std::string s = digits.substr(st);
    if (s.empty() || s == "0") return "零";
    if (s.size() > 16) {
        std::string out;
        for (char c : s) if (c >= '0' && c <= '9') out += kZhDigits[c - '0'];
        return out;
    }
    std::vector<std::string> groups;
    for (size_t end = s.size(); end > 0;) {
        const size_t beg = end > 4 ? (end - 4) : 0;
        groups.insert(groups.begin(), s.substr(beg, end - beg));
        end = beg;
    }
    std::string res;
    bool pending_zero = false;
    for (size_t g = 0; g < groups.size(); ++g) {
        std::string grp = groups[g];
        if (grp.size() < 4) grp = std::string(4 - grp.size(), '0') + grp;
        const size_t gidx = groups.size() - 1 - g;
        if (grp == "0000") { pending_zero = !res.empty(); continue; }
        if (!res.empty() && (pending_zero || grp[0] == '0')) res += "零";
        pending_zero = false;
        res += read_group_zh(grp);
        if (gidx < 4) res += kZhGroups[gidx];
    }
    if (utf8::starts_with(res, "一十")) res = res.substr(std::string("一").size());
    return res;
}

std::string TextNormalizer::read_number_zh(const std::string& num) {
    const size_t dot = num.find('.');
    std::string res = read_integer_zh(dot != std::string::npos ? num.substr(0, dot) : num);
    if (dot != std::string::npos && dot + 1 < num.size()) {
        res += "点";
        for (size_t i = dot + 1; i < num.size(); ++i)
            if (num[i] >= '0' && num[i] <= '9') res += kZhDigits[num[i] - '0'];
    }
    return res;
}

std::string TextNormalizer::normalize(const std::string& text, const std::string& lang_code) {
    std::string out;
    out.reserve(text.size());
    for (size_t i = 0; i < text.size(); ++i) {
        if (text[i] == ',' && i > 0 && std::isdigit(static_cast<unsigned char>(text[i - 1])) &&
            i + 3 < text.size() && std::isdigit(static_cast<unsigned char>(text[i + 1])) &&
            std::isdigit(static_cast<unsigned char>(text[i + 2])) &&
            std::isdigit(static_cast<unsigned char>(text[i + 3])) &&
            (i + 4 >= text.size() || !std::isdigit(static_cast<unsigned char>(text[i + 4])))) continue;
        out.push_back(text[i]);
    }
    if (lang_code != "zh" && lang_code != "yue") return out;

    // Combined percentage + decimal pass
    std::string res;
    res.reserve(out.size() * 2);
    for (size_t i = 0; i < out.size();) {
        if (std::isdigit(static_cast<unsigned char>(out[i]))) {
            size_t j = i;
            while (j < out.size() && std::isdigit(static_cast<unsigned char>(out[j]))) ++j;
            bool has_dot = false;
            if (j + 1 < out.size() && out[j] == '.' && std::isdigit(static_cast<unsigned char>(out[j + 1]))) {
                has_dot = true; ++j;
                while (j < out.size() && std::isdigit(static_cast<unsigned char>(out[j]))) ++j;
            }
            size_t k = j;
            while (k < out.size() && (out[k] == ' ' || out[k] == '\t')) ++k;
            const size_t pct_len = (k < out.size() && out[k] == '%') ? 1
                : (k + 2 < out.size() && static_cast<unsigned char>(out[k]) == 0xEF &&
                   static_cast<unsigned char>(out[k + 1]) == 0xBC && static_cast<unsigned char>(out[k + 2]) == 0x85) ? 3 : 0;
            if (pct_len > 0) { res += "百分之"; res += read_number_zh(out.substr(i, j - i)); i = k + pct_len; continue; }
            if (has_dot) { res += read_number_zh(out.substr(i, j - i)); i = j; continue; }
        }
        res.push_back(out[i++]);
    }
    return res;
}

std::vector<std::string> ClauseSplitter::split_for_streaming(const std::string& text, int min_chars) {
    const std::string trimmed = utf8::trim(text);
    if (trimmed.empty()) return {};
    std::vector<std::string> raw;
    std::string cur;
    for (size_t pos = 0; pos < trimmed.size();) {
        size_t nb = 0;
        const uint32_t cp = utf8::peek_cp(trimmed, pos, &nb);
        cur.append(trimmed, pos, nb);
        if (is_strong_clause_punct(cp) && !is_non_terminal_dot_or_comma(trimmed, pos, cp, nb)) {
            const std::string piece = utf8::trim(cur);
            if (!piece.empty()) for (auto& sub : split_long_sentence_by_comma(piece)) raw.push_back(std::move(sub));
            cur.clear();
        }
        pos += nb;
    }
    if (const std::string rem = utf8::trim(cur); !rem.empty())
        for (auto& sub : split_long_sentence_by_comma(rem)) raw.push_back(std::move(sub));
    if (raw.empty()) return {};

    std::vector<std::string> merged;
    const size_t min_c = static_cast<size_t>(std::max(1, min_chars));
    for (const auto& seg : raw) {
        if (!merged.empty() && utf8::char_count(merged.back()) < min_c) merged.back() += seg;
        else merged.push_back(seg);
    }
    if (merged.size() > 1 && utf8::char_count(merged.back()) < 4) {
        std::string tail = std::move(merged.back()); merged.pop_back(); merged.back() += tail;
    }
    return merged;
}

std::string HyMtPromptBuilder::build_direct_prompt(const std::string& source_text, const std::string& target_lang_code) {
    return "将以下文本翻译为" + language_display_name(target_lang_code) +
           "，注意只需要输出翻译后的结果，不要额外解释：\n\n" + utf8::trim(source_text);
}

bool HyMtPromptBuilder::has_echoed_prompt(const std::string& raw_output) {
    static const char* kMarkers[] = {
        "前文参考", "待翻译文本", "仅作语境", "仅做语境", "参考上面的信息", "不需要翻译上文",
        "勿译", "将以下文本翻译为", "注意只需要输出翻译后的结果", "不要额外解释", "Translate the following segment"
    };
    for (const char* m : kMarkers) if (raw_output.find(m) != std::string::npos) return true;
    return false;
}

std::string HyMtPromptBuilder::sanitize_output(const std::string& raw_output) {
    std::string cleaned = utf8::trim(strip_think_block(raw_output));
    const size_t idx = cleaned.rfind("待翻译文本");
    if (idx != std::string::npos) cleaned = cleaned.substr(idx);
    for (int i = 0; i < 3; ++i) {
        std::string next = utf8::trim(strip_one_generic_prefix(cleaned));
        if (next == cleaned) break;
        cleaned = std::move(next);
    }
    return cleaned;
}

SensitivityConfig SensitivityConfig::from_id(const std::string& id) {
    const std::string u = utf8::ascii_tolower(utf8::trim(id));
    if (u == "loose") return {"LOOSE", 0.62f, 0.45f};
    if (u == "strict") return {"STRICT", 0.48f, 0.35f};
    return {"STANDARD", 0.55f, 0.40f};
}

RoutingDecision RoutingPolicy::decide(
    const std::string& detected_lang, LanguageBasis lang_basis, float clean_duration_sec,
    std::optional<float> self_similarity, const std::string& target_lang_code,
    bool voiceprint_active, const SensitivityConfig& sensitivity) {
    const bool trusted = lang_basis == LanguageBasis::Manual || lang_basis == LanguageBasis::Model ||
                         lang_basis == LanguageBasis::Script;
    return decide_from_fields(detected_lang, target_lang_code, clean_duration_sec, self_similarity,
                              voiceprint_active, sensitivity, trusted);
}

RoutingDecision RoutingPolicy::decide_from_fields(
    const std::string& detected_lang, const std::string& target_lang_code, float clean_duration_sec,
    std::optional<float> similarity, bool voiceprint_enabled,
    const SensitivityConfig& sensitivity, bool language_trusted) {
    const std::string det = utf8::ascii_tolower(utf8::trim(detected_lang));
    const std::string tgt = utf8::ascii_tolower(utf8::trim(target_lang_code));
    const bool same = language_trusted && det != "und" && !det.empty() && det == tgt;
    if (!voiceprint_enabled || !similarity.has_value()) {
        return same ? RoutingDecision{SpeakerRole::Self, similarity, "LID降级: 目标语一致", false}
                    : RoutingDecision{SpeakerRole::Other, similarity, "LID降级: 外语(" + detected_lang + ")", true};
    }
    const float sim = *similarity;
    if (clean_duration_sec < 0.80f && same) return {SpeakerRole::Self, similarity, "短句+目标语一致防误播", false};
    char buf[64];
    if (sim >= sensitivity.high_threshold) {
        std::snprintf(buf, sizeof(buf), "CAM++高置信本人(%.2f)", sim);
        return {SpeakerRole::Self, similarity, buf, false};
    }
    if (sim >= sensitivity.low_threshold) {
        return same ? RoutingDecision{SpeakerRole::Self, similarity, "灰区+LID一致判本人", false}
                    : RoutingDecision{SpeakerRole::Other, similarity, "灰区+外语(" + detected_lang + ")判对方", true};
    }
    if (same) return {SpeakerRole::Other, similarity, "对方已为目标语，仅记字幕", false};
    std::snprintf(buf, sizeof(buf), "CAM++判定对方(%.2f)", sim);
    return {SpeakerRole::Other, similarity, buf, true};
}

}  // namespace offline_ai
