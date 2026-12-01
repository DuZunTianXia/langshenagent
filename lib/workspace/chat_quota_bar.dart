import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../chat/chat_session.dart';
import '../chat/floating/floating_layer.dart';
import '../chat/panels/limit_reset_panel.dart' show resetTime;
import '../chat/widgets/hover_builder.dart';
import '../ide/ide_hover.dart';
import '../ide/ide_menu.dart' show IdeMenuColors;
import '../kernel/agent_kernel.dart' show KernelChoiceKind;
import '../kernel/antigravity/agy_runtime.dart';
import '../l10n/l10n.dart';
import '../models/codex/codex_quota_format.dart';
import '../models/codex/codex_service.dart';
import '../models/codex/codex_usage.dart';
import '../models/model_provider.dart';
import '../models/model_providers.dart';
import '../models/model_runtime.dart' show codexService;
import '../theme/app_theme.dart';
import '../theme/codicons.dart';
import '../theme/workbench_theme.dart' show themeColors;

/// Under the composer: its branch and, on a model of ChatGPT accounts,
/// how much quota is left: the conversation's account's, and how many
/// can take a request; a click lists them all.
///
/// Kept fresh while shown: the account a reply came from by its headers,
/// the others asked again each [CodexService.usageMaxAge], and as a
/// window of one starts over.
class ChatQuotaBar extends StatefulWidget {
  const ChatQuotaBar({
    super.key,
    required this.session,
    required this.branch,
    this.providers,
    this.codex,
    this.agy,
  });

  final ChatSession session;
  final Widget branch;
  final ModelProviders? providers;
  final CodexService? codex;
  final AgyRuntime? agy;

  @override
  State<ChatQuotaBar> createState() => _ChatQuotaBarState();
}

