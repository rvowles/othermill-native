import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';
import 'dart:math' as math;

import 'package:flutter/foundation.dart';
import 'package:othermill_core/othermill_core.dart';
import 'package:path/path.dart' as p;

import 'pcb2gcode.dart';

class LogLine {
  final String text;
  final bool received;
  const LogLine(this.text, this.received);

  bool get isError =>
      text.startsWith('ER ') || ['error', 'failed', 'refused', 'blocked'].any(text.contains);
}

/// The state of the app, and everything the buttons do.
///
/// What the mill is doing is always read from the controller, never kept here a
/// second time.
class AppModel extends ChangeNotifier {
  static const maxFileSize = 50000000;
  static const _maxLogLines = 800;

  final List<DiscoveredMachine> Function() _findMachines;
  final SerialTransport Function(DiscoveredMachine) _portFor;
  final _awake = KeepAwake();
  final library = ToolLibrary();

  AppModel({
    List<DiscoveredMachine> Function()? findMachines,
    SerialTransport Function(DiscoveredMachine)? portFor,
  }) : _findMachines = findMachines ?? MachineDiscovery.machines,
       _portFor = portFor ?? ((m) => NativeSerialPort(m.controlPort)) {
    refreshMachines();
  }

  // ---- The connection ----------------------------------------------------

  List<DiscoveredMachine> machines = [];
  DiscoveredMachine? _selected;
  DiscoveredMachine? get selectedMachine => _selected;
  set selectedMachine(DiscoveredMachine? machine) {
    _selected = machine;
    notifyListeners();
  }

  /// Null while disconnected, so nothing of an earlier session can be shown.
  MachineController? _mill;
  bool _disconnecting = false;
  bool get disconnecting => _disconnecting;

  bool get connected => _mill?.flags.connected ?? false;
  bool get connecting => _mill != null && !connected && !_disconnecting;
  MachineFlags get flags => _mill?.flags ?? const MachineFlags();
  StatusReport get status => _mill?.status ?? const StatusReport();
  MachineLimits get limits => _mill?.limits ?? const MachineLimits();
  double get firmwareVersion => _mill?.firmwareVersion ?? 0;
  bool get streaming => _mill?.isRunningJob ?? false;
  bool get probing => _mill?.isProbing ?? false;

  final logLines = <LogLine>[];
  void log(String line, {bool received = false}) {
    logLines.add(LogLine(line, received));
    if (logLines.length > _maxLogLines) logLines.removeRange(0, logLines.length - _maxLogLines);
    notifyListeners();
  }

  void clearLog() {
    logLines.clear();
    notifyListeners();
  }

  void refreshMachines() {
    machines = _findMachines();
    if (_mill == null && !machines.contains(_selected)) _selected = machines.firstOrNull;
    final selected = _selected;
    if (selected != null && !machines.contains(selected)) machines = [selected, ...machines];
    if (machines.isEmpty && MachineDiscovery.millInUpdateMode()) {
      log(
        'A mill is connected, but it waits for a firmware update. Turn it off and on, or finish '
        'the update with the vendor software.',
      );
    }
    notifyListeners();
  }

  Future<void> connect() async {
    final machine = _selected;
    if (machine == null || _mill != null) return;
    final mill = _mill = MachineController(machine, _portFor(machine));
    mill
      ..onLog = ((line, received) => log(line, received: received))
      ..onEvent = log
      ..onFlagsChanged = ((_) => _millChanged())
      ..onStatus = ((_) => _millChanged())
      ..onStreamProgress = ((sent, total) {
        progress = (sent, total);
        notifyListeners();
      })
      ..onDisconnected = ((reason) {
        _forgetMill();
        log('-- disconnected: $reason --');
      });
    log('-- connecting to ${machine.controlPort} (${machine.type.label}) --');
    if (!await mill.connect() && _mill == mill) {
      _forgetMill();
      log('connection failed');
      return;
    }
    _limitSpindleSpeed();
  }

  /// Stops the mill and closes the port.
  Future<void> disconnect() async {
    final mill = _mill;
    if (mill == null) return;
    _disconnecting = true;
    continuousJogActive = false;
    notifyListeners();
    await mill.disconnect();
    if (_mill != mill) return;
    _forgetMill();
    log('-- disconnected --');
  }

  void _forgetMill() {
    _mill = null;
    _disconnecting = false;
    _missingTelemetryAccepted = false;
    _spindleCommanded = false;
    continuousJogActive = false;
    lastProbeZ = null;
    _millChanged();
  }

  void _millChanged() {
    if (!flags.homed) lastProbeZ = null; // heights mean nothing without homing
    if (flags.interlock || flags.estop) _spindleCommanded = false;
    _limitSpindleSpeed();
    if (active) {
      unawaited(_keepAwake());
    } else {
      _awake.disable();
      _warnedAboutSleep = false;
    }
    notifyListeners();
  }

