# 特性清单

## 1. 两端能力矩阵

| 特性 | iOS | Android | 说明 |
|---|---|---|---|
| 拍照识别 | ✅ | ✅ | 单张；iOS `AVFoundation` 可选实时框图，命中即无感采纳、未命中才手动微调，Android `TakePicture` + FileProvider |
| 相册选择 | ✅ 有序多选 | ✅ ≤20 | iOS 按选择顺序逐张扫描和采纳；Android 选完即开始识别 |
| 文件选择 | ✅ | ✅ | iOS 用 `.fileImporter`，Android 用 `OpenDocument` |
| 系统分享菜单（图片 / PDF） | ✅ | ✅ | iOS Share Extension + App Group 交接；Android `ACTION_SEND` / `ACTION_SEND_MULTIPLE` intent filter |
| PDF 导入 | ✅ | ✅ | 首页「选择pdf」与分享 PDF 均逐页渲染为图片后进入扫描流程（iOS `PDFKit`，Android `PdfRenderer`） |
| 来源默认项目名 | ✅ | ✅ | 相机 / 图片上传 / PDF 上传 / 图片分享 / PDF 分享 使用不同默认名前缀 |
| 识别进度 | ✅ | ✅ | iOS 显示项目已识别页数 / 总页数，Android 显示逐块进度 |
| 整页 Markdown | ✅ | ✅ | 标题加 `#`/`##`，其余原样保留换行 |
| 版面块明细 | ✅ | ✅ | 标签、顺序号、文本、是否识别 |
| 两个模型槽位 | ✅ | ✅ | 版面 `.onnx` + VLM `.gguf` |
| 自动配对 mmproj | ✅ | ✅ | 选完主权重后在同目录找 `*mmproj*.gguf` |
| 手动选 mmproj | ✅ | ✅ | 第三行「视觉投影器」 |
| 模型自动收纳 | ✅ | — | iOS 会扫 `Documents` 根目录（iTunes 文件共享只能放根目录） |
| 运行方式切换 | ✅ | ✅ | 本地 GGUF / 远程 OpenAI 兼容 |
| 引擎可用性自检 | ✅ | ✅ | 设置页「已链接 / 未链接」 |
| 预设信息展示 | ✅ | ✅ | 名称、版本、产线、生成长度（来自共享核心） |
| 项目管理 | ✅ | — | 本地历史、重命名、批量移除、追加材料和识别队列 |
| 分阶段模型常驻 | ✅ | — | 阶段一（文档边缘检测 / 去摩尔纹 / 方向 / 展平 / 增强）与阶段二（版面 / OCR）互斥常驻。采纳后保留阶段一供同批下一张使用，队列运行时切到阶段二 |
| 排错日志页 | ✅ | — | iOS「设置 → 日志审计」子页：核心 + llama.cpp + 平台事件全量输出，可筛选 / 复制 / 导出 `.txt`；Android 暂走 logcat（共享核心已提供 `vlcore_set_log`） |
| 识别结果持久化 | ✅ | — | iOS 在项目中保存页面预览、Markdown 和版面块 |
| 一键屏幕翻译（原位覆盖） | ✅ Swift App（AppIntents + 快捷指令 + 操作按钮引导） | ✅ Flutter Android（悬浮球 / 快捷设置磁贴 / 透明覆盖层 / 可选无障碍增强） | 复用阶段二识别与阶段三翻译，严格保持四槽位互斥（识别 → 卸载 → 翻译）；iOS 不允许后台静默截屏，快捷指令必须显式组合系统「截屏」动作；Android 覆盖层为 `TYPE_APPLICATION_OVERLAY` 透明原位层，不离开当前 App |
| 外部账号（HuggingFace OAuth） | ✅ | ✅ | 「设置 → 外部账号」：HuggingFace 登录 / 注销；OAuth 2.0 授权码 + PKCE（公共客户端，无 secret）；凭据存 iOS Keychain / Android Keystore 加密存储；access token 过期自动 refresh 并覆盖保存轮换后的 refresh_token；模型下载请求会携带该 access token 访问受控仓库 |
| 模型文件下载 | ✅ | ✅ | 「设置 → 模型文件」每个模型行提供「下载模型权重」：有直接文件的模型先弹出「选择一个分支」居中对话框（左侧分支名过长时自动左右滚动，右侧展示该分支允许的全部下载源图标，例如 HuggingFace；Paddle VL 的 OCR 识别 / 视觉投影器提供原版与 epoch12 SFT 分支，M-LSD 提供 320 large / 320 tiny / 512 tiny 分支），再选择下载源（当前 HuggingFace，原版分支指向 `PaddlePaddle/PaddleOCR-VL-1.8-GGUF`，其余指向 `scb13/VLRecog`）。分支 / 下载源打开时先用 HEAD 探测可用性：可下载的显示绿色，未登录、无权限、需仓库审批或不可达的保持灰色，点击 toast 说明原因；下载响应若为 HTML / 文本错误页或大小与预期不符会被拒绝，不会把 121 字节错误页当模型落盘。模型文件页 header 右侧提供下载管理入口（下载 icon + 仅统计正在下载文件数的气泡）；下载管理页每个任务独立暂停 / 恢复 / 终止（终止有二次确认），不再使用全局底部终止 / 取消按钮，右上角清空列表会确认后终止未完成任务、清空列表并删除下载缓存（不删除已安装模型）。下载成功后自动导入并选中对应槽位 / 识别方案模型，安装完成文案会明确提示；多文件模型（如 UVDoc 的 `.onnx` + `.onnx.data`）每个文件一条进度条；许可证受限模型（Moire-Zero / MZNet）弹窗提示并跳转转换脚本仓库；其余无源模型提示暂未提供。每个识别方案的模型槽位保存独立文件引用；同名但内容不同的模型导入时另存为新引用（带外部权重的 ONNX 放进独立子目录保留伴生文件名），不覆盖其它方案正在引用的旧文件；自动扫描只为未配置的方案补默认值，不改写已配置方案。每个槽位 / 识别角色（去摩尔纹按检测方案、VL 识别按方案与角色区分）独立保存历史选择：所有通过「选择文件」或「下载模型权重」导入并选中的模型都会按最近使用顺序记入该槽位历史（持久化于 `models.history.v1`，兼容升级前已选模型）；每行提供并排的「历史模型选择」与「选择文件」两个按钮，历史列表只显示该槽位自己的记录，当前模型标记「当前」，Models 中已不存在的文件显示为不可选，选择历史项只切换引用、不重复复制文件 |

