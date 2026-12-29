// SPDX-License-Identifier: GPL-3.0-only
// OpenRemote original portions only. Copyright (c) 2026 pepedd864.
// See LICENSE and NOTICE (GPLv3 section 7(b) attribution). No warranty.
// Third-party materials retain their own licenses. See THIRD_PARTY.md.

import 'dart:async';

import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';
import 'package:openremote_client/openremote_client.dart';
import 'package:openremote_native/openremote_native.dart';
import 'package:openremote_ui/openremote_ui.dart';

import '../assist_dialogs.dart';
import '../chrome.dart';
import '../session_window.dart';
import '../state.dart';
import '../strings.dart';
import 'assist_recents.dart';
import 'favorites.dart' show PhoneFavoritesPage, AssistFavorites;
import 'session/assist_code_prompt.dart';

part 'phone_assist.dart';

/// Remote assist: this device's 9-digit assist ID and verification code, and
/// connecting to a partner by ID (plus optional verification code).
class AssistPage extends StatefulWidget {
  const AssistPage({super.key});

  @override
  State<AssistPage> createState() => _AssistPageState();
}

class _AssistPageState extends State<AssistPage> {
  // Breakpoints based on the card's inner available width (inside ORSpace.xl
  // padding): wide uses a single two-column row with inline actions; medium
  // moves verification actions to a balanced second row; narrow stacks every
  // section vertically (and stacks partner fields as well).
  static const double _wideCard = 780;
  static const double _narrowCard = 540;
  static const double _compactDisplayWidth = 380;

