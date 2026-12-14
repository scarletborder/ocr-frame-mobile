// Android 上的 ONNX Runtime 执行后端选择：QNN（Hexagon NPU）→ NNAPI（设备调度
// NPU/GPU）→ CPU。
//
// ⚠️ 必须在 include 了 ONNX Runtime 头之后 include 本文件（需要 OrtApi /
// OrtSessionOptions / OrtStatus）。各引擎头文件路径不同（<onnxruntime/…> /
// <onnxruntime_c_api.h>），由调用方决定。
#pragma once

#include <cstdlib>
#include <string>
#include <vector>

#if defined(__ANDROID__)
#include <dlfcn.h>
#endif

namespace vlcore {

inline bool QnnBackendLoadable(std::string * backend_path) {
#if defined(__ANDROID__)
    // QNN EP 的 .so 由 onnxruntime-android-qnn 提供，但 HTP 后端本身不在 AAR 里：
    // 它要么由厂商放在 /vendor/lib64，要么由 APK 的 jniLibs 随包分发。这里先
    // dlopen 探测，探测不到就不注册 QNN，否则 QNN provider 会在 CreateSession
    // 阶段失败，把本可走 NNAPI/CPU 的模型一起拖死。
    static const std::string chosen = [] {
        std::vector<std::string> candidates;
        // 1) 与本库同目录（APK 的 nativeLibraryDir）。ORT 会用 backend_path 的
        //    目录去推导 libQnnSystem.so，并让 HTP 在附近找 skel；只传裸 soname
        //    时 dirname 是 "."，QNN 会在错误目录里找 system/skel 而初始化失败。
        //    所以随包分发时必须传绝对路径。
        Dl_info info{};
        if (dladdr(reinterpret_cast<void *>(&QnnBackendLoadable), &info) != 0 &&
            info.dli_fname != nullptr) {
            std::string self(info.dli_fname);
            const size_t slash = self.find_last_of('/');
            if (slash != std::string::npos) {
                const std::string dir = self.substr(0, slash);
                candidates.push_back(dir + "/libQnnHtp.so");
                // FastRPC / QNN 通过 ADSP_LIBRARY_PATH 查找 HTP skel
                // （libQnnHtpV*Skel.so）。APK 的 nativeLibraryDir 必须有真实
                // 文件（build.gradle 已开 useLegacyPackaging），再把该目录
                // 拼到系统路径前面，QNN 才能加载对应架构的 skel。
                const std::string adsp = dir + ":/vendor/lib64:/system/lib64";
                setenv("ADSP_LIBRARY_PATH", adsp.c_str(), 1);
            }
        }
        // 2) 系统 / 厂商预置路径（裸 soname 让 linker 在默认库路径里找）。
        candidates.push_back("libQnnHtp.so");
        candidates.push_back("/vendor/lib64/libQnnHtp.so");
        candidates.push_back("/vendor/lib64/hw/libQnnHtp.so");
        candidates.push_back("/system/lib64/libQnnHtp.so");

        for (const std::string & candidate : candidates) {
            void * handle = dlopen(candidate.c_str(), RTLD_NOW | RTLD_LOCAL);
            if (handle != nullptr) {
                dlclose(handle);
                return candidate;
            }
        }
        return std::string();
    }();
    if (chosen.empty()) return false;
    if (backend_path != nullptr) *backend_path = chosen;
    return true;
#else
    (void)backend_path;
    return false;
#endif
}

inline void AppendAndroidExecutionProviders(const OrtApi * api, OrtSessionOptions * options,
                                            const std::string & label) {
#if defined(__ANDROID__)
    // 1) QNN：只有 onnxruntime-android-qnn 包才注册。标准包会返回错误，继续走 NNAPI。
    //    backend_path 指向实际可加载的 HTP 后端；探测不到时直接跳过，避免
    //    CreateSession 阶段才失败。
    std::string backend_path;
    if (QnnBackendLoadable(&backend_path)) {
        const char * keys[] = {"backend_path"};
        const char * values[] = {backend_path.c_str()};
        OrtStatus * status =
            api->SessionOptionsAppendExecutionProvider(options, "QNN", keys, values, 1);
        if (status == nullptr) {
            LogLine(kLogInfo, label + "：已启用 QNN 执行后端（Hexagon NPU，" + backend_path + "）。");
            return;
        }
        api->ReleaseStatus(status);
        LogLine(kLogInfo, label + "：QNN（Hexagon NPU）注册失败，尝试 NNAPI。");
    } else {
        LogLine(kLogInfo, label + "：未找到可加载的 libQnnHtp.so，尝试 NNAPI。");
    }
    // 2) NNAPI：标准 onnxruntime-android 自带，由设备把算子分到 NPU / GPU / CPU。
    {
        OrtStatus * status =
            api->SessionOptionsAppendExecutionProvider(options, "NNAPI", nullptr, nullptr, 0);
        if (status != nullptr) {
            api->ReleaseStatus(status);
            LogLine(kLogWarn, label + "：NNAPI 执行后端不可用，使用 CPU。");
        } else {
            LogLine(kLogInfo, label + "：已启用 NNAPI 执行后端（由设备调度 NPU / GPU）。");
        }
    }
#else
    (void)api;
    (void)options;
    (void)label;
#endif
}

}  // namespace vlcore
