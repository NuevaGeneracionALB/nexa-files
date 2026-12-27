import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:image/image.dart' as img;
import 'package:nexa_files/core/jobs.dart';
import 'package:nexa_files/core/pdf_raw.dart';
import 'package:nexa_files/core/shrink.dart';
import 'package:pdfrx/pdfrx.dart';

import 'pdf_sign_test.dart' show lockedPdf;

/// Uma "foto": cores suaves com um pouco de grão, e um quadrado vermelho em cima à esquerda.
img.Image photo(int w, int h, {bool gray = false}) {
  final r = Random(3), im = img.Image(width: w, height: h);
  for (final p in im) {
    final g = r.nextInt(14);
    if (p.x < w ~/ 4 && p.y < h ~/ 4) {
      gray ? p.setRgb(30, 30, 30) : p.setRgb(210, 30, 30);
    } else {
      final v = 90 + 100 * p.x ~/ w + g;
      gray ? p.setRgb(v, v, v) : p.setRgb(v, 120 + 80 * p.y ~/ h + g, 200 - g);
    }
  }
  return im;
}

Uint8List jpg(img.Image im) => img.encodeJpg(im, quality: 97);

/// PDF A4 em que cada imagem (dicionário, conteúdo) ocupa uma página, com o texto "Texto n" por cima.
Uint8List pdfWith(List<(String, Uint8List)> images, {List<int>? use, List<(String, Uint8List)> extra = const []}) {
  final pages = use ?? [for (var i = 0; i < images.length; i++) i];
  final out = BytesBuilder(), offsets = <int>[];
  void raw(String s) => out.add(latin1.encode(s));
  void object(void Function() body) {
    offsets.add(out.length);
    raw('${offsets.length} 0 obj\n');
    body();
    raw('\nendobj\n');
  }

  void stream(String dict, List<int> data) {
    raw('<<$dict/Length ${data.length}>>stream\n');
    out.add(data);
    raw('\nendstream');
  }

  raw('%PDF-1.7\n');
  final firstImage = 4 + 2 * pages.length, firstExtra = firstImage + images.length;
  object(() => raw('<</Type/Catalog/Pages 2 0 R>>'));
  object(
    () => raw(
      '<</Type/Pages/Count ${pages.length}/Kids[${[for (var i = 0; i < pages.length; i++) '${4 + 2 * i} 0 R'].join(' ')}]>>',
    ),
  );
  object(() => raw('<</Type/Font/Subtype/Type1/BaseFont/Helvetica>>'));
  for (final (n, i) in pages.indexed) {
    object(
      () => raw(
        '<</Type/Page/Parent 2 0 R/MediaBox[0 0 595 842]/Contents ${5 + 2 * n} 0 R'
        '/Resources<</Font<</F 3 0 R>>/XObject<</I ${firstImage + i} 0 R>>>>>>',
      ),
    );
    object(
      () => stream('', latin1.encode('q 595 0 0 842 0 0 cm /I Do Q BT /F 30 Tf 100 400 Td (Texto ${n + 1}) Tj ET')),
    );
  }
  for (final (dict, data) in images) {
    object(() => stream('/Type/XObject/Subtype/Image${dict.replaceAll('EXTRA', '$firstExtra 0 R')}', data));
  }
  for (final (dict, data) in extra) {
    object(() => stream(dict, data));
  }
  final xref = out.length;
  raw('xref\n0 ${offsets.length + 1}\n0000000000 65535 f \n');
  for (final o in offsets) {
    raw('${'$o'.padLeft(10, '0')} 00000 n \n');
  }
  raw('trailer<</Size ${offsets.length + 1}/Root 1 0 R>>\nstartxref\n$xref\n%%EOF\n');
  return out.takeBytes();
}

String rgbDict(int w, int h, [String filter = '/DCTDecode']) =>
    '/Width $w/Height $h/BitsPerComponent 8/ColorSpace/DeviceRGB/Filter$filter';

