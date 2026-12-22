import 'dart:async';
import 'dart:collection';
import 'dart:convert';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:clock/clock.dart';

import '../discovery/machine_discovery.dart';
import '../gcode/gcode_parser.dart';
import '../serial/serial_transport.dart';
import '../vec3.dart';
import 'core_error.dart';
import 'flow_controller.dart';
import 'json.dart';
import 'machine_state.dart';
import 'nc_templates.dart';

enum MillAxis {
  x,
  y,
  z;

  double of(Vec3 v) => switch (this) {
    x => v.x,
    y => v.y,
    z => v.z,
  };
}

enum _InitPhase { idle, awaitingIdentity, runningCascade, complete, failed }

enum _Operation { none, jogging, homing, probing }

Duration _seconds(double s) => Duration(microseconds: (s * 1e6).round());
Future<void> _pause(int milliseconds) => Future.delayed(Duration(milliseconds: milliseconds));

/// Fails a future without an unhandled error if nobody is waiting for it.
void _fail<T>(Completer<T>? completer, Object error) {
  if (completer == null || completer.isCompleted) return;
  completer.future.ignore();
  completer.completeError(error);
}

/// Runs one mill: start-up, flow control, jobs, jogging, homing, probing, and
/// stopping.
///
/// Everything runs on one isolate, so no state changes between two `await`s.
/// After each `await`, code that is still going to write to the mill must check
/// that it has not been overtaken: that is what the epoch counters are for.
class MachineController {
  final DiscoveredMachine machine;
  final SerialTransport _port;

  void Function(String message)? onEvent;
  void Function(MachineFlags flags)? onFlagsChanged;
  void Function(StatusReport status)? onStatus;
  void Function(String line, bool received)? onLog;
  void Function(int sent, int total)? onStreamProgress;
  void Function(String reason)? onDisconnected;

  /// How long a finished job waits without any report before it fails.
  Duration reportSilenceLimit = const Duration(seconds: 45);

  MachineController(this.machine, this._port) : _flow = FlowController(machine.type.arch) {
    _port.onLine = _handleLine;
    _port.onError = (message) => _log(message);
    _port.onDisconnected = (reason) {
      _failAllPending(CoreError.machineNotConnected);
      _resetSession();
      _updateFlags(_flags.copyWith(connected: false, idle: true));
      onDisconnected?.call(reason);
    };
  }

  // ---- State -------------------------------------------------------------

  FlowController _flow;
  var _flags = const MachineFlags();
  var _status = const StatusReport();
  var _limits = const MachineLimits();
  final _limitAxesSeen = <MillAxis>{};
  HardwareVersion? _reportedHardware;
  double _firmwareVersion = 0;
  bool _identityConfirmed = false;
  bool _safetyTelemetrySeen = false;
  double? _toolOffset;
  String? _cachedToolUuid;

  bool get _isAvr => machine.type == TinyGType.avrFtdi;

  bool get isConnected => _port.isOpen;
  MachineFlags get flags => _flags;
  StatusReport get status => _status;
  MachineLimits get limits => _limits;

  /// False until the mill has reported the travel of all three axes.
  bool get limitsValid => _limitAxesSeen.length == MillAxis.values.length;
  double get firmwareVersion => _firmwareVersion;
  double? get toolOffset => _toolOffset;
  String? get cachedToolUuid => _cachedToolUuid;

  bool get isRunningJob => _job != null;
  bool get isProbing => _operation == _Operation.probing;

  /// The device never identified itself as a mill, so it can't be used.
  bool get startupFailed => _initPhase == _InitPhase.failed;

  /// The mill has reported its cover and e-stop.
  bool get safetyTelemetrySeen => _safetyTelemetrySeen;

  /// Until an ARM board identifies itself it is treated as a V2, which has the
  /// lower spindle limit.
  HardwareVersion get hardware =>
      _isAvr ? HardwareVersion.v1 : _reportedHardware ?? HardwareVersion.v2;
  int get maxRpm => hardware.maxRpm;

  bool _estopWasActive = false;

  /// Mills still waiting for a homing cycle, kept across reconnects: the
  /// firmware goes on reporting home == 1 after an alarm or a halt, so a new
  /// session cannot tell from the mill that its position is untrusted.
  static final _rehomeRequired = <String>{};
  String get _rehomeKey => machine.serialNumber.isEmpty
      ? machine.deviceKey
      : '${machine.type.name}:${machine.serialNumber}';
  bool get _mustRehome => _rehomeRequired.contains(_rehomeKey);

  /// Position is no longer trusted: only a homing cycle makes it so again.
  void _requireRehome() {
    _rehomeRequired.add(_rehomeKey);
    _updateFlags(_flags.copyWith(homed: false));
  }

  /// Goes up with every connect, disconnect and lost link.
  int _session = 0;
  Future<void>? _disconnecting;

  // Start-up
  _InitPhase _initPhase = _InitPhase.idle;
  int _pendingInitLines = 0;
  Timer? _initDeadline;
  Completer<void>? _initialized;
  Completer<void>? _settingsRead;
  int _settingsLinesLeft = 0;

  // The queue, and the job that is in it
  final _queue = ListQueue<(String, LineType)>();
  bool _pumping = false;
  Timer? _pumpRetry;
  DateTime? _lastQueueRequest;
  Completer<void>? _job;
  bool _streaming = false;
  int _jobLines = 0, _jobLinesSent = 0;

  /// The job's lines are all sent, and it waits for the mill to finish them.
  bool get _draining => _job != null && !_streaming;
  Timer? _silenceTimer;

  /// One status request per job, once the mill has answered every line.
  bool _tailStatusRequested = false;

  /// The `(MSG@mark:…)` token the current job is waiting to see again.
  String? _completionMark;
  int _jobsMarked = 0;

  // Planner reports
  /// Goes up with every real `{"qr":N}`. Nothing else shows that the mill
  /// itself said its planner is empty.
  int _queueReports = 0;
  int _lastQueueReport = 0;

  /// The size of this mill's planner, seen while it was at rest. Builds have
  /// 24, 28 or 32 slots.
  int _plannerSize = 0;
  int get _emptyPlanner => _plannerSize >= 16 ? _plannerSize : FlowController.plannerCredits;

  /// Goes up with every status report.
  int _statusReports = 0;

  /// ARM firmware: after a `%` flush the mill skips every G-code line until it
  /// reads an M2 or M30 (`cm.waiting_for_gcode_resume` in g2). JSON and
  /// realtime characters still work, so skipped lines look accepted: they
  /// return status 3. True while an M30 is still owed.
  bool _programEndOwed = false;

