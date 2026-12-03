import 'dart:convert';

import 'package:bao_link/bao_link.dart';
import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../link/phone_link.dart';
import '../phone_platform.dart';
import 'link_status.dart';
import 'md/md_theme.dart';
import 'widgets.dart';

enum _AgySort { quota, switched, name }

class _QuotaTile {
  const _QuotaTile({
    required this.label,
    required this.percentage,
    this.resetsAt,
  });

  factory _QuotaTile.fromJson(Map<String, Object?> json) => _QuotaTile(
    label: '${json['label'] ?? ''}',
    percentage: (json['percentage'] as num?)?.toInt() ?? 0,
    resetsAt: json['resetsAt'] is String
        ? DateTime.tryParse(json['resetsAt'] as String)
        : null,
  );

  final String label;
  final int percentage;
  final DateTime? resetsAt;
}

class _AgyAccount {
  const _AgyAccount({
    required this.id,
    required this.label,
    this.email,
    this.note,
    this.tags = const [],
    this.plan,
    this.proxy,
    this.quotas = const [],
    this.lastSwitchedAt,
    this.createdAt,
  });

  factory _AgyAccount.fromJson(Map<String, Object?> json) => _AgyAccount(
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
    quotas: [
      for (final q
          in json['quotas'] is List ? json['quotas'] as List : const [])
        if (q is Map) _QuotaTile.fromJson(Map<String, Object?>.from(q)),
    ],
    lastSwitchedAt: json['lastSwitchedAt'] is String
        ? DateTime.tryParse(json['lastSwitchedAt'] as String)
        : null,
    createdAt: json['createdAt'] is String
        ? DateTime.tryParse(json['createdAt'] as String)
        : null,
  );

  final String id;
  final String label;
  final String? email;
  final String? note;
  final List<String> tags;
  final String? plan;
  final String? proxy;
  final List<_QuotaTile> quotas;
  final DateTime? lastSwitchedAt;
  final DateTime? createdAt;

  String get displayName {
    if (email != null && email!.trim().isNotEmpty) return email!.trim();
    if (label.trim().isNotEmpty) return label.trim();
    return id;
  }

  double get averageQuota {
    if (quotas.isEmpty) return -1;
    var sum = 0;
    for (final q in quotas) {
      sum += q.percentage;
    }
    return sum / quotas.length;
  }

  String get normalizedPlan => (plan ?? '').trim().toUpperCase();
}

class _AgyModel {
  const _AgyModel({
    required this.id,
    required this.name,
    required this.enabled,
  });

  factory _AgyModel.fromJson(Map<String, Object?> json) => _AgyModel(
    id: json['id'] as String? ?? '',
    name: json['name'] as String? ?? (json['id'] as String? ?? ''),
    enabled: json['enabled'] == true,
  );

  final String id;
  final String name;
  final bool enabled;
}

class _ProxyCheck {
  const _ProxyCheck({
    required this.hasConflict,
    required this.summary,
    required this.tunDetected,
    this.globalProxy,
    this.directIp,
    this.proxyIp,
  });

  factory _ProxyCheck.fromJson(Map<String, Object?> json) => _ProxyCheck(
    hasConflict: json['hasConflict'] == true,
    summary: '${json['summary'] ?? ''}',
    tunDetected: json['tunDetected'] == true,
    globalProxy: json['globalProxy'] is String
        ? json['globalProxy'] as String
        : null,
    directIp: json['directIp'] is String ? json['directIp'] as String : null,
    proxyIp: json['proxyIp'] is String ? json['proxyIp'] as String : null,
  );

  final bool hasConflict;
  final String summary;
  final bool tunDetected;
  final String? globalProxy;
  final String? directIp;
  final String? proxyIp;
}

/// Mobile Antigravity (ACP) multi-account management page, mirroring the
/// desktop Cockpit-Tools-style console over [LinkMethods.agy].
class AntigravityPage extends StatefulWidget {
  const AntigravityPage({super.key, required this.link});

  final PhoneLink link;

  @override
  State<AntigravityPage> createState() => _AntigravityPageState();
}

class _AntigravityPageState extends State<AntigravityPage> {
  final _searchCtrl = TextEditingController();
  bool _loading = true;
  Object? _error;

  String? _version;
  bool _enabled = false;
  bool _togglingEnabled = false;
  bool _refreshingModels = false;
  List<_AgyModel> _models = const [];
  String _globalProxy = '';
  int _autoRefreshMinutes = 0;
  String? _activeId;
  List<_AgyAccount> _accounts = const [];
  _ProxyCheck? _proxyCheck;

  bool _maskEmails = false;
  String _planFilter = 'ALL';
  _AgySort _sort = _AgySort.quota;

  bool _refreshingAll = false;
  bool _probingIp = false;
  final Set<String> _refreshingIds = {};
  String? _switchingId;

  @override
  void initState() {
    super.initState();
    _load();
  }

  @override
  void dispose() {
    _searchCtrl.dispose();
    super.dispose();
  }

  String _formatError(Object failure) {
    if (failure is LinkRemoteException) {
      if (failure.code == LinkErrors.unknown) {
        return '请先更新电脑端以支持在手机上管理 Antigravity 多账号。';
      }
      return failure.message;
    }
    return '$failure';
  }

  Future<void> _load({bool silent = false}) async {
    if (!silent) {
      setState(() {
        _loading = true;
        _error = null;
      });
    }
    try {
      final res = await widget.link.agy({'action': 'state'});
      if (!mounted) return;
      _applyState(res);
    } on Object catch (failure) {
      if (!mounted) return;
      if (silent) {
        showBToast(context, _formatError(failure), isError: true);
      } else {
        setState(() {
          _error = _formatError(failure);
          _loading = false;
        });
      }
    }
  }

  void _applyState(Map<String, Object?> res) {
    final rawAccounts = res['accounts'] is List ? res['accounts'] as List : [];
    final rawModels = res['models'] is List ? res['models'] as List : [];
    final rawCheck = res['proxyCheck'];
    setState(() {
      _version = res['version'] is String ? res['version'] as String : null;
      _enabled = res['enabled'] == true;
      _globalProxy = (res['proxy'] as String? ?? '').trim();
      _autoRefreshMinutes = (res['autoRefreshMinutes'] as num?)?.toInt() ?? 0;
      _activeId = res['activeId'] is String ? res['activeId'] as String : null;
      _accounts = [
        for (final item in rawAccounts)
          if (item is Map) _AgyAccount.fromJson(Map<String, Object?>.from(item)),
      ];
      _models = [
        for (final item in rawModels)
          if (item is Map) _AgyModel.fromJson(Map<String, Object?>.from(item)),
      ];
      _proxyCheck = rawCheck is Map
          ? _ProxyCheck.fromJson(Map<String, Object?>.from(rawCheck))
          : null;
      _loading = false;
      _error = null;
    });
  }

  Future<void> _setEnabled(bool value) async {
    if (_togglingEnabled) return;
    setState(() {
      _togglingEnabled = true;
      _enabled = value;
    });
    try {
      await widget.link.agy({'action': 'setEnabled', 'enabled': value});
    } on Object catch (failure) {
      if (mounted) {
        setState(() => _enabled = !value);
        showBToast(context, _formatError(failure), isError: true);
      }
    } finally {
      if (mounted) setState(() => _togglingEnabled = false);
    }
  }

  Future<void> _toggleModel(_AgyModel model, bool enabled) async {
    try {
      final res = await widget.link.agy({
        'action': 'toggleModel',
        'id': model.id,
        'enabled': enabled,
      });
      if (!mounted) return;
      final rawModels = res['models'] is List ? res['models'] as List : null;
      if (rawModels != null) {
        setState(() {
          _models = [
            for (final item in rawModels)
              if (item is Map)
                _AgyModel.fromJson(Map<String, Object?>.from(item)),
          ];
        });
      }
    } on Object catch (failure) {
      if (mounted) showBToast(context, _formatError(failure), isError: true);
    }
  }

  Future<void> _setAllModels(bool enabled) async {
    try {
      final res = await widget.link.agy({
        'action': 'setAllModels',
        'enabled': enabled,
      });
      if (!mounted) return;
      final rawModels = res['models'] is List ? res['models'] as List : null;
      if (rawModels != null) {
        setState(() {
          _models = [
            for (final item in rawModels)
              if (item is Map)
                _AgyModel.fromJson(Map<String, Object?>.from(item)),
          ];
        });
      }
    } on Object catch (failure) {
      if (mounted) showBToast(context, _formatError(failure), isError: true);
    }
  }

  Future<void> _refreshModels() async {
    if (_refreshingModels) return;
    setState(() => _refreshingModels = true);
    try {
      final res = await widget.link.agy({'action': 'refreshModels'});
      if (!mounted) return;
      final rawModels = res['models'] is List ? res['models'] as List : [];
      setState(() {
        _models = [
          for (final item in rawModels)
            if (item is Map)
              _AgyModel.fromJson(Map<String, Object?>.from(item)),
        ];
      });
      showBToast(context, '已刷新 ${_models.length} 个模型');
    } on Object catch (failure) {
      if (mounted) showBToast(context, _formatError(failure), isError: true);
    } finally {
      if (mounted) setState(() => _refreshingModels = false);
    }
  }

