import 'dart:async';
import 'dart:convert';
import 'dart:ffi';
import 'dart:isolate';
import 'dart:typed_data';

import 'package:ffi/ffi.dart';

import 'line_buffer.dart';
import 'serial_backend.dart';
import 'serial_transport.dart';

/// A serial port of this computer.
///
/// One isolate reads and another writes, because both may have to wait. Bytes
/// leave in the order of the calls to [write].
class NativeSerialPort extends SerialTransport {
  /// `/dev/cu.usbmodem1`, `/dev/ttyACM0` or `COM3`.
  final String path;
  NativeSerialPort(this.path);

  static const _writeTimeout = Duration(seconds: 2);

  _Connection? _connection;

  @override
  bool get isOpen => _connection != null;

  @override
  Future<bool> open() async {
    await close();
    final path = this.path;
    for (var attempt = 1; ; attempt++) {
      try {
        final handle = await Isolate.run(() => SerialBackend().open(path));
        _connection = await _Connection.start(handle, this);
        return true;
      } on SerialException catch (e) {
        if (attempt == 3) {
          onError?.call('$e');
          return false;
        }
      }
      await Future<void>.delayed(const Duration(milliseconds: 50));
    }
  }

  @override
  bool write(String data, {void Function()? onFailed}) {
    final connection = _connection;
    if (connection == null) return false;
    connection.write(utf8.encode(data), onFailed);
    return true;
  }

  @override
  void flushInput() => _connection?.discardInput();

  @override
  Future<void> close({Duration drain = Duration.zero}) async {
    final connection = _connection;
    _connection = null;
    await connection?.stop(drain);
  }

  void _lost(_Connection connection, String reason) {
    if (_connection != connection) return;
    _connection = null;
    unawaited(connection.stop(Duration.zero));
    onDisconnected?.call('$reason ($path)');
  }
}

/// The two isolates of one open port.
class _Connection {
  final NativeSerialPort _owner;
  final int _handle;

  /// Set to 1 to end the reader.
  final Pointer<Uint8> _stop;
  final _fromReader = ReceivePort(), _fromWriter = ReceivePort();
  final _readerDone = Completer<void>(), _writerDone = Completer<void>();
  final _writerReady = Completer<SendPort>();
  late final SendPort _writer;
  late final _lines = LineBuffer(
    onOverflow: () => _owner.onError?.call('serial buffer overflow — resync'),
  );
  final _onFailed = <int, void Function()>{};
  int _writes = 0;

  _Connection._(this._handle, this._owner) : _stop = calloc<Uint8>();

  static Future<_Connection> start(int handle, NativeSerialPort owner) async {
    final c = _Connection._(handle, owner);
    c._fromReader.listen(c._received);
    c._fromWriter.listen(c._written);
    await Isolate.spawn(_runWriter, (c._fromWriter.sendPort, handle));
    c._writer = await c._writerReady.future;
    await Isolate.spawn(_runReader, (c._fromReader.sendPort, handle, c._stop.address));
    return c;
  }

  bool get _isCurrent => _owner._connection == this;

  void _received(Object? message) {
    switch (message) {
      case Uint8List bytes:
        for (final line in _lines.add(bytes)) {
          if (_isCurrent) _owner.onLine?.call(line);
        }
      case String reason:
        _owner._lost(this, reason);
      case null:
        _fromReader.close();
        _readerDone.complete();
    }
  }

  void _written(Object? message) {
    switch (message) {
      case SendPort port:
        _writerReady.complete(port);
      case (int id, bool ok):
        final failed = _onFailed.remove(id);
        if (!ok) failed?.call();
      case null:
        _fromWriter.close();
        _writerDone.complete();
    }
  }

  void write(Uint8List bytes, void Function()? onFailed) {
    final id = _writes++;
    if (onFailed != null) _onFailed[id] = onFailed;
    _writer.send((id, bytes));
  }

  void discardInput() {
    _lines.clear();
    SerialBackend().discardInput(_handle);
  }

  /// The handle is closed only when neither isolate can use it any more: the
  /// system may give the same number to another file.
  Future<void> stop(Duration drain) async {
    _onFailed.clear();
    if (drain == Duration.zero) _stop.value = 1;
    _writer.send(drain);
    await _writerDone.future;
    _stop.value = 1;
    await _readerDone.future;
    calloc.free(_stop);
    final handle = _handle;
    await Isolate.run(() => SerialBackend().close(handle));
  }
}

void _runReader((SendPort, int, int) arguments) {
  final (port, handle, stopAddress) = arguments;
  final stop = Pointer<Uint8>.fromAddress(stopAddress);
  final backend = SerialBackend();
  try {
    while (stop.value == 0) {
      final bytes = backend.read(handle, const Duration(milliseconds: 20));
      if (bytes.isNotEmpty) port.send(bytes);
    }
  } on SerialException catch (e) {
    port.send(e.message);
  }
  port.send(null);
}

void _runWriter((SendPort, int) arguments) {
  final (port, handle) = arguments;
  final backend = SerialBackend();
  final commands = ReceivePort();
  commands.listen((message) {
    switch (message) {
      case (int id, Uint8List bytes):
        port.send((id, backend.write(handle, bytes, NativeSerialPort._writeTimeout)));
      case Duration drain:
        final deadline = DateTime.now().add(drain);
        commands.close();
        Timer.periodic(const Duration(milliseconds: 5), (timer) {
          if (DateTime.now().isBefore(deadline) && (backend.pendingOutput(handle) ?? 0) > 0) return;
          timer.cancel();
          port.send(null);
        });
    }
  });
  port.send(commands.sendPort);
}
