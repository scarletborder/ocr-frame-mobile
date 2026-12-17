# impl/shard · iOS / Android 共用的 VL 线核心

两个移动端 demo 共用同一份 C++17 源码，**VL 线规则只在这里定义一次**：

| 共享内容 | 平台侧还剩什么 |
|---|---|
| 25 类版面标签字典、跳过排序 / 忽略 Markdown / 纯插图集合 | 图片解码（CGImage / Bitmap → RGB） |
| 官方提示词（`OCR:` / `Table Recognition:` / `Formula Recognition:` …） | 推理库的链接方式（xcframework / CMake） |
| **四种模型族的对话包装 / 提示词 / 整页输出解析**（PaddleOCR-VL / dots.ocr / surya-2.5 / Nuqta） | 模型文件选择与方案切换（`ModelStore`） |
| **几何归一化**（方向 → 透视 → 倾角）、版面预处理（拉伸 800×800 + /255）、裁块、像素上限 | UI |
| 检测后处理：阈值 → NMS → 整页伪框 → 阅读顺序（V4 官方 D²RO / V3 order） | 模型文件选择与持久化 |
| 三阶段编排（几何 → 版面 → 逐块 VLM → Markdown） | 远程服务的 HTTP 实现 |
| 三个识别引擎（ONNX Runtime ×2 / llama.cpp+mtmd）+ 一个翻译引擎（llama.cpp 纯文本） | — |
| 翻译提示词拼装（按 GGUF 自带 chat template）与逐块译文 | 译文存储 / 原文-译文对照呈现 |

## 1. 目录

```
impl/shard/
├── include/vlcore/
│   ├── core.hpp        纯逻辑接口：标签规则、图像、后处理、Markdown
│   ├── geometry.hpp    几何归一化接口：方向 / 四边形透视 / 倾角
│   ├── engines.hpp     推理引擎的抽象 + 工厂 + 是否编译进构建
│   ├── ocr.hpp         传统 OCR 线（PP-StructureV3）：参数 / DB 后处理 / CTC / 编排
│   ├── frame_lines.hpp 文档边缘检测的共用后处理：线段合并 + 四边形拟合
│   ├── pipeline.hpp    VL 线三阶段编排
│   └── vlcore_c.h      C 门面（iOS 用 ObjC++、Android 用 JNI 调用它）
├── src/
│   ├── core.cpp        标签表、版面预处理/裁块/缩放、NMS+阅读顺序、Markdown、JSON
│   ├── geometry.cpp    灰度缩图 / Otsu / 最大连通域 / 四点单应 / 双线性重采样 / 投影法倾角
│   ├── ocr_core.cpp    传统线纯逻辑：检测预处理尺寸、DB 后处理、CTC 解码、阅读顺序
│   ├── ocr_pipeline.cpp 传统线整页编排：版面（可选）→ 检测 → 识别 → 排序 → Markdown
│   ├── pipeline.cpp    VL 线编排：单块失败不拖垮整页
│   ├── frame_lines.cpp 线段合并（共线并簇）+ 四边形拟合（四边线支撑度打分）
│   ├── frame_lsd.cpp   传统 OpenCV LSD 兜底（可选依赖；没链接时退化为「不可用」）
│   ├── vlcore_c.cpp    C 门面实现（JSON 结果 + malloc 字符串约定 + 归一化图回传）
│   └── engines/
│       ├── ort_layout.cpp       PP-DocLayoutV4 / V3 兼容（ONNX Runtime C API；V4 读 qi + 双关系矩阵按官方 D²RO 解码）
│       ├── ort_mlsd.cpp         M-LSD 线段检测（ONNX Runtime；tiny/large、fp16/fp32 同一条路径）
│       ├── ort_orientation.cpp  PP-LCNet_x1_0_doc_ori（同上，3×224×224 → 4 类）
│       ├── ort_text_det.cpp     PP-OCRv5 文本检测（DB，ONNX Runtime）
│       ├── ort_text_rec.cpp     PP-OCRv5 文本识别（CTC + 字符表，ONNX Runtime）
│       ├── mtmd_vlm.cpp         PaddleOCR-VL（llama.cpp + libmtmd）
│       └── llama_translate.cpp  Hy-MT2 / Hy-MT3 纯文本翻译（llama.cpp）
└── tests/
    ├── test_core.cpp            桌面单测（无模型即可跑）
    ├── test_ocr.cpp             传统线纯逻辑单测（预处理 / DB / CTC / 阅读顺序）
    ├── ocr_smoke.cpp            真模型冒烟（加载 + 整页出字，排障用）
    └── translate_bench.cpp      翻译速度基准（Q8_0 vs Q4_K_M）
```

