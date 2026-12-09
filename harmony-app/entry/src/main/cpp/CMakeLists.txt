cmake_minimum_required(VERSION 3.22.1)
project(offline_ai_napi LANGUAGES C CXX)

set(CMAKE_CXX_STANDARD 17)
set(CMAKE_CXX_STANDARD_REQUIRED ON)
set(CMAKE_POSITION_INDEPENDENT_CODE ON)

option(ENABLE_LLAMA_CPP "Link llama.cpp statically into liboffline_ai_napi.so" ON)
option(BUILD_MATE80_BENCH "Build the standalone benchmark from the same inference sources" OFF)
set(LLAMA_CPP_DIR "" CACHE PATH "Path to llama.cpp source directory")

add_library(offline_ai_napi SHARED
    napi_bridge.cpp
    segmenter_engine.cpp
    qwen3_asr_engine.cpp
    funasr_engine.cpp
    campp_engine.cpp
    translator_engine.cpp
)
target_include_directories(offline_ai_napi PRIVATE "${CMAKE_CURRENT_SOURCE_DIR}")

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
    set(LLAMA_BUILD_MTMD ON CACHE BOOL "" FORCE)
    set(MTMD_VIDEO OFF CACHE BOOL "" FORCE)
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
    target_compile_definitions(offline_ai_napi PRIVATE ENABLE_LLAMA_CPP=1)
    target_include_directories(offline_ai_napi PRIVATE "${LLAMA_CPP_DIR}/include")
    target_link_libraries(offline_ai_napi PRIVATE llama mtmd)
    if(BUILD_MATE80_BENCH)
        add_executable(bench_mate80 ../../../../tools/bench_mate80.cpp
            funasr_engine.cpp translator_engine.cpp campp_engine.cpp)
        target_include_directories(bench_mate80 PRIVATE "${CMAKE_CURRENT_SOURCE_DIR}" "${LLAMA_CPP_DIR}/include")
        target_compile_definitions(bench_mate80 PRIVATE ENABLE_LLAMA_CPP=1)
        target_link_libraries(bench_mate80 PRIVATE llama dl)
    endif()
endif()

target_link_libraries(offline_ai_napi PRIVATE
    ace_napi.z
    dl
)
