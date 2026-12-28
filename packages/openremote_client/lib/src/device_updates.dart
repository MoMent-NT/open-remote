// SPDX-License-Identifier: GPL-3.0-only
// OpenRemote original portions only. Copyright (c) 2026 pepedd864.
// See LICENSE and NOTICE (GPLv3 section 7(b) attribution). No warranty.
// Third-party materials retain their own licenses. See THIRD_PARTY.md.

part of '../openremote_client.dart';

const controlProtocolVersion = 1;
final _softwareVersion = RegExp(
  r'^(?:MF)?(0|[1-9]\d{0,8})\.(0|[1-9]\d{0,8})\.(0|[1-9]\d{0,8})(?:-[0-9A-Za-z]+(?:\.[0-9A-Za-z]+)*)?$',
);
final _digitsOnly = RegExp(r'^[0-9]+$');

bool _isValidSoftwareVersion(String? value) =>
    value != null && value.length <= 32 && _softwareVersion.hasMatch(value);

({bool mf, int major, int minor, int patch, String prerelease})?
_parseSoftwareVersion(String? raw) {
  if (!_isValidSoftwareVersion(raw)) return null;
  final text = raw!;
  final mf = text.startsWith('MF');
  final stripped = mf ? text.substring(2) : text;
  final dash = stripped.indexOf('-');
  final core = dash == -1 ? stripped : stripped.substring(0, dash);
  final prerelease = dash == -1 ? '' : stripped.substring(dash + 1);
  final parts = core.split('.');
  if (parts.length != 3) return null;
  return (
    mf: mf,
    major: int.parse(parts[0]),
    minor: int.parse(parts[1]),
    patch: int.parse(parts[2]),
    prerelease: prerelease,
  );
}

int _comparePrerelease(String a, String b) {
  if (a == b) return 0;
  if (a.isEmpty) return 1;
  if (b.isEmpty) return -1;
  final ap = a.split('.');
  final bp = b.split('.');
  final limit = ap.length < bp.length ? ap.length : bp.length;
  for (var i = 0; i < limit; i++) {
    final left = ap[i];
    final right = bp[i];
    if (left == right) continue;
    final leftNum = _digitsOnly.hasMatch(left);
    final rightNum = _digitsOnly.hasMatch(right);
    if (leftNum && rightNum) {
      if (left.length != right.length) return left.length.compareTo(right.length);
      return left.compareTo(right);
    }
    if (leftNum) return -1;
    if (rightNum) return 1;
    return left.compareTo(right);
  }
  return ap.length.compareTo(bp.length);
}

bool appVersionBelow(String? current, String? minimum) {
  final left = _parseSoftwareVersion(current);
  final right = _parseSoftwareVersion(minimum);
  if (left == null || right == null || left.mf != right.mf) {
    return false;
  }
  if (left.major != right.major) return left.major < right.major;
  if (left.minor != right.minor) return left.minor < right.minor;
  if (left.patch != right.patch) return left.patch < right.patch;
  return _comparePrerelease(left.prerelease, right.prerelease) < 0;
}

class DeviceSoftware {
  const DeviceSoftware({
    this.version,
    this.build,
    this.protocol = 0,
    this.canUpdate = false,
    this.autoUpdate = false,
    this.updateFailed = false,
  });

  final String? version, build;
  final int protocol;
  final bool canUpdate, autoUpdate, updateFailed;

  static DeviceSoftware? fromJson(Map value) {
    final version = value['appVersion'];
    if (version is! String || !_isValidSoftwareVersion(version)) return null;
    final build = value['appBuild'];
    return DeviceSoftware(
      version: version,
      build: build is String && build.length <= 32 ? build : null,
      protocol: value['protocol'] is int ? value['protocol'] as int : 0,
      canUpdate: value['canUpdate'] == true,
      autoUpdate: value['autoUpdate'] == true,
    );
  }

  Map<String, Object> toJson() => {
    'appVersion': ?version,
    'appBuild': ?build,
    'protocol': protocol,
    if (canUpdate) 'canUpdate': true,
    if (autoUpdate) 'autoUpdate': true,
    if (updateFailed) 'updateFailed': true,
  };
}

class ServerCompatibility {
  const ServerCompatibility(
    this.version,
    this.protocol,
    this.minimumController,
    this.minimumHost,
    this.forceHostUpdate,
  );

  final String? version, minimumController, minimumHost;
  final int protocol;
  final bool forceHostUpdate;

