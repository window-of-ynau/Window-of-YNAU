// 零依赖高性能轻量 Markdown 渲染器（纯 Dart）。
//
// 特性：
// - 支持标题（# / ## / ###）、段落、代码块（带语言标注与一键复制）、引用块、列表、分割线、
//   以及行内粗体 / 斜体 / 行内代码 / 引用标号 `[@key]`；
// - 静态 LRU 缓存解析结果（上限 64 条），长对话滚动零重复解析；
// - 流式输出时增量渲染平滑、无重型依赖。

import 'dart:collection';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../l10n/strings.dart';
import '../theme/yunong_tokens.dart';

enum _BlockKind { heading, paragraph, code, quote, bullet, ordered, divider }

@immutable
class _MdBlock {
  const _MdBlock({
    required this.kind,
    this.text = '',
    this.level = 1,
    this.language = '',
    this.indexLabel = '',
  });

  final _BlockKind kind;
  final String text;
  final int level;
  final String language;
  final String indexLabel;
}

class _MdParseCache {
  static const int _maxEntries = 64;
  static final LinkedHashMap<String, List<_MdBlock>> _cache =
      LinkedHashMap<String, List<_MdBlock>>();

  static List<_MdBlock> parse(String raw) {
    final List<_MdBlock>? hit = _cache.remove(raw);
    if (hit != null) {
      _cache[raw] = hit;
      return hit;
    }
    final List<_MdBlock> parsed = _parseMarkdown(raw);
    _cache[raw] = parsed;
    if (_cache.length > _maxEntries) {
      _cache.remove(_cache.keys.first);
    }
    return parsed;
  }
}

List<_MdBlock> _parseMarkdown(String raw) {
  final String normalized = raw.replaceAll('\r\n', '\n');
  final List<String> lines = normalized.split('\n');
  final List<_MdBlock> blocks = <_MdBlock>[];
  final List<String> paraBuf = <String>[];

  void flushParagraph() {
    if (paraBuf.isEmpty) {
      return;
    }
    blocks.add(_MdBlock(kind: _BlockKind.paragraph, text: paraBuf.join('\n')));
    paraBuf.clear();
  }

  int i = 0;
  while (i < lines.length) {
    final String line = lines[i];
    final String trimmed = line.trim();

    if (trimmed.isEmpty) {
      flushParagraph();
      i++;
      continue;
    }

    // Fenced code block ```lang
    if (trimmed.startsWith('```')) {
      flushParagraph();
      final String lang = trimmed.substring(3).trim();
      final List<String> codeLines = <String>[];
      i++;
      while (i < lines.length && !lines[i].trim().startsWith('```')) {
        codeLines.add(lines[i]);
        i++;
      }
      if (i < lines.length && lines[i].trim().startsWith('```')) {
        i++;
      }
      blocks.add(
        _MdBlock(
          kind: _BlockKind.code,
          text: codeLines.join('\n'),
          language: lang,
        ),
      );
      continue;
    }

    // Horizontal rule
    if (trimmed == '---' || trimmed == '***' || trimmed == '___') {
      flushParagraph();
      blocks.add(const _MdBlock(kind: _BlockKind.divider));
      i++;
      continue;
    }

    // Heading (# / ## / ###)
    final RegExpMatch? heading =
        RegExp(r'^(#{1,4})\s+(.+)$').firstMatch(trimmed);
    if (heading != null) {
      flushParagraph();
      blocks.add(
        _MdBlock(
          kind: _BlockKind.heading,
          level: heading.group(1)!.length,
          text: heading.group(2)!.trim(),
        ),
      );
      i++;
      continue;
    }

    // Blockquote
    if (trimmed.startsWith('>')) {
      flushParagraph();
      final List<String> quoteLines = <String>[];
      while (i < lines.length && lines[i].trim().startsWith('>')) {
        quoteLines.add(lines[i].trim().replaceFirst(RegExp(r'^>\s?'), ''));
        i++;
      }
      blocks.add(_MdBlock(kind: _BlockKind.quote, text: quoteLines.join('\n')));
      continue;
    }

    // Bullet item
    final RegExpMatch? bullet =
        RegExp(r'^[-*•]\s+(.+)$').firstMatch(trimmed);
    if (bullet != null) {
      flushParagraph();
      blocks.add(_MdBlock(kind: _BlockKind.bullet, text: bullet.group(1)!));
      i++;
      continue;
    }

    // Ordered item
    final RegExpMatch? ordered =
        RegExp(r'^(\d+\.)\s+(.+)$').firstMatch(trimmed);
    if (ordered != null) {
      flushParagraph();
      blocks.add(
        _MdBlock(
          kind: _BlockKind.ordered,
          indexLabel: ordered.group(1)!,
          text: ordered.group(2)!,
        ),
      );
      i++;
      continue;
    }

    paraBuf.add(line);
    i++;
  }
  flushParagraph();
  return blocks;
}

