# impl/android · VLOCR Flutter 版（Android）

`impl/android` 是 iOS App（`impl/ios`）的 **Flutter 1:1 复刻**：识别、项目、扫描、
增强、模型预设、模型文件、翻译、日志与后台队列都按 iOS 的交互和状态机重写，
原生推理共用 `impl/shard` 的 C 门面（dart:ffi 直接调用，不再保留 JNI / Kotlin 实现）。

## 1. 技术栈

| 环节 | 选型 |
|---|---|
| UI | Flutter 3.35+ / Material 3（自定义主题，`lib/src/ui/`） |
| 共享逻辑 | `impl/shard`（C++17），通过 `libvlocr.so` 的 `vlcore_*` C API + `dart:ffi` |
| 版面 / 方向 / 展平 / 去摩尔纹 / 增强 | ONNX Runtime C API；Android 优先 **NNAPI**（NPU/GPU），失败回落 CPU |
| VLM / 翻译 | llama.cpp + libmtmd（GGUF）；CPU 兜底，可选 OpenCL（Adreno GPU）/ Hexagon HTP（Snapdragon NPU） |
| 相机 / 相册 / 文件 | `camera` / `image_picker` / `file_picker` |
| 本地存储 | `path_provider` + `shared_preferences` + JSON 清单（与 iOS 的磁盘结构一致） |

## 2. 目录

```
impl/android/
├── pubspec.yaml
├── lib/
│   ├── main.dart
│   └── src/
│       ├── app/root.dart                 三 tab：识别 / 项目 / 设置
│       ├── core/                         模型清单、预设、扫描/识别/翻译流水线、FFI
│       ├── features/
│       │   ├── projects/                 项目列表 / 详情 / 导入
│       │   ├── recognize/                识别首页 / 页面详情 / 图像叠加层
│       │   ├── scan/                     相机 / 四角裁剪 / 增强 / 扫描流程容器
│       │   └── settings/                 模型预设 / 模型文件 / 翻译 / 日志
│       └── ui/                           theme / 通用组件
├── android/                              Flutter Android 原生工程（Java host，无 Kotlin）
│   └── app/src/main/
│       ├── cpp/
│       │   ├── CMakeLists.txt            add_subdirectory(impl/shard) + ORT + llama.cpp
│       │   └── vlcore_ffi.cpp            只保留一个导出探针，符号由 --whole-archive 带入
│       ├── jniLibs/arm64-v8a/            libonnxruntime.so（脚本解出）
│       └── java/ai/ocrframe/vlocr/MainActivity.java
└── scripts/
    ├── fetch-onnxruntime-android.sh      解出 ORT 头文件 + arm64 .so
    └── build-llama-android.sh            克隆 llama.cpp 源码（NDK 编译）
```

> 旧版 Jetpack Compose / Kotlin（`MainActivity.kt`、`VlEngine.kt`、`RecognizeViewModel.kt`、
> `ui/*.kt`、`vlcore_jni.cpp`）已全部移除；Android 侧不再有 JNI 胶水，Dart 直接走 C ABI。

## 3. 与 iOS 的平台差异

Flutter 代码是同一份，但部分能力按平台裁剪；UI 上以「可见但置灰」表达不可用，
而不是偷偷隐藏选项，保证两端预设结构一致。

| 能力 | iOS | Android Flutter |
|---|---|---|
| 去摩尔纹检测方案 | Core ML `.mlpackage`（默认）/ ONNX | **只有 ONNX**；`.mlpackage` 在下拉里可见但灰色不可选 |
| 文档边缘检测「系统框图」 | iOS Vision | 无 Vision；下拉可见但置灰，实际用 docaligner / M-LSD |
| 远程 VLM（OpenAI 兼容） | 支持 | 不支持（Dart FFI 同步回调无法安全阻塞 HTTP），固定本地 GGUF |
| 文档增强 | Core ML / Metal | ONNX DocRes；失败回落纯 Dart 滤镜 |
| 后台队列 | BGTaskScheduler | 无 WorkManager；只在 App 进入后台时保存队列状态，回到前台继续 |
| 原生入口 | ObjC++ 调 C 门面 | `dart:ffi` 调同一套 C 门面 |

## 4. 构建

### 4.1 CI（推荐）

`.github/workflows/android-apk.yml`：

- **每次 push** 到 `main` / `master` 自动产出 release APK；
- 也可在 Actions 页面手动 `Run workflow`：
  - `with_llama`：是否编译本地 VLM（关闭则只能走远程模式）。

