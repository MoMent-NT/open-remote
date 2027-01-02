// SPDX-License-Identifier: GPL-3.0-only
// OpenRemote original portions only. Copyright (c) 2026 pepedd864.
// See LICENSE and NOTICE (GPLv3 section 7(b) attribution). No warranty.
// Third-party materials retain their own licenses. See THIRD_PARTY.md.

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:nsd/nsd.dart' as nsd;
import 'package:openremote_client/openremote_client.dart';
import 'package:openremote_native/openremote_native.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'blind_pairing.dart';
import 'file_transfer/files_process.dart';
import 'host_name.dart';
import 'lan_identity.dart';
import 'mock.dart';
import 'network_path.dart';
import 'qr_pairing_code.dart';
import 'strings.dart';

typedef LanJson = Map<String, dynamic>;

class LanPeer {
  LanPeer(this.id, this.name, this.platform, this.pin);
  final String id, name, platform, pin;
  String? address, alias, token;
  int? _seq;
  // Recent addresses, newest first. A paired device may be reachable on the
  // local network at home and through Tailscale or a similar network elsewhere.
  List<String> known = const [];
  void remember(String value) => known = {value, ...known}.take(4).toList();
  bool trusted = false;
  // 分开记录局域网探测和跨网信令报告的占用状态。
  String usage = '';
  String? _blindUsage;
  String? _blindRoom;
  static final _roomPattern = RegExp(r'^[0-9a-f]{64}$');
  void _setBlindRoom(Object? value) {
    if (value is String && _roomPattern.hasMatch(value)) _blindRoom = value;
  }
  bool get blindOnline => _blindUsage != null;
  bool get viaBlind => !lanOnline && desktop && token != null && blindOnline;
  bool get online => lanOnline || viaBlind;
  String? get _activeUsage => lanOnline ? usage : viaBlind ? _blindUsage : null;
  bool get localSession => _activeUsage == 'lan';
  bool get accountSession => _activeUsage == 'account';
  DateTime? lastSeen, profileTime;
  DeviceDetails? details;
  DeviceSoftware? software;
  Uint8List? wallpaper;
  LanJson? wake;
  bool tools = false, loading = false;
  List<QuickLaunchApp> apps = const [];
  bool get desktop => ORRemote.supportsHostPlatform(platform);
  bool get lanOnline =>
      desktop &&
      trusted &&
      token != null &&
      address != null &&
      lastSeen != null;
  LanJson get identity => {
    'id': id,
    'name': name,
    'platform': platform,
    'pin': pin,
  };
  LanJson get saved => {
    ...identity,
    'seq': ?_seq,
    'blindRoom': ?_blindRoom,
    'alias': ?alias,
    'address': ?address,
    if (known.isNotEmpty) 'addresses': known,
    'details': ?details?.toJson(),
    'wake': ?wake,
    'apps': [
      for (final app in apps) {'appId': app.appId, 'name': app.name},
    ],
  };

  /// What stays after unpairing: enough to ask again, and no access.
  LanJson get remembered => {...identity, 'alias': ?alias, 'addresses': known};

  /// Restores a peer from [saved] or [remembered].
  static LanPeer? restore(String raw) {
    final LanPeer? p;
    try {
      final data = jsonDecode(raw) as LanJson;
      p = parse(data);
      if (p == null) return null;
      p.alias = data['alias'] as String?;
      p._seq = data['seq'] is int ? data['seq'] as int : null;
      p._setBlindRoom(data['blindRoom']);
      p.address = data['address'] as String?;
      p.known = (data['addresses'] as List? ?? [?p.address])
          .whereType<String>()
          .take(4)
          .toList();
      p.details = DeviceDetails.fromJson(data['details']);
      p.wake = data['wake'] as LanJson?;
      p.apps = (data['apps'] as List? ?? const [])
          .map(QuickLaunchApp.fromNative)
          .nonNulls
          .toList();
    } catch (_) {
      return null;
    }
    return p;
  }

  static LanPeer? parse(dynamic json) {
    if (json case {
      'id': final String id,
      'name': final String name,
      'platform': final String platform,
      'pin': final String pin,
    }) {
      if (!RegExp(r'^[a-f0-9]{32}$').hasMatch(id) ||
          !RegExp(r'^[a-f0-9]{64}$').hasMatch(pin) ||
          name.trim().isEmpty ||
          name.length > 256) {
        return null;
      }
      return LanPeer(id, name, platform, pin);
    }
    return null;
  }

  RemoteDevice merge(RemoteDevice? account) {
    final a = account;
    return RemoteDevice(
      id: id,
      name: a?.name ?? alias ?? name,
      platform: platform,
      online: online || a?.online == true,
      busy: localSession || accountSession || a?.busy == true,
      lanBusy: localSession || a?.lanBusy == true,
      accepts: online || a?.accepts == true,
      filesOnline: online || a?.filesOnline == true,
      renamed: a?.renamed ?? alias != null,
      assistId: a?.assistId,
      controllerId: a?.controllerId,
      controllerName: a?.controllerName,
      controllerPlatform: a?.controllerPlatform,
      quickLaunchVersion: a?.quickLaunchVersion,
      displayReady: a?.displayReady ?? false,
      wallpaperVersion: a?.wallpaperVersion,
      lastSeen: a?.lastSeen ?? 0,
      software: a?.software ?? software,
      details: a?.details ?? details,
      tools: a?.tools ?? (lanOnline && tools),
      canWake: a?.canWake ?? (!viaBlind && wake != null),
    );
  }
}

/// Physical adapters first, then overlay networks, then virtual adapters. An
/// address bound to the loopback adapter never answers another device.
List<String> lanAddressOrder(List<(String, String)> adapters) {
  final physical = RegExp(
    r'^(en|eth|wl|ethernet|以太网|wi-?fi|wlan|本地连接|无线)',
    caseSensitive: false,
  );
  int rank((String, String) a) => a.$2.startsWith('100.')
      ? 1
      : physical.hasMatch(a.$1)
      ? 0
      : 2;
  final usable = [
    for (final a in adapters)
      if (isQrPairingAddress(a.$2) && !RegExp(r'^lo\d*$').hasMatch(a.$1)) a,
  ];
  return [
    for (var r = 0; r < 3; r++)
      for (final a in usable)
        if (rank(a) == r) a.$2,
  ];
}

/// Addresses this device itself holds on the internet. A proxy or VPN tunnel
/// may carry a made-up one, so its adapter does not count.
List<String> lanPublicAddresses(List<(String, String)> adapters) {
  final tunnel = RegExp(
    r'^(lo\d*$|utun|tun|tap|wintun|meta|mihomo|clash|sing)',
    caseSensitive: false,
  );
  return {
    for (final a in adapters)
      if (isPublicPairingAddress(a.$2) && !tunnel.hasMatch(a.$1)) a.$2,
  }.take(2).toList();
}

/// 管理本机配对记录和设备的实时可达状态。
class LanDirectory with WidgetsBindingObserver {
  LanDirectory(
    this.changed, {
    this.deferPairingAuthorization = false,
    this.startBridge = FilesProcess.start,
    this.networkPath = watchNetworkPath,
    this.dnsReady = watchDnsReady,
  });

  /// Background automation must not bring up a macOS system dialog.
  final bool deferPairingAuthorization;
  final VoidCallback changed;
  final Future<FilesProcess> Function(String, String) startBridge;
  final Stream<bool> Function() networkPath;
  final Stream<void> Function() dnsReady;
  static const _type = '_openremote._tcp';
  late final LanIdentity _identity;
  bool identityUnavailable = false;
  bool serviceSupported = false;
  bool pairingServiceEnabled = false;
  bool changingPairingService = false;
  String? _localPin, _activeServicePin;
  bool get usingPairingService => _activeServicePin != null && ready;

  Future<bool> _enroll({required bool automatic}) async {
    if (_closed || !serviceSupported || changingPairingService ||
        pairingServiceEnabled || paired.isEmpty ||
        (automatic && deferPairingAuthorization && !active)) {
      return false;
    }
    if (active && (!ready || _localPin == null)) return false;
    changingPairingService = true;
    changed();
    try {
      pairingServiceEnabled = await _identity.enroll(
        S.ofSystem.macPairingAdmin,
        pin: _localPin,
        automatic: automatic,
      );
      return pairingServiceEnabled;
    } finally {
      changingPairingService = false;
      if (!_closed) changed();
    }
  }

  Future<void> retryPairingAuthorization() async {
    if (_closed || _starting || changingPairingService) return;
    if (await _enroll(automatic: false) && !_closed && !active) {
      await _launch();
    }
  }

