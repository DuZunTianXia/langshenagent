import 'dart:async';
import 'dart:io';

import 'package:bao_agent/bao_agent.dart' show AgentPaths, SessionStore, newUuid;
import 'package:bao_remote/acp.dart';
import 'package:flutter/foundation.dart' show visibleForTesting;

import '../claude_code/claude_code_transport.dart';
import '../claude_code/claude_environment.dart';
import 'codebuddy_accounts.dart';
import 'codebuddy_process_io.dart';
import 'codebuddy_quota.dart';

/// Starts `codebuddy --acp` and adapts it to [ClaudeCodeTransport] so
/// [ClaudeCodeKernel] can drive CodeBuddy identically to Antigravity (`agy`).
Future<ClaudeCodeTransport> startCodeBuddyTransport(ClaudeLaunch launch) async {
  final base = await ClaudeEnvironment.of();
  final executable = await findCodeBuddyExecutable(environment: base);
  if (executable == null) {
    throw const ClaudeUnavailable(
      'CodeBuddy CLI not found',
      detail: 'Install @tencent-ai/codebuddy-code and ensure `codebuddy` is on PATH.',
    );
  }
  final environment = {...base, ...ClaudeEnvironment.stateDirectory(base)};
  final id = launch.resume ?? newUuid();
  final file = AgentPaths.from(environment).sessionFile(launch.cwd, id);
  final store = launch.resume != null && File(file).existsSync()
      ? await SessionStore.resumeAsync(
          sessionId: id,
          cwd: launch.cwd,
          file: file,
          persist: launch.persist,
        )
      : SessionStore(
          sessionId: id,
          cwd: launch.cwd,
          file: launch.persist ? file : null,
        );

  final workingDirectory =
      Directory(launch.cwd).existsSync() ? launch.cwd : null;
  final cliArgs = buildCodeBuddyCliArgs(launch, isWindows: Platform.isWindows);
  Future<AcpTransport> spawn() async {
    final processEnv = await codeBuddyProcessEnvironment(
      executable: executable,
      base: base,
    );
    final process = await Process.start(
      executable,
      cliArgs,
      workingDirectory: workingDirectory,
      environment: processEnv,
      runInShell: Platform.isWindows,
    );
    return AcpProcessTransport(process);
  }
  final initial = await spawn();
  return CodeBuddyTransport._(
    launch,
    initial,
    store,
    spawnTransport: spawn,
  );
}

class CodeBuddyTransport implements ClaudeCodeTransport {
  /// CodeBuddy CLI's `AcpView.executePrompt` enforces a 500ms cancel barrier
  /// (`isCancelBarrierActive`) after `session/cancel`: any `session/prompt`
  /// arriving within 500ms of cancel is short-circuited with
  /// `stopReason: 'cancelled'`. Waiting slightly past 500ms before sending the
  /// next prompt on the same ACP session avoids hitting that barrier.
  static const Duration defaultCancelBarrier = Duration(milliseconds: 650);

  /// Maximum time to wait for `codebuddy --acp` to settle an interrupted turn
  /// before force-respawning the subprocess so the session cannot wedge.
  static const Duration defaultCancelGrace = Duration(seconds: 6);

  @visibleForTesting
  factory CodeBuddyTransport.forTest(
    ClaudeLaunch launch,
    AcpTransport rawTransport, {
    SessionStore? sessionStore,
    Duration cancelBarrier = Duration.zero,
    Duration cancelGrace = defaultCancelGrace,
    Future<AcpTransport> Function()? spawnTransport,
  }) => CodeBuddyTransport._(
    launch,
    rawTransport,
    sessionStore ??
        SessionStore(
          sessionId: launch.resume ?? newUuid(),
          cwd: launch.cwd,
        ),
    cancelBarrier: cancelBarrier,
    cancelGrace: cancelGrace,
    spawnTransport: spawnTransport,
  );

  CodeBuddyTransport._(
    this.launch,
    AcpTransport rawTransport,
    this._store, {
    this._cancelBarrier = defaultCancelBarrier,
    this._cancelGrace = defaultCancelGrace,
    this._spawnTransport,
  }) : _currentModel = launch.model,
       _mode = launch.permissionMode,
       _effort = launch.settings['effortLevel'] as String? {
    // Prevent unhandled async error if _boot() fails before any caller awaits _ready.
    _ready.future.ignore();
    _attachConnection(rawTransport);
    unawaited(_boot());
  }

  final ClaudeLaunch launch;
  final SessionStore _store;
  final Duration _cancelBarrier;
  final Duration _cancelGrace;
  final Future<AcpTransport> Function()? _spawnTransport;
  late AcpConnection _conn;
  int _connGen = 0;
  int _turnSeq = 0;
  bool _needsRespawn = false;
  bool _sentSystemPrompt = false;
  DateTime? _lastCancelAt;
  String? _lastCancelSessionId;
  Timer? _cancelGraceTimer;
  bool _turnEmittedAny = false;
  final StreamController<Map<String, Object?>> _messages =
      StreamController.broadcast();
  final Completer<void> _exited = Completer();
  final Completer<void> _ready = Completer();

  void _attachConnection(AcpTransport rawTransport) {
    final gen = ++_connGen;
    final conn = AcpConnection(
      rawTransport,
      onRequest: _onAcpRequest,
      onNotification: _onAcpNotification,
    );
    _conn = conn;
    unawaited(
      conn.exited.then((exit) {
        // Ignore exits from a connection that was intentionally replaced on rewind.
        if (gen != _connGen) return;
        if (!_messages.isClosed) {
          _messages.add(ClaudeExit.message(exit.code, exit.stderr));
          unawaited(_messages.close());
        }
        if (!_exited.isCompleted) _exited.complete();
      }),
    );
  }

  final List<Map<String, Object?>> _queue = [];
  bool _turning = false;
  bool _turnCancelled = false;
  String? _activeUuid;
  String? _acpSessionId;
  String? _syncedUuid;
  String? _currentModel;
  String? _mode;
  String? _effort;
  DateTime? _lastQuotaCheckAt;
  bool _closed = false;
  int _controlSeq = 0;
  int _msgSeq = 0;
  int _planSeq = 0;
  String? _openBlockId;
  String? _openBlockType; // 'thinking' or 'text'
  final StringBuffer _openBlockText = StringBuffer();
  int? _usedTokens;
  int? _contextSize;
  Map<String, Object?> _usageByCategory = const {};
  final Map<
    String,
    ({
      Completer<Map<String, Object?>> completer,
      String toolName,
      String toolCallId,
      String? allowOnce,
      String? allowAlways,
      String? deny,
    })
  >
  _pendingPerms = {};
  final Map<String, _CbToolState> _seenTools = {};
  final Set<String> _completedTools = {};
  List<Map<String, Object?>> _models = const [];
  List<Map<String, Object?>> _commands = const [];

  @override
  Stream<Map<String, Object?>> get messages => _messages.stream;

