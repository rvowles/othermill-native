import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:othermill_core/othermill_core.dart';
import 'package:path/path.dart' as p;

class PcbException implements Exception {
  final String message;
  const PcbException(this.message);
}

class PcbInputs {
  final String front, back, drill;
  const PcbInputs({this.front = '', this.back = '', this.drill = ''});

  Map<String, String> get given => {
    for (final MapEntry(:key, :value) in {'front': front, 'back': back, 'drill': drill}.entries)
      if (value.trim().isNotEmpty) key: value.trim(),
  };
}

class PcbResult {
  final String directory;
  final List<String> files;

  /// File name to reason.
  final Map<String, String> unusable;
  const PcbResult(this.directory, this.files, this.unusable);

  /// The file to load: the isolation pass of the front, if there is one.
  String? get primary {
    final first = files.where((f) => p.basename(f) == 'front.ngc').firstOrNull ?? files.first;
    return unusable.containsKey(p.basename(first)) ? null : first;
  }
}

/// Runs pcb2gcode, which turns Gerber and Excellon files into G-code. It is a
/// separate program that has to be installed.
class Pcb2gcode {
  final String program;
  final Duration timeout;
  final List<String> _directories;

  Pcb2gcode(this.program, {this.timeout = const Duration(minutes: 2), List<String>? directories})
    : _directories = directories ?? standardDirectories;

  /// Only a pcb2gcode in one of these, or below it on Windows, is started: the
  /// path is typed in by hand.
  static List<String> get standardDirectories {
    final env = Platform.environment;
    if (Platform.isWindows) {
      return [
        env['ProgramFiles'] ?? r'C:\Program Files',
        env['ProgramFiles(x86)'] ?? r'C:\Program Files (x86)',
        r'C:\msys64',
      ];
    }
    return [
      if (Platform.isMacOS) '/opt/homebrew/bin',
      '/usr/local/bin',
      if (Platform.isLinux) ...['/usr/bin', '/home/linuxbrew/.linuxbrew/bin'],
    ];
  }

  static String get _name => Platform.isWindows ? 'pcb2gcode.exe' : 'pcb2gcode';

  /// Where it is installed, or where it would usually be.
  static String get defaultPath {
    final candidates = Platform.isWindows
        ? [
            p.join(standardDirectories[0], 'pcb2gcode', _name),
            p.join(standardDirectories[2], 'mingw64', 'bin', _name),
            p.join(standardDirectories[2], 'ucrt64', 'bin', _name),
          ]
        : [for (final d in standardDirectories) p.join(d, _name)];
    return candidates.firstWhere((c) => File(c).existsSync(), orElse: () => candidates.first);
  }

  static String get homeDirectory =>
      Platform.environment[Platform.isWindows ? 'USERPROFILE' : 'HOME'] ?? '.';
  static String get defaultOutput => p.join(homeDirectory, 'othermill-pcb');

  Future<PcbResult> run(
    PcbInputs inputs,
    String outputDirectory, {
    required double millDiameter,
    required double feed,
    required double speed,
    required double drillDepth,
  }) async {
    final executable = _checkedProgram();
    final given = inputs.given;
    if (given.isEmpty) throw const PcbException('Choose at least one Gerber or Excellon file.');
    for (final MapEntry(:key, :value) in given.entries) {
      if (value.startsWith('-') || !File(value).existsSync()) {
        throw PcbException('The $key file does not exist: $value');
      }
    }
    final directory = _createOutput(outputDirectory);
    final result = await _execute(executable, [
      '--noconfigfile', // no settings from a file that happens to be around
      '--output-dir', directory,
      '--metric', '--metricoutput',
      '--nog81', '--nog64',
      '--mill-diameters', millDiameter.toStringAsFixed(4),
      '--offset', '0.15',
      '--zwork', '-0.05',
      '--zsafe', '2.0',
      '--zchange', '2.0', // required for milling too
      '--isolation-width', '0.25',
      '--mill-feed', '${feed.toInt()}',
      '--mill-speed', '${speed.toInt()}',
      for (final MapEntry(:key, :value) in given.entries) ...['--$key', p.absolute(value)],
      if (given.containsKey('drill')) ...[
        '--drill-feed', '120', '--drill-speed', '8000', //
        '--zdrill', (-(drillDepth + 0.2)).toStringAsFixed(2),
        '--nom6',
      ],
    ]);
    if (result != null) throw PcbException(result);

    final files = [
      for (final f in Directory(directory).listSync())
        if (f is File && p.extension(f.path) == '.ngc') f.path,
    ]..sort();
    if (files.isEmpty) throw PcbException('pcb2gcode wrote no G-code to $directory.');
    return PcbResult(directory, files, _prepare(files));
  }

