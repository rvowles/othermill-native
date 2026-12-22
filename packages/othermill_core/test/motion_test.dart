import 'package:othermill_core/othermill_core.dart';
import 'package:othermill_core/testing.dart';
import 'package:test/test.dart';

import 'bench.dart';

Iterable<String> probes(FakeMill mill) => mill.executed.where((l) => l.startsWith('G38.2'));

void main() {
  group('probing', () {
    Outcome<double> probe(Bench bench, MachineController controller) {
      final result = Outcome(controller.probeZ(startZ: -5, distance: -40));
      bench.timeUntilDone(result, 10);
      return result;
    }

    scenario('a V1 probes twice and reports the slow one', (bench) {
      final (mill, controller) = bench.connectedMill(v1: true);
      mill.contacts.addAll([-20, -20.05]);
      expect(probe(bench, controller).value, -20.05);
      expect(probes(mill), [endsWith('F100'), endsWith('F20')]);
      final first = mill.executed.indexWhere((l) => l.startsWith('G38.2'));
      expect(mill.executed.skip(first), contains('G53 G0 Z-19.200'));
      expect(controller.flags.idle, isTrue);
    });
    scenario('a V1 fails without a second contact', (bench) {
      final (mill, controller) = bench.connectedMill(v1: true);
      mill.contacts.addAll([-20, null]);
      expect(probe(bench, controller).failed, isTrue);
    });
    scenario('a V1 fails without a first contact', (bench) {
      final (mill, controller) = bench.connectedMill(v1: true);
      mill.contacts.add(null);
      expect(probe(bench, controller).failed, isTrue);
      expect(probes(mill), hasLength(1));
    });
    scenario('other mills probe once, and refuse a second probe meanwhile', (bench) {
      final (mill, controller) = bench.connectedMill();
      final first = Outcome(controller.probeZ(startZ: -5, distance: -40));
      final second = Outcome(controller.probeZ(startZ: -5, distance: -40));
      bench.pause(0);
      expect(second.failed, isTrue);
      bench.timeUntilDone(first, 8);
      expect(first.value, -20);
      expect(probes(mill), hasLength(1));
      expect(mill.position['z'], -18, reason: 'it ends 2 mm above the contact');
      controller.jog(MillAxis.z, -10);
    });
    scenario('refuses parameters outside the travel', (bench) {
      final (mill, controller) = bench.connectedMill();
      final before = mill.received.length;
      final refused = [
        Outcome(controller.probeZ(startZ: 5)),
        Outcome(controller.probeZ(startZ: -5, distance: -100)),
        Outcome(controller.probeZ(startZ: -5, distance: 10)),
        Outcome(controller.probeZ(startZ: -5, distance: -10, speed: 5000)),
        Outcome(controller.probeZ(startZ: double.nan)),
      ];
      bench.pause(1);
      expect(refused.every((r) => r.failed), isTrue);
      expect(mill.received, hasLength(before));
    });
    scenario('gives up when no result comes', (bench) {
      final (mill, controller) = bench.connectedMill();
      final result = Outcome(controller.probeZ(startZ: -5, distance: -40));
      bench.pause(0.1);
      mill.silent = true;
      mill.onLine = null;
      bench.timeUntilDone(result, 60);
      expect(result.failed, isTrue);
      bench.pause(0.1);
      expect(mill.realtime, contains('!'));
    });
  });

  group('jogging', () {
    scenario('goes no further than the travel, and jogs may follow each other', (bench) {
      final (mill, controller) = bench.connectedMill();
      controller.jog(MillAxis.x, 10);
      controller.jog(MillAxis.x, 500);
      expect(() => controller.spindleOn(9000), throwsA(isA<CoreError>()));
      bench.pause(3);
      expect(mill.received, containsAll(['{"jogx":10}', '{"jogx":145.6}']));
      expect(controller.status.mpos.x, 145.6);
      controller.spindleOn(9000);
    });
    scenario('to where the mill already is does nothing', (bench) {
      final (mill, controller) = bench.connectedMill();
      controller.jogBy(MillAxis.x, 50);
      bench.pause(1);
      expect(mill.received, isNot(contains(startsWith('{"jog'))));
      controller.spindleOn(9000);
    });
    scenario('refuses numbers that are not finite', (bench) {
      final (_, controller) = bench.connectedMill();
      expect(() => controller.jog(MillAxis.x, double.nan), throwsA(isA<CoreError>()));
      expect(() => controller.setWorkOrigin(2, x: double.infinity), throwsA(isA<CoreError>()));
    });
    for (final v1 in [false, true]) {
      scenario('can be stopped on a ${v1 ? 'V1' : 'V2'}, and G-code runs afterwards', (bench) {
        final (mill, controller) = bench.connectedMill(v1: v1);
        mill
          ..moveSeconds = 20
          ..holdsAfterFlush = true;
        controller.jog(MillAxis.x, 0);
        bench.pause(0.5);
        expect(mill.stat, 10);
        controller.stopJogNow();
        bench.pause(2);
        expect(mill.stat, 3);
        expect(controller.flags.homed, isTrue);
        controller.spindleOn(9000);
        bench.pause(0.5);
        expect(mill.spindle, 1);
        expect(mill.ignored, isEmpty);
      });
    }
  });

  group('the spindle', () {
    scenario('stops by itself without losing the position', (bench) {
      final (mill, controller) = bench.connectedMill();
      controller.spindleOn(9000);
      bench.pause(0.3);
      expect(mill.spindle, 1);
      controller.spindleOff();
      bench.pause(0.3);
      expect(mill.spindle, 0);
      expect(controller.flags.homed, isTrue);
      expect(() => controller.spindleOn(20000), throwsA(isA<CoreError>()));
    });
    scenario('takes the job with it when it is stopped', (bench) {
      final (mill, controller) = bench.connectedMill();
      mill.moveSeconds = 20;
      final job = Outcome(
        controller.runProgram([
          'M3 S9000',
          for (var i = 0; i < 2000; i++) 'G1 X${i % 100} Y1 F300',
        ]),
      );
      bench.pause(1);
      expect((mill.spindle, mill.stat), (1, 5));
      controller.spindleOff();
      bench.pause(3);
      expect(job.failed, isTrue);
      expect(mill.spindle, 0);
      final moves = mill.executed.length;
      bench.pause(5);
      expect(mill.executed, hasLength(moves));
    });
  });

  group('stopping:', () {
    scenario('nothing of the job is cut after a halt', (bench) {
      final (mill, controller) = bench.connectedMill();
      mill.holdsAfterFlush = true;
      final job = Outcome(controller.runProgram([for (var i = 1; i < 200; i++) 'G1 X$i Y1 F300']));
      bench.pause(2.5);
      controller.cancel(reason: CoreError.operatorStop);
      bench.pause(0.01);
      final cut = mill.executed.where((l) => l.startsWith('G1 ')).length;
      final height = mill.position['x'];
      bench.pause(10);
      expect(job.failed, isTrue);
      expect(mill.executed.where((l) => l.startsWith('G1 ')), hasLength(cut));
      expect(mill.position['x'], height);
      expect(mill.realtime, contains('~'));
      expect(mill.executed.last, 'G53 G0 Z0');
    });

    scenario('a hold is only left when the mill says that its planner is empty', (bench) {
      for (final (free, released) in [(28, true), (20, false)]) {
        final (mill, controller) = bench.connectedMill();
        mill
          ..moveSeconds = 20
          ..holdsAfterFlush = true;
        Outcome(controller.runProgram(['M3 S9000', 'G1 X20 Y20 F300']));
        bench.pause(0.5);
        mill.reportedPlannerSlots = free;
        controller.cancel(retractZ: false, reason: CoreError.safetyStop);
        bench.pause(6);
        expect(mill.realtime.contains('~'), released, reason: '$free free slots');
        expect(mill.spindle, 0);
      }
    });

    scenario('disconnecting stops axes and spindle in the right order', (bench) {
      final mill = FakeMill()..holdsAfterFlush = true;
      final port = FakeMillPort(mill), controller = MachineController(mill.machine, port);
      bench.connect(controller);
      bench.home(controller);
      mill.moveSeconds = 20;
      final job = Outcome(controller.runProgram(['M3 S9000', 'G1 X20 Y20 F300']));
      bench.pause(0.5);
      port.written.clear();
      final first = Outcome(controller.disconnect()), second = Outcome(controller.disconnect());
      expect(() => controller.jog(MillAxis.x, 1), throwsA(CoreError.machineNotConnected));
      bench.timeUntilDone(first, 8);
      expect(second.done, isTrue);
      expect(job.failed, isTrue);
      expect(controller.isConnected, isFalse);
      final order = [
        for (final s in ['!\n', '%\n', '~\n', 'M30\n', 'M5\n']) port.written.indexOf(s),
      ];
      expect(order, everyElement(isNonNegative));
      expect(order, [...order]..sort());
      expect(port.written.where((l) => l == '!\n'), hasLength(1));
      expect(mill.spindle, 0);
      expect(mill.ignored, isEmpty);
    });

    scenario('the emergency halt is done in time for the computer to sleep', (bench) {
      final (mill, controller) = bench.connectedMill();
      mill
        ..moveSeconds = 20
        ..holdsAfterFlush = true;
      final job = Outcome(controller.runProgram(['M3 S9000', 'G1 X20 Y20 F300']));
      bench.pause(0.5);
      expect(bench.timeUntilDone(Outcome(controller.emergencyHalt()), 2), lessThan(1.8));
      expect(job.error, CoreError.safetyStop);
      expect(mill.spindle, 0);
      expect(mill.stat, isNot(5));
      expect(controller.flags.homed, isFalse);
    });

    scenario('a new job is not stopped by the rest of an earlier halt', (bench) {
      final (mill, controller) = bench.connectedMill();
      controller.cancel(retractZ: false, reason: CoreError.operatorStop);
      bench.pause(0.02);
      final job = Outcome(controller.runProgram(['G1 X20 Y20 F300']));
      bench.timeUntilDone(job, 6);
      expect(job.succeeded, isTrue);
      expect(mill.executed, contains('G1 X20 Y20 F300'));
    });

    scenario('without a mill nothing goes wrong', (bench) {
      final controller = bench.controllerFor(FakeMill());
      controller
        ..cancel(reason: CoreError.operatorStop)
        ..cancel(retractZ: false)
        ..stopJogNow()
        ..pause()
        ..resume();
      expect(Outcome(controller.settleForHalt(const Duration(seconds: 1)))..succeeded, isNotNull);
      bench.timeUntilDone(Outcome(controller.disconnect()), 1);
    });
  });
}
