import 'dart:async';
import 'dart:io';
import 'dart:math';

import 'package:material_ui/material_ui.dart';
import 'package:pdfrx/pdfrx.dart';

import '../../core/file_kinds.dart';
import '../../core/fs.dart';
import '../../core/pdf_pages.dart';
import '../../core/pdf_tools.dart';
import '../../l10n/l10n.dart';
import '../browser/entry_actions.dart' show runJobDialog;
import '../scan/scan_flow.dart' show scanForPages;
import '../scan/scan_pages_page.dart' show DashedBorder;
import '../widgets/common.dart';
import '../widgets/error_text.dart';
import '../widgets/file_picker_page.dart';
import '../widgets/line_icon.dart';
import 'pdf_save_sheet.dart';

/// Pede a senha de um PDF; null desiste.
Future<String?> askPdfPassword(BuildContext context) async => context.mounted
    ? promptText(
        context,
        context.l10n.viewerPdfProtected,
        label: context.l10n.viewerPassword,
        ok: context.l10n.open,
        obscure: true,
      )
    : null;

/// Organiza as páginas do PDF em [path]. Devolve o caminho salvo, ou null se não salvou.
/// [password]: a que já abriu o arquivo. [viewerOpen]: o leitor está com ele aberto por baixo.
Future<String?> organizePdfFlow(BuildContext context, String path, {String? password, bool viewerOpen = false}) async {
  final nav = Navigator.of(context), l = context.l10n;
  var known = password;
  final PdfPages pages;
  try {
    pages = await PdfPages.open(
      path,
      askPassword: () async {
        final p = known ?? await askPdfPassword(context);
        known = null;
        return p;
      },
    );
  } on PdfPasswordException {
    return null; // desistiu da senha
  } on Object catch (e) {
    if (context.mounted) showSnack(context, l.toolsPdfFailed(describeError(e)));
    return null;
  }
  try {
    if (!context.mounted) return null;
    if (pages.signed && !await confirm(context, l.pdfSignedTitle, l.pdfSignedMessage, ok: l.pdfSignedGo)) return null;
    return await nav.push<String>(
      MaterialPageRoute(
        builder: (_) => PdfPagesPage(pages: pages, canReplace: !(viewerOpen && Platform.isWindows)),
      ),
    );
  } finally {
    // As miniaturas ainda aparecem enquanto a tela sai.
    unawaited(Future.delayed(const Duration(seconds: 1), pages.dispose));
  }
}

/// Ordem, giro, apagar, duplicar, extrair e inserir páginas de um PDF.
class PdfPagesPage extends StatefulWidget {
  const PdfPagesPage({super.key, required this.pages, this.canReplace = true});
  final PdfPages pages;
  final bool canReplace;

  @override
  State<PdfPagesPage> createState() => _PdfPagesPageState();
}

class _PdfPagesPageState extends State<PdfPagesPage> {
  final _scroll = ScrollController();
  final _gridKey = GlobalKey();
  Timer? _edge;
  double _speed = 0;

  PdfPages get _pages => widget.pages;
  String get _stem => baseName(_pages.path).replaceAll(RegExp(r'\.pdf$', caseSensitive: false), '');

  @override
  void dispose() {
    _edge?.cancel();
    _scroll.dispose();
    super.dispose();
  }

  /// Perto da borda de cima ou de baixo, a lista rola enquanto se arrasta.
  void _dragAt(Offset global) {
    final box = _gridKey.currentContext?.findRenderObject() as RenderBox?;
    if (box == null) return;
    final y = box.globalToLocal(global).dy, zone = min(90.0, box.size.height / 4);
    _speed = y < zone
        ? -(1 - max(0, y) / zone)
        : y > box.size.height - zone
        ? 1 - max(0, box.size.height - y) / zone
        : 0;
    if (_speed == 0) {
      _edge?.cancel();
      _edge = null;
      return;
    }
    _edge ??= Timer.periodic(const Duration(milliseconds: 16), (_) {
      if (!_scroll.hasClients) return;
      final p = _scroll.position;
      _scroll.jumpTo((p.pixels + _speed * 14).clamp(p.minScrollExtent, p.maxScrollExtent));
    });
  }

  void _dragEnd() {
    _edge?.cancel();
    _edge = null;
    _pages.endDrag();
  }

