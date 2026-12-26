import 'dart:async';
import 'dart:convert';

import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../link/phone_link.dart';
import 'link_status.dart';
import 'md/md_theme.dart';
import 'widgets.dart';

enum _CbSort { quota, switched, name }

/// Mobile CodeBuddy (ACP) multi-account management page, mirroring
/// [AntigravityPage] over `LinkMethods.codebuddy`.
class CodeBuddyPage extends StatefulWidget {
  const CodeBuddyPage({super.key, required this.link});

  final PhoneLink link;

  @override
  State<CodeBuddyPage> createState() => _CodeBuddyPageState();
}

class _CodeBuddyPageState extends State<CodeBuddyPage> {
  final _searchController = TextEditingController();

  bool _loading = true;
  bool _refreshingAll = false;
  bool _togglingEnabled = false;
  bool _maskNames = false;
  String? _error;
  String? _switchingId;
  final Set<String> _refreshingIds = {};

  bool _enabled = false;
  String? _activeId;
  String _globalProxy = '';
  bool _autoCheckinEnabled = false;
  int _autoCheckinHour = 9;
  int _autoCheckinMinute = 0;
  String _rotationMode = 'off';
  List<Map<String, Object?>> _models = const [];
  List<Map<String, Object?>> _accounts = const [];

  String get _autoCheckinTimeLabel =>
      '${_autoCheckinHour.toString().padLeft(2, '0')}:'
      '${_autoCheckinMinute.toString().padLeft(2, '0')}';

  String? _filterVariant; // null, 'cn', 'ai'
  String? _filterTag;
  _CbSort _sort = _CbSort.quota;

  @override
  void initState() {
    super.initState();
    unawaited(_load());
  }

  @override
  void dispose() {
    _searchController.dispose();
    super.dispose();
  }

  void _applyState(Map<String, Object?> state) {
    _enabled = state['enabled'] == true;
    _activeId = state['activeId'] as String?;
    _globalProxy = (state['globalProxy'] as String?) ?? '';
    _autoCheckinEnabled = state['autoCheckinEnabled'] == true;
    final rawMode = state['rotationMode'] as String?;
    if (rawMode == 'off' ||
        rawMode == 'onQuotaExhausted' ||
        rawMode == 'random' ||
        rawMode == 'roundRobin') {
      _rotationMode = rawMode!;
    } else {
      _rotationMode = state['autoRotateOnQuotaExhausted'] == true
          ? 'onQuotaExhausted'
          : 'off';
    }
    if (state['autoCheckinHour'] is num) {
      _autoCheckinHour = (state['autoCheckinHour'] as num).toInt().clamp(0, 23);
    }
    if (state['autoCheckinMinute'] is num) {
      _autoCheckinMinute = (state['autoCheckinMinute'] as num).toInt().clamp(
        0,
        59,
      );
    }
    _models = [
      for (final item in (state['models'] as List?) ?? const [])
        if (item is Map) item.cast<String, Object?>(),
    ];
    _accounts = [
      for (final item in (state['accounts'] as List?) ?? const [])
        if (item is Map) item.cast<String, Object?>(),
    ];
  }

  Future<void> _load({bool silent = false}) async {
    if (!silent) {
      setState(() {
        _loading = true;
        _error = null;
      });
    }
    try {
      final res = await widget.link.codebuddy({'action': 'state'});
      if (!mounted) return;
      setState(() {
        _applyState(res);
        _loading = false;
        _error = null;
      });
    } on Object catch (error) {
      if (!mounted) return;
      if (silent) {
        showBToast(context, '刷新失败：$error', isError: true);
      } else {
        setState(() {
          _error = '$error';
          _loading = false;
        });
      }
    }
  }

  Future<void> _setEnabled(bool value) async {
    if (_togglingEnabled) return;
    setState(() => _togglingEnabled = true);
    try {
      final res = await widget.link.codebuddy({
        'action': 'setEnabled',
        'enabled': value,
      });
      if (!mounted) return;
      if (res['state'] case final Map state) {
        setState(() => _applyState(state.cast<String, Object?>()));
      }
    } on Object catch (error) {
      if (mounted) showBToast(context, '操作失败：$error', isError: true);
    } finally {
      if (mounted) setState(() => _togglingEnabled = false);
    }
  }

  Future<void> _updateAutoCheckin({
    bool? enabled,
    int? hour,
    int? minute,
  }) async {
    try {
      final res = await widget.link.codebuddy({
        'action': 'setAutoCheckin',
        'enabled': ?enabled,
        'hour': ?hour,
        'minute': ?minute,
      });
      if (!mounted) return;
      if (res['state'] case final Map state) {
        setState(() => _applyState(state.cast<String, Object?>()));
      }
      showBToast(
        context,
        _autoCheckinEnabled
            ? '已设置每日 $_autoCheckinTimeLabel 自动签到'
            : '已关闭每日自动签到',
      );
    } on Object catch (error) {
      if (mounted) showBToast(context, '设置失败：$error', isError: true);
    }
  }

  static const List<({String id, String label, String desc})> _rotationModes = [
    (id: 'off', label: '固定账号', desc: '始终使用当前选中的账号，不自动切换'),
    (
      id: 'onQuotaExhausted',
      label: '限额切换',
      desc: '积分耗尽或触发限额时自动切换至可用账号并重试',
    ),
    (
      id: 'random',
      label: '随机轮询',
      desc: '每次请求随机选取可用账号，遇限额自动换号重试',
    ),
    (
      id: 'roundRobin',
      label: '顺序轮询',
      desc: '每次请求按顺序轮流切换可用账号，遇限额自动换号重试',
    ),
  ];

  String get _rotationModeDescription => _rotationModes
      .firstWhere(
        (m) => m.id == _rotationMode,
        orElse: () => _rotationModes.first,
      )
      .desc;

  Future<void> _setRotationMode(String mode) async {
    if (_rotationMode == mode) return;
    try {
      final res = await widget.link.codebuddy({
        'action': 'setRotationMode',
        'mode': mode,
      });
      if (!mounted) return;
      if (res['state'] case final Map state) {
        setState(() => _applyState(state.cast<String, Object?>()));
      } else {
        setState(() => _rotationMode = mode);
      }
      final label = _rotationModes
          .firstWhere((m) => m.id == _rotationMode, orElse: () => _rotationModes.first)
          .label;
      showBToast(context, '已切换账号策略：$label');
    } on Object catch (error) {
      if (mounted) showBToast(context, '设置失败：$error', isError: true);
    }
  }

