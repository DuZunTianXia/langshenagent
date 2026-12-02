import 'dart:async';
import 'dart:io';

import 'package:bao_agent/bao_agent.dart' show SessionStore;
import 'package:bao_remote/acp.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:langshenagent/kernel/claude_code/claude_code_translator.dart';
import 'package:langshenagent/kernel/claude_code/claude_code_transport.dart';
import 'package:langshenagent/kernel/codebuddy/codebuddy_transport_io.dart';

class _FakeAcpTransport implements AcpTransport {
  final StreamController<Map<String, Object?>> _incoming =
      StreamController.broadcast();
  final Completer<AcpExit> _exited = Completer();
  final List<Map<String, Object?>> written = [];
  void Function(Map<String, Object?> msg)? onWrite;

  @override
  Stream<Map<String, Object?>> get messages => _incoming.stream;

  @override
  Future<AcpExit> get exited => _exited.future;

  @override
  void write(Map<String, Object?> message) {
    written.add(message);
    onWrite?.call(message);
  }

  void respond(Object? id, Map<String, Object?> result) {
    _incoming.add({'jsonrpc': '2.0', 'id': id, 'result': result});
  }

  void error(Object? id, int code, String message) {
    _incoming.add({
      'jsonrpc': '2.0',
      'id': id,
      'error': {'code': code, 'message': message},
    });
  }

  void notify(String method, Map<String, Object?> params) {
    _incoming.add({'jsonrpc': '2.0', 'method': method, 'params': params});
  }

  @override
  void close() {
    if (!_exited.isCompleted) _exited.complete(const AcpExit(0));
    unawaited(_incoming.close());
  }
}

