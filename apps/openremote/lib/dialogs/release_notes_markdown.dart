// SPDX-License-Identifier: GPL-3.0-only
// OpenRemote original portions only. Copyright (c) 2026 pepedd864.
// See LICENSE and NOTICE (GPLv3 section 7(b) attribution). No warranty.
// Third-party materials retain their own licenses. See THIRD_PARTY.md.

import 'dart:async';

import 'package:flutter/gestures.dart';
import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';
import 'package:openremote_ui/openremote_ui.dart';
import 'package:url_launcher/url_launcher.dart';

import 'help_feedback.dart';

/// Renders basic Markdown for release notes using OpenRemote design tokens.
///
/// Supports headings (`#`..`###`), unordered/ordered lists, blockquotes,
/// horizontal rules, fenced code blocks, bold, italic, strikethrough, inline
/// code, and `https://` links. Remote images and raw HTML are never loaded;
/// unsupported syntax degrades to readable plain text.
class ReleaseNotesMarkdown extends StatefulWidget {
  const ReleaseNotesMarkdown({
    super.key,
    required this.data,
    this.style,
    this.onTapLink,
  });

  final String data;
  final TextStyle? style;
  final ValueChanged<Uri>? onTapLink;

  @override
  State<ReleaseNotesMarkdown> createState() => _ReleaseNotesMarkdownState();
}

class _ReleaseNotesMarkdownState extends State<ReleaseNotesMarkdown> {
  final List<TapGestureRecognizer> _recognizers = [];

  void _clearRecognizers() {
    for (final recognizer in _recognizers) {
      recognizer.dispose();
    }
    _recognizers.clear();
  }

  @override
  void dispose() {
    _clearRecognizers();
    super.dispose();
  }

  void _handleTapLink(Uri uri) {
    final handler = widget.onTapLink;
    if (handler != null) {
      handler(uri);
      return;
    }
    if (Navigator.maybeOf(context) != null) {
      unawaited(openProjectLink(context, uri.toString()));
      return;
    }
    unawaited(_launchOrCopy(uri));
  }

  Future<void> _launchOrCopy(Uri uri) async {
    try {
      if (await launchUrl(uri, mode: LaunchMode.externalApplication)) return;
    } catch (_) {
      // Fall back to clipboard when no browser or navigator is available.
    }
    await Clipboard.setData(ClipboardData(text: uri.toString()));
  }