  Future<void> _probeExitIp() async {
    if (_probingIp) return;
    setState(() => _probingIp = true);
    try {
      final res = await widget.link.agy({
        'action': 'checkProxy',
        'probeExitIp': true,
      });
      if (!mounted) return;
      setState(() {
        _proxyCheck = _ProxyCheck.fromJson(res);
      });
    } on Object catch (failure) {
      if (mounted) showBToast(context, _formatError(failure), isError: true);
    } finally {
      if (mounted) setState(() => _probingIp = false);
    }
  }

  Future<void> _switchAccount(_AgyAccount account) async {
    if (_switchingId != null || account.id == _activeId) return;
    PhonePlatform.haptic('selection');
    setState(() => _switchingId = account.id);
    try {
      await widget.link.agy({'action': 'switch', 'id': account.id});
      if (!mounted) return;
      showBToast(context, '已切换到 ${_mask(account.displayName)}（新消息立即生效）');
      await _load(silent: true);
    } on Object catch (failure) {
      if (mounted) showBToast(context, _formatError(failure), isError: true);
    } finally {
      if (mounted) setState(() => _switchingId = null);
    }
  }

  Future<void> _refreshOne(_AgyAccount account) async {
    if (_refreshingIds.contains(account.id)) return;
    setState(() => _refreshingIds.add(account.id));
    try {
      await widget.link.agy({'action': 'refreshQuota', 'id': account.id});
      if (!mounted) return;
      await _load(silent: true);
    } on Object catch (failure) {
      if (mounted) showBToast(context, _formatError(failure), isError: true);
    } finally {
      if (mounted) setState(() => _refreshingIds.remove(account.id));
    }
  }

  Future<void> _refreshAll() async {
    if (_refreshingAll || _accounts.isEmpty) return;
    PhonePlatform.haptic('light');
    setState(() => _refreshingAll = true);
    var okCount = 0;
    try {
      for (final a in List<_AgyAccount>.from(_accounts)) {
        if (!mounted) return;
        setState(() => _refreshingIds.add(a.id));
        try {
          await widget.link.agy({'action': 'refreshQuota', 'id': a.id});
          okCount++;
        } on Object {
          // Continue refreshing remaining accounts.
        } finally {
          if (mounted) setState(() => _refreshingIds.remove(a.id));
        }
      }
      if (!mounted) return;
      await _load(silent: true);
      if (mounted) {
        showBToast(context, '已刷新 $okCount / ${_accounts.length} 个账号配额');
      }
    } finally {
      if (mounted) setState(() => _refreshingAll = false);
    }
  }

  Future<void> _removeAccount(_AgyAccount account) async {
    final confirmed = await showBConfirm(
      context,
      title: '删除账号？',
      body: '确定移除 ${_mask(account.displayName)} 吗？该操作会删除电脑端对应的本地登录槽位。',
      confirm: '删除',
      danger: true,
    );
    if (!confirmed || !mounted) return;
    try {
      await widget.link.agy({'action': 'remove', 'id': account.id});
      if (!mounted) return;
      showBToast(context, '已移除 ${_mask(account.displayName)}');
      await _load(silent: true);
    } on Object catch (failure) {
      if (mounted) showBToast(context, _formatError(failure), isError: true);
    }
  }

  Future<void> _exportJson() async {
    try {
      final res = await widget.link.agy({'action': 'export'});
      final raw = res['json'] as String? ?? '';
      await Clipboard.setData(ClipboardData(text: raw));
      if (!mounted) return;
      showBToast(context, '已复制 ${_accounts.length} 个账号的 Cockpit JSON 到剪贴板');
    } on Object catch (failure) {
      if (mounted) showBToast(context, _formatError(failure), isError: true);
    }
  }

