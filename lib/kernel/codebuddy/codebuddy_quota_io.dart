import 'dart:convert';
import 'dart:io';

import 'codebuddy_accounts.dart';

const _summaryPath = '/billing/meter/get-user-resource-summary';

Future<({CodeBuddyAccount account, CodeBuddyQuotaSnapshot quota})>
fetchCodeBuddyQuota(CodeBuddyAccount account, {String? proxy}) async {
  var working = account;
  var resp = await _postSummary(working, proxy: proxy);

  if (_isUnauthorized(resp) && (working.refreshToken?.isNotEmpty ?? false)) {
    final refreshed = await refreshCodeBuddyToken(working, proxy: proxy);
    if (refreshed != null) {
      working = refreshed;
      resp = await _postSummary(working, proxy: proxy);
    }
  }

  final code = (resp['code'] as num?)?.toInt();
  if (code != null && code != 0 && code != 200) {
    final msg = _str(resp['message']) ?? _str(resp['msg']) ?? 'code=$code';
    return (
      account: working,
      quota: CodeBuddyQuotaSnapshot(
        total: working.quota?.total ?? 0,
        remaining: working.quota?.remaining ?? 0,
        used: working.quota?.used ?? 0,
        packages: working.quota?.packages ?? const [],
        updatedAt: DateTime.now(),
        error: '查询失败: $msg',
      ),
    );
  }

  final parsed = parseSummaryResponse(resp);
  return (account: working, quota: parsed);
}

/// Parses `get-user-resource-summary` response into [CodeBuddyQuotaSnapshot].
CodeBuddyQuotaSnapshot parseSummaryResponse(Map<String, Object?> resp) {
  final rawPackages = _extractList(resp, const [
    ['data', 'Packages'],
    ['data', 'data', 'Packages'],
    ['data', 'Response', 'Data', 'Packages'],
    ['data', 'packages'],
  ]);
  final rawAccounts = _extractList(resp, const [
    ['data', 'Accounts'],
    ['data', 'data', 'Accounts'],
    ['data', 'Response', 'Data', 'Accounts'],
    ['data', 'accounts'],
  ]);

  final source = rawPackages.isNotEmpty ? rawPackages : rawAccounts;
  final packages = <CodeBuddyCreditPackage>[];
  var total = 0.0;
  var remaining = 0.0;
  var used = 0.0;

  for (final raw in source) {
    final totalVal =
        _firstNum(raw, const [
          'CycleCapacitySizePrecise',
          'CycleCapacitySize',
          'CycleTotalCapacity',
          'CapacitySizePrecise',
          'CapacitySize',
        ]) ??
        0.0;
    final remainVal =
        _firstNum(raw, const [
          'CycleCapacityRemainPrecise',
          'CycleCapacityRemain',
          'CycleRemainCapacity',
          'CapacityRemainPrecise',
          'CapacityRemain',
        ]) ??
        0.0;
    final usedVal =
        _firstNum(raw, const [
          'CycleCapacityUsedPrecise',
          'CycleCapacityUsed',
          'CycleUsedCapacity',
          'CapacityUsedPrecise',
          'CapacityUsed',
        ]) ??
        (totalVal - remainVal).clamp(0.0, double.infinity);

    if (totalVal <= 0 && remainVal <= 0) continue;

    final code = _str(raw['PackageCode']) ?? _str(raw['packageCode']);
    final rawName = _str(raw['PackageName']) ?? _str(raw['packageName']);
    final name = resolveCodeBuddyPackageName(code, rawName);
    final expireAt = _parseDate(
      raw['CycleEndTime'] ??
          raw['DeductionEndTime'] ??
          raw['ExpireTime'] ??
          raw['expireAt'],
    );

    packages.add(
      CodeBuddyCreditPackage(
        name: name,
        code: code,
        total: totalVal,
        remaining: remainVal,
        used: usedVal,
        expireAt: expireAt,
      ),
    );
    total += totalVal;
    remaining += remainVal;
    used += usedVal;
  }

  return CodeBuddyQuotaSnapshot(
    total: total,
    remaining: remaining,
    used: used,
    packages: packages,
    updatedAt: DateTime.now(),
  );
}

Future<Map<String, Object?>> _postSummary(
  CodeBuddyAccount account, {
  String? proxy,
}) async {
  final candidates = account.variant.billingUrls(_summaryPath);
  final headers = codeBuddyAuthHeaders(account);
  Map<String, Object?> last = const {};
  for (final url in candidates) {
    try {
      last = await postCodeBuddyJson(
        Uri.parse(url),
        headers: headers,
        body: const {},
        proxy: proxy,
      );
      final code = (last['code'] as num?)?.toInt();
      if (code == 0 || code == 200) return last;
    } on Object catch (error) {
      last = {'code': -1, 'message': error.toString()};
    }
  }
  return last;
}