  @override
  Widget build(BuildContext context) {
    _clearRecognizers();
    final trimmed = widget.data.trim();
    if (trimmed.isEmpty) return const SizedBox.shrink();

    final blocks = _parseBlocks(trimmed);
    if (blocks.isEmpty) return const SizedBox.shrink();

    final c = context.or.colors;
    final t = context.or.text;
    final baseStyle = widget.style ?? t.body;
    final baseSize = baseStyle.fontSize ?? 14.0;
    final codeStyle = t.mono.copyWith(
      fontSize: (baseSize - 1).clamp(11.0, 14.0),
      color: c.textPrimary,
      height: baseStyle.height ?? 1.5,
    );
    final inlineCodeStyle = codeStyle.copyWith(
      backgroundColor: c.isDark
          ? Colors.white.withValues(alpha: 0.09)
          : Colors.black.withValues(alpha: 0.055),
    );
    final linkStyle = TextStyle(
      color: c.accent,
      decoration: TextDecoration.underline,
      decorationColor: c.accent,
    );

    final children = <Widget>[];
    for (var i = 0; i < blocks.length; i++) {
      final block = blocks[i];
      if (i > 0) {
        final prev = blocks[i - 1];
        final prevIsSection = prev is _HeadingBlock || _isStandaloneBold(prev);
        final nextIsSection =
            block is _HeadingBlock || _isStandaloneBold(block);
        final spacing = switch ((prev, block)) {
          (_ListItemBlock(), _ListItemBlock()) => ORSpace.xs,
          _ when nextIsSection => ORSpace.md,
          _ when prevIsSection => ORSpace.xs,
          _ => ORSpace.sm,
        };
        children.add(SizedBox(height: spacing));
      }
      children.add(
        _buildBlock(
          block,
          c: c,
          baseStyle: baseStyle,
          baseSize: baseSize,
          codeStyle: codeStyle,
          inlineCodeStyle: inlineCodeStyle,
          linkStyle: linkStyle,
        ),
      );
    }

    final content = Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      mainAxisSize: MainAxisSize.min,
      children: children,
    );
    return Overlay.maybeOf(context) != null
        ? SelectionArea(child: content)
        : content;
  }

  Widget _buildBlock(
    _MdBlock block, {
    required ORColors c,
    required TextStyle baseStyle,
    required double baseSize,
    required TextStyle codeStyle,
    required TextStyle inlineCodeStyle,
    required TextStyle linkStyle,
  }) => switch (block) {
    _HeadingBlock(:final level, :final inlines) => _buildInlineText(
      inlines,
      c: c,
      style: baseStyle.copyWith(
        fontSize: switch (level) {
          1 => baseSize + 3,
          2 => baseSize + 1.5,
          _ => baseSize,
        },
        fontWeight: level == 1 ? FontWeight.w700 : FontWeight.w600,
        color: c.textPrimary,
        height: 1.4,
      ),
      inlineCodeStyle: inlineCodeStyle,
      linkStyle: linkStyle,
    ),
    _ParagraphBlock(:final inlines) => _buildInlineText(
      inlines,
      c: c,
      style: baseStyle,
      inlineCodeStyle: inlineCodeStyle,
      linkStyle: linkStyle,
    ),
    _ListItemBlock(:final indent, :final marker, :final inlines) => Padding(
      padding: EdgeInsets.only(left: indent * 14.0),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          ConstrainedBox(
            constraints: const BoxConstraints(minWidth: 18),
            child: Padding(
              padding: const EdgeInsets.only(right: 6),
              child: Text(
                marker,
                style: baseStyle.copyWith(
                  color: c.textSecondary,
                  fontWeight: FontWeight.w500,
                ),
              ),
            ),
          ),
          Expanded(
            child: _buildInlineText(
              inlines,
              c: c,
              style: baseStyle,
              inlineCodeStyle: inlineCodeStyle,
              linkStyle: linkStyle,
            ),
          ),
        ],
      ),
    ),
    _QuoteBlock(:final inlines) => Container(
      padding: const EdgeInsets.fromLTRB(ORSpace.md, 2, 0, 2),
      decoration: BoxDecoration(
        border: Border(
          left: BorderSide(
            color: c.accent.withValues(alpha: c.isDark ? 0.55 : 0.45),
            width: 3,
          ),
        ),
      ),
      child: _buildInlineText(
        inlines,
        c: c,
        style: baseStyle.copyWith(color: c.textSecondary),
        inlineCodeStyle: inlineCodeStyle,
        linkStyle: linkStyle,
      ),
    ),
    _CodeBlock(:final code) => Container(
      width: double.infinity,
      padding: const EdgeInsets.symmetric(
        horizontal: ORSpace.md,
        vertical: ORSpace.sm,
      ),
      decoration: BoxDecoration(
        color: c.surfaceMuted,
        borderRadius: BorderRadius.circular(ORRadius.sm),
        border: Border.all(color: c.divider, width: 0.7),
      ),
      child: Text(code, style: codeStyle),
    ),
    _DividerBlock() => Padding(
      padding: const EdgeInsets.symmetric(vertical: ORSpace.xs),
      child: Container(height: 1, color: c.divider),
    ),
  };

  Widget _buildInlineText(
    List<_MdInline> inlines, {
    required ORColors c,
    required TextStyle style,
    required TextStyle inlineCodeStyle,
    required TextStyle linkStyle,
  }) {
    if (inlines.length == 1 && inlines.first is _TextInline) {
      return Text((inlines.first as _TextInline).text, style: style);
    }
    return Text.rich(
      TextSpan(
        style: style,
        children: _buildSpans(
          inlines,
          c: c,
          inlineCodeStyle: inlineCodeStyle,
          linkStyle: linkStyle,
        ),
      ),
    );
  }

  List<InlineSpan> _buildSpans(
    List<_MdInline> inlines, {
    required ORColors c,
    required TextStyle inlineCodeStyle,
    required TextStyle linkStyle,
    TapGestureRecognizer? linkRecognizer,
  }) {
    final spans = <InlineSpan>[];
    for (final node in inlines) {
      switch (node) {
        case _TextInline(:final text):
          spans.add(TextSpan(text: text, recognizer: linkRecognizer));
        case _StrongInline(:final children):
          spans.add(
            TextSpan(
              style: TextStyle(
                fontWeight: FontWeight.w600,
                color: linkRecognizer == null ? c.textPrimary : null,
              ),
              children: _buildSpans(
                children,
                c: c,
                inlineCodeStyle: inlineCodeStyle,
                linkStyle: linkStyle,
                linkRecognizer: linkRecognizer,
              ),
            ),
          );
        case _EmphasisInline(:final children):
          spans.add(
            TextSpan(
              style: const TextStyle(fontStyle: FontStyle.italic),
              children: _buildSpans(
                children,
                c: c,
                inlineCodeStyle: inlineCodeStyle,
                linkStyle: linkStyle,
                linkRecognizer: linkRecognizer,
              ),
            ),
          );
        case _StrikeInline(:final children):
          spans.add(
            TextSpan(
              style: const TextStyle(decoration: TextDecoration.lineThrough),
              children: _buildSpans(
                children,
                c: c,
                inlineCodeStyle: inlineCodeStyle,
                linkStyle: linkStyle,
                linkRecognizer: linkRecognizer,
              ),
            ),
          );
        case _CodeInline(:final code):
          spans.add(
            TextSpan(
              text: code,
              style: inlineCodeStyle,
              recognizer: linkRecognizer,
            ),
          );
        case _LinkInline(:final children, :final uri):
          final recognizer = TapGestureRecognizer()
            ..onTap = () => _handleTapLink(uri);
          _recognizers.add(recognizer);
          spans.add(
            TextSpan(
              style: linkStyle,
              children: _buildSpans(
                children,
                c: c,
                inlineCodeStyle: inlineCodeStyle,
                linkStyle: linkStyle,
                linkRecognizer: recognizer,
              ),
            ),
          );
      }
    }
    return spans;
  }
}

