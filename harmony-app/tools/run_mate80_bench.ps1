# Deploy signed HarmonyOS HAP + Fun-ASR-MLT-Nano hybrid weights + native Mate 80 Pro benchmark
param(
    [string]$BundleName = "com.offline.interpreter",
    [string]$TargetSerial = "",
    [string]$FunAsrOutDir = "\\wsl.localhost\Ubuntu-24.04\home\chosenecho\funasr-export\out",
    [string]$OmcDir = "\\wsl.localhost\Ubuntu-24.04\home\chosenecho\funasr-export\omc_kirin9030",
    [switch]$SkipInstall = $false,
    [switch]$SkipModelPush = $false
)

$ErrorActionPreference = "Stop"
$hdc = "C:\Program Files\Huawei\DevEco Studio\sdk\default\openharmony\toolchains\hdc.exe"
if (-not (Test-Path $hdc)) { throw "hdc.exe not found at $hdc" }

if ($TargetSerial -eq "") {
    $targets = (& $hdc list targets | ForEach-Object { $_.Trim() } | Where-Object { $_ -ne "" -and $_ -ne "[Empty]" })
    if (-not $targets -or $targets.Count -eq 0) {
        throw "No HarmonyOS device detected via hdc. Please unlock Mate 80 Pro and reconnect USB debugging."
    }
    $TargetSerial = $targets[0]
}
$hdcPrefix = @("-t", $TargetSerial)
Write-Output "=== Target Mate 80 Pro: $TargetSerial ==="

$appRoot = Split-Path -Parent $PSScriptRoot
$hap = Join-Path $appRoot "entry\build\default\outputs\default\entry-default-signed.hap"
if (-not $SkipInstall) {
    if (-not (Test-Path $hap)) { throw "Signed HAP not found: $hap. Run build_harmony.ps1 first." }
    Write-Output "[1/4] Installing signed HAP ($hap)..."
    & $hdc @hdcPrefix install -r $hap
    if ($LASTEXITCODE -ne 0) { throw "HAP install failed" }
}

if (-not $SkipModelPush) {
    Write-Output "[2/4] Pushing Fun-ASR-MLT-Nano hybrid models (+ .omc if built) to app sandbox..."
    & (Join-Path $appRoot "push_models_hdc.ps1") `
        -BundleName $BundleName `
        -TargetSerial $TargetSerial `
        -FunAsrOutDir $FunAsrOutDir `
        -OmcDir $OmcDir
}

Write-Output "[3/4] Staging bench_mate80 + libonnxruntime.so + 5-lang WAVs to /data/local/tmp/mate80_bench ..."
$cache = "$env:USERPROFILE\.cache\offline-interpreter-native"
$benchBin = "$cache\bench_mate80_arm64"
if (-not (Test-Path $benchBin)) { throw "bench_mate80_arm64 not found at $benchBin" }

$ortSo = Get-ChildItem "$env:USERPROFILE\.cache\offline-interpreter-harmony-build\oh_modules" -Recurse -Filter "libonnxruntime.so" -ErrorAction SilentlyContinue |
    Where-Object { $_.FullName -match "arm64-v8a" } |
    Select-Object -First 1 -ExpandProperty FullName

& $hdc @hdcPrefix shell "mkdir -p /data/local/tmp/mate80_bench/wavs"
& $hdc @hdcPrefix file send $benchBin /data/local/tmp/mate80_bench/bench_mate80
if ($ortSo) {
    & $hdc @hdcPrefix file send $ortSo /data/local/tmp/mate80_bench/libonnxruntime.so
}
foreach ($lang in @("zh", "en", "ja", "ko", "yue")) {
    $w = Join-Path $FunAsrOutDir "example_wavs\$lang.wav"
    if (Test-Path $w) {
        & $hdc @hdcPrefix file send $w "/data/local/tmp/mate80_bench/wavs/$lang.wav"
    }
}
& $hdc @hdcPrefix shell "chmod +x /data/local/tmp/mate80_bench/bench_mate80"

Write-Output "[4/4] Running Mate 80 Pro hardware probe & benchmarks..."
& $hdc @hdcPrefix shell "LD_LIBRARY_PATH=/data/local/tmp/mate80_bench /data/local/tmp/mate80_bench/bench_mate80 --probe"

$sandboxModels = "data/storage/el2/base/haps/entry/files/models"
Write-Output "`n--- Fun-ASR-MLT-Nano Q8_0 (5 languages) ---"
& $hdc @hdcPrefix shell -b $BundleName "LD_LIBRARY_PATH=/data/local/tmp/mate80_bench /data/local/tmp/mate80_bench/bench_mate80 --funasr $sandboxModels/funasr-mlt-nano $sandboxModels/funasr-mlt-nano/funasr-qwen3-0.6b-q8_0.gguf /data/local/tmp/mate80_bench/wavs/zh.wav /data/local/tmp/mate80_bench/wavs/en.wav /data/local/tmp/mate80_bench/wavs/ja.wav /data/local/tmp/mate80_bench/wavs/ko.wav /data/local/tmp/mate80_bench/wavs/yue.wav --threads 4 --batch-threads 6"

Write-Output "`n--- Fun-ASR-MLT-Nano Q4_0 comparison (ZH + EN) ---"
& $hdc @hdcPrefix shell -b $BundleName "if [ -f $sandboxModels/funasr-mlt-nano/funasr-qwen3-0.6b-q4_0.gguf ]; then LD_LIBRARY_PATH=/data/local/tmp/mate80_bench /data/local/tmp/mate80_bench/bench_mate80 --funasr $sandboxModels/funasr-mlt-nano $sandboxModels/funasr-mlt-nano/funasr-qwen3-0.6b-q4_0.gguf /data/local/tmp/mate80_bench/wavs/zh.wav /data/local/tmp/mate80_bench/wavs/en.wav --threads 4 --batch-threads 6; fi"

Write-Output "`n--- Hy-MT3-1.8B Translation Benchmark (4T/6T) ---"
& $hdc @hdcPrefix shell -b $BundleName "for m in $sandboxModels/hy-mt3-1.8b/*.gguf; do [ -f \"`$m\" ] && echo \"=== `$m ===\" && LD_LIBRARY_PATH=/data/local/tmp/mate80_bench /data/local/tmp/mate80_bench/bench_mate80 --mt \"`$m\" --threads 4 --batch-threads 6; done"

Write-Output "`n--- CAM++ 3.0s Fixed Window Benchmark ---"
& $hdc @hdcPrefix shell -b $BundleName "if [ -f $sandboxModels/campp/3dspeaker_speech_campplus_sv_zh_en_16k-common_advanced.onnx ]; then LD_LIBRARY_PATH=/data/local/tmp/mate80_bench /data/local/tmp/mate80_bench/bench_mate80 --campp $sandboxModels/campp/3dspeaker_speech_campplus_sv_zh_en_16k-common_advanced.onnx /data/local/tmp/mate80_bench/wavs/zh.wav --threads 2; fi"
