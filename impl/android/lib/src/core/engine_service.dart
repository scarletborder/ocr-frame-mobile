import 'dart:async';
import 'dart:ffi';
import 'dart:isolate';
import 'dart:typed_data';

import 'log_store.dart';
import 'native_engine.dart';

/// 常驻引擎 isolate：所有 `vlcore_*` 调用都在这里串行执行。
///
/// 为什么不是每个任务 `Isolate.run`：0.9B VLM / 翻译模型的加载成本极高，
/// iOS 版的硬约束是「GPU 模型只加载一次」，Flutter 侧必须同样让指针常驻。
class EngineService {
  EngineService._();
  static final EngineService instance = EngineService._();

  final _pending = <int, Completer<Map<String, dynamic>>>{};
  final _progress = <int, void Function(int done, int total)>{};
  final _ready = Completer<void>();
  int _next = 0;
  SendPort? _port;
  bool _started = false;

  Map<String, dynamic> capabilities = const {};

  Future<void> start() async {
    if (_started) return;
    _started = true;
    final inbox = ReceivePort();
    await Isolate.spawn(_engineMain, inbox.sendPort, debugName: 'vlocr-engine');
    inbox.listen((message) {
      if (message is! Map) return;
      final type = message['type'];
      if (type == 'ready') {
        _port = message['port'] as SendPort;
        if (!_ready.isCompleted) _ready.complete();
        return;
      }
      if (type == 'log') {
        final level = message['level'] as int? ?? 1;
        LogStore.instance.add(_level(level), message['message'] as String? ?? '');
        return;
      }
      if (type == 'progress') {
        final id = message['id'] as int?;
        if (id != null) {
          _progress[id]?.call(message['done'] as int? ?? 0, message['total'] as int? ?? 0);
        }
        return;
      }
      final id = message['id'] as int?;
      if (id == null) return;
      _progress.remove(id);
      _pending.remove(id)?.complete(Map<String, dynamic>.from(message));
    });
    await _ready.future;
    try {
      final result = await _call({'cmd': 'capabilities'});
      capabilities = Map<String, dynamic>.from(result['data'] as Map? ?? const {});
    } catch (error) {
      // iOS Flutter 外壳暂时没有链接 shard / ORT：原生库不可用不应让 App 启动失败，
      // 只把能力表置空，所有需要引擎的页面会显示「模型不可用」并保留纯 UI。
      capabilities = const {};
      LogStore.instance.note('引擎：原生能力探测失败，$error', level: LogLevel.warn);
    }
  }

  LogLevel _level(int level) => switch (level) {
        0 => LogLevel.debug,
        2 => LogLevel.warn,
        3 => LogLevel.error,
        _ => LogLevel.info,
      };

  Future<Map<String, dynamic>> _call(Map<String, dynamic> command,
      {void Function(int done, int total)? progress}) async {
    await _ready.future;
    final id = _next++;
    final completer = Completer<Map<String, dynamic>>();
    _pending[id] = completer;
    if (progress != null) _progress[id] = progress;
    _port!.send({'id': id, ...command});
    final response = await completer.future;
    if (response['ok'] != true) {
      throw Exception(response['error'] as String? ?? '原生引擎调用失败。');
    }
    return response;
  }

  Future<void> loadScan({
    required String unit,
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
    String? moire,
  }) =>
      _call({
        'cmd': 'loadScan',
        'unit': unit,
        'frame': frame,
        'frameScheme': frameScheme,
        'orientation': orientation,
        'uvdoc': uvdoc,
        'docres': docres,
        'docresThreads': docresThreads,
        'docresCoreML': docresCoreML,
        'docresTile': docresTile,
        'docresHalo': docresHalo,
        'docresMemoryMB': docresMemoryMB,
        'moire': moire,
      });

  Future<void> releaseScan(List<String> units) => _call({'cmd': 'releaseScan', 'units': units});

  Future<void> loadRecognize({
    String? layout,
    String? vlm,
    String? mmproj,
    required int family,
    required int maxNewTokens,
    required bool skipLayout,
    int nCtx = 4096,
    int nThreads = 4,
  }) =>
      _call({
        'cmd': 'loadRecognize',
        'layout': layout,
        'vlm': vlm,
        'mmproj': mmproj,
        'family': family,
        'maxNewTokens': maxNewTokens,
        'skipLayout': skipLayout,
        'nCtx': nCtx,
        'nThreads': nThreads,
      });

