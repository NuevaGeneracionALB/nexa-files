import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:nexa_files/core/app_state.dart';
import 'package:nexa_files/core/fs.dart';
import 'package:nexa_files/core/photo_location.dart';
import 'package:nexa_files/l10n/l10n.dart';
import 'package:nexa_files/ui/browser/details_sheet.dart';
import 'package:nexa_files/ui/photo_location_ui.dart';

import 'photo_location_test.dart' show located;

void main() {
  late Directory dir;
  late File praia, casa;
  List<String>? sent;
  var answered = false;

  setUp(() {
    dir = Directory.systemTemp.createTempSync('nexa_local_tela');
    TestWidgetsFlutterBinding.ensureInitialized().defaultBinaryMessenger.setMockMethodCallHandler(
      const MethodChannel('plugins.flutter.io/path_provider'),
      (_) async => dir.path,
    );
    praia = File('${dir.path}/praia.jpg')..writeAsBytesSync(located());
    casa = File('${dir.path}/casa.jpg')..writeAsBytesSync(located(gps: false));
    AppState.instance.settings = const Settings();
    sent = null;
    answered = false;
  });
  tearDown(() {
    AppState.instance.settings = const Settings();
    dir.deleteSync(recursive: true);
  });

  Future<void> until(WidgetTester t, bool Function() ok) async {
    for (var i = 0; i < 200 && !ok(); i++) {
      await t.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 20)));
      await t.pump(const Duration(milliseconds: 20));
    }
    expect(ok(), isTrue);
  }

  Future<void> show(WidgetTester t, Future<void> Function(BuildContext) go) async {
    t.view
      ..physicalSize = const Size(393, 851)
      ..devicePixelRatio = 1;
    addTearDown(t.view.reset);
    await t.pumpWidget(
      MaterialApp(
        locale: const Locale('pt'),
        localizationsDelegates: AppLocalizations.localizationsDelegates,
        supportedLocales: AppLocalizations.supportedLocales,
        home: Scaffold(
          body: Builder(
            builder: (context) => TextButton(onPressed: () => go(context), child: const Text('ir')),
          ),
        ),
      ),
    );
    await t.tap(find.text('ir'));
    await t.pump();
  }

  Future<void> send(WidgetTester t) => show(t, (c) async {
    sent = await withoutLocation(c, [praia.path, casa.path]);
    answered = true;
  });

  bool clean(String path) => !hasLocation(File(path).readAsBytesSync());

  testWidgets('pergunta; "sem localização" troca só a foto que tem lugar', (t) async {
    await send(t);
    await until(t, () => find.text('Esta foto mostra onde foi tirada').evaluate().isNotEmpty);
    await t.pump(const Duration(milliseconds: 400));
    await t.tap(find.text('Enviar sem localização'));
    await until(t, () => answered);
    expect(sent![0], isNot(praia.path));
    expect(clean(sent![0]), isTrue);
    expect(sent![1], casa.path);
    expect(clean(praia.path), isFalse, reason: 'a original não muda');
    expect(AppState.instance.settings.photoLocation, PhotoLocation.ask);
  });

  testWidgets('"como está" com "não perguntar de novo" fica guardado', (t) async {
    await send(t);
    await until(t, () => find.text('Enviar como está').evaluate().isNotEmpty);
    await t.pump(const Duration(milliseconds: 400));
    await t.tap(find.text('Não perguntar de novo'));
    await t.pump();
    await t.tap(find.text('Enviar como está'));
    await until(t, () => answered);
    expect(sent, [praia.path, casa.path]);
    expect(AppState.instance.settings.photoLocation, PhotoLocation.keep);
  });

  testWidgets('fechar o aviso não envia nada', (t) async {
    await send(t);
    await until(t, () => find.text('Enviar como está').evaluate().isNotEmpty);
    await t.pump(const Duration(milliseconds: 400));
    await t.tapAt(const Offset(200, 40));
    await until(t, () => answered);
    expect(sent, isNull);
  });

  testWidgets('"sempre tirar" não pergunta', (t) async {
    AppState.instance.settings = const Settings(photoLocation: PhotoLocation.remove);
    await send(t);
    await until(t, () => answered);
    expect(clean(sent![0]), isTrue);
  });

  test('a escolha vai e volta no backup das configurações', () {
    const s = Settings(photoLocation: PhotoLocation.remove);
    expect(Settings.fromJson(s.toJson()).photoLocation, PhotoLocation.remove);
    expect(Settings.fromJson(const {}).photoLocation, PhotoLocation.ask);
  });

  testWidgets('propriedades: remover pede confirmação e a foto perde o lugar', (t) async {
    final e = FsEntry(path: praia.path, isDir: false, size: praia.lengthSync(), modified: praia.lastModifiedSync());
    await show(t, (c) => showDetails(c, e));
    await until(t, () => find.text('Remover a localização').evaluate().isNotEmpty);
    await t.pump(const Duration(milliseconds: 400));
    await t.ensureVisible(find.text('Remover a localização'));
    await t.tap(find.text('Remover a localização'));
    await t.pump(const Duration(milliseconds: 400));
    expect(clean(praia.path), isFalse);
    await t.tap(find.text('Remover'));
    await until(t, () => find.text('Dados removidos.').evaluate().isNotEmpty);
    expect(clean(praia.path), isTrue);
    await until(t, () => find.text('Remover a localização').evaluate().isEmpty);
    expect(find.text('Remover todos os dados'), findsOneWidget);
    await t.pump(const Duration(seconds: 30)); // o índice espera um pouco antes de se atualizar
  });
}