class _ChatQuotaBarState extends State<ChatQuotaBar>
    with WidgetsBindingObserver {
  late ModelProviders _providers;
  late CodexService _codex;
  late AgyRuntime _agy;
  StreamSubscription<void>? _agySub;

  /// The provider of the model picked, when its accounts are shown.
  String? _providerId;
  String? _modelId;
  bool _wasAgy = false;
  Timer? _poll;
  Timer? _reset;
  bool _hidden = false;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _listen();
  }

  void _listen() {
    _providers = widget.providers ?? ModelProviders.current;
    _codex = widget.codex ?? codexService;
    _agy = widget.agy ?? AgyRuntime.local;
    widget.session.addListener(_sessionChanged);
    _providers.addListener(_providersChanged);
    _codex.addListener(_quotaChanged);
    _agySub = _agy.onAccountsChanged.listen((_) {
      if (!mounted) return;
      _quotaChanged();
    });
    _providerId = _provider?.id;
    _modelId = _model;
    _wasAgy = _isAgy;
    _watch();
  }

  void _unlisten(ChatSession session) {
    session.removeListener(_sessionChanged);
    _providers.removeListener(_providersChanged);
    _codex.removeListener(_quotaChanged);
    unawaited(_agySub?.cancel());
    _agySub = null;
  }

  @override
  void didUpdateWidget(ChatQuotaBar oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.session != widget.session ||
        oldWidget.providers != widget.providers ||
        oldWidget.codex != widget.codex ||
        oldWidget.agy != widget.agy) {
      _unlisten(oldWidget.session);
      _listen();
    }
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _unlisten(widget.session);
    _poll?.cancel();
    _reset?.cancel();
    super.dispose();
  }

  /// The provider of the model picked, when it has ChatGPT accounts.
  ModelProvider? get _provider {
    final ref = parseModelRef(widget.session.selected(KernelChoiceKind.model));
    return switch (_providers.provider(ref?.provider)) {
      final provider?
          when provider.protocol.usesAccounts && provider.accounts.isNotEmpty =>
        provider,
      _ => null,
    };
  }

  /// Whether the model picked speaks Antigravity ACP ([ProviderProtocol.agy]).
  bool get _isAgy {
    final ref = parseModelRef(widget.session.selected(KernelChoiceKind.model));
    final provider = _providers.provider(ref?.provider);
    if (provider == null) return false;
    final model = ref == null ? null : provider.model(ref.model);
    return (model != null
            ? provider.protocolOf(model)
            : provider.protocol) ==
        ProviderProtocol.agy;
  }

  AgyAccountSlot? get _activeAgyAccount {
    final accounts = _agy.accounts;
    if (accounts.isEmpty) return null;
    final activeId = _agy.activeAccountId;
    if (activeId == null) return accounts.first;
    return accounts.where((a) => a.id == activeId).firstOrNull ?? accounts.first;
  }

  /// The model picked, by its id at its provider.
  String? get _model =>
      parseModelRef(widget.session.selected(KernelChoiceKind.model))?.model;

  /// The session tells of each streamed word: only another provider or
  /// model picked matters here (the windows shown are the model's, where
  /// an account's quota is of some); the account a reply took, the quota
  /// tells.
  void _sessionChanged() {
    final id = _provider?.id;
    final model = _model;
    final isAgy = _isAgy;
    if (id == _providerId && model == _modelId && isAgy == _wasAgy) return;
    _modelId = model;
    if (id == _providerId && isAgy == _wasAgy) {
      setState(() {});
      return;
    }
    _providerId = id;
    _wasAgy = isAgy;
    setState(() {});
    _watch();
  }

  /// An account added or taken out of use: its quota asked for.
  void _providersChanged() {
    _providerId = _provider?.id;
    _wasAgy = _isAgy;
    setState(() {});
    _watch();
  }

  /// One learned may start over at another time.
  void _quotaChanged() {
    setState(() {});
    _watch(ask: false);
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    final hidden =
        state == AppLifecycleState.hidden ||
        state == AppLifecycleState.paused ||
        state == AppLifecycleState.detached;
    if (hidden == _hidden) return;
    _hidden = hidden;
    _watch();
  }

  /// Asks for the quota not known or old ([ask]), and times the next
  /// asking: every [CodexService.usageMaxAge], and as the first window
  /// starts over. None while the app is hidden.
  void _watch({bool ask = true}) {
    final provider = _provider;
    final isAgy = _isAgy;
    if ((provider == null && !isAgy) || _hidden) {
      _poll?.cancel();
      _poll = null;
      _reset?.cancel();
      _reset = null;
      return;
    }
    if (ask) {
      if (provider != null) _refresh(provider);
      if (isAgy) _refreshAgy();
    }
    _poll ??= Timer.periodic(CodexService.usageMaxAge, (_) {
      if (_provider case final provider?) _refresh(provider);
      if (_isAgy) _refreshAgy();
    });
    _reset?.cancel();
    _reset = null;
    final now = DateTime.now();
    DateTime? next;
    if (provider != null) {
      for (final account in provider.accounts) {
        for (final at in [
          ?_codex.limitedUntil(provider.id, account.id),
          for (final window
              in _codex.usage(provider.id, account.id)?.windows ??
                  const <CodexWindow>[])
            ?window.resetsAt,
        ]) {
          if (at.isAfter(now) && (next == null || at.isBefore(next))) next = at;
        }
      }
    } else if (isAgy) {
      for (final tile
          in _activeAgyAccount?.quotas ?? const <AgyQuotaTile>[]) {
        final at = tile.resetsAt;
        if (at != null &&
            at.isAfter(now) &&
            (next == null || at.isBefore(next))) {
          next = at;
        }
      }
    }
    // Further on, the poll is there first.
    if (next != null && next.difference(now) < CodexService.usageMaxAge) {
      _reset = Timer(next.difference(now) + const Duration(seconds: 2), () {
        _reset = null;
        if (!mounted) return;
        setState(() {});
        _watch();
      });
    }
  }

  void _refresh(ModelProvider provider, {bool force = false}) {
    unawaited(
      _codex.refreshUsage(provider, force: force).catchError((Object error) {
        // Each account's failure is kept as its error.
        debugPrint('Quota of ${provider.name} not asked: $error');
      }),
    );
  }

  void _refreshAgy({bool force = false}) {
    final current = _activeAgyAccount;
    if (current == null) return;
    final updatedAt = current.quotaUpdatedAt;
    if (!force &&
        current.quotas.isNotEmpty &&
        updatedAt != null &&
        DateTime.now().difference(updatedAt) < CodexService.usageMaxAge) {
      return;
    }
    unawaited(
      _agy.refreshAccountQuota(current.id).catchError((Object error) {
        debugPrint('Quota of Antigravity not asked: $error');
        return null;
      }),
    );
  }

  @override
  Widget build(BuildContext context) {
    final provider = _provider;
    final isAgy = provider == null && _isAgy;
    if (provider == null && !isAgy) return widget.branch;
    return LayoutBuilder(
      builder: (context, constraints) => Wrap(
        crossAxisAlignment: WrapCrossAlignment.center,
        runSpacing: 4,
        children: [
          ConstrainedBox(
            constraints: BoxConstraints(
              maxWidth: math.min(240, constraints.maxWidth),
            ),
            child: widget.branch,
          ),
          Padding(
            padding: const EdgeInsets.only(left: 2),
            child: ConstrainedBox(
              constraints: BoxConstraints(maxWidth: constraints.maxWidth - 2),
              child: provider != null
                  ? _QuotaPill(
                      provider: provider,
                      codex: _codex,
                      session: widget.session.sessionId,
                      model: _model,
                      onRefresh: () => _refresh(provider, force: true),
                    )
                  : _AgyQuotaPill(
                      agy: _agy,
                      model: _model,
                      onRefresh: () => _refreshAgy(force: true),
                    ),
            ),
          ),
        ],
      ),
    );
  }
}

