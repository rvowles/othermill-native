import 'dart:ffi';
import 'dart:io';
import 'dart:typed_data';

import 'package:ffi/ffi.dart';

import 'serial_backend.dart';

/// Values that differ between macOS and Linux (x64 and arm64).
class _Constants {
  final int openFlags;
  final int exclusive, getModem, setModem, outputQueue;
  final int discardInput, discardOutput;
  final int tryAgain;

  /// Inside `struct termios`. Flags are 8 bytes wide on macOS, 4 on Linux.
  final int flagSize, controlCharacters, vmin, vtime;
  final int baud115200;
  final int twoStopBits, hardwareFlowControl, localAndRead, softwareFlowControl;
  final String errno;

  const _Constants.macos()
    : openFlags = 0x2 | 0x4 | 0x20000 | 0x1000000,
      exclusive = 0x2000740d,
      getModem = 0x4004746a,
      setModem = 0x8004746d,
      outputQueue = 0x40047473,
      discardInput = 1,
      discardOutput = 2,
      tryAgain = 35,
      flagSize = 8,
      controlCharacters = 32,
      vmin = 16,
      vtime = 17,
      baud115200 = 115200,
      twoStopBits = 0x400,
      hardwareFlowControl = 0x30000,
      localAndRead = 0x8800,
      softwareFlowControl = 0xe00,
      errno = '__error';

  const _Constants.linux()
    : openFlags = 0x2 | 0x800 | 0x100 | 0x80000,
      exclusive = 0x540c,
      getModem = 0x5415,
      setModem = 0x5418,
      outputQueue = 0x5411,
      discardInput = 0,
      discardOutput = 1,
      tryAgain = 11,
      flagSize = 4,
      controlCharacters = 17,
      vmin = 6,
      vtime = 5,
      baud115200 = 0x1002,
      twoStopBits = 0x40,
      hardwareFlowControl = 0x80000000,
      localAndRead = 0x880,
      softwareFlowControl = 0x1c00,
      errno = '__errno_location';
}

const _interrupted = 4; // EINTR
const _dtrAndRts = 0x6;

class PosixBackend implements SerialBackend {
  final _c = Platform.isMacOS ? const _Constants.macos() : const _Constants.linux();
  final _lib = DynamicLibrary.process();

  // open and ioctl take variable arguments, which arm64 macOS passes in another
  // way. The calls that set errno are leaf calls, so that nothing runs between
  // them and reading it.
  late final _open = _lib
      .lookupFunction<
        Int Function(Pointer<Utf8>, Int, VarArgs<(Int,)>),
        int Function(Pointer<Utf8>, int, int)
      >('open');
  late final _ioctl = _lib
      .lookupFunction<
        Int Function(Int, UnsignedLong, VarArgs<(Pointer<Int>,)>),
        int Function(int, int, Pointer<Int>)
      >('ioctl');
  late final _close = _lib.lookupFunction<Int Function(Int), int Function(int)>('close');
  late final _read = _lib
      .lookupFunction<
        IntPtr Function(Int, Pointer<Uint8>, Size),
        int Function(int, Pointer<Uint8>, int)
      >('read', isLeaf: true);
  late final _write = _lib
      .lookupFunction<
        IntPtr Function(Int, Pointer<Uint8>, Size),
        int Function(int, Pointer<Uint8>, int)
      >('write', isLeaf: true);
  late final _errno = _lib.lookupFunction<Pointer<Int> Function(), Pointer<Int> Function()>(
    _c.errno,
    isLeaf: true,
  );
  late final _select = _lib
      .lookupFunction<
        Int Function(Int, Pointer<Uint8>, Pointer<Uint8>, Pointer<Uint8>, Pointer<Int64>),
        int Function(int, Pointer<Uint8>, Pointer<Uint8>, Pointer<Uint8>, Pointer<Int64>)
      >('select');
  late final _getAttributes = _lib
      .lookupFunction<Int Function(Int, Pointer<Uint8>), int Function(int, Pointer<Uint8>)>(
        'tcgetattr',
      );
  late final _setAttributes = _lib
      .lookupFunction<
        Int Function(Int, Int, Pointer<Uint8>),
        int Function(int, int, Pointer<Uint8>)
      >('tcsetattr');
  late final _makeRaw = _lib
      .lookupFunction<Void Function(Pointer<Uint8>), void Function(Pointer<Uint8>)>('cfmakeraw');
  late final _setSpeed = _lib
      .lookupFunction<
        Int Function(Pointer<Uint8>, UnsignedLong),
        int Function(Pointer<Uint8>, int)
      >('cfsetspeed');
  late final _discard = _lib.lookupFunction<Int Function(Int, Int), int Function(int, int)>(
    'tcflush',
  );

