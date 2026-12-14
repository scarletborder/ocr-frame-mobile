import 'dart:math' as math;

import 'package:flutter/foundation.dart';
import 'package:image/image.dart' as img;

import 'image_tools.dart';
import 'log_store.dart';
import 'model_stages.dart';
import 'model_store.dart';
import 'models.dart';
import 'projects.dart';
import 'scan_processor.dart';
import 'recognize_pipeline.dart';
import 'translation_language.dart';
import 'translation_runner.dart';

enum ProjectQueueTask {
  recognize,
  translate;

  String get runningTitle => switch (this) {
        ProjectQueueTask.recognize => '当前识别任务正在进行中',
        ProjectQueueTask.translate => '当前翻译任务正在进行中',
      };

  String get pausedTitle => switch (this) {
        ProjectQueueTask.recognize => '当前识别任务暂停中，可以继续',
        ProjectQueueTask.translate => '当前翻译任务暂停中，可以继续',
      };
}

class _QueuedPage {
  const _QueuedPage({
    required this.projectID,
    required this.pageID,
    required this.pageIndex,
    required this.queuedAt,
  });
  final String projectID;
  final String pageID;
  final int pageIndex;
  final DateTime queuedAt;
}

/// 项目库：磁盘清单、导入、识别 / 翻译两条互斥队列。
///
/// 与 iOS `ProjectLibrary` 的口径一致：同一时刻最多一个任务占用模型；
/// 另一条保持「暂停中」（排队意图留在页上），由首页横幅或项目详情一键继续。
class ProjectLibrary extends ChangeNotifier {
  ProjectLibrary(this.disk, this.store);

  final ProjectDisk disk;
  final ModelStore store;

  List<LocalProject> _projects = [];
  List<LocalProject> get projects => List.unmodifiable(_projects);

  bool isLoaded = false;
  String? errorMessage;
  ProjectQueueTask? activeTask;
  bool preparingScan = false;

  Future<void>? _worker;
  String _workerToken = '';
  String? _yieldToken;
  List<_QueuedPage> _recognitionWork = [];
  List<_QueuedPage> _translationWork = [];

  bool get hasQueuedPages => _projects.any((project) => project.hasQueuedPages);
  bool get hasQueuedTranslations => _projects.any((project) => project.hasQueuedTranslations);
  bool get hasPendingWork => hasQueuedPages || hasQueuedTranslations;

  bool get isRecognitionPaused => activeTask != ProjectQueueTask.recognize && hasQueuedPages;
  bool get isTranslationPaused => activeTask != ProjectQueueTask.translate && hasQueuedTranslations;
  bool get hasPausedTasks => isRecognitionPaused || isTranslationPaused;

  List<LocalProject> get recentProjects {
    final sorted = List<LocalProject>.of(_projects);
    sorted.sort((lhs, rhs) {
      final updated = rhs.updatedAt.compareTo(lhs.updatedAt);
      if (updated != 0) return updated;
      final created = rhs.createdAt.compareTo(lhs.createdAt);
      if (created != 0) return created;
      return lhs.id.compareTo(rhs.id);
    });
    return sorted;
  }

  LocalProject? project(String id) {
    for (final project in _projects) {
      if (project.id == id) return project;
    }
    return null;
  }

  ProjectPageAssets assets(String projectID, String pageID) =>
      ProjectPageAssets(disk.pageDirectory(projectID, pageID));

  Future<void> load() async {
    if (isLoaded) return;
    try {
      final history = await disk.load();
      isLoaded = true;
      _projects = history.projects;
      _rebuildWorkList();
      if (history.quarantined.isNotEmpty) {
        errorMessage = '有 ${history.quarantined.length} 个本地项目无法读取，已隔离并清理：'
            '${history.quarantined.take(3).join('、')}'
            '${history.quarantined.length > 3 ? " 等" : ""}';
        LogStore.instance.note('项目：已隔离无法读取的目录 ${history.quarantined.join('、')}',
            level: LogLevel.warn);
      }
    } catch (error) {
      isLoaded = true;
      _report('无法读取项目列表。', error);
    }
    notifyListeners();
  }

