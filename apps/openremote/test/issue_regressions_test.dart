// SPDX-License-Identifier: GPL-3.0-only
// OpenRemote original portions only. Copyright (c) 2026 pepedd864.
// See LICENSE and NOTICE (GPLv3 section 7(b) attribution). No warranty.
// Third-party materials retain their own licenses. See THIRD_PARTY.md.

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart'
    show TargetPlatform, debugDefaultTargetPlatformOverride;
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:openremote_app/blind_pairing.dart';
import 'package:openremote_app/file_transfer/file_transfer_service.dart';
import 'package:openremote_app/file_transfer/file_transfer_window.dart';
import 'package:openremote_app/file_transfer/files_process.dart';
import 'package:openremote_app/file_transfer/mobile_files_page.dart';
import 'package:openremote_app/incoming.dart' show rootNavigatorKey;
import 'package:openremote_app/lan_directory.dart';
import 'package:openremote_app/lan_ui.dart';
import 'package:openremote_app/pages/session/remote_models.dart';
import 'package:openremote_app/state.dart';
import 'package:openremote_app/strings.dart';
import 'package:openremote_client/openremote_client.dart';
import 'package:openremote_ui/openremote_ui.dart';
import 'package:shared_preferences/shared_preferences.dart';

class _FakeBridge implements FilesProcess {
  final commands = <Map<String, Object?>>[];
  final _events = StreamController<LanJson>(sync: true);
  bool stopped = false;

  @override
  Stream<LanJson> get events => _events.stream;

  @override
  void send(Map<String, Object?> command) => commands.add(command);

