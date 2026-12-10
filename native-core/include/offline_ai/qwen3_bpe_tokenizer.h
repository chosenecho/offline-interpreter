#pragma once

#include <algorithm>
#include <cstdint>
#include <fstream>
#include <limits>
#include <sstream>
#include <string>
#include <unordered_map>
#include <utility>
#include <vector>

namespace offline_ai {

// Pure C++17 standalone Qwen2/Qwen3 Byte-Level BPE tokenizer (loading HuggingFace vocab.json + merges.txt).
// Supports UTF-8 multilingual text (Chinese, English, Japanese, Korean, European languages, digits, punctuation)
// and Qwen special markers (<|im_start|>, <|im_end|>, <|endoftext|>).
class Qwen3BpeTokenizer {
public:
    Qwen3BpeTokenizer() { init_byte_encoder(); }

    bool load(const std::string& vocab_json_path, const std::string& merges_txt_path, std::string& err) {
        vocab_.clear();
        merges_.clear();
        loaded_ = false;

        if (!parse_vocab_json(vocab_json_path, err)) return false;
        if (!parse_merges_txt(merges_txt_path, err)) return false;

        // Register Qwen3 special tokens (exact IDs from config.json)
        special_tokens_ = {
            {"<|endoftext|>", 151643},
            {"<|im_start|>",  151644},
            {"<|im_end|>",    151645},
        };
        loaded_ = !vocab_.empty();
        return loaded_;
    }

    bool is_loaded() const { return loaded_; }

    // Encode UTF-8 text into Qwen3 token IDs (splitting on special tokens first, then pre-tokenizing + BPE).
    std::vector<int32_t> encode(const std::string& text) const {
        std::vector<int32_t> out;
        if (!loaded_ || text.empty()) return out;

        size_t pos = 0;
        while (pos < text.size()) {
            // Find earliest special token match
            size_t next_spec = std::string::npos;
            size_t spec_len = 0;
            int32_t spec_id = -1;
            for (const auto& sp : special_tokens_) {
                size_t found = text.find(sp.first, pos);
                if (found != std::string::npos && found < next_spec) {
                    next_spec = found;
                    spec_len = sp.first.size();
                    spec_id = sp.second;
                }
            }
            const size_t chunk_end = (next_spec == std::string::npos) ? text.size() : next_spec;
            if (chunk_end > pos) {
                encode_ordinary(text.substr(pos, chunk_end - pos), out);
            }
            if (next_spec != std::string::npos) {
                out.push_back(spec_id);
                pos = next_spec + spec_len;
            } else {
                break;
            }
        }
        return out;
    }

private:
    static void append_utf8(uint32_t cp, std::string& s) {
        if (cp < 0x80) {
            s.push_back(static_cast<char>(cp));
        } else if (cp < 0x800) {
            s.push_back(static_cast<char>(0xC0 | (cp >> 6)));
            s.push_back(static_cast<char>(0x80 | (cp & 0x3F)));
        } else if (cp < 0x10000) {
            s.push_back(static_cast<char>(0xE0 | (cp >> 12)));
            s.push_back(static_cast<char>(0x80 | ((cp >> 6) & 0x3F)));
            s.push_back(static_cast<char>(0x80 | (cp & 0x3F)));
        } else {
            s.push_back(static_cast<char>(0xF0 | (cp >> 18)));
            s.push_back(static_cast<char>(0x80 | ((cp >> 12) & 0x3F)));
            s.push_back(static_cast<char>(0x80 | ((cp >> 6) & 0x3F)));
            s.push_back(static_cast<char>(0x80 | (cp & 0x3F)));
        }
    }

    static bool decode_utf8(const std::string& s, size_t& i, uint32_t& cp) {
        if (i >= s.size()) return false;
        const uint8_t b0 = static_cast<uint8_t>(s[i]);
        if (b0 < 0x80) {
            cp = b0;
            i += 1;
            return true;
        }
        if ((b0 & 0xE0) == 0xC0 && i + 1 < s.size()) {
            cp = ((b0 & 0x1Fu) << 6) | (static_cast<uint8_t>(s[i + 1]) & 0x3Fu);
            i += 2;
            return true;
        }
        if ((b0 & 0xF0) == 0xE0 && i + 2 < s.size()) {
            cp = ((b0 & 0x0Fu) << 12) |
                 ((static_cast<uint8_t>(s[i + 1]) & 0x3Fu) << 6) |
                 (static_cast<uint8_t>(s[i + 2]) & 0x3Fu);
            i += 3;
            return true;
        }
        if ((b0 & 0xF8) == 0xF0 && i + 3 < s.size()) {
            cp = ((b0 & 0x07u) << 18) |
                 ((static_cast<uint8_t>(s[i + 1]) & 0x3Fu) << 12) |
                 ((static_cast<uint8_t>(s[i + 2]) & 0x3Fu) << 6) |
                 (static_cast<uint8_t>(s[i + 3]) & 0x3Fu);
            i += 4;
            return true;
        }
        cp = b0;
        i += 1;
        return true;
    }

