import 'dart:async';
import 'dart:io';

import 'package:othermill_core/othermill_core.dart';

const _usage = '''
othermill: command-line tool for Othermill and Bantam Tools mills

  othermill list                      Show the connected mills
  othermill status [--wait <seconds>] Connect and print the status (default 10 s)
  othermill status --watch-spindle    Print the spindle's state until Ctrl-C
  othermill monitor                   Connect and print everything until Ctrl-C
  othermill jog --axis <x|y|z> [--delta <mm>] [--target <mm>]
                                      One jog, by or to a machine position
  othermill home                      Home the mill
  othermill probe [--start <mm>] [--dist <mm>] [--speed <mm/min>]
                                      Probe Z (default: from -5 to the end of travel)
  othermill spindle <rpm|off>         Run the spindle for 3 seconds, or stop it
  othermill send --line '<gcode>' [--unsafe]
                                      Check and run one line of G-code
  othermill clear-alarm               Clear an alarm; home the mill afterwards

Commands that move are refused unless the mill is homed and idle, the cover is
closed and no e-stop is active. Ctrl-C stops the mill before the program ends.
''';

late final List<String> _arguments;

String? _option(String name) {
  final i = _arguments.indexOf(name);
  return i >= 0 && i + 1 < _arguments.length ? _arguments[i + 1] : null;
}

/// Ends the program with a message.
class _Refused implements Exception {
  final String message;
  const _Refused(this.message);
}

double? _number(String name) {
  final text = _option(name);
  if (text == null) {
    if (_arguments.contains(name)) throw _Refused('$name needs a number');
    return null;
  }
  final value = double.tryParse(text);
  if (value == null || !value.isFinite) throw _Refused('$name must be a finite number');
  return value;
}

Future<void> main(List<String> arguments) async {
  _arguments = arguments;
  int code;
  try {
    code = await _run(arguments.firstOrNull);
  } on _Refused catch (e) {
    stderr.writeln(e.message);
    code = 1;
  } on CoreError catch (e) {
    stderr.writeln('refused or failed: $e');
    code = 1;
  }
  await stdout.flush();
  exit(code);
}

Future<int> _run(String? command) async {
  switch (command) {
    case null || 'help' || '--help' || '-h':
      print(_usage);
    case 'list':
      _findMachine();
    case 'status':
      final wait = _number('--wait') ?? 10;
      final watchSpindle = _arguments.contains('--watch-spindle');
      await _withMill((mill) async {
        if (watchSpindle) {
          mill.onStatus = _printSpindle;
          print('watching the spindle; Ctrl-C to end');
          await _forever;
        }
        print('initialized; status for $wait s');
        await Future<void>.delayed(Duration(milliseconds: (wait * 1000).round()));
      });
    case 'monitor':
      await _withMill((mill) {
        print('monitoring; Ctrl-C to end');
        return _forever;
      });
    case 'jog':
      final name = (_option('--axis') ?? 'x').toLowerCase();
      final axis = MillAxis.values.asNameMap()[name];
      if (axis == null) throw const _Refused('--axis must be x, y or z');
      final target = _number('--target'), delta = _number('--delta') ?? 1;
      await _withMill((mill) async {
        target != null ? mill.jog(axis, target) : mill.jogBy(axis, delta);
        await _untilMotionEnds(mill);
      });
    case 'home':
      await _withMill((mill) async {
        print('homing');
        await mill.home();
        print('homed');
      });
    case 'probe':
      final start = _number('--start') ?? -5;
      final distance = _number('--dist'), speed = _number('--speed') ?? 100;
      await _withMill((mill) async {
        // A fixed default would be refused on a mill with less Z travel.
        final z = await mill.probeZ(
          startZ: start,
          distance: distance ?? mill.limits.min.z - start,
          speed: speed,
        );
        print('touched at Z ${z.toStringAsFixed(3)} (machine coordinates)');
      });
    case 'spindle':
      final what = _arguments.length > 1 ? _arguments[1] : 'off';
      final rpm = int.tryParse(what);
      if (what != 'off' && (rpm == null || rpm <= 0)) {
        throw const _Refused('spindle needs a speed in rpm, or "off"');
      }
      await _withMill((mill) async {
        if (rpm != null) {
          mill.spindleOn(rpm);
          await Future<void>.delayed(const Duration(seconds: 3));
        }
        mill.spindleOff();
        await Future<void>.delayed(const Duration(seconds: 1));
      });
    case 'send':
      await _send();
    case 'clear-alarm':
      await _withMill((mill) async {
        mill.clearAlarm();
        await Future<void>.delayed(const Duration(seconds: 1));
        print('alarm cleared; home the mill before moving it');
      });
    default:
      stderr.writeln(_usage);
      return 1;
  }
  return 0;
}

