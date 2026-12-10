cmake_minimum_required(VERSION 3.22.1)
project(offline_ai_napi LANGUAGES C CXX)

set(CMAKE_CXX_STANDARD 17)
set(CMAKE_CXX_STANDARD_REQUIRED ON)
set(CMAKE_POSITION_INDEPENDENT_CODE ON)

option(ENABLE_LLAMA_CPP "Link llama.cpp statically into liboffline_ai_napi.so" ON)
option(BUILD_MATE80_BENCH "Build the standalone benchmark from the same inference sources" OFF)
set(LLAMA_CPP_DIR "" CACHE PATH "Path to llama.cpp source directory")
set(NATIVE_CORE_DIR "${CMAKE_CURRENT_SOURCE_DIR}/../../../../../native-core" CACHE PATH "Path to cross-platform native-core")

if(NOT EXISTS "${NATIVE_CORE_DIR}/CMakeLists.txt")
    # Also check sibling layout when staged by build_native_ohos.ps1
    if(EXISTS "${CMAKE_CURRENT_SOURCE_DIR}/../../../../native-core/CMakeLists.txt")
        set(NATIVE_CORE_DIR "${CMAKE_CURRENT_SOURCE_DIR}/../../../../native-core")
    else()
        message(FATAL_ERROR "native-core not found at ${NATIVE_CORE_DIR}")
    endif()
endif()

if(BUILD_MATE80_BENCH AND NOT ENABLE_LLAMA_CPP)
    message(FATAL_ERROR "BUILD_MATE80_BENCH requires ENABLE_LLAMA_CPP=ON")
endif()

if(ENABLE_LLAMA_CPP)
    if(NOT EXISTS "${LLAMA_CPP_DIR}/CMakeLists.txt" OR NOT EXISTS "${LLAMA_CPP_DIR}/include/llama.h")
        message(FATAL_ERROR "ENABLE_LLAMA_CPP=ON requires a complete pinned llama.cpp checkout in LLAMA_CPP_DIR")
    endif()
    file(STRINGS "${CMAKE_CURRENT_SOURCE_DIR}/../../../../tools/llama-revision.txt" expected_rev LIMIT_COUNT 1)
    find_package(Git REQUIRED)
    execute_process(COMMAND "${GIT_EXECUTABLE}" -C "${LLAMA_CPP_DIR}" rev-parse HEAD
        RESULT_VARIABLE git_rc OUTPUT_VARIABLE actual_rev OUTPUT_STRIP_TRAILING_WHITESPACE)
    if(NOT git_rc EQUAL 0 OR NOT actual_rev STREQUAL expected_rev)
        message(FATAL_ERROR "Expected pinned llama.cpp ${expected_rev} in LLAMA_CPP_DIR, found '${actual_rev}'")
    endif()
    execute_process(COMMAND "${GIT_EXECUTABLE}" -C "${LLAMA_CPP_DIR}" status --porcelain --untracked-files=all
        RESULT_VARIABLE git_rc OUTPUT_VARIABLE dirty OUTPUT_STRIP_TRAILING_WHITESPACE)
    if(NOT git_rc EQUAL 0 OR NOT dirty STREQUAL "")
        message(FATAL_ERROR "Pinned llama.cpp checkout is not clean; do not build from modified sources")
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

    add_subdirectory("${LLAMA_CPP_DIR}" llama_build EXCLUDE_FROM_ALL)
    if(TARGET ggml-cpu)
        target_compile_options(ggml-cpu PRIVATE -include "${CMAKE_CURRENT_SOURCE_DIR}/ohos_compat.h")
    endif()
endif()

add_subdirectory("${NATIVE_CORE_DIR}" native_core_build EXCLUDE_FROM_ALL)

add_library(offline_ai_napi SHARED
    napi_bridge.cpp
)
target_include_directories(offline_ai_napi PRIVATE "${CMAKE_CURRENT_SOURCE_DIR}")
target_link_libraries(offline_ai_napi PRIVATE
    offline_ai_core
    ace_napi.z
    ohaudio
    dl
)

if(ENABLE_LLAMA_CPP AND BUILD_MATE80_BENCH)
    add_executable(bench_mate80 ../../../../tools/bench_mate80.cpp)
    target_include_directories(bench_mate80 PRIVATE "${CMAKE_CURRENT_SOURCE_DIR}")
    target_link_libraries(bench_mate80 PRIVATE offline_ai_core dl)
endif()
