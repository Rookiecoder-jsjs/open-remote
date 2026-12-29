// SPDX-License-Identifier: GPL-3.0-only
// OpenRemote original portions only. Copyright (c) 2026 pepedd864.
// See LICENSE and NOTICE (GPLv3 section 7(b) attribution). No warranty.
// Third-party materials retain their own licenses. See THIRD_PARTY.md.

import 'package:flutter/gestures.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:openremote_app/dialogs/release_notes_markdown.dart';
import 'package:openremote_ui/openremote_ui.dart';

Widget _wrap(Widget child) => MaterialApp(
  theme: ORTheme.build(brightness: Brightness.light),
  home: Scaffold(
    body: Padding(padding: const EdgeInsets.all(16), child: child),
  ),
);

List<TextSpan> _leafSpans(InlineSpan root) {
  final result = <TextSpan>[];
  void visit(InlineSpan span, TextStyle? inherited, GestureRecognizer? rec) {
    if (span is! TextSpan) return;
    final style = inherited?.merge(span.style) ?? span.style;
    final recognizer = span.recognizer ?? rec;
    if (span.text != null) {
      result.add(
        TextSpan(text: span.text, style: style, recognizer: recognizer),
      );
    }
    for (final child in span.children ?? const <InlineSpan>[]) {
      visit(child, style, recognizer);
    }
  }

  visit(root, null, null);
  return result;
}

void main() {
  testWidgets('renders headings, lists, quote, divider and fenced code block', (
    tester,
  ) async {
    const markdown = '''
# OpenRemote v0.4.2

## 新增功能
- 支持 **Markdown** 渲染与 `inline_code`
  - 子列表项
- 保留 open_remote_app 下划线

### 升级步骤
1. 下载安装包
2. 运行以下命令

```bash
sudo apt install ./open-remote-linux-x64.deb
```

> 提示：升级期间连接会短暂断开。

---

常规段落含 *斜体*、~~删除线~~ 与 \\*转义星号\\*。
''';

    await tester.pumpWidget(_wrap(const ReleaseNotesMarkdown(data: markdown)));

    expect(find.text('OpenRemote v0.4.2'), findsOneWidget);
    expect(find.text('新增功能'), findsOneWidget);
    expect(find.text('升级步骤'), findsOneWidget);
    expect(find.text('•'), findsNWidgets(2));
    expect(find.text('◦'), findsOneWidget);
    expect(find.text('1.'), findsOneWidget);
    expect(find.text('2.'), findsOneWidget);
    expect(
      find.text('sudo apt install ./open-remote-linux-x64.deb'),
      findsOneWidget,
    );
    expect(find.text('提示：升级期间连接会短暂断开。'), findsOneWidget);
    expect(find.text('保留 open_remote_app 下划线'), findsOneWidget);

    final h1 = tester.widget<Text>(find.text('OpenRemote v0.4.2'));
    final h2 = tester.widget<Text>(find.text('新增功能'));
    expect(h1.style!.fontWeight, FontWeight.w700);
    expect(h1.style!.fontSize!, greaterThan(h2.style!.fontSize!));

    final richItem = tester.widget<RichText>(
      find.textContaining('支持 Markdown', findRichText: true),
    );
    final itemLeaves = _leafSpans(richItem.text);
    final boldSpan = itemLeaves.firstWhere((s) => s.text == 'Markdown');
    final codeSpan = itemLeaves.firstWhere((s) => s.text == 'inline_code');
    expect(boldSpan.style?.fontWeight, FontWeight.w600);
    expect(codeSpan.style?.fontFamily, 'Menlo');

    final para = tester.widget<RichText>(
      find.textContaining('常规段落含', findRichText: true),
    );
    final paraLeaves = _leafSpans(para.text);
    expect(
      paraLeaves.firstWhere((s) => s.text == '斜体').style?.fontStyle,
      FontStyle.italic,
    );
    expect(
      paraLeaves.firstWhere((s) => s.text == '删除线').style?.decoration,
      TextDecoration.lineThrough,
    );
    expect(
      paraLeaves.map((s) => s.text).join(),
      '常规段落含 斜体、删除线 与 *转义星号*。',
    );
  });

  testWidgets('handles nested bold/italic emphasis and keeps math stars plain', (
    tester,
  ) async {
    const markdown =
        '**bold *and italic***, *italic **and bold***, ***both***, 2 * 3 * 4';
    await tester.pumpWidget(_wrap(const ReleaseNotesMarkdown(data: markdown)));

    final rich = tester.widget<RichText>(
      find.textContaining('bold and italic', findRichText: true),
    );
    final leaves = _leafSpans(rich.text);
    expect(
      leaves.map((s) => s.text).join(),
      'bold and italic, italic and bold, both, 2 * 3 * 4',
    );
    final boldItalic = leaves.firstWhere((s) => s.text == 'and italic');
    expect(boldItalic.style?.fontWeight, FontWeight.w600);
    expect(boldItalic.style?.fontStyle, FontStyle.italic);

    final both = leaves.firstWhere((s) => s.text == 'both');
    expect(both.style?.fontWeight, FontWeight.w600);
    expect(both.style?.fontStyle, FontStyle.italic);
  });

  testWidgets(
    'only https links are clickable and remote images degrade to alt text',
    (tester) async {
      final tapped = <Uri>[];
      const markdown = '''
详见 [发布说明](https://example.com/releases/v1) 或 https://example.com/docs。
非法链接 [点我](javascript:alert(1)) 和 [明文](http://plain.example/x)。
![预览图](https://example.com/preview.png)
''';

      await tester.pumpWidget(
        _wrap(
          ReleaseNotesMarkdown(data: markdown, onTapLink: tapped.add),
        ),
      );

      expect(find.byType(Image), findsNothing);
      expect(
        find.textContaining('预览图', findRichText: true),
        findsOneWidget,
      );

      final rich = tester.widget<RichText>(
        find.textContaining('发布说明', findRichText: true),
      );
      final leaves = _leafSpans(rich.text);

      final mdLink = leaves.firstWhere((s) => s.text == '发布说明');
      final bareLink = leaves.firstWhere(
        (s) => s.text == 'https://example.com/docs',
      );
      final jsLink = leaves.firstWhere((s) => s.text!.contains('点我'));
      final httpLink = leaves.firstWhere((s) => s.text!.contains('明文'));

      expect(mdLink.recognizer, isA<TapGestureRecognizer>());
      expect(bareLink.recognizer, isA<TapGestureRecognizer>());
      expect(jsLink.recognizer, isNull);
      expect(httpLink.recognizer, isNull);

      (mdLink.recognizer! as TapGestureRecognizer).onTap!();
      (bareLink.recognizer! as TapGestureRecognizer).onTap!();
      expect(tapped, [
        Uri.parse('https://example.com/releases/v1'),
        Uri.parse('https://example.com/docs'),
      ]);
    },
  );

  testWidgets('ignores standalone HTML comment lines like <!-- cnb -->', (
    tester,
  ) async {
    const markdown = '''
<!-- cnb -->
**macOS**
- 修复锁屏问题
<!-- /cnb -->
''';
    await tester.pumpWidget(_wrap(const ReleaseNotesMarkdown(data: markdown)));
    expect(find.textContaining('<!--', findRichText: true), findsNothing);
    expect(find.textContaining('macOS', findRichText: true), findsOneWidget);
    expect(find.text('修复锁屏问题'), findsOneWidget);
  });
}
