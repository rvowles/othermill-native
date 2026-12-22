import 'package:material_ui/material_ui.dart';
import 'package:othermill_core/othermill_core.dart';

import '../app_model.dart';
import 'widgets.dart';

class PositionPanel extends StatelessWidget {
  final AppModel model;
  const PositionPanel(this.model, {super.key});

  @override
  Widget build(BuildContext context) {
    final small = Theme.of(context).textTheme.bodySmall!;
    final status = model.status;
    Widget zero(String label, Set<MillAxis> axes) => OutlinedButton(
      style: OutlinedButton.styleFrom(padding: const EdgeInsets.symmetric(horizontal: 10)),
      onPressed: model.canSetOrigin ? () => model.zero(axes) : null,
      child: Text(label),
    );
    return SizedBox(
      width: 270,
      child: Overlay3D(
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          spacing: 6,
          children: [
            Row(
              children: [
                Expanded(
                  child: Text(
                    'Work position (G${53 + model.activeCoordSystem})',
                    style: small.copyWith(fontWeight: FontWeight.bold),
                  ),
                ),
                zero('Zero XY', {MillAxis.x, MillAxis.y}),
              ],
            ),
            for (final axis in MillAxis.values)
              Row(
                spacing: 10,
                children: [
                  Text(
                    axis.name.toUpperCase(),
                    style: mono.copyWith(fontSize: 15, fontWeight: FontWeight.bold),
                  ),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.end,
                      children: [
                        Text(
                          axis.of(status.pos).toStringAsFixed(3),
                          style: mono.copyWith(fontSize: 18, fontWeight: FontWeight.w600),
                        ),
                        Text(
                          'machine ${axis.of(status.mpos).toStringAsFixed(3)}',
                          style: small.merge(mono).copyWith(fontSize: 10),
                        ),
                      ],
                    ),
                  ),
                  zero('Zero', {axis}),
                ],
              ),
            const Divider(height: 8),
            Text(
              'Feed ${status.feed.round()} mm/min · Spindle ${status.spindleSpeed.round()} rpm',
              style: small,
            ),
          ],
        ),
      ),
    );
  }
}

class ProgramSummary extends StatelessWidget {
  final AppModel model;
  const ProgramSummary(this.model, {super.key});

  @override
  Widget build(BuildContext context) {
    final program = model.program!;
    String range(MillAxis axis) =>
        '${axis.name.toUpperCase()} ${axis.of(program.min).toStringAsFixed(1)}…'
        '${axis.of(program.max).toStringAsFixed(1)}';
    return Overlay3D(
      child: Row(
        spacing: 12,
        children: [
          const Icon(Icons.description, size: 18),
          Expanded(
            child: Text(
              model.programName ?? '',
              overflow: TextOverflow.ellipsis,
              style: const TextStyle(fontWeight: FontWeight.w600),
            ),
          ),
          Text('${MillAxis.values.map(range).join('  ')} mm'),
          Text('${program.segments.length} moves'),
        ],
      ),
    );
  }
}