  // Operations
  /// Claimed together with the safety check, so that a second command can't
  /// pass it before the mill's reports catch up.
  _Operation _operation = _Operation.none;
  bool _sawMotion = false;
  Timer? _operationTimer;

  /// Set while a homing cycle runs; `true` once the mill was seen to start it.
  /// Until then its home == 1 is from before.
  bool? _homingStarted;
  Completer<void>? _homing;

  Completer<double>? _probe;
  Timer? _probeTimer;
  int _probeEpoch = 0;
  double _probeStartHeight = 0;

  /// `prb` has arrived, but the retract is still running.
  bool _probeSettling = false;

  /// V1 only: the slow second probe is under way.
  bool _slowProbeStarted = false;

  /// V1 only: the vendor app never goes below this. The firmware's own limit
  /// is lower (-70 in the published source).
  static const _v1LowestZ = -65.5;

  int _haltEpoch = 0;
  int _jogStopEpoch = 0;

  void _log(String line, {bool received = false}) => onLog?.call(line, received);

  void _updateFlags(MachineFlags flags) {
    if (flags == _flags) return;
    _flags = flags;
    onFlagsChanged?.call(flags);
  }

  // ---- Connecting --------------------------------------------------------

  Future<bool> connect() async {
    _resetSession();
    final session = _session;
    _flow = FlowController(machine.type.arch);
    _flags = const MachineFlags();
    _status = const StatusReport();
    _limitAxesSeen.clear();
    _reportedHardware = null;
    _safetyTelemetrySeen = false;
    if (!await _port.open()) return false;
    if (session != _session) {
      await _port.close(); // disconnected while it was being opened
      return false;
    }
    _updateFlags(_flags.copyWith(connected: true));
    _log('Opening connection to ${machine.type.label} device');
    if (_isAvr) _request('rx');
    _machineInit();
    return true;
  }

  /// Connects and waits for start-up to finish.
  Future<bool> connectAndInitialize() async {
    if (!await connect()) return false;
    try {
      await (_initialized ??= Completer()).future;
      return true;
    } on CoreError {
      return false;
    }
  }

  /// Drops everything that belongs to one connection. A reconnect must never
  /// go on with an earlier job.
  void _resetSession() {
    _session++;
    _haltEpoch++;
    _jogStopEpoch++;
    _probeEpoch++;
    _failAllPending(CoreError.machineNotConnected);
    _queue.clear();
    for (final timer in [_pumpRetry, _initDeadline]) {
      timer?.cancel();
    }
    _pumpRetry = null;
    _lastQueueRequest = null;
    _plannerSize = 0;
    _queueReports = 0;
    _estopWasActive = false;
    _initPhase = _InitPhase.idle;
    _pendingInitLines = 0;
    _identityConfirmed = false;
    _settingsLinesLeft = 0;
    _fail(_initialized, CoreError.machineNotConnected);
    _initialized = null;
    _fail(_settingsRead, CoreError.machineNotConnected);
    _settingsRead = null;
  }

  /// Stops the mill and closes the port. The one way out: quitting, Ctrl-C and
  /// the Disconnect button all come here.
  Future<void> disconnect() =>
      _disconnecting ??= _disconnect().whenComplete(() => _disconnecting = null);

  Future<void> _disconnect() async {
    if (_flags.connected) {
      // `_disconnecting` is set from here on, so nothing queued is sent.
      final session = _session;
      _haltEpoch++;
      _jogStopEpoch++;
      _failAllPending(CoreError.machineNotConnected);
      _queue.clear();
      await Future<void>.value(); // let `_disconnecting` be set
      await _stopMotionAndSpindle(
        () => session == _session && isConnected,
        settle: const Duration(milliseconds: 2500),
        holdPolls: 6,
        queuePolls: 4,
      );
    }
    _resetSession();
    await _port.close(drain: const Duration(milliseconds: 500));
    _updateFlags(_flags.copyWith(connected: false, idle: true));
  }

  // ---- Start-up ----------------------------------------------------------

  /// Asks who is there before changing any setting: other boards share the
  /// mills' USB IDs. [_runConfigurationCascade] follows once it has answered
  /// with a firmware build.
  void _machineInit() {
    _safetyTelemetrySeen = false;
    _identityConfirmed = false;
    _initPhase = _InitPhase.awaitingIdentity;
    _pendingInitLines = 1;
    _updateFlags(_flags.copyWith(initializing: true, idle: true));
    enqueue([('{"sys":null}', LineType.request)]);
    _initDeadline?.cancel();
    _initDeadline = Timer(const Duration(seconds: 8), () {
      if (_identityConfirmed) return;
      _pendingInitLines = 0;
      _log('init failed: no firmware identity (fb) — refusing to configure');
      _finishInit(failed: true);
    });
  }

  /// ARM firmware builds made for these mills: 72.73 is what vendor software
  /// 1.2.3 installs and g2_legacy builds; 2.x installs 101.06.
  static bool _isKnownBuild(double fb) => (fb >= 100 && fb < 200) || (fb - 72.73).abs() < 0.005;

  void _runConfigurationCascade() {
    var lines = NcTemplates.machineInit(g2: machine.type == TinyGType.armOpenMoko);
    if (!_isAvr && !_isKnownBuild(_firmwareVersion)) {
      lines = [
        for (final l in lines)
          if (!l.contains('"ja"') && !l.contains('"mt"')) l,
      ];
      onEvent?.call(
        'WARNING: firmware build ${_firmwareVersion.toStringAsFixed(2)} is not a known '
        'Othermill build — its motor settings were left alone; verify this device before running jobs',
      );
    }
    lines = [
      ...lines,
      '{"qv":1}', // queue reports
      if (!_isAvr) 'M30', // the last session ended with a flush
      'G21 G90',
      ...NcTemplates.requestSettings,
      // Last: with the queue empty, the `qr` in it shows the planner's size.
      ..._refreshLines,
    ];
    _programEndOwed = false;
    // Answers to `qr` are not counted, because the pump asks for it too.
    _pendingInitLines = lines.where((l) => !l.contains('"qr"')).length;
    _initPhase = _InitPhase.runningCascade;
    _initDeadline?.cancel();
    _initDeadline = Timer(const Duration(seconds: 20), () {
      if (_pendingInitLines == 0) return;
      _pendingInitLines = 0;
      _log('init timeout — continuing');
      _finishInit(failed: false);
    });
    enqueue([for (final l in lines) (l, LineType.gcode)]);
  }

