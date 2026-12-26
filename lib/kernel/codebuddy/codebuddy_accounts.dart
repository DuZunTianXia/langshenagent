import 'dart:async';
import 'dart:convert';
import 'dart:math' as math;

import 'package:flutter/foundation.dart';

import 'codebuddy_accounts_storage_stub.dart'
    if (dart.library.io) 'codebuddy_accounts_storage_io.dart'
    as storage;
import 'codebuddy_ipv6_proxy_stub.dart'
    if (dart.library.io) 'codebuddy_ipv6_proxy_io.dart'
    as ipv6_proxy;

/// Official Chinese display names for CodeBuddy / WorkBuddy credit packages
/// (synced from `workbuddy-switch/src/lib/credit-package-names.ts`).
const Map<String, String> codeBuddyCreditPackageNames = {
  'TCACA_code_001_PqouKr6QWV': 'CodeBuddy 个人体验版',
  'TCACA_code_002_AkiJS3ZHF5': '版本基础用量',
  'TCACA_code_003_FAnt7lcmRT': 'CodeBuddy 个人标准版',
  'TCACA_code_005_maRGyrHhw1': '版本基础用量',
  'TCACA_code_006_DbXS0lrypC': 'CodeBuddy 个人体验版',
  'TCACA_code_007_nzdH5h4Nl0': '平台奖励积分',
  'TCACA_code_008_cfWoLwvjU4': '版本基础用量',
  'TCACA_code_009_0XmEQc2xOf': '购买积分',
  'TCACA_code_023_4xbGhMrE6q': '版本基础用量',
  'TCACA_code_026_BaESVICNoi': '版本基础用量',
  'TCACA_code_027_0FCGVA6vSa': '版本基础用量',
  'TCACA_code_028_NtpWi0jzXs': '版本赠送用量',
  'TCACA_code_029_6wCGEWquYy': '平台奖励积分',
  'TCACA_code_030_BjSt89qTvr': '平台奖励积分',
  'TCACA_code_035_ArVxJcGDsm': '版本基础用量',
  'TCACA_code_036_lupO5WgNdG': '购买积分',
  'TCACA_code_037_WxOD3MpI2o': '版本赠送用量',
  'TCACA_code_038_OhvqZtiPKr': '购买积分',
  'TCACA_code_039_KRcQj7wUat': '版本基础用量',
  'TCACA_code_040_mi9rCYg46x': '版本基础用量',
};

/// Formats a CodeBuddy credit amount without trailing `.0`.
String formatCodeBuddyCredits(double value) {
  if (value == value.roundToDouble()) return value.round().toString();
  final fixed = value.toStringAsFixed(1);
  return fixed.endsWith('.0') ? fixed.substring(0, fixed.length - 2) : fixed;
}

String resolveCodeBuddyPackageName(String? code, String? rawName) {
  if (code != null) {
    final mapped = codeBuddyCreditPackageNames[code.trim()];
    if (mapped != null) return mapped;
  }
  final name = rawName?.trim();
  if (name != null && name.isNotEmpty) {
    final mappedByName = codeBuddyCreditPackageNames[name];
    if (mappedByName != null) return mappedByName;
    return name;
  }
  if (code != null && code.trim().isNotEmpty) return code.trim();
  return '积分包';
}

/// CodeBuddy / WorkBuddy account edition: domestic (CN) or international (AI).
enum CodeBuddyVariant {
  cn(
    id: 'cn',
    label: '国内版 CN',
    apiEndpoint: 'https://www.codebuddy.cn',
    webEndpoint: 'https://www.workbuddy.cn',
    apiPrefix: '/v2/plugin',
    oauthPlatform: 'workbuddy',
    internetEnvironment: 'internal',
    cliBaseUrl: null,
  ),
  ai(
    id: 'ai',
    label: '国际版 AI',
    apiEndpoint: 'https://www.workbuddy.ai',
    webEndpoint: 'https://www.workbuddy.ai',
    apiPrefix: '/v2/plugin',
    oauthPlatform: 'workbuddy-ai',
    internetEnvironment: 'public',
    cliBaseUrl: 'https://www.codebuddy.ai/v2',
  );

  const CodeBuddyVariant({
    required this.id,
    required this.label,
    required this.apiEndpoint,
    required this.webEndpoint,
    required this.apiPrefix,
    required this.oauthPlatform,
    required this.internetEnvironment,
    required this.cliBaseUrl,
  });

  final String id;
  final String label;
  final String apiEndpoint;
  final String webEndpoint;
  final String apiPrefix;
  final String oauthPlatform;
  final String internetEnvironment;
  final String? cliBaseUrl;

  List<String> billingUrls(String path) => [
    '$webEndpoint$path',
    '$webEndpoint/v2$path',
    if (apiEndpoint != webEndpoint) '$apiEndpoint$path',
  ];

  static CodeBuddyVariant parse(Object? raw, {String? domain}) {
    final text = raw?.toString().trim().toLowerCase();
    if (text == 'ai' || text == 'global' || text == 'international') {
      return CodeBuddyVariant.ai;
    }
    if (text == 'cn') return CodeBuddyVariant.cn;
    final dom = domain?.trim().toLowerCase() ?? '';
    if (dom.endsWith('.workbuddy.ai') || dom.endsWith('.codebuddy.ai')) {
      return CodeBuddyVariant.ai;
    }
    return CodeBuddyVariant.cn;
  }

  bool matchesDomain(String? domain) {
    final dom = domain?.trim().toLowerCase() ?? '';
    if (dom.isEmpty) return true;
    final isAiDomain =
        dom.endsWith('.workbuddy.ai') ||
        dom == 'workbuddy.ai' ||
        dom.endsWith('.codebuddy.ai') ||
        dom == 'codebuddy.ai';
    return this == CodeBuddyVariant.ai ? isAiDomain : !isAiDomain;
  }
}

/// A model offered by CodeBuddy CLI, toggleable in Settings → CodeBuddy.
class CodeBuddyModelEntry {
  const CodeBuddyModelEntry({
    required this.id,
    required this.name,
    this.description = '',
    this.enabled = true,
  });

  factory CodeBuddyModelEntry.fromJson(Map<String, Object?> json) =>
      CodeBuddyModelEntry(
        id: '${json['id'] ?? ''}',
        name: '${json['name'] ?? json['id'] ?? ''}',
        description: '${json['description'] ?? ''}',
        enabled: json['enabled'] is bool ? json['enabled'] as bool : true,
      );

