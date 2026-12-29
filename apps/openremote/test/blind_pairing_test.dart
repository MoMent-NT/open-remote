// SPDX-License-Identifier: GPL-3.0-only
// OpenRemote original portions only. Copyright (c) 2026 pepedd864.
// See LICENSE and NOTICE (GPLv3 section 7(b) attribution). No warranty.
// Third-party materials retain their own licenses. See THIRD_PARTY.md.

import 'dart:async';
import 'dart:convert';

import 'package:flutter/foundation.dart' show debugDefaultTargetPlatformOverride;
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:openremote_app/blind_pairing.dart';
import 'package:openremote_app/file_transfer/files_process.dart';
import 'package:openremote_app/lan_directory.dart';
import 'package:openremote_client/openremote_client.dart';
import 'package:shared_preferences/shared_preferences.dart';

const _origin = defaultBlindOrigin;
final _ticket = 'a' * 64, _pin = 'b' * 64;
final _link = 'openremote://blind?ticket=$_ticket&pin=$_pin';
final _host = LanPeer('c' * 32, 'Host', 'windows', _pin);
final _invite = {
  'kind': 'blind-invite',
  'temporary': false,
  'code': '01234567',
  'origin': _origin,
  'ticket': _ticket,
  'pin': _pin,
};

class _Bridge implements FilesProcess {
  final commands = <Map<String, Object?>>[];
  final _events = StreamController<LanJson>(sync: true);

  @override
  Stream<LanJson> get events => _events.stream;

  @override
  void send(Map<String, Object?> command) => commands.add(command);

