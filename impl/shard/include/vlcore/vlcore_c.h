/* vlcore C 门面：iOS（ObjC++）与 Android（JNI）都只调这一组函数。
 *
 * 约定：
 *   · 返回的 char* 一律由调用方用 vlcore_free_string 释放；
 *   · error 出参为 malloc 的 UTF-8 文本（可为 NULL），调用方同样用 vlcore_free_string 释放；
 *   · 输入图像是紧排 RGB（width*height*3），平台侧负责解码（CGImage / Bitmap）。
 */
#ifndef VLCORE_C_H
#define VLCORE_C_H

#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

typedef struct vlcore_engine vlcore_engine_t;

typedef void (*vlcore_progress_fn)(int done, int total, void *user);

/* 日志回调。level: 0=调试 1=信息 2=警告 3=错误。
 *
 * message 只在该回调内有效（不要保存指针）；回调可能来自任意线程（推理线程、llama.cpp
 * 内部线程），实现必须自己保证线程安全。未安装 sink 时核心不产生任何日志开销。 */
typedef void (*vlcore_log_fn)(int level, const char *message, void *user);

/* 安装全局日志 sink（进程内一次即可；fn 传 NULL 表示卸载）。
 * Android 可转 logcat，iOS 转 App 内「日志」页。 */
void vlcore_set_log(vlcore_log_fn fn, void *user);

/* 平台侧往同一路日志里补一行（例如「引擎创建参数」「开始识别 WxH」），
 * 让日志页里平台事件与核心事件按时间交错，便于定位卡在哪一段。 */
void vlcore_log(int level, const char *message);

/* 远程识别回调：返回 malloc 的文本（核心负责 free）；失败返回 NULL 并填 *error。 */
typedef char *(*vlcore_remote_fn)(const uint8_t *rgb, int width, int height,
                                  const char *prompt, void *user, char **error);

/* 任一模型路径传 NULL / 空串表示不加载该引擎（例如只做版面）。 */
vlcore_engine_t *vlcore_create(const char *layout_onnx_path,
                               const char *vlm_gguf_path,
                               const char *mmproj_gguf_path,
                               int n_ctx, int n_threads, char **error);

/* 带方向分类模型（可选）的创建入口：orientation 为空表示跳过方向矫正。
 *
 * 方向模型是 PP-LCNet_x1_0_doc_ori（.onnx，3x224x224 → 4 类 0/90/180/270），
 * 与版面模型共用同一套 ONNX Runtime，不需要额外的链接库。 */
vlcore_engine_t *vlcore_create_ex(const char *layout_onnx_path,
                                  const char *orientation_onnx_path,
                                  const char *vlm_gguf_path,
                                  const char *mmproj_gguf_path,
                                  int n_ctx, int n_threads, char **error);

/* 带「模型族 + 整页模式」的创建入口（阶段二四种识别方案共用）。
 *
 * family（与 core.hpp::VlmFamily 同值）：
 *   0 = PaddleOCR-VL（官方两阶段产线）
 *   1 = dots.ocr    （块：Extract the text content…；整页：prompt_layout_all_en → JSON）
 *   2 = surya-2.5   （块：OCR this block image to HTML；整页：div + data-bbox）
 *   3 = Nuqta OCR   （阿拉伯语系纯文本转写，无坐标）
 *
 * layout_onnx_path 可为 NULL —— dots / surya / nuqta 允许不配版面模型；
 * skip_layout=1 时即使装了版面模型也不跑，整页一次生成（坐标由模型给出，nuqta 只有纯文本）；
 * max_new_tokens<=0 用该族默认档（paddle 2048 / dots 8192 / surya 6144 / nuqta 4096）。 */
vlcore_engine_t *vlcore_create_model(const char *layout_onnx_path,
                                     const char *vlm_gguf_path,
                                     const char *mmproj_gguf_path,
                                     int family, int max_new_tokens, int skip_layout,
                                     int n_ctx, int n_threads, char **error);

void vlcore_destroy(vlcore_engine_t *engine);

/* 注册远程识别服务（未加载本地 VLM 时使用）。 */
void vlcore_set_remote(vlcore_engine_t *engine, vlcore_remote_fn fn, void *user);

int vlcore_has_layout(const vlcore_engine_t *engine);
int vlcore_has_orientation(const vlcore_engine_t *engine);
int vlcore_has_vlm(const vlcore_engine_t *engine);

/* 整页：版面 + 逐块识别 + Markdown。
 * 返回 {"markdown":"…","blocks":[{"label","order","score","bbox","text","recognized"}],
 *       "geometry":{…},"seconds":1.23} */
char *vlcore_run(vlcore_engine_t *engine, const uint8_t *rgb, int width, int height,
                 vlcore_progress_fn progress, void *user, char **error);

