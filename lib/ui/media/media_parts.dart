import 'dart:async';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:fvp/fvp.dart';
import 'package:material_ui/material_ui.dart';
import 'package:video_player/video_player.dart';

import '../../core/file_kinds.dart';
import '../../core/media_tools.dart';
import '../../core/thumbs.dart';
import '../../l10n/l10n.dart';
import '../shrink/shrink_parts.dart' show ShrinkButtons;
import '../widgets/common.dart';
import '../widgets/error_text.dart';
import '../widgets/line_icon.dart';

/// Texto de um erro das ferramentas de vídeo e som, sem o jargão do codificador.
String mediaError(AppLocalizations l, Object e) {
  if (e is NoSound) return l.mediaNoSound;
  final text = describeError(e);
  return e is FileSystemException ? text : l.mediaBadFile;
}

/// Um trabalho demorado de cada vez, com andamento, cancelar e aviso antes de sair no meio.
mixin MediaWork<W extends StatefulWidget> on State<W> {
  MediaRun? run;
  double progress = 0;
  late final Future<Directory> work = mediaWorkDir();
  bool shared = false; // quem recebeu ainda pode estar lendo: a pasta fica até o próximo uso

  bool get busy => run != null;

  /// Devolve null se a pessoa parou ou se deu errado (e aí já avisou).
  Future<T?> start<T>(String title, Future<T> Function(MediaRun run) work) async {
    if (busy) return null;
    final mine = MediaRun(title, (v) {
      if (mounted) setState(() => progress = v);
    });
    setState(() {
      run = mine;
      progress = 0;
    });
    try {
      final done = await work(mine);
      return mounted ? done : null;
    } on MediaCancelled {
      return null;
    } on Object catch (e) {
      debugPrint('mídia: $e');
      if (mounted) showSnack(context, context.l10n.mediaFailed(mediaError(context.l10n, e)));
      return null;
    } finally {
      if (mounted) setState(() => run = null);
    }
  }

  @override
  void dispose() {
    run?.cancel();
    if (!shared) unawaited(dropWorkDir(work));
    super.dispose();
  }

  Widget guard(Widget child) => PopScope(
    canPop: !busy,
    onPopInvokedWithResult: (popped, _) async {
      if (popped) return;
      final l = context.l10n, nav = Navigator.of(context), mine = run;
      if (!await confirm(context, l.mediaStopTitle, l.mediaStopBody, ok: l.mediaStop, cancel: l.mediaKeep)) return;
      if (!mounted || run != mine) return; // acabou enquanto a pergunta estava aberta: mostra o resultado
      mine?.cancel();
      nav.pop();
    },
    child: child,
  );

  Widget progressBar(String label) => MediaProgress(label: label, value: progress, onStop: () => run?.cancel());
}

class MediaProgress extends StatelessWidget {
  const MediaProgress({super.key, required this.label, required this.value, this.onStop});
  final String label;
  final double value;
  final VoidCallback? onStop;

  @override
  Widget build(BuildContext context) => Padding(
    padding: const EdgeInsets.fromLTRB(16, 8, 16, 16),
    child: ConstrainedBox(
      constraints: const BoxConstraints(minHeight: 52),
      child: Row(
        spacing: 12,
        children: [
          Expanded(
            child: Semantics(
              liveRegion: true,
              child: Column(
                mainAxisAlignment: MainAxisAlignment.center,
                crossAxisAlignment: CrossAxisAlignment.start,
                spacing: 8,
                children: [
                  Text(value > 0 ? '$label ${(value * 100).round()}%' : label),
                  ClipRRect(
                    borderRadius: BorderRadius.circular(3),
                    child: LinearProgressIndicator(value: value > 0 ? value : null, minHeight: 6),
                  ),
                ],
              ),
            ),
          ),
          if (onStop != null) TextButton(onPressed: onStop, child: Text(context.l10n.cancel)),
        ],
      ),
    ),
  );
}

/// Botão único, largo, no pé da tela.
class MediaButton extends StatelessWidget {
  const MediaButton({super.key, required this.icon, required this.label, this.onTap});
  final IconData icon;
  final String label;
  final VoidCallback? onTap;

  @override
  Widget build(BuildContext context) => Padding(
    padding: const EdgeInsets.fromLTRB(16, 8, 16, 16),
    child: FilledButton.icon(
      style: FilledButton.styleFrom(minimumSize: const Size(double.infinity, 52)),
      onPressed: onTap,
      icon: LineIcon(icon, size: 20),
      label: Text(label, maxLines: 1, overflow: TextOverflow.ellipsis),
    ),
  );
}