  bool _reveal = true;
  bool _busy = false;
  bool _copied = false;
  Timer? _copiedTimer;
  String? _statusError;
  final _partner = TextEditingController();
  final _partnerCode = TextEditingController();

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      final g = AppScope.of(context);
      unawaited(g.refreshAssistSettings());
      if (context.or.metrics.isMobileLayout) unawaited(g.refreshFavorites());
    });
  }

  @override
  void dispose() {
    _copiedTimer?.cancel();
    _partner.dispose();
    _partnerCode.dispose();
    super.dispose();
  }

  Future<void> _toggleAllow(AppState g, bool value) async {
    if (_busy) return;
    setState(() {
      _busy = true;
      _statusError = null;
    });
    try {
      await g.updateAssistSettings(enabled: value);
    } on ORClientFailure catch (e) {
      if (mounted) {
        setState(
          () => _statusError = S.of(context).reason(e.message) ?? S.of(context).operationFailed,
        );
      }
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _refreshCode(AppState g) async {
    if (_busy) return;
    setState(() {
      _busy = true;
      _statusError = null;
    });
    try {
      await g.refreshAssistCode();
    } on ORClientFailure catch (e) {
      if (mounted) {
        setState(
          () => _statusError = S.of(context).reason(e.message) ?? S.of(context).operationFailed,
        );
      }
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _selectVerifyMode(
    BuildContext anchor,
    AppState g,
    AssistSettings settings,
  ) async {
    final s = S.of(anchor);
    final chosen = await showOUPopover<String>(
      anchor,
      alignRight: false,
      builder: (context) => ORMenuPanel(
        width: 240,
        entries: [
          ORMenuItem(
            label: s.tempCodeOnly,
            icon: settings.verifyMode == AssistSettings.verifyTempOnly
                ? AppIcons.check
                : null,
            onTap: () => Navigator.pop(context, AssistSettings.verifyTempOnly),
          ),
          ORMenuItem(
            label: s.tempAndFixed,
            icon: settings.verifyMode == AssistSettings.verifyTempAndFixed
                ? AppIcons.check
                : null,
            onTap: () =>
                Navigator.pop(context, AssistSettings.verifyTempAndFixed),
          ),
          ORMenuItem(
            label: s.allowNoCode,
            icon: settings.verifyMode == AssistSettings.verifyAllowNoCode
                ? AppIcons.check
                : null,
            onTap: () =>
                Navigator.pop(context, AssistSettings.verifyAllowNoCode),
          ),
        ],
      ),
    );
    if (chosen == null || chosen == settings.verifyMode || !mounted) return;
    if (chosen == AssistSettings.verifyTempAndFixed &&
        !settings.hasFixedPassword) {
      await showFixedPasswordDialog(context, g);
      return;
    }
    setState(() {
      _busy = true;
      _statusError = null;
    });
    try {
      await g.updateAssistSettings(verifyMode: chosen);
    } on ORClientFailure catch (e) {
      if (mounted) {
        setState(() => _statusError = s.reason(e.message) ?? s.operationFailed);
      }
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _copyShare(S s, AssistSettings settings) async {
    final formattedId = formatAssistId(settings.assistId);
    await Clipboard.setData(
      ClipboardData(text: s.assistShareBody(formattedId, settings.tempCode)),
    );
    _copiedTimer?.cancel();
    if (!mounted) return;
    setState(() => _copied = true);
    _copiedTimer = Timer(const Duration(seconds: 2), () {
      if (mounted) setState(() => _copied = false);
    });
  }

  void _connectPartner({bool view = false}) {
    final normalized = normalizeAssistId(_partner.text);
    if (!isValidAssistId(normalized)) return;
    unawaited(
      openAssistSession(
        context,
        assistId: normalized,
        displayName: formatAssistId(normalized),
        verifyCode: _partnerCode.text,
        view: view,
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final s = S.of(context);
    final m = context.or.metrics;
    final c = context.or.colors;
    final t = context.or.text;
    final g = AppScope.of(context);
    final settings = g.assistSettings;
    final allow = settings?.enabled ?? false;

    String verifyLabel(String mode) => switch (mode) {
      AssistSettings.verifyTempAndFixed => s.tempAndFixed,
      AssistSettings.verifyAllowNoCode => s.allowNoCode,
      _ => s.tempCodeOnly,
    };

    String refreshLabel(String policy) => switch (policy) {
      AssistSettings.refreshDaily => s.refreshDaily,
      AssistSettings.refreshManual => s.refreshManual,
      _ => s.refreshAfter,
    };

    final idText = settings == null
        ? '— — —'
        : formatAssistId(settings.assistId);
    final codeText = settings == null
        ? '••••••••'
        : (_reveal ? settings.tempCode : '••••••••');
    final noteText = settings == null
        ? s.refreshAfter
        : (settings.hasFixedPassword
              ? '${refreshLabel(settings.refreshPolicy)} · ${s.fixedPasswordConfigured}'
              : refreshLabel(settings.refreshPolicy));

    TextStyle displayStyle(double cardWidth) => t.display.copyWith(
      fontSize: m.isPhone || cardWidth < _compactDisplayWidth ? 28 : 32,
      letterSpacing: 1,
      fontFeatures: const [FontFeature.tabularFigures()],
    );

    Widget buildVerifySelect() => Builder(
      builder: (anchor) => ORSelectField(
        value: verifyLabel(
          settings?.verifyMode ?? AssistSettings.verifyTempOnly,
        ),
        onTap: settings == null
            ? () {}
            : () => _selectVerifyMode(anchor, g, settings),
      ),
    );

    Widget buildActions({required bool compactCopy}) => Wrap(
      crossAxisAlignment: WrapCrossAlignment.center,
      spacing: ORSpace.xs,
      runSpacing: ORSpace.xs,
      children: [
        ORIconButton(
          icon: _reveal
              ? AppIcons.visibility
              : AppIcons.visibilityOff,
          tooltip: _reveal ? s.hideCode : s.showCode,
          onPressed: () => setState(() => _reveal = !_reveal),
        ),
        ORIconButton(
          icon: AppIcons.refresh,
          tooltip: s.refreshCode,
          onPressed: settings == null || _busy ? null : () => _refreshCode(g),
        ),
        ORIconButton(
          icon: AppIcons.settings,
          tooltip: s.settings,
          onPressed: settings == null
              ? null
              : () => showAssistSettingsDialog(context, g),
        ),
        if (compactCopy)
          ORIconButton(
            icon: _copied ? AppIcons.check : AppIcons.copy,
            tooltip: _copied ? s.copied : s.copyShare,
            onPressed: settings == null ? null : () => _copyShare(s, settings),
          )
        else ...[
          const SizedBox(width: ORSpace.xs),
          ORButton(
            label: _copied ? s.copied : s.copyShare,
            icon: _copied ? AppIcons.check : AppIcons.copy,
            variant: ORButtonVariant.secondary,
            size: ORButtonSize.small,
            onPressed: settings == null ? null : () => _copyShare(s, settings),
          ),
        ],
      ],
    );

    Widget buildThisDeviceBody(double width) {
      final big = displayStyle(width);
      final note = Text(noteText, style: t.caption);
      const headerHeight = 32.0; // Matches ORSelectField height for baseline alignment.

      if (width < _narrowCard) {
        return Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Text(s.thisDeviceId, style: t.label),
            const SizedBox(height: ORSpace.xs),
            SelectableText(idText, style: big),
            const SizedBox(height: ORSpace.lg),
            Wrap(
              crossAxisAlignment: WrapCrossAlignment.center,
              spacing: ORSpace.xs,
              runSpacing: ORSpace.xs,
              children: [
                Text(s.verifyMethod, style: t.label),
                ConstrainedBox(
                  constraints: BoxConstraints(maxWidth: width),
                  child: buildVerifySelect(),
                ),
              ],
            ),
            const SizedBox(height: ORSpace.sm),
            SizedBox(
              width: double.infinity,
              child: Wrap(
                alignment: WrapAlignment.spaceBetween,
                crossAxisAlignment: WrapCrossAlignment.center,
                spacing: ORSpace.md,
                runSpacing: ORSpace.sm,
                children: [
                  SelectableText(codeText, style: big),
                  buildActions(compactCopy: true),
                ],
              ),
            ),
            const SizedBox(height: ORSpace.xs),
            note,
          ],
        );
      }

      final idColumn = Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          ConstrainedBox(
            constraints: const BoxConstraints(minHeight: headerHeight),
            child: Align(
              alignment: Alignment.centerLeft,
              child: Text(s.thisDeviceId, style: t.label),
            ),
          ),
          const SizedBox(height: ORSpace.sm),
          SelectableText(idText, style: big),
        ],
      );

      final verifyHeader = ConstrainedBox(
        constraints: const BoxConstraints(minHeight: headerHeight),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            Text(s.verifyMethod, style: t.label),
            const SizedBox(width: ORSpace.xs),
            Flexible(child: buildVerifySelect()),
          ],
        ),
      );

      if (width >= _wideCard) {
        return Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            ConstrainedBox(
              constraints: const BoxConstraints(minWidth: 240),
              child: idColumn,
            ),
            const SizedBox(width: ORSpace.xxl),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  verifyHeader,
                  const SizedBox(height: ORSpace.sm),
                  Row(
                    crossAxisAlignment: CrossAxisAlignment.center,
                    children: [
                      SelectableText(codeText, style: big),
                      const SizedBox(width: ORSpace.lg),
                      Expanded(
                        child: Align(
                          alignment: Alignment.centerRight,
                          child: buildActions(compactCopy: false),
                        ),
                      ),
                    ],
                  ),
                  const SizedBox(height: ORSpace.xs),
                  note,
                ],
              ),
            ),
          ],
        );
      }

      // Medium width: two aligned value columns on row 1; refresh note +
      // action controls share a balanced second row.
      return Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Expanded(flex: 5, child: idColumn),
              const SizedBox(width: ORSpace.lg),
              Expanded(
                flex: 6,
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    verifyHeader,
                    const SizedBox(height: ORSpace.sm),
                    SelectableText(codeText, style: big),
                  ],
                ),
              ),
            ],
          ),
          const SizedBox(height: ORSpace.lg),
          Row(
            crossAxisAlignment: CrossAxisAlignment.center,
            children: [
              Expanded(child: note),
              const SizedBox(width: ORSpace.md),
              buildActions(compactCopy: false),
            ],
          ),
        ],
      );
    }

    final thisDevice = ORCard(
      padding: const EdgeInsets.all(ORSpace.xl),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          SizedBox(
            width: double.infinity,
            child: Wrap(
              alignment: WrapAlignment.spaceBetween,
              crossAxisAlignment: WrapCrossAlignment.center,
              spacing: ORSpace.md,
              runSpacing: ORSpace.sm,
              children: [
                Text(s.thisDeviceCard, style: t.title),
                if (g.canHostAssist)
                  Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Flexible(child: Text(s.allowAssist, style: t.body)),
                      const SizedBox(width: ORSpace.md),
                      ORSwitch(
                        value: allow,
                        onChanged: settings == null || _busy
                            ? null
                            : (v) => _toggleAllow(g, v),
                      ),
                    ],
                  ),
              ],
            ),
          ),
          const Padding(
            padding: EdgeInsets.symmetric(vertical: ORSpace.lg),
            child: ORDivider(),
          ),
          if (!g.canHostAssist)
            Text(
              ORRemote.viewerSupported
                  ? s.assistHostUnsupported
                  : s.assistViewerUnsupported,
              style: t.label,
            )
          else ...[
            AnimatedOpacity(
              duration: ORMotion.normal,
              opacity: allow ? 1 : 0.45,
              child: IgnorePointer(
                ignoring: !allow,
                child: LayoutBuilder(
                  builder: (context, constraints) =>
                      buildThisDeviceBody(constraints.maxWidth),
                ),
              ),
            ),
            if (allow) ...[
              const SizedBox(height: ORSpace.sm),
              Text(
                g.requireApproval ? s.assistApprovalHint : s.assistDirectAccessHint,
                style: t.caption,
              ),
            ],
            if ((_statusError ?? g.assistError) != null) ...[
              const SizedBox(height: ORSpace.md),
              Text(
                s.said((_statusError ?? g.assistError)!),
                style: t.caption.copyWith(color: c.danger),
              ),
            ],
          ],
        ],
      ),
    );

    final partner = ORCard(
      padding: const EdgeInsets.all(ORSpace.xl),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Text(s.partnerTitle, style: t.title),
          const SizedBox(height: ORSpace.xs),
          Text(s.partnerHint, style: t.label),
          const Padding(
            padding: EdgeInsets.symmetric(vertical: ORSpace.lg),
            child: ORDivider(),
          ),
          ListenableBuilder(
            listenable: Listenable.merge([_partner, _partnerCode]),
            builder: (context, _) {
              final valid = isValidAssistId(_partner.text);
              final idField = Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(s.partnerId, style: t.body),
                  const SizedBox(height: ORSpace.sm),
                  ORTextField(
                    controller: _partner,
                    placeholder: s.enterDeviceId,
                    prefixIcon: AppIcons.dialpad,
                  ),
                ],
              );
              final codeField = Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(s.partnerCodeOptional, style: t.body),
                  const SizedBox(height: ORSpace.sm),
                  ORTextField(
                    controller: _partnerCode,
                    placeholder: s.enterPartnerCode,
                    prefixIcon: AppIcons.vpnKey,
                  ),
                ],
              );
              final actions = Wrap(
                spacing: ORSpace.sm,
                runSpacing: ORSpace.sm,
                crossAxisAlignment: WrapCrossAlignment.center,
                children: [
                  ORButton(
                    label: s.connect,
                    size: ORButtonSize.medium,
                    onPressed: valid ? () => _connectPartner() : null,
                  ),
                  ORButton(
                    label: s.viewMode,
                    variant: ORButtonVariant.secondary,
                    size: ORButtonSize.medium,
                    onPressed: valid ? () => _connectPartner(view: true) : null,
                  ),
                  ORIconButton(
                    icon: AppIcons.star,
                    tooltip: s.addFavorite,
                    onPressed: valid
                        ? () => showAddFavoriteDialog(
                            context,
                            initialAssistId: formatAssistId(
                              normalizeAssistId(_partner.text),
                            ),
                            initialCode: _partnerCode.text.trim(),
                          )
                        : null,
                  ),
                ],
              );
              return LayoutBuilder(
                builder: (context, constraints) => Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    if (constraints.maxWidth < _narrowCard) ...[
                      idField,
                      const SizedBox(height: ORSpace.lg),
                      codeField,
                    ] else
                      Row(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Expanded(child: idField),
                          const SizedBox(width: ORSpace.lg),
                          Expanded(child: codeField),
                        ],
                      ),
                    const SizedBox(height: ORSpace.xl),
                    actions,
                  ],
                ),
              );
            },
          ),
        ],
      ),
    );

    if (m.isMobileLayout) return _PhoneAssist(host: g.canHostAssist ? thisDevice : null);

    final content = ListView(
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
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                thisDevice,
                const SizedBox(height: ORSpace.xl),
                partner,
              ],
            ),
          ),
        ),
      ],
    );

    return ColoredBox(
      color: context.or.pageBackground,
      child: Column(
        children: [
          ORTopBar(
            title: Text(s.assistTitle, style: t.headline),
            actions: const [ToolbarActions()],
          ),
          Expanded(child: content),
        ],
      ),
    );
  }

  /// Phone layout: a connect form for the partner's ID and code, the
  /// favorites as device-list cards, and this device's own ID only where it
  /// can actually host (narrow desktop windows).
}

