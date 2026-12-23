import 'dart:io';

import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:path/path.dart' as p;

import '../../core/model_download.dart';
import '../../core/model_store.dart';
import '../../core/platform_bridge.dart';
import '../../core/presets.dart';
import '../../ui/common.dart';
import '../../ui/theme.dart';
import 'model_download_dialog.dart';

class ModelFilesPage extends StatefulWidget {
  const ModelFilesPage({super.key, required this.store});
  final ModelStore store;

  @override
  State<ModelFilesPage> createState() => _ModelFilesPageState();
}

class _ModelFilesPageState extends State<ModelFilesPage> {
  late RecognizeScheme _stageTwoScheme = widget.store.recognizeScheme;
  late ModelSlot _frameBranch = switch (widget.store.captureFrameMode) {
    CaptureFrameMode.mlsd => ModelSlot.mlsd,
    _ => ModelSlot.docaligner,
  };
  String? _errorMessage;
  bool _importing = false;
  final ModelDownloadCenter _downloads = ModelDownloadCenter.instance;

  ModelStore get store => widget.store;

  Future<void> _openDownloadManager() async {
    if (!mounted) return;
    await Navigator.of(context).push(
      MaterialPageRoute<void>(
        builder: (_) => ModelDownloadManagerPage(center: _downloads),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    return AnimatedBuilder(
      animation: Listenable.merge([store, _downloads]),
      builder: (context, _) => Scaffold(
        appBar: AppBar(
          title: const Text('模型文件'),
          actions: [
            IconButton(
              tooltip: '下载管理',
              onPressed: _openDownloadManager,
              icon: Stack(
                clipBehavior: Clip.none,
                children: [
                  const Icon(Icons.download_outlined),
                  if (_downloads.activeFileCount > 0)
                    Positioned(
                      right: -8,
                      top: -8,
                      child: Container(
                        constraints: const BoxConstraints(minWidth: 16, minHeight: 16),
                        padding: const EdgeInsets.symmetric(horizontal: 4),
                        alignment: Alignment.center,
                        decoration: BoxDecoration(
                          color: Colors.red,
                          borderRadius: BorderRadius.circular(99),
                        ),
                        child: Text(
                          _downloads.activeFileCount > 99
                              ? '99+'
                              : '${_downloads.activeFileCount}',
                          style: const TextStyle(
                            color: Colors.white,
                            fontSize: 9,
                            fontWeight: FontWeight.bold,
                          ),
                        ),
                      ),
                    ),
                ],
              ),
            ),
          ],
        ),
        body: Stack(
          children: [
            ListView(
              padding: const EdgeInsets.only(bottom: 28),
              children: [
                const SectionHeader('拍摄与图像处理 · 阶段1'),
                CardSection(
                  children: [
                    Padding(
                      padding: const EdgeInsets.fromLTRB(16, 12, 16, 4),
                      child: DropdownButtonFormField<ModelSlot>(
                        value: _frameBranch,
                        isExpanded: true,
                        decoration: const InputDecoration(labelText: '文档边缘检测分支'),
                        items: const [
                          DropdownMenuItem(
                            value: ModelSlot.docaligner,
                            child: Text('docaligner（四角点热力图）'),
                          ),
                          DropdownMenuItem(
                            value: ModelSlot.mlsd,
                            child: Text('M-LSD（线段检测）'),
                          ),
                        ],
                        onChanged: (value) {
                          if (value != null) setState(() => _frameBranch = value);
                        },
                      ),
                    ),
                    Padding(
                      padding: const EdgeInsets.fromLTRB(16, 4, 16, 12),
                      child: Text(
                        '两条分支各自保存模型文件；这里只切换要配置哪条分支，'
                        '检测方案请在「模型预设 → 文档边缘检测」修改。',
                        style: TextStyle(
                          fontSize: 12,
                          color: Theme.of(context).colorScheme.onSurfaceVariant,
                        ),
                      ),
                    ),
                  ],
                ),
                _modelBlock(_frameBranch, title: _frameBranch.title),
                _modelBlock(ModelSlot.orientation),
                _modelBlock(ModelSlot.uvdoc),
                _modelBlock(ModelSlot.docres),
                _demoireBlock(),
                Padding(
                  padding: const EdgeInsets.fromLTRB(20, 6, 20, 4),
                  child: Text(
                    '文档边缘检测的 docaligner 与 M-LSD 两条分支各自保存模型文件，下拉只切换要配置的分支，'
                    '实际检测方案在「模型预设」里改。带外部权重的模型可同时勾选 .onnx 与 .onnx.data。'
                    '「去除摩尔纹」有 MZNet Core ML（.mlpackage）与 MZNet ONNX（.onnx）两种检测方案；'
                    'Android 只能使用 ONNX。',
                    style: TextStyle(
                      fontSize: 12,
                      color: Theme.of(context).colorScheme.onSurfaceVariant,
                    ),
                  ),
                ),
                const SectionHeader('版面与文字识别 · 阶段2'),
                CardSection(
                  children: [
                    Padding(
                      padding: const EdgeInsets.fromLTRB(16, 12, 16, 4),
                      child: Row(
                        children: [
                          Expanded(
                            child: DropdownButtonFormField<RecognizeScheme>(
                              value: _stageTwoScheme,
                              isExpanded: true,
                              decoration: const InputDecoration(labelText: '识别方案'),
                              items: [
                                for (final value in RecognizeScheme.values)
                                  DropdownMenuItem(value: value, child: Text(value.title)),
                              ],
                              onChanged: (value) {
                                if (value != null) setState(() => _stageTwoScheme = value);
                              },
                            ),
                          ),
                          if (_stageTwoScheme == store.recognizeScheme)
                            Container(
                              margin: const EdgeInsets.only(left: 8),
                              padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
                              decoration: BoxDecoration(
                                color: kAccent.withOpacity(0.14),
                                borderRadius: BorderRadius.circular(99),
                              ),
                              child: const Text(
                                '当前方案',
                                style: TextStyle(fontSize: 10, fontWeight: FontWeight.bold, color: kAccent),
                              ),
                            ),
                        ],
                      ),
                    ),
                    Padding(
                      padding: const EdgeInsets.fromLTRB(16, 4, 16, 12),
                      child: Text(
                        '只显示所选方案的模型文件；切换下拉不会改变识别方案。',
                        style: TextStyle(
                          fontSize: 12,
                          color: Theme.of(context).colorScheme.onSurfaceVariant,
                        ),
                      ),
                    ),
                  ],
                ),
                if (_stageTwoScheme == RecognizeScheme.ocr)
                  for (final slot in ModelSlot.values.where((slot) => slot.line == RecognizeScheme.ocr))
                    _modelBlock(slot)
                else
                  for (final role in RecognizeModelRole.values)
                    _recognizeBlock(_stageTwoScheme, role),
                const SectionHeader('翻译 · 阶段3'),
                _modelBlock(ModelSlot.translation),
                Padding(
                  padding: const EdgeInsets.fromLTRB(20, 6, 20, 4),
                  child: Text(
                    '开始翻译会卸载阶段一与阶段二；开始识别会卸载翻译模型。翻译与识别不会同时占用内存。',
                    style: TextStyle(
                      fontSize: 12,
                      color: Theme.of(context).colorScheme.onSurfaceVariant,
                    ),
                  ),
                ),
                if (_errorMessage != null)
                  Padding(
                    padding: const EdgeInsets.fromLTRB(20, 10, 20, 4),
                    child: Text(
                      _errorMessage!,
                      style: const TextStyle(fontSize: 12, color: Colors.red),
                    ),
                  ),
              ],
            ),
            if (_importing)
              const Positioned.fill(
                child: ColoredBox(
                  color: Color(0x66000000),
                  child: Center(child: CircularProgressIndicator()),
                ),
              ),
          ],
        ),
      ),
    );
  }

  // MARK: - 通用模型块

  Widget _modelBlock(ModelSlot slot, {String? title}) {
    final required = slot.isRequired;
    final hasFile = store.hasFile(slot);
    final missing = required && !hasFile;
    final problem = store.validationProblem(store.fileName(slot));
    final name = store.fileName(slot);
    return _block(
      title: title ?? slot.title,
      purpose: slot.purpose,
      required: required,
      missing: missing,
      problem: problem,
      fileName: name,
      onImport: () => _importSlot(slot),
      onHistory: () => _showSlotHistory(slot),
      onDownload: () => _startSlotDownload(slot),
    );
  }

  Widget _recognizeBlock(RecognizeScheme scheme, RecognizeModelRole role) {
    final required = _recognizeRequired(scheme, role);
    final hasFile = store.hasRecognizeFile(scheme, role);
    final missing = required && !hasFile;
    final name = store.recognizeName(scheme, role);
    final problem = store.validationProblem(name);
    return _block(
      title: role.title,
      purpose: role.purpose,
      required: required,
      missing: missing,
      problem: problem,
      fileName: name,
      onImport: () => _importRecognize(scheme, role),
      onHistory: () => _showRecognizeHistory(scheme, role),
      onDownload: () => _startRecognizeDownload(scheme, role),
    );
  }

  Widget _block({
    required String title,
    required String purpose,
    required bool required,
    required bool missing,
    required String? problem,
    required String? fileName,
    required VoidCallback onImport,
    required VoidCallback onHistory,
    required VoidCallback onDownload,
  }) {
    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 10, 16, 4),
      child: Container(
        padding: const EdgeInsets.all(14),
        decoration: BoxDecoration(
          color: kCardBackground,
          borderRadius: BorderRadius.circular(14),
        ),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Row(
              children: [
                Text(title, style: const TextStyle(fontSize: 16, fontWeight: FontWeight.w600)),
                if (missing || problem != null) ...[
                  const SizedBox(width: 6),
                  const Icon(Icons.warning_amber_rounded, size: 18, color: Colors.red),
                ],
                const Spacer(),
                Text(
                  required ? '必需' : '可选',
                  style: TextStyle(
                    fontSize: 11,
                    color: Theme.of(context).colorScheme.onSurfaceVariant,
                  ),
                ),
              ],
            ),
            const SizedBox(height: 6),
            Text(
              purpose,
              style: TextStyle(
                fontSize: 12,
                color: Theme.of(context).colorScheme.onSurfaceVariant,
              ),
            ),
            const SizedBox(height: 6),
            Text(
              fileName ?? '未选择',
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(
                fontSize: 12,
                color: fileName == null ? Colors.orange : Theme.of(context).colorScheme.onSurfaceVariant,
              ),
            ),
            if (problem != null) ...[
              const SizedBox(height: 4),
              Text(problem, style: const TextStyle(fontSize: 11, color: Colors.red)),
            ],
            const SizedBox(height: 10),
            OutlinedButton.icon(
              onPressed: _importing ? null : onDownload,
              icon: const Icon(Icons.download, size: 18),
              label: const Text('下载模型权重'),
            ),
            const SizedBox(height: 8),
            Row(
              children: [
                Expanded(
                  child: OutlinedButton.icon(
                    onPressed: _importing ? null : onHistory,
                    style: OutlinedButton.styleFrom(padding: const EdgeInsets.symmetric(horizontal: 8)),
                    icon: const Icon(Icons.history, size: 17),
                    label: const Text('历史模型选择', maxLines: 1),
                  ),
                ),
                const SizedBox(width: 8),
                Expanded(
                  child: FilledButton.icon(
                    onPressed: _importing ? null : onImport,
                    style: FilledButton.styleFrom(
                      backgroundColor: missing ? Colors.red : kAccent,
                      padding: const EdgeInsets.symmetric(horizontal: 8),
                    ),
                    icon: Icon(missing ? Icons.warning_amber_rounded : Icons.folder_outlined, size: 17),
                    label: const Text('选择文件', maxLines: 1),
                  ),
                ),
              ],
            ),
          ],
        ),
      ),
    );
  }

  bool _recognizeRequired(RecognizeScheme scheme, RecognizeModelRole role) {
    switch (role) {
      case RecognizeModelRole.vlm:
      case RecognizeModelRole.mmproj:
        return true;
      case RecognizeModelRole.layout:
        if (!scheme.layoutRequired) return false;
        return !store.config(scheme).skipLayout;
    }
  }

  // MARK: - 去摩尔纹

  Widget _demoireBlock() {
    final scheme = store.demoireScheme;
    final name = store.activeDemoireName;
    final problem = store.validationProblem(name);
    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 10, 16, 4),
      child: Container(
        padding: const EdgeInsets.all(14),
        decoration: BoxDecoration(
          color: kCardBackground,
          borderRadius: BorderRadius.circular(14),
        ),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Row(
              children: [
                const Text('去除摩尔纹',
                    style: TextStyle(fontSize: 16, fontWeight: FontWeight.w600)),
                if (problem != null) ...[
                  const SizedBox(width: 6),
                  const Icon(Icons.warning_amber_rounded, size: 18, color: Colors.red),
                ],
                const Spacer(),
                Text(
                  '可选',
                  style: TextStyle(
                    fontSize: 11,
                    color: Theme.of(context).colorScheme.onSurfaceVariant,
                  ),
                ),
              ],
            ),
            const SizedBox(height: 6),
            Text(
              ModelSlot.demoire.purpose,
              style: TextStyle(
                fontSize: 12,
                color: Theme.of(context).colorScheme.onSurfaceVariant,
              ),
            ),
            const SizedBox(height: 8),
            DropdownButtonFormField<MoireScheme>(
              value: scheme,
              isExpanded: true,
              decoration: const InputDecoration(labelText: '检测方案'),
              items: [
                for (final value in MoireScheme.values)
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
                if (value != null && value.availableOnThisPlatform) {
                  store.setDemoireScheme(value);
                }
              },
            ),
            const SizedBox(height: 6),
            Text(
              scheme.detail,
              style: TextStyle(
                fontSize: 11,
                color: Theme.of(context).colorScheme.onSurfaceVariant,
              ),
            ),
            const SizedBox(height: 6),
            Text(
              name ?? '未选择',
              style: TextStyle(
                fontSize: 12,
                color: name == null ? Colors.orange : Theme.of(context).colorScheme.onSurfaceVariant,
              ),
            ),
            if (problem != null) ...[
              const SizedBox(height: 4),
              Text(problem, style: const TextStyle(fontSize: 11, color: Colors.red)),
            ],
            const SizedBox(height: 10),
            OutlinedButton.icon(
              onPressed: _importing ? null : _startDemoireDownload,
              icon: const Icon(Icons.download, size: 18),
              label: const Text('下载模型权重'),
            ),
            const SizedBox(height: 8),
            Row(
              children: [
                Expanded(
                  child: OutlinedButton.icon(
                    onPressed: _importing ? null : () => _showSlotHistory(ModelSlot.demoire, scheme: scheme),
                    style: OutlinedButton.styleFrom(padding: const EdgeInsets.symmetric(horizontal: 8)),
                    icon: const Icon(Icons.history, size: 17),
                    label: const Text('历史模型选择', maxLines: 1),
                  ),
                ),
                const SizedBox(width: 8),
                Expanded(
                  child: FilledButton.icon(
                    onPressed: _importing || scheme == MoireScheme.coreML ? null : _importDemoire,
                    style: FilledButton.styleFrom(padding: const EdgeInsets.symmetric(horizontal: 8)),
                    icon: const Icon(Icons.folder_outlined, size: 17),
                    label: const Text('选择文件', maxLines: 1),
                  ),
                ),
              ],
            ),
          ],
        ),
      ),
    );
  }

  // MARK: - 历史模型

  Future<void> _showSlotHistory(ModelSlot slot, {MoireScheme? scheme}) async {
    final resolvedScheme = scheme ?? store.demoireScheme;
    final entries = store.historyForSlot(
      slot,
      scheme: slot == ModelSlot.demoire ? resolvedScheme : scheme,
    );
    final current = slot == ModelSlot.demoire
        ? (resolvedScheme == MoireScheme.coreML ? store.demoireName : store.demoireOnnxName)
        : store.fileName(slot);
    final selected = await showDialog<String>(
      context: context,
      builder: (dialogContext) => _ModelHistoryDialog(
        subtitle: slot == ModelSlot.demoire
            ? '${slot.title} · ${resolvedScheme.shortTitle}'
            : slot.title,
        entries: entries,
        current: current,
        exists: (name) => store.modelExists(name),
        problem: (name) => store.validationProblem(name),
      ),
    );
    if (selected == null || !mounted) return;
    if (slot == ModelSlot.demoire) {
      await store.selectHistoryForSlot(slot, selected, scheme: resolvedScheme);
    } else {
      await store.selectHistoryForSlot(slot, selected);
    }
  }

  Future<void> _showRecognizeHistory(RecognizeScheme scheme, RecognizeModelRole role) async {
    final entries = store.historyForRecognize(scheme, role);
    final current = store.recognizeName(scheme, role);
    final selected = await showDialog<String>(
      context: context,
      builder: (dialogContext) => _ModelHistoryDialog(
        subtitle: '${scheme.title} · ${role.title}',
        entries: entries,
        current: current,
        exists: (name) => store.modelExists(name),
        problem: (name) => store.validationProblem(name),
      ),
    );
    if (selected == null || !mounted) return;
    await store.selectHistoryForRecognize(scheme, role, selected);
  }

  // MARK: - 下载

  void _startSlotDownload(ModelSlot slot) {
    _handleDownload(
      modelDownloadDescriptorForSlot(slot),
      slot.title,
      (branch, directory) => _installSlotDownload(slot, branch, directory),
    );
  }

  void _startRecognizeDownload(RecognizeScheme scheme, RecognizeModelRole role) {
    _handleDownload(
      modelDownloadDescriptorForRecognize(scheme, role),
      role.title,
      (branch, directory) => _installRecognizeDownload(scheme, role, branch, directory),
    );
  }

  void _startDemoireDownload() {
    _handleDownload(
      kDemoireDownloadDescriptor,
      ModelSlot.demoire.title,
      (_, __) async {},
    );
  }

  Future<void> _handleDownload(
    ModelDownloadDescriptor descriptor,
    String title,
    Future<void> Function(ModelDownloadBranch branch, Directory directory) install,
  ) async {
    if (descriptor is DirectDownloadDescriptor) {
      if (descriptor.branches.isEmpty) {
        if (!mounted) return;
        await _showUnavailable('该模型暂未提供可下载的分支。');
        return;
      }
      if (!mounted) return;
      final selection = await showDialog<ModelBranchSelectionResult>(
        context: context,
        builder: (dialogContext) => ModelBranchSelectionDialog(
          title: title,
          branches: descriptor.branches,
        ),
      );
      if (selection == null || !mounted) return;
      final branch = selection.branch;

      final source = await showDialog<ModelDownloadSource>(
        context: context,
        builder: (dialogContext) => ModelSourceSelectionDialog(
          title: '$title · ${branch.name}',
          branch: branch,
          initialAvailability: selection.availability,
        ),
      );
      if (source == null || !mounted) return;
      await _runDownload(title, branch, source, install);
      return;
    }

    if (descriptor is LicenseRestrictedDescriptor) {
      if (!mounted) return;
      final go = await showDialog<bool>(
        context: context,
        builder: (dialogContext) => AlertDialog(
          title: const Text('无法直接下载'),
          content: const Text(
            '由于许可证原因，该模型无法在应用内直接下载。'
            '请前往转换脚本仓库，按照 README 教程获取权重并完成转换。',
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.of(dialogContext).pop(false),
              child: const Text('取消'),
            ),
            FilledButton(
              onPressed: () => Navigator.of(dialogContext).pop(true),
              child: const Text('前往'),
            ),
          ],
        ),
      );
      if (go == true) {
        final opened = await PlatformBridge.openUrl(descriptor.url);
        if (!opened && mounted) {
          ScaffoldMessenger.of(context).showSnackBar(
            SnackBar(content: Text('无法打开浏览器，请手动访问：${descriptor.url}')),
          );
        }
      }
      return;
    }

    if (descriptor is UnavailableDownloadDescriptor) {
      await _showUnavailable(descriptor.message);
    }
  }

  Future<void> _showUnavailable(String message) async {
    if (!mounted) return;
    await showDialog<void>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: const Text('暂未提供下载'),
        content: Text(message),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(dialogContext).pop(),
            child: const Text('取消'),
          ),
        ],
      ),
    );
  }

  Future<void> _runDownload(
    String title,
    ModelDownloadBranch branch,
    ModelDownloadSource source,
    Future<void> Function(ModelDownloadBranch branch, Directory directory) install,
  ) async {
    _downloads.start(
      title: title,
      branch: branch,
      source: source,
      install: (directory) => install(branch, directory),
    );
    await _openDownloadManager();
  }

  Future<void> _installSlotDownload(
    ModelSlot slot,
    ModelDownloadBranch branch,
    Directory directory,
  ) async {
    final files = branch.files;
    if (files.isEmpty) {
      throw Exception('该模型没有可直接下载的文件。');
    }
    File local(ModelDownloadFile file) => File(p.join(directory.path, file.fileName));

    switch (slot) {
      case ModelSlot.layout:
        await store.importRecognizeFile(
          local(files.first),
          RecognizeScheme.vl,
          RecognizeModelRole.layout,
        );
      case ModelSlot.vlm:
        await store.importRecognizeFile(
          local(files.first),
          RecognizeScheme.vl,
          RecognizeModelRole.vlm,
        );
      case ModelSlot.uvdoc:
        final onnx = files.firstWhere((file) => file.fileName.toLowerCase().endsWith('.onnx'));
        final companions = files
            .where((file) => file.fileName != onnx.fileName)
            .map(local)
            .toList(growable: false);
        await store.importFile(local(onnx), ModelSlot.uvdoc, companions: companions);
      default:
        final companions = files.skip(1).map(local).toList(growable: false);
        await store.importFile(local(files.first), slot, companions: companions);
    }
  }

  Future<void> _installRecognizeDownload(
    RecognizeScheme scheme,
    RecognizeModelRole role,
    ModelDownloadBranch branch,
    Directory directory,
  ) async {
    final files = branch.files;
    if (files.isEmpty) {
      throw Exception('该模型没有可直接下载的文件。');
    }
    final file = File(p.join(directory.path, files.first.fileName));
    await store.importRecognizeFile(file, scheme, role);
  }

  // MARK: - 导入

  Future<List<File>> _pickFiles({required bool multiple}) async {
    final result = await FilePicker.platform.pickFiles(
      type: FileType.any,
      allowMultiple: multiple,
    );
    if (result == null) return const [];
    return result.files
        .where((file) => file.path != null)
        .map((file) => File(file.path!))
        .toList(growable: false);
  }

  Future<void> _importSlot(ModelSlot slot) async {
    final files = await _pickFiles(multiple: slot.fileExtension == 'onnx');
    if (files.isEmpty) return;
    final expected = files.where((file) {
      if (p.extension(file.path).toLowerCase() == '.${slot.fileExtension}') return true;
      return slot.fileExtension == 'onnx' && ModelStore.looksLikeOnnx(file);
    }).toList(growable: false);
    if (expected.length != 1) {
      setState(() => _errorMessage = slot.fileExtension == 'onnx'
          ? '请选择一个 .onnx 文件（官方无扩展名 ONNX 也可直接选择）。'
          : '请选择一个 .${slot.fileExtension} 文件。');
      return;
    }
    final model = expected.first;
    final companions = files.where((file) => file.path != model.path).toList(growable: false);
    final resolved = await _resolveCompanions(model, companions);
    if (resolved == null) return;
    await _runImport(() => store.importFile(model, slot, companions: resolved));
  }

  Future<void> _importRecognize(RecognizeScheme scheme, RecognizeModelRole role) async {
    final files = await _pickFiles(multiple: true);
    if (files.isEmpty) return;
    final extension = role.fileExtension;
    final expected = files.where((file) {
      if (p.extension(file.path).toLowerCase() == '.$extension') return true;
      return extension == 'onnx' && ModelStore.looksLikeOnnx(file);
    }).toList(growable: false);
    if (expected.length != 1) {
      setState(() => _errorMessage = extension == 'onnx'
          ? '请选择一个 .onnx 文件（官方无扩展名 ONNX 也可直接选择）。'
          : '请选择一个 .$extension 文件。');
      return;
    }
    final model = expected.first;
    final companions = files.where((file) => file.path != model.path).toList(growable: false);
    final resolved = await _resolveCompanions(model, companions);
    if (resolved == null) return;
    await _runImport(() => store.importRecognizeFile(
          model,
          scheme,
          role,
          companions: resolved,
        ));
  }

  Future<void> _importDemoire() async {
    final files = await _pickFiles(multiple: true);
    if (files.isEmpty) return;
    final expected = files.where((file) {
      return p.extension(file.path).toLowerCase() == '.onnx' || ModelStore.looksLikeOnnx(file);
    }).toList(growable: false);
    if (expected.length != 1) {
      setState(() => _errorMessage = '请选择一个 MZNet .onnx 文件（Android 不支持 .mlpackage）。');
      return;
    }
    final model = expected.first;
    final companions = files.where((file) => file.path != model.path).toList(growable: false);
    final resolved = await _resolveCompanions(model, companions);
    if (resolved == null) return;
    await _runImport(() => store.importFile(
          model,
          ModelSlot.demoire,
          scheme: MoireScheme.onnx,
          companions: resolved,
        ));
  }

  /// 校验 ONNX 外部权重：返回 null 表示用户取消；返回列表表示可以安装的伴生文件。
  Future<List<File>?> _resolveCompanions(File model, List<File> companions) async {
    final isOnnx =
        p.extension(model.path).toLowerCase() == '.onnx' || ModelStore.looksLikeOnnx(model);
    if (!isOnnx) return companions;
    final required = ModelStore.externalDataFiles(model);
    if (required.isEmpty) return companions;
    var selected = List<File>.of(companions);
    final names = selected.map((file) => p.basename(file.path)).toSet();
    final missing = required.where((name) => !names.contains(name)).toList(growable: false);
    if (missing.isEmpty) return selected;
    if (!mounted) return null;
    final choose = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('选择的模型缺失参数权重'),
        content: Text('这个 ONNX 引用了外部权重：${missing.join('、')}。\n请选择伴生 .onnx.data 文件。'),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(context).pop(false),
            child: const Text('取消'),
          ),
          FilledButton(
            onPressed: () => Navigator.of(context).pop(true),
            child: const Text('选择 .data'),
          ),
        ],
      ),
    );
    if (choose != true) return null;
    final dataFiles = await _pickFiles(multiple: true);
    if (dataFiles.isEmpty) return null;
    final dataNames = dataFiles.map((file) => p.basename(file.path)).toSet();
    final stillMissing = missing.where((name) => !dataNames.contains(name)).toList(growable: false);
    if (stillMissing.isNotEmpty) {
      setState(() => _errorMessage = '仍缺少伴生权重：${stillMissing.join('、')}。');
      return null;
    }
    selected = [...selected, ...dataFiles];
    return selected;
  }

  Future<void> _runImport(Future<void> Function() action) async {
    setState(() {
      _importing = true;
      _errorMessage = null;
    });
    try {
      await action();
    } catch (error) {
      setState(() => _errorMessage = '导入失败：$error');
    } finally {
      if (mounted) setState(() => _importing = false);
    }
  }
}