/* 整页识别 v2：额外回传**实际用于识别**的归一化页面（紧排 RGB，malloc 由核心分配）。
 *
 * 为什么要回传图像：几何归一化会改变尺寸与内容，blocks 的 bbox 是这张图的坐标系。
 * 端上若继续拿原图当底图叠加，框会整体错位（而且平台侧解码时还可能降采样过）。
 * out_rgb 出参为 NULL 表示本次没有做几何变换，此时归一化页面**就是**输入图像。
 * 三个 out 参数都可传 NULL（等价于 vlcore_run）。
 * 拿到非 NULL 的 *out_rgb 后必须用 vlcore_free_image 释放。 */
char *vlcore_run_ex(vlcore_engine_t *engine, const uint8_t *rgb, int width, int height,
                    vlcore_progress_fn progress, void *user,
                    uint8_t **out_rgb, int *out_width, int *out_height, char **error);

/* 同 vlcore_run_ex；输入已由扫描页决定选区与方向，只保留残余倾角校正。 */
char *vlcore_run_scan_ex(vlcore_engine_t *engine, const uint8_t *rgb, int width, int height,
                        vlcore_progress_fn progress, void *user,
                        uint8_t **out_rgb, int *out_width, int *out_height, char **error);

void vlcore_free_image(uint8_t *rgb);

/* 只做版面分析，返回块 JSON 数组（**在原始输入上**跑，不做几何归一化）。 */
char *vlcore_layout_json(vlcore_engine_t *engine, const uint8_t *rgb, int width, int height,
                         char **error);

/* 只做版面分析，但结果与整页识别同源：先几何归一化，再在归一化页面上跑版面，
 * 并可回传归一化页面（约定同 vlcore_run_ex，含 malloc 所有权与 vlcore_free_image）。 */
char *vlcore_layout_json_ex(vlcore_engine_t *engine, const uint8_t *rgb, int width, int height,
                            uint8_t **out_rgb, int *out_width, int *out_height, char **error);

/* 单块识别（label 决定提示词，如 text / table / display_formula）。 */
char *vlcore_recognize_block(vlcore_engine_t *engine, const uint8_t *rgb, int width, int height,
                             const char *label, char **error);

/* 官方提示词（"OCR:" 等），平台侧不需要自己维护标签表。 */
char *vlcore_prompt_for_label(const char *label);

/* 标签的区域类型（text / heading / subheading / caption / table / image / ...），
 * 供 UI 分组与叠加层使用，避免端上再抄一份标签表。 */
char *vlcore_region_type(const char *label);

/* 该引擎是否编译进本次构建（区分「没选模型」与「没链接库」）。 */
int vlcore_layout_engine_built(void);
int vlcore_orientation_engine_built(void);
int vlcore_vlm_engine_built(void);

const char *vlcore_preset_name(void);
const char *vlcore_preset_version(void);
const char *vlcore_pipeline_version(void);
int vlcore_max_new_tokens(void);

/* ---- 扫描前置引擎（文档边缘检测 / 曲面展平 / 图像增强）----
 *
 * 与识别引擎分开创建：几何三件套用完即可 destroy 释放内存，不必和常驻的
 * 版面 / VLM 引擎绑在一起。三个模型路径都允许 NULL / 空串（表示不加载该能力）。
 */
typedef struct vlcore_scan_engine vlcore_scan_engine_t;

typedef struct vlcore_scan_options {
    int docres_threads;      /* 0 = 默认（6） */
    int docres_use_coreml;   /* 0 = 强制 CPU；非 0 = 有 CoreML EP 就用 */
    int docres_tile;         /* 0 = 自动 */
    int docres_halo;         /* 0 = 按 tile 推导 */
    int docres_memory_mb;    /* 0 = 默认 */
    /* 文档边缘检测方案：0 = docaligner-lcnet100，1 = M-LSD（tiny/large、fp16/fp32 都走这条）。 */
    int frame_scheme;
} vlcore_scan_options;

vlcore_scan_engine_t *vlcore_scan_create(const char *docaligner_onnx,
                                         const char *orientation_onnx,
                                         const char *uvdoc_onnx,
                                         const char *docres_onnx,
                                         char **error);
vlcore_scan_engine_t *vlcore_scan_create_with_options(const char *docaligner_onnx,
                                                      const char *orientation_onnx,
                                                      const char *uvdoc_onnx,
                                                      const char *docres_onnx,
                                                      const vlcore_scan_options *options,
                                                      char **error);
void vlcore_scan_destroy(vlcore_scan_engine_t *engine);

