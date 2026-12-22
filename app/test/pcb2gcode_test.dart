@TestOn('!windows')
library;

import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:othermill/pcb2gcode.dart';
import 'package:path/path.dart' as p;

void main() {
  late Directory directory;
  setUp(() => directory = Directory.systemTemp.createTempSync('othermill'));
  tearDown(() => directory.deleteSync(recursive: true));

  String file(String name) => (File(p.join(directory.path, name))..writeAsStringSync('G04*')).path;

  /// A stand-in for pcb2gcode, which finds its output directory in `$out`.
  Pcb2gcode fake(String script, {Duration timeout = const Duration(seconds: 20)}) {
    final path = p.join(directory.path, 'pcb2gcode');
    File(path).writeAsStringSync('#!/bin/sh\nout="\$3"\n$script\n');
    Process.runSync('chmod', ['+x', path]);
    return Pcb2gcode(path, directories: [directory.path], timeout: timeout);
  }

  Future<PcbResult> run(Pcb2gcode program, PcbInputs inputs, {String? output}) => program.run(
    inputs,
    output ?? p.join(directory.path, 'out'),
    millDiameter: 0.8,
    feed: 350,
    speed: 12000,
    drillDepth: 1.6,
  );

  Matcher failsWith(String text) =>
      throwsA(isA<PcbException>().having((e) => e.message, 'message', contains(text)));

  test('generated files are prepared, and those that need several bits are named', () async {
    final program = fake(r'''
echo "$@" > "$out/arguments.txt"
printf 'T1\nM6\nM0\nG0 X1 Y1\nG1 X2\nM2\n' > "$out/front.ngc"
printf 'M0\nG0 X1 Y1\nG1 X2\nM0\nG1 X3\n' > "$out/drill.ngc"''');
    final result = await run(program, PcbInputs(front: file('front.gbr'), drill: file('tofu.drl')));
    expect(result.files.map(p.basename), ['drill.ngc', 'front.ngc']);
    expect(p.basename(result.primary!), 'front.ngc');
    expect(File(result.primary!).readAsStringSync(), 'G0 X1 Y1\nG1 X2\nM2\n');
    expect(result.unusable.keys, ['drill.ngc']);
    final arguments = File(p.join(result.directory, 'arguments.txt')).readAsStringSync();
    expect(arguments, startsWith('--noconfigfile --output-dir ${result.directory}'));
    expect(arguments, contains('--mill-diameters 0.8000'));
    expect(arguments, contains('--zdrill -1.80'));
    expect(arguments, isNot(contains('--back')));
  });

  test('failures are reported', () async {
    final front = PcbInputs(front: file('front.gbr'));
    await expectLater(run(fake('echo char-siu >&2; exit 3'), front), failsWith('char-siu'));
    await expectLater(run(fake('exit 0'), front), failsWith('no G-code'));
    await expectLater(
      run(fake('exec sleep 30', timeout: const Duration(milliseconds: 300)), front),
      failsWith('too long'),
    );
    await expectLater(run(fake('exec yes'), front), failsWith('far too much'));
  });

  test('odd input is refused before anything is started', () async {
    final front = PcbInputs(front: file('front.gbr'));
    await expectLater(run(Pcb2gcode('/bin/sh'), front), failsWith('no pcb2gcode'));
    await expectLater(run(Pcb2gcode('pcb2gcode'), front), failsWith('no pcb2gcode'));
    await expectLater(run(fake(''), const PcbInputs()), failsWith('at least one'));
    await expectLater(run(fake(''), const PcbInputs(front: '--config=x')), failsWith('front file'));
    await expectLater(run(fake(''), front, output: '/'), failsWith('directory below'));
  });
}
