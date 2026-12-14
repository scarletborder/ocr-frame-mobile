import 'dart:ffi';
import 'dart:io';
import 'dart:typed_data';

import 'package:ffi/ffi.dart';

/// `vlcore_scan_options` 的 Dart 镜像。字段顺序必须与 C 头文件完全一致。
final class ScanOptions extends Struct {
  @Int32()
  external int docresThreads;
  @Int32()
  external int docresUseCoreML;
  @Int32()
  external int docresTile;
  @Int32()
  external int docresHalo;
  @Int32()
  external int docresMemoryMB;
  @Int32()
  external int frameScheme;
}

/// `vlcore_ocr_options` 的 Dart 镜像。字段顺序必须与 C 头文件完全一致。
final class OcrOptions extends Struct {
  @Int32()
  external int useLayoutDetection;
  @Float()
  external double layoutThreshold;
  @Int32()
  external int layoutMergeMode;
  @Float()
  external double layoutUnclipRatio;
  @Int32()
  external int layoutNms;
  @Int32()
  external int detLimitSideLen;
  @Int32()
  external int detLimitType;
  @Float()
  external double detThresh;
  @Float()
  external double detBoxThresh;
  @Float()
  external double detUnclipRatio;
  @Int32()
  external int detUseDilation;
  @Int32()
  external int recBatchSize;
  @Float()
  external double recScoreThresh;
  @Int32()
  external int useTableRecognition;
  @Int32()
  external int useFormulaRecognition;
  @Int32()
  external int useSealRecognition;
  @Int32()
  external int useChartRecognition;
}

typedef ProgressNative = Void Function(Int32 done, Int32 total, Pointer<Void> user);
typedef LogNative = Void Function(Int32 level, Pointer<Utf8> message, Pointer<Void> user);
typedef LogDart = void Function(int level, String message);
typedef CancelNative = Int32 Function(Pointer<Void> user);

class NativeRunResult {
  const NativeRunResult(this.json, this.image, this.width, this.height);
  final String json;
  final Uint8List? image;
  final int width;
  final int height;
}

/// 对 `impl/shard` C 门面的最小 FFI 封装。
///
/// 只在常驻引擎 isolate 里实例化：指针不能跨 isolate 传递，所有调用都发生在
/// 同一个 isolate，生命周期由 `EngineService` 统一管理。
class NativeEngine {
  NativeEngine._(this._lib);

  final DynamicLibrary _lib;

  factory NativeEngine.open() {
    if (Platform.isAndroid) return NativeEngine._(DynamicLibrary.open('libvlocr.so'));
    if (Platform.isIOS) return NativeEngine._(DynamicLibrary.process());
    try {
      return NativeEngine._(DynamicLibrary.open('libvlocr.so'));
    } catch (_) {
      return NativeEngine._(DynamicLibrary.process());
    }
  }

  late final _freeString = _lib.lookupFunction<Void Function(Pointer<Utf8>),
      void Function(Pointer<Utf8>)>('vlcore_free_string');
  late final _freeImage = _lib.lookupFunction<Void Function(Pointer<Uint8>),
      void Function(Pointer<Uint8>)>('vlcore_free_image');
  late final _setLog = _lib.lookupFunction<
      Void Function(Pointer<NativeFunction<LogNative>>, Pointer<Void>),
      void Function(Pointer<NativeFunction<LogNative>>, Pointer<Void>)>('vlcore_set_log');

  late final _createModel = _lib.lookupFunction<
      Pointer<Void> Function(Pointer<Utf8>, Pointer<Utf8>, Pointer<Utf8>, Int32, Int32, Int32,
          Int32, Int32, Pointer<Pointer<Utf8>>),
      Pointer<Void> Function(Pointer<Utf8>, Pointer<Utf8>, Pointer<Utf8>, int, int, int,
          int, int, Pointer<Pointer<Utf8>>)>('vlcore_create_model');
  late final _destroy = _lib.lookupFunction<Void Function(Pointer<Void>),
      void Function(Pointer<Void>)>('vlcore_destroy');

