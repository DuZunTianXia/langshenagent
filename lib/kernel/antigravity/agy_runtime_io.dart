import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart' show VoidCallback;

import 'package:bao_remote/acp.dart'
    show AcpProcessTransport, AgyRelease, ManagedAgy, adoptLegacyAgyRoot;
import 'package:bao_remote/local.dart' show AppPaths, ClaudeEnvironment;
import 'package:bao_remote/server.dart' show parseAgyOAuthUrl;
import 'package:path/path.dart' as p;

import '../../models/antigravity/antigravity_api.dart';
import '../../network/network_proxy_io.dart';
import '../../platform/child_process_registry.dart';
import '../../platform/data_dir.dart';
import '../acp/acp_connection.dart';
import 'agy_runtime.dart';

AgyRuntime localAgyRuntime() => LocalAgyRuntime();

String? localAgyBrainDir() => LocalAgyRuntime()._managed.brainDir;

/// agy on this machine, kept under `<data>/antigravity`: its builds in
/// `bin/<version>`, its conversations and settings in `home` (agy's
/// `--gemini-dir`).
class LocalAgyRuntime implements AgyRuntime {
  LocalAgyRuntime({
    String? root,
    Future<Map<String, String>> Function()? environment,
  }) : _rootOverride = root,
       _environment = environment ?? ClaudeEnvironment.of;

  final String? _rootOverride;
  final Future<Map<String, String>> Function() _environment;

  static String? _adoptedForTarget;

  String get root {
    if (_rootOverride case final override?) return override;
    final dir = p.join(DataDirectory.current.path, 'antigravity');
    if (_adoptedForTarget != dir &&
        !Platform.environment.containsKey('FLUTTER_TEST')) {
      _adoptedForTarget = dir;
      final home = AppPaths.home(Platform.environment);
      if (home.isNotEmpty) {
        adoptLegacyAgyRoot(
          legacyRoot: p.join(home, '.baocode-server', 'data', 'antigravity'),
          targetRoot: dir,
        );
      }
    }
    return dir;
  }

  ManagedAgy get _managed => ManagedAgy(root);

  AgyAccountStore? _accountStore;
  AgyAccountStore get _accounts {
    final store = _accountStore ??= AgyAccountStore(root);
    _initAutoRefreshIfNeeded(store);
    return store;
  }

  final _accountsChanged = StreamController<void>.broadcast();
  Timer? _autoRefreshTimer;
  bool _autoRefreshInitialized = false;
  bool _autoRefreshing = false;

  void _initAutoRefreshIfNeeded(AgyAccountStore store) {
    if (_autoRefreshInitialized) return;
    _autoRefreshInitialized = true;
    final minutes = store.autoRefreshMinutes;
    if (minutes > 0) {
      _scheduleAutoRefresh(minutes);
    }
  }

  void _notifyAccountsChanged() {
    if (!_accountsChanged.isClosed) {
      _accountsChanged.add(null);
    }
  }

  void _scheduleAutoRefresh(int minutes) {
    _autoRefreshTimer?.cancel();
    _autoRefreshTimer = null;
    if (minutes <= 0) return;
    _autoRefreshTimer = Timer.periodic(
      Duration(minutes: minutes),
      (_) => unawaited(_runAutoRefresh()),
    );
  }

  Future<void> _runAutoRefresh() async {
    if (_autoRefreshing) return;
    _autoRefreshing = true;
    try {
      final list = List<AgyAccountSlot>.from(_accounts.accounts);
      for (final slot in list) {
        final rt = slot.refreshToken?.trim() ?? '';
        if (rt.isEmpty) continue;
        try {
          await refreshAccountQuota(slot.id);
        } on Object {
          // Keep refreshing remaining accounts even if one fails.
        }
      }
    } finally {
      _autoRefreshing = false;
    }
  }

  @override
  int get autoRefreshMinutes => _accounts.autoRefreshMinutes;

  @override
  void setAutoRefreshMinutes(int minutes) {
    final clamped = minutes < 0 ? 0 : minutes;
    _accounts.autoRefreshMinutes = clamped;
    _scheduleAutoRefresh(clamped);
    _notifyAccountsChanged();
  }

  @override
  Stream<void> get onAccountsChanged => _accountsChanged.stream;

  /// agy's `--gemini-dir`: isolated per active account slot so switching
  /// accounts swaps credentials cleanly without restarting the app.
  String get home => _accounts.activeHome;

  @override
  List<AgyAccountSlot> get accounts => _accounts.accounts;

  @override
  String? get activeAccountId => _accounts.activeId;

  @override
  AgyAccountSlot addAccountSlot({required String label, String? email}) {
    // Only migrate legacy `<root>/home` once before index.json exists; never
    // resurrect it after the user explicitly deleted accounts.
    if (!_accounts.hasIndex &&
        _accounts.accounts.isEmpty &&
        Directory(_managed.home).existsSync()) {
      _accounts.ensureDefaultSlot();
    }
    final slot = _accounts.createSlot(
      label: label,
      email: email,
      activate: true,
    );
    dropSpare();
    return slot;
  }

  @override
  bool switchAccount(String id) {
    final ok = _accounts.select(id);
    if (ok) {
      _accounts.ensureAgyTokenFile(id);
      // Recycle both spare and live idle `agy` processes so the very next
      // message in an existing conversation respawns under the new account
      // and hands off context seamlessly.
      unawaited(stopAll());
    }
    return ok;
  }

