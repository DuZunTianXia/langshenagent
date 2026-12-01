import 'codebuddy_accounts.dart';

Future<({String? version, List<CodeBuddyModelEntry> models})>
probeCodeBuddyCli() async => (
  version: null,
  models: const <CodeBuddyModelEntry>[],
);
