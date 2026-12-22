import 'dart:ui';

import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:othermill/app_model.dart';
import 'package:othermill/main.dart';
import 'package:othermill/ui/control_tab.dart';
import 'package:othermill_core/testing.dart';

void main() {
  late FakeMill mill;
  late AppModel model;

  Future<void> wait(WidgetTester tester, double seconds) async {
    for (var t = 0.0; t < seconds; t += 0.05) {
      await tester.pump(const Duration(milliseconds: 50));
    }
  }

  Future<void> start(
    WidgetTester tester, {
    bool homed = true,
    Size size = const Size(1180, 740),
  }) async {
    tester.view
      ..devicePixelRatio = 1
      ..physicalSize = size;
    addTearDown(tester.view.reset);
    mill = FakeMill();
    model = AppModel(findMachines: () => [mill.machine], portFor: (_) => FakeMillPort(mill));
    await tester.pumpWidget(OthermillApp(model));
    if (!homed) return;
    await tester.tap(find.text('Connect'));
    await wait(tester, 2);
    await tester.tap(find.text('Home axes now'));
    await wait(tester, 2);
    expect(find.text('Homed'), findsOneWidget);
  }

  /// Ends the connection, so that no timer is left.
  Future<void> leave(WidgetTester tester) async {
    model.disconnect().ignore();
    await wait(tester, 8);
  }

  testWidgets('everything fits in the smallest window, on every tab', (tester) async {
    await start(tester);
    for (final tab in ['Job & PCB', 'Console', 'Control']) {
      await tester.tap(find.text(tab));
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
    }
    await leave(tester);
  });

  testWidgets('nothing can be moved before a mill is connected', (tester) async {
    await start(tester, homed: false);
    expect(find.textContaining('Connect your Othermill'), findsOneWidget);
    expect(tester.widgetList<JogButton>(find.byType(JogButton)).every((b) => !b.enabled), isTrue);
    expect(
      tester
          .widget<ButtonStyleButton>(
            find.ancestor(
              of: find.text('EMERGENCY STOP'),
              matching: find.bySubtype<ButtonStyleButton>(),
            ),
          )
          .enabled,
      isFalse,
    );
  });

  testWidgets('holding a jog button moves until it is let go', (tester) async {
    await start(tester);
    mill.moveSeconds = 20;
    model.setContinuousJogMode(true);
    await tester.pump();
    final hold = await tester.startGesture(tester.getCenter(find.byKey(const ValueKey('jog X−'))));
    await wait(tester, 0.5);
    expect(mill.stat, 10);
    await hold.up();
    await wait(tester, 1.5);
    expect(mill.stat, isNot(10));
    await leave(tester);
  });

  testWidgets('a jog stops when the window loses the focus', (tester) async {
    await start(tester);
    mill.moveSeconds = 20;
    model.setContinuousJogMode(true);
    await tester.pump();
    final hold = await tester.startGesture(tester.getCenter(find.byKey(const ValueKey('jog X−'))));
    await wait(tester, 0.5);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
    await wait(tester, 1.5);
    expect(mill.stat, isNot(10));
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    await hold.up();
    await leave(tester);
  });

  testWidgets('quitting during a job asks, and then stops the mill first', (tester) async {
    await start(tester);
    mill.moveSeconds = 60;
    model.toggleSpindle();
    await wait(tester, 0.5);
    expect(mill.spindle, 1);

    AppExitResponse? answer;
    Future<void> quit(String button) async {
      answer = null;
      tester.binding.handleRequestAppExit().then((a) => answer = a).ignore();
      await tester.pumpAndSettle();
      expect(answer, isNull);
      await tester.tap(find.text(button));
      await wait(tester, 6);
    }

    await quit('Cancel');
    expect(answer, AppExitResponse.cancel);
    expect(mill.spindle, 1);
    await quit('Stop the mill and quit');
    expect(answer, AppExitResponse.exit);
    expect(mill.spindle, 0);
    expect(model.connected, isFalse);
  });
}