  @override
  Future<void> get exited => _exited.future;

  @override
  void close() {
    if (_closed) return;
    _closed = true;
    _cancelGraceTimer?.cancel();
    _cancelGraceTimer = null;
    _queue.clear();
    for (final p in _pendingPerms.values) {
      if (!p.completer.isCompleted) {
        p.completer.complete({
          'outcome': {'outcome': 'cancelled'},
        });
      }
    }
    _pendingPerms.clear();
    _conn.close();
  }

  /// Drops the current `codebuddy --acp` process so the next turn starts on a
  /// clean subprocess without emitting a synthetic process exit to the kernel.
  void _dropAndRespawn({bool clearSynced = false}) {
    if (clearSynced) {
      _syncedUuid = null;
      _usedTokens = null;
    }
    _acpSessionId = null;
    _sentSystemPrompt = false;
    _lastCancelAt = null;
    _lastCancelSessionId = null;
    if (_spawnTransport != null) {
      _needsRespawn = true;
      _connGen++;
      _conn.close();
    }
  }

  Future<String> _ensureAcpSession() async {
    if (_acpSessionId case final existing? when existing.isNotEmpty) {
      return existing;
    }
    if (_needsRespawn && _spawnTransport != null) {
      final fresh = await _spawnTransport();
      if (_closed) {
        fresh.close();
        throw const AcpError(-32000, 'CodeBuddy transport closed');
      }
      _attachConnection(fresh);
      await _conn.request('initialize', {
        'protocolVersion': 1,
        'clientCapabilities': const <String, Object?>{},
        'clientInfo': const {'name': 'langshenagent', 'version': '1.0.0'},
      });
      _needsRespawn = false;
    }
    // Always create a fresh ACP session and rely on SessionStore +
    // handoffReminder for cross-kernel / restart / rewind context transfer.
    final res = await _conn.request('session/new', {
      'cwd': launch.cwd,
      'mcpServers': const <Object?>[],
    });
    final sid = res['sessionId'] as String?;
    if (sid == null || sid.isEmpty) {
      throw const AcpError(-32000, 'CodeBuddy session/new returned no sessionId');
    }
    _acpSessionId = sid;

    if (res['models'] case final Map m when m['availableModels'] is List) {
      _models = [
        for (final item in m['availableModels'] as List)
          if (item is Map && item['modelId'] is String)
            {
              'value': item['modelId'],
              'displayName': item['name'] ?? item['modelId'],
              'description': item['description'] ?? '',
            },
      ];
    }
    if (_currentModel case final model? when model.isNotEmpty) {
      try {
        await _conn.request('session/set_model', {
          'sessionId': sid,
          'modelId': model,
        });
      } on AcpError {
        // Best-effort initial model selection.
      }
    }
    if (_mode case final mode? when mode.isNotEmpty) {
      try {
        await _conn.request('session/set_config_option', {
          'sessionId': sid,
          'configId': 'mode',
          'value': mode,
        });
      } on AcpError {
        // Best-effort initial mode selection.
      }
    }
    if (_effort case final effort? when effort.isNotEmpty) {
      try {
        await _conn.request('session/set_config_option', {
          'sessionId': sid,
          'configId': 'thought_level',
          'value': effort,
        });
      } on AcpError {
        // Best-effort initial effort selection.
      }
    }
    return sid;
  }

  Future<void> _boot() async {
    try {
      await _conn.request('initialize', {
        'protocolVersion': 1,
        'clientCapabilities': const <String, Object?>{},
        'clientInfo': const {'name': 'langshenagent', 'version': '1.0.0'},
      });
      await _ensureAcpSession();

      if (!_ready.isCompleted) _ready.complete();
      _emit({
        'type': 'system',
        'subtype': 'init',
        'session_id': _store.sessionId,
        'model': _currentModel ?? '',
        'permissionMode': _mode ?? 'default',
        'capabilities': const ['interrupt_send_now_v1'],
        'tools': const <String>[],
        'slash_commands': [
          for (final c in _commands) c['name'],
        ],
      });
    } on Object catch (error) {
      if (!_ready.isCompleted) _ready.completeError(error);
      close();
    }
  }

  @override
  void write(Map<String, Object?> message) {
    if (_closed) return;
    final type = message['type'] as String?;
    switch (type) {
      case 'control_request':
        unawaited(_handleControlRequest(message));
      case 'control_response':
        _handleControlResponse(message);
      case 'user':
        _enqueueUserMessage(message);
    }
  }

  void _enqueueUserMessage(Map<String, Object?> message) {
    final priority = message['priority'];
    if (priority == 'now' && _turning) {
      _queue.insert(0, message);
      _interruptActiveTurn();
      return;
    }
    _queue.add(message);
    _next();
  }

  void _next() {
    if (_turning || _queue.isEmpty || _closed) return;
    final next = _queue.removeAt(0);
    _turning = true;
    _turnCancelled = false;
    _turnEmittedAny = false;
    _turnSeq++;
    _activeUuid = next['uuid'] as String?;
    unawaited(
      _handleUserMessage(next).whenComplete(() {
        _cancelGraceTimer?.cancel();
        _cancelGraceTimer = null;
        _turning = false;
        _turnCancelled = false;
        _activeUuid = null;
        _next();
      }),
    );
  }

  void _interruptActiveTurn() {
    if (!_turning || _turnCancelled) return;
    _turnCancelled = true;
    final turnSeq = _turnSeq;
    for (final MapEntry(key: reqId, value: p) in _pendingPerms.entries) {
      if (!p.completer.isCompleted) {
        p.completer.complete({
          'outcome': {'outcome': 'cancelled'},
        });
      }
      _emit({'type': 'control_cancel_request', 'request_id': reqId});
    }
    _pendingPerms.clear();
    final sid = _acpSessionId;
    if (sid != null) {
      _lastCancelAt = DateTime.now();
      _lastCancelSessionId = sid;
      _conn.notify('session/cancel', {'sessionId': sid});
    }
    _cancelGraceTimer?.cancel();
    if (_cancelGrace > Duration.zero && _spawnTransport != null) {
      _cancelGraceTimer = Timer(_cancelGrace, () {
        if (!_closed && _turning && _turnCancelled && _turnSeq == turnSeq) {
          _dropAndRespawn(clearSynced: true);
        }
      });
    }
  }