  String _checkedProgram() {
    final path = p.normalize(program.trim());
    final directory = p.dirname(path);
    final allowed =
        p.isAbsolute(path) &&
        p.equals(p.basename(path), _name) &&
        _directories.any(
          (d) => p.equals(d, directory) || (Platform.isWindows && p.isWithin(d, directory)),
        );
    if (allowed && File(path).existsSync()) return path;
    throw PcbException(
      'There is no pcb2gcode at $program. It has to be installed in '
      '${_directories.join(' or ')}.',
    );
  }

  /// A new directory for each run, so that files of several runs never mix.
  String _createOutput(String chosen) {
    var path = chosen.trim();
    if (path.isEmpty) path = defaultOutput;
    if (path == '~' || path.startsWith('~/')) {
      path = p.join(homeDirectory, path.substring(1).replaceFirst('/', ''));
    }
    path = p.normalize(p.absolute(path));
    if (path == p.rootPrefix(path)) throw PcbException('Choose a directory below $path.');
    try {
      final now = DateTime.now().toIso8601String().substring(0, 19).replaceAll(RegExp('[-:]'), '');
      return (Directory(path)..createSync(recursive: true)).createTempSync('$now-').path;
    } on FileSystemException catch (e) {
      throw PcbException('Can not write to $path: ${e.osError?.message ?? e.message}');
    }
  }

  /// Returns null, or what went wrong.
  Future<String?> _execute(String executable, List<String> arguments) async {
    const maxOutput = 1000000;
    final Process process;
    try {
      process = await Process.start(executable, arguments);
    } on ProcessException catch (e) {
      return 'pcb2gcode could not be started: ${e.message}';
    }
    var stopped = '';
    void stop(String reason) {
      if (stopped.isNotEmpty) return;
      stopped = reason;
      process.kill();
      Timer(const Duration(seconds: 2), () => process.kill(ProcessSignal.sigkill));
    }

    final timer = Timer(timeout, () => stop('pcb2gcode took too long and was stopped.'));
    final output = <int>[];
    void collect(List<int> bytes) {
      if (output.length < maxOutput) {
        output.addAll(bytes);
      } else {
        stop('pcb2gcode was stopped: it printed far too much.');
      }
    }

    final outputRead = Future.wait([
      process.stdout.forEach(collect),
      process.stderr.forEach(collect),
    ]);
    final code = await process.exitCode;
    timer.cancel();
    // The last output may come after the exit code, or never if something that
    // pcb2gcode started still holds the pipe.
    await outputRead.timeout(const Duration(seconds: 2), onTimeout: () => const []);
    if (stopped.isNotEmpty) return stopped;
    if (code == 0) return null;
    final text = utf8.decode(output, allowMalformed: true).trim();
    return 'pcb2gcode failed:\n${text.length > 500 ? text.substring(text.length - 500) : text}';
  }

  /// Rewrites the files so that they can be run. Returns those that can't be.
  static Map<String, String> _prepare(List<String> files) {
    final unusable = <String, String>{};
    for (final path in files) {
      try {
        final file = File(path);
        file.writeAsStringSync(preparePcb2gcodeOutput(file.readAsStringSync()));
      } on PcbFailure catch (e) {
        unusable[p.basename(path)] = '$e';
      } on FileSystemException catch (e) {
        unusable[p.basename(path)] = e.message;
      }
    }
    return unusable;
  }
}
