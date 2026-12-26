import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:path/path.dart' as p;

import '../../ide/ide_button.dart';
import '../../ide/ide_spinning.dart';
import '../../ide/ide_switch.dart';
import '../../kernel/codebuddy/codebuddy_accounts.dart';
import '../../kernel/codebuddy/codebuddy_auto_checkin.dart';
import '../../kernel/codebuddy/codebuddy_checkin.dart';
import '../../kernel/codebuddy/codebuddy_models.dart';
import '../../kernel/codebuddy/codebuddy_oauth.dart';
import '../../kernel/codebuddy/codebuddy_quota.dart';
import '../../link/qr_view.dart';
import '../../models/model_provider.dart';
import '../../models/model_providers.dart';
import '../../theme/app_theme.dart';
import '../../theme/codicons.dart';
import '../../theme/workbench_theme.dart' show themeColors;
import '../../workspace/editor_launcher.dart' show openExternal;
import '../../workspace/window_controls.dart';
import 'account_card_widgets.dart';
import 'model_dialogs.dart';
import 'settings_widgets.dart';

enum _CbSort { quota, switched, name }

/// Settings → CodeBuddy: Antigravity-style multi-account cockpit for
/// CodeBuddy / WorkBuddy, with isolated account directories, 2x2 credit quota
/// grid, dynamic CLI model chips, OAuth QR login, and JSON import/export.
class CodeBuddySettingsPage extends StatefulWidget {
  const CodeBuddySettingsPage({
    super.key,
    required this.providers,
    this.store,
  });

  final ModelProviders providers;
  final CodeBuddyAccountsStore? store;

  @override
  State<CodeBuddySettingsPage> createState() => _CodeBuddySettingsPageState();
}

class _CodeBuddySettingsPageState extends State<CodeBuddySettingsPage> {
  CodeBuddyAccountsStore get _store =>
      widget.store ?? CodeBuddyAccountsStore.instance;

  final _searchController = TextEditingController();
  String? _filterVariant; // null, 'cn', 'ai'
  String? _filterTag;
  _CbSort _sort = _CbSort.quota;
  bool _sortDesc = true;
  bool _gridView = true;
  bool _privacyMode = false;
  bool _refreshingAll = false;
  bool _checkingInAll = false;
  bool _probingModels = false;
  bool _installingCli = false;
  double? _cliInstallProgress;
  String _cliInstallStage = '';
  String? _cliInstallDetail;
  DateTime? _cliInstallStartedAt;
  bool _cliManaged = false;
  String? _cliVersion;
  String? _toastMessage;
  final Set<String> _selectedIds = {};
  final Set<String> _refreshingIds = {};
  final Set<String> _refreshingTokenIds = {};
  final Set<String> _checkingInIds = {};

  ModelProvider? get _provider {
    for (final p in widget.providers.providers) {
      if (p.protocol == ProviderProtocol.codebuddy) return p;
    }
    return null;
  }

  Future<ModelProvider> _ensureProvider() async {
    final existing = _provider;
    if (existing != null) return existing;
    final created = ModelProvider(
      id: widget.providers.newId('CodeBuddy'),
      name: 'CodeBuddy',
      protocol: ProviderProtocol.codebuddy,
      enabled: true,
    );
    await widget.providers.save(created);
    return widget.providers.provider(created.id) ?? created;
  }

  @override
  void initState() {
    super.initState();
    widget.providers.addListener(_onProvidersChanged);
    if (widget.store == null) {
      unawaited(_refreshCliStatus());
    }
  }

  Future<void> _refreshCliStatus() async {
    final status = await codeBuddyCliStatus();
    if (!mounted) return;
    setState(() {
      _cliManaged = status.managed;
      _cliVersion = status.version ?? _cliVersion;
    });
  }

  @override
  void dispose() {
    widget.providers.removeListener(_onProvidersChanged);
    _searchController.dispose();
    super.dispose();
  }

  void _onProvidersChanged() {
    if (mounted) setState(() {});
  }

  void _toast(String message) {
    if (!mounted) return;
    setState(() => _toastMessage = message);
  }

  Future<void> _probeModels() async {
    if (_probingModels) return;
    setState(() => _probingModels = true);
    try {
      final res = await probeCodeBuddyCli();
      if (!mounted) return;
      _cliVersion = res.version;
      if (res.models.isNotEmpty) {
        _store.setModels(res.models);
        final provider = await _ensureProvider();
        final byId = {for (final m in provider.models) m.id: m};
        final seen = <String>{};
        final merged = <ProviderModel>[
          for (final m in res.models)
            () {
              seen.add(m.id);
              final existing = byId[m.id];
              if (existing != null) {
                return existing.copyWith(
                  label: () => (existing.label?.trim().isNotEmpty ?? false)
                      ? existing.label
                      : m.name,
                  missing: false,
                );
              }
              return ProviderModel(
                id: m.id,
                label: m.name,
                enabled: true,
                images: true,
              );
            }(),
          for (final m in provider.models)
            if (m.custom && !seen.contains(m.id)) m,
        ];
        await widget.providers.save(provider.copyWith(models: merged));
        _toast('已从 CodeBuddy CLI 获取 ${res.models.length} 个模型');
      } else {
        _toast('未获取到模型列表，请确认 codebuddy CLI 已安装');
      }
    } on Object catch (error) {
      _toast('刷新模型失败：$error');
    } finally {
      if (mounted) setState(() => _probingModels = false);
    }
  }

  Future<void> _editModel(ModelProvider provider, ProviderModel? model) async {
    final edited = await showModelEditDialog(
      context,
      provider: provider,
      model: model,
    );
    if (edited == null || !mounted) return;
    await widget.providers.save(provider.withModel(edited));
    _toast(
      model == null
          ? '已添加模型「${edited.displayName}」'
          : '已更新模型「${edited.displayName}」配置',
    );
  }

  Future<void> _deleteCustomModel(
    ModelProvider provider,
    ProviderModel model,
  ) async {
    await widget.providers.save(
      provider.copyWith(
        models: [
          for (final m in provider.models)
            if (m.id != model.id) m,
        ],
      ),
    );
    _toast('已删除自定义模型「${model.displayName}」');
  }

  Future<void> _installCli() async {
    if (_installingCli) return;
    final updating = _cliManaged;
    setState(() {
      _installingCli = true;
      _cliInstallProgress = 0.02;
      _cliInstallStage = updating ? '准备更新 CodeBuddy CLI…' : '准备下载 CodeBuddy CLI…';
      _cliInstallDetail = null;
      _cliInstallStartedAt = DateTime.now();
    });
    try {
      final res = await installCodeBuddyCli(
        onProgress: (progress, stage, {detail}) {
          if (!mounted) return;
          setState(() {
            _cliInstallProgress = progress;
            _cliInstallStage = stage;
            _cliInstallDetail = detail;
          });
        },
      );
      if (!mounted) return;
      _toast(res.message);
      if (res.ok) {
        await _refreshCliStatus();
        await _probeModels();
      }
    } finally {
      if (mounted) {
        setState(() {
          _installingCli = false;
          _cliInstallProgress = null;
          _cliInstallStage = '';
          _cliInstallDetail = null;
          _cliInstallStartedAt = null;
        });
      }
    }
  }

  Future<void> _startQrLogin(CodeBuddyVariant variant) async {
    final account = await showDialog<CodeBuddyAccount>(
      context: context,
      builder: (_) => _CodeBuddyQrDialog(variant: variant),
    );
    if (account == null || !mounted) return;
    _store.upsertAccount(account, activate: true);
    final saved = _store.activeAccount ?? account;
    _toast('已添加并切换到账号：${saved.displayName}');
    unawaited(_refreshOne(saved));
  }

  Future<void> _openJsonImport() async {
    final result = await showDialog<CodeBuddyImportResult>(
      context: context,
      builder: (_) => _CodeBuddyJsonImportDialog(store: _store),
    );
    if (result == null || !mounted) return;
    _toast(
      '导入完成：新增/更新 ${result.imported} 个'
      '${result.overwritten > 0 ? '（覆盖 ${result.overwritten} 个）' : ''}'
      '${result.skipped > 0 ? '，跳过 ${result.skipped} 个' : ''}',
    );
  }

  Future<void> _exportJson({Set<String>? ids}) async {
    final count = ids?.length ?? _store.accounts.length;
    await Clipboard.setData(ClipboardData(text: _store.exportJson(ids: ids)));
    _toast('已复制 $count 个账号的 JSON 到剪贴板');
  }

  Future<void> _refreshOne(CodeBuddyAccount account) async {
    if (_refreshingIds.contains(account.id)) return;
    setState(() => _refreshingIds.add(account.id));
    try {
      final proxy = _store.effectiveProxyFor(account);
      final res = await fetchCodeBuddyQuota(account, proxy: proxy);
      if (!mounted) return;
      if (res.account.accessToken != account.accessToken) {
        _store.upsertAccount(res.account);
      }
      _store.updateQuota(account.id, res.quota);
    } finally {
      if (mounted) setState(() => _refreshingIds.remove(account.id));
    }
  }

