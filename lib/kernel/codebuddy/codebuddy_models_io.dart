import 'dart:async';
import 'dart:io';

import 'package:bao_remote/acp.dart';

import '../agent_kernel.dart';
import 'codebuddy_accounts.dart';
import 'codebuddy_process_io.dart';

Future<({String? version, List<CodeBuddyModelEntry> models})>
probeCodeBuddyCli() async {
  String? version;
  final executable = await findCodeBuddyExecutable();
  if (executable != null) {
    try {
      final res = await Process.run(executable, const ['--version']);
      if (res.exitCode == 0) {
        final out = (res.stdout as String).trim();
        if (out.isNotEmpty) version = out;
      }
    } on Object {
      // Ignore version probe error.
    }
  }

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
      'cwd': Directory.current.path,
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
