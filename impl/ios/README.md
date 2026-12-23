# impl/ios · VL 线最小部署示例（iPhone）

在 iPhone 上把 **PaddleOCR-VL 完整产线**（几何归一化 + 版面分析 + 视觉语言模型）跑通的最小 demo：

- 底部导航依次是 **识别**（拍照 / 相册 / 文件 / 最近项目）、**项目**（历史 / 队列 / 管理）、**设置**（模型预设 / 运行方式 / 日志审计）；
- **日志审计**并入「设置」页（原独立「日志」tab 已移除）：共享核心 + llama.cpp + 平台事件全量输出，可筛选 / 复制 / 导出 `.txt`；
- 预设**写死**为当前 VL 线做法（`vl_general@1.0`，产线 `v1.8`：PP-DocLayoutV4 + PaddleOCR-VL-1.8）；
- 拍照或按顺序选择多张图，逐张采纳增强结果到同一项目，再从项目详情启动识别；
- 结果页的「图像」tab 展示**几何归一化之后**的页面（与块框同坐标系），右上角可切换查看无标记原图；
- 项目、材料和识别结果持久化在设备上。项目支持重命名、批量移除和追加页面。
- **系统分享入口**：图片 / PDF 可从系统分享菜单分享到「VL 识别」（`VLOCRShare` Share Extension 写入 App Group，主 App 通过 `vlocr://share?id=…` 接收）；
- **PDF 导入**：首页「选择pdf」与分享 PDF 都逐页渲染为图片后复用扫描 / 识别流程；
- **默认项目名按来源生成**：`相机{date}` / `图片上传{date}` / `文件{原始名}-{date}` / `{起始软件名}图片分享{date}` / `{起始软件名}文件分享{date}`（`date = yyyy-MM-dd HH:mm`，本地时区）。
- **一键屏幕翻译**：通过快捷指令「截屏」+ 本 App 的 `QuickTranslateIntent` 触发，全屏展示原位译文覆盖层（支持长按对比、双指缩放、点击译文复制）；设置 → 快速控制提供快捷指令 / 操作按钮引导，不提供 ControlWidget（无法截屏）。

> **VL 线规则不在本目录**：标签字典、提示词、几何归一化、版面后处理、阅读顺序、Markdown 合并、
> 三阶段编排与三个推理引擎都在 `impl/shard`，与 `impl/android` 共用同一份 C++ 源码。
> 本目录只有：图片解码、引擎链接、模型文件管理、SwiftUI 界面。

## 1. 技术选型

| 环节 | 选型 | 理由 |
|---|---|---|
| 几何归一化 | 共享核心纯 C++（无 OpenCV）：Otsu + 最大连通域求纸张四角 → 单应 warp → 投影法倾角 | 拍照页的旋转/倾斜/透视是识别率的最大杀手；这一层只需要六个基础算子，不必拉 OpenCV |
| 文档边缘检测（拍摄实时框图） | 三选一：**Vision** / **docaligner-lcnet100**（ONNX 四角热力图）/ **M-LSD**（ONNX 线段检测 + 四边形拟合） | 不同纸张与光照下没有单一赢家；用户可换方案与模型（tiny/large、320/512、fp16/fp32），量化等级不影响流程 |
| 传统兜底 | **OpenCV LSD**（`cv::createLineSegmentDetector`）+ 与 M-LSD 相同的线段→四边形后处理 | 任何方案连续 2 秒给不出有效边框时接管；LSD 是无参数线段检测器，低对比度页边最稳，且 imgproc 自带、不需要 contrib |
| 方向分类（可选） | PP-LCNet_x1_0_doc_ori → ONNX → **ONNX Runtime C API** | 与版面模型同一套 ORT，不增加链接库；判断 0/90/180/270 |
| 去摩尔纹（可选） | Moire-Zero MZNet → **Core ML `.mlpackage`**（`torch.jit.trace` + FLOAT16） | 翻拍屏幕的高频条纹会同时拖累方向分类与 OCR；Core ML 直接调度 ANE，不必绕 ONNX |
| 版面分析 | **PP-DocLayoutV4** 官方 ONNX → **ONNX Runtime C API** | V4 出四点框 + 双关系阅读顺序（D²RO）；V3 的 `[N,7]` 矩形输出仍兼容。iOS 无 Paddle，所以走官方现成 ONNX |
| VLM 识别 | **PaddleOCR-VL-1.8 GGUF → llama.cpp + libmtmd** | 官方提供 GGUF，chat template 与 1.6 一致（`User: … Assistant:`），识别网络结构未变、只更新权重；llama.cpp 的 `build-xcframework.sh` 默认把 `libmtmd` 合进 framework |
| 共享核心 | **impl/shard（C++17）** | 与 Android 同一份实现，规则不会两端漂移 |
| 备选 | OpenAI 兼容远程服务 | 未构建 llama.xcframework 时验证整条链路（共享核心的远程回调） |

> 为什么不是 `transformers`：iOS 没有 Python / transformers 运行时。官方对 0.9B 组件给出的端侧
> 等价路径就是 GGUF（llama.cpp）与 MLX-VLM，且明确「必须跑完整两阶段」。

### 1.1 文档边缘检测（原「拍摄框图」）

设置页 →「文档边缘检测」里选方案，模型文件在「模型文件 → 文档边缘检测」里选：

| 方案 | 模型 | 说明 |
|---|---|---|
| 无 | — | 跳过检测，拍整张照片 |
| iOS 原生（Vision） | — | `VNDetectDocumentSegmentationRequest` |
| docaligner | `docaligner-lcnet100.onnx` | 256×256 → 四角热力图 128×128，轻量 |
| M-LSD | `M-LSD_{320,512}_{tiny,large}_{fp16,fp32}.onnx` | 线段检测 + 四边形拟合；任意一档都能直接用 |

**兜底与优先级**（`Features/Scan/ScanFrameDetector.swift`）：

1. 每帧先跑所选方案；
2. 该方案连续 **2 秒**没有有效边框 → 同一帧上再跑传统 **OpenCV LSD**（`vlcore_scan_detect_lsd`）；
3. 所选方案一旦重新给出有效边框 → 立即回到「原方案优先」，LSD 退场；
4. 静图（拍照 / 相册）没有 2 秒可等：原方案失败就立刻试 LSD。

**为什么 M-LSD 的量化等级不影响推理逻辑**：`impl/ios/tools/export_mlsd_onnx.py` 只导出 CNN 主干
（输出 16 通道 raw map），输入分辨率 / 布局 / 数值精度全部在 `src/engines/ort_mlsd.cpp` 里从模型
读出来；找峰、解码线段、拟合四边形在 `src/frame_lines.cpp` 里只有一份实现。所以 tiny/large、
320/512、fp16/fp32 走的是同一条代码路径，量化只影响权重精度。

模型导出与验收（Windows + conda 环境 `rocm-3.12` 已验证）：

```bash
# tflite → onnx（只导出 CNN 主干；解码器被裁掉）。产物落在 impl/pc/models/mlsd/（已 gitignore）
python impl/ios/tools/export_mlsd_onnx.py --src-dir Q:/models --dst-dir impl/pc/models/mlsd

# 参考实现自检：打印四边形、画线段与边框
python impl/ios/tools/verify_mlsd_onnx.py \
    --model impl/pc/models/mlsd/M-LSD_320_large_fp32.onnx \
    --image D:/Downloads/IMG_2855.JPG --overlay tmp/mlsd-overlay.png

# 用桌面验证器跑**手机同款 C++ 后处理**（不必出 ipa）
./impl/pc/build/vlcore_pc --frame impl/pc/models/mlsd/M-LSD_320_large_fp32.onnx \
    --image D:/Downloads/IMG_2855.JPG --overlay tmp/frame.png
```

已导出的三档（`impl/pc/models/mlsd/`，可直接拷进 App）：

| 文件 | 输入 | raw map | 大小 |
|---|---|---|---|
| `M-LSD_320_large_fp32.onnx` | 320×320 | 160×160 | 6.2 MB |
| `M-LSD_320_tiny_fp16.onnx` | 320×320 | 160×160 | 2.6 MB |
| `M-LSD_512_tiny_fp32.onnx` | 512×512 | 256×256 | 2.6 MB |