  Future<void> _refreshMany(List<CodeBuddyAccount> targets) async {
    if (targets.isEmpty || _refreshingAll) return;
    setState(() => _refreshingAll = true);
    try {
      await Future.wait([for (final acc in targets) _refreshOne(acc)]);
      _toast('已刷新 ${targets.length} 个账号的积分额度');
    } finally {
      if (mounted) setState(() => _refreshingAll = false);
    }
  }

  Future<bool> _refreshTokenOne(
    CodeBuddyAccount account, {
    bool silent = false,
  }) async {
    if (_refreshingTokenIds.contains(account.id)) return false;
    if (account.refreshToken?.isEmpty ?? true) {
      if (!silent) {
        _toast('「${account.displayName}」缺少 refresh_token，无法刷新 Token');
      }
      return false;
    }
    setState(() => _refreshingTokenIds.add(account.id));
    try {
      final refreshed = await refreshCodeBuddyToken(
        account,
        proxy: _store.effectiveProxyFor(account),
      );
      if (refreshed != null) {
        _store.upsertAccount(refreshed);
        _store.clearCooldown(account.id);
        if (!silent) _toast('已刷新「${account.displayName}」的 Token');
        return true;
      }
      if (!silent) {
        _toast('「${account.displayName}」刷新 Token 失败，可能需要重新登录');
      }
      return false;
    } finally {
      if (mounted) setState(() => _refreshingTokenIds.remove(account.id));
    }
  }

  Future<void> _refreshTokenSelected() async {
    final targets = [
      for (final acc in _store.accounts)
        if (_selectedIds.contains(acc.id)) acc,
    ];
    if (targets.isEmpty) return;
    var ok = 0;
    var fail = 0;
    for (final acc in targets) {
      if (await _refreshTokenOne(acc, silent: true)) {
        ok++;
      } else {
        fail++;
      }
    }
    if (!mounted) return;
    _toast(
      'Token 刷新完成：成功 $ok 个${fail > 0 ? '，失败/无 refresh_token $fail 个' : ''}',
    );
  }

  Future<void> _checkinOne(CodeBuddyAccount account) async {
    if (_checkingInIds.contains(account.id)) return;
    setState(() => _checkingInIds.add(account.id));
    try {
      final res = await checkinCodeBuddyAccount(
        account,
        proxy: _store.effectiveProxyFor(account),
      );
      if (!mounted) return;
      _store.upsertAccount(res.account);
      _toast('${account.displayName}：${res.message}');
      if (res.outcome == CodeBuddyCheckinOutcome.checkedIn) {
        unawaited(_refreshOne(res.account));
      }
    } finally {
      if (mounted) setState(() => _checkingInIds.remove(account.id));
    }
  }

  Future<void> _checkinAll(List<CodeBuddyAccount> targets) async {
    final cnTargets = [
      for (final acc in targets)
        if (acc.variant == CodeBuddyVariant.cn) acc,
    ];
    if (cnTargets.isEmpty || _checkingInAll) {
      if (cnTargets.isEmpty) _toast('没有支持签到的国内版账号');
      return;
    }
    setState(() => _checkingInAll = true);
    var successCount = 0;
    var alreadyCount = 0;
    try {
      for (final acc in cnTargets) {
        final res = await checkinCodeBuddyAccount(
          acc,
          proxy: _store.effectiveProxyFor(acc),
        );
        if (!mounted) return;
        _store.upsertAccount(res.account);
        if (res.outcome == CodeBuddyCheckinOutcome.checkedIn) {
          successCount++;
          unawaited(_refreshOne(res.account));
        } else if (res.outcome == CodeBuddyCheckinOutcome.already) {
          alreadyCount++;
        }
      }
      _toast('签到完成：新签到 $successCount 个，已签到 $alreadyCount 个');
    } finally {
      if (mounted) setState(() => _checkingInAll = false);
    }
  }