  final String id;
  final String name;
  final String description;
  final bool enabled;

  CodeBuddyModelEntry copyWith({bool? enabled}) => CodeBuddyModelEntry(
    id: id,
    name: name,
    description: description,
    enabled: enabled ?? this.enabled,
  );

  Map<String, Object?> toJson() => {
    'id': id,
    'name': name,
    if (description.isNotEmpty) 'description': description,
    'enabled': enabled,
  };
}

/// A single credit/resource package in [CodeBuddyQuotaSnapshot].
class CodeBuddyCreditPackage {
  const CodeBuddyCreditPackage({
    required this.name,
    required this.total,
    required this.remaining,
    required this.used,
    this.code,
    this.expireAt,
  });

  factory CodeBuddyCreditPackage.fromJson(Map<String, Object?> json) {
    final code = json['code'] as String?;
    final rawName = json['name'] as String?;
    return CodeBuddyCreditPackage(
      name: resolveCodeBuddyPackageName(code, rawName),
      code: code,
      total: (json['total'] as num?)?.toDouble() ?? 0,
      remaining: (json['remaining'] as num?)?.toDouble() ?? 0,
      used: (json['used'] as num?)?.toDouble() ?? 0,
      expireAt: json['expireAt'] is String
          ? DateTime.tryParse(json['expireAt'] as String)
          : null,
    );
  }

  final String name;
  final String? code;
  final double total;
  final double remaining;
  final double used;
  final DateTime? expireAt;

  String get displayName => resolveCodeBuddyPackageName(code, name);

  int get percentRemaining =>
      total <= 0 ? 0 : ((remaining / total) * 100).round().clamp(0, 100);

  Map<String, Object?> toJson() => {
    'name': displayName,
    if (code != null) 'code': code,
    'total': total,
    'remaining': remaining,
    'used': used,
    if (expireAt != null) 'expireAt': expireAt!.toUtc().toIso8601String(),
  };
}

/// Cached credit/quota snapshot for a [CodeBuddyAccount].
class CodeBuddyQuotaSnapshot {
  const CodeBuddyQuotaSnapshot({
    required this.total,
    required this.remaining,
    required this.used,
    this.packages = const [],
    this.updatedAt,
    this.error,
  });

  factory CodeBuddyQuotaSnapshot.fromJson(Map<String, Object?> json) =>
      CodeBuddyQuotaSnapshot(
        total: (json['total'] as num?)?.toDouble() ?? 0,
        remaining: (json['remaining'] as num?)?.toDouble() ?? 0,
        used: (json['used'] as num?)?.toDouble() ?? 0,
        packages: [
          if (json['packages'] case final List raw)
            for (final item in raw)
              if (item is Map)
                CodeBuddyCreditPackage.fromJson(item.cast<String, Object?>()),
        ],
        updatedAt: json['updatedAt'] is String
            ? DateTime.tryParse(json['updatedAt'] as String)
            : null,
        error: json['error'] as String?,
      );

  final double total;
  final double remaining;
  final double used;
  final List<CodeBuddyCreditPackage> packages;
  final DateTime? updatedAt;
  final String? error;

  double get effectiveTotal => total > 0
      ? total
      : packages.fold<double>(0, (sum, pkg) => sum + pkg.total);

  double get effectiveRemaining => total > 0
      ? remaining
      : packages.fold<double>(0, (sum, pkg) => sum + pkg.remaining);

  int get percentRemaining {
    final t = effectiveTotal;
    return t <= 0 ? 0 : ((effectiveRemaining / t) * 100).round().clamp(0, 100);
  }

  Map<String, Object?> toJson() => {
    'total': total,
    'remaining': remaining,
    'used': used,
    'packages': [for (final p in packages) p.toJson()],
    if (updatedAt != null) 'updatedAt': updatedAt!.toUtc().toIso8601String(),
    if (error != null) 'error': error,
  };
}

/// Multi-account scheduling strategy for CodeBuddy requests.
enum CodeBuddyRotationMode {
  off(
    id: 'off',
    label: '固定账号',
    description: '始终使用当前选中的账号，不自动切换',
  ),
  onQuotaExhausted(
    id: 'onQuotaExhausted',
    label: '限额切换',
    description: '当前账号积分耗尽或触发限额报错时，自动切换到可用账号并重试',
  ),
  random(
    id: 'random',
    label: '随机轮询',
    description: '每次请求从可用账号中随机选取（跳过已耗尽与限流冷却账号），遇限额自动换号重试',
  ),
  roundRobin(
    id: 'roundRobin',
    label: '顺序轮询',
    description: '每次请求按账号顺序轮流切换（跳过已耗尽与限流冷却账号），遇限额自动换号重试',
  );

  const CodeBuddyRotationMode({
    required this.id,
    required this.label,
    required this.description,
  });

  final String id;
  final String label;
  final String description;

  static CodeBuddyRotationMode parse(
    Object? raw, {
    bool legacyAutoRotate = false,
  }) {
    final text = raw?.toString().trim();
    for (final mode in values) {
      if (mode.id == text) return mode;
    }
    return legacyAutoRotate
        ? CodeBuddyRotationMode.onQuotaExhausted
        : CodeBuddyRotationMode.off;
  }
}

/// A saved CodeBuddy account (imported from JSON or added via OAuth QR login).
class CodeBuddyAccount {
  const CodeBuddyAccount({
    required this.id,
    required this.accessToken,
    required this.variant,
    this.uid,
    this.nickname,
    this.email,
    this.enterpriseName,
    this.enterpriseId,
    this.refreshToken,
    this.tokenType = 'Bearer',
    this.domain,
    this.expiresAt,
    this.refreshExpiresAt,
    this.createdAt,
    this.lastSwitchedAt,
    this.note,
    this.tags = const [],
    this.proxy,
    this.ipv6,
    this.quota,
    this.lastCheckinDate,
    this.lastCheckinMessage,
  });

