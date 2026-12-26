import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:path/path.dart' as p;

import '../../ide/ide_button.dart';
import '../../ide/ide_switch.dart';
import '../../kernel/antigravity/agy_runtime.dart';
import '../../l10n/l10n.dart';
import '../../models/model_provider.dart';
import '../../models/model_providers.dart';
import '../../models/upstream.dart';
import '../../theme/app_theme.dart';
import '../../theme/codicons.dart';
import '../../theme/workbench_theme.dart' show themeColors;
import '../../workspace/window_controls.dart';
import 'account_card_widgets.dart';
import 'model_dialogs.dart';
import 'settings_widgets.dart';

enum _AgySort { quota, switched, name }

/// Dedicated Cockpit-Tools-style Antigravity multi-account management page:
/// searchable/filterable card & list views, 2x2 quota progress grids, notes &
/// tags, per-account & global proxy, browser/manual login, and JSON import/export.
class AntigravitySettingsPage extends StatefulWidget {
  const AntigravitySettingsPage({
    super.key,
    required this.providers,
    this.runtime,
  });

  final ModelProviders providers;
  final AgyRuntime? runtime;

  @override
  State<AntigravitySettingsPage> createState() =>
      _AntigravitySettingsPageState();
}

class _AntigravitySettingsPageState extends State<AntigravitySettingsPage> {
  AgyRuntime get _runtime => widget.runtime ?? AgyRuntime.local;

  // CLI & login state
  String? _version;
  String? _latest;
  bool _read = false;
  double? _installing;
  bool _installUpdating = false;
  DateTime? _installStartedAt;
  Timer? _installElapsedTimer;
  bool? _signedIn;
  bool _busy = false;
  final ValueNotifier<bool> _refreshingModels = ValueNotifier<bool>(false);
  String? _error;

  Completer<void>? _cancelSignIn;
  AgyManualSignIn? _manualSignIn;
  StreamSubscription<String>? _manualUrlSub;
  String? _manualUrl;
  bool _copiedUrl = false;
  bool _submittingCode = false;
  final _codeController = TextEditingController();

  // Global Antigravity proxy state
  late final TextEditingController _proxyController;
  bool _savingProxy = false;
  bool _testingProxy = false;
  String? _proxyError;
  String? _proxyTestMessage;
  bool _proxyTestOk = false;
  AgyProxyCheck? _proxyCheck;
  bool _checkingConflict = false;

  // Cockpit-style toolbar & card view state
  final _searchController = TextEditingController();
  bool _gridView = true;
  bool _privacyMode = false;
  bool _showSettingsPanel = false;
  String? _filterPlan; // null = all, 'PRO', 'ULTRA', 'FREE'
  String? _filterTag;
  _AgySort _sort = _AgySort.quota;
  bool _sortDesc = true;
  final Set<String> _selectedIds = {};
  final Set<String> _refreshingIds = {};
  bool _refreshingAll = false;
  StreamSubscription<void>? _accountsChangedSub;
  String? _toastMessage;
  bool _toastError = false;

  ModelProvider? get _provider {
    for (final p in widget.providers.providers) {
      if (p.protocol == ProviderProtocol.agy) return p;
    }
    return null;
  }

  @override
  void initState() {
    super.initState();
    _proxyController = TextEditingController(text: _provider?.baseUrl ?? '');
    widget.providers.addListener(_onProvidersChanged);
    _accountsChangedSub = _runtime.onAccountsChanged.listen((_) {
      if (mounted) setState(() {});
    });
    unawaited(_load());
  }

  @override
  void dispose() {
    _installElapsedTimer?.cancel();
    _refreshingModels.dispose();
    widget.providers.removeListener(_onProvidersChanged);
    unawaited(_accountsChangedSub?.cancel());
    if (_cancelSignIn case final cancel? when !cancel.isCompleted) {
      cancel.complete();
    }
    _manualSignIn?.cancel();
    unawaited(_manualUrlSub?.cancel());
    _codeController.dispose();
    _proxyController.dispose();
    _searchController.dispose();
    super.dispose();
  }

  void _onProvidersChanged() {
    if (!mounted) return;
    final savedProxy = _provider?.baseUrl ?? '';
    if (!_savingProxy && _proxyController.text != savedProxy) {
      _proxyController.text = savedProxy;
    }
    setState(() {});
  }

  void _notify(String message, {bool isError = false}) {
    if (!mounted) return;
    setState(() {
      _toastMessage = message;
      _toastError = isError;
    });
  }

  Future<ModelProvider> _ensureProvider() async {
    final existing = _provider;
    if (existing != null) return existing;
    final created = ModelProvider(
      id: widget.providers.newId('Antigravity'),
      name: 'Antigravity',
      protocol: ProviderProtocol.agy,
      baseUrl: _proxyController.text.trim(),
      enabled: true,
    );
    await widget.providers.save(created);
    return widget.providers.provider(created.id) ?? created;
  }

  Future<void> _mergeModels(List<RemoteModel> models) async {
    final provider = await _ensureProvider();
    final byId = {for (final m in provider.models) m.id: m};
    final seen = <String>{};
    final merged = <ProviderModel>[
      for (final remote in models)
        () {
          seen.add(remote.id);
          final existing = byId[remote.id];
          if (existing != null) {
            return existing.copyWith(
              label: () => (existing.label?.trim().isNotEmpty ?? false)
                  ? existing.label
                  : remote.label,
              missing: false,
              efforts: () => existing.efforts ?? remote.efforts,
            );
          }
          return ProviderModel(
            id: remote.id,
            label: remote.label,
            enabled: true,
            images: remote.images ?? false,
            efforts: remote.efforts,
          );
        }(),
      for (final m in provider.models)
        if (m.custom && !seen.contains(m.id)) m,
    ];
    await widget.providers.save(provider.copyWith(models: merged));
  }

