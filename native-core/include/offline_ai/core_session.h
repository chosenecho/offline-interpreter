#pragma once

#include <atomic>
#include <condition_variable>
#include <cstdint>
#include <deque>
#include <functional>
#include <memory>
#include <mutex>
#include <optional>
#include <string>
#include <unordered_map>
#include <utility>
#include <vector>

#include "offline_ai/campp_engine.h"
#include "offline_ai/inference_scheduler.h"
#include "offline_ai/kokoro_tts_engine.h"
#include "offline_ai/qwen3asr_engine.h"
#include "offline_ai/sentence_committer.h"
#include "offline_ai/speaker_clusterer.h"
#include "offline_ai/text_processing.h"
#include "offline_ai/transcript_assembler.h"
#include "offline_ai/translator_engine.h"
#include "offline_ai/vad_endpoint.h"

namespace offline_ai {

struct AudioRouteStatus {
    std::string built_in_mic_name;
    bool is_built_in_mic_available = false, is_mic_locked = false;
};

class AudioInputAdapter {
public:
    virtual ~AudioInputAdapter() = default;
    virtual AudioRouteStatus query_route_info() = 0;
    virtual bool start_capture(std::function<void(const float* pcm, size_t n)> on_frame) = 0;
    virtual bool stop_capture() = 0;
    virtual void cancel_pending_capture() = 0;
    virtual bool record_clip(int duration_ms, std::function<void(float progress, float rms)> on_progress,
                             std::vector<float>& out_pcm) = 0;
};

struct AudioStreamStats {
    int64_t played_frames = 0, total_pushed_frames = 0, queued_ms = 0, first_write_ms = 0;
    int64_t underrun_count = 0, underrun_ms = 0;
    bool active = false;
};

class AudioOutputAdapter {
public:
    virtual ~AudioOutputAdapter() = default;
    virtual int64_t start_stream(int sample_rate_hz, float speed, bool manual) = 0;
    virtual void push_pcm_int16(int64_t token, const int16_t* pcm, size_t n_samples) = 0;
    virtual bool end_and_wait_drain(int64_t token) = 0;
    virtual void abort_all() = 0;
    virtual void set_idle_draining(int64_t /*token*/, bool /*idle*/) {}
    virtual void wake_waiters() {}
    virtual AudioStreamStats query_stream_stats(int64_t /*token*/) const { return {}; }
    virtual bool wait_until_drained_or_event(int64_t token, std::function<bool()> /*should_wake_early*/) {
        return end_and_wait_drain(token);
    }
};

struct CoreModelConfig {
    std::string vad_onnx_path, asr_encoder_onnx_path, asr_encoder_omc_path, asr_encoder_cache_dir;
    std::string asr_llm_gguf_path, campp_omc_path, campp_onnx_path, campp_cache_dir, translator_gguf_path;
    int asr_decode_threads = 4, asr_prefill_threads = 4;
    int translator_decode_threads = 4, translator_prefill_threads = 4, translator_ctx_len = 768;
};

struct TtsModelConfig {
    std::string kokoro_onnx_path, kokoro_voices_path, kokoro_tokens_path;
    std::string kokoro_lexicon_zh_path, kokoro_lexicon_en_path;
    int kokoro_threads = 4;
};

struct CoreEngineStatus {
    std::string segmenter_backend = "未初始化", asr_backend = "未初始化", speaker_backend = "未初始化";
    std::string translator_backend = "未初始化", tts_backend = "未初始化";
    bool vad_ready = false, asr_ready = false, translator_ready = false, speaker_ready = false, tts_ready = false;
};

struct SessionConfig {
    std::string target_lang_code = "zh", locked_source_lang = "auto", hotwords_csv;
    std::string vad_preset_id = "BALANCED", sensitivity_id = "STANDARD", tts_speaker_key = "vivian";
    std::string thermal_tier = "NORMAL";
    float speech_speed_rate = 1.05f;
    bool muted = false, voiceprint_enabled = true, multi_speaker_enabled = true, ui_preview_suppressed = false;
};

struct SessionEvent { std::string type, payload_json; };
using SessionEventCallback = std::function<void(const SessionEvent&)>;

struct EnrollResult {
    bool ok = false;
    std::string error_message;
    std::vector<std::vector<float>> anchors;
};

struct ReplayRunResult {
    bool ok = false;
    std::string error_message, metrics_json;
    int turn_count = 0, speaker_count = 0, prompt_leak_count = 0;
    int64_t p50_latency_ms = 0, p90_latency_ms = 0, max_partial_gap_ms = 0;
    double avg_cached_tokens = 0.0;
    int64_t proc_cpu_ms = 0, rss_end_mb = 0;
};

class CoreSession {
public:
    CoreSession(std::shared_ptr<AudioInputAdapter> audio_in = nullptr,
                std::shared_ptr<AudioOutputAdapter> audio_out = nullptr,
                InferenceScheduler* scheduler = nullptr);
    ~CoreSession();
    CoreSession(const CoreSession&) = delete;
    CoreSession& operator=(const CoreSession&) = delete;

