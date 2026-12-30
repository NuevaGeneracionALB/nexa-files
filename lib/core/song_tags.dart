import 'dart:convert';
import 'dart:io';
import 'dart:isolate';
import 'dart:math';
import 'dart:typed_data';

import 'fs.dart' show copyPermissions;
import 'video_turn.dart' show mp4Boxes, readMoov;

/// Nome, artista, álbum, faixa e capa guardados dentro da música: ID3 (MP3), iTunes (M4A) e Vorbis (FLAC, OGG, Opus).
/// O som é copiado como está; só as anotações mudam.
const taggableExts = {'mp3', 'm4a', 'm4b', 'flac', 'ogg', 'oga', 'opus'};

class SongTags {
  const SongTags({this.title = '', this.artist = '', this.album = '', this.track = '', this.cover});
  final String title, artist, album, track;
  final Uint8List? cover; // JPEG ou PNG
}

/// O que mudar: null deixa como está; texto vazio apaga. [cover] precisa ser JPEG ou PNG.
class SongEdit {
  const SongEdit({this.title, this.artist, this.album, this.track, this.cover});
  final String? title, artist, album, track;
  final Uint8List? cover;

  bool get isEmpty => title == null && artist == null && album == null && track == null && cover == null;
}

/// O arquivo não é o que o nome diz, ou guarda as anotações de um jeito que não dá para mudar com segurança.
class SongTagsUnsupported implements Exception {
  const SongTagsUnsupported();
}

Future<SongTags> readSongTags(String path) => Isolate.run(() => _readTags(path));

/// Grava [edit] em [path]. O arquivo só é trocado depois de o novo estar inteiro e conferido.
Future<void> writeSongTags(String path, SongEdit edit) =>
    edit.isEmpty ? Future.value() : Isolate.run(() => _writeTags(path, edit));

Future<_Song> _open(RandomAccessFile f) async {
  await f.setPosition(0);
  final head = await f.read(12);
  bool starts(String s, [int at = 0]) =>
      head.length >= at + s.length && String.fromCharCodes(head, at, at + s.length) == s;
  if (starts('ftyp', 4)) return _Mp4.open(f);
  if (starts('OggS')) return _Ogg.open(f);
  if (starts('fLaC')) return _Flac.open(f, 0);
  final id3 = await _Id3.open(f);
  await f.setPosition(id3.end);
  if (String.fromCharCodes(await f.read(4)) == 'fLaC') return _Flac.open(f, id3.end);
  return id3;
}

Future<SongTags> _readTags(String path) async {
  final f = await File(path).open();
  try {
    return (await _open(f)).tags;
  } on RangeError {
    throw const SongTagsUnsupported(); // anotação cortada ou estragada
  } finally {
    await f.close();
  }
}

Future<void> _writeTags(String path, SongEdit edit) async {
  final target = await FileSystemEntity.isLink(path) ? await File(path).resolveSymbolicLinks() : path;
  final before = await File(target).lastModified();
  final tmp = File('$target.${DateTime.now().microsecondsSinceEpoch}.nexa-tmp');
  final f = await File(target).open();
  try {
    final pieces = (await _open(f)).edit(edit);
    final out = await tmp.open(mode: FileMode.write);
    try {
      for (final p in pieces) {
        if (p is Uint8List) {
          await out.writeFrom(p);
          continue;
        }
        final (from, to) = p as (int, int);
        await f.setPosition(from);
        for (var left = to - from; left > 0;) {
          final b = await f.read(min(left, 1 << 20));
          if (b.isEmpty) throw const FileSystemException('fim inesperado');
          await out.writeFrom(b);
          left -= b.length;
        }
      }
      await out.flush();
    } finally {
      await out.close();
    }
    final now = await _readTags(tmp.path);
    if (edit.title != null && now.title != edit.title!.trim() ||
        edit.artist != null && now.artist != edit.artist!.trim() ||
        edit.album != null && now.album != edit.album!.trim()) {
      throw const SongTagsUnsupported();
    }
  } on RangeError {
    await f.close();
    await tmp.delete().catchError((_) => tmp);
    throw const SongTagsUnsupported();
  } on Object {
    await f.close();
    await tmp.delete().catchError((_) => tmp);
    rethrow;
  }
  await f.close(); // no Windows, arquivo aberto não pode ser trocado
  try {
    copyPermissions(target, tmp.path);
    await tmp.rename(target);
  } on Object {
    await tmp.delete().catchError((_) => tmp);
    rethrow;
  }
  // A data quase não muda (a música não pula para as recentes), mas muda: é por ela que o Android relê o arquivo.
  await File(target).setLastModified(before.add(const Duration(seconds: 1))).catchError((_) {});
}

