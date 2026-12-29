import 'package:material_ui/material_ui.dart';

import '../core/app_state.dart';
import '../core/photo_location.dart';
import '../l10n/l10n.dart';
import 'pdf/pdf_save_sheet.dart' show ChoiceCard;
import 'vault/vault_open.dart';
import 'widgets/common.dart';
import 'widgets/error_text.dart';
import 'widgets/line_icon.dart';

/// O que enviar no lugar de [paths]: as fotos que dizem onde foram tiradas viram cópias sem isso, conforme a pessoa
/// escolher agora ou nas Configurações. null: desistiu de enviar. Pastas vão como estão.
Future<List<String>?> withoutLocation(BuildContext context, List<String> paths) async {
  if (AppState.instance.settings.photoLocation == PhotoLocation.keep) return paths;
  final found = await photosWithLocation(paths);
  if (found.isEmpty) return paths;
  if (!context.mounted) return null;
  if (AppState.instance.settings.photoLocation == PhotoLocation.ask) {
    final remove = await showModalBottomSheet<bool>(
      context: context,
      isScrollControlled: true,
      builder: (_) => _AskSheet(count: found.length),
    );
    if (remove == null) return null;
    if (!remove) return paths;
  }
  try {
    final copies = {
      ...await copiesWithoutLocation(found.where((p) => !VaultOpen.contains(p))),
      ...await copiesWithoutLocation(found.where(VaultOpen.contains), private: true),
    };
    return [for (final p in paths) copies[p] ?? p];
  } on Object catch (e) {
    // Não envia com a localização quem pediu sem ela.
    if (context.mounted) showSnack(context, context.l10n.locationFailed(describeError(e)));
    return null;
  }
}

class _AskSheet extends StatefulWidget {
  const _AskSheet({required this.count});
  final int count;

  @override
  State<_AskSheet> createState() => _AskSheetState();
}

class _AskSheetState extends State<_AskSheet> {
  bool _remember = false;

  void _choose({required bool remove}) {
    if (_remember) {
      final app = AppState.instance;
      app.updateSettings(app.settings.copyWith(photoLocation: remove ? PhotoLocation.remove : PhotoLocation.keep));
    }
    Navigator.pop(context, remove);
  }

  @override
  Widget build(BuildContext context) {
    final l = context.l10n, scheme = Theme.of(context).colorScheme;
    return SafeArea(
      child: SingleChildScrollView(
        padding: const EdgeInsets.fromLTRB(16, 0, 16, 16),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          mainAxisSize: MainAxisSize.min,
          children: [
            Row(
              spacing: 14,
              children: [
                const IconBadge(Icons.location_on_rounded, Color(0xFFF43F5E), size: 40),
                Expanded(
                  child: Text(
                    l.locationAskTitle(widget.count),
                    style: const TextStyle(fontSize: 17, fontWeight: FontWeight.w700),
                  ),
                ),
              ],
            ),
            const SizedBox(height: 14),
            Text(l.locationAskBody, style: TextStyle(height: 1.45, color: scheme.onSurfaceVariant)),
            const SizedBox(height: 18),
            FilledButton.icon(
              style: FilledButton.styleFrom(minimumSize: const Size.fromHeight(52)),
              onPressed: () => _choose(remove: true),
              icon: const LineIcon(Icons.shield_outlined, size: 20),
              label: Text(l.locationSendWithout),
            ),
            const SizedBox(height: 10),
            OutlinedButton(
              style: OutlinedButton.styleFrom(minimumSize: const Size.fromHeight(52)),
              onPressed: () => _choose(remove: false),
              child: Text(l.locationSendAsIs),
            ),
            const SizedBox(height: 6),
            CheckboxListTile(
              contentPadding: EdgeInsets.zero,
              controlAffinity: ListTileControlAffinity.leading,
              value: _remember,
              onChanged: (v) => setState(() => _remember = v ?? false),
              title: Text(l.locationRemember),
            ),
          ],
        ),
      ),
    );
  }
}

/// Configurações > Localização nas fotos.
class PhotoLocationPage extends StatelessWidget {
  const PhotoLocationPage({super.key});

  @override
  Widget build(BuildContext context) {
    final l = context.l10n, muted = Theme.of(context).colorScheme.onSurfaceVariant;
    return ListenableBuilder(
      listenable: AppState.instance,
      builder: (context, _) {
        final app = AppState.instance, now = app.settings.photoLocation;
        return Scaffold(
          appBar: AppBar(title: Text(l.locationTitle)),
          body: ListView(
            padding: const EdgeInsets.fromLTRB(16, 8, 16, 32),
            children: [
              Text(l.locationIntro, style: TextStyle(height: 1.45, color: muted)),
              const SizedBox(height: 18),
              for (final (v, title, hint) in [
                (PhotoLocation.ask, l.locationAsk, l.locationAskHint),
                (PhotoLocation.remove, l.locationRemove, l.locationRemoveHint),
                (PhotoLocation.keep, l.locationKeep, l.locationKeepHint),
              ])
                Padding(
                  padding: const EdgeInsets.only(bottom: 10),
                  child: ChoiceCard(
                    selected: now == v,
                    title: title,
                    subtitle: hint,
                    onTap: () => app.updateSettings(app.settings.copyWith(photoLocation: v)),
                  ),
                ),
              const SizedBox(height: 8),
              Text(l.locationBackupNote, style: TextStyle(fontSize: 12.5, height: 1.5, color: muted)),
            ],
          ),
        );
      },
    );
  }
}
