cmake_minimum_required(VERSION 3.20)
project(vlcore LANGUAGES CXX)

# 共享核心：iOS 侧由 Xcode 直接编译这些源码；Android 侧由 app/src/main/cpp 的
# CMake 通过 add_subdirectory 引入；桌面用于单测。
option(VLCORE_WITH_ORT "编译 ONNX Runtime 版面引擎" OFF)
option(VLCORE_WITH_LLAMA "编译 llama.cpp 视觉引擎" OFF)
option(VLCORE_WITH_OPENCV "编译 OpenCV LSD 传统兜底" OFF)
option(VLCORE_BUILD_TESTS "构建桌面单元测试" ON)

add_library(vlcore STATIC
    src/core.cpp
    # 阶段二 · 模型族：对话包装 / 提示词 / 整页输出解析（paddle / dots / surya / nuqta）
    src/vlm_family.cpp
    src/geometry.cpp
    src/pipeline.cpp
    # 传统 OCR 线（PP-StructureV3）：纯逻辑 + 整页编排
    src/ocr_core.cpp
    src/ocr_pipeline.cpp
    src/vlcore_c.cpp
    # 文档边缘检测：线段→四边形后处理（M-LSD 与 OpenCV LSD 共用）
    src/frame_lines.cpp
    src/frame_lsd.cpp
    # 引擎文件自带 #if 分支：未开启开关时只编译出「返回 nullptr + 可读错误」的工厂，
    # 保证核心与 C 门面永远能链接。
    src/engines/ort_layout.cpp
    src/engines/ort_orientation.cpp
    src/engines/ort_scan.cpp
    src/engines/ort_mlsd.cpp
    src/engines/ort_moire.cpp
    src/engines/ort_text_det.cpp
    src/engines/ort_text_rec.cpp
    src/engines/mtmd_vlm.cpp
    src/engines/llama_translate.cpp
)
target_include_directories(vlcore PUBLIC ${CMAKE_CURRENT_SOURCE_DIR}/include)
target_compile_features(vlcore PUBLIC cxx_std_17)

# MSVC 默认按本地代码页（简体中文机器是 936）读源码：UTF-8 的中文注释/字符串会被拆坏，
# 甚至出现「UTF-8 尾字节被当成反斜杠 → 续行吞掉下一行」的「意外 #elif」。源码里中文注释很多，
# 单独构建 shard（桌面单测）时必须显式声明按 UTF-8 读。
if(MSVC)
    target_compile_options(vlcore PUBLIC /utf-8)
endif()

if(VLCORE_WITH_ORT)
    target_compile_definitions(vlcore PUBLIC VLCORE_WITH_ORT=1)
    # 非 CMake 集成的消费方（例如 Flutter iOS 的 libvlcore.a）只需要头文件，
    # 真正的 ONNX Runtime 二进制由 App 侧链接 / 嵌入。这里显式接受一个头目录，
    # 避免依赖 `__has_include` 在框架搜索路径上的隐式行为。
    if(DEFINED VLCORE_ORT_INCLUDE_DIR)
        target_include_directories(vlcore PRIVATE ${VLCORE_ORT_INCLUDE_DIR})
    endif()
    if(DEFINED ONNXRUNTIME_INCLUDE_DIR)
        target_include_directories(vlcore PRIVATE ${ONNXRUNTIME_INCLUDE_DIR})
    endif()
    if(DEFINED ONNXRUNTIME_LIBRARY)
        target_link_libraries(vlcore PUBLIC ${ONNXRUNTIME_LIBRARY})
    endif()
endif()

if(VLCORE_WITH_LLAMA)
    target_compile_definitions(vlcore PUBLIC VLCORE_WITH_LLAMA=1)
    # iOS 上 llama 以 llama.framework 形式提供，头文件通过 `-F` + <llama/…> 解析；
    # Flutter iOS 的静态库构建仍把框架目录显式传进来，便于日志与排错。
    if(DEFINED VLCORE_LLAMA_INCLUDE_DIR)
        target_include_directories(vlcore PRIVATE ${VLCORE_LLAMA_INCLUDE_DIR})
    endif()
    if(TARGET llama)
        target_link_libraries(vlcore PUBLIC llama)
    endif()
    if(TARGET mtmd)
        target_link_libraries(vlcore PUBLIC mtmd)
    endif()
endif()

# OpenCV 只用于「文档边缘检测」的传统 LSD 兜底，是可选依赖：
# 不开启时 frame_lsd.cpp 退化成「兜底不可用」，其余功能不受影响。
if(VLCORE_WITH_OPENCV)
    target_compile_definitions(vlcore PUBLIC VLCORE_WITH_OPENCV=1)
    if(DEFINED VLCORE_OPENCV_INCLUDE_DIR)
        target_include_directories(vlcore PRIVATE ${VLCORE_OPENCV_INCLUDE_DIR})
        # 消费方自行链接（iOS 的 opencv2.framework 是静态框架，只能链接不能嵌入）。
        if(DEFINED VLCORE_OPENCV_LIBRARY)
            target_link_libraries(vlcore PUBLIC ${VLCORE_OPENCV_LIBRARY})
        endif()
    else()
        find_package(OpenCV REQUIRED COMPONENTS core imgproc)
        target_include_directories(vlcore PRIVATE ${OpenCV_INCLUDE_DIRS})
        target_link_libraries(vlcore PUBLIC ${OpenCV_LIBS})
    endif()
else()
    # 显式关掉 `__has_include` 自动探测：否则机器上恰好装了 OpenCV 头文件却没链库时，
    # 会「探测成功但链接失败」，把一个可选兜底变成构建阻断。CMake 路径必须确定。
    target_compile_definitions(vlcore PUBLIC VLCORE_WITHOUT_OPENCV=1)
endif()

if(VLCORE_BUILD_TESTS)
    enable_testing()
    add_subdirectory(tests)
endif()
