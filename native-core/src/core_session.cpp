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
constexpr size_t kFirstStreamHopSamples = 32000;        // 2.0s (exact 200-frame block 0)
constexpr size_t kConfirmStreamHopSamples = 16000;      // 1.0s
constexpr size_t kWarmConfirmStreamHopSamples = 24000;  // 1.5s
constexpr size_t kEncBlockSamples = 32000;              // 2.0s == kStreamEncoderWindowFrames
constexpr int64_t kAudioLevelEmitIntervalMs = 100;
constexpr int64_t kPreviewUpsertThrottleMs = 120;
constexpr size_t kSoftResetMinCarrySamples = 2400;      // 150ms
constexpr size_t kMaxLivePartialPushedSamples = 656000; // 41.0s
constexpr int64_t kTtsBackpressureDropMs = 25000;
constexpr int64_t kUnclosedTailHoldMs = 1100;
constexpr int64_t kUnclosedTailActiveHoldMs = 4500;
constexpr float kSilenceDeltaPeakRms = 0.0028f;

int64_t samples_to_ms(size_t n) {
    return static_cast<int64_t>(std::llround((static_cast<double>(n) / kSampleRate) * 1000.0));
}

bool is_cjk_lang(const std::string& lang) {
    return lang == "zh" || lang == "ja" || lang == "yue";
}

int find_ready_terminal_sentence_end(const std::string& full_text, size_t from_byte, const std::string& lang) {
    if (from_byte >= full_text.size()) return -1;
    const std::string slice = full_text.substr(from_byte);
    const size_t min_chars = is_cjk_lang(lang) ? 18 : 48;
    if (utf8::char_count(slice) < min_chars) return -1;
    for (size_t pos = 0, ci = 0; pos < slice.size(); ++ci) {
        size_t nb = 0;
        const uint32_t cp = utf8::peek_cp(slice, pos, &nb);
        const bool term = cp == 0x3002 || cp == 0xFF01 || cp == 0xFF1F || cp == 0xFF1B ||
                          cp == '.' || cp == '!' || cp == '?' || cp == ';';
        if (term && ci + 1 >= min_chars) {
            bool non_boundary = false;
            if (cp == '.') {
                const uint32_t prev = pos > 0 ? utf8::prev_cp(slice, pos) : 0;
                const uint32_t next = (pos + nb < slice.size()) ? utf8::peek_cp(slice, pos + nb) : 0;
                non_boundary = (utf8::is_ascii_digit(prev) && (next == 0 || utf8::is_ascii_digit(next))) ||
                               (utf8::is_ascii_alpha(prev) && utf8::is_ascii_alpha(next));
            }
            if (!non_boundary) return static_cast<int>(from_byte + pos + nb);
        }
        pos += nb;
    }
    return -1;
}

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
                if (c < 0x20) { char b[8]; std::snprintf(b, sizeof(b), "\\u%04x", c); out += b; }
                else out.push_back(static_cast<char>(c));
        }
    }
    return out;
}
std::string json_str(const std::string& s) { return "\"" + json_escape(s) + "\""; }
std::string json_opt_str(const std::string& s) { return s.empty() ? "null" : json_str(s); }
std::string json_f64(double v) {
    if (!std::isfinite(v)) return "0";
    char b[48];
    std::snprintf(b, sizeof(b), "%.3f", v);
    return b;
}

template <typename T>
T percentile_val(const std::vector<T>& sorted_asc, double ratio) {
    if (sorted_asc.empty()) return T{0};
    const int idx = std::min<int>(static_cast<int>(sorted_asc.size()) - 1,
        std::max<int>(0, static_cast<int>(std::ceil(static_cast<double>(sorted_asc.size()) * ratio)) - 1));
    return sorted_asc[static_cast<size_t>(idx)];
}

std::string strip_leading_duplicate_word(const std::string& committed_trim, const std::string& tail_clean) {
    if (committed_trim.empty() || tail_clean.empty()) return tail_clean;
    int end = static_cast<int>(committed_trim.size()) - 1;
    while (end >= 0 && !std::isalnum(static_cast<unsigned char>(committed_trim[static_cast<size_t>(end)]))) --end;
    if (end < 0) return tail_clean;
    int start = end;
    while (start > 0 && std::isalnum(static_cast<unsigned char>(committed_trim[static_cast<size_t>(start - 1)]))) --start;
    const std::string last_w = utf8::ascii_tolower(committed_trim.substr(static_cast<size_t>(start), static_cast<size_t>(end - start + 1)));

    size_t le = 0;
    while (le < tail_clean.size() && std::isalnum(static_cast<unsigned char>(tail_clean[le]))) ++le;
    if (le == 0 || le >= tail_clean.size() || utf8::ascii_tolower(tail_clean.substr(0, le)) != last_w) return tail_clean;
    size_t after = le;
    while (after < tail_clean.size() && std::strchr(".,!?;: \t\n\r", tail_clean[after]) != nullptr) ++after;
    return after == le ? tail_clean : utf8::trim(tail_clean.substr(after));
}

struct ActiveTaskGuard {
    std::mutex& mu;
    int& counter;
    std::condition_variable& cv;
    ~ActiveTaskGuard() {
        std::lock_guard<std::mutex> lk(mu);
        if (--counter == 0) cv.notify_all();
    }
};

std::vector<float> slice_pcm_range(
    const std::vector<float>& buf, size_t buf_base_abs, double start_sec, double end_sec,
    size_t overlap_prefix_samples, bool fallback_full
) {
    const size_t buf_end_abs = buf_base_abs + buf.size();
    size_t s0 = static_cast<size_t>(std::max<int64_t>(0, static_cast<int64_t>(std::floor(start_sec * kSampleRate))));
    size_t s1 = static_cast<size_t>(std::min<int64_t>(static_cast<int64_t>(buf_end_abs), static_cast<int64_t>(std::ceil(end_sec * kSampleRate))));
    if (overlap_prefix_samples > 0 && s0 < overlap_prefix_samples && s1 > overlap_prefix_samples + 8000) {
        s0 = overlap_prefix_samples;
    }
    const size_t r0 = s0 > buf_base_abs ? (s0 - buf_base_abs) : 0;
    size_t r1 = s1 > buf_base_abs ? std::min(buf.size(), s1 - buf_base_abs) : 0;
    if (!fallback_full && r1 <= r0) r1 = std::min(buf.size(), r0 + 3200);
    if (r1 > r0 && r1 <= buf.size()) {
        return std::vector<float>(buf.begin() + static_cast<ptrdiff_t>(r0), buf.begin() + static_cast<ptrdiff_t>(r1));
    }
    return fallback_full ? buf : std::vector<float>{};
}

}  // namespace

CoreSession::CoreSession(std::shared_ptr<AudioInputAdapter> audio_in, std::shared_ptr<AudioOutputAdapter> audio_out,
                         InferenceScheduler* scheduler)
    : audio_in_(std::move(audio_in)), audio_out_(std::move(audio_out)),
      scheduler_(scheduler ? scheduler : &InferenceScheduler::instance()) {}

CoreSession::~CoreSession() { set_event_callback(nullptr); release_all(); }

int64_t CoreSession::now_epoch_ms() {
    return std::chrono::duration_cast<std::chrono::milliseconds>(std::chrono::system_clock::now().time_since_epoch()).count();
}

void CoreSession::set_event_callback(SessionEventCallback cb) {
    std::lock_guard<std::mutex> lk(event_mu_);
    event_cb_ = std::move(cb);
}

void CoreSession::emit_event(const std::string& type, const std::string& payload) {
    SessionEventCallback cb;
    { std::lock_guard<std::mutex> lk(event_mu_); cb = event_cb_; }
    if (cb) cb({type, payload});
}

void CoreSession::emit_subtitles_snapshot() {
    std::string json;
    { std::lock_guard<std::mutex> lk(state_mu_); json = serialize_subtitles_json(assembler_.subtitles()); }
    emit_event("subtitles", json);
}

void CoreSession::emit_subtitle_upsert(int64_t card_id, bool persist) {
    std::string payload;
    bool found = false, throttled = false;
    const int64_t now_ms = now_epoch_ms();
    {
        std::lock_guard<std::mutex> lk(state_mu_);
        if (!persist && card_id == last_preview_upsert_card_id_ && (now_ms - last_preview_upsert_ms_) < kPreviewUpsertThrottleMs) {
            throttled = true;
        } else {
            last_preview_upsert_ms_ = now_ms;
            last_preview_upsert_card_id_ = card_id;
            const auto& subs = assembler_.subtitles();
            for (auto it = subs.rbegin(); it != subs.rend(); ++it) {
                if (it->id == card_id) {
                    payload = std::string("{\"persist\":") + (persist ? "true" : "false") +
                              ",\"card\":" + serialize_subtitle_card_json(*it) + "}";
                    found = true;
                    break;
                }
            }
        }
    }
    if (throttled) return;
    if (found) emit_event("subtitleUpsert", payload);
    else emit_subtitles_snapshot();
}

void CoreSession::emit_speakers_snapshot() {
    std::string json;
    { std::lock_guard<std::mutex> lk(state_mu_); json = serialize_speakers_json(clusterer_.profile_list()); }
    emit_event("speakers", json);
}

void CoreSession::emit_engine_status() { emit_event("engineStatus", serialize_engine_status_json(engine_status())); }

bool CoreSession::can_speak_locked(int64_t epoch, int64_t rec_serial, int64_t capture_serial, int64_t playback_serial) const {
    return owns_record_locked(epoch, rec_serial) && !paused_ && !config_.muted && !is_thermal_hot_locked() &&
           capture_serial == capture_serial_ && playback_serial == playback_serial_;
}

bool CoreSession::is_tts_ready_for_lang_locked(const std::string& lang_code) const {
    return (tts_config_ready_ || (kokoro_tts_ && kokoro_tts_->is_ready())) && KokoroTtsEngine::is_supported_lang(lang_code);
}

bool CoreSession::finish_or_discard_live_locked(const LiveUtteranceState& live) {
    return live.active_card_has_sentences ? assembler_.finish_live_card(live.item_id)
                                          : assembler_.discard_live_partial(live.item_id);
}

void CoreSession::reset_active_stream_locked(bool finalize_live_card, bool* subs_changed) {
    segment_queue_.clear();
    active_streaming_seg_id_ = 0;
    probe_owner_ = 0;
    if (active_utt_) {
        active_utt_->ended = true;
        active_utt_->pending_pcm.clear();
        active_utt_->audio_pcm.clear();
        if (finalize_live_card) {
            const bool ch = finish_or_discard_live_locked(*active_utt_);
            if (subs_changed) *subs_changed = *subs_changed || ch;
        }
        active_utt_.reset();
    }
    reset_continuity_state_locked();
    { std::lock_guard<std::mutex> vlk(vad_mu_); vad_.reset(); }
}

std::shared_ptr<KokoroTtsEngine> CoreSession::ensure_kokoro_loaded() {
    {
        std::lock_guard<std::mutex> lk(state_mu_);
        if (releasing_) return nullptr;
        if (kokoro_tts_ && kokoro_tts_->is_ready()) return kokoro_tts_;
        if (!tts_config_ready_) return nullptr;
    }
    std::lock_guard<std::mutex> init_lk(tts_init_mu_);
    TtsModelConfig cfg;
    {
        std::lock_guard<std::mutex> lk(state_mu_);
        if (releasing_) return nullptr;
        if (kokoro_tts_ && kokoro_tts_->is_ready()) return kokoro_tts_;
        if (!tts_config_ready_) return nullptr;
        cfg = tts_config_;
    }
    auto keng = std::make_shared<KokoroTtsEngine>();
    std::string kerr;
    if (!keng->init(cfg.kokoro_onnx_path, cfg.kokoro_voices_path, cfg.kokoro_tokens_path,
                    cfg.kokoro_lexicon_zh_path, cfg.kokoro_lexicon_en_path, cfg.kokoro_threads, kerr)) {
        log_warn("CoreSession", "Lazy Matcha-TTS init failed: %s", kerr.c_str());
        return nullptr;
    }
    bool committed = false;
    {
        std::lock_guard<std::mutex> lk(state_mu_);
        if (!releasing_ && tts_config_ready_) {
            kokoro_tts_ = keng;
            engine_status_.tts_backend = keng->backend_label();
            engine_status_.tts_ready = true;
            committed = true;
        }
    }
    if (!committed) { keng->release(); return nullptr; }
    emit_engine_status();
    return keng;
}

void CoreSession::schedule_asr_stream_reset(const std::shared_ptr<Qwen3AsrEngine>& asr_ref, int64_t stream_id, const char* trace_name) {
    if (!asr_ref) return;
    {
        std::lock_guard<std::mutex> lk(state_mu_);
        if (releasing_) return;
        ++active_scheduler_tasks_;
    }
    scheduler_->submit(InferenceScheduler::Lane::Asr, InferenceScheduler::Priority::Critical, trace_name,
        [this, asr_ref, stream_id](const InferenceScheduler::TaskContext& ctx) {
            ActiveTaskGuard tg{state_mu_, active_scheduler_tasks_, idle_cv_};
            if (!ctx.cancelled) asr_ref->stream_reset(stream_id);
        });
}

void CoreSession::wait_for_all_tasks_idle() {
    std::unique_lock<std::mutex> lk(state_mu_);
    idle_cv_.wait(lk, [&]() {
        return active_scheduler_tasks_ == 0 && manual_tts_in_flight_ == 0 && !live_partial_in_flight_ &&
               !processing_in_flight_ && segment_queue_.empty() && probe_in_flight_ == 0 &&
               mt_in_flight_ == 0 && !tts_draining_;
    });
}

CoreEngineStatus CoreSession::init_core_models(const CoreModelConfig& cfg) {
    restore_active_heap_mode();
    PlatformHooks::instance().apply_thread_qos(ThreadQosClass::UserInitiated);
    const auto t_total0 = std::chrono::steady_clock::now();
    auto ms_from = [](std::chrono::steady_clock::time_point t) {
        return std::chrono::duration_cast<std::chrono::milliseconds>(std::chrono::steady_clock::now() - t).count();
    };

    bool had_existing = false;
    { std::lock_guard<std::mutex> lk(state_mu_); had_existing = (asr_ || translator_ || campp_); }
    if (had_existing) wait_for_inference_idle();
    {
        std::lock_guard<std::mutex> lk(state_mu_);
        if (releasing_) return engine_status_;
        core_init_in_flight_ = true;
    }

    // Stage 0: Silero-VAD first so instant-start mic unlocks immediately
    const auto t_vad0 = std::chrono::steady_clock::now();
    bool vad_ok = false;
    std::string seg_label;
    {
        std::lock_guard<std::mutex> vlk(vad_mu_);
        std::string vad_err;
        if (!cfg.vad_onnx_path.empty()) vad_ok = vad_.init_silero(cfg.vad_onnx_path, vad_err);
        else vad_.release_silero();
        seg_label = vad_.backend_label();
    }
    const int64_t vad_ms = ms_from(t_vad0);
    { std::lock_guard<std::mutex> lk(state_mu_); engine_status_.segmenter_backend = seg_label; engine_status_.vad_ready = vad_ok; }
    emit_engine_status();

#ifdef ENABLE_LLAMA_CPP
    ensure_llama_backend_init();
#endif

    std::shared_ptr<Qwen3AsrEngine> old_asr;
    std::shared_ptr<CamppEngine> old_campp;
    std::shared_ptr<TranslatorEngine> old_mt;
    int64_t asr_ms = 0, campp_ms = 0, mt_ms = 0;

    std::thread asr_loader([&]() {
        PlatformHooks::instance().apply_thread_qos(ThreadQosClass::UserInteractive);
        const auto t0 = std::chrono::steady_clock::now();
        std::shared_ptr<Qwen3AsrEngine> eng_new;
        std::string label = "未下载 Qwen3-ASR 模型";
        if ((!cfg.asr_encoder_onnx_path.empty() || !cfg.asr_encoder_omc_path.empty()) && !cfg.asr_llm_gguf_path.empty()) {
            auto eng = std::make_shared<Qwen3AsrEngine>();
            std::string err;
            if (eng->init(cfg.asr_encoder_onnx_path, cfg.asr_llm_gguf_path, cfg.asr_decode_threads, cfg.asr_prefill_threads,
                          err, cfg.asr_encoder_omc_path, cfg.asr_encoder_cache_dir)) {
                label = "Qwen3-ASR (" + eng->encoder_backend() + " + " + eng->llm_backend() + ")";
                eng_new = std::move(eng);
            } else label = "加载失败: " + err;
        }
        asr_ms = ms_from(t0);
        bool kick_segs = false, kick_part = false;
        {
            std::lock_guard<std::mutex> lk(state_mu_);
            if (!releasing_) {
                old_asr = std::move(asr_);
                asr_ = std::move(eng_new);
                engine_status_.asr_backend = label;
                engine_status_.asr_ready = (asr_ != nullptr);
                kick_segs = (asr_ && !segment_queue_.empty());
                kick_part = (asr_ && active_utt_);
            }
        }
        if (eng_new) eng_new->release();
        emit_engine_status();
        if (kick_segs) kick_segments();
        else if (kick_part) maybe_kick_live_partial();
    });

    std::thread campp_loader([&]() {
        PlatformHooks::instance().apply_thread_qos(ThreadQosClass::Default);
        const auto t0 = std::chrono::steady_clock::now();
        std::shared_ptr<CamppEngine> eng_new;
        std::string label = "未下载 CAM++ 模型";
        if (!cfg.campp_omc_path.empty()) {
            auto eng = std::make_shared<CamppEngine>();
            std::string err;
            if (eng->init(cfg.campp_omc_path, cfg.campp_cache_dir, true, 2, err)) {
                label = "CAM++ NPU (" + eng->device_name() + ")";
                eng_new = std::move(eng);
            } else log_warn("CoreSession", "CAM++ NPU init skipped: %s", err.c_str());
        }
        if (!eng_new && !cfg.campp_onnx_path.empty()) {
            auto eng = std::make_shared<CamppEngine>();
            std::string err;
            if (eng->init(cfg.campp_onnx_path, "", false, 2, err)) { label = "CAM++ CPU (ORT)"; eng_new = std::move(eng); }
            else label = "加载失败: " + err;
        }
        campp_ms = ms_from(t0);
        {
            std::lock_guard<std::mutex> lk(state_mu_);
            if (!releasing_) {
                old_campp = std::move(campp_);
                campp_ = std::move(eng_new);
                engine_status_.speaker_backend = label;
                engine_status_.speaker_ready = (campp_ != nullptr);
            }
        }
        if (eng_new) eng_new->release();
        emit_engine_status();
    });

    std::thread mt_loader([&]() {
        PlatformHooks::instance().apply_thread_qos(ThreadQosClass::UserInteractive);
        const auto t0 = std::chrono::steady_clock::now();
        std::shared_ptr<TranslatorEngine> eng_new;
        std::string label = "未下载 Hy-MT3 模型";
        if (!cfg.translator_gguf_path.empty()) {
            auto eng = std::make_shared<TranslatorEngine>();
            std::string err;
            if (eng->init(cfg.translator_gguf_path, cfg.translator_decode_threads, cfg.translator_prefill_threads, cfg.translator_ctx_len, err)) {
                label = "Hy-MT3-1.8B Q4_K_M (" + eng->backend() + ")";
                eng_new = std::move(eng);
            } else label = "加载失败: " + err;
        }
        mt_ms = ms_from(t0);
        std::deque<Utterance> ready_deferred;
        {
            std::lock_guard<std::mutex> lk(state_mu_);
            if (!releasing_) {
                old_mt = std::move(translator_);
                translator_ = std::move(eng_new);
                engine_status_.translator_backend = label;
                engine_status_.translator_ready = (translator_ != nullptr);
                if (translator_ && !deferred_mt_queue_.empty()) ready_deferred.swap(deferred_mt_queue_);
            }
        }
        if (eng_new) eng_new->release();
        emit_engine_status();
        for (const auto& u : ready_deferred) enqueue_translation(u);
    });

    asr_loader.join();
    campp_loader.join();
    mt_loader.join();

    CoreEngineStatus status;
    std::deque<Utterance> late_deferred;
    {
        std::lock_guard<std::mutex> lk(state_mu_);
        core_init_in_flight_ = false;
        if (!deferred_mt_queue_.empty()) {
            if (translator_) late_deferred.swap(deferred_mt_queue_);
            else {
                for (const auto& u : deferred_mt_queue_) {
                    if (owns_record_locked(u.run_epoch, u.record_serial)) {
                        assembler_.mark_translation_failed(u.utterance_id, u.record_id, u.sentence_idx);
                    }
                }
                deferred_mt_queue_.clear();
            }
        }
        status = engine_status_;
    }
    for (const auto& u : late_deferred) enqueue_translation(u);
    old_asr.reset(); old_campp.reset(); old_mt.reset();
    trim_native_heap();
    log_info("CoreSession", "[InitTiming] vad=%lldms asr=%lldms campp=%lldms mt=%lldms total=%lldms",
             static_cast<long long>(vad_ms), static_cast<long long>(asr_ms),
             static_cast<long long>(campp_ms), static_cast<long long>(mt_ms), static_cast<long long>(ms_from(t_total0)));
    emit_engine_status();
    return status;
}

