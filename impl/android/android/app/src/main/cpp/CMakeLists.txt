cmake_minimum_required(VERSION 3.22)
project(vlocr_ffi CXX)

set(CMAKE_CXX_STANDARD 17)
set(CMAKE_CXX_STANDARD_REQUIRED ON)

# ---------------------------------------------------------------------------
# 共享核心：与 impl/ios 编译的是同一份源码（impl/shard）
# 目录层级：impl/android/android/app/src/main/cpp → impl/shard
# ---------------------------------------------------------------------------
set(SHARD_DIR ${CMAKE_CURRENT_SOURCE_DIR}/../../../../../../shard)
if(NOT EXISTS ${SHARD_DIR}/CMakeLists.txt)
    message(FATAL_ERROR "找不到共享核心：${SHARD_DIR}")
endif()

# ---------------------------------------------------------------------------
# ONNX Runtime（scripts/fetch-onnxruntime-android.sh 解出 headers + .so）
# ---------------------------------------------------------------------------
set(ORT_ROOT ${CMAKE_CURRENT_SOURCE_DIR}/onnxruntime)
set(ORT_ENABLED OFF)
if(EXISTS ${ORT_ROOT}/libonnxruntime.so AND EXISTS ${ORT_ROOT}/onnxruntime_c_api.h)
    add_library(onnxruntime SHARED IMPORTED)
    set_target_properties(onnxruntime PROPERTIES IMPORTED_LOCATION ${ORT_ROOT}/libonnxruntime.so)
    set(ORT_ENABLED ON)
else()
    message(WARNING "未找到 ${ORT_ROOT}/libonnxruntime.so：本次构建不含 ONNX 引擎（先跑 scripts/fetch-onnxruntime-android.sh）")
endif()

# ---------------------------------------------------------------------------
# llama.cpp（scripts/build-llama-android.sh 把源码放到 cpp/llama.cpp）
#
# Snapdragon NPU / GPU 加速（见 llama.cpp docs/backend/snapdragon/README.md）：
#   · VLCR_LLAMA_OPENCL=ON  → 走 Adreno GPU（GGML_OPENCL）
#   · VLCR_LLAMA_HEXAGON=ON → 走 Hexagon HTP（GGML_HEXAGON，需要 Qualcomm 工具链）
# 本仓库的默认构建走下面的 VLCR_LLAMA_PREBUILT：Hexagon 需要
# `ghcr.io/snapdragon-toolchain/arm64-android:v0.8` 容器（见 scripts/build-llama-snapdragon.sh）。
# ---------------------------------------------------------------------------
option(VLCR_LLAMA_OPENCL "启用 llama.cpp OpenCL（Adreno GPU）后端" OFF)
option(VLCR_LLAMA_HEXAGON "启用 llama.cpp Hexagon HTP（Snapdragon NPU）后端" OFF)

# ---------------------------------------------------------------------------
# 预编译 llama.cpp（Hexagon/OpenCL 齐全的共享库）
#
# 普通 NDK 无法编译 Hexagon HTP：它需要 Qualcomm Hexagon SDK + Docker 工具链
# （ghcr.io/snapdragon-toolchain/arm64-android）。CI 在容器里把 llama.cpp 编成
# libllama.so / libmtmd.so / libggml*.so，本工程只负责：
#   1. 用预编译头文件编译 impl/shard；
#   2. 链接 libllama.so + libmtmd.so + libggml.so + libggml-base.so；
#   3. 所有 .so 由 jniLibs 打进 APK，运行时由 llama_devices.hpp 选 HTP → OpenCL → CPU。
# 这样同一份 APK 在 Snapdragon 上走 NPU、其他 Adreno 设备走 GPU、再不行走 CPU。
# ---------------------------------------------------------------------------
option(VLCR_LLAMA_PREBUILT "使用预编译 llama.cpp 共享库（Hexagon/OpenCL 随包分发）" OFF)
set(VLCR_LLAMA_PREBUILT_DIR "" CACHE PATH "预编译 llama.cpp 目录（含 include/ 与 lib/）")

