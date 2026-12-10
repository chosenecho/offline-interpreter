# Build from pinned sources in an isolated ASCII staging tree. Publish only after all selected ABIs succeed.
[CmdletBinding()]
param(
    [ValidateSet('arm64-v8a','x86_64')][string[]]$Targets = @('arm64-v8a','x86_64'),
    [switch]$WithBenchmark,
    [switch]$EnableVulkan,
    [string]$DevEcoRoot = 'C:\Program Files\Huawei\DevEco Studio',
    [string]$CacheRoot = (Join-Path $env:USERPROFILE '.cache/offline-interpreter-native')
)
$ErrorActionPreference = 'Stop'
if ($EnableVulkan) { throw 'This build uses the CPU llama backend. Vulkan is not implemented.' }
if (-not $Targets -or ($Targets | Select-Object -Unique).Count -ne $Targets.Count) {
    throw 'Specify at least one ABI, with no duplicates.'
}
$native = Join-Path $DevEcoRoot 'sdk/default/openharmony/native'
$cmake = Join-Path $native 'build-tools/cmake/bin/cmake.exe'
$ninja = Join-Path $native 'build-tools/cmake/bin/ninja.exe'
$strip = Join-Path $native 'llvm/bin/llvm-strip.exe'
$toolchain = Join-Path $native 'build/cmake/ohos.toolchain.cmake'
foreach ($p in @($cmake,$ninja,$strip,$toolchain)) {
    if (-not (Test-Path -LiteralPath $p -PathType Leaf)) { throw "Missing OHOS build tool: $p" }
}
$pin = (Get-Content -LiteralPath (Join-Path $PSScriptRoot 'tools/llama-revision.txt') -Raw).Trim()
if ($pin -notmatch '^[0-9a-f]{40}$') { throw 'Invalid tools/llama-revision.txt' }
$llama = Join-Path $CacheRoot "llama-$pin"
New-Item -ItemType Directory -Force $CacheRoot | Out-Null
$work = Join-Path $CacheRoot ("build-" + [guid]::NewGuid().ToString('N'))
New-Item -ItemType Directory -Path $work | Out-Null
function Invoke-Checked([string]$Exe, [string[]]$Arguments) {
    & $Exe @Arguments
    if ($LASTEXITCODE -ne 0) { throw "$Exe failed ($LASTEXITCODE): $($Arguments -join ' ')" }
}
try {
    if (-not (Test-Path -LiteralPath $llama)) {
        $fetch = Join-Path $work 'llama-fetch'
        Invoke-Checked git @('init','-q',$fetch)
        Invoke-Checked git @('-C',$fetch,'fetch','--depth=1','--no-tags','https://github.com/ggml-org/llama.cpp.git',$pin)
        Invoke-Checked git @('-C',$fetch,'checkout','--detach','FETCH_HEAD')
        [IO.Directory]::Move($fetch, $llama)
    }
    if (-not (Test-Path -LiteralPath (Join-Path $llama 'include/llama.h') -PathType Leaf)) {
        throw "Incomplete pinned llama.cpp cache: $llama. Correct or move it aside, then retry."
    }
    $headSha = & git -C $llama rev-parse HEAD
    if ($LASTEXITCODE -ne 0 -or $headSha -ne $pin) { throw "Wrong pinned llama.cpp checkout: $llama" }
    $dirty = & git -C $llama status --porcelain --untracked-files=all
    if ($LASTEXITCODE -ne 0 -or $dirty) { throw "Modified/unreadable pinned llama.cpp checkout: $llama" }

    # Mirror the layout, including native-core and reviewed HarmonyOS adapter sources.
    $src = Join-Path $work 'entry/src/main/cpp'
    $coreDst = Join-Path $work 'native-core'
    $tools = Join-Path $work 'tools'
    New-Item -ItemType Directory -Force $src,$coreDst,$tools | Out-Null
    Copy-Item (Join-Path $PSScriptRoot 'entry/src/main/cpp/*') $src -Recurse
    Copy-Item (Join-Path $PSScriptRoot '..\native-core\*') $coreDst -Recurse
    Copy-Item (Join-Path $PSScriptRoot 'tools/llama-revision.txt') $tools
    Copy-Item (Join-Path $PSScriptRoot 'tools/bench_mate80.cpp') $tools
    $outputs = @()
    foreach ($abi in $Targets) {
        $argsAbi = if ($abi -eq 'arm64-v8a') {
            @('-DGGML_CPU_KLEIDIAI=ON', '-DCMAKE_C_FLAGS=-O3 -march=armv8.2-a+dotprod+fp16+i8mm+bf16 -D_GNU_SOURCE',
              '-DCMAKE_CXX_FLAGS=-O3 -march=armv8.2-a+dotprod+fp16+i8mm+bf16 -D_GNU_SOURCE')
        } else {
            @('-DGGML_CPU_KLEIDIAI=OFF','-DGGML_AVX=ON','-DGGML_AVX2=ON','-DGGML_FMA=ON','-DGGML_F16C=ON',
              '-DCMAKE_C_FLAGS=-mavx2 -mfma -mf16c -D_GNU_SOURCE','-DCMAKE_CXX_FLAGS=-mavx2 -mfma -mf16c -D_GNU_SOURCE')
        }
        $dir = Join-Path $work "out-$abi"
        $benchFlag = if ($WithBenchmark) { 'ON' } else { 'OFF' }
        Invoke-Checked $cmake (@('-G','Ninja',"-DCMAKE_MAKE_PROGRAM=$ninja",'-S',$src,'-B',$dir,
            "-DCMAKE_TOOLCHAIN_FILE=$toolchain","-DOHOS_ARCH=$abi",'-DOHOS_STL=c++_static',
            '-DCMAKE_BUILD_TYPE=Release','-DENABLE_LLAMA_CPP=ON',"-DLLAMA_CPP_DIR=$llama",
            "-DBUILD_MATE80_BENCH=$benchFlag") + $argsAbi)
        $buildTargets = @('offline_ai_napi')
        if ($WithBenchmark) { $buildTargets += 'bench_mate80' }
        Invoke-Checked $cmake (@('--build',$dir,'--parallel',[string][Environment]::ProcessorCount,'--target') + $buildTargets)
        foreach ($target in $buildTargets) {
            $name = if ($target -eq 'offline_ai_napi') { 'liboffline_ai_napi.so' } else { 'bench_mate80' }
            $p = Join-Path $dir $name
            if (-not (Test-Path -LiteralPath $p -PathType Leaf) -or (Get-Item $p).Length -le 0) {
                throw "Missing or empty $abi output: $p"
            }
            Invoke-Checked $strip @('--strip-unneeded',$p)
            $dest = if ($target -eq 'offline_ai_napi') { "entry/libs/$abi/$name" } else { "build/native-bench/$abi/$name" }
            $outputs += @{ Path=$p; Dest=(Join-Path $PSScriptRoot $dest) }
        }
    }
    foreach ($f in $outputs) {
        New-Item -ItemType Directory -Force (Split-Path $f.Dest) | Out-Null
        Copy-Item -LiteralPath $f.Path -Destination $f.Dest -Force
    }
    Write-Output "Built native targets at llama.cpp $pin : $($outputs.Dest -join ', ')"
} finally {
    # Only this invocation's generated scratch directory, not the pinned cache or old artifacts.
    if (Test-Path -LiteralPath $work) { Remove-Item -LiteralPath $work -Recurse -Force }
}
