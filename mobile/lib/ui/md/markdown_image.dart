import 'dart:convert';

import 'package:flutter/material.dart';

import '../../chat/chat_models.dart';
import '../../link/phone_link.dart';
import '../items/content_image.dart';
import '../items/image_preview.dart';
import 'md_theme.dart';

/// Provides a loader for local / project image paths referenced in Markdown
/// messages (e.g. `![alt](/path/to/shot.png)` or `![alt](screenshots/a.png)`),
/// fetching them from the paired desktop over [PhoneLink.image].
class MarkdownImageScope extends InheritedWidget {
  const MarkdownImageScope({
    super.key,
    required this.scopeKey,
    required this.loadImage,
    required super.child,
  });

  /// Convenience constructor wired to [PhoneLink.image] for [projectId] or
  /// [botId]. When both are null, local images are not fetched (web / data URI
  /// images still render).
  factory MarkdownImageScope.link({
    Key? key,
    required PhoneLink link,
    String? projectId,
    String? botId,
    required Widget child,
  }) {
    final effectiveProject = projectId ?? '';
    final canLoad = botId != null || effectiveProject.isNotEmpty;
    return MarkdownImageScope(
      key: key,
      scopeKey: (link, effectiveProject, botId),
      loadImage: (path) async {
        if (!canLoad) return null;
        final result = await link.image(effectiveProject, path, botId: botId);
        if (result['tooLarge'] == true) return null;
        final data = result['data'];
        if (data is! String || data.isEmpty) return null;
        return ImageAttachment(
          bytes: base64Decode(data),
          mediaType: result['type'] as String? ?? 'image/png',
          name: _basename(path),
        );
      },
      child: child,
    );
  }

  /// Identifies the host/project context so [MarkdownView] invalidates its
  /// cached build when the project becomes known.
  final Object? scopeKey;

  /// Loads a local/project image by [path], returning null if unavailable.
  final Future<ImageAttachment?> Function(String path) loadImage;

  static MarkdownImageScope? maybeOf(BuildContext context) =>
      context.dependOnInheritedWidgetOfExactType<MarkdownImageScope>();

  @override
  bool updateShouldNotify(MarkdownImageScope oldWidget) =>
      scopeKey != oldWidget.scopeKey;
}

const _supportedLocalExtensions = {
  '.png',
  '.jpg',
  '.jpeg',
  '.gif',
  '.webp',
};

/// Normalizes a Markdown image `src` into a desktop filesystem/project path
/// when it refers to a supported local image file; returns null for web URLs,
/// `data:` URIs, or non-image paths.
String? normalizeLocalImagePath(String src) {
  final trimmed = src.trim();
  if (trimmed.isEmpty) return null;
  final lower = trimmed.toLowerCase();
  if (lower.startsWith('http://') ||
      lower.startsWith('https://') ||
      lower.startsWith('data:')) {
    return null;
  }
  var path = trimmed;
  if (lower.startsWith('file://')) {
    final uri = Uri.tryParse(trimmed);
    if (uri == null) return null;
    // Detect Windows drive-letter URIs like file:///C:/Users/...
    final rawPath = uri.path;
    final isWindowsDrive = RegExp(r'^/[A-Za-z]:/').hasMatch(rawPath);
    try {
      path = uri.toFilePath(windows: isWindowsDrive);
    } on Object {
      path = Uri.decodeFull(rawPath);
    }
  } else {
    // Strip ?query or #fragment if present on a relative/absolute path.
    final cut = path.indexOf(RegExp(r'[?#]'));
    if (cut >= 0) path = path.substring(0, cut);
    if (path.contains('%')) {
      try {
        path = Uri.decodeFull(path);
      } on Object {
        // Keep raw path if not valid percent-encoding.
      }
    }
  }
  if (path.isEmpty) return null;
  final dot = path.lastIndexOf('.');
  if (dot < 0) return null;
  final ext = path.substring(dot).toLowerCase();
  if (!_supportedLocalExtensions.contains(ext)) return null;
  return path;
}

/// Decodes a `data:image/...;base64,...` URI into an [ImageAttachment], or
/// returns null if [src] is not a valid image data URI.
ImageAttachment? decodeDataImageUri(String src) {
  final trimmed = src.trim();
  if (!trimmed.toLowerCase().startsWith('data:image/')) return null;
  try {
    final data = UriData.parse(trimmed);
    final bytes = data.contentAsBytes();
    if (bytes.isEmpty) return null;
    return ImageAttachment(
      bytes: bytes,
      mediaType: data.mimeType.isEmpty ? 'image/png' : data.mimeType,
    );
  } on Object {
    return null;
  }
}

/// Renders an image embedded in Markdown (`![alt](src)`):
/// - `data:image/...` inline images
/// - `http://` / `https://` network images
/// - Local / project / `file://` images fetched via [MarkdownImageScope]
/// Falls back to [fallback] when the image cannot be resolved or loaded.
class MarkdownImage extends StatefulWidget {
  const MarkdownImage({
    super.key,
    required this.src,
    required this.alt,
    required this.fallback,
  });

  final String src;
  final String alt;
  final Widget fallback;

  /// LRU cache of local images fetched over the bridge, keyed by
  /// `(scopeKey, normalizedPath)`.
  static final _cache = <(Object?, String), _CachedImage>{};
  static const _maxCacheEntries = 48;

