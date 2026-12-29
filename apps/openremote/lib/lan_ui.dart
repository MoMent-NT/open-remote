// SPDX-License-Identifier: GPL-3.0-only
// OpenRemote original portions only. Copyright (c) 2026 pepedd864.
// See LICENSE and NOTICE (GPLv3 section 7(b) attribution). No warranty.
// Third-party materials retain their own licenses. See THIRD_PARTY.md.

import 'dart:async';

import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';
import 'package:openremote_native/openremote_native.dart' show ORRemote;
import 'package:openremote_ui/openremote_ui.dart';

import 'blind_pairing.dart' show BlindInvite, BlindSharePermissions;

import 'chrome.dart' show ToolbarActions;
import 'incoming.dart' show rootNavigatorKey;
import 'lan_directory.dart';
import 'macos_app.dart';
import 'mock.dart';
import 'pages/controlled.dart' show platformOf;
import 'pages/qr_approval.dart' show canScanQr, openQrScanner;
import 'qr_pairing_code.dart' show isPublicPairingAddress, maxQrPairingAddresses;
import 'session_window.dart' show openSharedSession;
import 'state.dart';
import 'strings.dart';

Future<bool> _confirm(
  BuildContext context,
  String title,
  String text,
  String action, {
  bool danger = false,
}) async {
  final s = S.of(context);
  return await showOUDialog<bool>(
        context,
        builder: (ctx) => ORDialog(
          title: title,
          width: 420,
          closeTooltip: s.cancel,
          actions: [
            ORButton(
              label: s.cancel,
              variant: ORButtonVariant.secondary,
              onPressed: () => Navigator.pop(ctx, false),
            ),
            ORButton(
              label: action,
              variant: danger
                  ? ORButtonVariant.danger
                  : ORButtonVariant.primary,
              onPressed: () => Navigator.pop(ctx, true),
            ),
          ],
          child: Text(text, style: ctx.or.text.body),
        ),
      ) ??
      false;
}

Future<bool> confirmAccountExit(BuildContext context, AppState g) async {
  if (!g.supportsLan || g.lan.paired.isEmpty) return true;
  final s = S.of(context);
  final kept = g.lan.paired.values
      .where((p) => p.desktop)
      .map((p) => p.alias ?? p.name)
      .toList();
  final names = kept.take(3).join('、') + (kept.length > 3 ? '…' : '');
  return _confirm(
    context,
    s.signOut,
    s.lanExit(names),
    s.signOut,
    danger: true,
  );
}

void installLanDialogs(AppState state) {
  final lan = state.lan;
  var conflictPromptScheduled = false;
  var conflictDialogOpen = false;
  var reopenConflictDialog = false;
  String? repairingConflictId;
  void showConflicts({bool queueIfOpen = false}) {
    if (conflictDialogOpen) {
      if (queueIfOpen) reopenConflictDialog = true;
      return;
    }
    if (conflictPromptScheduled) return;
    conflictPromptScheduled = true;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      conflictPromptScheduled = false;
      final context = rootNavigatorKey.currentContext;
      if (context == null || lan.conflictedPairs.isEmpty || conflictDialogOpen) {
        return;
      }
      conflictDialogOpen = true;
      reopenConflictDialog = false;
      repairingConflictId = null;
      unawaited(
        showOUDialog<void>(
          context,
          builder: (_) => _PairConflictDialog(
            state: state,
            onPairStarted: (id) => repairingConflictId = id,
          ),
        ).whenComplete(() {
          conflictDialogOpen = false;
          if (reopenConflictDialog) {
            reopenConflictDialog = false;
            if (lan.conflictedPairs.isNotEmpty) showConflicts();
          }
        }),
      );
    });
    WidgetsBinding.instance.scheduleFrame();
  }
  state.addListener(() {
    final activeConflictId = repairingConflictId;
    if (activeConflictId == null) return;
    if (!lan.conflictedPairs.containsKey(activeConflictId) ||
        (lan.pairing == null && lan.connecting.isEmpty)) {
      repairingConflictId = null;
    }
  });
  lan.pairingFailed = ([reason]) {
    final context = rootNavigatorKey.currentState?.overlay?.context;
    if (context != null) {
      final s = S.of(context);
      showOUToast(
        context,
        lan.identityUnavailable ? s.lanKeyUnavailable : s.lanFailureFor(reason),
      );
    }
    final failedConflictId = repairingConflictId;
    repairingConflictId = null;
    if (failedConflictId != null &&
        lan.conflictedPairs.containsKey(failedConflictId)) {
      showConflicts(queueIfOpen: true);
    }
  };
  lan.pairConflictsDetected = (_) => showConflicts();
  if (lan.conflictedPairs.isNotEmpty) showConflicts();
  lan.shared = (peer, token) {
    final context = rootNavigatorKey.currentState?.overlay?.context;
    if (context != null) unawaited(openSharedSession(context, peer, token));
  };
  lan.confirm = (peer, code, incoming) async {
    final temporary = lan.confirmingShare;
    final sharePerms = temporary ? lan.confirmingSharePermissions : null;
    final nav = rootNavigatorKey.currentState;
    if (nav == null) return false;
    if (incoming && MacApp.supported) unawaited(MacApp.showIncomingRequest());
    final s = S.of(nav.context);
    Route<bool>? route;
    void close() {
      final r = route;
      if (r != null && r.isActive) nav.removeRoute(r, false);
    }

    lan.dismiss = close;
    try {
      return await showOUDialog<bool>(
            nav.context,
            builder: (ctx) {
              route = ModalRoute.of<bool>(ctx);
              return ORDialog(
                title: temporary ? s.blindShare : s.lanCompare,
                width: temporary ? 460 : 420,
                closeTooltip: s.deny,
                actions: [
                  ORButton(
                    label: s.deny,
                    variant: ORButtonVariant.secondary,
                    onPressed: () => Navigator.pop(ctx, false),
                  ),
                  ORButton(
                    label: temporary ? s.blindShareMatch : s.lanMatch,
                    onPressed: () => Navigator.pop(ctx, true),
                  ),
                ],
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Text(
                      peer.name,
                      style: ctx.or.text.title,
                      textAlign: TextAlign.center,
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                    ),
                    const SizedBox(height: ORSpace.sm),
                    Text(
                      temporary ? s.blindCompare : s.lanVerify,
                      style: ctx.or.text.body,
                      textAlign: TextAlign.center,
                    ),
                    const SizedBox(height: ORSpace.xl),
                    Text(
                      '${code.substring(0, 3)} ${code.substring(3)}',
                      style: ctx.or.text.headline.copyWith(
                        fontSize: 30,
                        letterSpacing: 4,
                      ),
                    ),
                    const SizedBox(height: ORSpace.lg),
                    if (temporary)
                      _BlindShareScopeSummary(
                        permissions: sharePerms,
                        incoming: incoming,
                      )
                    else ...[
                    Text(
                      state.requireApproval ? s.lanPairApprovalHint : s.lanPairHint,
                      style: ctx.or.text.caption.copyWith(
                        color: ctx.or.colors.textPrimary,
                      ),
                      textAlign: TextAlign.center,
                    ),
                    Text(
                      state.requireApproval ? s.lanToolsApprovalHint : s.lanToolsHint,
                      style: ctx.or.text.caption.copyWith(
                        color: ctx.or.colors.textPrimary,
                      ),
                      textAlign: TextAlign.center,
                    ),
                    Text(
                      lan.blindEnabled ? s.blindLanOnly : s.lanSharingHint,
                      style: ctx.or.text.caption.copyWith(
                        color: ctx.or.colors.textSecondary,
                      ),
                      textAlign: TextAlign.center,
                    ),
                    if (lan.blindEnabled)
                      Text(
                        s.blindPermissions,
                        style: ctx.or.text.caption,
                        textAlign: TextAlign.center,
                      ),
                    ],
                  ],
                ),
              );
            },
          ) ??
          false;
    } finally {
      if (lan.dismiss == close) lan.dismiss = null;
    }
  };
}

/// The same switch in the pairing list and in Settings.
class LanPublicRow extends StatelessWidget {
  const LanPublicRow(this.lan, {super.key, this.icon});
  final LanDirectory lan;
  final IconData? icon;

  Future<void> _change(BuildContext context, bool value) async {
    final s = S.of(context);
    if ((value || lan.paired.isNotEmpty) &&
        !await _confirm(
          context,
          s.lanPublic,
          value ? s.lanPublicWarning : s.lanPublicOff,
          value ? s.turnOn : s.turnOff,
          danger: value,
        )) {
      return;
    }
    lan.setAllowPublic(value);
  }

