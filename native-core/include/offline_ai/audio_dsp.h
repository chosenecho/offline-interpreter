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
constexpr int kCamppFixedSamples = 48000;  // 3.0s @ 16kHz -> 298 Fbank frames
constexpr int kCamppFixedFrames = 298;

class BiquadHighPass80Hz {
public:
    explicit BiquadHighPass80Hz(float sample_rate = 16000.0f, float cutoff_hz = 80.0f) {
        const float w0 = 2.0f * kDspPi * cutoff_hz / sample_rate;
        const float c = std::cos(w0), alpha = std::sin(w0) / (2.0f * 0.70710678f), a0 = 1.0f + alpha;
        b0_ = ((1.0f + c) * 0.5f) / a0;
        b1_ = -(1.0f + c) / a0;
        b2_ = b0_;
        a1_ = (-2.0f * c) / a0;
        a2_ = (1.0f - alpha) / a0;
    }

    void process_inplace(float* samples, size_t count) {
        if (!samples || count == 0) return;
        for (size_t i = 0; i < count; ++i) {
            const float x = samples[i], y = b0_ * x + z1_;
            z1_ = b1_ * x - a1_ * y + z2_;
            z2_ = b2_ * x - a2_ * y;
            samples[i] = y;
        }
    }

private:
    float b0_ = 1.0f, b1_ = 0.0f, b2_ = 0.0f, a1_ = 0.0f, a2_ = 0.0f, z1_ = 0.0f, z2_ = 0.0f;
};

inline void soft_limit_inplace(float* samples, size_t count, float gain) {
    constexpr float kKnee = 0.85f, kHead = 1.0f - kKnee;
    for (size_t i = 0; i < count; ++i) {
        float v = samples[i] * gain;
        const float av = std::fabs(v);
        if (av > kKnee) {
            const float lim = kKnee + kHead * std::tanh((av - kKnee) / kHead);
            v = (v >= 0.0f) ? lim : -lim;
        }
        samples[i] = v;
    }
}

inline float max_window_rms_20ms(const float* samples, size_t count) {
    if (!samples || count == 0) return 0.0f;
    float mx = 0.0f;
    for (size_t off = 0; off < count; off += 320) {
        const size_t n = std::min<size_t>(320, count - off);
        double e = 0.0;
        for (size_t i = 0; i < n; ++i) e += static_cast<double>(samples[off + i]) * samples[off + i];
        mx = std::max(mx, static_cast<float>(std::sqrt(e / static_cast<double>(n))));
    }
    return mx;
}

inline size_t highest_energy_window_start(
    const float* samples, size_t count, size_t win, size_t step = 4000, size_t stride = 4
) {
    size_t best_start = 0;
    double best_e = -1.0;
    for (size_t s = 0; s + win <= count; s += step) {
        double e = 0.0;
        for (size_t i = 0; i < win; i += stride) {
            const double v = static_cast<double>(samples[s + i]);
            e += v * v;
        }
        if (e > best_e) { best_e = e; best_start = s; }
    }
    return best_start;
}

// Utterance-level target RMS AGC with soft tanh limiter (runs AFTER segmentation)
inline std::vector<float> preprocess_utterance_audio(
    const float* samples, size_t count, float target_rms = 0.08f, float min_gain = 0.5f, float max_gain = 8.0f
) {
    if (!samples || count == 0) return {};
    std::vector<float> out(samples, samples + count);
    BiquadHighPass80Hz(16000.0f, 80.0f).process_inplace(out.data(), out.size());

    constexpr size_t kWin = 320;
    double active_e = 0.0, total_e = 0.0;
    size_t active_n = 0;
    for (size_t off = 0; off < out.size(); off += kWin) {
        const size_t n = std::min(kWin, out.size() - off);
        double e = 0.0;
        for (size_t i = 0; i < n; ++i) e += static_cast<double>(out[off + i]) * out[off + i];
        total_e += e;
        if (std::sqrt(e / static_cast<double>(n)) >= 0.0056) { active_e += e; active_n += n; }
    }
    const double rms = (active_n >= kWin)
        ? std::sqrt(active_e / static_cast<double>(active_n))
        : std::sqrt(total_e / static_cast<double>(out.size()));
    if (rms < 1e-4) return out;
    const float gain = std::max(min_gain, std::min(max_gain, static_cast<float>(target_rms / rms)));
    soft_limit_inplace(out.data(), out.size(), gain);
    return out;
}