    void set_event_callback(SessionEventCallback cb);

    CoreEngineStatus init_core_models(const CoreModelConfig& cfg);
    CoreEngineStatus init_tts_model(const TtsModelConfig& cfg);
    void unload_tts_model();
    bool unload_models_if_idle();
    CoreEngineStatus engine_status() const;
    void release_all();

    void update_config(const SessionConfig& cfg);
    void set_self_voiceprints(const std::vector<std::vector<float>>& anchors);
    void set_ui_preview_suppressed(bool suppressed);
    void set_thermal_tier(const std::string& tier);
    void handle_memory_pressure(bool severe);
    AudioRouteStatus query_route_info() const;

    bool start_mic(const std::string& session_id);
    bool start_mic_with_intent(const std::string& session_id, uint64_t expected_intent_gen);
    uint64_t capture_intent_gen() const { return capture_intent_gen_.load(std::memory_order_acquire); }
    bool set_paused(bool paused);
    bool stop();
    void cancel_pending_capture();
    void wait_for_inference_idle();

    void push_audio(const float* pcm, size_t n_samples);
    void flush_held_now();

    bool replay_text(const std::string& text, const std::string& target_lang_code, int64_t record_id = -1);
    bool preview_voice(const std::string& speaker_key, const std::string& sample_lang, const std::string& sample_text);
    void cancel_playback();

    EnrollResult enroll_self_voiceprint(int duration_ms, std::function<void(float progress, float rms)> on_progress);

    bool rename_speaker(const std::string& speaker_id, const std::string& new_name);
    bool merge_speakers(const std::string& from_id, const std::string& into_id);
    void load_session_records(const std::vector<SubtitleCard>& records, const std::vector<SpeakerProfile>& speakers);
    std::string clear_subtitles_with_undo();
    bool undo_clear_subtitles();
    void discard_undo_snapshot();

    std::vector<SubtitleCard> current_subtitles() const;
    std::vector<SpeakerProfile> current_speakers() const;
    std::string current_subtitles_json() const;
    std::string current_speakers_json() const;
    bool is_running() const;
    bool is_paused() const;

    ReplayRunResult run_replay_file(const std::string& file_path, const std::string& file_name,
                                    const std::string& target_lang_code, bool real_time_pacing = true,
                                    bool enable_tts = false);

    static std::string serialize_subtitle_card_json(const SubtitleCard& card);
    static std::string serialize_subtitles_json(const std::vector<SubtitleCard>& subs);
    static std::string serialize_speakers_json(const std::vector<SpeakerProfile>& speakers);
    static std::string serialize_engine_status_json(const CoreEngineStatus& st);

private:
    struct SpeechSegment {
        int segment_id = 0;
        int64_t run_epoch = 0, record_serial = 0, capture_serial = 0, playback_serial = 0, start_ms = 0, end_ms = 0;
        std::vector<float> samples;
        std::string cause = "silence";
        bool pause_tail = false;
        size_t overlap_prefix_samples = 0;
    };