  @override
  Future<({bool ok, String message, int? latencyMs})> testProxy(
    String rawProxy,
  ) async {
    final trimmed = rawProxy.trim();
    if (trimmed.isEmpty) {
      return (ok: false, message: '请先输入代理地址', latencyMs: null);
    }
    final normalized = normalizeProxy(trimmed);
    if (normalized == null) {
      return (
        ok: false,
        message: '代理格式无效，请填写如 http://127.0.0.1:7890 或 socks5://127.0.0.1:7890',
        latencyMs: null,
      );
    }
    final uri = Uri.parse(normalized);
    final watch = Stopwatch()..start();
    if (uri.scheme == 'http' || uri.scheme == 'https') {
      final client = _httpClientForProxy(normalized)
        ..connectionTimeout = const Duration(seconds: 8);
      try {
        final geoFuture = _fetchExitGeo(normalized);
        final req = await client
            .headUrl(Uri.parse('https://oauth2.googleapis.com/token'))
            .timeout(const Duration(seconds: 8));
        final res = await req.close().timeout(const Duration(seconds: 8));
        await res.drain<void>();
        watch.stop();
        final ms = watch.elapsedMilliseconds;
        final geo = await geoFuture;
        final geoSuffix = switch (geo) {
          (:final ip, :final location?) when location.isNotEmpty =>
            '\n出口 IP：$ip（$location）',
          (:final ip, location: _) => '\n出口 IP：$ip',
          null => '',
        };
        return (
          ok: true,
          message:
              '代理连通 Google OAuth（HTTP ${res.statusCode} · ${ms}ms）$geoSuffix',
          latencyMs: ms,
        );
      } on TimeoutException {
        return (ok: false, message: '连接超时（8s），请检查代理地址与节点', latencyMs: null);
      } on Object catch (error) {
        return (ok: false, message: '代理连接失败：$error', latencyMs: null);
      } finally {
        client.close(force: true);
      }
    }
    // SOCKS proxy: test TCP reachability of the proxy port and advise HTTP for full coverage.
    final port = uri.hasPort ? uri.port : 1080;
    try {
      final socket = await Socket.connect(
        uri.host,
        port,
        timeout: const Duration(seconds: 5),
      );
      watch.stop();
      socket.destroy();
      final ms = watch.elapsedMilliseconds;
      return (
        ok: true,
        message:
            'SOCKS 代理端口连通（${ms}ms）；建议改用 http:// 混合端口以同时覆盖配额刷新',
        latencyMs: ms,
      );
    } on Object catch (error) {
      return (ok: false, message: 'SOCKS 代理端口不可达：$error', latencyMs: null);
    }
  }

  @override
  Future<AgyProxyCheck> checkProxyConflict({
    String? dedicatedProxy,
    bool probeExitIp = false,
  }) async {
    final dedicated = normalizeProxy(dedicatedProxy) ?? _proxy;
    // 1. Detect TUN / Fake-IP virtual interfaces (e.g. Clash / Surge / sing-box
    // TUN mode assigns 198.18.0.0/15 or utun/tun interfaces that intercept all
    // outbound traffic at the OS routing layer).
    var tunDetected = false;
    try {
      final interfaces = await NetworkInterface.list(
        type: InternetAddressType.IPv4,
      );
      for (final iface in interfaces) {
        final name = iface.name.toLowerCase();
        for (final addr in iface.addresses) {
          final ip = addr.address;
          // 198.18.0.0/15 is the benchmark range used by Clash/Surge/mihomo TUN.
          if (ip.startsWith('198.18.') || ip.startsWith('198.19.')) {
            tunDetected = true;
            break;
          }
          // Non-link-local IPv4 on a tun/utun/wintun/clash/sing-box interface.
          if ((name.startsWith('utun') ||
                  name.startsWith('tun') ||
                  name.contains('clash') ||
                  name.contains('mihomo') ||
                  name.contains('sing') ||
                  name.contains('wintun')) &&
              !ip.startsWith('169.254.')) {
            tunDetected = true;
            break;
          }
        }
        if (tunDetected) break;
      }
    } on Object {
      // Best-effort interface inspection.
    }

    // 2. Check app / system global proxy setting.
    String? globalProxy;
    try {
      final route = await NetworkProxy.instance.resolve();
      if (!route.direct) {
        globalProxy = (route.https ?? route.http)?.url;
      }
    } on Object {
      // Ignore proxy resolution errors.
    }

    String? directIp;
    String? proxyIp;
    if (probeExitIp) {
      final results = await Future.wait([
        _fetchExitIp(null),
        if (dedicated != null) _fetchExitIp(dedicated) else Future.value(null),
      ]);
      directIp = results[0];
      proxyIp = results[1];
    }

    // Evaluate conflict severity.
    if (dedicated != null) {
      if (probeExitIp &&
          directIp != null &&
          proxyIp != null &&
          directIp == proxyIp) {
        return AgyProxyCheck(
          hasConflict: true,
          tunDetected: tunDetected,
          globalProxy: globalProxy,
          directIp: directIp,
          proxyIp: proxyIp,
          summary:
              '检测到全局代理接管风险：直连出口 IP 与独立代理出口 IP 相同（$proxyIp）。请关闭 Clash/VPN 全局或 TUN 模式，否则独立代理无法生效！',
        );
      }
      if (tunDetected) {
        final ipHint = proxyIp != null ? '（当前独立代理出口 IP：$proxyIp）' : '';
        return AgyProxyCheck(
          hasConflict: true,
          tunDetected: true,
          globalProxy: globalProxy,
          directIp: directIp,
          proxyIp: proxyIp,
          summary:
              '检测到本机开启了 TUN / 虚拟网卡全局代理，所有流量可能被强制接管导致账号独立代理失效$ipHint。建议关闭全局/TUN 模式或点「测出口 IP」核对。',
        );
      }
      if (probeExitIp && proxyIp != null) {
        final cmp = directIp != null ? '（本机出口 $directIp ≠ 代理出口 $proxyIp）' : '（代理出口 $proxyIp）';
        return AgyProxyCheck(
          hasConflict: false,
          tunDetected: false,
          globalProxy: globalProxy,
          directIp: directIp,
          proxyIp: proxyIp,
          summary: '独立代理隔离正常$cmp，未被全局代理接管。',
        );
      }
      return AgyProxyCheck(
        hasConflict: false,
        tunDetected: false,
        globalProxy: globalProxy,
        summary: globalProxy != null
            ? '检测到系统代理（$globalProxy），Antigravity 将优先使用独立代理（$dedicated）覆盖它。'
            : '未检测到全局 TUN 冲突，当前将使用独立代理（$dedicated）。',
      );
    }

    // No dedicated proxy configured on active account or Antigravity global.
    if (tunDetected) {
      return AgyProxyCheck(
        hasConflict: false,
        tunDetected: true,
        globalProxy: globalProxy,
        summary: '当前未设置账号独立代理，流量将走本机 TUN / 全局代理。如需多账号分 IP 隔离，请关闭全局 TUN 并为每个账号设置独立代理。',
      );
    }
    return AgyProxyCheck(
      hasConflict: false,
      tunDetected: false,
      globalProxy: globalProxy,
      summary: globalProxy != null
          ? '当前未设置独立代理，将跟随系统/全局代理（$globalProxy）。'
          : '未检测到全局代理或 TUN 模式。',
    );
  }

