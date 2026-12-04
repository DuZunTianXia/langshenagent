import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:mobile/chat/chat_models.dart';
import 'package:mobile/ui/items/chat_item_view.dart';
import 'package:mobile/ui/items/content_image.dart';
import 'package:mobile/ui/md/markdown_image.dart';
import 'package:mobile/ui/md/markdown_view.dart';

// 1x1 transparent PNG.
final _pngBytes = Uint8List.fromList(
  base64Decode(
    'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mNk+M9QDwADhgGAWjR9awAAAABJRU5ErkJggg==',
  ),
);

void main() {
  setUp(MarkdownImage.clearCache);

  test('normalizeLocalImagePath parses local, relative, and file:// paths', () {
    expect(normalizeLocalImagePath('/Users/a/shot.png'), '/Users/a/shot.png');
    expect(
      normalizeLocalImagePath('screenshots/demo.webp?v=1'),
      'screenshots/demo.webp',
    );
    expect(
      normalizeLocalImagePath('file:///Users/a/my%20shot.jpg'),
      '/Users/a/my shot.jpg',
    );
    expect(
      normalizeLocalImagePath('file:///C:/Users/a/pic.png'),
      r'C:\Users\a\pic.png',
    );
    expect(normalizeLocalImagePath('https://example.com/a.png'), isNull);
    expect(normalizeLocalImagePath('data:image/png;base64,abc'), isNull);
    expect(normalizeLocalImagePath('/Users/a/readme.md'), isNull);
  });

  test('decodeDataImageUri decodes valid PNG data URI', () {
    final uri = 'data:image/png;base64,${base64Encode(_pngBytes)}';
    final decoded = decodeDataImageUri(uri);
    expect(decoded, isNotNull);
    expect(decoded!.mediaType, 'image/png');
    expect(decoded.bytes, _pngBytes);
    expect(decodeDataImageUri('data:text/plain;base64,aGk='), isNull);
  });

  testWidgets('MarkdownView renders local image via MarkdownImageScope', (
    tester,
  ) async {
    final loadedPaths = <String>[];
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: MarkdownImageScope(
            scopeKey: 'proj-1',
            loadImage: (path) async {
              loadedPaths.add(path);
              return ImageAttachment(
                bytes: _pngBytes,
                mediaType: 'image/png',
                name: 'shot.png',
              );
            },
            child: const MarkdownView('Look at this:\n\n![shot](/tmp/shot.png)'),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();

    expect(loadedPaths, ['/tmp/shot.png']);
    expect(find.byType(ContentImage), findsOneWidget);
    expect(find.byType(Image), findsOneWidget);
  });

  testWidgets('MarkdownView renders inline data:image URI directly', (
    tester,
  ) async {
    final uri = 'data:image/png;base64,${base64Encode(_pngBytes)}';
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(body: MarkdownView('![inline]($uri)')),
      ),
    );
    await tester.pumpAndSettle();

    expect(find.byType(ContentImage), findsOneWidget);
    expect(find.byType(Image), findsOneWidget);
  });

  test('defaultExpanded opens completed image tools automatically', () {
    final img = ImageAttachment(bytes: _pngBytes, mediaType: 'image/png');
    expect(
      defaultExpanded(
        ToolCallItem(
          kind: ToolKind.image,
          target: 'gen',
          status: ToolStatus.succeeded,
          images: [img],
        ),
      ),
      isTrue,
    );
    expect(
      defaultExpanded(
        const ToolCallItem(
          kind: ToolKind.other,
          tool: 'bot_send_image',
          target: 'photo',
          status: ToolStatus.succeeded,
          input: {'url': 'https://example.com/a.png'},
        ),
      ),
      isTrue,
    );
    expect(
      defaultExpanded(
        ToolCallItem(
          kind: ToolKind.image,
          target: 'gen',
          status: ToolStatus.failed,
          images: [img],
        ),
      ),
      isFalse,
    );
  });
}
