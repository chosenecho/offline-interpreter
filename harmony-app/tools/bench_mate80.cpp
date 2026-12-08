// Standalone Mate 80 Pro (Kirin 9030 Pro) native benchmark & accuracy verifier:
//   1. Probes getauxval (fp16/dotprod/i8mm/bf16), NNRt HIAI_F NPU, CANN LLM, Vulkan, ORT.
//   2. Verifies Fun-ASR-MLT-Nano-2512 (C++ Fbank + LFR + encoder_adaptor + Qwen3-0.6B llama.cpp embd)
//      on real 16kHz mono PCM WAV files (zh/en/ja/ko/yue) with exact Encoder/Prefill/Decode timings.
//   3. Benchmarks Hy-MT3-1.8B GGUF translation (prefill ms, decode tok/s, total ms) across thread configs.
//   4. Benchmarks CAM++ 3.0s fixed window speaker embedding extraction.
//
// Usage:
//   ./bench_mate80 --probe
//   ./bench_mate80 --funasr <funasr_dir> <qwen3.gguf> <wav1.wav> [wav2.wav ...] [--threads 4] [--batch-threads 6]
//   ./bench_mate80 --mt <hy-mt3.gguf> [--threads 4] [--batch-threads 6] [--ngl 0]
//   ./bench_mate80 --campp <campp.onnx> <wav.wav> [--threads 2]

#include <chrono>
#include <cmath>
#include <cstdint>
#include <cstdio>
#include <cstring>
#include <dlfcn.h>
#include <fstream>
#include <iostream>
#include <string>
#include <vector>

#if defined(__aarch64__)
#include <sys/auxv.h>
#ifndef HWCAP_FPHP
#define HWCAP_FPHP (1 << 9)
#endif
#ifndef HWCAP_ASIMDHP
#define HWCAP_ASIMDHP (1 << 10)
#endif
#ifndef HWCAP_ASIMDDP
#define HWCAP_ASIMDDP (1 << 20)
#endif
#ifndef HWCAP2_I8MM
#define HWCAP2_I8MM (1 << 13)
#endif
#ifndef HWCAP2_BF16
#define HWCAP2_BF16 (1 << 14)
#endif
#ifndef HWCAP2_SVE2
#define HWCAP2_SVE2 (1 << 1)
#endif
#endif

#include "llama.h"
#include "audio_dsp.h"
#include "cann_llm_bridge.h"
#include "nnrt_omc_runner.h"
#include "ort_dyn_runner.h"

static bool load_wav_16k_mono(const std::string& path, std::vector<float>& out_pcm) {
    std::ifstream f(path, std::ios::binary);
    if (!f) return false;
    char hdr[12];
    f.read(hdr, 12);
    if (!f || std::memcmp(hdr, "RIFF", 4) != 0 || std::memcmp(hdr + 8, "WAVE", 4) != 0) return false;
    uint16_t audio_fmt = 0, channels = 0, bits = 0;
    uint32_t sample_rate = 0;
    while (f) {
        char id[4];
        uint32_t sz = 0;
        f.read(id, 4);
        f.read(reinterpret_cast<char*>(&sz), 4);
        if (!f) break;
        if (std::memcmp(id, "fmt ", 4) == 0) {
            std::vector<uint8_t> buf(sz);
            f.read(reinterpret_cast<char*>(buf.data()), sz);
            if (sz >= 16) {
                std::memcpy(&audio_fmt, buf.data() + 0, 2);
                std::memcpy(&channels, buf.data() + 2, 2);
                std::memcpy(&sample_rate, buf.data() + 4, 4);
                std::memcpy(&bits, buf.data() + 14, 2);
            }
        } else if (std::memcmp(id, "data", 4) == 0) {
            if (audio_fmt == 1 && bits == 16 && channels >= 1) {
                const size_t n_frames = sz / (2 * channels);
                std::vector<int16_t> raw(n_frames * channels);
                f.read(reinterpret_cast<char*>(raw.data()), static_cast<std::streamsize>(raw.size() * 2));
                out_pcm.resize(n_frames);
                for (size_t i = 0; i < n_frames; ++i) {
                    out_pcm[i] = static_cast<float>(raw[i * channels]) / 32768.0f;
                }
                return true;
            }
            return false;
        } else {
            f.seekg(sz, std::ios::cur);
        }
    }
    return false;
}

