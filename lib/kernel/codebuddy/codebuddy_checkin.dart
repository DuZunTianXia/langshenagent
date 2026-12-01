import 'codebuddy_accounts.dart';
import 'codebuddy_checkin_stub.dart'
    if (dart.library.io) 'codebuddy_checkin_io.dart'
    as platform;

enum CodeBuddyCheckinOutcome { checkedIn, already, skipped, error }

class CodeBuddyCheckinResult {
  const CodeBuddyCheckinResult({
    required this.account,
    required this.outcome,
    required this.message,
  });

  final CodeBuddyAccount account;
  final CodeBuddyCheckinOutcome outcome;
  final String message;
}

/// Checks daily sign-in status and performs daily check-in for [account].
/// Only domestic (`CodeBuddyVariant.cn`) accounts support check-in.
Future<CodeBuddyCheckinResult> checkinCodeBuddyAccount(
  CodeBuddyAccount account, {
  String? proxy,
}) => platform.checkinCodeBuddyAccount(account, proxy: proxy);
