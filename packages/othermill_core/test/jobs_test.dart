import 'package:othermill_core/othermill_core.dart';
import 'package:othermill_core/testing.dart';
import 'package:test/test.dart';

import 'bench.dart';

const move = 'G1 X20 Y20 F300';

void main() {
  group('a job completes', () {
    for (final (name, lines) in [
      ('after its move', [move]),
      // M3 causes a report before the mill reads the move
      ('after its move when the spindle starts first', ['M3 S9000', move]),
    ]) {
      scenario(name, (bench) {
        final (mill, controller) = bench.connectedMill();
        mill.moveSeconds = 1.5;
        for (var run = 1; run <= 2; run++) {
          final job = Outcome(controller.runProgram(lines));
          expect(bench.timeUntilDone(job, 8), greaterThan(1.4));
          expect(job.succeeded, isTrue);
          expect(mill.executed.where((l) => l == move), hasLength(run));
        }
      });
    }

    scenario('promptly without any motion', (bench) {
      final (_, controller) = bench.connectedMill();
      expect(bench.timeUntilDone(Outcome(controller.runProgram(['G21'])), 3), lessThan(1));
    });

    scenario('only once its own marker is answered', (bench) {
      final (mill, controller) = bench.connectedMill();
      mill
        ..moveSeconds = 1.5
        ..answersMessages = false;
      final job = Outcome(controller.runProgram([move]));
      bench.pause(1);
      expect(mill.messages, isEmpty, reason: 'still moving');
      expect(bench.eventually(3, () => mill.messages.isNotEmpty), isTrue);
      bench.pause(1);
      expect(job.done, isFalse);
      mill.send('{"r":{"msg":"@mark:tofu"},"f":[1,0,0]}');
      bench.pause(0.5);
      expect(job.done, isFalse);
      final mark = mill.messages.single;
      mill.send(
        '{"r":{"msg":"${mark.substring(4, mark.length - 1)}"},"f":[1,0,${mark.length + 1}]}',
      );
      bench.pause(0.1);
      expect(job.succeeded, isTrue);
    });

    scenario("on a mill that doesn't repeat messages", (bench) {
      final (mill, controller) = bench.connectedMill();
      mill.echoesMessages = false;
      final job = Outcome(controller.runProgram([move]));
      bench.timeUntilDone(job, 5);
      expect(job.succeeded, isTrue);
    });

    scenario('with thousands of lines, all in order', (bench) {
      final (mill, controller) = bench.connectedMill();
      mill.moveSeconds = 0.001;
      final lines = [for (var i = 0; i < 3000; i++) 'G1 X${i % 100} Y${i % 7} F300'];
      var last = (0, 0);
      controller.onStreamProgress = (sent, total) => last = (sent, total);
      final job = Outcome(controller.runProgram(lines));
      bench.timeUntilDone(job, 300);
      expect(job.succeeded, isTrue);
      expect(mill.executed.where((l) => l.startsWith('G1')), lines);
      expect(last.$1, last.$2);
    });
  });

  group('a job fails', () {
    scenario('when the mill goes quiet', (bench) {
      final (mill, controller) = bench.connectedMill();
      controller.reportSilenceLimit = const Duration(seconds: 2);
      mill.answersMessages = false;
      final job = Outcome(controller.runProgram([move]));
      bench.timeUntilDone(job, 6);
      expect(job.failed, isTrue);
    });

    scenario('when it is cancelled, and Z retracts', (bench) {
      final (mill, controller) = bench.connectedMill();
      mill.moveSeconds = 20;
      final job = Outcome(controller.runProgram([move]));
      bench.pause(0.5);
      controller.cancel(reason: CoreError.operatorStop);
      bench.pause(0.1);
      expect(job.error, CoreError.operatorStop);
      expect(mill.stat, isNot(5));
      mill.moveSeconds = 0.5;
      expect(bench.eventually(5, () => mill.executed.contains('G53 G0 Z0')), isTrue);
      expect(mill.ignored, isEmpty);
      expect(controller.flags.homed, isTrue);
      bench.pause(1);
      final next = Outcome(controller.runProgram([move]));
      bench.timeUntilDone(next, 6);
      expect(next.succeeded, isTrue);
      expect(mill.ignored, isEmpty);
    });

    scenario('when the cover opens, without a retract', (bench) {
      final (mill, controller) = bench.connectedMill();
      mill.moveSeconds = 20;
      final job = Outcome(controller.runProgram(['M3 S9000', move]));
      bench.pause(0.5);
      mill.change(() => mill.safe = 1);
      bench.pause(4);
      expect(job.error, CoreError.safetyStop);
      expect(mill.spindle, 0);
      expect(mill.executed, isNot(contains('G53 G0 Z0')));
    });

    scenario('when a line can not be written', (bench) {
      final mill = FakeMill(), port = FakeMillPort(mill);
      final controller = MachineController(mill.machine, port);
      bench.connect(controller);
      bench.home(controller);
      port.failsWrites = true;
      final job = Outcome(controller.runProgram([move]));
      bench.pause(0.1);
      expect(job.failed, isTrue);
      final before = port.written.length;
      bench.pause(60);
      expect(
        port.written.length - before,
        lessThan(60),
        reason: 'a dead link must not cause endless halts',
      );
    });

    scenario('when the cable is pulled out', (bench) {
      final mill = FakeMill(), port = FakeMillPort(mill);
      final controller = MachineController(mill.machine, port);
      bench.connect(controller);
      bench.home(controller);
      final job = Outcome(controller.runProgram([move]));
      bench.pause(0.1);
      port.unplug();
      bench.pause(0.1);
      expect(job.error, CoreError.machineNotConnected);
      expect(controller.flags.connected, isFalse);
    });

    scenario('when a limit switch is hit', (bench) {
      final (mill, controller) = bench.connectedMill();
      final job = Outcome(controller.runProgram([move]));
      bench.pause(0.5);
      mill.hitLimitSwitch();
      bench.pause(0.1);
      expect(job.failed, isTrue);
      expect(controller.flags.alarmed, isTrue);
      expect(controller.flags.homed, isFalse);
    });
  });

  group('a job is refused', () {
    scenario('unless the mill is homed, idle and without another job', (bench) {
      final (_, controller) = bench.connectedMill(homed: false);
      final unhomed = Outcome(controller.runProgram([move]));
      bench.pause(0);
      expect(unhomed.error, CoreError.notHomed);
      bench.home(controller);
      Outcome(controller.runProgram([move]));
      final second = Outcome(controller.runProgram([move]));
      bench.pause(0);
      expect(second.failed, isTrue);
      expect(() => controller.jog(MillAxis.x, 1), throwsA(isA<CoreError>()));
      expect(() => controller.spindleOn(9000), throwsA(isA<CoreError>()));
    });

    scenario('with a line that is too long', (bench) {
      final (mill, controller) = bench.connectedMill();
      final job = Outcome(controller.runProgram(['G1 X${'1' * 260}']));
      bench.pause(1);
      expect(job.failed, isTrue);
      expect(mill.executed, isNot(contains(startsWith('G1'))));
    });
  });

  group('exceptions from the mill', () {
    const exception = '{"er":{"fb":100.19,"st":21,"msg":"Generic error"}}';
    scenario('followed by silence are an alarm', (bench) {
      final (mill, controller) = bench.connectedMill();
      mill
        ..shutdown = true
        ..send(exception);
      bench.pause(2);
      expect(controller.flags.alarmed, isTrue);
    });
    scenario('from a mill that goes on are not', (bench) {
      final (mill, controller) = bench.connectedMill();
      mill.send(exception);
      bench.pause(2.5);
      expect(controller.flags.alarmed, isFalse);
      expect(controller.flags.homed, isTrue);
    });
  });

  scenario('odd input from the mill is survived', (bench) {
    final (mill, controller) = bench.connectedMill();
    for (final line in [
      'char-siu',
      '[]',
      '{"r":5,"f":7}',
      '{"r":{},"f":["a",null,1e300]}',
      '{"sr":{"stat":-1e300,"mpox":"x"}}', //
      '{"qr":-4}',
      '{"r":{"x":{"tn":5,"tm":-5}},"f":[1,0,0]}',
      '{"r":{"jida":1,"jidb":1,"jidc":1,"jidd":1e300}}',
    ]) {
      mill.send(line);
    }
    bench.pause(0.1);
    expect(controller.limits.max.x, 145.6);
    expect(controller.flags.homed, isTrue);
  });
}
