# Push verified Qwen3-ASR GGUFs and/or optional VAD / CAM++ / translation assets to a debug app.
param(
    [string]$BundleName = "com.offline.interpreter",
    [string]$TargetSerial = "",
    [string]$QwenAsrDir = "",
    [string]$OmcDir = "\\wsl.localhost\Ubuntu-24.04\home\chosenecho\funasr-export\omc_kirin9030",
    [switch]$OnlyAsr
)

$ErrorActionPreference = "Stop"
$qwenRevision = "b98bf4381df3b400b929dcaff0dc83b6dafe221b"
$qwenRemote = "qwen3-asr-0.6b/$qwenRevision"
$qwenPair = @(
    @{ Name = "Qwen3-ASR-0.6B-Q8_0.gguf"; Bytes = 804749536; Sha256 = "05c9e10cecb37f6fc0cac0e786195dba82f12c15021f0b8a09473dbf3b6f090d" },
    @{ Name = "mmproj-Qwen3-ASR-0.6B-Q8_0.gguf"; Bytes = 214392544; Sha256 = "3b5e371a03e7d14bc1b5a66f38ff3c5eec3a99b3f96deb72b3814da9adafb16d" }
)
if ($OnlyAsr -and !$QwenAsrDir) { throw "-OnlyAsr requires -QwenAsrDir." }
# Validate both files BEFORE transferring either one or making device-side changes.
if ($QwenAsrDir) {
    foreach ($file in $qwenPair) {
        $src = Join-Path $QwenAsrDir $file.Name
        if (!(Test-Path -LiteralPath $src -PathType Leaf)) { throw "Missing required Qwen3-ASR file: $src" }
        if ((Get-Item -LiteralPath $src).Length -ne $file.Bytes) { throw "Incorrect Qwen3-ASR file size: $src" }
        if ((Get-FileHash -LiteralPath $src -Algorithm SHA256).Hash -ne $file.Sha256) { throw "Qwen3-ASR SHA256 mismatch: $src" }
    }
}

$hdc = "C:\Program Files\Huawei\DevEco Studio\sdk\default\openharmony\toolchains\hdc.exe"
if (-not (Test-Path $hdc)) { throw "hdc.exe not found at $hdc" }
$hdcPrefix = @()
if ($TargetSerial -ne "") { $hdcPrefix = @("-t", $TargetSerial) }
$remoteRoot = "./data/storage/el2/base/haps/entry/files/models"

function Invoke-ModelHdc([string[]]$HdcArgs) {
    $output = & $hdc @hdcPrefix @HdcArgs
    if ($LASTEXITCODE -ne 0 -or ($output -match '^\s*\[Fail\]')) {
        throw "hdc failed: $($output -join ' ')"
    }
    $output
}
function Send-ModelFile([string]$src, [string]$remoteRel) {
    $dst = "$remoteRoot/$remoteRel"
    $mib = [math]::Round((Get-Item -LiteralPath $src).Length / 1MB, 1)
    Write-Output "Pushing $(Split-Path -Leaf $src) ($mib MiB) -> $dst"
    Invoke-ModelHdc @("file", "send", "-b", $BundleName, $src, $dst)
}
function Send-IfExists([string]$src, [string]$remoteRel) {
    if (Test-Path -LiteralPath $src -PathType Leaf) { Send-ModelFile $src $remoteRel }
}

if ($QwenAsrDir) {
    Invoke-ModelHdc @("shell", "-b", $BundleName, "mkdir", "-p", "$remoteRoot/$qwenRemote")
    foreach ($file in $qwenPair) {
        Send-ModelFile (Join-Path $QwenAsrDir $file.Name) "$qwenRemote/$($file.Name)"
    }
}
if ($OnlyAsr) { Write-Output "Qwen3-ASR pair sent. Reopen or rescan the model manager."; return }

Invoke-ModelHdc @("shell", "-b", $BundleName, "mkdir", "-p", "$remoteRoot/silero-vad-v5", "$remoteRoot/campp", "$remoteRoot/hy-mt3-1.8b")
# CAM++ remains the only optional CANN .omc in this path. No ASR .omc or old FunASR assets are used.
if ($OmcDir -and (Test-Path -LiteralPath $OmcDir)) {
    Send-IfExists (Join-Path $OmcDir "campp\campplus_3s.omc") "campp/campplus_3s.omc"
}

# Optional pc-poc/models (VAD / CAM++ / Hy-MT3)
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
