#pragma once

#include <dlfcn.h>
#include <ohaudio/native_audio_device_enhance_manager.h>
#include <ohaudio/native_audio_routing_manager.h>
#include <ohaudio/native_audio_stream_manager.h>
#include <ohaudio/native_audiocapturer.h>
#include <ohaudio/native_audiorenderer.h>
#include <ohaudio/native_audiostreambuilder.h>

#include <algorithm>
#include <atomic>
#include <chrono>
#include <cmath>
#include <condition_variable>
#include <cstdint>
#include <cstring>
#include <functional>
#include <mutex>
#include <string>
#include <thread>
#include <vector>

#include "offline_ai/core_session.h"
#include "offline_ai/mic_frontend.h"
#include "offline_ai/platform_hooks.h"

namespace ohos_audio {

struct EnhanceApi {
    using GetMgrFn = OH_AudioCommon_Result (*)(OH_AudioDeviceEnhanceManager**);
    using IsSupportedFn = OH_AudioCommon_Result (*)(OH_AudioDeviceEnhanceManager*, bool*);
    using SelectInputFn = OH_AudioCommon_Result (*)(OH_AudioDeviceEnhanceManager*, OH_AudioCapturer*, OH_AudioDeviceDescriptor*);
    GetMgrFn get_mgr = nullptr;
    IsSupportedFn is_supported = nullptr;
    SelectInputFn select_input = nullptr;
    bool loaded = false;

    static const EnhanceApi& get() {
        static EnhanceApi a = []() {
            EnhanceApi x;
            x.get_mgr = reinterpret_cast<GetMgrFn>(dlsym(RTLD_DEFAULT, "OH_AudioManager_GetAudioDeviceEnhanceManager"));
            x.is_supported = reinterpret_cast<IsSupportedFn>(dlsym(RTLD_DEFAULT, "OH_AudioDeviceEnhanceManager_IsEnhancedRoutingSupported"));
            x.select_input = reinterpret_cast<SelectInputFn>(dlsym(RTLD_DEFAULT, "OH_AudioDeviceEnhanceManager_SelectInputDeviceForAudioCapturer"));
            x.loaded = x.get_mgr && x.select_input;
            return x;
        }();
        return a;
    }
};

struct StreamMgrApi {
    using GetMgrFn = OH_AudioCommon_Result (*)(OH_AudioStreamManager**);
    using IsAecSupportedFn = OH_AudioCommon_Result (*)(OH_AudioStreamManager*, OH_AudioStream_SourceType, bool*);
    GetMgrFn get_mgr = nullptr;
    IsAecSupportedFn is_aec_supported = nullptr;
    bool loaded = false;

    static const StreamMgrApi& get() {
        static StreamMgrApi a = []() {
            StreamMgrApi x;
            x.get_mgr = reinterpret_cast<GetMgrFn>(dlsym(RTLD_DEFAULT, "OH_AudioManager_GetAudioStreamManager"));
            x.is_aec_supported = reinterpret_cast<IsAecSupportedFn>(dlsym(RTLD_DEFAULT, "OH_AudioStreamManager_IsAcousticEchoCancelerSupported"));
            x.loaded = x.get_mgr && x.is_aec_supported;
            return x;
        }();
        return a;
    }
};

// Visit the built-in MIC input descriptor if available.
inline bool with_builtin_mic_device(const std::function<void(OH_AudioDeviceDescriptor*)>& fn) {
    OH_AudioRoutingManager* rm = nullptr;
    OH_AudioDeviceDescriptorArray* devs = nullptr;
    if (OH_AudioManager_GetAudioRoutingManager(&rm) != AUDIOCOMMON_RESULT_SUCCESS || !rm ||
        OH_AudioRoutingManager_GetDevices(rm, AUDIO_DEVICE_FLAG_INPUT, &devs) != AUDIOCOMMON_RESULT_SUCCESS || !devs) {
        return false;
    }
    bool found = false;
    for (uint32_t i = 0; i < devs->size; ++i) {
        OH_AudioDeviceDescriptor* d = devs->descriptors[i];
        OH_AudioDevice_Type dt = AUDIO_DEVICE_TYPE_INVALID;
        if (d && OH_AudioDeviceDescriptor_GetDeviceType(d, &dt) == AUDIOCOMMON_RESULT_SUCCESS && dt == AUDIO_DEVICE_TYPE_MIC) {
            fn(d);
            found = true;
            break;
        }
    }
    OH_AudioRoutingManager_ReleaseDevices(rm, devs);
    return found;
}

class OhosAudioInputAdapter final : public offline_ai::AudioInputAdapter {
public:
    ~OhosAudioInputAdapter() override { stop_capture(); }

