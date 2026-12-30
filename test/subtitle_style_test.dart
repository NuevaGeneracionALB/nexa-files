import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:nexa_files/core/app_state.dart';
import 'package:nexa_files/l10n/app_localizations.dart';
import 'package:nexa_files/ui/viewers/player_menu.dart';

void main() {
  test('estilo da legenda: negrito, contorno, fonte e posição sobrevivem ao salvar e recarregar', () {
    const s = Settings(subtitleBold: true, subtitleOutline: true, subtitleFont: 2, subtitleVertical: .5);
    final back = Settings.fromJson(jsonDecode(jsonEncode(s.toJson())) as Map<String, dynamic>);
    expect(back.subtitleBold, isTrue);
    expect(back.subtitleOutline, isTrue);
    expect(back.subtitleFont, 2);
    expect(back.subtitleVertical, .5);
    // Configuração de versão antiga (sem os campos novos) e fonte inválida caem no padrão.
    final old = Settings.fromJson(const {'subtitleScale': 1.6});
    expect((old.subtitleBold, old.subtitleOutline, old.subtitleFont, old.subtitleVertical), (false, false, 0, 0.0));
    expect(Settings.fromJson(const {'subtitleFont': 9}).subtitleFont, 2);
  });

  test('subtitleTextStyle aplica negrito, fonte e contorno', () {
    final plain = subtitleTextStyle(const Settings(), 18);
    expect(plain.fontWeight, isNull);
    expect(plain.fontFamily, isNull);
    final styled = subtitleTextStyle(const Settings(subtitleBold: true, subtitleOutline: true, subtitleFont: 2), 18);
    expect(styled.fontWeight, FontWeight.w700);
    expect(styled.fontFamily, 'monospace');
    expect(styled.shadows, hasLength(8)); // contorno em todas as direções
  });

  testWidgets('painel de estilo em paisagem com fonte grande rola até as cores e opções', (tester) async {
    tester.view.physicalSize = const Size(800, 360); // celular deitado, vídeo em paisagem
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    AppState.instance.updateSettings(const Settings(subtitleScale: 2.2));
    await tester.pumpWidget(
      MaterialApp(
        locale: const Locale('pt'),
        localizationsDelegates: AppLocalizations.localizationsDelegates,
        supportedLocales: AppLocalizations.supportedLocales,
        home: Builder(
          builder: (ctx) => Scaffold(
            body: Center(
              child: FilledButton(onPressed: () => showSubtitleStyleSheet(ctx), child: const Text('abrir')),
            ),
          ),
        ),
      ),
    );
    await tester.tap(find.text('abrir'));
    await tester.pumpAndSettle();
    expect(find.byType(SingleChildScrollView), findsOneWidget);
    // A última opção só aparece rolando: antes ela ficava fora do painel, sem como alcançar.
    await tester.scrollUntilVisible(find.text('Posição vertical'), 80, scrollable: find.descendant(of: find.byType(SingleChildScrollView), matching: find.byType(Scrollable)));
    await tester.pumpAndSettle();
    expect(find.text('Posição vertical'), findsOneWidget);
    expect(find.byType(CircleAvatar), findsNWidgets(subtitleColors.length));
    expect(tester.takeException(), isNull);
  });
}
