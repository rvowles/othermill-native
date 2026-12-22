import 'package:othermill_core/othermill_core.dart';
import 'package:othermill_core/testing.dart';
import 'package:test/test.dart';

import 'bench.dart';

void main() {
  group('homing', () {
    scenario('completes when the cycle is over', (bench) {
      final (mill, controller) = bench.connectedMill(homed: false);
      expect(controller.flags.homed, isFalse);
      bench.home(controller);
      expect(mill.executed, contains('G28.2 Z0X0Y0'));
    });

    scenario('is refused while homing', (bench) {
      final (mill, controller) = bench.connectedMill(homed: false);
      final first = Outcome(controller.home()), second = Outcome(controller.home());
      bench.pause(0);
      expect(second.failed, isTrue);
      bench.timeUntilDone(first, 5);
      expect(first.succeeded, isTrue);
      expect(mill.executed.where((l) => l.startsWith('G28.2')), hasLength(1));
      bench.home(controller);
    });

    scenario('fails without a mill', (bench) {
      final homing = Outcome(bench.controllerFor(FakeMill()).home());
      bench.pause(0);
      expect(homing.error, CoreError.machineNotConnected);
    });

    scenario('is needed again after an alarm', (bench) {
      final (mill, controller) = bench.connectedMill();
      mill.change(() => mill.stat = 2);
      bench.pause(3);
      expect(controller.flags.alarmed, isTrue);
      expect(controller.flags.homed, isFalse);
      controller.clearAlarm();
      bench.pause(0.5);
      expect(controller.flags.alarmed, isFalse);
      expect(controller.flags.homed, isFalse);
      mill.ignored.clear();
      bench.home(controller);
      expect(mill.ignored, isEmpty);
    });

    scenario('is needed again after the cover was open', (bench) {
      final (mill, controller) = bench.connectedMill();
      mill.change(() => mill.safe = 1);
      bench.pause(0.1);
      expect(controller.flags.interlock, isTrue);
      expect(controller.flags.homed, isFalse);
      mill.change(() => mill.safe = 0);
      controller.requestStatus(); // a full report, with home == 1
      bench.pause(0.5);
      expect(controller.flags.homed, isFalse);
      expect(() => controller.jog(MillAxis.x, 5), throwsA(CoreError.notHomed));
      bench.home(controller);
    });

    scenario('is needed again after an emergency stop, also after reconnecting', (bench) {
      final mill = FakeMill();
      final first = bench.controllerFor(mill);
      bench.connect(first);
      bench.home(first);
      first.cancel(retractZ: false, reason: CoreError.safetyStop);
      bench.pause(2.5);
      expect(first.flags.homed, isFalse);
      bench.timeUntilDone(Outcome(first.disconnect()), 10);
      final second = bench.controllerFor(mill);
      bench.connect(second);
      bench.pause(0.5);
      expect(second.flags.homed, isFalse);
      bench.home(second);
      bench.timeUntilDone(Outcome(second.disconnect()), 10);
      final third = bench.controllerFor(mill);
      bench.connect(third);
      bench.pause(0.5);
      expect(third.flags.homed, isTrue, reason: 'a normal reconnect keeps a homed mill homed');
    });

    scenario('ends when the mill never moves', (bench) {
      final (mill, controller) = bench.connectedMill(homed: false);
      mill.silent = true;
      final homing = Outcome(controller.home());
      expect(bench.timeUntilDone(homing, 100), greaterThan(80));
      expect(homing.failed, isTrue);
    });
  });

  group('the e-stop', () {
    scenario('stops the spindle, is acknowledged, and requires homing', (bench) {
      final (mill, controller) = bench.connectedMill();
      final job = Outcome(controller.runProgram(['M3 S9000', 'G1 X20 Y20 F300']));
      bench.pause(0.3);
      expect(mill.spindle, 1);
      mill.pressEstop();
      bench.pause(0.1);
      expect(job.failed, isTrue);
      expect(controller.flags.estop, isTrue);
      expect(mill.spindle, 0);
      expect(mill.received, contains('{"estpc":""}'));
      mill.change(() => mill.estop = 0);
      bench.pause(0.5);
      expect(controller.flags.estop, isFalse);
      expect(controller.flags.homed, isFalse);
      mill.ignored.clear();
      bench.home(controller);
      expect(mill.ignored, isEmpty);
    });
  });

  group('start-up', () {
    (FakeMill, MachineController, List<String>) connected(
      Bench bench,
      void Function(FakeMill) prepare,
    ) {
      final mill = FakeMill(), events = <String>[];
      prepare(mill);
      final controller = bench.controllerFor(mill)..onEvent = events.add;
      bench.connect(controller);
      return (mill, controller, events);
    }

    for (final (build, known) in [(72.73, true), (101.06, true), (71.02, false)]) {
      scenario('firmware build $build is ${known ? '' : 'not '}configured', (bench) {
        final (mill, _, events) = connected(bench, (m) => m.build = build);
        expect(mill.received.contains('{"sys":{"ja":1000000}}'), known);
        expect(mill.received.contains('{"mt":600}'), known);
        expect(events.any((e) => e.contains('firmware')), !known);
      });
    }

    for (final (six, seven, hardware, rpm) in [
      (0, 0, HardwareVersion.v2, 16500),
      (0, 1, HardwareVersion.pro, 28000),
      (1, 0, HardwareVersion.bantam, 28000),
      (1, 1, HardwareVersion.bantam, 28000),
      (-1, -1, HardwareVersion.v2, 16500), // not readable: the lower limit
    ]) {
      scenario('switch inputs $six and $seven mean $hardware', (bench) {
        final (_, controller, _) = connected(bench, (m) => m.switches = {'6': six, '7': seven});
        expect(controller.hardware, hardware);
        expect(controller.maxRpm, rpm);
      });
    }

    scenario('fails for a device that never identifies itself', (bench) {
      final mill = FakeMill()..silent = true;
      final controller = bench.controllerFor(mill);
      final connected = Outcome(controller.connectAndInitialize());
      bench.timeUntilDone(connected, 10);
      expect(connected.value, isFalse);
      expect(mill.received, ['{"sys":null}']);
      expect(() => controller.jog(MillAxis.x, 1), throwsA(isA<CoreError>()));
    });

    scenario('disconnecting while the port opens leaves it closed', (bench) {
      final controller = bench.controllerFor(FakeMill());
      final connecting = Outcome(controller.connect());
      final leaving = Outcome(controller.disconnect());
      bench.pause(5);
      expect((connecting.value, leaving.done), (false, true));
      expect(controller.isConnected, isFalse);
    });

    scenario('G-code runs after a session that ended with a flush', (bench) {
      final mill = FakeMill()..waitingForProgramEnd = true;
      bench.connect(bench.controllerFor(mill));
      expect(mill.ignored, isEmpty);
      expect(mill.executed, contains('G21 G90'));
    });

    scenario('a V1 goes no lower than the vendor allows', (bench) {
      expect(bench.connectedMill(homed: false, v1: true).$2.limits.min.z, -65.5);
      expect(bench.connectedMill(homed: false).$2.limits.min.z, -60.1);
    });
  });
}
