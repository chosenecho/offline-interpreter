#include "funasr_engine.h"

#include <algorithm>
#include <chrono>
#include <limits>
#include <memory>

namespace offline_ai {

namespace {

std::string lang_code_to_funasr_name(const std::string& code) {
    if (code == "zh") return "中文";
    if (code == "en") return "英文";
    if (code == "ja") return "日文";
    if (code == "ko") return "韩文";
    if (code == "yue") return "粤语";
    if (code == "fr") return "法文";
    if (code == "de") return "德文";
    if (code == "es") return "西班牙文";
    if (code == "ru") return "俄文";
    if (code == "pt") return "葡萄牙文";
    if (code == "it") return "意大利文";
    if (code == "th") return "泰文";
    if (code == "vi") return "越南文";
    return "";
}

// Shared by the decoder and a model-free boundary/fault-injection test. The
// cursor advances only after a complete chunk succeeds. Never publish a cached
// prefix on partial success, even when a native failure changed its KV state.
constexpr int kMaxNewTokens = 192;
enum class PromptStage { Prefix, Audio, Suffix };

template <typename Token, typename Keep, typename Clear, typename Submit>
bool prefill_prompt(const std::vector<Token>& prefix, size_t audio, size_t suffix,
                    size_t context, size_t capacity, bool has_hotwords,
                    std::vector<Token>& cached, int32_t& position, std::string& error,
                    Keep keep_prefix, Clear clear_kv, Submit submit) {
    auto rollback = [&](const char* why) {
        cached.clear();
        clear_kv();
        position = 0;
        error = why;
        return false;
    };
    if (capacity == 0 || context == 0 || context > static_cast<size_t>(std::numeric_limits<int32_t>::max())) {
        return rollback("Invalid Fun-ASR context or batch capacity");
    }
    size_t remaining = context;
    for (const size_t need : {prefix.size(), audio, suffix, static_cast<size_t>(kMaxNewTokens)}) {
        if (need > remaining) {
            return rollback(has_hotwords ? "热词过长，请缩短热词后重试" : "Fun-ASR input exceeds context budget");
        }
        remaining -= need;
    }
    const bool reused = !cached.empty() && cached == prefix && keep_prefix(static_cast<int32_t>(prefix.size()));
    if (!reused) {
        cached.clear();
        clear_kv();
    }
    position = reused ? static_cast<int32_t>(prefix.size()) : 0;
    auto stage = [&](PromptStage kind, size_t count, size_t limit) {
        for (size_t offset = 0; offset < count;) {
            const size_t chunk = std::min(count - offset, limit);
            const bool logits = kind == PromptStage::Suffix && offset + chunk == count;
            if (!submit(kind, offset, chunk, position, logits)) return false;
            position += static_cast<int32_t>(chunk);
            offset += chunk;
        }
        return true;
    };
    if (!reused && !stage(PromptStage::Prefix, prefix.size(), capacity)) return rollback("Fun-ASR prefix prefill failed");
    if (!stage(PromptStage::Audio, audio, std::min(capacity, size_t{256}))) return rollback("Fun-ASR audio embedding prefill failed");
    if (!stage(PromptStage::Suffix, suffix, capacity)) return rollback("Fun-ASR suffix prefill failed");
    if (!reused) cached = prefix;
    return true;
}

}  // namespace

FunAsrEngine::~FunAsrEngine() {
    release();
}

void FunAsrEngine::release() {
    std::lock_guard<std::mutex> lock(mu_);
    ort_encoder_.release();
#ifdef ENABLE_LLAMA_CPP
    if (llm_ctx_) {
        llama_free(llm_ctx_);
        llm_ctx_ = nullptr;
    }
    if (llm_model_) {
        llama_model_free(llm_model_);
        llm_model_ = nullptr;
    }
    llm_vocab_ = nullptr;
    cached_prefix_tokens_.clear();
#endif
    encoder_backend_ = "none";
    llm_backend_ = "none";
}

bool FunAsrEngine::init(
    const std::string& encoder_onnx_path,
    const std::string& llm_gguf_path,
    int decode_threads,
    int prefill_threads,
    std::string& err
) {
    release();
    std::lock_guard<std::mutex> lock(mu_);
#ifndef ENABLE_LLAMA_CPP
    err = "llama.cpp disabled at build time";
    return false;
#else
    if (!file_exists(encoder_onnx_path)) {
        err = "Fun-ASR encoder ONNX not found: " + encoder_onnx_path;
        return false;
    }
    if (!file_exists(llm_gguf_path)) {
        err = "Fun-ASR Qwen3 GGUF not found: " + llm_gguf_path;
        return false;
    }

    const int dec_t = decode_threads > 0 ? decode_threads : 4;
    const int pf_t = prefill_threads > 0 ? prefill_threads : dec_t;

    if (!ort_encoder_.init(encoder_onnx_path, pf_t, err)) {
        return false;
    }
    encoder_backend_ = "ort-int8-async";

    ensure_llama_backend_init();
    llama_model_params mparams = llama_model_default_params();
    mparams.n_gpu_layers = 0;
    llm_model_ = llama_model_load_from_file(llm_gguf_path.c_str(), mparams);
    if (!llm_model_) {
        ort_encoder_.release();
        err = "Failed to load Fun-ASR GGUF: " + llm_gguf_path;
        return false;
    }

    llama_context_params cparams = llama_context_default_params();
    cparams.n_ctx = 1024;
    cparams.n_batch = 512;
    cparams.n_threads = dec_t;
    cparams.n_threads_batch = pf_t;
    cparams.flash_attn_type = LLAMA_FLASH_ATTN_TYPE_ENABLED;

    llm_ctx_ = llama_init_from_model(llm_model_, cparams);
    if (!llm_ctx_) {
        llama_model_free(llm_model_);
        llm_model_ = nullptr;
        ort_encoder_.release();
        err = "Failed to create Qwen3 llama_context";
        return false;
    }
    llm_vocab_ = llama_model_get_vocab(llm_model_);
    n_embd_ = llama_model_n_embd_inp(llm_model_);

#if defined(__aarch64__)
    llm_backend_ = "qwen3-kleidiai";
#elif defined(__x86_64__)
    llm_backend_ = "qwen3-avx2";
#else
    llm_backend_ = "qwen3-cpu";
#endif
    return true;
#endif
}

std::string FunAsrEngine::build_prefix_prompt(
    const std::string& locked_lang,
    const std::string& hotwords_csv,
    bool use_itn
) {
    std::string user_prompt;
    const std::string trimmed_hw = trim_ascii_ws(hotwords_csv);
    if (!trimmed_hw.empty()) {
        user_prompt += "请结合上下文信息，更加准确地完成语音转写任务。如果没有相关信息，我们会留空。\n\n\n**上下文信息：**\n\n\n热词列表：[";
        user_prompt += trimmed_hw;
        user_prompt += "]\n";
    }
    const std::string lang_name = lang_code_to_funasr_name(locked_lang);
    if (lang_name.empty()) {
        user_prompt += "语音转写";
    } else {
        user_prompt += "语音转写成" + lang_name;
    }
    if (!use_itn) {
        user_prompt += "，不进行文本规整";
    }
    user_prompt += "：";
    return "<|im_start|>system\nYou are a helpful assistant.<|im_end|>\n<|im_start|>user\n" + user_prompt;
}

FunAsrResult FunAsrEngine::recognize(
    const float* samples,
    size_t count,
    const std::string& locked_lang,
    const std::string& hotwords_csv,
    bool use_itn,
    const std::function<void(const std::string&)>& on_token
) {
    FunAsrResult res;
#ifndef ENABLE_LLAMA_CPP
    res.error = "llama.cpp disabled";
    return res;
#else
    std::lock_guard<std::mutex> lock(mu_);
    if (!llm_ctx_ || !llm_vocab_) {
        res.error = "Fun-ASR not initialized";
        return res;
    }
    res.backend = encoder_backend_ + " + " + llm_backend_;
    const auto t_start = std::chrono::steady_clock::now();

    // Stage A (outside llama_exec_mu): DSP + ORT INT8 Encoder
    std::vector<float> clean = preprocess_utterance_audio(samples, count);
    if (clean.size() < 400) {
        return res;
    }

    int raw_frames = 0;
    std::vector<float> fbank = fbank_.compute(clean.data(), clean.size(), raw_frames);
    int lfr_frames = 0;
    std::vector<float> lfr = KaldiFbankExtractor::apply_lfr(fbank, raw_frames, 80, 7, 6, lfr_frames);
    if (lfr_frames <= 0) {
        res.error = "Audio too short for LFR";
        return res;
    }
    const int t_valid = std::max(1, std::min(250, lfr_frames));

    std::vector<float> full_embd;
    int out_t = 0;
    int embd_dim = 1024;
    if (!ort_encoder_.run_encoder_adaptor(lfr.data(), t_valid, t_valid, full_embd, out_t, embd_dim, res.error)) {
        return res;
    }
    const int valid_out_t = std::min(t_valid, out_t);
    const size_t total_floats = static_cast<size_t>(valid_out_t) * static_cast<size_t>(embd_dim);
    if (valid_out_t <= 0 || embd_dim <= 0 || embd_dim != n_embd_ || full_embd.size() < total_floats) {
        res.error = "Audio embedding dim mismatch";
        return res;
    }
    const auto t_enc_end = std::chrono::steady_clock::now();
    res.encoder_ms = std::chrono::duration_cast<std::chrono::milliseconds>(t_enc_end - t_start).count();

    // Stage B (inside llama_exec_mu): Qwen3-0.6B decode with Prefix KV-Cache reuse
    const auto t_dec_start = std::chrono::steady_clock::now();
    {
        std::lock_guard<std::mutex> llm_lock(llama_exec_mu());

        auto tokenize_str = [&](const std::string& s) -> std::vector<llama_token> {
            if (s.size() > static_cast<size_t>(std::numeric_limits<int32_t>::max()) - 16) return {};
            std::vector<llama_token> toks(s.size() + 16);
            int32_t n = llama_tokenize(
                llm_vocab_, s.c_str(), static_cast<int32_t>(s.size()),
                toks.data(), static_cast<int32_t>(toks.size()), false, true
            );
            if (n < 0) {
                if (n == std::numeric_limits<int32_t>::min()) return {};
                toks.resize(static_cast<size_t>(-n));
                n = llama_tokenize(
                    llm_vocab_, s.c_str(), static_cast<int32_t>(s.size()),
                    toks.data(), static_cast<int32_t>(toks.size()), false, true
                );
            }
            if (n < 0) return {};
            toks.resize(static_cast<size_t>(n));
            return toks;
        };

        const std::vector<llama_token> prefix_toks = tokenize_str(build_prefix_prompt(locked_lang, hotwords_csv, use_itn));
        const std::vector<llama_token> suffix_toks = tokenize_str("<|im_end|>\n<|im_start|>assistant\n");
        if (prefix_toks.empty() || suffix_toks.empty()) {
            res.error = "Fun-ASR prompt tokenization failed";
            return res;
        }

        llama_memory_t mem = llama_get_memory(llm_ctx_);
        auto clear_kv = [&]() { if (mem != nullptr) llama_memory_clear(mem, true); };
        auto keep_prefix = [&](llama_pos length) { return mem && llama_memory_seq_rm(mem, 0, length, -1); };
        auto fail_decode = [&](const char* error) {
            clear_kv();
            cached_prefix_tokens_.clear();
            res.error = error;
        };
        std::unique_ptr<llama_batch_ext, decltype(&llama_batch_ext_free)> storage(
            llama_batch_ext_init(llm_ctx_), &llama_batch_ext_free);
        llama_batch_ext* batch = storage.get();
        if (!batch) {
            fail_decode("llama_batch_ext_init failed");
            return res;
        }

        auto submit = [&](PromptStage stage, size_t offset, size_t count, llama_pos position, bool logits) {
            llama_batch_ext_clear(batch);
            for (size_t i = 0; i < count; ++i) {
                const size_t n = offset + i;
                int32_t idx = -1;
                if (stage == PromptStage::Audio) {
                    llama_embd e{};
                    e.data = full_embd.data() + n * static_cast<size_t>(embd_dim);
                    e.n_rows = 1;
                    e.n_embd = static_cast<size_t>(embd_dim);
                    idx = llama_batch_ext_add_embd(batch, 0, e);
                } else {
                    idx = llama_batch_ext_add_token(batch, 0, stage == PromptStage::Prefix ? prefix_toks[n] : suffix_toks[n]);
                }
                const llama_pos p = position + static_cast<llama_pos>(i);
                if (idx < 0 || !llama_batch_ext_set_pos(batch, idx, &p)) return false;
                if (logits && i + 1 == count && !llama_batch_ext_set_output_logits(batch, idx, true)) return false;
            }
            return llama_process(llm_ctx_, LLAMA_PROCESS_TYPE_DECODE, batch) == 0;
        };
        llama_pos cur_pos = 0;
        if (!prefill_prompt(prefix_toks, static_cast<size_t>(valid_out_t), suffix_toks.size(), llama_n_ctx_seq(llm_ctx_),
                            llama_n_batch(llm_ctx_), !trim_ascii_ws(hotwords_csv).empty(), cached_prefix_tokens_,
                            cur_pos, res.error, keep_prefix, clear_kv, submit)) return res;

        std::unique_ptr<llama_sampler, decltype(&llama_sampler_free)> sampler(
            llama_sampler_chain_init(llama_sampler_chain_default_params()), &llama_sampler_free);
        llama_sampler* greedy = sampler ? llama_sampler_init_greedy() : nullptr;
        if (!greedy) {
            fail_decode("Fun-ASR sampler init failed");
            return res;
        }
        llama_sampler_chain_add(sampler.get(), greedy);

        std::string output;
        std::string pending_utf8;
        int n_gen = 0;

        for (int step = 0; step < kMaxNewTokens; ++step) {
            llama_token tok = llama_sampler_sample(sampler.get(), llm_ctx_, -1);
            if (llama_vocab_is_eog(llm_vocab_, tok)) break;
            char piece[256];
            const int32_t n = llama_token_to_piece(llm_vocab_, tok, piece, sizeof(piece), 0, true);
            if (n > 0) {
                output.append(piece, static_cast<size_t>(n));
                if (on_token) {
                    pending_utf8.append(piece, static_cast<size_t>(n));
                    std::string chunk = take_valid_utf8_prefix(pending_utf8);
                    if (!chunk.empty()) on_token(chunk);
                }
            }
            n_gen++;
            if (step + 1 >= kMaxNewTokens) break;

            llama_batch_ext_clear(batch);
            const int32_t idx = llama_batch_ext_add_token(batch, 0, tok);
            if (idx < 0 || !llama_batch_ext_set_pos(batch, idx, &cur_pos) ||
                !llama_batch_ext_set_output_logits(batch, idx, true) ||
                llama_process(llm_ctx_, LLAMA_PROCESS_TYPE_DECODE, batch) != 0) {
                fail_decode("Fun-ASR decode step failed");
                return res;
            }
            ++cur_pos;
        }

        res.text = strip_think_block(output);
        res.gen_tokens = n_gen;
    }

    const auto t_end = std::chrono::steady_clock::now();
    res.decode_ms = std::chrono::duration_cast<std::chrono::milliseconds>(t_end - t_dec_start).count();
    res.latency_ms = std::chrono::duration_cast<std::chrono::milliseconds>(t_end - t_start).count();
    return res;
#endif
}

}  // namespace offline_ai
