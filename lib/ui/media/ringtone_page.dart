import 'dart:async';
import 'dart:io';
import 'dart:math';

import 'package:material_ui/material_ui.dart';
import 'package:video_player/video_player.dart';

import '../../core/fs.dart';
import '../../core/media_tools.dart';
import '../../core/thumbs.dart';
import '../../l10n/l10n.dart';
import '../home/hub_tools.dart' show primaryRoot;
import '../pdf/pdf_save_sheet.dart' show announceChange;
import '../shrink/shrink_parts.dart' show ShrinkBody;
import '../viewers/music_actions.dart' show applyRingtone, ringtoneAllowed;
import '../widgets/common.dart';
import '../widgets/line_icon.dart';
import 'media_parts.dart';

/// O trecho de [size] mais forte da música: costuma ser o refrão. Diferença pequena não conta: vale o primeiro.
Duration loudestStart(List<double> bars, Duration total, Duration size) {
  if (bars.isEmpty || total <= size) return Duration.zero;
  final n = max(1, (bars.length * size.inMicroseconds / total.inMicroseconds).round());
  var sum = bars.take(n).fold(0.0, (s, v) => s + v), best = sum, at = 0;
  for (var i = n; i < bars.length; i++) {
    sum += bars[i] - bars[i - n];
    if (sum > best * 1.02 + 1e-6) (best, at) = (sum, i - n + 1);
  }
  final start = total * (at / bars.length), last = total - size;
  return Duration(seconds: (start > last ? last : start).inSeconds);
}

/// Escolhe um trecho da música e põe como toque, alarme ou notificação.
class RingtonePage extends StatefulWidget {
  const RingtonePage({super.key, required this.path, this.range});
  final String path;
  final (Duration, Duration)? range;

  @override
  State<RingtonePage> createState() => _RingtonePageState();
}

class _RingtonePageState extends State<RingtonePage> with MediaWork {
  static const _size = Duration(seconds: 30), _short = Duration(seconds: 5), _fade = Duration(seconds: 2);
  late final _cover = mediaThumb(widget.path, 192);
  MediaInfo? _info;
  List<double>? _bars;
  late Duration _from = widget.range?.$1 ?? Duration.zero, _to = widget.range?.$2 ?? _size;
  late bool _touched = widget.range != null; // a pessoa já escolheu: nada muda sozinho
  bool _in = true, _out = true;
  String _type = 'ringtone';
  String? _bad;
  VideoPlayerController? _player;
  Timer? _tick;
  Duration? _at;

  @override
  void initState() {
    super.initState();
    _load();
  }

  @override
  void dispose() {
    _tick?.cancel();
    _player?.dispose();
    super.dispose();
  }

  Future<void> _load() async {
    try {
      final v = await mediaInfo(widget.path);
      if (!mounted) return;
      if (!v.hasSound) return setState(() => _bad = context.l10n.mediaNoSound);
      setState(() {
        _info = v;
        if (_to > v.length) _to = v.length;
      });
    } on Object {
      if (mounted) setState(() => _bad = context.l10n.mediaBadFile);
      return;
    }
    try {
      final bars = await soundWave(widget.path, 120);
      if (!mounted) return;
      setState(() {
        _bars = bars;
        if (!_touched && _at == null) _suggest();
      });
    } on Object {
      // Sem a onda, as pontas e os tempos ainda servem.
    }
  }

  void _suggest() {
    final total = _info!.length, want = _type == 'notification' ? _short : _size;
    final size = want > total ? total : want;
    _from = loudestStart(_bars ?? const [], total, size);
    _to = _from + size;
  }

  /// Nunca mais que um terço do trecho em cada ponta.
  Duration _fadeOf(bool on) {
    if (!on) return Duration.zero;
    final third = (_to - _from) ~/ 3;
    return third < _fade ? third : _fade;
  }

  Future<void> _listen() async {
    if (_at != null) return _stop();
    setState(() => _at = _from);
    var c = _player;
    try {
      if (c == null) {
        c = VideoPlayerController.file(File(widget.path));
        _player = c;
        await c.initialize();
      }
      if (!mounted || _at == null) return;
      await c.setVolume(_in ? 0 : 1);
      await c.seekTo(_from);
      await c.play();
    } on Object {
      if (mounted) {
        setState(() => _at = null);
        showSnack(context, context.l10n.mediaBadFile);
      }
      return;
    }
    if (!mounted || _at == null) return c.pause();
    final player = c, clock = Stopwatch()..start(), start = _from;
    // O player só avisa a posição de vez em quando; o volume precisa subir liso.
    _tick = Timer.periodic(const Duration(milliseconds: 50), (_) {
      final now = start + clock.elapsed, fadeIn = _fadeOf(_in), fadeOut = _fadeOf(_out);
      if (now >= _to) return _stop();
      var gain = 1.0;
      if (fadeIn > Duration.zero) gain = min(gain, (now - start).inMicroseconds / fadeIn.inMicroseconds);
      if (fadeOut > Duration.zero) gain = min(gain, (_to - now).inMicroseconds / fadeOut.inMicroseconds);
      player.setVolume(gain.clamp(0.0, 1.0));
      setState(() => _at = now);
    });
  }

  void _stop() {
    _tick?.cancel();
    _player?.pause();
    if (mounted) setState(() => _at = null);
  }

