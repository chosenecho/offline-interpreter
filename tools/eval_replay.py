#!/usr/bin/env python3
"""
Offline Interpreter Replay Benchmark Tool (HarmonyOS Mate 80 Pro).

Subcommands:
  generate  Synthesize 2 deterministic 16kHz mono PCM fixtures + ground-truth *.ref.json
            into tools/replay_fixtures/ using local Windows SAPI + ffmpeg.
  push      Push tools/replay_fixtures/*.pcm (and *.wav) to the connected HarmonyOS device.
  run       Trigger on-device replay via `hdc shell aa start --ps replayFile all`,
            wait for completion, pull *.metrics.json, and score against *.ref.json.
  pull      Pull *.metrics.json from the connected device into tools/replay_results/.
  score     Score local *.metrics.json against *.ref.json (WER, DER, p50/p90 sentence latency,
            prompt leaks, max ASR partial gap, KV cache hits) and optionally diff a baseline.
"""

from __future__ import annotations

import argparse
import itertools
import json
import math
import os
import re
import subprocess
import sys
import tempfile
import time
import wave
from pathlib import Path
from typing import Any

REPO_ROOT = Path(__file__).resolve().parent.parent
FIXTURES_DIR = REPO_ROOT / "tools" / "replay_fixtures"
RESULTS_DIR = REPO_ROOT / "tools" / "replay_results"
DEFAULT_HDC = Path(r"C:\Program Files\Huawei\DevEco Studio\sdk\default\openharmony\toolchains\hdc.exe")
APP_BUNDLE = "com.offline.interpreter"
# Relative path under `hdc shell -b <bundle>` / `hdc file send|recv -b <bundle>`
SANDBOX_REPLAY_DIR = "data/storage/el2/base/haps/entry/files/replay"
SAMPLE_RATE = 16000

LEAK_RE = re.compile(r"(?:前文参考|待翻译文本|仅[作做]语境|参考上面的信息|不需要翻译上文|勿译)")

# Two baseline benchmark scenarios:
# 1) Continuous single-speaker talk with tight 0.30-0.45s inter-sentence pauses (< 1.15s VAD silence),
#    directly measuring the latency drop from whole-turn translation (M1) to sentence-level (M2),
#    plus abbreviation/decimal guards (Dr. Smith, 3.5 percent) and zero prompt leak.
# 2) Two-speaker alternating dialog with tight 0.35-0.50s handoffs, measuring speaker separation DER
#    and verifying no centroid poisoning.
BENCHMARK_SPECS: list[dict[str, Any]] = [
    {
        "stem": "01_single_speaker_talk",
        "description": "Single-speaker continuous English talk (5 sentences, tight 0.30-0.45s pauses)",
        "segments": [
            {
                "speaker": "A",
                "voice_style": "female",
                "pause_before_ms": 400,
                "text": "Harvard just released a new study on artificial intelligence in the workplace.",
            },
            {
                "speaker": "A",
                "voice_style": "female",
                "pause_before_ms": 320,
                "text": "As an engineer, I was truly surprised by what the numbers showed.",
            },
            {
                "speaker": "A",
                "voice_style": "female",
                "pause_before_ms": 360,
                "text": "According to Dr. Smith, productivity dropped by 3.5 percent when teams rushed adoption.",
            },
            {
                "speaker": "A",
                "voice_style": "female",
                "pause_before_ms": 340,
                "text": "I distilled every ounce of research I could find into this short briefing.",
            },
            {
                "speaker": "A",
                "voice_style": "female",
                "pause_before_ms": 320,
                "text": "So let us look closely at how these tools change our daily engineering workflow.",
            },
        ],
    },
    {
        "stem": "02_two_speaker_dialog",
        "description": "Two-speaker alternating English dialog (6 turns, tight 0.35-0.50s handoffs)",
        "segments": [
            {
                "speaker": "A",
                "voice_style": "female",
                "pause_before_ms": 400,
                "text": "Good morning everyone. Let us review our quarterly latency numbers first.",
            },
            {
                "speaker": "B",
                "voice_style": "male_shifted",
                "pause_before_ms": 420,
                "text": "Thanks for hosting. Our offline speech model is much faster after the latest update.",
            },
            {
                "speaker": "A",
                "voice_style": "female",
                "pause_before_ms": 450,
                "text": "That is great news. Did we completely fix the prompt leak issue in the translator?",
            },
            {
                "speaker": "B",
                "voice_style": "male_shifted",
                "pause_before_ms": 400,
                "text": "Yes, switching to pure direct prompts removed every leaked header and boosted cache hits.",
            },
            {
                "speaker": "A",
                "voice_style": "female",
                "pause_before_ms": 480,
                "text": "Perfect. Let us run the full benchmark suite on the phone before shipping.",
            },
            {
                "speaker": "B",
                "voice_style": "male_shifted",
                "pause_before_ms": 420,
                "text": "Agreed. I will push the test recordings right now and check the final report.",
            },
        ],
    },
]