### 1.1 几何归一化做什么、不做什么

```
页面 ──① 方向分类(可选)──② 最大四边形检测 + warpPerspective ──③ 投影法倾角──> 归一化页面
        0/90/180/270         纸张四角 → 规则矩形（占页 <30% 不裁）     ±8° 精修
```

- **做**：把「拍歪的页」变成「文字行水平、页面铺正」的规则图像，让版面框天然轴对齐、块裁剪不再带进邻行。
- **不做**（会安全跳过，绝不硬来）：置信度不足的方向判定、占页过小的四边形、贴住 ±8° 搜索边界的倾角。
- **没做**（后续层）：去弯折（UVDoc）、块级四边形裁剪、行级 det 兜底、镜头畸变标定。
- 已是正立且水平的页（扫描件）**零重采样**：`transformed=false`，像素原样返回。

## 1.2 文档边缘检测（可选）

拍摄/选图时的四角检测有两条模型方案，共用同一套「线段 → 四边形」后处理：

| 方案 | 引擎 | 输入 → 输出 |
|---|---|---|
| docaligner-lcnet100 | `engines/ort_scan.cpp` | `[1,3,256,256]` → 四角热力图 `[1,4,128,128]` |
| M-LSD | `engines/ort_mlsd.cpp` | `[1,4,H,W]`（RGB+常量 alpha，0–255）→ 16 通道 raw map `[1,16,h,w]` |

M-LSD 的输出里 `ch7` 是中心点 logits、`ch8–11` 是两端点位移；`h` 可能是 `H/2`（large）也可能是
`H/4` 再双线性放大（tiny），**全部从模型形状读出来**，所以 tiny/large、320/512、fp16/fp32 都走
同一条代码路径（`VLCORE_ORT_ENABLED` 下还会处理 float16 的 I/O）。后处理：

```
sigmoid(ch7) → 3×3 局部极大 → 分数 > 0.10 → 取前 200 个中心点
→ 位移解码成线段（长度 > 20 半分辨率像素）→ 合并共线 → 四边形拟合
```

四边形打分 = `min(四边线支撑度) × 直角性 × sqrt(面积占比)`。**线支撑度**同时看「覆盖比例」与
「外延比例」：文档的边框线止于自己的角点，而显示器边框 / 桌面边缘这类背景结构会一直延伸出候选
四边形，因此后者被扣分 —— 这就是「居中文档」能赢过「更大的背景矩形」的原因。

任何方案连续 2 秒给不出有效边框时，平台侧调 `vlcore_scan_detect_lsd()` 走传统兜底：
`cv::createLineSegmentDetector`（OpenCV 4.x imgproc 自带，不需要 contrib）+ 上面同一套
`MergeCollinearSegments` / `FitDocumentQuad`。OpenCV 是可选依赖（`VLCORE_WITH_OPENCV`，
或靠 `__has_include(<opencv2/imgproc.hpp>)` 自动探测）。

> 参考实现：`impl/ios/tools/verify_mlsd_onnx.py` 与 `src/frame_lines.cpp` 同源，改一边必须同步另一边。

## 1.3 方向模型（可选）

`PP-LCNet_x1_0_doc_ori`，预处理严格照官方 `inference.yml`：
短边缩 256 → **中心**裁 224 → `/255` → ImageNet `mean/std` → CHW；输出 4 类 `['0','90','180','270']`。

- **语义是「逆时针」修正角**：PaddleX `doc_preprocessor` 用 `rotate_image(img, label)` +
  `cv2.getRotationMatrix2D`（正角 = 逆时针），等价 `np.rot90(img, label/90)`；
  服务端 `ocr_core/stages/preprocess.py::resolve_page_orientation` 也是这个口径。
  写成顺时针会把 90 与 270 对调，等于主动把页面转歪。
