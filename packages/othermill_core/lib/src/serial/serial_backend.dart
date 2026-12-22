import 'dart:io';
import 'dart:typed_data';

import 'posix_backend.dart';
import 'windows_backend.dart';

class SerialException implements Exception {
  final String message;
  const SerialException(this.message);
  @override
  String toString() => message;
}

/// The operating system's serial port functions, at 115200 baud, 8N1, without
/// flow control. A handle is valid in every isolate of the process. All calls
/// may block for the time they are given.
abstract interface class SerialBackend {
  factory SerialBackend() => Platform.isWindows ? WindowsBackend() : PosixBackend();

  /// Opens [path] for this process only, with DTR and RTS on.
  int open(String path);

  /// Returns what has arrived, or an empty list after [timeout]. Throws a
  /// [SerialException] when the port is gone.
  Uint8List read(int handle, Duration timeout);

  /// Returns false if not all of [data] could be written within [timeout].
  bool write(int handle, Uint8List data, Duration timeout);

  /// Bytes the system has not sent yet, or null if it can't tell.
  int? pendingOutput(int handle);

  void discardInput(int handle);

  /// Closes at once, dropping output that is still waiting.
  void close(int handle);
}
