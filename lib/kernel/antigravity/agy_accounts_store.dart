import 'dart:convert';
import 'dart:io';

import 'package:path/path.dart' as p;

/// A single quota window tile shown in the 2x2 grid of an account card
/// (e.g. `Gemini · 5h`, `Gemini · Weekly`, `Claude · 5h`, `Claude · Weekly`).
class AgyQuotaTile {
  const AgyQuotaTile({
    required this.label,
    required this.percentage,
    this.resetsAt,
  });

  factory AgyQuotaTile.fromJson(Map<String, Object?> json) => AgyQuotaTile(
    label: '${json['label'] ?? ''}',
    percentage: (json['percentage'] as num?)?.toInt() ?? 0,
    resetsAt: json['resetsAt'] is String
        ? DateTime.tryParse(json['resetsAt'] as String)
        : null,
  );

  final String label;
  final int percentage;
  final DateTime? resetsAt;

  Map<String, Object?> toJson() => {
    'label': label,
    'percentage': percentage,
    if (resetsAt != null) 'resetsAt': resetsAt!.toUtc().toIso8601String(),
  };
}

/// A saved Antigravity CLI account slot, stored under
/// `<antigravity-root>/accounts/<id>/` with its own isolated `--gemini-dir`
/// and file-based OAuth token storage (`AGY_CLI_FORCE_FILE_TOKEN_STORAGE=1`).
class AgyAccountSlot {
  const AgyAccountSlot({
    required this.id,
    required this.label,
    this.email,
    this.note,
    this.tags = const [],
    this.plan,
    this.proxy,
    this.refreshToken,
    this.accessToken,
    this.projectId,
    this.quotas = const [],
    this.quotaUpdatedAt,
    this.lastSwitchedAt,
    required this.createdAt,
  });

  factory AgyAccountSlot.fromJson(Map<String, Object?> json) => AgyAccountSlot(
    id: '${json['id'] ?? ''}',
    label: '${json['label'] ?? ''}',
    email: json['email'] is String ? json['email'] as String : null,
    note: json['note'] is String ? json['note'] as String : null,
    tags: [
      for (final t in json['tags'] is List ? json['tags'] as List : const [])
        if (t is String && t.trim().isNotEmpty) t.trim(),
    ],
    plan: json['plan'] is String ? json['plan'] as String : null,
    proxy: json['proxy'] is String ? json['proxy'] as String : null,
    refreshToken: json['refreshToken'] is String
        ? json['refreshToken'] as String
        : null,
    accessToken: json['accessToken'] is String
        ? json['accessToken'] as String
        : null,
    projectId: json['projectId'] is String ? json['projectId'] as String : null,
    quotas: [
      for (final q in json['quotas'] is List ? json['quotas'] as List : const [])
        if (q is Map) AgyQuotaTile.fromJson(q.cast<String, Object?>()),
    ],
    quotaUpdatedAt: json['quotaUpdatedAt'] is String
        ? DateTime.tryParse(json['quotaUpdatedAt'] as String)
        : null,
    lastSwitchedAt: json['lastSwitchedAt'] is String
        ? DateTime.tryParse(json['lastSwitchedAt'] as String)
        : null,
    createdAt:
        DateTime.tryParse('${json['createdAt'] ?? ''}') ??
        DateTime.fromMillisecondsSinceEpoch(0),
  );

  final String id;
  final String label;
  final String? email;
  final String? note;
  final List<String> tags;
  final String? plan;
  final String? proxy;
  final String? refreshToken;
  final String? accessToken;
  final String? projectId;
  final List<AgyQuotaTile> quotas;
  final DateTime? quotaUpdatedAt;
  final DateTime? lastSwitchedAt;
  final DateTime createdAt;

  String get displayName {
    if (email != null && email!.trim().isNotEmpty) return email!.trim();
    if (label.trim().isNotEmpty) return label.trim();
    return id;
  }