  Future<void> _showAddMenu() async {
    await showModalBottomSheet<void>(
      context: context,
      backgroundColor: AppColors.surfaceRaised,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(20)),
      ),
      builder: (sheetCtx) => SafeArea(
        child: Padding(
          padding: const EdgeInsets.fromLTRB(16, 12, 16, 16),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Container(
                width: 36,
                height: 4,
                margin: const EdgeInsets.only(bottom: 12),
                decoration: BoxDecoration(
                  color: AppColors.borderStrong,
                  borderRadius: BorderRadius.circular(2),
                ),
              ),
              BCell(
                icon: Icons.file_download_outlined,
                title: '导入 Cockpit Tools JSON',
                subtitle: '支持单账号或批量数组 JSON，导入后即可免登录使用',
                onTap: () {
                  Navigator.pop(sheetCtx);
                  _showImportSheet();
                },
              ),
              const BDivider(),
              BCell(
                icon: Icons.person_add_alt_1_outlined,
                title: '新建空白账号槽位',
                subtitle: '创建隔离槽位，稍后在电脑端完成 OAuth 登录',
                onTap: () {
                  Navigator.pop(sheetCtx);
                  _showCreateSlotSheet();
                },
              ),
              if (_accounts.isNotEmpty) ...[
                const BDivider(),
                BCell(
                  icon: Icons.copy_all_outlined,
                  title: '导出全部账号 JSON',
                  subtitle: '以 Cockpit Tools 兼容格式复制到剪贴板',
                  onTap: () {
                    Navigator.pop(sheetCtx);
                    _exportJson();
                  },
                ),
              ],
            ],
          ),
        ),
      ),
    );
  }

  Future<void> _showImportSheet() async {
    final ctrl = TextEditingController();
    var busy = false;
    await showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      backgroundColor: AppColors.surfaceRaised,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(20)),
      ),
      builder: (sheetCtx) => StatefulBuilder(
        builder: (sheetCtx, setSheetState) => Padding(
          padding: EdgeInsets.fromLTRB(
            18,
            16,
            18,
            MediaQuery.of(sheetCtx).viewInsets.bottom + 20,
          ),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Row(
                children: [
                  Expanded(
                    child: Text(
                      '导入 Cockpit Tools JSON',
                      style: TextStyle(
                        fontSize: 16,
                        fontWeight: FontWeight.w600,
                        color: AppColors.textPrimary,
                      ),
                    ),
                  ),
                  TextButton.icon(
                    onPressed: busy
                        ? null
                        : () async {
                            try {
                              final files = await FilePicker.pickFiles(
                                type: FileType.custom,
                                allowedExtensions: const ['json', 'txt'],
                              );
                              if (files.isEmpty) {
                                return;
                              }
                              setSheetState(() => busy = true);
                              var totalCount = 0;
                              for (final f in files) {
                                final text = utf8.decode(await f.readAsBytes());
                                if (text.trim().isEmpty) continue;
                                final res = await widget.link.agy({
                                  'action': 'import',
                                  'json': text,
                                });
                                totalCount +=
                                    (res['count'] as num?)?.toInt() ?? 0;
                              }
                              if (sheetCtx.mounted) Navigator.pop(sheetCtx);
                              if (!mounted) return;
                              showBToast(context, '成功导入 $totalCount 个账号');
                              await _load(silent: true);
                            } on Object catch (failure) {
                              if (mounted) {
                                showBToast(
                                  context,
                                  _formatError(failure),
                                  isError: true,
                                );
                              }
                              setSheetState(() => busy = false);
                            }
                          },
                    icon: const Icon(Icons.upload_file_rounded, size: 16),
                    label: const Text('选文件'),
                  ),
                  TextButton.icon(
                    onPressed: () async {
                      final data = await Clipboard.getData('text/plain');
                      if (data?.text != null && data!.text!.isNotEmpty) {
                        ctrl.text = data.text!;
                      }
                    },
                    icon: const Icon(Icons.content_paste_rounded, size: 16),
                    label: const Text('粘贴'),
                  ),
                ],
              ),
              const SizedBox(height: 8),
              BTextField(
                controller: ctrl,
                hint: '粘贴 Cockpit Tools 导出的 JSON（支持对象或数组）',
                lines: 7,
              ),
              const SizedBox(height: 14),
              Row(
                children: [
                  Expanded(
                    child: BButton(
                      label: '取消',
                      onPressed: busy ? null : () => Navigator.pop(sheetCtx),
                    ),
                  ),
                  const SizedBox(width: 10),
                  Expanded(
                    child: BButton(
                      label: '导入',
                      primary: true,
                      busy: busy,
                      onPressed: () async {
                        final raw = ctrl.text.trim();
                        if (raw.isEmpty) {
                          showBToast(context, '请先粘贴 JSON 内容', isError: true);
                          return;
                        }
                        setSheetState(() => busy = true);
                        try {
                          final res = await widget.link.agy({
                            'action': 'import',
                            'json': raw,
                          });
                          final count = (res['count'] as num?)?.toInt() ?? 0;
                          if (sheetCtx.mounted) Navigator.pop(sheetCtx);
                          if (!mounted) return;
                          showBToast(context, '成功导入 $count 个账号');
                          await _load(silent: true);
                        } on Object catch (failure) {
                          if (mounted) {
                            showBToast(
                              context,
                              _formatError(failure),
                              isError: true,
                            );
                          }
                          setSheetState(() => busy = false);
                        }
                      },
                    ),
                  ),
                ],
              ),
            ],
          ),
        ),
      ),
    );
    ctrl.dispose();
  }

  Future<void> _showCreateSlotSheet() async {
    final labelCtrl = TextEditingController(
      text: '账号 ${_accounts.length + 1}',
    );
    final emailCtrl = TextEditingController();
    var busy = false;
    await showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      backgroundColor: AppColors.surfaceRaised,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(20)),
      ),
      builder: (sheetCtx) => StatefulBuilder(
        builder: (sheetCtx, setSheetState) => Padding(
          padding: EdgeInsets.fromLTRB(
            18,
            16,
            18,
            MediaQuery.of(sheetCtx).viewInsets.bottom + 20,
          ),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                '新建账号槽位',
                style: TextStyle(
                  fontSize: 16,
                  fontWeight: FontWeight.w600,
                  color: AppColors.textPrimary,
                ),
              ),
              const SizedBox(height: 12),
              BTextField(controller: labelCtrl, label: '槽位名称', hint: '例如 主号'),
              const SizedBox(height: 10),
              BTextField(
                controller: emailCtrl,
                label: '邮箱（可选）',
                hint: 'user@gmail.com',
              ),
              const SizedBox(height: 14),
              Row(
                children: [
                  Expanded(
                    child: BButton(
                      label: '取消',
                      onPressed: busy ? null : () => Navigator.pop(sheetCtx),
                    ),
                  ),
                  const SizedBox(width: 10),
                  Expanded(
                    child: BButton(
                      label: '创建',
                      primary: true,
                      busy: busy,
                      onPressed: () async {
                        setSheetState(() => busy = true);
                        try {
                          await widget.link.agy({
                            'action': 'add',
                            'label': labelCtrl.text.trim(),
                            'email': emailCtrl.text.trim(),
                          });
                          if (sheetCtx.mounted) Navigator.pop(sheetCtx);
                          if (!mounted) return;
                          showBToast(context, '已创建账号槽位');
                          await _load(silent: true);
                        } on Object catch (failure) {
                          if (mounted) {
                            showBToast(
                              context,
                              _formatError(failure),
                              isError: true,
                            );
                          }
                          setSheetState(() => busy = false);
                        }
                      },
                    ),
                  ),
                ],
              ),
            ],
          ),
        ),
      ),
    );
    labelCtrl.dispose();
    emailCtrl.dispose();
  }

  Future<void> _showEditAccountSheet(_AgyAccount account) async {
    final labelCtrl = TextEditingController(text: account.label);
    final noteCtrl = TextEditingController(text: account.note ?? '');
    final tagsCtrl = TextEditingController(text: account.tags.join(', '));
    var busy = false;
    await showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      backgroundColor: AppColors.surfaceRaised,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(20)),
      ),
      builder: (sheetCtx) => StatefulBuilder(
        builder: (sheetCtx, setSheetState) => Padding(
          padding: EdgeInsets.fromLTRB(
            18,
            16,
            18,
            MediaQuery.of(sheetCtx).viewInsets.bottom + 20,
          ),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                '编辑备注与标签',
                style: TextStyle(
                  fontSize: 16,
                  fontWeight: FontWeight.w600,
                  color: AppColors.textPrimary,
                ),
              ),
              const SizedBox(height: 4),
              Text(
                _mask(account.displayName),
                style: TextStyle(fontSize: 12.5, color: AppColors.textMuted),
              ),
              const SizedBox(height: 12),
              BTextField(controller: labelCtrl, label: '显示名称'),
              const SizedBox(height: 10),
              BTextField(
                controller: noteCtrl,
                label: '账号备注',
                hint: '例如：美国节点、主力 Pro 号',
                lines: 2,
              ),
              const SizedBox(height: 10),
              BTextField(
                controller: tagsCtrl,
                label: '标签（逗号分隔）',
                hint: '主力, 备用, 美区',
              ),
              const SizedBox(height: 14),
              Row(
                children: [
                  Expanded(
                    child: BButton(
                      label: '取消',
                      onPressed: busy ? null : () => Navigator.pop(sheetCtx),
                    ),
                  ),
                  const SizedBox(width: 10),
                  Expanded(
                    child: BButton(
                      label: '保存',
                      primary: true,
                      busy: busy,
                      onPressed: () async {
                        setSheetState(() => busy = true);
                        final tags = tagsCtrl.text
                            .split(RegExp(r'[,，]'))
                            .map((s) => s.trim())
                            .where((s) => s.isNotEmpty)
                            .toList();
                        try {
                          await widget.link.agy({
                            'action': 'update',
                            'id': account.id,
                            'label': labelCtrl.text.trim(),
                            'note': noteCtrl.text.trim(),
                            'tags': tags,
                          });
                          if (sheetCtx.mounted) Navigator.pop(sheetCtx);
                          if (!mounted) return;
                          showBToast(context, '已保存备注与标签');
                          await _load(silent: true);
                        } on Object catch (failure) {
                          if (mounted) {
                            showBToast(
                              context,
                              _formatError(failure),
                              isError: true,
                            );
                          }
                          setSheetState(() => busy = false);
                        }
                      },
                    ),
                  ),
                ],
              ),
            ],
          ),
        ),
      ),
    );
    labelCtrl.dispose();
    noteCtrl.dispose();
    tagsCtrl.dispose();
  }

  Future<void> _showAccountProxySheet(_AgyAccount account) async {
    final ctrl = TextEditingController(text: account.proxy ?? '');
    var testing = false;
    var saving = false;
    bool? testOk;
    String? testMsg;
    int? testMs;

    await showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      backgroundColor: AppColors.surfaceRaised,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(20)),
      ),
      builder: (sheetCtx) => StatefulBuilder(
        builder: (sheetCtx, setSheetState) => Padding(
          padding: EdgeInsets.fromLTRB(
            18,
            16,
            18,
            MediaQuery.of(sheetCtx).viewInsets.bottom + 20,
          ),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                '账号独立代理',
                style: TextStyle(
                  fontSize: 16,
                  fontWeight: FontWeight.w600,
                  color: AppColors.textPrimary,
                ),
              ),
              const SizedBox(height: 4),
              Text(
                '${_mask(account.displayName)} · 留空则继承全局独立代理',
                style: TextStyle(fontSize: 12.5, color: AppColors.textMuted),
              ),
              const SizedBox(height: 12),
              Row(
                children: [
                  Expanded(
                    child: BTextField(
                      controller: ctrl,
                      hint: 'socks5://host:port 或 http://127.0.0.1:7890',
                    ),
                  ),
                  const SizedBox(width: 8),
                  BButton(
                    label: '测试',
                    icon: Icons.bolt_rounded,
                    busy: testing,
                    onPressed: saving
                        ? null
                        : () async {
                            final raw = ctrl.text.trim();
                            if (raw.isEmpty) {
                              showBToast(context, '请先输入代理地址', isError: true);
                              return;
                            }
                            setSheetState(() {
                              testing = true;
                              testOk = null;
                              testMsg = null;
                              testMs = null;
                            });
                            try {
                              final res = await widget.link.agy({
                                'action': 'testProxy',
                                'proxy': raw,
                              });
                              setSheetState(() {
                                testOk = res['ok'] == true;
                                testMsg = '${res['message'] ?? ''}';
                                testMs = (res['latencyMs'] as num?)?.toInt();
                                testing = false;
                              });
                            } on Object catch (failure) {
                              setSheetState(() {
                                testOk = false;
                                testMsg = _formatError(failure);
                                testing = false;
                              });
                            }
                          },
                  ),
                ],
              ),
              if (testMsg != null) ...[
                const SizedBox(height: 8),
                Text(
                  testMs != null ? '$testMsg（${testMs}ms）' : testMsg!,
                  style: TextStyle(
                    fontSize: 12.5,
                    color: testOk == true ? AppColors.added : AppColors.removed,
                  ),
                ),
              ],
              const SizedBox(height: 14),
              Row(
                children: [
                  if ((account.proxy ?? '').isNotEmpty) ...[
                    BButton(
                      label: '清除',
                      danger: true,
                      onPressed: saving
                          ? null
                          : () async {
                              setSheetState(() => saving = true);
                              try {
                                await widget.link.agy({
                                  'action': 'update',
                                  'id': account.id,
                                  'proxy': '',
                                });
                                if (sheetCtx.mounted) Navigator.pop(sheetCtx);
                                if (!mounted) return;
                                showBToast(context, '已清除该账号独立代理');
                                await _load(silent: true);
                              } on Object catch (failure) {
                                if (mounted) {
                                  showBToast(
                                    context,
                                    _formatError(failure),
                                    isError: true,
                                  );
                                }
                                setSheetState(() => saving = false);
                              }
                            },
                    ),
                    const SizedBox(width: 8),
                  ],
                  Expanded(
                    child: BButton(
                      label: '取消',
                      onPressed: saving ? null : () => Navigator.pop(sheetCtx),
                    ),
                  ),
                  const SizedBox(width: 8),
                  Expanded(
                    child: BButton(
                      label: '保存',
                      primary: true,
                      busy: saving,
                      onPressed: () async {
                        setSheetState(() => saving = true);
                        try {
                          await widget.link.agy({
                            'action': 'update',
                            'id': account.id,
                            'proxy': ctrl.text.trim(),
                          });
                          if (sheetCtx.mounted) Navigator.pop(sheetCtx);
                          if (!mounted) return;
                          showBToast(context, '已保存账号独立代理');
                          await _load(silent: true);
                        } on Object catch (failure) {
                          if (mounted) {
                            showBToast(
                              context,
                              _formatError(failure),
                              isError: true,
                            );
                          }
                          setSheetState(() => saving = false);
                        }
                      },
                    ),
                  ),
                ],
              ),
            ],
          ),
        ),
      ),
    );
    ctrl.dispose();
  }

  Future<void> _showGlobalSettingsSheet() async {
    final proxyCtrl = TextEditingController(text: _globalProxy);
    var enabled = _enabled;
    var autoRefresh = _autoRefreshMinutes;
    var testing = false;
    var saving = false;
    bool? testOk;
    String? testMsg;
    int? testMs;

    await showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      backgroundColor: AppColors.surfaceRaised,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(20)),
      ),
      builder: (sheetCtx) => StatefulBuilder(
        builder: (sheetCtx, setSheetState) => Padding(
          padding: EdgeInsets.fromLTRB(
            18,
            16,
            18,
            MediaQuery.of(sheetCtx).viewInsets.bottom + 20,
          ),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                'Antigravity 全局设置',
                style: TextStyle(
                  fontSize: 16,
                  fontWeight: FontWeight.w600,
                  color: AppColors.textPrimary,
                ),
              ),
              if (_version != null && _version!.isNotEmpty) ...[
                const SizedBox(height: 2),
                Text(
                  '电脑端 CLI: $_version',
                  style: TextStyle(fontSize: 12, color: AppColors.textMuted),
                ),
              ],
              const SizedBox(height: 12),
              Container(
                padding: const EdgeInsets.symmetric(
                  horizontal: 12,
                  vertical: 8,
                ),
                decoration: BoxDecoration(
                  color: AppColors.bubbleFill,
                  borderRadius: BorderRadius.circular(12),
                ),
                child: Row(
                  children: [
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(
                            '启用 Antigravity 渠道',
                            style: TextStyle(
                              fontSize: 14,
                              fontWeight: FontWeight.w600,
                              color: AppColors.textPrimary,
                            ),
                          ),
                          Text(
                            '开启后可在对话中选择 Antigravity 模型',
                            style: TextStyle(
                              fontSize: 12,
                              color: AppColors.textMuted,
                            ),
                          ),
                        ],
                      ),
                    ),
                    Switch.adaptive(
                      value: enabled,
                      activeTrackColor: AppColors.accent,
                      onChanged: (v) async {
                        setSheetState(() => enabled = v);
                        try {
                          await widget.link.agy({
                            'action': 'setEnabled',
                            'enabled': v,
                          });
                          if (mounted) setState(() => _enabled = v);
                        } on Object catch (failure) {
                          setSheetState(() => enabled = !v);
                          if (mounted) {
                            showBToast(
                              context,
                              _formatError(failure),
                              isError: true,
                            );
                          }
                        }
                      },
                    ),
                  ],
                ),
              ),
              const SizedBox(height: 14),
              Text(
                '后台定时自动刷新配额（电脑端定时拉取）',
                style: TextStyle(
                  fontSize: 12.5,
                  fontWeight: FontWeight.w500,
                  color: AppColors.textMuted,
                ),
              ),
              const SizedBox(height: 8),
              Wrap(
                spacing: 6,
                runSpacing: 6,
                children: [
                  for (final (minutes, label) in const [
                    (0, '关闭'),
                    (5, '5 分钟'),
                    (10, '10 分钟'),
                    (15, '15 分钟'),
                    (30, '30 分钟'),
                    (60, '60 分钟'),
                  ])
                    GestureDetector(
                      onTap: () async {
                        if (autoRefresh == minutes) return;
                        PhonePlatform.haptic('selection');
                        final prev = autoRefresh;
                        setSheetState(() => autoRefresh = minutes);
                        try {
                          await widget.link.agy({
                            'action': 'setAutoRefresh',
                            'minutes': minutes,
                          });
                          if (mounted) {
                            setState(() => _autoRefreshMinutes = minutes);
                          }
                        } on Object catch (failure) {
                          setSheetState(() => autoRefresh = prev);
                          if (mounted) {
                            showBToast(
                              context,
                              _formatError(failure),
                              isError: true,
                            );
                          }
                        }
                      },
                      child: Container(
                        padding: const EdgeInsets.symmetric(
                          horizontal: 10,
                          vertical: 6,
                        ),
                        decoration: BoxDecoration(
                          color: autoRefresh == minutes
                              ? AppColors.accent.withValues(
                                  alpha: MdTheme.dark ? 0.2 : 0.14,
                                )
                              : AppColors.bubbleFill,
                          borderRadius: BorderRadius.circular(9),
                          border: Border.all(
                            color: autoRefresh == minutes
                                ? AppColors.accent
                                : AppColors.partBorder,
                            width: autoRefresh == minutes ? 1.1 : 0.75,
                          ),
                        ),
                        child: Text(
                          label,
                          style: TextStyle(
                            fontSize: 12,
                            fontWeight: autoRefresh == minutes
                                ? FontWeight.w600
                                : FontWeight.w500,
                            color: autoRefresh == minutes
                                ? AppColors.accent
                                : AppColors.textPrimary,
                          ),
                        ),
                      ),
                    ),
                  () {
                    const presets = {0, 5, 10, 15, 30, 60};
                    final isCustom = !presets.contains(autoRefresh);
                    return GestureDetector(
                      onTap: () async {
                        final raw = await showBPrompt(
                          context,
                          title: '自定义刷新间隔（分钟）',
                          hint: '输入大于 0 的整数，如 3、20',
                          initial: autoRefresh > 0 ? '$autoRefresh' : '15',
                          confirm: '保存',
                        );
                        if (raw == null || !mounted) return;
                        final parsed = int.tryParse(raw.trim());
                        if (parsed == null || parsed <= 0) {
                          showBToast(context, '请输入大于 0 的整数分钟数', isError: true);
                          return;
                        }
                        if (autoRefresh == parsed) return;
                        PhonePlatform.haptic('selection');
                        final prev = autoRefresh;
                        setSheetState(() => autoRefresh = parsed);
                        try {
                          await widget.link.agy({
                            'action': 'setAutoRefresh',
                            'minutes': parsed,
                          });
                          if (mounted) {
                            setState(() => _autoRefreshMinutes = parsed);
                          }
                        } on Object catch (failure) {
                          setSheetState(() => autoRefresh = prev);
                          if (mounted) {
                            showBToast(
                              context,
                              _formatError(failure),
                              isError: true,
                            );
                          }
                        }
                      },
                      child: Container(
                        padding: const EdgeInsets.symmetric(
                          horizontal: 10,
                          vertical: 6,
                        ),
                        decoration: BoxDecoration(
                          color: isCustom
                              ? AppColors.accent.withValues(
                                  alpha: MdTheme.dark ? 0.2 : 0.14,
                                )
                              : AppColors.bubbleFill,
                          borderRadius: BorderRadius.circular(9),
                          border: Border.all(
                            color: isCustom
                                ? AppColors.accent
                                : AppColors.partBorder,
                            width: isCustom ? 1.1 : 0.75,
                          ),
                        ),
                        child: Text(
                          isCustom ? '自定义（$autoRefresh 分钟）' : '自定义…',
                          style: TextStyle(
                            fontSize: 12,
                            fontWeight: isCustom
                                ? FontWeight.w600
                                : FontWeight.w500,
                            color: isCustom
                                ? AppColors.accent
                                : AppColors.textPrimary,
                          ),
                        ),
                      ),
                    );
                  }(),
                ],
              ),
              const SizedBox(height: 14),
              Text(
                '默认独立代理（所有未单独配置的账号继承此代理）',
                style: TextStyle(
                  fontSize: 12.5,
                  fontWeight: FontWeight.w500,
                  color: AppColors.textMuted,
                ),
              ),
              const SizedBox(height: 8),
              Row(
                children: [
                  Expanded(
                    child: BTextField(
                      controller: proxyCtrl,
                      hint: 'socks5://host:port 或 http://127.0.0.1:7890',
                    ),
                  ),
                  const SizedBox(width: 8),
                  BButton(
                    label: '测试',
                    icon: Icons.bolt_rounded,
                    busy: testing,
                    onPressed: saving
                        ? null
                        : () async {
                            final raw = proxyCtrl.text.trim();
                            if (raw.isEmpty) {
                              showBToast(context, '请先输入代理地址', isError: true);
                              return;
                            }
                            setSheetState(() {
                              testing = true;
                              testOk = null;
                              testMsg = null;
                              testMs = null;
                            });
                            try {
                              final res = await widget.link.agy({
                                'action': 'testProxy',
                                'proxy': raw,
                              });
                              setSheetState(() {
                                testOk = res['ok'] == true;
                                testMsg = '${res['message'] ?? ''}';
                                testMs = (res['latencyMs'] as num?)?.toInt();
                                testing = false;
                              });
                            } on Object catch (failure) {
                              setSheetState(() {
                                testOk = false;
                                testMsg = _formatError(failure);
                                testing = false;
                              });
                            }
                          },
                  ),
                ],
              ),
              if (testMsg != null) ...[
                const SizedBox(height: 8),
                Text(
                  testMs != null ? '$testMsg（${testMs}ms）' : testMsg!,
                  style: TextStyle(
                    fontSize: 12.5,
                    color: testOk == true ? AppColors.added : AppColors.removed,
                  ),
                ),
              ],
              const SizedBox(height: 14),
              Row(
                children: [
                  Expanded(
                    child: BButton(
                      label: '取消',
                      onPressed: saving ? null : () => Navigator.pop(sheetCtx),
                    ),
                  ),
                  const SizedBox(width: 10),
                  Expanded(
                    child: BButton(
                      label: '保存代理',
                      primary: true,
                      busy: saving,
                      onPressed: () async {
                        setSheetState(() => saving = true);
                        try {
                          await widget.link.agy({
                            'action': 'setProxy',
                            'proxy': proxyCtrl.text.trim(),
                          });
                          if (sheetCtx.mounted) Navigator.pop(sheetCtx);
                          if (!mounted) return;
                          showBToast(context, '已保存默认独立代理');
                          await _load(silent: true);
                        } on Object catch (failure) {
                          if (mounted) {
                            showBToast(
                              context,
                              _formatError(failure),
                              isError: true,
                            );
                          }
                          setSheetState(() => saving = false);
                        }
                      },
                    ),
                  ),
                ],
              ),
            ],
          ),
        ),
      ),
    );
    proxyCtrl.dispose();
  }

  String _mask(String raw) {
    if (!_maskEmails) return raw;
    final at = raw.indexOf('@');
    if (at <= 2) return '***${at >= 0 ? raw.substring(at) : ''}';
    return '${raw.substring(0, 2)}***${raw.substring(at)}';
  }

  List<_AgyAccount> get _filteredAccounts {
    final q = _searchCtrl.text.trim().toLowerCase();
    final list = _accounts.where((a) {
      if (_planFilter != 'ALL') {
        final p = a.normalizedPlan;
        if (_planFilter == 'FREE') {
          if (p.isNotEmpty && p != 'FREE') return false;
        } else if (p != _planFilter) {
          return false;
        }
      }
      if (q.isEmpty) return true;
      return a.displayName.toLowerCase().contains(q) ||
          a.label.toLowerCase().contains(q) ||
          (a.note ?? '').toLowerCase().contains(q) ||
          a.tags.any((t) => t.toLowerCase().contains(q));
    }).toList();

    list.sort((a, b) {
      // Keep active account pinned at top for easy orientation.
      if (a.id == _activeId && b.id != _activeId) return -1;
      if (b.id == _activeId && a.id != _activeId) return 1;
      switch (_sort) {
        case _AgySort.quota:
          final cmp = b.averageQuota.compareTo(a.averageQuota);
          if (cmp != 0) return cmp;
          return a.displayName.compareTo(b.displayName);
        case _AgySort.switched:
          final ta = a.lastSwitchedAt?.millisecondsSinceEpoch ?? 0;
          final tb = b.lastSwitchedAt?.millisecondsSinceEpoch ?? 0;
          return tb.compareTo(ta);
        case _AgySort.name:
          return a.displayName.compareTo(b.displayName);
      }
    });
    return list;
  }

  String _sortLabel(_AgySort s) => switch (s) {
    _AgySort.quota => '按配额',
    _AgySort.switched => '按切换',
    _AgySort.name => '按名称',
  };

  @override
  Widget build(BuildContext context) {
    final filtered = _filteredAccounts;
    return Scaffold(
      appBar: AppBar(
        title: const Text('Antigravity 多账号'),
        actions: [
          IconButton(
            tooltip: _maskEmails ? '显示邮箱' : '隐藏邮箱',
            icon: Icon(
              _maskEmails
                  ? Icons.visibility_off_outlined
                  : Icons.visibility_outlined,
              size: 20,
            ),
            onPressed: () => setState(() => _maskEmails = !_maskEmails),
          ),
          IconButton(
            tooltip: '刷新全部配额',
            icon: _refreshingAll
                ? SizedBox(
                    width: 18,
                    height: 18,
                    child: CircularProgressIndicator(
                      strokeWidth: 2,
                      color: AppColors.accent,
                    ),
                  )
                : const Icon(Icons.refresh_rounded, size: 21),
            onPressed: _refreshingAll ? null : _refreshAll,
          ),
          IconButton(
            tooltip: '全局设置与代理',
            icon: const Icon(Icons.tune_rounded, size: 20),
            onPressed: _loading ? null : _showGlobalSettingsSheet,
          ),
          IconButton(
            tooltip: '导入 / 新建 / 导出',
            icon: const Icon(Icons.add_rounded, size: 23),
            onPressed: _loading ? null : _showAddMenu,
          ),
        ],
      ),
      body: Column(
        children: [
          BConnectionBanner(
            link: widget.link,
            onRetry: () => widget.link.retryNow(force: true),
          ),
          Expanded(
            child: _loading
                ? const Center(child: CircularProgressIndicator())
                : _error != null
                ? Center(
                    child: Padding(
                      padding: const EdgeInsets.all(24),
                      child: BEmptyState(
                        icon: Icons.cloud_off_rounded,
                        title: '无法加载 Antigravity 状态',
                        subtitle: '$_error',
                        actionLabel: '重试',
                        onAction: _load,
                      ),
                    ),
                  )
                : RefreshIndicator(
                    onRefresh: () => _load(silent: true),
                    child: ListView(
                      padding: const EdgeInsets.fromLTRB(14, 8, 14, 28),
                      children: [
                        if (_proxyCheck != null &&
                            (_proxyCheck!.hasConflict ||
                                _proxyCheck!.directIp != null))
                          _ProxyConflictBanner(
                            check: _proxyCheck!,
                            probing: _probingIp,
                            onProbe: _probeExitIp,
                          ),
                        _buildEnableAndModelsCard(),
                        const SizedBox(height: 10),
                        _buildSummaryBar(),
                        const SizedBox(height: 10),
                        _buildSearchAndFilters(),
                        const SizedBox(height: 12),
                        if (_accounts.isEmpty)
                          Padding(
                            padding: const EdgeInsets.only(top: 32),
                            child: BEmptyState(
                              iconWidget: Image.asset(
                                'assets/provider_logos/antigravity.png',
                                width: 34,
                                height: 34,
                              ),
                              title: '还没有 Antigravity 账号',
                              subtitle: '点击右上角 + 导入 Cockpit Tools JSON 或新建账号槽位。',
                              actionLabel: '导入 Cockpit JSON',
                              onAction: _showImportSheet,
                            ),
                          )
                        else if (filtered.isEmpty)
                          Padding(
                            padding: const EdgeInsets.only(top: 32),
                            child: BEmptyState(
                              icon: Icons.search_off_rounded,
                              title: '没有匹配的账号',
                              subtitle: '尝试清除搜索关键词或切换套餐筛选条件。',
                            ),
                          )
                        else
                          for (final account in filtered)
                            Padding(
                              padding: const EdgeInsets.only(bottom: 12),
                              child: _AccountCard(
                                account: account,
                                isActive: account.id == _activeId,
                                maskedName: _mask(account.displayName),
                                globalProxy: _globalProxy,
                                refreshing: _refreshingIds.contains(account.id),
                                switching: _switchingId == account.id,
                                onSwitch: () => _switchAccount(account),
                                onRefresh: () => _refreshOne(account),
                                onEdit: () => _showEditAccountSheet(account),
                                onProxy: () => _showAccountProxySheet(account),
                                onDelete: () => _removeAccount(account),
                              ),
                            ),
                      ],
                    ),
                  ),
          ),
        ],
      ),
    );
  }

  void _showModelsConfigSheet() {
    PhonePlatform.haptic('selection');
    showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      showDragHandle: true,
      backgroundColor: AppColors.surfaceRaised,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(22)),
      ),
      builder: (sheetCtx) => StatefulBuilder(
        builder: (sheetCtx, setSheetState) {
          final enabledCount = _models.where((m) => m.enabled).length;
          return SafeArea(
            child: ConstrainedBox(
              constraints: BoxConstraints(
                maxHeight: MediaQuery.of(sheetCtx).size.height * 0.72,
              ),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  Padding(
                    padding: const EdgeInsets.fromLTRB(18, 4, 10, 8),
                    child: Row(
                      children: [
                        Expanded(
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              Text(
                                '模型配置',
                                style: TextStyle(
                                  fontSize: 16,
                                  fontWeight: FontWeight.w600,
                                  color: AppColors.textPrimary,
                                ),
                              ),
                              Text(
                                '已启用 $enabledCount / ${_models.length} 个模型',
                                style: TextStyle(
                                  fontSize: 12,
                                  color: AppColors.textMuted,
                                ),
                              ),
                            ],
                          ),
                        ),
                        if (_models.isNotEmpty) ...[
                          TextButton(
                            style: TextButton.styleFrom(
                              visualDensity: VisualDensity.compact,
                              padding: const EdgeInsets.symmetric(horizontal: 8),
                            ),
                            onPressed: () async {
                              await _setAllModels(true);
                              if (sheetCtx.mounted) setSheetState(() {});
                            },
                            child: const Text('全选', style: TextStyle(fontSize: 12.5)),
                          ),
                          TextButton(
                            style: TextButton.styleFrom(
                              visualDensity: VisualDensity.compact,
                              padding: const EdgeInsets.symmetric(horizontal: 8),
                            ),
                            onPressed: () async {
                              await _setAllModels(false);
                              if (sheetCtx.mounted) setSheetState(() {});
                            },
                            child: const Text('全不选', style: TextStyle(fontSize: 12.5)),
                          ),
                        ],
                        TextButton.icon(
                          style: TextButton.styleFrom(
                            visualDensity: VisualDensity.compact,
                            padding: const EdgeInsets.symmetric(horizontal: 8),
                          ),
                          onPressed: _refreshingModels
                              ? null
                              : () async {
                                  final future = _refreshModels();
                                  if (sheetCtx.mounted) setSheetState(() {});
                                  await future;
                                  if (sheetCtx.mounted) setSheetState(() {});
                                },
                          icon: _refreshingModels
                              ? SizedBox(
                                  width: 12,
                                  height: 12,
                                  child: CircularProgressIndicator(
                                    strokeWidth: 1.8,
                                    color: AppColors.accent,
                                  ),
                                )
                              : const Icon(Icons.refresh_rounded, size: 15),
                          label: const Text('刷新', style: TextStyle(fontSize: 12.5)),
                        ),
                      ],
                    ),
                  ),
                  Divider(height: 1, color: AppColors.partBorder),
                  Flexible(
                    child: SingleChildScrollView(
                      padding: const EdgeInsets.fromLTRB(16, 12, 16, 20),
                      child: _models.isEmpty
                          ? Padding(
                              padding: const EdgeInsets.symmetric(vertical: 24),
                              child: Center(
                                child: Text(
                                  '暂无可用模型，请点击右上角「刷新」拉取。',
                                  style: TextStyle(
                                    fontSize: 13,
                                    color: AppColors.textMuted,
                                  ),
                                ),
                              ),
                            )
                          : Wrap(
                              spacing: 8,
                              runSpacing: 8,
                              children: [
                                for (final model in _models)
                                  FilterChip(
                                    selected: model.enabled,
                                    visualDensity: VisualDensity.compact,
                                    label: Text(
                                      model.name,
                                      style: const TextStyle(fontSize: 12.5),
                                    ),
                                    onSelected: (v) async {
                                      await _toggleModel(model, v);
                                      if (sheetCtx.mounted) {
                                        setSheetState(() {});
                                      }
                                    },
                                  ),
                              ],
                            ),
                    ),
                  ),
                ],
              ),
            ),
          );
        },
      ),
    );
  }

  Widget _buildEnableAndModelsCard() {
    final enabledCount = _models.where((m) => m.enabled).length;
    return Container(
      padding: const EdgeInsets.fromLTRB(14, 10, 14, 4),
      decoration: BoxDecoration(
        color: AppColors.surfaceRaised,
        borderRadius: BorderRadius.circular(14),
        border: Border.all(color: AppColors.partBorder, width: 0.6),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      '启用 Antigravity',
                      style: TextStyle(
                        fontSize: 14,
                        fontWeight: FontWeight.w600,
                        color: AppColors.textPrimary,
                      ),
                    ),
                    const SizedBox(height: 2),
                    Text(
                      _enabled
                          ? '已启用 · 可用模型 $enabledCount/${_models.length}'
                          : '已停用',
                      style: TextStyle(
                        fontSize: 12,
                        color: _enabled ? AppColors.added : AppColors.textMuted,
                      ),
                    ),
                  ],
                ),
              ),
              Switch.adaptive(
                value: _enabled,
                onChanged: _togglingEnabled ? null : _setEnabled,
              ),
            ],
          ),
          const SizedBox(height: 8),
          Divider(height: 1, color: AppColors.partBorder),
          InkWell(
            onTap: _showModelsConfigSheet,
            borderRadius: BorderRadius.circular(10),
            child: Padding(
              padding: const EdgeInsets.symmetric(vertical: 10),
              child: Row(
                children: [
                  Icon(
                    Icons.tune_rounded,
                    size: 16,
                    color: AppColors.textMuted,
                  ),
                  const SizedBox(width: 8),
                  Text(
                    '模型配置',
                    style: TextStyle(
                      fontSize: 13,
                      fontWeight: FontWeight.w500,
                      color: AppColors.textPrimary,
                    ),
                  ),
                  const Spacer(),
                  Text(
                    _models.isEmpty
                        ? '点击拉取'
                        : '已选 $enabledCount/${_models.length}',
                    style: TextStyle(
                      fontSize: 12,
                      color: AppColors.textMuted,
                    ),
                  ),
                  const SizedBox(width: 4),
                  Icon(
                    Icons.chevron_right_rounded,
                    size: 18,
                    color: AppColors.textFaint,
                  ),
                ],
              ),
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildSummaryBar() {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
      decoration: BoxDecoration(
        color: AppColors.surfaceRaised,
        borderRadius: BorderRadius.circular(14),
        border: Border.all(color: AppColors.partBorder, width: 0.75),
      ),
      child: Row(
        children: [
          Container(
            width: 8,
            height: 8,
            decoration: BoxDecoration(
              color: _enabled ? AppColors.added : AppColors.textFaint,
              shape: BoxShape.circle,
            ),
          ),
          const SizedBox(width: 8),
          Expanded(
            child: Text(
              _enabled
                  ? '渠道已启用 · ${_accounts.length} 个账号${_autoRefreshMinutes > 0 ? ' · 每$_autoRefreshMinutes分刷新' : ''}'
                  : '渠道未启用 · 点击右上角设置开启',
              style: TextStyle(
                fontSize: 12.5,
                fontWeight: FontWeight.w500,
                color: AppColors.textPrimary,
              ),
              overflow: TextOverflow.ellipsis,
            ),
          ),
          if (_globalProxy.isNotEmpty)
            GestureDetector(
              onTap: _showGlobalSettingsSheet,
              child: Container(
                padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
                decoration: BoxDecoration(
                  color: AppColors.accent.withValues(alpha: 0.14),
                  borderRadius: BorderRadius.circular(8),
                ),
                child: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Icon(
                      Icons.shield_outlined,
                      size: 13,
                      color: AppColors.accent,
                    ),
                    const SizedBox(width: 4),
                    Text(
                      '全局代理',
                      style: TextStyle(
                        fontSize: 11.5,
                        fontWeight: FontWeight.w600,
                        color: AppColors.accent,
                      ),
                    ),
                  ],
                ),
              ),
            )
          else
            GestureDetector(
              onTap: _probeExitIp,
              child: Text(
                _probingIp ? '检测中…' : '检测代理冲突',
                style: TextStyle(
                  fontSize: 12,
                  fontWeight: FontWeight.w500,
                  color: AppColors.accent,
                ),
              ),
            ),
        ],
      ),
    );
  }

  Widget _buildSearchAndFilters() {
    const plans = [
      ('ALL', '全部'),
      ('ULTRA', 'ULTRA'),
      ('PRO', 'PRO'),
      ('FREE', 'FREE'),
    ];
    return Column(
      children: [
        TextField(
          controller: _searchCtrl,
          onChanged: (_) => setState(() {}),
          style: const TextStyle(fontSize: 13.5),
          decoration: BTextField.decoration(
            hint: '搜索邮箱、备注或标签…',
            contentPadding: const EdgeInsets.symmetric(
              horizontal: 12,
              vertical: 10,
            ),
          ).copyWith(
            prefixIcon: Icon(
              Icons.search_rounded,
              size: 18,
              color: AppColors.textMuted,
            ),
            suffixIcon: _searchCtrl.text.isEmpty
                ? null
                : IconButton(
                    icon: const Icon(Icons.close_rounded, size: 16),
                    onPressed: () {
                      _searchCtrl.clear();
                      setState(() {});
                    },
                  ),
          ),
        ),
        const SizedBox(height: 8),
        Row(
          children: [
            Expanded(
              child: SingleChildScrollView(
                scrollDirection: Axis.horizontal,
                child: Row(
                  children: [
                    for (final (key, label) in plans)
                      Padding(
                        padding: const EdgeInsets.only(right: 6),
                        child: GestureDetector(
                          onTap: () {
                            PhonePlatform.haptic('selection');
                            setState(() => _planFilter = key);
                          },
                          child: Container(
                            padding: const EdgeInsets.symmetric(
                              horizontal: 11,
                              vertical: 5,
                            ),
                            decoration: BoxDecoration(
                              color: _planFilter == key
                                  ? AppColors.accent.withValues(
                                      alpha: MdTheme.dark ? 0.2 : 0.14,
                                    )
                                  : AppColors.surfaceRaised,
                              borderRadius: BorderRadius.circular(10),
                              border: Border.all(
                                color: _planFilter == key
                                    ? AppColors.accent
                                    : AppColors.partBorder,
                                width: _planFilter == key ? 1.1 : 0.75,
                              ),
                            ),
                            child: Text(
                              label,
                              style: TextStyle(
                                fontSize: 12,
                                fontWeight: _planFilter == key
                                    ? FontWeight.w600
                                    : FontWeight.w500,
                                color: _planFilter == key
                                    ? AppColors.accent
                                    : AppColors.textMuted,
                              ),
                            ),
                          ),
                        ),
                      ),
                  ],
                ),
              ),
            ),
            const SizedBox(width: 6),
            GestureDetector(
              onTap: () {
                PhonePlatform.haptic('selection');
                setState(() {
                  final next = (_sort.index + 1) % _AgySort.values.length;
                  _sort = _AgySort.values[next];
                });
              },
              child: Container(
                padding: const EdgeInsets.symmetric(horizontal: 9, vertical: 5),
                decoration: BoxDecoration(
                  color: AppColors.bubbleFill,
                  borderRadius: BorderRadius.circular(10),
                  border: Border.all(color: AppColors.partBorder, width: 0.75),
                ),
                child: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Icon(
                      Icons.swap_vert_rounded,
                      size: 14,
                      color: AppColors.textMuted,
                    ),
                    const SizedBox(width: 3),
                    Text(
                      _sortLabel(_sort),
                      style: TextStyle(
                        fontSize: 12,
                        color: AppColors.textPrimary,
                      ),
                    ),
                  ],
                ),
              ),
            ),
          ],
        ),
      ],
    );
  }
}