    offline_ai::AudioRouteStatus query_route_info() override {
        offline_ai::AudioRouteStatus st;
        st.is_built_in_mic_available = with_builtin_mic_device([&](OH_AudioDeviceDescriptor* d) {
            char* name = nullptr;
            st.built_in_mic_name = (OH_AudioDeviceDescriptor_GetDeviceName(d, &name) == AUDIOCOMMON_RESULT_SUCCESS && name && name[0])
                ? std::string(name) : "内置麦克风";
        });
        const auto& enh = EnhanceApi::get();
        if (st.is_built_in_mic_available && enh.loaded) {
            OH_AudioDeviceEnhanceManager* em = nullptr;
            if (enh.get_mgr(&em) == AUDIOCOMMON_RESULT_SUCCESS && em) {
                bool sup = true;
                if (enh.is_supported && enh.is_supported(em, &sup) != AUDIOCOMMON_RESULT_SUCCESS) sup = false;
                st.is_mic_locked = sup;
            }
        }
        return st;
    }

    bool start_capture(std::function<void(const float* pcm, size_t n)> on_frame) override {
        const uint64_t seq0 = cancel_seq_.load(std::memory_order_acquire);
        std::lock_guard<std::mutex> life_lk(lifecycle_mu_);
        if (!stop_existing_locked()) {
            offline_ai::log_error("OhosAudio", "Refusing start_capture while previous capturer is unreleased");
            return false;
        }
        if (cancel_seq_.load(std::memory_order_acquire) != seq0) return false;

        OH_AudioStream_SourceType src = AUDIOSTREAM_SOURCE_TYPE_MIC;
        bool live_aec = false;
        if (const auto& sm_api = StreamMgrApi::get(); sm_api.loaded) {
            OH_AudioStreamManager* sm = nullptr;
            bool sup = false;
            if (sm_api.get_mgr(&sm) == AUDIOCOMMON_RESULT_SUCCESS && sm &&
                sm_api.is_aec_supported(sm, AUDIOSTREAM_SOURCE_TYPE_LIVE, &sup) == AUDIOCOMMON_RESULT_SUCCESS && sup) {
                live_aec = true;
                src = AUDIOSTREAM_SOURCE_TYPE_LIVE;
            }
        }

        auto build = [&](OH_AudioStream_SourceType st, OH_AudioCapturer** out) -> OH_AudioStream_Result {
            OH_AudioStreamBuilder* b = nullptr;
            if (OH_AudioStreamBuilder_Create(&b, AUDIOSTREAM_TYPE_CAPTURER) != AUDIOSTREAM_SUCCESS || !b) return AUDIOSTREAM_ERROR_SYSTEM;
            OH_AudioStreamBuilder_SetSamplingRate(b, 16000);
            OH_AudioStreamBuilder_SetChannelCount(b, 1);
            OH_AudioStreamBuilder_SetSampleFormat(b, AUDIOSTREAM_SAMPLE_S16LE);
            OH_AudioStreamBuilder_SetEncodingType(b, AUDIOSTREAM_ENCODING_TYPE_RAW);
            OH_AudioStreamBuilder_SetCapturerInfo(b, st);
            OH_AudioStreamBuilder_SetCapturerReadDataCallback(b, &OhosAudioInputAdapter::on_read_data, this);
            const auto rc = OH_AudioStreamBuilder_GenerateCapturer(b, out);
            OH_AudioStreamBuilder_Destroy(b);
            return rc;
        };

        auto clear_cb = [&]() {
            std::lock_guard<std::mutex> lk(cb_mu_);
            active_.store(false, std::memory_order_release);
            on_frame_ = nullptr;
        };

        { std::lock_guard<std::mutex> lk(cb_mu_); on_frame_ = std::move(on_frame); active_.store(true, std::memory_order_release); }
        { std::lock_guard<std::mutex> lk(queue_mu_); capture_ring_.clear(); ingest_stop_ = false; dropped_samples_ = cb_calls_ = 0; max_cb_us_ = 0; }

        OH_AudioCapturer* cap = nullptr;
        auto rc = build(src, &cap);
        if ((rc != AUDIOSTREAM_SUCCESS || !cap) && src != AUDIOSTREAM_SOURCE_TYPE_MIC) {
            src = AUDIOSTREAM_SOURCE_TYPE_MIC; live_aec = false; cap = nullptr;
            rc = build(src, &cap);
        }
        if (rc != AUDIOSTREAM_SUCCESS || !cap) {
            clear_cb();
            offline_ai::log_error("OhosAudio", "GenerateCapturer failed rc=%d", static_cast<int>(rc));
            return false;
        }
        if (cancel_seq_.load(std::memory_order_acquire) != seq0) { clear_cb(); dispose_capturer_locked(cap, false); return false; }

        try_lock_builtin_mic(cap);
        ingest_thread_ = std::thread([this]() { run_ingest_loop(); });

        const auto start_rc = OH_AudioCapturer_Start(cap);
        if (start_rc != AUDIOSTREAM_SUCCESS || cancel_seq_.load(std::memory_order_acquire) != seq0) {
            clear_cb();
            dispose_capturer_locked(cap, start_rc == AUDIOSTREAM_SUCCESS);
            stop_ingest_thread_locked();
            return false;
        }
        capturer_ = cap;
        offline_ai::log_info("OhosAudio", "OHAudio capturer started (16kHz S16LE source=%d liveAec=%d)", static_cast<int>(src), live_aec ? 1 : 0);
        return true;
    }

