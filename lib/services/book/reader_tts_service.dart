import 'dart:async' show unawaited;

import 'package:ds_player/pages/reader/reader_controller.dart';
import 'package:ds_player/services/book/legado_content_image.dart';
import 'package:ds_player/utils/storage.dart';
import 'package:ds_player/utils/storage_key.dart';
import 'package:flutter/foundation.dart' show debugPrint;
import 'package:flutter_tts/flutter_tts.dart';
import 'package:get/get.dart';

/// 听书（系统 TTS）：朗读当前章节，按句切块逐块 speak（await 完成再
/// 下一块），章末自动翻下一章续读，最后一章读完自动停。
/// 暂停 = stop 引擎 + 记块序号，继续时从该块重读（Android 系统 TTS
/// 无可靠 pause，此法全机型一致）。退出阅读页由 view 调 stop。
/// 后台保活为尽力而为：不另起前台服务（音乐的 audio_service 不动），
/// 部分 ROM 切后台/锁屏可能杀 TTS，属系统限制。
class ReaderTtsService {
  ReaderTtsService._();

  static final ReaderTtsService instance = ReaderTtsService._();

  final FlutterTts _tts = FlutterTts();
  bool _initialized = false;

  /// 是否在听书会话中（播放或暂停都算，控制条显隐依据）
  final active = false.obs;

  /// 是否正在发声（false + active = 已暂停）
  final playing = false.obs;

  /// 语速倍率 0.5–2.0（落盘记忆）
  final rate = 1.0.obs;

  /// 当前朗读章节名（控制条展示）
  final chapterTitle = ''.obs;

  bool _paused = false;
  ReaderController? _reader;
  List<String> _chunks = const [];
  int _chunkIndex = 0;

  /// 会话代次：stop/重开即 +1，旧朗读循环见代次变化自行退出
  int _generation = 0;

  Future<void> _ensureInit() async {
    if (_initialized) return;
    _initialized = true;
    final saved = GStorage.setting.get(SettingBoxKey.readerTtsRate);
    if (saved is num) rate.value = saved.toDouble().clamp(0.5, 2.0);
    try {
      await _tts.awaitSpeakCompletion(true);
      await _tts.setLanguage('zh-CN');
      await _tts.setVolume(1);
      await _tts.setPitch(1);
      await _applyRate();
    } catch (e) {
      debugPrint('[readerTts] init failed: $e');
    }
  }

  /// flutter_tts 语速标尺 0.5 = 正常，倍率换算后夹在 0.1–1.0
  Future<void> _applyRate() async {
    try {
      await _tts.setSpeechRate((0.5 * rate.value).clamp(0.1, 1.0));
    } catch (_) {}
  }

  /// 开始听书：从当前章节开头朗读（已有会话先停旧的）
  Future<void> start(ReaderController reader) async {
    await _ensureInit();
    await stop();
    _reader = reader;
    _paused = false;
    final gen = ++_generation;
    active.value = true;
    unawaited(_runLoop(gen));
  }

  Future<void> _runLoop(int gen) async {
    var emptyStreak = 0;
    while (gen == _generation && active.value) {
      final reader = _reader;
      final content = reader?.novel.value;
      if (reader == null || content == null) break;
      final startChapter = reader.chapterIndex;
      chapterTitle.value = content.title;
      _chunks = chunkText(content.title, content.content);
      _chunkIndex = 0;
      if (_chunks.isEmpty) {
        // 空章（无标题无正文/只有图片占位）：连跳几章就停，
        // 不瞬间翻完整本书；每章也留一点间隔
        emptyStreak++;
        if (emptyStreak >= 3 ||
            reader.chapterIndex >= reader.chapterTotal - 1) {
          break;
        }
        await Future<void>.delayed(const Duration(milliseconds: 600));
        if (gen != _generation) return;
        if (reader.chapterIndex != startChapter) continue;
        await reader.nextChapter();
        // 失败/超时走 break 落到循环后清理：旧版 return 绕过
        // active/playing 复位，控制条卡在「听书中」假状态
        if (!await _waitChapter(gen, reader, startChapter)) break;
        continue;
      }
      emptyStreak = 0;
      final finishedChapter = await _speakChunks(gen, startChapter);
      if (gen != _generation) return;
      // 朗读中用户手动翻了章：跟随新章从头读，不再按旧章
      // 位置 nextChapter 把新章跳过去（脱节跳章）
      if (reader.chapterIndex != startChapter) continue;
      if (!finishedChapter) break;
      // 章末：还有下一章自动翻章续读，翻章失败（已是最后一章）即停
      if (reader.chapterIndex >= reader.chapterTotal - 1) break;
      await reader.nextChapter();
      if (reader.chapterIndex == startChapter) break;
      if (!await _waitChapter(gen, reader, startChapter)) break;
    }
    if (gen == _generation) {
      active.value = false;
      playing.value = false;
    }
  }

