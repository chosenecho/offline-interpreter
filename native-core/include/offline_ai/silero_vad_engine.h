#pragma once

#include <algorithm>
#include <cstddef>
#include <cstdint>
#include <mutex>
#include <string>
#include <vector>

#include "offline_ai/ort_dyn_runner.h"

namespace offline_ai {

class VadHysteresis {
public:
    VadHysteresis(float threshold = 0.5f, int min_speech_samples = 1600, int min_silence_samples = 1920)
        : threshold_(threshold), neg_threshold_(std::max(threshold - 0.15f, 0.01f)),
          min_speech_samples_(min_speech_samples), min_silence_samples_(min_silence_samples) {}

    void configure(float threshold, int min_speech_samples, int min_silence_samples) {
        threshold_ = threshold;
        neg_threshold_ = std::max(threshold - 0.15f, 0.01f);
        min_speech_samples_ = min_speech_samples;
        min_silence_samples_ = min_silence_samples;
    }

    void reset() { triggered_ = false; speech_acc_ = silence_acc_ = 0; last_prob_ = 0.0f; }

    bool update(float speech_prob, int window_samples) {
        last_prob_ = speech_prob;
        if (!triggered_) {
            if (speech_prob >= threshold_) {
                speech_acc_ += window_samples;
                if (speech_acc_ >= min_speech_samples_) { triggered_ = true; silence_acc_ = 0; }
            } else {
                speech_acc_ = 0;
            }
        } else if (speech_prob >= neg_threshold_) {
            silence_acc_ = 0;
        } else {
            silence_acc_ += window_samples;
            if (silence_acc_ >= min_silence_samples_) { triggered_ = false; speech_acc_ = silence_acc_ = 0; }
        }
        return triggered_;
    }

    bool is_triggered() const { return triggered_; }
    float last_prob() const { return last_prob_; }

private:
    float threshold_ = 0.5f, neg_threshold_ = 0.35f, last_prob_ = 0.0f;
    int min_speech_samples_ = 1600, min_silence_samples_ = 1920, speech_acc_ = 0, silence_acc_ = 0;
    bool triggered_ = false;
};

class SileroVadEngine {
public:
    static constexpr int kSampleRate = 16000, kWindowSamples = 512, kContextSamples = 64;
    static constexpr size_t kStateSize = 256;

    ~SileroVadEngine();
    bool init(const std::string& onnx_path, float threshold, float min_speech_sec, float min_silence_sec, std::string& err);
    void configure(float threshold, float min_speech_sec, float min_silence_sec);
    void reset();
    void release();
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
    float context_[kContextSamples]{}, input_buf_[kContextSamples + kWindowSamples]{}, state_[kStateSize]{};
};

}  // namespace offline_ai
