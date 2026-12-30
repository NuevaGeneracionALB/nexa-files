import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:nexa_files/core/fs.dart';
import 'package:nexa_files/core/storage_index.dart';
import 'package:nexa_files/core/whatsapp.dart';

void main() {
  late Directory tmp;
  late String root;
  final now = DateTime(2026, 12, 29);
  String p(String rel) => joinPath(root, rel.replaceAll('/', Platform.pathSeparator));
  const wa = 'Android/media/com.whatsapp/WhatsApp/Media';
  const biz = 'Android/media/com.whatsapp.w4b/WhatsApp Business/Media';

  void put(String rel, int bytes, {int daysAgo = 1}) {
    final f = File(p(rel))..createSync(recursive: true);
    f.writeAsBytesSync(List.filled(bytes, 7));
    f.setLastModifiedSync(now.subtract(Duration(days: daysAgo)));
  }

  setUp(() {
    tmp = Directory.systemTemp.createTempSync('nexa_wa_');
    root = joinPath(tmp.path, 'raiz');
    Directory(root).createSync();
  });
  tearDown(() => tmp.deleteSync(recursive: true));

  test('status: comum e Business, novos primeiro, sem .nomedia, vazios nem outros tipos', () async {
    put('$wa/.Statuses/a.jpg', 10, daysAgo: 3);
    put('$wa/.Statuses/b.mp4', 20, daysAgo: 1);
    put('$biz/.Statuses/c.jpg', 30, daysAgo: 2);
    put('$wa/.Statuses/.nomedia', 1);
    put('$wa/.Statuses/vazio.jpg', 0);
    put('$wa/.Statuses/meio.jpg.tmp', 9);
    put('$wa/WhatsApp Images/fora.jpg', 9);
    final all = await readStatuses([root, joinPath(root, 'nao-existe')]);
    expect(
      [for (final i in all) (baseName(i.path), i.video, i.business)],
      [('b.mp4', true, false), ('c.jpg', false, true), ('a.jpg', false, false)],
    );
  });

  test('salvar: copia uma vez só, não sobrescreve outro arquivo e deixa o original', () async {
    put('$wa/.Statuses/a.jpg', 10);
    put('$wa/.Statuses/b.mp4', 20);
    put('Salvos/b.mp4', 5); // outro arquivo com o mesmo nome
    final all = await readStatuses([root]);
    expect(await savedStatuses(all, p('Salvos')), isEmpty);
    expect((await saveStatuses(all, p('Salvos'))).map(baseName), unorderedEquals(['a.jpg', 'b (1).mp4']));
    expect(File(p('Salvos/b.mp4')).lengthSync(), 5);
    expect((await savedStatuses(all, p('Salvos'))).map(baseName), ['a.jpg']);
    expect(File(p('$wa/.Statuses/a.jpg')).existsSync(), isTrue);
    expect(Directory(p('Salvos')).listSync().where((f) => f.path.endsWith('.part')), isEmpty);
  });

  test('faxina: soma por tipo, enviados, antigos e repetidos, sem os status', () {
    put('$wa/WhatsApp Video/v.mp4', 900);
    put('$wa/WhatsApp Video/Sent/s.mp4', 100);
    put('$biz/WhatsApp Business Images/f.jpg', dupeMinBytes, daysAgo: 500);
    put('$wa/WhatsApp Images/f.jpg', dupeMinBytes);
    put('$wa/WhatsApp Voice Notes/202601/x.opus', 40);
    put('$wa/WhatsApp Animated Gifs/g.mp4', 30);
    put('$wa/WhatsApp Stickers/s.webp', 20);
    put('$wa/WallPaper/w.bin', 5);
    put('$wa/.Statuses/z.jpg', dupeMinBytes); // mesmo tamanho e conteúdo, mas status não é repetido
    put('Telegram/Telegram Video/t.mp4', 700);
    final idx = scanIndexSync(root);
    final r = waReport(idx, root, now);
    expect(
      {for (final e in r.kinds.entries) e.key: (e.value.size, e.value.count, e.value.sent)},
      {
        WaKind.videos: (1000, 2, 1),
        WaKind.photos: (2 * dupeMinBytes, 2, 0),
        WaKind.audios: (40, 1, 0),
        WaKind.stickers: (50, 2, 0),
        WaKind.others: (5, 1, 0),
      },
    );
    expect((r.old.size, r.old.count), (dupeMinBytes, 1));
    expect((r.copies.size, r.copies.count), (dupeMinBytes, 1));
    expect([for (final i in waFiles(idx, root, WaKind.videos)) i.name], ['v.mp4', 's.mp4']);
    expect(waOld(idx, root, now).single.name, 'f.jpg');
    // Uma no WhatsApp e outra no Business.
    expect([for (final i in waSameSize(idx, root)) i.name], ['f.jpg', 'f.jpg']);
  });
}
