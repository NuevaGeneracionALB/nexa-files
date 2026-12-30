import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:material_ui/material_ui.dart';

import '../../core/app_state.dart';
import '../../core/apps.dart';
import '../../core/format.dart';
import '../../core/fs.dart';
import '../../core/thumbs.dart';
import '../../core/whatsapp.dart';
import '../../l10n/l10n.dart';
import '../browser/entry_actions.dart' show shareEntries;
import '../home/hub_tools.dart' show primaryRoot;
import '../pdf/pdf_save_sheet.dart' show announceChange;
import '../shell.dart';
import '../shrink/shrink_parts.dart' show ShrinkButtons;
import '../widgets/common.dart';
import '../widgets/drag_select.dart';
import '../widgets/error_text.dart';
import '../widgets/line_icon.dart';
import 'status_viewer.dart';
import 'whatsapp_clean_page.dart';

/// Onde ficam os status salvos: numa pasta da galeria.
String statusFolder(AppLocalizations l) => joinPath(joinPath(primaryRoot(), 'Pictures'), l.statusFolderName);

/// Salva [items] e avisa a galeria. Devolve quantos eram novos; erros viram aviso e null.
Future<int?> saveStatusFlow(BuildContext context, List<StatusItem> items) async {
  final l = context.l10n;
  final messenger = ScaffoldMessenger.of(context);
  final nav = Navigator.of(context);
  final dir = statusFolder(l);
  try {
    final saved = await saveStatuses(items, dir);
    saved.forEach(announceChange);
    messenger
      ..hideCurrentSnackBar()
      ..showSnackBar(
        SnackBar(
          content: Text(saved.isEmpty ? l.statusAlreadySaved : l.statusSaved(saved.length)),
          persist: false,
          action: SnackBarAction(
            label: l.statusOpenFolder,
            onPressed: () {
              nav.popUntil((r) => r.isFirst);
              Nav.instance.openPlace(dir);
            },
          ),
        ),
      );
    return saved.length;
  } on Object catch (e) {
    if (context.mounted) showSnack(context, l.statusSaveFailed(describeError(e)));
    return null;
  }
}

Future<void> shareStatuses(BuildContext context, List<StatusItem> items) async {
  final entries = [for (final i in items) ?await statEntry(i.path)];
  if (context.mounted) await shareEntries(entries, context: context);
}

enum _Show { all, photos, videos, business }

/// Status do WhatsApp já vistos: ver, compartilhar e guardar antes que sumam.
class StatusPage extends StatefulWidget {
  const StatusPage({super.key, @visibleForTesting this.roots});
  final List<String>? roots;

  @override
  State<StatusPage> createState() => _StatusPageState();
}

