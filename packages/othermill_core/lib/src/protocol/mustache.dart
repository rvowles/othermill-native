import 'number_format.dart';

/// The part of Mustache the `.nc` templates use: `{{name}}`, and `{{#name}}`,
/// `{{^name}}` and `{{/name}}` on lines of their own.
String renderMustache(String template, Map<String, Object> values) {
  final out = StringBuffer();
  _render(template.split('\n'), values, out);
  return out.toString();
}

void _render(List<String> lines, Map<String, Object> values, StringBuffer out) {
  for (var i = 0; i < lines.length; i++) {
    final open = _section.firstMatch(lines[i].trim());
    if (open == null) {
      out.writeln(_interpolate(lines[i], values));
      continue;
    }
    final name = open[2]!;
    var depth = 1, end = i + 1;
    for (; end < lines.length; end++) {
      final line = lines[end].trim();
      if (_section.firstMatch(line)?[2] == name) depth++;
      if (line == '{{/$name}}' && --depth == 0) break;
    }
    final value = values[name];
    final shown = value is bool ? value : value != null;
    if (shown != (open[1] == '^')) _render(lines.sublist(i + 1, end), values, out);
    i = end;
  }
}

final _section = RegExp(r'^\{\{([#^])(.*)\}\}$');
final _tag = RegExp(r'\{\{(.*?)\}\}');

/// One pass: a value that contains `{{` is not expanded again.
String _interpolate(String line, Map<String, Object> values) => line.replaceAllMapped(_tag, (m) {
  final value = values[m[1]!.trim()];
  return switch (value) {
    null => '',
    double d => formatNumber(d),
    _ => '$value',
  };
});