  @override
  void stop() {
    stopped = true;
    if (!_events.isClosed) _events.close();
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  const nativeChannel = MethodChannel('openremote_native');
  const vaultChannel = MethodChannel('openremote_native/remote');

  Future<(_FakeBridge, AppState, SharedPreferences)> createState(
    WidgetTester tester, {
    Map<String, Object> initialPrefs = const {},
  }) async {
    SharedPreferences.setMockInitialValues(initialPrefs);
    final prefs = await SharedPreferences.getInstance();
    final messenger = tester.binding.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(nativeChannel, (_) async => 'TestPC');
    messenger.setMockMethodCallHandler(vaultChannel, (call) async => switch (call.method) {
      'unlockVaultRead' => 'f' * 64,
      'unlockVaultWrite' => true,
      _ => null,
    });
    addTearDown(() {
      messenger.setMockMethodCallHandler(nativeChannel, null);
      messenger.setMockMethodCallHandler(vaultChannel, null);
      AppState.testLanBridge = null;
    });
    final bridge = _FakeBridge();
    AppState.testLanBridge = (_, _) async => bridge;
    final state = AppState(appearance: ORAppearance());
    await state.lan.start(
      prefs,
      LocalDevice(id: 'd' * 32, name: 'Me', platform: 'windows'),
    );
    state.lan.origin = 'http://127.0.0.1:4567';
    state.lan.visible = true;
    return (bridge, state, prefs);
  }

  Widget wrap(AppState state, Locale locale, Widget child) => AppScope(
    state: state,
    child: MaterialApp(
      navigatorKey: rootNavigatorKey,
      locale: locale,
      supportedLocales: const [Locale('zh'), Locale('en')],
      localizationsDelegates: GlobalMaterialLocalizations.delegates,
      theme: ORTheme.build(brightness: Brightness.dark),
      home: Scaffold(body: child),
    ),
  );

  test('temporary share file target obeys allowFiles and stays isolated', () {
    debugDefaultTargetPlatformOverride = TargetPlatform.windows;
    addTearDown(() => debugDefaultTargetPlatformOverride = null);

    const denied = RemoteTarget(
      server: 'http://127.0.0.1:4123',
      token: 'lan:once-1',
      source: 'phone',
      target: 'host-1',
      platform: 'windows',
      temporary: true,
      allowFiles: false,
    );
    expect(supportsFileTarget(denied), isFalse);

    const allowed = RemoteTarget(
      server: 'http://127.0.0.1:4123',
      token: 'lan:once-2',
      source: 'phone',
      target: 'host-1',
      platform: 'windows',
      temporary: true,
      allowFiles: true,
      sharePermissions: BlindSharePermissions(
        clipboard: false,
        audio: true,
        files: true,
        microphone: true,
        gamepad: false,
      ),
    );
    expect(supportsFileTarget(allowed), isTrue);

    const paired = RemoteTarget(
      server: 'http://127.0.0.1:4123',
      token: 'lan:binding',
      source: 'phone',
      target: 'host-1',
      platform: 'windows',
    );
    expect(fileTransferTargetKey(allowed), isNot(fileTransferTargetKey(paired)));
    expect(fileTransferTargetKey(allowed), contains('share:host-1:lan:once-2'));

    final restored = RemoteTarget.fromArguments(allowed.toArguments());
    expect(restored, isNotNull);
    expect(restored!.allowFiles, isTrue);
    expect(restored.sharePermissions, allowed.sharePermissions);
  });

  test('ending temporary share stops only its own file worker, never LAN files worker', () {
    final state = AppState(appearance: ORAppearance());
    addTearDown(state.dispose);
    final lanFiles = _FakeBridge();
    final shareHost = LanPeer('c' * 32, 'Guest', 'windows', 'b' * 64)
      ..token = 'lan:once-share';
    final shareFiles = _FakeBridge();
    final otherShareHost = LanPeer('e' * 32, 'Other', 'windows', 'b' * 64)
      ..token = 'lan:once-other';

    state.putLanWorkerForTest('files', lanFiles);
    state.putLanWorkerForTest(state.sharedFilesWorkerKeyForTest(shareHost), shareFiles);

    // Ending a temporary host without its own files worker must leave LAN files running.
    state.stopSharedHostFilesForTest(otherShareHost);
    expect(lanFiles.stopped, isFalse);
    expect(shareFiles.stopped, isFalse);

    // Ending a temporary host with its own files worker stops only that worker.
    state.stopSharedHostFilesForTest(shareHost);
    expect(shareFiles.stopped, isTrue);
    expect(lanFiles.stopped, isFalse);
  });

  testWidgets('#14 启动早于界面挂载时仍显示旧配对冲突和重新配对提示', (tester) async {
    final peer = LanPeer('c' * 32, 'LegacyPC', 'windows', 'b' * 64);
    final (bridge, state, _) = await createState(tester, initialPrefs: {
      'lan.pairs.v1': [jsonEncode(peer.saved)],
      'lan.revoked.v1': [jsonEncode({
        ...peer.identity,
        'at': DateTime.now().millisecondsSinceEpoch,
      })],
    });
    addTearDown(state.dispose);
    expect(bridge.commands.single['peers'], isEmpty);
    expect(bridge.commands.single.containsKey('revoked'), isFalse);
    installLanDialogs(state);
    await tester.pumpWidget(wrap(state, const Locale('zh'), const SizedBox.shrink()));
    await tester.pumpAndSettle();
    expect(find.textContaining('LegacyPC'), findsOneWidget);
    expect(find.textContaining('请重新配对'), findsOneWidget);
    await tester.tap(find.text('稍后处理').last);
    await tester.pumpAndSettle();
    expect(state.lan.conflictedPairs, contains(peer.id));
    expect(state.lan.paired, isEmpty);
  });

  testWidgets('#16 冲突弹窗支持两台设备分别取消、移除、稍后处理并保持重启一致', (tester) async {
    final peerA = LanPeer('a' * 32, 'LegacyA', 'windows', '1' * 64);
    final peerB = LanPeer('b' * 32, 'LegacyB', 'windows', '2' * 64);
    final now = DateTime.now().millisecondsSinceEpoch;
    final (_, state, prefs) = await createState(tester, initialPrefs: {
      'lan.pairs.v1': [jsonEncode(peerA.saved), jsonEncode(peerB.saved)],
      'lan.revoked.v1': [
        jsonEncode({
          ...peerA.identity,
          'blindRoom': '9' * 64,
          'delivered': false,
          'at': now,
        }),
        jsonEncode({...peerB.identity, 'at': now}),
      ],
    });
    installLanDialogs(state);
    await tester.pumpWidget(wrap(state, const Locale('zh'), const SizedBox.shrink()));
    await tester.pumpAndSettle();

    final cardA = find.byKey(ValueKey('conflict-peer-${peerA.id}'));
    final cardB = find.byKey(ValueKey('conflict-peer-${peerB.id}'));
    expect(cardA, findsOneWidget);
    expect(cardB, findsOneWidget);

    // 1. Tap Remove for LegacyA, verify impact scope, then cancel -> both remain.
    await tester.tap(find.descendant(of: cardA, matching: find.text('移除记录')));
    await tester.pumpAndSettle();
    expect(find.textContaining('LegacyA'), findsWidgets);
    expect(find.textContaining('重启后不再提示该设备'), findsOneWidget);
    expect(find.textContaining('其他设备和账号中的设备不受影响'), findsOneWidget);
    await tester.tap(find.text('取消'));
    await tester.pumpAndSettle();
    expect(state.lan.conflictedPairs.keys, containsAll([peerA.id, peerB.id]));
    expect(cardA, findsOneWidget);
    expect(cardB, findsOneWidget);

    // 2. Tap Remove for LegacyA again and confirm -> LegacyA removed, LegacyB untouched.
    await tester.tap(find.descendant(of: cardA, matching: find.text('移除记录')));
    await tester.pumpAndSettle();
    await tester.tap(find.widgetWithText(ORButton, '移除记录').last);
    await tester.pumpAndSettle();
    expect(state.lan.conflictedPairs.containsKey(peerA.id), isFalse);
    expect(state.lan.conflictedPairs.containsKey(peerB.id), isTrue);
    expect(cardA, findsNothing);
    expect(cardB, findsOneWidget);

    // 3. Defer LegacyB -> dialog closes, LegacyB stays conflicted in storage.
    await tester.tap(find.descendant(of: cardB, matching: find.text('稍后处理')));
    await tester.pumpAndSettle();
    expect(find.text('检测到无法确认先后的旧配对与撤销记录，已暂停自动信任。如需继续使用请重新配对。'), findsNothing);
    expect(state.lan.conflictedPairs.containsKey(peerB.id), isTrue);

    // 4. Simulated restart -> LegacyA gone AND sends no remote revocation; LegacyB still prompts.
    final savedPrefs = <String, Object>{
      for (final k in prefs.getKeys()) k: prefs.get(k)!,
    };
    state.dispose();
    final (restartedBridge, restarted, _) =
        await createState(tester, initialPrefs: savedPrefs);
    addTearDown(restarted.dispose);
    expect(restartedBridge.commands.single.containsKey('revoked'), isFalse);
    installLanDialogs(restarted);
    await tester.pumpWidget(
      KeyedSubtree(
        key: UniqueKey(),
        child: wrap(restarted, const Locale('zh'), const SizedBox.shrink()),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.byKey(ValueKey('conflict-peer-${peerA.id}')), findsNothing);
    expect(find.byKey(ValueKey('conflict-peer-${peerB.id}')), findsOneWidget);
    expect(restarted.lan.conflictedPairs.containsKey(peerA.id), isFalse);
    expect(restarted.lan.conflictedPairs.containsKey(peerB.id), isTrue);
  });

  testWidgets('#16 清理旧撤销记录连续保存失败时不静默关闭弹窗，重试成功后不发送对端解绑通知', (tester) async {
    final peer = LanPeer('9' * 32, 'LegacyOnly', 'windows', '5' * 64);
    final now = DateTime.now().millisecondsSinceEpoch;
    final store = _FlakyPrefs({
      'lan.pairs.v1': [jsonEncode(peer.saved)],
      'lan.revoked.v1': [
        jsonEncode({
          ...peer.identity,
          'blindRoom': '8' * 64,
          'delivered': false,
          'at': now,
        }),
      ],
    });
    final bridge = _FakeBridge();
    AppState.testLanBridge = (_, _) async => bridge;
    final messenger = tester.binding.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(nativeChannel, (_) async => 'TestPC');
    messenger.setMockMethodCallHandler(vaultChannel, (call) async => switch (call.method) {
      'unlockVaultRead' => 'f' * 64,
      'unlockVaultWrite' => true,
      _ => null,
    });
    addTearDown(() {
      messenger.setMockMethodCallHandler(nativeChannel, null);
      messenger.setMockMethodCallHandler(vaultChannel, null);
      AppState.testLanBridge = null;
    });

    final state = AppState(appearance: ORAppearance());
    await state.lan.start(
      store,
      LocalDevice(id: 'd' * 32, name: 'Me', platform: 'windows'),
    );
    installLanDialogs(state);
    await tester.pumpWidget(wrap(state, const Locale('zh'), const SizedBox.shrink()));
    await tester.pumpAndSettle();

    final card = find.byKey(ValueKey('conflict-peer-${peer.id}'));
    expect(card, findsOneWidget);

    // Let the barrier write succeed, then fail the initial cleanup write and first retry.
    store.skipRevokedFailures = 1;
    store.failRevokedWrites = 2;
    await tester.tap(find.descendant(of: card, matching: find.text('移除记录')));
    await tester.pumpAndSettle();
    await tester.tap(find.widgetWithText(ORButton, '移除记录').last);
    await tester.pumpAndSettle();
    expect(find.textContaining('清理旧撤销记录失败'), findsOneWidget);

    // First retry still fails -> dialog remains open with retry prompt.
    await tester.tap(find.text('重试'));
    await tester.pumpAndSettle();
    expect(find.textContaining('清理旧撤销记录失败'), findsOneWidget);

    // Cancel retry prompt -> parent conflict dialog MUST stay open with inline retry.
    await tester.tap(find.text('取消'));
    await tester.pumpAndSettle();
    expect(card, findsOneWidget);
    expect(find.descendant(of: card, matching: find.textContaining('清理旧撤销记录失败')), findsOneWidget);
    expect(find.descendant(of: card, matching: find.text('重试')), findsOneWidget);

    // Final retry succeeds -> dialog closes, both stores cleared, restart sends no revoked.
    await tester.tap(find.descendant(of: card, matching: find.text('重试')));
    await tester.pumpAndSettle();
    expect(card, findsNothing);
    expect(store.getStringList('lan.pairs.v1'), isEmpty);
    expect(store.getStringList('lan.revoked.v1'), isEmpty);

    state.dispose();
    final restartedBridge = _FakeBridge();
    AppState.testLanBridge = (_, _) async => restartedBridge;
    final restarted = AppState(appearance: ORAppearance());
    addTearDown(restarted.dispose);
    await restarted.lan.start(
      store,
      LocalDevice(id: 'd' * 32, name: 'Me', platform: 'windows'),
    );
    expect(restartedBridge.commands.single['peers'], isEmpty);
    expect(restartedBridge.commands.single.containsKey('revoked'), isFalse);
  });

  testWidgets('#16 清理旧撤销记录失败后取消并直接关闭重启，不向对端发送解绑通知', (tester) async {
    final messenger = tester.binding.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(nativeChannel, (_) async => 'TestPC');
    messenger.setMockMethodCallHandler(vaultChannel, (call) async => switch (call.method) {
      'unlockVaultRead' => 'f' * 64,
      'unlockVaultWrite' => true,
      _ => null,
    });
    addTearDown(() {
      messenger.setMockMethodCallHandler(nativeChannel, null);
      messenger.setMockMethodCallHandler(vaultChannel, null);
      AppState.testLanBridge = null;
    });

    // Case A: barrier write succeeds, pair deletion succeeds, cleanup write fails -> cancel & restart.
    final peerA = LanPeer('a' * 32, 'LegacyCleanup', 'windows', '6' * 64);
    final now = DateTime.now().millisecondsSinceEpoch;
    final storeA = _FlakyPrefs({
      'lan.pairs.v1': [jsonEncode(peerA.saved)],
      'lan.revoked.v1': [
        jsonEncode({
          ...peerA.identity,
          'blindRoom': '7' * 64,
          'delivered': false,
          'at': now,
        }),
      ],
    });
    final bridgeA = _FakeBridge();
    AppState.testLanBridge = (_, _) async => bridgeA;
    final stateA = AppState(appearance: ORAppearance());
    await stateA.lan.start(
      storeA,
      LocalDevice(id: 'd' * 32, name: 'Me', platform: 'windows'),
    );
    installLanDialogs(stateA);
    await tester.pumpWidget(wrap(stateA, const Locale('zh'), const SizedBox.shrink()));
    await tester.pumpAndSettle();

    final cardA = find.byKey(ValueKey('conflict-peer-${peerA.id}'));
    storeA.skipRevokedFailures = 1;
    storeA.failRevokedWrites = 1;
    await tester.tap(find.descendant(of: cardA, matching: find.text('移除记录')));
    await tester.pumpAndSettle();
    await tester.tap(find.widgetWithText(ORButton, '移除记录').last);
    await tester.pumpAndSettle();
    expect(find.textContaining('清理旧撤销记录失败'), findsOneWidget);

    await tester.tap(find.text('取消'));
    await tester.pumpAndSettle();
    expect(cardA, findsOneWidget);

    // Do NOT tap inline Retry; close the dialog via bottom '稍后处理' and restart.
    await tester.tap(find.text('稍后处理').last);
    await tester.pumpAndSettle();
    stateA.dispose();

    final restartedBridgeA = _FakeBridge();
    AppState.testLanBridge = (_, _) async => restartedBridgeA;
    final restartedA = AppState(appearance: ORAppearance());
    addTearDown(restartedA.dispose);
    await restartedA.lan.start(
      storeA,
      LocalDevice(id: 'd' * 32, name: 'Me', platform: 'windows'),
    );
    expect(storeA.getStringList('lan.pairs.v1'), isEmpty);
    expect(restartedA.lan.conflictedPairs, isEmpty);
    expect(storeA.getStringList('lan.revoked.v1'), isEmpty);
    expect(restartedBridgeA.commands.single.containsKey('revoked'), isFalse);

    // Case B: barrier write itself fails -> conflict preserved safely, no remote revocation on restart.
    final peerB = LanPeer('b' * 32, 'LegacyBarrier', 'windows', '4' * 64);
    final storeB = _FlakyPrefs({
      'lan.pairs.v1': [jsonEncode(peerB.saved)],
      'lan.revoked.v1': [
        jsonEncode({
          ...peerB.identity,
          'blindRoom': '3' * 64,
          'delivered': false,
          'at': now,
        }),
      ],
    });
    final bridgeB = _FakeBridge();
    AppState.testLanBridge = (_, _) async => bridgeB;
    final stateB = AppState(appearance: ORAppearance());
    await stateB.lan.start(
      storeB,
      LocalDevice(id: 'd' * 32, name: 'Me', platform: 'windows'),
    );
    installLanDialogs(stateB);
    await tester.pumpWidget(
      KeyedSubtree(
        key: UniqueKey(),
        child: wrap(stateB, const Locale('zh'), const SizedBox.shrink()),
      ),
    );
    await tester.pumpAndSettle();

    final cardB = find.byKey(ValueKey('conflict-peer-${peerB.id}'));
    storeB.skipRevokedFailures = 0;
    storeB.failRevokedWrites = 1;
    await tester.tap(find.descendant(of: cardB, matching: find.text('移除记录')));
    await tester.pumpAndSettle();
    await tester.tap(find.widgetWithText(ORButton, '移除记录').last);
    await tester.pumpAndSettle();
    expect(find.textContaining('本机配对记录保存失败'), findsOneWidget);

    await tester.tap(find.text('取消'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('稍后处理').last);
    await tester.pumpAndSettle();
    stateB.dispose();

    final restartedBridgeB = _FakeBridge();
    AppState.testLanBridge = (_, _) async => restartedBridgeB;
    final restartedB = AppState(appearance: ORAppearance());
    addTearDown(restartedB.dispose);
    await restartedB.lan.start(
      storeB,
      LocalDevice(id: 'd' * 32, name: 'Me', platform: 'windows'),
    );
    expect(restartedB.lan.conflictedPairs.containsKey(peerB.id), isTrue);
    expect(restartedBridgeB.commands.single.containsKey('revoked'), isFalse);
  });

  testWidgets('#16 局域网未就绪或已有配对进行中点击重新配对不关闭弹窗，配对失败后可重新打开冲突弹窗', (tester) async {
    final peer = LanPeer('e' * 32, 'LegacyRetry', 'windows', '3' * 64)
      ..remember('192.168.1.50:12345');
    final now = DateTime.now().millisecondsSinceEpoch;
    final (bridge, state, _) = await createState(tester, initialPrefs: {
      'lan.pairs.v1': [jsonEncode(peer.saved)],
      'lan.revoked.v1': [jsonEncode({...peer.identity, 'at': now})],
    });
    addTearDown(state.dispose);
    state.lan.origin = '';
    installLanDialogs(state);
    await tester.pumpWidget(wrap(state, const Locale('zh'), const SizedBox.shrink()));
    await tester.pumpAndSettle();

    final card = find.byKey(ValueKey('conflict-peer-${peer.id}'));
    expect(card, findsOneWidget);

    // 1. Not ready -> dialog stays open, toast shown, no probe/pair sent.
    await tester.tap(find.descendant(of: card, matching: find.text('重新配对')));
    await tester.pump();
    expect(card, findsOneWidget);
    expect(find.textContaining('局域网服务尚未就绪'), findsOneWidget);
    expect(
      bridge.commands.any((c) => c['kind'] == 'probe' || c['kind'] == 'pair'),
      isFalse,
    );

    // Wait for toast timer to clear cleanly before next check.
    await tester.pump(const Duration(seconds: 4));

    // 2. Pairing busy -> dialog stays open, toast shown, no probe/pair sent.
    state.lan.origin = 'http://127.0.0.1:4567';
    state.lan.pairing = 'other';
    await tester.tap(find.descendant(of: card, matching: find.text('重新配对')));
    await tester.pump();
    expect(card, findsOneWidget);
    expect(find.textContaining('当前已有配对正在进行'), findsOneWidget);
    expect(
      bridge.commands.any((c) => c['kind'] == 'probe' || c['kind'] == 'pair'),
      isFalse,
    );

    await tester.pump(const Duration(seconds: 4));

    // 3. Ready & idle -> dialog closes, probe sent.
    state.lan.pairing = null;
    await tester.tap(find.descendant(of: card, matching: find.text('重新配对')));
    await tester.pumpAndSettle();
    expect(card, findsNothing);
    expect(
      bridge.commands.any(
        (c) =>
            c['kind'] == 'probe' && c['address'] == '192.168.1.50:12345',
      ),
      isTrue,
    );

    // 4. Pairing fails -> conflict dialog re-opens so the user does not lose the entry.
    state.lan.receive({'kind': 'failed', 'reason': 'offline'});
    await tester.pumpAndSettle();
    expect(find.byKey(ValueKey('conflict-peer-${peer.id}')), findsOneWidget);
  });

  testWidgets('#16 冲突移除保存失败支持重试，且可对另一台设备直接发起重新配对', (tester) async {
    final peerA = LanPeer('e' * 32, 'LegacyA', 'windows', '3' * 64)
      ..remember('192.168.1.50:12345');
    final peerB = LanPeer('f' * 32, 'LegacyB', 'windows', '4' * 64);
    final now = DateTime.now().millisecondsSinceEpoch;
    final store = _FlakyPrefs({
      'lan.pairs.v1': [jsonEncode(peerA.saved), jsonEncode(peerB.saved)],
      'lan.revoked.v1': [
        jsonEncode({...peerA.identity, 'at': now}),
        jsonEncode({...peerB.identity, 'at': now}),
      ],
    });
    final bridge = _FakeBridge();
    AppState.testLanBridge = (_, _) async => bridge;
    final messenger = tester.binding.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(nativeChannel, (_) async => 'TestPC');
    messenger.setMockMethodCallHandler(vaultChannel, (call) async => switch (call.method) {
      'unlockVaultRead' => 'f' * 64,
      'unlockVaultWrite' => true,
      _ => null,
    });
    addTearDown(() {
      messenger.setMockMethodCallHandler(nativeChannel, null);
      messenger.setMockMethodCallHandler(vaultChannel, null);
      AppState.testLanBridge = null;
    });

    final state = AppState(appearance: ORAppearance());
    addTearDown(state.dispose);
    await state.lan.start(
      store,
      LocalDevice(id: 'd' * 32, name: 'Me', platform: 'windows'),
    );
    state.lan.origin = 'http://127.0.0.1:4567';
    state.lan.visible = true;
    installLanDialogs(state);
    await tester.pumpWidget(wrap(state, const Locale('zh'), const SizedBox.shrink()));
    await tester.pumpAndSettle();

    final cardA = find.byKey(ValueKey('conflict-peer-${peerA.id}'));
    final cardB = find.byKey(ValueKey('conflict-peer-${peerB.id}'));

    // Fail the next lan.pairs.v1 write once so save-failure retry flow triggers.
    store.failNextPairsWrite = true;
    await tester.tap(find.descendant(of: cardB, matching: find.text('移除记录')));
    await tester.pumpAndSettle();
    await tester.tap(find.widgetWithText(ORButton, '移除记录').last);
    await tester.pumpAndSettle();
    expect(find.textContaining('本机配对记录保存失败'), findsOneWidget);

    // Retry succeeds -> LegacyB removed, LegacyA still present.
    await tester.tap(find.text('重试'));
    await tester.pumpAndSettle();
    expect(state.lan.conflictedPairs.containsKey(peerB.id), isFalse);
    expect(state.lan.conflictedPairs.containsKey(peerA.id), isTrue);
    expect(cardB, findsNothing);
    expect(cardA, findsOneWidget);

    // Tap Pair again on LegacyA -> sends probe/pair command and closes dialog.
    await tester.tap(find.descendant(of: cardA, matching: find.text('重新配对')));
    await tester.pumpAndSettle();
    expect(cardA, findsNothing);
    expect(
      bridge.commands.any(
        (c) =>
            (c['kind'] == 'discover' ||
                c['kind'] == 'probe' ||
                c['kind'] == 'pair') &&
            c.toString().contains('192.168.1.50:12345'),
      ),
      isTrue,
    );
  });

  testWidgets('#16 冲突弹窗打开或二次确认期间设备完成重新配对时自动更新且不误删活跃配对', (tester) async {
    final peerA = LanPeer('a' * 32, 'LegacyHostA', 'windows', '1' * 64)
      ..alias = '办公室电脑';
    final peerB = LanPeer('b' * 32, 'LegacyHostB', 'windows', '2' * 64);
    final now = DateTime.now().millisecondsSinceEpoch;
    final (bridge, state, _) = await createState(tester, initialPrefs: {
      'lan.pairs.v1': [jsonEncode(peerA.saved), jsonEncode(peerB.saved)],
      'lan.revoked.v1': [
        jsonEncode({...peerA.identity, 'at': now}),
        jsonEncode({...peerB.identity, 'at': now}),
      ],
    });
    addTearDown(state.dispose);
    installLanDialogs(state);
    await tester.pumpWidget(wrap(state, const Locale('zh'), const SizedBox.shrink()));
    await tester.pumpAndSettle();

    final cardA = find.byKey(ValueKey('conflict-peer-${peerA.id}'));
    final cardB = find.byKey(ValueKey('conflict-peer-${peerB.id}'));
    expect(cardA, findsOneWidget);
    expect(cardB, findsOneWidget);
    expect(find.descendant(of: cardA, matching: find.text('办公室电脑')), findsOneWidget);

    // 1. Open remove confirmation for peerA, then peerA completes pairing while confirm is open.
    await tester.tap(find.descendant(of: cardA, matching: find.text('移除记录')));
    await tester.pumpAndSettle();
    expect(find.textContaining('办公室电脑'), findsWidgets);

    state.lan.receive({
      'kind': 'paired',
      'device': peerA.identity,
      'token': 'fresh-token-a',
    });
    await tester.pumpAndSettle();

    // User confirms the stale confirmation dialog -> MUST NOT unpair newly paired peerA.
    await tester.tap(find.widgetWithText(ORButton, '移除记录').last);
    await tester.pumpAndSettle();
    expect(state.lan.paired.containsKey(peerA.id), isTrue);
    expect(state.lan.paired[peerA.id]?.token, 'fresh-token-a');
    expect(state.lan.conflictedPairs.containsKey(peerA.id), isFalse);
    expect(bridge.commands.any((c) => c['kind'] == 'forget'), isFalse);
    expect(cardA, findsNothing);
    expect(cardB, findsOneWidget);

    // 2. peerB completes pairing externally while dialog is open -> dialog auto-closes cleanly.
    state.lan.receive({
      'kind': 'paired',
      'device': peerB.identity,
      'token': 'fresh-token-b',
    });
    await tester.pumpAndSettle();
    expect(state.lan.paired.containsKey(peerB.id), isTrue);
    expect(cardB, findsNothing);
    expect(find.text('检测到无法确认先后的旧配对与撤销记录，已暂停自动信任。如需继续使用请重新配对。'), findsNothing);
  });

  testWidgets('#16 跨网邀请进行中阻止冲突重配，取消探测后不残留重配状态', (tester) async {
    debugDefaultTargetPlatformOverride = TargetPlatform.windows;
    addTearDown(() => debugDefaultTargetPlatformOverride = null);
    final peer = LanPeer('c' * 32, 'LegacyInviteGuard', 'windows', '3' * 64)
      ..remember('192.168.1.60:12345');
    final now = DateTime.now().millisecondsSinceEpoch;
    final (bridge, state, _) = await createState(tester, initialPrefs: {
      'lan.pairs.v1': [jsonEncode(peer.saved)],
      'lan.revoked.v1': [jsonEncode({...peer.identity, 'at': now})],
    });
    addTearDown(state.dispose);
    installLanDialogs(state);
    await tester.pumpWidget(wrap(state, const Locale('zh'), const SizedBox.shrink()));
    await tester.pumpAndSettle();

    final card = find.byKey(ValueKey('conflict-peer-${peer.id}'));
    expect(card, findsOneWidget);

    // 1. Active temporary invite blocks pair-again without closing the conflict dialog.
    expect(state.lan.showBlindInvite(true, temporary: true), isTrue);
    await tester.pump();
    await tester.tap(find.descendant(of: card, matching: find.text('重新配对')));
    await tester.pump();
    expect(card, findsOneWidget);
    expect(find.textContaining('当前有进行中的跨网邀请'), findsOneWidget);
    expect(
      bridge.commands.any((c) => c['kind'] == 'probe' || c['kind'] == 'pair'),
      isFalse,
    );
    await tester.pump(const Duration(seconds: 4));

    // 2. Cancel invite -> pair-again now starts probe and closes dialog.
    expect(state.lan.showBlindInvite(false), isTrue);
    await tester.pump();
    await tester.tap(find.descendant(of: card, matching: find.text('重新配对')));
    await tester.pumpAndSettle();
    expect(card, findsNothing);
    expect(state.lan.connecting, contains('192.168.1.60:12345'));

    // 3. Cancel the address probe manually -> later unrelated pairing failure MUST NOT reopen conflict dialog.
    state.lan.cancelAddress();
    await tester.pump();
    state.lan.receive({'kind': 'failed', 'reason': 'offline'});
    await tester.pumpAndSettle();
    expect(find.byKey(ValueKey('conflict-peer-${peer.id}')), findsNothing);
    await tester.pump(const Duration(seconds: 4));
  });

  for (final locale in [const Locale('zh'), const Locale('en')]) {
    testWidgets(
      'P0 #7 temporary assist confirmation dialog accurately lists scope (${locale.languageCode})',
      (tester) async {
        debugDefaultTargetPlatformOverride = TargetPlatform.windows;
        addTearDown(() => debugDefaultTargetPlatformOverride = null);
        final (bridge, state, _) = await createState(tester);
        addTearDown(state.dispose);
        installLanDialogs(state);

        await tester.pumpWidget(wrap(state, locale, const SizedBox.shrink()));
        await tester.pumpAndSettle();
        final s = S.of(rootNavigatorKey.currentContext!);
        final peer = LanPeer('c' * 32, 'PeerPC', 'windows', 'b' * 64);

        final cases = <(String, bool, BlindSharePermissions?, List<bool>?)>[
          ('default', true, const BlindSharePermissions(), [true, true, false, false, false]),
          ('all-off', true, const BlindSharePermissions(clipboard: false, audio: false), [false, false, false, false, false]),
          (
            'custom',
            true,
            const BlindSharePermissions(clipboard: false, audio: true, files: true, microphone: true, gamepad: true),
            [false, true, true, true, true],
          ),
          ('controller-unknown', false, null, null),
        ];

        for (final (name, incoming, perms, expectedFlags) in cases) {
          if (incoming) {
            expect(state.lan.showBlindInvite(true, temporary: true), isTrue, reason: name);
          } else {
            expect(state.lan.pairBlind('001234567', temporary: true), isTrue, reason: name);
          }
          state.lan.receive({
            'kind': 'confirm',
            'id': 'q-$name',
            'device': peer.identity,
            'code': '123456',
            'incoming': incoming,
            'temporary': true,
            if (perms != null) 'permissions': perms.toJson(),
          });
          await tester.pumpAndSettle();

          if (expectedFlags == null) {
            expect(find.text(s.blindShareConfirmUnknown), findsOneWidget, reason: name);
            expect(find.text(s.blindSharePermAllowed), findsNothing, reason: name);
          } else {
            expect(find.text(s.blindShareConfirmIntro), findsOneWidget, reason: name);
            expect(find.text(s.blindPermClipboard), findsOneWidget, reason: name);
            expect(find.text(s.blindPermAudio), findsOneWidget, reason: name);
            expect(find.text(s.blindPermFiles), findsOneWidget, reason: name);
            expect(find.text(s.blindPermMicrophone), findsOneWidget, reason: name);
            expect(find.text(s.blindPermGamepad), findsOneWidget, reason: name);
            final allowedCount = expectedFlags.where((v) => v).length;
            final deniedCount = expectedFlags.where((v) => !v).length;
            expect(find.text(s.blindSharePermAllowed), findsNWidgets(allowedCount), reason: name);
            expect(find.text(s.blindSharePermDenied), findsNWidgets(deniedCount), reason: name);
          }

          // Deny to close cleanly before next case.
          await tester.tap(find.text(s.deny));
          await tester.pumpAndSettle();
          state.lan.receive({'kind': 'failed'});
          await tester.pump();
          expect(bridge.commands.where((c) => c['kind'] == 'answer').last['allow'], isFalse);
        }
      },
    );
  }

  testWidgets('P0 #8 + #3 BlindAssistPage preserves long-term switch and frees idle invite on leave', (tester) async {
    debugDefaultTargetPlatformOverride = TargetPlatform.windows;
    addTearDown(() => debugDefaultTargetPlatformOverride = null);
    final (_, state, prefs) = await createState(tester);
    addTearDown(state.dispose);

    // 1. Long-term cross-network OFF: entering BlindAssistPage does NOT turn it on or auto-invite.
    await tester.pumpWidget(wrap(state, const Locale('zh'), const BlindAssistPage()));
    await tester.pumpAndSettle();
    final s = S.of(rootNavigatorKey.currentContext!);
    expect(state.lan.blindEnabled, isFalse);
    expect(state.lan.blindInviting, isFalse);
    expect(prefs.getBool('lan.blindEnabled.v1'), isNull);
    expect(find.text(s.blindAssistTempNetworkHint), findsOneWidget);
    expect(find.text(s.blindAssistGenerateCode), findsOneWidget);

    // Explicitly generating temporary code keeps long-term switch OFF.
    await tester.tap(find.text(s.blindAssistGenerateCode));
    await tester.pump();
    expect(state.lan.blindInviting, isTrue);
    expect(state.lan.assistActive, isTrue);
    expect(state.lan.blindEnabled, isFalse);
    expect(prefs.getBool('lan.blindEnabled.v1'), isNull);

    // Switching to LanPairingPage cancels the idle temporary invite so LAN pairing is usable.
    await tester.pumpWidget(wrap(state, const Locale('zh'), const LanPairingPage()));
    await tester.pumpAndSettle();
    expect(state.lan.blindInviting, isFalse);
    expect(state.lan.assistActive, isFalse);
    expect(state.lan.blindEnabled, isFalse);

    // 2. Long-term cross-network ON: entering auto-requests; leaving cancels idle invite and keeps switch ON.
    expect(await state.lan.setBlindEnabled(true), isTrue);
    await tester.pumpWidget(wrap(state, const Locale('zh'), const BlindAssistPage()));
    await tester.pumpAndSettle();
    expect(state.lan.blindInviting, isTrue);
    expect(state.lan.blindEnabled, isTrue);

    await tester.pumpWidget(wrap(state, const Locale('zh'), const LanPairingPage()));
    await tester.pumpAndSettle();
    expect(state.lan.blindInviting, isFalse);
    expect(state.lan.blindEnabled, isTrue);
    expect(prefs.getBool('lan.blindEnabled.v1'), isTrue);
  });

  test('P0 #7 negotiated accepted event controls mic/gamepad toast labels', () {
    // Source-level contract guard: both desktop and mobile session views must
    // inspect the negotiated accepted event fields (e['microphone'], e['gamepad']),
    // never assuming unconfirmed host selection from sharePermissions.
    final remoteScreen =
        File('lib/pages/remote_screen.dart').readAsStringSync();
    final phoneViewer =
        File('lib/pages/phone_session_viewer.dart').readAsStringSync();
    expect(remoteScreen, contains("e['microphone'] == true"));
    expect(remoteScreen, contains("e['gamepad'] == true"));
    expect(remoteScreen, isNot(contains('sharePermissions?.microphone == true')));
    expect(remoteScreen, isNot(contains('sharePermissions?.gamepad == true')));
    expect(phoneViewer, contains("e['microphone'] == true"));
    expect(phoneViewer, contains("e['gamepad'] == true"));
    expect(phoneViewer, isNot(contains('sharePermissions?.microphone == true')));
    expect(phoneViewer, isNot(contains('sharePermissions?.gamepad == true')));
  });

  testWidgets('#06 LanDirectory sends ackUnpair and replies after local save', (
    tester,
  ) async {
    final peer = LanPeer('b' * 32, 'PeerPC', 'windows', 'c' * 64);
    final prefs = _FlakyPrefs({
      'lan.pairs.v1': [jsonEncode(peer.saved)],
    });
    final messenger = tester.binding.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(nativeChannel, (_) async => 'TestPC');
    messenger.setMockMethodCallHandler(vaultChannel, (call) async => switch (call.method) {
      'unlockVaultRead' => 'f' * 64,
      'unlockVaultWrite' => true,
      _ => null,
    });
    addTearDown(() {
      messenger.setMockMethodCallHandler(nativeChannel, null);
      messenger.setMockMethodCallHandler(vaultChannel, null);
      AppState.testLanBridge = null;
    });
    final bridge = _FakeBridge();
    AppState.testLanBridge = (_, _) async => bridge;
    final state = AppState(appearance: ORAppearance());
    addTearDown(state.dispose);
    await state.lan.start(
      prefs,
      LocalDevice(id: 'd' * 32, name: 'Me', platform: 'windows'),
    );
    final initCmd = bridge.commands.firstWhere((c) => c['kind'] == 'init');
    expect(initCmd['ackUnpair'], isTrue);
    bridge._events.add({
      'kind': 'ready',
      'localPin': 'f' * 64,
      'port': 0,
      'origin': 'http://127.0.0.1:4567',
      'token': 'lan:host',
      'bindings': {peer.id: 'lan:tok1'},
    });
    await tester.pump();

    // Persistence failure replies false.
    prefs.failNextPairsWrite = true;
    bridge._events.add({
      'kind': 'unpaired',
      'id': peer.id,
      'token': 'lan:tok1',
      'ref': 'ack-1',
    });
    await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 20)));
    final failReply = bridge.commands.lastWhere(
      (c) => c['kind'] == 'reply' && c['ref'] == 'ack-1',
    );
    expect(failReply['data'], isFalse);

    // Re-pair and succeed persistence -> replies true.
    bridge._events.add({
      'kind': 'paired',
      'device': peer.identity,
      'token': 'lan:tok2',
    });
    await tester.pump();
    bridge._events.add({
      'kind': 'unpaired',
      'id': peer.id,
      'token': 'lan:tok2',
      'ref': 'ack-2',
    });
    await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 20)));
    final okReply = bridge.commands.lastWhere(
      (c) => c['kind'] == 'reply' && c['ref'] == 'ack-2',
    );
    expect(okReply['data'], isTrue);
  });

  test('#07 MobileDownloads guards recursive delete when any file is skipped or unpublished', () {
    final src = File('lib/file_transfer/mobile_downloads.dart').readAsStringSync();
    expect(src, contains('var skipped = false;'));
    expect(src, contains('skipped = true;'));
    expect(src, contains('!skipped &&'));
    expect(src, contains('added.length == files.length'));
    expect(src, contains('on MissingPluginException'));
  });

  test('#15 RemoteTarget.withMode and withVerificationCode preserve resolveServer', () {
    var url = 'http://127.0.0.1:8000';
    final initial = RemoteTarget(
      server: url,
      resolveServer: () => url,
      token: 'lan:example',
      target: 'a',
      source: 'b',
      mode: 'view',
    );
    final withMode = initial.withMode('control');
    final withCode = initial.withVerificationCode('123456', save: true);

    url = 'http://127.0.0.1:8001';
    expect(initial.currentServer, 'http://127.0.0.1:8001');
    expect(withMode.currentServer, 'http://127.0.0.1:8001');
    expect(withMode.toArguments()['server'], 'http://127.0.0.1:8001');
    expect(withCode.currentServer, 'http://127.0.0.1:8001');
    expect(withCode.toArguments()['server'], 'http://127.0.0.1:8001');
  });

  testWidgets('#16 MobileFilesPage reports backend failed entries on remote_delete', (
    tester,
  ) async {
    final service = _MobileDeleteFakeService();
    addTearDown(service.dispose);
    await tester.pumpWidget(
      MaterialApp(
        theme: ORTheme.build(brightness: Brightness.light),
        home: MobileFilesPage(service: service, deviceName: 'Remote PC'),
      ),
    );
    await tester.pumpAndSettle();

    await tester.longPress(find.text('locked.txt'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Delete'));
    await tester.pumpAndSettle();
    // Confirm inside ORDialog.
    await tester.tap(
      find.descendant(
        of: find.descendant(of: find.byType(ORDialog), matching: find.byType(ORButton)),
        matching: find.text('Delete'),
      ),
    );
    await tester.pumpAndSettle();

    expect(service.requests.any((r) => r.$1 == 'remote_delete'), isTrue);
    expect(service.requests.any((r) => r.$1 == 'remote_list'), isTrue);
    expect(find.textContaining('/Work/locked.txt'), findsOneWidget);
    expect(find.textContaining('permission denied'), findsOneWidget);
  });

  test('#17 FileTransferService uses currentServer on start and reconnect', () async {
    var url = 'http://127.0.0.1:4100';
    final startedServers = <String>[];
    final fake = _FakeBridge();
    final service = FileTransferService(
      RemoteTarget(
        server: url,
        resolveServer: () => url,
        token: 'lan:tok',
        source: 'phone',
        target: 'host',
      ),
      startProcess: (_, server) async {
        startedServers.add(server);
        return fake;
      },
    );
    addTearDown(service.dispose);

    await service.connect();
    expect(startedServers, ['http://127.0.0.1:4100']);
    expect(fake.commands.last['kind'], 'connect');
    expect(fake.commands.last['server'], 'http://127.0.0.1:4100');

    url = 'http://127.0.0.1:4200';
    await service.connect();
    expect(fake.commands.last['kind'], 'connect');
    expect(fake.commands.last['server'], 'http://127.0.0.1:4200');
  });

  test('#18 file transfer window and tab reject stale credentials after re-pair', () {
    addTearDown(closeFileTransferTabs);
    const oldTarget = RemoteTarget(
      server: 'http://127.0.0.1:4100',
      token: 'lan:old-tok',
      source: 'phone',
      target: 'host-1',
      platform: 'windows',
    );
    const newTarget = RemoteTarget(
      server: 'http://127.0.0.1:4200',
      token: 'lan:new-tok',
      source: 'phone',
      target: 'host-1',
      platform: 'windows',
    );
    final key = fileTransferTargetKey(oldTarget);
    expect(fileTransferTargetKey(newTarget), key);

    final windowArgs = jsonEncode({
      'type': 'files',
      'device': key,
      ...oldTarget.toArguments(),
    });
    expect(filesWindowMatchesTarget(windowArgs, key, oldTarget), isTrue);
    expect(filesWindowMatchesTarget(windowArgs, key, newTarget), isFalse);
    expect(filesWindowMatchesTarget(windowArgs, key, oldTarget, relayOnly: true), isFalse);

    var created = 0;
    FileTransferService make(RemoteTarget t) {
      created++;
      return FileTransferService(t);
    }

    final first = obtainFileTransferTabForTest(oldTarget, createService: () => make(oldTarget));
    final reused = obtainFileTransferTabForTest(oldTarget, createService: () => make(oldTarget));
    expect(identical(reused, first), isTrue);
    expect(created, 1);

    final replaced = obtainFileTransferTabForTest(newTarget, createService: () => make(newTarget));
    expect(identical(replaced, first), isFalse);
    expect(replaced.target.token, 'lan:new-tok');
    expect(created, 2);
  });

  test('#21 MainActivity sanitizes imported filenames while preserving extensions', () {
    final src = File(
      'android/app/src/main/kotlin/org/openremote/app/MainActivity.kt',
    ).readAsStringSync();
    expect(src, contains('internal fun sanitizeImportName('));
    expect(src, contains('sanitizeImportName(displayName)'));
    expect(src, contains('isHighSurrogate'));
    expect(src, contains('return stem + ext'));
  });

  testWidgets('#25 LanDirectory.pinApps rolls back and throws save_failed when save fails', (
    tester,
  ) async {
    const initialApp = QuickLaunchApp('win:0000000000000001', 'Edge');
    const newApp = QuickLaunchApp('win:0000000000000002', 'Code');
    final peer = LanPeer('b' * 32, 'PeerPC', 'windows', 'c' * 64)
      ..apps = const [initialApp];
    final prefs = _FlakyPrefs({
      'lan.pairs.v1': [jsonEncode(peer.saved)],
    });
    final messenger = tester.binding.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(nativeChannel, (_) async => 'TestPC');
    messenger.setMockMethodCallHandler(vaultChannel, (call) async => switch (call.method) {
      'unlockVaultRead' => 'f' * 64,
      'unlockVaultWrite' => true,
      _ => null,
    });
    addTearDown(() {
      messenger.setMockMethodCallHandler(nativeChannel, null);
      messenger.setMockMethodCallHandler(vaultChannel, null);
      AppState.testLanBridge = null;
    });
    AppState.testLanBridge = (_, _) async => _FakeBridge();
    final state = AppState(appearance: ORAppearance());
    addTearDown(state.dispose);
    await state.lan.start(
      prefs,
      LocalDevice(id: 'd' * 32, name: 'Me', platform: 'windows'),
    );

    prefs.failNextPairsWrite = true;
    await expectLater(
      () => state.lan.pinApps(peer.id, const [initialApp, newApp]),
      throwsA(isA<ORClientFailure>().having((e) => e.code, 'code', 'save_failed')),
    );
    expect(
      state.lan.paired[peer.id]!.apps.map((a) => (a.appId, a.name)).toList(),
      [(initialApp.appId, initialApp.name)],
    );
  });
}

class _MobileDeleteFakeService extends FileTransferService {
  _MobileDeleteFakeService()
    : super(
        const RemoteTarget(
          server: 'https://example.invalid',
          token: 'test',
          source: 'phone',
          target: 'remote',
        ),
      ) {
    state = 'connected';
    remote
      ..path = '/Work'
      ..writable = true
      ..entries = [
        FileEntry({
          'path': '/Work/locked.txt',
          'name': 'locked.txt',
          'kind': 'file',
          'ext': 'txt',
          'size': 12,
          'modTime': 1764000000,
          'mutable': true,
        }),
      ];
  }

  final requests = <(String, Map<String, Object?>)>[];

  @override
  Future<Map<String, dynamic>> request(
    String kind, [
    Map<String, Object?> params = const {},
  ]) async {
    requests.add((kind, params));
    if (kind == 'remote_delete') {
      return {
        'deleted': <String>[],
        'failed': {'/Work/locked.txt': 'permission denied'},
      };
    }
    if (kind == 'remote_list') {
      return {
        'list': {
          'path': params['path'] ?? '/Work',
          'parentPath': '/',
          'writable': true,
          'entries': [
            {
              'path': '/Work/locked.txt',
              'name': 'locked.txt',
              'kind': 'file',
              'ext': 'txt',
              'size': 12,
              'modTime': 1764000000,
              'mutable': true,
            },
          ],
        },
      };
    }
    return {};
  }
}

class _FlakyPrefs implements SharedPreferences {
  _FlakyPrefs(Map<String, Object> initial) {
    for (final entry in initial.entries) {
      _data[entry.key] = entry.value is List<String>
          ? List<String>.from(entry.value as List<String>)
          : entry.value;
    }
  }

  final _data = <String, Object>{};
  bool failNextPairsWrite = false;
  int skipRevokedFailures = 0;
  int failRevokedWrites = 0;

  @override
  Future<bool> setStringList(String key, List<String> value) async {
    if (key == 'lan.pairs.v1' && failNextPairsWrite) {
      failNextPairsWrite = false;
      return false;
    }
    if (key == 'lan.revoked.v1' && failRevokedWrites > 0) {
      if (skipRevokedFailures > 0) {
        skipRevokedFailures--;
      } else {
        failRevokedWrites--;
        return false;
      }
    }
    _data[key] = List<String>.from(value);
    return true;
  }

  @override
  List<String>? getStringList(String key) => _data[key] is List<String>
      ? List<String>.from(_data[key] as List<String>)
      : null;

  @override
  Object? get(String key) => _data[key];

  @override
  bool? getBool(String key) => _data[key] as bool?;

  @override
  String? getString(String key) => _data[key] as String?;

  @override
  Future<bool> setBool(String key, bool value) async {
    _data[key] = value;
    return true;
  }

  @override
  Future<bool> setString(String key, String value) async {
    _data[key] = value;
    return true;
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}
