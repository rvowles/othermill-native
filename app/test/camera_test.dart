import 'dart:math' as math;
import 'dart:ui';

import 'package:flutter_test/flutter_test.dart';
import 'package:othermill/ui/camera.dart';
import 'package:othermill_core/othermill_core.dart';

void main() {
  const size = Size(800, 600), low = Vec3(0, 0, -60), high = Vec3(145, 119, 0);
  final corners = [
    for (final x in [low.x, high.x])
      for (final y in [low.y, high.y])
        for (final z in [low.z, high.z]) Vec3(x, y, z),
  ];

  test('presets show the whole mill', () {
    for (final fromAbove in [true, false]) {
      final projection = Camera.showing(low, high, fromAbove: fromAbove).projection(size);
      for (final corner in corners) {
        expect((Offset.zero & size).contains(projection.point(corner)!), isTrue, reason: '$corner');
      }
    }
  });

  test('from above X is to the right and Y is up: boards are not mirrored', () {
    final projection = Camera.showing(low, high, fromAbove: true).projection(size);
    final origin = projection.point(low)!;
    expect(projection.point(const Vec3(10, 0, -60))!.dx, greaterThan(origin.dx));
    expect(projection.point(const Vec3(0, 10, -60))!.dy, lessThan(origin.dy));
  });

  test('from the side higher is up, and turning keeps the target', () {
    var camera = Camera.showing(low, high);
    for (var i = 0; i < 50; i++) {
      camera = camera.orbit(const Offset(30, 10)).zoom(0.98);
    }
    expect(camera.pitch, lessThanOrEqualTo(math.pi / 2));
    camera = Camera(camera.target, camera.distance, camera.yaw, 0.5);
    final projection = camera.projection(size);
    expect((projection.point(camera.target)! - size.center(Offset.zero)).distance, lessThan(1e-6));
    expect(projection.point(camera.target + const Vec3(0, 0, 5))!.dy, lessThan(300));
  });

  test('panning follows the pointer', () {
    final camera = Camera.showing(low, high), target = camera.target;
    final moved = camera.pan(const Offset(40, 25), size).projection(size).point(target)!;
    expect(moved.dx, closeTo(440, 0.01));
    expect(moved.dy, closeTo(325, 0.01));
  });

  test('lines are cut off behind the camera', () {
    const camera = Camera(Vec3.zero, 10, 0, 0); // at (0, -10, 0), looking along Y
    final projection = camera.projection(size);
    expect(projection.point(const Vec3(0, -20, 0)), isNull);
    expect(projection.lines([(const Vec3(0, -20, 0), const Vec3(0, -30, 0))], 1), isEmpty);
    final cut = projection.lines([(const Vec3(1, -30, 0), const Vec3(1, 30, 0))], 1);
    expect(cut, hasLength(4));
    expect(cut.every((v) => v.isFinite && v.abs() < 5000), isTrue);
  });
}