## 2. 目录结构

```
impl/ios/
├── project.yml                      XcodeGen 工程定义（含 ../shard/src 源码）
├── scripts/
│   ├── bootstrap.sh                 一键：拉依赖 + 生成 xcodeproj
│   ├── fetch-onnxruntime.sh         下载 onnxruntime.xcframework（C API）
│   ├── fetch-opencv.sh              下载 opencv2.framework（传统 LSD 兜底，可选）
│   ├── build-llama-xcframework.sh   构建 llama.xcframework（含 libmtmd）
│   ├── flatten-frameworks.sh        摊平版本化 framework（去掉 Versions 符号链接，装机必需）
│   ├── check-safe-area.sh           静态守卫：全屏页安全区写法（打包前自动执行）
│   └── package-ipa.sh               打未签名 ipa（给 Windows 侧 Sideloadly 签名）
├── tools/
│   ├── export_layout_onnx.py        PP-DocLayoutV3 静态图 → ONNX（V4 官方已给 ONNX，无需导出）
│   ├── verify_layout_onnx.py        桌面端复跑同一套预处理/后处理，核对四点框与阅读顺序
│   ├── export_doc_ori_onnx.py       PP-LCNet_x1_0_doc_ori → ONNX（也可直接下官方 ONNX）
│   ├── verify_doc_ori_onnx.py       方向模型预处理对拍（四个角度都要对得上）
│   ├── export_mlsd_onnx.py          M-LSD tflite → ONNX（只导出 CNN 主干，16 通道 raw map）
│   ├── verify_mlsd_onnx.py          M-LSD 参考后处理（线段解码 + 四边形拟合），与 C++ 同源
│   ├── export_moire_mlpackage.py    Moire-Zero MZNet → Core ML .mlpackage（trace + FLOAT16）
│   └── export_moire_onnx.py         Moire-Zero MZNet → ONNX（Android / ORT 用，CPU 对拍）
└── VLOCR/
    ├── App/                         App 入口与 TabView
    ├── Bridge/
    │   ├── VLOCREngine.h/.mm        平台胶水：CGImage → RGB、远程 HTTP 回调
    │   └── VLOCRBridging.h          Swift 桥接头
    ├── Core/
    │   ├── Models.swift             展示用值对象 + 预设信息（来自共享核心）+ `RecognizeRunning` 协议
    │   ├── EnginePageJSON.swift     两条识别线共用的结果 JSON 解析（markdown / blocks / geometry）
    │   ├── VLPipeline.swift         阶段二 · VL 线执行面（调引擎 + 解析 JSON）
    │   ├── OcrPreset.swift          传统 OCR 预设参数（PP-StructureV3 同名参数）与持久化值
    │   ├── OCRRecognizePipeline.swift 阶段二 · 传统 OCR 线执行面 + `OCRRecognizeHost`
    │   ├── ModelStore.swift         模型槽位 + 阶段二（版面 + OCR）引擎宿主
    │   ├── ModelStageDirector.swift 阶段生命周期唯一入口：四槽位互斥驻留 / 幂等 / 自动失效
    │   ├── BackgroundQueue.swift    BGProcessingTask：后台把排队任务跑完
    │   ├── TranslationHost.swift    阶段三（Hy-MT 翻译）引擎宿主 + 串行执行面
    │   ├── TranslationLanguage.swift 翻译目标语言目录（102 种，按支持批次分档）
    │   ├── PageTranslation.swift    单页译文 + 原文/翻译/双语三种 Markdown 呈现
    │   ├── LocalProject.swift       本地项目、页面、识别与翻译排队记录
    │   ├── ProjectDisk.swift        项目清单与磁盘目录
    │   ├── ModelStages.swift        阶段划分 + 阶段一（拍摄/图像处理）显式加载卸载 + 线程安全引擎缓存
    │   ├── MoireRemover.swift       去摩尔纹的 Core ML 执行面（固定输入分块推理 + 编译缓存）
    │   ├── LogStore.swift           日志环形缓冲 + C sink 桥接 + 导出快照
    │   ├── ImageTools.swift         方向归一化 / 缩略图
    │   ├── DocumentMetalEnhancer.swift  传统图像增强：系统文档滤镜 + Metal 光照除法/彩色保护 + MPS 背景估计
    │   ├── DocumentEnhance.metal    「现代文档 / 重度模糊」传统项的 GPU 算子
    │   ├── FullScreenStage.swift    全屏页面容器：背景出血、内容留安全区（全屏页必须用它）
    │   ├── ProjectNaming.swift      按来源生成默认项目名（两端同一口径）
    │   ├── PDFImport.swift          PDFKit 逐页渲染（最长边 2000px）
    │   └── ShareInbox.swift         读取 / 清理 Share Extension 写入 App Group 的待导入内容
    ├── Features/
    │   ├── Recognize/               识别入口、最近项目和结果页（Markdown 可切原文/翻译/双语）
    │   ├── Projects/                项目列表、详情、导入、识别队列与翻译队列
    │   ├── QuickTranslate/          一键屏幕翻译：AppIntents / 全屏原位页 / 渲染 / 管线 / 交接
    │   │   ├── QuickTranslateIntent.swift     AppIntent、预览 Intent、AppShortcutsProvider
    │   │   ├── QuickTranslateCoordinator.swift App Group 截图交接与清理
    │   │   ├── QuickTranslatePipeline.swift   复用阶段二识别 + 阶段三翻译
    │   │   ├── QuickTranslateRenderer.swift   背景 / 前景采样 + 二分字号 + 覆盖层绘制
    │   │   ├── QuickTranslateModels.swift     覆盖项 / 方向 / 对齐模型
    │   │   └── QuickTranslateView.swift       全屏无边框截图 + 原位译文页
    │   ├── Settings/                模型文件（按阶段分组）、翻译设置、运行方式、快速控制
    │   └── Logs/                    日志页（筛选 / 复制 / 导出）
    └── Resources/
        ├── Info.plist               主 App 配置（含 `vlocr` URL scheme）
        └── VLOCR.entitlements       App Group `group.ai.ocrframe.vlocr`
└── VLOCRShare/                     系统分享扩展 target（app-extension）
    ├── ShareViewController.swift    接收 `public.image` / `com.adobe.pdf` 并写入 `ShareInbox/`
    ├── Info.plist                   `com.apple.share-services` 声明与激活规则
    └── VLOCRShare.entitlements      与主 App 相同的 App Group
```

### 1.2 系统分享与默认项目名

- **分享扩展**：`VLOCRShare` 在系统分享菜单中接收图片或 PDF，优先把文件与 `manifest.json` 写入
  App Group 容器的 `ShareInbox/<uuid>/`，然后调用 `vlocr://share?id=<uuid>&transport=appGroup` 打开主 App。
- **Sideloadly / 无 App Groups 回退**：免费 Apple ID 自签通常拿不到 App Groups 权限，`containerURL` 为 nil 时
  扩展改用系统剪贴板的自定义类型 `ai.ocrframe.vlocr.share`（二进制 plist 打包全部文件）交接，URL 带
  `transport=pasteboard`；主 App 收到后落到临时目录再走同一导入流程。首次读取时 iOS 可能弹出「允许粘贴」提示，
  允许即可；这也意味着剪贴板会暂时保存本次分享内容。
- **主 App 接收**：`ShareInbox.take(id:transport:)` 读取待导入内容并清理目录；冷启动在 `.task` 中检查
  `hasPending()` / `pendingShareID`，热启动走 `.onOpenURL`。图片直接进入扫描流程，PDF 先经 `PDFImport` 逐页渲染。
- **来源 App 名**：iOS 分享扩展没有公开 API 读取来源 App 名称，统一记为 `系统`；因此分享项目名
  为 `系统图片分享{date}` / `系统文件分享{date}`。Android 侧会尝试解析 Intent referrer。
