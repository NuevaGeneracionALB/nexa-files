import 'dart:async';
import 'dart:io';
import 'dart:ui' as ui;

import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';
import 'package:path_provider/path_provider.dart';
import 'package:pro_image_editor/pro_image_editor.dart';
import 'package:share_plus/share_plus.dart';

import '../../core/file_kinds.dart';
import '../../core/fs.dart';
import '../../core/photo_ai.dart';
import '../../core/stickers.dart';
import '../../l10n/l10n.dart';
import '../editors/image_editor_page.dart' show editorI18n;
import '../editors/photo_ai_page.dart' show preparePhotoModel;
import '../pdf/pdf_save_sheet.dart' show ChoiceCard;
import '../shrink/shrink_parts.dart' show ShrinkButtons;
import '../widgets/common.dart';
import '../widgets/error_text.dart';
import '../widgets/file_picker_page.dart';
import '../widgets/line_icon.dart';

/// Escolhe a foto e abre a figurinha.
Future<void> stickerFlow(BuildContext context) async {
  final picked = await pickFiles(context, FileKind.image, title: context.l10n.stickerPick);
  if (picked == null || picked.isEmpty || !context.mounted) return;
  await Navigator.of(context).push(MaterialPageRoute<void>(builder: (_) => StickerPage(path: picked.first)));
}

/// Figurinha a partir de uma foto: tira o fundo, põe texto, desenho ou emoji e entrega ao WhatsApp.
class StickerPage extends StatefulWidget {
  const StickerPage({super.key, required this.path});
  final String path;

  @override
  State<StickerPage> createState() => _StickerPageState();
}

