#include "campp_engine.h"

#include <algorithm>
#include <chrono>

#include "llama_shared.h"

namespace offline_ai {

CamppEngine::~CamppEngine() {
    release();
}

void CamppEngine::release() {
    std::lock_guard<std::mutex> lock(mu_);
    omc_.release();
    ort_.release();
    initialized_ = false;
    is_npu_ = false;
    backend_ = "none";
    device_name_ = "CPU";
}

bool CamppEngine::init(
    const std::string& model_path,
    const std::string& cache_dir,
    bool use_npu,
    int num_threads,
    std::string& err
) {
    release();
    std::lock_guard<std::mutex> lock(mu_);
    if (!file_exists(model_path)) {
        err = "CAM++ model not found: " + model_path;
        return false;
    }

    if (use_npu) {
        ensure_dir_exists(cache_dir);
        if (!omc_.init_omc(model_path, cache_dir, 3 /* PERFORMANCE_HIGH */, false, err)) {
            return false;
        }
        is_npu_ = true;
        initialized_ = true;
        backend_ = "campp-omc-npu";
        device_name_ = omc_.device_name();
        return true;
    }

    if (!ort_.init(model_path, std::max(1, num_threads), err)) {
        return false;
    }
    is_npu_ = false;
    initialized_ = true;
    backend_ = "campp-ort-cpu";
    device_name_ = "CPU";
    return true;
}

bool CamppEngine::run_fixed_3s(const std::vector<float>& win_48k, std::vector<float>& out_emb, std::string& err) {
    int num_frames = 0;
    std::vector<float> feats = fbank_.compute(win_48k.data(), win_48k.size(), num_frames);
    if (num_frames != kCamppFixedFrames) {
        err = "Unexpected CAM++ frame count: " + std::to_string(num_frames);
        return false;
    }
    if (is_npu_) {
        if (!omc_.run_campp_fixed3s(feats.data(), out_emb, err)) return false;
    } else {
        if (!ort_.run_campp(feats.data(), num_frames, out_emb, err)) return false;
    }
    l2_normalize_inplace(out_emb);
    return true;
}

SpeakerExtractResult CamppEngine::extract_masked(
    const float* samples,
    size_t count,
    const uint8_t* clean_mask,
    size_t mask_len,
    int frame_hop_samples,
    int sample_rate
) {
    SpeakerExtractResult res;
    std::lock_guard<std::mutex> lock(mu_);
    if (!initialized_) {
        res.error = "CAM++ not initialized";
        return res;
    }
    if (!samples || count < 400) {
        res.error = "Audio too short for CAM++";
        return res;
    }

    const auto t0 = std::chrono::steady_clock::now();
    res.backend = backend_;
    const int sr = sample_rate > 0 ? sample_rate : 16000;

    // 1. Extract non-overlapping clean speech frames (with 5ms Hann crossfade)
    std::vector<float> clean_raw = extract_masked_clean_speech(samples, count, clean_mask, mask_len, frame_hop_samples);
    if (clean_raw.size() < 400) {
        // Entire segment overlapped or silent: fall back to raw slice but flag as low quality
        clean_raw.assign(samples, samples + count);
        res.clean_duration_sec = 0.0;
        res.low_quality = true;
    } else {
        res.clean_duration_sec = static_cast<double>(clean_raw.size()) / static_cast<double>(sr);
        res.low_quality = (res.clean_duration_sec < 0.90);
    }

    // 2. Utterance AGC + soft limiter
    std::vector<float> agc = preprocess_utterance_audio(clean_raw.data(), clean_raw.size());

    // 3. Single or dual (>5s) fixed 3.0s window(s) with symmetric reflect padding for <3s
    const std::vector<std::vector<float>> windows = fit_speaker_windows_3s(agc.data(), agc.size());
    if (windows.empty()) {
        res.error = "Empty CAM++ window";
        return res;
    }

    std::vector<float> accum;
    for (const auto& win : windows) {
        std::vector<float> emb;
        if (!run_fixed_3s(win, emb, res.error)) {
            return res;
        }
        if (accum.empty()) {
            accum = std::move(emb);
        } else if (accum.size() == emb.size()) {
            for (size_t i = 0; i < accum.size(); ++i) {
                accum[i] += emb[i];
            }
        }
    }
    l2_normalize_inplace(accum);
    res.embedding = std::move(accum);
    res.latency_ms = std::chrono::duration_cast<std::chrono::milliseconds>(
        std::chrono::steady_clock::now() - t0
    ).count();
    return res;
}

}  // namespace offline_ai