class _ProxyConflictBanner extends StatelessWidget {
  const _ProxyConflictBanner({
    required this.check,
    required this.probing,
    required this.onProbe,
  });

  final _ProxyCheck check;
  final bool probing;
  final VoidCallback onProbe;

  @override
  Widget build(BuildContext context) {
    final warn = check.hasConflict;
    final tint = warn ? AppColors.caution : AppColors.added;
    return Container(
      margin: const EdgeInsets.only(bottom: 10),
      padding: const EdgeInsets.all(12),
      decoration: BoxDecoration(
        color: tint.withValues(alpha: MdTheme.dark ? 0.13 : 0.1),
        borderRadius: BorderRadius.circular(14),
        border: Border.all(color: tint.withValues(alpha: 0.45), width: 0.9),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Icon(
                warn
                    ? Icons.warning_amber_rounded
                    : Icons.verified_user_outlined,
                size: 17,
                color: tint,
              ),
              const SizedBox(width: 6),
              Expanded(
                child: Text(
                  warn ? '检测到系统全局代理 / TUN 冲突' : '独立代理工作正常',
                  style: TextStyle(
                    fontSize: 13,
                    fontWeight: FontWeight.w600,
                    color: tint,
                  ),
                ),
              ),
              GestureDetector(
                onTap: probing ? null : onProbe,
                child: Container(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 8,
                    vertical: 4,
                  ),
                  decoration: BoxDecoration(
                    color: tint.withValues(alpha: 0.16),
                    borderRadius: BorderRadius.circular(8),
                  ),
                  child: Text(
                    probing ? '检测中…' : '测出口 IP',
                    style: TextStyle(
                      fontSize: 11.5,
                      fontWeight: FontWeight.w600,
                      color: tint,
                    ),
                  ),
                ),
              ),
            ],
          ),
          if (check.summary.isNotEmpty) ...[
            const SizedBox(height: 6),
            Text(
              check.summary,
              style: TextStyle(
                fontSize: 12,
                height: 1.4,
                color: AppColors.text,
              ),
            ),
          ],
          if (check.directIp != null || check.proxyIp != null) ...[
            const SizedBox(height: 6),
            Text(
              '本机直连 IP: ${check.directIp ?? '-'}  ·  独立代理 IP: ${check.proxyIp ?? '-'}',
              style: TextStyle(
                fontSize: 11.5,
                fontFamily: AppFonts.mono,
                color: AppColors.textMuted,
              ),
            ),
          ],
        ],
      ),
    );
  }
}