  late final _runScanEx = _lib.lookupFunction<
      Pointer<Utf8> Function(Pointer<Void>, Pointer<Uint8>, Int32, Int32,
          Pointer<NativeFunction<ProgressNative>>, Pointer<Void>, Pointer<Pointer<Uint8>>,
          Pointer<Int32>, Pointer<Int32>, Pointer<Pointer<Utf8>>),
      Pointer<Utf8> Function(Pointer<Void>, Pointer<Uint8>, int, int,
          Pointer<NativeFunction<ProgressNative>>, Pointer<Void>, Pointer<Pointer<Uint8>>,
          Pointer<Int32>, Pointer<Int32>, Pointer<Pointer<Utf8>>)>('vlcore_run_scan_ex');
  late final _runEx = _lib.lookupFunction<
      Pointer<Utf8> Function(Pointer<Void>, Pointer<Uint8>, Int32, Int32,
          Pointer<NativeFunction<ProgressNative>>, Pointer<Void>, Pointer<Pointer<Uint8>>,
          Pointer<Int32>, Pointer<Int32>, Pointer<Pointer<Utf8>>),
      Pointer<Utf8> Function(Pointer<Void>, Pointer<Uint8>, int, int,
          Pointer<NativeFunction<ProgressNative>>, Pointer<Void>, Pointer<Pointer<Uint8>>,
          Pointer<Int32>, Pointer<Int32>, Pointer<Pointer<Utf8>>)>('vlcore_run_ex');

  late final _scanCreate = _lib.lookupFunction<
      Pointer<Void> Function(Pointer<Utf8>, Pointer<Utf8>, Pointer<Utf8>, Pointer<Utf8>,
          Pointer<ScanOptions>, Pointer<Pointer<Utf8>>),
      Pointer<Void> Function(Pointer<Utf8>, Pointer<Utf8>, Pointer<Utf8>, Pointer<Utf8>,
          Pointer<ScanOptions>, Pointer<Pointer<Utf8>>)>('vlcore_scan_create_with_options');
  late final _scanDestroy = _lib.lookupFunction<Void Function(Pointer<Void>),
      void Function(Pointer<Void>)>('vlcore_scan_destroy');
  late final _scanAttachMoire = _lib.lookupFunction<
      Int32 Function(Pointer<Void>, Pointer<Utf8>, Pointer<Pointer<Utf8>>),
      int Function(Pointer<Void>, Pointer<Utf8>, Pointer<Pointer<Utf8>>)>('vlcore_scan_attach_moire');
  late final _scanMoireInputSize = _lib.lookupFunction<Int32 Function(Pointer<Void>),
      int Function(Pointer<Void>)>('vlcore_scan_moire_input_size');
  late final _scanOrient = _lib.lookupFunction<
      Int32 Function(Pointer<Void>, Pointer<Uint8>, Int32, Int32, Pointer<Int32>,
          Pointer<Float>, Pointer<Pointer<Utf8>>),
      int Function(Pointer<Void>, Pointer<Uint8>, int, int, Pointer<Int32>,
          Pointer<Float>, Pointer<Pointer<Utf8>>)>('vlcore_scan_orient');
  late final _scanDetect = _lib.lookupFunction<
      Int32 Function(Pointer<Void>, Pointer<Uint8>, Int32, Int32, Pointer<Float>,
          Pointer<Pointer<Utf8>>),
      int Function(Pointer<Void>, Pointer<Uint8>, int, int, Pointer<Float>,
          Pointer<Pointer<Utf8>>)>('vlcore_scan_detect');
  late final _scanDetectLsd = _lib.lookupFunction<
      Int32 Function(Pointer<Uint8>, Int32, Int32, Pointer<Float>, Pointer<Pointer<Utf8>>),
      int Function(Pointer<Uint8>, int, int, Pointer<Float>,
          Pointer<Pointer<Utf8>>)>('vlcore_scan_detect_lsd');
  late final _scanUnwarp = _lib.lookupFunction<
      Int32 Function(Pointer<Void>, Pointer<Uint8>, Int32, Int32, Pointer<Pointer<Uint8>>,
          Pointer<Int32>, Pointer<Int32>, Pointer<Pointer<Utf8>>),
      int Function(Pointer<Void>, Pointer<Uint8>, int, int, Pointer<Pointer<Uint8>>,
          Pointer<Int32>, Pointer<Int32>, Pointer<Pointer<Utf8>>)>('vlcore_scan_unwarp');
  late final _scanEnhanceEx = _lib.lookupFunction<
      Int32 Function(Pointer<Void>, Pointer<Uint8>, Int32, Int32, Pointer<Utf8>,
          Pointer<NativeFunction<CancelNative>>, Pointer<Void>, Pointer<Pointer<Uint8>>,
          Pointer<Int32>, Pointer<Int32>, Pointer<Pointer<Utf8>>),
      int Function(Pointer<Void>, Pointer<Uint8>, int, int, Pointer<Utf8>,
          Pointer<NativeFunction<CancelNative>>, Pointer<Void>, Pointer<Pointer<Uint8>>,
          Pointer<Int32>, Pointer<Int32>, Pointer<Pointer<Utf8>>)>('vlcore_scan_enhance_ex');
  late final _scanRemoveMoire = _lib.lookupFunction<
      Int32 Function(Pointer<Void>, Pointer<Uint8>, Int32, Int32,
          Pointer<NativeFunction<CancelNative>>, Pointer<Void>, Pointer<Pointer<Uint8>>,
          Pointer<Int32>, Pointer<Int32>, Pointer<Pointer<Utf8>>),
      int Function(Pointer<Void>, Pointer<Uint8>, int, int,
          Pointer<NativeFunction<CancelNative>>, Pointer<Void>, Pointer<Pointer<Uint8>>,
          Pointer<Int32>, Pointer<Int32>, Pointer<Pointer<Utf8>>)>('vlcore_scan_remove_moire');