## 2. 识别流水线（共用版面和 OCR）

iOS 预览和照片使用同一个文档边缘检测器（Vision / docaligner / M-LSD / 无）；任何方案连续 2 秒给不出有效边框时启用传统 OpenCV LSD 兜底，原方案一旦恢复立即优先。外置模型不可用时退回 Vision；无有效检测时使用手动选区。「整张照片 / 送入全图」跳过纸张裁剪。去摩尔纹（Core ML `.mlpackage`，可选）在框图之后、方向分类之前运行；文本方向分类与曲面展平同样可在「设置 → 模型预设」里分别开关（默认开、没配模型自动跳过），增强页「调整」面板还能只对当前这张图片覆盖这三个开关并从原图重跑；方向模型和 UVDoc 已配置时在扫描页分别按需运行；「现代文档」传统项优先使用系统文档增强滤镜，回退到 Metal 亮度通道光照除法（保护高饱和彩色区域）；「重度模糊」传统项使用 Metal 亮度拉普拉斯锐化；「清晰黑白」先去阴影再转灰度。DocRes 仅在标题带 Plus 的同名预设运行。采纳的图像进入共享核心时不再次判方向或找纸张，只保留残余倾角校正。翻译尚未执行。

拍照时除了在照片上重新检测，还会把按下快门那一刻取景框里的框快照下来（视频帧与照片画幅不同，常见 16:9 vs 4:3，同一页面在两幅画上可能一个成功一个失败）：照片框退化成整图或与实时框完全不一致（IoU < 0.35）时以实时框为准，其余情况优先照片框；点「整张照片」不带实时框。

模型按两个互斥阶段常驻（`impl/ios/VLOCR/Core/ModelStages.swift`）。阶段一按「文档边缘检测 → 去摩尔纹 → 方向展平 → 增强」装载。手动开始识别或恢复队列时，卸阶段一并装阶段二。识别期间追加材料时，当前页完成后转回阶段一，导入结束后续跑队列。

