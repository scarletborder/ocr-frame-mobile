import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'engine_service.dart';
import 'presets.dart';
import 'translation_language.dart';

enum ModelStage {
  scan('拍摄与图像处理', 1),
  recognize('版面与文字识别', 2),
  ocrRecognize('版面与文字识别', 2),
  translate('翻译', 3);

  const ModelStage(this.title, this.displayStage);
  final String title;
  final int displayStage;
}

enum ModelSlot {
  docaligner('文档边缘检测 · docaligner', '四角点热力图模型：256×256 输入直接回归四个角点，轻量但对小目标不敏感。', 'onnx', ModelStage.scan),
  mlsd('文档边缘检测 · M-LSD', '线段检测模型：tiny / large、320 / 512、fp16 / fp32 都能直接用，端上拟合成四边形。', 'onnx', ModelStage.scan),
  demoire('去除摩尔纹', '去摩尔纹（Moire-Zero · MZNet）：清掉翻拍屏幕、印刷网点产生的高频条纹；检测方案可选 MZNet Core ML（.mlpackage）或 MZNet ONNX（.onnx），可选。', 'onnx', ModelStage.scan),
  orientation('方向纠正', '自动判断 0/90/180/270，把倒置或侧放的页面转正。', 'onnx', ModelStage.scan),
  uvdoc('曲面展平', '把卷曲、弯曲的书页展平成平面，减少文字扭曲。', 'onnx', ModelStage.scan),
  docres('图像增强', '图像增强：一个模型切换提示词，实现增白、去阴影、去模糊。', 'onnx', ModelStage.scan),
  layout('版面分析', '检测版面区域（标题、正文、表格、公式等），决定识别顺序。', 'onnx', ModelStage.recognize),
  vlm('OCR 识别', '逐块识别文字内容，生成整页 Markdown。', 'gguf', ModelStage.recognize),
  ocrLayout('版面区域检测', '检测标题、正文、表格、公式等区域，给文本行贴标签并排阅读顺序；不装也能整页识别。', 'onnx', ModelStage.ocrRecognize),
  ocrDet('文本检测', '逐行检测文本位置（DB 检测），是传统 OCR 线的必需模型。', 'onnx', ModelStage.ocrRecognize),
  ocrRec('文本识别', '把每一行文本图转成文字（CTC 识别），是传统 OCR 线的必需模型。', 'onnx', ModelStage.ocrRecognize),
  ocrRecDict('识别字符表', '文本识别模型的字符表（ppocr_keys_v1.txt / ppocrv5_dict.txt），必须与识别模型配套。', 'txt', ModelStage.ocrRecognize),
  ocrTable('表格结构识别', '把表格区域还原成结构化 HTML；该子产线尚未实装，开启后只记日志并跳过。', 'onnx', ModelStage.ocrRecognize),
  ocrFormula('公式识别', '把公式区域转成 LaTeX；该子产线尚未实装，开启后只记日志并跳过。', 'onnx', ModelStage.ocrRecognize),
  ocrSeal('印章文本检测', '检测印章内的文字并识别，需要单独的印章检测模型。', 'onnx', ModelStage.ocrRecognize),
  ocrChart('图表解析', '把图表转成表格；该子产线尚未实装，开启后只记日志并跳过。', 'onnx', ModelStage.ocrRecognize),
  translation('翻译', '把识别结果逐块译成所选目标语言；与识别模型互斥驻留。', 'gguf', ModelStage.translate);

  const ModelSlot(this.title, this.purpose, this.fileExtension, this.stage);
  final String title;
  final String purpose;
  final String fileExtension;
  final ModelStage stage;

  bool get isRequired => const {
        ModelSlot.layout,
        ModelSlot.vlm,
        ModelSlot.ocrDet,
        ModelSlot.ocrRec,
        ModelSlot.ocrRecDict,
      }.contains(this);

  RecognizeScheme? get line => switch (this) {
        ModelSlot.layout || ModelSlot.vlm => RecognizeScheme.vl,
        ModelSlot.ocrLayout ||
        ModelSlot.ocrDet ||
        ModelSlot.ocrRec ||
        ModelSlot.ocrRecDict ||
        ModelSlot.ocrTable ||
        ModelSlot.ocrFormula ||
        ModelSlot.ocrSeal ||
        ModelSlot.ocrChart =>
          RecognizeScheme.ocr,
        _ => null,
      };
}

class ModelStore extends ChangeNotifier {
  ModelStore._();
  static final ModelStore instance = ModelStore._();

  SharedPreferences? _prefs;
  Directory? _modelsDir;

  String? docalignerName;
  String? mlsdName;
  String? demoireName;
  String? demoireOnnxName;
  MoireScheme demoireScheme = MoireScheme.onnx;
  bool demoireEnabled = true;
  String? orientationName;
  String? uvdocName;
  bool orientationEnabled = true;
  bool uvdocEnabled = true;
  String? docresName;
  DocResTile docresTile = DocResTile.automatic;
  int docresMemoryMB = 4096;
  int docresThreads = 4;
  // iOS 上 DocRes 可走 Core ML（Neural Engine / GPU）；Android 没有 Core ML，
  // 这里恒为 false（UI 会置灰并提示走 QNN / NNAPI / CPU）。
  bool docresUseCoreML = Platform.isIOS;

  final Map<String, String> _recognizeModels = {};
  final Map<RecognizeScheme, RecognizePresetConfig> _recognizeConfigs = {};
  final Map<ModelSlot, String> _ocrModelNames = {};
  /// 每个槽位 / 识别角色各自的历史模型引用名（最新在前，全部指向 Models/ 内文件）。
  final Map<String, List<String>> _modelHistory = {};
  static const String _historyStoreKey = 'models.history.v1';

  RecognizeScheme recognizeScheme = RecognizeScheme.vl;
  OcrPreset ocrPreset = OcrPreset();
  CaptureFrameMode captureFrameMode = CaptureFrameMode.none;
  VLMEngineMode mode = VLMEngineMode.local;
  String remoteBaseURL = 'http://192.168.1.10:8118/v1';
  String translationTargetCode = TranslationLanguage.fallbackCode;
  String? translationName;