class _AccountCard extends StatelessWidget {
  const _AccountCard({
    required this.account,
    required this.isActive,
    required this.maskedName,
    required this.globalProxy,
    required this.refreshing,
    required this.switching,
    required this.onSwitch,
    required this.onRefresh,
    required this.onEdit,
    required this.onProxy,
    required this.onDelete,
  });

  final _AgyAccount account;
  final bool isActive;
  final String maskedName;
  final String globalProxy;
  final bool refreshing;
  final bool switching;
  final VoidCallback onSwitch;
  final VoidCallback onRefresh;
  final VoidCallback onEdit;
  final VoidCallback onProxy;
  final VoidCallback onDelete;

  static Color _quotaColor(int pct) {
    if (pct >= 60) return AppColors.added;
    if (pct >= 30) return AppColors.caution;
    return AppColors.removed;
  }

  static String _formatReset(DateTime? resetsAt) {
    if (resetsAt == null) return '';
    final diff = resetsAt.difference(DateTime.now());
    if (diff.isNegative || diff.inMinutes < 1) return '即将重置';
    if (diff.inDays >= 1) {
      final h = diff.inHours % 24;
      return '${diff.inDays}d ${h}h';
    }
    if (diff.inHours >= 1) {
      final m = diff.inMinutes % 60;
      return '${diff.inHours}h ${m}m';
    }
    return '${diff.inMinutes}m';
  }