Future<CodeBuddyAccount?> refreshCodeBuddyToken(
  CodeBuddyAccount account, {
  String? proxy,
}) async {
  final rt = account.refreshToken;
  if (rt == null || rt.isEmpty) return null;
  final url = Uri.parse(
    '${account.variant.apiEndpoint}${account.variant.apiPrefix}/auth/token/refresh',
  );
  final headers = {
    ...codeBuddyAuthHeaders(account),
    'X-Refresh-Token': rt,
    'X-Auth-Refresh-Source': 'plugin',
  };
  try {
    final resp = await postCodeBuddyJson(
      url,
      headers: headers,
      body: const {},
      proxy: proxy,
    );
    final code = (resp['code'] as num?)?.toInt();
    if (code != 0 && code != 200) return null;
    final data = resp['data'];
    if (data is! Map) return null;
    final newToken = _str(data['accessToken']) ?? _str(data['access_token']);
    if (newToken == null) return null;
    final newRt = _str(data['refreshToken']) ?? _str(data['refresh_token']);
    final nowMs = DateTime.now().millisecondsSinceEpoch;
    int? normTs(Object? raw) {
      if (raw is! num) return null;
      final v = raw.toInt();
      if (v <= 0) return null;
      return v < 100000000000 ? v * 1000 : v;
    }

    final expiresAt =
        normTs(data['expiresAt'] ?? data['expires_at']) ??
        switch (data['expiresIn'] ?? data['expires_in']) {
          final num secs => nowMs + secs.toInt() * 1000,
          _ => null,
        };
    final refreshExpiresAt =
        normTs(data['refreshExpiresAt'] ?? data['refresh_expires_at']) ??
        switch (data['refreshExpiresIn'] ?? data['refresh_expires_in']) {
          final num secs => nowMs + secs.toInt() * 1000,
          _ => null,
        };
    return account.copyWith(
      accessToken: newToken,
      refreshToken: newRt,
      expiresAt: expiresAt,
      refreshExpiresAt: refreshExpiresAt,
    );
  } on Object {
    return null;
  }
}

Map<String, String> codeBuddyAuthHeaders(CodeBuddyAccount account) => {
  'Authorization': 'Bearer ${account.accessToken}',
  'Accept': 'application/json',
  'Content-Type': 'application/json',
  'X-User-Id': ?account.uid,
  if (account.enterpriseId case final eid?) ...{
    'X-Enterprise-Id': eid,
    'X-Tenant-Id': eid,
  },
  'X-Domain': ?account.domain,
};

void configureCodeBuddyHttpProxy(HttpClient client, String? proxy) {
  final trimmed = proxy?.trim();
  if (trimmed == null || trimmed.isEmpty) return;
  final normalized = trimmed.contains('://') ? trimmed : 'http://$trimmed';
  final parsed = Uri.tryParse(normalized);
  if (parsed != null && parsed.host.isNotEmpty) {
    final port = parsed.hasPort ? parsed.port : 7890;
    client.findProxy = (_) => 'PROXY ${parsed.host}:$port; DIRECT';
  }
}

Future<Map<String, Object?>> postCodeBuddyJson(
  Uri url, {
  required Map<String, String> headers,
  required Map<String, Object?> body,
  String? proxy,
}) async {
  final client = HttpClient()..connectionTimeout = const Duration(seconds: 15);
  configureCodeBuddyHttpProxy(client, proxy);
  try {
    final request = await client.postUrl(url);
    for (final entry in headers.entries) {
      request.headers.set(entry.key, entry.value);
    }
    request.write(jsonEncode(body));
    final response = await request.close();
    final text = await response.transform(utf8.decoder).join();
    if (text.trim().isEmpty) return const {};
    final decoded = jsonDecode(text);
    return decoded is Map ? decoded.cast<String, Object?>() : const {};
  } finally {
    client.close(force: true);
  }
}

bool _isUnauthorized(Map<String, Object?> resp) {
  final code = (resp['code'] as num?)?.toInt();
  return code == 401 || code == 12153;
}

List<Map<String, Object?>> _extractList(
  Map<String, Object?> root,
  List<List<String>> paths,
) {
  for (final path in paths) {
    Object? cur = root;
    for (final key in path) {
      if (cur is Map) {
        cur = cur[key];
      } else {
        cur = null;
        break;
      }
    }
    if (cur is List) {
      return [
        for (final item in cur)
          if (item is Map) item.cast<String, Object?>(),
      ];
    }
  }
  return const [];
}

double? _firstNum(Map<String, Object?> map, List<String> keys) {
  for (final key in keys) {
    final val = map[key];
    if (val is num) return val.toDouble();
    if (val is String) {
      final parsed = double.tryParse(val.trim());
      if (parsed != null) return parsed;
    }
  }
  return null;
}

String? _str(Object? raw) =>
    raw is String && raw.trim().isNotEmpty ? raw.trim() : null;

DateTime? _parseDate(Object? raw) {
  if (raw is num) {
    final ms = raw.abs() < 10000000000 ? raw * 1000 : raw;
    final dt = DateTime.fromMillisecondsSinceEpoch(ms.round(), isUtc: true);
    if (dt.year > DateTime.now().year + 5) return null;
    return dt.toLocal();
  }
  if (raw is String && raw.trim().isNotEmpty) {
    final dt = DateTime.tryParse(raw.trim().replaceFirst(' ', 'T'));
    if (dt != null && dt.year <= DateTime.now().year + 5) {
      return dt.toLocal();
    }
  }
  return null;
}
