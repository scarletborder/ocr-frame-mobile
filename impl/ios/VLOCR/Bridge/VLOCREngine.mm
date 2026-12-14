//
//  VLOCREngine.mm
//  iOS 平台胶水层。所有 VL 线规则都在 impl/shard 的 C++ 核心里，这里只有：
//    · CGImage → RGB（含大图降采样护栏）
//    · 归一化页面（核心回传）→ UIImage
//    · 远程识别回调的同步 HTTP 实现
//

#import "VLOCREngine.h"

#import <CoreML/CoreML.h>
#import <CoreML/MLGPUComputeDevice.h>
#import <CoreML/MLNeuralEngineComputeDevice.h>
#import <TargetConditionals.h>
#import <UIKit/UIKit.h>

#include <algorithm>
#include <cmath>
#include <cstdlib>
#include <cstring>
#include <string>
#include <vector>

#include "vlcore/vlcore_c.h"

/// 单页超过这个像素数先降采样：24MP 照片的 RGBA+RGB 双缓冲会吃掉 170MB。
static const long long kMaxPagePixels = 12'000'000;

static NSError *VLOCRError(NSString *message) {
    return [NSError errorWithDomain:@"VLOCREngine"
                               code:1
                           userInfo:@{NSLocalizedDescriptionKey: message ?: @"识别失败"}];
}

/// 「文件名（大小）」——装模型失败时拼在错误里。
///
/// ORT 的原文形如 `Load model from …/det_mobile.onnx failed:Protobuf parsing failed`，
/// 既不说多大也不说该怎么查；带上字节数就能一眼看出是不是拷了半截 / 0 字节。
static NSString *VLOCRFileBrief(NSString *path) {
    if (path.length == 0) return @"未选择";
    NSDictionary *attributes = [[NSFileManager defaultManager] attributesOfItemAtPath:path error:nil];
    NSNumber *size = attributes[NSFileSize];
    if (size == nil) {
        return [NSString stringWithFormat:@"%@（读不到）", path.lastPathComponent];
    }
    return [NSString stringWithFormat:@"%@（%.1f MB）", path.lastPathComponent,
                                      size.doubleValue / (1024.0 * 1024.0)];
}

/// 接管 C 侧 malloc 的字符串并释放。
///
/// 永不返回 nil：C 侧理论上保证合法 UTF-8，但 `nullable NSString *` + `NSError **` 在 Swift 里
/// 会被导入成 `throws -> String`（非可选），返回 nil 且不置 error 会直接 trap。
/// 万一遇到非法字节，退化到按字节解码，宁可损失字符也不能让调用方崩。
static NSString *VLOCRTakeString(char *text) {
    if (text == nullptr) return nil;
    NSString *value = [NSString stringWithUTF8String:text];
    if (value == nil) {
        const size_t length = strlen(text);
        value = [[NSString alloc] initWithBytes:text length:length encoding:NSUTF8StringEncoding];
        if (value == nil) {
            value = [[NSString alloc] initWithBytes:text length:length encoding:NSISOLatin1StringEncoding];
        }
        if (value == nil) value = @"";
    }
    vlcore_free_string(text);
    return value;
}

static void VLOCRSetError(NSError **error, char *message, NSString *fallback) {
    NSString *text = message != nullptr ? VLOCRTakeString(message) : fallback;
    if (error != nullptr) *error = VLOCRError(text);
}

static void VLOCRProgressTrampoline(int done, int total, void *user) {
    VLOCREngineProgress block = (__bridge VLOCREngineProgress)user;
    if (block != nil) block(done, total);
}

/// CGImage 解码后的紧排 RGB，内存由 malloc 持有（可直接交给 UIImage 当后备存储，避免二次拷贝）。
struct VLOCRRgb {
    uint8_t *data{nullptr};
    int width{0};
    int height{0};

    size_t size() const { return static_cast<size_t>(width) * static_cast<size_t>(height) * 3; }

    void release() {
        if (data != nullptr) {
            std::free(data);
            data = nullptr;
        }
        width = 0;
        height = 0;
    }

    ~VLOCRRgb() { release(); }
};

