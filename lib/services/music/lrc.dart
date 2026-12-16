/// LRC 歌词解析（纯函数，docs/music/MUSIC-PLAYER-DESIGN.md 歌词适配）：
/// drpyS 音乐源 lazy 返回的 `lrc` 原文 → 按时间升序的行列表。
///
/// 支持形态：
/// - 时间标签 `[mm:ss]` / `[mm:ss.xx]` / `[mm:ss.xxx]`（分/秒均允许 1-2 位）
/// - 一行多时间标签 `[00:12.5][01:40.00]歌词`（复合行展开为多行）
/// - 元数据标签 `[ti:..][ar:..][al:..][by:..]` 跳过；`[offset:+ms/-ms]`
///   应用为整体时间偏移（正值提前 = 时间减）
/// - 纯时间标签行（间奏对齐点）保留为空文本行
/// - 无法解析的行丢弃（宽容：歌词脏数据不崩 UI）
class LrcLine {
  const LrcLine({required this.timeMs, required this.text, this.plain = false});

  final int timeMs;
  final String text;

  /// 纯文本歌词行（无时间标签）：只展示不高亮不滚动
  final bool plain;
}

/// 时间标签正则（匹配已剥方括号的标签体）：`mm:ss` / `mm:ss.xx` / `mm:ss.xxx`
final RegExp _timeTag = RegExp(r'^(\d{1,3}):(\d{1,2})(?:[.:](\d{1,3}))?$');

/// 解析 LRC 原文；空文本/全脏输入返回空列表（UI 隐藏歌词入口）
List<LrcLine> parseLrc(String raw) {
  var offsetMs = 0;
  final out = <LrcLine>[];
  final plainLines = <String>[];
  for (var line in raw.split('\n')) {
    line = line.trim();
    if (line.isEmpty) continue;

    // 头部连续时间标签（1..n 个），剩余为歌词文本
    final times = <int>[];
    while (line.startsWith('[')) {
      final close = line.indexOf(']');
      if (close < 0) break;
      final tag = line.substring(1, close);
      final m = _timeTag.firstMatch(tag);
      if (m == null) {
        // 非时间标签：仅认 offset（`offset:+/-ms`，兼容 `offset:-500` 与
        // `offset: -500`），其余元数据跳过
        if (tag.startsWith('offset')) {
          final v =
              int.tryParse(tag.substring(6).replaceAll(':', '').trim()) ?? 0;
          offsetMs = v;
        }
        line = line.substring(close + 1).trim();
        continue;
      }
      final mm = int.parse(m.group(1)!);
      final ss = int.parse(m.group(2)!);
      final frac = m.group(3) ?? '0';
      // 毫秒换算按位数补齐：.5=500ms，.05=50ms，.005=5ms
      final ms = int.parse(frac.padRight(3, '0'));
      times.add(mm * 60000 + ss * 1000 + ms);
      line = line.substring(close + 1).trim();
    }
    for (final t in times) {
      out.add(LrcLine(timeMs: t - offsetMs, text: line));
    }
    if (times.isEmpty && line.isNotEmpty) plainLines.add(line);
  }
  out.sort((a, b) => a.timeMs.compareTo(b.timeMs));
  if (out.isNotEmpty) return out;
  // 纯文本歌词（审计：纯文本当无歌词）：无时间标签也整段
  // 展示，plain 标记让 UI 不高亮/不自动滚动/点按不跳播
  return [
    for (final text in plainLines) LrcLine(timeMs: 0, text: text, plain: true),
  ];
}

/// 二分查找 [timeMs] 当前应高亮的行下标；无行/-1（未开始）
int lrcIndexAt(List<LrcLine> lines, int timeMs) {
  if (lines.isNotEmpty && lines.first.plain) return -1;
  var lo = 0, hi = lines.length - 1, ans = -1;
  while (lo <= hi) {
    final mid = (lo + hi) >> 1;
    if (lines[mid].timeMs <= timeMs) {
      ans = mid;
      lo = mid + 1;
    } else {
      hi = mid - 1;
    }
  }
  return ans;
}
