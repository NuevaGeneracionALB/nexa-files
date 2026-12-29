import 'dart:ffi';
import 'dart:io';
import 'dart:isolate';
import 'dart:math';
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:ffi/ffi.dart';
import 'package:image/image.dart' as img;
import 'package:pdfium_dart/pdfium_dart.dart';
import 'package:pdfrx/pdfrx.dart';

import 'file_kinds.dart';
import 'jobs.dart';
import 'pdf_raw.dart';
import 'pdf_sign.dart' show savePdfium;

// Reduzir PDF e fotos. Do PDF só mudam os blocos de imagem: texto, desenho e o resto da página ficam como estão.

/// Lado maior da imagem, em pixels, e qualidade do JPEG. No PDF, o lado vale para uma folha A4.
typedef ShrinkSpec = ({int side, int quality});

enum ShrinkLevel {
  light((side: 2400, quality: 82), (side: 3000, quality: 85)),
  medium((side: 1754, quality: 70), (side: 2000, quality: 78)),
  strong((side: 1170, quality: 50), (side: 1280, quality: 65));

  const ShrinkLevel(this.pdf, this.photo);
  final ShrinkSpec pdf, photo;
}

/// Do melhor para o pior, para caber num limite.
const _steps = <ShrinkSpec>[
  (side: 2400, quality: 85),
  (side: 2400, quality: 75),
  (side: 2000, quality: 72),
  (side: 1754, quality: 68),
  (side: 1600, quality: 60),
  (side: 1400, quality: 55),
  (side: 1170, quality: 48),
  (side: 1000, quality: 40),
  (side: 850, quality: 34),
  (side: 700, quality: 28),
];

/// Só vale trocar uma imagem se ela ficar pelo menos um décimo menor.
bool _worthIt(int after, int before) => after < before * .9;

class ShrinkResult {
  const ShrinkResult(this.bytes, this.before);
  final Uint8List bytes;
  final int before;

  int get after => bytes.length;

  /// Menos de 5% não compensa: o arquivo já era pequeno.
  bool get worthIt => after < before * .95;
  int get percent => ((1 - after / before) * 100).round();
}

class PdfLockedException implements Exception {
  const PdfLockedException();
}

/// Um trabalho que a pessoa pode largar no meio (trocou de nível, saiu da tela).
class ShrinkRun {
  bool _cancelled = false;
  void cancel() => _cancelled = true;
  void _check() {
    if (_cancelled) throw const JobCancelled();
  }
}

typedef _Image = ({int number, int width, int height, bool jpeg, int colors, int predictor, int size});

class PdfShrinker {
  PdfShrinker._(this.path, this.before, this._raw, this._images, this._scale, this.preview);

  final String path;
  final int before;
  final PdfRaw _raw;
  final List<_Image> _images;
  final double _scale; // página maior que A4 guarda mais pixels
  final _done = <(int, ShrinkSpec), Uint8List?>{};

  /// A página com a maior imagem (a partir de 1) e a altura dela na página, de 0 a 1: é o que interessa comparar.
  final ({int page, double at}) preview;

  bool get hasImages => _images.isNotEmpty;

  /// Lança [PdfLockedException] se o PDF tiver senha: ao regravar, ela se perderia.
  static Future<PdfShrinker> open(String path) async {
    await pdfrxFlutterInitialize();
    final before = await File(path).length();
    final n = await PdfrxEntryFunctions.instance.compute(_normalize, path);
    if (n.locked) throw const PdfLockedException();
    final bytes = n.bytes;
    if (bytes == null) throw FileSystemException('PDF', path);
    final (raw, images) = await Isolate.run(() {
      final raw = PdfRaw.parse(bytes);
      return (raw, _findImages(raw));
    });
    return PdfShrinker._(path, before, raw, images, max(1, n.longest / 842), n.preview);
  }

  /// O PDF com as imagens em [spec]. [onProgress] vai de 0 a 1.
  Future<ShrinkResult> shrink(ShrinkSpec spec, {ShrinkRun? run, void Function(double)? onProgress}) async {
    await _encode(_images, spec, run, onProgress);
    run?._check();
    final changed = <int, (Map<String, String>, Uint8List)>{};
    for (final i in _images) {
      if (_done[(i.number, spec)] case final jpeg?) changed[i.number] = (_dictFor(i, jpeg), jpeg);
    }
    final raw = _raw;
    final bytes = changed.isEmpty ? raw.bytes : await Isolate.run(() => raw.rebuild(changed));
    if (changed.isNotEmpty) await _checkOpens(bytes);
    return ShrinkResult(bytes, before);
  }

