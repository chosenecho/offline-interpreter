# Build the standalone binary from this checkout; run on exactly one explicitly chosen/connected device.
# All input paths are host paths to approved non-sensitive fixtures. No HAP install, app storage or private cache.
[CmdletBinding()]
param(
    [Parameter(Mandatory=$true)][string]$EncoderOnnx,
    [Parameter(Mandatory=$true)][string]$AsrGguf,
    [Parameter(Mandatory=$true)][string]$MtGguf,
    [Parameter(Mandatory=$true)][string]$CamppOnnx,
    [Parameter(Mandatory=$true)][string]$OrtSo,
    [Parameter(Mandatory=$true)][string[]]$Wav,
    [string]$TargetSerial = '',
    [string]$DevEcoRoot = 'C:\Program Files\Huawei\DevEco Studio'
)
$ErrorActionPreference = 'Stop'
$app = Split-Path $PSScriptRoot -Parent
$hdc = Join-Path $DevEcoRoot 'sdk/default/openharmony/toolchains/hdc.exe'
if (-not (Test-Path -LiteralPath $hdc -PathType Leaf)) { throw "Cannot find hdc: $hdc" }
$inputs = [ordered]@{ 'encoder.onnx'=$EncoderOnnx; 'decoder.gguf'=$AsrGguf; 'mt.gguf'=$MtGguf
    'campp.onnx'=$CamppOnnx; 'libonnxruntime.so'=$OrtSo }
if (-not $Wav.Count) { throw 'Supply at least one non-sensitive 16 kHz mono PCM16 WAV.' }
$wavNames = @()
for ($i = 0; $i -lt $Wav.Count; $i++) {
    $name = "sample-$i.wav"
    $inputs[$name] = $Wav[$i]
    $wavNames += $name
}
foreach ($file in $inputs.Values) {
    if (-not (Test-Path -LiteralPath $file -PathType Leaf) -or (Get-Item -LiteralPath $file).Length -le 0) {
        throw "Missing or empty input file: $file"
    }
}
if (-not $TargetSerial) {
    $targets = @(& $hdc list targets | ForEach-Object { $_.Trim() } | Where-Object { $_ -and $_ -ne '[Empty]' })
    if ($LASTEXITCODE -ne 0 -or $targets.Count -ne 1) { throw 'Expected one connected target. Specify -TargetSerial.' }
    $TargetSerial = $targets[0]
}
& (Join-Path $app 'build_native_ohos.ps1') -Targets 'arm64-v8a' -WithBenchmark -DevEcoRoot $DevEcoRoot
$inputs['bench_mate80'] = Join-Path $app 'build/native-bench/arm64-v8a/bench_mate80'

$runId = [guid]::NewGuid().ToString('N')
$logDir = Join-Path $app 'build/bench-results'
New-Item -ItemType Directory -Force $logDir | Out-Null
$log = Join-Path $logDir "$runId.txt"
$dir = "/data/local/tmp/offline-interpreter-bench-$runId"
$rev = & git -C $app rev-parse HEAD
if ($LASTEXITCODE -ne 0) { throw 'Cannot record repository revision' }
$dirty = & git -C $app status --porcelain --untracked-files=normal
if ($LASTEXITCODE -ne 0) { throw 'Cannot record worktree status' }
$pin = (Get-Content -LiteralPath (Join-Path $PSScriptRoot 'llama-revision.txt') -Raw).Trim()
"revision=$rev modified=$([bool]$dirty) llama=$pin startedUtc=$([DateTime]::UtcNow.ToString('o')) target=$TargetSerial" | Set-Content -Encoding utf8 $log
# Record actual source content as well as HEAD (important when benchmarking a working copy).
$sourceFiles = @(Get-ChildItem -LiteralPath (Join-Path $app 'entry/src/main/cpp') -Recurse -File |
    Where-Object { $_.Extension -in @('.cpp','.cc','.c','.h','.hpp') -or $_.Name -eq 'CMakeLists.txt' })
$sourceFiles += @(Get-Item -LiteralPath (Join-Path $app 'build_native_ohos.ps1'),(Join-Path $PSScriptRoot 'bench_mate80.cpp'),$PSCommandPath)
foreach ($source in $sourceFiles) {
    $relative = $source.FullName.Substring($app.Length + 1)
    $sha = (Get-FileHash -LiteralPath $source.FullName -Algorithm SHA256).Hash.ToLowerInvariant()
    "source=$relative sha256=$sha" | Out-File -Encoding utf8 -FilePath $log -Append
}
function Invoke-Hdc([string[]]$Arguments) {
    $out = @(& $hdc -t $TargetSerial @Arguments 2>&1)
    $code = $LASTEXITCODE
    $out | Out-File -Encoding utf8 -FilePath $log -Append
    if ($code -ne 0 -or ($out -match '^\s*\[Fail\]')) { throw "hdc failed ($code): $($Arguments -join ' '); log: $log" }
    return $out
}
# Some hdc versions return local transport success even if a remote command exits nonzero.
function Invoke-Remote([string]$Command) {
    $ok = "HDC_OK_$runId"
    $out = @(Invoke-Hdc @('shell', "($Command) && echo $ok"))
    if ($ok -notin @($out | ForEach-Object { "$_".Trim() })) { throw "Remote command failed; see $log" }
    $out | Where-Object { "$_".Trim() -ne $ok } | ForEach-Object { Write-Host $_ }
}
Invoke-Remote "mkdir $dir"
try {
    Invoke-Remote 'echo device_model; param get const.product.model; echo os_version; param get const.ohos.fullname'
    foreach ($key in $inputs.Keys) {
        $local = (Get-Item -LiteralPath $inputs[$key]).FullName
        $hash = (Get-FileHash -Algorithm SHA256 -LiteralPath $local).Hash.ToLowerInvariant()
        "$key sha256=$hash" | Out-File -Encoding utf8 -FilePath $log -Append
        Invoke-Hdc @('file','send',$local,"$dir/$key") | Out-Null
        Invoke-Remote "cd $dir && echo '$hash  $key' | sha256sum -c -"
    }
    Invoke-Remote "chmod 700 $dir/bench_mate80"
    $prefix = "cd $dir && LD_LIBRARY_PATH=$dir ./bench_mate80"
    Invoke-Remote "$prefix --probe"
    Invoke-Remote "$prefix --funasr encoder.onnx decoder.gguf $($wavNames -join ' ')"
    Invoke-Remote "$prefix --mt mt.gguf"
    Invoke-Remote "$prefix --campp campp.onnx $($wavNames[0])"
} finally {
    # Only this invocation's random directory, not the app sandbox or another benchmark's files.
    Invoke-Remote "rm -rf $dir"
}
"Completed. Results: $log"