Future<void> _send() async {
  final line = _option('--line');
  if (line == null) throw const _Refused('send needs --line');
  if (line.contains(RegExp('[{}]'))) throw const _Refused('send is for G-code, not for JSON');
  if (_arguments.contains('--unsafe')) {
    return _withMill((mill) => mill.runProgram(line.split('\n')));
  }
  final program = GCodeParser.parse(line);
  if (program.rejected.isNotEmpty) {
    throw _Refused('refused: ${program.rejected.map((r) => r.reason).join('; ')}');
  }
  if (program.streamableLines.isEmpty) throw const _Refused('refused: nothing to send');
  await _withMill((mill) async {
    if (program.maxRequestedRpm > mill.maxRpm) {
      throw _Refused(
        'refused: S${program.maxRequestedRpm} is above this mill\'s ${mill.maxRpm} rpm',
      );
    }
    if (!mill.limitsValid) throw const _Refused('refused: the mill has not reported its travel');
    final origin = mill.status.workOrigin;
    if (program.segments.isNotEmpty &&
        !mill.limits.contains(program.min + origin, program.max + origin)) {
      throw _Refused(
        'refused: ${program.min + origin} to ${program.max + origin} '
        'is outside the travel of this mill',
      );
    }
    await mill.runProgram(program.streamableLines);
    print('done');
  });
}

final _forever = Completer<void>().future;

DiscoveredMachine _findMachine() {
  final machines = MachineDiscovery.machines();
  for (final m in machines) {
    print(
      'found: ${m.type.label} (type ${m.type.number}) on ${m.controlPort}, '
      'serial number ${m.serialNumber}',
    );
  }
  if (machines.isNotEmpty) return machines.first;
  throw _Refused(
    MachineDiscovery.millInUpdateMode()
        ? 'A mill is connected, but it waits for a firmware update. Turn it off and on, '
              'or finish the update with the vendor software.'
        : 'No mill found.',
  );
}

/// Connects, runs [body], and always stops the mill and closes the port.
Future<void> _withMill(Future<void> Function(MachineController mill) body) async {
  final machine = _findMachine();
  final mill = MachineController(machine, NativeSerialPort(machine.controlPort))
    ..onLog = ((line, received) => print('${received ? '»' : '«'} $line'))
    ..onEvent = print
    ..onFlagsChanged = _printFlags
    ..onStatus = _printStatus;
  final lost = Completer<void>();
  mill.onDisconnected = (reason) {
    if (!lost.isCompleted) lost.completeError(_Refused('disconnected: $reason'));
  };
  final interrupts = ProcessSignal.sigint.watch().listen((_) async {
    print('stopping the mill');
    await mill.disconnect();
    exit(130);
  });
  final awake = KeepAwake();
  try {
    if (!await awake.enable()) stderr.writeln('warning: this computer may go to sleep by itself');
    if (!await mill.connectAndInitialize()) throw const _Refused('could not connect to the mill');
    await Future.any([body(mill), lost.future]);
  } finally {
    await mill.disconnect();
    awake.disable();
    await interrupts.cancel();
  }
}

/// Reports lag behind a command, so wait for the start of a move first.
Future<void> _untilMotionEnds(MachineController mill) async {
  Future<void> until(bool Function() done, int seconds) async {
    for (var i = 0; i < seconds * 10 && !done(); i++) {
      await Future<void>.delayed(const Duration(milliseconds: 100));
    }
  }

  await until(() => mill.status.stat.isMoving, 2);
  await until(() => !mill.status.stat.isMoving, 30);
}

void _printFlags(MachineFlags f) => print(
  [
    f.connected ? 'connected' : 'disconnected',
    if (f.initializing) 'initializing',
    f.homed ? 'homed' : 'NOT HOMED',
    f.interlock ? 'COVER OPEN' : 'cover closed',
    if (f.estop) 'E-STOP',
    if (f.alarmed) 'ALARM',
    f.idle ? 'idle' : 'moving',
  ].join(' | '),
);

void _printStatus(StatusReport s) =>
    print('${s.stat.label} at ${s.mpos}, feed ${s.feed}, spindle ${s.spindleSpeed} rpm');

void _printSpindle(StatusReport s) {
  final on = switch (s.spindleRunning) {
    true => 'RUNNING',
    false => 'off',
    null => 'not reported',
  };
  print(
    'spindle $on (spc ${s.spindleState}, ${s.spindleSpeed} rpm), '
    '${s.stat.label}, Z ${s.mpos.z}',
  );
}