/// How much the conversation's account has left; a click lists them all.
class _QuotaPill extends StatefulWidget {
  const _QuotaPill({
    required this.provider,
    required this.codex,
    required this.session,
    required this.model,
    required this.onRefresh,
  });

  final ModelProvider provider;
  final CodexService codex;
  final String? session;

  /// The model picked: where an account's quota is of some models
  /// (Antigravity's groups), only those it draws on show.
  final String? model;
  final VoidCallback onRefresh;

  @override
  State<_QuotaPill> createState() => _QuotaPillState();
}

class _QuotaPillState extends State<_QuotaPill> {
  final _tapRegion = Object();
  final _focus = FocusNode(skipTraversal: true);
  bool _open = false;

  void _setOpen(bool open) {
    if (_open == open) return;
    setState(() => _open = open);
  }

  @override
  void dispose() {
    _focus.dispose();
    super.dispose();
  }

  /// Each account's short name: its address's before the @, numbered
  /// where two are alike.
  static Map<String, String> _names(List<ProviderAccount> accounts) {
    String short(ProviderAccount account) {
      final name = account.displayName.split('@').first;
      return name.characters.length > 16
          ? '${name.characters.take(15)}…'
          : name;
    }

    final names = [for (final account in accounts) short(account)];
    return {
      for (final (index, account) in accounts.indexed)
        account.id: names.where((name) => name == names[index]).length > 1
            ? '${names[index]} (${index + 1})'
            : names[index],
    };
  }

