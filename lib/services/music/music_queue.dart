import 'dart:math' show Random;

import 'package:ds_player/models/common/play_repeat_mode.dart';

import 'package:ds_player/services/music/music_track.dart';

/// 播放方式一键切换的纯状态机（四档环：顺序播放→列表循环→单曲循环
/// →随机播放→顺序播放，2026-12-14 xu 定：音乐就这四种）。
/// 旧五态环里的「播完停止」音乐侧退役：持久化里若还停在 stop，
/// 一律按顺序播放起环（控制器 onInit 同步迁移）。进入随机时 mode
/// 落 sequence，退出随机直接回顺序播放，状态对始终自洽。
({PlayRepeatMode mode, bool shuffle}) musicCycleMode(
    PlayRepeatMode mode, bool shuffle) {
  if (shuffle) {
    return (mode: PlayRepeatMode.sequence, shuffle: false);
  }
  switch (mode) {
    case PlayRepeatMode.sequence:
    case PlayRepeatMode.stop:
      return (mode: PlayRepeatMode.listLoop, shuffle: false);
    case PlayRepeatMode.listLoop:
      return (mode: PlayRepeatMode.oneLoop, shuffle: false);
    case PlayRepeatMode.oneLoop:
      return (mode: PlayRepeatMode.sequence, shuffle: true);
  }
}

/// 队列推进状态机（纯逻辑，离线可测）：顺序/列表循环/单曲循环（复用
/// PlayRepeatMode 语义，stop 仅作旧持久化兼容）
/// + 随机。随机实现为「洗牌序列」——保持当前位置重排后续顺序，prev 退回
/// 刚才那首，与主流音乐 App 手感一致。
class MusicQueue {
  final List<MusicTrack> tracks;
  int index;
  PlayRepeatMode mode;
  bool shuffle;

  /// 随机序（shuffle=true 时的播放顺序，元素为 tracks 下标，恒含当前 index）
  List<int> _order = const [];
  Random random;

  MusicQueue({
    List<MusicTrack>? tracks,
    this.index = 0,
    this.mode = PlayRepeatMode.listLoop,
    this.shuffle = false,
    Random? random,
  })  : tracks = tracks ?? [],
        random = random ?? Random() {
    if (shuffle) _reshuffle();
  }

  /// 随机序快照（正在播放恢复保留顺序用，只读副本）
  List<int> get order => List.unmodifiable(_order);

  /// 恢复随机序：按保存顺序排，缺失下标按原序补尾、越界/重复丢弃，
  /// 当前曲位置原样保留，下一首与退出前一致
  void restoreOrder(List<int> saved) {
    final seen = <int>{};
    final order = <int>[
      for (final i in saved)
        if (i >= 0 && i < tracks.length && seen.add(i)) i,
      for (var i = 0; i < tracks.length; i++)
        if (seen.add(i)) i,
    ];
    _order = order;
  }

  MusicTrack? get current =>
      tracks.isEmpty ? null : tracks[index.clamp(0, tracks.length - 1)];

  /// 活跃轨道（非置灰、非占位失败）下标列表
  List<int> aliveIndices() => [
        for (var i = 0; i < tracks.length; i++)
          if (!tracks[i].dead) i,
      ];

  /// 当前播放位置在活跃序列中的序号（播放列表「12/36」显示用）
  int get positionAmongAlive {
    final alive = aliveIndices();
    final pos = alive.indexOf(index);
    return pos < 0 ? 0 : pos;
  }

  void _reshuffle() {
    final order = List<int>.generate(tracks.length, (i) => i)..shuffle(random);
    // 当前曲目提到随机序首位：随机后不跳走，从当前继续
    _order = order;
  }

  /// 随机序中的下一个下标（到尾回绕）；无活跃轨道返回 null
  int? _shuffleNext() {
    if (tracks.isEmpty) return null;
    final pos = _order.indexOf(index);
    if (pos < 0) {
      _reshuffle();
      return _order.isNotEmpty ? _order[0] : null;
    }
    return _order[(pos + 1) % _order.length];
  }

  /// 随机序中的上一个下标
  int? _shufflePrev() {
    if (tracks.isEmpty) return null;
    final pos = _order.indexOf(index);
    if (pos < 0) {
      _reshuffle();
      return _order.isNotEmpty ? _order.last : null;
    }
    return _order[(pos - 1 + _order.length) % _order.length];
  }

