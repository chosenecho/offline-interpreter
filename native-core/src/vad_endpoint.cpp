#include "offline_ai/vad_endpoint.h"

#include <algorithm>
#include <cmath>
#include <cstring>
#include <limits>

#include "offline_ai/utf8_utils.h"

namespace offline_ai {

VadPresetConfig VadPresetConfig::from_id(const std::string& id) {
    const std::string u = utf8::ascii_tolower(utf8::trim(id));
    if (u == "fast") return {"FAST", 0.42f, 0.30f, 0.65f, 28.0f};
    if (u == "long") return {"LONG", 0.38f, 0.45f, 1.60f, 28.0f};
    return {"BALANCED", 0.40f, 0.35f, 1.15f, 28.0f};
}

bool VadEndpoint::init_silero(const std::string& onnx_path, std::string& err) {
    release_silero();
    auto engine = std::make_unique<SileroVadEngine>();
    if (!engine->init(onnx_path, preset_.threshold, kWatchdogMinSpeechSec, kWatchdogMinSilenceSec, err)) {
        return false;
    }
    vad_ = std::move(engine);
    return true;
}

void VadEndpoint::release_silero() {
    if (vad_) {
        vad_->release();
        vad_.reset();
    }
}

void VadEndpoint::set_preset(const VadPresetConfig& preset) {
    preset_ = preset;
    if (vad_ && vad_->is_ready()) {
        vad_->configure(preset_.threshold, kWatchdogMinSpeechSec, kWatchdogMinSilenceSec);
    }
}

std::string VadEndpoint::backend_label() const {
    if (vad_ && vad_->is_ready()) {
        return "Silero-VAD v5 C++ (" +
               std::to_string(static_cast<int>(std::llround(preset_.min_silence_sec * 1000.0f))) +
               "ms) · CAM++ 声纹切分";
    }
    return "能量检测兜底 · CAM++ 声纹切分";
}

bool VadEndpoint::detect_frame_speech(const float* frame, size_t n) {
    if (!frame || n == 0) return false;
    if (vad_ && vad_->is_ready()) {
        return vad_->accept_frame(frame, n);
    }
    double sum_sq = 0.0;
    for (size_t i = 0; i < n; ++i) {
        const double s = frame[i];
        sum_sq += s * s;
    }
    const double rms = std::sqrt(sum_sq / static_cast<double>(n));
    return rms >= 0.015;
}

void VadEndpoint::push_pre_roll(const float* frame, size_t n) {
    if (!frame || n == 0) return;
    pre_roll_.insert(pre_roll_.end(), frame, frame + n);
    constexpr size_t kMaxPreRoll = 4800;  // 300ms @ 16kHz
    if (pre_roll_.size() > kMaxPreRoll) {
        const size_t excess = pre_roll_.size() - kMaxPreRoll;
        pre_roll_.erase(pre_roll_.begin(), pre_roll_.begin() + static_cast<ptrdiff_t>(excess));
    }
}

void VadEndpoint::clear_ring() {
    ++window_generation_;
    ring_.clear();
    in_speech_ = false;
    silence_samples_ = 0;
    since_last_probe_samples_ = 0;
}

int VadEndpoint::find_trailing_pause_valley(const std::vector<float>& full, size_t min_speech_samples) {
    const size_t min_keep = std::max(min_speech_samples, static_cast<size_t>(std::llround(full.size() * 0.72)));
    const size_t tail_win = static_cast<size_t>(std::llround(2.8 * kSampleRate));
    const size_t search_start = std::max(min_keep, full.size() > tail_win ? (full.size() - tail_win) : 0);
    constexpr size_t kWinSamples = 2560;  // 160ms
    constexpr size_t kHopSamples = 320;   // 20ms
    if (search_start + kWinSamples >= full.size()) return -1;

    double speech_sum_sq = 0.0;
    size_t speech_count = 0;
    double total_sum_sq = 0.0;
    for (size_t off = 0; off + kHopSamples <= full.size(); off += kHopSamples) {
        double e = 0.0;
        for (size_t i = 0; i < kHopSamples; ++i) {
            const double s = full[off + i];
            e += s * s;
        }
        total_sum_sq += e;
        if (std::sqrt(e / static_cast<double>(kHopSamples)) >= 0.0056) {
            speech_sum_sq += e;
            speech_count += kHopSamples;
        }
    }
    const double window_speech_rms = (speech_count >= kHopSamples)
                                         ? std::sqrt(speech_sum_sq / static_cast<double>(speech_count))
                                         : std::sqrt(total_sum_sq / static_cast<double>(std::max<size_t>(1, full.size())));

    double best_valley_rms = std::numeric_limits<double>::max();
    int best_start = -1;
    for (size_t start = search_start; start + kWinSamples <= full.size(); start += kHopSamples) {
        double sum_sq = 0.0;
        for (size_t i = 0; i < kWinSamples; ++i) {
            const double s = full[start + i];
            sum_sq += s * s;
        }
        const double rms = std::sqrt(sum_sq / static_cast<double>(kWinSamples));
        if (rms < best_valley_rms) {
            best_valley_rms = rms;
            best_start = static_cast<int>(start);
        }
    }
    if (best_start >= static_cast<int>(min_keep) &&
        (best_valley_rms < 0.35 * window_speech_rms || best_valley_rms < 0.015)) {
        return best_start + static_cast<int>(kWinSamples / 2);
    }
    return -1;
}

WatchdogTickResult VadEndpoint::accept_watchdog_frame(const float* frame, size_t n, bool allow_streaming_probe) {
    WatchdogTickResult res;
    if (!frame || n == 0) return res;
    accepted_samples_ += static_cast<int64_t>(n);
    const bool is_voice = detect_frame_speech(frame, n);
    const size_t min_speech_samples = static_cast<size_t>(std::llround(preset_.min_speech_sec * kSampleRate));
    const size_t min_silence_samples = static_cast<size_t>(std::llround(preset_.min_silence_sec * kSampleRate));
    constexpr size_t kProbeStartSamples = static_cast<size_t>(3.5 * kSampleRate);
    constexpr size_t kProbeStepSamples = static_cast<size_t>(0.75 * kSampleRate);

    if (!in_speech_) {
        push_pre_roll(frame, n);
        if (!is_voice) return res;
        in_speech_ = true;
        silence_samples_ = 0;
        since_last_probe_samples_ = 0;
        ring_.insert(ring_.end(), pre_roll_.begin(), pre_roll_.end());
        pre_roll_.clear();
        return res;
    }

    ring_.insert(ring_.end(), frame, frame + n);
    if (is_voice) silence_samples_ = 0;
    else silence_samples_ += n;
    since_last_probe_samples_ += n;

    if (silence_samples_ >= min_silence_samples) {
        std::vector<float> audio = std::move(ring_);
        clear_ring();
        if (audio.size() >= min_speech_samples) {
            res.flush_audio = std::move(audio);
            res.flush_cause = "silence";
        }
        return res;
    }

    if (ring_.size() >= kMaxRingSamples) {
        std::vector<float> full = std::move(ring_);
        const int cut_pos = find_trailing_pause_valley(full, min_speech_samples);
        if (cut_pos > 0 && static_cast<size_t>(cut_pos) < full.size()) {
            res.flush_audio.assign(full.begin(), full.begin() + cut_pos);
            res.flush_cause = "maxLength";
            ++window_generation_;
            ring_.assign(full.begin() + cut_pos, full.end());
            in_speech_ = true;
            silence_samples_ = 0;
            since_last_probe_samples_ = 0;
            return res;
        }
        clear_ring();
        if (full.size() >= min_speech_samples) {
            res.flush_audio = std::move(full);
            res.flush_cause = "maxLength";
        }
        return res;
    }

    if (allow_streaming_probe && ring_.size() >= kProbeStartSamples && since_last_probe_samples_ >= kProbeStepSamples) {
        since_last_probe_samples_ = 0;
        res.probe_audio = ring_;
    }
    return res;
}

EndpointTickResult VadEndpoint::accept_endpoint_frame(const float* frame, size_t n, bool allow_probe) {
    EndpointTickResult res;
    if (!frame || n == 0) return res;
    accepted_samples_ += static_cast<int64_t>(n);
    const bool is_voice = detect_frame_speech(frame, n);
    const size_t min_speech_samples = static_cast<size_t>(std::llround(preset_.min_speech_sec * kSampleRate));
    const size_t min_silence_samples = static_cast<size_t>(std::llround(preset_.min_silence_sec * kSampleRate));
    constexpr size_t kProbeStartSamples = static_cast<size_t>(4.5 * kSampleRate);
    constexpr size_t kProbeStepSamples = static_cast<size_t>(2.0 * kSampleRate);

    if (!in_speech_) {
        push_pre_roll(frame, n);
        if (!is_voice) return res;
        in_speech_ = true;
        silence_samples_ = 0;
        since_last_probe_samples_ = 0;
        ring_.insert(ring_.end(), pre_roll_.begin(), pre_roll_.end());
        pre_roll_.clear();
        res.started = true;
        res.pre_roll_audio = ring_;
        return res;
    }

    ring_.insert(ring_.end(), frame, frame + n);
    if (is_voice) silence_samples_ = 0;
    else silence_samples_ += n;
    since_last_probe_samples_ += n;

    if (silence_samples_ >= min_silence_samples) {
        std::vector<float> audio = std::move(ring_);
        clear_ring();
        res.ended = true;
        res.end_cause = "silence";
        if (audio.size() >= min_speech_samples) {
            res.live_frame.assign(frame, frame + n);
            res.end_audio = std::move(audio);
        }
        return res;
    }

    if (ring_.size() >= kMaxEndpointSamples) {
        std::vector<float> full = std::move(ring_);
        const int cut_pos = find_trailing_pause_valley(full, min_speech_samples);
        if (cut_pos > 0 && static_cast<size_t>(cut_pos) < full.size()) {
            res.ended = true;
            res.end_cause = "maxLength";
            res.end_audio.assign(full.begin(), full.begin() + cut_pos);
            res.remainder_start.assign(full.begin() + cut_pos, full.end());
            ++window_generation_;
            ring_ = res.remainder_start;
            in_speech_ = true;
            silence_samples_ = 0;
            since_last_probe_samples_ = 0;
            return res;
        }
        clear_ring();
        res.ended = true;
        res.end_cause = "maxLength";
        res.live_frame.assign(frame, frame + n);
        if (full.size() >= min_speech_samples) {
            res.end_audio = std::move(full);
        }
        return res;
    }

    res.live_frame.assign(frame, frame + n);
    if (allow_probe && ring_.size() >= kProbeStartSamples && since_last_probe_samples_ >= kProbeStepSamples) {
        since_last_probe_samples_ = 0;
        res.probe_audio = ring_;
    }
    return res;
}

void VadEndpoint::consume_prefix(size_t cut_sample) {
    if (cut_sample == 0 || ring_.empty()) return;
    if (cut_sample >= ring_.size()) {
        clear_ring();
        return;
    }
    ring_.erase(ring_.begin(), ring_.begin() + static_cast<ptrdiff_t>(cut_sample));
    ++window_generation_;
    since_last_probe_samples_ = 0;
    silence_samples_ = 0;
}

std::vector<float> VadEndpoint::drain_pause_tail() {
    std::vector<float> tail;
    const size_t min_speech_samples = static_cast<size_t>(std::llround(preset_.min_speech_sec * kSampleRate));
    if (in_speech_ && ring_.size() >= min_speech_samples) {
        tail = ring_;
    }
    reset();
    return tail;
}

void VadEndpoint::reset() {
    if (vad_ && vad_->is_ready()) {
        vad_->reset();
    }
    clear_ring();
    pre_roll_.clear();
}

bool VadEndpoint::decode_pcm_or_wav(const uint8_t* bytes, size_t n_bytes, std::vector<float>& out_pcm) {
    out_pcm.clear();
    if (!bytes || n_bytes < 2) return false;
    size_t data_offset = 0;
    size_t data_size = n_bytes;

    // Check RIFF ... WAVE header
    if (n_bytes >= 44 && std::memcmp(bytes, "RIFF", 4) == 0 && std::memcmp(bytes + 8, "WAVE", 4) == 0) {
        size_t pos = 12;
        while (pos + 8 <= n_bytes) {
            uint32_t chunk_size = 0;
            std::memcpy(&chunk_size, bytes + pos + 4, 4);
            if (std::memcmp(bytes + pos, "data", 4) == 0) {
                data_offset = pos + 8;
                data_size = std::min<size_t>(chunk_size, n_bytes - data_offset);
                break;
            }
            const size_t advance = 8 + static_cast<size_t>(chunk_size) + (chunk_size & 1u);
            if (advance == 0 || pos + advance > n_bytes) break;
            pos += advance;
        }
    }

    const size_t n_samples = data_size / 2;
    out_pcm.resize(n_samples);
    for (size_t i = 0; i < n_samples; ++i) {
        int16_t s = 0;
        std::memcpy(&s, bytes + data_offset + i * 2, 2);
        out_pcm[i] = static_cast<float>(s) / 32768.0f;
    }
    return !out_pcm.empty();
}

}  // namespace offline_ai