  Future<String?> _fetchExitIp(String? proxy) async {
    final client = _httpClientForProxy(proxy)
      ..connectionTimeout = const Duration(seconds: 6);
    if (proxy == null) {
      // Bypass system/app HTTP proxy to observe raw OS/TUN route exit IP.
      client.findProxy = (_) => 'DIRECT';
    }
    try {
      final req = await client
          .getUrl(Uri.parse('https://api.ipify.org'))
          .timeout(const Duration(seconds: 6));
      final res = await req.close().timeout(const Duration(seconds: 6));
      if (res.statusCode != 200) {
        await res.drain<void>();
        return null;
      }
      final body = (await res.transform(utf8.decoder).join()).trim();
      return body.isEmpty || body.length > 64 ? null : body;
    } on Object {
      return null;
    } finally {
      client.close(force: true);
    }
  }

  static const _countryNamesZh = <String, String>{
    'HK': '香港',
    'MO': '澳门',
    'TW': '台湾',
    'CN': '中国',
    'US': '美国',
    'JP': '日本',
    'SG': '新加坡',
    'KR': '韩国',
    'GB': '英国',
    'DE': '德国',
    'FR': '法国',
    'NL': '荷兰',
    'CA': '加拿大',
    'AU': '澳大利亚',
    'RU': '俄罗斯',
    'IN': '印度',
    'BR': '巴西',
    'MY': '马来西亚',
    'TH': '泰国',
    'VN': '越南',
    'PH': '菲律宾',
    'ID': '印度尼西亚',
  };

  /// Queries exit IP and human-readable Chinese location through [proxy].
  /// Returns null when all lookups fail so connectivity tests never break.
  Future<({String ip, String? location})?> _fetchExitGeo(String? proxy) async {
    // 1. ip-api.com supports localized Chinese country/region/city names directly.
    final client = _httpClientForProxy(proxy)
      ..connectionTimeout = const Duration(seconds: 5);
    try {
      final req = await client
          .getUrl(
            Uri.parse(
              'http://ip-api.com/json/?lang=zh-CN&fields=status,query,country,countryCode,regionName,city',
            ),
          )
          .timeout(const Duration(seconds: 5));
      final res = await req.close().timeout(const Duration(seconds: 5));
      if (res.statusCode == 200) {
        final raw = await res.transform(utf8.decoder).join();
        final data = jsonDecode(raw);
        if (data is Map && data['status'] == 'success') {
          final ip = '${data['query'] ?? ''}'.trim();
          if (ip.isNotEmpty) {
            final country = '${data['country'] ?? ''}'.trim();
            final region = '${data['regionName'] ?? ''}'.trim();
            final city = '${data['city'] ?? ''}'.trim();
            final locParts = <String>[
              if (country.isNotEmpty) country,
              if (city.isNotEmpty && city != country && city != region)
                city
              else if (region.isNotEmpty && region != country)
                region,
            ];
            return (
              ip: ip,
              location: locParts.isEmpty ? null : locParts.join(' · '),
            );
          }
        }
      } else {
        await res.drain<void>();
      }
    } on Object {
      // Fall through to ipinfo.io.
    } finally {
      client.close(force: true);
    }

    // 2. Fallback: ipinfo.io (HTTPS).
    final fallbackClient = _httpClientForProxy(proxy)
      ..connectionTimeout = const Duration(seconds: 5);
    try {
      final req = await fallbackClient
          .getUrl(Uri.parse('https://ipinfo.io/json'))
          .timeout(const Duration(seconds: 5));
      final res = await req.close().timeout(const Duration(seconds: 5));
      if (res.statusCode == 200) {
        final raw = await res.transform(utf8.decoder).join();
        final data = jsonDecode(raw);
        if (data is Map) {
          final ip = '${data['ip'] ?? ''}'.trim();
          if (ip.isNotEmpty) {
            final code = '${data['country'] ?? ''}'.trim().toUpperCase();
            final country = _countryNamesZh[code] ?? code;
            final city = '${data['city'] ?? ''}'.trim();
            final locParts = <String>[
              if (country.isNotEmpty) country,
              if (city.isNotEmpty && city != country) city,
            ];
            return (
              ip: ip,
              location: locParts.isEmpty ? null : locParts.join(' · '),
            );
          }
        }
      } else {
        await res.drain<void>();
      }
    } on Object {
      // Fall through to IP-only fallback.
    } finally {
      fallbackClient.close(force: true);
    }

    // 3. Last resort: exit IP only.
    final ipOnly = await _fetchExitIp(proxy);
    if (ipOnly != null) return (ip: ipOnly, location: null);
    return null;
  }