/// Um tipo de arquivo. [edit] devolve o arquivo novo em pedaços: bytes prontos ou trechos (de, até) do original.
abstract class _Song {
  SongTags get tags;
  List<Object> edit(SongEdit e);
}

Uint8List _join(Iterable<List<int>> parts) {
  final b = BytesBuilder(copy: false);
  parts.forEach(b.add);
  return b.takeBytes();
}

Uint8List _be32(int v) => Uint8List(4)..buffer.asByteData().setUint32(0, v);
Uint8List _le32(int v) => Uint8List(4)..buffer.asByteData().setUint32(0, v, Endian.little);
int _u32(Uint8List b, int at) => ByteData.sublistView(b).getUint32(at);
int _le(Uint8List b, int at) => ByteData.sublistView(b).getUint32(at, Endian.little);
bool _png(Uint8List b) => b.length > 4 && b[0] == 0x89 && b[1] == 0x50;

/// "4/12" com a faixa nova 5 vira "5/12".
String _keepTotal(String old, String track) =>
    track.isEmpty || track.contains('/') || !old.contains('/') ? track : '$track/${old.split('/').last}';

// ---- MP3 ----

class _Frame {
  _Frame(this.id, this.flags, this.data);
  final String id;
  final List<int> flags;
  final Uint8List data;
}

class _Id3 extends _Song {
  _Id3(this.version, this.frames, this.end, this.length, this.old);
  final int version, end, length; // [end]: onde o som começa
  final List<_Frame> frames;
  final Uint8List? old; // anotação antiga (ID3v1), nos últimos 128 bytes

  static int _safe(Uint8List b, int at) => b[at] << 21 | b[at + 1] << 14 | b[at + 2] << 7 | b[at + 3];
  static Uint8List _toSafe(int v) => Uint8List.fromList([v >> 21 & 127, v >> 14 & 127, v >> 7 & 127, v & 127]);

  static Uint8List _resync(Uint8List b) {
    final out = BytesBuilder();
    for (var i = 0; i < b.length; i++) {
      out.addByte(b[i]);
      if (b[i] == 0xFF && i + 1 < b.length && b[i + 1] == 0) i++;
    }
    return out.takeBytes();
  }

  static const _from22 = {
    'TT2': 'TIT2',
    'TP1': 'TPE1',
    'TP2': 'TPE2',
    'TAL': 'TALB',
    'TRK': 'TRCK',
    'TPA': 'TPOS',
    'TYE': 'TYER',
    'TCO': 'TCON',
    'TCM': 'TCOM',
    'TEN': 'TENC',
    'TBP': 'TBPM',
    'COM': 'COMM',
    'ULT': 'USLT',
  };

