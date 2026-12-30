import 'dart:async';
import 'dart:io';

import 'package:flutter/gestures.dart' show TapGestureRecognizer;
import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';
import 'package:share_plus/share_plus.dart';
import 'package:video_player/video_player.dart';

import '../../core/file_kinds.dart';
import '../../core/fs.dart';
import '../../core/photo_ai.dart';
import '../../core/speech.dart';
import '../../l10n/l10n.dart';
import '../editors/photo_ai_page.dart' show preparePhotoModel;
import '../vault/vault_open.dart';
import '../widgets/common.dart';
import '../widgets/error_text.dart';
import '../widgets/file_picker_page.dart';
import '../widgets/line_icon.dart';

/// Só no Android: é ele que abre o áudio, em qualquer formato que o aparelho toque.
final speechSupported = Platform.isAndroid;

/// Escolhe o áudio e abre o texto.
Future<void> speechFlow(BuildContext context) async {
  final picked = await pickFiles(context, FileKind.audio, title: context.l10n.speechPick);
  if (picked == null || picked.isEmpty || !context.mounted) return;
  await Navigator.of(context).push(MaterialPageRoute<void>(builder: (_) => SpeechPage(path: picked.first)));
}

/// O que se diz em um áudio, por escrito: o texto aparece conforme é lido e acompanha o que toca.
class SpeechPage extends StatefulWidget {
  const SpeechPage({super.key, required this.path});
  final String path;

  @override
  State<SpeechPage> createState() => _SpeechPageState();
}

class _SpeechPageState extends State<SpeechPage> {
  List<SpeechPiece> _pieces = const [];
  double? _done; // quanto já foi lido; null = ainda preparando
  String? _busy;
  bool _cancelled = false, _finished = false;
  Object? _error;
  VideoPlayerController? _player;

  @override
  void initState() {
    super.initState();
    unawaited(_openPlayer());
    WidgetsBinding.instance.addPostFrameCallback((_) => _read());
  }

  @override
  void dispose() {
    _cancelled = true;
    if (_busy != null) unawaited(cancelSpeech());
    unawaited(_player?.dispose());
    super.dispose();
  }

  Future<void> _openPlayer() async {
    final c = VideoPlayerController.file(File(widget.path));
    try {
      await c.initialize();
      if (!mounted) return await c.dispose();
      setState(() => _player = c);
    } on Object {
      await c.dispose(); // sem o player, o texto ainda serve
    }
  }

  Future<void> _read({bool again = false}) async {
    if (_busy != null) return;
    final l = context.l10n;
    setState(() {
      _busy = l.speechPreparing;
      _error = null;
      _done = null;
      _cancelled = _finished = false;
      _pieces = const [];
    });
    try {
      final private = VaultOpen.contains(widget.path);
      final saved = again || private ? null : await savedSpeech(widget.path);
      if (saved != null) {
        if (mounted) _show(saved, finished: true);
        return;
      }
      if (!mounted) return;
      final ready = await preparePhotoModel(
        context,
        PhotoModel.speech,
        cancelled: () => _cancelled,
        onDownload: () => setState(() => _busy = l.photoAiDownloading),
        onProgress: (p) {
          if (mounted) setState(() => _done = p);
        },
      );
      if (!mounted || !ready) return;
      setState(() {
        _busy = l.speechReading;
        _done = null;
      });
      final all = await speechToText(
        widget.path,
        keep: !private,
        cancelled: () => _cancelled,
        onPieces: (all, done) {
          if (mounted) _show(all, done: done);
        },
      );
      if (mounted) _show(all, finished: true);
    } on SpeechCancelled {
      // A pessoa parou: fica o que já foi lido.
    } on Object catch (e) {
      debugPrint('áudio em texto: $e');
      if (mounted && !_cancelled) setState(() => _error = e);
    } finally {
      if (mounted) setState(() => _busy = null);
    }
  }

  void _show(List<SpeechPiece> pieces, {double? done, bool finished = false}) => setState(() {
    _pieces = pieces;
    _done = done;
    _finished = finished;
  });

  void _stop() {
    _cancelled = true;
    unawaited(cancelSpeech());
  }

