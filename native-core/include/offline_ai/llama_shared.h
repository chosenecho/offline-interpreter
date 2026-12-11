#pragma once

#include <algorithm>
#include <atomic>
#include <condition_variable>
#include <limits>
#include <mutex>
#include <string>
#include <sys/stat.h>
#include <vector>

#ifdef ENABLE_LLAMA_CPP
#include "ggml-cpu.h"
#include "llama.h"
#endif

namespace offline_ai {

inline bool file_exists(const std::string& path) {
    struct stat st {};
    return !path.empty() && stat(path.c_str(), &st) == 0 && S_ISREG(st.st_mode);
}

inline void ensure_dir_exists(const std::string& path) {
    struct stat st {};
    if (!path.empty() && stat(path.c_str(), &st) != 0) mkdir(path.c_str(), 0755);
}

inline std::string trim_ascii_ws(const std::string& s) {
    const size_t a = s.find_first_not_of(" \t\r\n");
    return a == std::string::npos ? "" : s.substr(a, s.find_last_not_of(" \t\r\n") - a + 1);
}

inline std::string take_valid_utf8_prefix(std::string& pending) {
    size_t valid = 0;
    const size_t n = pending.size();
    while (valid < n) {
        const unsigned char c = static_cast<unsigned char>(pending[valid]);
        const size_t need = (c & 0x80) == 0 ? 1 : (c & 0xE0) == 0xC0 ? 2 : (c & 0xF0) == 0xE0 ? 3 : (c & 0xF8) == 0xF0 ? 4 : 0;
        if (need == 0) { ++valid; continue; }
        if (valid + need > n) break;
        valid += need;
    }
    if (valid == 0) return "";
    std::string out = pending.substr(0, valid);
    pending.erase(0, valid);
    return out;
}

inline std::string strip_think_block(const std::string& raw) {
    std::string out = raw;
    for (size_t p1 = out.find("<think>"); p1 != std::string::npos; p1 = out.find("<think>")) {
        const size_t p2 = out.find("</think>", p1 + 7);
        if (p2 != std::string::npos) out.erase(p1, p2 + 8 - p1);
        else { out.erase(p1); break; }
    }
    return trim_ascii_ws(out);
}

// Shared CPU LLM execution mutex + cooperative ASR preemption signal.
inline std::mutex& llama_exec_mu() { static std::mutex mu; return mu; }
inline std::atomic<int>& llama_asr_waiting() { static std::atomic<int> w{0}; return w; }
inline std::condition_variable& llama_turn_cv() { static std::condition_variable cv; return cv; }

#ifdef ENABLE_LLAMA_CPP
inline void ensure_llama_backend_init() {
    static std::once_flag once;
    std::call_once(once, []() { llama_backend_init(); });
}

inline std::vector<llama_token> llama_tokenize_str(const llama_vocab* vocab, const std::string& s) {
    if (!vocab || s.empty() || s.size() > static_cast<size_t>(std::numeric_limits<int32_t>::max()) - 32) return {};
    std::vector<llama_token> toks(s.size() + 32);
    int32_t n = llama_tokenize(vocab, s.c_str(), static_cast<int32_t>(s.size()),
                               toks.data(), static_cast<int32_t>(toks.size()), false, true);
    if (n < 0) {
        if (n == std::numeric_limits<int32_t>::min()) return {};
        toks.resize(static_cast<size_t>(-n) + 8);
        n = llama_tokenize(vocab, s.c_str(), static_cast<int32_t>(s.size()),
                           toks.data(), static_cast<int32_t>(toks.size()), false, true);
    }
    if (n <= 0) return {};
    toks.resize(static_cast<size_t>(n));
    return toks;
}

// Shared dual ggml_threadpool reused by Qwen3-ASR & Hy-MT3 under llama_exec_mu() (0% idle CPU via pause_now).
class SharedLlamaThreadpool {
public:
    static SharedLlamaThreadpool& instance() { static SharedLlamaThreadpool mgr; return mgr; }

    void acquire(int desired_dec, int desired_pf, ggml_threadpool_t& out_dec, ggml_threadpool_t& out_pf,
                 int& out_dec_cap, int& out_pf_cap) {
        std::lock_guard<std::mutex> lk(mu_);
        const int n_dec = std::max(1, std::min(4, desired_dec));
        const int n_pf = std::max(n_dec, std::min(8, desired_pf));
        if (!tp_decode_) {
            auto tpp = ggml_threadpool_params_default(n_dec);
            tpp.poll = 4;
            tpp.prio = GGML_SCHED_PRIO_NORMAL;
            tpp.paused = true;
            tp_decode_ = ggml_threadpool_new(&tpp);
            dec_threads_ = tp_decode_ ? n_dec : 0;
        }
        if (!tp_prefill_) {
            if (n_pf == dec_threads_ && tp_decode_) {
                tp_prefill_ = tp_decode_;
                pf_threads_ = dec_threads_;
                shared_same_ = true;
            } else {
                auto tpp = ggml_threadpool_params_default(n_pf);
                tpp.poll = 0;
                tpp.prio = GGML_SCHED_PRIO_NORMAL;
                tpp.paused = true;
                tp_prefill_ = ggml_threadpool_new(&tpp);
                pf_threads_ = tp_prefill_ ? n_pf : 0;
                shared_same_ = false;
            }
        }
        if (tp_decode_ || tp_prefill_) ++ref_count_;
        out_dec = tp_decode_;
        out_pf = tp_prefill_ ? tp_prefill_ : tp_decode_;
        out_dec_cap = dec_threads_;
        out_pf_cap = pf_threads_ > 0 ? pf_threads_ : dec_threads_;
    }