  static Future<_Id3> open(RandomAccessFile f) async {
    final length = await f.length();
    Uint8List? old;
    if (length > 128) {
      await f.setPosition(length - 128);
      final b = await f.read(128);
      if (String.fromCharCodes(b, 0, 3) == 'TAG') old = b;
    }
    await f.setPosition(0);
    final head = await f.read(10);
    if (head.length < 10 || String.fromCharCodes(head, 0, 3) != 'ID3') {
      // Sem anotação nenhuma, precisa ao menos parecer MP3 (o som começa com 11 bits ligados).
      if (head.length < 2 || head[0] != 0xFF || head[1] & 0xE0 != 0xE0) throw const SongTagsUnsupported();
      return _Id3(3, [], 0, length, old);
    }
    final version = head[3], flags = head[5], size = _safe(head, 6);
    if (version < 2 || version > 4 || 10 + size > length) throw const SongTagsUnsupported();
    var body = await f.read(size);
    if (flags & 0x80 != 0 && version < 4) body = _resync(body);
    var at = 0;
    if (flags & 0x40 != 0 && version > 2) at = version == 4 ? _safe(body, 0) : _u32(body, 0) + 4;
    final frames = <_Frame>[], short = version == 2, top = short ? 6 : 10;
    bool named(int at) =>
        at + 4 <= body.length && body.skip(at).take(4).every((c) => c >= 0x30 && c <= 0x39 || c >= 0x41 && c <= 0x5A);
    while (at + top <= body.length && body[at] != 0) {
      final id = String.fromCharCodes(body, at, at + (short ? 3 : 4));
      int n;
      if (short) {
        n = body[at + 3] << 16 | body[at + 4] << 8 | body[at + 5];
      } else if (version == 3) {
        n = _u32(body, at + 4);
      } else {
        // O iTunes antigo gravava o tamanho sem a regra da versão 4: vale o que leva a outra anotação ou ao fim.
        n = _safe(body, at + 4);
        final plain = _u32(body, at + 4), next = at + 10 + n, other = at + 10 + plain;
        bool good(int p) => p == body.length || p < body.length && (body[p] == 0 || named(p));
        if (n != plain && !good(next) && good(other)) n = plain;
      }
      final from = at + top;
      if (n <= 0 || from + n > body.length) break;
      final data = Uint8List.sublistView(body, from, from + n);
      if (!short) {
        frames.add(_Frame(id, body.sublist(at + 8, at + 10), data));
      } else if (id == 'PIC' && data.length > 6) {
        final mime = String.fromCharCodes(data, 1, 4) == 'PNG' ? 'image/png' : 'image/jpeg';
        frames.add(
          _Frame(
            'APIC',
            [0, 0],
            _join([
              data.sublist(0, 1),
              latin1.encode(mime),
              const [0],
              data.sublist(4),
            ]),
          ),
        );
      } else if (_from22[id] case final to?) {
        frames.add(_Frame(to, [0, 0], data));
      }
      at = from + n;
    }
    final foot = version == 4 && flags & 0x10 != 0 ? 10 : 0;
    return _Id3(version == 4 ? 4 : 3, frames, 10 + size + foot, length, old);
  }

  /// Conteúdo da anotação sem as marcas da versão 4 (tamanho repetido e bytes separados). null: comprimida ou cifrada.
  Uint8List? _plain(_Frame f) {
    if (version == 3) return f.flags[1] & 0xC0 != 0 ? null : f.data;
    if (f.flags[1] & 0x0C != 0) return null;
    var d = f.data;
    if (f.flags[1] & 1 != 0) d = d.sublist(4);
    return f.flags[1] & 2 != 0 ? _resync(d) : d;
  }

  static String _decode(Uint8List b, int encoding) {
    if (encoding == 0) return latin1.decode(b);
    if (encoding == 3) return utf8.decode(b, allowMalformed: true);
    var big = encoding == 2, at = 0;
    if (b.length >= 2 && (b[0] == 0xFE && b[1] == 0xFF || b[0] == 0xFF && b[1] == 0xFE)) {
      big = b[0] == 0xFE;
      at = 2;
    }
    return String.fromCharCodes([
      for (; at + 1 < b.length; at += 2) big ? b[at] << 8 | b[at + 1] : b[at + 1] << 8 | b[at],
    ]);
  }

  String _text(String id) {
    for (final f in frames) {
      if (f.id != id) continue;
      final d = _plain(f);
      if (d == null || d.isEmpty) continue;
      final text = _decode(d.sublist(1), d[0]).split('\u0000').first.trim();
      if (text.isNotEmpty) return text;
    }
    return '';
  }