  String get _text => _pieces.map((p) => p.text).join(' ');

  Future<void> _copy() async {
    await Clipboard.setData(ClipboardData(text: _text));
    if (mounted) showSnack(context, context.l10n.speechCopied);
  }

  Future<void> _seek(double seconds) async {
    final c = _player;
    if (c == null) return;
    await c.seekTo(Duration(milliseconds: (seconds * 1000).round()));
    if (!c.value.isPlaying) await c.play();
  }

  @override
  Widget build(BuildContext context) {
    final l = context.l10n;
    final muted = Theme.of(context).colorScheme.onSurfaceVariant;
    final has = _pieces.isNotEmpty;
    return Scaffold(
      appBar: AppBar(
        title: Text(l.speechTitle),
        actions: [
          IconButton(
            tooltip: l.share,
            icon: const LineIcon(Icons.share_rounded),
            onPressed: has ? () => SharePlus.instance.share(ShareParams(text: _text)) : null,
          ),
          PopupMenuButton<void>(
            enabled: _busy == null,
            itemBuilder: (_) => [PopupMenuItem(onTap: () => _read(again: true), child: Text(l.speechAgain))],
          ),
        ],
      ),
      body: SafeArea(
        child: Center(
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 680),
            child: Column(
              children: [
                Padding(
                  padding: const EdgeInsets.fromLTRB(16, 4, 16, 12),
                  child: _PlayerCard(name: baseName(widget.path), player: _player),
                ),
                if (_busy case final busy?) _Progress(label: busy, value: _done, onStop: _stop),
                Expanded(
                  child: _error != null
                      ? _Message(
                          text: l.speechFailed(switch (_error) {
                            PlatformException(code: 'audio') => l.speechBadFile,
                            final e => describeError(e!),
                          }),
                          action: l.speechRetry,
                          onTap: () => _read(again: true),
                        )
                      : !has && _finished
                      ? _Message(text: l.speechNothing)
                      : !has && _busy == null
                      ? _Message(text: l.speechStopped, action: l.speechStart, onTap: _read)
                      : SingleChildScrollView(
                          padding: const EdgeInsets.fromLTRB(16, 4, 16, 16),
                          child: _SpokenText(pieces: _pieces, player: _player, onTap: _seek),
                        ),
                ),
                if (has) ...[
                  Padding(
                    padding: const EdgeInsets.fromLTRB(18, 8, 18, 4),
                    child: Text(l.speechNote, style: TextStyle(fontSize: 12.5, height: 1.4, color: muted)),
                  ),
                  Padding(
                    padding: const EdgeInsets.fromLTRB(16, 8, 16, 16),
                    child: FilledButton.icon(
                      style: FilledButton.styleFrom(minimumSize: const Size.fromHeight(52)),
                      onPressed: _copy,
                      icon: const LineIcon(Icons.copy_rounded, size: 20),
                      label: Text(l.speechCopy),
                    ),
                  ),
                ],
              ],
            ),
          ),
        ),
      ),
    );
  }
}

/// O texto corrido; o que já tocou fica marcado, e tocar em uma frase vai até ela no áudio.
class _SpokenText extends StatefulWidget {
  const _SpokenText({required this.pieces, required this.player, required this.onTap});
  final List<SpeechPiece> pieces;
  final VideoPlayerController? player;
  final ValueChanged<double> onTap;

  @override
  State<_SpokenText> createState() => _SpokenTextState();
}

class _SpokenTextState extends State<_SpokenText> {
  final _taps = <TapGestureRecognizer>[];

  @override
  void dispose() {
    for (final t in _taps) {
      t.dispose();
    }
    super.dispose();
  }

  TapGestureRecognizer _tap(int i) {
    while (_taps.length <= i) {
      _taps.add(TapGestureRecognizer());
    }
    return _taps[i]..onTap = () => widget.onTap(widget.pieces[i].start);
  }

