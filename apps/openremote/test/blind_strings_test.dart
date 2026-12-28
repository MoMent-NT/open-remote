// SPDX-License-Identifier: GPL-3.0-only
// OpenRemote original portions only. Copyright (c) 2026 pepedd864.
// See LICENSE and NOTICE (GPLv3 section 7(b) attribution). No warranty.
// Third-party materials retain their own licenses. See THIRD_PARTY.md.

import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:openremote_app/strings.dart';

/// 取出指定语言的文案表，用于核对新增文案的中英两版。
Future<S> _strings(WidgetTester tester, String language) async {
  late S strings;
  await tester.pumpWidget(
    Localizations(
      locale: Locale(language),
      delegates: const [DefaultWidgetsLocalizations.delegate],
      child: Builder(
        builder: (context) {
          strings = S.of(context);
          return const SizedBox.shrink();
        },
      ),
    ),
  );
  return strings;
}

void main() {
  testWidgets('跨网连接文案中英齐全', (tester) async {
    final zh = await _strings(tester, 'zh');
    final en = await _strings(tester, 'en');
    final entries = <String, String Function(S)>{
      'pairedDevice': (s) => s.pairedDevice,
      'blindRoute': (s) => s.blindRoute,
      'blindSession': (s) => s.blindSession,
      'blindReplace': (s) => s.blindReplace,
      'blindTitle': (s) => s.blindTitle,
      'crossNetTitle': (s) => s.crossNetTitle,
      'blindInviteCardHint': (s) => s.blindInviteCardHint,
      'blindInviteHostUnsupported': (s) => s.blindInviteHostUnsupported,
      'blindBindTitle': (s) => s.blindBindTitle,
      'blindBindHint': (s) => s.blindBindHint,
      'blindBindCode': (s) => s.blindBindCode,
      'blindBindAction': (s) => s.blindBindAction,
      'blindBindOnlyError': (s) => s.blindBindOnlyError,
      'blindBindInvalid': (s) => s.blindBindInvalid,
      'blindAssistThisDevice': (s) => s.blindAssistThisDevice,
      'blindAssistCodeHint': (s) => s.blindAssistCodeHint,
      'blindAssistGenerating': (s) => s.blindAssistGenerating,
      'blindAssistEmpty': (s) => s.blindAssistEmpty,
      'blindAssistHostUnsupported': (s) => s.blindAssistHostUnsupported,
      'blindAssistRefreshCode': (s) => s.blindAssistRefreshCode,
      'blindAssistGenerateCode': (s) => s.blindAssistGenerateCode,
      'blindAssistTempNetworkHint': (s) => s.blindAssistTempNetworkHint,
      'blindAssistTempJoinHint': (s) => s.blindAssistTempJoinHint,
      'blindAssistCopyCode': (s) => s.blindAssistCopyCode,
      'blindAssistPartnerTitle': (s) => s.blindAssistPartnerTitle,
      'blindAssistPartnerHint': (s) => s.blindAssistPartnerHint,
      'blindAssistCodePlaceholder': (s) => s.blindAssistCodePlaceholder,
      'blindAssistOnlyError': (s) => s.blindAssistOnlyError,
      'blindShareManagePermissions': (s) => s.blindShareManagePermissions,
      'blindSharePermissionsHint': (s) => s.blindSharePermissionsHint,
      'blindShareConfirmIntro': (s) => s.blindShareConfirmIntro,
      'blindShareConfirmUnknown': (s) => s.blindShareConfirmUnknown,
      'blindShareConfirmHostSelected': (s) => s.blindShareConfirmHostSelected,
      'blindSharePermAllowed': (s) => s.blindSharePermAllowed,
      'blindSharePermDenied': (s) => s.blindSharePermDenied,
      'blindShareSessionAllowed': (s) => s.blindShareSessionAllowed('A'),
      'blindShareSessionControlOnly': (s) => s.blindShareSessionControlOnly,
      'lanUnpairSaveFailed': (s) => s.lanUnpairSaveFailed,
      'lanUnpairNotifySaveFailed': (s) => s.lanUnpairNotifySaveFailed,
      'lanPairConflictSuspended': (s) => s.lanPairConflictSuspended,
      'lanInviteActiveNotice': (s) => s.lanInviteActiveNotice,
      'blindPermClipboard': (s) => s.blindPermClipboard,
      'blindPermAudio': (s) => s.blindPermAudio,
      'blindPermFiles': (s) => s.blindPermFiles,
      'blindPermMicrophone': (s) => s.blindPermMicrophone,
      'blindPermGamepad': (s) => s.blindPermGamepad,
      'blindShareAllowedSummary': (s) => s.blindShareAllowedSummary('A'),
      'blindShareAllowedNone': (s) => s.blindShareAllowedNone,
      'blindOff': (s) => s.blindOff,
      'blindStatus': (s) => s.blindStatus(2),
      'blindPermissions': (s) => s.blindPermissions,
      'blindLanOnly': (s) => s.blindLanOnly,
      'blindInvite': (s) => s.blindInvite,
      'blindShare': (s) => s.blindShare,
      'blindCopyShare': (s) => s.blindCopyShare,
      'blindCompare': (s) => s.blindCompare,
      'blindShareHint': (s) => s.blindShareHint,
      'blindShareScope': (s) => s.blindShareScope,
      'blindShareMatch': (s) => s.blindShareMatch,
      'blindCode': (s) => s.blindCode,
      'blindInviteHint': (s) => s.blindInviteHint,
      'blindJoin': (s) => s.blindJoin,
      'blindJoinHint': (s) => s.blindJoinHint,
      'blindNeedsOrigin': (s) => s.blindNeedsOrigin,
      'blindUnavailable': (s) => s.blindUnavailable,
      'blindExpired': (s) => s.blindExpired,
      'blindInvalid': (s) => s.blindInvalid,
      'lanWelcome': (s) => s.lanWelcome,
      'lanSignInHint': (s) => s.lanSignInHint,
      'lanHint': (s) => s.lanHint,
      'lanForgetText': (s) => s.lanForgetText('Host'),
      'lanExit': (s) => s.lanExit('Host'),
    };
    for (final entry in entries.entries) {
      final zhText = entry.value(zh), enText = entry.value(en);
      expect(zhText.trim(), isNotEmpty, reason: '中文为空：${entry.key}');
      expect(enText.trim(), isNotEmpty, reason: '英文为空：${entry.key}');
      expect(zhText, isNot(enText), reason: '中英相同：${entry.key}');
    }
    expect(zh.blindStatus(2), contains('2'));
    expect(en.blindStatus(2), contains('2'));
    expect(zh.lanForgetText('Host'), contains('Host'));
    expect(en.lanForgetText('Host'), contains('Host'));
    for (final reason in ['unavailable', 'expired', 'invalid', 'declined']) {
      expect(zh.lanFailureFor(reason).trim(), isNotEmpty, reason: reason);
      expect(en.lanFailureFor(reason).trim(), isNotEmpty, reason: reason);
    }
  });
}
