#pragma once

#include <cstdint>
#include <functional>
#include <mutex>
#include <string>
#include <vector>

#include "audio_dsp.h"
#include "llama_shared.h"
#include "ort_dyn_runner.h"

namespace offline_ai {

struct FunAsrResult {
    std::string text;
    int64_t encoder_ms = 0;
    int64_t decode_ms = 0;
    int64_t gen_tokens = 0;
    int64_t latency_ms = 0;
    std::string backend;
    std::string error;
};

// Deterministic single-path Fun-ASR-MLT-Nano engine:
// ORT INT8 Encoder+Adaptor -> llama.cpp Qwen3-0.6B KleidiAI (fixed threads, prefix KV reuse).
// Pure text LID is intentionally handled in ArkTS.
class FunAsrEngine {
public:
    ~FunAsrEngine();

    bool init(
        const std::string& encoder_onnx_path,
        const std::string& llm_gguf_path,
        int decode_threads,
        int prefill_threads,
        std::string& err
    );

    FunAsrResult recognize(
        const float* samples,
        size_t count,
        const std::string& locked_lang,
        const std::string& hotwords_csv,
        bool use_itn,
        const std::function<void(const std::string&)>& on_token
    );

    void release();

    const std::string& encoder_backend() const { return encoder_backend_; }
    const std::string& llm_backend() const { return llm_backend_; }

private:
    static std::string build_prefix_prompt(
        const std::string& locked_lang,
        const std::string& hotwords_csv,
        bool use_itn
    );

    std::mutex mu_;
    std::string encoder_backend_ = "none";
    std::string llm_backend_ = "none";
    OrtDynRunner ort_encoder_;
    KaldiFbankExtractor fbank_{KaldiFbankExtractor::funasr_config()};

#ifdef ENABLE_LLAMA_CPP
    llama_model* llm_model_ = nullptr;
    llama_context* llm_ctx_ = nullptr;
    const llama_vocab* llm_vocab_ = nullptr;
    int n_embd_ = 1024;
    std::vector<llama_token> cached_prefix_tokens_;
#endif
};

}  // namespace offline_ai
