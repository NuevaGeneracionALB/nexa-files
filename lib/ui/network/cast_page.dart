import 'dart:async';

import 'package:material_ui/material_ui.dart';

import '../../core/fs.dart';
import '../../core/platform_bridge.dart' show keepScreenOn;
import '../../l10n/l10n.dart';
import '../../network/dlna.dart';
import '../../network/media_server.dart';
import '../viewers/video_controls.dart' show formatClock;
import '../widgets/common.dart';
import '../home/hub_tools.dart';
import '../widgets/error_text.dart';
import '../widgets/line_icon.dart';

/// Transmitir para TV (DLNA): escolhe a TV e vira um controle remoto (tocar, pausar, avançar, parar).
class CastPage extends StatefulWidget {
  const CastPage({super.key, required this.path, this.startAt});
  final String path;
  final Duration? startAt; // vindo do player: continua de onde estava

  @override
  State<CastPage> createState() => _CastPageState();
}

class _CastPageState extends State<CastPage> {
  final _server = MediaServer();
  List<DlnaRenderer>? _renderers;
  DlnaControl? _ctl;
  Timer? _poll;
  Duration _pos = Duration.zero, _dur = Duration.zero;
  bool _playing = false, _busy = false, _polling = false, _reconnecting = false;
  String? _error, _url, _notice;
  int _pollFails = 0, _reconnects = 0;

  @override
  void initState() {
    super.initState();
    _discover();
  }

  @override
  void dispose() {
    keepScreenOn(false);
    _poll?.cancel();
    // O servidor de mídia fecha junto com a tela: a TV não teria mais de onde ler, então para.
    final ctl = _ctl;
    if (ctl != null) ctl.stop().catchError((_) {}).whenComplete(ctl.close);
    _server.close();
    super.dispose();
  }

  Future<void> _discover() async {
    setState(() {
      _renderers = null;
      _error = null;
    });
    try {
      final r = await discoverRenderers();
      if (mounted) setState(() => _renderers = r);
    } on Object catch (e) {
      if (mounted) setState(() => _error = context.l10n.netCastSearchFailed(describeError(e)));
    }
  }