  final String id;
  final String? uid;
  final String? nickname;
  final String? email;
  final String? enterpriseName;
  final String? enterpriseId;
  final String accessToken;
  final String? refreshToken;
  final String tokenType;
  final String? domain;
  final CodeBuddyVariant variant;
  final int? expiresAt;
  final int? refreshExpiresAt;
  final int? createdAt;
  final int? lastSwitchedAt;
  final String? note;
  final List<String> tags;
  final String? proxy;
  final String? ipv6;
  final CodeBuddyQuotaSnapshot? quota;
  final String? lastCheckinDate;
  final String? lastCheckinMessage;

  bool get checkedInToday => lastCheckinDate == todayDateKey();

  static String todayDateKey([DateTime? now]) {
    final dt = (now ?? DateTime.now()).toLocal();
    String p2(int v) => v.toString().padLeft(2, '0');
    return '${dt.year}-${p2(dt.month)}-${p2(dt.day)}';
  }

  String get displayName {
    final mail = email?.trim();
    if (mail != null && mail.isNotEmpty) return mail;
    final nick = nickname?.trim();
    if (nick != null && nick.isNotEmpty) return nick;
    final u = uid?.trim();
    if (u != null && u.isNotEmpty) return u;
    return id;
  }

  static CodeBuddyAccount? tryFromJson(
    Map<String, Object?> json, {
    String? fallbackId,
  }) {
    final rawToken = json['access_token'] ?? json['accessToken'];
    if (rawToken is! String || rawToken.trim().isEmpty) {
      return null;
    }
    final domain = _str(json['domain']);
    final id = _str(json['id']) ?? fallbackId ?? _generateId();
    return CodeBuddyAccount(
      id: id,
      uid: _str(json['uid']),
      nickname: _str(json['nickname']),
      email: _str(json['email']),
      enterpriseName: _str(json['enterpriseName']),
      enterpriseId: _str(json['enterpriseId']),
      accessToken: rawToken.trim(),
      refreshToken: _str(json['refresh_token'] ?? json['refreshToken']),
      tokenType: _str(json['token_type'] ?? json['tokenType']) ?? 'Bearer',
      domain: domain,
      variant: CodeBuddyVariant.parse(json['variant'], domain: domain),
      expiresAt: _num(json['expiresAt'] ?? json['expires_at']),
      refreshExpiresAt: _num(
        json['refreshExpiresAt'] ?? json['refresh_expires_at'],
      ),
      createdAt: _num(json['createdAt']),
      lastSwitchedAt: _num(json['lastSwitchedAt']),
      note: _str(json['note']),
      tags: [
        if (json['tags'] case final List rawTags)
          for (final tag in rawTags)
            if (tag is String && tag.trim().isNotEmpty) tag.trim(),
      ],
      proxy: _str(json['proxy']),
      ipv6: _str(json['ipv6']),
      lastCheckinDate: _str(json['lastCheckinDate']),
      lastCheckinMessage: _str(json['lastCheckinMessage']),
      quota: json['quota'] is Map
          ? CodeBuddyQuotaSnapshot.fromJson(
              (json['quota'] as Map).cast<String, Object?>(),
            )
          : null,
    );
  }

  Map<String, Object?> toJson() => {
    'id': id,
    if (uid != null) 'uid': uid,
    if (nickname != null) 'nickname': nickname,
    if (email != null) 'email': email,
    if (enterpriseName != null) 'enterpriseName': enterpriseName,
    if (enterpriseId != null) 'enterpriseId': enterpriseId,
    'access_token': accessToken,
    if (refreshToken != null) 'refresh_token': refreshToken,
    'token_type': tokenType,
    if (domain != null) 'domain': domain,
    'variant': variant.id,
    if (expiresAt != null) 'expiresAt': expiresAt,
    if (refreshExpiresAt != null) 'refreshExpiresAt': refreshExpiresAt,
    if (createdAt != null) 'createdAt': createdAt,
    if (lastSwitchedAt != null) 'lastSwitchedAt': lastSwitchedAt,
    if (note != null) 'note': note,
    if (tags.isNotEmpty) 'tags': tags,
    if (proxy != null) 'proxy': proxy,
    if (ipv6 != null) 'ipv6': ipv6,
    if (lastCheckinDate != null) 'lastCheckinDate': lastCheckinDate,
    if (lastCheckinMessage != null) 'lastCheckinMessage': lastCheckinMessage,
    if (quota != null) 'quota': quota!.toJson(),
  };

  CodeBuddyAccount copyWith({
    String? id,
    String? accessToken,
    String? refreshToken,
    int? expiresAt,
    int? refreshExpiresAt,
    int? lastSwitchedAt,
    String? note,
    bool clearNote = false,
    List<String>? tags,
    String? proxy,
    bool clearProxy = false,
    String? ipv6,
    bool clearIpv6 = false,
    CodeBuddyQuotaSnapshot? quota,
    String? lastCheckinDate,
    String? lastCheckinMessage,
  }) => CodeBuddyAccount(
    id: id ?? this.id,
    uid: uid,
    nickname: nickname,
    email: email,
    enterpriseName: enterpriseName,
    enterpriseId: enterpriseId,
    accessToken: accessToken ?? this.accessToken,
    refreshToken: refreshToken ?? this.refreshToken,
    tokenType: tokenType,
    domain: domain,
    variant: variant,
    expiresAt: expiresAt ?? this.expiresAt,
    refreshExpiresAt: refreshExpiresAt ?? this.refreshExpiresAt,
    createdAt: createdAt,
    lastSwitchedAt: lastSwitchedAt ?? this.lastSwitchedAt,
    note: clearNote ? null : (note ?? this.note),
    tags: tags ?? this.tags,
    proxy: clearProxy ? null : (proxy ?? this.proxy),
    ipv6: clearIpv6 ? null : (ipv6 ?? this.ipv6),
    quota: quota ?? this.quota,
    lastCheckinDate: lastCheckinDate ?? this.lastCheckinDate,
    lastCheckinMessage: lastCheckinMessage ?? this.lastCheckinMessage,
  );

  static String? _str(Object? raw) =>
      raw is String && raw.trim().isNotEmpty ? raw.trim() : null;

  static int? _num(Object? raw) => raw is num ? raw.toInt() : null;

  static String _generateId() {
    final rng = math.Random();
    final ts = DateTime.now().millisecondsSinceEpoch.toRadixString(16);
    final rand = rng.nextInt(0xFFFFFF).toRadixString(16).padLeft(6, '0');
    return 'cb-$ts-$rand';
  }
}