  /// Composite quota score (0-100) for sorting ("按综合配额").
  double get averageQuota {
    if (quotas.isEmpty) return -1;
    var sum = 0;
    for (final q in quotas) {
      sum += q.percentage;
    }
    return sum / quotas.length;
  }

  AgyAccountSlot copyWith({
    String? label,
    String? email,
    String? Function()? note,
    List<String>? tags,
    String? Function()? plan,
    String? Function()? proxy,
    String? refreshToken,
    String? accessToken,
    String? projectId,
    List<AgyQuotaTile>? quotas,
    DateTime? quotaUpdatedAt,
    DateTime? lastSwitchedAt,
  }) => AgyAccountSlot(
    id: id,
    label: label ?? this.label,
    email: email ?? this.email,
    note: note != null ? note() : this.note,
    tags: tags ?? this.tags,
    plan: plan != null ? plan() : this.plan,
    proxy: proxy != null ? proxy() : this.proxy,
    refreshToken: refreshToken ?? this.refreshToken,
    accessToken: accessToken ?? this.accessToken,
    projectId: projectId ?? this.projectId,
    quotas: quotas ?? this.quotas,
    quotaUpdatedAt: quotaUpdatedAt ?? this.quotaUpdatedAt,
    lastSwitchedAt: lastSwitchedAt ?? this.lastSwitchedAt,
    createdAt: createdAt,
  );

  Map<String, Object?> toJson() => {
    'id': id,
    'label': label,
    if (email != null) 'email': email,
    if (note != null && note!.isNotEmpty) 'note': note,
    if (tags.isNotEmpty) 'tags': tags,
    if (plan != null && plan!.isNotEmpty) 'plan': plan,
    if (proxy != null && proxy!.isNotEmpty) 'proxy': proxy,
    if (refreshToken != null) 'refreshToken': refreshToken,
    if (accessToken != null) 'accessToken': accessToken,
    if (projectId != null) 'projectId': projectId,
    if (quotas.isNotEmpty) 'quotas': [for (final q in quotas) q.toJson()],
    if (quotaUpdatedAt != null)
      'quotaUpdatedAt': quotaUpdatedAt!.toUtc().toIso8601String(),
    if (lastSwitchedAt != null)
      'lastSwitchedAt': lastSwitchedAt!.toUtc().toIso8601String(),
    'createdAt': createdAt.toUtc().toIso8601String(),
  };

  /// Export format compatible with `cockpit-tools` `OldToolAccount` / `TokenData`.
  Map<String, Object?> toCockpitExportJson() => {
    'email': email ?? label,
    'name': label,
    if (note != null && note!.isNotEmpty) 'note': note,
    if (tags.isNotEmpty) 'tags': tags,
    'token': {
      'access_token': accessToken ?? '',
      'refresh_token': refreshToken ?? '',
      'expires_in': 3600,
      'expiry_timestamp': 0,
      'token_type': 'Bearer',
      if (email != null) 'email': email,
      if (projectId != null) 'project_id': projectId,
    },
  };
}

/// Parsed account entry from a JSON import (supports `cockpit-tools`
/// `OldToolAccount`, `ExtensionCredentialsFile`, flat token objects, or lists).
class AgyImportedAccount {
  const AgyImportedAccount({
    required this.label,
    this.email,
    this.note,
    this.tags = const [],
    this.refreshToken,
    this.accessToken,
    this.projectId,
    this.rawToken,
  });

  final String label;
  final String? email;
  final String? note;
  final List<String> tags;
  final String? refreshToken;
  final String? accessToken;
  final String? projectId;
  final Map<String, Object?>? rawToken;
}

/// Manages multiple isolated Antigravity CLI account slots under [root].
class AgyAccountStore {
  AgyAccountStore(this.root);

  final String root;

  String get _accountsDir => p.join(root, 'accounts');
  String get _indexPath => p.join(_accountsDir, 'index.json');

  /// Whether an account index file has already been initialized on disk.
  bool get hasIndex => File(_indexPath).existsSync();

  List<AgyAccountSlot> _slots = [];
  String? _activeId;
  int _autoRefreshMinutes = 0;
  bool _loaded = false;

