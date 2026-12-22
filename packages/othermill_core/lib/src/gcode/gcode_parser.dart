import 'dart:math' as math;

import '../protocol/number_format.dart';
import '../vec3.dart';

class ToolpathSegment {
  final Vec3 from, to;

  /// A G0 move, drawn in another colour.
  final bool rapid;
  final int line;
  const ToolpathSegment(this.from, this.to, {required this.rapid, required this.line});
}

class RejectedLine {
  /// Counted from 0.
  final int index;
  final String text, reason;
  const RejectedLine(this.index, this.text, this.reason);
}

class ParsedProgram {
  final List<ToolpathSegment> segments = [];
  final List<RejectedLine> rejected = [];

  /// Checked and rewritten, never the text of the file itself.
  final List<String> streamableLines = [];
  Vec3 min = Vec3.zero, max = Vec3.zero;

  /// The highest S word anywhere in the file.
  int maxRequestedRpm = 0;
}

/// One letter and number.
class GCodeWord {
  final String letter;

  /// What the mill receives, so what is checked and previewed: words are sent
  /// with four decimals, and [value] is already rounded to that.
  final double value;

  /// The number as written in the file.
  final double original;

  GCodeWord(this.letter, this.original) : value = _round(letter, original);

  static double _round(String letter, double value) {
    // G, M and N are codes: rounding could turn G1.00001 into a valid G1
    final rounded = 'GMN'.contains(letter) || value.abs() >= 1e11
        ? value
        : (value * 10000).roundToDouble() / 10000;
    return rounded == 0 ? 0.0 : rounded; // no -0
  }

  /// The value of a whole number, else null.
  int? get code => value == value.truncateToDouble() ? value.toInt() : null;

  String get wire => '$letter${formatNumber(value, decimals: 4)}';
}

/// Checks a G-code file and works out its toolpath.
///
/// Files are not trusted. Only known codes and letters pass, every word must
/// parse completely (a firmware that reads `G53-0` as `G53` never sees it), and
/// the mill is sent the rewritten words, never the file's own text. Lines whose
/// effect can't be known are refused: the check against the mill's travel is
/// only as good as the toolpath worked out here.
abstract final class GCodeParser {
  static final _reserved = RegExp(r'[{}$?!~%=/*#\[\],]');
  static final _notPrintable = RegExp(r'[^\x20-\x7e]');

  // G17 and G61 confirm what is already so; CAM programs send them. No
  // coordinate systems (G54 to G59): the vendor keeps settings in some of them.
  static const _allowedG = {0, 1, 2, 3, 4, 17, 20, 21, 40, 49, 61, 80, 90, 91, 94};
  static const _allowedM = {2, 3, 5, 30};
  static const _allowedLetters = 'GMXYZIJFSPN';
  static const _maxLine = 250;

  static ParsedProgram parse(String text) => _Parser().run(text);

  /// The words of an uppercase line, or null if any of it is malformed.
  static List<GCodeWord>? lex(String line) {
    final compact = line.replaceAll(RegExp(r'[ \t]'), '');
    final words = <GCodeWord>[];
    var end = 0;
    for (final m in _word.allMatches(compact)) {
      if (m.start != end) return null;
      end = m.end;
      final value = double.parse(m[2]!);
      if (value.abs() >= 1e15) return null;
      words.add(GCodeWord(m[1]!, value));
    }
    return end == compact.length ? words : null;
  }

  static final _word = RegExp(r'([A-Z])([+-]?(?:\d+\.?\d*|\.\d+))');
}

class _Parser {
  final _program = ParsedProgram();
  var _position = Vec3.zero;
  var _absolute = true, _millimetres = true;
  int? _motionMode;
  var _ended = false;

  /// Axes an absolute move has set. Where the others are is unknown.
  final _positioned = <String>{};

  double _scale(double v) => _millimetres ? v : v * 25.4;

  ParsedProgram run(String text) {
    final lines = text.replaceAll('\r\n', '\n').replaceAll('\r', '\n').split('\n');
    for (var i = 0; i < lines.length; i++) {
      final reason = _line(i, lines[i]);
      if (reason != null) {
        final shown = lines[i].trim();
        _program.rejected.add(
          RejectedLine(i, shown.length > 120 ? shown.substring(0, 120) : shown, reason),
        );
      }
    }
    if (_program.segments.isNotEmpty) {
      var low = _program.segments.first.from, high = low;
      for (final s in _program.segments) {
        low = low.min(s.from).min(s.to);
        high = high.max(s.from).max(s.to);
      }
      _program
        ..min = low
        ..max = high;
    }
    return _program;
  }

