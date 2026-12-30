import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:material_ui/material_ui.dart';
import 'package:share_plus/share_plus.dart';

import '../../core/app_state.dart';
import '../../core/fs.dart';
import '../../core/media_tools.dart';
import '../../core/thumbs.dart';
import '../../l10n/l10n.dart';
import '../pdf/pdf_save_sheet.dart' show announceChange, savePlaceFor;
import '../shrink/shrink_parts.dart' show ShrinkBody, ShrinkButtons;
import '../widgets/common.dart';
import 'media_parts.dart';

const _sizes = [30, 60, 90];

/// Corta um vídeo longo em partes seguidas, para postar na ordem.
class SplitVideoPage extends StatefulWidget {
  const SplitVideoPage({super.key, required this.path});
  final String path;

  @override
  State<SplitVideoPage> createState() => _SplitVideoPageState();
}

class _SplitVideoPageState extends State<SplitVideoPage> with MediaWork {
  final _box = GlobalKey<VideoBoxState>();
  MediaInfo? _info;
  bool _bad = false, _soundLost = false;
  int _each = 90;
  SplitPlan? _plan, _full; // [_full]: como era antes de juntar a última
  final _stills = <Duration, Future<Uint8List?>>{};
  (SplitPlan, List<String>)? _done;

  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load() async {
    try {
      final v = await mediaInfo(widget.path);
      if (!mounted) return;
      if (v.width == 0) return setState(() => _bad = true);
      setState(() => _info = v);
      hasUnreadableSound(widget.path, v).then((lost) {
        if (mounted && lost) setState(() => _soundLost = true);
      });
      // Já começa em um tamanho que divide.
      await _set(_sizes.lastWhere((s) => s + .5 < v.seconds, orElse: () => (v.seconds / 2).ceil()));
    } on Object {
      if (mounted) setState(() => _bad = true);
    }
  }

  Future<void> _set(int seconds) async {
    if (busy) return;
    setState(() {
      _each = seconds;
      _plan = _full = null;
    });
    SplitPlan plan;
    final each = Duration(seconds: seconds), total = _info!.length;
    try {
      plan = await planSplit(widget.path, each, total);
    } on Object {
      plan = SplitPlan.every(each, total);
    }
    if (mounted && _each == seconds) setState(() => _plan = plan);
  }

  Future<void> _other() async {
    final l = context.l10n, most = _info!.length.inSeconds;
    final text = await promptText(
      context,
      l.splitEach,
      label: l.splitSeconds,
      validate: (t) {
        final n = int.tryParse(t.trim());
        return n == null || n < 3 || n >= most ? l.splitInvalid(most - 1) : null;
      },
    );
    if (text != null && mounted) await _set(int.parse(text.trim()));
  }

  Future<List<String>?> _make() async {
    final plan = _plan!;
    if (_done case (final p, final files)? when identical(p, plan)) return files;
    _box.currentState?.pause();
    final l = context.l10n, stem = mediaStem(baseName(widget.path));
    final files = await start(l.splitTool, (run) async {
      final dir = await Directory(joinPath((await work).path, '${DateTime.now().microsecondsSinceEpoch}'))
          .create(recursive: true);
      final outs = [for (var i = 1; i <= plan.count; i++) joinPath(dir.path, '${l.splitName(stem, i)}.mp4')];
      await splitVideo(widget.path, outs, plan, _info!, run);
      return outs;
    });
    if (files != null) _done = (plan, files);
    return files;
  }

  Future<void> _share() async {
    final files = await _make();
    if (files == null || !mounted) return;
    shared = true;
    await SharePlus.instance.share(ShareParams(files: [for (final f in files) XFile(f)]));
  }

  Future<void> _save() async {
    final l = context.l10n, nav = Navigator.of(context), messenger = ScaffoldMessenger.of(context);
    final files = await _make();
    if (files == null) return;
    try {
      final dir = savePlaceFor(widget.path), now = DateTime.now();
      await Directory(dir).create(recursive: true);
      for (final (i, f) in files.indexed) {
        final out = await uniquePath(dir, baseName(f));
        await File(f).copy(out);
        // A galeria mostra a mais nova primeiro: assim a parte 1 vem antes da 2.
        await File(out).setLastModified(now.subtract(Duration(seconds: i))).catchError((_) {});
        announceChange(out);
      }
      messenger.showSnackBar(SnackBar(content: Text(l.splitSaved(files.length, AppState.instance.friendlyPath(dir)))));
      if (mounted) nav.pop();
    } on Object catch (e) {
      if (mounted) showSnack(context, l.mediaFailed(mediaError(l, e)));
    }
  }

