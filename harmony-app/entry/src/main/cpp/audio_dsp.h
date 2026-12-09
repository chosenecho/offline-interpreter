#pragma once

#include <algorithm>
#include <cmath>
#include <complex>
#include <cstdint>
#include <cstring>
#include <utility>
#include <vector>

namespace offline_ai {

constexpr float kDspPi = 3.14159265358979323846f;
constexpr int kCamppFixedSamples = 48000;  // 3.0s @ 16kHz -> exactly 298 Fbank frames
constexpr int kCamppFixedFrames = 298;     // 1 + (48000 - 400) / 160

// 2nd-order Butterworth 80 Hz High-Pass Filter @ 16 kHz
class BiquadHighPass80Hz {
public:
    explicit BiquadHighPass80Hz(float sample_rate = 16000.0f, float cutoff_hz = 80.0f) {
        const float w0 = 2.0f * kDspPi * cutoff_hz / sample_rate;
        const float cos_w0 = std::cos(w0);
        const float sin_w0 = std::sin(w0);
        const float q = 0.70710678f;
        const float alpha = sin_w0 / (2.0f * q);
        const float a0 = 1.0f + alpha;

        b0_ = ((1.0f + cos_w0) * 0.5f) / a0;
        b1_ = -(1.0f + cos_w0) / a0;
        b2_ = ((1.0f + cos_w0) * 0.5f) / a0;
        a1_ = (-2.0f * cos_w0) / a0;
        a2_ = (1.0f - alpha) / a0;
    }