static BOOL VLOCRRGBFromCGImage(CGImageRef image, VLOCRRgb *out) {
    if (image == NULL || out == nullptr) return NO;

    size_t width = CGImageGetWidth(image);
    size_t height = CGImageGetHeight(image);
    if (width == 0 || height == 0) return NO;

    const long long total = static_cast<long long>(width) * static_cast<long long>(height);
    if (total > kMaxPagePixels) {
        const double factor = std::sqrt(static_cast<double>(kMaxPagePixels) / static_cast<double>(total));
        width = std::max<size_t>(1, static_cast<size_t>(std::llround(width * factor)));
        height = std::max<size_t>(1, static_cast<size_t>(std::llround(height * factor)));
    }

    CGColorSpaceRef space = CGColorSpaceCreateDeviceRGB();
    CGContextRef context = CGBitmapContextCreate(NULL, width, height, 8, width * 4, space,
                                                 kCGImageAlphaPremultipliedLast | kCGBitmapByteOrder32Big);
    CGColorSpaceRelease(space);
    if (context == NULL) return NO;

    CGContextSetRGBFillColor(context, 1.0, 1.0, 1.0, 1.0);
    CGContextFillRect(context, CGRectMake(0, 0, width, height));
    CGContextSetInterpolationQuality(context, kCGInterpolationHigh);
    CGContextDrawImage(context, CGRectMake(0, 0, width, height), image);

    const uint8_t *rgba = static_cast<const uint8_t *>(CGBitmapContextGetData(context));
    if (rgba == nullptr) {
        CGContextRelease(context);
        return NO;
    }

    auto *rgb = static_cast<uint8_t *>(std::malloc(width * height * 3));
    if (rgb == nullptr) {
        CGContextRelease(context);
        return NO;
    }
    for (size_t i = 0, count = width * height; i < count; i++) {
        rgb[i * 3 + 0] = rgba[i * 4 + 0];
        rgb[i * 3 + 1] = rgba[i * 4 + 1];
        rgb[i * 3 + 2] = rgba[i * 4 + 2];
    }
    CGContextRelease(context);

    out->release();
    out->data = rgb;
    out->width = static_cast<int>(width);
    out->height = static_cast<int>(height);
    return YES;
}

/// 远程服务的连接参数（由引擎持有，指针生命周期与 C 引擎一致）。
@interface VLOCRRemoteConfig : NSObject
@property (nonatomic, copy) NSURL *baseURL;
@property (nonatomic, copy) NSString *modelName;
@end

@implementation VLOCRRemoteConfig
@end

static UIImage *VLOCRImageFromRGB(const uint8_t *rgb, int width, int height) {
    if (rgb == nullptr || width <= 0 || height <= 0) return nil;
    CGColorSpaceRef space = CGColorSpaceCreateDeviceRGB();
    CGDataProviderRef provider = CGDataProviderCreateWithData(NULL, rgb,
                                                              static_cast<size_t>(width) * height * 3, NULL);
    if (provider == NULL) {
        CGColorSpaceRelease(space);
        return nil;
    }
    CGImageRef image = CGImageCreate(width, height, 8, 24, static_cast<size_t>(width) * 3, space,
                                     kCGBitmapByteOrderDefault, provider, NULL, false,
                                     kCGRenderingIntentDefault);
    CGDataProviderRelease(provider);
    CGColorSpaceRelease(space);
    if (image == NULL) return nil;
    UIImage *result = [UIImage imageWithCGImage:image];
    CGImageRelease(image);
    return result;
}

/// CGDataProvider 释放回调：底层缓冲来自 vlcore 的 malloc（vlcore_free_image 就是 free）。
static void VLOCRReleaseRGB(void *info, const void *data, size_t size) {
    (void)info;
    (void)size;
    vlcore_free_image(const_cast<uint8_t *>(static_cast<const uint8_t *>(data)));
}

/// 把**所有权**交给 UIImage：不拷贝，UIImage 释放时自动 free。
static UIImage *VLOCRImageTakingOwnership(uint8_t *rgb, int width, int height) {
    if (rgb == nullptr || width <= 0 || height <= 0) {
        if (rgb != nullptr) vlcore_free_image(rgb);
        return nil;
    }
    CGColorSpaceRef space = CGColorSpaceCreateDeviceRGB();
    CGDataProviderRef provider = CGDataProviderCreateWithData(NULL, rgb,
                                                              static_cast<size_t>(width) * height * 3,
                                                              VLOCRReleaseRGB);
    if (provider == NULL) {
        vlcore_free_image(rgb);
        CGColorSpaceRelease(space);
        return nil;
    }
    CGImageRef image = CGImageCreate(width, height, 8, 24, static_cast<size_t>(width) * 3, space,
                                     kCGBitmapByteOrderDefault, provider, NULL, false,
                                     kCGRenderingIntentDefault);
    CGDataProviderRelease(provider);
    CGColorSpaceRelease(space);
    if (image == NULL) return nil;   // provider 已被释放，buffer 也已随之 free
    UIImage *result = [UIImage imageWithCGImage:image];
    CGImageRelease(image);
    return result;
}