// Extract single-speaker non-overlapping speech frames indicated by clean_mask (5ms Hann crossfade),
// or 80Hz HPF + adaptive relative energy VAD fallback when clean_mask is null.
inline std::vector<float> extract_masked_clean_speech(
    const float* samples, size_t count, const uint8_t* clean_mask, size_t mask_len, int frame_hop_samples = 270
) {
    if (!samples || count == 0) return {};
    if (!clean_mask || mask_len == 0 || frame_hop_samples <= 0) {
        std::vector<float> filtered(samples, samples + count);
        BiquadHighPass80Hz(16000.0f, 80.0f).process_inplace(filtered.data(), filtered.size());
        constexpr size_t kWin = 320;
        const size_t n_wins = (count + kWin - 1) / kWin;
        std::vector<float> win_rms(n_wins, 0.0f);
        for (size_t w = 0; w < n_wins; ++w) {
            const size_t off = w * kWin, n = std::min(kWin, count - off);
            double e = 0.0;
            for (size_t i = 0; i < n; ++i) e += static_cast<double>(filtered[off + i]) * filtered[off + i];
            win_rms[w] = static_cast<float>(std::sqrt(e / static_cast<double>(n)));
        }
        std::vector<float> sorted = win_rms;
        std::sort(sorted.begin(), sorted.end());
        const float p85 = sorted.empty() ? 0.0f : sorted[std::min(sorted.size() - 1, (sorted.size() * 85) / 100)];
        const float thr = std::max(0.0020f, 0.25f * p85);
        std::vector<uint8_t> active(n_wins, 0);
        for (size_t w = 0; w < n_wins; ++w) active[w] = win_rms[w] >= thr ? 1 : 0;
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
            const size_t off = w * kWin, n = std::min(kWin, count - off);
            out.insert(out.end(), samples + off, samples + off + n);
        }
        return out.size() < 400 ? std::vector<float>(samples, samples + count) : out;
    }

    std::vector<std::pair<size_t, size_t>> runs;
    for (size_t f = 0; f < mask_len;) {
        if (clean_mask[f] == 0) { ++f; continue; }
        const size_t f0 = f;
        while (f < mask_len && clean_mask[f] != 0) ++f;
        const size_t s0 = std::min(count, f0 * static_cast<size_t>(frame_hop_samples));
        const size_t s1 = std::min(count, f * static_cast<size_t>(frame_hop_samples));
        if (s1 > s0) {
            if (!runs.empty() && s0 <= runs.back().second) runs.back().second = std::max(runs.back().second, s1);
            else runs.emplace_back(s0, s1);
        }
    }
    if (runs.empty()) return {};

    constexpr size_t kFade = 80;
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
                const float w_in = 0.5f - 0.5f * std::cos(kDspPi * static_cast<float>(i + 1) / static_cast<float>(fade + 1));
                stitched[base + i] = stitched[base + i] * (1.0f - w_in) + samples[r.first + i] * w_in;
            }
            stitched.insert(stitched.end(), samples + r.first + fade, samples + r.second);
        }
    }
    return stitched;
}

inline std::vector<float> fit_speaker_window_3s(const float* samples, size_t count) {
    const size_t target = static_cast<size_t>(kCamppFixedSamples);
    std::vector<float> out(target, 0.0f);
    if (!samples || count == 0) return out;
    if (count >= target) {
        const size_t best = highest_energy_window_start(samples, count, target);
        std::memcpy(out.data(), samples + best, target * sizeof(float));
        return out;
    }
    size_t pos = 0;
    bool fwd = true;
    while (pos < target) {
        const size_t chunk = std::min(count, target - pos);
        if (fwd) std::memcpy(out.data() + pos, samples, chunk * sizeof(float));
        else for (size_t i = 0; i < chunk; ++i) out[pos + i] = samples[count - 1 - i];
        pos += chunk;
        fwd = !fwd;
    }
    return out;
}

inline std::vector<std::vector<float>> fit_speaker_windows_3s(const float* samples, size_t count) {
    if (!samples || count == 0) return {};
    if (count > 80000) {
        const size_t half = count / 2;
        const size_t first_len = std::max<size_t>(kCamppFixedSamples, half);
        const size_t second_start = count > static_cast<size_t>(kCamppFixedSamples)
            ? std::min(half, count - static_cast<size_t>(kCamppFixedSamples)) : 0;
        return {
            fit_speaker_window_3s(samples, std::min(count, first_len)),
            fit_speaker_window_3s(samples + second_start, count - second_start),
        };
    }
    return {fit_speaker_window_3s(samples, count)};
}

