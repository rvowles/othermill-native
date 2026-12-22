import 'dart:async';
import 'dart:io';

import 'package:dbus/dbus.dart';
import 'package:flutter/services.dart';

/// Runs a callback before the computer goes to sleep, and holds sleep back
/// until it is done or the system no longer waits.
///
/// macOS and Windows: the runner sends `willSleep` and waits for the answer.
/// Linux: through systemd-logind.
class SleepHalt {
  static const channel = MethodChannel('othermill/sleep');
  final Future<void> Function() _beforeSleep;
  final void Function(String message) _log;
  DBusClient? _bus;
  ResourceHandle? _delay;

  SleepHalt(this._beforeSleep, this._log) {
    if (Platform.isLinux) {
      unawaited(_watchLogind());
    } else {
      channel.setMethodCallHandler((call) async {
        if (call.method == 'willSleep') await _beforeSleep();
      });
    }
  }

  Future<void> _watchLogind() async {
    try {
      final bus = _bus = DBusClient.system();
      final login = DBusRemoteObject(
        bus,
        name: 'org.freedesktop.login1',
        path: DBusObjectPath('/org/freedesktop/login1'),
      );
      Future<void> holdBack() async {
        final reply = await login.callMethod('org.freedesktop.login1.Manager', 'Inhibit', const [
          DBusString('sleep'),
          DBusString('Othermill'),
          DBusString('Stops the mill before the computer sleeps'),
          DBusString('delay'),
        ], replySignature: DBusSignature('h'));
        _delay = reply.returnValues.first.asUnixFd();
      }

      DBusRemoteObjectSignalStream(
        object: login,
        interface: 'org.freedesktop.login1.Manager',
        name: 'PrepareForSleep',
        signature: DBusSignature('b'),
      ).listen((signal) async {
        if (signal.values.first.asBoolean()) {
          await _beforeSleep();
          await _delay?.toFile().close();
          _delay = null;
        } else {
          await holdBack();
        }
      });
      await holdBack();
    } on Object catch (e) {
      // e.g. no systemd
      _log(
        'The mill can not be stopped when this computer goes to sleep ($e). Do not let it sleep '
        'during a job.',
      );
    }
  }

  Future<void> dispose() async {
    await _delay?.toFile().close();
    await _bus?.close();
  }
}
