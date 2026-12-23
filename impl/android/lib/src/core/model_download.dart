import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:http/http.dart' as http;
import 'package:path/path.dart' as p;

import 'external_accounts/external_account_store.dart';
import 'model_store.dart';
import 'presets.dart';

/// 下载源。目前只有 HuggingFace；后续接国内镜像时在这里新增一个枚举值即可。
enum ModelDownloadSource {
  huggingFace('HuggingFace', 'assets/icons/huggingface.png');

  const ModelDownloadSource(this.title, this.iconAssetPath);
  final String title;
  /// 分支列表右侧展示的来源图标。
  final String iconAssetPath;

  Uri resolveUrl(String remotePath, {required String repository}) {
    final encodedRepo = repository.split('/').map(Uri.encodeComponent).join('/');
    switch (this) {
      case ModelDownloadSource.huggingFace:
        final encoded = remotePath.split('/').map(Uri.encodeComponent).join('/');
        return Uri.parse(
          'https://huggingface.co/$encodedRepo/resolve/main/$encoded?download=true',
        );
    }
  }
}

class ModelDownloadFile {
  const ModelDownloadFile({
    required this.remotePath,
    required this.fileName,
    required this.expectedBytes,
  });

  final String remotePath;
  final String fileName;
  final int expectedBytes;
}

/// 同一模型槽位下的一个可下载分支（例如 PaddleOCR-VL 原版 / 本项目 SFT 版本）。
class ModelDownloadBranch {
  const ModelDownloadBranch({
    required this.id,
    required this.name,
    this.repository = kDefaultModelRepository,
    required this.files,
    this.sources = const [ModelDownloadSource.huggingFace],
  });

  final String id;
  final String name;
  /// HuggingFace 仓库名（`owner/name`），默认指向 `scb13/VLRecog`。
  final String repository;
  final List<ModelDownloadFile> files;
  /// 该分支允许的下载源；分支列表右侧按顺序展示对应图标。
  final List<ModelDownloadSource> sources;
}

sealed class ModelDownloadDescriptor {
  const ModelDownloadDescriptor();
}

class DirectDownloadDescriptor extends ModelDownloadDescriptor {
  const DirectDownloadDescriptor({required this.branches});

  final List<ModelDownloadBranch> branches;
}

class LicenseRestrictedDescriptor extends ModelDownloadDescriptor {
  const LicenseRestrictedDescriptor(this.url);
  final String url;
}

class UnavailableDownloadDescriptor extends ModelDownloadDescriptor {
  const UnavailableDownloadDescriptor(this.message);
  final String message;
}

const String kDefaultModelRepository = 'scb13/VLRecog';
const String kUpstreamVLRepository = 'PaddlePaddle/PaddleOCR-VL-1.8-GGUF';

const String kLicenseRestrictedUrl =
    'https://huggingface.co/scb13/VLRecog/tree/main/moire-zero-mznet';

const ModelDownloadDescriptor kDemoireDownloadDescriptor =
    LicenseRestrictedDescriptor(kLicenseRestrictedUrl);

ModelDownloadDescriptor _direct(List<ModelDownloadBranch> branches) =>
    DirectDownloadDescriptor(branches: branches);

