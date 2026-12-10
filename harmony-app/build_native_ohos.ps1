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

    # Stage standalone OHOS libonnxruntime.so (v1.16.3, SHA256-pinned) + NDK libc++_shared.so so sherpa_onnx HAR is never needed.
    $ortVer = '1.16.3'
    $ortHashes = @{
        'arm64-v8a' = 'F9FD9080A10F2B93323D597225FBAA63D06F93B384BDFDD7285DB9A9115FCC2B'
        'x86_64'    = '80ABF5A65B6F07977B7D994D79BF5DD380E3DB51A947FC571C872C631331C18B'
    }
    $stlTriples = @{
        'arm64-v8a' = 'aarch64-linux-ohos'
        'x86_64'    = 'x86_64-linux-ohos'
    }
    $ortCacheRoot = Join-Path $CacheRoot "ort-ohos-$ortVer"
    New-Item -ItemType Directory -Force $ortCacheRoot | Out-Null
    foreach ($abi in $Targets) {
        $ortDir = Join-Path $ortCacheRoot $abi
        $ortCached = Join-Path $ortDir "onnxruntime-ohos-$abi-$ortVer/lib/libonnxruntime.so"
        if (-not (Test-Path -LiteralPath $ortCached -PathType Leaf)) {
            $zipPath = Join-Path $ortCacheRoot "onnxruntime-ohos-$abi-$ortVer.zip"
            $url = "https://github.com/csukuangfj/onnxruntime-libs/releases/download/v$ortVer/onnxruntime-ohos-$abi-$ortVer.zip"
            Invoke-WebRequest -Uri $url -OutFile $zipPath -UseBasicParsing
            if (Test-Path -LiteralPath $ortDir) { Remove-Item -LiteralPath $ortDir -Recurse -Force }
            Expand-Archive -Path $zipPath -DestinationPath $ortDir -Force
        }
        $actualHash = (Get-FileHash -LiteralPath $ortCached -Algorithm SHA256).Hash
        if ($actualHash -ne $ortHashes[$abi]) {
            throw "SHA256 mismatch for standalone OHOS libonnxruntime.so ($abi): expected $($ortHashes[$abi]), got $actualHash"
        }
        $dstDir = Join-Path $PSScriptRoot "entry/libs/$abi"
        New-Item -ItemType Directory -Force $dstDir | Out-Null
        Copy-Item -LiteralPath $ortCached -Destination (Join-Path $dstDir 'libonnxruntime.so') -Force

        $cppShared = Join-Path $native ("llvm/lib/" + $stlTriples[$abi] + "/libc++_shared.so")
        if (-not (Test-Path -LiteralPath $cppShared -PathType Leaf)) {
            throw "Missing OHOS NDK libc++_shared.so: $cppShared"
        }
        Copy-Item -LiteralPath $cppShared -Destination (Join-Path $dstDir 'libc++_shared.so') -Force
    }
    Write-Output "Built native targets at llama.cpp $pin + standalone ORT $ortVer : $($outputs.Dest -join ', ')"
} finally {
    # Only this invocation's generated scratch directory, not the pinned cache or old artifacts.
    if (Test-Path -LiteralPath $work) { Remove-Item -LiteralPath $work -Recurse -Force }
}
