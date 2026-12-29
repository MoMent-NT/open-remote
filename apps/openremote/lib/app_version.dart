// SPDX-License-Identifier: GPL-3.0-only
// OpenRemote original portions only. Copyright (c) 2026 pepedd864.
// See LICENSE and NOTICE (GPLv3 section 7(b) attribution). No warranty.
// Third-party materials retain their own licenses. See THIRD_PARTY.md.

import 'package:package_info_plus/package_info_plus.dart';

// `-B` denotes a Beta release on the regular `MF` channel (not a `.preview.` build).
const appVersion = 'MF0.1.3-B';
const appBuildNumber = '131';

/// Verbatim marker embedded in `data/app.so` so the Windows in-app updater can
/// verify the exact `MF*` bundle version even when reusing a prebuilt runner.
const appVersionMarker = 'OPENREMOTE_RELEASE_VERSION=$appVersion;';

@pragma('vm:entry-point')
@pragma('vm:never-inline')
String _keepVersionMarker(String marker) => marker;

String _readEmbeddedAppVersion() {
  final marker = _keepVersionMarker(appVersionMarker);
  final eq = marker.indexOf('=');
  if (eq >= 0 && marker.endsWith(';')) {
    return marker.substring(eq + 1, marker.length - 1);
  }
  return appVersion;
}

/// Returns true for channels distributed via manual downloads rather than
/// in-place remote self-updates. `MF*` builds now support in-app and remote
/// updates on Windows and Android.
bool isManualDownloadChannelVersion(String version) => false;

/// Reads platform package info and normalizes version/build to [appVersion]
/// and [appBuildNumber] so both Android and prebuilt Windows runners display
/// and report the same release version.
Future<PackageInfo> readAppPackageInfo() async {
  final info = await PackageInfo.fromPlatform();
  final normalizedVersion = _readEmbeddedAppVersion();
  if (info.version == normalizedVersion && info.buildNumber == appBuildNumber) {
    return info;
  }
  return PackageInfo(
    appName: info.appName,
    packageName: info.packageName,
    version: normalizedVersion,
    buildNumber: appBuildNumber,
    buildSignature: info.buildSignature,
    installerStore: info.installerStore,
  );
}