/// 共享核心在需要逐块识别时回调到这里（同步阻塞，跑在后台线程）。
static char *VLOCRRemoteCallback(const uint8_t *rgb, int width, int height,
                                 const char *prompt, void *user, char **error) {
    VLOCRRemoteConfig *config = (__bridge VLOCRRemoteConfig *)user;
    @autoreleasepool {
        if (config == nil || config.baseURL == nil) {
            if (error != nullptr) *error = strdup("未配置远程识别服务地址。");
            return nullptr;
        }

        UIImage *image = VLOCRImageFromRGB(rgb, width, height);
        NSData *jpeg = image != nil ? UIImageJPEGRepresentation(image, 0.95) : nil;
        if (jpeg == nil) {
            if (error != nullptr) *error = strdup("图像编码失败。");
            return nullptr;
        }

        NSString *promptText = prompt != nullptr ? [NSString stringWithUTF8String:prompt] : @"OCR:";
        NSString *dataURL = [@"data:image/jpeg;base64,"
            stringByAppendingString:[jpeg base64EncodedStringWithOptions:0]];
        NSDictionary *imagePart = @{@"type": @"image_url", @"image_url": @{@"url": dataURL}};
        NSDictionary *textPart = @{@"type": @"text", @"text": promptText ?: @"OCR:"};
        NSDictionary *message = @{@"role": @"user", @"content": @[imagePart, textPart]};
        NSDictionary *body = @{
            @"model": config.modelName ?: @"PaddleOCR-VL",
            @"temperature": @0,
            @"max_tokens": @(vlcore_max_new_tokens()),
            @"messages": @[message],
        };

        NSError *encodeError = nil;
        NSData *payload = [NSJSONSerialization dataWithJSONObject:body options:0 error:&encodeError];
        if (payload == nil) {
            if (error != nullptr) *error = strdup(encodeError.localizedDescription.UTF8String ?: "请求体编码失败。");
            return nullptr;
        }

        NSURL *endpoint = [config.baseURL URLByAppendingPathComponent:@"chat/completions"];
        NSMutableURLRequest *request = [NSMutableURLRequest requestWithURL:endpoint];
        request.HTTPMethod = @"POST";
        request.timeoutInterval = 300;
        [request setValue:@"application/json" forHTTPHeaderField:@"Content-Type"];
        request.HTTPBody = payload;

        dispatch_semaphore_t semaphore = dispatch_semaphore_create(0);
        __block NSData *responseData = nil;
        __block NSError *responseError = nil;
        [[[NSURLSession sharedSession] dataTaskWithRequest:request
                                        completionHandler:^(NSData *data, NSURLResponse *response, NSError *taskError) {
            responseData = data;
            responseError = taskError;
            dispatch_semaphore_signal(semaphore);
        }] resume];
        dispatch_semaphore_wait(semaphore, dispatch_time(DISPATCH_TIME_NOW, (int64_t)(300 * NSEC_PER_SEC)));

        if (responseError != nil || responseData == nil) {
            if (error != nullptr) {
                *error = strdup(responseError.localizedDescription.UTF8String ?: "远程服务无响应。");
            }
            return nullptr;
        }

        id root = [NSJSONSerialization JSONObjectWithData:responseData options:0 error:nil];
        id choices = [root isKindOfClass:[NSDictionary class]] ? [root objectForKey:@"choices"] : nil;
        id first = [choices isKindOfClass:[NSArray class]] && [choices count] > 0 ? [choices objectAtIndex:0] : nil;
        id messageDict = [first isKindOfClass:[NSDictionary class]] ? [first objectForKey:@"message"] : nil;
        id content = [messageDict isKindOfClass:[NSDictionary class]] ? [messageDict objectForKey:@"content"] : nil;
        if (![content isKindOfClass:[NSString class]]) {
            if (error != nullptr) *error = strdup("远程服务返回结构不符合 OpenAI 兼容格式。");
            return nullptr;
        }
        return strdup([(NSString *)content UTF8String]);
    }
}

@implementation VLOCREngine {
    vlcore_engine_t *_engine;
    VLOCRRemoteConfig *_remote;
}

+ (BOOL)layoutEngineAvailable {
    return vlcore_layout_engine_built() != 0;
}

+ (BOOL)orientationEngineAvailable {
    return vlcore_orientation_engine_built() != 0;
}

+ (BOOL)localVlmAvailable {
    return vlcore_vlm_engine_built() != 0;
}

+ (BOOL)coreMLAccelerationAvailable {
#if TARGET_OS_SIMULATOR
    return NO;
#else
    for (id device in MLModel.availableComputeDevices) {
        if ([device isKindOfClass:MLNeuralEngineComputeDevice.class] ||
            [device isKindOfClass:MLGPUComputeDevice.class]) return YES;
    }
    return NO;
#endif
}

+ (BOOL)scanEngineAvailable {
    return vlcore_scan_engine_built() != 0;
}

+ (NSString *)regionTypeForLabel:(NSString *)label {
    char *text = vlcore_region_type(label.UTF8String ?: "");
    return VLOCRTakeString(text) ?: @"text";
}

+ (NSString *)presetName {
    return [NSString stringWithUTF8String:vlcore_preset_name()];
}

+ (NSString *)presetVersion {
    return [NSString stringWithUTF8String:vlcore_preset_version()];
}

+ (NSString *)pipelineVersion {
    return [NSString stringWithUTF8String:vlcore_pipeline_version()];
}

+ (NSInteger)maxNewTokens {
    return vlcore_max_new_tokens();
}

- (instancetype)initWithLayoutPath:(NSString *)layoutPath
                   orientationPath:(NSString *)orientationPath
                           vlmPath:(NSString *)vlmPath
                        mmprojPath:(NSString *)mmprojPath
                              error:(NSError **)error {
    // 旧入口 = PaddleOCR-VL 默认档（family 0 / 默认生成上限 / 不跳版面）。
    return [self initWithLayoutPath:layoutPath
                    orientationPath:orientationPath
                            vlmPath:vlmPath
                         mmprojPath:mmprojPath
                          vlmFamily:0
                      maxNewTokens:0
                         skipLayout:NO
                               error:error];
}

