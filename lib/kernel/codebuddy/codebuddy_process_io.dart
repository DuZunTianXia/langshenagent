import 'dart:io';

import 'package:bao_remote/acp.dart';
import 'package:path/path.dart' as p;

import '../acp/acp_kernel.dart';
import '../agent_kernel.dart';
import 'codebuddy_accounts.dart';

/// Locates and launches `codebuddy --acp` on the local machine.
Future<AcpTransport> startCodeBuddyAcp(KernelContext context) async {
  final executable = await findCodeBuddyExecutable();
  if (executable == null) {
    throw const AcpLaunchException(
      'CodeBuddy CLI not found.',
      detail:
          'Install CodeBuddy Code CLI (e.g. `npm install -g @tencent-ai/codebuddy-code`) '
          'and ensure `codebuddy` is on your PATH.',
    );
  }

  final cwd = context.cwd;
  final workingDirectory =
      cwd != null && Directory(cwd).existsSync() ? cwd : null;

  try {
    final accountEnv = CodeBuddyAccountsStore.instance.envForActiveAccount();
    final process = await Process.start(
      executable,
      const ['--acp'],
      workingDirectory: workingDirectory,
      environment: accountEnv.isEmpty ? null : accountEnv,
      runInShell: Platform.isWindows,
    );
    return AcpProcessTransport(process);
  } on ProcessException catch (error) {
    throw AcpLaunchException(
      'Failed to launch CodeBuddy CLI.',
      detail: error.message,
    );
  }
}

Future<String?> findCodeBuddyExecutable() async {
  final names = Platform.isWindows
      ? const ['codebuddy.cmd', 'codebuddy.exe', 'codebuddy']
      : const ['codebuddy'];

  final pathEnv = Platform.environment['PATH'] ?? '';
  final sep = Platform.isWindows ? ';' : ':';
  final dirs = <String>[
    for (final dir in pathEnv.split(sep))
      if (dir.isNotEmpty) dir,
    if (!Platform.isWindows) ...[
      '/opt/homebrew/bin',
      '/usr/local/bin',
      if (Platform.environment['HOME'] case final home?) ...[
        p.join(home, '.npm-global', 'bin'),
        p.join(home, '.local', 'bin'),
      ],
    ],
  ];

  for (final dir in dirs) {
    for (final name in names) {
      final candidate = p.join(dir, name);
      if (File(candidate).existsSync()) return candidate;
    }
  }

  try {
    final locator = Platform.isWindows ? 'where' : 'which';
    final result = await Process.run(locator, const ['codebuddy']);
    if (result.exitCode == 0) {
      final line = (result.stdout as String)
          .split(RegExp(r'\r?\n'))
          .map((s) => s.trim())
          .firstWhere((s) => s.isNotEmpty, orElse: () => '');
      if (line.isNotEmpty) return line;
    }
  } on Object {
    // Best-effort lookup.
  }
  return null;
}
