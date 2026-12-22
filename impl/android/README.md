# impl/android · VLOCR Flutter 版（Android）

`impl/android` 是 iOS App（`impl/ios`）的 **Flutter 1:1 复刻**：识别、项目、扫描、
增强、模型预设、模型文件、翻译、日志与后台队列都按 iOS 的交互和状态机重写，
原生推理共用 `impl/shard` 的 C 门面（dart:ffi 直接调用）。
Android 侧额外有一层 Kotlin 原生代码，只承载系统级能力（一键屏幕翻译的悬浮球 / 快捷设置磁贴 /
MediaProjection 截屏 / 全局透明覆盖层 / 可选无障碍增强），不参与推理。

## 1. 技术栈

| 环节 | 选型 |
|---|---|
| UI | Flutter 3.35+ / Material 3（自定义主题，`lib/src/ui/`） |
| 共享逻辑 | `impl/shard`（C++17），通过 `libvlocr.so` 的 `vlcore_*` C API + `dart:ffi` |
| 版面 / 方向 / 展平 / 去摩尔纹 / 增强 | ONNX Runtime C API；Android 优先 **QNN（Hexagon NPU）→ NNAPI → CPU** |
| VLM / 翻译 | llama.cpp + libmtmd（GGUF）；CPU 兜底，可选 OpenCL（Adreno GPU）/ Hexagon HTP（Snapdragon NPU） |
| 相机 / 相册 / 文件 | `camera` / `image_picker` / `file_picker` |
| PDF / 系统分享 | `android.graphics.pdf.PdfRenderer` + `MethodChannel`；`ACTION_SEND` / `ACTION_SEND_MULTIPLE` intent filter |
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
│       │   ├── project_naming.dart       按来源生成默认项目名（与 iOS 同一口径）
│       │   ├── platform_bridge.dart      分享 Intent 消费 / PDF 渲染 / 快速控制跳转 MethodChannel
│       │   ├── quick_translate_bridge.dart   屏幕翻译 MethodChannel / EventChannel
│       │   └── quick_translate_pipeline.dart 截图 → 识别 → 翻译 → 回传覆盖项
│       ├── features/
│       │   ├── projects/                 项目列表 / 详情 / 导入
│       │   ├── recognize/                识别首页 / 页面详情 / 图像叠加层
│       │   ├── scan/                     相机 / 四角裁剪 / 增强 / 扫描流程容器
│       │   └── settings/                 模型预设 / 模型文件 / 翻译 / 快速控制 / 日志
│       └── ui/                           theme / 通用组件
├── android/                              Flutter Android 原生工程（Java host + Kotlin 屏幕翻译层）
│   └── app/src/main/
│       ├── cpp/
│       │   ├── CMakeLists.txt            add_subdirectory(impl/shard) + ORT + llama.cpp
│       │   └── vlcore_ffi.cpp            只保留一个导出探针，符号由 --whole-archive 带入
│       ├── jniLibs/arm64-v8a/            libonnxruntime.so（脚本解出）
│       ├── AndroidManifest.xml           分享 intent filter + 屏幕翻译权限 / 服务 / 磁贴 / 无障碍
│       ├── res/                          ic_quick_translate 图标、无障碍配置、文案
│       └── java/ai/ocrframe/vlocr/
│           ├── MainActivity.java         分享 Intent + PdfRenderer + 复用常驻 FlutterEngine
│           └── quicktranslate/           悬浮球 / 截屏 / 覆盖层 / 磁贴 / 无障碍（Kotlin）
│               ├── QuickTranslateEngineHolder.kt   单一常驻 FlutterEngine
│               ├── QuickTranslateBridge.kt         MethodChannel / EventChannel 桥接
│               ├── QuickTranslatePrefs.kt          目标语言与增强开关
│               ├── QuickTranslateController.kt     截屏调度 / 帧差分 / 纯黑检测
│               ├── QuickTranslatePermissionActivity.kt  透明 MediaProjection 授权页
│               ├── QuickTranslateCaptureService.kt     前台服务（mediaProjection）
│               ├── QuickTranslateOverlayService.kt     悬浮球 + 透明覆盖层 + 工具栏（specialUse）
│               ├── OverlayRenderView.kt            背景 / 前景采样 + 二分字号 + 手势
│               ├── QuickOverlayItem.kt             覆盖项解析
│               ├── QuickTranslateTileService.kt    快捷设置磁贴
│               └── QuickTranslateAccessibilityService.kt 可选免弹窗截屏 / 自动收起 / 音量键
└── scripts/
    ├── fetch-onnxruntime-android.sh      解出 ORT 头文件 + arm64 .so
    ├── build-llama-android.sh            克隆 llama.cpp 源码（本机 NDK 编译，无 HTP）
    ├── build-llama-snapdragon.sh         Qualcomm 容器构建 HTP + OpenCL 预编译包
    ├── stage-prebuilt-libs.sh            预编译包 → llama-prebuilt/ + jniLibs（按 SONAME 命名）
    ├── build-ios-native.sh               impl/shard → libvlcore.a（Flutter iOS 用）
    └── patch-ios-runner.rb               把 libvlcore.a / llama.framework / ORT 注入 Runner.xcodeproj