  static String _formatTime(DateTime dt) {
    final local = dt.toLocal();
    String p2(int v) => v.toString().padLeft(2, '0');
    return '${p2(local.month)}-${p2(local.day)} ${p2(local.hour)}:${p2(local.minute)}';
  }

  static String _shortProxy(String raw) {
    final stripped = raw.replaceFirst(RegExp(r'^[a-zA-Z0-9+.-]+://'), '');
    final at = stripped.lastIndexOf('@');
    final host = at >= 0 ? stripped.substring(at + 1) : stripped;
    return host.length > 22 ? '${host.substring(0, 20)}…' : host;
  }

  @override
  Widget build(BuildContext context) {
    final plan = account.normalizedPlan;
    final hasOwnProxy = (account.proxy ?? '').trim().isNotEmpty;
    final planColor = switch (plan) {
      'ULTRA' => const Color(0xFFA855F7),
      'PRO' => const Color(0xFF3B82F6),
      _ => AppColors.textMuted,
    };

    return Container(
      decoration: BoxDecoration(
        color: AppColors.surfaceRaised,
        borderRadius: BorderRadius.circular(16),
        border: Border.all(
          color: isActive ? AppColors.accent : AppColors.partBorder,
          width: isActive ? 1.3 : 0.75,
        ),
      ),
      padding: const EdgeInsets.all(14),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Expanded(
                child: Text(
                  maskedName,
                  style: TextStyle(
                    fontSize: 14.5,
                    fontWeight: FontWeight.w600,
                    color: AppColors.textPrimary,
                  ),
                  overflow: TextOverflow.ellipsis,
                ),
              ),
              if (isActive) ...[
                const SizedBox(width: 6),
                _Badge(label: '当前', color: AppColors.accent),
              ],
              if (plan.isNotEmpty) ...[
                const SizedBox(width: 6),
                _Badge(label: plan, color: planColor),
              ],
            ],
          ),
          if ((account.note ?? '').isNotEmpty || account.tags.isNotEmpty) ...[
            const SizedBox(height: 6),
            GestureDetector(
              onTap: onEdit,
              child: Wrap(
                spacing: 6,
                runSpacing: 4,
                crossAxisAlignment: WrapCrossAlignment.center,
                children: [
                  if ((account.note ?? '').isNotEmpty)
                    Text(
                      account.note!,
                      style: TextStyle(
                        fontSize: 12,
                        color: AppColors.textMuted,
                      ),
                    ),
                  for (final tag in account.tags)
                    Container(
                      padding: const EdgeInsets.symmetric(
                        horizontal: 7,
                        vertical: 2,
                      ),
                      decoration: BoxDecoration(
                        color: AppColors.bubbleFill,
                        borderRadius: BorderRadius.circular(6),
                      ),
                      child: Text(
                        '#$tag',
                        style: TextStyle(
                          fontSize: 11,
                          color: AppColors.textMuted,
                        ),
                      ),
                    ),
                ],
              ),
            ),
          ],
          const SizedBox(height: 10),
          // Unified Quota Container: Composite Quota Summary + 2x2 Tile Grid
          Builder(
            builder: (_) {
              final hasAvg = account.quotas.isNotEmpty;
              final avgPct = hasAvg
                  ? (account.quotas.fold<int>(
                              0,
                              (sum, q) => sum + q.percentage.clamp(0, 100),
                            ) /
                            account.quotas.length)
                        .round()
                        .clamp(0, 100)
                  : null;
              final summaryColor = avgPct != null
                  ? _quotaColor(avgPct)
                  : AppColors.partBorder;
              return Container(
                padding: const EdgeInsets.all(10),
                decoration: BoxDecoration(
                  color: AppColors.bubbleFill,
                  borderRadius: BorderRadius.circular(12),
                  border: Border.all(color: AppColors.partBorder, width: 0.6),
                ),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    Row(
                      children: [
                        Text(
                          '综合配额',
                          style: TextStyle(
                            fontSize: 11.5,
                            fontWeight: FontWeight.w500,
                            color: AppColors.textMuted,
                          ),
                        ),
                        const Spacer(),
                        Text(
                          avgPct != null ? '$avgPct%' : '--',
                          style: TextStyle(
                            fontSize: 13,
                            fontWeight: FontWeight.w700,
                            color: avgPct != null
                                ? summaryColor
                                : AppColors.textPrimary,
                            fontFeatures: const [FontFeature.tabularFigures()],
                          ),
                        ),
                      ],
                    ),
                    const SizedBox(height: 5),
                    ClipRRect(
                      borderRadius: BorderRadius.circular(3),
                      child: LinearProgressIndicator(
                        value: avgPct != null ? avgPct / 100.0 : 0,
                        minHeight: 4.5,
                        backgroundColor: AppColors.partBorder,
                        valueColor: AlwaysStoppedAnimation(summaryColor),
                      ),
                    ),
                    const SizedBox(height: 8),
                    Divider(height: 1, color: AppColors.partBorder),
                    const SizedBox(height: 8),
                    if (account.quotas.isEmpty)
                      Padding(
                        padding: const EdgeInsets.symmetric(vertical: 8),
                        child: Text(
                          '暂无配额数据，点击下方刷新获取',
                          textAlign: TextAlign.center,
                          style: TextStyle(
                            fontSize: 12,
                            color: AppColors.textMuted,
                          ),
                        ),
                      )
                    else
                      _QuotaGrid(
                        quotas: account.quotas,
                        quotaColor: _quotaColor,
                        formatReset: _formatReset,
                      ),
                  ],
                ),
              );
            },
          ),
          const SizedBox(height: 10),
          Row(
            children: [
              GestureDetector(
                onTap: onProxy,
                child: Container(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 8,
                    vertical: 4,
                  ),
                  decoration: BoxDecoration(
                    color: hasOwnProxy
                        ? AppColors.accent.withValues(alpha: 0.14)
                        : AppColors.bubbleFill,
                    borderRadius: BorderRadius.circular(8),
                    border: Border.all(
                      color: hasOwnProxy
                          ? AppColors.accent.withValues(alpha: 0.45)
                          : AppColors.partBorder,
                      width: 0.75,
                    ),
                  ),
                  child: Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Icon(
                        Icons.shield_outlined,
                        size: 13,
                        color: hasOwnProxy
                            ? AppColors.accent
                            : AppColors.textMuted,
                      ),
                      const SizedBox(width: 4),
                      Text(
                        hasOwnProxy
                            ? _shortProxy(account.proxy!)
                            : globalProxy.isNotEmpty
                            ? '继承全局'
                            : '独立代理',
                        style: TextStyle(
                          fontSize: 11.5,
                          fontWeight: hasOwnProxy
                              ? FontWeight.w600
                              : FontWeight.w500,
                          color: hasOwnProxy
                              ? AppColors.accent
                              : AppColors.textMuted,
                        ),
                      ),
                    ],
                  ),
                ),
              ),
              const SizedBox(width: 8),
              Expanded(
                child: Text(
                  account.lastSwitchedAt != null
                      ? '切换 ${_formatTime(account.lastSwitchedAt!)}'
                      : '从未切换',
                  style: TextStyle(fontSize: 11.5, color: AppColors.textFaint),
                  overflow: TextOverflow.ellipsis,
                ),
              ),
            ],
          ),
          const SizedBox(height: 10),
          Row(
            children: [
              if (!isActive)
                BButton(
                  label: '切换',
                  icon: Icons.play_arrow_rounded,
                  primary: true,
                  busy: switching,
                  onPressed: onSwitch,
                )
              else
                Container(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 10,
                    vertical: 7,
                  ),
                  decoration: BoxDecoration(
                    color: AppColors.accent.withValues(alpha: 0.12),
                    borderRadius: BorderRadius.circular(10),
                  ),
                  child: Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Icon(
                        Icons.check_circle_outline_rounded,
                        size: 15,
                        color: AppColors.accent,
                      ),
                      const SizedBox(width: 4),
                      Text(
                        '使用中',
                        style: TextStyle(
                          fontSize: 12.5,
                          fontWeight: FontWeight.w600,
                          color: AppColors.accent,
                        ),
                      ),
                    ],
                  ),
                ),
              const Spacer(),
              IconButton(
                tooltip: '刷新配额',
                visualDensity: VisualDensity.compact,
                icon: refreshing
                    ? SizedBox(
                        width: 16,
                        height: 16,
                        child: CircularProgressIndicator(
                          strokeWidth: 2,
                          color: AppColors.accent,
                        ),
                      )
                    : Icon(
                        Icons.refresh_rounded,
                        size: 19,
                        color: AppColors.textMuted,
                      ),
                onPressed: refreshing ? null : onRefresh,
              ),
              IconButton(
                tooltip: '编辑备注与标签',
                visualDensity: VisualDensity.compact,
                icon: Icon(
                  Icons.edit_note_rounded,
                  size: 20,
                  color: AppColors.textMuted,
                ),
                onPressed: onEdit,
              ),
              IconButton(
                tooltip: '删除账号',
                visualDensity: VisualDensity.compact,
                icon: Icon(
                  Icons.delete_outline_rounded,
                  size: 19,
                  color: AppColors.removed,
                ),
                onPressed: onDelete,
              ),
            ],
          ),
        ],
      ),
    );
  }
}

