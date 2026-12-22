# iOS 安装与测试 Runbook（Windows + Sideloadly 主路线）

签名与安装都在 **Windows** 上完成（Sideloadly + iTunes），所以只需要拿到一个
**未签名 `.ipa`**。构建必须发生在 macOS 上，因此有两条产出 ipa 的路子：

| 路线 | 需要什么 | 适用 |
|---|---|---|
| **A. GitHub Actions（推荐）** | 一个 GitHub 仓库（公开仓库免费；私有仓库 macOS 分钟按 10 倍计费） | 手边没有 Mac |
| **B. 借一台 Mac** | 任意 macOS + Xcode 命令行工具，不需要证书、不需要登录开发者账号 | 有 Mac / 同事有 Mac |

两条路线最终产物都是 `VLOCR-unsigned.ipa`，之后流程完全一样（见 §3）。

---

## 1. 路线 A：用 CI 产出未签名 ipa

工作流已就位：`.github/workflows/ios-ipa.yml`。

1. 把仓库推到 GitHub（或 fork 后推）。
2. Actions → **iOS IPA (unsigned)** → `Run workflow`：
   - `with_llama = true`：产物包含设备内 VLM（llama.cpp），**首次 10–20 分钟**，之后命中缓存；
   - `with_llama = false`：只含版面引擎，产物小、构建快，只能配「远程服务」模式（§4）。
3. 跑完在 run 页面底部下载 artifact **VLOCR-unsigned-ipa**，解压得到 `VLOCR-unsigned.ipa`。

工作流做的事（也可在本地 Mac 复现）：

```bash
bash impl/ios/scripts/fetch-onnxruntime.sh            # 版面引擎
bash impl/ios/scripts/build-llama-xcframework.sh      # 本地 VLM（LLAMA_PLATFORMS=ios-device）
cd impl/ios && xcodegen generate                      # 生成工程
bash impl/ios/scripts/package-ipa.sh                  # xcodebuild archive（不签名）+ 打 ipa
```

> 想强制重建 llama 引擎（例如上游 `mtmd` API 变了）：把工作流里的
> `LLAMA_CACHE_KEY` 改个后缀再跑；换 ONNX Runtime 来源/形态时改 `ORT_CACHE_KEY`。

## 2. 路线 B：借一台 Mac 出 ipa

```bash
# 一次性
brew install xcodegen cmake

cd impl/ios
bash scripts/fetch-onnxruntime.sh
bash scripts/build-llama-xcframework.sh
bash scripts/bootstrap.sh          # 生成 VLOCR.xcodeproj
bash scripts/package-ipa.sh        # → build/VLOCR-unsigned.ipa
```

全程不需要 Apple ID、不需要证书、不需要 `DEVELOPMENT_TEAM`（脚本显式传
`CODE_SIGNING_ALLOWED=NO`）。把 `build/VLOCR-unsigned.ipa` 拷回 Windows 即可。

> `fetch-onnxruntime.sh` 会按顺序试三个来源：自定义 URL → 官方 pod-archive →
> GitHub 上的 1.22.0 镜像（钉 SHA256）。官方域名 `download.onnxruntime.ai` 在
> GitHub Actions 上返回的证书与域名不匹配，必然落到镜像；脚本会打印实际来源与包形态
> （`static-framework` 或 `dynamic`）。内网/离线兜底：
> `ONNXRUNTIME_XCFRAMEWORK_URL=... ONNXRUNTIME_XCFRAMEWORK_SHA256=... bash scripts/fetch-onnxruntime.sh`。

> 顺带说明：如果这台 Mac 就想直接装机，也可以填 `project.yml` 的 `DEVELOPMENT_TEAM`
> 后用 Xcode `Cmd+R`，与本路线不冲突。

## 3. Windows：Sideloadly 签名 + iTunes 安装

