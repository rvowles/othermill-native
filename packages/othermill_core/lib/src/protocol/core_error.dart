/// Why the controller refused or ended something.
class CoreError implements Exception {
  final String message;

  /// The mill must be homed again, and must not be resumed or retracted.
  final bool isSafetyStop;

  const CoreError._(this.message, {this.isSafetyStop = false});

  static const machineNotConnected = CoreError._('machine not connected');
  static const notFound = CoreError._('no machine found');
  static const interlockOpen = CoreError._('interlock circuit broken (cover open)');
  static const notHomed = CoreError._('machine not homed');
  static const estopActive = CoreError._('e-stop active', isSafetyStop: true);
  static const safetyStop = CoreError._('safety stop (cover open or e-stop)', isSafetyStop: true);

  /// The operator pressed Cancel. Not a safety stop: the mill may retract and
  /// stays homed.
  static const operatorStop = CoreError._('operator stop (cancel & retract)');

  factory CoreError.unsupported(String reason) => CoreError._('unsupported: $reason');
  factory CoreError.serial(String reason) => CoreError._('serial error: $reason');

  @override
  String toString() => message;
}