  Future<void> _editModel(ModelProvider provider, ProviderModel? model) async {
    final edited = await showModelEditDialog(
      context,
      provider: provider,
      model: model,
    );
    if (edited == null || !mounted) return;
    await widget.providers.save(provider.withModel(edited));
    _notify(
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
    _notify('已删除自定义模型「${model.displayName}」');
  }

  Future<void> _load() async {
    unawaited(_runProxyConflictCheck(probeExitIp: false));
    try {
      final version = await _runtime.version();
      if (!mounted) return;
      setState(() {
        _version = version;
        _read = true;
        if (version == null) _showSettingsPanel = true;
      });
      unawaited(_checkLatest());
      if (version != null) await _list();
    } on Object catch (error) {
      if (!mounted) return;
      setState(() {
        _read = true;
        _error = '$error';
      });
    }
  }

  Future<void> _checkLatest() async {
    try {
      final latest = await _runtime.latestVersion();
      if (mounted) setState(() => _latest = latest);
    } on AgyUnavailable {
      // Offline or unreachable.
    }
  }

  Future<void> _list() async {
    if (_busy || _refreshingModels.value) return;
    _refreshingModels.value = true;
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      final models = await _runtime.models();
      if (!mounted) return;
      setState(() {
        _signedIn = true;
        _error = null;
      });
      await _mergeModels([
        for (final m in models)
          RemoteModel(
            m.id,
            label: m.label,
            efforts: m.efforts.isEmpty ? null : m.efforts,
            images: true,
          ),
      ]);
      _notify('已从 Antigravity CLI 刷新 ${models.length} 个模型');
    } on AgyUnavailable catch (error) {
      if (!mounted) return;
      setState(() {
        _signedIn = error.signIn ? false : _signedIn;
        _error = error.signIn ? '请先登录 Antigravity 账号后再刷新模型' : '$error';
      });
      _notify(
        error.signIn ? '请先登录 Antigravity 账号后再刷新模型' : '$error',
        isError: true,
      );
    } on Object catch (error) {
      if (!mounted) return;
      setState(() => _error = '刷新模型失败：$error');
      _notify('刷新模型失败：$error', isError: true);
    } finally {
      _refreshingModels.value = false;
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _install() async {
    if (_installing != null) return;
    final updating = _version != null;
    _installElapsedTimer?.cancel();
    setState(() {
      _installing = 0;
      _installUpdating = updating;
      _installStartedAt = DateTime.now();
      _error = null;
    });
    _installElapsedTimer = Timer.periodic(const Duration(seconds: 1), (_) {
      if (mounted && _installing != null) setState(() {});
    });
    try {
      await _runtime.install(
        onProgress: (progress) {
          if (mounted) setState(() => _installing = progress);
        },
      );
      final version = await _runtime.version();
      if (!mounted) return;
      setState(() {
        _version = version;
        if (version != null) _latest = version;
      });
      await _list();
      _notify(
        updating
            ? 'Antigravity CLI 已更新至${version != null ? ' v$version' : '最新版本'}'
            : 'Antigravity CLI 安装完成${version != null ? '（v$version）' : ''}',
      );
    } on Object catch (error) {
      if (mounted) {
        setState(() => _error = '$error');
        _notify('${updating ? '更新' : '安装'}失败：$error', isError: true);
      }
    } finally {
      _installElapsedTimer?.cancel();
      _installElapsedTimer = null;
      if (mounted) {
        setState(() {
          _installing = null;
          _installStartedAt = null;
        });
      }
    }
  }

  Future<void> _sign(bool inside) async {
    final cancel = inside ? Completer<void>() : null;
    setState(() {
      _busy = true;
      _error = null;
      _cancelSignIn = cancel;
    });
    try {
      if (cancel != null) {
        await _runtime.signIn(cancel: cancel.future);
        await _list();
        _notify('浏览器登录成功');
      } else {
        await _runtime.signOut();
        if (mounted) {
          setState(() {
            _signedIn = false;
          });
        }
        _notify('已退出当前账号登录');
      }
    } on Object catch (error) {
      if (mounted && !(cancel?.isCompleted ?? false)) {
        setState(() => _error = '$error');
      }
    } finally {
      if (mounted) {
        setState(() {
          _busy = false;
          _cancelSignIn = null;
        });
      }
    }
  }

  Future<void> _startManualSignIn() async {
    setState(() {
      _showSettingsPanel = true;
      _busy = true;
      _error = null;
      _manualUrl = null;
      _copiedUrl = false;
      _codeController.clear();
    });
    try {
      final session = await _runtime.startManualSignIn();
      if (!mounted) {
        session.cancel();
        return;
      }
      _manualSignIn = session;
      _manualUrlSub = session.urls.listen((url) {
        if (mounted) setState(() => _manualUrl = url);
      });
      await session.done;
      if (!mounted) return;
      final wasCancelled = _manualSignIn == null;
      _clearManualState();
      if (!wasCancelled) {
        await _list();
        _notify('手动登录成功');
      }
    } on Object catch (error) {
      if (mounted) setState(() => _error = '$error');
    } finally {
      _clearManualState();
      if (mounted) setState(() => _busy = false);
    }
  }

  void _cancelManualSignIn() {
    final session = _manualSignIn;
    _clearManualState();
    session?.cancel();
    if (mounted) setState(() => _busy = false);
  }

  void _clearManualState() {
    unawaited(_manualUrlSub?.cancel());
    _manualUrlSub = null;
    _manualSignIn = null;
    _manualUrl = null;
    _copiedUrl = false;
    _submittingCode = false;
  }

  Future<void> _submitManualCode() async {
    final session = _manualSignIn;
    final raw = _codeController.text.trim();
    if (session == null || raw.isEmpty || _submittingCode) return;
    setState(() {
      _submittingCode = true;
      _error = null;
    });
    try {
      await session.submitCode(raw);
      _codeController.clear();
    } on Object catch (error) {
      if (mounted) setState(() => _error = '$error');
    } finally {
      if (mounted) setState(() => _submittingCode = false);
    }
  }

  static bool _isValidProxy(String text) {
    final trimmed = text.trim();
    if (trimmed.isEmpty) return true;
    if (trimmed.contains(RegExp(r'\s'))) return false;
    final withScheme = trimmed.contains('://') ? trimmed : 'http://$trimmed';
    final uri = Uri.tryParse(withScheme);
    if (uri == null || uri.host.isEmpty) return false;
    return uri.scheme == 'http' ||
        uri.scheme == 'https' ||
        uri.scheme == 'socks5' ||
        uri.scheme == 'socks5h' ||
        uri.scheme == 'socks4';
  }

  Future<void> _saveGlobalProxy(String raw) async {
    if (_savingProxy) return;
    final trimmed = raw.trim();
    if (!_isValidProxy(trimmed)) {
      setState(() {
        _proxyError =
            '代理格式无效，请填写如 http://127.0.0.1:7890 或 socks5://127.0.0.1:7890';
      });
      return;
    }
    setState(() {
      _savingProxy = true;
      _proxyError = null;
    });
    try {
      final provider = await _ensureProvider();
      await widget.providers.save(provider.copyWith(baseUrl: trimmed));
      _runtime.resetSpare();
      if (!mounted) return;
      _proxyController.text = trimmed;
      _notify(trimmed.isEmpty ? '已恢复跟随全局代理' : 'Antigravity 独立代理已保存并生效');
      unawaited(_runProxyConflictCheck(probeExitIp: false));
      unawaited(_checkLatest());
      if (_version != null) unawaited(_list());
    } on Object catch (error) {
      if (mounted) setState(() => _proxyError = '$error');
    } finally {
      if (mounted) setState(() => _savingProxy = false);
    }
  }

  // --- Multi-account actions ------------------------------------------------

  Future<void> _showAddMenu() async {
    final action = await showDialog<String>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: const Text('添加 Antigravity 账号'),
        content: SizedBox(
          width: 400,
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              _addOptionTile(
                icon: Codicons.cloudUpload,
                title: '导入 Token / JSON（兼容 Cockpit Tools）',
                subtitle: '批量导入含 refresh_token 的 JSON 数组或对象，支持配额刷新',
                onTap: () => Navigator.of(dialogContext).pop('import'),
              ),
              const SizedBox(height: 8),
              _addOptionTile(
                icon: Codicons.account,
                title: '新建槽位并浏览器登录',
                subtitle: '创建独立凭据目录，通过浏览器完成 Google 登录',
                onTap: () => Navigator.of(dialogContext).pop('browser'),
              ),
              const SizedBox(height: 8),
              _addOptionTile(
                icon: Codicons.key,
                title: '新建槽位并手动登录（无浏览器）',
                subtitle: '复制授权链接到任意浏览器，粘贴授权码或回调链接完成登录',
                onTap: () => Navigator.of(dialogContext).pop('manual'),
              ),
            ],
          ),
        ),
        actions: [
          IdeButton(
            label: context.l10n.commonCancel,
            secondary: true,
            onPressed: () => Navigator.of(dialogContext).pop(),
          ),
        ],
      ),
    );
    if (!mounted || action == null) return;
    switch (action) {
      case 'import':
        await _importAccountsDialog();
      case 'browser':
        final created = await _addAccountSlotDialog();
        if (created && mounted && _version != null) {
          unawaited(_sign(true));
        }
      case 'manual':
        final created = await _addAccountSlotDialog();
        if (created && mounted && _version != null) {
          unawaited(_startManualSignIn());
        }
    }
  }

  Widget _addOptionTile({
    required IconData icon,
    required String title,
    required String subtitle,
    required VoidCallback onTap,
  }) => InkWell(
    borderRadius: BorderRadius.circular(8),
    onTap: onTap,
    child: Container(
      padding: const EdgeInsets.all(12),
      decoration: BoxDecoration(
        color: SettingsColors.card,
        borderRadius: BorderRadius.circular(8),
        border: Border.all(color: SettingsColors.stroke),
      ),
      child: Row(
        children: [
          Icon(icon, size: 18, color: themeColors['focusBorder']),
          const SizedBox(width: 12),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  title,
                  style: SettingsText.label.copyWith(
                    fontWeight: FontWeight.w600,
                  ),
                ),
                const SizedBox(height: 2),
                Text(subtitle, style: SettingsText.description),
              ],
            ),
          ),
          Icon(Codicons.chevronRight, size: 14, color: SettingsColors.iconTertiary),
        ],
      ),
    ),
  );

  Future<bool> _addAccountSlotDialog() async {
    final controller = TextEditingController();
    final label = await showDialog<String>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: const Text('新建账号槽位'),
        content: SizedBox(
          width: 400,
          child: TextField(
            controller: controller,
            autofocus: true,
            style: SettingsText.label,
            decoration: const InputDecoration(
              hintText: '输入邮箱或备注名，例如 work@gmail.com',
            ),
            onSubmitted: (v) => Navigator.of(dialogContext).pop(v),
          ),
        ),
        actions: [
          IdeButton(
            label: context.l10n.commonCancel,
            secondary: true,
            onPressed: () => Navigator.of(dialogContext).pop(),
          ),
          IdeButton(
            label: '创建并切换',
            onPressed: () => Navigator.of(dialogContext).pop(controller.text),
          ),
        ],
      ),
    );
    controller.dispose();
    if (label == null || !mounted) return false;
    final trimmed = label.trim();
    final email = trimmed.contains('@') ? trimmed : null;
    final slot = _runtime.addAccountSlot(
      label: trimmed.isEmpty ? '账号 ${_runtime.accounts.length + 1}' : trimmed,
      email: email,
    );
    setState(() {
      _signedIn = false;
      _error = null;
    });
    _notify('已创建并切换到「${slot.displayName}」');
    return true;
  }

  Future<void> _importAccountsDialog() async {
    final controller = TextEditingController();
    final filePaths = <String>[];
    String? dialogError;
    final payloads = await showDialog<List<({String? name, String text})>>(
      context: context,
      builder: (dialogContext) => StatefulBuilder(
        builder: (dialogContext, setDialogState) {
          Future<void> pickFiles() async {
            try {
              final picked = await WindowControls.pickOpenFiles(multiple: true);
              if (picked.isEmpty) return;
              setDialogState(() {
                dialogError = null;
                for (final path in picked) {
                  if (!filePaths.contains(path)) filePaths.add(path);
                }
              });
            } on Object catch (error) {
              setDialogState(() => dialogError = '选择文件失败：$error');
            }
          }

          Future<void> submit() async {
            final results = <({String? name, String text})>[];
            for (final path in filePaths) {
              try {
                final text = await File(path).readAsString();
                if (text.trim().isNotEmpty) {
                  results.add((name: p.basename(path), text: text));
                }
              } on Object catch (error) {
                setDialogState(
                  () => dialogError = '读取 ${p.basename(path)} 失败：$error',
                );
                return;
              }
            }
            if (controller.text.trim().isNotEmpty) {
              results.add((name: null, text: controller.text));
            }
            if (results.isEmpty) {
              setDialogState(() => dialogError = '请先选择 JSON 文件或粘贴 JSON 内容');
              return;
            }
            if (dialogContext.mounted) {
              Navigator.of(dialogContext).pop(results);
            }
          }

          return AlertDialog(
            title: const Text('导入账号（兼容 Cockpit Tools JSON）'),
            content: SizedBox(
              width: 540,
              child: Column(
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
                        onPressed: () => unawaited(pickFiles()),
                      ),
                    ],
                  ),
                  if (filePaths.isNotEmpty) ...[
                    const SizedBox(height: 8),
                    Wrap(
                      spacing: 6,
                      runSpacing: 6,
                      children: [
                        for (final path in filePaths)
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
                                Icon(
                                  Codicons.json,
                                  size: 12,
                                  color: AppColors.accent,
                                ),
                                const SizedBox(width: 5),
                                ConstrainedBox(
                                  constraints: const BoxConstraints(
                                    maxWidth: 180,
                                  ),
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
                                  onTap: () => setDialogState(
                                    () => filePaths.remove(path),
                                  ),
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
                  TextField(
                    controller: controller,
                    maxLines: 8,
                    style: SettingsText.path,
                    decoration: InputDecoration(
                      hintText:
                          '[{"email":"user@gmail.com","note":"主力账号","token":{"refresh_token":"1//..."}}]',
                      hintStyle: SettingsText.description.copyWith(
                        color: SettingsColors.textQuaternary,
                      ),
                      border: OutlineInputBorder(
                        borderRadius: BorderRadius.circular(6),
                        borderSide: BorderSide(color: SettingsColors.stroke),
                      ),
                    ),
                  ),
                  if (dialogError != null) ...[
                    const SizedBox(height: 8),
                    Text(
                      dialogError!,
                      style: SettingsText.description.copyWith(
                        color: AppColors.removed,
                      ),
                    ),
                  ],
                ],
              ),
            ),
            actions: [
              IdeButton(
                label: context.l10n.commonCancel,
                secondary: true,
                onPressed: () => Navigator.of(dialogContext).pop(),
              ),
              IdeButton(
                label: filePaths.isNotEmpty
                    ? '开始导入（${filePaths.length} 个文件）'
                    : '开始导入',
                onPressed: () => unawaited(submit()),
              ),
            ],
          );
        },
      ),
    );
    controller.dispose();
    if (payloads == null || payloads.isEmpty || !mounted) return;
    var totalCount = 0;
    final failures = <String>[];
    for (final item in payloads) {
      try {
        totalCount += _runtime.importAccountsJson(item.text);
      } on Object catch (error) {
        failures.add(
          item.name == null ? '$error' : '${item.name}: $error',
        );
      }
    }
    if (!mounted) return;
    if (totalCount > 0) {
      setState(() {});
      _notify(
        failures.isEmpty
            ? '成功导入 $totalCount 个账号，正在刷新配额…'
            : '成功导入 $totalCount 个账号（部分文件失败：${failures.first}）',
      );
      unawaited(_refreshAllQuotas());
      if (_version != null) unawaited(_list());
    } else if (failures.isNotEmpty) {
      _notify('导入失败：${failures.first}', isError: true);
    }
  }

  Future<void> _editAccountMeta(AgyAccountSlot slot) async {
    final noteCtrl = TextEditingController(text: slot.note ?? '');
    final tagsCtrl = TextEditingController(text: slot.tags.join(', '));
    final labelCtrl = TextEditingController(text: slot.label);
    final saved = await showDialog<bool>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: Text('编辑备注与标签 · ${slot.displayName}'),
        content: SizedBox(
          width: 420,
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Text('显示名称', style: SettingsText.description),
              const SizedBox(height: 4),
              TextField(
                controller: labelCtrl,
                style: SettingsText.label,
                decoration: const InputDecoration(isDense: true),
              ),
              const SizedBox(height: 12),
              Text('账号备注', style: SettingsText.description),
              const SizedBox(height: 4),
              TextField(
                controller: noteCtrl,
                maxLines: 2,
                style: SettingsText.label,
                decoration: const InputDecoration(
                  isDense: true,
                  hintText: '例如：11月7号添加 / 主力 Pro 账号',
                ),
              ),
              const SizedBox(height: 12),
              Text('标签（逗号分隔）', style: SettingsText.description),
              const SizedBox(height: 4),
              TextField(
                controller: tagsCtrl,
                style: SettingsText.label,
                decoration: const InputDecoration(
                  isDense: true,
                  hintText: '例如：主力, 备用, 美区',
                ),
              ),
            ],
          ),
        ),
        actions: [
          IdeButton(
            label: context.l10n.commonCancel,
            secondary: true,
            onPressed: () => Navigator.of(dialogContext).pop(false),
          ),
          IdeButton(
            label: '保存',
            onPressed: () => Navigator.of(dialogContext).pop(true),
          ),
        ],
      ),
    );
    if (saved == true && mounted) {
      final tags = [
        for (final t in tagsCtrl.text.split(RegExp(r'[,，]')))
          if (t.trim().isNotEmpty) t.trim(),
      ];
      _runtime.updateAccount(
        slot.id,
        (c) => c.copyWith(
          label: labelCtrl.text.trim().isEmpty ? c.label : labelCtrl.text.trim(),
          note: () => noteCtrl.text.trim(),
          tags: tags,
        ),
      );
      setState(() {});
      _notify('已更新「${slot.displayName}」的备注与标签');
    }
    noteCtrl.dispose();
    tagsCtrl.dispose();
    labelCtrl.dispose();
  }

  Future<void> _runProxyConflictCheck({required bool probeExitIp}) async {
    if (_checkingConflict) return;
    setState(() => _checkingConflict = true);
    try {
      final check = await _runtime.checkProxyConflict(
        probeExitIp: probeExitIp,
      );
      if (mounted) setState(() => _proxyCheck = check);
    } finally {
      if (mounted) setState(() => _checkingConflict = false);
    }
  }

  Future<void> _testGlobalProxy() async {
    if (_testingProxy) return;
    setState(() {
      _testingProxy = true;
      _proxyError = null;
      _proxyTestMessage = null;
    });
    try {
      final result = await _runtime.testProxy(_proxyController.text);
      if (!mounted) return;
      setState(() {
        _proxyTestOk = result.ok;
        _proxyTestMessage = result.message;
      });
    } finally {
      if (mounted) setState(() => _testingProxy = false);
    }
  }

  Future<void> _editAccountProxy(AgyAccountSlot slot) async {
    final ctrl = TextEditingController(text: slot.proxy ?? '');
    var testing = false;
    bool? testOk;
    String? testMsg;
    final saved = await showDialog<String>(
      context: context,
      builder: (dialogContext) => StatefulBuilder(
        builder: (dialogContext, setDialogState) => AlertDialog(
          title: Text('账号独立代理 · ${slot.displayName}'),
          content: SizedBox(
            width: 460,
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Text(
                  '为该账号指定专属代理（优先级高于 Antigravity 全局独立代理），留空则继承全局设置：',
                  style: SettingsText.description,
                ),
                const SizedBox(height: 10),
                Row(
                  children: [
                    Expanded(
                      child: TextField(
                        controller: ctrl,
                        autofocus: true,
                        style: SettingsText.path,
                        decoration: const InputDecoration(
                          isDense: true,
                          hintText:
                              'http://127.0.0.1:7890 或 socks5://127.0.0.1:7890',
                        ),
                        onSubmitted: (v) => Navigator.of(dialogContext).pop(v),
                      ),
                    ),
                    const SizedBox(width: 8),
                    IdeButton(
                      label: '测试',
                      icon: Codicons.pulse,
                      secondary: true,
                      spinning: testing,
                      onPressed: testing
                          ? null
                          : () async {
                              setDialogState(() {
                                testing = true;
                                testMsg = null;
                              });
                              final res = await _runtime.testProxy(ctrl.text);
                              if (!dialogContext.mounted) return;
                              setDialogState(() {
                                testing = false;
                                testOk = res.ok;
                                testMsg = res.message;
                              });
                            },
                    ),
                  ],
                ),
                if (testMsg != null) ...[
                  const SizedBox(height: 8),
                  Text(
                    testMsg!,
                    style: SettingsText.description.copyWith(
                      color: testOk == true
                          ? AppColors.added
                          : themeColors['errorForeground'],
                    ),
                  ),
                ],
              ],
            ),
          ),
          actions: [
            IdeButton(
              label: context.l10n.commonCancel,
              secondary: true,
              onPressed: () => Navigator.of(dialogContext).pop(),
            ),
            IdeButton(
              label: '保存',
              onPressed: () => Navigator.of(dialogContext).pop(ctrl.text),
            ),
          ],
        ),
      ),
    );
    ctrl.dispose();
    if (saved == null || !mounted) return;
    final trimmed = saved.trim();
    if (!_isValidProxy(trimmed)) {
      _notify('代理格式无效，请使用 http:// 或 socks5:// 开头', isError: true);
      return;
    }
    _runtime.updateAccount(
      slot.id,
      (c) => c.copyWith(proxy: () => trimmed.isEmpty ? null : trimmed),
    );
    setState(() {});
    _notify(
      trimmed.isEmpty
          ? '已清除「${slot.displayName}」的专属代理'
          : '已为「${slot.displayName}」设置专属代理',
    );
  }

  Future<void> _switchAccount(AgyAccountSlot slot) async {
    if (_busy) return;
    if (!_runtime.switchAccount(slot.id)) return;
    setState(() {
      _signedIn = null;
      _error = null;
    });
    _notify('已切换到「${slot.displayName}」');
    unawaited(_runProxyConflictCheck(probeExitIp: false));
    if (_version != null) await _list();
  }

  Future<void> _refreshOneQuota(AgyAccountSlot slot) async {
    if (_refreshingIds.contains(slot.id)) return;
    setState(() => _refreshingIds.add(slot.id));
    try {
      await _runtime.refreshAccountQuota(slot.id);
      _notify('已刷新「${slot.displayName}」的配额');
    } on Object catch (error) {
      _notify('刷新配额失败：$error', isError: true);
    } finally {
      if (mounted) setState(() => _refreshingIds.remove(slot.id));
    }
  }

  Future<void> _refreshAllQuotas() async {
    if (_refreshingAll) return;
    final targets = [
      for (final s in _runtime.accounts)
        if ((s.refreshToken ?? '').isNotEmpty) s,
    ];
    if (targets.isEmpty) {
      if (_version != null) await _list();
      _notify('暂无包含 refresh_token 的账号可刷新配额');
      return;
    }
    setState(() => _refreshingAll = true);
    var ok = 0;
    var fail = 0;
    for (final slot in targets) {
      if (!mounted) break;
      setState(() => _refreshingIds.add(slot.id));
      try {
        await _runtime.refreshAccountQuota(slot.id);
        ok++;
      } on Object {
        fail++;
      } finally {
        if (mounted) setState(() => _refreshingIds.remove(slot.id));
      }
    }
    if (mounted) {
      setState(() => _refreshingAll = false);
      _notify(
        fail == 0 ? '已刷新 $ok 个账号配额' : '配额刷新完成：成功 $ok，失败 $fail',
        isError: fail > 0 && ok == 0,
      );
    }
  }

  Future<bool> _confirmDelete({
    required String title,
    required String message,
  }) async {
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: Text(title),
        content: SizedBox(
          width: 380,
          child: Text(message, style: SettingsText.description),
        ),
        actions: [
          IdeButton(
            label: context.l10n.commonCancel,
            secondary: true,
            onPressed: () => Navigator.of(dialogContext).pop(false),
          ),
          IdeButton(
            label: '确认删除',
            icon: Codicons.trash,
            onPressed: () => Navigator.of(dialogContext).pop(true),
          ),
        ],
      ),
    );
    return confirmed == true && mounted;
  }

  Future<void> _removeAccount(AgyAccountSlot slot) async {
    final ok = await _confirmDelete(
      title: '删除账号',
      message: '确定要删除账号「${slot.displayName}」吗？该账号保存的本地凭据、备注与配额缓存将被移除，无法撤销。',
    );
    if (!ok) return;
    _runtime.removeAccount(slot.id);
    _selectedIds.remove(slot.id);
    setState(() {});
    _notify('已删除「${slot.displayName}」');
    if (_version != null) unawaited(_list());
  }

  Future<void> _removeSelected() async {
    if (_selectedIds.isEmpty) return;
    final ids = [..._selectedIds];
    final ok = await _confirmDelete(
      title: '批量删除账号',
      message: '确定要删除选中的 ${ids.length} 个账号吗？删除后本地保存的凭据与备注无法恢复。',
    );
    if (!ok) return;
    for (final id in ids) {
      _runtime.removeAccount(id);
    }
    _selectedIds.clear();
    setState(() {});
    _notify('已批量删除 ${ids.length} 个账号');
    if (_version != null) unawaited(_list());
  }

  void _exportAccounts({Set<String>? ids}) {
    final json = _runtime.exportAccountsJson(ids: ids);
    unawaited(Clipboard.setData(ClipboardData(text: json)));
    final count = ids?.length ?? _runtime.accounts.length;
    _notify('已复制 $count 个账号 JSON 到剪贴板（兼容 Cockpit Tools）');
  }

  // --- Filtering, sorting, formatting helpers -------------------------------

  List<AgyAccountSlot> _filteredAccounts() {
    final needle = _searchController.text.trim().toLowerCase();
    final list = [
      for (final slot in _runtime.accounts)
        if ((needle.isEmpty ||
                slot.displayName.toLowerCase().contains(needle) ||
                slot.label.toLowerCase().contains(needle) ||
                (slot.note ?? '').toLowerCase().contains(needle) ||
                slot.tags.any((t) => t.toLowerCase().contains(needle))) &&
            (_filterPlan == null || slot.plan == _filterPlan) &&
            (_filterTag == null || slot.tags.contains(_filterTag)))
          slot,
    ];
    list.sort((a, b) {
      final cmp = switch (_sort) {
        _AgySort.quota => a.averageQuota.compareTo(b.averageQuota),
        _AgySort.switched => (a.lastSwitchedAt?.millisecondsSinceEpoch ?? 0)
            .compareTo(b.lastSwitchedAt?.millisecondsSinceEpoch ?? 0),
        _AgySort.name =>
          a.displayName.toLowerCase().compareTo(b.displayName.toLowerCase()),
      };
      return _sortDesc ? -cmp : cmp;
    });
    return list;
  }

  String _displayEmail(AgyAccountSlot slot) {
    final raw = slot.displayName;
    if (!_privacyMode) return raw;
    final at = raw.indexOf('@');
    if (at <= 2) return '***${at >= 0 ? raw.substring(at) : ''}';
    return '${raw.substring(0, 2)}***${raw.substring(at)}';
  }

  static String _formatDateTime(DateTime? dt) {
    if (dt == null) return '从未切换';
    final l = dt.toLocal();
    String two(int n) => n.toString().padLeft(2, '0');
    return '${l.year}/${two(l.month)}/${two(l.day)} ${two(l.hour)}:${two(l.minute)}';
  }

  static String _formatCountdown(DateTime? resetsAt) {
    if (resetsAt == null) return '';
    final diff = resetsAt.difference(DateTime.now());
    if (diff.isNegative) return '即将重置';
    final days = diff.inDays;
    final hours = diff.inHours % 24;
    final mins = diff.inMinutes % 60;
    if (days > 0) return '${days}d ${hours}h ${mins}m';
    if (hours > 0) return '${hours}h ${mins}m';
    return '${mins}m';
  }

  // --- Build ----------------------------------------------------------------

  @override
  Widget build(BuildContext context) {
    final allSlots = _runtime.accounts;
    final visible = _filteredAccounts();
    final activeId = _runtime.activeAccountId;
    final allTags = <String>{
      for (final s in allSlots) ...s.tags,
    }.toList()..sort();
    final allSelected =
        visible.isNotEmpty && visible.every((s) => _selectedIds.contains(s.id));

    return SingleChildScrollView(
      padding: const EdgeInsets.fromLTRB(24, 20, 24, 32),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          // 1. Cockpit-style top toolbar card
          _toolbarCard(allSlots.length, allTags),
          const SizedBox(height: 12),

          // 1.5 Always-visible Antigravity enable switch & models config card
          _enableAndModelsCard(),
          const SizedBox(height: 12),

          // 2. Global proxy / TUN conflict warning banner
          if (_proxyCheck case final check?
              when check.hasConflict || check.directIp != null || check.proxyIp != null) ...[
            _proxyConflictBanner(check),
            const SizedBox(height: 12),
          ],

          // 3. Toast banner if any
          if (_toastMessage != null) ...[
            _toastBanner(),
            const SizedBox(height: 12),
          ],

          // 3. Collapsible CLI / Proxy / Login / Models panel
          if (_showSettingsPanel) ...[
            _settingsPanel(),
            const SizedBox(height: 12),
          ],

          // 4. Selection + Group filter bar
          _selectionStrip(visible, allSelected, allTags),
          const SizedBox(height: 14),

          // 5. Account cards grid or compact list
          if (visible.isEmpty)
            _emptyState(allSlots.isEmpty)
          else if (_gridView)
            AccountCardGrid(
              children: [
                for (final slot in visible)
                  _accountCard(slot, slot.id == activeId),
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

          // 6. Footer count
          if (visible.isNotEmpty) ...[
            const SizedBox(height: 16),
            Text(
              '显示 1-${visible.length} 条，共 ${allSlots.length} 条账号',
              style: SettingsText.description,
            ),
          ],
        ],
      ),
    );
  }

  Widget _toolbarCard(int totalCount, List<String> allTags) {
    final accent = themeColors['focusBorder'];
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
      decoration: BoxDecoration(
        color: SettingsColors.card,
        borderRadius: BorderRadius.circular(12),
        border: Border.all(color: SettingsColors.stroke),
      ),
      child: Wrap(
        spacing: 8,
        runSpacing: 8,
        crossAxisAlignment: WrapCrossAlignment.center,
        children: [
          // Search box
          SizedBox(
            width: 190,
            child: TextField(
              controller: _searchController,
              style: SettingsText.label.copyWith(fontSize: 12.5),
              onChanged: (_) => setState(() {}),
              decoration: InputDecoration(
                isDense: true,
                prefixIcon: Icon(
                  Codicons.search,
                  size: 14,
                  color: SettingsColors.iconTertiary,
                ),
                prefixIconConstraints: const BoxConstraints(
                  minWidth: 32,
                  minHeight: 30,
                ),
                hintText: '搜索账号...',
                hintStyle: SettingsText.description.copyWith(
                  color: SettingsColors.textQuaternary,
                ),
                contentPadding: const EdgeInsets.symmetric(
                  horizontal: 8,
                  vertical: 7,
                ),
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

          // View mode toggle (List / Grid)
          Container(
            padding: const EdgeInsets.all(2),
            decoration: BoxDecoration(
              color: AppColors.code,
              borderRadius: BorderRadius.circular(8),
              border: Border.all(color: SettingsColors.stroke),
            ),
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                _iconToggle(
                  icon: Codicons.listUnordered,
                  selected: !_gridView,
                  tooltip: '列表视图',
                  onTap: () => setState(() => _gridView = false),
                ),
                _iconToggle(
                  icon: Codicons.layout,
                  selected: _gridView,
                  tooltip: '卡片网格视图',
                  onTap: () => setState(() => _gridView = true),
                ),
              ],
            ),
          ),

          // Plan filter pill
          PopupMenuButton<String?>(
            tooltip: '按套餐筛选',
            onSelected: (v) => setState(() => _filterPlan = v),
            itemBuilder: (_) => const [
              PopupMenuItem(value: null, child: Text('全部套餐')),
              PopupMenuItem(value: 'ULTRA', child: Text('ULTRA')),
              PopupMenuItem(value: 'PRO', child: Text('PRO')),
              PopupMenuItem(value: 'FREE', child: Text('FREE')),
            ],
            child: _pillChip(
              icon: Codicons.filter,
              label: _filterPlan == null
                  ? '全部 ($totalCount)'
                  : '$_filterPlan',
              highlighted: _filterPlan != null,
            ),
          ),

          // Tag filter pill
          if (allTags.isNotEmpty)
            PopupMenuButton<String?>(
              tooltip: '按标签筛选',
              onSelected: (v) => setState(() => _filterTag = v),
              itemBuilder: (_) => [
                const PopupMenuItem(value: null, child: Text('全部标签')),
                for (final t in allTags) PopupMenuItem(value: t, child: Text(t)),
              ],
              child: _pillChip(
                icon: Codicons.tag,
                label: _filterTag ?? '标签筛选',
                highlighted: _filterTag != null,
              ),
            ),

          // Sort dropdown pill
          PopupMenuButton<_AgySort>(
            tooltip: '排序方式',
            onSelected: (v) => setState(() => _sort = v),
            itemBuilder: (_) => const [
              PopupMenuItem(value: _AgySort.quota, child: Text('按综合配额')),
              PopupMenuItem(value: _AgySort.switched, child: Text('按切换时间')),
              PopupMenuItem(value: _AgySort.name, child: Text('按账号名称')),
            ],
            child: _pillChip(
              icon: Codicons.sortPrecedence,
              label: switch (_sort) {
                _AgySort.quota => '按综合配额',
                _AgySort.switched => '按切换时间',
                _AgySort.name => '按账号名称',
              },
            ),
          ),

          _toolbarIconButton(
            icon: _sortDesc ? Codicons.arrowDown : Codicons.arrowUp,
            tooltip: _sortDesc ? '降序' : '升序',
            onTap: () => setState(() => _sortDesc = !_sortDesc),
          ),

          // Primary + button
          Tooltip(
            message: '添加 / 导入账号',
            child: InkWell(
              borderRadius: BorderRadius.circular(8),
              onTap: _busy ? null : () => unawaited(_showAddMenu()),
              child: Container(
                width: 32,
                height: 30,
                decoration: BoxDecoration(
                  color: accent,
                  borderRadius: BorderRadius.circular(8),
                ),
                child: const Icon(Codicons.add, size: 15, color: Colors.white),
              ),
            ),
          ),

          _toolbarIconButton(
            icon: Codicons.refresh,
            tooltip: '刷新全部配额',
            spinning: _refreshingAll,
            onTap: _refreshingAll ? null : () => unawaited(_refreshAllQuotas()),
          ),
          _buildAutoRefreshButton(),
          _toolbarIconButton(
            icon: _privacyMode ? Codicons.eyeClosed : Codicons.eye,
            tooltip: _privacyMode ? '关闭隐私遮罩' : '开启隐私遮罩',
            active: _privacyMode,
            onTap: () => setState(() => _privacyMode = !_privacyMode),
          ),
          _toolbarIconButton(
            icon: Codicons.cloudUpload,
            tooltip: '导出账号 JSON',
            onTap: totalCount == 0
                ? null
                : () => _exportAccounts(
                    ids: _selectedIds.isEmpty ? null : _selectedIds,
                  ),
          ),
          _toolbarIconButton(
            icon: Codicons.shield,
            tooltip: '检测全局代理 / TUN 冲突（对比出口 IP）',
            spinning: _checkingConflict,
            active: _proxyCheck?.hasConflict == true,
            onTap: _checkingConflict
                ? null
                : () => unawaited(_runProxyConflictCheck(probeExitIp: true)),
          ),
          _toolbarIconButton(
            icon: Codicons.settingsGear,
            tooltip: 'CLI、登录与独立代理设置',
            active: _showSettingsPanel,
            onTap: () =>
                setState(() => _showSettingsPanel = !_showSettingsPanel),
          ),
        ],
      ),
    );
  }

  Future<void> _applyAutoRefresh(int minutes) async {
    _runtime.setAutoRefreshMinutes(minutes);
    setState(() {});
    _notify(
      minutes > 0 ? '已开启后台定时刷新：每 $minutes 分钟自动更新配额' : '已关闭定时刷新配额',
    );
  }

  Future<void> _promptCustomAutoRefresh() async {
    final current = _runtime.autoRefreshMinutes;
    final ctrl = TextEditingController(
      text: current > 0 ? '$current' : '15',
    );
    final minutes = await showDialog<int>(
      context: context,
      builder: (context) => AlertDialog(
        backgroundColor: SettingsColors.card,
        title: Text('自定义定时刷新间隔', style: SettingsText.title),
        content: SizedBox(
          width: 280,
          child: TextField(
            controller: ctrl,
            autofocus: true,
            keyboardType: TextInputType.number,
            style: SettingsText.label,
            decoration: const InputDecoration(
              labelText: '间隔（分钟）',
              hintText: '输入大于 0 的整数，例如 3、20、120',
            ),
            onSubmitted: (value) {
              final parsed = int.tryParse(value.trim());
              if (parsed != null && parsed > 0) {
                Navigator.of(context).pop(parsed);
              }
            },
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(context).pop(),
            child: const Text('取消'),
          ),
          FilledButton(
            onPressed: () {
              final parsed = int.tryParse(ctrl.text.trim());
              if (parsed == null || parsed <= 0) {
                _notify('请输入大于 0 的整数分钟数', isError: true);
                return;
              }
              Navigator.of(context).pop(parsed);
            },
            child: const Text('确定'),
          ),
        ],
      ),
    );
    ctrl.dispose();
    if (minutes != null && mounted) {
      await _applyAutoRefresh(minutes);
    }
  }

  Widget _buildAutoRefreshButton() {
    const intervals = <(int, String)>[
      (0, '关闭自动刷新'),
      (5, '每 5 分钟刷新'),
      (10, '每 10 分钟刷新'),
      (15, '每 15 分钟刷新'),
      (30, '每 30 分钟刷新'),
      (60, '每 60 分钟刷新'),
    ];
    final current = _runtime.autoRefreshMinutes;
    final active = current > 0;
    final isCustom = active && intervals.every((e) => e.$1 != current);
    final accent = themeColors['focusBorder'];

    return PopupMenuButton<int>(
      tooltip: active ? '定时刷新配额：每 $current 分钟' : '定时刷新配额（已关闭）',
      onSelected: (minutes) {
        if (minutes < 0) {
          unawaited(_promptCustomAutoRefresh());
        } else {
          unawaited(_applyAutoRefresh(minutes));
        }
      },
      itemBuilder: (_) => [
        for (final (minutes, label) in intervals)
          PopupMenuItem<int>(
            value: minutes,
            child: Row(
              children: [
                Icon(
                  current == minutes ? Codicons.check : Codicons.clock,
                  size: 13,
                  color: current == minutes
                      ? accent
                      : SettingsColors.iconTertiary,
                ),
                const SizedBox(width: 8),
                Text(label, style: SettingsText.label),
              ],
            ),
          ),
        const PopupMenuDivider(),
        PopupMenuItem<int>(
          value: -1,
          child: Row(
            children: [
              Icon(
                isCustom ? Codicons.check : Codicons.edit,
                size: 13,
                color: isCustom ? accent : SettingsColors.iconTertiary,
              ),
              const SizedBox(width: 8),
              Text(
                isCustom ? '自定义（每 $current 分钟）…' : '自定义时间…',
                style: SettingsText.label,
              ),
            ],
          ),
        ),
      ],
      child: Container(
        height: 30,
        padding: const EdgeInsets.symmetric(horizontal: 8),
        decoration: BoxDecoration(
          color: active ? accent.withValues(alpha: 0.14) : SettingsColors.card,
          borderRadius: BorderRadius.circular(8),
          border: Border.all(
            color: active ? accent.withValues(alpha: 0.5) : SettingsColors.stroke,
          ),
        ),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(
              Codicons.clock,
              size: 13,
              color: active ? accent : SettingsColors.iconTertiary,
            ),
            const SizedBox(width: 4),
            Text(
              active ? '${current}m' : '定时',
              style: SettingsText.label.copyWith(
                fontSize: 11.5,
                color: active ? accent : SettingsColors.textSecondary,
                fontWeight: active ? FontWeight.w600 : FontWeight.w500,
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _iconToggle({
    required IconData icon,
    required bool selected,
    required String tooltip,
    required VoidCallback onTap,
  }) => Tooltip(
    message: tooltip,
    child: InkWell(
      borderRadius: BorderRadius.circular(6),
      onTap: onTap,
      child: Container(
        width: 28,
        height: 26,
        decoration: BoxDecoration(
          color: selected
              ? themeColors['focusBorder'].withValues(alpha: 0.18)
              : Colors.transparent,
          borderRadius: BorderRadius.circular(6),
        ),
        child: Icon(
          icon,
          size: 14,
          color: selected
              ? themeColors['focusBorder']
              : SettingsColors.iconTertiary,
        ),
      ),
    ),
  );

  Widget _pillChip({
    required IconData icon,
    required String label,
    bool highlighted = false,
  }) => Container(
    padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
    decoration: BoxDecoration(
      color: highlighted
          ? themeColors['focusBorder'].withValues(alpha: 0.14)
          : AppColors.code,
      borderRadius: BorderRadius.circular(8),
      border: Border.all(
        color: highlighted
            ? themeColors['focusBorder'].withValues(alpha: 0.5)
            : SettingsColors.stroke,
      ),
    ),
    child: Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        Icon(
          icon,
          size: 13,
          color: highlighted
              ? themeColors['focusBorder']
              : SettingsColors.iconTertiary,
        ),
        const SizedBox(width: 5),
        Text(
          label,
          style: SettingsText.label.copyWith(
            fontSize: 12,
            color: highlighted
                ? themeColors['focusBorder']
                : SettingsColors.textPrimary,
          ),
        ),
      ],
    ),
  );

  Widget _toolbarIconButton({
    required IconData icon,
    required String tooltip,
    bool active = false,
    bool spinning = false,
    VoidCallback? onTap,
  }) => Tooltip(
    message: tooltip,
    child: InkWell(
      borderRadius: BorderRadius.circular(8),
      onTap: onTap,
      child: Container(
        width: 30,
        height: 30,
        decoration: BoxDecoration(
          color: active
              ? themeColors['focusBorder'].withValues(alpha: 0.16)
              : AppColors.code,
          borderRadius: BorderRadius.circular(8),
          border: Border.all(
            color: active
                ? themeColors['focusBorder'].withValues(alpha: 0.5)
                : SettingsColors.stroke,
          ),
        ),
        child: Center(
          child: spinning
              ? SizedBox(
                  width: 13,
                  height: 13,
                  child: CircularProgressIndicator(
                    strokeWidth: 1.6,
                    color: themeColors['focusBorder'],
                  ),
                )
              : Icon(
                  icon,
                  size: 14,
                  color: active
                      ? themeColors['focusBorder']
                      : onTap == null
                      ? SettingsColors.textQuaternary
                      : SettingsColors.textSecondary,
                ),
        ),
      ),
    ),
  );

  Widget _proxyConflictBanner(AgyProxyCheck check) {
    final color = check.hasConflict
        ? const Color(0xFFD97706)
        : AppColors.added;
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 9),
      decoration: BoxDecoration(
        color: color.withValues(alpha: 0.12),
        borderRadius: BorderRadius.circular(10),
        border: Border.all(color: color.withValues(alpha: 0.4)),
      ),
      child: Row(
        children: [
          Icon(
            check.hasConflict ? Codicons.warning : Codicons.shield,
            size: 15,
            color: color,
          ),
          const SizedBox(width: 8),
          Expanded(
            child: Text(
              check.summary,
              style: SettingsText.description.copyWith(
                color: SettingsColors.textPrimary,
              ),
            ),
          ),
          const SizedBox(width: 8),
          IdeButton(
            label: '测出口 IP',
            icon: Codicons.pulse,
            secondary: true,
            spinning: _checkingConflict,
            onPressed: _checkingConflict
                ? null
                : () => unawaited(_runProxyConflictCheck(probeExitIp: true)),
          ),
        ],
      ),
    );
  }

  Widget _toastBanner() => Container(
    padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
    decoration: BoxDecoration(
      color: (_toastError ? themeColors['errorForeground'] : AppColors.added)
          .withValues(alpha: 0.12),
      borderRadius: BorderRadius.circular(8),
      border: Border.all(
        color: (_toastError ? themeColors['errorForeground'] : AppColors.added)
            .withValues(alpha: 0.35),
      ),
    ),
    child: Row(
      children: [
        Icon(
          _toastError ? Codicons.error : Codicons.check,
          size: 14,
          color: _toastError ? themeColors['errorForeground'] : AppColors.added,
        ),
        const SizedBox(width: 8),
        Expanded(
          child: Text(
            _toastMessage!,
            style: SettingsText.description.copyWith(
              color: _toastError
                  ? themeColors['errorForeground']
                  : SettingsColors.textPrimary,
            ),
          ),
        ),
        InkWell(
          onTap: () => setState(() => _toastMessage = null),
          child: Icon(
            Codicons.close,
            size: 13,
            color: SettingsColors.iconTertiary,
          ),
        ),
      ],
    ),
  );

  Widget _selectionStrip(
    List<AgyAccountSlot> visible,
    bool allSelected,
    List<String> allTags,
  ) => Container(
    padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
    decoration: BoxDecoration(
      color: SettingsColors.card,
      borderRadius: BorderRadius.circular(10),
      border: Border.all(color: SettingsColors.stroke),
    ),
    child: Row(
      children: [
        SizedBox(
          width: 20,
          height: 20,
          child: Checkbox(
            value: allSelected,
            onChanged: visible.isEmpty
                ? null
                : (checked) {
                    setState(() {
                      if (checked == true) {
                        _selectedIds.addAll(visible.map((s) => s.id));
                      } else {
                        _selectedIds.clear();
                      }
                    });
                  },
          ),
        ),
        const SizedBox(width: 8),
        Text('全选', style: SettingsText.label.copyWith(fontSize: 12.5)),
        if (_selectedIds.isNotEmpty) ...[
          const SizedBox(width: 12),
          IdeButton(
            label: '导出选中 (${_selectedIds.length})',
            secondary: true,
            onPressed: () => _exportAccounts(ids: _selectedIds),
          ),
          const SizedBox(width: 6),
          IdeButton(
            label: '删除选中',
            secondary: true,
            onPressed: () => unawaited(_removeSelected()),
          ),
        ],
        const Spacer(),
        _pillChip(
          icon: Codicons.account,
          label: '全部 ${_runtime.accounts.length}',
          highlighted: _filterPlan == null && _filterTag == null,
        ),
        const SizedBox(width: 6),
        Tooltip(
          message: '快速导入或添加账号',
          child: InkWell(
            borderRadius: BorderRadius.circular(12),
            onTap: _busy ? null : () => unawaited(_showAddMenu()),
            child: Container(
              width: 26,
              height: 26,
              decoration: BoxDecoration(
                color: AppColors.code,
                shape: BoxShape.circle,
                border: Border.all(color: SettingsColors.stroke),
              ),
              child: Icon(
                Codicons.add,
                size: 13,
                color: SettingsColors.textSecondary,
              ),
            ),
          ),
        ),
      ],
    ),
  );

  // --- Account Card (unified shared AccountCardFrame) -----------------------

  Widget _accountCard(AgyAccountSlot slot, bool isActive) {
    final accent = themeColors['focusBorder'];
    final selected = _selectedIds.contains(slot.id);
    final refreshing = _refreshingIds.contains(slot.id);
    final hasOwnProxy = slot.proxy?.trim().isNotEmpty ?? false;
    final hasProxy =
        hasOwnProxy || (_provider?.baseUrl.trim().isNotEmpty ?? false);

    return AccountCardFrame(
      isActive: isActive,
      selected: selected,
      onSelectedChanged: (v) => setState(() {
        if (v) {
          _selectedIds.add(slot.id);
        } else {
          _selectedIds.remove(slot.id);
        }
      }),
      displayName: _displayEmail(slot),
      nameTooltip: _privacyMode ? '已开启隐私遮罩' : slot.displayName,
      badges: [
        if (isActive) AccountCardBadge(label: '当前', color: AppColors.added),
        if (slot.plan != null && slot.plan!.isNotEmpty)
          AccountCardBadge(label: slot.plan!, color: accent),
      ],
      tags: slot.tags,
      note: slot.note,
      onEditMeta: () => unawaited(_editAccountMeta(slot)),
      quotaPanel: _quotaGrid(slot, refreshing),
      switchTimeText: '切换时间: ${_formatDateTime(slot.lastSwitchedAt)}',
      hasProxy: hasProxy,
      hasOwnProxy: hasOwnProxy,
      proxyTooltip: hasOwnProxy
          ? '账号专属代理：${slot.proxy}'
          : (_provider?.baseUrl.isNotEmpty == true
                ? '继承全局独立代理：${_provider!.baseUrl}'
                : '点击设置该账号独立代理'),
      onEditProxy: () => unawaited(_editAccountProxy(slot)),
      actions: [
        AccountCardActionIcon(
          icon: Codicons.tag,
          tooltip: '编辑备注与标签',
          onTap: () => unawaited(_editAccountMeta(slot)),
        ),
        AccountCardActionIcon(
          icon: isActive ? Codicons.check : Codicons.play,
          tooltip: isActive ? '当前已激活' : '切换到此账号',
          color: isActive ? AppColors.added : accent,
          onTap: isActive || _busy ? null : () => unawaited(_switchAccount(slot)),
        ),
        AccountCardActionIcon(
          icon: Codicons.refresh,
          tooltip: '刷新配额',
          spinning: refreshing,
          onTap: refreshing ? null : () => unawaited(_refreshOneQuota(slot)),
        ),
        AccountCardActionIcon(
          icon: Codicons.cloudUpload,
          tooltip: '导出此账号 JSON',
          onTap: () => _exportAccounts(ids: {slot.id}),
        ),
        AccountCardActionIcon(
          icon: Codicons.trash,
          tooltip: '删除账号',
          color: themeColors['errorForeground'],
          onTap: _busy ? null : () => unawaited(_removeAccount(slot)),
        ),
      ],
    );
  }

  Widget _badge(String text, Color color) =>
      AccountCardBadge(label: text, color: color);

  Widget _quotaGrid(AgyAccountSlot slot, bool refreshing) {
    final tiles = slot.quotas;
    final avg = slot.averageQuota;
    final hasAvg = tiles.isNotEmpty && avg >= 0;
    final avgPct = hasAvg ? avg.round().clamp(0, 100) : null;
    final summary = AccountQuotaSummaryData(
      label: '综合配额',
      valueText: avgPct != null ? '$avgPct%' : '--',
      percent: avgPct,
    );

    return AccountQuotaPanel(
      summary: summary,
      tiles: [
        for (final tile in tiles)
          AccountQuotaTileData(
            label: tile.label,
            percent: tile.percentage,
            subtitle: _formatCountdown(tile.resetsAt),
          ),
      ],
      emptyText: refreshing
          ? '正在拉取配额…'
          : (slot.refreshToken?.isNotEmpty == true
                ? '暂无配额缓存 · 点击下方 ↻ 刷新'
                : 'CLI 独立登录账号 · 切换后可直接对话'),
    );
  }

  Widget _cardActionIcon({
    required IconData icon,
    required String tooltip,
    Color? color,
    bool spinning = false,
    VoidCallback? onTap,
  }) => AccountCardActionIcon(
    icon: icon,
    tooltip: tooltip,
    color: color,
    spinning: spinning,
    onTap: onTap,
  );

  // --- Compact List Row -----------------------------------------------------

  Widget _accountListRow(AgyAccountSlot slot, bool isActive) {
    final accent = themeColors['focusBorder'];
    final refreshing = _refreshingIds.contains(slot.id);
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
      child: Row(
        children: [
          SizedBox(
            width: 18,
            height: 18,
            child: Checkbox(
              value: _selectedIds.contains(slot.id),
              onChanged: (v) => setState(() {
                if (v == true) {
                  _selectedIds.add(slot.id);
                } else {
                  _selectedIds.remove(slot.id);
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
                    _displayEmail(slot),
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: SettingsText.label.copyWith(
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                ),
                if (isActive) ...[
                  const SizedBox(width: 6),
                  _badge('当前', AppColors.added),
                ],
                if (slot.plan != null && slot.plan!.isNotEmpty) ...[
                  const SizedBox(width: 5),
                  _badge(slot.plan!, accent),
                ],
              ],
            ),
          ),
          Expanded(
            flex: 2,
            child: Text(
              slot.quotas.isEmpty
                  ? (slot.note ?? '—')
                  : slot.quotas
                        .map((q) => '${q.label} ${q.percentage}%')
                        .join(' · '),
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: SettingsText.description.copyWith(fontSize: 11.5),
            ),
          ),
          const SizedBox(width: 8),
          _cardActionIcon(
            icon: Codicons.shield,
            tooltip: '独立代理',
            color: slot.proxy?.isNotEmpty == true ? accent : null,
            onTap: () => unawaited(_editAccountProxy(slot)),
          ),
          _cardActionIcon(
            icon: isActive ? Codicons.check : Codicons.play,
            tooltip: isActive ? '当前已激活' : '切换账号',
            color: isActive ? AppColors.added : accent,
            onTap: isActive || _busy
                ? null
                : () => unawaited(_switchAccount(slot)),
          ),
          _cardActionIcon(
            icon: Codicons.refresh,
            tooltip: '刷新配额',
            spinning: refreshing,
            onTap: refreshing ? null : () => unawaited(_refreshOneQuota(slot)),
          ),
          _cardActionIcon(
            icon: Codicons.trash,
            tooltip: '删除',
            color: themeColors['errorForeground'],
            onTap: _busy ? null : () => unawaited(_removeAccount(slot)),
          ),
        ],
      ),
    );
  }

  Widget _emptyState(bool noAccountsAtAll) => Container(
    padding: const EdgeInsets.symmetric(horizontal: 24, vertical: 44),
    decoration: BoxDecoration(
      color: SettingsColors.card,
      borderRadius: BorderRadius.circular(14),
      border: Border.all(color: SettingsColors.stroke),
    ),
    child: Column(
      children: [
        Image.asset(
          'assets/provider_logos/antigravity.png',
          width: 36,
          height: 36,
        ),
        const SizedBox(height: 12),
        Text(
          noAccountsAtAll ? '还没有添加 Antigravity 账号' : '没有匹配的账号',
          style: SettingsText.label.copyWith(
            fontSize: 14,
            fontWeight: FontWeight.w600,
          ),
        ),
        const SizedBox(height: 6),
        Text(
          noAccountsAtAll
              ? '可以直接导入 Cockpit Tools 导出的 JSON，或新建账号并通过浏览器/手动链接登录。'
              : '试试清空搜索词或筛选条件。',
          style: SettingsText.description,
          textAlign: TextAlign.center,
        ),
        if (noAccountsAtAll) ...[
          const SizedBox(height: 16),
          Wrap(
            spacing: 10,
            runSpacing: 8,
            alignment: WrapAlignment.center,
            children: [
              IdeButton(
                label: '导入 JSON（Cockpit Tools）',
                icon: Codicons.cloudUpload,
                onPressed: () => unawaited(_importAccountsDialog()),
              ),
              IdeButton(
                label: '添加账号',
                icon: Codicons.add,
                secondary: true,
                onPressed: () => unawaited(_showAddMenu()),
              ),
            ],
          ),
        ],
      ],
    ),
  );

  // --- Collapsible Environment / Proxy / Login / Models Panel ---------------

  Widget _settingsPanel() {
    final l10n = context.l10n;
    final provider = _provider;
    final version = _version;
    final latest = _latest;
    final installing = _installing;
    final outdated = version != null && latest != null && latest != version;

    return Container(
      padding: const EdgeInsets.all(14),
      decoration: BoxDecoration(
        color: SettingsColors.card,
        borderRadius: BorderRadius.circular(12),
        border: Border.all(color: SettingsColors.stroke),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Row(
            children: [
              Text(
                'Antigravity 运行环境与独立代理',
                style: SettingsText.label.copyWith(fontWeight: FontWeight.w600),
              ),
              const Spacer(),
              IdeButton(
                label: '收起',
                secondary: true,
                onPressed: () => setState(() => _showSettingsPanel = false),
              ),
            ],
          ),
          const SizedBox(height: 10),
          Divider(height: 1, color: SettingsColors.divider),
          const SizedBox(height: 10),

          // Row 1: Enable switch + CLI install/version
          Wrap(
            spacing: 20,
            runSpacing: 10,
            crossAxisAlignment: WrapCrossAlignment.center,
            children: [
              Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Text('启用 Antigravity (ACP)', style: SettingsText.label),
                  const SizedBox(width: 8),
                  IdeSwitch(
                    value: provider?.enabled ?? false,
                    semanticLabel: '启用 Antigravity (ACP)',
                    onChanged: (value) async {
                      final p = await _ensureProvider();
                      await widget.providers.save(p.copyWith(enabled: value));
                    },
                  ),
                ],
              ),
              Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Text(
                    [
                      if (installing != null)
                        l10n.agyInstalling((installing * 100).round())
                      else if (version != null)
                        'CLI ${l10n.agyVersion(version)}'
                      else if (_read)
                        l10n.agyNotInstalled,
                      if (outdated && installing == null)
                        l10n.agyUpdateAvailable(latest),
                    ].join(' · '),
                    style: SettingsText.description,
                  ),
                  const SizedBox(width: 8),
                  IdeButton(
                    label: installing != null
                        ? '${_installUpdating ? '更新中' : '安装中'} ${(installing * 100).round()}%'
                        : version == null
                        ? l10n.agyInstall
                        : outdated
                        ? '更新 CLI ($latest)'
                        : '更新 CLI',
                    icon: Codicons.cloudDownload,
                    secondary: version != null && !outdated,
                    spinning: installing != null,
                    onPressed: installing != null || !_read
                        ? null
                        : () => unawaited(_install()),
                  ),
                ],
              ),
              if (version != null) ...[
                if (_cancelSignIn != null)
                  IdeButton(
                    label: l10n.commonCancel,
                    icon: Codicons.close,
                    secondary: true,
                    onPressed: _cancelSignIn!.isCompleted
                        ? null
                        : () => setState(_cancelSignIn!.complete),
                  )
                else if (_manualSignIn != null)
                  IdeButton(
                    label: l10n.commonCancel,
                    icon: Codicons.close,
                    secondary: true,
                    onPressed: _cancelManualSignIn,
                  )
                else ...[
                  IdeButton(
                    label: _signedIn == true ? '重新浏览器登录' : '浏览器登录',
                    icon: Codicons.account,
                    secondary: _signedIn == true,
                    spinning: _busy,
                    onPressed: _busy ? null : () => unawaited(_sign(true)),
                  ),
                  IdeButton(
                    label: '手动登录',
                    icon: Codicons.key,
                    secondary: true,
                    onPressed: _busy
                        ? null
                        : () => unawaited(_startManualSignIn()),
                  ),
                  if (_signedIn == true)
                    IdeButton(
                      label: l10n.agySignOut,
                      icon: Codicons.signOut,
                      secondary: true,
                      onPressed: _busy ? null : () => unawaited(_sign(false)),
                    ),
                ],
              ],
            ],
          ),

          if (_manualSignIn != null) _manualSignInBox(),

          if (_error != null) ...[
            const SizedBox(height: 8),
            SelectableText(
              _error!,
              style: SettingsText.description.copyWith(
                color: themeColors['errorForeground'],
              ),
            ),
          ],

          const SizedBox(height: 12),

          // Row 2: Global Antigravity dedicated proxy
          Row(
            children: [
              Text('默认独立代理：', style: SettingsText.label),
              const SizedBox(width: 8),
              Expanded(
                child: TextField(
                  controller: _proxyController,
                  style: SettingsText.path,
                  decoration: InputDecoration(
                    isDense: true,
                    hintText:
                        '例如 http://127.0.0.1:7890 或 socks5://127.0.0.1:7890（留空跟随全局代理）',
                    hintStyle: SettingsText.description.copyWith(
                      color: SettingsColors.textQuaternary,
                    ),
                    contentPadding: const EdgeInsets.symmetric(
                      horizontal: 10,
                      vertical: 7,
                    ),
                    border: OutlineInputBorder(
                      borderRadius: BorderRadius.circular(6),
                      borderSide: BorderSide(color: SettingsColors.stroke),
                    ),
                    enabledBorder: OutlineInputBorder(
                      borderRadius: BorderRadius.circular(6),
                      borderSide: BorderSide(color: SettingsColors.stroke),
                    ),
                  ),
                  onSubmitted: (value) => unawaited(_saveGlobalProxy(value)),
                ),
              ),
              const SizedBox(width: 8),
              IdeButton(
                label: '测试',
                icon: Codicons.pulse,
                secondary: true,
                spinning: _testingProxy,
                onPressed: _testingProxy
                    ? null
                    : () => unawaited(_testGlobalProxy()),
              ),
              const SizedBox(width: 6),
              IdeButton(
                label: '保存',
                spinning: _savingProxy,
                onPressed: _savingProxy
                    ? null
                    : () => unawaited(_saveGlobalProxy(_proxyController.text)),
              ),
              if ((provider?.baseUrl.trim() ?? '').isNotEmpty) ...[
                const SizedBox(width: 6),
                IdeButton(
                  label: '清除',
                  secondary: true,
                  onPressed: _savingProxy
                      ? null
                      : () => unawaited(_saveGlobalProxy('')),
                ),
              ],
            ],
          ),
          if (_proxyError != null) ...[
            const SizedBox(height: 6),
            Text(
              _proxyError!,
              style: SettingsText.description.copyWith(
                color: themeColors['errorForeground'],
              ),
            ),
          ] else if (_proxyTestMessage != null) ...[
            const SizedBox(height: 6),
            Text(
              _proxyTestMessage!,
              style: SettingsText.description.copyWith(
                color: _proxyTestOk
                    ? AppColors.added
                    : themeColors['errorForeground'],
              ),
            ),
          ],

          // Row 3 moved to always-visible _enableAndModelsCard() above.
        ],
      ),
    );
  }

  Widget _enableAndModelsCard() {
    final provider = _provider;
    final enabled = provider?.enabled ?? false;
    final models = provider?.sortedModels ?? const <ProviderModel>[];
    final enabledCount = provider?.enabledModels.length ?? 0;
    final version = _version;
    final latest = _latest;
    final installing = _installing;
    final outdated = version != null && latest != null && latest != version;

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
                    '启用 Antigravity (ACP)',
                    style: SettingsText.label.copyWith(
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                  const SizedBox(width: 8),
                  IdeSwitch(
                    value: enabled,
                    semanticLabel: '启用 Antigravity (ACP)',
                    onChanged: (value) async {
                      final p = await _ensureProvider();
                      await widget.providers.save(p.copyWith(enabled: value));
                    },
                  ),
                ],
              ),
              Text(
                [
                  enabled
                      ? '已启用 · 模型 $enabledCount/${models.length}'
                      : '已停用',
                  if (version != null) 'CLI v$version',
                  if (outdated) '可更新至 v$latest',
                ].join(' · '),
                style: SettingsText.description.copyWith(
                  color: outdated
                      ? AppColors.accent
                      : enabled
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
              if (version != null)
                IdeButton(
                  label: '刷新模型',
                  icon: Codicons.refresh,
                  secondary: true,
                  spinning: _busy,
                  onPressed: _busy || installing != null
                      ? null
                      : () => unawaited(_list()),
                ),
              IdeButton(
                label: installing != null
                    ? '${_installUpdating ? '更新中' : '安装中'} ${(installing * 100).round()}%'
                    : version == null
                    ? '安装 CLI'
                    : outdated
                    ? '更新 CLI ($latest)'
                    : '更新 CLI',
                icon: Codicons.cloudDownload,
                secondary: version != null && !outdated,
                spinning: installing != null,
                onPressed: installing != null || !_read
                    ? null
                    : () => unawaited(_install()),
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
          if (installing != null)
            CliInstallProgressBanner(
              stage: installing >= 0.95
                  ? '正在解压并校验 Antigravity CLI…'
                  : (_installUpdating
                        ? '正在下载并更新 Antigravity CLI…'
                        : '正在下载并安装 Antigravity CLI…'),
              progress: installing > 0 ? installing : null,
              elapsed: _installStartedAt == null
                  ? null
                  : DateTime.now().difference(_installStartedAt!),
            ),
        ],
      ),
    );
  }

  Future<void> _showModelsDialog() async {
    await showDialog<void>(
      context: context,
      builder: (ctx) => ModelDialogFrame(
        title: 'Antigravity 模型配置',
        actions: [
          IdeButton(
            label: '完成',
            secondary: true,
            onPressed: () => Navigator.of(ctx).pop(),
          ),
        ],
        child: ListenableBuilder(
          listenable: Listenable.merge([widget.providers, _refreshingModels]),
          builder: (_, _) {
            final provider = _provider;
            final models = provider?.sortedModels ?? const <ProviderModel>[];
            final enabledCount = provider?.enabledModels.length ?? 0;
            final refreshing = _refreshingModels.value;
            final version = _version;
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
                      if (version != null)
                        IdeButton(
                          label: refreshing ? '刷新中…' : '刷新模型',
                          icon: Codicons.refresh,
                          secondary: true,
                          spinning: refreshing,
                          onPressed: refreshing || _installing != null
                              ? null
                              : () => unawaited(_list()),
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
                  if (_toastMessage != null) ...[
                    const SizedBox(height: 8),
                    Text(
                      _toastMessage!,
                      style: SettingsText.description.copyWith(
                        fontSize: 11.5,
                        color: _toastError
                            ? AppColors.removed
                            : AppColors.added,
                      ),
                    ),
                  ],
                  const SizedBox(height: 12),
                  if (provider == null || models.isEmpty)
                    Padding(
                      padding: const EdgeInsets.symmetric(vertical: 24),
                      child: Center(
                        child: Text(
                          '尚未拉取到可用模型，请先登录账号后点击「刷新模型」。',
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
      ),
    );
  }

  Widget _manualSignInBox() {
    final url = _manualUrl;
    return Padding(
      padding: const EdgeInsets.only(top: 10),
      child: Container(
        padding: const EdgeInsets.all(10),
        decoration: BoxDecoration(
          color: AppColors.code,
          borderRadius: BorderRadius.circular(8),
          border: Border.all(color: SettingsColors.stroke),
        ),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Text(
              url == null
                  ? '正在获取登录链接…'
                  : '复制下方链接到任意浏览器完成 Google 登录后，将授权码或回调链接粘贴到下方提交：',
              style: SettingsText.description,
            ),
            if (url != null) ...[
              const SizedBox(height: 8),
              Row(
                children: [
                  Expanded(
                    child: Container(
                      padding: const EdgeInsets.symmetric(
                        horizontal: 8,
                        vertical: 6,
                      ),
                      decoration: BoxDecoration(
                        color: SettingsColors.card,
                        borderRadius: BorderRadius.circular(6),
                        border: Border.all(color: SettingsColors.stroke),
                      ),
                      child: SelectableText(
                        url,
                        maxLines: 2,
                        style: SettingsText.path.copyWith(fontSize: 11.5),
                      ),
                    ),
                  ),
                  const SizedBox(width: 8),
                  IdeButton(
                    label: _copiedUrl ? '已复制' : '复制链接',
                    icon: _copiedUrl ? Codicons.check : Codicons.copy,
                    secondary: true,
                    onPressed: () {
                      unawaited(Clipboard.setData(ClipboardData(text: url)));
                      setState(() => _copiedUrl = true);
                    },
                  ),
                ],
              ),
              const SizedBox(height: 8),
              Row(
                children: [
                  Expanded(
                    child: TextField(
                      controller: _codeController,
                      style: SettingsText.path,
                      decoration: InputDecoration(
                        isDense: true,
                        hintText: '粘贴授权码或回调链接（含 code=）',
                        hintStyle: SettingsText.description.copyWith(
                          color: SettingsColors.textQuaternary,
                        ),
                        contentPadding: const EdgeInsets.symmetric(
                          horizontal: 10,
                          vertical: 8,
                        ),
                        border: OutlineInputBorder(
                          borderRadius: BorderRadius.circular(6),
                          borderSide: BorderSide(color: SettingsColors.stroke),
                        ),
                        enabledBorder: OutlineInputBorder(
                          borderRadius: BorderRadius.circular(6),
                          borderSide: BorderSide(color: SettingsColors.stroke),
                        ),
                      ),
                      onSubmitted: (_) => unawaited(_submitManualCode()),
                    ),
                  ),
                  const SizedBox(width: 8),
                  IdeButton(
                    label: '提交',
                    icon: Codicons.check,
                    spinning: _submittingCode,
                    onPressed: _submittingCode
                        ? null
                        : () => unawaited(_submitManualCode()),
                  ),
                ],
              ),
            ],
          ],
        ),
      ),
    );
  }
}

/// Compact warning banner shown above the chat composer when an Antigravity
/// model is selected locally, a dedicated proxy is configured, and a global
/// TUN / VPN interface is detected that may override the dedicated proxy.
class AgyProxyConflictBanner extends StatefulWidget {
  const AgyProxyConflictBanner({
    super.key,
    required this.model,
    required this.isRemote,
  });

  final String? model;
  final bool isRemote;

  @override
  State<AgyProxyConflictBanner> createState() => _AgyProxyConflictBannerState();
}

class _AgyProxyConflictBannerState extends State<AgyProxyConflictBanner> {
  AgyProxyCheck? _check;
  bool _dismissed = false;
  bool _checking = false;

  bool get _isAgyModel {
    final model = widget.model;
    if (widget.isRemote || model == null || model.isEmpty) return false;
    final ref = parseModelRef(model);
    if (ref == null) return false;
    final provider = ModelProviders.current.provider(ref.provider);
    if (provider == null) return false;
    return provider.protocol == ProviderProtocol.agy;
  }

  @override
  void initState() {
    super.initState();
    if (_isAgyModel) unawaited(_runCheck());
  }

  @override
  void didUpdateWidget(covariant AgyProxyConflictBanner oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.model != widget.model ||
        oldWidget.isRemote != widget.isRemote) {
      _dismissed = false;
      if (_isAgyModel) {
        unawaited(_runCheck());
      } else {
        setState(() => _check = null);
      }
    }
  }

  Future<void> _runCheck({bool probeExitIp = false}) async {
    if (_checking) return;
    setState(() => _checking = true);
    try {
      final result = await AgyRuntime.local.checkProxyConflict(
        probeExitIp: probeExitIp,
      );
      if (mounted) setState(() => _check = result);
    } finally {
      if (mounted) setState(() => _checking = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final check = _check;
    if (!_isAgyModel || _dismissed || check == null || !check.hasConflict) {
      return const SizedBox.shrink();
    }
    const amber = Color(0xFFD97706);
    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 4, 16, 4),
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
        decoration: BoxDecoration(
          color: amber.withValues(alpha: 0.12),
          borderRadius: BorderRadius.circular(8),
          border: Border.all(color: amber.withValues(alpha: 0.4)),
        ),
        child: Row(
          children: [
            const Icon(Codicons.warning, size: 15, color: amber),
            const SizedBox(width: 8),
            Expanded(
              child: Text(
                check.summary,
                style: SettingsText.description.copyWith(
                  color: SettingsColors.textPrimary,
                ),
              ),
            ),
            const SizedBox(width: 8),
            IdeButton(
              label: '重新检测',
              secondary: true,
              spinning: _checking,
              onPressed: _checking
                  ? null
                  : () => unawaited(_runCheck(probeExitIp: true)),
            ),
            const SizedBox(width: 6),
            InkWell(
              onTap: () => setState(() => _dismissed = true),
              child: Icon(
                Codicons.close,
                size: 14,
                color: SettingsColors.iconTertiary,
              ),
            ),
          ],
        ),
      ),
    );
  }
}
