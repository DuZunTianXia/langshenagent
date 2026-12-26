import 'dart:math' as math;

import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../../chat/chat_models.dart';
import 'l10n.dart';

/// Shows [image] whole over everything, a tap or the back button closing
/// it: the phone's [showImageGallery], one picture and no menu.
void showImagePreview(BuildContext context, ImageAttachment image) {
  _showPreview(
    context,
    BoundedImageViewer(
      provider: MemoryImage(image.bytes),
    ),
  );
}

/// Shows a remote image at [url] whole over everything, pinch-to-zoom enabled
/// up to the image's original pixel size.
void showNetworkImagePreview(BuildContext context, String url) {
  _showPreview(
    context,
    BoundedImageViewer(
      provider: NetworkImage(url),
      loadingBuilder: (_, child, progress) => progress == null
          ? child
          : const Center(
              child: CircularProgressIndicator(color: Colors.white70),
            ),
      errorBuilder: (_, _, _) => const Icon(
        Icons.broken_image_outlined,
        color: Colors.white54,
        size: 40,
      ),
    ),
  );
}

void _showPreview(BuildContext context, Widget child) {
  Navigator.of(context, rootNavigator: true).push(
    PageRouteBuilder<void>(
      opaque: false,
      barrierColor: Colors.black87,
      barrierDismissible: true,
      pageBuilder: (context, _, _) => _ImagePreviewPage(child: child),
    ),
  );
}

class _ImagePreviewPage extends StatelessWidget {
  const _ImagePreviewPage({required this.child});

  final Widget child;

  @override
  Widget build(BuildContext context) {
    return GestureDetector(
      onTap: () => Navigator.of(context).pop(),
      child: Scaffold(
        backgroundColor: Colors.transparent,
        body: Stack(
          children: [
            Positioned.fill(child: child),
            Positioned(
              top: MediaQuery.paddingOf(context).top + 8,
              right: 12,
              child: IconButton(
                onPressed: () => Navigator.of(context).pop(),
                icon: const Icon(Icons.close_rounded, color: Colors.white70),
                tooltip: context.l10n.commonClose,
              ),
            ),
          ],
        ),
      ),
    );
  }
}

/// Displays [provider] inside an [InteractiveViewer] whose maximum zoom is
/// capped at the image's original 1:1 physical pixel size (never upscaling
/// past the source resolution).
class BoundedImageViewer extends StatefulWidget {
  const BoundedImageViewer({
    super.key,
    required this.provider,
    this.loadingBuilder,
    this.errorBuilder,
  });

  final ImageProvider provider;
  final ImageLoadingBuilder? loadingBuilder;
  final ImageErrorWidgetBuilder? errorBuilder;

  @override
  State<BoundedImageViewer> createState() => _BoundedImageViewerState();
}