class _StickerPageState extends State<StickerPage> {
  late String _path = widget.path;
  ui.Image? _photo, _cutout; // a foto e ela sem fundo
  final _steps = <ui.Image>[]; // a figurinha a cada passo; a última é a atual
  StickerCut _cut = StickerCut.outline;
  StickerStore? _store;
  StickerPack? _pack;
  String? _busy;
  double? _progress;
  bool _saved = false, _broken = false, _cancelled = false;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) => _begin());
  }

  @override
  void dispose() {
    _cancelled = true;
    _clear();
    super.dispose();
  }

  void _clear() {
    for (final i in [..._steps, _photo, _cutout]) {
      i?.dispose();
    }
    _steps.clear();
    _photo = _cutout = null;
  }

  Future<void> _begin() async {
    try {
      _store ??= await StickerStore.open();
      final packs = await _store!.packs();
      final photo = await decodePhoto(_path, 1536); // sobra para 512 e deixa o recorte rápido
      if (!mounted) return photo.dispose();
      setState(() {
        _pack = packs.lastOrNull;
        _photo = photo;
      });
    } on Object {
      if (mounted) setState(() => _broken = true);
      return;
    }
    await _apply(StickerCut.outline);
  }

  Future<void> _work(String label, Future<void> Function() work) async {
    if (_busy != null) return;
    setState(() => _busy = label);
    try {
      await work();
    } on Object catch (e) {
      debugPrint('figurinha: $e');
      if (mounted && !_cancelled) showSnack(context, context.l10n.stickerFailed(describeError(e)));
    } finally {
      if (mounted) {
        setState(() {
          _busy = null;
          _progress = null;
        });
      }
    }
  }

  void _push(ui.Image image) => setState(() {
    _steps.add(image);
    _saved = false;
  });

  /// Refaz a figurinha com outro recorte. Sem o modelo (não quis baixar ou falhou), fica a foto inteira.
  Future<void> _apply(StickerCut cut) => _work(context.l10n.photoAiWorking, () async {
    var use = cut;
    Object? failure;
    if (cut != StickerCut.whole && _cutout == null) {
      try {
        _cancelled = false;
        final ready = await preparePhotoModel(
          context,
          PhotoModel.cutout,
          cancelled: () => _cancelled,
          onDownload: () => setState(() => _busy = context.l10n.photoAiDownloading),
          onProgress: (p) {
            if (mounted) setState(() => _progress = p);
          },
        );
        if (!mounted) return;
        if (ready) {
          setState(() {
            _busy = context.l10n.photoAiWorking;
            _progress = null;
          });
          final cutout = await removeBackground(_photo!);
          if (!mounted) return cutout.dispose();
          _cutout = cutout;
        }
      } on Object catch (e) {
        failure = e;
      }
      if (_cutout == null) use = StickerCut.whole;
    }
    if (use != StickerCut.whole || _steps.isEmpty || cut == use) {
      final made = await stickerFrom(use == StickerCut.whole ? _photo! : _cutout!, use);
      if (!mounted) return made.dispose();
      _cut = use;
      _push(made);
    }
    if (failure != null && !_cancelled) throw failure;
  });

  Future<void> _pickCut() async {
    final l = context.l10n;
    final cut = await showModalBottomSheet<StickerCut>(
      context: context,
      isScrollControlled: true,
      builder: (context) => SafeArea(
        child: SingleChildScrollView(
          padding: const EdgeInsets.fromLTRB(16, 0, 16, 16),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            spacing: 10,
            children: [
              for (final (c, title, hint) in [
                (StickerCut.outline, l.stickerOutline, l.stickerOutlineHint),
                (StickerCut.plain, l.stickerPlain, l.stickerPlainHint),
                (StickerCut.whole, l.stickerWhole, l.stickerWholeHint),
              ])
                ChoiceCard(selected: c == _cut, title: title, subtitle: hint, onTap: () => Navigator.pop(context, c)),
              if (_steps.length > 1)
                Text(
                  l.stickerCutNote,
                  textAlign: TextAlign.center,
                  style: TextStyle(fontSize: 12.5, color: Theme.of(context).colorScheme.onSurfaceVariant),
                ),
            ],
          ),
        ),
      ),
    );
    if (cut != null && mounted) await _apply(cut);
  }

  Future<void> _edit(SubEditorMode mode) async {
    final png = await pngOf(_steps.last);
    if (!mounted) return;
    final bytes = await Navigator.of(context).push<Uint8List>(
      MaterialPageRoute(
        builder: (_) => _StickerEditor(png: png, mode: mode),
      ),
    );
    if (bytes == null || !mounted) return;
    await _work(context.l10n.photoAiWorking, () async {
      final codec = await ui.instantiateImageCodec(bytes);
      final ui.Image edited, image;
      try {
        edited = (await codec.getNextFrame()).image;
      } finally {
        codec.dispose();
      }
      // O editor apara o que é transparente: volta ao quadrado, sem esticar.
      try {
        image = await stickerFrom(edited, StickerCut.plain);
      } finally {
        edited.dispose();
      }
      if (!mounted) return image.dispose();
      _push(image);
    });
  }

  /// Guarda a figurinha atual no pacote, uma vez só.
  Future<void> _keep() async {
    if (_saved) return;
    final l = context.l10n;
    final image = _steps.last;
    final webp = await encodeSticker(await pngOf(image));
    final pack = await _store!.add(
      webp,
      tray: await pngOf(image, 96),
      nameOf: (n) => n == 1 ? l.stickerPackName : l.stickerPackNameN(n),
    );
    if (!mounted) return;
    setState(() {
      _pack = pack;
      _saved = true;
    });
  }

  Future<void> _toWhatsApp() => _work(context.l10n.stickerSaving, () async {
    await _keep();
    if (!mounted) return;
    final l = context.l10n;
    final pack = _pack!;
    final missing = packMin - pack.files.length;
    if (missing > 0) {
      return showSnack(context, l.stickerMissing(missing), action: (l.stickerNew, () => unawaited(_another())));
    }
    try {
      final done = await addToWhatsApp(pack);
      if (mounted && done) showSnack(context, l.stickerAdded);
    } on PlatformException catch (e) {
      if (!mounted) return;
      showSnack(context, e.code == 'no_whatsapp' ? l.statusNoWhatsApp : l.stickerFailed(e.message ?? e.code));
    }
  });

  Future<void> _another() async {
    if (_busy != null) return;
    final picked = await pickFiles(context, FileKind.image, title: context.l10n.stickerPick);
    if (picked == null || picked.isEmpty || !mounted) return;
    if (!_saved && _steps.isNotEmpty) {
      await _work(context.l10n.stickerSaving, _keep);
      if (!mounted || !_saved) return; // não guardou: não joga fora a que está na tela
    }
    setState(() {
      _clear();
      _path = picked.first;
      _saved = false;
    });
    await _begin();
  }

  Future<void> _share() => _work(context.l10n.stickerSaving, () async {
    final webp = await encodeSticker(await pngOf(_steps.last));
    final file = File(
      joinPath((await getTemporaryDirectory()).path, 'figurinha_${DateTime.now().millisecondsSinceEpoch}.webp'),
    );
    await file.writeAsBytes(webp, flush: true);
    await SharePlus.instance.share(ShareParams(files: [XFile(file.path, mimeType: 'image/webp')]));
  });

  Future<void> _remove(StickerPack pack, String file) async {
    final l = context.l10n;
    if (!await confirm(context, l.stickerRemoveTitle, l.stickerRemoveBody, destructive: true)) return;
    await _store!.remove(pack, file);
    final packs = await _store!.packs();
    if (mounted) setState(() => _pack = packs.lastOrNull);
  }

  @override
  Widget build(BuildContext context) {
    final l = context.l10n;
    final busy = _busy;
    final ready = _steps.isNotEmpty && busy == null;
    return PopScope(
      canPop: busy == null && (_saved || _steps.length < 2),
      onPopInvokedWithResult: (popped, _) async {
        if (popped) return;
        if (_busy != null) return setState(() => _cancelled = true);
        final leave = await confirm(context, l.stickerLeaveTitle, l.stickerLeaveBody, destructive: true);
        if (leave && context.mounted) Navigator.pop(context);
      },
      child: Scaffold(
        appBar: AppBar(
          title: Text(l.stickerTitle),
          actions: [
            IconButton(
              tooltip: l.timelineUndo,
              icon: const LineIcon(Icons.undo_rounded),
              onPressed: ready && _steps.length > 1
                  ? () => setState(() {
                      _steps.removeLast().dispose();
                      _saved = false;
                    })
                  : null,
            ),
          ],
        ),
        body: _broken
            ? EmptyState(icon: Icons.broken_image_rounded, title: l.timelineOpenFailed(baseName(_path)))
            : SafeArea(
                child: Center(
                  child: ConstrainedBox(
                    constraints: const BoxConstraints(maxWidth: 560),
                    child: Column(
                      children: [
                        Expanded(
                          child: ListView(
                            padding: const EdgeInsets.fromLTRB(16, 6, 16, 12),
                            children: [
                              _board(busy),
                              const SizedBox(height: 14),
                              Row(
                                children: [
                                  for (final (icon, label, act) in <(IconData, String, VoidCallback)>[
                                    (Icons.content_cut_rounded, l.stickerCut, _pickCut),
                                    (Icons.text_fields_rounded, l.stickerText, () => _edit(SubEditorMode.text)),
                                    (Icons.edit_rounded, l.stickerDraw, () => _edit(SubEditorMode.paint)),
                                    (Icons.emoji_emotions_rounded, 'Emoji', () => _edit(SubEditorMode.emoji)),
                                  ])
                                    Expanded(
                                      child: _Tool(icon: icon, label: label, onTap: ready ? act : null),
                                    ),
                                ],
                              ),
                              const SizedBox(height: 18),
                              _packRow(l, ready),
                            ],
                          ),
                        ),
                        ShrinkButtons(
                          onShare: ready ? _share : null,
                          onSave: ready ? _toWhatsApp : null,
                          saveIcon: Icons.chat_rounded,
                          saveLabel: 'WhatsApp',
                        ),
                      ],
                    ),
                  ),
                ),
              ),
      ),
    );
  }

  Widget _board(String? busy) => Center(
    child: ConstrainedBox(
      constraints: BoxConstraints(maxWidth: 340, maxHeight: MediaQuery.sizeOf(context).height * .45),
      child: AspectRatio(
        aspectRatio: 1,
        child: ClipRRect(
          borderRadius: BorderRadius.circular(26),
          child: CustomPaint(
            painter: const _Checks(),
            child: Stack(
              fit: StackFit.expand,
              children: [
                if (_steps.lastOrNull case final image?)
                  Semantics(
                    image: true,
                    label: context.l10n.stickerTitle,
                    child: RawImage(image: image),
                  ),
                if (busy != null || _steps.isEmpty)
                  ColoredBox(
                    color: Colors.black54,
                    child: Center(
                      child: Column(
                        mainAxisSize: MainAxisSize.min,
                        spacing: 14,
                        children: [
                          CircularProgressIndicator(value: _progress),
                          if (busy != null) Text(busy, style: const TextStyle(color: Colors.white)),
                          if (_progress != null)
                            TextButton(onPressed: () => _cancelled = true, child: Text(context.l10n.cancel)),
                        ],
                      ),
                    ),
                  ),
              ],
            ),
          ),
        ),
      ),
    ),
  );

  Widget _packRow(AppLocalizations l, bool ready) {
    final pack = _pack;
    final files = pack?.files ?? const <String>[];
    final scheme = Theme.of(context).colorScheme;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(
          '${pack?.name ?? l.stickerPackName} · ${l.stickerCount(files.length, packMax)}',
          style: const TextStyle(fontWeight: FontWeight.w600),
        ),
        const SizedBox(height: 10),
        SizedBox(
          height: 64,
          child: ListView(
            scrollDirection: Axis.horizontal,
            children: [
              Semantics(
                button: true,
                label: l.stickerNew,
                child: InkWell(
                  borderRadius: BorderRadius.circular(14),
                  onTap: ready ? _another : null,
                  child: Container(
                    width: 64,
                    decoration: BoxDecoration(
                      borderRadius: BorderRadius.circular(14),
                      border: Border.all(color: scheme.outline, width: 1.5),
                    ),
                    child: LineIcon(Icons.add_rounded, color: scheme.primary),
                  ),
                ),
              ),
              for (final f in files.reversed) // a mais nova ao lado do "+"
                Padding(
                  padding: const EdgeInsets.only(left: 10),
                  child: Tooltip(
                    message: l.stickerRemoveTitle,
                    triggerMode: TooltipTriggerMode.manual,
                    child: Material(
                      color: scheme.surfaceContainerHigh,
                      borderRadius: BorderRadius.circular(14),
                      clipBehavior: Clip.antiAlias,
                      child: InkWell(
                        onTap: ready ? () => _remove(pack!, f) : null,
                        child: Image.file(File(_store!.pathOf(pack!, f)), width: 64, height: 64, cacheWidth: 192),
                      ),
                    ),
                  ),
                ),
            ],
          ),
        ),
      ],
    );
  }
}

