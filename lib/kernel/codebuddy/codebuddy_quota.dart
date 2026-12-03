import 'codebuddy_accounts.dart';
import 'codebuddy_quota_stub.dart'
    if (dart.library.io) 'codebuddy_quota_io.dart'
    as platform;

/// Fetches the latest credit/resource quota snapshot for [account] (and
/// refreshes its access token if needed).
Future<({CodeBuddyAccount account, CodeBuddyQuotaSnapshot quota})>
fetchCodeBuddyQuota(CodeBuddyAccount account, {String? proxy}) =>
    platform.fetchCodeBuddyQuota(account, proxy: proxy);

/// Refreshes [account]'s OAuth access token using its `refreshToken`.
/// Returns an updated [CodeBuddyAccount] on success, or `null` if unavailable
/// or rejected by the server.
Future<CodeBuddyAccount?> refreshCodeBuddyToken(
  CodeBuddyAccount account, {
  String? proxy,
}) => platform.refreshCodeBuddyToken(account, proxy: proxy);
