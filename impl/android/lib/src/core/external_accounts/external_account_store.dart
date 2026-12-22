import 'dart:async';

import 'package:flutter/foundation.dart';

import '../log_store.dart';
import 'huggingface_oauth.dart';
import 'oauth_credential.dart';
import 'oauth_credential_store.dart';

/// 「设置 → 外部账号」的状态源：登录状态、登录/注销、凭据恢复与自动 refresh。
///
/// - 登录成功：写安全存储后再切到「已登录」。
/// - 注销：只清除本机凭据，状态回到「未登录」。
/// - refresh：同一时刻只允许一个 refresh 请求（单飞），HF 轮换的新 refresh_token
///   必须覆盖保存；只有明确失效（invalid_grant / 400 / 401）才清除凭据，
///   网络错误保留凭据，等待下次重试。
class ExternalAccountStore extends ChangeNotifier {
  ExternalAccountStore._();

  static final ExternalAccountStore instance = ExternalAccountStore._();

  final HuggingFaceOAuthClient _client = HuggingFaceOAuthClient();
  final OAuthCredentialStore _store = OAuthCredentialStore();

  OAuthCredential? _credential;
  bool _busy = false;
  bool _loaded = false;
  String? _message;
  Future<OAuthCredential>? _refreshFuture;

  bool get huggingFaceSignedIn => _credential != null;
  bool get huggingFaceBusy => _busy;
  bool get isLoaded => _loaded;
  String? get message => _message;

  String? takeMessage() {
    final value = _message;
    _message = null;
    return value;
  }

  Future<void> load() async {
    if (_loaded) return;
    _loaded = true;
    try {
      _credential = await _store.load();
      if (_credential != null) {
        LogStore.instance.note('外部账号：HuggingFace 已从本机凭据恢复登录状态');
      }
    } catch (error) {
      _credential = null;
      LogStore.instance.note('外部账号：读取 HuggingFace 凭据失败，$error', level: LogLevel.warn);
    }
    notifyListeners();
  }

  Future<void> signInHuggingFace() async {
    if (_busy) return;
    _busy = true;
    _message = null;
    notifyListeners();
    try {
      final next = await _client.signIn();
      try {
        await _store.save(next);
      } catch (error) {
        _message = '无法保存 HuggingFace 凭据，请重试。';
        LogStore.instance.note('外部账号：保存 HuggingFace 凭据失败，$error', level: LogLevel.warn);
        return;
      }
      _credential = next;
      LogStore.instance.note('外部账号：HuggingFace 登录成功');
    } on OAuthException catch (error) {
      if (error.code == 'cancelled') {
        LogStore.instance.note('外部账号：HuggingFace 登录已取消');
      } else {
        _message = error.message;
        LogStore.instance.note('外部账号：HuggingFace 登录失败，${error.message}', level: LogLevel.warn);
      }
    } catch (error) {
      _message = 'HuggingFace 登录失败，请重试。';
      LogStore.instance.note('外部账号：HuggingFace 登录失败，$error', level: LogLevel.warn);
    } finally {
      _busy = false;
      notifyListeners();
    }
  }

  Future<void> signOutHuggingFace() async {
    if (_busy) return;
    _busy = true;
    notifyListeners();
    try {
      await _store.delete();
      _credential = null;
      _message = null;
      LogStore.instance.note('外部账号：HuggingFace 已注销');
    } catch (error) {
      _message = '无法清除 HuggingFace 凭据，请重试。';
      LogStore.instance.note('外部账号：清除 HuggingFace 凭据失败，$error', level: LogLevel.warn);
    } finally {
      _busy = false;
      notifyListeners();
    }
  }

  /// 设置页出现时调用：只有 access token 已过期才静默刷新。
  Future<void> refreshExpiredCredentialIfNeeded() async {
    final current = _credential;
    if (current == null || !current.isExpired()) return;
    try {
      await _refreshIfNeeded(current);
    } catch (_) {
      // 错误已在 _performRefresh 内记录；网络失败保留凭据等待重试。
    }
  }

  /// 供后续模型下载等调用方获取可用 access token；必要时自动 refresh。
  Future<String?> validAccessToken() async {
    final current = _credential;
    if (current == null) return null;
    if (!current.isExpired()) return current.accessToken;
    final refreshed = await _refreshIfNeeded(current);
    return refreshed.accessToken;
  }

  /// DEBUG 构建验收用：长按外部账号行触发，Release 不提供入口。
  Future<void> debugForceRefresh() async {
    if (!kDebugMode) return;
    final current = _credential;
    if (current == null) {
      _message = '尚未登录 HuggingFace。';
      return;
    }
    try {
      await _refreshIfNeeded(current);
      _message = 'HuggingFace 凭据已刷新。';
    } on OAuthException catch (error) {
      _message = error.message;
    } catch (_) {
      _message = 'HuggingFace 凭据刷新失败，请检查网络后重试。';
    }
  }

  Future<OAuthCredential> _refreshIfNeeded(OAuthCredential current) {
    final existing = _refreshFuture;
    if (existing != null) return existing;
    late final Future<OAuthCredential> future;
    future = _performRefresh(current).whenComplete(() {
      if (identical(_refreshFuture, future)) _refreshFuture = null;
    });
    _refreshFuture = future;
    return future;
  }

  Future<OAuthCredential> _performRefresh(OAuthCredential current) async {
    try {
      final refreshed = await _client.refresh(current);
      await _store.save(refreshed);
      _credential = refreshed;
      notifyListeners();
      LogStore.instance.note('外部账号：HuggingFace 凭据已刷新');
      return refreshed;
    } on OAuthException catch (error) {
      if (error.invalidCredential) {
        try {
          await _store.delete();
        } catch (_) {}
        _credential = null;
        _message = error.message;
        notifyListeners();
        LogStore.instance.note('外部账号：HuggingFace 登录已过期，请重新登录', level: LogLevel.warn);
      } else {
        LogStore.instance.note('外部账号：HuggingFace 刷新失败，${error.message}', level: LogLevel.warn);
      }
      rethrow;
    } catch (error) {
      LogStore.instance.note('外部账号：HuggingFace 刷新失败，$error', level: LogLevel.warn);
      rethrow;
    }
  }
}
