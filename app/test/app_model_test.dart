import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:othermill/app_model.dart';
import 'package:othermill_core/othermill_core.dart';
import 'package:othermill_core/testing.dart';

/// Lets simulated time pass.
extension on WidgetTester {
  Future<void> wait(double seconds) async {
    for (var t = 0.0; t < seconds; t += 0.05) {
      await pump(const Duration(milliseconds: 50));
    }
  }
}

(FakeMill, AppModel) newModel({bool v1 = false}) {
  final mill = FakeMill(v1: v1);
  final model = AppModel(findMachines: () => [mill.machine], portFor: (_) => FakeMillPort(mill));
  addTearDown(model.dispose);
  return (mill, model);
}

Future<(FakeMill, AppModel)> homedMill(WidgetTester tester) async {
  final (mill, model) = newModel();
  model.connect().ignore();
  await tester.wait(2);
  model.home().ignore();
  await tester.wait(2);
  expect(model.motionLockReason, isNull);
  expect(model.motionAllowed, isTrue);
  return (mill, model);
}

Future<void> load(WidgetTester tester, AppModel model, String gcode) =>
    tester.runAsync(() => model.loadGCode(gcode, 'kwong-pastry.nc'));

String log(AppModel model) => model.logLines.map((l) => l.text).join('\n');

Future<void> leave(WidgetTester tester, AppModel model) async {
  model.disconnect().ignore();
  await tester.wait(8);
  expect(model.connected, isFalse);
}