  Future<void> _pickAutoCheckinTime() async {
    final picked = await showTimePicker(
      context: context,
      initialTime: TimeOfDay(
        hour: _autoCheckinHour,
        minute: _autoCheckinMinute,
      ),
    );
    if (picked == null || !mounted) return;
    await _updateAutoCheckin(
      enabled: true,
      hour: picked.hour,
      minute: picked.minute,
    );
  }

  Future<void> _refreshAll() async {
    if (_refreshingAll || _accounts.isEmpty) return;
    setState(() => _refreshingAll = true);
    try {
      final res = await widget.link.codebuddy({'action': 'refreshQuota'});
      if (!mounted) return;
      if (res['state'] case final Map state) {
        setState(() => _applyState(state.cast<String, Object?>()));
      }
      showBToast(context, '已刷新全部积分额度');
    } on Object catch (error) {
      if (mounted) showBToast(context, '刷新失败：$error', isError: true);
    } finally {
      if (mounted) setState(() => _refreshingAll = false);
    }
  }

  Future<void> _refreshOne(Map<String, Object?> acc) async {
    final id = '${acc['id'] ?? ''}';
    if (_refreshingIds.contains(id)) return;
    setState(() => _refreshingIds.add(id));
    try {
      final res = await widget.link.codebuddy({
        'action': 'refreshQuota',
        'id': id,
      });
      if (!mounted) return;
      if (res['state'] case final Map state) {
        setState(() => _applyState(state.cast<String, Object?>()));
      }
    } on Object catch (error) {
      if (mounted) showBToast(context, '刷新失败：$error', isError: true);
    } finally {
      if (mounted) setState(() => _refreshingIds.remove(id));
    }
  }

  Future<void> _refreshTokenOne(Map<String, Object?> acc) async {
    final id = '${acc['id'] ?? ''}';
    if (_refreshingIds.contains(id)) return;
    setState(() => _refreshingIds.add(id));
    try {
      final res = await widget.link.codebuddy({
        'action': 'refreshToken',
        'id': id,
      });
      if (!mounted) return;
      if (res['state'] case final Map state) {
        setState(() => _applyState(state.cast<String, Object?>()));
      }
      final refreshed = (res['refreshed'] as num?)?.toInt() ?? 0;
      showBToast(
        context,
        refreshed > 0 ? 'Token 刷新成功' : '刷新失败（可能缺少 refresh_token 或已过期）',
        isError: refreshed == 0,
      );
    } on Object catch (error) {
      if (mounted) showBToast(context, '刷新 Token 失败：$error', isError: true);
    } finally {
      if (mounted) setState(() => _refreshingIds.remove(id));
    }
  }

  Future<void> _checkinOne(Map<String, Object?> acc) async {
    final id = '${acc['id'] ?? ''}';
    if (id.isEmpty) return;
    try {
      final res = await widget.link.codebuddy({
        'action': 'checkin',
        'id': id,
      });
      if (!mounted) return;
      if (res['state'] case final Map state) {
        setState(() => _applyState(state.cast<String, Object?>()));
      }
      showBToast(context, (res['message'] as String?) ?? '签到完成');
    } on Object catch (error) {
      if (mounted) showBToast(context, '签到失败：$error', isError: true);
    }
  }

  Future<void> _switchAccount(Map<String, Object?> acc) async {
    final id = '${acc['id'] ?? ''}';
    if (_switchingId != null || id == _activeId) return;
    setState(() => _switchingId = id);
    try {
      final res = await widget.link.codebuddy({'action': 'switch', 'id': id});
      if (!mounted) return;
      if (res['state'] case final Map state) {
        setState(() => _applyState(state.cast<String, Object?>()));
      }
      showBToast(context, '已切换到 ${acc['displayName'] ?? id}');
    } on Object catch (error) {
      if (mounted) showBToast(context, '切换失败：$error', isError: true);
    } finally {
      if (mounted) setState(() => _switchingId = null);
    }
  }