  /// O melhor que cabe em [limit] bytes; se nada couber, o menor possível.
  Future<ShrinkResult> fit(int limit, {ShrinkRun? run, void Function(double)? onProgress}) async {
    // Estima pelas maiores imagens, que decidem o tamanho; só depois faz todas.
    final sample = ([..._images]..sort((a, b) => b.size.compareTo(a.size))).take(6).toList();
    final all = _images.fold(0, (s, i) => s + i.size), rest = _raw.bytes.length - all;
    final sampled = sample.fold(0, (s, i) => s + i.size);
    var low = 0, high = _steps.length - 1;
    while (low < high) {
      final mid = (low + high) ~/ 2;
      await _encode(sample, _steps[mid], run, null);
      final now = sample.fold(0, (s, i) => s + (_done[(i.number, _steps[mid])]?.length ?? i.size));
      final guess = rest + (sampled == 0 ? 0 : all * now / sampled);
      guess <= limit ? high = mid : low = mid + 1;
    }
    for (; ; low++) {
      final r = await shrink(_steps[low], run: run, onProgress: onProgress);
      if (r.after <= limit || low == _steps.length - 1) return r;
    }
  }

  Future<void> _encode(List<_Image> images, ShrinkSpec spec, ShrinkRun? run, void Function(double)? onProgress) async {
    final todo = [
      for (final i in images)
        if (!_done.containsKey((i.number, spec))) i,
    ];
    final total = todo.fold(0, (s, i) => s + i.size);
    var next = 0, finished = 0;
    Future<void> worker() async {
      while (next < todo.length) {
        run?._check();
        final i = todo[next++];
        Uint8List? jpeg;
        try {
          jpeg = await _smaller(i, spec);
        } on Object {
          // Imagem que o aparelho não abre: fica como está.
        }
        _done[(i.number, spec)] = jpeg;
        finished += i.size;
        onProgress?.call(total == 0 ? 1 : finished / total);
      }
    }

    await Future.wait([for (var w = 0; w < min(3, max(1, Platform.numberOfProcessors - 1)); w++) worker()]);
  }

  Future<Uint8List?> _smaller(_Image i, ShrinkSpec spec) async {
    final data = _raw.streamOf(_raw.objects[i.number]!);
    final k = min(1.0, spec.side * _scale / max(i.width, i.height));
    final w = max(1, (i.width * k).round()), h = max(1, (i.height * k).round());
    final ui.ImageDescriptor source;
    if (i.jpeg) {
      final plain = plainJpeg(data);
      if (plain == null) return null;
      source = await ui.ImageDescriptor.encoded(await ui.ImmutableBuffer.fromUint8List(plain.bytes));
    } else {
      final own = Uint8List.fromList(data); // um pedaço de vista levaria o PDF inteiro para o isolate
      final rgba = await Isolate.run(() => _inflate(own, i));
      source = ui.ImageDescriptor.raw(
        await ui.ImmutableBuffer.fromUint8List(rgba),
        width: i.width,
        height: i.height,
        pixelFormat: ui.PixelFormat.rgba8888,
      );
    }
    final jpeg = await _toJpeg(source, w, h, spec.quality);
    return _worthIt(jpeg.length, i.size) ? jpeg : null;
  }

  Map<String, String> _dictFor(_Image i, Uint8List jpeg) {
    final size = jpegSize(jpeg)!;
    return {
      for (final e in _raw.objects[i.number]!.dict.entries)
        if (!const {'Filter', 'DecodeParms', 'Length', 'Decode'}.contains(e.key)) e.key: e.value,
      'Width': '${size.width}',
      'Height': '${size.height}',
      'BitsPerComponent': '8',
      'Filter': '/DCTDecode',
      // O JPEG sai sempre com três cores; o cinza precisa deixar de ser cinza.
      if (i.colors == 1) 'ColorSpace': '/DeviceRGB',
    };
  }

