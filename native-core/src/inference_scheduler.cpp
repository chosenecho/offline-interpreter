#include "offline_ai/inference_scheduler.h"

#include <algorithm>

namespace offline_ai {

namespace {
void notify_cancelled(std::atomic<uint64_t>& counter, const std::vector<std::shared_ptr<InferenceScheduler::QueuedTask>>& tasks) {
    for (const auto& t : tasks) {
        counter.fetch_add(1, std::memory_order_relaxed);
        if (t->fn) t->fn({0, true});
    }
}
}  // namespace

InferenceScheduler& InferenceScheduler::instance() { static InferenceScheduler s; return s; }

InferenceScheduler::InferenceScheduler() {
    static constexpr ThreadQosClass kQos[kLaneCount] = {
        ThreadQosClass::UserInteractive, ThreadQosClass::UserInteractive, ThreadQosClass::Default,
        ThreadQosClass::UserInitiated, ThreadQosClass::Default, ThreadQosClass::UserInitiated,
    };
    for (int i = 0; i < kLaneCount; ++i) {
        lanes_[i].qos = kQos[i];
        lanes_[i].worker = std::thread([this, i]() { run_lane(&lanes_[i]); });
    }
}

InferenceScheduler::~InferenceScheduler() { shutdown(); }

void InferenceScheduler::evict_replaceable_locked(
    LaneState& ls, const std::string& replace_key, std::vector<std::shared_ptr<QueuedTask>>& evicted
) {
    for (auto it = ls.replaceable.begin(); it != ls.replaceable.end();) {
        if ((*it)->cancelled) {
            it = ls.replaceable.erase(it);
        } else if ((*it)->replace_key == replace_key) {
            (*it)->cancelled = true;
            evicted.push_back(*it);
            if (ls.active_depth > 0) --ls.active_depth;
            it = ls.replaceable.erase(it);
        } else {
            ++it;
        }
    }
}

void InferenceScheduler::shutdown() {
    bool expected = false;
    if (!stopped_.compare_exchange_strong(expected, true)) return;
    for (int i = 0; i < kLaneCount; ++i) {
        std::vector<std::shared_ptr<QueuedTask>> leftover;
        {
            std::lock_guard<std::mutex> lock(lanes_[i].mu);
            lanes_[i].stopping = true;
            while (!lanes_[i].pq.empty()) {
                auto t = lanes_[i].pq.top();
                lanes_[i].pq.pop();
                if (!t->cancelled) { t->cancelled = true; leftover.push_back(std::move(t)); }
            }
            lanes_[i].replaceable.clear();
            lanes_[i].active_depth = 0;
        }
        lanes_[i].cv.notify_all();
        if (lanes_[i].worker.joinable()) lanes_[i].worker.join();
        notify_cancelled(cancelled_, leftover);
    }
}

uint64_t InferenceScheduler::submit(
    Lane lane, Priority priority, const char* trace_name,
    std::function<void(const TaskContext&)> fn, const std::string& replace_key
) {
    if (stopped_.load(std::memory_order_acquire)) {
        if (fn) fn({0, true});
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
                evict_replaceable_locked(ls, replace_key, evicted);
                ls.replaceable.push_back(task);
            }
            ls.pq.push(task);
            ++ls.active_depth;
            submitted_.fetch_add(1, std::memory_order_relaxed);
        }
    }
    ls.cv.notify_one();
    notify_cancelled(cancelled_, evicted);
    if (task->cancelled && task->fn) { task->fn({0, true}); return 0; }
    return seq;
}

size_t InferenceScheduler::cancel_queued(Lane lane, const std::string& replace_key) {
    if (replace_key.empty()) return 0;
    auto& ls = lanes_[static_cast<int>(lane)];
    std::vector<std::shared_ptr<QueuedTask>> evicted;
    {
        std::lock_guard<std::mutex> lock(ls.mu);
        evict_replaceable_locked(ls, replace_key, evicted);
    }
    notify_cancelled(cancelled_, evicted);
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
    s.control_queue_depth = depth_of(Lane::Control);
    return s;
}

void InferenceScheduler::run_lane(LaneState* lane) {
    PlatformHooks::instance().apply_thread_qos(lane->qos);
    while (true) {
        std::shared_ptr<QueuedTask> task;
        {
            std::unique_lock<std::mutex> lock(lane->mu);
            lane->cv.wait(lock, [lane]() { return lane->stopping || !lane->pq.empty(); });
            if (lane->stopping && lane->pq.empty()) return;
            while (!lane->pq.empty()) {
                auto cand = lane->pq.top();
                lane->pq.pop();
                if (!cand->cancelled) {
                    if (lane->active_depth > 0) --lane->active_depth;
                    if (!cand->replace_key.empty()) {
                        lane->replaceable.erase(
                            std::remove(lane->replaceable.begin(), lane->replaceable.end(), cand),
                            lane->replaceable.end());
                    }
                    task = std::move(cand);
                    break;
                }
            }
        }
        if (!task) continue;
        const int64_t wait_ms = std::max<int64_t>(0, std::chrono::duration_cast<std::chrono::milliseconds>(
            std::chrono::steady_clock::now() - task->enqueued_at).count());
        total_queue_wait_ms_.fetch_add(wait_ms, std::memory_order_relaxed);
        int64_t prev_max = max_queue_wait_ms_.load(std::memory_order_relaxed);
        while (wait_ms > prev_max && !max_queue_wait_ms_.compare_exchange_weak(prev_max, wait_ms)) {}
        { ScopedTrace trace(task->trace_name.c_str()); if (task->fn) task->fn({wait_ms, false}); }
        completed_.fetch_add(1, std::memory_order_relaxed);
    }
}

}  // namespace offline_ai
