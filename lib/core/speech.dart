import 'dart:convert';
import 'dart:io';
import 'dart:isolate';
import 'dart:math';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:flutter/services.dart';
import 'package:path_provider/path_provider.dart';

import 'fs.dart';
import 'photo_ai.dart' show openSpeechEngine;

// Áudio em texto no próprio aparelho (Whisper): o som vira um espectro de 30 em 30 s, o modelo devolve o texto com o
// tempo de cada frase.

const speechRate = 16000, _window = 30 * speechRate;
const _bins = 80, _frames = 3000, _fft = 400, _hop = 160;

/// Uma frase e quando ela é dita.
class SpeechPiece {
  const SpeechPiece(this.start, this.end, this.text);
  factory SpeechPiece.fromJson(List<dynamic> j) =>
      SpeechPiece((j[0] as num).toDouble(), (j[1] as num).toDouble(), j[2] as String);
  final double start, end; // segundos
  final String text;
  List<Object> toJson() => [start, end, text];
}

/// O modelo. Uma interface para os testes não precisarem do motor nativo.
abstract class SpeechEngine {
  /// Códigos do texto e dos tempos no espectro de 30 s. [language] 0: descobre sozinho. Devolve também o idioma.
  Future<(int language, List<int> tokens)> read(Float32List mel, int language);
  Future<void> close();
}

// ---------------------------------------------------------------------------------------------
// Som → espectro

double _hz(double mel) => mel < 15 ? mel * 200 / 3 : 1000 * exp((mel - 15) * log(6.4) / 27);

/// Filtros mel (escala Slaney), os mesmos com que o modelo foi treinado.
List<(int, Float64List)> _filters() {
  final top = 15 + log(8) * 27 / log(6.4);
  final p = [for (var i = 0; i < _bins + 2; i++) _hz(top * i / (_bins + 1))];
  return [
    for (var m = 0; m < _bins; m++)
      () {
        final w = <double>[];
        var first = -1;
        for (var k = 0; k <= _fft ~/ 2; k++) {
          final f = k * speechRate / _fft;
          final v = max(0.0, min((f - p[m]) / (p[m + 1] - p[m]), (p[m + 2] - f) / (p[m + 2] - p[m + 1])));
          if (v > 0 && first < 0) first = k;
          if (first >= 0 && (v > 0 || w.isEmpty)) w.add(v * 2 / (p[m + 2] - p[m]));
        }
        return (max(first, 0), Float64List.fromList(w));
      }(),
  ];
}

/// Transformada de 400 pontos: divide por 2 até 25 e resolve o resto direto.
class _Fourier {
  final _cos = Float64List(_fft), _sin = Float64List(_fft);
  _Fourier() {
    for (var i = 0; i < _fft; i++) {
      _cos[i] = cos(2 * pi * i / _fft);
      _sin[i] = sin(2 * pi * i / _fft);
    }
  }

  void run(Float64List input, int offset, int stride, int n, Float64List re, Float64List im, int at) {
    final turn = _fft ~/ n;
    if (n.isOdd) {
      for (var k = 0; k < n; k++) {
        var a = 0.0, b = 0.0;
        for (var j = 0; j < n; j++) {
          final t = (k * j % n) * turn, v = input[offset + j * stride];
          a += v * _cos[t];
          b -= v * _sin[t];
        }
        re[at + k] = a;
        im[at + k] = b;
      }
      return;
    }
    final h = n ~/ 2;
    run(input, offset, stride * 2, h, re, im, at);
    run(input, offset + stride, stride * 2, h, re, im, at + h);
    for (var k = 0; k < h; k++) {
      final c = _cos[k * turn], s = _sin[k * turn];
      final x = re[at + h + k], y = im[at + h + k];
      final tr = c * x + s * y, ti = c * y - s * x;
      final er = re[at + k], ei = im[at + k];
      re[at + k] = er + tr;
      im[at + k] = ei + ti;
      re[at + h + k] = er - tr;
      im[at + h + k] = ei - ti;
    }
  }
}

