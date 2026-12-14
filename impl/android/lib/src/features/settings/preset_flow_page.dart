import 'package:flutter/material.dart';

import '../../core/engine_service.dart';
import '../../core/model_store.dart';
import '../../core/presets.dart';
import '../../ui/common.dart';

enum _StepState {
  ready('已配置', Icons.check_circle, Colors.green),
  optionalMissing('可选，未配置', Icons.remove_circle_outline, Colors.orange),
  requiredMissing('缺失（必需）', Icons.warning_amber_rounded, Colors.red),
  skipped('跳过', Icons.block, Colors.grey);

  const _StepState(this.label, this.icon, this.color);
  final String label;
  final IconData icon;
  final Color color;
}

class _Step {
  const _Step({
    required this.id,
    required this.title,
    required this.model,
    required this.state,
    this.detail = '',
  });
  final String id;
  final String title;
  final String model;
  final _StepState state;
  final String detail;
}

class _StageRow {
  const _StageRow({required this.title, required this.load, required this.unload});
  final String title;
  final String load;
  final String unload;
}

class _ModelRow {
  const _ModelRow({
    required this.title,
    required this.file,
    required this.stage,
    required this.state,
    required this.timing,
  });
  final String title;
  final String file;
  final String stage;
  final _StepState state;
  final String timing;
}

class PresetFlowPage extends StatelessWidget {
  const PresetFlowPage({super.key, required this.store});
  final ModelStore store;

  RecognizeScheme get scheme => store.recognizeScheme;