ModelDownloadDescriptor modelDownloadDescriptorForSlot(ModelSlot slot) {
  switch (slot) {
    case ModelSlot.docaligner:
      return _direct(const [
        ModelDownloadBranch(
          id: 'docaligner-lcnet100',
          name: 'DocAligner LCNet100',
          files: [
            ModelDownloadFile(
              remotePath: 'docaligner-lcnet100-onnx/docaligner-lcnet100.onnx',
              fileName: 'docaligner-lcnet100.onnx',
              expectedBytes: 4767987,
            ),
          ],
        ),
      ]);
    case ModelSlot.mlsd:
      return _direct(const [
        ModelDownloadBranch(
          id: 'mlsd-320-large-fp32',
          name: 'M-LSD 320 large（fp32）',
          files: [
            ModelDownloadFile(
              remotePath: 'mlsd-onnx/M-LSD_320_large_fp32.onnx',
              fileName: 'M-LSD_320_large_fp32.onnx',
              expectedBytes: 6241209,
            ),
          ],
        ),
        ModelDownloadBranch(
          id: 'mlsd-320-tiny-fp16',
          name: 'M-LSD 320 tiny（fp16）',
          files: [
            ModelDownloadFile(
              remotePath: 'mlsd-onnx/M-LSD_320_tiny_fp16.onnx',
              fileName: 'M-LSD_320_tiny_fp16.onnx',
              expectedBytes: 2561768,
            ),
          ],
        ),
        ModelDownloadBranch(
          id: 'mlsd-512-tiny-fp32',
          name: 'M-LSD 512 tiny（fp32）',
          files: [
            ModelDownloadFile(
              remotePath: 'mlsd-onnx/M-LSD_512_tiny_fp32.onnx',
              fileName: 'M-LSD_512_tiny_fp32.onnx',
              expectedBytes: 2560542,
            ),
          ],
        ),
      ]);
    case ModelSlot.orientation:
      return _direct(const [
        ModelDownloadBranch(
          id: 'pp-lcnet-doc-ori',
          name: 'PP-LCNet_x1_0_doc_ori',
          files: [
            ModelDownloadFile(
              remotePath: 'pp-lcnet-x1-0-doc-ori-onnx/PP-LCNet_x1_0_doc_ori_onnx.onnx',
              fileName: 'PP-LCNet_x1_0_doc_ori_onnx.onnx',
              expectedBytes: 6788069,
            ),
          ],
        ),
      ]);
    case ModelSlot.uvdoc:
      return _direct(const [
        ModelDownloadBranch(
          id: 'uvdoc-grid',
          name: 'UVDoc_grid',
          files: [
            ModelDownloadFile(
              remotePath: 'uvdoc-grid-onnx/UVDoc_grid.onnx',
              fileName: 'UVDoc_grid.onnx',
              expectedBytes: 242890,
            ),
            ModelDownloadFile(
              remotePath: 'uvdoc-grid-onnx/UVDoc_grid.onnx.data',
              fileName: 'UVDoc_grid.onnx.data',
              expectedBytes: 31588352,
            ),
          ],
        ),
      ]);
    case ModelSlot.docres:
      return _direct(const [
        ModelDownloadBranch(
          id: 'docres',
          name: 'DocRes',
          files: [
            ModelDownloadFile(
              remotePath: 'docres-onnx/docres.onnx',
              fileName: 'docres.onnx',
              expectedBytes: 61077020,
            ),
          ],
        ),
      ]);
    case ModelSlot.layout:
      return modelDownloadDescriptorForRecognize(RecognizeScheme.vl, RecognizeModelRole.layout);
    case ModelSlot.vlm:
      return modelDownloadDescriptorForRecognize(RecognizeScheme.vl, RecognizeModelRole.vlm);
    case ModelSlot.demoire:
      return kDemoireDownloadDescriptor;
    default:
      return UnavailableDownloadDescriptor('「${slot.title}」暂未提供应用内下载源。');
  }
}

