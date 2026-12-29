import 'dart:async';
import 'dart:io';

import 'package:material_ui/material_ui.dart';
import 'package:pdfrx/pdfrx.dart';
import 'package:share_plus/share_plus.dart';

import '../../core/app_state.dart';
import '../../core/format.dart';
import '../../core/fs.dart';
import '../../core/jobs.dart';
import '../../core/platform_bridge.dart';
import '../../core/shrink.dart';
import '../../l10n/l10n.dart';
import '../pdf/pdf_save_sheet.dart' show announceChange, savePlaceFor;
import '../widgets/common.dart';
import '../widgets/error_text.dart';
import 'shrink_parts.dart';

const _mb = 1024 * 1024;

/// "5 MB", como no botão, e não "5,0 MB".
String _limitText(int bytes) => bytes % _mb == 0 ? '${bytes ~/ _mb} MB' : formatBytes(bytes);

/// Reduz um PDF, por nível ou para caber num limite. Sempre salva uma cópia.
class ShrinkPdfPage extends StatefulWidget {
  const ShrinkPdfPage({super.key, required this.path});
  final String path;

  @override
  State<ShrinkPdfPage> createState() => _ShrinkPdfPageState();
}

class _ShrinkPdfPageState extends State<ShrinkPdfPage> {
  PdfShrinker? _pdf;
  PdfDocument? _before, _after;
  Object? _error;
  ShrinkLevel? _level = ShrinkLevel.medium;
  int? _limit; // em bytes
  ShrinkResult? _result;
  ShrinkRun? _run;
  double _progress = 0;
  bool _saving = false;

  @override
  void initState() {
    super.initState();
    _open();
  }

  @override
  void dispose() {
    _run?.cancel();
    _drop([_before, _after]);
    super.dispose();
  }

  /// A prévia ainda está na tela por alguns quadros.
  static void _drop(List<PdfDocument?> docs) => Timer(const Duration(seconds: 1), () {
    for (final d in docs) {
      d?.dispose();
    }
  });

  Future<void> _open() async {
    try {
      final pdf = await PdfShrinker.open(widget.path);
      final before = await PdfDocument.openFile(widget.path);
      if (!mounted) return _drop([before]);
      setState(() {
        _pdf = pdf;
        _before = before;
      });
      await _start();
    } on Object catch (e) {
      if (mounted) setState(() => _error = e);
    }
  }

  Future<void> _start() async {
    _run?.cancel();
    final run = _run = ShrinkRun(), pdf = _pdf!;
    setState(() {
      _result = null;
      _progress = 0;
    });
    void progress(double v) {
      if (mounted && _run == run) setState(() => _progress = v);
    }

    try {
      final limit = _limit;
      final r = limit != null
          ? await pdf.fit(limit, run: run, onProgress: progress)
          : await pdf.shrink(_level!.pdf, run: run, onProgress: progress);
      final after = await PdfDocument.openData(r.bytes, sourceName: 'reduzido:${identityHashCode(r)}');
      if (!mounted || _run != run) return _drop([after]);
      _drop([_after]);
      setState(() {
        _result = r;
        _after = after;
      });
    } on JobCancelled {
      return;
    } on Object catch (e) {
      if (mounted && _run == run) setState(() => _error = e);
    }
  }

  void _setLevel(ShrinkLevel v) {
    _level = v;
    _limit = null;
    _start();
  }

  void _setLimit(int bytes) {
    _level = null;
    _limit = bytes;
    _start();
  }

  Future<void> _otherLimit() async {
    final l = context.l10n;
    double? parse(String t) => double.tryParse(t.trim().replaceAll(',', '.'));
    final text = await promptText(
      context,
      l.shrinkFit,
      label: l.shrinkFitLabel,
      validate: (t) => (parse(t) ?? 0) <= 0 ? l.shrinkFitInvalid : null,
    );
    if (text != null && mounted) _setLimit((parse(text)! * _mb).round());
  }

  String get _name {
    final stem = baseName(widget.path).replaceAll(RegExp(r'\.pdf$', caseSensitive: false), '');
    return '${context.l10n.shrinkFileName(stem)}.pdf';
  }

  Future<void> _finish(Future<void> Function() work) async {
    setState(() => _saving = true);
    try {
      await work();
    } on Object catch (e) {
      if (mounted) showSnack(context, context.l10n.toolsPdfFailed(describeError(e)));
    } finally {
      if (mounted) setState(() => _saving = false);
    }
  }