CoreEngineStatus CoreSession::init_tts_model(const TtsModelConfig& cfg) {
    cancel_playback();
    auto file_ok = [](const std::string& p) {
        if (p.empty()) return false;
        std::ifstream ifs(p, std::ios::binary | std::ios::ate);
        return ifs.is_open() && ifs.tellg() > 0;
    };
    const bool ok = file_ok(cfg.kokoro_onnx_path) && file_ok(cfg.kokoro_voices_path) && file_ok(cfg.kokoro_tokens_path);
    const std::string label = ok ? "Matcha-TTS (按需加载)" : "未下载（Matcha-TTS）";
    CoreEngineStatus status;
    std::shared_ptr<KokoroTtsEngine> old_tts;
    {
        std::lock_guard<std::mutex> ilk(tts_init_mu_);
        std::lock_guard<std::mutex> lk(state_mu_);
        old_tts = std::move(kokoro_tts_);
        tts_config_ = ok ? cfg : TtsModelConfig{};
        tts_config_ready_ = ok;
        engine_status_.tts_backend = label;
        engine_status_.tts_ready = ok;
        status = engine_status_;
    }
    if (old_tts) { old_tts->release(); old_tts.reset(); }
    trim_native_heap();
    emit_engine_status();
    return status;
}

void CoreSession::unload_tts_model() {
    std::shared_ptr<KokoroTtsEngine> old_tts;
    bool changed = false;
    {
        std::lock_guard<std::mutex> ilk(tts_init_mu_);
        std::lock_guard<std::mutex> lk(state_mu_);
        if (kokoro_tts_) {
            old_tts = std::move(kokoro_tts_);
            engine_status_.tts_backend = tts_config_ready_ ? "Matcha-TTS (按需加载)" : "未下载（Matcha-TTS）";
            engine_status_.tts_ready = tts_config_ready_;
            changed = true;
        }
    }
    if (old_tts) { old_tts->release(); old_tts.reset(); trim_native_heap(true); }
    if (changed) emit_engine_status();
}

bool CoreSession::unload_models_if_idle() {
    {
        std::lock_guard<std::mutex> lk(state_mu_);
        if (releasing_ || running_ || replay_mode_ || manual_tts_in_flight_ > 0) return false;
    }
    cancel_playback();
    wait_for_inference_idle();
    std::shared_ptr<Qwen3AsrEngine> asr_old;
    std::shared_ptr<CamppEngine> campp_old;
    std::shared_ptr<TranslatorEngine> mt_old;
    std::shared_ptr<KokoroTtsEngine> tts_old;
    bool unloaded = false;
    {
        std::lock_guard<std::mutex> ilk(tts_init_mu_);
        std::lock_guard<std::mutex> lk(state_mu_);
        if (releasing_ || running_ || replay_mode_ || manual_tts_in_flight_ > 0 ||
            live_partial_in_flight_ || processing_in_flight_ || probe_in_flight_ > 0 || mt_in_flight_ > 0) return false;
        { std::lock_guard<std::mutex> vlk(vad_mu_); vad_.release_silero(); }
        asr_old = std::move(asr_); campp_old = std::move(campp_);
        mt_old = std::move(translator_); tts_old = std::move(kokoro_tts_);
        unloaded = (asr_old || campp_old || mt_old || tts_old);
        engine_status_.segmenter_backend = engine_status_.asr_backend =
            engine_status_.speaker_backend = engine_status_.translator_backend = "空闲休眠（按需唤醒）";
        engine_status_.tts_backend = tts_config_ready_ ? "Matcha-TTS (按需加载)" : "未下载（Matcha-TTS）";
        engine_status_.vad_ready = engine_status_.asr_ready = engine_status_.speaker_ready = engine_status_.translator_ready = false;
        engine_status_.tts_ready = tts_config_ready_;
    }
    if (asr_old) asr_old->release();
    if (campp_old) campp_old->release();
    if (mt_old) mt_old->release();
    if (tts_old) tts_old->release();
    asr_old.reset(); campp_old.reset(); mt_old.reset(); tts_old.reset();
    trim_native_heap(true);
    if (unloaded) emit_engine_status();
    return true;
}

CoreEngineStatus CoreSession::engine_status() const { std::lock_guard<std::mutex> lk(state_mu_); return engine_status_; }

void CoreSession::release_all() {
    { std::lock_guard<std::mutex> lk(state_mu_); releasing_ = true; }
    stop();
    cancel_playback();
    wait_for_all_tasks_idle();
    { std::lock_guard<std::mutex> vlk(vad_mu_); vad_.release_silero(); }
    std::shared_ptr<Qwen3AsrEngine> asr_old;
    std::shared_ptr<CamppEngine> campp_old;
    std::shared_ptr<TranslatorEngine> mt_old;
    std::shared_ptr<KokoroTtsEngine> tts_old;
    {
        std::lock_guard<std::mutex> ilk(tts_init_mu_);
        std::lock_guard<std::mutex> lk(state_mu_);
        asr_old = std::move(asr_); campp_old = std::move(campp_);
        mt_old = std::move(translator_); tts_old = std::move(kokoro_tts_);
        tts_config_ = TtsModelConfig{};
        tts_config_ready_ = false;
        engine_status_ = CoreEngineStatus{};
        releasing_ = false;
    }
    if (asr_old) asr_old->release();
    if (campp_old) campp_old->release();
    if (mt_old) mt_old->release();
    if (tts_old) tts_old->release();
    asr_old.reset(); campp_old.reset(); mt_old.reset(); tts_old.reset();
    trim_native_heap(true);
}

void CoreSession::update_config(const SessionConfig& cfg) {
    bool cancel_tts = false, unload_tts = false, emit_subs = false, vad_changed = false;
    {
        std::lock_guard<std::mutex> lk(state_mu_);
        const std::string new_hw = utf8::trim(cfg.hotwords_csv);
        if (config_.hotwords_csv != new_hw) { last_recognition_notice_.clear(); ++hotword_revision_; }
        vad_changed = (config_.vad_preset_id != cfg.vad_preset_id);
        cancel_tts = (cfg.muted && !config_.muted) || (cfg.thermal_tier == "HOT" && config_.thermal_tier != "HOT");
        unload_tts = (cfg.muted && !config_.muted && manual_tts_in_flight_ == 0 && kokoro_tts_ != nullptr);
        emit_subs = (config_.ui_preview_suppressed && !cfg.ui_preview_suppressed);
        config_ = cfg;
        config_.hotwords_csv = new_hw;
        config_.locked_source_lang = normalize_source_lang_lock(cfg.locked_source_lang);
    }
    if (vad_changed) {
        std::string label;
        { std::lock_guard<std::mutex> vlk(vad_mu_); vad_.set_preset(VadPresetConfig::from_id(cfg.vad_preset_id)); label = vad_.backend_label(); }
        { std::lock_guard<std::mutex> lk(state_mu_); engine_status_.segmenter_backend = label; }
        emit_engine_status();
    }
    if (cancel_tts) cancel_playback();
    if (unload_tts) unload_tts_model();
    if (emit_subs) emit_subtitles_snapshot();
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
        if (!suppressed) { last_emitted_level_ = -1.0f; last_preview_upsert_ms_ = 0; }
        emit_now = !suppressed;
    }
    if (emit_now) emit_subtitles_snapshot();
}

void CoreSession::set_thermal_tier(const std::string& tier) {
    bool cancel_now = false;
    { std::lock_guard<std::mutex> lk(state_mu_); config_.thermal_tier = tier; cancel_now = (tier == "HOT"); }
    if (cancel_now) cancel_playback();
}

void CoreSession::handle_memory_pressure(bool severe) {
    std::shared_ptr<TranslatorEngine> mt;
    { std::lock_guard<std::mutex> lk(state_mu_); mt = translator_; }
    if (mt) mt->clear_cache();
    if (severe) cancel_playback();
    unload_tts_model();
    trim_native_heap();
}

AudioRouteStatus CoreSession::query_route_info() const { return audio_in_ ? audio_in_->query_route_info() : AudioRouteStatus{}; }
bool CoreSession::start_mic(const std::string& sid) { return start_mic_impl(sid, std::nullopt); }
bool CoreSession::start_mic_with_intent(const std::string& sid, uint64_t gen) { return start_mic_impl(sid, gen); }

bool CoreSession::start_mic_impl(const std::string& /*session_id*/, std::optional<uint64_t> expected_intent_gen) {
    if (expected_intent_gen && capture_intent_gen_.load(std::memory_order_acquire) != *expected_intent_gen) return false;
    int64_t epoch = 0, capture = 0;
    {
        std::lock_guard<std::mutex> lk(state_mu_);
        if (releasing_) return false;
        if (expected_intent_gen && capture_intent_gen_.load(std::memory_order_acquire) != *expected_intent_gen) return false;
        if (running_) return true;
        epoch = ++run_epoch_;
        capture = ++capture_serial_;
        ++record_serial_;
        running_ = true;
        paused_ = false;
        last_emitted_level_ = -1.0f;
        last_preview_upsert_ms_ = 0;
        last_preview_upsert_card_id_ = -1;
        last_recognition_notice_.clear();
        reset_active_stream_locked(false);
    }
    if (!audio_in_) return true;
    const bool ok = audio_in_->start_capture([this, epoch, capture](const float* pcm, size_t n) {
        {
            std::lock_guard<std::mutex> lk(state_mu_);
            if (!running_ || paused_ || run_epoch_ != epoch || capture_serial_ != capture) return;
        }
        push_audio(pcm, n);
    });
    bool abort_opened = false;
    {
        std::lock_guard<std::mutex> lk(state_mu_);
        const bool cancelled = expected_intent_gen && capture_intent_gen_.load(std::memory_order_acquire) != *expected_intent_gen;
        if (!ok || cancelled || releasing_ || !running_ || run_epoch_ != epoch || capture_serial_ != capture) {
            if (run_epoch_ == epoch) { running_ = paused_ = false; }
            abort_opened = ok;
        } else return true;
    }
    if (abort_opened) audio_in_->stop_capture();
    return false;
}

bool CoreSession::set_paused(bool paused) {
    int64_t epoch = 0, rec_serial = 0, capture = 0, playback_ser = 0;
    std::optional<Utterance> flushed_sent;
    {
        std::lock_guard<std::mutex> lk(state_mu_);
        if (!running_ || releasing_) return false;
        if (paused_ == paused) return true;
        epoch = run_epoch_; rec_serial = record_serial_; playback_ser = playback_serial_;
        if (paused) {
            paused_ = true;
            capture = ++capture_serial_;
            smoothed_level_ = last_emitted_level_ = 0.0f;
            flushed_sent = flush_held_sentence_locked();
        }
    }

    if (paused) {
        cancel_playback();
        emit_event("audioLevel", "0");
        if (flushed_sent) enqueue_translation(*flushed_sent);
        if (audio_in_ && !audio_in_->stop_capture()) {
            std::lock_guard<std::mutex> lk(state_mu_);
            if (run_epoch_ == epoch && capture_serial_ == capture) paused_ = false;
            return false;
        }
        std::vector<float> tail_pcm;
        { std::lock_guard<std::mutex> vlk(vad_mu_); tail_pcm = vad_.drain_pause_tail(); }
        EnqueueFinalOutcome out;
        {
            std::lock_guard<std::mutex> lk(state_mu_);
            if (owns_record_locked(epoch, rec_serial)) {
                const int ended_id = active_streaming_seg_id_ > 0 ? active_streaming_seg_id_ : segment_counter_++;
                active_streaming_seg_id_ = 0;
                probe_owner_ = 0;
                std::optional<SpeechSegment> tail_seg;
                if (!tail_pcm.empty()) {
                    const int64_t now = now_epoch_ms(), dur = samples_to_ms(tail_pcm.size());
                    tail_seg = SpeechSegment{ended_id, epoch, rec_serial, capture, playback_ser,
                                             std::max<int64_t>(0, now - dur), now, std::move(tail_pcm), "pause", true, 0};
                }
                auto live = active_utt_;
                active_utt_.reset();
                if (live) { live->ended = true; out = enqueue_final_item_locked({std::move(tail_seg), std::move(live), false}); }
                else if (tail_seg) out = enqueue_final_item_locked({std::move(tail_seg), nullptr, false});
            }
        }
        if (out.subtitles_changed) emit_subtitles_snapshot();
        if (out.backpressure) emit_event("backpressure", "true");
        kick_segments();
        return true;
    }

    const uint64_t intent_gen = capture_intent_gen_.load(std::memory_order_acquire);
    {
        std::lock_guard<std::mutex> lk(state_mu_);
        if (!running_ || releasing_ || run_epoch_ != epoch) return false;
        capture = ++capture_serial_;
        { std::lock_guard<std::mutex> vlk(vad_mu_); vad_.reset(); }
    }
    if (audio_in_) {
        const bool ok = audio_in_->start_capture([this, epoch, capture](const float* pcm, size_t n) {
            {
                std::lock_guard<std::mutex> lk(state_mu_);
                if (!running_ || paused_ || run_epoch_ != epoch || capture_serial_ != capture) return;
            }
            push_audio(pcm, n);
        });
        if (!ok) return false;
    }
    bool abort_resumed = false;
    {
        std::lock_guard<std::mutex> lk(state_mu_);
        if (running_ && !releasing_ && run_epoch_ == epoch && capture_serial_ == capture &&
            capture_intent_gen_.load(std::memory_order_acquire) == intent_gen) {
            paused_ = false;
            return true;
        }
        abort_resumed = (audio_in_ != nullptr);
    }
    if (abort_resumed) audio_in_->stop_capture();
    return false;
}

bool CoreSession::stop() {
    bool subs_changed = false;
    std::shared_ptr<Qwen3AsrEngine> asr_ref;
    {
        std::lock_guard<std::mutex> lk(state_mu_);
        ++run_epoch_; ++capture_serial_; ++record_serial_;
        running_ = paused_ = false;
        smoothed_level_ = last_emitted_level_ = 0.0f;
        deferred_mt_queue_.clear();
        reset_active_stream_locked(true, &subs_changed);
        asr_ref = asr_;
    }
    if (asr_ref) schedule_asr_stream_reset(asr_ref, 0, "AsrStreamReset");
    cancel_playback();
    if (subs_changed) emit_subtitles_snapshot();
    emit_event("backpressure", "false");
    emit_event("audioLevel", "0");
    const bool stop_ok = audio_in_ ? audio_in_->stop_capture() : true;
    bool unload_tts = false;
    { std::lock_guard<std::mutex> lk(state_mu_); unload_tts = (!running_ && manual_tts_in_flight_ == 0 && kokoro_tts_ != nullptr); }
    if (unload_tts) unload_tts_model();
    return stop_ok;
}

void CoreSession::cancel_pending_capture() {
    capture_intent_gen_.fetch_add(1, std::memory_order_acq_rel);
    if (audio_in_) audio_in_->cancel_pending_capture();
}

void CoreSession::wait_for_inference_idle() {
    std::unique_lock<std::mutex> lk(state_mu_);
    idle_cv_.wait(lk, [&]() {
        return !live_partial_in_flight_ && !processing_in_flight_ && segment_queue_.empty() &&
               probe_in_flight_ == 0 && mt_in_flight_ == 0;
    });
}

void CoreSession::flush_held_now() {
    std::optional<Utterance> flushed;
    { std::lock_guard<std::mutex> lk(state_mu_); flushed = flush_held_sentence_locked(); }
    if (flushed) enqueue_translation(*flushed);
}

std::optional<Utterance> CoreSession::flush_held_sentence_locked() {
    if (!held_sentence_) return std::nullopt;
    Utterance u = std::move(held_sentence_->utt);
    held_sentence_.reset();
    return u;
}

void CoreSession::reset_continuity_state_locked() {
    last_other_card_id_ = 0;
    last_other_speaker_id_.clear();
    last_other_end_ms_ = 0;
    last_other_unclosed_ = false;
    held_sentence_.reset();
}

