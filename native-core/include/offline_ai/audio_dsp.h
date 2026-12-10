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
        // Fallback when no neural mask is supplied: 80Hz HPF + adaptive relative energy VAD
        // so quiet far-field phone mic speech (RMS 0.004-0.012) is preserved while internal silences are stripped.
        std::vector<float> filtered(samples, samples + count);
        BiquadHighPass80Hz hpf(16000.0f, 80.0f);
        hpf.process_inplace(filtered.data(), filtered.size());

        constexpr size_t kWin = 320;  // 20 ms
        const size_t n_wins = (count + kWin - 1) / kWin;
        std::vector<float> win_rms(n_wins, 0.0f);
        float peak_rms = 0.0f;
        for (size_t w = 0; w < n_wins; ++w) {
            const size_t off = w * kWin;
            const size_t n = std::min(kWin, count - off);
            double e = 0.0;
            for (size_t i = 0; i < n; ++i) {
                const double v = static_cast<double>(filtered[off + i]);
                e += v * v;
            }
            const float r = static_cast<float>(std::sqrt(e / static_cast<double>(n)));
            win_rms[w] = r;
            if (r > peak_rms) peak_rms = r;
        }
        std::vector<float> sorted_rms = win_rms;
        std::sort(sorted_rms.begin(), sorted_rms.end());
        const float p85_rms = sorted_rms.empty()
            ? 0.0f
            : sorted_rms[std::min(sorted_rms.size() - 1, (sorted_rms.size() * 85) / 100)];
        const float thr = std::max(0.0020f, 0.25f * p85_rms);
        std::vector<uint8_t> active(n_wins, 0);
        for (size_t w = 0; w < n_wins; ++w) {
            if (win_rms[w] >= thr) active[w] = 1;
        }
        // Bridge tiny intra-word gaps (<= 6 windows = 120 ms)
        for (size_t w = 0; w < n_wins;) {
            if (active[w]) { ++w; continue; }
            const size_t g0 = w;
            while (w < n_wins && !active[w]) ++w;
            if (g0 > 0 && w < n_wins && (w - g0) <= 6) {
                for (size_t k = g0; k < w; ++k) active[k] = 1;
            }
        }
        std::vector<float> out;
        out.reserve(count);
        for (size_t w = 0; w < n_wins; ++w) {
            if (!active[w]) continue;
            const size_t off = w * kWin;
            const size_t n = std::min(kWin, count - off);
            out.insert(out.end(), samples + off, samples + off + n);
        }
        if (out.size() < 400) return std::vector<float>(samples, samples + count);
        return out;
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

    // Shared in-place Cooley-Tukey radix-2 FFT
    inline void fft_inplace(std::vector<std::complex<float>>& a) {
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

    // Whisper-compatible 128-bin log-Mel spectrogram extractor for Qwen3-ASR:
    // - 16kHz mono float32 in [-1, 1]
    // - n_fft=400, hop_length=160, Hann periodic window, center reflect padding (200 each side),
    //   drop final frame (magnitudes[:, :-1]), Slaney mel filterbank (0..8000 Hz),
    //   log10(max(x, 1e-10)), dynamic range clamp (max - 8.0), scale (x + 4.0) / 4.0.
    // - Output layout: [128, out_frames] row-major (mel_bin * out_frames + frame_idx) ready for [1, 128, T].
    class WhisperMelExtractor {
    public:
        static constexpr int kSampleRate = 16000;
        static constexpr int kNumMelBins = 128;
        static constexpr int kNFft = 400;
        static constexpr int kHop = 160;
        static constexpr int kPad = kNFft / 2;  // 200

        WhisperMelExtractor() {
            init_window();
            init_slaney_mel_filterbank();
        }

        std::vector<float> compute(const float* samples, size_t count, int& out_frames) const {
            if (!samples || count == 0) {
                out_frames = 0;
                return {};
            }
            // Output frames = floor(count / hop_length), matching PyTorch stft(..., center=True)[:, :-1]
            const int total_stft_frames = 1 + static_cast<int>(count / static_cast<size_t>(kHop));
            const int frames = total_stft_frames - 1;
            if (frames <= 0) {
                out_frames = 0;
                return {};
            }
            out_frames = frames;

            auto get_reflect = [&](int64_t idx) -> float {
                if (count == 1) return samples[0];
                while (idx < 0 || idx >= static_cast<int64_t>(count)) {
                    if (idx < 0) idx = -idx;
                    if (idx >= static_cast<int64_t>(count)) idx = 2 * static_cast<int64_t>(count) - 2 - idx;
                }
                return samples[static_cast<size_t>(idx)];
            };

            // Compute exact 400-point DFT via Bluestein or zero-padded? NO: n_fft=400 is NOT 512!
            // Using 512-FFT would shift frequency bins! Compute exact 400-point real DFT using
            // precomputed cos/sin basis (201 x 400 = 80,400 floats, ~320 KB, SIMD friendly!).
            std::vector<float> log_mel(static_cast<size_t>(kNumMelBins) * static_cast<size_t>(frames), 0.0f);
            std::vector<float> windowed(static_cast<size_t>(kNFft));
            std::vector<float> power_spec(static_cast<size_t>(kNFft / 2 + 1));

            float max_val = -1e30f;
            for (int f = 0; f < frames; ++f) {
                const int64_t start = static_cast<int64_t>(f) * kHop - kPad;
                for (int n = 0; n < kNFft; ++n) {
                    windowed[static_cast<size_t>(n)] = get_reflect(start + n) * window_[static_cast<size_t>(n)];
                }
                for (int k = 0; k <= kNFft / 2; ++k) {
                    const float* c_row = cos_table_.data() + static_cast<size_t>(k) * kNFft;
                    const float* s_row = sin_table_.data() + static_cast<size_t>(k) * kNFft;
                    float re = 0.0f;
                    float im = 0.0f;
                    for (int n = 0; n < kNFft; ++n) {
                        const float x = windowed[static_cast<size_t>(n)];
                        re += x * c_row[n];
                        im -= x * s_row[n];
                    }
                    power_spec[static_cast<size_t>(k)] = re * re + im * im;
                }
                for (int m = 0; m < kNumMelBins; ++m) {
                    double e = 0.0;
                    for (const auto& kv : mel_filters_[static_cast<size_t>(m)]) {
                        e += static_cast<double>(power_spec[static_cast<size_t>(kv.first)]) *
                             static_cast<double>(kv.second);
                    }
                    const float lm = std::log10(std::max(static_cast<float>(e), 1e-10f));
                    log_mel[static_cast<size_t>(m) * static_cast<size_t>(frames) + static_cast<size_t>(f)] = lm;
                    if (lm > max_val) max_val = lm;
                }
            }

            const float floor_val = max_val - 8.0f;
            for (float& v : log_mel) {
                if (v < floor_val) v = floor_val;
                v = (v + 4.0f) * 0.25f;
            }
            return log_mel;
        }

        // Incremental Whisper Mel for P2 streaming:
        // Keeps raw pre-clamp log10 Mel frames in frame-major [frames, 128] cache (`raw_cache`),
        // only recomputing the last 2 boundary frames + newly appended frames, then emits normalized
        // [128, out_frames] row-major buffer bit-identical to full compute().
        std::vector<float> compute_incremental(
            const float* samples,
            size_t count,
            std::vector<float>& raw_cache,
            int& cached_frames,
            int& out_frames
        ) const {
            if (!samples || count == 0) {
                out_frames = 0;
                return {};
            }
            const int total_stft_frames = 1 + static_cast<int>(count / static_cast<size_t>(kHop));
            const int frames = total_stft_frames - 1;
            if (frames <= 0) {
                out_frames = 0;
                return {};
            }
            out_frames = frames;

            auto get_reflect = [&](int64_t idx) -> float {
                if (count == 1) return samples[0];
                while (idx < 0 || idx >= static_cast<int64_t>(count)) {
                    if (idx < 0) idx = -idx;
                    if (idx >= static_cast<int64_t>(count)) idx = 2 * static_cast<int64_t>(count) - 2 - idx;
                }
                return samples[static_cast<size_t>(idx)];
            };

            const int start_f = (cached_frames > 2 && cached_frames <= frames) ? (cached_frames - 2) : 0;
            raw_cache.resize(static_cast<size_t>(frames) * static_cast<size_t>(kNumMelBins));
            std::vector<float> windowed(static_cast<size_t>(kNFft));
            std::vector<float> power_spec(static_cast<size_t>(kNFft / 2 + 1));

            for (int f = start_f; f < frames; ++f) {
                const int64_t start = static_cast<int64_t>(f) * kHop - kPad;
                for (int n = 0; n < kNFft; ++n) {
                    windowed[static_cast<size_t>(n)] = get_reflect(start + n) * window_[static_cast<size_t>(n)];
                }
                for (int k = 0; k <= kNFft / 2; ++k) {
                    const float* c_row = cos_table_.data() + static_cast<size_t>(k) * kNFft;
                    const float* s_row = sin_table_.data() + static_cast<size_t>(k) * kNFft;
                    float re = 0.0f;
                    float im = 0.0f;
                    for (int n = 0; n < kNFft; ++n) {
                        const float x = windowed[static_cast<size_t>(n)];
                        re += x * c_row[n];
                        im -= x * s_row[n];
                    }
                    power_spec[static_cast<size_t>(k)] = re * re + im * im;
                }
                float* dst_frame = raw_cache.data() + static_cast<size_t>(f) * static_cast<size_t>(kNumMelBins);
                for (int m = 0; m < kNumMelBins; ++m) {
                    double e = 0.0;
                    for (const auto& kv : mel_filters_[static_cast<size_t>(m)]) {
                        e += static_cast<double>(power_spec[static_cast<size_t>(kv.first)]) *
                             static_cast<double>(kv.second);
                    }
                    dst_frame[m] = std::log10(std::max(static_cast<float>(e), 1e-10f));
                }
            }
            cached_frames = frames;

            float max_val = -1e30f;
            for (float v : raw_cache) {
                if (v > max_val) max_val = v;
            }
            const float floor_val = max_val - 8.0f;
            std::vector<float> log_mel(static_cast<size_t>(kNumMelBins) * static_cast<size_t>(frames), 0.0f);
            for (int f = 0; f < frames; ++f) {
                const float* src_frame = raw_cache.data() + static_cast<size_t>(f) * static_cast<size_t>(kNumMelBins);
                for (int m = 0; m < kNumMelBins; ++m) {
                    float v = src_frame[m];
                    if (v < floor_val) v = floor_val;
                    log_mel[static_cast<size_t>(m) * static_cast<size_t>(frames) + static_cast<size_t>(f)] =
                        (v + 4.0f) * 0.25f;
                }
            }
            return log_mel;
        }

    private:
        static float hz_to_slaney_mel(float hz) {
            constexpr float f_min = 0.0f;
            constexpr float f_sp = 200.0f / 3.0f;
            constexpr float min_log_hz = 1000.0f;
            constexpr float min_log_mel = (min_log_hz - f_min) / f_sp;
            const float logstep = std::log(6.4f) / 27.0f;
            if (hz >= min_log_hz) {
                return min_log_mel + std::log(hz / min_log_hz) / logstep;
            }
            return (hz - f_min) / f_sp;
        }

        static float slaney_mel_to_hz(float mel) {
            constexpr float f_min = 0.0f;
            constexpr float f_sp = 200.0f / 3.0f;
            constexpr float min_log_hz = 1000.0f;
            constexpr float min_log_mel = (min_log_hz - f_min) / f_sp;
            const float logstep = std::log(6.4f) / 27.0f;
            if (mel >= min_log_mel) {
                return min_log_hz * std::exp(logstep * (mel - min_log_mel));
            }
            return f_min + f_sp * mel;
        }

        void init_window() {
            window_.resize(static_cast<size_t>(kNFft));
            // Periodic Hann window matching torch.hann_window(400)
            for (int n = 0; n < kNFft; ++n) {
                window_[static_cast<size_t>(n)] =
                    0.5f * (1.0f - std::cos(2.0f * kDspPi * static_cast<float>(n) / static_cast<float>(kNFft)));
            }
            const int n_bins = kNFft / 2 + 1;
            cos_table_.resize(static_cast<size_t>(n_bins) * static_cast<size_t>(kNFft));
            sin_table_.resize(static_cast<size_t>(n_bins) * static_cast<size_t>(kNFft));
            for (int k = 0; k < n_bins; ++k) {
                for (int n = 0; n < kNFft; ++n) {
                    const float ang = 2.0f * kDspPi * static_cast<float>(k * n) / static_cast<float>(kNFft);
                    cos_table_[static_cast<size_t>(k) * kNFft + static_cast<size_t>(n)] = std::cos(ang);
                    sin_table_[static_cast<size_t>(k) * kNFft + static_cast<size_t>(n)] = std::sin(ang);
                }
            }
        }

        void init_slaney_mel_filterbank() {
            const int n_freqs = kNFft / 2 + 1;  // 201
            const float mel_min = hz_to_slaney_mel(0.0f);
            const float mel_max = hz_to_slaney_mel(8000.0f);
            std::vector<float> mel_pts(static_cast<size_t>(kNumMelBins + 2));
            std::vector<float> hz_pts(static_cast<size_t>(kNumMelBins + 2));
            for (int i = 0; i < kNumMelBins + 2; ++i) {
                mel_pts[static_cast<size_t>(i)] =
                    mel_min + (mel_max - mel_min) * static_cast<float>(i) / static_cast<float>(kNumMelBins + 1);
                hz_pts[static_cast<size_t>(i)] = slaney_mel_to_hz(mel_pts[static_cast<size_t>(i)]);
            }

            mel_filters_.assign(static_cast<size_t>(kNumMelBins), {});
            for (int m = 0; m < kNumMelBins; ++m) {
                const float f_left = hz_pts[static_cast<size_t>(m)];
                const float f_center = hz_pts[static_cast<size_t>(m + 1)];
                const float f_right = hz_pts[static_cast<size_t>(m + 2)];
                // Slaney area normalization: 2 / (f_right - f_left)
                const float enorm = 2.0f / (f_right - f_left);
                auto& filt = mel_filters_[static_cast<size_t>(m)];
                for (int k = 0; k < n_freqs; ++k) {
                    const float fft_freq =
                        (static_cast<float>(kSampleRate) * 0.5f) * static_cast<float>(k) / static_cast<float>(n_freqs - 1);
                    const float down_slope = (fft_freq - f_left) / (f_center - f_left);
                    const float up_slope = (f_right - fft_freq) / (f_right - f_center);
                    const float w = std::max(0.0f, std::min(down_slope, up_slope)) * enorm;
                    if (w > 1e-12f) {
                        filt.emplace_back(k, w);
                    }
                }
            }
        }

        std::vector<float> window_;
        std::vector<float> cos_table_;
        std::vector<float> sin_table_;
        std::vector<std::vector<std::pair<int, float>>> mel_filters_;
    };

// Unified Kaldi-compatible 80-dim log-Mel Fbank extractor for 3D-Speaker CAM++
// (Povey, scale=1.0, high_freq=8000, per-utterance CMN).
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

    static Config campp_config() {
        Config c;
        c.high_freq = 8000.0f;
        c.sample_scale = 1.0f;
        c.use_hamming = false;
        c.apply_utterance_cmn = true;
        return c;
    }

    explicit KaldiFbankExtractor(const Config& cfg = campp_config()) : cfg_(cfg) {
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

            offline_ai::fft_inplace(fft_buf);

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

    Config cfg_;
    std::vector<float> window_;
    std::vector<std::vector<std::pair<int, float>>> mel_filters_;
};

// Locate the lowest-RMS energy valley inside [min_sample, max_sample) using a 40ms sliding window
// (10ms hop @ 16kHz). Used for word-safe soft-reset & max-length utterance boundary cuts.
inline size_t find_lowest_energy_valley(
    const float* samples,
    size_t count,
    size_t min_sample,
    size_t max_sample,
    size_t win_samples = 640,
    size_t hop_samples = 160
) {
    if (!samples || count == 0) return 0;
    const size_t lo = std::min(min_sample, count);
    const size_t hi = std::min(max_sample, count);
    if (hi <= lo + win_samples) {
        return lo + (hi > lo ? (hi - lo) / 2 : 0);
    }
    double best_e = 1e30;
    size_t best_center = lo + (hi - lo) / 2;
    for (size_t s = lo; s + win_samples <= hi; s += hop_samples) {
        double e = 0.0;
        for (size_t i = 0; i < win_samples; ++i) {
            const double v = static_cast<double>(samples[s + i]);
            e += v * v;
        }
        if (e < best_e) {
            best_e = e;
            best_center = s + win_samples / 2;
        }
    }
    return best_center;
}

}  // namespace offline_ai
