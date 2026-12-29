import 'dart:convert';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:image/image.dart' as img;
import 'package:nexa_files/core/pdf_pages.dart';
import 'package:pdfrx/pdfrx.dart';

/// PDF em que a página i diz "Folha i" e tem largura 600 + i (dá para saber quem é quem). Com título e um marcador.
Uint8List samplePdf(int pages, {String word = 'Folha', String extra = ''}) {
  final o = <String>[
    '<</Type/Catalog/Pages 2 0 R/Outlines 4 0 R$extra>>',
    '<</Type/Pages/Count $pages/Kids[${[for (var i = 0; i < pages; i++) '${6 + 2 * i} 0 R'].join(' ')}]>>',
    '<</Type/Font/Subtype/Type1/BaseFont/Helvetica>>',
    '<</Type/Outlines/First 5 0 R/Last 5 0 R/Count 1>>',
    '<</Title(Capitulo)/Parent 4 0 R/Dest[${6 + 2 * (pages - 1)} 0 R/Fit]>>',
    for (var i = 0; i < pages; i++) ...[
      '<</Type/Page/Parent 2 0 R/MediaBox[0 0 ${601 + i} 800]/Resources<</Font<</F 3 0 R>>>>/Contents ${7 + 2 * i} 0 R>>',
      () {
        final c = 'BT /F 40 Tf 60 700 Td ($word ${i + 1}) Tj ET';
        return '<</Length ${c.length}>>stream\n$c\nendstream';
      }(),
    ],
  ];
  final info = o.length + 1;
  o.add('<</Title(Contrato)>>');
  final out = StringBuffer('%PDF-1.7\n'), offsets = <int>[];
  for (final (i, x) in o.indexed) {
    offsets.add(out.length);
    out.write('${i + 1} 0 obj\n$x\nendobj\n');
  }
  final xref = out.length;
  out.write('xref\n0 ${o.length + 1}\n0000000000 65535 f \n');
  for (final x in offsets) {
    out.write('${'$x'.padLeft(10, '0')} 00000 n \n');
  }
  out.write('trailer<</Size ${o.length + 1}/Root 1 0 R/Info $info 0 R>>\nstartxref\n$xref\n%%EOF\n');
  return latin1.encode(out.toString());
}