  Future<void> _openAutoCheckinDialog() async {
    var enabled = _store.autoCheckinEnabled;
    var time = TimeOfDay(
      hour: _store.autoCheckinHour,
      minute: _store.autoCheckinMinute,
    );
    final saved = await showDialog<bool>(
      context: context,
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, setDialogState) {
          final timeLabel =
              '${time.hour.toString().padLeft(2, '0')}:'
              '${time.minute.toString().padLeft(2, '0')}';
          return AlertDialog(
            title: const Text('每日自动签到设置'),
            content: SizedBox(
              width: 340,
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  SwitchListTile(
                    contentPadding: EdgeInsets.zero,
                    title: const Text('启用每日自动签到'),
                    subtitle: const Text('仅对国内版（CN）账号自动签到'),
                    value: enabled,
                    onChanged: (v) => setDialogState(() => enabled = v),
                  ),
                  const SizedBox(height: 8),
                  Row(
                    children: [
                      const Text('每日签到时间'),
                      const Spacer(),
                      OutlinedButton.icon(
                        icon: const Icon(Icons.access_time, size: 16),
                        label: Text(timeLabel),
                        onPressed: () async {
                          final picked = await showTimePicker(
                            context: ctx,
                            initialTime: time,
                          );
                          if (picked != null) {
                            setDialogState(() => time = picked);
                          }
                        },
                      ),
                    ],
                  ),
                ],
              ),
            ),
            actions: [
              TextButton(
                onPressed: () => Navigator.of(ctx).pop(false),
                child: const Text('取消'),
              ),
              FilledButton(
                onPressed: () => Navigator.of(ctx).pop(true),
                child: const Text('保存'),
              ),
            ],
          );
        },
      ),
    );
    if (saved != true || !mounted) return;
    _store.setAutoCheckin(
      enabled: enabled,
      hour: time.hour,
      minute: time.minute,
    );
    if (enabled) {
      CodeBuddyAutoCheckinService.instance.ensureStarted(_store);
      unawaited(CodeBuddyAutoCheckinService.instance.checkAndRunIfDue(_store));
    }
    _toast(
      enabled
          ? '已开启每日 ${_store.autoCheckinTimeLabel} 自动签到'
          : '已关闭每日自动签到',
    );
  }

  Future<void> _editMeta(CodeBuddyAccount account) async {
    final updated = await showDialog<({String note, List<String> tags})>(
      context: context,
      builder: (_) => _MetaDialog(
        initialNote: account.note ?? '',
        initialTags: account.tags,
      ),
    );
    if (updated == null || !mounted) return;
    _store.updateMeta(account.id, note: updated.note, tags: updated.tags);
  }

  Future<void> _editProxy(CodeBuddyAccount? account) async {
    final initial = account != null
        ? (account.proxy ?? '')
        : (_store.globalProxy ?? '');
    final result = await showDialog<String>(
      context: context,
      builder: (_) => _ProxyDialog(
        title: account != null
            ? '设置 ${account.displayName} 专属代理'
            : '设置 CodeBuddy 全局代理',
        initialProxy: initial,
      ),
    );
    if (result == null || !mounted) return;
    if (account != null) {
      _store.updateProxy(account.id, result);
    } else {
      _store.setGlobalProxy(result);
    }
  }

  Future<void> _autoAssignIpv6() async {
    final res = await _store.autoAssignLocalIpv6(autoExpand: true);
    if (!mounted) return;
    if (res.assigned > 0) {
      final suffix = res.error != null ? '（部分自动扩容失败：${res.error}）' : '';
      _toast(
        '检测到 ${res.available} 个公网 IPv6（${res.prefix64 ?? '-'}），已为 ${res.assigned} 个账号自动分配$suffix',
      );
    } else {
      _toast(res.error ?? '当前设备未检测到可用公网 IPv6');
    }
  }

  Future<void> _cleanupIpv6() async {
    final res = await _store.cleanupLocalIpv6Aliases();
    if (!mounted) return;
    if (res.error != null) {
      _toast('已关闭并清除账号 IPv6 绑定（清理系统临时地址失败：${res.error}）');
    } else {
      _toast(
        res.removed > 0
            ? '已关闭 IPv6 绑定并清理 ${res.removed} 个临时地址，已恢复默认直连'
            : '已关闭并清除所有账号的 IPv6 绑定，已恢复默认直连',
      );
    }
  }

  Future<bool> _confirmDelete({
    required String title,
    required String message,
  }) async {
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (ctx) => _CodeBuddyModalDialog(
        title: title,
        width: 380,
        body: Text(
          message,
          style: SettingsText.description.copyWith(
            fontSize: 12.5,
            color: SettingsColors.textSecondary,
          ),
        ),
        actions: [
          IdeButton(
            label: '取消',
            secondary: true,
            onPressed: () => Navigator.of(ctx).pop(false),
          ),
          IdeButton(
            label: '删除',
            onPressed: () => Navigator.of(ctx).pop(true),
          ),
        ],
      ),
    );
    return confirmed == true && mounted;
  }

  Future<void> _removeAccount(CodeBuddyAccount account) async {
    final ok = await _confirmDelete(
      title: '删除账号',
      message: '确定要删除账号「${account.displayName}」吗？该账号保存的本地凭据、备注与积分缓存将被移除，无法撤销。',
    );
    if (!ok) return;
    _store.remove(account.id);
    setState(() => _selectedIds.remove(account.id));
    _toast('已删除「${account.displayName}」');
  }

  Future<void> _removeSelected() async {
    if (_selectedIds.isEmpty) return;
    final ids = {..._selectedIds};
    final ok = await _confirmDelete(
      title: '批量删除账号',
      message: '确定要删除选中的 ${ids.length} 个账号吗？删除后本地保存的凭据与备注无法恢复。',
    );
    if (!ok) return;
    _store.removeMany(ids);
    setState(() => _selectedIds.clear());
    _toast('已批量删除 ${ids.length} 个账号');
  }

  List<CodeBuddyAccount> _filteredAccounts() {
    final needle = _searchController.text.trim().toLowerCase();
    final list = [
      for (final acc in _store.accounts)
        if ((needle.isEmpty ||
                acc.displayName.toLowerCase().contains(needle) ||
                (acc.nickname ?? '').toLowerCase().contains(needle) ||
                (acc.uid ?? '').toLowerCase().contains(needle) ||
                (acc.note ?? '').toLowerCase().contains(needle) ||
                acc.tags.any((t) => t.toLowerCase().contains(needle))) &&
            (_filterVariant == null || acc.variant.id == _filterVariant) &&
            (_filterTag == null || acc.tags.contains(_filterTag)))
          acc,
    ];
    list.sort((a, b) {
      final cmp = switch (_sort) {
        _CbSort.quota => () {
          final remA = a.quota == null ? -1.0 : a.quota!.effectiveRemaining;
          final remB = b.quota == null ? -1.0 : b.quota!.effectiveRemaining;
          final byRem = remA.compareTo(remB);
          if (byRem != 0) return byRem;
          return (a.quota?.percentRemaining ?? -1).compareTo(
            b.quota?.percentRemaining ?? -1,
          );
        }(),
        _CbSort.switched => (a.lastSwitchedAt ?? 0).compareTo(
          b.lastSwitchedAt ?? 0,
        ),
        _CbSort.name => a.displayName.toLowerCase().compareTo(
          b.displayName.toLowerCase(),
        ),
      };
      return _sortDesc ? -cmp : cmp;
    });
    return list;
  }

  String _displayName(CodeBuddyAccount acc) {
    final raw = acc.displayName;
    if (!_privacyMode) return raw;
    final at = raw.indexOf('@');
    if (at > 2) return '${raw.substring(0, 2)}***${raw.substring(at)}';
    if (raw.length <= 4) return '***';
    return '${raw.substring(0, 2)}***${raw.substring(raw.length - 2)}';
  }

  static String _formatDateTime(int? ms) {
    if (ms == null) return '从未切换';
    final l = DateTime.fromMillisecondsSinceEpoch(ms).toLocal();
    String two(int n) => n.toString().padLeft(2, '0');
    return '${l.year}/${two(l.month)}/${two(l.day)} ${two(l.hour)}:${two(l.minute)}';
  }

  static String _formatCountdown(DateTime? expireAt) {
    if (expireAt == null) return '';
    final diff = expireAt.difference(DateTime.now());
    if (diff.isNegative) return '已过期';
    final days = diff.inDays;
    final hours = diff.inHours % 24;
    if (days > 0) return '${days}d ${hours}h';
    final mins = diff.inMinutes % 60;
    if (hours > 0) return '${hours}h ${mins}m';
    return '${mins}m';
  }

  // --- Build (aligned 1:1 with AntigravitySettingsPage) ---------------------

  @override
  Widget build(BuildContext context) {
    return ListenableBuilder(
      listenable: _store,
      builder: (context, _) {
        final all = _store.accounts;
        final visible = _filteredAccounts();
        final activeId = _store.activeAccount?.id;
        final allTags = _store.allTags;
        final allSelected =
            visible.isNotEmpty &&
            visible.every((s) => _selectedIds.contains(s.id));

        return SingleChildScrollView(
          padding: const EdgeInsets.fromLTRB(24, 20, 24, 32),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              // 1. Cockpit-style top toolbar card
              _toolbarCard(all.length, allTags),
              const SizedBox(height: 12),

              // 2. Always-visible enable switch & models config card
              _enableAndModelsCard(),
              const SizedBox(height: 12),

              // 3. Toast banner if any
              if (_toastMessage != null) ...[
                _toastBanner(),
                const SizedBox(height: 12),
              ],

              // 4. Selection + Group filter bar
              _selectionStrip(visible, allSelected, allTags),
              const SizedBox(height: 14),

              // 6. Account cards grid or compact list
              if (visible.isEmpty)
                _emptyState(all.isEmpty)
              else if (_gridView)
                AccountCardGrid(
                  children: [
                    for (final acc in visible)
                      _accountCard(acc, acc.id == activeId),
                  ],
                )
              else
                Container(
                  decoration: BoxDecoration(
                    color: SettingsColors.card,
                    borderRadius: BorderRadius.circular(12),
                    border: Border.all(color: SettingsColors.stroke),
                  ),
                  child: Column(
                    children: [
                      for (var i = 0; i < visible.length; i++) ...[
                        if (i > 0) Divider(height: 1, color: SettingsColors.divider),
                        _accountListRow(visible[i], visible[i].id == activeId),
                      ],
                    ],
                  ),
                ),

              if (visible.isNotEmpty) ...[
                const SizedBox(height: 16),
                Text(
                  '显示 1-${visible.length} 条，共 ${all.length} 条账号',
                  style: SettingsText.description,
                ),
              ],
            ],
          ),
        );
      },
    );
  }

  Widget _toolbarCard(int totalCount, List<String> allTags) {
    final accent = themeColors['focusBorder'];
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 14),
      decoration: BoxDecoration(
        color: SettingsColors.card,
        borderRadius: BorderRadius.circular(12),
        border: Border.all(color: SettingsColors.stroke),
      ),
      child: Wrap(
        spacing: 10,
        runSpacing: 10,
        crossAxisAlignment: WrapCrossAlignment.center,
        children: [
          Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              Text(
                'CodeBuddy 账号管理',
                style: SettingsText.title.copyWith(fontSize: 16),
              ),
              const SizedBox(width: 8),
              _badge('$totalCount', accent),
            ],
          ),
          SizedBox(
            width: 210,
            height: 30,
            child: TextField(
              controller: _searchController,
              onChanged: (_) => setState(() {}),
              style: SettingsText.label.copyWith(fontSize: 12),
              decoration: InputDecoration(
                hintText: '搜索邮箱、备注、标签…',
                hintStyle: SettingsText.description.copyWith(fontSize: 11.5),
                prefixIcon: Icon(
                  Codicons.search,
                  size: 14,
                  color: SettingsColors.textTertiary,
                ),
                prefixIconConstraints: const BoxConstraints(minWidth: 30),
                contentPadding: const EdgeInsets.symmetric(horizontal: 8),
                filled: true,
                fillColor: AppColors.code,
                border: OutlineInputBorder(
                  borderRadius: BorderRadius.circular(8),
                  borderSide: BorderSide(color: SettingsColors.stroke),
                ),
                enabledBorder: OutlineInputBorder(
                  borderRadius: BorderRadius.circular(8),
                  borderSide: BorderSide(color: SettingsColors.stroke),
                ),
              ),
            ),
          ),
          IdeButton(
            label: '国内版扫码',
            icon: Codicons.vmConnect,
            onPressed: () => unawaited(_startQrLogin(CodeBuddyVariant.cn)),
          ),
          IdeButton(
            label: '国际版扫码',
            secondary: true,
            onPressed: () => unawaited(_startQrLogin(CodeBuddyVariant.ai)),
          ),
          IdeButton(
            label: 'JSON 导入',
            secondary: true,
            onPressed: () => unawaited(_openJsonImport()),
          ),
          if (totalCount > 0)
            IdeButton(
              label: _checkingInAll ? '签到中…' : '一键签到',
              icon: Codicons.calendar,
              secondary: true,
              spinning: _checkingInAll,
              onPressed: _checkingInAll
                  ? null
                  : () => unawaited(_checkinAll(_filteredAccounts())),
            ),
          IdeButton(
            label: _store.autoCheckinEnabled
                ? '自动签到 ${_store.autoCheckinTimeLabel}'
                : '自动签到',
            icon: Codicons.watch,
            secondary: !_store.autoCheckinEnabled,
            onPressed: () => unawaited(_openAutoCheckinDialog()),
          ),
          IdeButton(
            label: _store.rotationMode == CodeBuddyRotationMode.off
                ? '随机轮询'
                : _store.rotationMode.label,
            icon: Codicons.arrowSwap,
            secondary: _store.rotationMode == CodeBuddyRotationMode.off,
            onPressed: () {
              final next = _store.rotationMode == CodeBuddyRotationMode.off
                  ? CodeBuddyRotationMode.random
                  : CodeBuddyRotationMode.off;
              _store.setRotationMode(next);
              _toast(
                next == CodeBuddyRotationMode.random
                    ? '已开启每次请求随机轮询账号'
                    : '已切回固定账号模式',
              );
            },
          ),
          if (totalCount > 0)
            IdeButton(
              label: _refreshingAll ? '刷新中…' : '刷新配额',
              icon: Codicons.refresh,
              secondary: true,
              spinning: _refreshingAll,
              onPressed: _refreshingAll
                  ? null
                  : () => unawaited(_refreshMany(_filteredAccounts())),
            ),
          if (totalCount > 0)
            IdeButton(
              label: '导出',
              secondary: true,
              onPressed: () => unawaited(_exportJson()),
            ),
          _iconToggle(
            icon: _privacyMode ? Codicons.eyeClosed : Codicons.eye,
            tooltip: _privacyMode ? '关闭隐私遮罩' : '开启隐私遮罩',
            active: _privacyMode,
            accent: accent,
            onTap: () => setState(() => _privacyMode = !_privacyMode),
          ),
          _iconToggle(
            icon: _gridView ? Codicons.listUnordered : Codicons.layout,
            tooltip: _gridView ? '切换为列表视图' : '切换为卡片视图',
            active: false,
            accent: accent,
            onTap: () => setState(() => _gridView = !_gridView),
          ),
          _iconToggle(
            icon: Codicons.settingsGear,
            tooltip: 'CLI 与独立代理/隔离配置',
            active: false,
            accent: accent,
            onTap: () => unawaited(_showSettingsDialog()),
          ),
        ],
      ),
    );
  }

  Widget _enableAndModelsCard() {
    final provider = _provider;
    final enabled = provider?.enabled ?? false;
    final models = provider?.sortedModels ?? const <ProviderModel>[];
    final enabledCount = provider?.enabledModels.length ?? 0;

    return Container(
      padding: const EdgeInsets.fromLTRB(16, 12, 16, 14),
      decoration: BoxDecoration(
        color: SettingsColors.card,
        borderRadius: BorderRadius.circular(10),
        border: Border.all(color: SettingsColors.stroke),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Wrap(
            spacing: 12,
            runSpacing: 8,
            crossAxisAlignment: WrapCrossAlignment.center,
            children: [
              Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Text(
                    '启用 CodeBuddy (ACP)',
                    style: SettingsText.label.copyWith(
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                  const SizedBox(width: 8),
                  IdeSwitch(
                    value: enabled,
                    semanticLabel: '启用 CodeBuddy (ACP)',
                    onChanged: (value) async {
                      final p = await _ensureProvider();
                      await widget.providers.save(p.copyWith(enabled: value));
                    },
                  ),
                ],
              ),
              Text(
                enabled
                    ? '已启用 · 模型 $enabledCount/${models.length}'
                    : '已停用',
                style: SettingsText.description.copyWith(
                  color: enabled
                      ? AppColors.added
                      : SettingsColors.textTertiary,
                ),
              ),
              IdeButton(
                label: '模型配置',
                icon: Codicons.symbolMisc,
                secondary: true,
                onPressed: () => unawaited(_showModelsDialog()),
              ),
              IdeButton(
                label: '刷新模型',
                icon: Codicons.refresh,
                secondary: true,
                spinning: _probingModels,
                onPressed: _probingModels || _installingCli
                    ? null
                    : () => unawaited(_probeModels()),
              ),
              IdeButton(
                label: _installingCli
                    ? '${_cliManaged ? '更新中' : '安装中'} ${((_cliInstallProgress ?? 0) * 100).round()}%'
                    : _cliManaged
                    ? '更新 CLI'
                    : '安装 CLI',
                icon: Codicons.cloudDownload,
                secondary: true,
                spinning: _installingCli,
                onPressed: _installingCli
                    ? null
                    : () => unawaited(_installCli()),
              ),
              IdeButton(
                label: '添加模型',
                icon: Codicons.add,
                secondary: true,
                onPressed: () async {
                  final p = await _ensureProvider();
                  if (mounted) await _editModel(p, null);
                },
              ),
            ],
          ),
          if (_installingCli)
            CliInstallProgressBanner(
              stage: _cliInstallStage.isEmpty
                  ? (_cliManaged ? '正在更新 CodeBuddy CLI…' : '正在安装 CodeBuddy CLI…')
                  : _cliInstallStage,
              progress: _cliInstallProgress,
              detail: _cliInstallDetail,
              elapsed: _cliInstallStartedAt == null
                  ? null
                  : DateTime.now().difference(_cliInstallStartedAt!),
            ),
        ],
      ),
    );
  }

  ({String label, bool isFree})? _modelMultiplierInfo(ProviderModel model) {
    final entry = _store.models
        .where((m) => m.id == model.id)
        .firstOrNull;
    final desc = entry?.description.trim() ?? '';
    if (desc.isEmpty) return null;
    final match = RegExp(r'x\s*(\d+(?:\.\d+)?)', caseSensitive: false)
        .firstMatch(desc);
    if (match == null) return null;
    final raw = match.group(1)!;
    final numVal = double.tryParse(raw);
    if (numVal == null) return null;
    if (numVal == 0) return (label: '0x 免费', isFree: true);
    final formatted = numVal == numVal.truncateToDouble()
        ? numVal.toInt().toString()
        : numVal.toString();
    return (label: '${formatted}x', isFree: false);
  }

  Future<void> _showSettingsDialog() async {
    await showDialog<void>(
      context: context,
      builder: (ctx) => _CodeBuddyModalDialog(
        title: 'CodeBuddy 设置（CLI / 代理 / IPv6 / 轮询）',
        width: 640,
        body: ListenableBuilder(
          listenable: _store,
          builder: (_, _) => _settingsPanel(),
        ),
        actions: [
          IdeButton(
            label: '关闭',
            secondary: true,
            onPressed: () => Navigator.of(ctx).pop(),
          ),
        ],
      ),
    );
  }

  Future<void> _showModelsDialog() async {
    await showDialog<void>(
      context: context,
      builder: (ctx) => _CodeBuddyModalDialog(
        title: 'CodeBuddy 模型配置',
        width: 680,
        body: ListenableBuilder(
          listenable: Listenable.merge([widget.providers, _store]),
          builder: (_, _) {
            final provider = _provider;
            final models = provider?.sortedModels ?? const <ProviderModel>[];
            final enabledCount = provider?.enabledModels.length ?? 0;
            final accent = themeColors['focusBorder'];
            return ConstrainedBox(
              constraints: const BoxConstraints(maxHeight: 500),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  Wrap(
                    spacing: 8,
                    runSpacing: 8,
                    crossAxisAlignment: WrapCrossAlignment.center,
                    children: [
                      Text(
                        '已启用 $enabledCount / ${models.length}',
                        style: SettingsText.description.copyWith(
                          fontWeight: FontWeight.w500,
                        ),
                      ),
                      IdeButton(
                        label: '刷新模型',
                        icon: Codicons.refresh,
                        secondary: true,
                        spinning: _probingModels,
                        onPressed: _probingModels || _installingCli
                            ? null
                            : () => unawaited(_probeModels()),
                      ),
                      if (provider != null && models.isNotEmpty) ...[
                        IdeButton(
                          label: '全选',
                          secondary: true,
                          onPressed: () => unawaited(
                            widget.providers.save(
                              provider.copyWith(
                                models: [
                                  for (final m in provider.models)
                                    m.copyWith(enabled: true),
                                ],
                              ),
                            ),
                          ),
                        ),
                        IdeButton(
                          label: '全不选',
                          secondary: true,
                          onPressed: () => unawaited(
                            widget.providers.save(
                              provider.copyWith(
                                models: [
                                  for (final m in provider.models)
                                    m.copyWith(enabled: false),
                                ],
                              ),
                            ),
                          ),
                        ),
                      ],
                      IdeButton(
                        label: '添加模型',
                        icon: Codicons.add,
                        secondary: true,
                        onPressed: () async {
                          final p = await _ensureProvider();
                          if (mounted) await _editModel(p, null);
                        },
                      ),
                    ],
                  ),
                  const SizedBox(height: 12),
                  if (provider == null || models.isEmpty)
                    Padding(
                      padding: const EdgeInsets.symmetric(vertical: 24),
                      child: Center(
                        child: Text(
                          '暂无模型，请点击“刷新模型”从 CodeBuddy CLI 拉取。',
                          style: SettingsText.description,
                        ),
                      ),
                    )
                  else
                    Flexible(
                      child: ListView.separated(
                        shrinkWrap: true,
                        itemCount: models.length,
                        separatorBuilder: (_, _) => const SizedBox(height: 6),
                        itemBuilder: (_, index) {
                          final model = models[index];
                          final enabled = model.enabled;
                          final mult = _modelMultiplierInfo(model);
                          final metaParts = <String>[
                            if (model.displayName != model.id) model.id,
                            if (model.contextWindow case final tokens?)
                              formatTokens(tokens)
                            else if (model.contexts case final list?
                                when list.isNotEmpty)
                              formatTokens(model.initialContext),
                            if (model.efforts case final efforts?)
                              efforts.isEmpty ? '无思考' : '思考${efforts.length}档',
                            if (!model.images) '纯文本',
                          ];
                          return Container(
                            padding: const EdgeInsets.symmetric(
                              horizontal: 10,
                              vertical: 8,
                            ),
                            decoration: BoxDecoration(
                              color: enabled
                                  ? accent.withValues(alpha: 0.10)
                                  : AppColors.code,
                              borderRadius: BorderRadius.circular(8),
                              border: Border.all(
                                color: enabled
                                    ? accent.withValues(alpha: 0.40)
                                    : SettingsColors.stroke,
                              ),
                            ),
                            child: Row(
                              children: [
                                SizedBox(
                                  width: 20,
                                  height: 20,
                                  child: Checkbox(
                                    value: enabled,
                                    onChanged: (v) => unawaited(
                                      widget.providers.save(
                                        provider.withModel(
                                          model.copyWith(enabled: v ?? false),
                                        ),
                                      ),
                                    ),
                                  ),
                                ),
                                const SizedBox(width: 8),
                                Expanded(
                                  child: InkWell(
                                    onTap: () => unawaited(
                                      widget.providers.save(
                                        provider.withModel(
                                          model.copyWith(enabled: !enabled),
                                        ),
                                      ),
                                    ),
                                    child: Column(
                                      crossAxisAlignment:
                                          CrossAxisAlignment.start,
                                      mainAxisSize: MainAxisSize.min,
                                      children: [
                                        Text(
                                          model.displayName,
                                          style: SettingsText.label.copyWith(
                                            fontWeight: enabled
                                                ? FontWeight.w600
                                                : FontWeight.w400,
                                          ),
                                          overflow: TextOverflow.ellipsis,
                                        ),
                                        if (metaParts.isNotEmpty)
                                          Text(
                                            metaParts.join(' · '),
                                            style: SettingsText.description
                                                .copyWith(
                                                  fontSize: 11,
                                                  color: SettingsColors
                                                      .textTertiary,
                                                  fontFeatures: const [
                                                    FontFeature.tabularFigures(),
                                                  ],
                                                ),
                                            overflow: TextOverflow.ellipsis,
                                          ),
                                      ],
                                    ),
                                  ),
                                ),
                                if (mult != null) ...[
                                  const SizedBox(width: 8),
                                  Container(
                                    padding: const EdgeInsets.symmetric(
                                      horizontal: 8,
                                      vertical: 3,
                                    ),
                                    decoration: BoxDecoration(
                                      color: (mult.isFree
                                              ? AppColors.added
                                              : accent)
                                          .withValues(alpha: 0.14),
                                      borderRadius: BorderRadius.circular(999),
                                      border: Border.all(
                                        color: (mult.isFree
                                                ? AppColors.added
                                                : accent)
                                            .withValues(alpha: 0.45),
                                      ),
                                    ),
                                    child: Text(
                                      mult.label,
                                      style: SettingsText.description.copyWith(
                                        fontSize: 11,
                                        fontWeight: FontWeight.w600,
                                        color: mult.isFree
                                            ? AppColors.added
                                            : accent,
                                        fontFeatures: const [
                                          FontFeature.tabularFigures(),
                                        ],
                                      ),
                                    ),
                                  ),
                                ],
                                const SizedBox(width: 6),
                                IconButton(
                                  icon: const Icon(Codicons.edit, size: 14),
                                  tooltip: '编辑模型',
                                  constraints: const BoxConstraints(
                                    minWidth: 28,
                                    minHeight: 28,
                                  ),
                                  padding: EdgeInsets.zero,
                                  onPressed: () =>
                                      unawaited(_editModel(provider, model)),
                                ),
                                if (model.custom)
                                  IconButton(
                                    icon: const Icon(Codicons.trash, size: 14),
                                    tooltip: '删除自定义模型',
                                    constraints: const BoxConstraints(
                                      minWidth: 28,
                                      minHeight: 28,
                                    ),
                                    padding: EdgeInsets.zero,
                                    onPressed: () => unawaited(
                                      _deleteCustomModel(provider, model),
                                    ),
                                  ),
                              ],
                            ),
                          );
                        },
                      ),
                    ),
                ],
              ),
            );
          },
        ),
        actions: [
          IdeButton(
            label: '完成',
            secondary: true,
            onPressed: () => Navigator.of(ctx).pop(),
          ),
        ],
      ),
    );
  }

  Widget _toastBanner() => Container(
    padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
    decoration: BoxDecoration(
      color: SettingsColors.card,
      borderRadius: BorderRadius.circular(10),
      border: Border.all(color: themeColors['focusBorder']),
    ),
    child: Row(
      children: [
        Expanded(
          child: Text(_toastMessage!, style: SettingsText.description),
        ),
        InkWell(
          onTap: () => setState(() => _toastMessage = null),
          child: Icon(
            Codicons.close,
            size: 14,
            color: SettingsColors.textTertiary,
          ),
        ),
      ],
    ),
  );

  Widget _settingsPanel() => Container(
    padding: const EdgeInsets.all(14),
    decoration: BoxDecoration(
      color: SettingsColors.card,
      borderRadius: BorderRadius.circular(10),
      border: Border.all(color: SettingsColors.stroke),
    ),
    child: Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        SettingsRow(
          label: 'CLI 状态',
          description: _cliManaged
              ? '托管 CodeBuddy CLI${_cliVersion != null ? ' $_cliVersion' : ''}（位于 <dataDir>/codebuddy/cli，完全隔离于系统）'
              : _cliVersion != null
              ? '当前使用全局 CodeBuddy CLI $_cliVersion（点击「安装 CLI」可切换为应用内托管）'
              : '未安装托管 CLI；点击「安装 CLI」安装到 <dataDir>/codebuddy/cli，账号隔离在 <dataDir>/codebuddy/accounts/',
          trailing: IdeButton(
            label: '检测 CLI',
            secondary: true,
            spinning: _probingModels,
            onPressed: _probingModels ? null : () => unawaited(_probeModels()),
          ),
        ),
        Divider(height: 1, color: SettingsColors.divider),
        SettingsRow(
          label: '全局独立代理',
          description: _store.globalProxy ?? '未设置（账号未配专属代理时继承此项）',
          trailing: IdeButton(
            label: _store.globalProxy != null ? '修改代理' : '设置代理',
            secondary: true,
            onPressed: () => unawaited(_editProxy(null)),
          ),
        ),
        Divider(height: 1, color: SettingsColors.divider),
        SettingsRow(
          label: 'IPv6 多出口自动分配',
          description: _store.ipv6Prefix != null
              ? '已启用前缀 ${_store.ipv6Prefix}（目标站点无 IPv6 时自动回退 IPv4，点击右侧可关闭）'
              : '未启用（若目标站点如 wb.tencentbuddy.com 仅支持 IPv4，会自动回退默认直连）',
          trailing: Wrap(
            spacing: 6,
            children: [
              IdeButton(
                label: '自动检测并分配',
                secondary: true,
                onPressed: () => unawaited(_autoAssignIpv6()),
              ),
              IdeButton(
                label: '关闭并清理 IPv6',
                secondary: true,
                onPressed: () => unawaited(_cleanupIpv6()),
              ),
            ],
          ),
        ),
        Divider(height: 1, color: SettingsColors.divider),
        SettingsRow(
          label: '账号轮询策略',
          description: _store.rotationMode.description,
          trailing: Wrap(
            spacing: 6,
            runSpacing: 6,
            children: [
              for (final mode in CodeBuddyRotationMode.values)
                _filterPill(
                  mode.label,
                  _store.rotationMode == mode,
                  AppColors.accent,
                  () {
                    _store.setRotationMode(mode);
                    _toast('已切换账号策略：${mode.label}');
                  },
                ),
            ],
          ),
        ),
      ],
    ),
  );

  Widget _selectionStrip(
    List<CodeBuddyAccount> visible,
    bool allSelected,
    List<String> allTags,
  ) {
    final accent = themeColors['focusBorder'];
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
      decoration: BoxDecoration(
        color: SettingsColors.card,
        borderRadius: BorderRadius.circular(10),
        border: Border.all(color: SettingsColors.stroke),
      ),
      child: Wrap(
        spacing: 8,
        runSpacing: 8,
        crossAxisAlignment: WrapCrossAlignment.center,
        children: [
          if (visible.isNotEmpty)
            Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                SizedBox(
                  width: 18,
                  height: 18,
                  child: Checkbox(
                    value: allSelected,
                    onChanged: (v) => setState(() {
                      if (v == true) {
                        _selectedIds.addAll(visible.map((e) => e.id));
                      } else {
                        _selectedIds.clear();
                      }
                    }),
                  ),
                ),
                const SizedBox(width: 6),
                Text(
                  _selectedIds.isEmpty ? '全选' : '已选 ${_selectedIds.length}',
                  style: SettingsText.description.copyWith(fontSize: 12),
                ),
              ],
            ),
          if (_selectedIds.isNotEmpty) ...[
            IdeButton(
              label: '刷新所选',
              secondary: true,
              onPressed: () {
                final targets = [
                  for (final a in _store.accounts)
                    if (_selectedIds.contains(a.id)) a,
                ];
                unawaited(_refreshMany(targets));
              },
            ),
            IdeButton(
              label: '刷新 Token',
              icon: Codicons.key,
              secondary: true,
              onPressed: () => unawaited(_refreshTokenSelected()),
            ),
            IdeButton(
              label: '导出所选 (${_selectedIds.length})',
              secondary: true,
              onPressed: () => unawaited(_exportJson(ids: {..._selectedIds})),
            ),
            IdeButton(
              label: '删除所选',
              secondary: true,
              onPressed: () => unawaited(_removeSelected()),
            ),
          ],
          _filterPill(
            '全部 (${_store.accounts.length})',
            _filterVariant == null && _filterTag == null,
            accent,
            () => setState(() {
              _filterVariant = null;
              _filterTag = null;
            }),
          ),
          _filterPill(
            '国内版 CN',
            _filterVariant == 'cn',
            accent,
            () => setState(
              () => _filterVariant = _filterVariant == 'cn' ? null : 'cn',
            ),
          ),
          _filterPill(
            '国际版 AI',
            _filterVariant == 'ai',
            accent,
            () => setState(
              () => _filterVariant = _filterVariant == 'ai' ? null : 'ai',
            ),
          ),
          for (final tag in allTags)
            _filterPill(
              '#$tag',
              _filterTag == tag,
              accent,
              () => setState(() => _filterTag = _filterTag == tag ? null : tag),
            ),
          const SizedBox(width: 8),
          _sortPill('按积分', _CbSort.quota, accent),
          _sortPill('按切换时间', _CbSort.switched, accent),
        ],
      ),
    );
  }

  Widget _filterPill(
    String label,
    bool selected,
    Color accent,
    VoidCallback onTap,
  ) => InkWell(
    borderRadius: BorderRadius.circular(10),
    onTap: onTap,
    child: Container(
      padding: const EdgeInsets.symmetric(horizontal: 9, vertical: 3),
      decoration: BoxDecoration(
        color: selected ? accent.withValues(alpha: 0.14) : AppColors.code,
        borderRadius: BorderRadius.circular(10),
        border: Border.all(
          color: selected
              ? accent.withValues(alpha: 0.45)
              : SettingsColors.stroke,
        ),
      ),
      child: Text(
        label,
        style: SettingsText.description.copyWith(
          fontSize: 11.5,
          color: selected ? accent : SettingsColors.textSecondary,
          fontWeight: selected ? FontWeight.w600 : FontWeight.w400,
        ),
      ),
    ),
  );

  Widget _sortPill(String label, _CbSort sort, Color accent) {
    final active = _sort == sort;
    return InkWell(
      borderRadius: BorderRadius.circular(10),
      onTap: () => setState(() {
        if (_sort == sort) {
          _sortDesc = !_sortDesc;
        } else {
          _sort = sort;
          _sortDesc = true;
        }
      }),
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
        decoration: BoxDecoration(
          color: active ? accent.withValues(alpha: 0.1) : Colors.transparent,
          borderRadius: BorderRadius.circular(10),
        ),
        child: Text(
          active ? '$label ${_sortDesc ? '↓' : '↑'}' : label,
          style: SettingsText.description.copyWith(
            fontSize: 11,
            color: active ? accent : SettingsColors.textTertiary,
          ),
        ),
      ),
    );
  }

  Widget _emptyState(bool noAccountsAtAll) => Container(
    padding: const EdgeInsets.all(28),
    decoration: BoxDecoration(
      color: SettingsColors.card,
      borderRadius: BorderRadius.circular(12),
      border: Border.all(color: SettingsColors.stroke),
    ),
    child: Column(
      children: [
        Text(
          noAccountsAtAll ? '暂无 CodeBuddy 账号' : '没有匹配的账号',
          style: SettingsText.label.copyWith(fontWeight: FontWeight.w600),
        ),
        const SizedBox(height: 6),
        Text(
          noAccountsAtAll
              ? '点击上方“国内版扫码 / 国际版扫码”或“JSON 导入”添加独立账号（不与系统共用）。'
              : '尝试清空搜索关键词或切换筛选条件。',
          style: SettingsText.description,
        ),
      ],
    ),
  );

  // --- Account Card (unified shared AccountCardFrame) -----------------------

  Widget _accountCard(CodeBuddyAccount account, bool isActive) {
    final accent = themeColors['focusBorder'];
    final selected = _selectedIds.contains(account.id);
    final refreshing = _refreshingIds.contains(account.id);
    final hasOwnProxy =
        (account.proxy?.trim().isNotEmpty ?? false) ||
        (account.ipv6?.trim().isNotEmpty ?? false);
    final hasProxy =
        hasOwnProxy || (_store.globalProxy?.trim().isNotEmpty ?? false);
    final isAi = account.variant == CodeBuddyVariant.ai;

    return AccountCardFrame(
      isActive: isActive,
      selected: selected,
      onSelectedChanged: (v) => setState(() {
        if (v) {
          _selectedIds.add(account.id);
        } else {
          _selectedIds.remove(account.id);
        }
      }),
      displayName: _displayName(account),
      nameTooltip: _privacyMode ? '已开启隐私遮罩' : account.displayName,
      badges: [
        if (isActive) AccountCardBadge(label: '当前', color: AppColors.added),
        if (account.checkedInToday)
          AccountCardBadge(label: '已签到', color: AppColors.added),
        AccountCardBadge(label: isAi ? 'AI' : 'CN', color: accent),
      ],
      tags: account.tags,
      note: account.note,
      onEditMeta: () => unawaited(_editMeta(account)),
      quotaPanel: _quotaGrid(account, refreshing),
      switchTimeText: '切换时间: ${_formatDateTime(account.lastSwitchedAt)}',
      hasProxy: hasProxy,
      hasOwnProxy: hasOwnProxy,
      proxyTooltip: (account.proxy?.trim().isNotEmpty ?? false)
          ? '账号专属代理：${account.proxy}'
          : (account.ipv6?.trim().isNotEmpty ?? false)
          ? '账号绑定 IPv6 出口：${account.ipv6}'
          : (_store.globalProxy?.isNotEmpty == true
                ? '继承全局独立代理：${_store.globalProxy}'
                : '点击设置该账号独立代理'),
      onEditProxy: () => unawaited(_editProxy(account)),
      actions: [
        if (!isAi)
          AccountCardActionIcon(
            icon: Codicons.calendar,
            tooltip: account.checkedInToday ? '今日已签到' : '每日签到',
            color: account.checkedInToday ? AppColors.added : null,
            spinning: _checkingInIds.contains(account.id),
            onTap: _checkingInIds.contains(account.id)
                ? null
                : () => unawaited(_checkinOne(account)),
          ),
        AccountCardActionIcon(
          icon: Codicons.tag,
          tooltip: '编辑备注与标签',
          onTap: () => unawaited(_editMeta(account)),
        ),
        AccountCardActionIcon(
          icon: isActive ? Codicons.check : Codicons.play,
          tooltip: isActive ? '当前已激活' : '切换到此账号',
          color: isActive ? AppColors.added : accent,
          onTap: isActive ? null : () => _store.setActive(account.id),
        ),
        AccountCardActionIcon(
          icon: Codicons.key,
          tooltip: (account.refreshToken?.isNotEmpty ?? false)
              ? '刷新 Token'
              : '缺少 refresh_token（无法刷新）',
          spinning: _refreshingTokenIds.contains(account.id),
          onTap: _refreshingTokenIds.contains(account.id)
              ? null
              : () => unawaited(_refreshTokenOne(account)),
        ),
        AccountCardActionIcon(
          icon: Codicons.refresh,
          tooltip: '刷新积分额度',
          spinning: refreshing,
          onTap: refreshing ? null : () => unawaited(_refreshOne(account)),
        ),
        AccountCardActionIcon(
          icon: Codicons.cloudUpload,
          tooltip: '导出此账号 JSON',
          onTap: () => unawaited(_exportJson(ids: {account.id})),
        ),
        AccountCardActionIcon(
          icon: Codicons.trash,
          tooltip: '删除账号',
          color: themeColors['errorForeground'],
          onTap: () => unawaited(_removeAccount(account)),
        ),
      ],
    );
  }

  Widget _quotaGrid(CodeBuddyAccount account, bool refreshing) {
    final quota = account.quota;
    final packages = quota?.packages ?? const <CodeBuddyCreditPackage>[];
    final hasTotals =
        quota != null && (quota.effectiveTotal > 0 || quota.error == null);
    final summary = AccountQuotaSummaryData(
      label: '当前总积分',
      valueText: hasTotals
          ? '${formatAccountCredits(quota.effectiveRemaining)} / ${formatAccountCredits(quota.effectiveTotal)}'
          : '--',
      secondaryText: hasTotals ? '${quota.percentRemaining}%' : null,
      percent: hasTotals ? quota.percentRemaining : null,
    );

    return AccountQuotaPanel(
      summary: summary,
      tiles: [
        for (final pkg in packages)
          AccountQuotaTileData(
            label: pkg.displayName,
            percent: pkg.percentRemaining,
            subtitle:
                '${formatAccountCredits(pkg.remaining)}/${formatAccountCredits(pkg.total)}',
            trailingSubtitle: _formatCountdown(pkg.expireAt),
          ),
      ],
      emptyText: refreshing
          ? '正在拉取积分额度…'
          : (quota?.error ?? '暂无积分包明细 · 点击下方 ↻ 刷新'),
      isError: !refreshing && quota?.error != null,
    );
  }

  Widget _accountListRow(CodeBuddyAccount account, bool isActive) {
    final accent = themeColors['focusBorder'];
    final refreshing = _refreshingIds.contains(account.id);
    final isAi = account.variant == CodeBuddyVariant.ai;
    final quota = account.quota;
    final quotaText = quota == null
        ? (account.note ?? '未查询额度')
        : (quota.error != null && quota.effectiveTotal <= 0)
        ? quota.error!
        : '当前总积分 ${formatAccountCredits(quota.effectiveRemaining)}/${formatAccountCredits(quota.effectiveTotal)} (${quota.percentRemaining}%)';
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
      child: Row(
        children: [
          SizedBox(
            width: 18,
            height: 18,
            child: Checkbox(
              value: _selectedIds.contains(account.id),
              onChanged: (v) => setState(() {
                if (v == true) {
                  _selectedIds.add(account.id);
                } else {
                  _selectedIds.remove(account.id);
                }
              }),
            ),
          ),
          const SizedBox(width: 10),
          Expanded(
            flex: 3,
            child: Row(
              children: [
                Flexible(
                  child: Text(
                    _displayName(account),
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: SettingsText.label.copyWith(
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                ),
                if (isActive) ...[
                  const SizedBox(width: 6),
                  AccountCardBadge(label: '当前', color: AppColors.added),
                ],
                if (account.checkedInToday) ...[
                  const SizedBox(width: 5),
                  AccountCardBadge(label: '已签到', color: AppColors.added),
                ],
                const SizedBox(width: 5),
                AccountCardBadge(label: isAi ? 'AI' : 'CN', color: accent),
              ],
            ),
          ),
          Expanded(
            flex: 2,
            child: Text(
              quotaText,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: SettingsText.description.copyWith(
                fontSize: 11.5,
                fontFeatures: const [FontFeature.tabularFigures()],
              ),
            ),
          ),
          const SizedBox(width: 8),
          AccountCardActionIcon(
            icon: Codicons.shield,
            tooltip: '独立代理',
            color: account.proxy?.isNotEmpty == true ? accent : null,
            onTap: () => unawaited(_editProxy(account)),
          ),
          if (!isAi)
            AccountCardActionIcon(
              icon: Codicons.calendar,
              tooltip: account.checkedInToday ? '今日已签到' : '每日签到',
              color: account.checkedInToday ? AppColors.added : null,
              spinning: _checkingInIds.contains(account.id),
              onTap: _checkingInIds.contains(account.id)
                  ? null
                  : () => unawaited(_checkinOne(account)),
            ),
          AccountCardActionIcon(
            icon: isActive ? Codicons.check : Codicons.play,
            tooltip: isActive ? '当前已激活' : '切换账号',
            color: isActive ? AppColors.added : accent,
            onTap: isActive ? null : () => _store.setActive(account.id),
          ),
          AccountCardActionIcon(
            icon: Codicons.refresh,
            tooltip: '刷新积分额度',
            spinning: refreshing,
            onTap: refreshing ? null : () => unawaited(_refreshOne(account)),
          ),
          AccountCardActionIcon(
            icon: Codicons.trash,
            tooltip: '删除',
            color: themeColors['errorForeground'],
            onTap: () => unawaited(_removeAccount(account)),
          ),
        ],
      ),
    );
  }

  Widget _iconToggle({
    required IconData icon,
    required String tooltip,
    required bool active,
    required Color accent,
    required VoidCallback onTap,
  }) => Tooltip(
    message: tooltip,
    child: InkWell(
      borderRadius: BorderRadius.circular(8),
      onTap: onTap,
      child: Container(
        padding: const EdgeInsets.all(6),
        decoration: BoxDecoration(
          color: active ? accent.withValues(alpha: 0.14) : AppColors.code,
          borderRadius: BorderRadius.circular(8),
          border: Border.all(
            color: active
                ? accent.withValues(alpha: 0.45)
                : SettingsColors.stroke,
          ),
        ),
        child: Icon(
          icon,
          size: 14,
          color: active ? accent : SettingsColors.textSecondary,
        ),
      ),
    ),
  );

  Widget _badge(String text, Color color) =>
      AccountCardBadge(label: text, color: color);
}

