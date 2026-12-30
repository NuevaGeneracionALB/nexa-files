import 'dart:io';
import 'dart:typed_data';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:nexa_files/core/media_tools.dart';
import 'package:nexa_files/core/video_turn.dart';
import 'package:nexa_files/ui/media/ringtone_page.dart' show loudestStart;

const mb = 1024 * 1024;

MediaInfo video({int width = 1920, int height = 1080, int seconds = 204, int bytes = 412 * mb, bool sound = true}) =>
    MediaInfo(
      length: Duration(seconds: seconds),
      width: width,
      height: height,
      bytes: bytes,
      hasSound: sound,
    );

/// O giro anotado: (a, b, c, d) e o deslocamento, em pixels.
Future<List<int>> matrixOf(String path) async {
  final f = await File(path).open();
  final (_, moov) = (await readMoov(f))!;
  await f.close();
  final trak = mp4Boxes(moov, 8, moov.length).firstWhere((b) => b.$1 == 'trak');
  final tkhd = mp4Boxes(moov, trak.$2, trak.$3).firstWhere((b) => b.$1 == 'tkhd');
  final d = ByteData.sublistView(moov);
  return [
    for (final o in const [0, 4, 12, 16, 24, 28]) d.getInt32(tkhd.$2 + 40 + o) ~/ 65536,
  ];
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('girar', () {
    late Directory dir;
    setUp(() => dir = Directory.systemTemp.createTempSync('nexa-girar'));
    tearDown(() => dir.deleteSync(recursive: true));
    const source = 'test/fixtures/midia/v.mp4';

    test('troca só a anotação, e quatro voltas dão no original', () async {
      final right = '${dir.path}/1.mp4', back = '${dir.path}/2.mp4', half = '${dir.path}/3.mp4';
      expect(await turnVideo(source, right, 1), isTrue);
      expect(await matrixOf(right), [0, 1, -1, 0, 36, 0]);
      final a = File(source).readAsBytesSync(), b = File(right).readAsBytesSync();
      expect(b.length, a.length);
      expect(
        [
          for (var i = 0; i < a.length; i++)
            if (a[i] != b[i]) i,
        ].length,
        lessThan(36),
      );
      expect(await turnVideo(source, half, 2), isTrue);
      expect(await matrixOf(half), [-1, 0, 0, -1, 64, 36]);
      expect(await turnVideo(right, back, 3), isTrue);
      expect(File(back).readAsBytesSync(), a);
    });

    test('o que não é MP4 não gera arquivo', () async {
      final text = '${dir.path}/a.mp4', out = '${dir.path}/b.mp4';
      File(text).writeAsStringSync('nada de vídeo por aqui');
      expect(await turnVideo(text, out, 1), isFalse);
      expect(File(out).existsSync(), isFalse);
    });
  });

  group('reduzir', () {
    test('média de um vídeo de 3:24 e 412 MB fica perto de 58 MB', () {
      final v = video(), p = VideoPlan.level(v, VideoLevel.medium);
      expect((p.lines, p.rate), (720, 2200000));
      expect(p.bytes / mb, closeTo(57, 2));
      expect(p.worthIt(v), isTrue);
    });

    test('nunca aumenta a imagem nem gasta mais que o original', () {
      final v = video(width: 480, height: 854, bytes: 12 * mb), p = VideoPlan.level(v, VideoLevel.high);
      expect(p.lines, 480);
      expect(p.bytes, lessThanOrEqualTo(v.bytes));
      expect(p.worthIt(v), isFalse);
    });

    test('caber: usa a maior imagem que o limite permite e avisa quando não dá', () {
      final v = video();
      for (final (limit, lines) in [(100, 1080), (64, 720), (25, 480), (16, 360)]) {
        final p = VideoPlan.fit(v, limit * mb);
        expect(p.lines, lines, reason: '$limit MB');
        expect(p.bytes, lessThan(limit * mb));
        expect(p.fits, isTrue);
      }
      expect(VideoPlan.fit(v, 3 * mb).fits, isFalse);
      expect(VideoPlan.fit(v, 25 * mb, tight: .8).rate, lessThan(VideoPlan.fit(v, 25 * mb).rate));
    });
  });

  group('dividir', () {
    const channel = MethodChannel('nexa/media');
    final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    tearDown(() => messenger.setMockMethodCallHandler(channel, null));
    Future<SplitPlan> plan(List<int> points, {int total = 272}) {
      messenger.setMockMethodCallHandler(channel, (_) async => points);
      return planSplit('v.mp4', const Duration(seconds: 90), Duration(seconds: total));
    }

    test('última parte curta pode se juntar à anterior', () async {
      final p = await plan([0, 90000000, 180000000, 270000000]);
      expect((p.count, p.exact, p.shortEnd), (4, false, true));
      final j = p.joinEnd();
      expect((j.count, j.lengthOf(2)), (3, const Duration(seconds: 92)));
      expect(j.shortEnd, isFalse);
    });

    test('sem quadro inteiro onde cortar, corta no tempo certo e refaz', () async {
      final p = await plan([], total: 200);
      expect(p.exact, isTrue);
      expect([for (final s in p.starts) s.inSeconds], [0, 90, 180]);
      // Sobra de arredondamento não vira parte.
      expect(SplitPlan.every(const Duration(seconds: 30), const Duration(milliseconds: 60200)).count, 2);
    });
  });

  test('sugere o trecho mais forte da música', () {
    final bars = [for (var i = 0; i < 100; i++) i >= 60 && i < 80 ? 1.0 : .3];
    expect(loudestStart(bars, const Duration(seconds: 100), const Duration(seconds: 20)), const Duration(seconds: 60));
    expect(
      loudestStart(List.filled(100, .5), const Duration(seconds: 100), const Duration(seconds: 20)),
      Duration.zero,
    );
    expect(loudestStart(bars, const Duration(seconds: 10), const Duration(seconds: 20)), Duration.zero);
  });

  test('tempos', () {
    expect(mediaClock(const Duration(milliseconds: 89900)), '1:30');
    expect(mediaClock(const Duration(hours: 1, minutes: 2, seconds: 3)), '1:02:03');
  });
}