  Future<void> _checkOpens(Uint8List bytes) async {
    final pages = await PdfrxEntryFunctions.instance.compute(_countPages, (_raw.bytes, bytes));
    if (pages.$1 == 0 || pages.$1 != pages.$2) throw FileSystemException('PDF', path);
  }
}

(int, int) _countPages((Uint8List, Uint8List) job) => using((arena) {
  final lib = getPdfium(modulePath: Pdfrx.pdfiumModulePath);
  int count(Uint8List b) {
    final data = malloc<Uint8>(b.length)..asTypedList(b.length).setAll(0, b);
    try {
      final doc = lib.FPDF_LoadMemDocument64(data.cast(), b.length, nullptr);
      if (doc == nullptr) return 0;
      final n = lib.FPDF_GetPageCount(doc);
      lib.FPDF_CloseDocument(doc);
      return n;
    } finally {
      malloc.free(data);
    }
  }

  return (count(job.$1), count(job.$2));
});

typedef _Normal = ({Uint8List? bytes, bool locked, double longest, ({int page, double at}) preview});

/// Regrava o PDF na forma que [PdfRaw] entende e procura a página com a maior imagem.
_Normal _normalize(String path) => using((arena) {
  const none = (page: 1, at: 0.0);
  final lib = getPdfium(modulePath: Pdfrx.pdfiumModulePath);
  final name = path.toNativeUtf8(allocator: arena).cast<Char>();
  var doc = lib.FPDF_LoadDocument(name, nullptr);
  // No Windows o Dart pode zerar o "último erro" antes de ele ser lido; zero nunca é o motivo de uma falha.
  for (var i = 0; doc == nullptr; i++) {
    final error = lib.FPDF_GetLastError();
    if (error != 0 || i == 10) {
      return (bytes: null, locked: error == FPDF_ERR_PASSWORD, longest: 842, preview: none);
    }
    doc = lib.FPDF_LoadDocument(name, nullptr);
  }
  try {
    if (lib.FPDF_GetSecurityHandlerRevision(doc) >= 0) {
      return (bytes: null, locked: true, longest: 842, preview: none);
    }
    final l = arena<Float>(), b = arena<Float>(), r = arena<Float>(), t = arena<Float>();
    var longest = 0.0, area = 0.0, preview = none;
    // Num livro inteiro, as primeiras páginas bastam para escolher a prévia.
    for (var p = 0; p < min(60, lib.FPDF_GetPageCount(doc)); p++) {
      final page = lib.FPDF_LoadPage(doc, p);
      if (page == nullptr) continue;
      final width = lib.FPDF_GetPageWidthF(page), height = lib.FPDF_GetPageHeightF(page);
      longest = max(longest, max(width, height));
      for (var o = 0; o < lib.FPDFPage_CountObjects(page); o++) {
        final object = lib.FPDFPage_GetObject(page, o);
        if (lib.FPDFPageObj_GetType(object) != FPDF_PAGEOBJ_IMAGE) continue;
        if (lib.FPDFPageObj_GetBounds(object, l, b, r, t) == 0) continue;
        final size = (r.value - l.value) * (t.value - b.value) / max(1, width * height);
        if (size <= area + .01) continue;
        area = size;
        final turned = lib.FPDFPage_GetRotation(page) != 0;
        preview = (page: p + 1, at: turned ? .5 : (1 - (t.value + b.value) / 2 / height).clamp(0.0, 1.0).toDouble());
      }
      lib.FPDF_ClosePage(page);
    }
    return (bytes: savePdfium(lib, arena, doc, 2), locked: false, longest: longest, preview: preview);
  } finally {
    lib.FPDF_CloseDocument(doc);
  }
});