- **PDF 选择**：首页「选择pdf」经 `.fileImporter` 读取安全作用域文件，`PDFImport` 用
  `PDFDocument` / `PDFPage.thumbnail` 逐页渲染后走 `.images([UIImage])` 导入。
- **默认名规则**：

  | 来源 | 默认项目名 |
  |---|---|
  | 拍照 | `相机{date}` |
  | 相册 / 文件选图 | `图片上传{date}` |
  | 选择 PDF | `文件{原始名}-{date}` |
  | 分享图片 | `{起始软件名}图片分享{date}` |
  | 分享 PDF | `{起始软件名}文件分享{date}` |

  已有项目追加材料时沿用原项目名。
- **签名提示**：`project.yml` 把 `VLOCRShare` 作为 app-extension 嵌入 `PlugIns/VLOCRShare.appex`；
  主 App 与扩展都声明 App Group `group.ai.ocrframe.vlocr`。有 App Groups 权限的签名（付费账号 / 正确描述文件）
  优先走 App Group；Sideloadly 免费签名没有该 entitlement 时自动回退剪贴板交接，不再报「无法访问共享存储」。

### 1.3 一键屏幕翻译（快捷指令 / 操作按钮）

iOS 不允许 App 在后台静默截屏，也不能在其他 App 上方绘制全局透明覆盖层，因此入口统一由系统
「快捷指令」的「截屏」动作提供，本 App 负责接收截图并在全屏页原位替换译文：

1. 打开「快捷指令」→ 新建快捷指令；
2. 先添加系统动作「截屏」；
3. 再添加本 App 的动作「一键屏幕翻译」（`QuickTranslateIntent`）；
4. 点开动作里的「截屏」参数，选择「快捷指令变量 / 上一动作输出」并选中第 2 步的「截屏」结果
   （不要点「Choose / 选择文件」，那是系统文件选择器）；参数已声明 `supportedContentTypes: [.image]`
   与 `inputConnectionBehavior: .connectToPreviousIntentResult`，添加在「截屏」动作之后时会自动连接上一步
   截图输出，也可手动选择「快捷指令变量」。该输入连接行为是 iOS 18 API，因此此 Intent 标记为
   `@available(iOS 18.0, *)`；iOS 17 仍支持 App 与「屏幕翻译预览」入口，但不提供此自动连接截屏的动作，
   不提高 App 的最低系统版本；
5. 运行后 App 自动打开（`openAppWhenRun=true`），冷 / 热启动都通过 App Group
   `group.ai.ocrframe.vlocr/QuickTranslate/` 交接截图，全屏显示原位译文覆盖层；
6. 需要绑定系统入口时：控制中心添加「运行快捷指令」控制项选择该快捷指令；或「设置 → 操作按钮 →
   快捷指令」选择该快捷指令。App 内「设置 → 快速控制」提供步骤说明与跳转（系统不允许 App 直接修改
   这些系统设置，统一用 dialog 告知并打开快捷指令 / 系统设置）。不提供 ControlWidget（无法截屏）。

- 全屏页：整屏截图 + 透明译文覆盖层；长按对比原文、双指缩放 / 平移、点击译文复制、关闭清理临时文件。
- 预览 Intent：`QuickTranslatePreviewIntent`（「屏幕翻译预览」）为无参数动作，打开 App 查看**上一次成功
  屏幕翻译的结果**（原截图 + 译文覆盖层 + 文本项保存在 App Group `QuickTranslateLastResult/`，支持同样
  的对比 / 缩放 / 复制交互）；没有历史结果时弹窗提示先运行一次「一键屏幕翻译」。
- 快捷指令只暴露两个动作：「一键屏幕翻译」与「屏幕翻译预览」；`AppShortcutsProvider` 暴露预览动作。
- 渲染：背景环带中位数、前景最大色差簇均值、二分字号、RTL 方向与对齐映射、旋转预留；仅绘制
  「背景擦除块 + 译文」，详见 `mobile/docs/02-features.md` §8。
- 合规模块：不使用私有 API、不在后台静默截屏、不全局悬浮覆盖其他 App。

## 3. 环境要求

- macOS + Xcode 16 或更新（`iOS 17.0+`，真机 iPhone 17 验证）
- `brew install xcodegen cmake`
- 磁盘：llama.cpp 构建产物 + 两个模型约 2.5 GB

## 4. 构建与安装（两条路线）

签名/安装可以在 **Windows（Sideloadly + iTunes）** 完成，因此只需要一个**未签名 `.ipa`**：

```bash
# ① 依赖（首次构建 llama.cpp 约 10–20 分钟；OpenCV 约 200 MB 下载）
bash scripts/fetch-onnxruntime.sh
bash scripts/fetch-opencv.sh
bash scripts/build-llama-xcframework.sh

# ② 生成工程 + 打未签名 ipa
bash scripts/bootstrap.sh
bash scripts/package-ipa.sh          # → build/VLOCR-unsigned.ipa
```

- 编译中间产物统一落在 `impl/ios/DerivedData/`（已 gitignore），重复打包只重编改动的文件；
  需要全量重编时用 `DERIVED_DATA="$(mktemp -d)" bash scripts/package-ipa.sh`。

- **框架必须是平铺布局（无符号链接）**：官方 `opencv2.framework` 是 macOS 风格版本化布局
  （`opencv2 -> Versions/Current/opencv2`、`Versions/Current -> A`），符号链进 `.app` 后
  iOS 安装器 stage 会解析成环，报 `APIInternalError Code=58` / `Code=62 "Too many levels of
  symbolic links"`。`flatten-frameworks.sh` 负责摊平（`package-ipa.sh` 在 **archive 之前**
  就摊平 `Frameworks/`，`fetch-opencv.sh` / `bootstrap.sh` 同样调用），打包末尾仍在有符号
  链接时硬失败。手放框架后重跑打包脚本即可，不要手工 `cp -R` 覆盖。

- **静态框架只链接、不嵌入**：官方 iOS release 的 `opencv2.framework` 是**静态框架**
  （`opencv2` 是 `.a` 归档）。把它放进 Embed Frameworks 时，Xcode 16 会抽掉 `.a`、再塞一个
  stub dylib（archive 日志 `note: Injecting stub binary into codeless framework`），空壳
  进包既无用又要被 Sideloadly 重签。所以 `project.yml` 里 `opencv2` 写的是
  `embed: false`；换上动态构建时 `bootstrap.sh` 会按 `file` 的输出自动翻成 `embed: true`，
  不需要手改。`package-ipa.sh` 打包末还会把「静态框架的空壳」从 Payload 里删掉，并在动态
  框架没被嵌入时硬失败。

- **没有 Mac**：`.github/workflows/ios-ipa.yml` 会在 macOS runner 上产出同一个 ipa，
  下载后交给 Sideloadly。
- **有 Mac 且想直装**：`open VLOCR.xcodeproj` → 填 `project.yml` 的 `DEVELOPMENT_TEAM` → `Cmd+R`。

完整步骤（Sideloadly 签名、7 天证书、iTunes 传模型、验收清单、排错）见
[`DEVICE-TEST.md`](./DEVICE-TEST.md)。

### 4.0 Flutter 版 iOS ipa（同一套 UI，原生层走 impl/shard）

`impl/android` 的 Flutter 代码也能打成 iOS ipa。它不再使用 `VLOCR.xcodeproj`，
而是由 `.github/workflows/ios-flutter-ipa.yml` 在 macOS runner 上：

1. 生成官方 Flutter iOS 外壳（`flutter create --platforms=ios`，生成物 gitignore）；
2. 用 `impl/android/scripts/build-ios-native.sh` 把 `impl/shard` 编成设备静态库
   `impl/android/build/ios-native/libvlcore.a`（ORT / llama 头文件来自本目录的 Frameworks）；
3. 用 `impl/android/scripts/patch-ios-runner.rb` 给 `Runner.xcodeproj` 注入：
   `FRAMEWORK_SEARCH_PATHS`、`-force_load libvlcore.a`、`-framework llama`、
   ONNX Runtime 链接参数、`@executable_path/Frameworks` rpath，以及最后执行的
   “Embed VLOCR Native Frameworks” shell phase（把动态的 `llama.framework` 与
   ONNX Runtime 动态产物拷进 `Runner.app/Frameworks`）；
