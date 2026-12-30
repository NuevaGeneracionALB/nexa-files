import 'dart:async';
import 'dart:io';
import 'dart:math';
import 'dart:ui' show Rect;

import 'package:flutter/services.dart';
import 'package:pro_video_editor/pro_video_editor.dart';

import 'fs.dart';
import 'notifications.dart';
import 'platform_bridge.dart';

const _channel = MethodChannel('nexa/media');

/// Cortar, reduzir e tirar o som usam os codificadores do Android.
bool get mediaToolsSupported => Platform.isAndroid;

class MediaCancelled implements Exception {
  const MediaCancelled();
}

/// O vídeo não tem som.
class NoSound implements Exception {
  const NoSound();
}

class MediaInfo {
  const MediaInfo({
    required this.length,
    required this.width,
    required this.height,
    required this.bytes,
    this.turn = 0,
    this.fps,
    this.hasSound = true,
    this.soundRate,
    this.title,
    this.artist,
  });

  /// [width] e [height] como se vê na tela, já com o giro.
  final Duration length;
  final int width, height, bytes, turn;
  final double? fps;
  final bool hasSound;
  final int? soundRate; // bits por segundo
  final String? title, artist;

  double get seconds => max(.001, length.inMicroseconds / 1e6);
}

Future<T?> _call<T>(String method, Map<String, Object?> args) async {
  try {
    return await _channel.invokeMethod<T>(method, args);
  } on PlatformException catch (e) {
    if (e.code == 'cancelled') throw const MediaCancelled();
    if (e.code == 'no_sound') throw const NoSound();
    rethrow;
  }
}

Future<MediaInfo> mediaInfo(String path) async {
  final m = (await _call<Map<Object?, Object?>>('info', {'path': path}))!;
  int number(String key) => (m[key] as num?)?.toInt() ?? 0;
  final turn = number('turn'), side = turn % 180 != 0;
  String? text(String key) => switch (m[key]) {
    final String s when s.trim().isNotEmpty => s.trim(),
    _ => null,
  };
  return MediaInfo(
    length: Duration(microseconds: number('us')),
    width: number(side ? 'height' : 'width'),
    height: number(side ? 'width' : 'height'),
    bytes: await File(path).length(),
    turn: turn,
    fps: (m['fps'] as num?)?.toDouble(),
    hasSound: m['audio'] != null,
    soundRate: (m['audioRate'] as num?)?.toInt(),
    title: text('title'),
    artist: text('artist'),
  );
}

/// Reserva uma área da tela (em pixels), para que puxar da beirada não acione o "voltar" do Android. null: solta.
Future<void> ownEdges(Rect? area) async {
  if (!mediaToolsSupported) return;
  final r = area == null ? null : [area.left.floor(), area.top.floor(), area.right.ceil(), area.bottom.ceil()];
  await _channel.invokeMethod<void>('ownEdges', {'rect': r}).catchError((_) {});
}

/// Altura de cada barra da onda, de 0 a 1.
Future<List<double>> soundWave(String path, int bars) async =>
    (await _call<List<Object?>>('wave', {'path': path, 'bars': bars}))!.cast<double>();

/// Um trabalho demorado: mostra o andamento na notificação (que segura o app vivo com a tela apagada) e pode parar.
class MediaRun {
  MediaRun(this.title, this.onProgress);
  final String title;
  final void Function(double) onProgress;
  bool cancelled = false;
  String? _render; // trabalho em andamento no editor de vídeo
  late final _notice = TaskNotice(title, onCancel: cancel);

  void cancel() {
    if (cancelled) return;
    cancelled = true;
    unawaited(_channel.invokeMethod<void>('cancel').catchError((_) {}));
    if (_render case final id?) unawaited(ProVideoEditor.instance.cancel(id).catchError((_) {}));
  }

  void check() {
    if (cancelled) throw const MediaCancelled();
  }

  void tell(double v) {
    if (cancelled) return;
    onProgress(v);
    _notice.progress('${(v * 100).round()}%', fraction: v);
  }

  /// Roda [work] e tira a notificação no fim: quem mostra o resultado é a tela.
  Future<T> go<T>(Future<T> Function() work) async {
    _channel.setMethodCallHandler((call) async {
      if (call.method == 'progress') tell((call.arguments as num).toDouble());
    });
    tell(0);
    try {
      final done = await work();
      check();
      return done;
    } on Object {
      check(); // parar também aparece como erro do codificador
      rethrow;
    } finally {
      _notice.finish(ok: null);
    }
  }