/// Espectro de até 30 s de [pcm], completado com silêncio: 80 faixas × 3000 passos.
Float32List speechMel(Float32List pcm) {
  const pad = _fft ~/ 2;
  final x = Float64List(_window + 2 * pad);
  for (var i = 0; i < min(pcm.length, _window); i++) {
    x[pad + i] = pcm[i];
  }
  for (var i = 0; i < pad; i++) {
    x[i] = x[2 * pad - i]; // espelha as pontas
    x[_window + pad + i] = x[_window + pad - 2 - i];
  }
  final win = [for (var i = 0; i < _fft; i++) .5 - .5 * cos(2 * pi * i / _fft)];
  final filters = _filters(), fourier = _Fourier();
  final frame = Float64List(_fft), re = Float64List(_fft), im = Float64List(_fft);
  final out = Float32List(_bins * _frames);
  var top = -10.0;
  for (var t = 0; t < _frames; t++) {
    for (var i = 0; i < _fft; i++) {
      frame[i] = x[t * _hop + i] * win[i];
    }
    fourier.run(frame, 0, 1, _fft, re, im, 0);
    for (final (m, (first, w)) in filters.indexed) {
      var s = 0.0;
      for (var k = 0; k < w.length; k++) {
        s += w[k] * (re[first + k] * re[first + k] + im[first + k] * im[first + k]);
      }
      final v = log(max(s, 1e-10)) / ln10;
      if (v > top) top = v;
      out[m * _frames + t] = v;
    }
  }
  for (var i = 0; i < out.length; i++) {
    out[i] = (max(out[i], top - 8) + 4) / 4;
  }
  return out;
}

// ---------------------------------------------------------------------------------------------
// Códigos → texto

const _timeZero = 50364; // <|0.00|>; daqui em diante, de 0,02 em 0,02 s

class SpeechWords {
  SpeechWords(this._pieces);

  /// Lê o "tokenizer.json" do modelo.
  factory SpeechWords.parse(String json) {
    final vocab = ((jsonDecode(json) as Map)['model'] as Map)['vocab'] as Map<String, dynamic>;
    final byte = <int, int>{};
    var extra = 256;
    for (var b = 0; b < 256; b++) {
      final printable = b >= 33 && b < 127 || b >= 161 && b < 173 || b >= 174;
      byte[printable ? b : extra++] = b;
    }
    final out = List<List<int>>.filled(vocab.values.cast<int>().reduce(max) + 1, const []);
    vocab.forEach((text, id) => out[id as int] = [for (final c in text.codeUnits) ?byte[c]]);
    return SpeechWords(out);
  }
  final List<List<int>> _pieces;

  String text(Iterable<int> tokens) => utf8.decode([
    for (final t in tokens)
      if (t < _pieces.length) ..._pieces[t],
  ], allowMalformed: true).trim();
}

/// As frases de uma janela que começa em [from] s e tem [length] s de som, e quanto dela foi lido até o fim.
(List<SpeechPiece>, double) speechPieces(List<int> tokens, SpeechWords words, double from, double length) {
  final out = <SpeechPiece>[];
  var start = 0.0, last = 0.0;
  var text = <int>[];
  double at(int t) => min((t - _timeZero) * .02, length);
  void close(double end) {
    final s = words.text(text);
    // Em trechos sem fala o modelo às vezes repete a última frase.
    if (s.isNotEmpty && (out.isEmpty || out.last.text != s)) {
      out.add(SpeechPiece(from + start, from + max(start, end), s));
    }
    text = [];
  }

  for (final t in tokens) {
    if (t < _timeZero) {
      text.add(t);
    } else if (text.isEmpty) {
      start = at(t);
    } else {
      close(last = at(t));
      start = last;
    }
  }
  if (text.isNotEmpty) {
    if (length < 30 || last < 1) {
      close(length);
      last = length;
    }
    // Senão, a frase foi cortada pelo fim da janela: a próxima começa nela.
  }
  // Terminou em uma frase fechada: até o fim da janela não há mais fala.
  final n = tokens.length;
  final closed = n > 1 && tokens[n - 1] >= _timeZero && tokens[n - 2] < _timeZero;
  return (out, closed || length < 30 || last < 1 ? length : last);
}

/// Média do som: abaixo disto é silêncio, e ler silêncio só inventa texto.
bool speechSilent(Float32List pcm) {
  const step = speechRate ~/ 4;
  for (var i = 0; i + step <= pcm.length; i += step) {
    var s = 0.0;
    for (var k = i; k < i + step; k++) {
      s += pcm[k] * pcm[k];
    }
    if (sqrt(s / step) > .003) return false;
  }
  return true;
}