  String _oldText(int at, int size) =>
      old == null ? '' : latin1.decode(old!.sublist(at, at + size)).split('\u0000').first.trim();

  Uint8List? get _cover {
    Uint8List? first;
    for (final f in frames.where((f) => f.id == 'APIC')) {
      final d = _plain(f);
      if (d == null || d.length < 5) continue;
      var at = d.indexOf(0, 1) + 1;
      if (at == 0 || at >= d.length) continue;
      final kind = d[at++], wide = d[0] == 1 || d[0] == 2;
      // A descrição termina em zero (dois, se for de 16 bits, e alinhados).
      while (at < d.length && (d[at] != 0 || wide && at + 1 < d.length && d[at + 1] != 0)) {
        at += wide ? 2 : 1;
      }
      at += wide ? 2 : 1;
      if (at >= d.length) continue;
      if (kind == 3) return d.sublist(at);
      first ??= d.sublist(at);
    }
    return first;
  }

  @override
  SongTags get tags {
    String or(String v, String o) => v.isEmpty ? o : v;
    return SongTags(
      title: or(_text('TIT2'), _oldText(3, 30)),
      artist: or(_text('TPE1'), _oldText(33, 30)),
      album: or(_text('TALB'), _oldText(63, 30)),
      track: _text('TRCK').split('/').first,
      cover: _cover,
    );
  }

  Uint8List _encode(String text) {
    if (text.codeUnits.every((c) => c < 128))
      return _join([
        const [0],
        ascii.encode(text),
      ]);
    if (version == 4)
      return _join([
        const [3],
        utf8.encode(text),
      ]);
    return _join([
      const [1, 0xFF, 0xFE],
      for (final c in text.codeUnits) [c & 0xFF, c >> 8],
    ]);
  }

  @override
  List<Object> edit(SongEdit e) {
    final list = [...frames];
    void set(String id, String? value) {
      if (value == null) return;
      final at = list.indexWhere((f) => f.id == id);
      list.removeWhere((f) => f.id == id);
      final text = value.trim();
      if (text.isNotEmpty) list.insert(at < 0 ? list.length : at, _Frame(id, [0, 0], _encode(text)));
    }

    set('TIT2', e.title);
    set('TPE1', e.artist);
    set('TALB', e.album);
    set('TRCK', e.track == null ? null : _keepTotal(_text('TRCK'), e.track!.trim()));
    if (e.cover case final cover?) {
      list
        ..removeWhere((f) => f.id == 'APIC')
        ..add(
          _Frame(
            'APIC',
            [0, 0],
            _join([
              const [0],
              ascii.encode(_png(cover) ? 'image/png' : 'image/jpeg'),
              const [0, 3, 0],
              cover,
            ]),
          ),
        );
    }
    final body = _join([
      for (final f in list) ...[
        ascii.encode(f.id),
        version == 4 ? _toSafe(f.data.length) : _be32(f.data.length),
        f.flags,
        f.data,
      ],
      Uint8List(1024), // folga, para o próximo programa não ter de mover o som
    ]);
    if (body.length >= 1 << 28) throw const SongTagsUnsupported();
    final v1 = old == null ? null : Uint8List.fromList(old!);
    if (v1 != null) {
      for (final (at, value) in [(3, e.title), (33, e.artist), (63, e.album)]) {
        if (value == null) continue;
        final chars = [for (final c in value.trim().codeUnits.take(30)) c < 256 ? c : 0x3F];
        v1
          ..fillRange(at, at + 30, 0)
          ..setAll(at, chars);
      }
    }
    return [
      _join([
        ascii.encode('ID3'),
        [version, 0, 0],
        _toSafe(body.length),
        body,
      ]),
      (end, v1 == null ? length : length - 128),
      ?v1,
    ];
  }
}

// ---- M4A ----

class _Mp4 extends _Song {
  _Mp4(this.at, this.moov, this.length);
  final int at, length;
  final Uint8List moov;

