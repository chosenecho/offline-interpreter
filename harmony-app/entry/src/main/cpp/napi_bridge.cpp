#include <napi/native_api.h>

#include <algorithm>
#include <atomic>
#include <cmath>
#include <cstdint>
#include <cstring>
#include <functional>
#include <memory>
#include <mutex>
#include <string>
#include <unordered_map>
#include <utility>
#include <vector>

#include "offline_ai/core_session.h"
#include "offline_ai/inference_scheduler.h"
#include "ohos_audio_io.h"
#include "ohos_platform_hooks.h"

namespace {

using offline_ai::InferenceScheduler;

std::atomic<int64_t> g_next_handle{1000};

template <typename T>
class HandleRegistry {
public:
    int64_t insert(std::shared_ptr<T> ptr) {
        const int64_t id = g_next_handle.fetch_add(1);
        std::lock_guard<std::mutex> lk(mu_);
        map_[id] = std::move(ptr);
        return id;
    }
    std::shared_ptr<T> get(int64_t id) {
        std::lock_guard<std::mutex> lk(mu_);
        auto it = map_.find(id);
        return it == map_.end() ? nullptr : it->second;
    }
    void erase(int64_t id) { std::lock_guard<std::mutex> lk(mu_); map_.erase(id); }

private:
    std::mutex mu_;
    std::unordered_map<int64_t, std::shared_ptr<T>> map_;
};

struct CoreSessionBox {
    std::shared_ptr<offline_ai::CoreSession> session;
    std::mutex tsfn_mu;
    napi_threadsafe_function event_tsfn = nullptr;
    bool released = false;