  late final _ocrCreate = _lib.lookupFunction<
      Pointer<Void> Function(Pointer<Utf8>, Pointer<Utf8>, Pointer<Utf8>, Pointer<Utf8>,
          Pointer<Utf8>, Pointer<OcrOptions>, Pointer<Pointer<Utf8>>),
      Pointer<Void> Function(Pointer<Utf8>, Pointer<Utf8>, Pointer<Utf8>, Pointer<Utf8>,
          Pointer<Utf8>, Pointer<OcrOptions>, Pointer<Pointer<Utf8>>)>('vlcore_ocr_create');
  late final _ocrDestroy = _lib.lookupFunction<Void Function(Pointer<Void>),
      void Function(Pointer<Void>)>('vlcore_ocr_destroy');
  late final _ocrRun = _lib.lookupFunction<
      Pointer<Utf8> Function(Pointer<Void>, Pointer<Uint8>, Int32, Int32,
          Pointer<NativeFunction<ProgressNative>>, Pointer<Void>, Pointer<Pointer<Uint8>>,
          Pointer<Int32>, Pointer<Int32>, Pointer<Pointer<Utf8>>),
      Pointer<Utf8> Function(Pointer<Void>, Pointer<Uint8>, int, int,
          Pointer<NativeFunction<ProgressNative>>, Pointer<Void>, Pointer<Pointer<Uint8>>,
          Pointer<Int32>, Pointer<Int32>, Pointer<Pointer<Utf8>>)>('vlcore_ocr_run');

  late final _translateCreate = _lib.lookupFunction<
      Pointer<Void> Function(Pointer<Utf8>, Int32, Int32, Pointer<Pointer<Utf8>>),
      Pointer<Void> Function(Pointer<Utf8>, int, int, Pointer<Pointer<Utf8>>)>('vlcore_translate_create');
  late final _translateDestroy = _lib.lookupFunction<Void Function(Pointer<Void>),
      void Function(Pointer<Void>)>('vlcore_translate_destroy');
  late final _translateText = _lib.lookupFunction<
      Pointer<Utf8> Function(Pointer<Void>, Pointer<Utf8>, Pointer<Utf8>, Int32,
          Pointer<Int32>, Pointer<Double>, Pointer<Int32>, Pointer<Double>,
          Pointer<Pointer<Utf8>>),
      Pointer<Utf8> Function(Pointer<Void>, Pointer<Utf8>, Pointer<Utf8>, int,
          Pointer<Int32>, Pointer<Double>, Pointer<Int32>, Pointer<Double>,
          Pointer<Pointer<Utf8>>)>('vlcore_translate_text');

