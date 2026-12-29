// SPDX-License-Identifier: GPL-3.0-only
// OpenRemote original portions only. Copyright (c) 2026 pepedd864.
// See LICENSE and NOTICE (GPLv3 section 7(b) attribution). No warranty.
// Third-party materials retain their own licenses. See THIRD_PARTY.md.

part of 'phone_session.dart';

/// Chrome for the virtual keys menus and editor. It matches the operations
/// panel: blurred dark glass, grouped rounded cards, round icon buttons and
/// accent capsules, all drawn in translucent white over the picture.

/// Blurred dark glass with a hairline rim.
class _VKGlass extends StatelessWidget {
  const _VKGlass({
    super.key,
    required this.child,
    this.radius = const BorderRadius.all(Radius.circular(ORRadius.xl)),
    this.padding,
  });

  final Widget child;
  final BorderRadius radius;
  final EdgeInsetsGeometry? padding;

  @override
  Widget build(BuildContext context) {
    final nativeBlur = ORNativeBlurScope.isActive(context);
    final body = Material(
      type: MaterialType.transparency,
      child: Container(
        padding: padding,
        decoration: BoxDecoration(
          color: const Color(0xB81B1C20),
          borderRadius: radius,
          border: Border.all(color: _Glass.divider),
        ),
        child: child,
      ),
    );
    final clipped = ClipRRect(
      borderRadius: radius,
      child: nativeBlur
          ? body
          : BackdropFilter(
              filter: ImageFilter.blur(sigmaX: 24, sigmaY: 24),
              child: body,
            ),
    );
    return nativeBlur
        ? ORNativeBlurRegion(borderRadius: radius, child: clipped)
        : clipped;
  }
}

/// Capsule strip of editor buttons.
class _VKBar extends StatelessWidget {
  const _VKBar({required this.children, this.stretch = false});
  final List<Widget> children;
  final bool stretch;

  @override
  Widget build(BuildContext context) => _VKGlass(
    radius: BorderRadius.circular(ORRadius.pill),
    padding: const EdgeInsets.all(5),
    child: Row(
      mainAxisSize: stretch ? MainAxisSize.max : MainAxisSize.min,
      spacing: 6,
      children: children,
    ),
  );
}

/// Round translucent icon button.
class _VKIcon extends StatelessWidget {
  const _VKIcon({
    super.key,
    required this.icon,
    required this.tooltip,
    required this.onPressed,
    this.color = Colors.white,
    this.size = 34,
  });
  final IconData icon;
  final String tooltip;
  final VoidCallback? onPressed;
  final Color color;
  final double size;

  @override
  Widget build(BuildContext context) => Tooltip(
    message: tooltip,
    child: ORPressable(
      onTap: onPressed,
      semanticLabel: tooltip,
      builder: (context, state) => AnimatedContainer(
        duration: ORMotion.fast,
        width: size,
        height: size,
        decoration: BoxDecoration(
          shape: BoxShape.circle,
          color: Colors.white.withValues(alpha: state.pressed ? 0.22 : 0.1),
        ),
        child: Icon(
          icon,
          size: size * 0.55,
          color: onPressed == null ? _Glass.tertiary : color,
        ),
      ),
    ),
  );
}

/// Capsule button: accent when [filled], translucent white otherwise.
class _VKButton extends StatelessWidget {
  const _VKButton({
    super.key,
    required this.label,
    required this.onPressed,
    this.icon,
    this.filled = false,
  });
  final String label;
  final IconData? icon;
  final VoidCallback? onPressed;
  final bool filled;