ModelDownloadDescriptor modelDownloadDescriptorForRecognize(
  RecognizeScheme scheme,
  RecognizeModelRole role,
) {
  if (!scheme.isVLLine) {
    return UnavailableDownloadDescriptor('「${scheme.title}」方案的模型暂未提供应用内下载源。');
  }
  switch (role) {
    case RecognizeModelRole.layout:
      return _direct(const [
        ModelDownloadBranch(
          id: 'pp-doclayout-v4',
          name: 'PP-DocLayout V4（PP-DocLayoutV4）',
          files: [
            ModelDownloadFile(
              remotePath: 'pp-doclayout-v4-onnx/PP-DocLayoutV4.onnx',
              fileName: 'PP-DocLayoutV4.onnx',
              expectedBytes: 136864450,
            ),
          ],
        ),
      ]);
    case RecognizeModelRole.vlm:
      if (scheme != RecognizeScheme.vl) {
        return UnavailableDownloadDescriptor('「${scheme.title}」方案的模型暂未提供应用内下载源。');
      }
      return _direct(const [
        ModelDownloadBranch(
          id: 'paddleocr-vl-1.8-original',
          name: 'PaddleOCR-VL-1.8 原版',
          repository: kUpstreamVLRepository,
          files: [
            ModelDownloadFile(
              remotePath: 'PaddleOCR-VL-1.8-GGUF.gguf',
              fileName: 'PaddleOCR-VL-1.8-GGUF.gguf',
              expectedBytes: 935768736,
            ),
          ],
        ),
        ModelDownloadBranch(
          id: 'paddleocr-vl-1.8-epoch12-sft',
          name: 'PaddleOCR-VL-1.8 epoch12 SFT（本项目）',
          files: [
            ModelDownloadFile(
              remotePath:
                  'paddleocr-vl-1.8-epoch12-gguf/PaddleOCR-VL-1.8-epoch12-BF16.gguf',
              fileName: 'PaddleOCR-VL-1.8-epoch12-BF16.gguf',
              expectedBytes: 935768192,
            ),
          ],
        ),
      ]);
    case RecognizeModelRole.mmproj:
      if (scheme != RecognizeScheme.vl) {
        return UnavailableDownloadDescriptor('「${scheme.title}」方案的模型暂未提供应用内下载源。');
      }
      return _direct(const [
        ModelDownloadBranch(
          id: 'paddleocr-vl-1.8-original-mmproj',
          name: 'PaddleOCR-VL-1.8 原版（视觉投影器）',
          repository: kUpstreamVLRepository,
          files: [
            ModelDownloadFile(
              remotePath: 'PaddleOCR-VL-1.8-GGUF-mmproj.gguf',
              fileName: 'PaddleOCR-VL-1.8-GGUF-mmproj.gguf',
              expectedBytes: 881770560,
            ),
          ],
        ),
        ModelDownloadBranch(
          id: 'paddleocr-vl-1.8-epoch12-sft-mmproj',
          name: 'PaddleOCR-VL-1.8 epoch12 SFT（视觉投影器）',
          files: [
            ModelDownloadFile(
              remotePath:
                  'paddleocr-vl-1.8-epoch12-gguf/PaddleOCR-VL-1.8-epoch12-BF16-mmproj.gguf',
              fileName: 'PaddleOCR-VL-1.8-epoch12-BF16-mmproj.gguf',
              expectedBytes: 881770080,
            ),
          ],
        ),
      ]);
  }
}

enum ModelDownloadPhase { idle, preparing, downloading, paused, installing, completed, failed, cancelled }

enum ModelDownloadFileStatus { waiting, downloading, paused, completed, cancelled, failed }

class ModelDownloadFileState {
  ModelDownloadFileState(this.file) : total = file.expectedBytes;

  final ModelDownloadFile file;
  int downloaded = 0;
  int total;
  double speed = 0;
  Duration? eta;
  ModelDownloadFileStatus status = ModelDownloadFileStatus.waiting;

  double get progress => total > 0 ? (downloaded / total).clamp(0.0, 1.0).toDouble() : 0.0;
}

class ModelDownloadFormat {
  static String bytes(int value) {
    if (value < 1024) return '$value B';
    final kb = value / 1024;
    if (kb < 1024) return '${kb.toStringAsFixed(1)} KB';
    final mb = kb / 1024;
    if (mb < 1024) return '${mb.toStringAsFixed(1)} MB';
    return '${(mb / 1024).toStringAsFixed(2)} GB';
  }

  static String speed(double bytesPerSecond) {
    if (bytesPerSecond <= 0 || !bytesPerSecond.isFinite) return '--';
    return '${bytes(bytesPerSecond.round())}/s';
  }

  static String eta(Duration? duration) {
    if (duration == null) return '--';
    final total = duration.inSeconds;
    if (total < 60) return '$total秒';
    final minutes = total ~/ 60;
    final seconds = total % 60;
    if (minutes < 60) return '$minutes分$seconds秒';
    return '${minutes ~/ 60}小时${minutes % 60}分';
  }
}

class ModelDownloadException implements Exception {
  const ModelDownloadException(this.message);
  final String message;

  @override
  String toString() => message;
}

class _DownloadCancelled implements Exception {
  const _DownloadCancelled();
}

/// 分支 / 下载源在下载前的可用性探测结果。
enum ModelDownloadAvailabilityState { checking, available, unavailable }

class ModelDownloadAvailability {
  const ModelDownloadAvailability._(this.state, [this.reason]);