sealed class _MdBlock {
  const _MdBlock();
}

final class _HeadingBlock extends _MdBlock {
  const _HeadingBlock(this.level, this.inlines);
  final int level;
  final List<_MdInline> inlines;
}

final class _ParagraphBlock extends _MdBlock {
  const _ParagraphBlock(this.inlines);
  final List<_MdInline> inlines;
}

final class _ListItemBlock extends _MdBlock {
  const _ListItemBlock({
    required this.indent,
    required this.marker,
    required this.inlines,
  });
  final int indent;
  final String marker;
  final List<_MdInline> inlines;
}

final class _QuoteBlock extends _MdBlock {
  const _QuoteBlock(this.inlines);
  final List<_MdInline> inlines;
}

final class _CodeBlock extends _MdBlock {
  const _CodeBlock(this.code);
  final String code;
}

final class _DividerBlock extends _MdBlock {
  const _DividerBlock();
}

sealed class _MdInline {
  const _MdInline();
}

final class _TextInline extends _MdInline {
  const _TextInline(this.text);
  final String text;
}

final class _StrongInline extends _MdInline {
  const _StrongInline(this.children);
  final List<_MdInline> children;
}

final class _EmphasisInline extends _MdInline {
  const _EmphasisInline(this.children);
  final List<_MdInline> children;
}

final class _StrikeInline extends _MdInline {
  const _StrikeInline(this.children);
  final List<_MdInline> children;
}

final class _CodeInline extends _MdInline {
  const _CodeInline(this.code);
  final String code;
}

final class _LinkInline extends _MdInline {
  const _LinkInline(this.children, this.uri);
  final List<_MdInline> children;
  final Uri uri;
}

bool _isStandaloneBold(_MdBlock block) =>
    block is _ParagraphBlock &&
    block.inlines.length == 1 &&
    block.inlines.first is _StrongInline;