/// 「历史模型选择」对话框：只列出当前槽位 / 识别角色自己的历史选择。
class _ModelHistoryDialog extends StatelessWidget {
  const _ModelHistoryDialog({
    required this.subtitle,
    required this.entries,
    required this.current,
    required this.exists,
    required this.problem,
  });

  final String subtitle;
  final List<String> entries;
  final String? current;
  final bool Function(String) exists;
  final String? Function(String) problem;

  @override
  Widget build(BuildContext context) {
    final muted = Theme.of(context).colorScheme.onSurfaceVariant;
    return AlertDialog(
      title: const Text('历史模型选择'),
      content: SizedBox(
        width: double.maxFinite,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Text(subtitle, style: TextStyle(fontSize: 12, color: muted)),
            const SizedBox(height: 12),
            if (entries.isEmpty)
              Padding(
                padding: const EdgeInsets.symmetric(vertical: 12),
                child: Text(
                  '暂无历史模型。请先使用「选择文件」或下载模型，之后这里会保留该槽位的历史选择。',
                  style: TextStyle(fontSize: 13, height: 1.4, color: muted),
                ),
              )
            else
              Flexible(
                child: SingleChildScrollView(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      for (var i = 0; i < entries.length; i++) ...[
                        _historyItem(context, entries[i]),
                        if (i != entries.length - 1) const SizedBox(height: 8),
                      ],
                    ],
                  ),
                ),
              ),
          ],
        ),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.of(context).pop(),
          child: const Text('取消'),
        ),
      ],
    );
  }

  Widget _historyItem(BuildContext context, String name) {
    final theme = Theme.of(context);
    final muted = theme.colorScheme.onSurfaceVariant;
    final available = exists(name);
    final isCurrent = name == current;
    final issue = problem(name);
    return InkWell(
      borderRadius: BorderRadius.circular(10),
      onTap: available ? () => Navigator.of(context).pop(name) : null,
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
        decoration: BoxDecoration(
          color: isCurrent
              ? theme.colorScheme.primary.withOpacity(0.10)
              : theme.colorScheme.surfaceContainerHighest.withOpacity(0.45),
          borderRadius: BorderRadius.circular(10),
          border: isCurrent ? Border.all(color: theme.colorScheme.primary.withOpacity(0.55)) : null,
        ),
        child: Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    name,
                    maxLines: 2,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      fontSize: 13,
                      fontWeight: FontWeight.w500,
                      color: available ? null : muted,
                    ),
                  ),
                  if (!available) ...[
                    const SizedBox(height: 2),
                    Text('文件已不存在', style: TextStyle(fontSize: 11, color: muted)),
                  ] else if (issue != null) ...[
                    const SizedBox(height: 2),
                    Text(
                      issue,
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                      style: const TextStyle(fontSize: 11, color: Colors.red),
                    ),
                  ],
                ],
              ),
            ),
            const SizedBox(width: 8),
            if (isCurrent)
              Text(
                '当前',
                style: TextStyle(
                  fontSize: 11,
                  fontWeight: FontWeight.w600,
                  color: theme.colorScheme.primary,
                ),
              )
            else
              Icon(available ? Icons.chevron_right : Icons.lock_outline, size: 18, color: muted),
          ],
        ),
      ),
    );
  }
}