  Widget _part(SplitPlan plan, int i) {
    final l = context.l10n, at = plan.starts[i], length = plan.lengthOf(i);
    final still = _stills[at] ??= videoFrameAt(widget.path, at + const Duration(milliseconds: 300), px: 320);
    return Semantics(
      button: true,
      label: l.splitPlayPart(i + 1),
      excludeSemantics: true,
      child: Material(
        clipBehavior: Clip.antiAlias,
        color: Theme.of(context).colorScheme.surfaceContainerHighest,
        borderRadius: BorderRadius.circular(14),
        child: InkWell(
          onTap: () => _box.currentState?.play(from: at, to: at + length),
          child: SizedBox(
            width: 80,
            height: 118,
            child: Stack(
              fit: StackFit.expand,
              children: [
                FutureBuilder(
                  future: still,
                  builder: (_, s) => s.data == null
                      ? const SizedBox.shrink()
                      : Image.memory(s.data!, fit: BoxFit.cover, gaplessPlayback: true),
                ),
                Positioned(left: 7, top: 7, child: MediaTag('${i + 1}')),
                Positioned(left: 7, bottom: 7, child: MediaTag(mediaClock(length))),
              ],
            ),
          ),
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final l = context.l10n, v = _info, plan = _plan;
    final scheme = Theme.of(context).colorScheme;
    if (_bad || v != null && v.seconds < 6) {
      return Scaffold(
        appBar: AppBar(title: Text(l.splitTool)),
        body: EmptyState(icon: Icons.videocam_off_rounded, title: _bad ? l.mediaBadVideo : l.splitShort),
      );
    }
    final can = plan != null && plan.count > 1;
    return guard(
      Scaffold(
        appBar: AppBar(title: Text(l.splitTool)),
        body: ShrinkBody(
          buttons: busy
              ? progressBar(l.splitting)
              : ShrinkButtons(onShare: can ? _share : null, onSave: can ? _save : null, saveLabel: l.splitSave),
          children: [
            if (_soundLost) MediaWarning(l.videoSoundLost),
            VideoBox(key: _box, path: widget.path, info: v),
            Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(l.splitEach, style: const TextStyle(fontWeight: FontWeight.w600)),
                const SizedBox(height: 9),
                Wrap(
                  spacing: 7,
                  runSpacing: 7,
                  children: [
                    for (final s in _sizes)
                      ChoiceChip(
                        showCheckmark: false,
                        label: Text('$s s'),
                        selected: _each == s && v != null,
                        onSelected: busy || v == null || v.seconds <= s + .5 ? null : (_) => _set(s),
                      ),
                    ChoiceChip(
                      showCheckmark: false,
                      tooltip: l.splitOther,
                      label: Text(v == null || _sizes.contains(_each) ? '…' : '$_each s'),
                      selected: v != null && !_sizes.contains(_each),
                      onSelected: busy || v == null ? null : (_) => _other(),
                    ),
                  ],
                ),
              ],
            ),
            Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  plan == null ? l.splitReading : l.splitParts(plan.count),
                  style: const TextStyle(fontWeight: FontWeight.w600),
                ),
                const SizedBox(height: 9),
                SizedBox(
                  height: 118,
                  child: plan == null
                      ? null
                      : ListView.separated(
                          scrollDirection: Axis.horizontal,
                          itemCount: plan.count,
                          separatorBuilder: (_, _) => const SizedBox(width: 8),
                          itemBuilder: (_, i) => _part(plan, i),
                        ),
                ),
                if (plan != null && !busy && (plan.shortEnd || _full != null))
                  Padding(
                    padding: const EdgeInsets.only(top: 4),
                    child: Wrap(
                      crossAxisAlignment: WrapCrossAlignment.center,
                      children: [
                        if (_full == null)
                          Text(
                            l.splitShortEnd(soundSeconds(plan.lengthOf(plan.count - 1))),
                            style: TextStyle(fontSize: 12.5, color: scheme.onSurfaceVariant),
                          ),
                        TextButton(
                          onPressed: () => setState(() {
                            if (_full case final full?) {
                              _plan = full;
                              _full = null;
                            } else {
                              _full = plan;
                              _plan = plan.joinEnd();
                            }
                          }),
                          child: Text(_full == null ? l.splitJoin : l.splitUnjoin),
                        ),
                      ],
                    ),
                  ),
              ],
            ),
          ],
        ),
      ),
    );
  }
}
