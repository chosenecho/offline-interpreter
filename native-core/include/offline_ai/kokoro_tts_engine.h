#pragma once

#include "offline_ai/ort_dyn_runner.h"

#include <atomic>
#include <cstddef>
#include <cstdint>
#include <functional>
#include <mutex>
#include <string>
#include <string_view>
#include <unordered_map>
#include <unordered_set>
#include <vector>

namespace offline_ai {

// Compact contiguous sorted lexicon (~6.5 MB flat buffers, zero lookup allocs).
class FlatLexicon {
public:
    struct Entry { uint32_t key_off = 0, val_off = 0; uint16_t key_len = 0, val_len = 0; };

    void clear() {
        std::vector<Entry>().swap(entries_);
        std::string().swap(key_blob_);
        std::vector<uint16_t>().swap(val_blob_);
    }
    void reserve(size_t entries_cap, size_t key_bytes_cap, size_t val_elems_cap) {
        entries_.reserve(entries_cap); key_blob_.reserve(key_bytes_cap); val_blob_.reserve(val_elems_cap);
    }
    void add_unsorted(std::string_view key, const int32_t* ids, size_t n_ids) {
        if (key.empty() || n_ids == 0 || key.size() > 65535u || n_ids > 65535u) return;
        entries_.push_back({static_cast<uint32_t>(key_blob_.size()), static_cast<uint32_t>(val_blob_.size()),
                            static_cast<uint16_t>(key.size()), static_cast<uint16_t>(n_ids)});
        key_blob_.append(key.data(), key.size());
        for (size_t i = 0; i < n_ids; ++i) val_blob_.push_back(static_cast<uint16_t>(ids[i]));
    }
    void finalize();
    bool find(std::string_view key, const uint16_t*& out_ids, size_t& out_len) const;
    size_t size() const { return entries_.size(); }
    bool empty() const { return entries_.empty(); }

private:
    std::string_view key_of(const Entry& e) const { return {key_blob_.data() + e.key_off, e.key_len}; }
    std::vector<Entry> entries_;
    std::string key_blob_;
    std::vector<uint16_t> val_blob_;
};

struct KokoroTtsResult {
    std::string error, backend;
    bool cancelled = false;
    int sample_rate = 16000, num_tokens = 0, num_samples = 0;
    int64_t g2p_ms = 0, synth_ms = 0, total_ms = 0;
    std::vector<float> pcm;
};

using KokoroChunkCallback = std::function<bool(const float* pcm, size_t num_samples, int chunk_index, bool is_final)>;

// Pure C++17 bilingual ZH/EN Matcha-TTS + Vocos 16kHz engine (ONNX Runtime FP32).
class KokoroTtsEngine {
public:
    KokoroTtsEngine() = default;
    ~KokoroTtsEngine() { release(); }
    KokoroTtsEngine(const KokoroTtsEngine&) = delete;
    KokoroTtsEngine& operator=(const KokoroTtsEngine&) = delete;

    bool init(const std::string& acoustic_onnx_path, const std::string& vocos_onnx_path,
              const std::string& tokens_txt_path, const std::string& lexicon_zh_path,
              const std::string& lexicon_en_path, int num_threads, std::string& err);
    bool init_vocab_only_for_test(const std::string& tokens_txt_path, const std::string& lexicon_zh_path,
                                  const std::string& lexicon_en_path, bool matcha_mode, std::string& err);
    void release();
    bool is_ready() const { std::lock_guard<std::mutex> lk(mu_); return ready_; }
    std::string backend_label() const { std::lock_guard<std::mutex> lk(mu_); return backend_label_; }
    int sample_rate() const { return sample_rate_; }

    static bool is_supported_lang(const std::string& lang_code);
    static std::string preprocess_text(const std::string& text, const std::string& lang_code);
    static void vocos_istft_1024_hop256(const float* mag, const float* cx, const float* cy,
                                        int n_bins, int n_frames, std::vector<float>& out_pcm);

    std::vector<std::vector<int64_t>> text_to_token_chunks(
        const std::string& text, const std::string& lang_code, size_t max_inner_tokens = 44) const;

    KokoroTtsResult synthesize_stream(
        const std::string& text, const std::string& lang_code, const std::string& speaker_key,
        float speed, const KokoroChunkCallback& on_chunk, std::atomic<bool>* cancel_flag = nullptr);

private:
    bool load_tokens(const std::string& path, std::string& err);
    bool load_lexicon(const std::string& path, FlatLexicon& out_lex, bool lowercase_keys, std::string& err);
    void append_english_word_tokens(std::string_view raw_word, std::vector<int64_t>& out) const;

    mutable std::mutex mu_;
    OrtDynRunner ort_, vocos_ort_;
    int sample_rate_ = 16000;
    bool ready_ = false;
    std::string backend_label_ = "未初始化";
    int32_t space_token_id_ = 1;
    std::unordered_map<std::string, int32_t> token_to_id_;
    std::unordered_set<int64_t> split_punct_ids_;
    FlatLexicon zh_lex_, en_lex_;
};

}  // namespace offline_ai
