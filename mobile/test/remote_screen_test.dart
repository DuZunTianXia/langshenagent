import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:bao_link/bao_link.dart';
import 'package:bao_screen/bao_screen.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mobile/link/link_store.dart';
import 'package:mobile/link/phone_link.dart';
import 'package:mobile/link/remote_screen_controller.dart';
import 'package:mobile/ui/remote_screen_page.dart';

class _FakeViewer extends BaoScreenViewer {
  _FakeViewer() : super.base();

  final List<EncodedVideoFrame> fedFrames = [];
  bool initialized = false;
  bool _disposed = false;

  @override
  int? get viewerId => initialized ? 1 : null;

  @override
  int? get textureId => initialized ? 42 : null;

  @override
  bool get isDisposed => _disposed;

  @override
  Future<ScreenViewerHandle> initialize() async {
    initialized = true;
    return const ScreenViewerHandle(viewerId: 1, textureId: 42);
  }

  @override
  Future<void> feedFrame(EncodedVideoFrame frame) async {
    fedFrames.add(frame);
  }

  @override
  Future<void> dispose() async {
    _disposed = true;
  }
}

class _FakePhoneLink extends PhoneLink {
  _FakePhoneLink({
    required super.store,
    required this.onOpenStream,
  }) : super(
         computer: PairedComputer(
           id: 'desktop-1',
           name: 'Test Mac',
           kind: 'mac',
           system: 'macOS 26.0',
           pairedAt: DateTime(2026),
         ),
         node: () => throw UnimplementedError(),
         phoneName: 'Test Phone',
         phoneSystem: 'ios',
       );

  final Future<LinkChannel> Function({int? displayId, String? mode})
  onOpenStream;

  @override
  Future<LinkChannel> openScreenStream({
    int? displayId,
    String? mode,
    Duration timeout = const Duration(seconds: 30),
  }) => onOpenStream(displayId: displayId, mode: mode);
}

