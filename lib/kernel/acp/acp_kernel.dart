import 'dart:async';
import 'dart:convert';

import 'package:bao_remote/acp.dart';
import 'package:flutter/material.dart';

import '../../chat/chat_models.dart';
import '../agent_kernel.dart';
import '../kernel_event.dart';
import '../kernel_types.dart';

/// Configuration for an [AcpKernel] adapter, allowing each ACP-compatible
/// agent (CodeBuddy, etc.) to customize its defaults without duplicating
/// protocol plumbing.
class AcpKernelConfig {
  const AcpKernelConfig({
    this.clientName = 'langshenagent',
    this.clientVersion = '1.0.0',
    this.defaultContextWindow = 200000,
    this.modelIcon = Icons.auto_awesome_rounded,
    this.modeIcon = Icons.tune_rounded,
    this.effortIcon = Icons.psychology_outlined,
    this.commandIcon = Icons.terminal_rounded,
    this.cautionModes = const {'bypassPermissions', 'fullAccess', 'yolo'},
    this.unavailableMessage = 'Agent CLI is not available.',
    this.modelFilter,
    this.onModelsDiscovered,
  });

  final String clientName;
  final String clientVersion;
  final int defaultContextWindow;
  final IconData modelIcon;
  final IconData modeIcon;
  final IconData effortIcon;
  final IconData commandIcon;
  final Set<String> cautionModes;
  final String unavailableMessage;
  final bool Function(String modelId)? modelFilter;
  final void Function(List<KernelOption> models)? onModelsDiscovered;
}

/// Thrown by a launcher when the agent binary cannot be found or started.
class AcpLaunchException implements Exception {
  const AcpLaunchException(this.message, {this.detail});

  final String message;
  final String? detail;

  @override
  String toString() => message;
}

typedef AcpTransportStarter = Future<AcpTransport> Function(
  KernelContext context,
);

