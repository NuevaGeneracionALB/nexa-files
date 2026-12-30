import 'package:material_ui/material_ui.dart';

import '../../core/format.dart';
import '../../core/shrink.dart';
import '../../l10n/l10n.dart';
import '../widgets/line_icon.dart';

extension ShrinkLevelText on ShrinkLevel {
  String label(AppLocalizations l) => switch (this) {
    ShrinkLevel.light => l.shrinkLight,
    ShrinkLevel.medium => l.shrinkMedium,
    ShrinkLevel.strong => l.shrinkStrong,
  };

  String hint(AppLocalizations l) => switch (this) {
    ShrinkLevel.light => l.shrinkLightHint,
    ShrinkLevel.medium => l.shrinkMediumHint,
    ShrinkLevel.strong => l.shrinkStrongHint,
  };
}

/// "18,4 MB › 2,1 MB" e uma linha embaixo; enquanto calcula, o andamento.
class ShrinkSizes extends StatelessWidget {
  const ShrinkSizes({
    super.key,
    required this.before,
    this.after,
    this.progress = 0,
    this.note,
    this.good = true,
    this.about = false,
  });
  final int before;
  final int? after; // null: calculando
  final double progress;
  final String? note;
  final bool good;
  final bool about; // tamanho estimado: "≈"

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme, dark = scheme.brightness == Brightness.dark;
    final green = dark ? const Color(0xFF34D399) : const Color(0xFF047857);
    const big = TextStyle(fontSize: 25, fontWeight: FontWeight.w700);
    return Container(
      padding: const EdgeInsets.all(18),
      decoration: BoxDecoration(
        color: scheme.surfaceContainerHigh,
        borderRadius: BorderRadius.circular(22),
        border: Border.all(color: scheme.outlineVariant),
      ),
      child: Column(
        spacing: 8,
        children: [
          FittedBox(
            child: Row(
              spacing: 12,
              children: [
                Text(
                  formatBytes(before),
                  style: big.copyWith(color: scheme.onSurfaceVariant, fontWeight: FontWeight.w500),
                ),
                LineIcon(Icons.chevron_right_rounded, size: 22, color: scheme.primary),
                Text(after == null ? '…' : '${about ? '≈ ' : ''}${formatBytes(after!)}', style: big),
              ],
            ),
          ),
          if (after == null)
            Padding(
              padding: const EdgeInsets.symmetric(vertical: 8),
              child: LinearProgressIndicator(value: progress == 0 ? null : progress),
            )
          else if (note != null)
            Text(
              note!,
              textAlign: TextAlign.center,
              style: TextStyle(fontWeight: FontWeight.w600, color: good ? green : scheme.onSurfaceVariant),
            ),
        ],
      ),
    );
  }
}

/// Antes e depois no mesmo lugar, com uma linha que se arrasta para os lados.
class BeforeAfter extends StatefulWidget {
  const BeforeAfter({super.key, required this.before, required this.after});
  final Widget before;
  final Widget? after; // null: ainda calculando

  @override
  State<BeforeAfter> createState() => _BeforeAfterState();
}

class _BeforeAfterState extends State<BeforeAfter> {
  /// A linha é branca, e a maioria dos documentos também.
  static const _shade = [BoxShadow(color: Color(0x99000000), blurRadius: 4)];
  double _at = .5;

