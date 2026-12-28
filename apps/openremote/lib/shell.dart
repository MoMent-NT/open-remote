// SPDX-License-Identifier: GPL-3.0-only
// OpenRemote original portions only. Copyright (c) 2026 pepedd864.
// See LICENSE and NOTICE (GPLv3 section 7(b) attribution). No warranty.
// Third-party materials retain their own licenses. See THIRD_PARTY.md.

import 'dart:async';

import 'package:flutter/foundation.dart' show defaultTargetPlatform;

import 'package:material_ui/material_ui.dart';
import 'package:openremote_native/openremote_native.dart';
import 'package:openremote_ui/openremote_ui.dart';

import 'awdl_notice.dart';
import 'chrome.dart';
import 'debug_env.dart';
import 'dialogs.dart';
import 'lan_ui.dart';
import 'mock.dart';
import 'pages/all_devices.dart';
import 'pages/assist.dart';
import 'pages/controlled.dart';
import 'pages/device_detail.dart';
import 'pages/device_info.dart';
import 'pages/device_list.dart';
import 'pages/favorites.dart';
import 'pages/landing.dart';
import 'pages/me.dart';
import 'pages/settings.dart';
import 'pages/video_settings.dart';
import 'pages/windows_general_settings.dart';
import 'pages/phone_session.dart';
import 'permissions.dart';
import 'session_window.dart';
import 'state.dart';
import 'strings.dart';

/// App root: one set of pages, two shells (sidebar vs tab bar) chosen by
/// width, and an optional host override to preview other platforms' chrome.
class AppShell extends StatefulWidget {
  const AppShell({super.key});

  @override
  State<AppShell> createState() => _AppShellState();
}

class _AppShellState extends State<AppShell> {
  bool _checkedAWDL = false;
  String _selected = AppState.demoMode ? 'win-office' : 'all';

  // Nearby devices are candidates, not yet part of the saved device list.
  bool _showLanding(AppState g) =>
      !g.loggedIn && (!g.supportsLan || g.lan.paired.isEmpty);
  String _tabKey = 'devices';
  final _tabScroll = List.generate(4, (_) => ScrollController());
  StreamSubscription<void>? _sessionWatch;

  @override
  void dispose() {
    _sessionWatch?.cancel();
    for (final controller in _tabScroll) {
      controller.dispose();
    }
    super.dispose();
  }

