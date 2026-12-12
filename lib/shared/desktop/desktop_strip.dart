import 'package:flutter/widgets.dart';

import 'desktop_metrics.dart';
import 'desktop_symbols.dart';
import 'desktop_theme.dart';

/// A line under the window's toolbar: something about the whole window,
/// with what can be done about it.
class DesktopStrip extends StatelessWidget {
  const DesktopStrip({super.key, required this.text, required this.actions});

  final String text;
  final List<Widget> actions;

  @override
  Widget build(BuildContext context) {
    final colors = context.desktopColors;
    return Semantics(
      container: true,
      liveRegion: true,
      child: DecoratedBox(
        decoration: BoxDecoration(
          color: colors.groupBox,
          border: Border(
            bottom: BorderSide(color: colors.separator, width: 0.5),
          ),
        ),
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
          child: Row(
            spacing: 8,
            children: [
              DesktopIcon(
                DesktopSymbol.info,
                size: 14,
                color: colors.accentIcon,
              ),
              Expanded(
                child: Text(
                  text,
                  style: TextStyle(
                    fontSize: DesktopMetrics.secondarySize,
                    color: colors.text,
                  ),
                ),
              ),
              ...actions,
            ],
          ),
        ),
      ),
    );
  }
}
