import 'dart:convert';
import 'dart:ffi';
import 'dart:io';

import 'package:ffi/ffi.dart';
import 'package:flutter/foundation.dart';
import 'package:pdfium_dart/pdfium_dart.dart';
import 'package:pdfrx/pdfrx.dart';

import 'pdf_sign.dart' show savePdfium;
import 'pdf_tools.dart' show PreparedImage;

/// Uma folha na tela de organizar: a página de onde ela vem e quantos quartos de volta a pessoa deu.
class PdfSheet {
  const PdfSheet(this.id, this.page, [this.turns = 0]);
  final int id;
  final PdfPage page;
  final int turns;

  bool get _sideways => turns.isOdd;
  double get width => _sideways ? page.height : page.width;
  double get height => _sideways ? page.width : page.height;

  PdfPage get _turned => page.rotatedBy(PdfPageRotation.values[turns & 3]);
}

/// As páginas de um PDF sendo organizadas. Nada muda no arquivo até [build] ser salvo.
class PdfPages extends ChangeNotifier {
  PdfPages._(this.path, this._base, this._password, {required this.signed});

  /// Abre [path]. [askPassword] é chamado enquanto o PDF não abrir; null desiste (lança [PdfPasswordException]).
  static Future<PdfPages> open(String path, {PdfPasswordProvider? askPassword}) async {
    await pdfrxFlutterInitialize();
    String? password;
    final ask = askPassword == null ? null : () async => password = await askPassword();
    final base = Platform.isWindows
        // No Windows, arquivo aberto não pode ser trocado: trabalha com uma cópia na memória.
        ? await PdfDocument.openData(await File(path).readAsBytes(), passwordProvider: ask, sourceName: _source(path))
        : await PdfDocument.openFile(path, passwordProvider: ask);
    try {
      final signatures = await base.useNativeDocumentHandle(
        (h) => getPdfium(modulePath: Pdfrx.pdfiumModulePath).FPDF_GetSignatureCount(FPDF_DOCUMENT.fromAddress(h)),
      );
      final pages = PdfPages._(path, base, password, signed: signatures > 0);
      return pages.._sheets = [for (final p in base.pages) pages._sheet(p)];
    } catch (_) {
      await base.dispose();
      rethrow;
    }
  }

  static var _opened = 0;
  static String _source(String path) => 'organizar:${_opened++}:$path';

  final String path;

  /// Tem assinatura digital com certificado: qualquer mudança a invalida.
  final bool signed;

  final PdfDocument _base;
  final String? _password;
  final _others = <PdfDocument>[];

  List<PdfSheet> _sheets = const [];
  final _past = <List<PdfSheet>>[];
  final _selected = <int>{};
  Set<int> _dragged = const {};
  int _next = 0;

  List<PdfSheet> get sheets => _sheets;
  bool get canUndo => _past.isNotEmpty;
  bool get changed => _past.isNotEmpty;
  int get selectedCount => _selected.length;
  bool isSelected(PdfSheet s) => _selected.contains(s.id);
  bool isDragged(PdfSheet s) => _dragged.contains(s.id);

  PdfSheet _sheet(PdfPage page, [int turns = 0]) => PdfSheet(_next++, page, turns);

  void _set(List<PdfSheet> next) {
    _past.add(_sheets);
    _sheets = next;
    notifyListeners();
  }

  void toggle(PdfSheet s) {
    if (!_selected.remove(s.id)) _selected.add(s.id);
    notifyListeners();
  }

  /// Marca todas; se já estavam, desmarca.
  void toggleAll() {
    final all = _selected.length == _sheets.length;
    _selected.clear();
    if (!all) _selected.addAll(_sheets.map((s) => s.id));
    notifyListeners();
  }

  void clearSelection() {
    _selected.clear();
    notifyListeners();
  }

  void undo() {
    if (_past.isEmpty) return;
    _sheets = _past.removeLast();
    _selected.retainAll(_sheets.map((s) => s.id).toSet());
    notifyListeners();
  }