static void run_probe() {
    printf("=== Mate 80 Pro (Kirin 9030 Pro) Hardware Probe ===\n");
#if defined(__aarch64__)
    const unsigned long hw1 = getauxval(AT_HWCAP);
    const unsigned long hw2 = getauxval(AT_HWCAP2);
    printf("Arch: aarch64\n");
    printf("AT_HWCAP : 0x%lx (fphp=%d asimdhp=%d asimddp/dotprod=%d)\n",
           hw1,
           (hw1 & HWCAP_FPHP) ? 1 : 0,
           (hw1 & HWCAP_ASIMDHP) ? 1 : 0,
           (hw1 & HWCAP_ASIMDDP) ? 1 : 0);
    printf("AT_HWCAP2: 0x%lx (i8mm=%d bf16=%d sve2=%d)\n",
           hw2,
           (hw2 & HWCAP2_I8MM) ? 1 : 0,
           (hw2 & HWCAP2_BF16) ? 1 : 0,
           (hw2 & HWCAP2_SVE2) ? 1 : 0);
#else
    printf("Arch: non-aarch64\n");
#endif
    auto hiai = offline_ai::NnrtOmcRunner::probe_hiai_device();
    printf("NNRt/HiAI NPU: available=%d id=%zu name=%s\n",
           hiai.available ? 1 : 0, hiai.device_id, hiai.device_name.c_str());
    printf("CANN LLM lib : %s\n", offline_ai::CannLlmBridge::is_library_available() ? "AVAILABLE" : "NOT FOUND");
    printf("ORT dyn lib  : %s\n", offline_ai::OrtDynRunner::is_library_available() ? "AVAILABLE" : "NOT FOUND");
    void* vk = dlopen("libvulkan.so", RTLD_LAZY);
    printf("Vulkan lib   : %s\n", vk ? "AVAILABLE" : "NOT FOUND");
    if (vk) dlclose(vk);
}

static std::vector<llama_token> tokenize_str(const llama_vocab* vocab, const std::string& text, bool add_bos) {
    int32_t n = llama_tokenize(vocab, text.c_str(), static_cast<int32_t>(text.size()), nullptr, 0, add_bos, true);
    if (n < 0) n = -n;
    std::vector<llama_token> out(static_cast<size_t>(n));
    int32_t actual = llama_tokenize(vocab, text.c_str(), static_cast<int32_t>(text.size()), out.data(), n, add_bos, true);
    if (actual < 0) return {};
    out.resize(static_cast<size_t>(actual));
    return out;
}

