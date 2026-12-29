import 'dart:io';
import 'dart:math';

import 'package:material_ui/material_ui.dart';
import 'package:share_plus/share_plus.dart';

import '../../core/app_state.dart';
import '../../core/format.dart';
import '../../core/fs.dart';
import '../../core/platform_bridge.dart';
import '../../core/shrink.dart';
import '../../l10n/l10n.dart';
import '../pdf/pdf_save_sheet.dart' show announceChange, savePlaceFor;
import '../photo_location_ui.dart' show withoutLocation;
import '../widgets/common.dart';
import '../widgets/error_text.dart';
import 'shrink_parts.dart';

/// Uma foto e, por nível, onde está a versão menor (null: não vale a pena ou não abriu).
class _Photo {
  _Photo(this.path) : size = File(path).lengthSync();
  final String path;
  final int size;
  final done = <ShrinkLevel, String?>{};
  final sizes = <ShrinkLevel, int>{};

  int after(ShrinkLevel v) => sizes[v] ?? size;
}

/// Reduz uma ou várias fotos. Salva cópias; as originais ficam.
class ShrinkPhotosPage extends StatefulWidget {
  const ShrinkPhotosPage({super.key, required this.paths});
  final List<String> paths;

  @override
  State<ShrinkPhotosPage> createState() => _ShrinkPhotosPageState();
}

class _ShrinkPhotosPageState extends State<ShrinkPhotosPage> {
  late final _photos = [for (final p in widget.paths) _Photo(p)];
  late final Future<Directory> _work = _workDir();
  ShrinkLevel _level = ShrinkLevel.medium;
  int _shown = 0;
  Object? _run; // o trabalho que vale; trocar de nível larga o anterior
  bool _saving = false;

  int get _before => _photos.fold(0, (s, p) => s + p.size);
  int get _ready => _photos.where((p) => p.done.containsKey(_level)).length;
  bool get _finished => _ready == _photos.length;
  Iterable<_Photo> get _smaller => _photos.where((p) => p.done[_level] != null);

  /// As cópias ficam no disco: centenas de fotos não caberiam na memória. A pasta é limpa no próximo uso, porque
  /// quem recebeu o compartilhamento ainda pode estar lendo.
  static Future<Directory> _workDir() async {
    final root = Directory(joinPath((await appTempDir()).path, 'reduzir'));
    if (await root.exists()) await root.delete(recursive: true).catchError((_) => root);
    return Directory(joinPath(root.path, '${DateTime.now().microsecondsSinceEpoch}')).create(recursive: true);
  }

  @override
  void initState() {
    super.initState();
    _start();
  }

  @override
  void dispose() {
    _run = null;
    super.dispose();
  }

  Future<void> _start() async {
    final run = _run = Object(), level = _level, dir = await _work;
    var next = 0;
    Future<void> worker() async {
      while (mounted && _run == run && next < _photos.length) {
        final i = next++, p = _photos[i];
        if (p.done.containsKey(level)) continue;
        String? file;
        try {
          final bytes = await shrinkPhoto(p.path, level.photo);
          if (bytes != null) {
            file = joinPath(dir.path, '$i-${level.name}.jpg');
            await File(file).writeAsBytes(bytes);
            p.sizes[level] = bytes.length;
          }
        } on Object {
          // Formato que o aparelho não abre: fica como está.
        }
        p.done[level] = file;
        if (mounted) setState(() {});
      }
    }

    await Future.wait([for (var w = 0; w < min(2, _photos.length); w++) worker()]);
  }

  String _nameOf(_Photo p) {
    final name = baseName(p.path), dot = name.lastIndexOf('.');
    return '${context.l10n.shrinkPhotoName(dot > 0 ? name.substring(0, dot) : name)}.jpg';
  }

  Future<void> _finish(Future<void> Function() work) async {
    setState(() => _saving = true);
    try {
      await work();
    } on Object catch (e) {
      if (mounted) showSnack(context, context.l10n.shrinkFailed(describeError(e)));
    } finally {
      if (mounted) setState(() => _saving = false);
    }
  }

  Future<void> _save() => _finish(() async {
    final l = context.l10n, nav = Navigator.of(context), messenger = ScaffoldMessenger.of(context);
    final jobs = [for (final p in _smaller) (p, p.done[_level]!, _nameOf(p))];
    var last = '';
    for (final (p, file, name) in jobs) {
      final dir = savePlaceFor(p.path);
      await Directory(dir).create(recursive: true);
      last = await uniquePath(dir, name);
      await File(file).copy(last);
      // Na galeria, a cópia fica ao lado da original.
      await File(last).setLastModified(await File(p.path).lastModified()).catchError((_) {});
      announceChange(last);
    }
    messenger.showSnackBar(
      SnackBar(content: Text(l.shrinkSaved(jobs.length, AppState.instance.friendlyPath(parentOf(last))))),
    );
    nav.pop();
  });