4. `bash scripts/package-ios-ipa.sh`：内部用 `flutter build ios --release --no-codesign`
   只做 archive（不 export），再手动组 `Payload` 打 zip 成未签名 ipa。与 Swift 版一样
   交给 Windows 侧 Sideloadly 人工签名。**不能用 `flutter build ipa`**——它在
   exportArchive 阶段强制要求 Development Team，`--no-codesign` 也不豁免。并校验 ipa
   里确实有 `llama.framework`，且 `Runner` 同时含 `vlcore_*` 与 `_OrtGetApiBase` 符号。

为什么静态库：iOS 的 Dart FFI 用 `DynamicLibrary.process()` 按名字查符号，只有把
`impl/shard` 用 `-force_load` 整包拉进主可执行文件，`vlcore_*` 才能被 dlsym 找到。
`llama.framework` 是动态库，必须嵌入并带 rpath；ONNX Runtime 兼容两种官方分发
形态——镜像的 `libonnxruntime*.dylib`（嵌入）与 pod-archive 的 static framework
（`-framework onnxruntime`，只链接、不嵌入）。

首次构建（macOS 本机）：

```bash
bash scripts/fetch-onnxruntime.sh
bash scripts/fetch-opencv.sh || true          # 可选兜底
LLAMA_PLATFORMS=ios-device bash scripts/build-llama-xcframework.sh
bash scripts/flatten-frameworks.sh Frameworks

cd ../android
flutter create --platforms=ios --org ai.ocrframe --project-name vlocr /tmp/vlocr-shell
cp -R /tmp/vlocr-shell/ios ios
flutter pub get
# 按工作流里的 Podfile / Info.plist 步骤补齐后：
bash scripts/build-ios-native.sh
gem install --no-document xcodeproj
ruby scripts/patch-ios-runner.rb
bash scripts/package-ios-ipa.sh    # 未签名 ipa，等同于 swift 版交给 Sideloadly 重签
```

> iOS 与 Android 的后端差异：iOS 走 Metal（Apple GPU），Android 走
> Hexagon NPU → Adreno GPU → CPU；Core ML `.mlpackage` 在 Android 端不可用，
> 去摩尔纹下拉项保留但置灰（见 `impl/android/README.md` §3）。

### 4.1 全屏页面与安全区（硬性）

新增或改造任何全屏页面（相机 / 四角裁剪 / 处理中 / 增强 / 加载遮罩）时：

```swift
var body: some View {
    FullScreenStage {              // Core/FullScreenStage.swift：背景出血，内容留安全区
        VStack { /* 顶栏、内容、底栏 */ }
    }
}
```

- 内容层**禁止** `.ignoresSafeArea()`；确实需要出血的视图（取景预览、与预览同坐标系的框线）
  在该行写 `// safe-area: allow <理由>`。
- **禁止**手算 `safeAreaInsets`（`GeometryReader` + `proxy.safeAreaInsets` 手动下移）。
  这种写法在部分机型 / 呈现方式下读到 0，顶部按钮会压到状态栏与灵动岛下面（已复发一次）。
- 背景色差异用参数表达：`FullScreenStage(background: .black.opacity(0.35)) { … }`。
- 提交前跑一次 `bash scripts/check-safe-area.sh`（`package-ipa.sh` 打包前也会自动跑）；
  真机验收见 `DEVICE-TEST.md` 用例 22。规范正文在 `docs/03-ui-ux.md` §4.1。

## 5. 模型准备

### 5.1 版面分析（`.onnx`）

v1.8 用 **PP-DocLayoutV4**，官方直接提供 ONNX（文件名可能**没有扩展名**，如
`PaddlePP-DocLayoutV4_onnx`，App 会按文件头认出并在收纳时补成 `.onnx`）：

```bash
# 把官方导出的 ONNX 改名后放进 Models/（或直接用「文件」App 选它）
cp PaddlePP-DocLayoutV4_onnx PP-DocLayoutV4.onnx

# 校验：打印四点框与 D²RO 解码后的阅读顺序（与 App 内预处理完全同源）
python tools/verify_layout_onnx.py --model ~/models/PP-DocLayoutV4.onnx --image page.png
```

旧版 V3 仍可用（端上按输出列数自动区分）：

```bash
curl -L -o PP-DocLayoutV3_infer.tar \
  https://paddle-model-ecology.bj.bcebos.com/paddlex/official_inference_model/paddle3.0.0/PP-DocLayoutV3_infer.tar
tar -xf PP-DocLayoutV3_infer.tar

pip install paddle2onnx onnx onnxruntime pillow
python tools/export_layout_onnx.py --model-dir ~/models/PP-DocLayoutV3_infer \
    --output ~/models/PP-DocLayoutV3.onnx
```

要求（`impl/shard/src/engines/ort_layout.cpp` 注释同源）：

| 项 | 约定 |
|---|---|
| 输入 | `image [1,3,800,800]` float32（RGB、**横竖拉伸**到 800×800，不补边）、`im_shape [1,2]=[原图高,原图宽]`、`scale_factor [1,2]=[1,1]`（两版完全一致） |
| 归一化 | 只除以 255（官方 `norm_type: none`，不减均值不除方差） |
| V3 输出 | `[300,7]` = `[class_id, score, x1, y1, x2, y2, order]`，顺序编号在末列；**坐标已是原图像素**（图内按 `im_shape` 反算，端上不得再除缩放比） |
| V4 输出 | `[300,10]` = `[class_id, score, x1,y1, x2,y2, x3,y3, x4,y4]`（四点，左上→右上→右下→左下），**没有 order 列**；另出 `qi`（检测行 → query 下标）与两个 `300×300` 关系矩阵（rel_logits / roor_logits），端上按官方 D²RO 解码阅读顺序。裁块用四点的轴对齐外接矩形 |

> V4 还会输出页面级形变参数（平移 / 旋转 / 错切 / 透视）；端上暂不使用——四点框本身已贴合倾斜元素，
> 形变矫正是后续可选项，不影响本次产线升级。
>
> 这份版面权重对**所有 VL 预设**（Paddle VL / dots / surya / nuqta）以及传统 OCR 线的可选版面
> 都通用：它们走同一套 `LayoutEngine` 与后处理，按输出列数自动区分 V3 / V4，无需各族分别换模型。
> 同目录同时存在 V3 / V4 时，自动归位与重新扫描会优先选 V4，并把原先指向 V3 的 VL 方案槽位
> 自动升级到 V4；传统 OCR 槽位保持不变。

### 5.2 方向分类（`.onnx`，可选）

不装也能跑（其余几何步骤照常生效）；装了才会对倒置 / 侧放的页面做方向矫正。

```bash
# 推荐：直接下官方转好的 ONNX，零转换误差
pip install "huggingface_hub[cli]"
huggingface-cli download PaddlePaddle/PP-LCNet_x1_0_doc_ori_onnx \
    --local-dir ~/models/PP-LCNet_x1_0_doc_ori_onnx

# 或者从 PaddleX 静态图自己转（与版面模型同一套流程）
python tools/export_doc_ori_onnx.py --model-dir ~/models/PP-LCNet_x1_0_doc_ori_infer \
    --output ~/models/PP-LCNet_x1_0_doc_ori.onnx

# 对拍：把同一张页面分别正放 / 顺时针转 90 /180/270 存盘，逐一核对
python tools/verify_doc_ori_onnx.py --model ~/models/PP-LCNet_x1_0_doc_ori.onnx \
    --image page_90.png --expect 90
```

约定（`impl/shard/src/engines/ort_orientation.cpp` 同源）：

| 项 | 约定 |
|---|---|
| 输入 | `[1,3,224,224]` float32，RGB |
| 预处理 | 短边缩 **256** → **中心**裁 224 → `/255` → ImageNet `mean=[0.485,0.456,0.406]` `std=[0.229,0.224,0.225]` |
| 输出 | `[1,4]`，`label_list = ['0','90','180','270']` = 「**逆时针**转多少度才正立」 |

