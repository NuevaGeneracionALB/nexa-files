import 'dart:async';
import 'dart:io';

import 'package:material_ui/material_ui.dart';
import 'package:share_plus/share_plus.dart';

import '../../core/app_state.dart';
import '../../core/format.dart';
import '../../core/fs.dart';
import '../../core/media_tools.dart';
import '../../l10n/l10n.dart';
import '../pdf/pdf_save_sheet.dart' show announceChange, savePlaceFor;
import '../shrink/shrink_parts.dart';
import '../widgets/common.dart';
import 'media_parts.dart';

const _mb = 1024 * 1024;
const _limits = [16, 25, 64, 100];

/// Reduz um vídeo pela qualidade ou para caber em um limite. Salva uma cópia; o original fica.
class ShrinkVideoPage extends StatefulWidget {
  const ShrinkVideoPage({super.key, required this.path});
  final String path;

  @override
  State<ShrinkVideoPage> createState() => _ShrinkVideoPageState();
}

class _ShrinkVideoPageState extends State<ShrinkVideoPage> with MediaWork {
  final _box = GlobalKey<VideoBoxState>();
  MediaInfo? _info;
  bool _bad = false, _saving = false, _soundLost = false;
  VideoLevel? _level = VideoLevel.medium;
  int? _limit; // em bytes
  (String, int)? _done; // o arquivo pronto e o tamanho dele

  @override
  void initState() {
    super.initState();
    mediaInfo(widget.path).then(
      (v) {
        if (!mounted) return;
        setState(() => v.width > 0 ? _info = v : _bad = true);
        hasUnreadableSound(widget.path, v).then((lost) {
          if (mounted && lost) setState(() => _soundLost = true);
        });
      },
      onError: (Object _) {
        if (mounted) setState(() => _bad = true);
      },
    );
  }

  VideoPlan? get _plan {
    final v = _info, limit = _limit;
    if (v == null) return null;
    return limit != null ? VideoPlan.fit(v, limit) : VideoPlan.level(v, _level!);
  }

  void _set({VideoLevel? level, int? limit}) {
    if (busy) return;
    if (_done case (final file, _)? when !shared) unawaited(File(file).delete().catchError((_) => File(file)));
    setState(() {
      _level = level;
      _limit = limit;
      _done = null;
    });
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
    if (text != null && mounted) _set(limit: (parse(text)! * _mb).round());
  }

  Future<void> _go() async {
    final v = _info!, plan = _plan!, limit = _limit;
    _box.currentState?.pause();
    final done = await start(context.l10n.videoShrinkTool, (run) async {
      final out = joinPath((await work).path, '${DateTime.now().microsecondsSinceEpoch}.mp4');
      return (out, await shrinkVideo(widget.path, out, v, plan, run, limit: limit));
    });
    if (done != null) setState(() => _done = done);
  }

  String get _name => '${context.l10n.shrinkFileName(mediaStem(baseName(widget.path)))}.mp4';

  Future<void> _finish(Future<void> Function(String file) work) async {
    setState(() => _saving = true);
    try {
      await work(_done!.$1);
    } on Object catch (e) {
      if (mounted) showSnack(context, context.l10n.mediaFailed(mediaError(context.l10n, e)));
    } finally {
      if (mounted) setState(() => _saving = false);
    }
  }

  Future<void> _save() => _finish((file) async {
    final l = context.l10n, nav = Navigator.of(context), messenger = ScaffoldMessenger.of(context), name = _name;
    final dir = savePlaceFor(widget.path);
    await Directory(dir).create(recursive: true);
    final out = await uniquePath(dir, name);
    await File(file).copy(out);
    // Na galeria, a cópia fica ao lado do original.
    await File(out).setLastModified(await File(widget.path).lastModified()).catchError((_) {});
    announceChange(out);
    messenger.showSnackBar(SnackBar(content: Text(l.scanSavedTo(AppState.instance.friendlyPath(out)))));
    nav.pop(out);
  });

  Future<void> _share() => _finish((file) async {
    final dir = await Directory(joinPath((await work).path, 'enviar')).create();
    final named = joinPath(dir.path, _name);
    if (!File(named).existsSync() || File(named).lengthSync() != File(file).lengthSync()) await File(file).copy(named);
    shared = true;
    await SharePlus.instance.share(ShareParams(files: [XFile(named)]));
  });

