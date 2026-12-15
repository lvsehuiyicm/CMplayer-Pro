import 'dart:io' show Directory, File, Platform;
import 'dart:typed_data' show ByteData, Uint8List;

import 'package:dio/dio.dart';
import 'package:flutter/foundation.dart' show debugPrint;
import 'package:flutter/services.dart' show FontLoader;
import 'package:ds_player/utils/storage_pref.dart';
import 'package:get/get.dart';
import 'package:path_provider/path_provider.dart';

/// 可下载阅读字体条目（注册表）：全部为 OFL/Apache 开源，GitHub 直链
/// （github.com / githubusercontent.com 直链），运行时下载不进 APK（体积纪律）。
class ReaderFontDescriptor {
  /// FontLoader 注册名 = `NovelReaderSettings.fontFamily` 落盘值
  final String family;

  /// 字体卡标题
  final String displayName;

  /// 落盘文件名（字体目录下）
  final String fileName;

  /// GitHub 直链
  final String url;

  /// 大小徽标
  final String sizeLabel;

  /// 描述行
  final String desc;

  const ReaderFontDescriptor({
    required this.family,
    required this.displayName,
    required this.fileName,
    required this.url,
    required this.sizeLabel,
    required this.desc,
  });
}

/// 字体库默认目录（xu 2026-12-15 定）：手机字体库 /sdcard/Fonts，
/// 他自己的 ttf 都在那。下载落此 + 扫描加载（[scanExternal]）。
const String kReaderFontDirPath = '/sdcard/Fonts';

/// 回落目录：/sdcard/Fonts 不可写时用旧目录，字体不丢。
const String kReaderFontFallbackDirPath = '/sdcard/cmplayer pro/fonts';

/// 旧版私有目录（字体曾落 app 支持目录根下 fonts/，启动迁移到 sdcard）。
/// ⚠️ getApplicationSupportDirectory 在 Android 已含 .../files 段，勿再拼
const String _legacyFontDirName = 'fonts';