class CodeBuddyImportResult {
  const CodeBuddyImportResult({
    required this.imported,
    required this.skipped,
    required this.overwritten,
  });

  final int imported;
  final int skipped;
  final int overwritten;
}

/// Manages isolated CodeBuddy accounts, models, proxies, and quota snapshots.
/// Never shares `~/.codebuddy` with the system CLI: every account runs inside
/// its own isolated directory under `<dataDir>/codebuddy/accounts/<id>/`.
class CodeBuddyAccountsStore extends ChangeNotifier {
  CodeBuddyAccountsStore({this._persist = true}) {
    if (_persist) _load();
  }

  static CodeBuddyAccountsStore? _instance;
  static CodeBuddyAccountsStore get instance =>
      _instance ??= CodeBuddyAccountsStore();

  final bool _persist;
  final List<CodeBuddyAccount> _accounts = [];
  List<CodeBuddyModelEntry> _models = [];
  bool _enabled = true;
  String? _activeId;
  String? _globalProxy;
  String? _ipv6Prefix;
  bool _autoCheckinEnabled = false;
  int _autoCheckinHour = 9;
  int _autoCheckinMinute = 0;
  String? _lastAutoCheckinDate;
  CodeBuddyRotationMode _rotationMode = CodeBuddyRotationMode.off;
  final Map<String, DateTime> _rateLimitCooldowns = {};
  final math.Random _random = math.Random();

  bool get enabled => _enabled;
  List<CodeBuddyAccount> get accounts => List.unmodifiable(_accounts);
  List<CodeBuddyModelEntry> get models => List.unmodifiable(_models);
  List<CodeBuddyModelEntry> get enabledModels => [
    for (final m in _models)
      if (m.enabled) m,
  ];
  String? get activeId => _activeId;
  String? get globalProxy => _globalProxy;
  String? get ipv6Prefix => _ipv6Prefix;
  bool get autoCheckinEnabled => _autoCheckinEnabled;
  int get autoCheckinHour => _autoCheckinHour;
  int get autoCheckinMinute => _autoCheckinMinute;
  String? get lastAutoCheckinDate => _lastAutoCheckinDate;
  CodeBuddyRotationMode get rotationMode => _rotationMode;
  bool get autoRotateOnQuotaExhausted =>
      _rotationMode != CodeBuddyRotationMode.off;
  String get autoCheckinTimeLabel =>
      '${_autoCheckinHour.toString().padLeft(2, '0')}:'
      '${_autoCheckinMinute.toString().padLeft(2, '0')}';

  CodeBuddyAccount? get activeAccount {
    final id = _activeId;
    if (id == null) return _accounts.firstOrNull;
    for (final acc in _accounts) {
      if (acc.id == id) return acc;
    }
    return _accounts.firstOrNull;
  }

  List<String> get allTags {
    final set = <String>{};
    for (final acc in _accounts) {
      set.addAll(acc.tags);
    }
    return set.toList()..sort();
  }

  String? effectiveProxyFor(CodeBuddyAccount? account) {
    final perAccount = account?.proxy?.trim();
    if (perAccount != null && perAccount.isNotEmpty) return perAccount;
    final ipv6 = account?.ipv6?.trim();
    if (ipv6 != null && ipv6.isNotEmpty) {
      final local = ipv6_proxy.cachedIpv6ProxyUrl(ipv6);
      if (local != null) return local;
    }
    final global = _globalProxy?.trim();
    return (global != null && global.isNotEmpty) ? global : null;
  }

  /// Ensures any local IPv6 CONNECT relay needed for [account] is running and
  /// returns the effective proxy URL for HTTP/ACP requests.
  Future<String?> prepareProxyFor(CodeBuddyAccount? account) async {
    final perAccount = account?.proxy?.trim();
    if (perAccount != null && perAccount.isNotEmpty) return perAccount;
    final ipv6 = account?.ipv6?.trim();
    if (ipv6 != null && ipv6.isNotEmpty) {
      final local = await ipv6_proxy.ensureIpv6ProxyUrl(ipv6);
      if (local != null) return local;
    }
    final global = _globalProxy?.trim();
    return (global != null && global.isNotEmpty) ? global : null;
  }

  /// Isolated environment variables for `codebuddy --acp`.
  /// Uses `CODEBUDDY_CONFIG_DIR` / `WORKBUDDY_CONFIG_DIR` / `CODEBUDDY_HOME`
  /// so CodeBuddy's own auth, sessions, logs, and settings stay isolated per
  /// account under `<dataDir>/codebuddy/accounts/<id>/.codebuddy` WITHOUT
  /// overriding `HOME` / `USERPROFILE` (which would break `git`, `ssh`, `gh`,
  /// `npm`, `go`, `flutter`, `~/`, etc. inside Bash tool calls).
  Map<String, String> envForActiveAccount() => envForAccount(activeAccount);

  /// Isolated environment variables for [account] (or no account credentials
  /// when null).
  Map<String, String> envForAccount(CodeBuddyAccount? account) {
    final isolatedHome = storage.isolatedHomeDirFor(account?.id);
    final configDir = isolatedHome == null ? null : '$isolatedHome/.codebuddy';
    final env = <String, String>{
      if (configDir != null) ...{
        'CODEBUDDY_CONFIG_DIR': configDir,
        'WORKBUDDY_CONFIG_DIR': configDir,
        'CODEBUDDY_HOME': configDir,
      },
      if (account != null) ...{
        'CODEBUDDY_AUTH_TOKEN': account.accessToken,
        'CODEBUDDY_INTERNET_ENVIRONMENT': account.variant.internetEnvironment,
        'CODEBUDDY_BASE_URL': ?account.variant.cliBaseUrl,
      },
    };
    final proxy = effectiveProxyFor(account);
    if (proxy != null) {
      env['HTTP_PROXY'] = proxy;
      env['HTTPS_PROXY'] = proxy;
      env['ALL_PROXY'] = proxy;
    }
    return env;
  }

  void setEnabled(bool value) {
    if (_enabled == value) return;
    _enabled = value;
    _save();
    notifyListeners();
  }

  void setModels(List<CodeBuddyModelEntry> discovered) {
    final existingEnabled = {
      for (final m in _models) m.id: m.enabled,
    };
    _models = [
      for (final m in discovered)
        m.copyWith(enabled: existingEnabled[m.id] ?? true),
    ];
    _save();
    notifyListeners();
  }