  String _hint(AppLocalizations l) {
    if (_limit != null) return l.shrinkFitHint;
    final lines = _plan?.lines;
    final text = switch (_level!) {
      VideoLevel.high => l.videoHighHint,
      VideoLevel.medium => l.videoMediumHint,
      VideoLevel.low => l.videoLowHint,
    };
    return lines == null ? text : '${lines}p. $text';
  }

  @override
  Widget build(BuildContext context) {
    final l = context.l10n, scheme = Theme.of(context).colorScheme, v = _info, plan = _plan;
    final limit = _limit, done = _done;
    final title = shrinkTitle(
      context,
      l.videoShrinkTool,
      [baseName(widget.path), if (v != null) mediaClock(v.length)].join(' · '),
    );
    if (_bad) {
      return Scaffold(
        appBar: AppBar(title: title),
        body: EmptyState(icon: Icons.videocam_off_rounded, title: l.mediaBadVideo),
      );
    }
    final after = done?.$2 ?? plan?.bytes;
    final good = v != null && after! < v.bytes * .97 && (done != null || plan!.worthIt(v));
    final known = _limits.any((n) => limit == n * _mb);
    String size(int bytes) => formatBytes(bytes).replaceAll(RegExp(r'[.,]0+(?=\s)'), '');
    String percent() => l.shrinkPercent(((1 - after! / v!.bytes) * 100).round());
    return guard(
      Scaffold(
        appBar: AppBar(title: title),
        body: ShrinkBody(
          buttons: busy
              ? progressBar(l.videoShrinking)
              : done != null && good
              ? ShrinkButtons(onShare: _saving ? null : _share, onSave: _saving ? null : _save)
              : MediaButton(
                  icon: Icons.compress_rounded,
                  label: l.videoShrinkAction,
                  onTap: good && done == null ? _go : null,
                ),
          children: [
            ShrinkSizes(
              before: v?.bytes ?? File(widget.path).lengthSync(),
              after: after,
              about: done == null,
              good: good && (limit == null || (done == null ? plan!.fits : done.$2 <= limit)),
              note: v == null
                  ? null
                  : !good
                  ? l.videoSmall
                  : limit != null && (done == null ? !plan!.fits : done.$2 > limit)
                  ? l.shrinkSmallest(size(limit))
                  : limit != null && done != null
                  ? '${l.shrinkFits(size(limit))} · ${percent()}'
                  : percent(),
            ),
            if (_soundLost) MediaWarning(l.videoSoundLost),
            VideoBox(key: _box, path: widget.path, info: v),
            Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Text(l.videoQuality, style: const TextStyle(fontWeight: FontWeight.w600)),
                const SizedBox(height: 9),
                SegmentedButton<VideoLevel>(
                  showSelectedIcon: false,
                  emptySelectionAllowed: true,
                  segments: [
                    ButtonSegment(value: VideoLevel.high, label: Text(l.videoHigh)),
                    ButtonSegment(value: VideoLevel.medium, label: Text(l.videoMedium)),
                    ButtonSegment(value: VideoLevel.low, label: Text(l.videoLow)),
                  ],
                  selected: {?_level},
                  // No meio do trabalho não muda (_set recusa), mas a escolha continua à vista.
                  onSelectionChanged: (v) {
                    if (v.isNotEmpty) _set(level: v.first);
                  },
                ),
                const SizedBox(height: 9),
                Text(_hint(l), style: TextStyle(fontSize: 12.5, color: scheme.onSurfaceVariant)),
              ],
            ),
            Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(l.shrinkFit, style: const TextStyle(fontWeight: FontWeight.w600)),
                const SizedBox(height: 9),
                Wrap(
                  spacing: 7,
                  runSpacing: 7,
                  children: [
                    for (final n in _limits)
                      ChoiceChip(
                        showCheckmark: false,
                        // Sem a unidade, os cinco cabem em uma linha.
                        label: Text(n < 100 ? '$n MB' : '$n', semanticsLabel: '$n MB'),
                        selected: limit == n * _mb,
                        // Já cabe: não há o que fazer.
                        onSelected: busy || v == null || v.bytes <= n * _mb ? null : (_) => _set(limit: n * _mb),
                      ),
                    ChoiceChip(
                      showCheckmark: false,
                      tooltip: l.shrinkFitOther,
                      label: Text(limit == null || known ? '…' : size(limit)),
                      selected: limit != null && !known,
                      onSelected: busy || v == null ? null : (_) => _otherLimit(),
                    ),
                  ],
                ),
              ],
            ),
          ],
        ),
      ),
    );
  }
}
