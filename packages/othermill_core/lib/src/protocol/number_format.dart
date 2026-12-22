/// Formats a number for the mill: at most [decimals] decimals, no trailing
/// zeros, never "-0", an exponent, "nan" or "inf".
String formatNumber(double d, {int decimals = 3}) {
  if (!d.isFinite || d.abs() >= 1e15) {
    throw ArgumentError.value(d, 'd', 'cannot be sent to a mill');
  }
  if (d == d.truncateToDouble()) return d.toInt().toString();
  var s = d.toStringAsFixed(decimals);
  s = s.replaceFirst(RegExp(r'\.?0+$'), '');
  return s == '-0' ? '0' : s;
}