  @override
  Widget build(BuildContext context) {
    final accent = context.or.colors.accent;
    return ORPressable(
      onTap: onPressed,
      semanticLabel: label,
      builder: (context, state) => AnimatedContainer(
        duration: ORMotion.fast,
        height: 34,
        padding: EdgeInsets.only(left: icon == null ? 16 : 11, right: 16),
        decoration: BoxDecoration(
          borderRadius: BorderRadius.circular(ORRadius.pill),
          color: onPressed == null
              ? Colors.white.withValues(alpha: 0.06)
              : filled
              ? (state.pressed
                    ? Color.lerp(accent, Colors.black, 0.15)
                    : accent)
              : Colors.white.withValues(alpha: state.pressed ? 0.22 : 0.1),
        ),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          mainAxisAlignment: MainAxisAlignment.center,
          children: [
            if (icon != null) ...[
              Icon(icon, size: 17, color: Colors.white),
              const SizedBox(width: 5),
            ],
            Flexible(
              child: Text(
                label,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: context.or.text.label.copyWith(
                  color: onPressed == null ? _Glass.tertiary : Colors.white,
                  fontWeight: FontWeight.w600,
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }
}

/// Rounded card that groups rows, as in the operations panel.
class _VKGroup extends StatelessWidget {
  const _VKGroup(this.children, {this.padding});
  final List<Widget> children;
  final EdgeInsetsGeometry? padding;

  @override
  Widget build(BuildContext context) => Container(
    padding: padding,
    decoration: BoxDecoration(
      color: Colors.white.withValues(alpha: 0.08),
      borderRadius: BorderRadius.circular(ORRadius.lg + 2),
    ),
    clipBehavior: Clip.antiAlias,
    child: Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        for (var i = 0; i < children.length; i++) ...[
          if (i > 0) const _GlassDivider(indent: ORSpace.md),
          children[i],
        ],
      ],
    ),
  );
}

/// One row inside a [_VKGroup].
class _VKRow extends StatelessWidget {
  const _VKRow({
    super.key,
    required this.title,
    this.icon,
    this.value,
    this.trailing,
    this.onTap,
    this.selected = false,
  });
  final String title;
  final IconData? icon;
  final String? value;
  final Widget? trailing;
  final VoidCallback? onTap;
  final bool selected;

  @override
  Widget build(BuildContext context) {
    final t = context.or.text;
    final accent = context.or.colors.accent;
    final titleText = Text(
      title,
      maxLines: 1,
      overflow: TextOverflow.ellipsis,
      style: t.body.copyWith(
        color: Colors.white,
        fontWeight: selected ? FontWeight.w600 : null,
      ),
    );
    final content = ConstrainedBox(
      constraints: const BoxConstraints(minHeight: 44),
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: ORSpace.md),
        child: Row(
          children: [
            if (icon != null) ...[
              Icon(icon, size: 20, color: Colors.white),
              const SizedBox(width: ORSpace.sm),
            ],
            if (value == null)
              Expanded(child: titleText)
            else ...[
              titleText,
              const SizedBox(width: ORSpace.sm),
              Expanded(
                child: Text(
                  value!,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  textAlign: TextAlign.end,
                  style: t.label.copyWith(color: _Glass.secondary),
                ),
              ),
            ],
            if (trailing != null) ...[const SizedBox(width: 6), trailing!],
            if (selected)
              Icon(AppIcons.check, size: 18, color: accent)
            else if (onTap != null && trailing == null)
              Icon(
                AppIcons.chevronRight,
                size: 18,
                color: _Glass.tertiary,
              ),
          ],
        ),
      ),
    );
    if (onTap == null) return content;
    return ORPressable(
      onTap: onTap,
      semanticLabel: title,
      builder: (context, state) => ColoredBox(
        color: state.pressed
            ? Colors.white.withValues(alpha: 0.1)
            : Colors.transparent,
        child: content,
      ),
    );
  }
}

/// Small grey heading above a group.
class _VKLabel extends StatelessWidget {
  const _VKLabel(this.text);
  final String text;

  @override
  Widget build(BuildContext context) => Padding(
    padding: const EdgeInsets.fromLTRB(ORSpace.md, ORSpace.md, ORSpace.md, 6),
    child: Text(
      text,
      style: context.or.text.caption.copyWith(color: _Glass.secondary),
    ),
  );
}

/// Side panel with a title and a close button.
class _VKPanel extends StatelessWidget {
  const _VKPanel({
    required this.title,
    required this.onClose,
    required this.children,
  });
  final String title;
  final VoidCallback onClose;
  final List<Widget> children;

  @override
  Widget build(BuildContext context) => _VKGlass(
    child: Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(ORSpace.md, 10, 10, 2),
          child: Row(
            children: [
              Expanded(
                child: Text(
                  title,
                  style: context.or.text.headline.copyWith(
                    color: Colors.white,
                    fontSize: 17,
                  ),
                ),
              ),
              _VKIcon(
                icon: AppIcons.close,
                tooltip: S.of(context).close,
                onPressed: onClose,
                size: 30,
              ),
            ],
          ),
        ),
        // As tall as its content in the portrait sheet; the side panel's tight
        // height still fills.
        Flexible(
          child: SingleChildScrollView(
            padding: const EdgeInsets.fromLTRB(10, 0, 10, 12),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: children,
            ),
          ),
        ),
      ],
    ),
  );
}
