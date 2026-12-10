#pragma once

#include <dlfcn.h>
#include <ohaudio/native_audio_device_enhance_manager.h>
#include <ohaudio/native_audio_routing_manager.h>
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
#include <deque>
#include <functional>
#include <mutex>
#include <string>
#include <vector>

#include "offline_ai/core_session.h"
#include "offline_ai/platform_hooks.h"

namespace ohos_audio {

struct EnhanceApi {
    using GetMgrFn = OH_AudioCommon_Result (*)(OH_AudioDeviceEnhanceManager**);
    using IsSupportedFn = OH_AudioCommon_Result (*)(OH_AudioDeviceEnhanceManager*, bool*);
    using SelectInputFn = OH_AudioCommon_Result (*)(
        OH_AudioDeviceEnhanceManager*, OH_AudioCapturer*, OH_AudioDeviceDescriptor*);

    GetMgrFn get_mgr = nullptr;
    IsSupportedFn is_supported = nullptr;
    SelectInputFn select_input = nullptr;
    bool loaded = false;

    static const EnhanceApi& get() {
        static EnhanceApi api = []() {
            EnhanceApi a;
            a.get_mgr = reinterpret_cast<GetMgrFn>(
                dlsym(RTLD_DEFAULT, "OH_AudioManager_GetAudioDeviceEnhanceManager"));
            a.is_supported = reinterpret_cast<IsSupportedFn>(
                dlsym(RTLD_DEFAULT, "OH_AudioDeviceEnhanceManager_IsEnhancedRoutingSupported"));
            a.select_input = reinterpret_cast<SelectInputFn>(
                dlsym(RTLD_DEFAULT, "OH_AudioDeviceEnhanceManager_SelectInputDeviceForAudioCapturer"));
            a.loaded = (a.get_mgr != nullptr && a.select_input != nullptr);
            return a;
        }();
        return api;
    }
};

// HarmonyOS NDK OHAudio Capturer (16kHz mono S16LE VOICE_RECOGNITION + built-in MIC lock).
// Feeds captured PCM directly into C++ CoreSession with zero ArkTS ArrayBuffer roundtrip.
class OhosAudioInputAdapter final : public offline_ai::AudioInputAdapter {
public:
    ~OhosAudioInputAdapter() override {
        stop_capture();
    }

    offline_ai::AudioRouteStatus query_route_info() override {
        offline_ai::AudioRouteStatus status;
        OH_AudioRoutingManager* rm = nullptr;
        if (OH_AudioManager_GetAudioRoutingManager(&rm) != AUDIOCOMMON_RESULT_SUCCESS || !rm) {
            return status;
        }
        OH_AudioDeviceDescriptorArray* devs = nullptr;
        if (OH_AudioRoutingManager_GetDevices(rm, AUDIO_DEVICE_FLAG_INPUT, &devs) == AUDIOCOMMON_RESULT_SUCCESS &&
            devs != nullptr) {
            for (uint32_t i = 0; i < devs->size; ++i) {
                OH_AudioDeviceDescriptor* d = devs->descriptors[i];
                if (!d) continue;
                OH_AudioDevice_Type dtype = AUDIO_DEVICE_TYPE_INVALID;
                if (OH_AudioDeviceDescriptor_GetDeviceType(d, &dtype) == AUDIOCOMMON_RESULT_SUCCESS &&
                    dtype == AUDIO_DEVICE_TYPE_MIC) {
                    status.is_built_in_mic_available = true;
                    char* name = nullptr;
                    if (OH_AudioDeviceDescriptor_GetDeviceName(d, &name) == AUDIOCOMMON_RESULT_SUCCESS &&
                        name != nullptr && name[0] != '\0') {
                        status.built_in_mic_name = name;
                    } else {
                        status.built_in_mic_name = "内置麦克风";
                    }
                    break;
                }
            }
            OH_AudioRoutingManager_ReleaseDevices(rm, devs);
        }

        const auto& enh = EnhanceApi::get();
        if (status.is_built_in_mic_available && enh.loaded) {
            OH_AudioDeviceEnhanceManager* em = nullptr;
            if (enh.get_mgr(&em) == AUDIOCOMMON_RESULT_SUCCESS && em != nullptr) {
                bool supported = true;
                if (enh.is_supported != nullptr) {
                    if (enh.is_supported(em, &supported) != AUDIOCOMMON_RESULT_SUCCESS) {
                        supported = false;
                    }
                }
                status.is_mic_locked = supported;
            }
        }
        return status;
    }

