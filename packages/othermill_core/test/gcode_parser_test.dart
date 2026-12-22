import 'package:othermill_core/othermill_core.dart';
import 'package:test/test.dart';

ParsedProgram parse(String text) => GCodeParser.parse(text);

Matcher rejects(String reason) => isA<ParsedProgram>().having(
  (p) => p.rejected.map((r) => r.reason),
  'reasons',
  contains(contains(reason)),
);

final accepted = isA<ParsedProgram>().having(
  (p) => p.rejected.map((r) => r.reason),
  'rejected',
  isEmpty,
);

void main() {
  test('comments and % are not sent', () {
    final p = parse(
      '%\n(Fwend, a comment that would fill the receive buffer)\n'
      'G1 X10 Y10 F100 ; ling\r\n%\n',
    );
    expect(p.streamableLines, ['G1 X10 Y10 F100']);
    expect(p.segments.single.rapid, isFalse);
  });

  group('only what is known to be safe passes:', () {
    test('settings and machine coordinates', () {
      final p = parse(
        'G1 X10 Y10\n{"x":{"tm":9999,"vm":50000}}\n{"estpc":""}\nM3 S99999\nG53 G0 Z-55',
      );
      expect(p.rejected, hasLength(3));
      expect(p.rejected.last.index, 4);
      expect(p.streamableLines, hasLength(2));
      expect(p, rejects('G53'));
      expect(p.maxRequestedRpm, 99999);
    });

    for (final line in [
      'G57 X1', 'G10 L2 P2 X5', 'G28.3 X0 Y0 Z0', 'G53 G0 Z-55', 'M0', 'G92 X0', 'M4 S5000', //
      'M3 S-5', 'G1.00001 X0 Y0 Z0 F300', 'G1 X1 !', 'G1 X1 ~', 'G1 X๑', 'M3 S1e5',
    ]) {
      test(line, () => expect(parse(line).streamableLines, isEmpty));
    }

    test('R arcs', () => expect(parse('G2 X10 Y10 R5'), rejects("unexpected word 'R'")));
    test('an open comment', () => expect(parse('G1 X1 (chago'), rejects('unterminated')));
    test('what pcb2gcode writes at the start of a file', () {
      final p = parse('G17 G21 G40 G49 G61 G80 G90\nG0 X0 Y0\nG1 Z-0.1 F100\nM5\nM30');
      expect(p, accepted);
      expect(p.streamableLines, hasLength(5));
    });
  });

  group('numbers', () {
    test('that are only valid in part are refused', () {
      final p = parse('G1 X10 Y10\nG53-0 X5\nX500-0\n');
      expect(p.rejected, hasLength(2));
      expect(p.streamableLines, ['G1 X10 Y10']);
      for (final word in ['X1.2.3 Y5', 'X1+2', 'X++5', 'X+', 'X.', 'X1E5']) {
        expect(GCodeParser.lex(word), anyOf(isNull, hasLength(2)), reason: word);
        expect(parse('G1 $word'), isNot(accepted), reason: word);
      }
    });
    test('with decimals and a plus sign are accepted', () {
      final p = parse('G1 X+12.345 Y-6.789 Z-0.050 F+350.5\nG1 X.5 Y5.');
      expect(p, accepted);
      expect(p.streamableLines, ['G1 X12.345 Y-6.789 Z-0.05 F350.5', 'G1 X0.5 Y5']);
      expect(p.segments, hasLength(2));
    });
    test('are never sent with an exponent', () {
      expect(parse('G1 X1${'0' * 30}'), isNot(accepted));
      expect(parse('G1 X0.00000001').streamableLines, ['G1 X0']);
      expect(parse('G1 X-0.00001').streamableLines, ['G1 X0']);
    });
  });

  test('lines that are too long are refused, also once rewritten', () {
    expect(parse('G1 X1${' ' * 260}Y1'), rejects('250-byte RX line limit'));
    final compact = 'G1${'X.1' * 60}';
    expect(compact.length, lessThan(250));
    expect(parse(compact), rejects('rewritten line'));
  });

  test('duplicate and conflicting words are refused', () {
    for (final line in [
      'G1 X10 X200',
      'G1 Y1 Y9 X2',
      'G21 G20 G0 X10',
      'G90 G91 G1 X5',
      'G0 G1 X5',
      'M3 M5',
    ]) {
      expect(parse(line), isNot(accepted), reason: line);
    }
  });

  group('G91', () {
    test('needs a known start position', () {
      expect(parse('G91\nX10 Y0'), rejects('G91 before'));
      expect(parse('G90\nG91\nX1'), rejects('G91 before'));
      expect(parse('G0 X0\nG91\nG0 Z-10'), rejects('never positioned'));
      final p = parse('G0 X0 Y0 Z0\nG91\nG0 Z-10');
      expect(p, accepted);
      expect(p.min.z, closeTo(-10, 1e-6));
    });
    test('has no effect on later lines when it was refused', () {
      final p = parse('G91\nG1 X10\nG1 X20');
      expect(p.rejected, hasLength(1));
      expect(p.streamableLines, isNot(contains('G91')));
      expect(p.max.x, closeTo(20, 1e-6));
      expect(parse('G0 X5\nG91\nG1 X5').max.x, closeTo(10, 1e-6));
    });
  });

  test('axis words need a motion mode', () {
    expect(parse('X500 Y500 Z-50').streamableLines, isEmpty);
    expect(parse('G0 X0 Y0\nG80\nX10'), rejects('no motion mode'));
    expect(parse('G0 X0 Y0\nG4 X10'), rejects('G4'));
  });

  group('the end of the program', () {
    test('ends it', () {
      expect(parse('G1 X0 Y0 Z0 F300\nX500 M30'), rejects('ambiguous'));
      final p = parse('G20\nM30\nG1 X1');
      expect(p.rejected, hasLength(1));
      expect(p, rejects('unreachable'));
      expect(p.streamableLines, contains('M30'));
    });
    test('keeps inches', () => expect(parse('G20\nG1 X2\nM30').max.x, closeTo(50.8, 1e-6)));
  });

  group('arcs', () {
    test('are drawn with their real size', () {
      final p = parse('G0 X0 Y0\nX10 Y0\nY10\nG3 X17.071 Y12.929 I0 J10');
      expect(p, accepted);
      expect(p.segments.length, greaterThan(10));
      expect(p.max.x, closeTo(17.071, 0.05));
      final quarter = parse('G0 X0 Y0\nG3 X10 Y10 I10 J0');
      expect(quarter, accepted);
      expect(quarter.max.x, closeTo(20, 1e-9)); // it goes the long way round
      expect(quarter.min.y, closeTo(-10, 1e-9));
    });
    test('without an end point are full circles', () {
      for (final arc in ['G2 I1000 J0', 'G3 X0 Y-0 I1000 J0']) {
        final p = parse('G0 X0 Y0\n$arc');
        expect(p, accepted, reason: arc);
        expect(p.max.x, closeTo(2000, 1e-6));
        expect(p.min.x, closeTo(0, 1e-6));
        expect(p.min.y, closeTo(-1000, 1e-6));
        expect(p.max.y, closeTo(1000, 1e-6));
      }
    });
    test('need a radius, a start and an end on the same circle', () {
      expect(parse('G1 X5 Y5\nG2 X10 Y10'), rejects('degenerate arc'));
      expect(parse('G0 X0 Y0\nG2 I0 J0').streamableLines, ['G0 X0 Y0']);
      expect(parse('G2 X10 Y0 I5 J0'), rejects('center offset origin unknown'));
      expect(parse('G0 X0 Y0\nG2 X10 Y0 I5 J0'), accepted);
      expect(parse('G0 X0 Y0\nG2 X10.04 Y0 I5 J0'), accepted);
      expect(parse('G0 X0 Y0\nG2 X150 Y0 I5 J0'), rejects('off-circle'));
    });
    test('are checked as they are sent', () {
      const start = 'G21 G90\nG0 X10 Y10\nG1 F300\n';
      // around (15, 10): G2 heads for +Y first, G3 for -Y
      final tiny = parse('${start}G2 X10 Y10.00004 I5 J0');
      expect(tiny, rejects('full circle'));
      expect(tiny.streamableLines, isNot(contains(startsWith('G2 '))));
      final nearlyClosed = parse('${start}G3 X10 Y10.00004 I5 J0');
      expect(nearlyClosed, accepted);
      expect(nearlyClosed.max.x, closeTo(20, 1e-6));
      expect(parse('${start}G2 X10 Y10 I5 J0').max.x, closeTo(20, 1e-6));
      final small = parse('${start}G2 X10 Y10.0002 I5 J0');
      expect(small, accepted);
      expect(small.max.x, lessThan(10.01));
    });
  });

  group('pcb2gcode output', () {
    String tool(int n) =>
        'G00 Z2.00000 (Retract to tool change height)\nT$n\nM5      (Spindle stop.)\n'
        'G04 P1.00000\n(MSG, Change tool bit)\nM6      (Tool change.)\nM0      (Temporary machine stop.)\n'
        'M3 ( Spindle on clockwise. )\nG04 P1.00000\nG00 X1.00000 Y1.00000 ( rapid move to begin. )\n'
        'G01 Z-0.05000\nG01 X5.00000 Y5.00000\n';
    const head =
        '( pcb2gcode )\nG94\nG21 ( Units == Millimeters. )\nG91.1     (Incremental arcs.)\n'
        'G90\nG00 S9000 ( RPM spindle speed. )\nG01 F300.00000 ( Feedrate. )\n';
    const tail = 'G00 Z2.000 ( retract )\nM5\nG04 P1.000000\nM9 ( Coolant off. )\nM2\n';

    test('for one tool can be prepared', () {
      expect(parse(head + tool(0) + tail), isNot(accepted));
      final p = parse(preparePcb2gcodeOutput(head + tool(0) + tail));
      expect(p, accepted);
      expect(p.streamableLines, containsAll(['G1 X5 Y5', 'M3', 'M5']));
    });
    test('for several tools, or with a pause after cutting, is refused', () {
      expect(
        () => preparePcb2gcodeOutput(head + tool(1) + tool(2) + tail),
        throwsA(isA<SeveralTools>().having((e) => e.count, 'count', 2)),
      );
      expect(
        () => preparePcb2gcodeOutput('${head}G01 X1 Y1\nM0\nG01 X2 Y2\n$tail'),
        throwsA(isA<PauseAfterCutting>()),
      );
    });
  });
}