  @override
  void removeAccount(String id) {
    _accounts.remove(id);
    dropSpare();
  }

  @override
  void updateAccount(
    String id,
    AgyAccountSlot Function(AgyAccountSlot current) transform,
  ) {
    _accounts.updateSlot(id, transform);
    if (id == _accounts.activeId) dropSpare();
  }

  @override
  Future<AgyAccountSlot?> refreshAccountQuota(String id) async {
    final slot = _accounts.byId(id);
    if (slot == null) return null;
    final refreshToken = slot.refreshToken?.trim();
    if (refreshToken == null || refreshToken.isEmpty) {
      throw const AgyUnavailable(
        '该账号未保存 refresh_token（请通过导入 JSON 获取实时配额）',
      );
    }
    final proxy =
        normalizeProxy(slot.proxy) ?? normalizeProxy(AgyRuntime.proxyOverride?.call());
    final client = _httpClientForProxy(proxy);
    try {
      const endpoints = AntigravityEndpoints();
      // 1. Refresh OAuth access token.
      final tokenReq = await client.postUrl(Uri.parse(endpoints.token));
      tokenReq.headers.contentType = ContentType(
        'application',
        'x-www-form-urlencoded',
        charset: 'utf-8',
      );
      tokenReq.write(
        Uri(queryParameters: antigravityRefreshForm(refreshToken)).query,
      );
      final tokenRes = await tokenReq.close().timeout(_wait);
      final tokenBody = await tokenRes.transform(utf8.decoder).join();
      if (tokenRes.statusCode != 200) {
        throw AgyUnavailable(
          '刷新令牌失败（HTTP ${tokenRes.statusCode}）',
          detail: tokenBody,
        );
      }
      final tokenJson = jsonDecode(tokenBody) as Map<String, Object?>;
      final accessToken = tokenJson['access_token'] as String?;
      final expiresIn = (tokenJson['expires_in'] as num?)?.toInt() ?? 3600;
      final expiry = DateTime.now().toUtc().add(Duration(seconds: expiresIn));
      if (accessToken == null || accessToken.isEmpty) {
        throw const AgyUnavailable('未返回有效的 access_token');
      }

      // 2. Fetch plan tier + project via loadCodeAssist.
      Future<Map<String, Object?>?> postCodeAssist(
        String method,
        Map<String, Object?> body, {
        String? userAgent,
      }) async {
        final req = await client.postUrl(endpoints.method(method));
        req.headers.set(HttpHeaders.authorizationHeader, 'Bearer $accessToken');
        req.headers.set(
          HttpHeaders.userAgentHeader,
          userAgent ?? antigravityUserAgent(antigravityFallbackVersion),
        );
        req.headers.contentType = ContentType.json;
        req.write(jsonEncode(body));
        final res = await req.close().timeout(_wait);
        final text = await res.transform(utf8.decoder).join();
        if (res.statusCode != 200) return null;
        final decoded = jsonDecode(text);
        return decoded is Map ? decoded.cast<String, Object?>() : null;
      }

      final loadJson = await postCodeAssist('loadCodeAssist', {
        'metadata': {'ideType': 'ANTIGRAVITY'},
      });
      final load = loadJson != null ? AntigravityLoad.fromJson(loadJson) : null;
      final projectId = load?.project ?? slot.projectId;
      final plan = _shortPlan(load?.plan ?? load?.paidTier ?? load?.tier);

      // 3. Fetch official 5h + weekly quota summary (Gemini & Claude).
      // `antigravity/hub/2.24.0` ensures daily-cloudcode-pa returns both
      // Gemini and 3p (Claude) 5h/weekly buckets.
      final summaryJson = await postCodeAssist(
        'retrieveUserQuotaSummary',
        {if (projectId != null && projectId.isNotEmpty) 'project': projectId},
        userAgent: 'antigravity/hub/2.24.0',
      );
      var tiles = summaryJson != null
          ? parseQuotaSummaryTiles(summaryJson)
          : const <AgyQuotaTile>[];

      // Fallback to fetchAvailableModels only if summary returned nothing.
      if (tiles.isEmpty) {
        final modelsJson = await postCodeAssist('fetchAvailableModels', {
          if (projectId != null && projectId.isNotEmpty) 'project': projectId,
        });
        final parsedModels = modelsJson != null
            ? parseAntigravityModels(modelsJson)
            : const <AntigravityModel>[];
        tiles = _summarizeQuotaTiles(parsedModels);
      }

      _accounts.updateSlot(
        id,
        (current) => current.copyWith(
          accessToken: accessToken,
          projectId: projectId ?? current.projectId,
          plan: plan != null ? () => plan : null,
          quotas: tiles,
          quotaUpdatedAt: DateTime.now(),
        ),
      );
      _accounts.writeAgyTokenFile(
        id,
        refreshToken: refreshToken,
        accessToken: accessToken,
        expiry: expiry,
      );
      if (id == _accounts.activeId) dropSpare();
      _notifyAccountsChanged();
      return _accounts.byId(id);
    } finally {
      client.close(force: true);
    }
  }