final _fenceOpenRe = RegExp(r'^ {0,3}(`{3,}|~{3,})');
final _htmlCommentLineRe = RegExp(r'^ {0,3}<!--.*-->\s*$');
final _dividerRe = RegExp(r'^ {0,3}(?:(?:-\s*){3,}|(?:\*\s*){3,}|(?:_\s*){3,})$');
final _headingRe = RegExp(r'^ {0,3}(#{1,6})\s+(.+?)\s*#*\s*$');
final _quoteRe = RegExp(r'^ {0,3}>\s?(.*)$');
final _unorderedListRe = RegExp(r'^( *)([-*+])\s+(.+)$');
final _orderedListRe = RegExp(r'^( *)(\d+)[.)]\s+(.+)$');

bool _startsBlock(String line) =>
    _fenceOpenRe.hasMatch(line) ||
    _htmlCommentLineRe.hasMatch(line) ||
    _dividerRe.hasMatch(line) ||
    _headingRe.hasMatch(line) ||
    _quoteRe.hasMatch(line) ||
    _unorderedListRe.hasMatch(line) ||
    _orderedListRe.hasMatch(line);

List<_MdBlock> _parseBlocks(String input) {
  final lines = input.replaceAll('\r\n', '\n').replaceAll('\r', '\n').split('\n');
  final blocks = <_MdBlock>[];
  var i = 0;

  while (i < lines.length) {
    final line = lines[i];
    if (line.trim().isEmpty || _htmlCommentLineRe.hasMatch(line)) {
      i++;
      continue;
    }

    final fenceMatch = _fenceOpenRe.firstMatch(line);
    if (fenceMatch != null) {
      final fence = fenceMatch.group(1)!;
      final closeRe = RegExp(
        '^ {0,3}${RegExp.escape(fence[0])}{${fence.length},}\\s*\$',
      );
      i++;
      final codeLines = <String>[];
      while (i < lines.length && !closeRe.hasMatch(lines[i])) {
        codeLines.add(lines[i]);
        i++;
      }
      if (i < lines.length) i++;
      blocks.add(_CodeBlock(codeLines.join('\n')));
      continue;
    }

    if (_dividerRe.hasMatch(line)) {
      blocks.add(const _DividerBlock());
      i++;
      continue;
    }

    final headingMatch = _headingRe.firstMatch(line);
    if (headingMatch != null) {
      final level = headingMatch.group(1)!.length.clamp(1, 3);
      blocks.add(_HeadingBlock(level, _parseInlines(headingMatch.group(2)!)));
      i++;
      continue;
    }

    final quoteMatch = _quoteRe.firstMatch(line);
    if (quoteMatch != null) {
      final quoteLines = <String>[];
      while (i < lines.length) {
        final match = _quoteRe.firstMatch(lines[i]);
        if (match == null) break;
        quoteLines.add(match.group(1)!);
        i++;
      }
      blocks.add(_QuoteBlock(_parseInlines(quoteLines.join('\n').trim())));
      continue;
    }

    final ulMatch = _unorderedListRe.firstMatch(line);
    if (ulMatch != null) {
      final leading = ulMatch.group(1)!.length;
      final indent = (leading ~/ 2).clamp(0, 2);
      final itemLines = <String>[ulMatch.group(3)!.trimRight()];
      i++;
      while (i < lines.length &&
          lines[i].trim().isNotEmpty &&
          !_startsBlock(lines[i]) &&
          _leadingSpaces(lines[i]) > leading) {
        itemLines.add(lines[i].trim());
        i++;
      }
      blocks.add(
        _ListItemBlock(
          indent: indent,
          marker: indent == 0 ? '•' : '◦',
          inlines: _parseInlines(itemLines.join('\n')),
        ),
      );
      continue;
    }

    final olMatch = _orderedListRe.firstMatch(line);
    if (olMatch != null) {
      final leading = olMatch.group(1)!.length;
      final indent = (leading ~/ 2).clamp(0, 2);
      final itemLines = <String>[olMatch.group(3)!.trimRight()];
      i++;
      while (i < lines.length &&
          lines[i].trim().isNotEmpty &&
          !_startsBlock(lines[i]) &&
          _leadingSpaces(lines[i]) > leading) {
        itemLines.add(lines[i].trim());
        i++;
      }
      blocks.add(
        _ListItemBlock(
          indent: indent,
          marker: '${olMatch.group(2)!}.',
          inlines: _parseInlines(itemLines.join('\n')),
        ),
      );
      continue;
    }

    final paraLines = <String>[];
    while (i < lines.length &&
        lines[i].trim().isNotEmpty &&
        !_startsBlock(lines[i])) {
      paraLines.add(lines[i].trimRight());
      i++;
    }
    if (paraLines.isNotEmpty) {
      blocks.add(_ParagraphBlock(_parseInlines(paraLines.join('\n'))));
    }
  }

  return blocks;
}