def find_hdc(explicit: str | None) -> str:
    if explicit:
        return explicit
    if DEFAULT_HDC.exists():
        return str(DEFAULT_HDC)
    return "hdc"


def run_cmd(cmd: list[str], check: bool = True) -> subprocess.CompletedProcess[str]:
    proc = subprocess.run(cmd, capture_output=True, text=True, encoding="utf-8", errors="replace")
    if check and proc.returncode != 0:
        raise RuntimeError(f"Command failed ({proc.returncode}): {' '.join(cmd)}\nSTDOUT:\n{proc.stdout}\nSTDERR:\n{proc.stderr}")
    return proc


def detect_serial(hdc: str, explicit: str | None) -> str:
    if explicit:
        return explicit
    proc = run_cmd([hdc, "list", "targets"])
    targets = [line.strip() for line in proc.stdout.splitlines() if line.strip() and "[Empty]" not in line]
    if not targets:
        raise RuntimeError("No connected HarmonyOS device found via `hdc list targets`.")
    return targets[0]


def synthesize_clip_pcm(text: str, voice_style: str, tmp_dir: Path, idx: int) -> bytes:
    """Synthesize English speech via Windows SAPI Zira, then convert to 16kHz s16le mono PCM via ffmpeg.
    For `male_shifted`, apply clean vocal-tract + pitch lowering (asetrate=0.78*sr + atempo=1/0.78)
    so CAM++ sees a genuinely distinct male vocal envelope while ASR accuracy stays near-perfect.
    """
    raw_wav = tmp_dir / f"seg_{idx}_raw.wav"
    out_wav = tmp_dir / f"seg_{idx}_16k.wav"
    escaped = text.replace("'", "''")
    ps_script = (
        "Add-Type -AssemblyName System.Speech; "
        "$s = New-Object System.Speech.Synthesis.SpeechSynthesizer; "
        "$v = $s.GetInstalledVoices() | Where-Object { $_.VoiceInfo.Culture.Name -like 'en*' } | Select-Object -First 1; "
        "if ($v) { $s.SelectVoice($v.VoiceInfo.Name) }; "
        "$s.Rate = 0; "
        f"$s.SetOutputToWaveFile('{str(raw_wav)}'); "
        f"$s.Speak('{escaped}'); "
        "$s.Dispose()"
    )
    run_cmd(["powershell", "-NoProfile", "-Command", ps_script])

    with wave.open(str(raw_wav), "rb") as wf:
        in_sr = wf.getframerate()

    if voice_style == "male_shifted":
        ratio = 0.78
        new_sr = int(round(in_sr * ratio))
        tempo = 1.0 / ratio
        af = (
            f"silenceremove=start_periods=1:start_threshold=-45dB:stop_periods=-1:stop_duration=0.12:stop_threshold=-45dB,"
            f"asetrate={new_sr},atempo={tempo:.4f},aresample={SAMPLE_RATE},volume=0.85"
        )
    else:
        af = (
            f"silenceremove=start_periods=1:start_threshold=-45dB:stop_periods=-1:stop_duration=0.12:stop_threshold=-45dB,"
            f"aresample={SAMPLE_RATE},volume=0.85"
        )

    run_cmd(["ffmpeg", "-y", "-loglevel", "error", "-i", str(raw_wav), "-af", af, "-ac", "1", "-ar", str(SAMPLE_RATE), "-c:a", "pcm_s16le", str(out_wav)])
    with wave.open(str(out_wav), "rb") as wf:
        assert wf.getnchannels() == 1 and wf.getsampwidth() == 2 and wf.getframerate() == SAMPLE_RATE
        return wf.readframes(wf.getnframes())


