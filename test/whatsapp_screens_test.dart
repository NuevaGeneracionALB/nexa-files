import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:image/image.dart' as img;
import 'package:material_ui/material_ui.dart';
import 'package:nexa_files/core/fs.dart';
import 'package:nexa_files/core/storage_index.dart';
import 'package:nexa_files/l10n/l10n.dart';
import 'package:nexa_files/ui/whatsapp/status_page.dart';
import 'package:nexa_files/ui/whatsapp/whatsapp_clean_page.dart';

void main() {
  late Directory dir;
  String p(String rel) => joinPath(dir.path, rel.replaceAll('/', Platform.pathSeparator));
  const wa = 'Android/media/com.whatsapp/WhatsApp/Media';

  void put(String rel, List<int> bytes, {int daysAgo = 1}) {
    final f = File(p(rel))..createSync(recursive: true);
    f.writeAsBytesSync(bytes);
    f.setLastModifiedSync(DateTime.now().subtract(Duration(days: daysAgo)));
  }

  setUp(() {
    dir = Directory.systemTemp.createTempSync('nexa_wa_tela');
    TestWidgetsFlutterBinding.ensureInitialized().defaultBinaryMessenger.setMockMethodCallHandler(
      const MethodChannel('plugins.flutter.io/path_provider'),
      (_) async => dir.path,
    );
  });
  tearDown(() {
    try {
      dir.deleteSync(recursive: true);
    } on FileSystemException {
      // no Windows a imagem solta o arquivo um instante depois
    }
  });

  Future<void> until(WidgetTester t, bool Function() ok) async {
    for (var i = 0; i < 200 && !ok(); i++) {
      await t.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 40)));
      await t.pump(const Duration(milliseconds: 40));
    }
    expect(ok(), isTrue);
  }

  Future<void> show(WidgetTester t, Widget page, {double text = 1, double width = 393}) async {
    t.view
      ..physicalSize = Size(width, 851)
      ..devicePixelRatio = 1;
    addTearDown(t.view.reset);
    await t.pumpWidget(
      MaterialApp(
        locale: const Locale('pt'),
        localizationsDelegates: AppLocalizations.localizationsDelegates,
        supportedLocales: AppLocalizations.supportedLocales,
        builder: (context, child) => MediaQuery(
          data: MediaQuery.of(context).copyWith(textScaler: TextScaler.linear(text)),
          child: child!,
        ),
        home: page,
      ),
    );
  }

  Future<void> leave(WidgetTester t) async {
    await t.pumpWidget(const SizedBox());
    await t.pump(const Duration(seconds: 2));
    await t.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 100)));
  }

  testWidgets('status: filtra, marca segurando, abre o visor e avisa quando não há nenhum', (t) async {
    final photo = img.encodeJpg(img.Image(width: 20, height: 30));
    for (var i = 0; i < 4; i++) {
      put('$wa/.Statuses/f$i.jpg', photo, daysAgo: i);
    }
    put('$wa/.Statuses/v.mp4', [1, 2, 3], daysAgo: 9);
    await show(t, StatusPage(roots: [dir.path]));
    await until(t, () => find.textContaining('5 status').evaluate().isNotEmpty);
    expect(find.text('Business'), findsNothing);

    await t.tap(find.text('Vídeos'));
    await t.pump();
    expect(find.textContaining('1 status'), findsOneWidget);
    await t.tap(find.text('Todos'));
    await t.pump();

    final tiles = find.bySemanticsLabel(RegExp('^Foto,'));
    await t.longPress(tiles.first);
    await t.pumpAndSettle(
      const Duration(milliseconds: 50),
      EnginePhase.sendSemanticsUpdate,
      const Duration(seconds: 3),
    );
    expect(find.text('1 marcado'), findsOneWidget);
    await t.tap(tiles.at(1));
    await t.pump();
    expect(find.text('Salvar 2'), findsOneWidget);
    await t.tap(find.byTooltip('Cancelar'));
    await t.pump();
    expect(find.text('Status'), findsOneWidget);

    await t.tap(tiles.first);
    await until(t, () => find.text('1/5').evaluate().isNotEmpty);
    expect(find.text('Salvar'), findsOneWidget);
    await leave(t);

    await show(t, StatusPage(key: UniqueKey(), roots: [p('vazio')]));
    await until(t, () => find.text('Nenhum status por aqui').evaluate().isNotEmpty);
    await leave(t);
  });

  testWidgets('faxina: tipos do maior ao menor e os atalhos, também em tela estreita com letra grande', (t) async {
    put('$wa/WhatsApp Video/v.mp4', List.filled(300000, 1));
    put('$wa/WhatsApp Images/a.jpg', List.filled(dupeMinBytes, 1));
    put('$wa/WhatsApp Images/Sent/b.jpg', List.filled(dupeMinBytes, 1), daysAgo: 500);
    // As duas no mesmo teste: o índice é um só por processo.
    for (final (width, text) in [(393.0, 1.0), (320.0, 2.0)]) {
      await show(
        t,
        WhatsAppCleanPage(key: UniqueKey(), root: dir.path),
        text: text,
        width: width,
      );
      await until(t, () => find.text('Vídeos').evaluate().isNotEmpty);
      expect(t.getTopLeft(find.text('Vídeos')).dy, lessThan(t.getTopLeft(find.text('Fotos')).dy));
      expect(find.textContaining('1 enviado por você', skipOffstage: false), findsOneWidget);
      expect(find.text('Repetidos', skipOffstage: false), findsOneWidget);
      await t.scrollUntilVisible(find.text('Com mais de 1 ano'), 100);
      expect(t.takeException(), isNull);
    }
    await leave(t);
  });
}