  @override
  Widget build(BuildContext context) {
    final l10n = context.l10n;
    final provider = widget.provider;
    final codex = widget.codex;
    final now = DateTime.now();
    final inUse = [
      for (final account in provider.accounts)
        if (account.enabled && !codex.signedOut(provider.id, account.id))
          account,
    ];
    final free = inUse
        .where(
          (account) =>
              codex.limitedUntilFor(
                provider.id,
                account.id,
                model: widget.model,
              ) ==
              null,
        )
        .length;
    final current = codex.accountForModel(
      provider,
      session: widget.session,
      model: widget.model,
    );
    final back = codex.backAtFor(provider, model: widget.model);
    final usage = current == null ? null : codex.usage(provider.id, current.id);
    final String label;
    final bool warn;
    if (back != null) {
      warn = true;
      label = l10n.quotaBarAllOut(resetTime(back.toLocal(), l10n, now: now));
    } else if (current == null) {
      warn = true;
      label = l10n.quotaBarNone;
    } else {
      label = [
        if (provider.accounts.length > 1)
          ?_names(provider.accounts)[current.id],
        if (usage == null || usage.windows.isEmpty)
          l10n.modelsAccountQuotaUnknown
        else
          for (final (i, window) in usage.windowsFor(widget.model).indexed)
            l10n.quotaBarWindowLeft(
              quotaLabelBeforeText(l10n, _windowName(l10n, usage, window, i)),
              window.leftPercent.round(),
            ),
        if (inUse.length > 1) l10n.quotaBarAvailable(free, inUse.length),
      ].join(' · ');
      warn = (usage?.windowsFor(widget.model) ?? const <CodexWindow>[]).any(
        (window) => window.usedPercent >= 90,
      );
    }
    final color = warn ? AppColors.caution : AppColors.textFaint;
    final colors = themeColors;
    Widget pill = HoverBuilder(
      cursor: SystemMouseCursors.click,
      builder: (context, hovered) => Container(
        height: 22,
        padding: const EdgeInsets.symmetric(horizontal: 6),
        decoration: BoxDecoration(
          color: _open
              ? colors['toolbar.activeBackground']
              : hovered
              ? colors['toolbar.hoverBackground']
              : Colors.transparent,
          borderRadius: BorderRadius.circular(11),
        ),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(
              warn ? Codicons.warning : Codicons.dashboard,
              size: 13,
              color: color,
            ),
            const SizedBox(width: 4),
            Flexible(
              child: Text(
                label,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(color: color, fontSize: 12),
              ),
            ),
          ],
        ),
      ),
    );
    pill = FocusableActionDetector(
      focusNode: _focus,
      shortcuts: const {
        SingleActivator(LogicalKeyboardKey.escape): DismissIntent(),
      },
      actions: {
        DismissIntent: CallbackAction<DismissIntent>(
          onInvoke: (_) {
            _setOpen(false);
            return null;
          },
        ),
      },
      child: GestureDetector(
        behavior: HitTestBehavior.opaque,
        onTap: () {
          _focus.requestFocus();
          _setOpen(!_open);
        },
        child: Semantics(
          button: true,
          label: '${provider.name}: $label',
          excludeSemantics: true,
          child: pill,
        ),
      ),
    );
    return FloatingLayer(
      visible: _open,
      tapRegionGroupId: _tapRegion,
      onTapOutside: () => _setOpen(false),
      builder: (context) => _QuotaPanel(
        provider: provider,
        codex: codex,
        session: widget.session,
        model: widget.model,
        onRefresh: widget.onRefresh,
      ),
      child: TapRegion(groupId: _tapRegion, child: pill),
    );
  }
}

/// [window]'s name, the [index]th of [usage]'s shown: as long as it is,
/// and of what; else the shorter or the longer.
String _windowName(
  AppLocalizations l10n,
  CodexUsage usage,
  CodexWindow window,
  int index,
) => quotaWindowLabel(
  l10n,
  window,
  fallback: identical(window, usage.secondary) || index > 0
      ? l10n.modelsQuotaLongWindow
      : l10n.modelsQuotaShortWindow,
);

/// Each account, how much of each window it has left and when that
/// starts over; the conversation's marked.
class _QuotaPanel extends StatelessWidget {
  const _QuotaPanel({
    required this.provider,
    required this.codex,
    required this.session,
    required this.model,
    required this.onRefresh,
  });

  final ModelProvider provider;
  final CodexService codex;
  final String? session;
  final String? model;
  final VoidCallback onRefresh;

