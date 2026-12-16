/// 全局常量。版本号唯一维护点是 pubspec.yaml 的 version 字段：
/// pubspec → 打包清单（gradle 注入）→ PackageInfo → main() 启动回填本值。
/// 下面的字面量仅作 PackageInfo 读取失败时的兜底，改版本号勿只改这里。
abstract final class Constants {
  static const appName = 'CMplayer Pro';
  static String appVersion = '0.0.48';
}
