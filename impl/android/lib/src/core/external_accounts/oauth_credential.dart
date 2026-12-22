class OAuthCredential {
  const OAuthCredential({
    required this.accessToken,
    required this.refreshToken,
    required this.expiresAt,
    required this.tokenType,
    required this.scope,
    required this.username,
  });

  final String accessToken;
  final String? refreshToken;
  final DateTime expiresAt;
  final String tokenType;
  final String? scope;
  final String? username;

  /// 预留 refresh 提前量：快过期时也视为需要刷新。
  bool isExpired({DateTime? now, Duration leeway = const Duration(seconds: 60)}) {
    final current = now ?? DateTime.now();
    return !expiresAt.isAfter(current.add(leeway));
  }

  Map<String, Object?> toJson() => <String, Object?>{
        'access_token': accessToken,
        'refresh_token': refreshToken,
        'expires_at_ms': expiresAt.toUtc().millisecondsSinceEpoch,
        'token_type': tokenType,
        'scope': scope,
        'username': username,
      };

  static OAuthCredential? fromJson(Object? raw) {
    if (raw is! Map) return null;
    final accessToken = raw['access_token'];
    final expiresAtMs = raw['expires_at_ms'];
    if (accessToken is! String || accessToken.isEmpty || expiresAtMs is! num) {
      return null;
    }
    final refreshToken = raw['refresh_token'];
    final tokenType = raw['token_type'];
    final scope = raw['scope'];
    final username = raw['username'];
    return OAuthCredential(
      accessToken: accessToken,
      refreshToken: refreshToken is String ? refreshToken : null,
      expiresAt: DateTime.fromMillisecondsSinceEpoch(expiresAtMs.toInt(), isUtc: true),
      tokenType: tokenType is String ? tokenType : 'Bearer',
      scope: scope is String ? scope : null,
      username: username is String ? username : null,
    );
  }
}
