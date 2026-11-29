import 'dart:async';

import 'package:bao_link/bao_link.dart';
import 'package:bao_screen/bao_screen.dart';
import 'package:flutter/foundation.dart';

import 'phone_link.dart';

/// Lifecycle phase of a mobile remote screen viewing/control session.
enum RemoteScreenPhase {
  idle,
  connecting,
  streaming,
  error,
  closed,
}

/// Touch interaction mode when remote control is active.
enum RemoteInputMode {
  /// Direct screen touch: tapping or dragging maps directly to normalized
  /// screen coordinates (`PointerMoveAbsEvent`).
  touch,

  /// Laptop-style trackpad: dragging moves the desktop cursor relatively
  /// (`PointerMoveRelEvent`) and tapping clicks at the current cursor position.
  trackpad,
}

/// Stream quality preset selectable by the user.
///
/// The host encoder supports up to 3840×2160 (4K), 120 fps, and 12 Mbps,
/// scaling proportionally within `maxWidth × maxHeight` without upscaling
/// past the display's native resolution.
enum RemoteScreenQuality {
  auto(label: '自动'),
  smooth(label: '流畅', maxWidth: 1280, maxHeight: 720, fps: 20, bitrateKbps: 1500),
  balanced(
    label: '清晰',
    maxWidth: 1920,
    maxHeight: 1080,
    fps: 24,
    bitrateKbps: 3000,
  ),
  sharp(label: '超清', maxWidth: 2560, maxHeight: 1440, fps: 30, bitrateKbps: 6000),
  original(
    label: '原画',
    maxWidth: 3840,
    maxHeight: 2160,
    fps: 60,
    bitrateKbps: 10000,
  );

  const RemoteScreenQuality({
    required this.label,
    this.maxWidth,
    this.maxHeight,
    this.fps,
    this.bitrateKbps,
  });

  final String label;
  final int? maxWidth;
  final int? maxHeight;
  final int? fps;
  final int? bitrateKbps;
}

/// Manages the mobile viewer end of a remote screen session over [LinkChannel],
/// decoding H.264 frames via [BaoScreenViewer] and sending coalesced input
/// events back to the desktop.
class RemoteScreenController extends ChangeNotifier {
  RemoteScreenController({
    required this.link,
    BaoScreenViewer? viewer,
    this.autoReconnect = true,
  }) : _viewer = viewer ?? BaoScreenViewer(),
       _ownsViewer = viewer == null {
    link.addListener(_onLinkChanged);
  }

  final PhoneLink link;
  final BaoScreenViewer _viewer;
  final bool _ownsViewer;
  final bool autoReconnect;

  RemoteScreenPhase _phase = RemoteScreenPhase.idle;
  String? _errorCode;
  String? _errorMessage;
  int _videoWidth = 0;
  int _videoHeight = 0;
  List<ScreenDisplay> _displays = const [];
  int? _activeDisplayId;
  bool _canControl = false;
  bool _localInputActive = false;
  bool _locked = false;
  ScreenMode _mode = ScreenMode.preview;
  RemoteInputMode _inputMode = RemoteInputMode.touch;
  RemoteScreenQuality _quality = RemoteScreenQuality.auto;
  int? _targetFps;
  int _stickyModifiers = KeyModifiers.none;
  ScreenStreamStats? _stats;
  bool _pipSupported = false;
  bool _pipActive = false;
  bool _pipAutoOnBackground = false;
  bool _disposed = false;

  /// Last normalized pointer coordinates used in touch mode (also used when
  /// releasing a drag so pointer-up lands at the actual release point).
  double _lastTouchX = 0.5;
  double _lastTouchY = 0.5;

  LinkChannel? _channel;
  StreamSubscription<Uint8List>? _incomingSub;
  StreamSubscription<BaoScreenPipEvent>? _pipSub;
  PointerMoveCoalescer? _coalescer;
  Timer? _reconnectTimer;
  int _lastAckedSeq = 0;
  int _connectGen = 0;
  final Stopwatch _clock = Stopwatch()..start();

  RemoteScreenPhase get phase => _phase;
  String? get errorCode => _errorCode;
  String? get errorMessage => _errorMessage;
  int? get textureId => _viewer.textureId;
  int? get viewerId => _viewer.viewerId;
  int get videoWidth => _videoWidth;
  int get videoHeight => _videoHeight;
  List<ScreenDisplay> get displays => _displays;
  int? get activeDisplayId => _activeDisplayId;
  bool get canControl => _canControl;
  bool get localInputActive => _localInputActive;
  bool get locked => _locked;
  ScreenMode get mode => _mode;
  RemoteInputMode get inputMode => _inputMode;
  RemoteScreenQuality get quality => _quality;
  int? get targetFps => _targetFps;
  int get stickyModifiers => _stickyModifiers;
  ScreenStreamStats? get stats => _stats;
  bool get pipSupported => _pipSupported;
  bool get pipActive => _pipActive;
  bool get pipAutoOnBackground => _pipAutoOnBackground;
  double get lastTouchX => _lastTouchX;
  double get lastTouchY => _lastTouchY;