/// Pixels sem perdas com o filtro "Paeth" do PNG.
Uint8List paeth(img.Image im) {
  final w = im.width, out = BytesBuilder();
  List<int> rowOf(int y) => [
    for (var x = 0; x < w; x++) ...[
      for (final p in [im.getPixel(x, y)]) ...[p.r.toInt(), p.g.toInt(), p.b.toInt()],
    ],
  ];
  var before = List.filled(w * 3, 0);
  for (var y = 0; y < im.height; y++) {
    final row = rowOf(y);
    out.addByte(4);
    for (var i = 0; i < row.length; i++) {
      final a = i >= 3 ? row[i - 3] : 0, b = before[i], c = i >= 3 ? before[i - 3] : 0;
      final p = a + b - c, pa = (p - a).abs(), pb = (p - b).abs(), pc = (p - c).abs();
      out.addByte(
        (row[i] -
                (pa <= pb && pa <= pc
                    ? a
                    : pb <= pc
                    ? b
                    : c)) &
            255,
      );
    }
    before = row;
  }
  return Uint8List.fromList(zlib.encode(out.takeBytes()));
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory dir;

  setUp(() {
    dir = Directory.systemTemp.createTempSync('nexa_reduzir');
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockMethodCallHandler(
      const MethodChannel('plugins.flutter.io/path_provider'),
      (_) async => dir.path,
    );
  });
  tearDown(() => dir.deleteSync(recursive: true));

  Future<PdfShrinker> open(Uint8List pdf) => PdfShrinker.open((File('${dir.path}/a.pdf')..writeAsBytesSync(pdf)).path);

  Future<PdfDocument> read(Uint8List pdf) async {
    final doc = await PdfDocument.openData(pdf, sourceName: 'ler${identityHashCode(pdf)}');
    addTearDown(doc.dispose);
    return doc;
  }

  /// Cor da página [n] no ponto (x, y), de 0 a 1.
  Future<(int, int, int)> colorAt(PdfDocument doc, int n, double x, double y) async {
    final r = (await doc.pages[n - 1].render(fullWidth: 200, fullHeight: 283))!;
    final i = ((y * 283).floor() * r.width + (x * 200).floor()) * 4, p = r.pixels;
    final out = (p[i + 2], p[i + 1], p[i]);
    r.dispose();
    return out;
  }

  void near((int, int, int) a, (int, int, int) b, [int by = 22]) {
    expect(
      (a.$1 - b.$1).abs() <= by && (a.$2 - b.$2).abs() <= by && (a.$3 - b.$3).abs() <= by,
      isTrue,
      reason: '$a × $b',
    );
  }

  Map<String, String> imageDict(Uint8List pdf) =>
      PdfRaw.parse(pdf).objects.values.firstWhere((o) => o.dict['Subtype'] == '/Image').dict;

  test('foto em JPEG diminui; texto e aparência ficam', () async {
    final source = pdfWith([(rgbDict(1700, 2400), jpg(photo(1700, 2400)))]);
    final s = await open(source);
    final light = await s.shrink(ShrinkLevel.light.pdf);
    final strong = await s.shrink(ShrinkLevel.strong.pdf);
    expect(light.after, lessThan(source.length));
    expect(strong.after, lessThan(light.after ~/ 2));
    expect(strong.worthIt, isTrue);
    expect(imageDict(strong.bytes)['Height'], '1170');
    final old = await read(source), now = await read(strong.bytes);
    expect((await now.pages.first.loadText())!.fullText.trim(), 'Texto 1');
    near(await colorAt(now, 1, .1, .1), (210, 30, 30));
    near(await colorAt(now, 1, .8, .8), await colorAt(old, 1, .8, .8));
  });

  test('pixels sem perdas (com o filtro do PNG) viram JPEG', () async {
    final im = photo(900, 1200);
    final source = pdfWith([
      (
        '${rgbDict(900, 1200, '/FlateDecode')}/DecodeParms<</Predictor 15/Colors 3/BitsPerComponent 8/Columns 900>>',
        paeth(im),
      ),
    ]);
    final r = await (await open(source)).shrink(ShrinkLevel.medium.pdf);
    expect(r.after, lessThan(source.length ~/ 3));
    near(await colorAt(await read(r.bytes), 1, .1, .1), (210, 30, 30));
    near(await colorAt(await read(r.bytes), 1, .8, .8), await colorAt(await read(source), 1, .8, .8));
  });

  test('cinza continua cinza', () async {
    final im = photo(1200, 1600, gray: true);
    final bytes = Uint8List.fromList(zlib.encode([for (final p in im) p.r.toInt()]));
    final source = pdfWith([
      ('/Width 1200/Height 1600/BitsPerComponent 8/ColorSpace/DeviceGray/Filter/FlateDecode', bytes),
    ]);
    final r = await (await open(source)).shrink(ShrinkLevel.medium.pdf);
    expect(r.after, lessThan(source.length ~/ 2));
    near(await colorAt(await read(r.bytes), 1, .1, .1), (30, 30, 30));
  });

  test('transparência é mantida e a máscara não é tocada', () async {
    final mask = Uint8List.fromList(zlib.encode([for (var i = 0; i < 1200 * 1600; i++) i % 1200 < 600 ? 255 : 0]));
    final source = pdfWith(
      [('${rgbDict(1200, 1600)}/SMask EXTRA', jpg(photo(1200, 1600)))],
      extra: [
        (
          '/Type/XObject/Subtype/Image/Width 1200/Height 1600/BitsPerComponent 8/ColorSpace/DeviceGray/Filter/FlateDecode',
          mask,
        ),
      ],
    );
    final r = await (await open(source)).shrink(ShrinkLevel.strong.pdf);
    expect(r.worthIt, isTrue);
    final doc = await read(r.bytes);
    near(await colorAt(doc, 1, .1, .1), (210, 30, 30));
    near(await colorAt(doc, 1, .9, .1), (255, 255, 255), 2);
  });

  test('a mesma foto em muitas páginas é reduzida uma vez só', () async {
    final source = pdfWith([(rgbDict(1700, 2400), jpg(photo(1700, 2400)))], use: List.filled(12, 0));
    final r = await (await open(source)).shrink(ShrinkLevel.strong.pdf);
    expect(r.after, lessThan(source.length ~/ 5));
    final doc = await read(r.bytes);
    expect(doc.pages, hasLength(12));
    near(await colorAt(doc, 12, .1, .1), (210, 30, 30));
  });

  test('não mexe em CMYK, paleta, cor transparente nem negativo', () async {
    final data = Uint8List.fromList(zlib.encode([for (var i = 0; i < 200 * 200; i++) i * 7919 % 251]));
    final plain = jpg(photo(300, 300));
    final source = pdfWith([
      (
        '/Width 200/Height 200/BitsPerComponent 8/ColorSpace[/Indexed/DeviceRGB 255 <${'01' * 768}>]/Filter/FlateDecode',
        data,
      ),
      ('/Width 100/Height 100/BitsPerComponent 8/ColorSpace/DeviceCMYK/Filter/FlateDecode', data),
      ('${rgbDict(300, 300)}/Mask[0 5 0 5 0 5]', plain),
      ('${rgbDict(300, 300)}/Decode[1 0 1 0 1 0]', plain),
    ]);
    expect((await open(source)).hasImages, isFalse);
  });

  test('caber num limite usa a melhor qualidade que cabe; impossível dá o menor', () async {
    final source = pdfWith([for (var i = 0; i < 3; i++) (rgbDict(1700, 2400), jpg(photo(1700, 2400)))]);
    final s = await open(source);
    final small = (await s.shrink((side: 700, quality: 28))).after;
    final limit = (await s.shrink((side: 1754, quality: 68))).after + 2000;
    final r = await s.fit(limit);
    expect(r.after, lessThanOrEqualTo(limit));
    expect(r.after, greaterThan(limit * .7));
    expect((await s.fit(1000)).after, small);
  });

  test('só texto: avisa que não vale a pena em vez de estragar', () async {
    final s = await open(pdfWith([(rgbDict(8, 8), jpg(photo(8, 8)))]));
    final first = await s.shrink(ShrinkLevel.strong.pdf);
    final again = await (await open(first.bytes)).shrink(ShrinkLevel.strong.pdf);
    expect(again.worthIt, isFalse);
  });

  test('PDF com senha é recusado, para não perder a proteção', () async {
    await expectLater(open(lockedPdf('segredo')), throwsA(isA<PdfLockedException>()));
  });

  test('largar no meio para o trabalho', () async {
    final s = await open(pdfWith([for (var i = 0; i < 8; i++) (rgbDict(1700, 2400), jpg(photo(1700, 2400)))]));
    final run = ShrinkRun();
    await expectLater(
      s.shrink(ShrinkLevel.medium.pdf, run: run, onProgress: (_) => run.cancel()),
      throwsA(isA<JobCancelled>()),
    );
  });

  test('foto: diminui, mantém a data e não sai deitada', () async {
    final im = photo(3000, 2000)
      ..exif.imageIfd.orientation = 6
      ..exif.exifIfd['DateTimeOriginal'] = '2026:12:20 16:42:00';
    final file = File('${dir.path}/praia.jpg')..writeAsBytesSync(jpg(im));
    final out = (await shrinkPhoto(file.path, ShrinkLevel.strong.photo))!;
    expect(out.length, lessThan(file.lengthSync() ~/ 4));
    final now = img.decodeJpg(out)!;
    expect((now.width, now.height), (853, 1280));
    expect(now.exif.imageIfd.orientation ?? 1, 1);
    expect('${now.exif.exifIfd['DateTimeOriginal']}', contains('2026:12:20'));
    final p = now.getPixel(800, 50); // em pé, o quadrado vermelho foi para o canto de cima à direita
    near((p.r.toInt(), p.g.toInt(), p.b.toInt()), (210, 30, 30));
  });

  test('foto pequena fica como está; PNG transparente ganha fundo branco', () async {
    final small = File('${dir.path}/p.jpg')..writeAsBytesSync(img.encodeJpg(photo(300, 200), quality: 40));
    expect(await shrinkPhoto(small.path, ShrinkLevel.light.photo), isNull);
    final clear = photo(1500, 1500).convert(numChannels: 4);
    for (final p in clear) {
      if (p.x > 750) p.a = 0;
    }
    final png = File('${dir.path}/c.png')..writeAsBytesSync(img.encodePng(clear));
    final now = img.decodeJpg((await shrinkPhoto(png.path, ShrinkLevel.medium.photo))!)!;
    final p = now.getPixel(1400, 700);
    near((p.r.toInt(), p.g.toInt(), p.b.toInt()), (255, 255, 255), 3);
  });
}
