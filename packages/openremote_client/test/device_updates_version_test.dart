// SPDX-License-Identifier: GPL-3.0-only
// OpenRemote original portions only. Copyright (c) 2026 pepedd864.
// See LICENSE and NOTICE (GPLv3 section 7(b) attribution). No warranty.
// Third-party materials retain their own licenses. See THIRD_PARTY.md.

import 'package:openremote_client/openremote_client.dart';
import 'package:test/test.dart';

void main() {
  test('DeviceSoftware.fromJson accepts MF channel versions and rejects invalid ones', () {
    final mf = DeviceSoftware.fromJson({
      'appVersion': 'MF0.1.0-B',
      'appBuild': '126',
      'protocol': controlProtocolVersion,
      'canUpdate': false,
    });
    expect(mf, isNotNull);
    expect(mf!.version, 'MF0.1.0-B');
    expect(mf.build, '126');
    expect(mf.canUpdate, isFalse);

    final upstream = DeviceSoftware.fromJson({
      'appVersion': '0.5.0',
      'protocol': controlProtocolVersion,
      'canUpdate': true,
    });
    expect(upstream, isNotNull);
    expect(upstream!.version, '0.5.0');
    expect(upstream.canUpdate, isTrue);

    expect(DeviceSoftware.fromJson({'appVersion': 'MF'}), isNull);
    expect(DeviceSoftware.fromJson({'appVersion': '01.2.3'}), isNull);
    expect(DeviceSoftware.fromJson({'appVersion': 'MF0.1.0-${'a' * 30}'}), isNull);
  });

  test('appVersionBelow compares MF prereleases and isolates channels', () {
    expect(appVersionBelow('MF0.1.0-B', 'MF0.1.1-B'), isTrue);
    expect(appVersionBelow('MF0.1.0-B', 'MF0.1.0-C'), isTrue);
    expect(appVersionBelow('MF0.1.0-B', 'MF0.1.0'), isTrue);
    expect(appVersionBelow('MF0.1.0-B', 'MF0.1.0-B'), isFalse);
    expect(appVersionBelow('MF0.1.0-2', 'MF0.1.0-10'), isTrue);
    expect(appVersionBelow('MF0.1.0-B', '0.5.0'), isFalse);
    expect(appVersionBelow('0.1.0', 'MF0.5.0-B'), isFalse);
  });
}