  Future<void> _handleControlRequest(Map<String, Object?> message) async {
    final requestId = message['request_id'] as String?;
    final request = (message['request'] as Map?)?.cast<String, Object?>() ?? const {};
    final subtype = request['subtype'] as String?;

    // Queue management and interrupts must run synchronously before any
    // `await _ready.future` yield, otherwise a queued turn can start in the
    // microtask gap and get hit by an interrupt meant for the previous turn.
    if (subtype == 'cancel_async_message') {
      final uuid = request['message_uuid'];
      final index = _queue.indexWhere((m) => m['uuid'] == uuid);
      if (index >= 0) {
        _queue.removeAt(index);
        _emit({
          'type': 'command_lifecycle',
          'command_uuid': uuid,
          'state': 'cancelled',
        });
      }
      if (requestId != null) {
        _emitControlResponse(requestId, response: {'cancelled': index >= 0});
      }
      return;
    }
    if (subtype == 'interrupt') {
      if (request['send_now'] == true) {
        final uuid = request['message_uuid'];
        if (uuid != null && _activeUuid == uuid) {
          if (requestId != null) _emitControlResponse(requestId);
          return;
        }
        final idx = _queue.indexWhere((m) => m['uuid'] == uuid);
        if (idx > 0) {
          final msg = _queue.removeAt(idx);
          _queue.insert(0, msg);
        }
      }
      _interruptActiveTurn();
      if (requestId != null) _emitControlResponse(requestId);
      return;
    }

    try {
      await _ready.future;
    } on Object catch (error) {
      if (requestId != null) {
        _emitControlResponse(requestId, error: error.toString());
      }
      return;
    }

    final sid = _acpSessionId;
    switch (subtype) {
      case 'initialize':
        if (requestId != null) {
          _emitControlResponse(requestId, response: {
            'commands': _commands,
            'models': _models,
            'current_permission_mode': _mode ?? 'default',
            'account': const <String, Object?>{},
          });
        }
      case 'set_model':
        final model = request['model'] as String?;
        if (model != null && model.isNotEmpty && model != 'default') {
          _currentModel = model;
          if (sid != null) {
            try {
              await _conn.request('session/set_model', {
                'sessionId': sid,
                'modelId': model,
              });
            } on AcpError {
              // Keep going.
            }
          }
        }
        if (requestId != null) _emitControlResponse(requestId);
      case 'set_permission_mode':
        final mode = request['mode'] as String?;
        if (mode != null && mode.isNotEmpty) {
          _mode = mode;
          if (sid != null) {
            try {
              await _conn.request('session/set_config_option', {
                'sessionId': sid,
                'configId': 'mode',
                'value': mode,
              });
            } on AcpError {
              // Keep going.
            }
          }
        }
        if (requestId != null) {
          _emitControlResponse(requestId, response: {'mode': _mode ?? 'default'});
        }
      case 'get_settings':
        if (requestId != null) {
          _emitControlResponse(requestId, response: {
            'applied': {'model': _currentModel, 'effort': _effort},
          });
        }
      case 'get_context_usage':
        if (requestId != null) {
          _emitControlResponse(requestId, response: _contextUsage());
        }
      case 'rename_session':
        final title = '${request['title'] ?? ''}'.trim();
        if (title.isEmpty) {
          if (requestId != null) {
            _emitControlResponse(requestId, error: 'A title is required');
          }
          return;
        }
        _store.note({'type': 'custom-title', 'customTitle': title});
        if (requestId != null) _emitControlResponse(requestId);
        _emit({
          'type': 'system',
          'subtype': 'session_title_changed',
          'title': title,
        });
      case 'rewind_conversation':
        final response = await _rewind(request);
        if (requestId != null) {
          _emitControlResponse(requestId, response: response);
        }
      case 'mcp_status':
        if (requestId != null) {
          _emitControlResponse(requestId, response: {'mcpServers': const []});
        }
      case 'apply_flag_settings':
        final settings = (request['settings'] as Map?)?.cast<String, Object?>();
        final effort = settings?['effortLevel'] as String?;
        if (effort != null && effort.isNotEmpty) {
          _effort = effort;
          if (sid != null) {
            try {
              await _conn.request('session/set_config_option', {
                'sessionId': sid,
                'configId': 'thought_level',
                'value': effort,
              });
            } on AcpError {
              // Keep going.
            }
          }
        }
        if (requestId != null) _emitControlResponse(requestId);
      default:
        if (requestId != null) _emitControlResponse(requestId);
    }
  }

  Future<Map<String, Object?>> _rewind(Map<String, Object?> request) async {
    final target = request['target_message_uuid'] as String?;
    if (target == null) return {'rewound': false, 'error': 'No message given'};
    if (_turning) {
      if (request['interrupt_if_running'] != true) {
        return {'rewound': false, 'error': 'A turn is running'};
      }
      _queue.clear();
      _interruptActiveTurn();
      while (_turning && !_closed) {
        await Future<void>.delayed(const Duration(milliseconds: 20));
      }
    }
    if (!_store.rewindTo(target)) {
      return {'rewound': false, 'error': 'Message not found: $target'};
    }
    if (_syncedUuid != null &&
        !_store.chain.any((e) => e['uuid'] == _syncedUuid)) {
      // CodeBuddy CLI's AcpView binds stdio-main to its first session; calling
      // session/new on the same process cross-wires prompts into the old
      // session. Respawn a clean `codebuddy --acp` process on the next turn.
      _dropAndRespawn(clearSynced: true);
    }
    return {'rewound': true};
  }

  void _handleControlResponse(Map<String, Object?> message) {
    final response = (message['response'] as Map?)?.cast<String, Object?>() ?? const {};
    final requestId = response['request_id'] as String?;
    if (requestId == null) return;
    final pending = _pendingPerms.remove(requestId);
    if (pending == null) return;

    final inner = (response['response'] as Map?)?.cast<String, Object?>() ?? const {};
    final behavior = inner['behavior'] as String?;
    final always =
        inner['updatedPermissions'] is List &&
        (inner['updatedPermissions'] as List).isNotEmpty;

    // CodeBuddy CLI's AskUserQuestion requires answers to be forwarded via
    // `_codebuddy.ai/resolveInterruption` so `askService.doneAsk(...)` resolves
    // with the user's selections (or skips cleanly on deny).
    if (pending.toolName == 'AskUserQuestion') {
      final sid = _acpSessionId;
      final rawAnswers = (inner['updatedInput'] as Map?)?['answers'];
      final answers = rawAnswers is Map
          ? rawAnswers.cast<String, Object?>()
          : null;
      if (sid != null && pending.toolCallId.isNotEmpty) {
        unawaited(
          _conn
              .request('_codebuddy.ai/resolveInterruption', {
                'sessionId': sid,
                'toolCallId': pending.toolCallId,
                'decision': behavior == 'allow' ? 'allow' : 'deny',
                if (behavior == 'allow' && answers != null) 'answers': answers,
              })
              .catchError((Object _) => <String, Object?>{}),
        );
      }
    }

    final optionId = behavior == 'allow'
        ? (always
              ? (pending.allowAlways ?? pending.allowOnce)
              : (pending.allowOnce ?? pending.allowAlways))
        : pending.deny;
    if (optionId != null) {
      pending.completer.complete({
        'outcome': {'outcome': 'selected', 'optionId': optionId},
      });
    } else {
      pending.completer.complete({
        'outcome': {'outcome': 'cancelled'},
      });
    }
  }