def cmd_generate(_args: argparse.Namespace) -> None:
    FIXTURES_DIR.mkdir(parents=True, exist_ok=True)
    with tempfile.TemporaryDirectory(prefix="replay_tts_") as td:
        tmp_dir = Path(td)
        for spec in BENCHMARK_SPECS:
            stem = spec["stem"]
            pcm_chunks: list[bytes] = []
            ref_sentences: list[dict[str, Any]] = []
            cursor_samples = 0

            for idx, seg in enumerate(spec["segments"]):
                pause_samples = int(round((seg["pause_before_ms"] / 1000.0) * SAMPLE_RATE))
                if pause_samples > 0:
                    pcm_chunks.append(b"\x00\x00" * pause_samples)
                    cursor_samples += pause_samples

                seg_pcm = synthesize_clip_pcm(seg["text"], seg["voice_style"], tmp_dir, idx)
                seg_samples = len(seg_pcm) // 2
                start_ms = int(round((cursor_samples / SAMPLE_RATE) * 1000.0))
                end_ms = int(round(((cursor_samples + seg_samples) / SAMPLE_RATE) * 1000.0))
                pcm_chunks.append(seg_pcm)
                cursor_samples += seg_samples

                ref_sentences.append(
                    {
                        "idx": idx,
                        "speaker": seg["speaker"],
                        "text": seg["text"],
                        "start_ms": start_ms,
                        "end_ms": end_ms,
                    }
                )

            # Add 600ms clean trailing silence inside file (BufferAudioSource adds another 2.4s)
            trail_samples = int(round(0.6 * SAMPLE_RATE))
            pcm_chunks.append(b"\x00\x00" * trail_samples)
            cursor_samples += trail_samples

            pcm_bytes = b"".join(pcm_chunks)
            pcm_path = FIXTURES_DIR / f"{stem}.pcm"
            ref_path = FIXTURES_DIR / f"{stem}.ref.json"
            pcm_path.write_bytes(pcm_bytes)

            total_ms = int(round((cursor_samples / SAMPLE_RATE) * 1000.0))
            ref_payload = {
                "fileName": f"{stem}.pcm",
                "description": spec["description"],
                "sampleRate": SAMPLE_RATE,
                "durationMs": total_ms,
                "expectedSpeakers": len({s["speaker"] for s in ref_sentences}),
                "sentences": ref_sentences,
            }
            ref_path.write_text(json.dumps(ref_payload, indent=2, ensure_ascii=False), encoding="utf-8")
            print(f"[generate] {pcm_path.name}: {total_ms / 1000.0:.2f}s, {len(ref_sentences)} sentences -> {ref_path.name}")


def cmd_push(args: argparse.Namespace) -> None:
    hdc = find_hdc(args.hdc)
    serial = detect_serial(hdc, args.serial)
    audio_files = sorted(list(FIXTURES_DIR.glob("*.pcm")) + list(FIXTURES_DIR.glob("*.wav")))
    if not audio_files:
        raise RuntimeError(f"No .pcm/.wav fixtures found in {FIXTURES_DIR}. Run `generate` first.")
    run_cmd([hdc, "-t", serial, "shell", "-b", APP_BUNDLE, f"mkdir -p {SANDBOX_REPLAY_DIR}"])
    for af in audio_files:
        remote = f"{SANDBOX_REPLAY_DIR}/{af.name}"
        run_cmd([hdc, "-t", serial, "file", "send", "-b", APP_BUNDLE, str(af), remote])
        print(f"[push] {af.name} -> {remote}")
    ls_out = run_cmd([hdc, "-t", serial, "shell", "-b", APP_BUNDLE, f"ls -la {SANDBOX_REPLAY_DIR}"]).stdout
    print(ls_out.strip())


