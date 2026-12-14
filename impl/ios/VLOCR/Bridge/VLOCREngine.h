//
//  VLOCREngine.h
//  iOS 侧唯一的推理门面：内部调用 impl/shard 的 C 接口（vlcore_c.h）。
//
//  版面分析、几何归一化、提示词、阅读顺序、Markdown 合并全部在共享核心里实现，
//  这里只负责两件平台相关的事：
//    1. CGImage → 紧排 RGB 字节（核心只认 RGB 缓冲）；
//    2. 远程识别回调（OpenAI 兼容 /v1/chat/completions）的 HTTP 实现。
//

#import <Foundation/Foundation.h>
#import <CoreGraphics/CoreGraphics.h>
#import <UIKit/UIKit.h>

NS_ASSUME_NONNULL_BEGIN

typedef void (^VLOCREngineProgress)(NSInteger done, NSInteger total);

@interface VLOCREngine : NSObject

/// 版面引擎（ONNX Runtime）是否被编译进本次构建。
+ (BOOL)layoutEngineAvailable NS_SWIFT_NAME(layoutEngineAvailable());
/// 方向分类引擎（ONNX Runtime）是否被编译进本次构建。
+ (BOOL)orientationEngineAvailable NS_SWIFT_NAME(orientationEngineAvailable());
/// 本地 VLM（llama.cpp + libmtmd）是否被编译进本次构建。
+ (BOOL)localVlmAvailable NS_SWIFT_NAME(localVlmAvailable());
/// 扫描前置引擎（docaligner / UVDoc / DocRes）是否被编译进本次构建。
+ (BOOL)scanEngineAvailable NS_SWIFT_NAME(scanEngineAvailable());
/// 查询设备向 Core ML 提供的 GPU / Neural Engine，不加载模型。
+ (BOOL)coreMLAccelerationAvailable NS_SWIFT_NAME(coreMLAccelerationAvailable());

/// 标签的区域类型（text / heading / caption / table / image …），由共享核心给出。
+ (NSString *)regionTypeForLabel:(NSString *)label NS_SWIFT_NAME(regionType(forLabel:));

/// 预设信息由共享核心提供，避免两端各写一份。
+ (NSString *)presetName NS_SWIFT_NAME(presetName());
+ (NSString *)presetVersion NS_SWIFT_NAME(presetVersion());
+ (NSString *)pipelineVersion NS_SWIFT_NAME(pipelineVersion());
+ (NSInteger)maxNewTokens NS_SWIFT_NAME(maxNewTokens());

/// layoutPath 必填；orientationPath 为可选的文档方向分类模型（PP-LCNet_x1_0_doc_ori）；
/// vlmPath / mmprojPath 传 nil 表示只做版面（配合远程服务）。
- (nullable instancetype)initWithLayoutPath:(NSString *)layoutPath
                            orientationPath:(nullable NSString *)orientationPath
                                    vlmPath:(nullable NSString *)vlmPath
                                 mmprojPath:(nullable NSString *)mmprojPath
                                       error:(NSError **)error
    NS_SWIFT_NAME(init(layoutPath:orientationPath:vlmPath:mmprojPath:));

/// 阶段二四种识别方案共用的创建入口。
///
/// - `layoutPath` 可为 nil：dots / surya / nuqta 允许不配版面模型；
/// - `vlmFamily`：0 PaddleOCR-VL / 1 dots.ocr / 2 surya-2.5 / 3 Nuqta；
/// - `skipLayout`：即使配了版面模型也不跑，整页一次生成；
/// - `maxNewTokens`：单次生成上限（整页模式需要比逐块大得多）。
- (nullable instancetype)initWithLayoutPath:(nullable NSString *)layoutPath
                            orientationPath:(nullable NSString *)orientationPath
                                    vlmPath:(nullable NSString *)vlmPath
                                 mmprojPath:(nullable NSString *)mmprojPath
                                  vlmFamily:(NSInteger)vlmFamily
                              maxNewTokens:(NSInteger)maxNewTokens
                                 skipLayout:(BOOL)skipLayout
                                       error:(NSError **)error
    NS_SWIFT_NAME(init(layoutPath:orientationPath:vlmPath:mmprojPath:vlmFamily:maxNewTokens:skipLayout:));

/// 注册远程识别服务（baseURL 需包含 /v1）。
- (BOOL)useRemoteServiceWithBaseURL:(NSURL *)baseURL
                              model:(NSString *)modelName
                              error:(NSError **)error
    NS_SWIFT_NAME(useRemoteService(baseURL:model:));