  @override
  Widget build(BuildContext context) {
    final l10n = context.l10n;
    // Its quota as it comes: in the overlay, it is not built again with
    // the pill.
    return ListenableBuilder(
      listenable: codex,
      builder: (context, _) {
        final current = codex
            .accountForModel(provider, session: session, model: model)
            ?.id;
        return Container(
          width: 320,
          constraints: const BoxConstraints(maxHeight: 420),
          decoration: BoxDecoration(
            color: IdeMenuColors.background,
            borderRadius: BorderRadius.circular(8),
            border: Border.all(color: IdeMenuColors.border),
            boxShadow: themeColors.highContrast ? null : IdeHoverColors.shadow,
          ),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Padding(
                padding: const EdgeInsets.fromLTRB(12, 6, 6, 0),
                child: Row(
                  children: [
                    Expanded(
                      child: Text(
                        provider.name,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          color: AppColors.text,
                          fontSize: 12,
                          fontWeight: FontWeight.w600,
                        ),
                      ),
                    ),
                    IdeActionButton(
                      icon: Codicons.refresh,
                      tooltip: l10n.quotaBarRefresh,
                      iconSize: 14,
                      onPressed: onRefresh,
                    ),
                  ],
                ),
              ),
              Flexible(
                child: SingleChildScrollView(
                  primary: false,
                  padding: const EdgeInsets.fromLTRB(12, 0, 12, 10),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      for (final account in provider.accounts)
                        _AccountQuota(
                          key: ValueKey(account.id),
                          account: account,
                          current: account.id == current,
                          usage: codex.usage(provider.id, account.id),
                          error: codex.error(provider.id, account.id),
                          limitedUntil: codex.limitedUntilFor(
                            provider.id,
                            account.id,
                            model: model,
                          ),
                        ),
                    ],
                  ),
                ),
              ),
            ],
          ),
        );
      },
    );
  }
}

class _AccountQuota extends StatelessWidget {
  const _AccountQuota({
    super.key,
    required this.account,
    required this.current,
    required this.usage,
    required this.error,
    required this.limitedUntil,
  });

  final ProviderAccount account;
  final bool current;
  final CodexUsage? usage;
  final String? error;
  final DateTime? limitedUntil;

  @override
  Widget build(BuildContext context) {
    final l10n = context.l10n;
    final now = DateTime.now();
    final usage = this.usage;
    final faint = TextStyle(color: AppColors.textFaint, fontSize: 11);
    final states = [
      if (!account.enabled) l10n.modelsAccountDisabled,
      if (limitedUntil case final until?)
        l10n.quotaBarBackAt(resetTime(until.toLocal(), l10n, now: now)),
    ];
    return Opacity(
      opacity: account.enabled ? 1 : 0.6,
      child: Padding(
        padding: const EdgeInsets.only(top: 8),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                Flexible(
                  child: Text(
                    account.displayName,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(color: AppColors.text, fontSize: 12),
                  ),
                ),
                if (current) ...[
                  const SizedBox(width: 6),
                  Text(
                    l10n.quotaBarThisChat,
                    style: TextStyle(color: AppColors.accent, fontSize: 11),
                  ),
                ],
                if (usage?.plan ?? account.plan case final plan?) ...[
                  const SizedBox(width: 6),
                  Text(plan, style: faint),
                ],
              ],
            ),
            if (states.isNotEmpty)
              Text(
                states.join(' · '),
                style: TextStyle(color: AppColors.caution, fontSize: 11),
              ),
            if (usage == null || usage.windows.isEmpty)
              Text(l10n.modelsAccountQuotaUnknown, style: faint)
            else
              for (final (i, window) in usage.windows.indexed)
                _WindowLine(
                  name: _windowName(l10n, usage, window, i),
                  window: window,
                ),
            if (error case final error?)
              Text(
                error,
                maxLines: 2,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(
                  color: themeColors['errorForeground'],
                  fontSize: 11,
                ),
              ),
            if (usage != null)
              Text(
                l10n.modelsQuotaLastUpdated(
                  resetTime(usage.at.toLocal(), l10n, now: now),
                ),
                style: faint,
              ),
          ],
        ),
      ),
    );
  }
}

/// A window: a bar of what is left, how much, and when it starts over.
class _WindowLine extends StatelessWidget {
  const _WindowLine({required this.name, required this.window});