    bool start_capture(std::function<void(const float* pcm, size_t n)> on_frame) override {
        stop_capture();
        std::lock_guard<std::mutex> lifecycle_lk(lifecycle_mu_);
        cancel_pending_.store(false, std::memory_order_release);

        OH_AudioStreamBuilder* builder = nullptr;
        if (OH_AudioStreamBuilder_Create(&builder, AUDIOSTREAM_TYPE_CAPTURER) != AUDIOSTREAM_SUCCESS || !builder) {
            offline_ai::log_error("OhosAudio", "OH_AudioStreamBuilder_Create(CAPTURER) failed");
            return false;
        }

        OH_AudioStreamBuilder_SetSamplingRate(builder, 16000);
        OH_AudioStreamBuilder_SetChannelCount(builder, 1);
        OH_AudioStreamBuilder_SetSampleFormat(builder, AUDIOSTREAM_SAMPLE_S16LE);
        OH_AudioStreamBuilder_SetEncodingType(builder, AUDIOSTREAM_ENCODING_TYPE_RAW);
        OH_AudioStreamBuilder_SetCapturerInfo(builder, AUDIOSTREAM_SOURCE_TYPE_VOICE_RECOGNITION);
        OH_AudioStreamBuilder_SetFrameSizeInCallback(builder, 640);  // 40ms @ 16kHz
        OH_AudioStreamBuilder_SetCapturerReadDataCallback(builder, &OhosAudioInputAdapter::on_read_data, this);

        {
            std::lock_guard<std::mutex> cb_lk(cb_mu_);
            on_frame_ = std::move(on_frame);
            active_.store(true, std::memory_order_release);
        }

        OH_AudioCapturer* cap = nullptr;
        const OH_AudioStream_Result gen_rc = OH_AudioStreamBuilder_GenerateCapturer(builder, &cap);
        OH_AudioStreamBuilder_Destroy(builder);
        if (gen_rc != AUDIOSTREAM_SUCCESS || !cap) {
            {
                std::lock_guard<std::mutex> cb_lk(cb_mu_);
                active_.store(false, std::memory_order_release);
                on_frame_ = nullptr;
            }
            offline_ai::log_error("OhosAudio", "GenerateCapturer failed rc=%d", static_cast<int>(gen_rc));
            return false;
        }

        if (cancel_pending_.load(std::memory_order_acquire)) {
            active_.store(false, std::memory_order_release);
            OH_AudioCapturer_Release(cap);
            return false;
        }

        try_lock_builtin_mic(cap);

        const OH_AudioStream_Result start_rc = OH_AudioCapturer_Start(cap);
        if (start_rc != AUDIOSTREAM_SUCCESS || cancel_pending_.load(std::memory_order_acquire)) {
            active_.store(false, std::memory_order_release);
            OH_AudioCapturer_Stop(cap);
            OH_AudioCapturer_Release(cap);
            {
                std::lock_guard<std::mutex> cb_lk(cb_mu_);
                on_frame_ = nullptr;
            }
            offline_ai::log_error("OhosAudio", "OH_AudioCapturer_Start failed rc=%d", static_cast<int>(start_rc));
            return false;
        }

        capturer_ = cap;
        offline_ai::log_info("OhosAudio", "OHAudio capturer started (16kHz S16LE VOICE_RECOGNITION)");
        return true;
    }