  List<String> get _missingRequiredTitles => scheme == RecognizeScheme.ocr
      ? store.missingRequiredSlots(scheme).map((slot) => slot.title).toList(growable: false)
      : store
          .missingRequiredRecognizeModels(scheme)
          .map((role) => role.title)
          .toList(growable: false);

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(title: const Text('预设流程')),
      body: AnimatedBuilder(
        animation: store,
        builder: (context, _) => ListView(
          padding: const EdgeInsets.only(bottom: 28),
          children: [
            if (_missingRequiredTitles.isNotEmpty) ...[
              const SectionHeader('缺少必需模型'),
              WarningNote(
                '${_missingRequiredTitles.join('、')}。请回到「设置 → 模型文件」手动选择。',
              ),
            ],
            const SectionHeader('预设'),
            CardSection(children: [
              LabeledValueRow('识别方案', scheme.title),
              ..._presetSummary(),
              LabeledValueRow('文档边缘检测', store.captureFrameMode.title),
            ]),
            const SectionHeader('流程'),
            Card(
              margin: const EdgeInsets.symmetric(horizontal: 16),
              shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(14)),
              child: Column(
                children: [
                  for (final step in _steps(context)) _stepRow(context, step),
                ],
              ),
            ),
            const SectionHeader('阶段与驻留时机'),
            Card(
              margin: const EdgeInsets.symmetric(horizontal: 16),
              shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(14)),
              child: Column(
                children: [
                  for (final row in _stages) _stageRow(row),
                ],
              ),
            ),
            Padding(
              padding: const EdgeInsets.fromLTRB(20, 6, 20, 4),
              child: Text(
                '共四个常驻槽位，两两互斥：阶段一、阶段二 VL 线、阶段二传统 OCR 线、阶段三。'
                '两条识别线各自独立配置，但按预设加载只有一条会进入识别阶段，另一条在切换方案时释放 —— '
                '内存里永远只有一套模型。',
                style: TextStyle(fontSize: 12, color: Theme.of(context).colorScheme.onSurfaceVariant),
              ),
            ),
            const SectionHeader('模型列表'),
            Card(
              margin: const EdgeInsets.symmetric(horizontal: 16),
              shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(14)),
              child: Column(
                children: [
                  for (final row in _modelRows) _modelRow(context, row),
                ],
              ),
            ),
            Padding(
              padding: const EdgeInsets.fromLTRB(20, 6, 20, 4),
              child: Text(
                '按当前识别方案列出参与的全部模型；标红的是缺失的必需项。',
                style: TextStyle(fontSize: 12, color: Theme.of(context).colorScheme.onSurfaceVariant),
              ),
            ),
          ],
        ),
      ),
    );
  }

  List<Widget> _presetSummary() {
    final caps = EngineService.instance.capabilities;
    switch (scheme) {
      case RecognizeScheme.vl:
        return [
          LabeledValueRow('名称',
              '${caps['presetName'] ?? ''} ${caps['presetVersion'] ?? ''}'.trim()),
          LabeledValueRow('产线版本', caps['pipelineVersion'] as String? ?? '-'),
          LabeledValueRow('生成长度上限', '${store.maxNewTokens} tokens'),
          LabeledValueRow('运行方式', store.mode.title),
        ];
      case RecognizeScheme.dotsOCR:
      case RecognizeScheme.nuqta:
      case RecognizeScheme.suryaOCR:
        return [
          LabeledValueRow('生成长度上限', '${store.maxNewTokens} tokens'),
          LabeledValueRow(
            '版面分析',
            store.skipLayout
                ? '已跳过（整页一次生成）'
                : store.layoutURL == null
                    ? '未配置（整页一次生成）'
                    : '已配置（逐块识别）',
          ),
        ];
      case RecognizeScheme.ocr:
        return const [
          LabeledValueRow('名称', '传统 OCR 通用文档解析 1.0'),
          LabeledValueRow('产线版本', 'PP-StructureV3'),
        ];
    }
  }

  Widget _stepRow(BuildContext context, _Step step) {
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 9),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Icon(step.state.icon, color: step.state.color, size: 20),
          const SizedBox(width: 10),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Row(
                  children: [
                    Text(step.title, style: const TextStyle(fontWeight: FontWeight.w600)),
                    const Spacer(),
                    Text(
                      step.state.label,
                      style: TextStyle(fontSize: 11, color: step.state.color),
                    ),
                  ],
                ),
                Text(
                  step.model,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    fontSize: 12,
                    color: Theme.of(context).colorScheme.onSurfaceVariant,
                  ),
                ),
                if (step.detail.isNotEmpty)
                  Text(
                    step.detail,
                    style: TextStyle(
                      fontSize: 11,
                      color: Theme.of(context).colorScheme.onSurfaceVariant,
                    ),
                  ),
              ],
            ),
          ),
        ],
      ),
    );
  }

  Widget _stageRow(_StageRow row) {
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 9),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(row.title, style: const TextStyle(fontWeight: FontWeight.w600)),
          Text('装载：${row.load}', style: const TextStyle(fontSize: 11)),
          Text('卸载：${row.unload}', style: const TextStyle(fontSize: 11)),
        ],
      ),
    );
  }

  Widget _modelRow(BuildContext context, _ModelRow row) {
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 8),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Icon(row.state.icon, color: row.state.color, size: 18),
          const SizedBox(width: 8),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Row(
                  children: [
                    Expanded(child: Text(row.title)),
                    Text(
                      row.stage,
                      style: TextStyle(
                        fontSize: 11,
                        color: Theme.of(context).colorScheme.onSurfaceVariant,
                      ),
                    ),
                  ],
                ),
                Text(
                  row.file,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    fontSize: 12,
                    color: Theme.of(context).colorScheme.onSurfaceVariant,
                  ),
                ),
                Text(row.timing, style: const TextStyle(fontSize: 11)),
              ],
            ),
          ),
        ],
      ),
    );
  }

  // MARK: - 流程步骤

  List<_Step> _steps(BuildContext context) {
    final result = <_Step>[];

    switch (store.captureFrameMode) {
      case CaptureFrameMode.none:
        result.add(const _Step(
          id: 'capture',
          title: '拍摄 / 选图',
          model: '整张照片',
          state: _StepState.skipped,
          detail: '未启用文档边缘检测',
        ));
      case CaptureFrameMode.vision:
        result.add(const _Step(
          id: 'capture',
          title: '拍摄 / 选图',
          model: 'VNDetectDocumentSegmentationRequest',
          state: _StepState.optionalMissing,
          detail: 'Android 没有 iOS Vision，请改用 docaligner 或 M-LSD',
        ));
      case CaptureFrameMode.docaligner:
      case CaptureFrameMode.mlsd:
        final slot =
            store.captureFrameMode == CaptureFrameMode.mlsd ? ModelSlot.mlsd : ModelSlot.docaligner;
        final has = store.hasFile(slot);
        final fallback = EngineService.instance.capabilities['lsd'] == true
            ? '；2 秒无结果时用传统 LSD 兜底'
            : '';
        result.add(_Step(
          id: 'capture',
          title: '拍摄 / 选图',
          model: store.fileName(slot) ?? slot.title,
          state: has ? _StepState.ready : _StepState.optionalMissing,
          detail: has ? '运行时校验$fallback' : '未选择模型文件，将退回整张照片$fallback',
        ));
    }

    result.add(_demoireStep);
    result.add(_geometryStep(
      ModelSlot.orientation,
      '文本方向分类',
      store.orientationEnabled,
      '未配置时跳过转正',
      '整页按 0/90/180/270 纠正',
    ));
    result.add(_geometryStep(
      ModelSlot.uvdoc,
      '曲面展平',
      store.uvdocEnabled,
      '未配置时跳过展平',
      '把弯曲、褶皱的扫描页拉平',
    ));
    result.add(_optionalStep(
      ModelSlot.docres,
      '图像增强',
      '未配置时使用基础滤镜',
      '仅现代文档、重度模糊预设尝试运行',
    ));

    if (scheme == RecognizeScheme.ocr) {
      result.add(_ocrLayoutStep);
      result.add(_requiredStep(ModelSlot.ocrDet, '文本检测', '缺少时无法开始识别'));
      result.add(_requiredStep(ModelSlot.ocrRec, '文本识别', '缺少时无法开始识别'));
      result.add(_requiredStep(ModelSlot.ocrRecDict, '识别字符表', '识别模型必须配套字符表'));
      result.add(_ocrModuleStep(ModelSlot.ocrTable, '表格结构识别', store.ocrPreset.useTableRecognition));
      result.add(_ocrModuleStep(ModelSlot.ocrFormula, '公式识别', store.ocrPreset.useFormulaRecognition));
      result.add(_ocrModuleStep(ModelSlot.ocrSeal, '印章文本检测', store.ocrPreset.useSealRecognition));
      result.add(_ocrModuleStep(ModelSlot.ocrChart, '图表解析', store.ocrPreset.useChartRecognition));
    } else {
      result.add(_vlLayoutStep);
      final hasVlm = store.vlmURL != null;
      final hasMmproj = store.mmprojURL != null;
      result.add(_Step(
        id: 'vlm',
        title: 'OCR 识别',
        model: store.vlmName ?? '${scheme.title} 模型',
        state: hasVlm ? _StepState.ready : _StepState.requiredMissing,
        detail: hasVlm ? '' : '缺少 OCR 模型，无法开始识别',
      ));
      result.add(_Step(
        id: 'mmproj',
        title: '视觉投影器',
        model: store.mmprojName ?? '*-mmproj.gguf',
        state: hasMmproj ? _StepState.ready : _StepState.requiredMissing,
        detail: hasMmproj ? '与 OCR 模型成对使用' : '缺投影器无法加载视觉模型',
      ));
    }

    final hasTranslation = store.hasFile(ModelSlot.translation);
    result.add(_Step(
      id: ModelSlot.translation.name,
      title: '翻译',
      model: store.fileName(ModelSlot.translation) ?? '无',
      state: hasTranslation ? _StepState.ready : _StepState.optionalMissing,
      detail: hasTranslation
          ? '目标语言：${store.translationTargetLanguage.name}；识别与翻译不会同时驻留'
          : '未选择翻译模型，仅输出原文',
    ));
    return result;
  }

  _Step get _demoireStep {
    final has = store.hasFile(ModelSlot.demoire);
    if (!store.demoireEnabled) {
      return _Step(
        id: ModelSlot.demoire.name,
        title: '去除摩尔纹',
        model: has ? (store.fileName(ModelSlot.demoire) ?? ModelSlot.demoire.title) : '未启用',
        state: _StepState.skipped,
        detail: '开关未开启',
      );
    }
    return _Step(
      id: ModelSlot.demoire.name,
      title: '去除摩尔纹',
      model: store.fileName(ModelSlot.demoire) ?? ModelSlot.demoire.title,
      state: has ? _StepState.ready : _StepState.optionalMissing,
      detail: has
          ? '${store.demoireScheme.shortTitle} · 翻拍屏幕 / 印刷网点的高频条纹，在方向分类之前清掉'
          : '未选择模型文件，本次跳过',
    );
  }

  _Step _geometryStep(
    ModelSlot slot,
    String title,
    bool enabled,
    String detail,
    String configuredDetail,
  ) {
    final has = store.hasFile(slot);
    if (!enabled) {
      return _Step(
        id: slot.name,
        title: title,
        model: has ? (store.fileName(slot) ?? slot.title) : '未启用',
        state: _StepState.skipped,
        detail: '开关未开启',
      );
    }
    return _Step(
      id: slot.name,
      title: title,
      model: store.fileName(slot) ?? slot.title,
      state: has ? _StepState.ready : _StepState.optionalMissing,
      detail: has ? configuredDetail : detail,
    );
  }

  _Step get _vlLayoutStep {
    if (scheme.supportsSkipLayout && store.skipLayout) {
      return const _Step(
        id: 'layout',
        title: '版面分析',
        model: '已跳过',
        state: _StepState.skipped,
        detail: '整页一次生成；坐标由模型给出（nuqta 只有纯文本）',
      );
    }
    final has = store.layoutURL != null;
    if (!has && !scheme.layoutRequired) {
      return const _Step(
        id: 'layout',
        title: '版面分析',
        model: '未配置',
        state: _StepState.skipped,
        detail: '整页一次生成；不占版面模型内存',
      );
    }
    return _Step(
      id: 'layout',
      title: '版面分析',
      model: store.layoutName ?? 'PP-DocLayoutV4.onnx',
      state: has ? _StepState.ready : _StepState.requiredMissing,
      detail: has ? '逐块识别，坐标来自版面模型' : '缺少时无法开始识别',
    );
  }

  _Step get _ocrLayoutStep {
    if (!store.ocrPreset.useLayoutDetection) {
      return const _Step(
        id: 'ocrLayout',
        title: '版面区域检测',
        model: '已关闭',
        state: _StepState.skipped,
        detail: '按整页文本行识别，文本行不带区域标签',
      );
    }
    return _optionalStep(
      ModelSlot.ocrLayout,
      '版面区域检测',
      '未配置时按整页文本行识别',
      '给文本行贴区域标签并决定阅读顺序',
    );
  }

  _Step _ocrModuleStep(ModelSlot slot, String title, bool enabled) {
    final has = store.hasFile(slot);
    if (!enabled) {
      return _Step(
        id: slot.name,
        title: title,
        model: has ? (store.fileName(slot) ?? slot.title) : '未启用',
        state: _StepState.skipped,
        detail: '开关未开启',
      );
    }
    if (!has) {
      return _Step(
        id: slot.name,
        title: title,
        model: slot.title,
        state: _StepState.optionalMissing,
        detail: '已开启但未选择模型，本次跳过',
      );
    }
    final note = switch (slot) {
      ModelSlot.ocrTable || ModelSlot.ocrFormula || ModelSlot.ocrChart => '子产线尚未实装：本页仍按文本行输出',
      _ => '',
    };
    return _Step(
      id: slot.name,
      title: title,
      model: store.fileName(slot) ?? slot.title,
      state: _StepState.ready,
      detail: note,
    );
  }

  _Step _optionalStep(
    ModelSlot slot,
    String title,
    String detail,
    String configuredDetail,
  ) {
    final has = store.hasFile(slot);
    return _Step(
      id: slot.name,
      title: title,
      model: store.fileName(slot) ?? slot.title,
      state: has ? _StepState.ready : _StepState.optionalMissing,
      detail: has ? configuredDetail : detail,
    );
  }

  _Step _requiredStep(ModelSlot slot, String title, String detail) {
    final has = store.hasFile(slot);
    return _Step(
      id: slot.name,
      title: title,
      model: store.fileName(slot) ?? slot.title,
      state: has ? _StepState.ready : _StepState.requiredMissing,
      detail: has ? '' : detail,
    );
  }

  // MARK: - 阶段与模型列表

  List<_StageRow> get _stages {
    final vlCurrent = scheme.isVLLine;
    return [
      const _StageRow(
        title: '阶段一 · 拍摄与图像处理',
        load: '打开 App 时预热；进入扫描流程时按需装载（文档边缘检测 → 去摩尔纹 → 方向/展平 → 增强）',
        unload: '采纳增强结果、切到识别或翻译、配置变更后按单元释放',
      ),
      _StageRow(
        title: '阶段二 · 版面与文字识别（VL 线 · ${scheme.isVLLine ? scheme.title : "未选中"}）'
            '${vlCurrent ? " · 当前方案" : ""}',
        load: vlCurrent ? '识别队列开始时装载；队列中途恢复识别也走这里' : '不会装载：当前方案是传统 OCR，本线已释放',
        unload: '切到扫描 / 翻译 / 传统 OCR 线、改模型或参数、内存警告时释放',
      ),
      _StageRow(
        title: '阶段二 · 版面与文字识别（传统 OCR 识别）${vlCurrent ? "" : " · 当前方案"}',
        load: vlCurrent ? '不会装载：当前方案是 VL 线，本线已释放' : '识别队列开始时装载；队列中途恢复识别也走这里',
        unload: '切到扫描 / 翻译 / VL 线、改模型或参数、内存警告时释放',
      ),
      const _StageRow(
        title: '阶段三 · 翻译',
        load: '翻译队列开始时装载',
        unload: '切回识别 / 扫描、配置变更后自动释放',
      ),
    ];
  }

  List<_ModelRow> get _modelRows {
    final rows = <_ModelRow>[];
    for (final slot in ModelSlot.values.where((slot) => slot.stage == ModelStage.scan)) {
      final state = switch (slot) {
        ModelSlot.demoire when !store.demoireEnabled => _StepState.skipped,
        ModelSlot.orientation when !store.orientationEnabled => _StepState.skipped,
        ModelSlot.uvdoc when !store.uvdocEnabled => _StepState.skipped,
        _ => store.hasFile(slot) ? _StepState.ready : _StepState.optionalMissing,
      };
      rows.add(_ModelRow(
        title: slot.title,
        file: store.fileName(slot) ?? '未选择',
        stage: '阶段一',
        state: state,
        timing: '扫描流程中按需装载；采纳后释放',
      ));
    }

    if (scheme == RecognizeScheme.ocr) {
      for (final slot in ModelSlot.values.where((slot) => slot.line == RecognizeScheme.ocr)) {
        rows.add(_ModelRow(
          title: slot.title,
          file: store.fileName(slot) ?? '未选择',
          stage: '阶段二',
          state: _slotState(slot),
          timing: '识别队列开始时装载；切换方案或改配置后释放',
        ));
      }
    } else {
      for (final role in RecognizeModelRole.values) {
        rows.add(_ModelRow(
          title: role.title,
          file: store.recognizeName(scheme, role) ?? '未选择',
          stage: '阶段二 · ${scheme.title}',
          state: _recognizeState(role),
          timing: '识别队列开始时装载；切换方案或改配置后释放',
        ));
      }
    }

    rows.add(_ModelRow(
      title: ModelSlot.translation.title,
      file: store.fileName(ModelSlot.translation) ?? '未选择',
      stage: '阶段三',
      state: store.hasFile(ModelSlot.translation) ? _StepState.ready : _StepState.optionalMissing,
      timing: '翻译队列开始时装载；与识别模型互斥',
    ));
    return rows;
  }

  _StepState _slotState(ModelSlot slot) {
    if (store.hasFile(slot)) return _StepState.ready;
    return slot.isRequired ? _StepState.requiredMissing : _StepState.optionalMissing;
  }

  _StepState _recognizeState(RecognizeModelRole role) {
    if (role == RecognizeModelRole.layout) {
      if (scheme.supportsSkipLayout && store.skipLayout) return _StepState.skipped;
      if (!scheme.layoutRequired && store.layoutURL == null) return _StepState.skipped;
    }
    if (store.hasRecognizeFile(scheme, role)) return _StepState.ready;
    if (role == RecognizeModelRole.layout) {
      return scheme.layoutRequired ? _StepState.requiredMissing : _StepState.optionalMissing;
    }
    return _StepState.requiredMissing;
  }
}
