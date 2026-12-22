import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:image_picker/image_picker.dart';

import '../core/background_queue.dart';
import '../core/log_store.dart';
import '../core/model_stages.dart';
import '../core/model_store.dart';
import '../core/platform_bridge.dart';
import '../core/project_library.dart';
import '../core/project_naming.dart';
import '../core/scan_processor.dart';
import '../features/projects/project_detail_page.dart';
import '../features/projects/project_import_page.dart';
import '../features/projects/projects_page.dart';
import '../features/recognize/recognize_page.dart';
import '../features/settings/quick_control_page.dart';
import '../features/settings/settings_page.dart';

class RootPage extends StatefulWidget {
  const RootPage({
    super.key,
    required this.store,
    required this.stages,
    required this.library,
    required this.background,
  });

  final ModelStore store;
  final ModelStageDirector stages;
  final ProjectLibrary library;
  final BackgroundQueue background;

  @override
  State<RootPage> createState() => _RootPageState();
}

class _RootPageState extends State<RootPage> with WidgetsBindingObserver {
  int _tab = 0;
  bool _preparingScan = false;
  bool _launched = false;
  bool _showingError = false;
  bool _handlingShare = false;
  bool _quickControlPageOpen = false;
  ProjectQueueTask? _interruptedTask;
  final ImagePicker _picker = ImagePicker();

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    widget.library.addListener(_onLibraryChanged);
    PlatformBridge.installShareHandler();
    PlatformBridge.onShareIntent = () {
      unawaited(_consumeShare());
    };
    PlatformBridge.onQuickControlOpen = _openQuickControl;
    WidgetsBinding.instance.addPostFrameCallback((_) => _launch());
  }

  @override
  void dispose() {
    PlatformBridge.onShareIntent = null;
    PlatformBridge.onQuickControlOpen = null;
    widget.library.removeListener(_onLibraryChanged);
    WidgetsBinding.instance.removeObserver(this);
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.paused) widget.background.scheduleIfNeeded();
  }

  Future<void> _launch() async {
    if (_launched) return;
    _launched = true;
    await widget.library.load();
    if (!mounted) return;
    await _consumeShare();
    if (!mounted) return;
    final openQuickControl = await PlatformBridge.consumeQuickControlOpen();
    if (openQuickControl && mounted) _openQuickControl();
    if (!mounted) return;
    if (widget.library.hasQueuedPages) {
      await widget.library.startRecognition(widget.stages);
    } else if (widget.library.hasQueuedTranslations) {
      await widget.library.startTranslation(
        widget.stages,
        widget.store.translationTargetLanguage,
      );
    } else {
      await widget.stages.warmUpOnLaunch();
    }
  }

  void _onLibraryChanged() {
    final message = widget.library.errorMessage;
    if (message == null || _showingError || !mounted) return;
    _showingError = true;
    WidgetsBinding.instance.addPostFrameCallback((_) async {
      if (!mounted) return;
      await showDialog<void>(
        context: context,
        builder: (context) => AlertDialog(
          title: const Text('项目'),
          content: Text(message),
          actions: [
            TextButton(
              onPressed: () => Navigator.of(context).pop(),
              child: const Text('好'),
            ),
          ],
        ),
      );
      widget.library.clearError();
      _showingError = false;
    });
  }

  // MARK: - 导航

  void _openQuickControl() {
    if (!mounted || _quickControlPageOpen) return;
    _quickControlPageOpen = true;
    setState(() => _tab = 2);
    Navigator.of(context)
        .push(MaterialPageRoute<void>(
          builder: (context) => QuickControlPage(store: widget.store),
        ))
        .whenComplete(() => _quickControlPageOpen = false);
  }

  void _openProject(String id) {
    Navigator.of(context).push(MaterialPageRoute<void>(
      builder: (context) => ProjectDetailPage(
        projectID: id,
        library: widget.library,
        store: widget.store,
        stages: widget.stages,
        onAddMaterial: (projectID) => _chooseSource(projectID: projectID),
        onDelete: () => setState(() => _tab = 1),
      ),
    ));
  }

  Future<void> _openAllProjects() async {
    setState(() => _tab = 1);
  }

  // MARK: - 导入

  Future<void> _chooseSource({String? projectID, bool allowCreateBlank = false}) async {
    final actions = <(String, IconData, String)>[
      ('camera', Icons.photo_camera_outlined, '拍照识别'),
      ('photos', Icons.photo_library_outlined, '从相册中添加'),
      ('files', Icons.folder_outlined, '从文件选择'),
    ];
    if (allowCreateBlank) {
      actions.add(('blank', Icons.create_new_folder_outlined, '新建空白项目'));
    }
    final choice = await showModalBottomSheet<String>(
      context: context,
      showDragHandle: true,
      builder: (context) => SafeArea(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            for (final action in actions)
              ListTile(
                leading: Icon(action.$2),
                title: Text(action.$3),
                onTap: () => Navigator.of(context).pop(action.$1),
              ),
            const SizedBox(height: 8),
          ],
        ),
      ),
    );
    if (choice == null) return;
    if (choice == 'blank') {
      await _createBlankProject();
      return;
    }
    try {
      switch (choice) {
        case 'camera':
          await _beginImport(
            ImportKind.camera,
            projectID: projectID,
            defaultName: ProjectNaming.camera(),
          );
        case 'photos':
          await _pickPhotos(projectID: projectID);
        case 'files':
          await _pickFiles(projectID: projectID);
      }
    } catch (error) {
      if (!mounted) return;
      await showDialog<void>(
        context: context,
        builder: (context) => AlertDialog(
          title: const Text('无法打开所选文件'),
          content: Text('$error'),
          actions: [
            TextButton(onPressed: () => Navigator.of(context).pop(), child: const Text('好')),
          ],
        ),
      );
    }
  }

  Future<void> _createBlankProject() async {
    final controller = TextEditingController();
    final name = await showDialog<String>(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('新建空白项目'),
        content: TextField(
          controller: controller,
          autofocus: true,
          decoration: const InputDecoration(labelText: '项目名称'),
        ),
        actions: [
          TextButton(onPressed: () => Navigator.of(context).pop(), child: const Text('取消')),
          FilledButton(
            onPressed: () => Navigator.of(context).pop(controller.text),
            child: const Text('创建'),
          ),
        ],
      ),
    );
    if (name == null || name.trim().isEmpty) return;
    final created = await widget.library.createEmpty(name);
    if (!created && mounted) {
      ScaffoldMessenger.of(context).showSnackBar(const SnackBar(content: Text('无法新建空白项目')));
    }
  }

  Future<void> _pickPhotos({String? projectID}) async {
    final files = await _picker.pickMultiImage();
    if (files.isEmpty) return;
    final images = <Uint8List>[];
    for (final file in files) {
      images.add(await file.readAsBytes());
    }
    await _beginImport(
      ImportKind.images,
      projectID: projectID,
      images: images,
      defaultName: ProjectNaming.imageUpload(),
    );
  }

  Future<void> _pickFiles({String? projectID}) async {
    final result = await FilePicker.platform.pickFiles(
      type: FileType.image,
      allowMultiple: true,
    );
    if (result == null || result.files.isEmpty) return;
    final images = <Uint8List>[];
    for (final file in result.files) {
      final path = file.path;
      if (path == null) continue;
      images.add(await XFile(path).readAsBytes());
    }
    if (images.isEmpty) return;
    await _beginImport(
      ImportKind.images,
      projectID: projectID,
      images: images,
      defaultName: ProjectNaming.imageUpload(),
    );
  }

  Future<void> _pickPdf() async {
    final result = await FilePicker.platform.pickFiles(
      type: FileType.custom,
      allowedExtensions: const ['pdf'],
      allowMultiple: false,
    );
    if (result == null || result.files.isEmpty || !mounted) return;
    final file = result.files.single;
    final path = file.path;
    if (path == null) {
      await _showImportError('无法读取所选 PDF 文件。');
      return;
    }
    try {
      final pages = await PlatformBridge.renderPdf(path);
      final images = <Uint8List>[];
      for (final page in pages) {
        images.add(await File(page).readAsBytes());
      }
      if (images.isEmpty) {
        if (mounted) await _showImportError('PDF 中没有可读取的页面。');
        return;
      }
      await _beginImport(
        ImportKind.images,
        images: images,
        defaultName: ProjectNaming.pdfUpload(file.name),
      );
    } catch (error) {
      LogStore.instance.note('扫描：PDF 导入失败 $error', level: LogLevel.error);
      if (mounted) await _showImportError('无法读取所选 PDF：$error');
    }
  }

  Future<void> _consumeShare() async {
    if (_handlingShare) return;
    _handlingShare = true;
    try {
      final payload = await PlatformBridge.consumeShareIntent();
      if (payload == null || payload.files.isEmpty || !mounted) return;
      final hasPdf = payload.files.any((file) => file.isPdf);
      if (hasPdf) {
        final images = <Uint8List>[];
        for (final file in payload.files.where((file) => file.isPdf)) {
          final pages = await PlatformBridge.renderPdf(file.path);
          for (final page in pages) {
            images.add(await File(page).readAsBytes());
          }
        }
        if (images.isEmpty) {
          if (mounted) await _showImportError('分享的 PDF 没有可读取的页面。');
          return;
        }
        await _beginImport(
          ImportKind.images,
          images: images,
          defaultName: ProjectNaming.sharedFile(payload.sourceApp),
        );
      } else {
        final images = <Uint8List>[];
        for (final file in payload.files) {
          images.add(await File(file.path).readAsBytes());
        }
        if (images.isEmpty) return;
        await _beginImport(
          ImportKind.images,
          images: images,
          defaultName: ProjectNaming.sharedImage(payload.sourceApp),
        );
      }
    } catch (error) {
      LogStore.instance.note('分享：导入失败 $error', level: LogLevel.error);
      if (mounted) await _showImportError('无法导入分享内容：$error');
    } finally {
      _handlingShare = false;
    }
  }

  Future<void> _showImportError(String message) async {
    if (!mounted) return;
    await showDialog<void>(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('导入失败'),
        content: Text(message),
        actions: [
          TextButton(onPressed: () => Navigator.of(context).pop(), child: const Text('好')),
        ],
      ),
    );
  }

  Future<void> _beginImport(
    ImportKind kind, {
    String? projectID,
    List<Uint8List> images = const [],
    ScanProcessingAdjustment? adjustment,
    String? defaultName,
  }) async {
    if (widget.library.preparingScan || _preparingScan) return;
    if (widget.library.activeTask != null) {
      final confirmed = await showDialog<bool>(
        context: context,
        builder: (context) => AlertDialog(
          title: Text(widget.library.activeTask!.runningTitle),
          content: const Text('添加材料会暂停当前任务，材料处理完后可以在首页继续。'),
          actions: [
            TextButton(
              onPressed: () => Navigator.of(context).pop(false),
              child: const Text('取消'),
            ),
            FilledButton(
              onPressed: () => Navigator.of(context).pop(true),
              child: const Text('暂停并添加'),
            ),
          ],
        ),
      );
      if (confirmed != true) return;
    }

    setState(() => _preparingScan = true);
    widget.library.beginScan();
    _interruptedTask = widget.library.activeTask;
    try {
      await widget.library.pauseActiveTask();
      final paths = await widget.stages.beginScanning();
      if (kind == ImportKind.camera && paths.frameMode.requiresModelFile) {
        await widget.stages.scan.load([ScanModelUnit.frame], paths);
      }
      if (!mounted) return;
      setState(() => _preparingScan = false);

      final result = await Navigator.of(context).push<ProjectImportResult>(
        MaterialPageRoute<ProjectImportResult>(
          fullscreenDialog: true,
          builder: (context) => ProjectImportPage(
            kind: kind,
            images: images,
            projectID: projectID,
            enqueue: false,
            library: widget.library,
            models: widget.stages.scan,
            paths: paths,
            initialAdjustment: adjustment ??
                (projectID == null
                    ? null
                    : widget.library.scanAdjustmentFor(
                        projectID,
                        ScanProcessingAdjustment.fromPaths(paths),
                      )),
            defaultName: defaultName,
          ),
        ),
      );
      widget.library.endScan();
      if (result != null && !result.cancelled && result.projectID != null) {
        _openProject(result.projectID!);
      }
    } catch (error) {
      widget.library.endScan();
      LogStore.instance.note('扫描：导入流程失败，$error', level: LogLevel.error);
      if (mounted) {
        await showDialog<void>(
          context: context,
          builder: (context) => AlertDialog(
            title: const Text('无法开始扫描'),
            content: Text('$error'),
            actions: [
              TextButton(onPressed: () => Navigator.of(context).pop(), child: const Text('好')),
            ],
          ),
        );
      }
    } finally {
      widget.library.endScan();
      if (mounted) setState(() => _preparingScan = false);
      if (_interruptedTask == ProjectQueueTask.translate &&
          widget.library.hasQueuedTranslations) {
        unawaited(widget.library.startTranslation(
          widget.stages,
          widget.store.translationTargetLanguage,
        ));
      }
      _interruptedTask = null;
    }
  }

  void _startRecognition() => unawaited(widget.library.startRecognition(widget.stages));

  void _startTranslation() => unawaited(widget.library.startTranslation(
        widget.stages,
        widget.store.translationTargetLanguage,
      ));

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      body: Stack(
        children: [
          IndexedStack(
            index: _tab,
            children: [
              RecognizePage(
                store: widget.store,
                library: widget.library,
                onTakePhoto: () => _beginImport(
                  ImportKind.camera,
                  defaultName: ProjectNaming.camera(),
                ),
                onSelectPhotos: () => _pickPhotos(),
                onSelectFiles: () => _pickFiles(),
                onSelectPdf: _pickPdf,
                onOpenProject: _openProject,
                onOpenAllProjects: _openAllProjects,
              ),
              ProjectsPage(
                store: widget.store,
                library: widget.library,
                onOpenProject: _openProject,
                onAddProject: () => _chooseSource(allowCreateBlank: true),
              ),
              SettingsPage(store: widget.store),
            ],
          ),
          if (!widget.library.isLoaded || _preparingScan)
            Positioned.fill(
              child: ColoredBox(
                color: Colors.black.withOpacity(0.45),
                child: Center(
                  child: Container(
                    padding: const EdgeInsets.symmetric(horizontal: 22, vertical: 18),
                    decoration: BoxDecoration(
                      color: Colors.black.withOpacity(0.72),
                      borderRadius: BorderRadius.circular(14),
                    ),
                    child: Column(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        const CircularProgressIndicator(color: Colors.white),
                        const SizedBox(height: 12),
                        Text(
                          widget.library.isLoaded ? '正在准备扫描…' : '正在读取项目…',
                          style: const TextStyle(color: Colors.white),
                        ),
                      ],
                    ),
                  ),
                ),
              ),
            ),
        ],
      ),
      bottomNavigationBar: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          if (widget.library.hasPausedTasks)
            PausedTaskBanner(
              recognitionPaused: widget.library.isRecognitionPaused,
              translationPaused: widget.library.isTranslationPaused,
              resumeRecognition: _startRecognition,
              resumeTranslation: _startTranslation,
            ),
          NavigationBar(
            selectedIndex: _tab,
            onDestinationSelected: (index) => setState(() => _tab = index),
            destinations: const [
              NavigationDestination(
                icon: Icon(Icons.camera_outlined),
                selectedIcon: Icon(Icons.camera),
                label: '识别',
              ),
              NavigationDestination(
                icon: Icon(Icons.folder_outlined),
                selectedIcon: Icon(Icons.folder),
                label: '项目',
              ),
              NavigationDestination(
                icon: Icon(Icons.settings_outlined),
                selectedIcon: Icon(Icons.settings),
                label: '设置',
              ),
            ],
          ),
        ],
      ),
    );
  }
}