  static const _store = 'lan.pairs.v1', _share = 'lan.visible.v1';
  static const _blindStore = 'lan.blindOrigin.v1';
  static const _blindEnabledStore = 'lan.blindEnabled.v1';
  static const _blindSharePermsStore = 'lan.blindSharePerms.v1';
  static const _recentStore = 'lan.recent.v1', _publicStore = 'lan.public.v1';
  static const _revokedStore = 'lan.revoked.v1';
  static const _maxRevoked = 16;
  static const _revokedTtl = Duration(days: 14);
  static const maxRecent = 5;
  final paired = <String, LanPeer>{}, seen = <String, LanPeer>{};
  final _revoked = <String, _RevokedPeer>{};
  final conflictedPairs = <String, LanPeer>{};
  final pendingUnpairSave = <String, LanPeer>{};
  final pendingRevokeSave = <String, _RevokedPeer>{};
  int _opSeq = 0;
  void Function(List<LanPeer>)? pairConflictsDetected;

  /// Unpaired computers, newest first. Discovery cannot find one through
  /// Tailscale or a similar network, so its addresses are kept to pair again.
  final recent = <LanPeer>[];
  // Drops a probe reply that was on its way when the user unpaired.
  final _forgotten = <String, DateTime>{};
  // The computer the entered addresses should lead to. Null accepts any.
  LanPeer? _expected;
  final _manual = <String>{};
  List<String> _requested = const [];
  Set<String> _unanswered = const {};
  String? _requestReason;

  /// The addresses the user entered or scanned, until the host answers.
  List<String> get connecting => _requested;

  /// The last address that failed stays on the page. A toast is easy to miss.
  ({List<String> addresses, String? reason})? addressFailure;
  Timer? _addressTimeout;
  final _addresses = <String>{};
  List<String> get addresses => _addresses.toList();
  final _public = <String>[];

  /// This computer's own internet addresses, whether or not they are in use.
  List<String> get publicAddresses => _public;

  /// Whether this computer answers public addresses. Off unless the user asks:
  /// anyone on the internet may then reach the pairing port.
  bool allowPublic = false;
  /// 当前生效的信令地址，跨网关闭时为空。
  String _blindOrigin = '';
  String _assistOrigin = '';
  String get blindOrigin => _blindOrigin;
  bool get blindEnabled => _blindOrigin.isNotEmpty;
  bool get assistActive => _assistOrigin.isNotEmpty;
  bool _savingBlind = false;
  BlindInvite? _blindInvite;
  BlindInvite? get blindInvite => _blindInvite;
  Timer? _blindExpiry;
  bool _temporary = false;
  LanPeer? _confirmedShare;
  LanPeer? _pendingHost;
  LanPeer? _activeHost;
  BlindSharePermissions _sharePermissions = const BlindSharePermissions();
  BlindSharePermissions get sharePermissions => _sharePermissions;
  BlindSharePermissions? _confirmingSharePerms;
  BlindSharePermissions? get confirmingSharePermissions => _confirmingSharePerms;
  BlindSharePermissions _activeHostPerms = const BlindSharePermissions();
  BlindSharePermissions get activeHostSharePermissions => _activeHostPerms;
  BlindSharePermissions _activeViewerPerms = const BlindSharePermissions();
  BlindSharePermissions get activeSharePermissions => _activeViewerPerms;
  ({String id, String token})? _sharedViewer;
  void Function(LanPeer)? sharedHostEnded;
  void Function(String, String)? sharedViewerEnded;
  bool isSharedHost(LanPeer peer) => identical(_activeHost, peer);
  Timer? _hostExpiry;
  int shareCount = 0;
  void Function(LanPeer, String)? shared;
  void Function(LanPeer)? prepareSharedHost;
  void Function(LanPeer)? prepareSharedFiles;
  bool get confirmingShare => _temporary && (blindInviting || blindPairing);
  bool get blindInviting => _blindExpiry != null;
  String? blindError;
  bool get blindPairing => pairing == 'blind';
  bool get canInviteBlind => ORRemote.supported && visible && blindEnabled;
  bool get canInviteAssist => ORRemote.supported && visible;
  String? _ticket, _hostPin;
  bool _codeOpen = false;
  Timer? _ticketRenewal;
  // The code this device scanned, kept for a retry.
  LanInvite? _invite;

  /// What the pairing code of this computer carries right now.
  LanInvite get invite {
    if (!allowPublic || _public.isEmpty || _ticket == null) {
      return LanInvite(addresses);
    }
    return LanInvite(
      [
        ...addresses.take(maxQrPairingAddresses - _public.length),
        ..._public,
      ],
      ticket: _ticket,
      pin: _hostPin,
    );
  }

  String origin = '', hostToken = '';
  bool visible = false, failed = false, discoverFailed = false;
  String? pairing;
  String? question;
  Future<bool> Function(LanPeer, String, bool)? confirm;
  VoidCallback? dismiss;
  void Function([String? reason])? pairingFailed;
  void Function(String, String)? prepare;
  void Function(String id)? peerForgotten;
  VoidCallback? disconnected;
  void Function(String ref)? handoffEnded;
  String _usage = '';

  void reportUsage(String usage) {
    _usage = usage;
    if (ready) _bridge?.send({'kind': 'occupancy', 'operation': usage});
  }

  bool _closed = false, _foreground = true, _starting = false;
  int _epoch = 0;
  FilesProcess? _bridge;
  int port = 0;
  nsd.Discovery? _search;
  nsd.Registration? _ad;
  Timer? _poll, _retry, _searchFeedback;
  static const _serviceRetrySeconds = [1, 2, 4, 8, 16, 30];
  int _serviceRetryIndex = 0;
  StreamSubscription<bool>? _path;
  StreamSubscription<void>? _dns;
  late SharedPreferences _prefs;
  late LocalDevice _device;
  bool get ready => origin.isNotEmpty;
  bool get active => _bridge != null;
  bool get searching =>
      _searchFeedback?.isActive == true ||
      (!ready && !failed && (_starting || active));
  String? access(String id) =>
      ready && paired[id]?.online == true ? paired[id]?.token : null;

  List<MockDevice> merge(List<MockDevice> account, String? self) {
    if (paired.isEmpty) return account;
    final remaining = Map.of(paired);
    return [
      for (final d in account)
        if (remaining.remove(d.id) case final p?
            when !d.isThis &&
                (d.remote?.platform ?? d.platform.name) == p.platform)
          MockDevice.fromRemote(p.merge(d.remote), thisId: self)
        else
          d,
      for (final p in remaining.values)
        if (p.id != self) MockDevice.fromRemote(p.merge(null), thisId: self),
    ];
  }