void CoreSession::push_audio(const float* pcm, size_t n_samples) {
    if (!pcm || n_samples == 0) return;

    double sum_sq = 0.0;
    for (size_t i = 0; i < n_samples; i += 2) sum_sq += static_cast<double>(pcm[i]) * pcm[i];
    const float normalized = static_cast<float>(std::min(1.0, std::max(0.0, (std::sqrt((sum_sq * 2.0) / n_samples) - 0.004) * 9.5)));

    bool emit_level = false, allow_probe = false;
    float level_val = 0.0f, extra_grace = 0.0f;
    int64_t epoch = 0, rec_serial = 0, capture = 0, playback_ser = 0;
    std::optional<Utterance> expired_sent;
    const int64_t now_ms = now_epoch_ms();
    {
        std::lock_guard<std::mutex> lk(state_mu_);
        if (!running_ || paused_ || releasing_) return;
        epoch = run_epoch_; rec_serial = record_serial_; capture = capture_serial_; playback_ser = playback_serial_;
        const float alpha = normalized > smoothed_level_ ? 0.55f : 0.22f;
        smoothed_level_ = smoothed_level_ * (1.0f - alpha) + normalized * alpha;
        if (!config_.ui_preview_suppressed && (now_ms - last_level_emit_ms_ >= kAudioLevelEmitIntervalMs)) {
            const float q = smoothed_level_ < 0.015f ? 0.0f : smoothed_level_;
            if (last_emitted_level_ < 0.0f || (q == 0.0f && last_emitted_level_ > 0.0f) || std::fabs(q - last_emitted_level_) >= 0.025f) {
                last_level_emit_ms_ = now_ms;
                last_emitted_level_ = q;
                emit_level = true;
                level_val = q;
            }
        }
        allow_probe = (campp_ != nullptr && config_.multi_speaker_enabled && probe_owner_ == 0);
        if (held_sentence_) {
            const int64_t lim = (active_utt_ && !active_utt_->ended) ? kUnclosedTailActiveHoldMs : kUnclosedTailHoldMs;
            if (now_ms - held_sentence_->armed_at_ms >= lim) expired_sent = flush_held_sentence_locked();
        }
        // Syntax-aware adaptive VAD hangover protects slow/deliberative mid-sentence thinking pauses
        if (active_utt_ && !active_utt_->ended) {
            const std::string p = utf8::ascii_tolower(utf8::trim(config_.vad_preset_id));
            const float grace = p == "fast" ? 0.65f : p == "long" ? 1.15f : 1.45f;
            const double total_sec = static_cast<double>(active_utt_->stream_base_sample + active_utt_->pushed_samples + active_utt_->pending_pcm.size()) / kSampleRate;
            if (std::max(0.0, total_sec - active_utt_->last_commit_audio_sec) < 24.0) {
                if (!active_utt_->last_live_tail.empty()) {
                    if (SentenceCommitter::is_tail_syntactically_incomplete(active_utt_->last_live_tail)) extra_grace = grace;
                } else if (active_utt_->steps_completed == 0 && active_utt_->audio_pcm.size() >= 8000 && active_utt_->audio_pcm.size() < 64000) {
                    extra_grace = grace * 0.65f;
                }
            }
        }
    }
    if (emit_level) { char b[32]; std::snprintf(b, sizeof(b), "%.4f", level_val); emit_event("audioLevel", b); }
    if (expired_sent) enqueue_translation(*expired_sent);

    EndpointTickResult tick;
    int64_t win_ver = 0, win_head = 0;
    {
        std::lock_guard<std::mutex> vlk(vad_mu_);
        tick = vad_.accept_endpoint_frame(pcm, n_samples, allow_probe, extra_grace);
        win_ver = vad_.window_version();
        win_head = vad_.window_head();
    }

    bool kick_partial = false, kick_seg = false, do_probe = false, subs_changed = false, backpressure_on = false;
    int probe_seg_id = 0;
    std::vector<float> probe_audio;
    std::shared_ptr<Qwen3AsrEngine> stale_asr;
    int64_t stale_stream_id = 0;
    {
        std::lock_guard<std::mutex> lk(state_mu_);
        if (!owns_record_locked(epoch, rec_serial) || capture_serial_ != capture) return;
        if (tick.started && !tick.pre_roll_audio.empty()) {
            const int seg_id = segment_counter_++;
            active_streaming_seg_id_ = seg_id;
            subs_changed = handle_utterance_start_locked(seg_id, epoch, rec_serial, capture, playback_ser,
                                                         tick.pre_roll_audio, &stale_asr, &stale_stream_id);
            if (active_utt_) active_utt_->vad_window_ver = win_ver;
        } else {
            if (!tick.live_frame.empty() && active_streaming_seg_id_ > 0) {
                handle_utterance_audio_locked(active_streaming_seg_id_, tick.live_frame.data(), tick.live_frame.size(), tick.frame_has_speech);
                kick_partial = true;
            }
            if (tick.ended) {
                probe_owner_ = 0;
                const int ended_id = active_streaming_seg_id_ > 0 ? active_streaming_seg_id_ : segment_counter_++;
                active_streaming_seg_id_ = 0;
                int64_t prev_comm_end = 0;
                std::string prev_comm_txt;
                if (active_utt_ && active_utt_->segment_id == ended_id && active_utt_->committer.committed_count() > 0) {
                    prev_comm_end = active_utt_->started_at_ms + static_cast<int64_t>(std::llround(active_utt_->last_commit_audio_sec * 1000.0));
                    prev_comm_txt = active_utt_->last_committed_sentence_text;
                }
                const int64_t remain_ms = samples_to_ms(tick.remainder_start.size());
                std::optional<SpeechSegment> seg;
                int64_t seg_end_ms = 0;
                if (!tick.end_audio.empty()) {
                    seg_end_ms = std::max<int64_t>(0, now_epoch_ms() - remain_ms);
                    const int64_t dur = samples_to_ms(tick.end_audio.size());
                    seg = SpeechSegment{ended_id, epoch, rec_serial, capture, playback_ser,
                                        std::max<int64_t>(0, seg_end_ms - dur), seg_end_ms, std::move(tick.end_audio),
                                        tick.end_cause.empty() ? "silence" : tick.end_cause, false, 0};
                }
                const auto eo = handle_utterance_end_locked(ended_id, std::move(seg), !tick.remainder_start.empty());
                subs_changed = subs_changed || eo.subtitles_changed;
                backpressure_on = eo.backpressure;
                kick_seg = true;
                if (!tick.remainder_start.empty()) {
                    const int next_id = segment_counter_++;
                    active_streaming_seg_id_ = next_id;
                    const bool rewound = (seg_end_ms > 0 && prev_comm_end > seg_end_ms);
                    const int64_t min_start = rewound ? prev_comm_end : seg_end_ms;
                    const size_t ov = rewound ? std::min<size_t>(tick.remainder_start.size(),
                        static_cast<size_t>(std::llround((static_cast<double>(prev_comm_end - seg_end_ms) / 1000.0) * kSampleRate))) : 0;
                    if (handle_utterance_start_locked(next_id, epoch, rec_serial, capture, playback_ser, tick.remainder_start,
                                                      &stale_asr, &stale_stream_id, ov, min_start)) subs_changed = true;
                    if (active_utt_) {
                        active_utt_->vad_window_ver = win_ver;
                        if (rewound && !prev_comm_txt.empty()) active_utt_->committer.seed_boundary_echo(prev_comm_txt);
                    }
                }
            } else if (!tick.probe_audio.empty() && probe_owner_ == 0 && active_streaming_seg_id_ > 0) {
                const bool skip = active_utt_ && (active_utt_->committer.committed_count() > 0 ||
                    (static_cast<double>(tick.probe_audio.size()) / kSampleRate) - active_utt_->last_commit_audio_sec < 6.0);
                if (!skip) { do_probe = true; probe_seg_id = active_streaming_seg_id_; probe_audio = std::move(tick.probe_audio); }
            }
        }
    }
    if (stale_asr && stale_stream_id > 0) schedule_asr_stream_reset(stale_asr, stale_stream_id, "AsrResetStale");
    if (subs_changed) emit_subtitles_snapshot();
    if (backpressure_on) emit_event("backpressure", "true");
    if (kick_seg) kick_segments();
    else if (kick_partial) maybe_kick_live_partial();
    if (do_probe) kick_mid_stream_probe(probe_seg_id, epoch, rec_serial, capture, playback_ser, win_ver, win_head, std::move(probe_audio));
}

bool CoreSession::handle_utterance_start_locked(
    int segment_id, int64_t epoch, int64_t rec_serial, int64_t capture, int64_t playback_ser,
    const std::vector<float>& pre_roll, std::shared_ptr<Qwen3AsrEngine>* stale_asr_out, int64_t* stale_stream_id_out,
    size_t overlap_prefix_samples, int64_t min_report_start_ms
) {
    bool subs_changed = false;
    if (active_utt_) {
        auto stale = active_utt_;
        active_utt_.reset();
        stale->ended = true;
        subs_changed = finish_or_discard_live_locked(*stale);
        if (stale->native_stream_id > 0 && asr_) {
            if (stale_asr_out) *stale_asr_out = asr_;
            if (stale_stream_id_out) *stale_stream_id_out = stale->native_stream_id;
        }
    }
    auto u = std::make_shared<LiveUtteranceState>();
    u->segment_id = segment_id;
    u->item_id = assembler_.allocate_record_id();
    u->run_epoch = epoch; u->record_serial = rec_serial; u->capture_serial = capture; u->playback_serial = playback_ser;
    u->locked_lang = config_.locked_source_lang;
    u->hotwords_csv = config_.hotwords_csv;
    u->hotword_revision = hotword_revision_;
    u->pending_pcm = u->audio_pcm = pre_roll;
    u->committer = SentenceCommitter(segment_id);
    u->started_at_ms = std::max<int64_t>(0, now_epoch_ms() - samples_to_ms(pre_roll.size()));
    u->overlap_prefix_samples = overlap_prefix_samples;
    u->min_report_start_ms = min_report_start_ms;
    active_utt_ = std::move(u);
    return subs_changed;
}

void CoreSession::handle_utterance_audio_locked(int segment_id, const float* frame, size_t n, bool frame_has_speech) {
    if (!active_utt_ || active_utt_->segment_id != segment_id || active_utt_->ended) return;
    if (frame_has_speech) active_utt_->vad_speech_since_step = true;
    active_utt_->pending_pcm.insert(active_utt_->pending_pcm.end(), frame, frame + n);
    active_utt_->audio_pcm.insert(active_utt_->audio_pcm.end(), frame, frame + n);
}

CoreSession::EnqueueFinalOutcome CoreSession::handle_utterance_end_locked(int segment_id, std::optional<SpeechSegment> seg, bool had_valley_split) {
    if (active_utt_ && active_utt_->segment_id == segment_id) {
        auto live = active_utt_;
        active_utt_.reset();
        live->ended = true;
        live->had_valley_split = had_valley_split;
        return enqueue_final_item_locked({std::move(seg), std::move(live), false});
    }
    return seg ? enqueue_final_item_locked({std::move(seg), nullptr, false}) : EnqueueFinalOutcome{};
}

CoreSession::EnqueueFinalOutcome CoreSession::enqueue_final_item_locked(PendingFinalItem item) {
    EnqueueFinalOutcome out;
    const int64_t epoch = item.segment ? item.segment->run_epoch : (item.live ? item.live->run_epoch : -1);
    const int64_t rec = item.segment ? item.segment->record_serial : (item.live ? item.live->record_serial : -1);
    if (!owns_record_locked(epoch, rec)) return out;

    const bool is_pause = item.segment && item.segment->pause_tail;
    if (segment_queue_.size() >= kMaxSegmentQueue) {
        int replace = -1;
        for (size_t i = 0; i < segment_queue_.size(); ++i) {
            if (!segment_queue_[i].segment || !segment_queue_[i].segment->pause_tail) { replace = static_cast<int>(i); break; }
        }
        if (replace >= 0) {
            auto evicted = std::move(segment_queue_[static_cast<size_t>(replace)]);
            segment_queue_.erase(segment_queue_.begin() + replace);
            if (evicted.live) out.subtitles_changed = out.subtitles_changed || finish_or_discard_live_locked(*evicted.live);
        } else if (!is_pause) {
            if (item.live) out.subtitles_changed = out.subtitles_changed || finish_or_discard_live_locked(*item.live);
            out.backpressure = segment_queue_.size() >= 3;
            return out;
        }
    }
    segment_queue_.push_back(std::move(item));
    out.backpressure = segment_queue_.size() >= 3;
    return out;
}

size_t CoreSession::current_partial_hop_samples_locked(const LiveUtteranceState& live) const {
    if (live.steps_completed == 0) return kFirstStreamHopSamples;
    const bool warm = is_thermal_warm_locked();
    if (SentenceCommitter::has_internal_sentence_boundary(live.last_live_tail)) {
        return warm ? kWarmConfirmStreamHopSamples : kConfirmStreamHopSamples;
    }
    const size_t rem = kEncBlockSamples - ((live.pushed_samples + live.pending_carry_samples) % kEncBlockSamples);
    size_t aligned = rem >= 16000u ? rem : (rem + kEncBlockSamples);
    if (warm && mt_in_flight_ > 0 && aligned < 40000u) aligned += 16000u;
    return aligned;
}

void CoreSession::maybe_kick_live_partial() {
    bool tts_needs_cpu = false;
    if (tts_synth_in_flight_.load(std::memory_order_acquire)) {
        const int64_t tok = active_tts_stream_token_.load(std::memory_order_acquire);
        if (audio_out_ && tok > 0) {
            const auto st = audio_out_->query_stream_stats(tok);
            tts_needs_cpu = (!st.active || st.queued_ms < 4500);
        } else tts_needs_cpu = true;
    }

    std::shared_ptr<LiveUtteranceState> live;
    {
        std::lock_guard<std::mutex> lk(state_mu_);
        if (releasing_ || !active_utt_ || active_utt_->ended || live_partial_in_flight_ || processing_in_flight_ ||
            !segment_queue_.empty() || !asr_ || is_thermal_hot_locked() ||
            !owns_record_locked(active_utt_->run_epoch, active_utt_->record_serial) ||
            active_utt_->pushed_samples >= kMaxLivePartialPushedSamples) return;
        const size_t new_pending = active_utt_->pending_pcm.size() > active_utt_->pending_carry_samples
            ? (active_utt_->pending_pcm.size() - active_utt_->pending_carry_samples) : 0;
        if (new_pending < current_partial_hop_samples_locked(*active_utt_)) return;
        if (active_utt_->steps_completed >= 1) {
            if (!active_utt_->vad_speech_since_step) return;
            if (max_window_rms_20ms(active_utt_->pending_pcm.data() + active_utt_->pending_carry_samples, new_pending) < kSilenceDeltaPeakRms) return;
        }
        if (mt_in_flight_ > 0 && new_pending < 48000) return;
        if (tts_needs_cpu && !SentenceCommitter::has_internal_sentence_boundary(active_utt_->last_live_tail) && new_pending < 96000) return;
        if (mt_in_flight_ > 0 && active_utt_->last_step_end_wall_ms > 0 &&
            (now_epoch_ms() - active_utt_->last_step_end_wall_ms) < current_busy_cooldown_ms_locked()) return;
        live_partial_in_flight_ = true;
        ++active_scheduler_tasks_;
        live = active_utt_;
    }

    scheduler_->submit(InferenceScheduler::Lane::Asr, InferenceScheduler::Priority::High, "CoreLivePartial",
        [this, live](const InferenceScheduler::TaskContext& ctx) {
            ActiveTaskGuard tg{state_mu_, active_scheduler_tasks_, idle_cv_};
            if (!ctx.cancelled) run_single_live_partial(live);
            bool has_segs = false, allow_rekick = false;
            {
                std::lock_guard<std::mutex> lk(state_mu_);
                live->last_step_end_wall_ms = now_epoch_ms();
                live_partial_in_flight_ = false;
                allow_rekick = !releasing_ && !ctx.cancelled;
                has_segs = allow_rekick && !segment_queue_.empty();
                idle_cv_.notify_all();
            }
            if (has_segs) kick_segments();
            else if (allow_rekick) maybe_kick_live_partial();
        });
}

void CoreSession::kick_segments() {
    {
        std::lock_guard<std::mutex> lk(state_mu_);
        if (releasing_ || processing_in_flight_ || segment_queue_.empty() || !asr_) return;
        processing_in_flight_ = true;
        ++active_scheduler_tasks_;
    }
    scheduler_->submit(InferenceScheduler::Lane::Asr, InferenceScheduler::Priority::Critical, "CoreDrainSegments",
        [this](const InferenceScheduler::TaskContext& ctx) {
            ActiveTaskGuard tg{state_mu_, active_scheduler_tasks_, idle_cv_};
            if (!ctx.cancelled) drain_segment_queue();
            bool more = false, allow_rekick = false;
            {
                std::lock_guard<std::mutex> lk(state_mu_);
                processing_in_flight_ = false;
                allow_rekick = !releasing_ && !ctx.cancelled;
                more = allow_rekick && !segment_queue_.empty();
                idle_cv_.notify_all();
            }
            if (more) kick_segments();
            else if (allow_rekick) maybe_kick_live_partial();
        });
}

