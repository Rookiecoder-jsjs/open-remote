// SPDX-License-Identifier: GPL-3.0-only
// OpenRemote original portions only. Copyright (c) 2026 pepedd864.
// See LICENSE and NOTICE (GPLv3 section 7(b) attribution). No warranty.
// Third-party materials retain their own licenses. See THIRD_PARTY.md.

import 'package:flutter/foundation.dart';
import 'package:material_ui/material_ui.dart';

/// The host whose native capabilities the shell may use.
enum ORHost { macos26, macos15, ios26, ios, windows11, android, web, other }

/// Material treatment for shell chrome (sidebar, bars, popovers).
///
/// Content areas never use these; only chrome does. Unsupported effects fall
/// back to [blur] (Flutter-drawn) or [flat].
enum ORMaterialEffect {
  /// macOS/iOS 26 Liquid Glass (native view behind a transparent Flutter view).
  liquidGlass,

  /// macOS 15 NSVisualEffectView sidebar material.
  vibrancy,

  /// Windows 11 Mica window backdrop.
  mica,

  /// Windows 11 Acrylic for transient surfaces (menus, flyouts).
  acrylic,

  /// Flutter BackdropFilter approximation, used everywhere else.
  blur,

  /// Solid surface; cheapest and used when transparency is off.
  flat,
}

/// Which effect each chrome role uses on a given host. The single place that
/// encodes "use native features where the OS has them, unified style
/// elsewhere".
@immutable
class ORPlatformProfile {
  const ORPlatformProfile({
    required this.host,
    required this.sidebar,
    required this.bar,
    required this.popover,
    this.nativeBackdrop = false,
    this.titleBarInset = 0,
  });

  /// Profile for an OS name and major version as reported by the native
  /// side (`macos` 26 → [ORHost.macos26], `windows` 11 → [ORHost.windows11]).
  factory ORPlatformProfile.forOS(String os, int major) => ORPlatformProfile.forHost(switch (os) {
        'macos' => major >= 26 ? ORHost.macos26 : ORHost.macos15,
        'ios' => major >= 26 ? ORHost.ios26 : ORHost.ios,
        'windows' => ORHost.windows11,
        'android' => ORHost.android,
        _ => ORPlatformProfile.detect().host,
      });

  /// Marks the window backdrop as drawn by the host (see `openremote_native`).
  /// Chrome then paints transparently so the native material shows through,
  /// and on macOS leaves [titleBarInset] for the traffic lights.
  ORPlatformProfile withNativeBackdrop(bool on) => ORPlatformProfile(
        host: host,
        sidebar: sidebar,
        bar: bar,
        popover: popover,
        nativeBackdrop: on,
        titleBarInset: on && (host == ORHost.macos26 || host == ORHost.macos15) ? 28 : 0,
      );

  factory ORPlatformProfile.forHost(ORHost host) => switch (host) {
        ORHost.macos26 || ORHost.ios26 => ORPlatformProfile(
            host: host,
            sidebar: ORMaterialEffect.liquidGlass,
            bar: ORMaterialEffect.liquidGlass,
            popover: ORMaterialEffect.liquidGlass,
          ),
        ORHost.macos15 || ORHost.ios => ORPlatformProfile(
            host: host,
            sidebar: ORMaterialEffect.vibrancy,
            bar: ORMaterialEffect.vibrancy,
            popover: ORMaterialEffect.vibrancy,
          ),
        ORHost.windows11 => ORPlatformProfile(
            host: host,
            sidebar: ORMaterialEffect.mica,
            bar: ORMaterialEffect.mica,
            popover: ORMaterialEffect.acrylic,
          ),
        ORHost.android || ORHost.web || ORHost.other => ORPlatformProfile(
            host: host,
            sidebar: ORMaterialEffect.flat,
            bar: ORMaterialEffect.blur,
            popover: ORMaterialEffect.blur,
          ),
      };

  /// Best guess from Dart alone. The OS version (26 vs 15) needs the native
  /// side to report it; until then Apple hosts report the older profile.
  factory ORPlatformProfile.detect() {
    if (kIsWeb) return ORPlatformProfile.forHost(ORHost.web);
    return ORPlatformProfile.forHost(switch (defaultTargetPlatform) {
      TargetPlatform.macOS => ORHost.macos15,
      TargetPlatform.iOS => ORHost.ios,
      TargetPlatform.windows => ORHost.windows11,
      TargetPlatform.android => ORHost.android,
      _ => ORHost.other,
    });
  }

  final ORHost host;
  final ORMaterialEffect sidebar;
  final ORMaterialEffect bar;
  final ORMaterialEffect popover;

  /// True when the host draws the window material behind Flutter.
  final bool nativeBackdrop;

  /// True when Windows 11 Mica is drawn behind the window.
  bool get micaBackdrop => nativeBackdrop && sidebar == ORMaterialEffect.mica;

  /// Space reserved at the top of the sidebar for window controls when the
  /// title bar is transparent (macOS traffic lights).
  final double titleBarInset;

  @override
  bool operator ==(Object other) =>
      other is ORPlatformProfile &&
      other.host == host &&
      other.sidebar == sidebar &&
      other.bar == bar &&
      other.popover == popover &&
      other.nativeBackdrop == nativeBackdrop &&
      other.titleBarInset == titleBarInset;

  @override
  int get hashCode => Object.hash(host, sidebar, bar, popover, nativeBackdrop, titleBarInset);

  bool get isApple => switch (host) {
        ORHost.macos26 || ORHost.macos15 || ORHost.ios26 || ORHost.ios => true,
        _ => false,
      };
}

/// Provides an [ORPlatformProfile] to the subtree. Apps override it after the
/// native side reports the real OS version; tests and previews override it to
/// preview other hosts.
class ORPlatformScope extends InheritedWidget {
  const ORPlatformScope({
    super.key,
    required this.profile,
    required super.child,
  });

  final ORPlatformProfile profile;

  static ORPlatformProfile of(BuildContext context) =>
      context.dependOnInheritedWidgetOfExactType<ORPlatformScope>()?.profile ??
      ORPlatformProfile.detect();

  @override
  bool updateShouldNotify(ORPlatformScope oldWidget) =>
      oldWidget.profile != profile;
}

/// Hooks into the host window, set once by the app (from `openremote_native`).
/// Kept as plain callbacks so this package has no native dependency.
abstract final class ORWindowChrome {
  /// True once the app draws its own title bar (macOS transparent title bar,
  /// Windows immersive title bar). Drag areas only act when this is set.
  static bool customTitleBar = false;

  /// Windows: the scaffold draws a full-width title bar with minimize and
  /// close (see `ORWindowTitleBar`).
  static bool captionButtons = false;

  /// Starts moving the window from the current pointer-down; used by the
  /// top bar and the sidebar header.
  static VoidCallback? startDrag;

  /// Double-click on empty title bar.
  static VoidCallback? toggleMaximize;
  static VoidCallback? minimize;
  static VoidCallback? close;

  /// Windows: resize from the top edge.
  static VoidCallback? startResizeTop;

  /// Current maximized state.
  static ValueListenable<bool>? maximized;
  static ValueListenable<String>? linuxButtons;
}