  @override
  void stop() => _events.close();
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late SharedPreferences prefs;
  late _Bridge bridge;
  const vault = MethodChannel('openremote_native/remote');
  const native = MethodChannel('openremote_native');
  final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    prefs = await SharedPreferences.getInstance();
    messenger.setMockMethodCallHandler(native, (call) async => 'Test');
    messenger.setMockMethodCallHandler(vault, (call) async => switch (call.method) {
      'unlockVaultRead' => 'f' * 64,
      'unlockVaultWrite' => true,
      _ => null,
    });
  });

  tearDown(() {
    messenger.setMockMethodCallHandler(native, null);
    messenger.setMockMethodCallHandler(vault, null);
  });

  /// 换一组已保存的设置，再取回同一个偏好实例。
  Future<void> seed(Map<String, Object> values) async {
    SharedPreferences.setMockInitialValues(values);
    prefs = await SharedPreferences.getInstance();
  }

  Future<LanDirectory> start() async {
    bridge = _Bridge();
    final lan = LanDirectory(() {}, startBridge: (_, _) async => bridge);
    await lan.start(prefs, LocalDevice(id: 'd' * 32, name: 'Me', platform: 'windows'));
    expect(bridge.commands.single['kind'], 'init');
    lan.origin = 'http://127.0.0.1:4567';
    return lan;
  }

  LanJson presence({bool online = true, String usage = '', String origin = _origin}) => {
    'kind': 'blind-presence',
    'id': _host.id,
    'origin': origin,
    'online': online,
    'usage': usage,
  };

  void paired(LanDirectory lan) => lan.receive({
    'kind': 'paired',
    'device': _host.identity,
    'token': 'lan:binding',
  });

  test('内置地址固定且不为空，只接受 HTTPS 站点地址', () {
    expect(defaultBlindOrigin, 'https://openremote.m2nt.xyz');
    expect(builtinBlindOrigin(), defaultBlindOrigin);
    expect(builtinBlindOrigin(), isNotEmpty);
    expect(normalizeBlindOrigin('  '), '');
    expect(
      normalizeBlindOrigin(' HTTPS://Signal.Example.Test:443/ '),
      'https://signal.example.test',
    );
    expect(normalizeBlindOrigin('$_origin:8443/'), '$_origin:8443');
    expect(normalizeBlindOrigin('https://[::1]:8443/'), 'https://[::1]:8443');
    for (final value in [
      'http://localhost', 'wss://test', 'signal.example.test', 'https://',
      'https://test:0', 'https://test:65536', 'https://test:', 'https://a b',
      'https://user:test@test', 'https://@test', 'https://a..b',
      '$_origin/a', '$_origin/../', '$_origin?', '$_origin?token=x', '$_origin#',
    ]) {
      expect(normalizeBlindOrigin(value), isNull, reason: value);
    }
  });

  test('邀请只携带一次性票据和指纹，拒绝重复字段和额外地址', () {
    expect(BlindInvite.parse(' $_link ')!.link, _link);
    expect(BlindInvite.parse('openremote://blind?pin=$_pin&ticket=$_ticket')!.link, _link);
    final query = Uri.parse(BlindInvite.parse(_link)!.link).queryParameters;
    expect(query.keys, unorderedEquals(['ticket', 'pin']));
    expect(query['ticket'], matches(RegExp(r'^[a-f0-9]{64}$')));
    expect(query['pin'], matches(RegExp(r'^[a-f0-9]{64}$')));
    for (final raw in [
      _link.replaceFirst('blind', 'lan'), _link.replaceFirst('blind', 'blind/'),
      _link.replaceFirst('blind', 'a@blind'), _link.replaceFirst('blind', 'blind:443'),
      _link.replaceFirst(_ticket, '0' * 63), _link.replaceFirst(_pin, 'z' * 64),
      '$_link&pin=$_pin', '$_link&origin=$_origin', '$_link#x', '$_link&',
      'openremote://blind?ticket=$_ticket', 'openremote://blind?pin=$_pin&pin=$_pin',
    ]) {
      expect(BlindInvite.parse(raw), isNull);
    }
  });

  testWidgets('默认关闭，开启即用内置地址并在下次初始化恢复', (tester) async {
    var lan = await start();
    expect(lan.blindEnabled, isFalse);
    expect(bridge.commands.single['blindOrigin'], '');
    expect(lan.pairBlind(_link), isFalse);
    expect(await lan.setBlindEnabled(false), isTrue);
    expect(bridge.commands, hasLength(1));
    expect(await lan.setBlindEnabled(true), isTrue);
    expect(lan.blindOrigin, _origin);
    expect(bridge.commands.last, {'kind': 'blind-config', 'blindOrigin': _origin});
    expect(await lan.setBlindEnabled(true), isTrue);
    expect(bridge.commands, hasLength(2));
    expect(prefs.getBool('lan.blindEnabled.v1'), isTrue);
    expect(prefs.getString('lan.blindOrigin.v1'), _origin);
    lan.receive(presence());
    expect(lan.paired, isEmpty);
    paired(lan);
    lan.receive(presence(usage: 'account'));
    expect(lan.paired.values.single.accountSession, isTrue);
    lan.dispose();

    lan = await start();
    expect(lan.blindEnabled, isTrue);
    expect(bridge.commands.single['blindOrigin'], _origin);
    final peer = lan.paired.values.single;
    expect(peer.blindOnline, isFalse);
    expect(peer.token, isNull);
    peer.token = 'lan:binding';
    lan.receive(presence(origin: 'https://other.test'));
    expect(peer.online, isFalse);
    lan.receive(presence());
    expect(peer.online, isTrue);
    expect(lan.access(peer.id), peer.token);
    lan.dispose();
  });

  testWidgets('关掉开关只停连接，持久化里的地址保持不变，重新打开用同一个地址', (tester) async {
    var lan = await start();
    await lan.setBlindEnabled(true);
    paired(lan);
    lan.receive(presence());
    expect(lan.paired.values.single.online, isTrue);

    expect(await lan.setBlindEnabled(false), isTrue);
    expect(lan.blindEnabled, isFalse);
    expect(lan.blindOrigin, '');
    expect(bridge.commands.last, {'kind': 'blind-config', 'blindOrigin': ''});
    expect(prefs.getBool('lan.blindEnabled.v1'), isFalse);
    expect(prefs.getString('lan.blindOrigin.v1'), _origin);
    lan.receive(presence());
    expect(lan.paired.values.single.online, isFalse);
    lan.dispose();

    lan = await start();
    expect(lan.blindEnabled, isFalse);
    expect(bridge.commands.single['blindOrigin'], '');
    expect(await lan.setBlindEnabled(true), isTrue);
    expect(lan.blindOrigin, _origin);
    expect(bridge.commands.last, {'kind': 'blind-config', 'blindOrigin': _origin});
    expect(prefs.getString('lan.blindOrigin.v1'), _origin);
    lan.dispose();
  });

  testWidgets('保存过合法地址的老用户视为已开启，连接改用内置地址', (tester) async {
    await seed({'lan.blindOrigin.v1': 'https://signal.example.test'});
    final lan = await start();
    expect(lan.blindEnabled, isTrue);
    expect(lan.blindOrigin, _origin);
    expect(bridge.commands.single['blindOrigin'], _origin);
    expect(prefs.getString('lan.blindOrigin.v1'), _origin);
    expect(prefs.getBool('lan.blindEnabled.v1'), isNull);
    lan.dispose();
  });

  testWidgets('保存的地址非法或开关已关时不启用跨网', (tester) async {
    await seed({'lan.blindOrigin.v1': 'http://signal.example.test'});
    var lan = await start();
    expect(lan.blindEnabled, isFalse);
    expect(bridge.commands.single['blindOrigin'], '');
    lan.dispose();

    await seed({
      'lan.blindOrigin.v1': 'https://signal.example.test',
      'lan.blindEnabled.v1': false,
    });
    lan = await start();
    expect(lan.blindEnabled, isFalse);
    expect(bridge.commands.single['blindOrigin'], '');
    expect(prefs.getString('lan.blindOrigin.v1'), 'https://signal.example.test');
    lan.dispose();
  });

  testWidgets('跨网单独上报占用，局域网优先，跨网不能调用局域网服务', (tester) async {
    final lan = await start();
    await lan.setBlindEnabled(true);
    paired(lan);
    final peer = lan.paired.values.single;
    final saved = jsonEncode(peer.saved);
    lan.receive(presence(usage: 'account'));
    expect(peer.accountSession, isTrue);
    expect(peer.address, isNull);
    expect(peer.lastSeen, isNull);
    expect(peer.trusted, isFalse);
    expect(lan.seen, isEmpty);
    expect(jsonEncode(peer.saved), saved);
    expect(lan.addAddress('192.168.1.9:1234'), isTrue);
    lan.cancelAddress();
    peer.tools = true;
    peer.wake = {'mac': 'test'};
    expect(peer.merge(null).tools, isFalse);
    expect(peer.merge(null).canWake, isFalse);
    for (final op in ['profile', 'catalog', 'restart', 'shutdown', 'wake']) {
      await expectLater(lan.call(peer.id, op), throwsA(isA<ORClientFailure>()));
    }
    expect(bridge.commands.where((e) => e['kind'] == 'call'), isEmpty);
    lan.receive({
      'kind': 'seen', 'device': peer.identity, 'trusted': true,
      'address': '192.168.1.9:1234', 'usage': 'lan',
    });
    final seen = peer.lastSeen;
    final call = bridge.commands.last;
    expect(call['operation'], 'profile');
    lan.receive({'kind': 'result', 'ref': call['ref'], 'data': {'tools': true}});
    await tester.pump();
    expect(peer.localSession, isTrue);
    expect(peer.accountSession, isFalse);
    expect(peer.merge(null).tools, isTrue);
    lan.receive(presence(online: false));
    expect(peer.online, isTrue);
    expect(peer.trusted, isTrue);
    expect(peer.address, '192.168.1.9:1234');
    expect(peer.lastSeen, seen);
    lan.receive(presence(usage: 'account'));
    peer.lastSeen = null;
    expect(peer.accountSession, isTrue);
    lan.receive(presence(usage: 'lan'));
    expect(peer.merge(null).lanBusy, isTrue);
    lan.receive(presence(online: false));
    expect(peer.online, isFalse);
    expect(peer.localSession, isFalse);
    lan.receive(presence());
    lan.forget(peer.id);
    lan.receive(presence());
    expect(lan.paired, isEmpty);
    expect(peer.blindOnline, isFalse);
    lan.dispose();
  });

  testWidgets('仅可见桌面主动发邀请，关闭、失效和成功后清除票据', (tester) async {
    debugDefaultTargetPlatformOverride = TargetPlatform.windows;
    final lan = await start();
    try {
      expect(lan.showBlindInvite(true), isFalse);
      await lan.setBlindEnabled(true);
      expect(bridge.commands.where((e) => e['kind'] == 'blind-invite'), isEmpty);
      lan.setVisible(false);
      expect(lan.showBlindInvite(true), isFalse);
      lan.setVisible(true);
      expect(lan.showBlindInvite(true), isTrue);
      expect(bridge.commands.last, {'kind': 'blind-invite', 'allow': true, 'temporary': false});
      lan.receive({..._invite, 'origin': 'https://other.test'});
      expect(lan.blindInvite, isNull);
      lan.receive(_invite);
      expect(lan.blindInvite!.link, _link);
      expect(lan.blindInvite!.code, '01234567');
      lan.showBlindInvite(false);
      expect(bridge.commands.last, {'kind': 'blind-invite', 'allow': false, 'temporary': false});
      lan.receive(_invite);
      expect(lan.blindInvite, isNull);
      lan.showBlindInvite(true);
      lan.receive(_invite);
      await tester.pump(const Duration(minutes: 5));
      expect(lan.blindInvite, isNull);
      expect(lan.blindError, 'expired');
      expect(bridge.commands.last, {'kind': 'blind-invite', 'allow': false, 'temporary': false});
      lan.showBlindInvite(true);
      lan.receive(_invite);
      lan.receive({'kind': 'blind-error', 'reason': 'invalid', 'origin': _origin});
      expect(lan.blindInvite, isNull);
      expect(lan.blindError, 'invalid');
      lan.showBlindInvite(true);
      lan.receive(_invite);
      paired(lan);
      expect(lan.blindInvite, isNull);
      expect(lan.blindInviting, isFalse);
      expect(lan.blindError, isNull);
      expect(prefs.getStringList('lan.pairs.v1')!.single, isNot(contains(_ticket)));
    } finally {
      lan.dispose();
      debugDefaultTargetPlatformOverride = null;
    }
  });

  const shareLink = 'openremote://share?code=001234567';
  final shared = {
    'kind': 'blind-shared', 'incoming': false,
    'device': _host.identity, 'token': 'lan:once',
  };
  final confirmShare = {
    'kind': 'confirm', 'device': _host.identity, 'id': 'q',
    'code': '123456', 'incoming': false, 'temporary': true,
  };

  testWidgets('数字码保留前导零，临时链接只接受单个九位码', (tester) async {
    final lan = await start();
    addTearDown(lan.dispose);
    await lan.setBlindEnabled(true);
    for (final raw in ['1234567', '1234567890', '1234567a', '1234 5678',
      'openremote://share?code=12345678', '$shareLink&code=123456789',
      '$shareLink#x', '$shareLink&ticket=$_ticket']) {
      expect(lan.pairBlind(raw), isFalse, reason: raw);
    }
    for (final code in ['01234567', '001234567']) {
      expect(lan.pairBlind(' $code '), isTrue);
      expect(
        bridge.commands.last,
        code.length == 9
            ? {
                'kind': 'blind-pair',
                'temporary': true,
                'blindOrigin': _origin,
                'code': code,
              }
            : {'kind': 'blind-pair', 'code': code},
      );
      expect(lan.confirmingShare, code.length == 9);
      lan.receive({'kind': 'failed'});
    }
    expect(lan.addAddress(shareLink), isTrue);
    expect(bridge.commands.last, {
      'kind': 'blind-pair',
      'temporary': true,
      'blindOrigin': _origin,
      'code': '001234567',
    });
  });

  testWidgets('pairBlind 可按 temporary 参数严格区分绑定码与临时共享码', (tester) async {
    final lan = await start();
    addTearDown(lan.dispose);
    await lan.setBlindEnabled(true);
    expect(lan.pairBlind('001234567', temporary: false), isFalse);
    expect(lan.pairBlind(shareLink, temporary: false), isFalse);
    expect(lan.pairBlind('01234567', temporary: true), isFalse);
    expect(lan.pairBlind(_link, temporary: true), isFalse);
    expect(lan.pairBlind('01234567', temporary: false), isTrue);
    expect(bridge.commands.last, {'kind': 'blind-pair', 'code': '01234567'});
    lan.receive({'kind': 'failed'});
    expect(lan.pairBlind('001234567', temporary: true), isTrue);
    expect(bridge.commands.last, {
      'kind': 'blind-pair',
      'temporary': true,
      'blindOrigin': _origin,
      'code': '001234567',
    });
  });

  testWidgets('临时共享权限默认勾选剪切板和音频，修改后持久化并同步给核心', (tester) async {
    var lan = await start();
    expect(lan.sharePermissions.clipboard, isTrue);
    expect(lan.sharePermissions.audio, isTrue);
    expect(lan.sharePermissions.files, isFalse);
    expect(lan.sharePermissions.microphone, isFalse);
    expect(lan.sharePermissions.gamepad, isFalse);
    expect(bridge.commands.single['sharePermissions'], {
      'clipboard': true,
      'audio': true,
      'files': false,
      'microphone': false,
      'gamepad': false,
    });
    const next = BlindSharePermissions(
      clipboard: false,
      audio: true,
      files: true,
      microphone: true,
      gamepad: false,
    );
    await lan.setSharePermissions(next);
    expect(lan.sharePermissions, next);
    expect(bridge.commands.last, {
      'kind': 'blind-share-permissions',
      'sharePermissions': next.toJson(),
    });
    lan.dispose();

    lan = await start();
    expect(lan.sharePermissions, next);
    expect(bridge.commands.single['sharePermissions'], next.toJson());
    lan.dispose();
  });

  testWidgets('临时邀请十分钟失效，确认后被控端只准备一次主机', (tester) async {
    debugDefaultTargetPlatformOverride = TargetPlatform.windows;
    final lan = await start();
    try {
      await lan.setBlindEnabled(true);
      for (final expire in [true, false]) {
        expect(lan.showBlindInvite(true, temporary: true), isTrue);
        expect(bridge.commands.last, {
          'kind': 'blind-invite',
          'allow': true,
          'temporary': true,
          'blindOrigin': _origin,
        });
        lan.receive(_invite);
        expect(lan.blindInvite, isNull);
        lan.receive({'kind': 'blind-invite', 'origin': _origin,
          'temporary': true, 'code': '001234567'});
        await tester.pump(const Duration(minutes: 5));
        expect(lan.blindInvite!.link, shareLink);
        expect(lan.blindInvite!.copyText, '001234567');
        if (expire) {
          await tester.pump(const Duration(minutes: 5));
          expect(lan.blindError, 'expired');
          expect(bridge.commands.last, {'kind': 'blind-invite', 'allow': false, 'temporary': true});
        }
      }
      final roles = <String>[];
      lan.prepare = (role, id) => roles.add(role);
      lan.prepareSharedHost = (peer) => roles.add('shared');
      lan.shared = (_, _) => fail('被控端不能主动连接');
      lan.confirm = (_, code, incoming) async => incoming && code == '123456';
      lan.receive({...confirmShare, 'incoming': true});
      await tester.pump();
      lan.receive({...shared, 'incoming': true});
      expect(lan.blindInviting, isFalse);
      for (final role in ['files', 'terminal', 'host', 'host']) {
        lan.receive({'kind': 'prepare', 'temporary': true, 'role': role, 'id': _host.id});
      }
      expect(roles, ['shared']);
      expect(lan.paired, isEmpty);
      expect(lan.seen, isEmpty);
      expect(prefs.getStringList('lan.pairs.v1'), isNull);
    } finally {
      lan.dispose();
      debugDefaultTargetPlatformOverride = null;
    }
  });

  testWidgets('临时授权核对双方身份后仅消费一次，不覆盖同 ID 的绑定', (tester) async {
    final lan = await start();
    addTearDown(lan.dispose);
    await lan.setBlindEnabled(true);
    paired(lan);
    await tester.pump();
    final saved = prefs.getStringList('lan.pairs.v1');
    final original = lan.paired[_host.id]!;
    final calls = <String>[];
    lan.shared = (peer, token) {
      expect(peer, isNot(same(original)));
      expect(peer.trusted, isFalse);
      calls.add(token);
    };
    bridge.commands.clear();
    for (final allow in [false, true]) {
      expect(lan.pairBlind('001234567'), isTrue);
      lan.confirm = (_, code, incoming) async => allow && !incoming && code == '123456';
      lan.receive(shared);
      lan.receive(confirmShare);
      await tester.pump();
      expect(bridge.commands.last, {'kind': 'answer', 'id': 'q', 'allow': allow});
      lan.receive({...shared, 'incoming': true});
      lan.receive({...shared, 'device': {..._host.identity, 'pin': _ticket}});
      expect(calls, isEmpty);
      lan.receive(shared);
      if (!allow) {
        expect(calls, isEmpty);
        lan.receive({'kind': 'failed'});
      }
    }
    lan.receive(shared);
    expect(calls, ['lan:once']);
    final ended = <String>[];
    lan.sharedViewerEnded = (id, token) => ended.add(token);
    final end = {'kind': 'blind-share-ended', 'incoming': false, 'id': _host.id, 'token': 'lan:once'};
    lan.receive({...end, 'token': 'wrong'});
    lan.receive({...end, 'incoming': true});
    expect(ended, isEmpty);
    lan.receive(end);
    lan.receive(end);
    expect(ended, ['lan:once']);
    expect(lan.pairing, isNull);
    expect(lan.paired[_host.id], same(original));
    expect(original.token, 'lan:binding');
    expect(bridge.commands.where((e) => e['kind'] == 'auto'), isEmpty);
    expect(prefs.getStringList('lan.pairs.v1'), saved);
    expect(prefs.getKeys().map(prefs.get).join(), isNot(contains('lan:once')));
  });

  testWidgets('接收方复用确认与授权流程，失败后可再次配对', (tester) async {
    final lan = await start();
    await lan.setBlindEnabled(true);
    lan.visible = true;
    expect(lan.showBlindInvite(true), isFalse);
    expect(lan.addAddress('$_link&token=x'), isFalse);
    final failures = <String?>[];
    lan.pairingFailed = ([reason]) => failures.add(reason);
    for (final reason in ['unavailable', 'expired', 'invalid', 'declined']) {
      expect(lan.addAddress(_link), isTrue);
      expect(lan.blindPairing, isTrue);
      expect(lan.addAddress(_link), isFalse);
      expect(bridge.commands.last, {
        'kind': 'blind-pair', 'ticket': _ticket, 'device': {'pin': _pin},
      });
      lan.receive({
        'kind': reason == 'declined' ? 'failed' : 'blind-error',
        'reason': reason,
        if (reason != 'declined') 'origin': _origin,
      });
      expect(lan.pairing, isNull);
      expect(failures.last, reason);
    }
    lan.requireApproval = true;
    lan.confirm = (peer, code, incoming) async =>
        peer.id == _host.id && code == '123456' && !incoming;
    expect(lan.pairBlind(_link), isTrue);
    lan.receive({
      'kind': 'confirm', 'device': _host.identity, 'id': 'q',
      'code': '123456', 'incoming': false,
    });
    await tester.pump();
    expect(bridge.commands.last, {'kind': 'answer', 'id': 'q', 'allow': true});
    paired(lan);
    expect(lan.pairing, isNull);
    expect(bridge.commands.last, {'kind': 'auto', 'id': _host.id, 'allow': false});
    expect(prefs.getKeys().map(prefs.get).join(), isNot(contains(_ticket)));
    lan.dispose();
  });

  testWidgets('临时主机只消费对应的一次准备事件，结束事件必须匹配令牌和方向', (tester) async {
    debugDefaultTargetPlatformOverride = TargetPlatform.windows;
    final lan = await start();
    try {
      await lan.setBlindEnabled(true);
      lan.visible = true;
      lan.confirm = (_, _, _) async => true;
      final starts = <LanPeer>[], ends = <LanPeer>[];
      lan.prepareSharedHost = starts.add;
      lan.sharedHostEnded = ends.add;
      expect(lan.showBlindInvite(true, temporary: true), isTrue);
      lan.receive({..._invite, 'temporary': true, 'code': '012345678'});
      expect(lan.blindInvite!.ticket, isEmpty);
      expect(lan.blindInvite!.code, '012345678');
      lan.receive({'kind': 'confirm', 'temporary': true, 'incoming': true,
        'id': 'q', 'device': _host.identity, 'code': '123456'});
      await tester.pump();
      final prepare = {'kind': 'prepare', 'temporary': true, 'role': 'host', 'id': _host.id};
      lan.receive(prepare);
      lan.receive({'kind': 'blind-shared', 'incoming': true, 'device': _host.identity, 'token': 'once'});
      lan.receive({...prepare, 'role': 'files'});
      lan.receive({...prepare, 'temporary': false});
      lan.receive({...prepare, 'id': 'other'});
      expect(starts, isEmpty);
      lan.receive(prepare);
      lan.receive(prepare);
      expect(lan.isSharedHost(starts.single), isTrue);
      final end = {'kind': 'blind-share-ended', 'incoming': true, 'id': _host.id, 'token': 'once'};
      lan.receive({...end, 'token': 'old'});
      lan.receive({...end, 'incoming': false});
      expect(ends, isEmpty);
      lan.receive(end);
      lan.receive(end);
      expect(ends.single, same(starts.single));
      expect(lan.isSharedHost(starts.single), isFalse);
      expect(lan.paired, isEmpty);
      expect(prefs.getKeys().map(prefs.get).join(), isNot(contains('once')));
    } finally {
      lan.dispose();
      debugDefaultTargetPlatformOverride = null;
    }
  });

  testWidgets('会合标识随配对保存，不写入发现和最近设备', (tester) async {
    var lan = await start();
    final room = '5' * 64;
    lan.receive({
      'kind': 'paired', 'device': _host.identity,
      'token': 'lan:binding', 'blindRoom': room,
    });
    await tester.pump();
    expect(lan.paired[_host.id]!.identity, isNot(contains('blindRoom')));
    expect(lan.paired[_host.id]!.remembered, isNot(contains('blindRoom')));
    lan.dispose();
    lan = await start();
    expect(bridge.commands.single['blindRooms'], {_host.id: room});
    final peer = lan.paired[_host.id]!;
    peer.token = 'lan:updated';
    lan.receive({
      'kind': 'blind-room', 'id': _host.id,
      'token': 'lan:stale', 'room': '3' * 64,
    });
    expect(peer.saved['blindRoom'], room);
    lan.receive({
      'kind': 'blind-room', 'id': _host.id,
      'token': peer.token, 'room': '4' * 64,
    });
    expect(peer.saved['blindRoom'], '4' * 64);
    lan.forget(_host.id);
    await tester.pump();
    expect(peer.saved, isNot(contains('blindRoom')));
    lan.dispose();
    lan = await start();
    expect(bridge.commands.single['blindRooms'], isEmpty);
    lan.dispose();
  });

  testWidgets('来源缺失或不属于当前站点的错误不影响邀请和配对', (tester) async {
    debugDefaultTargetPlatformOverride = TargetPlatform.windows;
    final lan = await start();
    try {
      await lan.setBlindEnabled(true);
      lan.visible = true;
      final failures = <String?>[];
      lan.pairingFailed = ([reason]) => failures.add(reason);
      for (final event in [
        {'kind': 'blind-error', 'reason': 'invalid'},
        {'kind': 'blind-error', 'reason': 'invalid', 'origin': 'https://other.test'},
      ]) {
        final reported = failures.length;
        expect(lan.showBlindInvite(true), isTrue);
        lan.receive(_invite);
        expect(lan.blindInvite, isNotNull);
        lan.receive(event);
        expect(lan.blindInviting, isTrue);
        expect(lan.blindInvite, isNotNull);
        expect(lan.blindError, isNull);
        lan.showBlindInvite(false);

        expect(lan.addAddress(_link), isTrue);
        expect(lan.blindPairing, isTrue);
        lan.receive(event);
        expect(lan.blindPairing, isTrue);
        expect(failures, hasLength(reported));
        lan.receive({'kind': 'blind-error', 'reason': 'expired', 'origin': _origin});
        expect(lan.blindPairing, isFalse);
        expect(failures.last, 'expired');
      }
    } finally {
      lan.dispose();
      debugDefaultTargetPlatformOverride = null;
    }
  });

  testWidgets('对端取消配对移除本地记录，本地取消会持久化并同步 revoked', (tester) async {
    var lan = await start();
    final room = '6' * 64;
    final forgotten = <String>[];
    lan.peerForgotten = forgotten.add;
    lan.receive({
      'kind': 'paired', 'device': _host.identity,
      'token': 'lan:tok1', 'blindRoom': room,
    });
    await tester.pump();
    // 令牌不匹配的 unpaired 被忽略。
    lan.receive({'kind': 'unpaired', 'id': _host.id, 'token': 'lan:wrong'});
    expect(lan.paired.containsKey(_host.id), isTrue);
    expect(forgotten, isEmpty);

    // 令牌匹配的 unpaired 移除设备并回调 peerForgotten。
    lan.receive({'kind': 'unpaired', 'id': _host.id, 'token': 'lan:tok1'});
    await tester.pump();
    expect(lan.paired, isEmpty);
    expect(forgotten, [_host.id]);

    // 重新配对后由本端取消：带上 known 地址，并持久化待同步撤销项。
    lan.receive({
      'kind': 'seen', 'device': _host.identity, 'trusted': false,
      'address': '192.168.1.20:41234',
    });
    lan.receive({
      'kind': 'paired', 'device': _host.identity,
      'token': 'lan:tok2', 'blindRoom': room,
    });
    await tester.pump();
    lan.forget(_host.id);
    await tester.pump();
    final forgetCmd = bridge.commands.last;
    expect(forgetCmd['kind'], 'forget');
    expect(forgetCmd['id'], _host.id);
    expect(forgetCmd['addresses'], ['192.168.1.20:41234']);
    lan.dispose();

    // 重启后 init 应携带尚未送达的 revoked。
    lan = await start();
    expect(bridge.commands.single['revoked'], [
      {
        'id': _host.id,
        'pin': _host.pin,
        'platform': _host.platform,
        'blindRoom': room,
      },
    ]);

    // 收到 revoked-done 后持久化记录清除。
    lan.receive({'kind': 'revoked-done', 'id': _host.id, 'pin': _host.pin});
    await tester.pump();
    lan.dispose();
    lan = await start();
    expect(bridge.commands.single.containsKey('revoked'), isFalse);

    // 重新配对同样会清除 pending revocation。
    lan.receive({
      'kind': 'paired', 'device': _host.identity,
      'token': 'lan:tok3', 'blindRoom': room,
    });
    await tester.pump();
    lan.forget(_host.id);
    await tester.pump();
    lan.receive({
      'kind': 'paired', 'device': _host.identity,
      'token': 'lan:tok4', 'blindRoom': room,
    });
    await tester.pump();
    lan.dispose();
    lan = await start();
    expect(bridge.commands.single.containsKey('revoked'), isFalse);
    lan.dispose();
  });

  testWidgets('长期开关关闭时仍可临时协助，且不改写偏好；离开页面释放空闲临时邀请', (tester) async {
    debugDefaultTargetPlatformOverride = TargetPlatform.windows;
    final lan = await start();
    try {
      lan.visible = true;
      expect(lan.blindEnabled, isFalse);
      expect(lan.showBlindInvite(true, temporary: true), isTrue);
      expect(lan.blindEnabled, isFalse);
      expect(lan.assistActive, isTrue);
      expect(prefs.getBool('lan.blindEnabled.v1'), isNull);
      expect(bridge.commands.last, {
        'kind': 'blind-invite',
        'allow': true,
        'temporary': true,
        'blindOrigin': _origin,
      });
      lan.receive({
        'kind': 'blind-invite',
        'origin': _origin,
        'temporary': true,
        'code': '001234567',
      });
      expect(lan.blindInvite?.code, '001234567');
      // 离开协助页释放空闲临时邀请，恢复局域网配对可用状态。
      lan.cancelIdleTemporaryInvite();
      await tester.pump();
      expect(lan.blindInviting, isFalse);
      expect(lan.assistActive, isFalse);
      expect(lan.blindEnabled, isFalse);
      expect(bridge.commands.last, {
        'kind': 'blind-invite',
        'allow': false,
        'temporary': true,
      });

      // 主控端长期开关关闭时也可凭 9 位码发起临时协助。
      expect(lan.pairBlind('001234567', temporary: true), isTrue);
      expect(lan.blindEnabled, isFalse);
      expect(lan.assistActive, isTrue);
      expect(prefs.getBool('lan.blindEnabled.v1'), isNull);
    } finally {
      lan.dispose();
      debugDefaultTargetPlatformOverride = null;
    }
  });

  testWidgets('临时协助确认读取对端预发权限，确认中修改默认权限会取消旧确认', (tester) async {
    debugDefaultTargetPlatformOverride = TargetPlatform.windows;
    final lan = await start();
    try {
      lan.visible = true;
      expect(lan.pairBlind('001234567', temporary: true), isTrue);
      // 旧版被控端未预发 permissions 时，主控端保持 null 不臆测默认值。
      lan.receive(confirmShare);
      expect(lan.confirmingSharePermissions, isNull);
      lan.receive({'kind': 'dismiss', 'id': 'q'});
      lan.receive({'kind': 'failed'});

      // 新版被控端预发权限时，主控端精确显示该权限集合。
      expect(lan.pairBlind('001234567', temporary: true), isTrue);
      const hostPerms = BlindSharePermissions(
        clipboard: false,
        audio: true,
        files: true,
        microphone: false,
        gamepad: true,
      );
      final seenPerms = <BlindSharePermissions?>[];
      final completer = Completer<bool>();
      lan.confirm = (_, _, _) {
        seenPerms.add(lan.confirmingSharePermissions);
        return completer.future;
      };
      lan.receive({...confirmShare, 'permissions': hostPerms.toJson()});
      expect(seenPerms.single, hostPerms);
      lan.receive({'kind': 'dismiss', 'id': 'q'});
      completer.complete(false);
      await tester.pump();
      lan.receive({'kind': 'failed'});

      // 被控端确认期间修改权限会立刻拒绝旧确认并触发 dismiss。
      expect(lan.showBlindInvite(true, temporary: true), isTrue);
      var dismissed = false;
      lan.dismiss = () => dismissed = true;
      final hostConfirm = Completer<bool>();
      lan.confirm = (_, _, _) => hostConfirm.future;
      lan.receive({...confirmShare, 'incoming': true});
      await lan.setSharePermissions(const BlindSharePermissions(files: true));
      expect(dismissed, isTrue);
      expect(lan.question, isNull);
      expect(
        bridge.commands.where((c) => c['kind'] == 'answer').last,
        {'kind': 'answer', 'id': 'q', 'allow': false},
      );
      hostConfirm.complete(true);
      await tester.pump();
    } finally {
      lan.dispose();
      debugDefaultTargetPlatformOverride = null;
    }
  });

  testWidgets('取消配对持久化失败可重试，启动冲突按序号裁决或暂停自动信任', (tester) async {
    // 1. 启动冲突：revoked.seq >= pair.seq -> 丢弃旧配对，不交给核心。
    await seed({
      'lan.pairs.v1': [jsonEncode({..._host.saved, 'seq': 1})],
      'lan.revoked.v1': [
        jsonEncode({
          'id': _host.id,
          'pin': _host.pin,
          'platform': _host.platform,
          'at': DateTime.now().millisecondsSinceEpoch,
          'seq': 2,
        }),
      ],
    });
    var lan = await start();
    expect(lan.paired, isEmpty);
    expect(bridge.commands.single['peers'], isEmpty);
    expect(bridge.commands.single['revoked'], isNotEmpty);
    lan.dispose();

    // 2. 启动冲突：重新配对 seq 更大 -> 保留新配对并清除旧撤销。
    await seed({
      'lan.pairs.v1': [jsonEncode({..._host.saved, 'seq': 5})],
      'lan.revoked.v1': [
        jsonEncode({
          'id': _host.id,
          'pin': _host.pin,
          'platform': _host.platform,
          'at': DateTime.now().millisecondsSinceEpoch,
          'seq': 2,
        }),
      ],
    });
    lan = await start();
    expect(lan.paired.containsKey(_host.id), isTrue);
    expect(bridge.commands.single.containsKey('revoked'), isFalse);
    lan.dispose();

    // 3. 旧版双无序号冲突 -> 暂停自动信任，不交给核心，并回调 pairConflictsDetected。
    await seed({
      'lan.pairs.v1': [jsonEncode({..._host.saved, 'addresses': ['192.168.1.9:41234']})],
      'lan.revoked.v1': [
        jsonEncode({
          'id': _host.id,
          'pin': _host.pin,
          'platform': _host.platform,
          'at': DateTime.now().millisecondsSinceEpoch,
        }),
      ],
    });
    bridge = _Bridge();
    final conflicts = <String>[];
    lan = LanDirectory(() {}, startBridge: (_, _) async => bridge)
      ..pairConflictsDetected = (peers) => conflicts.addAll(peers.map((p) => p.id));
    await lan.start(prefs, LocalDevice(id: 'd' * 32, name: 'Me', platform: 'windows'));
    expect(lan.paired, isEmpty);
    expect(lan.conflictedPairs.containsKey(_host.id), isTrue);
    expect(conflicts, [_host.id]);
    expect(bridge.commands.single['peers'], isEmpty);
    lan.dispose();

    // 4. forget 返回 localSaved/revokeSaved 并在写入失败后保留可重试状态。
    final failing = _FailingPrefs();
    bridge = _Bridge();
    lan = LanDirectory(() {}, startBridge: (_, _) async => bridge);
    await lan.start(failing, LocalDevice(id: 'd' * 32, name: 'Me', platform: 'windows'));
    lan.origin = 'http://127.0.0.1:4567';
    paired(lan);
    await tester.pump();
    failing.failKeys.add('lan.pairs.v1');
    final failedLocal = await lan.forget(_host.id);
    expect(failedLocal.localSaved, isFalse);
    expect(lan.paired, isEmpty);
    expect(lan.pendingUnpairSave.containsKey(_host.id), isTrue);
    failing.failKeys.clear();
    final retriedLocal = await lan.forget(_host.id);
    expect(retriedLocal.localSaved, isTrue);
    expect(retriedLocal.revokeSaved, isTrue);
    expect(lan.pendingUnpairSave, isEmpty);

    paired(lan);
    await tester.pump();
    failing.failKeys.add('lan.revoked.v1');
    final failedRevoke = await lan.forget(_host.id);
    expect(failedRevoke.localSaved, isTrue);
    expect(failedRevoke.revokeSaved, isFalse);
    expect(lan.pendingRevokeSave.containsKey(_host.id), isTrue);
    failing.failKeys.clear();
    expect(await lan.retryRevokeSave(_host.id), isTrue);
    expect(lan.pendingRevokeSave, isEmpty);
    lan.dispose();
  });

  const pairsKey = 'lan.pairs.v1', revokedKey = 'lan.revoked.v1';
  String revoked({int? seq, bool? local, bool? delivered, int days = 0}) =>
      jsonEncode({
        ..._host.identity,
        'at': DateTime.now().subtract(Duration(days: days)).millisecondsSinceEpoch,
        'seq': ?seq,
        'localSaved': ?local,
        'delivered': ?delivered,
      });
  void delivered(LanDirectory lan) => lan.receive({
    'kind': 'revoked-done', 'id': _host.id, 'pin': _host.pin,
  });

  testWidgets('#14 新旧记录混用，序号较大的决定跨重启生效，同序号撤销优先', (tester) async {
    for (final (pairSeq, revokeSeq, active) in [
      (null, 2, false), (3, null, true), (4, 4, false), (6, 5, true),
    ]) {
      await seed({
        pairsKey: [jsonEncode({..._host.saved, 'seq': ?pairSeq})],
        revokedKey: [revoked(seq: revokeSeq)],
      });
      for (var i = 0; i < 3; i++) {
        final lan = await start();
        expect(lan.paired.containsKey(_host.id), active);
        expect(bridge.commands.single['peers'], active ? [_host.identity] : []);
        expect(bridge.commands.single.containsKey('revoked'), !active);
        lan.dispose();
      }
    }
  });

  testWidgets('#14 无序号冲突在其他配对修复失败和成功后仍提示，明确重配才恢复', (tester) async {
    final other = LanPeer('e' * 32, 'Other', 'windows', '1' * 64);
    final storage = _FailingPrefs();
    prefs = storage;
    await prefs.setStringList(pairsKey, [jsonEncode(_host.saved), jsonEncode(other.saved)]);
    await prefs.setStringList(revokedKey, [
      revoked(days: 30, delivered: true),
      jsonEncode({...other.identity, 'seq': 7, 'at': 1, 'delivered': true}),
    ]);
    storage.failKeys.add(pairsKey);
    for (var i = 0; i < 3; i++) {
      bridge = _Bridge();
      final prompts = <String>[];
      final lan = LanDirectory(() {}, startBridge: (_, _) async => bridge)
        ..pairConflictsDetected = (peers) => prompts.addAll(peers.map((p) => p.id));
      await lan.start(prefs, LocalDevice(id: 'd' * 32, name: 'Me', platform: 'windows'));
      expect(prompts, [_host.id]);
      expect(lan.conflictedPairs[_host.id]!.trusted, isFalse);
      expect(lan.paired, isEmpty);
      expect(bridge.commands.single['peers'], isEmpty);
      expect(bridge.commands.single.containsKey('revoked'), isFalse);
      delivered(lan);
      storage.failKeys.clear();
      if (i == 2) {
        storage.failKeys.add(revokedKey);
        paired(lan);
        await tester.pump();
        expect(lan.conflictedPairs, isEmpty);
      }
      lan.dispose();
    }
    storage.failKeys.clear();
    final lan = await start();
    expect(bridge.commands.single['peers'], [_host.identity]);
    expect(prefs.getStringList(revokedKey), isEmpty);
    lan.dispose();
  });

  testWidgets('#14 启动修复失败时即使缺省为本地已保存，回执也不能删掉撤销记录', (tester) async {
    final storage = _FailingPrefs();
    prefs = storage;
    await prefs.setStringList(pairsKey, [jsonEncode(_host.saved)]);
    await prefs.setStringList(revokedKey, [revoked(seq: 9)]);
    storage.failKeys.add(pairsKey);
    var lan = await start();
    expect(bridge.commands.single['revoked'], isNotEmpty);
    expect(lan.pendingUnpairSave, contains(_host.id));
    storage.failKeys.add(revokedKey);
    delivered(lan);
    await tester.pump();
    expect(lan.pendingRevokeSave, contains(_host.id));
    storage.failKeys.remove(revokedKey);
    expect(await lan.retryRevokeSave(_host.id), isTrue);
    final record = jsonDecode(prefs.getStringList(revokedKey)!.single);
    expect(record['localSaved'], isFalse);
    expect(record['delivered'], isTrue);
    lan.dispose();
    for (var i = 0; i < 2; i++) {
      lan = await start();
      expect(bridge.commands.single['peers'], isEmpty);
      expect(bridge.commands.single.containsKey('revoked'), isFalse);
      expect(lan.pendingUnpairSave, contains(_host.id));
      lan.dispose();
    }
    storage.failKeys.clear();
    lan = await start();
    expect(prefs.getStringList(pairsKey), isEmpty);
    expect(prefs.getStringList(revokedKey), isEmpty);
    lan.dispose();
  });

  testWidgets('#14 对端已确认但删除通知失败时可单独重试，重启后不再投递', (tester) async {
    final storage = _FailingPrefs();
    prefs = storage;
    await prefs.setStringList(revokedKey, [revoked()]);
    var lan = await start();
    storage.failKeys.add(revokedKey);
    delivered(lan);
    await tester.pump();
    expect(lan.pendingUnpairSave, isEmpty);
    expect(lan.pendingRevokeSave, contains(_host.id));
    expect(await lan.retryRevokeSave(_host.id), isFalse);
    storage.failKeys.clear();
    expect(await lan.retryRevokeSave(_host.id), isTrue);
    expect(lan.pendingRevokeSave, isEmpty);
    expect(prefs.getStringList(revokedKey), isEmpty);
    lan.dispose();
    lan = await start();
    expect(bridge.commands.single.containsKey('revoked'), isFalse);
    lan.dispose();
  });

  testWidgets('#14 明确取消旧冲突时本地保存失败，重启仍按新撤销决定恢复', (tester) async {
    final storage = _FailingPrefs();
    prefs = storage;
    await prefs.setStringList(pairsKey, [jsonEncode(_host.saved)]);
    await prefs.setStringList(revokedKey, [revoked()]);
    var lan = await start();
    expect(lan.conflictedPairs, contains(_host.id));
    storage.failKeys.add(pairsKey);
    expect((await lan.forget(_host.id)).localSaved, isFalse);
    expect(lan.pendingUnpairSave, contains(_host.id));
    lan.dispose();
    lan = await start();
    expect(lan.conflictedPairs, isEmpty);
    expect(bridge.commands.single['peers'], isEmpty);
    expect(bridge.commands.single['revoked'], isNotEmpty);
    storage.failKeys.clear();
    expect((await lan.forget(_host.id)).localSaved, isTrue);
    expect(prefs.getStringList(pairsKey), isEmpty);
    lan.dispose();
  });

  testWidgets('#14 旧撤销缺省为未投递，本地修复后仍重发，回执后才停止', (tester) async {
    for (final local in [null, false, true]) {
      await seed({revokedKey: [revoked(local: local)]});
      for (var i = 0; i < 3; i++) {
        final lan = await start();
        expect(bridge.commands.single.containsKey('revoked'), i < 2);
        if (i == 1) {
          delivered(lan);
          await tester.pump();
        }
        lan.dispose();
      }
    }
  });

  testWidgets('#14 对端解绑写入失败后重启不恢复信任，延迟写入不覆盖后续配对', (tester) async {
    final storage = _FailingPrefs();
    prefs = storage;
    var lan = await start();
    paired(lan);
    await tester.pump();
    storage.failKeys.add(pairsKey);
    lan.receive({'kind': 'unpaired', 'id': _host.id, 'token': 'lan:binding'});
    await tester.pump();
    lan.dispose();
    lan = await start();
    expect(bridge.commands.single['peers'], isEmpty);
    expect(bridge.commands.single.containsKey('revoked'), isFalse);
    storage.failKeys.clear();
    paired(lan);
    await tester.pump();
    final gate = storage.pendingSave[pairsKey] = Completer<bool>();
    final pending = lan.forget(_host.id);
    paired(lan);
    delivered(lan);
    await tester.pump();
    gate.complete(true);
    await pending;
    await tester.pump();
    lan.dispose();
    lan = await start();
    expect(bridge.commands.single['peers'], [_host.identity]);
    expect(bridge.commands.single.containsKey('revoked'), isFalse);
    lan.dispose();
  });

  testWidgets('P0 #8 长期跨网关闭时 blind-shared 原子移交会话状态，切换长期开关不断开临时协助', (tester) async {
    debugDefaultTargetPlatformOverride = TargetPlatform.windows;
    try {
      // 1. 被控端长期跨网关闭：确认 -> blind-shared -> prepare host/files -> 切换长期开关 -> 结束清理。
      var lan = await start();
      lan.visible = true;
      final roles = <String>[];
      var hostAssistDuringPrepare = false;
      var hostSharedEndedCount = 0;
      lan.prepareSharedHost = (peer) {
        hostAssistDuringPrepare = lan.assistActive && lan.isSharedHost(peer);
        roles.add('host');
      };
      lan.prepareSharedFiles = (peer) {
        if (lan.assistActive && lan.isSharedHost(peer)) roles.add('files');
      };
      lan.sharedHostEnded = (_) => hostSharedEndedCount++;

      expect(lan.blindEnabled, isFalse);
      expect(lan.showBlindInvite(true, temporary: true), isTrue);
      lan.receive({
        'kind': 'blind-invite',
        'origin': _origin,
        'temporary': true,
        'code': '001234567',
      });
      final hostConfirm = Completer<bool>();
      lan.confirm = (_, _, _) => hostConfirm.future;
      lan.receive({
        ...confirmShare,
        'incoming': true,
        'permissions': const BlindSharePermissions(files: true).toJson(),
      });
      hostConfirm.complete(true);
      await tester.pump();
      lan.receive({
        ...shared,
        'incoming': true,
        'origin': _origin,
        'permissions': const BlindSharePermissions(files: true).toJson(),
      });
      expect(lan.blindInviting, isFalse);
      expect(lan.blindEnabled, isFalse);
      expect(lan.assistActive, isTrue);

      lan.receive({'kind': 'prepare', 'temporary': true, 'role': 'host', 'id': _host.id});
      lan.receive({'kind': 'prepare', 'temporary': true, 'role': 'files', 'id': _host.id});
      expect(hostAssistDuringPrepare, isTrue);
      expect(roles, ['host', 'files']);

      // 会话期间切换长期跨网开关不得中止当前临时协助。
      expect(await lan.setBlindEnabled(true), isTrue);
      expect(lan.assistActive, isTrue);
      expect(hostSharedEndedCount, 0);
      expect(await lan.setBlindEnabled(false), isTrue);
      expect(lan.assistActive, isTrue);
      expect(hostSharedEndedCount, 0);

      lan.receive({
        'kind': 'blind-share-ended',
        'incoming': true,
        'id': _host.id,
        'token': 'lan:once',
      });
      expect(hostSharedEndedCount, 1);
      expect(lan.assistActive, isFalse);
      expect(lan.blindEnabled, isFalse);
      lan.dispose();

      // 2. 主控端长期跨网关闭：确认 -> blind-shared 时 assistActive 仍为真，允许打开会话页。
      lan = await start();
      lan.visible = true;
      var viewerAssistDuringCallback = false;
      var viewerEndedCount = 0;
      lan.shared = (peer, token) {
        viewerAssistDuringCallback = lan.assistActive;
      };
      lan.sharedViewerEnded = (_, _) => viewerEndedCount++;

      expect(lan.blindEnabled, isFalse);
      expect(lan.pairBlind('001234567', temporary: true), isTrue);
      final viewerConfirm = Completer<bool>();
      lan.confirm = (_, _, _) => viewerConfirm.future;
      lan.receive(confirmShare);
      viewerConfirm.complete(true);
      await tester.pump();
      lan.receive({...shared, 'origin': _origin});
      expect(lan.blindPairing, isFalse);
      expect(lan.blindEnabled, isFalse);
      expect(lan.assistActive, isTrue);
      expect(viewerAssistDuringCallback, isTrue);

      // 会话期间切换长期跨网开关不得关闭临时会话。
      expect(await lan.setBlindEnabled(true), isTrue);
      expect(lan.assistActive, isTrue);
      expect(viewerEndedCount, 0);
      expect(await lan.setBlindEnabled(false), isTrue);
      expect(lan.assistActive, isTrue);
      expect(viewerEndedCount, 0);

      lan.releaseSharedViewer(_host.id, 'lan:once');
      expect(lan.assistActive, isFalse);
      expect(lan.blindEnabled, isFalse);
      lan.dispose();
    } finally {
      debugDefaultTargetPlatformOverride = null;
    }
  });

  testWidgets('P0 #9 revoked-done 与 pairs 保存失败的两种先后顺序均不丢墓碑且可恢复', (tester) async {
    // 顺序 1：pairs 写入失败、revoked 写入成功，随后收到 revoked-done。
    final prefs1 = _FailingPrefs();
    bridge = _Bridge();
    var lan = LanDirectory(() {}, startBridge: (_, _) async => bridge);
    await lan.start(prefs1, LocalDevice(id: 'd' * 32, name: 'Me', platform: 'windows'));
    lan.origin = 'http://127.0.0.1:4567';
    paired(lan);
    await tester.pump();

    prefs1.failKeys.add('lan.pairs.v1');
    final r1 = await lan.forget(_host.id);
    expect(r1.localSaved, isFalse);
    expect(r1.revokeSaved, isTrue);
    expect(lan.pendingUnpairSave.containsKey(_host.id), isTrue);

    lan.receive({'kind': 'revoked-done', 'id': _host.id, 'pin': _host.pin});
    await tester.pump();
    lan.dispose();

    // 重启（存储仍未修复）：旧配对不得恢复，也不得重发远端撤销。
    bridge = _Bridge();
    lan = LanDirectory(() {}, startBridge: (_, _) async => bridge);
    await lan.start(prefs1, LocalDevice(id: 'd' * 32, name: 'Me', platform: 'windows'));
    expect(lan.paired, isEmpty);
    expect(bridge.commands.single['peers'], isEmpty);
    expect(bridge.commands.single.containsKey('revoked'), isFalse);
    lan.dispose();

    // 存储恢复后重启：启动修复 lan.pairs.v1 并清理已投递墓碑。
    prefs1.failKeys.clear();
    bridge = _Bridge();
    lan = LanDirectory(() {}, startBridge: (_, _) async => bridge);
    await lan.start(prefs1, LocalDevice(id: 'd' * 32, name: 'Me', platform: 'windows'));
    expect(lan.paired, isEmpty);
    expect(prefs1.getStringList('lan.pairs.v1'), isEmpty);
    expect(prefs1.getStringList('lan.revoked.v1'), isEmpty);
    lan.dispose();

    // 顺序 2a：revoked-done 早于 pairs 保存结果到达，且 pairs 保存最终失败。
    final prefs2 = _FailingPrefs();
    bridge = _Bridge();
    lan = LanDirectory(() {}, startBridge: (_, _) async => bridge);
    await lan.start(prefs2, LocalDevice(id: 'd' * 32, name: 'Me', platform: 'windows'));
    lan.origin = 'http://127.0.0.1:4567';
    paired(lan);
    await tester.pump();

    final gateFail = Completer<bool>();
    prefs2.pendingSave['lan.pairs.v1'] = gateFail;
    final futFail = lan.forget(_host.id);
    // 在 _save() 尚未完成时提前收到 revoked-done。
    lan.receive({'kind': 'revoked-done', 'id': _host.id, 'pin': _host.pin});
    gateFail.complete(false);
    final resFail = await futFail;
    expect(resFail.localSaved, isFalse);
    expect(resFail.revokeSaved, isTrue);
    expect(lan.pendingUnpairSave.containsKey(_host.id), isTrue);
    lan.dispose();

    // 重启验证仍不恢复旧配对；随后再次重启在正常存储下完成修复。
    bridge = _Bridge();
    lan = LanDirectory(() {}, startBridge: (_, _) async => bridge);
    await lan.start(prefs2, LocalDevice(id: 'd' * 32, name: 'Me', platform: 'windows'));
    expect(lan.paired, isEmpty);
    expect(prefs2.getStringList('lan.pairs.v1'), isEmpty);
    expect(prefs2.getStringList('lan.revoked.v1'), isEmpty);

    // 顺序 2b：revoked-done 早于 pairs 保存结果到达，且 pairs 保存最终成功。
    paired(lan);
    await tester.pump();
    final gateOk = Completer<bool>();
    prefs2.pendingSave['lan.pairs.v1'] = gateOk;
    final futOk = lan.forget(_host.id);
    lan.receive({'kind': 'revoked-done', 'id': _host.id, 'pin': _host.pin});
    gateOk.complete(true);
    final resOk = await futOk;
    expect(resOk.localSaved, isTrue);
    expect(resOk.revokeSaved, isTrue);
    expect(prefs2.getStringList('lan.pairs.v1'), isEmpty);
    expect(prefs2.getStringList('lan.revoked.v1'), isEmpty);
    expect(lan.pendingUnpairSave, isEmpty);
    expect(lan.pendingRevokeSave, isEmpty);

    // 后续重新配对（更大 seq）在重启后正常恢复。
    paired(lan);
    await tester.pump();
    lan.dispose();
    bridge = _Bridge();
    lan = LanDirectory(() {}, startBridge: (_, _) async => bridge);
    await lan.start(prefs2, LocalDevice(id: 'd' * 32, name: 'Me', platform: 'windows'));
    expect(lan.paired.containsKey(_host.id), isTrue);
    lan.dispose();
  });

  test('网络切换通知 Go 核心并保留跨网开关状态（Wi-Fi 切流量）', () async {
    await seed({'lan.blindEnabled.v1': true, 'lan.blindOrigin.v1': _origin});
    final net = StreamController<bool>.broadcast();
    addTearDown(net.close);
    bridge = _Bridge();
    final lan = LanDirectory(
      () {},
      startBridge: (_, _) async => bridge,
      networkPath: () => net.stream,
    );
    addTearDown(lan.dispose);
    await lan.start(prefs, LocalDevice(id: 'd' * 32, name: 'Me', platform: 'android'));
    lan.origin = 'http://127.0.0.1:4567';
    paired(lan);
    final peer = lan.paired[_host.id]!;
    lan.receive({
      'kind': 'seen',
      'device': _host.identity,
      'address': '192.168.1.10:42000',
      'trusted': true,
      'usage': '',
    });
    lan.receive(presence(online: true));
    expect(peer.lanOnline, isTrue);
    expect(peer.blindOnline, isTrue);
    expect(peer.viaBlind, isFalse);

    bridge.commands.clear();
    net.add(false);
    await Future<void>.delayed(Duration.zero);
    expect(peer.lanOnline, isFalse);
    expect(bridge.commands, contains(equals({'kind': 'network-changed', 'online': false})));

    net.add(true);
    await Future<void>.delayed(Duration.zero);
    expect(bridge.commands, contains(equals({'kind': 'network-changed', 'online': true})));
    lan.receive(presence(online: false));
    expect(peer.online, isFalse);
    lan.receive(presence(online: true));
    expect(peer.lanOnline, isFalse);
    expect(peer.blindOnline, isTrue);
    expect(peer.viaBlind, isTrue);
    expect(peer.online, isTrue);

    // 直接切换网络（不先触发 false）同样转发 network-changed。
    bridge.commands.clear();
    lan.receive({
      'kind': 'seen',
      'device': _host.identity,
      'address': '192.168.1.10:42000',
      'trusted': true,
      'usage': '',
    });
    expect(peer.lanOnline, isTrue);
    net.add(true);
    await Future<void>.delayed(Duration.zero);
    expect(peer.lanOnline, isFalse);
    expect(bridge.commands, contains(equals({'kind': 'network-changed', 'online': true})));

    // 手动刷新即使在局域网搜索进行中也会发送 blind-refresh。
    bridge.commands.clear();
    lan.refresh();
    expect(bridge.commands, contains(equals(const {'kind': 'blind-refresh'})));
  });

  for (final offline in [false, true]) {
    for (final slow in [false, true]) {
      testWidgets('#11 先断网=$offline，DNS 晚于 500ms=$slow，补报只刷新跨网', (tester) async {
        await seed({'lan.blindEnabled.v1': true, 'lan.blindOrigin.v1': _origin});
        final net = StreamController<bool>.broadcast(sync: true);
        final dns = StreamController<void>.broadcast(sync: true);
        addTearDown(net.close);
        addTearDown(dns.close);
        bridge = _Bridge();
        final lan = LanDirectory(
          () {},
          startBridge: (_, _) async => bridge,
          networkPath: () => net.stream,
          dnsReady: () => dns.stream,
        );
        addTearDown(lan.dispose);
        await lan.start(prefs, LocalDevice(id: 'd' * 32, name: 'Me', platform: 'android'));
        lan.origin = 'http://127.0.0.1:4567';
        paired(lan);
        bridge.commands.clear();
        if (offline) net.add(false);
        await tester.pump(Duration(milliseconds: slow ? 500 : 200));
        net.add(true);
        lan.receive(presence());
        lan.receive({
          'kind': 'seen', 'device': _host.identity,
          'address': '192.168.1.10:42000', 'trusted': true,
        });
        final profile = bridge.commands.singleWhere((c) => c['operation'] == 'profile');
        lan.receive({'kind': 'result', 'ref': profile['ref'], 'data': <String, dynamic>{}});
        await tester.pump(const Duration(milliseconds: 400));
        if (slow) dns.add(null);
        final peer = lan.paired[_host.id]!;
        expect(peer.lanOnline, isTrue);
        expect(peer.blindOnline, isTrue);
        expect(bridge.commands.where((c) =>
            c['kind'] == 'network-changed' || c['kind'] == 'blind-refresh'), [
          if (offline) {'kind': 'network-changed', 'online': false},
          {'kind': 'network-changed', 'online': true},
          if (slow) {'kind': 'blind-refresh'},
        ]);
      });
    }
  }

  test('跨网关闭时网络切换不会开启跨网开关也不发送 blind-refresh', () async {
    await seed({'lan.blindEnabled.v1': false, 'lan.blindOrigin.v1': _origin});
    final net = StreamController<bool>.broadcast();
    final dns = StreamController<void>.broadcast(sync: true);
    addTearDown(net.close);
    addTearDown(dns.close);
    bridge = _Bridge();
    final lan = LanDirectory(
      () {},
      startBridge: (_, _) async => bridge,
      networkPath: () => net.stream,
      dnsReady: () => dns.stream,
    );
    addTearDown(lan.dispose);
    await lan.start(prefs, LocalDevice(id: 'd' * 32, name: 'Me', platform: 'android'));
    lan.origin = 'http://127.0.0.1:4567';
    expect(lan.blindEnabled, isFalse);

    bridge.commands.clear();
    net.add(true);
    await Future<void>.delayed(Duration.zero);
    expect(lan.blindEnabled, isFalse);
    expect(bridge.commands, contains(equals({'kind': 'network-changed', 'online': true})));

    bridge.commands.clear();
    dns.add(null);
    lan.refresh();
    expect(
      bridge.commands.where((c) => c['kind'] == 'blind-refresh'),
      isEmpty,
    );
  });
}

class _FailingPrefs implements SharedPreferences {
  final _data = <String, Object>{};
  final failKeys = <String>{};
  final pendingSave = <String, Completer<bool>>{};

  @override
  Future<bool> setStringList(String key, List<String> value) async {
    final gate = pendingSave.remove(key);
    if (gate != null) {
      final ok = await gate.future;
      if (!ok) return false;
      _data[key] = List<String>.from(value);
      return true;
    }
    if (failKeys.contains(key)) return false;
    _data[key] = List<String>.from(value);
    return true;
  }

  @override
  List<String>? getStringList(String key) =>
      _data[key] is List<String> ? List<String>.from(_data[key] as List<String>) : null;

  @override
  Object? get(String key) => _data[key];

  @override
  bool? getBool(String key) => _data[key] as bool?;

  @override
  String? getString(String key) => _data[key] as String?;

  @override
  Future<bool> setBool(String key, bool value) async {
    if (failKeys.contains(key)) return false;
    _data[key] = value;
    return true;
  }

  @override
  Future<bool> setString(String key, String value) async {
    if (failKeys.contains(key)) return false;
    _data[key] = value;
    return true;
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}