inline void l2_normalize_inplace(std::vector<float>& vec) {
    double sum_sq = 0.0;
    for (float v : vec) sum_sq += static_cast<double>(v) * v;
    const double norm = std::sqrt(sum_sq);
    if (norm > 1e-8) {
        for (float& v : vec) v = static_cast<float>(static_cast<double>(v) / norm);
    }
}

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
                const std::complex<float> u = a[i + j], v = a[i + j + len / 2] * w;
                a[i + j] = u + v;
                a[i + j + len / 2] = u - v;
                w *= wlen;
            }
        }
    }
}

// Whisper-compatible 128-bin log-Mel spectrogram extractor (mixed-radix 16x25 400-pt FFT).
class WhisperMelExtractor {
public:
    static constexpr int kSampleRate = 16000;
    static constexpr int kNumMelBins = 128;
    static constexpr int kNFft = 400;
    static constexpr int kHop = 160;
    static constexpr int kPad = kNFft / 2;

    WhisperMelExtractor() {
        init_window_and_fft();
        init_slaney_mel_filterbank();
    }

    void compute_power_spec_400(const float* windowed, float* power_spec_201) const {
        float y_re[16][25], y_im[16][25];
        for (int n1 = 0; n1 < 16; ++n1) {
            float x25[25], dc = 0.0f;
            for (int n2 = 0; n2 < 25; ++n2) { x25[n2] = windowed[16 * n2 + n1]; dc += x25[n2]; }
            y_re[n1][0] = dc;
            y_im[n1][0] = 0.0f;
            for (int k2 = 1; k2 <= 12; ++k2) {
                const float* c25 = cos25_ + static_cast<size_t>(k2) * 25;
                const float* s25 = sin25_ + static_cast<size_t>(k2) * 25;
                float re = 0.0f, im = 0.0f;
                for (int n2 = 0; n2 < 25; ++n2) { re += x25[n2] * c25[n2]; im -= x25[n2] * s25[n2]; }
                y_re[n1][k2] = y_re[n1][25 - k2] = re;
                y_im[n1][k2] = im;
                y_im[n1][25 - k2] = -im;
            }
        }
        static constexpr int kBitRev16[16] = {0, 8, 4, 12, 2, 10, 6, 14, 1, 9, 5, 13, 3, 11, 7, 15};
        for (int k2 = 0; k2 < 25; ++k2) {
            float a_re[16], a_im[16];
            for (int r = 0; r < 16; ++r) {
                const int n1 = kBitRev16[r], tw = n1 * 25 + k2;
                a_re[r] = y_re[n1][k2] * tw400_re_[tw] - y_im[n1][k2] * tw400_im_[tw];
                a_im[r] = y_re[n1][k2] * tw400_im_[tw] + y_im[n1][k2] * tw400_re_[tw];
            }
            for (int st = 0; st < 4; ++st) {
                const int half = 1 << st, step = half << 1;
                for (int base = 0; base < 16; base += step) {
                    for (int j = 0; j < half; ++j) {
                        const int u = base + j, v = u + half;
                        const float vr = a_re[v] * fft16_re_[st][j] - a_im[v] * fft16_im_[st][j];
                        const float vi = a_re[v] * fft16_im_[st][j] + a_im[v] * fft16_re_[st][j];
                        const float ur = a_re[u], ui = a_im[u];
                        a_re[u] = ur + vr; a_im[u] = ui + vi;
                        a_re[v] = ur - vr; a_im[v] = ui - vi;
                    }
                }
            }
            const int max_k1 = (k2 == 0) ? 8 : 7;
            for (int k1 = 0; k1 <= max_k1; ++k1) {
                power_spec_201[25 * k1 + k2] = a_re[k1] * a_re[k1] + a_im[k1] * a_im[k1];
            }
        }
    }