- **不要**套用版面模型的「只 /255」。
- 两个已知误判（服务端实测过，端上照抄对策）：扫描**黑边**会主导分类器的 resize，把 90° 判成 270°
  → 分类前先裁掉与最外圈同色的黑边（只裁分类副本）；低置信（<0.85）时**反查对向角度**，
  看模型是否认为「已经正立」，按边际择优。
- 没装这个模型时该步自动跳过，其余两步照常生效。

引擎是否参与编译由 `__has_include` 自动探测（`VLCORE_WITH_ORT` / `VLCORE_WITHOUT_ORT` 等宏可强制覆盖）：
头文件存在才编译真实推理，否则工厂返回 `nullptr` 并给出可读错误——这样两端在没拉依赖时也能编译通过。

## 2. 编译

```bash
# 桌面：只编译纯逻辑 + 单测（不依赖任何模型/推理库）
cmake -S impl/shard -B build-shard
cmake --build build-shard
ctest --test-dir build-shard --output-on-failure
# 或直接：g++ -std=c++17 -I impl/shard/include impl/shard/src/*.cpp \
#          impl/shard/src/engines/*.cpp impl/shard/tests/test_core.cpp -o t && ./t

# 桌面 + 真模型：验证「手机要用的那份权重到底能不能加载/能不能出字」
# （排障工具，不进 ctest；需要 ONNX Runtime 与真实权重）
cmake -S impl/shard -B build-shard -DVLCORE_WITH_ORT=ON \
      -DONNXRUNTIME_INCLUDE_DIR=<ort>/include -DONNXRUNTIME_LIBRARY=<ort>/lib/onnxruntime.lib
cmake --build build-shard --target vlcore_ocr_smoke
./build-shard/tests/vlcore_ocr_smoke <det.onnx> <rec.onnx> <dict.txt> [page.raw] [layout.onnx]
```

> 端上报 `Load model from … failed:Protobuf parsing failed` 时先跑上面这条命令：
> 桌面能加载就说明权重没问题，坏的是**设备上那一份**（传输中断 / 还在 iCloud 下载）。

| 平台 | 接入方式 |
|---|---|
| iOS | `impl/ios/project.yml` 直接把 `../shard/src` 编进 App，`HEADER_SEARCH_PATHS` 指向 `../shard/include`；引擎由两个 xcframework 提供 |
| Android | `app/src/main/cpp/CMakeLists.txt` 用 `add_subdirectory(${SHARD_DIR})`，引擎由 ONNX Runtime AAR + llama.cpp 源码提供 |

## 3. C 门面（`vlcore_c.h`）

```c
vlcore_engine_t *vlcore_create(layout_onnx, vlm_gguf, mmproj_gguf, n_ctx, threads, &err);
vlcore_engine_t *vlcore_create_ex(layout_onnx, orientation_onnx, vlm_gguf, mmproj_gguf,
                                  n_ctx, threads, &err);      // 带可选方向模型
// 阶段二四种识别方案共用：family 0=paddle 1=dots 2=surya 3=nuqta；
// layout_onnx 可为 NULL；skip_layout=1 时整页一次生成（见 §3.3）。
vlcore_engine_t *vlcore_create_model(layout_onnx, vlm_gguf, mmproj_gguf,
                                     family, max_new_tokens, skip_layout,
                                     n_ctx, threads, &err);
char *vlcore_run(engine, rgb, w, h, progress, user, &err);   // 整页 JSON
char *vlcore_run_ex(engine, rgb, w, h, progress, user,
                    &out_rgb, &out_w, &out_h, &err);          // 整页 JSON + 归一化页面
void  vlcore_free_image(out_rgb);
char *vlcore_layout_json(engine, rgb, w, h, &err);           // 只做版面
char *vlcore_recognize_block(engine, rgb, w, h, label, &err); // 单块
char *vlcore_prompt_for_label(label);
void  vlcore_set_remote(engine, fn, user);                   // 远程识别回调
void  vlcore_set_log(fn, user);                              // 全局日志 sink（NULL 卸载）
void  vlcore_log(level, message);                            // 平台侧补一行日志
int   vlcore_layout_engine_built(void);
int   vlcore_orientation_engine_built(void);

// 传统 OCR 线（PP-StructureV3）：与 VL 线并列，端上互斥驻留（各自独立配置）
vlcore_ocr_engine_t *vlcore_ocr_create(layout_onnx, det_onnx, rec_onnx, rec_dict,
                                       seal_det_onnx, &options, &err);
char *vlcore_ocr_run(engine, rgb, w, h, progress, user,
                     &out_rgb, &out_w, &out_h, &err);       // 与 vlcore_run 同构的 JSON
void  vlcore_ocr_destroy(engine);
int   vlcore_ocr_engine_built(void);

// 第三阶段：纯文本翻译（与识别引擎分开创建，互斥驻留）
vlcore_translate_engine_t *vlcore_translate_create(model_gguf, n_ctx, threads, &err);
char *vlcore_translate_text(engine, text, target_language, max_tokens,
                            &prompt_tokens, &prompt_seconds,
                            &generated_tokens, &seconds, &err);
void  vlcore_translate_destroy(engine);
int   vlcore_translate_engine_built(void);
```

