import 'dart:convert';
import 'dart:typed_data';

/// Um objeto do arquivo: "7 0 obj … endobj".
class PdfRawObject {
  PdfRawObject(this.number, this.start, this.end, this.valueStart, this.dict, this.streamStart, this.streamLength);
  final int number, start, end, valueStart;

  /// Chave → trecho do valor, como está escrito. Vazio se não for dicionário.
  final Map<String, String> dict;
  final int streamStart, streamLength;

  bool get hasStream => streamStart >= 0;
}

/// Lê um PDF como o PDFium o grava (FPDF_SaveAsCopy inteiro: tabela xref clássica, um objeto depois do outro) e o
/// remonta trocando alguns objetos. Não serve para PDF de outra origem: passe pelo PDFium antes.
class PdfRaw {
  PdfRaw._(this.bytes, this.objects, this._xref);

  /// Lança [FormatException] se o arquivo não tiver a forma esperada.
  factory PdfRaw.parse(Uint8List bytes) {
    final tail = latin1.decode(Uint8List.sublistView(bytes, bytes.length > 64 ? bytes.length - 64 : 0));
    final at = RegExp(r'startxref\s+(\d+)\s+%%EOF\s*$').firstMatch(tail);
    if (at == null) throw const FormatException('startxref');
    final xref = int.parse(at[1]!), lex = _Lexer(bytes)..i = xref;
    if (lex.word() != 'xref') throw const FormatException('xref');
    final offsets = <int, int>{};
    for (;;) {
      final first = lex.word();
      if (first == 'trailer') break;
      final from = int.parse(first), count = int.parse(lex.word());
      for (var n = 0; n < count; n++) {
        final offset = int.parse(lex.word());
        lex.word();
        if (lex.word() == 'n') offsets[from + n] = offset;
      }
    }
    final raw = PdfRaw._(bytes, {}, xref);
    final order = offsets.entries.toList()..sort((a, b) => a.value.compareTo(b.value));
    for (final (k, e) in order.indexed) {
      raw.objects[e.key] = raw._object(e.key, e.value, k + 1 < order.length ? order[k + 1].value : xref, offsets);
    }
    return raw;
  }

  final Uint8List bytes;
  final Map<int, PdfRawObject> objects;
  final int _xref;

  PdfRawObject _object(int number, int start, int end, Map<int, int> offsets) {
    final lex = _Lexer(bytes)..i = start;
    if (int.parse(lex.word()) != number) throw const FormatException('obj');
    lex.word();
    if (lex.word() != 'obj') throw const FormatException('obj');
    lex.space();
    final valueStart = lex.i;
    final dict = lex.isDict ? lex.dict() : const <String, String>{};
    if (dict.isEmpty) return PdfRawObject(number, start, end, valueStart, dict, -1, 0);
    lex.space();
    if (!lex.startsWith('stream')) return PdfRawObject(number, start, end, valueStart, dict, -1, 0);
    lex.i += 6;
    if (bytes[lex.i] == 13) lex.i++;
    if (bytes[lex.i] == 10) lex.i++;
    final length = _length(dict['Length'] ?? '', offsets);
    if (length < 0 || lex.i + length > end) throw const FormatException('Length');
    return PdfRawObject(number, start, end, valueStart, dict, lex.i, length);
  }

  int _length(String value, Map<int, int> offsets) {
    final ref = refOf(value);
    if (ref == null) return int.tryParse(value) ?? -1;
    final offset = offsets[ref];
    if (offset == null) return -1;
    final lex = _Lexer(bytes)..i = offset;
    lex
      ..word()
      ..word()
      ..word();
    return int.tryParse(lex.word()) ?? -1;
  }

  /// Número do objeto em "12 0 R", ou null.
  static int? refOf(String value) {
    final m = RegExp(r'^(\d+)\s+\d+\s+R$').firstMatch(value);
    return m == null ? null : int.parse(m[1]!);
  }

  /// O valor escrito, seguindo "12 0 R" até o objeto.
  String resolve(String value) {
    final o = objects[refOf(value)];
    if (o == null) return value;
    final lex = _Lexer(bytes)..i = o.valueStart;
    lex.skip();
    return latin1.decode(Uint8List.sublistView(bytes, o.valueStart, lex.i));
  }

  Uint8List streamOf(PdfRawObject o) => Uint8List.sublistView(bytes, o.streamStart, o.streamStart + o.streamLength);