  Widget _text(int said) {
    final mark = Theme.of(context).colorScheme.primary.withValues(alpha: .22);
    final pieces = widget.pieces;
    return Text.rich(
      TextSpan(
        children: [
          for (final (i, p) in pieces.indexed) ...[
            // Uma pausa grande separa os parágrafos.
            if (i > 0)
              TextSpan(
                text: p.start - pieces[i - 1].end > 1.5 ? '\n\n' : ' ',
                style: i < said ? TextStyle(backgroundColor: mark) : null,
              ),
            TextSpan(
              text: p.text,
              recognizer: _tap(i),
              style: i < said ? TextStyle(backgroundColor: mark) : null,
            ),
          ],
        ],
      ),
      style: const TextStyle(fontSize: 16.5, height: 1.65),
    );
  }

  @override
  Widget build(BuildContext context) {
    final c = widget.player;
    if (c == null) return _text(0);
    return ValueListenableBuilder(
      valueListenable: c,
      builder: (_, v, _) {
        final at = v.position.inMilliseconds / 1000;
        return _text(at == 0 ? 0 : widget.pieces.where((p) => p.start < at).length);
      },
    );
  }
}

String _clock(Duration d) => '${d.inMinutes}:${(d.inSeconds % 60).toString().padLeft(2, '0')}';

class _PlayerCard extends StatelessWidget {
  const _PlayerCard({required this.name, required this.player});
  final String name;
  final VideoPlayerController? player;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final l = context.l10n;
    Widget card(VideoPlayerValue? v) => Container(
      padding: const EdgeInsets.all(16),
      decoration: BoxDecoration(color: scheme.secondaryContainer, borderRadius: BorderRadius.circular(20)),
      child: Row(
        children: [
          IconButton.filled(
            tooltip: v?.isPlaying ?? false ? l.speechPause : l.statusPlay,
            iconSize: 24,
            style: IconButton.styleFrom(fixedSize: const Size.square(48)),
            onPressed: v == null ? null : () => v.isPlaying ? player!.pause() : player!.play(),
            icon: LineIcon(v?.isPlaying ?? false ? Icons.pause_rounded : Icons.play_arrow_rounded),
          ),
          const SizedBox(width: 14),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  name,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: const TextStyle(fontWeight: FontWeight.w600),
                ),
                if (v != null) ...[
                  VideoProgressIndicator(
                    player!,
                    allowScrubbing: true,
                    padding: const EdgeInsets.symmetric(vertical: 10),
                    colors: VideoProgressColors(
                      playedColor: scheme.primary,
                      bufferedColor: scheme.outlineVariant,
                      backgroundColor: scheme.outlineVariant,
                    ),
                  ),
                  Text(
                    '${_clock(v.position)} / ${_clock(v.duration)}',
                    style: TextStyle(fontSize: 12, color: scheme.onSurfaceVariant),
                  ),
                ],
              ],
            ),
          ),
        ],
      ),
    );
    final c = player;
    return c == null ? card(null) : ValueListenableBuilder(valueListenable: c, builder: (_, v, _) => card(v));
  }
}

class _Progress extends StatelessWidget {
  const _Progress({required this.label, required this.value, required this.onStop});
  final String label;
  final double? value;
  final VoidCallback onStop;

  @override
  Widget build(BuildContext context) => Padding(
    padding: const EdgeInsets.fromLTRB(18, 0, 8, 10),
    child: Row(
      children: [
        Expanded(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            spacing: 8,
            children: [
              Text(value == null ? label : '$label ${(value! * 100).round()}%', style: const TextStyle(fontSize: 13)),
              ClipRRect(
                borderRadius: BorderRadius.circular(3),
                child: LinearProgressIndicator(value: value, minHeight: 5),
              ),
            ],
          ),
        ),
        const SizedBox(width: 8),
        TextButton(onPressed: onStop, child: Text(context.l10n.speechStop)),
      ],
    ),
  );
}

class _Message extends StatelessWidget {
  const _Message({required this.text, this.action, this.onTap});
  final String text;
  final String? action;
  final VoidCallback? onTap;

  @override
  Widget build(BuildContext context) => Center(
    child: SingleChildScrollView(
      padding: const EdgeInsets.all(32),
      child: Column(
        spacing: 16,
        children: [
          Text(text, textAlign: TextAlign.center, style: const TextStyle(height: 1.5)),
          if (action case final a?) FilledButton(onPressed: onTap, child: Text(a)),
        ],
      ),
    ),
  );
}
