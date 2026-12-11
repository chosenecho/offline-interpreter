#include <atomic>
#include <cassert>
#include <chrono>
#include <cmath>
#include <condition_variable>
#include <fstream>
#include <iostream>
#include <mutex>
#include <string>
#include <thread>
#include <vector>

#include "offline_ai/audio_dsp.h"
#include "offline_ai/inference_scheduler.h"
#include "offline_ai/npu_backend.h"
#include "offline_ai/platform_hooks.h"
#include "offline_ai/silero_vad_engine.h"

using namespace offline_ai;

namespace {

void test_scheduler_priority_and_fifo() {
    InferenceScheduler sched;
    std::mutex mu;
    std::condition_variable cv;
    bool gate_open = false;
    bool blocker_started = false;
    std::vector<std::string> order;

    // Hold lane busy so queued priorities are strictly sorted before dequeueing.
    sched.submit(InferenceScheduler::Lane::Asr, InferenceScheduler::Priority::Critical, "gate",
        [&](const InferenceScheduler::TaskContext& ctx) {
            assert(!ctx.cancelled);
            {
                std::lock_guard<std::mutex> lk(mu);
                blocker_started = true;
            }
            cv.notify_all();
            std::unique_lock<std::mutex> lk(mu);
            cv.wait(lk, [&]() { return gate_open; });
        });

    {
        std::unique_lock<std::mutex> lk(mu);
        cv.wait(lk, [&]() { return blocker_started; });
    }

    auto push = [&](InferenceScheduler::Priority p, const char* label) {
        sched.submit(InferenceScheduler::Lane::Asr, p, label,
            [&, label](const InferenceScheduler::TaskContext& ctx) {
                assert(!ctx.cancelled);
                std::lock_guard<std::mutex> lk(mu);
                order.push_back(label);
                cv.notify_all();
            });
    };

    push(InferenceScheduler::Priority::Low, "low1");
    push(InferenceScheduler::Priority::Normal, "norm1");
    push(InferenceScheduler::Priority::High, "high1");
    push(InferenceScheduler::Priority::Critical, "crit1");
    push(InferenceScheduler::Priority::High, "high2");
    push(InferenceScheduler::Priority::Normal, "norm2");

    {
        std::lock_guard<std::mutex> lk(mu);
        gate_open = true;
    }
    cv.notify_all();

    {
        std::unique_lock<std::mutex> lk(mu);
        cv.wait(lk, [&]() { return order.size() == 6; });
    }

    const std::vector<std::string> expected = {"crit1", "high1", "high2", "norm1", "norm2", "low1"};
    assert(order == expected);
    sched.shutdown();
    std::cout << "[PASS] test_scheduler_priority_and_fifo\n";
}

void test_scheduler_lossless_translation_and_stale_replacement() {
    InferenceScheduler sched;
    std::mutex mu;
    std::condition_variable cv;
    bool gate_open = false;
    bool started = false;
    std::vector<int> mt_done;

    // 1. Committed translations have NO replace_key -> strictly lossless FIFO.
    sched.submit(InferenceScheduler::Lane::Translate, InferenceScheduler::Priority::Normal, "mt0",
        [&](const InferenceScheduler::TaskContext& ctx) {
            assert(!ctx.cancelled);
            {
                std::lock_guard<std::mutex> lk(mu);
                started = true;
                mt_done.push_back(0);
            }
            cv.notify_all();
            std::unique_lock<std::mutex> lk(mu);
            cv.wait(lk, [&]() { return gate_open; });
        });
    {
        std::unique_lock<std::mutex> lk(mu);
        cv.wait(lk, [&]() { return started; });
    }
    for (int i = 1; i <= 5; ++i) {
        sched.submit(InferenceScheduler::Lane::Translate, InferenceScheduler::Priority::Normal, "mt",
            [&, i](const InferenceScheduler::TaskContext& ctx) {
                assert(!ctx.cancelled);
                std::lock_guard<std::mutex> lk(mu);
                mt_done.push_back(i);
                cv.notify_all();
            });
    }
    {
        std::lock_guard<std::mutex> lk(mu);
        gate_open = true;
    }
    cv.notify_all();
    {
        std::unique_lock<std::mutex> lk(mu);
        cv.wait(lk, [&]() { return mt_done.size() == 6; });
    }
    for (int i = 0; i < 6; ++i) assert(mt_done[static_cast<size_t>(i)] == i);

    // 2. Replaceable partials supersede older queued partials cleanly.
    gate_open = false;
    started = false;
    std::atomic<int> cancelled_count{0};
    std::atomic<int> last_ran{0};

    sched.submit(InferenceScheduler::Lane::Asr, InferenceScheduler::Priority::Critical, "hold",
        [&](const InferenceScheduler::TaskContext&) {
            {
                std::lock_guard<std::mutex> lk(mu);
                started = true;
            }
            cv.notify_all();
            std::unique_lock<std::mutex> lk(mu);
            cv.wait(lk, [&]() { return gate_open; });
        });
    {
        std::unique_lock<std::mutex> lk(mu);
        cv.wait(lk, [&]() { return started; });
    }

    for (int i = 1; i <= 4; ++i) {
        sched.submit(InferenceScheduler::Lane::Asr, InferenceScheduler::Priority::High, "asr_partial",
            [&, i](const InferenceScheduler::TaskContext& ctx) {
                if (ctx.cancelled) {
                    cancelled_count.fetch_add(1);
                } else {
                    last_ran.store(i);
                    std::lock_guard<std::mutex> lk(mu);
                    cv.notify_all();
                }
            },
            "asr_partial");
    }

    {
        std::lock_guard<std::mutex> lk(mu);
        gate_open = true;
    }
    cv.notify_all();
    {
        std::unique_lock<std::mutex> lk(mu);
        cv.wait(lk, [&]() { return last_ran.load() == 4; });
    }
    assert(cancelled_count.load() == 3);
    assert(last_ran.load() == 4);
    assert(sched.stats().cancelled >= 3);
    sched.shutdown();
    std::cout << "[PASS] test_scheduler_lossless_translation_and_stale_replacement\n";
}

void test_scheduler_npu_parallel_to_cpu() {
    InferenceScheduler sched;
    std::mutex mu;
    std::condition_variable cv;
    bool cpu_started = false;
    bool cpu_release = false;
    bool npu_done = false;

    sched.submit(InferenceScheduler::Lane::Translate, InferenceScheduler::Priority::Normal, "cpu_long",
        [&](const InferenceScheduler::TaskContext&) {
            {
                std::lock_guard<std::mutex> lk(mu);
                cpu_started = true;
            }
            cv.notify_all();
            std::unique_lock<std::mutex> lk(mu);
            cv.wait(lk, [&]() { return cpu_release; });
        });

    {
        std::unique_lock<std::mutex> lk(mu);
        cv.wait(lk, [&]() { return cpu_started; });
    }

    // NPU lane must finish even while Translate lane is blocked!
    sched.submit(InferenceScheduler::Lane::Npu, InferenceScheduler::Priority::Normal, "campp_npu",
        [&](const InferenceScheduler::TaskContext& ctx) {
            assert(!ctx.cancelled);
            std::lock_guard<std::mutex> lk(mu);
            npu_done = true;
            cv.notify_all();
        });

    {
        std::unique_lock<std::mutex> lk(mu);
        const bool ok = cv.wait_for(lk, std::chrono::seconds(2), [&]() { return npu_done; });
        assert(ok);
        cpu_release = true;
    }
    cv.notify_all();
    sched.shutdown();
    std::cout << "[PASS] test_scheduler_npu_parallel_to_cpu\n";
}

void test_scheduler_control_and_npu_unblocked_by_io() {
    InferenceScheduler sched;
    std::mutex mu;
    std::condition_variable cv;
    bool io_started = false;
    bool io_release = false;
    bool ctrl_done = false;
    bool npu_done = false;

    // Simulate a blocking wait_for_inference_idle() / enroll / replay holding Lane::Io.
    sched.submit(InferenceScheduler::Lane::Io, InferenceScheduler::Priority::Normal, "io_blocker",
        [&](const InferenceScheduler::TaskContext&) {
            {
                std::lock_guard<std::mutex> lk(mu);
                io_started = true;
            }
            cv.notify_all();
            std::unique_lock<std::mutex> lk(mu);
            cv.wait(lk, [&]() { return io_release; });
        });
    {
        std::unique_lock<std::mutex> lk(mu);
        cv.wait(lk, [&]() { return io_started; });
    }

    // Both Lane::Control (stop/pause) and Lane::Npu (CAM++ CPU/NPU offload) must finish immediately!
    sched.submit(InferenceScheduler::Lane::Control, InferenceScheduler::Priority::Critical, "ctrl_stop",
        [&](const InferenceScheduler::TaskContext& ctx) {
            assert(!ctx.cancelled);
            std::lock_guard<std::mutex> lk(mu);
            ctrl_done = true;
            cv.notify_all();
        });
    sched.submit(InferenceScheduler::Lane::Npu, InferenceScheduler::Priority::Normal, "campp_cpu_offload",
        [&](const InferenceScheduler::TaskContext& ctx) {
            assert(!ctx.cancelled);
            std::lock_guard<std::mutex> lk(mu);
            npu_done = true;
            cv.notify_all();
        });

    {
        std::unique_lock<std::mutex> lk(mu);
        const bool ok = cv.wait_for(lk, std::chrono::seconds(2), [&]() { return ctrl_done && npu_done; });
        assert(ok);
        io_release = true;
    }
    cv.notify_all();

    // Verify manual_tts replacement cancels stale queued preview/replay tasks.
    bool tts_gate_started = false;
    bool tts_gate_open = false;
    std::atomic<int> manual_cancelled{0};
    std::atomic<int> manual_ran{0};
    sched.submit(InferenceScheduler::Lane::Tts, InferenceScheduler::Priority::Low, "tts_hold",
        [&](const InferenceScheduler::TaskContext&) {
            {
                std::lock_guard<std::mutex> lk(mu);
                tts_gate_started = true;
            }
            cv.notify_all();
            std::unique_lock<std::mutex> lk(mu);
            cv.wait(lk, [&]() { return tts_gate_open; });
        });
    {
        std::unique_lock<std::mutex> lk(mu);
        cv.wait(lk, [&]() { return tts_gate_started; });
    }
    for (int i = 1; i <= 3; ++i) {
        sched.submit(InferenceScheduler::Lane::Tts, InferenceScheduler::Priority::High, "manual_tts",
            [&, i](const InferenceScheduler::TaskContext& ctx) {
                if (ctx.cancelled) {
                    manual_cancelled.fetch_add(1);
                } else {
                    manual_ran.store(i);
                    std::lock_guard<std::mutex> lk(mu);
                    cv.notify_all();
                }
            },
            "manual_tts_1");
    }
    {
        std::lock_guard<std::mutex> lk(mu);
        tts_gate_open = true;
    }
    cv.notify_all();
    {
        std::unique_lock<std::mutex> lk(mu);
        const bool ok = cv.wait_for(lk, std::chrono::seconds(2), [&]() { return manual_ran.load() == 3; });
        assert(ok);
    }
    assert(manual_cancelled.load() == 2);
    sched.shutdown();
    std::cout << "[PASS] test_scheduler_control_and_npu_unblocked_by_io\n";
}

void test_vad_hysteresis() {
    // 512 samples/window: min_speech = 1600 (4 windows = 2048 >= 1600), min_silence = 1920 (4 windows)
    VadHysteresis h(0.5f, 1600, 1920);
    assert(!h.update(0.9f, 512));
    assert(!h.update(0.9f, 512));
    assert(!h.update(0.9f, 512));
    assert(h.update(0.9f, 512));  // 2048 >= 1600 -> triggered!

    // Short 2-window dip (< 1920) stays triggered
    assert(h.update(0.1f, 512));
    assert(h.update(0.1f, 512));
    assert(h.update(0.8f, 512));  // speech resumes -> resets silence counter

    // Dual-threshold hysteresis: while triggered (threshold=0.5, neg=0.35), reverberant dips to 0.38 stay active
    for (int i = 0; i < 6; ++i) {
        assert(h.update(0.38f, 512));
    }

    // 4 consecutive silence windows below neg_threshold (2048 >= 1920) -> turns off
    assert(h.update(0.1f, 512));
    assert(h.update(0.1f, 512));
    assert(h.update(0.1f, 512));
    assert(!h.update(0.1f, 512));
    std::cout << "[PASS] test_vad_hysteresis\n";
}

void test_energy_valley_and_perf_snapshot() {
    // Build 2s buffer: loud [0..12000), silent valley [12000..18000), loud [18000..32000)
    std::vector<float> pcm(32000, 0.0f);
    for (size_t i = 0; i < 12000; ++i) pcm[i] = 0.25f * std::sin(0.1f * static_cast<float>(i));
    for (size_t i = 18000; i < 32000; ++i) pcm[i] = 0.25f * std::sin(0.1f * static_cast<float>(i));
    const size_t valley = find_lowest_energy_valley(pcm.data(), pcm.size(), 8000, 24000, 640, 160);
    assert(valley >= 12000 && valley <= 18000);

    const ProcessPerfSnapshot snap = read_process_perf_snapshot();
    assert(snap.wall_ms > 0);
    std::cout << "[PASS] test_energy_valley_and_perf_snapshot (valley=" << valley
              << ", rss_kb=" << snap.rss_kb << ", cpu_ms=" << snap.proc_cpu_ms << ")\n";
}

}  // namespace

int main() {
    test_scheduler_priority_and_fifo();
    test_scheduler_lossless_translation_and_stale_replacement();
    test_scheduler_npu_parallel_to_cpu();
    test_scheduler_control_and_npu_unblocked_by_io();
    test_vad_hysteresis();
    test_energy_valley_and_perf_snapshot();
    std::cout << "ALL NATIVE-CORE UNIT TESTS PASSED\n";
    return 0;
}
