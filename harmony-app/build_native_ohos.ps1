# Cross-compile liboffline_ai_napi.so (llama.cpp + CANNKit dlopen + MindSpore Lite NNRt)
# for HarmonyOS arm64-v8a (Kirin phones / Kirin X90) and x86_64 (Mate 90 Pro emulator).
param(
    [string[]]$Targets = @("arm64-v8a", "x86_64")
)

$ErrorActionPreference = "Stop"

$devecoRoot = "C:\Program Files\Huawei\DevEco Studio"
$ohosNative = "$devecoRoot\sdk\default\openharmony\native"
$toolchain = "$ohosNative\build\cmake\ohos.toolchain.cmake"
$cmakeExe = "$ohosNative\build-tools\cmake\bin\cmake.exe"
$ninjaExe = "$ohosNative\build-tools\cmake\bin\ninja.exe"
$stripExe = "$ohosNative\llvm\bin\llvm-strip.exe"

if (-not (Test-Path $toolchain)) { throw "OHOS toolchain not found at $toolchain" }
if (-not (Test-Path $cmakeExe)) { throw "OHOS cmake.exe not found at $cmakeExe" }

$cacheRoot = "$env:USERPROFILE\.cache\offline-interpreter-native"
$llamaDir = "$cacheRoot\llama.cpp"
if (-not (Test-Path "$llamaDir\CMakeLists.txt")) {
    Write-Output "Cloning llama.cpp into $llamaDir ..."
    New-Item -ItemType Directory -Force -Path $cacheRoot | Out-Null
    git clone --depth 1 https://github.com/ggml-org/llama.cpp.git $llamaDir
}

# Copy C++ sources to ASCII cache directory so CMake/Ninja never choke on Chinese paths
$srcDir = "$cacheRoot\ohos_napi_src"
New-Item -ItemType Directory -Force -Path $srcDir | Out-Null
$cppSrcRoot = Join-Path $PSScriptRoot "entry\src\main\cpp"
Copy-Item -Force "$cppSrcRoot\offline_ai_napi.cpp" "$srcDir\offline_ai_napi.cpp"
Copy-Item -Force "$cppSrcRoot\fbank_extractor.h" "$srcDir\fbank_extractor.h"
Copy-Item -Force "$cppSrcRoot\cann_llm_bridge.h" "$srcDir\cann_llm_bridge.h"
Copy-Item -Force "$cppSrcRoot\ohos_compat.h" "$srcDir\ohos_compat.h"
Copy-Item -Force "$cppSrcRoot\CMakeLists.txt" "$srcDir\CMakeLists.txt"

$libsOutRoot = Join-Path $PSScriptRoot "entry\libs"
$jobs = [Environment]::ProcessorCount

foreach ($abi in $Targets) {
    $extraFlags = @()
    switch ($abi) {
        "arm64-v8a" {
            # Flagship Kirin / ARM64 HarmonyOS 7.0: -O3 + dotprod + fp16 + KleidiAI (dynamic i8mm/dotprod dispatch)
            $extraFlags += "-DGGML_CPU_KLEIDIAI=ON"
            $extraFlags += "-DCMAKE_C_FLAGS=-O3 -march=armv8.2-a+dotprod+fp16 -D_GNU_SOURCE"
            $extraFlags += "-DCMAKE_CXX_FLAGS=-O3 -march=armv8.2-a+dotprod+fp16 -D_GNU_SOURCE"
        }
        "x86_64" {
            # Mate 90 Pro x86_64 emulator
            $extraFlags += "-DGGML_CPU_KLEIDIAI=OFF"
            $extraFlags += "-DGGML_AVX=ON"
            $extraFlags += "-DGGML_AVX2=ON"
            $extraFlags += "-DGGML_FMA=ON"
            $extraFlags += "-DGGML_F16C=ON"
            $extraFlags += "-DCMAKE_C_FLAGS=-mavx2 -mfma -mf16c -D_GNU_SOURCE"
            $extraFlags += "-DCMAKE_CXX_FLAGS=-mavx2 -mfma -mf16c -D_GNU_SOURCE"
        }
        default {
            throw "Unsupported OHOS ABI: $abi"
        }
    }

    Write-Output "================ Building liboffline_ai_napi.so for OHOS $abi ================"
    $buildDir = "$cacheRoot\ohos-build-$abi"
    New-Item -ItemType Directory -Force -Path $buildDir | Out-Null

    & $cmakeExe -G Ninja `
        "-DCMAKE_MAKE_PROGRAM=$ninjaExe" `
        -S $srcDir `
        -B $buildDir `
        "-DCMAKE_TOOLCHAIN_FILE=$toolchain" `
        "-DOHOS_ARCH=$abi" `
        "-DOHOS_STL=c++_static" `
        "-DCMAKE_BUILD_TYPE=Release" `
        "-DENABLE_LLAMA_CPP=ON" `
        "-DLLAMA_CPP_DIR=$($llamaDir.Replace('\','/'))" `
        @extraFlags
    if ($LASTEXITCODE -ne 0) { throw "CMake configure failed for $abi" }

    & $cmakeExe --build $buildDir --target offline_ai_napi -j $jobs
    if ($LASTEXITCODE -ne 0) { throw "CMake build failed for $abi" }

    $outSo = "$buildDir\liboffline_ai_napi.so"
    if (-not (Test-Path $outSo)) { throw "Missing output library: $outSo" }

    $dstDir = Join-Path $libsOutRoot $abi
    New-Item -ItemType Directory -Force -Path $dstDir | Out-Null
    $dstSo = Join-Path $dstDir "liboffline_ai_napi.so"
    Copy-Item -Force $outSo $dstSo
    if (Test-Path $stripExe) {
        & $stripExe --strip-unneeded $dstSo
    }
    $sizeMb = [Math]::Round((Get-Item $dstSo).Length / 1MB, 2)
    Write-Output "[OK] $dstSo ($sizeMb MB)"
}