  Future<void> _handleUserMessage(Map<String, Object?> message) async {
    final stopwatch = Stopwatch()..start();
    final uuid = message['uuid'] as String? ?? newUuid();
    final msg = (message['message'] as Map?)?.cast<String, Object?>() ?? const {};
    final content = msg['content'];

    final before = List<Map<String, Object?>>.of(_store.chain);
    final sessionFile = switch (_store.file) {
      final path? when File(path).existsSync() => path,
      _ => null,
    };
    final handoff = handoffReminder(
      before,
      syncedUuid: _syncedUuid,
      sessionFile: sessionFile,
    );
    final userEntry = _store.append({
      'type': 'user',
      'message': {'role': 'user', 'content': content ?? ''},
      'uuid': uuid,
    });
    _emit({
      'type': 'user',
      'message': userEntry['message'],
      'parent_tool_use_id': null,
      'uuid': uuid,
      'isReplay': true,
      'timestamp': userEntry['timestamp'],
    });
    _emit({
      'type': 'command_lifecycle',
      'command_uuid': uuid,
      'state': 'started',
    });

    final String sid;
    try {
      await _ready.future;
      sid = await _ensureAcpSession();
    } on Object catch (error) {
      _emit({
        'type': 'result',
        'subtype': 'error_during_execution',
        'is_error': true,
        'duration_ms': stopwatch.elapsedMilliseconds,
        'result': error.toString(),
        'errors': [error.toString()],
      });
      return;
    }
    if (_cancelBarrier > Duration.zero &&
        _lastCancelAt != null &&
        _lastCancelSessionId == sid) {
      final cancelAt = _lastCancelAt!;
      final remaining = _cancelBarrier - DateTime.now().difference(cancelAt);
      if (remaining > Duration.zero) {
        await Future<void>.delayed(remaining);
      }
      if (_lastCancelAt == cancelAt) {
        _lastCancelAt = null;
        _lastCancelSessionId = null;
      }
    }
    if (_turnCancelled || _closed) {
      _emit({
        'type': 'result',
        'subtype': 'error_during_execution',
        'is_error': false,
        'duration_ms': stopwatch.elapsedMilliseconds,
        'session_id': _store.sessionId,
        'stop_reason': 'cancelled',
      });
      return;
    }

    final prompt = <Map<String, Object?>>[
      if (Platform.isWindows &&
          !_sentSystemPrompt &&
          launch.systemPrompt.isNotEmpty)
        {
          'type': 'text',
          'text': '<system-reminder>\n${launch.systemPrompt}\n</system-reminder>',
        },
      if (handoff != null) {'type': 'text', 'text': handoff},
    ];
    if (Platform.isWindows && launch.systemPrompt.isNotEmpty) {
      _sentSystemPrompt = true;
    }
    if (content is String) {
      prompt.add({'type': 'text', 'text': content});
    } else if (content is List) {
      for (final block in content) {
        if (block is! Map) continue;
        final bType = block['type'];
        if (bType == 'text' && block['text'] is String) {
          prompt.add({'type': 'text', 'text': block['text']});
        } else if (bType == 'image' && block['source'] is Map) {
          final src = block['source'] as Map;
          if (src['data'] is String && src['media_type'] is String) {
            prompt.add({
              'type': 'image',
              'data': src['data'],
              'mimeType': src['media_type'],
            });
          }
        }
      }
    }
    if (prompt.isEmpty) prompt.add({'type': 'text', 'text': ''});

    _openBlockType = null;
    _openBlockId = null;
    _openBlockText.clear();
    _seenTools.clear();
    _completedTools.clear();

    final isCompact =
        content is String &&
        (content.trim() == '/compact' || content.trim().startsWith('/compact '));
    if (isCompact) {
      _emit({'type': 'system', 'subtype': 'status', 'status': 'compacting'});
    }

    try {
      var res = await _conn.request('session/prompt', {
        'sessionId': sid,
        'prompt': prompt,
      });
      var stopReason = res['stopReason'] as String?;
      // Fallback: if CodeBuddy CLI's 500ms cancel barrier still short-circuited
      // this prompt (e.g. under heavy CPU lag where session/cancel arrived late),
      // retry once after waiting past the barrier.
      if (stopReason == 'cancelled' &&
          !_turnCancelled &&
          !_closed &&
          !_turnEmittedAny &&
          _cancelBarrier > Duration.zero) {
        await Future<void>.delayed(_cancelBarrier);
        if (!_turnCancelled && !_closed) {
          res = await _conn.request('session/prompt', {
            'sessionId': sid,
            'prompt': prompt,
          });
          stopReason = res['stopReason'] as String?;
        }
      }
      _closeOpenBlock();
      final cancelled = _turnCancelled || stopReason == 'cancelled';
      _settleUnfinishedTools(interrupted: cancelled);
      _syncedUuid = _store.leaf;
      if (!cancelled && stopReason == 'refusal' && !_turnEmittedAny) {
        const refusalMsg = '模型拒绝回复（触发内容安全过滤 / refusal）';
        _emit({
          'type': 'result',
          'subtype': 'error_during_execution',
          'is_error': true,
          'duration_ms': stopwatch.elapsedMilliseconds,
          'session_id': _store.sessionId,
          'stop_reason': 'refusal',
          'result': refusalMsg,
          'errors': const [refusalMsg],
        });
      } else {
        _emit({
          'type': 'result',
          'subtype': cancelled ? 'error_during_execution' : 'success',
          'is_error': false,
          'duration_ms': stopwatch.elapsedMilliseconds,
          'session_id': _store.sessionId,
          'stop_reason': cancelled ? 'cancelled' : (stopReason ?? 'end_turn'),
          'usage': {
            'input_tokens': _usedTokens ?? 0,
            'output_tokens': 0,
            'cache_read_input_tokens': 0,
            'cache_creation_input_tokens': 0,
          },
          if (_currentModel != null || _contextSize != null)
            'modelUsage': {
              (_currentModel ?? 'codebuddy'): {
                if (_contextSize != null && _contextSize! > 0)
                  'contextWindow': _contextSize,
              },
            },
        });
      }
      _maybeCheckQuotaAfterTurn();
    } on AcpError catch (error) {
      _closeOpenBlock();
      _settleUnfinishedTools(interrupted: _turnCancelled);
      if (_turnCancelled) {
        _emit({
          'type': 'result',
          'subtype': 'error_during_execution',
          'is_error': false,
          'duration_ms': stopwatch.elapsedMilliseconds,
          'session_id': _store.sessionId,
          'stop_reason': 'cancelled',
        });
      } else if (!error.closed) {
        final rotated = _maybeRotateOnError(error.message);
        if (rotated != null) {
          // Respawn on the next turn so the new account's credentials take effect.
          _dropAndRespawn(clearSynced: true);
        }
        final errText = rotated == null
            ? error.message
            : '${error.message}\n（当前账号额度已用尽，已自动轮换至「${rotated.displayName}」，请重新发送消息）';
        _emit({
          'type': 'result',
          'subtype': 'error_during_execution',
          'is_error': true,
          'duration_ms': stopwatch.elapsedMilliseconds,
          'result': errText,
          'errors': [errText],
        });
      }
    } finally {
      if (isCompact) {
        _emit({'type': 'system', 'subtype': 'status', 'status': null});
      }
    }
  }

