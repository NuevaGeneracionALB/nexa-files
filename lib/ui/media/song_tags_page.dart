import 'dart:async';
import 'dart:io';
import 'dart:isolate';
import 'dart:math';
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:image/image.dart' as img;
import 'package:material_ui/material_ui.dart';

import '../../core/file_kinds.dart';
import '../../core/fs.dart';
import '../../core/song_tags.dart';
import '../../core/thumbs.dart';
import '../../l10n/l10n.dart';
import '../pdf/pdf_save_sheet.dart' show announceChange;
import '../shrink/shrink_parts.dart' show ShrinkBody;
import '../viewers/now_playing.dart';
import '../widgets/common.dart';
import '../widgets/error_text.dart';
import '../widgets/file_picker_page.dart';
import '../widgets/line_icon.dart';
import 'media_parts.dart';

/// A foto cortada em quadrado, em JPEG de até 800 px: maior que isso só pesa em cada música.
Future<Uint8List> squareCover(String path) async {
  final buffer = await ui.ImmutableBuffer.fromUint8List(await File(path).readAsBytes());
  final source = await ui.ImageDescriptor.encoded(buffer), side = min(source.width, source.height);
  final scale = min(1.0, 800 / side);
  final codec = await source.instantiateCodec(targetWidth: (source.width * scale).round());
  final image = (await codec.getNextFrame()).image, w = image.width, h = image.height;
  final raw = (await image.toByteData())!.buffer;
  image.dispose();
  codec.dispose();
  source.dispose();
  buffer.dispose();
  return Isolate.run(() {
    final all = img.Image.fromBytes(width: w, height: h, bytes: raw, numChannels: 4), n = min(w, h);
    return img.encodeJpg(img.copyCrop(all, x: (w - n) ~/ 2, y: (h - n) ~/ 2, width: n, height: n), quality: 88);
  });
}

/// As músicas da mesma pasta que dá para editar, com [path] no meio.
Future<List<String>> songsBeside(String path) async {
  final all = await Directory(parentOf(path)).list().where((e) => e is File).map((e) => e.path).toList();
  return [
    for (final p in all)
      if (taggableExts.contains(extensionOf(p)) && !baseName(p).startsWith('.')) p,
  ];
}

/// Corrige nome, artista, álbum, faixa e capa. Muda a própria música, e não uma cópia; o som não é tocado.
class SongTagsPage extends StatefulWidget {
  const SongTagsPage({super.key, required this.path});
  final String path;

  @override
  State<SongTagsPage> createState() => _SongTagsPageState();
}

class _SongTagsPageState extends State<SongTagsPage> {
  final _title = TextEditingController(), _artist = TextEditingController();
  final _album = TextEditingController(), _track = TextEditingController();
  SongTags? _old;
  Uint8List? _cover; // a nova, se trocou
  List<String> _beside = const [];
  bool _all = false, _bad = false, _saving = false, _picking = false;
  double _progress = 0;

  @override
  void initState() {
    super.initState();
    _load();
  }

  @override
  void dispose() {
    for (final c in [_title, _artist, _album, _track]) {
      c.dispose();
    }
    super.dispose();
  }

  Future<void> _load() async {
    try {
      final t = await readSongTags(widget.path);
      if (!mounted) return;
      _title.text = t.title;
      _artist.text = t.artist;
      _album.text = t.album;
      _track.text = t.track;
      setState(() => _old = t);
      final beside = await songsBeside(widget.path);
      if (mounted) setState(() => _beside = beside);
    } on Object {
      if (mounted) setState(() => _old == null ? _bad = true : null);
    }
  }

  bool get _changed {
    final o = _old;
    return o != null &&
        (_cover != null ||
            _title.text.trim() != o.title ||
            _artist.text.trim() != o.artist ||
            _album.text.trim() != o.album ||
            _track.text.trim() != o.track);
  }

  Future<void> _pickCover() async {
    final picked = await pickFiles(context, FileKind.image, title: context.l10n.songPickCover);
    if (picked == null || picked.isEmpty || !mounted) return;
    setState(() => _picking = true);
    try {
      final cover = await squareCover(picked.first);
      if (mounted) setState(() => _cover = cover);
    } on Object {
      if (mounted) showSnack(context, context.l10n.songBadCover);
    } finally {
      if (mounted) setState(() => _picking = false);
    }
  }