  void _finishInit({required bool failed}) {
    _initDeadline?.cancel();
    _initDeadline = null;
    _initPhase = failed ? _InitPhase.failed : _InitPhase.complete;
    _updateFlags(_flags.copyWith(initializing: false, idle: failed ? true : null));
    final waiting = [_initialized, _settingsRead];
    _settingsRead = null;
    if (failed) {
      for (final c in waiting) {
        _fail(c, CoreError.unsupported('machine identity not confirmed'));
      }
      _initialized = null;
      return;
    }
    onEvent?.call('initialized');
    for (final c in waiting) {
      if (c != null && !c.isCompleted) c.complete();
    }
  }

  /// Ends whatever is in progress with [reason].
  void _failAllPending(CoreError reason) {
    _failJob(reason);
    _fail(_probe, reason);
    _probe = null;
    _probeTimer?.cancel();
    _probeTimer = null;
    _probeSettling = false;
    _probeEpoch++;
    _endHoming(reason);
    _releaseOperation();
  }

  void _failJob(CoreError reason) {
    _streaming = false;
    _completionMark = null;
    _silenceTimer?.cancel();
    _silenceTimer = null;
    final job = _job;
    _job = null;
    _fail(job, reason);
  }

  void _endHoming(CoreError reason) {
    _homingStarted = null;
    _fail(_homing, reason);
    _homing = null;
  }

  // ---- Queue and jobs ----------------------------------------------------

  void enqueue(List<(String, LineType)> lines) {
    for (final (line, type) in lines) {
      if (type != LineType.comment && !_fits(line)) {
        _log('refused: line exceeds the ${FlowController.pendingBytesMax}-byte RX window');
        cancel(retractZ: false, reason: CoreError.unsupported('line exceeds RX buffer'));
        return;
      }
    }
    if (_programEndOwed && lines.any((l) => l.$2 == LineType.gcode || l.$2 == LineType.motion)) {
      _programEndOwed = false;
      _queue.add(('M30', LineType.gcode));
    }
    _queue.addAll(lines);
    _pump();
  }

  void _enqueueGCode(List<String> lines) => enqueue([for (final l in lines) (l, classify(l))]);

  static bool _fits(String line) => utf8.encode(line).length + 1 <= FlowController.pendingBytesMax;

  /// Runs a program. Completes when the mill has finished moving, not when the
  /// last line is sent, and fails with a [CoreError] if it is refused or ends
  /// early.
  Future<void> runProgram(List<String> lines) async {
    if (!lines.every(_fits)) throw CoreError.unsupported('line exceeds RX buffer');
    _checkSafeToMove();
    final program = [
      if (_programEndOwed) 'M30',
      'G21 G90 G80', // what the parser assumes at the start of a file
      ...lines,
      'M5', // never leave the spindle on after a job
      'G90',
      'G21',
    ];
    _programEndOwed = false;
    _haltEpoch++; // a late step of an earlier halt must not stop this job
    final job = _job = Completer<void>();
    _streaming = true;
    _tailStatusRequested = false;
    _completionMark = null;
    _jobLines = program.length;
    _jobLinesSent = 0;
    _flow.killFlag = false;
    _queue
      ..clear()
      ..addAll([for (final l in program) (l, classify(l))]);
    onStreamProgress?.call(0, _jobLines);
    _pump();
    return job.future;
  }

  static LineType classify(String line) {
    final t = line.trim();
    if (t.isEmpty || t.startsWith('(') || t.startsWith(';') || t == '%') return LineType.comment;
    final words = GCodeParser.lex(t.toUpperCase()) ?? const [];
    final codes = words.where((w) => w.letter == 'G');
    // G28.2 and G38.2 have no whole number, so they are not motion here
    if (codes.any((w) => const {0, 1, 2, 3}.contains(w.code))) return LineType.motion;
    if (codes.isEmpty && words.any((w) => 'XYZ'.contains(w.letter))) return LineType.motion;
    return LineType.gcode;
  }

  /// Sends as much of the queue as the mill has room for.
  void _pump() {
    if (_pumping) return; // the loop below will see what was added
    _pumping = true;
    CoreError? abort;
    try {
      abort = _pumpQueue();
    } finally {
      _pumping = false;
    }
    if (abort != null) cancel(retractZ: false, reason: abort);
  }

  /// Returns the reason if the job has to be cancelled.
  CoreError? _pumpQueue() {
    while (isConnected && _disconnecting == null) {
      if (_streaming &&
          (_flags.interlock || _flags.estop || _flags.escRebooting || _flags.alarmed)) {
        return CoreError.safetyStop;
      }
      if (_queue.isEmpty) {
        if (_streaming) {
          _streaming = false;
          _armSilenceTimer();
          _requestTailStatus();
        }
        return null;
      }
      final (line, type) = _queue.first;
      switch (_flow.canSend(line, type)) {
        case Admission.send:
          _queue.removeFirst();
          _writeLine(line, type);
          if (_streaming) onStreamProgress?.call(++_jobLinesSent, _jobLines);
        case Admission.skip:
          _queue.removeFirst();
          if (_streaming) _jobLinesSent++;
          _log(line);
        case Admission.tooLong:
          return CoreError.unsupported('line exceeds RX buffer');
        case Admission.wait:
          _askForPlannerSpace(type);
          _pumpRetry ??= Timer(const Duration(milliseconds: 50), () {
            _pumpRetry = null;
            _pump();
          });
          return null;
      }
    }
    return null;
  }

  void _askForPlannerSpace(LineType type) {
    if (_isAvr || type == LineType.request) return;
    if (_flow.pendingBytes >= FlowController.pendingBytesMax - 16) return;
    final now = clock.now(), last = _lastQueueRequest;
    if (last != null && now.difference(last).inMilliseconds.abs() <= 400) return;
    _lastQueueRequest = now;
    _request('qr');
  }

  void _writeLine(String line, LineType type) {
    final payload = '$line\n';
    final session = _session;
    _port.write(
      payload,
      onFailed: () {
        if (session != _session) return;
        // Part of a line may have been sent; the next one would be glued to it.
        _log('write failed — aborting');
        cancel(retractZ: false, reason: CoreError.serial('partial write — link aborted'));
      },
    );
    _flow.didSend(payload, type);
    _log(line);
  }

  // A job whose lines are all sent completes once the mill reports that it has
  // stopped and then answers a marker, as in the vendor app. If the mill goes
  // quiet first the job fails: nobody knows whether it finished.