    bool stop_capture() override {
        active_.store(false, std::memory_order_release);
        cancel_pending_.store(true, std::memory_order_release);
        std::lock_guard<std::mutex> lifecycle_lk(lifecycle_mu_);
        OH_AudioCapturer* cap = capturer_;
        capturer_ = nullptr;
        {
            std::lock_guard<std::mutex> cb_lk(cb_mu_);
            on_frame_ = nullptr;
        }
        bool ok = true;
        if (cap != nullptr) {
            const auto stop_rc = OH_AudioCapturer_Stop(cap);
            if (stop_rc != AUDIOSTREAM_SUCCESS && stop_rc != AUDIOSTREAM_ERROR_ILLEGAL_STATE) {
                offline_ai::log_warn("OhosAudio", "OH_AudioCapturer_Stop rc=%d", static_cast<int>(stop_rc));
                ok = false;
            }
            const auto rel_rc = OH_AudioCapturer_Release(cap);
            if (rel_rc != AUDIOSTREAM_SUCCESS) {
                offline_ai::log_warn("OhosAudio", "OH_AudioCapturer_Release rc=%d", static_cast<int>(rel_rc));
                ok = false;
            }
        }
        return ok;
    }

    void cancel_pending_capture() override {
        cancel_pending_.store(true, std::memory_order_release);
        active_.store(false, std::memory_order_release);
    }

    bool record_clip(
        int duration_ms,
        std::function<void(float progress, float rms)> on_progress,
        std::vector<float>& out_pcm
    ) override {
        out_pcm.clear();
        const size_t target_samples = static_cast<size_t>(std::max(1600, (16000 * duration_ms) / 1000));
        out_pcm.reserve(target_samples);

        std::mutex clip_mu;
        std::condition_variable clip_cv;
        bool done = false;

        const bool started = start_capture([&](const float* pcm, size_t n) {
            if (!pcm || n == 0) return;
            double sum_sq = 0.0;
            for (size_t i = 0; i < n; ++i) sum_sq += static_cast<double>(pcm[i]) * pcm[i];
            const float rms = static_cast<float>(std::sqrt(sum_sq / static_cast<double>(n)));

            float progress = 0.0f;
            bool finished_now = false;
            {
                std::lock_guard<std::mutex> lk(clip_mu);
                if (done) return;
                const size_t remain = target_samples > out_pcm.size() ? (target_samples - out_pcm.size()) : 0;
                const size_t take = std::min(remain, n);
                if (take > 0) {
                    out_pcm.insert(out_pcm.end(), pcm, pcm + take);
                }
                progress = std::min(1.0f, static_cast<float>(out_pcm.size()) / static_cast<float>(target_samples));
                if (out_pcm.size() >= target_samples) {
                    done = true;
                    finished_now = true;
                }
            }
            if (on_progress) on_progress(progress, rms);
            if (finished_now) clip_cv.notify_all();
        });
        if (!started) return false;

        {
            std::unique_lock<std::mutex> lk(clip_mu);
            clip_cv.wait_for(lk, std::chrono::milliseconds(duration_ms + 600), [&]() {
                return done || !active_.load(std::memory_order_acquire);
            });
        }
        stop_capture();
        return !out_pcm.empty();
    }

private:
    static void try_lock_builtin_mic(OH_AudioCapturer* cap) {
        const auto& enh = EnhanceApi::get();
        if (!cap || !enh.loaded) return;
        OH_AudioDeviceEnhanceManager* em = nullptr;
        if (enh.get_mgr(&em) != AUDIOCOMMON_RESULT_SUCCESS || !em) return;
        if (enh.is_supported != nullptr) {
            bool supported = false;
            if (enh.is_supported(em, &supported) != AUDIOCOMMON_RESULT_SUCCESS || !supported) return;
        }
        OH_AudioRoutingManager* rm = nullptr;
        if (OH_AudioManager_GetAudioRoutingManager(&rm) != AUDIOCOMMON_RESULT_SUCCESS || !rm) return;
        OH_AudioDeviceDescriptorArray* devs = nullptr;
        if (OH_AudioRoutingManager_GetDevices(rm, AUDIO_DEVICE_FLAG_INPUT, &devs) == AUDIOCOMMON_RESULT_SUCCESS &&
            devs != nullptr) {
            for (uint32_t i = 0; i < devs->size; ++i) {
                OH_AudioDeviceDescriptor* d = devs->descriptors[i];
                if (!d) continue;
                OH_AudioDevice_Type dtype = AUDIO_DEVICE_TYPE_INVALID;
                if (OH_AudioDeviceDescriptor_GetDeviceType(d, &dtype) == AUDIOCOMMON_RESULT_SUCCESS &&
                    dtype == AUDIO_DEVICE_TYPE_MIC) {
                    const auto rc = enh.select_input(em, cap, d);
                    if (rc == AUDIOCOMMON_RESULT_SUCCESS) {
                        offline_ai::log_info("OhosAudio", "Locked OHAudio capturer to built-in MIC");
                    } else {
                        offline_ai::log_warn("OhosAudio", "SelectInputDeviceForAudioCapturer rc=%d", static_cast<int>(rc));
                    }
                    break;
                }
            }
            OH_AudioRoutingManager_ReleaseDevices(rm, devs);
        }
    }

