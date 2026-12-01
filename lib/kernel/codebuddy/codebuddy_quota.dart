import 'codebuddy_accounts.dart';
import 'codebuddy_quota_stub.dart'
    if (dart.library.io) 'codebuddy_quota_io.dart'
    as platform;

/// Fetches the latest credit/resource quota snapshot for [account] (and
/// refreshes its access token if needed).
Future<({CodeBuddyAccount account, CodeBuddyQuotaSnapshot quota})>
fetchCodeBuddyQuota(CodeBuddyAccount account, {String? proxy}) =>
    platform.fetchCodeBuddyQuota(account, proxy: proxy);