/// 轻量 Markdown 展示组件。
class LiteMarkdownView extends StatelessWidget {
  const LiteMarkdownView({
    super.key,
    required this.data,
    this.baseStyle,
    this.selectable = false,
  });

  final String data;
  final TextStyle? baseStyle;
  final bool selectable;

  static final RegExp _inlinePattern = RegExp(
    r'(`[^`\n]+`|\*\*[^*\n]+\*\*|\*[^*\n]+\*|\[@[^\]]+\])',
  );

  @override
  Widget build(BuildContext context) {
    final ThemeData theme = Theme.of(context);
    final YunongTokens t = context.tokens;
    final TextStyle body =
        baseStyle ?? theme.textTheme.bodyMedium ?? TextStyle(fontSize: t.bodySize, color: t.bodyText);

    if (data.isEmpty) {
      return Text('…', style: body.copyWith(color: t.inkFaint));
    }

    final List<_MdBlock> blocks = _MdParseCache.parse(data);
    if (blocks.length == 1 && blocks.first.kind == _BlockKind.paragraph) {
      return _buildRichText(blocks.first.text, body, t);
    }

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      mainAxisSize: MainAxisSize.min,
      children: <Widget>[
        for (int i = 0; i < blocks.length; i++) ...<Widget>[
          if (i > 0)
            SizedBox(
              height: _spacingBefore(blocks[i].kind, blocks[i - 1].kind),
            ),
          _buildBlock(context, blocks[i], body, theme, t),
        ],
      ],
    );
  }

  double _spacingBefore(_BlockKind current, _BlockKind previous) {
    if ((current == _BlockKind.bullet && previous == _BlockKind.bullet) ||
        (current == _BlockKind.ordered && previous == _BlockKind.ordered)) {
      return 5;
    }
    if (current == _BlockKind.heading) {
      return 14;
    }
    return 9;
  }

  Widget _buildBlock(
    BuildContext context,
    _MdBlock block,
    TextStyle body,
    ThemeData theme,
    YunongTokens t,
  ) {
    switch (block.kind) {
      case _BlockKind.heading:
        final TextStyle? headingStyle = switch (block.level) {
          1 => theme.textTheme.titleLarge,
          2 => theme.textTheme.titleMedium,
          _ => theme.textTheme.titleSmall,
        };
        return _buildRichText(
          block.text,
          (headingStyle ?? body).copyWith(
            color: t.ink,
            fontWeight: FontWeight.w600,
          ),
          t,
        );
      case _BlockKind.paragraph:
        return _buildRichText(block.text, body, t);
      case _BlockKind.divider:
        return Padding(
          padding: const EdgeInsets.symmetric(vertical: 4),
          child: Divider(color: t.hairline, height: 1, thickness: 1),
        );
      case _BlockKind.quote:
        return Container(
          padding: const EdgeInsets.fromLTRB(12, 8, 12, 8),
          decoration: BoxDecoration(
            color: t.surfaceAlt.withValues(alpha: 0.6),
            border: Border(left: BorderSide(color: t.accent, width: 3)),
            borderRadius: const BorderRadius.only(
              topRight: Radius.circular(6),
              bottomRight: Radius.circular(6),
            ),
          ),
          child: _buildRichText(
            block.text,
            body.copyWith(color: t.inkSoft),
            t,
          ),
        );
      case _BlockKind.bullet:
        return Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: <Widget>[
            Padding(
              padding: const EdgeInsets.only(top: 8, right: 8, left: 4),
              child: Container(
                width: 5,
                height: 5,
                decoration: BoxDecoration(
                  color: t.inkSoft,
                  shape: BoxShape.circle,
                ),
              ),
            ),
            Expanded(child: _buildRichText(block.text, body, t)),
          ],
        );
      case _BlockKind.ordered:
        return Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: <Widget>[
            SizedBox(
              width: 26,
              child: Text(
                block.indexLabel,
                style: body.copyWith(
                  color: t.inkSoft,
                  fontWeight: FontWeight.w600,
                ),
              ),
            ),
            Expanded(child: _buildRichText(block.text, body, t)),
          ],
        );
      case _BlockKind.code:
        return _CodeBlockView(
          code: block.text,
          language: block.language,
        );
    }
  }

  Widget _buildRichText(String text, TextStyle style, YunongTokens t) {
    final List<InlineSpan> spans = _buildInlineSpans(text, style, t);
    final TextSpan root = TextSpan(style: style, children: spans);
    if (selectable) {
      return SelectableText.rich(root);
    }
    return Text.rich(root);
  }

  List<InlineSpan> _buildInlineSpans(
    String text,
    TextStyle base,
    YunongTokens t,
  ) {
    final List<InlineSpan> spans = <InlineSpan>[];
    int cursor = 0;
    for (final RegExpMatch m in _inlinePattern.allMatches(text)) {
      if (m.start > cursor) {
        spans.add(TextSpan(text: text.substring(cursor, m.start)));
      }
      final String token = m.group(0)!;
      if (token.startsWith('`') && token.endsWith('`') && token.length >= 2) {
        spans.add(
          TextSpan(
            text: ' ${token.substring(1, token.length - 1)} ',
            style: base.copyWith(
              fontFamily: 'monospace',
              fontSize: (base.fontSize ?? t.bodySize) - 1,
              color: t.ink,
              backgroundColor: t.surfaceAlt,
            ),
          ),
        );
      } else if (token.startsWith('**') &&
          token.endsWith('**') &&
          token.length >= 4) {
        spans.add(
          TextSpan(
            text: token.substring(2, token.length - 2),
            style: base.copyWith(fontWeight: FontWeight.w600, color: t.ink),
          ),
        );
      } else if (token.startsWith('*') &&
          token.endsWith('*') &&
          token.length >= 2) {
        spans.add(
          TextSpan(
            text: token.substring(1, token.length - 1),
            style: base.copyWith(fontStyle: FontStyle.italic),
          ),
        );
      } else if (token.startsWith('[@') && token.endsWith(']')) {
        spans.add(
          TextSpan(
            text: token,
            style: base.copyWith(
              fontSize: (base.fontSize ?? t.bodySize) - 1,
              fontWeight: FontWeight.w600,
              color: t.accent,
              backgroundColor: t.accentWash,
            ),
          ),
        );
      } else {
        spans.add(TextSpan(text: token));
      }
      cursor = m.end;
    }
    if (cursor < text.length) {
      spans.add(TextSpan(text: text.substring(cursor)));
    }
    return spans;
  }
}

