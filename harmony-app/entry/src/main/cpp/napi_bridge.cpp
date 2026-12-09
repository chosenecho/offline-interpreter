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

#include "campp_engine.h"
#include "funasr_engine.h"
#include "qwen3_asr_engine.h"
#include "segmenter_engine.h"
#include "translator_engine.h"

namespace {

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

HandleRegistry<offline_ai::LocalSegmenterEngine> g_segmenters;
HandleRegistry<offline_ai::FunAsrEngine> g_funasrs;
HandleRegistry<offline_ai::CamppEngine> g_speakers;
HandleRegistry<offline_ai::TranslatorEngine> g_translators;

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

// Generic async work helper: eliminates repetitive struct/execute/complete boilerplate
template <typename ResultT>
struct AsyncJob {
    napi_async_work work = nullptr;
    napi_deferred deferred = nullptr;
    napi_threadsafe_function tsfn = nullptr;
    std::function<ResultT(napi_threadsafe_function)> run;
    std::function<napi_value(napi_env, const ResultT&)> to_js;
    ResultT result;
};

template <typename ResultT>
napi_value queue_async(
    napi_env env,
    const char* name,
    napi_threadsafe_function tsfn,
    std::function<ResultT(napi_threadsafe_function)> run,
    std::function<napi_value(napi_env, const ResultT&)> to_js
) {
    auto* job = new AsyncJob<ResultT>();
    job->tsfn = tsfn;
    job->run = std::move(run);
    job->to_js = std::move(to_js);

    napi_value promise = nullptr;
    napi_create_promise(env, &job->deferred, &promise);
    napi_value res_name = nullptr;
    napi_create_string_utf8(env, name, NAPI_AUTO_LENGTH, &res_name);

    auto exec_cb = [](napi_env /*e*/, void* data) {
        auto* j = static_cast<AsyncJob<ResultT>*>(data);
        j->result = j->run(j->tsfn);
    };
    auto done_cb = [](napi_env e, napi_status /*st*/, void* data) {
        auto* j = static_cast<AsyncJob<ResultT>*>(data);
        if (j->tsfn) {
            napi_release_threadsafe_function(j->tsfn, napi_tsfn_release);
            j->tsfn = nullptr;
        }
        napi_value js_val = j->to_js(e, j->result);
        napi_resolve_deferred(e, j->deferred, js_val);
        napi_delete_async_work(e, j->work);
        delete j;
    };

    napi_create_async_work(env, nullptr, res_name, exec_cb, done_cb, job, &job->work);
    napi_queue_async_work(env, job->work);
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

// --- 1. Local Neural Segmenter ---

napi_value InitSegmenterAsync(napi_env env, napi_callback_info info) {
    size_t argc = 2;
    napi_value args[2] = {nullptr};
    napi_get_cb_info(env, info, &argc, args, nullptr, nullptr);
    const std::string onnx_path = argc >= 1 ? read_str(env, args[0]) : "";
    int32_t threads = 2;
    if (argc >= 2) napi_get_value_int32(env, args[1], &threads);

    struct Out { int64_t handle = 0; std::string backend; std::string err; };
    return queue_async<Out>(
        env, "InitSegmenter", nullptr,
        [onnx_path, threads](napi_threadsafe_function) -> Out {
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

    return queue_async<offline_ai::SegmentTurnsResult>(
        env, "SegmentTurns", nullptr,
        [handle, samples = std::move(samples), sample_rate, streaming_probe](napi_threadsafe_function) {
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

// --- 2. Fun-ASR-MLT-Nano ---

napi_value InitFunAsrAsync(napi_env env, napi_callback_info info) {
    size_t argc = 4;
    napi_value args[4] = {nullptr};
    napi_get_cb_info(env, info, &argc, args, nullptr, nullptr);
    const std::string enc_path = argc >= 1 ? read_str(env, args[0]) : "";
    const std::string llm_path = argc >= 2 ? read_str(env, args[1]) : "";
    int32_t dec_t = 4;
    int32_t pf_t = 4;
    if (argc >= 3) napi_get_value_int32(env, args[2], &dec_t);
    if (argc >= 4) napi_get_value_int32(env, args[3], &pf_t);

    struct Out { int64_t handle = 0; std::string enc; std::string llm; std::string err; };
    return queue_async<Out>(
        env, "InitFunAsr", nullptr,
        [enc_path, llm_path, dec_t, pf_t](napi_threadsafe_function) -> Out {
            Out o;
            auto eng = std::make_shared<offline_ai::FunAsrEngine>();
            if (eng->init(enc_path, llm_path, dec_t, pf_t, o.err)) {
                o.enc = eng->encoder_backend();
                o.llm = eng->llm_backend();
                o.handle = g_funasrs.insert(std::move(eng));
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

napi_value RecognizeFunAsrStreamAsync(napi_env env, napi_callback_info info) {
    size_t argc = 6;
    napi_value args[6] = {nullptr};
    napi_get_cb_info(env, info, &argc, args, nullptr, nullptr);
    int64_t handle = 0;
    std::vector<float> samples;
    std::string locked_lang;
    std::string hotwords;
    bool use_itn = true;
    if (argc >= 1) napi_get_value_int64(env, args[0], &handle);
    if (argc >= 2) read_typedarray<float>(env, args[1], napi_float32_array, samples);
    if (argc >= 3) locked_lang = read_str(env, args[2]);
    if (argc >= 4) hotwords = read_str(env, args[3]);
    if (argc >= 5) napi_get_value_bool(env, args[4], &use_itn);
    napi_threadsafe_function tsfn = argc >= 6 ? make_optional_token_tsfn(env, args[5], "FunAsrToken") : nullptr;

    return queue_async<offline_ai::FunAsrResult>(
        env, "RecognizeFunAsr", tsfn,
        [handle, samples = std::move(samples), locked_lang, hotwords, use_itn](napi_threadsafe_function cb) {
            auto eng = g_funasrs.get(handle);
            if (!eng) {
                offline_ai::FunAsrResult r;
                r.error = "Invalid Fun-ASR handle";
                return r;
            }
            std::function<void(const std::string&)> on_tok;
            if (cb) {
                on_tok = [cb](const std::string& chunk) {
                    napi_call_threadsafe_function(cb, new std::string(chunk), napi_tsfn_nonblocking);
                };
            }
            return eng->recognize(samples.data(), samples.size(), locked_lang, hotwords, use_itn, on_tok);
        },
        [](napi_env e, const offline_ai::FunAsrResult& r) -> napi_value {
            napi_value obj = nullptr;
            napi_create_object(e, &obj);
            set_str(e, obj, "text", r.text);
            set_i64(e, obj, "encoderMs", r.encoder_ms);
            set_i64(e, obj, "decodeMs", r.decode_ms);
            set_i64(e, obj, "genTokens", r.gen_tokens);
            set_i64(e, obj, "latencyMs", r.latency_ms);
            set_str(e, obj, "backend", r.backend);
            set_str(e, obj, "errorMessage", r.error);
            return obj;
        }
    );
}

napi_value ReleaseFunAsr(napi_env env, napi_callback_info info) {
    return release_handle_impl(env, info, [](int64_t id) { g_funasrs.erase(id); });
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
    return queue_async<Out>(
        env, "InitSpeaker", nullptr,
        [model_path, cache_dir, use_npu, threads](napi_threadsafe_function) -> Out {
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

    return queue_async<offline_ai::SpeakerExtractResult>(
        env, "ExtractSpeakerMasked", nullptr,
        [handle, samples = std::move(samples), clean_mask = std::move(clean_mask), frame_hop, sample_rate](napi_threadsafe_function) {
            auto eng = g_speakers.get(handle);
            if (!eng) {
                offline_ai::SpeakerExtractResult r;
                r.error = "Invalid speaker handle";
                return r;
            }
            const uint8_t* mask_ptr = clean_mask.empty() ? nullptr : clean_mask.data();
            return eng->extract_masked(samples.data(), samples.size(), mask_ptr, clean_mask.size(), frame_hop, sample_rate);
        },
        [](napi_env e, const offline_ai::SpeakerExtractResult& r) -> napi_value {
            napi_value obj = nullptr;
            napi_create_object(e, &obj);
            napi_set_named_property(e, obj, "embedding", make_f32_array(e, r.embedding));
            set_f64(e, obj, "cleanDurationSec", r.clean_duration_sec);
            set_bool(e, obj, "lowQuality", r.low_quality);
            set_i64(e, obj, "latencyMs", r.latency_ms);
            set_str(e, obj, "backend", r.backend);
            set_str(e, obj, "errorMessage", r.error);
            return obj;
        }
    );
}

napi_value ReleaseSpeaker(napi_env env, napi_callback_info info) {
    return release_handle_impl(env, info, [](int64_t id) { g_speakers.erase(id); });
}

// --- 4. Hy-MT3 Translator ---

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
    return queue_async<Out>(
        env, "InitTranslator", nullptr,
        [gguf_path, dec_t, pf_t, ctx_len](napi_threadsafe_function) -> Out {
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

    return queue_async<offline_ai::TranslateResult>(
        env, "TranslateStream", tsfn,
        [handle, prompt, temp, max_tokens](napi_threadsafe_function cb) {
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
            return eng->translate(prompt, static_cast<float>(temp), max_tokens, on_tok);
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
            set_str(e, obj, "backend", r.backend);
            set_str(e, obj, "errorMessage", r.error);
            return obj;
        }
    );
}

napi_value ReleaseTranslator(napi_env env, napi_callback_info info) {
    return release_handle_impl(env, info, [](int64_t id) { g_translators.erase(id); });
}

// Qwen3-ASR: reserve each JS operation before dispatch. Distinct sessions can queue
// independently; two writes to the same cumulative stream must never race/reorder.
using QEngine = offline_ai::QwenAsrEngine;
using QSession = offline_ai::QwenAsrSession;
using QResult = offline_ai::QwenAsrResult;
HandleRegistry<QEngine> g_qwen_engines;
HandleRegistry<QSession> g_qwen_sessions;

napi_value qwen_result(napi_env env,const QResult& result) {
    napi_value obj = nullptr;
    napi_create_object(env,&obj);
    set_str(env,obj,"text",result.text);
    set_str(env,obj,"language",result.language);
    set_str(env,obj,"errorMessage",result.error);
    return obj;
}

void reject_qwen(napi_env env,napi_deferred target,const std::string& message) {
    napi_value text = nullptr, error = nullptr;
    napi_create_string_utf8(env,message.data(),message.size(),&text);
    napi_create_error(env,nullptr,text,&error);
    napi_reject_deferred(env,target,error);
}

template<class Result>
napi_value qwen_async(napi_env env,const char* name,std::shared_ptr<QSession> reserved,
                      std::function<Result()> run,std::function<napi_value(napi_env,const Result&)> convert) {
    struct Job {
        std::shared_ptr<QSession> reserved;
        std::function<Result()> run;
        std::function<napi_value(napi_env,const Result&)> convert;
        napi_deferred deferred = nullptr;
        napi_async_work work = nullptr;
        Result result{};
        std::string error;
        void unlock() { if (reserved) { reserved->unreserve(); reserved.reset(); } }
        ~Job() { unlock(); }
    };
    auto job = std::make_unique<Job>();
    job->reserved = std::move(reserved);
    job->run = std::move(run);
    job->convert = std::move(convert);
    napi_value promise = nullptr, resource = nullptr;
    if (napi_create_promise(env,&job->deferred,&promise) != napi_ok) {
        napi_throw_error(env,nullptr,"Cannot create Qwen3-ASR promise");
        return nullptr;
    }
    auto exec = [](napi_env,void* data) {
        auto* j = static_cast<Job*>(data);
        try { j->result = j->run(); }
        catch (const std::exception& e) { j->error = e.what(); }
        catch (...) { j->error = "Unhandled Qwen3-ASR native failure"; }
    };
    auto done = [](napi_env e,napi_status status,void* data) {
        std::unique_ptr<Job> j(static_cast<Job*>(data));
        j->unlock();
        if (status != napi_ok) reject_qwen(e,j->deferred,"Qwen3-ASR work cancelled");
        else if (!j->error.empty()) reject_qwen(e,j->deferred,j->error);
        else {
            try { napi_resolve_deferred(e,j->deferred,j->convert(e,j->result)); }
            catch (const std::exception& ex) { reject_qwen(e,j->deferred,ex.what()); }
        }
        napi_delete_async_work(e,j->work);
    };
    if (napi_create_string_utf8(env,name,NAPI_AUTO_LENGTH,&resource) != napi_ok ||
        napi_create_async_work(env,nullptr,resource,exec,done,job.get(),&job->work) != napi_ok ||
        napi_queue_async_work(env,job->work) != napi_ok) {
        if (job->work) napi_delete_async_work(env,job->work);
        reject_qwen(env,job->deferred,"Cannot schedule Qwen3-ASR work");
        return promise;
    }
    job.release();
    return promise;
}

napi_value InitQwen3AsrAsync(napi_env env,napi_callback_info info) {
    size_t argc = 2;
    napi_value args[2]{};
    napi_get_cb_info(env,info,&argc,args,nullptr,nullptr);
    std::string model = argc >= 1 ? read_str(env,args[0]) : "";
    std::string projector = argc >= 2 ? read_str(env,args[1]) : "";
    struct Loaded { std::shared_ptr<QEngine> engine; std::string error; };
    return qwen_async<Loaded>(env,"InitQwen3Asr",nullptr,[model,projector]() {
        Loaded o;
        o.engine = QEngine::load(model,projector,o.error);
        return o;
    },[](napi_env e,const Loaded& r) {
        napi_value obj = nullptr;
        napi_create_object(e,&obj);
        set_i64(e,obj,"handle",r.engine ? g_qwen_engines.insert(r.engine) : 0);
        set_str(e,obj,"errorMessage",r.error);
        return obj;
    });
}
napi_value StartQwen3AsrSession(napi_env env,napi_callback_info info) {
    size_t argc = 3;
    napi_value args[3]{};
    napi_get_cb_info(env,info,&argc,args,nullptr,nullptr);
    int64_t engine = 0, id = 0;
    if (argc == 3 && napi_get_value_int64(env,args[0],&engine) == napi_ok) {
        auto session = QSession::start(g_qwen_engines.get(engine),read_str(env,args[1]),read_str(env,args[2]));
        if (session) id = g_qwen_sessions.insert(std::move(session));
    }
    napi_value result = nullptr;
    napi_create_int64(env,id,&result);
    return result;
}
bool read_qwen_audio(napi_env env,napi_value input,std::vector<float>& dst) {
    napi_typedarray_type type;
    void* data = nullptr;
    size_t reported = 0, offset = 0, bytes = 0;
    napi_value buffer = nullptr, length = nullptr;
    uint32_t count = 0;
    void* base = nullptr;
    // Use the JS element count, not OHOS's ABI-dependent typedarray length. Respect subarray offset.
    if (napi_get_typedarray_info(env,input,&type,&reported,&data,&buffer,&offset) != napi_ok ||
        type != napi_float32_array || napi_get_named_property(env,input,"length",&length) != napi_ok ||
        napi_get_value_uint32(env,length,&count) != napi_ok ||
        napi_get_arraybuffer_info(env,buffer,&base,&bytes) != napi_ok || offset > bytes ||
        count > (bytes-offset)/sizeof(float) || (count && !data)) return false;
    if (count) {
        const float* ptr = static_cast<const float*>(data);
        dst.assign(ptr,ptr+count);
    }
    return true;
}
napi_value FeedQwen3AsrAsync(napi_env env,napi_callback_info info) {
    size_t argc = 2;
    napi_value args[2]{};
    napi_get_cb_info(env,info,&argc,args,nullptr,nullptr);
    int64_t handle = 0;
    if (argc >= 1) napi_get_value_int64(env,args[0],&handle);
    auto session = g_qwen_sessions.get(handle);
    std::string err;
    std::vector<float> pcm;
    if (!session) err = "Invalid Qwen3-ASR session handle";
    else if (argc != 2 || !read_qwen_audio(env,args[1],pcm)) err = "Qwen3-ASR feed requires a mono Float32Array";
    else if (!session->reserve()) err = "Qwen3-ASR feed/finish already in progress";
    using Results = std::vector<QResult>;
    return qwen_async<Results>(env,"FeedQwen3Asr",err.empty() ? session : nullptr,
        [session,pcm=std::move(pcm),err]() {
            return err.empty() ? session->feed(pcm) : Results{{{}, {}, err}};
        },[](napi_env e,const Results& r) {
            napi_value list = nullptr;
            napi_create_array_with_length(e,r.size(),&list);
            for (uint32_t i = 0; i < r.size(); ++i) napi_set_element(e,list,i,qwen_result(e,r[i]));
            return list;
        });
}
napi_value FinishQwen3AsrAsync(napi_env env,napi_callback_info info) {
    size_t argc = 1;
    napi_value arg = nullptr;
    napi_get_cb_info(env,info,&argc,&arg,nullptr,nullptr);
    int64_t handle = 0;
    if (argc == 1) napi_get_value_int64(env,arg,&handle);
    auto session = g_qwen_sessions.get(handle);
    std::string err;
    if (!session) err = "Invalid Qwen3-ASR session handle";
    else if (!session->reserve()) err = "Qwen3-ASR feed/finish already in progress";
    return qwen_async<QResult>(env,"FinishQwen3Asr",err.empty() ? session : nullptr,
        [session,err]() { return err.empty() ? session->finish() : QResult{{}, {}, err}; },qwen_result);
}
napi_value ReleaseQwen3AsrSession(napi_env env,napi_callback_info info) {
    return release_handle_impl(env,info,[](int64_t id) {
        auto s = g_qwen_sessions.get(id);
        if (s) s->cancel();
        g_qwen_sessions.erase(id);
    });
}
napi_value ReleaseQwen3Asr(napi_env env,napi_callback_info info) {
    return release_handle_impl(env,info,[](int64_t id) {
        auto e = g_qwen_engines.get(id);
        if (e) e->cancel();
        g_qwen_engines.erase(id);
    });
}

napi_value InitModule(napi_env env, napi_value exports) {
    napi_property_descriptor desc[] = {
        {"initQwen3AsrAsync", nullptr, InitQwen3AsrAsync, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"startQwen3AsrSession", nullptr, StartQwen3AsrSession, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"feedQwen3AsrAsync", nullptr, FeedQwen3AsrAsync, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"finishQwen3AsrAsync", nullptr, FinishQwen3AsrAsync, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"releaseQwen3AsrSession", nullptr, ReleaseQwen3AsrSession, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"releaseQwen3Asr", nullptr, ReleaseQwen3Asr, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"initSegmenterAsync", nullptr, InitSegmenterAsync, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"segmentTurnsAsync", nullptr, SegmentTurnsAsync, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"releaseSegmenter", nullptr, ReleaseSegmenter, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"initFunAsrAsync", nullptr, InitFunAsrAsync, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"recognizeFunAsrStreamAsync", nullptr, RecognizeFunAsrStreamAsync, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"releaseFunAsr", nullptr, ReleaseFunAsr, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"initSpeakerAsync", nullptr, InitSpeakerAsync, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"extractSpeakerMaskedAsync", nullptr, ExtractSpeakerMaskedAsync, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"releaseSpeaker", nullptr, ReleaseSpeaker, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"initTranslatorAsync", nullptr, InitTranslatorAsync, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"translateStreamAsync", nullptr, TranslateStreamAsync, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"releaseTranslator", nullptr, ReleaseTranslator, nullptr, nullptr, nullptr, napi_default, nullptr},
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
