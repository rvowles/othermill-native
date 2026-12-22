import 'dart:async';
import 'dart:convert';

import '../discovery/machine_discovery.dart';
import '../protocol/number_format.dart';
import '../serial/serial_transport.dart';

/// A simulated mill: type 2, or a V1.
///
/// It follows Bantam's published g2 firmware
/// (github.com/bantamtools/g2_legacy). It is a model of that source, not a
/// recording of a real mill.
class FakeMill {
  static int _count = 0;
  final bool v1;
  final String serialNumber;
  FakeMill({this.v1 = false, String? serialNumber})
    : serialNumber = serialNumber ?? 'KWONG-${++_count}';

  /// Receives each line the mill sends.
  void Function(String line)? onLine;

  // Set these to give the mill another firmware or another fate.
  double build = 72.73; // TINYG_FIRMWARE_BUILD in g2_legacy
  Map<String, int> switches = {'6': 0, '7': 0};
  double moveSeconds = 1;

  /// Where each probe in turn touches. Null: it ends without contact.
  final contacts = <double?>[];

  /// Responses repeat the text of `(MSG…)` comments.
  bool echoesMessages = true;

  /// When false, `(MSG…)` lines get no response at all.
  bool answersMessages = true;

  /// When true, a flush leaves the mill in hold, and only `~` ends it.
  bool holdsAfterFlush = false;

  /// Reported instead of the real number.
  int? reportedPlannerSlots;

  /// Answers to nothing any more.
  bool silent = false;

  // Firmware state. Use [change] to have it reported.
  int stat = 3, home = 0, safe = 0, spindle = 0, estop = 0;
  double rpm = 0;
  final position = {'x': 0.0, 'y': 0.0, 'z': 0.0};
  final offset = {'x': 0.0, 'y': 0.0, 'z': 0.0};
  bool _absolute = true;

  /// `cm_hard_alarm`: the main loop stops before status reports and commands.
  bool shutdown = false;

  /// `cm.waiting_for_gcode_resume`: set by `%`, cleared by M2 and M30.
  bool waitingForProgramEnd = false;

  // What happened
  final received = <String>[], executed = <String>[], ignored = <String>[];
  final messages = <String>[];

  /// The realtime characters received, in order.
  String realtime = '';

  // Realtime characters and JSON are handled as they arrive. G-code waits: for
  // room in the planner, and there for the motion before it.
  static const _plannerSlots = 28;
  final _unread = <(String, int)>[];
  final _planner = <_Block>[];
  _Block? _current;

  int get _freeSlots =>
      reportedPlannerSlots ?? _plannerSlots - _planner.length - (_current == null ? 0 : 1);

  final _input = <int>[];
  Map<String, Object> _reported = {};

  /// Moves the axes along, one tenth of a block at a time.
  Timer? _step;

  DiscoveredMachine get machine => DiscoveredMachine(
    type: v1 ? TinyGType.avrFtdi : TinyGType.armOpenMoko,
    controlPort: 'simulated-mill',
    serialNumber: serialNumber,
    productName: 'Kwong Pastry Mill',
    location: '1',
  );

  void send(String line) => onLine?.call(line);

  /// Changes firmware state and reports what changed.
  void change(void Function() body) {
    body();
    _report();
  }

  /// `cm_start_estop`: everything planned is gone, and so is homing.
  void pressEstop() {
    waitingForProgramEnd = true;
    _flush();
    change(() {
      stat = 4;
      home = 0;
      spindle = 0;
      rpm = 0;
      estop = 3; // pressed, and not acknowledged
    });
  }

  /// `cm_hard_alarm(STAT_LIMIT_SWITCH_HIT)`: one exception report, then silence.
  void hitLimitSwitch() {
    _step?.cancel();
    stat = 11;
    spindle = 0;
    shutdown = true;
    send('{"er":{"fb":$build,"st":204,"msg":"Limit switch hit"}}');
  }

  Map<String, Object> get _values => {
    'stat': stat,
    'home': home,
    'unit': 1,
    for (final axis in position.keys) ...{'mpo$axis': position[axis]!, 'ofs$axis': offset[axis]!},
    // A V1 has no spindle, cover or e-stop fields.
    if (!v1) ...{'safe': safe, 'spc': spindle, 'sps': rpm, 'estp': estop},
  };

