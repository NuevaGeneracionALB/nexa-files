import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:nexa_files/core/resume_store.dart';

void main() {
  test('associa a legenda importada ao vídeo e a mais recente fica por último', () {
    var subs = updateImportedSubtitles({}, '/filmes/a.mkv', '/legendas/a.srt');
    subs = updateImportedSubtitles(subs, '/filmes/b.mkv', '/legendas/b.srt');
    subs = updateImportedSubtitles(subs, '/filmes/a.mkv', '/legendas/a2.srt');
    expect(subs, {'/filmes/b.mkv': '/legendas/b.srt', '/filmes/a.mkv': '/legendas/a2.srt'});
    expect(subs.keys.last, '/filmes/a.mkv');
  });

  test('passando do teto, a associação mais antiga sai', () {
    var subs = <String, String>{};
    for (var i = 0; i < 301; i++) {
      subs = updateImportedSubtitles(subs, '/filmes/$i.mkv', '/legendas/$i.srt');
    }
    expect(subs, hasLength(300));
    expect(subs.containsKey('/filmes/0.mkv'), isFalse);
    expect(subs['/filmes/300.mkv'], '/legendas/300.srt');
  });

  test('vídeo ou legenda movidos levam a associação junto', () {
    const subs = {'/filmes/a.mkv': '/legendas/a.srt'};
    expect(movedImportedSubtitles(subs, {'/filmes/a.mkv': '/videos/a.mkv'}), {'/videos/a.mkv': '/legendas/a.srt'});
    expect(movedImportedSubtitles(subs, {'/legendas': '/subs'}), {'/filmes/a.mkv': '/subs/a.srt'});
    expect(movedImportedSubtitles(subs, {'/outra': '/x'}), isNull);
    // Pasta com vídeo e legenda dentro, e a mesma legenda servindo a dois vídeos.
    const shared = {'/filmes/a.mkv': '/filmes/a.srt', '/outros/b.mkv': '/filmes/a.srt'};
    expect(movedImportedSubtitles(shared, {'/filmes': '/videos'}), {
      '/videos/a.mkv': '/videos/a.srt',
      '/outros/b.mkv': '/videos/a.srt',
    });
  });

  test('salva, relê, move e esquece no video_subtitles.json', () async {
    TestWidgetsFlutterBinding.ensureInitialized();
    final tmp = Directory.systemTemp.createTempSync('subs_');
    addTearDown(() => tmp.deleteSync(recursive: true));
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockMethodCallHandler(
      const MethodChannel('plugins.flutter.io/path_provider'),
      (_) async => tmp.path,
    );
    await ImportedSubtitleStore.save('/filmes/a.mkv', '/legendas/a.srt');
    expect(await ImportedSubtitleStore.get('/filmes/a.mkv'), '/legendas/a.srt');
    expect(File('${tmp.path}/video_subtitles.json').readAsStringSync(), contains('/legendas/a.srt'));
    await ImportedSubtitleStore.moved({'/legendas/a.srt': '/subs/a.srt'});
    expect(await ImportedSubtitleStore.get('/filmes/a.mkv'), '/subs/a.srt');
    await ImportedSubtitleStore.forget('/filmes/a.mkv');
    expect(await ImportedSubtitleStore.get('/filmes/a.mkv'), isNull);
  });
}
