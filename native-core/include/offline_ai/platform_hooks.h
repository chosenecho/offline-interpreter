#pragma once

#include <chrono>
#include <cstdint>
#include <cstdio>
#include <cstring>
#include <functional>
#include <mutex>
#include <string>

#if defined(__linux__) || defined(__OHOS__) || defined(__ANDROID__)
#include <time.h>
#endif

namespace offline_ai {

enum class ThreadQosClass : int {
    Background = 0,
    Utility = 1,
    Default = 2,
    UserInitiated = 3,
    UserInteractive = 4,
};

struct ProcessPerfSnapshot {
    int64_t wall_ms = 0;
    int64_t proc_cpu_ms = 0;
    int64_t rss_kb = 0;
};

class PlatformHooks {
public:
    using QosSetter = std::function<void(ThreadQosClass)>;
    using TraceStartFn = std::function<void(const char*)>;
    using TraceFinishFn = std::function<void()>;

    static PlatformHooks& instance() {
        static PlatformHooks hooks;
        return hooks;
    }

    void set_qos_hook(QosSetter fn) {
        std::lock_guard<std::mutex> lock(mu_);
        qos_setter_ = std::move(fn);
    }

    void set_trace_hooks(TraceStartFn start_fn, TraceFinishFn finish_fn) {
        std::lock_guard<std::mutex> lock(mu_);
        trace_start_ = std::move(start_fn);
        trace_finish_ = std::move(finish_fn);
    }

    void apply_thread_qos(ThreadQosClass qos) const {
        QosSetter fn;
        {
            std::lock_guard<std::mutex> lock(mu_);
            fn = qos_setter_;
        }
        if (fn) fn(qos);
    }

    void trace_begin(const char* name) const {
        TraceStartFn fn;
        {
            std::lock_guard<std::mutex> lock(mu_);
            fn = trace_start_;
        }
        if (fn && name) fn(name);
    }

    void trace_end() const {
        TraceFinishFn fn;
        {
            std::lock_guard<std::mutex> lock(mu_);
            fn = trace_finish_;
        }
        if (fn) fn();
    }

private:
    mutable std::mutex mu_;
    QosSetter qos_setter_;
    TraceStartFn trace_start_;
    TraceFinishFn trace_finish_;
};

class ScopedTrace {
public:
    explicit ScopedTrace(const char* name) : active_(name != nullptr) {
        if (active_) PlatformHooks::instance().trace_begin(name);
    }
    ~ScopedTrace() {
        if (active_) PlatformHooks::instance().trace_end();
    }
    ScopedTrace(const ScopedTrace&) = delete;
    ScopedTrace& operator=(const ScopedTrace&) = delete;

private:
    bool active_ = false;
};

inline ProcessPerfSnapshot read_process_perf_snapshot() {
    ProcessPerfSnapshot snap;
    snap.wall_ms = std::chrono::duration_cast<std::chrono::milliseconds>(
        std::chrono::steady_clock::now().time_since_epoch()
    ).count();

#if defined(__linux__) || defined(__OHOS__) || defined(__ANDROID__)
    struct timespec ts {};
    if (clock_gettime(CLOCK_PROCESS_CPUTIME_ID, &ts) == 0) {
        snap.proc_cpu_ms = static_cast<int64_t>(ts.tv_sec) * 1000 +
                           static_cast<int64_t>(ts.tv_nsec) / 1000000;
    }
    if (FILE* f = std::fopen("/proc/self/status", "r")) {
        char line[256];
        while (std::fgets(line, sizeof(line), f)) {
            if (std::strncmp(line, "VmRSS:", 6) == 0) {
                long long kb = 0;
                if (std::sscanf(line + 6, "%lld", &kb) == 1 && kb > 0) {
                    snap.rss_kb = static_cast<int64_t>(kb);
                }
                break;
            }
        }
        std::fclose(f);
    }
#endif
    return snap;
}

}  // namespace offline_ai
