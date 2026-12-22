import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';

import '../../core/external_accounts/external_account_store.dart';
import '../../ui/common.dart';

/// 「设置 → 外部账号」分组：标题 + 平台列表。
/// 目前只有 HuggingFace；未登录时整行可点，进入系统 OAuth 授权屏幕。
class ExternalAccountsSection extends StatefulWidget {
  const ExternalAccountsSection({super.key});

  @override
  State<ExternalAccountsSection> createState() => _ExternalAccountsSectionState();
}

class _ExternalAccountsSectionState extends State<ExternalAccountsSection> {
  ExternalAccountStore get _store => ExternalAccountStore.instance;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      unawaited(_prepare());
    });
  }

  Future<void> _prepare() async {
    await _store.load();
    await _store.refreshExpiredCredentialIfNeeded();
    _showMessageIfAny();
  }

  void _showMessageIfAny() {
    final message = _store.takeMessage();
    if (message == null || !mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(message)));
  }

  Future<void> _signIn() async {
    await _store.signInHuggingFace();
    _showMessageIfAny();
  }

  Future<void> _signOut() async {
    await _store.signOutHuggingFace();
    _showMessageIfAny();
  }

  Future<void> _debugForceRefresh() async {
    await _store.debugForceRefresh();
    _showMessageIfAny();
  }

  @override
  Widget build(BuildContext context) {
    return AnimatedBuilder(
      animation: _store,
      builder: (context, _) {
        final signedIn = _store.huggingFaceSignedIn;
        final busy = _store.huggingFaceBusy;
        return Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            const SectionHeader('外部账号'),
            Card(
              margin: const EdgeInsets.symmetric(horizontal: 16),
              shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(14)),
              clipBehavior: Clip.antiAlias,
              child: ListTile(
                leading: Image.asset(
                  'assets/icons/huggingface.png',
                  width: 28,
                  height: 28,
                  semanticLabel: 'HuggingFace',
                  errorBuilder: (context, error, stackTrace) =>
                      const Icon(Icons.account_circle_outlined, size: 28),
                ),
                title: const Text('HuggingFace'),
                trailing: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    if (busy)
                      const Padding(
                        padding: EdgeInsetsDirectional.only(end: 8),
                        child: SizedBox(
                          width: 16,
                          height: 16,
                          child: CircularProgressIndicator(strokeWidth: 2),
                        ),
                      ),
                    Text(
                      signedIn ? '已登录' : '未登录',
                      style: TextStyle(
                        fontSize: 13,
                        color: Theme.of(context).colorScheme.onSurfaceVariant,
                      ),
                    ),
                    const SizedBox(width: 4),
                    TextButton(
                      onPressed: busy
                          ? null
                          : (signedIn
                              ? () => unawaited(_signOut())
                              : () => unawaited(_signIn())),
                      child: Text(signedIn ? '注销' : '登录'),
                    ),
                  ],
                ),
                onTap: busy || signedIn ? null : () => unawaited(_signIn()),
                onLongPress:
                    kDebugMode ? () => unawaited(_debugForceRefresh()) : null,
              ),
            ),
          ],
        );
      },
    );
  }
}