    bool stop_capture() override {
        cancel_pending_capture();
        std::lock_guard<std::mutex> lk(lifecycle_mu_);
        return stop_existing_locked();
    }

    void cancel_pending_capture() override {
        cancel_seq_.fetch_add(1, std::memory_order_acq_rel);
        active_.store(false, std::memory_order_release);
        { std::lock_guard<std::mutex> lk(clip_mu_); clip_cancelled_ = true; }
        clip_cv_.notify_all();
        queue_cv_.notify_all();
    }

    bool record_clip(int duration_ms, std::function<void(float, float)> on_progress, std::vector<float>& out_pcm) override {
        out_pcm.clear();
        const size_t target = static_cast<size_t>(std::max(1600, (16000 * duration_ms) / 1000));
        out_pcm.reserve(target);
        bool done = false;
        const uint64_t seq = cancel_seq_.load(std::memory_order_acquire);
        { std::lock_guard<std::mutex> lk(clip_mu_); clip_cancelled_ = false; }

        if (!start_capture([&](const float* pcm, size_t n) {
            if (!pcm || n == 0) return;
            double sq = 0.0;
            for (size_t i = 0; i < n; ++i) sq += static_cast<double>(pcm[i]) * pcm[i];
            const float rms = static_cast<float>(std::sqrt(sq / n));
            float prog = 0.0f;
            bool fin = false;
            {
                std::lock_guard<std::mutex> lk(clip_mu_);
                if (done || clip_cancelled_) return;
                const size_t take = std::min(target > out_pcm.size() ? target - out_pcm.size() : 0, n);
                if (take > 0) out_pcm.insert(out_pcm.end(), pcm, pcm + take);
                prog = std::min(1.0f, static_cast<float>(out_pcm.size()) / target);
                if (out_pcm.size() >= target) { done = fin = true; }
            }
            if (on_progress) on_progress(prog, rms);
            if (fin) clip_cv_.notify_all();
        })) return false;

        bool cancelled = false;
        {
            std::unique_lock<std::mutex> lk(clip_mu_);
            clip_cv_.wait_for(lk, std::chrono::milliseconds(duration_ms + 600), [&]() {
                return done || clip_cancelled_ || cancel_seq_.load(std::memory_order_acquire) != seq || !active_.load(std::memory_order_acquire);
            });
            cancelled = !done && (clip_cancelled_ || cancel_seq_.load(std::memory_order_acquire) != seq);
        }
        stop_capture();
        if (cancelled) { out_pcm.clear(); return false; }
        return !out_pcm.empty();
    }

private:
    bool dispose_capturer_locked(OH_AudioCapturer* cap, bool may_started) {
        if (!cap) return true;
        bool running = may_started;
        if (may_started) {
            const auto rc = OH_AudioCapturer_Stop(cap);
            if (rc == AUDIOSTREAM_SUCCESS || rc == AUDIOSTREAM_ERROR_ILLEGAL_STATE) running = false;
        }
        if (OH_AudioCapturer_Release(cap) == AUDIOSTREAM_SUCCESS) {
            if (unreleased_capturer_ == cap) { unreleased_capturer_ = nullptr; unreleased_may_be_running_ = false; }
            return true;
        }
        unreleased_capturer_ = cap;
        unreleased_may_be_running_ = running;
        return false;
    }