/// Dois botões no pé da tela, como [ShrinkButtons], com o primeiro à escolha.
class MediaPair extends StatelessWidget {
  const MediaPair({
    super.key,
    required this.icon,
    required this.label,
    this.onTap,
    required this.mainIcon,
    required this.mainLabel,
    this.onMain,
  });
  final IconData icon, mainIcon;
  final String label, mainLabel;
  final VoidCallback? onTap, onMain;

  @override
  Widget build(BuildContext context) {
    Widget text(String t) => FittedBox(fit: BoxFit.scaleDown, child: Text(t, maxLines: 1));
    const pad = EdgeInsets.symmetric(horizontal: 10);
    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 8, 16, 16),
      child: Row(
        spacing: 12,
        children: [
          Expanded(
            child: OutlinedButton.icon(
              style: OutlinedButton.styleFrom(minimumSize: const Size(0, 52), padding: pad),
              onPressed: onTap,
              icon: LineIcon(icon, size: 20),
              label: text(label),
            ),
          ),
          Expanded(
            child: FilledButton.icon(
              style: FilledButton.styleFrom(minimumSize: const Size(0, 52), padding: pad),
              onPressed: onMain,
              icon: LineIcon(mainIcon, size: 20),
              label: text(mainLabel),
            ),
          ),
        ],
      ),
    );
  }
}

/// O vídeo tem som, mas em um formato que o Android daqui não lê (AC3, DTS)? O player do app, que lê, responde.
Future<bool> hasUnreadableSound(String path, MediaInfo v) async {
  if (v.hasSound) return false;
  final c = VideoPlayerController.file(File(path));
  try {
    await c.initialize().timeout(const Duration(seconds: 10));
    return c.getMediaInfo()?.audio?.isNotEmpty ?? false;
  } on Object {
    return false;
  } finally {
    unawaited(c.dispose());
  }
}

/// Aviso com ícone, dentro da página.
class MediaWarning extends StatelessWidget {
  const MediaWarning(this.text, {super.key});
  final String text;

  @override
  Widget build(BuildContext context) => Row(
    spacing: 10,
    children: [
      LineIcon(Icons.warning_amber_rounded, size: 20, color: Theme.of(context).colorScheme.error),
      Expanded(child: Text(text, style: const TextStyle(fontSize: 13, height: 1.35))),
    ],
  );
}

/// Etiqueta escura com letra branca, por cima de imagens.
class MediaTag extends StatelessWidget {
  const MediaTag(this.text, {super.key});
  final String text;

  @override
  Widget build(BuildContext context) => Container(
    padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 3),
    decoration: BoxDecoration(color: const Color(0xB3000000), borderRadius: BorderRadius.circular(7)),
    child: Text(
      text,
      style: const TextStyle(fontSize: 11, fontWeight: FontWeight.w700, color: Colors.white),
    ),
  );
}

/// O vídeo na tela: a capa e, com um toque, o vídeo tocando ali mesmo.
class VideoBox extends StatefulWidget {
  const VideoBox({super.key, required this.path, this.info, this.turns = 0, this.maxHeight = 240, this.framed = false});
  final String path;
  final MediaInfo? info;

  /// Quartos de volta para a direita, só na tela.
  final int turns;
  final double maxHeight;
  final bool framed; // a moldura acompanha a imagem, em vez de ocupar a largura toda

  @override
  State<VideoBox> createState() => VideoBoxState();
}

class VideoBoxState extends State<VideoBox> {
  late final Future<Uint8List?> _still = mediaThumb(widget.path, 512);
  VideoPlayerController? _player;
  bool _failed = false;
  Duration? _stop;

  @override
  void dispose() {
    _player?.dispose();
    super.dispose();
  }

  Future<VideoPlayerController?> _open() async {
    if (_player case final p?) return p;
    final c = VideoPlayerController.file(File(widget.path));
    _player = c;
    try {
      await c.initialize();
      c.addListener(() {
        final stop = _stop;
        if (stop != null && c.value.isPlaying && c.value.position >= stop) {
          _stop = null;
          c.pause();
        }
      });
    } on Object {
      if (mounted) setState(() => _failed = true);
      return null;
    }
    if (!mounted) return null;
    setState(() {});
    return c;
  }

  /// Toca de [from] até [to].
  Future<void> play({Duration? from, Duration? to}) async {
    final c = await _open();
    if (c == null || !mounted) return;
    _stop = null;
    if (from != null) {
      await c.seekTo(from);
    } else if (c.value.position >= c.value.duration) {
      await c.seekTo(Duration.zero);
    }
    _stop = to;
    await c.play();
  }