    struct LiveUtteranceState {
        int segment_id = 0, hotword_revision = 0, steps_completed = 0;
        int64_t item_id = 0, run_epoch = 0, record_serial = 0, capture_serial = 0, playback_serial = 0;
        int64_t native_stream_id = 0, vad_window_ver = 0, last_step_end_wall_ms = 0, started_at_ms = 0;
        int64_t min_report_start_ms = 0, max_report_end_ms = 0;
        std::string active_speaker_id, locked_lang = "auto", hotwords_csv, last_committed_sentence_text, last_live_tail;
        bool active_card_has_sentences = false, ended = false, had_valley_split = false, vad_speech_since_step = true;
        size_t vad_shed_samples = 0, pending_carry_samples = 0, stream_base_sample = 0;
        size_t pushed_samples = 0, audio_pcm_base_sample = 0, overlap_prefix_samples = 0;
        std::vector<float> pending_pcm, audio_pcm;
        SentenceCommitter committer{0};
        double last_commit_audio_sec = 0.0;
    };

    struct PendingFinalItem {
        std::optional<SpeechSegment> segment;
        std::shared_ptr<LiveUtteranceState> live;
        bool split_done = false;
    };

    struct TtsStreamState {
        size_t dispatched_bytes = 0;
        std::shared_ptr<std::atomic<bool>> model_deferred;
    };

    struct TtsPlaybackItem {
        int64_t run_epoch = 0, record_serial = 0, capture_serial = 0, playback_serial = 0, item_id = -1, enqueued_at_ms = 0;
        std::string text, lang_code;
        std::shared_ptr<std::atomic<bool>> model_deferred;
    };

    struct EnqueueFinalOutcome { bool subtitles_changed = false, backpressure = false; };

    struct ReplayTelemetry {
        bool active = false, tts_enabled = false;
        int64_t origin_wall_ms = 0, max_partial_gap_ms = 0;
        int partial_step_count = 0, skipped_busy_partial_count = 0, asr_cached_kv_count = 0, tts_renderer_recreates = 0;
        int64_t asr_encoder_ms_total = 0, asr_prefill_ms_total = 0, asr_decode_ms_total = 0;
        int64_t asr_lock_wait_ms_total = 0, asr_queue_wait_ms_total = 0, asr_cached_kv_sum = 0;
        int64_t tts_underrun_count = 0, tts_underrun_ms = 0, tts_prev_clause_end_ms = 0;
        std::unordered_map<int64_t, int64_t> last_partial_wall_by_item;

        struct CommitRec {
            int64_t record_id = 0, utterance_id = 0, audio_start_ms = 0, audio_end_ms = 0, asr_ms = 0, speaker_ms = 0, wall_ms = 0;
            int segment_id = 0;
            std::string role, speaker_id, source_text, cause;
        };
        struct TransRec {
            int64_t utterance_id = 0, record_id = 0, translate_ms = 0, prefill_ms = 0, decode_ms = 0;
            int64_t prompt_tokens = 0, cached_tokens = 0, gen_tokens = 0, wall_ms = 0;
            std::string translated_text;
            bool echoed_prompt = false;
        };
        struct TtsRec {
            int64_t item_id = -1, synth_ms = 0, audio_ms = 0, enqueued_rel_ms = 0, start_rel_ms = 0, end_rel_ms = 0, gap_ms = 0;
            int tokens = 0;
            double rtf = 0.0;
        };
        std::vector<CommitRec> commits;
        std::vector<TransRec> translations;
        std::vector<TtsRec> tts_clauses;
    };

    struct HeldSentence {
        Utterance utt;
        int64_t armed_at_ms = 0, audio_start_ms = 0, audio_end_ms = 0;
        int segment_id = 0;
        std::string speaker_id, cause;
        size_t commit_rec_idx = 0;
        bool has_commit_rec = false;
    };

    static int64_t now_epoch_ms();
    static LanguageBasis resolve_lang_basis(const std::string& lang, const std::string& locked_lang, bool from_model);
    static std::pair<std::string, LanguageBasis> resolve_asr_lang(
        const std::string& raw_model_lang, const std::string& text, const std::string& locked_lang);