    int update_raw_incremental(
        const float* samples, size_t count, std::vector<float>& raw_cache, int& cached_frames, float& out_max_val
    ) const {
        out_max_val = -1e30f;
        if (!samples || count == 0) return 0;
        const int frames = static_cast<int>(count / static_cast<size_t>(kHop));
        if (frames <= 0) return 0;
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
        float windowed[kNFft], power_spec[kNFft / 2 + 1];
        for (int f = start_f; f < frames; ++f) {
            const int64_t start = static_cast<int64_t>(f) * kHop - kPad;
            if (start >= 0 && start + kNFft <= static_cast<int64_t>(count)) {
                const float* sptr = samples + static_cast<size_t>(start);
                for (int n = 0; n < kNFft; ++n) windowed[n] = sptr[n] * window_[static_cast<size_t>(n)];
            } else {
                for (int n = 0; n < kNFft; ++n) windowed[n] = get_reflect(start + n) * window_[static_cast<size_t>(n)];
            }
            compute_power_spec_400(windowed, power_spec);
            float* dst = raw_cache.data() + static_cast<size_t>(f) * static_cast<size_t>(kNumMelBins);
            for (int m = 0; m < kNumMelBins; ++m) {
                float e = 0.0f;
                for (const auto& kv : mel_filters_[static_cast<size_t>(m)]) e += power_spec[kv.first] * kv.second;
                dst[m] = std::log10(std::max(e, 1e-10f));
            }
        }
        cached_frames = frames;
        float mx = -1e30f;
        for (float v : raw_cache) if (v > mx) mx = v;
        out_max_val = mx;
        return frames;
    }

    static std::vector<float> extract_normalized_slice(
        const std::vector<float>& raw_cache, float max_val, int start_frame, int end_frame, int pad_to_frames = 0
    ) {
        const int blk = std::max(0, end_frame - start_frame);
        const int cols = std::max(blk, pad_to_frames);
        if (cols <= 0) return {};
        const float floor_val = max_val - 8.0f;
        std::vector<float> out(static_cast<size_t>(kNumMelBins) * static_cast<size_t>(cols), 0.0f);
        for (int f = 0; f < blk; ++f) {
            const float* src = raw_cache.data() + static_cast<size_t>(start_frame + f) * static_cast<size_t>(kNumMelBins);
            for (int m = 0; m < kNumMelBins; ++m) {
                out[static_cast<size_t>(m) * static_cast<size_t>(cols) + static_cast<size_t>(f)] =
                    (std::max(src[m], floor_val) + 4.0f) * 0.25f;
            }
        }
        return out;
    }

    std::vector<float> compute(const float* samples, size_t count, int& out_frames) const {
        std::vector<float> raw_cache;
        int cached = 0;
        return compute_incremental(samples, count, raw_cache, cached, out_frames);
    }

    std::vector<float> compute_incremental(
        const float* samples, size_t count, std::vector<float>& raw_cache, int& cached_frames, int& out_frames
    ) const {
        float max_val = -1e30f;
        out_frames = update_raw_incremental(samples, count, raw_cache, cached_frames, max_val);
        return out_frames > 0 ? extract_normalized_slice(raw_cache, max_val, 0, out_frames) : std::vector<float>{};
    }

private:
    static float hz_to_slaney_mel(float hz) {
        constexpr float f_sp = 200.0f / 3.0f, min_log_hz = 1000.0f, min_log_mel = min_log_hz / f_sp;
        const float logstep = std::log(6.4f) / 27.0f;
        return hz >= min_log_hz ? min_log_mel + std::log(hz / min_log_hz) / logstep : hz / f_sp;
    }

    static float slaney_mel_to_hz(float mel) {
        constexpr float f_sp = 200.0f / 3.0f, min_log_hz = 1000.0f, min_log_mel = min_log_hz / f_sp;
        const float logstep = std::log(6.4f) / 27.0f;
        return mel >= min_log_mel ? min_log_hz * std::exp(logstep * (mel - min_log_mel)) : f_sp * mel;
    }

    void init_window_and_fft() {
        window_.resize(static_cast<size_t>(kNFft));
        for (int n = 0; n < kNFft; ++n) {
            window_[static_cast<size_t>(n)] =
                0.5f * (1.0f - std::cos(2.0f * kDspPi * static_cast<float>(n) / static_cast<float>(kNFft)));
        }
        constexpr double kTwoPi = 2.0 * 3.14159265358979323846;
        for (int k2 = 0; k2 <= 12; ++k2) {
            for (int n2 = 0; n2 < 25; ++n2) {
                const double a = kTwoPi * static_cast<double>(k2 * n2) / 25.0;
                cos25_[k2 * 25 + n2] = static_cast<float>(std::cos(a));
                sin25_[k2 * 25 + n2] = static_cast<float>(std::sin(a));
            }
        }
        for (int n1 = 0; n1 < 16; ++n1) {
            for (int k2 = 0; k2 < 25; ++k2) {
                const double a = -kTwoPi * static_cast<double>(n1 * k2) / 400.0;
                tw400_re_[n1 * 25 + k2] = static_cast<float>(std::cos(a));
                tw400_im_[n1 * 25 + k2] = static_cast<float>(std::sin(a));
            }
        }
        for (int st = 0; st < 4; ++st) {
            const int half = 1 << st, step = half << 1;
            for (int j = 0; j < half; ++j) {
                const double a = -kTwoPi * static_cast<double>(j) / static_cast<double>(step);
                fft16_re_[st][j] = static_cast<float>(std::cos(a));
                fft16_im_[st][j] = static_cast<float>(std::sin(a));
            }
        }
    }

