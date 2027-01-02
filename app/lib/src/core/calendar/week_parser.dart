// 纯 Dart 周次解析与学期日期换算（v2 纯 Dart 迁移）。
//
// 审计修复：旧 Rust/Dart 实现把「单/双」标记作用于整段字符串，导致
// `"1-8单,2-16双"` 同时命中 odd_only 与 even_only → 返回空列表。
// 本模块按逗号/分号拆分 token，**逐 token 独立判定奇偶**，最后统一排序去重。

/// 最大合理周次上限（防止畸形输入如 `1-999999999` 消耗内存）。
const int kMaxReasonableWeek = 60;

final RegExp _tokenSeparatorRe = RegExp(r'[,，、;；]+');
final RegExp _rangeSeparatorRe = RegExp(r'[-－~～—–至]');
final RegExp _isoDateRe = RegExp(r'^(\d{4})-(\d{2})-(\d{2})$');

/// 把全角数字 `０-９` 归一化为 ASCII `0-9`。
String _normalizeFullwidthDigits(String input) {
  final StringBuffer out = StringBuffer();
  for (final int unit in input.codeUnits) {
    if (unit >= 0xFF10 && unit <= 0xFF19) {
      out.writeCharCode(unit - 0xFF10 + 0x30);
    } else {
      out.writeCharCode(unit);
    }
  }
  return out.toString();
}

/// 解析教务周次表达式，返回升序去重的周号列表（1 基）。
///
/// 支持：
/// - `"1-16周"`、`"第1-12周"`、`"3,5,7-9"`
/// - `"1-8(单)"`、`"2-10双周"`、`"1-8单,2-16双"`（逐 token 独立判奇偶）
/// - 全角标点 `，`、`、`、`～`、`—`、`（`、`）`、`０-９`
/// - 无法解析的片段被安全跳过（绝不抛异常）
List<int> parseWeeks(String spec) {
  if (spec.trim().isEmpty) {
    return const <int>[];
  }

  final String normalized = _normalizeFullwidthDigits(spec)
      .replaceAll('（', '(')
      .replaceAll('）', ')')
      .replaceAll('［', '[')
      .replaceAll('］', ']');

  final Set<int> weeks = <int>{};
  for (final String rawToken in normalized.split(_tokenSeparatorRe)) {
    final String token = rawToken.trim();
    if (token.isEmpty) {
      continue;
    }

    // 关键修复：奇偶判定严格限定在当前 token 内，不跨逗号污染其它分段。
    final bool oddOnly = token.contains('单');
    final bool evenOnly = token.contains('双');
    if (oddOnly && evenOnly) {
      // 同一分段同时出现单和双属于自相矛盾输入，跳过该分段。
      continue;
    }

    final String cleaned = token
        .replaceAll('第', '')
        .replaceAll('周', '')
        .replaceAll('单', '')
        .replaceAll('双', '')
        .replaceAll('(', '')
        .replaceAll(')', '')
        .replaceAll('[', '')
        .replaceAll(']', '')
        .replaceAll(RegExp(r'\s+'), '');

    if (cleaned.isEmpty) {
      continue;
    }

    final Match? rangeMatch = _rangeSeparatorRe.firstMatch(cleaned);
    final int start;
    final int end;
    if (rangeMatch != null) {
      final String left = cleaned.substring(0, rangeMatch.start);
      final String right = cleaned.substring(rangeMatch.end);
      final int? a = int.tryParse(left);
      final int? b = int.tryParse(right);
      if (a == null || b == null) {
        continue;
      }
      start = a <= b ? a : b;
      end = a <= b ? b : a;
    } else {
      final int? single = int.tryParse(cleaned);
      if (single == null) {
        continue;
      }
      start = single;
      end = single;
    }

    if (end < 1 || start > kMaxReasonableWeek) {
      continue;
    }
    final int clampedStart = start < 1 ? 1 : start;
    final int clampedEnd = end > kMaxReasonableWeek ? kMaxReasonableWeek : end;

    for (int w = clampedStart; w <= clampedEnd; w++) {
      if (oddOnly && w.isEven) {
        continue;
      }
      if (evenOnly && w.isOdd) {
        continue;
      }
      weeks.add(w);
    }
  }

  final List<int> sorted = weeks.toList(growable: false)..sort();
  return sorted;
}