  /// O arquivo com os objetos de [changed] trocados (dicionário novo e conteúdo).
  Uint8List rebuild(Map<int, (Map<String, String> dict, Uint8List stream)> changed) {
    final out = BytesBuilder(copy: false), offsets = <int, int>{};
    final order = objects.values.toList()..sort((a, b) => a.start.compareTo(b.start));
    out.add(Uint8List.sublistView(bytes, 0, order.isEmpty ? _xref : order.first.start));
    for (final o in order) {
      offsets[o.number] = out.length;
      if (changed[o.number] case (final dict, final stream)?) {
        final entries = {...dict, 'Length': '${stream.length}'}.entries.map((e) => '/${e.key} ${e.value}').join();
        out
          ..add(latin1.encode('${o.number} 0 obj\r\n<<$entries>>stream\r\n'))
          ..add(stream)
          ..add(latin1.encode('\r\nendstream\r\nendobj\r\n'));
      } else {
        out.add(Uint8List.sublistView(bytes, o.start, o.end));
      }
    }
    final at = out.length;
    // A tabela, igual à original: só os endereços mudam.
    final lex = _Lexer(bytes)..i = _xref;
    lex.word();
    final table = StringBuffer('xref\r\n');
    for (;;) {
      lex.space();
      final mark = lex.i, first = lex.word();
      if (first == 'trailer') {
        lex.i = mark;
        break;
      }
      final from = int.parse(first), count = int.parse(lex.word());
      table.write('$from $count\r\n');
      for (var n = 0; n < count; n++) {
        final offset = lex.word(), generation = lex.word(), kind = lex.word();
        table.write('${kind == 'n' ? '${offsets[from + n]}'.padLeft(10, '0') : offset} $generation $kind\r\n');
      }
    }
    final trailer = lex.i;
    lex
      ..word()
      ..skip();
    out
      ..add(latin1.encode('$table'))
      ..add(Uint8List.sublistView(bytes, trailer, lex.i))
      ..add(latin1.encode('\r\nstartxref\r\n$at\r\n%%EOF\r\n'));
    return out.takeBytes();
  }
}

class _Lexer {
  _Lexer(this.b);
  final Uint8List b;
  int i = 0;

  static bool _isSpace(int c) => c == 32 || c == 10 || c == 13 || c == 9 || c == 12 || c == 0;
  static bool _isDelimiter(int c) =>
      c == 0x28 || c == 0x29 || c == 0x3C || c == 0x3E || c == 0x5B || c == 0x5D || c == 0x2F || c == 0x7B || c == 0x7D;

  void space() {
    while (i < b.length && _isSpace(b[i])) {
      i++;
    }
  }

  bool startsWith(String s) {
    if (i + s.length > b.length) return false;
    for (var k = 0; k < s.length; k++) {
      if (b[i + k] != s.codeUnitAt(k)) return false;
    }
    return true;
  }

  bool get isDict => startsWith('<<');

  /// Palavra ou número, sem contar os espaços em volta.
  String word() {
    space();
    final from = i;
    while (i < b.length && !_isSpace(b[i]) && !_isDelimiter(b[i])) {
      i++;
    }
    if (i == from) throw const FormatException('PDF');
    return String.fromCharCodes(b, from, i);
  }

  /// Passa por um valor inteiro: número, nome, texto, lista, dicionário ou referência.
  void skip() {
    space();
    if (i >= b.length) throw const FormatException('PDF');
    if (isDict) {
      dict();
      return;
    }
    switch (b[i]) {
      case 0x3C: // <hex>
        i = b.indexOf(0x3E, i) + 1;
        if (i == 0) throw const FormatException('PDF');
      case 0x28: // (texto)
        var depth = 0;
        do {
          if (i >= b.length) throw const FormatException('PDF');
          final c = b[i++];
          if (c == 0x5C) i++;
          if (c == 0x28) depth++;
          if (c == 0x29) depth--;
        } while (depth > 0);
      case 0x5B: // [lista]
        i++;
        for (space(); i < b.length && b[i] != 0x5D; space()) {
          skip();
        }
        i++;
      case 0x2F: // /nome
        i++;
        if (i < b.length && !_isSpace(b[i]) && !_isDelimiter(b[i])) word();
      default:
        final first = word();
        if (int.tryParse(first) == null) return;
        // "12 0 R" é um valor só.
        final mark = i;
        try {
          if (int.tryParse(word()) != null && word() == 'R') return;
        } on FormatException {
          // não era referência
        }
        i = mark;
    }
  }

  Map<String, String> dict() {
    final out = <String, String>{};
    i += 2;
    for (;;) {
      space();
      if (startsWith('>>')) {
        i += 2;
        return out;
      }
      if (i >= b.length || b[i] != 0x2F) throw const FormatException('PDF');
      i++;
      final key = word();
      space();
      final from = i;
      skip();
      out[key] = latin1.decode(Uint8List.sublistView(b, from, i));
    }
  }
}