  void _maybeCheckQuotaAfterTurn() {
    final store = CodeBuddyAccountsStore.instance;
    if (!store.autoRotateOnQuotaExhausted) return;
    final active = store.activeAccount;
    if (active == null) return;
    final now = DateTime.now();
    if (_lastQuotaCheckAt != null &&
        now.difference(_lastQuotaCheckAt!) < const Duration(seconds: 60)) {
      return;
    }
    _lastQuotaCheckAt = now;
    unawaited(
      fetchCodeBuddyQuota(
        active,
        proxy: store.effectiveProxyFor(active),
      ).then((res) {
        if (res.account.accessToken != active.accessToken) {
          store.upsertAccount(res.account);
        }
        store.updateQuota(active.id, res.quota);
      }).catchError((Object _) {}),
    );
  }

  CodeBuddyAccount? _maybeRotateOnError(String message) {
    final store = CodeBuddyAccountsStore.instance;
    if (!store.autoRotateOnQuotaExhausted) return null;
    if (!_isQuotaExhaustedError(message)) return null;
    final active = store.activeAccount;
    if (active == null) return null;
    final prev = active.quota;
    final exhaustedSnapshot = CodeBuddyQuotaSnapshot(
      total: prev?.total ?? 1,
      remaining: 0,
      used: prev?.total ?? 1,
      packages: prev?.packages ?? const [],
      updatedAt: DateTime.now(),
    );
    store.updateQuota(active.id, exhaustedSnapshot);
    final nowActive = store.activeAccount;
    if (nowActive != null && nowActive.id != active.id) {
      return nowActive;
    }
    return store.rotateToNextAvailableAccount(exhaustedAccountId: active.id);
  }

  static bool _isQuotaExhaustedError(String message) {
    final lower = message.toLowerCase();
    return const [
      'quota',
      'credit',
      'insufficient',
      'exhausted',
      'rate limit',
      '429',
      '402',
      '额度',
      '积分',
      '余额不足',
      '用量已满',
      '已用尽',
      '已耗尽',
    ].any(lower.contains);
  }

  Future<Object?> _onAcpRequest(
    String method,
    Map<String, Object?> params,
  ) async {
    if (method != 'session/request_permission') {
      throw AcpError(-32601, 'Method not supported: $method');
    }
    if (_closed || _turnCancelled) {
      return const {
        'outcome': {'outcome': 'cancelled'},
      };
    }
    final requestId = 'cb-ctrl-${++_controlSeq}';
    final toolCall = (params['toolCall'] as Map?)?.cast<String, Object?>() ?? const {};
    final toolCallId = (toolCall['toolCallId'] as String?) ?? '';
    final kind = toolCall['kind'] as String?;
    final title = (toolCall['title'] as String?) ?? 'Tool';
    final meta = (toolCall['_meta'] as Map?)?.cast<String, Object?>();
    final nativeName = meta?['codebuddy.ai/toolName'] as String?;
    final toolName = _claudeToolName(kind, title, nativeName: nativeName);
    final planText =
        (meta?['codebuddy.ai/plan'] as String?) ??
        (meta?['codebuddy.ai/planContent'] as String?);
    final planFilePath = meta?['codebuddy.ai/planFilePath'] as String?;
    final rawInput = <String, Object?>{
      if (toolCall['rawInput'] case final Map m) ...m.cast<String, Object?>(),
      if (toolCall['locations'] case [{'path': final String path}, ...])
        'file_path': path,
      if (toolName == 'ExitPlanMode' &&
          planText != null &&
          planText.isNotEmpty)
        'plan': planText,
      if (toolName == 'ExitPlanMode' &&
          planFilePath != null &&
          planFilePath.isNotEmpty)
        'planFilePath': planFilePath,
    };

    String? allowOnce;
    String? allowAlways;
    String? deny;
    if (params['options'] case final List opts) {
      for (final o in opts) {
        if (o is! Map) continue;
        final id = o['optionId'] as String?;
        switch (o['kind']) {
          case 'allow_once':
            allowOnce ??= id;
          case 'allow_always':
            allowAlways ??= id;
          case 'reject_once':
          case 'reject_always':
            deny ??= id;
        }
      }
    }

    // Never auto-approve interactive user flows (`AskUserQuestion`,
    // `ExitPlanMode`) even in full-access modes: ClaudeCodeKernel handles
    // presenting the Plan card / Question card (or denying for bots).
    final interactiveTool =
        toolName == 'AskUserQuestion' || toolName == 'ExitPlanMode';
    final isEditTool =
        kind == 'edit' || toolName == 'Edit' || toolName == 'Write';
    final autoApprove =
        !interactiveTool &&
        (launch.approvesAll ||
            _mode == 'bypassPermissions' ||
            _mode == 'fullAccess' ||
            (_mode == 'acceptEdits' && isEditTool));
    if (autoApprove) {
      final chosen = allowAlways ?? allowOnce;
      if (chosen != null) {
        return {
          'outcome': {'outcome': 'selected', 'optionId': chosen},
        };
      }
    }
    if (!interactiveTool && _mode == 'dontAsk') {
      if (deny != null) {
        return {
          'outcome': {'outcome': 'selected', 'optionId': deny},
        };
      }
      return const {
        'outcome': {'outcome': 'cancelled'},
      };
    }

    final completer = Completer<Map<String, Object?>>();
    _pendingPerms[requestId] = (
      completer: completer,
      toolName: toolName,
      toolCallId: toolCallId,
      allowOnce: allowOnce,
      allowAlways: allowAlways,
      deny: deny,
    );

    _emit({
      'type': 'control_request',
      'request_id': requestId,
      'request': {
        'subtype': 'can_use_tool',
        'tool_name': toolName,
        'input': rawInput,
        'tool_use_id': toolCallId.isNotEmpty ? toolCallId : requestId,
        if (!interactiveTool && allowAlways != null)
          'permission_suggestions': [
            {
              'type': 'addRules',
              'rules': [
                {'toolName': toolName},
              ],
              'behavior': 'allow',
              'destination': 'session',
            },
          ],
      },
    });
    return completer.future;
  }

