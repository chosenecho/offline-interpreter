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
#include <vector>

#include "offline_ai/campp_engine.h"
#include "offline_ai/inference_scheduler.h"
#include "offline_ai/qwen3asr_engine.h"
#include "offline_ai/qwen3tts_engine.h"
#include "offline_ai/sentence_committer.h"
#include "offline_ai/speaker_clusterer.h"
#include "offline_ai/text_processing.h"
#include "offline_ai/transcript_assembler.h"
#include "offline_ai/translator_engine.h"
#include "offline_ai/vad_endpoint.h"

namespace offline_ai {

struct AudioRouteStatus {
    std::string built_in_mic_name;
    bool is_built_in_mic_available = false;
    bool is_mic_locked = false;
};

// Platform-agnostic audio input interface (OHAudio on HarmonyOS, Oboe on Android, mock in CTest).
class AudioInputAdapter {
public:
    virtual ~AudioInputAdapter() = default;
    virtual AudioRouteStatus query_route_info() = 0;
    virtual bool start_capture(std::function<void(const float* pcm, size_t n)> on_frame) = 0;
    virtual bool stop_capture() = 0;
    virtual void cancel_pending_capture() = 0;
    virtual bool record_clip(
        int duration_ms,
        std::function<void(float progress, float rms)> on_progress,
        std::vector<float>& out_pcm
    ) = 0;
};

// Platform-agnostic streaming audio output interface (OHAudio on HarmonyOS, Oboe on Android, mock in CTest).
class AudioOutputAdapter {
public:
    virtual ~AudioOutputAdapter() = default;
    // Returns positive stream token on success, 0 if rejected (e.g. manual playback active) or failed.
    virtual int64_t start_stream(int sample_rate_hz, float speed, bool manual) = 0;
    virtual void push_pcm_int16(int64_t token, const int16_t* pcm, size_t n_samples) = 0;
    virtual bool end_and_wait_drain(int64_t token) = 0;
    virtual void abort_all() = 0;
};

struct CoreModelConfig {
    std::string vad_onnx_path;
    std::string asr_encoder_onnx_path;
    std::string asr_encoder_omc_path;
    std::string asr_encoder_cache_dir;
    std::string asr_llm_gguf_path;
    std::string campp_omc_path;
    std::string campp_onnx_path;
    std::string campp_cache_dir;
    std::string translator_gguf_path;
    int asr_decode_threads = 4;
    int asr_prefill_threads = 4;
    int translator_decode_threads = 4;
    int translator_prefill_threads = 4;
    int translator_ctx_len = 768;
};

struct TtsModelConfig {
    std::string talker_gguf_path;
    std::string cp_gguf_path;
    std::string tables_bin_path;
    std::string decoder_onnx_path;
    std::string decoder_omc_path;
    std::string vocab_json_path;
    std::string merges_txt_path;
    int decode_threads = 3;
    int prefill_threads = 4;
    int decoder_threads = 4;
};

struct CoreEngineStatus {
    std::string segmenter_backend = "未初始化";
    std::string asr_backend = "未初始化";
    std::string speaker_backend = "未初始化";
    std::string translator_backend = "未初始化";
    std::string tts_backend = "未初始化";
    bool asr_ready = false;
    bool translator_ready = false;
    bool speaker_ready = false;
    bool tts_ready = false;
};

struct SessionConfig {
    std::string target_lang_code = "zh";
    std::string locked_source_lang = "auto";
    std::string hotwords_csv;
    std::string vad_preset_id = "BALANCED";
    std::string sensitivity_id = "STANDARD";
    float speech_speed_rate = 1.05f;
    std::string tts_speaker_key = "vivian";
    bool muted = false;
    bool voiceprint_enabled = true;
    bool multi_speaker_enabled = true;
    std::string thermal_tier = "NORMAL";  // "NORMAL" | "WARM" | "HOT"
    bool ui_preview_suppressed = false;
};

struct SessionEvent {
    std::string type;          // "subtitles" | "speakers" | "audioLevel" | "playingSubtitle" | "backpressure" | "notice" | "playbackModelPending" | "engineStatus"
    std::string payload_json;  // structured JSON or scalar text
};

using SessionEventCallback = std::function<void(const SessionEvent&)>;

struct EnrollResult {
    bool ok = false;
    std::string error_message;
    std::vector<std::vector<float>> anchors;
};

struct ReplayRunResult {
    bool ok = false;
    std::string error_message;
    std::string metrics_json;
    int turn_count = 0;
    int speaker_count = 0;
    int prompt_leak_count = 0;
    int64_t p50_latency_ms = 0;
    int64_t p90_latency_ms = 0;
    int64_t max_partial_gap_ms = 0;
    double avg_cached_tokens = 0.0;
    int64_t proc_cpu_ms = 0;
    int64_t rss_end_mb = 0;
};

// Unified cross-platform C++17 simultaneous-interpreter session state machine.
// Coordinates VAD -> Streaming Qwen3-ASR -> SentenceCommitter -> CAM++ & SpeakerClusterer ->
// RoutingPolicy -> TranscriptAssembler -> Lossless Hy-MT3 -> ClauseSplitter & Qwen3-TTS -> AudioOutputAdapter.
class CoreSession {
public:
    CoreSession(
        std::shared_ptr<AudioInputAdapter> audio_in = nullptr,
        std::shared_ptr<AudioOutputAdapter> audio_out = nullptr,
        InferenceScheduler* scheduler = nullptr
    );
    ~CoreSession();