  Future<void> releaseRecognize() => _call({'cmd': 'releaseRecognize'});

  Future<void> loadOcr({
    String? layout,
    required String det,
    required String rec,
    required String dict,
    String? seal,
    required OcrPresetValues preset,
  }) =>
      _call({
        'cmd': 'loadOcr',
        'layout': layout,
        'det': det,
        'rec': rec,
        'dict': dict,
        'seal': seal,
        'preset': {
          'useLayoutDetection': preset.useLayoutDetection,
          'layoutThreshold': preset.layoutThreshold,
          'layoutMergeMode': preset.layoutMergeMode,
          'layoutUnclipRatio': preset.layoutUnclipRatio,
          'layoutNms': preset.layoutNms,
          'detLimitSideLen': preset.detLimitSideLen,
          'detLimitType': preset.detLimitType,
          'detThresh': preset.detThresh,
          'detBoxThresh': preset.detBoxThresh,
          'detUnclipRatio': preset.detUnclipRatio,
          'detUseDilation': preset.detUseDilation,
          'recBatchSize': preset.recBatchSize,
          'recScoreThresh': preset.recScoreThresh,
          'useTableRecognition': preset.useTableRecognition,
          'useFormulaRecognition': preset.useFormulaRecognition,
          'useSealRecognition': preset.useSealRecognition,
          'useChartRecognition': preset.useChartRecognition,
        },
      });

  Future<void> releaseOcr() => _call({'cmd': 'releaseOcr'});

  Future<void> loadTranslate(String path, {int nCtx = 4096, int nThreads = 4}) =>
      _call({'cmd': 'loadTranslate', 'path': path, 'nCtx': nCtx, 'nThreads': nThreads});

  Future<void> releaseTranslate() => _call({'cmd': 'releaseTranslate'});

  Future<void> releaseAll() => _call({'cmd': 'releaseAll'});

  Future<NativeRunResult> run({
    required String engine,
    String? unit,
    required Uint8List rgb,
    required int width,
    required int height,
    required bool scanMode,
    void Function(int done, int total)? progress,
  }) async {
    final response = await _call({
      'cmd': 'run',
      'engine': engine,
      'unit': unit,
      'rgb': TransferableTypedData.fromList([rgb]),
      'width': width,
      'height': height,
      'scanMode': scanMode,
    }, progress: progress);
    final data = response['data'] as Map;
    final image = data['image'];
    return NativeRunResult(
      data['json'] as String? ?? '',
      image is TransferableTypedData ? image.materialize().asUint8List() : null,
      data['width'] as int? ?? 0,
      data['height'] as int? ?? 0,
    );
  }

  Future<int> orient(String unit, Uint8List rgb, int width, int height) async {
    final response = await _call({
      'cmd': 'orient',
      'unit': unit,
      'rgb': TransferableTypedData.fromList([rgb]),
      'width': width,
      'height': height,
    });
    return (response['data'] as Map)['degrees'] as int? ?? 0;
  }

  Future<List<double>?> detect(String unit, Uint8List rgb, int width, int height) async {
    final response = await _call({
      'cmd': 'detect',
      'unit': unit,
      'rgb': TransferableTypedData.fromList([rgb]),
      'width': width,
      'height': height,
    });
    final quad = (response['data'] as Map)['quad'];
    return quad is List ? quad.cast<num>().map((e) => e.toDouble()).toList(growable: false) : null;
  }

  Future<List<double>?> detectLsd(Uint8List rgb, int width, int height) async {
    final response = await _call({
      'cmd': 'detectLsd',
      'rgb': TransferableTypedData.fromList([rgb]),
      'width': width,
      'height': height,
    });
    final quad = (response['data'] as Map)['quad'];
    return quad is List ? quad.cast<num>().map((e) => e.toDouble()).toList(growable: false) : null;
  }

  Future<Uint8List?> unwarp(String unit, Uint8List rgb, int width, int height) async {
    final response = await _call({
      'cmd': 'unwarp',
      'unit': unit,
      'rgb': TransferableTypedData.fromList([rgb]),
      'width': width,
      'height': height,
    });
    final image = (response['data'] as Map)['image'];
    return image is TransferableTypedData ? image.materialize().asUint8List() : null;
  }