def pull_metrics(hdc: str, serial: str, out_dir: Path) -> list[Path]:
    out_dir.mkdir(parents=True, exist_ok=True)
    ls_proc = run_cmd([hdc, "-t", serial, "shell", "-b", APP_BUNDLE, f"ls {SANDBOX_REPLAY_DIR}"], check=False)
    names = [line.strip() for line in ls_proc.stdout.splitlines() if line.strip().endswith(".metrics.json")]
    pulled: list[Path] = []
    for name in sorted(names):
        dst = out_dir / name
        run_cmd([hdc, "-t", serial, "file", "recv", "-b", APP_BUNDLE, f"{SANDBOX_REPLAY_DIR}/{name}", str(dst)])
        pulled.append(dst)
        print(f"[pull] {name} -> {dst}")
    return pulled


def cmd_pull(args: argparse.Namespace) -> None:
    hdc = find_hdc(args.hdc)
    serial = detect_serial(hdc, args.serial)
    out_dir = Path(args.metrics_dir) if args.metrics_dir else RESULTS_DIR
    pull_metrics(hdc, serial, out_dir)


def cmd_run(args: argparse.Namespace) -> None:
    hdc = find_hdc(args.hdc)
    serial = detect_serial(hdc, args.serial)
    out_dir = Path(args.metrics_dir) if args.metrics_dir else RESULTS_DIR

    # Clear old latest_summary.json so we reliably detect completion of this run
    run_cmd(
        [hdc, "-t", serial, "shell", "-b", APP_BUNDLE, f"rm -f {SANDBOX_REPLAY_DIR}/latest_summary.json {SANDBOX_REPLAY_DIR}/*.metrics.json"],
        check=False,
    )

    filter_name = args.filter or "all"
    target_lang = args.target_lang or "zh"
    print(f"[run] Launching on-device replay (filter={filter_name}, targetLang={target_lang}) on {serial}...")
    run_cmd([
        hdc, "-t", serial, "shell",
        f"aa start -a EntryAbility -b {APP_BUNDLE} --ps replayFile {filter_name} --ps replayTargetLang {target_lang}",
    ])

    timeout_sec = args.timeout
    t0 = time.time()
    while time.time() - t0 < timeout_sec:
        chk = run_cmd(
            [hdc, "-t", serial, "shell", "-b", APP_BUNDLE, f"test -f {SANDBOX_REPLAY_DIR}/latest_summary.json && echo READY"],
            check=False,
        )
        if "READY" in chk.stdout:
            break
        time.sleep(2.0)
    else:
        raise TimeoutError(f"Timed out after {timeout_sec}s waiting for {SANDBOX_REPLAY_DIR}/latest_summary.json")

    pulled = pull_metrics(hdc, serial, out_dir)
    if not pulled:
        raise RuntimeError("Replay finished but no *.metrics.json files were found.")

    score_args = argparse.Namespace(
        metrics_dir=str(out_dir),
        fixtures_dir=str(FIXTURES_DIR),
        baseline=args.baseline,
        save_baseline=args.save_baseline,
        gate=args.gate,
        gate_max_wer=args.gate_max_wer,
        gate_max_der=args.gate_max_der,
        gate_max_p90_ms=args.gate_max_p90_ms,
    )
    cmd_score(score_args)


def normalize_words(text: str) -> list[str]:
    expanded = re.sub(r"(\d+(?:\.\d+)?)%", r"\1 percent", text)
    cleaned = re.sub(r"[^a-z0-9\u4e00-\u9fff']+", " ", expanded.lower()).strip()
    tokens: list[str] = []
    for part in cleaned.split():
        # Split CJK chars individually so mixed EN/ZH WER stays fair
        buf = []
        for ch in part:
            if "\u4e00" <= ch <= "\u9fff":
                if buf:
                    tokens.append("".join(buf))
                    buf = []
                tokens.append(ch)
            else:
                buf.append(ch)
        if buf:
            tokens.append("".join(buf))
    return tokens


