# Push Qwen3-ASR-0.6B hybrid weights, Kirin 9030 .omc NPU files, and pc-poc/models into HarmonyOS sandbox via hdc
param(
    [string]$BundleName = "com.offline.interpreter",
    [string]$TargetSerial = "",
    [string]$Qwen3AsrOutDir = "\\wsl.localhost\Ubuntu-24.04\home\chosenecho\qwen3-asr-export\out",
    [string]$Qwen3TtsOutDir = "\\wsl.localhost\Ubuntu-24.04\home\chosenecho\qwen3-tts-export\out",
    [string]$OmcDir = "\\wsl.localhost\Ubuntu-24.04\home\chosenecho\qwen3-asr-export\omc_kirin9030",
    [string]$TtsOmcDir = "\\wsl.localhost\Ubuntu-24.04\home\chosenecho\qwen3-tts-export\omc_kirin9030",
    [switch]$IncludeFp32Encoder = $false
)

$ErrorActionPreference = "Stop"
$hdc = "C:\Program Files\Huawei\DevEco Studio\sdk\default\openharmony\toolchains\hdc.exe"
if (-not (Test-Path $hdc)) { throw "hdc.exe not found at $hdc" }

$hdcPrefix = @()
if ($TargetSerial -ne "") { $hdcPrefix = @("-t", $TargetSerial) }

$remoteRoot = "data/storage/el2/base/haps/entry/files/models"
& $hdc @hdcPrefix shell -b $BundleName "mkdir -p $remoteRoot/silero-vad-v5 $remoteRoot/qwen3-asr-0.6b $remoteRoot/qwen3-tts-0.6b $remoteRoot/campp $remoteRoot/hy-mt3-1.8b"

function Send-IfExists([string]$src, [string]$remoteRel) {
    if (Test-Path $src) {
        $dst = "$remoteRoot/$remoteRel"
        $mb = [math]::Round((Get-Item $src).Length / 1MB, 1)
        Write-Output "Pushing $(Split-Path -Leaf $src) ($mb MB) -> $dst"
        & $hdc @hdcPrefix file send -b $BundleName $src $dst
        if ($LASTEXITCODE -ne 0) { throw "hdc file send failed for $src" }
    }
}

# 1. Qwen3-ASR-0.6B weights (ORT INT8 encoder + Qwen3-0.6B Q8_0 GGUF)
if ($Qwen3AsrOutDir -ne "" -and (Test-Path $Qwen3AsrOutDir)) {
    Send-IfExists (Join-Path $Qwen3AsrOutDir "qwen3_asr_encoder.int8.onnx") "qwen3-asr-0.6b/qwen3_asr_encoder.int8.onnx"
    if ($IncludeFp32Encoder -or (-not (Test-Path (Join-Path $Qwen3AsrOutDir "qwen3_asr_encoder.int8.onnx")))) {
        Send-IfExists (Join-Path $Qwen3AsrOutDir "qwen3_asr_encoder.onnx") "qwen3-asr-0.6b/qwen3_asr_encoder.onnx"
    }
    Send-IfExists (Join-Path $Qwen3AsrOutDir "qwen3-asr-0.6b-q8_0.gguf") "qwen3-asr-0.6b/qwen3-asr-0.6b-q8_0.gguf"
    Send-IfExists (Join-Path $Qwen3AsrOutDir "qwen3-asr-0.6b-q4_0.gguf") "qwen3-asr-0.6b/qwen3-asr-0.6b-q4_0.gguf"
}

# 2. Kirin 9030 CANN .omc NPU files (Qwen3-ASR 2s AudioEncoder + CAM++ 3s + optional Qwen3-TTS 24f)
if ($OmcDir -ne "" -and (Test-Path $OmcDir)) {
    Send-IfExists (Join-Path $OmcDir "qwen3-asr-0.6b\qwen3_asr_encoder_2s.omc") "qwen3-asr-0.6b/qwen3_asr_encoder_2s.omc"
    Send-IfExists (Join-Path $OmcDir "campp\campplus_3s.omc") "campp/campplus_3s.omc"
}
if ($TtsOmcDir -ne "" -and (Test-Path $TtsOmcDir)) {
    Send-IfExists (Join-Path $TtsOmcDir "qwen3_tts_decoder_24f.omc") "qwen3-tts-0.6b/qwen3_tts_decoder_24f.omc"
}

# 2b. Qwen3-TTS-12Hz-0.6B-CustomVoice weights (Q4_0 Talker + Q4_0 CP + Tables + FastSnake MMINT8 Stateful Decoder + BPE)
if ($Qwen3TtsOutDir -ne "" -and (Test-Path $Qwen3TtsOutDir)) {
    Send-IfExists (Join-Path $Qwen3TtsOutDir "qwen3_tts_talker_q4_0.gguf") "qwen3-tts-0.6b/qwen3_tts_talker_q4_0.gguf"
    Send-IfExists (Join-Path $Qwen3TtsOutDir "qwen3_tts_cp_q4_0.gguf") "qwen3-tts-0.6b/qwen3_tts_cp_q4_0.gguf"
    Send-IfExists (Join-Path $Qwen3TtsOutDir "qwen3_tts_tables.bin") "qwen3-tts-0.6b/qwen3_tts_tables.bin"
    Send-IfExists (Join-Path $Qwen3TtsOutDir "qwen3_tts_decoder_stateful_fast_mmint8.onnx") "qwen3-tts-0.6b/qwen3_tts_decoder_stateful_fast_mmint8.onnx"
    Send-IfExists (Join-Path $Qwen3TtsOutDir "vocab.json") "qwen3-tts-0.6b/vocab.json"
    Send-IfExists (Join-Path $Qwen3TtsOutDir "merges.txt") "qwen3-tts-0.6b/merges.txt"
}

# 3. Optional pc-poc/models (VAD / CAM++ / Hy-MT3)
$pcModels = Resolve-Path (Join-Path $PSScriptRoot "..\pc-poc\models") -ErrorAction SilentlyContinue
if ($pcModels) {
    $mappings = @(
        @{ Local = "silero-vad\silero_vad.onnx"; Remote = "silero-vad-v5/silero_vad.onnx" },
        @{ Local = "silero-vad-v5\silero_vad.onnx"; Remote = "silero-vad-v5/silero_vad.onnx" },
        @{ Local = "campp\3dspeaker_speech_campplus_sv_zh_en_16k-common_advanced.onnx"; Remote = "campp/3dspeaker_speech_campplus_sv_zh_en_16k-common_advanced.onnx" },
        @{ Local = "hy-mt3-1.8b\Hy-MT3-1.8B-Q4_0.gguf"; Remote = "hy-mt3-1.8b/Hy-MT3-1.8B-Q4_0.gguf" },
        @{ Local = "hy-mt3-1.8b\Hy-MT3-1.8B-Q4_K_M.gguf"; Remote = "hy-mt3-1.8b/Hy-MT3-1.8B-Q4_K_M.gguf" }
    )
    foreach ($m in $mappings) {
        Send-IfExists (Join-Path $pcModels $m.Local) $m.Remote
    }
}

Write-Output "Done! Re-open or tap '重新扫描' in Model Manager to load pushed offline models."