  void _onAcpNotification(String method, Map<String, Object?> params) {
    if (_closed || method != 'session/update') return;
    final update = (params['update'] as Map?)?.cast<String, Object?>() ?? const {};
    if (update['sessionUpdate'] == 'available_commands_update') {
      if (update['availableCommands'] case final List list) {
        _commands = [
          for (final c in list)
            if (c is Map && c['name'] is String)
              {
                'name': c['name'],
                'description': c['description'] ?? '',
                'argumentHint': (c['input'] as Map?)?['hint'] ?? '',
              },
        ];
        _emit({
          'type': 'system',
          'subtype': 'commands_changed',
          'commands': _commands,
        });
      }
      return;
    }
    if (_acpSessionId != null &&
        params['sessionId'] != null &&
        params['sessionId'] != _acpSessionId) {
      return;
    }
    switch (update['sessionUpdate']) {
      case 'agent_thought_chunk':
        final text = (update['content'] as Map?)?['text'] as String?;
        if (text != null && text.isNotEmpty) _emitDelta('thinking', text);
      case 'agent_message_chunk':
        final text = (update['content'] as Map?)?['text'] as String?;
        if (text != null && text.isNotEmpty) _emitDelta('text', text);
      case 'tool_call':
      case 'tool_call_update':
        _onToolCall(update);
      case 'plan':
        _onPlanUpdate(update);
      case 'current_mode_update':
        final modeId = (update['currentModeId'] ?? update['modeId']) as String?;
        if (modeId != null && modeId.isNotEmpty) {
          _mode = modeId;
        }
      case 'model_update':
        final modelId = (update['modelId'] ?? update['currentModelId']) as String?;
        if (modelId != null && modelId.isNotEmpty) {
          _currentModel = modelId;
        }
      case 'config_option_update':
        final configId = update['configId'] as String?;
        final value = update['value'] as String?;
        if (configId == 'mode' && value != null && value.isNotEmpty) {
          _mode = value;
        } else if (configId == 'thought_level' && value != null && value.isNotEmpty) {
          _effort = value;
        }
      case 'session_info_update':
        if (update['title'] case final String rawTitle) {
          final title = rawTitle.trim();
          if (title.isNotEmpty && _store.title == null) {
            _store.note({'type': 'ai-title', 'aiTitle': title});
            _emit({
              'type': 'system',
              'subtype': 'session_title_changed',
              'title': title,
            });
          }
        }
      case 'usage_update':
        _onUsageUpdate(update);
    }
  }

  void _onPlanUpdate(Map<String, Object?> update) {
    final entries = update['entries'];
    if (entries is! List || entries.isEmpty) return;
    _turnEmittedAny = true;
    _closeOpenBlock();
    final todos = <Map<String, Object?>>[
      for (final item in entries)
        if (item is Map)
          {
            'content': '${item['content'] ?? ''}',
            'status': switch (item['status']) {
              'in_progress' => 'in_progress',
              'completed' => 'completed',
              _ => 'pending',
            },
            'activeForm': '${item['content'] ?? ''}',
          },
    ];
    if (todos.isEmpty) return;
    final callId = 'cb_plan_${++_planSeq}';
    final toolMessage = {
      'id': 'msg_cb_${++_msgSeq}',
      'role': 'assistant',
      'model': _currentModel ?? '',
      'content': [
        {
          'type': 'tool_use',
          'id': callId,
          'name': 'TodoWrite',
          'input': {'todos': todos},
        },
      ],
    };
    final entry = _store.append({'type': 'assistant', 'message': toolMessage});
    _emit({
      'type': 'assistant',
      'message': entry['message'],
      'parent_tool_use_id': null,
      'uuid': entry['uuid'],
    });
    final resultMessage = {
      'role': 'user',
      'content': [
        {
          'type': 'tool_result',
          'tool_use_id': callId,
          'content': 'Todos have been modified successfully.',
          'is_error': false,
        },
      ],
    };
    final resultEntry = _store.append({
      'type': 'user',
      'message': resultMessage,
      'toolUseResult': {'newTodos': todos},
    });
    _emit({
      'type': 'user',
      'message': resultEntry['message'],
      'parent_tool_use_id': null,
      'uuid': resultEntry['uuid'],
      'tool_use_result': {'newTodos': todos},
    });
  }

  void _onUsageUpdate(Map<String, Object?> update) {
    final beforeUsed = _usedTokens;
    final beforeSize = _contextSize;
    if (update['used'] case final num used) {
      _usedTokens = used.toInt();
    }
    if (update['size'] case final num size when size > 0) {
      _contextSize = size.toInt();
    }
    final meta = update['_meta'];
    if (meta is Map && meta['codebuddy.ai/usageByCategory'] is Map) {
      _usageByCategory =
          (meta['codebuddy.ai/usageByCategory'] as Map).cast<String, Object?>();
    }
    if (_usedTokens != beforeUsed || _contextSize != beforeSize) {
      _emit({
        'type': 'system',
        'subtype': 'context_usage',
        'usage': _contextUsage(),
      });
    }
  }

  Map<String, Object?> _contextUsage() {
    final used = _usedTokens ?? 0;
    final size = _contextSize ?? 1000000;
    int cat(String key) => (_usageByCategory[key] as num?)?.toInt() ?? 0;
    final sysTokens = cat('systemPrompt');
    final toolsTokens = cat('tools');
    final mcpTokens = cat('mcp');
    final skillsTokens = cat('skills');
    final convTokens = cat('conversation');
    return {
      'totalTokens': used,
      'maxTokens': size,
      'rawMaxTokens': size,
      'percentage': size == 0 ? 0 : (used * 100 / size).round(),
      if (sysTokens > 0)
        'systemPromptSections': [
          {'name': 'System Prompt', 'tokens': sysTokens, 'isLoaded': true},
        ],
      if (toolsTokens > 0)
        'systemTools': [
          {'name': 'Built-in Tools', 'tokens': toolsTokens, 'isLoaded': true},
        ],
      if (mcpTokens > 0)
        'mcpTools': [
          {'name': 'MCP Tools', 'tokens': mcpTokens, 'isLoaded': true},
        ],
      if (skillsTokens > 0)
        'skills': {
          'skillFrontmatter': [
            {'name': 'Skills', 'tokens': skillsTokens, 'source': 'user'},
          ],
        },
      if (convTokens > 0)
        'messageBreakdown': {
          'userMessageTokens': convTokens,
          'assistantMessageTokens': 0,
          'toolCallTokens': 0,
          'toolResultTokens': 0,
        },
      'isAutoCompactEnabled': false,
    };
  }

  void _emitDelta(String kind, String text) {
    _turnEmittedAny = true;
    if (_openBlockType != kind) {
      _closeOpenBlock();
      final msgId = 'msg_cb_${++_msgSeq}';
      _openBlockType = kind;
      _openBlockId = msgId;
      _openBlockText.clear();
      _emit({
        'type': 'stream_event',
        'event': {
          'type': 'message_start',
          'message': {
            'id': msgId,
            'role': 'assistant',
            'model': _currentModel ?? '',
          },
        },
        'parent_tool_use_id': null,
      });
      _emit({
        'type': 'stream_event',
        'event': {
          'type': 'content_block_start',
          'index': 0,
          'content_block': kind == 'thinking'
              ? const {'type': 'thinking', 'thinking': ''}
              : const {'type': 'text', 'text': ''},
        },
        'parent_tool_use_id': null,
      });
    }
    _openBlockText.write(text);
    _emit({
      'type': 'stream_event',
      'event': {
        'type': 'content_block_delta',
        'index': 0,
        'delta': kind == 'thinking'
            ? {'type': 'thinking_delta', 'thinking': text, 'timed': true}
            : {'type': 'text_delta', 'text': text},
      },
      'parent_tool_use_id': null,
    });
  }