void main() {
  testWidgets('a mill has to be connected and homed first', (tester) async {
    final (mill, model) = newModel();
    expect(model.selectedMachine, mill.machine);
    expect(model.motionLockReason, contains('Connect'));
    model.connect().ignore();
    await tester.wait(2);
    expect(model.connected, isTrue);
    expect(model.motionLockReason, contains('not homed'));
    expect(model.motionAllowed, isFalse);
    model.pressJog(MillAxis.x, -1);
    model.home().ignore();
    await tester.pump(const Duration(milliseconds: 300));
    expect(model.homingAllowed, isFalse);
    await tester.wait(2);
    expect(model.motionAllowed, isTrue);
    expect(mill.received.where((l) => l.startsWith('{"jog')), isEmpty);
    await leave(tester, model);
    expect(model.flags.homed, isFalse);
  });

  testWidgets('a program is checked, run and reported', (tester) async {
    final (mill, model) = await homedMill(tester);
    await load(tester, model, 'G21 G90\nG0 X10 Y10 Z-1\nG1 X20 F300');
    expect(model.programIssues, isEmpty);
    model.startJob().ignore();
    await tester.wait(0.5);
    expect(model.streaming, isTrue);
    expect(model.active, isTrue);
    expect(model.motionAllowed, isFalse);
    await load(tester, model, 'G0 X1');
    expect(model.program!.segments, hasLength(2), reason: 'not replaced during a job');
    await tester.wait(4);
    expect(model.streaming, isFalse);
    expect(log(model), contains('job complete'));
    expect(mill.executed, contains('G1 X20 F300'));
    await leave(tester, model);
  });

  testWidgets('a program that is not safe can not be started', (tester) async {
    final (mill, model) = await homedMill(tester);
    for (final (gcode, reason) in [
      ('G0 X500 Y0 Z0', 'leaves the travel'),
      ('G0 X1 Y1 Z0\nM3 S20000', 'above the 16500 rpm'),
      ('G0 X1 Y1 Z0\nG92 X0', 'Line 2'),
      ('(ling)', 'nothing to run'),
    ]) {
      await load(tester, model, gcode);
      expect(model.programIssues.join(), contains(reason));
      expect(model.canStart, isFalse);
      model.startJob().ignore();
    }
    await tester.wait(1);
    expect(mill.executed, isNot(contains(startsWith('G0 X'))));
    await leave(tester, model);
  });

  testWidgets('the work origin moves the program', (tester) async {
    final (mill, model) = await homedMill(tester);
    await load(tester, model, 'G0 X-5 Y-5 Z0');
    expect(model.canStart, isFalse);
    model.zero({MillAxis.x, MillAxis.y});
    await tester.wait(1);
    expect(mill.executed, contains('G10 L2 P1 X145.6 Y119.1'));
    expect(model.status.workOrigin, const Vec3(145.6, 119.1, 0));
    expect(model.canStart, isTrue);
    await leave(tester, model);
  });

  testWidgets('a continuous jog ends when it is let go, and only then', (tester) async {
    final (mill, model) = await homedMill(tester);
    mill.moveSeconds = 20;
    model.stopJog();
    await tester.wait(0.3);
    expect(mill.realtime, isEmpty);
    model.setContinuousJogMode(true);
    model.pressJog(MillAxis.x, -1);
    await tester.wait(0.5);
    expect(mill.received, contains('{"jogx":0}'));
    expect(model.jogButtonsEnabled, isTrue);
    model.stopJog();
    await tester.wait(1.5);
    expect(mill.stat, isNot(10));
    expect(model.motionAllowed, isTrue);
    await leave(tester, model);
  });

  testWidgets('opening the cover stops a job and requires homing', (tester) async {
    final (mill, model) = await homedMill(tester);
    mill.moveSeconds = 20;
    await load(tester, model, 'M3 S9000\nG0 X1 Y1 Z0');
    model.startJob().ignore();
    await tester.wait(0.5);
    expect(model.spindleRunning, isTrue);
    mill.change(() => mill.safe = 1);
    await tester.wait(4);
    expect(model.streaming, isFalse);
    expect(model.spindleRunning, isFalse);
    expect(model.motionLockReason, contains('cover'));
    mill.change(() => mill.safe = 0);
    await tester.wait(0.5);
    expect(model.motionLockReason, contains('not homed'));
    await leave(tester, model);
  });

  testWidgets('emergency stop, cancel and sleep all stop the mill', (tester) async {
    for (final (stop, staysHomed) in <(void Function(AppModel), bool)>[
      ((m) => m.emergencyStop(), false),
      ((m) => m.cancelJob(), true),
      ((m) => m.haltBeforeSleep().ignore(), false),
    ]) {
      final (mill, model) = await homedMill(tester);
      mill.moveSeconds = 20;
      await load(tester, model, 'M3 S9000\nG0 X1 Y1 Z0');
      model.startJob().ignore();
      await tester.wait(0.5);
      stop(model);
      await tester.wait(1.8);
      expect(mill.spindle, 0);
      if (!staysHomed) expect(mill.stat, isNot(5)); // a cancel retracts
      await tester.wait(3);
      expect(model.streaming, isFalse);
      expect(model.flags.homed, staysHomed);
      await leave(tester, model);
    }
  });

  testWidgets('a probed height is forgotten when the mill is not homed any more', (tester) async {
    final (mill, model) = await homedMill(tester);
    model.probe().ignore();
    await tester.wait(5);
    expect(model.lastProbeZ, -20);
    model.zeroZAtProbe();
    await tester.wait(0.5);
    expect(mill.executed, contains('G10 L2 P1 Z-20'));
    mill.change(() => mill.safe = 1);
    await tester.wait(3);
    expect(model.lastProbeZ, isNull);
    await leave(tester, model);
  });

  testWidgets('a V1 only moves once the missing monitoring is accepted', (tester) async {
    final (mill, model) = newModel(v1: true);
    model.connect().ignore();
    await tester.wait(3);
    expect(model.canAcceptMissingTelemetry, isTrue);
    model.home().ignore();
    await tester.wait(1);
    expect(mill.executed, isNot(contains(startsWith('G28.2'))));
    model.acceptMissingTelemetry();
    model.home().ignore();
    await tester.wait(2);
    expect(model.motionAllowed, isTrue);
    expect(model.maxRpm, 12000);
    model.toggleSpindle();
    await tester.wait(0.5);
    expect((mill.spindle, model.spindleRunning), (1, true));
    model.toggleSpindle();
    await tester.wait(0.5);
    expect((mill.spindle, model.spindleRunning), (0, false));
    await leave(tester, model);
    model.connect().ignore();
    await tester.wait(3);
    expect(model.canAcceptMissingTelemetry, isTrue, reason: 'asked again for each connection');
    await leave(tester, model);
  });

  testWidgets('files are read from disk', (tester) async {
    final (_, model) = newModel();
    await tester.runAsync(() async {
      final directory = Directory.systemTemp.createTempSync('othermill');
      final file = File('${directory.path}/กรณ์นภัส.nc')..writeAsStringSync('(หลิงหลิง)\nG0 X1 Y1');
      await model.loadFile(file.path);
      expect(model.programName, 'กรณ์นภัส.nc');
      expect(model.program!.rejected, isEmpty);
      await model.loadFile('${directory.path}/chago.nc');
      expect(log(model), contains('refused: chago.nc'));
      directory.deleteSync(recursive: true);
    });
  });
}