    bool is_thermal_warm_locked() const { return config_.thermal_tier == "WARM"; }
    bool is_thermal_hot_locked() const { return config_.thermal_tier == "HOT"; }
    bool owns_record_locked(int64_t epoch, int64_t rec_serial) const {
        return running_ && epoch == run_epoch_ && rec_serial == record_serial_;
    }
    bool can_speak_locked(int64_t epoch, int64_t rec_serial, int64_t capture_serial, int64_t playback_serial) const;
    bool is_tts_ready_for_lang_locked(const std::string& lang_code) const;
    bool finish_or_discard_live_locked(const LiveUtteranceState& live);
    void reset_active_stream_locked(bool finalize_live_card, bool* subs_changed = nullptr);
    std::shared_ptr<KokoroTtsEngine> ensure_kokoro_loaded();
    bool start_mic_impl(const std::string& session_id, std::optional<uint64_t> expected_intent_gen);
    void schedule_asr_stream_reset(const std::shared_ptr<Qwen3AsrEngine>& asr_ref, int64_t stream_id, const char* trace_name);
    void wait_for_all_tasks_idle();
    void emit_event(const std::string& type, const std::string& payload);
    void emit_subtitles_snapshot();
    void emit_subtitle_upsert(int64_t card_id, bool persist = true);
    void emit_speakers_snapshot();
    void emit_engine_status();
    void emit_live_preview_tail(const std::shared_ptr<LiveUtteranceState>& live, int64_t item_id, int64_t epoch,
                                int64_t rec_serial, const std::string& raw_text, const std::string& default_lang,
                                bool strip_committed);

    bool handle_utterance_start_locked(int segment_id, int64_t epoch, int64_t rec_serial, int64_t capture,
                                       int64_t playback_ser, const std::vector<float>& pre_roll,
                                       std::shared_ptr<Qwen3AsrEngine>* stale_asr_out = nullptr,
                                       int64_t* stale_stream_id_out = nullptr, size_t overlap_prefix_samples = 0,
                                       int64_t min_report_start_ms = 0);
    void handle_utterance_audio_locked(int segment_id, const float* frame, size_t n, bool frame_has_speech);
    EnqueueFinalOutcome handle_utterance_end_locked(int segment_id, std::optional<SpeechSegment> seg, bool had_valley_split);
    EnqueueFinalOutcome enqueue_final_item_locked(PendingFinalItem item);

    size_t current_partial_hop_samples_locked(const LiveUtteranceState& live) const;
    int64_t current_busy_cooldown_ms_locked() const { return is_thermal_warm_locked() ? 950 : 700; }

    void maybe_kick_live_partial();
    void kick_segments();
    void kick_mid_stream_probe(int seg_id, int64_t epoch, int64_t rec_serial, int64_t capture, int64_t playback_ser,
                               int64_t win_ver, int64_t win_head, std::vector<float> probe_audio);

    void run_single_live_partial(std::shared_ptr<LiveUtteranceState> live);
    void maybe_soft_reset_stream(const std::shared_ptr<LiveUtteranceState>& live);
    void drain_segment_queue();
    void process_final_item(PendingFinalItem item);

    SpeakerAnalysis run_speaker_analysis(int segment_id, const float* pcm, size_t n);
    SpeakerExtractOut run_campp_extract(const float* pcm, size_t n);
    void dispatch_committed_sentence(const std::shared_ptr<LiveUtteranceState>& live, const CommittedSentence& cs,
                                     const std::vector<float>& audio_slice, const std::string& lang,
                                     LanguageBasis lang_basis, int64_t asr_ms, const std::string& remaining_tail,
                                     bool is_final_turn_end, const std::string& cause,
                                     const std::optional<SpeakerAnalysis>& precomputed_analysis = std::nullopt);

    void enqueue_translation(const Utterance& utt);
    void process_translation_utterance(const Utterance& utt);