  @override
  int open(String path) => using((arena) {
    final fd = _open(path.toNativeUtf8(allocator: arena), _c.openFlags, 0);
    if (fd < 0) throw SerialException('cannot open $path');
    try {
      if (fd >= _fdSetBytes * 8) throw const SerialException('too many open files');
      if (_ioctl(fd, _c.exclusive, nullptr) != 0) {
        throw SerialException('port $path is locked by another process');
      }
      _configure(fd, arena);
      final modem = arena<Int>();
      if (_ioctl(fd, _c.getModem, modem) == 0) {
        modem.value |= _dtrAndRts;
        _ioctl(fd, _c.setModem, modem);
      }
      discardInput(fd);
      return fd;
    } on SerialException {
      _close(fd);
      rethrow;
    }
  });

  void _configure(int fd, Arena arena) {
    final attributes = arena<Uint8>(256); // more than any struct termios
    if (_getAttributes(fd, attributes) != 0) throw const SerialException('not a serial port');
    _makeRaw(attributes); // 8 bits, no parity, nothing translated
    _setSpeed(attributes, _c.baud115200);
    // The flags are input, output, control, local.
    int flags(int index) => _c.flagSize == 8
        ? (attributes.cast<Uint64>() + index).value
        : (attributes.cast<Uint32>() + index).value;
    void setFlags(int index, int value) => _c.flagSize == 8
        ? (attributes.cast<Uint64>() + index).value = value
        : (attributes.cast<Uint32>() + index).value = value;
    setFlags(0, flags(0) & ~_c.softwareFlowControl);
    setFlags(2, flags(2) & ~(_c.twoStopBits | _c.hardwareFlowControl) | _c.localAndRead);
    final characters = attributes + _c.controlCharacters;
    characters[_c.vmin] = 0;
    characters[_c.vtime] = 0;
    if (_setAttributes(fd, 0, attributes) != 0) {
      throw const SerialException('cannot set the port to 115200 baud');
    }
  }

  static const _fdSetBytes = 128;

  /// Waits until [fd] can be read or written, or [timeout] is over.
  bool _wait(int fd, Duration timeout, Arena arena, {required bool forWriting}) {
    final set = arena<Uint8>(_fdSetBytes);
    set.asTypedList(_fdSetBytes).fillRange(0, _fdSetBytes, 0);
    set[fd >> 3] = 1 << (fd & 7);
    final time = arena<Int64>(2);
    time[0] = timeout.inSeconds;
    time[1] = timeout.inMicroseconds % Duration.microsecondsPerSecond;
    return _select(fd + 1, forWriting ? nullptr : set, forWriting ? set : nullptr, nullptr, time) >
        0;
  }

  @override
  Uint8List read(int handle, Duration timeout) => using((arena) {
    if (!_wait(handle, timeout, arena, forWriting: false)) return Uint8List(0);
    const size = 4096;
    final buffer = arena<Uint8>(size);
    final count = _read(handle, buffer, size);
    if (count > 0) return Uint8List.fromList(buffer.asTypedList(count));
    // Ready but empty is how a removed USB device looks.
    if (count == 0) throw const SerialException('USB device removed');
    final error = _errno().value;
    if (error == _c.tryAgain || error == _interrupted) return Uint8List(0);
    throw SerialException('read error $error');
  });

  @override
  bool write(int handle, Uint8List data, Duration timeout) => using((arena) {
    final buffer = arena<Uint8>(data.length);
    buffer.asTypedList(data.length).setAll(0, data);
    final elapsed = Stopwatch()..start();
    var sent = 0;
    while (sent < data.length) {
      final left = timeout - elapsed.elapsed;
      if (left <= Duration.zero) return false;
      final count = _write(handle, buffer + sent, data.length - sent);
      if (count > 0) {
        sent += count;
        continue;
      }
      final error = count < 0 ? _errno().value : _c.tryAgain;
      if (error != _c.tryAgain && error != _interrupted) return false;
      _wait(handle, left, arena, forWriting: true);
    }
    return true;
  });

  @override
  int? pendingOutput(int handle) => using((arena) {
    final count = arena<Int>();
    return _ioctl(handle, _c.outputQueue, count) == 0 ? count.value : null;
  });

  @override
  void discardInput(int handle) => _discard(handle, _c.discardInput);

  @override
  void close(int handle) {
    // Otherwise closing waits for a mill that no longer reads.
    _discard(handle, _c.discardOutput);
    _close(handle);
  }
}
