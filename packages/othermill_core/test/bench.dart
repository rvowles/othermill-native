import 'package:fake_async/fake_async.dart';
import 'package:othermill_core/othermill_core.dart';
import 'package:othermill_core/testing.dart';
import 'package:test/test.dart';

/// Runs [body] with a clock that only moves when the bench moves it.
void scenario(String name, void Function(Bench bench) body) =>
    test(name, () => fakeAsync((time) => body(Bench(time))));

/// What became of a future.
class Outcome<T> {
  T? value;
  Object? error;
  bool succeeded = false;
  bool get failed => error != null;
  bool get done => succeeded || failed;

  Outcome(Future<T> future) {
    future.then(
      (v) {
        value = v;
        succeeded = true;
      },
      onError: (Object e) {
        error = e;
      },
    );
  }
}

class Bench {
  final FakeAsync _time;
  Bench(this._time);

  void pause(double seconds) => _time.elapse(Duration(microseconds: (seconds * 1e6).round()));

  bool eventually(double within, bool Function() condition) {
    for (var t = 0.0; t < within && !condition(); t += 0.01) {
      pause(0.01);
    }
    return condition();
  }

  /// Seconds until [outcome] is known, which must be [within] that time.
  double timeUntilDone(Outcome<Object?> outcome, double within) {
    final start = _time.elapsed;
    expect(eventually(within, () => outcome.done), isTrue, reason: 'not done within $within s');
    return (_time.elapsed - start).inMilliseconds / 1000;
  }

  MachineController controllerFor(FakeMill mill) =>
      MachineController(mill.machine, FakeMillPort(mill));

  void connect(MachineController controller) {
    final connected = Outcome(controller.connectAndInitialize());
    timeUntilDone(connected, 30);
    expect(connected.value, isTrue, reason: 'the simulated mill initialises');
  }

  void home(MachineController controller) {
    final homing = Outcome(controller.home());
    timeUntilDone(homing, 5);
    expect(homing.error, isNull);
    expect(controller.flags.homed, isTrue);
  }

  (FakeMill, MachineController) connectedMill({bool homed = true, bool v1 = false}) {
    final mill = FakeMill(v1: v1), controller = controllerFor(mill);
    connect(controller);
    if (homed) home(controller);
    return (mill, controller);
  }
}