  /// Parses `v1internal:retrieveUserQuotaSummary` into the canonical 4 tiles:
  /// `Gemini · 5h`, `Gemini · 周额度`, `Claude · 5h`, `Claude · 周额度`.
  static List<AgyQuotaTile> parseQuotaSummaryTiles(Map<String, Object?> json) {
    final groups = json['groups'];
    if (groups is! List) return const [];

    AgyQuotaTile? gemini5h;
    AgyQuotaTile? geminiWeekly;
    AgyQuotaTile? claude5h;
    AgyQuotaTile? claudeWeekly;

    for (final rawGroup in groups) {
      if (rawGroup is! Map) continue;
      final groupName = '${rawGroup['displayName'] ?? ''}'.toLowerCase();
      final buckets = rawGroup['buckets'];
      if (buckets is! List) continue;
      for (final rawBucket in buckets) {
        if (rawBucket is! Map) continue;
        final bucketId = '${rawBucket['bucketId'] ?? ''}'.toLowerCase();
        final window = '${rawBucket['window'] ?? ''}'.toLowerCase();
        final remaining = rawBucket['remainingFraction'];
        if (remaining is! num) continue;
        final pct = (remaining.toDouble().clamp(0.0, 1.0) * 100).round();
        final resetRaw = rawBucket['resetTime'];
        final resetsAt = resetRaw is String
            ? DateTime.tryParse(resetRaw)
            : null;

        final isWeekly =
            window.contains('week') || bucketId.contains('weekly');
        final isFiveHour =
            window.contains('5h') ||
            window.contains('five') ||
            bucketId.contains('5h');
        final isGemini =
            bucketId.contains('gemini') || groupName.contains('gemini');
        final isClaude =
            bucketId.startsWith('3p') ||
            bucketId.contains('claude') ||
            groupName.contains('claude');

        if (isGemini && isFiveHour) {
          gemini5h = AgyQuotaTile(
            label: 'Gemini · 5h',
            percentage: pct,
            resetsAt: resetsAt,
          );
        } else if (isGemini && isWeekly) {
          geminiWeekly = AgyQuotaTile(
            label: 'Gemini · 周额度',
            percentage: pct,
            resetsAt: resetsAt,
          );
        } else if (isClaude && isFiveHour) {
          claude5h = AgyQuotaTile(
            label: 'Claude · 5h',
            percentage: pct,
            resetsAt: resetsAt,
          );
        } else if (isClaude && isWeekly) {
          claudeWeekly = AgyQuotaTile(
            label: 'Claude · 周额度',
            percentage: pct,
            resetsAt: resetsAt,
          );
        }
      }
    }

    return [
      ?gemini5h,
      ?geminiWeekly,
      ?claude5h,
      ?claudeWeekly,
    ];
  }

  static String? _shortPlan(String? raw) {
    final value = raw?.trim() ?? '';
    if (value.isEmpty) return null;
    final lower = value.toLowerCase();
    if (lower.contains('ultra')) return 'ULTRA';
    if (lower.contains('pro')) return 'PRO';
    if (lower.contains('free')) return 'FREE';
    return value.toUpperCase();
  }

  static List<AgyQuotaTile> _summarizeQuotaTiles(List<AntigravityModel> models) {
    final buckets = <String, ({int minPct, DateTime? earliestReset})>{};
    for (final m in models) {
      if (m.remaining == null) continue;
      final pct = (m.remaining!.clamp(0.0, 1.0) * 100).round();
      final lower = m.id.toLowerCase();
      final String group;
      if (lower.contains('claude')) {
        group = 'Claude · 5h';
      } else if (lower.contains('gemini')) {
        group = 'Gemini · 5h';
      } else {
        // Ignore deprecated/3p non-Claude models such as GPT-OSS.
        continue;
      }
      final prev = buckets[group];
      if (prev == null) {
        buckets[group] = (minPct: pct, earliestReset: m.resetsAt);
      } else {
        final minPct = pct < prev.minPct ? pct : prev.minPct;
        DateTime? reset = prev.earliestReset;
        if (m.resetsAt != null &&
            (reset == null || m.resetsAt!.isBefore(reset))) {
          reset = m.resetsAt;
        }
        buckets[group] = (minPct: minPct, earliestReset: reset);
      }
    }
    return [
      for (final entry in buckets.entries.take(4))
        AgyQuotaTile(
          label: entry.key,
          percentage: entry.value.minPct,
          resetsAt: entry.value.earliestReset,
        ),
    ];
  }

  HttpClient _httpClientForProxy(String? proxy) {
    final client = HttpClient();
    if (proxy != null) {
      final uri = Uri.tryParse(proxy);
      if (uri != null && (uri.scheme == 'http' || uri.scheme == 'https')) {
        final port = uri.hasPort
            ? uri.port
            : (uri.scheme == 'https' ? 443 : 80);
        final host = uri.host.contains(':') ? '[${uri.host}]' : uri.host;
        final auth = uri.userInfo.isNotEmpty ? '${uri.userInfo}@' : '';
        client.findProxy = (_) => 'PROXY $auth$host:$port';
      }
    }
    return client;
  }