    static void on_read_data(OH_AudioCapturer* /*capturer*/, void* user_data, void* audio_data, int32_t audio_data_size) {
        auto* self = static_cast<OhosAudioInputAdapter*>(user_data);
        if (!self || !audio_data || audio_data_size < 2 || !self->active_.load(std::memory_order_acquire)) {
            return;
        }
        std::function<void(const float*, size_t)> cb;
        {
            std::lock_guard<std::mutex> lk(self->cb_mu_);
            if (!self->active_.load(std::memory_order_acquire) || !self->on_frame_) return;
            cb = self->on_frame_;
        }
        const size_t n = static_cast<size_t>(audio_data_size) / 2;
        const auto* src = static_cast<const int16_t*>(audio_data);
        float stack_buf[2048];
        if (n <= 2048) {
            for (size_t i = 0; i < n; ++i) {
                stack_buf[i] = static_cast<float>(src[i]) * (1.0f / 32768.0f);
            }
            cb(stack_buf, n);
        } else {
            std::vector<float> heap_buf(n);
            for (size_t i = 0; i < n; ++i) {
                heap_buf[i] = static_cast<float>(src[i]) * (1.0f / 32768.0f);
            }
            cb(heap_buf.data(), n);
        }
    }

    std::mutex lifecycle_mu_;
    std::mutex cb_mu_;
    OH_AudioCapturer* capturer_ = nullptr;
    std::function<void(const float*, size_t)> on_frame_;
    std::atomic<bool> active_{false};
    std::atomic<bool> cancel_pending_{false};
};

// HarmonyOS NDK OHAudio Streaming Renderer (24kHz mono S16LE MUSIC + hardware SetSpeed + interruptible drain).
// Fed directly by Qwen3TtsEngine::synthesize_stream chunks in C++ with zero ArkTS roundtrip.
class OhosAudioOutputAdapter final : public offline_ai::AudioOutputAdapter {
public:
    ~OhosAudioOutputAdapter() override {
        abort_all();
    }