  Future<Uint8List?> enhance(
      String unit, Uint8List rgb, int width, int height, String task) async {
    final response = await _call({
      'cmd': 'enhance',
      'unit': unit,
      'rgb': TransferableTypedData.fromList([rgb]),
      'width': width,
      'height': height,
      'task': task,
    });
    final image = (response['data'] as Map)['image'];
    return image is TransferableTypedData ? image.materialize().asUint8List() : null;
  }

  Future<Uint8List?> removeMoire(String unit, Uint8List rgb, int width, int height) async {
    final response = await _call({
      'cmd': 'removeMoire',
      'unit': unit,
      'rgb': TransferableTypedData.fromList([rgb]),
      'width': width,
      'height': height,
    });
    final image = (response['data'] as Map)['image'];
    return image is TransferableTypedData ? image.materialize().asUint8List() : null;
  }

  Future<NativeRunResult> runOcr({
    required Uint8List rgb,
    required int width,
    required int height,
    void Function(int done, int total)? progress,
  }) async {
    final response = await _call({
      'cmd': 'ocrRun',
      'rgb': TransferableTypedData.fromList([rgb]),
      'width': width,
      'height': height,
    }, progress: progress);
    final data = response['data'] as Map;
    final image = data['image'];
    return NativeRunResult(
      data['json'] as String? ?? '',
      image is TransferableTypedData ? image.materialize().asUint8List() : null,
      data['width'] as int? ?? 0,
      data['height'] as int? ?? 0,
    );
  }

  Future<String> translate(String text, String target, int maxTokens) async {
    final response = await _call({
      'cmd': 'translate',
      'text': text,
      'target': target,
      'maxTokens': maxTokens,
    });
    return (response['data'] as Map)['text'] as String? ?? '';
  }

  /// 标签 → 区域类型（text / heading / table / image …）。由共享核心给出，端上不维护第二份表。
  Future<String> regionType(String label) async {
    final response = await _call({'cmd': 'regionType', 'label': label});
    return (response['data'] as Map)['type'] as String? ?? 'text';
  }