/* 方向分类：输出逆时针旋转角度 0/90/180/270 与置信度。 */
int vlcore_scan_orient(vlcore_scan_engine_t *engine, const uint8_t *rgb, int width, int height,
                       int *ccw_degrees, float *confidence, char **error);

/* 文档四角：quad_xy 输出 8 个 float（x0,y0,...,x3,y3），归一化 0..1，顺序 tl/tr/br/bl。
 * 具体走哪个方案由创建时的 `vlcore_scan_options.frame_scheme` 决定。 */
int vlcore_scan_detect(vlcore_scan_engine_t *engine, const uint8_t *rgb, int width, int height,
                       float *quad_xy, char **error);

/* 当前引擎用的是哪个方案：0 = docaligner，1 = M-LSD（-1 = 没装文档边缘检测引擎）。 */
int vlcore_scan_frame_scheme(const vlcore_scan_engine_t *engine);

/* 传统 OpenCV LSD 兜底（无模型、无状态、线程安全）。
 *
 * 任何方案连续 2 秒拿不到有效边框后，端上按 2 Hz 调这个函数；一旦原方案重新给出有效框，
 * 立即以原方案为准（原方案优先级更高）。返回值与 vlcore_scan_detect 一致。 */
int vlcore_scan_detect_lsd(const uint8_t *rgb, int width, int height, float *quad_xy, char **error);

/* 本次构建是否带 OpenCV LSD / M-LSD 引擎（区分「没链接库」与「没选模型」）。 */
int vlcore_scan_lsd_built(void);
int vlcore_scan_mlsd_built(void);

/* 曲面展平：成功返回 1，*out_rgb 为 malloc 的紧排 RGB（用 vlcore_free_image 释放）。 */
int vlcore_scan_unwarp(vlcore_scan_engine_t *engine, const uint8_t *rgb, int width, int height,
                       uint8_t **out_rgb, int *out_width, int *out_height, char **error);

/* 图像增强：task = "appearance" / "deshadowing" / "deblurring"。输出保留输入尺寸，所有权同 unwarp。 */
int vlcore_scan_enhance(vlcore_scan_engine_t *engine, const uint8_t *rgb, int width, int height,
                        const char *task, uint8_t **out_rgb, int *out_width, int *out_height,
                        char **error);
/* 默认推理长边上限。 */
int vlcore_scan_docres_max_side(void);
int vlcore_scan_docres_uses_coreml(const vlcore_scan_engine_t *engine);
/* 图像增强分块与内存阈值：tile<=0 自动；memory_mb<=0 用默认。须在 enhance 前调用。 */
void vlcore_scan_set_docres_options(vlcore_scan_engine_t *engine, int tile, int halo, int memory_mb);
typedef int (*vlcore_cancel_fn)(void *user);
int vlcore_scan_enhance_ex(vlcore_scan_engine_t *engine, const uint8_t *rgb, int width, int height,
                           const char *task, vlcore_cancel_fn canceled, void *user,
                           uint8_t **out_rgb, int *out_width, int *out_height, char **error);

/* ---- 去摩尔纹（Moire-Zero · MZNet，ONNX）----
 *
 * 去摩尔纹与方向 / 展平一样属于阶段一，但它是**可选**的一步：开关关闭或没选模型时
 * 端上整步跳过。ONNX 与 Core ML 两种方案共用同一份网络定义：
 *   input  [1,3,S,S] float32，RGB，[0,1]；output [1,3,S,S] float32，RGB，[0,1]
 * S 从模型读出（16 的倍数），大图按 S 分块并在端上拼接。
 *
 * attach 是懒加载：扫描引擎创建后按需挂上 / 替换模型，重复调用会先释放旧模型。
 * 成功返回 1；路径为空、模型损坏或当前构建未链接 ONNX Runtime 时返回 0 并填 *error。
 */
int vlcore_scan_attach_moire(vlcore_scan_engine_t *engine, const char *onnx_path, char **error);
int vlcore_scan_moire_attached(const vlcore_scan_engine_t *engine);
/* 模型固定输入边长；未挂模型返回 0。 */
int vlcore_scan_moire_input_size(const vlcore_scan_engine_t *engine);
/* 本次构建是否带去摩尔纹 ONNX 引擎。 */
int vlcore_scan_moire_built(void);
/* 去除摩尔纹：输出与输入同尺寸，所有权同 unwarp（vlcore_free_image 释放）。 */
int vlcore_scan_remove_moire(vlcore_scan_engine_t *engine, const uint8_t *rgb, int width, int height,
                             vlcore_cancel_fn canceled, void *user,
                             uint8_t **out_rgb, int *out_width, int *out_height, char **error);

int vlcore_scan_engine_built(void);

