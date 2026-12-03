import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;

import 'package:bao_remote/acp.dart';
import 'package:path/path.dart' as p;

import '../agent_kernel.dart';
import 'codebuddy_accounts.dart';
import 'codebuddy_models.dart';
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

Future<({bool ok, String message})> installCodeBuddyCli({
  CodeBuddyCliProgressCallback? onProgress,
}) async {
  onProgress?.call(0.04, '正在检查 Node.js / npm 环境…');
  final env = await codeBuddyProcessEnvironment();
  final npm = _findNpmExecutable(env);
  if (npm == null) {
    return (
      ok: false,
      message: '未找到 npm，请先安装 Node.js 后再安装 CodeBuddy CLI',
    );
  }
  final cliDir = managedCodeBuddyCliDir();
  Timer? heartbeat;
  try {
    Directory(cliDir).createSync(recursive: true);
    onProgress?.call(0.08, '正在连接 npm 仓库并解析依赖…');
    final cmd = resolveNpmCommand(npm, env);
    final process = await Process.start(
      cmd.executable,
      [
        ...cmd.prefixArgs,
        'install',
        '--prefix',
        cliDir,
        '--no-audit',
        '--no-fund',
        '--loglevel=http',
        '@tencent-ai/codebuddy-code@latest',
      ],
      environment: env,
      runInShell: cmd.runInShell,
    );

    final recentLines = <String>[];
    var fetchCount = 0;
    var progress = 0.10;
    var stage = '正在连接 npm 仓库并解析依赖…';
    String? lastDetail;

    void handleLine(String raw) {
      final line = raw.trim();
      if (line.isEmpty) return;
      recentLines.add(line);
      if (recentLines.length > 40) recentLines.removeAt(0);
      lastDetail = line;
      final lower = line.toLowerCase();
      if (lower.contains('http fetch')) {
        fetchCount++;
        final next = 0.14 + 0.66 * (1 - math.exp(-fetchCount / 30));
        if (next > progress) progress = next;
        stage = '正在下载依赖包（已完成 $fetchCount 项请求）…';
      } else if (lower.contains('idealTree') ||
          lower.contains('idealtree') ||
          lower.contains('sill place')) {
        if (progress < 0.22) progress = 0.22;
        stage = '正在计算依赖树…';
      } else if (lower.contains('reify') || lower.contains('unpack')) {
        if (progress < 0.82) progress = 0.82;
        stage = '正在解压并写入托管 CLI…';
      } else if (lower.contains('added ') ||
          lower.contains('changed ') ||
          lower.contains('up to date')) {
        if (progress < 0.94) progress = 0.94;
        stage = '正在完成安装并生成可执行入口…';
      }
      onProgress?.call(progress, stage, detail: lastDetail);
    }

    final outSub = process.stdout
        .transform(utf8.decoder)
        .transform(const LineSplitter())
        .listen(handleLine);
    final errSub = process.stderr
        .transform(utf8.decoder)
        .transform(const LineSplitter())
        .listen(handleLine);

    heartbeat = Timer.periodic(const Duration(seconds: 1), (_) {
      if (progress < 0.90) {
        progress = math.min(0.90, progress + 0.004);
      }
      onProgress?.call(progress, stage, detail: lastDetail);
    });

    final exitCode = await process.exitCode.timeout(
      const Duration(minutes: 5),
      onTimeout: () {
        process.kill();
        throw TimeoutException('npm install 超时（超过 5 分钟）');
      },
    );
    await outSub.cancel();
    await errSub.cancel();
    heartbeat.cancel();
    heartbeat = null;

    onProgress?.call(0.97, '正在验证 CodeBuddy CLI 可执行文件…');
    if (exitCode == 0 && findManagedCodeBuddyExecutable() != null) {
      onProgress?.call(1.0, 'CodeBuddy 托管 CLI 安装 / 更新完成');
      return (ok: true, message: 'CodeBuddy 托管 CLI 安装 / 更新完成');
    }
    final summary = recentLines.lastWhere(
      (line) =>
          line.toLowerCase().contains('err') ||
          line.toLowerCase().contains('error'),
      orElse: () => recentLines.isNotEmpty ? recentLines.last : 'exit $exitCode',
    );
    return (ok: false, message: '安装失败：$summary');
  } on Object catch (error) {
    heartbeat?.cancel();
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
