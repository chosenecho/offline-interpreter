#pragma once

#include <atomic>
#include <condition_variable>
#include <mutex>
#include <string>
#include <sys/stat.h>

#ifdef ENABLE_LLAMA_CPP
#include "llama.h"
#endif

namespace offline_ai {

inline bool file_exists(const std::string& path) {
    if (path.empty()) return false;
    struct stat st {};
    return stat(path.c_str(), &st) == 0 && S_ISREG(st.st_mode);
}

inline void ensure_dir_exists(const std::string& path) {
    if (path.empty()) return;
    struct stat st {};
    if (stat(path.c_str(), &st) != 0) {
        mkdir(path.c_str(), 0755);
    }
}

inline std::string trim_ascii_ws(const std::string& s) {
    const size_t first = s.find_first_not_of(" \t\r\n");
    if (first == std::string::npos) return "";
    const size_t last = s.find_last_not_of(" \t\r\n");
    return s.substr(first, last - first + 1);
}

inline std::string take_valid_utf8_prefix(std::string& pending) {
    if (pending.empty()) return "";
    size_t valid_len = 0;
    const size_t n = pending.size();
    while (valid_len < n) {
        const unsigned char c = static_cast<unsigned char>(pending[valid_len]);
        size_t need = 1;
        if ((c & 0x80) == 0) need = 1;
        else if ((c & 0xE0) == 0xC0) need = 2;
        else if ((c & 0xF0) == 0xE0) need = 3;
        else if ((c & 0xF8) == 0xF0) need = 4;
        else {
            valid_len += 1;
            continue;
        }
        if (valid_len + need > n) break;
        valid_len += need;
    }
    if (valid_len == 0) return "";
    std::string out = pending.substr(0, valid_len);
    pending.erase(0, valid_len);
    return out;
}

inline std::string strip_think_block(const std::string& raw) {
    std::string out = raw;
    const std::string open_tag = "<think>";
    const std::string close_tag = "</think>";
    size_t p1 = out.find(open_tag);
    while (p1 != std::string::npos) {
        const size_t p2 = out.find(close_tag, p1 + open_tag.size());
        if (p2 != std::string::npos) {
            out.erase(p1, (p2 + close_tag.size()) - p1);
        } else {
            out.erase(p1);
            break;
        }
        p1 = out.find(open_tag);
    }
    return trim_ascii_ws(out);
}

// Shared CPU LLM execution mutex so Qwen3-ASR-0.6B and Hy-MT3-1.8B do not thrash big-core RAM bandwidth.
// Cooperative preemption: ASR signals llama_asr_waiting() before locking; Translator checks it between
// single decode tokens (~20ms) and yields llama_exec_mu() while keeping its KV cache intact.
inline std::mutex& llama_exec_mu() {
    static std::mutex mu;
    return mu;
}

inline std::atomic<int>& llama_asr_waiting() {
    static std::atomic<int> waiting{0};
    return waiting;
}

inline std::condition_variable& llama_turn_cv() {
    static std::condition_variable cv;
    return cv;
}

class AsrExecLockGuard {
public:
    AsrExecLockGuard() {
        llama_asr_waiting().fetch_add(1, std::memory_order_acq_rel);
        lock_ = std::unique_lock<std::mutex>(llama_exec_mu());
    }
    ~AsrExecLockGuard() {
        if (lock_.owns_lock()) {
            llama_asr_waiting().fetch_sub(1, std::memory_order_acq_rel);
            lock_.unlock();
            llama_turn_cv().notify_all();
        }
    }
    AsrExecLockGuard(const AsrExecLockGuard&) = delete;
    AsrExecLockGuard& operator=(const AsrExecLockGuard&) = delete;

private:
    std::unique_lock<std::mutex> lock_;
};

#ifdef ENABLE_LLAMA_CPP
inline void ensure_llama_backend_init() {
    static std::once_flag once;
    std::call_once(once, []() {
        llama_backend_init();
    });
}
#endif

}  // namespace offline_ai
