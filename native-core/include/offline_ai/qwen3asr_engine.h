#pragma once

#include <cstdint>
#include <functional>
#include <memory>
#include <mutex>
#include <string>
#include <vector>

#include "offline_ai/audio_dsp.h"
#include "offline_ai/llama_shared.h"
#include "offline_ai/npu_backend.h"
#include "offline_ai/ort_dyn_runner.h"

namespace offline_ai {

struct Qwen3AsrResult {
    std::string language;
    std::string text;
    std::string raw_output;
    int64_t encoder_ms = 0;
    int64_t lock_wait_ms = 0;
    int64_t prefill_ms = 0;
    int64_t decode_ms = 0;
    int64_t gen_tokens = 0;
    int64_t latency_ms = 0;
    int64_t queue_wait_ms = 0;
    std::string backend;
    std::string error;
};

struct Qwen3StreamStepStats {
    int64_t stream_id = 0;
    int step_index = 0;
    bool skipped_busy = false;
    double audio_sec = 0.0;
    int mel_frames = 0;
    int audio_tokens = 0;
    int cached_audio_tokens = 0;
    int cached_kv_tokens = 0;
    int64_t encoder_ms = 0;
    int64_t lock_wait_ms = 0;
    int64_t prefill_ms = 0;
    int64_t decode_ms = 0;
    int64_t total_ms = 0;
    int64_t queue_wait_ms = 0;
    std::string language;
    std::string stable_text;
    std::string unstable_text;
    std::string full_text;
    std::string backend;
    std::string error;
};

// Qwen3-ASR-0.6B hybrid engine:
// Whisper 128-bin Mel -> ORT INT8 AudioEncoder (800-frame / 8s block-cached) -> llama.cpp Qwen3-0.6B Q8_0.
class Qwen3AsrEngine {
public:
    // Full-utterance recognize() uses 800-frame (8.0s) blocks for full cross-word AudioEncoder attention
    // and 2x faster one-shot ORT execution; live stream_step() uses 200-frame (2.0s) incremental blocks.
    static constexpr int kEncoderWindowFrames = 800;
    static constexpr int kStreamEncoderWindowFrames = 200;

    ~Qwen3AsrEngine();

    bool init(
        const std::string& encoder_onnx_path,
        const std::string& llm_gguf_path,
        int decode_threads,
        int prefill_threads,
        std::string& err,
        const std::string& encoder_omc_path = "",
        const std::string& encoder_cache_dir = ""
    );

    Qwen3AsrResult recognize(
        const float* samples,
        size_t count,
        const std::string& locked_lang,
        const std::string& context,
        const std::function<void(const std::string&)>& on_token
    );

    // P2 live in-utterance streaming API:
    // - stream_begin: initializes a stateful utterance stream (does NOT lock llama_exec_mu).
    // - stream_step: appends delta PCM, encodes only newly completed 8s blocks + open tail
    //   outside llama_exec_mu, then reuses KV prefix + rolls back last K tokens. Non-final
    //   steps try_lock llama_exec_mu so Hy-MT3 translation is never stalled; final always runs.
    // - stream_reset: cancels the active stream and frees buffered audio/blocks.
    int64_t stream_begin(
        const std::string& locked_lang,
        const std::string& context,
        int unfixed_chunk_num = 2,
        int unfixed_token_num = 5
    );

    Qwen3StreamStepStats stream_step(
        int64_t stream_id,
        const float* new_samples,
        size_t new_count,
        bool is_final,
        const std::function<void(const std::string&, const std::string&)>& on_partial = nullptr
    );

    bool stream_commit_prefix(int64_t stream_id, const std::string& committed_text);

    void stream_reset(int64_t stream_id = 0);

    // P0 simulated streaming benchmark on a complete WAV buffer:
    // Replays the audio in `hop_sec` increments using 8s encoder block caching + prefix KV reuse
    // + last-K token rollback, recording per-step latency and text stability.
    std::vector<Qwen3StreamStepStats> benchmark_streaming_sim(
        const float* samples,
        size_t count,
        const std::string& locked_lang,
        const std::string& context,
        double hop_sec = 2.0,
        int unfixed_chunk_num = 2,
        int unfixed_token_num = 5
    );

    void set_threads(int decode_threads, int prefill_threads);
    void release();

    const std::string& encoder_backend() const { return encoder_backend_; }
    const std::string& llm_backend() const { return llm_backend_; }

private:
    static std::string lang_code_to_qwen3_name(const std::string& code);
    static void parse_asr_output(
        const std::string& raw,
        const std::string& forced_lang_name,
        std::string& out_lang,
        std::string& out_text
    );

    std::mutex mu_;
    std::string encoder_backend_ = "none";
    std::string llm_backend_ = "none";
    bool use_npu_encoder_ = false;
    std::unique_ptr<NpuRunnerInterface> npu_encoder_;
    OrtDynRunner ort_encoder_;
    WhisperMelExtractor mel_extractor_;

#ifdef ENABLE_LLAMA_CPP
    llama_model* llm_model_ = nullptr;
    llama_context* llm_ctx_ = nullptr;
    const llama_vocab* llm_vocab_ = nullptr;
    llama_token tok_im_end_ = LLAMA_TOKEN_NULL;
    llama_token tok_endoftext_ = LLAMA_TOKEN_NULL;
    int n_embd_ = 1024;
    std::vector<llama_token> cached_prefix_tokens_;

    struct CachedEncBlock {
        int start_frame = 0;
        int end_frame = 0;
        int n_tokens = 0;
        std::vector<float> embd;
    };

    struct StreamSession {
        bool active = false;
        int64_t stream_id = 0;
        std::string locked_lang;
        std::string forced_lang;
        std::string context;
        std::vector<llama_token> prefix_toks;
        std::vector<llama_token> suffix_toks;
        BiquadHighPass80Hz hpf = BiquadHighPass80Hz();
        bool agc_locked = false;
        float agc_gain = 1.0f;
        std::vector<float> pcm;
        std::vector<float> raw_log_mel;
        int raw_mel_frames = 0;
        std::vector<CachedEncBlock> completed_blocks;
        size_t kv_committed_blocks = 0;
        bool kv_prefix_ready = false;
        int kv_cached_tokens = 0;
        int step_count = 0;
        int unfixed_chunk_num = 2;
        int unfixed_token_num = 5;
        std::string raw_accum;
        std::string committed_raw_prefix;
        std::vector<llama_token> committed_toks;
        std::string last_lang;
        std::string last_stable;
        std::string last_unstable;
        std::string last_full;
    };

    int64_t next_stream_id_ = 0;
    StreamSession stream_;

    bool encode_mel_block(
        const float* full_mel,
        int total_frames,
        int start_frame,
        int end_frame,
        std::vector<float>& out_embd,
        int& out_tokens,
        std::string& err
    ) const;

    std::vector<llama_token> tokenize_str(const std::string& s) const;
    bool is_asr_eog(llama_token tok) const;
#endif
};

}  // namespace offline_ai