  /// Handles one line. Returns why it was refused, or null.
  String? _line(int index, String raw) {
    var line = raw.split(';').first;
    if ('('.allMatches(line).length > ')'.allMatches(line).length) {
      return "unterminated '(' comment";
    }
    line = line.replaceAll(RegExp(r'\([^)]*\)'), '').trim();
    if (line.isEmpty || line == '%') return null;

    if (line.contains(GCodeParser._reserved)) {
      return 'contains a reserved protocol/control character';
    }
    if (line.contains(GCodeParser._notPrintable)) return 'contains non-printable-ASCII characters';
    if (line.length > GCodeParser._maxLine) return 'exceeds the 250-byte RX line limit';
    final words = GCodeParser.lex(line.toUpperCase());
    if (words == null) return 'malformed word (strtod-prefix tricks are rejected whole)';

    for (final w in words) {
      if (!GCodeParser._allowedLetters.contains(w.letter)) return "unexpected word '${w.letter}'";
      if ('GMSFPN'.contains(w.letter) && w.value < 0) return 'negative ${w.letter}-word';
      if (w.letter == 'G' || w.letter == 'M') {
        final code = w.code;
        if (code == null) return 'fractional ${w.letter}-word not allowed from a file';
        final allowed = w.letter == 'G' ? GCodeParser._allowedG : GCodeParser._allowedM;
        if (!allowed.contains(code)) return '${w.letter}$code is not allowed from a file';
      }
    }
    final wire = words.map((w) => w.wire).join(' ');
    if (wire.length + 1 > GCodeParser._maxLine) {
      return 'rewritten line exceeds the 250-byte RX line limit';
    }

    // What the mill does with these depends on its firmware.
    final values = <String, GCodeWord>{};
    for (final w in words) {
      if (w.letter == 'G' || w.letter == 'M') continue;
      if (values.containsKey(w.letter)) return 'duplicate ${w.letter} word on one line';
      values[w.letter] = w;
    }
    final g = {
      for (final w in words)
        if (w.letter == 'G') w.code!,
    };
    final m = [
      for (final w in words)
        if (w.letter == 'M') w.code!,
    ];
    final motions = g.intersection(const {0, 1, 2, 3});
    if (motions.length > 1) return 'multiple motion G-codes on one line';
    if (g.containsAll(const {20, 21})) return 'conflicting unit codes on one line (G20 + G21)';
    if (g.containsAll(const {90, 91})) {
      return 'conflicting distance-mode codes on one line (G90 + G91)';
    }

    final axes = {'X', 'Y', 'Z'}.where(values.containsKey).toSet();
    final hasCentre = values.containsKey('I') || values.containsKey('J');

    // A refused line must not change the modes: the mill never sees it.
    if (g.contains(91) && _positioned.isEmpty) {
      return 'G91 before the first absolute move — start position is unknown';
    }
    if (g.contains(80)) _motionMode = null;
    if (g.contains(90)) _absolute = true;
    if (g.contains(91)) _absolute = false;
    if (g.contains(20)) _millimetres = false;
    if (g.contains(21)) _millimetres = true;
    final speed = values['S'];
    if (speed != null) {
      _program.maxRequestedRpm = math.max(_program.maxRequestedRpm, speed.value.toInt());
    }

    // The end of the program. The firmware keeps G20/G21 but resets the work
    // origin, so nothing after it is where the file means it to be.
    if (m.contains(2) || m.contains(30)) {
      if (motions.isNotEmpty || axes.isNotEmpty || hasCentre) {
        return 'M2/M30 combined with motion/axis words on one line — ambiguous end-of-program';
      }
      _motionMode = null;
      _ended = true;
      _program.streamableLines.add(wire);
      return null;
    }
    if (_ended) return 'lines after M2/M30 are unreachable — firmware resets the work origin (G54)';
    if (g.contains(4) && (axes.isNotEmpty || hasCentre)) {
      return 'G4 dwell with axis/center words (only P is valid)';
    }
    if (m.length > 1) return 'multiple M-codes on one line';

    if (motions.isNotEmpty) _motionMode = motions.single;
    final motion = _motionMode;
    final isArc = motion == 2 || motion == 3;
    if (motion == null || (axes.isEmpty && !(isArc && hasCentre))) {
      if (axes.isNotEmpty || hasCentre) {
        return 'axis/center words with no motion mode in effect (G0–G3 required first)';
      }
      _program.streamableLines.add(wire);
      return null;
    }

    // An arc's own end point says nothing about where it starts.
    final positionedBefore = _positioned.containsAll(const {'X', 'Y'});
    if (_absolute) {
      _positioned.addAll(axes);
    } else {
      final unknown = axes.difference(_positioned);
      if (unknown.isNotEmpty) {
        return 'G91 moves ${unknown.join(', ')} which was never positioned in absolute mode — start position unknown';
      }
    }

    double target(String axis, double current) {
      final word = values[axis];
      if (word == null) return current;
      return _absolute ? _scale(word.value) : current + _scale(word.value);
    }

    final end = Vec3(target('X', _position.x), target('Y', _position.y), target('Z', _position.z));
    if (isArc) {
      if (!positionedBefore) {
        return 'arc before X and Y are absolutely positioned — center offset origin unknown';
      }
      final reason = _arc(index, end, values, clockwise: motion == 2);
      if (reason != null) return reason;
    } else if (axes.isNotEmpty) {
      _segment(index, _position, end, rapid: motion == 0);
    }
    _position = end;
    _program.streamableLines.add(wire);
    return null;
  }