  bool _loaded = false;
  bool get isLoaded => _loaded;

  Directory get modelsDirectory => _modelsDir!;

  Future<void> load() async {
    if (_loaded) return;
    _prefs = await SharedPreferences.getInstance();
    final docs = await getApplicationDocumentsDirectory();
    _modelsDir = Directory(p.join(docs.path, 'Models'));
    if (!await _modelsDir!.exists()) await _modelsDir!.create(recursive: true);

    final prefs = _prefs!;
    await _loadHistory();
    docalignerName = prefs.getString('models.docaligner');
    mlsdName = prefs.getString('models.mlsd');
    demoireName = prefs.getString('models.demoire');
    demoireOnnxName = prefs.getString('models.demoire.onnx');
    demoireScheme = MoireScheme.values.firstWhere(
      (v) => v.name == prefs.getString('scan.demoire.scheme'),
      orElse: () => MoireScheme.onnx,
    );
    if (!demoireScheme.availableOnThisPlatform) demoireScheme = MoireScheme.onnx;
    demoireEnabled = prefs.getBool('scan.demoire.enabled') ?? true;
    orientationName = prefs.getString('models.orientation');
    uvdocName = prefs.getString('models.uvdoc');
    orientationEnabled = prefs.getBool('scan.orientation.enabled') ?? true;
    uvdocEnabled = prefs.getBool('scan.uvdoc.enabled') ?? true;
    docresName = prefs.getString('models.docres');
    translationName = prefs.getString('models.translation');
    captureFrameMode = CaptureFrameMode.values.firstWhere(
      (v) => v.name == prefs.getString('capture.frameMode'),
      orElse: () => CaptureFrameMode.none,
    );
    if (!captureFrameMode.availableOnThisPlatform) captureFrameMode = CaptureFrameMode.none;
    docresTile = DocResTile.values.firstWhere(
      (v) => v.rawValue == prefs.getInt('enhance.docres.tile'),
      orElse: () => DocResTile.automatic,
    );
    docresMemoryMB = prefs.getInt('enhance.docres.memoryMB') ?? 4096;
    docresThreads = prefs.getInt('enhance.docres.threads') ?? 4;
    docresUseCoreML = Platform.isIOS && (prefs.getBool('enhance.docres.coreml') ?? true);
    mode = VLMEngineMode.local; // Android 远程回调受 FFI 同步限制，固定本地。
    remoteBaseURL = prefs.getString('engine.vlm.remoteURL') ?? remoteBaseURL;
    translationTargetCode = prefs.getString('translate.target') ?? TranslationLanguage.fallbackCode;
    recognizeScheme = RecognizeScheme.values.firstWhere(
      (v) => v.name == prefs.getString('recognize.scheme'),
      orElse: () => RecognizeScheme.vl,
    );
    final ocrJson = prefs.getString('ocr.preset.v1');
    if (ocrJson != null) {
      try {
        ocrPreset = OcrPreset.fromJson(jsonDecode(ocrJson) as Map<String, dynamic>);
      } catch (_) {}
    }
    for (final scheme in RecognizeScheme.values.where((s) => s.isVLLine)) {
      for (final role in RecognizeModelRole.values) {
        final value = prefs.getString('models.${scheme.name}.${role.name}');
        if (value != null) _recognizeModels['${scheme.name}.${role.name}'] = value;
      }
      final config = prefs.getString('recognize.${scheme.name}.config');
      if (config != null) {
        try {
          _recognizeConfigs[scheme] =
              RecognizePresetConfig.fromJson(jsonDecode(config) as Map<String, dynamic>);
        } catch (_) {}
      }
      _recognizeConfigs.putIfAbsent(scheme, () => RecognizePresetConfig.defaults(scheme));
    }
    for (final slot in ModelSlot.values.where((s) => s.line == RecognizeScheme.ocr)) {
      final value = prefs.getString('models.ocr.${slot.name}');
      if (value != null) _ocrModelNames[slot] = value;
    }
    clearMissingFiles();
    await rescanLooseModels();
    _loaded = true;
    notifyListeners();
  }

  // MARK: - 槽位读取

  String? get activeDemoireName => switch (demoireScheme) {
        MoireScheme.coreML => demoireName,
        MoireScheme.onnx => demoireOnnxName,
      };

  String? pathForName(String? name) {
    if (name == null || name.isEmpty || _modelsDir == null) return null;
    final file = File(p.join(_modelsDir!.path, name));
    return file.existsSync() ? file.path : null;
  }

  String? get activeDemoirePath => pathForName(activeDemoireName);
  String? get docalignerPath => pathForName(docalignerName);
  String? get mlsdPath => pathForName(mlsdName);
  String? get orientationPath => pathForName(orientationName);
  String? get uvdocPath => pathForName(uvdocName);
  String? get docresPath => pathForName(docresName);
  String? get translationPath => pathForName(translationName);

  String? fileName(ModelSlot slot) => switch (slot) {
        ModelSlot.docaligner => docalignerName,
        ModelSlot.mlsd => mlsdName,
        ModelSlot.demoire => activeDemoireName,
        ModelSlot.orientation => orientationName,
        ModelSlot.uvdoc => uvdocName,
        ModelSlot.docres => docresName,
        ModelSlot.layout => recognizeName(recognizeScheme, RecognizeModelRole.layout),
        ModelSlot.vlm => recognizeName(recognizeScheme, RecognizeModelRole.vlm),
        ModelSlot.translation => translationName,
        _ => _ocrModelNames[slot],
      };

  bool hasFile(ModelSlot slot) => pathForName(fileName(slot)) != null;

  // MARK: - 槽位历史

  String _historyKeyForSlot(ModelSlot slot, {MoireScheme? scheme}) {
    if (slot == ModelSlot.demoire) {
      final resolved = scheme ?? demoireScheme;
      return 'demoire.${resolved.name}';
    }
    if (slot == ModelSlot.layout) {
      return _historyKeyForRecognize(recognizeScheme, RecognizeModelRole.layout);
    }
    if (slot == ModelSlot.vlm) {
      return _historyKeyForRecognize(recognizeScheme, RecognizeModelRole.vlm);
    }
    return 'slot.${slot.name}';
  }

