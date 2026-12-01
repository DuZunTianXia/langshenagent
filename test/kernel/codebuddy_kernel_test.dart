import 'dart:async';

import 'package:bao_remote/acp.dart';
import 'package:flutter/material.dart' show Icons;
import 'package:flutter_test/flutter_test.dart';
import 'package:langshenagent/chat/chat_models.dart';
import 'package:langshenagent/kernel/acp/acp_kernel.dart';
import 'package:langshenagent/kernel/agent_kernel.dart';
import 'package:langshenagent/kernel/codebuddy/codebuddy_kernel.dart';
import 'package:langshenagent/kernel/kernel_event.dart';
import 'package:langshenagent/kernel/kernel_types.dart';
import 'package:langshenagent/kernel/transcript.dart';

class _FakeAcpTransport implements AcpTransport {
  final StreamController<Map<String, Object?>> _incoming =
      StreamController.broadcast();
  final Completer<AcpExit> _exited = Completer();
  final List<Map<String, Object?>> written = [];
  bool closed = false;

  void Function(Map<String, Object?> message)? onWrite;

  @override
  Stream<Map<String, Object?>> get messages => _incoming.stream;

  @override
  Future<AcpExit> get exited => _exited.future;

  @override
  void write(Map<String, Object?> message) {
    written.add(message);
    onWrite?.call(message);
  }

  void push(Map<String, Object?> message) {
    if (!_incoming.isClosed) _incoming.add(message);
  }

  void respond(Object? id, Map<String, Object?> result) {
    push({'jsonrpc': '2.0', 'id': id, 'result': result});
  }

  void notify(String method, Map<String, Object?> params) {
    push({'jsonrpc': '2.0', 'method': method, 'params': params});
  }

  void request(Object id, String method, Map<String, Object?> params) {
    push({'jsonrpc': '2.0', 'id': id, 'method': method, 'params': params});
  }

  @override
  void close() {
    if (closed) return;
    closed = true;
    if (!_exited.isCompleted) _exited.complete(const AcpExit(0));
    unawaited(_incoming.close());
  }
}

