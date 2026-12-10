#include "offline_ai/inference_scheduler.h"

#include <algorithm>

namespace offline_ai {

InferenceScheduler& InferenceScheduler::instance() {
    static InferenceScheduler sched;
    return sched;
}

InferenceScheduler::InferenceScheduler() {
    lanes_[static_cast<int>(Lane::Asr)].qos = ThreadQosClass::UserInteractive;
    lanes_[static_cast<int>(Lane::Translate)].qos = ThreadQosClass::UserInitiated;
    lanes_[static_cast<int>(Lane::Npu)].qos = ThreadQosClass::UserInitiated;
    lanes_[static_cast<int>(Lane::Io)].qos = ThreadQosClass::Default;
    lanes_[static_cast<int>(Lane::Tts)].qos = ThreadQosClass::UserInitiated;

    for (int i = 0; i < 5; ++i) {
        lanes_[i].worker = std::thread([this, i]() {
            run_lane(&lanes_[i]);
        });
    }
}

InferenceScheduler::~InferenceScheduler() {
    shutdown();
}

void InferenceScheduler::shutdown() {
    bool expected = false;
    if (!stopped_.compare_exchange_strong(expected, true)) {
        return;
    }
    for (int i = 0; i < 5; ++i) {
        std::vector<std::shared_ptr<QueuedTask>> leftover;
        {
            std::lock_guard<std::mutex> lock(lanes_[i].mu);
            lanes_[i].stopping = true;
            while (!lanes_[i].pq.empty()) {
                auto t = lanes_[i].pq.top();
                lanes_[i].pq.pop();
                if (!t->cancelled) {
                    t->cancelled = true;
                    leftover.push_back(std::move(t));
                }
            }
            lanes_[i].replaceable.clear();
            lanes_[i].active_depth = 0;
        }
        lanes_[i].cv.notify_all();
        if (lanes_[i].worker.joinable()) {
            lanes_[i].worker.join();
        }
        for (auto& t : leftover) {
            cancelled_.fetch_add(1, std::memory_order_relaxed);
            if (t->fn) {
                TaskContext ctx;
                ctx.cancelled = true;
                t->fn(ctx);
            }
        }
    }
}

uint64_t InferenceScheduler::submit(
    Lane lane,
    Priority priority,
    const char* trace_name,
    std::function<void(const TaskContext&)> fn,
    const std::string& replace_key
) {
    if (stopped_.load(std::memory_order_acquire)) {
        if (fn) {
            TaskContext ctx;
            ctx.cancelled = true;
            fn(ctx);
        }
        return 0;
    }

    auto& ls = lanes_[static_cast<int>(lane)];
    const uint64_t seq = next_seq_.fetch_add(1, std::memory_order_relaxed);
    auto task = std::make_shared<QueuedTask>();
    task->seq = seq;
    task->priority = priority;
    task->trace_name = trace_name ? trace_name : "task";
    task->replace_key = replace_key;
    task->enqueued_at = std::chrono::steady_clock::now();
    task->fn = std::move(fn);

    std::vector<std::shared_ptr<QueuedTask>> evicted;
    {
        std::lock_guard<std::mutex> lock(ls.mu);
        if (ls.stopping) {
            task->cancelled = true;
        } else {
            if (!replace_key.empty()) {
                auto it = ls.replaceable.begin();
                while (it != ls.replaceable.end()) {
                    if ((*it)->cancelled) {
                        it = ls.replaceable.erase(it);
                    } else if ((*it)->replace_key == replace_key) {
                        (*it)->cancelled = true;
                        evicted.push_back(*it);
                        if (ls.active_depth > 0) ls.active_depth--;
                        it = ls.replaceable.erase(it);
                    } else {
                        ++it;
                    }
                }
                ls.replaceable.push_back(task);
            }
            ls.pq.push(task);
            ls.active_depth++;
            submitted_.fetch_add(1, std::memory_order_relaxed);
        }
    }
    ls.cv.notify_one();

    for (auto& old_t : evicted) {
        cancelled_.fetch_add(1, std::memory_order_relaxed);
        if (old_t->fn) {
            TaskContext ctx;
            ctx.cancelled = true;
            old_t->fn(ctx);
        }
    }
    if (task->cancelled && task->fn) {
        TaskContext ctx;
        ctx.cancelled = true;
        task->fn(ctx);
        return 0;
    }
    return seq;
}

size_t InferenceScheduler::cancel_queued(Lane lane, const std::string& replace_key) {
    if (replace_key.empty()) return 0;
    auto& ls = lanes_[static_cast<int>(lane)];
    std::vector<std::shared_ptr<QueuedTask>> evicted;
    {
        std::lock_guard<std::mutex> lock(ls.mu);
        auto it = ls.replaceable.begin();
        while (it != ls.replaceable.end()) {
            if ((*it)->cancelled) {
                it = ls.replaceable.erase(it);
            } else if ((*it)->replace_key == replace_key) {
                (*it)->cancelled = true;
                evicted.push_back(*it);
                if (ls.active_depth > 0) ls.active_depth--;
                it = ls.replaceable.erase(it);
            } else {
                ++it;
            }
        }
    }
    for (auto& old_t : evicted) {
        cancelled_.fetch_add(1, std::memory_order_relaxed);
        if (old_t->fn) {
            TaskContext ctx;
            ctx.cancelled = true;
            old_t->fn(ctx);
        }
    }
    return evicted.size();
}

InferenceScheduler::Stats InferenceScheduler::stats() const {
    Stats s;
    s.submitted = submitted_.load(std::memory_order_relaxed);
    s.completed = completed_.load(std::memory_order_relaxed);
    s.cancelled = cancelled_.load(std::memory_order_relaxed);
    s.max_queue_wait_ms = max_queue_wait_ms_.load(std::memory_order_relaxed);
    s.total_queue_wait_ms = total_queue_wait_ms_.load(std::memory_order_relaxed);
    auto depth_of = [this](Lane l) -> int64_t {
        auto& ls = const_cast<LaneState&>(lanes_[static_cast<int>(l)]);
        std::lock_guard<std::mutex> lock(ls.mu);
        return ls.active_depth;
    };
    s.asr_queue_depth = depth_of(Lane::Asr);
    s.translate_queue_depth = depth_of(Lane::Translate);
    s.npu_queue_depth = depth_of(Lane::Npu);
    s.io_queue_depth = depth_of(Lane::Io);
    s.tts_queue_depth = depth_of(Lane::Tts);
    return s;
}

void InferenceScheduler::run_lane(LaneState* lane) {
    PlatformHooks::instance().apply_thread_qos(lane->qos);
    while (true) {
        std::shared_ptr<QueuedTask> task;
        {
            std::unique_lock<std::mutex> lock(lane->mu);
            lane->cv.wait(lock, [lane]() { return lane->stopping || !lane->pq.empty(); });
            if (lane->stopping && lane->pq.empty()) {
                return;
            }
            while (!lane->pq.empty()) {
                auto candidate = lane->pq.top();
                lane->pq.pop();
                if (!candidate->cancelled) {
                    if (lane->active_depth > 0) lane->active_depth--;
                    if (!candidate->replace_key.empty()) {
                        lane->replaceable.erase(
                            std::remove(lane->replaceable.begin(), lane->replaceable.end(), candidate),
                            lane->replaceable.end()
                        );
                    }
                    task = std::move(candidate);
                    break;
                }
            }
        }
        if (!task) continue;

        const int64_t wait_ms = std::chrono::duration_cast<std::chrono::milliseconds>(
            std::chrono::steady_clock::now() - task->enqueued_at
        ).count();
        total_queue_wait_ms_.fetch_add(std::max<int64_t>(0, wait_ms), std::memory_order_relaxed);
        int64_t prev_max = max_queue_wait_ms_.load(std::memory_order_relaxed);
        while (wait_ms > prev_max && !max_queue_wait_ms_.compare_exchange_weak(prev_max, wait_ms)) {}

        TaskContext ctx;
        ctx.queue_wait_ms = std::max<int64_t>(0, wait_ms);
        ctx.cancelled = false;
        {
            ScopedTrace trace(task->trace_name.c_str());
            if (task->fn) {
                task->fn(ctx);
            }
        }
        completed_.fetch_add(1, std::memory_order_relaxed);
    }
}

}  // namespace offline_ai
