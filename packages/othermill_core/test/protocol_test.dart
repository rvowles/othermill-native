import 'package:othermill_core/othermill_core.dart';
import 'package:othermill_core/src/protocol/mustache.dart';
import 'package:othermill_core/src/protocol/number_format.dart';
import 'package:othermill_core/src/resources/resources.g.dart';
import 'package:othermill_core/src/serial/line_buffer.dart';
import 'package:test/test.dart';

import '../tool/embed_resources.dart' as embed;
import 'dart:io';

void main() {
  test('the compiled-in resources are up to date', () {
    expect(
      File('lib/src/resources/resources.g.dart').readAsStringSync().replaceAll('\r\n', '\n'),
      embed.generate(),
      reason: 'run: dart run tool/embed_resources.dart',
    );
  });

  test('numbers are formatted for the mill', () {
    expect(formatNumber(-0.0001), '0');
    expect(formatNumber(100), '100');
    expect(formatNumber(12.5), '12.5');
    expect(formatNumber(1.23456, decimals: 4), '1.2346');
    for (final bad in [double.nan, double.infinity, 1e21]) {
      expect(() => formatNumber(bad), throwsArgumentError);
    }
  });

  group('templates:', () {
    test('sections and values', () {
      const template = '{{#a}}\nling {{x}}\n{{#b}}\norther\n{{/b}}\n{{/a}}\n{{^a}}\norm\n{{/a}}';
      expect(renderMustache(template, {'a': true, 'x': '{{y}}', 'y': 1}).trim(), 'ling {{y}}');
      expect(renderMustache(template, {'a': false}).trim(), 'orm');
    });
    test('MachineInit', () {
      final arm = NcTemplates.machineInit(g2: true), avr = NcTemplates.machineInit(g2: false);
      expect(arm, containsAll(['{"sys":{"ja":1000000}}', '{"ss":null}', '{"fxa":null}']));
      expect(arm, contains(allOf(contains('estp'), contains('spc'))));
      expect(arm.where((l) => l.contains('{{')), isEmpty);
      expect(avr.where((l) => l.contains('"ja"') || l.contains('fxa')), isEmpty);
      expect(avr, contains('{"sr":null}'));
    });
    test('jog, probe, origin and tool offset', () {
      expect(NcTemplates.jog('x', 12.5), ['{"jogx":12.5}']);
      expect(NcTemplates.jog('z', -0.0001), ['{"jogz":0}']);
      expect(NcTemplates.probeCycleStart('z', -100, 100), ['G91', 'G38.2 z-100 F100']);
      expect(NcTemplates.setWorkOrigin(4, x: 1.5, y: 2, z: 3.25), ['G10 L2 P4 X1.5 Y2 Z3.25']);
      expect(NcTemplates.setWorkOrigin(1, z: -5), ['G10 L2 P1 Z-5']);
      expect(NcTemplates.setWorkOrigin(2, x: 10), ['G10 L2 P2 X10']);
      expect(NcTemplates.setWorkOrigin(1), isEmpty);
      expect(NcTemplates.refreshStatus, ['{"rx":""}', '{"sr":""}', '{"qr":""}', '{"hom":""}']);
      expect(NcTemplates.setCachedToolOffset(5.75), ['{"g55":{"c":5.75 } }']);
    });
    test('every template is there', () => expect(ncTemplateSources, hasLength(12)));
  });

  group('flow control for ARM:', () {
    late FlowController flow;
    setUp(() => flow = FlowController(MachineArch.arm));

    test('planner credits come from queue reports only', () {
      expect(flow.canSend('G1 X1 Y1', LineType.motion), Admission.send);
      for (var i = 0; i < 21; i++) {
        flow.didSend('G1 X1\n', LineType.motion);
        flow.processFooter(6);
      }
      expect(flow.lineCredits, 7);
      expect(flow.canSend('G1 X2 Y2', LineType.motion), Admission.wait);
      expect(flow.canSend('M3 S10000', LineType.gcode), Admission.send);
      flow.processQueueReport(8);
      expect(flow.canSend('G1 X2 Y2', LineType.motion), Admission.send);
      flow.processQueueReport(3);
      expect(flow.lineCredits, 3);
    });
    test('unread bytes are limited', () {
      flow.didSend('${'x' * 245}\n', LineType.gcode);
      expect(flow.canSend('G1 X1', LineType.gcode), Admission.wait);
      flow.processFooter(246);
      expect(flow.canSend('G1 X1', LineType.gcode), Admission.send);
    });
    test('raw lines count, realtime characters do not', () {
      flow.didSend('M5\n', LineType.raw);
      expect(flow.pendingBytes, 3);
      flow.didSend('!\n', LineType.raw);
      flow.didSend('%\n', LineType.raw);
      expect(flow.pendingBytes, 3);
    });
    test('a request holds up everything until it is answered, but not a feedhold', () {
      expect(flow.canSend('{"sr":""}', LineType.request), Admission.send);
      flow.didSend('{"sr":""}\n', LineType.request);
      expect(flow.canSend('G1 X1 Y1', LineType.motion), Admission.wait);
      expect(flow.canSend('!\n', LineType.raw), Admission.send);
      flow.processFooter(10);
      expect(flow.canSend('G1 X1 Y1', LineType.motion), Admission.send);
    });
    test('a flush in the queue blocks what follows', () {
      flow.didSend('%\n', LineType.gcode);
      expect(flow.canSend('G1 X1', LineType.gcode), Admission.wait);
      flow.finishFlush();
      expect(flow.canSend('G1 X1', LineType.gcode), Admission.send);
    });
  });

  test('flow control for AVR counts characters', () {
    final flow = FlowController(MachineArch.avr);
    Admission send(int length) => flow.canSend('a' * length, LineType.gcode);
    expect(send(100), Admission.wait);
    flow.processRxReport(254);
    expect(send(100), Admission.send);
    flow.didSend('${'a' * 100}\n', LineType.gcode);
    expect(flow.charWindow, 153);
    expect(send(203), Admission.wait);
    expect(send(100), Admission.send); // leaves exactly the reserve
    expect(send(101), Admission.wait);
    flow.processFooter(101);
    expect(flow.charWindow, 254);
  });

  test('a line that never fits is refused, not kept waiting', () {
    for (final arch in MachineArch.values) {
      final flow = FlowController(arch)..processRxReport(255);
      expect(flow.canSend('X' * 249, LineType.motion), Admission.send);
      expect(flow.canSend('X' * 250, LineType.motion), Admission.tooLong);
    }
  });

  test('lines are classified', () {
    const expected = {
      'G1 X10 Y10 F100': LineType.motion,
      'G0 Z5': LineType.motion,
      'G53 G0 Z0': LineType.motion,
      'X10 Y20': LineType.motion,
      'M3 S10000': LineType.gcode,
      'G10 L2 P1 X5': LineType.gcode,
      'G28.2 Z0X0Y0': LineType.gcode,
      'G38.2 Z-10 F100': LineType.gcode,
      '(NOT G20 - METRIC)': LineType.comment,
      '': LineType.comment,
    };
    expected.forEach((line, type) => expect(MachineController.classify(line), type, reason: line));
  });

  test('received bytes are split into lines', () {
    var overflows = 0;
    final buffer = LineBuffer(onOverflow: () => overflows++);
    expect(buffer.add('{"r":{'.codeUnits), isEmpty);
    expect(buffer.add('}}\r\n\n{"qr":28}\nหลิง'.codeUnits.map((c) => c & 0xff).toList()), [
      '{"r":{}}',
      '{"qr":28}',
    ]);
    buffer.clear();
    expect(buffer.add([0xff, 0x41, 0x0a]).single, endsWith('A'));
    expect(buffer.add(List.filled(9000, 0x41)), isEmpty);
    expect(overflows, 1);
    expect(buffer.add('ok\n'.codeUnits), ['ok']);
  });

  group('status', () {
    test('flags decide whether it is safe to move', () {
      const f = MachineFlags(connected: true, homed: true);
      expect(f.safeToMove, isTrue);
      expect(f.copyWith(interlock: true).safeToMove, isFalse);
      expect(CombinedState.fromValue(10), CombinedState.jog);
      expect(CombinedState.fromValue(99), CombinedState.initializing);
      expect(CombinedState.hold.isMoving, isTrue);
    });
    test('reports are merged', () {
      var s = const StatusReport();
      expect(s.coordSystem, 1);
      s = s.merge({'mpox': 10, 'posx': 4, 'mpoz': -3, 'ofsz': -5, 'stat': 5});
      s = s.merge({'mpoy': 2, 'stat': 1e300, 'feed': 'orm'});
      expect(s.mpos, const Vec3(10, 2, -3));
      expect(s.stat, CombinedState.run);
      expect(s.workOrigin, const Vec3(6, 0, -5));
      expect(s.pos.z, 2);
    });
    test('default travel is that of an Othermill', () {
      expect(const MachineLimits().min, const Vec3(-70, -57, -35));
      expect(const MachineLimits().max, const Vec3(70, 57, 0));
    });
  });

  test('the tool library never offers the probe for milling', () {
    final library = ToolLibrary();
    expect(library.tools.where((t) => t.group == 'Probe'), isNotEmpty);
    expect(library.tools.where((t) => t.group == 'Probe' && t.isMillable), isEmpty);
    expect(library.tools.where((t) => t.isMillable && (t.cuttingDiameter ?? 0) <= 0), isEmpty);
    expect(library.laminates, isNotEmpty);
  });
}