  @visibleForTesting
  static void clearCache() => _cache.clear();

  static _CachedImage _load(
    MarkdownImageScope scope,
    String path, {
    bool force = false,
  }) {
    final key = (scope.scopeKey, path);
    if (!force) {
      final cached = _cache[key];
      if (cached != null && (!cached.done || cached.image != null)) {
        _cache.remove(key);
        return _cache[key] = cached;
      }
      if (cached != null) _cache.remove(key);
    } else {
      _cache.remove(key);
    }
    if (_cache.length >= _maxCacheEntries) _cache.remove(_cache.keys.first);
    return _cache[key] = _CachedImage(scope.loadImage, path);
  }

  @override
  State<MarkdownImage> createState() => _MarkdownImageState();
}

class _MarkdownImageState extends State<MarkdownImage> {
  _CachedImage? _local;
  Object? _lastScopeKey;
  String? _lastLocalPath;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _syncLocal();
  }

  @override
  void didUpdateWidget(MarkdownImage oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.src != widget.src) {
      _syncLocal();
    }
  }

  void _syncLocal() {
    final localPath = normalizeLocalImagePath(widget.src);
    final scope = MarkdownImageScope.maybeOf(context);
    if (localPath == null || scope == null) {
      _local = null;
      _lastScopeKey = null;
      _lastLocalPath = null;
      return;
    }
    if (_local != null &&
        _lastScopeKey == scope.scopeKey &&
        _lastLocalPath == localPath) {
      return;
    }
    _lastScopeKey = scope.scopeKey;
    _lastLocalPath = localPath;
    _local = MarkdownImage._load(scope, localPath);
  }

  @override
  Widget build(BuildContext context) {
    final src = widget.src.trim();
    if (src.isEmpty) return widget.fallback;

    // 1. Inline data:image/... URI
    final dataImage = decodeDataImageUri(src);
    if (dataImage != null) {
      return Padding(
        padding: const EdgeInsets.symmetric(vertical: 4),
        child: ContentImage(
          image: dataImage,
          onOpen: () => showImagePreview(context, dataImage),
        ),
      );
    }

    // 2. Network http(s):// image
    final uri = Uri.tryParse(src);
    if (uri != null && (uri.scheme == 'http' || uri.scheme == 'https')) {
      return Padding(
        padding: const EdgeInsets.symmetric(vertical: 4),
        child: NetworkChatImage(url: src, fallback: widget.fallback),
      );
    }

    // 3. Local / project / file:// image loaded from desktop via PhoneLink
    final local = _local;
    if (local == null) return widget.fallback;

    return FutureBuilder<ImageAttachment?>(
      future: local.future,
      initialData: local.image,
      builder: (context, snapshot) {
        if (snapshot.data case final image?) {
          return Padding(
            padding: const EdgeInsets.symmetric(vertical: 4),
            child: ContentImage(
              image: image,
              onOpen: () => showImagePreview(context, image),
            ),
          );
        }
        if (snapshot.connectionState != ConnectionState.done && !local.done) {
          return const Padding(
            padding: EdgeInsets.symmetric(vertical: 4),
            child: contentImagePlaceholder,
          );
        }
        return widget.fallback;
      },
    );
  }
}

/// Renders a remote HTTP/HTTPS image inside a chat message with rounded
/// corners, shimmer loading placeholder, tap-to-zoom preview, and [fallback]
/// on error.
class NetworkChatImage extends StatelessWidget {
  const NetworkChatImage({
    super.key,
    required this.url,
    required this.fallback,
  });

  final String url;
  final Widget fallback;

  @override
  Widget build(BuildContext context) {
    final radius = BorderRadius.circular(8);
    return PreviewClick(
      onOpen: () => showNetworkImagePreview(context, url),
      child: ConstrainedBox(
        constraints: const BoxConstraints(
          maxWidth: contentImageMaxWidth,
          maxHeight: 360,
        ),
        child: Container(
          clipBehavior: Clip.antiAlias,
          decoration: BoxDecoration(borderRadius: radius),
          foregroundDecoration: BoxDecoration(
            borderRadius: radius,
            border: Border.all(color: AppColors.partBorder),
          ),
          child: Image.network(
            url,
            fit: BoxFit.contain,
            loadingBuilder: (context, child, progress) {
              if (progress == null) return child;
              return contentImagePlaceholder;
            },
            errorBuilder: (_, _, _) => fallback,
          ),
        ),
      ),
    );
  }
}

class _CachedImage {
  _CachedImage(
    Future<ImageAttachment?> Function(String path) loader,
    String path,
  ) {
    future = _run(loader, path);
  }

  late final Future<ImageAttachment?> future;
  ImageAttachment? image;
  bool done = false;

  Future<ImageAttachment?> _run(
    Future<ImageAttachment?> Function(String path) loader,
    String path,
  ) async {
    try {
      return image = await loader(path);
    } on Object {
      return null;
    } finally {
      done = true;
    }
  }
}

String _basename(String path) {
  final normalized = path.replaceAll('\\', '/');
  final i = normalized.lastIndexOf('/');
  return i >= 0 ? normalized.substring(i + 1) : normalized;
}
