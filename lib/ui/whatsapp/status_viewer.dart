import 'dart:async';
import 'dart:io';

import 'package:material_ui/material_ui.dart';
import 'package:video_player/video_player.dart';

import '../../core/format.dart';
import '../../core/whatsapp.dart';
import '../../l10n/l10n.dart';
import '../shrink/shrink_parts.dart' show ShrinkButtons;
import '../widgets/line_icon.dart';
import 'status_page.dart';

/// Um status por vez, em tela cheia: deslize para o próximo, foto ou vídeo, e salve sem sair daqui.
class StatusViewer extends StatefulWidget {
  const StatusViewer({super.key, required this.items, required this.initial, required this.saved});
  final List<StatusItem> items;
  final int initial;
  final Set<String> saved;

  @override
  State<StatusViewer> createState() => _StatusViewerState();
}

class _StatusViewerState extends State<StatusViewer> {
  late final _pages = PageController(initialPage: widget.initial);
  late int _index = widget.initial;
  late final _saved = {...widget.saved};
  bool _busy = false, _zoomed = false;

  @override
  void dispose() {
    _pages.dispose();
    super.dispose();
  }

  Future<void> _save(StatusItem item) async {
    setState(() => _busy = true);
    final n = await saveStatusFlow(context, [item]);
    if (!mounted) return;
    setState(() {
      _busy = false;
      if (n != null) _saved.add(item.path);
    });
  }

