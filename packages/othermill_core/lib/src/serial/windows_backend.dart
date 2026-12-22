import 'dart:ffi';
import 'dart:typed_data';

import 'package:ffi/ffi.dart';

import 'serial_backend.dart';

class WindowsBackend implements SerialBackend {
  static final _kernel = DynamicLibrary.open('kernel32.dll');

  static final _createFile = _kernel
      .lookupFunction<
        IntPtr Function(Pointer<Utf16>, Uint32, Uint32, Pointer<Void>, Uint32, Uint32, IntPtr),
        int Function(Pointer<Utf16>, int, int, Pointer<Void>, int, int, int)
      >('CreateFileW');
  static final _closeHandle = _kernel.lookupFunction<Int32 Function(IntPtr), int Function(int)>(
    'CloseHandle',
  );
  static final _getState = _kernel
      .lookupFunction<Int32 Function(IntPtr, Pointer<Uint8>), int Function(int, Pointer<Uint8>)>(
        'GetCommState',
      );
  static final _setState = _kernel
      .lookupFunction<Int32 Function(IntPtr, Pointer<Uint8>), int Function(int, Pointer<Uint8>)>(
        'SetCommState',
      );
  static final _setTimeouts = _kernel
      .lookupFunction<Int32 Function(IntPtr, Pointer<Uint32>), int Function(int, Pointer<Uint32>)>(
        'SetCommTimeouts',
      );
  static final _purge = _kernel
      .lookupFunction<Int32 Function(IntPtr, Uint32), int Function(int, int)>('PurgeComm');
  static final _clearError = _kernel
      .lookupFunction<
        Int32 Function(IntPtr, Pointer<Uint32>, Pointer<Uint32>),
        int Function(int, Pointer<Uint32>, Pointer<Uint32>)
      >('ClearCommError');
  static final _readFile = _kernel
      .lookupFunction<
        Int32 Function(IntPtr, Pointer<Uint8>, Uint32, Pointer<Uint32>, Pointer<Void>),
        int Function(int, Pointer<Uint8>, int, Pointer<Uint32>, Pointer<Void>)
      >('ReadFile');
  static final _writeFile = _kernel
      .lookupFunction<
        Int32 Function(IntPtr, Pointer<Uint8>, Uint32, Pointer<Uint32>, Pointer<Void>),
        int Function(int, Pointer<Uint8>, int, Pointer<Uint32>, Pointer<Void>)
      >('WriteFile');

  static const _invalidHandle = -1;
  static const _readAndWrite = 0xc0000000, _openExisting = 3;
  static const _maxDword = 0xffffffff;

  /// Windows runs one call on a port at a time, so a read must be short or it
  /// would hold up a stop.
  static const _readMilliseconds = 10, _writeMilliseconds = 500;

  @override
  int open(String path) => using((arena) {
    // The prefix is needed from COM10 on. No sharing: exclusive use.
    final handle = _createFile(
      '\\\\.\\$path'.toNativeUtf16(allocator: arena),
      _readAndWrite,
      0,
      nullptr,
      _openExisting,
      0,
      0,
    );
    if (handle == _invalidHandle) {
      throw SerialException('cannot open $path — is another program using it?');
    }
    try {
      _configure(handle, arena);
      discardInput(handle);
      return handle;
    } on SerialException {
      _closeHandle(handle);
      rethrow;
    }
  });

  void _configure(int handle, Arena arena) {
    const size = 28; // DCB
    final dcb = arena<Uint8>(size);
    dcb.cast<Uint32>()[0] = size;
    if (_getState(handle, dcb) == 0) throw const SerialException('not a serial port');
    dcb.cast<Uint32>()[1] = 115200;
    // fBinary, DTR on, RTS on; no flow control of any kind
    dcb.cast<Uint32>()[2] = 0x1 | 0x10 | 0x1000;
    dcb[18] = 8; // data bits
    dcb[19] = 0; // no parity
    dcb[20] = 0; // one stop bit
    if (_setState(handle, dcb) == 0) {
      throw const SerialException('cannot set the port to 115200 baud');
    }
    // Reads return as soon as there is something, or after _readMilliseconds.
    final timeouts = arena<Uint32>(5);
    timeouts[0] = _maxDword;
    timeouts[1] = _maxDword;
    timeouts[2] = _readMilliseconds;
    timeouts[3] = 0;
    timeouts[4] = _writeMilliseconds;
    if (_setTimeouts(handle, timeouts) == 0) {
      throw const SerialException('cannot set the port timeouts');
    }
  }

  @override
  Uint8List read(int handle, Duration timeout) => using((arena) {
    const size = 4096;
    final buffer = arena<Uint8>(size);
    final count = arena<Uint32>();
    if (_readFile(handle, buffer, size, count, nullptr) != 0) {
      return Uint8List.fromList(buffer.asTypedList(count.value));
    }
    // After a line error the port still answers; a removed one does not.
    if (pendingOutput(handle) == null) throw const SerialException('USB device removed');
    return Uint8List(0);
  });

  @override
  bool write(int handle, Uint8List data, Duration timeout) => using((arena) {
    final buffer = arena<Uint8>(data.length);
    buffer.asTypedList(data.length).setAll(0, data);
    final count = arena<Uint32>();
    final elapsed = Stopwatch()..start();
    var sent = 0;
    while (sent < data.length) {
      if (elapsed.elapsed >= timeout) return false;
      if (_writeFile(handle, buffer + sent, data.length - sent, count, nullptr) == 0) return false;
      sent += count.value; // less than asked for after a timeout
    }
    return true;
  });

  @override
  int? pendingOutput(int handle) => using((arena) {
    final errors = arena<Uint32>();
    final status = arena<Uint32>(3); // COMSTAT: flags, cbInQue, cbOutQue
    return _clearError(handle, errors, status) == 0 ? null : status[2];
  });

  @override
  void discardInput(int handle) => _purge(handle, 0x8);

  @override
  void close(int handle) {
    _purge(handle, 0x4);
    _closeHandle(handle);
  }
}