/// A pasted invite: the 9-digit ID and, when the text has one, the code
/// that follows "验证码" / "Code".
typedef AssistInvite = ({String id, String? code});

AssistInvite? parseAssistInvite(String text) {
  final id = RegExp(r'(?<!\d)(\d{3})[\s-]?(\d{3})[\s-]?(\d{3})(?!\d)')
      .firstMatch(text);
  if (id == null) return null;
  final code = RegExp(
    r'(?:验证码|code)\s*[:：]\s*([^\s，,。]+)',
    caseSensitive: false,
  ).firstMatch(text.substring(id.end));
  return (id: '${id[1]}${id[2]}${id[3]}', code: code?[1]);
}

/// Keeps at most 9 digits and shows them grouped as `123 456 789`.
class AssistIdInputFormatter extends TextInputFormatter {
  const AssistIdInputFormatter();

  @override
  TextEditingValue formatEditUpdate(
    TextEditingValue oldValue,
    TextEditingValue newValue,
  ) {
    String digitsOf(String v) => v.replaceAll(RegExp(r'\D'), '');
    final caret = newValue.selection.baseOffset.clamp(0, newValue.text.length);
    var digits = digitsOf(newValue.text);
    // How many digits sit before the caret; it stays after the same digit.
    var before = digitsOf(newValue.text.substring(0, caret)).length;
    // A backspace that only removed a group space deletes the digit before it.
    if (newValue.text.length < oldValue.text.length &&
        digits == digitsOf(oldValue.text) &&
        before > 0) {
      digits = digits.substring(0, before - 1) + digits.substring(before);
      before--;
    }
    if (digits.length > 9) digits = digits.substring(0, 9);
    final buf = StringBuffer();
    for (var i = 0; i < digits.length; i++) {
      if (i == 3 || i == 6) buf.write(' ');
      buf.write(digits[i]);
    }
    final text = buf.toString();
    before = before.clamp(0, digits.length);
    final offset = before + (before > 6 ? 2 : (before > 3 ? 1 : 0));
    return TextEditingValue(
      text: text,
      selection: TextSelection.collapsed(offset: offset.clamp(0, text.length)),
    );
  }
}