1. **取图** → 方向归一化（EXIF）→ 整页像素上限 1200 万；
2. **几何归一化**（新增，`shard/src/geometry.cpp`）：
   - 文档方向分类（可选模型 `PP-LCNet_x1_0_doc_ori`）→ 逆时针 0/90/180/270 旋转；
   - 纸张四角检测（Otsu + 最大亮连通域）→ 面积占页 ≥30% 且偏离画布 >1% 时做单应透视矫正；
   - 投影法残余倾角（±8°，步长 0.25°）→ 超过 0.3° 才旋转；
   - 三步都不满足时**不重采样**，直接进下一步；
3. **版面分析**：横竖拉伸到 800×800（官方 `keep_ratio: false`，不补边）→ 只除以 255 → ONNX 推理。V4 输出 `[N,10]` 四点框 + `qi` + 两个关系矩阵；V3 兼容 `[N,7]` 矩形框 + order 列。每个 VL 方案各自保存版面模型文件引用（可以指向同一份权重，互不覆盖）；
4. **后处理**：阈值 0.4 → NMS（同类 0.6 / 异类 0.98）→ 整页伪框过滤 → 阅读顺序（V4 按官方 D²RO 解码 `qi` 与关系矩阵，V3 按 order 键升序）；
5. **逐块识别**：按阅读顺序裁块（外扩 0.5%）→ 按标签选提示词 → VLM 贪心解码 ≤2048 token；
6. **合并**：跳过 7 类页眉页脚/页码/脚注/旁注，标题加 `#`，其余原样，拼接成整页 Markdown。

单块失败不影响整页：该块标「未识别」，几何与标签仍保留。
归一化页面与块框同坐标系，会一并回传给端上（`vlcore_run_ex` 的 `out_rgb`）当叠加底图。

## 3. 预设（写死）

| 参数 | 值 | 来源 |
|---|---|---|
| 预设 | VL 线通用文档解析 `1.0` | `preset.proto` 内置 `vl_general` |
| 产线版本 | `v1.8` | `VlConfig.pipeline_version` |
| 版面框形状 | `auto`（demo 按外接矩形裁剪） | `VlConfig.shape_mode` |
| 生成长度上限 | `2048` | `DEFAULT_MAX_NEW_TOKENS` |
| 图表 / 印章识别 | 关闭 | `VlConfig.chart_recognition / seal_recognition` |
| 方向分类 | 端侧几何层（装了 `PP-LCNet_x1_0_doc_ori` 即生效），不读 `VlConfig` | `shard/geometry.cpp` |
| 去弯曲（UVDoc） | iOS 扫描页可选，未配置或失败时跳过 | `ort_scan.cpp` |
| 去摩尔纹（MZNet） | iOS 扫描页可选，Core ML `.mlpackage`；未配置、开关关闭或加载失败时跳过 | `Core/MoireRemover.swift` |
| 插图内文字 OCR | 关闭 | 部署级开关 `image_block_ocr` |

## 4. 提示词（按块标签）

| 标签 | 提示词 |
|---|---|
| `table` | `Table Recognition:` |
| `display_formula` / `inline_formula` | `Formula Recognition:` |
| `chart`（开关打开时） | `Chart Recognition:` |
| `seal`（开关打开时） | `Seal Recognition:` |
| 其余 | `OCR:` |

## 5. 失败与降级

| 场景 | 表现 |
|---|---|
| 未选模型 | 识别页红框：「请先在「设置」里选择版面分析模型。」 |
| 引擎未编译进本构建 | 设置页显示「未链接」；点识别给出可读原因（含该怎么修） |
| 版面无结果 | 单页失败：「没有检测到任何版面区域，请换一张更清晰的图片。」 |
| 单块识别失败 | 该块「未识别」，其余块正常，整页仍出 Markdown |
| 远程服务不可达 | 单块失败并保留其余结果；红框显示服务返回码与前 200 字符 |
| 相机权限被拒 | 「没有相机权限，请在系统设置里允许后重试。」 |

## 6. 系统分享与默认项目名

图片 / PDF 可从系统分享菜单直接分享到「VL 识别」：

- iOS：`VLOCRShare` Share Extension 接收 `public.image` / `com.adobe.pdf`，写入 App Group
  `group.ai.ocrframe.vlocr` 的 `ShareInbox/`，再通过 `vlocr://share?id=…` 唤起主 App 导入；
  没有 App Groups 权限（如 Sideloadly 免费签名）时自动回退系统剪贴板自定义类型交接。