    void init_slaney_mel_filterbank() {
        constexpr int n_freqs = kNFft / 2 + 1;
        const float mel_min = hz_to_slaney_mel(0.0f), mel_max = hz_to_slaney_mel(8000.0f);
        std::vector<float> hz(static_cast<size_t>(kNumMelBins + 2));
        for (int i = 0; i < kNumMelBins + 2; ++i) {
            hz[static_cast<size_t>(i)] = slaney_mel_to_hz(
                mel_min + (mel_max - mel_min) * static_cast<float>(i) / static_cast<float>(kNumMelBins + 1));
        }
        mel_filters_.assign(static_cast<size_t>(kNumMelBins), {});
        for (int m = 0; m < kNumMelBins; ++m) {
            const float fl = hz[m], fc = hz[m + 1], fr = hz[m + 2], enorm = 2.0f / (fr - fl);
            auto& filt = mel_filters_[static_cast<size_t>(m)];
            for (int k = 0; k < n_freqs; ++k) {
                const float f = (static_cast<float>(kSampleRate) * 0.5f) * static_cast<float>(k) / static_cast<float>(n_freqs - 1);
                const float w = std::max(0.0f, std::min((f - fl) / (fc - fl), (fr - f) / (fr - fc))) * enorm;
                if (w > 1e-12f) filt.emplace_back(k, w);
            }
        }
    }

    std::vector<float> window_;
    float cos25_[13 * 25]{}, sin25_[13 * 25]{}, tw400_re_[16 * 25]{}, tw400_im_[16 * 25]{};
    float fft16_re_[4][8]{}, fft16_im_[4][8]{};
    std::vector<std::vector<std::pair<int, float>>> mel_filters_;
};

// Kaldi-compatible 80-dim log-Mel Fbank extractor for 3D-Speaker CAM++.
class KaldiFbankExtractor {
public:
    struct Config {
        int sample_rate = 16000, num_mel_bins = 80, frame_len = 400, frame_shift = 160, fft_size = 512;
        float low_freq = 20.0f, high_freq = 8000.0f, preemph = 0.97f, sample_scale = 32768.0f;
        bool use_hamming = true, apply_utterance_cmn = false;
    };

    static Config campp_config() {
        Config c;
        c.sample_scale = 1.0f;
        c.use_hamming = false;
        c.apply_utterance_cmn = true;
        return c;
    }

    explicit KaldiFbankExtractor(const Config& cfg = campp_config()) : cfg_(cfg) {
        window_.resize(static_cast<size_t>(cfg_.frame_len));
        const float denom = static_cast<float>(cfg_.frame_len - 1);
        for (int i = 0; i < cfg_.frame_len; ++i) {
            const float ph = 2.0f * kDspPi * static_cast<float>(i) / denom;
            window_[static_cast<size_t>(i)] = cfg_.use_hamming
                ? (0.54f - 0.46f * std::cos(ph)) : std::pow(0.5f - 0.5f * std::cos(ph), 0.85f);
        }
        const int num_bins = cfg_.fft_size / 2;
        const float bw = static_cast<float>(cfg_.sample_rate) / static_cast<float>(cfg_.fft_size);
        const float m0 = hz_to_mel(cfg_.low_freq), dm = (hz_to_mel(cfg_.high_freq) - m0) / static_cast<float>(cfg_.num_mel_bins + 1);
        mel_filters_.assign(static_cast<size_t>(cfg_.num_mel_bins), {});
        for (int m = 0; m < cfg_.num_mel_bins; ++m) {
            const float ml = m0 + m * dm, mc = m0 + (m + 1) * dm, mr = m0 + (m + 2) * dm;
            for (int k = 0; k < num_bins; ++k) {
                const float mel = hz_to_mel(bw * static_cast<float>(k));
                const float w = std::max(0.0f, std::min((mel - ml) / (mc - ml), (mr - mel) / (mr - mc)));
                if (w > 0.0f) mel_filters_[static_cast<size_t>(m)].emplace_back(k, w);
            }
        }
    }

