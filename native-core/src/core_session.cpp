#include "offline_ai/core_session.h"

#include <algorithm>
#include <chrono>
#include <cmath>
#include <cstdio>
#include <fstream>
#include <future>
#include <limits>
#include <sstream>
#include <thread>

#include "offline_ai/audio_dsp.h"
#include "offline_ai/platform_hooks.h"
#include "offline_ai/utf8_utils.h"

namespace offline_ai {

namespace {

constexpr int kSampleRate = 16000;
constexpr size_t kMaxSegmentQueue = 6;
constexpr size_t kFirstStreamHopSamples = 12800;         // 0.8s
constexpr size_t kSteadyStreamHopSamples = 16000;        // 1.0s
constexpr size_t kBusyStreamHopSamples = 24000;          // 1.5s
constexpr int64_t kBusyAsrCooldownMs = 700;
constexpr size_t kWarmSteadyStreamHopSamples = 24000;    // 1.5s
constexpr size_t kWarmBusyStreamHopSamples = 32000;      // 2.0s
constexpr int64_t kWarmBusyAsrCooldownMs = 950;
constexpr double kSoftResetTriggerSec = 10.0;
constexpr double kSoftResetMinShedSec = 6.0;
constexpr double kWarmSoftResetTriggerSec = 8.0;
constexpr double kWarmSoftResetMinShedSec = 5.0;
constexpr size_t kSoftResetMinCarrySamples = 2400;       // 150ms
constexpr double kSoftResetMaxCarrySec = 5.0;
constexpr size_t kMaxLivePartialPushedSamples = 432000;  // 27.0s
constexpr double kMidProbeFallbackNoCommitSec = 6.0;
constexpr int64_t kTtsBackpressureDropMs = 25000;

std::string json_escape(const std::string& s) {
    std::string out;
    out.reserve(s.size() + 8);
    for (unsigned char c : s) {
        switch (c) {
            case '"': out += "\\\""; break;
            case '\\': out += "\\\\"; break;
            case '\b': out += "\\b"; break;
            case '\f': out += "\\f"; break;
            case '\n': out += "\\n"; break;
            case '\r': out += "\\r"; break;
            case '\t': out += "\\t"; break;
            default:
                if (c < 0x20) {
                    char buf[8];
                    std::snprintf(buf, sizeof(buf), "\\u%04x", static_cast<unsigned>(c));
                    out += buf;
                } else {
                    out.push_back(static_cast<char>(c));
                }
                break;
        }
    }
    return out;
}

std::string json_str(const std::string& s) {
    return "\"" + json_escape(s) + "\"";
}

std::string json_opt_str(const std::string& s) {
    return s.empty() ? "null" : json_str(s);
}

std::string json_f64(double v) {
    if (!std::isfinite(v)) return "0";
    char buf[48];
    std::snprintf(buf, sizeof(buf), "%.3f", v);
    return buf;
}

int64_t percentile_i64(const std::vector<int64_t>& sorted_asc, double ratio) {
    if (sorted_asc.empty()) return 0;
    const int idx = std::min<int>(
        static_cast<int>(sorted_asc.size()) - 1,
        std::max<int>(0, static_cast<int>(std::ceil(static_cast<double>(sorted_asc.size()) * ratio)) - 1)
    );
    return sorted_asc[static_cast<size_t>(idx)];
}

std::string strip_leading_duplicate_word(const std::string& committed_trim, const std::string& tail_clean) {
    if (committed_trim.empty() || tail_clean.empty()) return tail_clean;
    // Extract trailing [A-Za-z0-9]+ from committed_trim
    int end = static_cast<int>(committed_trim.size()) - 1;
    while (end >= 0 && !std::isalnum(static_cast<unsigned char>(committed_trim[static_cast<size_t>(end)]))) {
        --end;
    }
    if (end < 0) return tail_clean;
    int start = end;
    while (start > 0 && std::isalnum(static_cast<unsigned char>(committed_trim[static_cast<size_t>(start - 1)]))) {
        --start;
    }
    const std::string last_word = utf8::ascii_tolower(
        committed_trim.substr(static_cast<size_t>(start), static_cast<size_t>(end - start + 1))
    );

    size_t lead_end = 0;
    while (lead_end < tail_clean.size() && std::isalnum(static_cast<unsigned char>(tail_clean[lead_end]))) {
        ++lead_end;
    }
    if (lead_end == 0 || lead_end >= tail_clean.size()) return tail_clean;
    const std::string lead_word = utf8::ascii_tolower(tail_clean.substr(0, lead_end));
    if (lead_word != last_word) return tail_clean;

    size_t after = lead_end;
    while (after < tail_clean.size()) {
        const char ch = tail_clean[after];
        if (ch == '.' || ch == ',' || ch == '!' || ch == '?' || ch == ';' || ch == ':' ||
            ch == ' ' || ch == '\t' || ch == '\n' || ch == '\r') {
            ++after;
        } else {
            break;
        }
    }
    if (after == lead_end) return tail_clean;
    return utf8::trim(tail_clean.substr(after));
}

}  // namespace

CoreSession::CoreSession(
    std::shared_ptr<AudioInputAdapter> audio_in,
    std::shared_ptr<AudioOutputAdapter> audio_out,
    InferenceScheduler* scheduler
)
    : audio_in_(std::move(audio_in)),
      audio_out_(std::move(audio_out)),
      scheduler_(scheduler ? scheduler : &InferenceScheduler::instance()) {}

CoreSession::~CoreSession() {
    release_all();
}

int64_t CoreSession::now_epoch_ms() {
    return std::chrono::duration_cast<std::chrono::milliseconds>(
        std::chrono::system_clock::now().time_since_epoch()
    ).count();
}

void CoreSession::set_event_callback(SessionEventCallback cb) {
    std::lock_guard<std::mutex> lk(event_mu_);
    event_cb_ = std::move(cb);
}

void CoreSession::emit_event(const std::string& type, const std::string& payload) {
    SessionEventCallback cb;
    {
        std::lock_guard<std::mutex> lk(event_mu_);
        cb = event_cb_;
    }
    if (cb) {
        cb({type, payload});
    }
}

void CoreSession::emit_subtitles_snapshot() {
    std::string json;
    {
        std::lock_guard<std::mutex> lk(state_mu_);
        json = serialize_subtitles_json(assembler_.subtitles());
    }
    emit_event("subtitles", json);
}

void CoreSession::emit_speakers_snapshot() {
    std::string json;
    {
        std::lock_guard<std::mutex> lk(state_mu_);
        json = serialize_speakers_json(clusterer_.profile_list());
    }
    emit_event("speakers", json);
}

void CoreSession::emit_engine_status() {
    const CoreEngineStatus st = engine_status();
    emit_event("engineStatus", serialize_engine_status_json(st));
}

bool CoreSession::is_thermal_warm_locked() const {
    return config_.thermal_tier == "WARM";
}

bool CoreSession::is_thermal_hot_locked() const {
    return config_.thermal_tier == "HOT";
}

bool CoreSession::owns_epoch_locked(int64_t epoch) const {
    return running_ && epoch == run_epoch_;
}

CoreEngineStatus CoreSession::init_core_models(const CoreModelConfig& cfg) {
    wait_for_inference_idle();

    // 1. Silero-VAD v5
    {
        std::lock_guard<std::mutex> vlk(vad_mu_);
        std::string vad_err;
        if (!cfg.vad_onnx_path.empty()) {
            vad_.init_silero(cfg.vad_onnx_path, vad_err);
        } else {
            vad_.release_silero();
        }
    }

    // 2. Qwen3-ASR
    std::shared_ptr<Qwen3AsrEngine> new_asr;
    std::string asr_label = "未下载 Qwen3-ASR 模型";
    if ((!cfg.asr_encoder_onnx_path.empty() || !cfg.asr_encoder_omc_path.empty()) &&
        !cfg.asr_llm_gguf_path.empty()) {
        auto eng = std::make_shared<Qwen3AsrEngine>();
        std::string err;
        if (eng->init(
                cfg.asr_encoder_onnx_path,
                cfg.asr_llm_gguf_path,
                cfg.asr_decode_threads,
                cfg.asr_prefill_threads,
                err,
                cfg.asr_encoder_omc_path,
                cfg.asr_encoder_cache_dir)) {
            asr_label = "Qwen3-ASR (" + eng->encoder_backend() + " + " + eng->llm_backend() + ")";
            new_asr = std::move(eng);
        } else {
            asr_label = "加载失败: " + err;
        }
    }

    // 3. CAM++ speaker (prefer NPU .omc, fallback to CPU .onnx)
    std::shared_ptr<CamppEngine> new_campp;
    std::string spk_label = "未下载 CAM++ 模型";
    if (!cfg.campp_omc_path.empty()) {
        auto eng = std::make_shared<CamppEngine>();
        std::string err;
        if (eng->init(cfg.campp_omc_path, cfg.campp_cache_dir, true, 2, err)) {
            spk_label = "CAM++ NPU (" + eng->device_name() + ")";
            new_campp = std::move(eng);
        } else {
            log_warn("CoreSession", "CAM++ NPU init skipped: %s", err.c_str());
        }
    }
    if (!new_campp && !cfg.campp_onnx_path.empty()) {
        auto eng = std::make_shared<CamppEngine>();
        std::string err;
        if (eng->init(cfg.campp_onnx_path, "", false, 2, err)) {
            spk_label = "CAM++ CPU (ORT)";
            new_campp = std::move(eng);
        } else {
            spk_label = "加载失败: " + err;
        }
    }

    // 4. Hy-MT3-1.8B Translator
    std::shared_ptr<TranslatorEngine> new_mt;
    std::string mt_label = "未下载 Hy-MT3 模型";
    if (!cfg.translator_gguf_path.empty()) {
        auto eng = std::make_shared<TranslatorEngine>();
        std::string err;
        if (eng->init(
                cfg.translator_gguf_path,
                cfg.translator_decode_threads,
                cfg.translator_prefill_threads,
                cfg.translator_ctx_len,
                err)) {
            mt_label = "Hy-MT3-1.8B Q4_K_M (" + eng->backend() + ")";
            new_mt = std::move(eng);
        } else {
            mt_label = "加载失败: " + err;
        }
    }

    CoreEngineStatus status;
    {
        std::lock_guard<std::mutex> lk(state_mu_);
        asr_ = std::move(new_asr);
        campp_ = std::move(new_campp);
        translator_ = std::move(new_mt);
        {
            std::lock_guard<std::mutex> vlk(vad_mu_);
            engine_status_.segmenter_backend = vad_.backend_label();
        }
        engine_status_.asr_backend = asr_label;
        engine_status_.speaker_backend = spk_label;
        engine_status_.translator_backend = mt_label;
        engine_status_.asr_ready = (asr_ != nullptr);
        engine_status_.speaker_ready = (campp_ != nullptr);
        engine_status_.translator_ready = (translator_ != nullptr);
        status = engine_status_;
    }

    log_info("CoreSession", "Engines: seg=%s | asr=%s | spk=%s | mt=%s | tts=%s",
             status.segmenter_backend.c_str(), status.asr_backend.c_str(),
             status.speaker_backend.c_str(), status.translator_backend.c_str(),
             status.tts_backend.c_str());
    emit_engine_status();
    return status;
}

CoreEngineStatus CoreSession::init_tts_model(const TtsModelConfig& cfg) {
    cancel_playback();
    std::shared_ptr<Qwen3TtsEngine> new_tts;
    std::string tts_label = "未下载（Qwen3-TTS）";

    if (!cfg.talker_gguf_path.empty() && !cfg.cp_gguf_path.empty() &&
        !cfg.tables_bin_path.empty() && !cfg.decoder_onnx_path.empty() &&
        !cfg.vocab_json_path.empty() && !cfg.merges_txt_path.empty()) {
        auto eng = std::make_shared<Qwen3TtsEngine>();
        std::string err;
        if (eng->init(
                cfg.talker_gguf_path,
                cfg.cp_gguf_path,
                cfg.tables_bin_path,
                cfg.decoder_onnx_path,
                cfg.vocab_json_path,
                cfg.merges_txt_path,
                cfg.decode_threads,
                cfg.prefill_threads,
                cfg.decoder_threads,
                err,
                cfg.decoder_omc_path)) {
            tts_label = "Qwen3-TTS-12Hz-0.6B (" + eng->backend_label() + ")";
            new_tts = std::move(eng);
        } else {
            tts_label = "初始化失败";
            log_warn("CoreSession", "Qwen3-TTS init failed: %s", err.c_str());
        }
    }

    CoreEngineStatus status;
    {
        std::lock_guard<std::mutex> lk(state_mu_);
        tts_ = std::move(new_tts);
        engine_status_.tts_backend = tts_label;
        engine_status_.tts_ready = (tts_ != nullptr && tts_->is_ready());
        status = engine_status_;
    }
    log_info("CoreSession", "Engines: seg=%s | asr=%s | spk=%s | mt=%s | tts=%s",
             status.segmenter_backend.c_str(), status.asr_backend.c_str(),
             status.speaker_backend.c_str(), status.translator_backend.c_str(),
             status.tts_backend.c_str());
    emit_engine_status();
    return status;
}

CoreEngineStatus CoreSession::engine_status() const {
    std::lock_guard<std::mutex> lk(state_mu_);
    return engine_status_;
}

void CoreSession::release_all() {
    stop();
    wait_for_inference_idle();
    cancel_playback();
    {
        std::lock_guard<std::mutex> vlk(vad_mu_);
        vad_.release_silero();
    }
    std::lock_guard<std::mutex> lk(state_mu_);
    if (asr_) { asr_->release(); asr_.reset(); }
    if (campp_) { campp_->release(); campp_.reset(); }
    if (translator_) { translator_->release(); translator_.reset(); }
    if (tts_) { tts_->release(); tts_.reset(); }
    engine_status_ = CoreEngineStatus{};
}

void CoreSession::update_config(const SessionConfig& cfg) {
    bool need_cancel_tts = false;
    bool need_emit_subs = false;
    bool vad_preset_changed = false;
    {
        std::lock_guard<std::mutex> lk(state_mu_);
        const std::string new_hw = utf8::trim(cfg.hotwords_csv);
        if (config_.hotwords_csv != new_hw) {
            last_recognition_notice_.clear();
            ++hotword_revision_;
        }
        if (config_.vad_preset_id != cfg.vad_preset_id) {
            vad_preset_changed = true;
        }
        if ((cfg.muted && !config_.muted) || (cfg.thermal_tier == "HOT" && config_.thermal_tier != "HOT")) {
            need_cancel_tts = true;
        }
        if (config_.ui_preview_suppressed && !cfg.ui_preview_suppressed) {
            need_emit_subs = true;
        }
        config_ = cfg;
        config_.hotwords_csv = new_hw;
        config_.locked_source_lang = normalize_source_lang_lock(cfg.locked_source_lang);
    }
    if (vad_preset_changed) {
        std::string new_seg_label;
        {
            std::lock_guard<std::mutex> vlk(vad_mu_);
            vad_.set_preset(VadPresetConfig::from_id(cfg.vad_preset_id));
            new_seg_label = vad_.backend_label();
        }
        {
            std::lock_guard<std::mutex> lk(state_mu_);
            engine_status_.segmenter_backend = new_seg_label;
        }
        emit_engine_status();
    }
    if (need_cancel_tts) cancel_playback();
    if (need_emit_subs) emit_subtitles_snapshot();
}

void CoreSession::set_self_voiceprints(const std::vector<std::vector<float>>& anchors) {
    std::lock_guard<std::mutex> lk(state_mu_);
    self_anchors_ = anchors;
}

void CoreSession::set_ui_preview_suppressed(bool suppressed) {
    bool emit_now = false;
    {
        std::lock_guard<std::mutex> lk(state_mu_);
        if (config_.ui_preview_suppressed == suppressed) return;
        config_.ui_preview_suppressed = suppressed;
        emit_now = !suppressed;
    }
    if (emit_now) emit_subtitles_snapshot();
}

void CoreSession::set_thermal_tier(const std::string& tier) {
    bool cancel_now = false;
    {
        std::lock_guard<std::mutex> lk(state_mu_);
        config_.thermal_tier = tier;
        if (tier == "HOT") cancel_now = true;
    }
    if (cancel_now) cancel_playback();
}

void CoreSession::handle_memory_pressure(bool severe) {
    std::shared_ptr<TranslatorEngine> mt;
    {
        std::lock_guard<std::mutex> lk(state_mu_);
        mt = translator_;
    }
    if (mt) mt->clear_cache();
    if (severe) cancel_playback();
}

AudioRouteStatus CoreSession::query_route_info() const {
    if (audio_in_) return audio_in_->query_route_info();
    return {};
}

bool CoreSession::start_mic(const std::string& /*session_id*/) {
    int64_t epoch = 0;
    int64_t capture = 0;
    {
        std::lock_guard<std::mutex> lk(state_mu_);
        if (running_) return true;
        ++run_epoch_;
        ++capture_serial_;
        epoch = run_epoch_;
        capture = capture_serial_;
        running_ = true;
        paused_ = false;
        segment_queue_.clear();
        active_utt_.reset();
        active_streaming_seg_id_ = 0;
        probe_owner_ = 0;
        assembler_.cancel_held();
        assembler_.reset_timing();
        last_recognition_notice_.clear();
    }
    {
        std::lock_guard<std::mutex> vlk(vad_mu_);
        vad_.reset();
    }

    if (!audio_in_) {
        return true;
    }

    const bool ok = audio_in_->start_capture([this, epoch, capture](const float* pcm, size_t n) {
        {
            std::lock_guard<std::mutex> lk(state_mu_);
            if (!running_ || paused_ || run_epoch_ != epoch || capture_serial_ != capture) {
                return;
            }
        }
        push_audio(pcm, n);
    });

    if (!ok) {
        std::lock_guard<std::mutex> lk(state_mu_);
        if (run_epoch_ == epoch) {
            running_ = false;
            paused_ = false;
        }
        return false;
    }
    return true;
}

bool CoreSession::set_paused(bool paused) {
    int64_t epoch = 0;
    int64_t capture = 0;
    std::optional<Utterance> flushed_held;
    {
        std::lock_guard<std::mutex> lk(state_mu_);
        if (!running_) return false;
        if (paused_ == paused) return true;
        epoch = run_epoch_;
        if (paused) {
            paused_ = true;
            ++capture_serial_;
            capture = capture_serial_;
            smoothed_level_ = 0.0f;
            flushed_held = assembler_.flush_held();
        }
    }

    if (paused) {
        cancel_playback();
        emit_event("audioLevel", "0");
        if (flushed_held.has_value()) {
            enqueue_translation(*flushed_held);
        }
        if (audio_in_) {
            if (!audio_in_->stop_capture()) {
                return false;
            }
        }
        // Drain streaming pause tail
        std::vector<float> tail_pcm;
        {
            std::lock_guard<std::mutex> vlk(vad_mu_);
            tail_pcm = vad_.drain_pause_tail();
        }
        {
            std::lock_guard<std::mutex> lk(state_mu_);
            if (run_epoch_ == epoch) {
                const int ended_id = active_streaming_seg_id_ > 0 ? active_streaming_seg_id_ : segment_counter_++;
                active_streaming_seg_id_ = 0;
                probe_owner_ = 0;
                std::optional<SpeechSegment> tail_seg;
                if (!tail_pcm.empty()) {
                    const int64_t now = now_epoch_ms();
                    const int64_t dur_ms = static_cast<int64_t>(
                        std::llround((static_cast<double>(tail_pcm.size()) / kSampleRate) * 1000.0)
                    );
                    SpeechSegment s;
                    s.segment_id = ended_id;
                    s.run_epoch = epoch;
                    s.capture_serial = capture;
                    s.start_ms = std::max<int64_t>(0, now - dur_ms);
                    s.end_ms = now;
                    s.samples = std::move(tail_pcm);
                    s.cause = "pause";
                    s.pause_tail = true;
                    tail_seg = std::move(s);
                }
                auto live = active_utt_;
                active_utt_.reset();
                if (live) {
                    live->ended = true;
                    enqueue_final_item_locked({std::move(tail_seg), std::move(live), false});
                } else if (tail_seg.has_value()) {
                    enqueue_final_item_locked({std::move(tail_seg), nullptr, false});
                }
            }
        }
        kick_segments();
        return true;
    }

    // Resume
    {
        std::lock_guard<std::mutex> vlk(vad_mu_);
        vad_.reset();
    }
    {
        std::lock_guard<std::mutex> lk(state_mu_);
        if (!running_ || run_epoch_ != epoch) return false;
        ++capture_serial_;
        capture = capture_serial_;
    }
    if (audio_in_) {
        const bool ok = audio_in_->start_capture([this, epoch, capture](const float* pcm, size_t n) {
            {
                std::lock_guard<std::mutex> lk(state_mu_);
                if (!running_ || paused_ || run_epoch_ != epoch || capture_serial_ != capture) {
                    return;
                }
            }
            push_audio(pcm, n);
        });
        if (!ok) return false;
    }
    std::lock_guard<std::mutex> lk(state_mu_);
    if (run_epoch_ == epoch && capture_serial_ == capture) {
        paused_ = false;
        return true;
    }
    return false;
}

bool CoreSession::stop() {
    bool subs_changed = false;
    std::shared_ptr<Qwen3AsrEngine> asr_ref;
    {
        std::lock_guard<std::mutex> lk(state_mu_);
        ++run_epoch_;
        ++capture_serial_;
        running_ = false;
        paused_ = false;
        smoothed_level_ = 0.0f;
        segment_queue_.clear();
        active_streaming_seg_id_ = 0;
        probe_owner_ = 0;
        if (active_utt_) {
            active_utt_->ended = true;
            active_utt_->pending_pcm.clear();
            active_utt_->audio_pcm.clear();
            subs_changed = active_utt_->active_card_has_sentences
                               ? assembler_.finish_live_card(active_utt_->item_id)
                               : assembler_.discard_live_partial(active_utt_->item_id);
            active_utt_.reset();
        }
        assembler_.cancel_held();
        assembler_.reset_timing();
        asr_ref = asr_;
    }
    {
        std::lock_guard<std::mutex> vlk(vad_mu_);
        vad_.reset();
    }
    if (asr_ref) {
        scheduler_->submit(InferenceScheduler::Lane::Asr, InferenceScheduler::Priority::Critical,
                           "AsrStreamReset", [asr_ref](const InferenceScheduler::TaskContext&) {
                               asr_ref->stream_reset(0);
                           });
    }
    cancel_playback();
    if (subs_changed) emit_subtitles_snapshot();
    emit_event("backpressure", "false");
    emit_event("audioLevel", "0");
    if (audio_in_) {
        return audio_in_->stop_capture();
    }
    return true;
}

void CoreSession::cancel_pending_capture() {
    if (audio_in_) audio_in_->cancel_pending_capture();
}

void CoreSession::wait_for_inference_idle() {
    std::unique_lock<std::mutex> lk(state_mu_);
    idle_cv_.wait(lk, [&]() {
        return !live_partial_in_flight_ &&
               !processing_in_flight_ &&
               segment_queue_.empty() &&
               probe_in_flight_ == 0 &&
               mt_in_flight_ == 0;
    });
}

void CoreSession::flush_held_now() {
    std::optional<Utterance> flushed;
    {
        std::lock_guard<std::mutex> lk(state_mu_);
        flushed = assembler_.flush_held();
    }
    if (flushed.has_value()) {
        enqueue_translation(*flushed);
    }
}

void CoreSession::push_audio(const float* pcm, size_t n_samples) {
    if (!pcm || n_samples == 0) return;

    // 1. Smoothed audio RMS level (~22 Hz)
    double sum_sq = 0.0;
    for (size_t i = 0; i < n_samples; i += 2) {
        const double s = pcm[i];
        sum_sq += s * s;
    }
    const double rms = std::sqrt((sum_sq * 2.0) / static_cast<double>(n_samples));
    const float normalized = static_cast<float>(std::min(1.0, std::max(0.0, (rms - 0.004) * 9.5)));
    bool emit_level = false;
    float level_val = 0.0f;
    bool allow_probe = false;
    int64_t epoch = 0;
    int64_t capture = 0;
    std::optional<Utterance> expired_held;
    const int64_t now_ms = now_epoch_ms();
    {
        std::lock_guard<std::mutex> lk(state_mu_);
        if (!running_ || paused_) return;
        epoch = run_epoch_;
        capture = capture_serial_;
        const float alpha = normalized > smoothed_level_ ? 0.55f : 0.22f;
        smoothed_level_ = smoothed_level_ * (1.0f - alpha) + normalized * alpha;
        if (now_ms - last_level_emit_ms_ >= 45) {
            last_level_emit_ms_ = now_ms;
            emit_level = true;
            level_val = smoothed_level_;
        }
        allow_probe = (campp_ != nullptr && config_.multi_speaker_enabled && probe_owner_ == 0);
        expired_held = assembler_.flush_held_if_expired(now_ms);
    }
    if (emit_level) {
        char buf[32];
        std::snprintf(buf, sizeof(buf), "%.4f", level_val);
        emit_event("audioLevel", buf);
    }
    if (expired_held.has_value()) {
        enqueue_translation(*expired_held);
    }

    // 2. Silero-VAD v5 streaming endpoint frame tick
    EndpointTickResult tick;
    int64_t win_ver = 0;
    int64_t win_head = 0;
    {
        std::lock_guard<std::mutex> vlk(vad_mu_);
        tick = vad_.accept_endpoint_frame(pcm, n_samples, allow_probe);
        win_ver = vad_.window_version();
        win_head = vad_.window_head();
    }

    bool kick_partial = false;
    bool kick_seg = false;
    bool do_probe = false;
    int probe_seg_id = 0;
    std::vector<float> probe_audio;

    {
        std::lock_guard<std::mutex> lk(state_mu_);
        if (!owns_epoch_locked(epoch) || capture_serial_ != capture) return;

        if (tick.started && !tick.pre_roll_audio.empty()) {
            const int seg_id = segment_counter_++;
            active_streaming_seg_id_ = seg_id;
            handle_utterance_start_locked(seg_id, epoch, capture, tick.pre_roll_audio);
            return;
        }
        if (!tick.live_frame.empty() && active_streaming_seg_id_ > 0) {
            handle_utterance_audio_locked(active_streaming_seg_id_, tick.live_frame.data(), tick.live_frame.size());
            kick_partial = true;
        }
        if (tick.ended) {
            probe_owner_ = 0;
            const int ended_id = active_streaming_seg_id_ > 0 ? active_streaming_seg_id_ : segment_counter_++;
            active_streaming_seg_id_ = 0;
            const int64_t remain_ms = !tick.remainder_start.empty()
                ? static_cast<int64_t>(std::llround((static_cast<double>(tick.remainder_start.size()) / kSampleRate) * 1000.0))
                : 0;
            std::optional<SpeechSegment> seg;
            if (!tick.end_audio.empty()) {
                const int64_t end_ms = std::max<int64_t>(0, now_epoch_ms() - remain_ms);
                const int64_t dur_ms = static_cast<int64_t>(
                    std::llround((static_cast<double>(tick.end_audio.size()) / kSampleRate) * 1000.0)
                );
                SpeechSegment s;
                s.segment_id = ended_id;
                s.run_epoch = epoch;
                s.capture_serial = capture;
                s.start_ms = std::max<int64_t>(0, end_ms - dur_ms);
                s.end_ms = end_ms;
                s.samples = std::move(tick.end_audio);
                s.cause = tick.end_cause.empty() ? "silence" : tick.end_cause;
                s.pause_tail = false;
                seg = std::move(s);
            }
            const bool had_valley = !tick.remainder_start.empty();
            handle_utterance_end_locked(ended_id, std::move(seg), had_valley);
            kick_seg = true;
            if (!tick.remainder_start.empty()) {
                const int next_id = segment_counter_++;
                active_streaming_seg_id_ = next_id;
                handle_utterance_start_locked(next_id, epoch, capture, tick.remainder_start);
            }
        } else if (!tick.probe_audio.empty() && probe_owner_ == 0 && active_streaming_seg_id_ > 0) {
            bool skip_probe = false;
            if (active_utt_) {
                if (active_utt_->committer.committed_count() > 0) {
                    skip_probe = true;
                } else {
                    const double audio_sec = static_cast<double>(tick.probe_audio.size()) / kSampleRate;
                    if (audio_sec - active_utt_->last_commit_audio_sec < kMidProbeFallbackNoCommitSec) {
                        skip_probe = true;
                    }
                }
            }
            if (!skip_probe) {
                do_probe = true;
                probe_seg_id = active_streaming_seg_id_;
                probe_audio = std::move(tick.probe_audio);
            }
        }
    }

    if (kick_seg) kick_segments();
    else if (kick_partial) maybe_kick_live_partial();
    if (do_probe) {
        kick_mid_stream_probe(probe_seg_id, epoch, capture, win_ver, win_head, std::move(probe_audio));
    }
}

void CoreSession::handle_utterance_start_locked(
    int segment_id,
    int64_t epoch,
    int64_t capture,
    const std::vector<float>& pre_roll
) {
    if (active_utt_) {
        auto stale = active_utt_;
        active_utt_.reset();
        stale->ended = true;
        if (stale->active_card_has_sentences) assembler_.finish_live_card(stale->item_id);
        else assembler_.discard_live_partial(stale->item_id);
        if (stale->native_stream_id > 0 && asr_) {
            auto asr_ref = asr_;
            const int64_t sid = stale->native_stream_id;
            scheduler_->submit(InferenceScheduler::Lane::Asr, InferenceScheduler::Priority::Critical,
                               "AsrResetStale", [asr_ref, sid](const InferenceScheduler::TaskContext&) {
                                   asr_ref->stream_reset(sid);
                               });
        }
    }
    auto u = std::make_shared<LiveUtteranceState>();
    u->segment_id = segment_id;
    u->item_id = assembler_.allocate_record_id();
    u->run_epoch = epoch;
    u->capture_serial = capture;
    u->locked_lang = config_.locked_source_lang;
    u->hotwords_csv = config_.hotwords_csv;
    u->hotword_revision = hotword_revision_;
    u->pending_pcm = pre_roll;
    u->audio_pcm = pre_roll;
    u->committer = SentenceCommitter(segment_id);
    const int64_t pre_roll_ms = static_cast<int64_t>(
        std::llround((static_cast<double>(pre_roll.size()) / kSampleRate) * 1000.0)
    );
    u->started_at_ms = std::max<int64_t>(0, now_epoch_ms() - pre_roll_ms);
    active_utt_ = std::move(u);
}

void CoreSession::handle_utterance_audio_locked(int segment_id, const float* frame, size_t n) {
    if (!active_utt_ || active_utt_->segment_id != segment_id || active_utt_->ended) return;
    active_utt_->pending_pcm.insert(active_utt_->pending_pcm.end(), frame, frame + n);
    active_utt_->audio_pcm.insert(active_utt_->audio_pcm.end(), frame, frame + n);
}

void CoreSession::handle_utterance_end_locked(
    int segment_id,
    std::optional<SpeechSegment> seg,
    bool had_valley_split
) {
    if (active_utt_ && active_utt_->segment_id == segment_id) {
        auto live = active_utt_;
        active_utt_.reset();
        live->ended = true;
        live->had_valley_split = had_valley_split;
        enqueue_final_item_locked({std::move(seg), std::move(live), false});
        return;
    }
    if (seg.has_value()) {
        enqueue_final_item_locked({std::move(seg), nullptr, false});
    }
}

void CoreSession::enqueue_final_item_locked(PendingFinalItem item) {
    const int64_t epoch = item.segment.has_value()
                              ? item.segment->run_epoch
                              : (item.live ? item.live->run_epoch : -1);
    if (!owns_epoch_locked(epoch)) return;

    const bool is_pause_tail = item.segment.has_value() && item.segment->pause_tail;
    if (segment_queue_.size() >= kMaxSegmentQueue) {
        int replace = -1;
        for (size_t i = 0; i < segment_queue_.size(); ++i) {
            if (!segment_queue_[i].segment.has_value() || !segment_queue_[i].segment->pause_tail) {
                replace = static_cast<int>(i);
                break;
            }
        }
        if (replace >= 0) {
            auto evicted = std::move(segment_queue_[static_cast<size_t>(replace)]);
            segment_queue_.erase(segment_queue_.begin() + replace);
            if (evicted.live) assembler_.discard_live_partial(evicted.live->item_id);
        } else if (!is_pause_tail) {
            if (item.live) assembler_.discard_live_partial(item.live->item_id);
            return;
        }
    }
    segment_queue_.push_back(std::move(item));
}

size_t CoreSession::current_partial_hop_samples_locked(const LiveUtteranceState& live) const {
    if (live.steps_completed == 0) return kFirstStreamHopSamples;
    const bool warm = is_thermal_warm_locked();
    if (mt_in_flight_ > 0) {
        return warm ? kWarmBusyStreamHopSamples : kBusyStreamHopSamples;
    }
    return warm ? kWarmSteadyStreamHopSamples : kSteadyStreamHopSamples;
}

int64_t CoreSession::current_busy_cooldown_ms_locked() const {
    return is_thermal_warm_locked() ? kWarmBusyAsrCooldownMs : kBusyAsrCooldownMs;
}

void CoreSession::maybe_kick_live_partial() {
    std::shared_ptr<LiveUtteranceState> live;
    {
        std::lock_guard<std::mutex> lk(state_mu_);
        if (!active_utt_ || active_utt_->ended || live_partial_in_flight_ || processing_in_flight_ ||
            !segment_queue_.empty() || !asr_ || is_thermal_hot_locked() ||
            !owns_epoch_locked(active_utt_->run_epoch)) {
            return;
        }
        if ((active_utt_->stream_base_sample + active_utt_->pushed_samples) >= kMaxLivePartialPushedSamples) {
            return;
        }
        const size_t needed = current_partial_hop_samples_locked(*active_utt_);
        const size_t new_pending = active_utt_->pending_pcm.size() > active_utt_->pending_carry_samples
                                       ? (active_utt_->pending_pcm.size() - active_utt_->pending_carry_samples)
                                       : 0;
        if (new_pending < needed) return;
        if (mt_in_flight_ > 0 && active_utt_->last_step_end_wall_ms > 0 &&
            (now_epoch_ms() - active_utt_->last_step_end_wall_ms) < current_busy_cooldown_ms_locked()) {
            return;
        }
        live_partial_in_flight_ = true;
        live = active_utt_;
    }

    scheduler_->submit(InferenceScheduler::Lane::Asr, InferenceScheduler::Priority::High,
                       "CoreLivePartial", [this, live](const InferenceScheduler::TaskContext&) {
                           run_single_live_partial(live);
                           bool has_segs = false;
                           {
                               std::lock_guard<std::mutex> lk(state_mu_);
                               live->last_step_end_wall_ms = now_epoch_ms();
                               live_partial_in_flight_ = false;
                               has_segs = !segment_queue_.empty();
                           }
                           idle_cv_.notify_all();
                           if (has_segs) kick_segments();
                           else maybe_kick_live_partial();
                       });
}

void CoreSession::kick_segments() {
    {
        std::lock_guard<std::mutex> lk(state_mu_);
        if (processing_in_flight_ || segment_queue_.empty()) return;
        processing_in_flight_ = true;
    }
    scheduler_->submit(InferenceScheduler::Lane::Asr, InferenceScheduler::Priority::Critical,
                       "CoreDrainSegments", [this](const InferenceScheduler::TaskContext&) {
                           drain_segment_queue();
                           bool more_segs = false;
                           {
                               std::lock_guard<std::mutex> lk(state_mu_);
                               processing_in_flight_ = false;
                               more_segs = !segment_queue_.empty();
                           }
                           idle_cv_.notify_all();
                           if (more_segs) kick_segments();
                           else maybe_kick_live_partial();
                       });
}

void CoreSession::kick_mid_stream_probe(
    int seg_id,
    int64_t epoch,
    int64_t capture,
    int64_t win_ver,
    int64_t win_head,
    std::vector<float> probe_audio
) {
    int64_t ticket = 0;
    std::shared_ptr<CamppEngine> campp_ref;
    SpeakerClusterer clusterer_copy;
    bool multi_spk = false;
    {
        std::lock_guard<std::mutex> lk(state_mu_);
        if (!campp_ || !config_.multi_speaker_enabled || probe_owner_ != 0) return;
        ticket = ++next_probe_id_;
        probe_owner_ = ticket;
        ++probe_in_flight_;
        campp_ref = campp_;
        clusterer_copy = clusterer_;
        multi_spk = config_.multi_speaker_enabled;
    }

    const auto lane = campp_ref->is_npu() ? InferenceScheduler::Lane::Npu : InferenceScheduler::Lane::Io;
    scheduler_->submit(lane, InferenceScheduler::Priority::Normal, "CoreMidProbe",
        [this, seg_id, epoch, capture, win_ver, win_head, ticket, multi_spk,
         clusterer_copy = std::move(clusterer_copy), campp_ref,
         probe_audio = std::move(probe_audio)](const InferenceScheduler::TaskContext&) mutable {
            auto extractor = [&](const float* p, size_t n) -> SpeakerExtractOut {
                const auto r = campp_ref->extract_masked(p, n, nullptr, 0, 270, kSampleRate);
                return {r.embedding, static_cast<float>(r.clean_duration_sec), r.low_quality,
                        r.error.empty() && !r.embedding.empty()};
            };
            const size_t cut_sample = SpeakerSwitchAnalyzer::probe_mid_stream_speaker_switch(
                multi_spk, clusterer_copy, probe_audio.data(), probe_audio.size(), extractor
            );

            bool kick_seg = false;
            if (cut_sample > 0 && cut_sample < probe_audio.size()) {
                std::vector<float> remain;
                bool vad_still_same = false;
                {
                    std::lock_guard<std::mutex> vlk(vad_mu_);
                    if (vad_.window_version() == win_ver && vad_.window_head() == win_head) {
                        vad_.consume_prefix(cut_sample);
                        remain = vad_.peek_ring_copy();
                        vad_still_same = true;
                    }
                }
                if (vad_still_same) {
                    std::lock_guard<std::mutex> lk(state_mu_);
                    if (owns_epoch_locked(epoch) && capture_serial_ == capture &&
                        probe_owner_ == ticket && active_streaming_seg_id_ == seg_id) {
                        const int64_t remain_ms = static_cast<int64_t>(
                            std::llround((static_cast<double>(remain.size()) / kSampleRate) * 1000.0)
                        );
                        const int64_t end_ms = std::max<int64_t>(0, now_epoch_ms() - remain_ms);
                        const int64_t dur_ms = static_cast<int64_t>(
                            std::llround((static_cast<double>(cut_sample) / kSampleRate) * 1000.0)
                        );
                        SpeechSegment first_seg;
                        first_seg.segment_id = seg_id;
                        first_seg.run_epoch = epoch;
                        first_seg.capture_serial = capture;
                        first_seg.start_ms = std::max<int64_t>(0, end_ms - dur_ms);
                        first_seg.end_ms = end_ms;
                        first_seg.samples.assign(probe_audio.begin(),
                                                 probe_audio.begin() + static_cast<ptrdiff_t>(cut_sample));
                        first_seg.cause = "speakerSwitch";
                        first_seg.pause_tail = false;

                        active_streaming_seg_id_ = 0;
                        handle_utterance_end_locked(seg_id, std::move(first_seg), true);
                        kick_seg = true;
                        if (!remain.empty()) {
                            const int next_id = segment_counter_++;
                            active_streaming_seg_id_ = next_id;
                            handle_utterance_start_locked(next_id, epoch, capture, remain);
                        }
                    }
                }
            }

            {
                std::lock_guard<std::mutex> lk(state_mu_);
                if (probe_owner_ == ticket) probe_owner_ = 0;
                --probe_in_flight_;
            }
            idle_cv_.notify_all();
            if (kick_seg) kick_segments();
        });
}

size_t CoreSession::find_lowest_energy_valley_sample(
    const std::vector<float>& pcm,
    size_t min_sample,
    size_t max_sample,
    size_t fallback_sample
) {
    constexpr size_t kWin = 640;  // 40ms
    constexpr size_t kHop = 320;  // 20ms
    if (max_sample <= min_sample || max_sample - min_sample < kWin || max_sample > pcm.size()) {
        return fallback_sample;
    }
    double best_e = std::numeric_limits<double>::infinity();
    size_t best_pos = std::max(min_sample, std::min(max_sample - 1, fallback_sample));
    for (size_t off = min_sample; off + kWin <= max_sample; off += kHop) {
        double sum_sq = 0.0;
        for (size_t i = 0; i < kWin; ++i) {
            const double s = pcm[off + i];
            sum_sq += s * s;
        }
        if (sum_sq < best_e) {
            best_e = sum_sq;
            best_pos = off + (kWin >> 1);
        }
    }
    return best_pos;
}

LanguageBasis CoreSession::resolve_lang_basis(
    const std::string& lang,
    const std::string& locked_lang,
    bool from_model
) {
    if (locked_lang != "auto" && !locked_lang.empty()) return LanguageBasis::Manual;
    if (from_model) return LanguageBasis::Model;
    if (lang == "und" || lang.empty()) return LanguageBasis::Unknown;
    return (lang == "en") ? LanguageBasis::Tentative : LanguageBasis::Script;
}

void CoreSession::run_single_live_partial(std::shared_ptr<LiveUtteranceState> live) {
    std::shared_ptr<Qwen3AsrEngine> asr_ref;
    std::vector<float> delta;
    std::string locked_lang;
    std::string hotwords_csv;
    int64_t stream_id = 0;
    int64_t epoch = live->run_epoch;
    {
        std::lock_guard<std::mutex> lk(state_mu_);
        if (live->ended || !owns_epoch_locked(epoch) || !asr_) return;
        asr_ref = asr_;
        locked_lang = live->locked_lang;
        hotwords_csv = live->hotwords_csv;
        stream_id = live->native_stream_id;
    }

    if (stream_id <= 0) {
        const std::string lang_arg = (locked_lang == "auto") ? "" : locked_lang;
        stream_id = asr_ref->stream_begin(lang_arg, hotwords_csv);
        if (stream_id <= 0) return;
        std::lock_guard<std::mutex> lk(state_mu_);
        live->native_stream_id = stream_id;
        if (live->ended || !owns_epoch_locked(epoch)) return;
    }

    {
        std::lock_guard<std::mutex> lk(state_mu_);
        if (live->ended || !owns_epoch_locked(epoch)) return;
        delta = std::move(live->pending_pcm);
        live->pending_pcm.clear();
        live->pending_carry_samples = 0;
        if (delta.empty()) return;
        live->pushed_samples += delta.size();
    }

    const std::string default_lang = (locked_lang == "auto") ? "und" : locked_lang;
    const int64_t t0 = now_epoch_ms();
    const Qwen3StreamStepStats step = asr_ref->stream_step(
        stream_id, delta.data(), delta.size(), false,
        [this, live, epoch, default_lang](const std::string& stable, const std::string& unstable) {
            bool emit_now = false;
            {
                std::lock_guard<std::mutex> lk(state_mu_);
                if (live->ended || !owns_epoch_locked(epoch)) return;
                const std::string tail = live->committer.extract_live_preview_tail(stable + unstable);
                if (!tail.empty() && assembler_.upsert_live_tail(live->item_id, tail, default_lang, now_epoch_ms(), false)) {
                    emit_now = !config_.ui_preview_suppressed;
                }
            }
            if (emit_now) emit_subtitles_snapshot();
        }
    );
    const int64_t asr_ms = now_epoch_ms() - t0;

    // Record telemetry + update committer
    std::vector<CommittedSentence> committed_batch;
    std::vector<std::vector<float>> committed_slices;
    std::string uncommitted_tail;
    std::string native_prefix_to_commit;
    std::string resolved_lang = default_lang;
    LanguageBasis lang_basis = LanguageBasis::Unknown;
    bool emit_tail_ui = false;
    {
        std::lock_guard<std::mutex> lk(state_mu_);
        if (live->ended || !owns_epoch_locked(epoch)) return;

        if (replay_tel_.active) {
            const int64_t wall = now_epoch_ms();
            ++replay_tel_.partial_step_count;
            if (step.encoder_ms > 0) replay_tel_.asr_encoder_ms_total += step.encoder_ms;
            if (step.prefill_ms > 0) replay_tel_.asr_prefill_ms_total += step.prefill_ms;
            if (step.decode_ms > 0) replay_tel_.asr_decode_ms_total += step.decode_ms;
            if (step.lock_wait_ms > 0) replay_tel_.asr_lock_wait_ms_total += step.lock_wait_ms;
            if (step.queue_wait_ms > 0) replay_tel_.asr_queue_wait_ms_total += step.queue_wait_ms;
            if (step.cached_kv_tokens > 0) {
                replay_tel_.asr_cached_kv_sum += step.cached_kv_tokens;
                ++replay_tel_.asr_cached_kv_count;
            }
            if (step.skipped_busy) {
                ++replay_tel_.skipped_busy_partial_count;
            } else {
                const auto it = replay_tel_.last_partial_wall_by_item.find(live->item_id);
                if (it != replay_tel_.last_partial_wall_by_item.end()) {
                    const int64_t gap = std::max<int64_t>(0, wall - it->second);
                    if (gap > replay_tel_.max_partial_gap_ms) replay_tel_.max_partial_gap_ms = gap;
                }
                replay_tel_.last_partial_wall_by_item[live->item_id] = wall;
            }
        }

        if (step.skipped_busy || !step.error.empty()) return;

        ++live->steps_completed;
        const std::string full_clean = utf8::trim(step.full_text);
        const std::string model_lang = (locked_lang == "auto") ? map_qwen3_language_to_code(step.language) : "";
        const bool has_model_lang = !model_lang.empty();
        resolved_lang = (locked_lang != "auto")
                            ? locked_lang
                            : (has_model_lang ? model_lang : detect_text_language(full_clean, locked_lang));
        if (resolved_lang.empty()) resolved_lang = default_lang;
        lang_basis = resolve_lang_basis(resolved_lang, locked_lang, has_model_lang);

        const double audio_sec = step.audio_sec > 0.0
                                     ? step.audio_sec
                                     : (static_cast<double>(live->pushed_samples) / kSampleRate);
        SentenceCommitUpdate upd = live->committer.on_partial(full_clean, audio_sec);
        if (!upd.committed.empty()) {
            native_prefix_to_commit = live->committer.native_committed_prefix();
            live->last_commit_audio_sec = upd.committed.back().end_sec;
            live->last_committed_sentence_text = upd.committed.back().text;
            uncommitted_tail = upd.uncommitted_text;
            for (const auto& cs : upd.committed) {
                size_t s0 = static_cast<size_t>(std::max<int64_t>(0, static_cast<int64_t>(std::floor(cs.start_sec * kSampleRate))));
                size_t s1 = static_cast<size_t>(std::min<int64_t>(
                    static_cast<int64_t>(live->audio_pcm.size()),
                    static_cast<int64_t>(std::ceil(cs.end_sec * kSampleRate))
                ));
                if (s1 <= s0) s1 = std::min(live->audio_pcm.size(), s0 + 3200);
                std::vector<float> slice;
                if (s0 < s1 && s1 <= live->audio_pcm.size()) {
                    slice.assign(live->audio_pcm.begin() + static_cast<ptrdiff_t>(s0),
                                 live->audio_pcm.begin() + static_cast<ptrdiff_t>(s1));
                }
                committed_slices.push_back(std::move(slice));
            }
            committed_batch = std::move(upd.committed);
        } else if (!utf8::trim(upd.uncommitted_text).empty()) {
            if (assembler_.upsert_live_tail(live->item_id, upd.uncommitted_text, resolved_lang, now_epoch_ms(), true)) {
                emit_tail_ui = !config_.ui_preview_suppressed;
            }
        }
    }

    if (emit_tail_ui) emit_subtitles_snapshot();

    if (!committed_batch.empty()) {
        if (!utf8::trim(native_prefix_to_commit).empty()) {
            asr_ref->stream_commit_prefix(stream_id, native_prefix_to_commit);
        }
        for (size_t i = 0; i < committed_batch.size(); ++i) {
            const bool is_last = (i + 1 == committed_batch.size());
            dispatch_committed_sentence(
                live, committed_batch[i], committed_slices[i], resolved_lang, lang_basis,
                asr_ms, is_last ? uncommitted_tail : "", false, "silence"
            );
        }
    }

    maybe_soft_reset_stream(live);
}

void CoreSession::maybe_soft_reset_stream(const std::shared_ptr<LiveUtteranceState>& live) {
    std::shared_ptr<Qwen3AsrEngine> asr_ref;
    int64_t old_stream_id = 0;
    size_t new_base_sample = 0;
    std::vector<float> carry_audio;
    std::string locked_lang;
    std::string hotwords_csv;
    int64_t epoch = live->run_epoch;

    {
        std::lock_guard<std::mutex> lk(state_mu_);
        if (live->native_stream_id <= 0 || live->ended || !owns_epoch_locked(epoch) || !asr_ ||
            live->committer.committed_text().empty()) {
            return;
        }
        const bool warm = is_thermal_warm_locked();
        const double trigger_sec = warm ? kWarmSoftResetTriggerSec : kSoftResetTriggerSec;
        const double min_shed_sec = warm ? kWarmSoftResetMinShedSec : kSoftResetMinShedSec;
        const double stream_audio_sec = static_cast<double>(live->pushed_samples) / kSampleRate;
        if (stream_audio_sec < trigger_sec) return;

        const size_t old_base = live->stream_base_sample;
        const size_t old_pushed_end = old_base + live->pushed_samples;
        const SoftResetHint hint = live->committer.get_soft_reset_hint();
        const double shed_sec = hint.est_boundary_sec - (static_cast<double>(old_base) / kSampleRate);
        if (shed_sec < min_shed_sec) return;

        const size_t hard_min = old_base + std::max<size_t>(
            64000, static_cast<size_t>(std::llround((min_shed_sec - 1.0) * kSampleRate))
        );
        if (old_pushed_end <= kSoftResetMinCarrySamples || hard_min >= old_pushed_end - kSoftResetMinCarrySamples) {
            return;
        }
        const size_t hard_max = old_pushed_end - kSoftResetMinCarrySamples;
        const size_t search_min = std::max(hard_min, std::min(hard_max, static_cast<size_t>(std::floor(hint.min_search_sec * kSampleRate))));
        const size_t search_max = std::max(search_min, std::min(hard_max, static_cast<size_t>(std::ceil(hint.max_search_sec * kSampleRate))));
        const size_t fallback = std::max(hard_min, std::min(hard_max, static_cast<size_t>(std::llround(hint.est_boundary_sec * kSampleRate))));
        new_base_sample = find_lowest_energy_valley_sample(live->audio_pcm, search_min, search_max, fallback);

        if (old_pushed_end <= new_base_sample) return;
        const size_t carry_samples = old_pushed_end - new_base_sample;
        if (carry_samples < kSoftResetMinCarrySamples ||
            (static_cast<double>(carry_samples) / kSampleRate) > kSoftResetMaxCarrySec) {
            return;
        }
        const size_t clamped_end = std::min(live->audio_pcm.size(), old_pushed_end);
        if (new_base_sample < clamped_end) {
            carry_audio.assign(live->audio_pcm.begin() + static_cast<ptrdiff_t>(new_base_sample),
                               live->audio_pcm.begin() + static_cast<ptrdiff_t>(clamped_end));
        }
        old_stream_id = live->native_stream_id;
        live->native_stream_id = 0;
        asr_ref = asr_;
        locked_lang = live->locked_lang;
        hotwords_csv = live->hotwords_csv;
    }

    asr_ref->stream_reset(old_stream_id);
    const std::string lang_arg = (locked_lang == "auto") ? "" : locked_lang;
    const int64_t new_stream_id = asr_ref->stream_begin(lang_arg, hotwords_csv);
    if (new_stream_id <= 0) return;

    {
        std::lock_guard<std::mutex> lk(state_mu_);
        if (live->ended || !owns_epoch_locked(epoch)) {
            asr_ref->stream_reset(new_stream_id);
            return;
        }
        live->native_stream_id = new_stream_id;
        if (!carry_audio.empty()) {
            live->pending_pcm.insert(live->pending_pcm.begin(), carry_audio.begin(), carry_audio.end());
        }
        live->pending_carry_samples = carry_audio.size();
        live->stream_base_sample = new_base_sample;
        live->pushed_samples = 0;
        const double new_base_sec = static_cast<double>(new_base_sample) / kSampleRate;
        live->last_commit_audio_sec = new_base_sec;
        live->committer.rebase_after_soft_reset(new_base_sec, live->last_committed_sentence_text);
        log_info("CoreSession", "[SoftReset] seg=%d newBase=%dms carry=%dms resets=%d",
                 live->segment_id, static_cast<int>(std::llround(new_base_sec * 1000.0)),
                 static_cast<int>(std::llround((static_cast<double>(carry_audio.size()) / kSampleRate) * 1000.0)),
                 live->committer.soft_reset_count());
    }
}

void CoreSession::drain_segment_queue() {
    while (true) {
        PendingFinalItem item;
        bool backpressure = false;
        {
            std::lock_guard<std::mutex> lk(state_mu_);
            if (segment_queue_.empty()) break;
            item = std::move(segment_queue_.front());
            segment_queue_.pop_front();
            backpressure = segment_queue_.size() >= 3;
        }
        emit_event("backpressure", backpressure ? "true" : "false");
        process_final_item(std::move(item));
    }
}

SpeakerExtractOut CoreSession::run_campp_extract(const float* pcm, size_t n) {
    std::shared_ptr<CamppEngine> campp_ref;
    {
        std::lock_guard<std::mutex> lk(state_mu_);
        campp_ref = campp_;
    }
    if (!campp_ref || !pcm || n < 400) return {};

    if (campp_ref->is_npu()) {
        auto prom = std::make_shared<std::promise<SpeakerExtractOut>>();
        auto fut = prom->get_future();
        auto copy = std::make_shared<std::vector<float>>(pcm, pcm + n);
        scheduler_->submit(InferenceScheduler::Lane::Npu, InferenceScheduler::Priority::Normal,
            "CamppNpuSlice", [campp_ref, copy, prom](const InferenceScheduler::TaskContext&) {
                const auto r = campp_ref->extract_masked(copy->data(), copy->size(), nullptr, 0, 270, kSampleRate);
                prom->set_value({r.embedding, static_cast<float>(r.clean_duration_sec), r.low_quality,
                                 r.error.empty() && !r.embedding.empty()});
            });
        return fut.get();
    }
    const auto r = campp_ref->extract_masked(pcm, n, nullptr, 0, 270, kSampleRate);
    return {r.embedding, static_cast<float>(r.clean_duration_sec), r.low_quality,
            r.error.empty() && !r.embedding.empty()};
}

SpeakerAnalysis CoreSession::run_speaker_analysis(int segment_id, const float* pcm, size_t n) {
    SpeakerAnalysis out;
    out.segment_id = segment_id;
    out.clean_sec = static_cast<float>(n) / kSampleRate;
    out.low_quality = (n < 400);

    bool need_speaker = false;
    std::vector<std::vector<float>> anchors;
    {
        std::lock_guard<std::mutex> lk(state_mu_);
        const bool has_vp = config_.voiceprint_enabled && !self_anchors_.empty();
        need_speaker = (campp_ != nullptr) && (config_.multi_speaker_enabled || has_vp);
        anchors = self_anchors_;
    }
    if (!need_speaker || !pcm || n < 400) return out;

    const int64_t t0 = now_epoch_ms();
    const SpeakerExtractOut ext = run_campp_extract(pcm, n);
    out.speaker_ms = now_epoch_ms() - t0;
    if (ext.ok) {
        out.embedding = ext.embedding;
        out.clean_sec = ext.clean_duration_sec > 0.0f ? ext.clean_duration_sec : 0.0f;
        out.low_quality = ext.low_quality;
        out.self_similarity = SelfVoiceMatcher::max_anchor_similarity(out.embedding, anchors);
    } else {
        out.low_quality = true;
    }
    return out;
}

void CoreSession::process_final_item(PendingFinalItem item) {
    auto live = item.live;
    if (!item.segment.has_value()) {
        if (live) {
            bool changed = false;
            std::shared_ptr<Qwen3AsrEngine> asr_ref;
            {
                std::lock_guard<std::mutex> lk(state_mu_);
                changed = live->active_card_has_sentences
                              ? assembler_.finish_live_card(live->item_id)
                              : assembler_.discard_live_partial(live->item_id);
                asr_ref = asr_;
            }
            if (changed) emit_subtitles_snapshot();
            if (live->native_stream_id > 0 && asr_ref) asr_ref->stream_reset(live->native_stream_id);
        }
        return;
    }

    SpeechSegment seg = std::move(*item.segment);
    std::shared_ptr<Qwen3AsrEngine> asr_ref;
    std::shared_ptr<CamppEngine> campp_ref;
    bool multi_spk = false;
    SpeakerClusterer clusterer_copy;
    {
        std::lock_guard<std::mutex> lk(state_mu_);
        if (!owns_epoch_locked(seg.run_epoch)) return;
        asr_ref = asr_;
        campp_ref = campp_;
        multi_spk = config_.multi_speaker_enabled;
        clusterer_copy = clusterer_;
    }

    const bool had_mid_commits = (live != nullptr && live->committer.committed_count() > 0);

    // Fallback CAM++ sliding-window speaker split when no mid-stream sentence commits happened
    if (!had_mid_commits && !item.split_done && seg.cause != "speakerSwitch" && campp_ref && multi_spk) {
        SpeakerSegmentSlice in_slice{seg.segment_id, seg.start_ms, seg.end_ms, seg.samples, seg.cause, seg.pause_tail};
        auto extractor = [&](const float* p, size_t n) -> SpeakerExtractOut {
            return run_campp_extract(p, n);
        };
        auto split_turns = SpeakerSwitchAnalyzer::split_by_speaker_change(
            multi_spk, clusterer_copy, in_slice, extractor
        );
        {
            std::lock_guard<std::mutex> lk(state_mu_);
            if (!owns_epoch_locked(seg.run_epoch)) return;
            if (split_turns.size() > 1) {
                for (int i = static_cast<int>(split_turns.size()) - 1; i >= 1; --i) {
                    const auto& st = split_turns[static_cast<size_t>(i)];
                    SpeechSegment extra;
                    extra.segment_id = st.segment_id;
                    extra.run_epoch = seg.run_epoch;
                    extra.capture_serial = seg.capture_serial;
                    extra.start_ms = st.start_ms;
                    extra.end_ms = st.end_ms;
                    extra.samples = st.samples;
                    extra.cause = st.cause;
                    extra.pause_tail = st.pause_tail;
                    segment_queue_.push_front({std::move(extra), nullptr, true});
                }
            }
        }
        if (!split_turns.empty()) {
            seg.segment_id = split_turns[0].segment_id;
            seg.start_ms = split_turns[0].start_ms;
            seg.end_ms = split_turns[0].end_ms;
            seg.samples = std::move(split_turns[0].samples);
            seg.cause = split_turns[0].cause;
            seg.pause_tail = split_turns[0].pause_tail;
        }
    }

    int64_t item_id = 0;
    std::string locked_lang;
    std::string hotwords_csv;
    int hw_rev = 0;
    size_t total_streamed_samples = 0;
    bool can_finalize_stream = false;
    {
        std::lock_guard<std::mutex> lk(state_mu_);
        if (!owns_epoch_locked(seg.run_epoch)) return;
        item_id = live ? live->item_id : assembler_.allocate_record_id();
        locked_lang = live ? live->locked_lang : config_.locked_source_lang;
        hotwords_csv = live ? live->hotwords_csv : config_.hotwords_csv;
        hw_rev = live ? live->hotword_revision : hotword_revision_;
        total_streamed_samples = live ? (live->stream_base_sample + live->pushed_samples) : 0;
        can_finalize_stream = (live != nullptr && live->native_stream_id > 0 &&
                               total_streamed_samples <= seg.samples.size() && asr_ref != nullptr);
    }

    if (!can_finalize_stream && live && live->native_stream_id > 0 && asr_ref) {
        asr_ref->stream_reset(live->native_stream_id);
        live->native_stream_id = 0;
    }

    bool tail_only = false;
    bool skip_tail_asr = false;
    std::vector<float> asr_target_pcm;
    if (!can_finalize_stream && had_mid_commits && live && live->last_commit_audio_sec > 0.5) {
        const size_t tail_start = static_cast<size_t>(std::floor(live->last_commit_audio_sec * kSampleRate));
        tail_only = true;
        if (tail_start + 1600 >= seg.samples.size()) {
            skip_tail_asr = true;
        } else {
            asr_target_pcm.assign(seg.samples.begin() + static_cast<ptrdiff_t>(tail_start), seg.samples.end());
        }
    } else {
        asr_target_pcm = seg.samples;
    }

    // Launch whole-segment CAM++ in parallel on NPU lane when no mid-stream commits happened
    std::future<SpeakerAnalysis> whole_spk_fut;
    bool has_whole_spk = false;
    if (!had_mid_commits && campp_ref) {
        has_whole_spk = true;
        auto seg_pcm_copy = seg.samples;
        const int sid = seg.segment_id;
        std::vector<std::vector<float>> anchors_copy;
        bool need_spk = false;
        {
            std::lock_guard<std::mutex> lk(state_mu_);
            const bool has_vp = config_.voiceprint_enabled && !self_anchors_.empty();
            need_spk = config_.multi_speaker_enabled || has_vp;
            anchors_copy = self_anchors_;
        }
        auto prom = std::make_shared<std::promise<SpeakerAnalysis>>();
        whole_spk_fut = prom->get_future();
        auto seg_pcm_shared = std::make_shared<std::vector<float>>(std::move(seg_pcm_copy));
        auto anchors_shared = std::make_shared<std::vector<std::vector<float>>>(std::move(anchors_copy));
        const auto lane = campp_ref->is_npu() ? InferenceScheduler::Lane::Npu : InferenceScheduler::Lane::Io;
        scheduler_->submit(lane, InferenceScheduler::Priority::Normal, "CamppWholeTurn",
            [campp_ref, sid, need_spk, seg_pcm_shared, anchors_shared, prom](const InferenceScheduler::TaskContext&) {
                SpeakerAnalysis a;
                a.segment_id = sid;
                a.clean_sec = static_cast<float>(seg_pcm_shared->size()) / kSampleRate;
                if (need_spk && seg_pcm_shared->size() >= 400) {
                    const int64_t t0 = now_epoch_ms();
                    const auto r = campp_ref->extract_masked(seg_pcm_shared->data(), seg_pcm_shared->size(), nullptr, 0, 270, kSampleRate);
                    a.speaker_ms = now_epoch_ms() - t0;
                    if (r.error.empty() && !r.embedding.empty()) {
                        a.embedding = r.embedding;
                        a.clean_sec = r.clean_duration_sec > 0.0 ? static_cast<float>(r.clean_duration_sec) : a.clean_sec;
                        a.low_quality = r.low_quality;
                        a.self_similarity = SelfVoiceMatcher::max_anchor_similarity(a.embedding, *anchors_shared);
                    }
                }
                prom->set_value(std::move(a));
            });
    }

    // Run final ASR
    const std::string default_lang = (locked_lang == "auto") ? "und" : locked_lang;
    std::string final_text;
    std::string final_lang = default_lang;
    LanguageBasis final_basis = (locked_lang != "auto") ? LanguageBasis::Manual : LanguageBasis::Unknown;
    int64_t final_asr_ms = 0;
    std::string notice_msg;

    if (!skip_tail_asr && asr_ref) {
        const int64_t t0 = now_epoch_ms();
        bool done_via_stream = false;
        if (can_finalize_stream && live) {
            std::vector<float> delta;
            if (live->had_valley_split) {
                delta.assign(seg.samples.begin() + static_cast<ptrdiff_t>(total_streamed_samples), seg.samples.end());
            } else {
                std::lock_guard<std::mutex> lk(state_mu_);
                delta = std::move(live->pending_pcm);
            }
            {
                std::lock_guard<std::mutex> lk(state_mu_);
                live->pending_pcm.clear();
                live->pending_carry_samples = 0;
                live->pushed_samples += delta.size();
            }
            const auto step = asr_ref->stream_step(live->native_stream_id, delta.data(), delta.size(), true, nullptr);
            final_asr_ms = now_epoch_ms() - t0;
            if (!step.error.empty() && utf8::starts_with(step.error, "热词过长，请缩短热词后重试")) {
                notice_msg = "热词过长，请缩短热词后重试";
            }
            const std::string clean = utf8::trim(step.full_text);
            if (!clean.empty() || !notice_msg.empty() || had_mid_commits || seg.samples.size() < 3200) {
                done_via_stream = true;
                final_text = clean;
                const std::string ml = (locked_lang == "auto") ? map_qwen3_language_to_code(step.language) : "";
                final_lang = (locked_lang != "auto")
                                 ? locked_lang
                                 : (!ml.empty() ? ml : detect_text_language(clean, locked_lang));
                if (final_lang.empty()) final_lang = default_lang;
                final_basis = resolve_lang_basis(final_lang, locked_lang, !ml.empty());
            }
        }
        if (!done_via_stream) {
            const std::string lang_arg = (locked_lang == "auto") ? "" : locked_lang;
            const auto res = asr_ref->recognize(asr_target_pcm.data(), asr_target_pcm.size(), lang_arg, hotwords_csv, nullptr);
            final_asr_ms = now_epoch_ms() - t0;
            if (!res.error.empty() && utf8::starts_with(res.error, "热词过长，请缩短热词后重试")) {
                notice_msg = "热词过长，请缩短热词后重试";
            } else if (res.error.empty()) {
                final_text = utf8::trim(res.text);
                const std::string ml = (locked_lang == "auto") ? map_qwen3_language_to_code(res.language) : "";
                final_lang = (locked_lang != "auto")
                                 ? locked_lang
                                 : (!ml.empty() ? ml : detect_text_language(final_text, locked_lang));
                if (final_lang.empty()) final_lang = default_lang;
                final_basis = resolve_lang_basis(final_lang, locked_lang, !ml.empty());
            }
        }
    }

    std::optional<SpeakerAnalysis> whole_analysis;
    if (has_whole_spk) {
        whole_analysis = whole_spk_fut.get();
    }

    {
        std::lock_guard<std::mutex> lk(state_mu_);
        if (!owns_epoch_locked(seg.run_epoch)) return;
        if (!notice_msg.empty() && hotword_revision_ == hw_rev && last_recognition_notice_ != notice_msg) {
            last_recognition_notice_ = notice_msg;
            emit_event("notice", json_str(notice_msg));
        }
    }

    std::shared_ptr<LiveUtteranceState> target_live = live;
    if (!target_live) {
        target_live = std::make_shared<LiveUtteranceState>();
        target_live->segment_id = seg.segment_id;
        target_live->item_id = item_id;
        target_live->run_epoch = seg.run_epoch;
        target_live->capture_serial = seg.capture_serial;
        target_live->locked_lang = locked_lang;
        target_live->hotwords_csv = hotwords_csv;
        target_live->hotword_revision = hw_rev;
        target_live->ended = true;
        target_live->pushed_samples = seg.samples.size();
        target_live->audio_pcm = seg.samples;
        target_live->committer = SentenceCommitter(seg.segment_id);
        target_live->started_at_ms = seg.start_ms;
    }

    const double final_audio_sec = static_cast<double>(seg.samples.size()) / kSampleRate;
    std::string tail_clean = utf8::trim(final_text);
    if (tail_only && !tail_clean.empty()) {
        const std::string comm_trim = !utf8::trim(target_live->committer.committed_text()).empty()
                                          ? utf8::trim(target_live->committer.committed_text())
                                          : utf8::trim(target_live->last_committed_sentence_text);
        tail_clean = strip_leading_duplicate_word(comm_trim, tail_clean);
    }
    const std::string final_for_flush = tail_only
                                            ? (!tail_clean.empty() ? utf8::trim(target_live->committer.committed_text() + " " + tail_clean) : "")
                                            : final_text;

    SentenceCommitUpdate final_upd;
    if (!utf8::trim(final_for_flush).empty()) {
        final_upd = target_live->committer.flush_final(final_for_flush, final_audio_sec);
    }

    if (final_upd.committed.empty()) {
        bool changed = false;
        {
            std::lock_guard<std::mutex> lk(state_mu_);
            changed = assembler_.finish_live_card(target_live->item_id);
        }
        if (changed) emit_subtitles_snapshot();
        return;
    }

    const bool use_whole = !had_mid_commits && final_upd.committed.size() == 1 && whole_analysis.has_value();
    for (size_t i = 0; i < final_upd.committed.size(); ++i) {
        const auto& cs = final_upd.committed[i];
        const bool is_last = (i + 1 == final_upd.committed.size());
        const size_t s0 = static_cast<size_t>(std::max<int64_t>(0, static_cast<int64_t>(std::floor(cs.start_sec * kSampleRate))));
        const size_t s1 = static_cast<size_t>(std::min<int64_t>(
            static_cast<int64_t>(seg.samples.size()),
            static_cast<int64_t>(std::ceil(cs.end_sec * kSampleRate))
        ));
        std::vector<float> slice;
        if (s1 > s0 && s1 <= seg.samples.size()) {
            slice.assign(seg.samples.begin() + static_cast<ptrdiff_t>(s0),
                         seg.samples.begin() + static_cast<ptrdiff_t>(s1));
        } else {
            slice = seg.samples;
        }
        dispatch_committed_sentence(
            target_live, cs, slice, final_lang, final_basis, final_asr_ms, "", is_last, seg.cause,
            use_whole ? whole_analysis : std::nullopt
        );
    }

    bool finished_changed = false;
    {
        std::lock_guard<std::mutex> lk(state_mu_);
        finished_changed = assembler_.finish_live_card(target_live->item_id);
    }
    if (finished_changed) emit_subtitles_snapshot();
}

void CoreSession::dispatch_committed_sentence(
    const std::shared_ptr<LiveUtteranceState>& live,
    const CommittedSentence& cs,
    const std::vector<float>& audio_slice,
    const std::string& lang,
    LanguageBasis lang_basis,
    int64_t asr_ms,
    const std::string& remaining_tail,
    bool is_final_turn_end,
    const std::string& cause,
    const std::optional<SpeakerAnalysis>& precomputed_analysis
) {
    SpeakerAnalysis analysis;
    if (precomputed_analysis.has_value()) {
        analysis = *precomputed_analysis;
    } else if (audio_slice.size() >= 400) {
        analysis = run_speaker_analysis(live->segment_id, audio_slice.data(), audio_slice.size());
    } else {
        analysis.segment_id = live->segment_id;
        analysis.clean_sec = static_cast<float>(std::max(0.0, cs.end_sec - cs.start_sec));
        analysis.low_quality = true;
    }

    CommitSentenceResult res;
    bool speakers_changed = false;
    bool subs_changed = false;
    {
        std::lock_guard<std::mutex> lk(state_mu_);
        if (!owns_epoch_locked(live->run_epoch)) return;

        const bool has_vp = config_.voiceprint_enabled && !self_anchors_.empty();
        const SensitivityConfig sens = SensitivityConfig::from_id(config_.sensitivity_id);
        const RoutingDecision decision = RoutingPolicy::decide(
            lang, lang_basis, analysis.clean_sec, analysis.self_similarity,
            config_.target_lang_code, has_vp, sens
        );

        const int64_t prev_card_id = live->item_id;
        bool is_new_card = false;
        std::string assigned_speaker = live->active_speaker_id;
        const bool allow_centroid = (cs.end_sec - cs.start_sec) <= 12.0;

        if (decision.role == SpeakerRole::Other) {
            if (config_.multi_speaker_enabled) {
                if (!live->active_card_has_sentences || live->active_speaker_id.empty()) {
                    const auto outcome = clusterer_.assign_other_speaker(
                        live->item_id, analysis.embedding, analysis.clean_sec,
                        analysis.overlap_ratio, analysis.low_quality, allow_centroid
                    );
                    assigned_speaker = outcome.speaker_id;
                    if (!assigned_speaker.empty()) {
                        live->active_speaker_id = assigned_speaker;
                        if (live->active_card_has_sentences) {
                            assembler_.backfill_card_speaker(live->item_id, assigned_speaker);
                        }
                    }
                    assembler_.apply_speaker_revisions(outcome.revisions);
                    speakers_changed = true;
                } else if (SpeakerSwitchAnalyzer::should_split_sentence_card(
                               config_.multi_speaker_enabled, clusterer_, live->active_speaker_id, analysis)) {
                    is_new_card = true;
                    live->item_id = assembler_.allocate_record_id();
                    live->active_card_has_sentences = false;
                    live->active_speaker_id.clear();
                    const auto outcome = clusterer_.assign_other_speaker(
                        live->item_id, analysis.embedding, analysis.clean_sec,
                        analysis.overlap_ratio, analysis.low_quality, allow_centroid
                    );
                    const std::string prev_spk = assembler_.find_card_speaker(prev_card_id);
                    const bool switched_same = !outcome.speaker_id.empty() && outcome.speaker_id == prev_spk;
                    assigned_speaker = switched_same ? "" : outcome.speaker_id;
                    live->active_speaker_id = assigned_speaker;
                    assembler_.apply_speaker_revisions(outcome.revisions);
                    speakers_changed = true;
                } else if (allow_centroid && !analysis.embedding.empty() && !analysis.low_quality && analysis.clean_sec >= 1.60f) {
                    const auto outcome = clusterer_.assign_other_speaker(
                        live->item_id, analysis.embedding, analysis.clean_sec,
                        analysis.overlap_ratio, analysis.low_quality, true
                    );
                    assembler_.apply_speaker_revisions(outcome.revisions);
                    speakers_changed = true;
                }
            } else {
                assigned_speaker.clear();
            }
        } else if (live->active_card_has_sentences) {
            is_new_card = true;
            live->item_id = assembler_.allocate_record_id();
            live->active_card_has_sentences = false;
            live->active_speaker_id.clear();
        }

        const int64_t audio_start_ms = live->started_at_ms + static_cast<int64_t>(std::llround(cs.start_sec * 1000.0));
        const int64_t audio_end_ms = live->started_at_ms + static_cast<int64_t>(std::llround(cs.end_sec * 1000.0));
        const int64_t now_ms = now_epoch_ms();

        CommitSentenceParams cp;
        cp.card_id = live->item_id;
        cp.is_new_card = is_new_card;
        cp.prev_card_id = prev_card_id;
        cp.role = decision.role;
        cp.speaker_id = (decision.role == SpeakerRole::Other) ? assigned_speaker : "";
        cp.lang = lang;
        cp.sentence_text = cs.text;
        cp.sentence_idx = cs.sentence_idx;
        cp.start_sec = cs.start_sec;
        cp.end_sec = cs.end_sec;
        cp.should_translate = decision.should_translate;
        cp.run_epoch = live->run_epoch;
        cp.capture_serial = live->capture_serial;
        cp.target_lang_code = config_.target_lang_code;
        cp.captured_at_ms = audio_end_ms;
        cp.asr_ms = asr_ms;
        cp.speaker_ms = analysis.speaker_ms;
        cp.remaining_tail = remaining_tail;
        cp.is_final_turn_end = is_final_turn_end;
        cp.now_ms = now_ms;

        res = assembler_.commit_sentence_to_card(cp);
        subs_changed = res.subtitles_changed;

        if (decision.role == SpeakerRole::Other) {
            live->active_card_has_sentences = true;
        } else {
            live->item_id = assembler_.allocate_record_id();
            live->active_card_has_sentences = false;
            live->active_speaker_id.clear();
        }

        if (replay_tel_.active) {
            ReplayTelemetry::CommitRec cr;
            cr.record_id = res.record_id;
            cr.utterance_id = res.utterance.has_value() ? res.utterance->utterance_id : 0;
            cr.segment_id = live->segment_id;
            cr.role = (decision.role == SpeakerRole::Self) ? "SELF" : "OTHER";
            cr.speaker_id = (decision.role == SpeakerRole::Other) ? assigned_speaker : "";
            cr.source_text = cs.text;
            cr.audio_start_ms = audio_start_ms;
            cr.audio_end_ms = audio_end_ms;
            cr.asr_ms = asr_ms;
            cr.speaker_ms = analysis.speaker_ms;
            cr.cause = cause;
            cr.wall_ms = now_ms;
            replay_tel_.commits.push_back(std::move(cr));
        }
    }

    if (speakers_changed) emit_speakers_snapshot();
    if (subs_changed) emit_subtitles_snapshot();
    if (res.utterance.has_value()) {
        enqueue_translation(*res.utterance);
    }
}

void CoreSession::enqueue_translation(const Utterance& utt) {
    {
        std::lock_guard<std::mutex> lk(state_mu_);
        if (!owns_epoch_locked(utt.run_epoch)) return;
        ++mt_in_flight_;
    }
    // Strictly lossless FIFO: empty replace_key!
    scheduler_->submit(InferenceScheduler::Lane::Translate, InferenceScheduler::Priority::Normal,
        "CoreTranslate", [this, utt](const InferenceScheduler::TaskContext&) {
            process_translation_utterance(utt);
            bool mt_became_idle = false;
            {
                std::lock_guard<std::mutex> lk(state_mu_);
                --mt_in_flight_;
                mt_became_idle = (mt_in_flight_ == 0);
            }
            idle_cv_.notify_all();
            if (mt_became_idle) maybe_kick_live_partial();
        });
}

void CoreSession::process_translation_utterance(const Utterance& utt) {
    std::shared_ptr<TranslatorEngine> mt_ref;
    {
        std::lock_guard<std::mutex> lk(state_mu_);
        if (!owns_epoch_locked(utt.run_epoch)) return;
        mt_ref = translator_;
    }
    const std::string clean_src = utf8::trim(utt.text);
    if (clean_src.empty() || !mt_ref) {
        bool changed = false;
        {
            std::lock_guard<std::mutex> lk(state_mu_);
            changed = assembler_.mark_translation_failed(utt.utterance_id, utt.record_id, utt.sentence_idx);
        }
        if (changed) emit_subtitles_snapshot();
        return;
    }

    const int64_t t0 = now_epoch_ms();
    const std::string prompt = HyMtPromptBuilder::build_direct_prompt(clean_src, utt.target_lang_code);
    std::string accum;
    const TranslateResult res = mt_ref->translate(prompt, 0.35f, 192,
        [this, &accum, &utt](const std::string& piece) {
            accum += piece;
            const std::string cleaned = HyMtPromptBuilder::sanitize_output(accum);
            if (cleaned.empty()) return;
            TranslationChunk chunk;
            chunk.utterance_id = utt.utterance_id;
            chunk.record_id = utt.record_id;
            chunk.sentence_idx = utt.sentence_idx;
            chunk.text = cleaned;
            chunk.final = false;
            bool ui_updated = false;
            {
                std::lock_guard<std::mutex> lk(state_mu_);
                if (!owns_epoch_locked(utt.run_epoch)) return;
                const bool applied = assembler_.apply_translation_chunk(chunk, now_epoch_ms());
                ui_updated = applied && !config_.ui_preview_suppressed;
            }
            if (ui_updated) emit_subtitles_snapshot();
            on_translation_chunk_for_tts(chunk, utt.target_lang_code, utt.run_epoch);
        });

    const int64_t translate_ms = now_epoch_ms() - t0;
    const bool echoed = HyMtPromptBuilder::has_echoed_prompt(res.text);
    const std::string translated = HyMtPromptBuilder::sanitize_output(res.text);
    const double tps = res.decode_ms > 0 ? (static_cast<double>(res.gen_tokens) * 1000.0) / static_cast<double>(res.decode_ms) : 0.0;

    TranslationChunk final_chunk;
    final_chunk.utterance_id = utt.utterance_id;
    final_chunk.record_id = utt.record_id;
    final_chunk.sentence_idx = utt.sentence_idx;
    final_chunk.text = translated;
    final_chunk.final = true;
    final_chunk.translate_ms = translate_ms;
    final_chunk.echoed_prompt = echoed;
    final_chunk.tokens_per_sec = tps;

    bool changed = false;
    {
        std::lock_guard<std::mutex> lk(state_mu_);
        if (!owns_epoch_locked(utt.run_epoch)) return;
        const int64_t now = now_epoch_ms();
        changed = assembler_.apply_translation_chunk(final_chunk, now);
        if (replay_tel_.active) {
            ReplayTelemetry::TransRec tr;
            tr.utterance_id = utt.utterance_id;
            tr.record_id = utt.record_id;
            tr.translated_text = translated;
            tr.translate_ms = translate_ms;
            tr.prefill_ms = res.prefill_ms;
            tr.decode_ms = res.decode_ms;
            tr.prompt_tokens = res.prompt_tokens;
            tr.cached_tokens = res.cached_tokens;
            tr.gen_tokens = res.gen_tokens;
            tr.echoed_prompt = echoed;
            tr.wall_ms = now;
            replay_tel_.translations.push_back(std::move(tr));
        }
    }
    if (changed) emit_subtitles_snapshot();
    on_translation_chunk_for_tts(final_chunk, utt.target_lang_code, utt.run_epoch);
}

// ---- TTS Streaming Playback ----

void CoreSession::on_translation_chunk_for_tts(
    const TranslationChunk& chunk,
    const std::string& lang_code,
    int64_t run_epoch
) {
    bool kick_tts = false;
    {
        std::lock_guard<std::mutex> lk(state_mu_);
        if (config_.muted || is_thermal_hot_locked() || !is_qwen3_tts_supported_lang(lang_code) ||
            !owns_epoch_locked(run_epoch) || paused_) {
            if (chunk.final) tts_stream_states_.erase(chunk.utterance_id);
            return;
        }
        auto& st = tts_stream_states_[chunk.utterance_id];
        if (!chunk.final) {
            while (true) {
                const int ready_end = ClauseSplitter::find_ready_clause_end(chunk.text, st.dispatched_bytes, lang_code);
                if (ready_end <= static_cast<int>(st.dispatched_bytes)) break;
                const std::string clause = utf8::trim(chunk.text.substr(st.dispatched_bytes, static_cast<size_t>(ready_end) - st.dispatched_bytes));
                st.dispatched_bytes = static_cast<size_t>(ready_end);
                if (!clause.empty() && !st.model_deferred) {
                    tts_queue_.push_back({run_epoch, playback_serial_, chunk.record_id, clause, lang_code, now_epoch_ms()});
                    kick_tts = true;
                }
            }
        } else {
            std::string rem;
            if (st.dispatched_bytes < chunk.text.size()) {
                rem = utf8::trim(chunk.text.substr(st.dispatched_bytes));
            } else if (st.dispatched_bytes == 0) {
                rem = utf8::trim(chunk.text);
            }
            const bool deferred = st.model_deferred;
            tts_stream_states_.erase(chunk.utterance_id);
            if (!rem.empty() && !deferred) {
                tts_queue_.push_back({run_epoch, playback_serial_, chunk.record_id, rem, lang_code, now_epoch_ms()});
                kick_tts = true;
            }
        }
    }
    if (kick_tts) kick_tts_playback();
}

void CoreSession::kick_tts_playback() {
    {
        std::lock_guard<std::mutex> lk(state_mu_);
        if (tts_draining_ || manual_playback_ticket_ != 0 || tts_queue_.empty()) return;
        tts_draining_ = true;
    }
    scheduler_->submit(InferenceScheduler::Lane::Tts, InferenceScheduler::Priority::Low,
        "CoreTtsDrain", [this](const InferenceScheduler::TaskContext&) {
            drain_tts_queue();
            bool more = false;
            {
                std::lock_guard<std::mutex> lk(state_mu_);
                tts_draining_ = false;
                more = (manual_playback_ticket_ == 0 && !tts_queue_.empty());
            }
            if (more) kick_tts_playback();
        });
}

void CoreSession::drain_tts_queue() {
    int64_t active_item_id = -1;
    while (true) {
        TtsPlaybackItem item;
        std::string speaker_key;
        float speed = 1.05f;
        bool tts_ready = false;
        bool has_more = false;
        {
            std::lock_guard<std::mutex> lk(state_mu_);
            if (manual_playback_ticket_ != 0 || tts_queue_.empty()) break;
            item = std::move(tts_queue_.front());
            tts_queue_.pop_front();
            has_more = !tts_queue_.empty();
            if (config_.muted || is_thermal_hot_locked() || paused_ ||
                !owns_epoch_locked(item.run_epoch) || item.playback_serial != playback_serial_) {
                continue;
            }
            if (has_more && item.item_id != active_item_id &&
                (now_epoch_ms() - item.enqueued_at_ms > kTtsBackpressureDropMs)) {
                continue;  // Drop expired stale playback cleanly
            }
            speaker_key = config_.tts_speaker_key;
            speed = config_.speech_speed_rate;
            tts_ready = (tts_ != nullptr && tts_->is_ready());
        }

        if (!tts_ready) {
            emit_event("playbackModelPending", "true");
            continue;
        }

        active_item_id = item.item_id;
        emit_event("playingSubtitle", std::to_string(item.item_id));
        const auto clauses = ClauseSplitter::split_for_streaming(item.text);
        for (const auto& c : clauses) {
            bool ok = synthesize_and_play_clause(c, item.lang_code, speaker_key, speed, false, item.playback_serial);
            if (!ok) break;
        }
        bool still_same_serial = false;
        {
            std::lock_guard<std::mutex> lk(state_mu_);
            still_same_serial = (item.playback_serial == playback_serial_ && manual_playback_ticket_ == 0);
        }
        if (still_same_serial) {
            emit_event("playingSubtitle", "-1");
        }
    }
}

bool CoreSession::synthesize_and_play_clause(
    const std::string& text,
    const std::string& lang_code,
    const std::string& speaker_key,
    float speed,
    bool manual,
    int64_t expected_serial
) {
    const std::string clean = utf8::trim(text);
    if (clean.empty() || !is_qwen3_tts_supported_lang(lang_code)) return false;

    std::shared_ptr<Qwen3TtsEngine> tts_ref;
    {
        std::lock_guard<std::mutex> lk(state_mu_);
        if (playback_serial_ != expected_serial) return false;
        tts_ref = tts_;
    }
    if (!tts_ref || !tts_ref->is_ready()) {
        emit_event("playbackModelPending", "true");
        return false;
    }

    int64_t stream_token = 0;
    if (audio_out_) {
        const float clamped_speed = std::max(0.7f, std::min(1.6f, speed));
        stream_token = audio_out_->start_stream(tts_ref->sample_rate(), clamped_speed, manual);
        if (stream_token <= 0) return false;
    }

    tts_cancel_flag_.store(false, std::memory_order_release);
    Qwen3TtsOptions opts;
    opts.do_sample = true;
    const std::string qwen_lang = map_lang_code_to_qwen3_tts(lang_code);

    bool got_audio = false;
    std::vector<int16_t> i16_buf;
    const Qwen3TtsResult res = tts_ref->synthesize_stream(
        clean, qwen_lang, speaker_key, opts,
        [this, stream_token, expected_serial, &got_audio, &i16_buf](
            const float* pcm, size_t n, int /*chunk_idx*/, bool /*is_final*/
        ) -> bool {
            if (tts_cancel_flag_.load(std::memory_order_acquire)) return false;
            {
                std::lock_guard<std::mutex> lk(state_mu_);
                if (playback_serial_ != expected_serial) return false;
            }
            if (!pcm || n == 0) return true;
            got_audio = true;
            if (audio_out_ && stream_token > 0) {
                i16_buf.resize(n);
                for (size_t i = 0; i < n; ++i) {
                    const float clamped = std::max(-1.0f, std::min(1.0f, pcm[i]));
                    i16_buf[i] = static_cast<int16_t>(std::lrintf(clamped * 32767.0f));
                }
                audio_out_->push_pcm_int16(stream_token, i16_buf.data(), n);
            }
            return true;
        },
        &tts_cancel_flag_
    );

    if (res.cancelled || !res.error.empty() || !got_audio) {
        if (audio_out_) audio_out_->abort_all();
        return false;
    }
    if (audio_out_ && stream_token > 0) {
        return audio_out_->end_and_wait_drain(stream_token);
    }
    return true;
}

bool CoreSession::replay_text(const std::string& text, const std::string& target_lang_code, int64_t record_id) {
    if (utf8::trim(text).empty() || !is_qwen3_tts_supported_lang(target_lang_code)) return false;
    std::string speaker_key;
    float speed = 1.05f;
    {
        std::lock_guard<std::mutex> lk(state_mu_);
        if (paused_ || is_thermal_hot_locked()) return false;
        speaker_key = config_.tts_speaker_key;
        speed = config_.speech_speed_rate;
    }
    cancel_playback();
    int64_t ticket = 0;
    {
        std::lock_guard<std::mutex> lk(state_mu_);
        ticket = playback_serial_;
        manual_playback_ticket_ = ticket;
    }
    if (record_id >= 0) emit_event("playingSubtitle", std::to_string(record_id));

    bool all_ok = true;
    const auto clauses = ClauseSplitter::split_for_streaming(text);
    for (const auto& c : clauses) {
        {
            std::lock_guard<std::mutex> lk(state_mu_);
            if (manual_playback_ticket_ != ticket) { all_ok = false; break; }
        }
        if (!synthesize_and_play_clause(c, target_lang_code, speaker_key, speed, true, ticket)) {
            all_ok = false;
            break;
        }
    }

    bool should_resume_queue = false;
    {
        std::lock_guard<std::mutex> lk(state_mu_);
        if (manual_playback_ticket_ == ticket) {
            manual_playback_ticket_ = 0;
            should_resume_queue = !tts_queue_.empty();
        } else {
            all_ok = false;
        }
    }
    emit_event("playingSubtitle", "-1");
    if (should_resume_queue) kick_tts_playback();
    return all_ok;
}

bool CoreSession::preview_voice(
    const std::string& speaker_key,
    const std::string& sample_lang,
    const std::string& sample_text
) {
    if (utf8::trim(sample_text).empty()) return false;
    float speed = 1.05f;
    {
        std::lock_guard<std::mutex> lk(state_mu_);
        config_.tts_speaker_key = utf8::ascii_tolower(utf8::trim(speaker_key));
        speed = config_.speech_speed_rate;
    }
    cancel_playback();
    int64_t ticket = 0;
    {
        std::lock_guard<std::mutex> lk(state_mu_);
        ticket = playback_serial_;
        manual_playback_ticket_ = ticket;
    }
    const bool ok = synthesize_and_play_clause(sample_text, sample_lang, speaker_key, speed, true, ticket);
    {
        std::lock_guard<std::mutex> lk(state_mu_);
        if (manual_playback_ticket_ == ticket) manual_playback_ticket_ = 0;
    }
    return ok;
}

void CoreSession::cancel_playback() {
    tts_cancel_flag_.store(true, std::memory_order_release);
    {
        std::lock_guard<std::mutex> lk(state_mu_);
        ++playback_serial_;
        manual_playback_ticket_ = 0;
        tts_queue_.clear();
        tts_stream_states_.clear();
        active_tts_item_id_ = -1;
    }
    if (audio_out_) audio_out_->abort_all();
    emit_event("playingSubtitle", "-1");
}

// ---- 7s Bilingual Self Voiceprint Enrollment ----

EnrollResult CoreSession::enroll_self_voiceprint(
    int duration_ms,
    std::function<void(float progress, float rms)> on_progress
) {
    EnrollResult out;
    if (!audio_in_) {
        out.error_message = "音频采集未初始化";
        return out;
    }
    std::vector<float> clip;
    if (!audio_in_->record_clip(duration_ms, std::move(on_progress), clip) || clip.size() < 16000) {
        out.error_message = "录音过短或麦克风不可用，请重试";
        return out;
    }
    double sum_sq = 0.0;
    for (float v : clip) sum_sq += static_cast<double>(v) * v;
    const double rms = std::sqrt(sum_sq / static_cast<double>(clip.size()));
    if (rms < 0.005) {
        out.error_message = "环境过安静未检测到人声，请重试";
        return out;
    }

    auto anchors = SpeakerSwitchAnalyzer::extract_bilingual_anchors(
        clip.data(), clip.size(),
        [this](const float* p, size_t n) -> SpeakerExtractOut {
            return run_campp_extract(p, n);
        }
    );
    if (anchors.empty()) {
        out.error_message = "声纹提取失败，请检查 CAM++ 模型文件";
        return out;
    }
    {
        std::lock_guard<std::mutex> lk(state_mu_);
        self_anchors_ = anchors;
    }
    out.ok = true;
    out.anchors = std::move(anchors);
    return out;
}

// ---- Session State Mutations ----

bool CoreSession::rename_speaker(const std::string& speaker_id, const std::string& new_name) {
    bool ok = false;
    {
        std::lock_guard<std::mutex> lk(state_mu_);
        ok = clusterer_.rename_speaker(speaker_id, new_name);
    }
    if (ok) {
        emit_speakers_snapshot();
        emit_subtitles_snapshot();
    }
    return ok;
}

bool CoreSession::merge_speakers(const std::string& from_id, const std::string& into_id) {
    bool ok = false;
    bool subs_changed = false;
    {
        std::lock_guard<std::mutex> lk(state_mu_);
        ok = clusterer_.merge_speakers(from_id, into_id);
        if (ok) {
            subs_changed = assembler_.apply_speaker_revisions({{from_id, into_id}});
        }
    }
    if (ok) {
        emit_speakers_snapshot();
        if (subs_changed) emit_subtitles_snapshot();
    }
    return ok;
}

void CoreSession::load_session_records(
    const std::vector<SubtitleCard>& records,
    const std::vector<SpeakerProfile>& speakers
) {
    {
        std::lock_guard<std::mutex> lk(state_mu_);
        assembler_.load_records(records);
        clusterer_.restore_profiles(speakers);
    }
    emit_subtitles_snapshot();
    emit_speakers_snapshot();
}

std::string CoreSession::clear_subtitles_with_undo() {
    cancel_playback();
    {
        std::lock_guard<std::mutex> vlk(vad_mu_);
        vad_.reset();
    }
    {
        std::lock_guard<std::mutex> lk(state_mu_);
        if (assembler_.subtitles().empty()) return "";
        segment_queue_.clear();
        active_streaming_seg_id_ = 0;
        probe_owner_ = 0;
        if (active_utt_) {
            active_utt_->ended = true;
            active_utt_.reset();
        }
        SessionClearSnapshot snap;
        snap.subtitles = assembler_.clear_all();
        snap.speaker_snapshot = clusterer_.snapshot();
        clusterer_.reset();
        undo_snapshot_ = std::move(snap);
    }
    emit_subtitles_snapshot();
    emit_speakers_snapshot();
    return "ok";
}

bool CoreSession::undo_clear_subtitles() {
    cancel_playback();
    {
        std::lock_guard<std::mutex> vlk(vad_mu_);
        vad_.reset();
    }
    {
        std::lock_guard<std::mutex> lk(state_mu_);
        if (!undo_snapshot_.has_value()) return false;
        segment_queue_.clear();
        active_streaming_seg_id_ = 0;
        probe_owner_ = 0;
        if (active_utt_) {
            active_utt_->ended = true;
            active_utt_.reset();
        }
        assembler_.load_records(undo_snapshot_->subtitles);
        clusterer_.restore(undo_snapshot_->speaker_snapshot);
        undo_snapshot_.reset();
    }
    emit_subtitles_snapshot();
    emit_speakers_snapshot();
    return true;
}

void CoreSession::discard_undo_snapshot() {
    std::lock_guard<std::mutex> lk(state_mu_);
    undo_snapshot_.reset();
}

std::vector<SubtitleCard> CoreSession::current_subtitles() const {
    std::lock_guard<std::mutex> lk(state_mu_);
    return assembler_.subtitles();
}

std::vector<SpeakerProfile> CoreSession::current_speakers() const {
    std::lock_guard<std::mutex> lk(state_mu_);
    return clusterer_.profile_list();
}

std::string CoreSession::current_subtitles_json() const {
    std::lock_guard<std::mutex> lk(state_mu_);
    return serialize_subtitles_json(assembler_.subtitles());
}

std::string CoreSession::current_speakers_json() const {
    std::lock_guard<std::mutex> lk(state_mu_);
    return serialize_speakers_json(clusterer_.profile_list());
}

bool CoreSession::is_running() const {
    std::lock_guard<std::mutex> lk(state_mu_);
    return running_;
}

bool CoreSession::is_paused() const {
    std::lock_guard<std::mutex> lk(state_mu_);
    return paused_;
}

// ---- Built-in Offline Replay Driver ----

ReplayRunResult CoreSession::run_replay_file(
    const std::string& file_path,
    const std::string& file_name,
    const std::string& target_lang_code,
    bool real_time_pacing
) {
    ReplayRunResult result;
    std::ifstream ifs(file_path, std::ios::binary | std::ios::ate);
    if (!ifs.is_open()) {
        result.error_message = "Failed to open replay file: " + file_path;
        return result;
    }
    const std::streamsize fsize = ifs.tellg();
    if (fsize <= 0) {
        result.error_message = "Empty replay file: " + file_path;
        return result;
    }
    std::vector<uint8_t> raw(static_cast<size_t>(fsize));
    ifs.seekg(0, std::ios::beg);
    ifs.read(reinterpret_cast<char*>(raw.data()), fsize);
    ifs.close();

    std::vector<float> samples;
    if (!VadEndpoint::decode_pcm_or_wav(raw.data(), raw.size(), samples)) {
        result.error_message = "Failed to decode PCM/WAV: " + file_path;
        return result;
    }

    stop();
    wait_for_inference_idle();

    std::string prev_target;
    bool prev_muted = false;
    {
        std::lock_guard<std::mutex> lk(state_mu_);
        prev_target = config_.target_lang_code;
        prev_muted = config_.muted;
        if (!target_lang_code.empty()) config_.target_lang_code = target_lang_code;
        config_.muted = true;
        assembler_.clear_all();
        clusterer_.reset();
        ++run_epoch_;
        ++capture_serial_;
        running_ = true;
        paused_ = false;
        replay_mode_ = true;
        replay_tel_ = ReplayTelemetry{};
        replay_tel_.active = true;
    }
    {
        std::lock_guard<std::mutex> vlk(vad_mu_);
        vad_.reset();
    }

    const int64_t audio_dur_ms = static_cast<int64_t>(
        std::llround((static_cast<double>(samples.size()) / kSampleRate) * 1000.0)
    );
    const ProcessPerfSnapshot perf_start = read_process_perf_snapshot();
    const int64_t origin_wall_ms = now_epoch_ms();
    const auto origin_steady = std::chrono::steady_clock::now();
    {
        std::lock_guard<std::mutex> lk(state_mu_);
        replay_tel_.origin_wall_ms = origin_wall_ms;
    }

    // Feed 40ms frames (640 samples) + 2.4s trailing silence
    constexpr size_t kFrameSamples = 640;
    constexpr size_t kTrailingSilenceSamples = 38400;  // 2.4s @ 16kHz
    const size_t total_samples = samples.size() + kTrailingSilenceSamples;
    std::vector<float> frame_buf(kFrameSamples, 0.0f);
    size_t frame_idx = 0;

    for (size_t off = 0; off < total_samples; off += kFrameSamples) {
        const size_t n = std::min(kFrameSamples, total_samples - off);
        for (size_t i = 0; i < n; ++i) {
            const size_t idx = off + i;
            frame_buf[i] = (idx < samples.size()) ? samples[idx] : 0.0f;
        }
        if (real_time_pacing && frame_idx > 0) {
            const auto target_tp = origin_steady + std::chrono::milliseconds(static_cast<int64_t>(frame_idx) * 40);
            const auto now_tp = std::chrono::steady_clock::now();
            if (target_tp > now_tp) {
                std::this_thread::sleep_until(target_tp);
            }
        }
        push_audio(frame_buf.data(), n);
        ++frame_idx;
    }

    std::this_thread::sleep_for(std::chrono::milliseconds(350));
    flush_held_now();
    wait_for_inference_idle();
    std::this_thread::sleep_for(std::chrono::milliseconds(150));
    flush_held_now();
    wait_for_inference_idle();

    const int64_t wall_elapsed_ms = now_epoch_ms() - origin_wall_ms;
    const ProcessPerfSnapshot perf_end = read_process_perf_snapshot();

    ReplayTelemetry tel_copy;
    std::vector<SubtitleCard> subs_copy;
    std::vector<SpeakerProfile> spks_copy;
    std::string effective_target;
    {
        std::lock_guard<std::mutex> lk(state_mu_);
        tel_copy = replay_tel_;
        subs_copy = assembler_.subtitles();
        spks_copy = clusterer_.profile_list();
        effective_target = config_.target_lang_code;
        replay_tel_.active = false;
        replay_mode_ = false;
        config_.target_lang_code = prev_target;
        config_.muted = prev_muted;
    }
    stop();

    result.metrics_json = build_replay_metrics_json(
        file_name, effective_target, audio_dur_ms, origin_wall_ms, wall_elapsed_ms,
        tel_copy, subs_copy, spks_copy, perf_start, perf_end, result
    );
    result.ok = true;
    return result;
}

std::string CoreSession::build_replay_metrics_json(
    const std::string& file_name,
    const std::string& target_lang_code,
    int64_t audio_dur_ms,
    int64_t origin_wall_ms,
    int64_t wall_elapsed_ms,
    const ReplayTelemetry& tel,
    const std::vector<SubtitleCard>& subs,
    const std::vector<SpeakerProfile>& speakers,
    const ProcessPerfSnapshot& perf_start,
    const ProcessPerfSnapshot& perf_end,
    ReplayRunResult& out_summary
) const {
    std::unordered_map<int64_t, const ReplayTelemetry::TransRec*> trans_by_utt;
    std::unordered_map<int64_t, std::deque<const ReplayTelemetry::TransRec*>> trans_by_rec;
    std::unordered_map<int64_t, bool> consumed_utt;
    for (const auto& tr : tel.translations) {
        if (tr.utterance_id > 0) trans_by_utt[tr.utterance_id] = &tr;
        trans_by_rec[tr.record_id].push_back(&tr);
    }

    std::unordered_map<int64_t, std::string> final_spk_by_card;
    for (const auto& s : subs) final_spk_by_card[s.id] = s.speaker_id;

    std::vector<int64_t> latencies;
    int prompt_leaks = 0;
    int64_t cached_sum = 0;
    int cached_count = 0;

    std::ostringstream turns_ss;
    turns_ss << "[";
    for (size_t i = 0; i < tel.commits.size(); ++i) {
        const auto& c = tel.commits[i];
        std::string resolved_spk = !c.speaker_id.empty() ? c.speaker_id
                                                         : (final_spk_by_card.count(c.record_id) ? final_spk_by_card[c.record_id] : "");
        const ReplayTelemetry::TransRec* tr = nullptr;
        if (c.utterance_id > 0 && trans_by_utt.count(c.utterance_id)) {
            tr = trans_by_utt[c.utterance_id];
            consumed_utt[tr->utterance_id] = true;
        }
        if (!tr && trans_by_rec.count(c.record_id)) {
            auto& dq = trans_by_rec[c.record_id];
            while (!dq.empty()) {
                const auto* cand = dq.front();
                dq.pop_front();
                if (!consumed_utt[cand->utterance_id]) {
                    tr = cand;
                    consumed_utt[cand->utterance_id] = true;
                    break;
                }
            }
        }
        const int64_t rel_start = std::max<int64_t>(0, c.audio_start_ms - origin_wall_ms);
        const int64_t rel_end = std::max<int64_t>(rel_start, std::min<int64_t>(audio_dur_ms, c.audio_end_ms - origin_wall_ms));
        const int64_t asr_rel = std::max<int64_t>(0, c.wall_ms - origin_wall_ms);
        const int64_t tr_rel = tr ? std::max<int64_t>(0, tr->wall_ms - origin_wall_ms) : 0;
        const int64_t e2e = tr ? std::max<int64_t>(0, tr_rel - rel_end) : 0;
        if (tr) {
            latencies.push_back(e2e);
            if (tr->echoed_prompt) ++prompt_leaks;
            cached_sum += tr->cached_tokens;
            ++cached_count;
        }
        if (i > 0) turns_ss << ",";
        turns_ss << "{"
                 << "\"recordId\":" << c.record_id
                 << ",\"segmentId\":" << c.segment_id
                 << ",\"role\":" << json_str(c.role)
                 << ",\"speakerId\":" << json_opt_str(resolved_spk)
                 << ",\"source\":" << json_str(c.source_text)
                 << ",\"translation\":" << json_str(tr ? tr->translated_text : "")
                 << ",\"cause\":" << json_str(c.cause)
                 << ",\"audioStartMs\":" << rel_start
                 << ",\"audioEndMs\":" << rel_end
                 << ",\"asrCommittedRelMs\":" << asr_rel
                 << ",\"translationDoneRelMs\":" << tr_rel
                 << ",\"e2eLatencyMs\":" << e2e
                 << ",\"asrMs\":" << c.asr_ms
                 << ",\"speakerMs\":" << c.speaker_ms
                 << ",\"translateMs\":" << (tr ? tr->translate_ms : 0)
                 << ",\"prefillMs\":" << (tr ? tr->prefill_ms : 0)
                 << ",\"decodeMs\":" << (tr ? tr->decode_ms : 0)
                 << ",\"promptTokens\":" << (tr ? tr->prompt_tokens : 0)
                 << ",\"cachedTokens\":" << (tr ? tr->cached_tokens : 0)
                 << ",\"genTokens\":" << (tr ? tr->gen_tokens : 0)
                 << ",\"echoedPrompt\":" << ((tr && tr->echoed_prompt) ? "true" : "false")
                 << "}";
    }
    turns_ss << "]";

    for (const auto& leftover : tel.translations) {
        if (!consumed_utt[leftover.utterance_id] && leftover.echoed_prompt) ++prompt_leaks;
    }

    std::sort(latencies.begin(), latencies.end());
    int64_t lat_sum = 0;
    for (int64_t l : latencies) lat_sum += l;
    const int64_t p50 = percentile_i64(latencies, 0.5);
    const int64_t p90 = percentile_i64(latencies, 0.9);
    const int64_t avg_lat = !latencies.empty() ? static_cast<int64_t>(std::llround(static_cast<double>(lat_sum) / latencies.size())) : 0;
    const double avg_cached = cached_count > 0 ? std::round((static_cast<double>(cached_sum) * 10.0) / cached_count) / 10.0 : 0.0;

    const int64_t proc_cpu_ms = std::max<int64_t>(0, perf_end.proc_cpu_ms - perf_start.proc_cpu_ms);
    const double cpu_rtf = audio_dur_ms > 0 ? std::round((static_cast<double>(proc_cpu_ms) * 100.0) / audio_dur_ms) / 100.0 : 0.0;
    const int64_t rss_start_mb = perf_start.rss_kb / 1024;
    const int64_t rss_end_mb = perf_end.rss_kb / 1024;
    const double avg_kv = tel.asr_cached_kv_count > 0
                              ? std::round((static_cast<double>(tel.asr_cached_kv_sum) * 10.0) / tel.asr_cached_kv_count) / 10.0
                              : 0.0;
    const auto sched_st = scheduler_->stats();

    out_summary.turn_count = static_cast<int>(tel.commits.size());
    out_summary.speaker_count = static_cast<int>(speakers.size());
    out_summary.prompt_leak_count = prompt_leaks;
    out_summary.p50_latency_ms = p50;
    out_summary.p90_latency_ms = p90;
    out_summary.max_partial_gap_ms = tel.max_partial_gap_ms;
    out_summary.avg_cached_tokens = avg_cached;
    out_summary.proc_cpu_ms = proc_cpu_ms;
    out_summary.rss_end_mb = rss_end_mb;

    std::ostringstream sub_ss;
    sub_ss << "[";
    for (size_t i = 0; i < subs.size(); ++i) {
        if (i > 0) sub_ss << ",";
        sub_ss << "{"
               << "\"id\":" << subs[i].id
               << ",\"role\":" << json_str(subs[i].role == SpeakerRole::Self ? "SELF" : "OTHER")
               << ",\"speakerId\":" << json_opt_str(subs[i].speaker_id)
               << ",\"detectedLang\":" << json_str(subs[i].detected_lang)
               << ",\"originalText\":" << json_str(subs[i].original_text)
               << ",\"translatedText\":" << json_str(subs[i].translated_text.value_or(""))
               << "}";
    }
    sub_ss << "]";

    std::ostringstream ss;
    ss << "{"
       << "\"schemaVersion\":2"
       << ",\"fileName\":" << json_str(file_name)
       << ",\"targetLang\":" << json_str(target_lang_code)
       << ",\"audioDurationMs\":" << audio_dur_ms
       << ",\"wallElapsedMs\":" << wall_elapsed_ms
       << ",\"turnCount\":" << tel.commits.size()
       << ",\"speakerCount\":" << speakers.size()
       << ",\"promptLeakCount\":" << prompt_leaks
       << ",\"partialStepCount\":" << tel.partial_step_count
       << ",\"skippedBusyPartialCount\":" << tel.skipped_busy_partial_count
       << ",\"maxPartialGapMs\":" << tel.max_partial_gap_ms
       << ",\"p50LatencyMs\":" << p50
       << ",\"p90LatencyMs\":" << p90
       << ",\"avgLatencyMs\":" << avg_lat
       << ",\"avgCachedTokens\":" << json_f64(avg_cached)
       << ",\"perf\":{"
       << "\"procCpuMs\":" << proc_cpu_ms
       << ",\"cpuRtf\":" << json_f64(cpu_rtf)
       << ",\"rssStartMb\":" << rss_start_mb
       << ",\"rssEndMb\":" << rss_end_mb
       << ",\"asrEncoderMsTotal\":" << tel.asr_encoder_ms_total
       << ",\"asrPrefillMsTotal\":" << tel.asr_prefill_ms_total
       << ",\"asrDecodeMsTotal\":" << tel.asr_decode_ms_total
       << ",\"asrLockWaitMsTotal\":" << tel.asr_lock_wait_ms_total
       << ",\"asrQueueWaitMsTotal\":" << tel.asr_queue_wait_ms_total
       << ",\"asrAvgCachedKvTokens\":" << json_f64(avg_kv)
       << ",\"schedMaxWaitMs\":" << sched_st.max_queue_wait_ms
       << ",\"batteryStartSoc\":-1,\"batteryEndSoc\":-1,\"batteryTempStartC\":-1,\"batteryTempEndC\":-1,\"thermalStartLevel\":-1,\"thermalEndLevel\":-1"
       << "}"
       << ",\"turns\":" << turns_ss.str()
       << ",\"speakers\":" << serialize_speakers_json(speakers)
       << ",\"subtitles\":" << sub_ss.str()
       << "}";
    return ss.str();
}

// ---- JSON Serializers ----

std::string CoreSession::serialize_subtitles_json(const std::vector<SubtitleCard>& subs) {
    std::ostringstream ss;
    ss << "[";
    for (size_t i = 0; i < subs.size(); ++i) {
        const auto& c = subs[i];
        if (i > 0) ss << ",";
        ss << "{"
           << "\"id\":" << c.id
           << ",\"role\":" << json_str(c.role == SpeakerRole::Self ? "SELF" : "OTHER")
           << ",\"detectedLang\":" << json_str(c.detected_lang)
           << ",\"originalText\":" << json_str(c.original_text)
           << ",\"translatedText\":" << (c.translated_text.has_value() ? json_str(*c.translated_text) : "null")
           << ",\"isTranslating\":" << (c.is_translating ? "true" : "false")
           << ",\"speakerId\":" << json_opt_str(c.speaker_id)
           << ",\"latencyMs\":" << (c.latency_ms.has_value() ? std::to_string(*c.latency_ms) : "null");
        if (c.stage_latency.valid) {
            ss << ",\"stageLatency\":{"
               << "\"asrMs\":" << c.stage_latency.asr_ms
               << ",\"speakerMs\":" << c.stage_latency.speaker_ms
               << ",\"translateMs\":" << c.stage_latency.translate_ms
               << ",\"translateTokensPerSec\":"
               << (c.stage_latency.translate_tokens_per_sec.has_value()
                       ? json_f64(*c.stage_latency.translate_tokens_per_sec)
                       : "null")
               << ",\"totalSubtitleMs\":" << c.stage_latency.total_subtitle_ms
               << ",\"totalAudioTtfaMs\":"
               << (c.stage_latency.total_audio_ttfa_ms.has_value()
                       ? std::to_string(*c.stage_latency.total_audio_ttfa_ms)
                       : "null")
               << "}";
        } else {
            ss << ",\"stageLatency\":null";
        }
        ss << ",\"timestampMs\":" << c.timestamp_ms
           << ",\"unstableTail\":" << json_str(c.unstable_tail)
           << ",\"isStreamingAsr\":" << (c.is_streaming_asr ? "true" : "false")
           << ",\"sentences\":[";
        for (size_t j = 0; j < c.sentences.size(); ++j) {
            const auto& s = c.sentences[j];
            if (j > 0) ss << ",";
            ss << "{"
               << "\"idx\":" << s.idx
               << ",\"source\":" << json_str(s.source)
               << ",\"translation\":" << json_str(s.translation)
               << ",\"state\":" << json_str(s.state)
               << ",\"speakerId\":" << json_opt_str(s.speaker_id)
               << ",\"startSec\":" << json_f64(s.start_sec)
               << ",\"endSec\":" << json_f64(s.end_sec)
               << ",\"utteranceId\":" << s.utterance_id
               << "}";
        }
        ss << "]}";
    }
    ss << "]";
    return ss.str();
}

std::string CoreSession::serialize_speakers_json(const std::vector<SpeakerProfile>& speakers) {
    std::ostringstream ss;
    ss << "[";
    for (size_t i = 0; i < speakers.size(); ++i) {
        const auto& p = speakers[i];
        if (i > 0) ss << ",";
        ss << "{"
           << "\"id\":" << json_str(p.id)
           << ",\"defaultLabel\":" << json_str(p.default_label)
           << ",\"customName\":" << json_opt_str(p.custom_name)
           << ",\"colorIndex\":" << p.color_index
           << ",\"sampleCount\":" << p.sample_count
           << "}";
    }
    ss << "]";
    return ss.str();
}

std::string CoreSession::serialize_engine_status_json(const CoreEngineStatus& st) {
    std::ostringstream ss;
    ss << "{"
       << "\"segmenterBackend\":" << json_str(st.segmenter_backend)
       << ",\"asrBackend\":" << json_str(st.asr_backend)
       << ",\"speakerBackend\":" << json_str(st.speaker_backend)
       << ",\"translatorBackend\":" << json_str(st.translator_backend)
       << ",\"ttsBackend\":" << json_str(st.tts_backend)
       << ",\"asrReady\":" << (st.asr_ready ? "true" : "false")
       << ",\"translatorReady\":" << (st.translator_ready ? "true" : "false")
       << ",\"speakerReady\":" << (st.speaker_ready ? "true" : "false")
       << ",\"ttsReady\":" << (st.tts_ready ? "true" : "false")
       << "}";
    return ss.str();
}

}  // namespace offline_ai