缓存分层：Flutter SDK（`subosito/flutter-action` 内置）、pub（`~/.pub-cache` + `.dart_tool`）、
Gradle（`~/.gradle`）、llama.cpp 源码、ONNX Runtime、CMake 目标文件（`build/.cxx`）。

CI 固定安装 **NDK 27.0.12077973**、**CMake 3.22.1**、**platform 36**（Flutter 插件要求），
并通过 `ANDROID_NDK_VERSION` / `ANDROID_CMAKE_VERSION` 传给 Gradle。

下载 artifact `VLOCR-flutter-apk` → `app-release.apk`（debug 证书签名，可直接 sideload）。

### 4.2 本机

前置：Flutter 3.35+、JDK 17、Android SDK platform 36、NDK 27、CMake 3.22+。

```bash
cd impl/android

# ① 原生依赖（首次 / 清缓存后）
bash scripts/fetch-onnxruntime-android.sh    # 头文件 + so（同时放进 jniLibs）
bash scripts/build-llama-android.sh          # 克隆 llama.cpp（Gradle 构建时编译）

# ② Dart 依赖与构建
flutter pub get
flutter build apk --release

# 产物：build/app/outputs/flutter-apk/app-release.apk
adb install -r build/app/outputs/flutter-apk/app-release.apk
```

不要用 `flutter build apk --debug` 做真机推理：debug native 是 `-O0`，0.9B 模型会慢到不可用。

### 4.3 ONNX Runtime 的 .so 必须进 APK

`libonnxruntime.so` 作为 imported shared library 链接，AGP 不会自动打包。
`fetch-onnxruntime-android.sh` 会额外复制到 `android/app/src/main/jniLibs/arm64-v8a/`，
否则运行时报 `dlopen failed: library "libonnxruntime.so" not found`。

## 5. 加速后端

### 5.1 ONNX Runtime：NNAPI（NPU / GPU）

`impl/shard/src/engines/ort_*.cpp` 在 Android 上先尝试 `NnapiExecutionProvider`，
创建失败或算子不支持时自动回落到 CPU EP。无需在 UI 暴露任何开关；
日志里会记录实际使用的 provider。

### 5.2 llama.cpp：OpenCL（Adreno GPU）与 Hexagon（Snapdragon NPU）

参考 llama.cpp 官方文档：
<https://github.com/ggml-org/llama.cpp/blob/master/docs/backend/snapdragon/README.md>

| 后端 | CMake 开关 | 说明 |
|---|---|---|
| OpenCL | `-DVLCR_LLAMA_OPENCL=ON` | 默认关闭；需要 OpenCL SDK，缺失时 CMake 自动回落 CPU |
| Hexagon HTP | `-DVLCR_LLAMA_HEXAGON=ON` | 需要 Qualcomm 工具链镜像（`ghcr.io/snapdragon-toolchain/arm64-android:v0.8`）与 `GGML_HEXAGON_DEVICES=HTP0` |

本机 / CI 通过环境变量传给 Gradle：

```bash
# 默认：CMake 探测 OpenCL，没有 SDK 就编译纯 CPU 版
flutter build apk --release
# 明确要求 Adreno GPU（需先提供 OpenCL SDK）：
VLCR_LLAMA_OPENCL=ON  VLCR_LLAMA_HEXAGON=OFF flutter build apk --release
# Hexagon（在 Qualcomm 工具链环境里）：
VLCR_LLAMA_OPENCL=OFF VLCR_LLAMA_HEXAGON=ON  flutter build apk --release
```

Hexagon 必须在官方工具链容器内执行（容器带 NDK r28 / OpenCL SDK / Hexagon SDK，
普通 NDK 无法编译 HTP 后端）：

```bash
docker run --rm -it -v "$PWD:/w" -w /w/impl/android \
  ghcr.io/snapdragon-toolchain/arm64-android:v0.8 bash
# 容器内先准备 Flutter / JDK 17，然后：
export HEXAGON_SDK_ROOT=/opt/hexagon/6.7.0.0   # 以镜像内实际版本为准
bash scripts/build-llama-android.sh
VLCR_LLAMA_OPENCL=OFF VLCR_LLAMA_HEXAGON=ON flutter build apk --release
```

