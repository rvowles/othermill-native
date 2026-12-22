// The app with a simulated mill instead of a real one:
//   flutter run -d macos -t tool/simulated_mill.dart
import 'package:material_ui/material_ui.dart';
import 'package:othermill/app_model.dart';
import 'package:othermill/main.dart';
import 'package:othermill_core/testing.dart';

void main() {
  final mill = FakeMill();
  runApp(
    OthermillApp(AppModel(findMachines: () => [mill.machine], portFor: (_) => FakeMillPort(mill))),
  );
}