- (instancetype)initWithLayoutPath:(NSString *)layoutPath
                   orientationPath:(NSString *)orientationPath
                           vlmPath:(NSString *)vlmPath
                        mmprojPath:(NSString *)mmprojPath
                         vlmFamily:(NSInteger)vlmFamily
                     maxNewTokens:(NSInteger)maxNewTokens
                        skipLayout:(BOOL)skipLayout
                              error:(NSError **)error {
    self = [super init];
    if (self == nil) return nil;

    NSString *familyName;
    switch (vlmFamily) {
        case 1: familyName = @"dots ocr"; break;
        case 2: familyName = @"surya ocr"; break;
        case 3: familyName = @"nuqta"; break;
        default: familyName = @"Paddle VL"; break;
    }
    // 整页模式要装下「整页视觉 token + 生成上限」，8k 上下文会被截断。
    const NSInteger context = MAX(8192, maxNewTokens + 4096);

    // 平台事件也进同一路日志：日志页里能看出「引擎是怎么建的、用了哪几个文件」。
    NSString *started = [NSString stringWithFormat:
        @"平台：创建引擎（方案 %@，版面 %@，VLM %@，投影器 %@，整页模式 %@，生成上限 %ld，n_ctx=%ld，threads=4）",
        familyName,
        layoutPath.lastPathComponent.length > 0 ? layoutPath.lastPathComponent : @"无",
        vlmPath.lastPathComponent.length > 0 ? vlmPath.lastPathComponent : @"无",
        mmprojPath.lastPathComponent.length > 0 ? mmprojPath.lastPathComponent : @"无",
        skipLayout ? @"是" : @"否",
        (long)maxNewTokens, (long)context];
    const char *startedUTF8 = started.UTF8String;
    if (startedUTF8 != nullptr) vlcore_log(1, startedUTF8);

    const NSTimeInterval created = [NSDate timeIntervalSinceReferenceDate];
    char *message = nullptr;
    _engine = vlcore_create_model(
        layoutPath.length > 0 ? layoutPath.fileSystemRepresentation : nullptr,
        vlmPath.length > 0 ? vlmPath.fileSystemRepresentation : nullptr,
        mmprojPath.length > 0 ? mmprojPath.fileSystemRepresentation : nullptr,
        (int)vlmFamily, (int)maxNewTokens, skipLayout ? 1 : 0,
        (int)context, 4, &message);
    if (_engine == nullptr) {
        NSString *detail = message != nullptr ? VLOCRTakeString(message) : @"识别引擎初始化失败。";
        NSString *brief = [NSString stringWithFormat:@"版面 %@，OCR %@，投影器 %@",
                           VLOCRFileBrief(layoutPath), VLOCRFileBrief(vlmPath),
                           VLOCRFileBrief(mmprojPath)];
        if (error != nullptr) *error = VLOCRError([detail stringByAppendingFormat:@" [%@]", brief]);
        return nil;
    }

    NSString *ok = [NSString stringWithFormat:@"平台：引擎创建完成，用时 %.2f s",
                                              [NSDate timeIntervalSinceReferenceDate] - created];
    const char *okUTF8 = ok.UTF8String;
    if (okUTF8 != nullptr) vlcore_log(1, okUTF8);
    return self;
}

- (BOOL)useRemoteServiceWithBaseURL:(NSURL *)baseURL
                              model:(NSString *)modelName
                              error:(NSError **)error {
    if (_engine == nullptr) {
        if (error != nullptr) *error = VLOCRError(@"识别引擎未初始化。");
        return NO;
    }
    VLOCRRemoteConfig *config = [[VLOCRRemoteConfig alloc] init];
    config.baseURL = baseURL;
    config.modelName = modelName.length > 0 ? modelName : @"PaddleOCR-VL";
    _remote = config;
    vlcore_set_remote(_engine, VLOCRRemoteCallback, (__bridge void *)config);
    return YES;
}

