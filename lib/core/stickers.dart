import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter/services.dart';
import 'package:path_provider/path_provider.dart';

import 'fs.dart';
import 'photo_ai.dart' show renderImage;

const _channel = MethodChannel('nexa/stickers');

/// Regras do WhatsApp: 512 x 512, de 3 a 30 figurinhas por pacote.
const stickerSide = 512, packMin = 3, packMax = 30;

class StickerPack {
  const StickerPack(this.id, this.name, this.version, this.files);
  factory StickerPack.fromJson(Map<String, dynamic> j) =>
      StickerPack(j['id'] as String, j['name'] as String, j['version'] as int, (j['files'] as List).cast<String>());

  final String id, name;
  final int version; // muda a cada figurinha: é como o WhatsApp sabe que há novas
  final List<String> files;

  Map<String, dynamic> toJson() => {'id': id, 'name': name, 'version': version, 'files': files};
}

/// Pacotes de figurinhas em [root]: um "packs.json" e uma pasta por pacote. O WhatsApp lê daqui pelo StickerProvider.
class StickerStore {
  const StickerStore(this.root);
  static Future<StickerStore> open() async =>
      StickerStore(joinPath((await getApplicationSupportDirectory()).path, 'stickers'));

  final String root;
  File get _index => File(joinPath(root, 'packs.json'));

  String pathOf(StickerPack pack, String file) => joinPath(joinPath(root, pack.id), file);

  Future<List<StickerPack>> packs() async {
    if (!await _index.exists()) return [];
    final j = jsonDecode(await _index.readAsString()) as Map<String, dynamic>;
    return [for (final p in j['packs'] as List) StickerPack.fromJson(p as Map<String, dynamic>)];
  }

  Future<void> _write(List<StickerPack> packs) async {
    final part = File('${_index.path}.part');
    await part.writeAsString(jsonEncode({'packs': packs}), flush: true);
    await part.rename(_index.path);
  }

  /// Guarda [webp] no último pacote, ou em um novo se ele estiver cheio. [tray]: o ícone, se o pacote for novo.
  Future<StickerPack> add(Uint8List webp, {required Uint8List tray, required String Function(int n) nameOf}) async {
    final all = await packs();
    final now = DateTime.now().millisecondsSinceEpoch;
    if (all.isEmpty || all.last.files.length >= packMax) {
      all.add(StickerPack('nexa_$now', nameOf(all.length + 1), 0, const []));
    }
    final pack = all.last;
    final file = '${pack.version + 1}.webp'; // a versão nunca se repete no pacote
    await Directory(joinPath(root, pack.id)).create(recursive: true);
    await File(pathOf(pack, file)).writeAsBytes(webp, flush: true);
    if (pack.files.isEmpty) await File(pathOf(pack, 'tray.png')).writeAsBytes(tray, flush: true);
    final next = all.last = StickerPack(pack.id, pack.name, pack.version + 1, [...pack.files, file]);
    await _write(all); // por último: o índice nunca cita um arquivo que não existe
    return next;
  }

  Future<void> remove(StickerPack pack, String file) async {
    final all = await packs();
    final i = all.indexWhere((p) => p.id == pack.id);
    if (i < 0) return;
    final left = [
      for (final f in all[i].files)
        if (f != file) f,
    ];
    if (left.isEmpty) {
      all.removeAt(i);
    } else {
      all[i] = StickerPack(pack.id, all[i].name, all[i].version + 1, left);
    }
    await _write(all);
    try {
      left.isEmpty
          ? await Directory(joinPath(root, pack.id)).delete(recursive: true)
          : await File(pathOf(pack, file)).delete();
    } on FileSystemException {
      // já saiu do índice; o arquivo solto não aparece em lugar nenhum
    }
  }
}

Future<Uint8List> encodeSticker(Uint8List png) async =>
    (await _channel.invokeMethod<Uint8List>('encode', {'png': png}))!;

/// Pede ao WhatsApp que adicione [pack]. false: a pessoa desistiu lá.
Future<bool> addToWhatsApp(StickerPack pack) async =>
    await _channel.invokeMethod<bool>('add', {'id': pack.id, 'name': pack.name}) ?? false;

/// O menor retângulo com tudo o que se vê em [rgba]; null se está vazio.
ui.Rect? visibleArea(Uint8List rgba, int width, int height) {
  var left = width, top = height, right = -1, bottom = -1;
  for (var y = 0; y < height; y++) {
    for (var x = 0; x < width; x++) {
      if (rgba[(y * width + x) * 4 + 3] < 24) continue;
      left = min(left, x);
      right = max(right, x);
      top = min(top, y);
      bottom = y;
    }
  }
  return right < 0 ? null : ui.Rect.fromLTRB(left.toDouble(), top.toDouble(), right + 1.0, bottom + 1.0);
}

enum StickerCut { outline, plain, whole }

/// [photo] no quadrado da figurinha: o recorte centralizado, com ou sem contorno branco, ou a foto inteira.
Future<ui.Image> stickerFrom(ui.Image photo, StickerCut cut) async {
  final full = ui.Rect.fromLTWH(0, 0, photo.width.toDouble(), photo.height.toDouble());
  final whole = cut == StickerCut.whole;
  final area = whole
      ? full
      : visibleArea((await photo.toByteData())!.buffer.asUint8List(), photo.width, photo.height) ?? full;
  final border = cut == StickerCut.outline ? 9.0 : 0.0;
  final room = stickerSide - 2 * (border + 8); // a margem que o WhatsApp recomenda em volta
  final k = room / max(area.width, area.height);
  final target = ui.Rect.fromCenter(
    center: const ui.Offset(stickerSide / 2, stickerSide / 2),
    width: area.width * k,
    height: area.height * k,
  );
  return renderImage(stickerSide, stickerSide, (c, _) {
    if (whole) c.clipRRect(ui.RRect.fromRectAndRadius(target, const ui.Radius.circular(36)));
    if (border > 0) {
      final white = ui.Paint()
        ..filterQuality = ui.FilterQuality.medium
        ..colorFilter = const ui.ColorFilter.mode(ui.Color(0xFFFFFFFF), ui.BlendMode.srcIn);
      for (var i = 0; i < 32; i++) {
        c.drawImageRect(photo, area, target.shift(ui.Offset.fromDirection(i * pi / 16, border)), white);
      }
    }
    c.drawImageRect(photo, area, target, ui.Paint()..filterQuality = ui.FilterQuality.medium);
  });
}

Future<Uint8List> pngOf(ui.Image image, [int side = stickerSide]) async {
  final small = side == image.width
      ? image
      : await renderImage(
          side,
          side,
          (c, all) => c.drawImageRect(
            image,
            ui.Rect.fromLTWH(0, 0, image.width.toDouble(), image.height.toDouble()),
            all,
            ui.Paint()..filterQuality = ui.FilterQuality.medium,
          ),
        );
  try {
    return (await small.toByteData(format: ui.ImageByteFormat.png))!.buffer.asUint8List();
  } finally {
    if (small != image) small.dispose();
  }
}