  /// 等新章正文落位：按章号+正文对象变化判定（旧版只比标题，
  /// 同名章/加载失败时会把旧章重读或误判）。超时返回 false 停。
  Future<bool> _waitChapter(
      int gen, ReaderController reader, int fromChapter) async {
    var waited = 0;
    while (reader.chapterIndex == fromChapter ||
        reader.loading.value ||
        reader.novel.value == null) {
      if (waited >= 50) return false;
      await Future<void>.delayed(const Duration(milliseconds: 200));
      waited++;
      if (gen != _generation) return false;
      if (reader.error.value.isNotEmpty) return false;
    }
    return true;
  }

  /// 逐块朗读当前章；返回 true = 整章读完，false = 被暂停/
  /// 停止/手动翻章打断
  Future<bool> _speakChunks(int gen, int startChapter) async {
    while (_chunkIndex < _chunks.length) {
      if (gen != _generation || !active.value) return false;
      if (_reader?.chapterIndex != startChapter) {
        try {
          await _tts.stop();
        } catch (_) {}
        return false;
      }
      if (_paused) {
        // 暂停中：等 resume 把 playing 置回 true（轮询，免 completer 泄漏）
        await Future<void>.delayed(const Duration(milliseconds: 250));
        continue;
      }
      playing.value = true;
      try {
        await _tts.speak(_chunks[_chunkIndex]);
      } catch (e) {
        debugPrint('[readerTts] speak failed: $e');
        return false;
      }
      if (gen != _generation) return false;
      if (_reader?.chapterIndex != startChapter) return false;
      // speak 完成有两种：真读完 / 暂停 stop 打断——后者不推进块序号，
      // 继续时重读本块
      if (_paused) continue;
      _chunkIndex++;
    }
    return true;
  }

  /// 暂停（记块序号，继续时重读当前块）
  Future<void> pause() async {
    if (!active.value) return;
    _paused = true;
    playing.value = false;
    try {
      await _tts.stop();
    } catch (_) {}
  }

  /// 继续朗读
  void resume() {
    if (!active.value) return;
    _paused = false;
    playing.value = true;
  }

  /// 停止听书会话（退出阅读页/关控制条）
  Future<void> stop() async {
    _generation++;
    _paused = false;
    active.value = false;
    playing.value = false;
    _chunks = const [];
    _chunkIndex = 0;
    try {
      await _tts.stop();
    } catch (_) {}
  }

  /// 调语速（立即生效于下一块；当前块不打断）
  Future<void> setRate(double value) async {
    rate.value = value.clamp(0.5, 2.0);
    GStorage.setting.put(SettingBoxKey.readerTtsRate, rate.value);
    await _applyRate();
  }

  /// 正文切块：标题一块，正文按段落→句子切，每块不超过约 160 字
  /// （系统 TTS 单次朗读长度上限各机型不一，短块最稳）。
  /// 正文为空（只有标题/图片占位/标点）返回空表：旧版标题
  /// 块让 chunks 永不为空，调用方空章连跳守卫是死代码，
  /// 空章会逐章只读标题一路翻完整本书。
  static List<String> chunkText(String title, String content) {
    final body = <String>[];
    final sentenceRe = RegExp(r'[^。！？；…\n]+[。！？；…]*');
    // 正文插图占位不朗读
    for (final para
        in LegadoContentImage.strip(content).split(RegExp(r'\n+'))) {
      final buffer = StringBuffer();
      for (final m in sentenceRe.allMatches(para)) {
        final sentence = m.group(0)!.trim();
        if (sentence.isEmpty) continue;
        if (buffer.length + sentence.length > 160 && buffer.isNotEmpty) {
          body.add(buffer.toString());
          buffer.clear();
        }
        // 单句超长（无标点长段）硬切
        var rest = sentence;
        while (rest.length > 160) {
          body.add(rest.substring(0, 160));
          rest = rest.substring(160);
        }
        buffer.write(rest);
      }
      final tail = buffer.toString().trim();
      if (tail.isNotEmpty) body.add(tail);
    }
    final readable = body
        .where((c) => c.replaceAll(RegExp(r'[\s\p{P}]', unicode: true), '').isNotEmpty)
        .toList();
    if (readable.isEmpty) return const [];
    return [
      if (title.trim().isNotEmpty) title.trim(),
      ...readable,
    ];
  }
}
