import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../../ide/ide_button.dart';
import '../../kernel/antigravity/agy_runtime.dart';
import '../../l10n/l10n.dart';
import '../../models/upstream.dart';
import '../../theme/app_theme.dart';
import '../../theme/codicons.dart';
import '../../theme/workbench_theme.dart' show themeColors;
import 'settings_widgets.dart';

/// An Antigravity CLI upstream's own settings: the CLI installed and kept
/// up to date by the app, its optional dedicated proxy, and the Google
/// account it is signed in with (browser or manual copy-link / paste-code).
/// Its models are listed once signed in ([onModels]).
class AgySettingsGroup extends StatefulWidget {
  const AgySettingsGroup({
    super.key,
    required this.onModels,
    this.runtime,
    this.proxy = '',
    this.onSaveProxy,
  });

  /// The models the account has, listed after signing in, installing, or
  /// on opening.
  final void Function(List<RemoteModel> models) onModels;

  /// This machine's when null.
  final AgyRuntime? runtime;

  /// Optional dedicated proxy URL (empty = follow global proxy).
  final String proxy;

  /// Persists the dedicated proxy URL.
  final Future<void> Function(String proxy)? onSaveProxy;

  @override
  State<AgySettingsGroup> createState() => _AgySettingsGroupState();
}

class _AgySettingsGroupState extends State<AgySettingsGroup> {
  AgyRuntime get _runtime => widget.runtime ?? AgyRuntime.local;

  String? _version;
  String? _latest;
  bool _read = false;
  double? _installing;

  /// Whether signed in, as listing the models said; null when not known.
  bool? _signedIn;
  int _models = 0;
  bool _busy = false;
  String? _error;

  /// Completed to give up signing in, while signing in via browser.
  Completer<void>? _cancelSignIn;

  /// Active manual sign-in session (`agy acp --login`).
  AgyManualSignIn? _manualSignIn;
  StreamSubscription<String>? _manualUrlSub;
  String? _manualUrl;
  bool _copiedUrl = false;
  bool _submittingCode = false;
  final _codeController = TextEditingController();

  /// Dedicated proxy editing state.
  late final TextEditingController _proxyController;
  bool _savingProxy = false;
  String? _proxyError;
  String? _proxyNotice;

  /// Multi-account management state.
  String? _accountNotice;
  String? _accountError;

  @override
  void initState() {
    super.initState();
    _proxyController = TextEditingController(text: widget.proxy);
    unawaited(_load());
  }