void main() {
  final testDescriptor = KernelDescriptor(
    id: 'codebuddy',
    label: 'CodeBuddy',
    icon: Icons.code_rounded,
    description: 'Tencent’s coding agent',
    create: (context) => CodeBuddyKernel(
      KernelDescriptor(
        id: 'codebuddy',
        label: 'CodeBuddy',
        icon: Icons.code_rounded,
        description: '',
        create: (_) => throw UnimplementedError(),
      ),
      context,
    ),
  );

  test('CodeBuddyKernel initializes options, streams turn, tools, and usage', () async {
    final transport = _FakeAcpTransport();
    transport.onWrite = (msg) {
      final id = msg['id'];
      final method = msg['method'];
      if (method == 'initialize') {
        transport.respond(id, {
          'protocolVersion': 1,
          'agentCapabilities': {
            'loadSession': true,
            'promptCapabilities': {'image': true},
          },
        });
      } else if (method == 'session/new') {
        transport.notify('session/update', {
          'sessionId': 'cb-session-1',
          'update': {
            'sessionUpdate': 'config_option_update',
            'configOptions': [
              {
                'id': 'model',
                'category': 'model',
                'currentValue': 'glm-5.3-flash',
                'options': [
                  {
                    'value': 'glm-5.3-flash',
                    'name': 'GLM-5.3-Flash',
                    'description': 'x0.06 credits',
                  },
                  {
                    'value': 'hy4-preview',
                    'name': 'Hy4 preview',
                    'description': 'x0.29 credits',
                  },
                ],
              },
              {
                'id': 'mode',
                'category': 'mode',
                'currentValue': 'default',
                'options': [
                  {'value': 'default', 'name': 'Always Ask'},
                  {'value': 'bypassPermissions', 'name': 'Bypass Permissions'},
                ],
              },
              {
                'id': 'thought_level',
                'category': 'thought_level',
                'currentValue': 'high',
                'options': [
                  {'value': 'low', 'name': 'Low'},
                  {'value': 'high', 'name': 'High'},
                ],
              },
            ],
          },
        });
        transport.respond(id, {'sessionId': 'cb-session-1'});
      } else if (method == 'session/prompt') {
        transport.notify('session/update', {
          'sessionId': 'cb-session-1',
          'update': {
            'sessionUpdate': 'available_commands_update',
            'availableCommands': [
              {'name': 'compact', 'description': 'Compact context'},
            ],
          },
        });
        transport.notify('session/update', {
          'sessionId': 'cb-session-1',
          'update': {
            'sessionUpdate': 'usage_update',
            'used': 1200,
            'size': 1000000,
          },
        });
        transport.notify('session/update', {
          'sessionId': 'cb-session-1',
          'update': {
            'sessionUpdate': 'agent_thought_chunk',
            'content': {'type': 'text', 'text': 'Thinking...'},
          },
        });
        transport.notify('session/update', {
          'sessionId': 'cb-session-1',
          'update': {
            'sessionUpdate': 'tool_call',
            'toolCallId': 'call-1',
            'title': 'Read main.dart',
            'kind': 'read',
            'status': 'in_progress',
            'rawInput': {'file_path': 'lib/main.dart'},
          },
        });
        transport.notify('session/update', {
          'sessionId': 'cb-session-1',
          'update': {
            'sessionUpdate': 'tool_call_update',
            'toolCallId': 'call-1',
            'status': 'completed',
            'rawOutput': 'void main() {}',
          },
        });
        transport.notify('session/update', {
          'sessionId': 'cb-session-1',
          'update': {
            'sessionUpdate': 'agent_message_chunk',
            'content': {'type': 'text', 'text': 'Hello '},
          },
        });
        transport.notify('session/update', {
          'sessionId': 'cb-session-1',
          'update': {
            'sessionUpdate': 'agent_message_chunk',
            'content': {'type': 'text', 'text': 'world!'},
          },
        });
        transport.respond(id, {'stopReason': 'end_turn'});
      }
    };

    final kernel = CodeBuddyKernel(
      testDescriptor,
      const KernelContext(cwd: '/tmp/project'),
      start: (_) async => transport,
    );
    final transcript = Transcript();
    final events = <KernelEvent>[];
    final sub = kernel.events.listen((event) {
      events.add(event);
      transcript.apply(event);
    });

    kernel.send(const KernelTurn(id: 'turn-1', text: 'Hi'));
    await Future<void>.delayed(const Duration(milliseconds: 50));

    expect(kernel.health.status, KernelHealthStatus.ready);
    expect(kernel.sessionId, 'cb-session-1');
    expect(kernel.model.selected, 'glm-5.3-flash');
    expect(kernel.model.options.length, 2);
    expect(kernel.permission.selected, 'default');
    expect(
      kernel.permission.options
          .firstWhere((o) => o.id == 'bypassPermissions')
          .caution,
      isTrue,
    );
    expect(kernel.effort.selected, 'high');
    expect(kernel.commands.map((c) => c.name), ['compact']);
    expect(kernel.contextWindow, 1000000);

    final items = [
      for (var i = 0; i < transcript.length; i++) transcript.itemAt(i),
    ];
    expect(events.whereType<TurnStarted>(), hasLength(1));
    expect(events.whereType<TurnEnded>(), hasLength(1));
    expect(items.whereType<ThinkingItem>().single.text, 'Thinking...');
    final tool = items.whereType<ToolCallItem>().single;
    expect(tool.kind, ToolKind.read);
    expect(tool.status, ToolStatus.succeeded);
    expect(tool.output, 'void main() {}');
    expect(items.whereType<AssistantTextItem>().single.text, 'Hello world!');

    await sub.cancel();
    kernel.dispose();
  });

  test('CodeBuddyKernel handles permission requests and cancel', () async {
    final transport = _FakeAcpTransport();
    final permResponded = Completer<Map<String, Object?>>();

    transport.onWrite = (msg) {
      final id = msg['id'];
      final method = msg['method'];
      if (method == 'initialize') {
        transport.respond(id, {'protocolVersion': 1});
      } else if (method == 'session/new') {
        transport.respond(id, {'sessionId': 'cb-session-2'});
      } else if (method == 'session/prompt') {
        transport.request(99, 'session/request_permission', {
          'sessionId': 'cb-session-2',
          'toolCall': {
            'toolCallId': 'call-cmd',
            'title': 'Run ls',
            'kind': 'execute',
            'rawInput': {'command': 'ls -la'},
          },
          'options': [
            {
              'optionId': 'allow_once',
              'name': 'Allow once',
              'kind': 'allow_once',
            },
            {
              'optionId': 'reject_once',
              'name': 'Deny',
              'kind': 'reject_once',
            },
          ],
        });
      } else if (id == 99) {
        permResponded.complete(msg);
      }
    };

    final kernel = CodeBuddyKernel(
      testDescriptor,
      const KernelContext(cwd: '/tmp/project'),
      start: (_) async => transport,
    );

    InteractionRequest? pending;
    final sub = kernel.events.listen((event) {
      if (event is InteractionRequested) {
        pending = event.request;
      }
    });

    kernel.send(const KernelTurn(id: 'turn-1', text: 'Run ls'));
    await Future<void>.delayed(const Duration(milliseconds: 50));

    expect(pending, isA<ApprovalRequest>());
    kernel.answer(
      pending!.id,
      const ApprovalAnswer(ApprovalDecision.allowOnce),
    );
    final rpcReply = await permResponded.future;
    expect(
      ((rpcReply['result'] as Map)['outcome'] as Map)['optionId'],
      'allow_once',
    );

    kernel.cancel();
    expect(
      transport.written.any((m) => m['method'] == 'session/cancel'),
      isTrue,
    );

    await sub.cancel();
    kernel.dispose();
  });

  test('CodeBuddyKernel reports failed health when CLI is missing', () async {
    final kernel = CodeBuddyKernel(
      testDescriptor,
      const KernelContext(cwd: '/tmp/project'),
      start: (_) async => throw const AcpLaunchException('CodeBuddy not found'),
    );

    kernel.prepare();
    await Future<void>.delayed(const Duration(milliseconds: 20));

    expect(kernel.health.status, KernelHealthStatus.failed);
    expect(kernel.health.message, 'CodeBuddy not found');
    kernel.dispose();
  });
}