  late final _regionType = _lib.lookupFunction<Pointer<Utf8> Function(Pointer<Utf8>),
      Pointer<Utf8> Function(Pointer<Utf8>)>('vlcore_region_type');
  late final _presetName = _lib.lookupFunction<Pointer<Utf8> Function(),
      Pointer<Utf8> Function()>('vlcore_preset_name');
  late final _presetVersion = _lib.lookupFunction<Pointer<Utf8> Function(),
      Pointer<Utf8> Function()>('vlcore_preset_version');
  late final _pipelineVersion = _lib.lookupFunction<Pointer<Utf8> Function(),
      Pointer<Utf8> Function()>('vlcore_pipeline_version');
  late final _maxNewTokens = _lib.lookupFunction<Int32 Function(), int Function()>('vlcore_max_new_tokens');

  late final _scanEngineBuilt = _lib.lookupFunction<Int32 Function(), int Function()>('vlcore_scan_engine_built');
  late final _scanMoireBuilt = _lib.lookupFunction<Int32 Function(), int Function()>('vlcore_scan_moire_built');
  late final _scanLsdBuilt = _lib.lookupFunction<Int32 Function(), int Function()>('vlcore_scan_lsd_built');
  late final _scanMlsdBuilt = _lib.lookupFunction<Int32 Function(), int Function()>('vlcore_scan_mlsd_built');
  late final _layoutBuilt = _lib.lookupFunction<Int32 Function(), int Function()>('vlcore_layout_engine_built');
  late final _orientationBuilt =
      _lib.lookupFunction<Int32 Function(), int Function()>('vlcore_orientation_engine_built');
  late final _vlmBuilt = _lib.lookupFunction<Int32 Function(), int Function()>('vlcore_vlm_engine_built');
  late final _ocrBuilt = _lib.lookupFunction<Int32 Function(), int Function()>('vlcore_ocr_engine_built');
  late final _translateBuilt =
      _lib.lookupFunction<Int32 Function(), int Function()>('vlcore_translate_engine_built');

  bool get scanEngineBuilt => _scanEngineBuilt() != 0;
  bool get moireBuilt => _scanMoireBuilt() != 0;
  bool get lsdBuilt => _scanLsdBuilt() != 0;
  bool get mlsdBuilt => _scanMlsdBuilt() != 0;
  bool get layoutBuilt => _layoutBuilt() != 0;
  bool get orientationBuilt => _orientationBuilt() != 0;
  bool get vlmBuilt => _vlmBuilt() != 0;
  bool get ocrBuilt => _ocrBuilt() != 0;
  bool get translateBuilt => _translateBuilt() != 0;

  String presetName() => _constString(_presetName());
  String presetVersion() => _constString(_presetVersion());
  String pipelineVersion() => _constString(_pipelineVersion());
  int maxNewTokens() => _maxNewTokens();

  String regionType(String label) {
    final ptr = label.toNativeUtf8();
    try {
      return _ownedString(_regionType(ptr)) ?? 'text';
    } finally {
      malloc.free(ptr);
    }
  }

  String _constString(Pointer<Utf8> ptr) => ptr == nullptr ? '' : ptr.toDartString();

  String? _ownedString(Pointer<Utf8> ptr) {
    if (ptr == nullptr) return null;
    final text = ptr.toDartString();
    _freeString(ptr);
    return text;
  }

  String? takeError(Pointer<Pointer<Utf8>> slot) {
    final ptr = slot.value;
    if (ptr == nullptr) return null;
    final text = ptr.toDartString();
    _freeString(ptr);
    slot.value = nullptr;
    return text;
  }

  // 必须持有引用：NativeCallable 被 GC 后原生回调会悬空。
  // ignore: unused_field
  NativeCallable<LogNative>? _logCallable;

  void installLog(LogDart sink) {
    final callable = NativeCallable<LogNative>.isolateLocal(
      (int level, Pointer<Utf8> message, Pointer<Void> _) {
        sink(level, message == nullptr ? '' : message.toDartString());
      },
    );
    _logCallable = callable;
    _setLog(callable.nativeFunction, nullptr);
  }

