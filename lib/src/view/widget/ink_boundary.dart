import 'package:material_ui/material_ui.dart';

/// Isolates Material ink features (`ListTile` `tileColor`/`selectedTileColor`,
/// hover, focus, splash) to its own bounds without altering inherited text
/// styling or layout constraints.
///
/// Wrap a scrollable body (`ListView`, `SingleChildScrollView`) sitting beside
/// fixed chrome (search bar, tag strip, header, footer, sheet grip) so tiles
/// scrolled past the viewport edge do not paint ink onto an ancestor [Material]
/// behind that chrome.
final class InkBoundary extends StatelessWidget {
  const InkBoundary({super.key, required this.child});

  final Widget child;

  @override
  Widget build(BuildContext context) {
    final inherited = DefaultTextStyle.of(context);
    return Material(
      type: MaterialType.transparency,
      animationDuration: Duration.zero,
      textStyle: inherited.style,
      child: DefaultTextStyle(
        style: inherited.style,
        textAlign: inherited.textAlign,
        softWrap: inherited.softWrap,
        overflow: inherited.overflow,
        maxLines: inherited.maxLines,
        textWidthBasis: inherited.textWidthBasis,
        textHeightBehavior: inherited.textHeightBehavior,
        child: child,
      ),
    );
  }
}