class _MetaDialog extends StatefulWidget {
  const _MetaDialog({required this.initialNote, required this.initialTags});

  final String initialNote;
  final List<String> initialTags;

  @override
  State<_MetaDialog> createState() => _MetaDialogState();
}

class _MetaDialogState extends State<_MetaDialog> {
  late final _noteController = TextEditingController(text: widget.initialNote);
  late final _tagsController = TextEditingController(
    text: widget.initialTags.join(', '),
  );

  @override
  void dispose() {
    _noteController.dispose();
    _tagsController.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => _CodeBuddyModalDialog(
    title: '编辑账号备注与标签',
    width: 400,
    body: Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Text('标签（逗号分隔）', style: SettingsText.description),
        const SizedBox(height: 6),
        TextField(
          controller: _tagsController,
          style: SettingsText.label,
          decoration: const InputDecoration(
            hintText: '例如：主力, 团队, 备用',
            isDense: true,
          ),
        ),
        const SizedBox(height: 12),
        Text('备注', style: SettingsText.description),
        const SizedBox(height: 6),
        TextField(
          controller: _noteController,
          maxLines: 3,
          style: SettingsText.label,
          decoration: const InputDecoration(
            hintText: '可选备注信息',
            isDense: true,
          ),
        ),
      ],
    ),
    actions: [
      IdeButton(
        label: '取消',
        secondary: true,
        onPressed: () => Navigator.of(context).pop(),
      ),
      IdeButton(
        label: '保存',
        onPressed: () {
          final tags = _tagsController.text
              .split(RegExp(r'[,，]'))
              .map((s) => s.trim())
              .where((s) => s.isNotEmpty)
              .toList();
          Navigator.of(context).pop((note: _noteController.text, tags: tags));
        },
      ),
    ],
  );
}

