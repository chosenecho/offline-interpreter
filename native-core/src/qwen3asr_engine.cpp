#include "offline_ai/qwen3asr_engine.h"
#include "offline_ai/platform_hooks.h"

#include <algorithm>
#include <cctype>
#include <chrono>
#include <limits>
#include <memory>

namespace offline_ai {

namespace {

constexpr int kMaxNewTokens = 192;
constexpr int kStreamStepMaxTokens = 64;
constexpr size_t kMaxStreamPcmSamples = 480000;  // 30.0 s @ 16 kHz

std::string normalize_lang_title(const std::string& s) {
    std::string trimmed = trim_ascii_ws(s);
    if (trimmed.empty()) return "";
    std::string out = trimmed;
    out[0] = static_cast<char>(std::toupper(static_cast<unsigned char>(out[0])));
    for (size_t i = 1; i < out.size(); ++i) {
        out[i] = static_cast<char>(std::tolower(static_cast<unsigned char>(out[i])));
    }
    return out;
}

std::string to_lower_ascii(std::string s) {
    for (char& ch : s) {
        ch = static_cast<char>(std::tolower(static_cast<unsigned char>(ch)));
    }
    return s;
}

// Slice [start_frame, end_frame) out of [128, total_frames] row-major buffer into contiguous [128, block_frames].
std::vector<float> slice_mel_columns(const float* full_mel, int total_frames, int start_frame, int end_frame) {
    const int block_frames = end_frame - start_frame;
    std::vector<float> block(128u * static_cast<size_t>(block_frames), 0.0f);
    for (int m = 0; m < 128; ++m) {
        const float* src = full_mel + static_cast<size_t>(m) * static_cast<size_t>(total_frames) +
                           static_cast<size_t>(start_frame);
        float* dst = block.data() + static_cast<size_t>(m) * static_cast<size_t>(block_frames);
        std::memcpy(dst, src, static_cast<size_t>(block_frames) * sizeof(float));
    }
    return block;
}

// Slice [start_frame, end_frame) (len <= 200) into zero-padded contiguous [128, 200] for Kirin NPU static 2s OMC.
std::vector<float> slice_and_pad_mel_200(const float* full_mel, int total_frames, int start_frame, int end_frame) {
    constexpr int kBucketFrames = 200;
    const int block_frames = std::min(kBucketFrames, std::max(0, end_frame - start_frame));
    std::vector<float> padded(128u * static_cast<size_t>(kBucketFrames), 0.0f);
    for (int m = 0; m < 128; ++m) {
        const float* src = full_mel + static_cast<size_t>(m) * static_cast<size_t>(total_frames) +
                           static_cast<size_t>(start_frame);
        float* dst = padded.data() + static_cast<size_t>(m) * static_cast<size_t>(kBucketFrames);
        std::memcpy(dst, src, static_cast<size_t>(block_frames) * sizeof(float));
    }
    return padded;
}

int qwen3_feat_extract_output_length(int mel_len) {
    if (mel_len <= 0) return 0;
    const int full = mel_len / 100;
    const int rem = mel_len % 100;
    if (rem == 0) return full * 13;
    const int f1 = (rem + 1) / 2;
    const int f2 = (f1 + 1) / 2;
    const int f3 = (f2 + 1) / 2;
    return full * 13 + f3;
}

}  // namespace

std::string Qwen3AsrEngine::lang_code_to_qwen3_name(const std::string& code) {
    const std::string c = to_lower_ascii(trim_ascii_ws(code));
    if (c.empty() || c == "auto" || c == "und") return "";
    if (c == "zh") return "Chinese";
    if (c == "en") return "English";
    if (c == "yue") return "Cantonese";
    if (c == "ja") return "Japanese";
    if (c == "ko") return "Korean";
    if (c == "fr") return "French";
    if (c == "de") return "German";
    if (c == "es") return "Spanish";
    if (c == "pt") return "Portuguese";
    if (c == "it") return "Italian";
    if (c == "ru") return "Russian";
    if (c == "th") return "Thai";
    if (c == "vi") return "Vietnamese";
    if (c == "ar") return "Arabic";
    if (c == "id") return "Indonesian";
    if (c == "tr") return "Turkish";
    if (c == "hi") return "Hindi";
    if (c == "ms") return "Malay";
    if (c == "nl") return "Dutch";
    if (c == "sv") return "Swedish";
    if (c == "da") return "Danish";
    if (c == "fi") return "Finnish";
    if (c == "pl") return "Polish";
    if (c == "cs") return "Czech";
    if (c == "fil") return "Filipino";
    if (c == "fa") return "Persian";
    if (c == "el") return "Greek";
    if (c == "ro") return "Romanian";
    if (c == "hu") return "Hungarian";
    if (c == "mk") return "Macedonian";
    return normalize_lang_title(c);
}

void Qwen3AsrEngine::parse_asr_output(
    const std::string& raw,
    const std::string& forced_lang_name,
    std::string& out_lang,
    std::string& out_text
) {
    out_lang.clear();
    out_text.clear();
    std::string s = trim_ascii_ws(strip_think_block(raw));
    if (s.empty()) return;

    if (!forced_lang_name.empty()) {
        out_lang = forced_lang_name;
        out_text = s;
        return;
    }

    const std::string tag = "<asr_text>";
    const size_t pos = s.find(tag);
    if (pos == std::string::npos) {
        out_text = s;
        return;
    }

    const std::string meta = s.substr(0, pos);
    const std::string text_part = trim_ascii_ws(s.substr(pos + tag.size()));
    const std::string meta_low = to_lower_ascii(meta);
    if (meta_low.find("language none") != std::string::npos) {
        out_text = text_part;
        return;
    }

    const std::string prefix = "language ";
    const size_t lpos = meta_low.find(prefix);
    if (lpos != std::string::npos) {
        size_t line_end = meta.find_first_of("\r\n", lpos + prefix.size());
        std::string val = (line_end == std::string::npos)
            ? meta.substr(lpos + prefix.size())
            : meta.substr(lpos + prefix.size(), line_end - (lpos + prefix.size()));
        out_lang = normalize_lang_title(val);
    }
    out_text = text_part;
}

Qwen3AsrEngine::~Qwen3AsrEngine() {
    release();
}

void Qwen3AsrEngine::set_threads(int decode_threads, int prefill_threads) {
    std::lock_guard<std::mutex> lock(mu_);
#ifdef ENABLE_LLAMA_CPP
    if (llm_ctx_) {
        const int dec_t = std::max(1, std::min(8, decode_threads));
        const int pf_t = std::max(1, std::min(8, prefill_threads));
        llama_set_n_threads(llm_ctx_, dec_t, pf_t);
    }
#else
    (void)decode_threads;
    (void)prefill_threads;
#endif
}

void Qwen3AsrEngine::release() {
    std::lock_guard<std::mutex> lock(mu_);
    if (npu_encoder_) {
        npu_encoder_->release();
        npu_encoder_.reset();
    }
    use_npu_encoder_ = false;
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
    tok_im_end_ = LLAMA_TOKEN_NULL;
    tok_endoftext_ = LLAMA_TOKEN_NULL;
    cached_prefix_tokens_.clear();
    stream_ = StreamSession{};
#endif
    encoder_backend_ = "none";
    llm_backend_ = "none";
}

bool Qwen3AsrEngine::init(
    const std::string& encoder_onnx_path,
    const std::string& llm_gguf_path,
    int decode_threads,
    int prefill_threads,
    std::string& err,
    const std::string& encoder_omc_path,
    const std::string& encoder_cache_dir
) {
    release();
    std::lock_guard<std::mutex> lock(mu_);
#ifndef ENABLE_LLAMA_CPP
    (void)encoder_onnx_path;
    (void)llm_gguf_path;
    (void)decode_threads;
    (void)prefill_threads;
    (void)encoder_omc_path;
    (void)encoder_cache_dir;
    err = "llama.cpp disabled at build time";
    return false;
#else
    if (!file_exists(llm_gguf_path)) {
        err = "Qwen3-ASR GGUF not found: " + llm_gguf_path;
        return false;
    }

    const int dec_t = decode_threads > 0 ? decode_threads : 4;
    const int pf_t = prefill_threads > 0 ? prefill_threads : dec_t;

    // Prefer Kirin 9030 NPU (.omc) static 2s AudioEncoder when present; fall back cleanly to ORT INT8 CPU.
    std::string npu_err;
    if (!encoder_omc_path.empty() && file_exists(encoder_omc_path)) {
        auto runner = NpuBackendRegistry::instance().create_runner();
        if (runner) {
            if (!encoder_cache_dir.empty()) {
                ensure_dir_exists(encoder_cache_dir);
            }
            if (runner->init_omc(encoder_omc_path, encoder_cache_dir, 3 /* PERFORMANCE_HIGH */, false, npu_err)) {
                use_npu_encoder_ = true;
                encoder_backend_ = "qwen3-npu-omc (" + runner->device_name() + ")";
                npu_encoder_ = std::move(runner);
            }
        }
    }

    if (!use_npu_encoder_) {
        if (!file_exists(encoder_onnx_path)) {
            err = npu_err.empty()
                ? ("Qwen3-ASR encoder ONNX not found: " + encoder_onnx_path)
                : ("Qwen3-ASR NPU OMC init failed (" + npu_err + ") and ONNX fallback missing: " + encoder_onnx_path);
            return false;
        }
        if (!ort_encoder_.init(encoder_onnx_path, pf_t, err, /*allow_spinning=*/false)) {
            return false;
        }
        encoder_backend_ = "qwen3-ort-int8";
    }

    ensure_llama_backend_init();
    llama_model_params mparams = llama_model_default_params();
    mparams.n_gpu_layers = 0;
    mparams.load_mode = LLAMA_LOAD_MODE_NONE;
    llm_model_ = llama_model_load_from_file(llm_gguf_path.c_str(), mparams);
    if (!llm_model_) {
        if (npu_encoder_) { npu_encoder_->release(); npu_encoder_.reset(); }
        use_npu_encoder_ = false;
        ort_encoder_.release();
        err = "Failed to load Qwen3-ASR GGUF: " + llm_gguf_path;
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
        if (npu_encoder_) { npu_encoder_->release(); npu_encoder_.reset(); }
        use_npu_encoder_ = false;
        ort_encoder_.release();
        err = "Failed to create Qwen3-ASR llama_context";
        return false;
    }
    llm_vocab_ = llama_model_get_vocab(llm_model_);
    n_embd_ = llama_model_n_embd_inp(llm_model_);
    const auto im_end_toks = tokenize_str("<|im_end|>");
    tok_im_end_ = (im_end_toks.size() == 1) ? im_end_toks[0] : LLAMA_TOKEN_NULL;
    const auto eot_toks = tokenize_str("<|endoftext|>");
    tok_endoftext_ = (eot_toks.size() == 1) ? eot_toks[0] : LLAMA_TOKEN_NULL;

#if defined(__aarch64__)
    llm_backend_ = "qwen3-asr-kleidiai";
#elif defined(__x86_64__)
    llm_backend_ = "qwen3-asr-avx2";
#else
    llm_backend_ = "qwen3-asr-cpu";
#endif
    return true;
#endif
}

#ifdef ENABLE_LLAMA_CPP

std::vector<llama_token> Qwen3AsrEngine::tokenize_str(const std::string& s) const {
    if (!llm_vocab_ || s.empty()) return {};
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
}

bool Qwen3AsrEngine::is_asr_eog(llama_token tok) const {
    if (tok < 0 || !llm_vocab_) return true;
    if ((tok_im_end_ != LLAMA_TOKEN_NULL && tok == tok_im_end_) ||
        (tok_endoftext_ != LLAMA_TOKEN_NULL && tok == tok_endoftext_)) {
        return true;
    }
    // Qwen3-ASR GGUF omits tokenizer.ggml.eos_token_id because HF config has eos_token_id=null;
    // llama.cpp then defaults BPE special_eos_id=11 (ASCII ',' in Qwen3 vocab!). Never stop on
    // normal text tokens — only stop on actual control/EOG tokens.
    return llama_vocab_is_eog(llm_vocab_, tok) && llama_vocab_is_control(llm_vocab_, tok);
}

bool Qwen3AsrEngine::encode_mel_block(
    const float* full_mel,
    int total_frames,
    int start_frame,
    int end_frame,
    std::vector<float>& out_embd,
    int& out_tokens,
    std::string& err
) const {
    if (!full_mel || end_frame <= start_frame || end_frame > total_frames) {
        err = "Invalid Mel block range";
        return false;
    }
    if (use_npu_encoder_) {
        ScopedTrace tr("AsrEncNpu");
        constexpr int kNpuBucketFrames = 200;
        out_embd.clear();
        out_tokens = 0;
        for (int pos = start_frame; pos < end_frame; pos += kNpuBucketFrames) {
            const int chunk_end = std::min(end_frame, pos + kNpuBucketFrames);
            const int chunk_len = chunk_end - pos;
            const int valid_toks = qwen3_feat_extract_output_length(chunk_len);
            if (valid_toks <= 0 || valid_toks > 26) {
                err = "Invalid Qwen3-ASR NPU chunk token length";
                return false;
            }
            const std::vector<float> mel_200 = slice_and_pad_mel_200(full_mel, total_frames, pos, chunk_end);
            float attn_mask[26];
            for (int i = 0; i < 26; ++i) {
                attn_mask[i] = (i < valid_toks) ? 0.0f : -10000.0f;
            }
            std::vector<float> chunk_embd;
            if (!npu_encoder_ || !npu_encoder_->run_qwen3_encoder_2s(mel_200.data(), attn_mask, valid_toks, chunk_embd, err)) {
                return false;
            }
            out_embd.insert(out_embd.end(), chunk_embd.begin(), chunk_embd.end());
            out_tokens += valid_toks;
        }
        if (out_tokens <= 0 || static_cast<int>(out_embd.size()) != out_tokens * n_embd_) {
            err = "Qwen3-ASR NPU audio embedding dim mismatch";
            return false;
        }
        return true;
    }
    ScopedTrace tr("AsrEncCpu");
    int embd_dim = 0;
    if (start_frame == 0 && end_frame == total_frames) {
        if (!ort_encoder_.run_qwen3_encoder(full_mel, total_frames, out_embd, out_tokens, embd_dim, err)) {
            return false;
        }
    } else {
        std::vector<float> sub = slice_mel_columns(full_mel, total_frames, start_frame, end_frame);
        if (!ort_encoder_.run_qwen3_encoder(sub.data(), end_frame - start_frame, out_embd, out_tokens, embd_dim, err)) {
            return false;
        }
    }
    if (out_tokens <= 0 || embd_dim != n_embd_) {
        err = "Qwen3-ASR audio embedding dim mismatch";
        return false;
    }
    return true;
}

#endif  // ENABLE_LLAMA_CPP

Qwen3AsrResult Qwen3AsrEngine::recognize(
    const float* samples,
    size_t count,
    const std::string& locked_lang,
    const std::string& context,
    const std::function<void(const std::string&)>& on_token
) {
    Qwen3AsrResult res;
#ifndef ENABLE_LLAMA_CPP
    res.error = "llama.cpp disabled";
    return res;
#else
    std::lock_guard<std::mutex> lock(mu_);
    if (!llm_ctx_ || !llm_vocab_) {
        res.error = "Qwen3-ASR not initialized";
        return res;
    }
    res.backend = encoder_backend_ + " + " + llm_backend_;
    if (!samples || count < 400) {
        return res;
    }
    const auto t_start = std::chrono::steady_clock::now();

    // 1. 80 Hz HPF + target RMS AGC (critical for low-gain built-in phone mic) -> Whisper 128-bin Mel
    std::vector<float> clean_pcm = preprocess_utterance_audio(samples, count, 0.08f, 0.5f, 8.0f);
    int mel_frames = 0;
    std::vector<float> mel = mel_extractor_.compute(clean_pcm.data(), clean_pcm.size(), mel_frames);
    if (mel_frames <= 0) {
        res.error = "Audio too short for Whisper Mel";
        return res;
    }
    // Cap at 30s (3000 frames -> ~390 audio tokens) for n_ctx=1024 safety
    const int valid_frames = std::min(mel_frames, 3000);
    std::vector<float> all_embd;
    int total_audio_tokens = 0;
    for (int f = 0; f < valid_frames; f += kEncoderWindowFrames) {
        const int f_end = std::min(valid_frames, f + kEncoderWindowFrames);
        std::vector<float> blk_embd;
        int blk_tokens = 0;
        if (!encode_mel_block(mel.data(), mel_frames, f, f_end, blk_embd, blk_tokens, res.error)) {
            return res;
        }
        all_embd.insert(all_embd.end(), blk_embd.begin(), blk_embd.end());
        total_audio_tokens += blk_tokens;
    }
    const auto t_enc_end = std::chrono::steady_clock::now();
    res.encoder_ms = std::chrono::duration_cast<std::chrono::milliseconds>(t_enc_end - t_start).count();

    // 2. Decode inside shared llama_exec_mu
    stream_.kv_prefix_ready = false;
    stream_.kv_committed_blocks = 0;
    stream_.kv_cached_tokens = 0;
    const std::string forced_lang = lang_code_to_qwen3_name(locked_lang);
    const std::string sys_ctx = trim_ascii_ws(context);
    const std::string prefix_str =
        "<|im_start|>system\n" + sys_ctx + "<|im_end|>\n<|im_start|>user\n<|audio_start|>";
    std::string suffix_str = "<|audio_end|><|im_end|>\n<|im_start|>assistant\n";
    if (!forced_lang.empty()) {
        suffix_str += "language " + forced_lang + "<asr_text>";
    }

    {
        AsrExecLockGuard llm_lock;
        const auto t_dec_start = std::chrono::steady_clock::now();

        const std::vector<llama_token> prefix_toks = tokenize_str(prefix_str);
        const std::vector<llama_token> suffix_toks = tokenize_str(suffix_str);
        if (prefix_toks.empty() || suffix_toks.empty()) {
            res.error = "Qwen3-ASR prompt tokenization failed";
            return res;
        }
        const size_t total_prompt = prefix_toks.size() + static_cast<size_t>(total_audio_tokens) + suffix_toks.size();
        const size_t n_ctx = static_cast<size_t>(llama_n_ctx_seq(llm_ctx_));
        if (total_prompt + static_cast<size_t>(kMaxNewTokens) > n_ctx) {
            res.error = !sys_ctx.empty() ? "热词过长，请缩短热词后重试" : "Qwen3-ASR input exceeds context budget";
            return res;
        }

        llama_memory_t mem = llama_get_memory(llm_ctx_);
        auto reset_kv = [&]() {
            if (mem != nullptr) llama_memory_clear(mem, true);
            cached_prefix_tokens_.clear();
        };

        std::unique_ptr<llama_batch_ext, decltype(&llama_batch_ext_free)> storage(
            llama_batch_ext_init(llm_ctx_), &llama_batch_ext_free);
        llama_batch_ext* batch = storage.get();
        if (!batch) {
            reset_kv();
            res.error = "llama_batch_ext_init failed";
            return res;
        }

        const size_t cap = static_cast<size_t>(llama_n_batch(llm_ctx_));
        const bool reused_prefix =
            !cached_prefix_tokens_.empty() &&
            cached_prefix_tokens_ == prefix_toks &&
            mem != nullptr &&
            llama_memory_seq_rm(mem, 0, static_cast<llama_pos>(prefix_toks.size()), -1);
        if (!reused_prefix) {
            reset_kv();
        }
        llama_pos cur_pos = reused_prefix ? static_cast<llama_pos>(prefix_toks.size()) : 0;

        auto submit_tokens = [&](const std::vector<llama_token>& toks, bool logits_on_last) -> bool {
            for (size_t off = 0; off < toks.size();) {
                const size_t chunk = std::min(toks.size() - off, cap);
                llama_batch_ext_clear(batch);
                for (size_t i = 0; i < chunk; ++i) {
                    const int32_t idx = llama_batch_ext_add_token(batch, 0, toks[off + i]);
                    const llama_pos p = cur_pos + static_cast<llama_pos>(i);
                    if (idx < 0 || !llama_batch_ext_set_pos(batch, idx, &p)) return false;
                    if (logits_on_last && off + chunk == toks.size() && i + 1 == chunk) {
                        if (!llama_batch_ext_set_output_logits(batch, idx, true)) return false;
                    }
                }
                if (llama_process(llm_ctx_, LLAMA_PROCESS_TYPE_DECODE, batch) != 0) return false;
                cur_pos += static_cast<llama_pos>(chunk);
                off += chunk;
            }
            return true;
        };

        auto submit_embds = [&](const float* embd_ptr, size_t n_rows) -> bool {
            const size_t limit = std::min(cap, size_t{256});
            for (size_t off = 0; off < n_rows;) {
                const size_t chunk = std::min(n_rows - off, limit);
                llama_batch_ext_clear(batch);
                for (size_t i = 0; i < chunk; ++i) {
                    llama_embd e{};
                    e.data = const_cast<float*>(embd_ptr) + (off + i) * static_cast<size_t>(n_embd_);
                    e.n_rows = 1;
                    e.n_embd = static_cast<size_t>(n_embd_);
                    const int32_t idx = llama_batch_ext_add_embd(batch, 0, e);
                    const llama_pos p = cur_pos + static_cast<llama_pos>(i);
                    if (idx < 0 || !llama_batch_ext_set_pos(batch, idx, &p)) return false;
                }
                if (llama_process(llm_ctx_, LLAMA_PROCESS_TYPE_DECODE, batch) != 0) return false;
                cur_pos += static_cast<llama_pos>(chunk);
                off += chunk;
            }
            return true;
        };

        if ((!reused_prefix && !submit_tokens(prefix_toks, false)) ||
            !submit_embds(all_embd.data(), static_cast<size_t>(total_audio_tokens)) ||
            !submit_tokens(suffix_toks, true)) {
            reset_kv();
            res.error = "Qwen3-ASR prompt prefill failed";
            return res;
        }
        if (!reused_prefix) {
            cached_prefix_tokens_ = prefix_toks;
        }
        const auto t_pf_end = std::chrono::steady_clock::now();
        res.prefill_ms = std::chrono::duration_cast<std::chrono::milliseconds>(t_pf_end - t_dec_start).count();

        std::unique_ptr<llama_sampler, decltype(&llama_sampler_free)> sampler(
            llama_sampler_chain_init(llama_sampler_chain_default_params()), &llama_sampler_free);
        llama_sampler* greedy = sampler ? llama_sampler_init_greedy() : nullptr;
        if (!greedy) {
            reset_kv();
            res.error = "Qwen3-ASR sampler init failed";
            return res;
        }
        llama_sampler_chain_add(sampler.get(), greedy);

        std::string output;
        std::string pending_utf8;
        bool text_tag_seen = !forced_lang.empty();
        size_t emitted_len = 0;
        int n_gen = 0;
        for (int step = 0; step < kMaxNewTokens; ++step) {
            llama_token tok = llama_sampler_sample(sampler.get(), llm_ctx_, -1);
            if (is_asr_eog(tok)) break;
            char piece[256];
            const int32_t n = llama_token_to_piece(llm_vocab_, tok, piece, sizeof(piece), 0, true);
            if (n > 0) {
                output.append(piece, static_cast<size_t>(n));
                if (on_token) {
                    if (!text_tag_seen) {
                        const std::string tag = "<asr_text>";
                        const size_t tpos = output.find(tag);
                        if (tpos != std::string::npos) {
                            text_tag_seen = true;
                            size_t start = tpos + tag.size();
                            while (start < output.size() &&
                                   (output[start] == ' ' || output[start] == '\t' ||
                                    output[start] == '\r' || output[start] == '\n')) {
                                ++start;
                            }
                            emitted_len = start;
                        }
                    }
                    if (text_tag_seen && output.size() > emitted_len) {
                        pending_utf8.append(output.data() + emitted_len, output.size() - emitted_len);
                        emitted_len = output.size();
                        std::string chunk = take_valid_utf8_prefix(pending_utf8);
                        if (!chunk.empty()) on_token(chunk);
                    }
                }
            }
            n_gen++;
            if (step + 1 >= kMaxNewTokens) break;

            llama_batch_ext_clear(batch);
            const int32_t idx = llama_batch_ext_add_token(batch, 0, tok);
            if (idx < 0 || !llama_batch_ext_set_pos(batch, idx, &cur_pos) ||
                !llama_batch_ext_set_output_logits(batch, idx, true) ||
                llama_process(llm_ctx_, LLAMA_PROCESS_TYPE_DECODE, batch) != 0) {
                reset_kv();
                res.error = "Qwen3-ASR decode step failed";
                return res;
            }
            ++cur_pos;
        }

        res.raw_output = output;
        parse_asr_output(output, forced_lang, res.language, res.text);
        res.gen_tokens = n_gen;
        res.decode_ms = std::chrono::duration_cast<std::chrono::milliseconds>(
            std::chrono::steady_clock::now() - t_pf_end
        ).count();
    }

    res.latency_ms = std::chrono::duration_cast<std::chrono::milliseconds>(
        std::chrono::steady_clock::now() - t_start
    ).count();
    return res;
#endif
}

int64_t Qwen3AsrEngine::stream_begin(
    const std::string& locked_lang,
    const std::string& context,
    int unfixed_chunk_num,
    int unfixed_token_num
) {
#ifndef ENABLE_LLAMA_CPP
    (void)locked_lang;
    (void)context;
    (void)unfixed_chunk_num;
    (void)unfixed_token_num;
    return 0;
#else
    std::lock_guard<std::mutex> lock(mu_);
    if (!llm_ctx_ || !llm_vocab_) {
        return 0;
    }
    StreamSession next;
    next.active = true;
    next.stream_id = ++next_stream_id_;
    next.locked_lang = locked_lang;
    next.forced_lang = lang_code_to_qwen3_name(locked_lang);
    next.context = trim_ascii_ws(context);
    next.unfixed_chunk_num = std::max(0, unfixed_chunk_num);
    next.unfixed_token_num = std::max(0, unfixed_token_num);

    const std::string prefix_str =
        "<|im_start|>system\n" + next.context + "<|im_end|>\n<|im_start|>user\n<|audio_start|>";
    std::string suffix_str = "<|audio_end|><|im_end|>\n<|im_start|>assistant\n";
    if (!next.forced_lang.empty()) {
        suffix_str += "language " + next.forced_lang + "<asr_text>";
    }
    next.prefix_toks = tokenize_str(prefix_str);
    next.suffix_toks = tokenize_str(suffix_str);
    if (next.prefix_toks.empty() || next.suffix_toks.empty()) {
        return 0;
    }

    if (!cached_prefix_tokens_.empty() && cached_prefix_tokens_ == next.prefix_toks) {
        next.kv_prefix_ready = true;
        next.kv_cached_tokens = static_cast<int>(next.prefix_toks.size());
    }
    stream_ = std::move(next);
    return stream_.stream_id;
#endif
}

bool Qwen3AsrEngine::stream_commit_prefix(int64_t stream_id, const std::string& committed_text) {
#ifndef ENABLE_LLAMA_CPP
    (void)stream_id;
    (void)committed_text;
    return false;
#else
    std::lock_guard<std::mutex> lock(mu_);
    if (!llm_ctx_ || !llm_vocab_ || !stream_.active || stream_.stream_id != stream_id) {
        return false;
    }
    const std::string clean = trim_ascii_ws(committed_text);
    if (clean.empty()) {
        return false;
    }
    std::string full_raw;
    if (!stream_.forced_lang.empty()) {
        size_t ws_len = 0;
        while (ws_len < stream_.raw_accum.size() &&
               (stream_.raw_accum[ws_len] == ' ' || stream_.raw_accum[ws_len] == '\t')) {
            ++ws_len;
        }
        full_raw = stream_.raw_accum.substr(0, ws_len) + clean;
    } else {
        const std::string tag = "<asr_text>";
        const size_t pos = stream_.raw_accum.find(tag);
        if (pos != std::string::npos) {
            const size_t after = pos + tag.size();
            size_t ws_end = after;
            while (ws_end < stream_.raw_accum.size() &&
                   (stream_.raw_accum[ws_end] == ' ' || stream_.raw_accum[ws_end] == '\t')) {
                ++ws_end;
            }
            full_raw = stream_.raw_accum.substr(0, ws_end) + clean;
        } else if (!stream_.last_lang.empty()) {
            full_raw = "language " + stream_.last_lang + tag + clean;
        } else {
            return false;
        }
    }
    std::vector<llama_token> toks = tokenize_str(full_raw);
    if (toks.empty()) {
        return false;
    }
    // Monotonic lock: never shorten an already-committed prefix
    if (full_raw.size() >= stream_.committed_raw_prefix.size()) {
        stream_.committed_raw_prefix = std::move(full_raw);
        stream_.committed_toks = std::move(toks);
    }
    return true;
#endif
}

void Qwen3AsrEngine::stream_reset(int64_t stream_id) {
#ifndef ENABLE_LLAMA_CPP
    (void)stream_id;
#else
    std::lock_guard<std::mutex> lock(mu_);
    if (stream_id == 0 || stream_.stream_id == stream_id) {
        stream_ = StreamSession{};
    }
#endif
}

Qwen3StreamStepStats Qwen3AsrEngine::stream_step(
    int64_t stream_id,
    const float* new_samples,
    size_t new_count,
    bool is_final,
    const std::function<void(const std::string&, const std::string&)>& on_partial
) {
    Qwen3StreamStepStats st;
    st.stream_id = stream_id;
#ifndef ENABLE_LLAMA_CPP
    (void)new_samples;
    (void)new_count;
    (void)is_final;
    (void)on_partial;
    st.error = "llama.cpp disabled";
    return st;
#else
    std::lock_guard<std::mutex> lock(mu_);
    st.backend = encoder_backend_ + " + " + llm_backend_;
    if (!llm_ctx_ || !llm_vocab_) {
        st.error = "Qwen3-ASR not initialized";
        return st;
    }
    if (!stream_.active || stream_.stream_id != stream_id) {
        st.error = "Stale or inactive Qwen3-ASR stream";
        return st;
    }

    const auto t_step_start = std::chrono::steady_clock::now();
    if (new_samples && new_count > 0 && stream_.pcm.size() < kMaxStreamPcmSamples) {
        const size_t can_take = std::min(new_count, kMaxStreamPcmSamples - stream_.pcm.size());
        std::vector<float> delta(new_samples, new_samples + can_take);
        stream_.hpf.process_inplace(delta.data(), delta.size());
        if (!stream_.agc_locked) {
            constexpr size_t kWin = 320;
            double active_e = 0.0;
            size_t active_n = 0;
            double total_e = 0.0;
            for (size_t off = 0; off < delta.size(); off += kWin) {
                const size_t n = std::min(kWin, delta.size() - off);
                double e = 0.0;
                for (size_t i = 0; i < n; ++i) {
                    const double v = static_cast<double>(delta[off + i]);
                    e += v * v;
                }
                total_e += e;
                if (std::sqrt(e / static_cast<double>(n)) >= 0.004) {
                    active_e += e;
                    active_n += n;
                }
            }
            const double rms = (active_n >= kWin)
                ? std::sqrt(active_e / static_cast<double>(active_n))
                : std::sqrt(total_e / std::max<size_t>(1, delta.size()));
            if (rms >= 1e-4) {
                float g = static_cast<float>(0.08 / rms);
                stream_.agc_gain = std::max(0.5f, std::min(6.0f, g));
            }
            // Only lock streaming AGC after observing >= 0.30s of real active speech (never lock on leading breath/silence)
            if (active_n >= 4800 && stream_.pcm.size() + delta.size() >= 16000) {
                stream_.agc_locked = true;
            }
        }
        constexpr float kKnee = 0.85f;
        constexpr float kHeadroom = 1.0f - kKnee;
        for (float& s : delta) {
            float v = s * stream_.agc_gain;
            const float av = std::fabs(v);
            if (av > kKnee) {
                const float limited = kKnee + kHeadroom * std::tanh((av - kKnee) / kHeadroom);
                v = (v >= 0.0f) ? limited : -limited;
            }
            s = v;
        }
        stream_.pcm.insert(stream_.pcm.end(), delta.begin(), delta.end());
    }

    st.step_index = stream_.step_count;
    st.audio_sec = static_cast<double>(stream_.pcm.size()) / 16000.0;
    if (stream_.pcm.size() < 400) {
        if (is_final) {
            stream_ = StreamSession{};
        }
        return st;
    }

    // 1. Incremental Whisper 128-bin Mel + 8s block-cached ORT INT8 encoding OUTSIDE llama_exec_mu
    int mel_frames = 0;
    std::vector<float> mel = mel_extractor_.compute_incremental(
        stream_.pcm.data(),
        stream_.pcm.size(),
        stream_.raw_log_mel,
        stream_.raw_mel_frames,
        mel_frames
    );
    if (mel_frames <= 0) {
        if (is_final) {
            stream_ = StreamSession{};
        }
        return st;
    }
    const int valid_frames = std::min(mel_frames, 3000);
    st.mel_frames = valid_frames;

    const int num_full_blocks = valid_frames / kStreamEncoderWindowFrames;
    const int prev_full_blocks = static_cast<int>(stream_.completed_blocks.size());
    int cached_audio_tokens = 0;
    for (const auto& b : stream_.completed_blocks) {
        cached_audio_tokens += b.n_tokens;
    }
    for (int b = prev_full_blocks; b < num_full_blocks; ++b) {
        CachedEncBlock blk;
        blk.start_frame = b * kStreamEncoderWindowFrames;
        blk.end_frame = (b + 1) * kStreamEncoderWindowFrames;
        if (!encode_mel_block(mel.data(), mel_frames, blk.start_frame, blk.end_frame,
                              blk.embd, blk.n_tokens, st.error)) {
            if (is_final) stream_ = StreamSession{};
            return st;
        }
        stream_.completed_blocks.push_back(std::move(blk));
    }

    const int open_start = num_full_blocks * kStreamEncoderWindowFrames;
    std::vector<float> open_embd;
    int open_tokens = 0;
    if (open_start < valid_frames) {
        if (!encode_mel_block(mel.data(), mel_frames, open_start, valid_frames,
                              open_embd, open_tokens, st.error)) {
            if (is_final) stream_ = StreamSession{};
            return st;
        }
    }

    int total_completed_tokens = 0;
    for (const auto& b : stream_.completed_blocks) {
        total_completed_tokens += b.n_tokens;
    }
    st.cached_audio_tokens = cached_audio_tokens;
    st.audio_tokens = total_completed_tokens + open_tokens;
    const auto t_enc_end = std::chrono::steady_clock::now();
    st.encoder_ms = std::chrono::duration_cast<std::chrono::milliseconds>(t_enc_end - t_step_start).count();

    // 2. Build UTF-8, <asr_text> & committed-prefix-safe rolled-back prefix.
    // - If SentenceCommitter has frozen sentences in stream_.committed_raw_prefix, NEVER roll back
    //   before that boundary (including at is_final=true, so frozen sentences stay 100% immutable).
    // - When locked_lang is auto (forced_lang empty) and nothing is committed yet, wait until
    //   step_count >= 3 AND audio_sec >= 2.8s before locking the `language X<asr_text>` header
    //   into rollback_prefix, preventing a 0.8s noisy opening word from trapping the whole turn
    //   in a wrong language (e.g. English mis-locked as Portuguese).
    // - If nothing has been committed yet on a short/medium utterance (<= 8.5s) at is_final=true,
    //   re-decode cleanly from scratch to self-correct early step-0 misguesses.
    std::string rollback_prefix;
    const bool has_committed = !stream_.committed_raw_prefix.empty();
    const bool allow_final_full_redecode = is_final && st.audio_sec <= 8.5 && !has_committed;
    const int min_lock_steps = stream_.forced_lang.empty() ? std::max(3, stream_.unfixed_chunk_num) : stream_.unfixed_chunk_num;
    const bool lid_ready_to_lock = !stream_.forced_lang.empty() || has_committed || st.audio_sec >= 2.8;
    if (is_final && st.audio_sec <= 8.5 && has_committed) {
        rollback_prefix = stream_.committed_raw_prefix;
    } else if (!allow_final_full_redecode && lid_ready_to_lock &&
               stream_.step_count >= min_lock_steps && !stream_.raw_accum.empty()) {
        std::vector<llama_token> prev_ids = tokenize_str(stream_.raw_accum);
        int k = stream_.unfixed_token_num;
        while (true) {
            const size_t keep_n = prev_ids.size() > static_cast<size_t>(k)
                ? (prev_ids.size() - static_cast<size_t>(k))
                : 0;
            if (keep_n == 0) {
                rollback_prefix.clear();
                break;
            }
            std::string candidate;
            for (size_t i = 0; i < keep_n; ++i) {
                char piece[256];
                const int32_t n = llama_token_to_piece(llm_vocab_, prev_ids[i], piece, sizeof(piece), 0, true);
                if (n > 0) candidate.append(piece, static_cast<size_t>(n));
            }
            std::string check = candidate;
            if (take_valid_utf8_prefix(check).size() == candidate.size()) {
                // Never roll back into the middle of `language X<asr_text>` header
                if (!stream_.forced_lang.empty() || candidate.find("<asr_text>") != std::string::npos) {
                    rollback_prefix = std::move(candidate);
                }
                break;
            }
            ++k;
        }
    }
    if (has_committed &&
        (rollback_prefix.size() < stream_.committed_raw_prefix.size() ||
         rollback_prefix.compare(0, stream_.committed_raw_prefix.size(), stream_.committed_raw_prefix) != 0)) {
        rollback_prefix = stream_.committed_raw_prefix;
    }
    std::vector<llama_token> rollback_toks = tokenize_str(rollback_prefix);
    const int step_budget = is_final ? kMaxNewTokens : std::min(kMaxNewTokens, std::max(kStreamStepMaxTokens, 96));
    const size_t n_ctx = static_cast<size_t>(llama_n_ctx_seq(llm_ctx_));
    const size_t base_prompt = stream_.prefix_toks.size() + static_cast<size_t>(st.audio_tokens) +
                               stream_.suffix_toks.size();
    if (base_prompt + static_cast<size_t>(step_budget) > n_ctx) {
        st.error = !stream_.context.empty() ? "热词过长，请缩短热词后重试" : "Qwen3-ASR stream exceeds context budget";
        if (is_final) stream_ = StreamSession{};
        return st;
    }
    if (base_prompt + rollback_toks.size() + static_cast<size_t>(step_budget) > n_ctx) {
        if (has_committed && base_prompt + stream_.committed_toks.size() + static_cast<size_t>(step_budget) <= n_ctx) {
            rollback_prefix = stream_.committed_raw_prefix;
            rollback_toks = stream_.committed_toks;
        } else {
            rollback_prefix.clear();
            rollback_toks.clear();
        }
    }

    // 3. LLM prefill + incremental decode inside cooperative llama_exec_mu:
    // AsrExecLockGuard signals Hy-MT3 to yield between decode tokens (~20ms), eliminating partial stalls.
    const auto t_lock_req = std::chrono::steady_clock::now();
    {
        AsrExecLockGuard llm_lock;
        const auto t_llm_start = std::chrono::steady_clock::now();
        st.lock_wait_ms = std::chrono::duration_cast<std::chrono::milliseconds>(t_llm_start - t_lock_req).count();

        llama_memory_t mem = llama_get_memory(llm_ctx_);
        std::unique_ptr<llama_batch_ext, decltype(&llama_batch_ext_free)> storage(
            llama_batch_ext_init(llm_ctx_), &llama_batch_ext_free);
        llama_batch_ext* batch = storage.get();
        if (!batch) {
            if (mem != nullptr) llama_memory_clear(mem, true);
            cached_prefix_tokens_.clear();
            stream_.kv_prefix_ready = false;
            stream_.kv_committed_blocks = 0;
            stream_.kv_cached_tokens = 0;
            st.error = "llama_batch_ext_init failed";
            if (is_final) stream_ = StreamSession{};
            return st;
        }
        const size_t cap = static_cast<size_t>(llama_n_batch(llm_ctx_));

        llama_pos cur_pos = 0;
        if (stream_.kv_prefix_ready && mem != nullptr && stream_.kv_cached_tokens > 0 &&
            llama_memory_seq_rm(mem, 0, static_cast<llama_pos>(stream_.kv_cached_tokens), -1)) {
            cur_pos = static_cast<llama_pos>(stream_.kv_cached_tokens);
            st.cached_kv_tokens = stream_.kv_cached_tokens;
        } else {
            if (mem != nullptr) llama_memory_clear(mem, true);
            cached_prefix_tokens_.clear();
            stream_.kv_prefix_ready = false;
            stream_.kv_committed_blocks = 0;
            stream_.kv_cached_tokens = 0;
            st.cached_kv_tokens = 0;
        }

        auto submit_tokens = [&](const std::vector<llama_token>& toks, bool logits_on_last) -> bool {
            for (size_t off = 0; off < toks.size();) {
                const size_t chunk = std::min(toks.size() - off, cap);
                llama_batch_ext_clear(batch);
                for (size_t i = 0; i < chunk; ++i) {
                    const int32_t idx = llama_batch_ext_add_token(batch, 0, toks[off + i]);
                    const llama_pos p = cur_pos + static_cast<llama_pos>(i);
                    if (idx < 0 || !llama_batch_ext_set_pos(batch, idx, &p)) return false;
                    if (logits_on_last && off + chunk == toks.size() && i + 1 == chunk) {
                        if (!llama_batch_ext_set_output_logits(batch, idx, true)) return false;
                    }
                }
                if (llama_process(llm_ctx_, LLAMA_PROCESS_TYPE_DECODE, batch) != 0) return false;
                cur_pos += static_cast<llama_pos>(chunk);
                off += chunk;
            }
            return true;
        };

        auto submit_embds = [&](const float* embd_ptr, size_t n_rows) -> bool {
            const size_t limit = std::min(cap, size_t{256});
            for (size_t off = 0; off < n_rows;) {
                const size_t chunk = std::min(n_rows - off, limit);
                llama_batch_ext_clear(batch);
                for (size_t i = 0; i < chunk; ++i) {
                    llama_embd e{};
                    e.data = const_cast<float*>(embd_ptr) + (off + i) * static_cast<size_t>(n_embd_);
                    e.n_rows = 1;
                    e.n_embd = static_cast<size_t>(n_embd_);
                    const int32_t idx = llama_batch_ext_add_embd(batch, 0, e);
                    const llama_pos p = cur_pos + static_cast<llama_pos>(i);
                    if (idx < 0 || !llama_batch_ext_set_pos(batch, idx, &p)) return false;
                }
                if (llama_process(llm_ctx_, LLAMA_PROCESS_TYPE_DECODE, batch) != 0) return false;
                cur_pos += static_cast<llama_pos>(chunk);
                off += chunk;
            }
            return true;
        };

        auto fail_kv = [&](const char* msg) -> Qwen3StreamStepStats {
            if (mem != nullptr) llama_memory_clear(mem, true);
            cached_prefix_tokens_.clear();
            stream_.kv_prefix_ready = false;
            stream_.kv_committed_blocks = 0;
            stream_.kv_cached_tokens = 0;
            st.error = msg;
            if (is_final) stream_ = StreamSession{};
            return st;
        };

        if (!stream_.kv_prefix_ready) {
            if (!submit_tokens(stream_.prefix_toks, false)) {
                return fail_kv("Stream prefix prefill failed");
            }
            cached_prefix_tokens_ = stream_.prefix_toks;
            stream_.kv_cached_tokens = static_cast<int>(cur_pos);
            stream_.kv_committed_blocks = 0;
            stream_.kv_prefix_ready = true;
        }

        // Commit any newly completed 8s audio blocks into persistent KV prefix!
        while (stream_.kv_committed_blocks < stream_.completed_blocks.size()) {
            const auto& blk = stream_.completed_blocks[stream_.kv_committed_blocks];
            if (!submit_embds(blk.embd.data(), static_cast<size_t>(blk.n_tokens))) {
                return fail_kv("Stream cached block prefill failed");
            }
            stream_.kv_cached_tokens += blk.n_tokens;
            stream_.kv_committed_blocks++;
        }

        // Prefill volatile tail: [open_embd] + [suffix_toks] + [rollback_toks]
        if (open_tokens > 0 && !submit_embds(open_embd.data(), static_cast<size_t>(open_tokens))) {
            return fail_kv("Stream open audio prefill failed");
        }
        const bool need_logits_on_suffix = rollback_toks.empty();
        if (!submit_tokens(stream_.suffix_toks, need_logits_on_suffix)) {
            return fail_kv("Stream suffix prefill failed");
        }
        if (!rollback_toks.empty() && !submit_tokens(rollback_toks, true)) {
            return fail_kv("Stream rollback prefill failed");
        }

        const auto t_pf_end = std::chrono::steady_clock::now();
        st.prefill_ms = std::chrono::duration_cast<std::chrono::milliseconds>(t_pf_end - t_llm_start).count();

        std::unique_ptr<llama_sampler, decltype(&llama_sampler_free)> sampler(
            llama_sampler_chain_init(llama_sampler_chain_default_params()), &llama_sampler_free);
        llama_sampler* greedy = sampler ? llama_sampler_init_greedy() : nullptr;
        if (!greedy) {
            return fail_kv("Sampler init failed");
        }
        llama_sampler_chain_add(sampler.get(), greedy);

        std::string dummy_lang;
        std::string stable_display;
        parse_asr_output(rollback_prefix, stream_.forced_lang, dummy_lang, stable_display);

        std::string gen_text;
        std::string live_raw = rollback_prefix;
        std::string last_emitted_unstable;
        const bool emit_stream_partials = on_partial && !(allow_final_full_redecode && !stream_.last_full.empty());
        for (int d = 0; d < step_budget; ++d) {
            llama_token tok = llama_sampler_sample(sampler.get(), llm_ctx_, -1);
            if (is_asr_eog(tok)) break;
            char piece[256];
            const int32_t n = llama_token_to_piece(llm_vocab_, tok, piece, sizeof(piece), 0, true);
            if (n > 0) {
                gen_text.append(piece, static_cast<size_t>(n));
                live_raw.append(piece, static_cast<size_t>(n));
                if (emit_stream_partials) {
                    std::string chk = live_raw;
                    std::string valid_raw = take_valid_utf8_prefix(chk);
                    if (chk.empty() && (!stream_.forced_lang.empty() || valid_raw.find("<asr_text>") != std::string::npos)) {
                        std::string live_lang;
                        std::string live_full;
                        parse_asr_output(valid_raw, stream_.forced_lang, live_lang, live_full);
                        std::string live_unstable;
                        if (live_full.size() >= stable_display.size() &&
                            live_full.compare(0, stable_display.size(), stable_display) == 0) {
                            live_unstable = live_full.substr(stable_display.size());
                        } else {
                            live_unstable = live_full;
                        }
                        if (live_unstable != last_emitted_unstable && (!stable_display.empty() || !live_unstable.empty())) {
                            last_emitted_unstable = live_unstable;
                            on_partial(stable_display, live_unstable);
                        }
                    }
                }
            }
            if (d + 1 >= step_budget) break;

            llama_batch_ext_clear(batch);
            const int32_t idx = llama_batch_ext_add_token(batch, 0, tok);
            if (idx < 0 || !llama_batch_ext_set_pos(batch, idx, &cur_pos) ||
                !llama_batch_ext_set_output_logits(batch, idx, true) ||
                llama_process(llm_ctx_, LLAMA_PROCESS_TYPE_DECODE, batch) != 0) {
                return fail_kv("Stream decode failed");
            }
            ++cur_pos;
        }

        stream_.raw_accum = rollback_prefix + gen_text;
        stream_.step_count++;
        st.stable_text = stable_display;
        parse_asr_output(stream_.raw_accum, stream_.forced_lang, st.language, st.full_text);
        if (st.full_text.size() >= st.stable_text.size() &&
            st.full_text.compare(0, st.stable_text.size(), st.stable_text) == 0) {
            st.unstable_text = st.full_text.substr(st.stable_text.size());
        } else {
            st.unstable_text = st.full_text;
        }
        stream_.last_lang = st.language;
        stream_.last_stable = st.stable_text;
        stream_.last_unstable = st.unstable_text;
        stream_.last_full = st.full_text;
        st.decode_ms = std::chrono::duration_cast<std::chrono::milliseconds>(
            std::chrono::steady_clock::now() - t_pf_end
        ).count();

        if (is_final) {
            if (mem != nullptr && !stream_.prefix_toks.empty() &&
                llama_memory_seq_rm(mem, 0, static_cast<llama_pos>(stream_.prefix_toks.size()), -1)) {
                cached_prefix_tokens_ = stream_.prefix_toks;
            } else {
                if (mem != nullptr) llama_memory_clear(mem, true);
                cached_prefix_tokens_.clear();
            }
            stream_ = StreamSession{};
        }
    }

    st.total_ms = std::chrono::duration_cast<std::chrono::milliseconds>(
        std::chrono::steady_clock::now() - t_step_start
    ).count();
    return st;
#endif
}

std::vector<Qwen3StreamStepStats> Qwen3AsrEngine::benchmark_streaming_sim(
    const float* samples,
    size_t count,
    const std::string& locked_lang,
    const std::string& context,
    double hop_sec,
    int unfixed_chunk_num,
    int unfixed_token_num
) {
    std::vector<Qwen3StreamStepStats> steps;
#ifndef ENABLE_LLAMA_CPP
    Qwen3StreamStepStats err_st;
    err_st.error = "llama.cpp disabled";
    steps.push_back(err_st);
    return steps;
#else
    std::lock_guard<std::mutex> lock(mu_);
    if (!llm_ctx_ || !llm_vocab_ || !samples || count < 400) {
        return steps;
    }

    const size_t hop_samples = std::max<size_t>(1600, static_cast<size_t>(hop_sec * 16000.0));
    const std::string forced_lang = lang_code_to_qwen3_name(locked_lang);
    const std::string sys_ctx = trim_ascii_ws(context);
    const std::string prefix_str =
        "<|im_start|>system\n" + sys_ctx + "<|im_end|>\n<|im_start|>user\n<|audio_start|>";
    std::string suffix_str = "<|audio_end|><|im_end|>\n<|im_start|>assistant\n";
    if (!forced_lang.empty()) {
        suffix_str += "language " + forced_lang + "<asr_text>";
    }
    const std::vector<llama_token> prefix_toks = tokenize_str(prefix_str);
    const std::vector<llama_token> suffix_toks = tokenize_str(suffix_str);
    if (prefix_toks.empty() || suffix_toks.empty()) {
        return steps;
    }

    // Persistent cache across steps within one utterance stream:
    // Completed 800-frame encoder blocks + their KV prefix in llama_memory.
    struct CachedEncBlock {
        int start_frame = 0;
        int end_frame = 0;
        int n_tokens = 0;
        std::vector<float> embd;
    };
    std::vector<CachedEncBlock> completed_blocks;
    bool kv_prefix_ready = false;
    int kv_cached_tokens = 0;  // prefix_toks + sum(completed_blocks.n_tokens)

    std::string raw_accum;

    for (size_t pos = hop_samples, step_idx = 0;; pos += hop_samples, ++step_idx) {
        const size_t cur_samples = std::min(pos, count);
        const bool is_final = (cur_samples == count);

        Qwen3StreamStepStats st;
        st.step_index = static_cast<int>(step_idx);
        st.audio_sec = static_cast<double>(cur_samples) / 16000.0;
        const auto t_step_start = std::chrono::steady_clock::now();

        int mel_frames = 0;
        std::vector<float> mel = mel_extractor_.compute(samples, cur_samples, mel_frames);
        if (mel_frames <= 0) {
            if (is_final) break;
            continue;
        }
        const int valid_frames = std::min(mel_frames, 3000);
        st.mel_frames = valid_frames;

        // Encode newly completed 800-frame blocks once, plus the current trailing open block.
        const int num_full_blocks = valid_frames / kEncoderWindowFrames;
        const int cached_full_blocks = static_cast<int>(completed_blocks.size());

        std::vector<CachedEncBlock> newly_completed;
        int cached_audio_tokens = 0;
        for (const auto& b : completed_blocks) {
            cached_audio_tokens += b.n_tokens;
        }
        for (int b = cached_full_blocks; b < num_full_blocks; ++b) {
            CachedEncBlock blk;
            blk.start_frame = b * kEncoderWindowFrames;
            blk.end_frame = (b + 1) * kEncoderWindowFrames;
            if (!encode_mel_block(mel.data(), mel_frames, blk.start_frame, blk.end_frame,
                                  blk.embd, blk.n_tokens, st.error)) {
                steps.push_back(st);
                return steps;
            }
            newly_completed.push_back(std::move(blk));
        }

        const int open_start = num_full_blocks * kEncoderWindowFrames;
        std::vector<float> open_embd;
        int open_tokens = 0;
        if (open_start < valid_frames) {
            if (!encode_mel_block(mel.data(), mel_frames, open_start, valid_frames,
                                  open_embd, open_tokens, st.error)) {
                steps.push_back(st);
                return steps;
            }
        }
        int newly_completed_tokens = 0;
        for (const auto& b : newly_completed) newly_completed_tokens += b.n_tokens;

        st.cached_audio_tokens = cached_audio_tokens;
        st.audio_tokens = cached_audio_tokens + newly_completed_tokens + open_tokens;
        const auto t_enc_end = std::chrono::steady_clock::now();
        st.encoder_ms = std::chrono::duration_cast<std::chrono::milliseconds>(t_enc_end - t_step_start).count();

        // Build rolled-back decoded prefix
        std::string rollback_prefix;
        if (static_cast<int>(step_idx) >= unfixed_chunk_num && !raw_accum.empty()) {
            std::vector<llama_token> prev_ids = tokenize_str(raw_accum);
            int k = std::max(0, unfixed_token_num);
            while (true) {
                const size_t keep_n = prev_ids.size() > static_cast<size_t>(k)
                    ? (prev_ids.size() - static_cast<size_t>(k))
                    : 0;
                if (keep_n == 0) {
                    rollback_prefix.clear();
                    break;
                }
                std::string candidate;
                for (size_t i = 0; i < keep_n; ++i) {
                    char piece[256];
                    const int32_t n = llama_token_to_piece(llm_vocab_, prev_ids[i], piece, sizeof(piece), 0, true);
                    if (n > 0) candidate.append(piece, static_cast<size_t>(n));
                }
                // Check trailing UTF-8 completeness via take_valid_utf8_prefix
                std::string check = candidate;
                if (take_valid_utf8_prefix(check).size() == candidate.size()) {
                    rollback_prefix = std::move(candidate);
                    break;
                }
                ++k;
            }
        }
        const std::vector<llama_token> rollback_toks = tokenize_str(rollback_prefix);

        const auto t_llm_start = std::chrono::steady_clock::now();
        {
            std::lock_guard<std::mutex> llm_lock(llama_exec_mu());
            llama_memory_t mem = llama_get_memory(llm_ctx_);
            std::unique_ptr<llama_batch_ext, decltype(&llama_batch_ext_free)> storage(
                llama_batch_ext_init(llm_ctx_), &llama_batch_ext_free);
            llama_batch_ext* batch = storage.get();
            if (!batch) {
                st.error = "llama_batch_ext_init failed";
                steps.push_back(st);
                return steps;
            }
            const size_t cap = static_cast<size_t>(llama_n_batch(llm_ctx_));

            // Keep KV up to kv_cached_tokens (system/user prefix + already-completed 8s audio blocks).
            llama_pos cur_pos = 0;
            if (kv_prefix_ready && mem != nullptr && kv_cached_tokens > 0 &&
                llama_memory_seq_rm(mem, 0, static_cast<llama_pos>(kv_cached_tokens), -1)) {
                cur_pos = static_cast<llama_pos>(kv_cached_tokens);
                st.cached_kv_tokens = kv_cached_tokens;
            } else {
                if (mem != nullptr) llama_memory_clear(mem, true);
                kv_prefix_ready = false;
                kv_cached_tokens = 0;
                st.cached_kv_tokens = 0;
            }

            auto submit_tokens = [&](const std::vector<llama_token>& toks, bool logits_on_last) -> bool {
                for (size_t off = 0; off < toks.size();) {
                    const size_t chunk = std::min(toks.size() - off, cap);
                    llama_batch_ext_clear(batch);
                    for (size_t i = 0; i < chunk; ++i) {
                        const int32_t idx = llama_batch_ext_add_token(batch, 0, toks[off + i]);
                        const llama_pos p = cur_pos + static_cast<llama_pos>(i);
                        if (idx < 0 || !llama_batch_ext_set_pos(batch, idx, &p)) return false;
                        if (logits_on_last && off + chunk == toks.size() && i + 1 == chunk) {
                            if (!llama_batch_ext_set_output_logits(batch, idx, true)) return false;
                        }
                    }
                    if (llama_process(llm_ctx_, LLAMA_PROCESS_TYPE_DECODE, batch) != 0) return false;
                    cur_pos += static_cast<llama_pos>(chunk);
                    off += chunk;
                }
                return true;
            };

            auto submit_embds = [&](const float* embd_ptr, size_t n_rows) -> bool {
                const size_t limit = std::min(cap, size_t{256});
                for (size_t off = 0; off < n_rows;) {
                    const size_t chunk = std::min(n_rows - off, limit);
                    llama_batch_ext_clear(batch);
                    for (size_t i = 0; i < chunk; ++i) {
                        llama_embd e{};
                        e.data = const_cast<float*>(embd_ptr) + (off + i) * static_cast<size_t>(n_embd_);
                        e.n_rows = 1;
                        e.n_embd = static_cast<size_t>(n_embd_);
                        const int32_t idx = llama_batch_ext_add_embd(batch, 0, e);
                        const llama_pos p = cur_pos + static_cast<llama_pos>(i);
                        if (idx < 0 || !llama_batch_ext_set_pos(batch, idx, &p)) return false;
                    }
                    if (llama_process(llm_ctx_, LLAMA_PROCESS_TYPE_DECODE, batch) != 0) return false;
                    cur_pos += static_cast<llama_pos>(chunk);
                    off += chunk;
                }
                return true;
            };

            if (!kv_prefix_ready) {
                if (!submit_tokens(prefix_toks, false)) {
                    st.error = "Stream prefix prefill failed";
                    steps.push_back(st);
                    return steps;
                }
                for (const auto& b : completed_blocks) {
                    if (!submit_embds(b.embd.data(), static_cast<size_t>(b.n_tokens))) {
                        st.error = "Stream cached audio prefill failed";
                        steps.push_back(st);
                        return steps;
                    }
                }
                kv_cached_tokens = static_cast<int>(cur_pos);
                kv_prefix_ready = true;
            }

            // Append newly completed 8s blocks directly to persistent KV prefix!
            for (auto& b : newly_completed) {
                if (!submit_embds(b.embd.data(), static_cast<size_t>(b.n_tokens))) {
                    st.error = "Stream newly completed audio prefill failed";
                    steps.push_back(st);
                    return steps;
                }
                kv_cached_tokens += b.n_tokens;
                completed_blocks.push_back(std::move(b));
            }

            // Now prefill volatile tail: [open_embd] + [suffix_toks] + [rollback_toks]
            if (open_tokens > 0 && !submit_embds(open_embd.data(), static_cast<size_t>(open_tokens))) {
                st.error = "Stream open audio prefill failed";
                steps.push_back(st);
                return steps;
            }
            const bool need_logits_on_suffix = rollback_toks.empty();
            if (!submit_tokens(suffix_toks, need_logits_on_suffix)) {
                st.error = "Stream suffix prefill failed";
                steps.push_back(st);
                return steps;
            }
            if (!rollback_toks.empty() && !submit_tokens(rollback_toks, true)) {
                st.error = "Stream rollback prefill failed";
                steps.push_back(st);
                return steps;
            }

            const auto t_pf_end = std::chrono::steady_clock::now();
            st.prefill_ms = std::chrono::duration_cast<std::chrono::milliseconds>(t_pf_end - t_llm_start).count();

            std::unique_ptr<llama_sampler, decltype(&llama_sampler_free)> sampler(
                llama_sampler_chain_init(llama_sampler_chain_default_params()), &llama_sampler_free);
            llama_sampler* greedy = sampler ? llama_sampler_init_greedy() : nullptr;
            if (!greedy) {
                st.error = "Sampler init failed";
                steps.push_back(st);
                return steps;
            }
            llama_sampler_chain_add(sampler.get(), greedy);

            const int step_budget = is_final ? kMaxNewTokens : kStreamStepMaxTokens;
            std::string gen_text;
            for (int d = 0; d < step_budget; ++d) {
                llama_token tok = llama_sampler_sample(sampler.get(), llm_ctx_, -1);
                if (llama_vocab_is_eog(llm_vocab_, tok)) break;
                char piece[256];
                const int32_t n = llama_token_to_piece(llm_vocab_, tok, piece, sizeof(piece), 0, true);
                if (n > 0) gen_text.append(piece, static_cast<size_t>(n));
                if (d + 1 >= step_budget) break;

                llama_batch_ext_clear(batch);
                const int32_t idx = llama_batch_ext_add_token(batch, 0, tok);
                if (idx < 0 || !llama_batch_ext_set_pos(batch, idx, &cur_pos) ||
                    !llama_batch_ext_set_output_logits(batch, idx, true) ||
                    llama_process(llm_ctx_, LLAMA_PROCESS_TYPE_DECODE, batch) != 0) {
                    st.error = "Stream decode failed";
                    steps.push_back(st);
                    return steps;
                }
                ++cur_pos;
            }

            raw_accum = rollback_prefix + gen_text;
            std::string dummy_lang;
            parse_asr_output(rollback_prefix, forced_lang, dummy_lang, st.stable_text);
            parse_asr_output(raw_accum, forced_lang, st.language, st.full_text);
            if (st.full_text.size() >= st.stable_text.size() &&
                st.full_text.compare(0, st.stable_text.size(), st.stable_text) == 0) {
                st.unstable_text = st.full_text.substr(st.stable_text.size());
            } else {
                st.unstable_text = st.full_text;
            }
            st.decode_ms = std::chrono::duration_cast<std::chrono::milliseconds>(
                std::chrono::steady_clock::now() - t_pf_end
            ).count();
        }

        st.total_ms = std::chrono::duration_cast<std::chrono::milliseconds>(
            std::chrono::steady_clock::now() - t_step_start
        ).count();
        steps.push_back(std::move(st));
        if (is_final) break;
    }

    llama_memory_t mem = llama_get_memory(llm_ctx_);
    if (mem != nullptr) llama_memory_clear(mem, true);
    cached_prefix_tokens_.clear();
    return steps;
#endif
}

}  // namespace offline_ai