  Future<void> _save() async {
    final saved = await showSavePdfSheet(
      context,
      path: _pages.path,
      name: context.l10n.pdfOrganizedName(_stem),
      build: _pages.build,
      canReplace: widget.canReplace,
    );
    if (saved != null && mounted) Navigator.pop(context, saved);
  }

  Future<void> _extract() async {
    final saved = await showSavePdfSheet(
      context,
      path: _pages.path,
      name: context.l10n.toolsPagesFileName(_stem).replaceAll('.pdf', ''),
      build: _pages.buildSelected,
      canReplace: false,
    );
    if (saved != null) _pages.clearSelection();
  }

  void _remove() {
    if (!_pages.removeSelected()) showSnack(context, context.l10n.pdfKeepOne);
  }

  Future<void> _insert() async {
    final l = context.l10n;
    Widget option(IconData icon, String title, String? hint, Future<void> Function() go) => ListTile(
      leading: LineIcon(icon),
      title: Text(title),
      subtitle: hint == null ? null : Text(hint),
      onTap: () => Navigator.pop(context, go),
    );
    final go = await showModalBottomSheet<Future<void> Function()>(
      context: context,
      isScrollControlled: true,
      builder: (_) => SafeArea(
        child: SingleChildScrollView(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            mainAxisSize: MainAxisSize.min,
            children: [
              Padding(
                padding: const EdgeInsets.fromLTRB(20, 0, 20, 8),
                child: Text(l.pdfInsert, style: const TextStyle(fontSize: 18, fontWeight: FontWeight.w700)),
              ),
              option(Icons.picture_as_pdf_rounded, l.pdfFromPdf, l.pdfFromPdfHint, _fromPdf),
              option(Icons.image_rounded, l.pdfFromPhotos, l.pdfFromPhotosHint, _fromPhotos),
              if (Platform.isAndroid)
                option(Icons.document_scanner_rounded, l.pdfFromScan, l.pdfFromScanHint, () async {
                  final images = await scanForPages(context);
                  if (images != null) await _pages.insertImages(images);
                }),
              option(Icons.insert_drive_file_outlined, l.pdfBlank, null, _pages.insertBlank),
            ],
          ),
        ),
      ),
    );
    if (go == null || !mounted) return;
    final before = {for (final s in _pages.sheets) s.id};
    try {
      await go();
    } on Object catch (e) {
      if (mounted) showSnack(context, l.toolsPdfFailed(describeError(e)));
    }
    // Sem aviso, que cobriria o Salvar: a lista vai até as páginas novas, e o ↶ desfaz.
    final at = _pages.sheets.indexWhere((s) => !before.contains(s.id));
    if (at < 0) return;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!_scroll.hasClients) return;
      final end = _scroll.position.maxScrollExtent, last = _pages.sheets.length - 1;
      _scroll
          .animateTo(end * at / max(1, last), duration: const Duration(milliseconds: 350), curve: Curves.easeOut)
          .then((_) {
            // Entrou no fim: a última linha aparece inteira.
            if (mounted && at + 3 > last) _scroll.jumpTo(_scroll.position.maxScrollExtent);
          });
    });
  }

  Future<void> _fromPdf() async {
    final l = context.l10n, nav = Navigator.of(context);
    final picked = await pickFiles(context, FileKind.document, exts: const {'pdf'}, title: l.pdfFromPdf);
    if (picked == null || !mounted) return;
    final PdfDocument doc;
    try {
      doc = await PdfDocument.openFile(picked.first, passwordProvider: () => askPdfPassword(context));
    } on PdfPasswordException {
      return;
    }
    final chosen = doc.pages.length == 1
        ? const [0]
        : await nav.push<List<int>>(MaterialPageRoute(builder: (_) => PdfPickPagesPage(doc: doc)));
    if (chosen == null || !mounted) {
      unawaited(Future.delayed(const Duration(seconds: 1), doc.dispose));
      return;
    }
    _pages.insertFrom(doc, chosen);
  }

  Future<void> _fromPhotos() async {
    final l = context.l10n;
    final picked = await pickFiles(context, FileKind.image, multiple: true, title: l.homePickImagesInOrder);
    if (picked == null || picked.isEmpty || !mounted) return;
    final job = prepareImagesJob(picked, (_) {});
    if (await runJobDialog(context, l.toolsPreparingImages, job)) await _pages.insertImages(await job.result);
  }

  @override
  Widget build(BuildContext context) {
    final l = context.l10n, scheme = Theme.of(context).colorScheme;
    return ListenableBuilder(
      listenable: _pages,
      builder: (context, _) {
        final sheets = _pages.sheets, selected = _pages.selectedCount;
        return PopScope(
          canPop: selected == 0 && !_pages.changed,
          onPopInvokedWithResult: (didPop, _) async {
            if (didPop) return;
            if (selected > 0) return _pages.clearSelection();
            final nav = Navigator.of(context);
            if (await confirm(context, l.pdfDiscardTitle, l.pdfDiscardMessage, ok: l.pdfDiscard, destructive: true)) {
              nav.pop();
            }
          },
          child: Scaffold(
            appBar: selected > 0
                ? AppBar(
                    leading: IconButton(
                      tooltip: l.cancel,
                      icon: const LineIcon(Icons.close_rounded),
                      onPressed: _pages.clearSelection,
                    ),
                    title: Text(l.pdfSelected(selected)),
                    actions: [TextButton(onPressed: _pages.toggleAll, child: Text(l.pdfSelectAll))],
                  )
                : AppBar(
                    title: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          baseName(_pages.path),
                          style: const TextStyle(fontSize: 18),
                          overflow: TextOverflow.ellipsis,
                        ),
                        Text(
                          l.scanPagesCount(sheets.length),
                          style: TextStyle(fontSize: 12.5, fontWeight: FontWeight.w400, color: scheme.onSurfaceVariant),
                        ),
                      ],
                    ),
                    actions: [
                      IconButton(
                        tooltip: l.viewerUndo,
                        icon: const LineIcon(Icons.undo_rounded),
                        onPressed: _pages.canUndo ? _pages.undo : null,
                      ),
                      const SizedBox(width: 4),
                    ],
                  ),
            body: SafeArea(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  Padding(
                    padding: const EdgeInsets.fromLTRB(18, 0, 18, 8),
                    child: Text(l.pdfPagesHint, style: TextStyle(fontSize: 13, color: scheme.onSurfaceVariant)),
                  ),
                  Expanded(
                    child: Stack(
                      key: _gridKey,
                      children: [
                        Positioned.fill(
                          child: GridView.custom(
                            controller: _scroll,
                            padding: const EdgeInsets.fromLTRB(18, 4, 18, 90),
                            gridDelegate: _pagesGrid(context),
                            childrenDelegate: SliverChildBuilderDelegate(
                              (_, i) => _SheetTile(
                                key: ValueKey(sheets[i].id),
                                pages: _pages,
                                sheet: sheets[i],
                                index: i,
                                onDrag: _dragAt,
                                onDragEnd: _dragEnd,
                              ),
                              childCount: sheets.length,
                              findChildIndexCallback: (key) {
                                final i = sheets.indexWhere((s) => s.id == (key as ValueKey<int>).value);
                                return i < 0 ? null : i;
                              },
                            ),
                          ),
                        ),
                        Positioned(
                          right: 18,
                          bottom: 14,
                          child: FloatingActionButton(
                            tooltip: l.pdfInsert,
                            onPressed: _insert,
                            child: const LineIcon(Icons.add_rounded, size: 26),
                          ),
                        ),
                      ],
                    ),
                  ),
                  Padding(
                    padding: const EdgeInsets.fromLTRB(16, 4, 16, 16),
                    child: selected > 0
                        ? _Actions([
                            (Icons.rotate_right_rounded, l.pdfRotate, _pages.rotateSelected, false),
                            (Icons.file_upload_outlined, l.pdfExtract, _extract, false),
                            (Icons.copy_rounded, l.pdfDuplicate, _pages.duplicateSelected, false),
                            (Icons.delete_outline_rounded, l.pdfRemove, _remove, true),
                          ])
                        : FilledButton.icon(
                            style: FilledButton.styleFrom(minimumSize: const Size.fromHeight(52)),
                            onPressed: _pages.changed ? _save : null,
                            icon: const LineIcon(Icons.check_rounded, size: 20),
                            label: Text(l.save),
                          ),
                  ),
                ],
              ),
            ),
          ),
        );
      },
    );
  }
}

