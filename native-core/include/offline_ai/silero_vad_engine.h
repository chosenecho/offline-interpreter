#pragma once

#include <cstddef>
#include <cstdint>
#include <mutex>
#include <string>
#include <vector>

#include "offline_ai/ort_dyn_runner.h"

namespace offline_ai {

// Deterministic hysteresis tracker for streaming VAD probabilities (matching sherpa-onnx Silero-VAD watchdog).
class VadHysteresis {
public:
    VadHysteresis(
        float threshold = 0.5f,
        int min_speech_samples = 1600,   // 0.10 s @ 16 kHz
        int min_silence_samples = 1920   // 0.12 s @ 16 kHz
    )
        : threshold_(threshold),
          min_speech_samples_(min_speech_samples),
          min_silence_samples_(min_silence_samples) {}

    void configure(float threshold, int min_speech_samples, int min_silence_samples) {
        threshold_ = threshold;
        min_speech_samples_ = min_speech_samples;
        min_silence_samples_ = min_silence_samples;
    }

    void reset() {
        triggered_ = false;
        speech_acc_ = 0;
        silence_acc_ = 0;
        last_prob_ = 0.0f;
    }

    bool update(float speech_prob, int window_samples) {
        last_prob_ = speech_prob;
        const bool is_speech = speech_prob >= threshold_;
        if (!triggered_) {
            if (is_speech) {
                speech_acc_ += window_samples;
                if (speech_acc_ >= min_speech_samples_) {
                    triggered_ = true;
                    silence_acc_ = 0;
                }
            } else {
                speech_acc_ = 0;
            }
        } else {
            if (is_speech) {
                silence_acc_ = 0;
            } else {
                silence_acc_ += window_samples;
                if (silence_acc_ >= min_silence_samples_) {
                    triggered_ = false;
                    speech_acc_ = 0;
                    silence_acc_ = 0;
                }
            }
        }
        return triggered_;
    }

    bool is_triggered() const { return triggered_; }
    float last_prob() const { return last_prob_; }

private:
    float threshold_ = 0.5f;
    int min_speech_samples_ = 1600;
    int min_silence_samples_ = 1920;
    bool triggered_ = false;
    int speech_acc_ = 0;
    int silence_acc_ = 0;
    float last_prob_ = 0.0f;
};

// Pure C++ single-session Silero-VAD v5 engine via OrtDynRunner (replaces dual sherpa_onnx Vad sessions):
//   - Sample rate: 16 kHz, window: 512 samples (32 ms), context: 64 samples -> input [1, 576]
//   - Recurrent state: [2, 1, 128] float32, sr: scalar int64 = 16000
//   - Zero heap allocations on the 40ms audio hot path.
class SileroVadEngine {
public:
    static constexpr int kSampleRate = 16000;
    static constexpr int kWindowSamples = 512;
    static constexpr int kContextSamples = 64;
    static constexpr size_t kStateSize = 2 * 1 * 128;

    ~SileroVadEngine();

    bool init(
        const std::string& onnx_path,
        float threshold,
        float min_speech_sec,
        float min_silence_sec,
        std::string& err
    );

    void configure(float threshold, float min_speech_sec, float min_silence_sec);
    void reset();
    void release();

    // Feed arbitrary-length PCM frame (e.g. 640 samples = 40ms). Runs Silero-VAD v5 on every complete
    // 512-sample window and returns whether speech is currently detected (with hysteresis).
    bool accept_frame(const float* samples, size_t count, float* out_max_prob = nullptr);

    bool is_ready() const { return ready_; }
    const std::string& backend() const { return backend_; }

private:
    std::mutex mu_;
    OrtDynRunner ort_;
    bool ready_ = false;
    std::string backend_ = "none";

    VadHysteresis hysteresis_;
    std::vector<float> pending_;
    float context_[kContextSamples]{};
    float input_buf_[kContextSamples + kWindowSamples]{};
    float state_[kStateSize]{};
};

}  // namespace offline_ai
