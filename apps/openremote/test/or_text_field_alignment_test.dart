// SPDX-License-Identifier: GPL-3.0-only
// OpenRemote original portions only. Copyright (c) 2026 pepedd864.
// See LICENSE and NOTICE (GPLv3 section 7(b) attribution). No warranty.
// Third-party materials retain their own licenses. See THIRD_PARTY.md.

import 'package:flutter/foundation.dart'
    show debugDefaultTargetPlatformOverride;
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:openremote_ui/openremote_ui.dart';

void main() {
  testWidgets(
    'ORTextField keeps text vertically centered and left-aligned on Windows with compact density',
    (tester) async {
      debugDefaultTargetPlatformOverride = TargetPlatform.windows;
      addTearDown(() => debugDefaultTargetPlatformOverride = null);

      final emptyCtrl = TextEditingController();
      final filledCtrl = TextEditingController(text: '绑定码 1234-5678');
      addTearDown(emptyCtrl.dispose);
      addTearDown(filledCtrl.dispose);

      final theme = ORTheme.build(brightness: Brightness.light).copyWith(
        visualDensity: VisualDensity.compact,
      );
      await tester.pumpWidget(
        MaterialApp(
          theme: theme,
          home: Scaffold(
            body: Center(
              child: SizedBox(
                width: 320,
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    ORTextField(
                      key: const ValueKey('empty-icon'),
                      controller: emptyCtrl,
                      placeholder: '输入 8 位绑定码',
                      prefixIcon: Icons.link,
                    ),
                    const SizedBox(height: 12),
                    ORTextField(
                      key: const ValueKey('filled-icon'),
                      controller: filledCtrl,
                      prefixIcon: Icons.link,
                    ),
                    const SizedBox(height: 12),
                    const ORTextField(
                      key: ValueKey('empty-no-icon'),
                      placeholder: '输入地址',
                    ),
                    const SizedBox(height: 12),
                    ORTextField(
                      key: const ValueKey('dense-filled'),
                      controller: filledCtrl,
                      dense: true,
                    ),
                  ],
                ),
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      for (final name in [
        'empty-icon',
        'filled-icon',
        'empty-no-icon',
        'dense-filled',
      ]) {
        final fieldFinder = find.byKey(ValueKey(name));
        final fieldRect = tester.getRect(fieldFinder);
        final editableFinder = find.descendant(
          of: fieldFinder,
          matching: find.byType(EditableText),
        );
        final editableRect = tester.getRect(editableFinder);
        final editable = tester.widget<EditableText>(editableFinder);
        expect(editable.textAlign, TextAlign.start, reason: name);
        expect(
          (editableRect.center.dy - fieldRect.center.dy).abs(),
          lessThanOrEqualTo(1.0),
          reason:
              '$name center mismatch: editable=${editableRect.center.dy}, field=${fieldRect.center.dy}',
        );
        expect(
          editableRect.left - fieldRect.left,
          lessThan(44),
          reason:
              '$name left offset too large: editable=${editableRect.left}, field=${fieldRect.left}',
        );
      }
    },
  );
}