class _StatusPageState extends State<StatusPage> with WidgetsBindingObserver {
  List<StatusItem>? _all;
  Set<String> _saved = {}, _picked = {};
  _Show _show = _Show.all;
  bool _busy = false;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (_all == null) unawaited(_load());
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    super.dispose();
  }

  // Foi ao WhatsApp ver mais status e voltou.
  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) unawaited(_load());
  }

  Future<void> _load() async {
    final dir = statusFolder(context.l10n);
    final all = await readStatuses(widget.roots ?? [for (final v in AppState.instance.volumes) v.path]);
    final saved = await savedStatuses(all, dir);
    if (!mounted) return;
    final paths = {for (final i in all) i.path};
    setState(() {
      _all = all;
      _saved = saved;
      _picked = _picked.intersection(paths);
      if (_show == _Show.business && !all.any((i) => i.business)) _show = _Show.all;
    });
  }

  List<StatusItem> get _shown => [
    for (final i in _all ?? const <StatusItem>[])
      if (switch (_show) {
        _Show.all => true,
        _Show.photos => !i.video,
        _Show.videos => i.video,
        _Show.business => i.business,
      })
        i,
  ];

  List<StatusItem> get _chosen => [
    for (final i in _all ?? const <StatusItem>[])
      if (_picked.contains(i.path)) i,
  ];

  Future<void> _save() async {
    setState(() => _busy = true);
    final n = await saveStatusFlow(context, _chosen);
    if (!mounted) return;
    setState(() {
      _busy = false;
      if (n != null) _picked = {};
    });
    await _load();
  }

  Future<void> _open(List<StatusItem> items, int index) async {
    await Navigator.of(context).push(
      MaterialPageRoute<void>(
        builder: (_) => StatusViewer(items: items, initial: index, saved: _saved),
      ),
    );
    if (mounted) await _load();
  }

  Future<void> _openWhatsApp() async {
    for (final package in const ['com.whatsapp', 'com.whatsapp.w4b']) {
      try {
        if (await launchApp(package)) return;
      } on Object {
        continue; // este não está instalado
      }
    }
    if (mounted) showSnack(context, context.l10n.statusNoWhatsApp);
  }

  void _menu(String v) => switch (v) {
    'whatsapp' => _openWhatsApp(),
    'clean' => Navigator.of(context).push(MaterialPageRoute<void>(builder: (_) => const WhatsAppCleanPage())),
    _ => () {
      Navigator.of(context).popUntil((r) => r.isFirst);
      Nav.instance.openPlace(statusFolder(context.l10n));
    }(),
  };

  @override
  Widget build(BuildContext context) {
    final l = context.l10n;
    final all = _all;
    final shown = _shown;
    final selecting = _picked.isNotEmpty;
    final muted = Theme.of(context).colorScheme.onSurfaceVariant;
    return PopScope(
      canPop: !selecting,
      onPopInvokedWithResult: (popped, _) {
        if (!popped) setState(() => _picked = {});
      },
      child: Scaffold(
        appBar: AppBar(
          leading: selecting
              ? IconButton(
                  tooltip: l.cancel,
                  icon: const LineIcon(Icons.close_rounded),
                  onPressed: () => setState(() => _picked = {}),
                )
              : null,
          title: Text(selecting ? l.statusPicked(_picked.length) : l.statusTitle),
          actions: [
            if (selecting)
              IconButton(
                tooltip: l.statusPickAll,
                icon: const LineIcon(Icons.select_all_rounded),
                onPressed: () => setState(() => _picked = {for (final i in shown) i.path}),
              )
            else
              PopupMenuButton<String>(
                onSelected: _menu,
                itemBuilder: (_) => [
                  PopupMenuItem(value: 'whatsapp', child: Text(l.statusOpenWhatsApp)),
                  if (_saved.isNotEmpty) PopupMenuItem(value: 'folder', child: Text(l.statusSavedFolder)),
                  PopupMenuItem(value: 'clean', child: Text(l.waCleanTitle)),
                ],
              ),
          ],
        ),
        body: all == null
            ? const Center(child: CircularProgressIndicator())
            : all.isEmpty
            ? _Empty(onOpen: _openWhatsApp, onRetry: _load)
            : SafeArea(
                top: false,
                child: Stack(
                  children: [
                    Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        SingleChildScrollView(
                          scrollDirection: Axis.horizontal,
                          padding: const EdgeInsets.fromLTRB(16, 4, 16, 6),
                          child: Row(
                            spacing: 8,
                            children: [
                              for (final (s, label) in [
                                (_Show.all, l.statusAll),
                                (_Show.photos, l.statusPhotos),
                                (_Show.videos, l.statusVideos),
                                if (all.any((i) => i.business) && all.any((i) => !i.business))
                                  (_Show.business, 'Business'),
                              ])
                                ChoiceChip(
                                  label: Text(label),
                                  showCheckmark: false,
                                  selected: _show == s,
                                  onSelected: (_) => setState(() {
                                    _show = s;
                                    _picked = {};
                                  }),
                                ),
                            ],
                          ),
                        ),
                        Padding(
                          padding: const EdgeInsets.fromLTRB(18, 0, 18, 10),
                          child: Text(l.statusHint(shown.length), style: TextStyle(fontSize: 12.5, color: muted)),
                        ),
                        Expanded(
                          child: RefreshIndicator(
                            onRefresh: _load,
                            child: DragSelect<String>(
                              selected: _picked,
                              keyAt: (i) => i < shown.length ? shown[i].path : null,
                              onChanged: (v) => setState(() => _picked = v),
                              bottomInset: selecting ? 76 : 0,
                              child: GridView.builder(
                                physics: const AlwaysScrollableScrollPhysics(),
                                padding: const EdgeInsets.fromLTRB(16, 0, 16, 92),
                                gridDelegate: const SliverGridDelegateWithMaxCrossAxisExtent(
                                  maxCrossAxisExtent: 150,
                                  mainAxisSpacing: 8,
                                  crossAxisSpacing: 8,
                                  childAspectRatio: 110 / 168,
                                ),
                                itemCount: shown.length,
                                itemBuilder: (context, i) => DragSelectItem(
                                  index: i,
                                  builder: (context, hold) => _Tile(
                                    item: shown[i],
                                    saved: _saved.contains(shown[i].path),
                                    picked: _picked.contains(shown[i].path),
                                    onLongPress: hold,
                                    onTap: () => selecting
                                        ? setState(() {
                                            final p = shown[i].path;
                                            _picked = _picked.contains(p) ? ({..._picked}..remove(p)) : {..._picked, p};
                                          })
                                        : _open(shown, i),
                                  ),
                                ),
                              ),
                            ),
                          ),
                        ),
                      ],
                    ),
                    if (selecting)
                      Align(
                        alignment: Alignment.bottomCenter,
                        child: ColoredBox(
                          color: Theme.of(context).scaffoldBackgroundColor,
                          child: ShrinkButtons(
                            onShare: _busy ? null : () => shareStatuses(context, _chosen),
                            onSave: _busy ? null : _save,
                            saveIcon: Icons.download_rounded,
                            saveLabel: l.statusSaveN(_picked.length),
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

class _Tile extends StatelessWidget {
  const _Tile({
    required this.item,
    required this.saved,
    required this.picked,
    required this.onTap,
    required this.onLongPress,
  });
  final StatusItem item;
  final bool saved, picked;
  final VoidCallback onTap, onLongPress;

  @override
  Widget build(BuildContext context) {
    final l = context.l10n;
    final scheme = Theme.of(context).colorScheme;
    return Semantics(
      button: true,
      selected: picked,
      label: [
        item.video ? l.statusVideo : l.statusPhoto,
        formatRelativeDate(item.seen),
        if (saved) l.statusSavedTag,
      ].join(', '),
      child: ClipRRect(
        borderRadius: BorderRadius.circular(14),
        child: Stack(
          fit: StackFit.expand,
          children: [
            ColoredBox(color: scheme.surfaceContainerHigh),
            StatusThumb(item: item),
            if (picked) ColoredBox(color: scheme.primary.withValues(alpha: .22)),
            if (item.video)
              Center(child: LineIcon(Icons.play_arrow_rounded, size: 32, color: Colors.white.withValues(alpha: .95))),
            if (item.video) Positioned(left: 7, bottom: 7, child: _Duration(path: item.path)),
            if (saved)
              Positioned(
                right: 7,
                bottom: 7,
                child: _Tag(child: LineIcon(Icons.download_done_rounded, size: 14, color: Colors.white)),
              ),
            if (picked)
              Positioned(
                right: 7,
                top: 7,
                child: Container(
                  width: 24,
                  height: 24,
                  decoration: BoxDecoration(color: scheme.primary, borderRadius: BorderRadius.circular(8)),
                  child: LineIcon(Icons.check_rounded, size: 17, color: scheme.onPrimary),
                ),
              ),
            Material(
              type: MaterialType.transparency,
              child: InkWell(onTap: onTap, onLongPress: onLongPress),
            ),
          ],
        ),
      ),
    );
  }
}

class _Tag extends StatelessWidget {
  const _Tag({required this.child});
  final Widget child;

  @override
  Widget build(BuildContext context) => Container(
    padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 3),
    decoration: BoxDecoration(color: Colors.black.withValues(alpha: .66), borderRadius: BorderRadius.circular(8)),
    child: child,
  );
}

class _Duration extends StatelessWidget {
  const _Duration({required this.path});
  final String path;

  @override
  Widget build(BuildContext context) => FutureBuilder<Duration?>(
    future: videoLength(path),
    builder: (context, snap) => switch (snap.data) {
      null => const SizedBox.shrink(),
      final d => _Tag(
        child: Text(
          '${d.inMinutes}:${(d.inSeconds % 60).toString().padLeft(2, '0')}',
          style: const TextStyle(color: Colors.white, fontSize: 11, fontWeight: FontWeight.w600),
        ),
      ),
    },
  );
}

/// A imagem do status preenchendo o espaço (um quadro, se for vídeo).
class StatusThumb extends StatelessWidget {
  const StatusThumb({super.key, required this.item, this.fit = BoxFit.cover});
  final StatusItem item;
  final BoxFit fit;

  @override
  Widget build(BuildContext context) => item.video
      ? FutureBuilder<Uint8List?>(
          future: mediaThumb(item.path, 512),
          builder: (_, snap) => switch (snap.data) {
            null => const SizedBox.shrink(),
            final bytes => Image.memory(bytes, fit: fit, gaplessPlayback: true),
          },
        )
      : Image.file(
          File(item.path),
          fit: fit,
          cacheWidth: 400,
          gaplessPlayback: true,
          errorBuilder: (_, _, _) => const Center(child: LineIcon(Icons.image_rounded)),
        );
}

class _Empty extends StatelessWidget {
  const _Empty({required this.onOpen, required this.onRetry});
  final VoidCallback onOpen, onRetry;

  @override
  Widget build(BuildContext context) {
    final l = context.l10n;
    final scheme = Theme.of(context).colorScheme;
    return Center(
      child: SingleChildScrollView(
        padding: const EdgeInsets.all(32),
        child: Column(
          children: [
            Container(
              width: 96,
              height: 96,
              decoration: BoxDecoration(color: scheme.secondaryContainer, borderRadius: BorderRadius.circular(30)),
              child: LineIcon(Icons.motion_photos_on_rounded, size: 46, color: scheme.primary),
            ),
            const SizedBox(height: 22),
            Text(
              l.statusEmptyTitle,
              textAlign: TextAlign.center,
              style: const TextStyle(fontSize: 19, fontWeight: FontWeight.w700),
            ),
            const SizedBox(height: 10),
            Text(
              l.statusEmptyBody,
              textAlign: TextAlign.center,
              style: TextStyle(height: 1.5, color: scheme.onSurfaceVariant),
            ),
            const SizedBox(height: 24),
            FilledButton(
              style: FilledButton.styleFrom(minimumSize: const Size(220, 52)),
              onPressed: onOpen,
              child: Text(l.statusOpenWhatsApp),
            ),
            const SizedBox(height: 8),
            TextButton(onPressed: onRetry, child: Text(l.statusRetry)),
          ],
        ),
      ),
    );
  }
}