void main() {
  test('CodeBuddyTransport handles multi-turn IDs, usage_update, get_context_usage, and tool mapping', () async {
    final acp = _FakeAcpTransport();
    var promptCount = 0;

    acp.onWrite = (msg) {
      final id = msg['id'];
      final method = msg['method'];
      if (method == 'initialize') {
        acp.respond(id, {'protocolVersion': 1});
      } else if (method == 'session/load') {
        acp.error(id, -32000, 'Session not found');
      } else if (method == 'session/new') {
        acp.respond(id, {'sessionId': 'cb-1'});
      } else if (method == 'session/set_model') {
        acp.respond(id, {});
      } else if (method == 'session/prompt') {
        promptCount++;
        acp.notify('session/update', {
          'sessionId': 'cb-1',
          'update': {
            'sessionUpdate': 'usage_update',
            'used': 5000 * promptCount,
            'size': 1000000,
            '_meta': {
              'codebuddy.ai/usageByCategory': {
                'systemPrompt': 3000,
                'tools': 1500,
                'conversation': 500 * promptCount,
              },
            },
          },
        });
        if (promptCount == 1) {
          acp.notify('session/update', {
            'sessionId': 'cb-1',
            'update': {
              'sessionUpdate': 'tool_call',
              'toolCallId': 't-1',
              'kind': 'read',
              'title': 'Read main.dart',
              'locations': [
                {'path': 'lib/main.dart'},
              ],
            },
          });
          acp.notify('session/update', {
            'sessionId': 'cb-1',
            'update': {
              'sessionUpdate': 'tool_call_update',
              'toolCallId': 't-1',
              'status': 'completed',
              'rawOutput': 'void main() {}',
            },
          });
        }
        acp.notify('session/update', {
          'sessionId': 'cb-1',
          'update': {
            'sessionUpdate': 'agent_message_chunk',
            'content': {'type': 'text', 'text': 'Reply $promptCount'},
          },
        });
        acp.respond(id, {'stopReason': 'end_turn'});
      }
    };

    final transport = CodeBuddyTransport.forTest(
      const ClaudeLaunch(
        cwd: '/tmp',
        resume: 'stale-session',
        model: 'glm-5.3-flash',
      ),
      acp,
    );
    final events = <Map<String, Object?>>[];
    final sub = transport.messages.listen(events.add);

    await Future<void>.delayed(const Duration(milliseconds: 30));

    // Turn 1
    transport.write({
      'type': 'user',
      'message': {'role': 'user', 'content': 'Hi 1'},
    });
    await Future<void>.delayed(const Duration(milliseconds: 30));

    // Turn 2
    transport.write({
      'type': 'user',
      'message': {'role': 'user', 'content': 'Hi 2'},
    });
    await Future<void>.delayed(const Duration(milliseconds: 30));

    // Context usage control request
    transport.write({
      'type': 'control_request',
      'request_id': 'ctx-1',
      'request': {'subtype': 'get_context_usage'},
    });
    await Future<void>.delayed(const Duration(milliseconds: 20));

    // Distinct message IDs across turns
    final starts = events
        .where((e) => e['type'] == 'stream_event' && (e['event'] as Map)['type'] == 'message_start')
        .map((e) => ((e['event'] as Map)['message'] as Map)['id'])
        .toList();
    expect(starts.length, 2);
    expect(starts[0], isNot(starts[1]));

    // Tool mapped to Read
    final toolAssistant = events.firstWhere(
      (e) =>
          e['type'] == 'assistant' &&
          ((e['message'] as Map)['content'] as List).first['type'] == 'tool_use',
    );
    final toolBlock = ((toolAssistant['message'] as Map)['content'] as List).first as Map;
    expect(toolBlock['name'], 'Read');
    expect((toolBlock['input'] as Map)['file_path'], 'lib/main.dart');

    // Context usage response
    final ctxResp = events.firstWhere(
      (e) =>
          e['type'] == 'control_response' &&
          (e['response'] as Map)['request_id'] == 'ctx-1',
    );
    final ctxBody = (ctxResp['response'] as Map)['response'] as Map;
    expect(ctxBody['totalTokens'], 10000);
    expect(ctxBody['maxTokens'], 1000000);

    await sub.cancel();
    transport.close();
  });

  test('CodeBuddyTransport persists turns to SessionStore JSONL and hands off on resume', () async {
    final tmpDir = await Directory.systemTemp.createTemp('cb_persist_test_');
    addTearDown(() => tmpDir.delete(recursive: true));
    final jsonlFile = '${tmpDir.path}/sess-shared-1.jsonl';

    final acp1 = _FakeAcpTransport();
    acp1.onWrite = (msg) {
      final id = msg['id'];
      final method = msg['method'];
      if (method == 'initialize') {
        acp1.respond(id, {'protocolVersion': 1});
      } else if (method == 'session/new') {
        acp1.respond(id, {'sessionId': 'cb-acp-1'});
      } else if (method == 'session/set_model') {
        acp1.respond(id, {});
      } else if (method == 'session/prompt') {
        acp1.notify('session/update', {
          'sessionId': 'cb-acp-1',
          'update': {
            'sessionUpdate': 'agent_message_chunk',
            'content': {'type': 'text', 'text': '我可以帮你写代码'},
          },
        });
        acp1.respond(id, {'stopReason': 'end_turn'});
      }
    };

    final store1 = SessionStore(
      sessionId: 'sess-shared-1',
      cwd: tmpDir.path,
      file: jsonlFile,
    );
    final t1 = CodeBuddyTransport.forTest(
      ClaudeLaunch(cwd: tmpDir.path, model: 'glm-5.3-flash'),
      acp1,
      sessionStore: store1,
    );
    await Future<void>.delayed(const Duration(milliseconds: 20));
    t1.write({
      'type': 'user',
      'message': {'role': 'user', 'content': '你可以干嘛'},
    });
    await Future<void>.delayed(const Duration(milliseconds: 30));
    t1.close();

    // Verify JSONL persisted both user and assistant messages with codebuddy-acp kernel ID.
    expect(File(jsonlFile).existsSync(), isTrue);
    final resumed = await SessionStore.resumeAsync(
      sessionId: 'sess-shared-1',
      cwd: tmpDir.path,
      file: jsonlFile,
    );
    expect(resumed.chain.length, 2);
    expect(resumed.chain[0]['type'], 'user');
    expect(resumed.chain[1]['type'], 'assistant');
    expect(
      ClaudeTranslator.kernelIdOf(resumed.chain[1]),
      ClaudeTranslator.codeBuddyKernelId,
    );

    // Resuming into a new CodeBuddyTransport injects handoff reminder containing prior turn.
    final acp2 = _FakeAcpTransport();
    List<Object?>? sentPrompt;
    acp2.onWrite = (msg) {
      final id = msg['id'];
      final method = msg['method'];
      if (method == 'initialize') {
        acp2.respond(id, {'protocolVersion': 1});
      } else if (method == 'session/load') {
        acp2.error(id, -32000, 'not found');
      } else if (method == 'session/new') {
        acp2.respond(id, {'sessionId': 'cb-acp-2'});
      } else if (method == 'session/set_model') {
        acp2.respond(id, {});
      } else if (method == 'session/prompt') {
        sentPrompt = (msg['params'] as Map)['prompt'] as List<Object?>;
        acp2.respond(id, {'stopReason': 'end_turn'});
      }
    };

    final t2 = CodeBuddyTransport.forTest(
      ClaudeLaunch(
        cwd: tmpDir.path,
        resume: 'sess-shared-1',
        model: 'glm-5.3-flash',
      ),
      acp2,
      sessionStore: resumed,
    );
    await Future<void>.delayed(const Duration(milliseconds: 20));
    t2.write({
      'type': 'user',
      'message': {'role': 'user', 'content': '继续刚才的'},
    });
    await Future<void>.delayed(const Duration(milliseconds: 30));
    t2.close();

    expect(sentPrompt, isNotNull);
    final promptTexts = [
      for (final b in sentPrompt!)
        if (b is Map && b['text'] is String) b['text'] as String,
    ].join('\n');
    expect(promptTexts, contains('你可以干嘛'));
    expect(promptTexts, contains('我可以帮你写代码'));
    expect(promptTexts, contains('继续刚才的'));
  });

  test('CodeBuddyTransport serializes queued messages, supports cancel_async_message and interrupt send_now', () async {
    final acp = _FakeAcpTransport();
    final events = <Map<String, Object?>>[];
    final promptTexts = <String>[];
    final promptResponders = <Object?, void Function(String stopReason)>{};
    var cancelledCount = 0;

    acp.onWrite = (msg) {
      final id = msg['id'];
      final method = msg['method'];
      if (method == 'initialize') {
        acp.respond(id, {'protocolVersion': 1});
      } else if (method == 'session/new') {
        acp.respond(id, {'sessionId': 'cb-q-1'});
      } else if (method == 'session/set_model') {
        acp.respond(id, {});
      } else if (method == 'session/prompt') {
        final prompt = ((msg['params'] as Map)['prompt'] as List)
            .whereType<Map>()
            .map((b) => b['text'] ?? '')
            .join();
        promptTexts.add(prompt);
        promptResponders[id] = (reason) => acp.respond(id, {'stopReason': reason});
      } else if (method == 'session/cancel') {
        cancelledCount++;
        // Finish the currently pending prompt as cancelled.
        if (promptResponders.isNotEmpty) {
          final key = promptResponders.keys.first;
          promptResponders.remove(key)!('cancelled');
        }
      }
    };

    final transport = CodeBuddyTransport.forTest(
      const ClaudeLaunch(cwd: '/tmp/proj', model: 'glm-5.3-flash'),
      acp,
    );
    final sub = transport.messages.listen(events.add);
    await Future<void>.delayed(const Duration(milliseconds: 20));

    // Advertises interrupt_send_now_v1 capability.
    final init = events.firstWhere(
      (e) => e['type'] == 'system' && e['subtype'] == 'init',
    );
    expect(init['capabilities'], contains('interrupt_send_now_v1'));

    // Send 3 messages while the first turn is still running.
    transport.write({
      'type': 'user',
      'uuid': 'u1',
      'message': {'role': 'user', 'content': 'first'},
    });
    transport.write({
      'type': 'user',
      'uuid': 'u2',
      'message': {'role': 'user', 'content': 'second'},
    });
    transport.write({
      'type': 'user',
      'uuid': 'u3',
      'message': {'role': 'user', 'content': 'third'},
    });
    await Future<void>.delayed(const Duration(milliseconds: 20));

    // Only the first turn should have been sent to ACP; u2 and u3 remain queued.
    expect(promptTexts, ['first']);
    expect(
      events.where(
        (e) =>
            e['type'] == 'command_lifecycle' &&
            e['command_uuid'] == 'u1' &&
            e['state'] == 'started',
      ),
      hasLength(1),
    );

    // Cancel (edit/delete) u2 from the queue.
    transport.write({
      'type': 'control_request',
      'request_id': 'cancel-u2',
      'request': {'subtype': 'cancel_async_message', 'message_uuid': 'u2'},
    });
    await Future<void>.delayed(const Duration(milliseconds: 20));
    final cancelResp = events.firstWhere(
      (e) =>
          e['type'] == 'control_response' &&
          (e['response'] as Map)['request_id'] == 'cancel-u2',
    );
    expect(((cancelResp['response'] as Map)['response'] as Map)['cancelled'], isTrue);
    expect(
      events.where(
        (e) =>
            e['type'] == 'command_lifecycle' &&
            e['command_uuid'] == 'u2' &&
            e['state'] == 'cancelled',
      ),
      hasLength(1),
    );

    // Immediately interrupt active turn u1 and send u3 now.
    transport.write({
      'type': 'control_request',
      'request_id': 'int-u3',
      'request': {
        'subtype': 'interrupt',
        'send_now': true,
        'message_uuid': 'u3',
      },
    });
    await Future<void>.delayed(const Duration(milliseconds: 30));

    expect(cancelledCount, 1);
    expect(promptTexts, ['first', 'third']);
    expect(
      events.where(
        (e) =>
            e['type'] == 'command_lifecycle' &&
            e['command_uuid'] == 'u3' &&
            e['state'] == 'started',
      ),
      hasLength(1),
    );

    // Finish u3.
    if (promptResponders.isNotEmpty) {
      promptResponders.remove(promptResponders.keys.first)!('end_turn');
    }
    await Future<void>.delayed(const Duration(milliseconds: 20));

    await sub.cancel();
    transport.close();
  });

  test('CodeBuddyTransport handles rewind_conversation, rename_session, get_settings, and plan updates', () async {
    final acp = _FakeAcpTransport();
    final events = <Map<String, Object?>>[];
    var sessionCounter = 0;

    acp.onWrite = (msg) {
      final id = msg['id'];
      final method = msg['method'];
      if (method == 'initialize') {
        acp.respond(id, {'protocolVersion': 1});
      } else if (method == 'session/new') {
        sessionCounter++;
        acp.respond(id, {'sessionId': 'cb-rw-$sessionCounter'});
      } else if (method == 'session/set_model' ||
          method == 'session/set_config_option') {
        acp.respond(id, {});
      } else if (method == 'session/prompt') {
        acp.notify('session/update', {
          'sessionId': 'cb-rw-$sessionCounter',
          'update': {
            'sessionUpdate': 'plan',
            'entries': [
              {'content': 'Step 1', 'status': 'in_progress'},
            ],
          },
        });
        acp.notify('session/update', {
          'sessionId': 'cb-rw-$sessionCounter',
          'update': {
            'sessionUpdate': 'agent_message_chunk',
            'content': {'type': 'text', 'text': 'Reply $sessionCounter'},
          },
        });
        acp.respond(id, {'stopReason': 'end_turn'});
      }
    };

    final store = SessionStore(sessionId: 'sess-rw-1', cwd: '/tmp/proj');
    final transport = CodeBuddyTransport.forTest(
      const ClaudeLaunch(cwd: '/tmp/proj', model: 'glm-5.3-flash'),
      acp,
      sessionStore: store,
    );
    final sub = transport.messages.listen(events.add);
    await Future<void>.delayed(const Duration(milliseconds: 20));

    // Turn 1 & Turn 2
    transport.write({
      'type': 'user',
      'uuid': 'u1',
      'message': {'role': 'user', 'content': 'Turn 1'},
    });
    await Future<void>.delayed(const Duration(milliseconds: 30));
    transport.write({
      'type': 'user',
      'uuid': 'u2',
      'message': {'role': 'user', 'content': 'Turn 2'},
    });
    await Future<void>.delayed(const Duration(milliseconds: 30));

    // Verify user replay, TodoWrite plan, and duration_ms in result.
    expect(
      events.any(
        (e) =>
            e['type'] == 'user' && e['uuid'] == 'u1' && e['isReplay'] == true,
      ),
      isTrue,
    );
    expect(
      events.any((e) {
        if (e['type'] != 'assistant') return false;
        final content = (e['message'] as Map)['content'] as List;
        return content.any((b) => b is Map && b['name'] == 'TodoWrite');
      }),
      isTrue,
    );
    final results = events.where((e) => e['type'] == 'result').toList();
    expect(results.first['duration_ms'], isA<int>());

    // Rename session
    transport.write({
      'type': 'control_request',
      'request_id': 'ren-1',
      'request': {'subtype': 'rename_session', 'title': 'My CodeBuddy Chat'},
    });
    // Get settings
    transport.write({
      'type': 'control_request',
      'request_id': 'set-1',
      'request': {'subtype': 'get_settings'},
    });
    await Future<void>.delayed(const Duration(milliseconds: 20));
    expect(
      events.any(
        (e) =>
            e['type'] == 'system' &&
            e['subtype'] == 'session_title_changed' &&
            e['title'] == 'My CodeBuddy Chat',
      ),
      isTrue,
    );
    final setResp = events.firstWhere(
      (e) =>
          e['type'] == 'control_response' &&
          (e['response'] as Map)['request_id'] == 'set-1',
    );
    final applied =
        ((setResp['response'] as Map)['response'] as Map)['applied'] as Map;
    expect(applied['model'], 'glm-5.3-flash');

    // Rewind to u1 (drops Turn 2) and send a new message -> creates fresh ACP session.
    transport.write({
      'type': 'control_request',
      'request_id': 'rw-1',
      'request': {
        'subtype': 'rewind_conversation',
        'target_message_uuid': 'u1',
      },
    });
    await Future<void>.delayed(const Duration(milliseconds: 20));
    final rwResp = events.firstWhere(
      (e) =>
          e['type'] == 'control_response' &&
          (e['response'] as Map)['request_id'] == 'rw-1',
    );
    expect(((rwResp['response'] as Map)['response'] as Map)['rewound'], isTrue);
    expect(sessionCounter, 1);

    transport.write({
      'type': 'user',
      'uuid': 'u3',
      'message': {'role': 'user', 'content': 'Edited Turn 2'},
    });
    await Future<void>.delayed(const Duration(milliseconds: 30));
    expect(sessionCounter, 2);

    await sub.cancel();
    transport.close();
  });

  test('CodeBuddyTransport priority=now followed immediately by interrupt does not cancel the new turn', () async {
    final acp = _FakeAcpTransport();
    final events = <Map<String, Object?>>[];
    final promptTexts = <String>[];
    final promptResponders = <Object?, void Function(String stopReason)>{};
    var cancelledCount = 0;

    acp.onWrite = (msg) {
      final id = msg['id'];
      final method = msg['method'];
      if (method == 'initialize') {
        acp.respond(id, {'protocolVersion': 1});
      } else if (method == 'session/new') {
        acp.respond(id, {'sessionId': 'cb-race-1'});
      } else if (method == 'session/set_model') {
        acp.respond(id, {});
      } else if (method == 'session/prompt') {
        final prompt = ((msg['params'] as Map)['prompt'] as List)
            .whereType<Map>()
            .map((b) => b['text'] ?? '')
            .join();
        promptTexts.add(prompt);
        promptResponders[id] = (reason) => acp.respond(id, {'stopReason': reason});
      } else if (method == 'session/cancel') {
        cancelledCount++;
        if (promptResponders.isNotEmpty) {
          final key = promptResponders.keys.first;
          promptResponders.remove(key)!('cancelled');
        }
      }
    };

    final transport = CodeBuddyTransport.forTest(
      const ClaudeLaunch(cwd: '/tmp/proj', model: 'glm-5.3-flash'),
      acp,
    );
    final sub = transport.messages.listen(events.add);
    await Future<void>.delayed(const Duration(milliseconds: 20));

    transport.write({
      'type': 'user',
      'uuid': 'u1',
      'message': {'role': 'user', 'content': '查看本项目'},
    });
    await Future<void>.delayed(const Duration(milliseconds: 20));

    // Exact sequence from ClaudeCodeKernel._write(turn.now=true) + cancel():
    transport.write({
      'type': 'user',
      'uuid': 'u2',
      'priority': 'now',
      'message': {'role': 'user', 'content': '你是什么模型'},
    });
    transport.write({
      'type': 'control_request',
      'request_id': 'int-after-now',
      'request': {'subtype': 'interrupt'},
    });
    await Future<void>.delayed(const Duration(milliseconds: 30));

    // Only u1 was cancelled; u2 is now active and waiting for its reply.
    expect(cancelledCount, 1);
    expect(promptTexts, ['查看本项目', '你是什么模型']);
    expect(promptResponders.length, 1);

    // Complete u2 normally.
    promptResponders.remove(promptResponders.keys.first)!('end_turn');
    await Future<void>.delayed(const Duration(milliseconds: 20));
    final results = events.where((e) => e['type'] == 'result').toList();
    expect(results.length, 2);
    expect(results[0]['stop_reason'], 'cancelled');
    expect(results[1]['stop_reason'], 'end_turn');

    await sub.cancel();
    transport.close();
  });
}
