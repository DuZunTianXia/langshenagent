import 'dart:async';

import 'package:bao_link/bao_link.dart';
import 'package:bao_screen/bao_screen.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../link/phone_link.dart';
import '../link/remote_screen_controller.dart';
import 'md/md_theme.dart';

/// Consistent AppBar action button to open [RemoteScreenPage] (or toggle an
/// inline preview when [onToggleInline] is provided).
class RemoteScreenActionButton extends StatelessWidget {
  const RemoteScreenActionButton({
    super.key,
    required this.link,
    this.active = false,
    this.onToggleInline,
  });

  final PhoneLink link;

  /// Highlights the icon in green while an inline preview is open.
  final bool active;

  /// If provided (e.g. in [ChatPage]), tapping toggles the inline top preview
  /// instead of pushing full-screen immediately.
  final VoidCallback? onToggleInline;

  @override
  Widget build(BuildContext context) {
    return ListenableBuilder(
      listenable: link,
      builder: (context, _) {
        final online = link.phase == PhonePhase.online;
        final screenEnabled = link.state?.screen?.enabled ?? false;
        return IconButton(
          tooltip: active ? '收起远程屏幕' : '远程屏幕',
          icon: Badge(
            isLabelVisible: !active && online && screenEnabled,
            smallSize: 7,
            child: Icon(
              Icons.desktop_windows_outlined,
              color: active ? AppColors.accent : null,
            ),
          ),
          onPressed: online
              ? () {
                  if (onToggleInline != null) {
                    onToggleInline!();
                  } else {
                    Navigator.of(context).push(
                      MaterialPageRoute(
                        builder: (_) => RemoteScreenPage(link: link),
                      ),
                    );
                  }
                }
              : null,
        );
      },
    );
  }
}

/// Compact live remote screen preview embedded at the top of [ChatPage] so
/// users can watch the desktop while chatting, then tap expand (`↗↙`) for
/// full-screen control or collapse (`^`) to hide it.
class InlineScreenPreview extends StatefulWidget {
  const InlineScreenPreview({
    super.key,
    required this.link,
    required this.onExpand,
    required this.onClose,
    this.controller,
  });

  final PhoneLink link;
  final VoidCallback onExpand;
  final VoidCallback onClose;
  final RemoteScreenController? controller;

  @override
  State<InlineScreenPreview> createState() => _InlineScreenPreviewState();
}

class _InlineScreenPreviewState extends State<InlineScreenPreview> {
  late final RemoteScreenController _controller;
  late final bool _ownsController;

  @override
  void initState() {
    super.initState();
    _ownsController = widget.controller == null;
    _controller =
        widget.controller ?? RemoteScreenController(link: widget.link);
    unawaited(_controller.connect(initialMode: ScreenMode.preview));
  }

  @override
  void dispose() {
    if (_ownsController) {
      _controller.dispose();
    }
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final screenW = MediaQuery.sizeOf(context).width;
    final previewH = (screenW * 9 / 16).clamp(160.0, 240.0);

    return ListenableBuilder(
      listenable: _controller,
      builder: (context, _) {
        final phase = _controller.phase;
        final textureId = _controller.textureId;
        final w = _controller.videoWidth;
        final h = _controller.videoHeight;
        final aspect = (w > 0 && h > 0) ? w / h : 16 / 9;

        return Container(
          width: double.infinity,
          height: previewH,
          color: Colors.black,
          child: Stack(
            children: [
              Positioned.fill(
                child: switch (phase) {
                  RemoteScreenPhase.streaming when textureId != null =>
                    GestureDetector(
                      onDoubleTap: widget.onExpand,
                      child: Center(
                        child: AspectRatio(
                          aspectRatio: aspect,
                          child: Texture(textureId: textureId),
                        ),
                      ),
                    ),
                  RemoteScreenPhase.error || RemoteScreenPhase.closed => Center(
                    child: Padding(
                      padding: const EdgeInsets.symmetric(horizontal: 20),
                      child: Column(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          Text(
                            _friendlyScreenError(
                              _controller.errorCode,
                              _controller.errorMessage,
                            ),
                            textAlign: TextAlign.center,
                            style: const TextStyle(
                              color: Colors.white70,
                              fontSize: 12.5,
                            ),
                          ),
                          const SizedBox(height: 8),
                          TextButton.icon(
                            onPressed: () => unawaited(
                              _controller.connect(
                                initialMode: ScreenMode.preview,
                              ),
                            ),
                            icon: const Icon(
                              Icons.refresh,
                              size: 16,
                              color: Colors.white,
                            ),
                            label: const Text(
                              '重试',
                              style: TextStyle(color: Colors.white),
                            ),
                          ),
                        ],
                      ),
                    ),
                  ),
                  _ => const Center(
                    child: SizedBox(
                      width: 24,
                      height: 24,
                      child: CircularProgressIndicator(
                        strokeWidth: 2.2,
                        color: Colors.white70,
                      ),
                    ),
                  ),
                },
              ),
              // Top-right circular overlay buttons: Expand + Collapse
              Positioned(
                top: 8,
                right: 10,
                child: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    _CircleOverlayButton(
                      icon: Icons.open_in_full_rounded,
                      tooltip: '全屏控制',
                      onTap: widget.onExpand,
                    ),
                    const SizedBox(width: 8),
                    _CircleOverlayButton(
                      icon: Icons.keyboard_arrow_up_rounded,
                      tooltip: '收起预览',
                      onTap: widget.onClose,
                    ),
                  ],
                ),
              ),
            ],
          ),
        );
      },
    );
  }
}

class _CircleOverlayButton extends StatelessWidget {
  const _CircleOverlayButton({
    required this.icon,
    required this.tooltip,
    required this.onTap,
  });

  final IconData icon;
  final String tooltip;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    return Tooltip(
      message: tooltip,
      child: Material(
        color: const Color(0xB8181B22),
        shape: const CircleBorder(
          side: BorderSide(color: Color(0x33FFFFFF), width: 0.8),
        ),
        child: InkWell(
          customBorder: const CircleBorder(),
          onTap: onTap,
          child: SizedBox(
            width: 34,
            height: 34,
            child: Icon(icon, size: 18, color: Colors.white),
          ),
        ),
      ),
    );
  }
}

String _friendlyScreenError(String? code, String? message) => switch (code) {
  'disabled' => '电脑端未开启「允许已配对设备查看屏幕」\n请在电脑端「设置 → 手机连接」中开启。',
  'permissionRequired' => '电脑端缺少屏幕录制权限，请在电脑系统设置中授权后重试。',
  'unknown' => '电脑端版本暂不支持远程屏幕功能，请先更新电脑端。',
  'disconnected' => '与电脑的连接已断开，请确认电脑在线后重试。',
  _ => (message == null || message.isEmpty) ? '远程屏幕连接失败' : message,
};