    int64_t start_stream(int sample_rate_hz, float speed, bool manual) override {
        {
            std::lock_guard<std::mutex> lk(mu_);
            if (!manual && active_token_ > 0 && active_manual_ && !cancelled_) {
                return 0;  // Never interrupt an active user-triggered replay or voice preview
            }
        }
        abort_all();

        std::lock_guard<std::mutex> life_lk(lifecycle_mu_);
        const int sr = resolve_sr(sample_rate_hz);
        const float clamped_speed = std::max(0.5f, std::min(2.0f, speed));

        OH_AudioStreamBuilder* builder = nullptr;
        if (OH_AudioStreamBuilder_Create(&builder, AUDIOSTREAM_TYPE_RENDERER) != AUDIOSTREAM_SUCCESS || !builder) {
            offline_ai::log_error("OhosAudio", "OH_AudioStreamBuilder_Create(RENDERER) failed");
            return 0;
        }
        OH_AudioStreamBuilder_SetSamplingRate(builder, sr);
        OH_AudioStreamBuilder_SetChannelCount(builder, 1);
        OH_AudioStreamBuilder_SetSampleFormat(builder, AUDIOSTREAM_SAMPLE_S16LE);
        OH_AudioStreamBuilder_SetEncodingType(builder, AUDIOSTREAM_ENCODING_TYPE_RAW);
        OH_AudioStreamBuilder_SetRendererInfo(builder, AUDIOSTREAM_USAGE_MUSIC);
        OH_AudioStreamBuilder_SetRendererWriteDataCallback(builder, &OhosAudioOutputAdapter::on_write_data, this);

        OH_AudioRenderer* rend = nullptr;
        const OH_AudioStream_Result gen_rc = OH_AudioStreamBuilder_GenerateRenderer(builder, &rend);
        OH_AudioStreamBuilder_Destroy(builder);
        if (gen_rc != AUDIOSTREAM_SUCCESS || !rend) {
            offline_ai::log_error("OhosAudio", "GenerateRenderer failed rc=%d", static_cast<int>(gen_rc));
            return 0;
        }
        (void)OH_AudioRenderer_SetSpeed(rend, clamped_speed);

        std::lock_guard<std::mutex> lk(mu_);
        const int64_t token = ++next_token_;
        renderer_ = rend;
        active_token_ = token;
        active_manual_ = manual;
        sample_rate_hz_ = sr;
        playback_speed_ = clamped_speed;
        cancelled_ = false;
        started_ = false;
        input_ended_ = false;
        queue_drained_ = false;
        total_audio_frames_ = 0;
        first_write_ms_ = 0;
        pcm_queue_.clear();
        return token;
    }

    void push_pcm_int16(int64_t token, const int16_t* pcm, size_t n_samples) override {
        if (!pcm || n_samples == 0) return;
        bool need_start = false;
        {
            std::lock_guard<std::mutex> lk(mu_);
            if (token != active_token_ || cancelled_ || input_ended_ || !renderer_) return;
            const auto* bytes = reinterpret_cast<const uint8_t*>(pcm);
            pcm_queue_.insert(pcm_queue_.end(), bytes, bytes + n_samples * 2);
            need_start = !started_;
        }
        if (need_start) {
            bool start_failed = false;
            {
                std::lock_guard<std::mutex> life_lk(lifecycle_mu_);
                OH_AudioRenderer* to_start = nullptr;
                {
                    std::lock_guard<std::mutex> lk(mu_);
                    if (token == active_token_ && !cancelled_ && renderer_ != nullptr && !started_) {
                        started_ = true;
                        to_start = renderer_;
                    }
                }
                if (to_start != nullptr) {
                    const auto rc = OH_AudioRenderer_Start(to_start);
                    if (rc != AUDIOSTREAM_SUCCESS) {
                        offline_ai::log_warn("OhosAudio", "OH_AudioRenderer_Start failed rc=%d", static_cast<int>(rc));
                        start_failed = true;
                    } else {
                        offline_ai::log_info("OhosAudio", "OHAudio renderer started (sr=%dHz speed=%.2fx)",
                                             sample_rate_hz_, playback_speed_);
                    }
                }
            }
            if (start_failed) {
                abort_all();
            }
        }
    }

