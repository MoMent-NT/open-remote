// SPDX-License-Identifier: GPL-3.0-only
// OpenRemote original portions only. Copyright (c) 2026 pepedd864.
// See LICENSE and NOTICE (GPLv3 section 7(b) attribution). No warranty.
// Third-party materials retain their own licenses. See THIRD_PARTY.md.

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:openremote_app/lan_directory.dart';
import 'package:openremote_app/lan_identity.dart';
import 'package:openremote_client/openremote_client.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const channel = MethodChannel('openremote_native/remote');
  const id = '0123456789abcdef0123456789abcdef';
  late SharedPreferences prefs;
  final calls = <MethodCall>[];
  final store = <String, String>{};
  bool locked = false;
  bool serviceOffline = false;
  String? enrolledPin;

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    prefs = await SharedPreferences.getInstance();
    calls.clear();
    store.clear();
    locked = false;
    serviceOffline = false;
    enrolledPin = null;
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, (call) async {
          calls.add(call);
          if (call.method == 'pairingServiceSupported') return true;
          final key =
              '${(call.arguments as Map)['purpose']}:${(call.arguments as Map)['slot']}';
          if (call.method == 'pairingServiceCertificate') {
            return locked || serviceOffline ? null : 'public-der';
          }
          if (call.method == 'pairingServiceSign') return 'signature';
          if (call.method == 'pairingServiceEnroll') {
            return locked ? null : enrolledPin ?? call.arguments['pin'] ?? 'b' * 64;
          }
          if (locked) return call.method == 'unlockVaultRead' ? null : false;
          switch (call.method) {
            case 'unlockVaultRead':
              return store[key];
            case 'unlockVaultWrite':
              store[key] = (call.arguments as Map)['secret'] as String;
              return true;
            default:
              throw StateError(call.method);
          }
        });
  });

  tearDown(() {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, null);
  });

  test(
    'an unpaired Mac never requests an unlock credential on startup',
    () async {
      final key = LanIdentity(prefs, id, macOS: true);
      final seed = await key.load(hasPairs: false);
      expect(seed, matches(r'^[a-f0-9]{64}$'));
      expect(await key.load(hasPairs: false), seed);
      expect(calls, isEmpty);
      expect(prefs.getKeys(), isEmpty);
      await key.confirm();
      await key.confirm();
      expect(calls.single.method, 'unlockVaultWrite');
      expect((calls.single.arguments as Map)['purpose'], 'lan');
      expect(prefs.getString(prefs.getKeys().single), isNot(seed));
      final next = LanIdentity(prefs, id, macOS: true);
      expect(await next.load(hasPairs: true), seed);
      expect(calls.last.method, 'unlockVaultRead');
      locked = true;
      await expectLater(
        next.load(hasPairs: true),
        throwsA(isA<LanIdentityUnavailable>()),
      );
      expect(store.values.single, seed);
      expect(calls.last.method, 'unlockVaultRead');
    },
  );

  test('declined vault storage prevents approval and permits retry', () async {
    final key = LanIdentity(prefs, id, macOS: true);
    final seed = await key.load(hasPairs: false);
    locked = true;
    await expectLater(key.confirm(), throwsA(isA<LanIdentityUnavailable>()));
    expect(prefs.getKeys(), isEmpty);
    locked = false;
    await key.confirm();
    expect(store.values.single, seed);
  });

  for (final legacy in [true, false]) {
    test('service enrollment preserves old identity, legacy=$legacy', () async {
      const ref = 'lan.identity.mac.v1';
      const slot = 'abcdef01-2345-6789-abcd-ef0123456789';
      if (!legacy) await prefs.setString(ref, slot);
      final key = LanIdentity(prefs, id, macOS: true);
      final pin = 'b' * 64;
      locked = true;
      expect(await key.enroll('approve', pin: pin), isFalse);
      expect(key.servicePin, isNull);
      locked = false;
      expect(await key.enroll('approve', pin: pin), isTrue);
      expect(calls.last.arguments['managed'], !legacy);
      expect(
        calls.last.arguments['slot'],
        legacy ? '01234567-89ab-cdef-0123-456789abcdef' : slot,
      );
      expect(calls.last.arguments.containsKey('secret'), isFalse);
      final next = LanIdentity(prefs, id, macOS: true);
      expect(next.servicePin, pin);
      expect(await next.certificate(pin), 'public-der');
      expect(await next.sign(pin, 'challenge'), 'signature');
      locked = true;
      await expectLater(
        next.certificate(pin),
        throwsA(isA<LanIdentityUnavailable>()),
      );
      await expectLater(
        next.load(hasPairs: true),
        throwsA(isA<LanIdentityUnavailable>()),
      );
      expect(await next.enroll('approve', pin: 'f' * 64), isFalse);
      expect(next.servicePin, pin);
      expect(prefs.getString(ref), legacy ? null : slot);
      expect(calls.any((c) => c.method.startsWith('unlockVault')), isFalse);
    });
  }

  test('a different returned pin never replaces the active identity', () async {
    enrolledPin = 'c' * 64;
    final key = LanIdentity(prefs, id, macOS: true);
    expect(await key.enroll('approve', pin: 'd' * 64), isFalse);
    expect(key.servicePin, isNull);
    expect(calls.single.method, 'pairingServiceEnroll');
  });

  test('the first saved pairing enrolls once for this key, not for every peer', () async {
    final key = LanIdentity(prefs, id, macOS: true);
    await key.load(hasPairs: false);
    final pin = 'd' * 64;
    expect(await key.enroll('approve', pin: pin, automatic: true), isFalse);
    expect(calls, isEmpty);
    await key.confirm();
    expect(await key.enroll('approve', pin: pin, automatic: true), isTrue);
    expect(await key.enroll('approve', pin: pin, automatic: true), isFalse);
    expect(calls.map((c) => c.method), ['unlockVaultWrite', 'pairingServiceEnroll']);
    expect(calls.last.arguments['pin'], pin);
    expect(key.servicePin, pin);
  });

  test('Mac enrolls automatically only after the first pairing is saved', () async {
    final directory = LanDirectory(() {})..confirm = (_, _, _) async => true;
    addTearDown(directory.dispose);
    await directory.start(prefs, LocalDevice(id: id, name: 'Mac', platform: 'macos'));
    final pin = 'd' * 64;
    directory.receive({
      'kind': 'ready', 'localPin': pin, 'origin': 'http://127.0.0.1:4567',
      'token': 'host', 'port': 0, 'bindings': <String, String>{},
    });
    for (final name in ['a', 'b']) {
      final peer = {'id': name * 32, 'name': name, 'platform': 'macos', 'pin': name * 64};
      directory.receive({
        'kind': 'confirm', 'device': peer, 'id': name, 'code': '123456',
      });
      await Future<void>.delayed(Duration.zero);
      if (name == 'a') {
        expect(directory.pairingServiceEnabled, isFalse);
        expect(calls.last.method, 'unlockVaultWrite');
      }
      directory.receive({'kind': 'paired', 'device': peer, 'token': name});
      await Future<void>.delayed(Duration.zero);
      expect(directory.pairingServiceEnabled, isTrue);
      expect(directory.usingPairingService, isFalse); // Keep this session running.
      expect(prefs.getString('lan.identity.service.v1'), pin);
      expect(calls.where((c) => c.method == 'pairingServiceEnroll').single.arguments['pin'], pin);
    }
    expect(prefs.getStringList('lan.pairs.v1'), hasLength(2));
  }, skip: !Platform.isMacOS);

  testWidgets('a saved Mac pairing enrolls on upgrade and never reads the vault again', (tester) async {
    await prefs.setStringList('lan.pairs.v1', [
      jsonEncode({'id': 'e' * 32, 'name': 'peer', 'platform': 'macos', 'pin': 'f' * 64}),
    ]);
    serviceOffline = true; // The service starts slowly after successful install.
    for (var launch = 0; launch < 2; launch++) {
      final directory = LanDirectory(() {});
      try {
        await directory.start(prefs, LocalDevice(id: id, name: 'Mac', platform: 'macos'));
        await tester.pump(const Duration(seconds: 1));
        expect(directory.pairingServiceEnabled, isTrue);
        expect(directory.identityUnavailable, isTrue);
        expect(prefs.getString('lan.identity.service.v1'), 'b' * 64);
        expect(calls.where((c) => c.method == 'pairingServiceEnroll'), hasLength(1));
        expect(calls.last.method, 'pairingServiceCertificate');
        expect(calls.last.arguments['pin'], 'b' * 64);
        expect(calls.any((c) => c.method.startsWith('unlockVault')), isFalse);
      } finally {
        directory.dispose();
      }
    }
  }, skip: !Platform.isMacOS);

  for (final deferred in [false, true]) {
    testWidgets('Mac upgrade does not repeat canceled or deferred authentication, deferred=$deferred', (tester) async {
      final peers = [jsonEncode({
        'id': 'e' * 32, 'name': 'peer', 'platform': 'macos', 'pin': 'f' * 64,
      })];
      await prefs.setStringList('lan.pairs.v1', peers);
      const slot = 'abcdef01-2345-6789-abcd-ef0123456789';
      await prefs.setString('lan.identity.mac.v1', slot);
      final device = LocalDevice(id: id, name: 'Host', platform: 'macos');
      int attempts() => calls.where((c) => c.method == 'pairingServiceEnroll').length;
      locked = true;
      for (var i = 0; i < 2; i++) {
        final directory = LanDirectory(() {}, deferPairingAuthorization: deferred);
        try {
          await directory.start(prefs, device);
          await tester.pump(const Duration(minutes: 1));
          expect(attempts(), deferred ? 0 : 1);
          expect(directory.pairingServiceEnabled, isFalse);
          expect(directory.identityUnavailable, isTrue);
          expect(directory.paired, hasLength(1));
          // Pulling down the device list must not reopen a Keychain dialog.
          directory.refresh();
          await tester.pump();
          expect(calls.any((c) => c.method.startsWith('unlockVault')), isFalse);
          if (i == 1) {
            await directory.retryPairingAuthorization();
            expect(attempts(), deferred ? 1 : 2);
            expect(calls.last.arguments['slot'], slot);
            expect(calls.last.arguments['pin'], isNull);
          }
          expect(prefs.getStringList('lan.pairs.v1'), peers);
          expect(prefs.getString('lan.identity.mac.v1'), slot);
          expect(calls.any((c) => c.method.startsWith('unlockVault')), isFalse);
          if (i == 1) {
            directory.refresh(fromPairingPage: true);
            await tester.pump();
            expect(calls.last.method, 'unlockVaultRead');
            expect(calls.last.arguments['slot'], slot);
            expect(directory.identityUnavailable, isTrue);
          }
        } finally {
          directory.dispose();
        }
      }
    }, skip: !Platform.isMacOS);
  }

  testWidgets('a cold service retries only the pinned identity and backs off', (
    tester,
  ) async {
    const ref = 'lan.identity.service.v1';
    final pin = 'b' * 64;
    await prefs.setString(ref, pin);
    locked = true;
    final directory = LanDirectory(() {});
    try {
      await directory.start(
        prefs,
        LocalDevice(id: id, name: 'Host', platform: 'macos'),
      );
      int attempts() =>
          calls.where((c) => c.method == 'pairingServiceCertificate').length;
      var count = 1;
      expect(attempts(), count);
      for (final seconds in [1, 2, 4, 8, 16, 30, 30]) {
        await tester.pump(Duration(milliseconds: 1000 * seconds - 1));
        expect(attempts(), count);
        await tester.pump(const Duration(milliseconds: 1));
        expect(attempts(), ++count);
        expect(directory.identityUnavailable, isTrue);
        expect(directory.ready, isFalse);
        expect(calls.last.arguments['pin'], pin);
      }
      // A pending service retry cannot use a replacement identity or
      // silently switch to the interactive vault.
      await prefs.remove(ref);
      await tester.pump(const Duration(seconds: 31));
      expect(attempts(), count);
      expect(calls.any((c) => c.method.startsWith('unlockVault')), isFalse);
    } finally {
      directory.dispose();
    }
  }, skip: !Platform.isMacOS);

  testWidgets(
    'unresponsive pairingServiceSupported does not deadlock LAN startup',
    (tester) async {
      const nativeChannel = MethodChannel('openremote_native');
      final messenger =
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      messenger.setMockMethodCallHandler(nativeChannel, (call) async {
        if (call.method == 'computerName') return 'Mac';
        return null;
      });
      addTearDown(
        () => messenger.setMockMethodCallHandler(nativeChannel, null),
      );
      messenger.setMockMethodCallHandler(channel, (call) async {
        calls.add(call);
        if (call.method == 'pairingServiceSupported') {
          return Completer<bool>().future;
        }
        if (call.method == 'unlockVaultRead') return null;
        return null;
      });

      // Unpaired startup should not block waiting on pairingServiceSupported.
      final unpaired = LanDirectory(() {});
      try {
        await unpaired.start(
          prefs,
          LocalDevice(id: id, name: 'Mac', platform: 'macos'),
        );
        expect(unpaired.failed, isTrue);
        expect(unpaired.searching, isFalse);
      } finally {
        unpaired.dispose();
      }

      // Paired startup bounds pairingServiceSupported instead of hanging.
      await prefs.setStringList('lan.pairs.v1', [
        jsonEncode({
          'id': 'e' * 32,
          'name': 'peer',
          'platform': 'macos',
          'pin': 'f' * 64,
        }),
      ]);
      final pairedDir = LanDirectory(() {});
      try {
        unawaited(
          pairedDir.start(
            prefs,
            LocalDevice(id: id, name: 'Mac', platform: 'macos'),
          ),
        );
        await tester.pump(const Duration(milliseconds: 1999));
        expect(calls.where((c) => c.method == 'unlockVaultRead'), isEmpty);
        await tester.pump(const Duration(milliseconds: 1));
        expect(calls.where((c) => c.method == 'unlockVaultRead'), hasLength(1));
        expect(pairedDir.identityUnavailable, isTrue);
        expect(pairedDir.failed, isTrue);
        expect(pairedDir.searching, isFalse);
      } finally {
        pairedDir.dispose();
      }
    },
    skip: !Platform.isMacOS,
  );

  test('legacy paired identities are read without replacement', () async {
    final existing = LanIdentity(prefs, id, macOS: true);
    await expectLater(
      existing.load(hasPairs: true),
      throwsA(isA<LanIdentityUnavailable>()),
    );
    expect(calls.single.method, 'unlockVaultRead');
    final seed = 'e' * 64;
    store['null:01234567-89ab-cdef-0123-456789abcdef'] = seed;
    expect(await existing.load(hasPairs: true), seed);
    expect(store, hasLength(1));
  });

  test(
    'non-Mac installations retain their existing native vault slot',
    () async {
      final key = LanIdentity(prefs, id, macOS: false);
      final seed = await key.load(hasPairs: false);
      await key.confirm();
      expect(store['null:01234567-89ab-cdef-0123-456789abcdef'], seed);
      expect(prefs.getKeys(), isEmpty);
      expect(await key.load(hasPairs: true), seed);
    },
  );
}