static int run_funasr_bench(
    const std::string& enc_onnx,
    const std::string& llm_gguf,
    const std::vector<std::string>& wavs,
    int decode_threads,
    int prefill_threads,
    int enc_threads
) {
    printf("=== Fun-ASR-MLT-Nano-2512 On-Device Benchmark ===\n");
    printf("Encoder: %s (threads=%d)\n", enc_onnx.c_str(), enc_threads);
    printf("LLM    : %s (decode=%d, prefill=%d)\n", llm_gguf.c_str(), decode_threads, prefill_threads);

    offline_ai::OrtDynRunner enc;
    std::string err;
    auto t0 = std::chrono::steady_clock::now();
    if (!enc.init(enc_onnx, enc_threads, err)) {
        fprintf(stderr, "Encoder init failed: %s\n", err.c_str());
        return 1;
    }
    auto t1 = std::chrono::steady_clock::now();
    printf("Encoder loaded in %lld ms\n",
           static_cast<long long>(std::chrono::duration_cast<std::chrono::milliseconds>(t1 - t0).count()));

    llama_backend_init();
    llama_model_params mp = llama_model_default_params();
    mp.n_gpu_layers = 0;
    llama_model* model = llama_model_load_from_file(llm_gguf.c_str(), mp);
    if (!model) {
        fprintf(stderr, "LLM load failed: %s\n", llm_gguf.c_str());
        return 2;
    }
    const llama_vocab* vocab = llama_model_get_vocab(model);
    const int n_embd = llama_model_n_embd(model);

    llama_context_params cp = llama_context_default_params();
    cp.n_ctx = 1024;
    cp.n_batch = 512;
    cp.n_ubatch = 512;
    cp.n_threads = decode_threads;
    cp.n_threads_batch = prefill_threads;
    cp.embeddings = false;
    llama_context* ctx = llama_init_from_model(model, cp);
    if (!ctx) {
        fprintf(stderr, "llama_init_from_model failed\n");
        llama_model_free(model);
        return 3;
    }
    auto t2 = std::chrono::steady_clock::now();
    printf("LLM loaded in %lld ms (n_embd=%d)\n",
           static_cast<long long>(std::chrono::duration_cast<std::chrono::milliseconds>(t2 - t1).count()),
           n_embd);

    offline_ai::KaldiFbankExtractor fbank{offline_ai::KaldiFbankExtractor::funasr_config()};
    const std::string prefix = "<|im_start|>system\nYou are a helpful assistant.<|im_end|>\n<|im_start|>user\n语音转写：";
    const std::string suffix = "<|im_end|>\n<|im_start|>assistant\n";
    auto prefix_toks = tokenize_str(vocab, prefix, false);
    auto suffix_toks = tokenize_str(vocab, suffix, false);

    for (const auto& wp : wavs) {
        std::vector<float> pcm;
        if (!load_wav_16k_mono(wp, pcm)) {
            printf("[SKIP] failed to read wav: %s\n", wp.c_str());
            continue;
        }
        const double dur_s = static_cast<double>(pcm.size()) / 16000.0;
        auto ts0 = std::chrono::steady_clock::now();

        auto agc = offline_ai::preprocess_utterance_audio(pcm.data(), pcm.size());
        int raw_frames = 0;
        auto fb = fbank.compute(agc.data(), agc.size(), raw_frames);
        int valid_t = 0;
        auto lfr = offline_ai::KaldiFbankExtractor::apply_lfr(fb, raw_frames, 80, 7, 6, valid_t);

        auto ts1 = std::chrono::steady_clock::now();
        std::vector<float> audio_embd;
        int out_t = 0, out_d = 0;
        if (!enc.run_encoder_adaptor(lfr.data(), valid_t, valid_t, audio_embd, out_t, out_d, err)) {
            printf("[ERR] encoder run failed on %s: %s\n", wp.c_str(), err.c_str());
            continue;
        }
        auto ts2 = std::chrono::steady_clock::now();

        llama_memory_clear(llama_get_memory(ctx), true);
        int32_t pos = 0;

        // 1. Prefix tokens
        {
            llama_batch b = llama_batch_init(static_cast<int32_t>(prefix_toks.size()), 0, 1);
            for (size_t i = 0; i < prefix_toks.size(); ++i) {
                b.token[i] = prefix_toks[i];
                b.pos[i] = pos++;
                b.n_seq_id[i] = 1;
                b.seq_id[i][0] = 0;
                b.logits[i] = 0;
            }
            b.n_tokens = static_cast<int32_t>(prefix_toks.size());
            int rc = llama_decode(ctx, b);
            llama_batch_free(b);
            if (rc != 0) { printf("[ERR] prefix decode rc=%d\n", rc); continue; }
        }
        // 2. Audio embeddings (trimmed to valid_t)
        {
            const int use_t = std::min(valid_t, out_t);
            llama_batch b = llama_batch_init(use_t, n_embd, 1);
            std::memcpy(b.embd, audio_embd.data(), static_cast<size_t>(use_t) * static_cast<size_t>(n_embd) * sizeof(float));
            for (int i = 0; i < use_t; ++i) {
                b.pos[i] = pos++;
                b.n_seq_id[i] = 1;
                b.seq_id[i][0] = 0;
                b.logits[i] = 0;
            }
            b.n_tokens = use_t;
            int rc = llama_decode(ctx, b);
            llama_batch_free(b);
            if (rc != 0) { printf("[ERR] embd decode rc=%d\n", rc); continue; }
        }
        // 3. Suffix tokens
        {
            llama_batch b = llama_batch_init(static_cast<int32_t>(suffix_toks.size()), 0, 1);
            for (size_t i = 0; i < suffix_toks.size(); ++i) {
                b.token[i] = suffix_toks[i];
                b.pos[i] = pos++;
                b.n_seq_id[i] = 1;
                b.seq_id[i][0] = 0;
                b.logits[i] = (i + 1 == suffix_toks.size()) ? 1 : 0;
            }
            b.n_tokens = static_cast<int32_t>(suffix_toks.size());
            int rc = llama_decode(ctx, b);
            llama_batch_free(b);
            if (rc != 0) { printf("[ERR] suffix decode rc=%d\n", rc); continue; }
        }
        auto ts3 = std::chrono::steady_clock::now();

        llama_sampler* smpl = llama_sampler_init_greedy();
        std::string text;
        int n_gen = 0;
        for (int step = 0; step < 192; ++step) {
            llama_token tok = llama_sampler_sample(smpl, ctx, -1);
            if (llama_vocab_is_eog(vocab, tok)) break;
            char piece[256];
            int32_t n = llama_token_to_piece(vocab, tok, piece, sizeof(piece), 0, true);
            if (n > 0) text.append(piece, static_cast<size_t>(n));
            n_gen++;
            llama_batch b = llama_batch_init(1, 0, 1);
            b.token[0] = tok;
            b.pos[0] = pos++;
            b.n_seq_id[0] = 1;
            b.seq_id[0][0] = 0;
            b.logits[0] = 1;
            b.n_tokens = 1;
            int rc = llama_decode(ctx, b);
            llama_batch_free(b);
            if (rc != 0) break;
        }
        llama_sampler_free(smpl);
        auto ts4 = std::chrono::steady_clock::now();

        const auto fbank_ms = std::chrono::duration_cast<std::chrono::milliseconds>(ts1 - ts0).count();
        const auto enc_ms = std::chrono::duration_cast<std::chrono::milliseconds>(ts2 - ts1).count();
        const auto prefill_ms = std::chrono::duration_cast<std::chrono::milliseconds>(ts3 - ts2).count();
        const auto dec_ms = std::chrono::duration_cast<std::chrono::milliseconds>(ts4 - ts3).count();
        const auto total_ms = std::chrono::duration_cast<std::chrono::milliseconds>(ts4 - ts0).count();
        const double tps = dec_ms > 0 ? (n_gen * 1000.0 / dec_ms) : 0.0;
        const std::string lid = offline_ai::detect_text_language(text);

        printf("\n[WAV] %s (%.2fs, LFR=%d)\n", wp.c_str(), dur_s, valid_t);
        printf("  Timing : fbank=%lldms | enc=%lldms | prefill=%lldms | dec=%lldms (%d tok, %.1f tok/s) | TOTAL=%lldms (RTF=%.3f)\n",
               static_cast<long long>(fbank_ms),
               static_cast<long long>(enc_ms),
               static_cast<long long>(prefill_ms),
               static_cast<long long>(dec_ms),
               n_gen, tps,
               static_cast<long long>(total_ms),
               (total_ms / 1000.0) / dur_s);
        printf("  LID=%s | Text: %s\n", lid.c_str(), text.c_str());
    }

    llama_free(ctx);
    llama_model_free(model);
    llama_backend_free();
    return 0;
}

