// SPDX-License-Identifier: GPL-3.0-only
// OpenRemote original portions only. Copyright (c) 2026 pepedd864.
// See LICENSE and NOTICE (GPLv3 section 7(b) attribution). No warranty.
// Third-party materials retain their own licenses. See THIRD_PARTY.md.

import 'package:package_info_plus/package_info_plus.dart';

// `-B` denotes a Beta release on the regular `MF` channel (not a `.preview.` build).
const appVersion = 'MF0.1.2-B';
const appBuildNumber = '130';

/// Returns true for fork `MF*` builds distributed via manual GitHub Release
/// downloads rather than in-place remote self-updates.
bool isManualDownloadChannelVersion(String version) =>
    version.trim().toUpperCase().startsWith('MF');

/// Reads platform package info and normalizes version/build to [appVersion]
/// and [appBuildNumber] so both Android and prebuilt Windows runners display
/// and report the same release version.
Future<PackageInfo> readAppPackageInfo() async {
  final info = await PackageInfo.fromPlatform();
  if (info.version == appVersion && info.buildNumber == appBuildNumber) {
    return info;
  }
  return PackageInfo(
    appName: info.appName,
    packageName: info.packageName,
    version: appVersion,
    buildNumber: appBuildNumber,
    buildSignature: info.buildSignature,
    installerStore: info.installerStore,
  );
}