    // Standard GPT-2 / Qwen2 bytes_to_unicode mapping
    void init_byte_encoder() {
        bool direct[256] = {};
        for (int b = 33; b <= 126; ++b) direct[b] = true;
        for (int b = 161; b <= 172; ++b) direct[b] = true;
        for (int b = 174; b <= 255; ++b) direct[b] = true;
        uint32_t next_cp = 256;
        for (int b = 0; b < 256; ++b) {
            uint32_t cp = direct[b] ? static_cast<uint32_t>(b) : next_cp++;
            byte_to_utf8_[b].clear();
            append_utf8(cp, byte_to_utf8_[b]);
        }
    }

    static bool is_ascii_letter(uint32_t cp) {
        return (cp >= 'A' && cp <= 'Z') || (cp >= 'a' && cp <= 'z');
    }
    static bool is_digit(uint32_t cp) {
        return (cp >= '0' && cp <= '9');
    }
    static bool is_ws(uint32_t cp) {
        return cp == ' ' || cp == '\t' || cp == '\n' || cp == '\r' || cp == '\f' || cp == '\v';
    }
    static bool is_unicode_letter(uint32_t cp) {
        if (is_ascii_letter(cp)) return true;
        if (cp >= 0x00C0 && cp <= 0x024F) return true; // Latin extended
        if (cp >= 0x0400 && cp <= 0x04FF) return true; // Cyrillic
        if (cp >= 0x3040 && cp <= 0x30FF) return true; // Hiragana / Katakana
        if (cp >= 0xAC00 && cp <= 0xD7AF) return true; // Hangul
        if (cp >= 0x4E00 && cp <= 0x9FFF) return true; // CJK Unified Ideographs
        if (cp >= 0x3400 && cp <= 0x4DBF) return true; // CJK Ext A
        return false;
    }