    void stop_ingest_thread_locked() {
        { std::lock_guard<std::mutex> lk(queue_mu_); ingest_stop_ = true; capture_ring_.clear(); }
        queue_cv_.notify_all();
        if (ingest_thread_.joinable() && ingest_thread_.get_id() != std::this_thread::get_id()) ingest_thread_.join();
    }

    bool stop_existing_locked() {
        active_.store(false, std::memory_order_release);
        bool ok = true;
        if (capturer_) { auto* c = capturer_; capturer_ = nullptr; ok = dispose_capturer_locked(c, true) && ok; }
        if (unreleased_capturer_) ok = dispose_capturer_locked(unreleased_capturer_, unreleased_may_be_running_) && ok;
        stop_ingest_thread_locked();
        { std::lock_guard<std::mutex> lk(cb_mu_); on_frame_ = nullptr; }
        return ok && !unreleased_capturer_ && !unreleased_may_be_running_;
    }

    static void try_lock_builtin_mic(OH_AudioCapturer* cap) {
        const auto& enh = EnhanceApi::get();
        OH_AudioDeviceEnhanceManager* em = nullptr;
        if (!cap || !enh.loaded || enh.get_mgr(&em) != AUDIOCOMMON_RESULT_SUCCESS || !em) return;
        if (enh.is_supported) {
            bool sup = false;
            if (enh.is_supported(em, &sup) != AUDIOCOMMON_RESULT_SUCCESS || !sup) return;
        }
        with_builtin_mic_device([&](OH_AudioDeviceDescriptor* d) {
            if (enh.select_input(em, cap, d) == AUDIOCOMMON_RESULT_SUCCESS) {
                offline_ai::log_info("OhosAudio", "Locked OHAudio capturer to built-in MIC");
            }
        });
    }

    static void on_read_data(OH_AudioCapturer*, void* ud, void* data, int32_t bytes) {
        auto* self = static_cast<OhosAudioInputAdapter*>(ud);
        if (!self || !data || bytes < 2 || !self->active_.load(std::memory_order_acquire)) return;
        const auto t0 = std::chrono::steady_clock::now();
        bool notify = false;
        {
            std::lock_guard<std::mutex> lk(self->queue_mu_);
            if (self->ingest_stop_) return;
            self->dropped_samples_ += self->capture_ring_.push(static_cast<const int16_t*>(data), static_cast<size_t>(bytes) / 2);
            ++self->cb_calls_;
            notify = self->capture_ring_.size() >= 640;
            self->max_cb_us_ = std::max<int64_t>(self->max_cb_us_,
                static_cast<int64_t>(std::chrono::duration_cast<std::chrono::microseconds>(std::chrono::steady_clock::now() - t0).count()));
        }
        if (notify) self->queue_cv_.notify_one();
    }

    void run_ingest_loop() {
        offline_ai::PlatformHooks::instance().apply_thread_qos(offline_ai::ThreadQosClass::Utility);
        constexpr size_t kChunk = 640;
        int16_t raw[kChunk];
        float frame[kChunk];
        offline_ai::MicSignalProcessor proc;
        uint64_t frames = 0;
        double acc_raw = 0.0, acc_out = 0.0;
        float peak = 0.0f;
        while (true) {
            size_t qrem = 0;
            uint64_t drop = 0, cbs = 0;
            int64_t max_us = 0;
            {
                std::unique_lock<std::mutex> lk(queue_mu_);
                queue_cv_.wait(lk, [&]() { return ingest_stop_ || !active_.load(std::memory_order_acquire) || capture_ring_.size() >= kChunk; });
                if (ingest_stop_ || !active_.load(std::memory_order_acquire)) break;
                if (!capture_ring_.pop_exact(raw, kChunk)) continue;
                qrem = capture_ring_.size(); drop = dropped_samples_; cbs = cb_calls_; max_us = max_cb_us_;
            }
            if (!active_.load(std::memory_order_acquire)) break;
            const auto st = proc.process_i16_to_f32(raw, frame, kChunk);
            acc_raw += st.raw_rms; acc_out += st.out_rms; peak = std::max(peak, st.raw_peak);
            if (++frames % 125 == 0) {
                offline_ai::log_info("OhosAudio", "[MicStats] t=%llus raw=%.4f out=%.4f peak=%.3f agc=%.2fx q=%zu drop=%llu cb=%llu maxUs=%lld",
                    static_cast<unsigned long long>((frames * 40) / 1000), acc_raw / 125.0, acc_out / 125.0, peak, st.agc_gain,
                    qrem, static_cast<unsigned long long>(drop), static_cast<unsigned long long>(cbs), static_cast<long long>(max_us));
                acc_raw = acc_out = 0.0; peak = 0.0f;
            }
            std::function<void(const float*, size_t)> cb;
            { std::lock_guard<std::mutex> lk(cb_mu_); if (!active_.load(std::memory_order_acquire) || !on_frame_) break; cb = on_frame_; }
            cb(frame, kChunk);
        }
    }

