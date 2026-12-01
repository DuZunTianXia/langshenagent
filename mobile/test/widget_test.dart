import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mobile/chat/chat_models.dart';
import 'package:mobile/chat/reply_suggestions.dart';
import 'package:mobile/link/chat_codec.dart';
import 'package:mobile/ui/items/chat_item_view.dart';
import 'package:mobile/ui/items/notice_row.dart';

void main() {
  test('reply suggestions come off the end of a reply', () {
    final text = ReplySuggestions.write('Done.', ['Go ahead', 'Try again']);
    expect(ReplySuggestions.strip(text), 'Done.');
    expect(ReplySuggestions.of(text), ['Go ahead', 'Try again']);
  });

  test('suggestions spoken of mid-text stay', () {
    const text =
        'I will use <reply_suggestion>hi</reply_suggestion> tags later.\nDone.';
    expect(ReplySuggestions.strip(text), text);
    expect(ReplySuggestions.of(text), isEmpty);
  });

  testWidgets('ChatCodec decodes kernel_switch and renders KernelSwitchRow', (
    tester,
  ) async {
    final item = ChatCodec.decode({
      't': 'kernel_switch',
      'from': 'antigravity',
      'to': 'claude-code',
    });
    expect(item, isA<KernelSwitchItem>());
    expect(chatItemPlainText(item!), '已无缝传递上下文到 Claude Code');
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(body: KernelSwitchRow(item: item as KernelSwitchItem)),
      ),
    );
    expect(find.text('已无缝传递上下文到 Claude Code'), findsOneWidget);
  });
}