/// Generic [AgentKernel] adapter for any agent speaking the Agent Client
/// Protocol (ACP) over stdio JSON-RPC ([AcpConnection]).
///
/// Subclasses or descriptors supply the [AcpTransportStarter] and optional
/// [AcpKernelConfig]; all session lifecycle, streaming deltas, tool calls,
/// permission prompts, and capability choices are handled here.
class AcpKernel
    with KernelEventSource
    implements
        AgentKernel,
        SelectsModel,
        SelectsPermission,
        SelectsEffort,
        ProvidesCommands,
        ReportsContext,
        AcceptsImages {
  AcpKernel(
    this.descriptor,
    this.context, {
    required this.start,
    this.config = const AcpKernelConfig(),
  }) {
    _applyInitialSettings();
  }

  @override
  final KernelDescriptor descriptor;
  final KernelContext context;
  final AcpTransportStarter start;
  final AcpKernelConfig config;

  AcpConnection? _connection;
  Future<void>? _readyFuture;
  Future<void> _exited = Future.value();
  KernelHealth _health = KernelHealth.idle;
  String? _sessionId;
  bool _loadSessionSupported = false;
  bool _imageSupported = false;
  bool _disposed = false;

  int _contextWindow = 0;
  int _itemCounter = 0;
  int _requestCounter = 0;
  final Set<String> _sentTurns = {};

  String? _activeTurnId;
  DateTime? _turnStartedAt;

  String? _thoughtId;
  final StringBuffer _thoughtBuffer = StringBuffer();
  DateTime? _thoughtStartedAt;

  String? _messageId;
  int _messageLength = 0;

  final Map<String, ToolCallItem> _toolCalls = {};
  final Map<String, _PendingPermission> _pendingPermissions = {};
  final Map<String, String> _configIds = {};

  late final LocalChoice _modelChoice = LocalChoice(
    const [],
    onChanged: (id) {
      emitInfoChanged();
      unawaited(_sendModelChange(id));
    },
  );

  late final LocalChoice _permissionChoice = LocalChoice(
    const [],
    onChanged: (id) {
      emitInfoChanged();
      unawaited(_sendConfigChange('mode', id));
    },
  );

  List<KernelOption> _effortOptions = const [];
  String? _effortSelected;
  final Map<String, String> _effortByModel = {};

  late final ModelSetting _effortSetting = _AcpEffortSetting(
    optionsFor: (_) => _effortOptions,
    selected: () => _effortSelected,
    selectedFor: (modelId) =>
        _effortByModel[modelId] ??
        _effortSelected ??
        _effortOptions.firstOrNull?.id,
    select: (modelId, id) {
      _effortByModel[modelId] = id;
      _effortSelected = id;
      emitInfoChanged();
      unawaited(_sendConfigChange('thought_level', id));
    },
  );

  List<KernelCommand> _commands = const [];

  @override
  KernelHealth get health => _health;

  @override
  String? get sessionId => _sessionId;

  @override
  Future<void> get stopped => _exited;

  @override
  KernelChoiceSource get model => _modelChoice;

  @override
  KernelChoiceSource get permission => _permissionChoice;

  @override
  ModelSetting get effort => _effortSetting;

  @override
  List<KernelCommand> get commands => _commands;

  @override
  int get contextWindow =>
      _contextWindow > 0 ? _contextWindow : config.defaultContextWindow;

  void _applyInitialSettings() {
    if (context.settings[KernelChoiceKind.model.name] case final m?) {
      _modelChoice.reported = m;
    }
    if (context.settings[KernelChoiceKind.permission.name] case final p?) {
      _permissionChoice.reported = p;
    }
    if (context.settings[KernelChoiceKind.effort.name] case final e?) {
      _effortSelected = e;
    }
    _sessionId = context.resume?.id;
  }

  @override
  void prepare() {
    if (_disposed || _health.status == KernelHealthStatus.failed) return;
    unawaited(_ensureReady().catchError((Object _) {}));
  }

  @override
  void restart() {
    if (_disposed) return;
    _closeConnection();
    _readyFuture = null;
    _health = KernelHealth.idle;
    emitInfoChanged();
    prepare();
  }

  @override
  void release() {
    if (_disposed || _activeTurnId != null) return;
    _closeConnection();
    _readyFuture = null;
    if (_health.status != KernelHealthStatus.failed) {
      _health = KernelHealth.idle;
      emitInfoChanged();
    }
  }

  @override
  void dispose() {
    if (_disposed) return;
    _disposed = true;
    _failPendingPermissions();
    _closeConnection();
    closeEvents();
  }

  void _closeConnection() {
    final conn = _connection;
    _connection = null;
    conn?.close();
  }

  Future<void> _ensureReady() {
    if (_connection != null && _health.status == KernelHealthStatus.ready) {
      return Future.value();
    }
    return _readyFuture ??= _connect();
  }

  Future<void> _connect() async {
    _health = const KernelHealth(KernelHealthStatus.starting);
    emitInfoChanged();

    try {
      final transport = await start(context);
      if (_disposed) {
        transport.close();
        return;
      }

      final conn = AcpConnection(
        transport,
        onRequest: _handleRequest,
        onNotification: _handleNotification,
      );
      _connection = conn;
      _exited = conn.exited.then((exit) {
        if (_connection == conn) {
          _onUnexpectedExit(exit);
        }
      });

      final init = await conn.request('initialize', {
        'protocolVersion': 1,
        'clientCapabilities': const <String, Object?>{},
        'clientInfo': {
          'name': config.clientName,
          'version': config.clientVersion,
        },
      });
      if (_disposed) return;

      final caps = _asMap(init['agentCapabilities']);
      _loadSessionSupported = caps['loadSession'] == true;
      final promptCaps = _asMap(caps['promptCapabilities']);
      _imageSupported = promptCaps['image'] == true;

      final cwd = context.cwd ?? '.';
      final resumeId = _sessionId;
      final Map<String, Object?> sessionResult;
      if (resumeId != null && _loadSessionSupported) {
        sessionResult = await conn.request('session/load', {
          'sessionId': resumeId,
          'cwd': cwd,
          'mcpServers': const <Object?>[],
        });
      } else {
        sessionResult = await conn.request('session/new', {
          'cwd': cwd,
          'mcpServers': const <Object?>[],
        });
      }
      if (_disposed) return;

      if (sessionResult['sessionId'] case final String sid) {
        _sessionId = sid;
      }
      _applySessionResult(sessionResult);

      _health = KernelHealth.ready;
      emitInfoChanged();
    } on AcpLaunchException catch (error) {
      _readyFuture = null;
      _health = KernelHealth(
        KernelHealthStatus.failed,
        message: error.message,
        detail: error.detail,
      );
      emitInfoChanged();
      rethrow;
    } on Object catch (error) {
      _readyFuture = null;
      _closeConnection();
      _health = KernelHealth(
        KernelHealthStatus.failed,
        message: 'Failed to start ${descriptor.label}',
        detail: error.toString(),
      );
      emitInfoChanged();
      rethrow;
    }
  }

  void _onUnexpectedExit(AcpExit exit) {
    _connection = null;
    _readyFuture = null;
    _failPendingPermissions();
    if (_activeTurnId case final turnId?) {
      _finishTurn(turnId, interrupted: true);
    }
    if (_disposed) return;
    _health = KernelHealth(
      KernelHealthStatus.failed,
      message: '${descriptor.label} exited unexpectedly (code ${exit.code})',
      detail: exit.stderr.isEmpty ? null : exit.stderr,
    );
    emitInfoChanged();
  }

  @override
  void send(KernelTurn turn) {
    if (_disposed || !_sentTurns.add(turn.id)) return;
    _activeTurnId = turn.id;
    _turnStartedAt = DateTime.now();
    _resetTurnStreams();

    emit(TurnStarted(nextSeq, turn.id));
    emit(
      ItemUpserted(
        nextSeq,
        turn.id,
        UserMessageItem(text: turn.text, images: turn.images),
      ),
    );
    unawaited(_runTurn(turn));
  }

  Future<void> _runTurn(KernelTurn turn) async {
    try {
      await _ensureReady();
    } on Object {
      if (_activeTurnId == turn.id) {
        _finishTurn(turn.id, interrupted: true);
      }
      return;
    }

    final conn = _connection;
    final sid = _sessionId;
    if (conn == null || sid == null || _disposed) {
      if (_activeTurnId == turn.id) {
        _finishTurn(turn.id, interrupted: true);
      }
      return;
    }

    final prompt = <Map<String, Object?>>[
      if (turn.text.isNotEmpty) {'type': 'text', 'text': turn.text},
      for (final note in turn.notes) {'type': 'text', 'text': note},
      if (_imageSupported)
        for (final image in turn.images)
          {
            'type': 'image',
            'data': base64Encode(image.bytes),
            'mimeType': image.mediaType,
          },
    ];
    if (prompt.isEmpty) {
      prompt.add({'type': 'text', 'text': ''});
    }

    try {
      final result = await conn.request('session/prompt', {
        'sessionId': sid,
        'prompt': prompt,
      });
      if (_activeTurnId == turn.id) {
        final stopReason = result['stopReason'] as String?;
        _finishTurn(turn.id, interrupted: stopReason == 'cancelled');
      }
    } on AcpError catch (error) {
      if (_activeTurnId == turn.id) {
        if (!error.closed) {
          emit(
            ItemUpserted(
              nextSeq,
              '${turn.id}-err-${++_itemCounter}',
              AssistantTextItem('Error: ${error.message}'),
            ),
          );
        }
        _finishTurn(turn.id, interrupted: true);
      }
    }
  }

  @override
  void cancel() {
    final turnId = _activeTurnId;
    if (turnId == null) return;
    final conn = _connection;
    final sid = _sessionId;
    if (conn != null && sid != null) {
      conn.notify('session/cancel', {'sessionId': sid});
    }
    _finishTurn(turnId, interrupted: true);
  }

  @override
  void answer(String requestId, InteractionAnswer answer) {
    final pending = _pendingPermissions.remove(requestId);
    if (pending == null) return;
    emit(InteractionResolved(nextSeq, requestId));

    final optionId = switch (answer) {
      ApprovalAnswer(decision: ApprovalDecision.allowAlways) =>
        pending.allowAlwaysId ?? pending.allowOnceId,
      ApprovalAnswer(decision: ApprovalDecision.allowOnce) =>
        pending.allowOnceId ?? pending.allowAlwaysId,
      ApprovalAnswer(decision: ApprovalDecision.deny) => pending.denyId,
      _ => pending.denyId,
    };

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

  void _failPendingPermissions() {
    for (final entry in _pendingPermissions.entries) {
      if (!entry.value.completer.isCompleted) {
        entry.value.completer.complete({
          'outcome': {'outcome': 'cancelled'},
        });
      }
    }
    _pendingPermissions.clear();
  }

  void _resetTurnStreams() {
    _thoughtId = null;
    _thoughtBuffer.clear();
    _thoughtStartedAt = null;
    _messageId = null;
    _messageLength = 0;
    _toolCalls.clear();
  }

  void _finalizeThought() {
    final id = _thoughtId;
    if (id == null) return;
    _thoughtId = null;
    final seconds = _thoughtStartedAt == null
        ? null
        : DateTime.now().difference(_thoughtStartedAt!).inSeconds;
    emit(
      ItemCompleted(
        nextSeq,
        id,
        item: ThinkingItem(
          text: _thoughtBuffer.toString(),
          tokens: _thoughtBuffer.length,
          seconds: seconds,
          startedAt: _thoughtStartedAt,
        ),
      ),
    );
    _thoughtBuffer.clear();
    _thoughtStartedAt = null;
  }

  void _finalizeMessage() {
    final id = _messageId;
    if (id == null) return;
    _messageId = null;
    _messageLength = 0;
    emit(ItemCompleted(nextSeq, id));
  }

  void _finishTurn(String turnId, {bool interrupted = false}) {
    _finalizeThought();
    _finalizeMessage();
    _activeTurnId = null;
    final worked = _turnStartedAt == null
        ? null
        : DateTime.now().difference(_turnStartedAt!);
    _turnStartedAt = null;
    emit(TurnEnded(nextSeq, turnId, interrupted: interrupted, worked: worked));
  }

  // --- ACP Incoming Requests & Notifications --------------------------------

  Future<Object?> _handleRequest(
    String method,
    Map<String, Object?> params,
  ) async {
    if (method == 'session/request_permission') {
      return _handlePermissionRequest(params);
    }
    throw AcpError(-32601, 'Method not supported: $method');
  }

  Future<Object?> _handlePermissionRequest(Map<String, Object?> params) {
    final requestId = 'acp-perm-${++_requestCounter}';
    final toolCall = _asMap(params['toolCall']);
    final title = (toolCall['title'] as String?) ?? 'Permission Required';
    final kind = (toolCall['kind'] as String?) ?? 'tool';
    final rawInput = _asMap(toolCall['rawInput']);

    String? allowOnceId;
    String? allowAlwaysId;
    String? allowAlwaysLabel;
    String? denyId;

    final rawOptions = params['options'];
    if (rawOptions is List) {
      for (final item in rawOptions) {
        final opt = _asMap(item);
        final id = opt['optionId'] as String?;
        final optKind = opt['kind'] as String?;
        final name = opt['name'] as String?;
        if (id == null) continue;
        switch (optKind) {
          case 'allow_once':
            allowOnceId ??= id;
          case 'allow_always':
            allowAlwaysId ??= id;
            allowAlwaysLabel ??= name;
          case 'reject_once':
          case 'reject_always':
            denyId ??= id;
        }
      }
    }

    final completer = Completer<Map<String, Object?>>();
    _pendingPermissions[requestId] = _PendingPermission(
      completer: completer,
      allowOnceId: allowOnceId,
      allowAlwaysId: allowAlwaysId,
      denyId: denyId,
    );

    final command = rawInput['command'] as String?;
    final preview = command != null
        ? CommandPreview(command, description: rawInput['description'] as String?)
        : null;

    emit(
      InteractionRequested(
        nextSeq,
        ApprovalRequest(
          id: requestId,
          title: title,
          toolName: kind,
          preview: preview,
          alwaysAllowLabel: allowAlwaysLabel,
        ),
      ),
    );
    return completer.future;
  }

  void _handleNotification(String method, Map<String, Object?> params) {
    if (_disposed || method != 'session/update') return;
    final update = _asMap(params['update']);
    final kind = update['sessionUpdate'] as String?;
    if (kind == null) return;

    switch (kind) {
      case 'agent_thought_chunk':
        _onThoughtChunk(update);
      case 'agent_message_chunk':
        _onMessageChunk(update);
      case 'tool_call':
      case 'tool_call_update':
        _onToolCall(update);
      case 'config_option_update':
        _applyConfigOptions(update['configOptions']);
      case 'available_commands_update':
        _applyCommands(update['availableCommands']);
      case 'usage_update':
        _onUsageUpdate(update);
    }
  }

  void _onThoughtChunk(Map<String, Object?> update) {
    final text = _extractText(update['content']);
    if (text == null || text.isEmpty) return;

    var id = _thoughtId;
    if (id == null) {
      id = '${_activeTurnId ?? 'turn'}-thought-${++_itemCounter}';
      _thoughtId = id;
      _thoughtStartedAt = DateTime.now();
      _thoughtBuffer.clear();
      emit(
        ItemUpserted(
          nextSeq,
          id,
          ThinkingItem(text: '', tokens: 0, startedAt: _thoughtStartedAt),
          streaming: true,
        ),
      );
    }
    final offset = _thoughtBuffer.length;
    _thoughtBuffer.write(text);
    emit(TextDelta(nextSeq, id, offset, text, tokens: _thoughtBuffer.length));
  }

  void _onMessageChunk(Map<String, Object?> update) {
    _finalizeThought();
    final text = _extractText(update['content']);
    if (text == null || text.isEmpty) return;

    var id = _messageId;
    if (id == null) {
      id = '${_activeTurnId ?? 'turn'}-msg-${++_itemCounter}';
      _messageId = id;
      _messageLength = 0;
      emit(
        ItemUpserted(
          nextSeq,
          id,
          const AssistantTextItem(''),
          streaming: true,
        ),
      );
    }
    final offset = _messageLength;
    _messageLength += text.length;
    emit(TextDelta(nextSeq, id, offset, text));
  }

  void _onToolCall(Map<String, Object?> update) {
    _finalizeThought();
    _finalizeMessage();

    final callId = update['toolCallId'] as String?;
    if (callId == null) return;

    final previous = _toolCalls[callId];
    final title = (update['title'] as String?) ?? previous?.target ?? 'Tool';
    final rawKind = update['kind'] as String?;
    final toolKind = rawKind != null
        ? _mapToolKind(rawKind)
        : (previous?.kind ?? ToolKind.other);
    final rawStatus = update['status'] as String?;
    final status = rawStatus != null
        ? _mapToolStatus(rawStatus)
        : (previous?.status ?? ToolStatus.running);
    final rawInput = _asMap(update['rawInput']);
    final input = rawInput.isNotEmpty ? rawInput : (previous?.input ?? const {});
    final output = _extractToolOutput(update) ?? previous?.output;
    final path = (input['file_path'] ?? input['path']) as String? ?? previous?.path;

    final item = ToolCallItem(
      kind: toolKind,
      target: title,
      path: path,
      status: status,
      output: output,
      callId: callId,
      input: input,
    );
    _toolCalls[callId] = item;
    emit(ItemUpserted(nextSeq, callId, item, streaming: status == ToolStatus.running));
  }

  void _onUsageUpdate(Map<String, Object?> update) {
    final used = (update['used'] as num?)?.toInt();
    final size = (update['size'] as num?)?.toInt();
    if (used == null || size == null || size <= 0) return;
    _contextWindow = size;
    emit(UsageReported(nextSeq, ContextUsage(window: size, used: used)));
  }

  // --- Session Options & Commands -------------------------------------------

  void _applySessionResult(Map<String, Object?> result) {
    final models = _asMap(result['models']);
    final available = models['availableModels'];
    if (available is List && available.isNotEmpty) {
      final options = <KernelOption>[
        for (final raw in available)
          if (_asMap(raw)['modelId'] case final String id)
            KernelOption(
              id,
              (_asMap(raw)['name'] as String?) ?? id,
              config.modelIcon,
              (_asMap(raw)['description'] as String?) ?? '',
            ),
      ];
      if (options.isNotEmpty) {
        config.onModelsDiscovered?.call(options);
        final filter = config.modelFilter;
        final filtered = filter == null
            ? options
            : [for (final o in options) if (filter(o.id)) o];
        _modelChoice.options = filtered.isNotEmpty ? filtered : options;
      }
      if (models['currentModelId'] case final String current) {
        _modelChoice.reported = current;
      }
    }
    if (result['configOptions'] case final configs?) {
      _applyConfigOptions(configs);
    }
    if (result['modes'] case final Map<Object?, Object?> modes) {
      final modeMap = modes.cast<String, Object?>();
      final availableModes = modeMap['availableModes'];
      if (availableModes is List && _permissionChoice.options.isEmpty) {
        _permissionChoice.options = [
          for (final raw in availableModes)
            if (_asMap(raw)['id'] case final String id)
              KernelOption(
                id,
                (_asMap(raw)['name'] as String?) ?? id,
                config.modeIcon,
                (_asMap(raw)['description'] as String?) ?? '',
                caution: config.cautionModes.contains(id),
              ),
        ];
      }
      if (modeMap['currentModeId'] case final String current) {
        _permissionChoice.reported = current;
      }
    }
  }

  void _applyConfigOptions(Object? raw) {
    if (raw is! List) return;
    var changed = false;

    for (final entry in raw) {
      final option = _asMap(entry);
      final id = option['id'] as String?;
      final category = (option['category'] as String?) ?? id;
      if (id == null || category == null) continue;

      final current = option['currentValue']?.toString();
      final choices = _parseOptions(
        option['options'],
        icon: switch (category) {
          'model' => config.modelIcon,
          'thought_level' || 'reasoning_effort' => config.effortIcon,
          _ => config.modeIcon,
        },
        markCaution: category == 'mode',
      );

      switch (category) {
        case 'model':
          _configIds['model'] = id;
          if (choices.isNotEmpty) {
            config.onModelsDiscovered?.call(choices);
            final filter = config.modelFilter;
            final filtered = filter == null
                ? choices
                : [for (final o in choices) if (filter(o.id)) o];
            _modelChoice.options = filtered.isNotEmpty ? filtered : choices;
          }
          if (current != null) _modelChoice.reported = current;
          changed = true;
        case 'mode':
          _configIds['mode'] = id;
          if (choices.isNotEmpty) _permissionChoice.options = choices;
          if (current != null) _permissionChoice.reported = current;
          changed = true;
        case 'thought_level':
        case 'reasoning_effort':
          _configIds['thought_level'] = id;
          if (choices.isNotEmpty) _effortOptions = choices;
          if (current != null) _effortSelected = current;
          changed = true;
      }
    }
    if (changed) emitInfoChanged();
  }

  void _applyCommands(Object? raw) {
    if (raw is! List) return;
    _commands = [
      for (final entry in raw)
        if (_asMap(entry)['name'] case final String name)
          KernelCommand(
            name,
            (_asMap(entry)['description'] as String?) ?? '',
            config.commandIcon,
            argumentHint:
                (_asMap(_asMap(entry)['input'])['hint'] as String?) ?? '',
          ),
    ];
    emitInfoChanged();
  }

  List<KernelOption> _parseOptions(
    Object? raw, {
    required IconData icon,
    bool markCaution = false,
  }) {
    if (raw is! List) return const [];
    return [
      for (final entry in raw)
        if (_asMap(entry)['value']?.toString() case final String value)
          KernelOption(
            value,
            (_asMap(entry)['name'] as String?) ?? value,
            icon,
            (_asMap(entry)['description'] as String?) ?? '',
            caution: markCaution && config.cautionModes.contains(value),
          ),
    ];
  }

  Future<void> _sendModelChange(String modelId) async {
    final conn = _connection;
    final sid = _sessionId;
    if (conn == null || sid == null) return;
    try {
      await conn.request('session/set_model', {
        'sessionId': sid,
        'modelId': modelId,
      });
    } on AcpError {
      await _sendConfigChange('model', modelId);
    }
  }

  Future<void> _sendConfigChange(String category, String value) async {
    final conn = _connection;
    final sid = _sessionId;
    if (conn == null || sid == null) return;
    final configId = _configIds[category] ?? category;
    try {
      await conn.request('session/set_config_option', {
        'sessionId': sid,
        'configId': configId,
        'value': value,
      });
    } on AcpError {
      if (category == 'mode') {
        try {
          await conn.request('session/set_mode', {
            'sessionId': sid,
            'modeId': value,
          });
        } on AcpError {
          // Best-effort; keep local state if agent rejects.
        }
      }
    }
  }

  // --- Helpers --------------------------------------------------------------

  static Map<String, Object?> _asMap(Object? raw) =>
      raw is Map ? raw.cast<String, Object?>() : const {};

  static String? _extractText(Object? content) {
    if (content is Map) {
      return content['text'] as String?;
    }
    return null;
  }

  static String? _extractToolOutput(Map<String, Object?> update) {
    if (update['rawOutput'] case final String text) return text;
    if (update['rawOutput'] case final Map raw) {
      if (raw['output'] case final String out) return out;
      if (raw['content'] case final String text) return text;
    }
    if (update['content'] case final List items) {
      final parts = <String>[];
      for (final item in items) {
        final map = _asMap(item);
        final inner = _asMap(map['content']);
        if (inner['text'] case final String text) {
          parts.add(text);
        }
      }
      if (parts.isNotEmpty) return parts.join('\n');
    }
    return null;
  }

  static ToolKind _mapToolKind(String kind) => switch (kind) {
    'read' => ToolKind.read,
    'edit' || 'delete' || 'move' => ToolKind.edit,
    'search' => ToolKind.search,
    'execute' => ToolKind.command,
    'fetch' => ToolKind.web,
    _ => ToolKind.other,
  };

  static ToolStatus _mapToolStatus(String status) => switch (status) {
    'completed' => ToolStatus.succeeded,
    'failed' => ToolStatus.failed,
    'cancelled' || 'denied' => ToolStatus.denied,
    _ => ToolStatus.running,
  };
}

class _PendingPermission {
  _PendingPermission({
    required this.completer,
    this.allowOnceId,
    this.allowAlwaysId,
    this.denyId,
  });

  final Completer<Map<String, Object?>> completer;
  final String? allowOnceId;
  final String? allowAlwaysId;
  final String? denyId;
}

class _AcpEffortSetting implements ModelSetting {
  _AcpEffortSetting({
    required List<KernelOption> Function(String model) optionsFor,
    required String? Function() selected,
    required String? Function(String model) selectedFor,
    required void Function(String model, String id) select,
  }) : _optionsForFn = optionsFor,
       _selectedFn = selected,
       _selectedForFn = selectedFor,
       _selectFn = select;

  final List<KernelOption> Function(String model) _optionsForFn;
  final String? Function() _selectedFn;
  final String? Function(String model) _selectedForFn;
  final void Function(String model, String id) _selectFn;

  @override
  bool get toggle => false;

  @override
  List<KernelOption> optionsFor(String model) => _optionsForFn(model);

  @override
  String? get selected => _selectedFn();

  @override
  String? selectedFor(String model) => _selectedForFn(model);

  @override
  void select(String model, String id) => _selectFn(model, id);
}