    std::vector<float> compute(const float* samples, size_t count, int& out_frames) const {
        if (!samples || count < static_cast<size_t>(cfg_.frame_len)) { out_frames = 0; return {}; }
        const int nf = 1 + static_cast<int>((count - static_cast<size_t>(cfg_.frame_len)) / static_cast<size_t>(cfg_.frame_shift));
        out_frames = nf;
        std::vector<float> feats(static_cast<size_t>(nf) * static_cast<size_t>(cfg_.num_mel_bins), 0.0f);
        std::vector<std::complex<float>> fft_buf(static_cast<size_t>(cfg_.fft_size));
        std::vector<float> power(static_cast<size_t>(cfg_.fft_size / 2 + 1));
        for (int f = 0; f < nf; ++f) {
            const size_t off = static_cast<size_t>(f) * static_cast<size_t>(cfg_.frame_shift);
            double mean = 0.0;
            for (int i = 0; i < cfg_.frame_len; ++i) mean += static_cast<double>(samples[off + i]) * cfg_.sample_scale;
            const float fmean = static_cast<float>(mean / cfg_.frame_len);
            for (int i = 0; i < cfg_.frame_len; ++i) {
                const float cur = samples[off + i] * cfg_.sample_scale - fmean;
                const float prev = (i > 0) ? (samples[off + i - 1] * cfg_.sample_scale - fmean) : cur;
                fft_buf[static_cast<size_t>(i)] = {(cur - cfg_.preemph * prev) * window_[static_cast<size_t>(i)], 0.0f};
            }
            for (int i = cfg_.frame_len; i < cfg_.fft_size; ++i) fft_buf[static_cast<size_t>(i)] = {0.0f, 0.0f};
            offline_ai::fft_inplace(fft_buf);
            for (int k = 0; k <= cfg_.fft_size / 2; ++k) {
                const float re = fft_buf[static_cast<size_t>(k)].real(), im = fft_buf[static_cast<size_t>(k)].imag();
                power[static_cast<size_t>(k)] = re * re + im * im;
            }
            float* row = feats.data() + static_cast<size_t>(f) * static_cast<size_t>(cfg_.num_mel_bins);
            for (int m = 0; m < cfg_.num_mel_bins; ++m) {
                float e = 0.0f;
                for (const auto& kv : mel_filters_[static_cast<size_t>(m)]) e += power[static_cast<size_t>(kv.first)] * kv.second;
                row[m] = std::log(std::max(e, 1.1920929e-7f));
            }
        }
        if (cfg_.apply_utterance_cmn) {
            for (int m = 0; m < cfg_.num_mel_bins; ++m) {
                double sum = 0.0;
                for (int f = 0; f < nf; ++f) sum += feats[static_cast<size_t>(f) * cfg_.num_mel_bins + m];
                const float avg = static_cast<float>(sum / nf);
                for (int f = 0; f < nf; ++f) feats[static_cast<size_t>(f) * cfg_.num_mel_bins + m] -= avg;
            }
        }
        return feats;
    }

private:
    static float hz_to_mel(float hz) { return 1127.0f * std::log(1.0f + hz / 700.0f); }
    Config cfg_;
    std::vector<float> window_;
    std::vector<std::vector<std::pair<int, float>>> mel_filters_;
};

inline size_t find_lowest_energy_valley(
    const float* samples, size_t count, size_t min_sample, size_t max_sample,
    size_t win_samples = 640, size_t hop_samples = 160
) {
    if (!samples || count == 0) return 0;
    const size_t lo = std::min(min_sample, count), hi = std::min(max_sample, count);
    if (hi <= lo + win_samples) return lo + (hi > lo ? (hi - lo) / 2 : 0);
    double best_e = 1e30;
    size_t best_center = lo + (hi - lo) / 2;
    for (size_t s = lo; s + win_samples <= hi; s += hop_samples) {
        double e = 0.0;
        for (size_t i = 0; i < win_samples; ++i) e += static_cast<double>(samples[s + i]) * samples[s + i];
        if (e < best_e) { best_e = e; best_center = s + win_samples / 2; }
    }
    return best_center;
}

}  // namespace offline_ai