void CoreSession::kick_mid_stream_probe(
    int seg_id, int64_t epoch, int64_t rec_serial, int64_t capture, int64_t playback_ser,
    int64_t win_ver, int64_t win_head, std::vector<float> probe_audio
) {
    int64_t ticket = 0;
    std::shared_ptr<CamppEngine> campp_ref;
    SpeakerClusterer clusterer_copy;
    bool multi_spk = false;
    {
        std::lock_guard<std::mutex> lk(state_mu_);
        if (releasing_ || !campp_ || !config_.multi_speaker_enabled || probe_owner_ != 0) return;
        ticket = probe_owner_ = ++next_probe_id_;
        ++probe_in_flight_;
        ++active_scheduler_tasks_;
        campp_ref = campp_;
        clusterer_copy = clusterer_;
        multi_spk = config_.multi_speaker_enabled;
    }

    scheduler_->submit(InferenceScheduler::Lane::Npu, InferenceScheduler::Priority::Normal, "CoreMidProbe",
        [this, seg_id, epoch, rec_serial, capture, playback_ser, win_ver, win_head, ticket, multi_spk,
         clusterer_copy = std::move(clusterer_copy), campp_ref, probe_audio = std::move(probe_audio)](
            const InferenceScheduler::TaskContext& ctx) mutable {
            ActiveTaskGuard tg{state_mu_, active_scheduler_tasks_, idle_cv_};
            size_t cut_sample = 0;
            if (!ctx.cancelled) {
                auto ext = [&](const float* p, size_t n) -> SpeakerExtractOut {
                    const auto r = campp_ref->extract_masked(p, n, nullptr, 0, 270, kSampleRate);
                    return {r.embedding, static_cast<float>(r.clean_duration_sec), r.low_quality, r.error.empty() && !r.embedding.empty()};
                };
                cut_sample = SpeakerSwitchAnalyzer::probe_mid_stream_speaker_switch(multi_spk, clusterer_copy, probe_audio.data(), probe_audio.size(), ext);
            }

            bool kick_seg = false, subs_changed = false, backpressure_on = false;
            std::shared_ptr<Qwen3AsrEngine> stale_asr;
            int64_t stale_stream_id = 0;
            if (!ctx.cancelled && cut_sample > 0 && cut_sample < probe_audio.size()) {
                std::lock_guard<std::mutex> lk(state_mu_);
                const bool committed = active_utt_ && active_utt_->segment_id == seg_id && active_utt_->committer.committed_count() > 0;
                if (!releasing_ && !committed && owns_record_locked(epoch, rec_serial) &&
                    capture_serial_ == capture && probe_owner_ == ticket && active_streaming_seg_id_ == seg_id) {
                    const float cut_rms = SpeakerSwitchAnalyzer::window_rms(probe_audio.data(), probe_audio.size(), cut_sample, 800);
                    const size_t ov = (cut_rms >= 0.015f && cut_sample > 24000) ? 5600u : 0u;
                    std::vector<float> remain;
                    bool vad_same = false;
                    int64_t new_vad_ver = win_ver;
                    {
                        std::lock_guard<std::mutex> vlk(vad_mu_);
                        if (vad_.window_version() == win_ver && vad_.window_head() == win_head) {
                            vad_.consume_prefix(cut_sample - ov);
                            remain = vad_.peek_ring_copy();
                            new_vad_ver = vad_.window_version();
                            vad_same = true;
                        }
                    }
                    if (vad_same) {
                        const int64_t rem_ms = samples_to_ms(remain.size() > ov ? remain.size() - ov : 0);
                        const int64_t end_ms = std::max<int64_t>(0, now_epoch_ms() - rem_ms);
                        const int64_t dur_ms = samples_to_ms(cut_sample);
                        SpeechSegment first{seg_id, epoch, rec_serial, capture, playback_ser,
                                            std::max<int64_t>(0, end_ms - dur_ms), end_ms,
                                            std::vector<float>(probe_audio.begin(), probe_audio.begin() + static_cast<ptrdiff_t>(cut_sample)),
                                            "speakerSwitch", false, 0};
                        active_streaming_seg_id_ = 0;
                        const auto eo = handle_utterance_end_locked(seg_id, std::move(first), true);
                        subs_changed = eo.subtitles_changed;
                        backpressure_on = eo.backpressure;
                        kick_seg = true;
                        if (!remain.empty()) {
                            const int next_id = segment_counter_++;
                            active_streaming_seg_id_ = next_id;
                            if (handle_utterance_start_locked(next_id, epoch, rec_serial, capture, playback_ser, remain,
                                                              &stale_asr, &stale_stream_id, ov, end_ms)) subs_changed = true;
                            if (active_utt_) active_utt_->vad_window_ver = new_vad_ver;
                        }
                    }
                }
            }
            if (stale_asr && stale_stream_id > 0) schedule_asr_stream_reset(stale_asr, stale_stream_id, "AsrResetStale");
            if (subs_changed) emit_subtitles_snapshot();
            if (backpressure_on) emit_event("backpressure", "true");
            {
                std::lock_guard<std::mutex> lk(state_mu_);
                if (probe_owner_ == ticket) probe_owner_ = 0;
                --probe_in_flight_;
                idle_cv_.notify_all();
            }
            if (kick_seg) kick_segments();
        });
}

LanguageBasis CoreSession::resolve_lang_basis(const std::string& lang, const std::string& locked_lang, bool from_model) {
    if (locked_lang != "auto" && !locked_lang.empty()) return LanguageBasis::Manual;
    if (from_model) return LanguageBasis::Model;
    if (lang == "und" || lang.empty()) return LanguageBasis::Unknown;
    return lang == "en" ? LanguageBasis::Tentative : LanguageBasis::Script;
}

std::pair<std::string, LanguageBasis> CoreSession::resolve_asr_lang(
    const std::string& raw_model_lang, const std::string& text, const std::string& locked_lang
) {
    const std::string def = (locked_lang == "auto") ? "und" : locked_lang;
    const std::string ml = (locked_lang == "auto") ? map_qwen3_language_to_code(raw_model_lang) : "";
    std::string lang = (locked_lang != "auto") ? locked_lang : (!ml.empty() ? ml : detect_text_language(text, locked_lang));
    if (lang.empty()) lang = def;
    return {lang, resolve_lang_basis(lang, locked_lang, !ml.empty())};
}

void CoreSession::emit_live_preview_tail(
    const std::shared_ptr<LiveUtteranceState>& live, int64_t item_id, int64_t epoch, int64_t rec_serial,
    const std::string& raw_text, const std::string& default_lang, bool strip_committed
) {
    bool emit_now = false;
    {
        std::lock_guard<std::mutex> lk(state_mu_);
        if (!owns_record_locked(epoch, rec_serial)) return;
        if (live && strip_committed && live->ended) return;
        const std::string tail = (strip_committed && live) ? live->committer.extract_live_preview_tail(raw_text) : raw_text;
        if (live && strip_committed) live->last_live_tail = tail;
        if (!tail.empty() && assembler_.upsert_live_tail(item_id, tail, default_lang, now_epoch_ms(), false)) {
            emit_now = !config_.ui_preview_suppressed;
        }
    }
    if (emit_now) emit_subtitle_upsert(item_id, false);
}

void CoreSession::run_single_live_partial(std::shared_ptr<LiveUtteranceState> live) {
    std::shared_ptr<Qwen3AsrEngine> asr_ref;
    std::vector<float> delta;
    std::string locked_lang, hotwords_csv;
    int64_t stream_id = 0;
    const int64_t epoch = live->run_epoch, rec_serial = live->record_serial;
    {
        std::lock_guard<std::mutex> lk(state_mu_);
        if (live->ended || !owns_record_locked(epoch, rec_serial) || !asr_) return;
        asr_ref = asr_; locked_lang = live->locked_lang; hotwords_csv = live->hotwords_csv; stream_id = live->native_stream_id;
    }
    if (stream_id <= 0) {
        stream_id = asr_ref->stream_begin(locked_lang == "auto" ? "" : locked_lang, hotwords_csv);
        if (stream_id <= 0) return;
        std::lock_guard<std::mutex> lk(state_mu_);
        live->native_stream_id = stream_id;
        if (live->ended || !owns_record_locked(epoch, rec_serial)) return;
    }
    {
        std::lock_guard<std::mutex> lk(state_mu_);
        if (live->ended || !owns_record_locked(epoch, rec_serial)) return;
        delta = std::move(live->pending_pcm);
        live->pending_pcm.clear();
        live->pending_carry_samples = 0;
        live->vad_speech_since_step = false;
        if (delta.empty()) return;
        live->pushed_samples += delta.size();
    }

    const std::string default_lang = locked_lang == "auto" ? "und" : locked_lang;
    const int64_t t0 = now_epoch_ms();
    const auto step = asr_ref->stream_step(stream_id, delta.data(), delta.size(), false,
        [this, live, epoch, rec_serial, default_lang](const std::string& stable, const std::string& unstable) {
            emit_live_preview_tail(live, live->item_id, epoch, rec_serial, stable + unstable, default_lang, true);
        });
    const int64_t asr_ms = now_epoch_ms() - t0;

    std::vector<CommittedSentence> committed_batch;
    std::vector<std::vector<float>> committed_slices;
    std::string uncommitted_tail, native_prefix_to_commit, resolved_lang = default_lang;
    LanguageBasis lang_basis = LanguageBasis::Unknown;
    bool emit_tail_ui = false;
    {
        std::lock_guard<std::mutex> lk(state_mu_);
        if (live->ended || !owns_record_locked(epoch, rec_serial)) return;
        if (replay_tel_.active) {
            const int64_t wall = now_epoch_ms();
            ++replay_tel_.partial_step_count;
            if (step.encoder_ms > 0) replay_tel_.asr_encoder_ms_total += step.encoder_ms;
            if (step.prefill_ms > 0) replay_tel_.asr_prefill_ms_total += step.prefill_ms;
            if (step.decode_ms > 0) replay_tel_.asr_decode_ms_total += step.decode_ms;
            if (step.lock_wait_ms > 0) replay_tel_.asr_lock_wait_ms_total += step.lock_wait_ms;
            if (step.queue_wait_ms > 0) replay_tel_.asr_queue_wait_ms_total += step.queue_wait_ms;
            if (step.cached_kv_tokens > 0) { replay_tel_.asr_cached_kv_sum += step.cached_kv_tokens; ++replay_tel_.asr_cached_kv_count; }
            if (step.skipped_busy) ++replay_tel_.skipped_busy_partial_count;
            else {
                if (auto it = replay_tel_.last_partial_wall_by_item.find(live->segment_id); it != replay_tel_.last_partial_wall_by_item.end()) {
                    replay_tel_.max_partial_gap_ms = std::max(replay_tel_.max_partial_gap_ms, std::max<int64_t>(0, wall - it->second));
                }
                replay_tel_.last_partial_wall_by_item[live->segment_id] = wall;
            }
        }
        if (step.skipped_busy || !step.error.empty()) return;

        ++live->steps_completed;
        const std::string full_clean = utf8::trim(step.full_text);
        std::tie(resolved_lang, lang_basis) = resolve_asr_lang(step.language, full_clean, locked_lang);
        const double audio_sec = step.audio_sec > 0.0 ? step.audio_sec : (static_cast<double>(live->pushed_samples) / kSampleRate);
        auto upd = live->committer.on_partial(full_clean, audio_sec);
        live->last_live_tail = upd.uncommitted_text;
        if (!upd.committed.empty()) {
            native_prefix_to_commit = live->committer.native_committed_prefix();
            live->last_commit_audio_sec = upd.committed.back().end_sec;
            live->last_committed_sentence_text = upd.committed.back().text;
            uncommitted_tail = upd.uncommitted_text;
            for (const auto& cs : upd.committed) {
                committed_slices.push_back(slice_pcm_range(live->audio_pcm, live->audio_pcm_base_sample,
                    cs.start_sec, cs.end_sec, live->overlap_prefix_samples, false));
            }
            committed_batch = std::move(upd.committed);
        } else if (!utf8::trim(upd.uncommitted_text).empty() &&
                   assembler_.upsert_live_tail(live->item_id, upd.uncommitted_text, resolved_lang, now_epoch_ms(), true)) {
            emit_tail_ui = !config_.ui_preview_suppressed;
        }
    }
    if (emit_tail_ui) emit_subtitle_upsert(live->item_id, false);
    if (!committed_batch.empty()) {
        if (!utf8::trim(native_prefix_to_commit).empty()) asr_ref->stream_commit_prefix(stream_id, native_prefix_to_commit);
        for (size_t i = 0; i < committed_batch.size(); ++i) {
            dispatch_committed_sentence(live, committed_batch[i], committed_slices[i], resolved_lang, lang_basis, asr_ms,
                                        (i + 1 == committed_batch.size()) ? uncommitted_tail : "", false, "silence");
        }
    }
    maybe_soft_reset_stream(live);
}

void CoreSession::maybe_soft_reset_stream(const std::shared_ptr<LiveUtteranceState>& live) {
    std::shared_ptr<Qwen3AsrEngine> asr_ref;
    int64_t old_stream_id = 0;
    size_t new_base_sample = 0;
    std::vector<float> carry_audio;
    std::string locked_lang, hotwords_csv;
    const int64_t epoch = live->run_epoch, rec_serial = live->record_serial;
    {
        std::lock_guard<std::mutex> lk(state_mu_);
        if (live->native_stream_id <= 0 || live->ended || !owns_record_locked(epoch, rec_serial) || !asr_ ||
            live->committer.committed_text().empty()) return;
        const bool warm = is_thermal_warm_locked();
        const double trigger_sec = warm ? 8.0 : 10.0, min_shed_sec = warm ? 5.0 : 6.0;
        const double stream_sec = static_cast<double>(live->pushed_samples) / kSampleRate;
        if (stream_sec < trigger_sec || (!live->committer.last_commit_was_terminal() && stream_sec < 20.0)) return;

        const size_t old_base = live->stream_base_sample, old_end = old_base + live->pushed_samples;
        const auto hint = live->committer.get_soft_reset_hint();
        if (hint.est_boundary_sec - (static_cast<double>(old_base) / kSampleRate) < min_shed_sec) return;
        const size_t hard_min = old_base + std::max<size_t>(64000, static_cast<size_t>(std::llround((min_shed_sec - 1.0) * kSampleRate)));
        if (old_end <= kSoftResetMinCarrySamples || hard_min >= old_end - kSoftResetMinCarrySamples) return;
        const size_t hard_max = old_end - kSoftResetMinCarrySamples;
        const size_t smin = std::max(hard_min, std::min(hard_max, static_cast<size_t>(std::floor(hint.min_search_sec * kSampleRate))));
        const size_t smax = std::max(smin, std::min(hard_max, static_cast<size_t>(std::ceil(hint.max_search_sec * kSampleRate))));
        const size_t fb = std::max(hard_min, std::min(hard_max, static_cast<size_t>(std::llround(hint.est_boundary_sec * kSampleRate))));
        const size_t pb = live->audio_pcm_base_sample;
        const size_t rmin = smin > pb ? (smin - pb) : 0;
        const size_t rmax = smax > pb ? std::min(live->audio_pcm.size(), smax - pb) : 0;
        const size_t rfb = fb > pb ? std::min(live->audio_pcm.size(), fb - pb) : 0;
        const size_t rel_cut = (rmax > rmin && rmax - rmin >= 640 && rmax <= live->audio_pcm.size())
            ? find_lowest_energy_valley(live->audio_pcm.data(), live->audio_pcm.size(), rmin, rmax, 640, 320) : rfb;
        new_base_sample = pb + rel_cut;
        if (old_end <= new_base_sample) return;
        const size_t carry = old_end - new_base_sample;
        if (carry < kSoftResetMinCarrySamples || static_cast<double>(carry) / kSampleRate > 5.0) return;

        const size_t clamped_end = std::min(pb + live->audio_pcm.size(), old_end);
        if (new_base_sample >= pb && new_base_sample < clamped_end) {
            carry_audio.assign(live->audio_pcm.begin() + static_cast<ptrdiff_t>(new_base_sample - pb),
                               live->audio_pcm.begin() + static_cast<ptrdiff_t>(clamped_end - pb));
        }
        old_stream_id = live->native_stream_id;
        live->native_stream_id = 0;
        asr_ref = asr_; locked_lang = live->locked_lang; hotwords_csv = live->hotwords_csv;
    }

    asr_ref->stream_reset(old_stream_id);
    const int64_t new_id = asr_ref->stream_begin(locked_lang == "auto" ? "" : locked_lang, hotwords_csv);
    if (new_id <= 0) return;
    {
        std::lock_guard<std::mutex> lk(state_mu_);
        if (live->ended || !owns_record_locked(epoch, rec_serial)) { asr_ref->stream_reset(new_id); return; }
        live->native_stream_id = new_id;
        if (!carry_audio.empty()) live->pending_pcm.insert(live->pending_pcm.begin(), carry_audio.begin(), carry_audio.end());
        live->pending_carry_samples = carry_audio.size();
        live->stream_base_sample = new_base_sample;
        live->pushed_samples = 0;
        if (new_base_sample > live->audio_pcm_base_sample) {
            const size_t trim_n = std::min(live->audio_pcm.size(), new_base_sample - live->audio_pcm_base_sample);
            if (trim_n > 0) {
                live->audio_pcm.erase(live->audio_pcm.begin(), live->audio_pcm.begin() + static_cast<ptrdiff_t>(trim_n));
                live->audio_pcm_base_sample += trim_n;
            }
        }
        bool vad_trimmed = false;
        const size_t shed_vad = new_base_sample > live->vad_shed_samples ? (new_base_sample - live->vad_shed_samples) : 0;
        if (shed_vad > 0 && active_utt_.get() == live.get() && live->vad_window_ver > 0) {
            std::lock_guard<std::mutex> vlk(vad_mu_);
            if (vad_.consume_committed_prefix(live->vad_window_ver, shed_vad)) { live->vad_shed_samples += shed_vad; vad_trimmed = true; }
        }
        const double new_base_sec = static_cast<double>(new_base_sample) / kSampleRate;
        live->last_commit_audio_sec = new_base_sec;
        live->committer.rebase_after_soft_reset(new_base_sec, live->last_committed_sentence_text);
        log_info("CoreSession", "[SoftReset] seg=%d newBase=%dms carry=%dms vadTrim=%d resets=%d",
                 live->segment_id, static_cast<int>(std::llround(new_base_sec * 1000.0)),
                 static_cast<int>(samples_to_ms(carry_audio.size())), vad_trimmed ? 1 : 0, live->committer.soft_reset_count());
    }
}

void CoreSession::drain_segment_queue() {
    while (true) {
        PendingFinalItem item;
        bool bp = false;
        {
            std::lock_guard<std::mutex> lk(state_mu_);
            if (segment_queue_.empty()) break;
            item = std::move(segment_queue_.front());
            segment_queue_.pop_front();
            bp = segment_queue_.size() >= 3;
        }
        emit_event("backpressure", bp ? "true" : "false");
        process_final_item(std::move(item));
    }
}

SpeakerExtractOut CoreSession::run_campp_extract(const float* pcm, size_t n) {
    std::shared_ptr<CamppEngine> campp_ref;
    { std::lock_guard<std::mutex> lk(state_mu_); campp_ref = campp_; }
    if (!campp_ref || !pcm || n < 400) return {};
    if (campp_ref->is_npu()) {
        auto prom = std::make_shared<std::promise<SpeakerExtractOut>>();
        auto fut = prom->get_future();
        auto copy = std::make_shared<std::vector<float>>(pcm, pcm + n);
        scheduler_->submit(InferenceScheduler::Lane::Npu, InferenceScheduler::Priority::Normal, "CamppNpuSlice",
            [campp_ref, copy, prom](const InferenceScheduler::TaskContext& ctx) {
                if (ctx.cancelled) { prom->set_value({}); return; }
                const auto r = campp_ref->extract_masked(copy->data(), copy->size(), nullptr, 0, 270, kSampleRate);
                prom->set_value({r.embedding, static_cast<float>(r.clean_duration_sec), r.low_quality, r.error.empty() && !r.embedding.empty()});
            });
        return fut.get();
    }
    const auto r = campp_ref->extract_masked(pcm, n, nullptr, 0, 270, kSampleRate);
    return {r.embedding, static_cast<float>(r.clean_duration_sec), r.low_quality, r.error.empty() && !r.embedding.empty()};
}

