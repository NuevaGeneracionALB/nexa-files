import 'dart:io';
import 'dart:typed_data';

/// Formatos que guardam o giro em uma anotação: girar é só trocá-la.
const turnableExts = {'mp4', 'm4v', 'mov', '3gp', '3g2'};

int _u32(Uint8List b, int at) => ByteData.sublistView(b).getUint32(at);
int _i32(Uint8List b, int at) => ByteData.sublistView(b).getInt32(at);

/// Caixas (tipo, início do conteúdo, fim) de um trecho de MP4.
Iterable<(String, int, int)> mp4Boxes(Uint8List b, int from, int to) sync* {
  var at = from;
  while (at + 8 <= to) {
    var size = _u32(b, at), head = 8;
    if (size == 1 && at + 16 <= to) {
      size = ByteData.sublistView(b).getUint64(at + 8);
      head = 16;
    } else if (size == 0) {
      size = to - at;
    }
    if (size < head || at + size > to) return;
    yield (String.fromCharCodes(b, at + 4, at + 8), at + head, at + size);
    at += size;
  }
}

/// Lê o índice ("moov") do MP4: (onde começa, a caixa inteira). null: não é um MP4 comum.
Future<(int, Uint8List)?> readMoov(RandomAccessFile f) async {
  final end = await f.length();
  var at = 0;
  while (at + 8 <= end) {
    await f.setPosition(at);
    final head = await f.read(16);
    if (head.length < 8) return null;
    var size = _u32(head, 0);
    if (size == 1) {
      if (head.length < 16) return null;
      size = ByteData.sublistView(head).getUint64(8);
    } else if (size == 0) {
      size = end - at;
    }
    if (size < 8 || at + size > end) return null;
    if (String.fromCharCodes(head, 4, 8) == 'moov') {
      if (size > 256 << 20) return null;
      await f.setPosition(at);
      return (at, await f.read(size));
    }
    at += size;
  }
  return null;
}

/// Gira a anotação de cada faixa de imagem de [moov] em [turns] quartos de volta para a direita. Devolve quantas mudou.
int turnMoov(Uint8List moov, int turns) {
  final data = ByteData.sublistView(moov);
  var changed = 0;
  final head = _u32(moov, 0) == 1 ? 16 : 8;
  for (final (type, from, to) in mp4Boxes(moov, head, moov.length)) {
    if (type != 'trak') continue;
    int? matrix;
    var picture = false;
    for (final (type, from, to) in mp4Boxes(moov, from, to)) {
      if (type == 'tkhd') {
        final at = from + (moov[from] == 1 ? 52 : 40); // versão 1 tem datas de 64 bits
        if (at + 44 <= to) matrix = at;
      } else if (type == 'mdia') {
        for (final (type, from, to) in mp4Boxes(moov, from, to)) {
          if (type == 'hdlr' && from + 12 <= to) picture = String.fromCharCodes(moov, from + 8, from + 12) == 'vide';
        }
      }
    }
    if (matrix == null || !picture) continue;
    var a = _i32(moov, matrix), b = _i32(moov, matrix + 4);
    var c = _i32(moov, matrix + 12), d = _i32(moov, matrix + 16);
    final w = _i32(moov, matrix + 36), h = _i32(moov, matrix + 40);
    for (var i = 0; i < turns % 4; i++) {
      (a, b, c, d) = (-b, a, -d, c);
    }
    // Depois de girar, a imagem precisa voltar para dentro do quadro.
    int back(int p, int q) {
      final x = p * w ~/ 65536, y = q * h ~/ 65536;
      return -[0, x, y, x + y].reduce((m, v) => v < m ? v : m);
    }

    for (final (at, v) in [(0, a), (4, b), (12, c), (16, d), (24, back(a, c)), (28, back(b, d))]) {
      data.setInt32(matrix + at, v);
    }
    changed++;
  }
  return changed;
}

/// Copia [path] em [out] já girado, sem refazer o vídeo. false: o formato não guarda o giro (e [out] não fica).
Future<bool> turnVideo(String path, String out, int turns) async {
  final source = await File(path).open();
  final int at;
  final Uint8List moov;
  try {
    final found = await readMoov(source);
    if (found == null) return false;
    (at, moov) = found;
  } finally {
    await source.close();
  }
  if (turnMoov(moov, turns) == 0) return false;
  try {
    await File(path).copy(out);
    final f = await File(out).open(mode: FileMode.append);
    try {
      await f.setPosition(at);
      await f.writeFrom(moov);
      await f.flush();
    } finally {
      await f.close();
    }
  } on Object {
    await File(out).delete().catchError((_) => File(out));
    rethrow;
  }
  return true;
}