    bool end_and_wait_drain(int64_t token) override {
        int sr = 24000;
        float speed = 1.0f;
        int64_t total_frames = 0;
        int64_t first_ms = 0;
        {
            std::unique_lock<std::mutex> lk(mu_);
            if (token != active_token_ || cancelled_ || !renderer_) return false;
            input_ended_ = true;
            if (!started_) {
                lk.unlock();
                release_token(token);
                return false;
            }
            if (pcm_queue_.empty()) queue_drained_ = true;
            drain_cv_.wait(lk, [&]() {
                return cancelled_ || token != active_token_ || queue_drained_ || pcm_queue_.empty();
            });
            if (cancelled_ || token != active_token_) {
                lk.unlock();
                release_token(token);
                return false;
            }
            sr = sample_rate_hz_;
            speed = playback_speed_;
            total_frames = total_audio_frames_;
            first_ms = first_write_ms_;
        }

        // Hardware drain wait (speed-aware floor & ceiling, instantly interruptible by abort_all())
        if (total_frames > 0) {
            const int64_t audio_dur_ms = static_cast<int64_t>(
                std::ceil((static_cast<double>(total_frames) * 1000.0) / std::max(8000.0, static_cast<double>(sr) * speed))
            );
            const int64_t drain_start_ms = now_ms();
            const int64_t elapsed_ms = first_ms > 0 ? std::max<int64_t>(0, drain_start_ms - first_ms) : 0;
            const int64_t remaining_ms = std::max<int64_t>(0, audio_dur_ms - elapsed_ms);
            const int64_t min_finish_ms = drain_start_ms + remaining_ms + 40;
            const int64_t max_finish_ms = drain_start_ms + remaining_ms + 1200;

            int64_t last_pos = -1;
            int64_t last_ts = -1;
            int stall_polls = 0;

            while (true) {
                {
                    std::unique_lock<std::mutex> lk(mu_);
                    if (cancelled_ || token != active_token_) break;
                    drain_cv_.wait_for(lk, std::chrono::milliseconds(40), [&]() {
                        return cancelled_ || token != active_token_;
                    });
                    if (cancelled_ || token != active_token_) break;
                }
                const int64_t now = now_ms();
                if (now >= max_finish_ms) break;
                int64_t fpos = 0;
                int64_t ts = 0;
                bool ts_ok = false;
                bool active_now = false;
                {
                    std::lock_guard<std::mutex> life_lk(lifecycle_mu_);
                    OH_AudioRenderer* rend = nullptr;
                    {
                        std::lock_guard<std::mutex> lk(mu_);
                        if (!cancelled_ && token == active_token_ && renderer_ != nullptr) {
                            rend = renderer_;
                            active_now = true;
                        }
                    }
                    if (rend != nullptr) {
                        ts_ok = (OH_AudioRenderer_GetAudioTimestampInfo(rend, &fpos, &ts) == AUDIOSTREAM_SUCCESS);
                    }
                }
                if (!active_now) break;
                if (ts_ok) {
                    if (fpos >= total_frames && now >= min_finish_ms) break;
                    if (fpos == last_pos && ts == last_ts) {
                        ++stall_polls;
                        if (stall_polls >= 2 && now >= min_finish_ms) break;
                    } else {
                        last_pos = fpos;
                        last_ts = ts;
                        stall_polls = 0;
                    }
                } else if (now >= min_finish_ms) {
                    break;
                }
            }
        }

        bool ok = false;
        {
            std::lock_guard<std::mutex> lk(mu_);
            ok = (!cancelled_ && token == active_token_);
        }
        release_token(token);
        if (ok) {
            offline_ai::log_info("OhosAudio", "OHAudio renderer drained cleanly (frames=%lld)",
                                 static_cast<long long>(total_frames));
        }
        return ok;
    }

    void abort_all() override {
        {
            std::lock_guard<std::mutex> lk(mu_);
            cancelled_ = true;
            pcm_queue_.clear();
        }
        drain_cv_.notify_all();

        std::lock_guard<std::mutex> life_lk(lifecycle_mu_);
        OH_AudioRenderer* rend = nullptr;
        bool was_started = false;
        {
            std::lock_guard<std::mutex> lk(mu_);
            active_token_ = 0;
            active_manual_ = false;
            pcm_queue_.clear();
            rend = renderer_;
            was_started = started_;
            renderer_ = nullptr;
            started_ = false;
        }
        drain_cv_.notify_all();
        if (rend != nullptr) {
            if (was_started) {
                (void)OH_AudioRenderer_Stop(rend);
                (void)OH_AudioRenderer_Flush(rend);
            }
            (void)OH_AudioRenderer_Release(rend);
        }
    }

private:
    static int64_t now_ms() {
        return std::chrono::duration_cast<std::chrono::milliseconds>(
            std::chrono::steady_clock::now().time_since_epoch()
        ).count();
    }