  static const checking = ModelDownloadAvailability._(ModelDownloadAvailabilityState.checking);
  static const available = ModelDownloadAvailability._(ModelDownloadAvailabilityState.available);
  factory ModelDownloadAvailability.unavailable(String reason) =>
      ModelDownloadAvailability._(ModelDownloadAvailabilityState.unavailable, reason);

  final ModelDownloadAvailabilityState state;
  final String? reason;

  bool get isAvailable => state == ModelDownloadAvailabilityState.available;
  bool get isChecking => state == ModelDownloadAvailabilityState.checking;
}

String modelDownloadAvailabilityKey(ModelDownloadBranch branch, ModelDownloadSource source) =>
    '${source.name}|${branch.repository}|${branch.id}';

/// 只发 HEAD 请求，不跟随重定向：公开文件的 302 会指向 CDN；
/// 受审批保护的仓库会直接返回 401/403（例如 121 字节的 GatedRepo 文本），
/// 从而在真正下载前就能把不可用分支 / 下载源标灰并给出原因。
Future<ModelDownloadAvailability> checkModelDownloadAvailability(
  ModelDownloadBranch branch,
  ModelDownloadSource source,
) async {
  String? token;
  try {
    token = await ExternalAccountStore.instance.validAccessToken();
  } catch (_) {
    token = null;
  }
  final signedIn = token != null && token.isNotEmpty;
  if (branch.files.isEmpty) {
    return ModelDownloadAvailability.unavailable('该模型没有可下载的文件。');
  }
  final client = http.Client();
  try {
    for (final file in branch.files) {
      final uri = source.resolveUrl(file.remotePath, repository: branch.repository);
      http.StreamedResponse response;
      try {
        final request = http.Request('HEAD', uri);
        request.followRedirects = false;
        request.headers['Accept'] = 'application/octet-stream';
        if (signedIn) request.headers['Authorization'] = 'Bearer $token';
        response = await client.send(request).timeout(const Duration(seconds: 25));
        await response.stream.drain<void>();
      } catch (_) {
        return ModelDownloadAvailability.unavailable('无法检查下载权限，请检查网络后重试。');
      }
      final result = _evaluateDownloadProbe(response, signedIn: signedIn);
      if (result.isAvailable) continue;
      return result;
    }
    return ModelDownloadAvailability.available;
  } finally {
    client.close();
  }
}

ModelDownloadAvailability _evaluateDownloadProbe(
  http.StreamedResponse response, {
  required bool signedIn,
}) {
  String loginMessage() => signedIn
      ? '当前 HuggingFace 账号尚未获得该仓库的访问审批，请先申请并等待通过。'
      : '需要先登录 HuggingFace 账号，或该仓库尚未批准访问申请。';
  final status = response.statusCode;
  if (status >= 200 && status < 300) {
    final mime = (response.headers['content-type'] ?? '').toLowerCase();
    if (mime.contains('text/html') ||
        mime.contains('text/plain') ||
        mime.contains('application/json')) {
      return ModelDownloadAvailability.unavailable(loginMessage());
    }
    final length = response.contentLength;
    if (length != null && length > 0 && length < 1024) {
      return ModelDownloadAvailability.unavailable('下载源返回了错误页面，而不是模型文件。');
    }
    return ModelDownloadAvailability.available;
  }
  if (status == 301 || status == 302 || status == 303 || status == 307 || status == 308) {
    final location = (response.headers['location'] ?? '').toLowerCase();
    if (location.isEmpty) {
      return ModelDownloadAvailability.unavailable('下载源未给出有效跳转地址。');
    }
    if (location.contains('/login') ||
        location.contains('/join') ||
        location.contains('/oauth') ||
        location.contains('next=')) {
      return ModelDownloadAvailability.unavailable(loginMessage());
    }
    return ModelDownloadAvailability.available;
  }
  if (status == 401) {
    return ModelDownloadAvailability.unavailable(loginMessage());
  }
  if (status == 403) {
    final code = (response.headers['x-error-code'] ?? '').toLowerCase();
    if (code.contains('gated') || code.contains('access') || signedIn) {
      return ModelDownloadAvailability.unavailable('当前账号没有该仓库的下载权限，请先申请并等待审批。');
    }
    return ModelDownloadAvailability.unavailable(loginMessage());
  }
  if (status == 404) {
    return ModelDownloadAvailability.unavailable('仓库或模型文件不存在。');
  }
  if (status == 429) {
    return ModelDownloadAvailability.unavailable('请求过于频繁，请稍后重试。');
  }
  return ModelDownloadAvailability.unavailable('下载源暂时不可用，请稍后重试。');
}