  @override
  Widget build(BuildContext context) {
    final s = S.of(context);
    return ORListRow(
      icon: icon,
      plainIcon: icon != null,
      title: s.lanPublic,
      subtitle: s.lanPublicHint,
      trailing: ORSwitch(
        value: lan.allowPublic,
        onChanged: lan.ready
            ? (value) => unawaited(_change(context, value))
            : null,
      ),
    );
  }
}

class BlindSettingsRow extends StatelessWidget {
  const BlindSettingsRow(this.lan, {super.key, this.icon});
  final LanDirectory lan;
  final IconData? icon;

  Future<void> _change(BuildContext context, bool value) async {
    if (await lan.setBlindEnabled(value)) return;
    if (context.mounted) showOUToast(context, S.of(context).saveFailed);
  }

  @override
  Widget build(BuildContext context) {
    final s = S.of(context);
    final count = lan.paired.values.where((p) => p.blindOnline).length;
    return ORListRow(
      icon: icon,
      plainIcon: icon != null,
      title: s.blindTitle,
      subtitle: !lan.blindEnabled
          ? s.blindOff
          : !lan.ready || lan.blindError == 'unavailable'
          ? s.blindUnavailable
          : s.blindStatus(count),
      trailing: ORSwitch(
        value: lan.blindEnabled,
        onChanged: (value) => unawaited(_change(context, value)),
      ),
    );
  }
}

Future<void> _showBlindInvite(BuildContext context, LanDirectory lan, {bool temporary = false}) async {
  if (!lan.showBlindInvite(true, temporary: temporary)) return;
  try {
    await _untilPaired(
      context,
      builder: (ctx) {
        final s = S.of(ctx), invite = lan.blindInvite;
        return ORDialog(
          title: temporary ? s.blindShare : s.blindInvite,
          closeTooltip: s.close,
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              if (invite != null) ...[
                ORQrPlaceholder(
                  size: 208,
                  data: invite.link,
                  expired: false,
                  expiredLabel: s.refresh,
                ),
                const SizedBox(height: ORSpace.md),
                SelectableText(invite.code, style: ctx.or.text.headline.copyWith(letterSpacing: 3)),
                const SizedBox(height: ORSpace.sm),
                Text(temporary ? s.blindShareHint : s.blindInviteHint, style: ctx.or.text.body),
                if (temporary) ...[
                  const SizedBox(height: ORSpace.xs),
                  _BlindShareScopeSummary(
                    permissions: lan.sharePermissions,
                    incoming: true,
                  ),
                ],
                const SizedBox(height: ORSpace.md),
                _CopyLink(invite.copyText, label: temporary ? s.blindCopyShare : null),
              ] else if (lan.blindInviting)
                const ORLoading(size: 20)
              else if (lan.blindError case final reason?)
                Text(s.lanFailureFor(reason), style: ctx.or.text.body)
              else if (!lan.canInviteBlind || !lan.ready)
                Text(s.blindUnavailable, style: ctx.or.text.body),
            ],
          ),
        );
      },
    );
  } finally {
    lan.showBlindInvite(false);
  }
}

String _normalizeBlindCodeInput(String raw) {
  final trimmed = raw.trim();
  if (RegExp(r'^[0-9\s]+$').hasMatch(trimmed)) {
    return trimmed.replaceAll(RegExp(r'\s+'), '');
  }
  return trimmed;
}

String _formatShareCode(String code) => code.length == 9
    ? '${code.substring(0, 3)} ${code.substring(3, 6)} ${code.substring(6)}'
    : code;

class _BlindShareScopeSummary extends StatelessWidget {
  const _BlindShareScopeSummary({
    required this.permissions,
    required this.incoming,
  });

  final BlindSharePermissions? permissions;
  final bool incoming;

  @override
  Widget build(BuildContext context) {
    final s = S.of(context);
    final t = context.or.text;
    final c = context.or.colors;
    final perms = permissions;
    if (perms == null) {
      return Text(
        s.blindShareConfirmUnknown,
        style: t.body,
        textAlign: TextAlign.center,
      );
    }
    final items = <(String, bool)>[
      (s.blindPermClipboard, perms.clipboard),
      (s.blindPermAudio, perms.audio),
      (s.blindPermFiles, perms.files),
      (s.blindPermMicrophone, perms.microphone),
      (s.blindPermGamepad, perms.gamepad),
    ];
    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Text(
          s.blindShareConfirmIntro,
          style: t.caption.copyWith(color: c.textSecondary),
          textAlign: TextAlign.center,
        ),
        const SizedBox(height: ORSpace.sm),
        Container(
          padding: const EdgeInsets.symmetric(
            horizontal: ORSpace.md,
            vertical: ORSpace.sm,
          ),
          decoration: BoxDecoration(
            color: c.surfaceMuted,
            borderRadius: BorderRadius.circular(ORRadius.md),
          ),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              for (final (label, allowed) in items)
                Padding(
                  padding: const EdgeInsets.symmetric(vertical: 2),
                  child: Row(
                    children: [
                      Expanded(child: Text(label, style: t.body)),
                      Text(
                        allowed
                            ? s.blindSharePermAllowed
                            : s.blindSharePermDenied,
                        style: t.caption.copyWith(
                          color: allowed ? c.online : c.textSecondary,
                          fontWeight: FontWeight.w600,
                        ),
                      ),
                    ],
                  ),
                ),
            ],
          ),
        ),
        if (!incoming) ...[
          const SizedBox(height: ORSpace.xs),
          Text(
            s.blindShareConfirmHostSelected,
            style: t.caption.copyWith(color: c.textSecondary),
            textAlign: TextAlign.center,
          ),
        ],
      ],
    );
  }
}

String _sharePermissionSummary(S s, BlindSharePermissions perms) {
  final items = <String>[
    if (perms.clipboard) s.blindPermClipboard,
    if (perms.audio) s.blindPermAudio,
    if (perms.files) s.blindPermFiles,
    if (perms.microphone) s.blindPermMicrophone,
    if (perms.gamepad) s.blindPermGamepad,
  ];
  return items.isEmpty
      ? s.blindShareAllowedNone
      : s.blindShareAllowedSummary(items.join('、'));
}

Future<void> _showSharePermissionsPopover(BuildContext anchor) =>
    showOUPopover<void>(
      anchor,
      alignRight: true,
      builder: (_) => const ORPopoverCard(
        width: 264,
        child: _SharePermissionsPopover(),
      ),
    );

class _SharePermissionsPopover extends StatelessWidget {
  const _SharePermissionsPopover();

  @override
  Widget build(BuildContext context) {
    final s = S.of(context);
    final t = context.or.text;
    final c = context.or.colors;
    final lan = AppScope.of(context).lan;
    final perms = lan.sharePermissions;

    Widget row(String label, bool value, ValueChanged<bool> onChanged) =>
        ORPressable(
          onTap: () => onChanged(!value),
          semanticLabel: label,
          builder: (context, _) => Padding(
            padding: const EdgeInsets.symmetric(vertical: ORSpace.xs + 2),
            child: Row(
              children: [
                SizedBox(
                  width: 24,
                  height: 24,
                  child: ORCheckbox(value: value, onChanged: onChanged),
                ),
                const SizedBox(width: ORSpace.sm),
                Expanded(child: Text(label, style: t.body)),
              ],
            ),
          ),
        );

    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Text(s.blindShareManagePermissions, style: t.title),
        const SizedBox(height: ORSpace.xs),
        Text(
          s.blindSharePermissionsHint,
          style: t.caption.copyWith(color: c.textSecondary),
        ),
        const Padding(
          padding: EdgeInsets.symmetric(vertical: ORSpace.sm),
          child: ORDivider(),
        ),
        row(
          s.blindPermClipboard,
          perms.clipboard,
          (v) => unawaited(lan.setSharePermissions(perms.copyWith(clipboard: v))),
        ),
        row(
          s.blindPermAudio,
          perms.audio,
          (v) => unawaited(lan.setSharePermissions(perms.copyWith(audio: v))),
        ),
        row(
          s.blindPermFiles,
          perms.files,
          (v) => unawaited(lan.setSharePermissions(perms.copyWith(files: v))),
        ),
        row(
          s.blindPermMicrophone,
          perms.microphone,
          (v) =>
              unawaited(lan.setSharePermissions(perms.copyWith(microphone: v))),
        ),
        row(
          s.blindPermGamepad,
          perms.gamepad,
          (v) => unawaited(lan.setSharePermissions(perms.copyWith(gamepad: v))),
        ),
      ],
    );
  }
}