class _ProxyDialog extends StatefulWidget {
  const _ProxyDialog({required this.title, required this.initialProxy});

  final String title;
  final String initialProxy;

  @override
  State<_ProxyDialog> createState() => _ProxyDialogState();
}

class _ProxyDialogState extends State<_ProxyDialog> {
  late final _controller = TextEditingController(text: widget.initialProxy);

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => _CodeBuddyModalDialog(
    title: widget.title,
    width: 400,
    body: Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Text(
          '输入 HTTP / SOCKS5 代理地址，留空表示清除代理：',
          style: SettingsText.description,
        ),
        const SizedBox(height: 8),
        TextField(
          controller: _controller,
          style: SettingsText.label,
          decoration: const InputDecoration(
            hintText: 'http://127.0.0.1:7890',
            isDense: true,
          ),
        ),
      ],
    ),
    actions: [
      IdeButton(
        label: '取消',
        secondary: true,
        onPressed: () => Navigator.of(context).pop(),
      ),
      IdeButton(
        label: '保存',
        onPressed: () => Navigator.of(context).pop(_controller.text),
      ),
    ],
  );
}

class _CodeBuddyQrDialog extends StatefulWidget {
  const _CodeBuddyQrDialog({required this.variant});

  final CodeBuddyVariant variant;