  void _ensureLoaded() {
    if (_loaded) return;
    _loaded = true;
    final file = File(_indexPath);
    if (!file.existsSync()) return;
    try {
      final decoded = jsonDecode(file.readAsStringSync());
      if (decoded is! Map) return;
      final active = decoded['activeId'];
      _activeId = active is String && active.isNotEmpty ? active : null;
      final refresh = (decoded['autoRefreshMinutes'] as num?)?.toInt() ?? 0;
      _autoRefreshMinutes = refresh < 0 ? 0 : refresh;
      final raw = decoded['accounts'];
      if (raw is List) {
        _slots = [
          for (final entry in raw)
            if (entry is Map)
              AgyAccountSlot.fromJson(entry.cast<String, Object?>()),
        ];
      }
      if (_activeId != null && !_slots.any((s) => s.id == _activeId)) {
        _activeId = _slots.firstOrNull?.id;
      }
    } on Object {
      _slots = [];
      _activeId = null;
      _autoRefreshMinutes = 0;
    }
  }

  void _save() {
    Directory(_accountsDir).createSync(recursive: true);
    File(_indexPath).writeAsStringSync(
      const JsonEncoder.withIndent('  ').convert({
        'activeId': _activeId,
        'autoRefreshMinutes': _autoRefreshMinutes,
        'accounts': [for (final slot in _slots) slot.toJson()],
      }),
    );
  }

  /// Auto-refresh interval in minutes (0 = disabled).
  int get autoRefreshMinutes {
    _ensureLoaded();
    return _autoRefreshMinutes;
  }

  set autoRefreshMinutes(int minutes) {
    _ensureLoaded();
    final clamped = minutes < 0 ? 0 : minutes;
    if (_autoRefreshMinutes == clamped) return;
    _autoRefreshMinutes = clamped;
    _save();
  }

  List<AgyAccountSlot> get accounts {
    _ensureLoaded();
    return List.unmodifiable(_slots);
  }

  String? get activeId {
    _ensureLoaded();
    return _activeId;
  }

  AgyAccountSlot? get activeAccount {
    _ensureLoaded();
    final id = _activeId;
    if (id == null) return null;
    for (final slot in _slots) {
      if (slot.id == id) return slot;
    }
    return null;
  }

  AgyAccountSlot? byId(String id) {
    _ensureLoaded();
    for (final slot in _slots) {
      if (slot.id == id) return slot;
    }
    return null;
  }

  /// Isolated `--gemini-dir` for [accountId], or the legacy `<root>/home`
  /// when no multi-account slot is active yet.
  String homeFor(String? accountId) {
    if (accountId == null || accountId.isEmpty || accountId == 'default') {
      return p.join(root, 'home');
    }
    return p.join(_accountsDir, accountId);
  }

  /// Active `--gemini-dir` for `agy`.
  String get activeHome {
    _ensureLoaded();
    return homeFor(_activeId);
  }

  /// Ensures a legacy signed-in `<root>/home` is represented as the `default`
  /// slot when the user starts managing multiple accounts.
  AgyAccountSlot ensureDefaultSlot({String label = '默认账号'}) {
    _ensureLoaded();
    for (final slot in _slots) {
      if (slot.id == 'default') return slot;
    }
    final slot = AgyAccountSlot(
      id: 'default',
      label: label,
      createdAt: DateTime.now(),
      lastSwitchedAt: DateTime.now(),
    );
    _slots.insert(0, slot);
    _activeId ??= slot.id;
    _save();
    return slot;
  }