void main() {
  late Directory tempDir;
  late LinkStore store;

  setUp(() async {
    tempDir = await Directory.systemTemp.createTemp('remote_screen_test_');
    store = await LinkStore.loadFromFile(File('${tempDir.path}/link.json'));
  });

  tearDown(() async {
    if (await tempDir.exists()) {
      await tempDir.delete(recursive: true);
    }
  });

  test(
    'RemoteScreenController handles frames, quality presets, sticky modifiers, trackpad clicks, and locked status',
    () async {
      final (phoneConn, desktopConn) = MemoryLinkConnection.pair();
      final sentToDesktop = <ScreenPacket>[];

      final desktopPeerFuture = LinkPeer.connect(
        desktopConn,
        onRequest: (_, _) => null,
        onChannel: (method, params, channel) async {
          expect(method, LinkMethods.screenStream);
          channel.incoming.listen(
            (bytes) {
              sentToDesktop.add(ScreenProtocol.decode(bytes));
            },
            onError: (Object _) {},
          );
          unawaited(
            channel.sendRaw(
              ScreenProtocol.encode(
                VideoFramePacket(
                  seq: 1,
                  displayId: 1,
                  tsMs: 1000,
                  flags: EncodedVideoFrame.flagIdr,
                  width: 1280,
                  height: 720,
                  nalBytes: Uint8List.fromList([0, 0, 0, 1, 0x65, 1, 2, 3]),
                ),
              ),
            ),
          );
          unawaited(
            channel.sendRaw(
              ScreenProtocol.encode(
                const StatusJsonPacket(
                  status: ScreenHostStatus(
                    displays: [
                      ScreenDisplay(
                        id: 1,
                        name: 'Main',
                        width: 1280,
                        height: 720,
                        primary: true,
                        active: true,
                      ),
                    ],
                    activeDisplay: 1,
                    locked: true,
                    canControl: true,
                    localInputActive: false,
                    mode: ScreenMode.preview,
                  ),
                ),
              ),
            ),
          );
          return {
            'ok': true,
            'codec': 'h264',
            'canControl': true,
            'activeDisplay': 1,
            'mode': 'preview',
            'width': 1280,
            'height': 720,
            'displays': [
              const ScreenDisplay(
                id: 1,
                name: 'Main',
                width: 1280,
                height: 720,
                primary: true,
                active: true,
              ).toJson(),
            ],
          };
        },
      );
      final clientPeer = await LinkPeer.connect(phoneConn);
      final serverPeer = await desktopPeerFuture;

      final link = _FakePhoneLink(
        store: store,
        onOpenStream: ({displayId, mode}) => clientPeer.openChannel(
          LinkMethods.screenStream,
          {
            'displayId': ?displayId,
            'mode': ?mode,
          },
        ),
      );
      final viewer = _FakeViewer();
      final controller = RemoteScreenController(
        link: link,
        viewer: viewer,
        autoReconnect: false,
      );

      await controller.connect();
      await Future<void>.delayed(const Duration(milliseconds: 50));

      expect(controller.phase, RemoteScreenPhase.streaming);
      expect(controller.textureId, 42);
      expect(controller.videoWidth, 1280);
      expect(controller.videoHeight, 720);
      expect(controller.canControl, isTrue);
      expect(controller.locked, isTrue);
      expect(controller.mode, ScreenMode.preview);
      expect(viewer.fedFrames, hasLength(1));
      expect(sentToDesktop.whereType<FrameAckPacket>(), hasLength(1));

      // In preview mode, input events are ignored.
      controller.sendInput(const ShortcutEvent(shortcut: ScreenShortcut.copy));
      await Future<void>.delayed(const Duration(milliseconds: 20));
      expect(sentToDesktop.whereType<InputEventPacket>(), isEmpty);

      // Switch to control mode, set quality preset + custom FPS, use sticky modifier + HID key, and trackpad click.
      controller.setMode(ScreenMode.control);
      controller.setQuality(RemoteScreenQuality.original);
      controller.setTargetFps(60);
      controller.toggleStickyModifier(KeyModifiers.ctrl);
      expect(controller.stickyModifiers, KeyModifiers.ctrl);
      controller.sendKeyTap(HidKeys.c);
      expect(controller.stickyModifiers, KeyModifiers.none);

      controller.setInputMode(RemoteInputMode.trackpad);
      controller.clickAtCursor(ScreenPointerButton.middle);

      // Absolute pointer move tracks lastTouchX/Y for accurate drag release.
      controller.sendInput(
        const PointerMoveAbsEvent(displayId: 1, x: 0.25, y: 0.75),
      );
      expect(controller.lastTouchX, 0.25);
      expect(controller.lastTouchY, 0.75);

      await Future<void>.delayed(const Duration(milliseconds: 40));

      final configs = sentToDesktop.whereType<StreamConfigPacket>().toList();
      expect(configs.length, 3);
      expect(configs.last.config.maxWidth, 3840);
      expect(configs.last.config.fps, 60);
      expect(configs.last.config.bitrateKbps, 10000);

      final inputs = sentToDesktop
          .whereType<InputEventPacket>()
          .map((p) => p.event)
          .toList();
      final keyEvents = inputs.whereType<KeyCodeEvent>().toList();
      expect(keyEvents, hasLength(2));
      expect(keyEvents.first.hidUsage, HidKeys.c);
      expect(keyEvents.first.modifiers, KeyModifiers.ctrl);
      expect(keyEvents.first.down, isTrue);
      expect(keyEvents.last.down, isFalse);

      final buttonEvents = inputs.whereType<PointerButtonEvent>().toList();
      expect(buttonEvents, hasLength(2));
      expect(buttonEvents.first.button, ScreenPointerButton.middle);
      expect(buttonEvents.first.x, -1.0);
      expect(buttonEvents.first.y, -1.0);

      controller.dispose();
      await clientPeer.close();
      await serverPeer.close();
    },
  );

  testWidgets('RemoteScreenPage shows friendly error when disabled on desktop', (
    tester,
  ) async {
    final link = _FakePhoneLink(
      store: store,
      onOpenStream: ({displayId, mode}) async {
        throw const LinkRemoteException(
          'disabled',
          'Remote screen viewing is disabled on desktop',
        );
      },
    );
    final viewer = _FakeViewer();
    final controller = RemoteScreenController(
      link: link,
      viewer: viewer,
      autoReconnect: false,
    );

    await tester.pumpWidget(
      MaterialApp(
        home: RemoteScreenPage(link: link, controller: controller),
      ),
    );
    await tester.pumpAndSettle();

    expect(find.textContaining('未开启'), findsOneWidget);
    expect(find.text('重试'), findsOneWidget);
    controller.dispose();
  });
}