  bool _warnedAboutSleep = false;
  Future<void> _keepAwake() async {
    if (await _awake.enable() || _warnedAboutSleep) return;
    _warnedAboutSleep = true;
    log(
      'This computer can not be kept awake. Make sure that it does not go to sleep during a job.',
    );
  }

  /// The mill is doing something that must be stopped before the app ends.
  bool get active =>
      connected && (streaming || probing || spindleRunning || !flags.idle || continuousJogActive);

  /// The computer is about to sleep: stop the mill while USB still works.
  Future<void> haltBeforeSleep() async {
    if (!active) return;
    log('-- the computer goes to sleep: stopping the mill --');
    continuousJogActive = false;
    _spindleCommanded = false;
    await _mill?.emergencyHalt();
  }

  // ---- Permission to move ------------------------------------------------

  /// A V1 reports neither its cover nor its e-stop. It may only move once the
  /// operator has accepted that, for this connection.
  bool get coverTelemetryAvailable => _mill?.safetyTelemetrySeen ?? false;
  bool _missingTelemetryAccepted = false;
  bool get telemetryAccepted => coverTelemetryAvailable || _missingTelemetryAccepted;

  /// Type 2 mills do report them. One that doesn't is faulty, not a V1.
  bool get canAcceptMissingTelemetry =>
      connected &&
      !flags.initializing &&
      !telemetryAccepted &&
      _mill?.machine.type == TinyGType.avrFtdi;

  void acceptMissingTelemetry() {
    _missingTelemetryAccepted = true;
    notifyListeners();
  }

  bool get motionAllowed =>
      flags.safeToMove && telemetryAccepted && !streaming && !probing && !_disconnecting;

  bool get homingAllowed =>
      flags.copyWith(homed: true).safeToMove && telemetryAccepted && !_disconnecting;

  String? get motionLockReason {
    final f = flags;
    if (_disconnecting) return 'Stopping the mill…';
    if (!connected) return 'Connect your Othermill via USB to begin.';
    if (f.estop) return 'Emergency stop is active. Twist the red button to release it.';
    if (f.alarmed) return 'The mill is in alarm or has shut down. Clear the alarm, then home it.';
    if (f.interlock) return 'The safety cover is open. Close it to use the axes and the spindle.';
    if (f.escRebooting) return 'The spindle controller is starting. Wait a moment.';
    if (f.initializing) return 'Reading the settings of the mill…';
    if (_mill!.startupFailed) return 'This device did not identify itself as a mill.';
    if (!telemetryAccepted) {
      return 'This mill does not report its cover or its e-stop. '
          '${canAcceptMissingTelemetry ? 'Accept that to enable motion.' : 'It can not be moved.'}';
    }
    if (!f.homed) return 'The mill is not homed. Home the axes before jogging or cutting.';
    return null;
  }

  /// Runs a command that the controller may refuse.
  bool _try(String what, void Function(MachineController mill) command) {
    final mill = _mill;
    if (mill == null) return false;
    try {
      command(mill);
      return true;
    } on CoreError catch (e) {
      log('$what blocked: $e');
      return false;
    } finally {
      _millChanged();
    }
  }

  // ---- Work origin -------------------------------------------------------

  /// 1 to 6 for G54 to G59. The vendor uses G55 when the mill is in G53.
  int get activeCoordSystem =>
      status.coordSystem >= 1 && status.coordSystem <= 6 ? status.coordSystem : 2;

  bool get canSetOrigin => motionAllowed;

  void zero(Set<MillAxis> axes) {
    final at = status.mpos;
    _setOrigin({for (final axis in axes) axis: axis.of(at)});
  }

  void zeroZAtProbe() {
    final z = lastProbeZ;
    if (z != null) _setOrigin({MillAxis.z: z});
  }

  void _setOrigin(Map<MillAxis, double> at) {
    if (!canSetOrigin) return;
    _try('setting the origin', (mill) {
      mill.setWorkOrigin(
        activeCoordSystem,
        x: at[MillAxis.x],
        y: at[MillAxis.y],
        z: at[MillAxis.z],
      );
      mill.refreshStatus();
    });
  }

  // ---- Jogging -----------------------------------------------------------

  double jogStep = 1;
  void setJogStep(double step) {
    jogStep = step;
    notifyListeners();
  }

  bool continuousJogMode = false;
  void setContinuousJogMode(bool on) {
    if (!on) stopJog();
    continuousJogMode = on;
    notifyListeners();
  }

  /// A continuous jog runs, and its button is held down.
  bool continuousJogActive = false;

  bool get jogButtonsEnabled =>
      motionAllowed ||
      (continuousJogActive && flags.copyWith(idle: true).safeToMove && !_disconnecting);

