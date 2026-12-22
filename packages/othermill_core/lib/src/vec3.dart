import 'dart:math' as math;

/// A point or offset in millimetres.
class Vec3 {
  final double x, y, z;
  const Vec3(this.x, this.y, this.z);
  static const zero = Vec3(0, 0, 0);

  Vec3 operator +(Vec3 o) => Vec3(x + o.x, y + o.y, z + o.z);
  Vec3 operator -(Vec3 o) => Vec3(x - o.x, y - o.y, z - o.z);
  Vec3 operator *(double k) => Vec3(x * k, y * k, z * k);

  double dot(Vec3 o) => x * o.x + y * o.y + z * o.z;
  Vec3 cross(Vec3 o) => Vec3(y * o.z - z * o.y, z * o.x - x * o.z, x * o.y - y * o.x);
  double get length => math.sqrt(dot(this));
  Vec3 get normalized => this * (1 / length);

  Vec3 min(Vec3 o) => Vec3(math.min(x, o.x), math.min(y, o.y), math.min(z, o.z));
  Vec3 max(Vec3 o) => Vec3(math.max(x, o.x), math.max(y, o.y), math.max(z, o.z));

  @override
  bool operator ==(Object other) => other is Vec3 && other.x == x && other.y == y && other.z == z;
  @override
  int get hashCode => Object.hash(x, y, z);
  @override
  String toString() => '($x, $y, $z)';
}