  void toggleModel(String id, bool enabled) {
    _models = [
      for (final m in _models)
        if (m.id == id) m.copyWith(enabled: enabled) else m,
    ];
    _save();
    notifyListeners();
  }

  void setAllModelsEnabled(bool enabled) {
    _models = [for (final m in _models) m.copyWith(enabled: enabled)];
    _save();
    notifyListeners();
  }

  void setGlobalProxy(String? proxy) {
    final trimmed = proxy?.trim();
    final next = (trimmed == null || trimmed.isEmpty) ? null : trimmed;
    if (_globalProxy == next) return;
    _globalProxy = next;
    _save();
    notifyListeners();
  }

  void setAutoCheckin({bool? enabled, int? hour, int? minute}) {
    final nextEnabled = enabled ?? _autoCheckinEnabled;
    final nextHour = (hour ?? _autoCheckinHour).clamp(0, 23);
    final nextMinute = (minute ?? _autoCheckinMinute).clamp(0, 59);
    if (nextEnabled == _autoCheckinEnabled &&
        nextHour == _autoCheckinHour &&
        nextMinute == _autoCheckinMinute) {
      return;
    }
    _autoCheckinEnabled = nextEnabled;
    _autoCheckinHour = nextHour;
    _autoCheckinMinute = nextMinute;
    _lastAutoCheckinDate = null;
    _save();
    notifyListeners();
  }

  void markAutoCheckinRan(String dateKey) {
    if (_lastAutoCheckinDate == dateKey) return;
    _lastAutoCheckinDate = dateKey;
    _save();
    notifyListeners();
  }

  void setRotationMode(CodeBuddyRotationMode mode) {
    if (_rotationMode == mode) return;
    _rotationMode = mode;
    _save();
    notifyListeners();
  }

  void setAutoRotateOnQuotaExhausted(bool enabled) {
    if (enabled) {
      if (_rotationMode == CodeBuddyRotationMode.off) {
        setRotationMode(CodeBuddyRotationMode.onQuotaExhausted);
      }
    } else {
      setRotationMode(CodeBuddyRotationMode.off);
    }
  }

  /// Marks [id] as temporarily rate-limited so request scheduling skips it
  /// until [duration] elapses without wiping its cached credit balance.
  void markRateLimited(
    String id, {
    Duration duration = const Duration(minutes: 2),
    DateTime? now,
  }) {
    final base = now ?? DateTime.now();
    _rateLimitCooldowns[id] = base.add(duration);
  }

  /// Whether [id] is currently in a temporary rate-limit cooldown window.
  bool isCoolingDown(String id, {DateTime? now}) {
    final until = _rateLimitCooldowns[id];
    if (until == null) return false;
    if ((now ?? DateTime.now()).isAfter(until)) {
      _rateLimitCooldowns.remove(id);
      return false;
    }
    return true;
  }

  void clearCooldown(String id) {
    _rateLimitCooldowns.remove(id);
  }

  bool _isExhausted(CodeBuddyAccount acc) {
    final q = acc.quota;
    return q != null &&
        q.error == null &&
        q.effectiveTotal > 0 &&
        q.effectiveRemaining <= 0;
  }

  bool _isAvailable(CodeBuddyAccount acc, {DateTime? now}) =>
      !isCoolingDown(acc.id, now: now) && !_isExhausted(acc);

  /// Returns eligible accounts in [_accounts] order, preferring Tier-1
  /// (healthy remaining quota or unfetched quota) and [preferredVariant] first.
  List<CodeBuddyAccount> _eligibleCandidates({
    Set<String> excludeIds = const {},
    CodeBuddyVariant? preferredVariant,
    DateTime? now,
  }) {
    List<CodeBuddyAccount> filter(
      Iterable<CodeBuddyAccount> source, {
      required bool allowQuotaError,
    }) => [
      for (final acc in source)
        if (!excludeIds.contains(acc.id) &&
            _isAvailable(acc, now: now) &&
            (allowQuotaError || acc.quota?.error == null))
          acc,
    ];

    if (preferredVariant != null) {
      final sameTier1 = filter(
        _accounts.where((a) => a.variant == preferredVariant),
        allowQuotaError: false,
      );
      if (sameTier1.isNotEmpty) return sameTier1;
    }
    final allTier1 = filter(_accounts, allowQuotaError: false);
    if (allTier1.isNotEmpty) return allTier1;

    if (preferredVariant != null) {
      final sameTier2 = filter(
        _accounts.where((a) => a.variant == preferredVariant),
        allowQuotaError: true,
      );
      if (sameTier2.isNotEmpty) return sameTier2;
    }
    return filter(_accounts, allowQuotaError: true);
  }

