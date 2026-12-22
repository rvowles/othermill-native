import 'package:material_ui/material_ui.dart';

/// For numbers that change, so that they don't jump about.
const mono = TextStyle(
  fontFamily: 'Menlo',
  fontFamilyFallback: ['Consolas', 'DejaVu Sans Mono', 'Liberation Mono', 'monospace'],
);

Color warningColor(BuildContext context) => Theme.of(context).brightness == Brightness.dark
    ? Colors.orange.shade300
    : Colors.orange.shade900;

class Section extends StatelessWidget {
  final IconData icon;
  final String title;
  final Widget? trailing;
  final List<Widget> children;
  const Section({
    super.key,
    required this.icon,
    required this.title,
    this.trailing,
    required this.children,
  });

  @override
  Widget build(BuildContext context) => Card(
    child: Padding(
      padding: const EdgeInsets.all(12),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        spacing: 10,
        children: [
          Row(
            spacing: 8,
            children: [
              Icon(icon, size: 18),
              Expanded(child: Text(title, style: Theme.of(context).textTheme.titleSmall)),
              ?trailing,
            ],
          ),
          ...children,
        ],
      ),
    ),
  );
}

/// Text on top of the preview.
class Overlay3D extends StatelessWidget {
  final Widget child;
  const Overlay3D({super.key, required this.child});

  @override
  Widget build(BuildContext context) => Material(
    color: Theme.of(context).colorScheme.surface.withValues(alpha: 0.88),
    borderRadius: BorderRadius.circular(10),
    child: Padding(padding: const EdgeInsets.all(12), child: child),
  );
}
