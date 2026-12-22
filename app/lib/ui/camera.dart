import 'dart:math' as math;
import 'dart:typed_data';
import 'dart:ui';

import 'package:othermill_core/othermill_core.dart';

/// Looks at [target] from [distance]. Works in machine coordinates: X to the
/// right, Y away from the operator, Z up.
class Camera {
  static const _fieldOfView = 45 * math.pi / 180;
  static const _near = 1.0;

  final Vec3 target;
  final double distance;

  /// Around Z. 0 is the operator's view from the front.
  final double yaw;

  /// Above the horizon. 90° is straight from above.
  final double pitch;

  const Camera(this.target, this.distance, this.yaw, this.pitch);

  static const _isometricYaw = 41 * math.pi / 180, _isometricPitch = 40 * math.pi / 180;

  /// Shows the whole box between [min] and [max].
  factory Camera.showing(Vec3 min, Vec3 max, {bool fromAbove = false}) => Camera(
    (min + max) * 0.5,
    math.max(20, (max - min).length / 2) / math.sin(_fieldOfView / 2),
    fromAbove ? 0 : _isometricYaw,
    fromAbove ? math.pi / 2 : _isometricPitch,
  );

  Vec3 get _right => Vec3(math.cos(yaw), math.sin(yaw), 0);
  Vec3 get _ahead => Vec3(-math.sin(yaw), math.cos(yaw), 0);
  Vec3 get _forward => _ahead * math.cos(pitch) - Vec3(0, 0, math.sin(pitch));
  Vec3 get _up => _ahead * math.sin(pitch) + Vec3(0, 0, math.cos(pitch));

  Camera orbit(Offset drag) => Camera(
    target,
    distance,
    yaw - drag.dx * 0.008,
    (pitch + drag.dy * 0.008).clamp(5 * math.pi / 180, math.pi / 2),
  );

  Camera zoom(double factor) => Camera(target, (distance * factor).clamp(10, 3000), yaw, pitch);

  Camera pan(Offset drag, Size size) {
    final scale = distance / _focalLength(size);
    return Camera(
      target - _right * (drag.dx * scale) + _up * (drag.dy * scale),
      distance,
      yaw,
      pitch,
    );
  }

  static double _focalLength(Size size) => size.shortestSide / 2 / math.tan(_fieldOfView / 2);

  Projection projection(Size size) => Projection._(
    target - _forward * distance,
    _right,
    _up,
    _forward,
    _focalLength(size),
    size.center(Offset.zero),
  );

  @override
  bool operator ==(Object other) =>
      other is Camera &&
      other.target == target &&
      other.distance == distance &&
      other.yaw == yaw &&
      other.pitch == pitch;
  @override
  int get hashCode => Object.hash(target, distance, yaw, pitch);
}

class Projection {
  final Vec3 _eye, _right, _up, _forward;
  final double _focal;
  final Offset _centre;
  const Projection._(this._eye, this._right, this._up, this._forward, this._focal, this._centre);

  /// Null if [point] is behind the camera.
  Offset? point(Vec3 point) {
    final seen = point - _eye, depth = seen.dot(_forward);
    if (depth < Camera._near) return null;
    return _centre + Offset(seen.dot(_right), -seen.dot(_up)) * (_focal / depth);
  }

  /// The visible parts of [segments], moved by [offset], as x1 y1 x2 y2 each.
  Float32List lines(Iterable<(Vec3, Vec3)> segments, int count, {Vec3 offset = Vec3.zero}) {
    final points = Float32List(count * 4);
    var used = 0;
    void put(double x, double y, double depth) {
      points[used++] = _centre.dx + x * _focal / depth;
      points[used++] = _centre.dy - y * _focal / depth;
    }

    for (final (from, to) in segments) {
      final a = from + offset - _eye, b = to + offset - _eye;
      var ax = a.dot(_right), ay = a.dot(_up), az = a.dot(_forward);
      var bx = b.dot(_right), by = b.dot(_up), bz = b.dot(_forward);
      if (az < Camera._near && bz < Camera._near) continue;
      // Cut off what is behind the camera.
      if (az < Camera._near) {
        final t = (Camera._near - az) / (bz - az);
        ax += (bx - ax) * t;
        ay += (by - ay) * t;
        az = Camera._near;
      } else if (bz < Camera._near) {
        final t = (Camera._near - bz) / (az - bz);
        bx += (ax - bx) * t;
        by += (ay - by) * t;
        bz = Camera._near;
      }
      put(ax, ay, az);
      put(bx, by, bz);
    }
    return Float32List.sublistView(points, 0, used);
  }
}
