import 'codebuddy_accounts.dart';

Future<({CodeBuddyAccount account, CodeBuddyQuotaSnapshot quota})>
fetchCodeBuddyQuota(CodeBuddyAccount account, {String? proxy}) async => (
  account: account,
  quota: CodeBuddyQuotaSnapshot(
    total: 0,
    remaining: 0,
    used: 0,
    updatedAt: DateTime.now(),
    error: '当前平台不支持额度查询',
  ),
);

Future<CodeBuddyAccount?> refreshCodeBuddyToken(
  CodeBuddyAccount account, {
  String? proxy,
}) async => null;