  /// Creates a new isolated account slot and switches to it.
  AgyAccountSlot createSlot({
    required String label,
    String? email,
    String? note,
    List<String> tags = const [],
    String? proxy,
    String? refreshToken,
    String? accessToken,
    String? projectId,
    bool activate = true,
  }) {
    _ensureLoaded();
    final id = 'acc_${DateTime.now().microsecondsSinceEpoch}';
    final now = DateTime.now();
    final slot = AgyAccountSlot(
      id: id,
      label: label.trim().isEmpty
          ? (email ?? '账号 ${_slots.length + 1}')
          : label.trim(),
      email: email?.trim().isEmpty == true ? null : email?.trim(),
      note: note?.trim().isEmpty == true ? null : note?.trim(),
      tags: tags,
      proxy: proxy?.trim().isEmpty == true ? null : proxy?.trim(),
      refreshToken: refreshToken,
      accessToken: accessToken,
      projectId: projectId,
      lastSwitchedAt: activate ? now : null,
      createdAt: now,
    );
    Directory(homeFor(id)).createSync(recursive: true);
    _slots.add(slot);
    if (activate || _activeId == null) {
      _activeId = id;
    }
    _save();
    return slot;
  }

  /// Switches the active account to [id] and records `lastSwitchedAt`.
  bool select(String id) {
    _ensureLoaded();
    if (!_slots.any((s) => s.id == id)) return false;
    _activeId = id;
    final now = DateTime.now();
    _slots = [
      for (final slot in _slots)
        if (slot.id == id) slot.copyWith(lastSwitchedAt: now) else slot,
    ];
    _save();
    return true;
  }

  /// Updates an existing account slot in place.
  void updateSlot(
    String id,
    AgyAccountSlot Function(AgyAccountSlot current) transform,
  ) {
    _ensureLoaded();
    var changed = false;
    _slots = [
      for (final slot in _slots)
        if (slot.id == id)
          () {
            changed = true;
            return transform(slot);
          }()
        else
          slot,
    ];
    if (changed) _save();
  }

  /// Removes account [id] and deletes its isolated directory (preserving
  /// legacy `<root>/home` if `id == 'default'`).
  void remove(String id) {
    _ensureLoaded();
    _slots.removeWhere((s) => s.id == id);
    if (_activeId == id) {
      _activeId = _slots.firstOrNull?.id;
    }
    if (id != 'default') {
      final dir = Directory(homeFor(id));
      if (dir.existsSync()) {
        try {
          dir.deleteSync(recursive: true);
        } on Object {
          // Best-effort cleanup.
        }
      }
    }
    _save();
  }

  /// Imports accounts from a JSON string (compatible with `cockpit-tools`
  /// exports, extension credentials, flat `{email, refresh_token}`, or arrays).
  int importJson(String raw) {
    _ensureLoaded();
    final parsed = parseImportJson(raw);
    if (parsed.isEmpty) {
      throw const FormatException('未识别到有效的账号数据（需包含 email 或 refresh_token）');
    }
    var count = 0;
    for (final entry in parsed) {
      final existing = _findMatch(entry);
      final AgyAccountSlot target;
      if (existing != null) {
        final updated = existing.copyWith(
          label: entry.label.isNotEmpty ? entry.label : existing.label,
          email: entry.email ?? existing.email,
          note: entry.note != null ? () => entry.note : null,
          tags: entry.tags.isNotEmpty ? entry.tags : existing.tags,
          refreshToken: entry.refreshToken ?? existing.refreshToken,
          accessToken: entry.accessToken ?? existing.accessToken,
          projectId: entry.projectId ?? existing.projectId,
        );
        _slots = [
          for (final s in _slots)
            if (s.id == existing.id) updated else s,
        ];
        target = updated;
      } else {
        target = createSlot(
          label: entry.label,
          email: entry.email,
          note: entry.note,
          tags: entry.tags,
          refreshToken: entry.refreshToken,
          accessToken: entry.accessToken,
          projectId: entry.projectId,
          activate: _activeId == null,
        );
      }
      _writeImportedCredentials(target, entry);
      count++;
    }
    _save();
    return count;
  }

  /// Exports all (or [ids]-selected) saved accounts in `cockpit-tools`-compatible JSON.
  String exportJson({Set<String>? ids}) {
    _ensureLoaded();
    final list = ids == null
        ? _slots
        : [for (final s in _slots) if (ids.contains(s.id)) s];
    return const JsonEncoder.withIndent('  ').convert([
      for (final slot in list) slot.toCockpitExportJson(),
    ]);
  }