- (NSString *)runJSONOnImage:(CGImageRef)image
                    progress:(VLOCREngineProgress)progress
             displayImageOut:(UIImage **)displayImage
                       error:(NSError **)error {
    if (displayImage != nullptr) *displayImage = nil;
    if (_engine == nullptr) {
        if (error != nullptr) *error = VLOCRError(@"识别引擎未初始化。");
        return nil;
    }

    const NSTimeInterval decodeStarted = [NSDate timeIntervalSinceReferenceDate];
    VLOCRRgb rgb;
    if (!VLOCRRGBFromCGImage(image, &rgb)) {
        if (error != nullptr) *error = VLOCRError(@"图片无法解码，请重新拍摄或选择。");
        return nil;
    }

    // 大图解码（最多 1200 万像素）本身就要时间，单独记一行，免得被算进「识别慢」。
    NSString *decoded = [NSString stringWithFormat:@"平台：图片解码 %dx%d，用时 %.2f s",
                                                   rgb.width, rgb.height,
                                                   [NSDate timeIntervalSinceReferenceDate] - decodeStarted];
    const char *decodedUTF8 = decoded.UTF8String;
    if (decodedUTF8 != nullptr) vlcore_log(1, decodedUTF8);

    char *message = nullptr;
    uint8_t *normalized = nullptr;
    int normalizedWidth = 0;
    int normalizedHeight = 0;
    char *json = vlcore_run_scan_ex(_engine, rgb.data, rgb.width, rgb.height,
                                    VLOCRProgressTrampoline, (__bridge void *)progress,
                                    &normalized, &normalizedWidth, &normalizedHeight, &message);

    if (displayImage != nullptr) {
        if (normalized != nullptr) {
            // 几何归一化产出新图：直接接管所有权（blocks 的 bbox 是它的坐标系）。
            *displayImage = VLOCRImageTakingOwnership(normalized, normalizedWidth, normalizedHeight);
        } else {
            // 没有做变换：核心用的就是这份 RGB，把它转成 UIImage 后**放弃本地所有权**，
            // 避免再拷一份 36MB（rgba 已释放，data 交给 UIImage）。
            *displayImage = VLOCRImageTakingOwnership(rgb.data, rgb.width, rgb.height);
            rgb.data = nullptr;
        }
    } else if (normalized != nullptr) {
        vlcore_free_image(normalized);
    }

    if (json == nullptr) {
        VLOCRSetError(error, message, @"识别失败。");
        return nil;
    }
    return VLOCRTakeString(json);
}

- (void)dealloc {
    if (_engine != nullptr) {
        vlcore_destroy(_engine);
        _engine = nullptr;
    }
}

@end

// MARK: - 扫描前置引擎

@implementation VLOCRScanEngine {
    vlcore_scan_engine_t *_engine;
}

- (BOOL)docresUsesCoreML {
    return vlcore_scan_docres_uses_coreml(_engine) != 0;
}

- (nullable instancetype)initWithFrameModelPath:(nullable NSString *)frameModelPath
                                    frameScheme:(NSInteger)frameScheme
                                orientationPath:(nullable NSString *)orientationPath
                                     uvdocPath:(nullable NSString *)uvdocPath
                                    docresPath:(nullable NSString *)docresPath
                                         error:(NSError **)error {
    return [self initWithFrameModelPath:frameModelPath
                            frameScheme:frameScheme
                        orientationPath:orientationPath
                             uvdocPath:uvdocPath
                            docresPath:docresPath
                       docresThreads:0
                      docresUseCoreML:NO
                                 error:error];
}

- (nullable instancetype)initWithFrameModelPath:(nullable NSString *)frameModelPath
                                    frameScheme:(NSInteger)frameScheme
                                orientationPath:(nullable NSString *)orientationPath
                                     uvdocPath:(nullable NSString *)uvdocPath
                                    docresPath:(nullable NSString *)docresPath
                               docresThreads:(NSInteger)docresThreads
                              docresUseCoreML:(BOOL)docresUseCoreML
                                         error:(NSError **)error {
    self = [super init];
    if (self) {
        char *message = nullptr;
        vlcore_scan_options options{};
        options.docres_threads = static_cast<int>(docresThreads);
        options.docres_use_coreml = docresUseCoreML ? 1 : 0;
        options.docres_tile = 0;
        options.docres_halo = 0;
        options.docres_memory_mb = 0;
        options.frame_scheme = frameScheme == 1 ? 1 : 0;  // 1 = M-LSD，其余按 docaligner
        _engine = vlcore_scan_create_with_options(frameModelPath.UTF8String,
                                                  orientationPath.UTF8String,
                                                  uvdocPath.UTF8String,
                                                  docresPath.UTF8String,
                                                  &options,
                                                  &message);
        if (_engine == nullptr) {
            VLOCRSetError(error, message, @"扫描引擎创建失败。");
            return nil;
        }
    }
    return self;
}

+ (BOOL)lsdAvailable {
    return vlcore_scan_lsd_built() != 0;
}

+ (nullable NSArray<NSValue *> *)detectCornersWithLSDOnImage:(CGImageRef)image
                                                       error:(NSError **)error {
    VLOCRRgb rgb;
    if (!VLOCRRGBFromCGImage(image, &rgb)) {
        if (error != nullptr) *error = VLOCRError(@"图片解码失败。");
        return nil;
    }
    float quad[8] = {0};
    char *message = nullptr;
    if (vlcore_scan_detect_lsd(rgb.data, rgb.width, rgb.height, quad, &message) == 0) {
        // 与其它接口一致：message 的所有权交给 VLOCRTakeString（它负责 free），别再手动释放。
        NSString *detail = VLOCRTakeString(message);
        if (error != nullptr) *error = VLOCRError(detail ?: @"传统 LSD 未找到边框。");
        return nil;
    }
    NSMutableArray<NSValue *> *points = [NSMutableArray arrayWithCapacity:4];
    for (int i = 0; i < 4; i++) {
        [points addObject:[NSValue valueWithCGPoint:CGPointMake(quad[i * 2], quad[i * 2 + 1])]];
    }
    return points;
}

