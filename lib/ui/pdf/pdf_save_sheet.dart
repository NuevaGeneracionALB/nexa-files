import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:material_ui/material_ui.dart';
import 'package:share_plus/share_plus.dart';

import '../../core/app_state.dart';
import '../../core/fs.dart';
import '../../core/platform_bridge.dart';
import '../../core/saf.dart' show safDocId;
import '../../core/storage_index_service.dart';
import '../../core/trash.dart';
import '../../l10n/l10n.dart';
import '../browser/browser_controller.dart';
import '../home/hub_tools.dart' show primaryRoot;
import '../sign/sign_sheets.dart' show restoredPdf;
import '../widgets/common.dart';
import '../widgets/error_text.dart';
import '../widgets/folder_picker_page.dart';
import '../widgets/line_icon.dart';

/// O arquivo é da pessoa, e não uma cópia temporária vinda de outro app nem de uma pasta protegida.
bool isOwnPlace(String path) =>
    !Platform.isAndroid || AppState.instance.volumes.any((v) => isWithin(v.path, path)) && safDocId(path) == null;

/// Onde salvar algo feito a partir de [path]: ao lado dele, ou em Documentos se ali não der.
String savePlaceFor(String path) => isOwnPlace(path) ? parentOf(path) : joinPath(primaryRoot(), 'Documents');

/// Avisa a lista, o índice e a galeria que [path] mudou.
void announceChange(String path) {
  BrowserController.instance.refresh();
  StorageIndexService.instance.markDirty([path]);
  unawaited(scanMedia([path]));
}

/// Salva ou compartilha o PDF que [build] monta a partir de [path]. Devolve o caminho salvo.
/// [canReplace]: oferece trocar o original, que vai para a lixeira.
Future<String?> showSavePdfSheet(
  BuildContext context, {
  required String path,
  required String name,
  required Future<Uint8List> Function() build,
  bool canReplace = true,
}) => showModalBottomSheet<String>(
  context: context,
  isScrollControlled: true,
  builder: (_) => _SavePdfSheet(path: path, name: name, build: build, canReplace: canReplace),
);

class _SavePdfSheet extends StatefulWidget {
  const _SavePdfSheet({required this.path, required this.name, required this.build, required this.canReplace});
  final String path, name;
  final Future<Uint8List> Function() build;
  final bool canReplace;

  @override
  State<_SavePdfSheet> createState() => _SavePdfSheetState();
}

class _SavePdfSheetState extends State<_SavePdfSheet> {
  late final _name = TextEditingController(text: widget.name);
  bool _replace = false, _busy = false;
  String? _error;

  late final bool _ownPlace = isOwnPlace(widget.path);
  late String _dir = savePlaceFor(widget.path);

  @override
  void dispose() {
    _name.dispose();
    super.dispose();
  }

  String get _stem => _name.text.trim().replaceAll(RegExp(r'\.pdf$', caseSensitive: false), '');

  Future<void> _go({required bool share}) async {
    if (_busy) return;
    final error = _replace && !share ? null : validateName(_stem);
    setState(() {
      _error = error;
      _busy = error == null;
    });
    if (error != null) return;
    final l = context.l10n, nav = Navigator.of(context), messenger = ScaffoldMessenger.of(context);
    try {
      final bytes = await widget.build();
      if (share) {
        final dir = Directory(joinPath((await appTempDir()).path, 'pdf-enviar'));
        if (await dir.exists()) await dir.delete(recursive: true);
        await dir.create(recursive: true);
        final file = joinPath(dir.path, '$_stem.pdf');
        await File(file).writeAsBytes(bytes);
        await SharePlus.instance.share(ShareParams(files: [XFile(file)]));
        if (mounted) setState(() => _busy = false);
        return;
      }
      TrashItem? old;
      final String out;
      if (_replace) {
        out = widget.path;
        old = await _swap(out, bytes);
      } else {
        await Directory(_dir).create(recursive: true);
        out = await uniquePath(_dir, '$_stem.pdf');
        await writeAtomic(out, bytes);
      }
      announceChange(out);
      messenger
        ..hideCurrentSnackBar()
        ..showSnackBar(
          SnackBar(
            content: Text(old != null ? l.pdfReplaced : l.scanSavedTo(AppState.instance.friendlyPath(out))),
            duration: const Duration(seconds: 7),
            persist: false,
            action: old == null ? null : SnackBarAction(label: l.viewerUndo, onPressed: () => _putBack(old!, out)),
          ),
        );
      nav.pop(out);
    } on Object catch (e) {
      if (!mounted) return;
      setState(() {
        _busy = false;
        _error = l.toolsPdfFailed(describeError(e));
      });
    }
  }