  String _historyKeyForRecognize(RecognizeScheme scheme, RecognizeModelRole role) =>
      'recognize.${scheme.name}.${role.name}';

  List<String> historyForSlot(ModelSlot slot, {MoireScheme? scheme}) {
    if (slot == ModelSlot.demoire) {
      return List<String>.unmodifiable(
        _modelHistory[_historyKeyForSlot(slot, scheme: scheme)] ?? const <String>[],
      );
    }
    if (slot == ModelSlot.layout) {
      return historyForRecognize(recognizeScheme, RecognizeModelRole.layout);
    }
    if (slot == ModelSlot.vlm) {
      return historyForRecognize(recognizeScheme, RecognizeModelRole.vlm);
    }
    return List<String>.unmodifiable(
      _modelHistory[_historyKeyForSlot(slot)] ?? const <String>[],
    );
  }

  List<String> historyForRecognize(RecognizeScheme scheme, RecognizeModelRole role) =>
      List<String>.unmodifiable(
        _modelHistory[_historyKeyForRecognize(scheme, role)] ?? const <String>[],
      );

  bool modelExists(String name) => pathForName(name) != null;

  /// 重新选中某个槽位的历史模型：不复制文件，只切回 Models/ 中的引用。
  Future<void> selectHistoryForSlot(ModelSlot slot, String name, {MoireScheme? scheme}) async {
    if (pathForName(name) == null) return;
    if (slot == ModelSlot.demoire) {
      final resolved = scheme ?? demoireScheme;
      if (resolved == MoireScheme.coreML) {
        demoireName = name;
        await _prefs?.setString('models.demoire', name);
      } else {
        demoireOnnxName = name;
        await _prefs?.setString('models.demoire.onnx', name);
      }
      await setDemoireScheme(resolved);
      await _recordHistory(name, _historyKeyForSlot(slot, scheme: resolved));
      notifyListeners();
      return;
    }
    if (slot == ModelSlot.layout || slot == ModelSlot.vlm) {
      final role = slot == ModelSlot.layout ? RecognizeModelRole.layout : RecognizeModelRole.vlm;
      await selectHistoryForRecognize(recognizeScheme, role, name);
      return;
    }
    switch (slot) {
      case ModelSlot.docaligner:
        docalignerName = name;
        await _prefs?.setString('models.docaligner', name);
      case ModelSlot.mlsd:
        mlsdName = name;
        await _prefs?.setString('models.mlsd', name);
      case ModelSlot.orientation:
        orientationName = name;
        await _prefs?.setString('models.orientation', name);
      case ModelSlot.uvdoc:
        uvdocName = name;
        await _prefs?.setString('models.uvdoc', name);
      case ModelSlot.docres:
        docresName = name;
        await _prefs?.setString('models.docres', name);
      case ModelSlot.translation:
        translationName = name;
        await _prefs?.setString('models.translation', name);
      default:
        if (slot.line == RecognizeScheme.ocr) {
          _ocrModelNames[slot] = name;
          await _prefs?.setString('models.ocr.${slot.name}', name);
        }
    }
    await _recordHistory(name, _historyKeyForSlot(slot));
    notifyListeners();
  }

  Future<void> selectHistoryForRecognize(
    RecognizeScheme scheme,
    RecognizeModelRole role,
    String name,
  ) async {
    if (pathForName(name) == null) return;
    _recognizeModels['${scheme.name}.${role.name}'] = name;
    await _prefs?.setString('models.${scheme.name}.${role.name}', name);
    await _recordHistory(name, _historyKeyForRecognize(scheme, role));
    if (role == RecognizeModelRole.vlm) await autoDetectMMProj(scheme);
    notifyListeners();
  }

  Future<void> _loadHistory() async {
    final raw = _prefs?.getString(_historyStoreKey);
    if (raw == null || raw.isEmpty) return;
    try {
      final decoded = jsonDecode(raw);
      if (decoded is! Map) return;
      final loaded = <String, List<String>>{};
      decoded.forEach((key, value) {
        if (key is! String || value is! List) return;
        final seen = <String>{};
        final list = value.whereType<String>().where((name) => name.isNotEmpty && seen.add(name)).toList();
        if (list.isNotEmpty) loaded[key] = list;
      });
      _modelHistory
        ..clear()
        ..addAll(loaded);
    } catch (_) {}
  }

  Future<void> _persistHistory() async {
    await _prefs?.setString(_historyStoreKey, jsonEncode(_modelHistory));
  }

  Future<void> _recordHistory(String? name, String key) async {
    if (name == null || name.isEmpty) return;
    final list = List<String>.of(_modelHistory[key] ?? const <String>[]);
    list.removeWhere((item) => item == name);
    list.insert(0, name);
    _modelHistory[key] = list;
    await _persistHistory();
  }

  void _seedHistoryEntry(String name, String key) {
    if (name.isEmpty) return;
    final list = List<String>.of(_modelHistory[key] ?? const <String>[]);
    list.removeWhere((item) => item == name);
    list.insert(0, name);
    _modelHistory[key] = list;
  }

  /// 启动或扫描后把当前槽位选择补进历史，兼容升级前已经选好的模型。
  Future<void> _seedHistoryWithCurrentModels() async {
    for (final slot in ModelSlot.values) {
      if (slot == ModelSlot.demoire) {
        if (demoireName != null) {
          _seedHistoryEntry(demoireName!, _historyKeyForSlot(slot, scheme: MoireScheme.coreML));
        }
        if (demoireOnnxName != null) {
          _seedHistoryEntry(demoireOnnxName!, _historyKeyForSlot(slot, scheme: MoireScheme.onnx));
        }
      } else if (slot == ModelSlot.layout || slot == ModelSlot.vlm) {
        continue;
      } else {
        final name = fileName(slot);
        if (name != null) _seedHistoryEntry(name, _historyKeyForSlot(slot));
      }
    }
    for (final scheme in RecognizeScheme.values.where((s) => s.isVLLine)) {
      for (final role in RecognizeModelRole.values) {
        final name = recognizeName(scheme, role);
        if (name != null) _seedHistoryEntry(name, _historyKeyForRecognize(scheme, role));
      }
    }
    await _persistHistory();
  }

