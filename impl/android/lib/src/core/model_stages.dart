import 'dart:async';

import 'engine_service.dart';
import 'log_store.dart';
import 'model_store.dart';
import 'native_engine.dart';
import 'presets.dart';

/// 阶段一内部的加载单元，顺序即「流程里第一次真正用到」的顺序。
enum ScanModelUnit {
  frame('文档边缘检测'),
  moire('去除摩尔纹'),
  geometry('方向与展平'),
  enhance('图像增强');

  const ScanModelUnit(this.title);
  final String title;
}

class ScanModelPaths {
  ScanModelPaths({
    required this.frameMode,
    this.docaligner,
    this.mlsd,
    this.demoire,
    this.demoireOnnx,
    this.demoireScheme = MoireScheme.onnx,
    this.demoireEnabled = true,
    this.orientation,
    this.uvdoc,
    this.orientationEnabled = true,
    this.uvdocEnabled = true,
    this.docres,
    this.docresTile = 0,
    this.docresHalo = 16,
    this.docresMemoryMB = 0,
    this.docresThreads = 6,
    this.docresUseCoreML = false,
  });

  factory ScanModelPaths.fromStore(ModelStore store) => ScanModelPaths(
        frameMode: store.captureFrameMode,
        docaligner: store.docalignerPath,
        mlsd: store.mlsdPath,
        demoire: store.pathForName(store.demoireName),
        demoireOnnx: store.pathForName(store.demoireOnnxName),
        demoireScheme: store.demoireScheme,
        demoireEnabled: store.demoireEnabled,
        orientation: store.orientationPath,
        uvdoc: store.uvdocPath,
        orientationEnabled: store.orientationEnabled,
        uvdocEnabled: store.uvdocEnabled,
        docres: store.docresPath,
        docresTile: store.docresTile.rawValue,
        docresHalo: store.docresTile.halo,
        docresMemoryMB: store.docresMemoryMB,
        docresThreads: store.docresThreads,
        docresUseCoreML: false,
      );

  CaptureFrameMode frameMode;
  String? docaligner;
  String? mlsd;
  String? demoire;
  String? demoireOnnx;
  MoireScheme demoireScheme;
  bool demoireEnabled;
  String? orientation;
  String? uvdoc;
  bool orientationEnabled;
  bool uvdocEnabled;
  String? docres;
  int docresTile;
  int docresHalo;
  int docresMemoryMB;
  int docresThreads;
  bool docresUseCoreML;

  String? get frameModel => switch (frameMode) {
        CaptureFrameMode.none || CaptureFrameMode.vision => null,
        CaptureFrameMode.docaligner => docaligner,
        CaptureFrameMode.mlsd => mlsd,
      };

  int get frameScheme => frameMode == CaptureFrameMode.mlsd ? 1 : 0;

  String? get activeDemoire => switch (demoireScheme) {
        MoireScheme.coreML => demoire,
        MoireScheme.onnx => demoireOnnx,
      };

  String? get moireSignature {
    if (!demoireEnabled) return null;
    final path = activeDemoire;
    if (path == null || path.isEmpty) return null;
    return 'demoire|${demoireScheme.name}|$path';
  }

  ScanModelPaths withAdjustment({required bool removeMoire, required bool textDirection, required bool flattenCurve}) {
    return ScanModelPaths(
      frameMode: frameMode,
      docaligner: docaligner,
      mlsd: mlsd,
      demoire: demoire,
      demoireOnnx: demoireOnnx,
      demoireScheme: demoireScheme,
      demoireEnabled: removeMoire,
      orientation: orientation,
      uvdoc: uvdoc,
      orientationEnabled: textDirection,
      uvdocEnabled: flattenCurve,
      docres: docres,
      docresTile: docresTile,
      docresHalo: docresHalo,
      docresMemoryMB: docresMemoryMB,
      docresThreads: docresThreads,
      docresUseCoreML: docresUseCoreML,
    );
  }
}

class ScanModelHost {
  final Map<ScanModelUnit, String> _signatures = {};
  final Set<ScanModelUnit> loaded = {};
  final Set<ScanModelUnit> loading = {};
  bool _busy = false;

  bool isLoaded(ScanModelUnit unit) => loaded.contains(unit);

  Future<void> load(Iterable<ScanModelUnit> units, ScanModelPaths paths) async {
    for (final unit in units) {
      if (_busy) return;
      await _loadUnit(unit, paths);
    }
  }