/// 「跨网连接 → 无账号跨网连接」卡片内容，桌面与手机共用。
class _BlindAccountlessCards extends StatefulWidget {
  const _BlindAccountlessCards();

  @override
  State<_BlindAccountlessCards> createState() => _BlindAccountlessCardsState();
}

class _BlindAccountlessCardsState extends State<_BlindAccountlessCards> {
  final _bindController = TextEditingController();
  String? _bindError;
  bool _submitting = false;

  @override
  void dispose() {
    _bindController.dispose();
    super.dispose();
  }

  Future<void> _openInvite() async {
    final lan = AppScope.of(context).lan;
    if (!lan.blindEnabled) {
      final ok = await lan.setBlindEnabled(true);
      if (!mounted || !ok) return;
    }
    if (lan.blindInviting && lan.question == null) {
      lan.showBlindInvite(false);
    }
    if (!mounted) return;
    await _showBlindInvite(context, lan, temporary: false);
  }

  Future<void> _submitBind() async {
    if (_submitting) return;
    final s = S.of(context);
    final lan = AppScope.of(context).lan;
    final normalized = _normalizeBlindCodeInput(_bindController.text);
    final invitation = BlindInvite.parse(normalized);
    if (invitation != null && invitation.temporary) {
      setState(() => _bindError = s.blindBindOnlyError);
      return;
    }
    if (invitation == null) {
      setState(() => _bindError = s.blindBindInvalid);
      return;
    }
    _submitting = true;
    try {
      if (!lan.blindEnabled) {
        final ok = await lan.setBlindEnabled(true);
        if (!mounted) return;
        if (!ok) {
          setState(() => _bindError = s.blindUnavailable);
          return;
        }
      }
      if (lan.blindInviting && lan.question == null) {
        lan.showBlindInvite(false);
      }
      if (!lan.pairBlind(normalized, temporary: false)) {
        if (mounted) {
          setState(
            () => _bindError = !lan.ready
                ? s.blindUnavailable
                : s.blindBindInvalid,
          );
        }
        return;
      }
      if (mounted) {
        _bindController.clear();
        setState(() => _bindError = null);
      }
    } finally {
      _submitting = false;
    }
  }

  @override
  Widget build(BuildContext context) {
    final s = S.of(context);
    final m = context.or.metrics;
    final t = context.or.text;
    final c = context.or.colors;
    final lan = AppScope.of(context).lan;
    final cardPadding = m.isPhone
        ? const EdgeInsets.all(ORSpace.lg)
        : const EdgeInsets.all(ORSpace.xl);
    final cardGap = m.isPhone ? ORSpace.lg : ORSpace.xl;
    final canCreate =
        ORRemote.supported &&
        lan.ready &&
        lan.visible &&
        lan.pairing == null &&
        lan.connecting.isEmpty &&
        lan.question == null;
    final canBind =
        lan.ready && lan.pairing == null && lan.connecting.isEmpty;

    final createCard = ORCard(
      padding: cardPadding,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Text(s.blindInvite, style: t.title),
          if (!ORRemote.supported) ...[
            const Padding(
              padding: EdgeInsets.symmetric(vertical: ORSpace.lg),
              child: ORDivider(),
            ),
            Text(s.blindInviteHostUnsupported, style: t.label),
          ] else ...[
            const SizedBox(height: ORSpace.xs),
            Text(s.blindInviteCardHint, style: t.label),
            const Padding(
              padding: EdgeInsets.symmetric(vertical: ORSpace.lg),
              child: ORDivider(),
            ),
            Align(
              alignment: Alignment.centerLeft,
              child: ORButton(
                label: s.blindInvite,
                icon: Icons.link,
                onPressed: canCreate ? () => unawaited(_openInvite()) : null,
              ),
            ),
          ],
        ],
      ),
    );

    final bindField = ORTextField(
      controller: _bindController,
      keyboardType: TextInputType.text,
      placeholder: s.blindBindCode,
      prefixIcon: Icons.link,
      onChanged: (_) {
        if (_bindError != null) setState(() => _bindError = null);
      },
      onSubmitted: (_) => unawaited(_submitBind()),
    );
    final bindButton = ORButton(
      label: lan.blindPairing && !lan.confirmingShare
          ? s.lanPairing
          : s.blindBindAction,
      expand: m.isPhone,
      onPressed: canBind ? () => unawaited(_submitBind()) : null,
    );

    final bindCard = ORCard(
      padding: cardPadding,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Row(
            children: [
              Expanded(child: Text(s.blindBindTitle, style: t.title)),
              if (canScanQr)
                ORIconButton(
                  icon: ORIcons.scan,
                  tooltip: s.scanQr,
                  onPressed: () => openQrScanner(context),
                ),
            ],
          ),
          const SizedBox(height: ORSpace.xs),
          Text(s.blindBindHint, style: t.label),
          const Padding(
            padding: EdgeInsets.symmetric(vertical: ORSpace.lg),
            child: ORDivider(),
          ),
          if (m.isPhone)
            Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                bindField,
                const SizedBox(height: ORSpace.md),
                bindButton,
              ],
            )
          else
            Row(
              children: [
                Expanded(child: bindField),
                const SizedBox(width: ORSpace.md),
                bindButton,
              ],
            ),
          if (_bindError case final error?) ...[
            const SizedBox(height: ORSpace.sm),
            Text(error, style: t.caption.copyWith(color: c.danger)),
          ],
        ],
      ),
    );

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        createCard,
        SizedBox(height: cardGap),
        bindCard,
      ],
    );
  }
}

/// 桌面侧栏「跨网连接 → 无账号跨网连接」页面。
class BlindPage extends StatelessWidget {
  const BlindPage({super.key});