  // MARK: - 导入

  Future<({String projectID, String pageID})> append(
    img.Image image, {
    String? projectID,
    required bool enqueue,
  }) async {
    final original = ImageTools.encodePng(image);
    final thumbnail = ImageTools.encodeJpg(
      ImageTools.thumbnail(image, maxDimension: 360),
      quality: 85,
    );
    final now = DateTime.now();
    LocalProject project;
    if (projectID != null) {
      final existing = this.project(projectID);
      if (existing == null) throw Exception('项目已移除。');
      project = existing;
    } else {
      project = LocalProject(
        id: newUuid(),
        documentID: newUuid(),
        name: _defaultName(now),
        createdAt: now,
        updatedAt: now,
      );
    }
    final highest = project.pages.isEmpty
        ? 0
        : project.pages.map((page) => page.pageIndex).reduce(math.max);
    final page = LocalProjectPage(
      id: newUuid(),
      pageIndex: highest + 1,
      queuedAt: enqueue || project.hasQueuedPages ? now : null,
    );
    project.pages.add(page);
    project.updatedAt = now;
    try {
      await disk.append(page, project, original, thumbnail);
    } catch (_) {
      project.pages.removeWhere((item) => item.id == page.id);
      rethrow;
    }
    _publish(project);
    _rebuildWorkList();
    return (projectID: project.id, pageID: page.id);
  }

  Future<bool> rename(String id, String name) async {
    final project = this.project(id);
    if (project == null) return false;
    final trimmed = name.trim();
    if (trimmed.isEmpty) return false;
    if (project.name == trimmed) return true;
    project.name = trimmed;
    project.updatedAt = DateTime.now();
    try {
      await _save(project);
      return true;
    } catch (error) {
      _report('无法重命名项目。', error);
      return false;
    }
  }

  Future<bool> createEmpty(String name) async {
    final trimmed = name.trim();
    if (trimmed.isEmpty) return false;
    final now = DateTime.now();
    final project = LocalProject(
      id: newUuid(),
      documentID: newUuid(),
      name: trimmed,
      createdAt: now,
      updatedAt: now,
    );
    try {
      await disk.save(project);
    } catch (error) {
      _report('无法新建空白项目。', error);
      return false;
    }
    _publish(project);
    return true;
  }

  Future<bool> saveScanSettings(String id, ProjectScanSettings settings) async {
    final project = this.project(id);
    if (project == null) return false;
    project.scanSettings = settings.copy();
    project.updatedAt = DateTime.now();
    try {
      await _save(project);
      return true;
    } catch (error) {
      _report('无法保存项目识别设置。', error);
      return false;
    }
  }

  /// 把项目级覆盖应用到阶段一开关；未 enabled 时原样沿用全局预设。
  ScanProcessingAdjustment scanAdjustmentFor(String id, ScanProcessingAdjustment global) {
    final settings = project(id)?.scanSettings;
    if (settings == null || !settings.enabled) return global;
    return ScanProcessingAdjustment(
      removeMoire: settings.skipMoire ? false : global.removeMoire,
      textDirection: settings.skipOrientation ? false : global.textDirection,
      flattenCurve: settings.skipUnwarp ? false : global.flattenCurve,
    );
  }

  Future<void> remove(Set<String> ids) async {
    for (final id in ids) {
      if (project(id) == null) continue;
      try {
        final removed = disk.detach(id);
        _projects.removeWhere((project) => project.id == id);
        try {
          removed.deleteSync(recursive: true);
        } catch (error) {
          _report('项目已移除，磁盘清理将在下次启动时重试。', error);
        }
      } catch (error) {
        _report('无法移除项目。', error);
      }
    }
    _rebuildWorkList();
    notifyListeners();
  }

  // MARK: - 入队