int _leadingSpaces(String line) {
  var count = 0;
  while (count < line.length && line.codeUnitAt(count) == 0x20) {
    count++;
  }
  return count;
}

bool _isAsciiWord(int codeUnit) =>
    (codeUnit >= 0x30 && codeUnit <= 0x39) ||
    (codeUnit >= 0x41 && codeUnit <= 0x5A) ||
    (codeUnit >= 0x61 && codeUnit <= 0x7A) ||
    codeUnit == 0x5F;

const _escapableChars = r'\`*_{}[]()#+-.!~|>';

bool _isEscapable(int codeUnit) =>
    _escapableChars.codeUnits.contains(codeUnit);

bool _isWhitespace(int codeUnit) =>
    codeUnit == 0x20 || codeUnit == 0x09 || codeUnit == 0x0A || codeUnit == 0x0D;

Uri? _parseSafeHttpsUri(String raw) {
  var trimmed = raw.trim();
  if (trimmed.startsWith('<') && trimmed.endsWith('>') && trimmed.length > 2) {
    trimmed = trimmed.substring(1, trimmed.length - 1).trim();
  }
  final uri = Uri.tryParse(trimmed);
  if (uri == null || uri.scheme.toLowerCase() != 'https' || uri.host.isEmpty) {
    return null;
  }
  return uri;
}

