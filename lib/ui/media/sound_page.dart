import 'dart:async';
import 'dart:io';

import 'package:material_ui/material_ui.dart';

import '../../core/app_state.dart';
import '../../core/fs.dart';
import '../../core/media_tools.dart';
import '../../l10n/l10n.dart';
import '../home/hub_tools.dart' show primaryRoot;
import '../pdf/pdf_save_sheet.dart' show announceChange;
import '../shrink/shrink_parts.dart' show ShrinkBody;
import '../widgets/common.dart';
import 'media_parts.dart';
import 'ringtone_page.dart';

/// Guarda só o som de um vídeo, inteiro ou um trecho.
class SoundPage extends StatefulWidget {
  const SoundPage({super.key, required this.path});
  final String path;

  @override
  State<SoundPage> createState() => _SoundPageState();
}

class _SoundPageState extends State<SoundPage> with MediaWork {
  final _box = GlobalKey<VideoBoxState>();
  late final _name = TextEditingController(text: '${mediaStem(baseName(widget.path))}.m4a');
  MediaInfo? _info;
  List<double>? _bars;
  Duration _from = Duration.zero, _to = Duration.zero;
  String? _bad, _nameError;
  int _visit = 0; // a onda da outra tela soltou as beiradas: a daqui as reserva de novo

  @override
  void initState() {
    super.initState();
    _load();
  }

  @override
  void dispose() {
    _name.dispose();
    super.dispose();
  }

  Future<void> _load() async {
    try {
      final v = await mediaInfo(widget.path);
      if (!mounted) return;
      if (!v.hasSound) {
        final l = context.l10n, lost = await hasUnreadableSound(widget.path, v);
        if (mounted) setState(() => _bad = lost ? l.mediaBadFile : l.mediaNoSound);
        return;
      }
      setState(() {
        _info = v;
        _to = v.length;
      });
    } on Object {
      if (mounted) setState(() => _bad = context.l10n.mediaBadVideo);
      return;
    }
    try {
      final bars = await soundWave(widget.path, 120);
      if (mounted) setState(() => _bars = bars);
    } on Object {
      // Sem a onda, as pontas e os tempos ainda servem.
    }
  }

  bool get _whole => _from == Duration.zero && _to == _info?.length;

  Future<void> _save() async {
    final l = context.l10n, nav = Navigator.of(context), messenger = ScaffoldMessenger.of(context);
    var name = _name.text.trim().replaceAll(RegExp(r'\.m4a$', caseSensitive: false), '');
    final error = validateName(name);
    setState(() => _nameError = error);
    if (error != null) return;
    name = '$name.m4a';
    _box.currentState?.pause();
    final saved = await start(l.soundTool, (run) async {
      final made = joinPath((await work).path, 'som-${DateTime.now().microsecondsSinceEpoch}.m4a');
      await saveSound(widget.path, made, from: _from, to: _to, run: run);
      final dir = joinPath(primaryRoot(), 'Music');
      await Directory(dir).create(recursive: true);
      final out = await uniquePath(dir, name);
      await File(made).copy(out);
      announceChange(out);
      return out;
    });
    if (saved == null) return;
    messenger.showSnackBar(SnackBar(content: Text(l.scanSavedTo(AppState.instance.friendlyPath(saved)))));
    if (mounted) nav.pop(saved);
  }

  Future<void> _ringtone() async {
    _box.currentState?.pause();
    await Navigator.of(context).push(
      MaterialPageRoute<void>(
        builder: (_) => RingtonePage(path: widget.path, range: _whole ? null : (_from, _to)),
      ),
    );
    if (mounted) setState(() => _visit++);
  }

  @override
  Widget build(BuildContext context) {
    final l = context.l10n, v = _info;
    if (_bad case final bad?) {
      return Scaffold(
        appBar: AppBar(title: Text(l.soundTool)),
        body: EmptyState(icon: Icons.music_off_rounded, title: bad),
      );
    }
    return guard(
      Scaffold(
        appBar: AppBar(title: Text(l.soundTool)),
        body: ShrinkBody(
          buttons: busy
              ? progressBar(l.soundSaving)
              : MediaPair(
                  icon: Icons.notifications_rounded,
                  label: l.soundRingtone,
                  onTap: v == null ? null : _ringtone,
                  mainIcon: Icons.music_note_rounded,
                  mainLabel: l.soundSave,
                  onMain: v == null ? null : _save,
                ),
          children: [
            VideoBox(key: _box, path: widget.path, info: v),
            Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Text(l.soundPart, style: const TextStyle(fontWeight: FontWeight.w600)),
                const SizedBox(height: 3),
                SoundTrim(
                  key: ValueKey(_visit),
                  bars: _bars,
                  total: v?.length ?? const Duration(seconds: 1),
                  from: _from,
                  to: v == null ? const Duration(seconds: 1) : _to,
                  whole: v == null ? '…' : l.soundWhole(mediaClock(v.length)),
                  onChanged: (a, b) {
                    if (v == null || busy) return;
                    setState(() {
                      _from = a;
                      _to = b;
                    });
                  },
                  // Soltou: ouve o que escolheu.
                  onEnd: () => v == null || busy ? null : unawaited(_box.currentState?.play(from: _from, to: _to)),
                ),
              ],
            ),
            TextField(
              controller: _name,
              enabled: !busy,
              onChanged: (_) {
                if (_nameError != null) setState(() => _nameError = null);
              },
              decoration: InputDecoration(labelText: l.name, errorText: _nameError),
            ),
          ],
        ),
      ),
    );
  }
}