class _BoundedImageViewerState extends State<BoundedImageViewer> {
  final TransformationController _controller = TransformationController();
  ImageStream? _stream;
  ImageStreamListener? _listener;
  Size? _imageSize;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _resolveImage();
  }

  @override
  void didUpdateWidget(BoundedImageViewer oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.provider != widget.provider) {
      _controller.value = Matrix4.identity();
      _imageSize = null;
      _resolveImage();
    }
  }

  void _resolveImage() {
    _detachListener();
    final stream = widget.provider.resolve(createLocalImageConfiguration(context));
    final listener = ImageStreamListener(
      (info, _) {
        final next = Size(
          info.image.width.toDouble(),
          info.image.height.toDouble(),
        );
        if (mounted && _imageSize != next) {
          setState(() => _imageSize = next);
        }
      },
      onError: (_, _) {},
    );
    _stream = stream;
    _listener = listener;
    stream.addListener(listener);
  }

  void _detachListener() {
    if (_stream != null && _listener != null) {
      _stream!.removeListener(_listener!);
    }
    _stream = null;
    _listener = null;
  }

  @override
  void dispose() {
    _detachListener();
    _controller.dispose();
    super.dispose();
  }

  double _computeMaxScale(Size viewport, double dpr) {
    final img = _imageSize;
    if (img == null ||
        img.width <= 0 ||
        img.height <= 0 ||
        viewport.width <= 0 ||
        viewport.height <= 0 ||
        dpr <= 0) {
      return 1.0;
    }
    // Scale factor required to render the fitted image at 1:1 physical pixels.
    final originalScale = math.max(
      img.width / (viewport.width * dpr),
      img.height / (viewport.height * dpr),
    );
    return math.max(1.0, originalScale);
  }

  void _toggleZoom(double maxScale) {
    if (maxScale <= 1.01) return;
    final currentScale = _controller.value.getMaxScaleOnAxis();
    if (currentScale > 1.05) {
      _controller.value = Matrix4.identity();
    } else {
      _controller.value = Matrix4.diagonal3Values(maxScale, maxScale, 1.0);
    }
  }

  @override
  Widget build(BuildContext context) {
    final dpr = MediaQuery.devicePixelRatioOf(context);
    return LayoutBuilder(
      builder: (context, constraints) {
        final viewport = Size(constraints.maxWidth, constraints.maxHeight);
        final maxScale = _computeMaxScale(viewport, dpr);
        return GestureDetector(
          behavior: HitTestBehavior.translucent,
          onDoubleTap: () => _toggleZoom(maxScale),
          child: InteractiveViewer(
            transformationController: _controller,
            minScale: 1.0,
            maxScale: maxScale,
            child: Center(
              child: Image(
                image: widget.provider,
                fit: BoxFit.contain,
                loadingBuilder: widget.loadingBuilder,
                errorBuilder: widget.errorBuilder,
              ),
            ),
          ),
        );
      },
    );
  }
}

/// [child], which a click shows [image] whole from (see [showImagePreview]).
class ImagePreviewClick extends StatelessWidget {
  const ImagePreviewClick({
    super.key,
    required this.image,
    required this.child,
  });

  final ImageAttachment image;
  final Widget child;

  @override
  Widget build(BuildContext context) => PreviewClick(
    onOpen: () => showImagePreview(context, image),
    child: child,
  );
}

/// [child], a tag for something shown shortened (an image, a long paste),
/// which a click opens whole ([onOpen]). Hears the click itself rather
/// than through a gesture, so a selection of the text around it (in an
/// editor, a message) goes on as it would.
class PreviewClick extends StatefulWidget {
  const PreviewClick({super.key, required this.onOpen, required this.child});

  final VoidCallback onOpen;
  final Widget child;

  @override
  State<PreviewClick> createState() => _PreviewClickState();
}

class _PreviewClickState extends State<PreviewClick> {
  /// Where a primary press went down; null for other presses.
  Offset? _pressedAt;

  void _handleDown(PointerDownEvent event) {
    final primary =
        event.kind != PointerDeviceKind.mouse ||
        event.buttons == kPrimaryMouseButton;
    // Shift extends a selection.
    if (!primary || HardwareKeyboard.instance.isShiftPressed) return;
    _pressedAt = event.position;
    PreviewPressScope._press(context);
  }

  void _handleUp(PointerUpEvent event) {
    final pressedAt = _pressedAt;
    _pressedAt = null;
    // A click, not the end of a drag selection.
    if (pressedAt == null ||
        (event.position - pressedAt).distance > kTouchSlop) {
      return;
    }
    widget.onOpen();
  }

  @override
  Widget build(BuildContext context) => MouseRegion(
    cursor: SystemMouseCursors.click,
    child: Listener(
      onPointerDown: _handleDown,
      onPointerUp: _handleUp,
      onPointerCancel: (_) => _pressedAt = null,
      child: widget.child,
    ),
  );
}

/// Tells what is around images and tags a press on one of them (which opens
/// it whole, see [PreviewClick]) from a press on the rest of it: [onPress]
/// hears it first.
class PreviewPressScope extends InheritedWidget {
  const PreviewPressScope({
    super.key,
    required this.onPress,
    required super.child,
  });

  final VoidCallback onPress;

  static void _press(BuildContext context) =>
      context.getInheritedWidgetOfExactType<PreviewPressScope>()?.onPress();

  @override
  bool updateShouldNotify(PreviewPressScope oldWidget) => false;
}