  @override
  Widget build(BuildContext context) {
    final s = S.of(context);
    final m = context.or.metrics;
    final t = context.or.text;
    return ColoredBox(
      color: context.or.pageBackground,
      child: Column(
        children: [
          ORTopBar(
            title: Text(s.blindTitle, style: t.headline),
            actions: const [ToolbarActions()],
          ),
          Expanded(
            child: ListView(
              padding: EdgeInsets.fromLTRB(
                m.pagePadding,
                m.pagePadding,
                m.pagePadding,
                120,
              ),
              children: [
                Center(
                  child: ConstrainedBox(
                    constraints: const BoxConstraints(maxWidth: 980),
                    child: const _BlindAccountlessCards(),
                  ),
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }
}

/// 「跨网连接 → 远程协助」卡片内容，桌面与手机共用。
class _BlindAssistCards extends StatefulWidget {
  const _BlindAssistCards();

  @override
  State<_BlindAssistCards> createState() => _BlindAssistCardsState();
}

class _BlindAssistCardsState extends State<_BlindAssistCards> {
  final _partnerCode = TextEditingController();
  LanDirectory? _lan;
  bool _reveal = false;
  bool _copied = false;
  Timer? _copiedTimer;
  String? _partnerError;
  bool _autoRequested = false;
  bool _ensureScheduled = false;
  bool _submitting = false;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _lan = AppScope.of(context).lan;
    _scheduleEnsureShareCode();
  }

  @override
  void dispose() {
    _lan?.cancelIdleTemporaryInvite();
    _copiedTimer?.cancel();
    _partnerCode.dispose();
    super.dispose();
  }

  void _scheduleEnsureShareCode() {
    if (_autoRequested || _ensureScheduled || !ORRemote.supported) return;
    _ensureScheduled = true;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _ensureScheduled = false;
      if (!mounted) return;
      unawaited(_ensureShareCode());
    });
  }

  Future<void> _ensureShareCode() async {
    if (!mounted || _autoRequested || !ORRemote.supported) return;
    final lan = AppScope.of(context).lan;
    // 仅在用户已开启长期跨网连接时自动准备临时共享码，绝不改写长期开关。
    if (!lan.blindEnabled || !lan.ready || !lan.visible) return;
    if (lan.blindInviting && lan.blindInvite?.temporary == true) {
      _autoRequested = true;
      return;
    }
    if (lan.pairing != null || lan.connecting.isNotEmpty || lan.blindInviting) {
      return;
    }
    _autoRequested = true;
    if (lan.canInviteAssist &&
        !lan.blindInviting &&
        lan.pairing == null &&
        lan.connecting.isEmpty) {
      lan.showBlindInvite(true, temporary: true);
    }
  }

  Future<void> _refreshShareCode() async {
    final lan = AppScope.of(context).lan;
    if (lan.blindInviting && lan.question == null) {
      lan.showBlindInvite(false);
    }
    _autoRequested = true;
    if (lan.canInviteAssist &&
        lan.pairing == null &&
        lan.connecting.isEmpty) {
      lan.showBlindInvite(true, temporary: true);
    }
  }

  Future<void> _copyShareCode(String code) async {
    await Clipboard.setData(ClipboardData(text: code));
    _copiedTimer?.cancel();
    if (!mounted) return;
    setState(() => _copied = true);
    _copiedTimer = Timer(const Duration(seconds: 2), () {
      if (mounted) setState(() => _copied = false);
    });
  }

  Future<void> _connectPartner() async {
    if (_submitting) return;
    final s = S.of(context);
    final lan = AppScope.of(context).lan;
    final normalized = _normalizeBlindCodeInput(_partnerCode.text);
    final invitation = BlindInvite.parse(normalized);
    if (invitation == null || !invitation.temporary) {
      setState(() => _partnerError = s.blindAssistOnlyError);
      return;
    }
    _submitting = true;
    try {
      if (lan.blindInviting && lan.question == null) {
        lan.showBlindInvite(false);
      }
      if (!lan.pairBlind(normalized, temporary: true)) {
        if (mounted) {
          setState(
            () => _partnerError = !lan.ready
                ? s.blindUnavailable
                : s.blindAssistOnlyError,
          );
        }
        return;
      }
      if (mounted) {
        _partnerCode.clear();
        setState(() => _partnerError = null);
      }
    } finally {
      _submitting = false;
    }
  }

  @override
  Widget build(BuildContext context) {
    final s = S.of(context);
    final m = context.or.metrics;
    final t = context.or.text;
    final c = context.or.colors;
    final lan = AppScope.of(context).lan;
    final cardPadding = m.isPhone
        ? const EdgeInsets.all(ORSpace.lg)
        : const EdgeInsets.all(ORSpace.xl);
    final cardGap = m.isPhone ? ORSpace.lg : ORSpace.xl;
    final invite = lan.blindInvite;
    final shareCode = invite != null && invite.temporary ? invite.code : null;
    final generating = lan.blindInviting && lan.confirmingShare && shareCode == null;
    final codeDisplay = shareCode != null
        ? (_reveal ? _formatShareCode(shareCode) : '••• ••• •••')
        : generating
        ? '••• ••• •••'
        : '— — —';
    final canRefresh =
        ORRemote.supported &&
        lan.ready &&
        lan.visible &&
        lan.pairing == null &&
        lan.connecting.isEmpty &&
        lan.question == null;
    final canConnect =
        lan.ready && lan.pairing == null && lan.connecting.isEmpty;

    final thisDeviceCard = ORCard(
      padding: cardPadding,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Text(s.blindAssistThisDevice, style: t.title),
          const Padding(
            padding: EdgeInsets.symmetric(vertical: ORSpace.lg),
            child: ORDivider(),
          ),
          if (!ORRemote.supported)
            Text(s.blindAssistHostUnsupported, style: t.label)
          else ...[
            Wrap(
              crossAxisAlignment: WrapCrossAlignment.center,
              spacing: ORSpace.md,
              runSpacing: ORSpace.sm,
              children: [
                SelectableText(
                  codeDisplay,
                  style: t.display.copyWith(
                    fontSize: 32,
                    letterSpacing: 1,
                    fontFeatures: const [FontFeature.tabularFigures()],
                  ),
                ),
                ORIconButton(
                  icon: _reveal ? AppIcons.visibility : AppIcons.visibilityOff,
                  tooltip: _reveal ? s.hideCode : s.showCode,
                  onPressed: shareCode == null
                      ? null
                      : () => setState(() => _reveal = !_reveal),
                ),
                ORIconButton(
                  icon: AppIcons.refresh,
                  tooltip: s.blindAssistRefreshCode,
                  onPressed: canRefresh
                      ? () => unawaited(_refreshShareCode())
                      : null,
                ),
                Builder(
                  builder: (anchor) => ORIconButton(
                    key: const ValueKey('blind-assist-permissions-btn'),
                    icon: AppIcons.settings,
                    tooltip: s.blindShareManagePermissions,
                    onPressed: () => unawaited(
                      _showSharePermissionsPopover(anchor),
                    ),
                  ),
                ),
                ORButton(
                  label: _copied ? s.copied : s.blindAssistCopyCode,
                  icon: _copied ? AppIcons.check : AppIcons.copy,
                  variant: ORButtonVariant.secondary,
                  size: ORButtonSize.small,
                  onPressed: shareCode == null
                      ? null
                      : () => unawaited(_copyShareCode(shareCode)),
                ),
              ],
            ),
            const SizedBox(height: ORSpace.md),
            if (generating)
              Text(s.blindAssistGenerating, style: t.caption)
            else if (shareCode == null && lan.blindError != null)
              Text(
                s.lanFailureFor(lan.blindError),
                style: t.caption.copyWith(color: c.danger),
              )
            else if (shareCode == null && !lan.blindEnabled) ...[
              Text(
                s.blindAssistTempNetworkHint,
                style: t.caption.copyWith(color: c.textSecondary),
              ),
              const SizedBox(height: ORSpace.sm),
              Align(
                alignment: Alignment.centerLeft,
                child: ORButton(
                  label: s.blindAssistGenerateCode,
                  size: ORButtonSize.small,
                  onPressed: canRefresh
                      ? () => unawaited(_refreshShareCode())
                      : null,
                ),
              ),
            ]
            else if (shareCode == null)
              Text(s.blindAssistEmpty, style: t.caption)
            else
              Text(s.blindAssistCodeHint, style: t.caption),
            const SizedBox(height: ORSpace.xs),
            Text(
              _sharePermissionSummary(s, lan.sharePermissions),
              style: t.caption.copyWith(color: c.textSecondary),
            ),
          ],
        ],
      ),
    );

    final partnerField = ORTextField(
      controller: _partnerCode,
      keyboardType: TextInputType.text,
      placeholder: s.blindAssistCodePlaceholder,
      prefixIcon: AppIcons.dialpad,
      onChanged: (_) {
        if (_partnerError != null) {
          setState(() => _partnerError = null);
        }
      },
      onSubmitted: (_) => unawaited(_connectPartner()),
    );
    final partnerButton = ORButton(
      label: lan.blindPairing && lan.confirmingShare
          ? s.lanPairing
          : s.connect,
      expand: m.isPhone,
      onPressed: canConnect
          ? () => unawaited(_connectPartner())
          : null,
    );

    final partnerCard = ORCard(
      padding: cardPadding,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Row(
            children: [
              Expanded(child: Text(s.blindAssistPartnerTitle, style: t.title)),
              if (canScanQr)
                ORIconButton(
                  icon: ORIcons.scan,
                  tooltip: s.scanQr,
                  onPressed: () => openQrScanner(context),
                ),
            ],
          ),
          const SizedBox(height: ORSpace.xs),
          Text(s.blindAssistPartnerHint, style: t.label),
          const Padding(
            padding: EdgeInsets.symmetric(vertical: ORSpace.lg),
            child: ORDivider(),
          ),
          if (m.isPhone)
            Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                partnerField,
                const SizedBox(height: ORSpace.md),
                partnerButton,
              ],
            )
          else
            Row(
              children: [
                Expanded(child: partnerField),
                const SizedBox(width: ORSpace.md),
                partnerButton,
              ],
            ),
          if (!lan.blindEnabled) ...[
            const SizedBox(height: ORSpace.sm),
            Text(
              s.blindAssistTempJoinHint,
              style: t.caption.copyWith(color: c.textSecondary),
            ),
          ],
          if (_partnerError case final error?) ...[
            const SizedBox(height: ORSpace.sm),
            Text(error, style: t.caption.copyWith(color: c.danger)),
          ],
        ],
      ),
    );

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        thisDeviceCard,
        SizedBox(height: cardGap),
        partnerCard,
      ],
    );
  }
}

/// 桌面侧栏「跨网连接 → 远程协助」页面。
class BlindAssistPage extends StatelessWidget {
  const BlindAssistPage({super.key});

