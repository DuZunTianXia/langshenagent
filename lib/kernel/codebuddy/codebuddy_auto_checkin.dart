import 'dart:async';

import 'codebuddy_accounts.dart';
import 'codebuddy_checkin.dart';
import 'codebuddy_quota.dart';

typedef CodeBuddyCheckinRunner =
    Future<CodeBuddyCheckinResult> Function(
      CodeBuddyAccount account, {
      String? proxy,
    });

typedef CodeBuddyQuotaRunner =
    Future<({CodeBuddyAccount account, CodeBuddyQuotaSnapshot quota})> Function(
      CodeBuddyAccount account, {
      String? proxy,
    });

/// Runs CodeBuddy daily check-ins automatically at the user-configured local
/// time (`autoCheckinHour`:`autoCheckinMinute`) for all domestic (`cn`) accounts.
class CodeBuddyAutoCheckinService {
  CodeBuddyAutoCheckinService({
    DateTime Function()? now,
    CodeBuddyCheckinRunner? checkinRunner,
    CodeBuddyQuotaRunner? quotaRunner,
  }) : _now = now ?? DateTime.now,
       _checkinRunner = checkinRunner ?? checkinCodeBuddyAccount,
       _quotaRunner = quotaRunner ?? fetchCodeBuddyQuota;

  static final CodeBuddyAutoCheckinService instance =
      CodeBuddyAutoCheckinService();

  final DateTime Function() _now;
  final CodeBuddyCheckinRunner _checkinRunner;
  final CodeBuddyQuotaRunner _quotaRunner;

  CodeBuddyAccountsStore? _store;
  Timer? _timer;
  bool _running = false;

  void ensureStarted(CodeBuddyAccountsStore store) {
    _store = store;
    if (_timer != null) return;
    _timer = Timer.periodic(
      const Duration(seconds: 30),
      (_) => unawaited(checkAndRunIfDue()),
    );
    unawaited(checkAndRunIfDue());
  }

  void stop() {
    _timer?.cancel();
    _timer = null;
  }

  Future<int> checkAndRunIfDue([CodeBuddyAccountsStore? storeOverride]) async {
    final store = storeOverride ?? _store;
    if (store == null || _running || !store.autoCheckinEnabled) return 0;

    final now = _now();
    final todayKey = CodeBuddyAccount.todayDateKey(now);
    if (store.lastAutoCheckinDate == todayKey) return 0;

    final scheduled = DateTime(
      now.year,
      now.month,
      now.day,
      store.autoCheckinHour,
      store.autoCheckinMinute,
    );
    if (now.isBefore(scheduled)) return 0;

    final targets = [
      for (final acc in store.accounts)
        if (acc.variant == CodeBuddyVariant.cn &&
            acc.lastCheckinDate != todayKey)
          acc,
    ];
    if (targets.isEmpty) {
      store.markAutoCheckinRan(todayKey);
      return 0;
    }

    _running = true;
    var checkedInCount = 0;
    var hadError = false;
    try {
      for (final acc in targets) {
        try {
          final res = await _checkinRunner(
            acc,
            proxy: store.effectiveProxyFor(acc),
          );
          store.upsertAccount(res.account);
          if (res.outcome == CodeBuddyCheckinOutcome.checkedIn) {
            checkedInCount++;
            try {
              final qRes = await _quotaRunner(
                res.account,
                proxy: store.effectiveProxyFor(res.account),
              );
              if (qRes.account.accessToken != res.account.accessToken) {
                store.upsertAccount(qRes.account);
              }
              store.updateQuota(res.account.id, qRes.quota);
            } on Object {
              // Quota refresh failure shouldn't block remaining check-ins.
            }
          } else if (res.outcome == CodeBuddyCheckinOutcome.error) {
            hadError = true;
          }
        } on Object {
          hadError = true;
          // Continue checking in remaining accounts.
        }
      }
      if (!hadError || checkedInCount > 0) {
        store.markAutoCheckinRan(todayKey);
      }
    } finally {
      _running = false;
    }
    return checkedInCount;
  }
}