  /// Reports sent before the mill read the job's last line say nothing about
  /// that line's motion. Once every line is answered, ask for one report, so a
  /// job that causes no further reports still completes promptly.
  void _requestTailStatus() {
    if (!_draining || _tailStatusRequested || _flow.pendingBytes != 0) return;
    _tailStatusRequested = true;
    requestStatus();
  }

  void _sendCompletionMark() {
    if (_completionMark != null) return;
    final mark = _completionMark = '@mark:job${++_jobsMarked}';
    _writeLine('(MSG$mark)', LineType.gcode);
  }

  /// A mill set to a JSON verbosity below 2 answers the marker without its
  /// text. That is enough, because it is only sent after the mill has stopped.
  void _completeIfMarkAnswered(String? message) {
    final mark = _completionMark;
    if (mark == null || !_draining || _flags.alarmed) return;
    if (message != mark && _flow.pendingBytes != 0) return;
    final job = _job;
    _job = null;
    _completionMark = null;
    _silenceTimer?.cancel();
    _silenceTimer = null;
    job?.complete();
  }

  void _armSilenceTimer() {
    _silenceTimer?.cancel();
    _silenceTimer = Timer(
      reportSilenceLimit,
      () => _failJob(
        CoreError.unsupported(
          'the mill stopped reporting before the job was confirmed complete — check it',
        ),
      ),
    );
  }

  // ---- Receiving ---------------------------------------------------------

  void _handleLine(String line) {
    _log(line, received: true);
    final Object? decoded;
    try {
      decoded = jsonDecode(line);
    } on FormatException {
      return;
    }
    if (decoded is! Map<String, dynamic>) return;

    final response = decoded.object('r');
    if (response != null) {
      final footer = decoded['f'];
      var code = 0;
      if (footer is List && footer.length >= 3) {
        final version = jsonInteger(footer[0], 0, 100) ?? 1;
        if (version != 1) {
          _log('protocol footer mismatch: f[0]=$version (expected 1)', received: true);
        }
        code = jsonInteger(footer[1], 0, 255) ?? 0;
        _flow.processFooter(jsonInteger(footer[2], 0, 10000) ?? 0);
        if (_settingsLinesLeft > 0 && --_settingsLinesLeft == 0) {
          _settingsRead?.complete();
          _settingsRead = null;
        }
      }
      _processResponse(response, code);
      if (footer != null) _completeIfMarkAnswered(response.string('msg'));
    }
    final status = decoded.object('sr');
    if (status != null) _processStatus(status);
    final probe = decoded.object('prb');
    if (probe != null) _processProbe(probe);
    final queue = decoded.integer('qr', 0, 64);
    if (queue != null) _processQueueReport(queue);
    final exception = decoded.object('er');
    if (exception != null) {
      final code = exception.integer('st') ?? 0, message = exception.string('msg') ?? '';
      _log('ER $code $message', received: true);
      _processException(code, message);
    }
    _pump();
    _requestTailStatus();
  }

  void _processQueueReport(int available) {
    _flow.processQueueReport(available);
    _queueReports++;
    _lastQueueReport = available;
    // During a job this is only what happens to be free.
    if (_status.stat.isQuiescent &&
        _job == null &&
        _operation == _Operation.none &&
        _queue.isEmpty) {
      _plannerSize = math.max(_plannerSize, available);
    }
  }

  /// `{"er":{…}}`. After a hard alarm the firmware's main loop stops before it
  /// gets to status reports, so this line is the only notice there is.
  void _processException(int code, String message) {
    // STAT_LIMIT_SWITCH_HIT in TinyG (AVR) and g2 (ARM)
    if (code == (_isAvr ? 76 : 204)) {
      _millShutDown('$message ($code)');
      return;
    }
    // Other codes range from a harmless report to a shutdown. A mill that is
    // still running answers a status request; one that shut down can't.
    final before = _statusReports, session = _session;
    requestStatus();
    Timer(const Duration(milliseconds: 1500), () {
      if (session != _session || !isConnected) return;
      if (_statusReports == before && !_flags.alarmed) {
        _millShutDown('$message ($code), and no status since');
      }
    });
  }

  void _millShutDown(String reason) {
    onEvent?.call('Mill shut down: $reason. Restart the mill and home it again.');
    _processStatus({'stat': CombinedState.shutdown.index});
  }

  void _processResponse(Map<String, dynamic> r, int code) {
    final status = r.object('sr');
    if (status != null) _processStatus(status);

    final build = r.object('sys')?.number('fb');
    if (build != null && build > 0 && build < 10000) {
      _firmwareVersion = build;
      if (!_identityConfirmed) {
        _identityConfirmed = true;
        _log('firmware identity: fb $build', received: true);
        if (_initPhase == _InitPhase.awaitingIdentity) {
          _runConfigurationCascade();
          return; // this answer is not one of the cascade's
        }
      }
    }
    final switches = r.object('ss');
    if (!_isAvr && switches != null) {
      _reportedHardware = HardwareVersion.fromSwitches(switches) ?? _reportedHardware;
    }
    for (final axis in MillAxis.values) {
      _readTravel(axis, r.object(axis.name));
    }
    final free = r.integer('rx', 0, 4096);
    if (free != null) _flow.processRxReport(free);
    _toolOffset = r.object('g55')?.number('c') ?? _toolOffset;
    _readToolUuid(r);

    // The pump asks for `qr` as well, so its answers are not counted.
    if (_initPhase == _InitPhase.runningCascade &&
        _pendingInitLines > 0 &&
        !(r.containsKey('qr') && r.length <= 2) &&
        --_pendingInitLines == 0) {
      _finishInit(failed: false);
    }
    final queue = r.integer('qr', 0, 64);
    if (queue != null) _processQueueReport(queue);

    // 2 to 6 are harmless; 3 is also "nothing to do", for comments.
    final fatal = code == 1 || code >= 9;
    if (fatal && (_job != null || _probe != null)) {
      cancel(retractZ: false, reason: CoreError.safetyStop);
    }
  }

  void _readTravel(MillAxis axis, Map<String, dynamic>? settings) {
    if (settings == null) return;
    // older builds call them min and max
    var low = settings.number('tn') ?? settings.number('min');
    final high = settings.number('tm') ?? settings.number('max');
    if (low == null || high == null || high <= low || low.abs() > 500 || high.abs() > 500) return;
    if (axis == MillAxis.z && _isAvr) low = math.max(low, _v1LowestZ);
    Vec3 put(Vec3 v, double value) => switch (axis) {
      MillAxis.x => Vec3(value, v.y, v.z),
      MillAxis.y => Vec3(v.x, value, v.z),
      MillAxis.z => Vec3(v.x, v.y, value),
    };
    _limits = MachineLimits(min: put(_limits.min, low), max: put(_limits.max, high));
    _limitAxesSeen.add(axis);
  }

