#include "offline_ai/vad_endpoint.h"

#include <algorithm>
#include <cmath>
#include <cstring>
#include <limits>

#include "offline_ai/utf8_utils.h"

namespace offline_ai {

VadPresetConfig VadPresetConfig::from_id(const std::string& id) {
    const std::string u = utf8::ascii_tolower(utf8::trim(id));
    if (u == "fast") return {"FAST", 0.42f, 0.30f, 0.65f, 42.0f};
    if (u == "long") return {"LONG", 0.38f, 0.45f, 1.60f, 42.0f};
    return {"BALANCED", 0.40f, 0.35f, 1.15f, 42.0f};
}

bool VadEndpoint::init_silero(const std::string& onnx_path, std::string& err) {
    release_silero();
    auto eng = std::make_unique<SileroVadEngine>();
    if (!eng->init(onnx_path, preset_.threshold, kWatchdogMinSpeechSec, kWatchdogMinSilenceSec, err)) return false;
    vad_ = std::move(eng);
    return true;
}

void VadEndpoint::release_silero() { if (vad_) { vad_->release(); vad_.reset(); } }

void VadEndpoint::set_preset(const VadPresetConfig& preset) {
    preset_ = preset;
    if (vad_ && vad_->is_ready()) vad_->configure(preset_.threshold, kWatchdogMinSpeechSec, kWatchdogMinSilenceSec);
}

std::string VadEndpoint::backend_label() const {
    if (vad_ && vad_->is_ready()) {
        return "Silero-VAD v5 C++ (" + std::to_string(static_cast<int>(std::llround(preset_.min_silence_sec * 1000.0f))) +
               "ms) · CAM++ 声纹切分";
    }
    return "能量检测兜底 · CAM++ 声纹切分";
}

bool VadEndpoint::detect_frame_speech(const float* frame, size_t n) {
    if (!frame || n == 0) return false;
    if (vad_ && vad_->is_ready()) return vad_->accept_frame(frame, n);
    double sum_sq = 0.0;
    for (size_t i = 0; i < n; ++i) sum_sq += static_cast<double>(frame[i]) * frame[i];
    return std::sqrt(sum_sq / static_cast<double>(n)) >= 0.015;
}

void VadEndpoint::push_pre_roll(const float* frame, size_t n) {
    if (!frame || n == 0) return;
    if (n >= kMaxPreRollSamples) {
        std::memcpy(pre_roll_buf_, frame + (n - kMaxPreRollSamples), kMaxPreRollSamples * sizeof(float));
        pre_roll_head_ = 0;
        pre_roll_size_ = kMaxPreRollSamples;
        return;
    }
    if (pre_roll_size_ + n > kMaxPreRollSamples) {
        const size_t drop = pre_roll_size_ + n - kMaxPreRollSamples;
        pre_roll_head_ = (pre_roll_head_ + drop) % kMaxPreRollSamples;
        pre_roll_size_ -= drop;
    }
    const size_t tail = (pre_roll_head_ + pre_roll_size_) % kMaxPreRollSamples;
    const size_t first = std::min(n, kMaxPreRollSamples - tail);
    std::memcpy(pre_roll_buf_ + tail, frame, first * sizeof(float));
    if (n > first) std::memcpy(pre_roll_buf_, frame + first, (n - first) * sizeof(float));
    pre_roll_size_ += n;
}

void VadEndpoint::drain_pre_roll_into(std::vector<float>& dst) {
    if (pre_roll_size_ == 0) return;
    const size_t first = std::min(pre_roll_size_, kMaxPreRollSamples - pre_roll_head_);
    dst.insert(dst.end(), pre_roll_buf_ + pre_roll_head_, pre_roll_buf_ + pre_roll_head_ + first);
    if (pre_roll_size_ > first) dst.insert(dst.end(), pre_roll_buf_, pre_roll_buf_ + (pre_roll_size_ - first));
    pre_roll_head_ = pre_roll_size_ = 0;
}

void VadEndpoint::clear_ring() {
    ++window_generation_;
    ring_.clear();
    in_speech_ = false;
    silence_samples_ = since_last_probe_samples_ = 0;
}

int VadEndpoint::find_trailing_pause_valley(const std::vector<float>& full, size_t min_speech_samples) {
    const size_t min_keep = std::max(min_speech_samples, static_cast<size_t>(std::llround(full.size() * 0.72)));
    const size_t tail_win = static_cast<size_t>(std::llround(2.8 * kSampleRate));
    const size_t search_start = std::max(min_keep, full.size() > tail_win ? (full.size() - tail_win) : 0);
    constexpr size_t kWin = 2560, kHop = 320;
    if (search_start + kWin >= full.size()) return -1;

    double speech_sq = 0.0, total_sq = 0.0;
    size_t speech_n = 0;
    for (size_t off = 0; off + kHop <= full.size(); off += kHop) {
        double e = 0.0;
        for (size_t i = 0; i < kHop; ++i) e += static_cast<double>(full[off + i]) * full[off + i];
        total_sq += e;
        if (std::sqrt(e / kHop) >= 0.0056) { speech_sq += e; speech_n += kHop; }
    }
    const double sp_rms = speech_n >= kHop
        ? std::sqrt(speech_sq / speech_n) : std::sqrt(total_sq / std::max<size_t>(1, full.size()));

    double best_rms = std::numeric_limits<double>::max();
    int best_start = -1;
    for (size_t s = search_start; s + kWin <= full.size(); s += kHop) {
        double e = 0.0;
        for (size_t i = 0; i < kWin; ++i) e += static_cast<double>(full[s + i]) * full[s + i];
        const double rms = std::sqrt(e / kWin);
        if (rms < best_rms) { best_rms = rms; best_start = static_cast<int>(s); }
    }
    return (best_start >= static_cast<int>(min_keep) && (best_rms < 0.35 * sp_rms || best_rms < 0.015))
        ? best_start + static_cast<int>(kWin / 2) : -1;
}

EndpointTickResult VadEndpoint::accept_endpoint_frame(
    const float* frame, size_t n, bool allow_probe, float extra_silence_grace_sec
) {
    EndpointTickResult res;
    if (!frame || n == 0) return res;
    accepted_samples_ += static_cast<int64_t>(n);
    const bool is_voice = detect_frame_speech(frame, n);
    res.frame_has_speech = is_voice;
    const size_t min_sp = static_cast<size_t>(std::llround(preset_.min_speech_sec * kSampleRate));
    const float grace = std::max(0.0f, std::min(1.50f, extra_silence_grace_sec));
    const size_t min_sil = static_cast<size_t>(std::llround((preset_.min_silence_sec + grace) * kSampleRate));

    if (!in_speech_) {
        push_pre_roll(frame, n);
        if (!is_voice) return res;
        in_speech_ = true;
        silence_samples_ = since_last_probe_samples_ = 0;
        drain_pre_roll_into(ring_);
        res.started = true;
        res.pre_roll_audio = ring_;
        return res;
    }

    ring_.insert(ring_.end(), frame, frame + n);
    if (is_voice) silence_samples_ = 0;
    else silence_samples_ += n;
    since_last_probe_samples_ += n;

    if (silence_samples_ >= min_sil) {
        std::vector<float> audio = std::move(ring_);
        clear_ring();
        res.ended = true;
        res.end_cause = "silence";
        if (audio.size() >= min_sp) { res.live_frame.assign(frame, frame + n); res.end_audio = std::move(audio); }
        return res;
    }

    if (ring_.size() >= kMaxEndpointSamples) {
        std::vector<float> full = std::move(ring_);
        const int cut = find_trailing_pause_valley(full, min_sp);
        res.ended = true;
        res.end_cause = "maxLength";
        if (cut > 0 && static_cast<size_t>(cut) < full.size()) {
            res.end_audio.assign(full.begin(), full.begin() + cut);
            res.remainder_start.assign(full.begin() + cut, full.end());
            ++window_generation_;
            ring_ = res.remainder_start;
            in_speech_ = true;
            silence_samples_ = since_last_probe_samples_ = 0;
            return res;
        }
        clear_ring();
        res.live_frame.assign(frame, frame + n);
        if (full.size() >= min_sp) res.end_audio = std::move(full);
        return res;
    }

    res.live_frame.assign(frame, frame + n);
    if (allow_probe && ring_.size() >= static_cast<size_t>(4.5 * kSampleRate) &&
        since_last_probe_samples_ >= static_cast<size_t>(2.0 * kSampleRate)) {
        since_last_probe_samples_ = 0;
        res.probe_audio = ring_;
    }
    return res;
}

void VadEndpoint::consume_prefix(size_t cut_sample) {
    if (cut_sample == 0 || ring_.empty()) return;
    if (cut_sample >= ring_.size()) { clear_ring(); return; }
    ring_.erase(ring_.begin(), ring_.begin() + static_cast<ptrdiff_t>(cut_sample));
    ++window_generation_;
    since_last_probe_samples_ = silence_samples_ = 0;
}

bool VadEndpoint::consume_committed_prefix(int64_t expected_win_ver, size_t shed_samples) {
    if (!in_speech_ || window_generation_ != expected_win_ver || shed_samples == 0 ||
        ring_.size() <= shed_samples + 8000) return false;
    ring_.erase(ring_.begin(), ring_.begin() + static_cast<ptrdiff_t>(shed_samples));
    return true;
}

std::vector<float> VadEndpoint::drain_pause_tail() {
    std::vector<float> tail;
    if (in_speech_ && ring_.size() >= static_cast<size_t>(std::llround(preset_.min_speech_sec * kSampleRate))) tail = ring_;
    reset();
    return tail;
}

void VadEndpoint::reset() {
    if (vad_ && vad_->is_ready()) vad_->reset();
    clear_ring();
    pre_roll_head_ = pre_roll_size_ = 0;
}

bool VadEndpoint::decode_pcm_or_wav(const uint8_t* bytes, size_t n_bytes, std::vector<float>& out_pcm) {
    out_pcm.clear();
    if (!bytes || n_bytes < 2) return false;
    size_t data_off = 0, data_sz = n_bytes;
    if (n_bytes >= 44 && std::memcmp(bytes, "RIFF", 4) == 0 && std::memcmp(bytes + 8, "WAVE", 4) == 0) {
        for (size_t pos = 12; pos + 8 <= n_bytes;) {
            uint32_t sz = 0;
            std::memcpy(&sz, bytes + pos + 4, 4);
            if (std::memcmp(bytes + pos, "data", 4) == 0) {
                data_off = pos + 8;
                data_sz = std::min<size_t>(sz, n_bytes - data_off);
                break;
            }
            const size_t adv = 8 + static_cast<size_t>(sz) + (sz & 1u);
            if (adv == 0 || pos + adv > n_bytes) break;
            pos += adv;
        }
    }
    const size_t n_samples = data_sz / 2;
    out_pcm.resize(n_samples);
    for (size_t i = 0; i < n_samples; ++i) {
        int16_t s = 0;
        std::memcpy(&s, bytes + data_off + i * 2, 2);
        out_pcm[i] = static_cast<float>(s) / 32768.0f;
    }
    return !out_pcm.empty();
}

}  // namespace offline_ai