  /// 单曲播完事件后的下一首下标（null=按模式停止）。
  /// - stop：停；sequence：顺序到队尾停；listLoop：回绕；oneLoop：当前曲；
  /// - shuffle：随机序回绕（dead 轨跳过由调用方循环消费）
  int? nextAfterComplete() {
    if (tracks.isEmpty) return null;
    if (shuffle) return _shuffleNext();
    switch (mode) {
      case PlayRepeatMode.stop:
        return null;
      case PlayRepeatMode.oneLoop:
        return index;
      case PlayRepeatMode.sequence:
        return index + 1 < tracks.length ? index + 1 : null;
      case PlayRepeatMode.listLoop:
        return (index + 1) % tracks.length;
    }
  }

  /// 用户手动「下一首」（stop/sequence 到尾也回绕——手动切歌不受模式终止约束，
  /// 与主流音乐 App 一致）；oneLoop 手动也前进
  int? nextManual() {
    if (tracks.isEmpty) return null;
    if (shuffle) return _shuffleNext();
    return (index + 1) % tracks.length;
  }

  /// 用户手动「上一首」
  int? prevManual() {
    if (tracks.isEmpty) return null;
    if (shuffle) return _shufflePrev();
    return (index - 1 + tracks.length) % tracks.length;
  }

  /// 跳到下标（夹取范围）
  void jump(int i) {
    if (tracks.isEmpty) return;
    index = i.clamp(0, tracks.length - 1);
  }

  /// 切随机开/关：开启时重洗（当前曲首位），关闭时回到原顺序
  void setShuffle(bool on) {
    if (shuffle == on) return;
    shuffle = on;
    if (on) {
      _reshuffle();
    }
  }

  /// 整表替换（「我的音乐」播放全部等）：index 定位到 [startIndex]（找不到=-1
  /// 时落 0）
  void replaceAll(List<MusicTrack> newTracks, {int startIndex = 0}) {
    tracks
      ..clear()
      ..addAll(newTracks);
    final hit = newTracks.isEmpty
        ? -1
        : startIndex >= 0 && startIndex < newTracks.length
            ? startIndex
            : 0;
    index = hit < 0 ? 0 : hit;
    if (shuffle) _reshuffle();
  }

  /// 从 [from] 起连续找下一个活跃轨道（含 [from] 自身优先，最多绕一圈）。
  /// 返回下标；全 dead 返回 null。推进消费用：resolved 解析出非音频产物时
  /// 当前轨置灰后调用本方法自动跳过
  int? nextAliveFrom(int from) {
    if (tracks.isEmpty) return null;
    final n = tracks.length;
    for (var k = 0; k < n; k++) {
      final i = (from + k) % n;
      if (!tracks[i].dead) return i;
    }
    return null;
  }

  /// 移除下标 [i] 的轨道（播放列表行尾 ×）。返回是否移除了当前轨；
  /// 移除当前轨时 index 停在原位（下一首顶上来），到队尾则回退一格。
  /// 随机序下标会整体错位，移除后按新 index 重洗（当前曲仍首位）。
  bool removeAt(int i) {
    if (i < 0 || i >= tracks.length) return false;
    final wasCurrent = i == index;
    tracks.removeAt(i);
    if (tracks.isEmpty) {
      index = 0;
      _order = const [];
      return wasCurrent;
    }
    if (i < index) index--;
    if (index >= tracks.length) index = tracks.length - 1;
    if (shuffle) _reshuffle();
    return wasCurrent;
  }

  /// 出错轨归因定位：对象身份优先（起播轮从队列取出的就是该对象），
  /// id 兜底（对象可能已被 resolved/asBroken 副本替换）。找不到返回 -1——
  /// 调用方按「无推进基准」处理，**不得用当前 index 顶替**：起播失败链
  /// 推进很快，index 已指向别的轨，顶替即串轨误杀好轨（2026-10-08）
  int indexOfTrack(MusicTrack track) {
    var i = tracks.indexWhere((t) => identical(t, track));
    if (i < 0) i = tracks.indexWhere((t) => t.id == track.id);
    return i;
  }
}