  AgyAccountSlot? _findMatch(AgyImportedAccount entry) {
    for (final slot in _slots) {
      if (entry.refreshToken != null &&
          entry.refreshToken!.isNotEmpty &&
          slot.refreshToken == entry.refreshToken) {
        return slot;
      }
      if (entry.email != null &&
          entry.email!.isNotEmpty &&
          slot.email != null &&
          slot.email!.toLowerCase() == entry.email!.toLowerCase()) {
        return slot;
      }
    }
    return null;
  }

  /// Path to the exact file `agy` reads when `AGY_CLI_FORCE_FILE_TOKEN_STORAGE=1`
  /// is set alongside `--gemini-dir <home>`:
  /// `<home>/antigravity-cli/antigravity-oauth-token`.
  String agyTokenFileFor(String? accountId) =>
      p.join(homeFor(accountId), 'antigravity-cli', 'antigravity-oauth-token');

  /// Writes `<home>/antigravity-cli/antigravity-oauth-token` in the exact
  /// format `agy` CLI (`composite_token_storage.go`) expects so imported
  /// Cockpit Tools tokens work seamlessly without re-signing in.
  void writeAgyTokenFile(
    String accountId, {
    required String refreshToken,
    String? accessToken,
    DateTime? expiry,
  }) {
    if (refreshToken.trim().isEmpty && (accessToken?.trim().isEmpty ?? true)) {
      return;
    }
    final file = File(agyTokenFileFor(accountId));
    file.parent.createSync(recursive: true);
    // If accessToken is missing/stale, set expiry in the past so `agy`
    // immediately refreshes using refresh_token on first use.
    final resolvedExpiry = (accessToken != null && accessToken.trim().isNotEmpty)
        ? (expiry ?? DateTime.now().toUtc().add(const Duration(minutes: 50)))
        : DateTime.fromMillisecondsSinceEpoch(0, isUtc: true);
    final payload = <String, Object?>{
      'token': {
        'access_token': accessToken?.trim() ?? '',
        'token_type': 'Bearer',
        'refresh_token': refreshToken.trim(),
        'expiry': resolvedExpiry.toUtc().toIso8601String(),
      },
      'auth_method': 'consumer',
    };
    file.writeAsStringSync(jsonEncode(payload));
    if (!Platform.isWindows) {
      try {
        Process.runSync('chmod', ['600', file.path]);
      } on Object {
        // Best-effort permissions.
      }
    }
  }

  /// Ensures [accountId]'s `antigravity-oauth-token` exists on disk when the
  /// slot has a stored refresh/access token (migrates slots imported earlier).
  void ensureAgyTokenFile(String? accountId, {DateTime? expiry}) {
    if (accountId == null) return;
    final slot = byId(accountId);
    if (slot == null) return;
    final refresh = slot.refreshToken?.trim() ?? '';
    final access = slot.accessToken?.trim() ?? '';
    if (refresh.isEmpty && access.isEmpty) return;
    final file = File(agyTokenFileFor(accountId));
    if (expiry != null || !file.existsSync()) {
      writeAgyTokenFile(
        accountId,
        refreshToken: refresh,
        accessToken: access,
        expiry: expiry,
      );
    }
  }