  Future<void> _apply() async {
    _stop();
    // Pergunta antes de cortar: sem a permissão, o arquivo ficaria à toa.
    if (!await ringtoneAllowed(context) || !mounted) return;
    final l = context.l10n, type = _type, nav = Navigator.of(context), messenger = ScaffoldMessenger.of(context);
    final saved = await start(l.ringtoneTool, (run) async {
      final made = joinPath((await work).path, 'toque-${DateTime.now().microsecondsSinceEpoch}.m4a');
      await saveSound(widget.path, made, from: _from, to: _to, fadeIn: _fadeOf(_in), fadeOut: _fadeOf(_out), run: run);
      final folder = switch (type) {
        'alarm' => 'Alarms',
        'notification' => 'Notifications',
        _ => 'Ringtones',
      };
      final dir = joinPath(primaryRoot(), folder);
      await Directory(dir).create(recursive: true);
      final out = await uniquePath(dir, '${mediaStem(baseName(widget.path))}.m4a');
      await File(made).copy(out);
      announceChange(out);
      return out;
    });
    if (saved == null || !mounted) return;
    final done = await applyRingtone(context, saved, type);
    if (done == null) return;
    messenger
      ..hideCurrentSnackBar()
      ..showSnackBar(SnackBar(content: Text(done)));
    if (mounted) nav.pop();
  }

  @override
  Widget build(BuildContext context) {
    final l = context.l10n, v = _info, scheme = Theme.of(context).colorScheme;
    if (_bad case final bad?) {
      return Scaffold(
        appBar: AppBar(title: Text(l.ringtoneTool)),
        body: EmptyState(icon: Icons.music_off_rounded, title: bad),
      );
    }
    Widget toggle(String text, {required bool value, required void Function(bool) onChanged}) => SwitchListTile(
      contentPadding: EdgeInsets.zero,
      title: Text(text, style: const TextStyle(fontSize: 15, fontWeight: FontWeight.w500)),
      value: value,
      onChanged: busy ? null : onChanged,
    );
    return guard(
      Scaffold(
        appBar: AppBar(title: Text(l.ringtoneTool)),
        body: ShrinkBody(
          buttons: busy
              ? progressBar(l.ringtoneMaking)
              : MediaPair(
                  icon: _at == null ? Icons.play_arrow_rounded : Icons.stop_rounded,
                  label: _at == null ? l.ringtoneListen : l.speechStop,
                  onTap: v == null ? null : _listen,
                  mainIcon: Icons.notifications_rounded,
                  mainLabel: l.ringtoneSet,
                  onMain: v == null ? null : _apply,
                ),
          children: [
            Row(
              spacing: 14,
              children: [
                ClipRRect(
                  borderRadius: BorderRadius.circular(16),
                  child: Container(
                    width: 72,
                    height: 72,
                    color: scheme.secondaryContainer,
                    child: FutureBuilder(
                      future: _cover,
                      builder: (_, s) => s.data == null
                          ? LineIcon(Icons.music_note_rounded, size: 30, color: scheme.primary)
                          : Image.memory(s.data!, fit: BoxFit.cover),
                    ),
                  ),
                ),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    spacing: 3,
                    children: [
                      Text(
                        v?.title ?? mediaStem(baseName(widget.path)),
                        maxLines: 2,
                        overflow: TextOverflow.ellipsis,
                        style: const TextStyle(fontSize: 17, fontWeight: FontWeight.w600),
                      ),
                      if (v != null)
                        Text(
                          [?v.artist, mediaClock(v.length)].join(' · '),
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(fontSize: 12.5, color: scheme.onSurfaceVariant),
                        ),
                    ],
                  ),
                ),
              ],
            ),
            SoundTrim(
              bars: _bars,
              total: v?.length ?? _size,
              from: _from,
              to: _to,
              position: _at,
              onChanged: (a, b) {
                if (v == null || busy) return;
                if (_at != null) _stop();
                setState(() {
                  _touched = true;
                  _from = a;
                  _to = b;
                });
              },
            ),
            Column(
              children: [
                const Divider(height: 1),
                toggle(l.ringtoneFadeIn, value: _in, onChanged: (v) => setState(() => _in = v)),
                const Divider(height: 1),
                toggle(l.ringtoneFadeOut, value: _out, onChanged: (v) => setState(() => _out = v)),
              ],
            ),
            Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Text(l.ringtoneUse, style: const TextStyle(fontWeight: FontWeight.w600)),
                const SizedBox(height: 9),
                SegmentedButton<String>(
                  showSelectedIcon: false,
                  segments: [
                    for (final (id, text) in [
                      ('ringtone', l.ringtoneCall),
                      ('alarm', l.ringtoneAlarm),
                      ('notification', l.ringtoneNotice),
                    ])
                      ButtonSegment(
                        value: id,
                        label: FittedBox(fit: BoxFit.scaleDown, child: Text(text, maxLines: 1)),
                      ),
                  ],
                  selected: {_type},
                  onSelectionChanged: busy
                      ? null
                      : (s) {
                          if (_at != null) _stop();
                          setState(() {
                            _type = s.first;
                            if (!_touched && v != null) _suggest();
                          });
                        },
                ),
              ],
            ),
          ],
        ),
      ),
    );
  }
}