    CoreSession(const CoreSession&) = delete;
    CoreSession& operator=(const CoreSession&) = delete;

    void set_event_callback(SessionEventCallback cb);

    // Engine lifecycle
    CoreEngineStatus init_core_models(const CoreModelConfig& cfg);
    CoreEngineStatus init_tts_model(const TtsModelConfig& cfg);
    CoreEngineStatus engine_status() const;
    void release_all();

    // Runtime configuration
    void update_config(const SessionConfig& cfg);
    void set_self_voiceprints(const std::vector<std::vector<float>>& anchors);
    void set_ui_preview_suppressed(bool suppressed);
    void set_thermal_tier(const std::string& tier);
    void handle_memory_pressure(bool severe);
    AudioRouteStatus query_route_info() const;

    // Session capture / playback controls
    bool start_mic(const std::string& session_id);
    bool set_paused(bool paused);
    bool stop();
    void cancel_pending_capture();
    void wait_for_inference_idle();

    // Direct PCM ingress (used by OHAudio capturer callback, ReplayDriver, and host tests)
    void push_audio(const float* pcm, size_t n_samples);
    void flush_held_now();

    // Playback controls
    bool replay_text(const std::string& text, const std::string& target_lang_code, int64_t record_id = -1);
    bool preview_voice(const std::string& speaker_key, const std::string& sample_lang, const std::string& sample_text);
    void cancel_playback();

    // 7s bilingual voiceprint enrollment directly via native AudioInputAdapter + CAM++
    EnrollResult enroll_self_voiceprint(
        int duration_ms,
        std::function<void(float progress, float rms)> on_progress
    );

    // Session state mutations
    bool rename_speaker(const std::string& speaker_id, const std::string& new_name);
    bool merge_speakers(const std::string& from_id, const std::string& into_id);
    void load_session_records(
        const std::vector<SubtitleCard>& records,
        const std::vector<SpeakerProfile>& speakers
    );
    std::string clear_subtitles_with_undo();  // returns undo token (non-empty if cleared)
    bool undo_clear_subtitles();
    void discard_undo_snapshot();

    // Direct queries
    std::vector<SubtitleCard> current_subtitles() const;
    std::vector<SpeakerProfile> current_speakers() const;
    std::string current_subtitles_json() const;
    std::string current_speakers_json() const;
    bool is_running() const;
    bool is_paused() const;

    // Built-in offline replay driver (reads .pcm/.wav, paces real-time 40ms frames, outputs schema v2 JSON)
    ReplayRunResult run_replay_file(
        const std::string& file_path,
        const std::string& file_name,
        const std::string& target_lang_code,
        bool real_time_pacing = true
    );

    // Serialization utilities (shared by N-API bridge and unit tests)
    static std::string serialize_subtitles_json(const std::vector<SubtitleCard>& subs);
    static std::string serialize_speakers_json(const std::vector<SpeakerProfile>& speakers);
    static std::string serialize_engine_status_json(const CoreEngineStatus& st);

private:
    struct SpeechSegment {
        int segment_id = 0;
        int64_t run_epoch = 0;
        int64_t capture_serial = 0;
        int64_t start_ms = 0;
        int64_t end_ms = 0;
        std::vector<float> samples;
        std::string cause = "silence";
        bool pause_tail = false;
    };