  Future<void> _share() => _finish(() async {
    final jobs = [for (final p in _photos) (p.done[_level] ?? p.path, p.done[_level] == null ? null : _nameOf(p))];
    final dir = await Directory(joinPath((await _work).path, 'enviar-${_level.name}')).create();
    final files = <XFile>[];
    for (final (i, (file, name)) in jobs.indexed) {
      if (name == null) {
        files.add(XFile(file));
        continue;
      }
      final own = await Directory(joinPath(dir.path, '$i')).create(); // nomes iguais de pastas diferentes
      files.add(XFile((await File(file).copy(joinPath(own.path, name))).path));
    }
    if (!mounted) return;
    final ready = await withoutLocation(context, [for (final f in files) f.path]);
    if (ready != null) await SharePlus.instance.share(ShareParams(files: [for (final f in ready) XFile(f)]));
  });

  Widget _picture(String path) => LayoutBuilder(
    builder: (context, box) => Image.file(
      File(path),
      fit: BoxFit.cover,
      cacheWidth: (box.maxWidth * MediaQuery.devicePixelRatioOf(context) * 1.5).round(),
      gaplessPlayback: true,
      errorBuilder: (_, _, _) => const SizedBox.shrink(),
    ),
  );

  @override
  Widget build(BuildContext context) {
    final l = context.l10n, scheme = Theme.of(context).colorScheme;
    final after = _photos.fold(0, (s, p) => s + p.after(_level));
    final any = _smaller.isNotEmpty, can = _finished && any && !_saving;
    final shown = _photos[_shown], small = shown.done[_level];
    return Scaffold(
      appBar: AppBar(
        title: shrinkTitle(
          context,
          l.shrinkPhotosTool,
          _photos.length == 1 ? baseName(shown.path) : l.shrinkPhotoCount(_photos.length),
        ),
      ),
      body: ShrinkBody(
        buttons: ShrinkButtons(onShare: can ? _share : null, onSave: can ? _save : null),
        children: [
          ShrinkSizes(
            before: _before,
            after: _finished ? after : null,
            progress: _ready / _photos.length,
            good: any,
            note: any ? l.shrinkPercent(((1 - after / max(1, _before)) * 100).round()) : l.shrinkSmallPhotos,
          ),
          BeforeAfter(
            key: ValueKey(_shown),
            before: _picture(shown.path),
            after: small == null ? null : _picture(small),
          ),
          if (_photos.length > 1)
            SizedBox(
              height: 92 + MediaQuery.textScalerOf(context).scale(11.5) * 1.6, // a miniatura e uma linha embaixo
              child: ListView.separated(
                scrollDirection: Axis.horizontal,
                itemCount: _photos.length,
                separatorBuilder: (_, _) => const SizedBox(width: 10),
                itemBuilder: (_, i) {
                  final p = _photos[i], on = i == _shown;
                  return SizedBox(
                    width: 84,
                    child: Column(
                      children: [
                        Material(
                          clipBehavior: Clip.antiAlias,
                          color: scheme.surfaceContainerHigh,
                          shape: RoundedRectangleBorder(
                            borderRadius: BorderRadius.circular(14),
                            side: BorderSide(color: on ? scheme.primary : Colors.transparent, width: 2),
                          ),
                          child: InkWell(
                            onTap: () => setState(() => _shown = i),
                            child: Semantics(
                              label: baseName(p.path),
                              button: true,
                              selected: on,
                              child: SizedBox.square(dimension: 84, child: _picture(p.path)),
                            ),
                          ),
                        ),
                        const SizedBox(height: 5),
                        Text(
                          p.done.containsKey(_level)
                              ? p.done[_level] == null
                                    ? l.shrinkAsIs
                                    : formatBytes(p.after(_level))
                              : '…',
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(fontSize: 11.5, color: scheme.onSurfaceVariant),
                        ),
                      ],
                    ),
                  );
                },
              ),
            ),
          ShrinkLevels(
            value: _level,
            onChanged: (v) {
              setState(() => _level = v);
              _start();
            },
          ),
        ],
      ),
    );
  }
}