  Future<void> start(SharedPreferences prefs, LocalDevice d) async {
    if (_closed) return;
    _prefs = prefs;
    _device = d;
    _identity = LanIdentity(prefs, d.id, macOS: Platform.isMacOS);
    pairingServiceEnabled = _identity.servicePin != null;
    visible = ORRemote.supported && (prefs.getBool(_share) ?? true);
    allowPublic = ORRemote.supported && (prefs.getBool(_publicStore) ?? false);
    final savedOrigin = prefs.get(_blindStore);
    final savedEnabled = prefs.get(_blindEnabledStore);
    final legacyEnabled = savedOrigin is String &&
        (normalizeBlindOrigin(savedOrigin) ?? '').isNotEmpty;
    if (savedEnabled is bool ? savedEnabled : legacyEnabled) {
      _blindOrigin = builtinBlindOrigin();
      if (savedOrigin != _blindOrigin) await _saveBlindOrigin();
    }
    final savedPerms = prefs.getString(_blindSharePermsStore);
    if (savedPerms != null) {
      try {
        _sharePermissions = BlindSharePermissions.fromJson(
          jsonDecode(savedPerms),
        );
      } catch (_) {
        _sharePermissions = const BlindSharePermissions();
      }
    }
    final rawPairs = <String, LanPeer>{};
    for (final raw in prefs.getStringList(_store) ?? const <String>[]) {
      final p = LanPeer.restore(raw);
      if (p != null && p.id != d.id) {
        rawPairs[p.id] = p;
        if (p._seq != null && p._seq! > _opSeq) _opSeq = p._seq!;
      }
    }
    for (final raw in prefs.getStringList(_recentStore) ?? const <String>[]) {
      final p = LanPeer.restore(raw);
      if (p != null && p.id != d.id && !rawPairs.containsKey(p.id)) {
        recent.add(p);
      }
    }
    final rawRevoked = <String, _RevokedPeer>{};
    final cutoff = DateTime.now().subtract(_revokedTtl);
    var prunedRevoked = false;
    var repairedPairs = false;
    for (final raw in prefs.getStringList(_revokedStore) ?? const <String>[]) {
      final r = _RevokedPeer.restore(raw);
      if (r == null || r.id == d.id) {
        prunedRevoked = true;
        continue;
      }
      if (r.seq != null && r.seq! > _opSeq) _opSeq = r.seq!;
      rawRevoked[r.id] = r;
    }
    for (final entry in rawPairs.entries) {
      final id = entry.key;
      final p = entry.value;
      final r = rawRevoked[id];
      if (r == null) {
        paired[id] = p;
        continue;
      }
      if (r.seq != null && (p._seq == null || r.seq! >= p._seq!)) {
        // 撤销操作晚于配对记录，禁止恢复旧配对；在 pairs 写入成功前保留墓碑。
        repairedPairs = true;
        pendingUnpairSave[id] = p;
        _revoked[id] = r.copyWith(localSaved: false);
      } else if (p._seq != null && (r.seq == null || p._seq! > r.seq!)) {
        // 重新配对晚于旧撤销记录，保留新配对。
        paired[id] = p;
        prunedRevoked = true;
      } else {
        // 旧版双无序号冲突记录：暂停自动信任，交由用户重新确认。
        conflictedPairs[id] = p;
        _revoked[id] = r.copyWith(localSaved: false);
        if (p.desktop && p.known.isNotEmpty) {
          recent
            ..removeWhere((x) => x.id == id)
            ..insert(0, p);
          if (recent.length > maxRecent) recent.removeLast();
        }
      }
    }
    for (final entry in rawRevoked.entries) {
      if (rawPairs.containsKey(entry.key)) continue;
      final r = entry.value;
      if (r.delivered || r.at.isBefore(cutoff)) {
        prunedRevoked = true;
        continue;
      }
      if (!r.localSaved) {
        _revoked[entry.key] = r.copyWith(localSaved: true);
        prunedRevoked = true;
      } else {
        _revoked[entry.key] = r;
      }
    }
    if (repairedPairs) {
      final savedPairs = await _save();
      if (savedPairs) {
        pendingUnpairSave.clear();
        final toDrop = <String>[];
        final toUpgrade = <String, _RevokedPeer>{};
        for (final entry in _revoked.entries) {
          if (conflictedPairs.containsKey(entry.key)) continue;
          final r = entry.value;
          if (r.delivered || r.at.isBefore(cutoff)) {
            toDrop.add(entry.key);
          } else if (!r.localSaved) {
            toUpgrade[entry.key] = r.copyWith(localSaved: true);
          }
        }
        if (toDrop.isNotEmpty || toUpgrade.isNotEmpty) {
          for (final k in toDrop) {
            _revoked.remove(k);
          }
          _revoked.addAll(toUpgrade);
          prunedRevoked = true;
        }
      }
    }
    if (prunedRevoked) await _saveRevoked();
    if (conflictedPairs.isNotEmpty) {
      unawaited(_saveRecent());
      pairConflictsDetected?.call(conflictedPairs.values.toList());
    }
    WidgetsBinding.instance.addObserver(this);
    _dns = dnsReady().listen((_) {
      if (!_closed && ready && blindEnabled) {
        _bridge?.send(const {'kind': 'blind-refresh'});
      }
    });
    _path = networkPath().listen((available) {
      for (final peer in paired.values) {
        peer.lastSeen = null;
      }
      seen.clear();
      if (ready) {
        _bridge?.send({'kind': 'network-changed', 'online': available});
      }
      changed();
      if (available) {
        unawaited(_discover());
      } else {
        unawaited(_stopDiscovery());
      }
    });
    changed();
    await _launch();
  }

  Future<void> _launch({bool interactive = false}) async {
    if (_closed || _starting || changingPairingService || active) return;
    _starting = true;
    _retry?.cancel();
    try {
      if (Platform.isMacOS && !pairingServiceEnabled && !serviceSupported) {
        if (paired.isNotEmpty) {
          serviceSupported = await _identity.serviceSupported().timeout(
            const Duration(seconds: 2),
            onTimeout: () => false,
          );
          if (_closed) return;
        } else {
          // Warm support detection without blocking an unpaired first launch if
          // the native channel is unavailable (e.g. headless widget tests).
          unawaited(
            _identity.serviceSupported().then((supported) {
              if (_closed || !supported || serviceSupported) return;
              serviceSupported = true;
              changed();
            }),
          );
        }
      }
      // Resolve a pre-existing pairing before the LAN helper asks for a
      // seed. A declined dialog is never retried automatically. An explicit
      // search can still use the original keychain for this session.
      if ((serviceSupported || (Platform.isMacOS && deferPairingAuthorization)) &&
          !pairingServiceEnabled && paired.isNotEmpty && !interactive) {
        if (!await _enroll(automatic: true)) throw const LanIdentityUnavailable();
        if (_closed) return;
      }
      // Keep the unavailable state stable during a retry, until we actually
      // have the certificate from the user's selected service.
      final pin = _identity.servicePin;
      final cert = pin == null ? null : await _identity.certificate(pin);
      if (_closed) return;
      _serviceRetryIndex = 0;
      identityUnavailable = false;
      if (failed) {
        failed = discoverFailed = false;
        changed();
      }
      // Linux keeps its per-installation key inside the native helper.
      final seed = Platform.isLinux || pin != null
          ? ''
          : await _identity.load(hasPairs: paired.isNotEmpty);
      final name = await resolveLocalDeviceName().timeout(
        const Duration(seconds: 2),
        onTimeout: () => _device.name,
      );
      if (_closed) return;
      final bridge = await startBridge(
        'lan',
        'openremote://local-network-v1',
      );
      if (_closed) {
        bridge.stop();
        return;
      }
      _activeServicePin = pin;
      _bridge = bridge;
      void end() {
        if (_bridge != bridge) return;
        _bridge = null;
        _activeServicePin = _localPin = null;
        bridge.stop();
        origin = '';
        hostToken = '';
        port = 0;
        _ticket = null;
        _resetBlind();
        for (final p in paired.values) {
          p.token = null;
          p.lastSeen = null;
        }
        seen.clear();
        _poll?.cancel();
        unawaited(_stopDiscovery());
        _cancelPending();
        disconnected?.call();
        _failed();
      }

      bridge.events.listen(
        (e) {
          if (_bridge == bridge && !_closed) _receive(e);
        },
        onError: (Object _) => end(),
        onDone: end,
        cancelOnError: true,
      );
      final pendingRemote = [
        for (final r in _revoked.values)
          if (!r.delivered && !conflictedPairs.containsKey(r.id) &&
              !paired.containsKey(r.id)) r.toBridge(),
      ];
      bridge.send({
        'kind': 'init',
        'device': {
          ..._device.toJson(),
          'pin': ?pin,
          'name': name.isEmpty ? _device.name : name,
        },
        if (cert != null) 'certificate': cert else 'seed': seed,
        'host': ORRemote.supported,
        'visible': visible,
        'public': allowPublic,
        'ackUnpair': true,
        'blindOrigin': blindOrigin,
        'sharePermissions': _sharePermissions.toJson(),
        'blindRooms': {
          for (final p in paired.values) p.id: ?p._blindRoom,
        },
        'peers': [for (final p in paired.values) p.identity],
        if (pendingRemote.isNotEmpty) 'revoked': pendingRemote,
      });
    } on LanIdentityUnavailable {
      // A rejected system prompt must not be reopened by the retry timer.
      // A service may still be starting at login. Only retry that silent path.
      if (!_closed) {
        identityUnavailable = failed = true;
        final pin = _identity.servicePin;
        if (pin != null) {
          final seconds = _serviceRetrySeconds[_serviceRetryIndex];
          if (_serviceRetryIndex < _serviceRetrySeconds.length - 1) {
            _serviceRetryIndex++;
          }
          _retry = Timer(Duration(seconds: seconds), () {
            if (!_closed && pin == _identity.servicePin) unawaited(_launch());
          });
        }
        changed();
      }
    } on MissingPluginException {
      if (!_closed) {
        failed = true;
        changed();
      }
    } on FileHelperUnavailable {
      if (!_closed) {
        failed = true;
        changed();
      }
    } catch (_) {
      _failed();
    } finally {
      _starting = false;
    }
  }

  void _failed() {
    if (_closed) return;
    failed = true;
    pairing = null;
    _endRequest();
    changed();
    _retry?.cancel();
    _retry = Timer(const Duration(seconds: 30), _launch);
  }

  int _serial = 0;
  final _pending = <String, Completer<LanJson?>>{};
  Future<LanJson?> Function(LanPeer peer, String op, String ref)? serve;

  void _cancelPending() {
    for (final call in _pending.values) {
      if (!call.isCompleted) call.complete(null);
    }
    _pending.clear();
  }

  Future<LanJson> call(String id, String operation) async {
    final peer = paired[id];
    const denied = ORClientFailure('lan_unavailable');
    if (peer == null || !ready ||
        (operation == 'wake' ? peer.wake == null || peer.viaBlind : !peer.lanOnline)) {
      throw denied;
    }
    final ref = (++_serial).toString();
    final result = Completer<LanJson?>();
    _pending[ref] = result;
    try {
      _bridge!.send({
        'kind': 'call',
        'operation': operation,
        'id': id,
        'ref': ref,
        if (operation == 'wake') 'wake': peer.wake,
      });
      final answer = await result.future.timeout(
        const Duration(seconds: 50),
        onTimeout: () => null,
      );
      if (_closed || peer != paired[id] || answer == null) throw denied;
      return answer;
    } finally {
      _pending.remove(ref);
    }
  }