  @override
  State<_CodeBuddyQrDialog> createState() => _CodeBuddyQrDialogState();
}

class _CodeBuddyQrDialogState extends State<_CodeBuddyQrDialog> {
  CodeBuddyOAuthSession? _session;
  String? _error;
  Timer? _pollTimer;
  bool _polling = false;

  @override
  void initState() {
    super.initState();
    unawaited(_initOAuth());
  }

  @override
  void dispose() {
    _pollTimer?.cancel();
    super.dispose();
  }

  Future<void> _initOAuth() async {
    _pollTimer?.cancel();
    setState(() {
      _session = null;
      _error = null;
    });
    try {
      final session = await startCodeBuddyOAuth(widget.variant);
      if (!mounted) return;
      setState(() => _session = session);
      _pollTimer = Timer.periodic(
        const Duration(seconds: 2),
        (_) => unawaited(_pollOnce()),
      );
    } on Object catch (error) {
      if (!mounted) return;
      setState(() => _error = '发起登录失败：$error');
    }
  }

  Future<void> _pollOnce() async {
    final session = _session;
    if (session == null || _polling || !mounted) return;
    _polling = true;
    try {
      final result = await pollCodeBuddyOAuth(session);
      if (!mounted) return;
      switch (result) {
        case CodeBuddyOAuthPending():
          break;
        case CodeBuddyOAuthSuccess(:final account):
          _pollTimer?.cancel();
          Navigator.of(context).pop(account);
        case CodeBuddyOAuthFailure(:final message):
          _pollTimer?.cancel();
          setState(() => _error = message);
      }
    } finally {
      _polling = false;
    }
  }

