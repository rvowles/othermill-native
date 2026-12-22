import 'dart:math' as math;
import 'dart:ui' show PointMode;

import 'package:flutter/gestures.dart';
import 'package:material_ui/material_ui.dart';
import 'package:othermill_core/othermill_core.dart';

import 'camera.dart';
import 'widgets.dart';

enum _View { top, isometric, fit }

/// The toolpath on the bed of the mill, with the tool where it is now.
/// Drag to turn, right-drag to move, scroll to zoom.
class ToolpathView extends StatefulWidget {
  final ParsedProgram? program;
  final MachineLimits limits;

  /// In machine coordinates, like [tool]. The program is relative to it.
  final Vec3 workOrigin;
  final Vec3 tool;
  const ToolpathView({
    super.key,
    required this.program,
    required this.limits,
    required this.workOrigin,
    required this.tool,
  });

  @override
  State<ToolpathView> createState() => _ToolpathViewState();
}

class _ToolpathViewState extends State<ToolpathView> {
  /// Null once the camera has been moved by hand.
  _View? _view = _View.isometric;
  late Camera _camera = _cameraFor(_View.isometric);
  double _lastScale = 1;

  Camera _cameraFor(_View view) {
    final program = widget.program, limits = widget.limits;
    if (view == _View.fit && program != null && program.segments.isNotEmpty) {
      return Camera.showing(program.min + widget.workOrigin, program.max + widget.workOrigin);
    }
    return Camera.showing(limits.min, limits.max, fromAbove: view == _View.top);
  }

  void _show(_View view) => setState(() {
    _view = view;
    _camera = _cameraFor(view);
  });

  void _move(Camera camera) => setState(() {
    _view = null;
    _camera = camera;
  });

  @override
  void didUpdateWidget(ToolpathView old) {
    super.didUpdateWidget(old);
    if (widget.program != old.program && widget.program != null) _view = _View.fit;
    if (_view case final view?) _camera = _cameraFor(view);
  }

  @override
  Widget build(BuildContext context) => LayoutBuilder(
    builder: (context, constraints) {
      final size = constraints.biggest;
      return Stack(
        fit: StackFit.expand,
        children: [
          Listener(
            behavior: HitTestBehavior.opaque,
            onPointerMove: (e) => _move(
              e.buttons == kPrimaryButton ? _camera.orbit(e.delta) : _camera.pan(e.delta, size),
            ),
            onPointerSignal: (e) {
              if (e is PointerScrollEvent) _move(_camera.zoom(math.exp(e.scrollDelta.dy * 0.002)));
            },
            // Trackpad
            onPointerPanZoomStart: (_) => _lastScale = 1,
            onPointerPanZoomUpdate: (e) {
              final zoom = _lastScale / e.scale;
              _lastScale = e.scale;
              _move(_camera.orbit(e.panDelta).zoom(zoom));
            },
            child: ClipRect(
              child: Stack(
                fit: StackFit.expand,
                children: [
                  RepaintBoundary(
                    child: CustomPaint(
                      painter: _ToolpathPainter(
                        _camera,
                        widget.program,
                        widget.limits,
                        widget.workOrigin,
                      ),
                    ),
                  ),
                  CustomPaint(painter: _ToolPainter(_camera, widget.tool)),
                ],
              ),
            ),
          ),
          Positioned(
            right: 14,
            top: 14,
            child: Overlay3D(
              child: Row(
                spacing: 4,
                children: [
                  TextButton(onPressed: () => _show(_View.top), child: const Text('Top')),
                  TextButton(onPressed: () => _show(_View.isometric), child: const Text('Iso')),
                  TextButton(onPressed: () => _show(_View.fit), child: const Text('Fit')),
                ],
              ),
            ),
          ),
        ],
      );
    },
  );
}

class _ToolpathPainter extends CustomPainter {
  final Camera camera;
  final ParsedProgram? program;
  final MachineLimits limits;
  final Vec3 workOrigin;
  const _ToolpathPainter(this.camera, this.program, this.limits, this.workOrigin);

  @override
  bool shouldRepaint(_ToolpathPainter old) =>
      old.camera != camera ||
      old.program != program ||
      old.limits != limits ||
      old.workOrigin != workOrigin;

  @override
  void paint(Canvas canvas, Size size) {
    canvas.drawColor(const Color(0xff181a1f), BlendMode.src);
    final projection = camera.projection(size);
    final min = limits.min, max = limits.max;

    final corners = [
      Vec3(min.x, min.y, min.z), Vec3(max.x, min.y, min.z), //
      Vec3(max.x, max.y, min.z), Vec3(min.x, max.y, min.z),
    ].map(projection.point);
    if (!corners.contains(null)) {
      canvas.drawPath(
        Path()..addPolygon([for (final c in corners) c!], true),
        Paint()..color = const Color(0xff2a2d34),
      );
    }
    const divisions = 14;
    final grid = [
      for (var i = 0; i <= divisions; i++) ...[
        (
          Vec3(min.x + (max.x - min.x) * i / divisions, min.y, min.z),
          Vec3(min.x + (max.x - min.x) * i / divisions, max.y, min.z),
        ),
        (
          Vec3(min.x, min.y + (max.y - min.y) * i / divisions, min.z),
          Vec3(max.x, min.y + (max.y - min.y) * i / divisions, min.z),
        ),
      ],
    ];
    void lines(
      Iterable<(Vec3, Vec3)> segments,
      int count,
      Color color,
      double width,
      Vec3 offset,
    ) => canvas.drawRawPoints(
      PointMode.lines,
      projection.lines(segments, count, offset: offset),
      Paint()
        ..color = color
        ..strokeWidth = width
        ..isAntiAlias = true,
    );

    lines(grid, grid.length, const Color(0xff41454e), 1, Vec3.zero);
    final segments = program?.segments ?? const [];
    for (final (rapid, color) in const [(true, Color(0x8cf57361)), (false, Color(0xf238d99e))]) {
      lines(
        segments.where((s) => s.rapid == rapid).map((s) => (s.from, s.to)),
        segments.length,
        color,
        rapid ? 1 : 1.5,
        workOrigin,
      );
    }
  }
}

/// A cone whose tip is the tip of the tool.
class _ToolPainter extends CustomPainter {
  final Camera camera;
  final Vec3 tool;
  const _ToolPainter(this.camera, this.tool);

  @override
  bool shouldRepaint(_ToolPainter old) => old.camera != camera || old.tool != tool;

  @override
  void paint(Canvas canvas, Size size) {
    const sides = 24, radius = 3.0, height = 14.0;
    final projection = camera.projection(size);
    final tip = projection.point(tool);
    final rim = [
      for (var i = 0; i < sides; i++)
        projection.point(
          tool +
              Vec3(
                radius * math.cos(i * 2 * math.pi / sides),
                radius * math.sin(i * 2 * math.pi / sides),
                height,
              ),
        ),
    ];
    if (tip == null || rim.contains(null)) return;
    final side = Paint()..color = Colors.orange.shade700;
    for (var i = 0; i < sides; i++) {
      canvas.drawPath(Path()..addPolygon([tip, rim[i]!, rim[(i + 1) % sides]!], true), side);
    }
    canvas.drawPath(
      Path()..addPolygon([for (final r in rim) r!], true),
      Paint()..color = Colors.orange.shade300,
    );
  }
}