  Future<void> _respond(String id, String op, String ref) async {
    final peer = paired[id], bridge = _bridge;
    LanJson? data;
    try {
      if (peer != null && ORRemote.supported) {
        data = await serve?.call(peer, op, ref);
      }
    } catch (_) {
      data = null;
    }
    if (!_closed && bridge == _bridge) {
      bridge?.send({
        'kind': 'reply',
        'ref': ref,
        'data': peer == paired[id] ? data : null,
      });
    }
  }

  Future<void> _profile(LanPeer peer) async {
    if (!peer.lanOnline || peer.loading) return;
    peer.loading = true;
    try {
      final info = await call(peer.id, 'profile');
      final data = info['data'] as LanJson;
      final encoded = data['wallpaper'];
      peer.details = DeviceDetails.fromJson(data['details']);
      peer.software = DeviceSoftware.fromJson(data);
      peer.tools = data['tools'] == true;
      peer.wake = info['wake'] as LanJson?;
      peer.wallpaper = encoded is String && encoded.length <= 400000
          ? base64Decode(encoded)
          : null;
      peer.profileTime = DateTime.now();
      await _save();
      if (!_closed) changed();
    } catch (_) {
      // The host can go offline while gathering its display metadata.
    } finally {
      peer.loading = false;
    }
  }

  Future<List<QuickLaunchApp>> catalog(String id) async {
    final info = await call(id, 'catalog');
    final items = info['data']['apps'];
    if (items is! List) {
      throw const ORClientFailure(ORClientFailure.invalidResponse);
    }
    return items.map(QuickLaunchApp.fromNative).nonNulls.toList();
  }

  Future<QuickLaunchList> pinApps(String id, List<QuickLaunchApp> items) async {
    final p = paired[id];
    if (p == null || items.length > maxQuickLaunchApps) {
      throw const ORClientFailure(ORClientFailure.invalidRequest);
    }
    final previous = p.apps;
    final next = List<QuickLaunchApp>.unmodifiable(items);
    p.apps = next;
    final saved = await _save();
    if (!saved) {
      if (identical(p.apps, next)) {
        p.apps = previous;
      }
      throw const ORClientFailure('save_failed');
    }
    return QuickLaunchList('', p.apps);
  }

  Future<void> _sign(String pin, String ref, String data) async {
    final bridge = _bridge;
    String? signature;
    try {
      signature = await _identity.sign(pin, data);
    } catch (_) {
      // Fail the handshake, without opening a fallback credential prompt.
    }
    if (!_closed && bridge == _bridge) {
      bridge?.send({'kind': 'reply', 'ref': ref, 'data': signature});
    }
  }

  void _receive(LanJson e) {
    final id = e['id'] is String ? e['id'] as String : null;
    switch (e['kind']) {
      case 'blind-room':
        final peer = paired[id];
        if (peer == null || peer.token == null || peer.token != e['token']) {
          return;
        }
        peer._setBlindRoom(e['room']);
        unawaited(_save());
        return;
      case 'blind-presence':
        final peer = paired[id];
        if (e['token'] != null && e['token'] != peer?.token) return;
        final online = e['online'], usage = e['usage'] ?? '';
        if (!blindEnabled || e['origin'] != blindOrigin || peer == null ||
            online is! bool || !const {'', 'lan', 'account'}.contains(usage)) {
          return;
        }
        final next = online ? usage as String : null;
        if (next == peer._blindUsage) return;
        peer._blindUsage = next;
        if (online && blindError == 'unavailable') blindError = null;
      case 'blind-invite':
        final isTemp = e['temporary'] ?? false;
        final expectedOrigin = isTemp ? _assistOrigin : blindOrigin;
        final allowed = isTemp ? canInviteAssist : canInviteBlind;
        if (_blindExpiry == null || !allowed ||
            e['origin'] != expectedOrigin || _blindInvite != null) {
          return;
        }
        if (isTemp != _temporary) return;
        _blindInvite = BlindInvite.fromEvent(e);
        if (_blindInvite == null) _blindFailed('invalid');
      case 'blind-error':
        final originMatch =
            (blindEnabled && e['origin'] == blindOrigin) ||
            (_assistOrigin.isNotEmpty && e['origin'] == _assistOrigin);
        if (!originMatch) {
          return;
        }
        final reason = e['reason'];
        if (reason != 'unavailable' && _blindExpiry == null && !blindPairing) {
          return;
        }
        _blindFailed(reason as String? ?? 'unavailable');
      case 'pairing-sign':
        if (_activeServicePin case final pin?) {
          unawaited(_sign(pin, e['ref'] as String, e['data'] as String));
        }
        return;
      case 'result':
        final pending = _pending.remove(e['ref']);
        pending?.complete(e['data'] is LanJson ? e : null);
        return;
      case 'handoff':
        if (id != null && (e['mode'] == 'control' || e['mode'] == 'view')) {
          unawaited(_respond(id, 'handoff-${e['mode']}', e['ref'] as String));
        }
        return;
      case 'handoff-ended':
        handoffEnded?.call(e['ref'] as String);
        return;
      case 'request':
        if (id != null) {
          unawaited(_respond(id, e['operation'] as String, e['ref'] as String));
        }
        return;
      case 'origin':
        final next = e['origin'] as String?;
        if (next != null && next.isNotEmpty) origin = next;
      case 'ready':
        _localPin = e['localPin'] as String?;
        failed = false;
        origin = e['origin'] as String;
        hostToken = e['token'] as String;
        port = e['port'] as int;
        reportUsage(_usage);
        if (_codeOpen) showCode(true);
        for (final p in paired.values) {
          p.token = (e['bindings'] as Map)[p.id] as String?;
          _authorizePair(p);
        }
        unawaited(_discover());
        _poll?.cancel();
        _poll = Timer.periodic(const Duration(seconds: 10), (_) => _probe());
      case 'seen':
        final p = LanPeer.parse(e['device']);
        if (p == null || p.id == _device.id || !p.desktop) return;
        final device = paired[p.id] ?? p;
        if (device.pin != p.pin || device.platform != p.platform) return;
        final probed = e['probed'] as String? ?? e['address'] as String;
        final requested = _requested.contains(probed);
        final forgotten = _forgotten[p.id];
        if (forgotten != null && !requested) {
          if (DateTime.now().difference(forgotten) <
              const Duration(seconds: 5)) {
            return;
          }
          _forgotten.remove(p.id);
        }
        final usage = e['trusted'] == true && e['usage'] is String
            ? e['usage'] as String
            : '';
        final updated =
            device.usage != usage ||
            device.lastSeen == null ||
            device.address != e['address'] ||
            device.trusted != (e['trusted'] == true);
        device.usage = usage;
        device.lastSeen = DateTime.now();
        final added = !device.known.contains(probed);
        if (added) device.remember(probed);
        device.address = e['address'] as String;
        device.trusted = e['trusted'] == true;
        seen[p.id] = device;
        if (device.lanOnline &&
            (updated ||
                device.profileTime == null ||
                DateTime.now().difference(device.profileTime!) >
                    const Duration(minutes: 5))) {
          unawaited(_profile(device));
        }
        if (addressFailure?.reason != 'closed' &&
            addressFailure?.addresses.contains(probed) == true) {
          addressFailure = null;
        }
        if (requested) {
          final expected = _expected;
          if (expected != null && expected.pin != device.pin) {
            // Another computer uses the remembered address now.
            _addressFailed(probed, 'changed');
          } else {
            _endRequest();
            if (!device.trusted) pair(device);
          }
        }
        if (!updated && !added) return;
        if (paired.containsKey(p.id) && device.trusted) unawaited(_save());
      case 'confirm':
        final d = LanPeer.parse(e['device']);
        if (d == null || id == null) return;
        final temporary = e['temporary'] == true;
        if (temporary != confirmingShare ||
            temporary && (e['incoming'] != blindInviting || question != null ||
                _confirmedShare != null || d.id == _device.id ||
                (!blindInviting && !d.desktop))) {
          _bridge?.send({'kind': 'answer', 'id': id, 'allow': false});
          return;
        }
        question = id;
        _confirmingSharePerms = temporary
            ? (e['permissions'] is Map
                ? BlindSharePermissions.fromJson(e['permissions'])
                : (e['incoming'] == true ? _sharePermissions : null))
            : null;
        unawaited(_ask(id, d, e['code'] as String, e['incoming'] == true));
      case 'dismiss':
        if (question == id) {
          question = null;
          _confirmingSharePerms = null;
          dismiss?.call();
        }
      case 'blind-shared':
        final peer = LanPeer.parse(e['device']);
        final token = e['token'];
        final approved = _confirmedShare;
        if (!confirmingShare || !ready || approved == null || peer == null ||
            peer.id != approved.id || peer.pin != approved.pin ||
            peer.platform != approved.platform || e['incoming'] != blindInviting ||
            token is! String || token.isEmpty) {
          return;
        }
        final incoming = blindInviting;
        final perms = BlindSharePermissions.fromJson(e['permissions']);
        final eventOrigin = e['origin'] is String && (e['origin'] as String).isNotEmpty
            ? e['origin'] as String
            : _assistOrigin;
        _endBlindPairing(clearAssist: false);
        shareCount++;
        if (incoming) {
          _clearSharedHost(clearAssist: false);
          approved.token = token;
          _activeHostPerms = perms;
          _pendingHost = approved;
          if (eventOrigin.isNotEmpty) _assistOrigin = eventOrigin;
          _hostExpiry = Timer(const Duration(minutes: 1), _clearSharedHost);
        } else {
          _activeViewerPerms = perms;
          _sharedViewer = (id: approved.id, token: token);
          if (eventOrigin.isNotEmpty) _assistOrigin = eventOrigin;
          shared?.call(peer, token);
        }
        _maybeClearAssistOrigin();
      case 'blind-share-ended':
        if (e['incoming'] == true) {
          final host = _activeHost ?? _pendingHost;
          if (host == null || host.id != id || host.token != e['token']) return;
          _clearSharedHost();
        } else if (e['incoming'] == false) {
          final viewer = _sharedViewer;
          if (viewer == null || viewer.id != id || viewer.token != e['token']) return;
          _sharedViewer = null;
          _maybeClearAssistOrigin();
          sharedViewerEnded?.call(viewer.id, viewer.token);
        }
      case 'paired':
        if (confirmingShare || e['temporary'] == true) return;
        final d = LanPeer.parse(e['device']);
        if (d == null) return;
        final old = seen[d.id];
        d.token = e['token'] as String;
        d._seq = ++_opSeq;
        d._setBlindRoom(e['blindRoom']);
        if (old != null && old.pin == d.pin) {
          d.trusted = old.trusted || (!blindPairing && _blindExpiry == null);
          d.address = old.address;
          d.known = old.known;
          d.lastSeen = old.lastSeen;
          seen[d.id] = d;
        }
        paired[d.id] = d;
        _forgotten.remove(d.id);
        conflictedPairs.remove(d.id);
        pendingUnpairSave.remove(d.id);
        pendingRevokeSave.remove(d.id);
        removeRecent(d.id);
        unawaited(_profile(d));
        _endBlindPairing();
        pairing = null;
        addressFailure = null;
        _dropInvite();
        _authorizePair(d);
        unawaited(_savePairAndEnroll(d));
        _probe();
      case 'unpaired':
        if (id == null) return;
        final ref = e['ref'] as String?;
        final peer = paired[id];
        if (peer == null) {
          if (ref != null) {
            _bridge?.send({'kind': 'reply', 'ref': ref, 'data': true});
          }
          return;
        }
        if (e['token'] != null && e['token'] != peer.token) {
          if (ref != null) {
            _bridge?.send({'kind': 'reply', 'ref': ref, 'data': false});
          }
          return;
        }
        conflictedPairs.remove(id);
        pendingUnpairSave.remove(id);
        pendingRevokeSave.remove(id);
        _applyForgetMemory(id, remote: true);
        _revoked[id] = _RevokedPeer(
          id: peer.id, pin: peer.pin, platform: peer.platform, room: '',
          at: DateTime.now(), seq: ++_opSeq, localSaved: false, delivered: true,
        );
        unawaited(_finishRemoteUnpair(id, peer, ref));
        peerForgotten?.call(id);
      case 'revoked-done':
        if (id == null) return;
        final cur = _revoked[id];
        if (cur == null ||
            conflictedPairs.containsKey(id) ||
            paired.containsKey(id) ||
            (e['pin'] != null && cur.pin != e['pin'])) {
          return;
        }
        _revoked[id] = cur.copyWith(delivered: true);
        unawaited(_saveRevoked());
        return;
      case 'failed':
        _endBlindPairing();
        pairing = null;
        _dropInvite();
        final reason = e['reason'] as String?;
        final address = seen[id]?.address;
        if (reason == 'closed' && address != null) {
          addressFailure = (addresses: [address], reason: reason);
        }
        pairingFailed?.call(reason);
      case 'unreachable':
        if (!_addressFailed(e['address'] as String?, e['reason'] as String?)) {
          return;
        }
      case 'ticket':
        _ticket = e['ticket'] as String?;
        _hostPin = e['pin'] as String?;
      case 'prepare':
        final pending = _pendingHost;
        if (e['temporary'] == true) {
          final role = e['role'];
          if (role == 'host') {
            if (pending == null || pending.id != id) return;
            _hostExpiry?.cancel();
            _hostExpiry = null;
            _pendingHost = null;
            _activeHost = pending;
            prepareSharedHost?.call(pending);
          } else if (role == 'files') {
            final active = _activeHost;
            if (active == null || active.id != id || !_activeHostPerms.files) {
              return;
            }
            prepareSharedFiles?.call(active);
          }
        } else if (id != null && paired.containsKey(id)) {
          prepare?.call(e['role'] as String, id);
        }
      default:
        return;
    }
    changed();
  }

