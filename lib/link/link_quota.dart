import 'dart:async';

import 'package:flutter/foundation.dart'
    show ChangeNotifier, Listenable, VoidCallback;

import '../chat/chat_session.dart';
import '../kernel/agent_kernel.dart' show KernelChoiceKind;
import '../kernel/antigravity/agy_runtime.dart';
import '../kernel/codebuddy/codebuddy_accounts.dart';
import '../kernel/codebuddy/codebuddy_quota.dart';
import '../kernel/kernel_types.dart';
import '../models/codex/codex_service.dart';
import '../models/codex/codex_usage.dart';
import '../models/model_provider.dart';
import '../models/model_providers.dart';

/// A conversation's quota as the phone reads it (see
/// [LinkSessionUpdate.quota]): on a model of ChatGPT accounts, theirs, as
/// the bar under the composer has it (ChatQuotaBar); on Antigravity ACP,
/// its saved account slots; on Claude's own, the plan's limits, as its
/// kernel tells them.
class LinkQuota {
  LinkQuota({required this.providers, required this.codex, AgyRuntime? agy})
    : _agy = agy {
    _agyNotifier = _AgyChangeNotifier(() => this.agy);
  }

  final ModelProviders providers;
  final CodexService codex;
  final AgyRuntime? _agy;
  AgyRuntime get agy => _agy ?? AgyRuntime.local;
  late final _AgyChangeNotifier _agyNotifier;

  /// Tells when what [of] gives may have changed, but for the session's
  /// own (its limits, its model).
  late final Listenable changes = Listenable.merge([
    providers,
    codex,
    _agyNotifier,
    CodeBuddyAccountsStore.instance,
  ]);

  /// The provider of [session]'s model, when it has ChatGPT accounts.
  ModelProvider? _provider(ChatSession session) {
    final ref = parseModelRef(session.selected(KernelChoiceKind.model));
    return switch (providers.provider(ref?.provider)) {
      final provider?
          when provider.protocol.usesAccounts && provider.accounts.isNotEmpty =>
        provider,
      _ => null,
    };
  }

  bool _isAgy(ChatSession session) =>
      _protocolOf(session) == ProviderProtocol.agy;

  bool _isCodeBuddy(ChatSession session) =>
      _protocolOf(session) == ProviderProtocol.codebuddy;

  ProviderProtocol? _protocolOf(ChatSession session) {
    final ref = parseModelRef(session.selected(KernelChoiceKind.model));
    final provider = providers.provider(ref?.provider);
    if (provider == null) return null;
    final model = ref == null ? null : provider.model(ref.model);
    return model != null ? provider.protocolOf(model) : provider.protocol;
  }

  /// [session]'s quota now; null when it has none told here (another
  /// provider's model, an API key).
  Map<String, Object?>? of(ChatSession session) {
    if (_provider(session) case final provider?) {
      return _accounts(session, provider);
    }
    if (_isAgy(session)) {
      return _agyAccounts(session);
    }
    if (_isCodeBuddy(session)) {
      return _codeBuddyAccounts();
    }
    // Another provider's model: its limits are its own.
    if (parseModelRef(session.selected(KernelChoiceKind.model)) != null) {
      return null;
    }
    final limits = session.stats?.limits ?? const <RateLimitWindow>[];
    if (limits.isEmpty) return null;
    final now = DateTime.now();
    final full = [
      for (final limit in limits)
        if (limit.utilization >= 1 && (limit.resetsAt?.isAfter(now) ?? false))
          limit.resetsAt!,
    ];
    final back =
        session.usageLimitResetsAt ??
        full.fold<DateTime?>(
          null,
          (latest, at) => latest == null || at.isAfter(latest) ? at : latest,
        );
    return {
      'provider': session.models?.selected.group?.label ?? 'Claude',
      'back': ?back?.millisecondsSinceEpoch,
      'accounts': [
        {
          'windows': [for (final limit in limits) _limit(limit)],
        },
      ],
    };
  }

  /// Asked again: the accounts', [force]d however lately they were
  /// learned; the plan's only [force]d, as the user asks (with no agent
  /// running, its kernel starts one to ask), and at most so often.
  Future<void> refresh(ChatSession session, {bool force = true}) async {
    if (_provider(session) case final provider?) {
      await codex.refreshUsage(provider, force: force);
    } else if (_isAgy(session)) {
      final accounts = agy.accounts;
      if (force) {
        await Future.wait([
          for (final account in accounts) agy.refreshAccountQuota(account.id),
        ]);
      } else {
        final activeId = agy.activeAccountId;
        final current = accounts.isEmpty
            ? null
            : (activeId == null
                  ? accounts.first
                  : accounts.where((a) => a.id == activeId).firstOrNull ??
                        accounts.first);
        if (current != null &&
            (current.quotas.isEmpty ||
                current.quotaUpdatedAt == null ||
                DateTime.now().difference(current.quotaUpdatedAt!) >=
                    CodexService.usageMaxAge)) {
          await agy.refreshAccountQuota(current.id);
        }
      }
    } else if (_isCodeBuddy(session)) {
      final store = CodeBuddyAccountsStore.instance;
      if (force) {
        for (final acc in store.accounts) {
          final res = await fetchCodeBuddyQuota(
            acc,
            proxy: store.effectiveProxyFor(acc),
          );
          if (res.account.accessToken != acc.accessToken) {
            store.upsertAccount(res.account);
          }
          store.updateQuota(acc.id, res.quota);
        }
      } else if (store.activeAccount case final current?) {
        final res = await fetchCodeBuddyQuota(
          current,
          proxy: store.effectiveProxyFor(current),
        );
        if (res.account.accessToken != current.accessToken) {
          store.upsertAccount(res.account);
        }
        store.updateQuota(current.id, res.quota);
      }
    } else if (force &&
        parseModelRef(session.selected(KernelChoiceKind.model)) == null) {
      await session.refreshUsage();
    }
  }

