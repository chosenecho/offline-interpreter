#include "offline_ai/segmenter_engine.h"

#include <algorithm>
#include <chrono>
#include <cmath>
#include <cstring>

#include "offline_ai/llama_shared.h"

namespace offline_ai {

namespace {

constexpr size_t kSegWindowSamples = 160000;  // 10.0 s @ 16 kHz (pyannote / reverb native chunk)
constexpr int kMaxLocalSpeakers = 3;

struct RawTurn {
    int local_spk = 0;
    int start_frame = 0;
    int end_frame = 0;  // exclusive
};

}  // namespace

bool LocalSegmenterEngine::init(const std::string& onnx_path, int num_threads, std::string& err) {
    std::lock_guard<std::mutex> lock(mu_);
    if (!file_exists(onnx_path)) {
        err = "Segmentation ONNX not found: " + onnx_path;
        return false;
    }
    if (!ort_.init(onnx_path, std::max(1, num_threads), err)) {
        return false;
    }
    backend_ = "ort-neural-seg";
    return true;
}

void LocalSegmenterEngine::release() {
    std::lock_guard<std::mutex> lock(mu_);
    ort_.release();
    backend_ = "none";
}

void LocalSegmenterEngine::morph_close(std::vector<uint8_t>& track, int max_gap_frames) {
    const int n = static_cast<int>(track.size());
    int i = 0;
    while (i < n) {
        if (track[static_cast<size_t>(i)] == 1) {
            ++i;
            continue;
        }
        const int gap_start = i;
        while (i < n && track[static_cast<size_t>(i)] == 0) ++i;
        const int gap_len = i - gap_start;
        if (gap_start > 0 && i < n && gap_len <= max_gap_frames) {
            for (int k = gap_start; k < i; ++k) {
                track[static_cast<size_t>(k)] = 1;
            }
        }
    }
}

void LocalSegmenterEngine::morph_open(std::vector<uint8_t>& track, int min_run_frames) {
    const int n = static_cast<int>(track.size());
    int i = 0;
    while (i < n) {
        if (track[static_cast<size_t>(i)] == 0) {
            ++i;
            continue;
        }
        const int run_start = i;
        while (i < n && track[static_cast<size_t>(i)] == 1) ++i;
        if (i - run_start < min_run_frames) {
            for (int k = run_start; k < i; ++k) {
                track[static_cast<size_t>(k)] = 0;
            }
        }
    }
}

SegmentTurnsResult LocalSegmenterEngine::segment_turns(
    const float* samples,
    size_t count,
    int sample_rate,
    bool streaming_probe
) {
    SegmentTurnsResult res;
    std::lock_guard<std::mutex> lock(mu_);
    if (!samples || count == 0 || backend_ == "none") {
        res.error = "Segmenter not ready";
        return res;
    }

    const auto t0 = std::chrono::steady_clock::now();
    const int sr = sample_rate > 0 ? sample_rate : 16000;
    const size_t used_samples = std::min(count, kSegWindowSamples);

    // Pad to native 10.0s window so both fixed-shape and dynamic ONNX exports work identically
    std::vector<float> padded(kSegWindowSamples, 0.0f);
    std::memcpy(padded.data(), samples, used_samples * sizeof(float));

    std::vector<float> logits;
    int total_frames = 0;
    int num_classes = 0;
    if (!ort_.run_segmentation(padded.data(), kSegWindowSamples, logits, total_frames, num_classes, res.error)) {
        return res;
    }
    res = postprocess_logits(logits, total_frames, num_classes, used_samples, sr, streaming_probe);
    if (!streaming_probe && count > used_samples) {
        if (!res.turns.empty()) {
            res.turns.back().end_sample = static_cast<int>(count);
        }
        res.cut_sample = static_cast<int>(count);
    }
    res.latency_ms = std::chrono::duration_cast<std::chrono::milliseconds>(
        std::chrono::steady_clock::now() - t0
    ).count();
    return res;
}

SegmentTurnsResult LocalSegmenterEngine::postprocess_logits(
    const std::vector<float>& logits, int total_frames, int num_classes,
    size_t used_samples, int sr, bool streaming_probe
) {
    SegmentTurnsResult res;
    if (total_frames <= 0 || num_classes < 2 || sr <= 0 || used_samples == 0 || used_samples > kSegWindowSamples ||
        logits.size() / static_cast<size_t>(num_classes) < static_cast<size_t>(total_frames)) {
        res.error = "Invalid segmentation output shape";
        return res;
    }

    const double samples_per_frame = static_cast<double>(kSegWindowSamples) / static_cast<double>(total_frames);
    const int hop_samples = std::max(1, static_cast<int>(std::llround(samples_per_frame)));
    const double frame_sec = samples_per_frame / static_cast<double>(sr);
    const int valid_frames = std::max(
        1,
        std::min(total_frames, static_cast<int>(std::ceil(static_cast<double>(used_samples) / samples_per_frame)))
    );

    // Decode Powerset 7-class (0:sil, 1:S0, 2:S1, 3:S2, 4:S0+S1, 5:S0+S2, 6:S1+S2)
    // or fallback multi-label sigmoid (C == 3 or 4)
    std::vector<uint8_t> tracks[kMaxLocalSpeakers];
    for (int s = 0; s < kMaxLocalSpeakers; ++s) {
        tracks[s].assign(static_cast<size_t>(valid_frames), 0);
    }

    for (int f = 0; f < valid_frames; ++f) {
        const float* row = logits.data() + static_cast<size_t>(f) * static_cast<size_t>(num_classes);
        if (num_classes == 7) {
            int best = 0;
            for (int c = 1; c < 7; ++c) {
                if (row[c] > row[best]) best = c;
            }
            switch (best) {
                case 1: tracks[0][static_cast<size_t>(f)] = 1; break;
                case 2: tracks[1][static_cast<size_t>(f)] = 1; break;
                case 3: tracks[2][static_cast<size_t>(f)] = 1; break;
                case 4:
                    tracks[0][static_cast<size_t>(f)] = 1;
                    tracks[1][static_cast<size_t>(f)] = 1;
                    break;
                case 5:
                    tracks[0][static_cast<size_t>(f)] = 1;
                    tracks[2][static_cast<size_t>(f)] = 1;
                    break;
                case 6:
                    tracks[1][static_cast<size_t>(f)] = 1;
                    tracks[2][static_cast<size_t>(f)] = 1;
                    break;
                default: break;
            }
        } else {
            const int spks = std::min(kMaxLocalSpeakers, num_classes);
            for (int s = 0; s < spks; ++s) {
                if (row[s] > 0.5f) {
                    tracks[s][static_cast<size_t>(f)] = 1;
                }
            }
        }
    }

    // Morphological smoothing: bridge gaps < 400 ms, drop spikes < 450 ms
    const int close_frames = std::max(1, static_cast<int>(std::llround(0.40 / frame_sec)));
    const int open_frames = std::max(1, static_cast<int>(std::llround(0.45 / frame_sec)));
    for (int s = 0; s < kMaxLocalSpeakers; ++s) {
        morph_close(tracks[s], close_frames);
        morph_open(tracks[s], open_frames);
    }

    // Overlap is a property of the smoothed tracks, not of the raw model label.
    std::vector<uint8_t> overlap(static_cast<size_t>(valid_frames), 0);
    // Assign each active frame to a dominant speaker to form clean chronological turn intervals
    std::vector<int> dominant(static_cast<size_t>(valid_frames), -1);
    int prev_dom = -1;
    for (int f = 0; f < valid_frames; ++f) {
        int active_spk = -1;
        int cnt = 0;
        for (int s = 0; s < kMaxLocalSpeakers; ++s) {
            if (tracks[s][static_cast<size_t>(f)]) {
                active_spk = s;
                cnt++;
            }
        }
        overlap[static_cast<size_t>(f)] = (cnt >= 2);
        if (cnt == 1) {
            dominant[static_cast<size_t>(f)] = active_spk;
            prev_dom = active_spk;
        } else if (cnt >= 2) {
            // During overlap, stick with previous dominant speaker if still active to prevent jitter
            if (prev_dom >= 0 && tracks[prev_dom][static_cast<size_t>(f)]) {
                dominant[static_cast<size_t>(f)] = prev_dom;
            } else {
                dominant[static_cast<size_t>(f)] = active_spk;
                prev_dom = active_spk;
            }
        }
    }

    // Build chronological RawTurns (merging same-speaker runs separated by < 0.90 s silence)
    const int same_spk_merge_gap = std::max(1, static_cast<int>(std::llround(0.90 / frame_sec)));
    const int min_turn_frames = std::max(1, static_cast<int>(std::llround(0.55 / frame_sec)));
    std::vector<RawTurn> raw_turns;
    int f = 0;
    while (f < valid_frames) {
        if (dominant[static_cast<size_t>(f)] < 0) {
            ++f;
            continue;
        }
        const int spk = dominant[static_cast<size_t>(f)];
        const int s_f = f;
        while (f < valid_frames && dominant[static_cast<size_t>(f)] == spk) ++f;
        const int e_f = f;
        if (!raw_turns.empty() && raw_turns.back().local_spk == spk &&
            (s_f - raw_turns.back().end_frame) <= same_spk_merge_gap) {
            raw_turns.back().end_frame = e_f;
        } else {
            raw_turns.push_back({spk, s_f, e_f});
        }
    }

    // Filter out tiny fragments
    std::vector<RawTurn> turns;
    for (const auto& t : raw_turns) {
        if (t.end_frame - t.start_frame >= min_turn_frames) {
            turns.push_back(t);
        }
    }

    const int margin_samples = static_cast<int>(std::llround(0.08 * static_cast<double>(sr)));  // ±80 ms
    auto materialize = [&](const RawTurn& t, int start_sample, int end_sample) -> LocalTurnSegment {
        LocalTurnSegment seg;
        seg.local_speaker = t.local_spk;
        seg.frame_hop_samples = hop_samples;
        seg.start_sample = std::max(0, start_sample);
        seg.end_sample = std::max(seg.start_sample, std::min(static_cast<int>(used_samples), end_sample));

        const int seg_start_f = std::max(0, seg.start_sample / hop_samples);
        const int seg_end_f = std::min(valid_frames, (seg.end_sample + hop_samples - 1) / hop_samples);
        const int mask_len = std::max(1, seg_end_f - seg_start_f);
        seg.clean_mask.assign(static_cast<size_t>(mask_len), 0);

        int active_cnt = 0;
        int clean_cnt = 0;
        int overlap_cnt = 0;
        for (int idx = 0; idx < mask_len; ++idx) {
            const int gf = seg_start_f + idx;
            if (gf >= valid_frames) break;
            if (tracks[t.local_spk][static_cast<size_t>(gf)]) {
                active_cnt++;
                if (!overlap[static_cast<size_t>(gf)]) {
                    seg.clean_mask[static_cast<size_t>(idx)] = 1;
                    clean_cnt++;
                } else {
                    overlap_cnt++;
                }
            }
        }
        seg.clean_duration_sec = static_cast<double>(clean_cnt) * frame_sec;
        seg.overlap_ratio = active_cnt > 0 ? (static_cast<double>(overlap_cnt) / static_cast<double>(active_cnt)) : 0.0;
        return seg;
    };

    // Enforce 100% lossless sample coverage across [0, coverage_end) so Reverb silence frames or
    // filtered <0.55s fragments never silently drop speech before ASR, while clean_mask stays
    // strictly limited to Reverb's non-overlapping speaker-active frames for CAM++.
    auto emit_lossless = [&](size_t emit_count, int coverage_end, bool pad_end_margin) {
        if (emit_count == 0) return;
        std::vector<int> starts(emit_count, 0);
        std::vector<int> ends(emit_count, 0);
        for (size_t i = 0; i < emit_count; ++i) {
            const int raw_s = static_cast<int>(std::llround(turns[i].start_frame * samples_per_frame));
            const int raw_e = static_cast<int>(std::llround(turns[i].end_frame * samples_per_frame));
            starts[i] = std::max(0, raw_s - margin_samples);
            ends[i] = std::min(static_cast<int>(used_samples), raw_e + margin_samples);
        }
        starts[0] = 0;
        for (size_t i = 0; i + 1 < emit_count; ++i) {
            if (ends[i] < starts[i + 1]) {
                const int mid = (ends[i] + starts[i + 1]) / 2;
                ends[i] = std::min(static_cast<int>(used_samples), mid + margin_samples);
                starts[i + 1] = std::max(0, mid - margin_samples);
            }
        }
        const int target_end = std::min(
            static_cast<int>(used_samples),
            coverage_end + (pad_end_margin ? margin_samples : 0)
        );
        if (ends[emit_count - 1] < target_end) {
            ends[emit_count - 1] = target_end;
        }
        for (size_t i = 0; i < emit_count; ++i) {
            res.turns.push_back(materialize(turns[i], starts[i], ends[i]));
        }
    };

    if (streaming_probe) {
        // Preemptive switch check: emit completed pre-switch turn(s) only when
        // prior turn >= 1.50s, trailing speaker active >= 1.40s, AND prior stopped >= 0.50s ago.
        if (turns.size() >= 2) {
            const RawTurn& last = turns.back();
            const RawTurn& prev = turns[turns.size() - 2];
            const double prev_dur_sec = static_cast<double>(prev.end_frame - prev.start_frame) * frame_sec;
            const double new_active_sec = static_cast<double>(last.end_frame - last.start_frame) * frame_sec;
            const double prev_stopped_sec = static_cast<double>(valid_frames - prev.end_frame) * frame_sec;
            if (last.local_spk != prev.local_spk && prev_dur_sec >= 1.50 && new_active_sec >= 1.40 &&
                prev_stopped_sec >= 0.50) {
                res.cut_sample = std::max(
                    0,
                    std::min(static_cast<int>(used_samples),
                             static_cast<int>(std::llround(last.start_frame * samples_per_frame)))
                );
                emit_lossless(turns.size() - 1, res.cut_sample, true);
            }
        }
    } else {
        emit_lossless(turns.size(), static_cast<int>(used_samples), false);
        res.cut_sample = static_cast<int>(used_samples);
    }

    return res;
}

}  // namespace offline_ai