  Future<void> _ask(String id, LanPeer p, String code, bool incoming) async {
    final temporary = confirmingShare;
    var allow = false;
    try {
      if (await confirm?.call(p, code, incoming) == true &&
          !_closed &&
          question == id) {
        try {
          if (!temporary) {
            await _identity.confirm();
            identityUnavailable = false;
          }
          allow = true;
        } catch (_) {
          identityUnavailable = true;
          if (incoming && !_closed) pairingFailed?.call();
        }
      }
    } finally {
      if (!_closed && question == id) {
        if (temporary && allow) _confirmedShare = p;
        _bridge?.send({'kind': 'answer', 'id': id, 'allow': allow});
        question = null;
        _confirmingSharePerms = null;
      }
    }
  }

  bool pair(LanPeer p) {
    if (_closed ||
        !ready ||
        _blindExpiry != null ||
        pairing != null ||
        p.address == null) {
      return false;
    }
    pairing = p.id;
    _bridge?.send({
      'kind': 'pair',
      'address': p.address,
      'device': p.identity,
      if (_invite?.pin == p.pin) 'ticket': ?_invite?.ticket,
      'routed': _manual.contains(p.address),
    });
    changed();
    return true;
  }

  /// 开关跨网连接。关掉时只停连接，持久化里的信令地址保持不变。
  Future<bool> setBlindEnabled(bool enable) async {
    if (_closed || _savingBlind) return false;
    if (enable == blindEnabled) return true;
    _savingBlind = true;
    try {
      if (enable && !await _saveBlindOrigin()) return false;
      final saved = await _prefs.setBool(_blindEnabledStore, enable);
      if (!saved) return false;
    } catch (_) {
      return false;
    } finally {
      _savingBlind = false;
    }
    if (_closed) return false;
    _resetLongTermBlind();
    _blindOrigin = enable ? builtinBlindOrigin() : '';
    _bridge?.send({'kind': 'blind-config', 'blindOrigin': _blindOrigin});
    changed();
    return true;
  }

  Future<bool> _saveBlindOrigin() async {
    try {
      return await _prefs.setString(_blindStore, builtinBlindOrigin());
    } catch (_) {
      return false;
    }
  }

  /// 更新一次性临时共享的权限配置，并同步给本地跨网核心。
  Future<void> setSharePermissions(BlindSharePermissions next) async {
    if (_closed || next == _sharePermissions) return;
    _sharePermissions = next;
    try {
      await _prefs.setString(_blindSharePermsStore, jsonEncode(next.toJson()));
    } catch (_) {}
    if (_closed) return;
    _bridge?.send({
      'kind': 'blind-share-permissions',
      'sharePermissions': next.toJson(),
    });
    if (confirmingShare && question != null) {
      // 确认期间权限范围变化时关闭旧弹窗，要求重新核对确认。
      final q = question!;
      question = null;
      _confirmingSharePerms = null;
      _bridge?.send({'kind': 'answer', 'id': q, 'allow': false});
      dismiss?.call();
    }
    changed();
  }

  void _maybeClearAssistOrigin() {
    if (_blindExpiry == null &&
        !blindPairing &&
        _activeHost == null &&
        _pendingHost == null &&
        _sharedViewer == null) {
      _assistOrigin = '';
    }
  }

  void releaseSharedViewer(String id, String token) {
    if (_sharedViewer == (id: id, token: token)) {
      _sharedViewer = null;
      _maybeClearAssistOrigin();
    }
  }

  void _clearSharedHost({bool clearAssist = true}) {
    _hostExpiry?.cancel();
    _hostExpiry = null;
    _pendingHost = null;
    final active = _activeHost;
    _activeHost = null;
    if (clearAssist) _maybeClearAssistOrigin();
    if (active != null) sharedHostEnded?.call(active);
  }

  void _resetLongTermBlind() {
    if (!_temporary) _endBlindPairing(clearAssist: false);
    for (final peer in paired.values) {
      peer._blindUsage = null;
    }
  }

