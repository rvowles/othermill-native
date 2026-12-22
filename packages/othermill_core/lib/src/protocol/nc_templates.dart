import '../resources/resources.g.dart';
import 'mustache.dart';
import 'number_format.dart';

/// The commands in resources/nc, filled in.
abstract final class NcTemplates {
  static List<String> render(String name, [Map<String, Object> values = const {}]) => [
    for (final line in renderMustache(ncTemplateSources[name]!, values).split('\n'))
      if (line.trim().isNotEmpty) line.trim(),
  ];

  /// [g2] is true for tinyG type 2 only, as in the vendor application.
  static List<String> machineInit({required bool g2}) => render('MachineInit', {'g2': g2});

  static List<String> get refreshStatus => render('RefreshStatus');
  static List<String> get requestSettings => render('RequestSettings');

  /// [position] is in machine coordinates.
  static List<String> jog(String axis, double position) =>
      render('Jog', {'axis': axis, 'pos': position});

  /// Not from SetWorkOrigin.nc, which can't leave out an axis: a bare `X` is a
  /// syntax error.
  static List<String> setWorkOrigin(int coord, {double? x, double? y, double? z}) {
    final axes = [
      if (x != null) 'X${formatNumber(x)}',
      if (y != null) 'Y${formatNumber(y)}',
      if (z != null) 'Z${formatNumber(z)}',
    ];
    return axes.isEmpty ? [] : ['G10 L2 P$coord ${axes.join(' ')}'];
  }

  /// [distance] is relative.
  static List<String> probeCycleStart(String axis, double distance, double speed) =>
      render('ProbeCycleStart', {'axis': axis, 'pos': distance, 'speed': speed});

  static List<String> setCachedToolOffset(double offset) =>
      render('SetCachedToolOffset', {'toolOffset': offset});
}