  String? recognizeName(RecognizeScheme scheme, RecognizeModelRole role) =>
      _recognizeModels['${scheme.name}.${role.name}'];
  String? recognizePath(RecognizeScheme scheme, RecognizeModelRole role) =>
      pathForName(recognizeName(scheme, role));
  bool hasRecognizeFile(RecognizeScheme scheme, RecognizeModelRole role) =>
      recognizePath(scheme, role) != null;

  String? ocrPath(ModelSlot slot) => pathForName(_ocrModelNames[slot]);

  RecognizePresetConfig config(RecognizeScheme scheme) =>
      _recognizeConfigs[scheme] ?? RecognizePresetConfig.defaults(scheme);

  int get maxNewTokens => config(recognizeScheme).maxNewTokens;

  bool get skipLayout => config(recognizeScheme).skipLayout;

  String? get layoutURL => recognizePath(recognizeScheme, RecognizeModelRole.layout);

  String? get vlmURL => recognizePath(recognizeScheme, RecognizeModelRole.vlm);

  String? get mmprojURL => recognizePath(recognizeScheme, RecognizeModelRole.mmproj);

  String? get layoutName => recognizeName(recognizeScheme, RecognizeModelRole.layout);

  String? get vlmName => recognizeName(recognizeScheme, RecognizeModelRole.vlm);

  String? get mmprojName => recognizeName(recognizeScheme, RecognizeModelRole.mmproj);

  String? get ocrLayoutURL => ocrPath(ModelSlot.ocrLayout);

  String? get ocrDetURL => ocrPath(ModelSlot.ocrDet);

  String? get ocrRecURL => ocrPath(ModelSlot.ocrRec);

  String? get ocrRecDictURL => ocrPath(ModelSlot.ocrRecDict);

  String? get ocrSealURL => ocrPath(ModelSlot.ocrSeal);

  TranslationLanguage get translationTargetLanguage =>
      TranslationLanguage.byCode(translationTargetCode) ?? TranslationLanguage.fallback();

  Future<void> setMode(VLMEngineMode value) async {
    if (!value.availableOnThisPlatform) return;
    mode = value;
    await _prefs?.setString('engine.vlm.mode', value.name);
    notifyListeners();
  }

  Future<void> saveRemoteURL() async {
    await _prefs?.setString('engine.vlm.remoteURL', remoteBaseURL);
    notifyListeners();
  }

  /// iOS 上允许 DocRes 走 Core ML；Android 没有 Core ML，开关保持关闭。
  /// 返回是否真正采纳了该值（UI 据此提示）。
  bool setDocResUseCoreML(bool value) {
    if (!Platform.isIOS) {
      docresUseCoreML = false;
      return false;
    }
    if (docresUseCoreML == value) return true;
    docresUseCoreML = value;
    _prefs?.setBool('enhance.docres.coreml', value);
    notifyListeners();
    return true;
  }

  /// PaddleX 官方导出的 ONNX 可能没有扩展名（如 `PaddlePP-DocLayoutV4_onnx`）。
  /// 按文件头识别后统一落地为 `.onnx`，否则槽位归位与文件体检都会跳过它。
  static bool looksLikeOnnx(File file) {
    if (p.extension(file.path).isNotEmpty) return false;
    if (!p.basename(file.path).toLowerCase().contains('onnx')) return false;
    try {
      if (file.lengthSync() < 1024) return false;
      final handle = file.openSync();
      try {
        handle.setPositionSync(0);
        final head = handle.readSync(2);
        return head.length == 2 && head[0] == 0x08;
      } finally {
        handle.closeSync();
      }
    } catch (_) {
      return false;
    }
  }

  static String canonicalOnnxName(File file) =>
      looksLikeOnnx(file) ? '${p.basename(file.path)}.onnx' : p.basename(file.path);

  static bool isDocLayoutV4Name(String name) {
    final lower = name.toLowerCase();
    return lower.contains('layout') &&
        (lower.contains('v4') || lower.contains('doclayoutv4') || lower.contains('layoutv4'));
  }

  static bool isDocLayoutV3Name(String name) {
    final lower = name.toLowerCase();
    return lower.contains('layout') &&
        (lower.contains('v3') || lower.contains('doclayoutv3') || lower.contains('layoutv3'));
  }

  String? validationProblem(String? name) {
    if (name == null || name.isEmpty) return null;
    final path = pathForName(name);
    if (path == null) return '$name 不在 Models 目录里或没有读取权限，请在「模型文件」里重新选择。';
    final file = File(path);
    final size = file.lengthSync();
    if (size <= 0) return '$name 是空文件（0 字节），文件可能还在下载或传输被中断。';
    var ext = p.extension(path).toLowerCase();
    if (ext.isEmpty && looksLikeOnnx(file)) ext = '.onnx';
    final head = file.openSync()..setPositionSync(0);
    final bytes = head.readSync(8);
    head.closeSync();
    switch (ext) {
      case '.onnx':
        if (size < 1024 || bytes.isEmpty || bytes[0] != 0x08) {
          return '$name（${sizeText(size)}）不是有效的 ONNX 模型：可能导出的是 .pdmodel / .pdiparams 却改了扩展名，或文件传输不完整。';
        }
      case '.gguf':
        if (bytes.length < 4 || String.fromCharCodes(bytes.take(4)) != 'GGUF') {
          return '$name（${sizeText(size)}）不是有效的 GGUF 权重（文件头不是 GGUF）。';
        }
      case '.txt':
        if (size < 16) return '$name（${sizeText(size)}）字符表太小，请确认导出的是完整字典。';
      case '.mlpackage':
        return '$name 是 Core ML 模型包，Android 版不支持；请改用 MZNet ONNX（.onnx）。';
    }
    return null;
  }

  String sizeText(int bytes) {
    if (bytes < 1024) return '$bytes 字节';
    return '${(bytes / (1024 * 1024)).toStringAsFixed(1)} MB';
  }

  // MARK: - 设置

  Future<void> setRecognizeScheme(RecognizeScheme value) async {
    if (value == recognizeScheme) return;
    recognizeScheme = value;
    await _prefs?.setString('recognize.scheme', value.name);
    notifyListeners();
  }

