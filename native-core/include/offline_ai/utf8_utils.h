#pragma once

#include <cctype>
#include <cstdint>
#include <string>

namespace offline_ai {
namespace utf8 {

// Decode one UTF-8 codepoint starting at s[pos], advancing pos.
// Invalid bytes advance by 1 and return the raw byte value.
inline uint32_t next_cp(const std::string& s, size_t& pos) {
    if (pos >= s.size()) return 0;
    const unsigned char c0 = static_cast<unsigned char>(s[pos]);
    if (c0 < 0x80) {
        pos += 1;
        return c0;
    }
    if ((c0 & 0xE0) == 0xC0 && pos + 1 < s.size()) {
        const unsigned char c1 = static_cast<unsigned char>(s[pos + 1]);
        if ((c1 & 0xC0) == 0x80) {
            pos += 2;
            return ((static_cast<uint32_t>(c0 & 0x1F) << 6) | static_cast<uint32_t>(c1 & 0x3F));
        }
    }
    if ((c0 & 0xF0) == 0xE0 && pos + 2 < s.size()) {
        const unsigned char c1 = static_cast<unsigned char>(s[pos + 1]);
        const unsigned char c2 = static_cast<unsigned char>(s[pos + 2]);
        if ((c1 & 0xC0) == 0x80 && (c2 & 0xC0) == 0x80) {
            pos += 3;
            return ((static_cast<uint32_t>(c0 & 0x0F) << 12) |
                    (static_cast<uint32_t>(c1 & 0x3F) << 6) |
                    static_cast<uint32_t>(c2 & 0x3F));
        }
    }
    if ((c0 & 0xF8) == 0xF0 && pos + 3 < s.size()) {
        const unsigned char c1 = static_cast<unsigned char>(s[pos + 1]);
        const unsigned char c2 = static_cast<unsigned char>(s[pos + 2]);
        const unsigned char c3 = static_cast<unsigned char>(s[pos + 3]);
        if ((c1 & 0xC0) == 0x80 && (c2 & 0xC0) == 0x80 && (c3 & 0xC0) == 0x80) {
            pos += 4;
            return ((static_cast<uint32_t>(c0 & 0x07) << 18) |
                    (static_cast<uint32_t>(c1 & 0x3F) << 12) |
                    (static_cast<uint32_t>(c2 & 0x3F) << 6) |
                    static_cast<uint32_t>(c3 & 0x3F));
        }
    }
    pos += 1;
    return c0;
}

// Peek one UTF-8 codepoint at s[pos] without modifying pos.
inline uint32_t peek_cp(const std::string& s, size_t pos, size_t* char_bytes = nullptr) {
    size_t next = pos;
    const uint32_t cp = next_cp(s, next);
    if (char_bytes) *char_bytes = next - pos;
    return cp;
}

// Decode the UTF-8 codepoint immediately before byte offset pos (pos > 0).
inline uint32_t prev_cp(const std::string& s, size_t pos, size_t* prev_start = nullptr) {
    if (pos == 0 || pos > s.size()) {
        if (prev_start) *prev_start = 0;
        return 0;
    }
    size_t p = pos - 1;
    while (p > 0 && (static_cast<unsigned char>(s[p]) & 0xC0) == 0x80) {
        --p;
    }
    if (prev_start) *prev_start = p;
    size_t tmp = p;
    return next_cp(s, tmp);
}

inline size_t char_count(const std::string& s) {
    size_t pos = 0;
    size_t count = 0;
    while (pos < s.size()) {
        next_cp(s, pos);
        ++count;
    }
    return count;
}

inline bool is_ws_cp(uint32_t cp) {
    return cp == ' ' || cp == '\t' || cp == '\n' || cp == '\r' || cp == 0x00A0 || cp == 0x3000;
}

inline bool is_ascii_ws(char c) {
    return c == ' ' || c == '\t' || c == '\n' || c == '\r';
}

inline bool is_ascii_digit(uint32_t cp) {
    return cp >= '0' && cp <= '9';
}

inline bool is_ascii_alpha(uint32_t cp) {
    return (cp >= 'A' && cp <= 'Z') || (cp >= 'a' && cp <= 'z');
}

inline bool is_latin_word_cp(uint32_t cp) {
    return is_ascii_alpha(cp) || is_ascii_digit(cp) || cp == '\'' || cp == '-';
}

inline bool is_han_cp(uint32_t cp) {
    return (cp >= 0x4E00 && cp <= 0x9FFF) || (cp >= 0x3400 && cp <= 0x4DBF);
}

inline bool is_kana_cp(uint32_t cp) {
    return (cp >= 0x3041 && cp <= 0x3096) || (cp >= 0x30A1 && cp <= 0x30FA);
}

inline bool is_hangul_cp(uint32_t cp) {
    return (cp >= 0xAC00 && cp <= 0xD7AF) || (cp >= 0x1100 && cp <= 0x11FF);
}

inline bool is_cjk_cp(uint32_t cp) {
    return (cp >= 0x4E00 && cp <= 0x9FFF) ||
           (cp >= 0x3400 && cp <= 0x4DBF) ||
           (cp >= 0x3040 && cp <= 0x30FF) ||
           (cp >= 0xAC00 && cp <= 0xD7AF);
}

inline bool is_terminal_punct_cp(uint32_t cp) {
    return cp == '.' || cp == '?' || cp == '!' || cp == 0x3002 /* 。 */ ||
           cp == 0xFF1F /* ？ */ || cp == 0xFF01 /* ！ */;
}

inline bool is_closing_wrapper_cp(uint32_t cp) {
    return cp == '"' || cp == '\'' || cp == ')' || cp == ']' ||
           cp == 0x201D /* ” */ || cp == 0x2019 /* ’ */ || cp == 0xFF09 /* ） */ ||
           cp == 0x300D /* 」 */ || cp == 0x300F /* 』 */ || cp == 0x300B /* 》 */;
}

inline std::string trim_start(const std::string& s) {
    size_t pos = 0;
    while (pos < s.size()) {
        size_t next = pos;
        const uint32_t cp = next_cp(s, next);
        if (!is_ws_cp(cp)) break;
        pos = next;
    }
    return s.substr(pos);
}

inline std::string trim_end(const std::string& s) {
    size_t end = s.size();
    while (end > 0) {
        size_t start = 0;
        const uint32_t cp = prev_cp(s, end, &start);
        if (!is_ws_cp(cp)) break;
        end = start;
    }
    return s.substr(0, end);
}

inline std::string trim(const std::string& s) {
    return trim_end(trim_start(s));
}

inline std::string ascii_tolower(const std::string& s) {
    std::string out = s;
    for (char& ch : out) {
        if (ch >= 'A' && ch <= 'Z') {
            ch = static_cast<char>(ch - 'A' + 'a');
        }
    }
    return out;
}

inline bool starts_with(const std::string& s, const std::string& prefix) {
    return s.size() >= prefix.size() && s.compare(0, prefix.size(), prefix) == 0;
}

}  // namespace utf8
}  // namespace offline_ai