`vlcore_run_ex` 的 `out_rgb` 回传**实际用于识别**的页面：几何归一化会改变尺寸，
`blocks` 的 `bbox` 是这张图的坐标系，端上必须拿它当叠加底图，否则框会整体错位。
`*out_rgb == NULL` 表示本次没做几何变换，归一化页面就是传入的图。

日志约定：`level` 0/1/2/3 = 调试/信息/警告/错误（与 `vlcore::LogLevel` 同值）。装了 sink 之后，
核心编排（版面后处理、逐块耗时与失败原因）与 llama.cpp / ggml 自己的输出会一起走这条通道；
**没装 sink 时是空实现**，不产生额外开销。iOS 把它接到 App 内「日志」页，Android 可接 logcat。

约定：返回的 `char*` 由调用方 `vlcore_free_string`；`error` 也是 malloc 的 UTF-8 文本；
输入图像是紧排 RGB（`width*height*3`）。整页结果：

```json
{"markdown":"…","blocks":[{"label":"text","order":1,"score":0.91,
  "bbox":[100,50,700,120],"text":"…","recognized":true}],
  "geometry":{"applied":true,"orientation":0,"skew":1.25,"rectified":true,
              "width":2380,"height":3200,"note":"倾角 1.25°，透视矫正（占页 78%）"},
  "seconds":12.3}
```

`bbox` 的单位是**归一化页面**的像素（见 `geometry.width/height`），不是原图像素。

### 3.1 翻译引擎（第三阶段）

翻译模型是普通自回归指令模型（Hy-MT 系列，架构 `hunyuan-dense`），输入只有文本：

```
system: Translate the following segment into {Chinese|Persian|…}, without additional explanation.
user:   <待译文本>
```

- 提示词按 GGUF 自带的 `tokenizer.chat_template` 拼：模板里出现 `<｜hy_User｜>` 就用
  `<｜hy_begin▁of▁sentence｜>{system}<｜hy_place▁holder▁no▁3｜><｜hy_User｜>{text}<｜hy_Assistant｜>`，
  出现 `<|im_start|>` 用 ChatML，都没有才退回纯文本格式。
  **不调用** `llama_chat_apply_template`（其签名在 llama.cpp 各版本间改过）。
- `target_language` 传**英文名**（`Chinese` / `Persian` / `Pashto` …），与官方提示词一致；
  传缩写会让模型按字面理解，译文质量明显下降。
- 贪心解码（官方默认 `do_sample=False` 的端侧等价物），`n_batch = n_ubatch = 512`，
  提示词超出 `n_ctx` 直接报可读错误，不做静默截断。
- 计量出参：`prompt_tokens / prompt_seconds / generated_tokens / seconds`，端上写日志、做量化档对比。
- 速度基准（桌面，CPU）：

```bash
cmake -S impl/shard -B build-shard -DVLCORE_WITH_LLAMA=ON ...
cmake --build build-shard --target vlcore_translate_bench
./build-shard/tests/vlcore_translate_bench ~/models/Hy-MT3-1.8B-Q4_K_M.gguf --target Chinese --threads 4
```

### 3.2 传统 OCR 线（PP-StructureV3）

与 VL 线并列的第二条路线。两条线在端上**互斥驻留**：按预设加载只有被选中的那条会进内存，
切换方案时另一条由 `ModelStageDirector` 释放（各自独立配置、独立失效，但不同时占内存）。
参数结构体 `vlcore_ocr_options` 的字段与官方 `pipeline.predict(...)` 一一对应：

