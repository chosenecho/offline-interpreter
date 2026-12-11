#pragma once

#include <algorithm>
#include <cmath>
#include <cstddef>
#include <cstdint>
#include <vector>

namespace offline_ai {

// Fixed-capacity contiguous circular buffer for int16 PCM samples.
// Zero heap allocations after construction; O(1) amortized push/pop for real-time audio callbacks.
class BoundedInt16RingBuffer {
public:
    explicit BoundedInt16RingBuffer(size_t capacity = 128000)
        : buf_(std::max<size_t>(1, capacity), 0), cap_(std::max<size_t>(1, capacity)) {}

    size_t capacity() const { return cap_; }
    size_t size() const { return size_; }
    bool empty() const { return size_ == 0; }

    void clear() {
        head_ = 0;
        tail_ = 0;
        size_ = 0;
    }

    // Push n samples. If capacity would be exceeded, drops oldest samples and returns drop count.
    size_t push(const int16_t* data, size_t n) {
        if (!data || n == 0) return 0;
        size_t dropped = 0;
        if (n >= cap_) {
            dropped = size_ + (n - cap_);
            data += (n - cap_);
            n = cap_;
            head_ = 0;
            tail_ = 0;
            size_ = 0;
        } else if (size_ + n > cap_) {
            const size_t overflow = (size_ + n) - cap_;
            head_ = (head_ + overflow) % cap_;
            size_ -= overflow;
            dropped = overflow;
        }

        const size_t first = std::min(n, cap_ - tail_);
        for (size_t i = 0; i < first; ++i) {
            buf_[tail_ + i] = data[i];
        }
        const size_t second = n - first;
        for (size_t i = 0; i < second; ++i) {
            buf_[i] = data[first + i];
        }
        tail_ = (tail_ + n) % cap_;
        size_ += n;
        return dropped;
    }

    // Pop exact n samples into out (requires size() >= n). Returns false if insufficient samples.
    bool pop_exact(int16_t* out, size_t n) {
        if (n == 0) return true;
        if (!out || size_ < n) return false;
        const size_t first = std::min(n, cap_ - head_);
        for (size_t i = 0; i < first; ++i) {
            out[i] = buf_[head_ + i];
        }
        const size_t second = n - first;
        for (size_t i = 0; i < second; ++i) {
            out[first + i] = buf_[i];
        }
        head_ = (head_ + n) % cap_;
        size_ -= n;
        return true;
    }

private:
    std::vector<int16_t> buf_;
    size_t cap_ = 128000;
    size_t head_ = 0;
    size_t tail_ = 0;
    size_t size_ = 0;
};

struct MicFrameStats {
    float raw_rms = 0.0f;
    float out_rms = 0.0f;
    float raw_peak = 0.0f;
    float agc_gain = 1.0f;
};

// Pure C++ live-microphone signal conditioner:
//   1. 1st-order DC-blocking high-pass filter (~13 Hz @ 16 kHz)
//   2. Speech-gated AGC (1.0x..4.5x, target RMS 0.085 when raw_rms >= 0.005)
//      - Fast peak limiter prevents clipping when raw_peak * gain > 0.85
//      - Gentle decay back toward 1.0x in silence so ambient room noise is never pumped
//   3. Hard safety clamp to [-0.98, +0.98]
class MicSignalProcessor {
public:
    static constexpr float kSpeechGateRms = 0.005f;
    static constexpr float kTargetSpeechRms = 0.085f;
    static constexpr float kMaxAgcGain = 4.5f;
    static constexpr float kPeakClipLimit = 0.98f;

    void reset() {
        dc_prev_x_ = 0.0f;
        dc_prev_y_ = 0.0f;
        agc_gain_ = 1.0f;
    }

    float current_gain() const { return agc_gain_; }

    MicFrameStats process_i16_to_f32(const int16_t* in, float* out, size_t n) {
        MicFrameStats st;
        if (!in || !out || n == 0) {
            st.agc_gain = agc_gain_;
            return st;
        }
        double sum_sq = 0.0;
        float raw_peak = 0.0f;
        for (size_t i = 0; i < n; ++i) {
            const float x = static_cast<float>(in[i]) * (1.0f / 32768.0f);
            const float y = x - dc_prev_x_ + 0.995f * dc_prev_y_;
            dc_prev_x_ = x;
            dc_prev_y_ = y;
            out[i] = y;
            sum_sq += static_cast<double>(y) * static_cast<double>(y);
            const float av = std::fabs(y);
            if (av > raw_peak) raw_peak = av;
        }

        const float raw_rms = static_cast<float>(std::sqrt(sum_sq / static_cast<double>(n)));
        if (raw_peak * agc_gain_ > 0.85f) {
            agc_gain_ = std::max(1.0f, 0.80f / std::max(raw_peak, 1e-4f));
        } else if (raw_rms >= kSpeechGateRms) {
            const float desired = std::max(1.0f, std::min(kMaxAgcGain, kTargetSpeechRms / raw_rms));
            const float alpha = (desired < agc_gain_) ? 0.20f : 0.05f;
            agc_gain_ = agc_gain_ * (1.0f - alpha) + desired * alpha;
        } else {
            agc_gain_ = agc_gain_ * 0.995f + 1.0f * 0.005f;
        }

        double out_sq = 0.0;
        for (size_t i = 0; i < n; ++i) {
            float s = out[i] * agc_gain_;
            if (!std::isfinite(s)) s = 0.0f;
            s = std::max(-kPeakClipLimit, std::min(kPeakClipLimit, s));
            out[i] = s;
            out_sq += static_cast<double>(s) * static_cast<double>(s);
        }

        st.raw_rms = raw_rms;
        st.out_rms = static_cast<float>(std::sqrt(out_sq / static_cast<double>(n)));
        st.raw_peak = raw_peak;
        st.agc_gain = agc_gain_;
        return st;
    }

private:
    float dc_prev_x_ = 0.0f;
    float dc_prev_y_ = 0.0f;
    float agc_gain_ = 1.0f;
};

}  // namespace offline_ai
