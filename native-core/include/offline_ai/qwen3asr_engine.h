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
    std::string language, text, raw_output, backend, error;
    int64_t encoder_ms = 0, lock_wait_ms = 0, prefill_ms = 0, decode_ms = 0, gen_tokens = 0, latency_ms = 0, queue_wait_ms = 0;
};

struct Qwen3StreamStepStats {
    int64_t stream_id = 0;
    int step_index = 0;
    bool skipped_busy = false;
    double audio_sec = 0.0;
    int mel_frames = 0, audio_tokens = 0, cached_audio_tokens = 0, cached_kv_tokens = 0;
    int64_t encoder_ms = 0, lock_wait_ms = 0, prefill_ms = 0, decode_ms = 0, total_ms = 0, queue_wait_ms = 0;
    std::string language, stable_text, unstable_text, full_text, backend, error;
};

// Qwen3-ASR-0.6B hybrid engine: Whisper 128-bin Mel -> NPU OMC / ORT INT8 AudioEncoder -> llama.cpp Qwen3-0.6B.
class Qwen3AsrEngine {
public:
    static constexpr int kEncoderWindowFrames = 800;
    static constexpr int kStreamEncoderWindowFrames = 200;

    ~Qwen3AsrEngine();

    bool init(
        const std::string& encoder_onnx_path, const std::string& llm_gguf_path,
        int decode_threads, int prefill_threads, std::string& err,
        const std::string& encoder_omc_path = "", const std::string& encoder_cache_dir = ""
    );

    Qwen3AsrResult recognize(
        const float* samples, size_t count, const std::string& locked_lang,
        const std::string& context, const std::function<void(const std::string&)>& on_token
    );

    int64_t stream_begin(
        const std::string& locked_lang, const std::string& context,
        int unfixed_chunk_num = 2, int unfixed_token_num = 5
    );

    Qwen3StreamStepStats stream_step(
        int64_t stream_id, const float* new_samples, size_t new_count, bool is_final,
        const std::function<void(const std::string&, const std::string&)>& on_partial = nullptr,
        bool delta_is_vad_silence = false
    );

    bool stream_commit_prefix(int64_t stream_id, const std::string& committed_text);
    void stream_reset(int64_t stream_id = 0);
    void set_threads(int decode_threads, int prefill_threads);
    void release();

    const std::string& encoder_backend() const { return encoder_backend_; }
    const std::string& llm_backend() const { return llm_backend_; }

    static std::string lang_code_to_qwen3_name(const std::string& code);
    static void parse_asr_output(
        const std::string& raw, const std::string& forced_lang_name,
        std::string& out_lang, std::string& out_text
    );

private:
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
    bool tp_attached_ = false;
    llama_sampler* greedy_sampler_ = nullptr;
    const llama_vocab* llm_vocab_ = nullptr;
    llama_token tok_im_end_ = LLAMA_TOKEN_NULL;
    llama_token tok_endoftext_ = LLAMA_TOKEN_NULL;
    int n_embd_ = 1024;
    std::vector<llama_token> cached_prefix_tokens_;

    struct CachedEncBlock {
        int start_frame = 0, end_frame = 0, n_tokens = 0;
        std::vector<float> embd;
    };

    struct StreamSession {
        bool active = false, agc_locked = false, kv_prefix_ready = false;
        int64_t stream_id = 0;
        std::string locked_lang, forced_lang, context;
        std::vector<llama_token> prefix_toks, suffix_toks, raw_tok_ids, committed_toks;
        BiquadHighPass80Hz hpf{};
        float agc_gain = 1.0f;
        std::vector<float> pcm, raw_log_mel;
        int raw_mel_frames = 0, kv_cached_tokens = 0, step_count = 0;
        int unfixed_chunk_num = 2, unfixed_token_num = 5;
        std::vector<CachedEncBlock> completed_blocks;
        size_t kv_committed_blocks = 0;
        std::string raw_accum, committed_raw_prefix, last_lang, last_stable, last_unstable, prev_step_full, last_full;
    };

    int64_t next_stream_id_ = 0;
    StreamSession stream_;

    void release_llm_locked();
    bool encode_mel_block_raw(
        const std::vector<float>& raw_mel_cache, float max_val,
        int start_frame, int end_frame, std::vector<float>& out_embd, int& out_tokens, std::string& err
    ) const;
    bool submit_tokens_batch(llama_batch_ext* batch, size_t cap, llama_pos& cur_pos,
                             const std::vector<llama_token>& toks, bool logits_on_last) const;
    bool submit_embds_batch(llama_batch_ext* batch, size_t cap, llama_pos& cur_pos,
                            const float* embd_ptr, size_t n_rows) const;
    bool is_asr_eog(llama_token tok) const;
#endif
};

}  // namespace offline_ai
