import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;

import 'package:bao_agent/bao_agent.dart' show SessionStore;
import 'package:bao_remote/acp.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:langshenagent/chat/chat_models.dart';
import 'package:langshenagent/kernel/claude_code/claude_code_translator.dart';
import 'package:langshenagent/kernel/claude_code/claude_code_transport.dart';
import 'package:langshenagent/kernel/claude_code/turn_stats.dart';
import 'package:langshenagent/kernel/codebuddy/codebuddy_accounts.dart';
import 'package:langshenagent/kernel/codebuddy/codebuddy_process_io.dart';
import 'package:langshenagent/kernel/codebuddy/codebuddy_transport_io.dart';
import 'package:langshenagent/kernel/kernel_event.dart';
import 'package:langshenagent/usage/agy_usage_meter.dart';
import 'package:langshenagent/usage/usage_record.dart';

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

  test('CodeBuddyTransport handles stopReason=error, real prompt usage, and List /compact ordering', () async {
    final acp = _FakeAcpTransport();
    final events = <Map<String, Object?>>[];
    final sentPrompts = <List<Object?>>[];
    var turn = 0;

    acp.onWrite = (msg) {
      final id = msg['id'];
      final method = msg['method'];
      if (method == 'initialize') {
        acp.respond(id, {'protocolVersion': 1});
      } else if (method == 'session/new') {
        acp.respond(id, {'sessionId': 'cb-err-usage-1'});
      } else if (method == 'session/set_model') {
        acp.respond(id, {});
      } else if (method == 'session/prompt') {
        turn++;
        sentPrompts.add((msg['params'] as Map)['prompt'] as List<Object?>);
        if (turn == 1) {
          acp.respond(id, {
            'stopReason': 'error',
            'error': {'message': 'tool loop detected'},
          });
        } else {
          acp.respond(id, {
            'stopReason': 'end_turn',
            'usage': {
              'inputTokens': 1234,
              'outputTokens': 567,
              'cachedReadTokens': 890,
              'cachedWriteTokens': 12,
            },
          });
        }
      }
    };

    final transport = CodeBuddyTransport.forTest(
      const ClaudeLaunch(cwd: '/tmp/proj', model: 'glm-5.3-flash'),
      acp,
    );
    final sub = transport.messages.listen(events.add);
    await Future<void>.delayed(const Duration(milliseconds: 20));

    // Turn 1: stopReason == 'error' surfaces as is_error: true.
    transport.write({
      'type': 'user',
      'uuid': 'u-err',
      'message': {'role': 'user', 'content': 'cause loop'},
    });
    await Future<void>.delayed(const Duration(milliseconds: 30));
    final firstResult = events.firstWhere((e) => e['type'] == 'result');
    expect(firstResult['is_error'], isTrue);
    expect(firstResult['stop_reason'], 'error');
    expect(firstResult['result'], 'tool loop detected');

    // Turn 2: /compact in List content block emits compacting status, keeps
    // /compact first, and reports real usage tokens.
    transport.write({
      'type': 'user',
      'uuid': 'u-compact',
      'message': {
        'role': 'user',
        'content': [
          {'type': 'text', 'text': '<system-reminder>note</system-reminder>'},
          {'type': 'text', 'text': '/compact'},
        ],
      },
    });
    await Future<void>.delayed(const Duration(milliseconds: 30));
    expect((sentPrompts[1].first as Map)['text'], '/compact');
    final statuses = events
        .where((e) => e['type'] == 'system' && e['subtype'] == 'status')
        .map((e) => e['status'])
        .toList();
    expect(statuses, ['compacting', null]);
    final results = events.where((e) => e['type'] == 'result').toList();
    final usage = results[1]['usage'] as Map;
    expect(usage['input_tokens'], 1234);
    expect(usage['output_tokens'], 567);
    expect(usage['cache_read_input_tokens'], 890);
    expect(usage['cache_creation_input_tokens'], 12);

    await sub.cancel();
    transport.close();
  });

  test('CodeBuddyTransport hides isCompactInternal chunks, nests subagent parentToolCallId, and ignores raw TodoWrite tool_call', () async {
    final acp = _FakeAcpTransport();
    final events = <Map<String, Object?>>[];
    final store = SessionStore(sessionId: 'sess-subagent', cwd: '/tmp/proj');

    acp.onWrite = (msg) {
      final id = msg['id'];
      final method = msg['method'];
      if (method == 'initialize') {
        acp.respond(id, {'protocolVersion': 1});
      } else if (method == 'session/new') {
        acp.respond(id, {'sessionId': 'cb-sub-1'});
      } else if (method == 'session/set_model') {
        acp.respond(id, {});
      } else if (method == 'session/prompt') {
        // 1. Internal auto-compaction chunk should NOT leak into chat text.
        acp.notify('session/update', {
          'sessionId': 'cb-sub-1',
          'update': {
            'sessionUpdate': 'agent_message_chunk',
            'content': {'type': 'text', 'text': 'INTERNAL COMPACT SUMMARY'},
            '_meta': {'codebuddy.ai/isCompactInternal': true},
          },
        });
        // 2. Raw TodoWrite tool_call (no function_call_result) should be ignored.
        acp.notify('session/update', {
          'sessionId': 'cb-sub-1',
          'update': {
            'sessionUpdate': 'tool_call',
            'toolCallId': 'call-raw-todo',
            'kind': 'think',
            'title': 'Update TODOs',
            '_meta': {'codebuddy.ai/toolName': 'TodoWrite'},
          },
        });
        // 3. Parent Agent tool_call + child Read tool_call + child text chunk.
        acp.notify('session/update', {
          'sessionId': 'cb-sub-1',
          'update': {
            'sessionUpdate': 'tool_call',
            'toolCallId': 'call-parent-agent',
            'kind': 'other',
            'title': 'Explorer',
            'rawInput': {'description': 'Explore', 'prompt': 'Read main'},
            '_meta': {'codebuddy.ai/toolName': 'Agent'},
          },
        });
        acp.notify('session/update', {
          'sessionId': 'cb-sub-1',
          'update': {
            'sessionUpdate': 'tool_call',
            'toolCallId': 'call-child-read',
            'kind': 'read',
            'title': 'Read main.dart',
            'rawInput': {'file_path': '/tmp/main.dart'},
            '_meta': {
              'codebuddy.ai/toolName': 'Read',
              'codebuddy.ai/parentToolCallId': 'call-parent-agent',
            },
          },
        });
        acp.notify('session/update', {
          'sessionId': 'cb-sub-1',
          'update': {
            'sessionUpdate': 'tool_call_update',
            'toolCallId': 'call-child-read',
            'status': 'completed',
            'rawOutput': {'text': 'void main() {}'},
            '_meta': {
              'codebuddy.ai/toolName': 'Read',
              'codebuddy.ai/parentToolCallId': 'call-parent-agent',
            },
          },
        });
        acp.notify('session/update', {
          'sessionId': 'cb-sub-1',
          'update': {
            'sessionUpdate': 'agent_message_chunk',
            'content': {'type': 'text', 'text': 'Subagent answer'},
            '_meta': {'codebuddy.ai/parentToolCallId': 'call-parent-agent'},
          },
        });
        acp.notify('session/update', {
          'sessionId': 'cb-sub-1',
          'update': {
            'sessionUpdate': 'tool_call_update',
            'toolCallId': 'call-parent-agent',
            'status': 'completed',
            'rawOutput': {'text': 'Subagent answer'},
            '_meta': {'codebuddy.ai/toolName': 'Agent'},
          },
        });
        acp.notify('session/update', {
          'sessionId': 'cb-sub-1',
          'update': {
            'sessionUpdate': 'agent_message_chunk',
            'content': {'type': 'text', 'text': 'Main reply'},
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
      'uuid': 'u-sub',
      'message': {'role': 'user', 'content': 'explore'},
    });
    await Future<void>.delayed(const Duration(milliseconds: 40));

    // Compacting status toggled on and off, and internal summary never leaked.
    final statuses = events
        .where((e) => e['type'] == 'system' && e['subtype'] == 'status')
        .map((e) => e['status'])
        .toList();
    expect(statuses, ['compacting', null]);
    expect(events.toString(), isNot(contains('INTERNAL COMPACT SUMMARY')));

    // Raw TodoWrite never emitted or settled as an error.
    expect(events.toString(), isNot(contains('call-raw-todo')));

    // Child Read tool_use, child Read tool_result, and child text all carry parent_tool_use_id.
    final childToolUse = events.firstWhere(
      (e) =>
          e['type'] == 'assistant' &&
          ((e['message'] as Map)['content'] as List).any(
            (b) => b is Map && b['id'] == 'call-child-read',
          ),
    );
    expect(childToolUse['parent_tool_use_id'], 'call-parent-agent');

    final childToolResult = events.firstWhere(
      (e) =>
          e['type'] == 'user' &&
          ((e['message'] as Map)['content'] is List) &&
          ((e['message'] as Map)['content'] as List).any(
            (b) => b is Map && b['tool_use_id'] == 'call-child-read',
          ),
    );
    expect(childToolResult['parent_tool_use_id'], 'call-parent-agent');

    final childAssistantText = events.firstWhere(
      (e) =>
          e['type'] == 'assistant' &&
          ((e['message'] as Map)['content'] as List).any(
            (b) => b is Map && b['text'] == 'Subagent answer',
          ),
    );
    expect(childAssistantText['parent_tool_use_id'], 'call-parent-agent');

    // Main reply stays top-level (parent_tool_use_id: null).
    final mainReply = events.firstWhere(
      (e) =>
          e['type'] == 'assistant' &&
          ((e['message'] as Map)['content'] as List).any(
            (b) => b is Map && b['text'] == 'Main reply',
          ),
    );
    expect(mainReply['parent_tool_use_id'], isNull);

    await sub.cancel();
    transport.close();
  });

  test('CodeBuddyTransport keeps unsigned thinking out of SessionStore and sanitizes non-Claude toolCallIds', () async {
    final acp = _FakeAcpTransport();
    final events = <Map<String, Object?>>[];
    final store = SessionStore(sessionId: 'sess-claude-compat', cwd: '/tmp/proj');

    acp.onWrite = (msg) {
      final id = msg['id'];
      final method = msg['method'];
      if (method == 'initialize') {
        acp.respond(id, {'protocolVersion': 1});
      } else if (method == 'session/new') {
        acp.respond(id, {'sessionId': 'cb-compat-1'});
      } else if (method == 'session/set_model') {
        acp.respond(id, {});
      } else if (method == 'session/prompt') {
        acp.notify('session/update', {
          'sessionId': 'cb-compat-1',
          'update': {
            'sessionUpdate': 'agent_thought_chunk',
            'content': {'type': 'text', 'text': 'internal reasoning'},
          },
        });
        acp.notify('session/update', {
          'sessionId': 'cb-compat-1',
          'update': {
            'sessionUpdate': 'tool_call',
            'toolCallId': 'mcp:server/call.1',
            'kind': 'read',
            'title': 'Read a.dart',
            'rawInput': {'file_path': '/tmp/a.dart'},
          },
        });
        acp.notify('session/update', {
          'sessionId': 'cb-compat-1',
          'update': {
            'sessionUpdate': 'tool_call_update',
            'toolCallId': 'mcp:server/call.1',
            'status': 'completed',
            'rawOutput': {'text': 'ok'},
          },
        });
        acp.notify('session/update', {
          'sessionId': 'cb-compat-1',
          'update': {
            'sessionUpdate': 'agent_message_chunk',
            'content': {'type': 'text', 'text': 'Final answer'},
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
      'uuid': 'u-compat',
      'message': {'role': 'user', 'content': 'check'},
    });
    await Future<void>.delayed(const Duration(milliseconds: 40));

    // Thinking was emitted live to the UI...
    expect(
      events.any(
        (e) =>
            e['type'] == 'assistant' &&
            ((e['message'] as Map)['content'] as List).any(
              (b) => b is Map && b['type'] == 'thinking',
            ),
      ),
      isTrue,
    );
    // ...but NOT written to SessionStore (would 400 on Anthropic API).
    expect(store.chain.toString(), isNot(contains('internal reasoning')));
    expect(store.chain.toString(), contains('Final answer'));

    // Tool call ID sanitized for Anthropic API compatibility (`^[A-Za-z0-9_-]+$`).
    final toolUseIds = [
      for (final entry in store.chain)
        if (entry['type'] == 'assistant')
          for (final b in ((entry['message'] as Map)['content'] as List))
            if (b is Map && b['type'] == 'tool_use') b['id'],
    ];
    expect(toolUseIds, ['cb_mcp_server_call_1']);
    final toolResultIds = [
      for (final entry in store.chain)
        if (entry['type'] == 'user' && (entry['message'] as Map)['content'] is List)
          for (final b in ((entry['message'] as Map)['content'] as List))
            if (b is Map && b['type'] == 'tool_result') b['tool_use_id'],
    ];
    expect(toolResultIds, ['cb_mcp_server_call_1']);

    await sub.cancel();
    transport.close();
  });

  test('End-to-end CodeBuddyTransport -> ClaudeTranslator renders CodeDiffItem (Write + CRLF Edit), nested AgentItem, and TodosReported', () async {
    final acp = _FakeAcpTransport();
    final kernelEvents = <KernelEvent>[];
    var seq = 0;
    final translator = ClaudeTranslator(
      nextSeq: () => ++seq,
      emit: kernelEvents.add,
    );

    acp.onWrite = (msg) {
      final id = msg['id'];
      final method = msg['method'];
      if (method == 'initialize') {
        acp.respond(id, {'protocolVersion': 1});
      } else if (method == 'session/new') {
        acp.respond(id, {'sessionId': 'cb-e2e-1'});
      } else if (method == 'session/set_model') {
        acp.respond(id, {});
      } else if (method == 'session/prompt') {
        // 1. Plan -> TodosReported
        acp.notify('session/update', {
          'sessionId': 'cb-e2e-1',
          'update': {
            'sessionUpdate': 'plan',
            'entries': [
              {'content': 'Update version', 'status': 'in_progress'},
            ],
          },
        });
        // 2. Write new file -> CodeDiffItem (added=2, removed=0)
        acp.notify('session/update', {
          'sessionId': 'cb-e2e-1',
          'update': {
            'sessionUpdate': 'tool_call',
            'toolCallId': 'e2e-write',
            'kind': 'edit',
            'title': 'Write /tmp/new.py',
            'content': [
              {
                'type': 'diff',
                'path': '/tmp/new.py',
                'oldText': null,
                'newText': 'a = 1\r\nb = 2',
              },
            ],
            'locations': [
              {'path': '/tmp/new.py'},
            ],
          },
        });
        acp.notify('session/update', {
          'sessionId': 'cb-e2e-1',
          'update': {
            'sessionUpdate': 'tool_call_update',
            'toolCallId': 'e2e-write',
            'status': 'completed',
          },
        });
        // 3. Edit with CRLF -> CodeDiffItem (added=1, removed=1, no trailing \r)
        acp.notify('session/update', {
          'sessionId': 'cb-e2e-1',
          'update': {
            'sessionUpdate': 'tool_call',
            'toolCallId': 'e2e-edit',
            'kind': 'edit',
            'title': 'Edit `version.go`',
            'content': [
              {
                'type': 'diff',
                'path': '/tmp/version.go',
                'oldText': 'package version\r\nvar V = "1.2.7"\r\n',
                'newText': 'package version\r\nvar V = "1.2.8"\r\n',
              },
            ],
          },
        });
        acp.notify('session/update', {
          'sessionId': 'cb-e2e-1',
          'update': {
            'sessionUpdate': 'tool_call_update',
            'toolCallId': 'e2e-edit',
            'status': 'completed',
          },
        });
        // 4. Agent subagent with nested Read tool
        acp.notify('session/update', {
          'sessionId': 'cb-e2e-1',
          'update': {
            'sessionUpdate': 'tool_call',
            'toolCallId': 'e2e-agent',
            'kind': 'other',
            'title': 'Explore',
            'rawInput': {'description': 'Scan repo', 'prompt': 'Check files'},
            '_meta': {'codebuddy.ai/toolName': 'Agent'},
          },
        });
        acp.notify('session/update', {
          'sessionId': 'cb-e2e-1',
          'update': {
            'sessionUpdate': 'tool_call',
            'toolCallId': 'e2e-child-read',
            'kind': 'read',
            'title': 'Read main.dart',
            'rawInput': {'file_path': '/tmp/main.dart'},
            '_meta': {
              'codebuddy.ai/toolName': 'Read',
              'codebuddy.ai/parentToolCallId': 'e2e-agent',
            },
          },
        });
        acp.notify('session/update', {
          'sessionId': 'cb-e2e-1',
          'update': {
            'sessionUpdate': 'tool_call_update',
            'toolCallId': 'e2e-child-read',
            'status': 'completed',
            'rawOutput': {'text': 'void main() {}'},
            '_meta': {
              'codebuddy.ai/toolName': 'Read',
              'codebuddy.ai/parentToolCallId': 'e2e-agent',
            },
          },
        });
        acp.notify('session/update', {
          'sessionId': 'cb-e2e-1',
          'update': {
            'sessionUpdate': 'tool_call_update',
            'toolCallId': 'e2e-agent',
            'status': 'completed',
            'rawOutput': {'text': 'Done'},
            '_meta': {'codebuddy.ai/toolName': 'Agent'},
          },
        });
        acp.respond(id, {'stopReason': 'end_turn'});
      }
    };

    final transport = CodeBuddyTransport.forTest(
      const ClaudeLaunch(cwd: '/tmp/proj', model: 'glm-5.3-flash'),
      acp,
    );
    final sub = transport.messages.listen(translator.translate);
    await Future<void>.delayed(const Duration(milliseconds: 20));

    transport.write({
      'type': 'user',
      'uuid': 'u-e2e',
      'message': {'role': 'user', 'content': 'do work'},
    });
    await Future<void>.delayed(const Duration(milliseconds: 50));

    // Verify plan update produced a TodoWrite ToolCallItem.
    final todoItems = kernelEvents
        .whereType<ItemUpserted>()
        .map((e) => e.item)
        .whereType<ToolCallItem>()
        .where((i) => i.kind == ToolKind.todo && i.tool == 'TodoWrite')
        .toList();
    expect(todoItems, isNotEmpty);
    expect(todoItems.last.target, 'Update version');

    // Verify Write and Edit produced CodeDiffItem with clean lines (no \r).
    final diffs = kernelEvents
        .whereType<ItemUpserted>()
        .map((e) => e.item)
        .whereType<CodeDiffItem>()
        .toList();
    expect(diffs.length, 2);
    expect(diffs[0].fileName, 'new.py');
    expect(diffs[0].added, 2);
    expect(diffs[0].removed, 0);
    expect(diffs[0].lines.every((l) => !l.text.contains('\r')), isTrue);
    expect(diffs[1].fileName, 'version.go');
    expect(diffs[1].added, 1);
    expect(diffs[1].removed, 1);
    expect(diffs[1].lines.every((l) => !l.text.contains('\r')), isTrue);

    // Verify child Read nested inside AgentItem.children, NOT emitted top-level.
    final topIds = kernelEvents
        .whereType<ItemUpserted>()
        .map((e) => e.id)
        .toSet();
    expect(topIds, contains('e2e-agent'));
    expect(topIds, isNot(contains('e2e-child-read')));
    final finalAgent = kernelEvents
        .whereType<ItemUpserted>()
        .where((e) => e.id == 'e2e-agent')
        .map((e) => e.item)
        .whereType<AgentItem>()
        .last;
    expect(finalAgent.children, isNotEmpty);

    await sub.cancel();
    transport.close();
  });

  test('resolveCodeBuddyCommand bypasses cmd.exe on Windows when node.exe and JS entrypoint exist', () async {
    final tmp = await Directory.systemTemp.createTemp('cb_win_cmd_');
    addTearDown(() => tmp.delete(recursive: true));
    final nodeDir = Directory('${tmp.path}/Program Files/nodejs')..createSync(recursive: true);
    final nodeExe = File('${nodeDir.path}/node.exe')..writeAsStringSync('');
    final binDir = Directory('${tmp.path}/cli/node_modules/.bin')..createSync(recursive: true);
    final cmdShim = File('${binDir.path}/codebuddy.cmd')..writeAsStringSync('');
    final jsEntry = File('${tmp.path}/cli/node_modules/@tencent-ai/codebuddy-code/bin/codebuddy')
      ..createSync(recursive: true)
      ..writeAsStringSync('');

    final resolved = resolveCodeBuddyCommand(
      cmdShim.path,
      {'PATH': nodeDir.path},
      isWindowsOverride: true,
    );
    expect(resolved.runInShell, isFalse);
    expect(resolved.executable, nodeExe.path);
    expect(resolved.prefixArgs, [jsEntry.path]);
  });

  test(
    'CodeBuddyTransport drains late trailing chunks after session/prompt, flushes unsolicited session_end turns, and surfaces max_tokens',
    () async {
      final acp = _FakeAcpTransport();
      final events = <Map<String, Object?>>[];
      final store = SessionStore(sessionId: 'cb-drain-1', cwd: '/tmp/proj');
      var promptCalls = 0;

      acp.onWrite = (msg) {
        final id = msg['id'];
        final method = msg['method'];
        if (method == 'initialize') {
          acp.respond(id, {'protocolVersion': 1});
        } else if (method == 'session/new') {
          acp.respond(id, {'sessionId': 'cb-s-drain'});
        } else if (method == 'session/prompt') {
          promptCalls++;
          if (promptCalls == 1) {
            // Simulate CodeBuddy CLI resolving session/prompt BEFORE the last
            // async `sendPromptSessionUpdate` chunks (including `[next-button:...]`)
            // finish flushing over stdout.
            acp.notify('session/update', {
              'sessionId': 'cb-s-drain',
              'update': {
                'sessionUpdate': 'agent_message_chunk',
                'content': {'type': 'text', 'text': '前半段回答。\n\n[next-button:'},
              },
            });
            acp.respond(id, {'stopReason': 'end_turn'});
            Future<void>.delayed(const Duration(milliseconds: 25), () {
              // Also verify plain String content (not Map) is handled safely.
              acp.notify('session/update', {
                'sessionId': 'cb-s-drain',
                'update': {
                  'sessionUpdate': 'agent_message_chunk',
                  'content': '继续执行] [next-button:查看日志]',
                },
              });
            });
          } else {
            acp.notify('session/update', {
              'sessionId': 'cb-s-drain',
              'update': {
                'sessionUpdate': 'agent_message_chunk',
                'content': {'type': 'text', 'text': '被截断的输出'},
              },
            });
            acp.respond(id, {'stopReason': 'max_tokens'});
          }
        } else if (id != null) {
          acp.respond(id, const {});
        }
      };

      final transport = CodeBuddyTransport.forTest(
        const ClaudeLaunch(cwd: '/tmp/proj', model: 'deepseek-v4.1-flash'),
        acp,
        sessionStore: store,
        trailingDrain: const Duration(milliseconds: 80),
      );
      final sub = transport.messages.listen(events.add);
      await Future<void>.delayed(const Duration(milliseconds: 20));

      // Turn 1: trailing `[next-button:...]` chunk arrives 25ms AFTER session/prompt resolves.
      transport.write({
        'type': 'user',
        'uuid': 'u-drain-1',
        'message': {'role': 'user', 'content': 'hello'},
      });
      await Future<void>.delayed(const Duration(milliseconds: 220));

      final turn1Assistant = events.firstWhere(
        (e) =>
            e['type'] == 'assistant' &&
            ((e['message'] as Map)['content'] as List).any(
              (b) => b is Map && b['type'] == 'text',
            ),
      );
      final turn1Text =
          ((((turn1Assistant['message'] as Map)['content'] as List).first)
              as Map)['text'] as String;
      expect(turn1Text, '前半段回答。\n\n[next-button:继续执行] [next-button:查看日志]');
      final turn1Result = events.firstWhere((e) => e['type'] == 'result');
      expect(turn1Result['is_error'], isFalse);

      // Unsolicited turn (background task completion without an active session/prompt):
      // streams thinking -> text -> session_end, and MUST be closed & persisted.
      events.clear();
      acp.notify('session/update', {
        'sessionId': 'cb-s-drain',
        'update': {
          'sessionUpdate': 'agent_thought_chunk',
          'content': {'type': 'text', 'text': '后台任务完成了'},
        },
      });
      acp.notify('session/update', {
        'sessionId': 'cb-s-drain',
        'update': {
          'sessionUpdate': 'agent_message_chunk',
          'content': {'type': 'text', 'text': '后台任务结果已就绪。\n\n[next-button:查看详情]'},
        },
      });
      acp.notify('session/update', {
        'sessionId': 'cb-s-drain',
        'update': {'sessionUpdate': 'session_end'},
      });
      await Future<void>.delayed(const Duration(milliseconds: 30));

      final unsolicitedAssistant = events.where(
        (e) =>
            e['type'] == 'assistant' &&
            ((e['message'] as Map)['content'] as List).any(
              (b) =>
                  b is Map &&
                  b['type'] == 'text' &&
                  '${b['text']}'.contains('后台任务结果已就绪'),
            ),
      );
      expect(unsolicitedAssistant, hasLength(1));
      expect(
        store.chain.any(
          (e) =>
              e['type'] == 'assistant' &&
              '${e['message']}'.contains('后台任务结果已就绪'),
        ),
        isTrue,
      );

      // Turn 2: max_tokens surfaces explicit truncation error while keeping text.
      events.clear();
      transport.write({
        'type': 'user',
        'uuid': 'u-drain-2',
        'message': {'role': 'user', 'content': 'long output'},
      });
      await Future<void>.delayed(const Duration(milliseconds: 220));

      final maxTokensResult = events.firstWhere((e) => e['type'] == 'result');
      expect(maxTokensResult['is_error'], isTrue);
      expect(maxTokensResult['stop_reason'], 'max_tokens');
      expect('${maxTokensResult['result']}', contains('max_tokens'));

      await sub.cancel();
      transport.close();
    },
  );

  test(
    'CodeBuddyTransport rotates accounts per request in random mode and transparently retries on 429 rate limit',
    () async {
      final accounts = CodeBuddyAccountsStore(persist: false);
      accounts.upsertAccount(
        const CodeBuddyAccount(
          id: 'acc-1',
          nickname: 'Alpha',
          accessToken: 'tok-1',
          variant: CodeBuddyVariant.cn,
          quota: CodeBuddyQuotaSnapshot(total: 1000, remaining: 500, used: 500),
        ),
        activate: true,
      );
      accounts.upsertAccount(
        const CodeBuddyAccount(
          id: 'acc-2',
          nickname: 'Beta',
          accessToken: 'tok-2',
          variant: CodeBuddyVariant.cn,
          quota: CodeBuddyQuotaSnapshot(total: 1000, remaining: 600, used: 400),
        ),
      );
      accounts.upsertAccount(
        const CodeBuddyAccount(
          id: 'acc-3',
          nickname: 'Gamma',
          accessToken: 'tok-3',
          variant: CodeBuddyVariant.cn,
          quota: CodeBuddyQuotaSnapshot(total: 1000, remaining: 700, used: 300),
        ),
      );
      accounts.setRotationMode(CodeBuddyRotationMode.random);

      final spawnedForAccount = <String>[];
      final promptAccounts = <String>[];
      var rateLimitedOnce = false;
      var sessionSeq = 0;

      _FakeAcpTransport makeFake(String accountId) {
        final fake = _FakeAcpTransport();
        fake.onWrite = (msg) {
          final id = msg['id'];
          final method = msg['method'];
          if (method == 'initialize') {
            fake.respond(id, {'protocolVersion': 1});
          } else if (method == 'session/new') {
            fake.respond(id, {'sessionId': 'cb-rot-${++sessionSeq}'});
          } else if (method == 'session/prompt') {
            promptAccounts.add(accountId);
            final params = (msg['params'] as Map).cast<String, Object?>();
            final sid = params['sessionId'] as String;
            if (!rateLimitedOnce && promptAccounts.length == 2) {
              rateLimitedOnce = true;
              fake.respond(id, {
                'stopReason': 'error',
                'error': {'message': 'HTTP 429 Too Many Requests: rate limit'},
              });
              return;
            }
            fake.notify('session/update', {
              'sessionId': sid,
              'update': {
                'sessionUpdate': 'agent_message_chunk',
                'content': {'type': 'text', 'text': 'Reply from $accountId'},
              },
            });
            fake.respond(id, {'stopReason': 'end_turn'});
          } else if (id != null) {
            fake.respond(id, const {});
          }
        };
        return fake;
      }

      spawnedForAccount.add('acc-1');
      final initialAcp = makeFake('acc-1');
      final events = <Map<String, Object?>>[];
      final transport = CodeBuddyTransport.forTest(
        const ClaudeLaunch(cwd: '/tmp/proj', model: 'glm-5.3-flash'),
        initialAcp,
        accountsStore: accounts,
        initialAccountId: 'acc-1',
        freshlyPickedAtStartup: true,
        random: math.Random(7),
        spawnTransport: () async {
          final activeId = accounts.activeAccount!.id;
          spawnedForAccount.add(activeId);
          return makeFake(activeId);
        },
      );
      final sub = transport.messages.listen(events.add);
      await Future<void>.delayed(const Duration(milliseconds: 20));

      // Turn 1 uses the startup-picked account (acc-1) without redundant respawn.
      transport.write({
        'type': 'user',
        'uuid': 'u-rot-1',
        'message': {'role': 'user', 'content': 'First question'},
      });
      await Future<void>.delayed(const Duration(milliseconds: 40));
      expect(promptAccounts, ['acc-1']);
      expect(spawnedForAccount, ['acc-1']);

      // Turn 2 rotates randomly to another account, hits 429 on first attempt,
      // cools that account down (preserving its cached credits), and transparently
      // retries on a third account — returning success with zero error result!
      events.clear();
      transport.write({
        'type': 'user',
        'uuid': 'u-rot-2',
        'message': {'role': 'user', 'content': 'Second question'},
      });
      await Future<void>.delayed(const Duration(milliseconds: 80));

      expect(promptAccounts.length, 3);
      final failedAccountId = promptAccounts[1];
      final retriedAccountId = promptAccounts[2];
      expect(failedAccountId, isNot('acc-1'));
      expect(retriedAccountId, isNot(failedAccountId));
      // Rate-limited account is cooled down, NOT zeroed to 0 credits.
      expect(accounts.isCoolingDown(failedAccountId), isTrue);
      expect(
        accounts.accounts
            .firstWhere((a) => a.id == failedAccountId)
            .quota!
            .remaining,
        greaterThan(0),
      );
      // Turn 2 succeeded transparently without emitting an error result.
      final results = events.where((e) => e['type'] == 'result').toList();
      expect(results, hasLength(1));
      expect(results.single['is_error'], isFalse);
      expect(
        events.any(
          (e) =>
              e['type'] == 'assistant' &&
              '${e['message']}'.contains('Reply from $retriedAccountId'),
        ),
        isTrue,
      );

      await sub.cancel();
      transport.close();
    },
  );

  test(
    'CodeBuddyTransport reports per-turn credits (ACP turnUsage & quota delta fallback), TurnStats persists credits, and AgyUsageMeter records codebuddy protocol',
    () async {
      final accounts = CodeBuddyAccountsStore(persist: false);
      accounts.upsertAccount(
        const CodeBuddyAccount(
          id: 'cb-cred-1',
          nickname: 'CreditsUser',
          accessToken: 'tok-c1',
          variant: CodeBuddyVariant.cn,
          quota: CodeBuddyQuotaSnapshot(total: 1000, remaining: 500, used: 500),
        ),
        activate: true,
      );

      final acp = _FakeAcpTransport();
      var promptNo = 0;
      acp.onWrite = (msg) {
        final id = msg['id'];
        final method = msg['method'];
        if (method == 'initialize') {
          acp.respond(id, {'protocolVersion': 1});
        } else if (method == 'session/new') {
          acp.respond(id, {'sessionId': 'cb-cred-s1'});
        } else if (method == 'session/prompt') {
          promptNo++;
          if (promptNo == 1) {
            // Turn 1: ACP usage_update supplies turnUsage credits & billing tokens.
            acp.notify('session/update', {
              'sessionId': 'cb-cred-s1',
              'update': {
                'sessionUpdate': 'agent_message_chunk',
                'content': {'type': 'text', 'text': 'Done with turn 1'},
              },
            });
            acp.notify('session/update', {
              'sessionId': 'cb-cred-s1',
              'update': {
                'sessionUpdate': 'usage_update',
                'used': 1200,
                'size': 200000,
                '_meta': {
                  'codebuddy.ai/turnUsage': {
                    'version': 1,
                    'scope': 'turn',
                    'kind': 'snapshot',
                    'total': {
                      'credits': 1.25,
                      'creditStatus': 'known',
                      'usage': {
                        'input_tokens': 1000,
                        'output_tokens': 250,
                        'cache_read_input_tokens': 300,
                        'cache_creation_input_tokens': 50,
                      },
                    },
                  },
                },
              },
            });
            acp.respond(id, {'stopReason': 'end_turn'});
          } else {
            // Turn 2: ACP omits credits -> fallback measures quota delta (500 -> 496.5 = 3.5).
            acp.notify('session/update', {
              'sessionId': 'cb-cred-s1',
              'update': {
                'sessionUpdate': 'agent_message_chunk',
                'content': {'type': 'text', 'text': 'Done with turn 2'},
              },
            });
            acp.respond(id, {'stopReason': 'end_turn'});
          }
        } else if (id != null) {
          acp.respond(id, const {});
        }
      };

      final recordedCalls = <UsageCall>[];
      final meter = AgyUsageMeter(
        record: (call, {trace}) => recordedCalls.add(call),
        session: () => 'sess-cb-usage',
        provider: 'codebuddy',
        providerName: 'CodeBuddy',
        protocol: 'codebuddy',
        defaultModel: 'codebuddy',
      );

      final events = <Map<String, Object?>>[];
      final transport = CodeBuddyTransport.forTest(
        const ClaudeLaunch(cwd: '/tmp/proj', model: 'glm-5.3-flash'),
        acp,
        accountsStore: accounts,
        quotaFetcher: (account, {proxy}) async => (
          account: account,
          quota: const CodeBuddyQuotaSnapshot(
            total: 1000,
            remaining: 496.5,
            used: 503.5,
          ),
        ),
      );
      final sub = transport.messages.listen((m) {
        events.add(m);
        meter.receive(m);
      });
      await Future<void>.delayed(const Duration(milliseconds: 20));

      // Turn 1
      meter.requested();
      transport.write({
        'type': 'user',
        'uuid': 'u-cred-1',
        'message': {'role': 'user', 'content': 'Turn 1'},
      });
      await Future<void>.delayed(const Duration(milliseconds: 40));

      final res1 = events.firstWhere((e) => e['type'] == 'result');
      expect(res1['credits'], 1.25);
      final usage1 = (res1['usage'] as Map).cast<String, Object?>();
      expect(usage1['input_tokens'], 1000);
      expect(usage1['output_tokens'], 250);
      expect(recordedCalls, hasLength(1));
      expect(recordedCalls.first.protocol, 'codebuddy');
      expect(recordedCalls.first.model, 'glm-5.3-flash');
      expect(recordedCalls.first.input, 1000);
      expect(recordedCalls.first.output, 250);

      // Turn 2 (fallback quota delta: 500 - 496.5 = 3.5)
      events.clear();
      meter.requested();
      transport.write({
        'type': 'user',
        'uuid': 'u-cred-2',
        'message': {'role': 'user', 'content': 'Turn 2'},
      });
      await Future<void>.delayed(const Duration(milliseconds: 60));

      final res2 = events.firstWhere((e) => e['type'] == 'result');
      expect(res2['credits'], 3.5);
      // Even when turn 2 reports 0 tokens, streamed text still records into UsageLedger!
      expect(recordedCalls, hasLength(2));
      expect(recordedCalls[1].protocol, 'codebuddy');

      // TurnStats persistence round-trip preserves credits.
      final encoded = TurnStats.encode('t-1', (
        worked: const Duration(seconds: 4),
        usage: const TurnUsage(inputTokens: 1000, outputTokens: 250, credits: 3.5),
      ));
      final decoded = TurnStats.decode([encoded]);
      expect(decoded['t-1']?.usage?.credits, 3.5);

      await sub.cancel();
      transport.close();
    },
  );

  test(
    'CodeBuddyTransport auto-refreshes OAuth token on 401 auth error, respawns, and transparently retries',
    () async {
      final accounts = CodeBuddyAccountsStore(persist: false);
      accounts.upsertAccount(
        const CodeBuddyAccount(
          id: 'cb-auth-1',
          nickname: 'ExpiredTokenUser',
          accessToken: 'old-expired-token',
          refreshToken: 'rt-valid-1',
          variant: CodeBuddyVariant.cn,
        ),
        activate: true,
      );

      var promptAttempts = 0;
      var refreshCalls = 0;
      var sessionSeq = 0;

      _FakeAcpTransport makeFake(String tokenLabel) {
        final fake = _FakeAcpTransport();
        fake.onWrite = (msg) {
          final id = msg['id'];
          final method = msg['method'];
          if (method == 'initialize') {
            fake.respond(id, {'protocolVersion': 1});
          } else if (method == 'session/new') {
            fake.respond(id, {'sessionId': 'cb-auth-s-${++sessionSeq}'});
          } else if (method == 'session/prompt') {
            promptAttempts++;
            final params = (msg['params'] as Map).cast<String, Object?>();
            final sid = params['sessionId'] as String;
            if (promptAttempts == 1) {
              fake.respond(id, {
                'stopReason': 'error',
                'error': {'message': 'HTTP 401 Unauthorized: token expired'},
              });
              return;
            }
            fake.notify('session/update', {
              'sessionId': sid,
              'update': {
                'sessionUpdate': 'agent_message_chunk',
                'content': {'type': 'text', 'text': 'Recovered with $tokenLabel'},
              },
            });
            fake.respond(id, {'stopReason': 'end_turn'});
          } else if (id != null) {
            fake.respond(id, const {});
          }
        };
        return fake;
      }

      final events = <Map<String, Object?>>[];
      final transport = CodeBuddyTransport.forTest(
        const ClaudeLaunch(cwd: '/tmp/proj', model: 'glm-5.3-flash'),
        makeFake('old-expired-token'),
        accountsStore: accounts,
        initialAccountId: 'cb-auth-1',
        tokenRefresher: (account, {proxy}) async {
          refreshCalls++;
          return account.copyWith(
            accessToken: 'fresh-token-2',
            expiresAt: DateTime.now()
                .add(const Duration(hours: 2))
                .millisecondsSinceEpoch,
          );
        },
        spawnTransport: () async => makeFake(accounts.activeAccount!.accessToken),
      );
      final sub = transport.messages.listen(events.add);
      await Future<void>.delayed(const Duration(milliseconds: 20));

      transport.write({
        'type': 'user',
        'uuid': 'u-auth-1',
        'message': {'role': 'user', 'content': 'Hello after idle'},
      });
      await Future<void>.delayed(const Duration(milliseconds: 80));

      expect(refreshCalls, 1);
      expect(promptAttempts, 2);
      expect(accounts.activeAccount?.accessToken, 'fresh-token-2');
      final results = events.where((e) => e['type'] == 'result').toList();
      expect(results, hasLength(1));
      expect(results.single['is_error'], isFalse);
      expect(
        events.any(
          (e) =>
              e['type'] == 'assistant' &&
              '${e['message']}'.contains('Recovered with fresh-token-2'),
        ),
        isTrue,
      );

      await sub.cancel();
      transport.close();
    },
  );

  test(
    'CodeBuddyTransport parses codebuddy.ai/requestCredits and empty-currency cost.amount',
    () async {
      final acp = _FakeAcpTransport();
      var promptNo = 0;
      acp.onWrite = (msg) {
        final id = msg['id'];
        final method = msg['method'];
        if (method == 'initialize') {
          acp.respond(id, {'protocolVersion': 1});
        } else if (method == 'session/new') {
          acp.respond(id, {'sessionId': 'cb-rc-1'});
        } else if (method == 'session/prompt') {
          promptNo++;
          if (promptNo == 1) {
            // Exact CodeBuddy CLI AcpUsagePublisher format: cost.currency == "" + _meta['codebuddy.ai/requestCredits'].
            acp.notify('session/update', {
              'sessionId': 'cb-rc-1',
              'update': {
                'sessionUpdate': 'usage_update',
                'used': 28895,
                'size': 200000,
                'cost': {'amount': 0.11, 'currency': ''},
                '_meta': {
                  'codebuddy.ai/requestId': 'req-1',
                  'codebuddy.ai/requestCredits': {'req-1': 0.11},
                },
              },
            });
            acp.notify('session/update', {
              'sessionId': 'cb-rc-1',
              'update': {
                'sessionUpdate': 'usage_update',
                'used': 29500,
                'size': 200000,
                'cost': {'amount': 0.14, 'currency': ''},
                '_meta': {
                  'codebuddy.ai/requestId': 'req-1',
                  'codebuddy.ai/requestCredits': {'req-1': 0.25},
                },
              },
            });
            acp.respond(id, {'stopReason': 'end_turn'});
          } else {
            // Fallback when only empty-currency cost.amount arrives across 2 steps.
            acp.notify('session/update', {
              'sessionId': 'cb-rc-1',
              'update': {
                'sessionUpdate': 'usage_update',
                'used': 1000,
                'size': 200000,
                'cost': {'amount': 0.11, 'currency': ''},
              },
            });
            acp.notify('session/update', {
              'sessionId': 'cb-rc-1',
              'update': {
                'sessionUpdate': 'usage_update',
                'used': 1500,
                'size': 200000,
                'cost': {'amount': 0.22, 'currency': ''},
              },
            });
            acp.respond(id, {'stopReason': 'end_turn'});
          }
        } else if (id != null) {
          acp.respond(id, const {});
        }
      };

      final events = <Map<String, Object?>>[];
      final transport = CodeBuddyTransport.forTest(
        const ClaudeLaunch(cwd: '/tmp/proj', model: 'deepseek-v4.1-flash'),
        acp,
        accountsStore: CodeBuddyAccountsStore(persist: false),
      );
      final sub = transport.messages.listen(events.add);
      await Future<void>.delayed(const Duration(milliseconds: 20));

      transport.write({
        'type': 'user',
        'uuid': 'u-rc-1',
        'message': {'role': 'user', 'content': 'Turn 1'},
      });
      await Future<void>.delayed(const Duration(milliseconds: 40));
      expect(events.firstWhere((e) => e['type'] == 'result')['credits'], 0.25);

      events.clear();
      transport.write({
        'type': 'user',
        'uuid': 'u-rc-2',
        'message': {'role': 'user', 'content': 'Turn 2'},
      });
      await Future<void>.delayed(const Duration(milliseconds: 40));
      expect(events.firstWhere((e) => e['type'] == 'result')['credits'], 0.33);

      await sub.cancel();
      transport.close();
    },
  );

  test(
    'readCodeBuddyTurnUsageFromJsonl aggregates billing tokens, deduplicates messageId, and advances offset incrementally',
    () {
      final dir = Directory.systemTemp.createTempSync('cb-usage-test-');
      addTearDown(() => dir.deleteSync(recursive: true));
      final file = File('${dir.path}/sess.jsonl');

      final line1 = jsonEncode({
        'id': 'e1',
        'type': 'reasoning',
        'providerData': {
          'messageId': 'msg-1',
          'rawUsage': {
            'prompt_tokens': 25549,
            'completion_tokens': 34,
            'prompt_cache_hit_tokens': 512,
            'prompt_cache_miss_tokens': 25037,
            'prompt_cache_write_tokens': 0,
            'completion_thinking_tokens': 26,
            'credit': 0.91,
          },
          'usage': {
            'inputTokens': 25549,
            'outputTokens': 34,
            'inputTokensDetails': [
              {'cached_tokens': 512},
            ],
            'outputTokensDetails': [
              {'reasoning_tokens': 26},
            ],
          },
        },
      });
      // Duplicate messageId should not be double-counted.
      final line1Dup = jsonEncode({
        'id': 'e2',
        'type': 'message',
        'role': 'assistant',
        'providerData': {
          'messageId': 'msg-1',
          'rawUsage': {
            'prompt_tokens': 25549,
            'completion_tokens': 34,
            'prompt_cache_hit_tokens': 512,
            'prompt_cache_miss_tokens': 25037,
            'completion_thinking_tokens': 26,
            'credit': 0.91,
          },
        },
      });
      // Second call without prompt_cache_miss_tokens: falls back to prompt - cr - cw.
      final line2 = jsonEncode({
        'id': 'e3',
        'type': 'reasoning',
        'providerData': {
          'messageId': 'msg-2',
          'rawUsage': {
            'prompt_tokens': 10000,
            'completion_tokens': 120,
            'cache_read_input_tokens': 8000,
            'cache_creation_input_tokens': 500,
            'completion_tokens_details': {'reasoning_tokens': 40},
            'credit': 0.14,
          },
        },
      });

      file.writeAsStringSync('$line1\n$line1Dup\n$line2\n{"partial":');
      final seen = <String>{};
      final first = readCodeBuddyTurnUsageFromJsonl(
        file,
        fromOffset: 0,
        seenMessageIds: seen,
      );
      expect(first.usage, isNotNull);
      expect(first.usage!.input, 25037 + 1500);
      expect(first.usage!.output, 34 + 120);
      expect(first.usage!.cacheRead, 512 + 8000);
      expect(first.usage!.cacheWrite, 500);
      expect(first.usage!.reasoning, 26 + 40);
      expect(first.usage!.credits, 1.05);

      // Re-reading from nextOffset before the partial line finishes yields null.
      final mid = readCodeBuddyTurnUsageFromJsonl(
        file,
        fromOffset: first.nextOffset,
        seenMessageIds: seen,
      );
      expect(mid.usage, isNull);
      expect(mid.nextOffset, first.nextOffset);

      // Turn 2 appends a new complete record.
      final line3 = jsonEncode({
        'id': 'e4',
        'type': 'reasoning',
        'providerData': {
          'messageId': 'msg-3',
          'usage': {'inputTokens': 3000, 'outputTokens': 50},
        },
      });
      file.writeAsStringSync('true}\n$line3\n', mode: FileMode.append);
      final second = readCodeBuddyTurnUsageFromJsonl(
        file,
        fromOffset: mid.nextOffset,
        seenMessageIds: seen,
      );
      expect(second.usage, isNotNull);
      expect(second.usage!.input, 3000);
      expect(second.usage!.output, 50);
      expect(second.usage!.cacheRead, 0);
      expect(second.usage!.reasoning, 0);
      expect(second.usage!.credits, isNull);
    },
  );
}
