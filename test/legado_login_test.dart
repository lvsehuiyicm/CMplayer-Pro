import 'package:ds_player/services/book/legado_login_service.dart';
import 'package:ds_player/services/book/legado_models.dart';
import 'package:ds_player/services/book/legado_state_store.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  setUp(() => LegadoStateStore.resetForTest({}));

  LegadoSource source(Map<String, dynamic> extra) => LegadoSource({
        'bookSourceName': '测试源',
        'bookSourceUrl': 'https://example.com',
        ...extra,
      });

  test('loginUi 表单解析（json5 写法）', () {
    final fields = LegadoLoginService.parseLoginUi(
      '[{name: "账号", type: "text"},'
      '{name: "密码", type: "password"},'
      '{name: "注册", type: "button", action: "https://example.com/reg"}]',
    );
    expect(fields.length, 3);
    expect(fields[1].isPassword, isTrue);
    expect(fields[2].isButton, isTrue);
    expect(fields[2].action, 'https://example.com/reg');
  });

  test('loginUrl 形态判定与浏览器地址', () {
    expect(
      LegadoLoginService.loginUrlIsJs(
        source({'loginUrl': 'function login() {}'}),
      ),
      isTrue,
    );
    final web = source({'loginUrl': 'https://example.com/login'});
    expect(LegadoLoginService.loginUrlIsJs(web), isFalse);
    expect(
      LegadoLoginService.webLoginUrl(web),
      'https://example.com/login',
    );
  });

  test('登录信息与验证码落盘、退出清状态留账号', () {
    final s = source({'loginUrl': 'function login() {}'});
    LegadoLoginService.saveLoginInfo(s, {'账号': 'a', '验证码': '1234'});
    expect(LegadoLoginService.loginInfo(s)['账号'], 'a');
    expect(
      LegadoStateStore.varsFor(s.key)['__verificationCode'],
      '1234',
    );
    LegadoLoginService.saveWebCookies(
      s,
      'https://example.com/login',
      'sid=xyz',
    );
    expect(LegadoLoginService.hasLoginState(s), isTrue);
    LegadoLoginService.logout(s);
    expect(LegadoLoginService.hasLoginState(s), isFalse);
    expect(LegadoLoginService.loginInfo(s)['账号'], 'a');
  });

  test('验证码图片地址从脚本字面量取', () {
    final s = source({
      'loginUrl': "function login() { java.getVerificationCode('/captcha.png'); }",
    });
    expect(
      LegadoLoginService.verificationImageUrl(s),
      'https://example.com/captcha.png',
    );
  });
}