- Android：`MainActivity` 声明 `ACTION_SEND` / `ACTION_SEND_MULTIPLE` 的 `image/*` 与
  `application/pdf` intent filter；冷启动通过 `consumeShareIntent` 取待导入内容，热启动通过
  `onShareIntent` 回调通知 Dart。
- 系统分享与首页「选择pdf」都先把 PDF 逐页渲染为图片，再走与相册 / 文件相同的扫描、增强、
  采纳流程。

默认项目名按原始材料来源区分（`date` 为本地时间 `yyyy-MM-dd HH:mm`，两端同一口径）：

| 来源 | 默认项目名 | 示例 |
|---|---|---|
| 本软件拍照 | `相机{date}` | `相机2026-12-22 14:30` |
| 本软件上传图片（相册 / 文件） | `图片上传{date}` | `图片上传2026-12-22 14:30` |
| 本软件上传 PDF | `文件{原始名}-{date}` | `文件文献扫描-2026-12-22 14:30` |
| 图片分享进入 | `{起始软件名}图片分享{date}` | `相册图片分享2026-12-22 14:30` |
| PDF 分享进入 | `{起始软件名}文件分享{date}` | `文件文件分享2026-12-22 14:30` |

- `{原始名}` 去掉路径与扩展名；为空时回落到 `PDF`。
- iOS 分享扩展无法读取来源 App 名称，统一回落到 `系统`；Android 依次尝试 `Intent` referrer、
  `EXTRA_REFERRER_NAME`、`getCallingPackage()` 解析应用显示名，取不到时同样回落到 `系统`。
- 已有项目追加材料时沿用原项目名，不按新来源改名。

## 7. 明确的非目标

- iOS 项目使用单个本地文档，项目识别队列按页串行；
- Android 保持会话内识别结果；
- 不做设置项的自由组合（预设是写死的，避免 demo 变成配置台）；
- 不为性能做图片预裁剪（整页直送版面模型）；
- iOS 不做 ControlWidget / 全局悬浮窗（系统不允许后台静默截屏，也不能在其他 App 上绘制全局透明覆盖层）。

## 8. 一键屏幕翻译（原位覆盖替换）

两端共用同一套阶段二（版面 + 逐块识别）与阶段三（Hy-MT 翻译）管线，模型生命周期仍由
`ModelStageDirector` / `ModelStageDirector`（Dart）统一调度：**识别截图 → 卸载阶段二 → 加载阶段三翻译**，
不引入第二套模型加载逻辑。单块翻译失败保留原文（不绘制该块覆盖层），其余块正常显示。

### 8.1 原位覆盖渲染规范（两端分别实现，规则一致）

- **坐标**：块框统一映射到整屏截图物理像素坐标（`bbox` 为 `[x, y, w, h]`），渲染层按截图尺寸与屏幕尺寸
  1:1 等比映射；Android 覆盖层窗口使用 `currentWindowMetrics` + 挖孔全屏模式 + 不收缩系统栏 inset，
  横竖屏 / 折叠屏 / 分屏变化时重建布局。
- **背景色**：bbox 外扩 2–4px 的边框环带像素逐通道取中位数；圆角 + 轻微羽化，并预留
  `Inpainting` 扩展接口（iOS `QuickTranslateBackgroundFiller`）。
- **前景色**：框内与背景色差最大的像素簇均值；对比度不足时按背景亮度回退黑白。
- **字号**：二分搜索不溢出的最大字号，保留对齐、行距与旋转角；RTL 目标语言（ar / fa / ps / ur / he 等）
  按视觉位置映射为语义 start/end，避免方向与对齐冲突。
- **仅绘制译文**：透明覆盖层只画「背景擦除块 + 译文」，不截走底层画面。

### 8.2 iOS（Swift，`impl/ios`）

- 入口（快捷指令仅两个动作）：`QuickTranslateIntent`「一键屏幕翻译」（快捷指令「截屏」→ 本 App 动作，
  `openAppWhenRun=true`）、`QuickTranslatePreviewIntent`「屏幕翻译预览」（无参数，打开 App 查看上一次成功
  翻译的结果；结果存于 App Group `QuickTranslateLastResult/`，无历史结果时提示先运行一键屏幕翻译）。
  `AppShortcutsProvider` 暴露「屏幕翻译预览」。