  Future<void> warmUp(ScanModelPaths paths) async {
    unawaited(load(ScanModelUnit.values, paths));
  }

  Future<void> warmUpForLaunch(ModelStore store) async {
    final paths = ScanModelPaths.fromStore(store);
    await load(ScanModelUnit.values, paths);
  }

  Future<void> _loadUnit(ScanModelUnit unit, ScanModelPaths paths) async {
    if (loading.contains(unit)) return;
    final signature = _signature(unit, paths);
    if (signature == null) return;
    if (_signatures[unit] == signature && loaded.contains(unit)) return;
    loading.add(unit);
    final started = DateTime.now();
    try {
      switch (unit) {
        case ScanModelUnit.frame:
          if (paths.frameModel == null) return;
          await EngineService.instance.loadScan(
            unit: unit.name,
            frame: paths.frameModel,
            frameScheme: paths.frameScheme,
          );
        case ScanModelUnit.moire:
          final path = paths.activeDemoire;
          if (path == null) return;
          if (paths.demoireScheme == MoireScheme.coreML) {
            LogStore.instance.note('模型：Android 无 Core ML，去摩尔纹使用 ONNX 方案。', level: LogLevel.warn);
            return;
          }
          await EngineService.instance.loadScan(unit: unit.name, moire: path);
        case ScanModelUnit.geometry:
          await EngineService.instance.loadScan(
            unit: unit.name,
            orientation: paths.orientationEnabled ? paths.orientation : null,
            uvdoc: paths.uvdocEnabled ? paths.uvdoc : null,
          );
        case ScanModelUnit.enhance:
          if (paths.docres == null) return;
          await EngineService.instance.loadScan(
            unit: unit.name,
            docres: paths.docres,
            docresThreads: paths.docresThreads,
            docresCoreML: false,
            docresTile: paths.docresTile,
            docresHalo: paths.docresHalo,
            docresMemoryMB: paths.docresMemoryMB,
          );
      }
      _signatures[unit] = signature;
      loaded.add(unit);
      final millis = DateTime.now().difference(started).inMilliseconds;
      LogStore.instance.note('模型：拍摄与图像处理 · ${unit.title}就绪，$millis ms');
    } catch (error) {
      LogStore.instance.note('模型：拍摄与图像处理 · ${unit.title}加载失败 —— $error',
          level: LogLevel.warn);
    } finally {
      loading.remove(unit);
    }
  }

  String? _signature(ScanModelUnit unit, ScanModelPaths paths) => switch (unit) {
        ScanModelUnit.frame => paths.frameModel == null
            ? null
            : '${paths.frameMode.name}|${paths.frameScheme}|${paths.frameModel}',
        ScanModelUnit.moire => paths.moireSignature,
        ScanModelUnit.geometry =>
          '${paths.orientationEnabled ? paths.orientation ?? '-' : '-'}|'
              '${paths.uvdocEnabled ? paths.uvdoc ?? '-' : '-'}',
        ScanModelUnit.enhance => paths.docres == null
            ? null
            : '${paths.docres}|${paths.docresTile}|${paths.docresMemoryMB}|${paths.docresThreads}',
      };

  bool isUpToDate(ScanModelPaths paths) {
    for (final unit in loaded) {
      if (_signature(unit, paths) != _signatures[unit]) return false;
    }
    return true;
  }

  Future<void> release([Set<ScanModelUnit>? units]) async {
    final target = units ?? ScanModelUnit.values.toSet();
    final names = target.map((u) => u.name).toList(growable: false);
    if (names.isEmpty) return;
    try {
      await EngineService.instance.releaseScan(names);
    } catch (error) {
      LogStore.instance.note('模型：释放拍摄单元失败 —— $error', level: LogLevel.warn);
    }
    loaded.removeAll(target);
    for (final unit in target) {
      _signatures.remove(unit);
    }
  }

  Future<void> releaseStale(ScanModelPaths paths) async {
    final stale = <ScanModelUnit>{};
    for (final unit in loaded) {
      if (_signature(unit, paths) != _signatures[unit]) stale.add(unit);
    }
    if (stale.isNotEmpty) await release(stale);
  }

  bool get hasResidentEngines => loaded.isNotEmpty;
}

class EngineHost {
  String? _signature;
  bool _loaded = false;
  bool get isLoaded => _loaded;