  @override
  int importAccountsJson(String raw) {
    if (!_accounts.hasIndex &&
        _accounts.accounts.isEmpty &&
        Directory(_managed.home).existsSync()) {
      _accounts.ensureDefaultSlot();
    }
    final count = _accounts.importJson(raw);
    dropSpare();
    return count;
  }

  @override
  String exportAccountsJson({Set<String>? ids}) =>
      _accounts.exportJson(ids: ids);

  /// The processes running, kept track of across runs (see
  /// [ChildProcessRegistry]).
  static final registry = ChildProcessRegistry(
    file: File(DataDirectory.current.processRegistryFile('antigravity')),
    recognizes: (command) =>
        command.contains(' acp') && command.contains('antigravity'),
  );

  /// The running ones, to end as the app quits.
  static final Set<Process> _live = {};

  @override
  Future<String?> version() => _managed.version();

  Future<String> _executable() => _managed.executable();

  /// Normalizes a dedicated Antigravity proxy string (`host:port`,
  /// `http://...`, `https://...`, `socks5://...`, `socks5h://...`).
  static String? normalizeProxy(String? raw) {
    final trimmed = raw?.trim() ?? '';
    if (trimmed.isEmpty || trimmed.contains(RegExp(r'\s'))) return null;
    final withScheme = trimmed.contains('://') ? trimmed : 'http://$trimmed';
    final uri = Uri.tryParse(withScheme);
    if (uri == null || uri.host.isEmpty) return null;
    if (uri.scheme != 'http' &&
        uri.scheme != 'https' &&
        uri.scheme != 'socks5' &&
        uri.scheme != 'socks5h' &&
        uri.scheme != 'socks4') {
      return null;
    }
    return withScheme;
  }

  String? get _proxy =>
      normalizeProxy(_accounts.activeAccount?.proxy) ??
      normalizeProxy(AgyRuntime.proxyOverride?.call());

  AgyRelease _release() {
    final proxy = _proxy;
    if (proxy == null) return AgyRelease();
    final uri = Uri.tryParse(proxy);
    if (uri == null || (uri.scheme != 'http' && uri.scheme != 'https')) {
      return AgyRelease();
    }
    final port = uri.hasPort ? uri.port : (uri.scheme == 'https' ? 443 : 80);
    final host = uri.host.contains(':') ? '[${uri.host}]' : uri.host;
    final auth = uri.userInfo.isNotEmpty ? '${uri.userInfo}@' : '';
    final directive = 'PROXY $auth$host:$port';
    return AgyRelease(
      clientFactory: () => HttpClient()..findProxy = (_) => directive,
    );
  }

  Future<Map<String, String>> _runEnvironment() async {
    final env = <String, String>{
      ...await _environment(),
      ...await NetworkProxy.instance.environment(),
      // LangshenAgent updates it (see [install]): agy's own updater would swap
      // the build under the sessions running on it.
      'AGY_CLI_DISABLE_AUTO_UPDATE': '1',
      // Store OAuth credentials inside `--gemini-dir` so multiple account
      // slots stay isolated and switchable.
      'AGY_CLI_FORCE_FILE_TOKEN_STORAGE': '1',
    };
    final proxy = _proxy;
    if (proxy != null) {
      env['HTTP_PROXY'] = proxy;
      env['HTTPS_PROXY'] = proxy;
      env['ALL_PROXY'] = proxy;
      env['http_proxy'] = proxy;
      env['https_proxy'] = proxy;
      env['all_proxy'] = proxy;
    }
    return env;
  }

  /// `agy acp` as each conversation runs it: its conversations in [home].
  List<String> get _acpArguments => [
    'acp',
    '--disable-telemetry',
    '--gemini-dir',
    home,
  ];

  @override
  Future<AcpTransport> start(String cwd) async {
    if (!Directory(cwd).existsSync()) {
      throw AgyUnavailable('The folder $cwd is gone');
    }
    if (_takeSpare() case final spare?) {
      warm();
      return spare;
    }
    final transport = await _launch(cwd);
    warm();
    return transport;
  }

  Future<AgyProcessTransport> _launch(String cwd) async {
    await registry.reaped;
    final executable = await _executable();
    _accounts.ensureAgyTokenFile(_accounts.activeId);
    await Directory(home).create(recursive: true);
    try {
      final process = await Process.start(
        executable,
        _acpArguments,
        workingDirectory: cwd,
        environment: await _runEnvironment(),
        includeParentEnvironment: Platform.isWindows,
      );
      return AgyProcessTransport(process);
    } on ProcessException catch (error) {
      throw AgyUnavailable(
        'Antigravity could not start',
        detail: '$executable\n${error.message}',
      );
    }
  }

  // --- A spare -------------------------------------------------------------------

  /// An agy up and booted, kept a while for the next conversation to start
  /// on at once: its backend boots on the first session asked of it,
  /// asking Google for the account and its models (seconds). Made as one
  /// is started, and on [warm].
  static AgyProcessTransport? _spare;
  static Timer? _spareEnds;
  static bool _warming = false;
  static const _spareFor = Duration(minutes: 10);
  static const _wait = Duration(seconds: 60);

  static AgyProcessTransport? _takeSpare() {
    _spareEnds?.cancel();
    final spare = _spare;
    _spare = null;
    return spare == null || spare.ended ? null : spare;
  }

