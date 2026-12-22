import 'dart:async';
import 'dart:ui' show AppExitResponse;

import 'package:desktop_drop/desktop_drop.dart';
import 'package:file_selector/file_selector.dart';
import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';

import '../app_model.dart';
import '../sleep_halt.dart';
import 'console_tab.dart';
import 'control_tab.dart';
import 'job_tab.dart';
import 'position_panel.dart';
import 'status_bar.dart';
import 'toolpath_view.dart';

Future<void> chooseGCode(AppModel model) async {
  final file = await openFile(
    acceptedTypeGroups: const [
      XTypeGroup(label: 'G-code', extensions: ['nc', 'ngc', 'gcode', 'tap', 'cnc', 'txt']),
      XTypeGroup(label: 'All files'),
    ],
  );
  if (file != null) await model.loadFile(file.path);
}

class HomePage extends StatefulWidget {
  final AppModel model;
  const HomePage(this.model, {super.key});

  @override
  State<HomePage> createState() => _HomePageState();
}

class _HomePageState extends State<HomePage> {
  AppModel get model => widget.model;
  late final AppLifecycleListener _lifecycle;
  late final SleepHalt _sleep;
  bool _dropping = false;
  Future<AppExitResponse>? _exit;

  @override
  void initState() {
    super.initState();
    _lifecycle = AppLifecycleListener(
      onExitRequested: () => _exit ??= _exitRequested().whenComplete(() => _exit = null),
      // The button may never see its release once the window has lost the focus.
      onInactive: model.stopJog,
    );
    _sleep = SleepHalt(model.haltBeforeSleep, model.log);
  }

  @override
  void dispose() {
    _lifecycle.dispose();
    unawaited(_sleep.dispose());
    super.dispose();
  }

  /// The app never ends without having stopped the mill.
  Future<AppExitResponse> _exitRequested() async {
    if (model.active) {
      final quit = await showDialog<bool>(
        context: context,
        builder: (context) => AlertDialog(
          title: const Text('The mill is still running'),
          content: const Text('The axes and the spindle are stopped before the app closes.'),
          actions: [
            TextButton(onPressed: () => Navigator.pop(context, false), child: const Text('Cancel')),
            FilledButton(
              onPressed: () => Navigator.pop(context, true),
              child: const Text('Stop the mill and quit'),
            ),
          ],
        ),
      );
      if (quit != true) return AppExitResponse.cancel;
    }
    await model.disconnect();
    return AppExitResponse.exit;
  }

  @override
  Widget build(BuildContext context) {
    void open() => unawaited(chooseGCode(model));
    return CallbackShortcuts(
      bindings: {
        const SingleActivator(LogicalKeyboardKey.keyO, meta: true): open,
        const SingleActivator(LogicalKeyboardKey.keyO, control: true): open,
      },
      child: Focus(
        autofocus: true,
        child: Scaffold(
          body: ListenableBuilder(
            listenable: model,
            builder: (context, _) => Column(
              children: [
                StatusBar(model),
                if (model.motionLockReason case final reason?) LockBanner(model, reason),
                const Divider(height: 1),
                Expanded(
                  child: Row(
                    children: [
                      Expanded(child: _viewport(context)),
                      const VerticalDivider(width: 1),
                      SizedBox(width: 380, child: _inspector()),
                    ],
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }

  Widget _viewport(BuildContext context) => DropTarget(
    onDragEntered: (_) => setState(() => _dropping = true),
    onDragExited: (_) => setState(() => _dropping = false),
    onDragDone: (details) {
      setState(() => _dropping = false);
      final file = details.files.firstOrNull;
      if (file != null) unawaited(model.loadFile(file.path));
    },
    child: Stack(
      children: [
        Positioned.fill(
          child: ToolpathView(
            program: model.program,
            limits: model.limits,
            workOrigin: model.status.workOrigin,
            tool: model.status.mpos,
          ),
        ),
        Positioned(left: 14, top: 14, child: PositionPanel(model)),
        if (model.program != null)
          Positioned(left: 14, right: 14, bottom: 14, child: ProgramSummary(model)),
        if (_dropping)
          Positioned.fill(
            child: ColoredBox(
              color: Theme.of(context).colorScheme.primary.withValues(alpha: 0.25),
              child: const Center(
                child: Card(
                  child: Padding(
                    padding: EdgeInsets.all(16),
                    child: Text('Drop a G-code file to open it'),
                  ),
                ),
              ),
            ),
          ),
      ],
    ),
  );

  Widget _inspector() => DefaultTabController(
    length: 3,
    child: Column(
      children: [
        const TabBar(
          tabs: [
            Tab(text: 'Control'),
            Tab(text: 'Job & PCB'),
            Tab(text: 'Console'),
          ],
        ),
        Expanded(
          child: TabBarView(
            // A drag on a jog button must not change the tab.
            physics: const NeverScrollableScrollPhysics(),
            children: [ControlTab(model), JobTab(model), ConsoleTab(model)],
          ),
        ),
      ],
    ),
  );
}