SpeakerAnalysis CoreSession::run_speaker_analysis(int segment_id, const float* pcm, size_t n) {
    SpeakerAnalysis out{segment_id, {}, std::nullopt, static_cast<float>(n) / kSampleRate, 0.0f, n < 400, 0};
    bool need_spk = false;
    std::vector<std::vector<float>> anchors;
    {
        std::lock_guard<std::mutex> lk(state_mu_);
        need_spk = campp_ && (config_.multi_speaker_enabled || (config_.voiceprint_enabled && !self_anchors_.empty()));
        anchors = self_anchors_;
    }
    if (!need_spk || !pcm || n < 400) return out;
    const int64_t t0 = now_epoch_ms();
    const auto ext = run_campp_extract(pcm, n);
    out.speaker_ms = now_epoch_ms() - t0;
    if (ext.ok) {
        out.embedding = ext.embedding;
        out.clean_sec = std::max(0.0f, ext.clean_duration_sec);
        out.low_quality = ext.low_quality;
        out.self_similarity = SelfVoiceMatcher::max_anchor_similarity(out.embedding, anchors);
    } else out.low_quality = true;
    return out;
}

void CoreSession::process_final_item(PendingFinalItem item) {
    auto live = item.live;
    if (!item.segment) {
        if (live) {
            bool changed = false;
            std::shared_ptr<Qwen3AsrEngine> asr_ref;
            {
                std::lock_guard<std::mutex> lk(state_mu_);
                if (owns_record_locked(live->run_epoch, live->record_serial)) changed = finish_or_discard_live_locked(*live);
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
        if (!owns_record_locked(seg.run_epoch, seg.record_serial)) return;
        asr_ref = asr_; campp_ref = campp_; multi_spk = config_.multi_speaker_enabled; clusterer_copy = clusterer_;
    }

    const bool had_mid = (live && live->committer.committed_count() > 0);
    if (!had_mid && !item.split_done && seg.cause != "speakerSwitch" && campp_ref && multi_spk) {
        SpeakerSegmentSlice in{seg.segment_id, seg.start_ms, seg.end_ms, seg.samples, seg.cause, seg.pause_tail, 0};
        auto turns = SpeakerSwitchAnalyzer::split_by_speaker_change(multi_spk, clusterer_copy, in,
            [&](const float* p, size_t n) { return run_campp_extract(p, n); });
        {
            std::lock_guard<std::mutex> lk(state_mu_);
            if (!owns_record_locked(seg.run_epoch, seg.record_serial)) return;
            if (turns.size() > 1) {
                if (live) live->had_valley_split = true;
                for (int i = static_cast<int>(turns.size()) - 1; i >= 1; --i) {
                    const auto& st = turns[static_cast<size_t>(i)];
                    segment_queue_.push_front({SpeechSegment{st.segment_id, seg.run_epoch, seg.record_serial, seg.capture_serial,
                        seg.playback_serial, st.start_ms, st.end_ms, st.samples, st.cause, st.pause_tail, st.overlap_prefix_samples}, nullptr, true});
                }
            }
        }
        if (!turns.empty()) {
            seg.segment_id = turns[0].segment_id; seg.start_ms = turns[0].start_ms; seg.end_ms = turns[0].end_ms;
            seg.samples = std::move(turns[0].samples); seg.cause = turns[0].cause;
            seg.pause_tail = turns[0].pause_tail; seg.overlap_prefix_samples = turns[0].overlap_prefix_samples;
        }
    }

    int64_t item_id = 0;
    std::string locked_lang, hotwords_csv;
    int hw_rev = 0;
    size_t total_streamed = 0, vad_shed = 0;
    bool can_finalize = false;
    {
        std::lock_guard<std::mutex> lk(state_mu_);
        if (!owns_record_locked(seg.run_epoch, seg.record_serial)) return;
        item_id = live ? live->item_id : assembler_.allocate_record_id();
        locked_lang = live ? live->locked_lang : config_.locked_source_lang;
        hotwords_csv = live ? live->hotwords_csv : config_.hotwords_csv;
        hw_rev = live ? live->hotword_revision : hotword_revision_;
        total_streamed = live ? (live->stream_base_sample + live->pushed_samples) : 0;
        vad_shed = live ? live->vad_shed_samples : 0;
        can_finalize = live && live->native_stream_id > 0 && total_streamed <= (vad_shed + seg.samples.size()) && asr_ref;
    }
    if (!can_finalize && live && live->native_stream_id > 0 && asr_ref) {
        asr_ref->stream_reset(live->native_stream_id);
        live->native_stream_id = 0;
    }

    bool tail_only = false, skip_tail_asr = false;
    std::vector<float> asr_pcm;
    if (!can_finalize && had_mid && live && live->last_commit_audio_sec > 0.5) {
        const size_t t_abs = static_cast<size_t>(std::floor(live->last_commit_audio_sec * kSampleRate));
        const size_t t0 = t_abs > vad_shed ? (t_abs - vad_shed) : 0;
        tail_only = true;
        if (t0 + 1600 >= seg.samples.size()) skip_tail_asr = true;
        else asr_pcm.assign(seg.samples.begin() + static_cast<ptrdiff_t>(t0), seg.samples.end());
    } else asr_pcm = seg.samples;

    // Parallel whole-segment CAM++ on Lane::Npu
    std::future<SpeakerAnalysis> whole_fut;
    bool has_whole_spk = false;
    if (!had_mid && campp_ref) {
        has_whole_spk = true;
        auto seg_pcm = std::make_shared<std::vector<float>>(
            (seg.overlap_prefix_samples > 0 && seg.samples.size() > seg.overlap_prefix_samples + 8000)
                ? std::vector<float>(seg.samples.begin() + static_cast<ptrdiff_t>(seg.overlap_prefix_samples), seg.samples.end())
                : seg.samples);
        std::vector<std::vector<float>> anchors_cp;
        bool need_spk = false;
        {
            std::lock_guard<std::mutex> lk(state_mu_);
            need_spk = config_.multi_speaker_enabled || (config_.voiceprint_enabled && !self_anchors_.empty());
            anchors_cp = self_anchors_;
        }
        auto prom = std::make_shared<std::promise<SpeakerAnalysis>>();
        whole_fut = prom->get_future();
        auto anchors_sh = std::make_shared<std::vector<std::vector<float>>>(std::move(anchors_cp));
        scheduler_->submit(InferenceScheduler::Lane::Npu, InferenceScheduler::Priority::Normal, "CamppWholeTurn",
            [campp_ref, sid = seg.segment_id, need_spk, seg_pcm, anchors_sh, prom](const InferenceScheduler::TaskContext& ctx) {
                SpeakerAnalysis a{sid, {}, std::nullopt, static_cast<float>(seg_pcm->size()) / kSampleRate, 0.0f, false, 0};
                if (!ctx.cancelled && need_spk && seg_pcm->size() >= 400) {
                    const int64_t t0 = now_epoch_ms();
                    const auto r = campp_ref->extract_masked(seg_pcm->data(), seg_pcm->size(), nullptr, 0, 270, kSampleRate);
                    a.speaker_ms = now_epoch_ms() - t0;
                    if (r.error.empty() && !r.embedding.empty()) {
                        a.embedding = r.embedding;
                        if (r.clean_duration_sec > 0.0) a.clean_sec = static_cast<float>(r.clean_duration_sec);
                        a.low_quality = r.low_quality;
                        a.self_similarity = SelfVoiceMatcher::max_anchor_similarity(a.embedding, *anchors_sh);
                    }
                }
                prom->set_value(std::move(a));
            });
    }

    const std::string def_lang = locked_lang == "auto" ? "und" : locked_lang;
    std::string final_text, final_lang = def_lang, notice_msg;
    LanguageBasis final_basis = locked_lang != "auto" ? LanguageBasis::Manual : LanguageBasis::Unknown;
    int64_t final_asr_ms = 0;

    if (!skip_tail_asr && asr_ref) {
        const int64_t t0 = now_epoch_ms();
        bool done_stream = false, accept_p = true;
        if (can_finalize && live) {
            std::vector<float> delta;
            bool delta_sil = false;
            if (live->had_valley_split) {
                const size_t rel = total_streamed > vad_shed ? std::min(seg.samples.size(), total_streamed - vad_shed) : 0;
                delta.assign(seg.samples.begin() + static_cast<ptrdiff_t>(rel), seg.samples.end());
            } else {
                std::lock_guard<std::mutex> lk(state_mu_);
                delta = std::move(live->pending_pcm);
                delta_sil = !live->vad_speech_since_step && seg.cause == "silence";
            }
            {
                std::lock_guard<std::mutex> lk(state_mu_);
                live->pending_pcm.clear(); live->pending_carry_samples = 0; live->vad_speech_since_step = false;
                live->pushed_samples += delta.size();
            }
            const auto step = asr_ref->stream_step(live->native_stream_id, delta.data(), delta.size(), true,
                [&](const std::string& s, const std::string& u) {
                    if (accept_p) emit_live_preview_tail(live, live->item_id, seg.run_epoch, seg.record_serial, s + u, def_lang, true);
                }, delta_sil);
            accept_p = false;
            final_asr_ms = now_epoch_ms() - t0;
            if (utf8::starts_with(step.error, "热词过长，请缩短热词后重试")) notice_msg = "热词过长，请缩短热词后重试";
            const std::string clean = utf8::trim(step.full_text);
            if (!clean.empty() || !notice_msg.empty() || had_mid || seg.samples.size() < 3200) {
                done_stream = true;
                final_text = clean;
                std::tie(final_lang, final_basis) = resolve_asr_lang(step.language, clean, locked_lang);
            }
        }
        if (!done_stream) {
            accept_p = true;
            std::string accum;
            const auto res = asr_ref->recognize(asr_pcm.data(), asr_pcm.size(), locked_lang == "auto" ? "" : locked_lang, hotwords_csv,
                [&](const std::string& piece) {
                    if (!accept_p || piece.empty()) return;
                    accum += piece;
                    const std::string clean = utf8::trim(accum);
                    if (!clean.empty()) emit_live_preview_tail(live, item_id, seg.run_epoch, seg.record_serial, clean, def_lang, !tail_only && live);
                });
            accept_p = false;
            final_asr_ms = now_epoch_ms() - t0;
            if (utf8::starts_with(res.error, "热词过长，请缩短热词后重试")) notice_msg = "热词过长，请缩短热词后重试";
            else if (res.error.empty()) {
                final_text = utf8::trim(res.text);
                std::tie(final_lang, final_basis) = resolve_asr_lang(res.language, final_text, locked_lang);
            }
        }
    }

    std::optional<SpeakerAnalysis> whole_analysis;
    if (has_whole_spk) whole_analysis = whole_fut.get();

    bool emit_notice = false;
    {
        std::lock_guard<std::mutex> lk(state_mu_);
        if (!owns_record_locked(seg.run_epoch, seg.record_serial)) return;
        if (!notice_msg.empty() && hotword_revision_ == hw_rev && last_recognition_notice_ != notice_msg) {
            last_recognition_notice_ = notice_msg;
            emit_notice = true;
        }
    }
    if (emit_notice) emit_event("notice", json_str(notice_msg));

    auto target = live;
    if (!target) {
        target = std::make_shared<LiveUtteranceState>();
        target->segment_id = seg.segment_id; target->item_id = item_id;
        target->run_epoch = seg.run_epoch; target->record_serial = seg.record_serial;
        target->capture_serial = seg.capture_serial; target->playback_serial = seg.playback_serial;
        target->locked_lang = locked_lang; target->hotwords_csv = hotwords_csv; target->hotword_revision = hw_rev;
        target->ended = true; target->pushed_samples = seg.samples.size(); target->audio_pcm = seg.samples;
        target->committer = SentenceCommitter(seg.segment_id);
        target->overlap_prefix_samples = seg.overlap_prefix_samples;
        target->started_at_ms = std::max<int64_t>(0, seg.start_ms - samples_to_ms(seg.overlap_prefix_samples));
        target->min_report_start_ms = seg.start_ms;
        target->max_report_end_ms = seg.end_ms;
    } else if (seg.end_ms > 0) target->max_report_end_ms = seg.end_ms;

    const double final_sec = static_cast<double>(vad_shed + seg.samples.size()) / kSampleRate;
    std::string tail_clean = utf8::trim(final_text);
    if (tail_only && !tail_clean.empty()) {
        const std::string comm = !utf8::trim(target->committer.committed_text()).empty()
            ? utf8::trim(target->committer.committed_text()) : utf8::trim(target->last_committed_sentence_text);
        tail_clean = strip_leading_duplicate_word(comm, tail_clean);
    }
    const std::string for_flush = tail_only
        ? (!tail_clean.empty() ? utf8::trim(target->committer.committed_text() + " " + tail_clean) : "") : final_text;
    SentenceCommitUpdate upd;
    if (!utf8::trim(for_flush).empty()) upd = target->committer.flush_final(for_flush, final_sec);

    if (!upd.committed.empty()) {
        const bool use_whole = !had_mid && upd.committed.size() == 1 && whole_analysis.has_value();
        for (size_t i = 0; i < upd.committed.size(); ++i) {
            const auto& cs = upd.committed[i];
            const auto slice = slice_pcm_range(seg.samples, vad_shed, cs.start_sec, cs.end_sec, target->overlap_prefix_samples, true);
            dispatch_committed_sentence(target, cs, slice, final_lang, final_basis, final_asr_ms, "",
                                        i + 1 == upd.committed.size(), seg.cause, use_whole ? whole_analysis : std::nullopt);
        }
    }
    bool fin_changed = false;
    {
        std::lock_guard<std::mutex> lk(state_mu_);
        if (owns_record_locked(seg.run_epoch, seg.record_serial)) fin_changed = assembler_.finish_live_card(target->item_id);
    }
    if (fin_changed) emit_subtitles_snapshot();
}

void CoreSession::dispatch_committed_sentence(
    const std::shared_ptr<LiveUtteranceState>& live, const CommittedSentence& cs, const std::vector<float>& audio_slice,
    const std::string& lang, LanguageBasis lang_basis, int64_t asr_ms, const std::string& remaining_tail,
    bool is_final_turn_end, const std::string& cause, const std::optional<SpeakerAnalysis>& precomputed_analysis
) {
    SpeakerAnalysis analysis;
    if (precomputed_analysis) analysis = *precomputed_analysis;
    else if (audio_slice.size() >= 400) analysis = run_speaker_analysis(live->segment_id, audio_slice.data(), audio_slice.size());
    else { analysis.segment_id = live->segment_id; analysis.clean_sec = static_cast<float>(std::max(0.0, cs.end_sec - cs.start_sec)); analysis.low_quality = true; }

    std::optional<Utterance> flushed_prev_held, immediate_utt;
    bool speakers_changed = false, subs_changed = false;
    {
        std::lock_guard<std::mutex> lk(state_mu_);
        if (!owns_record_locked(live->run_epoch, live->record_serial)) return;

        const bool has_vp = config_.voiceprint_enabled && !self_anchors_.empty();
        const auto decision = RoutingPolicy::decide(lang, lang_basis, analysis.clean_sec, analysis.self_similarity,
                                                    config_.target_lang_code, has_vp, SensitivityConfig::from_id(config_.sensitivity_id));

        int64_t audio_start = live->started_at_ms + static_cast<int64_t>(std::llround(cs.start_sec * 1000.0));
        int64_t audio_end = live->started_at_ms + static_cast<int64_t>(std::llround(cs.end_sec * 1000.0));
        if (live->min_report_start_ms > 0) audio_start = std::max(audio_start, live->min_report_start_ms);
        if (live->max_report_end_ms > 0) {
            audio_start = std::min(audio_start, live->max_report_end_ms);
            audio_end = std::min(audio_end, live->max_report_end_ms);
        }
        audio_end = std::max(audio_start, audio_end);
        const int64_t now_ms = now_epoch_ms();

        int64_t prev_card_id = live->item_id;
        bool is_new_card = false;
        std::string assigned_spk = live->active_speaker_id;
        const bool allow_centroid = (cs.end_sec - cs.start_sec) <= 12.0;

        if (decision.role == SpeakerRole::Other) {
            if (config_.multi_speaker_enabled) {
                if (!live->active_card_has_sentences || live->active_speaker_id.empty()) {
                    const auto o = clusterer_.assign_other_speaker(live->item_id, analysis.embedding, analysis.clean_sec,
                                                                   analysis.overlap_ratio, analysis.low_quality, allow_centroid);
                    assigned_spk = o.speaker_id;
                    if (!assigned_spk.empty()) {
                        live->active_speaker_id = assigned_spk;
                        if (live->active_card_has_sentences) assembler_.backfill_card_speaker(live->item_id, assigned_spk);
                    }
                    assembler_.apply_speaker_revisions(o.revisions);
                    speakers_changed = true;
                } else if (SpeakerSwitchAnalyzer::should_split_sentence_card(true, clusterer_, live->active_speaker_id, analysis)) {
                    is_new_card = true;
                    live->item_id = assembler_.allocate_record_id();
                    live->active_card_has_sentences = false;
                    live->active_speaker_id.clear();
                    const auto o = clusterer_.assign_other_speaker(live->item_id, analysis.embedding, analysis.clean_sec,
                                                                   analysis.overlap_ratio, analysis.low_quality, allow_centroid);
                    const std::string prev_spk = assembler_.find_card_speaker(prev_card_id);
                    assigned_spk = (!o.speaker_id.empty() && o.speaker_id == prev_spk) ? "" : o.speaker_id;
                    live->active_speaker_id = assigned_spk;
                    assembler_.apply_speaker_revisions(o.revisions);
                    speakers_changed = true;
                } else if (allow_centroid && !analysis.embedding.empty() && !analysis.low_quality && analysis.clean_sec >= 1.60f) {
                    const auto p = clusterer_.classify_embedding(analysis.embedding);
                    if (p.speaker_id == live->active_speaker_id && p.best_sim >= 0.56f) {
                        const auto o = clusterer_.assign_other_speaker(live->item_id, analysis.embedding, analysis.clean_sec,
                                                                       analysis.overlap_ratio, analysis.low_quality, true);
                        assembler_.apply_speaker_revisions(o.revisions);
                        speakers_changed = true;
                    }
                }
            } else assigned_spk.clear();

            // Same-speaker cross-segment card continuation
            if (!live->active_card_has_sentences && last_other_card_id_ > 0 &&
                last_other_card_id_ != live->item_id && assembler_.is_card_at_tail(last_other_card_id_)) {
                const bool same_spk = !config_.multi_speaker_enabled || (!assigned_spk.empty() && assigned_spk == last_other_speaker_id_);
                const int64_t gap = audio_start - last_other_end_ms_;
                const size_t prev_chars = assembler_.card_char_count(last_other_card_id_);
                if (same_spk && gap >= -600 && ((last_other_unclosed_ && gap <= 4200) || (gap <= 2800 && prev_chars > 0 && prev_chars < 1200))) {
                    if (assembler_.discard_live_partial(live->item_id)) subs_changed = true;
                    live->item_id = prev_card_id = last_other_card_id_;
                    live->active_card_has_sentences = true;
                    is_new_card = false;
                }
            }
        } else if (live->active_card_has_sentences) {
            is_new_card = true;
            live->item_id = assembler_.allocate_record_id();
            live->active_card_has_sentences = false;
            live->active_speaker_id.clear();
        }

        // Pre-MT merge into held unclosed sentence from same speaker & card
        bool merged_held = false;
        if (held_sentence_) {
            const int64_t gap = audio_start - held_sentence_->audio_end_ms;
            if (decision.role == SpeakerRole::Other && decision.should_translate &&
                held_sentence_->utt.record_id == live->item_id && held_sentence_->speaker_id == assigned_spk &&
                gap >= -600 && gap <= 4200) {
                std::string merged_src;
                if (assembler_.merge_continuation_into_sentence(held_sentence_->utt.record_id, held_sentence_->utt.sentence_idx,
                        cs.text, cs.end_sec, audio_end, asr_ms, analysis.speaker_ms, merged_src)) {
                    merged_held = subs_changed = true;
                    held_sentence_->utt.text = merged_src;
                    held_sentence_->utt.captured_at_ms = std::max(held_sentence_->utt.captured_at_ms, audio_end);
                    held_sentence_->utt.asr_ms += asr_ms;
                    held_sentence_->utt.speaker_ms += analysis.speaker_ms;
                    held_sentence_->audio_end_ms = std::max(held_sentence_->audio_end_ms, audio_end);
                    held_sentence_->armed_at_ms = now_ms;
                    if (replay_tel_.active && held_sentence_->has_commit_rec && held_sentence_->commit_rec_idx < replay_tel_.commits.size()) {
                        auto& cr = replay_tel_.commits[held_sentence_->commit_rec_idx];
                        cr.source_text = merged_src; cr.audio_end_ms = held_sentence_->audio_end_ms;
                        cr.asr_ms += asr_ms; cr.speaker_ms += analysis.speaker_ms; cr.cause = cause; cr.wall_ms = now_ms;
                    }
                    const bool still_inc = is_final_turn_end && SentenceCommitter::is_tail_syntactically_incomplete(merged_src) &&
                                           utf8::char_count(merged_src) < 180;
                    last_other_card_id_ = live->item_id; last_other_speaker_id_ = assigned_spk;
                    last_other_end_ms_ = held_sentence_->audio_end_ms; last_other_unclosed_ = still_inc;
                    if (!still_inc) immediate_utt = flush_held_sentence_locked();
                }
            }
            if (!merged_held) flushed_prev_held = flush_held_sentence_locked();
        }

        if (!merged_held) {
            CommitSentenceParams cp;
            cp.card_id = live->item_id; cp.is_new_card = is_new_card; cp.prev_card_id = prev_card_id;
            cp.role = decision.role; cp.speaker_id = decision.role == SpeakerRole::Other ? assigned_spk : "";
            cp.lang = lang; cp.sentence_text = cs.text; cp.sentence_idx = cs.sentence_idx;
            cp.start_sec = cs.start_sec; cp.end_sec = cs.end_sec; cp.should_translate = decision.should_translate;
            cp.run_epoch = live->run_epoch; cp.record_serial = live->record_serial;
            cp.capture_serial = live->capture_serial; cp.playback_serial = live->playback_serial;
            cp.target_lang_code = config_.target_lang_code; cp.captured_at_ms = audio_end;
            cp.asr_ms = asr_ms; cp.speaker_ms = analysis.speaker_ms; cp.remaining_tail = remaining_tail;
            cp.is_final_turn_end = is_final_turn_end; cp.now_ms = now_ms;

            const auto res = assembler_.commit_sentence_to_card(cp);
            subs_changed = subs_changed || res.subtitles_changed;
            const bool unclosed = SentenceCommitter::is_tail_syntactically_incomplete(cs.text) || cause == "maxLength";

            if (decision.role == SpeakerRole::Other) {
                live->active_card_has_sentences = true;
                last_other_card_id_ = res.record_id; last_other_speaker_id_ = assigned_spk;
                last_other_end_ms_ = audio_end; last_other_unclosed_ = unclosed;
            } else {
                live->item_id = assembler_.allocate_record_id();
                live->active_card_has_sentences = false;
                live->active_speaker_id.clear();
                last_other_card_id_ = 0; last_other_speaker_id_.clear(); last_other_unclosed_ = false;
            }

            size_t commit_idx = 0;
            bool rec_commit = false;
            if (replay_tel_.active) {
                commit_idx = replay_tel_.commits.size();
                replay_tel_.commits.push_back({res.record_id, res.utterance ? res.utterance->utterance_id : 0,
                    audio_start, audio_end, asr_ms, analysis.speaker_ms, now_ms, live->segment_id,
                    decision.role == SpeakerRole::Self ? "SELF" : "OTHER",
                    decision.role == SpeakerRole::Other ? assigned_spk : "", cs.text, cause});
                rec_commit = true;
            }
            if (res.utterance && decision.role == SpeakerRole::Other && is_final_turn_end &&
                cause != "pause" && unclosed && utf8::char_count(cs.text) < 180) {
                held_sentence_ = HeldSentence{std::move(*res.utterance), now_ms, audio_start, audio_end,
                                              live->segment_id, assigned_spk, cause, commit_idx, rec_commit};
            } else if (res.utterance) {
                immediate_utt = std::move(*res.utterance);
            }
        }
    }
    if (speakers_changed) emit_speakers_snapshot();
    if (subs_changed) emit_subtitles_snapshot();
    if (flushed_prev_held) enqueue_translation(*flushed_prev_held);
    if (immediate_utt) enqueue_translation(*immediate_utt);
}

void CoreSession::enqueue_translation(const Utterance& utt) {
    {
        std::lock_guard<std::mutex> lk(state_mu_);
        if (releasing_ || !owns_record_locked(utt.run_epoch, utt.record_serial)) return;
        if (!translator_ && core_init_in_flight_) { deferred_mt_queue_.push_back(utt); return; }
        ++mt_in_flight_;
        ++active_scheduler_tasks_;
    }
    scheduler_->submit(InferenceScheduler::Lane::Translate, InferenceScheduler::Priority::Normal, "CoreTranslate",
        [this, utt](const InferenceScheduler::TaskContext& ctx) {
            ActiveTaskGuard tg{state_mu_, active_scheduler_tasks_, idle_cv_};
            if (!ctx.cancelled) process_translation_utterance(utt);
            bool became_idle = false;
            {
                std::lock_guard<std::mutex> lk(state_mu_);
                --mt_in_flight_;
                became_idle = !releasing_ && !ctx.cancelled && mt_in_flight_ == 0;
                idle_cv_.notify_all();
            }
            if (became_idle) maybe_kick_live_partial();
        });
}

void CoreSession::process_translation_utterance(const Utterance& utt) {
    std::shared_ptr<TranslatorEngine> mt_ref;
    {
        std::lock_guard<std::mutex> lk(state_mu_);
        if (!owns_record_locked(utt.run_epoch, utt.record_serial)) return;
        mt_ref = translator_;
    }
    auto fail_mt = [&]() {
        bool changed = false;
        {
            std::lock_guard<std::mutex> lk(state_mu_);
            tts_stream_states_.erase(utt.utterance_id);
            if (owns_record_locked(utt.run_epoch, utt.record_serial)) {
                changed = assembler_.mark_translation_failed(utt.utterance_id, utt.record_id, utt.sentence_idx);
            }
        }
        if (changed) emit_subtitle_upsert(utt.record_id, true);
    };
    const std::string clean_src = utf8::trim(utt.text);
    if (clean_src.empty() || !mt_ref) { fail_mt(); return; }

    const int64_t t0 = now_epoch_ms();
    std::string accum;
    const auto res = mt_ref->translate(HyMtPromptBuilder::build_direct_prompt(clean_src, utt.target_lang_code), 0.0f, 192,
        [this, &accum, &utt](const std::string& piece) {
            accum += piece;
            const std::string cleaned = HyMtPromptBuilder::sanitize_output(accum);
            if (cleaned.empty()) return;
            TranslationChunk ch{utt.utterance_id, utt.record_id, utt.sentence_idx, cleaned, false, false, 0, std::nullopt};
            bool ui_upd = false;
            {
                std::lock_guard<std::mutex> lk(state_mu_);
                if (!owns_record_locked(utt.run_epoch, utt.record_serial)) return;
                ui_upd = assembler_.apply_translation_chunk(ch, now_epoch_ms()) && !config_.ui_preview_suppressed;
            }
            if (ui_upd) emit_subtitle_upsert(utt.record_id, false);
            on_translation_chunk_for_tts(ch, utt);
        });
    if (!res.error.empty()) {
        log_warn("CoreSession", "Translation failed utt=%lld err=%s", static_cast<long long>(utt.utterance_id), res.error.c_str());
        fail_mt();
        return;
    }

    const int64_t tr_ms = now_epoch_ms() - t0;
    const bool echoed = HyMtPromptBuilder::has_echoed_prompt(res.text);
    const std::string translated = HyMtPromptBuilder::sanitize_output(res.text);
    const double tps = res.decode_ms > 0 ? (static_cast<double>(res.gen_tokens) * 1000.0) / res.decode_ms : 0.0;
    TranslationChunk fin{utt.utterance_id, utt.record_id, utt.sentence_idx, translated, true, echoed, tr_ms, tps};
    bool changed = false;
    {
        std::lock_guard<std::mutex> lk(state_mu_);
        if (!owns_record_locked(utt.run_epoch, utt.record_serial)) return;
        const int64_t now = now_epoch_ms();
        changed = assembler_.apply_translation_chunk(fin, now);
        if (replay_tel_.active) {
            replay_tel_.translations.push_back({utt.utterance_id, utt.record_id, tr_ms, res.prefill_ms, res.decode_ms,
                res.prompt_tokens, res.cached_tokens, res.gen_tokens, now, translated, echoed});
        }
    }
    if (changed) emit_subtitle_upsert(utt.record_id, true);
    on_translation_chunk_for_tts(fin, utt);
}

// ---- TTS Streaming Playback ----

void CoreSession::on_translation_chunk_for_tts(const TranslationChunk& chunk, const Utterance& utt) {
    bool kick_tts = false, wake_audio = false;
    const std::string& lang = utt.target_lang_code;
    bool buffered_ahead = false;
    const int64_t cur_tok = active_tts_stream_token_.load(std::memory_order_acquire);
    if (audio_out_ && cur_tok > 0) {
        const auto st = audio_out_->query_stream_stats(cur_tok);
        buffered_ahead = st.active && st.queued_ms >= 3500;
    }
    {
        std::lock_guard<std::mutex> lk(state_mu_);
        if (releasing_ || !KokoroTtsEngine::is_supported_lang(lang) ||
            !can_speak_locked(utt.run_epoch, utt.record_serial, utt.capture_serial, utt.playback_serial)) {
            if (chunk.final) tts_stream_states_.erase(chunk.utterance_id);
            return;
        }
        auto& st = tts_stream_states_[chunk.utterance_id];
        if (!st.model_deferred) st.model_deferred = std::make_shared<std::atomic<bool>>(false);
        auto push_clause = [&](std::string text, std::shared_ptr<std::atomic<bool>> def) {
            if (!text.empty() && (!def || !def->load(std::memory_order_acquire))) {
                tts_queue_.push_back({utt.run_epoch, utt.record_serial, utt.capture_serial, utt.playback_serial,
                                      chunk.record_id, now_epoch_ms(), std::move(text), lang, std::move(def)});
                kick_tts = wake_audio = true;
            }
        };
        if (!chunk.final) {
            if (!buffered_ahead && tts_queue_.empty()) {
                while (true) {
                    const int end = find_ready_terminal_sentence_end(chunk.text, st.dispatched_bytes, lang);
                    if (end <= static_cast<int>(st.dispatched_bytes)) break;
                    const std::string cl = utf8::trim(chunk.text.substr(st.dispatched_bytes, static_cast<size_t>(end) - st.dispatched_bytes));
                    st.dispatched_bytes = static_cast<size_t>(end);
                    push_clause(cl, st.model_deferred);
                }
            }
        } else {
            const std::string rem = st.dispatched_bytes < chunk.text.size()
                ? utf8::trim(chunk.text.substr(st.dispatched_bytes))
                : (st.dispatched_bytes == 0 ? utf8::trim(chunk.text) : "");
            auto def = st.model_deferred;
            tts_stream_states_.erase(chunk.utterance_id);
            push_clause(rem, std::move(def));
        }
    }
    if (wake_audio && audio_out_) audio_out_->wake_waiters();
    if (kick_tts) kick_tts_playback();
}

void CoreSession::kick_tts_playback() {
    {
        std::lock_guard<std::mutex> lk(state_mu_);
        if (releasing_ || tts_draining_ || manual_playback_ticket_ != 0 || tts_queue_.empty()) return;
        tts_draining_ = true;
        ++active_scheduler_tasks_;
    }
    scheduler_->submit(InferenceScheduler::Lane::Tts, InferenceScheduler::Priority::Normal, "CoreTtsDrain",
        [this](const InferenceScheduler::TaskContext& ctx) {
            ActiveTaskGuard tg{state_mu_, active_scheduler_tasks_, idle_cv_};
            if (!ctx.cancelled) drain_tts_queue();
            bool more = false;
            {
                std::lock_guard<std::mutex> lk(state_mu_);
                tts_draining_ = false;
                more = !releasing_ && !ctx.cancelled && manual_playback_ticket_ == 0 && !tts_queue_.empty();
                idle_cv_.notify_all();
            }
            if (more) kick_tts_playback();
        });
}

void CoreSession::drain_tts_queue() {
    int64_t active_item_id = -1, prev_pushed_item_id = -1, announced_item_id = -1, announced_serial = -1;
    int64_t stream_token = 0, stream_serial = -1;
    bool pushed_any = false;
    std::deque<std::pair<int64_t, int64_t>> card_markers;

    auto sync_highlight = [&]() {
        if (!audio_out_ || stream_token <= 0 || card_markers.empty()) return;
        const auto st = audio_out_->query_stream_stats(stream_token);
        if (!st.active) return;
        while (card_markers.size() > 1 && st.played_frames >= card_markers[1].first) card_markers.pop_front();
        const int64_t target = card_markers.front().second;
        if (target != announced_item_id && target >= 0) {
            announced_item_id = target;
            announced_serial = stream_serial;
            emit_event("playingSubtitle", std::to_string(announced_item_id));
        }
    };
    auto record_stream_telemetry = [&]() {
        if (!audio_out_ || stream_token <= 0) return;
        const auto st = audio_out_->query_stream_stats(stream_token);
        std::lock_guard<std::mutex> lk(state_mu_);
        if (replay_tel_.active && replay_tel_.tts_enabled) {
            replay_tel_.tts_underrun_count += st.underrun_count;
            replay_tel_.tts_underrun_ms += st.underrun_ms;
        }
    };
    auto reset_stream = [&](bool do_abort) {
        record_stream_telemetry();
        if (do_abort && audio_out_) audio_out_->abort_all();
        stream_token = 0; stream_serial = -1; pushed_any = false; prev_pushed_item_id = -1;
        card_markers.clear();
        active_tts_stream_token_.store(0, std::memory_order_release);
    };

    while (true) {
        TtsPlaybackItem item;
        std::string speaker_key;
        float speed = 1.05f;
        size_t backlog_chars = 0;
        bool tts_ready = false, has_item = false;
        {
            std::lock_guard<std::mutex> lk(state_mu_);
            while (!releasing_ && manual_playback_ticket_ == 0 && !tts_queue_.empty()) {
                TtsPlaybackItem cand = std::move(tts_queue_.front());
                tts_queue_.pop_front();
                if ((cand.model_deferred && cand.model_deferred->load(std::memory_order_acquire)) ||
                    !can_speak_locked(cand.run_epoch, cand.record_serial, cand.capture_serial, cand.playback_serial)) continue;
                if (!tts_queue_.empty() && cand.item_id != active_item_id && (now_epoch_ms() - cand.enqueued_at_ms > kTtsBackpressureDropMs)) continue;
                item = std::move(cand);
                const bool cjk = is_cjk_lang(item.lang_code);
                const size_t short_lim = cjk ? 36 : 90, max_coal = cjk ? 84 : 210;
                while (!tts_queue_.empty() && utf8::char_count(item.text) < short_lim) {
                    const auto& nxt = tts_queue_.front();
                    if (nxt.item_id != item.item_id || nxt.lang_code != item.lang_code || nxt.playback_serial != item.playback_serial ||
                        (nxt.model_deferred && nxt.model_deferred->load(std::memory_order_acquire)) ||
                        !can_speak_locked(nxt.run_epoch, nxt.record_serial, nxt.capture_serial, nxt.playback_serial) ||
                        utf8::char_count(item.text) + utf8::char_count(nxt.text) > max_coal) break;
                    item.text = TranscriptAssembler::join_original_text(item.text, nxt.text);
                    tts_queue_.pop_front();
                }
                for (const auto& q : tts_queue_) backlog_chars += utf8::char_count(q.text);
                speaker_key = config_.tts_speaker_key;
                speed = config_.speech_speed_rate;
                tts_ready = is_tts_ready_for_lang_locked(item.lang_code);
                has_item = true;
                break;
            }
        }

        if (!has_item) {
            if (audio_out_ && stream_token > 0) {
                const bool drained = audio_out_->wait_until_drained_or_event(stream_token, [&]() -> bool {
                    sync_highlight();
                    std::lock_guard<std::mutex> lk(state_mu_);
                    return releasing_ || manual_playback_ticket_ != 0 || playback_serial_ != stream_serial || !tts_queue_.empty();
                });
                if (!drained) {
                    bool still_valid = false;
                    { std::lock_guard<std::mutex> lk(state_mu_); still_valid = !releasing_ && manual_playback_ticket_ == 0 && playback_serial_ == stream_serial; }
                    if (still_valid) continue;
                    reset_stream(true);
                } else reset_stream(false);
            }
            break;
        }
        if (!tts_ready) {
            if (!item.model_deferred || !item.model_deferred->exchange(true, std::memory_order_acq_rel)) emit_event("playbackModelPending", "true");
            continue;
        }
        if (stream_token > 0 && stream_serial != item.playback_serial) reset_stream(true);

        active_item_id = item.item_id;
        if (announced_item_id < 0) {
            announced_item_id = item.item_id; announced_serial = item.playback_serial;
            emit_event("playingSubtitle", std::to_string(item.item_id));
        }

        const bool cjk = is_cjk_lang(item.lang_code);
        auto clauses = utf8::char_count(item.text) > (cjk ? 90u : 220u)
            ? ClauseSplitter::split_for_streaming(item.text) : std::vector<std::string>{item.text};
        const size_t total_backlog = backlog_chars + (clauses.size() > 1 ? utf8::char_count(item.text) / 2 : 0);
        float eff_speed = speed;
        if (total_backlog >= (cjk ? 160u : 380u)) eff_speed = std::min(1.16f, speed + 0.10f);
        else if (total_backlog >= (cjk ? 85u : 200u)) eff_speed = std::min(1.11f, speed + 0.05f);

        bool aborted = false;
        for (size_t ci = 0; ci < clauses.size(); ++ci) {
            {
                std::lock_guard<std::mutex> lk(state_mu_);
                if (releasing_ || manual_playback_ticket_ != 0 ||
                    (item.model_deferred && item.model_deferred->load(std::memory_order_acquire)) ||
                    !can_speak_locked(item.run_epoch, item.record_serial, item.capture_serial, item.playback_serial)) {
                    aborted = true; break;
                }
            }
            while (audio_out_ && stream_token > 0) {
                if (tts_cancel_flag_.load(std::memory_order_acquire)) { aborted = true; break; }
                const auto st = audio_out_->query_stream_stats(stream_token);
                if (!st.active || st.queued_ms <= 10000) break;
                sync_highlight();
                std::this_thread::sleep_for(std::chrono::milliseconds(200));
            }
            if (aborted) break;

            const int64_t f_before = (audio_out_ && stream_token > 0) ? audio_out_->query_stream_stats(stream_token).total_pushed_frames : 0;
            if (card_markers.empty() || card_markers.back().second != item.item_id) card_markers.emplace_back(f_before, item.item_id);
            const int pause_ms = pushed_any ? (ci == 0 ? (prev_pushed_item_id == item.item_id ? 50 : 160) : 0) : 0;
            if (!synthesize_clause_into_stream(stream_token, pushed_any, clauses[ci], item.lang_code, speaker_key,
                                               eff_speed, false, item.playback_serial, item.item_id, item.enqueued_at_ms, pause_ms)) {
                reset_stream(true);
                aborted = true;
                break;
            }
            prev_pushed_item_id = item.item_id;
            stream_serial = item.playback_serial;
            sync_highlight();
        }
        if (aborted && stream_token > 0) reset_stream(true);
    }

    if (audio_out_ && stream_token > 0) {
        record_stream_telemetry();
        (void)audio_out_->end_and_wait_drain(stream_token);
        active_tts_stream_token_.store(0, std::memory_order_release);
    }
    if (announced_item_id >= 0) {
        bool clear = false;
        { std::lock_guard<std::mutex> lk(state_mu_); clear = (announced_serial == playback_serial_ && manual_playback_ticket_ == 0); }
        if (clear) emit_event("playingSubtitle", "-1");
    }
}

bool CoreSession::synthesize_clause_into_stream(
    int64_t& stream_token, bool& pushed_any, const std::string& text, const std::string& lang_code,
    const std::string& speaker_key, float speed, bool manual, int64_t expected_serial,
    int64_t item_id, int64_t enqueued_at_ms, int inter_clause_pause_ms
) {
    const std::string clean = utf8::trim(text);
    if (clean.empty() || !KokoroTtsEngine::is_supported_lang(lang_code)) return false;
    {
        std::lock_guard<std::mutex> lk(state_mu_);
        if (releasing_ || playback_serial_ != expected_serial) return false;
    }
    auto tts_ref = ensure_kokoro_loaded();
    if (!tts_ref || !tts_ref->is_ready()) { emit_event("playbackModelPending", "true"); return false; }
    {
        std::lock_guard<std::mutex> lk(state_mu_);
        if (releasing_ || playback_serial_ != expected_serial) return false;
        tts_cancel_flag_.store(false, std::memory_order_release);
    }

    const int sr = tts_ref->sample_rate();
    if (audio_out_ && stream_token <= 0) {
        stream_token = audio_out_->start_stream(sr, 1.0f, manual);
        if (stream_token <= 0) return false;
        active_tts_stream_token_.store(stream_token, std::memory_order_release);
        pushed_any = false;
        std::lock_guard<std::mutex> lk(state_mu_);
        if (replay_tel_.active && replay_tel_.tts_enabled) ++replay_tel_.tts_renderer_recreates;
    }

    bool got_audio = false, inserted_pause = false;
    int64_t first_push_ms = 0;
    std::vector<int16_t> i16;
    auto push_cb = [&](const float* pcm, size_t n, int, bool) -> bool {
        if (tts_cancel_flag_.load(std::memory_order_acquire)) return false;
        { std::lock_guard<std::mutex> lk(state_mu_); if (releasing_ || playback_serial_ != expected_serial) return false; }
        if (!pcm || n == 0) return true;
        got_audio = true;
        if (first_push_ms == 0) first_push_ms = now_epoch_ms();
        if (audio_out_ && stream_token > 0) {
            if (!inserted_pause && pushed_any && inter_clause_pause_ms > 0) {
                inserted_pause = true;
                const size_t pad = static_cast<size_t>((sr * inter_clause_pause_ms) / 1000);
                if (pad > 0) { std::vector<int16_t> sil(pad, 0); audio_out_->push_pcm_int16(stream_token, sil.data(), sil.size()); }
            }
            i16.resize(n);
            for (size_t i = 0; i < n; ++i) i16[i] = static_cast<int16_t>(std::lrintf(std::max(-1.0f, std::min(1.0f, pcm[i])) * 32767.0f));
            audio_out_->push_pcm_int16(stream_token, i16.data(), n);
            pushed_any = true;
        }
        return true;
    };

    tts_synth_in_flight_.store(true, std::memory_order_release);
    const auto kres = tts_ref->synthesize_stream(clean, lang_code, speaker_key, std::max(0.7f, std::min(1.6f, speed)), push_cb, &tts_cancel_flag_);
    tts_synth_in_flight_.store(false, std::memory_order_release);
    maybe_kick_live_partial();

    const double aud_sec = kres.num_samples > 0 ? static_cast<double>(kres.num_samples) / sr : 0.0;
    const int64_t aud_ms = static_cast<int64_t>(std::llround(aud_sec * 1000.0));
    const double rtf = aud_sec > 0.0 ? (static_cast<double>(kres.total_ms) / 1000.0) / aud_sec : 0.0;
    const int64_t qbuf = (audio_out_ && stream_token > 0) ? audio_out_->query_stream_stats(stream_token).queued_ms : 0;
    log_info("CoreSession", "[MatchaTts] tokens=%d audio=%.2fs g2p=%lldms synth=%lldms total=%lldms rtf=%.2fx qBuf=%lldms err=%s",
             kres.num_tokens, aud_sec, static_cast<long long>(kres.g2p_ms), static_cast<long long>(kres.synth_ms),
             static_cast<long long>(kres.total_ms), rtf, static_cast<long long>(qbuf), kres.error.c_str());

    const bool ok = !kres.cancelled && kres.error.empty() && got_audio;
    if (ok && !manual) {
        std::lock_guard<std::mutex> lk(state_mu_);
        if (replay_tel_.active && replay_tel_.tts_enabled) {
            const int64_t push_ms = first_push_ms > 0 ? first_push_ms : now_epoch_ms();
            int64_t gap_ms = 0, play_start = push_ms;
            if (replay_tel_.tts_prev_clause_end_ms > 0) {
                if (push_ms > replay_tel_.tts_prev_clause_end_ms) gap_ms = push_ms - replay_tel_.tts_prev_clause_end_ms;
                else play_start = replay_tel_.tts_prev_clause_end_ms + inter_clause_pause_ms;
            }
            const int64_t play_end = play_start + aud_ms;
            replay_tel_.tts_prev_clause_end_ms = play_end;
            const int64_t s_rel = std::max<int64_t>(0, play_start - replay_tel_.origin_wall_ms);
            replay_tel_.tts_clauses.push_back({item_id, kres.synth_ms, aud_ms,
                std::max<int64_t>(0, enqueued_at_ms - replay_tel_.origin_wall_ms), s_rel,
                std::max(s_rel, play_end - replay_tel_.origin_wall_ms), gap_ms, kres.num_tokens, rtf});
        }
    }
    return ok;
}

bool CoreSession::run_manual_tts(
    const std::string& text, const std::string& lang_code, const std::string& speaker_key,
    int64_t record_id, bool check_paused, bool emit_highlight
) {
    if (utf8::trim(text).empty() || !KokoroTtsEngine::is_supported_lang(lang_code)) return false;
    std::string spk = speaker_key;
    float speed = 1.05f;
    {
        std::lock_guard<std::mutex> lk(state_mu_);
        if (releasing_ || (check_paused && paused_) || is_thermal_hot_locked()) return false;
        if (spk.empty()) spk = config_.tts_speaker_key;
        speed = config_.speech_speed_rate;
        ++manual_tts_in_flight_;
    }
    ActiveTaskGuard mg{state_mu_, manual_tts_in_flight_, idle_cv_};
    cancel_playback();
    int64_t ticket = 0;
    {
        std::lock_guard<std::mutex> lk(state_mu_);
        if (releasing_) return false;
        ticket = manual_playback_ticket_ = playback_serial_;
    }
    if (emit_highlight && record_id >= 0) emit_event("playingSubtitle", std::to_string(record_id));

    bool all_ok = true, pushed_any = false;
    int64_t stream_token = 0;
    const auto clauses = utf8::char_count(text) > (is_cjk_lang(lang_code) ? 110u : 260u)
        ? ClauseSplitter::split_for_streaming(text) : std::vector<std::string>{text};
    for (const auto& cl : clauses) {
        { std::lock_guard<std::mutex> lk(state_mu_); if (releasing_ || manual_playback_ticket_ != ticket) { all_ok = false; break; } }
        if (!synthesize_clause_into_stream(stream_token, pushed_any, cl, lang_code, spk, speed, true, ticket, record_id, now_epoch_ms(), pushed_any ? 140 : 0)) {
            all_ok = false; break;
        }
    }
    if (audio_out_ && stream_token > 0) {
        if (all_ok) all_ok = audio_out_->end_and_wait_drain(stream_token);
        else audio_out_->abort_all();
        active_tts_stream_token_.store(0, std::memory_order_release);
    }
    bool resume_q = false, owned = false;
    {
        std::lock_guard<std::mutex> lk(state_mu_);
        if (manual_playback_ticket_ == ticket) { manual_playback_ticket_ = 0; owned = true; resume_q = !releasing_ && !tts_queue_.empty(); }
        else all_ok = false;
    }
    if (emit_highlight && owned) emit_event("playingSubtitle", "-1");
    if (resume_q) kick_tts_playback();
    return all_ok;
}

bool CoreSession::replay_text(const std::string& text, const std::string& target_lang_code, int64_t record_id) {
    return run_manual_tts(text, target_lang_code, "", record_id, true, true);
}

bool CoreSession::preview_voice(const std::string& speaker_key, const std::string& sample_lang, const std::string& sample_text) {
    return run_manual_tts(sample_text, sample_lang, utf8::ascii_tolower(utf8::trim(speaker_key)), -1, false, false);
}

void CoreSession::cancel_playback() {
    tts_cancel_flag_.store(true, std::memory_order_release);
    active_tts_stream_token_.store(0, std::memory_order_release);
    {
        std::lock_guard<std::mutex> lk(state_mu_);
        ++playback_serial_;
        tts_cancel_flag_.store(true, std::memory_order_release);
        manual_playback_ticket_ = 0;
        tts_queue_.clear();
        tts_stream_states_.clear();
        active_tts_item_id_ = -1;
    }
    if (audio_out_) { audio_out_->wake_waiters(); audio_out_->abort_all(); }
    emit_event("playingSubtitle", "-1");
}

// ---- Voiceprint Enrollment & Session State ----

EnrollResult CoreSession::enroll_self_voiceprint(int duration_ms, std::function<void(float progress, float rms)> on_progress) {
    EnrollResult out;
    if (!audio_in_) { out.error_message = "音频采集未初始化"; return out; }
    std::vector<float> clip;
    if (!audio_in_->record_clip(duration_ms, std::move(on_progress), clip) || clip.size() < 16000) {
        out.error_message = "录音过短或麦克风不可用，请重试";
        return out;
    }
    double sq = 0.0;
    for (float v : clip) sq += static_cast<double>(v) * v;
    if (std::sqrt(sq / clip.size()) < 0.005) { out.error_message = "环境过安静未检测到人声，请重试"; return out; }
    auto anchors = SpeakerSwitchAnalyzer::extract_bilingual_anchors(clip.data(), clip.size(),
        [this](const float* p, size_t n) { return run_campp_extract(p, n); });
    if (anchors.empty()) { out.error_message = "声纹提取失败，请检查 CAM++ 模型文件"; return out; }
    { std::lock_guard<std::mutex> lk(state_mu_); self_anchors_ = anchors; }
    out.ok = true;
    out.anchors = std::move(anchors);
    return out;
}

bool CoreSession::rename_speaker(const std::string& speaker_id, const std::string& new_name) {
    bool ok = false;
    { std::lock_guard<std::mutex> lk(state_mu_); ok = clusterer_.rename_speaker(speaker_id, new_name); }
    if (ok) { emit_speakers_snapshot(); emit_subtitles_snapshot(); }
    return ok;
}

bool CoreSession::merge_speakers(const std::string& from_id, const std::string& into_id) {
    bool ok = false, subs_changed = false;
    {
        std::lock_guard<std::mutex> lk(state_mu_);
        ok = clusterer_.merge_speakers(from_id, into_id);
        if (ok) subs_changed = assembler_.apply_speaker_revisions({{from_id, into_id}});
    }
    if (ok) { emit_speakers_snapshot(); if (subs_changed) emit_subtitles_snapshot(); }
    return ok;
}

void CoreSession::load_session_records(const std::vector<SubtitleCard>& records, const std::vector<SpeakerProfile>& speakers) {
    {
        std::lock_guard<std::mutex> lk(state_mu_);
        if (running_) { log_warn("CoreSession", "load_session_records ignored while running"); return; }
        ++run_epoch_; ++capture_serial_; ++record_serial_;
        undo_snapshot_.reset();
        assembler_.load_records(records);
        clusterer_.restore_profiles(speakers);
    }
    cancel_playback();
    emit_subtitles_snapshot();
    emit_speakers_snapshot();
}

std::string CoreSession::clear_subtitles_with_undo() {
    std::shared_ptr<Qwen3AsrEngine> asr_ref;
    {
        std::lock_guard<std::mutex> lk(state_mu_);
        if (assembler_.subtitles().empty()) return "";
        ++record_serial_;
        reset_active_stream_locked(false);
        asr_ref = asr_;
        undo_snapshot_ = SessionClearSnapshot{assembler_.clear_all(), clusterer_.snapshot()};
        clusterer_.reset();
    }
    if (asr_ref) schedule_asr_stream_reset(asr_ref, 0, "AsrStreamReset");
    cancel_playback();
    emit_event("backpressure", "false");
    emit_subtitles_snapshot();
    emit_speakers_snapshot();
    return "ok";
}

bool CoreSession::undo_clear_subtitles() {
    std::shared_ptr<Qwen3AsrEngine> asr_ref;
    {
        std::lock_guard<std::mutex> lk(state_mu_);
        if (!undo_snapshot_) return false;
        ++record_serial_;
        reset_active_stream_locked(false);
        asr_ref = asr_;
        assembler_.load_records(undo_snapshot_->subtitles);
        clusterer_.restore(undo_snapshot_->speaker_snapshot);
        undo_snapshot_.reset();
    }
    if (asr_ref) schedule_asr_stream_reset(asr_ref, 0, "AsrStreamReset");
    cancel_playback();
    emit_event("backpressure", "false");
    emit_subtitles_snapshot();
    emit_speakers_snapshot();
    return true;
}

void CoreSession::discard_undo_snapshot() { std::lock_guard<std::mutex> lk(state_mu_); undo_snapshot_.reset(); }
std::vector<SubtitleCard> CoreSession::current_subtitles() const { std::lock_guard<std::mutex> lk(state_mu_); return assembler_.subtitles(); }
std::vector<SpeakerProfile> CoreSession::current_speakers() const { std::lock_guard<std::mutex> lk(state_mu_); return clusterer_.profile_list(); }
std::string CoreSession::current_subtitles_json() const { std::lock_guard<std::mutex> lk(state_mu_); return serialize_subtitles_json(assembler_.subtitles()); }
std::string CoreSession::current_speakers_json() const { std::lock_guard<std::mutex> lk(state_mu_); return serialize_speakers_json(clusterer_.profile_list()); }
bool CoreSession::is_running() const { std::lock_guard<std::mutex> lk(state_mu_); return running_; }
bool CoreSession::is_paused() const { std::lock_guard<std::mutex> lk(state_mu_); return paused_; }

// ---- Built-in Offline Replay Driver & JSON Serializers ----

ReplayRunResult CoreSession::run_replay_file(
    const std::string& file_path, const std::string& file_name, const std::string& target_lang_code,
    bool real_time_pacing, bool enable_tts
) {
    ReplayRunResult result;
    std::ifstream ifs(file_path, std::ios::binary | std::ios::ate);
    if (!ifs.is_open()) { result.error_message = "Failed to open replay file: " + file_path; return result; }
    const std::streamsize fsize = ifs.tellg();
    if (fsize <= 0) { result.error_message = "Empty replay file: " + file_path; return result; }
    std::vector<uint8_t> raw(static_cast<size_t>(fsize));
    ifs.seekg(0, std::ios::beg);
    ifs.read(reinterpret_cast<char*>(raw.data()), fsize);
    std::vector<float> samples;
    if (!VadEndpoint::decode_pcm_or_wav(raw.data(), raw.size(), samples)) { result.error_message = "Failed to decode PCM/WAV: " + file_path; return result; }

    stop();
    wait_for_inference_idle();
    if (enable_tts) (void)ensure_kokoro_loaded();

    std::string prev_target;
    bool prev_muted = false;
    {
        std::lock_guard<std::mutex> lk(state_mu_);
        prev_target = config_.target_lang_code; prev_muted = config_.muted;
        if (!target_lang_code.empty()) config_.target_lang_code = target_lang_code;
        config_.muted = !enable_tts;
        assembler_.clear_all(); clusterer_.reset(); reset_continuity_state_locked();
        ++run_epoch_; ++capture_serial_; ++record_serial_;
        running_ = replay_mode_ = true; paused_ = false;
        replay_tel_ = ReplayTelemetry{};
        replay_tel_.active = true; replay_tel_.tts_enabled = enable_tts;
    }
    { std::lock_guard<std::mutex> vlk(vad_mu_); vad_.reset(); }

    const int64_t audio_dur_ms = samples_to_ms(samples.size());
    const auto perf_start = read_process_perf_snapshot();
    const int64_t origin_wall = now_epoch_ms();
    const auto origin_steady = std::chrono::steady_clock::now();
    { std::lock_guard<std::mutex> lk(state_mu_); replay_tel_.origin_wall_ms = origin_wall; }

    constexpr size_t kFrame = 640, kTrail = 38400;
    const size_t total = samples.size() + kTrail;
    std::vector<float> fbuf(kFrame, 0.0f);
    for (size_t off = 0, fi = 0; off < total; off += kFrame, ++fi) {
        const size_t n = std::min(kFrame, total - off);
        for (size_t i = 0; i < n; ++i) fbuf[i] = (off + i < samples.size()) ? samples[off + i] : 0.0f;
        if (real_time_pacing && fi > 0) {
            const auto tp = origin_steady + std::chrono::milliseconds(static_cast<int64_t>(fi) * 40);
            if (tp > std::chrono::steady_clock::now()) std::this_thread::sleep_until(tp);
        }
        push_audio(fbuf.data(), n);
    }

    std::this_thread::sleep_for(std::chrono::milliseconds(350));
    flush_held_now(); wait_for_inference_idle();
    std::this_thread::sleep_for(std::chrono::milliseconds(150));
    flush_held_now(); wait_for_inference_idle();
    if (enable_tts) {
        std::unique_lock<std::mutex> lk(state_mu_);
        idle_cv_.wait_for(lk, std::chrono::seconds(45), [&]() { return !tts_draining_ && tts_queue_.empty(); });
    }

    const int64_t wall_ms = now_epoch_ms() - origin_wall;
    const auto perf_end = read_process_perf_snapshot();
    ReplayTelemetry tel_copy;
    std::vector<SubtitleCard> subs_copy;
    std::vector<SpeakerProfile> spks_copy;
    std::string eff_target;
    {
        std::lock_guard<std::mutex> lk(state_mu_);
        tel_copy = replay_tel_; subs_copy = assembler_.subtitles(); spks_copy = clusterer_.profile_list();
        eff_target = config_.target_lang_code;
        replay_tel_.active = replay_mode_ = false;
        config_.target_lang_code = prev_target; config_.muted = prev_muted;
    }
    stop();
    result.metrics_json = build_replay_metrics_json(file_name, eff_target, audio_dur_ms, origin_wall, wall_ms,
                                                    tel_copy, subs_copy, spks_copy, perf_start, perf_end, result);
    result.ok = true;
    return result;
}

std::string CoreSession::build_replay_metrics_json(
    const std::string& file_name, const std::string& target_lang_code, int64_t audio_dur_ms,
    int64_t origin_wall_ms, int64_t wall_elapsed_ms, const ReplayTelemetry& tel,
    const std::vector<SubtitleCard>& subs, const std::vector<SpeakerProfile>& speakers,
    const ProcessPerfSnapshot& perf_start, const ProcessPerfSnapshot& perf_end, ReplayRunResult& out
) const {
    std::unordered_map<int64_t, const ReplayTelemetry::TransRec*> by_utt;
    std::unordered_map<int64_t, std::deque<const ReplayTelemetry::TransRec*>> by_rec;
    std::unordered_map<int64_t, bool> used;
    for (const auto& tr : tel.translations) {
        if (tr.utterance_id > 0) by_utt[tr.utterance_id] = &tr;
        by_rec[tr.record_id].push_back(&tr);
    }
    std::unordered_map<int64_t, std::string> card_spk;
    for (const auto& s : subs) card_spk[s.id] = s.speaker_id;

    std::vector<int64_t> lats;
    int leaks = 0, cached_n = 0;
    int64_t cached_sum = 0;
    std::ostringstream turns_ss;
    turns_ss << "[";
    for (size_t i = 0; i < tel.commits.size(); ++i) {
        const auto& c = tel.commits[i];
        const std::string spk = !c.speaker_id.empty() ? c.speaker_id : (card_spk.count(c.record_id) ? card_spk[c.record_id] : "");
        const ReplayTelemetry::TransRec* tr = nullptr;
        if (c.utterance_id > 0 && by_utt.count(c.utterance_id)) { tr = by_utt[c.utterance_id]; used[tr->utterance_id] = true; }
        if (!tr && by_rec.count(c.record_id)) {
            auto& dq = by_rec[c.record_id];
            while (!dq.empty()) {
                const auto* cand = dq.front(); dq.pop_front();
                if (!used[cand->utterance_id]) { tr = cand; used[cand->utterance_id] = true; break; }
            }
        }
        const int64_t rs = std::max<int64_t>(0, std::min(audio_dur_ms, c.audio_start_ms - origin_wall_ms));
        const int64_t re = std::max(rs, std::min(audio_dur_ms, c.audio_end_ms - origin_wall_ms));
        const int64_t ar = std::max<int64_t>(0, c.wall_ms - origin_wall_ms);
        const int64_t tr_rel = tr ? std::max<int64_t>(0, tr->wall_ms - origin_wall_ms) : 0;
        const int64_t e2e = tr ? std::max<int64_t>(0, tr_rel - re) : 0;
        if (tr) { lats.push_back(e2e); if (tr->echoed_prompt) ++leaks; cached_sum += tr->cached_tokens; ++cached_n; }
        if (i > 0) turns_ss << ",";
        turns_ss << "{\"recordId\":" << c.record_id << ",\"segmentId\":" << c.segment_id << ",\"role\":" << json_str(c.role)
                 << ",\"speakerId\":" << json_opt_str(spk) << ",\"source\":" << json_str(c.source_text)
                 << ",\"translation\":" << json_str(tr ? tr->translated_text : "") << ",\"cause\":" << json_str(c.cause)
                 << ",\"audioStartMs\":" << rs << ",\"audioEndMs\":" << re << ",\"asrCommittedRelMs\":" << ar
                 << ",\"translationDoneRelMs\":" << tr_rel << ",\"e2eLatencyMs\":" << e2e << ",\"asrMs\":" << c.asr_ms
                 << ",\"speakerMs\":" << c.speaker_ms << ",\"translateMs\":" << (tr ? tr->translate_ms : 0)
                 << ",\"prefillMs\":" << (tr ? tr->prefill_ms : 0) << ",\"decodeMs\":" << (tr ? tr->decode_ms : 0)
                 << ",\"promptTokens\":" << (tr ? tr->prompt_tokens : 0) << ",\"cachedTokens\":" << (tr ? tr->cached_tokens : 0)
                 << ",\"genTokens\":" << (tr ? tr->gen_tokens : 0) << ",\"echoedPrompt\":" << ((tr && tr->echoed_prompt) ? "true" : "false") << "}";
    }
    turns_ss << "]";
    for (const auto& l : tel.translations) if (!used[l.utterance_id] && l.echoed_prompt) ++leaks;

    std::sort(lats.begin(), lats.end());
    int64_t lsum = 0; for (int64_t l : lats) lsum += l;
    const int64_t p50 = percentile_val(lats, 0.5), p90 = percentile_val(lats, 0.9);
    const int64_t avg_lat = lats.empty() ? 0 : static_cast<int64_t>(std::llround(static_cast<double>(lsum) / lats.size()));
    const double avg_cached = cached_n > 0 ? std::round((static_cast<double>(cached_sum) * 10.0) / cached_n) / 10.0 : 0.0;
    const int64_t cpu_ms = std::max<int64_t>(0, perf_end.proc_cpu_ms - perf_start.proc_cpu_ms);
    const double cpu_rtf = audio_dur_ms > 0 ? std::round((static_cast<double>(cpu_ms) * 100.0) / audio_dur_ms) / 100.0 : 0.0;
    const int64_t rss0 = perf_start.rss_kb / 1024, rss1 = perf_end.rss_kb / 1024;
    const double avg_kv = tel.asr_cached_kv_count > 0 ? std::round((static_cast<double>(tel.asr_cached_kv_sum) * 10.0) / tel.asr_cached_kv_count) / 10.0 : 0.0;
    const auto sched_st = scheduler_->stats();

    out.turn_count = static_cast<int>(tel.commits.size()); out.speaker_count = static_cast<int>(speakers.size());
    out.prompt_leak_count = leaks; out.p50_latency_ms = p50; out.p90_latency_ms = p90;
    out.max_partial_gap_ms = tel.max_partial_gap_ms; out.avg_cached_tokens = avg_cached;
    out.proc_cpu_ms = cpu_ms; out.rss_end_mb = rss1;

    std::ostringstream sub_ss, tts_ss;
    sub_ss << "[";
    for (size_t i = 0; i < subs.size(); ++i) {
        if (i > 0) sub_ss << ",";
        sub_ss << "{\"id\":" << subs[i].id << ",\"role\":" << json_str(subs[i].role == SpeakerRole::Self ? "SELF" : "OTHER")
               << ",\"speakerId\":" << json_opt_str(subs[i].speaker_id) << ",\"detectedLang\":" << json_str(subs[i].detected_lang)
               << ",\"originalText\":" << json_str(subs[i].original_text) << ",\"translatedText\":" << json_str(subs[i].translated_text.value_or("")) << "}";
    }
    sub_ss << "]";

    if (tel.tts_enabled && !tel.tts_clauses.empty()) {
        int64_t aud = 0, dead = 0;
        std::vector<int64_t> gaps, ttfas;
        std::vector<double> rtfs;
        for (size_t i = 0; i < tel.tts_clauses.size(); ++i) {
            const auto& tc = tel.tts_clauses[i];
            aud += tc.audio_ms;
            if (i > 0) { gaps.push_back(tc.gap_ms); dead += tc.gap_ms; }
            if (tc.start_rel_ms >= tc.enqueued_rel_ms) ttfas.push_back(tc.start_rel_ms - tc.enqueued_rel_ms);
            if (tc.rtf > 0.0) rtfs.push_back(tc.rtf);
        }
        std::sort(gaps.begin(), gaps.end()); std::sort(ttfas.begin(), ttfas.end()); std::sort(rtfs.begin(), rtfs.end());
        const double dead_ratio = (aud + dead) > 0 ? static_cast<double>(dead) / (aud + dead) : 0.0;
        tts_ss << "{\"clauseCount\":" << tel.tts_clauses.size() << ",\"audioTotalMs\":" << aud << ",\"deadSilenceMs\":" << dead
               << ",\"deadSilenceRatio\":" << json_f64(dead_ratio) << ",\"interClauseGapP50Ms\":" << percentile_val(gaps, 0.5)
               << ",\"interClauseGapP90Ms\":" << percentile_val(gaps, 0.9) << ",\"interClauseGapMaxMs\":" << (gaps.empty() ? 0 : gaps.back())
               << ",\"liveRtfP50\":" << json_f64(percentile_val(rtfs, 0.5)) << ",\"liveRtfP90\":" << json_f64(percentile_val(rtfs, 0.9))
               << ",\"underrunCount\":" << tel.tts_underrun_count << ",\"underrunMs\":" << tel.tts_underrun_ms
               << ",\"rendererRecreateCount\":" << tel.tts_renderer_recreates << ",\"ttfaP50Ms\":" << percentile_val(ttfas, 0.5) << "}";
    } else tts_ss << "null";

    std::ostringstream ss;
    ss << "{\"schemaVersion\":2,\"fileName\":" << json_str(file_name) << ",\"targetLang\":" << json_str(target_lang_code)
       << ",\"audioDurationMs\":" << audio_dur_ms << ",\"wallElapsedMs\":" << wall_elapsed_ms
       << ",\"turnCount\":" << tel.commits.size() << ",\"speakerCount\":" << speakers.size()
       << ",\"promptLeakCount\":" << leaks << ",\"partialStepCount\":" << tel.partial_step_count
       << ",\"skippedBusyPartialCount\":" << tel.skipped_busy_partial_count << ",\"maxPartialGapMs\":" << tel.max_partial_gap_ms
       << ",\"p50LatencyMs\":" << p50 << ",\"p90LatencyMs\":" << p90 << ",\"avgLatencyMs\":" << avg_lat
       << ",\"avgCachedTokens\":" << json_f64(avg_cached) << ",\"tts\":" << tts_ss.str()
       << ",\"perf\":{\"procCpuMs\":" << cpu_ms << ",\"cpuRtf\":" << json_f64(cpu_rtf)
       << ",\"rssStartMb\":" << rss0 << ",\"rssEndMb\":" << rss1
       << ",\"asrEncoderMsTotal\":" << tel.asr_encoder_ms_total << ",\"asrPrefillMsTotal\":" << tel.asr_prefill_ms_total
       << ",\"asrDecodeMsTotal\":" << tel.asr_decode_ms_total << ",\"asrLockWaitMsTotal\":" << tel.asr_lock_wait_ms_total
       << ",\"asrQueueWaitMsTotal\":" << tel.asr_queue_wait_ms_total << ",\"asrAvgCachedKvTokens\":" << json_f64(avg_kv)
       << ",\"schedMaxWaitMs\":" << sched_st.max_queue_wait_ms
       << ",\"batteryStartSoc\":-1,\"batteryEndSoc\":-1,\"batteryTempStartC\":-1,\"batteryTempEndC\":-1,\"thermalStartLevel\":-1,\"thermalEndLevel\":-1}"
       << ",\"turns\":" << turns_ss.str() << ",\"speakers\":" << serialize_speakers_json(speakers)
       << ",\"subtitles\":" << sub_ss.str() << "}";
    return ss.str();
}

std::string CoreSession::serialize_subtitle_card_json(const SubtitleCard& c) {
    std::ostringstream ss;
    ss << "{\"id\":" << c.id << ",\"role\":" << json_str(c.role == SpeakerRole::Self ? "SELF" : "OTHER")
       << ",\"detectedLang\":" << json_str(c.detected_lang) << ",\"originalText\":" << json_str(c.original_text)
       << ",\"translatedText\":" << (c.translated_text ? json_str(*c.translated_text) : "null")
       << ",\"isTranslating\":" << (c.is_translating ? "true" : "false") << ",\"speakerId\":" << json_opt_str(c.speaker_id)
       << ",\"latencyMs\":" << (c.latency_ms ? std::to_string(*c.latency_ms) : "null");
    if (c.stage_latency.valid) {
        ss << ",\"stageLatency\":{\"asrMs\":" << c.stage_latency.asr_ms << ",\"speakerMs\":" << c.stage_latency.speaker_ms
           << ",\"translateMs\":" << c.stage_latency.translate_ms << ",\"translateTokensPerSec\":"
           << (c.stage_latency.translate_tokens_per_sec ? json_f64(*c.stage_latency.translate_tokens_per_sec) : "null")
           << ",\"totalSubtitleMs\":" << c.stage_latency.total_subtitle_ms << ",\"totalAudioTtfaMs\":"
           << (c.stage_latency.total_audio_ttfa_ms ? std::to_string(*c.stage_latency.total_audio_ttfa_ms) : "null") << "}";
    } else ss << ",\"stageLatency\":null";
    ss << ",\"timestampMs\":" << c.timestamp_ms << ",\"unstableTail\":" << json_str(c.unstable_tail)
       << ",\"isStreamingAsr\":" << (c.is_streaming_asr ? "true" : "false") << ",\"sentences\":[";
    for (size_t j = 0; j < c.sentences.size(); ++j) {
        const auto& s = c.sentences[j];
        if (j > 0) ss << ",";
        ss << "{\"idx\":" << s.idx << ",\"source\":" << json_str(s.source) << ",\"translation\":" << json_str(s.translation)
           << ",\"state\":" << json_str(s.state) << ",\"speakerId\":" << json_opt_str(s.speaker_id)
           << ",\"startSec\":" << json_f64(s.start_sec) << ",\"endSec\":" << json_f64(s.end_sec)
           << ",\"utteranceId\":" << s.utterance_id << "}";
    }
    ss << "]}";
    return ss.str();
}

std::string CoreSession::serialize_subtitles_json(const std::vector<SubtitleCard>& subs) {
    std::string out = "[";
    out.reserve(subs.size() * 256 + 2);
    for (size_t i = 0; i < subs.size(); ++i) {
        if (i > 0) out.push_back(',');
        out += serialize_subtitle_card_json(subs[i]);
    }
    out.push_back(']');
    return out;
}

std::string CoreSession::serialize_speakers_json(const std::vector<SpeakerProfile>& speakers) {
    std::ostringstream ss;
    ss << "[";
    for (size_t i = 0; i < speakers.size(); ++i) {
        const auto& p = speakers[i];
        if (i > 0) ss << ",";
        ss << "{\"id\":" << json_str(p.id) << ",\"defaultLabel\":" << json_str(p.default_label)
           << ",\"customName\":" << json_opt_str(p.custom_name) << ",\"colorIndex\":" << p.color_index
           << ",\"sampleCount\":" << p.sample_count << "}";
    }
    ss << "]";
    return ss.str();
}

std::string CoreSession::serialize_engine_status_json(const CoreEngineStatus& st) {
    std::ostringstream ss;
    ss << "{\"segmenterBackend\":" << json_str(st.segmenter_backend) << ",\"asrBackend\":" << json_str(st.asr_backend)
       << ",\"speakerBackend\":" << json_str(st.speaker_backend) << ",\"translatorBackend\":" << json_str(st.translator_backend)
       << ",\"ttsBackend\":" << json_str(st.tts_backend)
       << ",\"vadReady\":" << (st.vad_ready ? "true" : "false") << ",\"asrReady\":" << (st.asr_ready ? "true" : "false")
       << ",\"translatorReady\":" << (st.translator_ready ? "true" : "false")
       << ",\"speakerReady\":" << (st.speaker_ready ? "true" : "false") << ",\"ttsReady\":" << (st.tts_ready ? "true" : "false") << "}";
    return ss.str();
}

}  // namespace offline_ai
