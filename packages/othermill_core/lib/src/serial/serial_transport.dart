/// A line-based connection to a mill. All callbacks arrive on the isolate that
/// opened it, never from inside a call to one of its methods.
abstract class SerialTransport {
  void Function(String line)? onLine;
  void Function(String message)? onError;

  /// The link went away by itself. Not called after [close].
  void Function(String reason)? onDisconnected;

  Future<bool> open();

  bool get isOpen;

  /// Queues [data] and returns at once. Returns false if the port is closed;
  /// [onFailed] is called if it later turns out that not all of it was sent.
  bool write(String data, {void Function()? onFailed});

  /// Drops input that has arrived but has not been delivered.
  void flushInput();

  /// Sends what is queued, waiting at most [drain], and closes.
  Future<void> close({Duration drain = Duration.zero});
}