  Future<void> _removeAccount(Map<String, Object?> acc) async {
    final id = '${acc['id'] ?? ''}';
    final name = '${acc['displayName'] ?? id}';
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('删除账号'),
        content: Text('确定删除 CodeBuddy 账号「$name」吗？'),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(ctx).pop(false),
            child: const Text('取消'),
          ),
          FilledButton(
            onPressed: () => Navigator.of(ctx).pop(true),
            child: const Text('删除'),
          ),
        ],
      ),
    );
    if (confirmed != true || !mounted) return;
    try {
      final res = await widget.link.codebuddy({'action': 'remove', 'id': id});
      if (!mounted) return;
      if (res['state'] case final Map state) {
        setState(() => _applyState(state.cast<String, Object?>()));
      }
      showBToast(context, '已删除 $name');
    } on Object catch (error) {
      if (mounted) showBToast(context, '删除失败：$error', isError: true);
    }
  }

  List<Map<String, Object?>> get _filteredAccounts {
    final needle = _searchController.text.trim().toLowerCase();
    final list = [
      for (final acc in _accounts)
        if (_matches(acc, needle)) acc,
    ];
    list.sort((a, b) {
      switch (_sort) {
        case _CbSort.quota:
          final remA = ((a['quota'] as Map?)?['remaining'] as num?) ?? -1;
          final remB = ((b['quota'] as Map?)?['remaining'] as num?) ?? -1;
          final byRem = remB.compareTo(remA);
          if (byRem != 0) return byRem;
          final qa = ((a['quota'] as Map?)?['percentRemaining'] as num?) ?? -1;
          final qb = ((b['quota'] as Map?)?['percentRemaining'] as num?) ?? -1;
          return qb.compareTo(qa);
        case _CbSort.switched:
          final ta = (a['lastSwitchedAt'] as num?) ?? 0;
          final tb = (b['lastSwitchedAt'] as num?) ?? 0;
          return tb.compareTo(ta);
        case _CbSort.name:
          return '${a['displayName'] ?? ''}'.toLowerCase().compareTo(
            '${b['displayName'] ?? ''}'.toLowerCase(),
          );
      }
    });
    return list;
  }

  bool _matches(Map<String, Object?> acc, String needle) {
    if (_filterVariant != null && acc['variant'] != _filterVariant) {
      return false;
    }
    final tags = [
      for (final t in (acc['tags'] as List?) ?? const [])
        if (t is String) t,
    ];
    if (_filterTag != null && !tags.contains(_filterTag)) return false;
    if (needle.isEmpty) return true;
    final text = [
      acc['displayName'] ?? '',
      acc['email'] ?? '',
      acc['uid'] ?? '',
      acc['note'] ?? '',
      ...tags,
    ].join(' ').toLowerCase();
    return text.contains(needle);
  }

  String _mask(String raw) {
    if (!_maskNames || raw.length <= 4) return raw;
    final at = raw.indexOf('@');
    if (at > 2) return '${raw.substring(0, 2)}***${raw.substring(at)}';
    return '${raw.substring(0, 2)}***${raw.substring(raw.length - 2)}';
  }

  @override
  Widget build(BuildContext context) {
    final filtered = _filteredAccounts;
    return Scaffold(
      appBar: AppBar(
        title: const Text('CodeBuddy 多账号'),
        actions: [
          IconButton(
            tooltip: _maskNames ? '显示名称' : '隐藏名称',
            icon: Icon(
              _maskNames
                  ? Icons.visibility_off_outlined
                  : Icons.visibility_outlined,
              size: 20,
            ),
            onPressed: () => setState(() => _maskNames = !_maskNames),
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
            tooltip: '全局代理设置',
            icon: const Icon(Icons.tune_rounded, size: 20),
            onPressed: _loading ? null : _showGlobalSettingsSheet,
          ),
          IconButton(
            tooltip: '导入 / OAuth 登录 / 导出',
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
                        title: '无法加载 CodeBuddy 状态',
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
                              icon: Icons.code_rounded,
                              title: '还没有 CodeBuddy 账号',
                              subtitle: '点击右上角 + 通过 OAuth 授权或导入 workbuddy-switch JSON。',
                              actionLabel: '导入 JSON',
                              onAction: _showImportSheet,
                            ),
                          )
                        else if (filtered.isEmpty)
                          Padding(
                            padding: const EdgeInsets.only(top: 32),
                            child: BEmptyState(
                              icon: Icons.search_off_rounded,
                              title: '没有匹配的账号',
                              subtitle: '尝试清除搜索关键词或切换筛选条件。',
                            ),
                          )
                        else
                          for (final acc in filtered)
                            Padding(
                              padding: const EdgeInsets.only(bottom: 12),
                              child: _CodeBuddyAccountCard(
                                account: acc,
                                isActive: acc['id'] == _activeId,
                                maskedName: _mask('${acc['displayName'] ?? ''}'),
                                globalProxy: _globalProxy,
                                refreshing: _refreshingIds.contains(acc['id']),
                                switching: _switchingId == acc['id'],
                                onSwitch: () => _switchAccount(acc),
                                onRefresh: () => _refreshOne(acc),
                                onRefreshToken: () => _refreshTokenOne(acc),
                                onCheckin: () => _checkinOne(acc),
                                onEdit: () => _showEditAccountSheet(acc),
                                onProxy: () => _showAccountProxySheet(acc),
                                onDelete: () => _removeAccount(acc),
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

  Widget _buildEnableAndModelsCard() {
    final enabledCount = _models.where((m) => m['enabled'] == true).length;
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
                      '启用 CodeBuddy',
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
                  Icon(Icons.tune_rounded, size: 16, color: AppColors.textMuted),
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
                        : '$enabledCount/${_models.length} 已启用',
                    style: TextStyle(fontSize: 12, color: AppColors.textMuted),
                  ),
                  const SizedBox(width: 4),
                  Icon(
                    Icons.chevron_right_rounded,
                    size: 18,
                    color: AppColors.textMuted,
                  ),
                ],
              ),
            ),
          ),
          Divider(height: 1, color: AppColors.partBorder),
          InkWell(
            onTap: _pickAutoCheckinTime,
            borderRadius: BorderRadius.circular(10),
            child: Padding(
              padding: const EdgeInsets.symmetric(vertical: 6),
              child: Row(
                children: [
                  Icon(
                    Icons.schedule_rounded,
                    size: 16,
                    color: AppColors.textMuted,
                  ),
                  const SizedBox(width: 8),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          '每日自动签到',
                          style: TextStyle(
                            fontSize: 13,
                            fontWeight: FontWeight.w500,
                            color: AppColors.textPrimary,
                          ),
                        ),
                        Text(
                          _autoCheckinEnabled
                              ? '每天 $_autoCheckinTimeLabel 自动签到 · 点击改时间'
                              : '已关闭 · 点击设置时间',
                          style: TextStyle(
                            fontSize: 11,
                            color: _autoCheckinEnabled
                                ? AppColors.added
                                : AppColors.textMuted,
                          ),
                        ),
                      ],
                    ),
                  ),
                  Switch.adaptive(
                    value: _autoCheckinEnabled,
                    onChanged: (v) => _updateAutoCheckin(enabled: v),
                  ),
                ],
              ),
            ),
          ),
          Divider(height: 12, color: AppColors.partBorder),
          Padding(
            padding: const EdgeInsets.symmetric(vertical: 4),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Row(
                  children: [
                    Icon(
                      Icons.swap_horiz_rounded,
                      size: 16,
                      color: AppColors.textMuted,
                    ),
                    const SizedBox(width: 8),
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(
                            '账号轮询策略',
                            style: TextStyle(
                              fontSize: 13,
                              fontWeight: FontWeight.w500,
                              color: AppColors.textPrimary,
                            ),
                          ),
                          Text(
                            _rotationModeDescription,
                            style: TextStyle(
                              fontSize: 11,
                              color: _rotationMode != 'off'
                                  ? AppColors.added
                                  : AppColors.textMuted,
                            ),
                          ),
                        ],
                      ),
                    ),
                  ],
                ),
                const SizedBox(height: 8),
                Wrap(
                  spacing: 6,
                  runSpacing: 6,
                  children: [
                    for (final m in _rotationModes)
                      GestureDetector(
                        onTap: () => unawaited(_setRotationMode(m.id)),
                        child: Container(
                          padding: const EdgeInsets.symmetric(
                            horizontal: 10,
                            vertical: 5,
                          ),
                          decoration: BoxDecoration(
                            color: _rotationMode == m.id
                                ? AppColors.accent.withValues(alpha: 0.16)
                                : AppColors.surfaceRaised,
                            borderRadius: BorderRadius.circular(14),
                            border: Border.all(
                              color: _rotationMode == m.id
                                  ? AppColors.accent
                                  : AppColors.partBorder,
                            ),
                          ),
                          child: Text(
                            m.label,
                            style: TextStyle(
                              fontSize: 11,
                              fontWeight: _rotationMode == m.id
                                  ? FontWeight.w600
                                  : FontWeight.w500,
                              color: _rotationMode == m.id
                                  ? AppColors.accent
                                  : AppColors.textMuted,
                            ),
                          ),
                        ),
                      ),
                  ],
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildSummaryBar() {
    final cnCount = _accounts.where((a) => a['variant'] != 'ai').length;
    final aiCount = _accounts.where((a) => a['variant'] == 'ai').length;
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
      decoration: BoxDecoration(
        color: AppColors.surfaceRaised,
        borderRadius: BorderRadius.circular(12),
        border: Border.all(color: AppColors.partBorder, width: 0.6),
      ),
      child: Row(
        children: [
          Text(
            '共 ${_accounts.length} 个账号',
            style: TextStyle(
              fontSize: 12.5,
              fontWeight: FontWeight.w600,
              color: AppColors.textPrimary,
            ),
          ),
          const SizedBox(width: 10),
          Text(
            '国内版 $cnCount · 国际版 $aiCount',
            style: TextStyle(fontSize: 12, color: AppColors.textMuted),
          ),
          const Spacer(),
          if (_accounts.any((a) => a['variant'] != 'ai'))
            TextButton.icon(
              onPressed: _refreshingAll
                  ? null
                  : () async {
                      try {
                        final res = await widget.link.codebuddy({
                          'action': 'checkin',
                        });
                        if (!mounted) return;
                        if (res['state'] case final Map state) {
                          setState(
                            () => _applyState(state.cast<String, Object?>()),
                          );
                        }
                        showBToast(
                          context,
                          '签到完成：新签到 ${res['checkedIn'] ?? 0} 个，已签到 ${res['already'] ?? 0} 个',
                        );
                      } on Object catch (error) {
                        if (mounted) {
                          showBToast(context, '签到失败：$error', isError: true);
                        }
                      }
                    },
              icon: const Icon(Icons.event_available_rounded, size: 15),
              label: const Text('一键签到', style: TextStyle(fontSize: 12)),
            ),
          if (_globalProxy.isNotEmpty)
            Icon(Icons.shield_outlined, size: 15, color: AppColors.accent),
        ],
      ),
    );
  }

  Widget _buildSearchAndFilters() {
    final allTags = <String>{
      for (final acc in _accounts)
        for (final t in (acc['tags'] as List?) ?? const [])
          if (t is String) t,
    }.toList()..sort();

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        TextField(
          controller: _searchController,
          onChanged: (_) => setState(() {}),
          decoration: InputDecoration(
            hintText: '搜索名称、邮箱、备注、标签…',
            prefixIcon: const Icon(Icons.search_rounded, size: 18),
            isDense: true,
            filled: true,
            fillColor: AppColors.surfaceRaised,
            border: OutlineInputBorder(
              borderRadius: BorderRadius.circular(12),
              borderSide: BorderSide(color: AppColors.partBorder),
            ),
            enabledBorder: OutlineInputBorder(
              borderRadius: BorderRadius.circular(12),
              borderSide: BorderSide(color: AppColors.partBorder),
            ),
          ),
        ),
        const SizedBox(height: 8),
        SingleChildScrollView(
          scrollDirection: Axis.horizontal,
          child: Row(
            children: [
              _FilterChipPill(
                label: '全部',
                selected: _filterVariant == null && _filterTag == null,
                onTap: () => setState(() {
                  _filterVariant = null;
                  _filterTag = null;
                }),
              ),
              const SizedBox(width: 6),
              _FilterChipPill(
                label: '国内版 CN',
                selected: _filterVariant == 'cn',
                onTap: () => setState(
                  () => _filterVariant = _filterVariant == 'cn' ? null : 'cn',
                ),
              ),
              const SizedBox(width: 6),
              _FilterChipPill(
                label: '国际版 AI',
                selected: _filterVariant == 'ai',
                onTap: () => setState(
                  () => _filterVariant == 'ai' ? null : 'ai',
                ),
              ),
              for (final tag in allTags) ...[
                const SizedBox(width: 6),
                _FilterChipPill(
                  label: '#$tag',
                  selected: _filterTag == tag,
                  onTap: () => setState(
                    () => _filterTag = _filterTag == tag ? null : tag,
                  ),
                ),
              ],
              const SizedBox(width: 10),
              _FilterChipPill(
                label: switch (_sort) {
                  _CbSort.quota => '按配额',
                  _CbSort.switched => '按切换',
                  _CbSort.name => '按名称',
                },
                selected: true,
                onTap: () => setState(() {
                  _sort = _CbSort.values[(_sort.index + 1) % _CbSort.values.length];
                }),
              ),
            ],
          ),
        ),
      ],
    );
  }

  ({String label, bool isFree})? _modelMultiplierInfo(
    Map<String, Object?> model,
  ) {
    final desc = '${model['description'] ?? ''}'.trim();
    if (desc.isEmpty) return null;
    final match = RegExp(
      r'x\s*(\d+(?:\.\d+)?)',
      caseSensitive: false,
    ).firstMatch(desc);
    if (match == null) return null;
    final numVal = double.tryParse(match.group(1)!);
    if (numVal == null) return null;
    if (numVal == 0) return (label: '0x 免费', isFree: true);
    final formatted = numVal == numVal.truncateToDouble()
        ? numVal.toInt().toString()
        : numVal.toString();
    return (label: '${formatted}x', isFree: false);
  }

  void _showModelsConfigSheet() {
    var refreshing = false;
    var installing = false;
    unawaited(
      showModalBottomSheet<void>(
        context: context,
        isScrollControlled: true,
        builder: (sheetCtx) => StatefulBuilder(
          builder: (sheetCtx, setSheetState) => SafeArea(
            child: SizedBox(
              height: MediaQuery.of(sheetCtx).size.height * 0.65,
              child: Column(
                children: [
                  Padding(
                    padding: const EdgeInsets.fromLTRB(16, 12, 12, 8),
                    child: Row(
                      children: [
                        const Text(
                          'CodeBuddy 模型配置',
                          style: TextStyle(
                            fontSize: 16,
                            fontWeight: FontWeight.w600,
                          ),
                        ),
                        const Spacer(),
                        TextButton.icon(
                          onPressed: installing || refreshing
                              ? null
                              : () async {
                                  setSheetState(() => installing = true);
                                  try {
                                    final res = await widget.link.codebuddy({
                                      'action': 'installCli',
                                    });
                                    if (res['state'] case final Map state) {
                                      setState(
                                        () => _applyState(
                                          state.cast<String, Object?>(),
                                        ),
                                      );
                                    }
                                    final msg = res['message'] as String?;
                                    if (msg != null &&
                                        msg.isNotEmpty &&
                                        mounted) {
                                      showBToast(context, msg);
                                    }
                                    if (sheetCtx.mounted) setSheetState(() {});
                                  } on Object catch (e) {
                                    if (mounted) {
                                      showBToast(context, '安装 CLI 失败：$e');
                                    }
                                  } finally {
                                    if (sheetCtx.mounted) {
                                      setSheetState(() => installing = false);
                                    }
                                  }
                                },
                          icon: const Icon(Icons.download_rounded, size: 16),
                          label: Text(installing ? '安装中…' : '安装 CLI'),
                        ),
                        TextButton.icon(
                          onPressed: refreshing || installing
                              ? null
                              : () async {
                                  setSheetState(() => refreshing = true);
                                  try {
                                    final res = await widget.link.codebuddy({
                                      'action': 'refreshModels',
                                    });
                                    if (res['state'] case final Map state) {
                                      setState(
                                        () => _applyState(
                                          state.cast<String, Object?>(),
                                        ),
                                      );
                                    }
                                    if (sheetCtx.mounted) setSheetState(() {});
                                  } finally {
                                    if (sheetCtx.mounted) {
                                      setSheetState(() => refreshing = false);
                                    }
                                  }
                                },
                          icon: const Icon(Icons.refresh_rounded, size: 16),
                          label: Text(refreshing ? '拉取中…' : '刷新模型'),
                        ),
                      ],
                    ),
                  ),
                  const Divider(height: 1),
                  Expanded(
                    child: _models.isEmpty
                        ? const Center(child: Text('暂无模型，请点击右上角「刷新模型」'))
                        : ListView(
                            children: [
                              for (final m in _models)
                                () {
                                  final mult = _modelMultiplierInfo(m);
                                  final scheme = Theme.of(sheetCtx).colorScheme;
                                  return SwitchListTile(
                                    title: Row(
                                      children: [
                                        Expanded(
                                          child: Text(
                                            '${m['label'] ?? m['id']}',
                                            overflow: TextOverflow.ellipsis,
                                          ),
                                        ),
                                        if (mult != null) ...[
                                          const SizedBox(width: 8),
                                          Container(
                                            padding: const EdgeInsets.symmetric(
                                              horizontal: 8,
                                              vertical: 2,
                                            ),
                                            decoration: BoxDecoration(
                                              color: (mult.isFree
                                                      ? Colors.green
                                                      : scheme.primary)
                                                  .withValues(alpha: 0.14),
                                              borderRadius:
                                                  BorderRadius.circular(999),
                                              border: Border.all(
                                                color: (mult.isFree
                                                        ? Colors.green
                                                        : scheme.primary)
                                                    .withValues(alpha: 0.45),
                                              ),
                                            ),
                                            child: Text(
                                              mult.label,
                                              style: TextStyle(
                                                fontSize: 11,
                                                fontWeight: FontWeight.w600,
                                                color: mult.isFree
                                                    ? Colors.green
                                                    : scheme.primary,
                                              ),
                                            ),
                                          ),
                                        ],
                                      ],
                                    ),
                                    subtitle: Text('${m['id']}'),
                                    value: m['enabled'] == true,
                                    onChanged: (v) async {
                                      final res = await widget.link.codebuddy({
                                        'action': 'toggleModel',
                                        'modelId': m['id'],
                                        'enabled': v,
                                      });
                                      if (res['state'] case final Map state) {
                                        setState(
                                          () => _applyState(
                                            state.cast<String, Object?>(),
                                          ),
                                        );
                                      }
                                      if (sheetCtx.mounted) setSheetState(() {});
                                    },
                                  );
                                }(),
                            ],
                          ),
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }

  void _showAddMenu() {
    unawaited(
      showModalBottomSheet<void>(
        context: context,
        builder: (ctx) => SafeArea(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              ListTile(
                leading: const Icon(Icons.qr_code_2_rounded),
                title: const Text('国内版 OAuth 授权登录'),
                onTap: () {
                  Navigator.of(ctx).pop();
                  unawaited(_startOAuth('cn'));
                },
              ),
              ListTile(
                leading: const Icon(Icons.public_rounded),
                title: const Text('国际版 OAuth 授权登录'),
                onTap: () {
                  Navigator.of(ctx).pop();
                  unawaited(_startOAuth('ai'));
                },
              ),
              ListTile(
                leading: const Icon(Icons.file_upload_outlined),
                title: const Text('导入 workbuddy-switch JSON'),
                onTap: () {
                  Navigator.of(ctx).pop();
                  _showImportSheet();
                },
              ),
              if (_accounts.isNotEmpty)
                ListTile(
                  leading: const Icon(Icons.copy_rounded),
                  title: const Text('导出全部账号 JSON'),
                  onTap: () {
                    Navigator.of(ctx).pop();
                    unawaited(_exportJson());
                  },
                ),
            ],
          ),
        ),
      ),
    );
  }

  void _showImportSheet() {
    final controller = TextEditingController();
    var busy = false;
    unawaited(
      showDialog<void>(
        context: context,
        builder: (ctx) => StatefulBuilder(
          builder: (ctx, setDialogState) => AlertDialog(
            title: Row(
              children: [
                const Expanded(child: Text('导入 CodeBuddy JSON')),
                TextButton.icon(
                  onPressed: busy
                      ? null
                      : () async {
                          try {
                            final files = await FilePicker.pickFiles(
                              type: FileType.custom,
                              allowedExtensions: const ['json', 'txt'],
                            );
                            if (files.isEmpty) return;
                            setDialogState(() => busy = true);
                            var imported = 0;
                            Map<String, Object?>? lastState;
                            for (final f in files) {
                              final text = utf8.decode(await f.readAsBytes());
                              if (text.trim().isEmpty) continue;
                              final res = await widget.link.codebuddy({
                                'action': 'importJson',
                                'json': text,
                              });
                              imported +=
                                  (res['imported'] as num?)?.toInt() ?? 0;
                              if (res['state'] case final Map state) {
                                lastState = state.cast<String, Object?>();
                              }
                            }
                            if (ctx.mounted) Navigator.of(ctx).pop();
                            if (!mounted) return;
                            if (lastState != null) {
                              setState(() => _applyState(lastState!));
                            }
                            showBToast(context, '导入完成：新增/更新 $imported 个');
                          } on Object catch (error) {
                            if (mounted) {
                              showBToast(context, '导入失败：$error', isError: true);
                            }
                            setDialogState(() => busy = false);
                          }
                        },
                  icon: const Icon(Icons.upload_file_rounded, size: 16),
                  label: const Text('选文件'),
                ),
              ],
            ),
            content: TextField(
              controller: controller,
              maxLines: 6,
              decoration: const InputDecoration(
                hintText: '选择本地 JSON 文件（支持多选）或粘贴 JSON 数组',
                border: OutlineInputBorder(),
              ),
            ),
            actions: [
              TextButton(
                onPressed: busy ? null : () => Navigator.of(ctx).pop(),
                child: const Text('取消'),
              ),
              FilledButton(
                onPressed: busy
                    ? null
                    : () async {
                        final text = controller.text.trim();
                        Navigator.of(ctx).pop();
                        if (text.isEmpty) return;
                        try {
                          final res = await widget.link.codebuddy({
                            'action': 'importJson',
                            'json': text,
                          });
                          if (!mounted) return;
                          if (res['state'] case final Map state) {
                            setState(
                              () => _applyState(state.cast<String, Object?>()),
                            );
                          }
                          showBToast(
                            context,
                            '导入完成：新增/更新 ${res['imported']} 个',
                          );
                        } on Object catch (error) {
                          if (mounted) {
                            showBToast(context, '导入失败：$error', isError: true);
                          }
                        }
                      },
                child: const Text('导入'),
              ),
            ],
          ),
        ),
      ).whenComplete(controller.dispose),
    );
  }

  Future<void> _exportJson() async {
    try {
      final res = await widget.link.codebuddy({'action': 'export'});
      await Clipboard.setData(ClipboardData(text: res['json'] as String? ?? '[]'));
      if (mounted) showBToast(context, '已复制账号 JSON 到剪贴板');
    } on Object catch (error) {
      if (mounted) showBToast(context, '导出失败：$error', isError: true);
    }
  }

  Future<void> _startOAuth(String variant) async {
    try {
      final started = await widget.link.codebuddy({
        'action': 'oauthStart',
        'variant': variant,
      });
      if (!mounted) return;
      final loginId = started['loginId'] as String?;
      final uri = started['verificationUri'] as String?;
      if (loginId == null || uri == null) {
        showBToast(context, '获取授权链接失败', isError: true);
        return;
      }
      final state = await showDialog<Map<String, Object?>>(
        context: context,
        builder: (_) => _MobileOAuthDialog(
          link: widget.link,
          loginId: loginId,
          verificationUri: uri,
          variantLabel: variant == 'ai' ? '国际版 AI' : '国内版 CN',
        ),
      );
      if (state != null && mounted) {
        setState(() => _applyState(state));
        showBToast(context, 'OAuth 登录成功');
      }
    } on Object catch (error) {
      if (mounted) showBToast(context, '发起登录失败：$error', isError: true);
    }
  }

  void _showGlobalSettingsSheet() {
    final controller = TextEditingController(text: _globalProxy);
    unawaited(
      showDialog<void>(
        context: context,
        builder: (ctx) => AlertDialog(
          title: const Text('CodeBuddy 全局代理'),
          content: TextField(
            controller: controller,
            decoration: const InputDecoration(
              hintText: 'http://127.0.0.1:7890（留空清除）',
              border: OutlineInputBorder(),
            ),
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.of(ctx).pop(),
              child: const Text('取消'),
            ),
            FilledButton(
              onPressed: () async {
                final proxy = controller.text;
                Navigator.of(ctx).pop();
                final res = await widget.link.codebuddy({
                  'action': 'setGlobalProxy',
                  'proxy': proxy,
                });
                if (!mounted) return;
                if (res['state'] case final Map state) {
                  setState(() => _applyState(state.cast<String, Object?>()));
                }
                showBToast(context, '已保存全局代理');
              },
              child: const Text('保存'),
            ),
          ],
        ),
      ).whenComplete(controller.dispose),
    );
  }

  void _showAccountProxySheet(Map<String, Object?> acc) {
    final id = '${acc['id'] ?? ''}';
    final controller = TextEditingController(text: '${acc['proxy'] ?? ''}');
    unawaited(
      showDialog<void>(
        context: context,
        builder: (ctx) => AlertDialog(
          title: const Text('设置账号专属代理'),
          content: TextField(
            controller: controller,
            decoration: const InputDecoration(
              hintText: 'http://127.0.0.1:7890（留空清除）',
              border: OutlineInputBorder(),
            ),
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.of(ctx).pop(),
              child: const Text('取消'),
            ),
            FilledButton(
              onPressed: () async {
                final proxy = controller.text;
                Navigator.of(ctx).pop();
                final res = await widget.link.codebuddy({
                  'action': 'updateProxy',
                  'id': id,
                  'proxy': proxy,
                });
                if (!mounted) return;
                if (res['state'] case final Map state) {
                  setState(() => _applyState(state.cast<String, Object?>()));
                }
                showBToast(context, '已更新账号代理');
              },
              child: const Text('保存'),
            ),
          ],
        ),
      ).whenComplete(controller.dispose),
    );
  }

  void _showEditAccountSheet(Map<String, Object?> acc) {
    final id = '${acc['id'] ?? ''}';
    final noteCtrl = TextEditingController(text: '${acc['note'] ?? ''}');
    final tagsCtrl = TextEditingController(
      text: [
        for (final t in (acc['tags'] as List?) ?? const [])
          if (t is String) t,
      ].join(', '),
    );
    unawaited(
      showDialog<void>(
        context: context,
        builder: (ctx) => AlertDialog(
          title: const Text('编辑备注与标签'),
          content: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              TextField(
                controller: tagsCtrl,
                decoration: const InputDecoration(
                  labelText: '标签（逗号分隔）',
                  border: OutlineInputBorder(),
                ),
              ),
              const SizedBox(height: 10),
              TextField(
                controller: noteCtrl,
                maxLines: 2,
                decoration: const InputDecoration(
                  labelText: '备注',
                  border: OutlineInputBorder(),
                ),
              ),
            ],
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.of(ctx).pop(),
              child: const Text('取消'),
            ),
            FilledButton(
              onPressed: () async {
                final note = noteCtrl.text;
                final tags = tagsCtrl.text
                    .split(RegExp(r'[,，]'))
                    .map((s) => s.trim())
                    .where((s) => s.isNotEmpty)
                    .toList();
                Navigator.of(ctx).pop();
                final res = await widget.link.codebuddy({
                  'action': 'updateMeta',
                  'id': id,
                  'note': note,
                  'tags': tags,
                });
                if (!mounted) return;
                if (res['state'] case final Map state) {
                  setState(() => _applyState(state.cast<String, Object?>()));
                }
                showBToast(context, '已保存备注');
              },
              child: const Text('保存'),
            ),
          ],
        ),
      ).whenComplete(() {
        noteCtrl.dispose();
        tagsCtrl.dispose();
      }),
    );
  }
}

