#!/usr/bin/env python3
"""Offline Interpreter Replay Benchmark Tool (HarmonyOS Mate 80 Pro)."""
from __future__ import annotations

import argparse, subprocess, sys, time
from pathlib import Path
from typing import Any

from engine import resolve_engine

REPO_ROOT = Path(__file__).resolve().parent.parent

try:
    sys.path.insert(0, str(resolve_engine() / "tools"))
except (FileNotFoundError, ValueError, subprocess.CalledProcessError) as error:
    raise SystemExit(str(error)) from error
from generate_fixtures import generate
from score_replay import add_score_flags, cmd_score

FIXTURES_DIR = REPO_ROOT / "tools" / "replay_fixtures"
RESULTS_DIR = REPO_ROOT / "tools" / "replay_results"
DEFAULT_HDC = Path(r"C:\Program Files\Huawei\DevEco Studio\sdk\default\openharmony\toolchains\hdc.exe")
APP_BUNDLE = "com.offline.interpreter"
SANDBOX_REPLAY_DIR = "data/storage/el2/base/haps/entry/files/replay"
SAMPLE_RATE = 16000

HEARING_SLICE_SPECS: list[dict[str, Any]] = [
    {"stem": "04_hearing_slow_deliberative", "start": "02:45:00", "duration_sec": 120, "regime": "slow_deliberative", "description": "Slow deliberative Senate hearing speech (165-167m)"},
    {"stem": "05_hearing_long_monologue", "start": "01:04:00", "duration_sec": 120, "regime": "long_monologue", "description": "Dense continuous hearing monologue (64-66m)"},
    {"stem": "06_hearing_rapid_crosstalk", "start": "03:02:00", "duration_sec": 120, "regime": "rapid_crosstalk", "description": "Fast back-and-forth hearing exchange (182-184m)"},
    {"stem": "07_hearing_multi_speaker_open", "start": "00:00:00", "duration_sec": 180, "regime": "multi_speaker_open", "description": "Multi-speaker committee opening (0-3m)"},
]

def find_hdc(explicit: str | None) -> str:
    return explicit or (str(DEFAULT_HDC) if DEFAULT_HDC.exists() else "hdc")


def run_cmd(cmd: list[str], check: bool = True) -> subprocess.CompletedProcess[str]:
    proc = subprocess.run(cmd, capture_output=True, text=True, encoding="utf-8", errors="replace")
    if check and proc.returncode != 0:
        raise RuntimeError(f"Command failed ({proc.returncode}): {' '.join(cmd)}\nSTDOUT:\n{proc.stdout}\nSTDERR:\n{proc.stderr}")
    return proc


def detect_serial(hdc: str, explicit: str | None) -> str:
    if explicit:
        return explicit
    targets = [l.strip() for l in run_cmd([hdc, "list", "targets"]).stdout.splitlines() if l.strip() and "[Empty]" not in l]
    if not targets:
        raise RuntimeError("No connected HarmonyOS device found via `hdc list targets`.")
    return targets[0]


def cmd_generate(_args: argparse.Namespace) -> None:
    generate(FIXTURES_DIR)


def cmd_slice_hearing(args: argparse.Namespace) -> None:
    src_mp3 = Path(args.source)
    if not src_mp3.exists():
        raise RuntimeError(f"Hearing source audio not found: {src_mp3}")
    FIXTURES_DIR.mkdir(parents=True, exist_ok=True)
    use_wsl = False
    try:
        subprocess.run(["ffmpeg", "-version"], capture_output=True, check=True)
    except Exception:
        use_wsl = True

    def fmt_path(p: Path) -> str:
        s = str(p.resolve())
        if use_wsl and len(s) >= 2 and s[1] == ":":
            return f"/mnt/{s[0].lower()}{s[2:].replace(chr(92), '/')}"
        return s.replace("\\", "/") if use_wsl else s

    prefix = ["wsl", "-e", "ffmpeg"] if use_wsl else ["ffmpeg"]
    for spec in HEARING_SLICE_SPECS:
        dst = FIXTURES_DIR / f"{spec['stem']}.pcm"
        run_cmd(prefix + ["-y", "-v", "error", "-ss", spec["start"], "-t", str(spec["duration_sec"]),
                          "-i", fmt_path(src_mp3), "-ac", "1", "-ar", str(SAMPLE_RATE), "-f", "s16le", fmt_path(dst)])
        print(f"[slice-hearing] {dst.name}: {dst.stat().st_size / (SAMPLE_RATE * 2):.1f}s ({spec['regime']} @ {spec['start']})")


