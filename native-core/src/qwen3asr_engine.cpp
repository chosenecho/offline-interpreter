#include "offline_ai/qwen3asr_engine.h"
#include "offline_ai/platform_hooks.h"

#include <algorithm>
#include <cctype>
#include <chrono>
#include <limits>
#include <memory>
#include <thread>

namespace offline_ai {

namespace {

constexpr int kMaxNewTokens = 192;
constexpr int kStreamStepMaxTokens = 64;
constexpr size_t kMaxStreamPcmSamples = 480000;  // 30.0 s @ 16 kHz
constexpr float kAsrSilenceDeltaPeakRms = 0.0028f;

int64_t ms_since(std::chrono::steady_clock::time_point t0) {
    return std::chrono::duration_cast<std::chrono::milliseconds>(std::chrono::steady_clock::now() - t0).count();
}

std::string to_lower_ascii(std::string s) {
    for (char& ch : s) ch = static_cast<char>(std::tolower(static_cast<unsigned char>(ch)));
    return s;
}

std::string normalize_lang_title(const std::string& s) {
    std::string out = to_lower_ascii(trim_ascii_ws(s));
    if (!out.empty()) out[0] = static_cast<char>(std::toupper(static_cast<unsigned char>(out[0])));
    return out;
}

int qwen3_feat_extract_output_length(int mel_len) {
    if (mel_len <= 0) return 0;
    const int full = mel_len / 100, rem = mel_len % 100;
    if (rem == 0) return full * 13;
    const int f1 = (rem + 1) / 2, f2 = (f1 + 1) / 2, f3 = (f2 + 1) / 2;
    return full * 13 + f3;
}

void build_prompt_strings(
    const std::string& locked_lang, const std::string& context,
    std::string& forced_lang, std::string& prefix, std::string& suffix
) {
    forced_lang = Qwen3AsrEngine::lang_code_to_qwen3_name(locked_lang);
    prefix = "<|im_start|>system\n" + trim_ascii_ws(context) + "<|im_end|>\n<|im_start|>user\n<|audio_start|>";
    suffix = "<|audio_end|><|im_end|>\n<|im_start|>assistant\n";
    if (!forced_lang.empty()) suffix += "language " + forced_lang + "<asr_text>";
}

}  // namespace

std::string Qwen3AsrEngine::lang_code_to_qwen3_name(const std::string& code) {
    const std::string c = to_lower_ascii(trim_ascii_ws(code));
    if (c.empty() || c == "auto" || c == "und") return "";
    static constexpr struct { const char* k; const char* v; } kMap[] = {
        {"zh", "Chinese"}, {"en", "English"}, {"yue", "Cantonese"}, {"ja", "Japanese"}, {"ko", "Korean"},
        {"fr", "French"}, {"de", "German"}, {"es", "Spanish"}, {"pt", "Portuguese"}, {"it", "Italian"},
        {"ru", "Russian"}, {"th", "Thai"}, {"vi", "Vietnamese"}, {"ar", "Arabic"}, {"id", "Indonesian"},
        {"tr", "Turkish"}, {"hi", "Hindi"}, {"ms", "Malay"}, {"nl", "Dutch"}, {"sv", "Swedish"},
        {"da", "Danish"}, {"fi", "Finnish"}, {"pl", "Polish"}, {"cs", "Czech"}, {"fil", "Filipino"},
        {"fa", "Persian"}, {"el", "Greek"}, {"ro", "Romanian"}, {"hu", "Hungarian"}, {"mk", "Macedonian"},
    };
    for (const auto& kv : kMap) if (c == kv.k) return kv.v;
    return normalize_lang_title(c);
}

void Qwen3AsrEngine::parse_asr_output(
    const std::string& raw, const std::string& forced_lang_name, std::string& out_lang, std::string& out_text
) {
    out_lang.clear();
    out_text.clear();
    const std::string s = trim_ascii_ws(strip_think_block(raw));
    if (s.empty()) return;
    if (!forced_lang_name.empty()) { out_lang = forced_lang_name; out_text = s; return; }
    const size_t pos = s.find("<asr_text>");
    if (pos == std::string::npos) { out_text = s; return; }
    const std::string meta = s.substr(0, pos), meta_low = to_lower_ascii(meta);
    out_text = trim_ascii_ws(s.substr(pos + 10));
    if (meta_low.find("language none") != std::string::npos) return;
    const size_t lpos = meta_low.find("language ");
    if (lpos != std::string::npos) {
        const size_t le = meta.find_first_of("\r\n", lpos + 9);
        out_lang = normalize_lang_title(le == std::string::npos ? meta.substr(lpos + 9) : meta.substr(lpos + 9, le - (lpos + 9)));
    }
}

Qwen3AsrEngine::~Qwen3AsrEngine() { release(); }

void Qwen3AsrEngine::set_threads(int decode_threads, int prefill_threads) {
    std::lock_guard<std::mutex> lock(mu_);
#ifdef ENABLE_LLAMA_CPP
    llama_set_clamped_threads(llm_ctx_, tp_attached_, decode_threads, prefill_threads);
#else
    (void)decode_threads; (void)prefill_threads;
#endif
}

#ifdef ENABLE_LLAMA_CPP
void Qwen3AsrEngine::release_llm_locked() {
    if (greedy_sampler_) { llama_sampler_free(greedy_sampler_); greedy_sampler_ = nullptr; }
    llama_destroy_ctx_with_shared_tp(llm_ctx_, tp_attached_);
    if (llm_model_) { llama_model_free(llm_model_); llm_model_ = nullptr; trim_native_heap(); }
    llm_vocab_ = nullptr;
    tok_im_end_ = tok_endoftext_ = LLAMA_TOKEN_NULL;
    cached_prefix_tokens_.clear();
    stream_ = StreamSession{};
}
#endif

void Qwen3AsrEngine::release() {
    std::lock_guard<std::mutex> lock(mu_);
    if (npu_encoder_) { npu_encoder_->release(); npu_encoder_.reset(); }
    use_npu_encoder_ = false;
    ort_encoder_.release();
#ifdef ENABLE_LLAMA_CPP
    release_llm_locked();
#endif
    encoder_backend_ = llm_backend_ = "none";
}

bool Qwen3AsrEngine::init(
    const std::string& encoder_onnx_path, const std::string& llm_gguf_path,
    int decode_threads, int prefill_threads, std::string& err,
    const std::string& encoder_omc_path, const std::string& encoder_cache_dir
) {
    release();
    std::lock_guard<std::mutex> lock(mu_);
#ifndef ENABLE_LLAMA_CPP
    (void)encoder_onnx_path; (void)llm_gguf_path; (void)decode_threads;
    (void)prefill_threads; (void)encoder_omc_path; (void)encoder_cache_dir;
    err = "llama.cpp disabled at build time";
    return false;
#else
    if (!file_exists(llm_gguf_path)) { err = "Qwen3-ASR GGUF not found: " + llm_gguf_path; return false; }

    PlatformHooks::instance().apply_thread_qos(ThreadQosClass::UserInteractive);
    const auto t_init0 = std::chrono::steady_clock::now();
    const int dec_t = decode_threads > 0 ? decode_threads : 2;
    const int pf_t = prefill_threads > 0 ? prefill_threads : 4;
    const int enc_t = std::max(1, std::min(3, pf_t));
    ensure_llama_backend_init();

    // Load AudioEncoder (NPU OMC or ORT INT8) and Qwen3-0.6B GGUF LLM concurrently
    bool enc_ok = false;
    std::string enc_err;
    int64_t enc_ms = 0;
    std::thread enc_thread([&]() {
        PlatformHooks::instance().apply_thread_qos(ThreadQosClass::UserInitiated);
        const auto te0 = std::chrono::steady_clock::now();
        std::string npu_err;
        if (!encoder_omc_path.empty() && file_exists(encoder_omc_path)) {
            if (auto runner = NpuBackendRegistry::instance().create_runner()) {
                if (!encoder_cache_dir.empty()) ensure_dir_exists(encoder_cache_dir);
                if (runner->init_omc(encoder_omc_path, encoder_cache_dir, 2, false, npu_err)) {
                    use_npu_encoder_ = true;
                    encoder_backend_ = "qwen3-npu-omc (" + runner->device_name() + ")";
                    npu_encoder_ = std::move(runner);
                    enc_ok = true;
                }
            }
        }
        if (!enc_ok) {
            if (!file_exists(encoder_onnx_path)) {
                enc_err = npu_err.empty()
                    ? ("Qwen3-ASR encoder ONNX not found: " + encoder_onnx_path)
                    : ("Qwen3-ASR NPU OMC init failed (" + npu_err + ") and ONNX fallback missing: " + encoder_onnx_path);
            } else if (ort_encoder_.init(encoder_onnx_path, enc_t, enc_err, false, true, true, 0)) {
                encoder_backend_ = "qwen3-ort-int8";
                enc_ok = true;
            }
        }
        enc_ms = ms_since(te0);
    });

    const auto tl0 = std::chrono::steady_clock::now();
    auto mparams = llama_model_default_params();
    mparams.n_gpu_layers = 0;
    mparams.load_mode = LLAMA_LOAD_MODE_NONE;
    llm_model_ = llama_model_load_from_file(llm_gguf_path.c_str(), mparams);
    bool llm_ok = false;
    std::string llm_err;
    if (!llm_model_) {
        llm_err = "Failed to load Qwen3-ASR GGUF: " + llm_gguf_path;
    } else if (!(llm_ctx_ = llama_create_ctx_with_shared_tp(llm_model_, 1024, dec_t, pf_t, tp_attached_))) {
        llama_model_free(llm_model_);
        llm_model_ = nullptr;
        llm_err = "Failed to create Qwen3-ASR llama_context";
    } else {
        llm_vocab_ = llama_model_get_vocab(llm_model_);
        n_embd_ = llama_model_n_embd_inp(llm_model_);
        const auto im = llama_tokenize_str(llm_vocab_, "<|im_end|>");
        const auto eot = llama_tokenize_str(llm_vocab_, "<|endoftext|>");
        tok_im_end_ = im.size() == 1 ? im[0] : LLAMA_TOKEN_NULL;
        tok_endoftext_ = eot.size() == 1 ? eot[0] : LLAMA_TOKEN_NULL;
        greedy_sampler_ = llama_sampler_chain_init(llama_sampler_chain_default_params());
        if (greedy_sampler_) llama_sampler_chain_add(greedy_sampler_, llama_sampler_init_greedy());
        llm_ok = true;
    }
    const int64_t llm_ms = ms_since(tl0);
    enc_thread.join();

    if (!enc_ok || !llm_ok) {
        release_llm_locked();
        if (npu_encoder_) { npu_encoder_->release(); npu_encoder_.reset(); }
        use_npu_encoder_ = false;
        ort_encoder_.release();
        err = !enc_ok ? enc_err : llm_err;
        return false;
    }
#if defined(__aarch64__)
    llm_backend_ = "qwen3-asr-kleidiai";
#elif defined(__x86_64__)
    llm_backend_ = "qwen3-asr-avx2";
#else
    llm_backend_ = "qwen3-asr-cpu";
#endif
    trim_native_heap();
    log_info("Qwen3Asr", "[InitTiming] enc=%lldms llm=%lldms total=%lldms (dec_t=%d pf_t=%d)",
             static_cast<long long>(enc_ms), static_cast<long long>(llm_ms),
             static_cast<long long>(ms_since(t_init0)), dec_t, pf_t);
    return true;
#endif
}

#ifdef ENABLE_LLAMA_CPP
bool Qwen3AsrEngine::is_asr_eog(llama_token tok) const {
    if (tok < 0 || !llm_vocab_) return true;
    if ((tok_im_end_ != LLAMA_TOKEN_NULL && tok == tok_im_end_) ||
        (tok_endoftext_ != LLAMA_TOKEN_NULL && tok == tok_endoftext_)) return true;
    // Qwen3-ASR GGUF leaves special_eos_id=11 (','); only stop on actual control/EOG tokens.
    return llama_vocab_is_eog(llm_vocab_, tok) && llama_vocab_is_control(llm_vocab_, tok);
}

bool Qwen3AsrEngine::encode_mel_block_raw(
    const std::vector<float>& raw_mel_cache, float max_val,
    int start_frame, int end_frame, std::vector<float>& out_embd, int& out_tokens, std::string& err
) const {
    if (end_frame <= start_frame) { err = "Invalid Mel block range"; return false; }
    if (use_npu_encoder_) {
        ScopedTrace tr("AsrEncNpu");
        constexpr int kNpuBucketFrames = 200;
        out_embd.clear();
        out_tokens = 0;
        for (int pos = start_frame; pos < end_frame; pos += kNpuBucketFrames) {
            const int chunk_end = std::min(end_frame, pos + kNpuBucketFrames);
            const int valid_toks = qwen3_feat_extract_output_length(chunk_end - pos);
            if (valid_toks <= 0 || valid_toks > 26) { err = "Invalid Qwen3-ASR NPU chunk token length"; return false; }
            const auto mel_200 = WhisperMelExtractor::extract_normalized_slice(raw_mel_cache, max_val, pos, chunk_end, kNpuBucketFrames);
            float attn_mask[26];
            for (int i = 0; i < 26; ++i) attn_mask[i] = (i < valid_toks) ? 0.0f : -10000.0f;
            std::vector<float> chunk_embd;
            if (!npu_encoder_ || !npu_encoder_->run_qwen3_encoder_2s(mel_200.data(), attn_mask, valid_toks, chunk_embd, err)) return false;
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
    const auto sub = WhisperMelExtractor::extract_normalized_slice(raw_mel_cache, max_val, start_frame, end_frame);
    int embd_dim = 0;
    if (!ort_encoder_.run_qwen3_encoder(sub.data(), end_frame - start_frame, out_embd, out_tokens, embd_dim, err)) return false;
    if (out_tokens <= 0 || embd_dim != n_embd_) { err = "Qwen3-ASR audio embedding dim mismatch"; return false; }
    return true;
}

bool Qwen3AsrEngine::submit_tokens_batch(
    llama_batch_ext* batch, size_t cap, llama_pos& cur_pos, const std::vector<llama_token>& toks, bool logits_on_last
) const {
    for (size_t off = 0; off < toks.size();) {
        const size_t chunk = std::min(toks.size() - off, cap);
        llama_batch_ext_clear(batch);
        for (size_t i = 0; i < chunk; ++i) {
            const int32_t idx = llama_batch_ext_add_token(batch, 0, toks[off + i]);
            const llama_pos p = cur_pos + static_cast<llama_pos>(i);
            if (idx < 0 || !llama_batch_ext_set_pos(batch, idx, &p)) return false;
            if (logits_on_last && off + chunk == toks.size() && i + 1 == chunk &&
                !llama_batch_ext_set_output_logits(batch, idx, true)) return false;
        }
        if (llama_process(llm_ctx_, LLAMA_PROCESS_TYPE_DECODE, batch) != 0) return false;
        cur_pos += static_cast<llama_pos>(chunk);
        off += chunk;
    }
    return true;
}

bool Qwen3AsrEngine::submit_embds_batch(
    llama_batch_ext* batch, size_t cap, llama_pos& cur_pos, const float* embd_ptr, size_t n_rows
) const {
    const size_t limit = std::min(cap, size_t{256});
    for (size_t off = 0; off < n_rows;) {
        const size_t chunk = std::min(n_rows - off, limit);
        llama_batch_ext_clear(batch);
        for (size_t i = 0; i < chunk; ++i) {
            llama_embd e{const_cast<float*>(embd_ptr) + (off + i) * static_cast<size_t>(n_embd_), 1, static_cast<size_t>(n_embd_)};
            const int32_t idx = llama_batch_ext_add_embd(batch, 0, e);
            const llama_pos p = cur_pos + static_cast<llama_pos>(i);
            if (idx < 0 || !llama_batch_ext_set_pos(batch, idx, &p)) return false;
        }
        if (llama_process(llm_ctx_, LLAMA_PROCESS_TYPE_DECODE, batch) != 0) return false;
        cur_pos += static_cast<llama_pos>(chunk);
        off += chunk;
    }
    return true;
}
#endif

Qwen3AsrResult Qwen3AsrEngine::recognize(
    const float* samples, size_t count, const std::string& locked_lang,
    const std::string& context, const std::function<void(const std::string&)>& on_token
) {
    Qwen3AsrResult res;
#ifndef ENABLE_LLAMA_CPP
    (void)samples; (void)count; (void)locked_lang; (void)context; (void)on_token;
    res.error = "llama.cpp disabled";
    return res;
#else
    std::lock_guard<std::mutex> lock(mu_);
    if (!llm_ctx_ || !llm_vocab_) { res.error = "Qwen3-ASR not initialized"; return res; }
    res.backend = encoder_backend_ + " + " + llm_backend_;
    if (!samples || count < 400) return res;
    const auto t_start = std::chrono::steady_clock::now();

    const auto clean_pcm = preprocess_utterance_audio(samples, count, 0.08f, 0.5f, 8.0f);
    std::vector<float> raw_mel;
    int cached_f = 0;
    float max_val = -1e30f;
    const int mel_frames = mel_extractor_.update_raw_incremental(clean_pcm.data(), clean_pcm.size(), raw_mel, cached_f, max_val);
    if (mel_frames <= 0) { res.error = "Audio too short for Whisper Mel"; return res; }
    const int valid_frames = std::min(mel_frames, 3000);
    std::vector<float> all_embd;
    int total_audio_tokens = 0;
    for (int f = 0; f < valid_frames; f += kEncoderWindowFrames) {
        std::vector<float> blk_embd;
        int blk_tokens = 0;
        if (!encode_mel_block_raw(raw_mel, max_val, f, std::min(valid_frames, f + kEncoderWindowFrames), blk_embd, blk_tokens, res.error)) return res;
        all_embd.insert(all_embd.end(), blk_embd.begin(), blk_embd.end());
        total_audio_tokens += blk_tokens;
    }
    res.encoder_ms = ms_since(t_start);

    stream_.kv_prefix_ready = false;
    stream_.kv_committed_blocks = 0;
    stream_.kv_cached_tokens = 0;
    std::string forced_lang, prefix_str, suffix_str;
    build_prompt_strings(locked_lang, context, forced_lang, prefix_str, suffix_str);
    const std::string sys_ctx = trim_ascii_ws(context);

    {
        AsrExecLockGuard llm_lock;
        const auto t_dec_start = std::chrono::steady_clock::now();
        const auto prefix_toks = llama_tokenize_str(llm_vocab_, prefix_str);
        const auto suffix_toks = llama_tokenize_str(llm_vocab_, suffix_str);
        if (prefix_toks.empty() || suffix_toks.empty()) { res.error = "Qwen3-ASR prompt tokenization failed"; return res; }
        const size_t total_prompt = prefix_toks.size() + static_cast<size_t>(total_audio_tokens) + suffix_toks.size();
        if (total_prompt + static_cast<size_t>(kMaxNewTokens) > static_cast<size_t>(llama_n_ctx_seq(llm_ctx_))) {
            res.error = !sys_ctx.empty() ? "热词过长，请缩短热词后重试" : "Qwen3-ASR input exceeds context budget";
            return res;
        }

        llama_memory_t mem = llama_get_memory(llm_ctx_);
        auto reset_kv = [&]() { if (mem) llama_memory_clear(mem, true); cached_prefix_tokens_.clear(); };
        std::unique_ptr<llama_batch_ext, decltype(&llama_batch_ext_free)> storage(llama_batch_ext_init(llm_ctx_), &llama_batch_ext_free);
        llama_batch_ext* batch = storage.get();
        if (!batch) { reset_kv(); res.error = "llama_batch_ext_init failed"; return res; }

        const size_t cap = static_cast<size_t>(llama_n_batch(llm_ctx_));
        const bool reused = !cached_prefix_tokens_.empty() && cached_prefix_tokens_ == prefix_toks &&
                            mem && llama_memory_seq_rm(mem, 0, static_cast<llama_pos>(prefix_toks.size()), -1);
        if (!reused) reset_kv();
        llama_pos cur_pos = reused ? static_cast<llama_pos>(prefix_toks.size()) : 0;

        if ((!reused && !submit_tokens_batch(batch, cap, cur_pos, prefix_toks, false)) ||
            !submit_embds_batch(batch, cap, cur_pos, all_embd.data(), static_cast<size_t>(total_audio_tokens)) ||
            !submit_tokens_batch(batch, cap, cur_pos, suffix_toks, true)) {
            reset_kv(); res.error = "Qwen3-ASR prompt prefill failed"; return res;
        }
        if (!reused) cached_prefix_tokens_ = prefix_toks;
        const auto t_pf_end = std::chrono::steady_clock::now();
        res.prefill_ms = std::chrono::duration_cast<std::chrono::milliseconds>(t_pf_end - t_dec_start).count();
        if (!greedy_sampler_) { reset_kv(); res.error = "Qwen3-ASR sampler unavailable"; return res; }
        llama_sampler_reset(greedy_sampler_);

        std::string output, pending_utf8;
        bool tag_seen = !forced_lang.empty();
        size_t emitted = 0;
        int n_gen = 0;
        for (int step = 0; step < kMaxNewTokens; ++step) {
            const llama_token tok = llama_sampler_sample(greedy_sampler_, llm_ctx_, -1);
            if (is_asr_eog(tok)) break;
            char piece[256];
            const int32_t n = llama_token_to_piece(llm_vocab_, tok, piece, sizeof(piece), 0, true);
            if (n > 0) {
                output.append(piece, static_cast<size_t>(n));
                if (on_token) {
                    if (!tag_seen) {
                        const size_t tp = output.find("<asr_text>");
                        if (tp != std::string::npos) {
                            tag_seen = true;
                            emitted = tp + 10;
                            while (emitted < output.size() && (output[emitted] == ' ' || output[emitted] == '\t' ||
                                                               output[emitted] == '\r' || output[emitted] == '\n')) ++emitted;
                        }
                    }
                    if (tag_seen && output.size() > emitted) {
                        pending_utf8.append(output.data() + emitted, output.size() - emitted);
                        emitted = output.size();
                        const std::string chunk = take_valid_utf8_prefix(pending_utf8);
                        if (!chunk.empty()) on_token(chunk);
                    }
                }
            }
            ++n_gen;
            if (step + 1 >= kMaxNewTokens) break;
            llama_batch_ext_clear(batch);
            const int32_t idx = llama_batch_ext_add_token(batch, 0, tok);
            if (idx < 0 || !llama_batch_ext_set_pos(batch, idx, &cur_pos) ||
                !llama_batch_ext_set_output_logits(batch, idx, true) ||
                llama_process(llm_ctx_, LLAMA_PROCESS_TYPE_DECODE, batch) != 0) {
                reset_kv(); res.error = "Qwen3-ASR decode step failed"; return res;
            }
            ++cur_pos;
        }
        res.raw_output = output;
        parse_asr_output(output, forced_lang, res.language, res.text);
        res.gen_tokens = n_gen;
        res.decode_ms = ms_since(t_pf_end);
    }
    res.latency_ms = ms_since(t_start);
    return res;
#endif
}

int64_t Qwen3AsrEngine::stream_begin(
    const std::string& locked_lang, const std::string& context, int unfixed_chunk_num, int unfixed_token_num
) {
#ifndef ENABLE_LLAMA_CPP
    (void)locked_lang; (void)context; (void)unfixed_chunk_num; (void)unfixed_token_num;
    return 0;
#else
    std::lock_guard<std::mutex> lock(mu_);
    if (!llm_ctx_ || !llm_vocab_) return 0;
    StreamSession next;
    next.active = true;
    next.stream_id = ++next_stream_id_;
    next.locked_lang = locked_lang;
    next.context = trim_ascii_ws(context);
    next.unfixed_chunk_num = std::max(0, unfixed_chunk_num);
    next.unfixed_token_num = std::max(0, unfixed_token_num);
    std::string prefix_str, suffix_str;
    build_prompt_strings(locked_lang, context, next.forced_lang, prefix_str, suffix_str);
    next.prefix_toks = llama_tokenize_str(llm_vocab_, prefix_str);
    next.suffix_toks = llama_tokenize_str(llm_vocab_, suffix_str);
    if (next.prefix_toks.empty() || next.suffix_toks.empty()) return 0;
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
    (void)stream_id; (void)committed_text; return false;
#else
    std::lock_guard<std::mutex> lock(mu_);
    if (!llm_ctx_ || !llm_vocab_ || !stream_.active || stream_.stream_id != stream_id) return false;
    const std::string clean = trim_ascii_ws(committed_text);
    if (clean.empty()) return false;
    std::string full_raw;
    if (!stream_.forced_lang.empty()) {
        size_t ws = 0;
        while (ws < stream_.raw_accum.size() && (stream_.raw_accum[ws] == ' ' || stream_.raw_accum[ws] == '\t')) ++ws;
        full_raw = stream_.raw_accum.substr(0, ws) + clean;
    } else {
        const size_t pos = stream_.raw_accum.find("<asr_text>");
        if (pos != std::string::npos) {
            size_t ws = pos + 10;
            while (ws < stream_.raw_accum.size() && (stream_.raw_accum[ws] == ' ' || stream_.raw_accum[ws] == '\t')) ++ws;
            full_raw = stream_.raw_accum.substr(0, ws) + clean;
        } else if (!stream_.last_lang.empty()) {
            full_raw = "language " + stream_.last_lang + "<asr_text>" + clean;
        } else {
            return false;
        }
    }
    auto toks = llama_tokenize_str(llm_vocab_, full_raw);
    if (toks.empty()) return false;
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
    if (stream_id == 0 || stream_.stream_id == stream_id) stream_ = StreamSession{};
#endif
}

Qwen3StreamStepStats Qwen3AsrEngine::stream_step(
    int64_t stream_id, const float* new_samples, size_t new_count, bool is_final,
    const std::function<void(const std::string&, const std::string&)>& on_partial,
    bool delta_is_vad_silence
) {
    Qwen3StreamStepStats st;
    st.stream_id = stream_id;
#ifndef ENABLE_LLAMA_CPP
    (void)new_samples; (void)new_count; (void)is_final; (void)on_partial; (void)delta_is_vad_silence;
    st.error = "llama.cpp disabled";
    return st;
#else
    std::lock_guard<std::mutex> lock(mu_);
    st.backend = encoder_backend_ + " + " + llm_backend_;
    if (!llm_ctx_ || !llm_vocab_) { st.error = "Qwen3-ASR not initialized"; return st; }
    if (!stream_.active || stream_.stream_id != stream_id) { st.error = "Stale or inactive Qwen3-ASR stream"; return st; }

    const auto t_step0 = std::chrono::steady_clock::now();
    // Silence-tail short-circuit when VAD hangover adds only silence after 2 identical steps
    if (is_final && stream_.step_count >= 2 && !stream_.last_full.empty() &&
        stream_.last_full == stream_.prev_step_full &&
        (delta_is_vad_silence || max_window_rms_20ms(new_samples, new_count) < kAsrSilenceDeltaPeakRms)) {
        st.step_index = stream_.step_count;
        st.audio_sec = static_cast<double>(stream_.pcm.size() + new_count) / 16000.0;
        st.language = stream_.last_lang;
        st.stable_text = st.full_text = stream_.last_full;
        st.cached_kv_tokens = stream_.kv_cached_tokens;
        st.total_ms = ms_since(t_step0);
        stream_ = StreamSession{};
        return st;
    }

    if (new_samples && new_count > 0 && stream_.pcm.size() < kMaxStreamPcmSamples) {
        const size_t take = std::min(new_count, kMaxStreamPcmSamples - stream_.pcm.size());
        std::vector<float> delta(new_samples, new_samples + take);
        stream_.hpf.process_inplace(delta.data(), delta.size());
        if (!stream_.agc_locked) {
            double active_e = 0.0, total_e = 0.0;
            size_t active_n = 0;
            for (size_t off = 0; off < delta.size(); off += 320) {
                const size_t n = std::min<size_t>(320, delta.size() - off);
                double e = 0.0;
                for (size_t i = 0; i < n; ++i) e += static_cast<double>(delta[off + i]) * delta[off + i];
                total_e += e;
                if (std::sqrt(e / static_cast<double>(n)) >= 0.004) { active_e += e; active_n += n; }
            }
            const double rms = (active_n >= 320)
                ? std::sqrt(active_e / static_cast<double>(active_n))
                : std::sqrt(total_e / std::max<size_t>(1, delta.size()));
            if (rms >= 1e-4) stream_.agc_gain = std::max(0.5f, std::min(6.0f, static_cast<float>(0.08 / rms)));
            if (active_n >= 4800 && stream_.pcm.size() + delta.size() >= 16000) stream_.agc_locked = true;
        }
        soft_limit_inplace(delta.data(), delta.size(), stream_.agc_gain);
        stream_.pcm.insert(stream_.pcm.end(), delta.begin(), delta.end());
    }

    st.step_index = stream_.step_count;
    st.audio_sec = static_cast<double>(stream_.pcm.size()) / 16000.0;
    if (stream_.pcm.size() < 400) { if (is_final) stream_ = StreamSession{}; return st; }

    // 1. Incremental Mel + 2s block-cached AudioEncoder
    float mel_max = -1e30f;
    const int mel_frames = mel_extractor_.update_raw_incremental(
        stream_.pcm.data(), stream_.pcm.size(), stream_.raw_log_mel, stream_.raw_mel_frames, mel_max);
    if (mel_frames <= 0) { if (is_final) stream_ = StreamSession{}; return st; }
    const int valid_frames = std::min(mel_frames, 3000);
    st.mel_frames = valid_frames;

    const int num_full_blocks = valid_frames / kStreamEncoderWindowFrames;
    int cached_audio_tokens = 0;
    for (const auto& b : stream_.completed_blocks) cached_audio_tokens += b.n_tokens;
    for (int b = static_cast<int>(stream_.completed_blocks.size()); b < num_full_blocks; ++b) {
        CachedEncBlock blk{b * kStreamEncoderWindowFrames, (b + 1) * kStreamEncoderWindowFrames, 0, {}};
        if (!encode_mel_block_raw(stream_.raw_log_mel, mel_max, blk.start_frame, blk.end_frame, blk.embd, blk.n_tokens, st.error)) {
            if (is_final) stream_ = StreamSession{};
            return st;
        }
        stream_.completed_blocks.push_back(std::move(blk));
    }
    const int open_start = num_full_blocks * kStreamEncoderWindowFrames;
    const int open_frames = valid_frames - open_start;
    std::vector<float> open_embd;
    int open_tokens = 0;
    if (open_frames > 0 && (is_final || num_full_blocks == 0 || open_frames >= 16)) {
        if (!encode_mel_block_raw(stream_.raw_log_mel, mel_max, open_start, valid_frames, open_embd, open_tokens, st.error)) {
            if (is_final) stream_ = StreamSession{};
            return st;
        }
    }
    int total_completed_tokens = 0;
    for (const auto& b : stream_.completed_blocks) total_completed_tokens += b.n_tokens;
    st.cached_audio_tokens = cached_audio_tokens;
    st.audio_tokens = total_completed_tokens + open_tokens;
    st.encoder_ms = ms_since(t_step0);

    // 2. Build UTF-8 / <asr_text> / committed-prefix-safe rollback prefix
    std::string rollback_prefix;
    std::vector<llama_token> rollback_toks;
    const bool has_committed = !stream_.committed_raw_prefix.empty();
    const bool already_converged = stream_.step_count >= 2 && !stream_.last_full.empty() && stream_.last_full == stream_.prev_step_full;
    const bool allow_final_redecode = is_final && st.audio_sec <= 4.0 && !has_committed && !already_converged;
    const bool lid_ready = !stream_.forced_lang.empty() || has_committed || st.audio_sec >= 2.8;
    if (is_final && st.audio_sec <= 8.5 && has_committed) {
        rollback_prefix = stream_.committed_raw_prefix;
        rollback_toks = stream_.committed_toks;
    } else if (!allow_final_redecode && lid_ready && stream_.step_count >= stream_.unfixed_chunk_num && !stream_.raw_accum.empty()) {
        const auto fallback_ids = stream_.raw_tok_ids.empty() ? llama_tokenize_str(llm_vocab_, stream_.raw_accum) : std::vector<llama_token>{};
        const auto& prev_ids = !stream_.raw_tok_ids.empty() ? stream_.raw_tok_ids : fallback_ids;
        for (int k = stream_.unfixed_token_num;; ++k) {
            if (prev_ids.size() <= static_cast<size_t>(k)) { rollback_prefix.clear(); rollback_toks.clear(); break; }
            const size_t keep_n = prev_ids.size() - static_cast<size_t>(k);
            std::string cand;
            for (size_t i = 0; i < keep_n; ++i) {
                char piece[256];
                const int32_t n = llama_token_to_piece(llm_vocab_, prev_ids[i], piece, sizeof(piece), 0, true);
                if (n > 0) cand.append(piece, static_cast<size_t>(n));
            }
            std::string chk = cand;
            if (take_valid_utf8_prefix(chk).size() == cand.size()) {
                if (!stream_.forced_lang.empty() || cand.find("<asr_text>") != std::string::npos) {
                    rollback_prefix = std::move(cand);
                    rollback_toks.assign(prev_ids.begin(), prev_ids.begin() + static_cast<ptrdiff_t>(keep_n));
                }
                break;
            }
        }
    }
    if (has_committed && (rollback_prefix.size() < stream_.committed_raw_prefix.size() ||
        rollback_prefix.compare(0, stream_.committed_raw_prefix.size(), stream_.committed_raw_prefix) != 0)) {
        rollback_prefix = stream_.committed_raw_prefix;
        rollback_toks = stream_.committed_toks;
    }

    const int step_budget = is_final ? kMaxNewTokens : std::min(kMaxNewTokens, std::max(kStreamStepMaxTokens, 96));
    const size_t n_ctx = static_cast<size_t>(llama_n_ctx_seq(llm_ctx_));
    const size_t base_prompt = stream_.prefix_toks.size() + static_cast<size_t>(st.audio_tokens) + stream_.suffix_toks.size();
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
            rollback_prefix.clear(); rollback_toks.clear();
        }
    }

    // 3. LLM prefill + incremental decode (is_final preempts MT; speculative partials wait politely)
    const auto t_lock0 = std::chrono::steady_clock::now();
    {
        AsrExecLockGuard llm_lock(is_final);
        const auto t_llm0 = std::chrono::steady_clock::now();
        st.lock_wait_ms = std::chrono::duration_cast<std::chrono::milliseconds>(t_llm0 - t_lock0).count();

        llama_memory_t mem = llama_get_memory(llm_ctx_);
        auto fail_kv = [&](const char* msg) -> Qwen3StreamStepStats {
            if (mem) llama_memory_clear(mem, true);
            cached_prefix_tokens_.clear();
            stream_.kv_prefix_ready = false;
            stream_.kv_committed_blocks = 0;
            stream_.kv_cached_tokens = 0;
            st.error = msg;
            if (is_final) stream_ = StreamSession{};
            return st;
        };

        std::unique_ptr<llama_batch_ext, decltype(&llama_batch_ext_free)> storage(llama_batch_ext_init(llm_ctx_), &llama_batch_ext_free);
        llama_batch_ext* batch = storage.get();
        if (!batch) return fail_kv("llama_batch_ext_init failed");
        const size_t cap = static_cast<size_t>(llama_n_batch(llm_ctx_));

        llama_pos cur_pos = 0;
        if (stream_.kv_prefix_ready && mem && stream_.kv_cached_tokens > 0 &&
            llama_memory_seq_rm(mem, 0, static_cast<llama_pos>(stream_.kv_cached_tokens), -1)) {
            cur_pos = static_cast<llama_pos>(stream_.kv_cached_tokens);
            st.cached_kv_tokens = stream_.kv_cached_tokens;
        } else {
            if (mem) llama_memory_clear(mem, true);
            cached_prefix_tokens_.clear();
            stream_.kv_prefix_ready = false;
            stream_.kv_committed_blocks = 0;
            stream_.kv_cached_tokens = 0;
            st.cached_kv_tokens = 0;
        }

        if (!stream_.kv_prefix_ready) {
            if (!submit_tokens_batch(batch, cap, cur_pos, stream_.prefix_toks, false)) return fail_kv("Stream prefix prefill failed");
            cached_prefix_tokens_ = stream_.prefix_toks;
            stream_.kv_cached_tokens = static_cast<int>(cur_pos);
            stream_.kv_committed_blocks = 0;
            stream_.kv_prefix_ready = true;
        }
        while (stream_.kv_committed_blocks < stream_.completed_blocks.size()) {
            const auto& blk = stream_.completed_blocks[stream_.kv_committed_blocks];
            if (!submit_embds_batch(batch, cap, cur_pos, blk.embd.data(), static_cast<size_t>(blk.n_tokens))) {
                return fail_kv("Stream cached block prefill failed");
            }
            stream_.kv_cached_tokens += blk.n_tokens;
            ++stream_.kv_committed_blocks;
        }
        if (open_tokens > 0 && !submit_embds_batch(batch, cap, cur_pos, open_embd.data(), static_cast<size_t>(open_tokens))) {
            return fail_kv("Stream open audio prefill failed");
        }
        if (!submit_tokens_batch(batch, cap, cur_pos, stream_.suffix_toks, rollback_toks.empty())) {
            return fail_kv("Stream suffix prefill failed");
        }
        if (!rollback_toks.empty() && !submit_tokens_batch(batch, cap, cur_pos, rollback_toks, true)) {
            return fail_kv("Stream rollback prefill failed");
        }

        const auto t_pf_end = std::chrono::steady_clock::now();
        st.prefill_ms = std::chrono::duration_cast<std::chrono::milliseconds>(t_pf_end - t_llm0).count();
        if (!greedy_sampler_) return fail_kv("Sampler init failed");
        llama_sampler_reset(greedy_sampler_);

        std::string dummy_lang, stable_display, gen_text, live_raw = rollback_prefix, last_emitted;
        parse_asr_output(rollback_prefix, stream_.forced_lang, dummy_lang, stable_display);
        std::vector<llama_token> next_ids = rollback_toks;
        next_ids.reserve(rollback_toks.size() + static_cast<size_t>(step_budget));
        const bool emit_partials = on_partial && !(allow_final_redecode && !stream_.last_full.empty());

        for (int d = 0; d < step_budget; ++d) {
            const llama_token tok = llama_sampler_sample(greedy_sampler_, llm_ctx_, -1);
            if (is_asr_eog(tok)) break;
            next_ids.push_back(tok);
            char piece[256];
            const int32_t n = llama_token_to_piece(llm_vocab_, tok, piece, sizeof(piece), 0, true);
            if (n > 0) {
                gen_text.append(piece, static_cast<size_t>(n));
                live_raw.append(piece, static_cast<size_t>(n));
                if (emit_partials) {
                    std::string chk = live_raw, valid_raw = take_valid_utf8_prefix(chk);
                    if (chk.empty() && (!stream_.forced_lang.empty() || valid_raw.find("<asr_text>") != std::string::npos)) {
                        std::string live_lang, live_full;
                        parse_asr_output(valid_raw, stream_.forced_lang, live_lang, live_full);
                        const std::string live_u = (live_full.size() >= stable_display.size() &&
                            live_full.compare(0, stable_display.size(), stable_display) == 0)
                            ? live_full.substr(stable_display.size()) : live_full;
                        if (live_u != last_emitted && (!stable_display.empty() || !live_u.empty())) {
                            last_emitted = live_u;
                            on_partial(stable_display, live_u);
                        }
                    }
                }
            }
            if (d + 1 >= step_budget) break;
            llama_batch_ext_clear(batch);
            const int32_t idx = llama_batch_ext_add_token(batch, 0, tok);
            if (idx < 0 || !llama_batch_ext_set_pos(batch, idx, &cur_pos) ||
                !llama_batch_ext_set_output_logits(batch, idx, true) ||
                llama_process(llm_ctx_, LLAMA_PROCESS_TYPE_DECODE, batch) != 0) return fail_kv("Stream decode failed");
            ++cur_pos;
        }

        stream_.raw_accum = rollback_prefix + gen_text;
        stream_.raw_tok_ids = std::move(next_ids);
        ++stream_.step_count;
        st.stable_text = stable_display;
        parse_asr_output(stream_.raw_accum, stream_.forced_lang, st.language, st.full_text);
        st.unstable_text = (st.full_text.size() >= st.stable_text.size() &&
            st.full_text.compare(0, st.stable_text.size(), st.stable_text) == 0)
            ? st.full_text.substr(st.stable_text.size()) : st.full_text;
        stream_.last_lang = st.language;
        stream_.last_stable = st.stable_text;
        stream_.last_unstable = st.unstable_text;
        stream_.prev_step_full = stream_.last_full;
        stream_.last_full = st.full_text;
        st.decode_ms = ms_since(t_pf_end);

        if (is_final) {
            if (mem && !stream_.prefix_toks.empty() &&
                llama_memory_seq_rm(mem, 0, static_cast<llama_pos>(stream_.prefix_toks.size()), -1)) {
                cached_prefix_tokens_ = stream_.prefix_toks;
            } else {
                if (mem) llama_memory_clear(mem, true);
                cached_prefix_tokens_.clear();
            }
            stream_ = StreamSession{};
        }
    }
    st.total_ms = ms_since(t_step0);
    return st;
#endif
}

}  // namespace offline_ai
