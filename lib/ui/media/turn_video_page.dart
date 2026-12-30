import 'dart:io';

import 'package:material_ui/material_ui.dart';

import '../../core/app_state.dart';
import '../../core/file_kinds.dart' show extensionOf;
import '../../core/fs.dart';
import '../../core/media_tools.dart';
import '../../core/video_turn.dart';
import '../../l10n/l10n.dart';
import '../pdf/pdf_save_sheet.dart' show announceChange, savePlaceFor;
import '../shrink/shrink_parts.dart' show ShrinkBody;
import '../widgets/common.dart';
import '../widgets/line_icon.dart';
import 'media_parts.dart';

/// Conserta o vídeo gravado deitado. Salva uma cópia; o original fica.
class TurnVideoPage extends StatefulWidget {
  const TurnVideoPage({super.key, required this.path});
  final String path;

  @override
  State<TurnVideoPage> createState() => _TurnVideoPageState();
}

class _TurnVideoPageState extends State<TurnVideoPage> with MediaWork {
  final _box = GlobalKey<VideoBoxState>();
  MediaInfo? _info;
  int _turns = 0;

  @override
  void initState() {
    super.initState();
    mediaInfo(widget.path).then((v) {
      if (mounted) setState(() => _info = v);
    }, onError: (Object _) {}); // só ajusta a moldura: sem isso ainda dá para girar
  }

  Future<void> _save() async {
    final l = context.l10n, nav = Navigator.of(context), messenger = ScaffoldMessenger.of(context);
    _box.currentState?.pause();
    final stem = l.turnName(mediaStem(baseName(widget.path))), turns = _turns % 4;
    final saved = await start(l.turnTool, (run) async {
      final dir = savePlaceFor(widget.path), ext = extensionOf(widget.path);
      await Directory(dir).create(recursive: true);
      var out = await uniquePath(dir, '$stem.$ext');
      if (!turnableExts.contains(ext) || !await turnVideo(widget.path, out, turns)) {
        // O formato não guarda o giro: o vídeo é refeito.
        final made = joinPath((await work).path, 'girado.mp4');
        await renderTurned(widget.path, made, turns, run);
        out = await uniquePath(dir, '$stem.mp4');
        await File(made).copy(out);
      }
      if (run.cancelled) {
        await File(out).delete().catchError((_) => File(out));
        throw const MediaCancelled();
      }
      await File(out).setLastModified(await File(widget.path).lastModified()).catchError((_) {});
      announceChange(out);
      return out;
    });
    if (saved == null) return;
    messenger.showSnackBar(SnackBar(content: Text(l.scanSavedTo(AppState.instance.friendlyPath(saved)))));
    if (mounted) nav.pop(saved);
  }

  @override
  Widget build(BuildContext context) {
    final l = context.l10n;
    Widget side(IconData icon, String label, int by) => Expanded(
      child: OutlinedButton.icon(
        style: OutlinedButton.styleFrom(minimumSize: const Size(0, 52)),
        onPressed: busy ? null : () => setState(() => _turns = (_turns + by) % 4),
        icon: LineIcon(icon, size: 20),
        label: Text(label, maxLines: 1, overflow: TextOverflow.ellipsis),
      ),
    );
    return guard(
      Scaffold(
        appBar: AppBar(title: Text(l.turnTool)),
        body: ShrinkBody(
          buttons: busy
              ? progressBar(l.turning)
              : MediaButton(icon: Icons.check_rounded, label: l.save, onTap: _turns == 0 ? null : _save),
          children: [
            VideoBox(
              key: _box,
              path: widget.path,
              info: _info,
              turns: _turns,
              framed: true,
              maxHeight: (MediaQuery.sizeOf(context).height * .5).clamp(180, 460),
            ),
            Row(
              spacing: 12,
              children: [
                side(Icons.rotate_left_rounded, l.turnLeft, 3),
                side(Icons.rotate_right_rounded, l.turnRight, 1),
              ],
            ),
          ],
        ),
      ),
    );
  }
}
