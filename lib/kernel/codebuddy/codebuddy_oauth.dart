import 'codebuddy_accounts.dart';
import 'codebuddy_oauth_stub.dart'
    if (dart.library.io) 'codebuddy_oauth_io.dart'
    as platform;

/// An active OAuth QR-code login session for CodeBuddy.
class CodeBuddyOAuthSession {
  const CodeBuddyOAuthSession({
    required this.variant,
    required this.state,
    required this.verificationUri,
    required this.expiresAt,
  });

  final CodeBuddyVariant variant;
  final String state;
  final String verificationUri;
  final DateTime expiresAt;
}

sealed class CodeBuddyOAuthPollResult {
  const CodeBuddyOAuthPollResult();
}

final class CodeBuddyOAuthPending extends CodeBuddyOAuthPollResult {
  const CodeBuddyOAuthPending();
}

final class CodeBuddyOAuthSuccess extends CodeBuddyOAuthPollResult {
  const CodeBuddyOAuthSuccess(this.account);
  final CodeBuddyAccount account;
}

final class CodeBuddyOAuthFailure extends CodeBuddyOAuthPollResult {
  const CodeBuddyOAuthFailure(this.message);
  final String message;
}

/// Starts an OAuth QR-code login session for [variant] (CN or AI).
Future<CodeBuddyOAuthSession> startCodeBuddyOAuth(
  CodeBuddyVariant variant,
) => platform.startCodeBuddyOAuth(variant);

/// Polls the OAuth token & account endpoints once for [session].
Future<CodeBuddyOAuthPollResult> pollCodeBuddyOAuth(
  CodeBuddyOAuthSession session,
) => platform.pollCodeBuddyOAuth(session);
