#pragma once

#include "offline_ai/npu_backend.h"
#include "offline_ai/ort_dyn_runner.h"
#include "offline_ai/qwen3_bpe_tokenizer.h"

#include <atomic>
#include <cstddef>
#include <cstdint>
#include <functional>
#include <memory>
#include <mutex>
#include <string>
#include <unordered_map>
#include <vector>

struct llama_model;
struct llama_context;
struct llama_vocab;

namespace offline_ai {

struct Qwen3TtsOptions {
    bool do_sample = false;
    float temperature = 0.45f;
    int top_k = 16;
    float top_p = 0.85f;
    float repetition_penalty = 1.05f;

    bool subtalker_do_sample = false;
    float subtalker_temperature = 0.45f;
    int subtalker_top_k = 16;
    float subtalker_top_p = 0.85f;

    // 0 -> auto cap based on text length: clamp(text_tokens * 12 + 40, 60, 380)
    int max_frames = 0;
    int first_chunk_frames = 3;   // 240 ms first audio packet (low TTFA)
    int stream_chunk_frames = 12; // 960 ms subsequent chunks (higher stateful ORT throughput)
    int left_context_frames = 16; // 16 + 8 = 24 static NPU window
    uint32_t seed = 0;            // 0 -> non-deterministic seed when do_sample=true
};

struct Qwen3TtsResult {
    std::string error;
    std::string backend;
    bool cancelled = false;

    int sample_rate = 24000;
    int text_tokens = 0;
    int num_frames = 0;
    int num_samples = 0;

    int64_t prefill_ms = 0;
    int64_t talker_ms = 0;
    int64_t code_predictor_ms = 0;
    int64_t decoder_ms = 0;
    int64_t first_chunk_ms = 0;
    int64_t total_ms = 0;

    // Populated only when caller requests full waveform or passes null stream callback
    std::vector<float> pcm;
    // Optional debug codes [num_frames * 16] (row-major [frame][codebook])
    std::vector<int32_t> codes;
};

// Streaming PCM chunk callback:
//   pcm:         24 kHz mono float32 in [-1, 1]
//   num_samples: count of float32 samples
//   chunk_index: 0-based streaming chunk index
//   is_final:    true on the last chunk of this utterance
// Return false to abort synthesis early.
using Qwen3TtsChunkCallback = std::function<bool(const float* pcm, size_t num_samples, int chunk_index, bool is_final)>;

// Self-contained C++17 streaming Qwen3-TTS-12Hz-0.6B-CustomVoice inference engine:
//   - Talker (28L Qwen3 GGUF via llama.cpp KleidiAI)
//   - Code Predictor (5L Qwen3 GGUF via llama.cpp KleidiAI + NEON Q8_32 heads)
//   - 12Hz RVQ Speech Tokenizer Decoder (Kirin 9030 NPU .omc with automatic CPU ORT fallback)
//   - On-demand pread for 151k projected text embeddings (~0 MB resident RAM for text table)
class Qwen3TtsEngine {
public:
    Qwen3TtsEngine();
    ~Qwen3TtsEngine();

    Qwen3TtsEngine(const Qwen3TtsEngine&) = delete;
    Qwen3TtsEngine& operator=(const Qwen3TtsEngine&) = delete;

    // Initialize all three stages.
    //   vocab_json_path / merges_txt_path: Qwen3 BPE files (optional if external_vocab != nullptr)
    //   decoder_omc_path: optional static-24f Kirin NPU .omc; if empty, auto-checks sibling .omc
    bool init(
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
        const std::string& decoder_omc_path = "",
        const llama_vocab* external_text_vocab = nullptr
    );

    void set_threads(int decode_threads, int prefill_threads);
    void release();

    bool is_ready() const;
    std::string backend_label() const;
    int sample_rate() const { return 24000; }

    // Synthesize text and stream 24kHz float32 PCM chunks.
    // If on_chunk is null, accumulates all PCM in Qwen3TtsResult::pcm.
    // If keep_codes is true, fills Qwen3TtsResult::codes ([num_frames * 16]).
    Qwen3TtsResult synthesize_stream(
        const std::string& text,
        const std::string& language,
        const std::string& speaker,
        const Qwen3TtsOptions& opts,
        const Qwen3TtsChunkCallback& on_chunk,
        std::atomic<bool>* cancel_flag = nullptr,
        bool keep_codes = false
    );

    // Expose direct token-ID entry point for bit-exact parity testing against Python golden tokens.
    Qwen3TtsResult synthesize_from_text_tokens(
        const std::vector<int32_t>& text_tokens,
        const std::string& language,
        const std::string& speaker,
        const Qwen3TtsOptions& opts,
        const Qwen3TtsChunkCallback& on_chunk,
        std::atomic<bool>* cancel_flag = nullptr,
        bool keep_codes = false
    );

