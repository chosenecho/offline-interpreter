#pragma once

#include <cstdint>
#include <functional>
#include <list>
#include <mutex>
#include <string>
#include <unordered_map>
#include <utility>
#include <vector>

#include "offline_ai/llama_shared.h"

namespace offline_ai {

struct TranslateResult {
    std::string text;
    int64_t prefill_ms = 0;
    int64_t decode_ms = 0;
    int64_t prompt_tokens = 0;
    int64_t cached_tokens = 0;
    int64_t gen_tokens = 0;
    int64_t total_ms = 0;
    int64_t queue_wait_ms = 0;
    bool cache_hit = false;
    std::string backend;
    std::string error;
};

// Deterministic single-backend Hy-MT3-1.8B translator (llama.cpp KleidiAI, LCP KV-Cache reuse,
// runtime thread tuning, and exact-prompt LRU cache for frequent short utterances).
class TranslatorEngine {
public:
    static constexpr size_t kMaxShortCacheEntries = 64;
    static constexpr size_t kMaxCachePromptBytes = 192;

    ~TranslatorEngine();

    bool init(
        const std::string& gguf_path,
        int decode_threads,
        int prefill_threads,
        int context_len,
        std::string& err
    );

    void set_threads(int decode_threads, int prefill_threads);
    void clear_cache();

    TranslateResult translate(
        const std::string& prompt,
        float temperature,
        int max_tokens,
        const std::function<void(const std::string&)>& on_token
    );

    void release();

    const std::string& backend() const { return backend_; }

private:
    bool lookup_cache_locked(const std::string& key, std::string& out);
    void put_cache_locked(const std::string& key, const std::string& val);

    std::mutex mu_;
    std::string backend_ = "none";
    std::list<std::pair<std::string, std::string>> lru_list_;
    std::unordered_map<std::string, std::list<std::pair<std::string, std::string>>::iterator> lru_map_;
#ifdef ENABLE_LLAMA_CPP
    llama_model* model_ = nullptr;
    llama_context* ctx_ = nullptr;
    bool tp_attached_ = false;
    const llama_vocab* vocab_ = nullptr;
    llama_sampler* greedy_sampler_ = nullptr;
    llama_sampler* temp_sampler_ = nullptr;
    float temp_sampler_val_ = -1.0f;
    std::vector<llama_token> last_prompt_tokens_;
#endif
};

}  // namespace offline_ai