static int run_mt_bench(const std::string& gguf, int decode_threads, int prefill_threads, int ngl) {
    printf("=== Hy-MT3-1.8B Translation Benchmark ===\n");
    printf("Model: %s (decode=%d, prefill=%d, ngl=%d)\n", gguf.c_str(), decode_threads, prefill_threads, ngl);
    llama_backend_init();
    llama_model_params mp = llama_model_default_params();
    mp.n_gpu_layers = ngl;
    auto t0 = std::chrono::steady_clock::now();
    llama_model* model = llama_model_load_from_file(gguf.c_str(), mp);
    if (!model) {
        fprintf(stderr, "Failed to load %s\n", gguf.c_str());
        return 1;
    }
    const llama_vocab* vocab = llama_model_get_vocab(model);
    llama_context_params cp = llama_context_default_params();
    cp.n_ctx = 1024;
    cp.n_batch = 512;
    cp.n_threads = decode_threads;
    cp.n_threads_batch = prefill_threads;
    llama_context* ctx = llama_init_from_model(model, cp);
    if (!ctx) {
        llama_model_free(model);
        return 2;
    }
    auto t1 = std::chrono::steady_clock::now();
    printf("Loaded in %lld ms\n",
           static_cast<long long>(std::chrono::duration_cast<std::chrono::milliseconds>(t1 - t0).count()));

    const std::vector<std::string> prompts = {
        "<|im_start|>user\n将以下文本翻译为中文，注意只需要输出翻译后的结果，不要额外解释：\n\nGood afternoon everyone, let us review the offline simultaneous interpretation latency benchmark on HarmonyOS.<|im_end|>\n<|im_start|>assistant\n",
        "<|im_start|>user\n将以下文本翻译为中文，注意只需要输出翻译后的结果，不要额外解释：\n\nOur new hybrid pipeline runs the audio encoder on the Kirin NPU while decoding with KleidiAI on CPU cores.<|im_end|>\n<|im_start|>assistant\n",
        "<|im_start|>user\n将以下文本翻译为中文，注意只需要输出翻译后的结果，不要额外解释：\n\nWe should ship the release candidate on Friday after verifying accuracy across Chinese, English, Japanese, and Korean.<|im_end|>\n<|im_start|>assistant\n"
    };

    for (size_t idx = 0; idx < prompts.size(); ++idx) {
        llama_memory_clear(llama_get_memory(ctx), true);
        auto toks = tokenize_str(vocab, prompts[idx], true);
        auto ts0 = std::chrono::steady_clock::now();
        llama_batch b = llama_batch_get_one(toks.data(), static_cast<int32_t>(toks.size()));
        if (llama_decode(ctx, b) != 0) {
            printf("[ERR] prompt decode failed\n");
            continue;
        }
        auto ts1 = std::chrono::steady_clock::now();
        llama_sampler* smpl = llama_sampler_init_greedy();
        std::string out;
        int n_gen = 0;
        for (int i = 0; i < 128; ++i) {
            llama_token tok = llama_sampler_sample(smpl, ctx, -1);
            if (llama_vocab_is_eog(vocab, tok)) break;
            char piece[256];
            int32_t n = llama_token_to_piece(vocab, tok, piece, sizeof(piece), 0, true);
            if (n > 0) out.append(piece, static_cast<size_t>(n));
            n_gen++;
            llama_batch step = llama_batch_get_one(&tok, 1);
            if (llama_decode(ctx, step) != 0) break;
        }
        llama_sampler_free(smpl);
        auto ts2 = std::chrono::steady_clock::now();
        const auto prefill_ms = std::chrono::duration_cast<std::chrono::milliseconds>(ts1 - ts0).count();
        const auto dec_ms = std::chrono::duration_cast<std::chrono::milliseconds>(ts2 - ts1).count();
        const double pp_tps = prefill_ms > 0 ? (toks.size() * 1000.0 / prefill_ms) : 0.0;
        const double tg_tps = dec_ms > 0 ? (n_gen * 1000.0 / dec_ms) : 0.0;
        printf("[MT #%zu] prompt=%zu tok (%lldms, %.1f tok/s) | gen=%d tok (%lldms, %.1f tok/s) | total=%lldms\n  -> %s\n",
               idx + 1, toks.size(), static_cast<long long>(prefill_ms), pp_tps,
               n_gen, static_cast<long long>(dec_ms), tg_tps,
               static_cast<long long>(prefill_ms + dec_ms),
               out.c_str());
    }

    llama_free(ctx);
    llama_model_free(model);
    llama_backend_free();
    return 0;
}