  static void _keepSpare(AgyProcessTransport transport) {
    if (_spare case final kept? when !kept.ended) {
      transport.close();
      return;
    }
    _spare = transport;
    _spareEnds?.cancel();
    _spareEnds = Timer(_spareFor, dropSpare);
  }

  /// Ends the spare: one booted before a sign-in has the account before.
  static void dropSpare() => _takeSpare()?.close();

  @override
  void resetSpare() => dropSpare();

  @override
  void warm() => unawaited(_warm());

  Future<void> _warm() async {
    if (_warming || (_spare?.ended == false)) return;
    _warming = true;
    try {
      if (await version() == null) return;
      await Directory(home).create(recursive: true);
      final transport = await _launch(home);
      final connection = _query(transport);
      try {
        await connection.request('initialize', agyHello).timeout(_wait);
        // Its backend boots on the first session asked of it.
        await connection.request('session/list', {}).timeout(_wait);
      } on Object {
        connection.close();
        return;
      }
      connection.detach();
      _keepSpare(transport);
    } on Object {
      // None then: the next starts its own.
    } finally {
      _warming = false;
    }
  }

  /// A connection that answers nothing agy asks.
  static AcpConnection _query(AcpTransport transport) => AcpConnection(
    transport,
    onRequest: (method, _) async =>
        throw AcpError(-32601, 'Method not found: $method'),
    onNotification: (_, _) {},
  );

  // --- Installing ----------------------------------------------------------------

  /// Google's release feed: `<feed>/<os>_<arch>.json` tells the version,
  /// its download and its SHA-512 (as `agy update` reads it).
  static const feed = AgyRelease.defaultFeed;

  @override
  Future<String> latestVersion() async =>
      (await _release().latest(AgyRelease.currentTarget())).version;

  @override
  Future<void> install({void Function(double progress)? onProgress}) async {
    final release = _release();
    final build = await release.latest(AgyRelease.currentTarget());
    final managed = _managed;
    final target = File(managed.executableOf(build.version));
    final part = managed.partOf(build);
    if (!target.existsSync()) {
      await release.download(
        build,
        part,
        onProgress: onProgress == null
            ? null
            : (received, total) {
                if (total > 0) onProgress(received / total);
              },
      );
    }
    await managed.installArchive(build, part, prunePrevious: _live.isEmpty);
    dropSpare();
  }

  // --- The account -----------------------------------------------------------------

  @override
  Future<List<AgyModel>> models() async {
    final executable = await _executable();
    _accounts.ensureAgyTokenFile(_accounts.activeId);
    final env = await _runEnvironment();
    // `antigravity models` does not accept `--gemini-dir`; give it an isolated
    // shim HOME whose `.gemini/antigravity-cli/antigravity-oauth-token` mirrors
    // the active account slot so it never touches the user's global ~/.gemini.
    final shimHome = Directory(p.join(home, '.models-home'));
    final shimToken = File(
      p.join(shimHome.path, '.gemini', 'antigravity-cli', 'antigravity-oauth-token'),
    );
    final slotToken = File(_accounts.agyTokenFileFor(_accounts.activeId));
    shimToken.parent.createSync(recursive: true);
    if (slotToken.existsSync()) {
      slotToken.copySync(shimToken.path);
      if (!Platform.isWindows) {
        try {
          Process.runSync('chmod', ['600', shimToken.path]);
        } on Object {
          // Best-effort.
        }
      }
    } else if (shimToken.existsSync()) {
      shimToken.deleteSync();
    }
    env['HOME'] = shimHome.path;
    if (Platform.isWindows) env['USERPROFILE'] = shimHome.path;

    final ProcessResult result;
    try {
      result = await Process.run(
        executable,
        const ['models'],
        environment: env,
        includeParentEnvironment: Platform.isWindows,
        stdoutEncoding: const Utf8Codec(allowMalformed: true),
        stderrEncoding: const Utf8Codec(allowMalformed: true),
      ).timeout(_wait);
    } on TimeoutException {
      throw const AgyUnavailable('Antigravity did not list its models');
    } on ProcessException catch (error) {
      throw AgyUnavailable(
        'Antigravity could not start',
        detail: error.message,
      );
    }
    final output = '${result.stdout}';
    final models = parseAgyModels(output);
    if (models.isNotEmpty) return models;
    final said = '$output\n${result.stderr}'.trim();
    if (RegExp(
      r'log ?in|sign ?in|logged',
      caseSensitive: false,
    ).hasMatch(said)) {
      throw AgyUnavailable(
        'Sign in to Antigravity',
        signIn: true,
        detail: said,
      );
    }
    throw AgyUnavailable('Antigravity listed no models', detail: said);
  }

  /// Runs [use] on an agy of its own, initialized, and ends it.
  Future<T> _session<T>(
    Future<T> Function(AcpConnection connection) use,
  ) async {
    dropSpare();
    await Directory(home).create(recursive: true);
    final transport = await _launch(home);
    final connection = _query(transport);
    try {
      await connection.request('initialize', agyHello).timeout(_wait);
      return await use(connection);
    } finally {
      connection.close();
    }
  }