/// Full-screen remote desktop preview and control page for a paired computer.
class RemoteScreenPage extends StatefulWidget {
  const RemoteScreenPage({
    super.key,
    required this.link,
    this.initialMode = ScreenMode.control,
    this.controller,
  });

  final PhoneLink link;

  /// Initial stream mode when opening full-screen (defaults to [ScreenMode.control]
  /// and automatically falls back to preview if desktop has control disabled).
  final ScreenMode initialMode;

  /// Optional injected controller for testing.
  final RemoteScreenController? controller;

  @override
  State<RemoteScreenPage> createState() => _RemoteScreenPageState();
}

class _RemoteScreenPageState extends State<RemoteScreenPage>
    with WidgetsBindingObserver {
  static const _hudBg = Color(0xE015181F);
  static const _hudBorder = Color(0x28FFFFFF);
  static const _accent = Color(0xFF10B981);
  static const _keyBg = Color(0xFF222630);

  late final RemoteScreenController _controller;
  late final bool _ownsController;

  final TransformationController _transform = TransformationController();
  final TextEditingController _textInput = TextEditingController();
  final FocusNode _textFocus = FocusNode();
  final FocusNode _hwKeyFocus = FocusNode();

  bool _showTopBar = true;
  bool _showVirtualMouse = true;
  bool _showTextInput = false;
  bool _showFnKeys = false;
  bool _landscape = false;
  final double _trackpadSensitivity = 1.4;
  double _currentScale = 1.0;

  /// Floating virtual mouse position (relative to Stack top-left; initialized
  /// lazily to bottom-right once viewport size is known).
  Offset? _mouseOffset;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _ownsController = widget.controller == null;
    _controller =
        widget.controller ?? RemoteScreenController(link: widget.link);
    _transform.addListener(_onTransformChanged);
    unawaited(_controller.connect(initialMode: widget.initialMode));
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _transform.removeListener(_onTransformChanged);
    _transform.dispose();
    _textInput.dispose();
    _textFocus.dispose();
    _hwKeyFocus.dispose();
    _restoreSystemUi();
    if (_ownsController) {
      _controller.dispose();
    }
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed &&
        _controller.phase == RemoteScreenPhase.streaming) {
      _controller.requestKeyframe();
    }
  }

  void _onTransformChanged() {
    final scale = _transform.value.getMaxScaleOnAxis();
    if ((scale - _currentScale).abs() > 0.02) {
      setState(() => _currentScale = scale);
    }
  }

  void _resetZoom() {
    _transform.value = Matrix4.identity();
  }

  void _toggleTopBar() {
    final next = !_showTopBar;
    setState(() => _showTopBar = next);
    if (!next) {
      unawaited(
        SystemChrome.setEnabledSystemUIMode(SystemUiMode.immersiveSticky),
      );
    } else {
      unawaited(SystemChrome.setEnabledSystemUIMode(SystemUiMode.edgeToEdge));
    }
  }

  void _setLandscape(bool value) {
    if (_landscape == value) return;
    setState(() {
      _landscape = value;
      _mouseOffset = null; // Re-anchor cleanly after rotation.
    });
    if (value) {
      unawaited(
        SystemChrome.setPreferredOrientations([
          DeviceOrientation.landscapeLeft,
          DeviceOrientation.landscapeRight,
        ]),
      );
    } else {
      unawaited(SystemChrome.setPreferredOrientations(const []));
    }
  }

  void _restoreSystemUi() {
    unawaited(SystemChrome.setEnabledSystemUIMode(SystemUiMode.edgeToEdge));
    unawaited(SystemChrome.setPreferredOrientations(const []));
  }

  KeyEventResult _handleHardwareKey(FocusNode node, KeyEvent event) {
    if (!_controller.isControlling) return KeyEventResult.ignored;
    if (_textFocus.hasFocus) return KeyEventResult.ignored;
    final down = event is KeyDownEvent || event is KeyRepeatEvent;
    final up = event is KeyUpEvent;
    if (!down && !up) return KeyEventResult.ignored;

    final hid =
        HidKeys.fromPhysicalKey(event.physicalKey) ??
        HidKeys.fromLogicalKey(event.logicalKey);
    if (hid == null) return KeyEventResult.ignored;

    var mods = _controller.stickyModifiers;
    final pressed = HardwareKeyboard.instance.logicalKeysPressed;
    if (pressed.contains(LogicalKeyboardKey.controlLeft) ||
        pressed.contains(LogicalKeyboardKey.controlRight)) {
      mods |= KeyModifiers.ctrl;
    }
    if (pressed.contains(LogicalKeyboardKey.shiftLeft) ||
        pressed.contains(LogicalKeyboardKey.shiftRight)) {
      mods |= KeyModifiers.shift;
    }
    if (pressed.contains(LogicalKeyboardKey.altLeft) ||
        pressed.contains(LogicalKeyboardKey.altRight)) {
      mods |= KeyModifiers.alt;
    }
    if (pressed.contains(LogicalKeyboardKey.metaLeft) ||
        pressed.contains(LogicalKeyboardKey.metaRight)) {
      mods |= KeyModifiers.meta;
    }

    _controller.sendInput(
      KeyCodeEvent(hidUsage: hid, down: down, modifiers: mods),
    );
    return KeyEventResult.handled;
  }

  String _activeDisplayTitle() {
    final activeId = _controller.activeDisplayId;
    for (final d in _controller.displays) {
      if (d.id == activeId && d.name.isNotEmpty) return d.name;
    }
    return widget.link.computer.name.isEmpty
        ? '远程屏幕'
        : widget.link.computer.name;
  }

  @override
  Widget build(BuildContext context) {
    final safePad = MediaQuery.paddingOf(context);
    final size = MediaQuery.sizeOf(context);
    final keyboardInset = MediaQuery.viewInsetsOf(context).bottom;
    final isLandscapeLayout = size.width > size.height;

    return Theme(
      data: ThemeData(
        brightness: Brightness.dark,
        useMaterial3: true,
        colorScheme: const ColorScheme.dark(
          primary: _accent,
          surface: Color(0xFF141820),
          onSurface: Color(0xFFF3F4F6),
        ),
        scaffoldBackgroundColor: Colors.black,
      ),
      child: ListenableBuilder(
        listenable: _controller,
        builder: (context, _) {
          final phase = _controller.phase;
          final isControl = _controller.isControlling;
          final streaming = phase == RemoteScreenPhase.streaming;

          // Default floating virtual mouse anchor (bottom-right above key strip)
          const mouseW = _FloatingVirtualMouse.width;
          const mouseH = _FloatingVirtualMouse.height;
          final maxX = (size.width - mouseW - safePad.right - 8).clamp(
            8.0,
            double.infinity,
          );
          final maxY =
              (size.height - mouseH - safePad.bottom - 76 - keyboardInset)
                  .clamp(safePad.top + 56, double.infinity);
          final mousePos =
              _mouseOffset ??
              Offset(maxX - 8, (maxY - 12).clamp(safePad.top + 56, maxY));
          final clampedMouse = Offset(
            mousePos.dx.clamp(safePad.left + 8, maxX),
            mousePos.dy.clamp(safePad.top + 56, maxY),
          );

          return Focus(
            focusNode: _hwKeyFocus,
            autofocus: true,
            onKeyEvent: _handleHardwareKey,
            child: Scaffold(
              backgroundColor: Colors.black,
              resizeToAvoidBottomInset: true,
              body: Stack(
                children: [
                  // 1. Edge-to-edge video canvas
                  Positioned.fill(
                    child: _buildBody(phase, isControl),
                  ),

                  // 2. Clean Top Pill Bar (matches official BaoCode mobile UI)
                  if (_showTopBar && !(isLandscapeLayout && keyboardInset > 80))
                    Positioned(
                      top: safePad.top + 8,
                      left: safePad.left + 12,
                      right: safePad.right + 12,
                      child: _buildTopPill(context, streaming, isControl),
                    ),

                  // 3. Collapsed Top Bar Restore Button
                  if (!_showTopBar)
                    Positioned(
                      top: safePad.top + 8,
                      right: safePad.right + 12,
                      child: _CircleOverlayButton(
                        icon: Icons.keyboard_arrow_down_rounded,
                        tooltip: '展开顶部栏',
                        onTap: _toggleTopBar,
                      ),
                    ),

                  // 4. Status banners (locked / local input yield / zoom reset)
                  if (streaming &&
                      (_controller.locked || _controller.localInputActive))
                    Positioned(
                      top: safePad.top + (_showTopBar ? 62 : 12),
                      left: 16,
                      right: 16,
                      child: Column(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          if (_controller.locked)
                            const _StatusPill(
                              color: Color(0xE6B91C1C),
                              icon: Icons.lock_outline,
                              text: '电脑已锁屏',
                            ),
                          if (_controller.localInputActive && isControl) ...[
                            if (_controller.locked) const SizedBox(height: 6),
                            const _StatusPill(
                              color: Color(0xE6B45309),
                              icon: Icons.mouse_outlined,
                              text: '电脑端正在操作，已暂停远程输入',
                            ),
                          ],
                        ],
                      ),
                    ),

                  if (streaming && _currentScale > 1.05)
                    Positioned(
                      top: safePad.top + (_showTopBar ? 62 : 12),
                      left: safePad.left + 14,
                      child: _HudPillButton(
                        icon: Icons.zoom_out_map,
                        label: '${_currentScale.toStringAsFixed(1)}× 重置',
                        onTap: _resetZoom,
                      ),
                    ),

                  // 5. Draggable Floating Virtual Mouse (in Control mode)
                  if (streaming &&
                      isControl &&
                      _showVirtualMouse &&
                      keyboardInset < 80)
                    Positioned(
                      left: clampedMouse.dx,
                      top: clampedMouse.dy,
                      child: _FloatingVirtualMouse(
                        controller: _controller,
                        sensitivity: _trackpadSensitivity,
                        onReposition: (delta) {
                          setState(() {
                            _mouseOffset = Offset(
                              (clampedMouse.dx + delta.dx)
                                  .clamp(safePad.left + 8, maxX),
                              (clampedMouse.dy + delta.dy)
                                  .clamp(safePad.top + 56, maxY),
                            );
                          });
                        },
                      ),
                    ),

                  // 6. Bottom Shortcut Strip & Optional Text Input
                  if (streaming && isControl)
                    Positioned(
                      left: 0,
                      right: 0,
                      bottom: 0,
                      child: SafeArea(
                        top: false,
                        child: _buildBottomKeyBar(),
                      ),
                    ),
                ],
              ),
            ),
          );
        },
      ),
    );
  }

  Widget _buildTopPill(BuildContext context, bool streaming, bool isControl) {
    final title = _activeDisplayTitle();
    return Container(
      height: 44,
      padding: const EdgeInsets.symmetric(horizontal: 6),
      decoration: BoxDecoration(
        color: _hudBg,
        borderRadius: BorderRadius.circular(22),
        border: Border.all(color: _hudBorder),
      ),
      child: Row(
        children: [
          _HudIconButton(
            icon: Icons.chevron_left_rounded,
            size: 24,
            tooltip: '返回',
            onTap: () => Navigator.of(context).maybePop(),
          ),
          const SizedBox(width: 2),
          Container(
            width: 8,
            height: 8,
            decoration: BoxDecoration(
              color: streaming ? _accent : Colors.amber,
              shape: BoxShape.circle,
            ),
          ),
          const SizedBox(width: 8),
          Expanded(
            child: GestureDetector(
              onTap: _controller.displays.length > 1
                  ? () => _openDisplaySheet(context)
                  : null,
              child: Row(
                children: [
                  Flexible(
                    child: Text(
                      title,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: const TextStyle(
                        color: Colors.white,
                        fontSize: 15,
                        fontWeight: FontWeight.w500,
                      ),
                    ),
                  ),
                  if (_controller.displays.length > 1)
                    const Icon(
                      Icons.arrow_drop_down,
                      size: 18,
                      color: Colors.white60,
                    ),
                ],
              ),
            ),
          ),
          if (streaming && isControl)
            _HudIconButton(
              icon: Icons.keyboard_outlined,
              size: 20,
              color: _showTextInput ? _accent : Colors.white,
              tooltip: '文字输入',
              onTap: () {
                final next = !_showTextInput;
                setState(() => _showTextInput = next);
                if (next) {
                  _textFocus.requestFocus();
                } else {
                  _textFocus.unfocus();
                }
              },
            ),
          _HudIconButton(
            icon: Icons.more_horiz_rounded,
            size: 22,
            tooltip: '远程控制选项',
            onTap: () => _openOptionsSheet(context),
          ),
          _HudIconButton(
            icon: Icons.keyboard_arrow_up_rounded,
            size: 22,
            tooltip: '收起顶部栏',
            onTap: _toggleTopBar,
          ),
        ],
      ),
    );
  }

  Widget _buildBottomKeyBar() {
    final mods = _controller.stickyModifiers;
    const primaryStrip = <(String, int?, int?)>[
      ('Esc', HidKeys.escape, null),
      ('Tab', HidKeys.tab, null),
      ('Ctrl', null, KeyModifiers.ctrl),
      ('Alt', null, KeyModifiers.alt),
      ('Shift', null, KeyModifiers.shift),
      ('Cmd', null, KeyModifiers.meta),
      ('Enter', HidKeys.enter, null),
      ('退格', HidKeys.backspace, null),
      ('Del', HidKeys.delete, null),
      ('↑', HidKeys.arrowUp, null),
      ('↓', HidKeys.arrowDown, null),
      ('←', HidKeys.arrowLeft, null),
      ('→', HidKeys.arrowRight, null),
    ];

    const fnStrip = <(String, int)>[
      ('Home', HidKeys.home),
      ('End', HidKeys.end),
      ('PgUp', HidKeys.pageUp),
      ('PgDn', HidKeys.pageDown),
      ('F1', HidKeys.f1),
      ('F2', HidKeys.f2),
      ('F3', HidKeys.f3),
      ('F4', HidKeys.f4),
      ('F5', HidKeys.f5),
      ('F6', HidKeys.f6),
      ('F7', HidKeys.f7),
      ('F8', HidKeys.f8),
      ('F9', HidKeys.f9),
      ('F10', HidKeys.f10),
      ('F11', HidKeys.f11),
      ('F12', HidKeys.f12),
    ];

    return Container(
      padding: const EdgeInsets.fromLTRB(10, 6, 10, 8),
      decoration: const BoxDecoration(
        color: Color(0xEB0E1015),
        border: Border(top: BorderSide(color: _hudBorder)),
      ),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          if (_showTextInput) ...[
            Row(
              children: [
                Expanded(
                  child: SizedBox(
                    height: 36,
                    child: TextField(
                      controller: _textInput,
                      focusNode: _textFocus,
                      style: const TextStyle(color: Colors.white, fontSize: 13.5),
                      cursorColor: _accent,
                      decoration: InputDecoration(
                        hintText: mods != KeyModifiers.none
                            ? '已选修饰键：输入字母发送组合键…'
                            : '输入文字发送到电脑…',
                        hintStyle: const TextStyle(
                          color: Color(0xFF7B8494),
                          fontSize: 13,
                        ),
                        isDense: true,
                        contentPadding: const EdgeInsets.symmetric(
                          horizontal: 12,
                          vertical: 8,
                        ),
                        filled: true,
                        fillColor: _keyBg,
                        border: OutlineInputBorder(
                          borderRadius: BorderRadius.circular(10),
                          borderSide: const BorderSide(color: _hudBorder),
                        ),
                        enabledBorder: OutlineInputBorder(
                          borderRadius: BorderRadius.circular(10),
                          borderSide: const BorderSide(color: _hudBorder),
                        ),
                        focusedBorder: OutlineInputBorder(
                          borderRadius: BorderRadius.circular(10),
                          borderSide: const BorderSide(color: _accent),
                        ),
                      ),
                      textInputAction: TextInputAction.send,
                      onSubmitted: (_) => _sendTypedText(),
                    ),
                  ),
                ),
                const SizedBox(width: 6),
                SizedBox(
                  height: 36,
                  child: FilledButton(
                    style: FilledButton.styleFrom(
                      backgroundColor: _accent,
                      foregroundColor: Colors.white,
                      padding: const EdgeInsets.symmetric(horizontal: 14),
                      shape: RoundedRectangleBorder(
                        borderRadius: BorderRadius.circular(10),
                      ),
                    ),
                    onPressed: _sendTypedText,
                    child: const Text('发送', style: TextStyle(fontSize: 13)),
                  ),
                ),
                const SizedBox(width: 4),
                _HudIconButton(
                  icon: Icons.keyboard_hide_outlined,
                  tooltip: '收起输入',
                  onTap: () {
                    _textFocus.unfocus();
                    setState(() => _showTextInput = false);
                  },
                ),
              ],
            ),
            const SizedBox(height: 6),
          ],
          SizedBox(
            height: 36,
            child: ListView(
              scrollDirection: Axis.horizontal,
              children: [
                if (!_showFnKeys)
                  for (final (label, hid, modBit) in primaryStrip) ...[
                    _KeyCap(
                      label: label,
                      minWidth: 50,
                      height: 34,
                      active: modBit != null && (mods & modBit) != 0,
                      onTap: () {
                        if (modBit != null) {
                          _controller.toggleStickyModifier(modBit);
                        } else if (hid != null) {
                          _controller.sendKeyTap(hid);
                        }
                      },
                    ),
                    const SizedBox(width: 6),
                  ]
                else
                  for (final (label, hid) in fnStrip) ...[
                    _KeyCap(
                      label: label,
                      minWidth: 46,
                      height: 34,
                      onTap: () => _controller.sendKeyTap(hid),
                    ),
                    const SizedBox(width: 6),
                  ],
                _KeyCap(
                  label: _showFnKeys ? '常用' : 'Fn',
                  minWidth: 46,
                  height: 34,
                  active: _showFnKeys,
                  onTap: () => setState(() => _showFnKeys = !_showFnKeys),
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildBody(RemoteScreenPhase phase, bool isControl) {
    return switch (phase) {
      RemoteScreenPhase.idle || RemoteScreenPhase.connecting => const Center(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            CircularProgressIndicator(color: _accent),
            SizedBox(height: 12),
            Text(
              '正在连接远程桌面…',
              style: TextStyle(color: Color(0xFFB0B7C3), fontSize: 14),
            ),
          ],
        ),
      ),
      RemoteScreenPhase.error => _ErrorView(
        code: _controller.errorCode,
        message: _controller.errorMessage,
        onRetry: () => unawaited(_controller.connect()),
      ),
      RemoteScreenPhase.closed => _ErrorView(
        code: 'closed',
        message: '远程屏幕连接已断开',
        onRetry: () => unawaited(_controller.connect()),
      ),
      RemoteScreenPhase.streaming => _buildVideoViewport(isControl),
    };
  }

  Widget _buildVideoViewport(bool isControl) {
    final textureId = _controller.textureId;
    if (textureId == null) {
      return const Center(
        child: CircularProgressIndicator(color: _accent),
      );
    }
    final width = _controller.videoWidth;
    final height = _controller.videoHeight;
    final aspectRatio = (width > 0 && height > 0) ? width / height : 16 / 9;

    final video = AspectRatio(
      aspectRatio: aspectRatio,
      child: isControl
          ? _RemoteInputSurface(
              controller: _controller,
              onTwoFingerZoom: _applyPinchZoom,
              child: Texture(textureId: textureId),
            )
          : Texture(textureId: textureId),
    );

    return InteractiveViewer(
      transformationController: _transform,
      minScale: 1.0,
      maxScale: 6.0,
      panEnabled: !isControl,
      scaleEnabled: !isControl,
      child: Center(child: video),
    );
  }

  void _applyPinchZoom(double scaleDelta, Offset focalPointDelta) {
    final current = _transform.value.clone();
    final curScale = current.getMaxScaleOnAxis();
    final nextScale = (curScale * scaleDelta).clamp(1.0, 6.0);
    final ratio = nextScale / curScale;
    final next = Matrix4.identity()
      ..translateByDouble(focalPointDelta.dx, focalPointDelta.dy, 0, 1)
      ..scaleByDouble(ratio, ratio, 1, 1);
    _transform.value = next.multiplied(current);
  }

  void _sendTypedText() {
    final text = _textInput.text;
    if (text.isEmpty) return;
    if (_controller.stickyModifiers != KeyModifiers.none && text.length == 1) {
      final hid = _asciiCharToHid(text);
      if (hid != null) {
        _controller.sendKeyTap(hid);
        _textInput.clear();
        return;
      }
    }
    _controller.sendInput(UnicodeTextEvent(text: text));
    _textInput.clear();
  }

  static int? _asciiCharToHid(String ch) {
    final lower = ch.toLowerCase();
    final code = lower.codeUnitAt(0);
    if (code >= 0x61 && code <= 0x7A) {
      return HidKeys.a + (code - 0x61);
    }
    if (code >= 0x31 && code <= 0x39) {
      return HidKeys.digit1 + (code - 0x31);
    }
    if (code == 0x30) return HidKeys.digit0;
    return switch (lower) {
      ' ' => HidKeys.space,
      '-' => HidKeys.minus,
      '=' => HidKeys.equal,
      '[' => HidKeys.bracketLeft,
      ']' => HidKeys.bracketRight,
      '\\' => HidKeys.backslash,
      ';' => HidKeys.semicolon,
      "'" => HidKeys.quote,
      '`' => HidKeys.backquote,
      ',' => HidKeys.comma,
      '.' => HidKeys.period,
      '/' => HidKeys.slash,
      _ => null,
    };
  }

  /// Official-style "远程控制选项" sheet (quality, FPS, landscape lock,
  /// virtual mouse, clipboard, and connection status).
  Future<void> _openOptionsSheet(BuildContext context) async {
    const fpsOptions = <int?>[null, 15, 24, 30, 60, 90, 120];
    final messenger = ScaffoldMessenger.of(context);

    await showModalBottomSheet<void>(
      context: context,
      backgroundColor: const Color(0xFF181B22),
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(22)),
      ),
      isScrollControlled: true,
      builder: (sheetCtx) => StatefulBuilder(
        builder: (sheetCtx, setSheetState) {
          final currentQuality = _controller.quality;
          final stats = _controller.stats;
          final pathLabel = switch (widget.link.path.kind) {
            LinkPathKind.lan => '局域网',
            LinkPathKind.direct => '直连',
            LinkPathKind.relay => '中继',
            LinkPathKind.none => '离线',
          };
          final statusLine = [
            pathLabel,
            if (stats?.rttMs != null) '${stats!.rttMs} 毫秒',
            if (stats != null) '${stats.fps.round()} fps',
            if (stats != null && stats.width > 0)
              '${stats.width}×${stats.height}',
          ].join(' · ');

          return SafeArea(
            top: false,
            child: SingleChildScrollView(
              padding: const EdgeInsets.fromLTRB(20, 16, 20, 20),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Row(
                    children: [
                      const Text(
                        '远程控制选项',
                        style: TextStyle(
                          color: Colors.white,
                          fontSize: 17,
                          fontWeight: FontWeight.w600,
                        ),
                      ),
                      const Spacer(),
                      IconButton(
                        visualDensity: VisualDensity.compact,
                        icon: const Icon(Icons.close, color: Colors.white70),
                        onPressed: () => Navigator.pop(sheetCtx),
                      ),
                    ],
                  ),
                  const SizedBox(height: 10),
                  const Text(
                    '画质',
                    style: TextStyle(color: Color(0xFF9CA3AF), fontSize: 12.5),
                  ),
                  const SizedBox(height: 8),
                  for (final q in RemoteScreenQuality.values) ...[
                    InkWell(
                      borderRadius: BorderRadius.circular(12),
                      onTap: () {
                        _controller.setQuality(q);
                        setSheetState(() {});
                      },
                      child: Container(
                        padding: const EdgeInsets.symmetric(
                          horizontal: 14,
                          vertical: 11,
                        ),
                        decoration: BoxDecoration(
                          color: q == currentQuality
                              ? const Color(0xFF252A35)
                              : Colors.transparent,
                          borderRadius: BorderRadius.circular(12),
                        ),
                        child: Row(
                          children: [
                            Icon(
                              Icons.speed_rounded,
                              size: 19,
                              color: q == currentQuality
                                  ? Colors.white
                                  : Colors.white60,
                            ),
                            const SizedBox(width: 12),
                            Text(
                              q.label,
                              style: TextStyle(
                                color: Colors.white,
                                fontSize: 14.5,
                                fontWeight: q == currentQuality
                                    ? FontWeight.w600
                                    : FontWeight.w400,
                              ),
                            ),
                            const Spacer(),
                            if (q == currentQuality)
                              const Icon(
                                Icons.check_rounded,
                                color: _accent,
                                size: 20,
                              ),
                          ],
                        ),
                      ),
                    ),
                  ],
                  const SizedBox(height: 12),
                  const Text(
                    '目标帧率',
                    style: TextStyle(color: Color(0xFF9CA3AF), fontSize: 12.5),
                  ),
                  const SizedBox(height: 8),
                  Wrap(
                    spacing: 8,
                    runSpacing: 8,
                    children: [
                      for (final fps in fpsOptions)
                        _KeyCap(
                          label: fps == null ? '自动' : '$fps fps',
                          minWidth: 58,
                          active: _controller.targetFps == fps,
                          onTap: () {
                            _controller.setTargetFps(fps);
                            setSheetState(() {});
                          },
                        ),
                    ],
                  ),
                  const Divider(color: Colors.white12, height: 24),
                  SwitchListTile(
                    contentPadding: EdgeInsets.zero,
                    secondary: const Icon(
                      Icons.stay_current_landscape,
                      color: Colors.white70,
                    ),
                    title: const Text(
                      '锁定横屏',
                      style: TextStyle(color: Colors.white, fontSize: 14.5),
                    ),
                    subtitle: const Text(
                      '保持横屏显示',
                      style: TextStyle(color: Color(0xFF9CA3AF), fontSize: 12),
                    ),
                    activeThumbColor: _accent,
                    value: _landscape,
                    onChanged: (v) {
                      _setLandscape(v);
                      setSheetState(() {});
                    },
                  ),
                  SwitchListTile(
                    contentPadding: EdgeInsets.zero,
                    secondary: const Icon(
                      Icons.mouse_outlined,
                      color: Colors.white70,
                    ),
                    title: const Text(
                      '悬浮虚拟鼠标',
                      style: TextStyle(color: Colors.white, fontSize: 14.5),
                    ),
                    subtitle: const Text(
                      '可拖动的左右键、滚轮与触控板',
                      style: TextStyle(color: Color(0xFF9CA3AF), fontSize: 12),
                    ),
                    activeThumbColor: _accent,
                    value: _showVirtualMouse,
                    onChanged: (v) {
                      setState(() => _showVirtualMouse = v);
                      setSheetState(() {});
                    },
                  ),
                  if (_controller.canControl)
                    SwitchListTile(
                      contentPadding: EdgeInsets.zero,
                      secondary: const Icon(
                        Icons.pan_tool_alt_outlined,
                        color: Colors.white70,
                      ),
                      title: const Text(
                        '远程控制模式',
                        style: TextStyle(color: Colors.white, fontSize: 14.5),
                      ),
                      subtitle: const Text(
                        '关闭后进入仅查看模式（可单指缩放平移）',
                        style: TextStyle(
                          color: Color(0xFF9CA3AF),
                          fontSize: 12,
                        ),
                      ),
                      activeThumbColor: _accent,
                      value: _controller.mode == ScreenMode.control,
                      onChanged: (v) {
                        _controller.setMode(
                          v ? ScreenMode.control : ScreenMode.preview,
                        );
                        setSheetState(() {});
                      },
                    ),
                  ListTile(
                    contentPadding: EdgeInsets.zero,
                    leading: const Icon(
                      Icons.content_copy_outlined,
                      color: Colors.white70,
                    ),
                    title: const Text(
                      '复制电脑剪贴板',
                      style: TextStyle(color: Colors.white, fontSize: 14.5),
                    ),
                    onTap: () async {
                      Navigator.pop(sheetCtx);
                      try {
                        final text = await _controller.readDesktopClipboard();
                        await Clipboard.setData(ClipboardData(text: text));
                        messenger.showSnackBar(
                          SnackBar(
                            content: Text(
                              text.isEmpty ? '电脑剪贴板为空' : '已复制电脑剪贴板内容到手机',
                            ),
                          ),
                        );
                      } on Object catch (e) {
                        messenger.showSnackBar(
                          SnackBar(content: Text('读取失败：$e')),
                        );
                      }
                    },
                  ),
                  if (_controller.canControl)
                    ListTile(
                      contentPadding: EdgeInsets.zero,
                      leading: const Icon(
                        Icons.content_paste_go_outlined,
                        color: Colors.white70,
                      ),
                      title: const Text(
                        '将手机剪贴板粘贴到电脑',
                        style: TextStyle(color: Colors.white, fontSize: 14.5),
                      ),
                      onTap: () async {
                        Navigator.pop(sheetCtx);
                        final data = await Clipboard.getData('text/plain');
                        final text = data?.text ?? '';
                        if (text.isEmpty) {
                          messenger.showSnackBar(
                            const SnackBar(content: Text('手机剪贴板为空')),
                          );
                          return;
                        }
                        await _controller.writeDesktopClipboard(
                          text,
                          paste: true,
                        );
                        messenger.showSnackBar(
                          const SnackBar(content: Text('已粘贴到电脑')),
                        );
                      },
                    ),
                  ListTile(
                    contentPadding: EdgeInsets.zero,
                    leading: const Icon(
                      Icons.refresh_rounded,
                      color: Colors.white70,
                    ),
                    title: const Text(
                      '刷新画面（请求关键帧）',
                      style: TextStyle(color: Colors.white, fontSize: 14.5),
                    ),
                    onTap: () {
                      _controller.requestKeyframe();
                      Navigator.pop(sheetCtx);
                    },
                  ),
                  if (_controller.pipSupported)
                    ListTile(
                      contentPadding: EdgeInsets.zero,
                      leading: const Icon(
                        Icons.picture_in_picture_alt_outlined,
                        color: Colors.white70,
                      ),
                      title: const Text(
                        '开启画中画',
                        style: TextStyle(color: Colors.white, fontSize: 14.5),
                      ),
                      onTap: () {
                        Navigator.pop(sheetCtx);
                        unawaited(_controller.startPip());
                      },
                    ),
                  const Divider(color: Colors.white12, height: 20),
                  const Text(
                    '连接状态',
                    style: TextStyle(color: Color(0xFF9CA3AF), fontSize: 12.5),
                  ),
                  const SizedBox(height: 8),
                  Row(
                    children: [
                      const Icon(
                        Icons.show_chart_rounded,
                        size: 20,
                        color: Colors.white54,
                      ),
                      const SizedBox(width: 12),
                      Expanded(
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Text(
                              widget.link.computer.name.isEmpty
                                  ? '电脑'
                                  : widget.link.computer.name,
                              style: const TextStyle(
                                color: Colors.white,
                                fontSize: 14,
                                fontWeight: FontWeight.w500,
                              ),
                            ),
                            const SizedBox(height: 2),
                            Text(
                              statusLine,
                              style: const TextStyle(
                                color: Color(0xFF9CA3AF),
                                fontSize: 12,
                              ),
                            ),
                          ],
                        ),
                      ),
                    ],
                  ),
                ],
              ),
            ),
          );
        },
      ),
    );
  }

  Future<void> _openDisplaySheet(BuildContext context) async {
    await showModalBottomSheet<void>(
      context: context,
      backgroundColor: const Color(0xFF181B22),
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(22)),
      ),
      builder: (sheetCtx) => SafeArea(
        top: false,
        child: Padding(
          padding: const EdgeInsets.fromLTRB(16, 14, 16, 16),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              const Text(
                '选择显示器',
                style: TextStyle(
                  color: Colors.white,
                  fontSize: 15,
                  fontWeight: FontWeight.w600,
                ),
              ),
              const SizedBox(height: 10),
              for (final d in _controller.displays)
                ListTile(
                  contentPadding: const EdgeInsets.symmetric(horizontal: 8),
                  leading: Icon(
                    d.id == _controller.activeDisplayId
                        ? Icons.check_circle
                        : Icons.monitor_outlined,
                    color: d.id == _controller.activeDisplayId
                        ? _accent
                        : Colors.white70,
                  ),
                  title: Text(
                    d.name.isEmpty ? '显示器 ${d.id}' : d.name,
                    style: const TextStyle(color: Colors.white),
                  ),
                  subtitle: Text(
                    '${d.width}×${d.height}${d.primary ? ' · 主屏' : ''}',
                    style: const TextStyle(color: Color(0xFF9CA3AF)),
                  ),
                  onTap: () {
                    _controller.selectDisplay(d.id);
                    Navigator.pop(sheetCtx);
                  },
                ),
            ],
          ),
        ),
      ),
    );
  }
}

