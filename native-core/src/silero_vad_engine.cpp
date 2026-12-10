#include "offline_ai/silero_vad_engine.h"

#include <algorithm>
#include <cmath>
#include <cstring>

#include "offline_ai/llama_shared.h"

namespace offline_ai {

SileroVadEngine::~SileroVadEngine() {
    release();
}

void SileroVadEngine::release() {
    std::lock_guard<std::mutex> lock(mu_);
    ort_.release();
    ready_ = false;
    backend_ = "none";
    pending_.clear();
    hysteresis_.reset();
    std::memset(context_, 0, sizeof(context_));
    std::memset(input_buf_, 0, sizeof(input_buf_));
    std::memset(state_, 0, sizeof(state_));
}

bool SileroVadEngine::init(
    const std::string& onnx_path,
    float threshold,
    float min_speech_sec,
    float min_silence_sec,
    std::string& err
) {
    release();
    std::lock_guard<std::mutex> lock(mu_);
    if (!file_exists(onnx_path)) {
        err = "Silero-VAD ONNX not found: " + onnx_path;
        return false;
    }
    if (!ort_.init(onnx_path, 1, err)) {
        return false;
    }
    const int min_sp = std::max(kWindowSamples, static_cast<int>(std::lround(min_speech_sec * kSampleRate)));
    const int min_sil = std::max(kWindowSamples, static_cast<int>(std::lround(min_silence_sec * kSampleRate)));
    hysteresis_.configure(threshold, min_sp, min_sil);
    hysteresis_.reset();
    pending_.reserve(kWindowSamples * 4);
    ready_ = true;
    backend_ = "silero-vad-v5-cpp";
    return true;
}

void SileroVadEngine::configure(float threshold, float min_speech_sec, float min_silence_sec) {
    std::lock_guard<std::mutex> lock(mu_);
    const int min_sp = std::max(kWindowSamples, static_cast<int>(std::lround(min_speech_sec * kSampleRate)));
    const int min_sil = std::max(kWindowSamples, static_cast<int>(std::lround(min_silence_sec * kSampleRate)));
    hysteresis_.configure(threshold, min_sp, min_sil);
}

void SileroVadEngine::reset() {
    std::lock_guard<std::mutex> lock(mu_);
    pending_.clear();
    hysteresis_.reset();
    std::memset(context_, 0, sizeof(context_));
    std::memset(input_buf_, 0, sizeof(input_buf_));
    std::memset(state_, 0, sizeof(state_));
}

bool SileroVadEngine::accept_frame(const float* samples, size_t count, float* out_max_prob) {
    std::lock_guard<std::mutex> lock(mu_);
    if (!ready_ || !samples || count == 0) {
        if (out_max_prob) *out_max_prob = 0.0f;
        return false;
    }

    pending_.insert(pending_.end(), samples, samples + count);
    float max_prob = hysteresis_.last_prob();
    bool saw_window = false;
    size_t consumed = 0;

    while (pending_.size() - consumed >= static_cast<size_t>(kWindowSamples)) {
        const float* win = pending_.data() + consumed;
        std::memcpy(input_buf_, context_, kContextSamples * sizeof(float));
        std::memcpy(input_buf_ + kContextSamples, win, kWindowSamples * sizeof(float));

        float prob = 0.0f;
        std::string err;
        if (ort_.run_silero_vad_v5(
                input_buf_,
                kContextSamples + kWindowSamples,
                state_,
                kStateSize,
                static_cast<int64_t>(kSampleRate),
                prob,
                err)) {
            std::memcpy(context_, win + (kWindowSamples - kContextSamples), kContextSamples * sizeof(float));
            hysteresis_.update(prob, kWindowSamples);
            if (!saw_window || prob > max_prob) {
                max_prob = prob;
            }
            saw_window = true;
        }
        consumed += static_cast<size_t>(kWindowSamples);
    }

    if (consumed > 0) {
        pending_.erase(pending_.begin(), pending_.begin() + static_cast<std::ptrdiff_t>(consumed));
    }
    if (out_max_prob) {
        *out_max_prob = max_prob;
    }
    return hysteresis_.is_triggered();
}

}  // namespace offline_ai
