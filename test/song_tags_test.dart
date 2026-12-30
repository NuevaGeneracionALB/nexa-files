import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:nexa_files/core/song_tags.dart';
import 'package:nexa_files/core/video_turn.dart';

const files = 'test/fixtures/midia';

/// O som dentro do arquivo, pelo caminho que cada formato usa para achá-lo.
List<int> sound(String path) {
  final b = File(path).readAsBytesSync();
  if (path.endsWith('.m4a')) {
    final data = ByteData.sublistView(b), out = <int>[];
    void walk(int from, int to) {
      for (final (type, a, z) in mp4Boxes(b, from, to)) {
        if (const {'moov', 'trak', 'mdia', 'minf', 'stbl'}.contains(type)) walk(a, z);
        if (type != 'stco') continue;
        for (var i = 0; i < data.getUint32(a + 4); i++) {
          final p = data.getUint32(a + 8 + i * 4);
          out.addAll(b.sublist(p, p + 32));
        }
      }
    }

    walk(0, b.length);
    return out;
  }
  if (path.endsWith('.mp3')) {
    final head = String.fromCharCodes(b, 0, 3) == 'ID3' ? 10 + (b[6] << 21 | b[7] << 14 | b[8] << 7 | b[9]) : 0;
    final tail = String.fromCharCodes(b, b.length - 128, b.length - 125) == 'TAG' ? 128 : 0;
    return b.sublist(head, b.length - tail);
  }
  return b.sublist(b.length - 300);
}

void main() {
  late Directory dir;
  setUp(() => dir = Directory.systemTemp.createTempSync('nexa-tags'));
  tearDown(() => dir.deleteSync(recursive: true));

  String copy(String name) => File('$files/$name').copySync('${dir.path}/$name').path;
  final cover = Uint8List.fromList([...File('$files/capa.jpg').readAsBytesSync(), 1, 2, 3]);

  for (final name in ['v3.mp3', 'v4.mp3', 'nu.mp3', 'frente.m4a', 'fim.m4a', 'a.flac', 'a.ogg', 'a.opus']) {
    test('$name: troca tudo e o som fica igual', () async {
      final path = copy(name), before = sound(path);
      final old = await readSongTags(path);
      if (!const {'nu.mp3', 'fim.m4a'}.contains(name)) {
        expect((old.title, old.artist, old.album, old.track), ('Noite de verão', 'Banda da Vila', 'Ao vivo', '4'));
      } else {
        expect((old.title, old.cover), ('', null));
      }
      await writeSongTags(path, SongEdit(title: 'Canção 😀', artist: 'Ação', album: 'Álbum', track: '7', cover: cover));
      final now = await readSongTags(path);
      expect((now.title, now.artist, now.album, now.track), ('Canção 😀', 'Ação', 'Álbum', '7'));
      expect(now.cover, cover);
      if (name.endsWith('.ogg') || name.endsWith('.opus')) {
        // As páginas do fim são renumeradas; o som fica depois do cabeçalho de cada uma.
        expect(sound(path).sublist(200), before.sublist(200));
      } else {
        expect(sound(path), before);
      }
      expect(dir.listSync(), hasLength(1), reason: 'sem sobras');
    });
  }

  test('só mexe no que foi pedido e guarda o resto', () async {
    final path = copy('v3.mp3');
    await writeSongTags(path, const SongEdit(track: '5', album: ''));
    final now = await readSongTags(path);
    expect((now.title, now.artist, now.track), ('Noite de verão', 'Banda da Vila', '5'));
    expect(now.cover, isNotNull);
    final text = String.fromCharCodes(File(path).readAsBytesSync().take(2000));
    expect(text, contains('5/12'));
    expect(text, contains('Rock'));
  });

  test('a data muda um segundo: o Android percebe, e a música não vai para as recentes', () async {
    final path = copy('fim.m4a'), when = DateTime(2020, 5, 4, 3, 2, 1);
    File(path).setLastModifiedSync(when);
    await writeSongTags(path, const SongEdit(title: 'X'));
    expect(File(path).lastModifiedSync(), when.add(const Duration(seconds: 1)));
  });

  test('o que não dá para mudar com segurança fica como estava', () async {
    final wrong = '${dir.path}/texto.mp3';
    File(wrong).writeAsStringSync('isto não é uma música');
    for (final path in [copy('pedacos.m4a'), wrong]) {
      final before = File(path).readAsBytesSync();
      await expectLater(writeSongTags(path, const SongEdit(title: 'X')), throwsA(isA<SongTagsUnsupported>()));
      expect(File(path).readAsBytesSync(), before);
    }
    final cut = '${dir.path}/cortada.m4a';
    File(cut).writeAsBytesSync(File('$files/frente.m4a').readAsBytesSync().sublist(0, 500));
    await expectLater(readSongTags(cut), throwsA(isA<SongTagsUnsupported>()));
    expect(dir.listSync(), hasLength(3));
  });

  test('anotação antiga (2.2) é lida e regravada na 2.3', () async {
    List<int> frame(String id, String text) => [...id.codeUnits, 0, 0, text.length + 1, 0, ...text.codeUnits];
    final body = [...frame('TT2', 'Velha'), ...frame('TP1', 'Alguém')];
    final path = '${dir.path}/v2.mp3';
    File(path).writeAsBytesSync([
      ...'ID3'.codeUnits, 2, 0, 0, 0, 0, 0, body.length, ...body, //
      ...File('$files/nu.mp3').readAsBytesSync(),
    ]);
    expect((await readSongTags(path)).title, 'Velha');
    await writeSongTags(path, const SongEdit(title: 'Nova'));
    final now = await readSongTags(path);
    expect((now.title, now.artist), ('Nova', 'Alguém'));
    expect(File(path).readAsBytesSync()[3], 3);
  });
}
