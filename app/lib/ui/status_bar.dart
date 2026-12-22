import 'dart:async';

import 'package:material_ui/material_ui.dart';
import 'package:othermill_core/othermill_core.dart';

import '../app_model.dart';
import 'widgets.dart';

class StatusBar extends StatelessWidget {
  final AppModel model;
  const StatusBar(this.model, {super.key});

  static String _name(DiscoveredMachine m) =>
      '${m.productName.isEmpty ? 'Othermill' : m.productName} (${m.controlPort.split('/').last})';

  @override
  Widget build(BuildContext context) {
    final flags = model.flags, connected = model.connected;
    final idle = !connected && !model.connecting && !model.disconnecting;
    return Material(
      color: Theme.of(context).colorScheme.surfaceContainer,
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 8),
        child: Row(
          spacing: 10,
          children: [
            SizedBox(
              width: 230,
              child: DropdownButton<DiscoveredMachine>(
                isExpanded: true,
                value: model.selectedMachine,
                hint: const Text('No Othermill found'),
                items: [
                  for (final m in model.machines)
                    DropdownMenuItem(
                      value: m,
                      child: Text(_name(m), overflow: TextOverflow.ellipsis),
                    ),
                ],
                onChanged: idle ? (m) => model.selectedMachine = m : null,
              ),
            ),
            IconButton(
              tooltip: 'Look for mills on USB',
              onPressed: model.refreshMachines,
              icon: const Icon(Icons.refresh),
            ),
            if (idle)
              FilledButton(
                onPressed: model.selectedMachine == null ? null : () => unawaited(model.connect()),
                child: const Text('Connect'),
              )
            else
              OutlinedButton(
                onPressed: connected && !model.disconnecting
                    ? () => unawaited(model.disconnect())
                    : null,
                child: const Text('Disconnect'),
              ),
            Expanded(
              child: Wrap(
                spacing: 8,
                runSpacing: 4,
                crossAxisAlignment: WrapCrossAlignment.center,
                children: [
                  if (!connected)
                    const StatusPill('Offline', Icons.usb_off)
                  else ...[
                    if (flags.interlock)
                      const StatusPill('Cover open', Icons.lock_open, ok: false)
                    else if (model.coverTelemetryAvailable)
                      const StatusPill('Cover closed', Icons.lock, ok: true)
                    else
                      const StatusPill('Cover: not reported', Icons.lock_open),
                    StatusPill(
                      flags.homed ? 'Homed' : 'Not homed',
                      Icons.gps_fixed,
                      ok: flags.homed,
                    ),
                    StatusPill(
                      model.status.stat.label,
                      Icons.monitor_heart_outlined,
                      ok: !flags.estop && !flags.alarmed,
                    ),
                    if (model.firmwareVersion > 0)
                      Text(
                        'firmware ${model.firmwareVersion.toStringAsFixed(2)}',
                        style: Theme.of(context).textTheme.bodySmall,
                      ),
                  ],
                ],
              ),
            ),
            FilledButton.icon(
              style: FilledButton.styleFrom(
                backgroundColor: Colors.red.shade700,
                foregroundColor: Colors.white,
              ),
              onPressed: connected ? model.emergencyStop : null,
              icon: const Icon(Icons.dangerous),
              label: const Text('EMERGENCY STOP', style: TextStyle(fontWeight: FontWeight.bold)),
            ),
          ],
        ),
      ),
    );
  }
}

class StatusPill extends StatelessWidget {
  final String text;
  final IconData icon;

  /// Null: neither good nor bad.
  final bool? ok;
  const StatusPill(this.text, this.icon, {super.key, this.ok});

  @override
  Widget build(BuildContext context) {
    final dark = Theme.of(context).brightness == Brightness.dark;
    final color = switch (ok) {
      true => dark ? Colors.green.shade300 : Colors.green.shade800,
      false => warningColor(context),
      null => Theme.of(context).colorScheme.onSurfaceVariant,
    };
    return DecoratedBox(
      decoration: BoxDecoration(
        color: color.withValues(alpha: 0.15),
        borderRadius: BorderRadius.circular(20),
      ),
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 9, vertical: 4),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          spacing: 5,
          children: [
            Icon(icon, size: 14, color: color),
            Text(text, style: Theme.of(context).textTheme.labelMedium?.copyWith(color: color)),
          ],
        ),
      ),
    );
  }
}

/// Says why nothing can move, and offers what helps.
class LockBanner extends StatelessWidget {
  final AppModel model;
  final String reason;
  const LockBanner(this.model, this.reason, {super.key});

  @override
  Widget build(BuildContext context) {
    final flags = model.flags;
    return ColoredBox(
      color: warningColor(context).withValues(alpha: 0.14),
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 6),
        child: Row(
          spacing: 8,
          children: [
            Icon(Icons.warning_amber, size: 18, color: warningColor(context)),
            Expanded(child: Text(reason)),
            if (model.canAcceptMissingTelemetry)
              OutlinedButton(
                onPressed: model.acceptMissingTelemetry,
                child: const Text('Use it without cover and e-stop monitoring'),
              ),
            if (flags.alarmed && !flags.interlock && !flags.estop)
              OutlinedButton(onPressed: model.clearAlarm, child: const Text('Clear alarm')),
            if (model.homingAllowed && !flags.homed)
              FilledButton(
                onPressed: () => unawaited(model.home()),
                child: const Text('Home axes now'),
              ),
          ],
        ),
      ),
    );
  }
}
