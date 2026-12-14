/// 识别方案：四种 VL 方案 + 传统 OCR。与 iOS `RecognizeScheme` 同名同义。
enum RecognizeScheme {
  vl('Paddle VL', 'Paddle VL 识别', 0, 2048, true),
  dotsOCR('dots ocr', 'dots ocr 识别', 1, 8192, false),
  nuqta('nuqta', 'nuqta 识别', 3, 4096, false),
  suryaOCR('surya ocr', 'surya ocr 识别', 2, 6144, false),
  ocr('传统 OCR', '传统 OCR 识别', 0, 2048, false);

  const RecognizeScheme(this.title, this.lineTitle, this.vlmFamily, this.defaultMaxNewTokens, this.layoutRequired);

  final String title;
  final String lineTitle;
  final int vlmFamily;
  final int defaultMaxNewTokens;
  final bool layoutRequired;

  bool get isVLLine => this != RecognizeScheme.ocr;
  bool get supportsSkipLayout => isVLLine && this != RecognizeScheme.vl;
  bool get supportsRemote => this == RecognizeScheme.vl;

  String? get familyToken => switch (this) {
        RecognizeScheme.vl => 'paddle',
        RecognizeScheme.dotsOCR => 'dots',
        RecognizeScheme.suryaOCR => 'surya',
        RecognizeScheme.nuqta => 'nuqta',
        RecognizeScheme.ocr => null,
      };

  String get detail => switch (this) {
        RecognizeScheme.vl => '版面分析 + 视觉语言模型逐块生成，适合复杂版面与混排。',
        RecognizeScheme.dotsOCR => '单模型整页解析（JSON 带坐标）或逐块转写；表格输出 HTML、公式输出 LaTeX。',
        RecognizeScheme.nuqta => '阿拉伯语系专用转写模型，只输出文本（无坐标）；0.8B 与 4B 调用方式相同。',
        RecognizeScheme.suryaOCR => '单模型整页解析（div + 归一化坐标）或逐块 HTML；表格输出 HTML。',
        RecognizeScheme.ocr => '版面区域检测 + 文本检测 + 文本识别逐行识别，速度快、内存占用低。',
      };
}

enum RecognizeModelRole {
  layout('版面分析', 'onnx'),
  vlm('OCR 识别', 'gguf'),
  mmproj('视觉投影器', 'gguf');

  const RecognizeModelRole(this.title, this.fileExtension);
  final String title;
  final String fileExtension;

  String get purpose => switch (this) {
        RecognizeModelRole.layout => '检测版面区域（标题、正文、表格、公式等）并给出坐标与阅读顺序；Paddle VL 必需，其余方案可跳过。',
        RecognizeModelRole.vlm => '识别整页或逐块文字内容；不同方案的调用协议由模型族决定。',
        RecognizeModelRole.mmproj => '视觉投影器（*-mmproj.gguf），与 OCR 模型成对使用，缺一不可。',
      };
}

enum CaptureFrameMode {
  none('无（整张照片）'),
  vision('系统文档检测（iOS Vision）'),
  docaligner('docaligner-lcnet100（.onnx）'),
  mlsd('M-LSD 线段检测（.onnx）');

  const CaptureFrameMode(this.title);
  final String title;

  bool get showsLiveFrame => this != CaptureFrameMode.none;
  bool get requiresModelFile => this == CaptureFrameMode.docaligner || this == CaptureFrameMode.mlsd;

  /// Android 没有 Vision：系统检测方案在下拉里可见但置灰。
  bool get availableOnThisPlatform => this != CaptureFrameMode.vision;

  String get subtitle => switch (this) {
        CaptureFrameMode.none => '不做实时框图，拍完整张照片。',
        CaptureFrameMode.vision => '使用 iOS 系统文档检测，无需额外模型文件。Android 版不可用。',
        CaptureFrameMode.docaligner => '端侧四角点检测，需要单独选择模型文件。',
        CaptureFrameMode.mlsd => '端侧线段检测 + 四边形拟合；tiny / large、320 / 512、fp16 / fp32 都能直接用。',
      };
}

/// 去摩尔纹检测方案。Android 没有 Core ML，`.mlpackage` 可见但不可选。
enum MoireScheme {
  coreML('MZNet Core ML（.mlpackage）', 'Core ML', 'mlpackage', false),
  onnx('MZNet ONNX（.onnx）', 'ONNX', 'onnx', true);

  const MoireScheme(this.title, this.shortTitle, this.fileExtension, this.availableOnThisPlatform);
  final String title;
  final String shortTitle;
  final String fileExtension;
  final bool availableOnThisPlatform;