bool _looksLikeErrorChunk(List<int> chunk) {
  if (chunk.isEmpty) return false;
  final sample = latin1.decode(chunk.take(256).toList(), allowInvalid: true);
  final text = sample.trimLeft().toLowerCase();
  return text.startsWith('<!doctype html') ||
      text.startsWith('<html') ||
      text.startsWith('{') ||
      text.startsWith('access to model');
}

/// 一个模型下载任务：内部按文件顺序下载，可独立暂停 / 恢复 / 终止。
class ModelDownloadJob extends ChangeNotifier {
  ModelDownloadJob({
    required this.id,
    required this.title,
    required this.branchName,
    required this.sourceTitle,
    required ModelDownloadBranch branch,
    required ModelDownloadSource source,
    required Future<void> Function(Directory) install,
  })  : _source = source,
        _repository = branch.repository,
        _install = install {
    _files.addAll(branch.files.map(ModelDownloadFileState.new));
  }

  final String id;
  final String title;
  final String branchName;
  final String sourceTitle;

  ModelDownloadPhase _phase = ModelDownloadPhase.idle;
  final List<ModelDownloadFileState> _files = [];
  String? _errorMessage;
  bool _cancelled = false;
  bool _paused = false;
  bool _disposed = false;
  http.Client? _client;
  StreamSubscription<List<int>>? _subscription;
  Completer<void>? _streamDone;
  Completer<void>? _resumeCompleter;
  Directory? _tempDir;
  String? _accessToken;
  ModelDownloadSource _source;
  String _repository;
  Future<void> Function(Directory)? _install;
  DateTime _lastNotify = DateTime.fromMillisecondsSinceEpoch(0);
  DateTime _lastSample = DateTime.now();
  int _lastSampleBytes = 0;
  double _smoothedSpeed = 0;

  ModelDownloadPhase get phase => _phase;
  List<ModelDownloadFileState> get files => List.unmodifiable(_files);
  String? get errorMessage => _errorMessage;

  bool get isPaused => _phase == ModelDownloadPhase.paused;
  bool get isInstalling => _phase == ModelDownloadPhase.installing;
  bool get isFinished =>
      _phase == ModelDownloadPhase.completed ||
      _phase == ModelDownloadPhase.failed ||
      _phase == ModelDownloadPhase.cancelled;
  bool get canPause =>
      _phase == ModelDownloadPhase.preparing || _phase == ModelDownloadPhase.downloading;
  bool get canResume => _phase == ModelDownloadPhase.paused;
  bool get canTerminate =>
      _phase == ModelDownloadPhase.preparing ||
      _phase == ModelDownloadPhase.downloading ||
      _phase == ModelDownloadPhase.paused;

  void _notify({bool force = false}) {
    if (_disposed) return;
    final now = DateTime.now();
    if (!force && now.difference(_lastNotify).inMilliseconds < 100) return;
    _lastNotify = now;
    notifyListeners();
  }