  /// O original vai para a lixeira (mesmo com ela desligada) e volta se o novo não puder ser gravado.
  static Future<TrashItem> _swap(String path, Uint8List bytes) async {
    final trash = AppState.instance.trash, old = await trash.moveToTrash(path);
    try {
      await writeAtomic(path, bytes);
    } catch (_) {
      await trash.restore(old);
      rethrow;
    }
    return old;
  }

  static Future<void> _putBack(TrashItem old, String path) async {
    await File(path).delete();
    await AppState.instance.trash.restore(old);
    announceChange(path);
    restoredPdf.value = (path, DateTime.now());
  }

  @override
  Widget build(BuildContext context) {
    final l = context.l10n, scheme = Theme.of(context).colorScheme;
    return PopScope(
      canPop: !_busy,
      child: Padding(
        padding: EdgeInsets.only(bottom: MediaQuery.viewInsetsOf(context).bottom),
        child: SafeArea(
          child: SingleChildScrollView(
            padding: const EdgeInsets.fromLTRB(16, 0, 16, 16),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              mainAxisSize: MainAxisSize.min,
              children: [
                Text(l.save, style: const TextStyle(fontSize: 18, fontWeight: FontWeight.w700)),
                const SizedBox(height: 14),
                TextField(
                  controller: _name,
                  enabled: !_busy && !_replace,
                  decoration: InputDecoration(labelText: l.name),
                ),
                const SizedBox(height: 12),
                if (widget.canReplace && _ownPlace) ...[
                  ChoiceCard(
                    selected: !_replace,
                    title: l.pdfSaveNew,
                    subtitle: l.pdfSaveNewHint,
                    onTap: _busy ? null : () => setState(() => _replace = false),
                  ),
                  const SizedBox(height: 10),
                  ChoiceCard(
                    selected: _replace,
                    title: l.pdfSaveReplace,
                    subtitle: l.pdfSaveReplaceHint,
                    onTap: _busy ? null : () => setState(() => _replace = true),
                  ),
                  const SizedBox(height: 4),
                ],
                if (!_replace)
                  LineRow(
                    height: 60,
                    icon: const IconBadge(Icons.folder_rounded, Color(0xFF1E4F8A), size: 40),
                    title: AppState.instance.displayName(_dir),
                    subtitle: AppState.instance.friendlyPath(_dir),
                    trailing: LineIcon(Icons.chevron_right_rounded, size: 18, color: scheme.onSurfaceVariant),
                    onTap: () async {
                      if (_busy) return;
                      final picked = await pickFolder(context, title: l.scanSaveWhere, start: _dir);
                      if (picked != null && mounted) setState(() => _dir = picked);
                    },
                  ),
                if (_error != null) ...[const SizedBox(height: 4), WarningText(_error!)],
                if (_busy) const Padding(padding: EdgeInsets.only(top: 12), child: LinearProgressIndicator()),
                const SizedBox(height: 16),
                Row(
                  children: [
                    Expanded(
                      child: OutlinedButton(
                        style: OutlinedButton.styleFrom(
                          minimumSize: const Size(0, 52),
                          padding: const EdgeInsets.symmetric(horizontal: 8),
                        ),
                        onPressed: _busy ? null : () => _go(share: true),
                        child: Text(l.share),
                      ),
                    ),
                    const SizedBox(width: 12),
                    Expanded(
                      child: FilledButton.icon(
                        style: FilledButton.styleFrom(minimumSize: const Size(0, 52)),
                        onPressed: _busy ? null : () => _go(share: false),
                        icon: const LineIcon(Icons.check_rounded, size: 20),
                        label: Text(l.save),
                      ),
                    ),
                  ],
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

/// Uma opção entre poucas, com explicação: cartão com a bolinha marcada.
class ChoiceCard extends StatelessWidget {
  const ChoiceCard({super.key, required this.selected, required this.title, required this.subtitle, this.onTap});
  final bool selected;
  final String title, subtitle;
  final VoidCallback? onTap;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return Semantics(
      inMutuallyExclusiveGroup: true,
      checked: selected,
      child: Material(
        color: selected ? scheme.primaryContainer : Colors.transparent,
        clipBehavior: Clip.antiAlias,
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(18),
          side: BorderSide(color: selected ? scheme.primary : scheme.outlineVariant, width: selected ? 1.5 : 1),
        ),
        child: InkWell(
          onTap: onTap,
          child: Padding(
            padding: const EdgeInsets.all(14),
            child: Row(
              children: [
                Container(
                  width: 20,
                  height: 20,
                  decoration: BoxDecoration(
                    shape: BoxShape.circle,
                    border: Border.all(
                      color: selected ? scheme.primary : scheme.onSurfaceVariant,
                      width: selected ? 6 : 2,
                    ),
                  ),
                ),
                const SizedBox(width: 14),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    spacing: 2,
                    children: [
                      Text(title, style: const TextStyle(fontWeight: FontWeight.w600)),
                      Text(subtitle, style: TextStyle(fontSize: 12.5, color: scheme.onSurfaceVariant)),
                    ],
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}
