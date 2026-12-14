import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:image/image.dart' as img;
import 'package:path/path.dart' as p;

import 'models.dart';

String newUuid() {
  final random = Random.secure();
  final bytes = List<int>.generate(16, (_) => random.nextInt(256));
  bytes[6] = (bytes[6] & 0x0f) | 0x40;
  bytes[8] = (bytes[8] & 0x3f) | 0x80;
  String hex(int value) => value.toRadixString(16).padLeft(2, '0');
  final text = bytes.map(hex).join();
  return '${text.substring(0, 8)}-${text.substring(8, 12)}-'
      '${text.substring(12, 16)}-${text.substring(16, 20)}-${text.substring(20)}';
}

bool isUuid(String value) => RegExp(
      r'^[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-'
      r'[0-9a-fA-F]{4}-[0-9a-fA-F]{12}$',
    ).hasMatch(value);

String _iso(DateTime value) => value.toUtc().toIso8601String();

DateTime _date(Object? value) =>
    DateTime.tryParse(value as String? ?? '')?.toLocal() ?? DateTime.now();

class TranslationSummary {
  const TranslationSummary({required this.translated, required this.translatable});
  final int translated;
  final int translatable;

  bool get needsWork => translated < translatable;
  bool get isComplete => translatable > 0 && translated == translatable;
}

class LocalProjectPage {
  LocalProjectPage({
    required this.id,
    required this.pageIndex,
    this.status = LocalPageStatus.pending,
    this.queuedAt,
    this.error,
    this.translationQueuedAt,
    this.translationStatus,
    this.translationError,
    this.translationTarget,
  });

  final String id;
  final int pageIndex;
  LocalPageStatus status;
  DateTime? queuedAt;
  String? error;

  DateTime? translationQueuedAt;
  LocalTranslationStatus? translationStatus;
  String? translationError;
  String? translationTarget;

  factory LocalProjectPage.fromJson(Map<String, dynamic> json) => LocalProjectPage(
        id: json['id'] as String? ?? newUuid(),
        pageIndex: (json['page_index'] as num?)?.toInt() ?? 0,
        status: LocalPageStatus.values.firstWhere(
          (value) => value.name == json['status'],
          orElse: () => LocalPageStatus.pending,
        ),
        queuedAt: json['queued_at'] == null ? null : _date(json['queued_at']),
        error: json['error'] as String?,
        translationQueuedAt:
            json['translation_queued_at'] == null ? null : _date(json['translation_queued_at']),
        translationStatus: json['translation_status'] == null
            ? null
            : LocalTranslationStatus.values.firstWhere(
                (value) => value.name == json['translation_status'],
                orElse: () => LocalTranslationStatus.pending,
              ),
        translationError: json['translation_error'] as String?,
        translationTarget: json['translation_target'] as String?,
      );

  Map<String, dynamic> toJson() => {
        'id': id,
        'page_index': pageIndex,
        'status': status.name,
        'queued_at': queuedAt == null ? null : _iso(queuedAt!),
        'error': error,
        'translation_queued_at': translationQueuedAt == null ? null : _iso(translationQueuedAt!),
        'translation_status': translationStatus?.name,
        'translation_error': translationError,
        'translation_target': translationTarget,
      };
}

enum LocalPageStatus { pending, done, failed }

enum LocalTranslationStatus { pending, done, failed }

class LocalProject {
  LocalProject({
    required this.id,
    required this.documentID,
    required this.name,
    required this.createdAt,
    required this.updatedAt,
    List<LocalProjectPage>? pages,
    ProjectScanSettings? scanSettings,
  }) : pages = pages ?? <LocalProjectPage>[],
       scanSettings = scanSettings ?? ProjectScanSettings();

  final String id;
  final String documentID;
  String name;
  final DateTime createdAt;
  DateTime updatedAt;
  final List<LocalProjectPage> pages;
  ProjectScanSettings scanSettings;

  int get pageCount => pages.length;
  int get donePageCount => pages.where((page) => page.status == LocalPageStatus.done).length;
  bool get hasQueuedPages => pages.any((page) => page.queuedAt != null);
  bool get hasQueuedTranslations => pages.any((page) => page.translationQueuedAt != null);

  TranslationSummary translationSummary(String target) {
    var translated = 0;
    var translatable = 0;
    for (final page in pages) {
      if (page.status != LocalPageStatus.done) continue;
      translatable += 1;
      if (page.translationStatus == LocalTranslationStatus.done &&
          page.translationTarget == target) {
        translated += 1;
      }
    }
    return TranslationSummary(translated: translated, translatable: translatable);
  }