- (NSInteger)orientAngleOnImage:(CGImageRef)image {
    if (_engine == nullptr) return -1;
    VLOCRRgb rgb;
    if (!VLOCRRGBFromCGImage(image, &rgb)) return -1;
    int degrees = 0;
    float confidence = 0.f;
    char *message = nullptr;
    if (vlcore_scan_orient(_engine, rgb.data, rgb.width, rgb.height, &degrees, &confidence, &message) == 0) {
        vlcore_log(2, message != nullptr ? message : "方向分类失败，保留当前图片。");
        vlcore_free_string(message);
        return -1;
    }
    if (degrees != 0 && !(confidence >= 0.6f)) {
        vlcore_log(1, "扫描：方向置信不足，保留当前方向。");
        return 0;
    }
    return degrees;
}

- (void)dealloc {
    if (_engine != nullptr) {
        vlcore_scan_destroy(_engine);
        _engine = nullptr;
    }
}

- (nullable NSArray<NSValue *> *)detectCornersOnImage:(CGImageRef)image
                                                error:(NSError **)error {
    if (_engine == nullptr) {
        if (error != nullptr) *error = VLOCRError(@"扫描引擎未初始化。");
        return nil;
    }
    VLOCRRgb rgb;
    if (!VLOCRRGBFromCGImage(image, &rgb)) {
        if (error != nullptr) *error = VLOCRError(@"图片解码失败。");
        return nil;
    }
    float quad[8] = {0};
    char *message = nullptr;
    if (vlcore_scan_detect(_engine, rgb.data, rgb.width, rgb.height, quad, &message) == 0) {
        VLOCRSetError(error, message, @"文档四角检测失败。");
        return nil;
    }
    NSMutableArray<NSValue *> *points = [NSMutableArray arrayWithCapacity:4];
    for (int i = 0; i < 4; i++) {
        [points addObject:[NSValue valueWithCGPoint:CGPointMake(quad[i * 2], quad[i * 2 + 1])]];
    }
    return points;
}

- (nullable UIImage *)unwarpImage:(CGImageRef)image error:(NSError **)error {
    if (_engine == nullptr) {
        if (error != nullptr) *error = VLOCRError(@"扫描引擎未初始化。");
        return nil;
    }
    VLOCRRgb rgb;
    if (!VLOCRRGBFromCGImage(image, &rgb)) {
        if (error != nullptr) *error = VLOCRError(@"图片解码失败。");
        return nil;
    }
    uint8_t *out = nullptr;
    int width = 0, height = 0;
    char *message = nullptr;
    if (vlcore_scan_unwarp(_engine, rgb.data, rgb.width, rgb.height, &out, &width, &height, &message) == 0) {
        VLOCRSetError(error, message, @"曲面展平失败。");
        return nil;
    }
    return VLOCRImageTakingOwnership(out, width, height);
}

- (nullable UIImage *)enhanceImage:(CGImageRef)image
                              task:(NSString *)task
                         cancelled:(BOOL (^)(void))cancelled
                             error:(NSError **)error {
    if (_engine == nullptr) {
        if (error != nullptr) *error = VLOCRError(@"扫描引擎未初始化。");
        return nil;
    }
    VLOCRRgb rgb;
    if (!VLOCRRGBFromCGImage(image, &rgb)) {
        if (error != nullptr) *error = VLOCRError(@"图片解码失败。");
        return nil;
    }
    uint8_t *out = nullptr;
    int width = 0, height = 0;
    char *message = nullptr;
    const auto checkCancelled = [](void *user) -> int {
        BOOL (^check)(void) = (__bridge BOOL (^)(void))user;
        return check() ? 1 : 0;
    };
    if (vlcore_scan_enhance_ex(_engine, rgb.data, rgb.width, rgb.height, task.UTF8String,
                               checkCancelled, (__bridge void *)cancelled,
                               &out, &width, &height, &message) == 0) {
        VLOCRSetError(error, message, @"图像增强失败。");
        return nil;
    }
    return VLOCRImageTakingOwnership(out, width, height);
}

- (void)configureDocResTile:(NSInteger)tile halo:(NSInteger)halo memoryMB:(NSInteger)memoryMB {
    if (_engine != nullptr) {
        vlcore_scan_set_docres_options(_engine, static_cast<int>(tile), static_cast<int>(halo),
                                       static_cast<int>(memoryMB));
    }
}

+ (BOOL)moireEngineAvailable {
    return vlcore_scan_moire_built() != 0;
}

- (BOOL)attachMoireModelPath:(NSString *)path error:(NSError **)error {
    if (_engine == nullptr) {
        if (error != nullptr) *error = VLOCRError(@"扫描引擎未初始化。");
        return NO;
    }
    char *message = nullptr;
    if (vlcore_scan_attach_moire(_engine, path.UTF8String, &message) == 0) {
        VLOCRSetError(error, message, @"去摩尔纹模型加载失败。");
        return NO;
    }
    vlcore_free_string(message);
    return YES;
}

- (NSInteger)moireInputSize {
    if (_engine == nullptr) return 0;
    return static_cast<NSInteger>(vlcore_scan_moire_input_size(_engine));
}