def levenshtein(ref: list[str], hyp: list[str]) -> int:
    m, n = len(ref), len(hyp)
    prev = list(range(n + 1))
    for i in range(1, m + 1):
        curr = [i] + [0] * n
        r = ref[i - 1]
        for j in range(1, n + 1):
            cost = 0 if r == hyp[j - 1] else 1
            curr[j] = min(prev[j] + 1, curr[j - 1] + 1, prev[j - 1] + cost)
        prev = curr
    return prev[n]


def compute_wer(ref_text: str, hyp_text: str) -> float:
    ref_w = normalize_words(ref_text)
    hyp_w = normalize_words(hyp_text)
    if not ref_w:
        return 0.0
    return levenshtein(ref_w, hyp_w) / len(ref_w)


def percentile(vals: list[float], ratio: float) -> float:
    if not vals:
        return 0.0
    s = sorted(vals)
    idx = min(len(s) - 1, max(0, math.ceil(len(s) * ratio) - 1))
    return s[idx]


def score_single_file(metrics: dict[str, Any], ref: dict[str, Any] | None) -> dict[str, Any]:
    turns: list[dict[str, Any]] = metrics.get("turns", [])
    subtitles: list[dict[str, Any]] = metrics.get("subtitles", [])

    # Concatenate ASR text across committed turns (or subtitles if turns empty)
    hyp_full = " ".join(t.get("source", "") for t in turns) if turns else " ".join(s.get("originalText", "") for s in subtitles)
    all_trans = [t.get("translation", "") for t in turns] + [s.get("translatedText", "") for s in subtitles]
    regex_leaks = sum(1 for txt in all_trans if LEAK_RE.search(txt or ""))
    prompt_leaks = max(int(metrics.get("promptLeakCount", 0)), regex_leaks)

    translated_turn_count = sum(1 for t in turns if (t.get("translation") or "").strip())
    result: dict[str, Any] = {
        "fileName": metrics.get("fileName", ""),
        "targetLang": metrics.get("targetLang", ""),
        "turnCount": int(metrics.get("turnCount", len(turns))),
        "translatedTurnCount": translated_turn_count,
        "speakerCount": int(metrics.get("speakerCount", 0)),
        "expectedSpeakers": ref.get("expectedSpeakers", 0) if ref else 0,
        "promptLeaks": prompt_leaks,
        "turnP50LatencyMs": int(metrics.get("p50LatencyMs", 0)),
        "turnP90LatencyMs": int(metrics.get("p90LatencyMs", 0)),
        "maxPartialGapMs": int(metrics.get("maxPartialGapMs", 0)),
        "skippedBusyPartials": int(metrics.get("skippedBusyPartialCount", 0)),
        "avgCachedTokens": float(metrics.get("avgCachedTokens", 0.0)),
        "audioDurationMs": int(metrics.get("audioDurationMs", 0)),
        "wallElapsedMs": int(metrics.get("wallElapsedMs", 0)),
        "perf": metrics.get("perf") or None,
        "wer": None,
        "der": None,
        "refSentenceP50LatencyMs": None,
        "refSentenceP90LatencyMs": None,
        "matchedRefSentences": 0,
        "totalRefSentences": 0,
    }

    if not ref:
        return result

    ref_sentences: list[dict[str, Any]] = ref.get("sentences", [])
    result["totalRefSentences"] = len(ref_sentences)
    ref_full = " ".join(s["text"] for s in ref_sentences)
    result["wer"] = round(compute_wer(ref_full, hyp_full), 4)

    # Map each reference sentence to the turn/sentence whose text/time covers it,
    # computing true sentence-end -> translation-done latency AND optimal-permutation DER.
    ref_latencies: list[float] = []
    pair_ref_spk: list[str] = []
    pair_hyp_spk: list[str] = []

    # Build flat list of output translation units (supports both M1 turns and M2 per-sentence items)
    units: list[dict[str, Any]] = []
    for t in turns:
        units.append({
            "words": set(normalize_words(t.get("source", ""))),
            "start_ms": int(t.get("audioStartMs", 0)),
            "end_ms": int(t.get("audioEndMs", 0)),
            "done_ms": int(t.get("translationDoneRelMs", 0)),
            "speaker": t.get("speakerId") or "UNK",
            "has_trans": bool((t.get("translation") or "").strip()),
        })

    for rs in ref_sentences:
        r_words = set(normalize_words(rs["text"]))
        r_start = int(rs["start_ms"])
        r_end = int(rs["end_ms"])
        best_unit: dict[str, Any] | None = None
        best_score = -1.0
        for u in units:
            # Word overlap + temporal overlap score
            w_overlap = len(r_words & u["words"]) / max(1, len(r_words))
            t_inter = max(0, min(r_end, u["end_ms"]) - max(r_start, u["start_ms"]))
            t_overlap = t_inter / max(1, r_end - r_start)
            score = 0.65 * w_overlap + 0.35 * t_overlap
            if score > best_score:
                best_score = score
                best_unit = u
        if best_unit is not None and best_score >= 0.25:
            result["matchedRefSentences"] += 1
            if best_unit["has_trans"] and best_unit["done_ms"] > 0:
                ref_latencies.append(max(0.0, float(best_unit["done_ms"] - r_end)))
            pair_ref_spk.append(rs["speaker"])
            pair_hyp_spk.append(best_unit["speaker"])

    if ref_latencies:
        result["refSentenceP50LatencyMs"] = int(round(percentile(ref_latencies, 0.50)))
        result["refSentenceP90LatencyMs"] = int(round(percentile(ref_latencies, 0.90)))

    # Optimal label-permutation speaker error rate across matched reference sentences
    if pair_ref_spk:
        ref_labels = sorted(set(pair_ref_spk))
        hyp_labels = sorted(set(pair_hyp_spk))
        # Pad label sets so permutation covers every distinct speaker ID
        best_matches = 0
        if len(hyp_labels) <= 6 and len(ref_labels) <= 6:
            if len(hyp_labels) >= len(ref_labels):
                for perm in itertools.permutations(hyp_labels, len(ref_labels)):
                    mapping = dict(zip(ref_labels, perm))
                    matches = sum(1 for r, h in zip(pair_ref_spk, pair_hyp_spk) if mapping.get(r) == h)
                    best_matches = max(best_matches, matches)
            else:
                for perm in itertools.permutations(ref_labels, len(hyp_labels)):
                    mapping = dict(zip(perm, hyp_labels))
                    matches = sum(1 for r, h in zip(pair_ref_spk, pair_hyp_spk) if mapping.get(r) == h)
                    best_matches = max(best_matches, matches)
        der = 1.0 - (best_matches / len(pair_ref_spk))
        result["der"] = round(der, 4)

    return result