/// 阅读字体管理（READER-UPGRADE-DESIGN.md §3.1/§二#17 + 用户实锤「字体放
/// sdcard 可自拷自用」）：运行时下载 + [FontLoader] 动态注册（免重启全局
/// 生效），不进 APK（体积纪律）。下载走 GitHub 直链；`.part` 临时文件 + 完成后原子
/// rename（半截文件注册会导致渲染 Fallback 混乱）。完整性基线 = 字体
/// magic + 体积下限。
///
/// 加载范围 = 内置清单（[fonts]）+ 目录扫描（[scanExternal]：用户拷入的
/// 任意 ttf/otf，文件名去扩展名即字体名——FontLoader 注册名自定义，与
/// 字体文件内部真名无关）。
abstract final class ReaderFontService {
  /// 可下载字体清单（楷/宋/黑覆盖；追加条目 = 加一行描述符）。
  static const List<ReaderFontDescriptor> fonts = [
    ReaderFontDescriptor(
      family: 'LXGW WenKai',
      displayName: '霞鹜文楷（楷体）',
      fileName: 'lxgw-wenkai.ttf',
      url:
          'https://github.com/lxgw/LxgwWenKai/releases/download/v1.520/LXGWWenKai-Regular.ttf',
      sizeLabel: '约 19MB',
      desc: '适合长时间阅读的楷体，开源 OFL · 下载后生效',
    ),
    ReaderFontDescriptor(
      family: 'Noto Serif SC',
      displayName: '思源宋体',
      fileName: 'noto-serif-sc.ttf',
      url:
          'https://github.com/google/fonts/raw/main/ofl/notoserifsc/NotoSerifSC%5Bwght%5D.ttf',
      sizeLabel: '约 23MB',
      desc: '宋体阅读经典（Google 版思源宋体），开源 OFL',
    ),
    ReaderFontDescriptor(
      family: 'Noto Sans SC',
      displayName: '思源黑体',
      fileName: 'noto-sans-sc.ttf',
      url:
          'https://github.com/google/fonts/raw/main/ofl/notosanssc/NotoSansSC%5Bwght%5D.ttf',
      sizeLabel: '约 16MB',
      desc: '现代黑体（Google 版思源黑体），开源 OFL',
    ),
    ReaderFontDescriptor(
      family: 'Ma Shan Zheng',
      displayName: '马善政（毛笔体）',
      fileName: 'ma-shan-zheng.ttf',
      url:
          'https://github.com/google/fonts/raw/main/ofl/mashanzheng/MaShanZheng-Regular.ttf',
      sizeLabel: '约 6MB',
      desc: '毛笔书法体，Google Fonts 开源 OFL',
    ),
    ReaderFontDescriptor(
      family: 'Zhi Mang Xing',
      displayName: '志莽行书',
      fileName: 'zhi-mang-xing.ttf',
      url:
          'https://github.com/google/fonts/raw/main/ofl/zhimangxing/ZhiMangXing-Regular.ttf',
      sizeLabel: '约 4MB',
      desc: '行书体，Google Fonts 开源 OFL',
    ),
    ReaderFontDescriptor(
      family: 'Long Cang',
      displayName: '龙藏体',
      fileName: 'long-cang.ttf',
      url:
          'https://github.com/google/fonts/raw/main/ofl/longcang/LongCang-Regular.ttf',
      sizeLabel: '约 5MB',
      desc: '手写书法体，Google Fonts 开源 OFL',
    ),
    ReaderFontDescriptor(
      family: 'Noto Serif TC',
      displayName: '思源宋体（繁）',
      fileName: 'noto-serif-tc.ttf',
      url:
          'https://github.com/google/fonts/raw/main/ofl/notoseriftc/NotoSerifTC%5Bwght%5D.ttf',
      sizeLabel: '约 16MB',
      desc: '繁体宋体，Google Fonts 开源 OFL',
    ),
    ReaderFontDescriptor(
      family: 'Noto Sans TC',
      displayName: '思源黑体（繁）',
      fileName: 'noto-sans-tc.ttf',
      url:
          'https://github.com/google/fonts/raw/main/ofl/notosanstc/NotoSansTC%5Bwght%5D.ttf',
      sizeLabel: '约 11MB',
      desc: '繁体黑体，Google Fonts 开源 OFL',
    ),
    ReaderFontDescriptor(
      family: 'LXGW WenKai GB',
      displayName: '霞鹜文楷 GB',
      fileName: 'lxgw-wenkai-gb.ttf',
      url:
          'https://github.com/lxgw/LxgwWenKaiGB/releases/download/v1.510/LXGWWenKaiGB-Regular.ttf',
      sizeLabel: '约 24MB',
      desc: '文楷 GB 大字符集版，生僻字覆盖更全',
    ),
  ];

  /// 正在下载的 family（'' = 空闲；同时只允许一个下载任务——20MB 级
  /// 大文件并发下载互相拖慢且进度展示混乱）
  static final downloadingFamily = ''.obs;

  /// 当前下载进度 0–1
  static final progress = 0.0.obs;

  /// 已注册可用（清单下载 + 外部拷入）的 family 集合
  static final downloaded = <String>{}.obs;

  /// 外部拷入字体（非内置清单）的 family 集合（面板「外部字体」区渲染）
  static final externalFamilies = <String>{}.obs;

  static Dio? _dio;
  static final Set<String> _registered = {};

  /// family → 字体文件物理路径（原版阅读 @font-face 用）
  static final Map<String, String> fontPaths = {};

  /// 字体目录：默认手机字体库 /sdcard/Fonts（不存在则创建）；
  /// 不可写（权限/只读挂载）回落旧目录 /sdcard/cmplayer pro/fonts。
  static Future<Directory> fontDir() async {
    for (final path in [kReaderFontDirPath, kReaderFontFallbackDirPath]) {
      try {
        final dir = Directory(path);
        if (!dir.existsSync()) dir.createSync(recursive: true);
        final probe = File('$path${Platform.pathSeparator}.cm_write_test');
        probe
          ..writeAsStringSync('1')
          ..deleteSync();
        return dir;
      } catch (e) {
        debugPrint('[readerFont] fontDir $path not writable: $e');
      }
    }
    return Directory(kReaderFontFallbackDirPath);
  }