  @override
  Widget build(BuildContext context) {
    final s = S.of(context);
    final m = context.or.metrics;
    final t = context.or.text;
    return ColoredBox(
      color: context.or.pageBackground,
      child: Column(
        children: [
          ORTopBar(
            title: Text(s.assist, style: t.headline),
            actions: const [ToolbarActions()],
          ),
          Expanded(
            child: ListView(
              padding: EdgeInsets.fromLTRB(
                m.pagePadding,
                m.pagePadding,
                m.pagePadding,
                120,
              ),
              children: [
                Center(
                  child: ConstrainedBox(
                    constraints: const BoxConstraints(maxWidth: 980),
                    child: const _BlindAssistCards(),
                  ),
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }
}

/// 打开手机端跨网连接页面，配对或共享完成后自动返回。
Future<void> openBlindCrossNet(BuildContext context) =>
    Navigator.of(context).push<void>(
      MaterialPageRoute<void>(
        builder: (ctx) => BlindTabPage(
          onBack: () => Navigator.pop(ctx),
          closeOnPaired: true,
        ),
      ),
    );

/// 手机端「跨网」标签页 / 独立页，拆分为「无账号跨网连接」和「远程协助」。
class BlindTabPage extends StatefulWidget {
  const BlindTabPage({super.key, this.onBack, this.closeOnPaired = false});
  final VoidCallback? onBack;
  final bool closeOnPaired;

  @override
  State<BlindTabPage> createState() => _BlindTabPageState();
}

class _BlindTabPageState extends State<BlindTabPage> {
  bool _assist = false;
  Set<String>? _initialPaired;
  int? _initialShares;

  @override
  Widget build(BuildContext context) {
    final s = S.of(context);
    final m = context.or.metrics;
    final c = context.or.colors;
    final lan = AppScope.of(context).lan;
    if (widget.closeOnPaired) {
      _initialPaired ??= lan.paired.keys.toSet();
      _initialShares ??= lan.shareCount;
      if (ModalRoute.isCurrentOf(context) == true &&
          (lan.shareCount != _initialShares ||
              lan.paired.keys.any((id) => !_initialPaired!.contains(id)))) {
        WidgetsBinding.instance.addPostFrameCallback((_) {
          if (mounted && ModalRoute.of(context)?.isCurrent == true) {
            Navigator.of(context).pop();
          }
        });
      }
    }
    final body = GestureDetector(
      behavior: HitTestBehavior.translucent,
      onTap: () => FocusScope.of(context).unfocus(),
      child: Center(
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 860),
          child: ListView(
            keyboardDismissBehavior: ScrollViewKeyboardDismissBehavior.onDrag,
            padding: EdgeInsets.fromLTRB(
              m.pagePadding,
              widget.onBack == null ? ORHeaderSize.homeInset : ORSpace.md,
              m.pagePadding,
              ORSpace.xl,
            ),
            children: [
              ORSegmented<bool>(
                segments: [
                  ORSegment(value: false, label: s.blindTitle),
                  ORSegment(value: true, label: s.assist),
                ],
                value: _assist,
                onChanged: (value) => setState(() => _assist = value),
              ),
              const SizedBox(height: ORSpace.lg),
              _assist
                  ? const _BlindAssistCards()
                  : const _BlindAccountlessCards(),
            ],
          ),
        ),
      ),
    );
    if (widget.onBack != null) {
      return Scaffold(
        backgroundColor: c.background,
        appBar: ORTopBar(
          onBack: widget.onBack,
          backTooltip: s.back,
          title: Text(s.crossNetTitle),
        ),
        body: SafeArea(top: false, child: body),
      );
    }
    return ORHomePage(
      title: s.crossNetTitle,
      child: body,
    );
  }
}

class LanBadge extends StatelessWidget {
  const LanBadge(this.label, {super.key});
  final String label;
  @override
  Widget build(BuildContext context) => Container(
    padding: const EdgeInsets.symmetric(horizontal: 5, vertical: 2),
    decoration: BoxDecoration(
      color: context.or.colors.surfaceMuted,
      borderRadius: BorderRadius.circular(5),
    ),
    child: Text(
      label,
      style: context.or.text.caption.copyWith(
        fontSize: 11,
        color: context.or.colors.textSecondary,
      ),
    ),
  );
}

/// Keep the first-run sheet and a host's QR dialog open while the peer is
/// confirming. A failed or cancelled pairing must leave the list usable.
Future<void> _untilPaired(
  BuildContext context, {
  required WidgetBuilder builder,
  bool sheet = false,
}) {
  final known = AppScope.of(context).lan.paired.keys.toSet();
  final shares = AppScope.of(context).lan.shareCount;
  Widget content(BuildContext ctx) {
    final lan = AppScope.of(ctx).lan;
    if (ModalRoute.isCurrentOf(ctx) == true &&
        (lan.shareCount != shares || lan.paired.keys.any((id) => !known.contains(id)))) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (ctx.mounted && ModalRoute.of(ctx)?.isCurrent == true) {
          Navigator.of(ctx).pop();
        }
      });
    }
    return builder(ctx);
  }

  return sheet
      ? showOUSheet<void>(context, builder: content)
      : showOUDialog<void>(context, builder: content);
}

Future<void> showLanPairing(BuildContext context) {
  final s = S.of(context);
  final mobile = context.or.metrics.isMobileLayout;
  return _untilPaired(
    context,
    sheet: mobile,
    builder: (ctx) => mobile
        ? SingleChildScrollView(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              mainAxisSize: MainAxisSize.min,
              children: [
                Text(
                  s.lanPairTitle,
                  style: ctx.or.text.headline,
                  textAlign: TextAlign.center,
                ),
                const SizedBox(height: ORSpace.md),
                const _LanList(),
                const SizedBox(height: ORSpace.xs),
                ORButton(
                  label: s.close,
                  variant: ORButtonVariant.ghost,
                  expand: true,
                  onPressed: () => Navigator.pop(ctx),
                ),
              ],
            ),
          )
        : ORDialog(
            title: s.lanPairTitle,
            width: 480,
            closeTooltip: s.close,
            child: const _LanList(),
          ),
  );
}

/// The desktop sidebar opens this page once a device or account is present.
class LanPairingPage extends StatelessWidget {
  const LanPairingPage({super.key});

