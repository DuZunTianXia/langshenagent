import 'dart:convert';
import 'dart:io';

import 'codebuddy_accounts.dart';
import 'codebuddy_oauth.dart';
import 'codebuddy_quota_io.dart';

const _oauthTimeout = Duration(minutes: 5);

Future<CodeBuddyOAuthSession> startCodeBuddyOAuth(
  CodeBuddyVariant variant,
) async {
  final url = Uri.parse(
    '${variant.apiEndpoint}${variant.apiPrefix}/auth/state'
    '?platform=${variant.oauthPlatform}',
  );
  final resp = await _requestJson('POST', url, body: const {});
  final data = _asMap(resp['data']);
  final state = (data['state'] as String?)?.trim() ?? '';
  if (state.isEmpty) {
    throw Exception('auth/state 响应缺少 state');
  }
  final authUrl =
      _nonEmpty(data['authUrl']) ??
      _nonEmpty(data['auth_url']) ??
      _nonEmpty(data['url']) ??
      '${variant.apiEndpoint}/login?state=$state';

  return CodeBuddyOAuthSession(
    variant: variant,
    state: state,
    verificationUri: authUrl,
    expiresAt: DateTime.now().add(_oauthTimeout),
  );
}

Future<CodeBuddyOAuthPollResult> pollCodeBuddyOAuth(
  CodeBuddyOAuthSession session,
) async {
  if (DateTime.now().isAfter(session.expiresAt)) {
    return const CodeBuddyOAuthFailure('登录超时，请重新生成二维码');
  }

  final variant = session.variant;
  final tokenUrl = Uri.parse(
    '${variant.apiEndpoint}${variant.apiPrefix}/auth/token'
    '?state=${Uri.encodeQueryComponent(session.state)}',
  );

  try {
    final resp = await _requestJson('GET', tokenUrl);
    final code = (resp['code'] as num?)?.toInt() ?? -1;
    if (code != 0 && code != 200) {
      return const CodeBuddyOAuthPending();
    }
    final data = _asMap(resp['data']);
    final accessToken =
        _nonEmpty(data['accessToken']) ?? _nonEmpty(data['access_token']);
    if (accessToken == null) {
      return const CodeBuddyOAuthPending();
    }

    final domain = _nonEmpty(data['domain']);
    if (!variant.matchesDomain(domain)) {
      return CodeBuddyOAuthFailure(
        '登录响应的 domain（$domain）与${variant.label}档位不符，已拒绝入库',
      );
    }

    final accountUrl = Uri.parse(
      '${variant.apiEndpoint}${variant.apiPrefix}/login/account'
      '?state=${Uri.encodeQueryComponent(session.state)}',
    );
    final accResp = await _requestJson(
      'GET',
      accountUrl,
      headers: {
        'Authorization': 'Bearer $accessToken',
        'X-Domain': ?domain,
      },
    );
    final accData = _asMap(accResp['data']);
    final profileDomain = _nonEmpty(accData['domain']);
    if (!variant.matchesDomain(profileDomain)) {
      return CodeBuddyOAuthFailure(
        '登录响应的 domain（$profileDomain）与${variant.label}档位不符，已拒绝入库',
      );
    }

    final nowMs = DateTime.now().millisecondsSinceEpoch;
    final expiresAt =
        _normTs(data['expiresAt'] ?? data['expires_at']) ??
        switch (data['expiresIn']) {
          final num secs => nowMs + secs.toInt() * 1000,
          _ => null,
        };
    final refreshExpiresAt =
        _normTs(data['refreshExpiresAt'] ?? data['refresh_expires_at']) ??
        switch (data['refreshExpiresIn']) {
          final num secs => nowMs + secs.toInt() * 1000,
          _ => null,
        };

    final account = CodeBuddyAccount(
      id: 'cb-$nowMs-${session.state.hashCode.toRadixString(16)}',
      uid: _nonEmpty(accData['uid']),
      nickname: _nonEmpty(accData['nickname']),
      email: _nonEmpty(accData['email']) ?? _nonEmpty(accData['mail']),
      enterpriseName: _nonEmpty(accData['enterpriseName']),
      enterpriseId:
          _nonEmpty(accData['enterpriseId']) ??
          _nonEmpty(accData['enterprise_id']) ??
          _nonEmpty(accData['tenantId']),
      accessToken: accessToken,
      refreshToken:
          _nonEmpty(data['refreshToken']) ?? _nonEmpty(data['refresh_token']),
      tokenType:
          _nonEmpty(data['tokenType']) ??
          _nonEmpty(data['token_type']) ??
          'Bearer',
      domain: domain ?? profileDomain,
      variant: variant,
      expiresAt: expiresAt,
      refreshExpiresAt: refreshExpiresAt,
      createdAt: nowMs,
    );
    return CodeBuddyOAuthSuccess(account);
  } on Object catch (error) {
    return CodeBuddyOAuthFailure(error.toString());
  }
}

Future<Map<String, Object?>> _requestJson(
  String method,
  Uri url, {
  Map<String, Object?>? body,
  Map<String, String> headers = const {},
}) async {
  final client = HttpClient()..connectionTimeout = const Duration(seconds: 15);
  configureCodeBuddyHttpProxy(client, CodeBuddyAccountsStore.instance.globalProxy);
  try {
    final request = await client.openUrl(method, url);
    request.headers.set('Accept', 'application/json');
    for (final entry in headers.entries) {
      request.headers.set(entry.key, entry.value);
    }
    if (body != null) {
      request.headers.set('Content-Type', 'application/json');
      request.write(jsonEncode(body));
    }
    final response = await request.close();
    final text = await response.transform(utf8.decoder).join();
    if (text.trim().isEmpty) return const {};
    final decoded = jsonDecode(text);
    return decoded is Map ? decoded.cast<String, Object?>() : const {};
  } finally {
    client.close(force: true);
  }
}

Map<String, Object?> _asMap(Object? raw) =>
    raw is Map ? raw.cast<String, Object?>() : const {};

String? _nonEmpty(Object? raw) =>
    raw is String && raw.trim().isNotEmpty ? raw.trim() : null;

int? _normTs(Object? raw) {
  if (raw is! num) return null;
  final val = raw.toInt();
  if (val <= 0) return null;
  return val < 100000000000 ? val * 1000 : val;
}