    static int resolve_sr(int sr) {
        if (sr >= 44100) return 44100;
        if (sr >= 24000) return 24000;
        if (sr >= 22050) return 22050;
        return 16000;
    }

    void release_token(int64_t token) {
        std::lock_guard<std::mutex> life_lk(lifecycle_mu_);
        OH_AudioRenderer* rend = nullptr;
        bool was_started = false;
        {
            std::lock_guard<std::mutex> lk(mu_);
            if (token != active_token_) return;
            active_token_ = 0;
            active_manual_ = false;
            pcm_queue_.clear();
            rend = renderer_;
            was_started = started_;
            renderer_ = nullptr;
            started_ = false;
        }
        drain_cv_.notify_all();
        if (rend != nullptr) {
            if (was_started) {
                (void)OH_AudioRenderer_Stop(rend);
                (void)OH_AudioRenderer_Flush(rend);
            }
            (void)OH_AudioRenderer_Release(rend);
        }
    }

    static OH_AudioData_Callback_Result on_write_data(
        OH_AudioRenderer* /*renderer*/,
        void* user_data,
        void* audio_data,
        int32_t audio_data_size
    ) {
        auto* self = static_cast<OhosAudioOutputAdapter*>(user_data);
        if (!self || !audio_data || audio_data_size <= 0) {
            return AUDIO_DATA_CALLBACK_RESULT_INVALID;
        }
        auto* dst = static_cast<uint8_t*>(audio_data);
        const size_t need = static_cast<size_t>(audio_data_size);

        bool notify_drain = false;
        OH_AudioData_Callback_Result result = AUDIO_DATA_CALLBACK_RESULT_VALID;
        {
            std::lock_guard<std::mutex> lk(self->mu_);
            if (self->cancelled_ || self->active_token_ == 0) {
                return AUDIO_DATA_CALLBACK_RESULT_INVALID;
            }
            const size_t avail = self->pcm_queue_.size();
            const size_t take = std::min(need, avail);
            for (size_t i = 0; i < take; ++i) {
                dst[i] = self->pcm_queue_.front();
                self->pcm_queue_.pop_front();
            }
            if (take == 0) {
                if (self->input_ended_) {
                    self->queue_drained_ = true;
                    notify_drain = true;
                    result = AUDIO_DATA_CALLBACK_RESULT_INVALID;
                } else {
                    std::memset(dst, 0, need);
                    result = AUDIO_DATA_CALLBACK_RESULT_VALID;
                }
            } else {
                if (self->first_write_ms_ == 0) {
                    self->first_write_ms_ = now_ms();
                }
                self->total_audio_frames_ += static_cast<int64_t>(take / 2);
                if (take < need) {
                    std::memset(dst + take, 0, need - take);
                }
                if (self->input_ended_ && self->pcm_queue_.empty()) {
                    self->queue_drained_ = true;
                    notify_drain = true;
                }
                result = AUDIO_DATA_CALLBACK_RESULT_VALID;
            }
        }
        if (notify_drain) self->drain_cv_.notify_all();
        return result;
    }

    std::mutex lifecycle_mu_;
    std::mutex mu_;
    std::condition_variable drain_cv_;
    OH_AudioRenderer* renderer_ = nullptr;
    int64_t next_token_ = 10;
    int64_t active_token_ = 0;
    bool active_manual_ = false;
    int sample_rate_hz_ = 24000;
    float playback_speed_ = 1.0f;
    bool cancelled_ = false;
    bool started_ = false;
    bool input_ended_ = false;
    bool queue_drained_ = false;
    int64_t total_audio_frames_ = 0;
    int64_t first_write_ms_ = 0;
    std::deque<uint8_t> pcm_queue_;
};

}  // namespace ohos_audio