  final String name;
  final CodexWindow window;

  @override
  Widget build(BuildContext context) => _QuotaBarLine(
    name: name,
    labelWidth: window.name == null ? 52 : 112,
    leftPercent: window.leftPercent,
    resetsAt: window.resetsAt,
  );
}

class _QuotaBarLine extends StatelessWidget {
  const _QuotaBarLine({
    required this.name,
    required this.labelWidth,
    required this.leftPercent,
    this.resetsAt,
  });

  final String name;
  final double labelWidth;
  final double leftPercent;
  final DateTime? resetsAt;

  @override
  Widget build(BuildContext context) {
    final l10n = context.l10n;
    final left = leftPercent.clamp(0.0, 100.0);
    final color = left <= 10
        ? themeColors['errorForeground']
        : left <= 30
        ? AppColors.caution
        : AppColors.added;
    final style = TextStyle(color: AppColors.textMuted, fontSize: 11);
    return Padding(
      padding: const EdgeInsets.only(top: 3),
      child: Row(
        children: [
          SizedBox(
            width: labelWidth,
            child: Text(
              name,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: style,
            ),
          ),
          Container(
            width: 72,
            height: 4,
            alignment: AlignmentDirectional.centerStart,
            decoration: BoxDecoration(
              color: AppColors.textFaint.withValues(alpha: 0.3),
              borderRadius: BorderRadius.circular(2),
            ),
            child: FractionallySizedBox(
              widthFactor: left / 100,
              child: Container(
                decoration: BoxDecoration(
                  color: color,
                  borderRadius: BorderRadius.circular(2),
                ),
              ),
            ),
          ),
          const SizedBox(width: 8),
          Flexible(
            child: Text(
              [
                l10n.modelsQuotaRemaining(left.round()),
                if (resetsAt case final at?)
                  quotaResets(l10n, at, DateTime.now()),
              ].join(' · '),
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: style,
            ),
          ),
        ],
      ),
    );
  }
}

class _AgyQuotaPill extends StatefulWidget {
  const _AgyQuotaPill({
    required this.agy,
    required this.model,
    required this.onRefresh,
  });

  final AgyRuntime agy;
  final String? model;
  final VoidCallback onRefresh;

  @override
  State<_AgyQuotaPill> createState() => _AgyQuotaPillState();
}

class _AgyQuotaPillState extends State<_AgyQuotaPill> {
  final _tapRegion = Object();
  final _focus = FocusNode(skipTraversal: true);
  bool _open = false;

  void _setOpen(bool open) {
    if (_open == open) return;
    setState(() => _open = open);
  }

  @override
  void dispose() {
    _focus.dispose();
    super.dispose();
  }

  static List<AgyQuotaTile> _tilesForModel(
    List<AgyQuotaTile> tiles,
    String? model,
  ) {
    if (tiles.isEmpty || model == null || model.isEmpty) return tiles;
    final lower = model.toLowerCase();
    final family = lower.contains('claude')
        ? 'claude'
        : lower.contains('gemini')
        ? 'gemini'
        : null;
    if (family == null) return tiles;
    final filtered = [
      for (final tile in tiles)
        if (tile.label.toLowerCase().contains(family)) tile,
    ];
    return filtered.isEmpty ? tiles : filtered;
  }

  static String _shortAccountName(AgyAccountSlot account) {
    final base = account.label.trim().isNotEmpty
        ? account.label.trim()
        : (account.email ?? '').split('@').first;
    return base.characters.length > 16
        ? '${base.characters.take(15)}…'
        : base;
  }