1. 安装 [Sideloadly](https://sideloadly.io/) 与 iTunes（Windows 版；Sideloadly 需要它的
   设备驱动与 Apple 服务组件）。
2. iPhone 用数据线连电脑，手机上点「信任此电脑」。
3. 手机开启 **设置 → 隐私与安全性 → 开发者模式**（iOS 16+ 必须），按提示重启。
4. Sideloadly：
   - `IPA` 选 `VLOCR-unsigned.ipa`；
   - `Apple ID` 填你的账号（免费账号即可）；
   - 点 **Start**，输入密码（如开了双重认证，用 App 专用密码）；
   - 日志出现 `Done.` 即安装完成。
5. 手机首次打开会提示不受信任：**设置 → 通用 → VPN 与设备管理 → 开发者 App → 信任**。

免费 Apple ID 的限制（会直接影响你）：

| 限制 | 影响 | 应对 |
|---|---|---|
| 证书 **7 天**过期 | 到期后 App 打不开 | 重新用 Sideloadly 装一次（覆盖安装，`Documents` 里的模型通常保留，不用重传） |
| 同时最多 3 个自签 App | 超了要先删 | — |
| 每周 10 个 App ID | 反复换 bundle id 会耗尽 | 尽量固定 `ai.ocrframe.vlocr`；被占用时再改 |
| 免费账号没有 App Groups 权限 | 分享扩展无法使用 App Group 容器 | 已自动回退到剪贴板交接（`transport=pasteboard`）；首次读取时允许 iOS 的「允许粘贴」提示即可 |

> 模型**不**打进 ipa（ipa 只有几十 MB），所以签名/安装很快；模型单独传（§4）。

## 4. 把模型放进手机（Windows / iTunes）

App 已开启 `UIFileSharingEnabled`，iTunes 里能看到它的 Documents。

1. **先启动一次 App**（否则 iTunes 里不显示该 App）。
2. iTunes → 设备 → **文件共享** → 选中「VL 识别」→ 把文件拖进右侧列表：
   - `PP-DocLayoutV4.onnx`（必填；官方文件名 `PaddlePP-DocLayoutV4_onnx` 没有扩展名，可以直接拖进去，App 会按文件头认出并补成 `.onnx`）
   - `PP-LCNet_x1_0_doc_ori.onnx`（可选，方向分类，文件名含 `doc_ori` 才会归到这个槽位）
   - `PaddleOCR-VL-1.8-GGUF.gguf`
   - `PaddleOCR-VL-1.8-GGUF-mmproj.gguf`
3. 回到 App：iTunes 只能把文件放进 Documents **根目录**，App 启动时/点设置页
   「重新扫描 Documents 目录」会自动把 `.onnx`（含上面那种无扩展名的官方导出）/ `.gguf` 收进 `Models/` 并填好槽位。

备用路径（不用 iTunes）：把文件 AirDrop / 存到「文件」App，然后在设置页用「文件」选择器
逐个选，App 会复制进 `Models/`。

模型准备（在任意机器上做一次，产物拷到手机）：

- 版面（v1.8）：直接用官方 ONNX `PaddlePP-DocLayoutV4_onnx`，改名 `PP-DocLayoutV4.onnx`（或不改名直接拖进 iTunes）；
  上机前用 `impl/ios/tools/verify_layout_onnx.py --model PP-DocLayoutV4.onnx --image page.png`
  核对四点框与阅读顺序。旧 V3 仍可用（静态图 → `export_layout_onnx.py`）。
- 方向（可选）：`huggingface-cli download PaddlePaddle/PP-LCNet_x1_0_doc_ori_onnx`（官方已转好 ONNX），
  或 `python3 impl/ios/tools/export_doc_ori_onnx.py`；上机前用
  `impl/ios/tools/verify_doc_ori_onnx.py --image page_90.png --expect 90` 核对四个角度。
- VLM：`huggingface-cli download PaddlePaddle/PaddleOCR-VL-1.8-GGUF --local-dir ~/models/vlm`。

> V4 官方直接给 ONNX，**不需要** paddle2onnx。以下陷阱只在你想继续用 V3、自己转静态图时才遇到：
>
> **Windows 上 paddle2onnx 可能装不上**：它的 C++ 扩展 `paddle2onnx_cpp2py_export.pyd`
> 在 paddle 3.x 下会报 `WinError 127 找不到指定的程序`（换 protobuf 版本也无效）。
> 这时直接用**同源、已验证**的社区导出（PaddleX 静态图转出来的，三输入契约一致，
> `130,502,049` 字节）：
>
> ```bash
> curl -L -o ~/models/PP-DocLayoutV3.onnx \
>   https://huggingface.co/weihuanwan/PP-DocLayoutV3/resolve/main/PP-DocLayoutV3.onnx
> # 仍然必须跑一次 verify：期望 inputs = im_shape / image / scale_factor，outputs 含 [N,7]
> ```
>
> 官方转换在 Linux / macOS 上正常。

## 5. 冒烟验收

| # | 检查点 | 期望 |
|---|---|---|
| 1 | 设置页「预设」 | `VL 线通用文档解析 1.0` · 产线 `v1.8` · `2048 tokens` |
| 2 | 设置页「引擎」 | 版面分析引擎 / 方向分类引擎 / VLM 引擎都「已链接」（`with_llama=false` 时 VLM 显示未链接，属正常） |
| 3 | 设置页「模型」 | 版面 / VLM / 投影器三行都显示文件名；方向模型可「未选择」（可选） |
| 4 | 识别页顶部 | 「模型已就绪」 |
| 5 | 拍一页 | 进度从「正在分析版面…」→「已处理 k/n 个版面块」 |
| 6 | 结果页 Markdown | 标题带 `#`、正文分段、表格/公式保留原文 |
| 7 | 结果页「版面块」 | `label` 是 `doc_title`/`text`/`table` 等，`order` 从 1 连续；同一页的块数量与框位置应与 PC / 后端版面结果基本一致（端上若把整页判成 1 条 `text`/`image`，说明预处理又退回 letterbox） |
| 8 | 耗时 | 单页几十秒量级（0.9B 端侧模型，块越多越慢） |
| 9 | 日志审计 | 有环境头（机型 / iOS / 预设 / 引擎链接状态）、逐块耗时与 llama.cpp 输出；「复制当前 / 导出当前」跟随所选筛选（仅错误时只带错误行） |
| 10 | 日志首屏「求值路径」 | 必须是 `mtmd_helper_eval_chunks`；若显示「内置 EvalChunks（不支持 M-RoPE）」，说明 llama.xcframework 没带上 `mtmd-helper.h`，识别会每块都失败（重建框架，别在端上找显存问题） |
| 11 | 斜着拍一页（左右各歪 5°–10°） | 结果页「图像」tab 里的页面是**正**的（可带白边），块框贴文字；日志有「几何归一化：倾角 x.xx°」。同一页的块数应明显少于矫正前（倾斜时同一行被切成多块） |
| 12 | 结果页右上角「查看原图」 | 切到无标记原图（无框、无序号、无浮动工具栏），按钮变成返回箭头；再点回到归一化页面并复位缩放 |
| 13 | 倒置拍一页（页面旋转 180°） | 装了方向模型时：「图像」tab 页面被转正，Markdown 文本正常；日志有「方向分类：180°（逆时针修正，置信度 …，策略 primary / reverse_recheck）」。没装方向模型：不做方向矫正（属预期），换一张或装模型验证 |
| 15 | 带扫描黑边的 90° 侧拍页 | 日志里方向那条带「分类前裁掉黑边」；角度应是 90 而不是 270（黑边不裁时实测会判反） |
| 14 | 正放的扫描页 | 日志「几何归一化：页面已正立且水平，未做几何矫正」——**不该**重采样（`geometry.applied=false`） |
| 16 | 打开「拍摄识别」再拍一张图；退出后用「从相册选择」打开一张图 | 相机正常打开，拍摄后进入扫描处理；相册图进入四角调整，不应打开相机或退出 App。有无可选扫描模型各跑一次 |
| 17 | 从相册选图后不点「采纳」，结束 App 进程并重新打开 | 「设置 → 日志审计 → 全部」仍能看到上一次的「开始读取相册图片」和「开始检查前置引擎」，不依赖 OCR 是否启动 |
| 18 | 同一张带斜角的纸，在「文档边缘检测」里分别切换 Vision、docaligner、M-LSD、无；再试一次把不兼容 ONNX 放入对应槽位 | 预览框贴纸边；日志「实时框图」「照片框图」显示同一实际来源和检测毫秒数。「无」不检测；不兼容模型有提示并退回 Vision |
| 18b | 选 M-LSD，镜头对着白墙 3 秒后再对准纸张 | 前 2 秒没有框；2 秒后日志出现「启用传统 LSD 兜底」，对准纸张后立即恢复为 M-LSD |
| 19 | 拍带彩色外边缘的页面选「使用框图」；再对一张没有明显纸张边缘的图（桌面纹理、整页扫描）从相册选入 | 框图命中时**不出现**四角编辑，日志有「直接采纳框图四角」，直接进入增强；未命中时才进四角编辑，可拖动角点后点「采纳」或「送入全图」。全图保留边缘；采纳尺寸与实际版面尺寸可在日志核对，残余倾角单独标记 |
| 20 | 分别配置方向、UVDoc、DocRes，用倒置弯曲页复测；增强分别选原图、现代文档、现代文档 Plus，另用一个无效的展平模型复测 | 方向与 UVDoc 在选区后执行，「现代文档」传统项优先走系统文档增强、回退 Metal 算子，DocRes 只在 Plus 预设执行；无效模型不会让其他阶段失效。日志记录采用或跳过的阶段，版面不重复找纸张或判方向 |
| 21 | 从 iCloud Drive 等来源**只勾选** `UVDoc_grid.onnx` 导入，分别走弹窗的「取消」与「选择 .data」两条分支；再测一次勾选两个文件、以及 `.onnx` 放本 App 的 Documents / `.data` 放本 App 的 Models 后重新扫描 | 只选 `.onnx` 时弹「选择的模型缺失参数权重，请选择伴生.onnx.data文件」，只有普通「选择 .data」与红色「取消」两个按钮；取消后整笔退出、槽位不写入也不残留待定状态；选择后按原名复制进 Models 并完成导入，日志有「采用 UVDoc 展平结果」。一次勾选两个或权重已就位时不弹窗 |
| 22 | 在带状态栏的设备打开相机、四角编辑和图像增强；在增强左右滑动预设、双指缩放并拖动预览；点「裁剪」再点四角页 ✕ | 顶部控件不与状态栏重合；增强页无顶部标题栏、预览占满上方；预设顺序为传统项在前、去摩尔纹居中、Plus 项在最右，Plus 标题右侧有黄底白字徽标；未配置增强模型时 Plus 项置灰；底部操作条左起「取消（红）/ 裁剪（通常）」、右侧「采纳（绿）」；缩放拖动跟手、双击可放大与复位；从「裁剪」返回后 ✕ 回到增强页而不是退出扫描 |
| 23 | 先完成一次本地 OCR，再用大照片分别选择「现代文档」「重度模糊」与对应的 Plus 版本；测试处理时取消、未配置增强模型和内存不足 | 传统版本走系统文档增强/Metal 算子、无需模型；Plus 版本真模型成功时分别记录 `appearance`、`deblurring`，采纳后 OCR 使用增强图。失败时界面明确提示已改用基础增强，日志有阶段及原因；取消不提交 OCR |
| 24 | 等「现代文档 Plus」「古典文献」分别完成后，来回切换它们与「原图」，再选「现代文档 Plus」并采纳；换另一张图重复 | 切回成功预设时不再出现处理动画，日志出现「恢复增强缓存」，没有模型加载或推理记录；采纳仍使用完整增强图，换图不复用旧结果 |
| 25 | 冷启动 App 后立刻点「拍摄识别」 | 检测模型已常驻时直接进相机；未就绪时主界面显示「正在加载文档边缘检测模型…」，装好后自动进相机。日志有「模型：拍摄与图像处理 · 文档边缘检测就绪」 |
| 26 | 相册选图 → 裁四角 → 选「现代文档 Plus」→ 采纳 | 采纳后阶段一被卸载、阶段二开始装：结果行先显示「准备识别 / 加载识别器中」，随后转「识别中…」。日志顺序为「拍摄与图像处理 · 卸载」→「版面与文字识别」加载 |
| 27 | 识别完成后立刻再点「拍摄识别」，如此来回 3 次 | 每次进流程都先卸阶段二再装阶段一（日志「版面与文字识别 · 卸载」），相机正常打开；反复切换不出现内存终止 |
| 28 | 取景框里页面已被绿框贴住 → 点「使用框图」；再对同一页点「整张照片」 | 「使用框图」按**取景框里那个框**裁剪（不出现四角编辑，也不裁成整图）；日志有「已收到相机照片，使用框图，带实时框 W×H」与「采用照片框图四角」或「沿用实时框图四角 / 以实时框为准」。「整张照片」不裁剪，日志「采用全图，跳过四角裁剪」 |

| 29 | 清除配置后进入「设置 → 模型预设」，在未导入模型时打开 Core ML，分别用支持加速的真机和模拟器检查 | 默认关闭。真机检查通过后可以开启，设置页不加载 DocRes。模拟器显示设备不支持并保持关闭 |
| 30 | 同一张含小字的照片、同一种 Plus 智能增强，分别测试 FP32 和静态 INT8。每种模型测 CPU 自动、CPU 更快、Core ML 自动，分别记录首次和后续的新图耗时 | 日志包含推理尺寸、块数和合成耗时，记录 Core ML 分区或 CPU 回退原因。「更快」推理长边 ≤384。放大对照细笔画，采纳后检查 OCR 使用原扫描尺寸的合成图（受整页像素护栏约束） |
| 31 | 选择采用 Core ML 的智能增强，在创建会话或执行推理时终止进程，再启动 App | 日志显示上次中断阶段，Core ML 开关关闭，同一张图可继续用 CPU。若遇到自然退出，同时检查 iOS 分析数据中的同时间 `.ips` 或 `JetsamEvent` |
| 32 | 设置 → 翻译设置，切换目标语言为「波斯语」，退出并重启 App | 列表里波斯语带勾；重启后仍显示「波斯语」。翻译目标语言不影响识别结果 |
| 33 | 已识别完成的项目 → 「开始翻译」 | 项目状态变「翻译中」，左侧页数变 `x/y 页` 并随进度增长；完成后变「已翻译」，页数恢复「N 页」。日志有「翻译引擎创建」「翻译 <提示词> → <生成> token」 |
| 34 | 翻译进行中，在首页点「拍照识别」或「选择图片」 | 弹「当前翻译任务正在进行中」，说明添加材料会暂停当前任务；确认后翻译停下并等当前页收尾，扫描流程正常进入。首页导航上方出现黄色横幅「当前翻译任务暂停中，可以继续」 |
| 35 | 点横幅里的「继续」行（先恢复翻译，再恢复识别） | 恢复一条时另一条自动暂停并出现在横幅里；两行同时存在时黄色背景分两行显示。反复切换不出现两个阶段同时驻留（日志里卸载/加载交替） |
| 36 | 打开一页识别结果 → Markdown 右下角工具按钮 | 无译文时「翻译 / 双语」置灰、默认「原文」；有译文时选「双语」，原文下方追加蓝色译文，选「翻译」只显示译文。版面块 tab 里逐块也能看到蓝色译文 |
| 37 | 换目标语言后重新「开始翻译」；再测一次没有翻译模型文件的情况 | 旧译文被覆盖为新语言；未选翻译模型时「开始翻译」置灰并提示到「设置 → 模型文件 → 翻译」选择 |
| 38 | 项目已按英语译完 → 设置 → 翻译设置改成日语 → 回项目详情 | 「开始翻译」**可点**（不再置灰）；提示写「已有「英语」译文；当前目标是「日语」」；译完后状态变「已翻译」，左侧页数按新语言重算 |
| 39 | 翻译进行中把翻译模型换成一个坏文件（或让设备存储写满） | 装载失败时只提示并保留队列意图（不把整队标失败）；单页失败只标该页并继续下一页，页图标为橙色「翻译失败」，可重新开始翻译 |
| 40 | 首页「选择pdf」选择一个多页 PDF | 逐页渲染后进入扫描 / 增强流程；首张采纳创建项目，默认名为 `文件{原始名}-{date}` |
| 41 | 在「照片」或「文件」App 分享图片到「VL 识别」 | 分享扩展短暂显示「正在发送到 VL 识别…」后打开主 App；新建项目默认名为 `系统图片分享{date}` |
| 42 | 在「文件」App 分享 PDF 到「VL 识别」 | 同 41，PDF 逐页渲染后导入，默认名为 `系统文件分享{date}` |
| 43 | 分别从拍照、相册、文件选择、PDF 选择创建新项目 | 默认名依次为 `相机{date}` / `图片上传{date}` / `图片上传{date}` / `文件{原始名}-{date}`；`date` 为本地时间 `yyyy-MM-dd HH:mm` |
| 40 | 增强页选「现代文档 Plus」→ 点「裁剪」→ 四角页点 ✕ 返回 | 回到增强页仍选中 Plus，预览是增强后的图（不是原图）；采纳存进项目的是增强图。日志有「恢复增强缓存」 |
| 41 | 大图进入「正在准备图片…」与「正在处理页面…」两个阶段 | 两处都有「取消」按钮，点击能中断当前处理并退出，不会卡到只能强杀 App |
| 42 | 相册选 3 张 → 第 1 张采纳后点「取消」 | 关闭后**不**跳转到项目详情；但已保存的页仍自动进入识别队列（首页横幅/项目状态可见） |
| 43 | 有排队任务时把 App 切到后台，等系统唤醒 | 日志出现「后台队列：已申请后台处理机会」→ 唤醒后「后台队列：开始处理排队任务」；时间用尽时「后台时间用尽，让位」，剩余页仍在队列里，下次续跑 |
| 44 | 识别跑到一半 → 添加材料并确认暂停 → 导入结束 | 首页横幅与项目详情都出现「继续识别」；列表状态显示「识别已暂停」而不是「识别中」；点继续后恢复，另一条任务自动暂停 |
| 45 | 启动时磁盘上放一个没有 project.json 的项目目录和一个损坏的 project.json | 前者直接清理；后者改名为 `.unreadable-…` 并只提示一次（不再每次启动弹同一句），可在文件 App 里取回 project.json |
| 46 | 倒置 / 侧放（90°、270°）各拍一页 → 增强页看到已摆正的页面 → 点「裁剪」 | 四角编辑页展示的是**已按方向模型旋转后的原图**（与增强页同向），四角贴合纸张边缘；日志有「原图与四角已按方向模型同步旋转 N°」。不再出现「增强页是正的、裁剪页是侧放/倒置」 |
| 47 | 在四角编辑页拖动底部旋转条（-180°…180°）后再拖四角、点「采纳」；再试一次拖动后点「送入全图」 | 旋转时页面与四个角点一起转，画布放大到容纳整页（不裁掉内容）；拖四角后旋转角点跟着走；点「采纳」裁剪的是**旋转后**的图，日志有「手动旋转 N° 后裁剪」。点角度数字可归零；「送入全图」保留当前旋转角度 |
| 48 | 增强页点「裁剪」→ 改四角与旋转角度 → 采纳；再点「裁剪」→ ✕ 返回 | 重裁不再重新判方向（日志无新的「方向分类」行），回到的是旋转后的原图与上次的四角 / 角度；✕ 仍回到增强页 |
| 49 | 项目列表里放一个名称很长的项目；再让某个项目进入识别中、另一个进入翻译中 | 名称最多两行、超出在第二行末省略；识别中 / 翻译中的行把页数换成「进度条 + x/y 页」，比例随处理推进变化，**行高与普通行一致**（列表不跳动）；其余状态仍是灰色页数文案 |
| 50 | 项目详情页：看操作区；识别中 / 翻译中时点提示文案下方的「暂停」 | 「开始识别」「开始翻译」同一行、各占一半宽度；提示文案下方有进度条与 x/y 页；识别中 / 翻译中时右侧出现「暂停」，点击后做完手头这一页即停，状态变「识别已暂停 / 翻译已暂停」，按钮换成「继续识别 / 继续翻译」，点继续能接回 |
| 51 | 项目 A 识别中 → 打开项目 B 点「开始识别」；再试 A 识别中时给 B 点「开始翻译」 | B 的页排到 A 之后继续处理，**A 正在跑的页不被打断重来**（日志无多余的阶段卸载 / 装载）；B 排队期间列表显示「识别中」+ 进度条；点「开始翻译」时识别按设计让位（做完当前页），翻译接管后可再从横幅或详情继续识别 |

### 一键屏幕翻译（快捷指令 / 操作按钮）走查

| 操作 | 预期 |
|---|---|
| 「快捷指令」新建：先加系统「截屏」→ 再加本 App「一键屏幕翻译」，点开「截屏」参数选「快捷指令变量」并选中上一步截屏结果（不是「Choose / 选择文件」）；在 App 未运行时运行 | App 冷启动进入全屏原位翻译页：先铺满原截图，识别 / 翻译完成后译文层淡入，位置与原文字块对齐 |
| App 在前台时从快捷指令运行同一快捷指令 | 热启动直接弹出全屏翻译页，不重启 App；关闭后临时截图文件被删除 |
| 全屏页长按画面 | 译文层隐藏显示原截图；松手恢复译文；双指缩放 / 拖动正常，缩回 1x 复位 |
| 全屏页点击某条译文 | 提示「已复制译文」，粘贴板内容与译文一致（RTL 文本顺序正确） |
| 全屏页点左上角 ✕ | 退出全屏并恢复主界面；再次从快捷指令触发可重新进入 |
| 快捷指令动作列表 | 本 App 只出现「一键屏幕翻译」「屏幕翻译预览」两个动作，无「打开屏幕翻译」 |
| 完成一次屏幕翻译后，从快捷指令运行「屏幕翻译预览」 | 打开 App 直接显示上一次的原截图 + 译文覆盖层（不重新识别 / 翻译），长按对比、缩放、点击复制均可用 |
| 从未翻译过或历史结果被清理后运行「屏幕翻译预览」 | 打开 App 并弹出「还没有屏幕翻译结果，请先运行一次『一键屏幕翻译』」，不崩溃 |
| 从「屏幕翻译预览」关闭全屏页 | 只关闭预览，不删除已保存的上一次结果，可再次预览 |
| 设置 → 快速控制 → 安装控制项（快捷指令） | 弹 dialog 说明系统不能直接添加控制项 / 不提供 ControlWidget，可跳转「快捷指令」或系统设置 |
| 设置 → 快速控制 → 设置操作按钮 | 弹 dialog 说明操作按钮只能在系统设置里绑定到快捷指令，可跳转系统设置或快捷指令 |
| 设备开启「粗体文本 / 放大字体」后重复翻译 | 全屏页按钮与提示留在安全区，不被灵动岛 / 底部指示条遮挡（`scripts/check-safe-area.sh` 通过） |
| 在禁止截屏的 App 内用系统截屏动作 | 截图纯黑或空，翻译页给出「没有识别到可翻译的文字」/ 可读错误，不崩溃，可关闭返回 |

抓日志（Windows）：优先用 App 内**设置 → 日志审计**（`⋯ → 复制当前 / 导出当前`，跟随顶部筛选），
这里能看到 llama.cpp 自己的报错行（Metal 分配、KV 槽位、mmproj 不匹配）；
iTunes 看不到运行日志，装 `3uTools` 只能看崩溃日志。

## 6. 快速路径：只验链路，不带本地 VLM

CI 里把 `with_llama` 关掉（或 Mac 上 `bash scripts/bootstrap.sh --no-llama`），
装好后在设置页把「运行方式」切到**远程服务**，地址填 `http://<电脑IP>:8118/v1`：

```bash
llama-server -m PaddleOCR-VL-1.8-GGUF.gguf --mmproj PaddleOCR-VL-1.8-GGUF-mmproj.gguf \
  --host 0.0.0.0 --port 8118
```

这条路径能验证：版面模型、裁块、提示词、Markdown 合并、UI 全链路，
只剩「设备内 llama.cpp」没验。链路绿了再回去编译 xcframework。

> 远程模式走明文 HTTP，Info.plist 已开 `NSAllowsArbitraryLoads`（仅内网调试用）。

### iOS 项目走查

| 操作 | 预期 |
|---|---|
| 从「识别」拍一张并采纳 | 打开新项目详情并定位到新增页。项目为黄色「待识别」，返回后列表定位到该项目 |
| 在相册按 3、1、2 的顺序选择三张图，逐张采纳 | 按选图顺序保存至同一项目，前两次采纳继续扫描，最后一次定位到第 3 页。手动开始识别前保持待识别 |
| 在项目详情开始识别，从网格的虚线入口或右下角加号追加一页 | 项目呈蓝色并更新完成页数。队列在当前页之后让出资源，扫描结束后处理剩余页和新增页 |
| 给已识别项目追加材料，选择「仅处理新材料」或「重新处理」 | 前者跳过已完成页面，后者处理所有页面。全页完成后显示绿色「已识别」，已完成页可打开结果详情 |
| 单选项目重命名，多选移除，其中一个在识别 | 单选显示重命名。移除后项目消失，磁盘目录被清理，旧结果不会重新出现 |
| 队列运行中结束 App 再打开，且有另一个待识别项目 | 已保存的项目、名称、页序和结果恢复。此前排队且尚未成功提交的页面继续识别，待识别项目保持原状态 |

## 7. 排错

| 现象 | 原因 / 处理 |
|---|---|
| Actions 里 llama 步骤超时/失败 | 先看日志尾部；实在不行关掉 `with_llama` 走远程模式，别卡在编译上 |
| `package-ipa.sh` 报 `缺少 VLOCR.xcodeproj` | 先 `xcodegen generate`（或 `bootstrap.sh`） |
| 报 `Embed 未生效：.app 里没有 llama.framework` | 工程生成时 llama 已存在但 embed 没生效；删 `VLOCR.xcodeproj` 重新 `xcodegen generate` |
| ipa 里没有 `opencv2.framework` | 正常：官方 OpenCV iOS 包是静态框架，只参与链接，代码已进 `VLOCR` 主二进制；`package-ipa.sh` 会主动删掉 Xcode 塞进来的空壳 |
| Sideloadly 报 `Unable to sign` / `Invalid IPA` | ipa 不是 arm64 真机包，或没解压对；确认 `Payload/VLOCR.app/VLOCR` 的 `lipo -archs` 是 `arm64` |
| 安装报 `APIInternalError Code=58`，底层 `NSPOSIXErrorDomain Code=62 "Too many levels of symbolic links"`，路径指向 `Frameworks/opencv2.framework/opencv2` | 框架是 macOS 风格版本化布局（`opencv2 -> Versions/Current/opencv2`、`Versions/Current -> A`），installd 在 stage 阶段解析符号链接成环。脚本现已自动摊平（`fetch-opencv.sh` / `bootstrap.sh` / `package-ipa.sh` 都会跑 `flatten-frameworks.sh`，`package-ipa.sh` 还会在仍有符号链接时硬失败）。若手里是旧 ipa，重跑 `bash scripts/package-ipa.sh` 再装 |
| `package-ipa.sh` 报 `缺 Info.plist` / `可执行文件被换成了 stub`，archive 日志有 `note: Injecting stub binary into codeless framework` | ①源框架还是版本化布局（`Versions/`）→ 先看摊平步骤是否生效；②该框架是**静态框架**（`opencv2` 是 `.a`）却写了 `embed: true`：Xcode 会抽掉 `.a` 再塞 stub。`project.yml` 里 `opencv2` 已改为 `embed: false`（`bootstrap.sh` 会按二进制形态自动写回），`package-ipa.sh` 也会把静态框架的空壳从 Payload 删掉。重跑 `bash scripts/bootstrap.sh` + `bash scripts/package-ipa.sh` 即可 |
| Sideloadly 装完点图标闪退 | ①没信任证书 ②没开开发者模式 ③框架签名失败（换 `with_llama=false` 验证是不是 llama.framework 引起） |
| App 打开是空白/立刻退出 | 同上，多半是签名不完整；重新用 Sideloadly 装一次 |
| 设置页显示「引擎 未链接」 | 该 ipa 是不含对应引擎的构建（`with_llama=false`），不是 bug |
| 设置页三行都「未选择」 | 模型没传进 App；iTunes 传完后点「重新扫描 Documents 目录」 |
| 识别报「视觉语言模型加载失败」 | GGUF 架构 `paddleocr` 需要较新的 llama.cpp；改 `LLAMA_CACHE_KEY` 重建 |
| 整页全部「提示词推理失败」 | 到「设置 → 日志审计」按 `错误` 筛：看是 `视觉编码失败`（视觉塔后端 / mmproj 版本）还是 `图像 chunk 解码失败 rc=…`（显存 / n_ctx / n_batch 不够），日志里带 token 数与上下文数值 |
| 识别报「版面模型输入名不是 PaddleX 导出形态」 | ONNX 不是 `image/im_shape/scale_factor` 三输入，重新导出 |
| 版面框整体错位 | 用 `tools/verify_layout_onnx.py` 在桌面复核；桌面也错位才是模型/导出问题 |
| 「图像」里的页面变正了 / 有白边 | 几何归一化的正常结果；「查看原图」可看原始画面 |
| 页面被裁掉一块 / 缺字 | 纸张四边形误检（`geometry.rectified=true` 且 `geometry.note` 里「占页 %」偏低）；拿该图跑 `impl/shard` 的 `DetectDocumentQuad` 单测数据排查，或临时不装方向模型对比 |
| 所有页面都判成 0° | 方向模型预处理被写成「只 /255」；用 `tools/verify_doc_ori_onnx.py --expect 90` 对拍 |
| 日志「倾角估计贴住搜索上限」 | 倾斜 > ±8°，几何层故意不转（硬转会引入更大误差），重拍 |
| 7 天后打不开 | 免费证书过期，重新签名安装 |

## 8. 首次真机最可能先炸的地方

1. **Swift/ObjC++ 桥接编译错误**（`impl/shard` 是新 C++ 代码，尚未在真机编译过）。
   先用 `with_llama=false` 出一版小 ipa，能把「桥接 + 版面」单独验证。
2. **llama.cpp `mtmd` 签名漂移**：只影响 `impl/shard/src/engines/mtmd_vlm.cpp`。
3. **ORT 头文件探测失败**：不会编译报错，而是设置页「引擎未链接」——
   所以设置页那两行是第一个要看的信号。
