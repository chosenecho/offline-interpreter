#pragma once

#include <cstdint>
#include <memory>
#include <string>
#include <vector>

#include "offline_ai/silero_vad_engine.h"

namespace offline_ai {

struct VadPresetConfig {
    std::string id = "BALANCED";
    float threshold = 0.40f;
    float min_speech_sec = 0.35f;
    float min_silence_sec = 1.15f;
    float max_speech_sec = 28.0f;

    static VadPresetConfig from_id(const std::string& id);
};

struct EndpointTickResult {
    bool started = false;
    std::vector<float> pre_roll_audio;
    std::vector<float> live_frame;
    std::vector<float> probe_audio;
    bool ended = false;
    std::vector<float> end_audio;
    std::string end_cause;  // "silence" | "maxLength" | "pause" | "speakerSwitch"
    std::vector<float> remainder_start;
};

struct WatchdogTickResult {
    std::vector<float> flush_audio;
    std::vector<float> probe_audio;
    std::string flush_cause;
};

// 1:1 C++17 port of VadWatchdog.ets:
// Single-instance Silero-VAD v5 (with automatic RMS energy fallback when no ONNX model is loaded),
// 300ms pre-roll ring, configurable silence endpoint, 28s safety fuse with trailing pause valley split,
// and mid-stream speaker-switch probe trigger.
class VadEndpoint {
public:
    static constexpr int kSampleRate = 16000;
    static constexpr size_t kMaxRingSamples = 160000;      // 10.0s (legacy watchdog mode)
    static constexpr size_t kMaxEndpointSamples = 448000;  // 28.0s (streaming endpoint safety fuse)
    static constexpr float kWatchdogMinSpeechSec = 0.10f;
    static constexpr float kWatchdogMinSilenceSec = 0.12f;

    VadEndpoint() = default;

    bool init_silero(const std::string& onnx_path, std::string& err);
    void release_silero();

    void set_preset(const VadPresetConfig& preset);
    const VadPresetConfig& preset() const { return preset_; }
    std::string backend_label() const;
    bool is_silero_ready() const { return vad_ != nullptr && vad_->is_ready(); }

    int64_t window_version() const { return window_generation_; }
    int64_t window_head() const { return accepted_samples_ - static_cast<int64_t>(ring_.size()); }

    WatchdogTickResult accept_watchdog_frame(const float* frame, size_t n, bool allow_streaming_probe);
    EndpointTickResult accept_endpoint_frame(const float* frame, size_t n, bool allow_probe = false);

    std::vector<float> peek_ring_copy() const { return ring_; }
    void consume_prefix(size_t cut_sample);
    std::vector<float> drain_pause_tail();
    void reset();

    static int find_trailing_pause_valley(const std::vector<float>& full, size_t min_speech_samples);
    static bool decode_pcm_or_wav(const uint8_t* bytes, size_t n_bytes, std::vector<float>& out_pcm);

private:
    bool detect_frame_speech(const float* frame, size_t n);
    void push_pre_roll(const float* frame, size_t n);
    void clear_ring();

    std::unique_ptr<SileroVadEngine> vad_;
    VadPresetConfig preset_ = VadPresetConfig::from_id("BALANCED");

    std::vector<float> ring_;
    std::vector<float> pre_roll_;
    int64_t window_generation_ = 0;
    int64_t accepted_samples_ = 0;
    bool in_speech_ = false;
    size_t silence_samples_ = 0;
    size_t since_last_probe_samples_ = 0;
};

}  // namespace offline_ai