/// Tudo que está escrito no arquivo, com os blocos comprimidos abertos: o que um curioso acharia dentro dele.
String everything(Uint8List pdf) {
  final raw = latin1.decode(pdf), out = StringBuffer(raw);
  for (final m in RegExp(r'stream\r?\n').allMatches(raw)) {
    if (raw.startsWith('end', m.start - 3 < 0 ? 0 : m.start - 3)) continue;
    final end = raw.indexOf('endstream', m.end);
    if (end < 0) continue;
    final sink = StringBuffer();
    try {
      RawZLibFilter filter = RawZLibFilter.inflateFilter();
      filter.process(pdf, m.end, end);
      for (List<int>? part; (part = filter.processed()) != null;) {
        sink.write(latin1.decode(part!));
      }
    } on Object {
      // não é zlib
    }
    out.write(sink);
  }
  return out.toString();
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory dir;
  late File file;

  setUp(() {
    dir = Directory.systemTemp.createTempSync('nexa_paginas');
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockMethodCallHandler(
      const MethodChannel('plugins.flutter.io/path_provider'),
      (_) async => dir.path,
    );
    file = File('${dir.path}/contrato.pdf')..writeAsBytesSync(samplePdf(4));
  });
  tearDown(() => dir.deleteSync(recursive: true));

  Future<PdfPages> open() async {
    final p = await PdfPages.open(file.path);
    addTearDown(p.dispose);
    return p;
  }

  /// O que cada página do PDF [bytes] diz, com o giro: "Folha 2 clockwise90".
  Future<List<String>> read(Uint8List bytes) async {
    final doc = await PdfDocument.openData(bytes, sourceName: 'ler${bytes.hashCode}');
    try {
      return [
        for (final p in doc.pages)
          '${(await p.loadText())?.fullText.trim() ?? ''}${p.rotation == PdfPageRotation.none ? '' : ' ${p.rotation.name}'}',
      ];
    } finally {
      await doc.dispose();
    }
  }

  PdfSheet at(PdfPages p, int n) => p.sheets[n - 1];

  test('arrastar muda a ordem, vale um desfazer só, e soltar no lugar não conta', () async {
    final p = await open();
    p
      ..startDrag(at(p, 4))
      ..dragOver(at(p, 3))
      ..dragOver(at(p, 1))
      ..endDrag();
    expect(await read(await p.build()), ['Folha 4', 'Folha 1', 'Folha 2', 'Folha 3']);
    p.undo();
    expect(p.canUndo, isFalse);
    expect(await read(await p.build()), ['Folha 1', 'Folha 2', 'Folha 3', 'Folha 4']);
    final first = at(p, 1);
    p
      ..startDrag(first)
      ..dragOver(at(p, 2))
      ..dragOver(at(p, 1))
      ..endDrag();
    expect(p.canUndo, isFalse);
  });

  test('arrastar uma selecionada leva as outras selecionadas, na ordem', () async {
    final p = await open();
    p
      ..toggle(at(p, 1))
      ..toggle(at(p, 3))
      ..startDrag(at(p, 1))
      ..dragOver(at(p, 4))
      ..endDrag();
    expect(await read(await p.build()), ['Folha 2', 'Folha 4', 'Folha 1', 'Folha 3']);
  });

  test('girar, duplicar e apagar; a cópia duplicada gira separada', () async {
    final p = await open();
    p
      ..toggle(at(p, 2))
      ..duplicateSelected()
      ..rotateSelected();
    expect(await read(await p.build()), ['Folha 1', 'Folha 2 clockwise90', 'Folha 2', 'Folha 3', 'Folha 4']);
    expect(p.removeSelected(), isTrue);
    expect(await read(await p.build()), ['Folha 1', 'Folha 2', 'Folha 3', 'Folha 4']);
    p.toggleAll();
    expect(p.removeSelected(), isFalse);
    expect(p.sheets, hasLength(4));
  });

  test('página apagada não continua escondida no arquivo; marcador e título ficam', () async {
    final p = await open();
    p
      ..toggle(at(p, 2))
      ..removeSelected();
    final out = await p.build();
    final raw = everything(out);
    expect(everything(file.readAsBytesSync()), contains('Folha 2'));
    expect(raw, isNot(contains('Folha 2')));
    expect(raw, contains('Folha 3'));
    expect(raw, contains('Contrato'));
    final doc = await PdfDocument.openData(out, sourceName: 'marcador');
    addTearDown(doc.dispose);
    expect((await doc.loadOutline()).single.title, 'Capitulo');
    expect((await doc.loadOutline()).single.dest?.pageNumber, 3);
  });

  test('apagar a página para onde um marcador aponta também tira o conteúdo dela', () async {
    final p = await open();
    p
      ..toggle(at(p, 4))
      ..removeSelected();
    final raw = everything(await p.build());
    expect(raw, contains('Folha 3'));
    expect(raw, isNot(contains('Folha 4')));
  });

  test('arquivo trocado por outro app enquanto se organizava não é misturado', () async {
    final p = await open();
    if (Platform.isWindows) file.writeAsBytesSync(samplePdf(2));
    if (!Platform.isWindows) file.renameSync('${file.path}.old');
    if (!Platform.isWindows) file.writeAsBytesSync(samplePdf(2));
    await expectLater(p.build(), throwsA(isA<FileSystemException>()));
  });

  test('inserir de outro PDF, foto e em branco, depois da selecionada ou no fim', () async {
    final p = await open();
    final other = await PdfDocument.openData(samplePdf(3, word: 'Anexo'), sourceName: 'anexo');
    p
      ..toggle(at(p, 1))
      ..insertFrom(other, [0, 2]);
    expect(p.selectedCount, 0);
    await p.insertImages([(Uint8List.fromList(img.encodeJpg(img.Image(width: 40, height: 20))), 40, 20)]);
    await p.insertBlank();
    expect(await read(await p.build()), [
      'Folha 1', 'Anexo 1', 'Anexo 3', 'Folha 2', 'Folha 3', 'Folha 4', '', '', //
    ]);
    expect(at(p, 8).width, closeTo(at(p, 7).width, .1));
    expect(at(p, 8).height, closeTo(at(p, 7).height, .1));
  });

  test('extrair só as selecionadas; salvar por cima do próprio arquivo funciona', () async {
    final p = await open();
    p
      ..toggle(at(p, 4))
      ..toggle(at(p, 2))
      ..rotateSelected();
    expect(await read(await p.buildSelected()), ['Folha 2 clockwise90', 'Folha 4 clockwise90']);
    file.writeAsBytesSync(await p.build());
    expect(await read(file.readAsBytesSync()), ['Folha 1', 'Folha 2 clockwise90', 'Folha 3', 'Folha 4 clockwise90']);
  });

  test('avisa quando o PDF tem assinatura digital', () async {
    expect((await open()).signed, isFalse);
    file.writeAsBytesSync(
      samplePdf(
        2,
        extra:
            '/AcroForm<</SigFlags 3/Fields[<</FT/Sig/T(S)/Type/Annot/Subtype/Widget/Rect[0 0 0 0]'
            '/V<</Type/Sig/Filter/Adobe.PPKLite/SubFilter/adbe.pkcs7.detached/Contents<00>/ByteRange[0 1 2 3]>>>>]>>',
      ),
    );
    expect((await open()).signed, isTrue);
  });
}
