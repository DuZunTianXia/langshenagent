import 'package:bao_link/bao_link.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mobile/ui/widgets.dart';

void main() {
  test('SessionSummary round-trips parentId through JSON', () {
    final summary = SessionSummary(
      id: 'child-1',
      project: 'p1',
      title: 'Child',
      updatedAt: DateTime.fromMillisecondsSinceEpoch(1000),
      parentId: 'parent-1',
    );
    final decoded = SessionSummary.fromJson(summary.toJson());
    expect(decoded.parentId, 'parent-1');
  });

  test('groupSessionsByParent nests children and promotes orphans', () {
    final now = DateTime.fromMillisecondsSinceEpoch(1000);
    final parent = SessionSummary(
      id: 'p',
      project: 'proj',
      title: 'Parent',
      updatedAt: now,
    );
    final child = SessionSummary(
      id: 'c1',
      project: 'proj',
      title: 'Child',
      updatedAt: now,
      parentId: 'p',
    );
    final orphan = SessionSummary(
      id: 'c2',
      project: 'proj',
      title: 'Orphan',
      updatedAt: now,
      parentId: 'missing',
    );
    final grouped = groupSessionsByParent([parent, child, orphan]);
    expect(grouped.roots.map((s) => s.id), ['p', 'c2']);
    expect(grouped.childrenByParent['p']?.map((s) => s.id), ['c1']);
    expect(grouped.childrenByParent.containsKey('missing'), isFalse);
  });

  testWidgets('BChildSessionsToggle displays count and invokes onTap', (
    tester,
  ) async {
    var tapped = 0;
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: BChildSessionsToggle(
            count: 18,
            expanded: false,
            hasRunning: true,
            onTap: () => tapped++,
          ),
        ),
      ),
    );
    expect(find.text('18'), findsOneWidget);
    await tester.tap(find.text('18'));
    expect(tapped, 1);
  });
}