  @override
  void didUpdateWidget(covariant AgySettingsGroup oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.proxy != widget.proxy &&
        _proxyController.text != widget.proxy) {
      _proxyController.text = widget.proxy;
    }
  }

  Future<void> _load() async {
    try {
      final version = await _runtime.version();
      if (!mounted) return;
      setState(() {
        _version = version;
        _read = true;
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
      // Offline: the version installed is all that is said.
    }
  }

  Future<void> _list() async {
    try {
      final models = await _runtime.models();
      if (!mounted) return;
      setState(() {
        _signedIn = true;
        _models = models.length;
        _error = null;
      });
      widget.onModels([
        for (final model in models)
          RemoteModel(
            model.id,
            label: model.label,
            efforts: model.efforts.isEmpty ? null : model.efforts,
            images: true,
          ),
      ]);
    } on AgyUnavailable catch (error) {
      if (!mounted) return;
      setState(() {
        _signedIn = error.signIn ? false : _signedIn;
        _error = error.signIn ? null : '$error';
      });
    }
  }

  Future<void> _install() async {
    setState(() {
      _installing = 0;
      _error = null;
    });
    try {
      await _runtime.install(
        onProgress: (progress) {
          if (mounted) setState(() => _installing = progress);
        },
      );
      final version = await _runtime.version();
      if (!mounted) return;
      setState(() => _version = version);
      await _list();
    } on Object catch (error) {
      if (mounted) setState(() => _error = '$error');
    } finally {
      if (mounted) setState(() => _installing = null);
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
      } else {
        await _runtime.signOut();
        if (mounted) setState(() => _signedIn = false);
      }
    } on Object catch (error) {
      // Given up: nothing went wrong.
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
      }
    } on Object catch (error) {
      if (mounted) {
        setState(() => _error = '$error');
      }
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

  Future<void> _saveProxy(String raw) async {
    final onSave = widget.onSaveProxy;
    if (onSave == null || _savingProxy) return;
    final trimmed = raw.trim();
    if (!_isValidProxy(trimmed)) {
      setState(() {
        _proxyError = '代理格式无效，请填写如 http://127.0.0.1:7890 或 socks5://127.0.0.1:7890';
        _proxyNotice = null;
      });
      return;
    }
    setState(() {
      _savingProxy = true;
      _proxyError = null;
      _proxyNotice = null;
    });
    try {
      await onSave(trimmed);
      _runtime.resetSpare();
      if (!mounted) return;
      _proxyController.text = trimmed;
      setState(() {
        _proxyNotice = trimmed.isEmpty ? '已恢复跟随全局代理' : '独立代理已生效';
      });
      unawaited(_checkLatest());
      if (_version != null) unawaited(_list());
    } on Object catch (error) {
      if (mounted) setState(() => _proxyError = '$error');
    } finally {
      if (mounted) setState(() => _savingProxy = false);
    }
  }

  Future<void> _addAccountSlot() async {
    final controller = TextEditingController();
    final label = await showDialog<String>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: const Text('添加 Antigravity 账号'),
        content: SizedBox(
          width: 380,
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
            label: '添加并切换',
            onPressed: () => Navigator.of(dialogContext).pop(controller.text),
          ),
        ],
      ),
    );
    controller.dispose();
    if (label == null || !mounted) return;
    final trimmed = label.trim();
    final email = trimmed.contains('@') ? trimmed : null;
    try {
      final slot = _runtime.addAccountSlot(
        label: trimmed.isEmpty ? '账号 ${_runtime.accounts.length + 1}' : trimmed,
        email: email,
      );
      setState(() {
        _signedIn = false;
        _models = 0;
        _error = null;
        _accountError = null;
        _accountNotice = '已添加并切换到「${slot.displayName}」，请点击上方登录完成授权';
      });
      await _list();
    } on Object catch (error) {
      if (mounted) setState(() => _accountError = '$error');
    }
  }

  Future<void> _importAccountsDialog() async {
    final controller = TextEditingController();
    final raw = await showDialog<String>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: const Text('导入账号（兼容 Cockpit Tools JSON）'),
        content: SizedBox(
          width: 480,
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Text(
                '支持粘贴 Cockpit Tools 导出的 JSON 数组/对象、扩展凭据文件，或含 email / refresh_token 的 JSON：',
                style: SettingsText.description,
              ),
              const SizedBox(height: 10),
              TextField(
                controller: controller,
                maxLines: 8,
                autofocus: true,
                style: SettingsText.path,
                decoration: InputDecoration(
                  hintText: '[{"email":"user@gmail.com","token":{"refresh_token":"1//..."}}]',
                  hintStyle: SettingsText.description.copyWith(
                    color: SettingsColors.textQuaternary,
                  ),
                  border: OutlineInputBorder(
                    borderRadius: BorderRadius.circular(6),
                    borderSide: BorderSide(color: SettingsColors.stroke),
                  ),
                ),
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
          IdeButton(
            label: '开始导入',
            onPressed: () => Navigator.of(dialogContext).pop(controller.text),
          ),
        ],
      ),
    );
    controller.dispose();
    if (raw == null || raw.trim().isEmpty || !mounted) return;
    try {
      final count = _runtime.importAccountsJson(raw);
      setState(() {
        _accountError = null;
        _accountNotice = '已导入 $count 个账号';
      });
      await _list();
    } on Object catch (error) {
      if (mounted) setState(() => _accountError = '导入失败：$error');
    }
  }

  Future<void> _switchAccount(AgyAccountSlot slot) async {
    if (_busy) return;
    final ok = _runtime.switchAccount(slot.id);
    if (!ok) return;
    setState(() {
      _signedIn = null;
      _models = 0;
      _error = null;
      _accountError = null;
      _accountNotice = '已切换到「${slot.displayName}」';
    });
    await _list();
  }

  Future<void> _removeAccount(AgyAccountSlot slot) async {
    if (_busy) return;
    final ok = await showDialog<bool>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: const Text('删除账号'),
        content: Text(
          '确定要删除账号「${slot.displayName}」吗？删除后本地凭据无法恢复。',
          style: SettingsText.description,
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
    if (ok != true || !mounted) return;
    _runtime.removeAccount(slot.id);
    setState(() {
      _signedIn = null;
      _models = 0;
      _error = null;
      _accountError = null;
      _accountNotice = '已移除「${slot.displayName}」';
    });
    await _list();
  }

  void _exportAccounts() {
    final json = _runtime.exportAccountsJson();
    unawaited(Clipboard.setData(ClipboardData(text: json)));
    setState(() {
      _accountError = null;
      _accountNotice = '已复制账号 JSON 到剪贴板（兼容 Cockpit Tools 格式）';
    });
  }

  @override
  void dispose() {
    if (_cancelSignIn case final cancel? when !cancel.isCompleted) {
      cancel.complete();
    }
    _manualSignIn?.cancel();
    unawaited(_manualUrlSub?.cancel());
    _codeController.dispose();
    _proxyController.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final l10n = context.l10n;
    final version = _version;
    final latest = _latest;
    final installing = _installing;
    final outdated = version != null && latest != null && latest != version;
    final error = _error;
    return SettingsGroup(
      title: l10n.agyCli,
      description: l10n.agyCliDescription,
      children: [
        SettingsRow(
          label: l10n.agyCli,
          below: [
            Text(
              [
                if (installing != null)
                  l10n.agyInstalling((installing * 100).round())
                else if (version != null)
                  l10n.agyVersion(version)
                else if (_read)
                  l10n.agyNotInstalled,
                if (outdated && installing == null)
                  l10n.agyUpdateAvailable(latest),
              ].join(' · '),
              style: SettingsText.description,
            ),
          ],
          trailing: version == null || outdated
              ? IdeButton(
                  label: version == null ? l10n.agyInstall : l10n.agyUpdate,
                  icon: Codicons.cloudDownload,
                  secondary: version != null,
                  spinning: installing != null,
                  onPressed: installing != null || !_read
                      ? null
                      : () => unawaited(_install()),
                )
              : const SizedBox.shrink(),
        ),
        if (version != null)
          SettingsRow(
            label: l10n.agyAccount,
            description: l10n.agyAccountDescription,
            below: [
              if (_manualSignIn != null)
                _manualSignInBox()
              else if (_busy && _signedIn != true)
                Text(l10n.agySigningIn, style: SettingsText.description)
              else if (_signedIn case final signedIn?)
                Text(
                  signedIn ? l10n.agySignedIn(_models) : l10n.agyNotSignedIn,
                  style: SettingsText.description.copyWith(
                    color: signedIn ? AppColors.added : null,
                  ),
                ),
              if (error != null)
                SelectableText(
                  error,
                  style: SettingsText.description.copyWith(
                    color: themeColors['errorForeground'],
                  ),
                ),
            ],
            trailing: switch ((_cancelSignIn, _manualSignIn)) {
              // Signing in, in the browser: given up here.
              (final cancel?, _) => IdeButton(
                label: l10n.commonCancel,
                icon: Codicons.close,
                secondary: true,
                onPressed: cancel.isCompleted
                    ? null
                    : () => setState(cancel.complete),
              ),
              (_, final _?) => IdeButton(
                label: l10n.commonCancel,
                icon: Codicons.close,
                secondary: true,
                onPressed: _cancelManualSignIn,
              ),
              (null, null) => _signedIn == true
                  ? IdeButton(
                      label: l10n.agySignOut,
                      icon: Codicons.signOut,
                      secondary: true,
                      spinning: _busy,
                      onPressed: _busy ? null : () => unawaited(_sign(false)),
                    )
                  : Wrap(
                      spacing: 8,
                      runSpacing: 6,
                      children: [
                        IdeButton(
                          label: l10n.agySignIn,
                          icon: Codicons.account,
                          spinning: _busy,
                          onPressed: _busy
                              ? null
                              : () => unawaited(_sign(true)),
                        ),
                        IdeButton(
                          label: '手动登录',
                          icon: Codicons.key,
                          secondary: true,
                          onPressed: _busy
                              ? null
                              : () => unawaited(_startManualSignIn()),
                        ),
                      ],
                    ),
            },
          )
        else if (error != null)
          SettingsRow(
            label: '',
            below: [
              SelectableText(
                error,
                style: SettingsText.description.copyWith(
                  color: themeColors['errorForeground'],
                ),
              ),
            ],
          ),
        _accountsRow(),
        if (widget.onSaveProxy != null) _proxyRow(),
      ],
    );
  }

  Widget _accountsRow() {
    final slots = _runtime.accounts;
    final activeId = _runtime.activeAccountId;
    return SettingsRow(
      label: '多账号切换',
      description: '支持保存多个独立账号并一键切换，或导入 Cockpit Tools 导出的 JSON。',
      below: [
        if (slots.isNotEmpty) ...[
          const SizedBox(height: 8),
          Container(
            decoration: BoxDecoration(
              color: SettingsColors.card,
              borderRadius: BorderRadius.circular(8),
              border: Border.all(color: SettingsColors.stroke),
            ),
            child: Column(
              children: [
                for (var i = 0; i < slots.length; i++) ...[
                  if (i > 0) Divider(height: 1, color: SettingsColors.divider),
                  Padding(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 10,
                      vertical: 8,
                    ),
                    child: Row(
                      children: [
                        Container(
                          width: 7,
                          height: 7,
                          decoration: BoxDecoration(
                            shape: BoxShape.circle,
                            color: slots[i].id == activeId
                                ? AppColors.added
                                : SettingsColors.textQuaternary,
                          ),
                        ),
                        const SizedBox(width: 8),
                        Expanded(
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              Text(
                                slots[i].displayName,
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: SettingsText.label.copyWith(
                                  fontWeight: slots[i].id == activeId
                                      ? FontWeight.w600
                                      : FontWeight.w400,
                                ),
                              ),
                              if (slots[i].email != null &&
                                  slots[i].label != slots[i].email)
                                Text(
                                  slots[i].label,
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                  style: SettingsText.description.copyWith(
                                    fontSize: 11,
                                  ),
                                ),
                            ],
                          ),
                        ),
                        if (slots[i].id == activeId)
                          Padding(
                            padding: const EdgeInsets.only(right: 8),
                            child: Text(
                              '当前使用',
                              style: SettingsText.description.copyWith(
                                color: AppColors.added,
                                fontSize: 11.5,
                              ),
                            ),
                          )
                        else
                          Padding(
                            padding: const EdgeInsets.only(right: 6),
                            child: IdeButton(
                              label: '切换',
                              secondary: true,
                              onPressed: _busy
                                  ? null
                                  : () => unawaited(_switchAccount(slots[i])),
                            ),
                          ),
                        IdeButton(
                          label: '删除',
                          icon: Codicons.trash,
                          secondary: true,
                          onPressed: _busy
                              ? null
                              : () => unawaited(_removeAccount(slots[i])),
                        ),
                      ],
                    ),
                  ),
                ],
              ],
            ),
          ),
        ],
        if (_accountError != null)
          Padding(
            padding: const EdgeInsets.only(top: 6),
            child: Text(
              _accountError!,
              style: SettingsText.description.copyWith(
                color: themeColors['errorForeground'],
              ),
            ),
          )
        else if (_accountNotice != null)
          Padding(
            padding: const EdgeInsets.only(top: 6),
            child: Text(
              _accountNotice!,
              style: SettingsText.description.copyWith(color: AppColors.added),
            ),
          ),
      ],
      trailing: Wrap(
        spacing: 6,
        runSpacing: 6,
        children: [
          IdeButton(
            label: '添加账号',
            icon: Codicons.add,
            secondary: true,
            onPressed: _busy ? null : () => unawaited(_addAccountSlot()),
          ),
          IdeButton(
            label: '导入 JSON',
            icon: Codicons.cloudUpload,
            secondary: true,
            onPressed: _busy ? null : () => unawaited(_importAccountsDialog()),
          ),
          if (slots.isNotEmpty)
            IdeButton(
              label: '导出',
              icon: Codicons.copy,
              secondary: true,
              onPressed: _exportAccounts,
            ),
        ],
      ),
    );
  }

  Widget _manualSignInBox() {
    final url = _manualUrl;
    return Padding(
      padding: const EdgeInsets.only(top: 8),
      child: Container(
        padding: const EdgeInsets.all(10),
        decoration: BoxDecoration(
          color: SettingsColors.card,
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
                        color: AppColors.code,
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

  Widget _proxyRow() {
    final hasProxy = widget.proxy.trim().isNotEmpty;
    return SettingsRow(
      label: '独立代理',
      description: '仅对 Antigravity 生效（下载、登录与对话）；留空则跟随全局代理设置。',
      below: [
        const SizedBox(height: 6),
        Row(
          children: [
            Expanded(
              child: TextField(
                controller: _proxyController,
                style: SettingsText.path,
                decoration: InputDecoration(
                  isDense: true,
                  hintText: '例如 http://127.0.0.1:7890 或 socks5://127.0.0.1:7890',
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
                onSubmitted: (value) => unawaited(_saveProxy(value)),
              ),
            ),
            const SizedBox(width: 8),
            IdeButton(
              label: '保存',
              spinning: _savingProxy,
              onPressed: _savingProxy
                  ? null
                  : () => unawaited(_saveProxy(_proxyController.text)),
            ),
            if (hasProxy) ...[
              const SizedBox(width: 6),
              IdeButton(
                label: '清除',
                secondary: true,
                onPressed: _savingProxy ? null : () => unawaited(_saveProxy('')),
              ),
            ],
          ],
        ),
        if (_proxyError != null)
          Padding(
            padding: const EdgeInsets.only(top: 6),
            child: Text(
              _proxyError!,
              style: SettingsText.description.copyWith(
                color: themeColors['errorForeground'],
              ),
            ),
          )
        else if (_proxyNotice != null)
          Padding(
            padding: const EdgeInsets.only(top: 6),
            child: Text(
              _proxyNotice!,
              style: SettingsText.description.copyWith(
                color: AppColors.added,
              ),
            ),
          ),
      ],
      trailing: const SizedBox.shrink(),
    );
  }
}