  /// Only the values that changed.
  void _report() {
    if (shutdown || silent) return;
    final values = _values;
    final changed = {
      for (final e in values.entries)
        if (_reported[e.key] != e.value) e.key: e.value,
    };
    if (changed.isEmpty) return;
    _reported = values;
    send(jsonEncode({'sr': changed}));
  }

  void receive(List<int> bytes) => bytes.forEach(_receive);

  void _receive(int byte) {
    if (shutdown) return;
    final character = String.fromCharCode(byte);
    if ('!~%'.contains(character)) realtime += character;
    switch (character) {
      case '!':
        if (const {5, 10}.contains(stat)) {
          _step?.cancel();
          change(() => stat = 6);
        }
      case '~':
        if (stat != 6) return;
        change(() {
          stat = 3;
          final interrupted = _current;
          interrupted == null ? _advance() : _start(interrupted);
        });
      case '%':
        waitingForProgramEnd = true;
        _flush();
      case '\n' || '\r':
        final line = utf8.decode(_input), length = _input.length + 1;
        _input.clear();
        if (line.isNotEmpty) _process(line, length);
      default:
        _input.add(byte);
    }
  }

  void _flush() {
    _step?.cancel();
    _current = null;
    _planner.clear();
    _unread.clear();
    if (stat != 2 && !(holdsAfterFlush && stat == 6)) stat = 4;
    if (!v1) spindle = 0;
    send('{"qr":$_freeSlots}');
    _report();
  }

  void _respond(Object body, int length, {int status = 0}) {
    if (silent) return;
    send(
      jsonEncode({
        'r': body,
        'f': [1, status, length],
      }),
    );
    _report();
  }

  void _process(String line, int length) {
    received.add(line);
    if (line.startsWith('{')) return _processJson(line, length);
    _unread.add((line, length));
    while (_unread.isNotEmpty && _planner.length < _plannerSlots) {
      final (next, size) = _unread.removeAt(0);
      _readGCode(next, size);
    }
  }

  void _readGCode(String line, int length) {
    if (stat == 2 || estop != 0) {
      ignored.add(line);
      return _respond({}, length, status: 203); // STAT_MACHINE_ALARMED
    }
    if (line.startsWith('(MSG')) {
      messages.add(line);
      if (!answersMessages) return;
      return _respond(echoesMessages ? {'msg': line.substring(4, line.length - 1)} : {}, length);
    }
    if (line.startsWith('(')) return _respond({}, length);
    final words = line.toUpperCase().split(' ');
    final programEnd = words.contains('M30') || words.contains('M2');
    if (waitingForProgramEnd && !programEnd) {
      ignored.add(line);
      return _respond({}, length, status: 3); // STAT_NOOP
    }
    waitingForProgramEnd = false;
    _plan(line);
    _respond({}, length);
  }

  void _processJson(String line, int length) {
    final Map<String, dynamic> command;
    try {
      command = jsonDecode(line) as Map<String, dynamic>;
    } on FormatException {
      return _respond({}, length, status: 1);
    }
    final key = command.keys.first, value = command.values.first;
    final asks = value == null || value == '';
    if (key.startsWith('jog') && value is num) {
      _planner.add(_Block(line, 10, moveSeconds, () => {key.substring(3): value.toDouble()}, null));
      _advance();
    }
    if (key == 'qf') _flush();
    if (key == 'estpc') estop &= ~0x2;
    if (key == 'clear' && stat == 2) stat = 3;
    _respond(switch (key) {
      'sys' when asks => {
        'sys': {'fb': build},
      },
      'sr' when asks => {'sr': _values},
      'qr' => {'qr': _freeSlots},
      'rx' => {'rx': 254},
      'x' when asks => {
        'x': {'tn': 0, 'tm': 145.6},
      },
      'y' when asks => {
        'y': {'tn': 0, 'tm': 119.1},
      },
      'z' when asks => {
        'z': {'tn': v1 ? -70 : -60.1, 'tm': 0},
      },
      'ss' => {'ss': switches},
      _ => <String, Object>{},
    }, length);
  }