  Future<void> setCaptureFrameMode(CaptureFrameMode value) async {
    if (!value.availableOnThisPlatform) return;
    captureFrameMode = value;
    await _prefs?.setString('capture.frameMode', value.name);
    notifyListeners();
  }

  Future<void> setDemoireScheme(MoireScheme value) async {
    if (!value.availableOnThisPlatform || value == demoireScheme) return;
    demoireScheme = value;
    await _prefs?.setString('scan.demoire.scheme', value.name);
    notifyListeners();
  }

  Future<void> setDemoireEnabled(bool value) async {
    demoireEnabled = value;
    await _prefs?.setBool('scan.demoire.enabled', value);
    notifyListeners();
  }

  Future<void> setOrientationEnabled(bool value) async {
    orientationEnabled = value;
    await _prefs?.setBool('scan.orientation.enabled', value);
    notifyListeners();
  }

  Future<void> setUvdocEnabled(bool value) async {
    uvdocEnabled = value;
    await _prefs?.setBool('scan.uvdoc.enabled', value);
    notifyListeners();
  }

  Future<void> setDocResTile(DocResTile value) async {
    docresTile = value;
    await _prefs?.setInt('enhance.docres.tile', value.rawValue);
    notifyListeners();
  }

  Future<void> setDocResMemoryMB(int value) async {
    docresMemoryMB = value.clamp(512, 4096);
    await _prefs?.setInt('enhance.docres.memoryMB', docresMemoryMB);
    notifyListeners();
  }

  Future<void> setDocResThreads(int value) async {
    docresThreads = value.clamp(2, 8);
    await _prefs?.setInt('enhance.docres.threads', docresThreads);
    notifyListeners();
  }

  Future<void> setOcrPreset(OcrPreset value) async {
    ocrPreset = value;
    await _prefs?.setString('ocr.preset.v1', jsonEncode(value.toJson()));
    notifyListeners();
  }

  Future<void> updateOcrPreset(void Function(OcrPreset value) mutate) async {
    final copy = ocrPreset.copy();
    mutate(copy);
    await setOcrPreset(copy);
  }

  Future<void> setConfig(RecognizeScheme scheme, RecognizePresetConfig value) async {
    _recognizeConfigs[scheme] = value;
    await _prefs?.setString('recognize.${scheme.name}.config', jsonEncode(value.toJson()));
    notifyListeners();
  }

  Future<void> setMaxNewTokens(OcrMaxNewTokens value) =>
      setConfig(recognizeScheme, RecognizePresetConfig(
        maxNewTokens: value.value,
        skipLayout: config(recognizeScheme).skipLayout,
      ));

  Future<void> setSkipLayout(bool value) {
    final scheme = recognizeScheme;
    return setConfig(scheme, RecognizePresetConfig(
      maxNewTokens: config(scheme).maxNewTokens,
      skipLayout: value,
    ));
  }

  Future<void> setTranslationTarget(TranslationLanguage value) async {
    translationTargetCode = value.code;
    await _prefs?.setString('translate.target', value.code);
    notifyListeners();
  }

  // MARK: - 导入 / 清理

  /// 把模型复制进 Models/ 并返回槽位保存的**引用名**（可能是相对路径）。
  /// 同名但大小不同的模型不覆盖旧文件，而是另存为新引用，避免一个预设换模型时
  /// 把其它预设正在引用的文件一起改掉；带外部权重的 ONNX 放进独立子目录以保留原名。
  Future<String> _storeModelFile(File source, List<File> companions) async {
    final canonical = canonicalOnnxName(source);
    final existing = File(p.join(_modelsDir!.path, canonical));
    var stored = canonical;
    var dir = _modelsDir!;
    if (existing.existsSync() && existing.lengthSync() != source.lengthSync()) {
      final hasExternal = companions.isNotEmpty || externalDataFiles(source).isNotEmpty;
      final token = DateTime.now().microsecondsSinceEpoch.toRadixString(16).padLeft(8, '0');
      if (hasExternal) {
        stored = '$token/$canonical';
        dir = Directory(p.join(_modelsDir!.path, token));
        await dir.create(recursive: true);
      } else {
        final ext = p.extension(canonical);
        final stem = p.basenameWithoutExtension(canonical);
        stored = ext.isEmpty ? '$canonical-$token' : '$stem-$token$ext';
      }
    }
    final destination = File(p.join(_modelsDir!.path, stored));
    await source.copy(destination.path);
    for (final companion in companions) {
      await companion.copy(p.join(dir.path, p.basename(companion.path)));
    }
    return stored;
  }

  Future<void> importFile(File source, ModelSlot slot,
      {MoireScheme? scheme,
      RecognizeScheme? targetScheme,
      List<File> companions = const []}) async {
    final fileName = await _storeModelFile(source, companions);
    final problem = validationProblem(fileName);
    if (problem != null) {
      try {
        await File(p.join(_modelsDir!.path, fileName)).delete();
      } catch (_) {}
      throw Exception(problem);
    }
    switch (slot) {
      case ModelSlot.docaligner:
        docalignerName = fileName;
        await _prefs?.setString('models.docaligner', fileName);
        await _recordHistory(fileName, _historyKeyForSlot(slot));
      case ModelSlot.mlsd:
        mlsdName = fileName;
        await _prefs?.setString('models.mlsd', fileName);
        await _recordHistory(fileName, _historyKeyForSlot(slot));
      case ModelSlot.demoire:
        final resolved = scheme ?? (p.extension(fileName).toLowerCase() == '.onnx' ? MoireScheme.onnx : MoireScheme.coreML);
        if (resolved == MoireScheme.coreML) {
          throw Exception('Android 版不支持 Core ML .mlpackage，请选择 MZNet ONNX（.onnx）。');
        }
        demoireOnnxName = fileName;
        demoireScheme = MoireScheme.onnx;
        await _prefs?.setString('models.demoire.onnx', fileName);
        await _prefs?.setString('scan.demoire.scheme', MoireScheme.onnx.name);
        await _recordHistory(fileName, _historyKeyForSlot(slot, scheme: resolved));
      case ModelSlot.orientation:
        orientationName = fileName;
        await _prefs?.setString('models.orientation', fileName);
        await _recordHistory(fileName, _historyKeyForSlot(slot));
      case ModelSlot.uvdoc:
        uvdocName = fileName;
        await _prefs?.setString('models.uvdoc', fileName);
        await _recordHistory(fileName, _historyKeyForSlot(slot));
      case ModelSlot.docres:
        docresName = fileName;
        await _prefs?.setString('models.docres', fileName);
        await _recordHistory(fileName, _historyKeyForSlot(slot));
      case ModelSlot.layout:
      case ModelSlot.vlm:
        final role = slot == ModelSlot.layout ? RecognizeModelRole.layout : RecognizeModelRole.vlm;
        final target = targetScheme ?? recognizeScheme;
        _recognizeModels['${target.name}.${role.name}'] = fileName;
        await _prefs?.setString('models.${target.name}.${role.name}', fileName);
        await _recordHistory(fileName, _historyKeyForRecognize(target, role));
        if (role == RecognizeModelRole.vlm) await autoDetectMMProj(target);
      case ModelSlot.translation:
        translationName = fileName;
        await _prefs?.setString('models.translation', fileName);
        await _recordHistory(fileName, _historyKeyForSlot(slot));
      default:
        if (slot.line == RecognizeScheme.ocr) {
          _ocrModelNames[slot] = fileName;
          await _prefs?.setString('models.ocr.${slot.name}', fileName);
          await _recordHistory(fileName, _historyKeyForSlot(slot));
        }
    }
    notifyListeners();
  }