  Pointer<Void> createRecognize({
    String? layout,
    String? vlm,
    String? mmproj,
    required int family,
    required int maxNewTokens,
    required bool skipLayout,
    required int nCtx,
    required int nThreads,
  }) {
    final layoutPtr = layout?.toNativeUtf8() ?? nullptr;
    final vlmPtr = vlm?.toNativeUtf8() ?? nullptr;
    final mmprojPtr = mmproj?.toNativeUtf8() ?? nullptr;
    final error = calloc<Pointer<Utf8>>();
    try {
      final engine = _createModel(layoutPtr, vlmPtr, mmprojPtr, family, maxNewTokens,
          skipLayout ? 1 : 0, nCtx, nThreads, error);
      final message = takeError(error);
      if (engine == nullptr) throw NativeFailure(message ?? '识别引擎创建失败。');
      return engine;
    } finally {
      if (layoutPtr != nullptr) malloc.free(layoutPtr);
      if (vlmPtr != nullptr) malloc.free(vlmPtr);
      if (mmprojPtr != nullptr) malloc.free(mmprojPtr);
      calloc.free(error);
    }
  }

  void destroyRecognize(Pointer<Void> engine) => _destroy(engine);

  Pointer<Void> createScan({
    String? frame,
    int frameScheme = 0,
    String? orientation,
    String? uvdoc,
    String? docres,
    int docresThreads = 0,
    bool docresCoreML = false,
    int docresTile = 0,
    int docresHalo = 0,
    int docresMemoryMB = 0,
  }) {
    final framePtr = frame?.toNativeUtf8() ?? nullptr;
    final orientationPtr = orientation?.toNativeUtf8() ?? nullptr;
    final uvdocPtr = uvdoc?.toNativeUtf8() ?? nullptr;
    final docresPtr = docres?.toNativeUtf8() ?? nullptr;
    final options = calloc<ScanOptions>();
    options.ref
      ..docresThreads = docresThreads
      ..docresUseCoreML = docresCoreML ? 1 : 0
      ..docresTile = docresTile
      ..docresHalo = docresHalo
      ..docresMemoryMB = docresMemoryMB
      ..frameScheme = frameScheme;
    final error = calloc<Pointer<Utf8>>();
    try {
      final engine = _scanCreate(framePtr, orientationPtr, uvdocPtr, docresPtr, options, error);
      final message = takeError(error);
      if (engine == nullptr) throw NativeFailure(message ?? '扫描引擎创建失败。');
      return engine;
    } finally {
      if (framePtr != nullptr) malloc.free(framePtr);
      if (orientationPtr != nullptr) malloc.free(orientationPtr);
      if (uvdocPtr != nullptr) malloc.free(uvdocPtr);
      if (docresPtr != nullptr) malloc.free(docresPtr);
      calloc.free(options);
      calloc.free(error);
    }
  }

  void destroyScan(Pointer<Void> engine) => _scanDestroy(engine);

  void attachMoire(Pointer<Void> engine, String path) {
    final pathPtr = path.toNativeUtf8();
    final error = calloc<Pointer<Utf8>>();
    try {
      final ok = _scanAttachMoire(engine, pathPtr, error);
      final message = takeError(error);
      if (ok == 0) throw NativeFailure(message ?? '去摩尔纹模型加载失败。');
    } finally {
      malloc.free(pathPtr);
      calloc.free(error);
    }
  }

  int moireInputSize(Pointer<Void> engine) => _scanMoireInputSize(engine);

  int orient(Pointer<Void> engine, Uint8List rgb, int width, int height) {
    final rgbPtr = _copyRgb(rgb);
    final degrees = calloc<Int32>();
    final confidence = calloc<Float>();
    final error = calloc<Pointer<Utf8>>();
    try {
      final ok = _scanOrient(engine, rgbPtr, width, height, degrees, confidence, error);
      final message = takeError(error);
      if (ok == 0) throw NativeFailure(message ?? '方向分类失败。');
      if (degrees.value != 0 && confidence.value < 0.6) return 0;
      return degrees.value;
    } finally {
      malloc.free(rgbPtr);
      calloc.free(degrees);
      calloc.free(confidence);
      calloc.free(error);
    }
  }

  List<double>? detect(Pointer<Void> engine, Uint8List rgb, int width, int height) {
    final rgbPtr = _copyRgb(rgb);
    final quad = calloc<Float>(8);
    final error = calloc<Pointer<Utf8>>();
    try {
      final ok = _scanDetect(engine, rgbPtr, width, height, quad, error);
      final message = takeError(error);
      if (ok == 0) throw NativeFailure(message ?? '文档四角检测失败。');
      return List<double>.generate(8, (i) => quad[i]);
    } finally {
      malloc.free(rgbPtr);
      calloc.free(quad);
      calloc.free(error);
    }
  }

