import 'dart:async';

import 'package:material_ui/material_ui.dart';

import '../../core/app_state.dart';
import '../../core/file_kinds.dart';
import '../../core/format.dart';
import '../../core/storage_index.dart';
import '../../core/storage_index_service.dart';
import '../../core/whatsapp.dart';
import '../../l10n/l10n.dart';
import '../analysis/items_page.dart';
import '../floating_nav_bar.dart' show pageEnd;
import '../home/hub_tools.dart' show primaryRoot;
import '../widgets/common.dart';
import '../widgets/error_text.dart';
import '../widgets/line_icon.dart';

// Nível superior: a closure vai para o isolate do índice e só pode levar o caminho.
WaReport Function(StorageIndex) _report(String root) =>
    (i) => waReport(i, root, DateTime.now());

typedef _Look = ({IconData icon, Color color, String title, String Function(int n) count});

_Look _look(WaKind k, AppLocalizations l) => switch (k) {
  WaKind.videos => (icon: Icons.play_arrow_rounded, color: FileKind.video.accent, title: l.waVideos, count: l.nFiles),
  WaKind.photos => (icon: Icons.photo_rounded, color: FileKind.image.accent, title: l.waPhotos, count: l.nFiles),
  WaKind.audios => (icon: Icons.mic_rounded, color: const Color(0xFF10B981), title: l.waAudios, count: l.waVoice),
  WaKind.stickers => (
    icon: Icons.emoji_emotions_rounded,
    color: const Color(0xFFF43F5E),
    title: l.waStickers,
    count: l.nFiles,
  ),
  WaKind.documents => (
    icon: Icons.description_rounded,
    color: FileKind.document.accent,
    title: l.waDocuments,
    count: l.nFiles,
  ),
  WaKind.others => (icon: Icons.folder_rounded, color: const Color(0xFF64748B), title: l.waOthers, count: l.nFiles),
};

/// Tudo que o WhatsApp guardou, por tipo e tamanho; cada linha abre a lista para rever antes de apagar.
class WhatsAppCleanPage extends StatefulWidget {
  const WhatsAppCleanPage({super.key, @visibleForTesting this.root});
  final String? root;

  @override
  State<WhatsAppCleanPage> createState() => _WhatsAppCleanPageState();
}

class _WhatsAppCleanPageState extends State<WhatsAppCleanPage> {
  late final String _root = widget.root ?? primaryRoot();
  final _index = StorageIndexService.instance;
  WaReport? _data;
  Object? _error;
  IndexInfo? _seen;

  @override
  void initState() {
    super.initState();
    _index.addListener(_changed);
    unawaited(_load());
  }

  @override
  void dispose() {
    _index.removeListener(_changed);
    super.dispose();
  }

  void _changed() {
    if (_data != null && !identical(_seen, _index.indexFor(_root))) unawaited(_load());
  }

  Future<void> _load() async {
    try {
      final data = await _index.query(_root, _report(_root));
      if (!mounted) return;
      setState(() {
        _seen = _index.indexFor(_root);
        _data = data;
        _error = null;
      });
    } on Object catch (e) {
      if (mounted) setState(() => _error = e);
    }
  }

  void _open(Widget page) => Navigator.of(context).push(MaterialPageRoute<void>(builder: (_) => page));

