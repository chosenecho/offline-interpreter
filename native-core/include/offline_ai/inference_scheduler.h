#pragma once

#include <atomic>
#include <chrono>
#include <condition_variable>
#include <cstdint>
#include <functional>
#include <mutex>
#include <queue>
#include <string>
#include <thread>
#include <vector>

#include "offline_ai/platform_hooks.h"

namespace offline_ai {

// Dedicated multi-lane native inference scheduler replacing ad-hoc libuv 4-thread pool dispatch:
// - Lane::Asr       : dedicated high-priority thread (UserInteractive); preempts Translate at token boundaries (~20ms)
// - Lane::Translate : dedicated FIFO lossless thread (UserInitiated); NEVER drops committed sentences
// - Lane::Npu       : dedicated single-threaded NPU lane (UserInitiated); runs in parallel with CPU LLMs while
//                     obeying NNRt single-thread contract
// - Lane::Io        : dedicated thread (Default) for model loading / CPU fallback tasks
class InferenceScheduler {
public:
    enum class Lane : int {
        Asr = 0,
        Translate = 1,
        Npu = 2,
        Io = 3,
        Tts = 4,
    };

    // Lower numeric value = higher priority within a lane.
    enum class Priority : int {
        Critical = 0,     // ASR final / stream control
        High = 1,         // ASR live step / NPU ASR encoder
        Normal = 2,       // CAM++ speaker / committed translation
        Low = 3,          // TTS synthesis / background maintenance
    };

    struct Stats {
        uint64_t submitted = 0;
        uint64_t completed = 0;
        uint64_t cancelled = 0;
        int64_t max_queue_wait_ms = 0;
        int64_t total_queue_wait_ms = 0;
        int64_t asr_queue_depth = 0;
        int64_t translate_queue_depth = 0;
        int64_t npu_queue_depth = 0;
        int64_t io_queue_depth = 0;
        int64_t tts_queue_depth = 0;
    };

    struct TaskContext {
        int64_t queue_wait_ms = 0;
        bool cancelled = false;
    };

    static InferenceScheduler& instance();

    InferenceScheduler();
    ~InferenceScheduler();

    InferenceScheduler(const InferenceScheduler&) = delete;
    InferenceScheduler& operator=(const InferenceScheduler&) = delete;

    // Submit a task onto `lane`.
    // - `replace_key`: if non-empty (e.g. "asr_partial" or "tts_pending"), any still-queued task
    //   on the same lane with the same `replace_key` is cancelled before enqueueing this newer task
    //   (calling its callback with `TaskContext::cancelled = true`). Never set `replace_key` for
    //   committed sentence translations so transcript completeness is guaranteed.
    uint64_t submit(
        Lane lane,
        Priority priority,
        const char* trace_name,
        std::function<void(const TaskContext&)> fn,
        const std::string& replace_key = ""
    );

    // Cancel all still-queued tasks matching `replace_key` on `lane` (invokes each with cancelled=true).
    size_t cancel_queued(Lane lane, const std::string& replace_key);

    Stats stats() const;
    void shutdown();

private:
    struct QueuedTask {
        uint64_t seq = 0;
        Priority priority = Priority::Normal;
        std::string trace_name;
        std::string replace_key;
        std::chrono::steady_clock::time_point enqueued_at;
        std::function<void(const TaskContext&)> fn;
        bool cancelled = false;
    };

    struct TaskCompare {
        bool operator()(const std::shared_ptr<QueuedTask>& a, const std::shared_ptr<QueuedTask>& b) const {
            if (static_cast<int>(a->priority) != static_cast<int>(b->priority)) {
                return static_cast<int>(a->priority) > static_cast<int>(b->priority);
            }
            return a->seq > b->seq;  // FIFO within equal priority
        }
    };

    struct LaneState {
        std::mutex mu;
        std::condition_variable cv;
        std::priority_queue<
            std::shared_ptr<QueuedTask>,
            std::vector<std::shared_ptr<QueuedTask>>,
            TaskCompare
        > pq;
        std::vector<std::shared_ptr<QueuedTask>> replaceable;
        std::thread worker;
        bool stopping = false;
        ThreadQosClass qos = ThreadQosClass::Default;
        int64_t active_depth = 0;
    };

    void run_lane(LaneState* lane);

    LaneState lanes_[5];
    std::atomic<uint64_t> next_seq_{1};
    std::atomic<uint64_t> submitted_{0};
    std::atomic<uint64_t> completed_{0};
    std::atomic<uint64_t> cancelled_{0};
    std::atomic<int64_t> max_queue_wait_ms_{0};
    std::atomic<int64_t> total_queue_wait_ms_{0};
    std::atomic<bool> stopped_{false};
};

}  // namespace offline_ai