static int run_campp_bench(const std::string& onnx_path, const std::string& wav_path, int threads) {
    printf("=== CAM++ 3.0s Fixed-Window Benchmark ===\n");
    std::vector<float> pcm;
    if (!load_wav_16k_mono(wav_path, pcm)) {
        fprintf(stderr, "Failed to read wav %s\n", wav_path.c_str());
        return 1;
    }
    offline_ai::OrtDynRunner runner;
    std::string err;
    if (!runner.init(onnx_path, threads, err)) {
        fprintf(stderr, "CAM++ init failed: %s\n", err.c_str());
        return 2;
    }
    offline_ai::KaldiFbankExtractor fbank{offline_ai::KaldiFbankExtractor::campp_config()};
    for (int iter = 0; iter < 3; ++iter) {
        auto t0 = std::chrono::steady_clock::now();
        auto win = offline_ai::extract_speaker_window_3s(pcm.data(), pcm.size());
        int nf = 0;
        auto feat = fbank.compute(win.data(), win.size(), nf);
        std::vector<float> emb;
        if (!runner.run_campp(feat.data(), nf, emb, err)) {
            fprintf(stderr, "CAM++ run failed: %s\n", err.c_str());
            return 3;
        }
        auto t1 = std::chrono::steady_clock::now();
        printf("  iter %d: frames=%d, emb_dim=%zu, latency=%lldms\n",
               iter + 1, nf, emb.size(),
               static_cast<long long>(std::chrono::duration_cast<std::chrono::milliseconds>(t1 - t0).count()));
    }
    return 0;
}