  Future<bool> enqueue(String id, {required bool reprocess}) async {
    final project = this.project(id);
    if (project == null || project.hasQueuedPages) return false;
    final now = DateTime.now();
    for (final page in project.pages) {
      if (!reprocess && page.status == LocalPageStatus.done) continue;
      page.status = LocalPageStatus.pending;
      page.queuedAt = now;
      page.error = null;
      page.translationQueuedAt = null;
      page.translationStatus = null;
      page.translationError = null;
      page.translationTarget = null;
    }
    if (!project.hasQueuedPages) return false;
    project.updatedAt = now;
    try {
      await _save(project);
      _rebuildWorkList();
      return true;
    } catch (error) {
      _report('无法将项目加入识别队列。', error);
      return false;
    }
  }

  Future<bool> enqueueTranslation(String id, TranslationLanguage target) async {
    final project = this.project(id);
    if (project == null || project.hasQueuedPages) return false;
    final now = DateTime.now();
    var queued = 0;
    for (final page in project.pages) {
      if (page.status != LocalPageStatus.done) continue;
      if (page.translationStatus == LocalTranslationStatus.done &&
          page.translationTarget == target.code) {
        continue;
      }
      page.translationQueuedAt = now;
      page.translationStatus = LocalTranslationStatus.pending;
      page.translationError = null;
      queued += 1;
    }
    if (queued == 0) return false;
    project.updatedAt = now;
    try {
      await _save(project);
      _rebuildWorkList();
      return true;
    } catch (error) {
      _report('无法将项目加入翻译队列。', error);
      return false;
    }
  }

  // MARK: - 队列启停

  Future<void> pauseActiveTask() async {
    final current = _worker;
    if (current == null) return;
    final token = _workerToken;
    _yieldToken = token;
    await current;
    if (_yieldToken == token) _yieldToken = null;
    if (_workerToken == token) {
      activeTask = null;
      notifyListeners();
    }
  }

  void beginScan() {
    preparingScan = true;
    notifyListeners();
  }

  void endScan() {
    preparingScan = false;
    notifyListeners();
  }

  Future<void> startRecognition(ModelStageDirector stages) async {
    if (preparingScan || !hasQueuedPages) return;
    if (activeTask == ProjectQueueTask.recognize && _worker != null && _yieldToken == null) return;
    await pauseActiveTask();
    if (_worker != null || preparingScan || !hasQueuedPages) return;
    _rebuildWorkList();
    final token = newUuid();
    _workerToken = token;
    activeTask = ProjectQueueTask.recognize;
    stages.setQueueBusy(true);
    notifyListeners();
    _worker = _runRecognition(token, stages);
  }

  Future<void> startTranslation(ModelStageDirector stages, TranslationLanguage language) async {
    if (preparingScan || !hasQueuedTranslations) return;
    if (activeTask == ProjectQueueTask.translate && _worker != null && _yieldToken == null) return;
    await pauseActiveTask();
    if (_worker != null || preparingScan || !hasQueuedTranslations) return;
    _rebuildWorkList();
    final token = newUuid();
    _workerToken = token;
    activeTask = ProjectQueueTask.translate;
    stages.setQueueBusy(true);
    notifyListeners();
    _worker = _runTranslation(token, stages, language);
  }

  Future<bool> drain(ModelStageDirector stages, TranslationLanguage language) async {
    if (hasQueuedPages) {
      await startRecognition(stages);
    } else if (hasQueuedTranslations) {
      await startTranslation(stages, language);
    }
    await _worker;
    return !hasPendingWork;
  }

  bool _shouldYield(String token) => _yieldToken == token;

  Future<void> _runRecognition(String token, ModelStageDirector stages) async {
    try {
      try {
        await stages.pipeline();
      } catch (error) {
        _report('识别无法开始。', error);
        return;
      }
      final pipeline = RecognizePipeline();
      while (!_shouldYield(token)) {
        final next = _nextWork(ProjectQueueTask.recognize);
        if (next == null) break;
        await _recognizePage(next, pipeline);
      }
    } finally {
      _finishWorker(token, stages);
    }
  }

  Future<void> _runTranslation(
    String token,
    ModelStageDirector stages,
    TranslationLanguage language,
  ) async {
    try {
      try {
        await stages.translator();
      } catch (error) {
        _report('翻译无法开始。', error);
        return;
      }
      final runner = TranslationRunner(model: store.translationName ?? '翻译模型');
      while (!_shouldYield(token)) {
        final next = _nextWork(ProjectQueueTask.translate);
        if (next == null) break;
        await _translatePage(next, runner, language, token);
      }
    } finally {
      _finishWorker(token, stages);
    }
  }

