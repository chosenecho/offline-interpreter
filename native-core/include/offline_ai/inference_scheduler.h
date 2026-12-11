#pragma once

#include <atomic>
#include <chrono>
#include <condition_variable>
#include <cstdint>
#include <functional>
#include <memory>
#include <mutex>
#include <queue>
#include <string>
#include <thread>
#include <vector>

#include "offline_ai/platform_hooks.h"

namespace offline_ai {

class InferenceScheduler {
public:
    enum class Lane : int { Asr = 0, Translate = 1, Npu = 2, Io = 3, Tts = 4, Control = 5 };
    static constexpr int kLaneCount = 6;
    enum class Priority : int { Critical = 0, High = 1, Normal = 2, Low = 3 };

    struct Stats {
        uint64_t submitted = 0, completed = 0, cancelled = 0;
        int64_t max_queue_wait_ms = 0, total_queue_wait_ms = 0;
        int64_t asr_queue_depth = 0, translate_queue_depth = 0, npu_queue_depth = 0;
        int64_t io_queue_depth = 0, tts_queue_depth = 0, control_queue_depth = 0;
    };

    struct TaskContext {
        int64_t queue_wait_ms = 0;
        bool cancelled = false;
    };

    struct QueuedTask {
        uint64_t seq = 0;
        Priority priority = Priority::Normal;
        std::string trace_name, replace_key;
        std::chrono::steady_clock::time_point enqueued_at;
        std::function<void(const TaskContext&)> fn;
        bool cancelled = false;
    };

    static InferenceScheduler& instance();
    InferenceScheduler();
    ~InferenceScheduler();
    InferenceScheduler(const InferenceScheduler&) = delete;
    InferenceScheduler& operator=(const InferenceScheduler&) = delete;

    uint64_t submit(Lane lane, Priority priority, const char* trace_name,
                    std::function<void(const TaskContext&)> fn, const std::string& replace_key = "");
    size_t cancel_queued(Lane lane, const std::string& replace_key);
    Stats stats() const;
    void shutdown();

private:
    struct TaskCompare {
        bool operator()(const std::shared_ptr<QueuedTask>& a, const std::shared_ptr<QueuedTask>& b) const {
            return static_cast<int>(a->priority) != static_cast<int>(b->priority)
                ? static_cast<int>(a->priority) > static_cast<int>(b->priority)
                : a->seq > b->seq;
        }
    };

    struct LaneState {
        std::mutex mu;
        std::condition_variable cv;
        std::priority_queue<std::shared_ptr<QueuedTask>, std::vector<std::shared_ptr<QueuedTask>>, TaskCompare> pq;
        std::vector<std::shared_ptr<QueuedTask>> replaceable;
        std::thread worker;
        bool stopping = false;
        ThreadQosClass qos = ThreadQosClass::Default;
        int64_t active_depth = 0;
    };

    static void evict_replaceable_locked(LaneState& ls, const std::string& replace_key,
                                         std::vector<std::shared_ptr<QueuedTask>>& evicted);
    void run_lane(LaneState* lane);

    LaneState lanes_[kLaneCount];
    std::atomic<uint64_t> next_seq_{1}, submitted_{0}, completed_{0}, cancelled_{0};
    std::atomic<int64_t> max_queue_wait_ms_{0}, total_queue_wait_ms_{0};
    std::atomic<bool> stopped_{false};
};

}  // namespace offline_ai