> 普通 GitHub runner 没有 OpenCL / Hexagon SDK，因此工作流固定 `VLCR_LLAMA_HEXAGON=OFF`，
> 并显式关闭 OpenCL；NPU 加速由 ONNX Runtime 的 NNAPI EP 承担。CMake 在
> `VLCR_LLAMA_HEXAGON=ON` 但缺少 `HEXAGON_SDK_ROOT` 时会直接报错，避免产出「看起来有
> Hexagon 后端、实际只有 CPU」的 APK。

## 6. 模型准备

模型文件放 App Documents/Models/，或在「设置 → 模型文件」里逐个导入。
字段与 iOS 完全一致（`lib/src/core/model_store.dart` / `model_stages.dart`）。

阶段一（拍摄与图像处理）：

- 文档边缘检测：docaligner `.onnx` 或 M-LSD `.onnx`（M-LSD 320/512、fp16/fp32 都可）；
- 去除摩尔纹：MZNet `.onnx`（检测方案必须选 ONNX）；
- 方向分类 / 曲面展平 / 图像增强：各自 `.onnx`。

阶段二（版面与文字识别）：版面 `.onnx` + VLM `.gguf` + `-mmproj.gguf`；
传统 OCR 线：layout / det / rec `.onnx` + 字符表 `.txt`。

阶段三：翻译 `.gguf`。

### 6.1 M-LSD（`Q:\models\M-LSD_320_tiny_fp16.tflite`）

本仓库已把它转换成 ONNX 并做过 Python 推理验证：

```bash
# Windows + conda rocm-3.12（已装完整 onnxruntime）
python impl/ios/tools/export_mlsd_onnx.py \
    --src Q:/models/M-LSD_320_tiny_fp16.tflite \
    --dst impl/pc/models/mlsd/M-LSD_320_tiny_fp16.onnx

# 参考实现自检（打印四边形 / 线段 / 分数）
python impl/ios/tools/verify_mlsd_onnx.py \
    --model impl/pc/models/mlsd/M-LSD_320_tiny_fp16.onnx \
    --image <测试图>
```

产物 `impl/pc/models/mlsd/M-LSD_320_tiny_fp16.onnx` 可直接在「设置 → 模型文件 →
文档边缘检测 · M-LSD」里选择；检测方案选「M-LSD 线段检测（.onnx）」。

### 6.2 MZNet（去摩尔纹）

`.github/workflows/moire-mlpackage.yml` 有两个手动任务：

- `export`：MZNet → Core ML `.mlpackage`（iOS）；
- `export-onnx`：MZNet → ONNX（Android），并做 CPU 对拍。

本地：

```bash
python impl/ios/tools/export_moire_onnx.py \
    --repo-dir <Moire-Zero> \
    --ckpt MZNet_S_UHDM.pth \
    --size 512 --output impl/pc/models/moire/MZNet_S_UHDM.onnx --check
```

Android 只能选 ONNX；`.mlpackage` 下拉项存在但灰色，点不动。

## 7. 已知限制

1. Flutter iOS 外壳（`ios-flutter-ipa.yml`）目前只包含 Dart UI，未链接 `impl/shard` /
   ORT / llama.cpp；能启动与浏览，但推理会提示「模型不可用」。原生 Swift 版仍由
   `ios-ipa.yml` 构建。
2. 后台队列没有 WorkManager：App 被系统杀死后，队列状态保留但不会自动续跑，
   下次打开 App 时由首页横幅恢复。
3. 只编译 `arm64-v8a`。
4. 远程 VLM 模式在 Android 不可用（见 §3）。

## 8. 排错

| 现象 | 处理 |
|---|---|
| 「原生能力探测失败」 | `libvlocr.so` 没编出来 / ORT 没解包；先跑两个 scripts，再 `flutter clean` |
| 设置页「版面引擎未编译」 | 没跑 `fetch-onnxruntime-android.sh`，或头文件没解出来 |
| 「VLM 引擎未编译」 | 没跑 `build-llama-android.sh`（或 `cpp/llama.cpp` 不存在） |
| 去摩尔纹下拉的 `.mlpackage` 点不动 | 预期行为：Android 无 Core ML，请选 ONNX |
| 系统文档检测置灰 | 预期行为：Android 没有 iOS Vision |
| 选择模型后 OOM / 闪退 | 权重太大或设备内存不足；确认 ≥ 8GB，且没有同时驻留识别与翻译模型 |
| 识别结果整体错位 | 版面 ONNX 不是 PaddleX 三输入形态；用 `impl/ios/tools/verify_layout_onnx.py` 核对 |