  /// The firmware keeps the tool's UUID as four 32-bit words in float settings.
  void _readToolUuid(Map<String, dynamic> r) {
    final words = <String>[];
    for (final key in const ['jida', 'jidb', 'jidc', 'jidd']) {
      final value = r.number(key);
      if (value == null) return;
      final bits = ByteData(4)..setFloat32(0, value);
      if (!bits.getFloat32(0).isFinite) return;
      words.add(bits.getUint32(0).toRadixString(16));
    }
    _cachedToolUuid = words.join('-');
  }

  void _processStatus(Map<String, dynamic> sr) {
    _statusReports++;
    final before = _flags;
    final status = _status = _status.merge(sr);
    final wasStreaming = _streaming;
    // Anything a safety stop has to end, a spindle started by hand included.
    final active =
        _job != null ||
        _operation != _Operation.none ||
        (status.spindleRunning ?? false) ||
        !before.idle ||
        status.stat.isMoving;

    var flags = before;
    var tripped = false;
    final stat = sr.integer('stat', 0, 255);
    if (stat != null) {
      final state = CombinedState.fromValue(stat);
      flags = flags.copyWith(idle: state.isQuiescent, alarmed: state.isAlarm);
      if (state.isAlarm && !before.alarmed) tripped = true;
    }
    final home = sr.number('home');
    if (home != null) {
      // Home bits survive alarms, e-stops and halts, so they can't undo one.
      // While homing, _followHoming decides.
      flags = flags.copyWith(
        homed: home != 0 && !_mustRehome && !flags.alarmed && _homingStarted == null,
      );
    }
    final cover = sr.number('ilck');
    if (cover != null) {
      flags = flags.copyWith(interlock: cover != 0);
      if (cover != 0 && !before.interlock) tripped = true;
    }
    final safe = sr.integer('safe');
    if (safe != null) {
      final open = safe & 0x1 != 0, escFault = safe & 0xE != 0;
      flags = flags.copyWith(interlock: open, escRebooting: escFault);
      if ((open || escFault) && !before.interlock && !before.escRebooting) tripped = true;
    }
    if (sr.number('ilck') != null || safe != null || sr.integer('estp', 0, 7) != null) {
      _safetyTelemetrySeen = true;
    }
    if (tripped) flags = flags.copyWith(homed: false);
    _flags = flags;
    onStatus?.call(status);
    if (flags != before) onFlagsChanged?.call(flags);

    if (tripped) {
      _requireRehome();
      if (_homingStarted != null) _log('homing aborted — clear the cause and re-home');
      if (active) cancel(retractZ: false, reason: CoreError.safetyStop);
    }
    _followHoming(status);
    _followJog();

    final estop = sr.integer('estp', 0, 7);
    if (estop != null) _processEstop(estop);
    if (sr.containsKey('estpc')) requestStatus();

    if (_draining && !wasStreaming) {
      // Unanswered lines may still start a move: this report is too old.
      if (_flow.pendingBytes == 0 && !status.stat.isMoving && !status.stat.isAlarm) {
        _sendCompletionMark();
      } else {
        _armSilenceTimer();
      }
    }
  }

  /// Homing is over when the mill was seen to start it and then to stop with
  /// home set. Judged by the mill's own `home`: the homed flag is held back by
  /// the very latch this cycle is here to clear.
  void _followHoming(StatusReport status) {
    if (_homingStarted == null) return;
    if (status.stat == CombinedState.homing || status.raw['home'] == 0) _homingStarted = true;
    if (_homingStarted != true || (status.raw['home'] ?? 0) == 0 || !status.stat.isQuiescent) {
      return;
    }
    _homingStarted = null;
    _rehomeRequired.remove(_rehomeKey);
    _releaseOperation();
    _updateFlags(_flags.copyWith(homed: true));
    _homing?.complete();
    _homing = null;
  }

  /// A jog is over when it was seen to move and then to stop.
  void _followJog() {
    if (_operation != _Operation.jogging) return;
    if (!_flags.idle) _sawMotion = true;
    if (_sawMotion && _flags.idle) _releaseOperation();
  }

  void _processEstop(int estop) {
    if (estop == 0) {
      if (_estopWasActive) _sendRaw('M30\n');
    } else {
      if (!_estopWasActive) {
        final wasInitializing = _flags.initializing;
        _failAllPending(CoreError.safetyStop);
        _queue.clear();
        _jogStopEpoch++;
        _port.flushInput();
        _sendRaw('M5\n'); // the e-stop does not stop the spindle by itself
        _flow.clear();
        if (_isAvr) _request('rx');
        _requireRehome();
        if (wasInitializing) _machineInit();
      }
      if (estop & 0x2 != 0) {
        // not acknowledged yet
        _sendRaw('{"estpc":""}\n');
        requestStatus();
      }
    }
    _estopWasActive = estop != 0;
    _updateFlags(_flags.copyWith(estop: estop != 0));
  }

  // ---- Probing -----------------------------------------------------------

  /// Lowers the tool from [startZ] by [distance] until it touches, and returns
  /// the height in machine coordinates. A V1 probes a second time, slowly.
  Future<double> probeZ({
    required double startZ,
    double distance = -100,
    double speed = 100,
  }) async {
    if (!isConnected) throw CoreError.machineNotConnected;
    if (!startZ.isFinite || !distance.isFinite || !speed.isFinite) {
      throw CoreError.unsupported('non-finite probe parameter');
    }
    if (!limitsValid) throw CoreError.unsupported('machine travel limits not loaded');
    if (startZ < _limits.min.z || startZ > _limits.max.z) {
      throw CoreError.unsupported('startZ $startZ outside Z travel');
    }
    if (distance >= 0 || speed < 10 || speed > 200) {
      throw CoreError.unsupported('probe distance must be negative; speed 10–200 mm/min');
    }
    if (startZ + distance < _limits.min.z) {
      throw CoreError.unsupported('probe would travel beyond Z soft limit');
    }
    final travel = distance.abs() / speed * 60;
    final timeout = math.max(15.0, travel + 15);
    _beginOperation(_Operation.probing, _seconds(timeout + 20));

    final probe = _probe = Completer<double>();
    _probeStartHeight = startZ;
    _slowProbeStarted = false;
    _probeEpoch++;
    _haltEpoch++;
    _armProbeTimer(_seconds(timeout));
    // No retract here: from a contact near the top it would leave the travel.
    _enqueueGCode([
      'G21 G90',
      'M5', // never probe with a spinning tool
      'G53 G0 Z${startZ.toStringAsFixed(3)}',
      ...NcTemplates.probeCycleStart('z', distance, speed),
      'G90',
      'G21',
    ]);
    return probe.future;
  }