```

> 旧版 Jetpack Compose / Kotlin 推理层（`MainActivity.kt`、`VlEngine.kt`、`RecognizeViewModel.kt`、
> `ui/*.kt`、`vlcore_jni.cpp`）已全部移除；识别 / 翻译推理仍由 Dart 直接走 C ABI，
> 不保留 JNI 胶水。当前 `quicktranslate/` 下的 Kotlin 仅服务 Android 系统窗口、权限与截屏能力。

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

## 3.1 系统分享与 PDF 导入

- **分享入口**：`AndroidManifest.xml` 为 `MainActivity` 增加 `ACTION_SEND` /
  `ACTION_SEND_MULTIPLE` 的 `image/*` 与 `application/pdf` intent filter。
- **冷 / 热启动**：`onCreate` 调用 `handleShareIntent` 把分享内容复制到
  `cacheDir/share_import/<uuid>/` 并暂存为 `pendingShare`；Dart 启动后通过
  `consumeShareIntent` 取走。热启动在 `onNewIntent` 中更新后通过 `onShareIntent` 通知 Dart。
- **来源 App 名**：依次尝试 `Intent.getReferrer()`、`EXTRA_REFERRER_NAME`、
  `getCallingPackage()`，解析应用显示名；取不到时回落到 `系统`。
- **PDF 渲染**：首页「选择pdf」或分享的 PDF 经 `renderPdf` MethodChannel 交给原生
  `PdfRenderer` 逐页渲染成 JPEG（最长边 ≤2000px），Dart 读取页面图片后复用扫描 / 识别流程。
- **默认项目名**（`date = yyyy-MM-dd HH:mm`，本地时区）：

  | 来源 | 默认项目名 |
  |---|---|
  | 拍照 | `相机{date}` |
  | 相册 / 文件选图 | `图片上传{date}` |
  | 选择 PDF | `文件{原始名}-{date}` |
  | 分享图片 | `{起始软件名}图片分享{date}` |
  | 分享 PDF | `{起始软件名}文件分享{date}` |

  已有项目追加材料时沿用原项目名。实现见 `lib/src/core/project_naming.dart`。

## 3.2 一键屏幕翻译（Android）

入口与使用：

1. **设置 → 快速控制**：开启悬浮球（需悬浮窗权限，会跳转系统设置）、添加「屏幕翻译」快捷设置磁贴、
   查看悬浮窗 / 通知 / 录屏授权说明；P1 增强开关（连续翻译、滚动自动收起、触摸穿透、
   无障碍免弹窗截屏、长按音量下键触发）也在同一页。
2. **触发**：点击悬浮球 / 快捷设置磁贴 / 长按音量下键（需开启无障碍增强）/「立即翻译当前屏幕」。
   首次会弹出系统 MediaProjection 录屏授权（Android 14+ 每次重新授权；系统若提供「单个应用」选项则只截该应用）。
3. **流程**：原生隐藏悬浮球与覆盖层 → 抓帧写入 `cacheDir/quick_translate/` → EventChannel 通知 Dart →
   `QuickTranslatePipeline` 解码截图（支持框选裁剪）→ 暂停项目队列 → `ModelStageDirector.pipeline()`
   识别文字 → `ModelStageDirector.translator()`（自动卸载识别模型）逐块翻译 → MethodChannel 回传译文项
   → 原生 `OverlayRenderView` 在 `TYPE_APPLICATION_OVERLAY` 透明覆盖层原位绘制。
4. **覆盖层交互**：点击译文复制、点击空白 / 下滑 / 工具栏「关闭」退出、长按或工具栏「对比」查看原文、
   工具栏「复制」复制全部译文；连续模式下画面变化才重新识别翻译，画面未变保留上一帧。
5. **悬浮球长按菜单**：翻译屏幕、框选翻译、连续翻译开关、切换目标语言、关闭悬浮球。

权限与异常：

- 悬浮窗权限 `SYSTEM_ALERT_WINDOW`、通知权限（Android 13+）、前台服务 `mediaProjection` / `specialUse`。
- 无障碍服务默认关闭，首次开启前弹出隐私披露 dialog；`isAccessibilityTool=false`，仅在主动触发时读取屏幕；
  系统不允许 App 直接开启，只能跳转无障碍设置。服务未启用时自动回退 MediaProjection。
- 取消授权 / 权限被撤销 / 服务被杀 / 投影被停止：清理窗口与前台服务并给出可读提示；
  `FLAG_SECURE` 整屏纯黑时提示无法翻译。
- 连续模式帧差分：16×16 亮度签名平均差 < 6.0 或距上次抓帧 < 350ms 时跳过；截图缓存只保留最近 3 张。

真机验证要点（Android 13+ / 14+ / 15+ 各一台更佳）：

| 操作 | 预期 |
|---|---|
| 首次点「开启悬浮球」但未授悬浮窗权限 | 弹 dialog 说明系统不允许 App 直接授予，点「去设置」跳到本应用的悬浮窗权限页；返回后状态自动刷新 |
| 授权后开启悬浮球 → 回到任意 App 点击悬浮球 | 悬浮球从屏幕消失后再弹系统录屏授权；允许后识别翻译完成，原位覆盖层出现，底层 App 仍可见 |
| 覆盖层上点击译文 / 点击空白 / 长按 / 点工具栏关闭 | 分别复制译文、退出覆盖层、显示原文、退出并恢复悬浮球 |
| 悬浮球长按菜单 → 框选翻译 | 出现全屏暗色框选层；拖出区域松手后只翻译该区域，译文位置与框选区域对齐 |
| 切换浅色 / 深色 App、横竖屏、折叠屏 / 分屏、挖孔屏 | 覆盖层与译文块 1:1 对齐，工具栏留在安全区，不压系统栏 |
| 开启连续翻译后停留在文字变化的页面 | 按间隔重新抓帧；画面不变时不重跑；滚动页面（需无障碍增强）或切换前台 App 时自动收起 |
| 在禁止截屏的页面触发翻译 | 提示「当前页面禁止截屏（受保护内容），无法翻译」，不崩溃 |
| 授权弹窗点取消 / 系统状态栏停止录屏 / 系统回收服务 | 清理悬浮层与前台服务并提示；再次点击悬浮球可重新触发 |

## 4. 构建

### 4.1 CI（推荐）

`.github/workflows/android-apk.yml`：

- **每次 push**（任意分支）自动产出 release APK；
- 也可在 Actions 页面手动 `Run workflow`。

工作流分两个 job：

1. `native`：在 `ghcr.io/snapdragon-toolchain/arm64-android:v0.8` 容器里把 llama.cpp
   编成 `libllama/libmtmd/libggml*/libggml-htp-*`（Hexagon HTP + Adreno OpenCL 全开），
   产物作为 artifact `llama-snapdragon` 上传并缓存；
2. `build`：普通 ubuntu runner 收集预编译库 + ONNX Runtime，用
   `VLCR_LLAMA_PREBUILT=ON` 链接出 `libvlocr.so`，再打 release APK。

缓存分层：Flutter SDK（`subosito/flutter-action` 内置）、pub（`~/.pub-cache` + `.dart_tool`）、
Gradle（`~/.gradle`）、llama.cpp 源码、Snapdragon 预编译包、ONNX Runtime、CMake 目标文件
（`build/.cxx`）。预编译包按 `LLAMA_CACHE_KEY` 失效，改 llama.cpp 版本时同步改这个 key。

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

上面的本机构建只有 CPU 版 llama.cpp（没有 OpenCL / Hexagon SDK）。要得到和 CI 一样
「HTP → GPU → CPU」单包产物，需要 Docker，然后：

```bash
cd impl/android
LLAMA_REF=master bash scripts/build-llama-snapdragon.sh   # 约 20–40 分钟
bash scripts/stage-prebuilt-libs.sh                        # 拷到 llama-prebuilt/ + jniLibs
VLCR_LLAMA_PREBUILT=ON \
VLCR_LLAMA_PREBUILT_DIR="$PWD/android/app/src/main/cpp/llama-prebuilt" \
  flutter build apk --release