  static Future<_Mp4> open(RandomAccessFile f) async {
    final found = await readMoov(f);
    if (found == null) throw const SongTagsUnsupported();
    final (at, moov) = found;
    // Em pedaços ("moof"), os endereços do som ficam espalhados pelo arquivo.
    if (_u32(moov, 0) == 1 || mp4Boxes(moov, 8, moov.length).any((b) => b.$1 == 'mvex')) {
      throw const SongTagsUnsupported();
    }
    return _Mp4(at, moov, await f.length());
  }

  static Uint8List _box(String type, List<List<int>> parts) {
    final n = parts.fold(8, (s, p) => s + p.length);
    return _join([_be32(n), latin1.encode(type), ...parts]);
  }

  /// "meta" tem 4 bytes antes das caixas, menos nos arquivos do QuickTime.
  static int _metaHead(Uint8List b, int from, int to) =>
      to - from >= 8 && String.fromCharCodes(b, from + 4, from + 8) == 'hdlr' ? 0 : 4;

  (int, int)? _find(List<String> path) {
    var (from, to) = (8, moov.length);
    for (final name in path) {
      final hit = mp4Boxes(moov, from, to).where((b) => b.$1 == name).firstOrNull;
      if (hit == null) return null;
      (from, to) = (hit.$2, hit.$3);
      if (name == 'meta') from += _metaHead(moov, from, to);
    }
    return (from, to);
  }

  Uint8List? _item(String type) {
    final list = _find(['udta', 'meta', 'ilst']);
    if (list == null) return null;
    for (final (name, from, to) in mp4Boxes(moov, list.$1, list.$2)) {
      if (name != type) continue;
      for (final (kind, a, b) in mp4Boxes(moov, from, to)) {
        if (kind == 'data' && b - a > 8) return moov.sublist(a + 8, b);
      }
    }
    return null;
  }

  String _text(String type) => utf8.decode(_item(type) ?? const [], allowMalformed: true).trim();

  @override
  SongTags get tags {
    final t = _item('trkn');
    final n = t == null || t.length < 4 ? 0 : t[2] << 8 | t[3];
    return SongTags(
      title: _text('\u00A9nam'),
      artist: _text('\u00A9ART'),
      album: _text('\u00A9alb'),
      track: n == 0 ? '' : '$n',
      cover: _item('covr'),
    );
  }

  @override
  List<Object> edit(SongEdit e) {
    Uint8List item(String type, int kind, List<int> value) => _box(type, [
      _box('data', [_be32(kind), Uint8List(4), value]),
    ]);
    final fresh = <String, Uint8List?>{};
    for (final (type, value) in [('\u00A9nam', e.title), ('\u00A9ART', e.artist), ('\u00A9alb', e.album)]) {
      if (value == null) continue;
      fresh[type] = value.trim().isEmpty ? null : item(type, 1, utf8.encode(value.trim()));
    }
    if (e.track case final track?) {
      final n = int.tryParse(track.trim().split('/').first) ?? 0, old = _item('trkn');
      final total = old != null && old.length >= 6 ? old.sublist(4, 6) : const [0, 0];
      fresh['trkn'] = n <= 0 || n > 0xFFFF ? null : item('trkn', 0, [0, 0, n >> 8, n & 0xFF, ...total, 0, 0]);
    }
    if (e.cover case final cover?) fresh['covr'] = item('covr', _png(cover) ? 14 : 13, cover);

    List<Uint8List> boxes(int from, int to, {Set<String> without = const {}}) => [
      for (final (type, a, b) in mp4Boxes(moov, from, to))
        if (!without.contains(type)) _box(type, [Uint8List.sublistView(moov, a, b)]),
    ];
    final list = _find(['udta', 'meta', 'ilst']);
    final ilst = _box('ilst', [
      if (list != null) ...boxes(list.$1, list.$2, without: fresh.keys.toSet()),
      for (final v in fresh.values) ?v,
    ]);
    final meta = _find(['udta', 'meta']),
        rest = meta == null ? null : boxes(meta.$1, meta.$2, without: {'ilst', 'free'});
    final head = [Uint8List(8), latin1.encode('mdirappl'), Uint8List(9)];
    final newMeta = _box('meta', [
      Uint8List(4),
      if (rest == null || rest.isEmpty) _box('hdlr', head) else ...rest,
      ilst,
    ]);
    final udta = _find(['udta']);
    final out = _box('moov', [
      ...boxes(8, moov.length, without: {'udta'}),
      _box('udta', [
        if (udta != null) ...boxes(udta.$1, udta.$2, without: {'meta'}),
        newMeta,
      ]),
    ]);
    final grown = out.length - moov.length;
    _shift(out, 8, out.length, grown);
    return [if (at > 0) (0, at), out, if (at + moov.length < length) (at + moov.length, length)];
  }