  @override
  Widget build(BuildContext context) {
    final s = S.of(context);
    return ColoredBox(
      color: context.or.pageBackground,
      child: Column(
        children: [
          ORTopBar(
            title: Text(s.lanPairTitle, style: context.or.text.headline),
            actions: const [ToolbarActions()],
          ),
          Expanded(
            child: ListView(
              padding: EdgeInsets.all(context.or.metrics.pagePadding),
              children: [
                Center(
                  child: ConstrainedBox(
                    constraints: const BoxConstraints(maxWidth: 860),
                    child: const _LanList(),
                  ),
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }
}

class _PairingServiceRow extends StatelessWidget {
  const _PairingServiceRow(this.lan);
  final LanDirectory lan;

  Future<void> _change(BuildContext context, bool enable) async {
    final s = S.of(context);
    if (!await _confirm(
      context,
      s.macPairingService,
      enable ? s.macPairingInstall : s.macPairingRestore,
      enable ? s.macPairingEnable : s.macPairingRestoreButton,
    )) {
      return;
    }
    final ok = await lan.setPairingService(enable, s.macPairingAdmin);
    if (context.mounted) {
      showOUToast(context, ok ? s.macPairingSaved : s.macPairingFailed);
    }
  }

  @override
  Widget build(BuildContext context) {
    final s = S.of(context);
    final enabled = lan.pairingServiceEnabled;
    return ORListRow(
      icon: Icons.verified_user_outlined,
      plainIcon: true,
      title: s.macPairingService,
      subtitle: enabled && lan.identityUnavailable
          ? s.macPairingUnavailable
          : enabled != lan.usingPairingService
          ? s.macPairingSaved
          : s.macPairingHint,
      trailing: lan.changingPairingService
          ? const ORLoading(size: 18)
          : ORSwitch(
              value: enabled,
              onChanged: enabled || lan.ready
                  ? (value) => unawaited(_change(context, value))
                  : null,
            ),
    );
  }
}

class _LanList extends StatelessWidget {
  const _LanList();

  @override
  Widget build(BuildContext context) {
    final g = AppScope.of(context);
    final s = S.of(context), lan = g.lan, peers = g.nearby;
    final recent = g.recentLan;
    final searching = lan.searching;
    final failed = lan.failed || lan.discoverFailed || lan.identityUnavailable;
    final info = lan.identityUnavailable
        ? s.lanKeyUnavailable
        : lan.failed
        ? s.lanFailure
        : lan.discoverFailed
        ? s.lanDiscoveryFailure
        : searching
        ? s.lanChoose
        : lan.ready
        ? s.lanEmpty
        : s.lanSearching;
    final text = context.or.text;
    final showCode =
        lan.ready &&
        lan.visible &&
        (lan.addresses.isNotEmpty || lan.publicAddresses.isNotEmpty);
    final connecting = lan.connecting, addressFailure = lan.addressFailure;
    final canPair = lan.ready && lan.pairing == null && connecting.isEmpty &&
        !lan.blindInviting;
    final mobile = context.or.metrics.isMobileLayout || canScanQr;
    final rows = <Widget>[
      if (lan.blindInviting)
        Padding(
          padding: const EdgeInsets.symmetric(
            horizontal: ORSpace.lg,
            vertical: ORSpace.sm,
          ),
          child: Row(
            children: [
              Expanded(
                child: Text(
                  s.lanInviteActiveNotice,
                  style: text.caption.copyWith(
                    color: context.or.colors.textSecondary,
                  ),
                ),
              ),
              const SizedBox(width: ORSpace.sm),
              ORButton(
                label: s.cancel,
                size: ORButtonSize.small,
                variant: ORButtonVariant.ghost,
                onPressed: () => lan.showBlindInvite(false),
              ),
            ],
          ),
        ),
      if (connecting.isNotEmpty)
        Padding(
          padding: const EdgeInsets.symmetric(
            horizontal: ORSpace.lg,
            vertical: ORSpace.sm,
          ),
          child: Row(
            children: [
              const ORLoading(size: 18),
              const SizedBox(width: ORSpace.md),
              Expanded(
                child: Text(s.lanConnecting(connecting), style: text.body),
              ),
              ORButton(
                label: s.cancel,
                size: ORButtonSize.small,
                variant: ORButtonVariant.ghost,
                onPressed: lan.cancelAddress,
              ),
            ],
          ),
        )
      else if (addressFailure != null)
        Padding(
          padding: const EdgeInsets.symmetric(
            horizontal: ORSpace.lg,
            vertical: ORSpace.sm,
          ),
          child: Row(
            children: [
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      s.lanConnectFailed(addressFailure.addresses),
                      style: text.body,
                    ),
                    Text(
                      s.lanFailureFor(addressFailure.reason),
                      style: text.label,
                    ),
                  ],
                ),
              ),
              ORButton(
                label: s.retry,
                size: ORButtonSize.small,
                variant: ORButtonVariant.ghost,
                onPressed: canPair
                    ? () {
                        if (!lan.retryAddress()) {
                          showOUToast(context, s.lanPublicNeedsCode);
                        }
                      }
                    : null,
              ),
            ],
          ),
        ),
      for (final p in peers)
        ORDeviceRow(
          name: p.name,
          platform: platformOf(p.platform),
          presence: ORPresence.online,
          subtitle: mobile ? null : s.platformLabel(p.platform),
          trailing: ORButton(
            label: lan.pairing == p.id ? s.lanPairing : s.lanPair,
            size: ORButtonSize.small,
            variant: mobile ? ORButtonVariant.ghost : ORButtonVariant.primary,
            onPressed: canPair ? () => lan.pair(p) : null,
          ),
        ),
      if (peers.isEmpty && connecting.isEmpty && addressFailure == null ||
          failed)
        Container(
          width: double.infinity,
          padding: const EdgeInsets.all(ORSpace.lg),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              if (!failed) ...[
                Icon(
                  Icons.lan_outlined,
                  color: context.or.colors.textSecondary,
                  size: 24,
                ),
                const SizedBox(height: ORSpace.sm),
              ],
              Text(
                info,
                style: !failed ? text.bodyStrong : text.label,
                textAlign: TextAlign.center,
              ),
              if (!failed) ...[
                const SizedBox(height: ORSpace.xs),
                Text(
                  s.lanSearchHint,
                  style: text.label,
                  textAlign: TextAlign.center,
                ),
                Text(
                  s.lanOverlayHint,
                  style: text.label,
                  textAlign: TextAlign.center,
                ),
              ],
            ],
          ),
        ),
    ];
    final recentRows = <Widget>[
      for (final p in recent)
        ORDeviceRow(
          name: p.alias ?? p.name,
          platform: platformOf(p.platform),
          presence: ORPresence.offline,
          subtitle: p.known.first,
          trailing: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              ORButton(
                label: s.lanPairAgain,
                size: ORButtonSize.small,
                variant: mobile
                    ? ORButtonVariant.ghost
                    : ORButtonVariant.secondary,
                onPressed: canPair
                    ? () {
                        if (!lan.pairAgain(p)) {
                          showOUToast(context, s.lanPublicNeedsCode);
                        }
                      }
                    : null,
              ),
              ORIconButton(
                icon: AppIcons.close,
                iconSize: 16,
                tooltip: s.lanRemoveRecent,
                onPressed: () => lan.removeRecent(p.id),
              ),
            ],
          ),
        ),
    ];
    List<Widget> group(List<Widget> rows) => mobile
        ? [
            for (var i = 0; i < rows.length; i++) ...[
              if (i > 0) const ORDivider(indent: 52),
              rows[i],
            ],
          ]
        : [ORListGroup(children: rows)];
    final actions = Row(
      mainAxisAlignment: MainAxisAlignment.center,
      children: [
        Flexible(
          flex: 2,
          child: ORButton(
            label: s.scanQr,
            icon: ORIcons.scan,
            variant: ORButtonVariant.ghost,
            onPressed: () => openQrScanner(context),
          ),
        ),
        const SizedBox(height: 16, child: ORDivider(vertical: true)),
        Flexible(
          flex: 4,
          child: ORButton(
            label: s.lanEnterAddress,
            icon: Icons.keyboard_outlined,
            variant: ORButtonVariant.ghost,
            onPressed: canPair ? () => showLanAddress(context, lan) : null,
          ),
        ),
      ],
    );
    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Row(
          children: [
            Expanded(
              child: Row(
                children: [
                  Flexible(child: Text(s.lanNearby, style: text.bodyStrong)),
                  if (peers.isNotEmpty) ...[
                    const SizedBox(width: ORSpace.xs),
                    Text('${peers.length}', style: text.label),
                  ],
                ],
              ),
            ),
            ORButton(
              label: searching ? s.lanSearchProgress : s.lanSearchAgain,
              loading: searching,
              icon: ORIcons.refresh,
              variant: ORButtonVariant.ghost,
              size: ORButtonSize.small,
              onPressed: lan.refresh,
            ),
          ],
        ),
        const SizedBox(height: ORSpace.sm),
        ...group(rows),
        if (peers.isNotEmpty && !failed) ...[
          const SizedBox(height: ORSpace.sm),
          Text(
            s.lanChoose,
            style: text.label,
            textAlign: mobile ? TextAlign.center : TextAlign.start,
          ),
        ],
        if (recentRows.isNotEmpty) ...[
          const SizedBox(height: ORSpace.lg),
          Text(s.lanRecent, style: text.bodyStrong),
          const SizedBox(height: ORSpace.sm),
          ...group(recentRows),
        ],
        if (canScanQr) ...[
          const SizedBox(height: ORSpace.sm),
          const ORDivider(),
          Padding(
            padding: const EdgeInsets.symmetric(vertical: ORSpace.xs),
            child: actions,
          ),
        ] else ...[
          const SizedBox(height: ORSpace.xl),
          Text(s.lanOtherMethods, style: text.bodyStrong),
          const SizedBox(height: ORSpace.md),
          ORListGroup(
            dividerIndent: context.or.metrics.isMobileLayout
                ? ORListRow.plainIconIndent
                : ORSpace.lg + 24 + ORSpace.md,
            children: [
              if (lan.visible)
                ORListRow(
                  icon: AppIcons.qrCode,
                  plainIcon: true,
                  title: s.lanPairOptions,
                  subtitle: showCode ? s.lanShowCodeHint : s.lanNoAddress,
                  showChevron: showCode,
                  onTap: showCode ? () => _showLanCode(context, lan) : null,
                ),
              ORListRow(
                icon: Icons.keyboard_outlined,
                plainIcon: true,
                title: s.lanEnterAddress,
                subtitle: s.lanAddressHint,
                showChevron: true,
                onTap: canPair ? () => showLanAddress(context, lan) : null,
              ),
              if (MacApp.supported &&
                  (lan.pairingServiceEnabled ||
                      (lan.serviceSupported && lan.paired.isNotEmpty)))
                _PairingServiceRow(lan),
              if (lan.visible || lan.allowPublic)
                LanPublicRow(lan, icon: Icons.public),
            ],
          ),
        ],
      ],
    );
  }
}