def cmd_push(args: argparse.Namespace) -> None:
    hdc, serial = find_hdc(args.hdc), detect_serial(find_hdc(args.hdc), args.serial)
    files = sorted(list(FIXTURES_DIR.glob("*.pcm")) + list(FIXTURES_DIR.glob("*.wav")))
    if not files:
        raise RuntimeError(f"No .pcm/.wav fixtures found in {FIXTURES_DIR}. Run `generate` first.")
    run_cmd([hdc, "-t", serial, "shell", "-b", APP_BUNDLE, f"mkdir -p {SANDBOX_REPLAY_DIR}"])
    for af in files:
        remote = f"{SANDBOX_REPLAY_DIR}/{af.name}"
        run_cmd([hdc, "-t", serial, "file", "send", "-b", APP_BUNDLE, str(af), remote])
        print(f"[push] {af.name} -> {remote}")
    print(run_cmd([hdc, "-t", serial, "shell", "-b", APP_BUNDLE, f"ls -la {SANDBOX_REPLAY_DIR}"]).stdout.strip())


def pull_metrics(hdc: str, serial: str, out_dir: Path) -> list[Path]:
    out_dir.mkdir(parents=True, exist_ok=True)
    ls = run_cmd([hdc, "-t", serial, "shell", "-b", APP_BUNDLE, f"ls {SANDBOX_REPLAY_DIR}"], check=False)
    pulled = []
    for name in sorted(l.strip() for l in ls.stdout.splitlines() if l.strip().endswith(".metrics.json")):
        dst = out_dir / name
        run_cmd([hdc, "-t", serial, "file", "recv", "-b", APP_BUNDLE, f"{SANDBOX_REPLAY_DIR}/{name}", str(dst)])
        pulled.append(dst)
        print(f"[pull] {name} -> {dst}")
    return pulled


def cmd_pull(args: argparse.Namespace) -> None:
    hdc = find_hdc(args.hdc)
    pull_metrics(hdc, detect_serial(hdc, args.serial), Path(args.metrics_dir) if args.metrics_dir else RESULTS_DIR)


def cmd_run(args: argparse.Namespace) -> None:
    hdc = find_hdc(args.hdc)
    serial = detect_serial(hdc, args.serial)
    out_dir = Path(args.metrics_dir) if args.metrics_dir else RESULTS_DIR
    run_cmd([hdc, "-t", serial, "shell", "-b", APP_BUNDLE, f"rm -f {SANDBOX_REPLAY_DIR}/latest_summary.json {SANDBOX_REPLAY_DIR}/*.metrics.json"], check=False)
    filt, lang, tts = args.filter or "all", args.target_lang or "zh", bool(getattr(args, "enable_tts", False))
    print(f"[run] Launching on-device replay (filter={filt}, targetLang={lang}, enableTts={tts}) on {serial}...")
    extra = " --ps replayEnableTts true" if tts else ""
    run_cmd([hdc, "-t", serial, "shell", f"aa start -a EntryAbility -b {APP_BUNDLE} --ps replayFile {filt} --ps replayTargetLang {lang}{extra}"])
    t0 = time.time()
    while time.time() - t0 < args.timeout:
        if "READY" in run_cmd([hdc, "-t", serial, "shell", "-b", APP_BUNDLE, f"test -f {SANDBOX_REPLAY_DIR}/latest_summary.json && echo READY"], check=False).stdout:
            break
        time.sleep(2.0)
    else:
        raise TimeoutError(f"Timed out after {args.timeout}s waiting for {SANDBOX_REPLAY_DIR}/latest_summary.json")
    if not pull_metrics(hdc, serial, out_dir):
        raise RuntimeError("Replay finished but no *.metrics.json files were found.")
    args.metrics_dir, args.fixtures_dir = str(out_dir), str(FIXTURES_DIR)
    cmd_score(args)


def main() -> None:
    parser = argparse.ArgumentParser(description="Offline Interpreter Replay Benchmark Tool")
    parser.add_argument("--hdc", default=None)
    parser.add_argument("--serial", default=None)
    sub = parser.add_subparsers(dest="cmd", required=True)
    sub.add_parser("generate")
    sub.add_parser("slice-hearing").add_argument("--source", required=True)
    sub.add_parser("push")
    sub.add_parser("pull").add_argument("--metrics-dir", default=None)
    p_run = sub.add_parser("run")
    p_run.add_argument("--filter", default="all")
    p_run.add_argument("--target-lang", default="zh")
    p_run.add_argument("--enable-tts", action="store_true")
    p_run.add_argument("--timeout", type=int, default=180)
    add_score_flags(p_run)
    p_score = sub.add_parser("score")
    p_score.add_argument("--fixtures-dir", default=None)
    add_score_flags(p_score)
    args = parser.parse_args()
    if args.cmd == "score":
        args.fixtures_dir = args.fixtures_dir or str(FIXTURES_DIR)
        args.metrics_dir = args.metrics_dir or str(RESULTS_DIR)
    {"generate": cmd_generate, "slice-hearing": cmd_slice_hearing, "push": cmd_push,
     "pull": cmd_pull, "run": cmd_run, "score": cmd_score}[args.cmd](args)


if __name__ == "__main__":
    main()