  /// O índice mudou de tamanho: os endereços do som que vem depois dele andam junto.
  void _shift(Uint8List b, int from, int to, int by) {
    final data = ByteData.sublistView(b);
    for (final (type, a, z) in mp4Boxes(b, from, to)) {
      if (const {'trak', 'mdia', 'minf', 'stbl'}.contains(type)) _shift(b, a, z, by);
      if (type != 'stco' && type != 'co64') continue;
      final wide = type == 'co64', n = data.getUint32(a + 4);
      for (var i = 0; i < n; i++) {
        final p = a + 8 + i * (wide ? 8 : 4);
        final v = wide ? data.getUint64(p) : data.getUint32(p);
        if (v < at) continue;
        if (!wide && v + by > 0xFFFFFFFF) throw const SongTagsUnsupported();
        wide ? data.setUint64(p, v + by) : data.setUint32(p, v + by);
      }
    }
  }
}

// ---- FLAC, OGG e Opus ----

/// Lista "CHAVE=valor" dos formatos livres.
class _Comments {
  _Comments(this.vendor, this.all, this.rest);
  final Uint8List vendor, rest;
  final List<String> all;

  static _Comments parse(Uint8List b, int at) {
    var n = _le(b, at);
    final vendor = b.sublist(at + 4, at + 4 + n);
    at += 4 + n;
    final count = _le(b, at), all = <String>[];
    at += 4;
    for (var i = 0; i < count; i++) {
      n = _le(b, at);
      all.add(utf8.decode(b.sublist(at + 4, at + 4 + n), allowMalformed: true));
      at += 4 + n;
    }
    return _Comments(vendor, all, b.sublist(at));
  }

  static bool _is(String line, String key) => line.toUpperCase().startsWith('$key=');
  String get(String key) => all.where((l) => _is(l, key)).firstOrNull?.substring(key.length + 1).trim() ?? '';

  void set(String key, String? value) {
    if (value == null) return;
    all.removeWhere((l) => _is(l, key));
    if (value.trim().isNotEmpty) all.add('$key=${value.trim()}');
  }

  void apply(SongEdit e) {
    set('TITLE', e.title);
    set('ARTIST', e.artist);
    set('ALBUM', e.album);
    set('TRACKNUMBER', e.track == null ? null : _keepTotal(get('TRACKNUMBER'), e.track!.trim()));
  }

  SongTags tags(Uint8List? cover) => SongTags(
    title: get('TITLE'),
    artist: get('ARTIST'),
    album: get('ALBUM'),
    track: get('TRACKNUMBER').split('/').first,
    cover: cover,
  );

  Uint8List pack() {
    final lines = [for (final l in all) utf8.encode(l)];
    return _join([
      _le32(vendor.length),
      vendor,
      _le32(lines.length),
      for (final l in lines) ...[_le32(l.length), l],
    ]);
  }

  static Uint8List? picture(Uint8List b) {
    var at = 4;
    at += 4 + _u32(b, at); // tipo da imagem
    at += 4 + _u32(b, at); // descrição
    at += 16;
    return b.sublist(at + 4, at + 4 + _u32(b, at));
  }