Future<void> _showLanCode(BuildContext context, LanDirectory lan) async {
  final s = S.of(context);
  lan.showCode(true);
  await _untilPaired(
    context,
    builder: (ctx) => Builder(
      builder: (ctx) {
        final ips = lan.addresses, invite = lan.invite;
        final visible =
            lan.ready && lan.visible && invite.addresses.isNotEmpty;
        return ORDialog(
          title: s.lanPairOptions,
          closeTooltip: s.close,
          width: 420,
          child: !visible
              ? Text(
                  lan.publicAddresses.isNotEmpty && !lan.allowPublic
                      ? s.lanPublicAvailable
                      : s.lanNoAddress,
                  style: ctx.or.text.label,
                )
              : Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    ORQrPlaceholder(
                      // A ticket makes the pattern denser.
                      size: invite.open ? 208 : 176,
                      data: invite.link,
                      expired: false,
                      expiredLabel: s.refresh,
                    ),
                    const SizedBox(height: ORSpace.md),
                    for (final ip in ips.take(maxQrPairingAddresses))
                      _PairingAddress(ip, key: ValueKey(ip)),
                    const SizedBox(height: ORSpace.sm),
                    if (!invite.open)
                      Text(s.lanShowCodeHint, style: ctx.or.text.label)
                    else ...[
                      _CopyLink(invite.link),
                      Text(
                        s.lanPublicCode,
                        style: ctx.or.text.label,
                        textAlign: TextAlign.center,
                      ),
                    ],
                  ],
                ),
        );
      },
    ),
  ).whenComplete(() => lan.showCode(false));
}

/// Shows for two seconds that [text] went to the clipboard.
mixin _CopyState<T extends StatefulWidget> on State<T> {
  Timer? _copied;
  String get text;

  @override
  void dispose() {
    _copied?.cancel();
    super.dispose();
  }

  Future<void> _copy() async {
    await Clipboard.setData(ClipboardData(text: text));
    if (!mounted) return;
    _copied?.cancel();
    setState(() {
      _copied = Timer(
        const Duration(seconds: 2),
        () => setState(() => _copied = null),
      );
    });
  }
}

class _CopyLink extends StatefulWidget {
  const _CopyLink(this.link, {this.label});
  final String? label;
  final String link;

  @override
  State<_CopyLink> createState() => _CopyLinkState();
}

class _CopyLinkState extends State<_CopyLink> with _CopyState {
  @override
  String get text => widget.link;

  @override
  Widget build(BuildContext context) {
    final s = S.of(context);
    return ORButton(
      label: _copied == null ? widget.label ?? s.lanCopyLink : s.copied,
      icon: _copied == null ? ORIcons.copy : AppIcons.check,
      variant: ORButtonVariant.ghost,
      onPressed: () => unawaited(_copy()),
    );
  }
}

class _PairingAddress extends StatefulWidget {
  const _PairingAddress(this.address, {super.key});
  final String address;

  @override
  State<_PairingAddress> createState() => _PairingAddressState();
}

class _PairingAddressState extends State<_PairingAddress> with _CopyState {
  @override
  String get text => widget.address;

  @override
  Widget build(BuildContext context) {
    final s = S.of(context);
    return Row(
      mainAxisAlignment: MainAxisAlignment.center,
      children: [
        Flexible(
          child: SelectableText(
            widget.address,
            style: context.or.text.bodyStrong,
          ),
        ),
        ORIconButton(
          icon: _copied == null ? ORIcons.copy : AppIcons.check,
          iconSize: 16,
          tooltip: _copied == null ? s.copyAddress : s.copied,
          onPressed: () => unawaited(_copy()),
        ),
      ],
    );
  }
}

Future<void> showLanAddress(BuildContext context, LanDirectory lan) {
  final s = S.of(context);
  String address = '';
  String? error;
  return showOUDialog<void>(
    context,
    builder: (ctx) => StatefulBuilder(
      builder: (ctx, update) {
        void submit() {
          if (!lan.ready || lan.pairing != null) {
            update(
              () => error = lan.pairing != null ? s.lanPairing : s.lanFailure,
            );
          } else if (!lan.addAddress(address)) {
            if (address.trim().startsWith('openremote://blind') ||
                address.trim().startsWith('openremote://share')) {
              update(() => error = lan.blindEnabled
                  ? s.blindInvalid : s.blindNeedsOrigin);
              return;
            }
            final public = isPublicPairingAddress(
              address.trim().split(':').first,
            );
            update(
              () => error = public ? s.lanPublicNeedsCode : s.lanInvalidAddress,
            );
          } else {
            Navigator.pop(ctx);
          }
        }

        return ORDialog(
          title: s.lanEnterAddress,
          width: 420,
          closeTooltip: s.cancel,
          actions: [
            ORButton(
              label: s.cancel,
              variant: ORButtonVariant.secondary,
              onPressed: () => Navigator.pop(ctx),
            ),
            ORButton(label: s.add, onPressed: submit),
          ],
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Text(s.lanAddressHint, style: ctx.or.text.label),
              const SizedBox(height: ORSpace.md),
              ORTextField(
                autofocus: true,
                placeholder: '192.168.1.10:52100',
                onChanged: (value) {
                  address = value;
                  if (error != null) update(() => error = null);
                },
                onSubmitted: (_) => submit(),
              ),
              if (error != null)
                Text(
                  error!,
                  style: ctx.or.text.caption.copyWith(
                    color: ctx.or.colors.danger,
                  ),
                ),
            ],
          ),
        );
      },
    ),
  );
}

/// The device page and dialog share one action. Keep it out of the specs and
/// return nothing when this device has no local pairing or discovery record.
Widget? lanDeviceAction(
  BuildContext context,
  MockDevice device, {
  bool phone = false,
}) {
  final g = AppScope.of(context);
  if (!g.supportsLan || device.isThis) return null;
  final lan = g.lan;
  final paired = lan.paired[device.id], nearby = lan.seen[device.id];
  if (paired == null && nearby == null) return null;

  final s = S.of(context);
  final revoked = paired != null && nearby != null &&
      !paired.trusted && !paired.blindOnline;
  final (label, hint) = paired == null
      ? (
          lan.pairing == device.id ? s.lanPairing : s.lanPairTitle,
          s.lanNotPaired,
        )
      : revoked
      ? (s.lanRemoveRevoked, s.lanPairRevoked)
      : lan.blindEnabled
      ? (s.lanForget, s.lanPaired)
      : (s.lanUnpair, g.loggedIn ? s.lanPaired : s.lanPairedHere);

  Future<void> unpair() async {
    final confirmed = await _confirm(
      context,
      label,
      revoked ? s.lanPairRevoked : s.lanForgetText(device.name),
      s.lanForget,
      danger: true,
    );
    if (!confirmed || !context.mounted || lan.paired[device.id] != paired) {
      return;
    }
    var result = await g.forgetLan(device.id);
    while (!result.localSaved) {
      if (!context.mounted) return;
      final retry = await _confirm(
        context,
        label,
        s.lanUnpairSaveFailed,
        s.retry,
        danger: true,
      );
      if (!retry) return;
      result = await g.forgetLan(device.id);
    }
    if (!context.mounted) return;
    if (!result.revokeSaved) {
      Navigator.pop(context);
      final overlay = rootNavigatorKey.currentState?.overlay?.context;
      if (overlay != null && overlay.mounted) {
        final retryNotify = await _confirm(
          overlay,
          label,
          s.lanUnpairNotifySaveFailed,
          s.retry,
        );
        if (retryNotify) {
          await lan.retryRevokeSave(device.id);
        }
      }
      return;
    }
    Navigator.pop(context);
  }

  return ORTooltip(
    message: hint,
    child: ORButton(
      label: label,
      variant: phone ? ORButtonVariant.ghost : ORButtonVariant.secondary,
      onPressed: paired != null
          ? unpair
          : lan.ready && lan.pairing == null && nearby?.address != null
          ? () => lan.pair(nearby!)
          : null,
    ),
  );
}

enum _ConflictFailureKind { barrierSave, localSave, cleanupSave }

class _PairConflictDialog extends StatefulWidget {
  const _PairConflictDialog({required this.state, this.onPairStarted});
  final AppState state;
  final void Function(String peerId)? onPairStarted;

  @override
  State<_PairConflictDialog> createState() => _PairConflictDialogState();
}

class _PairConflictDialogState extends State<_PairConflictDialog> {
  final _deferred = <String>{};
  final _failedPeers = <String, (LanPeer, _ConflictFailureKind)>{};
  String? _busyId;
  bool _closing = false;

  LanDirectory get _lan => widget.state.lan;

  String _peerLabel(LanPeer p) => p.alias ?? p.name;

  @override
  void initState() {
    super.initState();
    widget.state.addListener(_onStateChanged);
  }