  void _armProbeTimer(Duration timeout) {
    _probeTimer?.cancel();
    _probeTimer = Timer(timeout, () {
      if (_probe == null) return;
      // It may still be on its way down.
      cancel(retractZ: false, reason: CoreError.unsupported('probe timed out — no prb report'));
    });
  }

  /// On a V1 the first contact only finds the surface. Like the vendor app,
  /// back off 0.8 mm and touch it again slowly; that second result counts.
  /// Returns false when `prb` is already the result to report.
  bool _startSlowProbe(int contact, double? z) {
    if (!_isAvr || _slowProbeStarted || contact == 0 || z == null) return false;
    if (z < _limits.min.z || z > _limits.max.z) return false;
    _slowProbeStarted = true;
    const retract = 0.8, speed = 20.0;
    final top = math.min(_limits.max.z, z + retract), bottom = math.max(_limits.min.z, z - retract);
    if (top <= bottom) return false;
    _armOperationTimer(const Duration(seconds: 40));
    _armProbeTimer(const Duration(seconds: 20));
    _enqueueGCode([
      'G21 G90',
      'G53 G0 Z${top.toStringAsFixed(3)}',
      ...NcTemplates.probeCycleStart('z', bottom - top, speed),
      'G90',
    ]);
    return true;
  }

  void _processProbe(Map<String, dynamic> prb) {
    if (_probe == null || _probeSettling) return;
    // g2core puts the position in "c", TinyG doesn't. e != 0 means contact.
    final z = (prb.object('c') ?? prb).number('z');
    final contact = prb.integer('e') ?? 0;
    if (_startSlowProbe(contact, z)) return;
    _probeTimer?.cancel();
    _probeTimer = null;

    double? touched;
    var failure = 'probe failed (no contact)';
    if (contact != 0) {
      if (z != null && z >= _limits.min.z - 1 && z <= _limits.max.z + 1) {
        touched = z;
      } else {
        failure = 'probe report outside Z envelope (z=${z ?? '?'}) — refused';
      }
    }
    // Always within the travel: a garbled height must not send the tool down.
    final retract = touched == null
        ? _probeStartHeight
        : (touched + 2).clamp(_limits.min.z, _limits.max.z);
    _probeSettling = true;
    _enqueueGCode(['G21 G90', 'G53 G0 Z${retract.toStringAsFixed(3)}', ..._refreshLines]);
    unawaited(_settleProbe(touched, failure));
  }

  /// Holds the result back until the retract is done: the operator may jog or
  /// set an origin as soon as the probe is over.
  Future<void> _settleProbe(double? touched, String failure) async {
    final epoch = _probeEpoch, reportsBefore = _statusReports;
    var settled = false;
    for (var i = 0; i < 300 && !settled; i++) {
      await _pause(100);
      if (epoch != _probeEpoch) return; // cancelled, and already answered
      settled =
          _queue.isEmpty &&
          _flow.pendingBytes == 0 &&
          _statusReports > reportsBefore &&
          !_status.stat.isMoving;
    }
    final probe = _probe;
    _probe = null;
    _probeSettling = false;
    _releaseOperation();
    if (touched == null) {
      _fail(probe, CoreError.unsupported(failure));
    } else if (settled) {
      probe?.complete(touched);
    } else {
      enqueue([('G21 G90', LineType.gcode)]);
      _fail(probe, CoreError.unsupported('probe aborted before settling — absolute mode restored'));
    }
  }

  // ---- Commands ----------------------------------------------------------

  void requestStatus() => _request('sr');

  /// ARM firmware answers `rx` with an error, which would end a job.
  List<String> get _refreshLines => [
    for (final l in NcTemplates.refreshStatus)
      if (_isAvr || !l.contains('rx')) l,
  ];

  void refreshStatus() => enqueue([for (final l in _refreshLines) (l, LineType.request)]);

  /// Completes once the mill has reported its settings. Start-up asks for them
  /// anyway, so then this only waits for it.
  Future<void> readSettings() {
    final reading = _settingsRead;
    if (reading != null) return reading.future;
    final done = _settingsRead = Completer<void>();
    if (_initPhase != _InitPhase.runningCascade && _initPhase != _InitPhase.awaitingIdentity) {
      final lines = NcTemplates.requestSettings;
      _settingsLinesLeft = lines.length;
      enqueue([for (final l in lines) (l, LineType.request)]);
    }
    return done.future;
  }

  /// Feedhold.
  void pause() {
    _jogStopEpoch++;
    _sendRaw('!\n');
  }

  /// Leaves a feedhold, unless that would move into whatever caused it.
  void resume() {
    if (!isConnected ||
        _flags.estop ||
        _flags.interlock ||
        _flags.escRebooting ||
        _flags.alarmed ||
        _status.stat != CombinedState.hold) {
      _log('resume refused (safety gate: hold/estop/interlock/alarm)');
      return;
    }
    _sendRaw('~\n');
  }

  void clearAlarm() {
    if (!_flags.connected) throw CoreError.machineNotConnected;
    if (!_flags.alarmed) throw CoreError.unsupported('no alarm latched');
    if (_flags.interlock) throw CoreError.interlockOpen;
    if (_flags.estop) throw CoreError.estopActive;
    _sendRaw('{"clear":null}\n');
    // An alarmed mill refuses G-code, including the M30 the halt sent.
    if (!_isAvr) _programEndOwed = true;
    _requireRehome();
    refreshStatus();
  }

  void _checkUsable(double? value, String what) {
    if (value != null && (!value.isFinite || value.abs() > 1e6)) {
      throw CoreError.unsupported('$what is not a usable number');
    }
  }

  /// Sets the origin of coordinate system [coord] (1 to 6 for G54 to G59) to a
  /// place in machine coordinates. Axes left out keep theirs.
  void setWorkOrigin(int coord, {double? x, double? y, double? z}) {
    if (coord < 1 || coord > 6) throw CoreError.unsupported('coordinate system $coord');
    for (final value in [x, y, z]) {
      _checkUsable(value, 'work origin');
    }
    enqueue([
      for (final l in ['G21 G90', ...NcTemplates.setWorkOrigin(coord, x: x, y: y, z: z)])
        (l, LineType.gcode),
    ]);
  }

