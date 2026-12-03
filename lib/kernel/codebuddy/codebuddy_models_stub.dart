import 'codebuddy_accounts.dart';
import 'codebuddy_models.dart';

Future<({String? version, List<CodeBuddyModelEntry> models})>
probeCodeBuddyCli() async => (
  version: null,
  models: const <CodeBuddyModelEntry>[],
);

Future<({bool managed, String? path, String? version})>
codeBuddyCliStatus() async => (managed: false, path: null, version: null);

Future<({bool ok, String message})> installCodeBuddyCli({
  CodeBuddyCliProgressCallback? onProgress,
}) async => (
  ok: false,
  message: '当前平台不支持安装 CodeBuddy CLI',
);
