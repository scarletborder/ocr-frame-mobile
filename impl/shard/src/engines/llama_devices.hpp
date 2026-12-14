// llama.cpp 后端设备选择（HTP → OpenCL/Metal → CPU）。
//
// Snapdragon 上 llama.cpp 会同时注册多个后端：
//   · Hexagon HTP  → 后端注册名 "HTP"（NPU，离线/卸载时按 GPU 语义处理）
//   · Adreno GPU   → 后端注册名 "OpenCL"
//   · Apple GPU    → 后端注册名 "Metal"
//   · CPU          → 始终存在
//
// `llama_model_params.devices == nullptr` 的默认语义是「使用所有可用设备」，
// 在同时有 HTP 与 OpenCL 的机器上会把两层后端混在一起，既慢又容易在
// Hexagon 的 3.5 GB 地址窗口里失败。这里显式给出候选列表，让调用方按优先级
// 逐个尝试 `llama_model_load_from_file()`，失败再降到下一档。
//
// 只有在 include 了 llama.h（<llama/llama.h> 或 <llama.h>）之后才能 include 本文件：
// ggml_backend_dev_t 来自 ggml-backend.h，而 llama.h 已经把它带进来。
#pragma once

#include <string>
#include <vector>

#if defined(__ANDROID__)
#include <dlfcn.h>
#endif

namespace vlcore {
namespace llama_devices {

/// 一个候选后端方案。`list` 是 NULL 结尾的设备指针数组，可直接赋给
/// `llama_model_params.devices`；`n_gpu_layers = 0` 表示纯 CPU。
struct Plan {
    std::string label;
    std::vector<ggml_backend_dev_t> list;
    int n_gpu_layers = 0;

    bool UsesCpuOnly() const { return n_gpu_layers == 0 || list.empty(); }
    ggml_backend_dev_t * Devices() const {
        return list.empty() ? nullptr : const_cast<ggml_backend_dev_t *>(list.data());
    }
};

inline bool SameDeviceName(const char * a, const char * b) {
    if (a == nullptr || b == nullptr) return false;
    while (*a != '\0' && *b != '\0') {
        char ca = *a;
        char cb = *b;
        if (ca >= 'A' && ca <= 'Z') ca = static_cast<char>(ca - 'A' + 'a');
        if (cb >= 'A' && cb <= 'Z') cb = static_cast<char>(cb - 'A' + 'a');
        if (ca != cb) return false;
        ++a;
        ++b;
    }
    return *a == '\0' && *b == '\0';
}

inline std::string DisplayName(ggml_backend_dev_t dev) {
    const char * name = dev != nullptr ? ggml_backend_dev_name(dev) : nullptr;
    return name != nullptr ? std::string(name) : std::string("unknown");
}

/// Android 上先把 APK 的 nativeLibraryDir 里的后端 .so 显式注册进来。
///
/// `llama_backend_init()` 只在「一个后端都没注册」时调用 `ggml_backend_load_all()`，
/// 而后者默认只搜 `/proc/self/exe` 所在目录（app_process 的 `/system/bin`）和 cwd，
/// 不会搜 APK 的 `nativeLibraryDir`。结果就是 CPU/OpenCL/Hexagon 一个都加载不到，
/// 或者只加载到静态链进 `libllama.so` 的 CPU。这里用 `dladdr` 取本库所在的
/// nativeLibraryDir，再让 ggml 从该目录枚举 `libggml-{opencl,hexagon,cpu}.so`。
inline void PrepareBackends() {
#if defined(__ANDROID__)
    Dl_info info{};
    if (dladdr(reinterpret_cast<void *>(&PrepareBackends), &info) == 0 || info.dli_fname == nullptr) {
        return;
    }
    std::string dir(info.dli_fname);
    const size_t slash = dir.find_last_of('/');
    if (slash == std::string::npos) return;
    dir.resize(slash);
    ggml_backend_load_all_from_path(dir.c_str());
#endif
}

/// 按优先级生成候选：Hexagon NPU → GPU（OpenCL / Metal）→ CPU。
///
/// 后端注册名在不同版本/平台下略有差异，这里同时接受常见别名；
/// 任何一个都匹配不到时仍然返回 CPU 方案，保证 CPU 永远可用。
inline std::vector<Plan> BuildPlans() {
    std::vector<ggml_backend_dev_t> npu;
    std::vector<ggml_backend_dev_t> gpu;
    std::vector<ggml_backend_dev_t> cpu;

    const size_t count = ggml_backend_dev_count();
    for (size_t i = 0; i < count; ++i) {
        ggml_backend_dev_t dev = ggml_backend_dev_get(i);
        if (dev == nullptr) continue;
        ggml_backend_reg_t reg = ggml_backend_dev_backend_reg(dev);
        const char * name = reg != nullptr ? ggml_backend_reg_name(reg) : nullptr;
        if (SameDeviceName(name, "HTP") || SameDeviceName(name, "Hexagon")) {
            npu.push_back(dev);
        } else if (SameDeviceName(name, "OpenCL") || SameDeviceName(name, "GPUOpenCL") ||
                   SameDeviceName(name, "Metal") || SameDeviceName(name, "MTL")) {
            gpu.push_back(dev);
        } else if (SameDeviceName(name, "CPU")) {
            cpu.push_back(dev);
        }
    }

    std::vector<Plan> plans;
    if (!npu.empty()) {
        Plan plan;
        plan.label = std::string("Hexagon NPU (") + DisplayName(npu.front()) + ")";
        plan.list = npu;
        plan.list.push_back(nullptr);
        plan.n_gpu_layers = 999;
        plans.push_back(std::move(plan));
    }
    if (!gpu.empty()) {
        Plan plan;
        plan.label = std::string("GPU (") + DisplayName(gpu.front()) + ")";
        plan.list = gpu;
        plan.list.push_back(nullptr);
        plan.n_gpu_layers = 999;
        plans.push_back(std::move(plan));
    }

    // CPU 回退必须显式只传 CPU 设备。devices == nullptr 在 llama.cpp 里的语义是
    // 「使用全部后端」，会把刚才加载失败的 HTP/GPU 重新选回来，导致回退形同虚设。
    Plan cpu_plan;
    cpu_plan.label = "CPU";
    cpu_plan.n_gpu_layers = 0;
    cpu_plan.list = cpu;
    if (!cpu_plan.list.empty()) cpu_plan.list.push_back(nullptr);
    plans.push_back(std::move(cpu_plan));
    return plans;
}

}  // namespace llama_devices
}  // namespace vlcore
