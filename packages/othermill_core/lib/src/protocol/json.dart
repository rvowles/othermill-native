/// Reads values from the mill's JSON without ever throwing on odd ones.
extension JsonFields on Map<String, dynamic> {
  double? number(String key) => jsonNumber(this[key]);

  int? integer(String key, [int? min, int? max]) => jsonInteger(this[key], min, max);

  String? string(String key) => this[key] is String ? this[key] as String : null;

  Map<String, dynamic>? object(String key) =>
      this[key] is Map<String, dynamic> ? this[key] as Map<String, dynamic> : null;
}

double? jsonNumber(Object? value) {
  final d = switch (value) {
    num n => n.toDouble(),
    bool b => b ? 1.0 : 0.0,
    _ => null,
  };
  return d != null && d.isFinite ? d : null;
}

int? jsonInteger(Object? value, [int? min, int? max]) {
  final d = jsonNumber(value);
  if (d == null || d.abs() >= 9e15) return null; // no longer an exact integer
  final i = d.truncate();
  if ((min != null && i < min) || (max != null && i > max)) return null;
  return i;
}