  bool needsTranslation(String target) => translationSummary(target).needsWork;

  List<String> get recordedTranslationTargets {
    final values = <String>{};
    for (final page in pages) {
      if (page.translationStatus == LocalTranslationStatus.done && page.translationTarget != null) {
        values.add(page.translationTarget!);
      }
    }
    return values.toList(growable: false)..sort();
  }

  factory LocalProject.fromJson(Map<String, dynamic> json) => LocalProject(
        id: json['id'] as String? ?? newUuid(),
        documentID: json['document_id'] as String? ?? newUuid(),
        name: json['name'] as String? ?? '未命名项目',
        createdAt: _date(json['created_at']),
        updatedAt: _date(json['updated_at']),
        pages: ((json['pages'] as List?) ?? const [])
            .whereType<Map>()
            .map((value) => LocalProjectPage.fromJson(Map<String, dynamic>.from(value)))
            .toList(),
        scanSettings: json['scan_settings'] == null
            ? ProjectScanSettings()
            : ProjectScanSettings.fromJson(Map<String, dynamic>.from(json['scan_settings'] as Map)),
      );

  Map<String, dynamic> toJson() => {
        'id': id,
        'document_id': documentID,
        'name': name,
        'created_at': _iso(createdAt),
        'updated_at': _iso(updatedAt),
        'pages': pages.map((page) => page.toJson()).toList(growable: false),
        'scan_settings': scanSettings.toJson(),
      };
}

/// 项目生命周期的识别覆盖设置。默认 disabled，沿用全局「模型预设」的开关；
/// 用户 enabled 某一项后，该项目在阶段一处理材料时覆盖全局值。
class ProjectScanSettings {
  ProjectScanSettings({
    this.enabled = false,
    this.skipMoire = false,
    this.skipOrientation = false,
    this.skipUnwarp = false,
  });

  bool enabled;
  bool skipMoire;
  bool skipOrientation;
  bool skipUnwarp;

  factory ProjectScanSettings.fromJson(Map<String, dynamic> json) => ProjectScanSettings(
        enabled: json['enabled'] as bool? ?? false,
        skipMoire: json['skip_moire'] as bool? ?? false,
        skipOrientation: json['skip_orientation'] as bool? ?? false,
        skipUnwarp: json['skip_unwarp'] as bool? ?? false,
      );

  Map<String, dynamic> toJson() => {
        'enabled': enabled,
        'skip_moire': skipMoire,
        'skip_orientation': skipOrientation,
        'skip_unwarp': skipUnwarp,
      };

  ProjectScanSettings copy() => ProjectScanSettings(
        enabled: enabled,
        skipMoire: skipMoire,
        skipOrientation: skipOrientation,
        skipUnwarp: skipUnwarp,
      );
}

class ProjectHistory {
  ProjectHistory({List<LocalProject>? projects, List<String>? quarantined})
      : projects = projects ?? <LocalProject>[],
        quarantined = quarantined ?? <String>[];

  final List<LocalProject> projects;
  final List<String> quarantined;
}

class ProjectDisk {
  ProjectDisk(this.root);

  final Directory root;

  static ProjectDisk applicationStorage(Directory applicationSupport) =>
      ProjectDisk(Directory(p.join(applicationSupport.path, 'Projects')));

  Future<ProjectHistory> load() async {
    if (!root.existsSync()) root.createSync(recursive: true);
    final history = ProjectHistory();
    final entries = root.listSync();
    for (final entry in entries) {
      final name = p.basename(entry.path);
      if (name.startsWith('.removed-')) {
        try {
          entry.deleteSync(recursive: true);
        } catch (_) {
          history.quarantined.add(name);
        }
        continue;
      }
      if (!isUuid(name)) continue;
      final manifest = File(p.join(entry.path, 'project.json'));
      if (!manifest.existsSync()) {
        try {
          entry.deleteSync(recursive: true);
        } catch (_) {}
        history.quarantined.add(name);
        continue;
      }
      try {
        final json = jsonDecode(manifest.readAsStringSync()) as Map<String, dynamic>;
        final project = LocalProject.fromJson(json);
        if (project.id != name) throw const FormatException('project id 与目录名不一致');
        history.projects.add(project);
        _removeOrphanPages(project, Directory(entry.path));
      } catch (_) {
        final target = p.join(root.path, '.unreadable-$name-${newUuid()}');
        try {
          entry.renameSync(target);
        } catch (_) {}
        history.quarantined.add(name);
      }
    }
    return history;
  }