  List<double>? detectLsd(Uint8List rgb, int width, int height) {
    final rgbPtr = _copyRgb(rgb);
    final quad = calloc<Float>(8);
    final error = calloc<Pointer<Utf8>>();
    try {
      final ok = _scanDetectLsd(rgbPtr, width, height, quad, error);
      final message = takeError(error);
      if (ok == 0) throw NativeFailure(message ?? '传统 LSD 未找到边框。');
      return List<double>.generate(8, (i) => quad[i]);
    } finally {
      malloc.free(rgbPtr);
      calloc.free(quad);
      calloc.free(error);
    }
  }

  NativeRunResult run({
    required Pointer<Void> engine,
    required Uint8List rgb,
    required int width,
    required int height,
    required bool scanMode,
    void Function(int done, int total)? progress,
  }) {
    final rgbPtr = _copyRgb(rgb);
    final outImage = calloc<Pointer<Uint8>>();
    final outWidth = calloc<Int32>();
    final outHeight = calloc<Int32>();
    final error = calloc<Pointer<Utf8>>();
    NativeCallable<ProgressNative>? callable;
    if (progress != null) {
      callable = NativeCallable<ProgressNative>.isolateLocal(
        (int done, int total, Pointer<Void> _) => progress(done, total),
      );
    }
    try {
      final jsonPtr = scanMode
          ? _runScanEx(engine, rgbPtr, width, height, callable?.nativeFunction ?? nullptr,
              nullptr, outImage, outWidth, outHeight, error)
          : _runEx(engine, rgbPtr, width, height, callable?.nativeFunction ?? nullptr,
              nullptr, outImage, outWidth, outHeight, error);
      final message = takeError(error);
      if (jsonPtr == nullptr) throw NativeFailure(message ?? '识别失败。');
      final json = jsonPtr.toDartString();
      _freeString(jsonPtr);
      final image = _takeImage(outImage.value, outWidth.value, outHeight.value);
      return NativeRunResult(json, image, outWidth.value, outHeight.value);
    } finally {
      malloc.free(rgbPtr);
      calloc.free(outImage);
      calloc.free(outWidth);
      calloc.free(outHeight);
      calloc.free(error);
      callable?.close();
    }
  }

  Uint8List? unwarp(Pointer<Void> engine, Uint8List rgb, int width, int height) {
    final rgbPtr = _copyRgb(rgb);
    final out = calloc<Pointer<Uint8>>();
    final outWidth = calloc<Int32>();
    final outHeight = calloc<Int32>();
    final error = calloc<Pointer<Utf8>>();
    try {
      final ok = _scanUnwarp(engine, rgbPtr, width, height, out, outWidth, outHeight, error);
      final message = takeError(error);
      if (ok == 0) throw NativeFailure(message ?? '曲面展平失败。');
      return _takeImage(out.value, outWidth.value, outHeight.value);
    } finally {
      malloc.free(rgbPtr);
      calloc.free(out);
      calloc.free(outWidth);
      calloc.free(outHeight);
      calloc.free(error);
    }
  }

  Uint8List? enhance(Pointer<Void> engine, Uint8List rgb, int width, int height, String task,
      {required bool Function() cancelled}) {
    final rgbPtr = _copyRgb(rgb);
    final taskPtr = task.toNativeUtf8();
    final out = calloc<Pointer<Uint8>>();
    final outWidth = calloc<Int32>();
    final outHeight = calloc<Int32>();
    final error = calloc<Pointer<Utf8>>();
    final cancel = NativeCallable<CancelNative>.isolateLocal(
        (Pointer<Void> _) => cancelled() ? 1 : 0,
        exceptionalReturn: 0);
    try {
      final ok = _scanEnhanceEx(engine, rgbPtr, width, height, taskPtr, cancel.nativeFunction,
          nullptr, out, outWidth, outHeight, error);
      final message = takeError(error);
      if (ok == 0) throw NativeFailure(message ?? '图像增强失败。');
      return _takeImage(out.value, outWidth.value, outHeight.value);
    } finally {
      malloc.free(rgbPtr);
      malloc.free(taskPtr);
      calloc.free(out);
      calloc.free(outWidth);
      calloc.free(outHeight);
      calloc.free(error);
      cancel.close();
    }
  }

