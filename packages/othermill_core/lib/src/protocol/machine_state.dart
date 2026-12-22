import '../vec3.dart';
import 'json.dart';

/// `stat` in a status report. The index is the value the firmware sends.
enum CombinedState {
  initializing('Initializing'),
  ready('Ready'),
  alarm('Alarm'),
  stop('Stop'),
  end('End'),
  run('Run'),
  hold('Hold'),
  probe('Probe'),
  cycle('Cycle'),
  homing('Homing'),
  jog('Jog'),
  shutdown('Shutdown');

  final String label;
  const CombinedState(this.label);

  static CombinedState fromValue(int value) =>
      value >= 0 && value < values.length ? values[value] : initializing;

  bool get isMoving => const {run, hold, probe, cycle, homing, jog}.contains(this);
  bool get isQuiescent => const {ready, stop, end}.contains(this);
  bool get isAlarm => this == alarm || this == shutdown;
}

/// Which mill this is. USB can't tell a V2 from a Pro: every ARM mill uses the
/// same IDs. The boards differ in how switch inputs 6 and 7 are wired.
enum HardwareVersion {
  v1('V1', 12000),
  v2('V2', 16500),
  pro('Pro', 28000),

  /// The tool library has no entries for it; its firmware has the same spindle
  /// range as the Pro's.
  bantam('Pro', 28000);

  /// The `millVersion` to look up in the tool library.
  final String toolLibraryVersion;
  final int maxRpm;
  const HardwareVersion(this.toolLibraryVersion, this.maxRpm);

  /// From the reply to `{"ss":null}`; null unless both inputs read 0 or 1.
  static HardwareVersion? fromSwitches(Map<String, dynamic> ss) {
    final six = ss.integer('6', 0, 1), seven = ss.integer('7', 0, 1);
    if (six == null || seven == null) return null;
    return six == 1 ? bantam : (seven == 0 ? v2 : pro);
  }
}

class MachineFlags {
  final bool connected, initializing, homed;

  /// The safety circuit is broken: the cover is open.
  final bool interlock;
  final bool estop, escRebooting;

  /// The mill reports an alarm or a shutdown.
  final bool alarmed;
  final bool idle;

  const MachineFlags({
    this.connected = false,
    this.initializing = false,
    this.homed = false,
    this.interlock = false,
    this.estop = false,
    this.escRebooting = false,
    this.alarmed = false,
    this.idle = true,
  });

  bool get safeToMove =>
      connected &&
      !initializing &&
      homed &&
      !interlock &&
      !estop &&
      !escRebooting &&
      !alarmed &&
      idle;

  MachineFlags copyWith({
    bool? connected,
    bool? initializing,
    bool? homed,
    bool? interlock,
    bool? estop,
    bool? escRebooting,
    bool? alarmed,
    bool? idle,
  }) => MachineFlags(
    connected: connected ?? this.connected,
    initializing: initializing ?? this.initializing,
    homed: homed ?? this.homed,
    interlock: interlock ?? this.interlock,
    estop: estop ?? this.estop,
    escRebooting: escRebooting ?? this.escRebooting,
    alarmed: alarmed ?? this.alarmed,
    idle: idle ?? this.idle,
  );

  List<bool> get _all => [
    connected,
    initializing,
    homed,
    interlock,
    estop,
    escRebooting,
    alarmed,
    idle,
  ];

  @override
  bool operator ==(Object other) {
    if (other is! MachineFlags) return false;
    final a = _all, b = other._all;
    for (var i = 0; i < a.length; i++) {
      if (a[i] != b[i]) return false;
    }
    return true;
  }

  @override
  int get hashCode => Object.hashAll(_all);
}

/// Travel in machine coordinates. The defaults are the size of an Othermill
/// (140 x 114 x 35 mm), for the preview only: nothing moves until the mill has
/// reported its own.
class MachineLimits {
  final Vec3 min, max;
  const MachineLimits({this.min = const Vec3(-70, -57, -35), this.max = const Vec3(70, 57, 0)});

