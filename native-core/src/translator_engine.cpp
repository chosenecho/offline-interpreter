#include "offline_ai/translator_engine.h"

#include <algorithm>
#include <chrono>

#include "offline_ai/platform_hooks.h"

namespace offline_ai {

TranslatorEngine::~TranslatorEngine() { release(); }

void TranslatorEngine::release() {
    std::lock_guard<std::mutex> lock(mu_);
#ifdef ENABLE_LLAMA_CPP
    if (greedy_sampler_) { llama_sampler_free(greedy_sampler_); greedy_sampler_ = nullptr; }
    if (temp_sampler_) { llama_sampler_free(temp_sampler_); temp_sampler_ = nullptr; }
    temp_sampler_val_ = -1.0f;
    llama_destroy_ctx_with_shared_tp(ctx_, tp_attached_);
    if (model_) { llama_model_free(model_); model_ = nullptr; trim_native_heap(); }
    vocab_ = nullptr;
    last_prompt_tokens_.clear();
#endif
    lru_map_.clear();
    lru_list_.clear();
    backend_ = "none";
}

void TranslatorEngine::clear_cache() {
    std::lock_guard<std::mutex> lock(mu_);
    lru_map_.clear();
    lru_list_.clear();
}

void TranslatorEngine::set_threads(int decode_threads, int prefill_threads) {
    std::lock_guard<std::mutex> lock(mu_);
#ifdef ENABLE_LLAMA_CPP
    llama_set_clamped_threads(ctx_, tp_attached_, decode_threads, prefill_threads);
#else
    (void)decode_threads; (void)prefill_threads;
#endif
}

bool TranslatorEngine::lookup_cache_locked(const std::string& key, std::string& out) {
    auto it = lru_map_.find(key);
    if (it == lru_map_.end()) return false;
    lru_list_.splice(lru_list_.begin(), lru_list_, it->second);
    out = it->second->second;
    return true;
}

void TranslatorEngine::put_cache_locked(const std::string& key, const std::string& val) {
    if (key.size() > kMaxCachePromptBytes || val.empty()) return;
    if (auto it = lru_map_.find(key); it != lru_map_.end()) {
        it->second->second = val;
        lru_list_.splice(lru_list_.begin(), lru_list_, it->second);
        return;
    }
    lru_list_.emplace_front(key, val);
    lru_map_[key] = lru_list_.begin();
    while (lru_list_.size() > kMaxShortCacheEntries) {
        lru_map_.erase(lru_list_.back().first);
        lru_list_.pop_back();
    }
}

bool TranslatorEngine::init(
    const std::string& gguf_path, int decode_threads, int prefill_threads, int context_len, std::string& err
) {
    release();
    std::lock_guard<std::mutex> lock(mu_);
#ifndef ENABLE_LLAMA_CPP
    (void)gguf_path; (void)decode_threads; (void)prefill_threads; (void)context_len;
    err = "llama.cpp disabled at build time";
    return false;
#else
    if (!file_exists(gguf_path)) { err = "Translator GGUF not found: " + gguf_path; return false; }
    PlatformHooks::instance().apply_thread_qos(ThreadQosClass::UserInteractive);
    const auto t0 = std::chrono::steady_clock::now();
    ensure_llama_backend_init();

    const int dec_t = decode_threads > 0 ? decode_threads : 2;
    const int pf_t = prefill_threads > 0 ? prefill_threads : 4;
    const int n_ctx = context_len > 0 ? context_len : 512;

    auto mparams = llama_model_default_params();
    mparams.n_gpu_layers = 0;
    mparams.load_mode = LLAMA_LOAD_MODE_NONE;
    model_ = llama_model_load_from_file(gguf_path.c_str(), mparams);
    if (!model_) { err = "Failed to load GGUF model: " + gguf_path; return false; }
    if (!(ctx_ = llama_create_ctx_with_shared_tp(model_, static_cast<uint32_t>(n_ctx), dec_t, pf_t, tp_attached_))) {
        llama_model_free(model_);
        model_ = nullptr;
        err = "Failed to create llama_context";
        return false;
    }

    vocab_ = llama_model_get_vocab(model_);
    greedy_sampler_ = llama_sampler_chain_init(llama_sampler_chain_default_params());
    if (greedy_sampler_) {
        llama_sampler_chain_add(greedy_sampler_, llama_sampler_init_penalties(llama_vocab_n_tokens(vocab_), 64, 1.05f, 0.0f, 0.0f));
        llama_sampler_chain_add(greedy_sampler_, llama_sampler_init_greedy());
    }
#if defined(__aarch64__)
    backend_ = "llama-cpp-kleidiai";
#elif defined(__x86_64__)
    backend_ = "llama-cpp-avx2";
#else
    backend_ = "llama-cpp-cpu";
#endif
    trim_native_heap();
    const int64_t init_ms = std::chrono::duration_cast<std::chrono::milliseconds>(std::chrono::steady_clock::now() - t0).count();
    log_info("Translator", "[InitTiming] Hy-MT3=%lldms (dec_t=%d pf_t=%d n_ctx=%d)",
             static_cast<long long>(init_ms), dec_t, pf_t, n_ctx);
    return true;
#endif
}

TranslateResult TranslatorEngine::translate(
    const std::string& prompt, float temperature, int max_tokens, const std::function<void(const std::string&)>& on_token
) {
    TranslateResult res;
#ifndef ENABLE_LLAMA_CPP
    (void)prompt; (void)temperature; (void)max_tokens; (void)on_token;
    res.error = "llama.cpp disabled";
    return res;
#else
    std::lock_guard<std::mutex> lock(mu_);
    if (!ctx_ || !model_ || !vocab_) { res.error = "Translator not initialized"; return res; }
    res.backend = backend_;

    if (temperature <= 0.01f && prompt.size() <= kMaxCachePromptBytes) {
        std::string cached;
        if (lookup_cache_locked(prompt, cached)) {
            res.text = cached;
            res.cache_hit = true;
            if (on_token && !cached.empty()) on_token(cached);
            return res;
        }
    }

    std::unique_lock<std::mutex> llm_lock(llama_exec_mu());
    struct TpIdlePauseGuard {
        ~TpIdlePauseGuard() {
            if (llama_asr_waiting().load(std::memory_order_acquire) <= 0) SharedLlamaThreadpool::instance().pause_now();
        }
    } tp_pause_guard;
    llama_turn_cv().wait(llm_lock, []() { return llama_asr_waiting().load(std::memory_order_acquire) == 0; });

    const std::string formatted = "<｜hy_begin▁of▁sentence｜><｜hy_User｜>" + prompt + "<｜hy_Assistant｜>";
    auto tokens = llama_tokenize_str(vocab_, formatted);
    if (tokens.empty()) { res.error = "llama_tokenize failed"; return res; }
    const int64_t n_prompt = static_cast<int64_t>(tokens.size());

    llama_memory_t mem = llama_get_memory(ctx_);
    const uint32_t ctx_cap = llama_n_ctx(ctx_);
    if (static_cast<uint32_t>(tokens.size()) >= ctx_cap) {
        last_prompt_tokens_.clear();
        if (mem) llama_memory_clear(mem, true);
        res.error = "Prompt exceeds translator context window (" + std::to_string(tokens.size()) + " >= " + std::to_string(ctx_cap) + ")";
        return res;
    }

    size_t n_common = 0;
    const size_t max_c = std::min(last_prompt_tokens_.size(), tokens.size());
    while (n_common < max_c && last_prompt_tokens_[n_common] == tokens[n_common]) ++n_common;
    if (n_common >= tokens.size()) n_common = tokens.size() - 1;
    if (mem) {
        if (n_common > 0 && !llama_memory_seq_rm(mem, 0, static_cast<llama_pos>(n_common), -1)) {
            llama_memory_clear(mem, true);
            n_common = 0;
        } else if (n_common == 0) {
            llama_memory_clear(mem, true);
        }
    } else {
        n_common = 0;
    }

    llama_sampler* smpl = greedy_sampler_;
    if (temperature > 0.01f) {
        if (!temp_sampler_ || std::abs(temp_sampler_val_ - temperature) > 1e-4f) {
            if (temp_sampler_) llama_sampler_free(temp_sampler_);
            temp_sampler_ = llama_sampler_chain_init(llama_sampler_chain_default_params());
            if (temp_sampler_) {
                llama_sampler_chain_add(temp_sampler_, llama_sampler_init_top_k(20));
                llama_sampler_chain_add(temp_sampler_, llama_sampler_init_top_p(0.6f, 1));
                llama_sampler_chain_add(temp_sampler_, llama_sampler_init_penalties(llama_vocab_n_tokens(vocab_), 64, 1.05f, 0.0f, 0.0f));
                llama_sampler_chain_add(temp_sampler_, llama_sampler_init_temp(temperature));
                llama_sampler_chain_add(temp_sampler_, llama_sampler_init_dist(42));
                temp_sampler_val_ = temperature;
            }
        }
        smpl = temp_sampler_;
    }
    if (!smpl) { res.error = "llama_sampler unavailable"; return res; }
    llama_sampler_reset(smpl);

    const auto t_start = std::chrono::steady_clock::now();
    {
        ScopedTrace tr("MtPrefill");
        const size_t cap = std::max<size_t>(1, static_cast<size_t>(llama_n_batch(ctx_)));
        auto decode_range = [&](size_t start_idx) -> bool {
            for (size_t off = start_idx; off < tokens.size();) {
                const size_t chunk = std::min(tokens.size() - off, cap);
                if (llama_decode(ctx_, llama_batch_get_one(tokens.data() + off, static_cast<int32_t>(chunk))) != 0) return false;
                off += chunk;
            }
            return true;
        };
        if (!decode_range(n_common)) {
            const bool retry = n_common > 0;
            n_common = 0;
            last_prompt_tokens_.clear();
            if (mem) llama_memory_clear(mem, true);
            if (!retry || !decode_range(0)) { res.error = "llama_decode failed"; return res; }
        }
    }
    const int64_t prefill_ms = std::chrono::duration_cast<std::chrono::milliseconds>(std::chrono::steady_clock::now() - t_start).count();

    std::string output, pending_utf8;
    const int limit = max_tokens > 0 ? max_tokens : 160;
    int n_gen = 0;
    bool decode_ok = true;
    {
        ScopedTrace tr("MtDecode");
        for (int i = 0; i < limit; ++i) {
            if (llama_asr_waiting().load(std::memory_order_acquire) > 0) {
                llama_turn_cv().wait(llm_lock, []() { return llama_asr_waiting().load(std::memory_order_acquire) == 0; });
            }
            llama_token tok = llama_sampler_sample(smpl, ctx_, -1);
            if (llama_vocab_is_eog(vocab_, tok)) break;
            char piece[256];
            const int32_t n = llama_token_to_piece(vocab_, tok, piece, sizeof(piece), 0, true);
            if (n > 0) {
                output.append(piece, static_cast<size_t>(n));
                if (on_token) {
                    pending_utf8.append(piece, static_cast<size_t>(n));
                    const std::string chunk = take_valid_utf8_prefix(pending_utf8);
                    if (!chunk.empty()) on_token(chunk);
                }
            }
            ++n_gen;
            if (i + 1 >= limit) break;
            if (llama_decode(ctx_, llama_batch_get_one(&tok, 1)) != 0) {
                decode_ok = false;
                res.error = "llama_decode failed";
                break;
            }
        }
    }

    if (decode_ok) {
        last_prompt_tokens_ = std::move(tokens);
        if (temperature <= 0.01f && !output.empty() && prompt.size() <= kMaxCachePromptBytes) put_cache_locked(prompt, output);
    } else {
        last_prompt_tokens_.clear();
        if (mem) llama_memory_clear(mem, true);
    }

    const int64_t total_ms = std::chrono::duration_cast<std::chrono::milliseconds>(std::chrono::steady_clock::now() - t_start).count();
    res.text = output;
    res.prefill_ms = prefill_ms;
    res.decode_ms = std::max<int64_t>(1, total_ms - prefill_ms);
    res.prompt_tokens = n_prompt;
    res.cached_tokens = static_cast<int64_t>(n_common);
    res.gen_tokens = n_gen;
    res.total_ms = total_ms;
    return res;
#endif
}

}  // namespace offline_ai