class _CodeBuddyAccountCard extends StatelessWidget {
  const _CodeBuddyAccountCard({
    required this.account,
    required this.isActive,
    required this.maskedName,
    required this.globalProxy,
    required this.refreshing,
    required this.switching,
    required this.onSwitch,
    required this.onRefresh,
    required this.onRefreshToken,
    required this.onCheckin,
    required this.onEdit,
    required this.onProxy,
    required this.onDelete,
  });

  final Map<String, Object?> account;
  final bool isActive;
  final String maskedName;
  final String globalProxy;
  final bool refreshing;
  final bool switching;
  final VoidCallback onSwitch;
  final VoidCallback onRefresh;
  final VoidCallback onRefreshToken;
  final VoidCallback onCheckin;
  final VoidCallback onEdit;
  final VoidCallback onProxy;
  final VoidCallback onDelete;

  static Color _quotaColor(int pct) {
    if (pct >= 60) return AppColors.added;
    if (pct >= 30) return AppColors.caution;
    return AppColors.removed;
  }

  static String _fmtNum(num value) {
    final d = value.toDouble();
    if (d == d.roundToDouble()) return d.round().toString();
    final fixed = d.toStringAsFixed(1);
    return fixed.endsWith('.0') ? fixed.substring(0, fixed.length - 2) : fixed;
  }