    // Qwen2 regex pre-tokenizer approximation:
    //   (?i:'s|'t|'re|'ve|'m|'ll|'d)|[^\r\n\p{L}\p{N}]?\p{L}+|\p{N}| ?[^\s\p{L}\p{N}]+[\r\n]*|\s*[\r\n]+|\s+(?!\S)|\s+
    // Matches Qwen2/Qwen3 tokenization on digits (single digit per piece!), contractions, letters+optional leading
    // non-letter/non-digit char, CJK runs, punctuation, and whitespace/newlines.
    static std::vector<std::string> pretokenize_qwen2(const std::string& text) {
        std::vector<std::string> pieces;
        std::vector<std::pair<size_t, uint32_t>> cps; // (byte_offset, codepoint)
        cps.reserve(text.size());
        size_t p = 0;
        while (p < text.size()) {
            const size_t start = p;
            uint32_t cp = 0;
            decode_utf8(text, p, cp);
            cps.emplace_back(start, cp);
        }
        const size_t N = cps.size();
        auto byte_slice = [&](size_t a, size_t b) -> std::string {
            const size_t ba = cps[a].first;
            const size_t bb = (b < N) ? cps[b].first : text.size();
            return text.substr(ba, bb - ba);
        };
        auto tolower_ascii = [](uint32_t c) -> uint32_t {
            return (c >= 'A' && c <= 'Z') ? (c + 32) : c;
        };

        size_t i = 0;
        while (i < N) {
            const uint32_t c = cps[i].second;

            // 1. English contractions: 's 't 're 've 'm 'll 'd
            if (c == '\'' && i + 1 < N) {
                const uint32_t c1 = tolower_ascii(cps[i + 1].second);
                if (c1 == 's' || c1 == 't' || c1 == 'm' || c1 == 'd') {
                    pieces.push_back(byte_slice(i, i + 2));
                    i += 2;
                    continue;
                }
                if (i + 2 < N) {
                    const uint32_t c2 = tolower_ascii(cps[i + 2].second);
                    if ((c1 == 'r' && c2 == 'e') || (c1 == 'v' && c2 == 'e') || (c1 == 'l' && c2 == 'l')) {
                        pieces.push_back(byte_slice(i, i + 3));
                        i += 3;
                        continue;
                    }
                }
            }

            // 2. Single digit \p{N} (Qwen2/Qwen3 splits EVERY digit individually!)
            if (is_digit(c)) {
                pieces.push_back(byte_slice(i, i + 1));
                i += 1;
                continue;
            }

            // 3. [^\r\n\p{L}\p{N}]?\p{L}+
            if (is_unicode_letter(c)) {
                size_t j = i + 1;
                while (j < N && is_unicode_letter(cps[j].second)) ++j;
                pieces.push_back(byte_slice(i, j));
                i = j;
                continue;
            }
            if (c != '\r' && c != '\n' && !is_digit(c) && i + 1 < N && is_unicode_letter(cps[i + 1].second)) {
                size_t j = i + 2;
                while (j < N && is_unicode_letter(cps[j].second)) ++j;
                pieces.push_back(byte_slice(i, j));
                i = j;
                continue;
            }

            // 4.  ?[^\s\p{L}\p{N}]+[\r\n]*
            if (!is_ws(c) && !is_unicode_letter(c) && !is_digit(c)) {
                size_t j = i + 1;
                while (j < N && !is_ws(cps[j].second) && !is_unicode_letter(cps[j].second) && !is_digit(cps[j].second)) {
                    ++j;
                }
                while (j < N && (cps[j].second == '\r' || cps[j].second == '\n')) ++j;
                pieces.push_back(byte_slice(i, j));
                i = j;
                continue;
            }
            if (c == ' ' && i + 1 < N && !is_ws(cps[i + 1].second) &&
                !is_unicode_letter(cps[i + 1].second) && !is_digit(cps[i + 1].second)) {
                size_t j = i + 2;
                while (j < N && !is_ws(cps[j].second) && !is_unicode_letter(cps[j].second) && !is_digit(cps[j].second)) {
                    ++j;
                }
                while (j < N && (cps[j].second == '\r' || cps[j].second == '\n')) ++j;
                pieces.push_back(byte_slice(i, j));
                i = j;
                continue;
            }

            // 5. Whitespace / newlines
            size_t j = i;
            bool saw_nl = false;
            while (j < N && is_ws(cps[j].second)) {
                if (cps[j].second == '\r' || cps[j].second == '\n') saw_nl = true;
                ++j;
                if (saw_nl && j < N && cps[j].second != '\r' && cps[j].second != '\n') break;
            }
            if (!saw_nl && j > i + 1 && j < N) {
                // \s+(?!\S) leaves the last space for the following token
                j -= 1;
            }
            pieces.push_back(byte_slice(i, j));
            i = j;
        }
        return pieces;
    }

    void encode_ordinary(const std::string& text, std::vector<int32_t>& out) const {
        const auto pieces = pretokenize_qwen2(text);
        for (const auto& piece : pieces) {
            if (piece.empty()) continue;
            // Convert raw bytes to GPT-2 byte-level unicode symbols
            std::vector<std::string> word;
            word.reserve(piece.size());
            for (unsigned char b : piece) {
                word.push_back(byte_to_utf8_[b]);
            }
            // Fast path: whole piece already in vocab
            if (word.size() > 1) {
                std::string joined;
                joined.reserve(piece.size() * 2);
                for (const auto& sym : word) joined += sym;
                auto it = vocab_.find(joined);
                if (it != vocab_.end()) {
                    out.push_back(it->second);
                    continue;
                }
            }
            // Standard greedy lowest-rank BPE merge loop
            while (word.size() > 1) {
                int best_rank = std::numeric_limits<int>::max();
                size_t best_idx = 0;
                for (size_t i = 0; i + 1 < word.size(); ++i) {
                    std::string key;
                    key.reserve(word[i].size() + 1 + word[i + 1].size());
                    key += word[i];
                    key.push_back(' ');
                    key += word[i + 1];
                    auto it = merges_.find(key);
                    if (it != merges_.end() && it->second < best_rank) {
                        best_rank = it->second;
                        best_idx = i;
                    }
                }
                if (best_rank == std::numeric_limits<int>::max()) break;
                const std::string first = word[best_idx];
                const std::string second = word[best_idx + 1];
                std::vector<std::string> next_word;
                next_word.reserve(word.size());
                for (size_t i = 0; i < word.size(); ) {
                    if (i + 1 < word.size() && word[i] == first && word[i + 1] == second) {
                        next_word.push_back(first + second);
                        i += 2;
                    } else {
                        next_word.push_back(word[i]);
                        i += 1;
                    }
                }
                word.swap(next_word);
            }
            for (const auto& sym : word) {
                auto it = vocab_.find(sym);
                if (it != vocab_.end()) {
                    out.push_back(it->second);
                }
            }
        }
    }

