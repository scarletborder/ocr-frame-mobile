import 'dart:convert';

import 'package:flutter_secure_storage/flutter_secure_storage.dart';

import 'oauth_credential.dart';

/// HuggingFace token 只落系统安全存储（iOS Keychain / Android Keystore 加密存储）。
class OAuthCredentialStore {
  OAuthCredentialStore({FlutterSecureStorage? storage})
      : _storage = storage ??
            const FlutterSecureStorage(
              aOptions: AndroidOptions(encryptedSharedPreferences: true),
              iOptions: IOSOptions(
                accessibility: KeychainAccessibility.first_unlock_this_device,
              ),
            );

  static const String _key = 'external_account.huggingface';
  final FlutterSecureStorage _storage;

  Future<OAuthCredential?> load() async {
    final raw = await _storage.read(key: _key);
    if (raw == null || raw.isEmpty) return null;
    try {
      return OAuthCredential.fromJson(jsonDecode(raw));
    } catch (_) {
      return null;
    }
  }

  Future<void> save(OAuthCredential credential) async {
    await _storage.write(key: _key, value: jsonEncode(credential.toJson()));
  }

  Future<void> delete() async {
    await _storage.delete(key: _key);
  }
}