  @override
  void dispose() {
    widget.state.removeListener(_onStateChanged);
    super.dispose();
  }

  void _onStateChanged() {
    if (!mounted) return;
    _failedPeers.removeWhere((id, _) => _lan.paired.containsKey(id));
    setState(() {});
    if (_busyId == null) _closeIfEmpty();
  }

  Map<String, LanPeer> get _visiblePeers => {
    for (final p in _lan.conflictedPairs.values)
      if (!_deferred.contains(p.id)) p.id: p,
    for (final entry in _failedPeers.entries)
      if (!_lan.paired.containsKey(entry.key) && !_deferred.contains(entry.key))
        entry.key: entry.value.$1,
  };

  void _closeIfEmpty() {
    if (mounted &&
        !_closing &&
        _visiblePeers.isEmpty &&
        ModalRoute.of(context)?.isCurrent == true) {
      _closing = true;
      Navigator.pop(context);
    }
  }

  void _defer(String id) {
    setState(() {
      _deferred.add(id);
      if (_failedPeers[id]?.$2 == _ConflictFailureKind.barrierSave) {
        _failedPeers.remove(id);
      }
    });
    _closeIfEmpty();
  }

  void _pairAgain(LanPeer peer) {
    final s = S.of(context);
    if (!_lan.ready) {
      showOUToast(context, s.lanConflictServiceNotReady);
      return;
    }
    if (_lan.blindInviting) {
      showOUToast(context, s.lanInviteActiveNotice);
      return;
    }
    if (_lan.pairing != null || _lan.connecting.isNotEmpty) {
      showOUToast(context, s.lanConflictPairingBusy);
      return;
    }
    final nearby = _lan.seen[peer.id];
    var started = false;
    if (nearby != null && nearby.address != null) {
      started = _lan.pair(nearby);
    } else if (peer.known.isNotEmpty) {
      started = _lan.pairAgain(peer);
    }
    if (started) {
      widget.onPairStarted?.call(peer.id);
      if (mounted && !_closing) {
        _closing = true;
        Navigator.pop(context);
      }
      return;
    }
    showOUToast(context, s.lanConflictPairNeedsCode(_peerLabel(peer)));
  }

  bool _stillRemovable(String id) =>
      !_lan.paired.containsKey(id) &&
      (_lan.conflictedPairs.containsKey(id) ||
          _lan.pendingUnpairSave.containsKey(id) ||
          _lan.pendingRevokeSave.containsKey(id));

  String _failureMessage(S s, _ConflictFailureKind kind) => switch (kind) {
    _ConflictFailureKind.barrierSave => s.lanConflictBarrierSaveFailed,
    _ConflictFailureKind.localSave => s.lanUnpairSaveFailed,
    _ConflictFailureKind.cleanupSave => s.lanConflictCleanupSaveFailed,
  };

  Future<void> _remove(LanPeer peer) async {
    final s = S.of(context);
    if (!_stillRemovable(peer.id)) {
      setState(() => _failedPeers.remove(peer.id));
      _closeIfEmpty();
      return;
    }
    final failed = _failedPeers[peer.id]?.$2;
    if (failed == null) {
      final confirmed = await _confirm(
        context,
        s.lanConflictRemoveTitle,
        s.lanConflictRemoveConfirm(_peerLabel(peer)),
        s.lanConflictRemove,
        danger: true,
      );
      if (!mounted) return;
      if (!confirmed) {
        _closeIfEmpty();
        return;
      }
      if (!_stillRemovable(peer.id)) {
        setState(() => _failedPeers.remove(peer.id));
        _closeIfEmpty();
        return;
      }
    }
    setState(() => _busyId = peer.id);
    try {
      var cleanupSaved = false;
      if (failed == _ConflictFailureKind.cleanupSave) {
        cleanupSaved = await _lan.retryRevokeSave(peer.id);
      } else {
        var result = await widget.state.forgetLan(
          peer.id,
          notifyPeer: false,
          conflictOnly: true,
        );
        while (!result.localSaved) {
          if (!mounted) return;
          if (_lan.paired.containsKey(peer.id)) {
            setState(() => _failedPeers.remove(peer.id));
            return;
          }
          final kind = result.conflictPreserved
              ? _ConflictFailureKind.barrierSave
              : _ConflictFailureKind.localSave;
          final retry = await _confirm(
            context,
            s.lanConflictRemoveTitle,
            _failureMessage(s, kind),
            s.retry,
            danger: true,
          );
          if (!mounted) return;
          if (_lan.paired.containsKey(peer.id)) {
            setState(() => _failedPeers.remove(peer.id));
            return;
          }
          if (!retry) {
            setState(() => _failedPeers[peer.id] = (peer, kind));
            return;
          }
          result = await widget.state.forgetLan(
            peer.id,
            notifyPeer: false,
            conflictOnly: true,
          );
        }
        cleanupSaved = result.revokeSaved;
      }
      while (!cleanupSaved) {
        if (!mounted) return;
        if (_lan.paired.containsKey(peer.id)) {
          setState(() => _failedPeers.remove(peer.id));
          return;
        }
        final retryCleanup = await _confirm(
          context,
          s.lanConflictRemoveTitle,
          s.lanConflictCleanupSaveFailed,
          s.retry,
          danger: true,
        );
        if (!mounted) return;
        if (_lan.paired.containsKey(peer.id)) {
          setState(() => _failedPeers.remove(peer.id));
          return;
        }
        if (!retryCleanup) {
          setState(
            () => _failedPeers[peer.id] = (peer, _ConflictFailureKind.cleanupSave),
          );
          return;
        }
        cleanupSaved = await _lan.retryRevokeSave(peer.id);
      }
      if (!mounted) return;
      setState(() => _failedPeers.remove(peer.id));
    } finally {
      if (mounted) {
        setState(() => _busyId = null);
        _closeIfEmpty();
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final s = S.of(context);
    final peers = _visiblePeers.values.toList();
    return PopScope(
      canPop: _busyId == null,
      child: ORDialog(
        title: s.lanPairAgain,
        width: 460,
        showClose: _busyId == null,
        closeTooltip: s.close,
        scrollBody: false,
        actions: [
          ORButton(
            label: s.lanConflictLater,
            variant: ORButtonVariant.secondary,
            onPressed: _busyId == null ? () => Navigator.pop(context) : null,
          ),
        ],
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Text(s.lanPairConflictSuspended, style: context.or.text.body),
            const SizedBox(height: 12),
            Flexible(
              child: SingleChildScrollView(
                primary: false,
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    for (final p in peers) ...[
                      Builder(
                        builder: (context) {
                          final failure = _failedPeers[p.id]?.$2;
                          final removalStarted =
                              failure != null &&
                              failure != _ConflictFailureKind.barrierSave;
                          return Container(
                            key: ValueKey('conflict-peer-${p.id}'),
                            padding: const EdgeInsets.all(12),
                            decoration: BoxDecoration(
                              color: context.or.colors.surfaceRaised,
                              borderRadius: BorderRadius.circular(10),
                              border: Border.all(
                                color: context.or.colors.border,
                              ),
                            ),
                            child: Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                Text(
                                  _peerLabel(p),
                                  style: context.or.text.body.copyWith(
                                    fontWeight: FontWeight.w600,
                                  ),
                                ),
                                if (failure != null) ...[
                                  const SizedBox(height: 6),
                                  Text(
                                    _failureMessage(s, failure),
                                    style: context.or.text.caption.copyWith(
                                      color: context.or.colors.danger,
                                    ),
                                  ),
                                ],
                                const SizedBox(height: 10),
                                Wrap(
                                  spacing: 8,
                                  runSpacing: 8,
                                  children: [
                                    ORButton(
                                      label: s.lanPairAgain,
                                      onPressed:
                                          _busyId == null && !removalStarted
                                          ? () => _pairAgain(p)
                                          : null,
                                    ),
                                    ORButton(
                                      label: failure != null
                                          ? s.retry
                                          : s.lanConflictRemove,
                                      variant: ORButtonVariant.secondary,
                                      onPressed: _busyId == null
                                          ? () => unawaited(_remove(p))
                                          : null,
                                    ),
                                    if (!removalStarted)
                                      ORButton(
                                        label: s.lanConflictLater,
                                        variant: ORButtonVariant.ghost,
                                        onPressed: _busyId == null
                                            ? () => _defer(p.id)
                                            : null,
                                      ),
                                  ],
                                ),
                              ],
                            ),
                          );
                        },
                      ),
                      const SizedBox(height: 8),
                    ],
                  ],
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }
}
