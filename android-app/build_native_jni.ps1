# Build libhy_mt_jni.so (+ arm64-v8a i8mm + KleidiAI variant) for Android x86_64 + arm64-v8a
# Uses an ASCII cache directory to avoid CMake/Ninja non-ASCII path issues on Windows.
param(
    [string[]]$Targets = @("x86_64", "arm64-v8a-base", "arm64-v8a-i8mm")
)

$ErrorActionPreference = "Stop"

$sdkRoot = "$env:LOCALAPPDATA\Android\Sdk"
$ndkDir = Get-ChildItem "$sdkRoot\ndk" -Directory | Sort-Object Name -Descending | Select-Object -First 1 -ExpandProperty FullName
if (-not $ndkDir) { throw "Android NDK not found under $sdkRoot\ndk" }
$toolchain = "$ndkDir\build\cmake\android.toolchain.cmake"

$cacheRoot = "$env:USERPROFILE\.cache\offline-interpreter-native"
$llamaDir = "$cacheRoot\llama.cpp"
if (-not (Test-Path "$llamaDir\CMakeLists.txt")) {
    throw "llama.cpp not found at $llamaDir"
}

$srcDir = "$cacheRoot\jni_src"
New-Item -ItemType Directory -Force -Path $srcDir | Out-Null

# Copy JNI source into ASCII build directory
Copy-Item -Force "$PSScriptRoot\app\src\main\cpp\hy_mt_jni.cpp" "$srcDir\hy_mt_jni.cpp"

$cmakeContent = @"
cmake_minimum_required(VERSION 3.22.1)
project(hy_mt_jni LANGUAGES C CXX)

set(CMAKE_CXX_STANDARD 17)
set(CMAKE_CXX_STANDARD_REQUIRED ON)

if(NOT DEFINED HY_MT_TARGET_NAME)
    set(HY_MT_TARGET_NAME "hy_mt_jni")
endif()

set(BUILD_SHARED_LIBS OFF CACHE BOOL "" FORCE)
set(LLAMA_BUILD_TESTS OFF CACHE BOOL "" FORCE)
set(LLAMA_BUILD_TOOLS OFF CACHE BOOL "" FORCE)
set(LLAMA_BUILD_EXAMPLES OFF CACHE BOOL "" FORCE)
set(LLAMA_BUILD_SERVER OFF CACHE BOOL "" FORCE)
set(LLAMA_CURL OFF CACHE BOOL "" FORCE)
set(LLAMA_OPENSSL OFF CACHE BOOL "" FORCE)
set(GGML_OPENMP OFF CACHE BOOL "" FORCE)
set(GGML_VULKAN OFF CACHE BOOL "" FORCE)
set(GGML_CUDA OFF CACHE BOOL "" FORCE)
set(GGML_NATIVE OFF CACHE BOOL "" FORCE)
set(GGML_LLAMAFILE OFF CACHE BOOL "" FORCE)

add_subdirectory("$($llamaDir.Replace('\','/'))" llama_build EXCLUDE_FROM_ALL)

add_library(`${HY_MT_TARGET_NAME} SHARED hy_mt_jni.cpp)
target_compile_definitions(`${HY_MT_TARGET_NAME} PRIVATE ENABLE_LLAMA_CPP=1)
target_include_directories(`${HY_MT_TARGET_NAME} PRIVATE "$($llamaDir.Replace('\','/'))/include")
target_link_libraries(`${HY_MT_TARGET_NAME} PRIVATE llama log android)
"@

Set-Content -Path "$srcDir\CMakeLists.txt" -Value $cmakeContent -Encoding UTF8

$jniLibsRoot = "$PSScriptRoot\app\src\main\jniLibs"
$stripExe = "$ndkDir\toolchains\llvm\prebuilt\windows-x86_64\bin\llvm-strip.exe"
$jobs = [Environment]::ProcessorCount

foreach ($target in $Targets) {
    $abi = ""
    $libName = "hy_mt_jni"
    $extraFlags = @()

    switch ($target) {
        "x86_64" {
            $abi = "x86_64"
            $libName = "hy_mt_jni"
            $extraFlags += "-DGGML_CPU_KLEIDIAI=OFF"
            $extraFlags += "-DGGML_AVX=ON"
            $extraFlags += "-DGGML_AVX2=ON"
            $extraFlags += "-DGGML_FMA=ON"
            $extraFlags += "-DGGML_F16C=ON"
            $extraFlags += "-DGGML_AVX_VNNI=ON"
            $extraFlags += "-DCMAKE_C_FLAGS=-mavx2 -mfma -mf16c -mavxvnni"
            $extraFlags += "-DCMAKE_CXX_FLAGS=-mavx2 -mfma -mf16c -mavxvnni"
        }
        "arm64-v8a-base" {
            $abi = "arm64-v8a"
            $libName = "hy_mt_jni"
            # Universal Android 12+ ARM64 (Snapdragon 865/870/888 & Dimensity 1200/8100+) + KleidiAI runtime kernels
            $extraFlags += "-DGGML_CPU_KLEIDIAI=ON"
            $extraFlags += "-DCMAKE_C_FLAGS=-march=armv8.2-a+dotprod+fp16"
            $extraFlags += "-DCMAKE_CXX_FLAGS=-march=armv8.2-a+dotprod+fp16"
        }
        "arm64-v8a-i8mm" {
            $abi = "arm64-v8a"
            $libName = "hy_mt_jni_i8mm"
            # Flagship Snapdragon 8 Gen 1/2/3/Elite & Dimensity 9000/9200/9300/9400: native ARMv8.6 i8mm + KleidiAI
            $extraFlags += "-DGGML_CPU_KLEIDIAI=ON"
            $extraFlags += "-DCMAKE_C_FLAGS=-march=armv8.2-a+dotprod+fp16+i8mm"
            $extraFlags += "-DCMAKE_CXX_FLAGS=-march=armv8.2-a+dotprod+fp16+i8mm"
        }
        default {
            throw "Unknown build target: $target"
        }
    }

    Write-Output "================ Building lib${libName}.so for $target ($abi) ================"
    $buildDir = "$cacheRoot\build-$target"
    New-Item -ItemType Directory -Force -Path $buildDir | Out-Null

    & cmake -G Ninja `
        -S $srcDir `
        -B $buildDir `
        "-DCMAKE_TOOLCHAIN_FILE=$toolchain" `
        "-DANDROID_ABI=$abi" `
        "-DANDROID_PLATFORM=android-31" `
        "-DANDROID_STL=c++_static" `
        "-DCMAKE_BUILD_TYPE=Release" `
        "-DHY_MT_TARGET_NAME=$libName" `
        @extraFlags
    if ($LASTEXITCODE -ne 0) { throw "CMake configure failed for $target" }

    & cmake --build $buildDir --target $libName -j $jobs
    if ($LASTEXITCODE -ne 0) { throw "CMake build failed for $target" }

    $outSo = "$buildDir\lib${libName}.so"
    if (-not (Test-Path $outSo)) { throw "Missing $outSo" }

    $dstDir = "$jniLibsRoot\$abi"
    New-Item -ItemType Directory -Force -Path $dstDir | Out-Null
    Copy-Item -Force $outSo "$dstDir\lib${libName}.so"
    if (Test-Path $stripExe) {
        & $stripExe --strip-unneeded "$dstDir\lib${libName}.so"
    }
    $sizeMb = [Math]::Round((Get-Item "$dstDir\lib${libName}.so").Length / 1MB, 2)
    Write-Output "[OK] $dstDir\lib${libName}.so ($sizeMb MB)"
}
