import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter_test/flutter_test.dart';
import 'package:nexa_files/core/photo_ai.dart';
import 'package:nexa_files/core/stickers.dart';
import 'package:nexa_files/ui/whatsapp/sticker_page.dart';

void main() {
  late Directory dir;
  setUp(() => dir = Directory.systemTemp.createTempSync('nexa_figurinha'));
  tearDown(() => dir.deleteSync(recursive: true));

  final webp = Uint8List.fromList([1, 2, 3]), tray = Uint8List.fromList([9]);
  Future<StickerPack> add(StickerStore s) => s.add(webp, tray: tray, nameOf: (n) => 'Pacote $n');

  test('pacote: cresce, muda de versão, enche em 30 e apaga a pasta ao ficar vazio', () async {
    final s = StickerStore(dir.path);
    expect(await s.packs(), isEmpty);
    for (var i = 0; i < packMax + 1; i++) {
      await add(s);
      await Future<void>.delayed(const Duration(milliseconds: 2));
    }
    var packs = await s.packs();
    expect([for (final p in packs) (p.name, p.files.length, p.version)], [('Pacote 1', 30, 30), ('Pacote 2', 1, 1)]);
    expect(packs.first.files.toSet().length, packMax);
    expect(File(s.pathOf(packs.first, packs.first.files.first)).readAsBytesSync(), webp);
    expect(File(s.pathOf(packs.last, 'tray.png')).existsSync(), isTrue);

    await s.remove(packs.last, packs.last.files.single);
    expect(Directory('${dir.path}${Platform.pathSeparator}${packs.last.id}').existsSync(), isFalse);
    await s.remove(packs.first, packs.first.files.first);
    packs = await s.packs();
    expect([for (final p in packs) (p.files.length, p.version)], [(29, 31)]);

    // As chaves que o StickerProvider (Kotlin) lê.
    final j = jsonDecode(File('${dir.path}${Platform.pathSeparator}packs.json').readAsStringSync()) as Map;
    expect((j['packs'] as List).single.keys, containsAll(['id', 'name', 'version', 'files']));
  });

  test('duas figurinhas guardadas no mesmo instante não se sobrescrevem', () async {
    final s = StickerStore(dir.path);
    await add(s);
    await add(s);
    expect((await s.packs()).single.files.toSet().length, 2);
  });

  testWidgets('recorte: centraliza o que se vê, com contorno branco; a foto inteira ocupa o quadro', (t) async {
    expect(StickerPage, isNotNull);
    await t.runAsync(() async {
      // Um quadrado vermelho no canto de uma foto transparente.
      final photo = await renderImage(
        200,
        100,
        (c, _) => c.drawRect(const ui.Rect.fromLTWH(10, 20, 40, 40), ui.Paint()..color = const ui.Color(0xFFFF0000)),
      );
      final rgba = (await photo.toByteData())!.buffer.asUint8List();
      expect(visibleArea(rgba, 200, 100), const ui.Rect.fromLTRB(10, 20, 50, 60));
      expect(visibleArea(Uint8List(16), 2, 2), isNull);

      Future<List<int>> at(ui.Image i, int x, int y) async {
        final b = (await i.toByteData())!.buffer.asUint8List();
        return b.sublist((y * i.width + x) * 4, (y * i.width + x) * 4 + 4);
      }

      final outline = await stickerFrom(photo, StickerCut.outline);
      expect((outline.width, outline.height), (512, 512));
      expect(await at(outline, 256, 256), [255, 0, 0, 255]);
      expect(await at(outline, 12, 256), [255, 255, 255, 255]);
      expect((await at(outline, 2, 256))[3], 0);
      final plain = await stickerFrom(photo, StickerCut.plain);
      expect(await at(plain, 30, 256), [255, 0, 0, 255]);
      expect((await pngOf(plain, 96)).length, lessThan(50 * 1024));
    });
  });
}