  /// 引擎 isolate 本体。
  static Future<void> _engineMain(SendPort out) async {
    final inbox = ReceivePort();
    out.send({'type': 'ready', 'port': inbox.sendPort});

    final NativeEngine native;
    try {
      native = NativeEngine.open();
      native.installLog((level, message) => out.send({
            'type': 'log',
            'level': level,
            'message': message,
          }));
    } catch (error) {
      out.send({'type': 'log', 'level': 3, 'message': '原生库加载失败：$error'});
      // 保持 isolate 存活：后续命令统一回错误，调用方会收到可读异常而不是永久挂起。
      await for (final message in inbox) {
        if (message is! Map) continue;
        final id = message['id'] as int?;
        if (id == null) continue;
        out.send({'id': id, 'ok': false, 'error': '原生库加载失败：$error'});
      }
      return;
    }

    final scan = <String, Pointer<Void>>{};
    Pointer<Void>? recognize;
    Pointer<Void>? ocr;
    Pointer<Void>? translate;

    void releaseScanUnit(String unit) {
      final pointer = scan.remove(unit);
      if (pointer != null) native.destroyScan(pointer);
    }

    void releaseRecognize() {
      final pointer = recognize;
      if (pointer != null) native.destroyRecognize(pointer);
      recognize = null;
    }

    void releaseOcr() {
      final pointer = ocr;
      if (pointer != null) native.destroyOcr(pointer);
      ocr = null;
    }

    void releaseTranslate() {
      final pointer = translate;
      if (pointer != null) native.destroyTranslate(pointer);
      translate = null;
    }

    Uint8List materialize(Object? value) {
      if (value is TransferableTypedData) return value.materialize().asUint8List();
      if (value is Uint8List) return value;
      return Uint8List(0);
    }

    Pointer<Void> requireScan(String unit) {
      final pointer = scan[unit];
      if (pointer == null) throw NativeFailure('扫描单元「$unit」尚未加载。');
      return pointer;
    }

    await for (final message in inbox) {
      if (message is! Map) continue;
      final id = message['id'] as int?;
      final cmd = message['cmd'] as String?;
      if (id == null || cmd == null) continue;
      void replyOk([Object? data]) => out.send({'id': id, 'ok': true, 'data': data ?? const {}});
      void replyError(Object error) => out.send({'id': id, 'ok': false, 'error': '$error'});
      try {
        switch (cmd) {
          case 'capabilities':
            replyOk({
              'scan': native.scanEngineBuilt,
              'moire': native.moireBuilt,
              'lsd': native.lsdBuilt,
              'mlsd': native.mlsdBuilt,
              'layout': native.layoutBuilt,
              'orientation': native.orientationBuilt,
              'vlm': native.vlmBuilt,
              'ocr': native.ocrBuilt,
              'translate': native.translateBuilt,
              'presetName': native.presetName(),
              'presetVersion': native.presetVersion(),
              'pipelineVersion': native.pipelineVersion(),
            });
            break;
          case 'loadScan':
            final unit = message['unit'] as String? ?? '';
            releaseScanUnit(unit);
            final pointer = native.createScan(
              frame: message['frame'] as String?,
              frameScheme: message['frameScheme'] as int? ?? 0,
              orientation: message['orientation'] as String?,
              uvdoc: message['uvdoc'] as String?,
              docres: message['docres'] as String?,
              docresThreads: message['docresThreads'] as int? ?? 0,
              docresCoreML: message['docresCoreML'] as bool? ?? false,
              docresTile: message['docresTile'] as int? ?? 0,
              docresHalo: message['docresHalo'] as int? ?? 0,
              docresMemoryMB: message['docresMemoryMB'] as int? ?? 0,
            );
            final moire = message['moire'] as String?;
            if (moire != null && moire.isNotEmpty) {
              native.attachMoire(pointer, moire);
            }
            scan[unit] = pointer;
            replyOk({'unit': unit, 'moireInput': native.moireInputSize(pointer)});
            break;
          case 'releaseScan':
            for (final unit in (message['units'] as List? ?? const []).cast<String>()) {
              releaseScanUnit(unit);
            }
            replyOk();
            break;
          case 'loadRecognize':
            releaseRecognize();
            recognize = native.createRecognize(
              layout: message['layout'] as String?,
              vlm: message['vlm'] as String?,
              mmproj: message['mmproj'] as String?,
              family: message['family'] as int? ?? 0,
              maxNewTokens: message['maxNewTokens'] as int? ?? 2048,
              skipLayout: message['skipLayout'] as bool? ?? false,
              nCtx: message['nCtx'] as int? ?? 4096,
              nThreads: message['nThreads'] as int? ?? 4,
            );
            replyOk();
            break;
          case 'releaseRecognize':
            releaseRecognize();
            replyOk();
            break;
          case 'loadOcr':
            releaseOcr();
            final preset = Map<String, dynamic>.from(message['preset'] as Map? ?? const {});
            ocr = native.createOcr(
              layout: message['layout'] as String?,
              det: message['det'] as String? ?? '',
              rec: message['rec'] as String? ?? '',
              dict: message['dict'] as String? ?? '',
              seal: message['seal'] as String?,
              preset: OcrPresetValues(
                useLayoutDetection: preset['useLayoutDetection'] as bool? ?? true,
                layoutThreshold: (preset['layoutThreshold'] as num?)?.toDouble() ?? 0.35,
                layoutMergeMode: preset['layoutMergeMode'] as int? ?? 0,
                layoutUnclipRatio: (preset['layoutUnclipRatio'] as num?)?.toDouble() ?? 1.0,
                layoutNms: preset['layoutNms'] as bool? ?? true,
                detLimitSideLen: preset['detLimitSideLen'] as int? ?? 736,
                detLimitType: preset['detLimitType'] as int? ?? 0,
                detThresh: (preset['detThresh'] as num?)?.toDouble() ?? 0.3,
                detBoxThresh: (preset['detBoxThresh'] as num?)?.toDouble() ?? 0.6,
                detUnclipRatio: (preset['detUnclipRatio'] as num?)?.toDouble() ?? 1.5,
                detUseDilation: preset['detUseDilation'] as bool? ?? false,
                recBatchSize: preset['recBatchSize'] as int? ?? 6,
                recScoreThresh: (preset['recScoreThresh'] as num?)?.toDouble() ?? 0.0,
                useTableRecognition: preset['useTableRecognition'] as bool? ?? false,
                useFormulaRecognition: preset['useFormulaRecognition'] as bool? ?? false,
                useSealRecognition: preset['useSealRecognition'] as bool? ?? false,
                useChartRecognition: preset['useChartRecognition'] as bool? ?? false,
              ),
            );
            replyOk();
            break;
          case 'releaseOcr':
            releaseOcr();
            replyOk();
            break;
          case 'loadTranslate':
            releaseTranslate();
            translate = native.createTranslate(
              message['path'] as String? ?? '',
              nCtx: message['nCtx'] as int? ?? 4096,
              nThreads: message['nThreads'] as int? ?? 4,
            );
            replyOk();
            break;
          case 'releaseTranslate':
            releaseTranslate();
            replyOk();
            break;
          case 'releaseAll':
            for (final unit in scan.keys.toList()) {
              releaseScanUnit(unit);
            }
            releaseRecognize();
            releaseOcr();
            releaseTranslate();
            replyOk();
            break;
          case 'run':
            final rgb = materialize(message['rgb']);
            final width = message['width'] as int? ?? 0;
            final height = message['height'] as int? ?? 0;
            final scanMode = message['scanMode'] as bool? ?? true;
            final engineName = message['engine'] as String? ?? 'recognize';
            final result = engineName == 'ocr'
                ? native.runOcr(engine: ocr!, rgb: rgb, width: width, height: height)
                : native.run(
                    engine: recognize!,
                    rgb: rgb,
                    width: width,
                    height: height,
                    scanMode: scanMode,
                  );
            replyOk({
              'json': result.json,
              'image': result.image == null ? null : TransferableTypedData.fromList([result.image!]),
              'width': result.width,
              'height': result.height,
            });
            break;
          case 'orient':
            final rgb = materialize(message['rgb']);
            final degrees = native.orient(requireScan(message['unit'] as String? ?? 'geometry'),
                rgb, message['width'] as int? ?? 0, message['height'] as int? ?? 0);
            replyOk({'degrees': degrees});
            break;
          case 'detect':
            final rgb = materialize(message['rgb']);
            final quad = native.detect(requireScan(message['unit'] as String? ?? 'frame'), rgb,
                message['width'] as int? ?? 0, message['height'] as int? ?? 0);
            replyOk({'quad': quad});
            break;
          case 'detectLsd':
            final rgb = materialize(message['rgb']);
            final quad =
                native.detectLsd(rgb, message['width'] as int? ?? 0, message['height'] as int? ?? 0);
            replyOk({'quad': quad});
            break;
          case 'unwarp':
            final rgb = materialize(message['rgb']);
            final image = native.unwarp(requireScan(message['unit'] as String? ?? 'geometry'), rgb,
                message['width'] as int? ?? 0, message['height'] as int? ?? 0);
            replyOk({'image': image == null ? null : TransferableTypedData.fromList([image])});
            break;
          case 'enhance':
            final rgb = materialize(message['rgb']);
            final image = native.enhance(
              requireScan(message['unit'] as String? ?? 'enhance'),
              rgb,
              message['width'] as int? ?? 0,
              message['height'] as int? ?? 0,
              message['task'] as String? ?? 'appearance',
              cancelled: () => false,
            );
            replyOk({'image': image == null ? null : TransferableTypedData.fromList([image])});
            break;
          case 'removeMoire':
            final rgb = materialize(message['rgb']);
            final image = native.removeMoire(
              requireScan(message['unit'] as String? ?? 'moire'),
              rgb,
              message['width'] as int? ?? 0,
              message['height'] as int? ?? 0,
              cancelled: () => false,
            );
            replyOk({'image': image == null ? null : TransferableTypedData.fromList([image])});
            break;
          case 'ocrRun':
            final rgb = materialize(message['rgb']);
            final result = native.runOcr(
              engine: ocr!,
              rgb: rgb,
              width: message['width'] as int? ?? 0,
              height: message['height'] as int? ?? 0,
            );
            replyOk({
              'json': result.json,
              'image': result.image == null ? null : TransferableTypedData.fromList([result.image!]),
              'width': result.width,
              'height': result.height,
            });
            break;
          case 'translate':
            final text = native.translate(
              translate!,
              message['text'] as String? ?? '',
              message['target'] as String? ?? 'Chinese',
              message['maxTokens'] as int? ?? 2048,
            );
            replyOk({'text': text});
            break;
          case 'regionType':
            replyOk({'type': native.regionType(message['label'] as String? ?? '')});
            break;
          default:
            replyError('未知命令：$cmd');
        }
      } catch (error) {
        replyError(error);
      }
    }
  }
}