  void pause() => _player?.pause();

  Widget _picture(VideoPlayerController? c) => c != null && c.value.isInitialized
      ? FittedBox(
          fit: BoxFit.contain,
          child: SizedBox(width: c.value.size.width, height: c.value.size.height, child: VideoPlayer(c)),
        )
      : FutureBuilder(
          future: _still,
          builder: (_, s) => s.data == null
              ? const SizedBox.expand()
              : Image.memory(s.data!, fit: BoxFit.contain, gaplessPlayback: true),
        );

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme, l = context.l10n, v = widget.info;
    final side = widget.turns.isOdd;
    return LayoutBuilder(
      builder: (context, box) {
        final w = (side ? v?.height : v?.width) ?? 16, h = (side ? v?.width : v?.height) ?? 9;
        final ratio = w <= 0 || h <= 0 ? 16 / 9 : w / h;
        final height = min(widget.maxHeight, box.maxWidth / ratio);
        return Center(
          child: Container(
            width: widget.framed ? height * ratio : box.maxWidth,
            height: height,
            clipBehavior: Clip.antiAlias,
            decoration: BoxDecoration(
              color: widget.framed ? Colors.black : scheme.surfaceContainerHighest,
              borderRadius: BorderRadius.circular(20),
            ),
            foregroundDecoration: BoxDecoration(
              borderRadius: BorderRadius.circular(20),
              border: Border.all(
                color: widget.framed ? scheme.primary : scheme.outlineVariant,
                width: widget.framed ? 2 : 1,
              ),
            ),
            child: ListenableBuilder(
              listenable: _player ?? const AlwaysStoppedAnimation(0),
              builder: (context, _) {
                final c = _player, on = c?.value.isPlaying ?? false;
                return Semantics(
                  button: true,
                  label: on ? l.speechPause : l.statusPlay,
                  child: InkWell(
                    onTap: _failed ? null : () => on ? c!.pause() : play(),
                    child: Stack(
                      fit: StackFit.expand,
                      children: [
                        RotatedBox(quarterTurns: widget.turns, child: _picture(c)),
                        if (!on)
                          Center(
                            child: Container(
                              width: 58,
                              height: 58,
                              decoration: const BoxDecoration(color: Color(0x80000000), shape: BoxShape.circle),
                              child: LineIcon(
                                _failed ? Icons.videocam_off_rounded : Icons.play_arrow_rounded,
                                size: 26,
                                color: Colors.white,
                              ),
                            ),
                          ),
                        if (v != null)
                          Positioned(
                            right: 8,
                            bottom: 8,
                            child: MediaTag(mediaClock(on ? c!.value.position : v.length)),
                          ),
                      ],
                    ),
                  ),
                );
              },
            ),
          ),
        );
      },
    );
  }
}

/// A onda do som com duas pontas para arrastar. Arrastar no meio leva o trecho inteiro.
class SoundTrim extends StatefulWidget {
  const SoundTrim({
    super.key,
    required this.bars,
    required this.total,
    required this.from,
    required this.to,
    required this.onChanged,
    this.onEnd,
    this.position,
    this.whole,
  });
  final List<double>? bars; // null: ainda lendo
  final Duration total, from, to;
  final void Function(Duration from, Duration to) onChanged;
  final VoidCallback? onEnd;
  final Duration? position;

  /// Texto do meio quando nada foi cortado; null: sempre a duração.
  final String? whole;

  static const shortest = Duration(seconds: 1);

  @override
  State<SoundTrim> createState() => _SoundTrimState();
}

enum _Grab { from, to, all }