class _Tool extends StatelessWidget {
  const _Tool({required this.icon, required this.label, this.onTap});
  final IconData icon;
  final String label;
  final VoidCallback? onTap;

  @override
  Widget build(BuildContext context) => InkWell(
    borderRadius: BorderRadius.circular(14),
    onTap: onTap,
    child: Opacity(
      opacity: onTap == null ? .4 : 1,
      child: Padding(
        padding: const EdgeInsets.symmetric(vertical: 10),
        child: Column(
          spacing: 7,
          children: [
            LineIcon(icon, size: 23),
            Text(
              label,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: const TextStyle(fontSize: 12, fontWeight: FontWeight.w500),
            ),
          ],
        ),
      ),
    ),
  );
}

/// Xadrez discreto: mostra o que ficou transparente.
class _Checks extends CustomPainter {
  const _Checks();

  @override
  void paint(Canvas canvas, Size size) {
    canvas.drawRect(Offset.zero & size, Paint()..color = const Color(0xFF242424));
    const cell = 13.0;
    final light = Paint()..color = const Color(0xFF303030);
    for (var y = 0; y * cell < size.height; y++) {
      for (var x = y % 2; x * cell < size.width; x += 2) {
        canvas.drawRect(Offset(x * cell, y * cell) & const Size.square(cell), light);
      }
    }
  }