| 字段 | 官方参数 | 默认 |
|---|---|---|
| `use_layout_detection` | 版面区域检测开关 | 1 |
| `layout_threshold` / `layout_merge_mode` / `layout_unclip_ratio` / `layout_nms` | `layout_*` | 0.35 / large / 1.0 / 1 |
| `det_limit_side_len` / `det_limit_type` | `text_det_limit_side_len` / `text_det_limit_type` | 736 / min |
| `det_thresh` / `det_box_thresh` / `det_unclip_ratio` / `det_use_dilation` | `text_det_*` | 0.3 / 0.6 / 1.5 / 0 |
| `rec_batch_size` / `rec_score_thresh` | `text_rec_batch_size` / `text_rec_score_thresh` | 6 / 0.0 |
| `use_table/formula/seal/chart_recognition` | 同名开关 | 0（表格 / 公式 / 图表未实装） |

流程与实现要点：

```
整页 ─① 版面区域检测(可选，PP-DocLayout)─② DB 文本检测─③ 逐行 CTC 识别─④ 阅读顺序─> blocks
                                    └─ 印章检测(可选，另一路 DB + 识别)
```

- **预处理**：检测按 `limit_type` 等比缩放后**补零**到 32 的倍数，ImageNet mean/std 归一化；
  识别固定 3×48×320（宽超 320 直接压到 320，与官方 `resize_norm_img` 一致）。
- **DB 后处理**：`thresh` → 可选 2×2 膨胀 → 8 连通域 → 凸包 + 旋转卡壳求最小外接矩形 →
  `box_thresh` 过滤 → 按 `area*ratio/perimeter` 外扩。端上按轴对齐框裁块。
- **CTC 解码**：贪心（去 blank、去连续重复），字符表从 `.txt` 读；字符表末尾多出的一类按空格处理。
- **阅读顺序**：先按 y 中心聚行、行内按 x；整页 RTL 字符占比 > 50% 时行内改为右到左
  （只倒**块的顺序**，不动文本内容）。官方 PP-Structure 不做 RTL 特判，这里是与官方唯一的有意差异。
- **未实装**：表格结构识别（SLANet / 表格 cell det）、公式识别（PP-FormulaNet）、图表解析（PP-Chart2Table）
  的解码器。开关打开时记一条 `kLogWarn` 并跳过，绝不让整页失败（与后端 FIX-20261113-01 同源缺口）。

### 3.3 阶段二 · 四种模型族（识别方案）

同一个「版面 → 逐块 VLM → Markdown」流水线，换模型只换三件事：**对话包装 / 提示词 / 输出解析**。
全部集中在 `src/vlm_family.cpp`（`core.hpp::VlmFamily`），`mtmd_vlm.cpp` 只负责把包装好的文本送进 libmtmd。

| 方案 | 族 | 对话包装 | 块提示词 | 整页提示词（跳过版面时） | 坐标 |
|---|---|---|---|---|---|
| Paddle VL | 0 | `User: <media>{p}\nAssistant:\n` | `OCR:` / `Table Recognition:` / `Formula Recognition:` | 不提供（官方要求两阶段） | 版面模型给 |
| dots ocr | 1 | `<\|user\|><media>{p}<\|endofuser\|>\n<\|assistant\|>` | `Extract the text content from this image.` | `prompt_layout_all_en`（JSON：bbox + category + text） | VLM 吐像素坐标 |
| surya ocr | 2 | ChatML | `OCR this block image to HTML.` | `OCR this image to HTML. Each block is a div with data-label and data-bbox …` | VLM 吐 0–1000 归一化坐标 |
| nuqta | 3 | ChatML（GGUF 内已关 thinking） | 阿拉伯语系转写指令（原文照抄官方） | 同左 | **无**（整页一个 text 块） |

- **版面模型可选**：`vlcore_create_model` 的 `layout_onnx` 可为 NULL；`skip_layout=1` 时即使装了也不跑，
  整页一次生成。整页图先按族的像素上限等比缩小（dots 4 MP / surya 6 MP / nuqta 2.4 MP），
  坐标按「页面尺寸 / 送模型尺寸」映回；nuqta 没有坐标，返回一个覆盖整页的 `text` 块
  （`error="page_fallback"`，pipeline 据此直接用原始输出当 Markdown）。