  /// 启动时调用：①旧私有目录字体迁移到 sdcard（用户可见可拷贝）；
  /// ②注册清单内已落盘字体；③扫描外部拷入字体
  static Future<void> ensureLoaded() async {
    try {
      await _migrateLegacyPrivateFonts();
      final dir = await fontDir();
      for (final f in fonts) {
        await _registerFileIfValid(
            f.family, File('${dir.path}${Platform.pathSeparator}${f.fileName}'));
      }
      await scanExternal();
    } catch (e) {
      // 字体加载失败静默回退系统字体（下次启动重试）
      debugPrint('[readerFont] ensureLoaded failed: $e');
    }
  }

  /// 旧私有字体一次性迁移：app 支持目录 files/fonts/ → 手机字体库
  /// /sdcard/Fonts（用户可见可拷出）。迁移后私有副本删除（省双份空间）。
  static Future<void> _migrateLegacyPrivateFonts() async {
    final support = await getApplicationSupportDirectory();
    final legacy = Directory(
        '${support.path}${Platform.pathSeparator}$_legacyFontDirName');
    if (!legacy.existsSync()) return;
    final target = await fontDir();
    for (final f in legacy.listSync()) {
      if (f is! File) continue;
      final name = f.uri.pathSegments.last;
      if (!name.endsWith('.ttf') && !name.endsWith('.otf')) continue;
      final dest = File('${target.path}${Platform.pathSeparator}$name');
      if (!dest.existsSync()) {
        try {
          await f.copy(dest.path);
        } catch (e) {
          // sdcard 写失败（权限/挂载只读）：保留私有副本继续可用
          debugPrint('[readerFont] migrate $name failed: $e');
          continue;
        }
      }
      await f.delete();
    }
    if (legacy.listSync().isEmpty) legacy.deleteSync();
  }

  /// 扫描字体目录中**非内置清单**的字体文件（用户拷入）：文件名去扩展名
  /// 即字体名。已注册的跳过；损坏文件注册失败则不进列表。
  /// 扫描位置：手机字体库 /sdcard/Fonts（默认）+ 旧目录 +
  /// Download/fonts + /sdcard/fonts + 用户自选（Pref.readerFontFolder）
  static List<String> scanDirs() => [
        kReaderFontDirPath,
        kReaderFontFallbackDirPath,
        '/sdcard/Download/fonts',
        '/sdcard/fonts',
        if (Pref.readerFontFolder.isNotEmpty) Pref.readerFontFolder,
      ];

  static Future<void> scanExternal() async {
    try {
      final builtinNames = fonts.map((f) => f.fileName).toSet();
      for (final dirPath in scanDirs()) {
        final dir = Directory(dirPath);
        if (!dir.existsSync()) continue;
        await _scanDir(dir, builtinNames);
      }
    } catch (e) {
      debugPrint('[readerFont] scanExternal failed: $e');
    }
  }

  static Future<void> _scanDir(
      Directory dir, Set<String> builtinNames) async {
    try {
      for (final e in dir.listSync()) {
        if (e is! File) continue;
        final name = e.uri.pathSegments.last;
        if (builtinNames.contains(name)) continue;
        if (!name.toLowerCase().endsWith('.ttf') &&
            !name.toLowerCase().endsWith('.otf')) {
          continue;
        }
        final family = name.substring(0, name.length - 4);
        if (family.isEmpty || _registered.contains(family)) {
          debugPrint('[readerFont] scan skip $name (empty/registered)');
          continue;
        }
        final ok = await _registerFileIfValid(family, e);
        debugPrint('[readerFont] scan $name → $family ok=$ok');
        if (ok) externalFamilies.add(family);
      }
    } catch (e) {
      debugPrint('[readerFont] scan dir failed: $e');
    }
  }

