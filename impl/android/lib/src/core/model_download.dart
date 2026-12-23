import 'dart:async';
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

enum ModelDownloadPhase { idle, preparing, downloading, installing, completed, failed, cancelled }

enum ModelDownloadFileStatus { waiting, downloading, completed, cancelled, failed }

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

/// 顺序下载一个模型的全部文件；每个文件独立维护进度 / 速度 / ETA。
class ModelDownloadManager extends ChangeNotifier {
  ModelDownloadPhase _phase = ModelDownloadPhase.idle;
  final List<ModelDownloadFileState> _files = [];
  String? _errorMessage;
  bool _cancelled = false;
  bool _disposed = false;
  http.Client? _client;
  Directory? _tempDir;
  String? _accessToken;
  ModelDownloadSource _source = ModelDownloadSource.huggingFace;
  String _repository = kDefaultModelRepository;
  DateTime _lastNotify = DateTime.fromMillisecondsSinceEpoch(0);
  DateTime _lastSample = DateTime.now();
  int _lastSampleBytes = 0;
  double _smoothedSpeed = 0;

  ModelDownloadPhase get phase => _phase;
  List<ModelDownloadFileState> get files => List.unmodifiable(_files);
  String? get errorMessage => _errorMessage;

  bool get isActive =>
      _phase == ModelDownloadPhase.preparing ||
      _phase == ModelDownloadPhase.downloading ||
      _phase == ModelDownloadPhase.installing;

  bool get canCancel =>
      _phase == ModelDownloadPhase.preparing || _phase == ModelDownloadPhase.downloading;

  bool get isFinished =>
      _phase == ModelDownloadPhase.completed ||
      _phase == ModelDownloadPhase.failed ||
      _phase == ModelDownloadPhase.cancelled;

  void _notify({bool force = false}) {
    if (_disposed) return;
    final now = DateTime.now();
    if (!force && now.difference(_lastNotify).inMilliseconds < 100) return;
    _lastNotify = now;
    notifyListeners();
  }

  Future<void> start({
    required ModelDownloadBranch branch,
    required ModelDownloadSource source,
    required Future<void> Function(Directory directory) install,
  }) async {
    if (isActive) cancel();
    _cleanupTemp();
    _files.clear();
    for (final file in branch.files) {
      _files.add(ModelDownloadFileState(file));
    }
    _source = source;
    _repository = branch.repository;
    _errorMessage = null;
    _cancelled = false;
    _phase = ModelDownloadPhase.preparing;
    _notify(force: true);

    if (branch.files.isEmpty) {
      _fail('没有可下载的文件。');
      return;
    }

    try {
      final dir = Directory(p.join(
        Directory.systemTemp.path,
        'vlocr_model_downloads',
        DateTime.now().microsecondsSinceEpoch.toString(),
      ));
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

    _phase = ModelDownloadPhase.downloading;
    _notify(force: true);

    try {
      for (var i = 0; i < _files.length; i++) {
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
      await install(_tempDir!);
      if (_cancelled || _disposed) return;
      _cleanupTemp();
      _phase = ModelDownloadPhase.completed;
      _notify(force: true);
    } on _DownloadCancelled {
      // cancel() 已更新 phase 并清理临时目录。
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

    if (response.contentLength != null && response.contentLength! > 0) {
      state.total = response.contentLength!;
    }

    final destination = File(p.join(_tempDir!.path, file.fileName));
    final sink = destination.openWrite();
    try {
      await for (final chunk in response.stream) {
        if (_cancelled) throw const _DownloadCancelled();
        sink.add(chunk);
        state.downloaded += chunk.length;
        _updateSpeed(state);
        _notify();
      }
      await sink.flush();
    } catch (error) {
      if (_cancelled) throw const _DownloadCancelled();
      if (error is ModelDownloadException) rethrow;
      throw ModelDownloadException('下载中断：$error');
    } finally {
      try {
        await sink.close();
      } catch (_) {}
      _client = null;
      client.close();
    }
  }

  void _updateSpeed(ModelDownloadFileState state) {
    final now = DateTime.now();
    final elapsed = now.difference(_lastSample).inMilliseconds / 1000.0;
    if (elapsed >= 0.25) {
      final delta = state.downloaded - _lastSampleBytes;
      if (delta > 0) {
        final instant = delta / elapsed;
        _smoothedSpeed =
            _smoothedSpeed <= 0 ? instant : _smoothedSpeed * 0.7 + instant * 0.3;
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

  void cancel() {
    if (!isActive) return;
    _cancelled = true;
    _client?.close();
    _client = null;
    for (final state in _files) {
      if (state.status == ModelDownloadFileStatus.downloading) {
        state.status = ModelDownloadFileStatus.cancelled;
        state.speed = 0;
        state.eta = null;
      }
    }
    _cleanupTemp();
    _phase = ModelDownloadPhase.cancelled;
    _notify(force: true);
  }

  void reset() {
    if (isActive) cancel();
    _files.clear();
    _errorMessage = null;
    _cancelled = false;
    _cleanupTemp();
    _phase = ModelDownloadPhase.idle;
    _notify(force: true);
  }

  void _fail(String message) {
    if (_disposed) return;
    for (final state in _files) {
      if (state.status == ModelDownloadFileStatus.downloading) {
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
    _cancelled = true;
    _client?.close();
    _client = null;
    _cleanupTemp();
    _disposed = true;
    super.dispose();
  }
}
