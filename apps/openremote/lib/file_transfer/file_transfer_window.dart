// SPDX-License-Identifier: GPL-3.0-only
// OpenRemote original portions only. Copyright (c) 2026 pepedd864.
// See LICENSE and NOTICE (GPLv3 section 7(b) attribution). No warranty.
// Third-party materials retain their own licenses. See THIRD_PARTY.md.

import 'dart:async';
import 'dart:convert';

import 'package:desktop_multi_window/desktop_multi_window.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';

import '../pages/session/remote_models.dart';
import 'file_transfer_page.dart';
import 'file_transfer_service.dart';
import 'files_process.dart';
import 'mobile_files_page.dart';
import 'transfer_locations.dart';

bool get desktopFilesSupported =>
    !kIsWeb &&
    (defaultTargetPlatform == TargetPlatform.macOS ||
        defaultTargetPlatform == TargetPlatform.windows ||
        defaultTargetPlatform == TargetPlatform.linux);

bool supportsFileTarget(RemoteTarget? target) =>
    (desktopFilesSupported || FilesProcess.mobile) &&
    target != null &&
    (!target.temporary || target.allowFiles) &&
    !const {'ios', 'android', 'web'}.contains(target.platform);

String? filesWindowId(String arguments) {
  if (arguments.isEmpty) return null;
  try {
    final decoded = jsonDecode(arguments);
    if (decoded is Map && decoded['type'] == 'files') {
      return decoded['device'] as String?;
    }
  } on FormatException {
    return null;
  }
  return null;
}

class _FileTab {
  _FileTab(RemoteTarget target, {required bool relayOnly, FileTransferService? service})
    : service =
          service ??
          FileTransferService(
            target,
            relayOnly: relayOnly,
            localStart: FilesProcess.mobile
                ? null
                : TransferLocations.ensureReceiveFolder,
          ) {
    if (service == null) unawaited(this.service.connect());
  }
  final FileTransferService service;
  Route<void>? route;
}

final _fileTabs = <String, _FileTab>{};
final _openingWindows = <String>{};

bool _sameCredentials(RemoteTarget a, RemoteTarget b) =>
    a.token == b.token &&
    a.currentServer == b.currentServer &&
    a.source == b.source &&
    a.target == b.target &&
    a.assistTarget == b.assistTarget &&
    a.temporary == b.temporary &&
    a.allowFiles == b.allowFiles;

String _targetKey(RemoteTarget target) => target.isLan
    ? 'lan/${target.temporary ? 'share:${target.target}:${target.token}' : target.target}'
    : '${target.currentServer}/${target.isAssist ? 'assist:${target.assistTarget}' : target.target}';

_FileTab _obtainTab(
  String key,
  RemoteTarget target, {
  required bool relayOnly,
  FileTransferService Function()? createService,
}) {
  final existing = _fileTabs[key];
  if (existing != null) {
    if (_sameCredentials(existing.service.target, target) &&
        existing.service.relayOnly == relayOnly) {
      return existing;
    }
    _fileTabs.remove(key);
    final route = existing.route;
    if (route?.isActive == true) route?.navigator?.removeRoute(route);
    existing.service.dispose();
  }
  final fresh = _FileTab(
    target,
    relayOnly: relayOnly,
    service: createService?.call(),
  );
  _fileTabs[key] = fresh;
  return fresh;
}

@visibleForTesting
bool filesWindowMatchesTarget(
  String arguments,
  String key,
  RemoteTarget target, {
  bool relayOnly = false,
}) {
  if (filesWindowId(arguments) != key) return false;
  try {
    final decoded = jsonDecode(arguments);
    if (decoded is! Map) return false;
    return decoded['token'] == target.token &&
        decoded['server'] == target.currentServer &&
        decoded['source'] == target.source &&
        (decoded['relayOnly'] == true) == relayOnly;
  } on FormatException {
    return false;
  }
}