  void _finishWorker(String token, ModelStageDirector stages) {
    if (_workerToken != token) return;
    _worker = null;
    activeTask = null;
    if (_yieldToken == token) _yieldToken = null;
    stages.setQueueBusy(false);
    notifyListeners();
  }

  // MARK: - 工作列表

  void _rebuildWorkList() {
    final recognition = <_QueuedPage>[];
    final translation = <_QueuedPage>[];
    for (final project in _projects) {
      for (final page in project.pages) {
        if (page.queuedAt != null) {
          recognition.add(_QueuedPage(
            projectID: project.id,
            pageID: page.id,
            pageIndex: page.pageIndex,
            queuedAt: page.queuedAt!,
          ));
        }
        if (page.translationQueuedAt != null) {
          translation.add(_QueuedPage(
            projectID: project.id,
            pageID: page.id,
            pageIndex: page.pageIndex,
            queuedAt: page.translationQueuedAt!,
          ));
        }
      }
    }
    int order(_QueuedPage lhs, _QueuedPage rhs) {
      final time = lhs.queuedAt.compareTo(rhs.queuedAt);
      if (time != 0) return time;
      final project = lhs.projectID.compareTo(rhs.projectID);
      if (project != 0) return project;
      return lhs.pageIndex.compareTo(rhs.pageIndex);
    }

    recognition.sort(order);
    translation.sort(order);
    _recognitionWork = recognition;
    _translationWork = translation;
  }

  _QueuedPage? _nextWork(ProjectQueueTask task) {
    final list = task == ProjectQueueTask.recognize ? _recognitionWork : _translationWork;
    while (list.isNotEmpty) {
      final item = list.removeAt(0);
      if (_isStillQueued(item, task)) return item;
    }
    return null;
  }

  bool _isStillQueued(_QueuedPage item, ProjectQueueTask task) {
    final project = this.project(item.projectID);
    if (project == null) return false;
    for (final page in project.pages) {
      if (page.id != item.pageID) continue;
      return task == ProjectQueueTask.recognize
          ? page.queuedAt != null
          : page.translationQueuedAt != null;
    }
    return false;
  }

  // MARK: - 识别

  Future<void> _recognizePage(_QueuedPage next, RecognizePipeline pipeline) async {
    final assets = this.assets(next.projectID, next.pageID);
    String? failure;
    try {
      final original = assets.original();
      if (original == null) throw Exception('无法读取原图。');
      final output = await pipeline.recognize(original);
      await assets.saveResult(output);
      assets.removeTranslation();
    } catch (error) {
      if (project(next.projectID) == null) return;
      LogStore.instance.note('识别：页面 ${next.pageID} 处理失败，$error', level: LogLevel.error);
      failure = '此页识别失败：$error';
    }
    await _updatePage(next, (page) {
      page.status = failure == null ? LocalPageStatus.done : LocalPageStatus.failed;
      page.error = failure;
      page.queuedAt = null;
      if (failure == null) {
        page.translationQueuedAt = null;
        page.translationStatus = null;
        page.translationTarget = null;
        page.translationError = null;
      }
    });
  }

  // MARK: - 翻译