  void _resetBlind() {
    _clearSharedHost();
    final viewer = _sharedViewer;
    _sharedViewer = null;
    if (viewer != null) sharedViewerEnded?.call(viewer.id, viewer.token);
    _endBlindPairing();
    _assistOrigin = '';
    for (final peer in paired.values) {
      peer._blindUsage = null;
    }
  }

  void _cancelBlindInvite({bool clearAssist = true}) {
    if (_blindExpiry == null) return;
    _clearConfirmation();
    _blindExpiry?.cancel();
    _blindExpiry = null;
    _blindInvite = null;
    _bridge?.send({'kind': 'blind-invite', 'allow': false, 'temporary': _temporary});
    if (clearAssist) _maybeClearAssistOrigin();
  }

  void _clearConfirmation() {
    if (confirmingShare && question != null) {
      question = null;
      _confirmingSharePerms = null;
      dismiss?.call();
    }
    _confirmedShare = null;
  }

  void _endBlindPairing({bool clearAssist = true}) {
    if (blindPairing) _clearConfirmation();
    _cancelBlindInvite(clearAssist: clearAssist);
    if (blindPairing) pairing = null;
    blindError = null;
    if (clearAssist) _maybeClearAssistOrigin();
  }

  void _blindFailed(String reason) {
    final outgoing = blindPairing;
    _endBlindPairing();
    blindError = reason;
    if (outgoing) pairingFailed?.call(reason);
  }

  /// 页面离开时静默释放未进入确认流程的临时协助邀请。
  void cancelIdleTemporaryInvite() {
    if (_closed || !blindInviting || !_temporary || question != null) return;
    _cancelBlindInvite();
    scheduleMicrotask(() {
      if (!_closed) changed();
    });
  }

  bool showBlindInvite(bool allow, {bool temporary = false, bool notify = true}) {
    if (_closed) return false;
    if (!allow) {
      _cancelBlindInvite();
    } else {
      final allowed = temporary ? canInviteAssist : canInviteBlind;
      if (!ready || !allowed || _blindExpiry != null ||
          pairing != null || connecting.isNotEmpty) {
        return false;
      }
      blindError = null;
      _temporary = temporary;
      if (temporary) _assistOrigin = builtinBlindOrigin();
      _blindExpiry = Timer(Duration(minutes: temporary ? 10 : 5), () {
        _blindFailed('expired');
        changed();
      });
      _bridge?.send({
        'kind': 'blind-invite',
        'allow': true,
        'temporary': temporary,
        if (temporary) 'blindOrigin': _assistOrigin,
      });
    }
    if (notify) changed();
    return true;
  }

  bool pairBlind(String raw, {bool? temporary}) {
    final invitation = BlindInvite.parse(raw);
    if (_closed || !ready || invitation == null ||
        (temporary != null && invitation.temporary != temporary) ||
        (!invitation.temporary && !blindEnabled) ||
        _blindExpiry != null || pairing != null || connecting.isNotEmpty) {
      return false;
    }
    blindError = null;
    _temporary = invitation.temporary;
    if (invitation.temporary) _assistOrigin = builtinBlindOrigin();
    pairing = 'blind';
    _bridge?.send({
      'kind': 'blind-pair',
      if (invitation.temporary) ...{
        'temporary': true,
        'blindOrigin': _assistOrigin,
      },
      if (invitation.code.isNotEmpty)
        'code': invitation.code
      else ...{
        'ticket': invitation.ticket,
        'device': {'pin': invitation.pin},
      },
    });
    changed();
    return true;
  }

  Future<UnpairResult> forget(
    String id, {
    bool notifyPeer = true,
    bool conflictOnly = false,
  }) async {
    if (conflictOnly) {
      if (paired.containsKey(id)) {
        return const UnpairResult(localSaved: true, revokeSaved: true);
      }
      if (!conflictedPairs.containsKey(id) &&
          !pendingUnpairSave.containsKey(id)) {
        final revokeSaved = pendingRevokeSave.containsKey(id)
            ? await retryRevokeSave(id)
            : true;
        return UnpairResult(localSaved: true, revokeSaved: revokeSaved);
      }
    }
    final p = paired[id] ?? pendingUnpairSave[id] ?? conflictedPairs[id];
    final hadActive = paired.containsKey(id);
    if (hadActive && p != null) {
      final addresses = {?p.address, ...p.known}.toList();
      final rev = _RevokedPeer(
        id: p.id,
        pin: p.pin,
        platform: p.platform,
        room: notifyPeer ? (p._blindRoom ?? '') : '',
        at: DateTime.now(),
        seq: ++_opSeq,
        localSaved: false,
        delivered: !notifyPeer,
      );
      _revoked.remove(id);
      _revoked[id] = rev;
      while (_revoked.length > _maxRevoked) {
        final evictKey = _revoked.entries
            .where((e) => e.value.localSaved)
            .map((e) => e.key)
            .firstOrNull;
        if (evictKey == null) break;
        _revoked.remove(evictKey);
      }
      if (notifyPeer) {
        _bridge?.send({
          'kind': 'forget',
          'id': id,
          if (addresses.isNotEmpty) 'addresses': addresses,
        });
      }
      _applyForgetMemory(id, remote: false);
    } else if (conflictedPairs.containsKey(id)) {
      final conflicted = conflictedPairs[id]!;
      final existingRevoked = _revoked[id];
      if (!notifyPeer) {
        final prevPendingRevoke = pendingRevokeSave[id];
        final barrier = existingRevoked != null
            ? existingRevoked.copyWith(
                seq: ++_opSeq,
                localSaved: false,
                delivered: true,
                room: '',
              )
            : _RevokedPeer(
                id: conflicted.id,
                pin: conflicted.pin,
                platform: conflicted.platform,
                room: '',
                at: DateTime.now(),
                seq: ++_opSeq,
                localSaved: false,
                delivered: true,
              );
        _revoked[id] = barrier;
        final barrierSaved = await _saveRevoked();
        if (paired.containsKey(id)) {
          return conflictOnly
              ? const UnpairResult(localSaved: true, revokeSaved: true)
              : const UnpairResult(localSaved: false, revokeSaved: true);
        }
        if (_revoked[id] != barrier) {
          return const UnpairResult(localSaved: false, revokeSaved: true);
        }
        if (!barrierSaved) {
          if (existingRevoked != null) {
            _revoked[id] = existingRevoked;
          } else {
            _revoked.remove(id);
          }
          if (prevPendingRevoke != null) {
            pendingRevokeSave[id] = prevPendingRevoke;
          } else {
            pendingRevokeSave.remove(id);
          }
          if (!_closed) changed();
          return const UnpairResult(
            localSaved: false,
            revokeSaved: false,
            conflictPreserved: true,
          );
        }
        conflictedPairs.remove(id);
        if (recent.any((r) => r.id == id)) {
          recent.removeWhere((r) => r.id == id);
          unawaited(_saveRecent());
        }
        return _persistUnpair(id, conflicted, conflictOnly: conflictOnly);
      }
      conflictedPairs.remove(id);
      if (recent.any((r) => r.id == id)) {
        recent.removeWhere((r) => r.id == id);
        unawaited(_saveRecent());
      }
      if (existingRevoked != null) {
        _revoked[id] = existingRevoked.copyWith(
          seq: ++_opSeq,
          localSaved: false,
        );
      } else if (p != null) {
        _revoked[id] = _RevokedPeer(
          id: p.id,
          pin: p.pin,
          platform: p.platform,
          room: p._blindRoom ?? '',
          at: DateTime.now(),
          seq: ++_opSeq,
          localSaved: false,
          delivered: false,
        );
      }
    } else if (!notifyPeer) {
      final existingRevoked = _revoked[id];
      if (existingRevoked != null &&
          (!existingRevoked.delivered || existingRevoked.room.isNotEmpty)) {
        final prevPendingRevoke = pendingRevokeSave[id];
        final barrier = existingRevoked.copyWith(
          seq: ++_opSeq,
          localSaved: false,
          delivered: true,
          room: '',
        );
        _revoked[id] = barrier;
        final barrierSaved = await _saveRevoked();
        if (paired.containsKey(id)) {
          return conflictOnly
              ? const UnpairResult(localSaved: true, revokeSaved: true)
              : const UnpairResult(localSaved: false, revokeSaved: true);
        }
        if (_revoked[id] != barrier) {
          return const UnpairResult(localSaved: false, revokeSaved: true);
        }
        if (!barrierSaved) {
          _revoked[id] = existingRevoked;
          if (prevPendingRevoke != null) {
            pendingRevokeSave[id] = prevPendingRevoke;
          } else {
            pendingRevokeSave.remove(id);
          }
          if (!_closed) changed();
          return const UnpairResult(localSaved: false, revokeSaved: false);
        }
      }
    }
    return _persistUnpair(id, p, conflictOnly: conflictOnly);
  }

  Future<void> _finishRemoteUnpair(
    String id,
    LanPeer peer,
    String? ref,
  ) async {
    final result = await _persistUnpair(id, peer);
    if (ref != null && !_closed) {
      _bridge?.send({'kind': 'reply', 'ref': ref, 'data': result.localSaved});
    }
  }