    void process_inplace(float* samples, size_t count) {
        if (!samples || count == 0) return;
        for (size_t i = 0; i < count; ++i) {
            const float x = samples[i];
            const float y = b0_ * x + z1_;
            z1_ = b1_ * x - a1_ * y + z2_;
            z2_ = b2_ * x - a2_ * y;
            samples[i] = y;
        }
    }

private:
    float b0_ = 1.0f, b1_ = 0.0f, b2_ = 0.0f;
    float a1_ = 0.0f, a2_ = 0.0f;
    float z1_ = 0.0f, z2_ = 0.0f;
};

// Utterance-level target RMS AGC with soft tanh limiter (runs AFTER segmentation)
inline std::vector<float> preprocess_utterance_audio(
    const float* samples,
    size_t count,
    float target_rms = 0.08f,
    float min_gain = 0.5f,
    float max_gain = 8.0f
) {
    if (!samples || count == 0) return {};
    std::vector<float> out(samples, samples + count);

    BiquadHighPass80Hz hpf(16000.0f, 80.0f);
    hpf.process_inplace(out.data(), out.size());

    constexpr size_t kWin = 320;  // 20 ms
    double active_energy = 0.0;
    size_t active_samples = 0;
    double total_energy = 0.0;
    for (size_t off = 0; off < out.size(); off += kWin) {
        const size_t n = std::min(kWin, out.size() - off);
        double e = 0.0;
        for (size_t i = 0; i < n; ++i) {
            const double v = static_cast<double>(out[off + i]);
            e += v * v;
        }
        total_energy += e;
        if (std::sqrt(e / static_cast<double>(n)) >= 0.0056) {
            active_energy += e;
            active_samples += n;
        }
    }

    const double rms = (active_samples >= kWin)
        ? std::sqrt(active_energy / static_cast<double>(active_samples))
        : std::sqrt(total_energy / static_cast<double>(out.size()));
    if (rms < 1e-4) return out;

    float gain = static_cast<float>(static_cast<double>(target_rms) / rms);
    gain = std::max(min_gain, std::min(max_gain, gain));

    constexpr float kKnee = 0.85f;
    constexpr float kHeadroom = 1.0f - kKnee;
    for (float& s : out) {
        float v = s * gain;
        const float av = std::fabs(v);
        if (av > kKnee) {
            const float limited = kKnee + kHeadroom * std::tanh((av - kKnee) / kHeadroom);
            v = (v >= 0.0f) ? limited : -limited;
        }
        s = v;
    }
    return out;
}

// Extract only single-speaker non-overlapping speech frames indicated by clean_mask,
// stitching non-contiguous chunks with a 5ms (80-sample) Hann crossfade to avoid clicks.
inline std::vector<float> extract_masked_clean_speech(
    const float* samples,
    size_t count,
    const uint8_t* clean_mask,
    size_t mask_len,
    int frame_hop_samples = 270
) {
    if (!samples || count == 0) return {};
    if (!clean_mask || mask_len == 0 || frame_hop_samples <= 0) {
        // Fallback when no neural mask is supplied: trim leading/trailing near-silence (> -45 dBFS)
        constexpr size_t kWin = 320;
        size_t first = 0;
        size_t last = count;
        bool found = false;
        for (size_t off = 0; off < count; off += kWin) {
            const size_t n = std::min(kWin, count - off);
            double e = 0.0;
            for (size_t i = 0; i < n; ++i) {
                const double v = static_cast<double>(samples[off + i]);
                e += v * v;
            }
            if (std::sqrt(e / static_cast<double>(n)) >= 0.0056) {
                if (!found) {
                    first = off;
                    found = true;
                }
                last = std::min(count, off + n);
            }
        }
        if (!found || last <= first) return std::vector<float>(samples, samples + count);
        return std::vector<float>(samples + first, samples + last);
    }

    // Merge contiguous active mask runs into sample intervals [start, end)
    std::vector<std::pair<size_t, size_t>> runs;
    size_t f = 0;
    while (f < mask_len) {
        if (clean_mask[f] == 0) {
            ++f;
            continue;
        }
        const size_t f_start = f;
        while (f < mask_len && clean_mask[f] != 0) ++f;
        const size_t s_start = std::min(count, f_start * static_cast<size_t>(frame_hop_samples));
        const size_t s_end = std::min(count, f * static_cast<size_t>(frame_hop_samples));
        if (s_end > s_start) {
            if (!runs.empty() && s_start <= runs.back().second) {
                runs.back().second = std::max(runs.back().second, s_end);
            } else {
                runs.emplace_back(s_start, s_end);
            }
        }
    }
    if (runs.empty()) return {};

    constexpr size_t kFade = 80;  // 5 ms @ 16 kHz
    std::vector<float> stitched;
    stitched.reserve(count);
    for (const auto& r : runs) {
        const size_t seg_len = r.second - r.first;
        if (stitched.empty()) {
            stitched.insert(stitched.end(), samples + r.first, samples + r.second);
        } else {
            const size_t fade = std::min({kFade, stitched.size(), seg_len});
            const size_t base = stitched.size() - fade;
            for (size_t i = 0; i < fade; ++i) {
                const float t = static_cast<float>(i + 1) / static_cast<float>(fade + 1);
                const float w_in = 0.5f - 0.5f * std::cos(kDspPi * t);
                const float w_out = 1.0f - w_in;
                stitched[base + i] = stitched[base + i] * w_out + samples[r.first + i] * w_in;
            }
            stitched.insert(stitched.end(), samples + r.first + fade, samples + r.second);
        }
    }
    return stitched;
}

// Fit pure speech to exact 3.0s (48000 samples) for fixed-shape NPU CAM++:
// - >= 3.0s: slide in 0.25s steps to pick highest-energy 3.0s window
// - <  3.0s: symmetric reflect padding (eliminates loop phase-jump clicks)
inline std::vector<float> fit_speaker_window_3s(const float* samples, size_t count) {
    std::vector<float> out(static_cast<size_t>(kCamppFixedSamples), 0.0f);
    if (!samples || count == 0) return out;

    const size_t target = static_cast<size_t>(kCamppFixedSamples);
    if (count >= target) {
        constexpr size_t kStep = 4000;  // 0.25 s
        size_t best_start = 0;
        double best_energy = -1.0;
        for (size_t start = 0; start + target <= count; start += kStep) {
            double e = 0.0;
            for (size_t i = 0; i < target; i += 4) {
                const double v = static_cast<double>(samples[start + i]);
                e += v * v;
            }
            if (e > best_energy) {
                best_energy = e;
                best_start = start;
            }
        }
        std::memcpy(out.data(), samples + best_start, target * sizeof(float));
        return out;
    }

    // Symmetric reflect padding: forward, backward, forward, ...
    size_t pos = 0;
    bool forward = true;
    while (pos < target) {
        const size_t chunk = std::min(count, target - pos);
        if (forward) {
            std::memcpy(out.data() + pos, samples, chunk * sizeof(float));
        } else {
            for (size_t i = 0; i < chunk; ++i) {
                out[pos + i] = samples[count - 1 - i];
            }
        }
        pos += chunk;
        forward = !forward;
    }
    return out;
}

// For clean speech > 5.0s (> 80000 samples), extract head and tail 3.0s high-energy windows
// so CAM++ averages two complementary embeddings (lower variance).
inline std::vector<std::vector<float>> fit_speaker_windows_3s(const float* samples, size_t count) {
    if (!samples || count == 0) return {};
    constexpr size_t kDualThreshold = 80000;  // 5.0s
    if (count > kDualThreshold) {
        const size_t half = count / 2;
        const size_t first_len = std::max<size_t>(kCamppFixedSamples, half);
        const size_t second_start = (count > static_cast<size_t>(kCamppFixedSamples))
            ? std::min(half, count - static_cast<size_t>(kCamppFixedSamples))
            : 0;
        return {
            fit_speaker_window_3s(samples, std::min(count, first_len)),
            fit_speaker_window_3s(samples + second_start, count - second_start),
        };
    }
    return {fit_speaker_window_3s(samples, count)};
}

inline void l2_normalize_inplace(std::vector<float>& vec) {
    double sum_sq = 0.0;
    for (float v : vec) {
        sum_sq += static_cast<double>(v) * static_cast<double>(v);
    }
    const double norm = std::sqrt(sum_sq);
    if (norm > 1e-8) {
        for (float& v : vec) {
            v = static_cast<float>(static_cast<double>(v) / norm);
        }
    }
}

// Unified Kaldi-compatible 80-dim log-Mel Fbank extractor:
// - Fun-ASR-MLT-Nano WavFrontend (Hamming, scale=32768, high_freq=8000, NO CMN, LFR m=7 n=6)
// - 3D-Speaker CAM++ (Povey, scale=1.0, high_freq=7600, per-utterance CMN)
class KaldiFbankExtractor {
public:
    struct Config {
        int sample_rate = 16000;
        int num_mel_bins = 80;
        int frame_len = 400;
        int frame_shift = 160;
        int fft_size = 512;
        float low_freq = 20.0f;
        float high_freq = 8000.0f;
        float preemph = 0.97f;
        float sample_scale = 32768.0f;
        bool use_hamming = true;
        bool apply_utterance_cmn = false;
    };

