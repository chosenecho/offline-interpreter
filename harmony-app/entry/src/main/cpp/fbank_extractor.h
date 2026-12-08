#pragma once

#include <algorithm>
#include <cmath>
#include <complex>
#include <cstdint>
#include <fstream>
#include <sstream>
#include <string>
#include <utility>
#include <vector>

namespace offline_ai {

constexpr float kPi = 3.14159265358979323846f;

class FbankExtractor {
public:
    explicit FbankExtractor(
        int sample_rate = 16000,
        int num_mel_bins = 80,
        int frame_len = 400,
        int frame_shift = 160,
        int fft_size = 512
    )
        : sample_rate_(sample_rate),
          num_mel_bins_(num_mel_bins),
          frame_len_(frame_len),
          frame_shift_(frame_shift),
          fft_size_(fft_size) {
        init_window();
        init_mel_filterbank();
    }

    // Returns [num_frames * num_mel_bins] row-major log-Mel Fbank with utterance CMVN
    std::vector<float> compute(const float* samples, size_t count, int& out_frames) const {
        if (!samples || count < static_cast<size_t>(frame_len_)) {
            out_frames = 0;
            return {};
        }

        const int num_frames = 1 + static_cast<int>((count - static_cast<size_t>(frame_len_)) / static_cast<size_t>(frame_shift_));
        out_frames = num_frames;
        std::vector<float> feats(static_cast<size_t>(num_frames) * static_cast<size_t>(num_mel_bins_), 0.0f);

        std::vector<std::complex<float>> fft_buf(static_cast<size_t>(fft_size_));
        std::vector<float> power_spec(static_cast<size_t>(fft_size_ / 2 + 1));

        for (int f = 0; f < num_frames; ++f) {
            const size_t offset = static_cast<size_t>(f) * static_cast<size_t>(frame_shift_);

            // Remove DC offset per frame
            float mean = 0.0f;
            for (int i = 0; i < frame_len_; ++i) {
                mean += samples[offset + static_cast<size_t>(i)];
            }
            mean /= static_cast<float>(frame_len_);

            // Pre-emphasis (0.97) + Povey window
            for (int i = 0; i < frame_len_; ++i) {
                float cur = samples[offset + static_cast<size_t>(i)] - mean;
                float prev = (i > 0) ? (samples[offset + static_cast<size_t>(i - 1)] - mean) : cur;
                float pre = cur - 0.97f * prev;
                fft_buf[static_cast<size_t>(i)] = std::complex<float>(pre * window_[static_cast<size_t>(i)], 0.0f);
            }
            for (int i = frame_len_; i < fft_size_; ++i) {
                fft_buf[static_cast<size_t>(i)] = std::complex<float>(0.0f, 0.0f);
            }

            fft_inplace(fft_buf);

            for (int k = 0; k <= fft_size_ / 2; ++k) {
                const float re = fft_buf[static_cast<size_t>(k)].real();
                const float im = fft_buf[static_cast<size_t>(k)].imag();
                power_spec[static_cast<size_t>(k)] = re * re + im * im;
            }

            float* row = feats.data() + static_cast<size_t>(f) * static_cast<size_t>(num_mel_bins_);
            for (int m = 0; m < num_mel_bins_; ++m) {
                float energy = 0.0f;
                const auto& filt = mel_filters_[static_cast<size_t>(m)];
                for (const auto& kv : filt) {
                    energy += power_spec[static_cast<size_t>(kv.first)] * kv.second;
                }
                row[m] = std::log(std::max(energy, 1e-10f));
            }
        }

        // Per-utterance mean normalization (CMN)
        for (int m = 0; m < num_mel_bins_; ++m) {
            double sum = 0.0;
            for (int f = 0; f < num_frames; ++f) {
                sum += static_cast<double>(feats[static_cast<size_t>(f) * static_cast<size_t>(num_mel_bins_) + static_cast<size_t>(m)]);
            }
            const float avg = static_cast<float>(sum / static_cast<double>(num_frames));
            for (int f = 0; f < num_frames; ++f) {
                feats[static_cast<size_t>(f) * static_cast<size_t>(num_mel_bins_) + static_cast<size_t>(m)] -= avg;
            }
        }

        return feats;
    }