  void rotateSelected() =>
      _set([for (final s in _sheets) isSelected(s) ? PdfSheet(s.id, s.page, (s.turns + 1) & 3) : s]);

  void duplicateSelected() => _set([
    for (final s in _sheets) ...[s, if (isSelected(s)) _sheet(s.page, s.turns)],
  ]);

  /// false se não sobraria nenhuma página: um PDF não pode ficar vazio.
  bool removeSelected() {
    final left = [
      for (final s in _sheets)
        if (!isSelected(s)) s,
    ];
    if (left.isEmpty) return false;
    _selected.clear();
    _set(left);
    return true;
  }

  /// Começa a arrastar [s]; se ela está selecionada, as outras selecionadas vão junto.
  void startDrag(PdfSheet s) {
    _dragged = isSelected(s) ? {..._selected} : {s.id};
    _past.add(_sheets);
    notifyListeners();
  }

  /// As arrastadas passam para o lugar de [target].
  void dragOver(PdfSheet target) {
    if (_dragged.isEmpty || isDragged(target)) return;
    final moving = [
      for (final s in _sheets)
        if (isDragged(s)) s,
    ];
    final rest = [
      for (final s in _sheets)
        if (!isDragged(s)) s,
    ];
    final forward = _sheets.indexWhere(isDragged) < _sheets.indexOf(target);
    _sheets = rest..insertAll(rest.indexOf(target) + (forward ? 1 : 0), moving);
    notifyListeners();
  }

  void endDrag() {
    if (_dragged.isEmpty) return;
    _dragged = const {};
    if (_past.isNotEmpty && listEquals(_past.last, _sheets)) _past.removeLast(); // soltou onde estava
    notifyListeners();
  }

  /// Depois da última selecionada; sem seleção, no fim.
  int get _insertAt {
    final last = _sheets.lastIndexWhere(isSelected);
    return last < 0 ? _sheets.length : last + 1;
  }

  void _insert(List<PdfPage> pages) {
    final at = _insertAt;
    _selected.clear();
    _set([..._sheets.take(at), for (final p in pages) _sheet(p), ..._sheets.skip(at)]);
  }

  /// Páginas de outro PDF, que passa a ser cuidado por este objeto.
  void insertFrom(PdfDocument doc, Iterable<int> indexes) {
    _others.add(doc);
    _insert([for (final i in indexes) doc.pages[i]]);
  }

  Future<void> insertImages(List<PreparedImage> images) async {
    final pages = <PdfPage>[];
    for (final (jpeg, w, h) in images) {
      // Da largura do A4, na proporção da foto.
      final doc = await PdfDocument.createFromJpegData(
        jpeg,
        width: 595,
        height: 595 * h / w,
        sourceName: _source('foto'),
      );
      _others.add(doc);
      pages.add(doc.pages.first);
    }
    if (pages.isNotEmpty) _insert(pages);
  }

  /// Do tamanho da página vizinha.
  Future<void> insertBlank() async {
    final near = _sheets[_insertAt - 1];
    final doc = await PdfDocument.openData(blankPdf(near.width, near.height), sourceName: _source('branco'));
    _others.add(doc);
    _insert(doc.pages);
  }

  /// O PDF inteiro como está na tela. Parte do original, para manter marcadores e dados do documento.
  Future<Uint8List> build() async {
    final handles = <PdfDocument, int>{
      for (final d in {for (final s in _sheets) s.page.document, _base}) d: await d.useNativeDocumentHandle((h) => h),
    };
    // Direto no PDFium: o pdfrx (0.10.7) só reorganiza páginas vindas de outro documento.
    final out = await PdfrxEntryFunctions.instance.compute(_arrange, (
      path: path,
      password: _password,
      pages: _base.pages.length,
      sheets: [
        for (final s in _sheets)
          (
            source: handles[s.page.document]!,
            own: identical(s.page.document, _base),
            index: s.page.pageNumber - 1,
            rotation: (s.page.rotation.index + s.turns) & 3,
          ),
      ],
    ));
    return out ?? (throw FileSystemException('PDF', path));
  }

