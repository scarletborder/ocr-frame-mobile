import 'dart:io';

import 'package:flutter/material.dart';

import '../../core/engine_service.dart';
import '../../core/model_store.dart';
import '../../core/presets.dart';
import '../../ui/common.dart';
import '../../ui/theme.dart';
import 'preset_flow_page.dart';

class PresetSettingsPage extends StatefulWidget {
  const PresetSettingsPage({super.key, required this.store});
  final ModelStore store;

  @override
  State<PresetSettingsPage> createState() => _PresetSettingsPageState();
}

class _PresetSettingsPageState extends State<PresetSettingsPage> {
  ModelStore get store => widget.store;

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(title: const Text('模型预设')),
      body: AnimatedBuilder(
        animation: store,
        builder: (context, _) => ListView(
          padding: const EdgeInsets.only(bottom: 28),
          children: [
            _captureSection(context),
            _moireSection(context),
            _geometrySection(context),
            _enhanceSection(context),
            _schemeSection(context),
            _presetSection(context),
            _flowSection(context),
          ],
        ),
      ),
    );
  }

  // MARK: - 文档边缘检测

  Widget _captureSection(BuildContext context) {
    final mode = store.captureFrameMode;
    final slot = mode == CaptureFrameMode.docaligner
        ? ModelSlot.docaligner
        : mode == CaptureFrameMode.mlsd
            ? ModelSlot.mlsd
            : null;
    final missing = slot != null && !store.hasFile(slot);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        const SectionHeader('文档边缘检测'),
        CardSection(
          children: [
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 12, 16, 4),
              child: DropdownButtonFormField<CaptureFrameMode>(
                value: mode,
                isExpanded: true,
                decoration: const InputDecoration(labelText: '检测方案'),
                items: [
                  for (final value in CaptureFrameMode.values)
                    DropdownMenuItem(
                      value: value,
                      enabled: value.availableOnThisPlatform,
                      child: Text(
                        value.availableOnThisPlatform ? value.title : '${value.title}（Android 不可用）',
                        overflow: TextOverflow.ellipsis,
                      ),
                    ),
                ],
                onChanged: (value) {
                  if (value != null) store.setCaptureFrameMode(value);
                },
              ),
            ),
            if (missing) const WarningNote('当前方案还没有选择模型文件，会退回系统框图。'),
            if (slot != null)
              LabeledValueRow('模型文件', store.fileName(slot) ?? '未选择',
                  valueColor: store.hasFile(slot) ? null : Colors.orange),
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 4, 16, 14),
              child: Text(
                mode.subtitle,
                style: TextStyle(
                  fontSize: 12,
                  color: Theme.of(context).colorScheme.onSurfaceVariant,
                ),
              ),
            ),
          ],
          footer: '预览和拍下的照片使用同一种检测器；选择「无」时跳过检测。'
              'Android 版没有 iOS Vision，系统框图方案不可用；docaligner / M-LSD 缺失模型时退回「整张照片」。',
        ),
      ],
    );
  }

  // MARK: - 去除摩尔纹

  Widget _moireSection(BuildContext context) {
    final scheme = store.demoireScheme;
    final name = store.activeDemoireName;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        const SectionHeader('去除摩尔纹'),
        CardSection(
          children: [
            SwitchListTile(
              title: const Text('去除摩尔纹'),
              value: store.demoireEnabled,
              onChanged: store.setDemoireEnabled,
            ),
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 6, 16, 4),
              child: DropdownButtonFormField<MoireScheme>(
                value: scheme,
                isExpanded: true,
                decoration: const InputDecoration(labelText: '检测方案'),
                items: [
                  for (final value in MoireScheme.values)
                    DropdownMenuItem(
                      value: value,
                      enabled: value.availableOnThisPlatform,
                      child: Text(
                        value.availableOnThisPlatform
                            ? value.title
                            : '${value.title}（Android 不可用）',
                        overflow: TextOverflow.ellipsis,
                      ),
                    ),
                ],
                onChanged: (value) {
                  if (value != null && value.availableOnThisPlatform) {
                    store.setDemoireScheme(value);
                  }
                },
              ),
            ),
            LabeledValueRow('模型文件', name ?? '未选择',
                valueColor: name == null ? Colors.orange : null),
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 2, 16, 14),
              child: Text(
                name == null
                    ? '当前方案（${scheme.shortTitle}）还没有选择模型文件，开启也会跳过这一步。'
                    : '当前方案 ${scheme.shortTitle}：$name\n'
                        '${store.demoireEnabled ? "已开启：每次拍照 / 选图后先清条纹，再做方向分类与展平。" : "已关闭：本步骤跳过，图像原样进入方向分类。"}',
                style: TextStyle(
                  fontSize: 12,
                  color: Theme.of(context).colorScheme.onSurfaceVariant,
                ),
              ),
            ),
          ],
          footer: '清掉翻拍屏幕、印刷网点产生的高频条纹。开启后位于「文档边缘检测」之后、'
              '「方向分类」之前；未选择模型文件时这一步自动跳过。Android 只能使用 MZNet ONNX。',
        ),
      ],
    );
  }

  // MARK: - 方向 / 展平

  Widget _geometrySection(BuildContext context) {
    final hasOrientation = store.orientationName != null;
    final hasUvdoc = store.uvdocName != null;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        const SectionHeader('文本方向分类与曲面展平'),
        CardSection(
          children: [
            SwitchListTile(
              title: const Text('文本方向分类'),
              subtitle: Text(store.orientationName ?? '未选择'),
              value: store.orientationEnabled,
              onChanged: store.setOrientationEnabled,
            ),
            SwitchListTile(
              title: const Text('曲面展平'),
              subtitle: Text(store.uvdocName ?? '未选择'),
              value: store.uvdocEnabled,
              onChanged: store.setUvdocEnabled,
            ),
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 2, 16, 14),
              child: Text(
                '${store.orientationEnabled ? (hasOrientation ? "文本方向分类已开启：整页按 0/90/180/270 纠正。" : "已开启但还没选模型文件，会跳过这一步。") : "已关闭：不旋转原图与四角。"}\n'
                '${store.uvdocEnabled ? (hasUvdoc ? "曲面展平已开启：把弯曲、褶皱的扫描页拉平。" : "已开启但还没选模型文件，会跳过这一步。") : "已关闭：图像原样进入增强。"}',
                style: TextStyle(
                  fontSize: 12,
                  color: Theme.of(context).colorScheme.onSurfaceVariant,
                ),
              ),
            ),
          ],
          footer: '两步位于「去除摩尔纹」之后、「图像增强」之前，共用同一个常驻几何单元；'
              '关闭时整步跳过。增强页「调整」里的默认值取自这里。',
        ),
      ],
    );
  }

  // MARK: - 图像增强

  Widget _enhanceSection(BuildContext context) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        const SectionHeader('图像增强（DocRes）'),
        CardSection(
          children: [
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 12, 16, 4),
              child: DropdownButtonFormField<DocResTile>(
                value: store.docresTile,
                isExpanded: true,
                decoration: const InputDecoration(labelText: '处理策略'),
                items: [
                  for (final value in DocResTile.values)
                    DropdownMenuItem(value: value, child: Text(value.title)),
                ],
                onChanged: (value) {
                  if (value != null) store.setDocResTile(value);
                },
              ),
            ),
            if (store.docresTile == DocResTile.automatic)
              Padding(
                padding: const EdgeInsets.symmetric(horizontal: 16),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text('内存余量下限 ${store.docresMemoryMB} MB'),
                    Slider(
                      value: store.docresMemoryMB.toDouble(),
                      min: 512,
                      max: 4096,
                      divisions: 14,
                      label: '${store.docresMemoryMB} MB',
                      onChanged: (value) => store.setDocResMemoryMB(value.round()),
                    ),
                  ],
                ),
              ),
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 6, 16, 4),
              child: DropdownButtonFormField<int>(
                value: store.docresThreads,
                decoration: const InputDecoration(labelText: '推理线程'),
                items: [
                  for (final value in [2, 4, 6, 8])
                    DropdownMenuItem(value: value, child: Text('$value 线程')),
                ],
                onChanged: (value) {
                  if (value != null) store.setDocResThreads(value);
                },
              ),
            ),
            if (Platform.isIOS)
              SwitchListTile(
                secondary: const Icon(Icons.memory, color: kAccent),
                title: const Text('使用 Core ML 加速'),
                subtitle: const Text('DocRes 在 Neural Engine / GPU 上运行，未分配的算子由 CPU 执行。'),
                value: store.docresUseCoreML,
                onChanged: (value) => store.setDocResUseCoreML(value),
              )
            else
              const ListTile(
                leading: Icon(Icons.memory, color: kAccent),
                title: Text('使用 Core ML 加速'),
                subtitle: Text('Android 没有 Core ML：DocRes 走 ONNX Runtime（QNN → NNAPI → CPU）。'),
                trailing: Switch(value: false, onChanged: null),
              ),
          ],
          footer: Platform.isIOS
              ? 'Core ML 是 iOS 专属能力；关闭后 DocRes 改用 ONNX Runtime CPU，主流程不变。'
              : 'Core ML 是 iOS 专属能力；Android 版该开关置灰，DocRes 与其它 ONNX 阶段共用 QNN → NNAPI → CPU。',
        ),
      ],
    );
  }

  // MARK: - 识别方案

  Widget _schemeSection(BuildContext context) {
    final scheme = store.recognizeScheme;
    final issues = store.requiredModelIssues(scheme);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        const SectionHeader('识别方案'),
        CardSection(
          children: [
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 12, 16, 4),
              child: DropdownButtonFormField<RecognizeScheme>(
                value: scheme,
                isExpanded: true,
                decoration: InputDecoration(
                  labelText: '识别方案',
                  suffixIcon: issues.isEmpty
                      ? null
                      : const Icon(Icons.warning_amber_rounded, color: Colors.red),
                ),
                items: [
                  for (final value in RecognizeScheme.values)
                    DropdownMenuItem(value: value, child: Text(value.title)),
                ],
                onChanged: (value) {
                  if (value != null) store.setRecognizeScheme(value);
                },
              ),
            ),
            if (issues.isNotEmpty)
              InkWell(
                onTap: () => _showIssues(context, scheme, issues),
                child: const WarningNote('识别方案缺少必需模型 · 轻点查看原因'),
              ),
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 4, 16, 14),
              child: Text(
                scheme.detail,
                style: TextStyle(
                  fontSize: 12,
                  color: Theme.of(context).colorScheme.onSurfaceVariant,
                ),
              ),
            ),
          ],
          footer: '五个方案各自独立配置、互斥驻留：只有被选中的方案会进入识别阶段，'
              '其余方案的模型与参数保留，但不显示、不占内存。',
        ),
      ],
    );
  }

  Future<void> _showIssues(
    BuildContext context,
    RecognizeScheme scheme,
    List<String> issues,
  ) async {
    await showDialog<void>(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('识别方案缺少必需模型'),
        content: Text(
          '${issues.join('\n')}\n\n'
          '请到「设置 → 模型文件」的「${scheme.lineTitle}」分组补齐；缺必需模型时该方案无法开始识别。',
        ),
        actions: [
          TextButton(onPressed: () => Navigator.of(context).pop(), child: const Text('好')),
        ],
      ),
    );
  }

  // MARK: - 预设参数

  Widget _presetSection(BuildContext context) {
    return switch (store.recognizeScheme) {
      RecognizeScheme.vl => _paddleSection(context),
      RecognizeScheme.ocr => _ocrSection(context),
      _ => _familySection(context),
    };
  }

  Widget _paddleSection(BuildContext context) {
    final caps = EngineService.instance.capabilities;
    final name = caps['presetName'] as String? ?? '';
    final version = caps['presetVersion'] as String? ?? '';
    final pipeline = caps['pipelineVersion'] as String? ?? '';
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        const SectionHeader('Paddle VL 识别预设'),
        CardSection(
          children: [
            LabeledValueRow('预设', '$name $version'.trim()),
            LabeledValueRow('产线版本', pipeline.isEmpty ? '-' : pipeline),
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 8, 16, 4),
              child: DropdownButtonFormField<OcrMaxNewTokens>(
                value: OcrMaxNewTokens.values.firstWhere(
                  (value) => value.value == store.maxNewTokens,
                  orElse: () => OcrMaxNewTokens.t2048,
                ),
                decoration: const InputDecoration(labelText: '生成长度上限'),
                items: [
                  for (final value in OcrMaxNewTokens.values)
                    DropdownMenuItem(value: value, child: Text(value.title)),
                ],
                onChanged: (value) {
                  if (value != null) store.setMaxNewTokens(value);
                },
              ),
            ),
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 8, 16, 14),
              child: DropdownButtonFormField<VLMEngineMode>(
                value: store.mode,
                isExpanded: true,
                decoration: const InputDecoration(labelText: '运行方式'),
                items: [
                  for (final value in VLMEngineMode.values)
                    DropdownMenuItem(
                      value: value,
                      enabled: value.availableOnThisPlatform,
                      child: Text(
                        value.availableOnThisPlatform ? value.title : '${value.title}（Android 不可用）',
                        overflow: TextOverflow.ellipsis,
                      ),
                    ),
                ],
                onChanged: (value) {
                  if (value != null) store.setMode(value);
                },
              ),
            ),
          ],
          footer: '官方两阶段产线：版面分析 + 视觉语言模型逐块生成；生成长度上限影响单块 OCR 的最大输出。'
              'Android 的 FFI 同步回调无法安全地做阻塞 HTTP，远程模式仅 iOS 提供。',
        ),
      ],
    );
  }

  Widget _familySection(BuildContext context) {
    final scheme = store.recognizeScheme;
    final skipLayout = store.skipLayout;
    final layoutText = !scheme.supportsSkipLayout
        ? '必需'
        : skipLayout
            ? '已跳过（整页一次生成）'
            : store.layoutURL == null
                ? '未配置（整页一次生成）'
                : '已配置（逐块识别）';
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        SectionHeader('${scheme.title} 识别预设'),
        CardSection(
          children: [
            LabeledValueRow('预设', scheme.title),
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 8, 16, 4),
              child: DropdownButtonFormField<OcrMaxNewTokens>(
                value: OcrMaxNewTokens.values.firstWhere(
                  (value) => value.value == store.maxNewTokens,
                  orElse: () => OcrMaxNewTokens.t2048,
                ),
                decoration: const InputDecoration(labelText: '生成长度上限'),
                items: [
                  for (final value in OcrMaxNewTokens.values)
                    DropdownMenuItem(value: value, child: Text(value.title)),
                ],
                onChanged: (value) {
                  if (value != null) store.setMaxNewTokens(value);
                },
              ),
            ),
            if (scheme.supportsSkipLayout)
              SwitchListTile(
                title: const Text('跳过版面识别'),
                value: skipLayout,
                onChanged: (value) => store.setSkipLayout(value),
              ),
            LabeledValueRow('版面分析', layoutText),
          ],
          footer: scheme == RecognizeScheme.nuqta
              ? 'nuqta 只输出纯文本（没有坐标）：配置版面模型时逐块转写；跳过版面则整页一次转写，'
                  '结果是一个覆盖整页的文本块。0.8B 与 4B 的调用方式相同。'
              : '版面分析可选：配置后逐块识别（坐标来自版面模型）；开启「跳过版面识别」则整页一次生成，'
                  '坐标由模型自己给出。表格输出 HTML、公式输出 LaTeX。',
        ),
      ],
    );
  }

  Widget _ocrSection(BuildContext context) {
    final preset = store.ocrPreset;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        const SectionHeader('OCR 识别预设 · 版面区域检测（可选）'),
        CardSection(
          children: [
            const LabeledValueRow('预设', '传统 OCR 通用文档解析 1.0'),
            const LabeledValueRow('产线版本', 'PP-StructureV3'),
            SwitchListTile(
              title: const Text('启用版面区域检测'),
              value: preset.useLayoutDetection,
              onChanged: (value) => store.updateOcrPreset((p) => p.useLayoutDetection = value),
            ),
            if (preset.useLayoutDetection) ...[
              Padding(
                padding: const EdgeInsets.fromLTRB(16, 8, 16, 4),
                child: DropdownButtonFormField<LayoutMergeMode>(
                  value: preset.layoutMergeMode,
                  decoration: const InputDecoration(labelText: '区域框合并'),
                  items: [
                    for (final value in LayoutMergeMode.values)
                      DropdownMenuItem(value: value, child: Text(value.title)),
                  ],
                  onChanged: (value) {
                    if (value != null) store.updateOcrPreset((p) => p.layoutMergeMode = value);
                  },
                ),
              ),
              _slider(
                title: '区域置信度阈值',
                value: preset.layoutThreshold,
                min: 0.1,
                max: 0.9,
                step: 0.05,
                note: '越低检出的区域越多（噪声也多）；扫描件一般 0.3 左右。',
                onChanged: (value) => store.updateOcrPreset((p) => p.layoutThreshold = value),
              ),
            ],
          ],
          footer: '区域只用于给文本行贴标签与排阅读顺序；不装模型或关闭时按整页文本行识别。',
        ),
        const SectionHeader('OCR 识别预设 · 文本检测（必需）'),
        CardSection(
          children: [
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 10, 16, 4),
              child: DropdownButtonFormField<TextDetLimitType>(
                value: preset.detLimitType,
                decoration: const InputDecoration(labelText: '限长策略'),
                items: [
                  for (final value in TextDetLimitType.values)
                    DropdownMenuItem(value: value, child: Text(value.title)),
                ],
                onChanged: (value) {
                  if (value != null) store.updateOcrPreset((p) => p.detLimitType = value);
                },
              ),
            ),
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 8, 16, 4),
              child: DropdownButtonFormField<int>(
                value: preset.detLimitSideLen,
                decoration: const InputDecoration(labelText: '限长边长'),
                items: [
                  for (final value in OcrPreset.detSideLengths)
                    DropdownMenuItem(value: value, child: Text('$value px')),
                ],
                onChanged: (value) {
                  if (value != null) store.updateOcrPreset((p) => p.detLimitSideLen = value);
                },
              ),
            ),
            _slider(
              title: '二值化阈值',
              value: preset.detThresh,
              min: 0.1,
              max: 0.9,
              step: 0.05,
              note: '判断「这里是不是文字」的门槛；字迹淡时可适当调低。',
              onChanged: (value) => store.updateOcrPreset((p) => p.detThresh = value),
            ),
            _slider(
              title: '框置信度阈值',
              value: preset.detBoxThresh,
              min: 0.3,
              max: 0.95,
              step: 0.05,
              note: '整行成立所需的最低置信度；调高可减少误检。',
              onChanged: (value) => store.updateOcrPreset((p) => p.detBoxThresh = value),
            ),
            _slider(
              title: '框外扩比例',
              value: preset.detUnclipRatio,
              min: 1.0,
              max: 2.5,
              step: 0.1,
              note: '外扩越大越不容易切掉字形边缘，过大则会带进邻行。',
              onChanged: (value) => store.updateOcrPreset((p) => p.detUnclipRatio = value),
            ),
            SwitchListTile(
              title: const Text('膨胀粘连笔画'),
              value: preset.detUseDilation,
              onChanged: (value) => store.updateOcrPreset((p) => p.detUseDilation = value),
            ),
          ],
          footer: preset.detLimitType.detail,
        ),
        const SectionHeader('OCR 识别预设 · 文本识别（必需）'),
        CardSection(
          children: [
            const LabeledValueRow('识别方式', '逐行串行'),
            _slider(
              title: '行置信度下限',
              value: preset.recScoreThresh,
              min: 0.0,
              max: 0.9,
              step: 0.05,
              note: '低于该值的行仍会保留，只用于标记「需要校对」。',
              onChanged: (value) => store.updateOcrPreset((p) => p.recScoreThresh = value),
            ),
          ],
          footer: '识别模型与字符表必须配套（同一套权重的 ppocr_keys_v1.txt / ppocrv5_dict.txt）。'
              '端上逐行推理，不做批处理。',
        ),
        const SectionHeader('OCR 识别预设 · 可选模块'),
        CardSection(
          children: [
            SwitchListTile(
              title: const Text('表格结构识别'),
              value: preset.useTableRecognition,
              onChanged: (value) => store.updateOcrPreset((p) => p.useTableRecognition = value),
            ),
            SwitchListTile(
              title: const Text('公式识别'),
              value: preset.useFormulaRecognition,
              onChanged: (value) => store.updateOcrPreset((p) => p.useFormulaRecognition = value),
            ),
            SwitchListTile(
              title: const Text('图表解析'),
              value: preset.useChartRecognition,
              onChanged: (value) => store.updateOcrPreset((p) => p.useChartRecognition = value),
            ),
            SwitchListTile(
              title: const Text('印章文本检测'),
              value: preset.useSealRecognition,
              onChanged: store.ocrSealURL == null
                  ? null
                  : (value) => store.updateOcrPreset((p) => p.useSealRecognition = value),
            ),
          ],
          footer: store.ocrSealURL == null
              ? '印章文本检测需要先在「模型文件 → 传统 OCR 识别」里选择印章检测模型。\n'
                  '表格结构识别 / 公式识别 / 图表解析三个子产线尚未实装：开关会记入日志，本页仍按文本行输出。'
              : '表格结构识别 / 公式识别 / 图表解析三个子产线尚未实装：开关会记入日志，本页仍按文本行输出。',
        ),
      ],
    );
  }

  Widget _slider({
    required String title,
    required double value,
    required double min,
    required double max,
    required double step,
    required String note,
    required ValueChanged<double> onChanged,
  }) {
    final divisions = ((max - min) / step).round();
    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 8, 16, 4),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Text(title),
              const Spacer(),
              Text(value.toStringAsFixed(2), style: const TextStyle(color: Colors.grey)),
            ],
          ),
          Slider(
            value: value.clamp(min, max),
            min: min,
            max: max,
            divisions: divisions <= 0 ? null : divisions,
            onChanged: onChanged,
          ),
          Text(
            note,
            style: TextStyle(
              fontSize: 11,
              color: Colors.grey,
            ),
          ),
        ],
      ),
    );
  }

  Widget _flowSection(BuildContext context) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        const SizedBox(height: 12),
        Card(
          margin: const EdgeInsets.symmetric(horizontal: 16),
          shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(14)),
          clipBehavior: Clip.antiAlias,
          child: ListTile(
            leading: const Icon(Icons.list_alt, color: kAccent),
            title: const Text('查看预设流程'),
            trailing: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                if (store.hasMissingRequiredModels)
                  const Icon(Icons.warning_amber_rounded, color: Colors.red, size: 18),
                const Icon(Icons.chevron_right),
              ],
            ),
            onTap: () => Navigator.of(context).push(MaterialPageRoute<void>(
              builder: (context) => PresetFlowPage(store: store),
            )),
          ),
        ),
        Padding(
          padding: const EdgeInsets.fromLTRB(20, 6, 20, 4),
          child: Text(
            '按当前识别方案展示整条流水线：参与的模型、缺失状态与装载 / 卸载时机。',
            style: TextStyle(
              fontSize: 12,
              color: Theme.of(context).colorScheme.onSurfaceVariant,
            ),
          ),
        ),
      ],
    );
  }
}