/// Parses inline Markdown spans with a recursion bound for safety.
List<_MdInline> _parseInlines(String text, {int depth = 0}) {
  if (text.isEmpty) return const [];
  if (depth > 4) return [_TextInline(text)];

  final nodes = <_MdInline>[];
  final buffer = StringBuffer();

  void flush() {
    if (buffer.isEmpty) return;
    final value = buffer.toString();
    buffer.clear();
    if (nodes.isNotEmpty && nodes.last is _TextInline) {
      nodes[nodes.length - 1] = _TextInline(
        '${(nodes.last as _TextInline).text}$value',
      );
    } else {
      nodes.add(_TextInline(value));
    }
  }

  var i = 0;
  while (i < text.length) {
    final code = text.codeUnitAt(i);

    // Backslash escape.
    if (code == 0x5C && i + 1 < text.length && _isEscapable(text.codeUnitAt(i + 1))) {
      buffer.writeCharCode(text.codeUnitAt(i + 1));
      i += 2;
      continue;
    }

    // Inline code span: `...` or ``...``.
    if (code == 0x60) {
      var ticks = 0;
      while (i + ticks < text.length && text.codeUnitAt(i + ticks) == 0x60) {
        ticks++;
      }
      final end = _findClosingTicks(text, i + ticks, ticks);
      if (end != null) {
        var content = text.substring(i + ticks, end);
        if (content.length >= 2 &&
            content.startsWith(' ') &&
            content.endsWith(' ') &&
            content.trim().isNotEmpty) {
          content = content.substring(1, content.length - 1);
        }
        flush();
        nodes.add(_CodeInline(content));
        i = end + ticks;
        continue;
      }
      buffer.write(text.substring(i, i + ticks));
      i += ticks;
      continue;
    }

    // Image ![alt](url): never fetch remote images; degrade to alt text.
    if (code == 0x21 && i + 1 < text.length && text.codeUnitAt(i + 1) == 0x5B) {
      final parsed = _tryParseBracketLink(text, i + 1);
      if (parsed != null) {
        if (parsed.label.isNotEmpty) buffer.write(parsed.label);
        i = parsed.nextIndex;
        continue;
      }
    }

    // Link [label](url).
    if (code == 0x5B) {
      final parsed = _tryParseBracketLink(text, i);
      if (parsed != null) {
        final uri = _parseSafeHttpsUri(parsed.url);
        final children = _parseInlines(parsed.label, depth: depth + 1);
        if (uri != null && children.isNotEmpty) {
          flush();
          nodes.add(_LinkInline(children, uri));
        } else if (children.isNotEmpty) {
          flush();
          nodes.addAll(children);
        }
        i = parsed.nextIndex;
        continue;
      }
    }

    // Bare https:// URL.
    if (text.startsWith('https://', i) &&
        (i == 0 || !_isAsciiWord(text.codeUnitAt(i - 1)))) {
      final bare = _scanBareHttpsUrl(text, i);
      if (bare != null) {
        final uri = _parseSafeHttpsUri(bare);
        if (uri != null) {
          flush();
          nodes.add(_LinkInline([_TextInline(bare)], uri));
          i += bare.length;
          continue;
        }
      }
    }

    // Bold + italic ***...***.
    if (text.startsWith('***', i)) {
      final end = _findClosingDelimiter(text, i + 3, '***');
      if (end != null) {
        flush();
        nodes.add(
          _StrongInline([
            _EmphasisInline(
              _parseInlines(text.substring(i + 3, end), depth: depth + 1),
            ),
          ]),
        );
        i = end + 3;
        continue;
      }
    }

    // Bold **...** or __...__.
    if (text.startsWith('**', i)) {
      final end = _findClosingDelimiter(text, i + 2, '**');
      if (end != null) {
        flush();
        nodes.add(
          _StrongInline(
            _parseInlines(text.substring(i + 2, end), depth: depth + 1),
          ),
        );
        i = end + 2;
        continue;
      }
    }
    if (text.startsWith('__', i) &&
        (i == 0 || !_isAsciiWord(text.codeUnitAt(i - 1)))) {
      final end = _findClosingDelimiter(
        text,
        i + 2,
        '__',
        requireWordBoundary: true,
      );
      if (end != null) {
        flush();
        nodes.add(
          _StrongInline(
            _parseInlines(text.substring(i + 2, end), depth: depth + 1),
          ),
        );
        i = end + 2;
        continue;
      }
    }

    // Strikethrough ~~...~~.
    if (text.startsWith('~~', i)) {
      final end = _findClosingDelimiter(text, i + 2, '~~');
      if (end != null) {
        flush();
        nodes.add(
          _StrikeInline(
            _parseInlines(text.substring(i + 2, end), depth: depth + 1),
          ),
        );
        i = end + 2;
        continue;
      }
    }

    // Italic *...* or _..._.
    if (code == 0x2A && !text.startsWith('**', i)) {
      final end = _findClosingDelimiter(text, i + 1, '*');
      if (end != null) {
        flush();
        nodes.add(
          _EmphasisInline(
            _parseInlines(text.substring(i + 1, end), depth: depth + 1),
          ),
        );
        i = end + 1;
        continue;
      }
    }
    if (code == 0x5F &&
        !text.startsWith('__', i) &&
        (i == 0 || !_isAsciiWord(text.codeUnitAt(i - 1)))) {
      final end = _findClosingDelimiter(
        text,
        i + 1,
        '_',
        requireWordBoundary: true,
      );
      if (end != null) {
        flush();
        nodes.add(
          _EmphasisInline(
            _parseInlines(text.substring(i + 1, end), depth: depth + 1),
          ),
        );
        i = end + 1;
        continue;
      }
    }

    buffer.writeCharCode(code);
    i++;
  }

  flush();
  return nodes;
}

int? _findClosingTicks(String text, int start, int count) {
  var i = start;
  while (i < text.length) {
    if (text.codeUnitAt(i) == 0x60) {
      var run = 0;
      while (i + run < text.length && text.codeUnitAt(i + run) == 0x60) {
        run++;
      }
      if (run == count) return i;
      i += run;
    } else {
      i++;
    }
  }
  return null;
}