/// Official-style floating draggable virtual mouse with L / Scroll Wheel / R
/// buttons, relative trackpad surface, and a bottom 6-dot reposition grip.
class _FloatingVirtualMouse extends StatefulWidget {
  const _FloatingVirtualMouse({
    required this.controller,
    required this.sensitivity,
    required this.onReposition,
  });

  static const double width = 134;
  static const double height = 220;

  final RemoteScreenController controller;
  final double sensitivity;
  final ValueChanged<Offset> onReposition;

  @override
  State<_FloatingVirtualMouse> createState() => _FloatingVirtualMouseState();
}

class _FloatingVirtualMouseState extends State<_FloatingVirtualMouse> {
  bool _holdingLeft = false;

  int get _displayId => widget.controller.activeDisplayId ?? 0;

  void _toggleLeftHold() {
    final next = !_holdingLeft;
    setState(() => _holdingLeft = next);
    widget.controller.sendInput(
      PointerButtonEvent(
        displayId: _displayId,
        button: ScreenPointerButton.left,
        down: next,
        x: -1,
        y: -1,
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    return Container(
      width: _FloatingVirtualMouse.width,
      height: _FloatingVirtualMouse.height,
      decoration: BoxDecoration(
        color: const Color(0xD915181F),
        borderRadius: BorderRadius.circular(28),
        border: Border.all(color: const Color(0x33FFFFFF)),
        boxShadow: const [
          BoxShadow(
            color: Colors.black54,
            blurRadius: 16,
            offset: Offset(0, 6),
          ),
        ],
      ),
      clipBehavior: Clip.antiAlias,
      child: Column(
        children: [
          // Top row: L | Scroll Wheel | R
          SizedBox(
            height: 82,
            child: Row(
              children: [
                Expanded(
                  child: GestureDetector(
                    behavior: HitTestBehavior.opaque,
                    onTap: () {
                      if (_holdingLeft) {
                        _toggleLeftHold();
                      } else {
                        widget.controller.clickAtCursor(
                          ScreenPointerButton.left,
                        );
                      }
                    },
                    onDoubleTap: () => widget.controller.clickAtCursor(
                      ScreenPointerButton.left,
                      count: 2,
                    ),
                    onLongPress: _toggleLeftHold,
                    child: Container(
                      color: _holdingLeft
                          ? const Color(0x4410B981)
                          : Colors.transparent,
                      alignment: Alignment.center,
                      child: Text(
                        _holdingLeft ? 'L●' : 'L',
                        style: TextStyle(
                          color: _holdingLeft
                              ? const Color(0xFF34D399)
                              : Colors.white,
                          fontSize: 16,
                          fontWeight: FontWeight.w600,
                        ),
                      ),
                    ),
                  ),
                ),
                // Scroll wheel
                GestureDetector(
                  behavior: HitTestBehavior.opaque,
                  onTap: () => widget.controller.clickAtCursor(
                    ScreenPointerButton.middle,
                  ),
                  onVerticalDragUpdate: (details) {
                    widget.controller.sendInput(
                      PointerScrollEvent(
                        displayId: _displayId,
                        dx: 0,
                        dy: details.delta.dy * 4.0,
                      ),
                    );
                  },
                  child: Container(
                    width: 30,
                    margin: const EdgeInsets.symmetric(vertical: 10),
                    decoration: BoxDecoration(
                      color: const Color(0xFF222630),
                      borderRadius: BorderRadius.circular(14),
                      border: Border.all(color: const Color(0x33FFFFFF)),
                    ),
                    child: Column(
                      mainAxisAlignment: MainAxisAlignment.spaceEvenly,
                      children: [
                        for (var i = 0; i < 6; i++)
                          Container(
                            width: 14,
                            height: 1.5,
                            color: Colors.white38,
                          ),
                      ],
                    ),
                  ),
                ),
                Expanded(
                  child: GestureDetector(
                    behavior: HitTestBehavior.opaque,
                    onTap: () => widget.controller.clickAtCursor(
                      ScreenPointerButton.right,
                    ),
                    child: const Center(
                      child: Text(
                        'R',
                        style: TextStyle(
                          color: Colors.white,
                          fontSize: 16,
                          fontWeight: FontWeight.w600,
                        ),
                      ),
                    ),
                  ),
                ),
              ],
            ),
          ),
          const Divider(height: 1, color: Color(0x26FFFFFF)),
          // Middle touchpad area: drag to move cursor relatively
          Expanded(
            child: GestureDetector(
              behavior: HitTestBehavior.opaque,
              onTap: () => widget.controller.clickAtCursor(
                ScreenPointerButton.left,
              ),
              onDoubleTap: () => widget.controller.clickAtCursor(
                ScreenPointerButton.left,
                count: 2,
              ),
              onPanUpdate: (details) {
                widget.controller.sendInput(
                  PointerMoveRelEvent(
                    displayId: _displayId,
                    dx: (details.delta.dx / 240.0) * widget.sensitivity,
                    dy: (details.delta.dy / 160.0) * widget.sensitivity,
                  ),
                );
              },
              child: const Center(
                child: Icon(
                  Icons.near_me_outlined,
                  size: 22,
                  color: Colors.white70,
                ),
              ),
            ),
          ),
          const Divider(height: 1, color: Color(0x26FFFFFF)),
          // Bottom 6-dot handle: drag to reposition the virtual mouse
          GestureDetector(
            behavior: HitTestBehavior.opaque,
            onPanUpdate: (details) => widget.onReposition(details.delta),
            child: const SizedBox(
              height: 30,
              width: double.infinity,
              child: Center(
                child: Icon(
                  Icons.drag_indicator_rounded,
                  size: 18,
                  color: Colors.white54,
                ),
              ),
            ),
          ),
        ],
      ),
    );
  }
}

class _KeyCap extends StatelessWidget {
  const _KeyCap({
    required this.label,
    required this.onTap,
    this.active = false,
    this.minWidth = 38,
    this.height = 30,
  });

  final String label;
  final VoidCallback onTap;
  final bool active;
  final double minWidth;
  final double height;

  @override
  Widget build(BuildContext context) {
    return Material(
      color: active ? const Color(0xFF10B981) : const Color(0xFF222630),
      borderRadius: BorderRadius.circular(10),
      child: InkWell(
        borderRadius: BorderRadius.circular(10),
        onTap: onTap,
        child: Container(
          constraints: BoxConstraints(minWidth: minWidth, minHeight: height),
          padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 4),
          alignment: Alignment.center,
          decoration: BoxDecoration(
            borderRadius: BorderRadius.circular(10),
            border: Border.all(
              color: active ? Colors.white30 : const Color(0x26FFFFFF),
            ),
          ),
          child: Text(
            label,
            style: const TextStyle(
              color: Colors.white,
              fontSize: 12.5,
              fontWeight: FontWeight.w500,
              height: 1.1,
            ),
          ),
        ),
      ),
    );
  }
}

class _HudIconButton extends StatelessWidget {
  const _HudIconButton({
    required this.icon,
    required this.tooltip,
    required this.onTap,
    this.size = 18,
    this.color = Colors.white,
  });