// ---------------------------------------------------------------------------------------------

const _channel = MethodChannel('nexa/speech');

class SpeechCancelled implements Exception {
  const SpeechCancelled();
}

/// Lê [samples] amostras a partir de [at] do arquivo cru de 16 bits.
Future<Float32List> _pcm(RandomAccessFile f, int at, int samples) async {
  await f.setPosition(at * 2);
  final bytes = await f.read(samples * 2);
  final data = ByteData.sublistView(bytes);
  final out = Float32List(bytes.length ~/ 2);
  for (var i = 0; i < out.length; i++) {
    out[i] = data.getInt16(i * 2, Endian.little) / 32768;
  }
  return out;
}

Future<Float32List> _melOf(Float32List pcm) => Isolate.run(() => speechMel(pcm));

/// Transforma o som cru em [file] em frases, entregues a cada trecho lido por [onPieces] (com o quanto já foi, 0 a 1).
Future<List<SpeechPiece>> readSpeech(
  File file,
  SpeechEngine engine,
  SpeechWords words, {
  required void Function(List<SpeechPiece> all, double done) onPieces,
  required bool Function() cancelled,
}) async {
  final total = await file.length() ~/ 2;
  final all = <SpeechPiece>[];
  final f = await file.open();
  try {
    var language = 0;
    for (var at = 0; at < total;) {
      if (cancelled()) throw const SpeechCancelled();
      final pcm = await _pcm(f, at, min(_window, total - at));
      var used = pcm.length / speechRate;
      if (!speechSilent(pcm)) {
        final mel = await _melOf(pcm);
        if (cancelled()) throw const SpeechCancelled();
        final (lang, tokens) = await engine.read(mel, language);
        final (pieces, read) = speechPieces(tokens, words, at / speechRate, used);
        if (pieces.isNotEmpty) language = lang; // só confia no idioma de um trecho com fala
        all.addAll(pieces);
        used = read;
      }
      at += max((used * speechRate).round(), speechRate);
      onPieces(List.of(all), min(1, at / total));
    }
  } finally {
    await f.close();
  }
  return all;
}

/// Onde fica o texto já lido de [path], para não ler de novo; muda se o arquivo mudar.
Future<File> _memo(String path) async {
  final s = await FileStat.stat(path);
  final key = sha1.convert(utf8.encode('$path|${s.size}|${s.modified.millisecondsSinceEpoch}'));
  return File(joinPath(joinPath((await getApplicationCacheDirectory()).path, 'fala'), '$key.json'));
}

Future<List<SpeechPiece>?> savedSpeech(String path) async {
  try {
    final j = jsonDecode(await (await _memo(path)).readAsString()) as List;
    return [for (final p in j) SpeechPiece.fromJson(p as List)];
  } on Object {
    return null; // nunca lido, ou o cache foi limpo
  }
}

/// Áudio ou vídeo em [path] para texto. [keep]: guarda o resultado (não, para arquivos do cofre).
Future<List<SpeechPiece>> speechToText(
  String path, {
  required void Function(List<SpeechPiece> all, double done) onPieces,
  required bool Function() cancelled,
  bool keep = true,
}) async {
  final dir = await getTemporaryDirectory();
  final raw = File(joinPath(dir.path, 'fala_${DateTime.now().microsecondsSinceEpoch}.pcm'));
  try {
    await _channel.invokeMethod<void>('decode', {'path': path, 'out': raw.path});
    if (cancelled()) throw const SpeechCancelled();
    final (engine, words) = await openSpeechEngine();
    final List<SpeechPiece> all;
    try {
      all = await readSpeech(raw, engine, words, onPieces: onPieces, cancelled: cancelled);
    } finally {
      await engine.close();
    }
    if (keep) {
      final memo = await _memo(path);
      await memo.parent.create(recursive: true);
      await memo.writeAsString(jsonEncode(all));
    }
    return all;
  } on PlatformException {
    if (cancelled()) throw const SpeechCancelled();
    rethrow;
  } finally {
    if (await raw.exists()) await raw.delete();
  }
}

Future<void> cancelSpeech() => _channel.invokeMethod<void>('cancel');