  /// Selects and activates an account for an outgoing CodeBuddy request
  /// according to [rotationMode].
  ///
  /// - [CodeBuddyRotationMode.off]: keeps [activeAccount].
  /// - [CodeBuddyRotationMode.onQuotaExhausted]: keeps [activeAccount] if
  ///   available, otherwise rotates to the best available account.
  /// - [CodeBuddyRotationMode.random]: randomly picks an available account
  ///   (avoiding repeating [currentAccountId] when at least 2 healthy accounts
  ///   exist).
  /// - [CodeBuddyRotationMode.roundRobin]: advances sequentially through
  ///   available accounts in list order.
  CodeBuddyAccount? pickAccountForRequest({
    String? currentAccountId,
    Set<String> excludeIds = const {},
    math.Random? random,
    DateTime? now,
  }) {
    if (_accounts.isEmpty) return null;
    final current = activeAccount;
    if (_rotationMode == CodeBuddyRotationMode.off) {
      return current;
    }

    if (_rotationMode == CodeBuddyRotationMode.onQuotaExhausted) {
      if (current != null &&
          !excludeIds.contains(current.id) &&
          _isAvailable(current, now: now)) {
        return current;
      }
      return rotateToNextAvailableAccount(
        exhaustedAccountId: current?.id,
        excludeIds: excludeIds,
        random: random,
        now: now,
      ) ?? current;
    }

    final candidates = _eligibleCandidates(
      excludeIds: excludeIds,
      preferredVariant: current?.variant,
      now: now,
    );
    if (candidates.isEmpty) {
      return current != null && !excludeIds.contains(current.id)
          ? current
          : null;
    }

    final anchorId = currentAccountId ?? current?.id;
    late final CodeBuddyAccount picked;
    if (_rotationMode == CodeBuddyRotationMode.random) {
      final pool = anchorId != null && candidates.length >= 2
          ? [
              for (final acc in candidates)
                if (acc.id != anchorId) acc,
            ]
          : candidates;
      final effectivePool = pool.isEmpty ? candidates : pool;
      final rng = random ?? _random;
      picked = effectivePool[rng.nextInt(effectivePool.length)];
    } else {
      // Round-robin: pick the first eligible account strictly after anchorId
      // in _accounts order, wrapping around to the start.
      final anchorIndex = anchorId == null
          ? -1
          : _accounts.indexWhere((a) => a.id == anchorId);
      final candidateIds = {for (final c in candidates) c.id};
      CodeBuddyAccount? next;
      if (anchorIndex >= 0) {
        for (var offset = 1; offset <= _accounts.length; offset++) {
          final acc = _accounts[(anchorIndex + offset) % _accounts.length];
          if (candidateIds.contains(acc.id)) {
            next = acc;
            break;
          }
        }
      }
      picked = next ?? candidates.first;
    }

    if (picked.id != _activeId) {
      setActive(picked.id);
    } else {
      final idx = _accounts.indexWhere((a) => a.id == picked.id);
      if (idx >= 0) {
        _accounts[idx] = _accounts[idx].copyWith(
          lastSwitchedAt: (now ?? DateTime.now()).millisecondsSinceEpoch,
        );
        _save();
      }
    }
    return activeAccount;
  }

  /// Switches to the next available account when the current one runs out of
  /// quota or hits a rate limit. Respects [rotationMode] (`random` picks
  /// randomly among healthy accounts; `roundRobin` picks next in order;
  /// `onQuotaExhausted` prefers the highest remaining quota). Returns the new
  /// active account, or `null` if no candidate is available.
  CodeBuddyAccount? rotateToNextAvailableAccount({
    String? exhaustedAccountId,
    Set<String> excludeIds = const {},
    math.Random? random,
    DateTime? now,
  }) {
    if (_accounts.length < 2) return null;
    final current = activeAccount;
    final skipId = exhaustedAccountId ?? current?.id;
    final excluded = {
      ...excludeIds,
      ?skipId,
    };
    final candidates = _eligibleCandidates(
      excludeIds: excluded,
      preferredVariant: current?.variant,
      now: now,
    );
    if (candidates.isEmpty) return null;

    late final CodeBuddyAccount next;
    if (_rotationMode == CodeBuddyRotationMode.random) {
      final rng = random ?? _random;
      next = candidates[rng.nextInt(candidates.length)];
    } else if (_rotationMode == CodeBuddyRotationMode.roundRobin) {
      final anchorIndex = skipId == null
          ? -1
          : _accounts.indexWhere((a) => a.id == skipId);
      final candidateIds = {for (final c in candidates) c.id};
      CodeBuddyAccount? chosen;
      if (anchorIndex >= 0) {
        for (var offset = 1; offset <= _accounts.length; offset++) {
          final acc = _accounts[(anchorIndex + offset) % _accounts.length];
          if (candidateIds.contains(acc.id)) {
            chosen = acc;
            break;
          }
        }
      }
      next = chosen ?? candidates.first;
    } else {
      final withQuota = [
        for (final acc in candidates)
          if (acc.quota != null &&
              acc.quota!.error == null &&
              acc.quota!.effectiveRemaining > 0)
            acc,
      ];
      if (withQuota.isNotEmpty) {
        withQuota.sort((a, b) {
          final byRemain = b.quota!.effectiveRemaining.compareTo(
            a.quota!.effectiveRemaining,
          );
          if (byRemain != 0) return byRemain;
          return (a.lastSwitchedAt ?? 0).compareTo(b.lastSwitchedAt ?? 0);
        });
        next = withQuota.first;
      } else {
        next = candidates.firstWhere(
          (acc) => acc.quota == null,
          orElse: () => candidates.first,
        );
      }
    }

    setActive(next.id);
    return activeAccount;
  }

  void setActive(String id) {
    if (!_accounts.any((a) => a.id == id)) return;
    _activeId = id;
    final idx = _accounts.indexWhere((a) => a.id == id);
    if (idx >= 0) {
      _accounts[idx] = _accounts[idx].copyWith(
        lastSwitchedAt: DateTime.now().millisecondsSinceEpoch,
      );
    }
    _save();
    notifyListeners();
  }

  void updateMeta(String id, {String? note, List<String>? tags}) {
    final idx = _accounts.indexWhere((a) => a.id == id);
    if (idx < 0) return;
    final trimmed = note?.trim();
    _accounts[idx] = _accounts[idx].copyWith(
      note: trimmed,
      clearNote: trimmed == null || trimmed.isEmpty,
      tags: tags,
    );
    _save();
    notifyListeners();
  }

  void updateProxy(String id, String? proxy) {
    final idx = _accounts.indexWhere((a) => a.id == id);
    if (idx < 0) return;
    final trimmed = proxy?.trim();
    _accounts[idx] = _accounts[idx].copyWith(
      proxy: trimmed,
      clearProxy: trimmed == null || trimmed.isEmpty,
    );
    _save();
    notifyListeners();
  }

  void setIpv6Prefix(String? prefix) {
    final trimmed = prefix?.trim();
    final next = (trimmed == null || trimmed.isEmpty) ? null : trimmed;
    if (_ipv6Prefix == next) return;
    _ipv6Prefix = next;
    _save();
    notifyListeners();
  }

  void updateIpv6(String id, String? ipv6) {
    final idx = _accounts.indexWhere((a) => a.id == id);
    if (idx < 0) return;
    final trimmed = ipv6?.trim();
    _accounts[idx] = _accounts[idx].copyWith(
      ipv6: trimmed,
      clearIpv6: trimmed == null || trimmed.isEmpty,
    );
    _cleanupUnusedIpv6Proxies();
    _save();
    notifyListeners();
  }