  Future<void> importRecognizeFile(
    File source,
    RecognizeScheme scheme,
    RecognizeModelRole role, {
    List<File> companions = const [],
  }) async {
    final fileName = await _storeModelFile(source, companions);
    final problem = validationProblem(fileName);
    if (problem != null) {
      try {
        await File(p.join(_modelsDir!.path, fileName)).delete();
      } catch (_) {}
      throw Exception(problem);
    }
    _recognizeModels['${scheme.name}.${role.name}'] = fileName;
    await _prefs?.setString('models.${scheme.name}.${role.name}', fileName);
    await _recordHistory(fileName, _historyKeyForRecognize(scheme, role));
    if (role == RecognizeModelRole.vlm) await autoDetectMMProj(scheme);
    notifyListeners();
  }

  Future<void> autoDetectMMProj(RecognizeScheme scheme) async {
    final vlm = recognizePath(scheme, RecognizeModelRole.vlm);
    if (vlm == null) return;
    final vlmFile = File(vlm);
    final vlmStem = p.basenameWithoutExtension(vlm).toLowerCase();
    final dirs = <Directory>[vlmFile.parent, _modelsDir!];
    final seen = <String>{};
    final files = <File>[];
    for (final directory in dirs) {
      if (!directory.existsSync()) continue;
      for (final file in directory.listSync().whereType<File>()) {
        if (!seen.add(file.path)) continue;
        final lower = p.basename(file.path).toLowerCase();
        if (lower.endsWith('.gguf') && (lower.contains('mmproj') || lower.contains('mm_proj'))) {
          files.add(file);
        }
      }
    }
    if (files.isEmpty) return;
    final token = scheme.familyToken;
    final others = ['dots', 'surya', 'nuqta', 'paddle'];
    File? match;
    // 同一族有多个版本（例如原版 / SFT）时，优先匹配主权重同名的投影器。
    for (final file in files) {
      final lower = p.basename(file.path).toLowerCase();
      if (lower == '$vlmStem-mmproj.gguf' || lower.startsWith('$vlmStem-')) {
        match = file;
        break;
      }
    }
    if (match == null) {
      for (final file in files) {
        final lower = p.basename(file.path).toLowerCase();
        if (token != null && lower.contains(token)) {
          match = file;
          break;
        }
        if (token == null && !others.any(lower.contains)) {
          match = file;
          break;
        }
      }
    }
    match ??= files.first;
    final name = p.relative(match.path, from: _modelsDir!.path);
    _recognizeModels['${scheme.name}.${RecognizeModelRole.mmproj.name}'] = name;
    await _prefs?.setString('models.${scheme.name}.${RecognizeModelRole.mmproj.name}', name);
    await _recordHistory(name, _historyKeyForRecognize(scheme, RecognizeModelRole.mmproj));
  }

  Future<void> clearSlot(ModelSlot slot) async {
    switch (slot) {
      case ModelSlot.docaligner:
        docalignerName = null;
        await _prefs?.remove('models.docaligner');
      case ModelSlot.mlsd:
        mlsdName = null;
        await _prefs?.remove('models.mlsd');
      case ModelSlot.demoire:
        if (demoireScheme == MoireScheme.onnx) {
          demoireOnnxName = null;
          await _prefs?.remove('models.demoire.onnx');
        } else {
          demoireName = null;
          await _prefs?.remove('models.demoire');
        }
      case ModelSlot.orientation:
        orientationName = null;
        await _prefs?.remove('models.orientation');
      case ModelSlot.uvdoc:
        uvdocName = null;
        await _prefs?.remove('models.uvdoc');
      case ModelSlot.docres:
        docresName = null;
        await _prefs?.remove('models.docres');
      case ModelSlot.layout:
      case ModelSlot.vlm:
        final role = slot == ModelSlot.layout ? RecognizeModelRole.layout : RecognizeModelRole.vlm;
        _recognizeModels.remove('${recognizeScheme.name}.${role.name}');
        await _prefs?.remove('models.${recognizeScheme.name}.${role.name}');
      case ModelSlot.translation:
        translationName = null;
        await _prefs?.remove('models.translation');
      default:
        _ocrModelNames.remove(slot);
        await _prefs?.remove('models.ocr.${slot.name}');
    }
    notifyListeners();
  }

  void clearMissingFiles() {
    if (pathForName(docalignerName) == null) docalignerName = null;
    if (pathForName(mlsdName) == null) mlsdName = null;
    if (pathForName(demoireName) == null) demoireName = null;
    if (pathForName(demoireOnnxName) == null) demoireOnnxName = null;
    if (pathForName(orientationName) == null) orientationName = null;
    if (pathForName(uvdocName) == null) uvdocName = null;
    if (pathForName(docresName) == null) docresName = null;
    if (pathForName(translationName) == null) translationName = null;
    _recognizeModels.removeWhere((_, name) => pathForName(name) == null);
    _ocrModelNames.removeWhere((_, name) => pathForName(name) == null);
  }