    // Expose direct RVQ code decode (for benchmarking NPU vs CPU decoder independently).
    bool decode_codes_streaming(
        const int32_t* codes_tx16,
        int num_frames,
        int first_chunk_frames,
        int stream_chunk_frames,
        int left_context_frames,
        std::vector<float>& out_pcm,
        int64_t& out_first_chunk_ms,
        int64_t& out_total_ms,
        std::string& err
    );

    std::vector<int32_t> tokenize_text(const std::string& text) const;

private:
    struct BlockQ8_32 {
        float d;
        int8_t qs[32];
    };
    static_assert(sizeof(BlockQ8_32) == 36, "BlockQ8_32 must be 36 bytes");

    struct TablesMetadata {
        int hidden_size = 1024;
        int text_vocab_size = 151936;
        int codec_vocab_size = 3072;
        int cp_vocab_size = 2048;

        int32_t im_start_token_id = 151644;
        int32_t im_end_token_id = 151645;
        int32_t assistant_token_id = 77091;
        int32_t tts_bos_token_id = 151672;
        int32_t tts_eos_token_id = 151673;
        int32_t tts_pad_token_id = 151671;

        int32_t codec_bos_id = 2149;
        int32_t codec_eos_token_id = 2150;
        int32_t codec_pad_id = 2148;
        int32_t codec_think_id = 2154;
        int32_t codec_nothink_id = 2155;
        int32_t codec_think_bos_id = 2156;
        int32_t codec_think_eos_id = 2157;

        std::unordered_map<std::string, int32_t> spk_id;
        std::unordered_map<std::string, std::string> spk_dialect;
        std::unordered_map<std::string, int32_t> lang_id;

        uint64_t text_proj_offset = 0;
        uint64_t text_proj_bytes = 0;
    };

    bool load_tables_bin(const std::string& path, std::string& err);
    void read_text_proj_row(int32_t token_id, float* dst_1024) const;
    void read_talker_codec_row(int32_t codec_id, float* dst_1024) const;
    void add_cp_codec_row(int group_idx, int32_t code, float* accum_1024) const;
    void read_cp_codec_row(int group_idx, int32_t code, float* dst_1024) const;
    void matvec_cp_head(int group_idx, const float* hidden_1024, float* logits_2048) const;
    void accumulate_rvq_frame(const int32_t* codes_16, float* latent_col_512) const;

    bool decode_window(
        const std::vector<int32_t>& all_codes_tx16,
        int win_start,
        int win_len,
        int emit_offset,
        int emit_len,
        std::vector<float>& out_chunk,
        std::string& err
    );

    bool decode_stateful_chunk(
        const int32_t* chunk_codes_tx16,
        int chunk_frames,
        OrtDynRunner::StatefulTtsState& state,
        std::vector<float>& out_chunk,
        std::string& err
    );

    mutable std::mutex mu_;
    bool ready_ = false;
    std::string backend_label_ = "uninitialized";
    std::string decoder_backend_label_ = "none";

    llama_model* talker_model_ = nullptr;
    llama_context* talker_ctx_ = nullptr;
    llama_model* cp_model_ = nullptr;
    llama_context* cp_ctx_ = nullptr;

    OrtDynRunner decoder_ort_;
    std::unique_ptr<NpuRunnerInterface> decoder_npu_;
    int static_npu_frames_ = 24;
    bool decoder_ort_static_ = false;
    bool decoder_ort_stateful_ = false;

    Qwen3BpeTokenizer bpe_;
    const llama_vocab* external_text_vocab_ = nullptr;

    TablesMetadata meta_;
    int tables_fd_ = -1;
    std::string tables_path_;

    // Resident tables (~106 MB total; text_proj_embd_q8 stays on disk and is read on-demand!)
    std::vector<uint16_t> talker_codec_f16_;   // [3072 * 1024]
    std::vector<BlockQ8_32> cp_codec_q8_;      // [15 * 2048 * (1024/32)]
    std::vector<BlockQ8_32> cp_head_q8_;       // [15 * 2048 * (1024/32)]
    std::vector<uint16_t> dec_rvq_f16_;        // [16 * 2048 * 512]

    // Cached projected special text embeddings
    std::vector<float> emb_im_start_;
    std::vector<float> emb_assistant_;
    std::vector<float> emb_newline_;
    std::vector<float> emb_tts_bos_;
    std::vector<float> emb_tts_eos_;
    std::vector<float> emb_tts_pad_;
};

} // namespace offline_ai
