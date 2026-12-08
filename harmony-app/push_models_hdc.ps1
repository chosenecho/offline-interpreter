# Push Fun-ASR-MLT-Nano hybrid weights, Kirin 9030 .omc NPU files, and pc-poc/models into HarmonyOS sandbox via hdc
param(
    [string]$BundleName = "com.offline.interpreter",
    [string]$TargetSerial = "",
    [string]$FunAsrOutDir = "\\wsl.localhost\Ubuntu-24.04\home\chosenecho\funasr-export\out",
    [string]$OmcDir = "\\wsl.localhost\Ubuntu-24.04\home\chosenecho\funasr-export\omc_kirin9030",
    [switch]$IncludeFp32Encoder = $false
)

$ErrorActionPreference = "Stop"
$hdc = "C:\Program Files\Huawei\DevEco Studio\sdk\default\openharmony\toolchains\hdc.exe"
if (-not (Test-Path $hdc)) { throw "hdc.exe not found at $hdc" }

$hdcPrefix = @()
if ($TargetSerial -ne "") { $hdcPrefix = @("-t", $TargetSerial) }

$remoteRoot = "data/storage/el2/base/haps/entry/files/models"
& $hdc @hdcPrefix shell -b $BundleName "mkdir -p $remoteRoot/silero-vad-v5 $remoteRoot/funasr-mlt-nano $remoteRoot/campp $remoteRoot/hy-mt3-1.8b"

function Send-IfExists([string]$src, [string]$remoteRel) {
    if (Test-Path $src) {
        $dst = "$remoteRoot/$remoteRel"
        $mb = [math]::Round((Get-Item $src).Length / 1MB, 1)
        Write-Output "Pushing $(Split-Path -Leaf $src) ($mb MB) -> $dst"
        & $hdc @hdcPrefix file send -b $BundleName $src $dst
        if ($LASTEXITCODE -ne 0) { throw "hdc file send failed for $src" }
    }
}

# 1. Fun-ASR-MLT-Nano-2512 weights (ONNX CPU fallback + Qwen3-0.6B GGUF)
if ($FunAsrOutDir -ne "" -and (Test-Path $FunAsrOutDir)) {
    Send-IfExists (Join-Path $FunAsrOutDir "encoder_adaptor.int8.onnx") "funasr-mlt-nano/encoder_adaptor.int8.onnx"
    if ($IncludeFp32Encoder -or (-not (Test-Path (Join-Path $FunAsrOutDir "encoder_adaptor.int8.onnx")))) {
        Send-IfExists (Join-Path $FunAsrOutDir "encoder_adaptor.onnx") "funasr-mlt-nano/encoder_adaptor.onnx"
    }
    Send-IfExists (Join-Path $FunAsrOutDir "funasr-qwen3-0.6b-q8_0.gguf") "funasr-mlt-nano/funasr-qwen3-0.6b-q8_0.gguf"
    Send-IfExists (Join-Path $FunAsrOutDir "funasr-qwen3-0.6b-q4_0.gguf") "funasr-mlt-nano/funasr-qwen3-0.6b-q4_0.gguf"
}

# 2. Kirin 9030 CANN .omc NPU files (auto-detected with zero code change)
if ($OmcDir -ne "" -and (Test-Path $OmcDir)) {
    Send-IfExists (Join-Path $OmcDir "funasr-mlt-nano\encoder_adaptor.omc") "funasr-mlt-nano/encoder_adaptor.omc"
    foreach ($tag in @("3s", "6s", "10s", "15s")) {
        Send-IfExists (Join-Path $OmcDir "funasr-mlt-nano\encoder_adaptor_$tag.omc") "funasr-mlt-nano/encoder_adaptor_$tag.omc"
    }
    Send-IfExists (Join-Path $OmcDir "campp\campplus_3s.omc") "campp/campplus_3s.omc"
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