  final IconData icon;
  final String tooltip;
  final VoidCallback onTap;
  final double size;
  final Color color;

  @override
  Widget build(BuildContext context) {
    return Tooltip(
      message: tooltip,
      child: InkWell(
        borderRadius: BorderRadius.circular(18),
        onTap: onTap,
        child: Padding(
          padding: const EdgeInsets.all(7),
          child: Icon(icon, size: size, color: color),
        ),
      ),
    );
  }
}

class _HudPillButton extends StatelessWidget {
  const _HudPillButton({
    required this.icon,
    required this.label,
    required this.onTap,
  });

  final IconData icon;
  final String label;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    return Material(
      color: const Color(0xE015181F),
      borderRadius: BorderRadius.circular(18),
      child: InkWell(
        borderRadius: BorderRadius.circular(18),
        onTap: onTap,
        child: Container(
          padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
          decoration: BoxDecoration(
            borderRadius: BorderRadius.circular(18),
            border: Border.all(color: const Color(0x28FFFFFF)),
          ),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              Icon(icon, size: 14, color: Colors.white),
              const SizedBox(width: 5),
              Text(
                label,
                style: const TextStyle(color: Colors.white, fontSize: 12),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

class _StatusPill extends StatelessWidget {
  const _StatusPill({
    required this.color,
    required this.icon,
    required this.text,
  });

  final Color color;
  final IconData icon;
  final String text;

  @override
  Widget build(BuildContext context) {
    return Material(
      color: color,
      borderRadius: BorderRadius.circular(20),
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 5),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(icon, size: 14, color: Colors.white),
            const SizedBox(width: 6),
            Text(
              text,
              style: const TextStyle(color: Colors.white, fontSize: 12),
            ),
          ],
        ),
      ),
    );
  }
}

class _RemoteInputSurface extends StatefulWidget {
  const _RemoteInputSurface({
    required this.controller,
    required this.onTwoFingerZoom,
    required this.child,
  });

