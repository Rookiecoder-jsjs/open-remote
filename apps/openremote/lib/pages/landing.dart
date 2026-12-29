// SPDX-License-Identifier: GPL-3.0-only
// OpenRemote original portions only. Copyright (c) 2026 pepedd864.
// See LICENSE and NOTICE (GPLv3 section 7(b) attribution). No warranty.
// Third-party materials retain their own licenses. See THIRD_PARTY.md.

import 'package:material_ui/material_ui.dart';
import 'package:openremote_ui/openremote_ui.dart';

import '../chrome.dart';
import '../dialogs.dart';
import '../lan_ui.dart';
import '../state.dart';
import '../strings.dart';

/// Signed-out device home with sign-in and, on native clients, LAN pairing.
/// Defaults to the device home; [pageTitle], [title] and [message] reuse it
/// for other pages that need an account (remote assist).
class LandingPage extends StatelessWidget {
  const LandingPage({super.key, this.pageTitle, this.title, this.message});

  final String? pageTitle, title, message;

  @override
  Widget build(BuildContext context) {
    final s = S.of(context);
    final m = context.or.metrics;
    final c = context.or.colors;
    final t = context.or.text;
    final canPair = pageTitle == null && AppScope.of(context).supportsLan;
    final content = ColoredBox(
      color: m.isMobileLayout ? c.background : context.or.pageBackground,
      child: Column(children: [
        if (!m.isMobileLayout)
          ORTopBar(title: Text(pageTitle ?? s.allDevices, style: t.headline), actions: const [ToolbarActions()]),
        Expanded(
          child: Center(
            child: SingleChildScrollView(
              padding: EdgeInsets.all(m.pagePadding),
              child: Column(mainAxisSize: MainAxisSize.min, children: [
                const _DevicesIllustration(),
                const SizedBox(height: ORSpace.xxl),
                Text(title ?? s.landingTitle, style: m.isPhone ? t.title : t.title.copyWith(fontSize: 22), textAlign: TextAlign.center),
                const SizedBox(height: ORSpace.sm),
                ConstrainedBox(
                  constraints: const BoxConstraints(maxWidth: 360),
                  child: Text(
                    message ?? (canPair ? s.lanWelcome : s.landingHint),
                    style: t.label,
                    textAlign: TextAlign.center,
                  ),
                ),
                const SizedBox(height: ORSpace.xl),
                Wrap(
                  alignment: WrapAlignment.center,
                  spacing: ORSpace.md,
                  runSpacing: ORSpace.sm,
                  children: [
                    ORButton(
                      label: canPair ? s.login : s.loginNow,
                      icon: AppIcons.forward,
                      size: canPair && m.isMobileLayout
                          ? ORButtonSize.medium
                          : ORButtonSize.large,
                      onPressed: () => showLoginDialog(context),
                    ),
                    if (canPair)
                      ORButton(
                        label: s.lanPairTitle,
                        icon: Icons.lan_outlined,
                        variant: ORButtonVariant.secondary,
                        size: m.isMobileLayout
                            ? ORButtonSize.medium
                            : ORButtonSize.large,
                        onPressed: () => showLanPairing(context),
                      ),
                  ],
                ),
              ]),
            ),
          ),
        ),
      ]),
    );
    return m.isMobileLayout
        ? ORHomePage(title: pageTitle ?? s.controllableDevices, child: content)
        : content;
  }
}

/// Two devices with the app's logo and name on their screens.
class _DevicesIllustration extends StatelessWidget {
  const _DevicesIllustration();

  @override
  Widget build(BuildContext context) {
    final c = context.or.colors;
    return ExcludeSemantics(
      child: FittedBox(
        fit: BoxFit.scaleDown,
        child: SizedBox(
          width: 300,
          height: 190,
          child: Stack(
            children: [
              Positioned(
                top: 10,
                left: 0,
                child: Column(
                  children: [
                    Container(
                      width: 256,
                      height: 146,
                      padding: const EdgeInsets.all(6),
                      decoration: BoxDecoration(
                        color: const Color(0xFF171B24),
                        borderRadius: BorderRadius.circular(12),
                        border: Border.all(color: c.border),
                      ),
                      child: ClipRRect(
                        borderRadius: BorderRadius.circular(7),
                        child: const _BrandWallpaper(compact: false),
                      ),
                    ),
                    Container(
                      width: 276,
                      height: 10,
                      decoration: BoxDecoration(
                        color: c.isDark ? c.surfaceRaised : const Color(0xFFCED6E1),
                        borderRadius: const BorderRadius.vertical(
                          bottom: Radius.circular(10),
                        ),
                      ),
                    ),
                  ],
                ),
              ),
              Positioned(
                bottom: 0,
                right: 2,
                child: Container(
                  width: 74,
                  height: 132,
                  padding: const EdgeInsets.all(4),
                  decoration: BoxDecoration(
                    color: const Color(0xFF171B24),
                    borderRadius: BorderRadius.circular(16),
                    border: Border.all(color: c.border),
                  ),
                  child: ClipRRect(
                    borderRadius: BorderRadius.circular(11),
                    child: const _BrandWallpaper(compact: true),
                  ),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

class _BrandWallpaper extends StatelessWidget {
  const _BrandWallpaper({required this.compact});

  final bool compact;

  @override
  Widget build(BuildContext context) {
    final mark = ORBrandMark(size: compact ? 26 : 39);
    final name = Text(
      S.of(context).appName,
      maxLines: 1,
      style: context.or.text.title.copyWith(
        fontSize: compact ? 10 : 21,
        fontWeight: FontWeight.w700,
        color: const Color(0xFFF5F8FF),
      ),
    );
    return DecoratedBox(
      decoration: const BoxDecoration(
        gradient: LinearGradient(
          begin: Alignment.topLeft,
          end: Alignment.bottomRight,
          colors: [Color(0xFF234C87), Color(0xFF121F35)],
        ),
      ),
      child: Align(
        alignment: compact ? Alignment.center : const Alignment(-0.18, 0),
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 5),
          child: FittedBox(
            fit: BoxFit.scaleDown,
            child: compact
                ? Column(
                    mainAxisSize: MainAxisSize.min,
                    children: [mark, const SizedBox(height: 5), name],
                  )
                : Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [mark, const SizedBox(width: 8), name],
                  ),
          ),
        ),
      ),
    );
  }
}