  @override
  Widget build(BuildContext context) {
    final l10n = context.l10n;
    final accounts = widget.agy.accounts;
    final activeId = widget.agy.activeAccountId;
    final current = accounts.isEmpty
        ? null
        : (activeId == null
              ? accounts.first
              : accounts.where((a) => a.id == activeId).firstOrNull ??
                    accounts.first);
    final shownTiles = current == null
        ? const <AgyQuotaTile>[]
        : _tilesForModel(current.quotas, widget.model);
    final warn = current == null || shownTiles.any((t) => t.percentage <= 10);
    final String label;
    if (current == null) {
      label = l10n.quotaBarNone;
    } else {
      final accountName = accounts.length > 1 ? _shortAccountName(current) : '';
      label = [
        if (accountName.isNotEmpty) accountName,
        if (shownTiles.isEmpty)
          l10n.modelsAccountQuotaUnknown
        else
          for (final tile in shownTiles) '${tile.label} ${tile.percentage}%',
      ].join(' · ');
    }
    final color = warn ? AppColors.caution : AppColors.textFaint;
    final colors = themeColors;
    Widget pill = HoverBuilder(
      cursor: SystemMouseCursors.click,
      builder: (context, hovered) => Container(
        height: 22,
        padding: const EdgeInsets.symmetric(horizontal: 6),
        decoration: BoxDecoration(
          color: _open
              ? colors['toolbar.activeBackground']
              : hovered
              ? colors['toolbar.hoverBackground']
              : Colors.transparent,
          borderRadius: BorderRadius.circular(11),
        ),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(
              warn ? Codicons.warning : Codicons.dashboard,
              size: 13,
              color: color,
            ),
            const SizedBox(width: 4),
            Flexible(
              child: Text(
                label,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(color: color, fontSize: 12),
              ),
            ),
          ],
        ),
      ),
    );
    pill = FocusableActionDetector(
      focusNode: _focus,
      shortcuts: const {
        SingleActivator(LogicalKeyboardKey.escape): DismissIntent(),
      },
      actions: {
        DismissIntent: CallbackAction<DismissIntent>(
          onInvoke: (_) {
            _setOpen(false);
            return null;
          },
        ),
      },
      child: GestureDetector(
        behavior: HitTestBehavior.opaque,
        onTap: () {
          _focus.requestFocus();
          _setOpen(!_open);
        },
        child: Semantics(
          button: true,
          label: 'Antigravity: $label',
          excludeSemantics: true,
          child: pill,
        ),
      ),
    );
    return FloatingLayer(
      visible: _open,
      tapRegionGroupId: _tapRegion,
      onTapOutside: () => _setOpen(false),
      builder: (context) => _AgyQuotaPanel(
        agy: widget.agy,
        onRefresh: () {
          for (final account in widget.agy.accounts) {
            unawaited(
              widget.agy.refreshAccountQuota(account.id).catchError((
                Object error,
              ) {
                debugPrint('Quota of Antigravity not asked: $error');
                return null;
              }),
            );
          }
          if (widget.agy.accounts.isEmpty) widget.onRefresh();
        },
        onSwitch: (account) {
          if (widget.agy.switchAccount(account.id)) {
            _setOpen(false);
            final updatedAt = account.quotaUpdatedAt;
            if (account.quotas.isEmpty ||
                updatedAt == null ||
                DateTime.now().difference(updatedAt) >=
                    CodexService.usageMaxAge) {
              unawaited(
                widget.agy.refreshAccountQuota(account.id).catchError((
                  Object error,
                ) {
                  debugPrint('Quota of Antigravity not asked: $error');
                  return null;
                }),
              );
            }
          }
        },
      ),
      child: TapRegion(groupId: _tapRegion, child: pill),
    );
  }
}

class _AgyQuotaPanel extends StatelessWidget {
  const _AgyQuotaPanel({
    required this.agy,
    required this.onRefresh,
    required this.onSwitch,
  });

  final AgyRuntime agy;
  final VoidCallback onRefresh;
  final void Function(AgyAccountSlot account) onSwitch;