  /// Assigns a random IPv6 address from [ipv6Prefix] to account [id],
  /// avoiding addresses already assigned to other accounts when possible.
  String? assignRandomIpv6(String id) {
    final spec = _ipv6Prefix;
    if (spec == null || spec.isEmpty) return null;
    final idx = _accounts.indexWhere((a) => a.id == id);
    if (idx < 0) return null;
    final avoid = <String>{
      for (final acc in _accounts)
        if (acc.id != id && acc.ipv6 != null && acc.ipv6!.isNotEmpty)
          acc.ipv6!,
    };
    final picked = ipv6_proxy.pickRandomIpv6FromSpec(
      spec,
      avoid: avoid,
      random: _random,
    );
    if (picked == null) return null;
    _accounts[idx] = _accounts[idx].copyWith(ipv6: picked);
    _cleanupUnusedIpv6Proxies();
    _save();
    notifyListeners();
    return picked;
  }

  /// Assigns a unique random IPv6 address from [ipv6Prefix] to every account.
  int assignRandomIpv6ToAll() {
    final spec = _ipv6Prefix;
    if (spec == null || spec.isEmpty) return 0;
    final used = <String>{};
    var count = 0;
    for (var i = 0; i < _accounts.length; i++) {
      final picked = ipv6_proxy.pickRandomIpv6FromSpec(
        spec,
        avoid: used,
        random: _random,
      );
      if (picked == null) continue;
      used.add(picked);
      _accounts[i] = _accounts[i].copyWith(ipv6: picked);
      count++;
    }
    if (count > 0) {
      _cleanupUnusedIpv6Proxies();
      _save();
      notifyListeners();
    }
    return count;
  }

  /// Automatically discovers the machine's global unicast IPv6 addresses
  /// (and primary `/64` prefix) and assigns them across accounts without
  /// manual subnet entry. When [autoExpand] is true and fewer IPv6 addresses
  /// exist than accounts, temporarily adds the missing aliases to the OS
  /// interface (mirroring SteamRegisterWails' `outlook_ipv6_pool.go`).
  Future<({int assigned, int available, String? prefix64, String? error})>
  autoAssignLocalIpv6({bool autoExpand = true}) async {
    var status = await ipv6_proxy.discoverLocalIpv6Status();
    if (!status.hasIpv6) {
      return (
        assigned: 0,
        available: 0,
        prefix64: null,
        error: '当前设备未检测到可用的公网 IPv6 地址',
      );
    }
    _ipv6Prefix = status.prefix64;
    final needed = _accounts.length;
    String? expandError;
    if (autoExpand && status.canExpand && status.addresses.length < needed) {
      final deficit = needed - status.addresses.length;
      final res = await ipv6_proxy.expandLocalIpv6(deficit);
      status = res.status;
      expandError = res.error;
    }
    if (status.addresses.isEmpty) {
      return (
        assigned: 0,
        available: 0,
        prefix64: status.prefix64,
        error: expandError ?? '未获取到可用公网 IPv6 地址',
      );
    }
    final shuffled = List<String>.from(status.addresses)..shuffle(_random);
    for (var i = 0; i < _accounts.length; i++) {
      _accounts[i] = _accounts[i].copyWith(ipv6: shuffled[i % shuffled.length]);
    }
    _cleanupUnusedIpv6Proxies();
    _save();
    notifyListeners();
    return (
      assigned: _accounts.length,
      available: status.addresses.length,
      prefix64: status.prefix64,
      error: expandError,
    );
  }

  /// Clears all account IPv6 bindings and the saved prefix, shutting down
  /// all local IPv6 CONNECT relay sockets.
  void clearAllIpv6() {
    _ipv6Prefix = null;
    for (var i = 0; i < _accounts.length; i++) {
      if (_accounts[i].ipv6 != null) {
        _accounts[i] = _accounts[i].copyWith(clearIpv6: true);
      }
    }
    unawaited(ipv6_proxy.closeAllIpv6Proxies());
    _save();
    notifyListeners();
  }

  /// Removes temporary IPv6 aliases previously added by [autoAssignLocalIpv6]
  /// and clears all per-account IPv6 bindings so requests go direct again.
  Future<({int removed, String? error})> cleanupLocalIpv6Aliases() async {
    clearAllIpv6();
    final res = await ipv6_proxy.cleanupExpandedIpv6();
    return (removed: res.removed, error: res.error);
  }

  void _cleanupUnusedIpv6Proxies() {
    final keep = <String>{
      for (final acc in _accounts)
        if (acc.ipv6 != null && acc.ipv6!.isNotEmpty) acc.ipv6!,
    };
    unawaited(ipv6_proxy.closeUnusedIpv6Proxies(keep));
  }

  void updateQuota(String id, CodeBuddyQuotaSnapshot quota) {
    final idx = _accounts.indexWhere((a) => a.id == id);
    if (idx < 0) return;
    _accounts[idx] = _accounts[idx].copyWith(quota: quota);
    if (quota.error == null && quota.effectiveRemaining > 0) {
      _rateLimitCooldowns.remove(id);
    }
    final shouldRotate =
        autoRotateOnQuotaExhausted &&
        activeAccount?.id == id &&
        quota.error == null &&
        quota.effectiveTotal > 0 &&
        quota.effectiveRemaining <= 0;
    if (shouldRotate &&
        rotateToNextAvailableAccount(exhaustedAccountId: id) != null) {
      return;
    }
    _save();
    notifyListeners();
  }

  void upsertAccount(CodeBuddyAccount account, {bool activate = false}) {
    final idx = _findIndex(account);
    final nowMs = DateTime.now().millisecondsSinceEpoch;
    if (idx >= 0) {
      final existing = _accounts[idx];
      _accounts[idx] = account.copyWith(
        id: existing.id,
        note: account.note ?? existing.note,
        tags: account.tags.isNotEmpty ? account.tags : existing.tags,
        proxy: account.proxy ?? existing.proxy,
        ipv6: account.ipv6 ?? existing.ipv6,
        quota: account.quota ?? existing.quota,
        lastCheckinDate: account.lastCheckinDate ?? existing.lastCheckinDate,
        lastCheckinMessage:
            account.lastCheckinMessage ?? existing.lastCheckinMessage,
        lastSwitchedAt: activate ? nowMs : existing.lastSwitchedAt,
      );
      if (activate) _activeId = existing.id;
    } else {
      final toAdd = activate ? account.copyWith(lastSwitchedAt: nowMs) : account;
      _accounts.add(toAdd);
      if (activate || _activeId == null) _activeId = toAdd.id;
    }
    _save();
    notifyListeners();
  }