SliverGridDelegate _pagesGrid(BuildContext context) => SliverGridDelegateWithMaxCrossAxisExtent(
  maxCrossAxisExtent: MediaQuery.sizeOf(context).width < 600 ? 132 : 180,
  mainAxisSpacing: 12,
  crossAxisSpacing: 12,
  childAspectRatio: .62,
);

class _Actions extends StatelessWidget {
  const _Actions(this.items);
  final List<(IconData, String, VoidCallback, bool)> items;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return Center(
      heightFactor: 1,
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 520),
        child: Material(
          color: scheme.surfaceContainerHigh,
          clipBehavior: Clip.antiAlias,
          shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(28),
            side: BorderSide(color: scheme.outlineVariant),
          ),
          child: Row(
            children: [
              for (final (icon, label, go, danger) in items)
                Expanded(
                  child: InkWell(
                    onTap: go,
                    child: Padding(
                      padding: const EdgeInsets.symmetric(vertical: 12),
                      child: Column(
                        mainAxisSize: MainAxisSize.min,
                        spacing: 5,
                        children: [
                          LineIcon(icon, size: 23, color: danger ? scheme.error : null),
                          Text(
                            label,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(
                              fontSize: 12,
                              fontWeight: FontWeight.w500,
                              color: danger ? scheme.error : null,
                            ),
                          ),
                        ],
                      ),
                    ),
                  ),
                ),
            ],
          ),
        ),
      ),
    );
  }
}

