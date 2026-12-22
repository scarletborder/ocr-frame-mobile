import 'dart:async';
import 'dart:convert';
import 'dart:math';

import 'package:crypto/crypto.dart';
import 'package:flutter/services.dart';
import 'package:flutter_web_auth_2/flutter_web_auth_2.dart';
import 'package:http/http.dart' as http;

import 'oauth_credential.dart';

/// HuggingFace OAuth 配置（公共客户端，无 client secret）。
///
/// Redirect URL 必须与 HuggingFace 应用设置里的 Redirect URL 逐字一致：
///   vlocr://oauth/huggingface/callback
class HuggingFaceOAuthConfig {
  static const String clientId = 'a48f71bf-dbb3-4722-9399-8851f32d6bf8';
  static const String redirectUri = 'vlocr://oauth/huggingface/callback';
  static const String callbackScheme = 'vlocr';
  static const List<String> scopes = <String>['openid', 'profile', 'gated-repos'];

  static final Uri authorizeUri = Uri.parse('https://huggingface.co/oauth/authorize');
  static final Uri tokenUri = Uri.parse('https://huggingface.co/oauth/token');
  static final Uri userInfoUri = Uri.parse('https://huggingface.co/oauth/userinfo');
}

class OAuthException implements Exception {
  const OAuthException(this.message, {this.code, this.invalidCredential = false});

  final String message;
  final String? code;
  final bool invalidCredential;

  @override
  String toString() => message;
}

class _TokenResponse {
  const _TokenResponse({
    required this.accessToken,
    required this.tokenType,
    required this.expiresIn,
    required this.refreshToken,
    required this.scope,
  });

  final String accessToken;
  final String tokenType;
  final int expiresIn;
  final String? refreshToken;
  final String? scope;
}

class _TokenRequestException implements Exception {
  const _TokenRequestException({required this.status, this.code, required this.message});

  final int status;
  final String? code;
  final String message;

  bool get invalidGrant => status == 400 || status == 401 || code == 'invalid_grant';
}

class HuggingFaceOAuthClient {
  HuggingFaceOAuthClient({http.Client? httpClient}) : _http = httpClient ?? http.Client();

  final http.Client _http;

  Future<OAuthCredential> signIn() async {
    final verifier = _randomUrlSafe(32);
    final state = _randomUrlSafe(16);
    final challenge = _codeChallenge(verifier);

    final authUri = HuggingFaceOAuthConfig.authorizeUri.replace(
      queryParameters: <String, String>{
        'response_type': 'code',
        'client_id': HuggingFaceOAuthConfig.clientId,
        'redirect_uri': HuggingFaceOAuthConfig.redirectUri,
        'scope': HuggingFaceOAuthConfig.scopes.join(' '),
        'state': state,
        'code_challenge': challenge,
        'code_challenge_method': 'S256',
      },
    );

    String callbackUrl;
    try {
      callbackUrl = await FlutterWebAuth2.authenticate(
        url: authUri.toString(),
        callbackUrlScheme: HuggingFaceOAuthConfig.callbackScheme,
        options: const FlutterWebAuth2Options(preferEphemeral: false),
      );
    } on PlatformException catch (error) {
      if (error.code == 'CANCELED') {
        throw const OAuthException('已取消登录。', code: 'cancelled');
      }
      throw const OAuthException('无法打开 HuggingFace 登录页面，请检查网络后重试。');
    } catch (_) {
      throw const OAuthException('无法完成 HuggingFace 登录，请重试。');
    }

    final code = _parseCallback(callbackUrl, expectedState: state);

    final _TokenResponse token;
    try {
      token = await _requestToken(<String, String>{
        'grant_type': 'authorization_code',
        'client_id': HuggingFaceOAuthConfig.clientId,
        'code': code,
        'redirect_uri': HuggingFaceOAuthConfig.redirectUri,
        'code_verifier': verifier,
      });
    } on _TokenRequestException catch (error) {
      if (error.status == 0) {
        throw const OAuthException('无法连接 HuggingFace，请检查网络后重试。');
      }
      throw const OAuthException('HuggingFace 登录失败，请重试。');
    }

    final username = await _fetchUsername(token.accessToken);
    return _credentialFrom(token, fallbackRefreshToken: null, username: username);
  }

  /// refresh_token 换取新凭据。HF 会同时轮换 refresh_token，调用方必须覆盖保存。
  Future<OAuthCredential> refresh(OAuthCredential credential) async {
    final refreshToken = credential.refreshToken;
    if (refreshToken == null || refreshToken.isEmpty) {
      throw const OAuthException('HuggingFace 登录已过期，请重新登录。', invalidCredential: true);
    }
    try {
      final token = await _requestToken(<String, String>{
        'grant_type': 'refresh_token',
        'refresh_token': refreshToken,
        'client_id': HuggingFaceOAuthConfig.clientId,
      });
      return _credentialFrom(
        token,
        fallbackRefreshToken: refreshToken,
        username: credential.username,
      );
    } on _TokenRequestException catch (error) {
      if (error.status == 0) {
        throw const OAuthException('无法连接 HuggingFace，请检查网络后重试。');
      }
      if (error.invalidGrant) {
        throw const OAuthException('HuggingFace 登录已过期，请重新登录。', invalidCredential: true);
      }
      throw const OAuthException('HuggingFace 凭据刷新失败，请稍后重试。');
    }
  }

