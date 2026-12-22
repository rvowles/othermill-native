import 'dart:async';

import 'package:file_selector/file_selector.dart';
import 'package:material_ui/material_ui.dart';

import '../app_model.dart';
import '../pcb2gcode.dart';
import 'home_page.dart';
import 'widgets.dart';

class JobTab extends StatelessWidget {
  final AppModel model;
  const JobTab(this.model, {super.key});

  @override
  Widget build(BuildContext context) {
    final (sent, total) = model.progress;
    return ListView(
      padding: const EdgeInsets.all(10),
      children: [
        Section(
          icon: Icons.play_circle,
          title: 'Milling job',
          trailing: OutlinedButton(
            onPressed: model.streaming ? null : () => unawaited(chooseGCode(model)),
            child: const Text('Open G-code…'),
          ),
          children: [
            _choice(
              'Tool',
              model.tool,
              model.library.tools.where((t) => t.isMillable),
              (t) => t.name,
              model.selectTool,
            ),
            _choice(
              'Material',
              model.laminate,
              model.library.laminates,
              (l) => l.name,
              model.selectLaminate,
            ),
            if (model.streaming && total > 0) ...[
              LinearProgressIndicator(value: sent / total),
              Text('Line $sent of $total sent'),
            ] else if (model.parsing)
              const Text('Reading the file…'),
            for (final issue in model.programIssues)
              Text(issue, style: TextStyle(color: Theme.of(context).colorScheme.error)),
            FilledButton.icon(
              onPressed: model.canStart ? () => unawaited(model.startJob()) : null,
              icon: const Icon(Icons.play_arrow),
              label: const Text('Start'),
            ),
            Row(
              spacing: 6,
              children: [
                Expanded(
                  child: OutlinedButton(
                    onPressed: model.streaming ? model.pause : null,
                    child: const Text('Pause'),
                  ),
                ),
                Expanded(
                  child: OutlinedButton(
                    onPressed: model.canResume ? model.resume : null,
                    child: const Text('Resume'),
                  ),
                ),
              ],
            ),
            OutlinedButton(
              onPressed: model.streaming || model.spindleRunning ? model.cancelJob : null,
              child: const Text('Cancel and raise the tool'),
            ),
          ],
        ),
        PcbSection(model),
      ],
    );
  }

  static Widget _choice<T>(
    String label,
    T value,
    Iterable<T> values,
    String Function(T) name,
    void Function(T) onChanged,
  ) => DropdownButtonFormField<T>(
    isExpanded: true,
    decoration: InputDecoration(labelText: label, isDense: true),
    initialValue: value,
    items: [
      for (final v in values)
        DropdownMenuItem(
          value: v,
          child: Text(name(v), overflow: TextOverflow.ellipsis),
        ),
    ],
    onChanged: (v) => v == null ? null : onChanged(v),
  );
}

class PcbSection extends StatefulWidget {
  final AppModel model;
  const PcbSection(this.model, {super.key});

  @override
  State<PcbSection> createState() => _PcbSectionState();
}

class _PcbSectionState extends State<PcbSection> with AutomaticKeepAliveClientMixin {
  final _front = TextEditingController(),
      _back = TextEditingController(),
      _drill = TextEditingController();
  final _program = TextEditingController(text: Pcb2gcode.defaultPath);
  final _output = TextEditingController(text: Pcb2gcode.defaultOutput);

  // What was typed must survive a change of the tab.
  @override
  bool get wantKeepAlive => true;

  @override
  void dispose() {
    for (final c in [_front, _back, _drill, _program, _output]) {
      c.dispose();
    }
    super.dispose();
  }

  Widget _field(String label, TextEditingController text, {List<String>? choose}) => TextField(
    controller: text,
    style: const TextStyle(fontSize: 13),
    decoration: InputDecoration(
      labelText: label,
      isDense: true,
      suffixIcon: choose == null
          ? null
          : IconButton(
              tooltip: 'Choose a file',
              icon: const Icon(Icons.folder_open, size: 18),
              onPressed: () async {
                final file = await openFile(
                  acceptedTypeGroups: [
                    XTypeGroup(label: label, extensions: choose),
                    const XTypeGroup(label: 'All files'),
                  ],
                );
                if (file != null) text.text = file.path;
              },
            ),
    ),
  );

  @override
  Widget build(BuildContext context) {
    super.build(context);
    final model = widget.model;
    return Section(
      icon: Icons.memory,
      title: 'Circuit board (pcb2gcode)',
      children: [
        _field('Front (Gerber)', _front, choose: const ['gbr', 'gtl']),
        _field('Back (Gerber)', _back, choose: const ['gbr', 'gbl']),
        _field('Drill (Excellon)', _drill, choose: const ['drl', 'xln', 'exc']),
        _field('pcb2gcode program', _program),
        _field('Output directory', _output),
        FilledButton(
          onPressed: model.pcbRunning || model.streaming
              ? null
              : () => unawaited(
                  model.generatePcb(
                    PcbInputs(front: _front.text, back: _back.text, drill: _drill.text),
                    _program.text,
                    _output.text,
                  ),
                ),
          child: Text(model.pcbRunning ? 'Generating…' : 'Generate'),
        ),
        if (model.pcbMessage.isNotEmpty) SelectableText(model.pcbMessage),
      ],
    );
  }
}
