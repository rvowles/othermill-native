import 'package:material_ui/material_ui.dart';

import '../app_model.dart';
import 'widgets.dart';

class ConsoleTab extends StatefulWidget {
  final AppModel model;
  const ConsoleTab(this.model, {super.key});

  @override
  State<ConsoleTab> createState() => _ConsoleTabState();
}

class _ConsoleTabState extends State<ConsoleTab> {
  String _filter = '';

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    final lines = [
      for (final line in widget.model.logLines.reversed)
        if (line.text.toLowerCase().contains(_filter)) line,
    ];
    return Padding(
      padding: const EdgeInsets.all(10),
      child: Column(
        spacing: 8,
        children: [
          Row(
            spacing: 8,
            children: [
              Expanded(
                child: TextField(
                  decoration: const InputDecoration(isDense: true, labelText: 'Filter'),
                  onChanged: (text) => setState(() => _filter = text.toLowerCase()),
                ),
              ),
              OutlinedButton(onPressed: widget.model.clearLog, child: const Text('Clear')),
            ],
          ),
          Expanded(
            child: SelectionArea(
              child: ListView.builder(
                // Newest at the bottom, where the list stays unless it is scrolled.
                reverse: true,
                itemCount: lines.length,
                itemBuilder: (context, i) => Text(
                  lines[i].text,
                  style: mono.copyWith(
                    fontSize: 11,
                    color: lines[i].isError
                        ? colors.error
                        : (lines[i].received ? colors.primary : null),
                  ),
                ),
              ),
            ),
          ),
        ],
      ),
    );
  }
}
