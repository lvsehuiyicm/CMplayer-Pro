import 'dart:convert' show jsonEncode;
import 'dart:io' show File;

import 'package:ds_player/services/media/novel_download_service.dart';
import 'package:ds_player/utils/json_utils.dart';
import 'package:ds_player/utils/storage.dart';
import 'package:flutter/services.dart'
show Clipboard, ClipboardData, MethodChannel;
import 'package:path/path.dart' as path;

/// 阅读 extras 共享层（Pro 0.0.23）：划线/笔记（按书落盘
/// annotations.json）、净化替换规则（全局 setting）、繁转简、
/// 全书搜索（已下载/本地章文件）、查词通道。三阅读器共用。
class ReaderAnnotation {
const ReaderAnnotation({
required this.id,
required this.chapter,
required this.quote,
required this.note,
required this.time,
});

final String id;
final int chapter;
final String quote;
final String note;
final int time;

Map<String, dynamic> toJson() => {
'id': id,
'chapter': chapter,
'quote': quote,
'note': note,
'time': time,
};

factory ReaderAnnotation.fromJson(Map<String, dynamic> m) =>
ReaderAnnotation(
id: m['id']?.toString()?? '',
chapter: (m['chapter'] as num?)?.toInt()?? 0,
quote: m['quote']?.toString()?? '',
note: m['note']?.toString()?? '',
time: (m['time'] as num?)?.toInt()?? 0,
);
}

class ReplaceRule {
const ReplaceRule({
required this.find,
required this.replace,
this.enabled = true,
});

final String find;
final String replace;
final bool enabled;

Map<String, dynamic> toJson() =>
{'find': find, 'replace': replace, 'enabled': enabled};

factory ReplaceRule.fromJson(Map<String, dynamic> m) => ReplaceRule(
find: m['find']?.toString()?? '',
replace: m['replace']?.toString()?? '',
enabled: m['enabled']!= false,
);
}

typedef BookSearchHit = ({
int chapter,
String chapterTitle,
double ratio,
String snippet,
});

