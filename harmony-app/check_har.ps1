param(
    [Parameter(Mandatory)][string]$Path,
    [Parameter(Mandatory)][string[]]$Targets
)
$ErrorActionPreference = 'Stop'
if (!(Test-Path -LiteralPath $Path -PathType Leaf)) {
    throw 'Missing engine HAR. Run harmony-app/build_native_ohos.ps1 first.'
}
$lock = Get-Content -LiteralPath "$PSScriptRoot/../engine.lock.json" -Raw | ConvertFrom-Json
$metadata = & tar -xOf $Path package/oh-package.json5
if ($LASTEXITCODE -ne 0) { throw 'Missing HAR package metadata' }
$package = ($metadata -join ' ') | ConvertFrom-Json
if ($package.name -ne 'offline-interpreter-engine' -or $package.version -ne $lock.version) {
    throw "Expected offline-interpreter-engine $($lock.version). Check engine.lock.json."
}
$contents = & tar -tf $Path
if ($LASTEXITCODE -ne 0) { throw 'Invalid HAR archive' }
foreach ($abi in $Targets) {
    foreach ($lib in @('liboffline_ai_napi.so','libonnxruntime.so','libc++_shared.so')) {
        if ($contents -cnotcontains "package/libs/$abi/$lib") { throw "Missing $abi/$lib in HAR" }
    }
}
if ($contents -cnotcontains 'package/src/main/resources/rawfile/offline_interpreter_notices.txt') {
    throw 'Missing SDK license notices in HAR'
}
$api = (& tar -xOf $Path package/src/main/cpp/types/liboffline_ai_napi/Index.d.ts) -join "`n"
foreach ($feature in 'coreSessionReplayTextWithResult','coreSessionPreviewVoiceWithResult','allowReplayWhilePaused') {
    if (!$api.Contains($feature)) {
        throw "Engine HAR lacks $feature. Rebuild from the revision in engine.lock.json."
    }
}