class _SoundTrimState extends State<SoundTrim> {
  final _wave = GlobalKey();
  ScrollPosition? _scroll;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _scroll?.removeListener(_ownEdges);
    _scroll = Scrollable.maybeOf(context)?.position?..addListener(_ownEdges);
    WidgetsBinding.instance.addPostFrameCallback((_) => _ownEdges());
  }

  @override
  void dispose() {
    _scroll?.removeListener(_ownEdges);
    unawaited(ownEdges(null));
    super.dispose();
  }

  void _ownEdges() {
    if (!mounted) return;
    final box = _wave.currentContext?.findRenderObject();
    if (box is! RenderBox || !box.hasSize) return;
    final area = box.localToGlobal(Offset.zero) & box.size, dpr = View.of(context).devicePixelRatio;
    final width = MediaQuery.sizeOf(context).width;
    unawaited(ownEdges(Rect.fromLTRB(0, area.top * dpr, width * dpr, area.bottom * dpr)));
  }

  _Grab? _grab;
  Duration _at = Duration.zero, _from = Duration.zero, _to = Duration.zero;

  Duration _time(double x, double width) => widget.total * (x / width).clamp(0.0, 1.0);

  void _down(double x, double width) {
    double place(Duration d) => width * (d.inMicroseconds / max(1, widget.total.inMicroseconds));
    final a = place(widget.from), b = place(widget.to), da = (x - a).abs(), db = (x - b).abs();
    // Pontas coladas: vale a do lado do dedo.
    _grab = min(da, db) <= 28
        ? (da == db ? x < a : da < db)
              ? _Grab.from
              : _Grab.to
        : x > a && x < b
        ? _Grab.all
        : x < a
        ? _Grab.from
        : _Grab.to;
    _at = _time(x, width);
    _from = widget.from;
    _to = widget.to;
  }

  void _move(double x, double width) {
    final now = _time(x, width), by = now - _at;
    final least = widget.total < SoundTrim.shortest ? widget.total : SoundTrim.shortest;
    Duration clamp(Duration v, Duration lo, Duration hi) => v < lo ? lo : (v > hi ? hi : v);
    switch (_grab) {
      case _Grab.from:
        widget.onChanged(clamp(_from + by, Duration.zero, _to - least), _to);
      case _Grab.to:
        widget.onChanged(_from, clamp(_to + by, _from + least, widget.total));
      case _Grab.all:
        final start = clamp(_from + by, Duration.zero, widget.total - (_to - _from));
        widget.onChanged(start, start + (_to - _from));
      case null:
        break;
    }
  }

  Future<void> _type({required bool start}) async {
    final picked = await showDialog<Duration>(
      context: context,
      builder: (_) => _PointDialog(
        title: start ? context.l10n.soundStartAt : context.l10n.soundEndAt,
        value: start ? widget.from : widget.to,
        least: start ? Duration.zero : widget.from + SoundTrim.shortest,
        most: start ? widget.to - SoundTrim.shortest : widget.total,
      ),
    );
    if (picked == null) return;
    widget.onChanged(start ? picked : widget.from, start ? widget.to : picked);
    widget.onEnd?.call();
  }

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme, l = context.l10n;
    final total = max(1, widget.total.inMicroseconds);
    final whole = widget.from == Duration.zero && widget.to == widget.total;
    Widget point(Duration d, {required bool start}) => Tooltip(
      message: start ? l.soundStartAt : l.soundEndAt,
      child: InkWell(
        borderRadius: BorderRadius.circular(8),
        onTap: widget.total < SoundTrim.shortest ? null : () => _type(start: start),
        child: ConstrainedBox(
          constraints: const BoxConstraints(minWidth: 48, minHeight: 44),
          child: Align(
            widthFactor: 1,
            alignment: start ? Alignment.centerLeft : Alignment.centerRight,
            child: Text(mediaClock(d), style: const TextStyle(fontWeight: FontWeight.w600)),
          ),
        ),
      ),
    );
    return Column(
      children: [
        LayoutBuilder(
          builder: (context, box) => GestureDetector(
            behavior: HitTestBehavior.opaque,
            excludeFromSemantics: true, // sem arrastar, os tempos embaixo fazem o mesmo
            onHorizontalDragDown: (d) => _down(d.localPosition.dx - 6, box.maxWidth - 12),
            onHorizontalDragUpdate: (d) => _move(d.localPosition.dx - 6, box.maxWidth - 12),
            onHorizontalDragEnd: (_) => widget.onEnd?.call(),
            child: CustomPaint(
              key: _wave,
              size: Size(box.maxWidth, 122),
              painter: _WavePainter(
                bars: widget.bars,
                from: widget.from.inMicroseconds / total,
                to: widget.to.inMicroseconds / total,
                at: widget.position == null ? null : widget.position!.inMicroseconds / total,
                box: scheme.surfaceContainerHigh,
                line: scheme.outlineVariant,
                on: scheme.primary,
                off: scheme.onSurfaceVariant.withValues(alpha: .4),
                grip: scheme.onSurface,
              ),
            ),
          ),
        ),
        Row(
          children: [
            point(widget.from, start: true),
            Expanded(
              child: Text(
                whole && widget.whole != null ? widget.whole! : l.soundLength(soundSeconds(widget.to - widget.from)),
                textAlign: TextAlign.center,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(fontWeight: FontWeight.w600, color: scheme.primary),
              ),
            ),
            point(widget.to, start: false),
          ],
        ),
      ],
    );
  }
}

