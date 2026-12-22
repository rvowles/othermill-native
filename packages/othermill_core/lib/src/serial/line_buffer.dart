import 'dart:convert';
import 'dart:typed_data';

/// Splits received bytes into lines.
class LineBuffer {
  static const maxUnterminated = 8192;
  final _pending = BytesBuilder();

  /// Called when input without a line ending had to be dropped.
  final void Function()? onOverflow;
  LineBuffer({this.onOverflow});

  List<String> add(List<int> bytes) {
    final lines = <String>[];
    var start = 0;
    for (var i = 0; i < bytes.length; i++) {
      if (bytes[i] != 0x0a && bytes[i] != 0x0d) continue;
      _pending.add(bytes.sublist(start, i));
      start = i + 1;
      final line = utf8.decode(_pending.takeBytes(), allowMalformed: true).trim();
      if (line.isNotEmpty) lines.add(line);
    }
    _pending.add(bytes.sublist(start));
    if (_pending.length > maxUnterminated) {
      _pending.clear();
      onOverflow?.call();
    }
    return lines;
  }

  void clear() => _pending.clear();
}