  Future<UnpairResult> _persistUnpair(
    String id,
    LanPeer? p, {
    bool conflictOnly = false,
  }) async {
    final seq = _revoked[id]?.seq;
    final localSaved = await _save();
    if (paired.containsKey(id)) {
      return UnpairResult(
        localSaved: conflictOnly ? true : localSaved,
        revokeSaved: true,
      );
    }
    if (_revoked[id]?.seq != seq) {
      return UnpairResult(localSaved: localSaved, revokeSaved: true);
    }
    if (localSaved) {
      pendingUnpairSave.remove(id);
      final cur = _revoked[id];
      if (cur != null) _revoked[id] = cur.copyWith(localSaved: true);
    } else if (p != null) {
      pendingUnpairSave[id] = p;
    }
    final revokeSaved = await _saveRevoked();
    if (!_closed) changed();
    return UnpairResult(localSaved: localSaved, revokeSaved: revokeSaved);
  }

  Future<bool> retryRevokeSave(String id) async {
    if (!pendingRevokeSave.containsKey(id)) return true;
    final saved = await _saveRevoked();
    if (saved && !_closed) changed();
    return saved;
  }

  void _applyForgetMemory(String id, {required bool remote}) {
    final p = paired.remove(id);
    // Discovery lists it again if it really is nearby.
    seen.remove(id);
    if (p != null) {
      p.token = null;
      p.trusted = false;
      p.lastSeen = null;
      p._blindUsage = null;
      p._blindRoom = null;
      _manual.removeAll(p.known);
      if (!remote) _forgotten[id] = DateTime.now();
      if (p.desktop && p.known.isNotEmpty) {
        recent
          ..removeWhere((r) => r.id == id)
          ..insert(0, p);
        if (recent.length > maxRecent) recent.removeLast();
        unawaited(_saveRecent());
      }
    }
  }

  // 每个列表按操作顺序写入，配对与撤销可独立保存。
  final _writes = <String, Future<bool>>{};
  Future<bool> _writeList(String key, List<String> records) {
    final previous = _writes[key];
    Future<bool> write() async {
      if (previous != null) await previous;
      try {
        return await _prefs.setStringList(key, records);
      } catch (_) {
        return false;
      }
    }
    return _writes[key] = write();
  }

  Future<bool> _saveRevoked() async {
    final snapshot = Map.of(_revoked);
    // 删除也需等写入成功，失败时保留已送达状态供重试。
    final saved = await _writeList(_revokedStore, [
      for (final r in snapshot.values)
        if (!r.localSaved || !r.delivered) jsonEncode(r.toJson()),
    ]);
    for (final r in snapshot.values) {
      if (_revoked[r.id] != r) continue;
      if (saved) {
        if (r.localSaved && r.delivered) _revoked.remove(r.id);
        pendingRevokeSave.remove(r.id);
      } else {
        pendingRevokeSave[r.id] = r;
      }
    }
    return saved;
  }

  Future<bool> _saveRecent() async {
    try {
      return await _prefs.setStringList(_recentStore, [
        for (final p in recent) jsonEncode(p.remembered),
      ]);
    } catch (_) {
      return false;
    }
  }

  void removeRecent(String id) {
    final count = recent.length;
    recent.removeWhere((p) => p.id == id);
    if (recent.length == count) return;
    _saveRecent();
    changed();
  }

  /// Asks an unpaired computer again. Both sides still compare the numbers.
  /// A public address needs a new code from the host.
  bool pairAgain(LanPeer p) {
    if (_closed ||
        !ready ||
        !_foreground ||
        _blindExpiry != null ||
        pairing != null ||
        connecting.isNotEmpty) {
      return false;
    }
    return addAddresses(p.known, expected: p);
  }

  bool retryAddress() {
    final failure = addressFailure;
    return failure != null &&
        addAddresses(
          failure.addresses,
          expected: _expected,
          invite: _invite,
        );
  }

  void rename(String id, String name) {
    paired[id]?.alias = name;
    unawaited(_save());
    changed();
  }

  bool _requireApproval = false;
  set requireApproval(bool value) {
    if (_requireApproval == value) return;
    _requireApproval = value;
    for (final peer in paired.values) {
      _authorizePair(peer);
    }
  }

  // A binding is issued by the local helper for a saved or newly confirmed
  // pair. A discovery result alone must never grant access.
  void _authorizePair(LanPeer peer) {
    if (peer.token == null || paired[peer.id] != peer) return;
    _bridge?.send({'kind': 'auto', 'id': peer.id, 'allow': !_requireApproval});
  }

  Future<void> _savePairAndEnroll(LanPeer peer) async {
    if (await _save() && !_closed && paired[peer.id] == peer && ready && _localPin != null) {
      if (Platform.isMacOS && !pairingServiceEnabled && !serviceSupported) {
        serviceSupported = await _identity.serviceSupported().timeout(
          const Duration(seconds: 2),
          onTimeout: () => false,
        );
        if (_closed || paired[peer.id] != peer || !ready || _localPin == null) {
          return;
        }
      }
      // Keep the running helper and any active session until the next launch.
      await _enroll(automatic: true);
    }
  }

  Future<bool> _save() async {
    final snapshot = Map.of(paired);
    try {
      final ok = await _writeList(_store, [
        for (final p in snapshot.values) jsonEncode(p.saved),
        // 保留旧版冲突的两份记录，等待用户明确选择。
        for (final p in conflictedPairs.values) jsonEncode(p.saved),
      ]);
      if (ok) {
        var pruned = false;
        for (final p in snapshot.values) {
          if (paired[p.id] == p && _revoked.remove(p.id) != null) {
            pendingRevokeSave.remove(p.id);
            pruned = true;
          }
        }
        if (pruned) await _saveRevoked();
      }
      if (!ok && !_closed) {
        failed = true;
        changed();
      }
      return ok;
    } catch (_) {
      if (!_closed) {
        failed = true;
        changed();
      }
      return false;
    }
  }

  /// Opening the pairing address lets a recently refused device ask again.
  void showCode(bool value) {
    _codeOpen = value;
    _ticketRenewal?.cancel();
    if (value) {
      // The helper drops a ticket after five minutes.
      _ticketRenewal = Timer(
        const Duration(minutes: 4),
        () => showCode(true),
      );
    }
    _bridge?.send({'kind': 'show-code', 'allow': value});
  }

  void setAllowPublic(bool value) {
    if (!ready) return;
    allowPublic = value;
    if (!value) _ticket = null;
    _bridge?.send({'kind': 'public', 'allow': value});
    _prefs.setBool(_publicStore, value).ignore();
    changed();
  }

  void setVisible(bool value) {
    if (!ready) return;
    if (!value) _cancelBlindInvite();
    visible = value;
    _bridge?.send({'kind': 'visible', 'visible': value});
    _prefs.setBool(_share, value).ignore();
    changed();
    unawaited(_discover());
  }

  Future<void> _stopDiscovery() async {
    _epoch++;
    _searchFeedback?.cancel();
    final prev = _search, ad = _ad;
    _search = null;
    _ad = null;
    if (prev != null) await nsd.stopDiscovery(prev).catchError((Object _) {});
    if (ad != null) await nsd.unregister(ad).catchError((Object _) {});
  }

  Future<void> _discover() async {
    final stop = _stopDiscovery();
    final epoch = _epoch;
    bool current() => !_closed && _foreground && ready && _epoch == epoch;
    if (!current()) return stop;
    discoverFailed = false;
    // Allow a retry if the platform never acknowledges a discovery request.
    _searchFeedback = Timer(const Duration(seconds: 9), changed);
    changed();
    await stop;
    if (!current()) return;
    _probe();
    if (port > 0) {
      try {
        final ips = await NetworkInterface.list(type: InternetAddressType.IPv4);
        if (!current()) return;
        final adapters = [
          for (final i in ips)
            for (final a in i.addresses) (i.name, a.address),
        ];
        _addresses
          ..clear()
          ..addAll([for (final ip in lanAddressOrder(adapters)) '$ip:$port']);
        _public
          ..clear()
          ..addAll([
            for (final ip in lanPublicAddresses(adapters)) '$ip:$port',
          ]);
        changed();
        if (visible || paired.isNotEmpty) {
          final reg = await nsd.register(
            nsd.Service(name: 'OpenRemote-$port', type: _type, port: port),
          );
          if (!current()) {
            await nsd.unregister(reg);
            return;
          }
          _ad = reg;
        }
      } catch (_) {
        if (!current()) return;
        discoverFailed = true;
      }
    }
    if (!current()) return;
    try {
      final d = await nsd.startDiscovery(
        _type,
        ipLookupType: nsd.IpLookupType.v4,
      );
      if (!current()) {
        await nsd.stopDiscovery(d);
        return;
      }
      _search = d;
      d.addListener(_probe);
      _probe();
    } catch (_) {
      if (!current()) return;
      discoverFailed = true;
    }
    if (!current()) return;
    // Discovery keeps listening. Only show progress for the initial replies,
    // never for background probes or subsequent service updates.
    if (searching) {
      _searchFeedback?.cancel();
      if (!discoverFailed) {
        _searchFeedback = Timer(const Duration(seconds: 1), changed);
      }
    }
    changed();
  }

