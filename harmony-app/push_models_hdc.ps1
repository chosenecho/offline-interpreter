# Push Qwen3-ASR, Kirin 9030 .omc NPU models, Matcha-TTS zh-en, and VAD/CAM++/Hy-MT3 to HarmonyOS sandbox via hdc
param(
    [string]$BundleName = "com.offline.interpreter",
    [string]$TargetSerial = "",
    [string]$ModelsRoot = "",
    [string]$Python = "python",
    [string]$Qwen3AsrOutDir = "",
    [string]$MatchaTtsDir = "",
    [string]$OmcDir = "",
    [string]$PcModels = "",
    [switch]$VerifyOnly
)
$ErrorActionPreference = "Stop"
if ($ModelsRoot) {
    $ModelsRoot = (Resolve-Path -LiteralPath $ModelsRoot).Path
    $engine = & $Python -B "$PSScriptRoot/../tools/engine.py"
    if ($LASTEXITCODE -ne 0 -or !$engine) { throw 'Resolve engine.lock.json before pushing models.' }
    $specs = (Get-Content "$engine/models/manifest.json" -Raw | ConvertFrom-Json).files
    if (($specs | Where-Object component -eq 'asr_decoder').fallback) {
        $paths = & $Python -B "$engine/tools/check_models.py" $ModelsRoot --tts --paths
    } else {
        & $Python -B "$engine/tools/check_models.py" $ModelsRoot --tts
        $paths = $specs.path
    }
    if ($LASTEXITCODE -ne 0) { throw 'Model verification failed.' }
    if ($VerifyOnly) { return }
} elseif ($VerifyOnly -or !($Qwen3AsrOutDir -or $MatchaTtsDir -or $OmcDir -or $PcModels)) {
    throw 'Specify -ModelsRoot with the complete CPU model set or provide explicit component paths.'
}
$hdc = "C:\Program Files\Huawei\DevEco Studio\sdk\default\openharmony\toolchains\hdc.exe"
if (-not (Test-Path $hdc)) { throw "hdc.exe not found at $hdc" }
$hp = if ($TargetSerial -ne "") { @("-t", $TargetSerial) } else { @() }
$root = "data/storage/el2/base/haps/entry/files/models"
& $hdc @hp shell -b $BundleName "mkdir -p $root/silero-vad-v5 $root/qwen3-asr-0.6b $root/matcha-zh-en $root/campp $root/hy-mt3-1.8b"

if ($LASTEXITCODE -ne 0) { throw "Could not create model directories" }

function Send-IfExists([string]$src, [string]$rel) {
    if (-not (Test-Path $src)) { return }
    $mb = [math]::Round((Get-Item $src).Length / 1MB, 1)
    Write-Output "Pushing $(Split-Path -Leaf $src) ($mb MB) -> $root/$rel"
    & $hdc @hp file send -b $BundleName (Resolve-Path -LiteralPath $src).Path "$root/$rel"
    if ($LASTEXITCODE -ne 0) { throw "hdc file send failed for $src" }
}

if ($ModelsRoot) {
    foreach ($file in $paths) {
        Send-IfExists (Join-Path $ModelsRoot $file) $file
    }
    Write-Output 'Pushed verified CPU model set. Reload models in the app.'
    return
}
foreach ($f in @("qwen3_asr_encoder.int8.onnx", "qwen3-asr-0.6b-q8_0.gguf", "qwen3-asr-0.6b-q4_k_m.gguf")) {
    if ($Qwen3AsrOutDir) { Send-IfExists (Join-Path $Qwen3AsrOutDir $f) "qwen3-asr-0.6b/$f" }
}
if ($OmcDir) {
    Send-IfExists (Join-Path $OmcDir "qwen3-asr-0.6b\qwen3_asr_encoder_2s.omc") "qwen3-asr-0.6b/qwen3_asr_encoder_2s.omc"
    Send-IfExists (Join-Path $OmcDir "campp\campplus_3s.omc") "campp/campplus_3s.omc"
}
foreach ($f in @("model-steps-3.onnx", "vocos-16khz-univ.onnx", "tokens.txt", "lexicon.txt", "lexicon-us-en.txt")) {
    if ($MatchaTtsDir) { Send-IfExists (Join-Path $MatchaTtsDir $f) "matcha-zh-en/$f" }
}
if ($pcModels) {
    foreach ($m in @(
        @("silero-vad-v5\silero_vad.onnx", "silero-vad-v5/silero_vad.onnx"),
        @("campp\3dspeaker_speech_campplus_sv_zh_en_16k-common_advanced.onnx", "campp/3dspeaker_speech_campplus_sv_zh_en_16k-common_advanced.onnx"),
        @("hy-mt3-1.8b\Hy-MT3-1.8B-Q4_K_M.gguf", "hy-mt3-1.8b/Hy-MT3-1.8B-Q4_K_M.gguf")
    )) { Send-IfExists (Join-Path $pcModels $m[0]) $m[1] }
}
Write-Output "Done! Re-open or tap '重新加载' in Model Manager to load pushed offline models."