  void setToolOffset(double offset) {
    _checkUsable(offset, 'tool offset');
    enqueue([for (final l in NcTemplates.setCachedToolOffset(offset)) (l, LineType.gcode)]);
  }

  void spindleOn(int rpm) {
    _checkSafeToMove();
    if (rpm <= 0 || rpm > maxRpm) {
      throw CoreError.unsupported('RPM $rpm outside 1…$maxRpm for this machine');
    }
    _haltEpoch++;
    enqueue([('G21', LineType.gcode), ('M3 S$rpm', LineType.gcode)]);
  }

  /// Stops the spindle, and the job if one is running: M5 alone would leave the
  /// moves going and drag a stopped tool through the stock.
  void spindleOff() {
    if (_job != null) {
      cancel(retractZ: true, reason: CoreError.operatorStop);
    } else {
      _sendRaw('M5\n');
    }
  }

  /// Jogs to [target] in machine coordinates, or as far as the axis goes.
  void jog(MillAxis axis, double target) {
    if (!target.isFinite) throw CoreError.unsupported('non-finite jog target');
    final following = _operation == _Operation.jogging;
    _beginOperation(_Operation.jogging, const Duration(seconds: 5));
    _jogStopEpoch++; // the end of an earlier jog must not stop this one
    final to = target.clamp(axis.of(_limits.min), axis.of(_limits.max));
    // While another jog is still moving, the position says nothing.
    if (!following && (to - axis.of(_status.mpos)).abs() < 1e-4) {
      // Nothing would move, so nothing would end the jog either.
      _releaseOperation();
      _log('jog ${axis.name} is already at target — no move sent');
      return;
    }
    enqueue([
      ('G21 G90', LineType.gcode),
      for (final l in NcTemplates.jog(axis.name, to)) (l, LineType.motion),
    ]);
  }

  void jogBy(MillAxis axis, double delta) => jog(axis, axis.of(_status.mpos) + delta);

  /// Runs the homing cycle. Fails if it is refused or does not finish.
  Future<void> home() async {
    // The one operation that does not need a homed mill.
    _beginOperation(_Operation.homing, const Duration(seconds: 90), requireHomed: false);
    _updateFlags(_flags.copyWith(homed: false));
    _homingStarted = false;
    final homing = _homing = Completer<void>();
    _haltEpoch++;
    final high = _limits.max, low = _limits.min;
    _enqueueGCode([
      'M5',
      '(homing)',
      'M30', // resets the modes, so G21 G90 must follow it
      'G21 G90',
      'G28.3 X${(high.x + 1).toStringAsFixed(3)} Y${(high.y + 1).toStringAsFixed(3)}'
          ' Z${(low.z - 1).toStringAsFixed(3)}',
      'G28.2 Z0X0Y0',
      'M5',
      ..._refreshLines,
    ]);
    return homing.future;
  }

  // ---- Permission to move ------------------------------------------------

  void _checkSafeToMove({bool requireHomed = true, bool jogging = false}) {
    if (!_flags.connected || _disconnecting != null) throw CoreError.machineNotConnected;
    if (_flags.estop || _flags.escRebooting) throw CoreError.estopActive;
    if (_flags.interlock) throw CoreError.interlockOpen;
    if (_flags.initializing) throw CoreError.unsupported('machine is initializing');
    if (_initPhase == _InitPhase.failed) {
      throw CoreError.unsupported('machine identity not confirmed');
    }
    // Only type 2 reports its cover and e-stop. For the others the app makes
    // the operator confirm that there is no such protection.
    if (machine.type == TinyGType.armOpenMoko && !_safetyTelemetrySeen) {
      throw CoreError.unsupported('no safety telemetry (ilck/safe/estp) seen — refusing motion');
    }
    if (_flags.alarmed) throw CoreError.unsupported('machine is in alarm');
    if (requireHomed && !_flags.homed) throw CoreError.notHomed;
    if (!_flags.idle) throw CoreError.unsupported('machine is moving — wait for idle');
    if (!limitsValid) throw CoreError.unsupported('machine travel limits not loaded yet');
    if (_job != null) throw CoreError.unsupported('a job is running');
    // Jogs may follow each other; a second probe would queue behind the first.
    if (_operation != _Operation.none && !(jogging && _operation == _Operation.jogging)) {
      throw CoreError.unsupported('operation ${_operation.name} is active');
    }
  }

  void _beginOperation(_Operation operation, Duration timeout, {bool requireHomed = true}) {
    _checkSafeToMove(requireHomed: requireHomed, jogging: operation == _Operation.jogging);
    _operation = operation;
    _sawMotion = false;
    _armOperationTimer(timeout);
  }

  /// A claim can't outlive this, even if the report that would end it is lost.
  void _armOperationTimer(Duration timeout) {
    _operationTimer?.cancel();
    _operationTimer = Timer(timeout, () {
      _log('operation ${_operation.name} expired after ${timeout.inSeconds}s — released');
      _releaseOperation();
      _endHoming(CoreError.unsupported('homing did not finish'));
    });
  }

  void _releaseOperation() {
    _operation = _Operation.none;
    _sawMotion = false;
    _operationTimer?.cancel();
    _operationTimer = null;
  }

  // ---- Stopping ----------------------------------------------------------

  /// Stops axes and spindle, ends the job, and then retracts Z if asked to and
  /// if that is safe by then. After a safety stop the mill must be homed again.
  void cancel({bool retractZ = true, CoreError reason = CoreError.estopActive}) {
    if (_disconnecting != null) {
      // That stops the mill already.
      if (reason.isSafetyStop) _requireRehome();
      return;
    }
    _jogStopEpoch++;
    final epoch = ++_haltEpoch;
    // At once, before anything that could be delayed or replaced.
    _sendRaw('!\n');
    _failAllPending(reason);
    _queue.clear();
    _flow
      ..clear()
      ..killFlag = false;
    if (_isAvr) _request('rx');
    if (reason.isSafetyStop) _requireRehome();
    unawaited(_halt(epoch, retractZ && !reason.isSafetyStop));
  }