  static Uint8List packPicture(Uint8List image) {
    final mime = ascii.encode(_png(image) ? 'image/png' : 'image/jpeg');
    return _join([_be32(3), _be32(mime.length), mime, Uint8List(20), _be32(image.length), image]);
  }
}

class _Flac extends _Song {
  _Flac(this.start, this.blocks, this.end, this.length);
  final int start, end, length;
  final List<(int, Uint8List)> blocks;

  static Future<_Flac> open(RandomAccessFile f, int start) async {
    final length = await f.length(), blocks = <(int, Uint8List)>[];
    var at = start + 4;
    while (true) {
      await f.setPosition(at);
      final h = await f.read(4);
      if (h.length < 4) throw const SongTagsUnsupported();
      final n = h[1] << 16 | h[2] << 8 | h[3];
      if (at + 4 + n > length) throw const SongTagsUnsupported();
      blocks.add((h[0] & 127, await f.read(n)));
      at += 4 + n;
      if (h[0] & 128 != 0) return _Flac(start, blocks, at, length);
    }
  }

  _Comments get _comments {
    final b = blocks.where((b) => b.$1 == 4).firstOrNull;
    return b == null ? _Comments(ascii.encode('Nexa Files'), [], Uint8List(0)) : _Comments.parse(b.$2, 0);
  }

  @override
  SongTags get tags {
    final p = blocks.where((b) => b.$1 == 6).firstOrNull;
    return _comments.tags(p == null ? null : _Comments.picture(p.$2));
  }

  @override
  List<Object> edit(SongEdit e) {
    final comments = _comments..apply(e);
    final out = [
      for (final b in blocks)
        if (b.$1 != 4 && b.$1 != 1 && (b.$1 != 6 || e.cover == null)) b,
      (4, comments.pack()),
      if (e.cover case final cover?) (6, _Comments.packPicture(cover)),
      (1, Uint8List(4096)),
    ];
    return [
      if (start > 0) (0, start),
      _join([
        ascii.encode('fLaC'),
        for (final (i, (type, data)) in out.indexed) ...[
          if (data.length >= 1 << 24)
            throw const SongTagsUnsupported()
          else
            [type | (i == out.length - 1 ? 128 : 0), data.length >> 16, data.length >> 8 & 0xFF, data.length & 0xFF],
          data,
        ],
      ]),
      (end, length),
    ];
  }
}

class _Ogg extends _Song {
  _Ogg(this.file, this.first, this.end, this.pages, this.packets, this.opus);
  final Uint8List file;
  final int first, end, pages; // fim da primeira página; fim das de cabeçalho; quantas eram
  final List<Uint8List> packets; // comentários e, no Vorbis, os livros de código
  final bool opus;

  static final Uint32List _crc = () {
    final t = Uint32List(256);
    for (var i = 0; i < 256; i++) {
      var r = i << 24;
      for (var k = 0; k < 8; k++) {
        r = (r & 0x80000000 != 0 ? r << 1 ^ 0x04C11DB7 : r << 1) & 0xFFFFFFFF;
      }
      t[i] = r;
    }
    return t;
  }();

  /// Página pronta, com o número [seq] e a soma de conferência.
  static void _seal(Uint8List page, int seq) {
    ByteData.sublistView(page)
      ..setUint32(18, seq, Endian.little)
      ..setUint32(22, 0);
    var c = 0;
    for (final b in page) {
      c = (c << 8 ^ _crc[c >> 24 & 0xFF ^ b]) & 0xFFFFFFFF;
    }
    ByteData.sublistView(page).setUint32(22, c, Endian.little);
  }

  static int _pageEnd(Uint8List b, int at) {
    if (at + 27 > b.length || String.fromCharCodes(b, at, at + 4) != 'OggS') throw const SongTagsUnsupported();
    final n = b[at + 26];
    var size = 27 + n;
    for (var i = 0; i < n; i++) {
      size += b[at + 27 + i];
    }
    if (at + size > b.length) throw const SongTagsUnsupported();
    return at + size;
  }

