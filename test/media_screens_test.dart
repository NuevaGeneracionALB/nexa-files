import 'dart:async';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:nexa_files/core/song_tags.dart';
import 'package:nexa_files/l10n/l10n.dart';
import 'package:nexa_files/ui/media/media_menu.dart';
import 'package:nexa_files/ui/media/media_parts.dart';
import 'package:nexa_files/ui/media/ringtone_page.dart';
import 'package:nexa_files/ui/media/shrink_video_page.dart';
import 'package:nexa_files/ui/media/song_tags_page.dart';
import 'package:nexa_files/ui/media/sound_page.dart';
import 'package:nexa_files/ui/media/split_video_page.dart';
import 'package:nexa_files/ui/media/turn_video_page.dart';

const channel = MethodChannel('nexa/media');

Widget app(Widget page, {double text = 1}) => MaterialApp(
  locale: const Locale('pt'),
  localizationsDelegates: AppLocalizations.localizationsDelegates,
  supportedLocales: AppLocalizations.supportedLocales,
  builder: (context, child) => MediaQuery(
    data: MediaQuery.of(context).copyWith(textScaler: TextScaler.linear(text)),
    child: child!,
  ),
  home: page,
);

void main() {
  late Directory dir;
  late String video, song;
  final calls = <MethodCall>[];
  var sound = true, seconds = 272;

  setUp(() {
    dir = Directory.systemTemp.createTempSync('nexa-telas');
    video = File('${dir.path}/Aniversário.mp4').path;
    File(video).openSync(mode: FileMode.write)
      ..truncateSync(412 << 20) // arquivo vazio com esse tamanho
      ..closeSync();
    song = File('test/fixtures/midia/v3.mp3').copySync('${dir.path}/a.mp3').path;
    calls.clear();
    sound = true;
    seconds = 272;
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockMethodCallHandler(channel, (call) async {
      calls.add(call);
      return switch (call.method) {
        'info' => {
          'us': seconds * 1000000,
          'width': 1920,
          'height': 1080,
          'turn': 0,
          'audio': sound ? 'audio/mp4a-latm' : null,
          'audioRate': 128000,
        },
        'wave' => [for (var i = 0; i < 240; i++) (i % 10) / 10],
        'splitPoints' => [
          for (var t = 0; t < seconds * 1000000; t += ((call.arguments as Map)['every'] as num).toInt()) t,
        ],
        _ => null,
      };
    });
  });
  tearDown(() {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockMethodCallHandler(channel, null);
    dir.deleteSync(recursive: true);
  });

  /// As telas leem o disco de verdade: deixa isso acontecer entre os quadros.
  Future<void> settle(WidgetTester t) async {
    for (var i = 0; i < 6; i++) {
      await t.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 20)));
      await t.pump(const Duration(milliseconds: 100));
    }
  }

  void phone(WidgetTester t, [Size size = const Size(393, 851)]) {
    t.view
      ..physicalSize = size
      ..devicePixelRatio = 1;
    addTearDown(t.view.reset);
  }

  Future<void> close(WidgetTester t) async {
    await t.pumpWidget(const SizedBox());
    await settle(t);
  }

  testWidgets('nenhuma tela transborda no celular pequeno com letra grande', (t) async {
    phone(t, const Size(320, 600));
    for (final page in [
      ShrinkVideoPage(path: video),
      SplitVideoPage(path: video),
      TurnVideoPage(path: video),
      SoundPage(path: video),
      RingtonePage(path: video),
      SongTagsPage(path: song),
    ]) {
      await t.pumpWidget(app(page, text: 1.8));
      await settle(t);
      expect(t.takeException(), isNull, reason: '$page');
      await close(t);
    }
  });

  testWidgets('reduzir: estima antes, muda com a qualidade e não oferece limite que já cabe', (t) async {
    phone(t);
    await t.pumpWidget(app(ShrinkVideoPage(path: video)));
    await settle(t);
    expect(find.textContaining('≈ '), findsOneWidget);
    expect(find.textContaining('720p'), findsOneWidget);
    await t.tap(find.text('Baixa'));
    await t.pump();
    expect(find.textContaining('480p'), findsOneWidget);
    await t.scrollUntilVisible(find.text('25 MB'), 100, scrollable: find.byType(Scrollable).first);
    await t.tap(find.text('25 MB'));
    await t.pump();
    expect(find.text('A melhor qualidade que couber no limite.'), findsOneWidget);
    await close(t);
  });

  testWidgets('dividir: junta e separa a última parte curta', (t) async {
    phone(t);
    await t.pumpWidget(app(SplitVideoPage(path: video)));
    await settle(t);
    expect(find.text('4 partes'), findsOneWidget);
    expect(find.text('A última parte tem só 2 s.'), findsOneWidget);
    await t.tap(find.text('Juntar com a anterior'));
    await t.pump();
    expect(find.text('3 partes'), findsOneWidget);
    await t.tap(find.text('Separar a última de novo'));
    await t.pump();
    expect(find.text('4 partes'), findsOneWidget);
    await t.tap(find.text('60 s'));
    await settle(t);
    expect(find.text('5 partes'), findsOneWidget);
    await close(t);
  });

  testWidgets('dividir: vídeo curto demais avisa', (t) async {
    seconds = 4;
    phone(t);
    await t.pumpWidget(app(SplitVideoPage(path: video)));
    await settle(t);
    expect(find.text('Este vídeo é curto demais para dividir.'), findsOneWidget);
    await close(t);
  });

  testWidgets('vídeo sem som avisa em vez de falhar', (t) async {
    sound = false;
    phone(t);
    await t.pumpWidget(app(SoundPage(path: video)));
    await settle(t);
    expect(find.text('Este arquivo não tem som.'), findsOneWidget);
    await close(t);
  });

  testWidgets('toque: 30 segundos, e notificação sugere um trecho curto', (t) async {
    phone(t);
    await t.pumpWidget(app(RingtonePage(path: song)));
    await settle(t);
    expect(find.text('30 segundos'), findsOneWidget);
    await t.tap(find.text('Notificação'));
    await t.pump();
    expect(find.text('5 segundos'), findsOneWidget);
    await close(t);
  });

  testWidgets('pontas: arrastar uma, arrastar o meio e nunca menos de um segundo', (t) async {
    var from = const Duration(seconds: 20), to = const Duration(seconds: 50);
    await t.pumpWidget(
      app(
        Scaffold(
          body: StatefulBuilder(
            builder: (_, set) => SoundTrim(
              bars: const [.5, 1],
              total: const Duration(seconds: 100),
              from: from,
              to: to,
              onChanged: (a, b) => set(() => (from, to) = (a, b)),
            ),
          ),
        ),
      ),
    );
    final box = t.getRect(find.byType(CustomPaint).last);
    double x(double s) => box.left + 6 + (box.width - 12) * s / 100;
    final wave = t.getRect(find.byType(SoundTrim));
    Future<void> drag(double a, double b) async {
      await t.dragFrom(Offset(x(a), wave.top + 60), Offset(x(b) - x(a), 0));
      await t.pump();
    }

    await drag(50, 70);
    expect(to.inSeconds, closeTo(70, 3));
    expect(from.inSeconds, 20);
    final length = to - from;
    await drag(45, 60);
    expect(from.inSeconds, closeTo(35, 3));
    expect((to - from - length).inMilliseconds.abs(), lessThan(5));
    await drag(from.inMilliseconds / 1000, 99);
    expect((to - from).inMilliseconds, 1000);
    // Com precisão, pelo tempo.
    await t.tap(find.byTooltip('Começa em'));
    await t.pumpAndSettle();
    await t.tap(find.text('−1 s'));
    await t.tap(find.text('OK'));
    await t.pumpAndSettle();
    expect((to - from).inMilliseconds, 2000);
  });

  testWidgets('girar: só salva quando mudou', (t) async {
    phone(t);
    await t.pumpWidget(app(TurnVideoPage(path: video)));
    await settle(t);
    FilledButton save() => t.widget(find.ancestor(of: find.text('Salvar'), matching: find.bySubtype<FilledButton>()));
    expect(save().onPressed, isNull);
    await t.tap(find.text('Direita'));
    await t.pump();
    expect(save().onPressed, isNotNull);
    await t.tap(find.text('Esquerda'));
    await t.pump();
    expect(save().onPressed, isNull);
    await close(t);
  });

  testWidgets('editar música: aplica na pasta sem apagar nome nem faixa das outras', (t) async {
    final other = File('test/fixtures/midia/frente.m4a').copySync('${dir.path}/b.m4a').path;
    phone(t);
    await t.pumpWidget(app(SongTagsPage(path: song)));
    await settle(t);
    expect(find.text('Noite de verão'), findsOneWidget);
    await t.enterText(find.byType(TextField).at(0), 'Outro nome');
    await t.enterText(find.byType(TextField).at(1), 'Outra banda');
    await t.scrollUntilVisible(find.byType(CheckboxListTile), 100, scrollable: find.byType(Scrollable).first);
    expect(find.text('Aplicar artista, álbum e capa às 2 músicas da pasta'), findsOneWidget);
    await t.tap(find.byType(CheckboxListTile));
    await t.pump();
    await t.tap(find.text('Salvar'));
    await t.pumpAndSettle();
    await t.tap(find.text('Mudar'));
    await t.pump();
    for (var i = 0; i < 10; i++) {
      await settle(t);
    }
    final (a, b) = (await t.runAsync(() async => (await readSongTags(song), await readSongTags(other))))!;
    expect((a.title, a.artist), ('Outro nome', 'Outra banda'));
    expect((b.title, b.artist, b.track), ('Noite de verão', 'Outra banda', '4'));
    await close(t);
    await t.pump(const Duration(seconds: 5));
  });

  test('menu: no PC, só o que funciona nele', () {
    final l = lookupAppLocalizations(const Locale('pt'));
    List<String> ids(String p) => [for (final a in mediaActions(l, p)) a.id];
    if (Platform.isAndroid) return;
    expect(ids('a.mp4'), ['turn']);
    expect(ids('a.mkv'), isEmpty);
    expect(ids('a.mp3'), ['tags']);
    expect(ids('a.wav'), isEmpty);
    expect(ids('a.pdf'), isEmpty);
  });
}