  Future<void> load(ModelStore store) async {
    final scheme = store.recognizeScheme;
    final configValue = store.config(scheme);
    final layout = configValue.skipLayout
        ? null
        : store.recognizePath(scheme, RecognizeModelRole.layout);
    final vlm = store.recognizePath(scheme, RecognizeModelRole.vlm);
    final mmproj = store.recognizePath(scheme, RecognizeModelRole.mmproj);
    final signature = '${scheme.name}|$layout|$vlm|$mmproj|${configValue.maxNewTokens}|${configValue.skipLayout}';
    if (_loaded && signature == _signature) return;
    await EngineService.instance.loadRecognize(
      layout: layout,
      vlm: vlm,
      mmproj: mmproj,
      family: scheme.vlmFamily,
      maxNewTokens: configValue.maxNewTokens,
      skipLayout: scheme.supportsSkipLayout && configValue.skipLayout,
      nCtx: 4096,
      nThreads: 4,
    );
    _signature = signature;
    _loaded = true;
    LogStore.instance.note('模型：版面与文字识别（VL）· ${scheme.title}就绪');
  }

  bool isUpToDate(ModelStore store) {
    if (!_loaded) return false;
    final scheme = store.recognizeScheme;
    final configValue = store.config(scheme);
    final layout = configValue.skipLayout
        ? null
        : store.recognizePath(scheme, RecognizeModelRole.layout);
    final signature =
        '${scheme.name}|$layout|${store.recognizePath(scheme, RecognizeModelRole.vlm)}|${store.recognizePath(scheme, RecognizeModelRole.mmproj)}|${configValue.maxNewTokens}|${configValue.skipLayout}';
    return signature == _signature;
  }

  Future<void> release() async {
    if (!_loaded) return;
    await EngineService.instance.releaseRecognize();
    _loaded = false;
    _signature = null;
  }
}

class OCRRecognizeHost {
  String? _signature;
  bool _loaded = false;
  bool get isLoaded => _loaded;

  Future<void> load(ModelStore store) async {
    final layout = store.ocrPath(ModelSlot.ocrLayout);
    final det = store.ocrPath(ModelSlot.ocrDet);
    final rec = store.ocrPath(ModelSlot.ocrRec);
    final dict = store.ocrPath(ModelSlot.ocrRecDict);
    final seal = store.ocrPath(ModelSlot.ocrSeal);
    if (det == null || rec == null || dict == null) {
      throw Exception('传统 OCR 缺少文本检测 / 文本识别 / 字符表。');
    }
    final preset = store.ocrPreset;
    final signature = '$layout|$det|$rec|$dict|$seal|${preset.toJson()}';
    if (_loaded && signature == _signature) return;
    await EngineService.instance.loadOcr(
      layout: layout,
      det: det,
      rec: rec,
      dict: dict,
      seal: preset.useSealRecognition ? seal : null,
      preset: OcrPresetValues(
        useLayoutDetection: preset.useLayoutDetection,
        layoutThreshold: preset.layoutThreshold,
        layoutMergeMode: preset.layoutMergeMode.code,
        layoutUnclipRatio: preset.layoutUnclipRatio,
        layoutNms: preset.layoutNMS,
        detLimitSideLen: preset.detLimitSideLen,
        detLimitType: preset.detLimitType.code,
        detThresh: preset.detThresh,
        detBoxThresh: preset.detBoxThresh,
        detUnclipRatio: preset.detUnclipRatio,
        detUseDilation: preset.detUseDilation,
        recBatchSize: preset.recBatchSize,
        recScoreThresh: preset.recScoreThresh,
        useTableRecognition: preset.useTableRecognition,
        useFormulaRecognition: preset.useFormulaRecognition,
        useSealRecognition: preset.useSealRecognition,
        useChartRecognition: preset.useChartRecognition,
      ),
    );
    _signature = signature;
    _loaded = true;
    LogStore.instance.note('模型：版面与文字识别（传统 OCR）就绪');
  }

  bool isUpToDate(ModelStore store) {
    if (!_loaded) return false;
    final preset = store.ocrPreset;
    final signature =
        '${store.ocrPath(ModelSlot.ocrLayout)}|${store.ocrPath(ModelSlot.ocrDet)}|${store.ocrPath(ModelSlot.ocrRec)}|${store.ocrPath(ModelSlot.ocrRecDict)}|${store.ocrPath(ModelSlot.ocrSeal)}|${preset.toJson()}';
    return signature == _signature;
  }

  Future<void> release() async {
    if (!_loaded) return;
    await EngineService.instance.releaseOcr();
    _loaded = false;
    _signature = null;
  }
}