    std::mutex lifecycle_mu_, cb_mu_, clip_mu_, queue_mu_;
    std::condition_variable clip_cv_, queue_cv_;
    bool clip_cancelled_ = false, ingest_stop_ = false, unreleased_may_be_running_ = false;
    offline_ai::BoundedInt16RingBuffer capture_ring_{128000};
    uint64_t dropped_samples_ = 0, cb_calls_ = 0;
    int64_t max_cb_us_ = 0;
    std::thread ingest_thread_;
    OH_AudioCapturer* capturer_ = nullptr;
    OH_AudioCapturer* unreleased_capturer_ = nullptr;
    std::function<void(const float*, size_t)> on_frame_;
    std::atomic<bool> active_{false};
    std::atomic<uint64_t> cancel_seq_{0};
};

// Streaming OHAudio Renderer with gapless multi-clause pipelining, 2.2s warm-hold & 0-underrun idle_draining ring.
class OhosAudioOutputAdapter final : public offline_ai::AudioOutputAdapter {
public:
    ~OhosAudioOutputAdapter() override { abort_all(); }

    int64_t start_stream(int sample_rate_hz, float speed, bool manual) override {
        {
            std::lock_guard<std::mutex> lk(mu_);
            if (!manual && active_token_ > 0 && active_manual_ && !cancelled_) return 0;
        }
        abort_all();
        std::lock_guard<std::mutex> life_lk(lifecycle_mu_);
        const int sr = sample_rate_hz >= 44100 ? 44100 : sample_rate_hz >= 24000 ? 24000 : sample_rate_hz >= 22050 ? 22050 : 16000;
        const float spd = std::max(0.5f, std::min(2.0f, speed));

        OH_AudioStreamBuilder* b = nullptr;
        if (OH_AudioStreamBuilder_Create(&b, AUDIOSTREAM_TYPE_RENDERER) != AUDIOSTREAM_SUCCESS || !b) return 0;
        OH_AudioStreamBuilder_SetSamplingRate(b, sr);
        OH_AudioStreamBuilder_SetChannelCount(b, 1);
        OH_AudioStreamBuilder_SetSampleFormat(b, AUDIOSTREAM_SAMPLE_S16LE);
        OH_AudioStreamBuilder_SetEncodingType(b, AUDIOSTREAM_ENCODING_TYPE_RAW);
        OH_AudioStreamBuilder_SetRendererInfo(b, AUDIOSTREAM_USAGE_MUSIC);
        OH_AudioStreamBuilder_SetRendererWriteDataCallback(b, &OhosAudioOutputAdapter::on_write_data, this);
        OH_AudioStreamBuilder_SetRendererInterruptCallback(b, &OhosAudioOutputAdapter::on_interrupt, this);
        OH_AudioStreamBuilder_SetRendererErrorCallback(b, &OhosAudioOutputAdapter::on_error, this);
        OH_AudioRenderer* rend = nullptr;
        const auto rc = OH_AudioStreamBuilder_GenerateRenderer(b, &rend);
        OH_AudioStreamBuilder_Destroy(b);
        if (rc != AUDIOSTREAM_SUCCESS || !rend) return 0;
        (void)OH_AudioRenderer_SetSpeed(rend, spd);

        std::lock_guard<std::mutex> lk(mu_);
        renderer_ = rend;
        active_token_ = ++next_token_;
        active_manual_ = manual;
        sample_rate_hz_ = sr;
        playback_speed_ = spd;
        cancelled_ = started_ = input_ended_ = idle_draining_ = queue_drained_ = false;
        total_pushed_frames_ = total_audio_frames_ = first_write_ms_ = last_pcm_write_ms_ = underrun_count_ = underrun_ms_ = 0;
        if (pcm_ring_.size() < static_cast<size_t>(sr) * 16u) pcm_ring_.resize(static_cast<size_t>(sr) * 16u);
        ring_head_ = ring_size_ = 0;
        return active_token_;
    }

