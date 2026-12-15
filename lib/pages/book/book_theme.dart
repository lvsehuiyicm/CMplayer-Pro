import 'package:ds_player/utils/app_background.dart';
import 'package:ds_player/utils/app_colors.dart';
import 'package:ds_player/utils/storage_pref.dart';
import 'package:ds_player/utils/theme_utils.dart';
import 'package:flutter/foundation.dart' show ValueNotifier;
import 'package:material_ui/material_ui.dart';

/// 书籍分区主题色调（xu 2026-12-15）：书籍设置「主题设置」里选，
/// 页面背景与无封面书脊卡同色调一起变，不再固定绿色书脊贴
/// 蓝灰背景。follow=跟随应用（背景走全局背景、书脊从应用
/// 主题色+卡面色派生，换应用主题/背景书脊跟着变）。
class BookThemeTone {
  const BookThemeTone({
    required this.id,
    required this.name,
    required this.bg,
    required this.surface,
    required this.hover,
    required this.spineTop,
    required this.spineBottom,
    required this.dark,
  });

  final String id;
  final String name;
  final Color bg;
  final Color surface;
  final Color hover;
  final Color spineTop;
  final Color spineBottom;
  final bool dark;
}

abstract final class BookTheme {
  /// 色调变化通知（书脊卡/书架监听即时换色，不等路由重建）
  static final ValueNotifier<int> revision = ValueNotifier<int>(0);

  static const tones = <BookThemeTone>[
    BookThemeTone(
      id: 'paper',
      name: '纸白',
      bg: Color(0xFFF7F6F3),
      surface: Color(0xFFFFFFFF),
      hover: Color(0xFFEFEDEA),
      spineTop: Color(0xFFF1EEE7),
      spineBottom: Color(0xFFE3DED2),
      dark: false,
    ),
    BookThemeTone(
      id: 'mist',
      name: '青雾',
      bg: Color(0xFFDCE8F0),
      surface: Color(0xFFF4F8FB),
      hover: Color(0xFFCBDCE8),
      spineTop: Color(0xFFE8F0F6),
      spineBottom: Color(0xFFC9DCEA),
      dark: false,
    ),
    BookThemeTone(
      id: 'warm',
      name: '暖米',
      bg: Color(0xFFF5E9DC),
      surface: Color(0xFFFCF6EE),
      hover: Color(0xFFEDDCC6),
      spineTop: Color(0xFFFAF0E0),
      spineBottom: Color(0xFFECD9BE),
      dark: false,
    ),
    BookThemeTone(
      id: 'green',
      name: '森绿',
      bg: Color(0xFFE2EFE2),
      surface: Color(0xFFF4FAF4),
      hover: Color(0xFFCFE4CF),
      spineTop: Color(0xFFEAF4EA),
      spineBottom: Color(0xFFCBE0CB),
      dark: false,
    ),
    BookThemeTone(
      id: 'dark',
      name: '墨夜',
      bg: Color(0xFF151417),
      surface: Color(0xFF1E1E23),
      hover: Color(0xFF26262C),
      spineTop: Color(0xFF2A2A31),
      spineBottom: Color(0xFF1B1B20),
      dark: true,
    ),
  ];

  /// 当前色调；null = 跟随应用
  static BookThemeTone? get tone {
    final id = Pref.bookTheme;
    for (final t in tones) {
      if (t.id == id) return t;
    }
    return null;
  }

  static String get toneName => tone?.name ?? '跟随应用';

  static bool get isDark => tone?.dark ?? AppColors.isDark;

  static void setTone(String id) {
    Pref.setBookTheme(id);
    revision.value++;
    // 全路由传染 rebuild（与外观设置同一机制），
    // 已打开的书籍页背景/文字色一起换
    ThemeUtils.bumpRevision();
  }

  /// 书籍页 Scaffold 背景：跟随=全局背景透出，选了色调=色调底色
  static Color? get scaffoldColor => tone?.bg ?? AppBackground.scaffoldColor;

  static Color get surface => tone?.surface ?? AppColors.bgSurface;
  static Color get hover => tone?.hover ?? AppColors.bgHover;

  static Color get text1 {
    final t = tone;
    if (t == null) return AppColors.text1;
    return t.dark ? const Color(0xFFECEAE6) : const Color(0xFF16161A);
  }

  static Color get text2 {
    final t = tone;
    if (t == null) return AppColors.text2;
    return t.dark ? const Color(0xFFA8ABB3) : const Color(0xFF5C5F66);
  }

  static Color get text3 {
    final t = tone;
    if (t == null) return AppColors.text3;
    return t.dark ? const Color(0xFF6B6E76) : const Color(0xFF9B9EA6);
  }

  /// 书脊渐变：选了色调走色调书脊色；跟随从应用主题色派生
  /// （主题色薄染卡面），换应用主题/日夜场书脊跟着变，
  /// 始终与背景同色调。
  static Color get spineTop {
    final t = tone;
    if (t != null) return t.spineTop;
    return Color.alphaBlend(
      AppColors.primary.withValues(alpha: 0.07),
      AppColors.bgSurface,
    );
  }

  static Color get spineBottom {
    final t = tone;
    if (t != null) return t.spineBottom;
    return Color.alphaBlend(
      AppColors.primary.withValues(alpha: 0.16),
      AppColors.bgHover,
    );
  }

  static Color get spineText => text1;
}