  void remove(String id) {
    _accounts.removeWhere((a) => a.id == id);
    if (_activeId == id) {
      _activeId = _accounts.firstOrNull?.id;
    }
    _save();
    notifyListeners();
  }

  void removeMany(Iterable<String> ids) {
    final set = ids.toSet();
    _accounts.removeWhere((a) => set.contains(a.id));
    if (_activeId != null && set.contains(_activeId)) {
      _activeId = _accounts.firstOrNull?.id;
    }
    _save();
    notifyListeners();
  }

  /// Imports a `workbuddy-switch` compatible JSON array of account objects.
  CodeBuddyImportResult importJson(String text) {
    if (text.trim().isEmpty) {
      throw const FormatException('JSON 内容为空');
    }
    final decoded = jsonDecode(text);
    final List<Object?> items;
    if (decoded is List) {
      items = decoded;
    } else if (decoded is Map) {
      if (decoded['accounts'] is List) {
        items = decoded['accounts'] as List;
      } else {
        items = [decoded];
      }
    } else {
      throw const FormatException('JSON 内容应为账号数组（或单个账号对象）');
    }

    var imported = 0;
    var skipped = 0;
    var overwritten = 0;

    for (final raw in items) {
      if (raw is! Map) {
        skipped++;
        continue;
      }
      final parsed = CodeBuddyAccount.tryFromJson(raw.cast<String, Object?>());
      if (parsed == null) {
        skipped++;
        continue;
      }
      final idx = _findIndex(parsed);
      if (idx >= 0) {
        final existing = _accounts[idx];
        _accounts[idx] = parsed.copyWith(
          id: existing.id,
          note: parsed.note ?? existing.note,
          tags: parsed.tags.isNotEmpty ? parsed.tags : existing.tags,
          proxy: parsed.proxy ?? existing.proxy,
          quota: parsed.quota ?? existing.quota,
          lastCheckinDate: parsed.lastCheckinDate ?? existing.lastCheckinDate,
          lastCheckinMessage:
              parsed.lastCheckinMessage ?? existing.lastCheckinMessage,
        );
        overwritten++;
      } else {
        _accounts.add(parsed);
      }
      imported++;
    }

    if (_activeId == null && _accounts.isNotEmpty) {
      _activeId = _accounts.first.id;
    }
    if (imported > 0) {
      _save();
      notifyListeners();
    }
    return CodeBuddyImportResult(
      imported: imported,
      skipped: skipped,
      overwritten: overwritten,
    );
  }

  String exportJson({Set<String>? ids}) {
    final targets = ids == null
        ? _accounts
        : [
            for (final acc in _accounts)
              if (ids.contains(acc.id)) acc,
          ];
    return const JsonEncoder.withIndent(
      '  ',
    ).convert([for (final acc in targets) acc.toJson()]);
  }

  int _findIndex(CodeBuddyAccount account) {
    if (account.uid case final uid?) {
      final byUid = _accounts.indexWhere((a) => a.uid == uid);
      if (byUid >= 0) return byUid;
    }
    return _accounts.indexWhere((a) => a.id == account.id);
  }

  void _load() {
    final raw = storage.readCodeBuddyAccountsRaw();
    if (raw == null || raw.trim().isEmpty) return;
    try {
      final decoded = jsonDecode(raw);
      if (decoded is! Map) return;
      _enabled = decoded['enabled'] is bool ? decoded['enabled'] as bool : true;
      _activeId = decoded['activeId'] as String?;
      _globalProxy = decoded['globalProxy'] as String?;
      _ipv6Prefix = decoded['ipv6Prefix'] as String?;
      _autoCheckinEnabled = decoded['autoCheckinEnabled'] is bool
          ? decoded['autoCheckinEnabled'] as bool
          : false;
      if (decoded['autoCheckinHour'] is num) {
        _autoCheckinHour = (decoded['autoCheckinHour'] as num).toInt().clamp(
          0,
          23,
        );
      }
      if (decoded['autoCheckinMinute'] is num) {
        _autoCheckinMinute = (decoded['autoCheckinMinute'] as num)
            .toInt()
            .clamp(0, 59);
      }
      _lastAutoCheckinDate = decoded['lastAutoCheckinDate'] as String?;
      _rotationMode = CodeBuddyRotationMode.parse(
        decoded['rotationMode'],
        legacyAutoRotate: decoded['autoRotateOnQuotaExhausted'] == true,
      );
      if (decoded['models'] case final List rawModels) {
        _models = [
          for (final item in rawModels)
            if (item is Map)
              CodeBuddyModelEntry.fromJson(item.cast<String, Object?>()),
        ];
      }
      final list = decoded['accounts'];
      if (list is List) {
        for (final item in list) {
          if (item is Map) {
            final acc = CodeBuddyAccount.tryFromJson(
              item.cast<String, Object?>(),
            );
            if (acc != null) _accounts.add(acc);
          }
        }
      }
      if (_activeId != null && !_accounts.any((a) => a.id == _activeId)) {
        _activeId = _accounts.firstOrNull?.id;
      }
    } on Object {
      // Ignore corrupt local file.
    }
  }

  void _save() {
    if (!_persist) return;
    final payload = jsonEncode({
      'enabled': _enabled,
      'activeId': _activeId,
      if (_globalProxy != null) 'globalProxy': _globalProxy,
      if (_ipv6Prefix != null) 'ipv6Prefix': _ipv6Prefix,
      if (_autoCheckinEnabled) 'autoCheckinEnabled': true,
      'autoCheckinHour': _autoCheckinHour,
      'autoCheckinMinute': _autoCheckinMinute,
      if (_lastAutoCheckinDate != null)
        'lastAutoCheckinDate': _lastAutoCheckinDate,
      if (_rotationMode != CodeBuddyRotationMode.off) ...{
        'rotationMode': _rotationMode.id,
        'autoRotateOnQuotaExhausted': true,
      },
      'models': [for (final m in _models) m.toJson()],
      'accounts': [for (final acc in _accounts) acc.toJson()],
    });
    storage.writeCodeBuddyAccountsRaw(payload);
  }
}
