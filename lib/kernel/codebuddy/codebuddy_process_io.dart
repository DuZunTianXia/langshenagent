import 'dart:io';

import 'package:bao_remote/acp.dart';
import 'package:path/path.dart' as p;

import '../../platform/data_dir.dart';
import '../acp/acp_kernel.dart';
import '../agent_kernel.dart';
import '../claude_code/claude_environment.dart';
import 'codebuddy_accounts.dart';
import 'codebuddy_quota_io.dart';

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
  CodeBuddyAccount? account,
}) async {
  final shellEnv = base ?? await ClaudeEnvironment.of();
  final store = CodeBuddyAccountsStore.instance;
  var target = account ?? store.activeAccount;
  await store.prepareProxyFor(target);
  // Proactively refresh an expired (or about-to-expire) OAuth access token
  // before spawning `codebuddy --acp` so idle sessions don't fail with 401.
  if (target != null &&
      target.expiresAt != null &&
      (target.refreshToken?.isNotEmpty ?? false) &&
      DateTime.now().millisecondsSinceEpoch >=
          target.expiresAt! - 5 * 60 * 1000) {
    try {
      final refreshed = await refreshCodeBuddyToken(
        target,
        proxy: store.effectiveProxyFor(target),
      ).timeout(const Duration(seconds: 8));
      if (refreshed != null && refreshed.accessToken != target.accessToken) {
        store.upsertAccount(refreshed);
        target = refreshed;
      }
    } on Object {
      // Best-effort refresh; fall back to existing token if offline.
    }
  }
  final accountEnv = store.envForAccount(target);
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

/// Resolves how to execute [executable] without going through `cmd.exe` on
/// Windows whenever `node.exe` and the CodeBuddy JS entrypoint can be invoked
/// directly. Running `.cmd` shims via `cmd.exe` breaks when both the executable
/// and arguments contain spaces and orphans child `node.exe` processes on kill.
({String executable, List<String> prefixArgs, bool runInShell})
resolveCodeBuddyCommand(
  String executable,
  Map<String, String> environment, {
  bool? isWindowsOverride,
}) {
  final isWin = isWindowsOverride ?? Platform.isWindows;
  final lower = executable.toLowerCase();
  final isBatch = isWin && (lower.endsWith('.cmd') || lower.endsWith('.bat'));
  if (!isBatch) {
    return (executable: executable, prefixArgs: const [], runInShell: false);
  }
  final node = findNodeExecutable(environment, isWindowsOverride: isWin);
  if (node != null) {
    final dir = p.dirname(executable);
    final candidates = [
      // Managed or local `.bin\codebuddy.cmd` -> `..\@tencent-ai\codebuddy-code\bin\codebuddy`
      p.normalize(p.join(dir, '..', '@tencent-ai', 'codebuddy-code', 'bin', 'codebuddy')),
      // Global npm prefix `<prefix>\codebuddy.cmd` -> `<prefix>\node_modules\@tencent-ai\codebuddy-code\bin\codebuddy`
      p.join(dir, 'node_modules', '@tencent-ai', 'codebuddy-code', 'bin', 'codebuddy'),
    ];
    for (final script in candidates) {
      if (File(script).existsSync()) {
        return (executable: node, prefixArgs: [script], runInShell: false);
      }
    }
  }
  return (executable: executable, prefixArgs: const [], runInShell: true);
}

/// Resolves `npm` on Windows to `node.exe <npm-cli.js>` when available so
/// `npm install --prefix <dir>` never hits `cmd.exe` quote-stripping with spaces.
({String executable, List<String> prefixArgs, bool runInShell})
resolveNpmCommand(
  String npm,
  Map<String, String> environment, {
  bool? isWindowsOverride,
}) {
  final isWin = isWindowsOverride ?? Platform.isWindows;
  final lower = npm.toLowerCase();
  final isBatch = isWin && (lower.endsWith('.cmd') || lower.endsWith('.bat'));
  if (!isBatch) {
    return (executable: npm, prefixArgs: const [], runInShell: false);
  }
  final node = findNodeExecutable(environment, isWindowsOverride: isWin);
  if (node != null) {
    final script = p.join(
      p.dirname(npm),
      'node_modules',
      'npm',
      'bin',
      'npm-cli.js',
    );
    if (File(script).existsSync()) {
      return (executable: node, prefixArgs: [script], runInShell: false);
    }
  }
  return (executable: npm, prefixArgs: const [], runInShell: true);
}

/// Locates `node` / `node.exe` on [environment]'s `PATH` (or default Windows install dir).
String? findNodeExecutable(
  Map<String, String> environment, {
  bool? isWindowsOverride,
}) {
  final isWin = isWindowsOverride ?? Platform.isWindows;
  final names = isWin ? const ['node.exe', 'node'] : const ['node'];
  final pathKey = isWin
      ? environment.keys.firstWhere(
          (k) => k.toLowerCase() == 'path',
          orElse: () => 'PATH',
        )
      : 'PATH';
  final sep = isWin ? ';' : ':';
  final dirs = <String>[
    for (final d in (environment[pathKey] ?? '').split(sep))
      if (d.isNotEmpty) d,
    if (isWin) r'C:\Program Files\nodejs',
  ];
  for (final dir in dirs) {
    for (final name in names) {
      final candidate = p.join(dir, name);
      if (File(candidate).existsSync()) return candidate;
    }
  }
  return null;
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
    final cmd = resolveCodeBuddyCommand(executable, environment);
    final process = await Process.start(
      cmd.executable,
      [...cmd.prefixArgs, '--acp'],
      workingDirectory: workingDirectory,
      environment: environment,
      runInShell: cmd.runInShell,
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