  @override
  Widget build(BuildContext context) {
    final l = context.l10n;
    final theme = Theme.of(context);
    final item = widget.items[_index];
    final saved = _saved.contains(item.path);
    return Scaffold(
      backgroundColor: Colors.black,
      appBar: AppBar(
        backgroundColor: Colors.black,
        foregroundColor: Colors.white,
        iconTheme: const IconThemeData(color: Colors.white),
        title: Text(
          formatRelativeDate(item.seen),
          style: const TextStyle(color: Colors.white, fontSize: 16, fontWeight: FontWeight.w600),
        ),
        actions: [
          Padding(
            padding: const EdgeInsets.only(right: 18),
            child: Center(
              child: Text('${_index + 1}/${widget.items.length}', style: const TextStyle(color: Colors.white70)),
            ),
          ),
        ],
      ),
      body: SafeArea(
        child: Column(
          children: [
            Expanded(
              child: PageView.builder(
                controller: _pages,
                physics: _zoomed ? const NeverScrollableScrollPhysics() : null,
                itemCount: widget.items.length,
                onPageChanged: (i) => setState(() {
                  _index = i;
                  _zoomed = false;
                }),
                itemBuilder: (_, i) => widget.items[i].video
                    ? _Video(key: ValueKey(widget.items[i].path), item: widget.items[i], active: i == _index)
                    : _Photo(path: widget.items[i].path, onZoom: (z) => setState(() => _zoomed = z)),
              ),
            ),
            Theme(
              // Fundo sempre preto: as cores não seguem o tema claro.
              data: theme.copyWith(
                outlinedButtonTheme: OutlinedButtonThemeData(
                  style: theme.outlinedButtonTheme.style?.copyWith(
                    foregroundColor: const WidgetStatePropertyAll(Colors.white),
                    iconColor: const WidgetStatePropertyAll(Colors.white),
                    side: const WidgetStatePropertyAll(BorderSide(color: Colors.white30)),
                  ),
                ),
                filledButtonTheme: FilledButtonThemeData(
                  style: FilledButton.styleFrom(
                    disabledBackgroundColor: Colors.white12,
                    disabledForegroundColor: Colors.white60,
                    disabledIconColor: Colors.white60,
                  ).merge(theme.filledButtonTheme.style),
                ),
              ),
              child: ShrinkButtons(
                onShare: _busy ? null : () => shareStatuses(context, [item]),
                onSave: _busy || saved ? null : () => _save(item),
                saveIcon: saved ? Icons.download_done_rounded : Icons.download_rounded,
                saveLabel: saved ? l.statusSavedTag : l.save,
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class _Photo extends StatefulWidget {
  const _Photo({required this.path, required this.onZoom});
  final String path;
  final ValueChanged<bool> onZoom;

  @override
  State<_Photo> createState() => _PhotoState();
}

class _PhotoState extends State<_Photo> {
  final _view = TransformationController();

  @override
  void dispose() {
    _view.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => InteractiveViewer(
    transformationController: _view,
    maxScale: 5,
    onInteractionEnd: (_) => widget.onZoom(_view.value.getMaxScaleOnAxis() > 1.02),
    child: SizedBox.expand(
      child: Image.file(
        File(widget.path),
        fit: BoxFit.contain,
        errorBuilder: (_, _, _) => const Center(child: _Gone()),
      ),
    ),
  );
}

/// O WhatsApp apagou o status enquanto a tela estava aberta.
class _Gone extends StatelessWidget {
  const _Gone();

  @override
  Widget build(BuildContext context) => Padding(
    padding: const EdgeInsets.all(32),
    child: Text(
      context.l10n.statusGone,
      textAlign: TextAlign.center,
      style: const TextStyle(color: Colors.white70, height: 1.5),
    ),
  );
}

class _Video extends StatefulWidget {
  const _Video({super.key, required this.item, required this.active});
  final StatusItem item;
  final bool active; // só o status da vez toca

  @override
  State<_Video> createState() => _VideoState();
}

class _VideoState extends State<_Video> with WidgetsBindingObserver {
  VideoPlayerController? _ctrl;
  bool _failed = false;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    if (widget.active) unawaited(_start());
  }

  @override
  void didUpdateWidget(_Video old) {
    super.didUpdateWidget(old);
    if (widget.active == old.active) return;
    if (widget.active) {
      unawaited(_start());
    } else {
      final c = _ctrl;
      _ctrl = null; // solta o decodificador: aparelhos simples só têm um
      unawaited(c?.dispose());
    }
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.paused) unawaited(_ctrl?.pause());
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    unawaited(_ctrl?.dispose());
    super.dispose();
  }

  Future<void> _start() async {
    final c = VideoPlayerController.file(File(widget.item.path));
    _ctrl = c;
    try {
      await c.initialize();
      if (_ctrl != c) return; // já passou para outro
      await c.setLooping(true);
      await c.play();
      if (mounted) setState(() => _failed = false);
    } on Object {
      if (mounted && _ctrl == c) setState(() => _failed = true);
    }
  }

  @override
  Widget build(BuildContext context) {
    final c = _ctrl;
    if (_failed) return const Center(child: _Gone());
    if (c == null || !c.value.isInitialized) {
      return Stack(
        alignment: Alignment.center,
        children: [
          Positioned.fill(
            child: StatusThumb(item: widget.item, fit: BoxFit.contain),
          ),
          const CircularProgressIndicator(),
        ],
      );
    }
    return GestureDetector(
      behavior: HitTestBehavior.opaque,
      onTap: () => c.value.isPlaying ? c.pause() : c.play(),
      child: Stack(
        alignment: Alignment.center,
        children: [
          Center(
            child: AspectRatio(aspectRatio: c.value.aspectRatio, child: VideoPlayer(c)),
          ),
          ValueListenableBuilder(
            valueListenable: c,
            builder: (_, v, _) => v.isPlaying
                ? const SizedBox.shrink()
                : Semantics(
                    button: true,
                    label: context.l10n.statusPlay,
                    child: Container(
                      width: 64,
                      height: 64,
                      decoration: const BoxDecoration(color: Colors.black54, shape: BoxShape.circle),
                      child: const LineIcon(Icons.play_arrow_rounded, color: Colors.white, size: 32),
                    ),
                  ),
          ),
          Positioned(
            left: 16,
            right: 16,
            bottom: 8,
            child: ClipRRect(
              borderRadius: BorderRadius.circular(3),
              child: VideoProgressIndicator(
                c,
                allowScrubbing: true,
                padding: const EdgeInsets.symmetric(vertical: 10),
                colors: VideoProgressColors(
                  playedColor: Theme.of(context).colorScheme.primary,
                  bufferedColor: Colors.white24,
                  backgroundColor: Colors.white24,
                ),
              ),
            ),
          ),
        ],
      ),
    );
  }
}