int soundSeconds(Duration d) => max(1, (d.inMilliseconds / 1000).round());

class _WavePainter extends CustomPainter {
  _WavePainter({
    required this.bars,
    required this.from,
    required this.to,
    required this.at,
    required this.box,
    required this.line,
    required this.on,
    required this.off,
    required this.grip,
  });
  final List<double>? bars;
  final double from, to;
  final double? at;
  final Color box, line, on, off, grip;

  @override
  void paint(Canvas canvas, Size size) {
    final area = RRect.fromLTRBR(0, 6, size.width, size.height - 6, const Radius.circular(18));
    canvas
      ..drawRRect(area, Paint()..color = box)
      ..drawRRect(
        area.deflate(.5),
        Paint()
          ..color = line
          ..style = PaintingStyle.stroke,
      );
    const edge = 6.0;
    final width = size.width - edge * 2, middle = size.height / 2, tall = (size.height - 12) / 2 - 12;
    final count = max(1, (width / 6).floor()), step = width / count;
    final paint = Paint()
      ..strokeWidth = 3
      ..strokeCap = StrokeCap.round;
    for (var i = 0; i < count; i++) {
      final place = (i + .5) / count, b = bars;
      var v = .04;
      if (b != null && b.isNotEmpty) {
        final lo = (i * b.length / count).floor(), hi = max(lo + 1, ((i + 1) * b.length / count).floor());
        for (var k = lo; k < min(hi, b.length); k++) {
          v = max(v, b[k]);
        }
      }
      final x = edge + (i + .5) * step, h = max(1.5, tall * v);
      paint.color = b != null && place >= from && place <= to ? on : off;
      canvas.drawLine(Offset(x, middle - h), Offset(x, middle + h), paint);
    }
    if (at case final at? when at >= from && at <= to) {
      final x = edge + width * at;
      canvas.drawLine(
        Offset(x, 12),
        Offset(x, size.height - 12),
        Paint()
          ..color = grip.withValues(alpha: .7)
          ..strokeWidth = 1.5,
      );
    }
    for (final p in [from, to]) {
      final x = (edge + width * p).clamp(2.0, size.width - 2);
      canvas.drawRRect(RRect.fromLTRBR(x - 2, 0, x + 2, size.height, const Radius.circular(2)), Paint()..color = grip);
    }
  }

  @override
  bool shouldRepaint(_WavePainter o) =>
      o.bars != bars || o.from != from || o.to != to || o.at != at || o.box != box || o.on != on;
}

/// Acerta uma ponta com precisão, de décimo em décimo.
class _PointDialog extends StatefulWidget {
  const _PointDialog({required this.title, required this.value, required this.least, required this.most});
  final String title;
  final Duration value, least, most;

  @override
  State<_PointDialog> createState() => _PointDialogState();
}

class _PointDialogState extends State<_PointDialog> {
  late Duration _v = widget.value;

  void _add(int ms) => setState(() {
    final v = _v + Duration(milliseconds: ms);
    _v = v < widget.least ? widget.least : (v > widget.most ? widget.most : v);
  });

  @override
  Widget build(BuildContext context) {
    final l = context.l10n;
    final tenths = (_v.inMilliseconds / 100).round(), comma = isPortuguese ? ',' : '.';
    final text = '${tenths ~/ 600}:${(tenths % 600 ~/ 10).toString().padLeft(2, '0')}$comma${tenths % 10}';
    return AlertDialog(
      title: Text(widget.title),
      content: Column(
        mainAxisSize: MainAxisSize.min,
        spacing: 16,
        children: [
          Semantics(liveRegion: true, child: Text(text, style: Theme.of(context).textTheme.headlineMedium)),
          Wrap(
            spacing: 8,
            runSpacing: 8,
            alignment: WrapAlignment.center,
            children: [
              for (final (label, ms) in [('−1 s', -1000), ('−0${comma}1', -100), ('+0${comma}1', 100), ('+1 s', 1000)])
                OutlinedButton(onPressed: () => _add(ms), child: Text(label)),
            ],
          ),
        ],
      ),
      actions: [
        TextButton(onPressed: () => Navigator.pop(context), child: Text(l.cancel)),
        FilledButton(onPressed: () => Navigator.pop(context, _v), child: Text(l.ok)),
      ],
    );
  }
}

/// Nome sem a extensão, só se ela for conhecida ("Aula 3.2" fica inteiro).
String mediaStem(String name) {
  final dot = name.lastIndexOf('.');
  return dot > 0 && FileKind.of(name) != FileKind.other ? name.substring(0, dot) : name;
}
