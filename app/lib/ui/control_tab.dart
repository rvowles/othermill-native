import 'dart:async';

import 'package:material_ui/material_ui.dart';
import 'package:othermill_core/othermill_core.dart';

import '../app_model.dart';
import 'widgets.dart';

class ControlTab extends StatelessWidget {
  final AppModel model;
  const ControlTab(this.model, {super.key});

  @override
  Widget build(BuildContext context) => ListView(
    padding: const EdgeInsets.all(10),
    children: [_jogging(context), _probing(context), _spindle(context)],
  );

  Widget _jog(String label, IconData icon, MillAxis axis, int direction) => JogButton(
    key: ValueKey('jog $label'),
    label: label,
    icon: icon,
    enabled: model.jogButtonsEnabled,
    onPress: () => model.pressJog(axis, direction),
    onRelease: model.stopJog,
  );

  Widget _jogging(BuildContext context) => Section(
    icon: Icons.open_with,
    title: 'Jog',
    trailing: OutlinedButton(
      onPressed: model.homingAllowed ? () => unawaited(model.home()) : null,
      child: const Text('Home axes'),
    ),
    children: [
      SegmentedButton<double>(
        showSelectedIcon: false,
        segments: [
          for (final step in const [0.1, 0.5, 1.0, 5.0, 10.0])
            ButtonSegment(value: step, label: Text(step < 1 ? '$step' : '${step.toInt()}')),
        ],
        selected: {model.jogStep},
        onSelectionChanged: model.continuousJogMode ? null : (s) => model.setJogStep(s.first),
      ),
      SwitchListTile(
        dense: true,
        contentPadding: EdgeInsets.zero,
        title: const Text('Move while the button is held'),
        value: model.continuousJogMode,
        onChanged: model.setContinuousJogMode,
      ),
      Row(
        mainAxisAlignment: MainAxisAlignment.spaceEvenly,
        children: [
          Column(
            spacing: 6,
            children: [
              _jog('Y+', Icons.keyboard_arrow_up, MillAxis.y, 1),
              Row(
                spacing: 58,
                children: [
                  _jog('X−', Icons.keyboard_arrow_left, MillAxis.x, -1),
                  _jog('X+', Icons.keyboard_arrow_right, MillAxis.x, 1),
                ],
              ),
              _jog('Y−', Icons.keyboard_arrow_down, MillAxis.y, -1),
            ],
          ),
          Column(
            spacing: 12,
            children: [
              _jog('Z+', Icons.arrow_upward, MillAxis.z, 1),
              _jog('Z−', Icons.arrow_downward, MillAxis.z, -1),
            ],
          ),
        ],
      ),
    ],
  );

  Widget _probing(BuildContext context) {
    final last = model.lastProbeZ;
    Widget slider(
      String label,
      double value,
      double min,
      double max,
      double step,
      void Function(double) onChanged,
    ) => Row(
      children: [
        SizedBox(width: 78, child: Text(label)),
        Expanded(
          child: Slider(
            value: value,
            min: min,
            max: max,
            divisions: ((max - min) / step).round(),
            onChanged: model.probing ? null : onChanged,
          ),
        ),
        SizedBox(
          width: 44,
          child: Text(
            value.toStringAsFixed(step < 1 ? 1 : 0),
            textAlign: TextAlign.end,
            style: mono,
          ),
        ),
      ],
    );
    return Section(
      icon: Icons.vertical_align_bottom,
      title: 'Z probe',
      trailing: last == null ? null : Text('Last ${last.toStringAsFixed(3)} mm', style: mono),
      children: [
        Text(
          'Put a conductive tool above the bare bed or the copper before you probe.',
          style: Theme.of(context).textTheme.bodySmall,
        ),
        slider('Start Z', model.probeStartZ, -15, 0, 0.5, (v) => model.setProbe(startZ: v)),
        slider('Distance', model.probeDistance, -120, -10, 5, (v) => model.setProbe(distance: v)),
        slider('mm/min', model.probeSpeed, 20, 150, 10, (v) => model.setProbe(speed: v)),
        Row(
          spacing: 8,
          children: [
            Expanded(
              child: FilledButton(
                onPressed: model.motionAllowed ? () => unawaited(model.probe()) : null,
                child: Text(model.probing ? 'Probing…' : 'Probe Z'),
              ),
            ),
            OutlinedButton(
              onPressed: last != null && model.canSetOrigin ? model.zeroZAtProbe : null,
              child: const Text('Set Z = 0 there'),
            ),
          ],
        ),
      ],
    );
  }