  void _segment(int line, Vec3 from, Vec3 to, {bool rapid = false}) =>
      _program.segments.add(ToolpathSegment(from, to, rapid: rapid, line: line));

  /// Adds an arc in the XY plane as short straight lines.
  String? _arc(int index, Vec3 end, Map<String, GCodeWord> values, {required bool clockwise}) {
    final centreX = _position.x + _scale(values['I']?.value ?? 0);
    final centreY = _position.y + _scale(values['J']?.value ?? 0);
    double radiusTo(double x, double y) => Vec3(x - centreX, y - centreY, 0).length;
    double angleTo(double x, double y) => math.atan2(y - centreY, x - centreX);

    final radius = radiusTo(_position.x, _position.y);
    if (radius <= 0.01) return 'degenerate arc (G2/G3 without a usable I/J radius)';
    // The mill would cut a spiral, which leaves the circle that is checked here.
    final endRadius = radiusTo(end.x, end.y);
    if ((endRadius - radius).abs() > 0.05) {
      return 'arc endpoint radius ${endRadius.toStringAsFixed(2)} mm off-circle '
          '(start radius ${radius.toStringAsFixed(2)} mm) — spiral refused';
    }

    final a0 = angleTo(_position.x, _position.y);
    var a1 = angleTo(end.x, end.y);
    // By distance: angles of the same point can differ by a full turn.
    final full = Vec3(_position.x - end.x, _position.y - end.y, 0).length < 1e-6;
    if (full) {
      // Rounding can close an arc that was open in the file. A nearly complete
      // circle may close; a tiny arc must not become a full circle.
      double lost(String axis) {
        final word = values[axis];
        return word == null ? 0 : _scale(word.original - word.value);
      }

      final dx = lost('X'), dy = lost('Y');
      if (dx != 0 || dy != 0) {
        final written = angleTo(end.x + dx, end.y + dy);
        final turn = (clockwise ? a0 - written : written - a0) % (2 * math.pi);
        if (turn < math.pi) return 'arc shorter than 0.0001 — it would be sent as a full circle';
      }
      a1 = clockwise ? a0 - 2 * math.pi : a0 + 2 * math.pi;
    } else if (clockwise && a1 > a0) {
      a1 -= 2 * math.pi;
    } else if (!clockwise && a1 < a0) {
      a1 += 2 * math.pi;
    }

    Vec3 at(double angle, double z) =>
        Vec3(centreX + radius * math.cos(angle), centreY + radius * math.sin(angle), z);
    final steps = math.max(12, (a1 - a0).abs() ~/ (math.pi / 16));
    var previous = _position;
    for (var k = 1; k <= steps; k++) {
      final t = k / steps;
      final point = at(a0 + (a1 - a0) * t, _position.z + (end.z - _position.z) * t);
      _segment(index, previous, point);
      previous = point;
    }
    // The lines cut the corners of the circle. Its outermost points, as
    // segments without length, put its real size into the bounds.
    const quarter = math.pi / 2;
    final high = math.max(a0, a1);
    for (var a = (math.min(a0, a1) / quarter).ceilToDouble() * quarter; a < high; a += quarter) {
      final point = at(a, _position.z);
      _segment(index, point, point);
    }
    _segment(index, previous, end);
    return null;
  }
}