    void on_translation_chunk_for_tts(const TranslationChunk& chunk, const Utterance& utt);
    void kick_tts_playback();
    void drain_tts_queue();
    bool synthesize_clause_into_stream(int64_t& stream_token, bool& pushed_any_in_stream, const std::string& text,
                                       const std::string& lang_code, const std::string& speaker_key, float speed,
                                       bool manual, int64_t expected_serial, int64_t item_id, int64_t enqueued_at_ms,
                                       int inter_clause_pause_ms);
    bool run_manual_tts(const std::string& text, const std::string& lang_code, const std::string& speaker_key,
                        int64_t record_id, bool check_paused, bool emit_highlight);
    std::optional<Utterance> flush_held_sentence_locked();
    void reset_continuity_state_locked();

    std::string build_replay_metrics_json(const std::string& file_name, const std::string& target_lang_code,
                                          int64_t audio_dur_ms, int64_t origin_wall_ms, int64_t wall_elapsed_ms,
                                          const ReplayTelemetry& tel, const std::vector<SubtitleCard>& subs,
                                          const std::vector<SpeakerProfile>& speakers,
                                          const ProcessPerfSnapshot& perf_start, const ProcessPerfSnapshot& perf_end,
                                          ReplayRunResult& out_summary) const;

    std::shared_ptr<AudioInputAdapter> audio_in_;
    std::shared_ptr<AudioOutputAdapter> audio_out_;
    InferenceScheduler* scheduler_ = nullptr;

    mutable std::mutex event_mu_;
    SessionEventCallback event_cb_;

    mutable std::mutex vad_mu_;
    VadEndpoint vad_;
    std::shared_ptr<Qwen3AsrEngine> asr_;
    std::shared_ptr<CamppEngine> campp_;
    std::shared_ptr<TranslatorEngine> translator_;
    mutable std::mutex tts_init_mu_;
    TtsModelConfig tts_config_;
    bool tts_config_ready_ = false;
    std::shared_ptr<KokoroTtsEngine> kokoro_tts_;
    std::atomic<bool> tts_cancel_flag_{false}, tts_synth_in_flight_{false};
    std::atomic<int64_t> active_tts_stream_token_{0};
    std::atomic<uint64_t> capture_intent_gen_{0};

    mutable std::mutex state_mu_;
    std::condition_variable idle_cv_;

    SessionConfig config_;
    int hotword_revision_ = 0, segment_counter_ = 1, active_streaming_seg_id_ = 0;
    int probe_in_flight_ = 0, mt_in_flight_ = 0, active_scheduler_tasks_ = 0, manual_tts_in_flight_ = 0;
    std::string last_recognition_notice_;
    std::vector<std::vector<float>> self_anchors_;
    CoreEngineStatus engine_status_;

    bool running_ = false, paused_ = false, replay_mode_ = false, releasing_ = false, core_init_in_flight_ = false;
    bool live_partial_in_flight_ = false, processing_in_flight_ = false, tts_draining_ = false, last_other_unclosed_ = false;
    int64_t run_epoch_ = 0, record_serial_ = 0, capture_serial_ = 0, playback_serial_ = 0, manual_playback_ticket_ = 0;
    int64_t probe_owner_ = 0, next_probe_id_ = 0, last_level_emit_ms_ = 0, last_preview_upsert_ms_ = 0;
    int64_t last_preview_upsert_card_id_ = -1, active_tts_item_id_ = -1, last_other_card_id_ = 0, last_other_end_ms_ = 0;
    float smoothed_level_ = 0.0f, last_emitted_level_ = -1.0f;
    std::string last_other_speaker_id_;

    TranscriptAssembler assembler_{180};
    SpeakerClusterer clusterer_{6, 1.40f, 0.56f, 0.45f};
    std::optional<SessionClearSnapshot> undo_snapshot_;
    std::shared_ptr<LiveUtteranceState> active_utt_;
    std::deque<PendingFinalItem> segment_queue_;
    std::unordered_map<int64_t, TtsStreamState> tts_stream_states_;
    std::deque<TtsPlaybackItem> tts_queue_;
    std::deque<Utterance> deferred_mt_queue_;
    std::optional<HeldSentence> held_sentence_;
    ReplayTelemetry replay_tel_;
};

}  // namespace offline_ai
