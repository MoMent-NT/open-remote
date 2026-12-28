// SPDX-License-Identifier: GPL-3.0-only
// OpenRemote original portions only. Copyright (c) 2026 pepedd864.
// See LICENSE and NOTICE (GPLv3 section 7(b) attribution). No warranty.
// Third-party materials retain their own licenses. See THIRD_PARTY.md.

/// 校验并统一跨网信令站点地址。
String? normalizeBlindOrigin(String raw) {
  final text = raw.trim();
  if (text.isEmpty) return '';
  if (!RegExp(
    r'^https://(?:[a-z0-9.-]+|\[[a-f0-9:.]+\])(?::[0-9]+)?/?$',
    caseSensitive: false,
  ).hasMatch(text)) {
    return null;
  }
  final uri = Uri.tryParse(text);
  if (uri == null || uri.host.isEmpty || uri.port < 1 || uri.port > 65535) {
    return null;
  }
  if (!uri.host.contains(':') &&
      (uri.host.length > 253 ||
          uri.host.split('.').any((part) => part.isEmpty ||
              part.length > 63 || part.startsWith('-') || part.endsWith('-')))) {
    return null;
  }
  return uri.origin;
}

/// 内置的跨网信令站点地址。
const defaultBlindOrigin = 'https://openremote.m2nt.xyz';

/// 当前构建使用的信令地址。构建期可用 --dart-define=OPENREMOTE_BLIND_ORIGIN
/// 覆盖；覆盖值非法或留空时回退到 [defaultBlindOrigin]，任何情况下都不为空。
String builtinBlindOrigin() {
  final override = normalizeBlindOrigin(
    const String.fromEnvironment('OPENREMOTE_BLIND_ORIGIN'),
  );
  return override == null || override.isEmpty
      ? defaultBlindOrigin
      : override;
}

/// 一次性临时共享允许使用的附加权限，默认开启剪切板和音频。
class BlindSharePermissions {
  const BlindSharePermissions({
    this.clipboard = true,
    this.audio = true,
    this.files = false,
    this.microphone = false,
    this.gamepad = false,
  });

  final bool clipboard;
  final bool audio;
  final bool files;
  final bool microphone;
  final bool gamepad;

  BlindSharePermissions copyWith({
    bool? clipboard,
    bool? audio,
    bool? files,
    bool? microphone,
    bool? gamepad,
  }) => BlindSharePermissions(
    clipboard: clipboard ?? this.clipboard,
    audio: audio ?? this.audio,
    files: files ?? this.files,
    microphone: microphone ?? this.microphone,
    gamepad: gamepad ?? this.gamepad,
  );

  Map<String, bool> toJson() => {
    'clipboard': clipboard,
    'audio': audio,
    'files': files,
    'microphone': microphone,
    'gamepad': gamepad,
  };

  static BlindSharePermissions fromJson(Object? raw) {
    if (raw is! Map) return const BlindSharePermissions();
    bool read(String key, bool fallback) =>
        raw[key] is bool ? raw[key] as bool : fallback;
    return BlindSharePermissions(
      clipboard: read('clipboard', true),
      audio: read('audio', true),
      files: read('files', false),
      microphone: read('microphone', false),
      gamepad: read('gamepad', false),
    );
  }

  @override
  bool operator ==(Object other) =>
      other is BlindSharePermissions &&
      other.clipboard == clipboard &&
      other.audio == audio &&
      other.files == files &&
      other.microphone == microphone &&
      other.gamepad == gamepad;

  @override
  int get hashCode => Object.hash(clipboard, audio, files, microphone, gamepad);
}

/// 仅在配对期间使用的一次性邀请。
class BlindInvite {
  const BlindInvite._(this.ticket, this.pin, [this.code = '']);
  final String ticket, pin, code;
  bool get temporary => code.length == 9;
  static const _share = 'openremote://share?code=';
  static final _digits = RegExp(r'^[0-9]{8,9}$');
  static final _hex = RegExp(r'^[a-fA-F0-9]{64}$');

  String get link => temporary
      ? '$_share$code'
      : 'openremote://blind?ticket=$ticket&pin=$pin';

  String get copyText => temporary ? code : link;

  static BlindInvite? fromEvent(Map<String, dynamic> event) {
    final code = event['code'];
    if (code is! String || !_digits.hasMatch(code)) return null;
    if (event['temporary'] == true) {
      return code.length == 9 ? BlindInvite._('', '', code) : null;
    }
    if (code.length != 8) return null;
    final link = fromFields(event['ticket'], event['pin']);
    return link == null ? null : BlindInvite._(link.ticket, link.pin, code);
  }

  static BlindInvite? fromFields(Object? ticket, Object? pin) {
    if (ticket is! String || pin is! String ||
        !_hex.hasMatch(ticket) || !_hex.hasMatch(pin)) {
      return null;
    }
    return BlindInvite._(ticket.toLowerCase(), pin.toLowerCase());
  }

  static BlindInvite? parse(String raw) {
    const prefix = 'openremote://blind?';
    final text = raw.trim();
    if (_digits.hasMatch(text)) return BlindInvite._('', '', text);
    if (text.startsWith(_share)) {
      final code = text.substring(_share.length);
      return code.length == 9 && _digits.hasMatch(code)
          ? BlindInvite._('', '', code) : null;
    }
    if (!text.startsWith(prefix)) return null;
    final parts = text.substring(prefix.length).split('&');
    if (parts.length != 2) return null;
    final fields = <String, String>{};
    for (final part in parts) {
      final split = part.split('=');
      if (split.length != 2) return null;
      fields[split.first] = split.last;
    }
    return fromFields(fields['ticket'], fields['pin']);
  }
}
