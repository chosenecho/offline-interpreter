cmake_minimum_required(VERSION 3.22.1)
project(hy_mt_jni)

set(LLAMA_DIR "${CMAKE_CURRENT_SOURCE_DIR}/third_party/llama.cpp")

add_library(hy_mt_jni SHARED
    hy_mt_jni.cpp
)

find_library(log-lib log)

if(EXISTS "${LLAMA_DIR}/CMakeLists.txt")
    message(STATUS "Found llama.cpp at ${LLAMA_DIR} -> enabling real Hy-MT3-1.8B IQ2_M inference!")
    set(BUILD_SHARED_LIBS OFF CACHE BOOL "" FORCE)
    set(LLAMA_BUILD_COMMON OFF CACHE BOOL "" FORCE)
    set(LLAMA_BUILD_TESTS OFF CACHE BOOL "" FORCE)
    set(LLAMA_BUILD_EXAMPLES OFF CACHE BOOL "" FORCE)
    set(LLAMA_BUILD_SERVER OFF CACHE BOOL "" FORCE)
    set(LLAMA_BUILD_TOOLS OFF CACHE BOOL "" FORCE)
    set(LLAMA_CURL OFF CACHE BOOL "" FORCE)
    set(GGML_OPENMP OFF CACHE BOOL "" FORCE)

    add_subdirectory("${LLAMA_DIR}" "${CMAKE_CURRENT_BINARY_DIR}/llama_build" EXCLUDE_FROM_ALL)

    target_compile_definitions(hy_mt_jni PRIVATE ENABLE_LLAMA_CPP=1)
    target_include_directories(hy_mt_jni PRIVATE "${LLAMA_DIR}/include" "${LLAMA_DIR}/ggml/include")
    target_link_libraries(hy_mt_jni llama ${log-lib})
else()
    message(STATUS "third_party/llama.cpp not found -> building hy_mt_jni in Stub mode (run setup_native_deps.ps1 to enable real inference)")
    target_link_libraries(hy_mt_jni ${log-lib})
endif()