  @override
  void initState() {
    super.initState();
    // Deep links for review (demo mode only): ?page=session&tab=3&dialog=login...
    final q = AppState.demoMode ? Uri.base.queryParameters : const <String, String>{};
    _selected = q['page'] ?? _selected;
    _tabKey = switch (int.tryParse(q['tab'] ?? '')) { 0 => 'devices', 1 => 'blind', 2 => 'assist', 3 => 'me', _ => _tabKey };
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      _initNative();
      final g = AppScope.of(context);
      _sessionWatch = watchSessionWindows(g);
      if (!AppState.demoMode || q.isEmpty) return;
      if (q['controlled'] == '1') g.controlled = true;
      if (q['loggedOut'] == '1') g.loggedIn = false;
      if (q['controlling'] == '1') g.controllingId = 'win-office';
      switch (q['dialog']) {
        case 'login':
          showLoginDialog(context);
        case 'update':
          showUpdateDialog(context);
        case 'about':
          showAboutOUDialog(context);
        case 'settings':
          showSettingsDialog(context);
      }
      // ?device=<id>[&info=1] opens a device page (and its details page).
      final dev = mockDevices.where((d) => d.id == q['device']).firstOrNull;
      if (dev != null) {
        final nav = Navigator.of(context);
        if (dev.supportsRemoteControl) {
          _openDevice(dev);
        }
        if (!dev.supportsRemoteControl || q['info'] == '1') {
          nav.push(
            MaterialPageRoute<void>(
              builder: (_) => DeviceInfoPage(device: dev),
            ),
          );
        }
      }
      // ?session=phone[&orient=landscape] opens the phone remote screen.
      if (q['session'] == 'phone') {
        Navigator.of(context).push(
          MaterialPageRoute<void>(
            builder: (_) => PhoneSessionPage(
              deviceName: 'WIN-OFFICE-PC',
              seed: 2,
              landscape: q['orient'] == 'landscape',
              virtualKeysLayout: q['keys'] == '1' ? 'builtin-wasd' : null,
              openOperations: q['sheet'] == 'ops',
            ),
          ),
        );
      }
    });
  }

  /// Profile reported by the native side (real OS version, backdrop on).
  ORPlatformProfile? _nativeProfile;
  bool _nativeTabBar = false;
  Brightness? _lastBrightness;

  ORPlatformProfile get _profile =>
      _nativeProfile ?? ORPlatformProfile.detect();

  Future<void> _initNative() async {
    // OPENREMOTE_NO_NATIVE=1: leave the window exactly as Flutter creates it
    // (diagnosing desktop input).
    if (skipNativeWindow) return;
    unawaited(CloseToTray.sync());
    unawaited(VirtualDisplayGpuChoice.sync());
    final info = await OpenRemoteNative.info();
    if (!mounted || info.os == 'other') return;
    final dark = Theme.of(context).brightness == Brightness.dark;
    final backdrop = await OpenRemoteNative.enableBackdrop(dark: dark);
    if (!mounted) return;
    // Immersive title bar on Windows (with or without Mica).
    final immersive = await OpenRemoteNative.enableImmersiveTitleBar();
    if (!mounted) return;
    ORWindowChrome.customTitleBar =
        immersive || (info.os == 'macos' && backdrop != ORNativeBackdrop.none);
    ORWindowChrome.captionButtons = immersive;
    ORWindowChrome.startDrag = OpenRemoteNative.startWindowDrag;
    ORWindowChrome.toggleMaximize = OpenRemoteNative.toggleMaximizeWindow;
    ORWindowChrome.minimize = OpenRemoteNative.minimizeWindow;
    ORWindowChrome.close = OpenRemoteNative.closeWindow;
    ORWindowChrome.linuxButtons = immersive && defaultTargetPlatform == TargetPlatform.linux
        ? OpenRemoteNative.buttonLayout : null;
    ORWindowChrome.startResizeTop = ORWindowChrome.linuxButtons == null
        ? OpenRemoteNative.startResizeTop : null;
    ORWindowChrome.maximized = OpenRemoteNative.maximized;
    setState(() {
      _nativeProfile = ORPlatformProfile.forOS(
        info.os,
        info.major,
      ).withNativeBackdrop(backdrop != ORNativeBackdrop.none);
      _nativeTabBar = info.isIOS26;
    });
  }

  Future<void> _runLoginGuides() async {
    // The setup dialog already includes the AirDrop helper.
    if (await HostPermissionGuide.onLogin(context) || !mounted) return;
    await AWDLGuide.onLogin(context);
  }

  void _syncBrightness(BuildContext context) {
    final b = Theme.of(context).brightness;
    if (b == _lastBrightness) return;
    _lastBrightness = b;
    if (_nativeProfile?.nativeBackdrop ?? false) {
      OpenRemoteNative.setDark(b == Brightness.dark);
    }
  }

  @override
  Widget build(BuildContext context) {
    final s = S.of(context);
    final g = AppScope.of(context);
    if (!_checkedAWDL &&
        (AWDLGuide.supported || HostPermissionGuide.supported) &&
        g.loggedIn &&
        ModalRoute.isCurrentOf(context) == true) {
      _checkedAWDL = true;
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (!mounted) return;
        if (!g.loggedIn || ModalRoute.isCurrentOf(context) != true) {
          _checkedAWDL = false;
          return;
        }
        unawaited(_runLoginGuides());
      });
    }
    final awdlNotice = g.incomingAWDLNotice;
    if (g.incoming != null && awdlNotice.pending) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted && identical(awdlNotice, g.incomingAWDLNotice)) {
          awdlNotice.show(context);
        }
      });
    }
    _syncBrightness(context);
    final profile = _profile;
    final local = g.supportsLan && !g.loggedIn;
    final crossNet = g.supportsLan;
    if (local) {
      if ((_showLanding(g) && !_selected.startsWith('blind')) ||
          _selected == 'assist' ||
          _selected == 'favorites') {
        _selected = 'all';
      }
    }
    // 标签与页面出自同一份清单，顺序固定为：我的设备、跨网、远程协助、我的。
    final tabKeys = <String>[
      'devices',
      if (crossNet) 'blind',
      if (!local) 'assist',
      'me',
    ];
    if (!tabKeys.contains(_tabKey)) _tabKey = 'devices';
    final tab = tabKeys.indexOf(_tabKey);
    final tabs = <ORTabItem>[
      ORTabItem(
        icon: ORTabIcons.devices,
        selectedIcon: ORTabIcons.devicesSelected,
        label: s.myDevices,
      ),
      if (crossNet) ORTabItem(
        icon: ORTabIcons.crossNet,
        selectedIcon: ORTabIcons.crossNetSelected,
        label: s.blindRoute,
      ),
      if (!local) ORTabItem(
        icon: ORTabIcons.assist,
        selectedIcon: ORTabIcons.assistSelected,
        label: s.assist,
      ),
      ORTabItem(
        icon: ORTabIcons.account,
        selectedIcon: ORTabIcons.accountSelected,
        label: s.me,
      ),
    ];
    void onTab(int i) {
      final key = tabKeys[i];
      if (key == _tabKey) {
        final home = ModalRoute.of(context);
        if (home != null && !home.isCurrent) {
          Navigator.of(context).popUntil((route) => route == home);
        } else if (_tabScroll[i].hasClients) {
          _tabScroll[i].animateTo(
            0,
            duration: ORMotion.normal,
            curve: Curves.easeOut,
          );
        }
        return;
      }
      setState(() => _tabKey = key);
    }

    return ORPlatformScope(
      profile: profile,
      child: Builder(
        builder: (context) {
          final phone = context.or.metrics.isMobileLayout;
          final content = ORAdaptiveScaffold(
            // Keep the list full-height while the sign-in keyboard closes.
            resizeToAvoidBottomInset: tab != 0,
            windowTitle: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                const ORBrandMark(size: 20),
                const SizedBox(width: ORSpace.sm),
                Text(
                  S.of(context).appName,
                  style: context.or.text.label.copyWith(
                    color: context.or.colors.textPrimary,
                  ),
                ),
              ],
            ),
            windowActions: const [ToolbarActions(inTitleBar: true)],
            tabIndex: tab,
            onTabChanged: onTab,
            tabs: tabs,
            // iOS 26: the system Liquid Glass tab bar; elsewhere our own.
            tabBar: _nativeTabBar
                ? ORNativeTabBar(
                    tint: context.or.colors.accent,
                    dark: Theme.of(context).brightness == Brightness.dark,
                    index: tab,
                    onChanged: onTab,
                    items: [
                      for (final tab in tabs)
                        ORNativeTabItem(
                          label: tab.label,
                          icon: tab.icon,
                          selectedIcon: tab.selectedIcon,
                        ),
                    ],
                    fallback: (_) => ORTabBar(
                      items: tabs,
                      index: tab,
                      onChanged: onTab,
                    ),
                  )
                : null,
            sidebar: _sidebar(context, s, g),
            // Being controlled: the panel fills the main window until it
            // is collapsed to the sidebar card (top left).
            cover: g.controlledExpanded
                ? ControlledPage(
                    fullWindow: true,
                    onCollapse: () => g.controlledExpanded = false,
                  )
                : null,
            body: phone ? _phoneBody(context, g, tabKeys, tab) : _desktopBody(g),
          );
          if (phone) return content;
          return Scaffold(
            backgroundColor: profile.nativeBackdrop ? Colors.transparent : null,
            body: SafeArea(bottom: false, child: content),
          );
        },
      ),
    );
  }

  Widget _sidebar(BuildContext context, S s, AppState g) {
    return ORSidebar(
      selectedId: _selected,
      onSelect: (id) => setState(() => _selected = id),
      header: Padding(
        // The Windows title bar already gives the sidebar its top margin.
        // Inside the sidebar list, which already pads the sides.
        padding: EdgeInsets.only(
          top: ORWindowChrome.captionButtons ? 0 : ORSpace.sm,
        ),
        child: AnimatedSize(
          duration: ORMotion.normal,
          child: g.controlled && !g.controlledExpanded
              ? ORControlledMiniCard(
                  title: g.incomingTitle(s),
                  subtitle: g.incomingCaption(s, g.controllerCount),
                  onTap: () => g.controlledExpanded = true,
                )
              : const SizedBox(width: double.infinity),
        ),
      ),
      sections: [
        ORSidebarSection(
          id: 'devices',
          title: s.myDevices,
          icon: ORIcons.devices,
          items: [
            for (final d in g.showDevices
                ? g.remoteControlDevices
                : const <MockDevice>[])
              ORSidebarItem(
                id: d.id,
                label: d.name,
                presence: d.controlPresence,
                muted: d.controlPresence == ORPresence.offline,
                leading: ORPlatformIcon(
                  platform: d.platform,
                  size: 24,
                  muted: d.controlPresence == ORPresence.offline,
                ),
                trailing: g.controlling(d) || d.beingControlled
                    ? const DeviceConnectionBadge(count: 1)
                    : g.useBlind(d.id)
                    ? LanBadge(s.blindRoute)
                    : null,
              ),
            ORSidebarItem(
              id: 'all',
              label: s.allDevices,
              icon: _selected == 'all' ? ORIcons.devicesSelected : ORIcons.devices,
            ),
            if (g.supportsLan && !_showLanding(g))
              ORSidebarItem(
                id: 'lan-pairing',
                label: s.lanPairTitle,
                icon: Icons.lan_outlined,
                trailing: g.nearby.isEmpty
                    ? null
                    : Text('${g.nearby.length}', style: context.or.text.caption),
              ),
          ],
        ),
        if (g.supportsLan) ORSidebarSection(
          id: 'cross-net',
          title: s.crossNetTitle,
          icon: Icons.public,
          items: [
            ORSidebarItem(
              id: 'blind',
              label: s.blindTitle,
              icon: _selected == 'blind' ? Icons.public : Icons.public_outlined,
            ),
            ORSidebarItem(
              id: 'blind-assist',
              label: s.assist,
              icon: _selected == 'blind-assist' ? ORIcons.assistSelected : ORIcons.assist,
            ),
          ],
        ),
        if (g.loggedIn || !g.supportsLan) ORSidebarSection(
          id: 'assist',
          title: s.assist,
          icon: ORIcons.assist,
          items: [
            ORSidebarItem(
              id: 'assist',
              label: s.startAssist,
              icon: _selected == 'assist' ? ORIcons.assistSelected : ORIcons.assist,
            ),
            ORSidebarItem(
              id: 'favorites',
              label: s.favorites,
              icon: _selected == 'favorites' ? ORIcons.favoritesSelected : ORIcons.favorites,
            ),
          ],
        ),
      ],
    );
  }

  /// Remote assist needs an account on the server.
  Widget _assistSignIn(S s) => LandingPage(
    pageTitle: s.assistTitle,
    title: s.assistLoginTitle,
    message: s.assistLoginHint,
  );

  Widget _desktopBody(AppState g) {
    final device = g.remoteControlDevices
        .where((d) => d.id == _selected)
        .firstOrNull;
    final blind = _selected.startsWith('blind');
    final page = switch (_selected) {
      'assist' when !g.loggedIn => _assistSignIn(S.of(context)),
      'assist' => const AssistPage(),
      'favorites' when !g.loggedIn => _assistSignIn(S.of(context)),
      'favorites' => const FavoritesPage(),
      _ when device != null && g.showDevices => DeviceDetailPage(
        device: device,
      ),
      'blind-assist' when g.supportsLan => const BlindAssistPage(),
      _ when blind && g.supportsLan => const BlindPage(),
      _ when _showLanding(g) => const LandingPage(),
      'lan-pairing' when g.supportsLan => const LanPairingPage(),
      _ => AllDevicesPage(onOpen: (d) => setState(() => _selected = d.id)),
    };
    return Column(
      children: [
        if (g.showDevices) const HostPermissionBanner(),
        Expanded(
          child: AnimatedSwitcher(
            duration: ORMotion.normal,
            child: KeyedSubtree(
              key: ValueKey('$_selected-${g.loggedIn}'),
              child: page,
            ),
          ),
        ),
      ],
    );
  }

  // The three tab roots and their bar share one route. Pushing above it
  // lets Android and iOS move and shade the entire home page together.
  void _pushDevicePage(WidgetBuilder builder) {
    Navigator.of(context).push(
      MaterialPageRoute<void>(
        builder: (ctx) => ORMetrics.of(ctx).isMobileLayout
            ? builder(ctx)
            : Scaffold(body: SafeArea(top: false, child: builder(ctx))),
      ),
    );
  }

  void _openDevice(MockDevice device) => _pushDevicePage(
    (ctx) => DeviceDetailPage(device: device, onBack: () => Navigator.pop(ctx)),
  );

  Widget _phoneBody(
    BuildContext context,
    AppState g,
    List<String> tabKeys,
    int tab,
  ) {
    Widget page(String key) => switch (key) {
      'devices' => !_showLanding(g)
          ? DeviceListPage(
              onOpenControlled: () => _pushDevicePage(
                (ctx) => ControlledPage(onBack: () => Navigator.pop(ctx)),
              ),
              onOpen: _openDevice,
              onOpenAll: () => _pushDevicePage(
                (ctx) => AllDevicesPage(
                  onBack: () => Navigator.pop(ctx),
                  onOpen: _openDevice,
                ),
              ),
              onOpenCrossNet: () => setState(() => _tabKey = 'blind'),
            )
          : LandingPage(
              onOpenCrossNet: () => setState(() => _tabKey = 'blind'),
            ),
      'blind' => const BlindTabPage(),
      'assist' => g.loggedIn ? const AssistPage() : _assistSignIn(S.of(context)),
      _ => MePage(
        openSettings: () => openMobileSettings(context, g.appearance),
      ),
    };

    return IndexedStack(
      index: tab,
      children: [
        for (var i = 0; i < tabKeys.length; i++)
          TickerMode(
            enabled: i == tab,
            child: PrimaryScrollController(
              controller: _tabScroll[i],
              child: page(tabKeys[i]),
            ),
          ),
      ],
    );
  }
}