  void refresh({bool blind = true, bool fromPairingPage = false}) {
    if (_closed || !_foreground) return;
    if (blind && ready && blindEnabled) {
      _bridge?.send(const {'kind': 'blind-refresh'});
    }
    if (searching) return;
    if (active) {
      unawaited(_discover());
    } else {
      // Only the pairing page explains that searching again may open the
      // Keychain. A device-list refresh must respect a canceled authorization.
      final needsKeychain = Platform.isMacOS && identityUnavailable && !pairingServiceEnabled;
      if (needsKeychain && !fromPairingPage) return;
      unawaited(_launch(interactive: needsKeychain));
    }
  }

  /// Accepts a typed address or a pasted pairing link.
  bool addAddress(String raw) {
    final uri = Uri.tryParse(raw.trim());
    if (uri == null || uri.scheme != 'openremote') return addAddresses([raw]);
    if (uri.host == 'blind' || uri.host == 'share') return pairBlind(raw);
    final invite = LanInvite.parse(uri);
    return invite != null && addInvite(invite);
  }

  bool addInvite(LanInvite invite) =>
      addAddresses(invite.addresses, invite: invite);

  static bool _isPublic(String address) =>
      isPublicPairingAddress(address.split(':').first);

  // Without its code an unpaired public address is of no use.
  void _dropInvite() {
    _invite = null;
    _manual.removeWhere(_isPublic);
  }

  /// Try every address of one host at once. Only the network decides which of
  /// a computer's adapters this device can reach. The first answer wins.
  bool addAddresses(
    List<String> raw, {
    LanPeer? expected,
    LanInvite? invite,
  }) {
    final valid = <String>{};
    for (final text in raw.take(maxQrPairingAddresses)) {
      final parts = text.trim().split(':');
      if (parts.length != 2 ||
          !isQrPairingAddress(parts.first) &&
              !(invite?.open == true && isPublicPairingAddress(parts.first))) {
        continue;
      }
      final value = int.tryParse(parts.last) ?? 0;
      if (value <= 0 || value > 65535) continue;
      final address = '${parts.first}:$value';
      if (!_addresses.contains(address) && !_public.contains(address)) {
        valid.add(address);
      }
    }
    if (valid.isEmpty) return false;
    _dropInvite();
    _invite = invite?.open == true ? invite : null;
    while (_manual.isNotEmpty && _manual.length + valid.length > 16) {
      _manual.remove(_manual.first);
    }
    _manual.addAll(valid);
    _expected = expected;
    _requested = valid.toList();
    _unanswered = {...valid};
    _requestReason = null;
    _addressTimeout?.cancel();
    // The helper reports a failure sooner. This covers a lost reply.
    _addressTimeout = Timer(const Duration(seconds: 25), () {
      if (_closed) return;
      _failRequest(_requestReason ?? 'slow');
      changed();
    });
    addressFailure = null;
    changed();
    _probe();
    return true;
  }

  void _endRequest() {
    _requested = const [];
    _unanswered = const {};
    _addressTimeout?.cancel();
  }

  /// Reports whether every address failed, which ends the request.
  bool _addressFailed(String? address, String? reason) {
    if (!_unanswered.remove(address)) return false;
    // Report the reason that got closest to the host.
    const order = ['offline', 'refused', 'slow', 'changed', 'closed'];
    if (order.indexOf(reason ?? '') >= order.indexOf(_requestReason ?? '')) {
      _requestReason = reason;
    }
    if (_unanswered.isNotEmpty) return false;
    _failRequest(_requestReason);
    return true;
  }

  void _failRequest(String? reason) {
    addressFailure = (addresses: _requested, reason: reason);
    _manual.removeWhere(_isPublic);
    _endRequest();
    pairingFailed?.call(reason);
  }

  void cancelAddress() {
    _manual.removeAll(_requested);
    _dropInvite();
    _endRequest();
    changed();
  }

  void _probe() {
    if (!_foreground || _closed || !ready) return;
    final cutoff = DateTime.now().subtract(const Duration(seconds: 26));
    final expired = seen.values
        .where((p) => p.lastSeen == null || p.lastSeen!.isBefore(cutoff))
        .toList();
    for (final p in expired) {
      seen.remove(p.id);
      p.lastSeen = null;
    }
    if (expired.isNotEmpty) changed();
    // Only an address the user entered, or one of a paired device, may lead
    // outside the local network. Discovery results never do.
    final routed = {
      ..._manual,
      for (final p in paired.values)
        if (p.address case final address? when p.lanOnline) address else ...p.known,
    }..removeAll(_addresses)..removeAll(_public);
    final targets = {
      ...routed,
      for (final svc in _search?.services ?? const <nsd.Service>[])
        if (svc.port != null)
          for (final a in svc.addresses ?? const <InternetAddress>[])
            if (isQrPairingAddress(a.address)) '${a.address}:${svc.port}',
    }..removeAll(_addresses);
    for (final address in targets.take(48)) {
      _bridge?.send({
        'kind': 'probe',
        'address': address,
        'routed': routed.contains(address),
        if (_invite case final invite? when _requested.contains(address)) ...{
          'ticket': invite.ticket,
          'device': {'pin': invite.pin},
        },
      });
    }
  }

  @visibleForTesting
  void receive(LanJson event) => _receive(event);

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (!FilesProcess.mobile) return;
    if (state == AppLifecycleState.paused) {
      _foreground = false;
      unawaited(_stopDiscovery());
    }
    if (state == AppLifecycleState.resumed) {
      _foreground = true;
      _bridge?.send(const {'kind': 'resume'});
      refresh(blind: false);
    }
  }

  void dispose() {
    _closed = true;
    _resetBlind();
    _addressTimeout?.cancel();
    _ticketRenewal?.cancel();
    _cancelPending();
    _poll?.cancel();
    _retry?.cancel();
    _path?.cancel().ignore();
    _dns?.cancel().ignore();
    WidgetsBinding.instance.removeObserver(this);
    unawaited(_stopDiscovery());
    _bridge?.stop();
    _bridge = null;
  }
}

class UnpairResult {
  const UnpairResult({
    required this.localSaved,
    required this.revokeSaved,
    this.conflictPreserved = false,
  });
  final bool localSaved;
  final bool revokeSaved;
  final bool conflictPreserved;
  bool get ok => localSaved && revokeSaved;
}

class _RevokedPeer {
  _RevokedPeer({
    required this.id,
    required this.pin,
    required this.platform,
    required this.room,
    required this.at,
    this.seq,
    this.localSaved = true,
    this.delivered = false,
  });

  final String id, pin, platform, room;
  final DateTime at;
  final int? seq;
  final bool localSaved;
  final bool delivered;

  _RevokedPeer copyWith({
    String? room,
    int? seq,
    bool? localSaved,
    bool? delivered,
  }) => _RevokedPeer(
    id: id,
    pin: pin,
    platform: platform,
    room: room ?? this.room,
    at: at,
    seq: seq ?? this.seq,
    localSaved: localSaved ?? this.localSaved,
    delivered: delivered ?? this.delivered,
  );

  static final _idPattern = RegExp(r'^[a-f0-9]{32}$');
  static final _keyPattern = RegExp(r'^[a-f0-9]{64}$');

  LanJson toBridge() => {
    'id': id,
    'pin': pin,
    if (platform.isNotEmpty) 'platform': platform,
    if (room.isNotEmpty) 'blindRoom': room,
  };

  LanJson toJson() => {
    ...toBridge(),
    'at': at.millisecondsSinceEpoch,
    'seq': ?seq,
    if (!localSaved) 'localSaved': false,
    if (delivered) 'delivered': true,
  };

  static _RevokedPeer? restore(String raw) {
    try {
      final data = jsonDecode(raw) as LanJson;
      final id = data['id'];
      final pin = data['pin'];
      final platform = data['platform'] as String? ?? '';
      final room = data['blindRoom'] as String? ?? '';
      final at = data['at'];
      final seq = data['seq'] is int ? data['seq'] as int : null;
      final localSaved = data['localSaved'] is bool
          ? data['localSaved'] as bool
          : true;
      final delivered = data['delivered'] == true;
      if (id is! String ||
          !_idPattern.hasMatch(id) ||
          pin is! String ||
          !_keyPattern.hasMatch(pin) ||
          (room.isNotEmpty && !_keyPattern.hasMatch(room)) ||
          at is! int) {
        return null;
      }
      return _RevokedPeer(
        id: id,
        pin: pin,
        platform: platform,
        room: room,
        at: DateTime.fromMillisecondsSinceEpoch(at),
        seq: seq,
        localSaved: localSaved,
        delivered: delivered,
      );
    } catch (_) {
      return null;
    }
  }
}