    // Minimal fast JSON string-to-int flat object parser for vocab.json
    bool parse_vocab_json(const std::string& path, std::string& err) {
        std::ifstream f(path, std::ios::binary);
        if (!f) {
            err = "Cannot open vocab.json: " + path;
            return false;
        }
        std::string data((std::istreambuf_iterator<char>(f)), std::istreambuf_iterator<char>());
        vocab_.reserve(160000);

        size_t i = 0;
        const size_t n = data.size();
        auto skip_ws = [&]() {
            while (i < n && (data[i] == ' ' || data[i] == '\t' || data[i] == '\r' || data[i] == '\n')) ++i;
        };
        auto hex_val = [](char c) -> int {
            if (c >= '0' && c <= '9') return c - '0';
            if (c >= 'a' && c <= 'f') return 10 + (c - 'a');
            if (c >= 'A' && c <= 'F') return 10 + (c - 'A');
            return -1;
        };
        auto parse_string = [&](std::string& out_str) -> bool {
            if (i >= n || data[i] != '"') return false;
            ++i;
            out_str.clear();
            while (i < n) {
                char c = data[i++];
                if (c == '"') return true;
                if (c != '\\') {
                    out_str.push_back(c);
                    continue;
                }
                if (i >= n) return false;
                char esc = data[i++];
                switch (esc) {
                    case '"':  out_str.push_back('"'); break;
                    case '\\': out_str.push_back('\\'); break;
                    case '/':  out_str.push_back('/'); break;
                    case 'b':  out_str.push_back('\b'); break;
                    case 'f':  out_str.push_back('\f'); break;
                    case 'n':  out_str.push_back('\n'); break;
                    case 'r':  out_str.push_back('\r'); break;
                    case 't':  out_str.push_back('\t'); break;
                    case 'u': {
                        if (i + 4 > n) return false;
                        uint32_t cp = 0;
                        for (int k = 0; k < 4; ++k) {
                            int hv = hex_val(data[i++]);
                            if (hv < 0) return false;
                            cp = (cp << 4) | static_cast<uint32_t>(hv);
                        }
                        // Handle UTF-16 surrogate pair
                        if (cp >= 0xD800 && cp <= 0xDBFF && i + 6 <= n && data[i] == '\\' && data[i + 1] == 'u') {
                            uint32_t lo = 0;
                            bool ok = true;
                            for (int k = 0; k < 4; ++k) {
                                int hv = hex_val(data[i + 2 + k]);
                                if (hv < 0) { ok = false; break; }
                                lo = (lo << 4) | static_cast<uint32_t>(hv);
                            }
                            if (ok && lo >= 0xDC00 && lo <= 0xDFFF) {
                                i += 6;
                                cp = 0x10000u + (((cp - 0xD800u) << 10) | (lo - 0xDC00u));
                            }
                        }
                        append_utf8(cp, out_str);
                        break;
                    }
                    default:
                        out_str.push_back(esc);
                        break;
                }
            }
            return false;
        };

        skip_ws();
        if (i >= n || data[i] != '{') {
            err = "Invalid vocab.json format";
            return false;
        }
        ++i;
        std::string key;
        while (i < n) {
            skip_ws();
            if (i < n && data[i] == '}') break;
            if (!parse_string(key)) {
                err = "Failed parsing key in vocab.json";
                return false;
            }
            skip_ws();
            if (i >= n || data[i] != ':') {
                err = "Expected ':' in vocab.json";
                return false;
            }
            ++i;
            skip_ws();
            int32_t val = 0;
            bool neg = false;
            if (i < n && data[i] == '-') { neg = true; ++i; }
            while (i < n && data[i] >= '0' && data[i] <= '9') {
                val = val * 10 + (data[i] - '0');
                ++i;
            }
            if (neg) val = -val;
            vocab_.emplace(std::move(key), val);
            skip_ws();
            if (i < n && data[i] == ',') ++i;
        }
        return !vocab_.empty();
    }

    bool parse_merges_txt(const std::string& path, std::string& err) {
        std::ifstream f(path);
        if (!f) {
            err = "Cannot open merges.txt: " + path;
            return false;
        }
        merges_.reserve(160000);
        std::string line;
        int rank = 0;
        while (std::getline(f, line)) {
            if (!line.empty() && line.back() == '\r') line.pop_back();
            if (line.empty() || line[0] == '#') continue;
            merges_.emplace(std::move(line), rank++);
        }
        return true;
    }

    bool loaded_ = false;
    std::string byte_to_utf8_[256];
    std::unordered_map<std::string, int32_t> vocab_;
    std::unordered_map<std::string, int> merges_;
    std::vector<std::pair<std::string, int32_t>> special_tokens_;
};

} // namespace offline_ai