  Future<void> _save() async {
    final l = context.l10n, nav = Navigator.of(context), messenger = ScaffoldMessenger.of(context), old = _old!;
    final others = _all
        ? [
            for (final p in _beside)
              if (p != widget.path) p,
          ]
        : const <String>[];
    if (others.isNotEmpty) {
      final ok = await confirm(context, l.songAllTitle(others.length), l.songAllBody, ok: l.songAllOk);
      if (!ok || !mounted) return;
    }
    String? changed(TextEditingController c, String was) => c.text.trim() == was ? null : c.text.trim();
    String? filled(TextEditingController c) => c.text.trim().isEmpty ? null : c.text.trim();
    // Nas outras, campo vazio não apaga nada.
    final shared = SongEdit(artist: filled(_artist), album: filled(_album), cover: _cover ?? old.cover);
    final mine = SongEdit(
      title: changed(_title, old.title),
      artist: changed(_artist, old.artist),
      album: changed(_album, old.album),
      track: changed(_track, old.track),
      cover: _cover,
    );
    setState(() {
      _saving = true;
      _progress = 0;
    });
    var done = 0;
    Object? failed;
    final paths = [widget.path, ...others];
    for (final (i, p) in paths.indexed) {
      try {
        await writeSongTags(p, i == 0 ? mine : shared);
        forgetThumb(p);
        NowPlaying.instance.retag(p, i == 0 ? mine : shared);
        announceChange(p);
        done++;
      } on Object catch (e) {
        failed ??= e;
      }
      if (mounted) setState(() => _progress = (i + 1) / paths.length);
    }
    messenger
      ..hideCurrentSnackBar()
      ..showSnackBar(
        SnackBar(
          content: Text(
            failed == null
                ? l.songSaved(done)
                : done > 0
                ? l.songSavedSome(done, paths.length - done)
                : l.mediaFailed(failed is SongTagsUnsupported ? l.songUnsupported : describeError(failed)),
          ),
        ),
      );
    if (!mounted) return;
    setState(() => _saving = false);
    if (done > 0) nav.pop(true);
  }

  @override
  Widget build(BuildContext context) {
    final l = context.l10n, scheme = Theme.of(context).colorScheme, old = _old;
    if (_bad) {
      return Scaffold(
        appBar: AppBar(title: Text(l.songTool)),
        body: EmptyState(icon: Icons.music_off_rounded, title: l.songUnsupported),
      );
    }
    Widget field(TextEditingController c, String label, {bool number = false, bool last = false}) => TextField(
      controller: c,
      enabled: old != null && !_saving,
      keyboardType: number ? TextInputType.number : null,
      textInputAction: last ? TextInputAction.done : TextInputAction.next,
      textCapitalization: number ? TextCapitalization.none : TextCapitalization.words,
      onChanged: (_) => setState(() {}),
      decoration: InputDecoration(labelText: label),
    );
    final cover = _cover ?? old?.cover;
    return PopScope(
      canPop: !_saving, // no meio, algumas músicas ficariam mudadas e outras não
      child: Scaffold(
        appBar: AppBar(title: Text(l.songTool)),
        body: ShrinkBody(
          buttons: _saving
              ? MediaProgress(label: l.songSaving, value: _progress)
              : MediaButton(
                  icon: Icons.check_rounded,
                  label: l.save,
                  onTap: old != null && (_changed || _all) && !_picking ? _save : null,
                ),
          children: [
            Center(
              child: Semantics(
                button: true,
                label: l.songChangeCover,
                excludeSemantics: true,
                child: Material(
                  color: scheme.secondaryContainer,
                  clipBehavior: Clip.antiAlias,
                  borderRadius: BorderRadius.circular(24),
                  child: InkWell(
                    onTap: old == null || _saving || _picking ? null : _pickCover,
                    child: SizedBox.square(
                      dimension: 170,
                      child: Stack(
                        fit: StackFit.expand,
                        children: [
                          if (cover != null)
                            Image.memory(
                              cover,
                              fit: BoxFit.cover,
                              gaplessPlayback: true,
                              errorBuilder: (_, _, _) => const SizedBox.shrink(),
                            )
                          else
                            Center(child: LineIcon(Icons.music_note_rounded, size: 60, color: scheme.primary)),
                          if (_picking) const Center(child: CircularProgressIndicator()),
                          Positioned(
                            right: 8,
                            bottom: 8,
                            child: Container(
                              width: 40,
                              height: 40,
                              decoration: BoxDecoration(
                                color: const Color(0xCC000000),
                                borderRadius: BorderRadius.circular(12),
                              ),
                              child: const LineIcon(Icons.photo_camera_rounded, size: 20, color: Colors.white),
                            ),
                          ),
                        ],
                      ),
                    ),
                  ),
                ),
              ),
            ),
            field(_title, l.name),
            field(_artist, l.songArtist),
            field(_album, l.songAlbum),
            field(_track, l.songTrack, number: true, last: true),
            if (_beside.length > 1)
              CheckboxListTile(
                contentPadding: EdgeInsets.zero,
                controlAffinity: ListTileControlAffinity.leading,
                title: Text(l.songAll(_beside.length), style: const TextStyle(fontSize: 14.5)),
                value: _all,
                onChanged: _saving ? null : (v) => setState(() => _all = v ?? false),
              ),
          ],
        ),
      ),
    );
  }
}
