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
        NpuBackendRegistry::instance().register_backend(
            []() -> std::unique_ptr<NpuRunnerInterface> { return std::make_unique<NnrtOmcRunner>(); },
            []() -> NpuDeviceReport { return NnrtOmcRunner::probe_hiai_device(); });

        if (void* lib = dlopen("libqos.so", RTLD_LAZY)) {
            static auto fn = reinterpret_cast<int (*)(int)>(dlsym(lib, "OH_QoS_SetThreadQoS"));
            if (fn) {
                PlatformHooks::instance().set_qos_hook([](ThreadQosClass q) {
                    static constexpr int kMap[] = {0, 1, 2, 3, 5};
                    const int i = static_cast<int>(q);
                    (void)fn((i >= 0 && i < 5) ? kMap[i] : 2);
                });
            }
        }
        if (void* lib = dlopen("libhitrace_ndk.z.so", RTLD_LAZY)) {
            static auto fn_s = reinterpret_cast<void (*)(const char*)>(dlsym(lib, "OH_HiTrace_StartTrace"));
            static auto fn_e = reinterpret_cast<void (*)()>(dlsym(lib, "OH_HiTrace_FinishTrace"));
            if (fn_s && fn_e) PlatformHooks::instance().set_trace_hooks([](const char* n) { fn_s(n); }, []() { fn_e(); });
        }
        if (void* lib = dlopen("libhilog_ndk.z.so", RTLD_LAZY)) {
            static auto fn = reinterpret_cast<int (*)(int, int, unsigned int, const char*, const char*, ...)>(dlsym(lib, "OH_LOG_Print"));
            if (fn) {
                PlatformHooks::instance().set_log_hook([](int lvl, const char* tag, const char* msg) {
                    (void)fn(0, lvl >= 2 ? 6 : (lvl == 1 ? 5 : 4), 0x3212u, tag, "%{public}s", msg);
                });
            }
        }
    });
}

}  // namespace offline_ai