/// A folha com o número embaixo; marcada, ganha borda e o sinal de certo.
class _SheetCard extends StatelessWidget {
  const _SheetCard({
    required this.document,
    required this.page,
    required this.label,
    this.turns = 0,
    this.selected = false,
    this.lifted = false,
    this.count = 1,
    this.onTap,
  });
  final PdfDocument document;
  final int page, turns, count;
  final String label;
  final bool selected, lifted;
  final VoidCallback? onTap;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme, on = selected || lifted;
    return Material(
      color: on ? scheme.primaryContainer : scheme.surfaceContainerHigh,
      elevation: lifted ? 12 : 0,
      clipBehavior: Clip.antiAlias,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(14),
        side: BorderSide(color: on ? scheme.primary : scheme.outlineVariant, width: on ? 2 : 1),
      ),
      child: InkWell(
        onTap: onTap,
        child: Stack(
          children: [
            Column(
              children: [
                Expanded(
                  child: Padding(
                    padding: const EdgeInsets.fromLTRB(8, 8, 8, 0),
                    child: Center(
                      child: RotatedBox(
                        quarterTurns: turns,
                        child: ExcludeSemantics(
                          child: PdfPageView(
                            document: document,
                            pageNumber: page,
                            decoration: const BoxDecoration(color: Colors.white),
                          ),
                        ),
                      ),
                    ),
                  ),
                ),
                SizedBox(
                  height: 30,
                  child: Center(
                    child: Text(
                      label,
                      style: TextStyle(
                        fontSize: 12.5,
                        fontWeight: FontWeight.w600,
                        color: on ? scheme.primary : scheme.onSurfaceVariant,
                      ),
                    ),
                  ),
                ),
              ],
            ),
            if (selected || count > 1)
              Positioned(
                right: 6,
                top: 6,
                child: Container(
                  width: 24,
                  height: 24,
                  alignment: Alignment.center,
                  decoration: BoxDecoration(color: scheme.primary, borderRadius: BorderRadius.circular(8)),
                  child: count > 1
                      ? Text(
                          '$count',
                          style: TextStyle(fontSize: 12.5, fontWeight: FontWeight.w700, color: scheme.onPrimary),
                        )
                      : LineIcon(Icons.check_rounded, size: 17, color: scheme.onPrimary),
                ),
              ),
          ],
        ),
      ),
    );
  }
}

class _SheetTile extends StatefulWidget {
  const _SheetTile({
    super.key,
    required this.pages,
    required this.sheet,
    required this.index,
    required this.onDrag,
    required this.onDragEnd,
  });
  final PdfPages pages;
  final PdfSheet sheet;
  final int index;
  final void Function(Offset global) onDrag;
  final VoidCallback onDragEnd;

  @override
  State<_SheetTile> createState() => _SheetTileState();
}

class _SheetTileState extends State<_SheetTile> with AutomaticKeepAliveClientMixin {
  bool _dragging = false;

  // Rolando a lista durante o arrasto, a folha sai da tela; sem isto o arrasto terminaria sem aviso.
  @override
  bool get wantKeepAlive => _dragging;