    // Apply SenseVoice Low Frame Rate stacking (m=7, n=6 -> 560 dims)
    static std::vector<float> apply_lfr(
        const std::vector<float>& fbank,
        int num_frames,
        int feat_dim,
        int lfr_m,
        int lfr_n,
        int& out_lfr_frames
    ) {
        if (num_frames <= 0) {
            out_lfr_frames = 0;
            return {};
        }
        const int left_pad = (lfr_m - 1) / 2;
        const int padded_len = num_frames + left_pad;
        out_lfr_frames = static_cast<int>(std::ceil(static_cast<double>(num_frames) / static_cast<double>(lfr_n)));
        const int out_dim = feat_dim * lfr_m;
        std::vector<float> out(static_cast<size_t>(out_lfr_frames) * static_cast<size_t>(out_dim), 0.0f);

        for (int i = 0; i < out_lfr_frames; ++i) {
            float* dst = out.data() + static_cast<size_t>(i) * static_cast<size_t>(out_dim);
            for (int j = 0; j < lfr_m; ++j) {
                int idx = i * lfr_n + j - left_pad;
                idx = std::max(0, std::min(num_frames - 1, idx));
                const float* src = fbank.data() + static_cast<size_t>(idx) * static_cast<size_t>(feat_dim);
                std::copy(src, src + feat_dim, dst + static_cast<size_t>(j) * static_cast<size_t>(feat_dim));
            }
        }
        (void)padded_len;
        return out;
    }

private:
    static float hz_to_mel(float hz) {
        return 1127.0f * std::log(1.0f + hz / 700.0f);
    }

    static float mel_to_hz(float mel) {
        return 700.0f * (std::exp(mel / 1127.0f) - 1.0f);
    }

    void init_window() {
        window_.resize(static_cast<size_t>(frame_len_));
        for (int i = 0; i < frame_len_; ++i) {
            // Povey window = pow(0.5 - 0.5 * cos(2*pi*i/(N-1)), 0.85)
            float hann = 0.5f - 0.5f * std::cos(2.0f * kPi * static_cast<float>(i) / static_cast<float>(frame_len_ - 1));
            window_[static_cast<size_t>(i)] = std::pow(std::max(hann, 0.0f), 0.85f);
        }
    }

    void init_mel_filterbank() {
        const float low_mel = hz_to_mel(20.0f);
        const float high_mel = hz_to_mel(static_cast<float>(sample_rate_) * 0.5f - 400.0f);
        const float mel_step = (high_mel - low_mel) / static_cast<float>(num_mel_bins_ + 1);
        const float bin_hz = static_cast<float>(sample_rate_) / static_cast<float>(fft_size_);
        const int num_bins = fft_size_ / 2 + 1;

        mel_filters_.resize(static_cast<size_t>(num_mel_bins_));
        for (int m = 0; m < num_mel_bins_; ++m) {
            const float left_mel = low_mel + static_cast<float>(m) * mel_step;
            const float center_mel = low_mel + static_cast<float>(m + 1) * mel_step;
            const float right_mel = low_mel + static_cast<float>(m + 2) * mel_step;

            auto& filt = mel_filters_[static_cast<size_t>(m)];
            for (int k = 0; k < num_bins; ++k) {
                const float mel = hz_to_mel(static_cast<float>(k) * bin_hz);
                float weight = 0.0f;
                if (mel > left_mel && mel < center_mel) {
                    weight = (mel - left_mel) / (center_mel - left_mel);
                } else if (mel >= center_mel && mel < right_mel) {
                    weight = (right_mel - mel) / (right_mel - center_mel);
                }
                if (weight > 1e-6f) {
                    filt.emplace_back(k, weight);
                }
            }
        }
    }

