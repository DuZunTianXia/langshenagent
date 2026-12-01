import 'codebuddy_accounts.dart';
import 'codebuddy_oauth.dart';

Future<CodeBuddyOAuthSession> startCodeBuddyOAuth(
  CodeBuddyVariant variant,
) => throw UnsupportedError('CodeBuddy OAuth is not supported on web.');

Future<CodeBuddyOAuthPollResult> pollCodeBuddyOAuth(
  CodeBuddyOAuthSession session,
) async => const CodeBuddyOAuthFailure('CodeBuddy OAuth is not supported on web.');