  Future<void> start() async {
    if (_disposed || _phase != ModelDownloadPhase.idle) return;
    _errorMessage = null;
    _cancelled = false;
    _paused = false;
    _phase = ModelDownloadPhase.preparing;
    _notify(force: true);

    if (_files.isEmpty) {
      _fail('没有可下载的文件。');
      return;
    }

    try {
      final dir = Directory(p.join(ModelDownloadCenter.downloadCacheRoot.path, id));
      await dir.create(recursive: true);
      _tempDir = dir;
    } catch (error) {
      _fail('无法创建下载目录：$error');
      return;
    }

    try {
      _accessToken = await ExternalAccountStore.instance.validAccessToken();
    } catch (_) {
      _accessToken = null;
    }
    if (_cancelled || _disposed) return;
    try {
      await _waitIfPaused();
    } on _DownloadCancelled {
      return;
    }
    if (_cancelled || _disposed) return;

    _phase = ModelDownloadPhase.downloading;
    _notify(force: true);

    try {
      for (var i = 0; i < _files.length; i++) {
        if (_cancelled) return;
        await _waitIfPaused();
        if (_cancelled) return;
        final state = _files[i];
        state.status = ModelDownloadFileStatus.downloading;
        state.downloaded = 0;
        state.speed = 0;
        state.eta = null;
        _lastSample = DateTime.now();
        _lastSampleBytes = 0;
        _smoothedSpeed = 0;
        _notify(force: true);

        await _downloadOne(i);
        if (_cancelled) return;

        state.downloaded = state.total > 0 ? state.total : state.downloaded;
        state.status = ModelDownloadFileStatus.completed;
        state.speed = 0;
        state.eta = null;
        _notify(force: true);
      }

      if (_cancelled) return;
      _phase = ModelDownloadPhase.installing;
      _notify(force: true);
      final installer = _install;
      if (installer == null) throw const ModelDownloadException('缺少安装步骤。');
      await installer(_tempDir!);
      _install = null;
      if (_cancelled || _disposed) return;
      _cleanupTemp();
      _phase = ModelDownloadPhase.completed;
      _notify(force: true);
    } on _DownloadCancelled {
      // terminate() 已更新 phase 并清理临时目录。
    } catch (error) {
      if (_cancelled || _disposed) return;
      _fail(error is ModelDownloadException ? error.message : '下载失败：$error');
    }
  }

  Future<void> _downloadOne(int index) async {
    final state = _files[index];
    final file = state.file;
    final uri = _source.resolveUrl(file.remotePath, repository: _repository);
    final client = http.Client();
    _client = client;

    http.StreamedResponse response;
    try {
      final request = http.Request('GET', uri);
      request.headers['Accept'] = 'application/octet-stream';
      final token = _accessToken;
      if (token != null && token.isNotEmpty) {
        request.headers['Authorization'] = 'Bearer $token';
      }
      response = await client.send(request);
    } catch (error) {
      _client = null;
      client.close();
      if (_cancelled) throw const _DownloadCancelled();
      throw ModelDownloadException('无法连接下载服务器：$error');
    }

    if (response.statusCode < 200 || response.statusCode >= 300) {
      _client = null;
      client.close();
      throw ModelDownloadException(_httpMessage(response.statusCode));
    }
    final mime = (response.headers['content-type'] ?? '').toLowerCase();
    if (mime.contains('text/html') ||
        mime.contains('text/plain') ||
        mime.contains('application/json')) {
      _client = null;
      client.close();
      throw const ModelDownloadException(
        '下载源返回的是错误页面，而不是模型文件。请确认已登录 HuggingFace 并获得仓库访问审批。',
      );
    }
    if (response.contentLength != null && response.contentLength! > 0) {
      state.total = response.contentLength!;
      if (file.expectedBytes > 0 && response.contentLength! != file.expectedBytes) {
        _client = null;
        client.close();
        throw const ModelDownloadException(
          '下载文件大小与预期不符（可能模型文件已更新，或下载源返回了错误页面）。',
        );
      }
    }

    final destination = File(p.join(_tempDir!.path, file.fileName));
    final sink = destination.openWrite();
    var sinkClosed = false;
    final done = Completer<void>();
    _streamDone = done;
    late StreamSubscription<List<int>> subscription;
    var checkedFirstChunk = false;
    subscription = response.stream.listen(
      (chunk) {
        if (_cancelled) return;
        if (!checkedFirstChunk && chunk.isNotEmpty) {
          checkedFirstChunk = true;
          if (_looksLikeErrorChunk(chunk)) {
            if (!done.isCompleted) {
              done.completeError(const ModelDownloadException(
                '下载源返回的是错误页面，而不是模型文件。',
              ));
            }
            return;
          }
        }
        sink.add(chunk);
        state.downloaded += chunk.length;
        _updateSpeed(state);
        _notify();
      },
      onError: (Object error, StackTrace stackTrace) {
        if (!done.isCompleted) done.completeError(error, stackTrace);
      },
      onDone: () {
        if (!done.isCompleted) done.complete();
      },
      cancelOnError: true,
    );
    _subscription = subscription;
    if (_paused) subscription.pause();

    try {
      await done.future;
      if (_cancelled) throw const _DownloadCancelled();
      await sink.flush();
      await sink.close();
      sinkClosed = true;
      final actual = destination.lengthSync();
      if (file.expectedBytes > 0 && actual != file.expectedBytes) {
        throw const ModelDownloadException(
          '下载文件大小与预期不符（可能模型文件已更新，或下载源返回了错误页面）。',
        );
      }
    } catch (error) {
      if (!sinkClosed) {
        try {
          await sink.close();
        } catch (_) {}
      }
      try {
        if (destination.existsSync()) destination.deleteSync();
      } catch (_) {}
      if (_cancelled || error is _DownloadCancelled) throw const _DownloadCancelled();
      if (error is ModelDownloadException) rethrow;
      throw ModelDownloadException('下载中断：$error');
    } finally {
      _streamDone = null;
      _subscription = null;
      _client = null;
      client.close();
      if (!sinkClosed) {
        try {
          await sink.close();
        } catch (_) {}
      }
    }
  }

