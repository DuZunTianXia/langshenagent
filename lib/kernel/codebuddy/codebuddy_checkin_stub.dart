import 'codebuddy_accounts.dart';
import 'codebuddy_checkin.dart';

Future<CodeBuddyCheckinResult> checkinCodeBuddyAccount(
  CodeBuddyAccount account, {
  String? proxy,
}) async => CodeBuddyCheckinResult(
  account: account,
  outcome: CodeBuddyCheckinOutcome.skipped,
  message: '当前平台不支持签到',
);
