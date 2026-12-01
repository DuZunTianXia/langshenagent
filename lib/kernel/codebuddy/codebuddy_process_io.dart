import 'dart:io';

import 'package:bao_remote/acp.dart';
import 'package:path/path.dart' as p;

import '../../platform/data_dir.dart';
import '../acp/acp_kernel.dart';
import '../agent_kernel.dart';
import '../claude_code/claude_environment.dart';
import 'codebuddy_accounts.dart';

/// Isolated directory where LangshenAgent installs and manages CodeBuddy CLI
/// (`<dataDir>/codebuddy/cli`), matching Antigravity's managed runtime layout.
String managedCodeBuddyCliDir() =>
    p.join(DataDirectory.current.path, 'codebuddy', 'cli');

/// Locates the app-managed `codebuddy` binary under [managedCodeBuddyCliDir],
/// or null if it has not been installed yet.
String? findManagedCodeBuddyExecutable() {
  final binDir = p.join(managedCodeBuddyCliDir(), 'node_modules', '.bin');
  final names = Platform.isWindows
      ? const ['codebuddy.cmd', 'codebuddy.exe', 'codebuddy']
      : const ['codebuddy'];
  for (final name in names) {
    final candidate = p.join(binDir, name);
    if (File(candidate).existsSync()) return candidate;
  }
  return null;
}

/// Builds the full process environment for running `codebuddy` / `npm` from a
/// desktop GUI app, inheriting the user's login-shell `PATH` (so `#!/usr/bin/env
/// node` finds `node` under Homebrew, FlyEnv, nvm, fnm, volta, etc.) while
/// keeping CodeBuddy's per-account isolated config directory.
Future<Map<String, String>> codeBuddyProcessEnvironment({
  String? executable,
  Map<String, String>? base,
}) async {
  final shellEnv = base ?? await ClaudeEnvironment.of();
  final accountEnv = CodeBuddyAccountsStore.instance.envForActiveAccount();
  final merged = <String, String>{...shellEnv, ...accountEnv};

  final pathKey = Platform.isWindows
      ? merged.keys.firstWhere(
          (k) => k.toLowerCase() == 'path',
          orElse: () => 'PATH',
        )
      : 'PATH';
  final sep = Platform.isWindows ? ';' : ':';
  final existing = (merged[pathKey] ?? '')
      .split(sep)
      .where((entry) => entry.isNotEmpty)
      .toList();
  final extras = <String>[
    if (executable != null) p.dirname(executable),
    if (!Platform.isWindows) ...[
      '/opt/homebrew/bin',
      '/usr/local/bin',
      if (merged['HOME'] ?? Platform.environment['HOME'] case final home?) ...[
        p.join(home, '.npm-global', 'bin'),
        p.join(home, '.local', 'bin'),
      ],
    ],
  ];
  for (final dir in extras) {
    if (dir.isNotEmpty && !existing.contains(dir)) {
      existing.add(dir);
    }
  }
  if (existing.isNotEmpty) {
    merged[pathKey] = existing.join(sep);
  }
  return merged;
}

/// Locates and launches `codebuddy --acp` on the local machine.
Future<AcpTransport> startCodeBuddyAcp(KernelContext context) async {
  final baseEnv = await ClaudeEnvironment.of();
  final executable = await findCodeBuddyExecutable(environment: baseEnv);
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
    final environment = await codeBuddyProcessEnvironment(
      executable: executable,
      base: baseEnv,
    );
    final process = await Process.start(
      executable,
      const ['--acp'],
      workingDirectory: workingDirectory,
      environment: environment,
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

Future<String?> findCodeBuddyExecutable({
  Map<String, String>? environment,
}) async {
  // Prefer the app-managed isolated CLI first, just like Antigravity.
  if (findManagedCodeBuddyExecutable() case final managed?) {
    return managed;
  }

  final names = Platform.isWindows
      ? const ['codebuddy.cmd', 'codebuddy.exe', 'codebuddy']
      : const ['codebuddy'];

  final env = environment ?? await ClaudeEnvironment.of();
  final pathKey = Platform.isWindows
      ? env.keys.firstWhere(
          (k) => k.toLowerCase() == 'path',
          orElse: () => 'PATH',
        )
      : 'PATH';
  final pathEnv = env[pathKey] ?? Platform.environment['PATH'] ?? '';
  final sep = Platform.isWindows ? ';' : ':';
  final home = env['HOME'] ?? Platform.environment['HOME'];
  final dirs = <String>[
    for (final dir in pathEnv.split(sep))
      if (dir.isNotEmpty) dir,
    if (!Platform.isWindows) ...[
      '/opt/homebrew/bin',
      '/usr/local/bin',
      if (home != null) ...[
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
    final result = await Process.run(
      locator,
      const ['codebuddy'],
      environment: env,
    );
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