  String get detail => switch (this) {
        MoireScheme.coreML => '由系统调度到 Neural Engine / GPU，iOS 上最省电。Android 无 Core ML，不可选。',
        MoireScheme.onnx => '走 ONNX Runtime（Android 优先 QNN / Hexagon NPU，再回退 NNAPI / CPU），与其它阶段一模型同一套运行环境。',
      };
}

enum DocResTile {
  memorySaving(128, '省内存'),
  automatic(0, '自动（推荐）'),
  fast(256, '更快');

  const DocResTile(this.rawValue, this.title);
  final int rawValue;
  final String title;

  int get halo => this == DocResTile.fast ? 32 : 16;
}

enum VLMEngineMode {
  local('本地 GGUF（llama.cpp）'),
  remote('远程服务（OpenAI 兼容）');

  const VLMEngineMode(this.title);
  final String title;

  /// Dart FFI 的同步回调无法在 Android 上安全地做阻塞 HTTP，因此远程模式只在 iOS 版提供。
  bool get availableOnThisPlatform => this == VLMEngineMode.local;
}

enum OcrMaxNewTokens {
  t2048(2048),
  t4096(4096),
  t6144(6144),
  t8192(8192);

  const OcrMaxNewTokens(this.value);
  final int value;
  String get title => '$value tokens';
}

/// 增强页的预设条。传统算子在前，DocRes Plus 版本固定在最后。
enum EnhancePreset {
  original('原图', '不处理'),
  classical('古典文献', '轻微提亮和锐化，保留细小注音点'),
  modern('现代文档', '基础增强：增白 + 去阴影，保留红章与彩色图表'),
  crispBW('清晰黑白', '高对比黑白，打印省墨'),
  deepRescue('重度模糊', '基础增强：强锐化 + 对比度提升，用于模糊/残损'),
  archival('档案原貌', '只做几何矫正与轻微提亮，保留原色'),
  modernPlus('现代文档', 'AI 增强：增白 + 去阴影，保留红章与彩色图表'),
  deepRescuePlus('重度模糊', 'AI 增强：强锐化 + 对比度提升，用于模糊/残损');

  const EnhancePreset(this.title, this.subtitle);
  final String title;
  final String subtitle;

  String? get docResTask => switch (this) {
        EnhancePreset.modernPlus => 'appearance',
        EnhancePreset.deepRescuePlus => 'deblurring',
        _ => null,
      };

  bool get requiresDocRes => docResTask != null;
  bool get showsPlusBadge => requiresDocRes;
  String get displayTitle => showsPlusBadge ? '$title Plus' : title;
}

enum LayoutMergeMode {
  large('大框优先', 0),
  small('小框优先', 1),
  union('取并集', 2);

  const LayoutMergeMode(this.title, this.code);
  final String title;
  final int code;

  String get detail => switch (this) {
        LayoutMergeMode.large => '正文大框会吸收落在它里面的小框，适合单栏文献。',
        LayoutMergeMode.small => '优先保留小框，表格、图注不会被正文吞掉。',
        LayoutMergeMode.union => '按重叠面积取归属，版面较乱时更稳。',
      };
}

enum TextDetLimitType {
  min('短边不小于', 0),
  max('长边不大于', 1);

  const TextDetLimitType(this.title, this.code);
  final String title;
  final int code;

  String get detail => switch (this) {
        TextDetLimitType.min => '小图放大到目标边长，小字更容易检出；耗时随图片变大。',
        TextDetLimitType.max => '大图压到目标边长，省内存；过小的字可能漏检。',
      };
}

class OcrPreset {
  OcrPreset({
    this.useLayoutDetection = true,
    this.layoutThreshold = 0.35,
    this.layoutMergeMode = LayoutMergeMode.large,
    this.layoutUnclipRatio = 1.0,
    this.layoutNMS = true,
    this.detLimitSideLen = 736,
    this.detLimitType = TextDetLimitType.min,
    this.detThresh = 0.3,
    this.detBoxThresh = 0.6,
    this.detUnclipRatio = 1.5,
    this.detUseDilation = false,
    this.recBatchSize = 6,
    this.recScoreThresh = 0.0,
    this.useTableRecognition = false,
    this.useFormulaRecognition = false,
    this.useSealRecognition = false,
    this.useChartRecognition = false,
  });

  bool useLayoutDetection;
  double layoutThreshold;
  LayoutMergeMode layoutMergeMode;
  double layoutUnclipRatio;
  bool layoutNMS;
  int detLimitSideLen;
  TextDetLimitType detLimitType;
  double detThresh;
  double detBoxThresh;
  double detUnclipRatio;
  bool detUseDilation;
  int recBatchSize;
  double recScoreThresh;
  bool useTableRecognition;
  bool useFormulaRecognition;
  bool useSealRecognition;
  bool useChartRecognition;

  static const detSideLengths = [640, 736, 960, 1280];