class _Badge extends StatelessWidget {
  const _Badge({required this.label, required this.color});

  final String label;
  final Color color;

  @override
  Widget build(BuildContext context) => Container(
    padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 2),
    decoration: BoxDecoration(
      color: color.withValues(alpha: MdTheme.dark ? 0.18 : 0.13),
      borderRadius: BorderRadius.circular(7),
      border: Border.all(color: color.withValues(alpha: 0.4), width: 0.6),
    ),
    child: Text(
      label,
      style: TextStyle(
        fontSize: 10.5,
        fontWeight: FontWeight.w700,
        color: color,
      ),
    ),
  );
}

class _QuotaGrid extends StatelessWidget {
  const _QuotaGrid({
    required this.quotas,
    required this.quotaColor,
    required this.formatReset,
  });

  final List<_QuotaTile> quotas;
  final Color Function(int) quotaColor;
  final String Function(DateTime?) formatReset;

  @override
  Widget build(BuildContext context) {
    final rows = <Widget>[];
    for (var i = 0; i < quotas.length; i += 2) {
      final left = quotas[i];
      final right = i + 1 < quotas.length ? quotas[i + 1] : null;
      rows.add(
        Row(
          children: [
            Expanded(child: _tile(left)),
            const SizedBox(width: 6),
            Expanded(child: right != null ? _tile(right) : const SizedBox()),
          ],
        ),
      );
      if (i + 2 < quotas.length) rows.add(const SizedBox(height: 6));
    }
    return Column(children: rows);
  }