    void push_pcm_int16(int64_t token, const int16_t* pcm, size_t n) override {
        if (!pcm || n == 0) return;
        bool need_start = false;
        {
            std::lock_guard<std::mutex> lk(mu_);
            if (token != active_token_ || cancelled_ || input_ended_ || !renderer_) return;
            idle_draining_ = queue_drained_ = false;
            ring_push_locked(pcm, n);
            total_pushed_frames_ += static_cast<int64_t>(n);
            need_start = !started_;
        }
        if (need_start) {
            bool failed = false;
            {
                std::lock_guard<std::mutex> life_lk(lifecycle_mu_);
                OH_AudioRenderer* r = nullptr;
                {
                    std::lock_guard<std::mutex> lk(mu_);
                    if (token == active_token_ && !cancelled_ && renderer_ && !started_) { started_ = true; r = renderer_; }
                }
                if (r && OH_AudioRenderer_Start(r) != AUDIOSTREAM_SUCCESS) failed = true;
            }
            if (failed) abort_all();
        }
    }

    void set_idle_draining(int64_t token, bool idle) override {
        {
            std::lock_guard<std::mutex> lk(mu_);
            if (token != active_token_ || cancelled_) return;
            idle_draining_ = idle;
            if (!idle) queue_drained_ = false;
        }
        drain_cv_.notify_all();
    }

    void wake_waiters() override { drain_cv_.notify_all(); }

    offline_ai::AudioStreamStats query_stream_stats(int64_t token) const override {
        std::lock_guard<std::mutex> lk(mu_);
        if (token != active_token_ || cancelled_ || !renderer_) {
            return (token > 0 && token == last_completed_token_) ? last_completed_stats_ : offline_ai::AudioStreamStats{};
        }
        return {total_audio_frames_, total_pushed_frames_,
                sample_rate_hz_ > 0 ? static_cast<int64_t>((static_cast<uint64_t>(ring_size_) * 1000ULL) / sample_rate_hz_) : 0,
                first_write_ms_, underrun_count_, underrun_ms_, true};
    }

    bool wait_until_drained_or_event(int64_t token, std::function<bool()> should_wake_early) override {
        {
            std::lock_guard<std::mutex> lk(mu_);
            if (token != active_token_ || cancelled_ || !renderer_) return true;
            idle_draining_ = true;
            if (ring_size_ == 0) queue_drained_ = true;
        }
        auto wake_now = [&]() -> bool {
            if (!should_wake_early || !should_wake_early()) return false;
            std::lock_guard<std::mutex> lk(mu_);
            return token == active_token_ && !cancelled_ && renderer_ != nullptr;
        };

        // Phase 1: wait for ring buffer to drain into OHAudio
        while (true) {
            if (wake_now()) return false;
            std::unique_lock<std::mutex> lk(mu_);
            if (cancelled_ || token != active_token_ || !renderer_ || !started_) {
                lk.unlock(); release_token(token); return true;
            }
            if (ring_size_ == 0) break;
            drain_cv_.wait_for(lk, std::chrono::milliseconds(250));
        }

        // Phase 2: 2.2s warm hold for live streaming, 200-650ms HW drain for manual replay
        int64_t hw_target = 0, anchor_ms = 0;
        {
            std::lock_guard<std::mutex> lk(mu_);
            if (cancelled_ || token != active_token_ || !renderer_) { release_token(token); return true; }
            hw_target = total_audio_frames_;
            anchor_ms = last_pcm_write_ms_ > 0 ? last_pcm_write_ms_ : now_ms();
        }
        const bool warm_hold = static_cast<bool>(should_wake_early);
        const int64_t min_fin = anchor_ms + 200, max_fin = anchor_ms + (warm_hold ? 2200 : 650);
        int64_t last_pos = -1, last_ts = -1;
        int stalls = 0;

        while (hw_target > 0) {
            if (wake_now()) return false;
            {
                std::unique_lock<std::mutex> lk(mu_);
                if (cancelled_ || token != active_token_ || !renderer_) break;
                if (ring_size_ > 0) { idle_draining_ = queue_drained_ = false; return false; }
                drain_cv_.wait_for(lk, std::chrono::milliseconds(warm_hold ? 100 : 60));
                if (cancelled_ || token != active_token_ || !renderer_) break;
            }
            const int64_t now = now_ms();
            if (now >= max_fin) break;
            if (warm_hold) continue;
            int64_t fpos = 0, ts = 0;
            bool ts_ok = false, active_now = false;
            {
                std::lock_guard<std::mutex> life_lk(lifecycle_mu_);
                OH_AudioRenderer* r = nullptr;
                { std::lock_guard<std::mutex> lk(mu_); if (!cancelled_ && token == active_token_ && renderer_) { r = renderer_; active_now = true; } }
                if (r) ts_ok = OH_AudioRenderer_GetAudioTimestampInfo(r, &fpos, &ts) == AUDIOSTREAM_SUCCESS;
            }
            if (!active_now) break;
            if (ts_ok) {
                if (fpos >= hw_target && now >= min_fin) break;
                if (fpos == last_pos && ts == last_ts) { if (++stalls >= 2 && now >= min_fin) break; }
                else { last_pos = fpos; last_ts = ts; stalls = 0; }
            } else if (now >= min_fin) break;
        }
        if (wake_now()) return false;

        int64_t frames = 0, ur = 0, ur_ms = 0;
        bool ok = false;
        {
            std::lock_guard<std::mutex> lk(mu_);
            ok = !cancelled_ && token == active_token_;
            frames = total_audio_frames_; ur = underrun_count_; ur_ms = underrun_ms_;
            input_ended_ = true;
        }
        release_token(token);
        if (ok) offline_ai::log_info("OhosAudio", "OHAudio drained (frames=%lld ur=%lld urMs=%lld)",
                                     static_cast<long long>(frames), static_cast<long long>(ur), static_cast<long long>(ur_ms));
        return true;
    }

