#include <napi/native_api.h>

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

#include "offline_ai/campp_engine.h"
#include "offline_ai/inference_scheduler.h"
#include "offline_ai/platform_hooks.h"
#include "offline_ai/qwen3asr_engine.h"
#include "offline_ai/qwen3tts_engine.h"
#include "offline_ai/segmenter_engine.h"
#include "offline_ai/silero_vad_engine.h"
#include "offline_ai/translator_engine.h"
#include "ohos_platform_hooks.h"

namespace {

using offline_ai::InferenceScheduler;

std::atomic<int64_t> g_next_handle{1000};

template <typename T>
class HandleRegistry {
public:
    int64_t insert(std::shared_ptr<T> ptr) {
        const int64_t id = g_next_handle.fetch_add(1);
        std::lock_guard<std::mutex> lock(mu_);
        map_[id] = std::move(ptr);
        return id;
    }

    std::shared_ptr<T> get(int64_t id) {
        std::lock_guard<std::mutex> lock(mu_);
        auto it = map_.find(id);
        return it == map_.end() ? nullptr : it->second;
    }

    void erase(int64_t id) {
        std::lock_guard<std::mutex> lock(mu_);
        map_.erase(id);
    }

private:
    std::mutex mu_;
    std::unordered_map<int64_t, std::shared_ptr<T>> map_;
};

struct Qwen3TtsBox {
    std::shared_ptr<offline_ai::Qwen3TtsEngine> engine;
    std::atomic<bool> cancel_flag{false};
};

HandleRegistry<offline_ai::LocalSegmenterEngine> g_segmenters;
HandleRegistry<offline_ai::Qwen3AsrEngine> g_qwen3asrs;
HandleRegistry<offline_ai::CamppEngine> g_speakers;
HandleRegistry<offline_ai::TranslatorEngine> g_translators;
HandleRegistry<offline_ai::SileroVadEngine> g_vads;
HandleRegistry<Qwen3TtsBox> g_qwen3tts;

// --- Minimal N-API marshaling helpers ---

std::string read_str(napi_env env, napi_value val) {
    size_t len = 0;
    if (napi_get_value_string_utf8(env, val, nullptr, 0, &len) != napi_ok) return "";
    std::string out(len, '\0');
    size_t copied = 0;
    napi_get_value_string_utf8(env, val, out.data(), len + 1, &copied);
    out.resize(copied);
    return out;
}

void set_str(napi_env env, napi_value obj, const char* key, const std::string& v) {
    napi_value nv = nullptr;
    napi_create_string_utf8(env, v.c_str(), v.size(), &nv);
    napi_set_named_property(env, obj, key, nv);
}

void set_i64(napi_env env, napi_value obj, const char* key, int64_t v) {
    napi_value nv = nullptr;
    napi_create_int64(env, v, &nv);
    napi_set_named_property(env, obj, key, nv);
}

void set_f64(napi_env env, napi_value obj, const char* key, double v) {
    napi_value nv = nullptr;
    napi_create_double(env, std::isfinite(v) ? v : 0.0, &nv);
    napi_set_named_property(env, obj, key, nv);
}

void set_bool(napi_env env, napi_value obj, const char* key, bool v) {
    napi_value nv = nullptr;
    napi_get_boolean(env, v, &nv);
    napi_set_named_property(env, obj, key, nv);
}

// OpenHarmony arkui_napi quirk: napi_get_typedarray_info's length may be byte_length instead of element count.
template <typename ElemT>
bool read_typedarray(napi_env env, napi_value val, napi_typedarray_type expected, std::vector<ElemT>& out) {
    napi_typedarray_type type;
    size_t raw_len = 0;
    void* raw = nullptr;
    napi_value ab = nullptr;
    size_t byte_offset = 0;
    if (napi_get_typedarray_info(env, val, &type, &raw_len, &raw, &ab, &byte_offset) != napi_ok ||
        type != expected || !raw || raw_len == 0) {
        return false;
    }
    size_t elem_count = raw_len;
    napi_value len_prop = nullptr;
    if (napi_get_named_property(env, val, "length", &len_prop) == napi_ok && len_prop != nullptr) {
        uint32_t js_len = 0;
        if (napi_get_value_uint32(env, len_prop, &js_len) == napi_ok) {
            elem_count = static_cast<size_t>(js_len);
        }
    }
    if (ab != nullptr) {
        void* ab_data = nullptr;
        size_t ab_bytes = 0;
        if (napi_get_arraybuffer_info(env, ab, &ab_data, &ab_bytes) == napi_ok && ab_bytes > byte_offset) {
            const size_t max_elems = (ab_bytes - byte_offset) / sizeof(ElemT);
            elem_count = std::min(elem_count, max_elems);
        }
    }
    if (elem_count == 0) return false;
    const auto* src = static_cast<const ElemT*>(raw);
    out.assign(src, src + elem_count);
    return true;
}

// Zero-copy pointer view for synchronous hot-path calls (e.g. 40ms VAD frame).
bool peek_f32_array(napi_env env, napi_value val, const float*& ptr, size_t& elem_count) {
    napi_typedarray_type type;
    size_t raw_len = 0;
    void* raw = nullptr;
    napi_value ab = nullptr;
    size_t byte_offset = 0;
    if (napi_get_typedarray_info(env, val, &type, &raw_len, &raw, &ab, &byte_offset) != napi_ok ||
        type != napi_float32_array || !raw || raw_len == 0) {
        ptr = nullptr;
        elem_count = 0;
        return false;
    }
    elem_count = raw_len;
    napi_value len_prop = nullptr;
    if (napi_get_named_property(env, val, "length", &len_prop) == napi_ok && len_prop != nullptr) {
        uint32_t js_len = 0;
        if (napi_get_value_uint32(env, len_prop, &js_len) == napi_ok) {
            elem_count = static_cast<size_t>(js_len);
        }
    }
    if (ab != nullptr) {
        void* ab_data = nullptr;
        size_t ab_bytes = 0;
        if (napi_get_arraybuffer_info(env, ab, &ab_data, &ab_bytes) == napi_ok && ab_bytes > byte_offset) {
            const size_t max_elems = (ab_bytes - byte_offset) / sizeof(float);
            elem_count = std::min(elem_count, max_elems);
        }
    }
    ptr = static_cast<const float*>(raw);
    return elem_count > 0;
}

napi_value make_f32_array(napi_env env, const std::vector<float>& vec) {
    napi_value ab = nullptr;
    void* ab_data = nullptr;
    const size_t bytes = vec.size() * sizeof(float);
    napi_create_arraybuffer(env, bytes, &ab_data, &ab);
    if (bytes > 0 && ab_data) std::memcpy(ab_data, vec.data(), bytes);
    napi_value arr = nullptr;
    napi_create_typedarray(env, napi_float32_array, vec.size(), ab, 0, &arr);
    return arr;
}

napi_value make_u8_array(napi_env env, const std::vector<uint8_t>& vec) {
    napi_value ab = nullptr;
    void* ab_data = nullptr;
    const size_t bytes = vec.size();
    napi_create_arraybuffer(env, bytes, &ab_data, &ab);
    if (bytes > 0 && ab_data) std::memcpy(ab_data, vec.data(), bytes);
    napi_value arr = nullptr;
    napi_create_typedarray(env, napi_uint8_array, vec.size(), ab, 0, &arr);
    return arr;
}

void call_js_token_cb(napi_env env, napi_value js_cb, void* /*ctx*/, void* data) {
    auto* piece = static_cast<std::string*>(data);
    if (env && js_cb && piece && !piece->empty()) {
        napi_value undef = nullptr;
        napi_get_undefined(env, &undef);
        napi_value arg = nullptr;
        napi_create_string_utf8(env, piece->c_str(), piece->size(), &arg);
        napi_value ret = nullptr;
        napi_call_function(env, undef, js_cb, 1, &arg, &ret);
    }
    delete piece;
}

struct PartialPair {
    std::string stable;
    std::string unstable;
};

void call_js_partial_pair_cb(napi_env env, napi_value js_cb, void* /*ctx*/, void* data) {
    auto* pair = static_cast<PartialPair*>(data);
    if (env && js_cb && pair) {
        napi_value undef = nullptr;
        napi_get_undefined(env, &undef);
        napi_value argv[2] = {nullptr, nullptr};
        napi_create_string_utf8(env, pair->stable.c_str(), pair->stable.size(), &argv[0]);
        napi_create_string_utf8(env, pair->unstable.c_str(), pair->unstable.size(), &argv[1]);
        napi_value ret = nullptr;
        napi_call_function(env, undef, js_cb, 2, argv, &ret);
    }
    delete pair;
}

struct PcmChunkPayload {
    std::vector<int16_t> pcm;
    int chunk_index = 0;
    bool is_final = false;
};

void call_js_pcm_chunk_cb(napi_env env, napi_value js_cb, void* /*ctx*/, void* data) {
    auto* payload = static_cast<PcmChunkPayload*>(data);
    if (env && js_cb && payload) {
        napi_value undef = nullptr;
        napi_get_undefined(env, &undef);
        napi_value ab = nullptr;
        void* ab_data = nullptr;
        const size_t bytes = payload->pcm.size() * sizeof(int16_t);
        napi_create_arraybuffer(env, bytes, &ab_data, &ab);
        if (bytes > 0 && ab_data) {
            std::memcpy(ab_data, payload->pcm.data(), bytes);
        }
        napi_value argv[3] = {ab, nullptr, nullptr};
        napi_create_int32(env, payload->chunk_index, &argv[1]);
        napi_get_boolean(env, payload->is_final, &argv[2]);
        napi_value ret = nullptr;
        napi_call_function(env, undef, js_cb, 3, argv, &ret);
    }
    delete payload;
}

napi_threadsafe_function make_optional_pcm_chunk_tsfn(napi_env env, napi_value maybe_fn, const char* name) {
    if (!maybe_fn) return nullptr;
    napi_valuetype t = napi_undefined;
    if (napi_typeof(env, maybe_fn, &t) != napi_ok || t != napi_function) return nullptr;
    napi_value res_name = nullptr;
    napi_create_string_utf8(env, name, NAPI_AUTO_LENGTH, &res_name);
    napi_threadsafe_function tsfn = nullptr;
    if (napi_create_threadsafe_function(env, maybe_fn, nullptr, res_name, 0, 1,
                                        nullptr, nullptr, nullptr, call_js_pcm_chunk_cb, &tsfn) != napi_ok) {
        return nullptr;
    }
    return tsfn;
}

napi_threadsafe_function make_optional_pair_tsfn(napi_env env, napi_value maybe_fn, const char* name) {
    if (!maybe_fn) return nullptr;
    napi_valuetype vt = napi_undefined;
    if (napi_typeof(env, maybe_fn, &vt) != napi_ok || vt != napi_function) return nullptr;
    napi_value res_name = nullptr;
    napi_create_string_utf8(env, name, NAPI_AUTO_LENGTH, &res_name);
    napi_threadsafe_function tsfn = nullptr;
    napi_create_threadsafe_function(env, maybe_fn, nullptr, res_name, 0, 1, nullptr, nullptr, nullptr, call_js_partial_pair_cb, &tsfn);
    return tsfn;
}

napi_threadsafe_function make_optional_token_tsfn(napi_env env, napi_value maybe_fn, const char* name) {
    if (!maybe_fn) return nullptr;
    napi_valuetype vt = napi_undefined;
    if (napi_typeof(env, maybe_fn, &vt) != napi_ok || vt != napi_function) return nullptr;
    napi_value res_name = nullptr;
    napi_create_string_utf8(env, name, NAPI_AUTO_LENGTH, &res_name);
    napi_threadsafe_function tsfn = nullptr;
    napi_create_threadsafe_function(env, maybe_fn, nullptr, res_name, 0, 1, nullptr, nullptr, nullptr, call_js_token_cb, &tsfn);
    return tsfn;
}

// Dedicated-scheduler async dispatch (completely bypasses libuv's default 4-thread pool).
template <typename ResultT>
struct ScheduledJob {
    napi_deferred deferred = nullptr;
    napi_threadsafe_function resolve_tsfn = nullptr;
    napi_threadsafe_function token_tsfn = nullptr;
    std::function<ResultT(const InferenceScheduler::TaskContext&, napi_threadsafe_function)> run;
    std::function<napi_value(napi_env, const ResultT&)> to_js;
    ResultT result;
};

template <typename ResultT>
void resolve_scheduled_cb(napi_env env, napi_value /*js_cb*/, void* /*ctx*/, void* data) {
    auto* job = static_cast<ScheduledJob<ResultT>*>(data);
    if (job) {
        if (env && job->deferred) {
            napi_value js_val = job->to_js(env, job->result);
            napi_resolve_deferred(env, job->deferred, js_val);
        }
        delete job;
    }
}

template <typename ResultT>
napi_value submit_scheduled(
    napi_env env,
    InferenceScheduler::Lane lane,
    InferenceScheduler::Priority priority,
    const char* name,
    napi_threadsafe_function token_tsfn,
    std::function<ResultT(const InferenceScheduler::TaskContext&, napi_threadsafe_function)> run,
    std::function<napi_value(napi_env, const ResultT&)> to_js,
    const std::string& replace_key = ""
) {
    auto* job = new ScheduledJob<ResultT>();
    job->token_tsfn = token_tsfn;
    job->run = std::move(run);
    job->to_js = std::move(to_js);

    napi_value promise = nullptr;
    napi_create_promise(env, &job->deferred, &promise);
    napi_value res_name = nullptr;
    napi_create_string_utf8(env, name, NAPI_AUTO_LENGTH, &res_name);
    napi_create_threadsafe_function(
        env, nullptr, nullptr, res_name, 0, 1, nullptr, nullptr, nullptr,
        resolve_scheduled_cb<ResultT>, &job->resolve_tsfn
    );

    InferenceScheduler::instance().submit(
        lane,
        priority,
        name,
        [job](const InferenceScheduler::TaskContext& ctx) {
            job->result = job->run(ctx, job->token_tsfn);
            if (job->token_tsfn) {
                napi_release_threadsafe_function(job->token_tsfn, napi_tsfn_release);
                job->token_tsfn = nullptr;
            }
            napi_threadsafe_function rtsfn = job->resolve_tsfn;
            job->resolve_tsfn = nullptr;
            if (rtsfn) {
                napi_call_threadsafe_function(rtsfn, job, napi_tsfn_blocking);
                napi_release_threadsafe_function(rtsfn, napi_tsfn_release);
            } else {
                delete job;
            }
        },
        replace_key
    );
    return promise;
}

napi_value release_handle_impl(napi_env env, napi_callback_info info, const std::function<void(int64_t)>& eraser) {
    size_t argc = 1;
    napi_value args[1] = {nullptr};
    napi_get_cb_info(env, info, &argc, args, nullptr, nullptr);
    int64_t handle = 0;
    if (argc >= 1) napi_get_value_int64(env, args[0], &handle);
    if (handle > 0) eraser(handle);
    napi_value undef = nullptr;
    napi_get_undefined(env, &undef);
    return undef;
}

// --- 0. C++ Silero-VAD v5 (single-session ORT, replaces dual sherpa_onnx Vad) ---

napi_value InitVadAsync(napi_env env, napi_callback_info info) {
    size_t argc = 4;
    napi_value args[4] = {nullptr};
    napi_get_cb_info(env, info, &argc, args, nullptr, nullptr);
    const std::string onnx_path = argc >= 1 ? read_str(env, args[0]) : "";
    double threshold = 0.5;
    double min_speech_sec = 0.10;
    double min_silence_sec = 0.12;
    if (argc >= 2) napi_get_value_double(env, args[1], &threshold);
    if (argc >= 3) napi_get_value_double(env, args[2], &min_speech_sec);
    if (argc >= 4) napi_get_value_double(env, args[3], &min_silence_sec);

    struct Out { int64_t handle = 0; std::string backend; std::string err; };
    return submit_scheduled<Out>(
        env, InferenceScheduler::Lane::Io, InferenceScheduler::Priority::High,
        "InitVad", nullptr,
        [onnx_path, threshold, min_speech_sec, min_silence_sec](const InferenceScheduler::TaskContext&, napi_threadsafe_function) -> Out {
            Out o;
            auto eng = std::make_shared<offline_ai::SileroVadEngine>();
            if (eng->init(onnx_path, static_cast<float>(threshold), static_cast<float>(min_speech_sec), static_cast<float>(min_silence_sec), o.err)) {
                o.backend = eng->backend();
                o.handle = g_vads.insert(std::move(eng));
            }
            return o;
        },
        [](napi_env e, const Out& o) -> napi_value {
            napi_value obj = nullptr;
            napi_create_object(e, &obj);
            set_i64(e, obj, "handle", o.handle);
            set_str(e, obj, "backend", o.backend);
            set_str(e, obj, "errorMessage", o.err);
            return obj;
        }
    );
}

napi_value VadAcceptFrame(napi_env env, napi_callback_info info) {
    size_t argc = 2;
    napi_value args[2] = {nullptr};
    napi_get_cb_info(env, info, &argc, args, nullptr, nullptr);
    int64_t handle = 0;
    if (argc >= 1) napi_get_value_int64(env, args[0], &handle);
    const float* ptr = nullptr;
    size_t count = 0;
    bool detected = false;
    if (handle > 0 && argc >= 2 && peek_f32_array(env, args[1], ptr, count)) {
        auto eng = g_vads.get(handle);
        if (eng) {
            detected = eng->accept_frame(ptr, count);
        }
    }
    napi_value ret = nullptr;
    napi_get_boolean(env, detected, &ret);
    return ret;
}

napi_value VadConfigure(napi_env env, napi_callback_info info) {
    size_t argc = 4;
    napi_value args[4] = {nullptr};
    napi_get_cb_info(env, info, &argc, args, nullptr, nullptr);
    int64_t handle = 0;
    double threshold = 0.5;
    double min_speech_sec = 0.10;
    double min_silence_sec = 0.12;
    if (argc >= 1) napi_get_value_int64(env, args[0], &handle);
    if (argc >= 2) napi_get_value_double(env, args[1], &threshold);
    if (argc >= 3) napi_get_value_double(env, args[2], &min_speech_sec);
    if (argc >= 4) napi_get_value_double(env, args[3], &min_silence_sec);
    if (auto eng = g_vads.get(handle)) {
        eng->configure(static_cast<float>(threshold), static_cast<float>(min_speech_sec), static_cast<float>(min_silence_sec));
    }
    napi_value undef = nullptr;
    napi_get_undefined(env, &undef);
    return undef;
}

napi_value VadReset(napi_env env, napi_callback_info info) {
    size_t argc = 1;
    napi_value args[1] = {nullptr};
    napi_get_cb_info(env, info, &argc, args, nullptr, nullptr);
    int64_t handle = 0;
    if (argc >= 1) napi_get_value_int64(env, args[0], &handle);
    if (auto eng = g_vads.get(handle)) eng->reset();
    napi_value undef = nullptr;
    napi_get_undefined(env, &undef);
    return undef;
}

napi_value ReleaseVad(napi_env env, napi_callback_info info) {
    return release_handle_impl(env, info, [](int64_t id) { g_vads.erase(id); });
}

// --- 1. Local Neural Segmenter (legacy optional fallback, no longer loaded at startup) ---

napi_value InitSegmenterAsync(napi_env env, napi_callback_info info) {
    size_t argc = 2;
    napi_value args[2] = {nullptr};
    napi_get_cb_info(env, info, &argc, args, nullptr, nullptr);
    const std::string onnx_path = argc >= 1 ? read_str(env, args[0]) : "";
    int32_t threads = 2;
    if (argc >= 2) napi_get_value_int32(env, args[1], &threads);

    struct Out { int64_t handle = 0; std::string backend; std::string err; };
    return submit_scheduled<Out>(
        env, InferenceScheduler::Lane::Io, InferenceScheduler::Priority::Low,
        "InitSegmenter", nullptr,
        [onnx_path, threads](const InferenceScheduler::TaskContext&, napi_threadsafe_function) -> Out {
            Out o;
            auto eng = std::make_shared<offline_ai::LocalSegmenterEngine>();
            if (eng->init(onnx_path, threads, o.err)) {
                o.backend = eng->backend();
                o.handle = g_segmenters.insert(std::move(eng));
            }
            return o;
        },
        [](napi_env e, const Out& o) -> napi_value {
            napi_value obj = nullptr;
            napi_create_object(e, &obj);
            set_i64(e, obj, "handle", o.handle);
            set_str(e, obj, "backend", o.backend);
            set_str(e, obj, "errorMessage", o.err);
            return obj;
        }
    );
}

napi_value SegmentTurnsAsync(napi_env env, napi_callback_info info) {
    size_t argc = 4;
    napi_value args[4] = {nullptr};
    napi_get_cb_info(env, info, &argc, args, nullptr, nullptr);
    int64_t handle = 0;
    std::vector<float> samples;
    int32_t sample_rate = 16000;
    bool streaming_probe = false;
    if (argc >= 1) napi_get_value_int64(env, args[0], &handle);
    if (argc >= 2) read_typedarray<float>(env, args[1], napi_float32_array, samples);
    if (argc >= 3) napi_get_value_int32(env, args[2], &sample_rate);
    if (argc >= 4) napi_get_value_bool(env, args[3], &streaming_probe);

    return submit_scheduled<offline_ai::SegmentTurnsResult>(
        env, InferenceScheduler::Lane::Io, InferenceScheduler::Priority::Normal,
        "SegmentTurns", nullptr,
        [handle, samples = std::move(samples), sample_rate, streaming_probe](const InferenceScheduler::TaskContext&, napi_threadsafe_function) {
            auto eng = g_segmenters.get(handle);
            if (!eng) {
                offline_ai::SegmentTurnsResult r;
                r.error = "Invalid segmenter handle";
                return r;
            }
            return eng->segment_turns(samples.data(), samples.size(), sample_rate, streaming_probe);
        },
        [](napi_env e, const offline_ai::SegmentTurnsResult& r) -> napi_value {
            napi_value obj = nullptr;
            napi_create_object(e, &obj);
            napi_value arr = nullptr;
            napi_create_array(e, &arr);
            for (size_t i = 0; i < r.turns.size(); ++i) {
                const auto& t = r.turns[i];
                napi_value item = nullptr;
                napi_create_object(e, &item);
                set_i64(e, item, "startSample", t.start_sample);
                set_i64(e, item, "endSample", t.end_sample);
                set_i64(e, item, "frameHopSamples", t.frame_hop_samples);
                set_i64(e, item, "localSpeaker", t.local_speaker);
                set_f64(e, item, "cleanDurationSec", t.clean_duration_sec);
                set_f64(e, item, "overlapRatio", t.overlap_ratio);
                napi_set_named_property(e, item, "cleanMask", make_u8_array(e, t.clean_mask));
                napi_set_element(e, arr, static_cast<uint32_t>(i), item);
            }
            napi_set_named_property(e, obj, "turns", arr);
            set_i64(e, obj, "cutSample", r.cut_sample);
            set_i64(e, obj, "latencyMs", r.latency_ms);
            set_str(e, obj, "errorMessage", r.error);
            return obj;
        }
    );
}

napi_value ReleaseSegmenter(napi_env env, napi_callback_info info) {
    return release_handle_impl(env, info, [](int64_t id) { g_segmenters.erase(id); });
}

// --- 2. Qwen3-ASR-0.6B ---

napi_value InitQwen3AsrAsync(napi_env env, napi_callback_info info) {
    size_t argc = 6;
    napi_value args[6] = {nullptr};
    napi_get_cb_info(env, info, &argc, args, nullptr, nullptr);
    const std::string enc_path = argc >= 1 ? read_str(env, args[0]) : "";
    const std::string llm_path = argc >= 2 ? read_str(env, args[1]) : "";
    int32_t dec_t = 4;
    int32_t pf_t = 4;
    if (argc >= 3) napi_get_value_int32(env, args[2], &dec_t);
    if (argc >= 4) napi_get_value_int32(env, args[3], &pf_t);
    const std::string omc_path = argc >= 5 ? read_str(env, args[4]) : "";
    const std::string cache_dir = argc >= 6 ? read_str(env, args[5]) : "";

    struct Out { int64_t handle = 0; std::string enc; std::string llm; std::string err; };
    return submit_scheduled<Out>(
        env, InferenceScheduler::Lane::Io, InferenceScheduler::Priority::High,
        "InitQwen3Asr", nullptr,
        [enc_path, llm_path, dec_t, pf_t, omc_path, cache_dir](const InferenceScheduler::TaskContext&, napi_threadsafe_function) -> Out {
            Out o;
            auto eng = std::make_shared<offline_ai::Qwen3AsrEngine>();
            if (eng->init(enc_path, llm_path, dec_t, pf_t, o.err, omc_path, cache_dir)) {
                o.enc = eng->encoder_backend();
                o.llm = eng->llm_backend();
                o.handle = g_qwen3asrs.insert(std::move(eng));
            }
            return o;
        },
        [](napi_env e, const Out& o) -> napi_value {
            napi_value obj = nullptr;
            napi_create_object(e, &obj);
            set_i64(e, obj, "handle", o.handle);
            set_str(e, obj, "encoderBackend", o.enc);
            set_str(e, obj, "llmBackend", o.llm);
            set_str(e, obj, "errorMessage", o.err);
            return obj;
        }
    );
}

napi_value RecognizeQwen3AsrStreamAsync(napi_env env, napi_callback_info info) {
    size_t argc = 5;
    napi_value args[5] = {nullptr};
    napi_get_cb_info(env, info, &argc, args, nullptr, nullptr);
    int64_t handle = 0;
    std::vector<float> samples;
    std::string locked_lang;
    std::string context_text;
    if (argc >= 1) napi_get_value_int64(env, args[0], &handle);
    if (argc >= 2) read_typedarray<float>(env, args[1], napi_float32_array, samples);
    if (argc >= 3) locked_lang = read_str(env, args[2]);
    if (argc >= 4) context_text = read_str(env, args[3]);
    napi_threadsafe_function tsfn = argc >= 5 ? make_optional_token_tsfn(env, args[4], "Qwen3AsrToken") : nullptr;

    return submit_scheduled<offline_ai::Qwen3AsrResult>(
        env, InferenceScheduler::Lane::Asr, InferenceScheduler::Priority::Critical,
        "RecognizeQwen3Asr", tsfn,
        [handle, samples = std::move(samples), locked_lang, context_text](const InferenceScheduler::TaskContext& ctx, napi_threadsafe_function cb) {
            auto eng = g_qwen3asrs.get(handle);
            if (!eng) {
                offline_ai::Qwen3AsrResult r;
                r.error = "Invalid Qwen3-ASR handle";
                return r;
            }
            std::function<void(const std::string&)> on_tok;
            if (cb) {
                on_tok = [cb](const std::string& chunk) {
                    napi_call_threadsafe_function(cb, new std::string(chunk), napi_tsfn_nonblocking);
                };
            }
            auto r = eng->recognize(samples.data(), samples.size(), locked_lang, context_text, on_tok);
            r.queue_wait_ms = ctx.queue_wait_ms;
            return r;
        },
        [](napi_env e, const offline_ai::Qwen3AsrResult& r) -> napi_value {
            napi_value obj = nullptr;
            napi_create_object(e, &obj);
            set_str(e, obj, "language", r.language);
            set_str(e, obj, "text", r.text);
            set_i64(e, obj, "encoderMs", r.encoder_ms);
            set_i64(e, obj, "lockWaitMs", r.lock_wait_ms);
            set_i64(e, obj, "queueWaitMs", r.queue_wait_ms);
            set_i64(e, obj, "prefillMs", r.prefill_ms);
            set_i64(e, obj, "decodeMs", r.decode_ms);
            set_i64(e, obj, "genTokens", r.gen_tokens);
            set_i64(e, obj, "latencyMs", r.latency_ms);
            set_str(e, obj, "backend", r.backend);
            set_str(e, obj, "errorMessage", r.error);
            return obj;
        }
    );
}

napi_value AsrStreamBeginAsync(napi_env env, napi_callback_info info) {
    size_t argc = 3;
    napi_value args[3] = {nullptr};
    napi_get_cb_info(env, info, &argc, args, nullptr, nullptr);
    int64_t handle = 0;
    std::string locked_lang;
    std::string context_text;
    if (argc >= 1) napi_get_value_int64(env, args[0], &handle);
    if (argc >= 2) locked_lang = read_str(env, args[1]);
    if (argc >= 3) context_text = read_str(env, args[2]);

    return submit_scheduled<int64_t>(
        env, InferenceScheduler::Lane::Asr, InferenceScheduler::Priority::Critical,
        "AsrStreamBegin", nullptr,
        [handle, locked_lang, context_text](const InferenceScheduler::TaskContext&, napi_threadsafe_function) -> int64_t {
            auto eng = g_qwen3asrs.get(handle);
            if (!eng) return 0;
            return eng->stream_begin(locked_lang, context_text);
        },
        [](napi_env e, const int64_t& stream_id) -> napi_value {
            napi_value val = nullptr;
            napi_create_int64(e, stream_id, &val);
            return val;
        }
    );
}

napi_value AsrStreamStepAsync(napi_env env, napi_callback_info info) {
    size_t argc = 5;
    napi_value args[5] = {nullptr};
    napi_get_cb_info(env, info, &argc, args, nullptr, nullptr);
    int64_t handle = 0;
    int64_t stream_id = 0;
    std::vector<float> new_samples;
    bool is_final = false;
    if (argc >= 1) napi_get_value_int64(env, args[0], &handle);
    if (argc >= 2) napi_get_value_int64(env, args[1], &stream_id);
    if (argc >= 3) read_typedarray<float>(env, args[2], napi_float32_array, new_samples);
    if (argc >= 4) napi_get_value_bool(env, args[3], &is_final);
    napi_threadsafe_function tsfn = argc >= 5 ? make_optional_pair_tsfn(env, args[4], "Qwen3AsrStreamPartial") : nullptr;

    // Live steps never drop samples because PipelineCoordinator already serializes delta audio per stream.
    const auto prio = is_final ? InferenceScheduler::Priority::Critical : InferenceScheduler::Priority::High;
    return submit_scheduled<offline_ai::Qwen3StreamStepStats>(
        env, InferenceScheduler::Lane::Asr, prio,
        is_final ? "AsrStreamFinal" : "AsrStreamStep", tsfn,
        [handle, stream_id, new_samples = std::move(new_samples), is_final](const InferenceScheduler::TaskContext& ctx, napi_threadsafe_function cb) {
            auto eng = g_qwen3asrs.get(handle);
            if (!eng) {
                offline_ai::Qwen3StreamStepStats st;
                st.stream_id = stream_id;
                st.error = "Invalid Qwen3-ASR handle";
                return st;
            }
            if (ctx.cancelled) {
                offline_ai::Qwen3StreamStepStats st;
                st.stream_id = stream_id;
                st.skipped_busy = true;
                return st;
            }
            std::function<void(const std::string&, const std::string&)> on_partial;
            if (cb) {
                on_partial = [cb](const std::string& stable, const std::string& unstable) {
                    napi_call_threadsafe_function(cb, new PartialPair{stable, unstable}, napi_tsfn_nonblocking);
                };
            }
            auto st = eng->stream_step(stream_id, new_samples.data(), new_samples.size(), is_final, on_partial);
            st.queue_wait_ms = ctx.queue_wait_ms;
            return st;
        },
        [](napi_env e, const offline_ai::Qwen3StreamStepStats& r) -> napi_value {
            napi_value obj = nullptr;
            napi_create_object(e, &obj);
            set_i64(e, obj, "streamId", r.stream_id);
            set_i64(e, obj, "stepIndex", r.step_index);
            set_bool(e, obj, "skippedBusy", r.skipped_busy);
            set_f64(e, obj, "audioSec", r.audio_sec);
            set_i64(e, obj, "melFrames", r.mel_frames);
            set_i64(e, obj, "audioTokens", r.audio_tokens);
            set_i64(e, obj, "cachedAudioTokens", r.cached_audio_tokens);
            set_i64(e, obj, "cachedKvTokens", r.cached_kv_tokens);
            set_str(e, obj, "language", r.language);
            set_str(e, obj, "stableText", r.stable_text);
            set_str(e, obj, "unstableText", r.unstable_text);
            set_str(e, obj, "fullText", r.full_text);
            set_i64(e, obj, "encoderMs", r.encoder_ms);
            set_i64(e, obj, "lockWaitMs", r.lock_wait_ms);
            set_i64(e, obj, "queueWaitMs", r.queue_wait_ms);
            set_i64(e, obj, "prefillMs", r.prefill_ms);
            set_i64(e, obj, "decodeMs", r.decode_ms);
            set_i64(e, obj, "totalMs", r.total_ms);
            set_str(e, obj, "backend", r.backend);
            set_str(e, obj, "errorMessage", r.error);
            return obj;
        }
    );
}

napi_value AsrStreamCommitPrefixAsync(napi_env env, napi_callback_info info) {
    size_t argc = 3;
    napi_value args[3] = {nullptr};
    napi_get_cb_info(env, info, &argc, args, nullptr, nullptr);
    int64_t handle = 0;
    int64_t stream_id = 0;
    std::string committed_text;
    if (argc >= 1) napi_get_value_int64(env, args[0], &handle);
    if (argc >= 2) napi_get_value_int64(env, args[1], &stream_id);
    if (argc >= 3) committed_text = read_str(env, args[2]);

    return submit_scheduled<bool>(
        env, InferenceScheduler::Lane::Asr, InferenceScheduler::Priority::Critical,
        "AsrStreamCommitPrefix", nullptr,
        [handle, stream_id, committed_text = std::move(committed_text)](const InferenceScheduler::TaskContext&, napi_threadsafe_function) -> bool {
            auto eng = g_qwen3asrs.get(handle);
            if (!eng) return false;
            return eng->stream_commit_prefix(stream_id, committed_text);
        },
        [](napi_env e, const bool& ok) -> napi_value {
            napi_value val = nullptr;
            napi_get_boolean(e, ok, &val);
            return val;
        }
    );
}

napi_value AsrStreamResetAsync(napi_env env, napi_callback_info info) {
    size_t argc = 2;
    napi_value args[2] = {nullptr};
    napi_get_cb_info(env, info, &argc, args, nullptr, nullptr);
    int64_t handle = 0;
    int64_t stream_id = 0;
    if (argc >= 1) napi_get_value_int64(env, args[0], &handle);
    if (argc >= 2) napi_get_value_int64(env, args[1], &stream_id);

    return submit_scheduled<bool>(
        env, InferenceScheduler::Lane::Asr, InferenceScheduler::Priority::Critical,
        "AsrStreamReset", nullptr,
        [handle, stream_id](const InferenceScheduler::TaskContext&, napi_threadsafe_function) -> bool {
            auto eng = g_qwen3asrs.get(handle);
            if (eng) eng->stream_reset(stream_id);
            return true;
        },
        [](napi_env e, const bool&) -> napi_value {
            napi_value undef = nullptr;
            napi_get_undefined(e, &undef);
            return undef;
        }
    );
}

napi_value SetAsrThreads(napi_env env, napi_callback_info info) {
    size_t argc = 3;
    napi_value args[3] = {nullptr};
    napi_get_cb_info(env, info, &argc, args, nullptr, nullptr);
    int64_t handle = 0;
    int32_t dec_t = 4;
    int32_t pf_t = 4;
    if (argc >= 1) napi_get_value_int64(env, args[0], &handle);
    if (argc >= 2) napi_get_value_int32(env, args[1], &dec_t);
    if (argc >= 3) napi_get_value_int32(env, args[2], &pf_t);
    if (auto eng = g_qwen3asrs.get(handle)) {
        eng->set_threads(dec_t, pf_t);
    }
    napi_value undef = nullptr;
    napi_get_undefined(env, &undef);
    return undef;
}

napi_value ReleaseQwen3Asr(napi_env env, napi_callback_info info) {
    return release_handle_impl(env, info, [](int64_t id) { g_qwen3asrs.erase(id); });
}

// --- 3. CAM++ Masked Speaker Engine ---

napi_value InitSpeakerAsync(napi_env env, napi_callback_info info) {
    size_t argc = 4;
    napi_value args[4] = {nullptr};
    napi_get_cb_info(env, info, &argc, args, nullptr, nullptr);
    const std::string model_path = argc >= 1 ? read_str(env, args[0]) : "";
    const std::string cache_dir = argc >= 2 ? read_str(env, args[1]) : "";
    bool use_npu = true;
    int32_t threads = 2;
    if (argc >= 3) napi_get_value_bool(env, args[2], &use_npu);
    if (argc >= 4) napi_get_value_int32(env, args[3], &threads);

    struct Out { int64_t handle = 0; std::string backend; std::string device; std::string err; };
    const auto lane = use_npu ? InferenceScheduler::Lane::Npu : InferenceScheduler::Lane::Io;
    return submit_scheduled<Out>(
        env, lane, InferenceScheduler::Priority::High,
        "InitSpeaker", nullptr,
        [model_path, cache_dir, use_npu, threads](const InferenceScheduler::TaskContext&, napi_threadsafe_function) -> Out {
            Out o;
            auto eng = std::make_shared<offline_ai::CamppEngine>();
            if (eng->init(model_path, cache_dir, use_npu, threads, o.err)) {
                o.backend = eng->backend();
                o.device = eng->device_name();
                o.handle = g_speakers.insert(std::move(eng));
            }
            return o;
        },
        [](napi_env e, const Out& o) -> napi_value {
            napi_value obj = nullptr;
            napi_create_object(e, &obj);
            set_i64(e, obj, "handle", o.handle);
            set_str(e, obj, "backend", o.backend);
            set_str(e, obj, "deviceName", o.device);
            set_str(e, obj, "errorMessage", o.err);
            return obj;
        }
    );
}

napi_value ExtractSpeakerMaskedAsync(napi_env env, napi_callback_info info) {
    size_t argc = 5;
    napi_value args[5] = {nullptr};
    napi_get_cb_info(env, info, &argc, args, nullptr, nullptr);
    int64_t handle = 0;
    std::vector<float> samples;
    std::vector<uint8_t> clean_mask;
    int32_t frame_hop = 270;
    int32_t sample_rate = 16000;
    if (argc >= 1) napi_get_value_int64(env, args[0], &handle);
    if (argc >= 2) read_typedarray<float>(env, args[1], napi_float32_array, samples);
    if (argc >= 3) read_typedarray<uint8_t>(env, args[2], napi_uint8_array, clean_mask);
    if (argc >= 4) napi_get_value_int32(env, args[3], &frame_hop);
    if (argc >= 5) napi_get_value_int32(env, args[4], &sample_rate);

    auto eng_peek = g_speakers.get(handle);
    const auto lane = (eng_peek && eng_peek->is_npu())
        ? InferenceScheduler::Lane::Npu
        : InferenceScheduler::Lane::Io;

    return submit_scheduled<offline_ai::SpeakerExtractResult>(
        env, lane, InferenceScheduler::Priority::Normal,
        "ExtractSpeakerMasked", nullptr,
        [handle, samples = std::move(samples), clean_mask = std::move(clean_mask), frame_hop, sample_rate](const InferenceScheduler::TaskContext& ctx, napi_threadsafe_function) {
            auto eng = g_speakers.get(handle);
            if (!eng) {
                offline_ai::SpeakerExtractResult r;
                r.error = "Invalid speaker handle";
                return r;
            }
            const uint8_t* mask_ptr = clean_mask.empty() ? nullptr : clean_mask.data();
            auto r = eng->extract_masked(samples.data(), samples.size(), mask_ptr, clean_mask.size(), frame_hop, sample_rate);
            r.queue_wait_ms = ctx.queue_wait_ms;
            return r;
        },
        [](napi_env e, const offline_ai::SpeakerExtractResult& r) -> napi_value {
            napi_value obj = nullptr;
            napi_create_object(e, &obj);
            napi_set_named_property(e, obj, "embedding", make_f32_array(e, r.embedding));
            set_f64(e, obj, "cleanDurationSec", r.clean_duration_sec);
            set_bool(e, obj, "lowQuality", r.low_quality);
            set_i64(e, obj, "latencyMs", r.latency_ms);
            set_i64(e, obj, "queueWaitMs", r.queue_wait_ms);
            set_str(e, obj, "backend", r.backend);
            set_str(e, obj, "errorMessage", r.error);
            return obj;
        }
    );
}

napi_value ReleaseSpeaker(napi_env env, napi_callback_info info) {
    return release_handle_impl(env, info, [](int64_t id) { g_speakers.erase(id); });
}

// --- 4. Hy-MT3 Translator (strictly FIFO lossless committed sentences) ---

napi_value InitTranslatorAsync(napi_env env, napi_callback_info info) {
    size_t argc = 4;
    napi_value args[4] = {nullptr};
    napi_get_cb_info(env, info, &argc, args, nullptr, nullptr);
    const std::string gguf_path = argc >= 1 ? read_str(env, args[0]) : "";
    int32_t dec_t = 4;
    int32_t pf_t = 4;
    int32_t ctx_len = 512;
    if (argc >= 2) napi_get_value_int32(env, args[1], &dec_t);
    if (argc >= 3) napi_get_value_int32(env, args[2], &pf_t);
    if (argc >= 4) napi_get_value_int32(env, args[3], &ctx_len);

    struct Out { int64_t handle = 0; std::string backend; std::string err; };
    return submit_scheduled<Out>(
        env, InferenceScheduler::Lane::Io, InferenceScheduler::Priority::Normal,
        "InitTranslator", nullptr,
        [gguf_path, dec_t, pf_t, ctx_len](const InferenceScheduler::TaskContext&, napi_threadsafe_function) -> Out {
            Out o;
            auto eng = std::make_shared<offline_ai::TranslatorEngine>();
            if (eng->init(gguf_path, dec_t, pf_t, ctx_len, o.err)) {
                o.backend = eng->backend();
                o.handle = g_translators.insert(std::move(eng));
            }
            return o;
        },
        [](napi_env e, const Out& o) -> napi_value {
            napi_value obj = nullptr;
            napi_create_object(e, &obj);
            set_i64(e, obj, "handle", o.handle);
            set_str(e, obj, "backend", o.backend);
            set_str(e, obj, "errorMessage", o.err);
            return obj;
        }
    );
}

napi_value TranslateStreamAsync(napi_env env, napi_callback_info info) {
    size_t argc = 5;
    napi_value args[5] = {nullptr};
    napi_get_cb_info(env, info, &argc, args, nullptr, nullptr);
    int64_t handle = 0;
    std::string prompt;
    double temp = 0.0;
    int32_t max_tokens = 160;
    if (argc >= 1) napi_get_value_int64(env, args[0], &handle);
    if (argc >= 2) prompt = read_str(env, args[1]);
    if (argc >= 3) napi_get_value_double(env, args[2], &temp);
    if (argc >= 4) napi_get_value_int32(env, args[3], &max_tokens);
    napi_threadsafe_function tsfn = argc >= 5 ? make_optional_token_tsfn(env, args[4], "TranslateToken") : nullptr;

    // Committed sentence translations have empty replace_key -> strictly FIFO lossless!
    return submit_scheduled<offline_ai::TranslateResult>(
        env, InferenceScheduler::Lane::Translate, InferenceScheduler::Priority::Normal,
        "TranslateStream", tsfn,
        [handle, prompt, temp, max_tokens](const InferenceScheduler::TaskContext& ctx, napi_threadsafe_function cb) {
            auto eng = g_translators.get(handle);
            if (!eng) {
                offline_ai::TranslateResult r;
                r.error = "Invalid translator handle";
                return r;
            }
            std::function<void(const std::string&)> on_tok;
            if (cb) {
                on_tok = [cb](const std::string& chunk) {
                    napi_call_threadsafe_function(cb, new std::string(chunk), napi_tsfn_nonblocking);
                };
            }
            auto r = eng->translate(prompt, static_cast<float>(temp), max_tokens, on_tok);
            r.queue_wait_ms = ctx.queue_wait_ms;
            return r;
        },
        [](napi_env e, const offline_ai::TranslateResult& r) -> napi_value {
            napi_value obj = nullptr;
            napi_create_object(e, &obj);
            set_str(e, obj, "text", r.text);
            set_i64(e, obj, "prefillMs", r.prefill_ms);
            set_i64(e, obj, "decodeMs", r.decode_ms);
            set_i64(e, obj, "promptTokens", r.prompt_tokens);
            set_i64(e, obj, "cachedTokens", r.cached_tokens);
            set_i64(e, obj, "genTokens", r.gen_tokens);
            set_i64(e, obj, "totalMs", r.total_ms);
            set_i64(e, obj, "queueWaitMs", r.queue_wait_ms);
            set_bool(e, obj, "cacheHit", r.cache_hit);
            set_str(e, obj, "backend", r.backend);
            set_str(e, obj, "errorMessage", r.error);
            return obj;
        }
    );
}

napi_value SetTranslatorThreads(napi_env env, napi_callback_info info) {
    size_t argc = 3;
    napi_value args[3] = {nullptr};
    napi_get_cb_info(env, info, &argc, args, nullptr, nullptr);
    int64_t handle = 0;
    int32_t dec_t = 4;
    int32_t pf_t = 4;
    if (argc >= 1) napi_get_value_int64(env, args[0], &handle);
    if (argc >= 2) napi_get_value_int32(env, args[1], &dec_t);
    if (argc >= 3) napi_get_value_int32(env, args[2], &pf_t);
    if (auto eng = g_translators.get(handle)) {
        eng->set_threads(dec_t, pf_t);
    }
    napi_value undef = nullptr;
    napi_get_undefined(env, &undef);
    return undef;
}

napi_value ClearTranslatorCache(napi_env env, napi_callback_info info) {
    size_t argc = 1;
    napi_value args[1] = {nullptr};
    napi_get_cb_info(env, info, &argc, args, nullptr, nullptr);
    int64_t handle = 0;
    if (argc >= 1) napi_get_value_int64(env, args[0], &handle);
    if (auto eng = g_translators.get(handle)) {
        eng->clear_cache();
    }
    napi_value undef = nullptr;
    napi_get_undefined(env, &undef);
    return undef;
}

napi_value ReleaseTranslator(napi_env env, napi_callback_info info) {
    return release_handle_impl(env, info, [](int64_t id) { g_translators.erase(id); });
}

// --- 4b. Qwen3-TTS-12Hz-0.6B-CustomVoice (lowest priority streaming TTS lane) ---

napi_value InitQwen3TtsAsync(napi_env env, napi_callback_info info) {
    size_t argc = 10;
    napi_value args[10] = {nullptr};
    napi_get_cb_info(env, info, &argc, args, nullptr, nullptr);
    const std::string talker_path = argc >= 1 ? read_str(env, args[0]) : "";
    const std::string cp_path = argc >= 2 ? read_str(env, args[1]) : "";
    const std::string tables_path = argc >= 3 ? read_str(env, args[2]) : "";
    const std::string dec_onnx_path = argc >= 4 ? read_str(env, args[3]) : "";
    const std::string vocab_path = argc >= 5 ? read_str(env, args[4]) : "";
    const std::string merges_path = argc >= 6 ? read_str(env, args[5]) : "";
    int32_t dec_t = 4;
    int32_t pf_t = 4;
    int32_t ort_t = 4;
    std::string dec_omc_path;
    if (argc >= 7) napi_get_value_int32(env, args[6], &dec_t);
    if (argc >= 8) napi_get_value_int32(env, args[7], &pf_t);
    if (argc >= 9) napi_get_value_int32(env, args[8], &ort_t);
    if (argc >= 10) dec_omc_path = read_str(env, args[9]);

    struct Out { int64_t handle = 0; int32_t sample_rate = 24000; std::string backend; std::string err; };
    return submit_scheduled<Out>(
        env, InferenceScheduler::Lane::Io, InferenceScheduler::Priority::Low,
        "InitQwen3Tts", nullptr,
        [talker_path, cp_path, tables_path, dec_onnx_path, vocab_path, merges_path,
         dec_t, pf_t, ort_t, dec_omc_path](const InferenceScheduler::TaskContext&, napi_threadsafe_function) -> Out {
            Out o;
            auto box = std::make_shared<Qwen3TtsBox>();
            box->engine = std::make_shared<offline_ai::Qwen3TtsEngine>();
            if (box->engine->init(talker_path, cp_path, tables_path, dec_onnx_path,
                                  vocab_path, merges_path, dec_t, pf_t, ort_t, o.err, dec_omc_path)) {
                o.sample_rate = box->engine->sample_rate();
                o.backend = box->engine->backend_label();
                o.handle = g_qwen3tts.insert(std::move(box));
            }
            return o;
        },
        [](napi_env e, const Out& o) -> napi_value {
            napi_value obj = nullptr;
            napi_create_object(e, &obj);
            set_i64(e, obj, "handle", o.handle);
            set_i64(e, obj, "sampleRate", o.sample_rate);
            set_str(e, obj, "backend", o.backend);
            set_str(e, obj, "errorMessage", o.err);
            return obj;
        }
    );
}

napi_value SynthesizeQwen3TtsStreamAsync(napi_env env, napi_callback_info info) {
    size_t argc = 6;
    napi_value args[6] = {nullptr};
    napi_get_cb_info(env, info, &argc, args, nullptr, nullptr);
    int64_t handle = 0;
    std::string text;
    std::string language = "auto";
    std::string speaker = "vivian";
    bool greedy = false;
    if (argc >= 1) napi_get_value_int64(env, args[0], &handle);
    if (argc >= 2) text = read_str(env, args[1]);
    if (argc >= 3) language = read_str(env, args[2]);
    if (argc >= 4) speaker = read_str(env, args[3]);
    if (argc >= 5) napi_get_value_bool(env, args[4], &greedy);
    napi_threadsafe_function tsfn = argc >= 6 ? make_optional_pcm_chunk_tsfn(env, args[5], "Qwen3TtsChunk") : nullptr;

    return submit_scheduled<offline_ai::Qwen3TtsResult>(
        env, InferenceScheduler::Lane::Tts, InferenceScheduler::Priority::Low,
        "Qwen3TtsSynth", tsfn,
        [handle, text, language, speaker, greedy](const InferenceScheduler::TaskContext& ctx, napi_threadsafe_function cb) {
            offline_ai::Qwen3TtsResult r;
            if (ctx.cancelled) {
                r.cancelled = true;
                return r;
            }
            auto box = g_qwen3tts.get(handle);
            if (!box || !box->engine) {
                r.error = "Invalid Qwen3-TTS handle";
                return r;
            }
            box->cancel_flag.store(false, std::memory_order_relaxed);
            offline_ai::Qwen3TtsOptions opts;
            if (greedy) {
                opts.do_sample = false;
                opts.subtalker_do_sample = false;
            }
            offline_ai::Qwen3TtsChunkCallback on_chunk;
            if (cb) {
                on_chunk = [cb, &box](const float* pcm, size_t n, int cidx, bool is_final) -> bool {
                    if (box->cancel_flag.load(std::memory_order_relaxed)) return false;
                    auto* p = new PcmChunkPayload();
                    p->chunk_index = cidx;
                    p->is_final = is_final;
                    if (pcm && n > 0) {
                        p->pcm.resize(n);
                        for (size_t i = 0; i < n; ++i) {
                            float v = pcm[i];
                            if (v > 1.0f) v = 1.0f;
                            else if (v < -1.0f) v = -1.0f;
                            p->pcm[i] = static_cast<int16_t>(std::lrintf(v * 32767.0f));
                        }
                    }
                    napi_call_threadsafe_function(cb, p, napi_tsfn_nonblocking);
                    return true;
                };
            }
            return box->engine->synthesize_stream(text, language, speaker, opts, on_chunk, &box->cancel_flag, false);
        },
        [](napi_env e, const offline_ai::Qwen3TtsResult& r) -> napi_value {
            napi_value obj = nullptr;
            napi_create_object(e, &obj);
            set_i64(e, obj, "sampleRate", r.sample_rate);
            set_i64(e, obj, "textTokens", r.text_tokens);
            set_i64(e, obj, "numFrames", r.num_frames);
            set_i64(e, obj, "numSamples", r.num_samples);
            set_i64(e, obj, "prefillMs", r.prefill_ms);
            set_i64(e, obj, "talkerMs", r.talker_ms);
            set_i64(e, obj, "codePredictorMs", r.code_predictor_ms);
            set_i64(e, obj, "decoderMs", r.decoder_ms);
            set_i64(e, obj, "firstChunkMs", r.first_chunk_ms);
            set_i64(e, obj, "totalMs", r.total_ms);
            set_bool(e, obj, "cancelled", r.cancelled);
            set_str(e, obj, "backend", r.backend);
            set_str(e, obj, "errorMessage", r.error);
            return obj;
        }
    );
}

napi_value CancelQwen3Tts(napi_env env, napi_callback_info info) {
    size_t argc = 1;
    napi_value args[1] = {nullptr};
    napi_get_cb_info(env, info, &argc, args, nullptr, nullptr);
    int64_t handle = 0;
    if (argc >= 1) napi_get_value_int64(env, args[0], &handle);
    if (auto box = g_qwen3tts.get(handle)) {
        box->cancel_flag.store(true, std::memory_order_relaxed);
    }
    napi_value undef = nullptr;
    napi_get_undefined(env, &undef);
    return undef;
}

napi_value SetQwen3TtsThreads(napi_env env, napi_callback_info info) {
    size_t argc = 3;
    napi_value args[3] = {nullptr};
    napi_get_cb_info(env, info, &argc, args, nullptr, nullptr);
    int64_t handle = 0;
    int32_t dec_t = 4, pf_t = 4;
    if (argc >= 1) napi_get_value_int64(env, args[0], &handle);
    if (argc >= 2) napi_get_value_int32(env, args[1], &dec_t);
    if (argc >= 3) napi_get_value_int32(env, args[2], &pf_t);
    if (auto box = g_qwen3tts.get(handle)) {
        if (box->engine) box->engine->set_threads(dec_t, pf_t);
    }
    napi_value undef = nullptr;
    napi_get_undefined(env, &undef);
    return undef;
}

napi_value ReleaseQwen3Tts(napi_env env, napi_callback_info info) {
    return release_handle_impl(env, info, [](int64_t id) {
        if (auto box = g_qwen3tts.get(id)) {
            box->cancel_flag.store(true, std::memory_order_relaxed);
        }
        g_qwen3tts.erase(id);
    });
}

// --- 5. Runtime Performance & Scheduler Telemetry ---

napi_value GetPerfSnapshot(napi_env env, napi_callback_info /*info*/) {
    const auto perf = offline_ai::read_process_perf_snapshot();
    const auto st = InferenceScheduler::instance().stats();
    napi_value obj = nullptr;
    napi_create_object(env, &obj);
    set_i64(env, obj, "wallMs", perf.wall_ms);
    set_i64(env, obj, "procCpuMs", perf.proc_cpu_ms);
    set_i64(env, obj, "rssKb", perf.rss_kb);
    set_i64(env, obj, "schedSubmitted", static_cast<int64_t>(st.submitted));
    set_i64(env, obj, "schedCompleted", static_cast<int64_t>(st.completed));
    set_i64(env, obj, "schedCancelled", static_cast<int64_t>(st.cancelled));
    set_i64(env, obj, "schedMaxWaitMs", st.max_queue_wait_ms);
    set_i64(env, obj, "schedAsrDepth", st.asr_queue_depth);
    set_i64(env, obj, "schedTranslateDepth", st.translate_queue_depth);
    set_i64(env, obj, "schedNpuDepth", st.npu_queue_depth);
    return obj;
}

napi_value InitModule(napi_env env, napi_value exports) {
    offline_ai::register_ohos_platform_hooks();
    napi_property_descriptor desc[] = {
        {"initVadAsync", nullptr, InitVadAsync, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"vadAcceptFrame", nullptr, VadAcceptFrame, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"vadConfigure", nullptr, VadConfigure, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"vadReset", nullptr, VadReset, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"releaseVad", nullptr, ReleaseVad, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"initSegmenterAsync", nullptr, InitSegmenterAsync, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"segmentTurnsAsync", nullptr, SegmentTurnsAsync, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"releaseSegmenter", nullptr, ReleaseSegmenter, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"initQwen3AsrAsync", nullptr, InitQwen3AsrAsync, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"recognizeQwen3AsrStreamAsync", nullptr, RecognizeQwen3AsrStreamAsync, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"asrStreamBeginAsync", nullptr, AsrStreamBeginAsync, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"asrStreamStepAsync", nullptr, AsrStreamStepAsync, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"asrStreamCommitPrefixAsync", nullptr, AsrStreamCommitPrefixAsync, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"asrStreamResetAsync", nullptr, AsrStreamResetAsync, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"setAsrThreads", nullptr, SetAsrThreads, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"releaseQwen3Asr", nullptr, ReleaseQwen3Asr, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"initSpeakerAsync", nullptr, InitSpeakerAsync, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"extractSpeakerMaskedAsync", nullptr, ExtractSpeakerMaskedAsync, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"releaseSpeaker", nullptr, ReleaseSpeaker, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"initTranslatorAsync", nullptr, InitTranslatorAsync, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"translateStreamAsync", nullptr, TranslateStreamAsync, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"setTranslatorThreads", nullptr, SetTranslatorThreads, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"clearTranslatorCache", nullptr, ClearTranslatorCache, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"releaseTranslator", nullptr, ReleaseTranslator, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"initQwen3TtsAsync", nullptr, InitQwen3TtsAsync, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"synthesizeQwen3TtsStreamAsync", nullptr, SynthesizeQwen3TtsStreamAsync, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"cancelQwen3Tts", nullptr, CancelQwen3Tts, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"setQwen3TtsThreads", nullptr, SetQwen3TtsThreads, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"releaseQwen3Tts", nullptr, ReleaseQwen3Tts, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"getPerfSnapshot", nullptr, GetPerfSnapshot, nullptr, nullptr, nullptr, napi_default, nullptr},
    };
    napi_define_properties(env, exports, sizeof(desc) / sizeof(desc[0]), desc);
    return exports;
}

napi_module g_offline_ai_module = {
    1,
    0,
    nullptr,
    InitModule,
    "offline_ai_napi",
    nullptr,
    {0}
};

}  // namespace

extern "C" __attribute__((constructor)) void RegisterOfflineAiNapiModule(void) {
    napi_module_register(&g_offline_ai_module);
}