    static Config funasr_config() {
        Config c;
        c.high_freq = 8000.0f;
        c.sample_scale = 32768.0f;
        c.use_hamming = true;
        c.apply_utterance_cmn = false;
        return c;
    }

    static Config campp_config() {
        Config c;
        c.high_freq = 8000.0f;
        c.sample_scale = 1.0f;
        c.use_hamming = false;
        c.apply_utterance_cmn = true;
        return c;
    }

    explicit KaldiFbankExtractor(const Config& cfg = funasr_config()) : cfg_(cfg) {
        init_window();
        init_mel_filterbank();
    }

    std::vector<float> compute(const float* samples, size_t count, int& out_frames) const {
        if (!samples || count < static_cast<size_t>(cfg_.frame_len)) {
            out_frames = 0;
            return {};
        }
        const int num_frames = 1 + static_cast<int>((count - static_cast<size_t>(cfg_.frame_len)) /
                                                    static_cast<size_t>(cfg_.frame_shift));
        out_frames = num_frames;
        std::vector<float> feats(static_cast<size_t>(num_frames) * static_cast<size_t>(cfg_.num_mel_bins), 0.0f);
        std::vector<std::complex<float>> fft_buf(static_cast<size_t>(cfg_.fft_size));
        std::vector<float> power_spec(static_cast<size_t>(cfg_.fft_size / 2 + 1));

        for (int f = 0; f < num_frames; ++f) {
            const size_t offset = static_cast<size_t>(f) * static_cast<size_t>(cfg_.frame_shift);
            double mean = 0.0;
            for (int i = 0; i < cfg_.frame_len; ++i) {
                mean += static_cast<double>(samples[offset + static_cast<size_t>(i)]) *
                        static_cast<double>(cfg_.sample_scale);
            }
            const float fmean = static_cast<float>(mean / static_cast<double>(cfg_.frame_len));

            for (int i = 0; i < cfg_.frame_len; ++i) {
                const float cur = samples[offset + static_cast<size_t>(i)] * cfg_.sample_scale - fmean;
                const float prev = (i > 0)
                    ? (samples[offset + static_cast<size_t>(i - 1)] * cfg_.sample_scale - fmean)
                    : cur;
                const float pre = cur - cfg_.preemph * prev;
                fft_buf[static_cast<size_t>(i)] = std::complex<float>(pre * window_[static_cast<size_t>(i)], 0.0f);
            }
            for (int i = cfg_.frame_len; i < cfg_.fft_size; ++i) {
                fft_buf[static_cast<size_t>(i)] = std::complex<float>(0.0f, 0.0f);
            }

            fft_inplace(fft_buf);

            for (int k = 0; k <= cfg_.fft_size / 2; ++k) {
                const float re = fft_buf[static_cast<size_t>(k)].real();
                const float im = fft_buf[static_cast<size_t>(k)].imag();
                power_spec[static_cast<size_t>(k)] = re * re + im * im;
            }

            float* row = feats.data() + static_cast<size_t>(f) * static_cast<size_t>(cfg_.num_mel_bins);
            for (int m = 0; m < cfg_.num_mel_bins; ++m) {
                float energy = 0.0f;
                for (const auto& kv : mel_filters_[static_cast<size_t>(m)]) {
                    energy += power_spec[static_cast<size_t>(kv.first)] * kv.second;
                }
                row[m] = std::log(std::max(energy, 1.1920929e-7f));
            }
        }

        if (cfg_.apply_utterance_cmn) {
            for (int m = 0; m < cfg_.num_mel_bins; ++m) {
                double sum = 0.0;
                for (int f = 0; f < num_frames; ++f) {
                    sum += static_cast<double>(feats[static_cast<size_t>(f) * static_cast<size_t>(cfg_.num_mel_bins) +
                                                     static_cast<size_t>(m)]);
                }
                const float avg = static_cast<float>(sum / static_cast<double>(num_frames));
                for (int f = 0; f < num_frames; ++f) {
                    feats[static_cast<size_t>(f) * static_cast<size_t>(cfg_.num_mel_bins) + static_cast<size_t>(m)] -= avg;
                }
            }
        }
        return feats;
    }

