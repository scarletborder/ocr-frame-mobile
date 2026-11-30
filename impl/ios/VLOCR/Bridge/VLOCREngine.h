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

/// 注册远程识别服务（baseURL 需包含 /v1）。
- (BOOL)useRemoteServiceWithBaseURL:(NSURL *)baseURL
                              model:(NSString *)modelName
                              error:(NSError **)error
    NS_SWIFT_NAME(useRemoteService(baseURL:model:));

/// 整页识别，返回共享核心的 JSON：{"markdown":…,"blocks":[…],"geometry":…,"seconds":…}。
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

NS_ASSUME_NONNULL_END
