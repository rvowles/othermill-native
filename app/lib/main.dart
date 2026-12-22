import 'package:material_ui/material_ui.dart';

import 'app_model.dart';
import 'ui/home_page.dart';

void main() => runApp(OthermillApp(AppModel()));

class OthermillApp extends StatelessWidget {
  final AppModel model;
  const OthermillApp(this.model, {super.key});

  static ThemeData _theme(Brightness brightness) => ThemeData(
    colorScheme: ColorScheme.fromSeed(seedColor: const Color(0xff1f7a6b), brightness: brightness),
    visualDensity: VisualDensity.compact,
  );

  @override
  Widget build(BuildContext context) => MaterialApp(
    title: 'Othermill',
    debugShowCheckedModeBanner: false,
    theme: _theme(Brightness.light),
    darkTheme: _theme(Brightness.dark),
    home: HomePage(model),
  );
}
