import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:nexa_files/core/pdf_pages.dart';
import 'package:nexa_files/l10n/l10n.dart';
import 'package:nexa_files/ui/pdf/pdf_pages_page.dart';
import 'package:nexa_files/ui/pdf/pdf_save_sheet.dart';

import 'pdf_pages_test.dart' show samplePdf;

void main() {
  late Directory dir;

  setUp(() {
    dir = Directory.systemTemp.createTempSync('nexa_paginas_tela');
    TestWidgetsFlutterBinding.ensureInitialized().defaultBinaryMessenger.setMockMethodCallHandler(
      const MethodChannel('plugins.flutter.io/path_provider'),
      (_) async => dir.path,
    );
  });
  tearDown(() => dir.deleteSync(recursive: true));

  Future<PdfPages> show(WidgetTester t, {int pages = 5, Size size = const Size(393, 851)}) async {
    t.view
      ..physicalSize = size
      ..devicePixelRatio = 1;
    addTearDown(t.view.reset);
    final file = File('${dir.path}/contrato.pdf')..writeAsBytesSync(samplePdf(pages));
    final opened = (await t.runAsync(() => PdfPages.open(file.path)))!;
    await t.pumpWidget(
      MaterialApp(
        locale: const Locale('pt'),
        localizationsDelegates: AppLocalizations.localizationsDelegates,
        supportedLocales: AppLocalizations.supportedLocales,
        home: Builder(
          builder: (context) => TextButton(
            onPressed: () =>
                Navigator.push(context, MaterialPageRoute<void>(builder: (_) => PdfPagesPage(pages: opened))),
            child: const Text('abrir'),
          ),
        ),
      ),
    );
    await t.tap(find.text('abrir'));
    await t.pump();
    await t.pump(const Duration(seconds: 1));
    return opened;
  }

  List<int> order(PdfPages p) => [for (final s in p.sheets) s.page.pageNumber];
  Finder tile(PdfPages p, int n) => find.byKey(ValueKey(p.sheets[n - 1].id));

  testWidgets('arrastar a página 5 para o lugar da 2; Salvar só liga quando algo mudou', (t) async {
    final p = await show(t);
    FilledButton save() => t.widget(find.ancestor(of: find.text('Salvar'), matching: find.bySubtype<FilledButton>()));
    expect(save().onPressed, isNull);
    final g = await t.startGesture(t.getCenter(tile(p, 5)));
    await t.pump(const Duration(milliseconds: 400));
    await g.moveBy(const Offset(0, -30));
    await t.pump();
    await g.moveTo(t.getCenter(tile(p, 2)));
    await t.pump();
    await t.pump();
    await g.up();
    await t.pump();
    expect(order(p), [1, 5, 2, 3, 4]);
    expect(save().onPressed, isNotNull);
    await t.tap(find.byTooltip('Desfazer'));
    await t.pump();
    expect(order(p), [1, 2, 3, 4, 5]);
  });

  testWidgets('selecionar, girar, duplicar e apagar; não deixa apagar todas', (t) async {
    final p = await show(t, pages: 3);
    await t.tap(tile(p, 2));
    await t.pump();
    expect(find.text('1 selecionada'), findsOneWidget);
    await t.tap(find.text('Girar'));
    await t.tap(find.text('Duplicar'));
    await t.pump();
    expect(order(p), [1, 2, 2, 3]);
    expect(p.sheets[2].turns, 1);
    await t.tap(find.text('Todas'));
    await t.pump();
    await t.tap(find.text('Apagar'));
    await t.pump();
    expect(p.sheets, hasLength(4));
    expect(find.text('O PDF precisa de pelo menos uma página.'), findsOneWidget);
  });

  testWidgets('arrastar até a borda rola a lista e a página chega ao fim', (t) async {
    final p = await show(t, pages: 40);
    final first = p.sheets.first;
    final g = await t.startGesture(t.getCenter(tile(p, 1)));
    await t.pump(const Duration(milliseconds: 400));
    await g.moveTo(const Offset(80, 300));
    await t.pump();
    final bottom = t.getRect(find.byType(GridView)).bottom;
    await g.moveTo(Offset(80, bottom - 5));
    for (var i = 0; i < 200; i++) {
      await t.pump(const Duration(milliseconds: 16));
    }
    await g.moveTo(t.getCenter(tile(p, 40)));
    await t.pump();
    await g.up();
    await t.pump();
    expect(p.sheets.last.id, first.id);
    expect(p.isDragged(first), isFalse);
  });

  testWidgets('voltar com mudanças pergunta; o + oferece de onde vêm as páginas', (t) async {
    final p = await show(t, pages: 3);
    await t.tap(find.byTooltip('Inserir páginas'));
    await t.pumpAndSettle(
      const Duration(milliseconds: 100),
      EnginePhase.sendSemanticsUpdate,
      const Duration(seconds: 5),
    );
    expect(find.text('De outro PDF'), findsOneWidget);
    expect(find.text('Fotos'), findsOneWidget);
    await t.runAsync(() async {
      await t.tap(find.text('Página em branco'));
      await t.pump();
      for (var i = 0; i < 50 && p.sheets.length == 3; i++) {
        await Future<void>.delayed(const Duration(milliseconds: 20));
        await t.pump();
      }
    });
    expect(p.sheets, hasLength(4));
    await t.pump(const Duration(seconds: 1));
    await t.binding.handlePopRoute();
    await t.pump();
    await t.pump(const Duration(milliseconds: 500));
    expect(find.text('Sair sem salvar?'), findsOneWidget);
  });

  testWidgets('salvar oferece novo PDF ou trocar o original', (t) async {
    final p = await show(t, pages: 3);
    p
      ..toggle(p.sheets.first)
      ..rotateSelected()
      ..clearSelection();
    await t.pump();
    await t.tap(find.text('Salvar'));
    await t.pump();
    await t.pump(const Duration(milliseconds: 500));
    expect(find.byType(ChoiceCard), findsNWidgets(2));
    expect(find.text('contrato (organizado)'), findsOneWidget);
    await t.tap(find.text('No lugar do original'));
    await t.pump();
    expect(t.widget<TextField>(find.byType(TextField)).enabled, isFalse);
  });

  for (final (name, size) in [('celular estreito', const Size(320, 640)), ('PC', const Size(1400, 800))]) {
    testWidgets('cabe em $name, com letra grande', (t) async {
      t.platformDispatcher.textScaleFactorTestValue = 1.5;
      addTearDown(t.platformDispatcher.clearTextScaleFactorTestValue);
      final p = await show(t, size: size);
      await t.tap(tile(p, 1));
      await t.pump();
      expect(t.takeException(), isNull);
    });
  }
}