    static std::vector<float> apply_lfr(
        const std::vector<float>& fbank,
        int num_frames,
        int feat_dim,
        int lfr_m,
        int lfr_n,
        int& out_lfr_frames
    ) {
        if (num_frames <= 0 || fbank.empty()) {
            out_lfr_frames = 0;
            return {};
        }
        const int left_pad = (lfr_m - 1) / 2;
        const int padded_len = num_frames + left_pad;
        out_lfr_frames = static_cast<int>(std::ceil(static_cast<double>(num_frames) / static_cast<double>(lfr_n)));
        const int out_dim = feat_dim * lfr_m;
        std::vector<float> out(static_cast<size_t>(out_lfr_frames) * static_cast<size_t>(out_dim), 0.0f);

        auto get_padded_row = [&](int idx) -> const float* {
            const int src_idx = std::max(0, std::min(num_frames - 1, idx - left_pad));
            return fbank.data() + static_cast<size_t>(src_idx) * static_cast<size_t>(feat_dim);
        };

        for (int t = 0; t < out_lfr_frames; ++t) {
            float* dst = out.data() + static_cast<size_t>(t) * static_cast<size_t>(out_dim);
            const int base = t * lfr_n;
            for (int k = 0; k < lfr_m; ++k) {
                const int p_idx = std::min(padded_len - 1, base + k);
                std::memcpy(dst + static_cast<size_t>(k) * static_cast<size_t>(feat_dim),
                            get_padded_row(p_idx),
                            static_cast<size_t>(feat_dim) * sizeof(float));
            }
        }
        return out;
    }

private:
    static float hz_to_mel(float hz) { return 1127.0f * std::log(1.0f + hz / 700.0f); }

