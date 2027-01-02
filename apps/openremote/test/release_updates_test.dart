// SPDX-License-Identifier: GPL-3.0-only
// OpenRemote original portions only. Copyright (c) 2026 pepedd864.
// See LICENSE and NOTICE (GPLv3 section 7(b) attribution). No warranty.
// Third-party materials retain their own licenses. See THIRD_PARTY.md.

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:cryptography/dart.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:openremote_app/release_installer.dart';
import 'package:openremote_app/release_updates.dart';
import 'package:package_info_plus/package_info_plus.dart';
import 'package:pub_semver/pub_semver.dart';

import 'unsigned_feed.dart';

Map<String, Object> release(
  String tag, {
  bool preview = false,
  bool draft = false,
  String? asset = 'open-remote-macos-arm64.zip',
  String body = '更新记录',
}) => {
  'tag_name': tag,
  'prerelease': preview,
  'draft': draft,
  'body': body,
  'assets': [
    if (asset != null) {'name': asset},
  ],
};

ReleaseUpdates updater(
  http.Client client, {
  bool previews = false,
  TargetPlatform platform = TargetPlatform.macOS,
  ReleaseInstaller? installer,
  String installedVersion = '0.1.1',
  Future<void> Function(Duration)? retryDelay,
  Future<bool> Function(Uri)? openExternalUrl,
}) => ReleaseUpdates(
  client: UnsignedFeed(client),
  installedBuild: () async => PackageInfo(
    appName: 'OpenRemote',
    packageName: 'org.openremote.app',
    version: installedVersion,
    buildNumber: '2',
  ),
  platform: platform,
  installer: installer,
  retryDelay: retryDelay ?? (_) async {},
  openExternalUrl: openExternalUrl,
  includePreviews: previews,
);

class _TestInstaller extends ReleaseInstaller {
  _TestInstaller(
    super.platform,
    this.root, {
    this.expectedPayload = 'new package',
    this.expectedVersion = '0.1.2',
  });

  final Directory root;
  String expectedPayload;
  String expectedVersion;
  int preparations = 0;
  int restarts = 0;
  int androidPrompts = 0;
  final List<Directory> stagedDirs = [];
  final List<String> stagedVersions = [];
  final List<String> androidVersions = [];

  Directory get cacheDir => Directory('${root.path}/openremote-update-cache');

  @override
  Future<Directory> downloadDirectory() async {
    await cacheDir.create(recursive: true);
    return cacheDir;
  }

  @override
  Future<Directory?> existingDownloadDirectory() async =>
      await cacheDir.exists() ? cacheDir : null;

  @override
  Future<Directory> stage(File archive, String checksum, String version) async {
    preparations++;
    expect(await archive.readAsString(), expectedPayload);
    expect(version, expectedVersion);
    stagedVersions.add(version);
    final dir = await root.createTemp('stage-');
    stagedDirs.add(dir);
    return dir;
  }

  @override
  Future<void> restart(
    Directory stage,
    Directory download,
    Future<void> Function() prepareToQuit,
  ) async {
    restarts++;
    await prepareToQuit();
  }

  @override
  Future<bool> requestAndroidInstall(File archive, String version) async {
    expect(await archive.readAsString(), expectedPayload);
    expect(version, expectedVersion);
    androidVersions.add(version);
    return ++androidPrompts == 1;
  }
}

http.StreamedResponse _streamedBytes(
  List<int> bytes,
  int statusCode, {
  Map<String, String> headers = const {},
  int? contentLength,
}) => http.StreamedResponse(
  Stream.value(bytes),
  statusCode,
  contentLength: contentLength ?? bytes.length,
  headers: headers,
);

http.StreamedResponse _failingStream(
  List<int> firstChunk,
  int statusCode, {
  required int contentLength,
  Map<String, String> headers = const {},
  Object? error,
}) {
  final controller = StreamController<List<int>>();
  scheduleMicrotask(() {
    if (firstChunk.isNotEmpty) controller.add(firstChunk);
    if (error != null) {
      controller.addError(error);
    }
    unawaited(controller.close());
  });
  return http.StreamedResponse(
    controller.stream,
    statusCode,
    contentLength: contentLength,
    headers: headers,
  );
}