  Widget _spindle(BuildContext context) {
    final running = model.spindleRunning, max = model.maxRpm.toDouble();
    return Section(
      icon: Icons.cyclone,
      title: 'Spindle',
      trailing: Text('${model.spindleRpm.round()} rpm', style: mono),
      children: [
        Slider(
          value: model.spindleRpm,
          min: AppModel.minSpindleRpm.toDouble(),
          max: max,
          divisions: ((max - AppModel.minSpindleRpm) / 500).round(),
          onChanged: model.connected && !running ? model.setSpindleRpm : null,
        ),
        Row(
          children: [
            for (final rpm in const [8000, 12000, 16500, 24000])
              if (rpm <= max)
                TextButton(
                  style: TextButton.styleFrom(
                    minimumSize: const Size(44, 32),
                    padding: EdgeInsets.zero,
                  ),
                  onPressed: running ? null : () => model.setSpindleRpm(rpm.toDouble()),
                  child: Text('${rpm / 1000}k'.replaceFirst('.0', '')),
                ),
            const Spacer(),
            FilledButton(
              style: running ? FilledButton.styleFrom(backgroundColor: Colors.red.shade700) : null,
              onPressed: running || model.motionAllowed ? model.toggleSpindle : null,
              child: Text(
                running
                    ? (model.streaming ? 'Stop job and spindle' : 'Stop spindle')
                    : 'Start spindle',
              ),
            ),
          ],
        ),
      ],
    );
  }
}

/// Calls [onPress] when it is pressed, and [onRelease] in every case in which
/// it stops being pressed.
class JogButton extends StatefulWidget {
  final String label;
  final IconData icon;
  final bool enabled;
  final VoidCallback onPress, onRelease;
  const JogButton({
    super.key,
    required this.label,
    required this.icon,
    required this.enabled,
    required this.onPress,
    required this.onRelease,
  });

  @override
  State<JogButton> createState() => _JogButtonState();
}

class _JogButtonState extends State<JogButton> {
  int? _pointer;

  void _release() {
    if (_pointer == null) return;
    setState(() => _pointer = null);
    widget.onRelease();
  }

  @override
  void didUpdateWidget(JogButton old) {
    super.didUpdateWidget(old);
    if (!widget.enabled && _pointer != null) {
      _pointer = null;
      // Not during a build: it notifies the listeners.
      scheduleMicrotask(widget.onRelease);
    }
  }

  @override
  void dispose() {
    if (_pointer != null) scheduleMicrotask(widget.onRelease);
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    return Semantics(
      button: true,
      enabled: widget.enabled,
      label: 'Jog ${widget.label}',
      child: Listener(
        onPointerDown: (event) {
          if (!widget.enabled || _pointer != null) return;
          setState(() => _pointer = event.pointer);
          widget.onPress();
        },
        onPointerUp: (event) => event.pointer == _pointer ? _release() : null,
        onPointerCancel: (event) => event.pointer == _pointer ? _release() : null,
        child: Opacity(
          opacity: widget.enabled ? 1 : 0.45,
          child: Container(
            width: 52,
            height: 52,
            decoration: BoxDecoration(
              color: _pointer != null ? colors.primaryContainer : colors.surfaceContainerHighest,
              border: Border.all(color: colors.outlineVariant),
              borderRadius: BorderRadius.circular(8),
            ),
            child: ExcludeSemantics(
              child: Column(
                mainAxisAlignment: MainAxisAlignment.center,
                children: [
                  Icon(widget.icon, size: 22),
                  Text(widget.label, style: const TextStyle(fontSize: 11)),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}