    static void fft_inplace(std::vector<std::complex<float>>& a) {
        const size_t n = a.size();
        for (size_t i = 1, j = 0; i < n; ++i) {
            size_t bit = n >> 1;
            for (; j & bit; bit >>= 1) {
                j ^= bit;
            }
            j ^= bit;
            if (i < j) {
                std::swap(a[i], a[j]);
            }
        }
        for (size_t len = 2; len <= n; len <<= 1) {
            const float ang = -2.0f * kPi / static_cast<float>(len);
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

    int sample_rate_;
    int num_mel_bins_;
    int frame_len_;
    int frame_shift_;
    int fft_size_;
    std::vector<float> window_;
    std::vector<std::vector<std::pair<int, float>>> mel_filters_;
};

struct SenseVoiceDecoded {
    std::string text;
    std::string detected_lang;
};

inline std::vector<std::string> load_tokens_file(const std::string& path) {
    std::vector<std::string> tokens;
    std::ifstream ifs(path);
    if (!ifs.is_open()) {
        return tokens;
    }
    std::string line;
    while (std::getline(ifs, line)) {
        if (line.empty()) continue;
        std::istringstream iss(line);
        std::string sym;
        int id = -1;
        if (iss >> sym >> id) {
            if (id >= 0) {
                if (static_cast<size_t>(id) >= tokens.size()) {
                    tokens.resize(static_cast<size_t>(id) + 1);
                }
                tokens[static_cast<size_t>(id)] = sym;
            }
        } else if (!sym.empty()) {
            tokens.push_back(sym);
        }
    }
    return tokens;
}

inline SenseVoiceDecoded decode_sensevoice_ctc(
    const float* logits,
    int num_frames,
    int vocab_size,
    const std::vector<std::string>& tokens
) {
    SenseVoiceDecoded result;
    result.detected_lang = "en";
    if (!logits || num_frames <= 0 || vocab_size <= 0 || tokens.empty()) {
        return result;
    }

    int prev_id = -1;
    std::string raw;
    for (int t = 0; t < num_frames; ++t) {
        const float* row = logits + static_cast<size_t>(t) * static_cast<size_t>(vocab_size);
        int best_id = 0;
        float best_val = row[0];
        for (int v = 1; v < vocab_size; ++v) {
            if (row[v] > best_val) {
                best_val = row[v];
                best_id = v;
            }
        }
        if (best_id != 0 && best_id != prev_id && static_cast<size_t>(best_id) < tokens.size()) {
            const std::string& tok = tokens[static_cast<size_t>(best_id)];
            if (tok == "<|zh|>") {
                result.detected_lang = "zh";
            } else if (tok == "<|en|>") {
                result.detected_lang = "en";
            } else if (tok == "<|ja|>") {
                result.detected_lang = "ja";
            } else if (tok == "<|ko|>") {
                result.detected_lang = "ko";
            } else if (tok == "<|yue|>") {
                result.detected_lang = "yue";
            } else if (tok.size() >= 4 && tok.rfind("<|", 0) == 0 && tok.substr(tok.size() - 2) == "|>") {
                // Skip emotion / event / itn special tokens
            } else {
                raw += tok;
            }
        }
        prev_id = best_id;
    }

    // Replace SentencePiece U+2581 (▁) with ASCII space
    const std::string sp_space = "\xe2\x96\x81";
    size_t pos = 0;
    while ((pos = raw.find(sp_space, pos)) != std::string::npos) {
        raw.replace(pos, sp_space.size(), " ");
        pos += 1;
    }
    // Trim leading/trailing whitespace
    const size_t first = raw.find_first_not_of(" \t\r\n");
    if (first != std::string::npos) {
        const size_t last = raw.find_last_not_of(" \t\r\n");
        result.text = raw.substr(first, last - first + 1);
    }
    return result;
}

}  // namespace offline_ai