class PausedTaskBanner extends StatelessWidget {
  const PausedTaskBanner({
    super.key,
    required this.recognitionPaused,
    required this.translationPaused,
    required this.resumeRecognition,
    required this.resumeTranslation,
  });

  final bool recognitionPaused;
  final bool translationPaused;
  final VoidCallback resumeRecognition;
  final VoidCallback resumeTranslation;

  @override
  Widget build(BuildContext context) {
    return Container(
      color: Colors.yellow.withOpacity(0.22),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          if (recognitionPaused)
            _row(context, Icons.filter_center_focus, ProjectQueueTask.recognize.pausedTitle,
                resumeRecognition),
          if (recognitionPaused && translationPaused) const Divider(height: 0.5),
          if (translationPaused)
            _row(context, Icons.translate, ProjectQueueTask.translate.pausedTitle,
                resumeTranslation),
        ],
      ),
    );
  }

  Widget _row(BuildContext context, IconData icon, String title, VoidCallback action) {
    return InkWell(
      onTap: action,
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 10),
        child: Row(
          children: [
            Icon(icon, size: 16),
            const SizedBox(width: 10),
            Expanded(
              child: Text(title, style: const TextStyle(fontSize: 13, fontWeight: FontWeight.w500)),
            ),
            const Icon(Icons.play_circle_fill, size: 20),
          ],
        ),
      ),
    );
  }
}