  /// Reads one line of G-code into the planner.
  void _plan(String line) {
    final words = line.toUpperCase().split(' ');
    final axes = <String, double>{};
    for (final word in words) {
      final value = double.tryParse(word.substring(1));
      if (value != null && 'XYZ'.contains(word[0])) axes[word[0].toLowerCase()] = value;
    }
    void add(
      int state,
      double seconds, {
      Map<String, double> Function()? target,
      void Function()? end,
    }) => _planner.add(_Block(line, state, seconds, target, end));

    if (words.contains('G28.2')) {
      add(
        9,
        0.6,
        end: () {
          home = 1;
          position.addAll({'x': 145.6, 'y': 119.1, 'z': 0});
        },
      );
    } else if (words.contains('G38.2')) {
      add(
        7,
        0.6,
        end: () {
          final contact = contacts.isEmpty ? -20.0 : contacts.removeAt(0);
          send('{"prb":{"e":${contact == null ? 0 : 1},"x":0,"y":0,"z":${contact ?? -60}}}');
        },
      );
    } else if (axes.isNotEmpty && (words.contains('G0') || words.contains('G1'))) {
      final machine = words.contains('G53');
      add(
        5,
        moveSeconds,
        target: () => {
          for (final e in axes.entries)
            e.key: !_absolute && !machine
                ? position[e.key]! + e.value
                : e.value + (machine ? 0 : offset[e.key]!),
        },
      );
    } else {
      add(
        0,
        0,
        end: () {
          if (words.contains('M30') || words.contains('M2')) {
            stat = 4;
            spindle = 0;
            _absolute = true;
          }
          if (words.contains('G90')) _absolute = true;
          if (words.contains('G91')) _absolute = false;
          if (words.contains('M3')) {
            spindle = 1;
            rpm = double.parse(
              words.lastWhere((w) => w.startsWith('S'), orElse: () => 'S0').substring(1),
            );
          }
          if (words.contains('M5')) {
            spindle = 0;
            rpm = 0;
          }
          if (words.contains('G10')) offset.addAll(axes);
        },
      );
    }
    _advance();
  }

  /// Runs what is planned until something takes time.
  void _advance() {
    while (_current == null && stat != 6) {
      while (_unread.isNotEmpty && _planner.length < _plannerSlots) {
        final (line, length) = _unread.removeAt(0);
        _readGCode(line, length);
        if (_current != null) return;
      }
      if (_planner.isEmpty) break;
      final block = _planner.removeAt(0);
      executed.add(block.line);
      if (block.seconds > 0) {
        _current = block;
        if (block.state == 9) home = 0;
        _start(block);
      } else {
        block.end!();
      }
    }
    if (_current == null && const {5, 7, 9, 10}.contains(stat)) stat = 3;
  }

  void _start(_Block block) {
    stat = block.state;
    final from = Map.of(position);
    final target = block.to ??= block.target?.call() ?? const {};
    const steps = 10;
    var i = 0;
    _step?.cancel();
    _step = Timer.periodic(Duration(microseconds: (block.seconds * 1e6 / steps).round()), (timer) {
      i++;
      for (final e in target.entries) {
        final start = from[e.key]!;
        position[e.key] = double.parse(formatNumber(start + (e.value - start) * i / steps));
      }
      if (i == steps) {
        timer.cancel();
        _current = null;
        block.end?.call();
        _advance();
      }
      _report();
    });
  }
}

class _Block {
  final String line;
  final int state;
  final double seconds;

  /// Where it goes, worked out when it starts.
  final Map<String, double> Function()? target;
  Map<String, double>? to;
  final void Function()? end;
  _Block(this.line, this.state, this.seconds, this.target, this.end);
}

/// Connects a controller to a [FakeMill] without a serial port.
class FakeMillPort extends SerialTransport {
  static const _latency = Duration(milliseconds: 1);
  final FakeMill mill;
  FakeMillPort(this.mill);

  bool _open = false;
  int _opened = 0;

  /// When true, writes are reported as failed and nothing arrives.
  bool failsWrites = false;

  /// Everything written, in order, as it was passed to [write].
  final written = <String>[];

  @override
  bool get isOpen => _open;

  @override
  Future<bool> open() async {
    _open = true;
    final session = ++_opened;
    mill.onLine = (line) => Timer(_latency, () {
      if (_open && session == _opened) onLine?.call(line);
    });
    return true;
  }

  @override
  bool write(String data, {void Function()? onFailed}) {
    if (!_open) return false;
    written.add(data);
    final failed = failsWrites;
    Timer(_latency, () => failed ? onFailed?.call() : mill.receive(utf8.encode(data)));
    return true;
  }

  @override
  void flushInput() {}

  @override
  Future<void> close({Duration drain = Duration.zero}) async {
    _open = false;
    mill.onLine = null;
  }

  /// The USB cable is pulled out.
  void unplug() {
    _open = false;
    mill.onLine = null;
    onDisconnected?.call('USB device removed');
  }
}
