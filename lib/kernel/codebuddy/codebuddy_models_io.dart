import 'dart:async';
import 'dart:io';

import 'package:bao_remote/acp.dart';
import 'package:path/path.dart' as p;

import '../agent_kernel.dart';
import 'codebuddy_accounts.dart';
import 'codebuddy_process_io.dart';

Future<String?> _readVersion(String executable) async {
  try {
    final env = await codeBuddyProcessEnvironment(executable: executable);
    final cmd = resolveCodeBuddyCommand(executable, env);
    final res = await Process.run(
      cmd.executable,
      [...cmd.prefixArgs, '--version'],
      environment: env,
      runInShell: cmd.runInShell,
    ).timeout(const Duration(seconds: 10));
    if (res.exitCode == 0) {
      final out = (res.stdout as String).trim();
      if (out.isNotEmpty) return out;
    }
  } on Object {
    // Ignore version probe error.
  }
  return null;
}

Future<({bool managed, String? path, String? version})>
codeBuddyCliStatus() async {
  final managedPath = findManagedCodeBuddyExecutable();
  if (managedPath != null) {
    return (
      managed: true,
      path: managedPath,
      version: await _readVersion(managedPath),
    );
  }
  final fallback = await findCodeBuddyExecutable();
  if (fallback != null) {
    return (
      managed: false,
      path: fallback,
      version: await _readVersion(fallback),
    );
  }
  return (managed: false, path: null, version: null);
}

Future<({String? version, List<CodeBuddyModelEntry> models})>
probeCodeBuddyCli() async {
  final executable = await findCodeBuddyExecutable();
  final version = executable != null ? await _readVersion(executable) : null;

  final transport = await startCodeBuddyAcp(const KernelContext());
  final conn = AcpConnection(
    transport,
    onRequest: (_, _) async => throw const AcpError(-32601, 'Not supported'),
    onNotification: (_, _) {},
  );
  try {
    await conn.request('initialize', {
      'protocolVersion': 1,
      'clientCapabilities': const <String, Object?>{},
      'clientInfo': const {'name': 'langshenagent', 'version': '1.0.0'},
    }).timeout(const Duration(seconds: 15));

    final session = await conn.request('session/new', {
      'cwd': Directory.systemTemp.path,
      'mcpServers': const <Object?>[],
    }).timeout(const Duration(seconds: 15));

    final modelsMap = session['models'];
    final rawList = modelsMap is Map ? modelsMap['availableModels'] : null;
    final discovered = <CodeBuddyModelEntry>[];
    if (rawList is List) {
      for (final raw in rawList) {
        if (raw is Map && raw['modelId'] is String) {
          final id = (raw['modelId'] as String).trim();
          if (id.isEmpty) continue;
          discovered.add(
            CodeBuddyModelEntry(
              id: id,
              name: (raw['name'] as String?)?.trim() ?? id,
              description: (raw['description'] as String?)?.trim() ?? '',
            ),
          );
        }
      }
    }
    return (version: version, models: discovered);
  } finally {
    conn.close();
  }
}

Future<({bool ok, String message})> installCodeBuddyCli() async {
  final env = await codeBuddyProcessEnvironment();
  final npm = _findNpmExecutable(env);
  if (npm == null) {
    return (
      ok: false,
      message: '未找到 npm，请先安装 Node.js 后再安装 CodeBuddy CLI',
    );
  }
  final cliDir = managedCodeBuddyCliDir();
  try {
    Directory(cliDir).createSync(recursive: true);
    final cmd = resolveNpmCommand(npm, env);
    final res = await Process.run(
      cmd.executable,
      [
        ...cmd.prefixArgs,
        'install',
        '--prefix',
        cliDir,
        '--no-audit',
        '--no-fund',
        '@tencent-ai/codebuddy-code@latest',
      ],
      environment: env,
      runInShell: cmd.runInShell,
    ).timeout(const Duration(minutes: 5));
    if (res.exitCode == 0 && findManagedCodeBuddyExecutable() != null) {
      return (ok: true, message: 'CodeBuddy 托管 CLI 安装 / 更新完成');
    }
    final err = (res.stderr as String).trim();
    final out = (res.stdout as String).trim();
    final detail = err.isNotEmpty ? err : out;
    final summary = detail.split(RegExp(r'\r?\n')).lastWhere(
          (line) => line.trim().isNotEmpty,
          orElse: () => 'exit ${res.exitCode}',
        );
    return (ok: false, message: '安装失败：$summary');
  } on Object catch (error) {
    return (ok: false, message: '安装失败：$error');
  }
}

String? _findNpmExecutable(Map<String, String> env) {
  final names = Platform.isWindows
      ? const ['npm.cmd', 'npm.exe', 'npm']
      : const ['npm'];
  final pathKey = Platform.isWindows
      ? env.keys.firstWhere(
          (k) => k.toLowerCase() == 'path',
          orElse: () => 'PATH',
        )
      : 'PATH';
  final sep = Platform.isWindows ? ';' : ':';
  final dirs = (env[pathKey] ?? '').split(sep).where((d) => d.isNotEmpty);
  for (final dir in dirs) {
    for (final name in names) {
      final candidate = p.join(dir, name);
      if (File(candidate).existsSync()) return candidate;
    }
  }
  return null;
}