/// 识别扫描页（不重新判方向或裁纸张），返回共享核心的 JSON。
///
/// displayImage 出参回传**实际用于识别**的归一化页面（几何归一化会改变尺寸）：
/// 版面块 bbox 是这张图的坐标系，UI 必须拿它当叠加底图，否则框会整体错位。
/// 没有做几何变换时它就是传入的图（同一尺寸）。
- (nullable NSString *)runJSONOnImage:(CGImageRef)image
                             progress:(nullable VLOCREngineProgress)progress
                      displayImageOut:(UIImage *_Nullable *_Nullable)displayImage
                                error:(NSError **)error
    NS_SWIFT_NAME(runJSON(_:progress:displayImageOut:));

@end

/// 扫描前置引擎：文档边缘检测 / 曲面展平 / 图像增强。
/// 与识别引擎分开创建，几何三件套用完即可释放，不必和常驻的版面 / VLM 绑在一起。
@interface VLOCRScanEngine : NSObject

@property (nonatomic, readonly) BOOL docresUsesCoreML;

/// `frameScheme`：文档边缘检测方案，0 = docaligner-lcnet100，1 = M-LSD（tiny/large、fp16/fp32 共用）。
/// 刻意用 NSInteger 而不是 NS_ENUM：与 C 门面 `vlcore_scan_options.frame_scheme` 同口径，
/// Swift 侧直接传 Int 即可，不必依赖枚举导入后的 case 名。
- (nullable instancetype)initWithFrameModelPath:(nullable NSString *)frameModelPath
                                    frameScheme:(NSInteger)frameScheme
                                orientationPath:(nullable NSString *)orientationPath
                                     uvdocPath:(nullable NSString *)uvdocPath
                                    docresPath:(nullable NSString *)docresPath
                                         error:(NSError **)error
    NS_SWIFT_NAME(init(frameModelPath:frameScheme:orientationPath:uvdocPath:docresPath:));

/// 带 DocRes 加载选项：线程数与是否挂 CoreML EP。
- (nullable instancetype)initWithFrameModelPath:(nullable NSString *)frameModelPath
                                    frameScheme:(NSInteger)frameScheme
                                orientationPath:(nullable NSString *)orientationPath
                                     uvdocPath:(nullable NSString *)uvdocPath
                                    docresPath:(nullable NSString *)docresPath
                               docresThreads:(NSInteger)docresThreads
                              docresUseCoreML:(BOOL)docresUseCoreML
                                         error:(NSError **)error
    NS_SWIFT_NAME(init(frameModelPath:frameScheme:orientationPath:uvdocPath:docresPath:docresThreads:docresUseCoreML:));

/// 传统 OpenCV LSD 兜底（无模型、无状态）：本次构建是否可用。
+ (BOOL)lsdAvailable NS_SWIFT_NAME(lsdAvailable());

/// 传统 OpenCV LSD 兜底检测：返回归一化四角，顺序 tl/tr/br/bl；失败返回 nil。
+ (nullable NSArray<NSValue *> *)detectCornersWithLSDOnImage:(CGImageRef)image
                                                       error:(NSError **)error
    NS_SWIFT_NAME(detectCornersWithLSD(_:));

/// 方向分类：返回逆时针角度 0/90/180/270；失败返回 -1。
- (NSInteger)orientAngleOnImage:(CGImageRef)image;

/// 四角检测：返回归一化 UI 坐标（左上原点）的 4 个 NSValue(CGPoint)，顺序 tl/tr/br/bl。
- (nullable NSArray<NSValue *> *)detectCornersOnImage:(CGImageRef)image
                                                error:(NSError **)error
    NS_SWIFT_NAME(detectCorners(_:));

/// 曲面展平。
- (nullable UIImage *)unwarpImage:(CGImageRef)image error:(NSError **)error
    NS_SWIFT_NAME(unwarp(_:));

/// 图像增强：task = "appearance" / "deshadowing" / "deblurring"。
- (nullable UIImage *)enhanceImage:(CGImageRef)image
                              task:(NSString *)task
                         cancelled:(BOOL (^)(void))cancelled
                             error:(NSError **)error
    NS_SWIFT_NAME(enhance(_:task:cancelled:));

/// 图像增强分块与内存阈值：tile<=0 自动；memoryMB<=0 默认。须在 enhance 前调用。
- (void)configureDocResTile:(NSInteger)tile
                       halo:(NSInteger)halo
                   memoryMB:(NSInteger)memoryMB
    NS_SWIFT_NAME(configureDocRes(tile:halo:memoryMB:));

/// 去摩尔纹（Moire-Zero · MZNet，ONNX）是否被编译进本次构建。
+ (BOOL)moireEngineAvailable NS_SWIFT_NAME(moireEngineAvailable());

/// 懒挂 / 替换去摩尔纹 ONNX 模型（与方向 / 展平共用同一个扫描引擎）。
- (BOOL)attachMoireModelPath:(NSString *)path
                       error:(NSError **)error
    NS_SWIFT_NAME(attachMoireModelPath(_:));

