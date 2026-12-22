import 'dart:convert';
import 'dart:math' as math;

enum LineType {
  /// Settings and G-code without motion.
  gcode,

  /// Only written to the log, never sent.
  comment,

  /// G0 to G3, or bare axis words.
  motion,

  /// A question such as `{"sr":""}`.
  request,

  /// Sent at once, outside the queue: `!`, `~`, `%`, a halt's `M5`.
  raw,
}

enum MachineArch { avr, arm }

/// [FlowController.canSend]'s answer.
enum Admission {
  send,

  /// Wait for the mill to read or run something first.
  wait,

  /// Nothing to send: log it and go on.
  skip,

  /// Can never be sent: end the job rather than leave out a move.
  tooLong,
}

/// Decides when the mill has room for another line.
///
///  - AVR: counts the free characters in the mill's receive buffer. Footers
///    and `{"rx":N}` replies refill it. Short lines leave a reserve; long
///    settings lines may use it, or they could never be sent.
///  - ARM: footers arrive when a line is *read*, not when it has run, so they
///    only refill the byte window. Free planner slots come from `{"qr":N}`.
class FlowController {
  static const plannerCredits = 28;
  static const charWindowMax = 255;
  static const charWindowReserve = 52;

  /// The firmware's line buffer is 255 bytes.
  static const pendingBytesMax = 250;
  static const motionCreditFloor = 8;
  static const gcodeCreditFloor = 5;

  final MachineArch arch;

  /// AVR: free characters in the mill's receive buffer.
  int charWindow;

  /// Bytes sent that the mill has not answered yet.
  int pendingBytes = 0;

  /// ARM: free planner slots.
  int lineCredits = plannerCredits;
  bool awaitingResponse = false;

  /// Set by a `%` line until the mill has had time to flush.
  bool killFlag = false;

  FlowController(this.arch) : charWindow = arch == MachineArch.avr ? 0 : charWindowMax;

  void clear() {
    lineCredits = plannerCredits;
    pendingBytes = 0;
    awaitingResponse = false;
  }

  void processRxReport(int free) {
    if (arch == MachineArch.avr) charWindow = free.clamp(0, charWindowMax);
  }

  /// The firmware acts on these as they arrive, without a line buffer.
  static bool isRealtime(String payload) => const {'', '!', '~', '%'}.contains(payload.trim());

  /// [line] has no line ending; the one that will be added is counted here.
  Admission canSend(String line, LineType type) {
    if (killFlag) return Admission.wait;
    final length = utf8.encode(line).length + 1;
    if (type == LineType.raw) return Admission.send;
    if (length > pendingBytesMax) return Admission.tooLong;
    if (type == LineType.comment) return Admission.skip;
    if (line.isEmpty && type != LineType.request) return Admission.skip;
    if (awaitingResponse && pendingBytes > 0) return Admission.wait;

    if (arch == MachineArch.avr) {
      if (charWindow < length) return Admission.wait;
      if (type != LineType.request && length <= 200 && charWindow - length < charWindowReserve) {
        return Admission.wait;
      }
      return Admission.send;
    }
    if (type == LineType.motion && lineCredits < motionCreditFloor) return Admission.wait;
    if (type == LineType.gcode && lineCredits < gcodeCreditFloor) return Admission.wait;
    return pendingBytes + length > pendingBytesMax ? Admission.wait : Admission.send;
  }

  /// [payload] is exactly what was written, line ending included.
  void didSend(String payload, LineType type) {
    if (type == LineType.raw && isRealtime(payload)) return;
    if (payload.contains('%')) {
      clear();
      killFlag = true;
      return;
    }
    awaitingResponse = type == LineType.request;
    final length = utf8.encode(payload).length;
    if (arch == MachineArch.avr) {
      charWindow = math.max(0, charWindow - length);
      if (type != LineType.raw) pendingBytes += length;
    } else {
      // Raw lines count too: the mill answers them like any other.
      pendingBytes += length;
    }
    if (type == LineType.motion) lineCredits = math.max(0, lineCredits - 1);
  }

  /// `"f":[1, status, length]`: the mill has read a line.
  void processFooter(int length) {
    final credit = length.clamp(0, charWindowMax);
    if (arch == MachineArch.avr) charWindow = math.min(charWindowMax, charWindow + credit);
    pendingBytes = math.max(0, pendingBytes - credit);
    awaitingResponse = false;
  }

  /// `{"qr":N}`. A low report must lower the credits as well.
  void processQueueReport(int available) => lineCredits = available.clamp(0, plannerCredits);

  void finishFlush() {
    killFlag = false;
    clear();
  }
}