- **输出清洗**：`CleanModelText` 去 ``` 围栏、去空 think 块、去末尾特殊 token；各族解析器只看清洗后的文本。
- **提示词不许意译**：dots 与 surya 的提示词是训练期契约，抄自官方仓库；nuqta 抄自模型卡。
- 这四族是**端侧专属**：后端 `impl/ocr_core/vl` 目前只有 PaddleOCR-VL，暂不需要同步 Python 侧；
  若后端也要支持，按 AGENTS §4.1 走 proto（`VlConfig` 需重新加引擎/族字段）。

桌面验证（与 `BuildVlmMessage` 拼出来的文本逐字一致；`<__media__>` 是 libmtmd 的图像占位符）：

```bash
# dots.ocr（qwen2；模板 <|user|>…<|endofuser|>，整页 prompt_layout_all_en）
llama-mtmd-cli -m dots.ocr-Q8_0.gguf --mmproj mmproj-dots.ocr-Q8_0.gguf -c 16384 \
  --image page.png -p "<|user|><__media__>Please output the layout information from the PDF image, …<|endofuser|>
<|assistant|>"

# surya-2.5（qwen35 / ChatML；整页 HIGH_ACCURACY_BBOX_PROMPT）
llama-mtmd-cli -m surya-2.5-Q8_0.gguf --mmproj surya-2.5-mmproj.gguf -c 16384 \
  --image page.png -p "<|im_start|>user
<__media__>OCR this image to HTML. Each block is a div with data-label and data-bbox (x0 y0 x1 y1, normalized 0-1000).<|im_end|>
<|im_start|>assistant
"

# nuqta（qwen35 / ChatML；纯文本转写，0.8B 与 4B 命令只差文件名）
llama-mtmd-cli -m nuqta-ocr-4b-Q8_0.gguf --mmproj nuqta-ocr-4b-mmproj-f16.gguf \
  -c 8192 --image-max-tokens 4096 --temp 0 --image page.png \
  -p "<|im_start|>user
<__media__>Transcribe the Arabic text in this image exactly as written. Include only the diacritics (tashkeel) that are visible in the image.<|im_end|>
<|im_start|>assistant
"
```

> `llama-mtmd-cli` 不会替我们套 chat template，所以提示词必须自带包装 ——
> 这也正是 `mtmd_vlm.cpp` 里 `BuildVlmMessage` 存在的理由。

## 4. 与后端 Python 的同源关系

| 本仓库 | 后端 |
|---|---|
| `core.cpp::kLabels` / `IsSkipOrder` / `RegionType` | `impl/ocr_core/vl/blocks.py::REGION_TYPES` / `SKIP_ORDER_LABELS` |
| `core.cpp::PromptFor` | `paddlex/inference/pipelines/paddleocr_vl/pipeline.py` 的 prompt 选择 |
| `core.cpp::RenderMarkdown` | `impl/ocr_core/vl/markdown.py` + `markdown_ignore_labels` |
| `core.hpp::Preset` | `impl/proto/preset.proto::VlConfig` + `ocr_core/vl/options.py` |
| `pipeline.cpp` | `ocr_core/vl/pipeline.py` + `adapter.py` |
| `geometry.cpp::EstimateSkewDegrees` | `impl/ocr_core/stages/preprocess.py::estimate_skew`（同思路：缩图 → Otsu → 行投影方差） |
| `geometry.cpp::NormalizePage` 的方向步 | `impl/ocr_core/stages/preprocess.py::resolve_page_orientation`（同模型 PP-LCNet_x1_0_doc_ori） |
| `geometry.cpp::DetectDocumentQuad` / `WarpPage` | 服务端**没有**页面级四边形矫正（只有行级 `crops.py::crop_box`），属端侧新增 |
| `ocr_core.cpp::DecodeDbBoxes` / `BuildDetInput` | `ocr_core/stages/detect.py`（L5 检测）+ PaddleOCR `DBPostProcess` 的同名语义 |
| `ocr_core.cpp::DecodeCtc` / `BuildRecInput` | PaddleOCR `CTCLabelDecode` / `resize_norm_img` |
| `ocr_pipeline.cpp` | `impl/ocr_core/pipelines.py` 传统线的「检测 → 识别 → 排序」段（端侧精简为整页流程） |

改这些规则时**必须同时改 Python 侧**，并跑 `impl/shard` 的单测与后端 `impl/ocr_core/tests/test_vl.py`。
