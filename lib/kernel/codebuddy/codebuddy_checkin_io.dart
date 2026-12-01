import 'codebuddy_accounts.dart';
import 'codebuddy_checkin.dart';
import 'codebuddy_quota_io.dart';

const _checkinPrefix = '/v2/billing/meter';

Future<CodeBuddyCheckinResult> checkinCodeBuddyAccount(
  CodeBuddyAccount account, {
  String? proxy,
}) async {
  if (account.variant != CodeBuddyVariant.cn) {
    return CodeBuddyCheckinResult(
      account: account,
      outcome: CodeBuddyCheckinOutcome.skipped,
      message: '国际版暂不支持签到',
    );
  }

  var working = account;
  final statusResult = await _fetchStatus(working, proxy: proxy);
  working = statusResult.account;

  if (statusResult.already == true) {
    final updated = working.copyWith(
      lastCheckinDate: CodeBuddyAccount.todayDateKey(),
      lastCheckinMessage: '今日已签到',
    );
    return CodeBuddyCheckinResult(
      account: updated,
      outcome: CodeBuddyCheckinOutcome.already,
      message: '今日已签到',
    );
  }

  var resp = await _postCheckin(
    working,
    '$_checkinPrefix/daily-checkin',
    proxy: proxy,
  );
  if (_isUnauth(resp) && (working.refreshToken?.isNotEmpty ?? false)) {
    final refreshed = await refreshCodeBuddyToken(working, proxy: proxy);
    if (refreshed != null) {
      working = refreshed;
      resp = await _postCheckin(
        working,
        '$_checkinPrefix/daily-checkin',
        proxy: proxy,
      );
    }
  }

  return parseCheckinResponse(working, resp);
}

/// Parses `daily-checkin` response into [CodeBuddyCheckinResult].
CodeBuddyCheckinResult parseCheckinResponse(
  CodeBuddyAccount account,
  Map<String, Object?> resp,
) {
  final code = (resp['code'] as num?)?.toInt() ?? -1;
  if (code == 0 || code == 200) {
    final updated = account.copyWith(
      lastCheckinDate: CodeBuddyAccount.todayDateKey(),
      lastCheckinMessage: '签到成功',
    );
    return CodeBuddyCheckinResult(
      account: updated,
      outcome: CodeBuddyCheckinOutcome.checkedIn,
      message: '签到成功',
    );
  }
  final msg =
      (resp['message'] as String?) ??
      (resp['msg'] as String?) ??
      'code=$code';
  if (msg.contains('已签到') || msg.toLowerCase().contains('repeat')) {
    final updated = account.copyWith(
      lastCheckinDate: CodeBuddyAccount.todayDateKey(),
      lastCheckinMessage: msg,
    );
    return CodeBuddyCheckinResult(
      account: updated,
      outcome: CodeBuddyCheckinOutcome.already,
      message: msg,
    );
  }
  return CodeBuddyCheckinResult(
    account: account.copyWith(lastCheckinMessage: msg),
    outcome: CodeBuddyCheckinOutcome.error,
    message: msg,
  );
}

Future<({CodeBuddyAccount account, bool? already})> _fetchStatus(
  CodeBuddyAccount account, {
  String? proxy,
}) async {
  var working = account;
  for (final path in const [
    '$_checkinPrefix/checkin-activity-status',
    '$_checkinPrefix/checkin-status',
  ]) {
    var resp = await _postCheckin(working, path, proxy: proxy);
    if (_isUnauth(resp) && (working.refreshToken?.isNotEmpty ?? false)) {
      final refreshed = await refreshCodeBuddyToken(working, proxy: proxy);
      if (refreshed != null) {
        working = refreshed;
        resp = await _postCheckin(working, path, proxy: proxy);
      }
    }
    final code = (resp['code'] as num?)?.toInt() ?? -1;
    if (code == 0 || code == 200) {
      final data = resp['data'];
      if (data is Map) {
        final checked =
            (data['today_checked_in'] ?? data['todayCheckedIn']) == true;
        return (account: working, already: checked);
      }
      return (account: working, already: false);
    }
  }
  return (account: working, already: null);
}

Future<Map<String, Object?>> _postCheckin(
  CodeBuddyAccount account,
  String path, {
  String? proxy,
}) async {
  try {
    return await postCodeBuddyJson(
      Uri.parse('${account.variant.apiEndpoint}$path'),
      headers: codeBuddyAuthHeaders(account),
      body: const {},
      proxy: proxy,
    );
  } on Object catch (error) {
    return {'code': -1, 'message': error.toString()};
  }
}

bool _isUnauth(Map<String, Object?> resp) {
  final code = (resp['code'] as num?)?.toInt() ?? -1;
  if (code == 401 || code == 403) return true;
  final msg =
      ((resp['message'] ?? resp['msg']) as String?)?.toLowerCase() ?? '';
  return ['unauthorized', '401', '登录', '失效', '过期', 'token'].any(msg.contains);
}
