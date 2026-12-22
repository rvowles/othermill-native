import 'dart:ffi';
import 'dart:io';

import 'package:ffi/ffi.dart';

/// Keeps the computer from going to sleep by itself while the mill runs. It
/// can't prevent sleep that the user asks for, or closing the lid.
class KeepAwake {
  Process? _process;
  int? _request;
  bool _enabled = false;

  bool get enabled => _enabled;

  /// Returns false if this computer has no way to do it.
  Future<bool> enable() async {
    if (_enabled) return true;
    _enabled = true;
    if (Platform.isWindows) {
      return (_request = _WindowsPower.request()) != null;
    }
    // Both end by themselves when this process does.
    final command = Platform.isMacOS
        ? ['caffeinate', '-i', '-w', '$pid']
        : [
            'systemd-inhibit',
            '--what=idle:sleep',
            '--who=Othermill',
            '--why=The mill is running',
            'tail',
            '--pid=$pid',
            '-f',
            '/dev/null',
          ];
    try {
      final process = await Process.start(command.first, command.sublist(1));
      if (_enabled) {
        _process = process;
      } else {
        process.kill();
      }
      return true;
    } on ProcessException {
      return false;
    }
  }

  void disable() {
    _enabled = false;
    _process?.kill();
    _process = null;
    final request = _request;
    _request = null;
    if (request != null) _WindowsPower.release(request);
  }
}

abstract final class _WindowsPower {
  static final _kernel = DynamicLibrary.open('kernel32.dll');
  static final _create = _kernel
      .lookupFunction<IntPtr Function(Pointer<Void>), int Function(Pointer<Void>)>(
        'PowerCreateRequest',
      );
  static final _set = _kernel.lookupFunction<Int32 Function(IntPtr, Int32), int Function(int, int)>(
    'PowerSetRequest',
  );
  static final _close = _kernel.lookupFunction<Int32 Function(IntPtr), int Function(int)>(
    'CloseHandle',
  );
  static const _systemRequired = 1;

  static int? request() => using((arena) {
    // REASON_CONTEXT: version, flags (1: a simple string), then the string
    final reason = arena<Uint8>(32);
    reason.cast<Uint32>()[0] = 0;
    reason.cast<Uint32>()[1] = 1;
    (reason + 8).cast<Pointer<Utf16>>().value = 'The mill is running'.toNativeUtf16(
      allocator: arena,
    );
    final handle = _create(reason.cast());
    if (handle == -1) return null;
    if (_set(handle, _systemRequired) != 0) return handle;
    _close(handle);
    return null;
  });

  static void release(int handle) => _close(handle);
}