def cmd_score(args: argparse.Namespace) -> None:
    metrics_dir = Path(args.metrics_dir) if args.metrics_dir else RESULTS_DIR
    fixtures_dir = Path(args.fixtures_dir) if args.fixtures_dir else FIXTURES_DIR
    metric_files = sorted(metrics_dir.glob("*.metrics.json"))
    if not metric_files:
        raise RuntimeError(f"No *.metrics.json files found in {metrics_dir}")

    baseline_map: dict[str, dict[str, Any]] = {}
    if args.baseline and Path(args.baseline).exists():
        raw_base = json.loads(Path(args.baseline).read_text(encoding="utf-8"))
        for row in raw_base.get("results", []):
            baseline_map[row["fileName"]] = row

    rows: list[dict[str, Any]] = []
    for mf in metric_files:
        metrics = json.loads(mf.read_text(encoding="utf-8"))
        stem = mf.name[: -len(".metrics.json")]
        ref_path = fixtures_dir / f"{stem}.ref.json"
        ref = json.loads(ref_path.read_text(encoding="utf-8")) if ref_path.exists() else None
        rows.append(score_single_file(metrics, ref))

    print("\n=== Offline Replay Benchmark Report ===")
    header = (
        f"{'File':<26} | {'Turns':>5} | {'Spk':>5} | {'WER':>6} | {'DER':>6} | "
        f"{'SentP50':>8} | {'SentP90':>8} | {'MaxGap':>7} | {'Leaks':>5} | {'KVCache':>7}"
    )
    print(header)
    print("-" * len(header))
    gate_failures: list[str] = []
    for r in rows:
        wer_s = f"{r['wer'] * 100:.1f}%" if r["wer"] is not None else "n/a"
        der_s = f"{r['der'] * 100:.1f}%" if r["der"] is not None else "n/a"
        p50_s = f"{r['refSentenceP50LatencyMs'] / 1000:.2f}s" if r["refSentenceP50LatencyMs"] is not None else f"{r['turnP50LatencyMs'] / 1000:.2f}s"
        p90_s = f"{r['refSentenceP90LatencyMs'] / 1000:.2f}s" if r["refSentenceP90LatencyMs"] is not None else f"{r['turnP90LatencyMs'] / 1000:.2f}s"
        spk_s = f"{r['speakerCount']}/{r['expectedSpeakers']}" if r["expectedSpeakers"] else str(r["speakerCount"])
        print(
            f"{r['fileName']:<26} | {r['turnCount']:>5} | {spk_s:>5} | {wer_s:>6} | {der_s:>6} | "
            f"{p50_s:>8} | {p90_s:>8} | {r['maxPartialGapMs']:>5}ms | {r['promptLeaks']:>5} | {r['avgCachedTokens']:>7.1f}"
        )
        perf = r.get("perf")
        if isinstance(perf, dict):
            print(
                f"  perf: cpu={perf.get('procCpuMs', 0)}ms (rtf={perf.get('cpuRtf', 0):.2f}x) | "
                f"asrEnc={perf.get('asrEncoderMsTotal', 0)}ms asrPf={perf.get('asrPrefillMsTotal', 0)}ms "
                f"asrDec={perf.get('asrDecodeMsTotal', 0)}ms wait={perf.get('asrLockWaitMsTotal', 0)}ms "
                f"qMax={perf.get('schedMaxWaitMs', 0)}ms | rss={perf.get('rssStartMb', 0)}->{perf.get('rssEndMb', 0)}MB | "
                f"batt={perf.get('batteryStartSoc', -1)}->{perf.get('batteryEndSoc', -1)}% "
                f"temp={perf.get('batteryTempStartC', -1)}->{perf.get('batteryTempEndC', -1)}C "
                f"therm={perf.get('thermalStartLevel', -1)}->{perf.get('thermalEndLevel', -1)}"
            )
        base = baseline_map.get(r["fileName"])
        if base:
            d_p50 = (r["refSentenceP50LatencyMs"] or 0) - (base.get("refSentenceP50LatencyMs") or 0)
            d_p90 = (r["refSentenceP90LatencyMs"] or 0) - (base.get("refSentenceP90LatencyMs") or 0)
            d_wer = ((r["wer"] or 0.0) - (base.get("wer") or 0.0)) * 100.0
            d_der = ((r["der"] or 0.0) - (base.get("der") or 0.0)) * 100.0
            d_gap = r["maxPartialGapMs"] - base.get("maxPartialGapMs", 0)
            print(
                f"  delta vs baseline: WER {d_wer:+.1f}pp | DER {d_der:+.1f}pp | "
                f"SentP50 {d_p50 / 1000:+.2f}s | SentP90 {d_p90 / 1000:+.2f}s | MaxGap {d_gap:+d}ms"
            )
        if getattr(args, "gate", False):
            max_wer = float(getattr(args, "gate_max_wer", 0.05))
            max_der = float(getattr(args, "gate_max_der", 0.05))
            max_p90 = int(getattr(args, "gate_max_p90_ms", 5500))
            if r["promptLeaks"] > 0:
                gate_failures.append(f"{r['fileName']}: promptLeaks={r['promptLeaks']} > 0")
            if r["turnCount"] > 0 and r.get("translatedTurnCount", 0) == 0:
                gate_failures.append(f"{r['fileName']}: translatedTurnCount=0 (targetLang={r.get('targetLang', '')})")
            if r["wer"] is not None and r["wer"] > max_wer:
                gate_failures.append(f"{r['fileName']}: WER={r['wer']*100:.1f}% > {max_wer*100:.1f}%")
            if r["der"] is not None and r["der"] > max_der:
                gate_failures.append(f"{r['fileName']}: DER={r['der']*100:.1f}% > {max_der*100:.1f}%")
            eff_p90 = r["refSentenceP90LatencyMs"] if r["refSentenceP90LatencyMs"] is not None else r["turnP90LatencyMs"]
            if eff_p90 > max_p90:
                gate_failures.append(f"{r['fileName']}: SentP90={eff_p90}ms > {max_p90}ms")

    if args.save_baseline:
        out_path = Path(args.save_baseline)
        out_path.parent.mkdir(parents=True, exist_ok=True)
        payload = {"savedAtMs": int(time.time() * 1000), "results": rows}
        out_path.write_text(json.dumps(payload, indent=2, ensure_ascii=False), encoding="utf-8")
        print(f"\n[score] Saved baseline snapshot -> {out_path}")

    if gate_failures:
        print("\n[GATE FAILED]")
        for f in gate_failures:
            print(f"  - {f}")
        sys.exit(2)
    elif getattr(args, "gate", False):
        print("\n[GATE PASSED]")


