import 'package:ds_player/models/t4/t4.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  group('T4Vod 线路/选集解析（\$\$\$ / # / \$ 三层）', () {
    test('多线路多选集解析', () {
      final vod = T4Vod.fromJson({
        'vod_id': '1',
        'vod_name': '测试片',
        'vod_play_from': '线路A\$\$\$线路B',
        'vod_play_url':
            '第01集\$http://a/1.m3u8#第02集\$http://a/2.m3u8'
            '\$\$\$'
            '第01集\$http://b/1.m3u8#第02集\$http://b/2.m3u8',
      });
      expect(vod.lines.length, 2);
      expect(vod.lines[0].name, '线路A');
      expect(vod.lines[0].episodes.length, 2);
      expect(vod.lines[0].episodes[1].name, '第02集');
      expect(vod.lines[0].episodes[1].url, 'http://a/2.m3u8');
      expect(vod.lines[1].episodes[0].url, 'http://b/1.m3u8');
    });

    test('选集缺 name 时用第N集兜底', () {
      final vod = T4Vod.fromJson({
        'vod_id': '2',
        'vod_play_from': '线路A',
        'vod_play_url': 'http://x/1.mp4#第二集\$http://x/2.mp4',
      });
      expect(vod.lines.single.episodes.length, 2);
      expect(vod.lines.single.episodes[0].name, '第1集');
      expect(vod.lines.single.episodes[1].name, '第二集');
      expect(vod.lines.single.episodes[0].url, 'http://x/1.mp4');
    });

    test('URL 含 \$ 时保留完整部分', () {
      final vod = T4Vod.fromJson({
        'vod_id': '3',
        'vod_play_from': '线路A',
        'vod_play_url': '第01集\$http://x/1.mp4?sign\$=abc',
      });
      expect(
        vod.lines.single.episodes.single.url,
        'http://x/1.mp4?sign\$=abc',
      );
    });

    test('no_data 哨兵过滤', () {
      final sentinel = T4Vod.fromJson({'vod_id': 'no_data'});
      expect(sentinel.isValid, isFalse);
      final normal = T4Vod.fromJson({'vod_id': '123'});
      expect(normal.isValid, isTrue);
    });

    test('withPicFallback：detail 缺图回退列表图，有图不覆盖', () {
      final noPic = T4Vod.fromJson({'vod_id': '1', 'vod_name': 'x'});
      expect(noPic.withPicFallback('http://a/list.jpg').vodPic,
          'http://a/list.jpg');
      final hasPic = T4Vod.fromJson(
          {'vod_id': '1', 'vod_name': 'x', 'vod_pic': 'http://a/detail.jpg'});
      expect(hasPic.withPicFallback('http://a/list.jpg').vodPic,
          'http://a/detail.jpg');
    });
  });

  group('T4Site', () {
    test('fromJson 配置项解析', () {
      final site = T4Site.fromJson({
        'key': 'drpyS_大象影视',
        'name': '大象影视(DS)',
        'type': 4,
        'api': 'http://127.0.0.1:5757/api/大象影视?pwd=dzyyds',
        'searchable': 2,
        'quickSearch': 0,
        'filterable': 1,
        'ext': {'a': 'b'},
      });
      expect(site.key, 'drpyS_大象影视');
      expect(site.canSearch, isTrue);
      expect(site.hasFilter, isTrue);
      // ext 为对象时 JSON 序列化透传
      expect(site.ext, '{"a":"b"}');
      expect(site.toDbMap()['api'], contains('5757'));
    });

    test('searchable=0 不可搜', () {
      final site = T4Site.fromJson({'key': 'x', 'searchable': 0});
      expect(site.canSearch, isFalse);
    });
  });

  group('mergeList 合并分类（docs/t4/MERGE-LIST-DESIGN.md）', () {
    test('T4Site.mergeList 双写法解析：顶层 / more.mergeList / 双写 / 缺省', () {
      // 顶层（标杆源贝乐虎[儿]写法）
      expect(
        T4Site.fromJson({'key': 'a', 'mergeList': 1}).mergeList,
        isTrue,
      );
      // more.mergeList
      expect(
        T4Site.fromJson({
          'key': 'a',
          'more': {'mergeList': 1},
        }).mergeList,
        isTrue,
      );
      // 双写
      expect(
        T4Site.fromJson({
          'key': 'a',
          'mergeList': 1,
          'more': {'mergeList': 1},
        }).mergeList,
        isTrue,
      );
      // 缺省 / 显式 0
      expect(T4Site.fromJson({'key': 'a'}).mergeList, isFalse);
      expect(T4Site.fromJson({'key': 'a', 'mergeList': 0}).mergeList, isFalse);
      // toDbMap 持久化回读
      final saved = T4Site.fromJson({'key': 'a', 'mergeList': 1});
      expect(
        T4Site.fromDbMap(saved.toDbMap()).mergeList,
        isTrue,
      );
    });

    test('buildMergedLine：集名不带 remarks / 空 vodId 跳过 / 空名兜底第N集 / 线路名后缀', () {
      final line = buildMergedLine([
        T4Vod.fromJson({'vod_id': '1', 'vod_name': '小星星'}),
        T4Vod.fromJson({'vod_id': '2', 'vod_name': '拔萝卜', 'vod_remarks': '02:12'}),
        T4Vod.fromJson({'vod_name': '脏数据无id'}),
        T4Vod.fromJson({'vod_id': '4'}),
      ]);
      expect(line.name, '合并播放');
      expect(line.episodes.length, 3); // 空 vodId 被跳过
      expect(line.episodes[0].name, '小星星');
      expect(line.episodes[0].url, '1'); // url 暂存 vodId（merge 专用语义）
      expect(line.episodes[1].name, '拔萝卜'); // remarks 不拼进集名
      expect(line.episodes[2].name, '第3集'); // 全空兜底
      // 空列表 → 空线路（调用方据此降级）
      expect(buildMergedLine([]).episodes, isEmpty);
      // 线路名带来源分类后缀
      expect(
        buildMergedLine(const [], lineName: '合并播放-儿歌').name,
        '合并播放-儿歌',
      );
    });

    test('mergedPlayTarget：直链原样透传（url + 线路名 flag）', () {
      final d = T4Vod.fromJson({
        'vod_id': '1',
        'vod_play_from': '量子资源',
        'vod_play_url': '第01集\$http://cdn.x/1.m3u8',
      });
      final t = mergedPlayTarget(d)!;
      expect(t.url, 'http://cdn.x/1.m3u8');
      expect(t.flag, '量子资源');
    });

    test('mergedPlayTarget：嗅探页地址（parse=1）原样透传进 resolver 链', () {
      final d = T4Vod.fromJson({
        'vod_id': '2',
        'vod_play_from': '网页线路',
        'vod_play_url': '正片\$https://v.x/play/12345',
      });
      final t = mergedPlayTarget(d)!;
      expect(t.url, 'https://v.x/play/12345');
      expect(t.flag, '网页线路');
    });

    test('mergedPlayTarget：jx 解析地址原样透传', () {
      final d = T4Vod.fromJson({
        'vod_id': '3',
        'vod_play_from': '解析线路',
        'vod_play_url': '正片\$https://jx.x/?url=abc',
      });
      expect(mergedPlayTarget(d)!.url, 'https://jx.x/?url=abc');
    });

    test('mergedPlayTarget：空线路跳过取首个非空线路', () {
      final d = T4Vod.fromJson({
        'vod_id': '4',
        'vod_play_from': '空线\$\$\$真线',
        'vod_play_url': '\$\$\$第01集\$http://x/1.m3u8',
      });
      final t = mergedPlayTarget(d)!;
      expect(t.url, 'http://x/1.m3u8');
      expect(t.flag, '真线');
    });

    test('mergedPlayTarget：全空返回 null（调用方提示换集）', () {
      expect(mergedPlayTarget(T4Vod.fromJson({'vod_id': '5'})), isNull);
      final empty = T4Vod.fromJson({
        'vod_id': '6',
        'vod_play_from': '空线',
        'vod_play_url': '',
      });
      expect(mergedPlayTarget(empty), isNull);
    });
  });

  group('msearch 条目（SOURCE-COMPAT #27：点击跳搜索不进详情）', () {
    test('isMsearch 判定前缀，普通条目不误判', () {
      expect(T4Vod.fromJson({'vod_id': 'msearch:01'}).isMsearch, isTrue);
      expect(T4Vod.fromJson({'vod_id': '123'}).isMsearch, isFalse);
      expect(T4Vod.fromJson({'vod_id': 'msearchxxx'}).isMsearch, isFalse);
    });

    test('搜索词 vod_name 优先，前缀后携带词兜底，皆空为 null', () {
      expect(
        T4Vod.fromJson({'vod_id': 'msearch:01', 'vod_name': '流浪地球'})
            .msearchKeyword,
        '流浪地球',
      );
      expect(
        T4Vod.fromJson({'vod_id': 'msearch:庆余年', 'vod_name': ''})
            .msearchKeyword,
        '庆余年',
      );
      expect(
        T4Vod.fromJson({'vod_id': 'msearch:', 'vod_name': '  '}).msearchKeyword,
        isNull,
      );
    });

    test('非 msearch 条目 msearchKeyword 恒 null', () {
      expect(T4Vod.fromJson({'vod_id': '456'}).msearchKeyword, isNull);
    });
  });

  group('parseT4PicUrl 防盗链头后缀', () {
    test('真头后缀拆头', () {
      final r = parseT4PicUrl(
        'https://a.com/c.jpg@Referer=https://a.com/@User-Agent=Mozilla',
      );
      expect(r.url, 'https://a.com/c.jpg');
      expect(r.headers['Referer'], 'https://a.com/');
      expect(r.headers['User-Agent'], 'Mozilla');
    });

    test('地址本体 @ 不截断', () {
      expect(
        parseT4PicUrl('https://a.com/c@2x.jpg').url,
        'https://a.com/c@2x.jpg',
      );
      expect(
        parseT4PicUrl('https://user:pass@a.com/c.jpg').url,
        'https://user:pass@a.com/c.jpg',
      );
      expect(
        parseT4PicUrl('https://a.com/c.jpg?token=x@y').url,
        'https://a.com/c.jpg?token=x@y',
      );
    });
  });
}