  bool get isControlling => _mode == ScreenMode.control && _canControl;

  /// Connects to the desktop's remote screen stream.
  Future<void> connect({
    ScreenMode? initialMode,
    int? displayId,
  }) async {
    if (_disposed) return;
    _reconnectTimer?.cancel();
    _reconnectTimer = null;

    final gen = ++_connectGen;
    await _teardownChannel();

    final targetMode = initialMode ?? _mode;
    _phase = RemoteScreenPhase.connecting;
    _errorCode = null;
    _errorMessage = null;
    _mode = targetMode;
    _lastAckedSeq = 0;
    notifyListeners();

    try {
      await _viewer.initialize();
      if (_disposed || gen != _connectGen) return;

      _pipSupported = await _viewer.isPipSupported();
      _pipSub ??= _viewer.pipEvents.listen(_onPipEvent);
      if (_pipSupported && _pipAutoOnBackground && _viewer.viewerId != null) {
        unawaited(_viewer.setPipAutoOnBackground(_viewer.viewerId!, true));
      }

      final channel = await link.openScreenStream(
        displayId: displayId ?? _activeDisplayId,
        mode: targetMode.name,
      );
      if (_disposed || gen != _connectGen) {
        await channel.close();
        return;
      }

      _channel = channel;
      _coalescer = PointerMoveCoalescer(onEmit: _emitInputEvent);
      _applyHandshake(channel.handshake);

      _incomingSub = channel.incoming.listen(
        _onIncoming,
        onError: (Object err) {
          if (_disposed || gen != _connectGen) return;
          _setError('channel_error', err.toString());
          _scheduleReconnectIfOnline();
        },
        onDone: () {
          if (_disposed || gen != _connectGen) return;
          if (_phase == RemoteScreenPhase.streaming) {
            _phase = RemoteScreenPhase.closed;
            notifyListeners();
            _scheduleReconnectIfOnline();
          }
        },
      );

      _phase = RemoteScreenPhase.streaming;
      if (_quality != RemoteScreenQuality.auto || _targetFps != null) {
        _sendCurrentStreamConfig(forceIdr: true);
      }
      notifyListeners();
    } on LinkRemoteException catch (e) {
      if (_disposed || gen != _connectGen) return;
      _setError(e.code, e.message);
    } on LinkClosedException catch (e) {
      if (_disposed || gen != _connectGen) return;
      _setError('disconnected', e.toString());
      _scheduleReconnectIfOnline();
    } on Object catch (e) {
      if (_disposed || gen != _connectGen) return;
      _setError('failed', e.toString());
    }
  }

  void _onLinkChanged() {
    if (_disposed || !autoReconnect) return;
    if (link.phase == PhonePhase.online &&
        (_phase == RemoteScreenPhase.closed ||
            (_phase == RemoteScreenPhase.error &&
                (_errorCode == 'disconnected' ||
                    _errorCode == 'channel_error')))) {
      _scheduleReconnectIfOnline();
    }
  }

  void _scheduleReconnectIfOnline() {
    if (_disposed || !autoReconnect) return;
    if (link.phase != PhonePhase.online) return;
    if (_reconnectTimer?.isActive == true) return;
    _reconnectTimer = Timer(const Duration(seconds: 2), () {
      if (_disposed) return;
      if (link.phase == PhonePhase.online &&
          _phase != RemoteScreenPhase.streaming &&
          _phase != RemoteScreenPhase.connecting) {
        unawaited(connect());
      }
    });
  }

  void _applyHandshake(Map<String, Object?> handshake) {
    _canControl = handshake['canControl'] == true;
    _activeDisplayId = (handshake['activeDisplay'] as num?)?.toInt();
    _videoWidth = (handshake['width'] as num?)?.toInt() ?? 0;
    _videoHeight = (handshake['height'] as num?)?.toInt() ?? 0;
    final modeStr = handshake['mode'] as String?;
    if (modeStr != null) {
      _mode = ScreenMode.fromName(modeStr);
    }
    if (!_canControl && _mode == ScreenMode.control) {
      _mode = ScreenMode.preview;
    }
    final rawDisplays = handshake['displays'];
    if (rawDisplays is List) {
      _displays = [
        for (final item in rawDisplays)
          if (item is Map<Object?, Object?>) ScreenDisplay.fromMap(item),
      ];
    }
  }