  @override
  Widget build(BuildContext context) {
    final l = context.l10n, scheme = Theme.of(context).colorScheme;
    String percent(double v) => '${(v.clamp(0.0, 1.0) * 100).round()}%';
    Widget tag(String text) => Container(
      padding: const EdgeInsets.symmetric(horizontal: 11, vertical: 5),
      decoration: BoxDecoration(color: const Color(0xAA000000), borderRadius: BorderRadius.circular(20)),
      child: Text(
        text,
        style: const TextStyle(fontSize: 12, fontWeight: FontWeight.w500, color: Colors.white),
      ),
    );
    return Container(
      height: 240,
      foregroundDecoration: BoxDecoration(
        borderRadius: BorderRadius.circular(20),
        border: Border.all(color: scheme.outlineVariant),
      ),
      child: ClipRRect(
        borderRadius: BorderRadius.circular(20),
        child: ColoredBox(
          color: scheme.surfaceContainerLowest,
          child: LayoutBuilder(
            builder: (context, box) => Semantics(
              label: l.shrinkCompare,
              slider: true,
              value: percent(_at),
              increasedValue: percent(_at + .1),
              decreasedValue: percent(_at - .1),
              onIncrease: () => setState(() => _at = (_at + .1).clamp(0.0, 1.0)),
              onDecrease: () => setState(() => _at = (_at - .1).clamp(0.0, 1.0)),
              child: GestureDetector(
                behavior: HitTestBehavior.opaque,
                excludeFromSemantics: true,
                onHorizontalDragUpdate: (d) =>
                    setState(() => _at = (d.localPosition.dx / box.maxWidth).clamp(0.0, 1.0)),
                onTapUp: (d) => setState(() => _at = (d.localPosition.dx / box.maxWidth).clamp(0.0, 1.0)),
                child: ExcludeSemantics(
                  child: Stack(
                    fit: StackFit.expand,
                    children: [
                      widget.before,
                      if (widget.after case final after?) ...[
                        ClipRect(clipper: _From(_at), child: after),
                        Positioned(
                          left: (_at * box.maxWidth - 1).clamp(0.0, box.maxWidth - 2),
                          top: 0,
                          bottom: 0,
                          width: 2,
                          child: const DecoratedBox(
                            decoration: BoxDecoration(color: Colors.white, boxShadow: _shade),
                          ),
                        ),
                        Positioned(
                          left: (_at * box.maxWidth - 17).clamp(2.0, box.maxWidth - 36),
                          top: box.maxHeight / 2 - 17,
                          child: const DecoratedBox(
                            decoration: BoxDecoration(shape: BoxShape.circle, boxShadow: _shade),
                            child: CircleAvatar(
                              radius: 17,
                              backgroundColor: Colors.white,
                              child: LineIcon(Icons.swap_horiz_rounded, size: 18, color: Color(0xFF111111)),
                            ),
                          ),
                        ),
                        Positioned(left: 10, top: 10, child: tag(l.shrinkBefore)),
                        Positioned(right: 10, top: 10, child: tag(l.shrinkAfter)),
                      ],
                    ],
                  ),
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}

class _From extends CustomClipper<Rect> {
  const _From(this.at);
  final double at;

  @override
  Rect getClip(Size size) => Rect.fromLTRB(size.width * at, 0, size.width, size.height);
  @override
  bool shouldReclip(_From old) => old.at != at;
}

/// Leve, Média ou Forte, com a explicação embaixo. [value] null: vale outra escolha.
class ShrinkLevels extends StatelessWidget {
  const ShrinkLevels({super.key, required this.value, required this.onChanged});
  final ShrinkLevel? value;
  final void Function(ShrinkLevel) onChanged;

  @override
  Widget build(BuildContext context) {
    final l = context.l10n;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Text(l.shrinkAmount, style: const TextStyle(fontWeight: FontWeight.w600)),
        const SizedBox(height: 9),
        SegmentedButton<ShrinkLevel>(
          showSelectedIcon: false,
          emptySelectionAllowed: true,
          segments: [for (final v in ShrinkLevel.values) ButtonSegment(value: v, label: Text(v.label(l)))],
          selected: {?value},
          onSelectionChanged: (v) {
            if (v.isNotEmpty) onChanged(v.first);
          },
        ),
        const SizedBox(height: 9),
        Text(
          value?.hint(l) ?? l.shrinkFitHint, // sempre uma linha: sem ela, o que está embaixo pularia
          style: TextStyle(fontSize: 12.5, color: Theme.of(context).colorScheme.onSurfaceVariant),
        ),
      ],
    );
  }
}

/// Compartilhar e Salvar, no pé da tela.
class ShrinkButtons extends StatelessWidget {
  const ShrinkButtons({
    super.key,
    this.onShare,
    this.onSave,
    this.saveIcon = Icons.check_rounded,
    this.saveLabel, // null: "Salvar"
  });
  final VoidCallback? onShare, onSave;
  final IconData saveIcon;
  final String? saveLabel;

  @override
  Widget build(BuildContext context) => Padding(
    padding: const EdgeInsets.fromLTRB(16, 8, 16, 16),
    child: Row(
      spacing: 12,
      children: [
        Expanded(
          child: OutlinedButton.icon(
            style: OutlinedButton.styleFrom(
              minimumSize: const Size(0, 52),
              padding: const EdgeInsets.symmetric(horizontal: 8),
            ),
            onPressed: onShare,
            icon: const LineIcon(Icons.share_rounded, size: 20),
            label: Text(context.l10n.share, maxLines: 1, overflow: TextOverflow.ellipsis),
          ),
        ),
        Expanded(
          child: FilledButton.icon(
            style: FilledButton.styleFrom(minimumSize: const Size(0, 52)),
            onPressed: onSave,
            icon: LineIcon(saveIcon, size: 20),
            label: Text(saveLabel ?? context.l10n.save, maxLines: 1, overflow: TextOverflow.ellipsis),
          ),
        ),
      ],
    ),
  );
}

/// Corpo comum às duas telas: rola se não couber e não se estica demais no PC.
class ShrinkBody extends StatelessWidget {
  const ShrinkBody({super.key, required this.children, required this.buttons});
  final List<Widget> children;
  final Widget buttons;

  @override
  Widget build(BuildContext context) => SafeArea(
    child: Center(
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 620),
        child: Column(
          children: [
            Expanded(
              child: ListView(
                padding: const EdgeInsets.fromLTRB(16, 4, 16, 8),
                children: [
                  for (final (i, c) in children.indexed)
                    Padding(
                      padding: EdgeInsets.only(top: i == 0 ? 0 : 16),
                      child: c,
                    ),
                ],
              ),
            ),
            buttons,
          ],
        ),
      ),
    ),
  );
}

/// Título com uma linha menor embaixo.
Widget shrinkTitle(BuildContext context, String title, String subtitle) => Column(
  crossAxisAlignment: CrossAxisAlignment.start,
  children: [
    Text(title, style: const TextStyle(fontSize: 18), overflow: TextOverflow.ellipsis),
    Text(
      subtitle,
      overflow: TextOverflow.ellipsis,
      style: TextStyle(
        fontSize: 12.5,
        fontWeight: FontWeight.w400,
        color: Theme.of(context).colorScheme.onSurfaceVariant,
      ),
    ),
  ],
);
