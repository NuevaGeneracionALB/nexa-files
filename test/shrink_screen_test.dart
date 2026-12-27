import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:image/image.dart' as img;
import 'package:material_ui/material_ui.dart';
import 'package:nexa_files/l10n/l10n.dart';
import 'package:nexa_files/ui/shrink/shrink_parts.dart';
import 'package:nexa_files/ui/shrink/shrink_pdf_page.dart';
import 'package:nexa_files/ui/shrink/shrink_photos_page.dart';

import 'pdf_sign_test.dart' show lockedPdf;
import 'shrink_test.dart' show jpg, pdfWith, photo, rgbDict;

void main() {
  late Directory dir;

  setUp(() {
    dir = Directory.systemTemp.createTempSync('nexa_reduzir_tela');
    TestWidgetsFlutterBinding.ensureInitialized().defaultBinaryMessenger.setMockMethodCallHandler(
      const MethodChannel('plugins.flutter.io/path_provider'),
      (_) async => dir.path,
    );
  });
  tearDown(() {
    try {
      dir.deleteSync(recursive: true);
    } on FileSystemException {
      // no Windows a prévia solta o arquivo um instante depois
    }
  });

  Future<void> until(WidgetTester t, bool Function() ok) async {
    for (var i = 0; i < 300 && !ok(); i++) {
      await t.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 40)));
      await t.pump(const Duration(milliseconds: 40));
    }
    expect(ok(), isTrue);
  }

  Future<void> show(WidgetTester t, Widget page, {Size size = const Size(393, 851)}) async {
    t.view
      ..physicalSize = size
      ..devicePixelRatio = 1;
    addTearDown(t.view.reset);
    await t.pumpWidget(
      MaterialApp(
        locale: const Locale('pt'),
        localizationsDelegates: AppLocalizations.localizationsDelegates,
        supportedLocales: AppLocalizations.supportedLocales,
        home: page,
      ),
    );
  }

  Future<void> leave(WidgetTester t) async {
    await t.pumpWidget(const SizedBox());
    await t.pump(const Duration(seconds: 2));
    await t.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 100)));
  }

  bool ready(WidgetTester t) =>
      find.byType(ShrinkSizes).evaluate().isNotEmpty && t.widget<ShrinkSizes>(find.byType(ShrinkSizes)).after != null;
  int after(WidgetTester t) => t.widget<ShrinkSizes>(find.byType(ShrinkSizes)).after!;
  VoidCallback? save(WidgetTester t) => t.widget<ShrinkButtons>(find.byType(ShrinkButtons)).onSave;

  testWidgets('PDF: mostra o tamanho, muda de nível, limite e avisa quando não chega', (t) async {
    final file = File('${dir.path}/a.pdf')
      ..writeAsBytesSync(pdfWith([for (var i = 0; i < 2; i++) (rgbDict(1200, 1700), jpg(photo(1200, 1700)))]));
    await show(t, ShrinkPdfPage(path: file.path));
    await until(t, () => ready(t));
    final medium = after(t);
    expect(find.textContaining('% menor'), findsOneWidget);
    expect(save(t), isNotNull);
    expect(find.text('Antes'), findsOneWidget);
    await t.tap(find.text('Forte'));
    await t.pump();
    expect(save(t), isNull, reason: 'calculando');
    await until(t, () => ready(t));
    expect(after(t), lessThan(medium));
    await t.ensureVisible(find.byTooltip('Outro tamanho'));
    await t.tap(find.byTooltip('Outro tamanho'));
    await t.pump(const Duration(milliseconds: 500));
    await t.enterText(find.byType(TextField), '0,001');
    await t.testTextInput.receiveAction(TextInputAction.done);
    await t.pump(const Duration(milliseconds: 500));
    await until(t, () => ready(t));
    expect(find.textContaining('Este é o menor possível'), findsOneWidget);
    await leave(t);
  });

  testWidgets('PDF com senha explica por que não reduz', (t) async {
    final file = File('${dir.path}/s.pdf')..writeAsBytesSync(lockedPdf('segredo'));
    await show(t, ShrinkPdfPage(path: file.path));
    await until(t, () => find.text('PDF com senha').evaluate().isNotEmpty);
    await leave(t);
  });

  testWidgets('fotos: soma tudo, marca a que já é pequena e salva cópias ao lado', (t) async {
    Uint8List small() => img.encodeJpg(photo(300, 200), quality: 30);
    final a = File('${dir.path}/praia.jpg')..writeAsBytesSync(jpg(photo(2600, 1800)));
    final b = File('${dir.path}/icone.jpg')..writeAsBytesSync(small());
    final when = DateTime(2025, 3, 4, 5, 6);
    a.setLastModifiedSync(when);
    await show(t, ShrinkPhotosPage(paths: [a.path, b.path]));
    await until(t, () => ready(t));
    expect(find.text('Já pequena'), findsOneWidget);
    expect(after(t), lessThan(a.lengthSync()));
    await t.runAsync(() async => save(t)!());
    final copy = File('${dir.path}/praia (reduzido).jpg');
    await until(t, copy.existsSync);
    await t.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 300)));
    expect(copy.lengthSync(), lessThan(a.lengthSync()));
    expect(copy.lastModifiedSync(), when);
    expect(File('${dir.path}/icone (reduzido).jpg').existsSync(), isFalse);
    expect(a.existsSync() && b.existsSync(), isTrue);
    await leave(t);
  });

  for (final (name, size) in [('celular estreito', const Size(320, 600)), ('PC', const Size(1400, 800))]) {
    testWidgets('cabe em $name, com letra grande', (t) async {
      t.platformDispatcher.textScaleFactorTestValue = 1.5;
      addTearDown(t.platformDispatcher.clearTextScaleFactorTestValue);
      final a = File('${dir.path}/a.jpg')..writeAsBytesSync(jpg(photo(900, 700)));
      await show(t, ShrinkPhotosPage(paths: [a.path, a.path]), size: size);
      await until(t, () => ready(t));
      expect(t.takeException(), isNull);
      await leave(t);
    });
  }
}