  /// Reads `<home>/antigravity-cli/antigravity-oauth-token` written by `agy`
  /// after a browser/manual login and syncs its `refresh_token` / `access_token`
  /// back into `index.json` so quota refresh and Cockpit Tools JSON export work
  /// identically for CLI-logged-in accounts too.
  void syncFromAgyTokenFile(String? accountId) {
    final targetId = accountId ?? _activeId;
    if (targetId == null) return;
    final file = File(agyTokenFileFor(targetId));
    if (!file.existsSync()) return;
    try {
      final decoded = jsonDecode(file.readAsStringSync());
      if (decoded is! Map) return;
      final tokenObj = decoded['token'] is Map
          ? (decoded['token'] as Map).cast<String, Object?>()
          : decoded.cast<String, Object?>();
      final refresh = tokenObj['refresh_token'] is String
          ? (tokenObj['refresh_token'] as String).trim()
          : '';
      final access = tokenObj['access_token'] is String
          ? (tokenObj['access_token'] as String).trim()
          : '';
      if (refresh.isEmpty && access.isEmpty) return;
      updateSlot(
        targetId,
        (current) => current.copyWith(
          refreshToken: refresh.isNotEmpty ? refresh : current.refreshToken,
          accessToken: access.isNotEmpty ? access : current.accessToken,
        ),
      );
    } on Object {
      // Best-effort sync.
    }
  }

  void _writeImportedCredentials(
    AgyAccountSlot slot,
    AgyImportedAccount entry,
  ) {
    final refresh = entry.refreshToken?.trim() ?? '';
    final access = entry.accessToken?.trim() ?? '';
    if (refresh.isEmpty && access.isEmpty) return;
    DateTime? expiry;
    if (entry.rawToken?['expiry_timestamp'] case final num exp when exp > 0) {
      expiry = DateTime.fromMillisecondsSinceEpoch(
        exp.toInt() * 1000,
        isUtc: true,
      );
    }
    writeAgyTokenFile(
      slot.id,
      refreshToken: refresh,
      accessToken: access,
      expiry: expiry,
    );
  }

  static List<AgyImportedAccount> parseImportJson(String raw) {
    final trimmed = raw.trim();
    if (trimmed.isEmpty) return const [];
    final dynamic decoded = jsonDecode(trimmed);
    final results = <AgyImportedAccount>[];

    void addFromMap(Map<Object?, Object?> map, {String? fallbackEmail}) {
      final tokenObj = map['token'] is Map
          ? (map['token'] as Map).cast<String, Object?>()
          : null;
      String? str(Map<Object?, Object?>? m, List<String> keys) {
        if (m == null) return null;
        for (final k in keys) {
          final v = m[k];
          if (v is String && v.trim().isNotEmpty) return v.trim();
        }
        return null;
      }

      final email =
          str(map, const ['email', 'accountEmail']) ??
          str(tokenObj, const ['email']) ??
          fallbackEmail;
      final name = str(map, const ['name', 'label', 'nickname']);
      final note = str(map, const ['note', 'remark', 'memo']);
      final tags = <String>[
        for (final t in map['tags'] is List ? map['tags'] as List : const [])
          if (t is String && t.trim().isNotEmpty) t.trim(),
      ];
      final refresh =
          str(tokenObj, const ['refresh_token', 'refreshToken']) ??
          str(map, const ['refresh_token', 'refreshToken']);
      final access =
          str(tokenObj, const ['access_token', 'accessToken']) ??
          str(map, const ['access_token', 'accessToken']);
      final projectId =
          str(tokenObj, const ['project_id', 'projectId']) ??
          str(map, const ['project_id', 'projectId']);

      if (email == null && refresh == null && access == null) return;
      results.add(
        AgyImportedAccount(
          label: name ?? email ?? '导入账号 ${results.length + 1}',
          email: email,
          note: note,
          tags: tags,
          refreshToken: refresh,
          accessToken: access,
          projectId: projectId,
          rawToken: tokenObj,
        ),
      );
    }

    if (decoded is List) {
      for (final item in decoded) {
        if (item is Map) addFromMap(item);
      }
    } else if (decoded is Map) {
      final accountsField = decoded['accounts'];
      if (accountsField is Map) {
        for (final entry in accountsField.entries) {
          if (entry.value is Map) {
            addFromMap(
              entry.value as Map,
              fallbackEmail: '${entry.key}'.contains('@')
                  ? '${entry.key}'
                  : null,
            );
          }
        }
      } else if (accountsField is List) {
        for (final item in accountsField) {
          if (item is Map) addFromMap(item);
        }
      } else {
        addFromMap(decoded);
      }
    }
    return results;
  }
}
