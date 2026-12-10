#include "offline_ai/qwen3tts_engine.h"
#include "offline_ai/llama_shared.h"
#include "offline_ai/platform_hooks.h"

#include <algorithm>
#include <chrono>
#include <cmath>
#include <condition_variable>
#include <cstdint>
#include <cstdio>
#include <cstring>
#include <deque>
#include <fstream>
#include <limits>
#include <numeric>
#include <random>
#include <thread>
#include <unordered_set>

#if defined(__ARM_NEON) || defined(__aarch64__)
#include <arm_neon.h>
#endif

#if !defined(_WIN32)
#include <fcntl.h>
#include <unistd.h>
#endif

#ifdef ENABLE_LLAMA_CPP
#include "llama.h"
#endif

namespace offline_ai {

namespace {

constexpr int kHiddenSize = 1024;
constexpr int kRvqDim = 512;
constexpr int kNumCodeGroups = 16;
constexpr int kCpGroups = 15;
constexpr int kCpVocab = 2048;
constexpr int kCodecVocab = 3072;
constexpr int kHopSize = 1920; // 24000 Hz / 12.5 Hz
constexpr int kCrossfadeSamples = 32; // 1.33 ms smooth join

// Fast IEEE-754 float16 -> float32 LUT (256 KB, initialized once)
const float* get_f16_lut() {
    static float lut[65536];
    static bool inited = []() {
        for (uint32_t h = 0; h < 65536; ++h) {
            const uint32_t sign = (h & 0x8000u) << 16;
            const uint32_t exp = (h >> 10) & 0x1Fu;
            const uint32_t mant = h & 0x03FFu;
            uint32_t bits = 0;
            if (exp == 0) {
                if (mant == 0) {
                    bits = sign;
                } else {
                    // Subnormal
                    uint32_t m = mant;
                    int32_t e = -14;
                    while ((m & 0x0400u) == 0) {
                        m <<= 1;
                        --e;
                    }
                    m &= 0x03FFu;
                    bits = sign | (static_cast<uint32_t>(e + 127) << 23) | (m << 13);
                }
            } else if (exp == 31) {
                bits = sign | 0x7F800000u | (mant << 13);
            } else {
                bits = sign | ((exp + 112u) << 23) | (mant << 13);
            }
            float f = 0.0f;
            std::memcpy(&f, &bits, sizeof(float));
            lut[h] = f;
        }
        return true;
    }();
    (void)inited;
    return lut;
}

inline int32_t dot32_i8(const int8_t* a, const int8_t* b) {
#if defined(__ARM_FEATURE_DOTPROD)
    int32x4_t acc = vdupq_n_s32(0);
    acc = vdotq_s32(acc, vld1q_s8(a),      vld1q_s8(b));
    acc = vdotq_s32(acc, vld1q_s8(a + 16), vld1q_s8(b + 16));
    return vaddvq_s32(acc);
#elif defined(__ARM_NEON)
    int16x8_t p0 = vmull_s8(vld1_s8(a),      vld1_s8(b));
    int16x8_t p1 = vmull_s8(vld1_s8(a + 8),  vld1_s8(b + 8));
    int16x8_t p2 = vmull_s8(vld1_s8(a + 16), vld1_s8(b + 16));
    int16x8_t p3 = vmull_s8(vld1_s8(a + 24), vld1_s8(b + 24));
    int32x4_t s = vaddq_s32(vpaddlq_s16(p0), vpaddlq_s16(p1));
    s = vaddq_s32(s, vaddq_s32(vpaddlq_s16(p2), vpaddlq_s16(p3)));
    int32_t tmp[4];
    vst1q_s32(tmp, s);
    return tmp[0] + tmp[1] + tmp[2] + tmp[3];
#else
    int32_t sum = 0;
    for (int i = 0; i < 32; ++i) {
        sum += static_cast<int32_t>(a[i]) * static_cast<int32_t>(b[i]);
    }
    return sum;
#endif
}

std::string to_lower_ascii(std::string s) {
    for (char& c : s) {
        if (c >= 'A' && c <= 'Z') c = static_cast<char>(c + ('a' - 'A'));
    }
    return s;
}

bool file_exists(const std::string& p) {
    if (p.empty()) return false;
    std::ifstream f(p, std::ios::binary);
    return f.good();
}

std::string resolve_sibling_omc(const std::string& onnx_path, const std::string& explicit_omc) {
    if (!explicit_omc.empty()) {
        return file_exists(explicit_omc) ? explicit_omc : "";
    }
    const size_t slash = onnx_path.find_last_of("/\\");
    const std::string dir = (slash == std::string::npos) ? "." : onnx_path.substr(0, slash);
    const std::string candidate = dir + "/qwen3_tts_decoder_24f.omc";
    if (file_exists(candidate)) return candidate;
    return "";
}

// Tiny JSON extractor for flat keys & simple nested objects in qwen3_tts_tables.bin header
bool json_find_int(const std::string& json, const std::string& key, int64_t& out) {
    const std::string needle = "\"" + key + "\":";
    size_t pos = json.find(needle);
    if (pos == std::string::npos) return false;
    pos += needle.size();
    while (pos < json.size() && (json[pos] == ' ' || json[pos] == '\t')) ++pos;
    bool neg = false;
    if (pos < json.size() && json[pos] == '-') { neg = true; ++pos; }
    if (pos >= json.size() || json[pos] < '0' || json[pos] > '9') return false;
    int64_t val = 0;
    while (pos < json.size() && json[pos] >= '0' && json[pos] <= '9') {
        val = val * 10 + (json[pos] - '0');
        ++pos;
    }
    out = neg ? -val : val;
    return true;
}

bool json_extract_object(const std::string& json, const std::string& key, std::string& out_obj) {
    const std::string needle = "\"" + key + "\":";
    size_t pos = json.find(needle);
    if (pos == std::string::npos) return false;
    pos += needle.size();
    while (pos < json.size() && json[pos] != '{') ++pos;
    if (pos >= json.size()) return false;
    const size_t start = pos;
    int depth = 0;
    bool in_str = false;
    for (size_t i = start; i < json.size(); ++i) {
        const char c = json[i];
        if (c == '"' && (i == 0 || json[i - 1] != '\\')) in_str = !in_str;
        if (in_str) continue;
        if (c == '{') ++depth;
        else if (c == '}') {
            --depth;
            if (depth == 0) {
                out_obj = json.substr(start, i - start + 1);
                return true;
            }
        }
    }
    return false;
}

void json_parse_string_int_map(const std::string& obj, std::unordered_map<std::string, int32_t>& out) {
    size_t i = 0;
    const size_t n = obj.size();
    while (i < n) {
        while (i < n && obj[i] != '"') ++i;
        if (i >= n) break;
        ++i;
        const size_t kstart = i;
        while (i < n && obj[i] != '"') ++i;
        if (i >= n) break;
        const std::string key = obj.substr(kstart, i - kstart);
        ++i;
        while (i < n && obj[i] != ':') ++i;
        if (i >= n) break;
        ++i;
        while (i < n && (obj[i] == ' ' || obj[i] == '\t')) ++i;
        bool neg = false;
        if (i < n && obj[i] == '-') { neg = true; ++i; }
        int32_t val = 0;
        bool has_dig = false;
        while (i < n && obj[i] >= '0' && obj[i] <= '9') {
            has_dig = true;
            val = val * 10 + (obj[i] - '0');
            ++i;
        }
        if (has_dig) out[to_lower_ascii(key)] = neg ? -val : val;
    }
}

void json_parse_string_str_map(const std::string& obj, std::unordered_map<std::string, std::string>& out) {
    size_t i = 0;
    const size_t n = obj.size();
    while (i < n) {
        while (i < n && obj[i] != '"') ++i;
        if (i >= n) break;
        ++i;
        const size_t kstart = i;
        while (i < n && obj[i] != '"') ++i;
        if (i >= n) break;
        const std::string key = obj.substr(kstart, i - kstart);
        ++i;
        while (i < n && obj[i] != ':') ++i;
        if (i >= n) break;
        ++i;
        while (i < n && (obj[i] == ' ' || obj[i] == '\t')) ++i;
        if (i < n && obj[i] == '"') {
            ++i;
            const size_t vstart = i;
            while (i < n && obj[i] != '"') ++i;
            if (i < n) {
                out[to_lower_ascii(key)] = to_lower_ascii(obj.substr(vstart, i - vstart));
                ++i;
            }
        } else {
            // Skip boolean false/null
            while (i < n && obj[i] != ',' && obj[i] != '}') ++i;
        }
    }
}

int32_t sample_logits(
    const float* logits,
    int vocab_size,
    bool do_sample,
    float temperature,
    int top_k,
    float top_p,
    std::mt19937& rng
) {
    if (!do_sample || temperature <= 1e-5f) {
        int32_t best = 0;
        float best_v = logits[0];
        for (int i = 1; i < vocab_size; ++i) {
            if (logits[i] > best_v) {
                best_v = logits[i];
                best = i;
            }
        }
        return best;
    }

    const int k = (top_k > 0 && top_k < vocab_size) ? top_k : vocab_size;
    std::vector<std::pair<float, int32_t>> cand;
    cand.reserve(static_cast<size_t>(vocab_size));
    const float inv_t = 1.0f / temperature;
    for (int i = 0; i < vocab_size; ++i) {
        if (logits[i] > -1e8f) {
            cand.emplace_back(logits[i] * inv_t, i);
        }
    }
    if (cand.empty()) return 0;

    if (static_cast<int>(cand.size()) > k) {
        std::nth_element(
            cand.begin(), cand.begin() + k, cand.end(),
            [](const auto& a, const auto& b) { return a.first > b.first; }
        );
        cand.resize(static_cast<size_t>(k));
    }
    std::sort(cand.begin(), cand.end(), [](const auto& a, const auto& b) { return a.first > b.first; });

    const float max_l = cand[0].first;
    std::vector<float> probs(cand.size());
    float sum = 0.0f;
    for (size_t i = 0; i < cand.size(); ++i) {
        probs[i] = std::exp(cand[i].first - max_l);
        sum += probs[i];
    }
    if (sum <= 0.0f) return cand[0].second;
    const float inv_sum = 1.0f / sum;
    for (float& p : probs) p *= inv_sum;

    size_t keep = probs.size();
    if (top_p > 0.0f && top_p < 1.0f) {
        float cum = 0.0f;
        for (size_t i = 0; i < probs.size(); ++i) {
            cum += probs[i];
            if (cum >= top_p) {
                keep = i + 1;
                break;
            }
        }
    }

    float keep_sum = 0.0f;
    for (size_t i = 0; i < keep; ++i) keep_sum += probs[i];
    std::uniform_real_distribution<float> dist(0.0f, keep_sum);
    float r = dist(rng);
    for (size_t i = 0; i < keep; ++i) {
        r -= probs[i];
        if (r <= 0.0f) return cand[i].second;
    }
    return cand[keep - 1].second;
}

} // namespace

Qwen3TtsEngine::Qwen3TtsEngine() = default;

Qwen3TtsEngine::~Qwen3TtsEngine() {
    release();
}

bool Qwen3TtsEngine::load_tables_bin(const std::string& path, std::string& err) {
    tables_path_ = path;
    std::ifstream f(path, std::ios::binary);
    if (!f) {
        err = "Cannot open qwen3_tts_tables.bin: " + path;
        return false;
    }
    char magic[4] = {};
    uint32_t version = 0;
    uint32_t meta_len = 0;
    uint32_t reserved = 0;
    f.read(magic, 4);
    f.read(reinterpret_cast<char*>(&version), 4);
    f.read(reinterpret_cast<char*>(&meta_len), 4);
    f.read(reinterpret_cast<char*>(&reserved), 4);
    if (!f || std::memcmp(magic, "QTTS", 4) != 0 || version != 1 || meta_len == 0 || meta_len > 4 * 1024 * 1024) {
        err = "Invalid qwen3_tts_tables.bin header";
        return false;
    }

    std::string meta_json(meta_len, '\0');
    f.read(&meta_json[0], static_cast<std::streamsize>(meta_len));
    if (!f) {
        err = "Truncated qwen3_tts_tables.bin metadata";
        return false;
    }

    int64_t v = 0;
    if (json_find_int(meta_json, "hidden_size", v)) meta_.hidden_size = static_cast<int>(v);
    if (json_find_int(meta_json, "text_vocab_size", v)) meta_.text_vocab_size = static_cast<int>(v);
    if (json_find_int(meta_json, "codec_vocab_size", v)) meta_.codec_vocab_size = static_cast<int>(v);
    if (json_find_int(meta_json, "cp_vocab_size", v)) meta_.cp_vocab_size = static_cast<int>(v);
    if (json_find_int(meta_json, "im_start_token_id", v)) meta_.im_start_token_id = static_cast<int32_t>(v);
    if (json_find_int(meta_json, "im_end_token_id", v)) meta_.im_end_token_id = static_cast<int32_t>(v);
    if (json_find_int(meta_json, "assistant_token_id", v)) meta_.assistant_token_id = static_cast<int32_t>(v);
    if (json_find_int(meta_json, "tts_bos_token_id", v)) meta_.tts_bos_token_id = static_cast<int32_t>(v);
    if (json_find_int(meta_json, "tts_eos_token_id", v)) meta_.tts_eos_token_id = static_cast<int32_t>(v);
    if (json_find_int(meta_json, "tts_pad_token_id", v)) meta_.tts_pad_token_id = static_cast<int32_t>(v);
    if (json_find_int(meta_json, "codec_bos_id", v)) meta_.codec_bos_id = static_cast<int32_t>(v);
    if (json_find_int(meta_json, "codec_eos_token_id", v)) meta_.codec_eos_token_id = static_cast<int32_t>(v);
    if (json_find_int(meta_json, "codec_pad_id", v)) meta_.codec_pad_id = static_cast<int32_t>(v);
    if (json_find_int(meta_json, "codec_think_id", v)) meta_.codec_think_id = static_cast<int32_t>(v);
    if (json_find_int(meta_json, "codec_nothink_id", v)) meta_.codec_nothink_id = static_cast<int32_t>(v);
    if (json_find_int(meta_json, "codec_think_bos_id", v)) meta_.codec_think_bos_id = static_cast<int32_t>(v);
    if (json_find_int(meta_json, "codec_think_eos_id", v)) meta_.codec_think_eos_id = static_cast<int32_t>(v);

    std::string spk_obj, dialect_obj, lang_obj, sec_obj;
    if (json_extract_object(meta_json, "spk_id", spk_obj)) {
        json_parse_string_int_map(spk_obj, meta_.spk_id);
    }
    if (json_extract_object(meta_json, "spk_is_dialect", dialect_obj)) {
        json_parse_string_str_map(dialect_obj, meta_.spk_dialect);
    }
    if (json_extract_object(meta_json, "codec_language_id", lang_obj)) {
        json_parse_string_int_map(lang_obj, meta_.lang_id);
    }
    if (!json_extract_object(meta_json, "sections", sec_obj)) {
        err = "Missing sections metadata in qwen3_tts_tables.bin";
        return false;
    }

    auto read_section_meta = [&](const std::string& name, uint64_t& offset, uint64_t& bytes) -> bool {
        std::string obj;
        if (!json_extract_object(sec_obj, name, obj)) return false;
        int64_t o = 0, b = 0;
        if (!json_find_int(obj, "offset", o) || !json_find_int(obj, "bytes", b) || o <= 0 || b <= 0) return false;
        offset = static_cast<uint64_t>(o);
        bytes = static_cast<uint64_t>(b);
        return true;
    };

    uint64_t off_tc = 0, sz_tc = 0;
    uint64_t off_ce = 0, sz_ce = 0;
    uint64_t off_ch = 0, sz_ch = 0;
    uint64_t off_rvq = 0, sz_rvq = 0;
    if (!read_section_meta("talker_codec_embd_f16", off_tc, sz_tc) ||
        !read_section_meta("cp_codec_embd_q8", off_ce, sz_ce) ||
        !read_section_meta("cp_lm_head_q8", off_ch, sz_ch) ||
        !read_section_meta("dec_rvq_codebooks_f16", off_rvq, sz_rvq) ||
        !read_section_meta("text_proj_embd_q8", meta_.text_proj_offset, meta_.text_proj_bytes)) {
        err = "Incomplete sections in qwen3_tts_tables.bin";
        return false;
    }

    const size_t exp_tc = static_cast<size_t>(kCodecVocab) * kHiddenSize * sizeof(uint16_t);
    const size_t exp_cp = static_cast<size_t>(kCpGroups) * kCpVocab * (kHiddenSize / 32) * sizeof(BlockQ8_32);
    const size_t exp_rvq = static_cast<size_t>(kNumCodeGroups) * kCpVocab * kRvqDim * sizeof(uint16_t);
    if (sz_tc != exp_tc || sz_ce != exp_cp || sz_ch != exp_cp || sz_rvq != exp_rvq) {
        err = "Unexpected table section byte size in qwen3_tts_tables.bin";
        return false;
    }

    talker_codec_f16_.resize(sz_tc / sizeof(uint16_t));
    f.seekg(static_cast<std::streamoff>(off_tc));
    f.read(reinterpret_cast<char*>(talker_codec_f16_.data()), static_cast<std::streamsize>(sz_tc));

    cp_codec_q8_.resize(sz_ce / sizeof(BlockQ8_32));
    f.seekg(static_cast<std::streamoff>(off_ce));
    f.read(reinterpret_cast<char*>(cp_codec_q8_.data()), static_cast<std::streamsize>(sz_ce));

    cp_head_q8_.resize(sz_ch / sizeof(BlockQ8_32));
    f.seekg(static_cast<std::streamoff>(off_ch));
    f.read(reinterpret_cast<char*>(cp_head_q8_.data()), static_cast<std::streamsize>(sz_ch));

    dec_rvq_f16_.resize(sz_rvq / sizeof(uint16_t));
    f.seekg(static_cast<std::streamoff>(off_rvq));
    f.read(reinterpret_cast<char*>(dec_rvq_f16_.data()), static_cast<std::streamsize>(sz_rvq));

    if (!f) {
        err = "Failed reading resident sections of qwen3_tts_tables.bin";
        return false;
    }
    f.close();

#if !defined(_WIN32)
    tables_fd_ = ::open(path.c_str(), O_RDONLY);
    if (tables_fd_ < 0) {
        err = "Failed opening tables fd for pread: " + path;
        return false;
    }
#endif

    // Warm FP16 LUT and pre-cache special projected text embeddings (~24 KB)
    (void)get_f16_lut();
    emb_im_start_.resize(kHiddenSize);
    emb_assistant_.resize(kHiddenSize);
    emb_newline_.resize(kHiddenSize);
    emb_tts_bos_.resize(kHiddenSize);
    emb_tts_eos_.resize(kHiddenSize);
    emb_tts_pad_.resize(kHiddenSize);

    read_text_proj_row(meta_.im_start_token_id, emb_im_start_.data());
    read_text_proj_row(meta_.assistant_token_id, emb_assistant_.data());
    read_text_proj_row(198, emb_newline_.data()); // '\n' token ID in Qwen3 BPE
    read_text_proj_row(meta_.tts_bos_token_id, emb_tts_bos_.data());
    read_text_proj_row(meta_.tts_eos_token_id, emb_tts_eos_.data());
    read_text_proj_row(meta_.tts_pad_token_id, emb_tts_pad_.data());
    return true;
}

void Qwen3TtsEngine::read_text_proj_row(int32_t token_id, float* dst_1024) const {
    if (token_id < 0 || token_id >= meta_.text_vocab_size) {
        std::memset(dst_1024, 0, kHiddenSize * sizeof(float));
        return;
    }
    constexpr size_t kBlocksPerRow = kHiddenSize / 32;
    constexpr size_t kRowBytes = kBlocksPerRow * sizeof(BlockQ8_32); // 1152 bytes
    BlockQ8_32 row[kBlocksPerRow];
    const uint64_t off = meta_.text_proj_offset + static_cast<uint64_t>(token_id) * kRowBytes;

    bool ok = false;
#if !defined(_WIN32)
    if (tables_fd_ >= 0) {
        const ssize_t got = ::pread(tables_fd_, row, kRowBytes, static_cast<off_t>(off));
        ok = (got == static_cast<ssize_t>(kRowBytes));
    }
#else
    std::ifstream f(tables_path_, std::ios::binary);
    if (f) {
        f.seekg(static_cast<std::streamoff>(off));
        f.read(reinterpret_cast<char*>(row), static_cast<std::streamsize>(kRowBytes));
        ok = static_cast<bool>(f);
    }
#endif
    if (!ok) {
        std::memset(dst_1024, 0, kHiddenSize * sizeof(float));
        return;
    }
    for (size_t b = 0; b < kBlocksPerRow; ++b) {
        const float d = row[b].d;
        float* out = dst_1024 + b * 32;
        for (int i = 0; i < 32; ++i) {
            out[i] = d * static_cast<float>(row[b].qs[i]);
        }
    }
}

void Qwen3TtsEngine::read_talker_codec_row(int32_t codec_id, float* dst_1024) const {
    if (codec_id < 0 || codec_id >= kCodecVocab || talker_codec_f16_.empty()) {
        std::memset(dst_1024, 0, kHiddenSize * sizeof(float));
        return;
    }
    const float* lut = get_f16_lut();
    const uint16_t* src = talker_codec_f16_.data() + static_cast<size_t>(codec_id) * kHiddenSize;
    for (int i = 0; i < kHiddenSize; ++i) {
        dst_1024[i] = lut[src[i]];
    }
}

void Qwen3TtsEngine::read_cp_codec_row(int group_idx, int32_t code, float* dst_1024) const {
    if (group_idx < 0 || group_idx >= kCpGroups || code < 0 || code >= kCpVocab) {
        std::memset(dst_1024, 0, kHiddenSize * sizeof(float));
        return;
    }
    constexpr size_t kBlocks = kHiddenSize / 32;
    const size_t base = (static_cast<size_t>(group_idx) * kCpVocab + static_cast<size_t>(code)) * kBlocks;
    const BlockQ8_32* row = cp_codec_q8_.data() + base;
    for (size_t b = 0; b < kBlocks; ++b) {
        const float d = row[b].d;
        float* out = dst_1024 + b * 32;
        for (int i = 0; i < 32; ++i) {
            out[i] = d * static_cast<float>(row[b].qs[i]);
        }
    }
}

void Qwen3TtsEngine::add_cp_codec_row(int group_idx, int32_t code, float* accum_1024) const {
    if (group_idx < 0 || group_idx >= kCpGroups || code < 0 || code >= kCpVocab) return;
    constexpr size_t kBlocks = kHiddenSize / 32;
    const size_t base = (static_cast<size_t>(group_idx) * kCpVocab + static_cast<size_t>(code)) * kBlocks;
    const BlockQ8_32* row = cp_codec_q8_.data() + base;
    for (size_t b = 0; b < kBlocks; ++b) {
        const float d = row[b].d;
        float* out = accum_1024 + b * 32;
        for (int i = 0; i < 32; ++i) {
            out[i] += d * static_cast<float>(row[b].qs[i]);
        }
    }
}

void Qwen3TtsEngine::matvec_cp_head(int group_idx, const float* hidden_1024, float* logits_2048) const {
    constexpr size_t kBlocks = kHiddenSize / 32;
    BlockQ8_32 hq[kBlocks];
    for (size_t b = 0; b < kBlocks; ++b) {
        const float* x = hidden_1024 + b * 32;
        float amax = 0.0f;
        for (int i = 0; i < 32; ++i) {
            const float a = std::fabs(x[i]);
            if (a > amax) amax = a;
        }
        const float d = amax / 127.0f;
        const float inv = (d > 0.0f) ? (1.0f / d) : 0.0f;
        hq[b].d = d;
        for (int i = 0; i < 32; ++i) {
            int v = static_cast<int>(std::lrintf(x[i] * inv));
            if (v > 127) v = 127;
            else if (v < -127) v = -127;
            hq[b].qs[i] = static_cast<int8_t>(v);
        }
    }

    const BlockQ8_32* head_base = cp_head_q8_.data() + static_cast<size_t>(group_idx) * kCpVocab * kBlocks;
    int r = 0;
    for (; r + 3 < kCpVocab; r += 4) {
        const BlockQ8_32* w0 = head_base + static_cast<size_t>(r) * kBlocks;
        const BlockQ8_32* w1 = w0 + kBlocks;
        const BlockQ8_32* w2 = w1 + kBlocks;
        const BlockQ8_32* w3 = w2 + kBlocks;
        float s0 = 0.0f, s1 = 0.0f, s2 = 0.0f, s3 = 0.0f;
        for (size_t b = 0; b < kBlocks; ++b) {
            const float hd = hq[b].d;
            const int8_t* hqs = hq[b].qs;
            s0 += (hd * w0[b].d) * static_cast<float>(dot32_i8(hqs, w0[b].qs));
            s1 += (hd * w1[b].d) * static_cast<float>(dot32_i8(hqs, w1[b].qs));
            s2 += (hd * w2[b].d) * static_cast<float>(dot32_i8(hqs, w2[b].qs));
            s3 += (hd * w3[b].d) * static_cast<float>(dot32_i8(hqs, w3[b].qs));
        }
        logits_2048[r]     = s0;
        logits_2048[r + 1] = s1;
        logits_2048[r + 2] = s2;
        logits_2048[r + 3] = s3;
    }
    for (; r < kCpVocab; ++r) {
        const BlockQ8_32* w = head_base + static_cast<size_t>(r) * kBlocks;
        float sum = 0.0f;
        for (size_t b = 0; b < kBlocks; ++b) {
            sum += (hq[b].d * w[b].d) * static_cast<float>(dot32_i8(hq[b].qs, w[b].qs));
        }
        logits_2048[r] = sum;
    }
}

void Qwen3TtsEngine::accumulate_rvq_frame(const int32_t* codes_16, float* latent_col_512) const {
    std::memset(latent_col_512, 0, kRvqDim * sizeof(float));
    const float* lut = get_f16_lut();
    for (int q = 0; q < kNumCodeGroups; ++q) {
        int32_t c = codes_16[q];
        if (c < 0 || c >= kCpVocab) continue;
        const uint16_t* row = dec_rvq_f16_.data() + (static_cast<size_t>(q) * kCpVocab + static_cast<size_t>(c)) * kRvqDim;
        for (int d = 0; d < kRvqDim; ++d) {
            latent_col_512[d] += lut[row[d]];
        }
    }
}

bool Qwen3TtsEngine::init(
    const std::string& talker_gguf_path,
    const std::string& cp_gguf_path,
    const std::string& tables_bin_path,
    const std::string& decoder_onnx_path,
    const std::string& vocab_json_path,
    const std::string& merges_txt_path,
    int decode_threads,
    int prefill_threads,
    int decoder_threads,
    std::string& err,
    const std::string& decoder_omc_path,
    const llama_vocab* external_text_vocab
) {
    std::lock_guard<std::mutex> lock(mu_);
    release();

#ifndef ENABLE_LLAMA_CPP
    (void)talker_gguf_path;
    (void)cp_gguf_path;
    (void)tables_bin_path;
    (void)decoder_onnx_path;
    (void)vocab_json_path;
    (void)merges_txt_path;
    (void)decode_threads;
    (void)prefill_threads;
    (void)decoder_threads;
    (void)decoder_omc_path;
    (void)external_text_vocab;
    err = "ENABLE_LLAMA_CPP is not enabled in this build";
    return false;
#else
    ScopedTrace tr("Qwen3Tts::init");

    // 1. Load compact binary tables (talker codec embd, cp embd/heads, RVQ codebooks, on-demand text proj fd)
    if (!load_tables_bin(tables_bin_path, err)) {
        return false;
    }

    // 2. Tokenizer (prefer external shared llama_vocab if provided, else load standalone Qwen3 BPE)
    external_text_vocab_ = external_text_vocab;
    if (!vocab_json_path.empty() && !merges_txt_path.empty()) {
        std::string bpe_err;
        if (!bpe_.load(vocab_json_path, merges_txt_path, bpe_err)) {
            if (external_text_vocab_ == nullptr) {
                err = "Tokenizer load failed: " + bpe_err;
                release();
                return false;
            }
        }
    } else if (external_text_vocab_ == nullptr) {
        err = "Neither external_text_vocab nor vocab.json/merges.txt provided";
        release();
        return false;
    }

    // 3. Load Talker (28L Qwen3 GGUF) + CodePredictor (5L Qwen3 GGUF)
    ensure_llama_backend_init();
    const int dec_t = std::max(1, std::min(decode_threads, 8));
    const int pf_t = std::max(1, std::min(prefill_threads > 0 ? prefill_threads : dec_t, 8));

    {
        llama_model_params mparams = llama_model_default_params();
        mparams.n_gpu_layers = 0;
        mparams.load_mode = LLAMA_LOAD_MODE_NONE;
        talker_model_ = llama_model_load_from_file(talker_gguf_path.c_str(), mparams);
        if (!talker_model_) {
            err = "Failed to load Qwen3-TTS Talker GGUF: " + talker_gguf_path;
            release();
            return false;
        }
        llama_context_params cparams = llama_context_default_params();
        cparams.n_ctx = 512;
        cparams.n_batch = 256;
        cparams.n_threads = dec_t;
        cparams.n_threads_batch = pf_t;
        cparams.embeddings = true;
        cparams.pooling_type = LLAMA_POOLING_TYPE_NONE;
        cparams.flash_attn_type = LLAMA_FLASH_ATTN_TYPE_ENABLED;
        talker_ctx_ = llama_init_from_model(talker_model_, cparams);
        if (!talker_ctx_) {
            err = "Failed to create Qwen3-TTS Talker context";
            release();
            return false;
        }
    }

    {
        llama_model_params mparams = llama_model_default_params();
        mparams.n_gpu_layers = 0;
        mparams.load_mode = LLAMA_LOAD_MODE_NONE;
        cp_model_ = llama_model_load_from_file(cp_gguf_path.c_str(), mparams);
        if (!cp_model_) {
            err = "Failed to load Qwen3-TTS CodePredictor GGUF: " + cp_gguf_path;
            release();
            return false;
        }
        llama_context_params cparams = llama_context_default_params();
        cparams.n_ctx = 32;
        cparams.n_batch = 8;
        cparams.n_threads = dec_t;
        cparams.n_threads_batch = pf_t;
        cparams.embeddings = true;
        cparams.pooling_type = LLAMA_POOLING_TYPE_NONE;
        cparams.flash_attn_type = LLAMA_FLASH_ATTN_TYPE_ENABLED;
        cp_ctx_ = llama_init_from_model(cp_model_, cparams);
        if (!cp_ctx_) {
            err = "Failed to create Qwen3-TTS CodePredictor context";
            release();
            return false;
        }
    }

    // 4. Load 12Hz Codec Decoder: try Kirin NPU .omc first, fallback to CPU ORT
    const std::string omc_path = resolve_sibling_omc(decoder_onnx_path, decoder_omc_path);
    if (!omc_path.empty()) {
        auto runner = NpuBackendRegistry::instance().create_runner();
        if (runner) {
            std::string npu_err;
            if (runner->init_omc(omc_path, "", 3 /*HIGH*/, false, npu_err)) {
                decoder_npu_ = std::move(runner);
                decoder_backend_label_ = "npu-omc (" + decoder_npu_->device_name() + ")";
            }
        }
    }

    if (!decoder_npu_) {
        const int ort_t = std::max(1, std::min(decoder_threads > 0 ? decoder_threads : 4, 8));
        if (!decoder_ort_.init(decoder_onnx_path, ort_t, err, /*allow_spinning=*/false)) {
            err = "Failed to load Qwen3-TTS 12Hz decoder ONNX: " + err;
            release();
            return false;
        }
        decoder_ort_stateful_ = (decoder_ort_.input_count() == 26 && decoder_ort_.output_count() == 26);
        decoder_ort_static_ = !decoder_ort_stateful_ && (decoder_onnx_path.find("dyn") == std::string::npos);
        const bool is_int8 = (decoder_onnx_path.find("int8") != std::string::npos);
        if (decoder_ort_stateful_) {
            decoder_backend_label_ = is_int8 ? "ort-int8-stateful" : "ort-fp32-stateful";
        } else if (decoder_ort_static_) {
            decoder_backend_label_ = is_int8 ? "ort-int8-24f" : "ort-fp32-24f";
        } else {
            decoder_backend_label_ = is_int8 ? "ort-int8-dyn" : "ort-fp32-dyn";
        }
    }

    backend_label_ = "qwen3-tts-kleidiai + " + decoder_backend_label_;
    ready_ = true;
    return true;
#endif
}

void Qwen3TtsEngine::set_threads(int decode_threads, int prefill_threads) {
#ifdef ENABLE_LLAMA_CPP
    std::lock_guard<std::mutex> lock(mu_);
    const int dec_t = std::max(1, std::min(decode_threads, 8));
    const int pf_t = std::max(1, std::min(prefill_threads > 0 ? prefill_threads : dec_t, 8));
    if (talker_ctx_) llama_set_n_threads(talker_ctx_, dec_t, pf_t);
    if (cp_ctx_) llama_set_n_threads(cp_ctx_, dec_t, pf_t);
#else
    (void)decode_threads;
    (void)prefill_threads;
#endif
}

void Qwen3TtsEngine::release() {
#ifdef ENABLE_LLAMA_CPP
    if (talker_ctx_) { llama_free(talker_ctx_); talker_ctx_ = nullptr; }
    if (talker_model_) { llama_model_free(talker_model_); talker_model_ = nullptr; }
    if (cp_ctx_) { llama_free(cp_ctx_); cp_ctx_ = nullptr; }
    if (cp_model_) { llama_model_free(cp_model_); cp_model_ = nullptr; }
#endif
    if (decoder_npu_) { decoder_npu_->release(); decoder_npu_.reset(); }
    decoder_ort_.release();
    decoder_ort_static_ = false;
    decoder_ort_stateful_ = false;
#if !defined(_WIN32)
    if (tables_fd_ >= 0) {
        ::close(tables_fd_);
        tables_fd_ = -1;
    }
#endif
    talker_codec_f16_.clear();
    cp_codec_q8_.clear();
    cp_head_q8_.clear();
    dec_rvq_f16_.clear();
    external_text_vocab_ = nullptr;
    ready_ = false;
    backend_label_ = "uninitialized";
    decoder_backend_label_ = "none";
}

bool Qwen3TtsEngine::is_ready() const {
    std::lock_guard<std::mutex> lock(mu_);
    return ready_;
}

std::string Qwen3TtsEngine::backend_label() const {
    std::lock_guard<std::mutex> lock(mu_);
    return backend_label_;
}

std::vector<int32_t> Qwen3TtsEngine::tokenize_text(const std::string& text) const {
    if (text.empty()) return {};
#ifdef ENABLE_LLAMA_CPP
    if (external_text_vocab_ != nullptr) {
        int32_t cap = static_cast<int32_t>(text.size()) + 16;
        std::vector<llama_token> toks(static_cast<size_t>(cap));
        int32_t n = llama_tokenize(external_text_vocab_, text.c_str(), static_cast<int32_t>(text.size()),
                                   toks.data(), cap, false, false);
        if (n < 0) {
            toks.resize(static_cast<size_t>(-n));
            n = llama_tokenize(external_text_vocab_, text.c_str(), static_cast<int32_t>(text.size()),
                               toks.data(), static_cast<int32_t>(toks.size()), false, false);
        }
        if (n > 0) {
            std::vector<int32_t> out(static_cast<size_t>(n));
            for (int32_t i = 0; i < n; ++i) out[static_cast<size_t>(i)] = static_cast<int32_t>(toks[static_cast<size_t>(i)]);
            return out;
        }
    }
#endif
    if (bpe_.is_loaded()) {
        return bpe_.encode(text);
    }
    return {};
}

bool Qwen3TtsEngine::decode_window(
    const std::vector<int32_t>& all_codes_tx16,
    int win_start,
    int win_len,
    int emit_offset,
    int emit_len,
    std::vector<float>& out_chunk,
    std::string& err
) {
    ScopedTrace tr("Qwen3Tts::decode_window");
    const bool use_static = (decoder_npu_ != nullptr) || decoder_ort_static_;
    const int T = use_static ? static_npu_frames_ : win_len;
    if (win_len > T) {
        err = "Decoder window exceeds static buffer size";
        return false;
    }

    // Build latent [1, 512, T] (channel-major: latent[d * T + t])
    std::vector<float> latent(static_cast<size_t>(kRvqDim) * static_cast<size_t>(T), 0.0f);
    std::vector<float> col(kRvqDim);
    for (int t = 0; t < win_len; ++t) {
        const int frame_idx = win_start + t;
        accumulate_rvq_frame(all_codes_tx16.data() + static_cast<size_t>(frame_idx) * kNumCodeGroups, col.data());
        for (int d = 0; d < kRvqDim; ++d) {
            latent[static_cast<size_t>(d) * static_cast<size_t>(T) + static_cast<size_t>(t)] = col[static_cast<size_t>(d)];
        }
    }

    std::vector<float> wav_full;
    if (decoder_npu_) {
        if (!decoder_npu_->run_qwen3_tts_decoder_24f(latent.data(), wav_full, err)) {
            return false;
        }
    } else {
        if (!decoder_ort_.run_qwen3_tts_decoder(latent.data(), T, wav_full, err)) {
            return false;
        }
    }

    const size_t start_s = static_cast<size_t>(emit_offset) * kHopSize;
    const size_t need_s = static_cast<size_t>(emit_len) * kHopSize;
    if (start_s + need_s > wav_full.size()) {
        err = "Decoded waveform shorter than expected";
        return false;
    }
    out_chunk.assign(wav_full.begin() + static_cast<std::ptrdiff_t>(start_s),
                     wav_full.begin() + static_cast<std::ptrdiff_t>(start_s + need_s));
    return true;
}

bool Qwen3TtsEngine::decode_stateful_chunk(
    const int32_t* chunk_codes_tx16,
    int chunk_frames,
    OrtDynRunner::StatefulTtsState& state,
    std::vector<float>& out_chunk,
    std::string& err
) {
    ScopedTrace tr("Qwen3Tts::decode_stateful_chunk");
    if (!chunk_codes_tx16 || chunk_frames <= 0) {
        err = "Invalid stateful decoder chunk";
        return false;
    }
    // Build latent [1, 512, chunk_frames] (channel-major: latent[d * chunk_frames + t])
    std::vector<float> latent(static_cast<size_t>(kRvqDim) * static_cast<size_t>(chunk_frames), 0.0f);
    std::vector<float> col(kRvqDim);
    for (int t = 0; t < chunk_frames; ++t) {
        accumulate_rvq_frame(chunk_codes_tx16 + static_cast<size_t>(t) * kNumCodeGroups, col.data());
        for (int d = 0; d < kRvqDim; ++d) {
            latent[static_cast<size_t>(d) * static_cast<size_t>(chunk_frames) + static_cast<size_t>(t)] =
                col[static_cast<size_t>(d)];
        }
    }
    return decoder_ort_.run_qwen3_tts_decoder_stateful(latent.data(), chunk_frames, state, out_chunk, err);
}

bool Qwen3TtsEngine::decode_codes_streaming(
    const int32_t* codes_tx16,
    int num_frames,
    int first_chunk_frames,
    int stream_chunk_frames,
    int left_context_frames,
    std::vector<float>& out_pcm,
    int64_t& out_first_chunk_ms,
    int64_t& out_total_ms,
    std::string& err
) {
    std::lock_guard<std::mutex> lock(mu_);
    if (!ready_ || !codes_tx16 || num_frames <= 0) {
        err = "Qwen3-TTS engine not ready or empty codes";
        return false;
    }
    const auto t0 = std::chrono::steady_clock::now();
    std::vector<int32_t> codes(codes_tx16, codes_tx16 + static_cast<size_t>(num_frames) * kNumCodeGroups);
    out_pcm.clear();
    out_pcm.reserve(static_cast<size_t>(num_frames) * kHopSize);
    out_first_chunk_ms = 0;

    OrtDynRunner::StatefulTtsState st_state;
    if (decoder_ort_stateful_) {
        st_state.reset();
    }

    int pos = 0;
    int chunk_idx = 0;
    while (pos < num_frames) {
        const int take = std::min(chunk_idx == 0 ? first_chunk_frames : stream_chunk_frames, num_frames - pos);
        std::vector<float> chunk;
        if (decoder_ort_stateful_) {
            if (!decode_stateful_chunk(
                    codes.data() + static_cast<size_t>(pos) * kNumCodeGroups, take, st_state, chunk, err)) {
                return false;
            }
        } else {
            const int ctx = std::min(left_context_frames, pos);
            if (!decode_window(codes, pos - ctx, ctx + take, ctx, take, chunk, err)) {
                return false;
            }
        }
        if (chunk_idx == 0) {
            out_first_chunk_ms = std::chrono::duration_cast<std::chrono::milliseconds>(
                std::chrono::steady_clock::now() - t0
            ).count();
        } else if (!decoder_ort_stateful_ && out_pcm.size() >= kCrossfadeSamples && chunk.size() >= kCrossfadeSamples) {
            // Smooth 1.3ms edge continuity blend on stateless window boundary
            const float prev_last = out_pcm.back();
            const float curr_first = chunk.front();
            const float jump = prev_last - curr_first;
            for (int k = 0; k < kCrossfadeSamples; ++k) {
                const float w = 0.5f * (1.0f + std::cos(3.14159265f * static_cast<float>(k + 1) / static_cast<float>(kCrossfadeSamples + 1)));
                chunk[static_cast<size_t>(k)] = std::max(-1.0f, std::min(1.0f, chunk[static_cast<size_t>(k)] + jump * w));
            }
        }
        out_pcm.insert(out_pcm.end(), chunk.begin(), chunk.end());
        pos += take;
        ++chunk_idx;
    }
    out_total_ms = std::chrono::duration_cast<std::chrono::milliseconds>(
        std::chrono::steady_clock::now() - t0
    ).count();
    return true;
}

Qwen3TtsResult Qwen3TtsEngine::synthesize_stream(
    const std::string& text,
    const std::string& language,
    const std::string& speaker,
    const Qwen3TtsOptions& opts,
    const Qwen3TtsChunkCallback& on_chunk,
    std::atomic<bool>* cancel_flag,
    bool keep_codes
) {
    const auto text_tokens = tokenize_text(text);
    if (text_tokens.empty()) {
        Qwen3TtsResult r;
        r.error = "Empty text or tokenizer returned 0 tokens";
        return r;
    }
    return synthesize_from_text_tokens(text_tokens, language, speaker, opts, on_chunk, cancel_flag, keep_codes);
}

Qwen3TtsResult Qwen3TtsEngine::synthesize_from_text_tokens(
    const std::vector<int32_t>& text_tokens,
    const std::string& language,
    const std::string& speaker,
    const Qwen3TtsOptions& opts,
    const Qwen3TtsChunkCallback& on_chunk,
    std::atomic<bool>* cancel_flag,
    bool keep_codes
) {
    Qwen3TtsResult res;
#ifndef ENABLE_LLAMA_CPP
    (void)text_tokens; (void)language; (void)speaker; (void)opts; (void)on_chunk; (void)cancel_flag; (void)keep_codes;
    res.error = "ENABLE_LLAMA_CPP disabled";
    return res;
#else
    std::lock_guard<std::mutex> lock(mu_);
    if (!ready_ || !talker_ctx_ || !cp_ctx_) {
        res.error = "Qwen3-TTS engine not initialized";
        return res;
    }
    if (text_tokens.empty()) {
        res.error = "Empty text token list";
        return res;
    }

    ScopedTrace tr("Qwen3Tts::synthesize");
    PlatformHooks::instance().apply_thread_qos(ThreadQosClass::UserInitiated);
    const auto t_start = std::chrono::steady_clock::now();
    res.backend = backend_label_;
    res.text_tokens = static_cast<int>(text_tokens.size());

    // 1. Resolve speaker & language IDs
    const std::string spk_l = to_lower_ascii(speaker.empty() ? "vivian" : speaker);
    const std::string lang_l = to_lower_ascii(language.empty() ? "auto" : language);

    int32_t spk_id = 3065; // default vivian
    auto spk_it = meta_.spk_id.find(spk_l);
    if (spk_it != meta_.spk_id.end()) {
        spk_id = spk_it->second;
    }

    int32_t lang_id = -1; // -1 == auto (nothink)
    if (lang_l != "auto") {
        // Normalize short ISO codes ("zh" -> "chinese", "en" -> "english", etc.)
        std::string norm_lang = lang_l;
        if (norm_lang == "zh" || norm_lang == "zh-cn") norm_lang = "chinese";
        else if (norm_lang == "en" || norm_lang == "en-us") norm_lang = "english";
        else if (norm_lang == "ja") norm_lang = "japanese";
        else if (norm_lang == "ko") norm_lang = "korean";
        else if (norm_lang == "fr") norm_lang = "french";
        else if (norm_lang == "de") norm_lang = "german";
        else if (norm_lang == "es") norm_lang = "spanish";
        else if (norm_lang == "ru") norm_lang = "russian";
        else if (norm_lang == "pt") norm_lang = "portuguese";
        else if (norm_lang == "it") norm_lang = "italian";

        auto lang_it = meta_.lang_id.find(norm_lang);
        if (lang_it != meta_.lang_id.end()) {
            lang_id = lang_it->second;
        }
    }
    // Speaker dialect override (e.g., eric -> sichuan_dialect, dylan -> beijing_dialect) when zh/auto
    if (lang_l == "chinese" || lang_l == "zh" || lang_l == "auto") {
        auto d_it = meta_.spk_dialect.find(spk_l);
        if (d_it != meta_.spk_dialect.end() && !d_it->second.empty()) {
            auto dl = meta_.lang_id.find(d_it->second);
            if (dl != meta_.lang_id.end()) lang_id = dl->second;
        }
    }

    // 2. Build Talker prefill embeddings (exact CustomVoice non_streaming_mode=True sequence)
    std::vector<int32_t> codec_prefill;
    if (lang_id < 0) {
        codec_prefill = {meta_.codec_nothink_id, meta_.codec_think_bos_id, meta_.codec_think_eos_id,
                         spk_id, meta_.codec_pad_id, meta_.codec_bos_id};
    } else {
        codec_prefill = {meta_.codec_think_id, meta_.codec_think_bos_id, lang_id, meta_.codec_think_eos_id,
                         spk_id, meta_.codec_pad_id, meta_.codec_bos_id};
    }

    const size_t n_prefill = 3 + (codec_prefill.size() - 1) + text_tokens.size() + 1 + 1;
    std::vector<float> prefill_embds(n_prefill * kHiddenSize, 0.0f);
    std::vector<float> tmp_c(kHiddenSize);
    std::vector<float> tmp_t(kHiddenSize);
    std::vector<float> c_pad_emb(kHiddenSize);
    std::vector<float> c_bos_emb(kHiddenSize);
    read_talker_codec_row(meta_.codec_pad_id, c_pad_emb.data());
    read_talker_codec_row(meta_.codec_bos_id, c_bos_emb.data());

    size_t row = 0;
    auto write_row = [&](const float* src) {
        std::memcpy(prefill_embds.data() + row * kHiddenSize, src, kHiddenSize * sizeof(float));
        ++row;
    };
    auto write_sum = [&](const float* a, const float* b) {
        float* dst = prefill_embds.data() + row * kHiddenSize;
        for (int i = 0; i < kHiddenSize; ++i) dst[i] = a[i] + b[i];
        ++row;
    };

    // Role prefix: <|im_start|>, assistant, \n (text only)
    write_row(emb_im_start_.data());
    write_row(emb_assistant_.data());
    write_row(emb_newline_.data());

    // Prefix codec slots + (tts_pad * (L_cp - 2), tts_bos)
    for (size_t k = 0; k + 1 < codec_prefill.size(); ++k) {
        read_talker_codec_row(codec_prefill[k], tmp_c.data());
        const float* text_side = (k + 2 < codec_prefill.size()) ? emb_tts_pad_.data() : emb_tts_bos_.data();
        write_sum(text_side, tmp_c.data());
    }

    // All text tokens + tts_eos paired with codec_pad
    for (int32_t tid : text_tokens) {
        read_text_proj_row(tid, tmp_t.data());
        write_sum(tmp_t.data(), c_pad_emb.data());
    }
    write_sum(emb_tts_eos_.data(), c_pad_emb.data());

    // Final prefill token: tts_pad + codec_bos
    write_sum(emb_tts_pad_.data(), c_bos_emb.data());

    // 3. Allocate Talker & CodePredictor batches
    llama_batch_ext* t_batch = llama_batch_ext_init(talker_ctx_);
    llama_batch_ext* cp_batch = llama_batch_ext_init(cp_ctx_);
    if (!t_batch || !cp_batch) {
        if (t_batch) llama_batch_ext_free(t_batch);
        if (cp_batch) llama_batch_ext_free(cp_batch);
        res.error = "llama_batch_ext_init failed";
        return res;
    }
    auto cleanup_batches = [&]() {
        llama_batch_ext_free(t_batch);
        llama_batch_ext_free(cp_batch);
    };

    llama_memory_t t_mem = llama_get_memory(talker_ctx_);
    llama_memory_t cp_mem = llama_get_memory(cp_ctx_);
    if (t_mem) llama_memory_clear(t_mem, true);
    if (cp_mem) llama_memory_clear(cp_mem, true);

    // Helper: decode N embedding rows into a context, requesting output on the last row
    auto decode_embd_seq = [](llama_context* ctx, llama_batch_ext* batch, const float* data,
                              size_t n_rows, llama_pos& cur_pos, bool want_logits) -> bool {
        const size_t cap = std::max<size_t>(1, static_cast<size_t>(llama_n_batch(ctx)));
        for (size_t off = 0; off < n_rows;) {
            const size_t chunk = std::min(n_rows - off, cap);
            llama_batch_ext_clear(batch);
            for (size_t i = 0; i < chunk; ++i) {
                llama_embd e{};
                e.data = const_cast<float*>(data) + (off + i) * kHiddenSize;
                e.n_rows = 1;
                e.n_embd = kHiddenSize;
                const int32_t idx = llama_batch_ext_add_embd(batch, 0, e);
                const llama_pos p = cur_pos + static_cast<llama_pos>(i);
                if (idx < 0 || !llama_batch_ext_set_pos(batch, idx, &p)) return false;
                if (off + chunk == n_rows && i + 1 == chunk) {
                    if (!llama_batch_ext_set_output_embd(batch, idx, true)) return false;
                    if (want_logits && !llama_batch_ext_set_output_logits(batch, idx, true)) return false;
                }
            }
            if (llama_process(ctx, LLAMA_PROCESS_TYPE_DECODE, batch) != 0) return false;
            cur_pos += static_cast<llama_pos>(chunk);
            off += chunk;
        }
        return true;
    };

    // 4. Talker Prefill
    llama_pos talker_pos = 0;
    const auto t_pf0 = std::chrono::steady_clock::now();
    if (!decode_embd_seq(talker_ctx_, t_batch, prefill_embds.data(), n_prefill, talker_pos, true)) {
        cleanup_batches();
        res.error = "Talker prefill decode failed";
        return res;
    }
    res.prefill_ms = std::chrono::duration_cast<std::chrono::milliseconds>(
        std::chrono::steady_clock::now() - t_pf0
    ).count();

    const float* t_embd_ptr = llama_get_embeddings_ith(talker_ctx_, -1);
    const float* t_logits_ptr = llama_get_logits_ith(talker_ctx_, -1);
    if (!t_embd_ptr || !t_logits_ptr) {
        cleanup_batches();
        res.error = "Talker returned null embeddings or logits";
        return res;
    }
    std::vector<float> past_hidden(t_embd_ptr, t_embd_ptr + kHiddenSize);
    std::vector<float> talker_logits(t_logits_ptr, t_logits_ptr + kCodecVocab);

    // 5. Autoregressive 12.5 Hz frame generation + 2-stage async streaming decode pipeline!
    // Producer (this thread): Talker (28L) + CodePredictor (5L)
    // Consumer (dedicated Utility-QoS thread): 12Hz RVQ Decoder (stateful causal or window)
    const int max_frames = opts.max_frames > 0
        ? std::min(opts.max_frames, 450)
        : std::max(60, std::min(static_cast<int>(text_tokens.size()) * 12 + 40, 380));
    const int first_chunk = std::max(2, std::min(opts.first_chunk_frames, 16));
    const int stream_chunk = std::max(4, std::min(opts.stream_chunk_frames, decoder_ort_stateful_ ? 24 : 16));
    const int left_ctx = std::max(8, std::min(opts.left_context_frames, std::max(8, static_npu_frames_ - stream_chunk)));

    std::mt19937 rng(opts.seed != 0
        ? opts.seed
        : static_cast<uint32_t>(std::chrono::steady_clock::now().time_since_epoch().count()));

    std::vector<int32_t> all_codes;
    all_codes.reserve(static_cast<size_t>(max_frames) * kNumCodeGroups);
    std::unordered_set<int32_t> seen_c0;
    std::vector<float> cp_prefill_2(2 * kHiddenSize);
    std::vector<float> cp_logits(kCpVocab);
    std::vector<float> cp_emb_buf(kHiddenSize);
    std::vector<float> next_talker_in(kHiddenSize);

    struct DecodeJob {
        std::vector<int32_t> codes; // stateful: emit_len * 16; stateless: (ctx + emit_len) * 16
        int ctx_frames = 0;
        int emit_frames = 0;
        bool is_final = false;
    };

    std::mutex q_mu;
    std::condition_variable q_cv;
    std::deque<DecodeJob> job_queue;
    bool producer_done = false;
    std::atomic<bool> abort_pipeline{false};
    std::string pipeline_err;
    bool pipeline_cancelled = false;
    int64_t pipeline_decoder_ms = 0;
    int64_t pipeline_first_chunk_ms = 0;
    int pipeline_num_samples = 0;
    std::vector<float> pipeline_pcm;

    const bool use_stateful = decoder_ort_stateful_;
    std::thread decoder_thread([&]() {
        PlatformHooks::instance().apply_thread_qos(ThreadQosClass::UserInitiated);
        OrtDynRunner::StatefulTtsState st_state;
        if (use_stateful) {
            st_state.reset();
        }
        int chunk_index = 0;
        float last_sample = 0.0f;
        bool has_emitted_audio = false;

        while (true) {
            DecodeJob job;
            {
                std::unique_lock<std::mutex> lk(q_mu);
                q_cv.wait(lk, [&]() {
                    return !job_queue.empty() || producer_done || abort_pipeline.load(std::memory_order_relaxed);
                });
                if (abort_pipeline.load(std::memory_order_relaxed)) {
                    break;
                }
                if (job_queue.empty()) {
                    if (producer_done) break;
                    continue;
                }
                job = std::move(job_queue.front());
                job_queue.pop_front();
            }

            if (cancel_flag && cancel_flag->load(std::memory_order_relaxed)) {
                pipeline_cancelled = true;
                abort_pipeline.store(true, std::memory_order_relaxed);
                break;
            }

            if (job.emit_frames <= 0) {
                if (job.is_final && on_chunk && chunk_index > 0) {
                    (void)on_chunk(nullptr, 0, chunk_index, true);
                }
                if (job.is_final) break;
                continue;
            }

            const auto td0 = std::chrono::steady_clock::now();
            std::vector<float> pcm_chunk;
            std::string dec_err;
            bool ok = false;
            if (use_stateful) {
                ok = decode_stateful_chunk(job.codes.data(), job.emit_frames, st_state, pcm_chunk, dec_err);
            } else {
                ok = decode_window(job.codes, 0, job.ctx_frames + job.emit_frames, job.ctx_frames, job.emit_frames, pcm_chunk, dec_err);
            }
            pipeline_decoder_ms += std::chrono::duration_cast<std::chrono::milliseconds>(
                std::chrono::steady_clock::now() - td0
            ).count();

            if (!ok) {
                pipeline_err = dec_err;
                abort_pipeline.store(true, std::memory_order_relaxed);
                break;
            }

            if (!use_stateful && has_emitted_audio && pcm_chunk.size() >= kCrossfadeSamples) {
                const float jump = last_sample - pcm_chunk[0];
                for (int k = 0; k < kCrossfadeSamples; ++k) {
                    const float w = 0.5f * (1.0f + std::cos(3.14159265f * static_cast<float>(k + 1) / static_cast<float>(kCrossfadeSamples + 1)));
                    pcm_chunk[static_cast<size_t>(k)] = std::max(-1.0f, std::min(1.0f, pcm_chunk[static_cast<size_t>(k)] + jump * w));
                }
            }
            if (!pcm_chunk.empty()) {
                last_sample = pcm_chunk.back();
                has_emitted_audio = true;
            }
            if (pipeline_first_chunk_ms == 0) {
                pipeline_first_chunk_ms = std::chrono::duration_cast<std::chrono::milliseconds>(
                    std::chrono::steady_clock::now() - t_start
                ).count();
            }
            pipeline_num_samples += static_cast<int>(pcm_chunk.size());

            if (on_chunk) {
                if (!on_chunk(pcm_chunk.data(), pcm_chunk.size(), chunk_index, job.is_final)) {
                    pipeline_cancelled = true;
                    abort_pipeline.store(true, std::memory_order_relaxed);
                    break;
                }
            } else {
                pipeline_pcm.insert(pipeline_pcm.end(), pcm_chunk.begin(), pcm_chunk.end());
            }
            ++chunk_index;
        }
    });

    auto stop_and_join_decoder = [&](bool abort_now) {
        if (abort_now) {
            abort_pipeline.store(true, std::memory_order_relaxed);
        }
        {
            std::lock_guard<std::mutex> lk(q_mu);
            producer_done = true;
        }
        q_cv.notify_one();
        if (decoder_thread.joinable()) {
            decoder_thread.join();
        }
    };

    int enqueued_frames = 0;
    int enqueued_chunks = 0;
    auto enqueue_chunk = [&](int new_count, bool is_final) {
        DecodeJob job;
        job.emit_frames = new_count;
        job.is_final = is_final;
        if (new_count > 0) {
            if (use_stateful) {
                job.ctx_frames = 0;
                const size_t start_off = static_cast<size_t>(enqueued_frames) * kNumCodeGroups;
                const size_t count = static_cast<size_t>(new_count) * kNumCodeGroups;
                job.codes.assign(
                    all_codes.begin() + static_cast<std::ptrdiff_t>(start_off),
                    all_codes.begin() + static_cast<std::ptrdiff_t>(start_off + count)
                );
            } else {
                const int ctx = std::min(left_ctx, enqueued_frames);
                job.ctx_frames = ctx;
                const size_t start_off = static_cast<size_t>(enqueued_frames - ctx) * kNumCodeGroups;
                const size_t count = static_cast<size_t>(ctx + new_count) * kNumCodeGroups;
                job.codes.assign(
                    all_codes.begin() + static_cast<std::ptrdiff_t>(start_off),
                    all_codes.begin() + static_cast<std::ptrdiff_t>(start_off + count)
                );
            }
            enqueued_frames += new_count;
            ++enqueued_chunks;
        }
        {
            std::lock_guard<std::mutex> lk(q_mu);
            job_queue.push_back(std::move(job));
        }
        q_cv.notify_one();
    };

    const int32_t eos_id = meta_.codec_eos_token_id;
    bool producer_failed = false;
    for (int step = 0; step < max_frames; ++step) {
        if (abort_pipeline.load(std::memory_order_relaxed)) {
            break;
        }
        if (cancel_flag && cancel_flag->load(std::memory_order_relaxed)) {
            res.cancelled = true;
            abort_pipeline.store(true, std::memory_order_relaxed);
            break;
        }

        // Apply repetition penalty + suppress non-acoustic tokens [2048..3071] except EOS + min_new_tokens=2
        if (opts.repetition_penalty > 1.0f && !seen_c0.empty()) {
            for (int32_t tok : seen_c0) {
                if (tok >= 0 && tok < kCodecVocab) {
                    talker_logits[static_cast<size_t>(tok)] = (talker_logits[static_cast<size_t>(tok)] > 0.0f)
                        ? (talker_logits[static_cast<size_t>(tok)] / opts.repetition_penalty)
                        : (talker_logits[static_cast<size_t>(tok)] * opts.repetition_penalty);
                }
            }
        }
        for (int i = kCodecVocab - 1024; i < kCodecVocab; ++i) {
            if (i != eos_id) talker_logits[static_cast<size_t>(i)] = -1e9f;
        }
        if (step < 2) {
            talker_logits[static_cast<size_t>(eos_id)] = -1e9f;
        }

        const int32_t c0 = sample_logits(
            talker_logits.data(), kCodecVocab, opts.do_sample, opts.temperature, opts.top_k, opts.top_p, rng
        );
        if (c0 == eos_id) {
            break;
        }
        seen_c0.insert(c0);

        // Run 5-layer CodePredictor for residual codebooks c1..c15
        const auto tcp0 = std::chrono::steady_clock::now();
        if (cp_mem) llama_memory_clear(cp_mem, false);
        llama_pos cp_pos = 0;

        read_talker_codec_row(c0, next_talker_in.data()); // starts with talker_codec_embd[c0]
        std::memcpy(cp_prefill_2.data(), past_hidden.data(), kHiddenSize * sizeof(float));
        std::memcpy(cp_prefill_2.data() + kHiddenSize, next_talker_in.data(), kHiddenSize * sizeof(float));

        if (!decode_embd_seq(cp_ctx_, cp_batch, cp_prefill_2.data(), 2, cp_pos, false)) {
            res.error = "CodePredictor prefill failed";
            producer_failed = true;
            break;
        }

        int32_t frame_codes[kNumCodeGroups];
        frame_codes[0] = c0;

        for (int g = 0; g < kCpGroups; ++g) {
            const float* cp_h = llama_get_embeddings_ith(cp_ctx_, -1);
            if (!cp_h) {
                res.error = "CodePredictor returned null hidden state";
                producer_failed = true;
                break;
            }
            matvec_cp_head(g, cp_h, cp_logits.data());
            const int32_t cg = sample_logits(
                cp_logits.data(), kCpVocab, opts.subtalker_do_sample,
                opts.subtalker_temperature, opts.subtalker_top_k, opts.subtalker_top_p, rng
            );
            frame_codes[1 + g] = cg;
            read_cp_codec_row(g, cg, cp_emb_buf.data());
            for (int i = 0; i < kHiddenSize; ++i) {
                next_talker_in[static_cast<size_t>(i)] += cp_emb_buf[static_cast<size_t>(i)];
            }
            if (g + 1 < kCpGroups) {
                if (!decode_embd_seq(cp_ctx_, cp_batch, cp_emb_buf.data(), 1, cp_pos, false)) {
                    res.error = "CodePredictor step failed";
                    producer_failed = true;
                    break;
                }
            }
        }
        if (producer_failed) break;
        res.code_predictor_ms += std::chrono::duration_cast<std::chrono::milliseconds>(
            std::chrono::steady_clock::now() - tcp0
        ).count();

        all_codes.insert(all_codes.end(), frame_codes, frame_codes + kNumCodeGroups);
        const int total_frames = static_cast<int>(all_codes.size() / kNumCodeGroups);
        const int pending = total_frames - enqueued_frames;
        const int target_chunk = (enqueued_chunks == 0) ? first_chunk : stream_chunk;
        if (pending >= target_chunk) {
            enqueue_chunk(pending, false);
        }

        // Advance Talker by 1 step: input = sum(all 16 codec embeds) + tts_pad
        for (int i = 0; i < kHiddenSize; ++i) {
            next_talker_in[static_cast<size_t>(i)] += emb_tts_pad_[static_cast<size_t>(i)];
        }
        const auto tt0 = std::chrono::steady_clock::now();
        if (talker_pos >= static_cast<llama_pos>(llama_n_ctx_seq(talker_ctx_)) - 1) {
            break;
        }
        if (!decode_embd_seq(talker_ctx_, t_batch, next_talker_in.data(), 1, talker_pos, true)) {
            res.error = "Talker step decode failed";
            producer_failed = true;
            break;
        }
        res.talker_ms += std::chrono::duration_cast<std::chrono::milliseconds>(
            std::chrono::steady_clock::now() - tt0
        ).count();

        t_embd_ptr = llama_get_embeddings_ith(talker_ctx_, -1);
        t_logits_ptr = llama_get_logits_ith(talker_ctx_, -1);
        if (!t_embd_ptr || !t_logits_ptr) {
            res.error = "Talker step returned null outputs";
            producer_failed = true;
            break;
        }
        std::memcpy(past_hidden.data(), t_embd_ptr, kHiddenSize * sizeof(float));
        std::memcpy(talker_logits.data(), t_logits_ptr, kCodecVocab * sizeof(float));
    }

    cleanup_batches();

    const int total_frames = static_cast<int>(all_codes.size() / kNumCodeGroups);
    res.num_frames = total_frames;
    if (!producer_failed && !res.cancelled && !abort_pipeline.load(std::memory_order_relaxed)) {
        if (total_frames > enqueued_frames) {
            enqueue_chunk(total_frames - enqueued_frames, true);
        } else if (enqueued_chunks > 0) {
            enqueue_chunk(0, true);
        }
        stop_and_join_decoder(false);
    } else {
        stop_and_join_decoder(true);
    }

    res.decoder_ms = pipeline_decoder_ms;
    res.first_chunk_ms = pipeline_first_chunk_ms;
    res.num_samples = pipeline_num_samples;
    if (!on_chunk) {
        res.pcm = std::move(pipeline_pcm);
    }
    if (pipeline_cancelled) {
        res.cancelled = true;
    }
    if (res.error.empty() && !pipeline_err.empty()) {
        res.error = pipeline_err;
    }
    if (keep_codes) {
        res.codes = std::move(all_codes);
    }
    res.total_ms = std::chrono::duration_cast<std::chrono::milliseconds>(
        std::chrono::steady_clock::now() - t_start
    ).count();
    return res;
#endif
}

} // namespace offline_ai