```

不要用 `flutter build apk --debug` 做真机推理：debug native 是 `-O0`，0.9B 模型会慢到不可用。

### 4.3 ONNX Runtime 的 .so 必须进 APK

`libonnxruntime.so` 作为 imported shared library 链接，AGP 不会自动打包。
`fetch-onnxruntime-android.sh` 会额外复制到 `android/app/src/main/jniLibs/arm64-v8a/`，
否则运行时报 `dlopen failed: library "libonnxruntime.so" not found`。

## 5. 加速后端

### 5.1 ONNX Runtime：QNN（Hexagon NPU）→ NNAPI → CPU

`scripts/fetch-onnxruntime-android.sh` 默认取 **`onnxruntime-android-qnn`**（内置
QNN Execution Provider）。`impl/shard/src/engines/ort_ep.hpp` 在 Android 上按顺序尝试：

1. `QNN`（运行时探测可加载的 `libQnnHtp.so`，优先 APK 自带，其次 `/vendor/lib64`）→ Hexagon NPU；
2. `NNAPI` → 由设备把算子调度到 NPU / GPU；
3. CPU EP（永远可用）。

`QnnBackendLoadable()` 会在注册 provider 前先 `dlopen` 探测 HTP 后端；探测不到就
直接走 NNAPI，避免 QNN provider 在 `CreateSession` 阶段失败、把本可回退的模型一起
拖死。日志里会记录实际启用的 provider。标准包没有 QNN EP，可用
`ONNXRUNTIME_VARIANT=standard` 强制回到 NNAPI + CPU 组合。

QNN 运行库（`libQnnHtp.so` / `libQnnSystem.so` / `libQnnHtpV*Skel.so`）不在 Maven
AAR 里。若 Snapdragon 工具链镜像同时设置了 `QNN_SDK_ROOT`，`build-llama-snapdragon.sh`
会把它们一起打进预编译包并随 APK 分发；没有时运行时自动回退。

### 5.2 llama.cpp：OpenCL（Adreno GPU）与 Hexagon（Snapdragon NPU）

参考 llama.cpp 官方文档：
<https://github.com/ggml-org/llama.cpp/blob/master/docs/backend/snapdragon/README.md>

**默认产物（CI 与推荐本机构建）把三档后端编进同一个 APK**：

| 优先级 | 后端 | 触发条件 |
|---|---|---|
| 1 | Hexagon NPU（`ggml-hexagon`，注册名 `HTP`） | Snapdragon 且有可用的 HTP 会话 |
| 2 | Adreno GPU（`ggml-opencl`，注册名 `OpenCL`） | 设备能加载 `libOpenCL.so` |
| 3 | CPU（`ggml-cpu`） | 以上都失败，永远可用 |

选择逻辑在 `impl/shard/src/engines/llama_devices.hpp`：它枚举
`ggml_backend_dev_count()`，按 `HTP → OpenCL/Metal → CPU` 生成候选，并在
`llama_model_load_from_file()` / `llama_init_from_model()` 失败时逐档回退，
把最终后端写进日志。不要用 `llama_model_params.devices = nullptr`：它的语义是
「所有可用设备」，会把 HTP 与 OpenCL 混在一起；CPU 档也显式只传 CPU 设备，
否则回退时会再次选中刚失败的 HTP/GPU。

Android 上 `llama_backend_init()` 自带的 `ggml_backend_load_all()` 只搜
`/proc/self/exe` 目录（`/system/bin`）与 cwd，**不会**搜 APK 的
`nativeLibraryDir`。因此初始化前先调用 `llama_devices::PrepareBackends()`：
用 `dladdr` 取本库所在目录，再 `ggml_backend_load_all_from_path()` 加载
`libggml-{hexagon,opencl,cpu}.so`。缺这一步时只会注册静态链入的 CPU。

构建方式对比：

- `scripts/build-llama-snapdragon.sh`（推荐）：Docker 调
  `ghcr.io/snapdragon-toolchain/arm64-android:v0.8`，一次编出三档后端的共享库；
- `scripts/build-llama-android.sh` + `-DVLCR_LLAMA_OPENCL/HEXAGON=ON`：只适合在
  已装 OpenCL / Hexagon SDK 的机器上直接交给 NDK 编译，普通 runner 不可用。

Hexagon skel（`libggml-htp-v73/75/79/81/85.so`）不是 AArch64 共享库，而是 DSP 侧
可执行文件。它们必须被 FastRPC 从**真实文件路径**加载，因此：

- `useLegacyPackaging = true`（APK 安装时把所有 `jniLibs` 解压到 `nativeLibraryDir`）；
- 运行时 `ggml-hexagon` 的 `htp_lib_dir()` 会从 `libggml-hexagon.so` 所在目录
  自动找到 `libggml-htp-*`，也可以用环境变量 `GGML_HEXAGON_LIBHTP_DIR` 覆盖。

> ONNX Runtime 使用 `onnxruntime-android-qnn`：QNN EP 探测成功时走 Hexagon NPU，
> 否则依次回退 NNAPI（设备调度 NPU / GPU）与 CPU。QNN 动态库缺失不是构建错误。

## 6. 模型准备

模型文件放 App Documents/Models/，或在「设置 → 模型文件」里逐个导入。
字段与 iOS 完全一致（`lib/src/core/model_store.dart` / `model_stages.dart`）。

阶段一（拍摄与图像处理）：

- 文档边缘检测：docaligner `.onnx` 或 M-LSD `.onnx`（M-LSD 320/512、fp16/fp32 都可）；
- 去除摩尔纹：MZNet `.onnx`（检测方案必须选 ONNX）；
- 方向分类 / 曲面展平 / 图像增强：各自 `.onnx`。

阶段二（版面与文字识别）：版面 `.onnx` + VLM `.gguf` + `-mmproj.gguf`；
所有 VL 方案（Paddle VL / dots ocr / surya ocr / nuqta）共用同一份版面模型，推荐
`PP-DocLayoutV4.onnx`（官方导出 `PaddlePP-DocLayoutV4_onnx` 没有扩展名也可直接导入，
App 会按文件头识别并规范化为 `.onnx`；旧 V3 仍兼容）。同目录同时存在 V3 / V4 时自动归位
优先选 V4，并把原先指向 V3 的 VL 方案槽位自动升级到 V4；传统 OCR 槽位保持不变。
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

1. Flutter iOS 外壳（`ios-flutter-ipa.yml`）已链接 `impl/shard` + ONNX Runtime +
   llama.cpp：`impl/shard` 编成静态库 `libvlcore.a` 用 `-force_load` 进 Runner 主
   可执行文件，`llama.framework` / `libonnxruntime*.dylib` 由 shell phase 嵌进
   `Runner.app/Frameworks`。仍是未签名 ipa，需要 Sideloadly / AltStore 重签。
2. 后台队列没有 WorkManager：App 被系统杀死后，队列状态保留但不会自动续跑，
   下次打开 App 时由首页横幅恢复。
3. 只编译 `arm64-v8a`。
4. 远程 VLM 模式在 Android 不可用（见 §3）。
5. 一键屏幕翻译依赖 Android 系统能力：Flutter iOS 外壳不提供快捷控制入口（iOS 仅 Swift App 支持
   快捷指令与操作按钮引导）；Android 的快捷设置磁贴主动添加需要 Android 13+，更早版本需手动在
   通知栏编辑页添加；无障碍免弹窗截屏与音量键触发需要 Android 11+ 且部分厂商系统可能限制。

## 8. 排错

| 现象 | 处理 |
|---|---|
| 「原生能力探测失败」 | `libvlocr.so` 没编出来 / ORT 没解包；先跑两个 scripts，再 `flutter clean` |
| 设置页「版面引擎未编译」 | 没跑 `fetch-onnxruntime-android.sh`，或头文件没解出来 |
| 「VLM 引擎未编译」 | 没跑 `build-llama-android.sh` / `build-llama-snapdragon.sh`，或 `cpp/llama.cpp` / `cpp/llama-prebuilt` 不存在 |
| 去摩尔纹下拉的 `.mlpackage` 点不动 | 预期行为：Android 无 Core ML，请选 ONNX |
| 系统文档检测置灰 | 预期行为：Android 没有 iOS Vision |
| 选择模型后 OOM / 闪退 | 权重太大或设备内存不足；确认 ≥ 8GB，且没有同时驻留识别与翻译模型 |
| 识别结果整体错位 | 版面 ONNX 不是 PaddleX 三输入形态；用 `impl/ios/tools/verify_layout_onnx.py` 核对 |