  /// 注册单文件（magic 基线校验 + 最低体积防 0 字节/损坏文件——外部拷入
  /// 的英文/符号字体常小于 1MB，勿用下载路径的 5MB 下限）。
  /// 返回 true = 已注册可用。
  static Future<bool> _registerFileIfValid(
      String family, File file) async {
    if (_registered.contains(family)) return true;
    if (!file.existsSync() || file.lengthSync() < 16 * 1024) return false;
    final bytes = await file.readAsBytes();
    if (!_looksLikeFont(bytes)) return false;
    await _register(family, bytes);
    downloaded.add(family);
    fontPaths[family] = file.path;
    return true;
  }

  static Future<void> _register(String family, Uint8List bytes) async {
    // readAsBytes 已是精确 Uint8List（offset 0 / length=buffer 长）——
    // ByteData.view 零拷贝（fromList 会把 20MB 字体再拷一份，评审修正）
    final loader = FontLoader(family)
      ..addFont(Future.value(ByteData.view(bytes.buffer)));
    await loader.load();
    _registered.add(family);
  }

  /// 按 family 反查内置清单条目（外部拷入字体返回 null）
  static ReaderFontDescriptor? descriptorOf(String family) =>
      fonts.where((f) => f.family == family).firstOrNull;

  static bool isDownloaded(String family) => downloaded.contains(family);

  /// 下载指定内置字体并注册。返回 null = 成功，否则错误文案。
  static Future<String?> download(ReaderFontDescriptor f) async {
    if (downloadingFamily.value.isNotEmpty) return '正在下载其他字体';
    downloadingFamily.value = f.family;
    progress.value = 0;
    try {
      _dio ??= Dio(BaseOptions(
        connectTimeout: const Duration(seconds: 15),
        // 20MB 级大文件：receiveTimeout 掐的是两段数据间空闲，放宽到 60s
        receiveTimeout: const Duration(seconds: 60),
      ));
      // Pro：无插件市场 GitHub 代理链路，字体直链下载
      final url = f.url;
      final dir = await fontDir();
      final part =
          File('${dir.path}${Platform.pathSeparator}${f.fileName}.part');
      try {
        await _dio!.download(
          url,
          part.path,
          onReceiveProgress: (c, t) {
            if (t > 0) progress.value = (c / t).clamp(0.0, 1.0);
          },
        );
      } catch (e) {
        // 网络中断留 .part 会占 20MB 空间（下次下载 truncate 重写，但
        // 用户可能不再下）——异常即清（评审修正）
        try {
          if (part.existsSync()) await part.delete();
        } catch (_) {}
        rethrow;
      }
      final bytes = await part.readAsBytes();
      // 下载完整性下限（20MB 级资产截断检测）——外部拷入小字体走
      // _registerFileIfValid 的宽松下限，勿用这条
      if (bytes.length < 1024 * 1024 || !_looksLikeFont(bytes)) {
        await part.delete();
        return '下载内容校验失败，请重试';
      }
      final file = File('${dir.path}${Platform.pathSeparator}${f.fileName}');
      if (file.existsSync()) await file.delete();
      await part.rename(file.path); // 原子 rename：.part → 正式名
      await _register(f.family, bytes);
      downloaded.add(f.family);
      fontPaths[f.family] = file.path;
      return null;
    } catch (e) {
      debugPrint('[readerFont] download ${f.family} failed: $e');
      return '下载失败：$e';
    } finally {
      downloadingFamily.value = '';
    }
  }

  static bool _looksLikeFont(List<int> b) {
    if (b.length < 4) return false;
    final tag = String.fromCharCodes(b.sublist(0, 4));
    return tag == 'true' ||
        tag == 'OTTO' ||
        (b[0] == 0 && b[1] == 1 && b[2] == 0 && b[3] == 0);
  }
}
