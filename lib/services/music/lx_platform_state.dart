import 'package:ds_player/services/music/lx_models.dart';
import 'package:get/get.dart';

/// 音乐当前平台全局状态：推荐页平台胶囊、搜索页平台选择共用
/// 同一真源。平台列表不再写死四家（xu 2026-12-15 纠正）：
/// 按当前 LX 音源声明（declared）动态列出它支持的全部平台
/// （kw/kg/wy/tx/mg/local 及未知 key）；有浏览/搜索端点的
/// 可选，咪咕/本地/未知平台禁用并注明暂不支持浏览；当前
/// 音源没声明的平台同样禁用注明。没导入音源或声明未探明时
/// 回落四家可浏览平台（搜索/榜单照常可用，点播再引导导入）。
const lxBrowsePlatformKeys = [
  LxPlatform.kw,
  LxPlatform.kg,
  LxPlatform.wy,
  LxPlatform.tx,
];

/// 全部已知平台（下拉固定顺序，声明的未知 key 追加在后）
const lxAllPlatformKeys = [
  LxPlatform.kw,
  LxPlatform.kg,
  LxPlatform.wy,
  LxPlatform.tx,
  LxPlatform.mg,
  LxPlatform.local,
];

final lxCurrentPlatform = LxPlatform.kw.obs;

/// 该平台有没有宿主浏览/搜索端点（榜单/歌单/搜索）
bool lxPlatformBrowseable(String key) => lxBrowsePlatformKeys.contains(key);

/// 按当前音源声明排平台列表：已知平台固定序 + 声明的未知 key
List<String> lxPlatformKeysForDeclared(List<String> declared) {
  final keys = List<String>.of(lxAllPlatformKeys);
  for (final k in declared) {
    if (k.isNotEmpty && !keys.contains(k)) keys.add(k);
  }
  return keys;
}

/// 搜索页可选平台：声明里可浏览的；无声明回落四家
List<String> lxSearchPlatformKeys(List<String> declared) {
  final keys = [
    for (final k in lxPlatformKeysForDeclared(declared))
      if (declared.contains(k) && lxPlatformBrowseable(k)) k,
  ];
  return keys.isEmpty ? lxBrowsePlatformKeys : keys;
}

/// 切音源后校正当前平台：当前平台不在新音源声明里（或不可
/// 浏览）→ 切到声明里第一个可浏览平台；无声明不动
void lxSyncPlatformWithDeclared(List<String> declared) {
  if (declared.isEmpty) return;
  final cur = lxCurrentPlatform.value;
  if (declared.contains(cur) && lxPlatformBrowseable(cur)) return;
  for (final k in lxPlatformKeysForDeclared(declared)) {
    if (declared.contains(k) && lxPlatformBrowseable(k)) {
      lxCurrentPlatform.value = k;
      return;
    }
  }
}