  Future<void> rescanLooseModels() async {
    final files = _modelsDir!
        .listSync()
        .whereType<File>()
        .where((f) {
          final ext = p.extension(f.path).toLowerCase();
          return ext == '.onnx' || ext == '.gguf' || ext == '.txt' || looksLikeOnnx(f);
        })
        .where((f) => validationProblem(p.basename(f.path)) == null)
        .toList();
    String lower(File f) => p.basename(f.path).toLowerCase();
    bool isDemoire(File f) {
      final n = lower(f);
      return n.contains('moire') || n.contains('mznet') || n.contains('demoire');
    }
    bool isOrientation(File f) {
      final n = lower(f);
      return n.contains('doc_ori') || n.contains('docori') || n.contains('orientation') || n.contains('doc-ori');
    }
    bool isDocAligner(File f) => lower(f).contains('docaligner') || lower(f).contains('docalign');
    bool isMlsd(File f) => lower(f).contains('mlsd');
    bool isUvdoc(File f) => lower(f).contains('uvdoc');
    bool isDocRes(File f) => lower(f).contains('docres');
    bool isLayout(File f) => lower(f).contains('layout');
    bool isSeal(File f) => lower(f).contains('seal');
    bool isTable(File f) {
      final n = lower(f);
      return n.contains('table') || n.contains('slanet');
    }
    bool isFormula(File f) {
      final n = lower(f);
      return n.contains('formula') || n.contains('unimer');
    }
    bool isChart(File f) => lower(f).contains('chart');
    bool isV4Layout(File f) => isLayout(f) && isDocLayoutV4Name(p.basename(f.path));
    bool isOcrDet(File f) =>
        !isDocAligner(f) && !isMlsd(f) && !isOrientation(f) && !isUvdoc(f) && !isDocRes(f) &&
        !isDemoire(f) && !isSeal(f) && !isTable(f) && !isFormula(f) && !isChart(f) &&
        !isLayout(f) && lower(f).contains('det');
    bool isOcrRec(File f) =>
        !isDocAligner(f) && !isMlsd(f) && !isOrientation(f) && !isUvdoc(f) && !isDocRes(f) &&
        !isDemoire(f) && !isSeal(f) && !isTable(f) && !isFormula(f) && !isChart(f) &&
        !isLayout(f) && lower(f).contains('rec');
    final onnx = files
        .where((f) => p.extension(f.path).toLowerCase() == '.onnx' || looksLikeOnnx(f))
        .toList();
    final gguf = files.where((f) => p.extension(f.path).toLowerCase() == '.gguf').toList();
    final txt = files.where((f) => p.extension(f.path).toLowerCase() == '.txt').toList();

    Future<void> assign(ModelSlot slot, File? file) async {
      if (file == null || fileName(slot) != null) return;
      final name = p.basename(file.path);
      if (slot.line == RecognizeScheme.ocr) {
        _ocrModelNames[slot] = name;
        await _prefs?.setString('models.ocr.${slot.name}', name);
      } else {
        switch (slot) {
          case ModelSlot.docaligner:
            docalignerName = name;
            await _prefs?.setString('models.docaligner', name);
          case ModelSlot.mlsd:
            mlsdName = name;
            await _prefs?.setString('models.mlsd', name);
          case ModelSlot.orientation:
            orientationName = name;
            await _prefs?.setString('models.orientation', name);
          case ModelSlot.uvdoc:
            uvdocName = name;
            await _prefs?.setString('models.uvdoc', name);
          case ModelSlot.docres:
            docresName = name;
            await _prefs?.setString('models.docres', name);
          default:
            break;
        }
      }
    }

    File? first(bool Function(File) test) {
      for (final f in onnx) {
        if (test(f)) return f;
      }
      return null;
    }
    // 同目录同时存在 V3 / V4 时优先 V4，避免目录枚举顺序决定选到哪一版。
    final preferredLayout = first(isV4Layout) ?? first(isLayout);

    await assign(ModelSlot.docaligner, first(isDocAligner));
    await assign(ModelSlot.mlsd, first(isMlsd));
    await assign(ModelSlot.orientation, first(isOrientation));
    await assign(ModelSlot.uvdoc, first(isUvdoc));
    await assign(ModelSlot.docres, first(isDocRes));
    await assign(ModelSlot.ocrLayout, first(isLayout));
    await assign(ModelSlot.ocrSeal, first(isSeal));
    await assign(ModelSlot.ocrTable, first(isTable));
    await assign(ModelSlot.ocrFormula, first(isFormula));
    await assign(ModelSlot.ocrChart, first(isChart));
    await assign(ModelSlot.ocrDet, first(isOcrDet));
    await assign(ModelSlot.ocrRec, first(isOcrRec));
    if (demoireOnnxName == null) {
      final file = first(isDemoire);
      if (file != null) {
        demoireOnnxName = p.basename(file.path);
        await _prefs?.setString('models.demoire.onnx', demoireOnnxName!);
      }
    }
    if (_ocrModelNames[ModelSlot.ocrRecDict] == null) {
      for (final file in txt) {
        final n = lower(file);
        if (n.contains('dict') || n.contains('keys') || n.contains('ppocr')) {
          _ocrModelNames[ModelSlot.ocrRecDict] = p.basename(file.path);
          await _prefs?.setString('models.ocr.ocrRecDict', p.basename(file.path));
          break;
        }
      }
    }
    // 只为尚未配置的 VL 方案补默认版面模型；已配置过的方案保持原引用，
    // 避免配置/升级某个预设时把其它预设的版面模型一起改掉。
    for (final scheme in RecognizeScheme.values.where((s) => s.isVLLine)) {
      if (recognizeName(scheme, RecognizeModelRole.layout) == null) {
        final file = preferredLayout;
        if (file != null) {
          final name = p.basename(file.path);
          _recognizeModels['${scheme.name}.layout'] = name;
          await _prefs?.setString('models.${scheme.name}.layout', name);
        }
      }
      if (recognizeName(scheme, RecognizeModelRole.vlm) == null) {
        for (final file in gguf) {
          final n = lower(file);
          if (n.contains('mmproj') || n.contains('translation') || n.contains('hy-mt')) continue;
          final token = scheme.familyToken;
          if (token == null || n.contains(token)) {
            final name = p.basename(file.path);
            _recognizeModels['${scheme.name}.vlm'] = name;
            await _prefs?.setString('models.${scheme.name}.vlm', name);
            break;
          }
        }
      }
      await autoDetectMMProj(scheme);
    }
    if (translationName == null) {
      for (final file in gguf) {
        final n = lower(file);
        if (n.contains('mmproj')) continue;
        if (n.contains('translate') || n.contains('translation') || n.contains('opus-mt') ||
            n.contains('nllb') || n.contains('hy-mt') || n.startsWith('mt-') || n.contains('-mt-')) {
          translationName = p.basename(file.path);
          await _prefs?.setString('models.translation', translationName!);
          break;
        }
      }
    }
    await _seedHistoryWithCurrentModels();
    notifyListeners();
  }

