// SPDX-License-Identifier: GPL-3.0-only
// OpenRemote original portions only. Copyright (c) 2026 pepedd864.
// See LICENSE and NOTICE (GPLv3 section 7(b) attribution). No warranty.
// Third-party materials retain their own licenses. See THIRD_PARTY.md.

import 'package:material_ui/material_ui.dart';

import 'android_page_transitions.dart';
import 'icons.dart';
import 'metrics.dart';
import 'platform_profile.dart';
import 'tokens.dart';
import 'typography.dart';

/// Builds the app [ThemeData] from the two user choices: brightness and accent.
abstract final class ORTheme {
  static ThemeData build({
    required Brightness brightness,
    ORAccent accent = ORAccent.blue,
  }) {
    AppIcons.ensureTreeShaking();
    final colors = brightness == Brightness.dark
        ? ORColors.dark(accent)
        : ORColors.light(accent);
    final text = ORTextStyles.from(colors);
    final iconTheme = IconThemeData(
      color: colors.textPrimary,
      fill: AppIcons.defaultFill,
      weight: AppIcons.defaultWeight,
      grade: AppIcons.defaultGrade,
      opticalSize: AppIcons.defaultOpticalSize,
    );
    final scheme = ColorScheme.fromSeed(
      seedColor: colors.accent,
      brightness: brightness,
    ).copyWith(
      primary: colors.accent,
      onPrimary: colors.onAccent,
      surface: colors.surface,
      onSurface: colors.textPrimary,
      error: colors.danger,
    );
    return ThemeData(
      useMaterial3: true,
      brightness: brightness,
      fontFamily: ORTextStyles.fontFamily,
      fontFamilyFallback: ORTextStyles.fontFallback,
      colorScheme: scheme,
      scaffoldBackgroundColor: colors.background,
      pageTransitionsTheme: _pageTransitions,
      canvasColor: colors.background,
      dividerColor: colors.divider,
      splashFactory: NoSplash.splashFactory,
      highlightColor: Colors.transparent,
      hoverColor: colors.hover,
      iconTheme: iconTheme,
      primaryIconTheme: iconTheme.copyWith(color: colors.onAccent),
      textTheme: TextTheme(
        bodyMedium: text.body,
        bodyLarge: text.body,
        titleMedium: text.headline,
        labelLarge: text.label,
      ),
      extensions: [colors, text],
    );
  }
}

/// Short accessors so widgets read `context.or.colors.accent`.
extension ORContext on BuildContext {
  ORThemeAccess get or => ORThemeAccess(this);
}

class ORThemeAccess {
  const ORThemeAccess(this._context);
  final BuildContext _context;

  ORColors get colors => Theme.of(_context).extension<ORColors>()!;
  ORTextStyles get text => Theme.of(_context).extension<ORTextStyles>()!;
  ORMetrics get metrics => ORMetrics.of(_context);
  ORPlatformProfile get platform => ORPlatformScope.of(_context);

  /// Background for the main content pane on desktop.
  ///
  /// Only Windows 11 with Mica active returns a translucent layer over the
  /// backdrop. Dark mode keeps the tint light so Mica stays visible; light
  /// mode uses a translucent surface so the pane stays brighter than the
  /// Mica sidebar and white cards keep their hierarchy. macOS
  /// vibrancy/Liquid Glass, Linux and non-Mica Windows keep the opaque
  /// [ORColors.surface].
  Color get contentSurface {
    if (!platform.micaBackdrop) return colors.surface;
    return colors.isDark
        ? colors.background.withValues(alpha: 0.25)
        : colors.surface.withValues(alpha: 0.50);
  }

  /// Background painted by a desktop page inside [ORAdaptiveScaffold].
  ///
  /// On Windows 11 Mica the scaffold already paints [contentSurface], so the
  /// page stays clear to avoid stacking another tint layer.
  Color get pageBackground =>
      platform.micaBackdrop ? Colors.transparent : colors.surface;
}

/// User-facing appearance settings. Persist it however the app likes; the
/// design system only needs these three values.
class ORAppearance extends ChangeNotifier {
  ORAppearance({
    this._themeMode = ThemeMode.system,
    this._accent = ORAccent.blue,
    this._locale,
  });

  ThemeMode _themeMode;
  ORAccent _accent;
  Locale? _locale;

  ThemeMode get themeMode => _themeMode;
  ORAccent get accent => _accent;

  /// `null` follows the system language.
  Locale? get locale => _locale;

  set themeMode(ThemeMode v) => _set(() => _themeMode = v, _themeMode != v);
  set accent(ORAccent v) => _set(() => _accent = v, _accent != v);
  set locale(Locale? v) => _set(() => _locale = v, _locale != v);

  void _set(VoidCallback change, bool changed) {
    if (!changed) return;
    change();
    notifyListeners();
  }
}

final _pageTransitions = PageTransitionsTheme(
  builders: {
    ...const PageTransitionsTheme().builders,
    TargetPlatform.android: const AndroidPageTransitions(),
  },
);