- (nullable UIImage *)removeMoireImage:(CGImageRef)image
                             cancelled:(BOOL (^)(void))cancelled
                                 error:(NSError **)error {
    if (_engine == nullptr) {
        if (error != nullptr) *error = VLOCRError(@"扫描引擎未初始化。");
        return nil;
    }
    VLOCRRgb rgb;
    if (!VLOCRRGBFromCGImage(image, &rgb)) {
        if (error != nullptr) *error = VLOCRError(@"图片解码失败。");
        return nil;
    }
    uint8_t *out = nullptr;
    int width = 0, height = 0;
    char *message = nullptr;
    const auto checkCancelled = [](void *user) -> int {
        BOOL (^check)(void) = (__bridge BOOL (^)(void))user;
        return check() ? 1 : 0;
    };
    if (vlcore_scan_remove_moire(_engine, rgb.data, rgb.width, rgb.height,
                                 checkCancelled, (__bridge void *)cancelled,
                                 &out, &width, &height, &message) == 0) {
        VLOCRSetError(error, message, @"去摩尔纹失败。");
        return nil;
    }
    return VLOCRImageTakingOwnership(out, width, height);
}

@end

// MARK: - 传统 OCR 线（PP-StructureV3）

@implementation VLOCROcrOptions

- (instancetype)init {
    self = [super init];
    if (self) {
        // 与 Swift 侧 OcrPreset 的默认值一致；改一处必须改另一处。
        _useLayoutDetection = YES;
        _layoutThreshold = 0.35f;
        _layoutMergeMode = 0;
        _layoutUnclipRatio = 1.0f;
        _layoutNMS = YES;
        _detLimitSideLen = 736;
        _detLimitType = 0;
        _detThresh = 0.3f;
        _detBoxThresh = 0.6f;
        _detUnclipRatio = 1.5f;
        _detUseDilation = NO;
        _recBatchSize = 6;
        _recScoreThresh = 0.0f;
        _useTableRecognition = NO;
        _useFormulaRecognition = NO;
        _useSealRecognition = NO;
        _useChartRecognition = NO;
    }
    return self;
}

@end

@implementation VLOCROcrEngine {
    vlcore_ocr_engine_t *_engine;
}

+ (BOOL)ocrEngineAvailable {
    return vlcore_ocr_engine_built() != 0;
}

- (nullable instancetype)initWithLayoutPath:(nullable NSString *)layoutPath
                                    detPath:(NSString *)detPath
                                    recPath:(NSString *)recPath
                                recDictPath:(NSString *)recDictPath
                                   sealPath:(nullable NSString *)sealPath
                                    options:(nullable VLOCROcrOptions *)options
                                      error:(NSError **)error {
    self = [super init];
    if (self == nil) return nil;

    VLOCROcrOptions *source = options != nil ? options : [[VLOCROcrOptions alloc] init];
    vlcore_ocr_options raw{};
    raw.use_layout_detection = source.useLayoutDetection ? 1 : 0;
    raw.layout_threshold = source.layoutThreshold;
    raw.layout_merge_mode = static_cast<int>(source.layoutMergeMode);
    raw.layout_unclip_ratio = source.layoutUnclipRatio;
    raw.layout_nms = source.layoutNMS ? 1 : 0;
    raw.det_limit_side_len = static_cast<int>(source.detLimitSideLen);
    raw.det_limit_type = static_cast<int>(source.detLimitType);
    raw.det_thresh = source.detThresh;
    raw.det_box_thresh = source.detBoxThresh;
    raw.det_unclip_ratio = source.detUnclipRatio;
    raw.det_use_dilation = source.detUseDilation ? 1 : 0;
    raw.rec_batch_size = static_cast<int>(source.recBatchSize);
    raw.rec_score_thresh = source.recScoreThresh;
    raw.use_table_recognition = source.useTableRecognition ? 1 : 0;
    raw.use_formula_recognition = source.useFormulaRecognition ? 1 : 0;
    raw.use_seal_recognition = source.useSealRecognition ? 1 : 0;
    raw.use_chart_recognition = source.useChartRecognition ? 1 : 0;

    NSString *started = [NSString stringWithFormat:
        @"平台：创建传统 OCR 引擎（版面 %@，检测 %@，识别 %@，字符表 %@，印章 %@）",
        layoutPath.lastPathComponent.length > 0 ? layoutPath.lastPathComponent : @"无",
        detPath.lastPathComponent.length > 0 ? detPath.lastPathComponent : @"无",
        recPath.lastPathComponent.length > 0 ? recPath.lastPathComponent : @"无",
        recDictPath.lastPathComponent.length > 0 ? recDictPath.lastPathComponent : @"无",
        sealPath.lastPathComponent.length > 0 ? sealPath.lastPathComponent : @"无"];
    const char *startedUTF8 = started.UTF8String;
    if (startedUTF8 != nullptr) vlcore_log(1, startedUTF8);

    const NSTimeInterval created = [NSDate timeIntervalSinceReferenceDate];
    char *message = nullptr;
    _engine = vlcore_ocr_create(layoutPath.length > 0 ? layoutPath.fileSystemRepresentation : nullptr,
                                detPath.fileSystemRepresentation,
                                recPath.fileSystemRepresentation,
                                recDictPath.fileSystemRepresentation,
                                sealPath.length > 0 ? sealPath.fileSystemRepresentation : nullptr,
                                &raw, &message);
    if (_engine == nullptr) {
        // 把每个文件的大小一并带上：ORT 只会说「Protobuf 解析失败」，
        // 有了大小才能立刻分辨「文件坏了」和「模型结构不被支持」。
        NSString *detail = message != nullptr ? VLOCRTakeString(message) : @"传统 OCR 引擎初始化失败。";
        NSString *brief = [NSString stringWithFormat:@"检测 %@，识别 %@，字符表 %@，版面 %@",
                           VLOCRFileBrief(detPath), VLOCRFileBrief(recPath),
                           VLOCRFileBrief(recDictPath), VLOCRFileBrief(layoutPath)];
        if (error != nullptr) *error = VLOCRError([detail stringByAppendingFormat:@" [%@]", brief]);
        return nil;
    }

    NSString *ok = [NSString stringWithFormat:@"平台：传统 OCR 引擎创建完成，用时 %.2f s",
                                              [NSDate timeIntervalSinceReferenceDate] - created];
    const char *okUTF8 = ok.UTF8String;
    if (okUTF8 != nullptr) vlcore_log(1, okUTF8);
    return self;
}

