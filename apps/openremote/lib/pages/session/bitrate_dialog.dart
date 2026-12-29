// SPDX-License-Identifier: GPL-3.0-only
// OpenRemote original portions only. Copyright (c) 2026 pepedd864.
// See LICENSE and NOTICE (GPLv3 section 7(b) attribution). No warranty.
// Third-party materials retain their own licenses. See THIRD_PARTY.md.

import 'dart:math' as math;

import 'package:material_ui/material_ui.dart';
import 'package:openremote_ui/openremote_ui.dart';

import '../../strings.dart';
import 'remote_models.dart';

Future<int?> showBitrateDialog(
  BuildContext context, {
  required int maximum,
  int? current,
}) {
  final limit = maximum.clamp(minSessionBitrate, maxSessionBitrate);
  return showOUDialog<int>(
    context,
    builder: (_) => _BitrateDialog(
      maximum: limit,
      initial: (current ?? defaultSessionBitrate).clamp(
        minSessionBitrate,
        limit,
      ),
    ),
  );
}

class _BitrateDialog extends StatefulWidget {
  const _BitrateDialog({required this.maximum, required this.initial});

  final int maximum;
  final int initial;

  @override
  State<_BitrateDialog> createState() => _BitrateDialogState();
}

class _BitrateDialogState extends State<_BitrateDialog> {
  // Preserve the active text input connection as the keypad changes the layout.
  final _fieldKey = GlobalKey();
  late final _controller = TextEditingController(
    text: bitrateMbps(widget.initial),
  );
  late int _lastValid = widget.initial;
  bool _valid = true;

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  void _type(String text) {
    final value = text.trim().replaceAll(',', '.');
    final mbps = RegExp(r'^(?:\d+(?:\.\d{0,6})?|\.\d{1,6})$').hasMatch(value)
        ? double.tryParse(value)
        : null;
    final bps = bitrateFromMbps(mbps);
    setState(() {
      _valid = bps != null && bps <= widget.maximum;
      if (_valid) _lastValid = bps!;
    });
  }

  // A logarithmic scale gives small uplinks room even on a 500 Mbps host.
  double get _span => math.log(widget.maximum / minSessionBitrate);

  void _slide(double position) {
    final raw = minSessionBitrate * math.exp(position * _span);
    final step = raw < 10000000 ? 100000 : 1000000;
    final rounded = (raw / step).round() * step;
    final bps = position == 1
        ? widget.maximum
        : rounded.clamp(minSessionBitrate, widget.maximum);
    final text = bitrateMbps(bps);
    _controller.value = TextEditingValue(
      text: text,
      selection: TextSelection.collapsed(offset: text.length),
    );
    setState(() {
      _lastValid = bps;
      _valid = true;
    });
  }

  void _save() {
    if (_valid) Navigator.pop(context, _lastValid);
  }

  @override
  Widget build(BuildContext context) {
    final s = S.of(context);
    final colors = context.or.colors;
    final label = context.or.text.caption.copyWith(color: colors.textSecondary);
    final actions = [
      ORButton(
        label: s.cancel,
        variant: ORButtonVariant.ghost,
        onPressed: () => Navigator.pop(context),
      ),
      ORButton(
        label: s.save,
        variant: ORButtonVariant.primary,
        onPressed: _valid ? _save : null,
      ),
    ];
    return LayoutBuilder(
      builder: (context, constraints) {
        // Landscape phones can have less than 120 logical pixels above the keypad.
        final compact = constraints.maxHeight < 190;
        return ORDialog(
          width: compact ? 420 : 360,
          title: compact ? null : s.customBitrateLimit,
          showClose: !compact,
          padding: EdgeInsets.all(compact ? ORSpace.sm : ORSpace.lg),
          closeTooltip: s.cancel,
          actions: compact ? const [] : actions,
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Row(
                children: [
                  Expanded(
                    child: ORTextField(
                      key: _fieldKey,
                      controller: _controller,
                      keyboardType: const TextInputType.numberWithOptions(
                        decimal: true,
                      ),
                      suffix: Text('Mbps', style: label),
                      onChanged: _type,
                      onSubmitted: (_) => _save(),
                    ),
                  ),
                  if (compact)
                    for (final action in actions) ...[
                      const SizedBox(width: ORSpace.sm),
                      action,
                    ],
                ],
              ),
              const SizedBox(height: ORSpace.sm),
              if (_span > 0 &&
                  (!compact ||
                      MediaQuery.viewInsetsOf(context).bottom == 0)) ...[
                ORSlider(
                  semanticLabel: s.bitrate,
                  max: 1,
                  value: math.log(_lastValid / minSessionBitrate) / _span,
                  onChanged: _slide,
                ),
                Row(
                  mainAxisAlignment: MainAxisAlignment.spaceBetween,
                  children: [
                    Text(bitrateMbps(minSessionBitrate), style: label),
                    Text('${bitrateMbps(widget.maximum)} Mbps', style: label),
                  ],
                ),
              ],
              const SizedBox(height: ORSpace.sm),
              Text(
                _valid
                    ? s.bitrateLimitHint
                    : s.bitrateRangeError(bitrateMbps(widget.maximum)),
                style: _valid ? label : label.copyWith(color: colors.danger),
              ),
            ],
          ),
        );
      },
    );
  }
}