  static Future<_Ogg> open(RandomAccessFile f) async {
    if (await f.length() > 512 << 20) throw const SongTagsUnsupported();
    await f.setPosition(0);
    final b = await f.read(await f.length());
    final first = _pageEnd(b, 0), body = 27 + b[26];
    final opus = String.fromCharCodes(b, body, min(first, body + 8)) == 'OpusHead';
    if (!opus && String.fromCharCodes(b, body + 1, min(first, body + 7)) != 'vorbis') throw const SongTagsUnsupported();
    final want = opus ? 1 : 2, packets = <Uint8List>[];
    final part = BytesBuilder();
    var at = first, pages = 1;
    while (packets.length < want) {
      final next = _pageEnd(b, at), n = b[at + 26];
      pages++;
      var p = at + 27 + n;
      for (var i = 0; i < n; i++) {
        final s = b[at + 27 + i];
        part.add(b.sublist(p, p + s));
        p += s;
        if (s == 255) continue;
        packets.add(part.takeBytes());
        // O som sempre começa em página nova; se não, não há como separar.
        if (packets.length == want && i != n - 1) throw const SongTagsUnsupported();
      }
      at = next;
    }
    return _Ogg(b, first, at, pages, packets, opus);
  }

  int get _head => opus ? 8 : 7; // "OpusTags" ou 3+"vorbis"
  _Comments get _comments => _Comments.parse(packets.first, _head);

  @override
  SongTags get tags {
    final c = _comments, p = c.get('METADATA_BLOCK_PICTURE');
    Uint8List? cover;
    try {
      if (p.isNotEmpty) cover = _Comments.picture(base64.decode(base64.normalize(p)));
    } on Object {
      cover = null; // capa estragada não impede de ler o resto
    }
    return c.tags(cover);
  }

  @override
  List<Object> edit(SongEdit e) {
    final c = _comments..apply(e);
    if (e.cover case final cover?) c.set('METADATA_BLOCK_PICTURE', base64.encode(_Comments.packPicture(cover)));
    final fresh = [
      _join([
        packets.first.sublist(0, _head),
        c.pack(),
        if (!opus) const [1],
      ]),
      ...packets.skip(1),
    ];
    // Cada pacote em pedaços de 255 bytes; o último é sempre menor (pode ser zero).
    final sizes = <int>[], data = _join(fresh);
    final ends = <int>{};
    for (final p in fresh) {
      for (var left = p.length; ; left -= 255) {
        sizes.add(min(left, 255));
        if (left < 255) break;
      }
      ends.add(sizes.length);
    }
    final serial = file.sublist(14, 18), out = <Object>[Uint8List.sublistView(file, 0, first)];
    var seq = 1, p = 0;
    for (var i = 0; i < sizes.length; i += 255) {
      final table = sizes.sublist(i, min(i + 255, sizes.length)), n = table.fold(0, (s, v) => s + v);
      final closes = ends.any((v) => v > i && v <= i + table.length);
      final page = _join([
        ascii.encode('OggS'),
        [0, i > 0 && !ends.contains(i) ? 1 : 0],
        closes ? Uint8List(8) : Uint8List.fromList(List.filled(8, 0xFF)), // nenhum pacote termina aqui
        serial,
        Uint8List(8),
        [table.length],
        table,
        Uint8List.sublistView(data, p, p + n),
      ]);
      _seal(page, seq++);
      out.add(page);
      p += n;
    }
    final by = seq - pages;
    if (by == 0) return [...out, Uint8List.sublistView(file, end)];
    final rest = Uint8List.fromList(Uint8List.sublistView(file, end));
    for (var at = 0; at < rest.length;) {
      final next = _pageEnd(rest, at), page = Uint8List.sublistView(rest, at, next);
      // Mais de uma faixa junta: renumerar uma estragaria a outra.
      for (var i = 0; i < 4; i++) {
        if (page[14 + i] != serial[i]) throw const SongTagsUnsupported();
      }
      _seal(page, _le(page, 18) + by);
      at = next;
    }
    return [...out, rest];
  }
}