# ggml-opencl 的 CMake 会 find_package(OpenCL REQUIRED)。普通 Android NDK 不自带
# OpenCL SDK，直接打开会让整个 APK 构建失败；这里先探测，缺失时自动退回 CPU。
# 需要 Adreno GPU 时用 Qualcomm / Snapdragon 工具链（或提供 OpenCL SDK）再打开。
if(VLCR_LLAMA_OPENCL)
    find_package(OpenCL QUIET)
    if(NOT OpenCL_FOUND)
        message(WARNING "未找到 OpenCL SDK：VLCR_LLAMA_OPENCL 自动关闭，llama.cpp 使用 CPU 后端")
        set(VLCR_LLAMA_OPENCL OFF)
    endif()
endif()
if(NOT DEFINED HEXAGON_SDK_ROOT AND DEFINED ENV{HEXAGON_SDK_ROOT})
    set(HEXAGON_SDK_ROOT "$ENV{HEXAGON_SDK_ROOT}")
endif()
if(VLCR_LLAMA_HEXAGON AND NOT DEFINED HEXAGON_SDK_ROOT AND NOT DEFINED ENV{HEXAGON_SDK_ROOT})
    message(FATAL_ERROR
        "VLCR_LLAMA_HEXAGON=ON 需要 Qualcomm Hexagon SDK。请在 "
        "ghcr.io/snapdragon-toolchain/arm64-android:v0.8 容器内构建，并设置 "
        "HEXAGON_SDK_ROOT（见 llama.cpp docs/backend/snapdragon/README.md）。")
endif()

set(LLAMA_DIR ${CMAKE_CURRENT_SOURCE_DIR}/llama.cpp)
set(LLAMA_ENABLED OFF)
set(LLAMA_INCLUDE_DIRS "")
if(VLCR_LLAMA_PREBUILT)
    if(NOT EXISTS "${VLCR_LLAMA_PREBUILT_DIR}/include/llama.h")
        message(FATAL_ERROR
            "VLCR_LLAMA_PREBUILT=ON 但找不到 ${VLCR_LLAMA_PREBUILT_DIR}/include/llama.h；"
            "先用 scripts/build-llama-snapdragon.sh 产出预编译包。")
    endif()
    # ggml 与 ggml-base 都必须显式 import：llama_devices.hpp 直接调用
    # ggml_backend_dev_backend_reg / reg_name / dev_name，这些符号定义在
    # libggml-base.so（ggml-backend.cpp）；imported 目标不会传递依赖。
    foreach(lib llama mtmd ggml ggml-base)
        if(NOT EXISTS "${VLCR_LLAMA_PREBUILT_DIR}/lib/lib${lib}.so")
            message(FATAL_ERROR "预编译包缺少 lib/lib${lib}.so：${VLCR_LLAMA_PREBUILT_DIR}")
        endif()
        add_library(${lib} SHARED IMPORTED)
        set_target_properties(${lib} PROPERTIES
            IMPORTED_LOCATION "${VLCR_LLAMA_PREBUILT_DIR}/lib/lib${lib}.so")
    endforeach()
    set(LLAMA_ENABLED ON)
    set(LLAMA_INCLUDE_DIRS "${VLCR_LLAMA_PREBUILT_DIR}/include")
    message(STATUS "使用预编译 llama.cpp：${VLCR_LLAMA_PREBUILT_DIR}")