  void _closeOpenBlock() {
    final kind = _openBlockType;
    final msgId = _openBlockId;
    if (kind == null || msgId == null) return;
    final text = _openBlockText.toString();
    _openBlockType = null;
    _openBlockId = null;
    _openBlockText.clear();
    _emit({
      'type': 'stream_event',
      'event': const {'type': 'content_block_stop', 'index': 0},
      'parent_tool_use_id': null,
    });
    _emit({
      'type': 'stream_event',
      'event': const {'type': 'message_stop'},
      'parent_tool_use_id': null,
    });
    final assistantMessage = {
      'id': msgId,
      'role': 'assistant',
      'model': _currentModel ?? '',
      'content': [
        if (kind == 'thinking')
          {'type': 'thinking', 'thinking': text, 'signature': ''}
        else
          {'type': 'text', 'text': text},
      ],
    };
    final entry = _store.append({
      'type': 'assistant',
      'message': assistantMessage,
    });
    _emit({
      'type': 'assistant',
      'message': entry['message'],
      'parent_tool_use_id': null,
      'uuid': entry['uuid'],
    });
  }

  void _settleUnfinishedTools({required bool interrupted}) {
    for (final entry in _seenTools.entries) {
      final callId = entry.key;
      final state = entry.value;
      if (!_completedTools.add(callId)) continue;
      _persistToolUseIfNeeded(state);
      final resultMessage = {
        'role': 'user',
        'content': [
          {
            'type': 'tool_result',
            'tool_use_id': callId,
            'content': interrupted
                ? '[Interrupted by user]'
                : 'Tool call did not complete.',
            'is_error': true,
          },
        ],
      };
      final stored = _store.append({
        'type': 'user',
        'message': resultMessage,
      });
      _emit({
        'type': 'user',
        'message': stored['message'],
        'uuid': stored['uuid'],
      });
    }
  }

  void _persistToolUseIfNeeded(_CbToolState state) {
    if (state.persisted) return;
    state.persisted = true;
    final toolMessage = {
      'id': state.msgId,
      'role': 'assistant',
      'model': _currentModel ?? '',
      'content': [
        {
          'type': 'tool_use',
          'id': state.callId,
          'name': state.name,
          'input': state.input,
        },
      ],
    };
    final stored = _store.append({
      'type': 'assistant',
      'message': toolMessage,
    });
    state.persistedUuid = stored['uuid'] as String?;
  }

  void _onToolCall(Map<String, Object?> update) {
    _turnEmittedAny = true;
    _closeOpenBlock();
    final callId = update['toolCallId'] as String?;
    if (callId == null) return;
    final isNew = !_seenTools.containsKey(callId);
    final state = _seenTools.putIfAbsent(
      callId,
      () => _CbToolState(callId, 'msg_cb_${++_msgSeq}'),
    );
    final prevInput = state.acp.input;
    state.acp.merge(update);
    // Do not wipe previously captured arguments if a later status update sends
    // an empty `rawInput: {}`.
    if (state.acp.input.isEmpty && prevInput.isNotEmpty) {
      state.acp.input = prevInput;
    }
    if (update['_meta'] case final Map meta) {
      if (meta['codebuddy.ai/toolName'] case final String n when n.isNotEmpty) {
        state.nativeName = n;
      }
      final plan =
          (meta['codebuddy.ai/planContent'] as String?) ??
          (meta['codebuddy.ai/plan'] as String?);
      if (plan != null && plan.isNotEmpty) {
        state.planContent = plan;
      }
      final planPath = meta['codebuddy.ai/planFilePath'] as String?;
      if (planPath != null && planPath.isNotEmpty) {
        state.planFilePath = planPath;
      }
    }

    // Preserve diff payloads across updates: CodeBuddy often sends the
    // `{type: 'diff', path, oldText, newText}` block in the initial `tool_call`
    // and then replaces `content` with a plain text summary on `completed`.
    if (state.acp.diff case final d?) {
      state.savedDiff = d;
    } else if (state.savedDiff != null) {
      state.acp.content = [
        ...state.acp.content,
        {
          'type': 'diff',
          'path': state.savedDiff!.path,
          if (state.savedDiff!.oldText != null)
            'oldText': state.savedDiff!.oldText,
          'newText': state.savedDiff!.newText,
        },
      ];
    } else if (state.acp.kind == 'edit' ||
        state.nativeName == 'Write' ||
        state.nativeName == 'Edit' ||
        state.nativeName == 'MultiEdit') {
      final path =
          (state.acp.input['file_path'] as String?) ?? state.acp.path;
      if (path != null && path.isNotEmpty) {
        if (state.acp.input['content'] case final String text) {
          state.savedDiff = (path: path, oldText: null, newText: text);
        } else if (state.acp.input['old_string'] case final String oldStr) {
          state.savedDiff = (
            path: path,
            oldText: oldStr,
            newText: '${state.acp.input['new_string'] ?? ''}',
          );
        }
      }
    }

    final resolved = _resolveToolUse(state);
    final changed =
        isNew ||
        resolved.name != state.name ||
        update['rawInput'] != null ||
        update['locations'] != null ||
        update['content'] != null ||
        state.planContent != null;
    state.name = resolved.name;
    state.input = resolved.input;

    final status = state.acp.status;
    final isFinal = status == 'completed' || status == 'failed';

    // Defer persisting `tool_use` to SessionStore until we have real input
    // (or the tool finishes) so reopened sessions don't show empty `{}` calls
    // when CodeBuddy streams an initial placeholder `tool_call`.
    if (!state.persisted && (state.input.isNotEmpty || isFinal)) {
      _persistToolUseIfNeeded(state);
    }

    if (isNew || (changed && !_completedTools.contains(callId))) {
      _emit({
        'type': 'assistant',
        'message': {
          'id': state.msgId,
          'role': 'assistant',
          'model': _currentModel ?? '',
          'content': [
            {
              'type': 'tool_use',
              'id': callId,
              'name': state.name,
              'input': state.input,
            },
          ],
        },
        'parent_tool_use_id': null,
        if (state.persistedUuid != null) 'uuid': state.persistedUuid,
      });
    }

    if (isFinal && _completedTools.add(callId)) {
      // Restore the diff block onto `state.acp.content` if a later status
      // update replaced it, so `claudeToolResult` builds `structuredPatch` /
      // `type: 'create'` identically to Claude Code and Antigravity.
      if (state.savedDiff case final d? when state.acp.diff == null) {
        state.acp.content = [
          ...state.acp.content,
          {
            'type': 'diff',
            'path': d.path,
            if (d.oldText != null) 'oldText': d.oldText,
            'newText': d.newText,
          },
        ];
      }
      String? fileText;
      if (state.savedDiff case final d?
          when !state.acp.failed &&
              d.oldText != null &&
              d.oldText!.isNotEmpty) {
        try {
          final file = File(d.path);
          if (file.existsSync() && file.lengthSync() < 5 * 1024 * 1024) {
            fileText = file.readAsStringSync();
          }
        } on Object {
          // Best-effort line numbering.
        }
      }
      final result = claudeToolResult(
        state.acp,
        state.name,
        fileText: fileText,
      );
      final resultMessage = {
        'role': 'user',
        'content': [
          {
            'type': 'tool_result',
            'tool_use_id': callId,
            'content': result.content,
            'is_error': result.isError,
          },
        ],
      };
      final entry = _store.append({
        'type': 'user',
        'message': resultMessage,
        if (result.structured != null) 'toolUseResult': result.structured,
      });
      _emit({
        'type': 'user',
        'message': entry['message'],
        'uuid': entry['uuid'],
        if (result.structured != null) 'tool_use_result': result.structured,
      });
    }
  }