  Future<void> _translatePage(
    _QueuedPage next,
    TranslationRunner runner,
    TranslationLanguage language,
    String token,
  ) async {
    final assets = this.assets(next.projectID, next.pageID);
    final PageResult result;
    try {
      result = assets.resultMetadata();
    } catch (error) {
      LogStore.instance.note('翻译：页面 ${next.pageID} 读取识别结果失败，$error',
          level: LogLevel.error);
      await _updatePage(next, (page) {
        page.translationQueuedAt = null;
        page.translationStatus = LocalTranslationStatus.failed;
        page.translationTarget = null;
        page.translationError = '此页识别结果无法读取：$error';
      });
      return;
    }

    final existing = assets.translation();
    if (existing != null &&
        existing.target == language.code &&
        existing.hasAnyText &&
        existing.segments.length == result.blocks.length) {
      await _updatePage(next, (page) {
        page.translationQueuedAt = null;
        page.translationStatus = LocalTranslationStatus.done;
        page.translationError = null;
        page.translationTarget = language.code;
      });
      return;
    }

    final segments = List<String>.filled(result.blocks.length, '');
    var elapsed = 0.0;
    var attempted = 0;
    final failed = <int>[];
    for (var index = 0; index < result.blocks.length; index++) {
      final block = result.blocks[index];
      if (!block.recognized || !block.isTextLike || block.regionType == 'page_number') continue;
      final text = block.text.trim();
      if (text.isEmpty) continue;
      if (_shouldYield(token)) return;
      attempted += 1;
      try {
        final (translated, metrics) = await runner.translate(text, language);
        segments[index] = translated;
        elapsed += metrics.seconds;
      } catch (error) {
        failed.add(index);
        LogStore.instance.note('翻译：页面 ${next.pageID} 第 $index 块失败，$error',
            level: LogLevel.warn);
      }
    }
    if (_shouldYield(token)) return;

    if (failed.isNotEmpty) {
      await _updatePage(next, (page) {
        page.translationQueuedAt = null;
        page.translationStatus = LocalTranslationStatus.failed;
        page.translationTarget = null;
        page.translationError = '有 ${failed.length} / $attempted 个块翻译失败，可重新开始翻译。详情见设置中的日志。';
      });
      return;
    }

    final translation = PageTranslation(
      target: language.code,
      targetName: language.name,
      model: runner.model,
      segments: segments,
      seconds: elapsed,
      createdAt: DateTime.now(),
    );
    try {
      await assets.saveTranslation(translation);
    } catch (error) {
      LogStore.instance.note('翻译：页面 ${next.pageID} 写入译文失败，$error',
          level: LogLevel.error);
      await _updatePage(next, (page) {
        page.translationQueuedAt = null;
        page.translationStatus = LocalTranslationStatus.failed;
        page.translationTarget = null;
        page.translationError = '无法保存译文：$error';
      });
      return;
    }
    await _updatePage(next, (page) {
      page.translationQueuedAt = null;
      page.translationStatus = LocalTranslationStatus.done;
      page.translationError = null;
      page.translationTarget = language.code;
    });
  }

  Future<void> _updatePage(
    _QueuedPage next,
    void Function(LocalProjectPage page) mutate,
  ) async {
    final project = this.project(next.projectID);
    if (project == null) return;
    LocalProjectPage? target;
    for (final page in project.pages) {
      if (page.id == next.pageID) {
        target = page;
        break;
      }
    }
    if (target == null) return;
    mutate(target);
    project.updatedAt = DateTime.now();
    try {
      await _save(project);
    } catch (error) {
      _report('无法保存项目状态（设备存储可能已满）。', error);
    }
  }

  // MARK: - 持久化

  Future<void> _save(LocalProject project) async {
    await disk.save(project);
    _publish(project);
  }

  void _publish(LocalProject project) {
    final index = _projects.indexWhere((item) => item.id == project.id);
    if (index >= 0) {
      _projects[index] = project;
    } else {
      _projects.add(project);
    }
    notifyListeners();
  }

  void _report(String message, Object error) {
    errorMessage = '$message\n$error';
    LogStore.instance.note('项目：$message $error', level: LogLevel.error);
    notifyListeners();
  }

  void clearError() {
    errorMessage = null;
    notifyListeners();
  }

  String pageCountLabel(LocalProject project, String target) {
    if (project.hasQueuedTranslations) {
      final summary = project.translationSummary(target);
      return '${summary.translated}/${summary.translatable} 页';
    }
    if (project.hasQueuedPages) return '${project.donePageCount}/${project.pageCount} 页';
    return '${project.pageCount} 页';
  }

  static String _defaultName(DateTime now) {
    String two(int value) => value.toString().padLeft(2, '0');
    return '扫描 ${now.year}年${now.month}月${now.day}日 ${two(now.hour)}:${two(now.minute)}';
  }
}
