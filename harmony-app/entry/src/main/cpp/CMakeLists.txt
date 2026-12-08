cmake_minimum_required(VERSION 3.22.1)
project(offline_ai_napi LANGUAGES C CXX)

set(CMAKE_CXX_STANDARD 17)
set(CMAKE_CXX_STANDARD_REQUIRED ON)

option(ENABLE_LLAMA_CPP "Link llama.cpp statically into liboffline_ai_napi.so" ON)
set(LLAMA_CPP_DIR "" CACHE PATH "Path to llama.cpp source directory")

add_library(offline_ai_napi SHARED
    napi_bridge.cpp
    segmenter_engine.cpp
    funasr_engine.cpp
    campp_engine.cpp
    translator_engine.cpp
)
target_include_directories(offline_ai_napi PRIVATE "${CMAKE_CURRENT_SOURCE_DIR}")

if(ENABLE_LLAMA_CPP AND EXISTS "${LLAMA_CPP_DIR}/CMakeLists.txt")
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
    target_compile_definitions(offline_ai_napi PRIVATE ENABLE_LLAMA_CPP=1)
    target_include_directories(offline_ai_napi PRIVATE "${LLAMA_CPP_DIR}/include")
    target_link_libraries(offline_ai_napi PRIVATE llama)
endif()

target_link_libraries(offline_ai_napi PRIVATE
    ace_napi.z
    dl
)