class TranslationHost {
  String? _signature;
  bool _loaded = false;
  bool get isLoaded => _loaded;

  Future<void> load(ModelStore store) async {
    final path = store.translationPath;
    if (path == null) throw Exception('尚未选择翻译模型。');
    if (_loaded && _signature == path) return;
    await EngineService.instance.loadTranslate(path);
    _signature = path;
    _loaded = true;
    LogStore.instance.note('模型：翻译就绪');
  }

  bool isUpToDate(ModelStore store) => _loaded && _signature == store.translationPath;

  Future<void> release() async {
    if (!_loaded) return;
    await EngineService.instance.releaseTranslate();
    _loaded = false;
    _signature = null;
  }
}

/// 阶段模型的唯一生命周期入口：四条槽位两两互斥。
class ModelStageDirector {
  ModelStageDirector(this.store) {
    store.addListener(_onStoreChanged);
  }

  final ModelStore store;
  final ScanModelHost scan = ScanModelHost();
  final EngineHost recognize = EngineHost();
  final OCRRecognizeHost ocrRecognize = OCRRecognizeHost();
  final TranslationHost translate = TranslationHost();

  final Set<ModelStage> residentStages = {};
  bool queueBusy = false;
  bool _pendingRelease = false;

  void _onStoreChanged() {
    unawaited(releaseIfStale());
  }

  Future<ScanModelPaths> beginScanning() async {
    await _claim(ModelStage.scan);
    final paths = ScanModelPaths.fromStore(store);
    scan.warmUp(paths);
    return paths;
  }

  Future<void> warmUpOnLaunch() async {
    if (residentStages.isNotEmpty) return;
    await _claim(ModelStage.scan);
    await scan.warmUpForLaunch(store);
  }

  Future<void> pipeline() async {
    if (store.recognizeScheme == RecognizeScheme.ocr) {
      await _claim(ModelStage.ocrRecognize);
      try {
        await ocrRecognize.load(store);
      } catch (_) {
        residentStages.remove(ModelStage.ocrRecognize);
        rethrow;
      }
    } else {
      await _claim(ModelStage.recognize);
      try {
        await recognize.load(store);
      } catch (_) {
        residentStages.remove(ModelStage.recognize);
        rethrow;
      }
    }
  }

  Future<void> translator() async {
    await _claim(ModelStage.translate);
    try {
      await translate.load(store);
    } catch (_) {
      residentStages.remove(ModelStage.translate);
      rethrow;
    }
  }

  Future<void> releaseAll() async {
    for (final stage in residentStages.toList()) {
      await _release(stage);
    }
    residentStages.clear();
  }

  void setQueueBusy(bool busy) {
    queueBusy = busy;
    if (!busy && _pendingRelease) {
      _pendingRelease = false;
      unawaited(releaseIfStale());
    }
  }

  Future<void> _claim(ModelStage stage) async {
    _pendingRelease = false;
    final drop = residentStages.where((s) => s != stage).toList(growable: false);
    if (drop.isNotEmpty) {
      LogStore.instance.note('模型：${drop.map((s) => s.title).join('、')} → ${stage.title}');
    }
    for (final stale in drop) {
      await _release(stale);
    }
    residentStages.add(stage);
  }

  Future<void> _release(ModelStage stage) async {
    switch (stage) {
      case ModelStage.scan:
        await scan.release();
      case ModelStage.recognize:
        await recognize.release();
      case ModelStage.ocrRecognize:
        await ocrRecognize.release();
      case ModelStage.translate:
        await translate.release();
    }
    residentStages.remove(stage);
  }

  Future<void> releaseIfStale() async {
    final stale = residentStages.where((stage) => !_isFresh(stage)).toList(growable: false);
    if (stale.isEmpty) return;
    if (queueBusy) {
      _pendingRelease = true;
      return;
    }
    for (final stage in stale) {
      LogStore.instance.note('模型：${stage.title} · 配置已变更，释放常驻引擎');
      await _release(stage);
    }
  }

  bool _isFresh(ModelStage stage) => switch (stage) {
        ModelStage.scan => scan.isUpToDate(ScanModelPaths.fromStore(store)),
        ModelStage.recognize => store.recognizeScheme.isVLLine && recognize.isUpToDate(store),
        ModelStage.ocrRecognize => store.recognizeScheme == RecognizeScheme.ocr && ocrRecognize.isUpToDate(store),
        ModelStage.translate => translate.isUpToDate(store),
      };
}