  static ServerCompatibility? fromJson(Object? json) {
    if (json is! Map || json['protocol'] is! int) return null;
    String? field(String key) {
      final value = json[key];
      return value is String && value.isNotEmpty && value.length <= 32
          ? value
          : null;
    }

    return ServerCompatibility(
      field('serverVersion'),
      json['protocol'] as int,
      field('minimumController'),
      field('minimumHost'),
      json['forceHostUpdate'] == true,
    );
  }
}

class DeviceUpdateJob {
  const DeviceUpdateJob(
    this.id,
    this.phase, {
    this.minimum,
    this.version,
    this.error,
    this.progress,
    this.restartAt,
    this.requester,
    this.forced = false,
  });

  final String id, phase;
  final String? minimum, version, error, requester;
  final int? progress, restartAt;
  final bool forced;

  bool get active =>
      const {'requested', 'downloading', 'restarting'}.contains(phase);

  static DeviceUpdateJob? fromJson(Object? json) {
    if (json is! Map ||
        json['id'] is! String ||
        !_idPattern.hasMatch(json['id'] as String) ||
        !const {
          'requested',
          'downloading',
          'restarting',
          'complete',
          'failed',
        }.contains(json['phase'])) {
      return null;
    }
    String? field(String key) =>
        json[key] is String ? json[key] as String : null;
    final requester = json['requester'];
    return DeviceUpdateJob(
      json['id'] as String,
      json['phase'] as String,
      minimum: field('minimum'),
      version: field('version'),
      error: field('error'),
      requester: requester is Map && requester['name'] is String
          ? requester['name'] as String
          : null,
      progress: json['progress'] is int
          ? (json['progress'] as int).clamp(0, 100).toInt()
          : null,
      restartAt: json['restartAt'] is int ? json['restartAt'] as int : null,
      forced: json['forced'] == true,
    );
  }
}

class DeviceUpdateStatus {
  const DeviceUpdateStatus(
    this.policy,
    this.version,
    this.build,
    this.protocol,
    this.canUpdate,
    this.automatic,
    this.job,
  );

  final ServerCompatibility policy;
  final String? version, build;
  final int protocol;
  final bool canUpdate, automatic;
  final DeviceUpdateJob? job;
}

extension DeviceUpdates on OpenRemoteClient {
  Future<ServerCompatibility?> compatibility() async {
    final generation = _generation;
    try {
      final (_, body) = await _send('GET', '/api/compatibility');
      if (generation != _generation) return null;
      return ServerCompatibility.fromJson(OpenRemoteClient._decode(body));
    } on ORClientFailure catch (error) {
      if (error.code == 'http_404') return null;
      rethrow;
    }
  }

  Future<DeviceUpdateStatus?> deviceUpdateStatus(
    String id, {
    String? sessionToken,
  }) async {
    if (!_idPattern.hasMatch(id)) return null;
    final generation = _generation;
    try {
      final (_, body) = await _send(
        'GET',
        '/api/account/devices/$id/update',
        token: sessionToken ?? _requireToken(),
      );
      if (generation != _generation) return null;
      final json = OpenRemoteClient._decode(body);
      if (json is! Map) return null;
      final policy = ServerCompatibility.fromJson(json['policy']);
      if (policy == null) return null;
      String? field(String key) =>
          json[key] is String ? json[key] as String : null;
      return DeviceUpdateStatus(
        policy,
        field('version'),
        field('build'),
        json['protocol'] is int ? json['protocol'] as int : 0,
        json['online'] == true && json['canUpdate'] == true,
        json['automatic'] == true,
        DeviceUpdateJob.fromJson(json['job']),
      );
    } on ORClientFailure catch (error) {
      if (error.code == 'http_404') return null;
      rethrow;
    }
  }

  Future<DeviceUpdateJob> requestDeviceUpdate(
    String id, {
    String? sessionToken,
  }) async {
    if (!_idPattern.hasMatch(id)) {
      throw const ORClientFailure(ORClientFailure.invalidResponse);
    }
    final generation = _generation;
    final (_, body) = await _send(
      'POST',
      '/api/account/devices/$id/update',
      token: sessionToken ?? _requireToken(),
    );
    if (generation != _generation) {
      throw const ORClientFailure(ORClientFailure.superseded);
    }
    return DeviceUpdateJob.fromJson(OpenRemoteClient._decode(body)) ??
        (throw const ORClientFailure(ORClientFailure.invalidResponse));
  }

  Future<void> reportDeviceUpdate(
    String id,
    String phase, {
    int? progress,
    String? version,
    String? error,
  }) async {
    await _send(
      'PUT',
      '/api/account/device-update',
      token: _requireToken(),
      json: <String, Object>{
        'id': id,
        'phase': phase,
        'progress': ?progress,
        'version': ?version,
        'error': ?error,
      },
    );
  }
}