def main() -> None:
    parser = argparse.ArgumentParser(description="Offline Interpreter Replay Benchmark Tool")
    parser.add_argument("--hdc", default=None, help="Path to hdc executable")
    parser.add_argument("--serial", default=None, help="Target device serial")
    sub = parser.add_subparsers(dest="cmd", required=True)

    sub.add_parser("generate", help="Generate 2 baseline PCM fixtures + *.ref.json")
    sub.add_parser("push", help="Push fixtures to connected HarmonyOS device")

    p_pull = sub.add_parser("pull", help="Pull *.metrics.json from connected device")
    p_pull.add_argument("--metrics-dir", default=None)

    p_run = sub.add_parser("run", help="Trigger on-device replay, pull metrics, and score")
    p_run.add_argument("--filter", default="all", help="Filename/stem filter or 'all'")
    p_run.add_argument("--target-lang", default="zh", help="Replay target language override (default: zh)")
    p_run.add_argument("--timeout", type=int, default=180, help="Timeout in seconds")
    p_run.add_argument("--metrics-dir", default=None)
    p_run.add_argument("--baseline", default=None)
    p_run.add_argument("--save-baseline", default=None)
    p_run.add_argument("--gate", action="store_true", help="Fail non-zero if regression gates fail")
    p_run.add_argument("--gate-max-wer", type=float, default=0.05)
    p_run.add_argument("--gate-max-der", type=float, default=0.05)
    p_run.add_argument("--gate-max-p90-ms", type=int, default=5500)

    p_score = sub.add_parser("score", help="Score local *.metrics.json against *.ref.json")
    p_score.add_argument("--metrics-dir", default=None)
    p_score.add_argument("--fixtures-dir", default=None)
    p_score.add_argument("--baseline", default=None)
    p_score.add_argument("--save-baseline", default=None)
    p_score.add_argument("--gate", action="store_true", help="Fail non-zero if regression gates fail")
    p_score.add_argument("--gate-max-wer", type=float, default=0.05)
    p_score.add_argument("--gate-max-der", type=float, default=0.05)
    p_score.add_argument("--gate-max-p90-ms", type=int, default=5500)

    args = parser.parse_args()
    if args.cmd == "generate":
        cmd_generate(args)
    elif args.cmd == "push":
        cmd_push(args)
    elif args.cmd == "pull":
        cmd_pull(args)
    elif args.cmd == "run":
        cmd_run(args)
    elif args.cmd == "score":
        cmd_score(args)


if __name__ == "__main__":
    main()
