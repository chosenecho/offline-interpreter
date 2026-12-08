# Push locally downloaded pc-poc/models weights into HarmonyOS emulator/device sandbox via hdc
param(
    [string]$BundleName = "com.offline.interpreter",
    [string]$TargetSerial = ""
)

$ErrorActionPreference = "Stop"
$hdc = "C:\Program Files\Huawei\DevEco Studio\sdk\default\openharmony\toolchains\hdc.exe"
if (-not (Test-Path $hdc)) { throw "hdc.exe not found at $hdc" }

$hdcPrefix = @()
if ($TargetSerial -ne "") { $hdcPrefix = @("-t", $TargetSerial) }

$pcModels = Resolve-Path (Join-Path $PSScriptRoot "..\pc-poc\models") -ErrorAction SilentlyContinue
if (-not $pcModels) {
    throw "pc-poc/models directory not found. Download models first via pc-poc/download_models.py."
}

$remoteRoot = "data/storage/el2/base/haps/entry/files/models"
& $hdc @hdcPrefix shell -b $BundleName "mkdir -p $remoteRoot/silero-vad-v5 $remoteRoot/sensevoice-small $remoteRoot/campp $remoteRoot/hy-mt3-1.8b"

$mappings = @(
    @{ Local = "silero-vad\silero_vad.onnx"; Remote = "silero-vad-v5/silero_vad.onnx" },
    @{ Local = "silero-vad-v5\silero_vad.onnx"; Remote = "silero-vad-v5/silero_vad.onnx" },
    @{ Local = "sensevoice-small\model.int8.onnx"; Remote = "sensevoice-small/model.int8.onnx" },
    @{ Local = "sensevoice-small\tokens.txt"; Remote = "sensevoice-small/tokens.txt" },
    @{ Local = "campp\3dspeaker_speech_campplus_sv_zh_en_16k-common_advanced.onnx"; Remote = "campp/3dspeaker_speech_campplus_sv_zh_en_16k-common_advanced.onnx" },
    @{ Local = "hy-mt3-1.8b\Hy-MT3-1.8B-Q4_0.gguf"; Remote = "hy-mt3-1.8b/Hy-MT3-1.8B-Q4_0.gguf" },
    @{ Local = "hy-mt3-1.8b\Hy-MT3-1.8B-Q4_K_M.gguf"; Remote = "hy-mt3-1.8b/Hy-MT3-1.8B-Q4_K_M.gguf" }
)

foreach ($m in $mappings) {
    $src = Join-Path $pcModels $m.Local
    if (Test-Path $src) {
        $dst = "$remoteRoot/$($m.Remote)"
        $mb = [math]::Round((Get-Item $src).Length / 1MB, 1)
        Write-Output "Pushing $($m.Local) ($mb MB) -> $dst"
        & $hdc @hdcPrefix file send -b $BundleName $src $dst
    }
}
Write-Output "Done! Re-open or tap '重新扫描' in Model Manager to load pushed offline models."