  void pressJog(MillAxis axis, int direction) {
    if (!motionAllowed) return;
    final target = !continuousJogMode
        ? axis.of(status.mpos) + direction * jogStep
        : axis.of(direction > 0 ? limits.max : limits.min);
    if (_try('jog', (mill) => mill.jog(axis, target)) && continuousJogMode) {
      continuousJogActive = true;
      _millChanged();
    }
  }

  /// The button was released, or the window lost the focus. Never stops
  /// anything but a continuous jog.
  void stopJog() {
    if (!continuousJogActive) return;
    continuousJogActive = false;
    _mill?.stopJogNow();
    _millChanged();
  }

  // ---- Spindle, homing and probing ---------------------------------------

  double spindleRpm = 12000;
  void setSpindleRpm(double rpm) {
    spindleRpm = rpm;
    _limitSpindleSpeed();
    notifyListeners();
  }

  static const minSpindleRpm = 5000;
  int get maxRpm =>
      _mill?.maxRpm ??
      (_selected?.type == TinyGType.avrFtdi ? HardwareVersion.v1 : HardwareVersion.v2).maxRpm;
  void _limitSpindleSpeed() => spindleRpm = spindleRpm.clamp(minSpindleRpm, maxRpm).toDouble();

  /// For a V1, which does not report its spindle.
  bool _spindleCommanded = false;
  bool get spindleRunning => connected && (status.spindleRunning ?? _spindleCommanded);

  void toggleSpindle() {
    if (spindleRunning) {
      _spindleCommanded = false;
      _try('stopping the spindle', (mill) => mill.spindleOff());
    } else if (motionAllowed) {
      _spindleCommanded = _try('spindle', (mill) => mill.spindleOn(spindleRpm.round()));
      _millChanged();
    }
  }

  Future<void> home() async {
    final mill = _mill;
    if (mill == null || !homingAllowed) return;
    try {
      final homing = mill.home();
      _millChanged();
      await homing;
      log('homing complete');
    } on CoreError catch (e) {
      log('homing failed: $e');
    }
    _millChanged();
  }

  void clearAlarm() {
    if (_try('clearing the alarm', (mill) => mill.clearAlarm())) {
      log('alarm cleared; home the axes before moving');
    }
  }

  double probeStartZ = -5, probeDistance = -50, probeSpeed = 100;
  void setProbe({double? startZ, double? distance, double? speed}) {
    probeStartZ = startZ ?? probeStartZ;
    probeDistance = distance ?? probeDistance;
    probeSpeed = speed ?? probeSpeed;
    notifyListeners();
  }

  /// In machine coordinates. Forgotten as soon as the mill is not homed.
  double? lastProbeZ;

  Future<void> probe() async {
    final mill = _mill;
    if (mill == null || !motionAllowed) return;
    lastProbeZ = null;
    // Stay in the travel. Never turned upwards: a start that is too low must
    // be refused.
    final distance = math.min(-1.0, math.max(probeDistance, limits.min.z - probeStartZ + 1));
    try {
      final probing = mill.probeZ(startZ: probeStartZ, distance: distance, speed: probeSpeed);
      _millChanged();
      final z = await probing;
      if (_mill == mill && flags.homed) lastProbeZ = z;
      log('probe touched at Z ${z.toStringAsFixed(3)}');
    } on CoreError catch (e) {
      log('probe failed: $e');
    }
    _millChanged();
  }

  // ---- The program -------------------------------------------------------

  ParsedProgram? program;
  String? programName;
  bool parsing = false;

  /// Lines sent, and lines in total.
  (int, int) progress = (0, 0);

  Future<void> loadFile(String path) async {
    final name = p.basename(path);
    try {
      final file = File(path);
      final stat = await file.stat();
      if (stat.type != FileSystemEntityType.file || stat.size >= maxFileSize) {
        log('refused: $name is not a file of less than 50 MB');
        return;
      }
      // Other encodings are only a problem outside comments, and there the
      // parser refuses the line.
      await loadGCode(utf8.decode(await file.readAsBytes(), allowMalformed: true), name);
    } on FileSystemException catch (e) {
      log('$name could not be read, error: ${e.osError?.message ?? e.message}');
    }
  }

  int _loads = 0;
  Future<void> loadGCode(String text, String name) async {
    if (streaming) {
      log('refused: the program can not be changed during a job');
      return;
    }
    final load = ++_loads;
    // The old program must not be started while the new one is read.
    program = null;
    programName = null;
    parsing = true;
    log('reading $name…');
    final parsed = await _parse(text);
    if (load != _loads) return;
    program = parsed;
    programName = name;
    parsing = false;
    progress = (0, parsed.streamableLines.length);
    log(
      [
        'loaded $name: ${parsed.segments.length} moves, ${parsed.streamableLines.length} lines',
        if (parsed.rejected.isNotEmpty) '${parsed.rejected.length} lines REFUSED',
        if (parsed.maxRequestedRpm > 0) 'up to S${parsed.maxRequestedRpm}',
      ].join(', '),
    );
  }

