import 'package:ds_player/services/music/lx_models.dart';
import 'package:get/get.dart';

/// 音乐当前平台全局状态：推荐页平台胶囊、搜索页平台选择共用
/// 同一真源。平台列表按当前 LX 音源声明（declared）动态列
/// （xu 2026-12-15 纠正、2026-12-16 再纠正）：只列当前音源
/// 声明的平台，声明了的全部可选——不再有「暂不支持浏览/
/// 当前音源不支持」的灰行。样本包全集 kw/kg/wy/tx/mg/qs/
/// jo/bl/local，xu 的墨澜聚合另有 joox/sd，未知 key 照样
/// 列出可选（名字用音源声明的 name），浏览/搜索走音源
/// search 动作 + 公开端点兜底。没导入音源或声明未探明时
/// 回落四家（搜索/榜单照常，点播再引导导入）。
const lxBrowsePlatformKeys = [
  LxPlatform.kw,
  LxPlatform.kg,
  LxPlatform.wy,
  LxPlatform.tx,
];

/// 已知平台固定顺序（声明的未知 key 按声明序追加在后）
const lxAllPlatformKeys = [
  LxPlatform.kw,
  LxPlatform.kg,
  LxPlatform.wy,
  LxPlatform.tx,
  LxPlatform.mg,
  LxPlatform.qs,
  LxPlatform.joox,
  LxPlatform.jo,
  LxPlatform.bl,
  LxPlatform.bili,
  LxPlatform.ytb,
  LxPlatform.xm,
  LxPlatform.local,
];

final lxCurrentPlatform = LxPlatform.kw.obs;

/// 按当前音源声明排平台列表：只列声明的（已知固定序 +
/// 未知 key 按声明序）；无声明回落四家
List<String> lxPlatformKeysForDeclared(List<String> declared) {
  if (declared.isEmpty) return lxBrowsePlatformKeys;
  final keys = [
    for (final k in lxAllPlatformKeys)
      if (declared.contains(k)) k,
  ];
  for (final k in declared) {
    if (k.isNotEmpty && !keys.contains(k)) keys.add(k);
  }
  return keys;
}

/// 搜索页可选平台：声明的全部（本地也在，搜本地曲目）；
/// 无声明回落四家
List<String> lxSearchPlatformKeys(List<String> declared) =>
    lxPlatformKeysForDeclared(declared);

/// 切音源后校正当前平台：当前平台不在新音源声明里 →
/// 切到声明里第一个平台；无声明不动
void lxSyncPlatformWithDeclared(List<String> declared) {
  if (declared.isEmpty) return;
  if (declared.contains(lxCurrentPlatform.value)) return;
  final keys = lxPlatformKeysForDeclared(declared);
  if (keys.isNotEmpty) lxCurrentPlatform.value = keys.first;
}
