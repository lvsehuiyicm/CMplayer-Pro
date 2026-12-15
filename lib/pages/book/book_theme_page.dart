import 'package:ds_player/pages/book/book_theme.dart';
import 'package:ds_player/utils/app_colors.dart';
import 'package:material_ui/material_ui.dart';

/// 书籍主题设置（xu 2026-12-15）：跟随应用 / 纸白 / 青雾 /
/// 暖米 / 森绿 / 墨夜，点选即生效，书籍页背景与无封面
/// 书脊卡同色调一起变。
class BookThemePage extends StatelessWidget {
  const BookThemePage({super.key});

  @override
  Widget build(BuildContext context) {
    return ValueListenableBuilder<int>(
      valueListenable: BookTheme.revision,
      builder: (context, _, _) {
        final current = BookTheme.tone?.id ?? 'follow';
        return Scaffold(
          backgroundColor: BookTheme.scaffoldColor,
          appBar: AppBar(toolbarHeight: 48, title: const Text('主题设置')),
          body: ListView(
            padding: const EdgeInsets.symmetric(vertical: 8),
            children: [
              _tile(
                id: 'follow',
                name: '跟随应用',
                subtitle: '背景和书脊跟着应用主题走',
                bg: AppColors.bgApp,
                spineTop: BookTheme.spineTop,
                spineBottom: BookTheme.spineBottom,
                selected: current == 'follow',
              ),
              for (final t in BookTheme.tones)
                _tile(
                  id: t.id,
                  name: t.name,
                  subtitle: t.dark ? '深色背景，书脊同色调' : '浅色背景，书脊同色调',
                  bg: t.bg,
                  spineTop: t.spineTop,
                  spineBottom: t.spineBottom,
                  selected: current == t.id,
                ),
            ],
          ),
        );
      },
    );
  }

  Widget _tile({
    required String id,
    required String name,
    required String subtitle,
    required Color bg,
    required Color spineTop,
    required Color spineBottom,
    required bool selected,
  }) {
    return ListTile(
      leading: SizedBox(
        width: 52,
        height: 40,
        child: DecoratedBox(
          decoration: BoxDecoration(
            color: bg,
            borderRadius: BorderRadius.circular(8),
            border: Border.all(color: AppColors.border),
          ),
          child: Center(
            child: SizedBox(
              width: 20,
              height: 30,
              child: DecoratedBox(
                decoration: BoxDecoration(
                  gradient: LinearGradient(
                    begin: Alignment.topLeft,
                    end: Alignment.bottomRight,
                    colors: [spineTop, spineBottom],
                  ),
                  borderRadius: BorderRadius.circular(3),
                ),
              ),
            ),
          ),
        ),
      ),
      title: Text(name, style: TextStyle(color: BookTheme.text1)),
      subtitle: Text(
        subtitle,
        style: TextStyle(fontSize: 12, color: BookTheme.text3),
      ),
      trailing: selected
          ? Icon(Icons.check_circle, color: AppColors.primary)
          : Icon(Icons.circle_outlined, color: BookTheme.text3),
      onTap: () => BookTheme.setTone(id),
    );
  }
}