  bool contains(Vec3 low, Vec3 high, {double tolerance = 0}) =>
      low.x >= min.x - tolerance &&
      low.y >= min.y - tolerance &&
      low.z >= min.z - tolerance &&
      high.x <= max.x + tolerance &&
      high.y <= max.y + tolerance &&
      high.z <= max.z + tolerance;

  @override
  bool operator ==(Object other) => other is MachineLimits && other.min == min && other.max == max;
  @override
  int get hashCode => Object.hash(min, max);
}

/// Everything the status reports have said so far. Reports only carry what
/// changed, so each one is merged into the last.
class StatusReport {
  final CombinedState stat;

  /// Machine and work position.
  final Vec3 mpos, pos;
  final double feed, spindleSpeed;

  /// `spc`: 0 off, 1 clockwise, 2 counter-clockwise. Null if never reported.
  final int? spindleState;

  /// `coor`: 1 to 6 for G54 to G59, 0 for G53.
  final int coordSystem;

  /// The last value of every known field.
  final Map<String, double> raw;

  const StatusReport({
    this.stat = CombinedState.initializing,
    this.mpos = Vec3.zero,
    this.pos = Vec3.zero,
    this.feed = 0,
    this.spindleSpeed = 0,
    this.spindleState,
    this.coordSystem = 1,
    this.raw = const {},
  });

  static const _known = {
    'mpox', 'mpoy', 'mpoz', 'posx', 'posy', 'posz', 'ofsx', 'ofsy', 'ofsz', //
    'g55x', 'g55y', 'g55z', 'unit', 'stat', 'coor', 'momo', 'dist', 'home',
    'mots', 'plan', 'line', 'path', 'frmo', 'prbe', 'safe', 'estp', 'estpc',
    'spc', 'hold', 'macs', 'cycs', 'sps', 'feed', 'vel', 'tool', 'ilck',
  };

  StatusReport merge(Map<String, dynamic> sr) {
    final raw = {...this.raw};
    for (final key in _known) {
      final value = sr.number(key);
      if (value != null) raw[key] = value;
    }
    final mpos = Vec3(
      sr.number('mpox') ?? this.mpos.x,
      sr.number('mpoy') ?? this.mpos.y,
      sr.number('mpoz') ?? this.mpos.z,
    );
    // Some profiles report the work offset instead of the work position.
    double work(String axis, double machine, double last) {
      if (sr.containsKey('pos$axis')) return sr.number('pos$axis') ?? last;
      final offset = raw['ofs$axis'];
      return offset == null ? last : machine - offset;
    }

    final stat = sr.integer('stat', 0, 255);
    return StatusReport(
      stat: stat == null ? this.stat : CombinedState.fromValue(stat),
      mpos: mpos,
      pos: Vec3(work('x', mpos.x, pos.x), work('y', mpos.y, pos.y), work('z', mpos.z, pos.z)),
      feed: sr.number('feed') ?? feed,
      spindleSpeed: sr.number('sps') ?? spindleSpeed,
      spindleState: sr.integer('spc', 0, 3) ?? spindleState,
      coordSystem: sr.integer('coor', 0, 6) ?? coordSystem,
      raw: raw,
    );
  }

  /// Null if this mill reports nothing about its spindle, as a V1 does.
  bool? get spindleRunning {
    if (spindleState != null) return spindleState != 0;
    return raw.containsKey('sps') ? spindleSpeed > 50 : null;
  }

  /// Where the work origin is, in machine coordinates.
  Vec3 get workOrigin {
    double axis(String name, double machine, double work) =>
        raw.containsKey('pos$name') ? machine - work : raw['ofs$name'] ?? 0;
    return Vec3(axis('x', mpos.x, pos.x), axis('y', mpos.y, pos.y), axis('z', mpos.z, pos.z));
  }
}