  @override
  Widget build(BuildContext context) {
    final session = _session;
    return _CodeBuddyModalDialog(
      title: 'CodeBuddy 扫码登录（${widget.variant.label}）',
      width: 380,
      body: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          if (_error case final error?) ...[
            Text(
              error,
              style: SettingsText.description.copyWith(
                color: AppColors.removed,
              ),
              textAlign: TextAlign.center,
            ),
            const SizedBox(height: 16),
            IdeButton(label: '重试', onPressed: () => unawaited(_initOAuth())),
          ] else if (session == null) ...[
            const SizedBox(height: 24),
            const IdeSpinning(Icon(Codicons.loading, size: 20)),
            const SizedBox(height: 12),
            Text('正在获取登录二维码…', style: SettingsText.description),
            const SizedBox(height: 16),
          ] else ...[
            QrView(data: session.verificationUri, size: 200),
            const SizedBox(height: 14),
            Text(
              '请使用微信或浏览器扫码完成授权，授权后会自动保存账号。',
              style: SettingsText.description,
              textAlign: TextAlign.center,
            ),
            const SizedBox(height: 12),
            IdeButton(
              label: '在浏览器中打开',
              secondary: true,
              onPressed: () => unawaited(openExternal(session.verificationUri)),
            ),
          ],
        ],
      ),
      actions: [
        IdeButton(
          label: '取消',
          secondary: true,
          onPressed: () => Navigator.of(context).pop(),
        ),
      ],
    );
  }
}