  static String _formatExpire(int? ms) {
    if (ms == null) return '';
    final dt = DateTime.fromMillisecondsSinceEpoch(ms);
    final diff = dt.difference(DateTime.now());
    if (diff.isNegative) return '已过期';
    if (diff.inDays >= 1) return '${diff.inDays}d ${diff.inHours % 24}h';
    if (diff.inHours >= 1) return '${diff.inHours}h ${diff.inMinutes % 60}m';
    return '${diff.inMinutes}m';
  }

  static String _formatSwitchTime(int? ms) {
    if (ms == null || ms <= 0) return '从未切换';
    final local = DateTime.fromMillisecondsSinceEpoch(ms).toLocal();
    String p2(int v) => v.toString().padLeft(2, '0');
    return '切换 ${p2(local.month)}-${p2(local.day)} ${p2(local.hour)}:${p2(local.minute)}';
  }

  static String _shortProxy(String raw) {
    final stripped = raw.replaceFirst(RegExp(r'^[a-zA-Z0-9+.-]+://'), '');
    final at = stripped.lastIndexOf('@');
    final host = at >= 0 ? stripped.substring(at + 1) : stripped;
    return host.length > 22 ? '${host.substring(0, 20)}…' : host;
  }

  @override
  Widget build(BuildContext context) {
    final isAi = account['variant'] == 'ai';
    final ownProxy = (account['proxy'] as String?)?.trim() ?? '';
    final hasOwnProxy = ownProxy.isNotEmpty;
    final note = (account['note'] as String?) ?? '';
    final tags = [
      for (final t in (account['tags'] as List?) ?? const [])
        if (t is String) t,
    ];
    final quota = (account['quota'] as Map?)?.cast<String, Object?>();
    final packages = [
      for (final p in (quota?['packages'] as List?) ?? const [])
        if (p is Map) p.cast<String, Object?>(),
    ];
    final rawTotal = (quota?['total'] as num?)?.toDouble() ?? 0;
    final rawRemaining = (quota?['remaining'] as num?)?.toDouble() ?? 0;
    final totalCredits = rawTotal > 0
        ? rawTotal
        : packages.fold<double>(
            0,
            (sum, p) => sum + ((p['total'] as num?)?.toDouble() ?? 0),
          );
    final remainingCredits = rawTotal > 0
        ? rawRemaining
        : packages.fold<double>(
            0,
            (sum, p) => sum + ((p['remaining'] as num?)?.toDouble() ?? 0),
          );
    final quotaError = quota?['error'] as String?;
    final hasTotals = quota != null && (totalCredits > 0 || quotaError == null);
    final totalPct = totalCredits <= 0
        ? 0
        : ((remainingCredits / totalCredits) * 100).round().clamp(0, 100);
    final totalColor = hasTotals ? _quotaColor(totalPct) : AppColors.partBorder;
    final switchedMs = (account['lastSwitchedAt'] as num?)?.toInt();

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
              if (account['checkedInToday'] == true) ...[
                const SizedBox(width: 6),
                _Badge(label: '已签到', color: AppColors.added),
              ],
              const SizedBox(width: 6),
              _Badge(
                label: isAi ? 'AI' : 'CN',
                color: isAi ? const Color(0xFF3B82F6) : AppColors.added,
              ),
            ],
          ),
          if (note.isNotEmpty || tags.isNotEmpty) ...[
            const SizedBox(height: 6),
            GestureDetector(
              onTap: onEdit,
              child: Wrap(
                spacing: 6,
                runSpacing: 4,
                crossAxisAlignment: WrapCrossAlignment.center,
                children: [
                  if (note.isNotEmpty)
                    Text(
                      note,
                      style: TextStyle(
                        fontSize: 12,
                        color: AppColors.textMuted,
                      ),
                    ),
                  for (final tag in tags)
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
          // Unified Quota Container: Total Credits Summary + 2x2 Package Grid
          Container(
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
                      '当前总积分',
                      style: TextStyle(
                        fontSize: 11.5,
                        fontWeight: FontWeight.w500,
                        color: AppColors.textMuted,
                      ),
                    ),
                    const Spacer(),
                    Text(
                      hasTotals
                          ? '${_fmtNum(remainingCredits)} / ${_fmtNum(totalCredits)}'
                          : '--',
                      style: TextStyle(
                        fontSize: 13,
                        fontWeight: FontWeight.w700,
                        color: AppColors.textPrimary,
                        fontFeatures: const [FontFeature.tabularFigures()],
                      ),
                    ),
                    if (hasTotals) ...[
                      const SizedBox(width: 6),
                      Text(
                        '$totalPct%',
                        style: TextStyle(
                          fontSize: 11.5,
                          fontWeight: FontWeight.w700,
                          color: totalColor,
                          fontFeatures: const [FontFeature.tabularFigures()],
                        ),
                      ),
                    ],
                  ],
                ),
                const SizedBox(height: 5),
                ClipRRect(
                  borderRadius: BorderRadius.circular(3),
                  child: LinearProgressIndicator(
                    value: hasTotals ? totalPct / 100.0 : 0,
                    minHeight: 4.5,
                    backgroundColor: AppColors.partBorder,
                    valueColor: AlwaysStoppedAnimation(totalColor),
                  ),
                ),
                const SizedBox(height: 8),
                Divider(height: 1, color: AppColors.partBorder),
                const SizedBox(height: 8),
                if (packages.isEmpty)
                  Padding(
                    padding: const EdgeInsets.symmetric(vertical: 8),
                    child: Text(
                      quotaError ?? '暂无积分包明细 · 点击下方刷新获取',
                      textAlign: TextAlign.center,
                      style: TextStyle(
                        fontSize: 12,
                        color: quotaError != null
                            ? AppColors.removed
                            : AppColors.textMuted,
                      ),
                    ),
                  )
                else
                  Column(
                    children: [
                      for (var row = 0; row < packages.length; row += 2) ...[
                        if (row > 0) const SizedBox(height: 6),
                        Row(
                          children: [
                            Expanded(child: _quotaTile(packages[row])),
                            const SizedBox(width: 6),
                            Expanded(
                              child: row + 1 < packages.length
                                  ? _quotaTile(packages[row + 1])
                                  : const SizedBox.shrink(),
                            ),
                          ],
                        ),
                      ],
                    ],
                  ),
              ],
            ),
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
                            ? _shortProxy(ownProxy)
                            : globalProxy.trim().isNotEmpty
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
                  _formatSwitchTime(switchedMs),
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
              if (!isAi)
                IconButton(
                  tooltip: account['checkedInToday'] == true
                      ? '今日已签到'
                      : '每日签到',
                  visualDensity: VisualDensity.compact,
                  icon: Icon(
                    Icons.event_available_rounded,
                    size: 18,
                    color: account['checkedInToday'] == true
                        ? AppColors.added
                        : AppColors.textMuted,
                  ),
                  onPressed: onCheckin,
                ),
              IconButton(
                tooltip: '刷新额度',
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
                tooltip: '刷新 Token',
                visualDensity: VisualDensity.compact,
                icon: Icon(
                  Icons.key_rounded,
                  size: 19,
                  color: AppColors.textMuted,
                ),
                onPressed: refreshing ? null : onRefreshToken,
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

  Widget _quotaTile(Map<String, Object?> pkg) {
    final pct = ((pkg['percentRemaining'] as num?)?.toInt() ?? 0).clamp(0, 100);
    final color = _quotaColor(pct);
    final expire = _formatExpire((pkg['expireAt'] as num?)?.toInt());
    final rem = (pkg['remaining'] as num?) ?? 0;
    final tot = (pkg['total'] as num?) ?? 0;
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
                  '${pkg['name'] ?? '积分包'}',
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    fontSize: 11.5,
                    fontWeight: FontWeight.w500,
                    color: AppColors.text,
                  ),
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
          Row(
            children: [
              Expanded(
                child: Text(
                  '${_fmtNum(rem)}/${_fmtNum(tot)}',
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    fontSize: 10.5,
                    color: AppColors.textFaint,
                    fontFeatures: const [FontFeature.tabularFigures()],
                  ),
                ),
              ),
              if (expire.isNotEmpty)
                Text(
                  expire,
                  style: TextStyle(fontSize: 10, color: AppColors.textFaint),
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

class _FilterChipPill extends StatelessWidget {
  const _FilterChipPill({
    required this.label,
    required this.selected,
    required this.onTap,
  });

  final String label;
  final bool selected;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) => GestureDetector(
    onTap: onTap,
    child: Container(
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 5),
      decoration: BoxDecoration(
        color: selected
            ? AppColors.accent.withValues(alpha: 0.15)
            : AppColors.surfaceRaised,
        borderRadius: BorderRadius.circular(12),
        border: Border.all(
          color: selected ? AppColors.accent : AppColors.partBorder,
          width: 0.8,
        ),
      ),
      child: Text(
        label,
        style: TextStyle(
          fontSize: 12,
          color: selected ? AppColors.accent : AppColors.textMuted,
          fontWeight: selected ? FontWeight.w600 : FontWeight.w400,
        ),
      ),
    ),
  );
}

class _MobileOAuthDialog extends StatefulWidget {
  const _MobileOAuthDialog({
    required this.link,
    required this.loginId,
    required this.verificationUri,
    required this.variantLabel,
  });

  final PhoneLink link;
  final String loginId;
  final String verificationUri;
  final String variantLabel;

  @override
  State<_MobileOAuthDialog> createState() => _MobileOAuthDialogState();
}

class _MobileOAuthDialogState extends State<_MobileOAuthDialog> {
  Timer? _timer;
  bool _polling = false;
  String? _error;

  @override
  void initState() {
    super.initState();
    _timer = Timer.periodic(
      const Duration(seconds: 2),
      (_) => unawaited(_poll()),
    );
  }

  @override
  void dispose() {
    _timer?.cancel();
    super.dispose();
  }

  Future<void> _poll() async {
    if (_polling || !mounted) return;
    _polling = true;
    try {
      final res = await widget.link.codebuddy({
        'action': 'oauthPoll',
        'loginId': widget.loginId,
      });
      if (!mounted) return;
      if (res['done'] == true) {
        _timer?.cancel();
        if (res['error'] case final String err) {
          setState(() => _error = err);
        } else if (res['state'] case final Map state) {
          Navigator.of(context).pop(state.cast<String, Object?>());
        }
      }
    } on Object {
      // Transient link or network error: retry on next tick.
    } finally {
      _polling = false;
    }
  }

  @override
  Widget build(BuildContext context) => AlertDialog(
    title: Text('CodeBuddy OAuth 登录（${widget.variantLabel}）'),
    content: Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        const Text('复制下方授权链接到微信或浏览器中打开完成授权，页面会自动保存账号：'),
        const SizedBox(height: 10),
        SelectableText(
          widget.verificationUri,
          style: const TextStyle(fontSize: 12),
        ),
        if (_error case final err?) ...[
          const SizedBox(height: 10),
          Text(err, style: const TextStyle(color: Colors.red, fontSize: 12)),
        ],
      ],
    ),
    actions: [
      TextButton(
        onPressed: () async {
          await Clipboard.setData(ClipboardData(text: widget.verificationUri));
          if (context.mounted) showBToast(context, '已复制授权链接');
        },
        child: const Text('复制链接'),
      ),
      TextButton(
        onPressed: () => Navigator.of(context).pop(),
        child: const Text('取消'),
      ),
    ],
  );
}
