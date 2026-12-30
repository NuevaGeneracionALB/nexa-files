import 'package:material_ui/material_ui.dart';

import '../../core/file_kinds.dart';
import '../../core/media_tools.dart';
import '../../core/song_tags.dart';
import '../../core/video_turn.dart';
import '../../l10n/l10n.dart';
import 'ringtone_page.dart';
import 'shrink_video_page.dart';
import 'song_tags_page.dart';
import 'sound_page.dart';
import 'split_video_page.dart';
import 'turn_video_page.dart';

/// Uma ferramenta de vídeo ou música: o que mostrar no menu e a tela que abre.
class MediaAction {
  const MediaAction(this.id, this.icon, this.label, this.page);
  final String id;
  final IconData icon;
  final String label;
  final Widget Function(String path) page;

  Future<void> open(BuildContext context, String path) =>
      Navigator.of(context).push(MaterialPageRoute<void>(builder: (_) => page(path)));
}

/// O que dá para fazer com [path] neste aparelho.
List<MediaAction> mediaActions(AppLocalizations l, String path) {
  final kind = FileKind.of(path), ext = extensionOf(path);
  return [
    if (kind == FileKind.video) ...[
      if (mediaToolsSupported) ...[
        MediaAction('shrink', Icons.compress_rounded, l.shrinkTool, (p) => ShrinkVideoPage(path: p)),
        MediaAction('split', Icons.splitscreen_rounded, l.splitAction, (p) => SplitVideoPage(path: p)),
      ],
      if (mediaToolsSupported || turnableExts.contains(ext))
        MediaAction('turn', Icons.rotate_right_rounded, l.turnTool, (p) => TurnVideoPage(path: p)),
      if (mediaToolsSupported) MediaAction('sound', Icons.music_note_rounded, l.soundTool, (p) => SoundPage(path: p)),
    ],
    if (kind == FileKind.audio) ...[
      if (mediaToolsSupported)
        MediaAction('ringtone', Icons.content_cut_rounded, l.ringtoneTool, (p) => RingtonePage(path: p)),
      if (taggableExts.contains(ext)) MediaAction('tags', Icons.edit_rounded, l.songTool, (p) => SongTagsPage(path: p)),
    ],
  ];
}