class _CodeBlockView extends StatefulWidget {
  const _CodeBlockView({required this.code, required this.language});

  final String code;
  final String language;

  @override
  State<_CodeBlockView> createState() => _CodeBlockViewState();
}

class _CodeBlockViewState extends State<_CodeBlockView> {
  bool _copied = false;

  Future<void> _copy() async {
    await Clipboard.setData(ClipboardData(text: widget.code));
    if (!mounted) {
      return;
    }
    setState(() => _copied = true);
    await Future<void>.delayed(const Duration(seconds: 2));
    if (mounted) {
      setState(() => _copied = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final YunongTokens t = context.tokens;
    return Container(
      decoration: BoxDecoration(
        color: t.surfaceAlt,
        borderRadius: BorderRadius.circular(t.radiusS),
        border: Border.all(color: t.hairline, width: 1),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: <Widget>[
          Container(
            padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
            decoration: BoxDecoration(
              border: Border(bottom: BorderSide(color: t.hairline, width: 1)),
            ),
            child: Row(
              children: <Widget>[
                Expanded(
                  child: Text(
                    widget.language.isEmpty ? 'code' : widget.language,
                    style: TextStyle(
                      fontSize: 11.5,
                      fontFamily: 'monospace',
                      color: t.inkSoft,
                    ),
                  ),
                ),
                InkWell(
                  onTap: _copy,
                  borderRadius: BorderRadius.circular(4),
                  child: Padding(
                    padding:
                        const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
                    child: Row(
                      mainAxisSize: MainAxisSize.min,
                      children: <Widget>[
                        Icon(
                          _copied ? Icons.check : Icons.content_copy_outlined,
                          size: 13,
                          color: _copied ? t.accent : t.inkSoft,
                        ),
                        const SizedBox(width: 4),
                        Text(
                          _copied ? UiS.copied : UiS.copyCode,
                          style: TextStyle(
                            fontSize: 11.5,
                            color: _copied ? t.accent : t.inkSoft,
                          ),
                        ),
                      ],
                    ),
                  ),
                ),
              ],
            ),
          ),
          SingleChildScrollView(
            scrollDirection: Axis.horizontal,
            padding: const EdgeInsets.all(12),
            child: Text(
              widget.code,
              style: TextStyle(
                fontFamily: 'monospace',
                fontSize: 13,
                height: 1.55,
                color: t.ink,
              ),
            ),
          ),
        ],
      ),
    );
  }
}