/* ---- 第三阶段：纯文本翻译（Hy-MT 系列 GGUF）----
 *
 * 翻译模型与识别引擎分开创建：它只吃文本、不吃图，因此不需要版面模型；
 * 端上按「识别 ↔ 翻译」互斥装载，避免两套权重同时驻留。
 *
 * 约定：
 *   · n_ctx<=0 用默认（4096）；n_threads<=0 用默认（4）；
 *   · target_language 用英文名（Chinese / Persian / Arabic …），与 Hy-MT 官方提示词一致；
 *   · 返回 malloc 的 UTF-8 译文，用 vlcore_free_string 释放；失败返回 NULL 并填 *error。
 */
typedef struct vlcore_translate_engine vlcore_translate_engine_t;

vlcore_translate_engine_t *vlcore_translate_create(const char *model_gguf_path,
                                                   int n_ctx, int n_threads, char **error);
void vlcore_translate_destroy(vlcore_translate_engine_t *engine);

/* 翻译一段文本。计量出参（prompt_tokens / prompt_seconds / generated_tokens / seconds）
 * 都可传 NULL；seconds 只含生成阶段，不含模型加载与提示词求值。 */
char *vlcore_translate_text(vlcore_translate_engine_t *engine, const char *text,
                            const char *target_language, int max_tokens,
                            int *prompt_tokens, double *prompt_seconds, int *generated_tokens,
                            double *seconds, char **error);

/* 该引擎是否编译进本次构建。 */
int vlcore_translate_engine_built(void);

/* ---- 传统 OCR 线（PP-StructureV3）----
 *
 * 与 VL 线并列的第二条识别路线，两条线**互斥驻留**（端上同一时刻只装一条）。
 * 参数结构体字段与 PP-StructureV3 `pipeline.predict(...)` 的同名参数一一对应：
 *   layout_merge_mode   0=large 1=small 2=union
 *   det_limit_type      0=min 1=max
 * 文本检测 / 文本识别是必需项；版面区域检测 / 印章文本检测可传 NULL 表示不加载。
 * 表格 / 公式 / 图表三个子产线的解码器尚未实装，开关打开时只记日志并跳过。
 */
typedef struct vlcore_ocr_engine vlcore_ocr_engine_t;

typedef struct vlcore_ocr_options {
    int use_layout_detection;    /* 0/1：是否先跑版面区域检测 */
    float layout_threshold;      /* layout_threshold，默认 0.35 */
    int layout_merge_mode;       /* 0=large 1=small 2=union */
    float layout_unclip_ratio;   /* layout_unclip_ratio，默认 1.0 */
    int layout_nms;              /* layout_nms，默认 1 */
    int det_limit_side_len;      /* text_det_limit_side_len，默认 736 */
    int det_limit_type;          /* 0=min 1=max */
    float det_thresh;            /* text_det_thresh，默认 0.3 */
    float det_box_thresh;        /* text_det_box_thresh，默认 0.6 */
    float det_unclip_ratio;      /* text_det_unclip_ratio，默认 1.5 */
    int det_use_dilation;        /* text_det_use_dilation，默认 0 */
    int rec_batch_size;          /* text_rec_batch_size，默认 6（端上逐行串行，仅记录） */
    float rec_score_thresh;      /* text_rec_score_thresh，默认 0.0 */
    int use_table_recognition;   /* 表格结构识别（未实装） */
    int use_formula_recognition; /* 公式识别（未实装） */
    int use_seal_recognition;    /* 印章文本检测（需要 seal_det_onnx） */
    int use_chart_recognition;   /* 图表解析（未实装） */
} vlcore_ocr_options;

/* options 传 NULL 用默认值。det_onnx / rec_onnx / rec_dict 必填（空串报可读错误）。 */
vlcore_ocr_engine_t *vlcore_ocr_create(const char *layout_onnx,
                                       const char *det_onnx,
                                       const char *rec_onnx,
                                       const char *rec_dict,
                                       const char *seal_det_onnx,
                                       const vlcore_ocr_options *options,
                                       char **error);
void vlcore_ocr_destroy(vlcore_ocr_engine_t *engine);

/* 整页识别。返回 JSON 与 vlcore_run 同构（markdown / blocks / geometry / seconds），
 * 端上可以直接复用 VL 线的解析器。out_* 三个出参可传 NULL。 */
char *vlcore_ocr_run(vlcore_ocr_engine_t *engine, const uint8_t *rgb, int width, int height,
                     vlcore_progress_fn progress, void *user,
                     uint8_t **out_rgb, int *out_width, int *out_height, char **error);

int vlcore_ocr_engine_built(void);
int vlcore_ocr_text_det_built(void);
int vlcore_ocr_text_rec_built(void);

void vlcore_free_string(char *text);

#ifdef __cplusplus
}  /* extern "C" */
#endif

#endif /* VLCORE_C_H */