- 交接：Intent 把 `IntentFile` 复制到 App Group `group.ai.ocrframe.vlocr/QuickTranslate/` 并写 pending 标记；
  主 App 冷启动 / 回到前台读取后全屏展示，关闭或失败时删除临时文件。
- 全屏页：整屏截图 + 原位译文层，支持长按对比原文、双指缩放 / 平移、点击译文复制、关闭清理；
  不手算安全区（走 `FullScreenStage`），截图层出血行带 `// safe-area: allow` 标注。
- 设置：`设置 → 快速控制` 提供「安装控制项（快捷指令）」「设置操作按钮」两项；系统不允许 App 直接修改
  控制中心 / 操作按钮，统一用 dialog 说明并跳转快捷指令或系统设置。不提供 ControlWidget。
- 合规：不使用私有 API、不在后台静默截屏、不在其他 App 上绘制全局悬浮层。

### 8.3 Android（Flutter + Kotlin 原生层，`impl/android`）

- **P0**：
  - 悬浮球：可拖动、松手吸附左右边缘；点击触发截屏翻译；长按菜单提供框选翻译 / 连续模式开关 /
    切换目标语言 / 关闭悬浮球。
  - 快捷设置磁贴（`QuickTranslateTileService`）：Android 13+ 由 App 主动请求添加；点击时检查悬浮窗权限，
    缺权限跳回「设置 → 快速控制」。
  - 截屏：`QuickTranslatePermissionActivity`（透明）拉起系统 `MediaProjection` 授权 →
    `QuickTranslateCaptureService`（前台服务，`foregroundServiceType="mediaProjection"`）→
    `ImageReader` 抓帧；Android 14+ 每次触发重新授权（令牌单次有效），支持系统提供的整屏 / 单应用选项。
  - 覆盖层：`QuickTranslateOverlayService`（前台服务，`specialUse`）用 `TYPE_APPLICATION_OVERLAY` 绘制
    透明原位层 + 底部工具栏（对比 / 复制 / 关闭）；点击译文复制、点击空白关闭、长按对比原文、滑动关闭；
    截屏前自动隐藏悬浮球 / 覆盖层 / 工具栏，避免截到自身。
  - 异常：取消授权、`MediaProjection` 被停止、悬浮窗权限被撤销、服务被杀均清理窗口并提示；
    `FLAG_SECURE` 整屏纯黑时提示「当前页面禁止截屏（受保护内容）」。
  - 连续模式：复用同一 `MediaProjection` 会话定时抓帧，16×16 亮度签名差分低于阈值时跳过重跑并保留上一帧。
- **P1（可选增强）**：
  - 框选翻译：悬浮球菜单进入全屏框选层，松手裁剪区域送识别，译文映射回整屏坐标。
  - 无障碍增强（API 30+，默认关闭）：`QuickTranslateAccessibilityService`（`isAccessibilityTool="false"`，
    开启前显式隐私披露 dialog）提供 `takeScreenshot()` 免弹窗截屏（1 秒节流）、滚动 / 前台应用切换时
    自动收起覆盖层、可选长按音量下键触发（`canRequestFilterKeyEvents`）。
  - 覆盖层触摸穿透开关；无障碍服务未启用时自动回退到 `MediaProjection`。
- **设置**：`设置 → 快速控制`：安装 clip（快捷设置磁贴）、开启 / 关闭悬浮球、立即翻译、悬浮窗 / 通知 /
  录屏授权状态与跳转、连续翻译 / 自动收起 / 触摸穿透 / 无障碍免弹窗截屏 / 音量键开关。
  Flutter iOS 外壳不提供快捷控制入口（提示使用 Swift 版 App 的快捷指令与操作按钮）。
- **模型与数据**：截屏文件写入 `cacheDir/quick_translate/`，读取后即清理，原生只保留最近 3 张；
  覆盖层仅在原生内存持有当前帧 Bitmap，连续模式替换时回收旧帧；不向队列 / 事件通道传二进制。
- **工程注意**：`MainActivity` 与悬浮球服务共用 `QuickTranslateEngineHolder` 的单一常驻 FlutterEngine
  （`shouldDestroyEngineWithHost=false`）；推理仍走 `dart:ffi`，Kotlin 仅负责系统级窗口 / 权限 / 截屏。