abstract final class ReaderExtras {
static const _rulesKey = 'readerReplaceRules';
static const _dictionaryChannel = MethodChannel('dsplayer/dictionary');

/// 规则变更计数（txt 排版缓存指纹用）
static int rulesRevision = 0;

// ===== 划线 / 笔记 =====

static File _annotationsFile(String bookKey) => File(
path.join(NovelDownloadService.bookDirPath(bookKey),
'annotations.json'));

static List<ReaderAnnotation> loadAnnotations(String bookKey) {
// 主文件损坏回落 .bak，不把「读不出」当「没有划线」
for (final file in [
_annotationsFile(bookKey),
File('${_annotationsFile(bookKey).path}.bak'),
]) {
try {
if (!file.existsSync()) continue;
final raw = file.readAsStringSync();
if (raw.trim().isEmpty) continue;
final list = JsonUtils.parseList(raw);
if (list == null) continue;
return [
for (final e in list)
if (e is Map) ReaderAnnotation.fromJson(e.cast<String, dynamic>()),
];
} catch (_) {}
}
return const [];
}

// 划线写串行链（按书）：load-改-save 并发（连点划线、
// 划线与删笔记同时）旧版互相覆盖丢划线
static final Map<String, Future<void>> _annotationChains = {};

static Future<T> _serializeAnnotations<T>(
String bookKey, Future<T> Function() action) {
final prev = _annotationChains[bookKey]?? Future<void>.value();
final run = prev.then((_) => action());
_annotationChains[bookKey] = run.then((_) {}, onError: (_) {});
return run;
}

static Future<void> _saveAnnotationsUnlocked(
String bookKey, List<ReaderAnnotation> list) async {
await NovelDownloadService.waitRootMove();
final file = _annotationsFile(bookKey);
if (!file.parent.existsSync()) {
file.parent.createSync(recursive: true);
}
// 原子写 + 损坏留副本（与书签同一纪律，防一写清空）
await NovelDownloadService.writeJsonListAtomic(
file, jsonEncode([for (final a in list) a.toJson()]));
}

static Future<void> saveAnnotations(
String bookKey, List<ReaderAnnotation> list) =>
_serializeAnnotations(
bookKey, () => _saveAnnotationsUnlocked(bookKey, list));

static Future<ReaderAnnotation> addAnnotation(
String bookKey, {
required int chapter,
required String quote,
String note = '',
}) {
return _serializeAnnotations(bookKey, () async {
final existing = loadAnnotations(bookKey);
// 去重：同章同 quote 同笔记连点不堆重复划线
for (final a in existing) {
if (a.chapter == chapter &&
a.quote == quote.trim() &&
a.note == note.trim()) {
return a;
}
}
final now = DateTime.now().millisecondsSinceEpoch;
final item = ReaderAnnotation(
id: '${now}_${quote.hashCode}',
chapter: chapter,
quote: quote.trim(),
note: note.trim(),
time: now,
);
await _saveAnnotationsUnlocked(bookKey, [...existing, item]);
return item;
});
}

static Future<void> removeAnnotation(String bookKey, String id) =>
_serializeAnnotations(bookKey, () => _saveAnnotationsUnlocked(
bookKey,
loadAnnotations(bookKey).where((a) => a.id!= id).toList()));

/// 笔记导出文本（复制到剪贴板用）
static String exportAnnotations(
String bookTitle, List<ReaderAnnotation> list,
List<String> chapterTitles) {
final buf = StringBuffer('《$bookTitle》划线笔记\n');
for (final a in list) {
final title = a.chapter < chapterTitles.length
? chapterTitles[a.chapter]
: '第 ${a.chapter + 1} 章';
buf
..writeln('\n【$title】')
..writeln(a.quote);
if (a.note.isNotEmpty) buf.writeln('笔记：${a.note}');
}
return buf.toString();
}

// ===== 净化替换规则（全局）=====

static List<ReplaceRule> loadRules() {
try {
final raw = GStorage.setting.get(_rulesKey);
if (raw is! String || raw.isEmpty) return const [];
return [
for (final e in JsonUtils.parseList(raw)?? const [])
if (e is Map) ReplaceRule.fromJson(e.cast<String, dynamic>()),
];
} catch (_) {
return const [];
}
}

static void saveRules(List<ReplaceRule> rules) {
rulesRevision++;
GStorage.setting
.put(_rulesKey, jsonEncode([for (final r in rules) r.toJson()]));
}

// ===== 繁转简（常用字表，逐字替换；生僻字保留原样）=====

static const String _t2sPairs =
'萬万與与東东絲丝丟丢兩两嚴严喪丧個个麼么義义烏乌樂乐喬乔習习鄉乡書书買买亂乱爭争於于虧亏亞亚產产畝亩親亲褻亵'
'僅仅僕仆從从侖仑倉仓儀仪們们價价眾众優优夥伙會会傘伞偉伟傳传傷伤倫伦偽伪體体餘余傭佣俠侠僥侥偵侦側侧僑侨'
'僱雇儉俭債债傾倾償偿儲储兒儿兌兑黨党蘭兰關关興兴茲兹養养獸兽內内岡冈冊册寫写軍军農农馮冯決决況况凍冻淨净'
'涼凉減减湊凑凜凛幾几鳳凤鳧凫憑凭凱凯擊击鑿凿劉刘則则剛刚創创刪删別别剮剐劍剑劑剂勁劲動动務务勛勋勝胜勞劳'
'勢势勸劝勻匀匯汇區区醫医華华協协單单賣卖盧卢卹恤衛卫卻却廠厂廳厅歷历厲厉壓压厭厌參参雙双發发變变敘叙疊叠'
'號号嘆叹嘔呕嘗尝嘜唛嘩哗嘯啸嘰叽嘵哓嘸呒嘹嘹嘺啭嘻嘻噁恶噓嘘噚寻噝咝噞噞噟哟噠哒噡噡噢噢噣噣噤噤噥咙噦哕'
'國国圖图圓圆圍围園园圓圆團团圍围圖图國国聖圣場场壞坏塊块堅坚壇坛壩坝墳坟墜坠墮堕壟垄壢坜壘垒壙圹壚垆壜坛'
'壯壮壺壶壻壻壼壼壽寿夠够夢梦夥伙夾夹奐奂奩奁奮奋奬奖奧奥妝妆婦妇媽妈嫵妩嫻娴嫿婳嬀妫嬈娆嬋婵嬌娇嬙嫱嬚嫲'
'嬛嬛嬝袅嬤嬷嬥嬥嬦嬦嬧嬧嬨嬨嬩嬩嬪嫔嬫嬫嬬嬬嬭嬭嬮嬮嬯嬯嬰婴嬱嬱嬲嬲嬳嬳嬴嬴嬵嬵嬶嬶嬷嬷嬸嬸嬹嬹嬺嬺嬻嬻嬼嬼嬽嬽嬾嬾嬿嬿'
'學学孫孙宮宫寬宽賓宾審审寫写寬宽將将專专尋寻對对導导小小尷尬層层屬属屢屡屨屦屩屩屪屪屫屫屬属屭屭屮屮屯屯屰屰'
'山山屲屲屳屳屴屴屵屵屶屶屷屷屸屸屹屹屺屺屻屻屼屼屽屽屾屾屿屿岀岀岁岁岂岂岃岃岄岄岅岅岆岆岇岇岈岈岉岉岊岊岋岋岌岌'
'時时書书會会來来個个這这為为國国說说們们時时裡里後后裡里麼么點点開开關关門门問问間间聞闻閱阅閣阁闊阔闋阕闌阑'
'闍阇闐阗闑阑闒阒闓闿闔阖闕阙闖闯闗关闘斗闙闙闚窥闛闛關关闝闝闞阚闟闟闠阓闡阐闢辟闣闣闤闤闥闥闦闦闧闧门门'
'長长門门閃闪閉闭開开閏闰閑闲閒闲間间閔闵閖闖閗闗閘闸閙闹閚闚閛閛閜閜閝閝閞閞閟閟閠閠閡閡關关閣阁閤閤閥阀閦閦'
'閱阅閲阅說说誰谁課课調调談谈請请論论諸诸諾诺謀谋謁谒謂谓謄誊謅诌謆謆謇謇謈謈謉謉謊谎謋謋謌謌謍謍謎谜謏謏謐谧'
'話话該该詳详誦诵誨诲說说誰谁課课調调談谈請请論论諸诸諾诺謀谋謁谒謂谓謄誊謅诌謆謆謇謇謈謈謉謉謊谎謋謋謌謌謍謍'
'車车軍军軒轩軔轫軘轘軙轙軚轪軛轭軜轜軝轝軞轞軟软軠轠軡轡転轢軣轣軤轤軥轥軦车軧轧軨轨軩轩軪轪軫轫軬转軭轭軮轮軯软'
'進进遠远運运過过達达違违遙遥遜逊遞递遠远適适遭遭遮遮遲迟遷迁選选遺遗遼辽邁迈邂邂邃邃還还邅邅邆邆邇迩邈邈'
'邊边邏逻邐逦邑邑邒邒邓邓邔邔邕邕邖邖邗邗邘邘邙邙邚邚邛邛邜邜邝邝邞邞邟邟邠邠邡邡邢邢那那邤邤邥邥邦邦邧邧'
'裡里裏里裡里裡里裡里裡里裡里裡里裡里裡里裡里裡里裡里裡里裡里裡里裡里裡里裡里裡里裡里裡里裡里裡里裡里裡里裡里'
'雲云電电霧雾霽霁霾霾靂雳靄霭靆靆靇靇靈灵靉靉靊靊靋靋靌靌靍靍靎靎靏靏靐靐靑青青青靓靓靔靔靕靕靖靖靗靗靘靘'
'頭头頌颂頍頍頎颀頏颃預预頑顽頒颁頓顿頔颔頕颕頖颖頗颇領领頙頙頚颈頛頛頜颌頝頝頞颞頟頟頠颠頡颉頢頢頣颐頤颐頥颐'
'風风飛飞食食飯饭飲饮飾饰飽饱飼饲飩饨飪饪飫饫飬饬飭饬飮饮飯饭飰飰飱飱飲饮飳飳飴饴飵飵飶飶飷飷飸飸飹飹飺飺飻飻飼饲'
'馬马馭驭馮冯馯馯馰馰馱驮馲馲馳驰馴驯馵馵馶馶馷馷馸馸馹馹馺馺馻馻馼馼馽馽馾馾馿馿駀駀駁驳駂駂駃駃駄駄駅駅駆駆'
'鳥鸟鳧凫鳨鳨鳩鸠鳪鳪鳫鳫鳬凫鳭鳭鳮鳮鳯凤鳰鳰鳱鳱鳲鳲鳳凤鳴鸣鳵鳵鳶鸢鳷鳷鳸鳸鳹鳹鳺鳺鳻鳻鳼鳼鳽鳽鳾鳾鳿鳿鴀鴀'
'魚鱼魯鲁鮀鮀鮁鲅鮂鲆鮃鲆鮄鮄鮅鮅鮆鮆鮇鮇鮈鮈鮉鮉鮊鲌鮋鮋鮌鮌鮍鮍鮎鲇鮏鮏鮐鲐鮑鲍鮒鲋鮓鲊鮔鮔鮕鮕鮖鲏鮗鮗鮘鮘鮙鮙'
'龍龙龐庞龑龑龒龒龓龓龔龚龕龛龖龖龗龗龘龘龙龙龚龚龟龟龝龝龞龞龟龟龠龠龡龡龢龢龣龣龤龤龥龥龦龦龧龧龨龨龩龩龪龪龫龫';

static final Map<String, String> _t2s = () {
final map = <String, String>{};
final runes = _t2sPairs.runes.toList();
for (var i = 0; i + 1 < runes.length; i += 2) {
map[String.fromCharCode(runes[i])] =
String.fromCharCode(runes[i + 1]);
}
return map;
}();

static String toSimplified(String text) {
final buf = StringBuffer();
for (final rune in text.runes) {
final ch = String.fromCharCode(rune);
buf.write(_t2s[ch]?? ch);
}
return buf.toString();
}

/// 正文变换：净化替换（启用规则）→ 繁转简（开关开时）
static String transform(String text, {required bool simplified}) {
var out = text;
for (final rule in loadRules()) {
if (rule.enabled && rule.find.isNotEmpty) {
out = out.replaceAll(rule.find, rule.replace);
}
}
if (simplified) out = toSimplified(out);
return out;
}

/// JS 侧变换数据（原版阅读注入）：{rules:[[find,replace]..], t2s:{..}|null}
static Map<String, dynamic> transformPayload({required bool simplified}) => {
'rules': [
for (final r in loadRules())
if (r.enabled && r.find.isNotEmpty) [r.find, r.replace],
],
't2s': simplified? _t2s: null,
};

// ===== 全书搜索（本地/已下载章文件）=====

static Future<List<BookSearchHit>> searchBook(
String bookKey,
int chapterTotal,
String query, {
int cap = 200,
}) async {
final q = query.trim();
if (q.isEmpty) return const [];
final titles = NovelDownloadService.loadChapterNames(bookKey);
final hits = <BookSearchHit>[];
for (var i = 0; i < chapterTotal && hits.length < cap; i++) {
final text = await NovelDownloadService.readChapter(bookKey, i);
if (text == null || text.isEmpty) continue;
var from = 0;
while (hits.length < cap) {
final at = text.indexOf(q, from);
if (at < 0) break;
final start = (at - 24).clamp(0, text.length);
final end = (at + q.length + 36).clamp(0, text.length);
hits.add((
chapter: i,
chapterTitle: i < titles.length? titles[i]: '第 ${i + 1} 章',
ratio: text.isEmpty? 0: at / text.length,
snippet: text
.substring(start, end)
.replaceAll(RegExp(r'\s+'), ' ')
.trim(),
));
from = at + q.length;
}
}
return hits;
}

// ===== 查词（欧路/系统词典，没装则复制）=====

/// 返回 true = 已调起词典；false = 已复制到剪贴板
static Future<bool> lookupWord(String text) async {
final word = text.trim();
if (word.isEmpty) return false;
try {
final via = await _dictionaryChannel
.invokeMethod<String>('lookup', {'text': word});
if (via!= null) return true;
} catch (_) {}
await Clipboard.setData(ClipboardData(text: word));
return false;
}
}
