cmake_minimum_required(VERSION 3.20)
project(offline_ai_core LANGUAGES C CXX)

set(CMAKE_CXX_STANDARD 17)
set(CMAKE_CXX_STANDARD_REQUIRED ON)
set(CMAKE_POSITION_INDEPENDENT_CODE ON)

option(OFFLINE_AI_BUILD_TESTS "Build standalone host C++17 unit tests for native-core" OFF)

add_library(offline_ai_core STATIC
    src/campp_engine.cpp
    src/core_session.cpp
    src/inference_scheduler.cpp
    src/kokoro_tts_engine.cpp
    src/qwen3asr_engine.cpp
    src/sentence_committer.cpp
    src/silero_vad_engine.cpp
    src/speaker_clusterer.cpp
    src/text_processing.cpp
    src/transcript_assembler.cpp
    src/translator_engine.cpp
    src/vad_endpoint.cpp
)

target_include_directories(offline_ai_core PUBLIC
    "${CMAKE_CURRENT_SOURCE_DIR}/include"
    "${CMAKE_CURRENT_SOURCE_DIR}"
)

if(UNIX AND NOT APPLE)
    target_link_libraries(offline_ai_core PUBLIC pthread dl)
endif()

if(ENABLE_LLAMA_CPP)
    target_compile_definitions(offline_ai_core PUBLIC ENABLE_LLAMA_CPP=1)
    if(DEFINED LLAMA_CPP_DIR AND EXISTS "${LLAMA_CPP_DIR}/include")
        target_include_directories(offline_ai_core PUBLIC "${LLAMA_CPP_DIR}/include")
    endif()
    if(TARGET llama)
        target_link_libraries(offline_ai_core PUBLIC llama)
    endif()
endif()

if(OFFLINE_AI_BUILD_TESTS)
    enable_testing()
    add_executable(test_native_core tests/test_native_core.cpp)
    target_link_libraries(test_native_core PRIVATE offline_ai_core)
    add_test(NAME native_core_unit_tests COMMAND test_native_core)

    add_executable(test_core_logic tests/test_core_logic.cpp)
    target_link_libraries(test_core_logic PRIVATE offline_ai_core)
    add_test(NAME core_logic_unit_tests COMMAND test_core_logic)

    add_executable(test_property_suite tests/test_property_suite.cpp)
    target_link_libraries(test_property_suite PRIVATE offline_ai_core)
    add_test(NAME property_based_tests COMMAND test_property_suite)
endif()