  Map<String, Object?> _codeBuddyAccounts() {
    final store = CodeBuddyAccountsStore.instance;
    final accounts = store.accounts;
    final activeId = store.activeAccount?.id;
    return {
      'provider': 'CodeBuddy',
      'codebuddy': true,
      'accounts': [
        for (final account in accounts)
          {
            'id': account.id,
            'name': account.displayName,
            'plan': account.variant == CodeBuddyVariant.ai ? 'AI' : 'CN',
            if (account.id == activeId) 'current': true,
            'at': ?account.quota?.updatedAt?.millisecondsSinceEpoch,
            if (account.quota case final q?
                when q.effectiveTotal > 0 || q.error == null)
              'summary':
                  '当前总积分 ${formatCodeBuddyCredits(q.effectiveRemaining)} / ${formatCodeBuddyCredits(q.effectiveTotal)} (${q.percentRemaining}%)',
            'windows': [
              for (final pkg
                  in account.quota?.packages ?? const <CodeBuddyCreditPackage>[])
                {
                  'name': pkg.displayName,
                  'left': pkg.percentRemaining,
                  'resets': ?pkg.expireAt?.millisecondsSinceEpoch,
                  'match': true,
                },
            ],
          },
      ],
    };
  }

  Map<String, Object?> _agyAccounts(ChatSession session) {
    final accounts = agy.accounts;
    final activeId = agy.activeAccountId;
    final model = parseModelRef(session.selected(KernelChoiceKind.model))?.model;
    return {
      'provider': 'Antigravity',
      'agy': true,
      'accounts': [
        for (final account in accounts)
          () {
            final matched = _agyTilesForModel(account.quotas, model).toSet();
            return {
              'id': account.id,
              'name': account.email ?? account.label,
              'plan': ?account.plan,
              if (account.id == activeId ||
                  (activeId == null && identical(account, accounts.first)))
                'current': true,
              'at': ?account.quotaUpdatedAt?.millisecondsSinceEpoch,
              'windows': [
                for (final tile in account.quotas)
                  {
                    'name': tile.label,
                    'left': tile.percentage,
                    'resets': ?tile.resetsAt?.millisecondsSinceEpoch,
                    if (matched.contains(tile)) 'match': true,
                  },
              ],
            };
          }(),
      ],
    };
  }

  static List<AgyQuotaTile> _agyTilesForModel(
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

  Map<String, Object?> _accounts(ChatSession session, ModelProvider provider) {
    final model = parseModelRef(session.selected(KernelChoiceKind.model))
        ?.model;
    final current = codex
        .accountForModel(provider, session: session.sessionId, model: model)
        ?.id;
    return {
      'provider': provider.name,
      'back': ?codex.backAtFor(provider, model: model)?.millisecondsSinceEpoch,
      'accounts': [
        for (final account in provider.accounts)
          if (codex.usage(provider.id, account.id) case final usage)
            {
              'name': account.displayName,
              'plan': ?(usage?.plan ?? account.plan),
              if (account.id == current) 'current': true,
              if (!account.enabled || codex.signedOut(provider.id, account.id))
                'off': true,
              'until': ?codex
                  .limitedUntilFor(provider.id, account.id, model: model)
                  ?.millisecondsSinceEpoch,
              'error': ?codex.error(provider.id, account.id),
              'at': ?usage?.at.millisecondsSinceEpoch,
              'windows': [
                // Those of the conversation's model, where an account's
                // quota is of some (Antigravity's groups).
                for (final window
                    in usage?.windowsFor(model) ?? const <CodexWindow>[])
                  {
                    'minutes': ?window.minutes,
                    'name': ?window.name,
                    'left': window.leftPercent.round(),
                    'resets': ?window.resetsAt?.millisecondsSinceEpoch,
                  },
              ],
            },
      ],
    };
  }

  /// A limit as Claude Code names it (`5-hour limit`, `Weekly Opus
  /// limit`): how long, and of what, for the phone to say in its words.
  static Map<String, Object?> _limit(RateLimitWindow limit) {
    final label = limit.label;
    final scoped = RegExp(r'^Weekly (.+) limit$').firstMatch(label);
    final resets = limit.resetsAt;
    // Past its reset, the window starts over.
    final over = resets != null && !resets.isAfter(DateTime.now());
    return {
      ...switch (label) {
        '5-hour limit' => {'minutes': 300},
        'Weekly limit' => {'minutes': 10080},
        _ when scoped != null => {'minutes': 10080, 'name': scoped.group(1)},
        _ => {'name': label},
      },
      'left': over
          ? 100
          : ((1 - limit.utilization) * 100).clamp(0, 100).round(),
      'resets': ?resets?.millisecondsSinceEpoch,
    };
  }
}

class _AgyChangeNotifier extends ChangeNotifier {
  _AgyChangeNotifier(this._runtime);

  final AgyRuntime Function() _runtime;
  StreamSubscription<void>? _sub;

  @override
  void addListener(VoidCallback listener) {
    final had = hasListeners;
    super.addListener(listener);
    if (!had && hasListeners) {
      _sub = _runtime().onAccountsChanged.listen((_) => notifyListeners());
    }
  }

  @override
  void removeListener(VoidCallback listener) {
    super.removeListener(listener);
    if (!hasListeners) {
      unawaited(_sub?.cancel());
      _sub = null;
    }
  }

  @override
  void dispose() {
    unawaited(_sub?.cancel());
    _sub = null;
    super.dispose();
  }
}
