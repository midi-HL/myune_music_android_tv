import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:myune_music/lyrics/fetcher/netease_fetcher.dart';
import 'package:myune_music/lyrics/lyrics_handler.dart';
import 'package:myune_music/lyrics/parser/parsed_models.dart';
import 'package:myune_music/page/playlist/playlist_models.dart';
import 'package:myune_music/page/setting/settings_provider.dart';
import 'package:myune_music/services/notification_service.dart';
import 'package:shared_preferences/shared_preferences.dart';

const _title = 'Repeated chorus';
const _artist = 'StarNote';
const _yrc = '[1000,1000](1000,500,0)你(1500,500,0)好';

http.Response _json(Map<String, dynamic> value) => http.Response(
  jsonEncode(value),
  200,
  headers: {'content-type': 'application/json; charset=utf-8'},
);

Future<ParsedLyrics?> _fetchNetease(Map<String, dynamic> response) async {
  final result = await http.runWithClient(
    () => NeteaseFetcher().search(_title, _artist),
    () => MockClient((request) async {
      if (request.url.path == '/eapi/cloudsearch/pc') {
        return _json({
          'code': 200,
          'result': {
            'songs': [
              {
                'id': 23,
                'name': _title,
                'ar': [
                  {'name': _artist},
                ],
              },
            ],
          },
        });
      }
      expect(request.url.path, '/eapi/song/lyric/v1');
      return _json({'code': 200, ...response});
    }),
  );
  expect(result.songId, 23);
  return result.lyrics;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('LRC repeated leading timestamps', () {
    late Directory directory;

    setUp(() async {
      SharedPreferences.setMockInitialValues({
        'lyricSourceOrder': ['lrc'],
      });
      directory = await Directory.systemTemp.createTemp('lyric_timestamps_');
    });

    tearDown(() async {
      await directory.delete(recursive: true);
    });

    Future<List<LyricLine>> load(String content, {bool awlrc = false}) async {
      final settings = SettingsProvider();
      await settings.initializationFuture;
      addTearDown(settings.dispose);
      final notification = NotificationService();
      addTearDown(notification.dispose);
      final handler = LyricsHandler(
        settingsProvider: settings,
        notificationService: notification,
        notifyListeners: () {},
        getCurrentSong: () => null,
      );
      addTearDown(handler.dispose);
      final path = '${directory.path}/song';
      await File('$path.lrc').writeAsString(
        awlrc ? '[awlrc:awlrc:${base64Encode(utf8.encode(content))}]' : content,
      );
      await handler.loadLyricsForSong('$path.mp3');
      return handler.currentLyrics.where((line) => !line.isInterlude).toList();
    }

    for (final awlrc in [false, true]) {
      for (final suffix in ['', '.000', ':000']) {
        test('expands repeated entries suffix=$suffix awlrc=$awlrc', () async {
          final result = await load(
            '[00:01$suffix][00:10$suffix]副歌\n'
            '[00:01$suffix][00:10$suffix]Chorus',
            awlrc: awlrc,
          );
          expect(result.map((line) => line.timestamp.inMilliseconds), [
            1000,
            10000,
          ]);
          for (final line in result) {
            expect(line.texts, ['副歌', 'Chorus']);
            expect(line.tokens, isNull);
          }
        });
      }

      for (final markers in [('[', ']'), ('<', '>')]) {
        test('keeps inline karaoke markers $markers awlrc=$awlrc', () async {
          final (open, close) = markers;
          final result = await load(
            '[00:01.000]你${open}00:01.500${close}好${open}00:02.000$close',
            awlrc: awlrc,
          );
          expect(result, hasLength(1));
          expect(result.single.texts, ['你好']);
          expect(result.single.tokens!.single.map((token) => token.text), [
            '你',
            '好',
          ]);
          expect(
            result.single.tokens!.single.map(
              (token) => token.start.inMilliseconds,
            ),
            [1000, 1500],
          );
          expect(
            result.single.tokens!.single.map(
              (token) => token.end.inMilliseconds,
            ),
            [1500, 2000],
          );
        });
      }

      test('shifts repeated karaoke timing awlrc=$awlrc', () async {
        final result = await load(
          '[00:01.000][00:10.000]你<00:01.500>好<00:02.000>',
          awlrc: awlrc,
        );
        expect(result.map((line) => line.timestamp.inMilliseconds), [
          1000,
          10000,
        ]);
        expect(result.map((line) => line.texts.single), ['你好', '你好']);
        expect(
          result.last.tokens!.single.map((token) => token.start.inMilliseconds),
          [10000, 10500],
        );
        expect(
          result.last.tokens!.single.map((token) => token.end.inMilliseconds),
          [10500, 11000],
        );
      });

      test('keeps a leading bracket karaoke marker awlrc=$awlrc', () async {
        final result = await load(
          '[00:01.000][00:01.500]你[00:02.000]好[00:02.500]',
          awlrc: awlrc,
        );
        expect(result, hasLength(1));
        expect(result.single.timestamp.inMilliseconds, 1000);
        expect(result.single.texts, ['你好']);
        expect(
          result.single.tokens!.single.map(
            (token) => token.start.inMilliseconds,
          ),
          [1500, 2000],
        );
        expect(
          result.single.tokens!.single.map((token) => token.end.inMilliseconds),
          [2000, 2500],
        );
      });
    }
  });

  group('Netease YRC fallback', () {
    for (final lrc in [null, '', '[metadata only]']) {
      test('keeps YRC when LRC is $lrc', () async {
        final result = await _fetchNetease({
          'yrc': {'lyric': _yrc},
          if (lrc != null) 'lrc': {'lyric': lrc},
          'tlyric': {'lyric': '[00:01.000]Hello'},
          'romalrc': {'lyric': '[00:01.000]ni hao'},
        });
        expect(result, isNotNull);
        expect(result!.lines.single.text, '你好');
        expect(result.lines.single.startMs, 1000);
        expect(result.lines.single.endMs, 2000);
        expect(result.lines.single.words.map((word) => word.startMs), [
          1000,
          1500,
        ]);
        expect(result.translationLines.single.text, 'Hello');
        expect(result.romajiLines.single.text, 'ni hao');
      });
    }

    test('keeps LRC line timing when YRC also exists', () async {
      final result = await _fetchNetease({
        'yrc': {'lyric': _yrc},
        'lrc': {'lyric': '[00:00.900]你好'},
      });
      expect(result!.lines.single.startMs, 900);
      expect(result.lines.single.words, hasLength(2));
      expect(result.lines.single.words.first.startMs, 1000);
    });

    test('keeps LRC when YRC is empty', () async {
      final result = await _fetchNetease({
        'lrc': {'lyric': '[00:00.900]你好'},
      });
      expect(result!.lines.single.startMs, 900);
      expect(result.lines.single.text, '你好');
    });

    test('returns no lyrics when both sources are empty', () async {
      expect(await _fetchNetease({}), isNull);
    });
  });
}