  Uint8List? removeMoire(Pointer<Void> engine, Uint8List rgb, int width, int height,
      {required bool Function() cancelled}) {
    final rgbPtr = _copyRgb(rgb);
    final out = calloc<Pointer<Uint8>>();
    final outWidth = calloc<Int32>();
    final outHeight = calloc<Int32>();
    final error = calloc<Pointer<Utf8>>();
    final cancel = NativeCallable<CancelNative>.isolateLocal(
        (Pointer<Void> _) => cancelled() ? 1 : 0,
        exceptionalReturn: 0);
    try {
      final ok = _scanRemoveMoire(engine, rgbPtr, width, height, cancel.nativeFunction, nullptr,
          out, outWidth, outHeight, error);
      final message = takeError(error);
      if (ok == 0) throw NativeFailure(message ?? '去摩尔纹失败。');
      return _takeImage(out.value, outWidth.value, outHeight.value);
    } finally {
      malloc.free(rgbPtr);
      calloc.free(out);
      calloc.free(outWidth);
      calloc.free(outHeight);
      calloc.free(error);
      cancel.close();
    }
  }

  Pointer<Void> createOcr({
    String? layout,
    required String det,
    required String rec,
    required String dict,
    String? seal,
    required OcrPresetValues preset,
  }) {
    final layoutPtr = layout?.toNativeUtf8() ?? nullptr;
    final detPtr = det.toNativeUtf8();
    final recPtr = rec.toNativeUtf8();
    final dictPtr = dict.toNativeUtf8();
    final sealPtr = seal?.toNativeUtf8() ?? nullptr;
    final options = calloc<OcrOptions>();
    options.ref
      ..useLayoutDetection = preset.useLayoutDetection ? 1 : 0
      ..layoutThreshold = preset.layoutThreshold
      ..layoutMergeMode = preset.layoutMergeMode
      ..layoutUnclipRatio = preset.layoutUnclipRatio
      ..layoutNms = preset.layoutNms ? 1 : 0
      ..detLimitSideLen = preset.detLimitSideLen
      ..detLimitType = preset.detLimitType
      ..detThresh = preset.detThresh
      ..detBoxThresh = preset.detBoxThresh
      ..detUnclipRatio = preset.detUnclipRatio
      ..detUseDilation = preset.detUseDilation ? 1 : 0
      ..recBatchSize = preset.recBatchSize
      ..recScoreThresh = preset.recScoreThresh
      ..useTableRecognition = preset.useTableRecognition ? 1 : 0
      ..useFormulaRecognition = preset.useFormulaRecognition ? 1 : 0
      ..useSealRecognition = preset.useSealRecognition ? 1 : 0
      ..useChartRecognition = preset.useChartRecognition ? 1 : 0;
    final error = calloc<Pointer<Utf8>>();
    try {
      final engine = _ocrCreate(layoutPtr, detPtr, recPtr, dictPtr, sealPtr, options, error);
      final message = takeError(error);
      if (engine == nullptr) throw NativeFailure(message ?? '传统 OCR 引擎创建失败。');
      return engine;
    } finally {
      if (layoutPtr != nullptr) malloc.free(layoutPtr);
      malloc.free(detPtr);
      malloc.free(recPtr);
      malloc.free(dictPtr);
      if (sealPtr != nullptr) malloc.free(sealPtr);
      calloc.free(options);
      calloc.free(error);
    }
  }

  void destroyOcr(Pointer<Void> engine) => _ocrDestroy(engine);