    struct LiveUtteranceState {
        int segment_id = 0;
        int64_t item_id = 0;
        std::string active_speaker_id;
        bool active_card_has_sentences = false;
        int64_t run_epoch = 0;
        int64_t capture_serial = 0;
        std::string locked_lang = "auto";
        std::string hotwords_csv;
        int hotword_revision = 0;
        int64_t native_stream_id = 0;
        bool ended = false;
        bool had_valley_split = false;
        std::vector<float> pending_pcm;
        size_t pending_carry_samples = 0;
        size_t stream_base_sample = 0;
        size_t pushed_samples = 0;
        std::vector<float> audio_pcm;
        SentenceCommitter committer{0};
        double last_commit_audio_sec = 0.0;
        std::string last_committed_sentence_text;
        int64_t last_step_end_wall_ms = 0;
        int steps_completed = 0;
        int64_t started_at_ms = 0;
    };

    struct PendingFinalItem {
        std::optional<SpeechSegment> segment;
        std::shared_ptr<LiveUtteranceState> live;
        bool split_done = false;
    };

    struct TtsStreamState {
        size_t dispatched_bytes = 0;
        bool model_deferred = false;
    };

    struct TtsPlaybackItem {
        int64_t run_epoch = 0;
        int64_t playback_serial = 0;
        int64_t item_id = -1;
        std::string text;
        std::string lang_code;
        int64_t enqueued_at_ms = 0;
    };

    struct ReplayTelemetry {
        bool active = false;
        int64_t origin_wall_ms = 0;
        int partial_step_count = 0;
        int skipped_busy_partial_count = 0;
        int64_t max_partial_gap_ms = 0;
        int64_t asr_encoder_ms_total = 0;
        int64_t asr_prefill_ms_total = 0;
        int64_t asr_decode_ms_total = 0;
        int64_t asr_lock_wait_ms_total = 0;
        int64_t asr_queue_wait_ms_total = 0;
        int64_t asr_cached_kv_sum = 0;
        int asr_cached_kv_count = 0;
        std::unordered_map<int64_t, int64_t> last_partial_wall_by_item;

        struct CommitRec {
            int64_t record_id = 0;
            int64_t utterance_id = 0;
            int segment_id = 0;
            std::string role;
            std::string speaker_id;
            std::string source_text;
            int64_t audio_start_ms = 0;
            int64_t audio_end_ms = 0;
            int64_t asr_ms = 0;
            int64_t speaker_ms = 0;
            std::string cause;
            int64_t wall_ms = 0;
        };
        struct TransRec {
            int64_t utterance_id = 0;
            int64_t record_id = 0;
            std::string translated_text;
            int64_t translate_ms = 0;
            int64_t prefill_ms = 0;
            int64_t decode_ms = 0;
            int64_t prompt_tokens = 0;
            int64_t cached_tokens = 0;
            int64_t gen_tokens = 0;
            bool echoed_prompt = false;
            int64_t wall_ms = 0;
        };
        std::vector<CommitRec> commits;
        std::vector<TransRec> translations;
    };

    static int64_t now_epoch_ms();
    bool is_thermal_warm_locked() const;
    bool is_thermal_hot_locked() const;
    bool owns_epoch_locked(int64_t epoch) const;
    void emit_event(const std::string& type, const std::string& payload);
    void emit_subtitles_snapshot();
    void emit_speakers_snapshot();
    void emit_engine_status();

    // Streaming utterance pipeline
    void handle_utterance_start_locked(int segment_id, int64_t epoch, int64_t capture, const std::vector<float>& pre_roll);
    void handle_utterance_audio_locked(int segment_id, const float* frame, size_t n);
    void handle_utterance_end_locked(int segment_id, std::optional<SpeechSegment> seg, bool had_valley_split);
    void enqueue_final_item_locked(PendingFinalItem item);

    size_t current_partial_hop_samples_locked(const LiveUtteranceState& live) const;
    int64_t current_busy_cooldown_ms_locked() const;