  @override
  Future<void> signIn({Future<void>? cancel}) => _session((connection) async {
    // Given up: its agy ended, the browser's sign-in with it.
    unawaited(cancel?.then((_) => connection.close()));
    try {
      await connection
          .request('authenticate', {'methodId': 'oauth-personal'})
          .timeout(const Duration(minutes: 10));
      if (_accounts.activeId == null) {
        _accounts.ensureDefaultSlot();
      }
      _accounts.syncFromAgyTokenFile(_accounts.activeId);
    } on TimeoutException {
      throw const AgyUnavailable('Signing in to Antigravity timed out');
    } on AcpError catch (error) {
      throw AgyUnavailable(
        'Signing in to Antigravity did not finish',
        detail: error.message,
      );
    }
  });

  @override
  Future<AgyManualSignIn> startManualSignIn() async {
    dropSpare();
    final executable = await _executable();
    await Directory(home).create(recursive: true);
    final env = <String, String>{
      ...await _runEnvironment(),
      // Prefer printing the OAuth URL without forcibly opening a browser.
      'NO_BROWSER': '1',
    };
    final Process process;
    try {
      process = await Process.start(
        executable,
        [
          'acp',
          '--login',
          '--disable-telemetry',
          '--gemini-dir',
          home,
        ],
        workingDirectory: home,
        environment: env,
        includeParentEnvironment: Platform.isWindows,
      );
    } on ProcessException catch (error) {
      throw AgyUnavailable(
        'Antigravity could not start',
        detail: '$executable\n${error.message}',
      );
    }
    return _LocalManualSignIn(
      process,
      onSucceeded: () {
        if (_accounts.activeId == null) {
          _accounts.ensureDefaultSlot();
        }
        _accounts.syncFromAgyTokenFile(_accounts.activeId);
      },
    );
  }

  @override
  Future<void> signOut() => _session((connection) async {
    try {
      await connection.request('logout', {}).timeout(_wait);
    } on AcpError catch (error) {
      throw AgyUnavailable(
        'Signing out of Antigravity did not finish',
        detail: error.message,
      );
    }
  });

  @override
  Future<void> deleteSession(String sessionId) =>
      _managed.deleteSession(sessionId);

  @override
  Future<void> stopAll() async {
    _spareEnds?.cancel();
    _spare = null;
    for (final process in [..._live]) {
      process.kill();
    }
    _live.clear();
    await registry.flush();
  }
}

/// An `agy acp` process registered in [LocalAgyRuntime.registry], wrapping
/// [AcpProcessTransport].
class AgyProcessTransport extends AcpProcessTransport {
  AgyProcessTransport(Process process)
    : super(
        process,
        onExit: (_) {
          LocalAgyRuntime._live.remove(process);
          unawaited(LocalAgyRuntime.registry.remove(process.pid));
        },
      ) {
    LocalAgyRuntime._live.add(process);
    unawaited(LocalAgyRuntime.registry.add(process.pid));
  }
}

class _LocalManualSignIn implements AgyManualSignIn {
  _LocalManualSignIn(this._process, {this.onSucceeded}) {
    unawaited(_process.stdin.done.then<void>((_) {}, onError: (Object _) {}));
    final recentLines = <String>[];
    void handleLine(String line) {
      if (_cancelled) return;
      recentLines.add(line);
      if (recentLines.length > 30) recentLines.removeAt(0);
      final info = parseAgyOAuthUrl(line);
      if (info != null && !_urls.isClosed) {
        _urls.add(info.url);
      }
    }

    final outDone = _process.stdout
        .transform(const Utf8Decoder(allowMalformed: true))
        .transform(const LineSplitter())
        .listen(handleLine, onError: (Object _) {})
        .asFuture<void>()
        .catchError((Object _) {});
    final errDone = _process.stderr
        .transform(const Utf8Decoder(allowMalformed: true))
        .transform(const LineSplitter())
        .listen(handleLine, onError: (Object _) {})
        .asFuture<void>()
        .catchError((Object _) {});

    unawaited(
      _process.exitCode.then((code) async {
        await Future.wait([outDone, errDone]).timeout(
          const Duration(seconds: 2),
          onTimeout: () => const [],
        );
        if (!_urls.isClosed) await _urls.close();
        if (_done.isCompleted) return;
        if (_cancelled) {
          _done.complete();
        } else if (code == 0) {
          LocalAgyRuntime.dropSpare();
          onSucceeded?.call();
          _done.complete();
        } else {
          final detail = recentLines.join('\n').trim();
          _done.completeError(
            AgyUnavailable(
              'Signing in to Antigravity did not finish',
              detail: detail.isEmpty ? 'Exit code $code' : detail,
            ),
          );
        }
      }),
    );
  }

  final Process _process;
  final VoidCallback? onSucceeded;
  final _urls = StreamController<String>.broadcast();
  final _done = Completer<void>();
  bool _cancelled = false;

  @override
  Stream<String> get urls => _urls.stream;

  @override
  Future<void> get done => _done.future;

  @override
  Future<void> submitCode(String input) async {
    var value = input.trim();
    if (value.isEmpty) return;
    // Allow pasting either the raw authorization code or the full callback URL.
    final uri = Uri.tryParse(value);
    final extracted = uri?.queryParameters['code'];
    if (extracted != null && extracted.isNotEmpty) {
      value = extracted.trim();
    }
    try {
      _process.stdin.write('$value\n');
      await _process.stdin.flush();
    } on Object catch (error) {
      throw AgyUnavailable(
        'Could not send authorization code to Antigravity',
        detail: '$error',
      );
    }
  }

  @override
  void cancel() {
    if (_cancelled) return;
    _cancelled = true;
    _process.kill();
    if (!_urls.isClosed) unawaited(_urls.close());
    if (!_done.isCompleted) _done.complete();
  }
}