⚠️ **不要**套用版面模型的「只 /255」。分类模型少了 mean/std 会退化成恒定输出某一类，
表现为「所有页面都被判成 0°」。

⚠️ **方向别写反**：PaddleX `doc_preprocessor` 是 `rotate_image(img, label)`（正角 = 逆时针），
等价 `np.rot90(img, label/90)`。端侧 `RotateOrthogonal` 同为逆时针；写成顺时针会把 90/270 对调。

另外两个已知误判端侧已内建对策（与服务端 `preprocess.py` 同源）：
分类前先裁掉扫描黑边（黑边会主导 resize，实测把 90° 判成 270°）；置信度 < 0.85 时反查对向角度，
按「模型是否认为已正立」的边际择优。日志里会打印最终角度、置信度与 `策略 primary / reverse_recheck`。

### 5.3 去摩尔纹（`.mlpackage` / `.onnx`，可选）

翻拍屏幕、印刷网点会产生高频条纹，方向分类与 OCR 都会被它拖累。这一步位于
**文档边缘检测之后、方向分类之前**，在「设置 → 模型预设 → 去除摩尔纹」里开关；
没配模型时整步跳过，不影响其余流程。紧随其后的「文本方向分类」「曲面展平」也在
「模型预设」里各有开关（默认开，共用 `geometry` 常驻单元）；增强页「调整」面板
只对当前这张图片覆盖这三个开关，并从去摩尔纹之前的原图重跑，不写回全局设置。