    void init_window() {
        window_.resize(static_cast<size_t>(cfg_.frame_len));
        const float denom = static_cast<float>(cfg_.frame_len - 1);
        for (int i = 0; i < cfg_.frame_len; ++i) {
            const float phase = 2.0f * kDspPi * static_cast<float>(i) / denom;
            if (cfg_.use_hamming) {
                window_[static_cast<size_t>(i)] = 0.54f - 0.46f * std::cos(phase);
            } else {
                const float hann = 0.5f - 0.5f * std::cos(phase);
                window_[static_cast<size_t>(i)] = std::pow(hann, 0.85f);
            }
        }
    }

    void init_mel_filterbank() {
        const int num_bins = cfg_.fft_size / 2;
        const float fft_bin_width = static_cast<float>(cfg_.sample_rate) / static_cast<float>(cfg_.fft_size);
        const float mel_low = hz_to_mel(cfg_.low_freq);
        const float mel_high = hz_to_mel(cfg_.high_freq);
        const float mel_delta = (mel_high - mel_low) / static_cast<float>(cfg_.num_mel_bins + 1);

        mel_filters_.assign(static_cast<size_t>(cfg_.num_mel_bins), {});
        for (int m = 0; m < cfg_.num_mel_bins; ++m) {
            const float left_mel = mel_low + static_cast<float>(m) * mel_delta;
            const float center_mel = mel_low + static_cast<float>(m + 1) * mel_delta;
            const float right_mel = mel_low + static_cast<float>(m + 2) * mel_delta;
            auto& filt = mel_filters_[static_cast<size_t>(m)];
            for (int k = 0; k < num_bins; ++k) {
                const float mel = hz_to_mel(fft_bin_width * static_cast<float>(k));
                const float up = (mel - left_mel) / (center_mel - left_mel);
                const float down = (right_mel - mel) / (right_mel - center_mel);
                const float weight = std::max(0.0f, std::min(up, down));
                if (weight > 0.0f) filt.emplace_back(k, weight);
            }
        }
    }

    static void fft_inplace(std::vector<std::complex<float>>& a) {
        const size_t n = a.size();
        for (size_t i = 1, j = 0; i < n; ++i) {
            size_t bit = n >> 1;
            for (; j & bit; bit >>= 1) j ^= bit;
            j ^= bit;
            if (i < j) std::swap(a[i], a[j]);
        }
        for (size_t len = 2; len <= n; len <<= 1) {
            const float ang = -2.0f * kDspPi / static_cast<float>(len);
            const std::complex<float> wlen(std::cos(ang), std::sin(ang));
            for (size_t i = 0; i < n; i += len) {
                std::complex<float> w(1.0f, 0.0f);
                for (size_t j = 0; j < len / 2; ++j) {
                    const std::complex<float> u = a[i + j];
                    const std::complex<float> v = a[i + j + len / 2] * w;
                    a[i + j] = u + v;
                    a[i + j + len / 2] = u - v;
                    w *= wlen;
                }
            }
        }
    }

    Config cfg_;
    std::vector<float> window_;
    std::vector<std::vector<std::pair<int, float>>> mel_filters_;
};

}  // namespace offline_ai