  Future<void> _cast(DlnaRenderer r) async {
    setState(() => _busy = true);
    // Já na conexão (que pode repetir por ~1 min com TV lenta): tela apagada/Doze no meio
    // suspenderia o servidor de mídia e a TV perderia a fonte.
    keepScreenOn(true);
    final ctl = DlnaControl(r);
    try {
      final url = await _server.publish(widget.path);
      await ctl.load(url, baseName(widget.path), MediaServer.mimeOf(widget.path));
      if (widget.startAt != null && widget.startAt! > const Duration(seconds: 5)) {
        await Future<void>.delayed(const Duration(seconds: 2)); // a TV precisa começar antes de aceitar o avanço
        await ctl.seek(widget.startAt!).catchError((_) {});
      }
      if (!mounted) return ctl.close();
      _ctl?.close();
      setState(() {
        _ctl = ctl;
        _url = url;
        _playing = true;
        _pollFails = 0;
        _reconnects = 0;
        _notice = null;
      });
      _poll?.cancel();
      _poll = Timer.periodic(const Duration(seconds: 2), (_) => _refresh());
    } on Object catch (e) {
      ctl.close();
      if (_ctl == null) keepScreenOn(false); // não transmitindo: tela volta ao normal
      if (mounted) showSnack(context, '$e');
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _refresh() async {
    final ctl = _ctl;
    if (ctl == null || _polling || _reconnecting) return; // TV lenta: não empilha consultas
    _polling = true;
    try {
      final p = await ctl.position();
      final state = await ctl.state();
      if (!mounted) return;
      setState(() {
        _pollFails = 0;
        _reconnects = 0; // TV respondendo: o teto de reconexões é por queda, não pela sessão inteira
        _notice = null;
        if (p != null) {
          _pos = p.$1;
          _dur = p.$2;
        }
        _playing = state == 'PLAYING' || state == 'TRANSITIONING';
      });
    } on Object {
      // Falha isolada pode ser TV ocupada; várias seguidas é queda de verdade — reconecta em vez de
      // ficar mostrando o controle remoto como se nada tivesse acontecido.
      if (mounted && ++_pollFails >= 5) await _reconnect(ctl);
    } finally {
      _polling = false;
    }
  }

  /// A TV sumiu do poll (5 falhas: ~10 s se ela recusa rápido, ~40 s se cada consulta estoura o prazo):
  /// recarrega o arquivo retomando da última posição conhecida (máx. 2x por queda).
  Future<void> _reconnect(DlnaControl ctl) async {
    final url = _url;
    if (url == null || _reconnecting) return;
    _pollFails = 0;
    if (_reconnects >= 2) {
      if (mounted) setState(() => _notice = context.l10n.netCastReconnectFailed);
      return;
    }
    _reconnects++;
    _reconnecting = true;
    final wasPlaying = _playing;
    if (mounted) setState(() => _notice = context.l10n.netCastReconnecting);
    try {
      await ctl.load(url, baseName(widget.path), MediaServer.mimeOf(widget.path));
      if (_pos > const Duration(seconds: 5)) {
        await Future<void>.delayed(const Duration(seconds: 2)); // a TV precisa começar antes de aceitar o avanço
        await ctl.seek(_pos).catchError((_) {});
      }
      // Estava pausado quando caiu: reconectar não pode voltar a tocar sozinho.
      if (!wasPlaying) await ctl.pause().catchError((_) {});
      if (mounted) {
        setState(() {
          _playing = wasPlaying;
          _notice = null;
        });
      }
    } on Object {
      if (mounted) setState(() => _notice = context.l10n.netCastReconnectFailed);
    } finally {
      _reconnecting = false;
    }
  }

  Future<void> _act(Future<void> Function(DlnaControl c) op) async {
    final c = _ctl;
    // Reconectando: comando manual brigaria com o load em andamento (o parar ainda sai pelo voltar/dispose).
    if (c == null || _reconnecting) return;
    try {
      await op(c);
      await _refresh();
    } on Object catch (e) {
      if (mounted) showSnack(context, '$e');
    }
  }

  @override
  Widget build(BuildContext context) {
    final ctl = _ctl;
    return Scaffold(
      appBar: AppBar(
        title: Text(ctl == null ? context.l10n.netCastTitle : ctl.renderer.name),
        actions: [
          if (ctl == null)
            IconButton(
              tooltip: context.l10n.netSearchAgain,
              icon: const LineIcon(Icons.refresh_rounded),
              onPressed: _discover,
            ),
        ],
      ),
      body: ctl != null ? _remote(ctl) : _picker(),
    );
  }

  Widget _picker() {
    final list = _renderers;
    if (_error != null) return EmptyState(icon: Icons.cast_rounded, title: _error!);
    if (list == null || _busy) {
      return EmptyState(
        icon: Icons.cast_rounded,
        title: _busy ? context.l10n.netCastConnecting : context.l10n.netCastSearching,
      );
    }
    if (list.isEmpty) {
      return EmptyState(
        icon: Icons.tv_off_rounded,
        title: context.l10n.netCastNoTv,
        message: context.l10n.netCastNoTvMessage,
        action: FilledButton.tonal(onPressed: _discover, child: Text(context.l10n.netSearchAgain)),
      );
    }
    return ListView(
      children: [
        Padding(
          padding: const EdgeInsets.all(16),
          child: Text(baseName(widget.path), style: Theme.of(context).textTheme.titleMedium),
        ),
        for (final r in list)
          ListTile(
            leading: IconBadge(Icons.tv_rounded, toolColor('cast')),
            title: Text(r.name),
            subtitle: Text(r.host),
            onTap: () => _cast(r),
          ),
      ],
    );
  }

  Widget _remote(DlnaControl ctl) {
    final max = _dur.inMilliseconds.toDouble();
    return Padding(
      padding: const EdgeInsets.all(24),
      child: Column(
        mainAxisAlignment: MainAxisAlignment.center,
        children: [
          LineIcon(Icons.cast_connected_rounded, size: 96, color: Theme.of(context).colorScheme.primary),
          const SizedBox(height: 16),
          Text(baseName(widget.path), textAlign: TextAlign.center, style: Theme.of(context).textTheme.titleMedium),
          if (_notice != null) ...[
            const SizedBox(height: 12),
            Text(
              _notice!,
              textAlign: TextAlign.center,
              style: TextStyle(color: Theme.of(context).colorScheme.error),
            ),
          ],
          const SizedBox(height: 24),
          if (max > 0)
            Slider(
              value: _pos.inMilliseconds.clamp(0, max).toDouble(),
              max: max,
              onChanged: (v) => setState(() => _pos = Duration(milliseconds: v.round())),
              onChangeEnd: (v) => _act((c) => c.seek(Duration(milliseconds: v.round()))),
            ),
          Text('${formatClock(_pos)} / ${formatClock(_dur)}'),
          const SizedBox(height: 16),
          Row(
            mainAxisAlignment: MainAxisAlignment.center,
            children: [
              IconButton(
                tooltip: context.l10n.netBack10,
                icon: const LineIcon(Icons.replay_10_rounded),
                onPressed: () => _act((c) => c.seek(_pos - const Duration(seconds: 10))),
              ),
              const SizedBox(width: 12),
              IconButton.filled(
                iconSize: 40,
                tooltip: _playing ? context.l10n.netPause : context.l10n.netPlay,
                icon: LineIcon(_playing ? Icons.pause_rounded : Icons.play_arrow_rounded),
                onPressed: () => _act((c) => _playing ? c.pause() : c.play()),
              ),
              const SizedBox(width: 12),
              IconButton(
                tooltip: context.l10n.netForward30,
                icon: const LineIcon(Icons.forward_30_rounded),
                onPressed: () => _act((c) => c.seek(_pos + const Duration(seconds: 30))),
              ),
            ],
          ),
          const SizedBox(height: 24),
          OutlinedButton.icon(
            onPressed: () async {
              await _act((c) => c.stop());
              if (mounted) Navigator.pop(context);
            },
            icon: const LineIcon(Icons.stop_rounded),
            label: Text(context.l10n.netStopCasting),
          ),
        ],
      ),
    );
  }
}