  void _onIncoming(Uint8List bytes) {
    if (_disposed) return;
    final ScreenPacket packet;
    try {
      packet = ScreenProtocol.decode(bytes);
    } on FormatException {
      return;
    }

    switch (packet) {
      case VideoFramePacket():
        var sizeChanged = false;
        if (packet.width > 0 &&
            packet.height > 0 &&
            (packet.width != _videoWidth || packet.height != _videoHeight)) {
          _videoWidth = packet.width;
          _videoHeight = packet.height;
          sizeChanged = true;
        }
        unawaited(_viewer.feedPacket(packet));
        if (packet.seq > _lastAckedSeq) {
          _lastAckedSeq = packet.seq;
          _sendPacket(
            FrameAckPacket(
              lastDecodedSeq: packet.seq,
              clientTsMs: _clock.elapsedMilliseconds,
            ),
          );
        }
        if (sizeChanged) {
          notifyListeners();
        }
      case StatusJsonPacket(:final status):
        _displays = status.displays;
        _activeDisplayId = status.activeDisplay;
        _canControl = status.canControl;
        _localInputActive = status.localInputActive;
        _locked = status.locked;
        _mode = status.mode ?? _mode;
        _stats = status.stats;
        if (_videoWidth == 0 &&
            status.stats != null &&
            status.stats!.width > 0) {
          _videoWidth = status.stats!.width;
          _videoHeight = status.stats!.height;
        }
        if (!_canControl && _mode == ScreenMode.control) {
          _mode = ScreenMode.preview;
        }
        notifyListeners();
      case InputEventPacket():
      case StreamConfigPacket():
      case FrameAckPacket():
        break;
    }
  }

  void _onPipEvent(BaoScreenPipEvent event) {
    if (_disposed) return;
    _pipActive = switch (event.state) {
      BaoScreenPipState.started => true,
      BaoScreenPipState.stopped ||
      BaoScreenPipState.restored ||
      BaoScreenPipState.failed => false,
    };
    notifyListeners();
  }

  /// Switches between [ScreenMode.preview] and [ScreenMode.control].
  void setMode(ScreenMode next) {
    if (_disposed || _channel == null) return;
    if (next == ScreenMode.control && !_canControl) return;
    if (_mode == next) return;
    _mode = next;
    _sendCurrentStreamConfig(includeMode: true, forceIdr: true);
    notifyListeners();
  }

  /// Switches between direct touch and laptop-style trackpad control.
  void setInputMode(RemoteInputMode next) {
    if (_disposed || _inputMode == next) return;
    _inputMode = next;
    notifyListeners();
  }

  /// Applies a user-selected stream quality preset.
  void setQuality(RemoteScreenQuality next) {
    if (_disposed || _quality == next) return;
    _quality = next;
    _sendCurrentStreamConfig(includeMode: true, forceIdr: true);
    notifyListeners();
  }

  /// Sets a manual target FPS (`15..60`), or `null` for automatic.
  void setTargetFps(int? fps) {
    if (_disposed || _targetFps == fps) return;
    _targetFps = fps;
    _sendCurrentStreamConfig(includeMode: true, forceIdr: true);
    notifyListeners();
  }

  void _sendCurrentStreamConfig({
    bool includeMode = false,
    int? displayId,
    bool forceIdr = false,
  }) {
    if (_channel == null) return;
    final preset = _quality;
    final effectiveFps = _targetFps ?? preset.fps;
    _sendPacket(
      StreamConfigPacket(
        config: ScreenStreamConfig(
          mode: includeMode ? _mode : null,
          displayId: displayId,
          maxWidth: preset.maxWidth,
          maxHeight: preset.maxHeight,
          fps: effectiveFps,
          bitrateKbps: preset.bitrateKbps,
          forceIdr: forceIdr,
        ),
      ),
    );
  }

  /// Requests an immediate IDR keyframe refresh from the desktop encoder.
  void requestKeyframe() {
    if (_disposed || _channel == null) return;
    _sendCurrentStreamConfig(forceIdr: true);
  }

  /// Requests the desktop to switch to [displayId].
  void selectDisplay(int displayId) {
    if (_disposed || _channel == null) return;
    if (displayId == _activeDisplayId) return;
    _activeDisplayId = displayId;
    _sendCurrentStreamConfig(displayId: displayId, forceIdr: true);
    notifyListeners();
  }

  /// Toggles a sticky modifier bit (e.g. [KeyModifiers.ctrl], [KeyModifiers.meta]).
  void toggleStickyModifier(int modifierBit) {
    if (_disposed) return;
    if ((_stickyModifiers & modifierBit) != 0) {
      _stickyModifiers &= ~modifierBit;
    } else {
      _stickyModifiers |= modifierBit;
    }
    notifyListeners();
  }

