import 'dart:convert';

import 'resources.g.dart';

typedef Json = Map<String, dynamic>;

double _number(Json json, String key) => (json[key] as num).toDouble();
List<T> _list<T>(Object? json, T Function(Json) read) => [
  for (final item in json as List) read(item as Json),
];

/// Feeds and speeds for one tool on one kind of mill.
class MillingParams {
  final String millVersion;
  final double xyFeedRate, zFeedRate, spindleSpeed, stepover, passDepth;

  MillingParams.fromJson(Json json)
    : millVersion = json['millVersion'] as String,
      xyFeedRate = _number(json, 'xy_feed_rate'),
      zFeedRate = _number(json, 'z_feed_rate'),
      spindleSpeed = _number(json, 'spindle_speed'),
      stepover = _number(json, 'stepover'),
      passDepth = _number(json, 'pass_depth');
}

class ToolDef {
  final String uuid, name, group;
  final int flutes;

  /// From shank to tip: diameter, length, taper, tip.
  final List<List<double>> profile;
  final List<MillingParams> params;

  ToolDef.fromJson(Json json)
    : uuid = json['uuid'] as String,
      name = json['name'] as String,
      group = json['group'] as String,
      flutes = int.tryParse(json['flutes'] as String) ?? 2,
      profile = [
        for (final point in json['profile'] as List? ?? const [])
          [for (final n in point as List) (n as num).toDouble()],
      ],
      params = _list(json['params'] ?? const [], MillingParams.fromJson);

  /// False for the touch probe, which must never be spun or cut with.
  bool get isMillable => group != 'Probe' && flutes > 0;

  MillingParams? paramsFor(String millVersion) =>
      params.where((p) => p.millVersion == millVersion).firstOrNull;

  /// Width of the cut in mm: the diameter at the tip, or for a ball mill, whose
  /// tip has none, the widest point of the rounded end. Never the shank.
  double? get cuttingDiameter {
    final tip = profile.lastOrNull?.firstOrNull;
    if (tip == null) return null;
    if (tip > 0) return tip;
    final rounded = [
      for (final p in profile)
        if (p.length > 3 && p[3] > 0 && p[0] > 0) p[0],
    ]..sort();
    return rounded.lastOrNull;
  }
}

class LaminateDef {
  final String uuid, name, group;

  /// Thickness in mm of its first size.
  final double? depth;

  LaminateDef.fromJson(Json json)
    : uuid = json['uuid'] as String,
      name = json['name'] as String,
      group = json['group'] as String,
      depth = _list(json['sizes'], (size) => _number(size, 'depth')).firstOrNull;
}

/// The vendor's default tools and materials.
class ToolLibrary {
  final List<ToolDef> tools = _list(
    jsonDecode(settingsSources['default-tools']!),
    ToolDef.fromJson,
  );
  final List<LaminateDef> laminates = _list(
    jsonDecode(settingsSources['default-laminates']!),
    LaminateDef.fromJson,
  );
}
