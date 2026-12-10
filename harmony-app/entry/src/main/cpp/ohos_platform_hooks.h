#pragma once

#include <dlfcn.h>

#include <memory>
#include <mutex>

#include "nnrt_omc_runner.h"
#include "offline_ai/npu_backend.h"
#include "offline_ai/platform_hooks.h"

namespace offline_ai {

inline void register_ohos_platform_hooks() {
    static std::once_flag once;
    std::call_once(once, []() {
        // 1. Register Kirin NPU NNRt (.omc) backend into platform-agnostic native-core registry.
        NpuBackendRegistry::instance().register_backend(
            []() -> std::unique_ptr<NpuRunnerInterface> {
                return std::make_unique<NnrtOmcRunner>();
            },
            []() -> NpuDeviceReport {
                return NnrtOmcRunner::probe_hiai_device();
            }
        );

        // 2. Dynamically load HarmonyOS Kernel Enhance Kit thread QoS (libqos.so, API 12+).
        using FnSetThreadQos = int (*)(int);
        static void* qos_lib = dlopen("libqos.so", RTLD_LAZY);
        static FnSetThreadQos fn_set_qos = qos_lib
            ? reinterpret_cast<FnSetThreadQos>(dlsym(qos_lib, "OH_QoS_SetThreadQoS"))
            : nullptr;
        if (fn_set_qos) {
            PlatformHooks::instance().set_qos_hook([](ThreadQosClass qos) {
                int ohos_level = 2;  // QOS_DEFAULT
                switch (qos) {
                    case ThreadQosClass::Background: ohos_level = 0; break;       // QOS_BACKGROUND
                    case ThreadQosClass::Utility: ohos_level = 1; break;          // QOS_UTILITY
                    case ThreadQosClass::Default: ohos_level = 2; break;          // QOS_DEFAULT
                    case ThreadQosClass::UserInitiated: ohos_level = 3; break;    // QOS_USER_INITIATED
                    case ThreadQosClass::UserInteractive: ohos_level = 5; break;  // QOS_USER_INTERACTIVE
                }
                (void)fn_set_qos(ohos_level);
            });
        }

        // 3. Dynamically load HarmonyOS HiTrace NDK (libhitrace_ndk.z.so, API 10+).
        using FnStartTrace = void (*)(const char*);
        using FnFinishTrace = void (*)(void);
        static void* trace_lib = dlopen("libhitrace_ndk.z.so", RTLD_LAZY);
        static FnStartTrace fn_start = trace_lib
            ? reinterpret_cast<FnStartTrace>(dlsym(trace_lib, "OH_HiTrace_StartTrace"))
            : nullptr;
        static FnFinishTrace fn_finish = trace_lib
            ? reinterpret_cast<FnFinishTrace>(dlsym(trace_lib, "OH_HiTrace_FinishTrace"))
            : nullptr;
        if (fn_start && fn_finish) {
            PlatformHooks::instance().set_trace_hooks(
                [](const char* name) { fn_start(name); },
                []() { fn_finish(); }
            );
        }

        // 4. Dynamically load HarmonyOS HiLog NDK (libhilog_ndk.z.so) for CoreSession & OHAudio logs.
        using FnHilogPrint = int (*)(int type, int level, unsigned int domain, const char* tag, const char* fmt, ...);
        static void* hilog_lib = dlopen("libhilog_ndk.z.so", RTLD_LAZY);
        static FnHilogPrint fn_hilog = hilog_lib
            ? reinterpret_cast<FnHilogPrint>(dlsym(hilog_lib, "OH_LOG_Print"))
            : nullptr;
        if (fn_hilog) {
            PlatformHooks::instance().set_log_hook([](int level, const char* tag, const char* msg) {
                // LOG_APP = 0; LOG_INFO = 4, LOG_WARN = 5, LOG_ERROR = 6
                const int oh_lvl = (level >= 2) ? 6 : (level == 1 ? 5 : 4);
                (void)fn_hilog(0, oh_lvl, 0x3212u, tag, "%{public}s", msg);
            });
        }
    });
}

}  // namespace offline_ai