  Future<void> _halt(int epoch, bool retractZ) async {
    bool current() => isConnected && epoch == _haltEpoch;
    final stopped = await _stopMotionAndSpindle(
      current,
      settle: const Duration(milliseconds: 2500),
      holdPolls: 10,
      queuePolls: 6,
      feedholdSent: true,
    );
    if (!stopped) return;
    // The flush threw away the job's own G90. In G91 the retract would be
    // relative. Raw, because a failing link would lead back to cancel().
    _sendRaw('G21 G90\n');
    // The report that the hold has ended may still be on its way.
    for (var i = 0; retractZ && i < 10 && _status.stat.isMoving; i++) {
      requestStatus();
      await _pause(100);
      if (!current()) return;
    }
    if (retractZ &&
        _flags.homed &&
        !_flags.estop &&
        !_flags.interlock &&
        !_flags.escRebooting &&
        !_flags.alarmed &&
        !_flags.initializing &&
        !_status.stat.isMoving) {
      _sendRaw('G53 G0 Z0\n');
    }
    requestStatus();
  }

  /// The halt sequence. The order matters:
  ///
  ///  1. `!` and wait until the axes have stopped
  ///  2. flush the planner. An M5 sent earlier would be flushed with it.
  ///  3. leave the hold with `~`, but only once the mill itself has said that
  ///     its planner is empty: otherwise the job would go on
  ///  4. M5. In a hold it would never run.
  ///
  /// Returns false when [current] has turned false.
  Future<bool> _stopMotionAndSpindle(
    bool Function() current, {
    required Duration settle,
    required int holdPolls,
    required int queuePolls,
    bool feedholdSent = false,
  }) async {
    if (!feedholdSent) _sendRaw('!\n');
    await settleForHalt(settle);
    if (!current()) return false;
    _flushPlanner();
    requestStatus();
    await _pause(150);

    for (var i = 0; i < holdPolls; i++) {
      if (!current()) return false;
      if (_status.stat == CombinedState.hold || !_status.stat.isMoving) break;
      await _pause(100);
    }
    if (!current()) return false;
    if (_status.stat == CombinedState.hold) {
      if (await _plannerConfirmedEmpty(current, queuePolls)) {
        _sendRaw('~\n');
      } else if (current()) {
        _log(
          'planner not confirmed empty — machine stays in Hold; '
          'make sure it is safe, then Resume and check the spindle',
        );
      }
    }
    if (!current()) return false;

    _sendOwedProgramEnd();
    _sendRaw('M5\n');
    if (_isAvr) _request('rx');
    for (var i = 0; i < 3 && !_spindleConfirmedOff; i++) {
      _sendRaw('M5\n');
      requestStatus();
      await _pause(300);
      if (!current()) return false;
    }
    if (!_spindleConfirmedOff) _log('halt: the spindle is not confirmed off — check it');
    return true;
  }

  /// Asks for a new queue report. What the host counted itself is no proof.
  Future<bool> _plannerConfirmedEmpty(bool Function() current, int polls) async {
    final before = _queueReports;
    _flow.lineCredits = 0;
    for (var i = 0; i < polls; i++) {
      _request('qr');
      await _pause(150);
      if (!current()) return false;
      if (_queueReports > before && _lastQueueReport >= _emptyPlanner) return true;
    }
    return false;
  }

  /// Waits until the mill is in hold or at rest. Returns false if it is not by
  /// the end of [timeout].
  Future<bool> settleForHalt(Duration timeout) async {
    final deadline = clock.now().add(timeout);
    while (clock.now().isBefore(deadline)) {
      if (!isConnected) return false;
      final stat = _status.stat;
      if (stat == CombinedState.hold || (!stat.isMoving && stat != CombinedState.initializing)) {
        return true;
      }
      await _pause(50);
    }
    _log('halt settle timeout — going on without confirmation that the axes stopped');
    return false;
  }

  /// A mill that reports nothing about its spindle can't confirm this.
  bool get _spindleConfirmedOff => _status.spindleRunning == false;

  /// For when the computer is about to sleep and take the USB port with it:
  /// the halt sequence, with waits short enough to finish in time.
  Future<void> emergencyHalt() async {
    _jogStopEpoch++;
    final epoch = ++_haltEpoch;
    _failAllPending(CoreError.safetyStop);
    _queue.clear();
    _requireRehome();
    bool current() => isConnected && epoch == _haltEpoch;

    _sendRaw('!\n');
    await settleForHalt(const Duration(seconds: 1));
    if (!current()) return;
    _flushPlanner();
    await _pause(100);
    if (!current()) return;
    if (await _plannerConfirmedEmpty(current, 2)) _sendRaw('~\n');
    if (!current()) return;
    _sendOwedProgramEnd();
    _sendRaw('M5\n');
    await _pause(100);
    if (!current()) return;
    _sendRaw('M5\n');
    _flow.clear();
    if (_isAvr) _request('rx');
  }

  /// Ends a jog early: feedhold, flush, and out of the hold again.
  void stopJogNow() {
    final epoch = ++_jogStopEpoch;
    _sendRaw('!\n');
    unawaited(_finishJogStop(epoch));
  }

  Future<void> _finishJogStop(int epoch) async {
    bool current() => isConnected && epoch == _jogStopEpoch;
    await _pause(200);
    if (!current()) return;
    _flushPlanner();
    if (_isAvr) _request('rx');
    for (var i = 0; i < 10 && _status.stat != CombinedState.hold; i++) {
      if (!_status.stat.isMoving) break;
      await _pause(100);
      if (!current()) return;
    }
    if (_status.stat == CombinedState.hold) {
      final empty = await _plannerConfirmedEmpty(current, 4);
      if (!current()) return;
      if (empty) {
        resume();
      } else {
        _log('jog stop: planner not confirmed empty — machine stays in Hold');
      }
    }
    _releaseOperation();
    refreshStatus();
  }

  void _flushPlanner() {
    if (_isAvr) {
      _sendRaw('{"qf":""}\n');
    } else {
      _programEndOwed = true;
      _sendRaw('%\n');
    }
  }

  /// Sends the M30 a flush made necessary, so the raw lines after it run. Only
  /// once the flush has landed: it discards unread input.
  void _sendOwedProgramEnd() {
    if (_programEndOwed) _sendRaw('M30\n');
    _programEndOwed = false;
  }

  // ---- Writing outside the queue -----------------------------------------

  void _sendRaw(String payload) {
    void failed() => _log('raw write failed (link down?): ${payload.trim()}');
    if (!_port.write(payload, onFailed: failed)) return failed();
    _flow.didSend(payload, LineType.raw);
    _log(payload.trim());
  }

  void _request(String name) {
    final payload = '{"$name":""}\r';
    void failed() => _log('write failed for request $name — link may be down');
    if (!_port.write(payload, onFailed: failed)) return failed();
    _flow.didSend(payload, LineType.request);
    _log(payload.trim());
  }
}