int main(int argc, char** argv) {
    if (argc < 2) {
        run_probe();
        return 0;
    }
    std::string mode = argv[1];
    int decode_threads = 4;
    int prefill_threads = 6;
    int enc_threads = 4;
    int ngl = 0;
    std::vector<std::string> pos;
    for (int i = 2; i < argc; ++i) {
        std::string a = argv[i];
        if (a == "--threads" && i + 1 < argc) decode_threads = std::atoi(argv[++i]);
        else if (a == "--batch-threads" && i + 1 < argc) prefill_threads = std::atoi(argv[++i]);
        else if (a == "--enc-threads" && i + 1 < argc) enc_threads = std::atoi(argv[++i]);
        else if (a == "--ngl" && i + 1 < argc) ngl = std::atoi(argv[++i]);
        else pos.push_back(a);
    }
    if (mode == "--probe") {
        run_probe();
        return 0;
    }
    if (mode == "--funasr" && pos.size() >= 3) {
        std::vector<std::string> wavs(pos.begin() + 2, pos.end());
        return run_funasr_bench(pos[0], pos[1], wavs, decode_threads, prefill_threads, enc_threads);
    }
    if (mode == "--mt" && pos.size() >= 1) {
        return run_mt_bench(pos[0], decode_threads, prefill_threads, ngl);
    }
    if (mode == "--campp" && pos.size() >= 2) {
        return run_campp_bench(pos[0], pos[1], decode_threads);
    }
    fprintf(stderr, "Unknown args.\n");
    return 1;
}