/// 去摩尔纹模型固定输入边长；未挂模型返回 0。
@property (nonatomic, readonly) NSInteger moireInputSize;

/// 去除摩尔纹；输出与输入同尺寸。`cancelled` 在分块之间检查。
- (nullable UIImage *)removeMoireImage:(CGImageRef)image
                             cancelled:(BOOL (^)(void))cancelled
                                 error:(NSError **)error
    NS_SWIFT_NAME(removeMoire(_:cancelled:));

@end

// MARK: - 传统 OCR 线（PP-StructureV3）

/// 传统 OCR 线的运行参数。字段与 `vlcore_ocr_options` / PP-StructureV3 的同名参数一一对应，
/// 默认值与 Swift 侧 `OcrPreset` 的默认值保持一致（两处改动必须同步）。
@interface VLOCROcrOptions : NSObject

@property (nonatomic) BOOL useLayoutDetection;
@property (nonatomic) float layoutThreshold;
/// 0=大框优先 1=小框优先 2=取并集。
@property (nonatomic) NSInteger layoutMergeMode;
@property (nonatomic) float layoutUnclipRatio;
@property (nonatomic) BOOL layoutNMS;
@property (nonatomic) NSInteger detLimitSideLen;
/// 0=短边不小于 1=长边不大于。
@property (nonatomic) NSInteger detLimitType;
@property (nonatomic) float detThresh;
@property (nonatomic) float detBoxThresh;
@property (nonatomic) float detUnclipRatio;
@property (nonatomic) BOOL detUseDilation;
@property (nonatomic) NSInteger recBatchSize;
@property (nonatomic) float recScoreThresh;
@property (nonatomic) BOOL useTableRecognition;
@property (nonatomic) BOOL useFormulaRecognition;
@property (nonatomic) BOOL useSealRecognition;
@property (nonatomic) BOOL useChartRecognition;

@end

/// 传统 OCR 线引擎：与 `VLOCREngine` 并列的第二条识别路线。
///
/// 两者**互斥驻留**（同一时刻只创建一套），由 `ModelStageDirector` 保证；
/// 返回的 JSON 与 VL 线同构，端上复用同一个解析器。
@interface VLOCROcrEngine : NSObject

/// 文本检测 / 文本识别引擎是否被编译进本次构建（ONNX Runtime 是否链接）。
+ (BOOL)ocrEngineAvailable NS_SWIFT_NAME(ocrEngineAvailable());

/// detPath / recPath / recDictPath 必填；layoutPath / sealPath 传 nil 表示不加载该能力。
- (nullable instancetype)initWithLayoutPath:(nullable NSString *)layoutPath
                                    detPath:(NSString *)detPath
                                    recPath:(NSString *)recPath
                                recDictPath:(NSString *)recDictPath
                                   sealPath:(nullable NSString *)sealPath
                                    options:(nullable VLOCROcrOptions *)options
                                      error:(NSError **)error
    NS_SWIFT_NAME(init(layoutPath:detPath:recPath:recDictPath:sealPath:options:));

- (nullable NSString *)runJSONOnImage:(CGImageRef)image
                            progress:(nullable VLOCREngineProgress)progress
                     displayImageOut:(UIImage *_Nullable *_Nullable)displayImage
                               error:(NSError **)error
    NS_SWIFT_NAME(runJSON(_:progress:displayImageOut:));

@end

/// 第三阶段：纯文本翻译（Hy-MT 系列 GGUF）。
///
/// 与识别引擎分开创建：翻译模型只吃文本、不吃图，装载策略由 `TranslationHost` 控制
/// （识别任务与翻译任务互斥，同一时刻只驻留一套权重）。
@interface VLOCRTranslateEngine : NSObject

/// 本次构建是否链接了 llama.cpp（区分「没选模型」与「没链接库」）。
+ (BOOL)translateEngineAvailable NS_SWIFT_NAME(translateEngineAvailable());

- (nullable instancetype)initWithModelPath:(NSString *)modelPath
                               contextSize:(NSInteger)contextSize
                                   threads:(NSInteger)threads
                                     error:(NSError **)error
    NS_SWIFT_NAME(init(modelPath:contextSize:threads:));

/// 翻译一段文本。target 用英文语言名（Chinese / Persian / Arabic …），与 Hy-MT 提示词一致。
/// metrics 出参：提示词 token 数、提示词耗时、生成 token 数、生成耗时（秒）。
- (nullable NSString *)translateText:(NSString *)text
                              target:(NSString *)target
                           maxTokens:(NSInteger)maxTokens
                             metrics:(nullable void (^)(NSInteger promptTokens,
                                                        double promptSeconds,
                                                        NSInteger generatedTokens,
                                                        double seconds))metrics
                               error:(NSError **)error
    NS_SWIFT_NAME(translate(_:target:maxTokens:metrics:));

@end

NS_ASSUME_NONNULL_END