- (nullable NSString *)runJSONOnImage:(CGImageRef)image
                             progress:(nullable VLOCREngineProgress)progress
                      displayImageOut:(UIImage *_Nullable *_Nullable)displayImage
                                error:(NSError **)error {
    if (displayImage != nullptr) *displayImage = nil;
    if (_engine == nullptr) {
        if (error != nullptr) *error = VLOCRError(@"传统 OCR 引擎未初始化。");
        return nil;
    }

    VLOCRRgb rgb;
    if (!VLOCRRGBFromCGImage(image, &rgb)) {
        if (error != nullptr) *error = VLOCRError(@"图片无法解码，请重新拍摄或选择。");
        return nil;
    }

    char *message = nullptr;
    char *json = vlcore_ocr_run(_engine, rgb.data, rgb.width, rgb.height,
                                VLOCRProgressTrampoline, (__bridge void *)progress,
                                nullptr, nullptr, nullptr, &message);

    if (displayImage != nullptr) {
        // 传统线不做几何归一化：展示底图就是这张 RGB。直接接管所有权，省一次 36MB 拷贝。
        *displayImage = VLOCRImageTakingOwnership(rgb.data, rgb.width, rgb.height);
        rgb.data = nullptr;
    }

    if (json == nullptr) {
        VLOCRSetError(error, message, @"识别失败。");
        return nil;
    }
    return VLOCRTakeString(json);
}

- (void)dealloc {
    if (_engine != nullptr) {
        vlcore_ocr_destroy(_engine);
        _engine = nullptr;
    }
}

@end

// MARK: - 翻译引擎（第三阶段）

@implementation VLOCRTranslateEngine {
    vlcore_translate_engine_t *_engine;
}

+ (BOOL)translateEngineAvailable {
    return vlcore_translate_engine_built() != 0;
}

- (nullable instancetype)initWithModelPath:(NSString *)modelPath
                               contextSize:(NSInteger)contextSize
                                   threads:(NSInteger)threads
                                     error:(NSError **)error {
    self = [super init];
    if (self) {
        char *message = nullptr;
        _engine = vlcore_translate_create(modelPath.UTF8String,
                                          static_cast<int>(contextSize),
                                          static_cast<int>(threads),
                                          &message);
        if (_engine == nullptr) {
            VLOCRSetError(error, message, @"翻译模型加载失败。");
            return nil;
        }
    }
    return self;
}

- (void)dealloc {
    if (_engine != nullptr) {
        vlcore_translate_destroy(_engine);
        _engine = nullptr;
    }
}

- (nullable NSString *)translateText:(NSString *)text
                              target:(NSString *)target
                           maxTokens:(NSInteger)maxTokens
                             metrics:(nullable void (^)(NSInteger, double, NSInteger, double))metrics
                               error:(NSError **)error {
    if (_engine == nullptr) {
        if (error != nullptr) *error = VLOCRError(@"翻译引擎未初始化。");
        return nil;
    }
    int prompt_tokens = 0;
    int generated_tokens = 0;
    double prompt_seconds = 0.0;
    double seconds = 0.0;
    char *message = nullptr;
    char *translated = vlcore_translate_text(_engine, text.UTF8String, target.UTF8String,
                                             static_cast<int>(maxTokens),
                                             &prompt_tokens, &prompt_seconds, &generated_tokens,
                                             &seconds, &message);
    if (translated == nullptr) {
        VLOCRSetError(error, message, @"翻译失败。");
        return nil;
    }
    if (metrics != nil) metrics(prompt_tokens, prompt_seconds, generated_tokens, seconds);
    return VLOCRTakeString(translated);
}

@end