  /// Clears all active sticky modifiers.
  void clearStickyModifiers() {
    if (_disposed || _stickyModifiers == KeyModifiers.none) return;
    _stickyModifiers = KeyModifiers.none;
    notifyListeners();
  }

  /// Sends a HID key press + release with any active [stickyModifiers] combined
  /// with [modifiers], then clears one-shot sticky modifiers.
  void sendKeyTap(int hidUsage, {int modifiers = KeyModifiers.none}) {
    final combined = _stickyModifiers | modifiers;
    sendInput(KeyCodeEvent(hidUsage: hidUsage, down: true, modifiers: combined));
    sendInput(
      KeyCodeEvent(hidUsage: hidUsage, down: false, modifiers: combined),
    );
    if (_stickyModifiers != KeyModifiers.none) {
      _stickyModifiers = KeyModifiers.none;
      notifyListeners();
    }
  }

  /// Sends a remote input event when in [ScreenMode.control] and allowed.
  void sendInput(ScreenInputEvent event) {
    if (_disposed || _channel == null) return;
    if (_mode != ScreenMode.control || !_canControl) return;
    if (event is PointerMoveAbsEvent) {
      _lastTouchX = event.x.clamp(0.0, 1.0);
      _lastTouchY = event.y.clamp(0.0, 1.0);
    } else if (event is PointerButtonEvent && event.x >= 0 && event.y >= 0) {
      _lastTouchX = event.x.clamp(0.0, 1.0);
      _lastTouchY = event.y.clamp(0.0, 1.0);
    }
    _coalescer?.add(event);
  }

  /// Convenience helper for clicking at the current cursor location (trackpad
  /// mode passes `x: -1, y: -1` so the host clicks where the cursor already is).
  void clickAtCursor(
    ScreenPointerButton button, {
    int count = 1,
  }) {
    final displayId = _activeDisplayId ?? 0;
    for (var i = 0; i < count; i++) {
      sendInput(
        PointerButtonEvent(
          displayId: displayId,
          button: button,
          down: true,
          x: -1,
          y: -1,
        ),
      );
      sendInput(
        PointerButtonEvent(
          displayId: displayId,
          button: button,
          down: false,
          x: -1,
          y: -1,
        ),
      );
    }
  }

  void _emitInputEvent(ScreenInputEvent event) {
    _sendPacket(InputEventPacket(event: event));
  }

  void _sendPacket(ScreenPacket packet) {
    final channel = _channel;
    if (_disposed || channel == null || channel.isClosed) return;
    final bytes = ScreenProtocol.encode(packet);
    unawaited(channel.sendRaw(bytes).catchError((Object _) {}));
  }

  Future<String> readDesktopClipboard() => link.readScreenClipboard();

  Future<bool> writeDesktopClipboard(String text, {bool paste = false}) =>
      link.writeScreenClipboard(text, paste: paste);

  Future<bool> startPip({bool autoOnBackground = false}) async {
    final id = _viewer.viewerId;
    if (_disposed || id == null || !_pipSupported) return false;
    final ok = await _viewer.startPip(id, autoOnBackground: autoOnBackground);
    if (ok && !_disposed) {
      _pipActive = true;
      notifyListeners();
    }
    return ok;
  }

  Future<void> stopPip() async {
    final id = _viewer.viewerId;
    if (_disposed || id == null) return;
    await _viewer.stopPip(id);
    if (!_disposed) {
      _pipActive = false;
      notifyListeners();
    }
  }

  Future<void> setPipAutoOnBackground(bool enabled) async {
    if (_disposed) return;
    _pipAutoOnBackground = enabled;
    final id = _viewer.viewerId;
    if (id != null && _pipSupported) {
      await _viewer.setPipAutoOnBackground(id, enabled);
    }
    notifyListeners();
  }

  void _setError(String code, String message) {
    _errorCode = code;
    _errorMessage = message;
    _phase = RemoteScreenPhase.error;
    notifyListeners();
  }

  Future<void> _teardownChannel() async {
    _coalescer?.dispose();
    _coalescer = null;
    final sub = _incomingSub;
    _incomingSub = null;
    await sub?.cancel();
    final ch = _channel;
    _channel = null;
    if (ch != null && !ch.isClosed) {
      await ch.close();
    }
  }

  @override
  void dispose() {
    if (_disposed) return;
    _disposed = true;
    _connectGen++;
    _reconnectTimer?.cancel();
    _reconnectTimer = null;
    link.removeListener(_onLinkChanged);
    unawaited(_teardownChannel());
    unawaited(_pipSub?.cancel());
    if (_ownsViewer) {
      unawaited(_viewer.dispose());
    }
    super.dispose();
  }
}