  Future<void> _waitIfPaused() async {
    while (_paused && !_cancelled && !_disposed) {
      final completer = _resumeCompleter ??= Completer<void>();
      await completer.future;
    }
    if (_cancelled || _disposed) throw const _DownloadCancelled();
  }

  void pause() {
    if (!canPause || _disposed) return;
    _paused = true;
    _phase = ModelDownloadPhase.paused;
    _subscription?.pause();
    for (final state in _files) {
      if (state.status == ModelDownloadFileStatus.downloading) {
        state.status = ModelDownloadFileStatus.paused;
        state.speed = 0;
        state.eta = null;
      }
    }
    _notify(force: true);
  }

  void resume() {
    if (!canResume || _disposed) return;
    _paused = false;
    _phase = ModelDownloadPhase.downloading;
    for (final state in _files) {
      if (state.status == ModelDownloadFileStatus.paused) {
        state.status = ModelDownloadFileStatus.downloading;
      }
    }
    _lastSample = DateTime.now();
    _lastSampleBytes = 0;
    _smoothedSpeed = 0;
    _subscription?.resume();
    final completer = _resumeCompleter;
    _resumeCompleter = null;
    if (completer != null && !completer.isCompleted) completer.complete();
    _notify(force: true);
  }

  void terminate() {
    if (_disposed || isFinished || isInstalling) return;
    _cancelled = true;
    _paused = false;
    _phase = ModelDownloadPhase.cancelled;
    _install = null;
    final subscription = _subscription;
    _subscription = null;
    try {
      subscription?.cancel();
    } catch (_) {}
    final streamDone = _streamDone;
    if (streamDone != null && !streamDone.isCompleted) {
      streamDone.completeError(const _DownloadCancelled());
    }
    final resume = _resumeCompleter;
    _resumeCompleter = null;
    if (resume != null && !resume.isCompleted) resume.complete();
    _client?.close();
    _client = null;
    for (final state in _files) {
      if (state.status == ModelDownloadFileStatus.downloading ||
          state.status == ModelDownloadFileStatus.paused ||
          state.status == ModelDownloadFileStatus.waiting) {
        state.status = ModelDownloadFileStatus.cancelled;
        state.speed = 0;
        state.eta = null;
      }
    }
    _cleanupTemp();
    _notify(force: true);
  }

  void _updateSpeed(ModelDownloadFileState state) {
    final now = DateTime.now();
    final elapsed = now.difference(_lastSample).inMilliseconds / 1000.0;
    if (elapsed >= 0.25) {
      final delta = state.downloaded - _lastSampleBytes;
      if (delta > 0) {
        final instant = delta / elapsed;
        _smoothedSpeed = _smoothedSpeed <= 0 ? instant : _smoothedSpeed * 0.7 + instant * 0.3;
      }
      _lastSample = now;
      _lastSampleBytes = state.downloaded;
    }
    state.speed = _smoothedSpeed;
    if (_smoothedSpeed > 1 && state.total > state.downloaded) {
      final seconds = (state.total - state.downloaded) / _smoothedSpeed;
      state.eta = Duration(milliseconds: (seconds * 1000).round());
    } else {
      state.eta = null;
    }
  }