模型来自 [Moire-Zero](https://github.com/sngryongLee/Moire-Zero)（MZNet），转换链路刻意压到最短。

**检测方案二选一**（「设置 → 模型文件 → 去除摩尔纹」的「检测方案」下拉）：

| 方案 | 文件 | 端上执行面 | Android |
|---|---|---|---|
| MZNet Core ML | `.mlpackage` | `Core/MoireRemover.swift`，由系统调度 ANE / GPU | ❌ 无 Core ML，下拉可见但置灰 |
| MZNet ONNX | `.onnx` | `impl/shard/src/engines/ort_moire.cpp`（ORT，Android 优先 NNAPI） | ✅ 唯一可选方案 |

iOS 默认 Core ML；Android 默认并强制 ONNX。两种方案共用同一份权重与端侧分块约定，
只是执行面不同；改分块参数时必须同时改 `MoireRemover.swift` 与 `ort_moire.cpp`。

**推荐：在 CI 里生成**（`.github/workflows/moire-mlpackage.yml`，仅手动触发）。它用 `gdown`
从作者的 Google Drive 文件夹取权重，再调下面的脚本产出 `.mlpackage` 并作为 artifact 上传：

| 权重 | Drive 文件 ID | 大小 |
|---|---|---|
| `MZNet_M_UHDM.pth`（默认） | `1aB111X6oCl1MvMrJTLFqjxG6T7kjxXxI` | 50,801,998 B |
| `MZNet_M_FHDMi.pth` | `1noP55z9v3Rrep67vIK1zZ6slfN4Ny7Oe` | 50,147,646 B |
| `MZNet_S_UHDM.pth` | `1nXing6_1avcVASk5wLybnhrnlC2ZkOnZ` | 30,060,306 B |
| `MZNet_S_FHDMi.pth` | `1lGr85jVs_ieKaxnSsb7j8_CCONCnp6ww` | 29,405,594 B |

**本地跑**（macOS；coremltools 只发 macOS / Linux 轮子）：

```bash
git clone https://github.com/sngryongLee/Moire-Zero ~/Moire-Zero
pip install "torch==2.4.0" "coremltools==8.1" "numpy<2" pyyaml

# state_dict → Net(MZNet) → torch.jit.trace → coremltools.convert(FLOAT16) → .mlpackage
python tools/export_moire_mlpackage.py \
    --repo-dir ~/Moire-Zero \
    --ckpt ~/Downloads/MZNet_S_UHDM.pth \
    --size 512 --output ~/models/MZNet_S_UHDM.mlpackage --check
```

**ONNX 版本**（Android / 通用 ONNX Runtime；Windows conda `rocm-3.12` 已验证）：

```bash
python tools/export_moire_onnx.py \
    --repo-dir ~/Moire-Zero \
    --ckpt ~/Downloads/MZNet_S_UHDM.pth \
    --size 512 --output ~/models/MZNet_S_UHDM.onnx --check
```

`export_moire_onnx.py` 与 `.mlpackage` 脚本共用同一份 `build_net` / 权重加载逻辑，
导出后会用 CPUExecutionProvider 与 PyTorch 对拍（默认阈值 `5e-2`）。
CI 的 `moire-mlpackage.yml` 同时提供 `export`（Core ML）与 `export-onnx` 两个手动任务。

`--config` 可省：脚本按权重文件名在 `<repo>/configs/*.yml` 的 `training.name` 里匹配
（M 与 S 的 enc/dec 块数不同，配错会 `strict` 失败）。

脚本在 trace 前会做两处等价替换，否则 coremltools 直接失败：

| 替换 | 原因 |
|---|---|
| `LayerNorm2d` 的自定义 `autograd.Function` → 纯 torch 写法 | `torch.jit.trace` 不内联 `Function.apply`，图里留 `prim::PythonOp`，报 `op 'pythonop' not implemented` |
| `check_image_size` 的 padding 分支 → 直接返回原图 | `--size` 强制 16 的倍数，`F.pad` 恒为 0；留着会带进 `size → remainder → Int → pad` 一串动态 int 运算 |

两处替换都做过数值对拍（`max |原实现 - 替换后| = 0.0`），trace 后图里只剩 19 个 `aten::*` 节点，
全部在 coremltools 8.1 的 TorchScript 前端支持表内。

约定（`Core/MoireRemover.swift` 同源，改一处必须同步另一处）：

| 项 | 约定 |
|---|---|
| 输入 | `image [1,3,S,S]` float32，RGB，**只 /255**（不减均值），S 由导出时 `--size` 决定 |
| 输出 | `output [1,3,S,S]` float32，RGB，`[0,1]`，**已是残差叠加 + clamp 后的整图** |
| 精度 | `compute_precision=ct.precision.FLOAT16` + `mlprogram` + iOS 17，由系统调度到 ANE |
| 端侧尺寸 | 不写死：读模型的 MLMultiArray 约束，按 S 分块（48 px 上下文、32 px 重叠羽化；边缘复制填充；输出按输入核心区均值对齐色调） |

⚠️ 分块是**必须**的：整页缩到 512 会把摩尔纹本身（高频纹理）插值掉，等于没做。
⚠️ 仓库的 `MZNetLocal` 把全局池化换成按 `tlc` 缩放的固定核池化，只适合「推理尺寸远大于训练尺寸」；
端上按固定尺寸分块推理，脚本直接用 `MZNet`（全局池化，与输入尺寸无关），与训练行为一致。

### 5.4 视觉语言模型（`.gguf` + `-mmproj.gguf`）

```bash
pip install "huggingface_hub[cli]"
huggingface-cli download PaddlePaddle/PaddleOCR-VL-1.8-GGUF \
    --local-dir ~/models/PaddleOCR-VL-1.8-GGUF
#   PaddleOCR-VL-1.8-GGUF.gguf          主权重
#   PaddleOCR-VL-1.8-GGUF-mmproj.gguf   视觉投影器（必须成对）
```
1.8 与 1.6 的 chat template / 提示词逐字一致（`User: … Assistant:`），所以
`impl/shard/src/vlm_family.cpp` 的对话包装与 `OCR:` / `Table Recognition:` / `Formula Recognition:`
等块提示词不需要改；换权重即可。

### 5.5 传统 OCR 线（`.onnx` + 字符表 `.txt`）

「识别方案」选「OCR 识别预设」时走 PP-StructureV3 的传统线（与 VL 线并列、互斥驻留），需要：

| 槽位 | 权重 | 必需 | 说明 |
|---|---|---|---|
| 文本检测 | `PP-OCRv5_server_det` / `PP-OCRv5_mobile_det`（`.onnx`） | ✅ | DB 检测，输出文本行 |
| 文本识别 | `PP-OCRv5_server_rec` / `PP-OCRv5_mobile_rec`（`.onnx`） | ✅ | CTC 识别，逐行推理 |
| 识别字符表 | `ppocr_keys_v1.txt` / `ppocrv5_dict.txt` | ✅ | 必须与识别模型配套，选错会输出乱码 |
| 版面区域检测 | `PP-DocLayoutV4.onnx`（旧 V3 亦可） | 可选 | 与 VL 线共用同一份权重；只用来给文本行贴区域标签与排阅读顺序 |
| 印章文本检测 | `PP-OCRv4_seal_det` 等 DB 系列（`.onnx`） | 可选 | 复用文本检测的 DB 后处理 + 文本识别 |
| 表格 / 公式 / 图表 | — | 可选 | 子产线解码器尚未实装：开关会记入日志并跳过，不影响文字识别 |

导出方式同上（`paddle2onnx` 导出推理模型），`.txt` 与 `.onnx` 一起放进 `Models/`。
文件名里带 `det` / `rec` / `dict` / `seal` / `layout` 的会被自动归位；
`PP-OCRv5_server_det.onnx` 不会再被「其余 onnx 归版面」的历史兜底抢进 VL 线。

### 5.6 拷进手机

App 已开启 `UIFileSharingEnabled`：

- **Finder**：设备 → 文件共享 → 「VL 识别」→ 把模型拖进 `Models/`；
- **文件 App**：AirDrop 到「我的 iPhone」，再在 App 设置里逐个选择（会复制进 `Documents/Models/`）。

设置页的模型槽位按阶段分（见 §7，`模型文件` 页也按阶段分组）：

- **阶段一**：文档边缘检测 `docaligner` / `mlsd`、去除摩尔纹 `demoire`（`.mlpackage`，Core ML）、
  方向纠正 `orientation`、曲面展平 `uvdoc`、图像增强 `docres`（仅 Plus 预设）
  （除 `demoire` 外均为 `.onnx`，全部可选；缺哪个就跳过哪一步，不阻断识别）；
- **阶段二**：分两条并列的识别线（各自独立配置、互斥驻留；对用户而言都是「第二阶段」，
  `模型文件` 页里两块视觉隔离）：
  - **VL 识别**：**版面分析模型**（`.onnx`，必填）、**视觉语言识别模型**（`.gguf`，必填）。
    选完主权重后会自动在同目录找 `*mmproj*.gguf`，找不到时用下面「视觉投影器」手动选。
  - **传统 OCR 识别**：**文本检测** + **文本识别** + **识别字符表**（均必填），
    版面区域检测 / 印章文本检测可选（见 §5.4）。
- **阶段三**：**翻译模型**（`.gguf`，可选）。官方 Hy-MT 系列权重名形如
  `Hy-MT3-1.8B-Q4_K_M.gguf` / `Hy-MT3-1.8B-Q8_0.gguf`，放进 `Models/` 后会自动归到「翻译」槽位
  （文件名含 `hy-mt` / `translate` / `nllb` 等）。缺这个文件时只输出原文，翻译按钮置灰。
  需要 llama.cpp 支持 `hunyuan-dense` 架构（2025-11 之后的主线）。

> 多个 `.onnx` 槽位靠文件名自动区分：含 `doc_ori` / `docori` / `orientation` 的归方向模型，
> 其余归版面模型。`.mlpackage`（文件夹）里含 `moire` / `mznet` 的归「去除摩尔纹」。
> 用 iTunes 拖进 Documents 根目录的模型会自动收进 `Models/` 并填槽。

## 6. 与后端的对应关系

规则本体在 `impl/shard`，对照表见 `impl/shard/README.md` §4。
iOS 侧只剩三件事：`Bridge/VLOCREngine.mm`（解码 + 归一化图转 UIImage + HTTP）、
`Core/VLPipeline.swift`（JSON → 模型）、UI。

## 7. 模型阶段与常驻策略

端上内存按**四个常驻槽位**管理（对用户仍显示为三个阶段，阶段二内含两条并列的识别线）。
**四个槽位两两互斥**，同一时刻只有一套权重在内存里（峰值取最大值而非相加）：

| 槽位 | 包含模型 | 何时装载 | 实现 |
|---|---|---|---|
| **阶段一** 文本识别之前 | 文档边缘检测 `docaligner` / `mlsd`、去除摩尔纹 `demoire`（Core ML）、方向分类 `orientation`、曲面展平 `uvdoc`、图像增强 `docres`（仅 Plus 预设） | 启动预热、进入扫描流程 | `ScanModelHost`（`Core/ModelStages.swift`） |
| **阶段二 · VL 线** | 版面分析 `layout` + OCR `vlm`（+ `mmproj`） | 识别队列开始 / 恢复，且当前方案为 VL | `EngineHost`（`Core/ModelStore.swift`） |
| **阶段二 · 传统 OCR 线**（第四个独立槽位） | 版面区域检测 `ocrLayout`（可选）+ 文本检测 `ocrDet` + 文本识别 `ocrRec` + 字符表 `ocrRecDict` + 印章 `ocrSeal`（可选） | 识别队列开始 / 恢复，且当前方案为 OCR | `OCRRecognizeHost`（`Core/OCRRecognizePipeline.swift`） |
| **阶段三** 批量翻译 | 翻译 `translation`（Hy-MT2 / Hy-MT3，`.gguf`） | 翻译队列开始 / 恢复 | `TranslationHost`（`Core/TranslationHost.swift`） |

两条识别线在设置里**各占一个槽位**，只是为了「VL 的模型 / 参数」与「传统 OCR 的模型 / 参数」
互不干扰、各自独立失效；但按预设加载**只有一条**会进入识别阶段，所以内存里也只保留一条：
`ModelStageDirector.pipeline()` 按 `ModelStore.recognizeScheme` 二选一，装载前先 `release()` 另一条；
切换方案本身也会让原方案那条被判定为过期并立即释放。

### 7.1 生命周期只有一个入口：`ModelStageDirector`

阶段之间的**互斥、装载顺序与失效**由 `Core/ModelStageDirector.swift` 独占负责，
业务代码只表达「现在要用哪个阶段」，不写 `unload…`，也没有 `invalidate()` 可写：

```swift
let paths = await stages.beginScanning()      // 阶段一：卸掉识别/翻译，后台预热
let pipeline = try await stages.pipeline()    // 当前方案那条识别线：卸掉阶段一/三/另一条识别线
let runner = try await stages.translator()    // 阶段三：卸掉阶段一/两条识别线
await stages.releaseAll()                     // 内存警告 / 退出
```

导演保证的三条不变量：

| 不变量 | 做法 |
|---|---|
| **互斥驻留** | `residentStages: Set<ModelStage>`，任意两槽位互斥；`claim(_:)` 先把其它槽位 `release()` 再交给调用方装载，峰值取最大值而非相加。两条识别线的互斥还额外由 `isFresh` 兜住：方案一变，原方案那条立刻被判过期 |
| **幂等** | 每个宿主自带签名（模型文件 + 影响推理的参数），签名未变直接复用；配置变了则**先卸后装** |
| **自动失效** | 导演订阅 `store.objectWillChange`，下一拍比对驻留阶段的签名；对不上就立刻释放。阶段一按**单元**粒度摘（换检测方案不会把方向/展平一起扔掉），阶段二/三整体释放 |

因此设置页、模型文件页、预设页**不再需要任何通知代码**：改完 `ModelStore` 就完事。

阶段一内部仍保留单元级加载（那是「同一阶段里先装哪个」的问题，不属于阶段切换）：

```swift
await stages.scan.load([.frame], paths: paths)   // 等某一个单元（幂等）
stages.scan.warmUp(paths: paths)                 // 后台串行装全部单元，不等待
await stages.scan.release([.enhance])            // 只摘一个单元
await stages.scan.release()                      // 全卸（后台线程析构）
```

### 7.2 识别 / 翻译两条互斥队列

- 同一时刻只有一条队列在跑（`ProjectLibrary.activeTask`）。**恢复一条会自动暂停另一条**：
  页上的队列意图（`queued_at` / `translation_queued_at`）不清，回来继续即可。
- 首页导航上方（TabView 之上）的黄色横幅按行列出「当前识别任务暂停中，可以继续」/
  「当前翻译任务暂停中，可以继续」，点哪行恢复哪条；项目详情页在暂停时把按钮换成「继续识别 / 继续翻译」，
  列表状态区分「识别中 / 识别已暂停」。
- 识别按钮 / 相册 / 文件选图前先看 `activeTask`：阶段一没在用时，弹「当前识别/翻译任务正在进行中」，
  说明**添加材料会暂停当前任务**，用户确认后才让位并卸下阶段二/三。
- 让位是「做完手头这一页」：不会把一页识别或一页翻译切成两半。
- **让位信号绑定 worker 代次**（`yieldToken`）：两个入口几乎同时点继续时，上一条让位请求不会把别人刚启动的新 worker 判停；
  `pauseActiveTask()` 在没有任务在跑时直接返回，不会抹掉另一个入口刚建立的 `activeTask`。
- **多项目排队**：识别与翻译各有一条全局工作列表，顺序是全序「入队时间 → 项目 → 页码」
  （同批入队的页时间戳相同，`sorted` 不保证稳定，所以必须补齐比较键）。入队 / 追加材料 / 移除项目都会重建列表，
  之后只弹头部；同一条队列已经在跑时，另一个项目点「开始识别 / 开始翻译」只入队并重建列表，
  **不重启当前 worker**（不会把正在跑的页打断重来），新项目的页按入队顺序排在后面。
- 项目详情页在提示文案下方有进度条（识别或翻译的 x/y 页）；识别中 / 翻译中时右侧出现「暂停」按钮，
  做完手头这一页就停、队列意图留在页上，之后用「继续识别 / 继续翻译」接回。
- 列表行在识别中 / 翻译中把页数换成同高的「进度条 + x/y 页」（比例 = 已处理页 / 总页数，item 高度不变），标题最多两行、超出在第二行末省略。
- 队列只调 `stages.pipeline()` / `stages.translator()`，阶段切换（卸阶段一/三）由导演完成。
- **导入不入队、识别由用户开启**：首页「拍照识别」与项目内「追加材料」行为一致，材料入库后**不自动排队、不自动开跑**；
  增强结果采纳后进入项目页，识别只能由用户手动开启（项目详情「开始识别 / 继续识别」或首页横幅）。
  导入期间被打断的识别队列也留在「暂停中」，等用户自己接回；被打断的翻译任务仍在导入结束后自动接回。
  中途点「取消」不会跳转，但已保存的页仍留在项目里。
- **失败粒度是页**：装载模型失败只提示、保留队列意图；单页读结果 / 写结果 / 写清单失败只标该页并继续下一页。
  翻译有任一块失败就不写译文文件（半成品落盘会被当成「已按该语言译过」而永远跳不过），
  页标失败且不记目标语言，重试时整页重译。

### 7.3 后台执行（BGProcessingTask）

切到后台前（`scenePhase == .background`）若有排队任务，会提交一个 `BGProcessingTaskRequest`
（`ai.ocrframe.vlocr.queue`，`UIBackgroundModes = processing` + `BGTaskSchedulerPermittedIdentifiers`），
系统择机唤醒后在后台把队列跑完；到点触发 `expirationHandler` 时让队列**做完手头这一页**就停，
剩余意图留在磁盘上，下次续跑。注册在 `VLOCRApp.init` 完成。

代价：连续后台跑大模型会明显发热，且 `setTaskCompleted(success: false)` 会被系统降权，
真机需观察是否被提前回收。

**阶段一内部再切成四个加载单元**（`ScanModelUnit`），按流程里第一次真正用到它的时机排序加载，
慢模型永远排在后面，不挡前面的流程：

| 单元 | 槽位 | 第一次用到的时机 | 加载耗时量级 |
|---|---|---|---|
| `frame` | docaligner / mlsd | 进相机前（实时文档边缘检测、静图四角检测） | ~1 s |
| `moire` | demoire（Core ML） | 拍完 / 选完图、框图之后（去摩尔纹） | 首次含编译约 1–3 s，之后走 Caches 里的 `.mlmodelc` |
| `geometry` | orientation + uvdoc | 选完图、裁完四角后（方向 → 展平） | 数秒 |
| `enhance` | docres | 进增强页选择带 Plus 的预设时 | **> 2 s**，故永远最后加载 |

体验设计（对应的等待提示都写在界面上，不空转）：

1. **打开 App**：恢复排队项目；没有排队项目时按 `frame → moire → geometry → enhance` 串行后台装载；
2. **点「拍照识别」**：等当前 OCR 页面结束，卸阶段二，按需等待 `frame` 装好再进相机；
3. **相册 / 文件选图**：按选取顺序逐张读取和扫描；
4. **裁完四角 → 方向 + 展平**：只等 `geometry`；`enhance` 继续在后台装；
5. **进增强页选预设**：传统预设直接走端上滤镜/算子（不加载模型）；选择带 Plus 的预设时才等 `enhance`（通常已就绪），
   预览区显示「正在处理…」；
6. **采纳**：将当前图片保存到项目，阶段一继续处理批次的下一张。批次结束后进入项目详情并定位到最后追加的一页；
7. **开始识别**：卸阶段一、装阶段二，串行识别各页。若项目原本就在队列中，追加的页面在扫描结束后随原队列处理。

**方向分类旋转的是原图，不是裁剪产物**（`ScanFlowView.rotatedBase`）：先用四角裁一份**只喂方向模型**的纸张图
（不含背景，保住分类准确率），再把**原图与四角一起**按分类角度旋转；此后四角裁剪、增强页「裁剪」回退、
裁剪页的旋转条与拖四角，全部作用在这张旋转后的图上——用户在增强页看到正立的页面，点「裁剪」回到的也是正立的原图，
不会出现「增强页是正的、裁剪页却是侧放/倒置」。

- 裁剪页底部是**旋转拖拽条（-180°…180°，顺时针为正，点角度数字归零）+「采纳」**；
  旋转画布放大到容纳整页（`ScanFrameGeometry.rotatedCanvasSize`），界外填白，不裁掉内容；
  四角记在旋转前坐标系里，显示时用 `rotatedQuad` 映射、拖动时用 `inverseRotatedQuad` 写回，
  与像素旋转共用 `ScanFrameGeometry.cosSin`（正交角度取精确值），两边不会漂移。
- 旋转预览只跑在降采样副本上（`ScanProcessor.downsampled`），采纳时用全分辨率重新旋转并裁剪，
  归一化坐标两边一致。
- 重裁**不再重新判方向**：手动调四角或旋转角度不会让页面在两个方向之间来回跳。

**实时框的留存（所见即所得）**：拍照后仍会在照片上重新检测一次（照片分辨率高，正常情况更准），
但视频帧与照片画幅常常不同（视频 16:9、照片 4:3），同一个页面在两幅画上可能一个成功一个失败。
因此按下快门的那一刻会把「屏幕上那个框」快照下来（`ScanLiveFrame`：四角 + 帧尺寸 + 检测时刻，
超过 1.2 s 视为过期），拍完按 `ScanFrameGeometry.mapLiveQuad` 用宽高比推断的中心裁切关系映射到照片坐标，
再由 `ScanFlowView.chooseQuad` 决策：

| 情况 | 采用 |
|---|---|
| 照片框退化（占页 > 0.9）且实时框明显更小 | 实时框 |
| 两者 IoU < 0.35（完全不一致） | 实时框（用户已经用眼睛确认过） |
| 其余（含 IoU 高、只有照片框、只有实时框） | 照片框；只有实时框时用它；都没有才进手动四角 |
| 点的是「整张照片」 | 不带实时框，直接全图（不裁剪） |

## 8. 已知限制（demo 边界）

1. **表格**输出为 OTSL 原文，未做官方 `convert_otsl_to_html`；公式保留 `\(...\)` 原文。
1.1 **传统 OCR 线**已实装「版面区域检测（可选）→ 文本检测 → 文本识别」与「印章文本检测」；
   表格结构识别 / 公式识别 / 图表解析三个子产线的解码器尚未实装（与后端 FIX-20261113-01 同源缺口），
   开关打开时只记一条日志并跳过，不影响文字识别。阅读顺序按「行 → 列」，RTL 页面行内改为右到左。
2. 共享核心的几何归一化只做「方向 + 透视 + 倾角」；去弯折（UVDoc）只在扫描流程里单独跑一次（见 §7），
   **未**接入块级四边形裁剪、行级 det 兜底、镜头畸变标定。弯折严重的书页仍会有一段一段的错位。
   UVDoc 的网格带「文档只占画面一部分」的先验（实测平面页也把输出四边映射到输入内部 6-9%），
   共享核心已用 `NormalizeGridCoverage` 按整页覆盖归一化并界外填白，展平不再裁掉纸张留白与
   贴边文字；平面页仍会有模型自身的轻微形变（与后端 FIX-20261105-06 的结论一致）。
3. 图表 / 印章识别未启用（与预设默认一致）。
4. 逐块串行推理，无 batch、无三线程流水线；0.9B 模型在 A19 上的单页耗时需实测。
5. 方向 / 展平跑 ONNX Runtime CPU EP。「现代文档」传统项优先使用系统文档增强滤镜，回退到
   Metal 计算着色器 + MPS 形态学膨胀/背景估计；光照除法只抬亮度并保护高饱和彩色区域，
   红章与彩色图表不会被漂白。「重度模糊」传统项使用 Metal 亮度拉普拉斯高频 + 低频局部对比；
   「清晰黑白」先走系统文档增强再转灰度。
   这些传统预设都不依赖 DocRes；标题带黄底白字 Plus 徽标的同名预设才使用 DocRes。DocRes 的 Core ML 默认关闭，可在「设置 → 模型预设」开启。
   首次开启通过系统 API 检查 GPU 或 Neural Engine 可用性。选择智能增强后才创建 Core ML MLProgram 会话，
   使用固定的 128×128 输入。ORT 返回加载或推理错误时自动回退 CPU；进程中断后，下次启动关闭开关并记录中断阶段。
   VLM 走 llama.cpp/Metal。
6. 设备内持久化项目、识别结果与译文，整页超过 1200 万像素会先降采样。翻译按**版面块**逐块进行
   （插图 / 公式 / 表格 OTSL 原文不译），Markdown 的「翻译 / 双语」是把逐块译文贴回核心产出的原文，
   不重新排版；校对、业务导出与跨设备同步尚未接入。
7. `llama.xcframework` / `onnxruntime.xcframework` 不入库，由 `scripts/` 生成。
8. 设置页会显示模型**文件名**。这是管理员「主动选择并替换模型」的场景，与 AGENTS §6.4 模型管理例外同性质。
9. DocRes 用重叠分块和羽化融合。自动与省内存模式的推理长边 ≤768，「更快」的推理长边 ≤384，使用 128 像素分块。
   增强前后的像素变化按原尺寸映射回扫描图，预览与 OCR 使用合成结果。扫描图使用既有 1200 万像素护栏。
   CPU 会话在内存余量充足时开启分块内存复用，默认 4 线程。日志分别记录推理和合成耗时。
10. 项目队列按页恢复。App 退出时正在处理的页在下次启动重试。移除项目会立即从队列摘除剩余页并删除项目目录，已进入原生引擎的当前页结束后丢弃产物。
11. 去摩尔纹（`.mlpackage`）按模型固定输入（默认 512）分块：每块留 48 px 上下文、相邻块再重叠
    32 px 并用 smoothstep alpha 羽化叠加；贴边时用**边缘复制**填满画布（不再塞白边，否则纸边会被
    当成亮背景，出现色偏与重影）；每块还按「输入核心区 vs 输出」的平均色做加性色调校正 ——
    网络里有全局池化，不同窗口的统计量不同，硬拼会出现一块一块的色差。调色只改均值，不改模型
    做掉的局部对比度。「去摩尔纹」已从图像增强预设中移除，它是阶段一的可选步骤，
    只由「设置 → 模型预设 → 去除摩尔纹」开关控制；处理中底栏按钮是「跳过」，只跳这一步。

### 8.1 主站字段映射

本地项目清单存于 iOS `Application Support/Projects`。项目的 `id`、`name`、`created_at`、`updated_at` 和派生的 `page_count`、`done_page_count` 对应主站 `ocr.v1.Project`。材料共享项目下的一个 `document_id`，各页保留稳定 `id`，按一基 `page_index` 排序。页面使用 `pending`、`done`、`failed`，对应主站 `PageStatus`。`queued_at` 记录设备上的队列意图，未来可映射到主站 `Job`。项目界面的识别进度由页面和队列派生，主站 `ProjectStatus` 则用于归档状态。

未来接入主站 API 时，可由 `ocr.v1` protobuf 生成客户端类型，在 API 边界映射本地项目、文档、页和任务。服务端媒体地址与设备文件路径各自解析。

## 9. 排错

| 现象 | 处理 |
|---|---|
| 设置页「版面分析引擎 未链接」 | 没跑 `scripts/fetch-onnxruntime.sh`，或 `Frameworks/onnxruntime.xcframework` 没进工程 |
| 「VLM 引擎 未链接」 | 没构建 `llama.xcframework`；可先用「远程服务」模式跑通链路 |
| 版面分析报「输入名不是 PaddleX 导出形态」 | 导出的 ONNX 不是 `image/im_shape/scale_factor` 三输入，回到 5.1 重新导出 |
| 版面框整体错位 | 检查 `scale_factor` 是否传 `1/r`；用 `tools/verify_layout_onnx.py` 对照 |
| 识别结果大段重复 | 模型不吐 EOS，属已知行为；可缩短该块生成长度或跳过 |
| 模型加载 OOM | 关闭其他 App；0.9B 权重 + 800×800 版面模型在 8 GB 设备上余量不大 |
| 点「拍摄识别」后长时间停在「正在加载文档边缘检测模型…」 | 检测槽位没选模型或加载失败；到日志按「模型：拍摄与图像处理」筛，能看到具体是哪一个单元失败 |
| 日志出现「加载结果已作废（期间发生了卸载）」 | 正常：加载与卸载交叉（例如加载途中就采纳了），下一次进入流程会按需重装 |
| 「图像」tab 的页面跟拍的不一样（变正/白边） | 这是几何归一化的结果，属于预期；点右上角「查看原图」看原始画面。日志里「几何归一化：…」那一行写明做了什么 |
| 页面被裁掉一块 | 说明纸张四边形被误检。日志与结果 JSON 的 `geometry.rectified=true` 即为透视矫正；先用 `geometry.note` 里的「占页 %」判断，正常应 ≥ 70%。若增强页看到的是正立页面而「裁剪」页是侧放/倒置，说明方向旋转没有作用到原图（现已在 `rotatedBase` 里把原图与四角一起旋转） |
| 所有页面都判成 0° | 方向模型预处理错（多半抄了版面模型的「只 /255」）；用 `tools/verify_doc_ori_onnx.py --expect 90` 对拍 |
| 日志里「倾角估计贴住搜索上限」 | 倾斜超过 ±8°，几何层故意不动（硬转会引入更大误差）；重拍或改用传统 line |
| 识别报 `Load model from …/det_mobile.onnx failed:Protobuf parsing failed` | 设备上那一份模型文件坏了（半截 / 0 字节 / 格式不对），不是引擎问题。用桌面冒烟工具验证源文件：`vlcore_ocr_smoke <det.onnx> <rec.onnx> <dict.txt>`（见 `impl/shard/tests/ocr_smoke.cpp`），桌面能加载则说明源文件没问题。端上现在会按字节数校验并在「模型文件」红字写明「多大、为什么不对」，重新拷一份再选一次即可 |