  @override
  Widget build(BuildContext context) {
    final l10n = context.l10n;
    return StreamBuilder<void>(
      stream: agy.onAccountsChanged,
      builder: (context, _) {
        final accounts = agy.accounts;
        final activeId = agy.activeAccountId;
        final now = DateTime.now();
        final faint = TextStyle(color: AppColors.textFaint, fontSize: 11);
        return Container(
          width: 320,
          constraints: const BoxConstraints(maxHeight: 420),
          decoration: BoxDecoration(
            color: IdeMenuColors.background,
            borderRadius: BorderRadius.circular(8),
            border: Border.all(color: IdeMenuColors.border),
            boxShadow: themeColors.highContrast ? null : IdeHoverColors.shadow,
          ),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Padding(
                padding: const EdgeInsets.fromLTRB(12, 6, 6, 0),
                child: Row(
                  children: [
                    Expanded(
                      child: Text(
                        'Antigravity',
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          color: AppColors.text,
                          fontSize: 12,
                          fontWeight: FontWeight.w600,
                        ),
                      ),
                    ),
                    IdeActionButton(
                      icon: Codicons.refresh,
                      tooltip: l10n.quotaBarRefresh,
                      iconSize: 14,
                      onPressed: onRefresh,
                    ),
                  ],
                ),
              ),
              Flexible(
                child: SingleChildScrollView(
                  primary: false,
                  padding: const EdgeInsets.fromLTRB(12, 0, 12, 10),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      if (accounts.isEmpty)
                        Padding(
                          padding: const EdgeInsets.only(top: 8),
                          child: Text(l10n.quotaBarNone, style: faint),
                        )
                      else
                        for (final account in accounts)
                          () {
                            final isCurrent =
                                account.id == activeId ||
                                (activeId == null &&
                                    identical(account, accounts.first));
                            final card = Padding(
                              padding: const EdgeInsets.symmetric(
                                horizontal: 6,
                                vertical: 5,
                              ),
                              child: Column(
                                crossAxisAlignment: CrossAxisAlignment.start,
                                children: [
                                  Row(
                                    children: [
                                      Flexible(
                                        child: Text(
                                          account.email ?? account.label,
                                          maxLines: 1,
                                          overflow: TextOverflow.ellipsis,
                                          style: TextStyle(
                                            color: AppColors.text,
                                            fontSize: 12,
                                          ),
                                        ),
                                      ),
                                      if (isCurrent) ...[
                                        const SizedBox(width: 6),
                                        Text(
                                          l10n.quotaBarThisChat,
                                          style: TextStyle(
                                            color: AppColors.accent,
                                            fontSize: 11,
                                          ),
                                        ),
                                      ],
                                      if (account.plan case final plan?) ...[
                                        const SizedBox(width: 6),
                                        Text(plan, style: faint),
                                      ],
                                    ],
                                  ),
                                  if (account.quotas.isEmpty)
                                    Text(
                                      l10n.modelsAccountQuotaUnknown,
                                      style: faint,
                                    )
                                  else
                                    for (final tile in account.quotas)
                                      _QuotaBarLine(
                                        name: tile.label,
                                        labelWidth: 112,
                                        leftPercent: tile.percentage.toDouble(),
                                        resetsAt: tile.resetsAt,
                                      ),
                                  if (account.quotaUpdatedAt case final at?)
                                    Text(
                                      l10n.modelsQuotaLastUpdated(
                                        resetTime(at.toLocal(), l10n, now: now),
                                      ),
                                      style: faint,
                                    ),
                                ],
                              ),
                            );
                            if (isCurrent) {
                              return Padding(
                                padding: const EdgeInsets.only(top: 4),
                                child: card,
                              );
                            }
                            return Padding(
                              padding: const EdgeInsets.only(top: 4),
                              child: HoverBuilder(
                                cursor: SystemMouseCursors.click,
                                builder: (context, hovered) => GestureDetector(
                                  behavior: HitTestBehavior.opaque,
                                  onTap: () => onSwitch(account),
                                  child: Container(
                                    decoration: BoxDecoration(
                                      color: hovered
                                          ? themeColors['toolbar.hoverBackground']
                                          : Colors.transparent,
                                      borderRadius: BorderRadius.circular(6),
                                    ),
                                    child: card,
                                  ),
                                ),
                              ),
                            );
                          }(),
                    ],
                  ),
                ),
              ),
            ],
          ),
        );
      },
    );
  }
}