  // Static, so that the closure takes nothing but the text along.
  static Future<ParsedProgram> _parse(String text) => Isolate.run(() => GCodeParser.parse(text));

  /// Why the program must not run on this mill.
  List<String> get programIssues {
    final program = this.program;
    if (program == null) return const [];
    final low = program.min + status.workOrigin, high = program.max + status.workOrigin;
    String range(double a, double b) => '${a.toStringAsFixed(1)}…${b.toStringAsFixed(1)}';
    final first = program.rejected.firstOrNull;
    return [
      if (first != null)
        '${program.rejected.length} line(s) can not be run. Line ${first.index + 1}: ${first.reason}',
      if (program.streamableLines.isEmpty) 'The file contains nothing to run.',
      if (program.maxRequestedRpm > maxRpm)
        'The file asks for S${program.maxRequestedRpm}, above the $maxRpm rpm of this mill.',
      if (connected && !(_mill?.limitsValid ?? false)) 'The mill has not reported its travel yet.',
      if (connected && program.segments.isNotEmpty && !limits.contains(low, high, tolerance: 0.001))
        'The toolpath leaves the travel of the mill (X ${range(low.x, high.x)}, '
            'Y ${range(low.y, high.y)}, Z ${range(low.z, high.z)}).',
    ];
  }

  bool get canStart => motionAllowed && program != null && programIssues.isEmpty;

  Future<void> startJob() async {
    final mill = _mill, program = this.program;
    if (mill == null || program == null || !canStart) return;
    log('-- running $programName (${program.streamableLines.length} lines) --');
    try {
      final job = mill.runProgram(program.streamableLines);
      _millChanged();
      await job;
      log('-- job complete --');
    } on CoreError catch (e) {
      log('-- job failed: $e --');
    }
    _millChanged();
  }

  void pause() => _mill?.pause();
  bool get canResume =>
      connected &&
      status.stat == CombinedState.hold &&
      !flags.estop &&
      !flags.interlock &&
      !flags.alarmed;
  void resume() => _mill?.resume();

  /// Never retracts: the tool may be caught in the work.
  void emergencyStop() {
    log('-- EMERGENCY STOP --');
    _stop(retract: false, reason: CoreError.safetyStop);
  }

  void cancelJob() {
    log('-- cancelled --');
    _stop(retract: true, reason: CoreError.operatorStop);
  }

  void _stop({required bool retract, required CoreError reason}) {
    _mill?.cancel(retractZ: retract, reason: reason);
    continuousJogActive = false;
    _spindleCommanded = false;
    _millChanged();
  }

  // ---- Tools and pcb2gcode -----------------------------------------------

  late ToolDef tool = library.tools.firstWhere(
    (t) => t.name == '1/8in Flat End Mill',
    orElse: () => library.tools.firstWhere((t) => t.isMillable),
  );
  void selectTool(ToolDef selected) {
    tool = selected;
    notifyListeners();
  }

  late LaminateDef laminate = library.laminates.first;
  void selectLaminate(LaminateDef selected) {
    laminate = selected;
    notifyListeners();
  }

  String get _millVersion =>
      _mill?.hardware.toolLibraryVersion ?? (_selected?.type == TinyGType.avrFtdi ? 'V1' : 'V2');

  String pcbMessage = '';
  bool pcbRunning = false;

  Future<void> generatePcb(PcbInputs inputs, String program, String outputDirectory) async {
    if (pcbRunning) return;
    pcbRunning = true;
    pcbMessage = 'Generating toolpaths…';
    notifyListeners();
    try {
      final params = tool.paramsFor(_millVersion);
      final result = await Pcb2gcode(program).run(
        inputs,
        outputDirectory,
        millDiameter: tool.cuttingDiameter ?? 3.175,
        feed: params?.xyFeedRate ?? 350,
        speed: math.min(params?.spindleSpeed ?? 12000, maxRpm.toDouble()),
        drillDepth: laminate.depth ?? 1.6,
      );
      final load = result.primary;
      if (load != null) await loadFile(load);
      pcbMessage = [
        'Generated ${result.files.map(p.basename).join(', ')} in ${result.directory}.',
        if (load != null) 'Loaded ${p.basename(load)}. Fit the right bit before you press Start.',
        for (final MapEntry(:key, :value) in result.unusable.entries) "$key can't be run: $value",
      ].join('\n');
    } on PcbException catch (e) {
      pcbMessage = e.message;
    } finally {
      pcbRunning = false;
      notifyListeners();
    }
  }

  @override
  void dispose() {
    _awake.disable();
    super.dispose();
  }
}