  /// Um PDF novo só com as selecionadas.
  Future<Uint8List> buildSelected() async {
    final doc = await PdfDocument.createNew(sourceName: _source('extrair'));
    try {
      doc.pages = [
        for (final s in _sheets)
          if (isSelected(s)) s._turned,
      ];
      return await doc.encodePdf();
    } finally {
      await doc.dispose();
    }
  }

  @override
  void dispose() {
    for (final d in [_base, ..._others]) {
      d.dispose();
    }
    super.dispose();
  }
}

typedef _Arrange = ({
  String path,
  String? password,
  int pages,
  List<({int source, bool own, int index, int rotation})> sheets,
});

Uint8List? _arrange(_Arrange job) => using((arena) {
  final lib = getPdfium(modulePath: Pdfrx.pdfiumModulePath);
  final password = job.password == null ? nullptr : job.password!.toNativeUtf8(allocator: arena).cast<Char>();
  final doc = lib.FPDF_LoadDocument(job.path.toNativeUtf8(allocator: arena).cast(), password);
  if (doc == nullptr) return null;
  try {
    // Trocado por outro app enquanto se organizava: os números das páginas não valem mais.
    if (lib.FPDF_GetPageCount(doc) != job.pages) return null;
    final places = <int>[]; // onde cada folha está em [doc] antes de ordenar
    final used = <int>{};
    var count = job.pages;
    final index = arena<Int>();
    for (final s in job.sheets) {
      if (s.own && used.add(s.index)) {
        places.add(s.index);
        continue;
      }
      index.value = s.index;
      if (lib.FPDF_ImportPagesByIndex(doc, FPDF_DOCUMENT.fromAddress(s.source), index, 1, count) == 0) return null;
      places.add(count++);
    }
    for (var i = job.pages - 1; i >= 0; i--) {
      if (used.contains(i)) continue;
      lib.FPDFPage_Delete(doc, i);
      count--;
      for (var k = 0; k < places.length; k++) {
        if (places[k] > i) places[k]--;
      }
    }
    final order = arena<Int>(count);
    for (final (i, p) in places.indexed) {
      order[i] = p;
    }
    if (lib.FPDF_MovePages(doc, order, count, 0) == 0) return null;
    for (final (i, s) in job.sheets.indexed) {
      final page = lib.FPDF_LoadPage(doc, i);
      if (page == nullptr) return null;
      if (lib.FPDFPage_GetRotation(page) != s.rotation) lib.FPDFPage_SetRotation(page, s.rotation);
      lib.FPDF_ClosePage(page);
    }
    return savePdfium(lib, arena, doc, 2);
  } finally {
    lib.FPDF_CloseDocument(doc);
  }
});

/// PDF de uma página em branco, medida em pontos.
Uint8List blankPdf(double width, double height) {
  final objects = [
    '<</Type/Catalog/Pages 2 0 R>>',
    '<</Type/Pages/Count 1/Kids[3 0 R]>>',
    '<</Type/Page/Parent 2 0 R/MediaBox[0 0 ${width.toStringAsFixed(2)} ${height.toStringAsFixed(2)}]/Resources<<>>>>',
  ];
  final out = StringBuffer('%PDF-1.7\n'), offsets = <int>[];
  for (final (i, o) in objects.indexed) {
    offsets.add(out.length);
    out.write('${i + 1} 0 obj\n$o\nendobj\n');
  }
  final xref = out.length;
  out.write('xref\n0 4\n0000000000 65535 f \n');
  for (final o in offsets) {
    out.write('${'$o'.padLeft(10, '0')} 00000 n \n');
  }
  out.write('trailer<</Size 4/Root 1 0 R>>\nstartxref\n$xref\n%%EOF\n');
  return latin1.encode(out.toString());
}