    void maybe_kick_live_partial();
    void kick_segments();
    void kick_mid_stream_probe(int seg_id, int64_t epoch, int64_t capture, int64_t win_ver, int64_t win_head, std::vector<float> probe_audio);

    void run_single_live_partial(std::shared_ptr<LiveUtteranceState> live);
    void maybe_soft_reset_stream(const std::shared_ptr<LiveUtteranceState>& live);
    void drain_segment_queue();
    void process_final_item(PendingFinalItem item);

    SpeakerAnalysis run_speaker_analysis(int segment_id, const float* pcm, size_t n);
    SpeakerExtractOut run_campp_extract(const float* pcm, size_t n);
    void dispatch_committed_sentence(
        const std::shared_ptr<LiveUtteranceState>& live,
        const CommittedSentence& cs,
        const std::vector<float>& audio_slice,
        const std::string& lang,
        LanguageBasis lang_basis,
        int64_t asr_ms,
        const std::string& remaining_tail,
        bool is_final_turn_end,
        const std::string& cause,
        const std::optional<SpeakerAnalysis>& precomputed_analysis = std::nullopt
    );

    // Translation lane
    void enqueue_translation(const Utterance& utt);
    void process_translation_utterance(const Utterance& utt);

    // TTS lane
    void on_translation_chunk_for_tts(const TranslationChunk& chunk, const std::string& lang_code, int64_t run_epoch);
    void kick_tts_playback();
    void drain_tts_queue();
    bool synthesize_and_play_clause(
        const std::string& text,
        const std::string& lang_code,
        const std::string& speaker_key,
        float speed,
        bool manual,
        int64_t expected_serial
    );

    // Audio / helper utils
    static LanguageBasis resolve_lang_basis(const std::string& lang, const std::string& locked_lang, bool from_model);
    static size_t find_lowest_energy_valley_sample(
        const std::vector<float>& pcm,
        size_t min_sample,
        size_t max_sample,
        size_t fallback_sample
    );
    std::string build_replay_metrics_json(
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
    ) const;

    std::shared_ptr<AudioInputAdapter> audio_in_;
    std::shared_ptr<AudioOutputAdapter> audio_out_;
    InferenceScheduler* scheduler_ = nullptr;

    mutable std::mutex event_mu_;
    SessionEventCallback event_cb_;

    // Engines (each engine manages its own internal thread safety)
    mutable std::mutex vad_mu_;
    VadEndpoint vad_;
    std::shared_ptr<Qwen3AsrEngine> asr_;
    std::shared_ptr<CamppEngine> campp_;
    std::shared_ptr<TranslatorEngine> translator_;
    std::shared_ptr<Qwen3TtsEngine> tts_;
    std::atomic<bool> tts_cancel_flag_{false};

    // Core session state
    mutable std::mutex state_mu_;
    std::condition_variable idle_cv_;

    SessionConfig config_;
    int hotword_revision_ = 0;
    std::string last_recognition_notice_;
    std::vector<std::vector<float>> self_anchors_;
    CoreEngineStatus engine_status_;

    bool running_ = false;
    bool paused_ = false;
    bool replay_mode_ = false;
    int64_t run_epoch_ = 0;
    int64_t capture_serial_ = 0;
    int64_t playback_serial_ = 0;
    int64_t manual_playback_ticket_ = 0;

    int segment_counter_ = 1;
    int active_streaming_seg_id_ = 0;
    int64_t probe_owner_ = 0;
    int64_t next_probe_id_ = 0;

    float smoothed_level_ = 0.0f;
    int64_t last_level_emit_ms_ = 0;

    TranscriptAssembler assembler_{180};
    SpeakerClusterer clusterer_{6, 1.40f, 0.56f, 0.45f};
    std::optional<SessionClearSnapshot> undo_snapshot_;

    std::shared_ptr<LiveUtteranceState> active_utt_;
    std::deque<PendingFinalItem> segment_queue_;

    bool live_partial_in_flight_ = false;
    bool processing_in_flight_ = false;
    int probe_in_flight_ = 0;
    int mt_in_flight_ = 0;
    bool tts_draining_ = false;
    int64_t active_tts_item_id_ = -1;

    std::unordered_map<int64_t, TtsStreamState> tts_stream_states_;
    std::deque<TtsPlaybackItem> tts_queue_;

    ReplayTelemetry replay_tel_;
};

}  // namespace offline_ai