  void _fail(String message) {
    if (_disposed) return;
    _paused = false;
    _install = null;
    for (final state in _files) {
      if (state.status == ModelDownloadFileStatus.downloading ||
          state.status == ModelDownloadFileStatus.paused) {
        state.status = ModelDownloadFileStatus.failed;
        state.speed = 0;
        state.eta = null;
      }
    }
    _cleanupTemp();
    _errorMessage = message;
    _phase = ModelDownloadPhase.failed;
    _notify(force: true);
  }

  void _cleanupTemp() {
    final dir = _tempDir;
    _tempDir = null;
    if (dir != null && dir.existsSync()) {
      try {
        dir.deleteSync(recursive: true);
      } catch (_) {}
    }
  }

  String _httpMessage(int status) {
    if (status == 401 || status == 403) {
      return '无法下载：需要 HuggingFace 登录或仓库访问授权。请到「设置 → 外部账号」登录，并确认账号已获得该仓库访问权限。';
    }
    if (status == 404) return '下载失败：仓库中找不到该模型文件（404）。';
    if (status == 429) return '下载失败：请求过于频繁（429），请稍后重试。';
    return '下载失败：服务器返回 HTTP $status。';
  }

  @override
  void dispose() {
    if (_disposed) return;
    _disposed = true;
    _cancelled = true;
    _paused = false;
    try {
      _subscription?.cancel();
    } catch (_) {}
    _subscription = null;
    _client?.close();
    _client = null;
    final streamDone = _streamDone;
    _streamDone = null;
    if (streamDone != null && !streamDone.isCompleted) {
      streamDone.completeError(const _DownloadCancelled());
    }
    final resume = _resumeCompleter;
    _resumeCompleter = null;
    if (resume != null && !resume.isCompleted) resume.complete();
    _cleanupTemp();
    super.dispose();
  }
}

/// 全局下载中心：多个模型可并行下载，每个任务独立暂停 / 恢复 / 终止。
class ModelDownloadCenter extends ChangeNotifier {
  ModelDownloadCenter._();

  static final ModelDownloadCenter instance = ModelDownloadCenter._();

  static Directory get downloadCacheRoot =>
      Directory(p.join(Directory.systemTemp.path, 'vlocr_model_downloads'));

  final List<ModelDownloadJob> _jobs = [];
  final Map<String, VoidCallback> _jobListeners = {};

  List<ModelDownloadJob> get jobs => List.unmodifiable(_jobs);

  /// 仅统计当前真正处于下载中的文件；等待、暂停、已完成、失败、已终止都不计入。
  int get activeFileCount => _jobs.fold(
        0,
        (sum, job) =>
            sum +
            job.files
                .where((state) => state.status == ModelDownloadFileStatus.downloading)
                .length,
      );

  bool get hasInstallingJob => _jobs.any((job) => job.phase == ModelDownloadPhase.installing);

  ModelDownloadJob start({
    required String title,
    required ModelDownloadBranch branch,
    required ModelDownloadSource source,
    required Future<void> Function(Directory) install,
  }) {
    final id = DateTime.now().microsecondsSinceEpoch.toString();
    final job = ModelDownloadJob(
      id: id,
      title: title,
      branchName: branch.name,
      sourceTitle: source.title,
      branch: branch,
      source: source,
      install: install,
    );
    void listener() => notifyListeners();
    _jobListeners[id] = listener;
    job.addListener(listener);
    _jobs.insert(0, job);
    notifyListeners();
    unawaited(job.start());
    return job;
  }

  void pause(ModelDownloadJob job) {
    if (_jobs.contains(job)) job.pause();
  }

  void resume(ModelDownloadJob job) {
    if (_jobs.contains(job)) job.resume();
  }

  void terminate(ModelDownloadJob job) {
    if (_jobs.contains(job)) job.terminate();
  }

  /// 清空列表并删除下载缓存目录；不会删除已经安装到 Models/ 的模型。
  Future<void> clearAll() async {
    if (hasInstallingJob) return;
    final snapshot = List<ModelDownloadJob>.of(_jobs);
    for (final job in snapshot) {
      job.terminate();
    }
    for (final job in snapshot) {
      final listener = _jobListeners.remove(job.id);
      if (listener != null) job.removeListener(listener);
      job.dispose();
    }
    _jobs.clear();
    notifyListeners();
    try {
      final root = downloadCacheRoot;
      if (root.existsSync()) root.deleteSync(recursive: true);
    } catch (_) {}
  }
}
