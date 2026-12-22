@TestOn('mac-os || linux')
library;

import 'dart:async';
import 'dart:convert';
import 'dart:ffi';
import 'dart:io';
import 'dart:typed_data';

import 'package:ffi/ffi.dart';
import 'package:othermill_core/othermill_core.dart';
import 'package:othermill_core/src/serial/posix_backend.dart';
import 'package:othermill_core/testing.dart';
import 'package:test/test.dart';

/// A pseudo-terminal: the port opens [path], the test holds the other end.
class Terminal {
  static final _openpty =
      (Platform.isLinux ? DynamicLibrary.open('libutil.so.1') : DynamicLibrary.process())
          .lookupFunction<
            Int Function(Pointer<Int>, Pointer<Int>, Pointer<Utf8>, Pointer<Void>, Pointer<Void>),
            int Function(Pointer<Int>, Pointer<Int>, Pointer<Utf8>, Pointer<Void>, Pointer<Void>)
          >('openpty');
  static final _closeFd = DynamicLibrary.process()
      .lookupFunction<Int Function(Int), int Function(int)>('close');

  late final int _master, _slave;
  late final String path;
  final _backend = PosixBackend();
  final received = BytesBuilder();
  Timer? _poll;

  /// Called with what arrives, once [listen] was called.
  void Function(List<int>)? onBytes;

  Terminal() {
    using((arena) {
      final master = arena<Int>(), slave = arena<Int>();
      final name = arena<Uint8>(256).cast<Utf8>();
      if (_openpty(master, slave, name, nullptr, nullptr) != 0) throw StateError('openpty failed');
      _master = master.value;
      _slave = slave.value;
      path = name.toDartString();
    });
    addTearDown(close);
  }

  void listen() => _poll = Timer.periodic(const Duration(milliseconds: 1), (_) {
    final bytes = _backend.read(_master, Duration.zero);
    if (bytes.isEmpty) return;
    received.add(bytes);
    onBytes?.call(bytes);
  });

  void send(String text) => _backend.write(_master, utf8.encode(text), const Duration(seconds: 1));

  bool _closed = false;
  void close() {
    if (_closed) return;
    _closed = true;
    _poll?.cancel();
    _closeFd(_slave);
    _closeFd(_master);
  }
}

Future<void> eventually(bool Function() condition) async {
  final time = Stopwatch()..start();
  while (!condition()) {
    if (time.elapsed > const Duration(seconds: 10)) fail('timed out');
    await Future<void>.delayed(const Duration(milliseconds: 5));
  }
}

void main() {
  test('lines arrive, and writes keep their order', () async {
    final terminal = Terminal()..listen();
    final lines = <String>[];
    final port = NativeSerialPort(terminal.path)..onLine = lines.add;
    expect(await port.open(), isTrue);
    terminal.send('{"r":');
    terminal.send('{}}\r\n{"note":"หลิงหลิง"}\n');
    await eventually(() => lines.length == 2);
    expect(lines, ['{"r":{}}', '{"note":"หลิงหลิง"}']);

    final sent = [for (var i = 0; i < 500; i++) 'G1 X$i\n'];
    sent.forEach(port.write);
    await port.close(drain: const Duration(seconds: 2));
    final all = sent.join();
    await eventually(() => terminal.received.length == all.length);
    expect(utf8.decode(terminal.received.takeBytes()), all);
    expect(port.isOpen, isFalse);
    expect(port.write('M5\n'), isFalse);
  });

  test('a mill that stops reading makes a write fail, not hang', () async {
    final terminal = Terminal(); // nobody listens
    final port = NativeSerialPort(terminal.path);
    expect(await port.open(), isTrue);
    var failures = 0;
    final time = Stopwatch()..start();
    port.write('x' * 1000000, onFailed: () => failures++);
    await eventually(() => failures == 1);
    expect(time.elapsed, greaterThan(const Duration(seconds: 1)));
    await port.close();
  });

  test('a lost connection is noticed, and the port can be opened again', () async {
    final terminal = Terminal();
    final reasons = <String>[];
    final port = NativeSerialPort(terminal.path)..onDisconnected = reasons.add;
    expect(await port.open(), isTrue);
    terminal.close();
    await eventually(() => reasons.isNotEmpty);
    expect(port.isOpen, isFalse);
    expect(await port.open(), isFalse);
  });

  test('a port that is not there is reported', () async {
    final errors = <String>[];
    final port = NativeSerialPort('/dev/keep-silent')..onError = errors.add;
    expect(await port.open(), isFalse);
    expect(errors.single, contains('/dev/keep-silent'));
  });

  test('a mill can be controlled through it', () async {
    final terminal = Terminal()..listen();
    final mill = FakeMill()..moveSeconds = 0.2;
    terminal.onBytes = mill.receive;
    mill.onLine = (line) => terminal.send('$line\n');
    final controller = MachineController(mill.machine, NativeSerialPort(terminal.path));
    expect(await controller.connectAndInitialize(), isTrue);
    await controller.home();
    await controller.runProgram(['M3 S9000', 'G1 X20 Y20 F300']);
    expect(controller.status.mpos.x, 20);
    await controller.disconnect();
    expect(mill.spindle, 0);
  });
}
