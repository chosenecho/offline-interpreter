#pragma once

#include <cstdint>
#include <functional>
#include <mutex>
#include <string>
#include <vector>

#include "llama_shared.h"

namespace offline_ai {

struct TranslateResult {
    std::string text;
    int64_t prefill_ms = 0;
    int64_t decode_ms = 0;
    int64_t prompt_tokens = 0;
    int64_t cached_tokens = 0;
    int64_t gen_tokens = 0;
    int64_t total_ms = 0;
    std::string backend;
    std::string error;
};

// Deterministic single-backend Hy-MT3-1.8B translator (llama.cpp KleidiAI, fixed threads, LCP KV-Cache reuse).
class TranslatorEngine {
public:
    ~TranslatorEngine();

    bool init(
        const std::string& gguf_path,
        int decode_threads,
        int prefill_threads,
        int context_len,
        std::string& err
    );

    TranslateResult translate(
        const std::string& prompt,
        float temperature,
        int max_tokens,
        const std::function<void(const std::string&)>& on_token
    );

    void release();

    const std::string& backend() const { return backend_; }

private:
    std::mutex mu_;
    std::string backend_ = "none";
#ifdef ENABLE_LLAMA_CPP
    llama_model* model_ = nullptr;
    llama_context* ctx_ = nullptr;
    const llama_vocab* vocab_ = nullptr;
    std::vector<llama_token> last_prompt_tokens_;
#endif
};

}  // namespace offline_ai