  static ({String name, Map<String, Object?> input}) _resolveToolUse(
    _CbToolState state,
  ) {
    final acp = state.acp;
    final native = state.nativeName;
    if (acp.kind == 'edit' ||
        native == 'Write' ||
        native == 'Edit' ||
        native == 'MultiEdit') {
      if (state.savedDiff case final d?) {
        if (d.oldText == null || d.oldText!.isEmpty) {
          return (
            name: 'Write',
            input: {'file_path': d.path, 'content': d.newText},
          );
        }
        final rawOld = acp.input['old_string'];
        final rawNew = acp.input['new_string'];
        if (rawOld is String && rawNew is String) {
          return (
            name: 'Edit',
            input: {
              'file_path': d.path,
              'old_string': rawOld,
              'new_string': rawNew,
            },
          );
        }
        // Trim full-file diff snapshots via claudeToolUse so JSONL and live
        // tool cards stay concise while structuredPatch carries the full hunk.
        final mapped = claudeToolUse(acp);
        if (mapped.name == 'Edit') return mapped;
        return (
          name: 'Edit',
          input: {
            'file_path': d.path,
            'old_string': d.oldText,
            'new_string': d.newText,
          },
        );
      }
      final title = acp.title ?? '';
      final isWrite =
          native == 'Write' ||
          title.startsWith('Write') ||
          acp.input.containsKey('content');
      final input = <String, Object?>{
        ...acp.input,
        'file_path': ?acp.location,
      };
      return (name: isWrite ? 'Write' : 'Edit', input: input);
    }
    final toolName = _claudeToolName(
      acp.kind,
      acp.title ?? 'Tool',
      nativeName: native,
    );
    final input = <String, Object?>{
      ...acp.input,
      'file_path': ?acp.location,
      if (toolName == 'ExitPlanMode' &&
          state.planContent != null &&
          state.planContent!.isNotEmpty)
        'plan': state.planContent,
      if (toolName == 'ExitPlanMode' &&
          state.planFilePath != null &&
          state.planFilePath!.isNotEmpty)
        'planFilePath': state.planFilePath,
    };
    return (name: toolName, input: input);
  }

  static String _claudeToolName(
    String? kind,
    String title, {
    String? nativeName,
  }) {
    if (nativeName != null && nativeName.isNotEmpty) {
      return switch (nativeName) {
        'Read' || 'ViewImage' => 'Read',
        'Edit' || 'MultiEdit' => 'Edit',
        'Write' => 'Write',
        'Bash' || 'PowerShell' => 'Bash',
        'BashOutput' => 'TaskOutput',
        'KillShell' => 'TaskStop',
        'Glob' => 'Glob',
        'Grep' => 'Grep',
        'WebFetch' => 'WebFetch',
        'WebSearch' => 'WebSearch',
        'TodoWrite' => 'TodoWrite',
        'Agent' => 'Agent',
        'ExitPlanMode' => 'ExitPlanMode',
        'AskUserQuestion' => 'AskUserQuestion',
        _ => nativeName,
      };
    }
    return switch (kind) {
      'read' => 'Read',
      'edit' => title.startsWith('Write') ? 'Write' : 'Edit',
      'delete' || 'move' || 'execute' => 'Bash',
      'search' => title.startsWith('Find') ? 'Glob' : 'Grep',
      'fetch' => title.startsWith('"') ? 'WebSearch' : 'WebFetch',
      _ => title,
    };
  }

  void _emitControlResponse(
    String requestId, {
    Map<String, Object?>? response,
    String? error,
  }) {
    _emit({
      'type': 'control_response',
      'response': {
        'subtype': error != null ? 'error' : 'success',
        'request_id': requestId,
        if (error != null) 'error': error else 'response': response ?? const {},
      },
    });
  }

  void _emit(Map<String, Object?> msg) {
    if (!_messages.isClosed) {
      _messages.add({...msg, 'session_id': _store.sessionId});
    }
  }
}

class _CbToolState {
  _CbToolState(this.callId, this.msgId) : acp = AcpToolCall(callId);

  final String callId;
  final String msgId;
  final AcpToolCall acp;
  String? nativeName;
  String? planContent;
  String? planFilePath;
  ({String path, String? oldText, String newText})? savedDiff;
  String name = 'Tool';
  Map<String, Object?> input = const {};
  bool persisted = false;
  String? persistedUuid;
}

/// Builds CLI arguments for `codebuddy --acp` aligned with [ClaudeLaunch].
///
/// On Windows (`runInShell: true`), `cmd.exe` mangles multiline strings passed
/// inline on the command line, so `--append-system-prompt` / `--system-prompt`
/// is only passed inline on POSIX shells.
@visibleForTesting
List<String> buildCodeBuddyCliArgs(
  ClaudeLaunch launch, {
  required bool isWindows,
}) {
  final args = <String>['--acp'];
  for (final dir in launch.directories) {
    if (dir.isNotEmpty) {
      args.addAll(['--add-dir', dir]);
    }
  }
  if (launch.approvesAll) {
    args.add('-y');
  } else if (launch.permissionMode case final mode? when mode.isNotEmpty) {
    args.addAll(['--permission-mode', mode]);
  }
  if (launch.autocompact case final tokens? when tokens > 0) {
    args.addAll(['--autocompact', '$tokens']);
  }
  if (!isWindows) {
    final prompt = launch.systemPrompt;
    if (prompt.isNotEmpty) {
      args.addAll([
        launch.ownPrompt ? '--system-prompt' : '--append-system-prompt',
        prompt,
      ]);
    }
  }
  return args;
}