  Future<void> _save() => _finish(() async {
    final l = context.l10n, nav = Navigator.of(context), messenger = ScaffoldMessenger.of(context), name = _name;
    final dir = savePlaceFor(widget.path);
    await Directory(dir).create(recursive: true);
    final out = await uniquePath(dir, name);
    await writeAtomic(out, _result!.bytes);
    announceChange(out);
    messenger.showSnackBar(SnackBar(content: Text(l.scanSavedTo(AppState.instance.friendlyPath(out)))));
    nav.pop(out);
  });

  Future<void> _share() => _finish(() async {
    final name = _name, dir = Directory(joinPath((await appTempDir()).path, 'pdf-enviar'));
    if (await dir.exists()) await dir.delete(recursive: true);
    await dir.create(recursive: true);
    final file = joinPath(dir.path, name);
    await File(file).writeAsBytes(_result!.bytes);
    await SharePlus.instance.share(ShareParams(files: [XFile(file)]));
  });

  Widget _page(PdfDocument doc) {
    final preview = _pdf!.preview;
    return LayoutBuilder(
      builder: (_, box) {
        final page = doc.pages[preview.page.clamp(1, doc.pages.length) - 1];
        final height = box.maxWidth * page.height / page.width;
        return ClipRect(
          child: OverflowBox(
            minHeight: height,
            maxHeight: height,
            alignment: Alignment(0, height <= box.maxHeight ? 0 : preview.at * 2 - 1),
            child: PdfPageView(
              document: doc,
              pageNumber: page.pageNumber,
              decoration: const BoxDecoration(color: Colors.white),
            ),
          ),
        );
      },
    );
  }

  @override
  Widget build(BuildContext context) {
    final l = context.l10n, pdf = _pdf, before = _before, r = _result, limit = _limit;
    final title = shrinkTitle(
      context,
      l.shrinkTool,
      [baseName(widget.path), if (before != null) l.scanPagesCount(before.pages.length)].join(' · '),
    );
    if (_error case final e?) {
      return Scaffold(
        appBar: AppBar(title: title),
        body: e is PdfLockedException
            ? EmptyState(icon: Icons.lock_rounded, title: l.shrinkLocked, message: l.shrinkLockedHint)
            : EmptyState(icon: Icons.picture_as_pdf_rounded, title: l.viewerPdfOpenError, message: describeError(e)),
      );
    }
    if (pdf == null || before == null) {
      return Scaffold(
        appBar: AppBar(title: title),
        body: const Center(child: CircularProgressIndicator()),
      );
    }
    final fits = r != null && limit != null && r.after <= limit;
    final can = r != null && r.worthIt && !_saving;
    return Scaffold(
      appBar: AppBar(title: title),
      body: ShrinkBody(
        buttons: ShrinkButtons(onShare: can ? _share : null, onSave: can ? _save : null),
        children: [
          ShrinkSizes(
            before: pdf.before,
            after: r?.after,
            progress: _progress,
            good: r != null && r.worthIt && (limit == null || fits),
            note: r == null
                ? null
                : !r.worthIt
                ? l.shrinkSmall
                : fits
                ? l.shrinkFits(_limitText(limit))
                : limit != null
                ? l.shrinkSmallest(_limitText(limit))
                : l.shrinkPercent(r.percent),
          ),
          BeforeAfter(before: _page(before), after: _after == null || r == null ? null : _page(_after!)),
          ShrinkLevels(value: _level, onChanged: _setLevel),
          Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(l.shrinkFit, style: const TextStyle(fontWeight: FontWeight.w600)),
              const SizedBox(height: 9),
              Wrap(
                spacing: 7,
                runSpacing: 7,
                children: [
                  for (final n in const [1, 2, 5, 10])
                    ChoiceChip(
                      showCheckmark: false,
                      label: Text('$n MB'),
                      selected: limit == n * _mb,
                      // Já cabe: não há o que fazer.
                      onSelected: pdf.before <= n * _mb ? null : (_) => _setLimit(n * _mb),
                    ),
                  ChoiceChip(
                    showCheckmark: false,
                    tooltip: l.shrinkFitOther,
                    label: Text(
                      limit == null || const [1, 2, 5, 10].any((n) => limit == n * _mb) ? '…' : _limitText(limit),
                    ),
                    selected: limit != null && !const [1, 2, 5, 10].any((n) => limit == n * _mb),
                    onSelected: (_) => _otherLimit(),
                  ),
                ],
              ),
            ],
          ),
        ],
      ),
    );
  }
}