/// As imagens que dá para refazer sem mudar a aparência: JPEG ou pixels simples, em RGB ou cinza.
List<_Image> _findImages(PdfRaw raw) {
  final masks = <int>{
    for (final o in raw.objects.values)
      for (final k in const ['SMask', 'Mask']) ?PdfRaw.refOf(o.dict[k] ?? ''),
  };
  int? integer(String? v) => v == null ? null : int.tryParse(raw.resolve(v));
  final out = <_Image>[];
  for (final o in raw.objects.values) {
    final d = o.dict;
    if (!o.hasStream || d['Subtype'] != '/Image' || masks.contains(o.number)) continue;
    if (d['ImageMask'] == 'true' || d.containsKey('Decode')) continue;
    if ((d['Mask'] ?? '').startsWith('[')) continue; // cor transparente: o JPEG mudaria as cores
    if (raw.objects[PdfRaw.refOf(d['SMask'] ?? '')]?.dict.containsKey('Matte') ?? false) continue;
    final width = integer(d['Width']) ?? 0, height = integer(d['Height']) ?? 0;
    if (width < 1 || height < 1 || width * height > 120000000 || o.streamLength < 4096) continue;
    final colors = _colorsOf(raw, d['ColorSpace']);
    if (colors == null || integer(d['BitsPerComponent']) != 8) continue;
    final filter = raw.resolve(d['Filter'] ?? '').replaceAll(RegExp(r'[\[\]\s]'), '');
    if (filter == '/DCTDecode') {
      if (plainJpeg(raw.streamOf(o))?.colors != colors) continue;
      out.add((
        number: o.number,
        width: width,
        height: height,
        jpeg: true,
        colors: colors,
        predictor: 1,
        size: o.streamLength,
      ));
    } else if (filter == '/FlateDecode') {
      final parms = raw.resolve(d['DecodeParms'] ?? '');
      int parm(String name, int otherwise) =>
          int.tryParse(RegExp('/$name\\s+(\\d+)').firstMatch(parms)?[1] ?? '') ?? otherwise;
      final predictor = parm('Predictor', 1);
      if (predictor != 1 && predictor < 10) continue;
      if (predictor >= 10 && (parm('Columns', 1) != width || parm('Colors', 1) != colors)) continue;
      out.add((
        number: o.number,
        width: width,
        height: height,
        jpeg: false,
        colors: colors,
        predictor: predictor,
        size: o.streamLength,
      ));
    }
  }
  return out;
}

/// 3 (RGB) ou 1 (cinza); null para o que não é nenhum dos dois (CMYK, paleta, tinta especial).
int? _colorsOf(PdfRaw raw, String? space) {
  final s = raw.resolve(space ?? '').trim();
  if (s == '/DeviceRGB' || s.startsWith(RegExp(r'\[\s*/CalRGB'))) return 3;
  if (s == '/DeviceGray' || s.startsWith(RegExp(r'\[\s*/CalGray'))) return 1;
  final icc = RegExp(r'^\[\s*/ICCBased\s+(\d+)\s+\d+\s+R').firstMatch(s);
  if (icc == null) return null;
  return switch (raw.objects[int.parse(icc[1]!)]?.dict['N']) {
    '3' => 3,
    '1' => 1,
    _ => null,
  };
}

/// Pixels RGBA de uma imagem guardada sem perdas.
Uint8List _inflate(Uint8List data, _Image i) {
  final raw = Uint8List.fromList(zlib.decode(data));
  final row = i.width * i.colors, png = i.predictor >= 10, stride = row + (png ? 1 : 0);
  if (raw.length < stride * i.height) throw const FormatException('PDF');
  final out = Uint8List(i.width * i.height * 4);
  var previous = Uint8List(row);
  for (var y = 0, o = 0; y < i.height; y++) {
    final from = y * stride, line = Uint8List.sublistView(raw, from + (png ? 1 : 0), from + stride);
    if (png) {
      for (var x = 0; x < row; x++) {
        final a = x >= i.colors ? line[x - i.colors] : 0, b = previous[x];
        final c = x >= i.colors ? previous[x - i.colors] : 0;
        line[x] += switch (raw[from]) {
          1 => a,
          2 => b,
          3 => (a + b) >> 1,
          4 => _paeth(a, b, c),
          _ => 0,
        };
      }
      previous = line;
    }
    for (var x = 0; x < row; x += i.colors) {
      out[o++] = line[x];
      out[o++] = line[i.colors == 1 ? x : x + 1];
      out[o++] = line[i.colors == 1 ? x : x + 2];
      out[o++] = 255;
    }
  }
  return out;
}

