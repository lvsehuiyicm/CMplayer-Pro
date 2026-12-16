import 'package:ds_player/services/music/lx_models.dart';
import 'package:ds_player/services/music/music_download_service.dart';
import 'package:ds_player/services/music/music_favorite_service.dart';
import 'package:ds_player/services/music/music_track.dart';
import 'package:flutter_test/flutter_test.dart';

/// Pro 0.0.51 音乐审计契约：收藏/下载身份不随直链变、
/// 收藏历史轨转占位重解析、音质未探明不锁 128k。
void main() {
  const info = LxMusicInfo(
    source: LxPlatform.tx,
    songmid: 'mid1',
    name: '晴天',
    singer: '周杰伦',
    durationSec: 269,
    qualitys: ['128k', 'flac'],
  );

  MusicTrack lxTrack(String url) => MusicTrack(
        id: musicTrackId(url),
        url: url,
        title: info.name,
        artist: info.singer,
        durationMs: 269000,
        audioExt: 'mp3',
        lxInfo: info,
        lxQuality: 'flac',
      );

  group('歌曲身份键', () {
    test('同曲不同直链收藏键/下载键恒同', () {
      final a = lxTrack('https://a.example/1.mp3?sig=x');
      final b = lxTrack('https://b.example/2.mp3?sig=y');
      expect(MusicFavoriteService.favKeyOf(a),
          MusicFavoriteService.favKeyOf(b));
      expect(MusicDownloadService.taskKeyOf(a),
          MusicDownloadService.taskKeyOf(b));
    });

    test('非洛雪轨身份键即轨道 id', () {
      final t = MusicTrack(id: 'abc', url: 'https://x/1.mp3', title: 't');
      expect(MusicFavoriteService.favKeyOf(t), 'abc');
      expect(MusicDownloadService.taskKeyOf(t), 'abc');
    });
  });

  group('收藏/历史重播转占位', () {
    test('洛雪轨丢旧直链转占位，素材保留', () {
      final pending = lxTrack('https://a.example/old.mp3')
          .asPendingIfResolvable();
      expect(pending.pending, isNotNull);
      expect(pending.url, 'lx://tx/mid1');
      expect(pending.lxInfo?.songmid, 'mid1');
      expect(pending.lxQuality, 'flac');
    });

    test('影视音频轨带 resolveUrl 转占位', () {
      final t = MusicTrack(
        id: 'x',
        url: 'https://a.example/old.mp3',
        title: 't',
        siteKey: 's1',
        siteApi: 'https://api.example',
        resolveUrl: 'ep1',
        lineName: '线路1',
        sourceType: 'py-local',
      );
      final pending = t.asPendingIfResolvable();
      expect(pending.pending, isNotNull);
      expect(pending.resolveUrl, 'ep1');
      expect(pending.sourceType, 'py-local');
    });

    test('本地轨与无素材轨原样返回', () {
      final local = MusicTrack(
          id: 'l', url: 'file:///sdcard/a.mp3', title: 't', lxInfo: info);
      expect(identical(local.asPendingIfResolvable(), local), isTrue);
      final bare =
          MusicTrack(id: 'b', url: 'https://x/1.mp3', title: 't');
      expect(identical(bare.asPendingIfResolvable(), bare), isTrue);
    });

    test('轨道 JSON 往返保留再解析素材', () {
      final back = MusicTrack.fromJson(lxTrack('https://a/1.mp3').toJson());
      expect(back.lxInfo?.dedupeKey, info.dedupeKey);
      expect(back.lxQuality, 'flac');
    });
  });

  group('音质挑选', () {
    test('qualitys 未探明（空）按所选直传不锁 128k', () {
      expect(lxPickQuality(const [], 'flac'), 'flac');
    });

    test('已知档位仍按曲降级', () {
      expect(lxPickQuality(const ['128k', '320k'], 'flac'), '320k');
    });
  });
}
