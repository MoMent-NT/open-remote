// SPDX-License-Identifier: GPL-3.0-only
// OpenRemote original portions only. Copyright (c) 2026 pepedd864.
// See LICENSE and NOTICE (GPLv3 section 7(b) attribution). No warranty.
// Third-party materials retain their own licenses. See THIRD_PARTY.md.

import 'package:flutter/foundation.dart'
    show debugDefaultTargetPlatformOverride;
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:openremote_app/pages/phone_session.dart';
import 'package:openremote_ui/openremote_ui.dart';
import 'package:shared_preferences/shared_preferences.dart';

Widget _app(Widget home) => MaterialApp(
  locale: const Locale('zh'),
  supportedLocales: const [Locale('zh'), Locale('en')],
  localizationsDelegates: GlobalMaterialLocalizations.delegates,
  theme: ORTheme.build(brightness: Brightness.dark),
  home: home,
);

void main() {
  testWidgets(
    'Android landscape keyboard animation keeps viewport and dock stationary without blur on shortcut bar',
    (tester) async {
      SharedPreferences.setMockInitialValues({});
      debugDefaultTargetPlatformOverride = TargetPlatform.android;
      addTearDown(() => debugDefaultTargetPlatformOverride = null);
      tester.view.physicalSize = const Size(844, 390);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);

      const sessionWindow = MethodChannel('openremote/session_window');
      final messenger = tester.binding.defaultBinaryMessenger;
      messenger.setMockMethodCallHandler(sessionWindow, (call) async {
        if (call.method == 'capabilities') return {'pip': true};
        return null;
      });
      addTearDown(
        () => messenger.setMockMethodCallHandler(sessionWindow, null),
      );

      await tester.pumpWidget(
        _app(const PhoneSessionPage(deviceName: 'Win 11', landscape: true)),
      );
      await tester.pumpAndSettle();

      final viewportFinder = find.byKey(
        const ValueKey('phone-session-viewport'),
      );
      final dockFinder = find.byType(ORSessionDock);
      final initialViewportRect = tester.getRect(viewportFinder);
      final initialDockRect = tester.getRect(dockFinder);

      // Tap right-dock keyboard button.
      await tester.tap(find.byIcon(AppIcons.keyboardAlt));
      await tester.pump();

      // Simulate incremental IME slide-up frames.
      for (final inset in [60.0, 120.0, 240.0, 300.0]) {
        tester.view.viewInsets = FakeViewPadding(bottom: inset);
        await tester.pump();
        expect(tester.getRect(viewportFinder), initialViewportRect);
        expect(tester.getRect(dockFinder), initialDockRect);
        expect(find.text('Esc'), findsOneWidget);
        expect(find.text('Ctrl'), findsOneWidget);
        final escBottom = tester.getBottomLeft(find.text('Esc')).dy;
        expect(escBottom, lessThanOrEqualTo(390 - inset));
        expect(
          find.ancestor(
            of: find.text('Esc'),
            matching: find.byType(ORSessionGlass),
          ),
          findsNothing,
        );
      }

      // Dismissing keyboard hides shortcut bar and unfocuses field.
      tester.view.viewInsets = FakeViewPadding.zero;
      await tester.pump();
      expect(find.text('Esc'), findsNothing);
      expect(tester.getRect(viewportFinder), initialViewportRect);
      expect(tester.getRect(dockFinder), initialDockRect);
    },
  );
}