  // MARK: - 就绪状态

  List<ModelSlot> missingRequiredSlots(RecognizeScheme scheme) {
    if (scheme != RecognizeScheme.ocr) return const [];
    return [
      if (ocrPath(ModelSlot.ocrDet) == null) ModelSlot.ocrDet,
      if (ocrPath(ModelSlot.ocrRec) == null) ModelSlot.ocrRec,
      if (ocrPath(ModelSlot.ocrRecDict) == null) ModelSlot.ocrRecDict,
    ];
  }

  List<String> requiredModelIssues(RecognizeScheme scheme) {
    if (scheme == RecognizeScheme.ocr) {
      final issues = <String>[];
      for (final slot in missingRequiredSlots(scheme)) {
        issues.add('缺少「${slot.title}」模型文件（.${slot.fileExtension}）');
      }
      for (final slot in [ModelSlot.ocrDet, ModelSlot.ocrRec, ModelSlot.ocrRecDict]) {
        final problem = validationProblem(fileName(slot));
        if (problem != null) issues.add('「${slot.title}」文件不可用：$problem');
      }
      return issues;
    }
    if (!scheme.isVLLine) return const [];
    final issues = <String>[];
    final configValue = config(scheme);
    if (scheme.layoutRequired && !configValue.skipLayout &&
        recognizePath(scheme, RecognizeModelRole.layout) == null) {
      issues.add('缺少「${RecognizeModelRole.layout.title}」模型文件（.onnx）');
    }
    if (recognizePath(scheme, RecognizeModelRole.vlm) == null) {
      issues.add('缺少「${RecognizeModelRole.vlm.title}」模型文件（.gguf）');
    }
    if (recognizePath(scheme, RecognizeModelRole.mmproj) == null) {
      issues.add('缺少「${RecognizeModelRole.mmproj.title}」模型文件（.gguf）');
    }
    return issues;
  }

  List<RecognizeModelRole> missingRequiredRecognizeModels(RecognizeScheme scheme) {
    if (!scheme.isVLLine) return const [];
    final issues = <RecognizeModelRole>[];
    final configValue = config(scheme);
    if (scheme.layoutRequired &&
        !configValue.skipLayout &&
        recognizePath(scheme, RecognizeModelRole.layout) == null) {
      issues.add(RecognizeModelRole.layout);
    }
    if (recognizePath(scheme, RecognizeModelRole.vlm) == null) {
      issues.add(RecognizeModelRole.vlm);
    }
    if (recognizePath(scheme, RecognizeModelRole.mmproj) == null) {
      issues.add(RecognizeModelRole.mmproj);
    }
    return issues;
  }

  bool get hasMissingRequiredModels => requiredModelIssues(recognizeScheme).isNotEmpty;

  bool get isReady {
    final caps = EngineService.instance.capabilities;
    if (recognizeScheme == RecognizeScheme.ocr) {
      return ocrPath(ModelSlot.ocrDet) != null &&
          ocrPath(ModelSlot.ocrRec) != null &&
          ocrPath(ModelSlot.ocrRecDict) != null &&
          caps['ocr'] == true;
    }
    final scheme = recognizeScheme;
    final configValue = config(scheme);
    final skipLayout = scheme.supportsSkipLayout && configValue.skipLayout;
    if (scheme.layoutRequired && !skipLayout) {
      if (recognizePath(scheme, RecognizeModelRole.layout) == null || caps['layout'] != true) {
        return false;
      }
    }
    return recognizePath(scheme, RecognizeModelRole.vlm) != null &&
        recognizePath(scheme, RecognizeModelRole.mmproj) != null &&
        caps['vlm'] == true;
  }

  /// 读取 ONNX 外部权重文件名（`location` 字段明文出现在 protobuf 里）。
  static List<String> externalDataFiles(File file) {
    final isOnnx = p.extension(file.path).toLowerCase() == '.onnx' || looksLikeOnnx(file);
    if (!isOnnx) return const [];
    try {
      final bytes = file.openSync().readSync(8 * 1024 * 1024);
      final pattern = <int>[0x0A, 0x08, ...utf8.encode('location'), 0x12];
      final names = <String>{};
      var i = 0;
      while (i + pattern.length <= bytes.length) {
        var matches = true;
        for (var j = 0; j < pattern.length; j++) {
          if (bytes[i + j] != pattern[j]) {
            matches = false;
            break;
          }
        }
        if (!matches) {
          i++;
          continue;
        }
        var j = i + pattern.length;
        var length = 0;
        var shift = 0;
        while (j < bytes.length && shift < 63) {
          final byte = bytes[j++];
          length |= (byte & 0x7F) << shift;
          if ((byte & 0x80) == 0) break;
          shift += 7;
        }
        if (length <= 0 || j + length > bytes.length) {
          i++;
          continue;
        }
        final name = utf8.decode(bytes.sublist(j, j + length), allowMalformed: true);
        if (name.endsWith('.data')) names.add(name);
        i = j + length;
      }
      return names.toList(growable: false);
    } catch (_) {
      return const [];
    }
  }
}