  @override
  bool shouldRepaint(_Checks old) => false;
}

/// O editor de fotos do app só com o que serve à figurinha, já aberto na ferramenta escolhida.
class _StickerEditor extends StatefulWidget {
  const _StickerEditor({required this.png, required this.mode});
  final Uint8List png;
  final SubEditorMode mode;

  @override
  State<_StickerEditor> createState() => _StickerEditorState();
}

class _StickerEditorState extends State<_StickerEditor> {
  final _key = GlobalKey<ProImageEditorState>();
  Uint8List? _result;

  void _open() {
    final editor = _key.currentState;
    if (editor == null) return;
    switch (widget.mode) {
      case SubEditorMode.paint:
        editor.openPaintEditor();
      case SubEditorMode.emoji:
        editor.openEmojiEditor();
      default:
        editor.openTextEditor();
    }
  }

  @override
  Widget build(BuildContext context) => ProImageEditor.memory(
    widget.png,
    key: _key,
    configs: ProImageEditorConfigs(
      i18n: editorI18n,
      mainEditor: const MainEditorConfigs(tools: [SubEditorMode.text, SubEditorMode.paint, SubEditorMode.emoji]),
      imageGeneration: const ImageGenerationConfigs(outputFormat: OutputFormat.png),
    ),
    callbacks: ProImageEditorCallbacks(
      mainEditorCallbacks: MainEditorCallbacks(onAfterViewInit: _open),
      onImageEditingComplete: (bytes) async => _result = bytes,
      onCloseEditor: (_) => Navigator.pop(context, _result),
    ),
  );
}