    int decode_capacity() const { std::lock_guard<std::mutex> lk(mu_); return dec_threads_; }
    int prefill_capacity() const { std::lock_guard<std::mutex> lk(mu_); return pf_threads_ > 0 ? pf_threads_ : dec_threads_; }

    void pause_now() {
        std::lock_guard<std::mutex> lk(mu_);
        if (tp_decode_) ggml_threadpool_pause(tp_decode_);
        if (tp_prefill_ && !shared_same_) ggml_threadpool_pause(tp_prefill_);
    }

    void release() {
        ggml_threadpool_t fdec = nullptr, fpf = nullptr;
        {
            std::lock_guard<std::mutex> lk(mu_);
            if (ref_count_ > 0 && --ref_count_ == 0) {
                fdec = tp_decode_;
                fpf = shared_same_ ? nullptr : tp_prefill_;
                tp_decode_ = tp_prefill_ = nullptr;
                dec_threads_ = pf_threads_ = 0;
                shared_same_ = false;
            }
        }
        if (fdec) ggml_threadpool_free(fdec);
        if (fpf) ggml_threadpool_free(fpf);
    }

private:
    mutable std::mutex mu_;
    ggml_threadpool_t tp_decode_ = nullptr, tp_prefill_ = nullptr;
    int dec_threads_ = 0, pf_threads_ = 0, ref_count_ = 0;
    bool shared_same_ = false;
};

inline void llama_set_clamped_threads(llama_context* ctx, bool tp_attached, int dec_t, int pf_t) {
    if (!ctx) return;
    const int dcap = tp_attached ? SharedLlamaThreadpool::instance().decode_capacity() : 8;
    const int pcap = tp_attached ? SharedLlamaThreadpool::instance().prefill_capacity() : 8;
    llama_set_n_threads(ctx, std::max(1, std::min(dcap > 0 ? dcap : 8, dec_t)),
                        std::max(1, std::min(pcap > 0 ? pcap : 8, pf_t)));
}

inline llama_context* llama_create_ctx_with_shared_tp(
    llama_model* model, uint32_t n_ctx, int dec_t, int pf_t, bool& tp_attached
) {
    int dcap = 0, pcap = 0;
    ggml_threadpool_t dtp = nullptr, ptp = nullptr;
    {
        std::lock_guard<std::mutex> lk(llama_exec_mu());
        SharedLlamaThreadpool::instance().acquire(dec_t, pf_t, dtp, ptp, dcap, pcap);
    }
    auto cp = llama_context_default_params();
    cp.n_ctx = n_ctx;
    cp.n_batch = 256;
    cp.n_ubatch = 256;
    cp.n_threads = (dtp && dcap > 0) ? std::min(dec_t, dcap) : dec_t;
    cp.n_threads_batch = (ptp && pcap > 0) ? std::min(pf_t, pcap) : pf_t;
    cp.flash_attn_type = LLAMA_FLASH_ATTN_TYPE_ENABLED;
    llama_context* ctx = llama_init_from_model(model, cp);
    if (!ctx) {
        if (dtp || ptp) { std::lock_guard<std::mutex> lk(llama_exec_mu()); SharedLlamaThreadpool::instance().release(); }
        return nullptr;
    }
    if (dtp || ptp) {
        std::lock_guard<std::mutex> lk(llama_exec_mu());
        llama_attach_threadpool(ctx, dtp, ptp);
        tp_attached = true;
    }
    return ctx;
}

inline void llama_destroy_ctx_with_shared_tp(llama_context*& ctx, bool& tp_attached) {
    if (ctx) {
        if (tp_attached) { std::lock_guard<std::mutex> lk(llama_exec_mu()); llama_detach_threadpool(ctx); }
        llama_free(ctx);
        ctx = nullptr;
    }
    if (tp_attached) {
        std::lock_guard<std::mutex> lk(llama_exec_mu());
        SharedLlamaThreadpool::instance().release();
        tp_attached = false;
    }
}
#endif

class AsrExecLockGuard {
public:
    explicit AsrExecLockGuard(bool preempt_mt = true) : preempt_(preempt_mt) {
        if (preempt_) llama_asr_waiting().fetch_add(1, std::memory_order_acq_rel);
        lock_ = std::unique_lock<std::mutex>(llama_exec_mu());
    }
    ~AsrExecLockGuard() {
        if (!lock_.owns_lock()) return;
        const int rem = preempt_ ? (llama_asr_waiting().fetch_sub(1, std::memory_order_acq_rel) - 1)
                                 : llama_asr_waiting().load(std::memory_order_acquire);
#ifdef ENABLE_LLAMA_CPP
        if (rem <= 0) SharedLlamaThreadpool::instance().pause_now();
#else
        (void)rem;
#endif
        lock_.unlock();
        if (preempt_) llama_turn_cv().notify_all();
    }
    AsrExecLockGuard(const AsrExecLockGuard&) = delete;
    AsrExecLockGuard& operator=(const AsrExecLockGuard&) = delete;

private:
    bool preempt_ = true;
    std::unique_lock<std::mutex> lock_;
};

}  // namespace offline_ai