    bool end_and_wait_drain(int64_t token) override {
        {
            std::lock_guard<std::mutex> lk(mu_);
            if (token != active_token_ || cancelled_ || !renderer_) return false;
            input_ended_ = idle_draining_ = true;
        }
        drain_cv_.notify_all();
        (void)wait_until_drained_or_event(token, nullptr);
        std::lock_guard<std::mutex> lk(mu_);
        return !cancelled_;
    }

    void abort_all() override {
        { std::lock_guard<std::mutex> lk(mu_); cancelled_ = true; ring_head_ = ring_size_ = 0; }
        drain_cv_.notify_all();
        release_token_impl(0, true);
    }

private:
    static int64_t now_ms() {
        return std::chrono::duration_cast<std::chrono::milliseconds>(std::chrono::steady_clock::now().time_since_epoch()).count();
    }

    void ring_push_locked(const int16_t* pcm, size_t n) {
        if (ring_size_ + n > pcm_ring_.size()) {
            std::vector<int16_t> grown(std::max<size_t>(pcm_ring_.size() * 2, ring_size_ + n + 24000u));
            if (ring_size_ > 0) {
                const size_t f = std::min(ring_size_, pcm_ring_.size() - ring_head_);
                std::memcpy(grown.data(), pcm_ring_.data() + ring_head_, f * sizeof(int16_t));
                if (ring_size_ > f) std::memcpy(grown.data() + f, pcm_ring_.data(), (ring_size_ - f) * sizeof(int16_t));
            }
            pcm_ring_.swap(grown);
            ring_head_ = 0;
        }
        const size_t cap = pcm_ring_.size(), tail = (ring_head_ + ring_size_) % cap, f = std::min(n, cap - tail);
        std::memcpy(pcm_ring_.data() + tail, pcm, f * sizeof(int16_t));
        if (n > f) std::memcpy(pcm_ring_.data(), pcm + f, (n - f) * sizeof(int16_t));
        ring_size_ += n;
    }

    size_t ring_pop_locked(int16_t* dst, size_t max_n) {
        const size_t take = std::min(max_n, ring_size_);
        if (take == 0) return 0;
        const size_t cap = pcm_ring_.size(), f = std::min(take, cap - ring_head_);
        std::memcpy(dst, pcm_ring_.data() + ring_head_, f * sizeof(int16_t));
        if (take > f) std::memcpy(dst + f, pcm_ring_.data(), (take - f) * sizeof(int16_t));
        ring_head_ = (ring_head_ + take) % cap;
        ring_size_ -= take;
        return take;
    }

    void release_token(int64_t token) { release_token_impl(token, false); }

    void release_token_impl(int64_t token, bool force_abort) {
        std::lock_guard<std::mutex> life_lk(lifecycle_mu_);
        OH_AudioRenderer* r = nullptr;
        bool was_started = false;
        {
            std::lock_guard<std::mutex> lk(mu_);
            if (!force_abort && token != active_token_) return;
            if (!force_abort) {
                last_completed_token_ = active_token_;
                last_completed_stats_ = {total_audio_frames_, total_pushed_frames_, 0, first_write_ms_, underrun_count_, underrun_ms_, false};
            }
            active_token_ = 0; active_manual_ = false; ring_head_ = ring_size_ = 0;
            r = renderer_; was_started = started_; renderer_ = nullptr; started_ = false;
        }
        drain_cv_.notify_all();
        if (r) {
            if (was_started) { (void)OH_AudioRenderer_Stop(r); (void)OH_AudioRenderer_Flush(r); }
            (void)OH_AudioRenderer_Release(r);
        }
    }

