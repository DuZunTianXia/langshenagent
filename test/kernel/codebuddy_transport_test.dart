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

  test('CodeBuddyTransport waits past CodeBuddy CLI cancel barrier before sending follow-up prompt', () async {
    final acp = _FakeAcpTransport();
    final events = <Map<String, Object?>>[];
    final promptResponders = <Object?, void Function(String stopReason)>{};
    DateTime? lastCancelAt;
    var shortCircuited = false;

    acp.onWrite = (msg) {
      final id = msg['id'];
      final method = msg['method'];
      if (method == 'initialize') {
        acp.respond(id, {'protocolVersion': 1});
      } else if (method == 'session/new') {
        acp.respond(id, {'sessionId': 'cb-barrier-1'});
      } else if (method == 'session/set_model') {
        acp.respond(id, {});
      } else if (method == 'session/prompt') {
        // Mirror CodeBuddy CLI's AcpView.executePrompt cancel barrier (100ms in test).
        if (lastCancelAt != null &&
            DateTime.now().difference(lastCancelAt!) <
                const Duration(milliseconds: 100)) {
          shortCircuited = true;
          acp.respond(id, {'stopReason': 'cancelled'});
          return;
        }
        promptResponders[id] = (reason) => acp.respond(id, {'stopReason': reason});
      } else if (method == 'session/cancel') {
        lastCancelAt = DateTime.now();
        if (promptResponders.isNotEmpty) {
          final key = promptResponders.keys.first;
          promptResponders.remove(key)!('cancelled');
        }
      }
    };

    final transport = CodeBuddyTransport.forTest(
      const ClaudeLaunch(cwd: '/tmp/proj', model: 'glm-5.3-flash'),
      acp,
      cancelBarrier: const Duration(milliseconds: 140),
    );
    final sub = transport.messages.listen(events.add);
    await Future<void>.delayed(const Duration(milliseconds: 20));

    transport.write({
      'type': 'user',
      'uuid': 'u1',
      'message': {'role': 'user', 'content': 'first'},
    });
    await Future<void>.delayed(const Duration(milliseconds: 20));

    transport.write({
      'type': 'user',
      'uuid': 'u2',
      'priority': 'now',
      'message': {'role': 'user', 'content': 'second'},
    });
    transport.write({
      'type': 'control_request',
      'request_id': 'int-barrier',
      'request': {'subtype': 'interrupt'},
    });

    // Wait past the 140ms barrier so u2 is dispatched.
    await Future<void>.delayed(const Duration(milliseconds: 200));
    expect(shortCircuited, isFalse);
    expect(promptResponders.length, 1);

    promptResponders.remove(promptResponders.keys.first)!('end_turn');
    await Future<void>.delayed(const Duration(milliseconds: 20));
    final results = events.where((e) => e['type'] == 'result').toList();
    expect(results.length, 2);
    expect(results[0]['stop_reason'], 'cancelled');
    expect(results[1]['stop_reason'], 'end_turn');

    await sub.cancel();
    transport.close();
  });

  test('CodeBuddyTransport respawns ACP process cleanly on rewind', () async {
    var spawnedCount = 0;
    final transports = <_FakeAcpTransport>[];

    _FakeAcpTransport makeAcp() {
      final idx = ++spawnedCount;
      final acp = _FakeAcpTransport();
      acp.onWrite = (msg) {
        final id = msg['id'];
        final method = msg['method'];
        if (method == 'initialize') {
          acp.respond(id, {'protocolVersion': 1});
        } else if (method == 'session/new') {
          acp.respond(id, {'sessionId': 'cb-proc-$idx'});
        } else if (method == 'session/set_model') {
          acp.respond(id, {});
        } else if (method == 'session/prompt') {
          acp.notify('session/update', {
            'sessionId': 'cb-proc-$idx',
            'update': {
              'sessionUpdate': 'agent_message_chunk',
              'content': {'type': 'text', 'text': 'Reply from proc $idx'},
            },
          });
          acp.respond(id, {'stopReason': 'end_turn'});
        }
      };
      transports.add(acp);
      return acp;
    }

    final transport = CodeBuddyTransport.forTest(
      const ClaudeLaunch(cwd: '/tmp/proj', model: 'glm-5.3-flash'),
      makeAcp(),
      spawnTransport: () async => makeAcp(),
    );
    final events = <Map<String, Object?>>[];
    final sub = transport.messages.listen(events.add);
    await Future<void>.delayed(const Duration(milliseconds: 20));

    transport.write({
      'type': 'user',
      'uuid': 'u1',
      'message': {'role': 'user', 'content': 'Turn 1'},
    });
    await Future<void>.delayed(const Duration(milliseconds: 30));
    expect(spawnedCount, 1);

    transport.write({
      'type': 'control_request',
      'request_id': 'rw-respawn',
      'request': {
        'subtype': 'rewind_conversation',
        'target_message_uuid': 'u1',
      },
    });
    await Future<void>.delayed(const Duration(milliseconds: 30));

    // Old process was closed, but transport did NOT emit ClaudeExit.
    expect(events.where((e) => e['type'] == 'exit'), isEmpty);

    // Next turn spawns a brand-new ACP process and succeeds.
    transport.write({
      'type': 'user',
      'uuid': 'u2',
      'message': {'role': 'user', 'content': 'Turn 2 after rewind'},
    });
    await Future<void>.delayed(const Duration(milliseconds: 40));
    expect(spawnedCount, 2);
    final results = events.where((e) => e['type'] == 'result').toList();
    expect(results.length, 2);
    expect(results[1]['stop_reason'], 'end_turn');

    await sub.cancel();
    transport.close();
  });

  test('CodeBuddyTransport surfaces refusal as error and settles unfinished tools on cancel', () async {
    final acp = _FakeAcpTransport();
    final events = <Map<String, Object?>>[];
    final promptResponders = <Object?, void Function(String stopReason)>{};
    var promptNum = 0;

    acp.onWrite = (msg) {
      final id = msg['id'];
      final method = msg['method'];
      if (method == 'initialize') {
        acp.respond(id, {'protocolVersion': 1});
      } else if (method == 'session/new') {
        acp.respond(id, {'sessionId': 'cb-err-1'});
      } else if (method == 'session/set_model') {
        acp.respond(id, {});
      } else if (method == 'session/prompt') {
        promptNum++;
        if (promptNum == 1) {
          acp.respond(id, {'stopReason': 'refusal'});
        } else {
          acp.notify('session/update', {
            'sessionId': 'cb-err-1',
            'update': {
              'sessionUpdate': 'tool_call',
              'toolCallId': 't-hang',
              'kind': 'execute',
              'title': 'Run long build',
              'rawInput': {'command': 'sleep 60'},
            },
          });
          promptResponders[id] = (reason) => acp.respond(id, {'stopReason': reason});
        }
      } else if (method == 'session/cancel') {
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

    // Turn 1: refusal with no assistant text -> surfaces error.
    transport.write({
      'type': 'user',
      'uuid': 'u-refusal',
      'message': {'role': 'user', 'content': 'refused prompt'},
    });
    await Future<void>.delayed(const Duration(milliseconds: 30));
    final firstResult = events.firstWhere((e) => e['type'] == 'result');
    expect(firstResult['is_error'], isTrue);
    expect(firstResult['stop_reason'], 'refusal');

    // Turn 2: cancelled while tool call is in-flight -> synthetic tool_result emitted.
    transport.write({
      'type': 'user',
      'uuid': 'u-tool',
      'message': {'role': 'user', 'content': 'run build'},
    });
    await Future<void>.delayed(const Duration(milliseconds: 20));
    transport.write({
      'type': 'control_request',
      'request_id': 'int-tool',
      'request': {'subtype': 'interrupt'},
    });
    await Future<void>.delayed(const Duration(milliseconds: 30));

    final toolResults = events.where((e) {
      if (e['type'] != 'user') return false;
      final content = (e['message'] as Map?)?['content'];
      return content is List &&
          content.any((b) => b is Map && b['type'] == 'tool_result' && b['tool_use_id'] == 't-hang');
    }).toList();
    expect(toolResults.length, 1);

    await sub.cancel();
    transport.close();
  });

  test('CodeBuddyTransport force-respawns hung cancel after cancelGrace and runs queued priority=now turn', () async {
    var spawnedCount = 0;

    _FakeAcpTransport makeAcp() {
      final idx = ++spawnedCount;
      final acp = _FakeAcpTransport();
      acp.onWrite = (msg) {
        final id = msg['id'];
        final method = msg['method'];
        if (method == 'initialize') {
          acp.respond(id, {'protocolVersion': 1});
        } else if (method == 'session/new') {
          acp.respond(id, {'sessionId': 'cb-grace-$idx'});
        } else if (method == 'session/set_model') {
          acp.respond(id, {});
        } else if (method == 'session/prompt') {
          if (idx == 1) {
            // Simulate a wedged first process that ignores session/cancel.
            return;
          }
          acp.notify('session/update', {
            'sessionId': 'cb-grace-$idx',
            'update': {
              'sessionUpdate': 'agent_message_chunk',
              'content': {'type': 'text', 'text': 'Recovered on proc $idx'},
            },
          });
          acp.respond(id, {'stopReason': 'end_turn'});
        }
      };
      return acp;
    }

    final transport = CodeBuddyTransport.forTest(
      const ClaudeLaunch(cwd: '/tmp/proj', model: 'glm-5.3-flash'),
      makeAcp(),
      cancelGrace: const Duration(milliseconds: 80),
      spawnTransport: () async => makeAcp(),
    );
    final events = <Map<String, Object?>>[];
    final sub = transport.messages.listen(events.add);
    await Future<void>.delayed(const Duration(milliseconds: 20));

    transport.write({
      'type': 'user',
      'uuid': 'u-hang',
      'message': {'role': 'user', 'content': 'hung turn'},
    });
    await Future<void>.delayed(const Duration(milliseconds: 20));

    transport.write({
      'type': 'user',
      'uuid': 'u-now',
      'priority': 'now',
      'message': {'role': 'user', 'content': 'urgent turn'},
    });

    await Future<void>.delayed(const Duration(milliseconds: 180));
    expect(spawnedCount, 2);
    expect(events.where((e) => e['type'] == 'exit'), isEmpty);
    final results = events.where((e) => e['type'] == 'result').toList();
    expect(results.length, 2);
    expect(results[0]['stop_reason'], 'cancelled');
    expect(results[1]['stop_reason'], 'end_turn');

    await sub.cancel();
    transport.close();
  });

  test('CodeBuddyTransport emits Write create payload and Edit structuredPatch diff', () async {
    final acp = _FakeAcpTransport();
    final events = <Map<String, Object?>>[];

    acp.onWrite = (msg) {
      final id = msg['id'];
      final method = msg['method'];
      if (method == 'initialize') {
        acp.respond(id, {'protocolVersion': 1});
      } else if (method == 'session/new') {
        acp.respond(id, {'sessionId': 'cb-diff-1'});
      } else if (method == 'session/set_model') {
        acp.respond(id, {});
      } else if (method == 'session/prompt') {
        // 1. Write new file: diff in tool_call, plain text summary in completed update.
        acp.notify('session/update', {
          'sessionId': 'cb-diff-1',
          'update': {
            'sessionUpdate': 'tool_call',
            'toolCallId': 'call-write',
            'kind': 'edit',
            'title': 'Write /tmp/new_script.py',
            'content': [
              {
                'type': 'diff',
                'path': '/tmp/new_script.py',
                'oldText': null,
                'newText': 'print("hello")\n',
              },
            ],
            'locations': [
              {'path': '/tmp/new_script.py'},
            ],
          },
        });
        acp.notify('session/update', {
          'sessionId': 'cb-diff-1',
          'update': {
            'sessionUpdate': 'tool_call_update',
            'toolCallId': 'call-write',
            'status': 'completed',
            'content': [
              {
                'type': 'content',
                'content': {
                  'type': 'text',
                  'text': 'Successfully created and wrote to new file: /tmp/new_script.py',
                },
              },
            ],
          },
        });

        // 2. Edit existing file: diff with oldText -> structuredPatch with -/+ lines.
        acp.notify('session/update', {
          'sessionId': 'cb-diff-1',
          'update': {
            'sessionUpdate': 'tool_call',
            'toolCallId': 'call-edit',
            'kind': 'edit',
            'title': 'Edit `version.go`',
            'content': [
              {
                'type': 'diff',
                'path': '/tmp/version.go',
                'oldText': 'package version\n\nvar Version = "1.2.7"\n',
                'newText': 'package version\n\nvar Version = "1.2.8"\n',
              },
            ],
            'locations': [
              {'path': '/tmp/version.go'},
            ],
          },
        });
        acp.notify('session/update', {
          'sessionId': 'cb-diff-1',
          'update': {
            'sessionUpdate': 'tool_call_update',
            'toolCallId': 'call-edit',
            'status': 'completed',
          },
        });
        acp.respond(id, {'stopReason': 'end_turn'});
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
      'uuid': 'u-diff',
      'message': {'role': 'user', 'content': 'edit files'},
    });
    await Future<void>.delayed(const Duration(milliseconds: 40));

    // Verify Write tool_use + tool_use_result(type: create, content: ...).
    final writeUse = events.firstWhere(
      (e) =>
          e['type'] == 'assistant' &&
          ((e['message'] as Map)['content'] as List).any(
            (b) => b is Map && b['id'] == 'call-write',
          ),
    );
    final writeBlock =
        ((writeUse['message'] as Map)['content'] as List).first as Map;
    expect(writeBlock['name'], 'Write');
    expect((writeBlock['input'] as Map)['content'], 'print("hello")\n');

    final writeResult = events.firstWhere(
      (e) =>
          e['type'] == 'user' &&
          ((e['message'] as Map)['content'] is List) &&
          ((e['message'] as Map)['content'] as List).any(
            (b) => b is Map && b['tool_use_id'] == 'call-write',
          ),
    );
    final writeStruct = writeResult['tool_use_result'] as Map?;
    expect(writeStruct?['type'], 'create');
    expect(writeStruct?['filePath'], '/tmp/new_script.py');
    expect(writeStruct?['content'], 'print("hello")\n');

    // Verify Edit tool_use + tool_use_result(structuredPatch: [...]).
    final editResult = events.firstWhere(
      (e) =>
          e['type'] == 'user' &&
          ((e['message'] as Map)['content'] is List) &&
          ((e['message'] as Map)['content'] as List).any(
            (b) => b is Map && b['tool_use_id'] == 'call-edit',
          ),
    );
    final editStruct = editResult['tool_use_result'] as Map?;
    expect(editStruct?['filePath'], '/tmp/version.go');
    final patches = editStruct?['structuredPatch'] as List?;
    expect(patches, isNotNull);
    expect(patches!.length, 1);
    final lines = (patches.first as Map)['lines'] as List;
    expect(lines, contains('-var Version = "1.2.7"'));
    expect(lines, contains('+var Version = "1.2.8"'));

    await sub.cancel();
    transport.close();
  });

  test('CodeBuddyTransport maps native tool names, emits commands_changed, and defers empty tool_use persistence', () async {
    final acp = _FakeAcpTransport();
    final events = <Map<String, Object?>>[];
    final store = SessionStore(sessionId: 'sess-parity', cwd: '/tmp/proj');

    acp.onWrite = (msg) {
      final id = msg['id'];
      final method = msg['method'];
      if (method == 'initialize') {
        acp.respond(id, {'protocolVersion': 1});
      } else if (method == 'session/new') {
        acp.respond(id, {'sessionId': 'cb-parity-1'});
      } else if (method == 'session/set_model') {
        acp.respond(id, {});
      } else if (method == 'session/prompt') {
        acp.notify('session/update', {
          'sessionId': 'cb-parity-1',
          'update': {
            'sessionUpdate': 'available_commands_update',
            'availableCommands': [
              {'name': 'compact', 'description': 'Compact conversation'},
            ],
          },
        });
        // Placeholder tool_call with empty input, followed by update with real input.
        acp.notify('session/update', {
          'sessionId': 'cb-parity-1',
          'update': {
            'sessionUpdate': 'tool_call',
            'toolCallId': 'call-glob',
            'kind': 'search',
            'title': 'Find *.dart',
            'rawInput': <String, Object?>{},
            '_meta': {'codebuddy.ai/toolName': 'Glob'},
          },
        });
        acp.notify('session/update', {
          'sessionId': 'cb-parity-1',
          'update': {
            'sessionUpdate': 'tool_call_update',
            'toolCallId': 'call-glob',
            'status': 'completed',
            'rawInput': {'pattern': '**/*.dart'},
            'rawOutput': {'text': 'lib/main.dart'},
          },
        });
        acp.notify('session/update', {
          'sessionId': 'cb-parity-1',
          'update': {
            'sessionUpdate': 'tool_call',
            'toolCallId': 'call-ws',
            'kind': 'fetch',
            'title': '"flutter acp"',
            'rawInput': {'query': 'flutter acp'},
            '_meta': {'codebuddy.ai/toolName': 'WebSearch'},
          },
        });
        acp.notify('session/update', {
          'sessionId': 'cb-parity-1',
          'update': {
            'sessionUpdate': 'tool_call_update',
            'toolCallId': 'call-ws',
            'status': 'completed',
            'rawOutput': {'text': 'results'},
          },
        });
        acp.notify('session/update', {
          'sessionId': 'cb-parity-1',
          'update': {
            'sessionUpdate': 'tool_call',
            'toolCallId': 'call-agent',
            'kind': 'other',
            'title': 'general-purpose',
            'rawInput': {'description': 'Audit code', 'prompt': 'Check files'},
            '_meta': {'codebuddy.ai/toolName': 'Agent'},
          },
        });
        acp.notify('session/update', {
          'sessionId': 'cb-parity-1',
          'update': {
            'sessionUpdate': 'tool_call_update',
            'toolCallId': 'call-agent',
            'status': 'completed',
            'rawOutput': {'text': 'done'},
          },
        });
        acp.respond(id, {'stopReason': 'end_turn'});
      }
    };

    final transport = CodeBuddyTransport.forTest(
      const ClaudeLaunch(cwd: '/tmp/proj', model: 'glm-5.3-flash'),
      acp,
      sessionStore: store,
    );
    final sub = transport.messages.listen(events.add);
    await Future<void>.delayed(const Duration(milliseconds: 20));

    transport.write({
      'type': 'user',
      'uuid': 'u-parity',
      'message': {'role': 'user', 'content': 'run tools'},
    });
    await Future<void>.delayed(const Duration(milliseconds: 40));

    // commands_changed emitted for slash command picker.
    final cmdChanged = events.where(
      (e) => e['type'] == 'system' && e['subtype'] == 'commands_changed',
    );
    expect(cmdChanged.length, 1);

    // Persisted SessionStore has Glob (with non-empty input!), WebSearch, and Agent.
    final toolUses = [
      for (final entry in store.chain)
        if (entry['type'] == 'assistant')
          for (final b in ((entry['message'] as Map)['content'] as List))
            if (b is Map && b['type'] == 'tool_use') b,
    ];
    expect(toolUses.map((b) => b['name']).toList(), ['Glob', 'WebSearch', 'Agent']);
    expect((toolUses.first['input'] as Map)['pattern'], '**/*.dart');

    // CLI args builder includes system prompt and add-dir on POSIX, omits inline multiline prompt on Windows.
    final posixArgs = buildCodeBuddyCliArgs(
      const ClaudeLaunch(
        cwd: '/tmp/proj',
        directories: ['/tmp/extra'],
        permissionMode: 'acceptEdits',
        autocompact: 200000,
      ),
      isWindows: false,
    );
    expect(posixArgs, containsAllInOrder(['--add-dir', '/tmp/extra']));
    expect(posixArgs, containsAllInOrder(['--permission-mode', 'acceptEdits']));
    expect(posixArgs, containsAllInOrder(['--autocompact', '200000']));
    expect(posixArgs, contains('--append-system-prompt'));

    final winArgs = buildCodeBuddyCliArgs(
      const ClaudeLaunch(cwd: '/tmp/proj', approvesAll: true),
      isWindows: true,
    );
    expect(winArgs, contains('-y'));
    expect(winArgs, isNot(contains('--append-system-prompt')));

    await sub.cancel();
    transport.close();
  });

  test('CodeBuddyTransport handles permission_suggestions, acceptEdits without kind, AskUserQuestion answers, and ExitPlanMode plan', () async {
    final acp = _FakeAcpTransport();
    final events = <Map<String, Object?>>[];
    final permissionResponses = <Object?, Map<String, Object?>>{};
    Map<String, Object?>? resolveInterruptionParams;

    acp.onWrite = (msg) {
      final id = msg['id'];
      final method = msg['method'];
      if (method == 'initialize') {
        acp.respond(id, {'protocolVersion': 1});
      } else if (method == 'session/new') {
        acp.respond(id, {'sessionId': 'cb-perm-1'});
      } else if (method == 'session/set_model' ||
          method == 'session/set_config_option') {
        acp.respond(id, {});
      } else if (method == '_codebuddy.ai/resolveInterruption') {
        resolveInterruptionParams = (msg['params'] as Map).cast<String, Object?>();
        acp.respond(id, {'resolved': true, 'queued': false});
      } else if (method == null && msg.containsKey('result')) {
        permissionResponses[id] = (msg['result'] as Map).cast<String, Object?>();
      }
    };

    final transport = CodeBuddyTransport.forTest(
      const ClaudeLaunch(
        cwd: '/tmp/proj',
        model: 'glm-5.3-flash',
        permissionMode: 'acceptEdits',
      ),
      acp,
    );
    final sub = transport.messages.listen(events.add);
    await Future<void>.delayed(const Duration(milliseconds: 20));

    // 1. acceptEdits auto-approves Edit even when CodeBuddy omits `kind` and `title`.
    acp._incoming.add({
      'jsonrpc': '2.0',
      'id': 'perm-edit-1',
      'method': 'session/request_permission',
      'params': {
        'sessionId': 'cb-perm-1',
        'options': [
          {'kind': 'allow_always', 'name': 'Always Allow', 'optionId': 'allow_always'},
          {'kind': 'allow_once', 'name': 'Allow', 'optionId': 'allow'},
          {'kind': 'reject_once', 'name': 'Reject', 'optionId': 'reject'},
        ],
        'toolCall': {
          'toolCallId': 'call-edit-1',
          'rawInput': {'file_path': '/tmp/a.dart'},
          '_meta': {'codebuddy.ai/toolName': 'Edit'},
        },
      },
    });
    await Future<void>.delayed(const Duration(milliseconds: 20));
    expect(
      (permissionResponses['perm-edit-1']?['outcome'] as Map?)?['optionId'],
      'allow_always',
    );

    // 2. Bash permission emits permission_suggestions and honors Always Allow.
    acp._incoming.add({
      'jsonrpc': '2.0',
      'id': 'perm-bash-1',
      'method': 'session/request_permission',
      'params': {
        'sessionId': 'cb-perm-1',
        'options': [
          {'kind': 'allow_always', 'name': 'Always Allow', 'optionId': 'allow_always'},
          {'kind': 'allow_once', 'name': 'Allow', 'optionId': 'allow'},
          {'kind': 'reject_once', 'name': 'Reject', 'optionId': 'reject'},
        ],
        'toolCall': {
          'toolCallId': 'call-bash-1',
          'rawInput': {'command': 'git status'},
          '_meta': {'codebuddy.ai/toolName': 'Bash'},
        },
      },
    });
    await Future<void>.delayed(const Duration(milliseconds: 20));
    final bashCtrl = events.firstWhere(
      (e) =>
          e['type'] == 'control_request' &&
          (e['request'] as Map)['tool_name'] == 'Bash',
    );
    final bashReq = bashCtrl['request'] as Map;
    expect(bashReq['permission_suggestions'], isA<List>());
    expect((bashReq['permission_suggestions'] as List), isNotEmpty);

    transport.write({
      'type': 'control_response',
      'response': {
        'request_id': bashCtrl['request_id'],
        'response': {
          'behavior': 'allow',
          'updatedPermissions': bashReq['permission_suggestions'],
        },
      },
    });
    await Future<void>.delayed(const Duration(milliseconds: 20));
    expect(
      (permissionResponses['perm-bash-1']?['outcome'] as Map?)?['optionId'],
      'allow_always',
    );

    // 3. Switch to bypassPermissions: AskUserQuestion and ExitPlanMode STILL prompt.
    transport.write({
      'type': 'control_request',
      'request_id': 'mode-bypass',
      'request': {'subtype': 'set_permission_mode', 'mode': 'bypassPermissions'},
    });
    await Future<void>.delayed(const Duration(milliseconds: 20));

    acp._incoming.add({
      'jsonrpc': '2.0',
      'id': 'perm-ask-1',
      'method': 'session/request_permission',
      'params': {
        'sessionId': 'cb-perm-1',
        'options': [
          {'kind': 'allow_once', 'name': 'Allow', 'optionId': 'allow'},
          {'kind': 'reject_once', 'name': 'Reject', 'optionId': 'reject'},
        ],
        'toolCall': {
          'toolCallId': 'call-ask-1',
          'rawInput': {
            'questions': [
              {'question': 'Framework?', 'options': [{'label': 'Flutter'}]},
            ],
          },
          '_meta': {'codebuddy.ai/toolName': 'AskUserQuestion'},
        },
      },
    });
    await Future<void>.delayed(const Duration(milliseconds: 20));
    final askCtrl = events.firstWhere(
      (e) =>
          e['type'] == 'control_request' &&
          (e['request'] as Map)['tool_name'] == 'AskUserQuestion',
    );
    transport.write({
      'type': 'control_response',
      'response': {
        'request_id': askCtrl['request_id'],
        'response': {
          'behavior': 'allow',
          'updatedInput': {
            'answers': {'Framework?': 'Flutter'},
          },
        },
      },
    });
    await Future<void>.delayed(const Duration(milliseconds: 20));
    expect(resolveInterruptionParams?['toolCallId'], 'call-ask-1');
    expect(resolveInterruptionParams?['decision'], 'allow');
    expect(
      (resolveInterruptionParams?['answers'] as Map?)?['Framework?'],
      'Flutter',
    );

    // 4. ExitPlanMode carries plan markdown from _meta['codebuddy.ai/plan'].
    acp._incoming.add({
      'jsonrpc': '2.0',
      'id': 'perm-plan-1',
      'method': 'session/request_permission',
      'params': {
        'sessionId': 'cb-perm-1',
        'options': [
          {'kind': 'allow_once', 'name': 'Allow', 'optionId': 'allow'},
          {'kind': 'reject_once', 'name': 'Reject', 'optionId': 'reject'},
        ],
        'toolCall': {
          'toolCallId': 'call-plan-1',
          'rawInput': <String, Object?>{},
          '_meta': {
            'codebuddy.ai/toolName': 'ExitPlanMode',
            'codebuddy.ai/plan': '# My Plan\n1. Step one',
          },
        },
      },
    });
    await Future<void>.delayed(const Duration(milliseconds: 20));
    final planCtrl = events.firstWhere(
      (e) =>
          e['type'] == 'control_request' &&
          (e['request'] as Map)['tool_name'] == 'ExitPlanMode',
    );
    expect(
      ((planCtrl['request'] as Map)['input'] as Map)['plan'],
      '# My Plan\n1. Step one',
    );

    await sub.cancel();
    transport.close();
  });
}