  void _start() {
    _dragging = true;
    updateKeepAlive();
    widget.pages.startDrag(widget.sheet);
  }

  void _end(DraggableDetails _) {
    _dragging = false;
    updateKeepAlive();
    widget.onDragEnd();
  }

  @override
  Widget build(BuildContext context) {
    super.build(context);
    final pages = widget.pages, sheet = widget.sheet;
    final scheme = Theme.of(context).colorScheme, selected = pages.isSelected(sheet);
    Widget card({bool lifted = false}) => _SheetCard(
      document: sheet.page.document,
      page: sheet.page.pageNumber,
      turns: sheet.turns,
      label: '${widget.index + 1}',
      selected: selected && !lifted,
      lifted: lifted,
      count: lifted && selected ? pages.selectedCount : 1,
      onTap: () => pages.toggle(sheet),
    );
    final gap = CustomPaint(
      painter: DashedBorder(scheme.primary),
      child: DecoratedBox(
        decoration: BoxDecoration(
          color: scheme.primaryContainer.withValues(alpha: .35),
          borderRadius: BorderRadius.circular(16),
        ),
        child: const SizedBox.expand(),
      ),
    );
    return Semantics(
      label: context.l10n.scanPageOf(widget.index + 1, pages.sheets.length),
      button: true,
      selected: selected,
      child: LayoutBuilder(
        builder: (_, box) {
          final size = box.biggest;
          Widget lifted() => Transform.rotate(
            angle: -.05,
            child: SizedBox.fromSize(size: size, child: card(lifted: true)),
          );
          final child = pages.isDragged(sheet) ? gap : card();
          return DragTarget<PdfSheet>(
            onWillAcceptWithDetails: (_) {
              pages.dragOver(sheet);
              return true;
            },
            builder: (_, _, _) => Platform.isAndroid
                ? LongPressDraggable<PdfSheet>(
                    data: sheet,
                    delay: const Duration(milliseconds: 300),
                    feedback: lifted(),
                    onDragStarted: _start,
                    onDragUpdate: (d) => widget.onDrag(d.globalPosition),
                    onDragEnd: _end,
                    child: child,
                  )
                : Draggable<PdfSheet>(
                    data: sheet,
                    feedback: lifted(),
                    onDragStarted: _start,
                    onDragUpdate: (d) => widget.onDrag(d.globalPosition),
                    onDragEnd: _end,
                    child: child,
                  ),
          );
        },
      ),
    );
  }
}

/// Escolhe quais páginas de outro PDF entram. Começa com todas.
class PdfPickPagesPage extends StatefulWidget {
  const PdfPickPagesPage({super.key, required this.doc});
  final PdfDocument doc;

  @override
  State<PdfPickPagesPage> createState() => _PdfPickPagesPageState();
}

class _PdfPickPagesPageState extends State<PdfPickPagesPage> {
  late final int _count = widget.doc.pages.length;
  late final _on = {for (var i = 0; i < _count; i++) i};

  @override
  Widget build(BuildContext context) {
    final l = context.l10n;
    return Scaffold(
      appBar: AppBar(
        title: Text(l.pdfPickPages),
        actions: [
          TextButton(
            onPressed: () => setState(() {
              final all = _on.length == _count;
              _on.clear();
              if (!all) _on.addAll([for (var i = 0; i < _count; i++) i]);
            }),
            child: Text(l.pdfSelectAll),
          ),
        ],
      ),
      body: SafeArea(
        child: Column(
          children: [
            Expanded(
              child: GridView.builder(
                padding: const EdgeInsets.fromLTRB(18, 4, 18, 16),
                gridDelegate: _pagesGrid(context),
                itemCount: _count,
                itemBuilder: (_, i) => _SheetCard(
                  document: widget.doc,
                  page: i + 1,
                  label: '${i + 1}',
                  selected: _on.contains(i),
                  onTap: () => setState(() => _on.remove(i) || _on.add(i)),
                ),
              ),
            ),
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 4, 16, 16),
              child: FilledButton(
                style: FilledButton.styleFrom(minimumSize: const Size.fromHeight(52)),
                onPressed: _on.isEmpty ? null : () => Navigator.pop(context, _on.toList()..sort()),
                child: Text(l.pdfInsertCount(_on.length)),
              ),
            ),
          ],
        ),
      ),
    );
  }
}