  @override
  Widget build(BuildContext context) {
    final l = context.l10n;
    final data = _data;
    return Scaffold(
      appBar: AppBar(title: Text(l.waCleanTitle)),
      body: _error != null
          ? Center(
              child: Padding(
                padding: const EdgeInsets.all(32),
                child: Text(describeError(_error!), textAlign: TextAlign.center),
              ),
            )
          : data == null
          ? Center(
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [const CircularProgressIndicator(), const SizedBox(height: 16), Text(l.waReading)],
              ),
            )
          : data.kinds.isEmpty
          ? Center(
              child: Padding(
                padding: const EdgeInsets.all(32),
                child: Text(l.waNothing, textAlign: TextAlign.center),
              ),
            )
          : RefreshIndicator(
              onRefresh: () => _index.refresh(_root),
              child: ListView(
                padding: EdgeInsets.fromLTRB(16, 4, 16, pageEnd(context, extra: 24)),
                children: _rows(data, l),
              ),
            ),
    );
  }

  List<Widget> _rows(WaReport data, AppLocalizations l) {
    final kinds = data.kinds.entries.toList()..sort((a, b) => b.value.size.compareTo(a.value.size));
    final total = AppState.instance.volumes.where((v) => v.path == _root).firstOrNull?.total ?? 0;
    return [
      _Total(size: data.size, storage: total, parts: [for (final k in kinds) (_look(k.key, l).color, k.value.size)]),
      const SizedBox(height: 8),
      for (final MapEntry(key: kind, value: share) in kinds)
        _row(
          IconBadge(_look(kind, l).icon, _look(kind, l).color, size: 40),
          _look(kind, l).title,
          [_look(kind, l).count(share.count), if (share.sent > 0) l.waSent(share.sent)].join(' · '),
          formatBytes(share.size),
          () => _open(ItemsPage.whatsApp(_root, kind, _look(kind, l).title, l.waCleanTitle)),
        ),
      if (data.copies.count > 0 || data.old.count > 0) SectionHeader(l.waStart),
      if (data.copies.count > 0)
        _row(
          const SizedBox(width: 40, child: Center(child: LineIcon(Icons.file_copy_rounded))),
          l.waCopies,
          l.waCopiesHint,
          l.analysisUpTo(formatBytes(data.copies.size)),
          () => _open(ItemsPage.whatsAppCopies(_root)),
        ),
      if (data.old.count > 0)
        _row(
          const SizedBox(width: 40, child: Center(child: LineIcon(Icons.calendar_today_rounded))),
          l.waOld,
          l.waOldHint,
          formatBytes(data.old.size),
          () => _open(ItemsPage.whatsAppOld(_root)),
        ),
    ];
  }

  Widget _row(Widget icon, String title, String subtitle, String size, VoidCallback onTap) => LineRow(
    icon: icon,
    title: title,
    subtitle: subtitle,
    height: 62,
    trailing: ConstrainedBox(
      constraints: BoxConstraints(maxWidth: MediaQuery.sizeOf(context).width * .3),
      child: FittedBox(
        fit: BoxFit.scaleDown,
        child: Text(size, style: const TextStyle(fontSize: 13, fontWeight: FontWeight.w600)),
      ),
    ),
    onTap: onTap,
  );
}

class _Total extends StatelessWidget {
  const _Total({required this.size, required this.storage, required this.parts});
  final int size, storage;
  final List<(Color, int)> parts;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return Container(
      padding: const EdgeInsets.all(18),
      decoration: BoxDecoration(
        color: scheme.surfaceContainerHigh,
        borderRadius: BorderRadius.circular(22),
        border: Border.all(color: scheme.outlineVariant),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(formatBytes(size), style: const TextStyle(fontSize: 26, fontWeight: FontWeight.w700)),
          if (storage > 0)
            Text(
              context.l10n.waOfStorage(formatBytes(storage)),
              style: TextStyle(fontSize: 12.5, color: scheme.onSurfaceVariant),
            ),
          const SizedBox(height: 14),
          ClipRRect(
            borderRadius: BorderRadius.circular(5),
            child: SizedBox(
              height: 10,
              child: Row(
                spacing: 2,
                children: [
                  for (final (color, bytes) in parts)
                    // Um pedaço mínimo para o tipo pequeno não sumir da barra.
                    Expanded(
                      flex: (bytes * 1000 ~/ size).clamp(8, 1000),
                      child: ColoredBox(color: color, child: const SizedBox.expand()),
                    ),
                ],
              ),
            ),
          ),
        ],
      ),
    );
  }
}