  void _removeOrphanPages(LocalProject project, Directory folder) {
    final known = project.pages.map((page) => page.id).toSet();
    try {
      for (final child in folder.listSync()) {
        final name = p.basename(child.path);
        if (!isUuid(name) || known.contains(name)) continue;
        try {
          child.deleteSync(recursive: true);
        } catch (_) {}
      }
    } catch (_) {}
  }

  Future<void> save(LocalProject project) async {
    final folder = directory(project.id);
    if (!folder.existsSync()) folder.createSync(recursive: true);
    await _writeAtomic(
      File(p.join(folder.path, 'project.json')),
      utf8.encode(const JsonEncoder.withIndent('  ').convert(project.toJson())),
    );
  }

  Future<void> append(
    LocalProjectPage page,
    LocalProject project,
    Uint8List image,
    Uint8List thumbnail,
  ) async {
    final folder = pageDirectory(project.id, page.id);
    final projectFolder = directory(project.id);
    final isNew = project.pageCount == 1;
    try {
      if (!folder.existsSync()) folder.createSync(recursive: true);
      await _writeAtomic(File(p.join(folder.path, 'original.png')), image);
      await _writeAtomic(File(p.join(folder.path, 'thumb.jpg')), thumbnail);
      await save(project);
    } catch (_) {
      try {
        (isNew ? projectFolder : folder).deleteSync(recursive: true);
      } catch (_) {}
      rethrow;
    }
  }

  Directory detach(String id) {
    final removed = Directory(p.join(root.path, '.removed-$id'));
    if (removed.existsSync()) {
      try {
        removed.deleteSync(recursive: true);
      } catch (_) {}
    }
    directory(id).renameSync(removed.path);
    return removed;
  }

  Directory pageDirectory(String projectID, String pageID) =>
      Directory(p.join(directory(projectID).path, pageID));

  Directory directory(String id) => Directory(p.join(root.path, id));

  Future<void> _writeAtomic(File file, List<int> bytes) async {
    final temporary = File('${file.path}.tmp');
    await temporary.writeAsBytes(bytes, flush: true);
    if (file.existsSync()) {
      try {
        file.deleteSync();
      } catch (_) {}
    }
    await temporary.rename(file.path);
  }
}

class ProjectPageAssets {
  ProjectPageAssets(this.folder);

  final Directory folder;

  String get originalPath => p.join(folder.path, 'original.png');
  String get thumbnailPath => p.join(folder.path, 'thumb.jpg');
  String get _displayPath => p.join(folder.path, 'preview.png');
  String get _resultPath => p.join(folder.path, 'result.json');
  String get translationPath => p.join(folder.path, 'translation.json');

  img.Image? original() => _image(File(originalPath));

  img.Image? thumbnail() => _image(File(thumbnailPath));

  PageResult resultMetadata() {
    final file = File(_resultPath);
    final json = jsonDecode(file.readAsStringSync()) as Map<String, dynamic>;
    return PageResult.fromJson(json);
  }

  PageOutput result() {
    final metadata = resultMetadata();
    final preview = File(_displayPath);
    final bytes = preview.existsSync() ? preview.readAsBytesSync() : Uint8List(0);
    return PageOutput(
      imagePng: bytes,
      originalPath: originalPath,
      markdown: metadata.markdown,
      blocks: metadata.blocks,
      seconds: metadata.seconds,
      geometryNote: metadata.geometryNote,
    );
  }

  Future<void> saveResult(PageOutput output) async {
    if (!folder.existsSync()) folder.createSync(recursive: true);
    await File(_displayPath).writeAsBytes(output.imagePng, flush: true);
    final metadata = PageResult(
      markdown: output.markdown,
      blocks: output.blocks,
      seconds: output.seconds,
      geometryNote: output.geometryNote,
    );
    await File(_resultPath).writeAsString(jsonEncode(metadata.toJson()), flush: true);
  }

  PageTranslation? translation() {
    final file = File(translationPath);
    if (!file.existsSync()) return null;
    try {
      return PageTranslation.fromJson(jsonDecode(file.readAsStringSync()) as Map<String, dynamic>);
    } catch (_) {
      return null;
    }
  }

  Future<void> saveTranslation(PageTranslation translation) async {
    if (!folder.existsSync()) folder.createSync(recursive: true);
    await File(translationPath).writeAsString(jsonEncode(translation.toJson()), flush: true);
  }

  void removeTranslation() {
    final file = File(translationPath);
    if (!file.existsSync()) return;
    try {
      file.deleteSync();
    } catch (_) {}
  }

  img.Image? _image(File file) {
    if (!file.existsSync()) return null;
    try {
      return img.decodeImage(file.readAsBytesSync());
    } catch (_) {
      return null;
    }
  }
}
