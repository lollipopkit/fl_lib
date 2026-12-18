import 'package:fl_lib/fl_lib.dart';
import 'package:material_ui/material_ui.dart';
import 'package:window_manager/window_manager.dart';

class CustomAppBar extends StatelessWidget implements PreferredSizeWidget {
  /// System status bar height
  static final sysStatusBarHeight = isDesktop ? kWindowCaptionHeight : 0.0;

  const CustomAppBar({
    super.key,
    this.title,
    this.actions,
    // Left, which is where a title that is more than one line has to be
    // anyway: a centred `Column` puts a name over a subtitle of a different
    // width and lines up neither of their edges with anything else on the bar.
    // Null would hand the answer to the platform, and the platform's answer
    // differs between iOS and Android for the same page.
    this.centerTitle = false,
    this.leading,
    this.leadingWidth,
    this.titleSpacing,
    this.backgroundColor,
    this.bottom,
    this.scrolledUnderElevation = 0,
    this.surfaceTintColor = Colors.transparent,
  });

  final Widget? title;
  final List<Widget>? actions;
  final bool? centerTitle;
  final Widget? leading;
  final double? leadingWidth;
  final double? titleSpacing;
  final Color? backgroundColor;
  final PreferredSizeWidget? bottom;
  final double scrolledUnderElevation;
  final Color surfaceTintColor;

  @override
  Widget build(BuildContext context) {
    // At the root of a detail pane there is nothing on the stack to pop, so
    // `AppBar` draws no back button — yet there is still somewhere to go back
    // to: closing the pane hands the width back to the list. Resolved here so
    // that a page never has to know which of the two it is being shown in.
    final closeDetail = leading == null
        ? PaneScope.closeDetailOf(context)
        : null;
    final scaffold = Scaffold.maybeOf(context);
    final hasLeading =
        leading != null ||
        closeDetail != null ||
        (scaffold?.hasDrawer ?? false) ||
        (ModalRoute.of(context)?.impliesAppBarDismissal ?? false);
    final appBarTheme = AppBarTheme.of(context);
    // Material defaults (`leadingWidth: 56` + `titleSpacing: 16`) leave a
    // wide gap beside a narrow chevron back button; tighten only when a
    // leading control is present so root pages keep their 16pt edge inset.
    final effectiveLeadingWidth =
        leadingWidth ??
        appBarTheme.leadingWidth ??
        (hasLeading ? kMinInteractiveDimension : null);
    final isCentered =
        centerTitle ??
        appBarTheme.centerTitle ??
        switch (Theme.of(context).platform) {
          TargetPlatform.iOS || TargetPlatform.macOS =>
            actions == null || actions!.length < 2,
          _ => false,
        };
    final compactTitleSpacing =
        hasLeading &&
        !isCentered &&
        titleSpacing == null &&
        appBarTheme.titleSpacing == null;
    final effectiveTitleSpacing = compactTitleSpacing
        ? 0.0
        : (titleSpacing ?? appBarTheme.titleSpacing);
    final hasTrailing =
        (actions != null && actions!.isNotEmpty) ||
        (scaffold?.hasEndDrawer ?? false);
    // `AppBar` applies `titleSpacing` on both sides of `title`, so when we
    // collapse it to 0 beside a leading button we preserve a trailing margin
    // for left-aligned titles to keep long text off the screen edge or actions.
    final effectiveTitle = title != null && compactTitleSpacing
        ? Padding(
            padding: EdgeInsetsDirectional.only(
              end: hasTrailing ? 8.0 : NavigationToolbar.kMiddleSpacing,
            ),
            child: title,
          )
        : title;
    final bar = AppBar(
      key: key,
      title: effectiveTitle,
      actions: actions,
      centerTitle: centerTitle,
      leading: closeDetail == null
          ? leading
          : BackButton(onPressed: closeDetail),
      leadingWidth: effectiveLeadingWidth,
      titleSpacing: effectiveTitleSpacing,
      backgroundColor: backgroundColor,
      toolbarHeight: appBarHeight,
      bottom: bottom,
      scrolledUnderElevation: scrolledUnderElevation,
      surfaceTintColor: surfaceTintColor,
    );
    // `AppBar` keeps its content inside `MediaQuery.padding`, and the window
    // controls are not in it.
    return WindowControlsInset(child: bar);
  }

  @override
  Size get preferredSize {
    return calcPreferredSize(bottomWidgetH: bottom?.preferredSize.height);
  }

  static const double appBarHeight = kToolbarHeight - 10;

  static Size calcPreferredSize({double? bottomWidgetH}) {
    bottomWidgetH ??= 0;
    return Size.fromHeight(appBarHeight + bottomWidgetH);
  }
}
