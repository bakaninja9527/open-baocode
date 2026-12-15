@TestOn('vm')
library;

import 'dart:io';

import 'package:baocode/chat/review/change_review.dart';
import 'package:baocode/chat/review/review_store_io.dart';
import 'package:baocode/chat/review/turn_diff_dialog.dart';
import 'package:baocode/ide/ide_code_diff.dart';
import 'package:baocode/theme/app_theme.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

void main() {
  testWidgets(
    'the read-only diff uses frozen versions and flags later changes',
    (tester) async {
      final root = Directory.systemTemp.createTempSync('turn-review-');
      addTearDown(() => root.deleteSync(recursive: true));
      final review = ChangeReview(
        (await tester.runAsync(
          () async => BlobReviewStore.open(p.join(root.path, 'cache')),
        ))!,
        root: root.path,
      );
      addTearDown(review.dispose);
      final file = File(p.join(root.path, 'limit.txt'));
      final frozen = await tester.runAsync(() async {
        file.writeAsStringSync('limit = 60\n');
        await review.before(file.path, turn: 't');
        file.writeAsStringSync('limit = 90\n');
        await review.after(file.path, turn: 't');
        await review.keepAll();
        final snapshot = await review.freeze(['t']);
        file.writeAsStringSync('limit = 100\n');
        return snapshot;
      });
      await tester.pumpWidget(
        MaterialApp(
          theme: buildAppTheme(),
          home: Scaffold(
            body: TurnDiffDialog(
              request: 'Increase limit',
              read: () async => frozen!,
            ),
          ),
        ),
      );
      for (
        var i = 0;
        i < 100 && find.byType(IdeCodeDiff).evaluate().isEmpty;
        i++
      ) {
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 5)),
        );
        await tester.pump(const Duration(milliseconds: 20));
      }
      expect(find.text('Changed again since this turn'), findsOneWidget);
      final diff = tester.widget<IdeCodeDiff>(find.byType(IdeCodeDiff));
      expect(diff.original, 'limit = 60\n');
      expect(diff.modified, 'limit = 90\n');
      expect(diff.onEdit, isNull);
      expect(file.readAsStringSync(), 'limit = 100\n');
      await tester.pumpWidget(const SizedBox());
      await tester.pump(const Duration(seconds: 1));
    },
  );
}