    void close() {
        napi_threadsafe_function to_rel = nullptr;
        {
            std::lock_guard<std::mutex> lk(tsfn_mu);
            released = true;
            to_rel = event_tsfn;
            event_tsfn = nullptr;
        }
        if (session) { session->set_event_callback(nullptr); session->release_all(); }
        if (to_rel) napi_release_threadsafe_function(to_rel, napi_tsfn_abort);
    }
    ~CoreSessionBox() { close(); }
};

HandleRegistry<CoreSessionBox> g_sessions;

// --- Compact N-API marshaling helpers ---

napi_value js_undef(napi_env e) { napi_value u = nullptr; napi_get_undefined(e, &u); return u; }
napi_value js_bool(napi_env e, bool v) { napi_value b = nullptr; napi_get_boolean(e, v, &b); return b; }

std::string read_str(napi_env e, napi_value v) {
    size_t len = 0, copied = 0;
    if (napi_get_value_string_utf8(e, v, nullptr, 0, &len) != napi_ok) return "";
    std::string out(len, '\0');
    napi_get_value_string_utf8(e, v, out.data(), len + 1, &copied);
    out.resize(copied);
    return out;
}

void set_str(napi_env e, napi_value o, const char* k, const std::string& v) {
    napi_value nv = nullptr; napi_create_string_utf8(e, v.c_str(), v.size(), &nv); napi_set_named_property(e, o, k, nv);
}
void set_i64(napi_env e, napi_value o, const char* k, int64_t v) {
    napi_value nv = nullptr; napi_create_int64(e, v, &nv); napi_set_named_property(e, o, k, nv);
}
void set_f64(napi_env e, napi_value o, const char* k, double v) {
    napi_value nv = nullptr; napi_create_double(e, std::isfinite(v) ? v : 0.0, &nv); napi_set_named_property(e, o, k, nv);
}
void set_bool(napi_env e, napi_value o, const char* k, bool v) { napi_set_named_property(e, o, k, js_bool(e, v)); }

bool get_typed_prop(napi_env e, napi_value o, const char* k, napi_valuetype want, napi_value& out) {
    napi_valuetype t = napi_undefined;
    return napi_get_named_property(e, o, k, &out) == napi_ok && out && napi_typeof(e, out, &t) == napi_ok && t == want;
}
std::string prop_str(napi_env e, napi_value o, const char* k, const std::string& def = "") {
    napi_value v = nullptr; return get_typed_prop(e, o, k, napi_string, v) ? read_str(e, v) : def;
}
int32_t prop_i32(napi_env e, napi_value o, const char* k, int32_t def = 0) {
    napi_value v = nullptr; int32_t out = def;
    if (get_typed_prop(e, o, k, napi_number, v)) napi_get_value_int32(e, v, &out);
    return out;
}
int64_t prop_i64(napi_env e, napi_value o, const char* k, int64_t def = 0) {
    napi_value v = nullptr; int64_t out = def;
    if (get_typed_prop(e, o, k, napi_number, v)) napi_get_value_int64(e, v, &out);
    return out;
}
double prop_f64(napi_env e, napi_value o, const char* k, double def = 0.0) {
    napi_value v = nullptr; double out = def;
    if (get_typed_prop(e, o, k, napi_number, v)) napi_get_value_double(e, v, &out);
    return out;
}
bool prop_bool(napi_env e, napi_value o, const char* k, bool def = false) {
    napi_value v = nullptr; bool out = def;
    if (get_typed_prop(e, o, k, napi_boolean, v)) napi_get_value_bool(e, v, &out);
    return out;
}

// OpenHarmony arkui_napi quirk: napi_get_typedarray_info's length may report byte_length instead of element count.
template <typename ElemT>
bool read_typedarray(napi_env e, napi_value val, napi_typedarray_type expected, std::vector<ElemT>& out) {
    napi_typedarray_type type;
    size_t raw_len = 0, byte_off = 0;
    void* raw = nullptr;
    napi_value ab = nullptr;
    if (napi_get_typedarray_info(e, val, &type, &raw_len, &raw, &ab, &byte_off) != napi_ok || type != expected || !raw || raw_len == 0) {
        return false;
    }
    size_t elem_count = raw_len;
    napi_value lp = nullptr;
    uint32_t js_len = 0;
    if (napi_get_named_property(e, val, "length", &lp) == napi_ok && lp && napi_get_value_uint32(e, lp, &js_len) == napi_ok) {
        elem_count = js_len;
    }
    void* ab_data = nullptr;
    size_t ab_bytes = 0;
    if (ab && napi_get_arraybuffer_info(e, ab, &ab_data, &ab_bytes) == napi_ok && ab_bytes > byte_off) {
        elem_count = std::min(elem_count, (ab_bytes - byte_off) / sizeof(ElemT));
    }
    if (elem_count == 0) return false;
    out.assign(static_cast<const ElemT*>(raw), static_cast<const ElemT*>(raw) + elem_count);
    return true;
}

napi_value make_f32_array(napi_env e, const std::vector<float>& vec) {
    napi_value ab = nullptr, arr = nullptr;
    void* data = nullptr;
    const size_t bytes = vec.size() * sizeof(float);
    napi_create_arraybuffer(e, bytes, &data, &ab);
    if (bytes > 0 && data) std::memcpy(data, vec.data(), bytes);
    napi_create_typedarray(e, napi_float32_array, vec.size(), ab, 0, &arr);
    return arr;
}

napi_threadsafe_function make_tsfn(napi_env e, napi_value fn, const char* name, napi_threadsafe_function_call_js cb) {
    napi_valuetype vt = napi_undefined;
    if (!fn || napi_typeof(e, fn, &vt) != napi_ok || vt != napi_function) return nullptr;
    napi_value rn = nullptr;
    napi_create_string_utf8(e, name, NAPI_AUTO_LENGTH, &rn);
    napi_threadsafe_function tsfn = nullptr;
    napi_create_threadsafe_function(e, fn, nullptr, rn, 0, 1, nullptr, nullptr, nullptr, cb, &tsfn);
    return tsfn;
}

int64_t read_handle(napi_env e, napi_callback_info info, size_t max_argc, napi_value* args, size_t& argc) {
    argc = max_argc;
    napi_get_cb_info(e, info, &argc, args, nullptr, nullptr);
    int64_t h = 0;
    if (argc >= 1 && args[0]) napi_get_value_int64(e, args[0], &h);
    return h;
}

template <typename R>
struct ScheduledJob {
    napi_deferred deferred = nullptr;
    napi_threadsafe_function resolve_tsfn = nullptr, aux_tsfn = nullptr;
    std::function<R(const InferenceScheduler::TaskContext&, napi_threadsafe_function)> run;
    std::function<napi_value(napi_env, const R&)> to_js;
    R result;
};

template <typename R>
void resolve_scheduled_cb(napi_env e, napi_value, void*, void* data) {
    auto* job = static_cast<ScheduledJob<R>*>(data);
    if (job) {
        if (e && job->deferred) napi_resolve_deferred(e, job->deferred, job->to_js(e, job->result));
        delete job;
    }
}

template <typename R>
napi_value submit_scheduled(
    napi_env e, InferenceScheduler::Lane lane, InferenceScheduler::Priority prio, const char* name,
    napi_threadsafe_function aux_tsfn,
    std::function<R(const InferenceScheduler::TaskContext&, napi_threadsafe_function)> run,
    std::function<napi_value(napi_env, const R&)> to_js, const std::string& replace_key = ""
) {
    auto* job = new ScheduledJob<R>{nullptr, nullptr, aux_tsfn, std::move(run), std::move(to_js), {}};
    napi_value promise = nullptr, rname = nullptr;
    napi_create_promise(e, &job->deferred, &promise);
    napi_create_string_utf8(e, name, NAPI_AUTO_LENGTH, &rname);
    napi_create_threadsafe_function(e, nullptr, nullptr, rname, 0, 1, nullptr, nullptr, nullptr, resolve_scheduled_cb<R>, &job->resolve_tsfn);
    InferenceScheduler::instance().submit(lane, prio, name, [job](const InferenceScheduler::TaskContext& ctx) {
        job->result = job->run(ctx, job->aux_tsfn);
        if (job->aux_tsfn) { napi_release_threadsafe_function(job->aux_tsfn, napi_tsfn_release); job->aux_tsfn = nullptr; }
        napi_threadsafe_function r = job->resolve_tsfn;
        job->resolve_tsfn = nullptr;
        if (r) { napi_call_threadsafe_function(r, job, napi_tsfn_blocking); napi_release_threadsafe_function(r, napi_tsfn_release); }
        else delete job;
    }, replace_key);
    return promise;
}

napi_value make_engine_status_js(napi_env e, const offline_ai::CoreEngineStatus& st) {
    napi_value o = nullptr; napi_create_object(e, &o);
    set_str(e, o, "segmenterBackend", st.segmenter_backend); set_str(e, o, "asrBackend", st.asr_backend);
    set_str(e, o, "speakerBackend", st.speaker_backend);     set_str(e, o, "translatorBackend", st.translator_backend);
    set_str(e, o, "ttsBackend", st.tts_backend);
    set_bool(e, o, "vadReady", st.vad_ready);               set_bool(e, o, "asrReady", st.asr_ready);
    set_bool(e, o, "translatorReady", st.translator_ready); set_bool(e, o, "speakerReady", st.speaker_ready);
    set_bool(e, o, "ttsReady", st.tts_ready);
    return o;
}

void call_js_session_event_cb(napi_env e, napi_value js_cb, void*, void* data) {
    auto* ev = static_cast<offline_ai::SessionEvent*>(data);
    if (e && js_cb && ev) {
        napi_value argv[2], ret = nullptr;
        napi_create_string_utf8(e, ev->type.c_str(), ev->type.size(), &argv[0]);
        napi_create_string_utf8(e, ev->payload_json.c_str(), ev->payload_json.size(), &argv[1]);
        napi_call_function(e, js_undef(e), js_cb, 2, argv, &ret);
    }
    delete ev;
}

struct EnrollProgressPayload { float progress = 0.0f, rms = 0.0f; };
void call_js_enroll_progress_cb(napi_env e, napi_value js_cb, void*, void* data) {
    auto* p = static_cast<EnrollProgressPayload*>(data);
    if (e && js_cb && p) {
        napi_value argv[2], ret = nullptr;
        napi_create_double(e, p->progress, &argv[0]);
        napi_create_double(e, p->rms, &argv[1]);
        napi_call_function(e, js_undef(e), js_cb, 2, argv, &ret);
    }
    delete p;
}

// --- CoreSession N-API Exports ---

napi_value CoreSessionCreate(napi_env e, napi_callback_info info) {
    size_t argc = 1; napi_value args[1] = {nullptr};
    napi_get_cb_info(e, info, &argc, args, nullptr, nullptr);
    auto box = std::make_shared<CoreSessionBox>();
    box->session = std::make_shared<offline_ai::CoreSession>(
        std::make_shared<ohos_audio::OhosAudioInputAdapter>(),
        std::make_shared<ohos_audio::OhosAudioOutputAdapter>(),
        &InferenceScheduler::instance());
    if (argc >= 1) box->event_tsfn = make_tsfn(e, args[0], "CoreSessionEvent", call_js_session_event_cb);
    std::weak_ptr<CoreSessionBox> weak = box;
    box->session->set_event_callback([weak](const offline_ai::SessionEvent& ev) {
        auto locked = weak.lock();
        if (!locked) return;
        std::lock_guard<std::mutex> lk(locked->tsfn_mu);
        if (locked->released || !locked->event_tsfn) return;
        auto* cp = new offline_ai::SessionEvent(ev);
        if (napi_call_threadsafe_function(locked->event_tsfn, cp, napi_tsfn_nonblocking) != napi_ok) delete cp;
    });
    napi_value out = nullptr;
    napi_create_int64(e, g_sessions.insert(std::move(box)), &out);
    return out;
}

napi_value CoreSessionInitCoreAsync(napi_env e, napi_callback_info info) {
    napi_value a[2] = {nullptr}; size_t n = 0;
    auto box = g_sessions.get(read_handle(e, info, 2, a, n));
    offline_ai::CoreModelConfig c;
    if (n >= 2 && a[1]) {
        c.vad_onnx_path = prop_str(e, a[1], "vadOnnxPath");
        c.asr_encoder_onnx_path = prop_str(e, a[1], "asrEncoderOnnxPath");
        c.asr_encoder_omc_path = prop_str(e, a[1], "asrEncoderOmcPath");
        c.asr_encoder_cache_dir = prop_str(e, a[1], "asrEncoderCacheDir");
        c.asr_llm_gguf_path = prop_str(e, a[1], "asrLlmGgufPath");
        c.campp_omc_path = prop_str(e, a[1], "camppOmcPath");
        c.campp_onnx_path = prop_str(e, a[1], "camppOnnxPath");
        c.campp_cache_dir = prop_str(e, a[1], "camppCacheDir");
        c.translator_gguf_path = prop_str(e, a[1], "translatorGgufPath");
        c.asr_decode_threads = prop_i32(e, a[1], "asrDecodeThreads", 4);
        c.asr_prefill_threads = prop_i32(e, a[1], "asrPrefillThreads", 4);
        c.translator_decode_threads = prop_i32(e, a[1], "translatorDecodeThreads", 4);
        c.translator_prefill_threads = prop_i32(e, a[1], "translatorPrefillThreads", 4);
        c.translator_ctx_len = prop_i32(e, a[1], "translatorCtxLen", 512);
    }
    return submit_scheduled<offline_ai::CoreEngineStatus>(e, InferenceScheduler::Lane::Io, InferenceScheduler::Priority::Normal,
        "CoreInitModels", nullptr,
        [box, c](const InferenceScheduler::TaskContext&, napi_threadsafe_function) {
            return (box && box->session) ? box->session->init_core_models(c) : offline_ai::CoreEngineStatus{};
        }, make_engine_status_js);
}

napi_value CoreSessionInitTtsAsync(napi_env e, napi_callback_info info) {
    napi_value a[2] = {nullptr}; size_t n = 0;
    auto box = g_sessions.get(read_handle(e, info, 2, a, n));
    offline_ai::TtsModelConfig c;
    if (n >= 2 && a[1]) {
        c.kokoro_onnx_path = prop_str(e, a[1], "kokoroOnnxPath");
        c.kokoro_voices_path = prop_str(e, a[1], "kokoroVoicesPath");
        c.kokoro_tokens_path = prop_str(e, a[1], "kokoroTokensPath");
        c.kokoro_lexicon_zh_path = prop_str(e, a[1], "kokoroLexiconZhPath");
        c.kokoro_lexicon_en_path = prop_str(e, a[1], "kokoroLexiconEnPath");
        c.kokoro_threads = prop_i32(e, a[1], "kokoroThreads", 4);
    }
    return submit_scheduled<offline_ai::CoreEngineStatus>(e, InferenceScheduler::Lane::Tts, InferenceScheduler::Priority::Normal,
        "CoreInitTts", nullptr,
        [box, c](const InferenceScheduler::TaskContext&, napi_threadsafe_function) {
            return (box && box->session) ? box->session->init_tts_model(c) : offline_ai::CoreEngineStatus{};
        }, make_engine_status_js);
}

napi_value CoreSessionUpdateConfig(napi_env e, napi_callback_info info) {
    napi_value a[2] = {nullptr}; size_t n = 0;
    if (auto box = g_sessions.get(read_handle(e, info, 2, a, n)); box && box->session && n >= 2 && a[1]) {
        offline_ai::SessionConfig c;
        c.target_lang_code = prop_str(e, a[1], "targetLangCode", "zh");
        c.locked_source_lang = prop_str(e, a[1], "lockedSourceLang", "auto");
        c.hotwords_csv = prop_str(e, a[1], "hotwordsCsv", "");
        c.vad_preset_id = prop_str(e, a[1], "vadPresetId", "BALANCED");
        c.sensitivity_id = prop_str(e, a[1], "sensitivityId", "STANDARD");
        c.speech_speed_rate = static_cast<float>(prop_f64(e, a[1], "speechSpeedRate", 1.05));
        c.tts_speaker_key = prop_str(e, a[1], "ttsSpeakerKey", "zf_001");
        c.muted = prop_bool(e, a[1], "muted", false);
        c.voiceprint_enabled = prop_bool(e, a[1], "voiceprintEnabled", true);
        c.multi_speaker_enabled = prop_bool(e, a[1], "multiSpeakerEnabled", true);
        c.thermal_tier = prop_str(e, a[1], "thermalTier", "NORMAL");
        c.ui_preview_suppressed = prop_bool(e, a[1], "uiPreviewSuppressed", false);
        box->session->update_config(c);
    }
    return js_undef(e);
}

napi_value CoreSessionSetSelfVoiceprints(napi_env e, napi_callback_info info) {
    napi_value a[2] = {nullptr}; size_t n = 0;
    if (auto box = g_sessions.get(read_handle(e, info, 2, a, n)); box && box->session && n >= 2 && a[1]) {
        std::vector<std::vector<float>> anchors;
        bool is_arr = false;
        if (napi_is_array(e, a[1], &is_arr) == napi_ok && is_arr) {
            uint32_t len = 0; napi_get_array_length(e, a[1], &len);
            for (uint32_t i = 0; i < len; ++i) {
                napi_value el = nullptr; std::vector<float> v;
                if (napi_get_element(e, a[1], i, &el) == napi_ok && el && read_typedarray<float>(e, el, napi_float32_array, v)) {
                    anchors.push_back(std::move(v));
                }
            }
        }
        box->session->set_self_voiceprints(anchors);
    }
    return js_undef(e);
}

napi_value CoreSessionSetUiPreviewSuppressed(napi_env e, napi_callback_info info) {
    napi_value a[2] = {nullptr}; size_t n = 0; bool v = false;
    auto box = g_sessions.get(read_handle(e, info, 2, a, n));
    if (n >= 2) napi_get_value_bool(e, a[1], &v);
    if (box && box->session) box->session->set_ui_preview_suppressed(v);
    return js_undef(e);
}

napi_value CoreSessionSetThermalTier(napi_env e, napi_callback_info info) {
    napi_value a[2] = {nullptr}; size_t n = 0;
    auto box = g_sessions.get(read_handle(e, info, 2, a, n));
    if (box && box->session) box->session->set_thermal_tier(n >= 2 ? read_str(e, a[1]) : "NORMAL");
    return js_undef(e);
}

napi_value CoreSessionHandleMemoryPressure(napi_env e, napi_callback_info info) {
    napi_value a[2] = {nullptr}; size_t n = 0; bool sev = false;
    auto box = g_sessions.get(read_handle(e, info, 2, a, n));
    if (n >= 2) napi_get_value_bool(e, a[1], &sev);
    if (box && box->session) box->session->handle_memory_pressure(sev);
    return js_undef(e);
}

napi_value CoreSessionUnloadModelsAsync(napi_env e, napi_callback_info info) {
    napi_value a[1] = {nullptr}; size_t n = 0;
    auto box = g_sessions.get(read_handle(e, info, 1, a, n));
    return submit_scheduled<bool>(e, InferenceScheduler::Lane::Io, InferenceScheduler::Priority::Low, "CoreUnloadModels", nullptr,
        [box](const InferenceScheduler::TaskContext&, napi_threadsafe_function) { return box && box->session && box->session->unload_models_if_idle(); },
        js_bool);
}

napi_value CoreSessionQueryRouteInfo(napi_env e, napi_callback_info info) {
    napi_value a[1] = {nullptr}, o = nullptr; size_t n = 0;
    auto box = g_sessions.get(read_handle(e, info, 1, a, n));
    const auto r = (box && box->session) ? box->session->query_route_info() : offline_ai::AudioRouteStatus{};
    napi_create_object(e, &o);
    set_str(e, o, "builtInMicName", r.built_in_mic_name);
    set_bool(e, o, "isBuiltInMicAvailable", r.is_built_in_mic_available);
    set_bool(e, o, "isMicLocked", r.is_mic_locked);
    return o;
}

napi_value CoreSessionStartMicAsync(napi_env e, napi_callback_info info) {
    napi_value a[2] = {nullptr}; size_t n = 0;
    auto box = g_sessions.get(read_handle(e, info, 2, a, n));
    const std::string sid = n >= 2 ? read_str(e, a[1]) : "";
    const uint64_t gen = (box && box->session) ? box->session->capture_intent_gen() : 0;
    return submit_scheduled<bool>(e, InferenceScheduler::Lane::Control, InferenceScheduler::Priority::High, "CoreStartMic", nullptr,
        [box, sid, gen](const InferenceScheduler::TaskContext& ctx, napi_threadsafe_function) {
            return !ctx.cancelled && box && box->session && box->session->start_mic_with_intent(sid, gen);
        }, js_bool);
}

napi_value CoreSessionSetPausedAsync(napi_env e, napi_callback_info info) {
    napi_value a[2] = {nullptr}; size_t n = 0; bool paused = false;
    auto box = g_sessions.get(read_handle(e, info, 2, a, n));
    if (n >= 2) napi_get_value_bool(e, a[1], &paused);
    return submit_scheduled<bool>(e, InferenceScheduler::Lane::Control, InferenceScheduler::Priority::High, "CoreSetPaused", nullptr,
        [box, paused](const InferenceScheduler::TaskContext& ctx, napi_threadsafe_function) {
            return !ctx.cancelled && box && box->session && box->session->set_paused(paused);
        }, js_bool);
}

napi_value CoreSessionStopAsync(napi_env e, napi_callback_info info) {
    napi_value a[1] = {nullptr}; size_t n = 0;
    auto box = g_sessions.get(read_handle(e, info, 1, a, n));
    return submit_scheduled<bool>(e, InferenceScheduler::Lane::Control, InferenceScheduler::Priority::Critical, "CoreStopMic", nullptr,
        [box](const InferenceScheduler::TaskContext& ctx, napi_threadsafe_function) {
            return !ctx.cancelled && ((box && box->session) ? box->session->stop() : true);
        }, js_bool);
}

napi_value CoreSessionCancelPendingCapture(napi_env e, napi_callback_info info) {
    napi_value a[1] = {nullptr}; size_t n = 0;
    if (auto box = g_sessions.get(read_handle(e, info, 1, a, n)); box && box->session) box->session->cancel_pending_capture();
    return js_undef(e);
}

napi_value CoreSessionWaitIdleAsync(napi_env e, napi_callback_info info) {
    napi_value a[1] = {nullptr}; size_t n = 0;
    auto box = g_sessions.get(read_handle(e, info, 1, a, n));
    return submit_scheduled<bool>(e, InferenceScheduler::Lane::Io, InferenceScheduler::Priority::Normal, "CoreWaitIdle", nullptr,
        [box](const InferenceScheduler::TaskContext&, napi_threadsafe_function) { if (box && box->session) box->session->wait_for_inference_idle(); return true; },
        [](napi_env env, const bool&) { return js_undef(env); });
}

napi_value CoreSessionReplayTextAsync(napi_env e, napi_callback_info info) {
    napi_value a[4] = {nullptr}; size_t n = 0;
    const int64_t h = read_handle(e, info, 4, a, n);
    const std::string text = n >= 2 ? read_str(e, a[1]) : "", lang = n >= 3 ? read_str(e, a[2]) : "zh";
    int64_t rid = -1; if (n >= 4) napi_get_value_int64(e, a[3], &rid);
    auto box = g_sessions.get(h);
    if (box && box->session) box->session->cancel_playback();
    return submit_scheduled<bool>(e, InferenceScheduler::Lane::Tts, InferenceScheduler::Priority::High, "CoreReplayText", nullptr,
        [box, text, lang, rid](const InferenceScheduler::TaskContext& ctx, napi_threadsafe_function) {
            return !ctx.cancelled && box && box->session && box->session->replay_text(text, lang, rid);
        }, js_bool, "manual_tts_" + std::to_string(h));
}

napi_value CoreSessionPreviewVoiceAsync(napi_env e, napi_callback_info info) {
    napi_value a[4] = {nullptr}; size_t n = 0;
    const int64_t h = read_handle(e, info, 4, a, n);
    const std::string spk = n >= 2 ? read_str(e, a[1]) : "", lang = n >= 3 ? read_str(e, a[2]) : "", txt = n >= 4 ? read_str(e, a[3]) : "";
    auto box = g_sessions.get(h);
    if (box && box->session) box->session->cancel_playback();
    return submit_scheduled<bool>(e, InferenceScheduler::Lane::Tts, InferenceScheduler::Priority::High, "CorePreviewVoice", nullptr,
        [box, spk, lang, txt](const InferenceScheduler::TaskContext& ctx, napi_threadsafe_function) {
            return !ctx.cancelled && box && box->session && box->session->preview_voice(spk, lang, txt);
        }, js_bool, "manual_tts_" + std::to_string(h));
}

napi_value CoreSessionCancelPlayback(napi_env e, napi_callback_info info) {
    napi_value a[1] = {nullptr}; size_t n = 0;
    const int64_t h = read_handle(e, info, 1, a, n);
    if (h > 0) InferenceScheduler::instance().cancel_queued(InferenceScheduler::Lane::Tts, "manual_tts_" + std::to_string(h));
    if (auto box = g_sessions.get(h); box && box->session) box->session->cancel_playback();
    return js_undef(e);
}

napi_value CoreSessionEnrollVoiceprintAsync(napi_env e, napi_callback_info info) {
    napi_value a[3] = {nullptr}; size_t n = 0; int32_t dur = 7000;
    auto box = g_sessions.get(read_handle(e, info, 3, a, n));
    if (n >= 2) napi_get_value_int32(e, a[1], &dur);
    auto prog_tsfn = n >= 3 ? make_tsfn(e, a[2], "CoreEnrollProgress", call_js_enroll_progress_cb) : nullptr;
    return submit_scheduled<offline_ai::EnrollResult>(e, InferenceScheduler::Lane::Io, InferenceScheduler::Priority::High,
        "CoreEnrollVp", prog_tsfn,
        [box, dur](const InferenceScheduler::TaskContext&, napi_threadsafe_function tsfn) -> offline_ai::EnrollResult {
            if (!box || !box->session) return {false, "会话未初始化", {}};
            return box->session->enroll_self_voiceprint(dur, [tsfn](float p, float rms) {
                if (!tsfn) return;
                auto* pl = new EnrollProgressPayload{p, rms};
                if (napi_call_threadsafe_function(tsfn, pl, napi_tsfn_nonblocking) != napi_ok) delete pl;
            });
        },
        [](napi_env env, const offline_ai::EnrollResult& r) {
            napi_value o = nullptr, arr = nullptr;
            napi_create_object(env, &o); set_bool(env, o, "ok", r.ok); set_str(env, o, "errorMessage", r.error_message);
            napi_create_array_with_length(env, r.anchors.size(), &arr);
            for (size_t i = 0; i < r.anchors.size(); ++i) napi_set_element(env, arr, static_cast<uint32_t>(i), make_f32_array(env, r.anchors[i]));
            napi_set_named_property(env, o, "anchors", arr);
            return o;
        });
}

napi_value CoreSessionRenameSpeaker(napi_env e, napi_callback_info info) {
    napi_value a[3] = {nullptr}; size_t n = 0;
    auto box = g_sessions.get(read_handle(e, info, 3, a, n));
    return js_bool(e, box && box->session && box->session->rename_speaker(n >= 2 ? read_str(e, a[1]) : "", n >= 3 ? read_str(e, a[2]) : ""));
}

napi_value CoreSessionMergeSpeakers(napi_env e, napi_callback_info info) {
    napi_value a[3] = {nullptr}; size_t n = 0;
    auto box = g_sessions.get(read_handle(e, info, 3, a, n));
    return js_bool(e, box && box->session && box->session->merge_speakers(n >= 2 ? read_str(e, a[1]) : "", n >= 3 ? read_str(e, a[2]) : ""));
}

napi_value CoreSessionLoadRecords(napi_env e, napi_callback_info info) {
    napi_value a[3] = {nullptr}; size_t n = 0;
    auto box = g_sessions.get(read_handle(e, info, 3, a, n));
    if (!box || !box->session) return js_undef(e);
    std::vector<offline_ai::SubtitleCard> records;
    bool is_arr = false;
    if (n >= 2 && a[1] && napi_is_array(e, a[1], &is_arr) == napi_ok && is_arr) {
        uint32_t len = 0; napi_get_array_length(e, a[1], &len);
        for (uint32_t i = 0; i < len; ++i) {
            napi_value it = nullptr;
            if (napi_get_element(e, a[1], i, &it) != napi_ok || !it) continue;
            offline_ai::SubtitleCard c;
            c.id = prop_i64(e, it, "id", static_cast<int64_t>(i) + 1);
            c.role = prop_str(e, it, "role", "OTHER") == "SELF" ? offline_ai::SpeakerRole::Self : offline_ai::SpeakerRole::Other;
            c.detected_lang = prop_str(e, it, "detectedLang", "und");
            c.original_text = prop_str(e, it, "originalText");
            napi_value tr = nullptr;
            if (get_typed_prop(e, it, "translatedText", napi_string, tr)) c.translated_text = read_str(e, tr);
            c.speaker_id = prop_str(e, it, "speakerId");
            c.timestamp_ms = prop_i64(e, it, "timestampMs", 0);
            napi_value sv_arr = nullptr; bool s_arr = false;
            if (napi_get_named_property(e, it, "sentences", &sv_arr) == napi_ok && sv_arr &&
                napi_is_array(e, sv_arr, &s_arr) == napi_ok && s_arr) {
                uint32_t sl = 0; napi_get_array_length(e, sv_arr, &sl);
                for (uint32_t j = 0; j < sl; ++j) {
                    napi_value sv = nullptr;
                    if (napi_get_element(e, sv_arr, j, &sv) != napi_ok || !sv) continue;
                    c.sentences.push_back({prop_i32(e, sv, "idx", static_cast<int>(j)), prop_str(e, sv, "source"),
                        prop_str(e, sv, "translation"), prop_str(e, sv, "state", "done"), prop_str(e, sv, "speakerId"),
                        prop_f64(e, sv, "startSec", 0.0), prop_f64(e, sv, "endSec", 0.0), prop_i64(e, sv, "utteranceId", 0)});
                }
            }
            records.push_back(std::move(c));
        }
    }
    std::vector<offline_ai::SpeakerProfile> speakers;
    if (n >= 3 && a[2] && napi_is_array(e, a[2], &is_arr) == napi_ok && is_arr) {
        uint32_t len = 0; napi_get_array_length(e, a[2], &len);
        for (uint32_t i = 0; i < len; ++i) {
            napi_value it = nullptr;
            if (napi_get_element(e, a[2], i, &it) != napi_ok || !it) continue;
            offline_ai::SpeakerProfile p{prop_str(e, it, "id"), prop_str(e, it, "defaultLabel"),
                prop_str(e, it, "customName"), prop_i32(e, it, "colorIndex", 0), prop_i32(e, it, "sampleCount", 0)};
            if (!p.id.empty()) speakers.push_back(std::move(p));
        }
    }
    box->session->load_session_records(records, speakers);
    return js_undef(e);
}

napi_value CoreSessionClearWithUndo(napi_env e, napi_callback_info info) {
    napi_value a[1] = {nullptr}; size_t n = 0;
    auto box = g_sessions.get(read_handle(e, info, 1, a, n));
    return js_bool(e, box && box->session && !box->session->clear_subtitles_with_undo().empty());
}

napi_value CoreSessionUndoClear(napi_env e, napi_callback_info info) {
    napi_value a[1] = {nullptr}; size_t n = 0;
    auto box = g_sessions.get(read_handle(e, info, 1, a, n));
    return js_bool(e, box && box->session && box->session->undo_clear_subtitles());
}

napi_value CoreSessionDiscardUndo(napi_env e, napi_callback_info info) {
    napi_value a[1] = {nullptr}; size_t n = 0;
    if (auto box = g_sessions.get(read_handle(e, info, 1, a, n)); box && box->session) box->session->discard_undo_snapshot();
    return js_undef(e);
}

napi_value CoreSessionRunReplayAsync(napi_env e, napi_callback_info info) {
    napi_value a[6] = {nullptr}; size_t n = 0;
    auto box = g_sessions.get(read_handle(e, info, 6, a, n));
    const std::string fp = n >= 2 ? read_str(e, a[1]) : "", fn = n >= 3 ? read_str(e, a[2]) : "", tl = n >= 4 ? read_str(e, a[3]) : "zh";
    bool rt = true, tts = false;
    if (n >= 5) napi_get_value_bool(e, a[4], &rt);
    if (n >= 6) napi_get_value_bool(e, a[5], &tts);
    return submit_scheduled<offline_ai::ReplayRunResult>(e, InferenceScheduler::Lane::Io, InferenceScheduler::Priority::Normal,
        "CoreRunReplay", nullptr,
        [box, fp, fn, tl, rt, tts](const InferenceScheduler::TaskContext&, napi_threadsafe_function) -> offline_ai::ReplayRunResult {
            if (!box || !box->session) { offline_ai::ReplayRunResult r; r.error_message = "CoreSession handle invalid"; return r; }
            return box->session->run_replay_file(fp, fn, tl, rt, tts);
        },
        [](napi_env env, const offline_ai::ReplayRunResult& r) {
            napi_value o = nullptr; napi_create_object(env, &o);
            set_bool(env, o, "ok", r.ok); set_str(env, o, "errorMessage", r.error_message); set_str(env, o, "metricsJson", r.metrics_json);
            set_i64(env, o, "turnCount", r.turn_count); set_i64(env, o, "speakerCount", r.speaker_count);
            set_i64(env, o, "promptLeakCount", r.prompt_leak_count); set_i64(env, o, "p50LatencyMs", r.p50_latency_ms);
            set_i64(env, o, "p90LatencyMs", r.p90_latency_ms); set_i64(env, o, "maxPartialGapMs", r.max_partial_gap_ms);
            set_f64(env, o, "avgCachedTokens", r.avg_cached_tokens); set_i64(env, o, "procCpuMs", r.proc_cpu_ms);
            set_i64(env, o, "rssEndMb", r.rss_end_mb);
            return o;
        });
}

napi_value CoreSessionRelease(napi_env e, napi_callback_info info) {
    napi_value a[1] = {nullptr}; size_t n = 0;
    const int64_t id = read_handle(e, info, 1, a, n);
    if (id > 0) { if (auto box = g_sessions.get(id)) box->close(); g_sessions.erase(id); }
    return js_undef(e);
}

#define NAPI_FN(name, fn) {name, nullptr, fn, nullptr, nullptr, nullptr, napi_default, nullptr}

napi_value InitModule(napi_env env, napi_value exports) {
    offline_ai::register_ohos_platform_hooks();
    napi_property_descriptor desc[] = {
        NAPI_FN("coreSessionCreate", CoreSessionCreate),
        NAPI_FN("coreSessionInitCoreAsync", CoreSessionInitCoreAsync),
        NAPI_FN("coreSessionInitTtsAsync", CoreSessionInitTtsAsync),
        NAPI_FN("coreSessionUpdateConfig", CoreSessionUpdateConfig),
        NAPI_FN("coreSessionSetSelfVoiceprints", CoreSessionSetSelfVoiceprints),
        NAPI_FN("coreSessionSetUiPreviewSuppressed", CoreSessionSetUiPreviewSuppressed),
        NAPI_FN("coreSessionSetThermalTier", CoreSessionSetThermalTier),
        NAPI_FN("coreSessionHandleMemoryPressure", CoreSessionHandleMemoryPressure),
        NAPI_FN("coreSessionUnloadModelsAsync", CoreSessionUnloadModelsAsync),
        NAPI_FN("coreSessionQueryRouteInfo", CoreSessionQueryRouteInfo),
        NAPI_FN("coreSessionStartMicAsync", CoreSessionStartMicAsync),
        NAPI_FN("coreSessionSetPausedAsync", CoreSessionSetPausedAsync),
        NAPI_FN("coreSessionStopAsync", CoreSessionStopAsync),
        NAPI_FN("coreSessionCancelPendingCapture", CoreSessionCancelPendingCapture),
        NAPI_FN("coreSessionWaitIdleAsync", CoreSessionWaitIdleAsync),
        NAPI_FN("coreSessionReplayTextAsync", CoreSessionReplayTextAsync),
        NAPI_FN("coreSessionPreviewVoiceAsync", CoreSessionPreviewVoiceAsync),
        NAPI_FN("coreSessionCancelPlayback", CoreSessionCancelPlayback),
        NAPI_FN("coreSessionEnrollVoiceprintAsync", CoreSessionEnrollVoiceprintAsync),
        NAPI_FN("coreSessionRenameSpeaker", CoreSessionRenameSpeaker),
        NAPI_FN("coreSessionMergeSpeakers", CoreSessionMergeSpeakers),
        NAPI_FN("coreSessionLoadRecords", CoreSessionLoadRecords),
        NAPI_FN("coreSessionClearWithUndo", CoreSessionClearWithUndo),
        NAPI_FN("coreSessionUndoClear", CoreSessionUndoClear),
        NAPI_FN("coreSessionDiscardUndo", CoreSessionDiscardUndo),
        NAPI_FN("coreSessionRunReplayAsync", CoreSessionRunReplayAsync),
        NAPI_FN("coreSessionRelease", CoreSessionRelease),
    };
    napi_define_properties(env, exports, sizeof(desc) / sizeof(desc[0]), desc);
    return exports;
}

napi_module g_offline_ai_module = {1, 0, nullptr, InitModule, "offline_ai_napi", nullptr, {0}};

}  // namespace

extern "C" __attribute__((constructor, visibility("default"))) void RegisterOfflineAiNapiModule(void) {
    napi_module_register(&g_offline_ai_module);
}