  NativeRunResult runOcr({
    required Pointer<Void> engine,
    required Uint8List rgb,
    required int width,
    required int height,
    void Function(int done, int total)? progress,
  }) {
    final rgbPtr = _copyRgb(rgb);
    final outImage = calloc<Pointer<Uint8>>();
    final outWidth = calloc<Int32>();
    final outHeight = calloc<Int32>();
    final error = calloc<Pointer<Utf8>>();
    NativeCallable<ProgressNative>? callable;
    if (progress != null) {
      callable = NativeCallable<ProgressNative>.isolateLocal(
        (int done, int total, Pointer<Void> _) => progress(done, total),
      );
    }
    try {
      final jsonPtr = _ocrRun(engine, rgbPtr, width, height, callable?.nativeFunction ?? nullptr,
          nullptr, outImage, outWidth, outHeight, error);
      final message = takeError(error);
      if (jsonPtr == nullptr) throw NativeFailure(message ?? '传统 OCR 识别失败。');
      final json = jsonPtr.toDartString();
      _freeString(jsonPtr);
      final image = _takeImage(outImage.value, outWidth.value, outHeight.value);
      return NativeRunResult(json, image, outWidth.value, outHeight.value);
    } finally {
      malloc.free(rgbPtr);
      calloc.free(outImage);
      calloc.free(outWidth);
      calloc.free(outHeight);
      calloc.free(error);
      callable?.close();
    }
  }

  Pointer<Void> createTranslate(String path, {required int nCtx, required int nThreads}) {
    final pathPtr = path.toNativeUtf8();
    final error = calloc<Pointer<Utf8>>();
    try {
      final engine = _translateCreate(pathPtr, nCtx, nThreads, error);
      final message = takeError(error);
      if (engine == nullptr) throw NativeFailure(message ?? '翻译模型加载失败。');
      return engine;
    } finally {
      malloc.free(pathPtr);
      calloc.free(error);
    }
  }

  void destroyTranslate(Pointer<Void> engine) => _translateDestroy(engine);

  String translate(Pointer<Void> engine, String text, String target, int maxTokens) {
    final textPtr = text.toNativeUtf8();
    final targetPtr = target.toNativeUtf8();
    final promptTokens = calloc<Int32>();
    final promptSeconds = calloc<Double>();
    final generatedTokens = calloc<Int32>();
    final seconds = calloc<Double>();
    final error = calloc<Pointer<Utf8>>();
    try {
      final result = _translateText(engine, textPtr, targetPtr, maxTokens, promptTokens,
          promptSeconds, generatedTokens, seconds, error);
      final message = takeError(error);
      if (result == nullptr) throw NativeFailure(message ?? '翻译失败。');
      final translated = result.toDartString();
      _freeString(result);
      return translated;
    } finally {
      malloc.free(textPtr);
      malloc.free(targetPtr);
      calloc.free(promptTokens);
      calloc.free(promptSeconds);
      calloc.free(generatedTokens);
      calloc.free(seconds);
      calloc.free(error);
    }
  }

  Pointer<Uint8> _copyRgb(Uint8List rgb) {
    final ptr = malloc<Uint8>(rgb.length);
    ptr.asTypedList(rgb.length).setAll(0, rgb);
    return ptr;
  }

  Uint8List? _takeImage(Pointer<Uint8> ptr, int width, int height) {
    if (ptr == nullptr) return null;
    final bytes = Uint8List.fromList(ptr.asTypedList(width * height * 3));
    _freeImage(ptr);
    return bytes;
  }
}

class NativeFailure implements Exception {
  NativeFailure(this.message);
  final String message;
  @override
  String toString() => message;
}

/// `OcrPreset` 的扁平传参，避免 native_engine 依赖 presets.dart。
class OcrPresetValues {
  const OcrPresetValues({
    required this.useLayoutDetection,
    required this.layoutThreshold,
    required this.layoutMergeMode,
    required this.layoutUnclipRatio,
    required this.layoutNms,
    required this.detLimitSideLen,
    required this.detLimitType,
    required this.detThresh,
    required this.detBoxThresh,
    required this.detUnclipRatio,
    required this.detUseDilation,
    required this.recBatchSize,
    required this.recScoreThresh,
    required this.useTableRecognition,
    required this.useFormulaRecognition,
    required this.useSealRecognition,
    required this.useChartRecognition,
  });

  final bool useLayoutDetection;
  final double layoutThreshold;
  final int layoutMergeMode;
  final double layoutUnclipRatio;
  final bool layoutNms;
  final int detLimitSideLen;
  final int detLimitType;
  final double detThresh;
  final double detBoxThresh;
  final double detUnclipRatio;
  final bool detUseDilation;
  final int recBatchSize;
  final double recScoreThresh;
  final bool useTableRecognition;
  final bool useFormulaRecognition;
  final bool useSealRecognition;
  final bool useChartRecognition;
}