int? _findClosingDelimiter(
  String text,
  int start,
  String delimiter, {
  bool requireWordBoundary = false,
}) {
  if (start >= text.length || _isWhitespace(text.codeUnitAt(start))) {
    return null;
  }
  var i = start;
  while (i < text.length) {
    final c = text.codeUnitAt(i);
    if (c == 0x5C && i + 1 < text.length) {
      i += 2;
      continue;
    }
    if (c == 0x60) {
      var ticks = 0;
      while (i + ticks < text.length && text.codeUnitAt(i + ticks) == 0x60) {
        ticks++;
      }
      final close = _findClosingTicks(text, i + ticks, ticks);
      i = close != null ? close + ticks : i + ticks;
      continue;
    }
    if (delimiter.length == 1 &&
        text.startsWith('$delimiter$delimiter', i)) {
      if (text.startsWith('$delimiter$delimiter$delimiter', i)) {
        final closeIndex = i + 2;
        final after = closeIndex + 1;
        final wordOk =
            !requireWordBoundary ||
            after >= text.length ||
            !_isAsciiWord(text.codeUnitAt(after));
        if (i > start && !_isWhitespace(text.codeUnitAt(i - 1)) && wordOk) {
          return closeIndex;
        }
        i += 3;
        continue;
      }
      i += 2;
      continue;
    }
    if (text.startsWith(delimiter, i) && i > start) {
      final prev = text.codeUnitAt(i - 1);
      final after = i + delimiter.length;
      if (delimiter == '**' &&
          after < text.length &&
          text.codeUnitAt(after) == 0x2A) {
        i++;
        continue;
      }
      final isLongerSameRun =
          delimiter.length == 1 &&
          after < text.length &&
          text.codeUnitAt(after) == delimiter.codeUnitAt(0);
      final wordOk =
          !requireWordBoundary ||
          after >= text.length ||
          !_isAsciiWord(text.codeUnitAt(after));
      if (!_isWhitespace(prev) && !isLongerSameRun && wordOk) {
        return i;
      }
    }
    i++;
  }
  return null;
}

({String label, String url, int nextIndex})? _tryParseBracketLink(
  String text,
  int openBracket,
) {
  var depth = 0;
  var closeBracket = -1;
  for (var i = openBracket; i < text.length; i++) {
    final c = text.codeUnitAt(i);
    if (c == 0x5C && i + 1 < text.length) {
      i++;
      continue;
    }
    if (c == 0x0A) return null;
    if (c == 0x5B) {
      depth++;
    } else if (c == 0x5D) {
      depth--;
      if (depth == 0) {
        closeBracket = i;
        break;
      }
    }
  }
  if (closeBracket < 0 ||
      closeBracket + 1 >= text.length ||
      text.codeUnitAt(closeBracket + 1) != 0x28) {
    return null;
  }
  var parenDepth = 0;
  var closeParen = -1;
  for (var i = closeBracket + 1; i < text.length; i++) {
    final c = text.codeUnitAt(i);
    if (c == 0x5C && i + 1 < text.length) {
      i++;
      continue;
    }
    if (c == 0x0A) return null;
    if (c == 0x28) {
      parenDepth++;
    } else if (c == 0x29) {
      parenDepth--;
      if (parenDepth == 0) {
        closeParen = i;
        break;
      }
    }
  }
  if (closeParen < 0) return null;
  return (
    label: text.substring(openBracket + 1, closeBracket),
    url: text.substring(closeBracket + 2, closeParen),
    nextIndex: closeParen + 1,
  );
}

String? _scanBareHttpsUrl(String text, int start) {
  const stopChars = ' \t\r\n<>[]"\'，。；！？）】》';
  var end = start;
  while (end < text.length && !stopChars.contains(text[end])) {
    end++;
  }
  var candidate = text.substring(start, end);
  while (candidate.isNotEmpty) {
    final last = candidate[candidate.length - 1];
    if ('.,;:!?'.contains(last)) {
      candidate = candidate.substring(0, candidate.length - 1);
      continue;
    }
    if (last == ')') {
      final opens = '('.allMatches(candidate).length;
      final closes = ')'.allMatches(candidate).length;
      if (closes > opens) {
        candidate = candidate.substring(0, candidate.length - 1);
        continue;
      }
    }
    break;
  }
  return candidate.length > 'https://'.length ? candidate : null;
}