  /// Refaz o vídeo. [share] é a fatia da barra que este trabalho ocupa.
  Future<void> render(String out, VideoRenderData data, {(double, double) share = (0, 1)}) async {
    check();
    _render = data.id;
    final sub = ProVideoEditor.instance
        .progressStreamById(data.id)
        .listen((p) => tell(share.$1 + (share.$2 - share.$1) * p.progress.clamp(0.0, 1.0)));
    try {
      await ProVideoEditor.instance.renderVideoToFile(out, data);
    } finally {
      _render = null;
      unawaited(sub.cancel());
    }
  }
}

/// Pasta das prontas, até a pessoa salvar. As antigas saem no próximo uso: quem recebeu o compartilhamento ainda pode
/// estar lendo.
Future<Directory> mediaWorkDir() async {
  final root = Directory(joinPath((await appTempDir()).path, 'midia'));
  if (root.existsSync()) {
    final old = DateTime.now().subtract(const Duration(hours: 6));
    for (final d in root.listSync()) {
      if (d.statSync().modified.isBefore(old)) await d.delete(recursive: true).catchError((_) => d);
    }
  }
  return Directory(joinPath(root.path, '${DateTime.now().microsecondsSinceEpoch}')).create(recursive: true);
}

Future<void> dropWorkDir(Future<Directory> dir) async {
  try {
    await (await dir).delete(recursive: true);
  } on Object {
    // Some no próximo uso.
  }
}

// ---- Reduzir ----

enum VideoLevel {
  high(1080, 5000000, 60),
  medium(720, 2200000, 30),
  low(480, 1000000, 30);

  const VideoLevel(this.lines, this.rate, this.fps);
  final int lines, rate, fps;
}

/// Como o vídeo vai sair.
class VideoPlan {
  const VideoPlan({required this.lines, required this.rate, required this.fps, required this.bytes, this.fits = true});

  /// [lines]: lado menor. [rate]: bits por segundo da imagem.
  final int lines, rate, fps;
  final int bytes; // tamanho estimado
  final bool fits; // false: nem no menor cabe no limite

  static const _sound = 128000;
  static int _soundOf(MediaInfo v) => !v.hasSound ? 0 : min(v.soundRate ?? _sound, _sound * 2);
  static int _size(MediaInfo v, int rate) => ((rate + _soundOf(v)) * v.seconds / 8 * 1.01).round();
  static int _imageOf(MediaInfo v) => max(1, (v.bytes * 8 / v.seconds).round() - _soundOf(v));

  /// Nunca aumenta a imagem nem gasta mais que o original.
  static VideoPlan level(MediaInfo v, VideoLevel level) {
    final side = min(v.width, v.height), lines = min(side, level.lines);
    // Imagem menor que a do nível pede menos.
    final need = (level.rate * pow(lines / level.lines, 1.5)).round();
    final rate = min(need, _imageOf(v));
    return VideoPlan(lines: lines, rate: rate, fps: level.fps, bytes: min(v.bytes, _size(v, rate)));
  }

  /// A melhor imagem que cabe em [limit] bytes. [tight] aperta mais quando a primeira tentativa passou.
  static VideoPlan fit(MediaInfo v, int limit, {double tight = 1}) {
    const floor = 90000;
    final room = (limit * .96 * tight * 8 / v.seconds / 1.01).round() - _soundOf(v);
    final rate = min(max(floor, room), _imageOf(v));
    final lines = switch (rate) {
      >= 3500000 => 1080,
      >= 1400000 => 720,
      >= 600000 => 480,
      >= 260000 => 360,
      _ => 240,
    };
    return VideoPlan(
      lines: min(min(v.width, v.height), lines),
      rate: rate,
      fps: 30,
      bytes: _size(v, rate),
      fits: room >= floor,
    );
  }

  /// Só vale a pena se economizar ao menos um décimo.
  bool worthIt(MediaInfo v) => bytes < v.bytes * .9;
}

Future<void> _renderPlan(String path, String out, MediaInfo v, VideoPlan plan, MediaRun run) {
  final side = min(v.width, v.height), scale = side == 0 ? 1.0 : plan.lines / side;
  return run.render(
    out,
    VideoRenderData(
      videoSegments: [VideoSegment(video: EditorVideo.file(File(path)))],
      outputFormat: VideoOutputFormat.mp4,
      enableAudio: v.hasSound,
      bitrate: plan.rate,
      maxFrameRate: (v.fps ?? 30) > plan.fps + 1 ? plan.fps : null,
      transform: scale < 1 ? ExportTransform(scaleX: scale, scaleY: scale) : null,
      shouldOptimizeForNetworkUse: true,
    ),
  );
}