class _CodeBuddyJsonImportDialog extends StatefulWidget {
  const _CodeBuddyJsonImportDialog({required this.store});

  final CodeBuddyAccountsStore store;

  @override
  State<_CodeBuddyJsonImportDialog> createState() =>
      _CodeBuddyJsonImportDialogState();
}

class _CodeBuddyJsonImportDialogState
    extends State<_CodeBuddyJsonImportDialog> {
  final _controller = TextEditingController();
  final List<String> _filePaths = [];
  bool _importing = false;
  String? _error;

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  Future<void> _pickFiles() async {
    try {
      final picked = await WindowControls.pickOpenFiles(multiple: true);
      if (picked.isEmpty || !mounted) return;
      setState(() {
        _error = null;
        for (final path in picked) {
          if (!_filePaths.contains(path)) _filePaths.add(path);
        }
      });
    } on Object catch (error) {
      if (mounted) setState(() => _error = '选择文件失败：$error');
    }
  }

  Future<void> _submit() async {
    if (_importing) return;
    if (_filePaths.isEmpty && _controller.text.trim().isEmpty) {
      setState(() => _error = '请先选择 JSON 文件或粘贴 JSON 内容');
      return;
    }
    setState(() {
      _importing = true;
      _error = null;
    });
    try {
      var imported = 0;
      var skipped = 0;
      var overwritten = 0;
      if (_filePaths.isNotEmpty) {
        final failures = <String>[];
        for (final path in _filePaths) {
          try {
            final text = await File(path).readAsString();
            final res = widget.store.importJson(text);
            imported += res.imported;
            skipped += res.skipped;
            overwritten += res.overwritten;
          } on Object catch (error) {
            failures.add('${p.basename(path)}: $error');
          }
        }
        if (imported == 0 && failures.isNotEmpty) {
          if (mounted) {
            setState(() {
              _importing = false;
              _error = failures.join('\n');
            });
          }
          return;
        }
      }
      if (_controller.text.trim().isNotEmpty) {
        final res = widget.store.importJson(_controller.text);
        imported += res.imported;
        skipped += res.skipped;
        overwritten += res.overwritten;
      }
      if (!mounted) return;
      Navigator.of(context).pop(
        CodeBuddyImportResult(
          imported: imported,
          skipped: skipped,
          overwritten: overwritten,
        ),
      );
    } on FormatException catch (error) {
      if (mounted) {
        setState(() {
          _importing = false;
          _error = error.message;
        });
      }
    } on Object catch (error) {
      if (mounted) {
        setState(() {
          _importing = false;
          _error = error.toString();
        });
      }
    }
  }

  @override
  Widget build(BuildContext context) => _CodeBuddyModalDialog(
    title: '导入 CodeBuddy 账号 JSON',
    width: 520,
    body: Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Row(
          children: [
            Expanded(
              child: Text(
                '支持选择本地 JSON 文件（可多选批量导入），或直接粘贴 JSON 内容：',
                style: SettingsText.description,
              ),
            ),
            const SizedBox(width: 8),
            IdeButton(
              label: '选择文件',
              icon: Codicons.folderOpened,
              secondary: true,
              onPressed: _importing ? null : () => unawaited(_pickFiles()),
            ),
          ],
        ),
        if (_filePaths.isNotEmpty) ...[
          const SizedBox(height: 8),
          Wrap(
            spacing: 6,
            runSpacing: 6,
            children: [
              for (final path in _filePaths)
                Container(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 8,
                    vertical: 4,
                  ),
                  decoration: BoxDecoration(
                    color: AppColors.accent.withValues(alpha: 0.12),
                    borderRadius: BorderRadius.circular(6),
                    border: Border.all(
                      color: AppColors.accent.withValues(alpha: 0.35),
                    ),
                  ),
                  child: Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Icon(Codicons.json, size: 12, color: AppColors.accent),
                      const SizedBox(width: 5),
                      ConstrainedBox(
                        constraints: const BoxConstraints(maxWidth: 180),
                        child: Text(
                          p.basename(path),
                          style: SettingsText.description.copyWith(
                            color: SettingsColors.textPrimary,
                            fontSize: 11.5,
                          ),
                          overflow: TextOverflow.ellipsis,
                        ),
                      ),
                      const SizedBox(width: 4),
                      InkWell(
                        onTap: () => setState(() => _filePaths.remove(path)),
                        child: Icon(
                          Codicons.close,
                          size: 11,
                          color: SettingsColors.textTertiary,
                        ),
                      ),
                    ],
                  ),
                ),
            ],
          ),
        ],
        const SizedBox(height: 10),
        Container(
          height: 168,
          decoration: BoxDecoration(
            color: SettingsColors.card,
            borderRadius: BorderRadius.circular(6),
            border: Border.all(color: SettingsColors.stroke),
          ),
          padding: const EdgeInsets.all(10),
          child: TextField(
            controller: _controller,
            maxLines: null,
            expands: true,
            style: SettingsText.label.copyWith(
              fontFamily: 'monospace',
              fontSize: 12,
            ),
            decoration: const InputDecoration.collapsed(
              hintText: '[{"uid": "...", "access_token": "...", "variant": "cn"}]',
            ),
          ),
        ),
        if (_error case final error?) ...[
          const SizedBox(height: 8),
          Text(
            error,
            style: SettingsText.description.copyWith(color: AppColors.removed),
          ),
        ],
      ],
    ),
    actions: [
      IdeButton(
        label: '取消',
        secondary: true,
        onPressed: _importing ? null : () => Navigator.of(context).pop(),
      ),
      IdeButton(
        label: _filePaths.isNotEmpty
            ? '导入（${_filePaths.length} 个文件）'
            : '导入',
        spinning: _importing,
        onPressed: _importing ? null : () => unawaited(_submit()),
      ),
    ],
  );
}

class _CodeBuddyModalDialog extends StatelessWidget {
  const _CodeBuddyModalDialog({
    required this.title,
    required this.width,
    required this.body,
    required this.actions,
  });

  final String title;
  final double width;
  final Widget body;
  final List<Widget> actions;

  @override
  Widget build(BuildContext context) => Dialog(
    backgroundColor: AppColors.surfaceRaised,
    shape: RoundedRectangleBorder(
      borderRadius: BorderRadius.circular(10),
      side: BorderSide(color: SettingsColors.stroke),
    ),
    child: SizedBox(
      width: width,
      child: Padding(
        padding: const EdgeInsets.all(20),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Text(title, style: SettingsText.title.copyWith(fontSize: 15)),
            const SizedBox(height: 14),
            body,
            const SizedBox(height: 18),
            Row(
              mainAxisAlignment: MainAxisAlignment.end,
              children: [
                for (var i = 0; i < actions.length; i++) ...[
                  if (i > 0) const SizedBox(width: 8),
                  actions[i],
                ],
              ],
            ),
          ],
        ),
      ),
    ),
  );
}