    void cancel_from_cb() {
        { std::lock_guard<std::mutex> lk(mu_); cancelled_ = true; ring_head_ = ring_size_ = 0; }
        drain_cv_.notify_all();
    }

    static void on_interrupt(OH_AudioRenderer*, void* ud, OH_AudioInterrupt_ForceType type, OH_AudioInterrupt_Hint hint) {
        auto* self = static_cast<OhosAudioOutputAdapter*>(ud);
        if (self && type == AUDIOSTREAM_INTERRUPT_FORCE &&
            (hint == AUDIOSTREAM_INTERRUPT_HINT_PAUSE || hint == AUDIOSTREAM_INTERRUPT_HINT_STOP)) self->cancel_from_cb();
    }

    static void on_error(OH_AudioRenderer*, void* ud, OH_AudioStream_Result) {
        if (auto* self = static_cast<OhosAudioOutputAdapter*>(ud)) self->cancel_from_cb();
    }

    static OH_AudioData_Callback_Result on_write_data(OH_AudioRenderer*, void* ud, void* data, int32_t bytes) {
        auto* self = static_cast<OhosAudioOutputAdapter*>(ud);
        const size_t need = (data && bytes > 0) ? static_cast<size_t>(bytes) / sizeof(int16_t) : 0;
        if (!self || need == 0) return AUDIO_DATA_CALLBACK_RESULT_INVALID;
        auto* dst = static_cast<int16_t*>(data);
        bool notify = false;
        OH_AudioData_Callback_Result res = AUDIO_DATA_CALLBACK_RESULT_VALID;
        {
            std::lock_guard<std::mutex> lk(self->mu_);
            if (self->cancelled_ || self->active_token_ == 0) return AUDIO_DATA_CALLBACK_RESULT_INVALID;
            auto record_ur = [&](size_t missing) {
                ++self->underrun_count_;
                if (self->sample_rate_hz_ > 0) {
                    self->underrun_ms_ += static_cast<int64_t>((static_cast<uint64_t>(missing) * 1000ULL) / self->sample_rate_hz_);
                }
            };
            const size_t take = self->ring_pop_locked(dst, need);
            if (take == 0) {
                if (self->input_ended_) { self->queue_drained_ = notify = true; res = AUDIO_DATA_CALLBACK_RESULT_INVALID; }
                else {
                    std::memset(dst, 0, need * sizeof(int16_t));
                    if (self->idle_draining_) { if (!self->queue_drained_) { self->queue_drained_ = notify = true; } }
                    else if (self->total_audio_frames_ > 0) record_ur(need);
                }
            } else {
                const int64_t now = now_ms();
                if (self->first_write_ms_ == 0) self->first_write_ms_ = now;
                self->last_pcm_write_ms_ = now;
                self->total_audio_frames_ += static_cast<int64_t>(take);
                if (take < need) {
                    std::memset(dst + take, 0, (need - take) * sizeof(int16_t));
                    if (!self->idle_draining_ && !self->input_ended_) record_ur(need - take);
                }
                if ((self->input_ended_ || self->idle_draining_) && self->ring_size_ == 0) { self->queue_drained_ = notify = true; }
            }
        }
        if (notify) self->drain_cv_.notify_all();
        return res;
    }

    mutable std::mutex lifecycle_mu_, mu_;
    std::condition_variable drain_cv_;
    OH_AudioRenderer* renderer_ = nullptr;
    int64_t next_token_ = 10, active_token_ = 0, last_completed_token_ = 0;
    int64_t total_pushed_frames_ = 0, total_audio_frames_ = 0, first_write_ms_ = 0, last_pcm_write_ms_ = 0;
    int64_t underrun_count_ = 0, underrun_ms_ = 0;
    int sample_rate_hz_ = 24000;
    float playback_speed_ = 1.0f;
    bool active_manual_ = false, cancelled_ = false, started_ = false, input_ended_ = false, idle_draining_ = false, queue_drained_ = false;
    offline_ai::AudioStreamStats last_completed_stats_;
    std::vector<int16_t> pcm_ring_;
    size_t ring_head_ = 0, ring_size_ = 0;
};

}  // namespace ohos_audio
