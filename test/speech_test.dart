import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:nexa_files/core/speech.dart';

const zero = 50364;
int time(double s) => zero + (s * 50).round();

class FakeEngine implements SpeechEngine {
  FakeEngine(this.answers);
  final List<List<int>> answers;
  final asked = <int>[];

  @override
  Future<(int, List<int>)> read(Float32List mel, int language) async {
    asked.add(language);
    return (50267, answers[asked.length - 1]);
  }

  @override
  Future<void> close() async {}
}

void main() {
  final words = SpeechWords.parse(
    jsonEncode({
      'model': {
        'vocab': {'ĠOi': 0, 'Ġmundo': 1, 'Ġn': 2, 'Ã£': 3, 'o': 4, '.': 5},
      },
    }),
  );

  test('espectro igual ao do modelo original (valores de referência em Python)', () {
    final x = Float32List(speechRate * 3);
    for (var i = 0; i < x.length; i++) {
      final t = i / speechRate;
      x[i] = .5 * sin(2 * pi * 440 * t) + .2 * sin(2 * pi * 3000 * t);
    }
    final m = speechMel(x);
    double at(int bin, int step) => m[bin * 3000 + step];
    for (final (bin, step, want) in [
      (0, 10, -.5618),
      (10, 10, 1.3487),
      (11, 100, 1.4382),
      (12, 100, 1.2935),
      (40, 299, -.5429),
      (5, 2999, -.5618),
    ]) {
      expect(at(bin, step), closeTo(want, .002), reason: '$bin,$step');
    }
  });

  test('códigos viram frases com tempo; acento partido em dois códigos volta inteiro', () {
    expect(words.text([2, 3, 4, 5]), 'não.');
    final (pieces, used) = speechPieces([time(0), 0, 1, time(2), time(2.5), 2, 3, 4, time(4)], words, 60, 10);
    expect([for (final p in pieces) (p.start, p.end, p.text)], [(60.0, 62.0, 'Oi mundo'), (62.5, 64.0, 'não')]);
    expect(used, 10);
  });

  test('janela cheia: a frase cortada no fim fica para a próxima; sem nenhuma pausa, aproveita tudo', () {
    var (pieces, used) = speechPieces([time(0), 0, time(20), time(20), 1], words, 0, 30);
    expect((pieces.single.text, used), ('Oi', 20.0));
    (pieces, used) = speechPieces([time(0), 0, 1], words, 0, 30);
    expect((pieces.single.text, used), ('Oi mundo', 30.0));
  });

  test('lê o arquivo inteiro: pula silêncio, mantém o idioma, soma os tempos e para quando pedem', () async {
    final dir = Directory.systemTemp.createTempSync('nexa_fala');
    addTearDown(() => dir.deleteSync(recursive: true));
    final noise = Int16List(speechRate * 100);
    for (var i = 0; i < speechRate * 40; i++) {
      noise[i] = (sin(i / 9) * 9000).round();
    }
    final f = File('${dir.path}/a.pcm')..writeAsBytesSync(noise.buffer.asUint8List());
    final engine = FakeEngine([
      [time(0), 0, time(25), time(25), 1],
      [time(0), 1, time(5)],
    ]);
    final progress = <double>[];
    final all = await readSpeech(f, engine, words, onPieces: (_, done) => progress.add(done), cancelled: () => false);
    expect([for (final p in all) (p.start, p.text)], [(0.0, 'Oi'), (25.0, 'mundo')]);
    expect(engine.asked, [0, 50267]);
    expect(progress.last, 1);

    await expectLater(
      readSpeech(f, engine, words, onPieces: (_, _) {}, cancelled: () => true),
      throwsA(isA<SpeechCancelled>()),
    );
  });
}