  final RemoteScreenController controller;
  final void Function(double scaleDelta, Offset focalPointDelta)
  onTwoFingerZoom;
  final Widget child;

  @override
  State<_RemoteInputSurface> createState() => _RemoteInputSurfaceState();
}

class _RemoteInputSurfaceState extends State<_RemoteInputSurface> {
  double _lastScale = 1.0;
  Offset _lastFocal = Offset.zero;

  int get _displayId => widget.controller.activeDisplayId ?? 0;

  (double, double) _normalize(BuildContext context, Offset localPosition) {
    final box = context.findRenderObject() as RenderBox?;
    if (box == null || !box.hasSize || box.size.isEmpty) return (0.5, 0.5);
    final x = (localPosition.dx / box.size.width).clamp(0.0, 1.0);
    final y = (localPosition.dy / box.size.height).clamp(0.0, 1.0);
    return (x, y);
  }

  void _clickAbs(double x, double y, ScreenPointerButton button) {
    widget.controller.sendInput(
      PointerButtonEvent(
        displayId: _displayId,
        button: button,
        down: true,
        x: x,
        y: y,
      ),
    );
    widget.controller.sendInput(
      PointerButtonEvent(
        displayId: _displayId,
        button: button,
        down: false,
        x: x,
        y: y,
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    return GestureDetector(
      behavior: HitTestBehavior.opaque,
      onTapUp: (details) {
        final (x, y) = _normalize(context, details.localPosition);
        _clickAbs(x, y, ScreenPointerButton.left);
      },
      onDoubleTapDown: (details) {
        final (x, y) = _normalize(context, details.localPosition);
        _clickAbs(x, y, ScreenPointerButton.left);
        _clickAbs(x, y, ScreenPointerButton.left);
      },
      onLongPressStart: (details) {
        final (x, y) = _normalize(context, details.localPosition);
        _clickAbs(x, y, ScreenPointerButton.right);
      },
      onScaleStart: (details) {
        _lastScale = 1.0;
        _lastFocal = details.localFocalPoint;
      },
      onScaleUpdate: (details) {
        final delta = details.localFocalPoint - _lastFocal;
        final scaleDelta = _lastScale > 0 ? details.scale / _lastScale : 1.0;
        _lastFocal = details.localFocalPoint;
        _lastScale = details.scale;

        if (details.pointerCount >= 2) {
          if ((details.scale - 1.0).abs() > 0.08) {
            widget.onTwoFingerZoom(scaleDelta, delta);
          } else if (delta.distance > 0.5) {
            widget.controller.sendInput(
              PointerScrollEvent(
                displayId: _displayId,
                dx: -delta.dx * 2.0,
                dy: -delta.dy * 2.0,
              ),
            );
          }
          return;
        }

        final (x, y) = _normalize(context, details.localFocalPoint);
        widget.controller.sendInput(
          PointerMoveAbsEvent(displayId: _displayId, x: x, y: y),
        );
      },
      child: widget.child,
    );
  }
}

class _ErrorView extends StatelessWidget {
  const _ErrorView({
    required this.code,
    required this.message,
    required this.onRetry,
  });

  final String? code;
  final String? message;
  final VoidCallback onRetry;

  @override
  Widget build(BuildContext context) {
    return Center(
      child: Padding(
        padding: const EdgeInsets.all(24),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            const Icon(
              Icons.desktop_access_disabled_outlined,
              size: 48,
              color: Colors.white54,
            ),
            const SizedBox(height: 16),
            Text(
              _friendlyScreenError(code, message),
              textAlign: TextAlign.center,
              style: const TextStyle(color: Colors.white70, fontSize: 14),
            ),
            const SizedBox(height: 20),
            FilledButton.icon(
              style: FilledButton.styleFrom(
                backgroundColor: const Color(0xFF10B981),
                foregroundColor: Colors.white,
              ),
              onPressed: onRetry,
              icon: const Icon(Icons.refresh),
              label: const Text('重试'),
            ),
          ],
        ),
      ),
    );
  }
}