int _paeth(int a, int b, int c) {
  final p = a + b - c, pa = (p - a).abs(), pb = (p - b).abs(), pc = (p - c).abs();
  return pa <= pb && pa <= pc
      ? a
      : pb <= pc
      ? b
      : c;
}

/// Desenha [source] em [width]×[height] e codifica. Fecha [source]. [exif] vai junto, sem a orientação já aplicada.
Future<Uint8List> _toJpeg(ui.ImageDescriptor source, int width, int height, int quality, {Uint8List? exifFrom}) async {
  final codec = await source.instantiateCodec(targetWidth: width, targetHeight: height);
  final image = (await codec.getNextFrame()).image;
  codec.dispose();
  source.dispose();
  final rgba = (await image.toByteData())!.buffer.asUint8List();
  final w = image.width, h = image.height;
  image.dispose();
  return Isolate.run(() {
    // Transparente vira branco (os pixels já vêm multiplicados pela opacidade).
    for (var i = 3; i < rgba.length; i += 4) {
      final gap = 255 - rgba[i];
      if (gap == 0) continue;
      rgba[i - 3] += gap;
      rgba[i - 2] += gap;
      rgba[i - 1] += gap;
    }
    final im = img.Image.fromBytes(width: w, height: h, bytes: rgba.buffer, numChannels: 4);
    if (exifFrom != null) {
      final exif = img.decodeJpgExif(exifFrom);
      if (exif != null) {
        exif.directories.remove('ifd1'); // a miniatura antiga
        exif.imageIfd.orientation = 1;
        im.exif = exif;
      }
    }
    return img.encodeJpg(im, quality: quality, chroma: img.JpegChroma.yuv420);
  });
}

/// Largura e altura de um JPEG, sem decodificar.
({int width, int height, int colors})? jpegSize(Uint8List b) {
  for (var i = 2; i + 9 < b.length && b[i] == 0xFF;) {
    final kind = b[i + 1], length = b[i + 2] << 8 | b[i + 3];
    if (kind >= 0xC0 && kind <= 0xCF && kind != 0xC4 && kind != 0xC8 && kind != 0xCC) {
      return (width: b[i + 7] << 8 | b[i + 8], height: b[i + 5] << 8 | b[i + 6], colors: b[i + 9]);
    }
    i += 2 + length;
  }
  return null;
}

/// O JPEG sem rotação do EXIF nem perfil de cor: dentro do PDF, quem manda nisso é o PDF. null se não for um JPEG comum.
({Uint8List bytes, int colors})? plainJpeg(Uint8List b) {
  if (b.length < 4 || b[0] != 0xFF || b[1] != 0xD8) return null;
  final size = jpegSize(b);
  if (size == null) return null;
  final out = BytesBuilder(copy: false)..add(const [0xFF, 0xD8]);
  for (var i = 2; i + 3 < b.length && b[i] == 0xFF;) {
    final kind = b[i + 1], end = i + 2 + (b[i + 2] << 8 | b[i + 3]);
    if (kind == 0xDA || end > b.length) {
      out.add(Uint8List.sublistView(b, i));
      break;
    }
    if (kind != 0xE1 && kind != 0xE2) out.add(Uint8List.sublistView(b, i, end));
    i = end;
  }
  return (bytes: out.takeBytes(), colors: size.colors);
}

/// Fotos que dá para reduzir (GIF ficaria parado; SVG é desenho).
const shrinkableExts = {'jpg', 'jpeg', 'png', 'webp', 'heic', 'heif', 'avif', 'bmp'};

/// A foto em JPEG no tamanho de [spec], com data e câmera. null se ela já é pequena e não vale a pena.
Future<Uint8List?> shrinkPhoto(String path, ShrinkSpec spec) async {
  final bytes = await File(path).readAsBytes();
  final source = await ui.ImageDescriptor.encoded(await ui.ImmutableBuffer.fromUint8List(bytes));
  final k = min(1.0, spec.side / max(source.width, source.height));
  final jpeg = await _toJpeg(
    source,
    max(1, (source.width * k).round()),
    max(1, (source.height * k).round()),
    spec.quality,
    exifFrom: const {'jpg', 'jpeg'}.contains(extensionOf(path)) ? bytes : null,
  );
  return _worthIt(jpeg.length, bytes.length) ? jpeg : null;
}