  String get summary {
    final parts = <String>[
      useLayoutDetection ? '版面区域检测' : '整页文本行',
      '检测限长 $detLimitSideLen',
    ];
    final extras = <String>[
      if (useSealRecognition) '印章',
      if (useTableRecognition) '表格',
      if (useFormulaRecognition) '公式',
      if (useChartRecognition) '图表',
    ];
    if (extras.isNotEmpty) parts.add('可选：${extras.join('、')}');
    return parts.join(' · ');
  }

  OcrPreset copy() => OcrPreset(
        useLayoutDetection: useLayoutDetection,
        layoutThreshold: layoutThreshold,
        layoutMergeMode: layoutMergeMode,
        layoutUnclipRatio: layoutUnclipRatio,
        layoutNMS: layoutNMS,
        detLimitSideLen: detLimitSideLen,
        detLimitType: detLimitType,
        detThresh: detThresh,
        detBoxThresh: detBoxThresh,
        detUnclipRatio: detUnclipRatio,
        detUseDilation: detUseDilation,
        recBatchSize: recBatchSize,
        recScoreThresh: recScoreThresh,
        useTableRecognition: useTableRecognition,
        useFormulaRecognition: useFormulaRecognition,
        useSealRecognition: useSealRecognition,
        useChartRecognition: useChartRecognition,
      );

  Map<String, dynamic> toJson() => {
        'useLayoutDetection': useLayoutDetection,
        'layoutThreshold': layoutThreshold,
        'layoutMergeMode': layoutMergeMode.name,
        'layoutUnclipRatio': layoutUnclipRatio,
        'layoutNMS': layoutNMS,
        'detLimitSideLen': detLimitSideLen,
        'detLimitType': detLimitType.name,
        'detThresh': detThresh,
        'detBoxThresh': detBoxThresh,
        'detUnclipRatio': detUnclipRatio,
        'detUseDilation': detUseDilation,
        'recBatchSize': recBatchSize,
        'recScoreThresh': recScoreThresh,
        'useTableRecognition': useTableRecognition,
        'useFormulaRecognition': useFormulaRecognition,
        'useSealRecognition': useSealRecognition,
        'useChartRecognition': useChartRecognition,
      };

  factory OcrPreset.fromJson(Map<String, dynamic> json) => OcrPreset(
        useLayoutDetection: json['useLayoutDetection'] as bool? ?? true,
        layoutThreshold: (json['layoutThreshold'] as num?)?.toDouble() ?? 0.35,
        layoutMergeMode: LayoutMergeMode.values.firstWhere(
          (v) => v.name == json['layoutMergeMode'],
          orElse: () => LayoutMergeMode.large,
        ),
        layoutUnclipRatio: (json['layoutUnclipRatio'] as num?)?.toDouble() ?? 1.0,
        layoutNMS: json['layoutNMS'] as bool? ?? true,
        detLimitSideLen: (json['detLimitSideLen'] as num?)?.toInt() ?? 736,
        detLimitType: TextDetLimitType.values.firstWhere(
          (v) => v.name == json['detLimitType'],
          orElse: () => TextDetLimitType.min,
        ),
        detThresh: (json['detThresh'] as num?)?.toDouble() ?? 0.3,
        detBoxThresh: (json['detBoxThresh'] as num?)?.toDouble() ?? 0.6,
        detUnclipRatio: (json['detUnclipRatio'] as num?)?.toDouble() ?? 1.5,
        detUseDilation: json['detUseDilation'] as bool? ?? false,
        recBatchSize: (json['recBatchSize'] as num?)?.toInt() ?? 6,
        recScoreThresh: (json['recScoreThresh'] as num?)?.toDouble() ?? 0.0,
        useTableRecognition: json['useTableRecognition'] as bool? ?? false,
        useFormulaRecognition: json['useFormulaRecognition'] as bool? ?? false,
        useSealRecognition: json['useSealRecognition'] as bool? ?? false,
        useChartRecognition: json['useChartRecognition'] as bool? ?? false,
      );
}

class RecognizePresetConfig {
  RecognizePresetConfig({required this.maxNewTokens, this.skipLayout = false});
  int maxNewTokens;
  bool skipLayout;

  factory RecognizePresetConfig.defaults(RecognizeScheme scheme) =>
      RecognizePresetConfig(maxNewTokens: scheme.defaultMaxNewTokens);

  Map<String, dynamic> toJson() => {'maxNewTokens': maxNewTokens, 'skipLayout': skipLayout};

  factory RecognizePresetConfig.fromJson(Map<String, dynamic> json) => RecognizePresetConfig(
        maxNewTokens: (json['maxNewTokens'] as num?)?.toInt() ?? 2048,
        skipLayout: json['skipLayout'] as bool? ?? false,
      );
}