  Widget _tile(_QuotaTile q) {
    final pct = q.percentage.clamp(0, 100);
    final color = quotaColor(pct);
    final reset = formatReset(q.resetsAt);
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 9, vertical: 7),
      decoration: BoxDecoration(
        color: AppColors.surfaceRaised,
        borderRadius: BorderRadius.circular(9),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Expanded(
                child: Text(
                  q.label,
                  style: TextStyle(
                    fontSize: 11.5,
                    fontWeight: FontWeight.w500,
                    color: AppColors.text,
                  ),
                  overflow: TextOverflow.ellipsis,
                ),
              ),
              const SizedBox(width: 4),
              Text(
                '$pct%',
                style: TextStyle(
                  fontSize: 11.5,
                  fontWeight: FontWeight.w700,
                  color: color,
                  fontFeatures: const [FontFeature.tabularFigures()],
                ),
              ),
            ],
          ),
          const SizedBox(height: 5),
          ClipRRect(
            borderRadius: BorderRadius.circular(3),
            child: LinearProgressIndicator(
              value: pct / 100,
              minHeight: 4.5,
              backgroundColor: AppColors.partBorder,
              valueColor: AlwaysStoppedAnimation(color),
            ),
          ),
          const SizedBox(height: 4),
          SizedBox(
            height: 14,
            child: reset.isNotEmpty
                ? Text(
                    '重置 $reset',
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(fontSize: 10.5, color: AppColors.textFaint),
                  )
                : const SizedBox.shrink(),
          ),
        ],
      ),
    );
  }
}