/// Reduz [path] em [out] e devolve o tamanho de verdade. Com [limit], confere no fim e aperta de novo se passou.
Future<int> shrinkVideo(String path, String out, MediaInfo v, VideoPlan plan, MediaRun run, {int? limit}) =>
    run.go(() async {
      var now = plan, tight = 1.0;
      for (var round = 0; ; round++) {
        await _renderPlan(path, out, v, now, run);
        run.check();
        final size = await File(out).length();
        if (limit == null || size <= limit || round == 2 || !now.fits) return size;
        tight *= limit / size * .97;
        now = VideoPlan.fit(v, limit, tight: tight);
      }
    });

// ---- Dividir ----

/// Onde cada parte começa.
class SplitPlan {
  const SplitPlan(this.starts, this.total, {this.exact = false});
  final List<Duration> starts;
  final Duration total;

  /// true: não há quadro inteiro onde cortar, e as partes precisam ser refeitas.
  final bool exact;

  int get count => starts.length;
  Duration lengthOf(int i) => (i + 1 < count ? starts[i + 1] : total) - starts[i];

  /// Última parte curta demais para valer uma postagem.
  bool get shortEnd => count > 1 && lengthOf(count - 1) < const Duration(seconds: 5);
  SplitPlan joinEnd() => SplitPlan(starts.sublist(0, count - 1), total, exact: exact);

  static SplitPlan every(Duration each, Duration total) => SplitPlan(
    [
      for (var at = Duration.zero; at == Duration.zero || at + const Duration(milliseconds: 500) < total; at += each)
        at,
    ],
    total,
    exact: true,
  );
}

Future<SplitPlan> planSplit(String path, Duration each, Duration total) async {
  final raw = await _call<List<Object?>>('splitPoints', {'path': path, 'every': each.inMicroseconds});
  if (raw == null || raw.isEmpty) return SplitPlan.every(each, total);
  return SplitPlan([for (final v in raw) Duration(microseconds: (v! as num).toInt())], total);
}

/// Grava cada parte em [outs]. Copia o vídeo como está; se o formato não deixar, refaz.
Future<void> splitVideo(String path, List<String> outs, SplitPlan plan, MediaInfo v, MediaRun run) => run.go(() async {
  if (!plan.exact) {
    try {
      await _call<void>('cut', {
        'path': path,
        'outs': outs,
        'starts': [for (final s in plan.starts) s.inMicroseconds],
      });
      return;
    } on MediaCancelled {
      rethrow;
    } on PlatformException {
      run.check(); // formato que não entra num MP4 sem refazer
    }
  }
  for (var i = 0; i < plan.count; i++) {
    await run.render(
      outs[i],
      VideoRenderData(
        videoSegments: [
          VideoSegment(
            video: EditorVideo.file(File(path)),
            startTime: plan.starts[i],
            endTime: plan.starts[i] + plan.lengthOf(i),
          ),
        ],
        outputFormat: VideoOutputFormat.mp4,
        enableAudio: v.hasSound,
      ),
      share: (i / plan.count, (i + 1) / plan.count),
    );
  }
});

/// Refaz [path] girado [turns] quartos de volta para a direita: só para os formatos que não guardam o giro.
Future<void> renderTurned(String path, String out, int turns, MediaRun run) => run.go(
  () => run.render(
    out,
    VideoRenderData(
      videoSegments: [VideoSegment(video: EditorVideo.file(File(path)))],
      outputFormat: VideoOutputFormat.mp4,
      transform: ExportTransform(rotateTurns: (4 - turns) % 4), // o editor conta para a esquerda
    ),
  ),
);

// ---- Som ----

/// Guarda o som de [path], de [from] a [to], em M4A. AAC sem [fadeIn]/[fadeOut] é copiado como está.
Future<void> saveSound(
  String path,
  String out, {
  required Duration from,
  required Duration to,
  Duration fadeIn = Duration.zero,
  Duration fadeOut = Duration.zero,
  required MediaRun run,
}) => run.go(
  () => _call<void>('audio', {
    'path': path,
    'out': out,
    'from': from.inMicroseconds,
    'to': to.inMicroseconds,
    'fadeIn': fadeIn.inMicroseconds,
    'fadeOut': fadeOut.inMicroseconds,
  }),
);

/// "1:30", "1:02:03".
String mediaClock(Duration d) {
  final s = (d.inMilliseconds / 1000).round();
  String two(int v) => v.toString().padLeft(2, '0');
  return s >= 3600 ? '${s ~/ 3600}:${two(s % 3600 ~/ 60)}:${two(s % 60)}' : '${s ~/ 60}:${two(s % 60)}';
}