  String _parseCallback(String callbackUrl, {required String expectedState}) {
    final callback = Uri.tryParse(callbackUrl);
    if (callback == null) {
      throw const OAuthException('HuggingFace 未返回有效的登录结果，请重试。');
    }
    final params = callback.queryParameters;
    final error = params['error'];
    if (error != null && error.isNotEmpty) {
      if (error == 'access_denied') {
        throw const OAuthException('已取消登录。', code: 'cancelled');
      }
      throw const OAuthException('HuggingFace 授权未完成，请重试。');
    }
    if (params['state'] != expectedState) {
      throw const OAuthException('登录校验失败，请重新登录。');
    }
    final code = params['code'];
    if (code == null || code.isEmpty) {
      throw const OAuthException('HuggingFace 未返回授权码，请重试。');
    }
    return code;
  }

  Future<_TokenResponse> _requestToken(Map<String, String> params) async {
    http.Response response;
    try {
      response = await _http
          .post(
            HuggingFaceOAuthConfig.tokenUri,
            headers: const <String, String>{
              'Content-Type': 'application/x-www-form-urlencoded',
              'Accept': 'application/json',
            },
            body: params,
          )
          .timeout(const Duration(seconds: 30));
    } on TimeoutException {
      throw const _TokenRequestException(status: 0, message: 'timeout');
    } catch (_) {
      throw const _TokenRequestException(status: 0, message: 'network');
    }

    Map<String, dynamic>? json;
    try {
      final decoded = jsonDecode(response.body);
      if (decoded is Map<String, dynamic>) json = decoded;
    } catch (_) {}

    if (response.statusCode < 200 || response.statusCode >= 300) {
      final rawError = json?['error'];
      final rawDescription = json?['error_description'];
      throw _TokenRequestException(
        status: response.statusCode,
        code: rawError is String ? rawError : null,
        message: rawDescription is String
            ? rawDescription
            : (rawError is String ? rawError : 'HTTP ${response.statusCode}'),
      );
    }

    final accessToken = json?['access_token'];
    if (accessToken is! String || accessToken.isEmpty) {
      throw _TokenRequestException(
        status: response.statusCode,
        message: 'missing access_token',
      );
    }
    final tokenType = json?['token_type'];
    final expiresIn = json?['expires_in'];
    final refreshToken = json?['refresh_token'];
    final scope = json?['scope'];
    return _TokenResponse(
      accessToken: accessToken,
      tokenType: tokenType is String ? tokenType : 'Bearer',
      expiresIn: expiresIn is num ? expiresIn.toInt() : 28800,
      refreshToken: refreshToken is String ? refreshToken : null,
      scope: scope is String ? scope : null,
    );
  }

  Future<String?> _fetchUsername(String accessToken) async {
    try {
      final response = await _http
          .get(
            HuggingFaceOAuthConfig.userInfoUri,
            headers: <String, String>{
              'Authorization': 'Bearer $accessToken',
              'Accept': 'application/json',
            },
          )
          .timeout(const Duration(seconds: 15));
      if (response.statusCode < 200 || response.statusCode >= 300) return null;
      final decoded = jsonDecode(response.body);
      if (decoded is Map<String, dynamic>) {
        final username = decoded['preferred_username'] ?? decoded['name'];
        if (username is String && username.isNotEmpty) return username;
      }
    } catch (_) {}
    return null;
  }

  OAuthCredential _credentialFrom(
    _TokenResponse token, {
    required String? fallbackRefreshToken,
    required String? username,
  }) {
    final expiresIn = token.expiresIn <= 0 ? 1 : token.expiresIn;
    return OAuthCredential(
      accessToken: token.accessToken,
      refreshToken: token.refreshToken ?? fallbackRefreshToken,
      expiresAt: DateTime.now().toUtc().add(Duration(seconds: expiresIn)),
      tokenType: token.tokenType,
      scope: token.scope,
      username: username,
    );
  }

  static String _randomUrlSafe(int byteCount) {
    final random = Random.secure();
    final bytes = List<int>.generate(byteCount, (_) => random.nextInt(256));
    return base64UrlEncode(bytes).replaceAll('=', '');
  }

  static String _codeChallenge(String verifier) {
    final digest = sha256.convert(utf8.encode(verifier));
    return base64UrlEncode(digest.bytes).replaceAll('=', '');
  }
}