void main() {
  testWidgets('checks every two hours and sooner after failures', (tester) async {
    var requests = 0;
    var online = true;
    final updates = updater(
      MockClient((request) async {
        if (request.url.host == 'raw.githubusercontent.com') requests++;
        return online
            ? http.Response.bytes(utf8.encode(jsonEncode([release('v0.1.2')])), 200)
            : http.Response('', 503);
      }),
      platform: TargetPlatform.iOS,
    );
    Future<void> expectNextCheckAfter(Duration delay) async {
      final before = requests;
      await tester.pump(delay - const Duration(seconds: 1));
      expect(requests, before);
      await tester.pump(const Duration(seconds: 1));
      await tester.pump();
      expect(requests, before + 1);
    }

    updates
      ..start()
      ..start();
    await tester.pump();
    expect(requests, 1);
    online = false;
    await expectNextCheckAfter(const Duration(hours: 2));
    for (final minutes in const [5, 15, 30, 60, 120]) {
      await expectNextCheckAfter(Duration(minutes: minutes));
    }
    online = true;
    await expectNextCheckAfter(const Duration(hours: 2));
    await expectNextCheckAfter(const Duration(hours: 2));
    updates.dispose();
  });

  ReleaseUpdates fromFeed(Object feed, {String installed = '0.1.1'}) {
    final updates = updater(
      MockClient(
        (_) async => http.Response.bytes(utf8.encode(jsonEncode(feed)), 200),
      ),
      installedVersion: installed,
    );
    addTearDown(updates.dispose);
    return updates;
  }

  test(
    'only the newest compatible non-yanked release sets the minimum',
    () async {
      final feed = [
        {...release('v0.1.10'), 'min_version': 'v0.1.2'},
        {...release('v0.1.3'), 'min_version': '0.1.3'},
        {...release('v0.2.0'), 'yanked': true, 'min_version': '0.2.0'},
        {...release('v0.3.0', preview: true), 'min_version': '0.3.0'},
        {...release('v0.4.0', asset: null), 'min_version': '0.4.0'},
      ];
      final old = fromFeed(feed);
      await old.check();
      expect(old.release?.tag, 'v0.1.10');
      expect(old.updateRequired, isTrue);
      old.dismissYankNotice();
      expect(old.showUpdateNotice, isTrue);
      final supported = fromFeed(feed, installed: '0.1.2');
      await supported.check();
      expect(supported.showUpdateNotice, isFalse);
    },
  );

  test('a custom source must use HTTPS or loopback', () async {
    for (final (source, host) in [
      ('https://updates.example.com/app', 'updates.example.com'),
      ('http://127.0.0.1:18080', '127.0.0.1'),
      ('http://updates.example.com', null),
      ('http://192.168.1.5:8080', null),
      ('http://localhost.example.com', null),
      ('updates.example.com', null),
    ]) {
      final hosts = <String>[];
      final updates = ReleaseUpdates(
        platform: TargetPlatform.windows,
        updateBaseUrl: source,
        installedBuild: () async => PackageInfo(
          appName: 'OpenRemote',
          packageName: 'openremote_app',
          version: '0.1.9',
          buildNumber: '106',
        ),
        client: MockClient((request) async {
          hosts.add(request.url.host);
          return http.Response('[]', 200);
        }),
      );
      await updates.check();
      // A rejected source must not fall back to the official one either.
      expect(hosts, [?host], reason: source);
      expect(
        updates.status == UpdateStatus.unavailable,
        host == null,
        reason: source,
      );
      updates.dispose();
    }
  });

  test('withdrawn installed tag prompts even without its assets', () async {
    final updates = fromFeed([
      {...release('v0.1.1', asset: null), 'yanked': true},
      release('v0.1.2'),
      {...release('v0.1.3'), 'yanked': true},
      release('v0.1.3'),
    ]);
    await updates.check();
    expect(updates.release?.tag, 'v0.1.2');
    expect(updates.installedYanked, isTrue);
    expect(updates.showUpdateNotice, isTrue);
    updates.dismissYankNotice();
    expect(updates.showUpdateNotice, isFalse);
  });

  test(
    'no downgrade or false current status when replacement is withdrawn',
    () async {
      final updates = fromFeed({
        'min_version': '0.1.3',
        'yanked': ['0.1.1', 'v0.1.3'],
        'releases': [release('v0.1.0'), release('v0.1.2'), release('v0.1.3')],
      });
      await updates.check();
      expect(updates.status, UpdateStatus.unavailable);
      expect(updates.updateRequired, isTrue);
      expect(updates.installedYanked, isTrue);
      expect(updates.release, isNull);
    },
  );

  test(
    'missing or malformed optional fields retain normal update behavior',
    () async {
      for (final entry in [
        release('v0.1.2'),
        {...release('v0.1.2'), 'min_version': 'invalid', 'yanked': 'false'},
      ]) {
        final updates = fromFeed([entry]);
        await updates.check();
        expect(updates.status, UpdateStatus.available);
        expect(updates.showUpdateNotice, isFalse);
      }
    },
  );

  test('a new check invalidates a prepared withdrawn installer', () async {
    final root = await Directory.systemTemp.createTemp('release-update-test-');
    addTearDown(() => root.delete(recursive: true));
    final installer = _TestInstaller(TargetPlatform.macOS, root);
    final entry = release('v0.1.2');
    final updates = updater(
      MockClient((request) async {
        if (request.url.path.endsWith('update-feed.json')) {
          return http.Response.bytes(utf8.encode(jsonEncode([entry])), 200);
        }
        if (request.url.path.endsWith('SHA256SUMS.txt')) {
          final digest = sha256.convert(utf8.encode('new package'));
          return http.Response('$digest  open-remote-macos-arm64.zip\n', 200);
        }
        return http.Response('new package', 200);
      }),
      installer: installer,
    );
    addTearDown(updates.dispose);
    await updates.check();
    await updates.download();
    expect(updates.canInstall, isTrue);
    entry['yanked'] = true;
    await updates.check();
    await updates.install(() async {});
    expect(updates.canInstall, isFalse);
    expect(updates.release, isNull);
    expect(installer.restarts, 0);
  });

  test('chooses the newest compatible stable release by version', () async {
    final updates = updater(
      MockClient((request) async {
        expect(request.url.host, 'raw.githubusercontent.com');
        expect(
          request.url.path,
          '/MoMent-NT/open-remote/master/.github/update-feed.json',
        );
        final entries = [
          release('v0.1.2'),
          release('v0.1.10'),
          release('v0.2.0', preview: true),
          release('v0.3.0', draft: true),
          release('v0.4.0', asset: 'open-remote-windows-x64.zip'),
        ];
        return http.Response.bytes(utf8.encode(jsonEncode(entries)), 200);
      }),
    );
    addTearDown(updates.dispose);
    await updates.check();
    expect(updates.status, UpdateStatus.available);
    expect(updates.release?.tag, 'v0.1.10');
    expect(updates.release?.isPreview, isFalse);
    expect(updates.release?.notes, '更新记录');
  });

  test('preview builds see the prerelease channel', () async {
    final updates = updater(
      MockClient(
        (_) async => http.Response.bytes(
          utf8.encode(
            jsonEncode([release('v0.1.1'), release('v0.2.0', preview: true)]),
          ),
          200,
        ),
      ),
      previews: true,
    );
    addTearDown(updates.dispose);
    await updates.check();
    expect(updates.release?.tag, 'v0.2.0');
    expect(updates.release?.isPreview, isTrue);
  });

  test('coalesces simultaneous checks and reports lookup failures', () async {
    var requests = 0;
    final updates = updater(
      MockClient((request) async {
        if (request.url.host == 'raw.githubusercontent.com') requests++;
        return http.Response('', 503);
      }),
    );
    addTearDown(updates.dispose);
    await Future.wait([updates.check(), updates.check()]);
    expect(requests, 1);
    expect(updates.status, UpdateStatus.unavailable);
    expect(updates.release, isNull);
  });

  test(
    'iOS checks feed without iOS asset and opens GitHub instead of downloading',
    () async {
      var assetRequests = 0;
      Uri? openedUri;
      final updates = updater(
        MockClient((request) async {
          if (request.url.path.endsWith('update-feed.json')) {
            return http.Response.bytes(
              utf8.encode(
                jsonEncode([
                  release(
                    'v0.1.2',
                    asset: 'open-remote-android.apk',
                    body: 'iOS release notes',
                  ),
                  release(
                    'v0.2.0',
                    asset: null,
                    body: 'Latest tag without assets',
                  ),
                ]),
              ),
              200,
            );
          }
          assetRequests++;
          throw StateError('iOS must never download release assets');
        }),
        platform: TargetPlatform.iOS,
        openExternalUrl: (uri) async {
          openedUri = uri;
          return true;
        },
      );
      addTearDown(updates.dispose);

      expect(updates.supported, isTrue);
      expect(updates.isIOS, isTrue);
      expect(updates.canDownload, isFalse);
      expect(updates.supportsRemoteInstall, isFalse);

      await updates.check();
      expect(updates.status, UpdateStatus.externalAvailable);
      expect(updates.release?.tag, 'v0.2.0');
      expect(updates.release?.notes, 'Latest tag without assets');
      expect(
        updates.releasePageUri,
        Uri.https(
          'github.com',
          '/MoMent-NT/open-remote/releases/tag/v0.2.0',
        ),
      );

      await updates.download();
      expect(updates.transfer, UpdateTransfer.idle);
      expect(updates.downloadPercent, isNull);
      expect(assetRequests, 0);

      expect(await updates.openReleasePage(), isTrue);
      expect(
        openedUri,
        Uri.https(
          'github.com',
          '/MoMent-NT/open-remote/releases/tag/v0.2.0',
        ),
      );
    },
  );

  test('iOS reports current when no newer tag exists', () async {
    final updates = updater(
      MockClient((request) async {
        expect(request.url.path.endsWith('update-feed.json'), isTrue);
        return http.Response.bytes(
          utf8.encode(jsonEncode([release('v0.1.1', asset: null)])),
          200,
        );
      }),
      platform: TargetPlatform.iOS,
      installedVersion: '0.1.1',
    );
    addTearDown(updates.dispose);

    await updates.check();
    expect(updates.status, UpdateStatus.current);
    expect(updates.release, isNull);
    expect(updates.releasePageUri, isNull);
  });

  test('downloads from 0 through redirect, verifies checksum, and hands off on restart', () async {
    final root = await Directory.systemTemp.createTemp('release-update-test-');
    addTearDown(() => root.delete(recursive: true));
    final installer = _TestInstaller(TargetPlatform.macOS, root);
    const asset = 'open-remote-macos-arm64.zip';
    final checksum = sha256.convert(utf8.encode('new package'));
    final updates = updater(
      MockClient((request) async {
        if (request.url.path.endsWith('update-feed.json')) {
          return http.Response.bytes(
            utf8.encode(jsonEncode([release('v0.1.2')])),
            200,
          );
        }
        if (request.url.path.endsWith('SHA256SUMS.txt')) {
          return http.Response('$checksum  $asset\n', 200);
        }
        if (request.url.host == 'github.com') {
          expect(request.followRedirects, isFalse);
          expect(request.headers['Range'], isNull);
          return http.Response(
            '',
            302,
            headers: {
              'location': 'https://release-assets.githubusercontent.com/$asset',
            },
          );
        }
        expect(request.url.host, 'release-assets.githubusercontent.com');
        expect(request.headers['Range'], isNull);
        return http.Response('new package', 200, headers: {'etag': '"etag-0"'});
      }),
      installer: installer,
    );
    addTearDown(updates.dispose);
    await updates.check();
    await updates.download();
    expect(updates.transfer, UpdateTransfer.ready);
    expect(updates.downloadPercent, 100);
    expect(installer.preparations, 1);
    expect(
      await File('${installer.cacheDir.path}/$asset.part').exists(),
      isFalse,
    );
    expect(
      await File('${installer.cacheDir.path}/$asset.part.json').exists(),
      isFalse,
    );
    expect(await File('${installer.cacheDir.path}/$asset').exists(), isTrue);
    var quitting = false;
    await updates.install(() async => quitting = true);
    expect(installer.restarts, 1);
    expect(quitting, isTrue);
  });

  test('resumes with 206 after mid-stream disconnect, preserves Range across 302, never regresses progress', () async {
    final root = await Directory.systemTemp.createTemp('release-resume-206-');
    addTearDown(() => root.delete(recursive: true));
    const payload = '0123456789abcdefghij'; // 20 bytes
    const asset = 'open-remote-macos-arm64.zip';
    final bytes = utf8.encode(payload);
    final checksum = sha256.convert(bytes).toString();
    final installer = _TestInstaller(
      TargetPlatform.macOS,
      root,
      expectedPayload: payload,
    );
    final delays = <Duration>[];
    final seenRangesOnGithub = <String?>[];
    final seenRangesOnCdn = <String?>[];
    final seenIfRangeOnCdn = <String?>[];
    var cdnAttempt = 0;

    final updates = updater(
      MockClient.streaming((request, _) async {
        if (request.url.path.endsWith('update-feed.json')) {
          return _streamedBytes(
            utf8.encode(jsonEncode([release('v0.1.2')])),
            200,
          );
        }
        if (request.url.path.endsWith('SHA256SUMS.txt')) {
          return _streamedBytes(utf8.encode('$checksum  $asset\n'), 200);
        }
        if (request.url.host == 'github.com') {
          seenRangesOnGithub.add(request.headers['Range']);
          return http.StreamedResponse(
            const Stream.empty(),
            302,
            headers: {
              'location': 'https://objects.githubusercontent.com/$asset',
            },
          );
        }
        expect(request.url.host, 'objects.githubusercontent.com');
        seenRangesOnCdn.add(request.headers['Range']);
        seenIfRangeOnCdn.add(request.headers['If-Range']);
        cdnAttempt++;
        if (cdnAttempt == 1) {
          return _failingStream(
            bytes.sublist(0, 8),
            200,
            contentLength: bytes.length,
            headers: {
              'etag': '"v1-etag"',
              'last-modified': 'Sun, 13 Dec 2026 10:00:00 GMT',
            },
            error: const SocketException('connection dropped'),
          );
        }
        if (cdnAttempt == 2) {
          expect(request.headers['Range'], 'bytes=8-');
          expect(request.headers['If-Range'], '"v1-etag"');
          return _failingStream(
            bytes.sublist(8, 14),
            206,
            contentLength: bytes.length - 8,
            headers: {
              'content-range': 'bytes 8-${bytes.length - 1}/${bytes.length}',
              'etag': '"v1-etag"',
            },
            // Drop cleanly before completing expected length (premature EOF).
          );
        }
        expect(request.headers['Range'], 'bytes=14-');
        expect(request.headers['If-Range'], '"v1-etag"');
        return _streamedBytes(
          bytes.sublist(14),
          206,
          headers: {
            'content-range': 'bytes 14-${bytes.length - 1}/${bytes.length}',
            'etag': '"v1-etag"',
          },
        );
      }),
      installer: installer,
      retryDelay: (d) async => delays.add(d),
    );
    addTearDown(updates.dispose);

    final percents = <int>[];
    updates.addListener(() {
      final p = updates.downloadPercent;
      if (p != null && (percents.isEmpty || percents.last != p)) {
        percents.add(p);
      }
    });

    await updates.check();
    await updates.download();

    expect(updates.transfer, UpdateTransfer.ready);
    expect(updates.downloadPercent, 100);
    expect(installer.preparations, 1);
    expect(delays, [const Duration(seconds: 1), const Duration(seconds: 2)]);
    expect(seenRangesOnGithub, [null, 'bytes=8-', 'bytes=14-']);
    expect(seenRangesOnCdn, [null, 'bytes=8-', 'bytes=14-']);
    expect(seenIfRangeOnCdn, [null, '"v1-etag"', '"v1-etag"']);
    // Progress must start from received bytes and never decrease.
    expect(percents, isNotEmpty);
    for (var i = 1; i < percents.length; i++) {
      expect(percents[i], greaterThanOrEqualTo(percents[i - 1]));
    }
    expect(percents.last, 100);
  });

  test('retries up to 5 times with 1/2/4/8/16s backoff and preserves .part + metadata on failure', () async {
    final root = await Directory.systemTemp.createTemp('release-backoff-');
    addTearDown(() => root.delete(recursive: true));
    const payload = '0123456789abcdefghij';
    const asset = 'open-remote-macos-arm64.zip';
    final bytes = utf8.encode(payload);
    final checksum = sha256.convert(bytes).toString();
    final installer = _TestInstaller(
      TargetPlatform.macOS,
      root,
      expectedPayload: payload,
    );
    final delays = <Duration>[];
    var attempts = 0;

    final updates = updater(
      MockClient.streaming((request, _) async {
        if (request.url.path.endsWith('update-feed.json')) {
          return _streamedBytes(
            utf8.encode(jsonEncode([release('v0.1.2')])),
            200,
          );
        }
        if (request.url.path.endsWith('SHA256SUMS.txt')) {
          return _streamedBytes(utf8.encode('$checksum  $asset\n'), 200);
        }
        attempts++;
        if (attempts == 1) {
          return _failingStream(
            bytes.sublist(0, 6),
            200,
            contentLength: bytes.length,
            headers: {'last-modified': 'Sun, 13 Dec 2026 11:00:00 GMT'},
            error: const SocketException('network lost'),
          );
        }
        expect(request.headers['Range'], 'bytes=6-');
        expect(request.headers['If-Range'], 'Sun, 13 Dec 2026 11:00:00 GMT');
        throw const SocketException('still offline');
      }),
      installer: installer,
      retryDelay: (d) async => delays.add(d),
    );
    addTearDown(updates.dispose);

    await updates.check();
    await updates.download();

    expect(updates.transfer, UpdateTransfer.failed);
    expect(updates.transferError, 'update_download_failed');
    expect(attempts, 6); // 1 initial + 5 retries
    expect(delays, const [
      Duration(seconds: 1),
      Duration(seconds: 2),
      Duration(seconds: 4),
      Duration(seconds: 8),
      Duration(seconds: 16),
    ]);
    // .part and metadata JSON MUST be preserved on failure.
    final part = File('${installer.cacheDir.path}/$asset.part');
    final meta = File('${installer.cacheDir.path}/$asset.part.json');
    expect(await part.exists(), isTrue);
    expect(await part.readAsBytes(), bytes.sublist(0, 6));
    expect(await meta.exists(), isTrue);
    final decoded =
        jsonDecode(await meta.readAsString()) as Map<String, dynamic>;
    expect(decoded['tag'], 'v0.1.2');
    expect(decoded['asset'], asset);
    expect(decoded['totalBytes'], bytes.length);
    expect(decoded['lastModified'], 'Sun, 13 Dec 2026 11:00:00 GMT');
    expect(decoded['sha256'], checksum);
  });

  test(
    'truncates and rewrites from 0 when server ignores Range and returns 200',
    () async {
      final root = await Directory.systemTemp.createTemp('release-200-ignore-');
      addTearDown(() => root.delete(recursive: true));
      const payload = '0123456789abcdefghij';
      const asset = 'open-remote-macos-arm64.zip';
      final bytes = utf8.encode(payload);
      final checksum = sha256.convert(bytes).toString();
      final installer = _TestInstaller(
        TargetPlatform.macOS,
        root,
        expectedPayload: payload,
      );
      var attempt = 0;

      final updates = updater(
        MockClient.streaming((request, _) async {
          if (request.url.path.endsWith('update-feed.json')) {
            return _streamedBytes(
              utf8.encode(jsonEncode([release('v0.1.2')])),
              200,
            );
          }
          if (request.url.path.endsWith('SHA256SUMS.txt')) {
            return _streamedBytes(utf8.encode('$checksum  $asset\n'), 200);
          }
          attempt++;
          if (attempt == 1) {
            return _failingStream(
              bytes.sublist(0, 10),
              200,
              contentLength: bytes.length,
              headers: {'etag': '"same-etag"'},
              error: const SocketException('drop'),
            );
          }
          expect(request.headers['Range'], 'bytes=10-');
          // Server ignores Range and replies 200 with full body.
          return _streamedBytes(bytes, 200, headers: {'etag': '"same-etag"'});
        }),
        installer: installer,
      );
      addTearDown(updates.dispose);

      final percents = <int>[];
      updates.addListener(() {
        final p = updates.downloadPercent;
        if (p != null && (percents.isEmpty || percents.last != p)) {
          percents.add(p);
        }
      });

      await updates.check();
      await updates.download();

      expect(updates.transfer, UpdateTransfer.ready);
      expect(installer.preparations, 1);
      expect(percents, isNotEmpty);
      for (var i = 1; i < percents.length; i++) {
        expect(percents[i], greaterThanOrEqualTo(percents[i - 1]));
      }
      expect(percents.last, 100);
    },
  );

  test('treats HTTP 416 on complete .part as finished and proceeds directly to SHA256 verification', () async {
    final root = await Directory.systemTemp.createTemp('release-416-');
    addTearDown(() => root.delete(recursive: true));
    const payload = 'complete cached payload';
    const asset = 'open-remote-macos-arm64.zip';
    final bytes = utf8.encode(payload);
    final checksum = sha256.convert(bytes).toString();
    final installer = _TestInstaller(
      TargetPlatform.macOS,
      root,
      expectedPayload: payload,
    );
    await installer.cacheDir.create(recursive: true);
    await File('${installer.cacheDir.path}/$asset.part').writeAsBytes(bytes);
    await File('${installer.cacheDir.path}/$asset.part.json').writeAsString(
      jsonEncode({
        'tag': 'v0.1.2',
        'asset': asset,
        'totalBytes': bytes.length,
        'etag': '"full-etag"',
        'lastModified': null,
        'sha256': checksum,
      }),
    );

    var saw416Range = false;
    final updates = updater(
      MockClient.streaming((request, _) async {
        if (request.url.path.endsWith('update-feed.json')) {
          return _streamedBytes(
            utf8.encode(jsonEncode([release('v0.1.2')])),
            200,
          );
        }
        if (request.url.path.endsWith('SHA256SUMS.txt')) {
          return _streamedBytes(utf8.encode('$checksum  $asset\n'), 200);
        }
        expect(request.headers['Range'], 'bytes=${bytes.length}-');
        expect(request.headers['If-Range'], '"full-etag"');
        saw416Range = true;
        return http.StreamedResponse(
          const Stream.empty(),
          416,
          headers: {'content-range': 'bytes */${bytes.length}'},
        );
      }),
      installer: installer,
    );
    addTearDown(updates.dispose);

    await updates.check();
    await updates.download();

    expect(saw416Range, isTrue);
    expect(updates.transfer, UpdateTransfer.ready);
    expect(updates.downloadPercent, 100);
    expect(installer.preparations, 1);
    expect(
      await File('${installer.cacheDir.path}/$asset.part').exists(),
      isFalse,
    );
    expect(
      await File('${installer.cacheDir.path}/$asset.part.json').exists(),
      isFalse,
    );
  });

  test('handles ETag change (If-Range mismatch) by replacing .part from 200 response', () async {
    final root = await Directory.systemTemp.createTemp('release-etag-change-');
    addTearDown(() => root.delete(recursive: true));
    const oldPrefix = 'OLD_STALE_PREFIX';
    const newPayload = 'FRESH_NEW_PAYLOAD_V2';
    const asset = 'open-remote-macos-arm64.zip';
    final newBytes = utf8.encode(newPayload);
    final checksum = sha256.convert(newBytes).toString();
    final installer = _TestInstaller(
      TargetPlatform.macOS,
      root,
      expectedPayload: newPayload,
    );
    var attempt = 0;

    final updates = updater(
      MockClient.streaming((request, _) async {
        if (request.url.path.endsWith('update-feed.json')) {
          return _streamedBytes(
            utf8.encode(jsonEncode([release('v0.1.2')])),
            200,
          );
        }
        if (request.url.path.endsWith('SHA256SUMS.txt')) {
          return _streamedBytes(utf8.encode('$checksum  $asset\n'), 200);
        }
        attempt++;
        if (attempt == 1) {
          return _failingStream(
            utf8.encode(oldPrefix).sublist(0, 6),
            200,
            contentLength: oldPrefix.length,
            headers: {'etag': '"etag-v1"'},
            error: const SocketException('drop'),
          );
        }
        expect(request.headers['Range'], 'bytes=6-');
        expect(request.headers['If-Range'], '"etag-v1"');
        // Server ETag is now "etag-v2" -> If-Range does not match -> 200 full body.
        return _streamedBytes(newBytes, 200, headers: {'etag': '"etag-v2"'});
      }),
      installer: installer,
    );
    addTearDown(updates.dispose);

    await updates.check();
    await updates.download();

    expect(attempt, 2);
    expect(updates.transfer, UpdateTransfer.ready);
    expect(installer.preparations, 1);
  });

  test('rejects a package whose checksum does not match and deletes .part + metadata so next retry restarts from 0', () async {
    final root = await Directory.systemTemp.createTemp(
      'release-checksum-test-',
    );
    addTearDown(() => root.delete(recursive: true));
    final installer = _TestInstaller(TargetPlatform.macOS, root);
    const asset = 'open-remote-macos-arm64.zip';
    final goodBytes = utf8.encode('new package');
    final checksum = sha256.convert(goodBytes).toString();
    var assetDownloads = 0;

    final updates = updater(
      MockClient((request) async {
        if (request.url.path.endsWith('update-feed.json')) {
          return http.Response.bytes(
            utf8.encode(jsonEncode([release('v0.1.2')])),
            200,
          );
        }
        if (request.url.path.endsWith('SHA256SUMS.txt')) {
          return http.Response('$checksum  $asset\n', 200);
        }
        assetDownloads++;
        if (assetDownloads == 1) {
          return http.Response('bad package', 200, headers: {'etag': '"bad"'});
        }
        expect(request.headers['Range'], isNull);
        return http.Response('new package', 200, headers: {'etag': '"good"'});
      }),
      installer: installer,
    );
    addTearDown(updates.dispose);

    await updates.check();
    await updates.download();
    expect(updates.transfer, UpdateTransfer.failed);
    expect(updates.transferError, 'update_download_failed');
    expect(updates.canInstall, isFalse);
    expect(installer.preparations, 0);
    expect(await root.list().toList(), isEmpty);

    // Next retry must start from byte 0 (no Range header) and succeed.
    await updates.download();
    expect(updates.transfer, UpdateTransfer.ready);
    expect(installer.preparations, 1);
  });

  test('deletes stale .part and metadata when release tag changes', () async {
    final root = await Directory.systemTemp.createTemp('release-tag-change-');
    addTearDown(() => root.delete(recursive: true));
    const asset = 'open-remote-macos-arm64.zip';
    const v3Payload = 'payload for v0.1.3';
    final v3Bytes = utf8.encode(v3Payload);
    final v3Checksum = sha256.convert(v3Bytes).toString();
    final installer = _TestInstaller(
      TargetPlatform.macOS,
      root,
      expectedPayload: v3Payload,
      expectedVersion: '0.1.3',
    );
    await installer.cacheDir.create(recursive: true);
    final partFile = File('${installer.cacheDir.path}/$asset.part');
    final metaFile = File('${installer.cacheDir.path}/$asset.part.json');
    await partFile.writeAsString('partial v0.1.2');
    await metaFile.writeAsString(
      jsonEncode({
        'tag': 'v0.1.2',
        'asset': asset,
        'totalBytes': 100,
        'etag': '"v012"',
        'lastModified': null,
        'sha256': sha256.convert(utf8.encode('old')).toString(),
      }),
    );

    final updates = updater(
      MockClient((request) async {
        if (request.url.path.endsWith('update-feed.json')) {
          return http.Response.bytes(
            utf8.encode(jsonEncode([release('v0.1.3')])),
            200,
          );
        }
        if (request.url.path.endsWith('SHA256SUMS.txt')) {
          return http.Response('$v3Checksum  $asset\n', 200);
        }
        expect(request.headers['Range'], isNull);
        expect(request.headers['If-Range'], isNull);
        return http.Response(v3Payload, 200);
      }),
      installer: installer,
    );
    addTearDown(updates.dispose);

    await updates.check();
    expect(updates.release?.tag, 'v0.1.3');
    // Stale v0.1.2 .part and metadata cleaned immediately on tag change.
    expect(await partFile.exists(), isFalse);
    expect(await metaFile.exists(), isFalse);

    await updates.download();
    expect(updates.transfer, UpdateTransfer.ready);
    expect(installer.preparations, 1);
  });

  test(
    'resumes existing .part across app restart (new controller instance)',
    () async {
      final root = await Directory.systemTemp.createTemp('release-restart-');
      addTearDown(() => root.delete(recursive: true));
      const payload = '0123456789abcdefghij'; // 20 bytes
      const asset = 'open-remote-windows-x64.zip';
      final bytes = utf8.encode(payload);
      final checksum = sha256.convert(bytes).toString();
      final installer1 = _TestInstaller(
        TargetPlatform.windows,
        root,
        expectedPayload: payload,
      );

      // Session 1: downloads first 10 bytes, then fails (all retries offline), and disposes (app exits).
      var session1Calls = 0;
      final first = updater(
        MockClient.streaming((request, _) async {
          if (request.url.path.endsWith('update-feed.json')) {
            return _streamedBytes(
              utf8.encode(jsonEncode([release('v0.1.2', asset: asset)])),
              200,
            );
          }
          if (request.url.path.endsWith('SHA256SUMS.txt')) {
            return _streamedBytes(utf8.encode('$checksum  $asset\n'), 200);
          }
          session1Calls++;
          if (session1Calls == 1) {
            return _failingStream(
              bytes.sublist(0, 10),
              200,
              contentLength: bytes.length,
              headers: {'etag': '"win-etag"'},
              error: const SocketException('disconnected'),
            );
          }
          throw const SocketException('offline');
        }),
        platform: TargetPlatform.windows,
        installer: installer1,
      );
      await first.check();
      await first.download();
      expect(first.transfer, UpdateTransfer.failed);
      first.dispose(); // Simulates exiting the app!

      // Verify .part and metadata survived dispose().
      expect(
        await File('${installer1.cacheDir.path}/$asset.part').readAsBytes(),
        bytes.sublist(0, 10),
      );
      expect(
        await File('${installer1.cacheDir.path}/$asset.part.json').exists(),
        isTrue,
      );

      // Session 2: brand new controller reads .part & metadata and resumes from byte 10.
      final installer2 = _TestInstaller(
        TargetPlatform.windows,
        root,
        expectedPayload: payload,
      );
      final percents = <int>[];
      String? resumedRange;
      String? resumedIfRange;
      final second = updater(
        MockClient.streaming((request, _) async {
          if (request.url.path.endsWith('update-feed.json')) {
            return _streamedBytes(
              utf8.encode(jsonEncode([release('v0.1.2', asset: asset)])),
              200,
            );
          }
          if (request.url.path.endsWith('SHA256SUMS.txt')) {
            return _streamedBytes(utf8.encode('$checksum  $asset\n'), 200);
          }
          resumedRange = request.headers['Range'];
          resumedIfRange = request.headers['If-Range'];
          return _streamedBytes(
            bytes.sublist(10),
            206,
            headers: {
              'content-range': 'bytes 10-${bytes.length - 1}/${bytes.length}',
              'etag': '"win-etag"',
            },
          );
        }),
        platform: TargetPlatform.windows,
        installer: installer2,
      );
      addTearDown(second.dispose);
      second.addListener(() {
        final p = second.downloadPercent;
        if (p != null && (percents.isEmpty || percents.last != p)) {
          percents.add(p);
        }
      });

      await second.check();
      await second.download();

      expect(resumedRange, 'bytes=10-');
      expect(resumedIfRange, '"win-etag"');
      expect(second.transfer, UpdateTransfer.ready);
      expect(installer2.preparations, 1);
      // Progress starts at 50% (10/20) and reaches 100%, never starting at 0.
      expect(percents.first, 50);
      expect(percents.last, 100);
    },
  );

  test('Android removes an APK cached under its old name', () async {
    final root = await Directory.systemTemp.createTemp('release-old-apk-');
    addTearDown(() => root.delete(recursive: true));
    final installer = _TestInstaller(TargetPlatform.android, root);
    await installer.cacheDir.create(recursive: true);
    for (final suffix in const ['', '.part', '.part.json']) {
      await File(
        '${installer.cacheDir.path}/open-remote-android-preview.apk$suffix',
      ).writeAsString('old');
    }
    final updates = updater(
      MockClient((_) async => http.Response('[]', 200)),
      platform: TargetPlatform.android,
      installer: installer,
    );
    addTearDown(updates.dispose);
    await updates.check();
    expect(updates.status, UpdateStatus.current);
    expect(await installer.cacheDir.exists(), isFalse);
  });

  test(
    'Android retries system installation without downloading twice',
    () async {
      final root = await Directory.systemTemp.createTemp('release-apk-test-');
      addTearDown(() => root.delete(recursive: true));
      final installer = _TestInstaller(TargetPlatform.android, root);
      const asset = 'open-remote-android.apk';
      final checksum = sha256.convert(utf8.encode('new package'));
      var downloads = 0;
      final updates = updater(
        MockClient((request) async {
          if (request.url.path.endsWith('update-feed.json')) {
            return http.Response.bytes(
              utf8.encode(jsonEncode([release('v0.1.2', asset: asset)])),
              200,
            );
          }
          if (request.url.path.endsWith('SHA256SUMS.txt')) {
            return http.Response('$checksum  $asset\n', 200);
          }
          downloads++;
          return http.Response('new package', 200);
        }),
        platform: TargetPlatform.android,
        installer: installer,
      );
      addTearDown(updates.dispose);
      await updates.check();
      await updates.download();
      expect(updates.transfer, UpdateTransfer.permission);
      await updates.install(() async {});
      expect(updates.transfer, UpdateTransfer.confirmation);
      expect(installer.androidPrompts, 2);
      expect(downloads, 1);
    },
  );

  test('rejects 206 response with mismatched Content-Range start or total without corrupting .part', () async {
    final root = await Directory.systemTemp.createTemp('release-bad-206-');
    addTearDown(() => root.delete(recursive: true));
    const payload = '0123456789abcdefghij';
    const asset = 'open-remote-macos-arm64.zip';
    final bytes = utf8.encode(payload);
    final checksum = sha256.convert(bytes).toString();
    final installer = _TestInstaller(
      TargetPlatform.macOS,
      root,
      expectedPayload: payload,
    );
    await installer.cacheDir.create(recursive: true);
    final part = File('${installer.cacheDir.path}/$asset.part');
    final meta = File('${installer.cacheDir.path}/$asset.part.json');
    await part.writeAsBytes(bytes.sublist(0, 8));
    await meta.writeAsString(
      jsonEncode({
        'tag': 'v0.1.2',
        'asset': asset,
        'totalBytes': bytes.length,
        'etag': '"e1"',
        'lastModified': null,
        'sha256': checksum,
      }),
    );

    final updates = updater(
      MockClient.streaming((request, _) async {
        if (request.url.path.endsWith('update-feed.json')) {
          return _streamedBytes(
            utf8.encode(jsonEncode([release('v0.1.2')])),
            200,
          );
        }
        if (request.url.path.endsWith('SHA256SUMS.txt')) {
          return _streamedBytes(utf8.encode('$checksum  $asset\n'), 200);
        }
        // Wrong start offset (bytes 4-19/20 instead of bytes 8-19/20).
        return _streamedBytes(
          bytes.sublist(4),
          206,
          headers: {
            'content-range': 'bytes 4-${bytes.length - 1}/${bytes.length}',
            'etag': '"e1"',
          },
        );
      }),
      installer: installer,
    );
    addTearDown(updates.dispose);

    await updates.check();
    await updates.download();

    expect(updates.transfer, UpdateTransfer.failed);
    expect(installer.preparations, 0);
    // Original partial bytes were not corrupted by appending the bad range.
    expect(await part.readAsBytes(), bytes.sublist(0, 8));
  });

  test('falls back to Last-Modified for If-Range when ETag is weak and keeps .part on dispose/cancel', () async {
    final root = await Directory.systemTemp.createTemp('release-cancel-');
    addTearDown(() => root.delete(recursive: true));
    const payload = '0123456789abcdefghij';
    const asset = 'open-remote-macos-arm64.zip';
    final bytes = utf8.encode(payload);
    final checksum = sha256.convert(bytes).toString();
    final installer = _TestInstaller(
      TargetPlatform.macOS,
      root,
      expectedPayload: payload,
    );

    final firstChunkWritten = Completer<void>();
    final controller = StreamController<List<int>>();
    final first = updater(
      MockClient.streaming((request, _) async {
        if (request.url.path.endsWith('update-feed.json')) {
          return _streamedBytes(
            utf8.encode(jsonEncode([release('v0.1.2')])),
            200,
          );
        }
        if (request.url.path.endsWith('SHA256SUMS.txt')) {
          return _streamedBytes(utf8.encode('$checksum  $asset\n'), 200);
        }
        scheduleMicrotask(() {
          controller.add(bytes.sublist(0, 5));
          firstChunkWritten.complete();
        });
        return http.StreamedResponse(
          controller.stream,
          200,
          contentLength: bytes.length,
          headers: {
            'etag': 'W/"weak-tag"',
            'last-modified': 'Sun, 13 Dec 2026 12:34:56 GMT',
          },
        );
      }),
      installer: installer,
    );

    await first.check();
    final pendingDownload = first.download();
    await firstChunkWritten.future;
    await Future<void>.delayed(const Duration(milliseconds: 20));
    first.dispose();
    controller.add(bytes.sublist(5, 8));
    await controller.close();
    await pendingDownload;

    final part = File('${installer.cacheDir.path}/$asset.part');
    final meta = File('${installer.cacheDir.path}/$asset.part.json');
    expect(await part.exists(), isTrue);
    expect(await part.readAsBytes(), bytes.sublist(0, 5));
    expect(await meta.exists(), isTrue);

    String? seenIfRange;
    final second = updater(
      MockClient.streaming((request, _) async {
        if (request.url.path.endsWith('update-feed.json')) {
          return _streamedBytes(
            utf8.encode(jsonEncode([release('v0.1.2')])),
            200,
          );
        }
        if (request.url.path.endsWith('SHA256SUMS.txt')) {
          return _streamedBytes(utf8.encode('$checksum  $asset\n'), 200);
        }
        expect(request.headers['Range'], 'bytes=5-');
        seenIfRange = request.headers['If-Range'];
        return _streamedBytes(
          bytes.sublist(5),
          206,
          headers: {
            'content-range': 'bytes 5-${bytes.length - 1}/${bytes.length}',
            'last-modified': 'Sun, 13 Dec 2026 12:34:56 GMT',
          },
        );
      }),
      installer: installer,
    );
    addTearDown(second.dispose);

    await second.check();
    await second.download();
    expect(seenIfRange, 'Sun, 13 Dec 2026 12:34:56 GMT');
    expect(second.transfer, UpdateTransfer.ready);
    expect(installer.preparations, 1);
  });

  group('Linux .deb updates', () {
    test(
      'selects open-remote-linux-x64.deb on x86_64 .deb install and ignores server tarballs',
      () async {
        final updates = updater(
          MockClient((request) async {
            expect(request.url.path.endsWith('update-feed.json'), isTrue);
            final entries = [
              release(
                'v0.2.0',
                asset: 'open-remote-server-linux-amd64.tar.gz',
                body: 'Server only',
              ),
              release(
                'v0.2.1',
                asset: 'open-remote-linux-x64.deb',
                body: 'Linux desktop deb',
              ),
              release(
                'v0.2.2',
                asset: 'open-remote-macos-arm64.zip',
                body: 'macOS only',
              ),
            ];
            return http.Response.bytes(utf8.encode(jsonEncode(entries)), 200);
          }),
          platform: TargetPlatform.linux,
          installedVersion: '0.1.9',
          installer: ReleaseInstaller(
            TargetPlatform.linux,
            linuxArchitectureOverride: 'x86_64',
            resolveExecutablePath: () async =>
                ReleaseInstaller.linuxInstalledExecutable,
            runProcess: (executable, arguments) async {
              expect(executable, 'dpkg');
              expect(arguments, ['-s', 'openremote-desktop']);
              return ProcessResult(
                0,
                0,
                'Package: openremote-desktop\nStatus: install ok installed\nVersion: 0.1.9\n',
                '',
              );
            },
          ),
        );
        addTearDown(updates.dispose);

        expect(updates.supported, isTrue);
        expect(updates.isLinux, isTrue);
        await updates.check();
        expect(updates.canDownload, isTrue);
        expect(updates.supportsRemoteInstall, isFalse);
        expect(updates.status, UpdateStatus.available);
        expect(updates.release?.tag, 'v0.2.1');
        expect(updates.release?.notes, 'Linux desktop deb');
      },
    );

    test(
      'non-x86_64 Linux shows external release page and never downloads assets',
      () async {
        var assetRequests = 0;
        Uri? openedUri;
        final updates = updater(
          MockClient((request) async {
            if (request.url.path.endsWith('update-feed.json')) {
              return http.Response.bytes(
                utf8.encode(
                  jsonEncode([
                    release(
                      'v0.2.1',
                      asset: 'open-remote-linux-x64.deb',
                      body: 'New version for Linux',
                    ),
                  ]),
                ),
                200,
              );
            }
            assetRequests++;
            throw StateError('Non-x86_64 Linux must not download x64 deb');
          }),
          platform: TargetPlatform.linux,
          installedVersion: '0.1.9',
          installer: ReleaseInstaller(
            TargetPlatform.linux,
            runProcess: (executable, arguments) async {
              expect(executable, 'uname');
              expect(arguments, ['-m']);
              return ProcessResult(0, 0, 'aarch64\n', '');
            },
            resolveExecutablePath: () async =>
                ReleaseInstaller.linuxInstalledExecutable,
          ),
          openExternalUrl: (uri) async {
            openedUri = uri;
            return true;
          },
        );
        addTearDown(updates.dispose);

        await updates.check();
        expect(updates.supported, isTrue);
        expect(updates.canDownload, isFalse);
        expect(updates.status, UpdateStatus.externalAvailable);
        expect(updates.release?.tag, 'v0.2.1');

        await updates.download();
        expect(assetRequests, 0);
        expect(updates.transfer, UpdateTransfer.idle);

        expect(await updates.openReleasePage(), isTrue);
        expect(
          openedUri,
          Uri.https(
            'github.com',
            '/MoMent-NT/open-remote/releases/tag/v0.2.1',
          ),
        );
      },
    );

    test(
      'Linux x86_64 running from tarball or source only points to release page',
      () async {
        for (final path in [
          '/sandbox/unpacked/OpenRemote',
          '/sandbox/build/linux/x64/release/bundle/OpenRemote',
        ]) {
          var dpkgCalled = false;
          final updates = updater(
            MockClient(
              (_) async => http.Response.bytes(
                utf8.encode(
                  jsonEncode([
                    release('v0.2.1', asset: 'open-remote-linux-x64.deb'),
                  ]),
                ),
                200,
              ),
            ),
            platform: TargetPlatform.linux,
            installedVersion: '0.1.9',
            installer: ReleaseInstaller(
              TargetPlatform.linux,
              linuxArchitectureOverride: 'x86_64',
              resolveExecutablePath: () async => path,
              runProcess: (executable, arguments) async {
                if (executable == 'dpkg') dpkgCalled = true;
                return ProcessResult(
                  0,
                  0,
                  'Status: install ok installed\n',
                  '',
                );
              },
            ),
          );
          addTearDown(updates.dispose);

          await updates.check();
          expect(dpkgCalled, isFalse);
          expect(updates.canDownload, isFalse);
          expect(updates.status, UpdateStatus.externalAvailable);
          expect(updates.release?.tag, 'v0.2.1');
        }
      },
    );

    test(
      'Linux x86_64 at /opt/openremote without installed dpkg record points to release page',
      () async {
        final updates = updater(
          MockClient(
            (_) async => http.Response.bytes(
              utf8.encode(
                jsonEncode([
                  release('v0.2.1', asset: 'open-remote-linux-x64.deb'),
                ]),
              ),
              200,
            ),
          ),
          platform: TargetPlatform.linux,
          installedVersion: '0.1.9',
          installer: ReleaseInstaller(
            TargetPlatform.linux,
            linuxArchitectureOverride: 'x86_64',
            resolveExecutablePath: () async =>
                ReleaseInstaller.linuxInstalledExecutable,
            runProcess: (executable, arguments) async {
              expect(executable, 'dpkg');
              return ProcessResult(1, 1, '', 'package is not installed');
            },
          ),
        );
        addTearDown(updates.dispose);

        await updates.check();
        expect(updates.canDownload, isFalse);
        expect(updates.status, UpdateStatus.externalAvailable);
      },
    );

    test(
      'downloads, validates .deb, runs pkexec apt-get install, relaunches detached worker and exits on success',
      () async {
        final root = await Directory.systemTemp.createTemp('linux-pkexec-ok-');
        addTearDown(() => root.delete(recursive: true));
        final fakeHelper = File('${root.path}/open-remote');
        await fakeHelper.writeAsString('fake-helper');
        const asset = 'open-remote-linux-x64.deb';
        const payload = 'fake-deb-binary-payload';
        final checksum = sha256.convert(utf8.encode(payload)).toString();

        final ranCommands = <(String, List<String>)>[];
        final detachedCommands = <(String, List<String>)>[];
        int? exitCode;
        var preparedToQuit = false;

        final installer = _LinuxTestInstaller(
          root,
          linuxArchitectureOverride: 'x86_64',
          linuxDebInstalledOverride: true,
          resolveExecutablePath: () async =>
              ReleaseInstaller.linuxInstalledExecutable,
          helperExecutable: fakeHelper,
          findExecutable: (name) async => switch (name) {
            'pkexec' => '/usr/bin/pkexec',
            'apt-get' => '/usr/bin/apt-get',
            'xdg-open' => '/usr/bin/xdg-open',
            _ => null,
          },
          runProcess: (executable, arguments) async {
            ranCommands.add((executable, arguments));
            if (executable == 'dpkg-deb') {
              return ProcessResult(
                0,
                0,
                'openremote-desktop\n0.2.0\namd64\n',
                '',
              );
            }
            if (executable == '/usr/bin/pkexec') {
              return ProcessResult(0, 0, 'Setting up openremote-desktop', '');
            }
            if (executable == '/bin/chmod') {
              return ProcessResult(0, 0, '', '');
            }
            throw StateError('Unexpected process: $executable $arguments');
          },
          startDetachedProcess: (executable, arguments) async {
            detachedCommands.add((executable, arguments));
          },
          exitProcess: (code) => exitCode = code,
        );

        final updates = ReleaseUpdates(
          platform: TargetPlatform.linux,
          installer: installer,
          updateBaseUrl: 'http://127.0.0.1:18080',
          installedBuild: () async => PackageInfo(
            appName: 'OpenRemote',
            packageName: 'openremote_app',
            version: '0.1.9',
            buildNumber: '106',
          ),
          client: MockClient((request) async {
            if (request.url.path == '/update-feed.json') {
              return http.Response.bytes(
                utf8.encode(jsonEncode([release('v0.2.0', asset: asset)])),
                200,
              );
            }
            if (request.url.path == '/releases/download/v0.2.0/SHA256SUMS.txt') {
              return http.Response('$checksum  $asset\n', 200);
            }
            if (request.url.path == '/releases/download/v0.2.0/$asset') {
              return http.Response(payload, 200);
            }
            throw StateError('Unexpected URL: ${request.url}');
          }),
          retryDelay: (_) async {},
        );
        addTearDown(updates.dispose);

        await updates.check();
        expect(updates.status, UpdateStatus.available);

        await updates.download();
        expect(updates.transfer, UpdateTransfer.ready);
        expect(updates.canInstall, isTrue);

        await updates.install(() async => preparedToQuit = true);
        expect(preparedToQuit, isTrue);
        expect(exitCode, 0);

        final pkexecCall = ranCommands.firstWhere(
          (c) => c.$1 == '/usr/bin/pkexec',
        );
        expect(pkexecCall.$2.first, '/usr/bin/apt-get');
        expect(pkexecCall.$2, containsAllInOrder(['install', '-y', '--no-install-recommends']));
        expect(pkexecCall.$2.last, endsWith('${Platform.pathSeparator}$asset'));

        expect(detachedCommands, hasLength(1));
        expect(detachedCommands.single.$1, endsWith('${Platform.pathSeparator}update-worker'));
        expect(detachedCommands.single.$2.take(3).toList(), [
          'app-update',
          'relaunch',
          ReleaseInstaller.linuxInstalledExecutable,
        ]);
      },
    );

    test(
      'pkexec cancel (126) falls back to opening .deb folder and keeps update ready without hanging',
      () async {
        final root = await Directory.systemTemp.createTemp(
          'linux-pkexec-cancel-',
        );
        addTearDown(() => root.delete(recursive: true));
        const asset = 'open-remote-linux-x64.deb';
        const payload = 'fake-deb-binary-payload';
        final checksum = sha256.convert(utf8.encode(payload)).toString();

        final detachedCommands = <(String, List<String>)>[];
        var exited = false;
        var preparedToQuit = false;

        final installer = _LinuxTestInstaller(
          root,
          linuxArchitectureOverride: 'x86_64',
          linuxDebInstalledOverride: true,
          resolveExecutablePath: () async =>
              ReleaseInstaller.linuxInstalledExecutable,
          findExecutable: (name) async => switch (name) {
            'pkexec' => '/usr/bin/pkexec',
            'apt-get' => '/usr/bin/apt-get',
            'xdg-open' => '/usr/bin/xdg-open',
            _ => null,
          },
          runProcess: (executable, arguments) async {
            if (executable == 'dpkg-deb') {
              return ProcessResult(
                0,
                0,
                'openremote-desktop\n0.2.0\namd64\n',
                '',
              );
            }
            if (executable == '/usr/bin/pkexec') {
              return ProcessResult(0, 126, '', 'Request dismissed');
            }
            throw StateError('Unexpected process: $executable');
          },
          startDetachedProcess: (executable, arguments) async {
            detachedCommands.add((executable, arguments));
          },
          exitProcess: (_) => exited = true,
        );

        final updates = updater(
          MockClient((request) async {
            if (request.url.path.endsWith('update-feed.json')) {
              return http.Response.bytes(
                utf8.encode(jsonEncode([release('v0.2.0', asset: asset)])),
                200,
              );
            }
            if (request.url.path.endsWith('SHA256SUMS.txt')) {
              return http.Response('$checksum  $asset\n', 200);
            }
            return http.Response(payload, 200);
          }),
          platform: TargetPlatform.linux,
          installedVersion: '0.1.9',
          installer: installer,
        );
        addTearDown(updates.dispose);

        await updates.check();
        await updates.download();
        await updates.install(() async => preparedToQuit = true);

        expect(preparedToQuit, isFalse);
        expect(exited, isFalse);
        expect(updates.busy, isFalse);
        expect(updates.canInstall, isTrue);
        expect(updates.transfer, UpdateTransfer.confirmation);
        expect(updates.transferError, 'update_linux_auth_canceled');
        expect(detachedCommands, hasLength(1));
        expect(detachedCommands.single.$1, '/usr/bin/xdg-open');
        expect(detachedCommands.single.$2.map(_nativePath).toList(), [_nativePath(installer.cacheDir.path)]);
      },
    );

    test(
      'pkexec exit 127 (no polkit agent) falls back to opening .deb folder and does not hang',
      () async {
        final root = await Directory.systemTemp.createTemp('linux-pkexec-127-');
        addTearDown(() => root.delete(recursive: true));
        const asset = 'open-remote-linux-x64.deb';
        const payload = 'fake-deb-binary-payload';
        final checksum = sha256.convert(utf8.encode(payload)).toString();

        final detachedCommands = <(String, List<String>)>[];
        var exited = false;

        final installer = _LinuxTestInstaller(
          root,
          linuxArchitectureOverride: 'x86_64',
          linuxDebInstalledOverride: true,
          resolveExecutablePath: () async =>
              ReleaseInstaller.linuxInstalledExecutable,
          findExecutable: (name) async => switch (name) {
            'pkexec' => '/usr/bin/pkexec',
            'apt-get' => '/usr/bin/apt-get',
            'xdg-open' => '/usr/bin/xdg-open',
            _ => null,
          },
          runProcess: (executable, arguments) async {
            if (executable == 'dpkg-deb') {
              return ProcessResult(
                0,
                0,
                'openremote-desktop\n0.2.0\namd64\n',
                '',
              );
            }
            if (executable == '/usr/bin/pkexec') {
              return ProcessResult(0, 127, '', 'Not authorized');
            }
            throw StateError('Unexpected process: $executable');
          },
          startDetachedProcess: (executable, arguments) async {
            detachedCommands.add((executable, arguments));
          },
          exitProcess: (_) => exited = true,
        );

        final updates = updater(
          MockClient((request) async {
            if (request.url.path.endsWith('update-feed.json')) {
              return http.Response.bytes(
                utf8.encode(jsonEncode([release('v0.2.0', asset: asset)])),
                200,
              );
            }
            if (request.url.path.endsWith('SHA256SUMS.txt')) {
              return http.Response('$checksum  $asset\n', 200);
            }
            return http.Response(payload, 200);
          }),
          platform: TargetPlatform.linux,
          installedVersion: '0.1.9',
          installer: installer,
        );
        addTearDown(updates.dispose);

        await updates.check();
        await updates.download();
        await updates.install(() async {});

        expect(exited, isFalse);
        expect(updates.busy, isFalse);
        expect(updates.canInstall, isTrue);
        expect(updates.transfer, UpdateTransfer.confirmation);
        expect(updates.transferError, 'update_linux_auth_canceled');
        expect(detachedCommands, hasLength(1));
        expect(detachedCommands.single.$1, '/usr/bin/xdg-open');
        expect(detachedCommands.single.$2.map(_nativePath).toList(), [_nativePath(installer.cacheDir.path)]);
      },
    );

    test(
      'missing pkexec falls back to opening .deb folder and reports pkexec missing clearly',
      () async {
        final root = await Directory.systemTemp.createTemp(
          'linux-pkexec-missing-',
        );
        addTearDown(() => root.delete(recursive: true));
        const asset = 'open-remote-linux-x64.deb';
        const payload = 'fake-deb-binary-payload';
        final checksum = sha256.convert(utf8.encode(payload)).toString();

        final detachedCommands = <(String, List<String>)>[];
        var exited = false;

        final installer = _LinuxTestInstaller(
          root,
          linuxArchitectureOverride: 'x86_64',
          linuxDebInstalledOverride: true,
          resolveExecutablePath: () async =>
              ReleaseInstaller.linuxInstalledExecutable,
          findExecutable: (name) async => switch (name) {
            'pkexec' => null,
            'apt-get' => '/usr/bin/apt-get',
            'xdg-open' => '/usr/bin/xdg-open',
            _ => null,
          },
          runProcess: (executable, arguments) async {
            if (executable == 'dpkg-deb') {
              return ProcessResult(
                0,
                0,
                'openremote-desktop\n0.2.0\namd64\n',
                '',
              );
            }
            throw StateError('pkexec must not be invoked when missing');
          },
          startDetachedProcess: (executable, arguments) async {
            detachedCommands.add((executable, arguments));
          },
          exitProcess: (_) => exited = true,
        );

        final updates = updater(
          MockClient((request) async {
            if (request.url.path.endsWith('update-feed.json')) {
              return http.Response.bytes(
                utf8.encode(jsonEncode([release('v0.2.0', asset: asset)])),
                200,
              );
            }
            if (request.url.path.endsWith('SHA256SUMS.txt')) {
              return http.Response('$checksum  $asset\n', 200);
            }
            return http.Response(payload, 200);
          }),
          platform: TargetPlatform.linux,
          installedVersion: '0.1.9',
          installer: installer,
        );
        addTearDown(updates.dispose);

        await updates.check();
        await updates.download();
        await updates.install(() async {});

        expect(exited, isFalse);
        expect(updates.busy, isFalse);
        expect(updates.canInstall, isTrue);
        expect(updates.transfer, UpdateTransfer.confirmation);
        expect(updates.transferError, 'update_linux_pkexec_missing');
        expect(updates.isLinuxPkexecMissing, isTrue);
        expect(detachedCommands, hasLength(1));
        expect(detachedCommands.single.$1, '/usr/bin/xdg-open');
        expect(detachedCommands.single.$2.map(_nativePath).toList(), [_nativePath(installer.cacheDir.path)]);
      },
    );

    test(
      'missing pkexec and missing xdg-open reports manual install hint without hanging',
      () async {
        final root = await Directory.systemTemp.createTemp(
          'linux-pkexec-manual-',
        );
        addTearDown(() => root.delete(recursive: true));
        const asset = 'open-remote-linux-x64.deb';
        const payload = 'fake-deb-binary-payload';
        final checksum = sha256.convert(utf8.encode(payload)).toString();

        final installer = _LinuxTestInstaller(
          root,
          linuxArchitectureOverride: 'x86_64',
          linuxDebInstalledOverride: true,
          resolveExecutablePath: () async =>
              ReleaseInstaller.linuxInstalledExecutable,
          findExecutable: (_) async => null,
          runProcess: (executable, arguments) async {
            if (executable == 'dpkg-deb') {
              return ProcessResult(
                0,
                0,
                'openremote-desktop\n0.2.0\namd64\n',
                '',
              );
            }
            throw StateError('Unexpected process: $executable');
          },
        );

        final updates = updater(
          MockClient((request) async {
            if (request.url.path.endsWith('update-feed.json')) {
              return http.Response.bytes(
                utf8.encode(jsonEncode([release('v0.2.0', asset: asset)])),
                200,
              );
            }
            if (request.url.path.endsWith('SHA256SUMS.txt')) {
              return http.Response('$checksum  $asset\n', 200);
            }
            return http.Response(payload, 200);
          }),
          platform: TargetPlatform.linux,
          installedVersion: '0.1.9',
          installer: installer,
        );
        addTearDown(updates.dispose);

        await updates.check();
        await updates.download();
        await updates.install(() async {});

        expect(updates.busy, isFalse);
        expect(updates.canInstall, isTrue);
        expect(updates.transfer, UpdateTransfer.confirmation);
        expect(updates.transferError, 'update_linux_pkexec_missing_manual');
        expect(updates.isLinuxPkexecMissing, isTrue);
        expect(updates.downloadedArchivePath, endsWith('${Platform.pathSeparator}$asset'));
      },
    );

    test(
      'apt-get failure keeps update installable for retry without quitting',
      () async {
        final root = await Directory.systemTemp.createTemp('linux-apt-fail-');
        addTearDown(() => root.delete(recursive: true));
        const asset = 'open-remote-linux-x64.deb';
        const payload = 'fake-deb-binary-payload';
        final checksum = sha256.convert(utf8.encode(payload)).toString();
        var exited = false;

        final installer = _LinuxTestInstaller(
          root,
          linuxArchitectureOverride: 'x86_64',
          linuxDebInstalledOverride: true,
          resolveExecutablePath: () async =>
              ReleaseInstaller.linuxInstalledExecutable,
          findExecutable: (name) async => switch (name) {
            'pkexec' => '/usr/bin/pkexec',
            'apt-get' => '/usr/bin/apt-get',
            _ => null,
          },
          runProcess: (executable, arguments) async {
            if (executable == 'dpkg-deb') {
              return ProcessResult(
                0,
                0,
                'openremote-desktop\n0.2.0\namd64\n',
                '',
              );
            }
            if (executable == '/usr/bin/pkexec') {
              return ProcessResult(0, 100, '', 'Could not get lock');
            }
            throw StateError('Unexpected process: $executable');
          },
          exitProcess: (_) => exited = true,
        );

        final updates = updater(
          MockClient((request) async {
            if (request.url.path.endsWith('update-feed.json')) {
              return http.Response.bytes(
                utf8.encode(jsonEncode([release('v0.2.0', asset: asset)])),
                200,
              );
            }
            if (request.url.path.endsWith('SHA256SUMS.txt')) {
              return http.Response('$checksum  $asset\n', 200);
            }
            return http.Response(payload, 200);
          }),
          platform: TargetPlatform.linux,
          installedVersion: '0.1.9',
          installer: installer,
        );
        addTearDown(updates.dispose);

        await updates.check();
        await updates.download();
        await updates.install(() async {});

        expect(exited, isFalse);
        expect(updates.busy, isFalse);
        expect(updates.canInstall, isTrue);
        expect(updates.transfer, UpdateTransfer.failed);
        expect(updates.transferError, 'update_install_failed');
      },
    );

    test(
      'rejects Linux .deb with mismatched package name or version during prepare',
      () async {
        final root = await Directory.systemTemp.createTemp('linux-bad-deb-');
        addTearDown(() => root.delete(recursive: true));
        const asset = 'open-remote-linux-x64.deb';
        const payload = 'fake-deb';
        final checksum = sha256.convert(utf8.encode(payload)).toString();

        final installer = _LinuxTestInstaller(
          root,
          linuxArchitectureOverride: 'x86_64',
          linuxDebInstalledOverride: true,
          runProcess: (executable, arguments) async {
            if (executable == 'dpkg-deb') {
              return ProcessResult(0, 0, 'other-pkg\n0.2.0\namd64\n', '');
            }
            throw StateError('Unexpected process: $executable');
          },
        );

        final updates = updater(
          MockClient((request) async {
            if (request.url.path.endsWith('update-feed.json')) {
              return http.Response.bytes(
                utf8.encode(jsonEncode([release('v0.2.0', asset: asset)])),
                200,
              );
            }
            if (request.url.path.endsWith('SHA256SUMS.txt')) {
              return http.Response('$checksum  $asset\n', 200);
            }
            return http.Response(payload, 200);
          }),
          platform: TargetPlatform.linux,
          installedVersion: '0.1.9',
          installer: installer,
        );
        addTearDown(updates.dispose);

        await updates.check();
        await updates.download();
        expect(updates.transfer, UpdateTransfer.failed);
        expect(updates.transferError, 'update_package_mismatch');
        expect(updates.canInstall, isFalse);
      },
    );
  });

  test('supports MF-prefixed prerelease version MF0.1.0-B', () async {
    var feedBody = jsonEncode([release('MF0.1.0-B')]);
    final updates = updater(
      MockClient((request) async {
        expect(
          request.url.path,
          '/MoMent-NT/open-remote/master/.github/update-feed.json',
        );
        return http.Response.bytes(utf8.encode(feedBody), 200);
      }),
      installedVersion: 'MF0.1.0-B',
    );
    addTearDown(updates.dispose);

    await updates.check();
    expect(updates.status, UpdateStatus.current);
    expect(updates.installedRelease?.tag, 'MF0.1.0-B');

    feedBody = jsonEncode([release('MF0.1.1-B')]);
    await updates.check();
    expect(updates.status, UpdateStatus.available);
    expect(updates.release?.tag, 'MF0.1.1-B');
    expect(
      updates.releasePageUri.toString(),
      'https://github.com/MoMent-NT/open-remote/releases/tag/MF0.1.1-B',
    );
  });

  test(
    'falls back to GitHub releases.atom on 404 and filters MF channel',
    () async {
      const atomXml = '''<?xml version="1.0" encoding="UTF-8"?>
<feed xmlns="http://www.w3.org/2005/Atom">
  <entry>
    <link rel="alternate" type="text/html" href="https://github.com/MoMent-NT/open-remote/releases/tag/v0.5.0"/>
    <content type="html">&lt;p&gt;Upstream v0.5.0&lt;/p&gt;</content>
  </entry>
</feed>''';
      final updates = updater(
        MockClient((request) async {
          if (request.url.path.endsWith('update-feed.json')) {
            return http.Response('Not Found', 404);
          }
          if (request.url.path == '/MoMent-NT/open-remote/releases.atom') {
            return http.Response(atomXml, 200);
          }
          return http.Response('Unexpected ${request.url}', 500);
        }),
        installedVersion: 'MF0.1.0-B',
      );
      addTearDown(updates.dispose);

      await updates.check();
      expect(updates.status, UpdateStatus.current);
      expect(updates.release, isNull);
    },
  );

  test(
    'reports externalAvailable for newer MF release found in releases.atom',
    () async {
      const atomXml = '''<?xml version="1.0" encoding="UTF-8"?>
<feed xmlns="http://www.w3.org/2005/Atom">
  <entry>
    <link rel="alternate" type="text/html" href="https://github.com/MoMent-NT/open-remote/releases/tag/v0.5.0"/>
    <content type="html">&lt;p&gt;Upstream v0.5.0&lt;/p&gt;</content>
  </entry>
  <entry>
    <link rel="alternate" type="text/html" href="https://github.com/MoMent-NT/open-remote/releases/tag/MF0.2.0-B"/>
    <content type="html">&lt;p&gt;Line 1 &amp;amp; details&lt;/p&gt;&lt;p&gt;Line 2&lt;/p&gt;</content>
  </entry>
</feed>''';
      final updates = updater(
        MockClient((request) async {
          if (request.url.path.endsWith('update-feed.json')) {
            return http.Response('Not Found', 404);
          }
          if (request.url.path == '/MoMent-NT/open-remote/releases.atom') {
            return http.Response(atomXml, 200);
          }
          return http.Response('Unexpected ${request.url}', 500);
        }),
        installedVersion: 'MF0.1.0-B',
      );
      addTearDown(updates.dispose);

      await updates.check();
      expect(updates.status, UpdateStatus.externalAvailable);
      expect(updates.release?.tag, 'MF0.2.0-B');
      expect(updates.release?.isPreview, isFalse);
      expect(updates.release?.externalOnly, isTrue);
      expect(updates.release?.notes, 'Line 1 & details\nLine 2');
      expect(
        updates.releasePageUri.toString(),
        'https://github.com/MoMent-NT/open-remote/releases/tag/MF0.2.0-B',
      );
    },
  );

  test(
    'falls back to jsDelivr mirror when raw.githubusercontent.com fails',
    () async {
      final updates = updater(
        MockClient((request) async {
          if (request.url.host == 'raw.githubusercontent.com' ||
              request.url.host == 'cdn.jsdelivr.net') {
            throw const SocketException('Connection reset by peer');
          }
          if (request.url.host == 'fastly.jsdelivr.net' &&
              request.url.path ==
                  '/gh/MoMent-NT/open-remote@master/.github/update-feed.json') {
            return http.Response.bytes(
              utf8.encode(jsonEncode([release('MF0.1.0-B')])),
              200,
            );
          }
          return http.Response('Not Found', 404);
        }),
        installedVersion: 'MF0.1.0-B',
      );
      addTearDown(updates.dispose);

      await updates.check();
      expect(updates.status, UpdateStatus.current);
      expect(updates.installedRelease?.tag, 'MF0.1.0-B');
    },
  );

  test(
    'detects newer MF release via jsDelivr mirror when GitHub is unreachable',
    () async {
      final updates = updater(
        MockClient((request) async {
          if (request.url.host == 'raw.githubusercontent.com') {
            throw const SocketException('Connection reset by peer');
          }
          if (request.url.host == 'gcore.jsdelivr.net' &&
              request.url.path ==
                  '/gh/MoMent-NT/open-remote@master/.github/update-feed.json') {
            return http.Response.bytes(
              utf8.encode(
                jsonEncode([
                  {
                    ...release('MF0.2.0-B'),
                    'external_only': true,
                  },
                ]),
              ),
              200,
            );
          }
          throw const SocketException('Connection reset by peer');
        }),
        installedVersion: 'MF0.1.0-B',
      );
      addTearDown(updates.dispose);

      await updates.check();
      expect(updates.status, UpdateStatus.externalAvailable);
      expect(updates.release?.tag, 'MF0.2.0-B');
      expect(
        updates.releasePageUri.toString(),
        'https://github.com/MoMent-NT/open-remote/releases/tag/MF0.2.0-B',
      );
    },
  );

  test(
    'MF channel builds enable in-app and remote install on Windows only',
    () async {
      final winUpdates = ReleaseUpdates(
        client: MockClient((_) async => http.Response('[]', 200)),
        platform: TargetPlatform.windows,
        installedBuild: () async => PackageInfo(
          appName: 'OpenRemote',
          packageName: 'openremote',
          version: 'MF0.1.2-B',
          buildNumber: '130',
        ),
      );
      addTearDown(winUpdates.dispose);
      await winUpdates.readInstalledBuild();
      expect(winUpdates.isManualDownloadChannel, isFalse);
      expect(winUpdates.supportsRemoteInstall, isTrue);

      final androidUpdates = ReleaseUpdates(
        client: MockClient((_) async => http.Response('[]', 200)),
        platform: TargetPlatform.android,
        installedBuild: () async => PackageInfo(
          appName: 'OpenRemote',
          packageName: 'org.openremote.app',
          version: 'MF0.1.2-B',
          buildNumber: '130',
        ),
      );
      addTearDown(androidUpdates.dispose);
      await androidUpdates.readInstalledBuild();
      expect(androidUpdates.isManualDownloadChannel, isFalse);
      expect(androidUpdates.supportsRemoteInstall, isFalse);

      final macUpdates = ReleaseUpdates(
        client: MockClient((_) async => http.Response('[]', 200)),
        platform: TargetPlatform.macOS,
        installedBuild: () async => PackageInfo(
          appName: 'OpenRemote',
          packageName: 'org.openremote.app',
          version: 'MF0.1.2-B',
          buildNumber: '130',
        ),
      );
      addTearDown(macUpdates.dispose);
      await macUpdates.readInstalledBuild();
      expect(macUpdates.isManualDownloadChannel, isFalse);
      expect(macUpdates.supportsRemoteInstall, isFalse);
    },
  );

  test(
    'falls back to worker /update-feed.json and prefers newest mirror version',
    () async {
      final updates = updater(
        MockClient((request) async {
          if (request.url.host == 'raw.githubusercontent.com' ||
              request.url.host == 'cdn.jsdelivr.net') {
            throw const SocketException('Connection reset by peer');
          }
          if (request.url.host == 'fastly.jsdelivr.net' &&
              request.url.path ==
                  '/gh/MoMent-NT/open-remote@master/.github/update-feed.json') {
            return http.Response.bytes(
              utf8.encode(jsonEncode([release('MF0.1.0-B')])),
              200,
            );
          }
          if (request.url.host == 'openremote.m2nt.xyz' &&
              request.url.path == '/update-feed.json') {
            await Future<void>.delayed(const Duration(milliseconds: 40));
            return http.Response.bytes(
              utf8.encode(
                jsonEncode([
                  {...release('MF0.1.1-B'), 'external_only': true},
                  release('MF0.1.0-B'),
                ]),
              ),
              200,
            );
          }
          throw const SocketException('Connection reset by peer');
        }),
        installedVersion: 'MF0.1.0-B',
      );
      addTearDown(updates.dispose);

      await updates.check();
      expect(updates.status, UpdateStatus.externalAvailable);
      expect(updates.release?.tag, 'MF0.1.1-B');
      expect(
        updates.releasePageUri.toString(),
        'https://github.com/MoMent-NT/open-remote/releases/tag/MF0.1.1-B',
      );
    },
  );

  test('#17 仓库更新源仅校验结构与预览版渠道约束，不依赖固定版本号或文案', () async {
    final bytes = await File('../../.github/update-feed.json').readAsBytes();
    final raw = jsonDecode(utf8.decode(bytes));
    expect(raw is List || raw is Map, isTrue);
    final rawList = raw is List ? raw : (raw as Map)['releases'];
    expect(rawList, isA<List>());
    final entries = (rawList as List).cast<Map>();
    expect(entries, isNotEmpty);

    final tagPattern = RegExp(
      r'^(?:v|MF)(0|[1-9]\d*)\.(0|[1-9]\d*)\.(0|[1-9]\d*)(?:-[0-9A-Za-z]+(?:\.[0-9A-Za-z]+)*)?$',
    );
    Version parseTag(String tag) =>
        Version.parse(tag.replaceFirst(RegExp(r'^(?:MF|v)'), ''));
    Version? parsePolicyVersion(Object? value) {
      if (value is! String) return null;
      final trimmed = value.trim();
      final normalized =
          (trimmed.startsWith('v') || trimmed.startsWith('MF'))
          ? trimmed
          : 'v$trimmed';
      return tagPattern.hasMatch(normalized) ? parseTag(normalized) : null;
    }
    final yankedVersions = <Version>{
      if (raw is Map && raw['yanked'] is List)
        ...(raw['yanked'] as List).map(parsePolicyVersion).whereType<Version>(),
    };
    bool isTagPreview(String tag) {
      final v = parseTag(tag);
      return tag.startsWith('MF')
          ? v.preRelease.any((part) => part.toString().toLowerCase() == 'preview')
          : v.isPreRelease;
    }
    bool isPreviewEntry(Map e) =>
        e['prerelease'] == true || isTagPreview(e['tag_name'] as String);
    bool supportsPlatform(Map e, TargetPlatform platform) {
      if (e['external_only'] == true) return true;
      final assetName = switch (platform) {
        TargetPlatform.macOS => 'open-remote-macos-arm64.zip',
        TargetPlatform.windows => 'open-remote-windows-x64.zip',
        TargetPlatform.android => 'open-remote-android.apk',
        _ => null,
      };
      if (assetName == null) return false;
      final assets = e['assets'];
      return assets is List &&
          assets.whereType<Map>().any((a) => a['name'] == assetName);
    }

    // Group strictly by channel (MF vs v) and exclude drafts and yanked entries.
    final byChannel = <String, List<Map>>{'MF': [], 'v': []};
    for (final e in entries) {
      if (e['draft'] == true || e['yanked'] == true) continue;
      final rawTag = e['tag_name'];
      expect(rawTag, isA<String>());
      final tag = rawTag as String;
      expect(tagPattern.hasMatch(tag), isTrue, reason: 'invalid tag: $tag');
      if (yankedVersions.contains(parseTag(tag))) continue;
      expect(e['prerelease'], isA<bool>());
      expect(e['draft'] == null || e['draft'] is bool, isTrue);
      expect(e['external_only'] == null || e['external_only'] is bool, isTrue);
      expect(e['in_app_update'] == null || e['in_app_update'] is bool, isTrue);
      if (isTagPreview(tag)) {
        expect(
          e['prerelease'],
          isTrue,
          reason: '$tag is a preview/prerelease tag so prerelease must be true',
        );
      }
      final channel = tag.startsWith('MF') ? 'MF' : 'v';
      byChannel[channel]!.add(e);
    }

    // Verify channel invariants for MF (and v if present) without mixing channels,
    // matching a supported platform asset so removing external_only never makes
    // this test silently skip all updater checks.
    const candidatePlatforms = [
      TargetPlatform.macOS,
      TargetPlatform.windows,
      TargetPlatform.android,
    ];
    final checkedChannels = <String>[];
    for (final entry in byChannel.entries) {
      final allChannelEntries = entry.value;
      if (allChannelEntries.isEmpty) continue;
      TargetPlatform? chosenPlatform;
      List<Map> channelEntries = const [];
      for (final platform in candidatePlatforms) {
        final supported = [
          for (final e in allChannelEntries)
            if (supportsPlatform(e, platform)) e,
        ];
        if (supported.any((e) => !isPreviewEntry(e))) {
          chosenPlatform = platform;
          channelEntries = supported;
          break;
        }
      }
      if (chosenPlatform == null) continue;
      checkedChannels.add(entry.key);
      final stables = [
        for (final e in channelEntries)
          if (!isPreviewEntry(e)) e,
      ]..sort(
          (a, b) => parseTag(a['tag_name'] as String)
              .compareTo(parseTag(b['tag_name'] as String)),
        );
      final previews = [
        for (final e in channelEntries)
          if (isPreviewEntry(e)) e,
      ]..sort(
          (a, b) => parseTag(a['tag_name'] as String)
              .compareTo(parseTag(b['tag_name'] as String)),
        );
      final oldestStableTag = stables.first['tag_name'] as String;
      final newestStableTag = stables.last['tag_name'] as String;

      final atNewestStable = updater(
        MockClient((_) async => http.Response.bytes(bytes, 200)),
        platform: chosenPlatform,
        installedVersion: newestStableTag,
        previews: false,
      );
      addTearDown(atNewestStable.dispose);
      await atNewestStable.check();
      expect(atNewestStable.status, UpdateStatus.current);
      expect(atNewestStable.release, isNull);

      if (oldestStableTag != newestStableTag) {
        final fromOldestStable = updater(
          MockClient((_) async => http.Response.bytes(bytes, 200)),
          platform: chosenPlatform,
          installedVersion: oldestStableTag,
          previews: false,
        );
        addTearDown(fromOldestStable.dispose);
        await fromOldestStable.check();
        expect(fromOldestStable.release?.tag, newestStableTag);
        expect(fromOldestStable.release?.isPreview, isFalse);
      }

      if (previews.isNotEmpty) {
        final newestPreviewTag = previews.last['tag_name'] as String;
        if (parseTag(newestPreviewTag) > parseTag(newestStableTag)) {
          final onPreview = updater(
            MockClient((_) async => http.Response.bytes(bytes, 200)),
            platform: chosenPlatform,
            installedVersion: newestStableTag,
            previews: true,
          );
          addTearDown(onPreview.dispose);
          await onPreview.check();
          expect(onPreview.release?.tag, newestPreviewTag);
          expect(onPreview.release?.isPreview, isTrue);
        }
      }
    }
    expect(
      checkedChannels,
      isNotEmpty,
      reason: 'at least one channel in .github/update-feed.json must be verified',
    );
  });

  test('#17 独立测试清单验证连续预览版与后续稳定版排序及渠道隔离', () async {
    final twoPreviewsFeed = [
      {
        'tag_name': 'v0.5.0',
        'prerelease': false,
        'draft': false,
        'external_only': true,
      },
      {
        'tag_name': 'MF0.1.1-B.preview.2',
        'prerelease': true,
        'draft': false,
        'external_only': true,
      },
      {
        'tag_name': 'MF0.1.1-B.preview.1',
        'prerelease': true,
        'draft': false,
        'external_only': true,
      },
      {
        'tag_name': 'MF0.1.1-B',
        'prerelease': false,
        'draft': false,
        'external_only': true,
      },
      {
        'tag_name': 'MF0.1.0-B',
        'prerelease': false,
        'draft': false,
        'external_only': true,
      },
    ];
    final twoPreviewsBytes = utf8.encode(jsonEncode(twoPreviewsFeed));

    final stableFrom010 = updater(
      MockClient((_) async => http.Response.bytes(twoPreviewsBytes, 200)),
      installedVersion: 'MF0.1.0-B',
      previews: false,
    );
    addTearDown(stableFrom010.dispose);
    await stableFrom010.check();
    expect(stableFrom010.release?.tag, 'MF0.1.1-B');
    expect(stableFrom010.release?.isPreview, isFalse);

    final stableFrom011 = updater(
      MockClient((_) async => http.Response.bytes(twoPreviewsBytes, 200)),
      installedVersion: 'MF0.1.1-B',
      previews: false,
    );
    addTearDown(stableFrom011.dispose);
    await stableFrom011.check();
    expect(stableFrom011.status, UpdateStatus.current);
    expect(stableFrom011.release, isNull);

    final previewFrom011 = updater(
      MockClient((_) async => http.Response.bytes(twoPreviewsBytes, 200)),
      installedVersion: 'MF0.1.1-B',
      previews: true,
    );
    addTearDown(previewFrom011.dispose);
    await previewFrom011.check();
    expect(previewFrom011.release?.tag, 'MF0.1.1-B.preview.2');
    expect(previewFrom011.release?.isPreview, isTrue);

    final withNextStableBytes = utf8.encode(
      jsonEncode([
        {
          'tag_name': 'MF0.1.2-B',
          'prerelease': false,
          'draft': false,
          'external_only': true,
        },
        ...twoPreviewsFeed,
      ]),
    );
    for (final installed in ['MF0.1.1-B', 'MF0.1.1-B.preview.2']) {
      for (final allowPreview in [false, true]) {
        final next = updater(
          MockClient((_) async => http.Response.bytes(withNextStableBytes, 200)),
          installedVersion: installed,
          previews: allowPreview,
        );
        addTearDown(next.dispose);
        await next.check();
        expect(next.release?.tag, 'MF0.1.2-B');
        expect(next.release?.isPreview, isFalse);
      }
    }
  });

  test('#13 MF 默认渠道屏蔽 prerelease 与 .preview. 标识，预览渠道可见', () async {
    final defaultTagged = updater(
      MockClient(
        (_) async => http.Response.bytes(
          utf8.encode(jsonEncode([release('MF0.2.0-B', preview: true)])),
          200,
        ),
      ),
      installedVersion: 'MF0.1.1-B',
      previews: false,
    );
    addTearDown(defaultTagged.dispose);
    await defaultTagged.check();
    expect(defaultTagged.status, UpdateStatus.current);
    expect(defaultTagged.release, isNull);

    final previewTagged = updater(
      MockClient(
        (_) async => http.Response.bytes(
          utf8.encode(jsonEncode([release('MF0.2.0-B', preview: true)])),
          200,
        ),
      ),
      installedVersion: 'MF0.1.1-B',
      previews: true,
    );
    addTearDown(previewTagged.dispose);
    await previewTagged.check();
    expect(previewTagged.status, UpdateStatus.available);
    expect(previewTagged.release?.isPreview, isTrue);

    final defaultUntaggedPreview = updater(
      MockClient(
        (_) async => http.Response.bytes(
          utf8.encode(
            jsonEncode([
              {
                'tag_name': 'MF0.1.1-B.preview.2',
                'prerelease': false,
                'draft': false,
                'external_only': true,
              },
            ]),
          ),
          200,
        ),
      ),
      installedVersion: 'MF0.1.1-B',
      previews: false,
    );
    addTearDown(defaultUntaggedPreview.dispose);
    await defaultUntaggedPreview.check();
    expect(defaultUntaggedPreview.status, UpdateStatus.current);
    expect(defaultUntaggedPreview.release, isNull);
  });

  test('#13 Atom 回退与更新清单采用一致的预览版过滤规则', () async {
    const xml = '''<feed><entry>
      <link href="https://github.com/MoMent-NT/open-remote/releases/tag/MF0.1.1-B.preview.2"/>
      <content>Preview notes</content>
    </entry><entry>
      <link href="https://github.com/MoMent-NT/open-remote/releases/tag/MF0.1.1-B"/>
      <content>Stable notes</content>
    </entry></feed>''';
    final defaultUpdates = updater(
      MockClient(
        (request) async => request.url.path.endsWith('releases.atom')
            ? http.Response(xml, 200)
            : http.Response('', 404),
      ),
      installedVersion: 'MF0.1.1-B',
      previews: false,
    );
    addTearDown(defaultUpdates.dispose);
    await defaultUpdates.check();
    expect(defaultUpdates.status, UpdateStatus.current);
    expect(defaultUpdates.release, isNull);

    final previewUpdates = updater(
      MockClient(
        (request) async => request.url.path.endsWith('releases.atom')
            ? http.Response(xml, 200)
            : http.Response('', 404),
      ),
      installedVersion: 'MF0.1.1-B',
      previews: true,
    );
    addTearDown(previewUpdates.dispose);
    await previewUpdates.check();
    expect(previewUpdates.status, UpdateStatus.externalAvailable);
    expect(previewUpdates.release?.tag, 'MF0.1.1-B.preview.2');
    expect(previewUpdates.release?.isPreview, isTrue);
    expect(previewUpdates.release?.notes, 'Preview notes');
  });

  test(
    'MF preview channel detects preview.2 and prefers MF0.1.2-B stable',
    () async {
      final previewFeed = [
        {
          'tag_name': 'MF0.1.1-B.preview.2',
          'prerelease': true,
          'draft': false,
          'external_only': true,
          'body': '预览版更新',
        },
        {
          'tag_name': 'MF0.1.1-B.preview.1',
          'prerelease': true,
          'draft': false,
          'external_only': true,
          'body': '上一预览版',
        },
        {
          'tag_name': 'MF0.1.1-B',
          'prerelease': false,
          'draft': false,
          'external_only': true,
          'body': '稳定版更新',
        },
      ];
      final updatesPreview = updater(
        MockClient(
          (_) async => http.Response.bytes(
            utf8.encode(jsonEncode(previewFeed)),
            200,
            headers: {'content-type': 'application/json; charset=utf-8'},
          ),
        ),
        installedVersion: 'MF0.1.1-B.preview.1',
        previews: true,
      );
      addTearDown(updatesPreview.dispose);
      await updatesPreview.check();
      expect(updatesPreview.status, UpdateStatus.externalAvailable);
      expect(updatesPreview.release?.tag, 'MF0.1.1-B.preview.2');
      expect(updatesPreview.release?.isPreview, isTrue);
      expect(
        updatesPreview.releasePageUri.toString(),
        'https://github.com/MoMent-NT/open-remote/releases/tag/MF0.1.1-B.preview.2',
      );

      final nextFeed = [
        {
          'tag_name': 'MF0.1.2-B',
          'prerelease': false,
          'draft': false,
          'external_only': true,
          'body': '下一稳定版',
        },
        ...previewFeed,
      ];
      final updatesNext = updater(
        MockClient(
          (_) async => http.Response.bytes(
            utf8.encode(jsonEncode(nextFeed)),
            200,
            headers: {'content-type': 'application/json; charset=utf-8'},
          ),
        ),
        installedVersion: 'MF0.1.1-B.preview.2',
        previews: false,
      );
      addTearDown(updatesNext.dispose);
      await updatesNext.check();
      expect(updatesNext.status, UpdateStatus.externalAvailable);
      expect(updatesNext.release?.tag, 'MF0.1.2-B');
      expect(updatesNext.release?.isPreview, isFalse);
    },
  );

  test(
    '#19 MF in_app_update enables download and passes full tag on Windows and Android',
    () async {
      final root = await Directory.systemTemp.createTemp('mf-in-app-update-');
      addTearDown(() => root.delete(recursive: true));
      const payload = 'new package';
      final digest = sha256.convert(utf8.encode(payload)).toString();

      for (final tc in [
        (TargetPlatform.windows, 'open-remote-windows-x64.zip'),
        (TargetPlatform.android, 'open-remote-android.apk'),
      ]) {
        final platform = tc.$1;
        final assetName = tc.$2;
        final installer = _TestInstaller(
          platform,
          Directory('${root.path}/${platform.name}'),
          expectedPayload: payload,
          expectedVersion: 'MF0.1.3-B',
        );
        final requestedPaths = <String>[];
        final updates = updater(
          MockClient((request) async {
            requestedPaths.add(request.url.path);
            if (request.url.path.endsWith('update-feed.json')) {
              return http.Response.bytes(
                utf8.encode(
                  jsonEncode([
                    {
                      'tag_name': 'MF0.1.3-B',
                      'prerelease': false,
                      'draft': false,
                      'external_only': true,
                      'in_app_update': true,
                      'body': 'In-app update notes',
                      'assets': [
                        {'name': assetName, 'sha256': digest},
                      ],
                    },
                  ]),
                ),
                200,
              );
            }
            if (request.url.path.endsWith('/MF0.1.3-B/SHA256SUMS.txt')) {
              return http.Response('$digest  $assetName\n', 200);
            }
            if (request.url.path.endsWith('/MF0.1.3-B/$assetName')) {
              return http.Response(payload, 200);
            }
            return http.Response('Not found', 404);
          }),
          platform: platform,
          installer: installer,
          installedVersion: 'MF0.1.2-B',
        );
        addTearDown(updates.dispose);

        await updates.check();
        expect(updates.status, UpdateStatus.available);
        expect(updates.release?.tag, 'MF0.1.3-B');
        expect(updates.release?.externalOnly, isFalse);

        await updates.download();
        expect(
          requestedPaths.any(
            (p) => p.endsWith('/MF0.1.3-B/SHA256SUMS.txt'),
          ),
          isTrue,
        );
        expect(
          requestedPaths.any((p) => p.endsWith('/MF0.1.3-B/$assetName')),
          isTrue,
        );
        if (platform == TargetPlatform.windows) {
          expect(updates.transfer, UpdateTransfer.ready);
          expect(installer.preparations, 1);
        } else {
          expect(updates.transfer, UpdateTransfer.permission);
          expect(installer.androidPrompts, 1);
        }
      }
    },
  );

  test(
    '#19 MF external_only without in_app_update remains externalAvailable',
    () async {
      final updates = updater(
        MockClient(
          (_) async => http.Response.bytes(
            utf8.encode(
              jsonEncode([
                {
                  'tag_name': 'MF0.1.3-B',
                  'prerelease': false,
                  'draft': false,
                  'external_only': true,
                  'assets': [
                    {'name': 'open-remote-windows-x64.zip'},
                  ],
                },
              ]),
            ),
            200,
          ),
        ),
        platform: TargetPlatform.windows,
        installedVersion: 'MF0.1.2-B',
      );
      addTearDown(updates.dispose);

      await updates.check();
      expect(updates.status, UpdateStatus.externalAvailable);
      expect(updates.release?.externalOnly, isTrue);
    },
  );

  test(
    '#19 MF external_only with in_app_update falls back to externalAvailable when platform asset is missing',
    () async {
      final updates = updater(
        MockClient(
          (_) async => http.Response.bytes(
            utf8.encode(
              jsonEncode([
                {
                  'tag_name': 'MF0.1.3-B',
                  'prerelease': false,
                  'draft': false,
                  'external_only': true,
                  'in_app_update': true,
                  'assets': [
                    {'name': 'open-remote-windows-x64.zip'},
                    {'name': 'open-remote-android.apk'},
                  ],
                },
              ]),
            ),
            200,
          ),
        ),
        platform: TargetPlatform.macOS,
        installedVersion: 'MF0.1.2-B',
      );
      addTearDown(updates.dispose);

      await updates.check();
      expect(updates.status, UpdateStatus.externalAvailable);
      expect(updates.release?.tag, 'MF0.1.3-B');
      expect(updates.release?.externalOnly, isTrue);
    },
  );

  test(
    '#19 MF preview entry with in_app_update passes full preview tag to installer',
    () async {
      final root = await Directory.systemTemp.createTemp('mf-preview-in-app-');
      addTearDown(() => root.delete(recursive: true));
      const payload = 'preview package';
      final digest = sha256.convert(utf8.encode(payload)).toString();

      for (final tc in [
        (TargetPlatform.windows, 'open-remote-windows-x64.zip'),
        (TargetPlatform.android, 'open-remote-android.apk'),
      ]) {
        final platform = tc.$1;
        final assetName = tc.$2;
        final installer = _TestInstaller(
          platform,
          Directory('${root.path}/${platform.name}'),
          expectedPayload: payload,
          expectedVersion: 'MF0.1.3-B.preview.1',
        );
        final updates = updater(
          MockClient((request) async {
            if (request.url.path.endsWith('update-feed.json')) {
              return http.Response.bytes(
                utf8.encode(
                  jsonEncode([
                    {
                      'tag_name': 'MF0.1.3-B.preview.1',
                      'prerelease': true,
                      'draft': false,
                      'external_only': true,
                      'in_app_update': true,
                      'assets': [
                        {'name': assetName, 'sha256': digest},
                      ],
                    },
                  ]),
                ),
                200,
              );
            }
            if (request.url.path.endsWith(
              '/MF0.1.3-B.preview.1/SHA256SUMS.txt',
            )) {
              return http.Response('$digest  $assetName\n', 200);
            }
            if (request.url.path.endsWith('/MF0.1.3-B.preview.1/$assetName')) {
              return http.Response(payload, 200);
            }
            return http.Response('Not found', 404);
          }),
          platform: platform,
          previews: true,
          installer: installer,
          installedVersion: 'MF0.1.2-B',
        );
        addTearDown(updates.dispose);

        await updates.check();
        expect(updates.status, UpdateStatus.available);
        expect(updates.release?.isPreview, isTrue);

        await updates.download();
        if (platform == TargetPlatform.windows) {
          expect(updates.transfer, UpdateTransfer.ready);
          expect(installer.preparations, 1);
        } else {
          expect(updates.transfer, UpdateTransfer.permission);
          expect(installer.androidPrompts, 1);
        }
      }
    },
  );

  test(
    'MF channel isolates global yanked and min_version policies from v channel',
    () async {
      for (final policy in [
        {
          'yanked': ['v0.1.3-B', 'v0.1.4-B'],
        },
        {'min_version': 'v9.0.0'},
      ]) {
        final updates = updater(
          MockClient(
            (req) async => http.Response.bytes(
              utf8.encode(
                jsonEncode({
                  ...policy,
                  'releases': [release('MF0.1.4-B')],
                }),
              ),
              200,
            ),
          ),
          installedVersion: 'MF0.1.3-B',
        );
        addTearDown(updates.dispose);
        await updates.check();
        expect(updates.status, UpdateStatus.available);
        expect(updates.installedYanked, isFalse);
        expect(updates.updateRequired, isFalse);
      }

      final mfPolicy = updater(
        MockClient(
          (req) async => http.Response.bytes(
            utf8.encode(
              jsonEncode({
                'yanked': ['MF0.1.3-B'],
                'min_version': 'MF0.1.5-B',
                'releases': [release('MF0.1.5-B')],
              }),
            ),
            200,
          ),
        ),
        installedVersion: 'MF0.1.3-B',
      );
      addTearDown(mfPolicy.dispose);
      await mfPolicy.check();
      expect(mfPolicy.installedYanked, isTrue);
      expect(mfPolicy.updateRequired, isTrue);
      expect(mfPolicy.status, UpdateStatus.available);
    },
  );

  test('concurrent download calls share a single in-flight operation', () async {
    final root = await Directory.systemTemp.createTemp('concurrent-download-');
    addTearDown(() => root.delete(recursive: true));
    final installer = _TestInstaller(TargetPlatform.macOS, root);
    var checks = 0;
    var payloads = 0;
    final updates = updater(
      MockClient((request) async {
        if (request.url.path.endsWith('update-feed.json')) {
          return http.Response.bytes(
            utf8.encode(jsonEncode([release('v0.1.2')])),
            200,
          );
        }
        if (request.url.path.endsWith('SHA256SUMS.txt')) {
          checks++;
          if (checks == 2) {
            await Future<void>.delayed(const Duration(milliseconds: 150));
            return http.Response('', 503);
          }
          final d = sha256.convert(utf8.encode('new package'));
          return http.Response('$d  open-remote-macos-arm64.zip', 200);
        }
        payloads++;
        return http.Response('new package', 200);
      }),
      installer: installer,
    );
    addTearDown(updates.dispose);
    await updates.check();
    await Future.wait([updates.download(), updates.download()]);
    expect(checks, 1);
    expect(payloads, 1);
    expect(installer.preparations, 1);
    expect(updates.transfer, UpdateTransfer.ready);
    expect(updates.transferError, isNull);
  });


  group('single-file cache and pre-install verification', () {
    test(
      'switches from canceled 0.4.2 install to newly published 0.5.0, deletes old cache/part/stage, and downloads 0.5.0',
      () async {
        final root = await Directory.systemTemp.createTemp(
          'release-unpin-latest-',
        );
        addTearDown(() => root.delete(recursive: true));
        const asset = 'open-remote-macos-arm64.zip';
        const payloads = {'v0.4.2': 'payload-0.4.2', 'v0.5.0': 'payload-0.5.0'};
        var latestTags = ['v0.4.2'];
        final installer = _TestInstaller(
          TargetPlatform.macOS,
          root,
          expectedPayload: payloads['v0.4.2']!,
          expectedVersion: '0.4.2',
        );
        final updates = updater(
          MockClient((request) async {
            if (request.url.path.endsWith('update-feed.json')) {
              return http.Response.bytes(
                utf8.encode(
                  jsonEncode([
                    for (final tag in latestTags) release(tag, asset: asset),
                  ]),
                ),
                200,
              );
            }
            for (final entry in payloads.entries) {
              if (request.url.path.contains('/${entry.key}/SHA256SUMS.txt')) {
                final digest = sha256.convert(utf8.encode(entry.value));
                return http.Response('$digest  $asset\n', 200);
              }
              if (request.url.path.contains('/${entry.key}/$asset')) {
                return http.Response(entry.value, 200);
              }
            }
            throw StateError('Unexpected request: ${request.url}');
          }),
          installedVersion: '0.4.1',
          installer: installer,
        );
        addTearDown(updates.dispose);

        await updates.check();
        expect(updates.release?.tag, 'v0.4.2');
        await updates.download();
        expect(updates.canInstall, isTrue);
        expect(updates.transfer, UpdateTransfer.ready);
        final archiveFile = File('${installer.cacheDir.path}/$asset');
        final partFile = File('${installer.cacheDir.path}/$asset.part');
        final metaFile = File('${installer.cacheDir.path}/$asset.part.json');
        expect(await archiveFile.readAsString(), 'payload-0.4.2');
        final oldStage = installer.stagedDirs.single;
        expect(await oldStage.exists(), isTrue);

        // Simulate stale resume files alongside the single cached package.
        await partFile.writeAsString('stale-partial');
        await metaFile.writeAsString(
          jsonEncode({
            'tag': 'v0.4.2',
            'asset': asset,
            'sha256': sha256.convert(utf8.encode('payload-0.4.2')).toString(),
          }),
        );

        // User cancels install (process stays alive); feed publishes v0.5.0.
        latestTags = ['v0.4.2', 'v0.5.0'];
        await updates.check();

        expect(updates.status, UpdateStatus.available);
        expect(updates.release?.tag, 'v0.5.0');
        expect(updates.canInstall, isFalse);
        expect(updates.transfer, UpdateTransfer.idle);
        expect(updates.transferError, isNull);
        expect(updates.downloadPercent, isNull);
        expect(updates.downloadedArchivePath, isNull);
        expect(await archiveFile.exists(), isFalse);
        expect(await partFile.exists(), isFalse);
        expect(await metaFile.exists(), isFalse);
        expect(await oldStage.exists(), isFalse);

        // Downloading now fetches v0.5.0 into the same single-file cache path.
        installer
          ..expectedPayload = payloads['v0.5.0']!
          ..expectedVersion = '0.5.0';
        await updates.download();
        expect(updates.canInstall, isTrue);
        expect(updates.transfer, UpdateTransfer.ready);
        expect(updates.downloadedArchivePath, _nativePath(archiveFile.path));
        expect(await archiveFile.readAsString(), 'payload-0.5.0');
        final cacheEntries = await installer.cacheDir.list().toList();
        expect(cacheEntries.map((e) => _nativePath(e.path)).toList(), [
          _nativePath(archiveFile.path),
        ]);

        var quit = false;
        await updates.install(() async => quit = true);
        expect(quit, isTrue);
        expect(installer.restarts, 1);
        expect(installer.stagedVersions, ['0.4.2', '0.5.0']);
      },
    );

    test(
      'Android switches from canceled 0.4.2 APK to newly published 0.5.0 and removes old APK',
      () async {
        final root = await Directory.systemTemp.createTemp(
          'release-android-unpin-',
        );
        addTearDown(() => root.delete(recursive: true));
        const asset = 'open-remote-android.apk';
        const payloads = {'v0.4.2': 'apk-0.4.2', 'v0.5.0': 'apk-0.5.0'};
        var latestTags = ['v0.4.2'];
        final installer = _TestInstaller(
          TargetPlatform.android,
          root,
          expectedPayload: payloads['v0.4.2']!,
          expectedVersion: '0.4.2',
        );
        final updates = updater(
          MockClient((request) async {
            if (request.url.path.endsWith('update-feed.json')) {
              return http.Response.bytes(
                utf8.encode(
                  jsonEncode([
                    for (final tag in latestTags) release(tag, asset: asset),
                  ]),
                ),
                200,
              );
            }
            for (final entry in payloads.entries) {
              if (request.url.path.contains('/${entry.key}/SHA256SUMS.txt')) {
                final digest = sha256.convert(utf8.encode(entry.value));
                return http.Response('$digest  $asset\n', 200);
              }
              if (request.url.path.contains('/${entry.key}/$asset')) {
                return http.Response(entry.value, 200);
              }
            }
            throw StateError('Unexpected request: ${request.url}');
          }),
          platform: TargetPlatform.android,
          installedVersion: '0.4.1',
          installer: installer,
        );
        addTearDown(updates.dispose);

        await updates.check();
        await updates.download();
        expect(updates.canInstall, isTrue);
        expect(installer.androidVersions, ['0.4.2']);
        final apkFile = File('${installer.cacheDir.path}/$asset');
        expect(await apkFile.readAsString(), 'apk-0.4.2');

        // User cancels Android install; v0.5.0 is published.
        latestTags = ['v0.4.2', 'v0.5.0'];
        await updates.check();
        expect(updates.release?.tag, 'v0.5.0');
        expect(updates.canInstall, isFalse);
        expect(updates.transfer, UpdateTransfer.idle);
        expect(await apkFile.exists(), isFalse);

        installer
          ..expectedPayload = payloads['v0.5.0']!
          ..expectedVersion = '0.5.0';
        await updates.download();
        expect(updates.canInstall, isTrue);
        expect(await apkFile.readAsString(), 'apk-0.5.0');
        expect(installer.androidVersions, ['0.4.2', '0.5.0']);
      },
    );

    test(
      'reuses prepared 0.4.2 package across repeated checks when newest release and digest stay unchanged',
      () async {
        final root = await Directory.systemTemp.createTemp(
          'release-reuse-same-',
        );
        addTearDown(() => root.delete(recursive: true));
        const asset = 'open-remote-macos-arm64.zip';
        const payload = 'payload-0.4.2';
        final digest = sha256.convert(utf8.encode(payload)).toString();
        var assetRequests = 0;
        final installer = _TestInstaller(
          TargetPlatform.macOS,
          root,
          expectedPayload: payload,
          expectedVersion: '0.4.2',
        );
        final updates = updater(
          MockClient((request) async {
            if (request.url.path.endsWith('update-feed.json')) {
              return http.Response.bytes(
                utf8.encode(jsonEncode([release('v0.4.2', asset: asset)])),
                200,
              );
            }
            if (request.url.path.endsWith('SHA256SUMS.txt')) {
              return http.Response('$digest  $asset\n', 200);
            }
            assetRequests++;
            return http.Response(payload, 200);
          }),
          installedVersion: '0.4.1',
          installer: installer,
        );
        addTearDown(updates.dispose);

        await updates.check();
        await updates.download();
        expect(assetRequests, 1);
        expect(installer.preparations, 1);
        expect(updates.canInstall, isTrue);

        // Re-checking with the same latest release keeps the prepared package.
        await updates.check();
        expect(updates.release?.tag, 'v0.4.2');
        expect(updates.status, UpdateStatus.available);
        expect(updates.canInstall, isTrue);
        expect(updates.transfer, UpdateTransfer.ready);

        await updates.download();
        expect(assetRequests, 1);
        expect(installer.preparations, 1);

        var quit = false;
        await updates.install(() async => quit = true);
        expect(quit, isTrue);
        expect(installer.restarts, 1);
        expect(assetRequests, 1);
      },
    );

    test(
      'reuses verified single-file cache across restart when digest matches and replaces it on new version',
      () async {
        final root = await Directory.systemTemp.createTemp(
          'release-disk-reuse-',
        );
        addTearDown(() => root.delete(recursive: true));
        const asset = 'open-remote-macos-arm64.zip';
        const payloads = {'v0.4.2': 'payload-0.4.2', 'v0.5.0': 'payload-0.5.0'};
        var activeTag = 'v0.4.2';
        var assetRequests = 0;

        http.Client mockClient() => MockClient((request) async {
          if (request.url.path.endsWith('update-feed.json')) {
            return http.Response.bytes(
              utf8.encode(jsonEncode([release(activeTag, asset: asset)])),
              200,
            );
          }
          final body = payloads[activeTag]!;
          if (request.url.path.endsWith('SHA256SUMS.txt')) {
            final digest = sha256.convert(utf8.encode(body));
            return http.Response('$digest  $asset\n', 200);
          }
          assetRequests++;
          return http.Response(body, 200);
        });

        // Session 1 downloads v0.4.2 and exits before installing.
        final installer1 = _TestInstaller(
          TargetPlatform.macOS,
          root,
          expectedPayload: payloads['v0.4.2']!,
          expectedVersion: '0.4.2',
        );
        final first = updater(
          mockClient(),
          installedVersion: '0.4.1',
          installer: installer1,
        );
        await first.check();
        await first.download();
        expect(assetRequests, 1);
        first.dispose();

        // Session 2 sees the same v0.4.2 and reuses the single cached file.
        final installer2 = _TestInstaller(
          TargetPlatform.macOS,
          root,
          expectedPayload: payloads['v0.4.2']!,
          expectedVersion: '0.4.2',
        );
        final second = updater(
          mockClient(),
          installedVersion: '0.4.1',
          installer: installer2,
        );
        await second.check();
        await second.download();
        expect(assetRequests, 1);
        expect(second.canInstall, isTrue);
        expect(installer2.preparations, 1);
        second.dispose();

        // Session 3 sees v0.5.0, discards stale v0.4.2 file, and downloads v0.5.0.
        activeTag = 'v0.5.0';
        final installer3 = _TestInstaller(
          TargetPlatform.macOS,
          root,
          expectedPayload: payloads['v0.5.0']!,
          expectedVersion: '0.5.0',
        );
        final third = updater(
          mockClient(),
          installedVersion: '0.4.1',
          installer: installer3,
        );
        addTearDown(third.dispose);
        await third.check();
        await third.download();
        expect(assetRequests, 2);
        expect(third.canInstall, isTrue);
        expect(
          await File('${installer3.cacheDir.path}/$asset').readAsString(),
          'payload-0.5.0',
        );
      },
    );

    test(
      'invalidates cached package when same tag has a different signed digest',
      () async {
        final root = await Directory.systemTemp.createTemp(
          'release-digest-change-',
        );
        addTearDown(() => root.delete(recursive: true));
        const asset = 'open-remote-macos-arm64.zip';
        final pair = await DartEd25519().newKeyPair();
        final publicKey = base64Encode((await pair.extractPublicKey()).bytes);
        var currentPayload = 'payload-v0.4.2-a';
        var serial = 1;
        var assetRequests = 0;

        Future<String> signedFeedBody() async {
          final digest = sha256.convert(utf8.encode(currentPayload)).toString();
          final payload = jsonEncode({
            'serial': serial,
            'sources': ['https://updates.example/{tag}/{asset}'],
            'pages': ['https://updates.example/{tag}'],
            'releases': [
              {
                'tag_name': 'v0.4.2',
                'prerelease': false,
                'body': '',
                'assets': [
                  {'name': asset, 'sha256': digest},
                ],
              },
            ],
          });
          final signature = await DartEd25519().sign(
            utf8.encode(payload),
            keyPair: pair,
          );
          return jsonEncode({
            'payload': payload,
            'signature': base64Encode(signature.bytes),
          });
        }

        final installer = _TestInstaller(
          TargetPlatform.macOS,
          root,
          expectedPayload: currentPayload,
          expectedVersion: '0.4.2',
        );
        final updates = ReleaseUpdates(
          platform: TargetPlatform.macOS,
          installer: installer,
          feedKey: publicKey,
          retryDelay: (_) async {},
          installedBuild: () async => PackageInfo(
            appName: 'OpenRemote',
            packageName: 'org.openremote.app',
            version: '0.4.1',
            buildNumber: '10',
          ),
          client: MockClient((request) async {
            if (request.url.path.endsWith('.json')) {
              return http.Response(await signedFeedBody(), 200);
            }
            assetRequests++;
            return http.Response(currentPayload, 200);
          }),
        );
        addTearDown(updates.dispose);

        await updates.check();
        await updates.download();
        expect(assetRequests, 1);
        expect(updates.canInstall, isTrue);
        final oldStage = installer.stagedDirs.single;

        // Same tag v0.4.2 now advertises a different asset digest.
        serial = 2;
        currentPayload = 'payload-v0.4.2-b';
        await updates.check();
        expect(updates.release?.tag, 'v0.4.2');
        expect(updates.canInstall, isFalse);
        expect(updates.transfer, UpdateTransfer.idle);
        expect(
          await File('${installer.cacheDir.path}/$asset').exists(),
          isFalse,
        );
        expect(await oldStage.exists(), isFalse);

        installer.expectedPayload = currentPayload;
        await updates.download();
        expect(assetRequests, 2);
        expect(updates.canInstall, isTrue);
        expect(
          await File('${installer.cacheDir.path}/$asset').readAsString(),
          currentPayload,
        );
      },
    );

    test(
      'blocks desktop install when cached archive is tampered before install, cleans cache, and allows retry',
      () async {
        final root = await Directory.systemTemp.createTemp(
          'release-tamper-desktop-',
        );
        addTearDown(() => root.delete(recursive: true));
        const asset = 'open-remote-macos-arm64.zip';
        const payload = 'good-payload-0.4.2';
        final digest = sha256.convert(utf8.encode(payload)).toString();
        final installer = _TestInstaller(
          TargetPlatform.macOS,
          root,
          expectedPayload: payload,
          expectedVersion: '0.4.2',
        );
        final updates = updater(
          MockClient((request) async {
            if (request.url.path.endsWith('update-feed.json')) {
              return http.Response.bytes(
                utf8.encode(jsonEncode([release('v0.4.2', asset: asset)])),
                200,
              );
            }
            if (request.url.path.endsWith('SHA256SUMS.txt')) {
              return http.Response('$digest  $asset\n', 200);
            }
            return http.Response(payload, 200);
          }),
          installedVersion: '0.4.1',
          installer: installer,
        );
        addTearDown(updates.dispose);

        await updates.check();
        await updates.download();
        expect(updates.canInstall, isTrue);
        final archiveFile = File('${installer.cacheDir.path}/$asset');
        final stageDir = installer.stagedDirs.single;

        // Tamper with the cached archive on disk before clicking install.
        await archiveFile.writeAsString('tampered-bytes');

        var quit = false;
        await updates.install(() async => quit = true);
        expect(installer.restarts, 0);
        expect(quit, isFalse);
        expect(updates.canInstall, isFalse);
        expect(updates.transfer, UpdateTransfer.failed);
        expect(updates.transferError, 'update_download_failed');
        expect(updates.status, UpdateStatus.available);
        expect(updates.release?.tag, 'v0.4.2');
        expect(await archiveFile.exists(), isFalse);
        expect(await stageDir.exists(), isFalse);

        // Re-downloading recovers cleanly and succeeds on install.
        await updates.download();
        expect(updates.canInstall, isTrue);
        await updates.install(() async => quit = true);
        expect(installer.restarts, 1);
        expect(quit, isTrue);
      },
    );

    test(
      'blocks desktop install when cached archive or stage directory is deleted before install',
      () async {
        for (final deleteStage in [false, true]) {
          final root = await Directory.systemTemp.createTemp(
            'release-deleted-desktop-',
          );
          addTearDown(() => root.delete(recursive: true));
          const asset = 'open-remote-macos-arm64.zip';
          const payload = 'good-payload-0.4.2';
          final digest = sha256.convert(utf8.encode(payload)).toString();
          final installer = _TestInstaller(
            TargetPlatform.macOS,
            root,
            expectedPayload: payload,
            expectedVersion: '0.4.2',
          );
          final updates = updater(
            MockClient((request) async {
              if (request.url.path.endsWith('update-feed.json')) {
                return http.Response.bytes(
                  utf8.encode(jsonEncode([release('v0.4.2', asset: asset)])),
                  200,
                );
              }
              if (request.url.path.endsWith('SHA256SUMS.txt')) {
                return http.Response('$digest  $asset\n', 200);
              }
              return http.Response(payload, 200);
            }),
            installedVersion: '0.4.1',
            installer: installer,
          );
          addTearDown(updates.dispose);

          await updates.check();
          await updates.download();
          final archiveFile = File('${installer.cacheDir.path}/$asset');
          final stageDir = installer.stagedDirs.single;
          if (deleteStage) {
            await stageDir.delete(recursive: true);
          } else {
            await archiveFile.delete();
          }

          var quit = false;
          await updates.install(() async => quit = true);
          expect(installer.restarts, 0);
          expect(quit, isFalse);
          expect(updates.canInstall, isFalse);
          expect(updates.transfer, UpdateTransfer.failed);
          expect(updates.transferError, 'update_download_failed');
          expect(await archiveFile.exists(), isFalse);
          expect(await stageDir.exists(), isFalse);
        }
      },
    );

    test(
      'blocks Android install when cached APK is tampered or deleted before install',
      () async {
        for (final deleteFile in [false, true]) {
          final root = await Directory.systemTemp.createTemp(
            'release-tamper-android-',
          );
          addTearDown(() => root.delete(recursive: true));
          const asset = 'open-remote-android.apk';
          const payload = 'good-apk-0.4.2';
          final digest = sha256.convert(utf8.encode(payload)).toString();
          final installer = _TestInstaller(
            TargetPlatform.android,
            root,
            expectedPayload: payload,
            expectedVersion: '0.4.2',
          );
          final updates = updater(
            MockClient((request) async {
              if (request.url.path.endsWith('update-feed.json')) {
                return http.Response.bytes(
                  utf8.encode(jsonEncode([release('v0.4.2', asset: asset)])),
                  200,
                );
              }
              if (request.url.path.endsWith('SHA256SUMS.txt')) {
                return http.Response('$digest  $asset\n', 200);
              }
              return http.Response(payload, 200);
            }),
            platform: TargetPlatform.android,
            installedVersion: '0.4.1',
            installer: installer,
          );
          addTearDown(updates.dispose);

          await updates.check();
          await updates.download();
          expect(installer.androidPrompts, 1);
          expect(updates.canInstall, isTrue);

          final apkFile = File('${installer.cacheDir.path}/$asset');
          if (deleteFile) {
            await apkFile.delete();
          } else {
            await apkFile.writeAsString('tampered-apk');
          }

          await updates.install(() async {});
          expect(installer.androidPrompts, 1);
          expect(updates.canInstall, isFalse);
          expect(updates.transfer, UpdateTransfer.failed);
          expect(updates.transferError, 'update_download_failed');
          expect(await apkFile.exists(), isFalse);
        }
      },
    );

    test(
      'blocks Linux install when cached .deb is tampered before install',
      () async {
        final root = await Directory.systemTemp.createTemp(
          'release-tamper-linux-',
        );
        addTearDown(() => root.delete(recursive: true));
        const asset = 'open-remote-linux-x64.deb';
        const payload = 'good-deb-0.2.0';
        final digest = sha256.convert(utf8.encode(payload)).toString();
        var pkexecCalled = false;

        final installer = _LinuxTestInstaller(
          root,
          linuxArchitectureOverride: 'x86_64',
          linuxDebInstalledOverride: true,
          resolveExecutablePath: () async =>
              ReleaseInstaller.linuxInstalledExecutable,
          findExecutable: (name) async => switch (name) {
            'pkexec' => '/usr/bin/pkexec',
            'apt-get' => '/usr/bin/apt-get',
            _ => null,
          },
          runProcess: (executable, arguments) async {
            if (executable == 'dpkg-deb') {
              return ProcessResult(
                0,
                0,
                'openremote-desktop\n0.2.0\namd64\n',
                '',
              );
            }
            if (executable == '/usr/bin/pkexec') {
              pkexecCalled = true;
              return ProcessResult(0, 0, '', '');
            }
            throw StateError('Unexpected process: $executable');
          },
        );
        final updates = updater(
          MockClient((request) async {
            if (request.url.path.endsWith('update-feed.json')) {
              return http.Response.bytes(
                utf8.encode(jsonEncode([release('v0.2.0', asset: asset)])),
                200,
              );
            }
            if (request.url.path.endsWith('SHA256SUMS.txt')) {
              return http.Response('$digest  $asset\n', 200);
            }
            return http.Response(payload, 200);
          }),
          platform: TargetPlatform.linux,
          installedVersion: '0.1.9',
          installer: installer,
        );
        addTearDown(updates.dispose);

        await updates.check();
        await updates.download();
        expect(updates.canInstall, isTrue);

        final debFile = File('${installer.cacheDir.path}/$asset');
        await debFile.writeAsString('tampered-deb');

        await updates.install(() async {});
        expect(pkexecCalled, isFalse);
        expect(updates.canInstall, isFalse);
        expect(updates.transfer, UpdateTransfer.failed);
        expect(updates.transferError, 'update_download_failed');
        expect(await debFile.exists(), isFalse);
      },
    );

    test(
      'blocks install and cleans cache when installed version is already equal to or newer than target',
      () async {
        for (final (platform, asset, upgradedVersion) in const [
          (TargetPlatform.macOS, 'open-remote-macos-arm64.zip', '0.4.2'),
          (TargetPlatform.macOS, 'open-remote-macos-arm64.zip', '0.5.0'),
          (TargetPlatform.android, 'open-remote-android.apk', '0.4.2'),
        ]) {
          final root = await Directory.systemTemp.createTemp(
            'release-version-guard-',
          );
          addTearDown(() => root.delete(recursive: true));
          const payload = 'payload-0.4.2';
          final digest = sha256.convert(utf8.encode(payload)).toString();
          var currentVersion = '0.4.1';
          final installer = _TestInstaller(
            platform,
            root,
            expectedPayload: payload,
            expectedVersion: '0.4.2',
          );
          final updates = ReleaseUpdates(
            client: UnsignedFeed(
              MockClient((request) async {
                if (request.url.path.endsWith('update-feed.json')) {
                  return http.Response.bytes(
                    utf8.encode(jsonEncode([release('v0.4.2', asset: asset)])),
                    200,
                  );
                }
                if (request.url.path.endsWith('SHA256SUMS.txt')) {
                  return http.Response('$digest  $asset\n', 200);
                }
                return http.Response(payload, 200);
              }),
            ),
            installedBuild: () async => PackageInfo(
              appName: 'OpenRemote',
              packageName: 'org.openremote.app',
              version: currentVersion,
              buildNumber: '10',
            ),
            platform: platform,
            installer: installer,
            retryDelay: (_) async {},
          );
          addTearDown(updates.dispose);

          await updates.check();
          await updates.download();
          expect(updates.canInstall, isTrue);
          final promptsBefore = installer.androidPrompts;

          // Simulate external installation bringing current version >= target.
          currentVersion = upgradedVersion;

          var quit = false;
          await updates.install(() async => quit = true);
          expect(installer.restarts, 0);
          expect(installer.androidPrompts, promptsBefore);
          expect(quit, isFalse);
          expect(updates.canInstall, isFalse);
          expect(updates.release, isNull);
          expect(updates.status, UpdateStatus.current);
          expect(updates.transfer, UpdateTransfer.idle);
          expect(
            await File('${installer.cacheDir.path}/$asset').exists(),
            isFalse,
          );
          for (final stageDir in installer.stagedDirs) {
            expect(await stageDir.exists(), isFalse);
          }
        }
      },
    );

    test(
      'check deletes leftover single-file cache on disk when installed version is already current',
      () async {
        final root = await Directory.systemTemp.createTemp(
          'release-clean-current-',
        );
        addTearDown(() => root.delete(recursive: true));
        const asset = 'open-remote-macos-arm64.zip';
        final installer = _TestInstaller(TargetPlatform.macOS, root);
        await installer.cacheDir.create(recursive: true);
        final staleFile = File('${installer.cacheDir.path}/$asset');
        await staleFile.writeAsString('leftover-0.4.2-installer');

        final updates = updater(
          MockClient(
            (_) async => http.Response.bytes(
              utf8.encode(jsonEncode([release('v0.4.2', asset: asset)])),
              200,
            ),
          ),
          installedVersion: '0.4.2',
          installer: installer,
        );
        addTearDown(updates.dispose);

        await updates.check();
        expect(updates.status, UpdateStatus.current);
        expect(updates.release, isNull);
        expect(await staleFile.exists(), isFalse);
        expect(await installer.cacheDir.exists(), isFalse);
      },
    );
  });
}

String _nativePath(String path) => path.replaceAll('/', Platform.pathSeparator);

class _LinuxTestInstaller extends ReleaseInstaller {
  _LinuxTestInstaller(
    this.root, {
    super.runProcess,
    super.startDetachedProcess,
    super.findExecutable,
    super.resolveExecutablePath,
    super.helperExecutable,
    super.exitProcess,
    super.linuxArchitectureOverride,
    super.linuxDebInstalledOverride,
  }) : super(TargetPlatform.linux);

  final Directory root;

  Directory get cacheDir => Directory('${root.path}/openremote-update-cache');

  @override
  Future<Directory> downloadDirectory() async {
    await cacheDir.create(recursive: true);
    return cacheDir;
  }

  @override
  Future<Directory?> existingDownloadDirectory() async =>
      await cacheDir.exists() ? cacheDir : null;
}