@visibleForTesting
FileTransferService obtainFileTransferTabForTest(
  RemoteTarget target, {
  bool relayOnly = false,
  required FileTransferService Function() createService,
}) => _obtainTab(
  _targetKey(target),
  target,
  relayOnly: relayOnly,
  createService: createService,
).service;

@visibleForTesting
String fileTransferTargetKey(RemoteTarget target) => _targetKey(target);

Future<void> openFileTransfer(
  BuildContext context, {
  required RemoteTarget target,
  required String deviceName,
  required Map<String, Object?> appearance,
  bool relayOnly = false,
}) async {
  if (!supportsFileTarget(target)) return;
  final key = _targetKey(target);
  if (FilesProcess.mobile) {
    final navigator = Navigator.of(context);
    final tab = _obtainTab(key, target, relayOnly: relayOnly);
    if (tab.route?.isActive == true) return;
    final route = MaterialPageRoute<void>(
      builder: (_) =>
          MobileFilesPage(service: tab.service, deviceName: deviceName),
    );
    tab.route = route;
    try {
      await navigator.push(route);
    } finally {
      if (_fileTabs[key] == tab) {
        _fileTabs.remove(key);
        tab.service.dispose();
      }
    }
    return;
  }
  if (defaultTargetPlatform == TargetPlatform.macOS) {
    if (!_openingWindows.add(key)) return;
    try {
      for (final window in await WindowController.getAll()) {
        if (filesWindowId(window.arguments) == key) {
          if (filesWindowMatchesTarget(
            window.arguments,
            key,
            target,
            relayOnly: relayOnly,
          )) {
            await window.show();
            return;
          }
          window
              .invokeMethod<void>('close')
              .timeout(const Duration(seconds: 1))
              .ignore();
        }
      }
      await WindowController.create(
        WindowConfiguration(
          hiddenAtLaunch: true,
          arguments: jsonEncode({
            'type': 'files',
            'device': key,
            'name': deviceName,
            ...appearance,
            ...target.toArguments(),
            if (relayOnly) 'relayOnly': true,
          }),
        ),
      );
      return;
    } on PlatformException {
      // The main engine can also host the page when window creation fails.
    } on MissingPluginException {
      // Same fallback for runners without multi-window support.
    } finally {
      _openingWindows.remove(key);
    }
  }
  if (!context.mounted) return;
  final navigator = Navigator.of(context, rootNavigator: true);
  final tab = _obtainTab(key, target, relayOnly: relayOnly);
  if (tab.route?.isActive == true) return;
  late final MaterialPageRoute<void> route;
  route = MaterialPageRoute<void>(
    builder: (_) => FileTransferPage(
      service: tab.service,
      deviceName: deviceName,
      onBack: () => navigator.pop(),
      onClose: () {
        if (route.isActive) navigator.removeRoute(route);
        if (_fileTabs.remove(key) == tab) tab.service.dispose();
      },
    ),
  );
  tab.route = route;
  await navigator.push(route);
  if (tab.route == route) tab.route = null;
}

Future<void> closeFileTransferWindows({bool keepLocal = false}) async {
  if (defaultTargetPlatform != TargetPlatform.macOS || kIsWeb) return;
  try {
    for (final window in await WindowController.getAll()) {
      if (filesWindowId(window.arguments) == null) continue;
      if (keepLocal &&
          (jsonDecode(window.arguments)['token'] as String? ?? '').startsWith(
            'lan:',
          )) {
        continue;
      }
      window
          .invokeMethod<void>('close')
          .timeout(const Duration(seconds: 1))
          .ignore();
    }
  } on MissingPluginException {
    return;
  } on PlatformException {
    return;
  }
}

void closeFileTransferTabs({bool keepLocal = false}) {
  for (final entry in _fileTabs.entries.toList()) {
    final tab = entry.value;
    if (keepLocal && tab.service.target.isLan) continue;
    _fileTabs.remove(entry.key);
    final route = tab.route;
    if (route?.isActive == true) route?.navigator?.removeRoute(route);
    tab.service.dispose();
  }
}