/// 把周号集合压缩为紧凑区间字符串：`{1..16}` → `"1-16"`，`{1..8,10..16}` → `"1-8,10-16"`。
String compressWeeks(Iterable<int> weeks) {
  final List<int> sorted = weeks.where((int w) => w > 0).toSet().toList()..sort();
  if (sorted.isEmpty) {
    return '';
  }
  final List<String> parts = <String>[];
  int start = sorted.first;
  int end = sorted.first;
  for (int i = 1; i < sorted.length; i++) {
    final int next = sorted[i];
    if (next == end + 1) {
      end = next;
    } else {
      parts.add(end > start ? '$start-$end' : '$start');
      start = next;
      end = next;
    }
  }
  parts.add(end > start ? '$start-$end' : '$start');
  return parts.join(',');
}

/// 某周次表达式在第 [week] 周（1 基）是否有课。
bool occursInWeekSpec(String spec, int week) {
  if (week < 1) {
    return false;
  }
  return parseWeeks(spec).contains(week);
}

/// 严格解析 ISO 日期 `YYYY-MM-DD`。
///
/// 拒绝空串、非法格式以及日历上不存在的日期（如 `2026-02-31`、`2026-02-29`、
/// `2026-04-31`、`2026-13-01`），绝不静默进位或回退到默认日期。
DateTime? parseIsoDate(String raw) {
  final String text = raw.trim();
  final Match? match = _isoDateRe.firstMatch(text);
  if (match == null) {
    return null;
  }
  final int? year = int.tryParse(match.group(1)!);
  final int? month = int.tryParse(match.group(2)!);
  final int? day = int.tryParse(match.group(3)!);
  if (year == null || month == null || day == null) {
    return null;
  }
  if (month < 1 || month > 12 || day < 1 || day > 31) {
    return null;
  }
  // 用 UTC 构造并反向校验年月日，彻底杜绝 DateTime(2026, 2, 31) → 2026-03-03 的静默进位。
  final DateTime utc = DateTime.utc(year, month, day);
  if (utc.year != year || utc.month != month || utc.day != day) {
    return null;
  }
  return DateTime(year, month, day);
}

/// 把任意日期归一化到其所在自然周的周一（本地 00:00）。
DateTime mondayOfDate(DateTime date) {
  final DateTime utc = DateTime.utc(date.year, date.month, date.day);
  final DateTime mondayUtc = utc.subtract(Duration(days: utc.weekday - DateTime.monday));
  return DateTime(mondayUtc.year, mondayUtc.month, mondayUtc.day);
}

/// 计算 `(termStart, week, weekday)` 对应的具体日期。
///
/// - `termStart` 自动锚定到其所在周的周一；
/// - `week` 从 1 开始，`weekday` 范围 `1=周一 … 7=周日`；
/// - 非法 `week` 或 `weekday` 返回 `null`。
DateTime? dateForWeekAndWeekday({
  required DateTime termStart,
  required int week,
  required int weekday,
}) {
  if (week < 1 || weekday < 1 || weekday > 7) {
    return null;
  }
  final DateTime monday = mondayOfDate(termStart);
  final DateTime mondayUtc = DateTime.utc(monday.year, monday.month, monday.day);
  final int offsetDays = (week - 1) * 7 + (weekday - 1);
  final DateTime targetUtc = mondayUtc.add(Duration(days: offsetDays));
  return DateTime(targetUtc.year, targetUtc.month, targetUtc.day);
}

/// 计算 [date] 在以 [termStart]（自动锚定周一）为第 1 周时的周次（1 基）。
///
/// 开学前返回 `null`。使用 UTC 日历日做差，避免夏令时切换导致少算一天。
int? weekNumberForDate({
  required DateTime termStart,
  required DateTime date,
}) {
  final DateTime monday = mondayOfDate(termStart);
  final DateTime startUtc = DateTime.utc(monday.year, monday.month, monday.day);
  final DateTime dateUtc = DateTime.utc(date.year, date.month, date.day);
  final int diffDays = dateUtc.difference(startUtc).inDays;
  if (diffDays < 0) {
    return null;
  }
  return diffDays ~/ 7 + 1;
}

/// 格式化为 `YYYY-MM-DD`。
String formatIsoDateYmd(DateTime date) {
  final String y = date.year.toString().padLeft(4, '0');
  final String m = date.month.toString().padLeft(2, '0');
  final String d = date.day.toString().padLeft(2, '0');
  return '$y-$m-$d';
}
