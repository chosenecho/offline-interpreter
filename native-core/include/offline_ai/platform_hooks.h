#pragma once

#include <chrono>
#include <cstdarg>
#include <cstdint>
#include <cstdio>
#include <cstring>
#include <functional>
#include <mutex>
#include <string>

#if defined(__linux__) || defined(__OHOS__) || defined(__ANDROID__)
#include <time.h>
#endif
#if defined(__OHOS__) || defined(__GLIBC__)
#include <malloc.h>
#endif

namespace offline_ai {

enum class ThreadQosClass : int { Background = 0, Utility = 1, Default = 2, UserInitiated = 3, UserInteractive = 4 };

struct ProcessPerfSnapshot {
    int64_t wall_ms = 0, proc_cpu_ms = 0, rss_kb = 0;
};

class PlatformHooks {
public:
    using QosSetter = std::function<void(ThreadQosClass)>;
    using TraceStartFn = std::function<void(const char*)>;
    using TraceFinishFn = std::function<void()>;
    using LogFn = std::function<void(int level, const char* tag, const char* msg)>;

    static PlatformHooks& instance() { static PlatformHooks h; return h; }

    void set_qos_hook(QosSetter fn) { std::lock_guard<std::mutex> lk(mu_); qos_setter_ = std::move(fn); }
    void set_trace_hooks(TraceStartFn s, TraceFinishFn f) {
        std::lock_guard<std::mutex> lk(mu_); trace_start_ = std::move(s); trace_finish_ = std::move(f);
    }
    void set_log_hook(LogFn fn) { std::lock_guard<std::mutex> lk(mu_); log_fn_ = std::move(fn); }

    void log_message(int level, const char* tag, const char* msg) const {
        LogFn fn;
        { std::lock_guard<std::mutex> lk(mu_); fn = log_fn_; }
        if (fn) fn(level, tag ? tag : "OfflineAI", msg ? msg : "");
    }
    void apply_thread_qos(ThreadQosClass qos) const {
        QosSetter fn;
        { std::lock_guard<std::mutex> lk(mu_); fn = qos_setter_; }
        if (fn) fn(qos);
    }
    void trace_begin(const char* name) const {
        TraceStartFn fn;
        { std::lock_guard<std::mutex> lk(mu_); fn = trace_start_; }
        if (fn && name) fn(name);
    }
    void trace_end() const {
        TraceFinishFn fn;
        { std::lock_guard<std::mutex> lk(mu_); fn = trace_finish_; }
        if (fn) fn();
    }

private:
    mutable std::mutex mu_;
    QosSetter qos_setter_;
    TraceStartFn trace_start_;
    TraceFinishFn trace_finish_;
    LogFn log_fn_;
};

inline void log_vfmt(int level, const char* tag, const char* fmt, va_list args) {
    char buf[1024];
    std::vsnprintf(buf, sizeof(buf), fmt, args);
    PlatformHooks::instance().log_message(level, tag, buf);
}
inline void log_info(const char* tag, const char* fmt, ...) { va_list a; va_start(a, fmt); log_vfmt(0, tag, fmt, a); va_end(a); }
inline void log_warn(const char* tag, const char* fmt, ...) { va_list a; va_start(a, fmt); log_vfmt(1, tag, fmt, a); va_end(a); }
inline void log_error(const char* tag, const char* fmt, ...) { va_list a; va_start(a, fmt); log_vfmt(2, tag, fmt, a); va_end(a); }

class ScopedTrace {
public:
    explicit ScopedTrace(const char* name) : active_(name != nullptr) { if (active_) PlatformHooks::instance().trace_begin(name); }
    ~ScopedTrace() { if (active_) PlatformHooks::instance().trace_end(); }
    ScopedTrace(const ScopedTrace&) = delete;
    ScopedTrace& operator=(const ScopedTrace&) = delete;
private:
    bool active_ = false;
};

inline ProcessPerfSnapshot read_process_perf_snapshot() {
    ProcessPerfSnapshot snap;
    snap.wall_ms = std::chrono::duration_cast<std::chrono::milliseconds>(
        std::chrono::steady_clock::now().time_since_epoch()).count();
#if defined(__linux__) || defined(__OHOS__) || defined(__ANDROID__)
    struct timespec ts {};
    if (clock_gettime(CLOCK_PROCESS_CPUTIME_ID, &ts) == 0) {
        snap.proc_cpu_ms = static_cast<int64_t>(ts.tv_sec) * 1000 + static_cast<int64_t>(ts.tv_nsec) / 1000000;
    }
    if (FILE* f = std::fopen("/proc/self/status", "r")) {
        char line[256];
        while (std::fgets(line, sizeof(line), f)) {
            if (std::strncmp(line, "VmRSS:", 6) == 0) {
                long long kb = 0;
                if (std::sscanf(line + 6, "%lld", &kb) == 1 && kb > 0) snap.rss_kb = static_cast<int64_t>(kb);
                break;
            }
        }
        std::fclose(f);
    }
#endif
    return snap;
}

inline void restore_active_heap_mode() {
#if defined(__OHOS__)
    (void)mallopt(M_DELAYED_FREE, M_DELAYED_FREE_ENABLE);
#endif
}

inline void trim_native_heap(bool aggressive_reclaim = false) {
#if defined(__OHOS__)
    if (aggressive_reclaim) (void)mallopt(M_DELAYED_FREE, M_DELAYED_FREE_DISABLE);
    (void)mallopt(M_FLUSH_THREAD_CACHE, 0);
#elif defined(__GLIBC__)
    (void)aggressive_reclaim;
    (void)malloc_trim(0);
#else
    (void)aggressive_reclaim;
#endif
}

}  // namespace offline_ai