elseif(EXISTS ${LLAMA_DIR}/CMakeLists.txt)
    set(LLAMA_BUILD_TESTS OFF CACHE BOOL "" FORCE)
    set(LLAMA_BUILD_EXAMPLES OFF CACHE BOOL "" FORCE)
    set(LLAMA_BUILD_TOOLS OFF CACHE BOOL "" FORCE)
    set(LLAMA_BUILD_SERVER OFF CACHE BOOL "" FORCE)
    set(LLAMA_BUILD_COMMON OFF CACHE BOOL "" FORCE)
    set(LLAMA_BUILD_MTMD ON CACHE BOOL "" FORCE)
    set(BUILD_SHARED_LIBS OFF CACHE BOOL "" FORCE)
    set(GGML_OPENMP OFF CACHE BOOL "" FORCE)
    set(GGML_LLAMAFILE OFF CACHE BOOL "" FORCE)
    if(VLCR_LLAMA_OPENCL)
        set(GGML_OPENCL ON CACHE BOOL "" FORCE)
    else()
        set(GGML_OPENCL OFF CACHE BOOL "" FORCE)
    endif()
    if(VLCR_LLAMA_HEXAGON)
        set(GGML_HEXAGON ON CACHE BOOL "" FORCE)
        # 两张 HTP 时可用 HTP0:0,HTP0:1；默认单卡。
        set(GGML_HEXAGON_DEVICES "HTP0" CACHE STRING "" FORCE)
    else()
        set(GGML_HEXAGON OFF CACHE BOOL "" FORCE)
    endif()
    add_subdirectory(${LLAMA_DIR} llama.cpp)
    if(TARGET llama AND TARGET mtmd)
        set(LLAMA_ENABLED ON)
        set(LLAMA_INCLUDE_DIRS
            ${LLAMA_DIR}/tools/mtmd
            ${LLAMA_DIR}/include
            ${LLAMA_DIR}/ggml/include)
    else()
        message(WARNING "llama.cpp 未提供 llama/mtmd 目标：本次构建不含本地 VLM")
    endif()
else()
    message(WARNING "未找到 ${LLAMA_DIR}：本次构建不含本地 VLM（先跑 scripts/build-llama-android.sh）")
endif()

# ---------------------------------------------------------------------------
# 共享核心本体
# ---------------------------------------------------------------------------
set(VLCORE_BUILD_TESTS OFF CACHE BOOL "" FORCE)
add_subdirectory(${SHARD_DIR} shard)

if(ORT_ENABLED)
    target_compile_definitions(vlcore PUBLIC VLCORE_WITH_ORT=1)
    target_include_directories(vlcore PUBLIC ${ORT_ROOT})
    target_link_libraries(vlcore PUBLIC onnxruntime)
else()
    target_compile_definitions(vlcore PRIVATE VLCORE_WITHOUT_ORT=1)
endif()

if(LLAMA_ENABLED)
    target_compile_definitions(vlcore PUBLIC VLCORE_WITH_LLAMA=1)
    if(VLCR_LLAMA_PREBUILT)
        # imported 目标没有 INTERFACE 依赖信息，ggml / ggml-base 必须显式列出：
        # llama_devices.hpp 用到的 ggml_backend_dev_backend_reg / reg_name /
        # dev_name 定义在 ggml-backend.cpp（属于 libggml-base.so）。
        target_link_libraries(vlcore PUBLIC llama mtmd ggml ggml-base)
    else()
        target_link_libraries(vlcore PUBLIC llama mtmd)
    endif()
    target_include_directories(vlcore PRIVATE ${LLAMA_INCLUDE_DIRS})
else()
    target_compile_definitions(vlcore PRIVATE VLCORE_WITHOUT_LLAMA=1)
endif()

# ---------------------------------------------------------------------------
# Flutter FFI 入口：libvlocr.so 导出 impl/shard 的 C 门面（vlcore_*）。
#
# --whole-archive 保证静态库里的 vlcore_c.o 被整包拉进来：Dart 侧用
# DynamicLibrary.lookup 按名字取符号，不依赖任何 JNI 引用。
# ---------------------------------------------------------------------------
add_library(vlocr SHARED vlcore_ffi.cpp)
target_link_libraries(vlocr PRIVATE
    "-Wl,--whole-archive" vlcore "-Wl,--no-whole-archive"
    android log)
