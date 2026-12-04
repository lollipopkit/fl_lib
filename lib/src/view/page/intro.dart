import 'dart:async';
import 'dart:math' as math;

import 'package:fl_lib/fl_lib.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/rendering.dart' show ScrollDirection;
import 'package:flutter/scheduler.dart' show SchedulerPhase;
import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';

typedef IntroPageBuilder = Widget Function(BuildContext ctx, double padTop);

final class IntroPageArgs {
  final List<Widget> pages;
  final void Function(BuildContext context) onDone;

  /// Width of the content column the pages lay themselves out in.
  ///
  /// The bottom bar is bounded by it too, so the progress and the navigation
  /// buttons line up with the edges of the page content instead of drifting to
  /// the window edges. Pass whatever the pages use.
  final double maxWidth;

  /// Optional per-page gate for the Next / Done button and forward swiping.
  /// When non-null and its current value is `false`, Next / Done is disabled
  /// and swiping forward is locked until it becomes `true`; swiping back
  /// stays.
  final ValueListenable<bool>? Function(int page)? canProceed;

  /// Optional per-page commit hook invoked when advancing past [page] via
  /// Next / Done (not when a page calls [IntroPage.nextOf] to skip itself).
  /// Pages with a non-null hook also lock swiping forward so users cannot
  /// bypass the hook by swiping past the page. Return `false` to stay.
  final Future<bool> Function()? Function(int page)? onBeforeNext;

  const IntroPageArgs({
    required this.pages,
    required this.onDone,
    this.maxWidth = UIs.pageColumnWidth,
    this.canProceed,
    this.onBeforeNext,
  });
}

final class IntroPage extends StatefulWidget {
  final IntroPageArgs args;

  const IntroPage({
    super.key,
    required this.args,
  });

  /// Advances the enclosing [IntroPage] to the next step (or finishes if on the
  /// last step), bypassing [IntroPageArgs.canProceed] (for explicit skip actions).
  static void nextOf(BuildContext context) {
    final state = context.findAncestorStateOfType<_IntroPageState>();
    state?._advanceBypass();
  }

  /// Finishes the enclosing [IntroPage] immediately via [IntroPageArgs.onDone].
  static void finishOf(BuildContext context) {
    final state = context.findAncestorStateOfType<_IntroPageState>();
    state?._finishNow();
  }

  @override
  State<IntroPage> createState() => _IntroPageState();

  static const route = AppRouteArg<void, IntroPageArgs>(
    page: IntroPage.new,
    path: '/intro',
  );

  static Widget title({
    IconData? icon,
    String? text,
    bool big = false,
    Widget? mark,
  }) {
    assert(icon != null || text != null);

    Widget child;
    if (icon != null) {
      child = Icon(icon, size: big ? 41 : null);
    } else if (text != null) {
      // The mark rides the last line of the title rather than sitting after
      // the block: a heading is one or two lines depending on the width it is
      // given, and beside the block it would sit against the shorter of them.
      child = Row(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.end,
        children: [
          Flexible(
            child: Text(
              text,
              style: big
                  ? const TextStyle(fontSize: 41, fontWeight: FontWeight.w500)
                  : UIs.textGrey,
            ),
          ),
          if (mark case final mark?) ...[const SizedBox(width: 9), mark],
        ],
      );
    } else {
      child = const SizedBox();
    }
    if (!big) {
      child = Padding(
        padding: const EdgeInsets.symmetric(vertical: 13),
        child: child,
      );
    }
    return Center(child: child);
  }
}

final class _IntroPageState extends State<IntroPage> {
  final _pageController = PageController();
  final _currentPage = 0.vn;
  var _physicsRev = 0;
  var _physicsNeedsSync = false;
  late _BarrierPhysics _barrier = _makeBarrier();

  _BarrierPhysics _makeBarrier() => _BarrierPhysics(
    barrier: () => _firstForwardBarrier(_barrierStartPage),
    movingOn: () => _movingOn,
    programmaticBack: () => _programmaticBack,
    onBlocked: () => _physicsNeedsSync = true,
    rev: _physicsRev,
  );

  void _syncCanDragAfterTransition() {
    if (!_physicsNeedsSync) return;
    _physicsNeedsSync = false;
    if (!mounted) return;
    // Trigger Scrollable to re-evaluate `shouldAcceptUserOffset` during the
    // layout phase (`RawGestureDetector` forbids `setCanDrag` outside layout).
    setState(() {
      _physicsRev++;
      _barrier = _makeBarrier();
    });
  }

  /// Next or [IntroPage.nextOf] is turning the page: past what a swipe may.
  var _movingOn = false;
  var _programmaticBack = false;
  var _pageGen = 0;

  /// Last page index the scroll settled on; a forward swipe is not committed
  /// until scrolling settles ([ScrollEndNotification]), so closing a gate on
  /// [_settledPage] mid-drag or mid-fling still settles back on the gated page.
  var _settledPage = 0;
  var _scrolling = false;
  var _userDragging = false;
  var _snappingBack = false;
  var _snapGen = 0;
  var _disposed = false;
  final _unsettled = false.vn;
  final _watchedGates = <ValueListenable<bool>>[];

  int get _barrierStartPage => _scrolling ? _settledPage : _currentPage.value;

  void _setScrollState({bool? scrolling, bool? snappingBack}) {
    if (scrolling != null) _scrolling = scrolling;
    if (snappingBack != null) _snappingBack = snappingBack;
    if (_disposed || !mounted) return;
    final unsettled = _scrolling || _snappingBack;
    if (_unsettled.value == unsettled) return;
    if (WidgetsBinding.instance.schedulerPhase == SchedulerPhase.persistentCallbacks) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (_disposed || !mounted) return;
        final latest = _scrolling || _snappingBack;
        if (_unsettled.value != latest) _unsettled.value = latest;
      });
    } else {
      _unsettled.value = unsettled;
    }
  }

  /// Read through, never cached. The caller rebuilds these args whenever the
  /// layout changes — a rotation, a resized window, a keyboard appearing — and
  /// a copy taken at the first build would pin the page to whatever the first
  /// frame happened to measure. On desktop that frame is often before the
  /// window has its real size.
  IntroPageArgs get _args => widget.args;

  int get _pageCount => _args.pages.length;

  static const _switchDuration = Duration(milliseconds: 377);
  static const _switchCurve = Curves.easeOutCubic;
  static const _barHeight = 61.6;
  static const _progressHeight = 3.0;

  @override
  void didUpdateWidget(covariant IntroPage oldWidget) {
    super.didUpdateWidget(oldWidget);
    final page = _currentPage.value;
    final oldPages = oldWidget.args.pages;
    final newPages = _args.pages;
    final stepChanged =
        oldPages.length != newPages.length ||
        page >= newPages.length ||
        page >= oldPages.length ||
        !Widget.canUpdate(oldPages[page], newPages[page]);
    if (stepChanged) {
      _pageGen++;
      _activeHookToken = null;
      if (newPages.isEmpty) {
        _currentPage.value = 0;
        _settledPage = 0;
      } else if (page >= newPages.length) {
        _currentPage.value = newPages.length - 1;
        _settledPage = _currentPage.value;
      }
    }
    if (_scrolling) _syncGateListeners();
  }

  @override
  void dispose() {
    _disposed = true;
    _clearGateListeners();
    _unsettled.dispose();
    _pageController.dispose();
    _currentPage.dispose();
    super.dispose();
  }

  void _clearGateListeners() {
    for (final gate in _watchedGates) {
      gate.removeListener(_onGateChanged);
    }
    _watchedGates.clear();
  }

  void _syncGateListeners() {
    final start = _barrierStartPage;
    final end = math.min(_pageCount - 1, math.max(start, _currentPage.value));
    final next = <ValueListenable<bool>>[];
    for (var i = start; i <= end; i++) {
      final gate = _args.canProceed?.call(i);
      if (gate != null && !next.contains(gate)) next.add(gate);
    }
    if (listEquals(_watchedGates, next)) return;
    _clearGateListeners();
    for (final gate in next) {
      gate.addListener(_onGateChanged);
      _watchedGates.add(gate);
    }
  }

  void _onGateChanged() {
    if (!mounted || !_scrolling || _userDragging || _movingOn || _programmaticBack || _snappingBack) return;
    _enforceBarrierOnFling();
  }

  bool _enforceBarrierOnFling() {
    if (!mounted || !_pageController.hasClients || _movingOn || _programmaticBack) return false;
    final pos = _pageController.position;
    final viewport = pos.viewportDimension;
    if (viewport <= 0) return false;
    final barrier = _firstForwardBarrier(_barrierStartPage);
    if (barrier == null) return false;
    final limit = barrier * viewport;
    if (pos.pixels <= limit + precisionErrorTolerance) return false;
    // Defer past the current `ScrollPosition.beginActivity` call so
    // `animateToPage` is not overwritten by a pending `IdleScrollActivity`.
    scheduleMicrotask(_snapBackToBarrier);
    return true;
  }

  Future<void> _snapBackToBarrier() async {
    if (_disposed ||
        !mounted ||
        !_pageController.hasClients ||
        _snappingBack ||
        _movingOn ||
        _programmaticBack ||
        _userDragging) {
      return;
    }
    final pos = _pageController.position;
    final viewport = pos.viewportDimension;
    if (viewport <= 0) return;
    final page = _firstForwardBarrier(_barrierStartPage);
    if (page == null || pos.pixels <= page * viewport + precisionErrorTolerance) {
      if (!pos.isScrollingNotifier.value && !_userDragging) {
        _setScrollState(scrolling: false);
        _settledPage = _currentPage.value;
        _clearGateListeners();
      }
      return;
    }
    final myGen = ++_snapGen;
    _setScrollState(scrolling: true, snappingBack: true);
    try {
      await _pageController.animateToPage(
        page,
        duration: context.motion(_switchDuration),
        curve: _switchCurve,
      );
    } finally {
      if (myGen == _snapGen) {
        _setScrollState(snappingBack: false);
        if (mounted && _pageController.hasClients) {
          final pos = _pageController.position;
          final viewport = pos.viewportDimension;
          final targetPixels = page * viewport;
          final currentBarrier = _firstForwardBarrier(_settledPage);
          final barrierStillAllows = currentBarrier == null || page <= currentBarrier;
          final atTarget = viewport > 0 && (pos.pixels - targetPixels).abs() <= precisionErrorTolerance;
          final stillMoving = pos.isScrollingNotifier.value;
          if (atTarget && barrierStillAllows && !stillMoving) {
            _setScrollState(scrolling: false);
            _userDragging = false;
            _settledPage = page;
            _clearGateListeners();
          } else {
            // Interrupted, still running a ballistic correction, or an earlier
            // gate closed during snap-back: keep `_scrolling` active and
            // preserve the original `_settledPage` while a correction runs,
            // but settle if scrolling has stopped at a legal position so
            // `_unsettled` cannot get stuck.
            if (!stillMoving && !_userDragging && !_enforceBarrierOnFling()) {
              _setScrollState(scrolling: false);
              _settledPage = _currentPage.value;
              _clearGateListeners();
            } else {
              _syncGateListeners();
            }
          }
        }
      }
    }
  }

  bool _onScrollNotification(ScrollNotification notification) {
    if (notification.depth != 0) return false;
    if (notification is ScrollStartNotification) {
      if (notification.dragDetails != null) {
        // User touched / grabbed the PageView: cancel any in-flight snap-back
        // ownership and keep the barrier active against the original settled page.
        _snapGen++;
        _setScrollState(scrolling: true, snappingBack: false);
        _userDragging = true;
        _syncGateListeners();
      } else if (!_movingOn && !_programmaticBack && !_snappingBack) {
        _setScrollState(scrolling: true);
        _userDragging = false;
        _syncGateListeners();
      }
    } else if (notification is ScrollUpdateNotification) {
      _userDragging = notification.dragDetails != null;
      if (!_movingOn && !_programmaticBack && !_snappingBack) {
        _syncGateListeners();
        if (!_userDragging) _enforceBarrierOnFling();
      }
    } else if (notification is OverscrollNotification) {
      _userDragging = notification.dragDetails != null;
      if (!_movingOn && !_programmaticBack && !_snappingBack && !_userDragging) {
        _enforceBarrierOnFling();
      }
    } else if (notification is UserScrollNotification) {
      if (notification.direction == ScrollDirection.idle) {
        _userDragging = false;
      }
    } else if (notification is ScrollEndNotification) {
      _userDragging = false;
      if (_snappingBack) return false;
      if (!_movingOn && !_programmaticBack && _enforceBarrierOnFling()) return false;
      if (!_movingOn && !_programmaticBack && _pageController.hasClients) {
        final pos = _pageController.position;
        final viewport = pos.viewportDimension;
        final page = _currentPage.value;
        if (viewport > 0 && (pos.pixels - page * viewport).abs() > precisionErrorTolerance) {
          // Pointer-scroll emits ScrollEndNotification before Flutter starts
          // the snap ballistic simulation; keep watching the starting gate
          // until the scroll is truly idle at a legal page boundary.
          final checkGen = _snapGen;
          scheduleMicrotask(() {
            if (_disposed || !mounted || _snappingBack || _movingOn || _programmaticBack || checkGen != _snapGen) {
              return;
            }
            if (!_pageController.hasClients) return;
            final cur = _pageController.position;
            if (cur.isScrollingNotifier.value || _userDragging) return;
            if (_enforceBarrierOnFling()) return;
            _setScrollState(scrolling: false);
            _settledPage = _currentPage.value;
            _clearGateListeners();
          });
          return false;
        }
      }
      _setScrollState(scrolling: false);
      _settledPage = _currentPage.value;
      _clearGateListeners();
    }
    return false;
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      body: NotificationListener<ScrollNotification>(
        onNotification: _onScrollNotification,
        child: PageView.builder(
          controller: _pageController,
          pageSnapping: false,
          physics: _barrier,
          itemCount: _pageCount,
          onPageChanged: (index) {
            _pageGen++;
            _activeHookToken = null;
            _currentPage.value = index;
            if (_scrolling) _syncGateListeners();
          },
          itemBuilder: (pageCtx, index) => Listener(
            behavior: HitTestBehavior.translucent,
            onPointerSignal: (event) => _onPointerSignal(context, pageCtx, event),
            child: _args.pages[index],
          ),
        ),
      ),
      bottomNavigationBar: _buildBar(context),
    );
  }

  /// Progress across the top edge, then previous · counter · next in the
  /// content column. One layout at every width: the labels fit a phone.
  Widget _buildBar(BuildContext context) {
    return Material(
      color: Theme.of(context).colorScheme.surface,
      child: SafeArea(
        top: false,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            _buildProgress(context),
            Center(
              child: ConstrainedBox(
                constraints: BoxConstraints(maxWidth: _args.maxWidth),
                child: SizedBox(
                  height: _barHeight,
                  child: Padding(
                    padding: const EdgeInsets.symmetric(horizontal: 13),
                    child: ListenBuilder(
                      listenable: _currentPage,
                      builder: () => Row(
                        children: [
                          Expanded(
                            child: Align(
                              alignment: AlignmentDirectional.centerStart,
                              child: _buildPrevious(context),
                            ),
                          ),
                          _buildCounter(context),
                          Expanded(
                            child: Align(
                              alignment: AlignmentDirectional.centerEnd,
                              child: _buildNext(context),
                            ),
                          ),
                        ],
                      ),
                    ),
                  ),
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }

  /// Faded rather than removed on the first page, so the counter and the next
  /// button do not move when it appears.
  Widget _buildPrevious(BuildContext context) {
    return AnimatedOpacity(
      opacity: hasPre ? 1 : 0,
      duration: context.motion(Durations.short4),
      child: IgnorePointer(
        ignoring: !hasPre,
        child: ExcludeSemantics(
          excluding: !hasPre,
          child: TextButton(
            onPressed: _toPre,
            child: Text(context.libL10n.previous, overflow: TextOverflow.ellipsis),
          ),
        ),
      ),
    );
  }

  Widget _buildNext(BuildContext context) {
    final gate = _pageCount == 0 ? null : _args.canProceed?.call(_currentPage.value);
    return ValBuilder(
      listenable: _unsettled,
      builder: (unsettled) {
        if (gate == null) return _nextButton(context, enabled: !unsettled);
        return ValBuilder(
          listenable: gate,
          builder: (allowed) => _nextButton(context, enabled: !unsettled && allowed),
        );
      },
    );
  }

  Widget _nextButton(BuildContext context, {required bool enabled}) {
    final libL10n = context.libL10n;
    return FilledButton(
      onPressed: enabled ? () => _onTapNext(context) : null,
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Flexible(
            child: Text(
              hasNext ? libL10n.next : libL10n.done,
              overflow: TextOverflow.ellipsis,
            ),
          ),
          UIs.width7,
          Icon(hasNext ? Icons.arrow_forward : Icons.done, size: 18),
        ],
      ),
    );
  }

  double _horizontalScrollDelta(BuildContext context, PointerScrollEvent event) {
    final modifiers = ScrollConfiguration.of(context).pointerAxisModifiers;
    final flipAxes = event.kind == PointerDeviceKind.mouse &&
        HardwareKeyboard.instance.logicalKeysPressed.any(modifiers.contains);
    final raw = flipAxes ? event.scrollDelta.dy : event.scrollDelta.dx;
    return Directionality.of(context) == TextDirection.rtl ? -raw : raw;
  }

  /// First page at or after [fromPage] whose gate is closed or that has an
  /// `onBeforeNext` hook, or `null` when none: forward, a swipe or a pointer
  /// scroll stops there.
  int? _firstForwardBarrier(int fromPage) {
    for (var i = fromPage; i < _pageCount; i++) {
      final allowed = _args.canProceed?.call(i)?.value ?? true;
      final hasCommitHook = _args.onBeforeNext?.call(i) != null;
      if (!allowed || hasCommitHook) return i;
    }
    return null;
  }

  /// Pointer-scroll bypasses [ScrollPhysics.applyBoundaryConditions] via
  /// `forcePixels`, so intercept forward horizontal scroll signals whenever
  /// they would cross a gated or hook-guarded page (either the current page or
  /// an intermediate page). Clamp crossing deltas onto the barrier page, and
  /// route attempts to advance past a hook-guarded current page through
  /// [_onTapNext] to match Next / Done behavior.
  void _onPointerSignal(BuildContext navContext, BuildContext pageCtx, PointerSignalEvent event) {
    if (event is! PointerScrollEvent || !_pageController.hasClients) return;
    final delta = _horizontalScrollDelta(pageCtx, event);
    if (delta <= 0) return;
    final pos = _pageController.position;
    final viewport = pos.viewportDimension;
    if (viewport <= 0) return;
    final page = _barrierStartPage;
    final locked = _advancing || _activeHookToken != null;
    final barrier = locked ? page : _firstForwardBarrier(page);
    if (barrier == null) return;
    final limit = barrier * viewport;
    if (pos.pixels + delta <= limit) return;
    GestureBinding.instance.pointerSignalResolver.register(event, (_) {
      if (!mounted || !_pageController.hasClients) return;
      final curPos = _pageController.position;
      final curViewport = curPos.viewportDimension;
      if (curViewport <= 0) return;
      final curPage = _barrierStartPage;
      final curAllowed = _args.canProceed?.call(curPage)?.value ?? true;
      final curHasHook = _args.onBeforeNext?.call(curPage) != null;
      if (_advancing || _activeHookToken != null || !curAllowed) return;
      if (curHasHook) {
        unawaited(_onTapNext(navContext));
        return;
      }
      final curBarrier = _firstForwardBarrier(curPage);
      if (curBarrier == null) return;
      final clampedDelta = curBarrier * curViewport - curPos.pixels;
      if (clampedDelta > 0) {
        curPos.pointerScroll(clampedDelta);
      }
    });
  }

  var _advancing = false;
  var _nextHookToken = 0;
  int? _activeHookToken;

  Future<void> _onTapNext(BuildContext context) async {
    if (_advancing || _activeHookToken != null || _scrolling || _snappingBack) return;
    final startCount = _pageCount;
    if (startCount == 0) {
      if (context.mounted) _args.onDone(context);
      return;
    }
    final page = _currentPage.value;
    if (page != _settledPage) return;
    final gen = _pageGen;
    if (page < 0 || page >= startCount) return;
    final startWidget = _args.pages[page];
    final startHasNext = hasNext;
    // The gate as it is now, and again once the hook answered.
    bool open() => _args.canProceed?.call(page)?.value ?? true;
    bool sameStep() =>
        !_scrolling &&
        !_snappingBack &&
        _pageGen == gen &&
        _currentPage.value == page &&
        _settledPage == page &&
        _pageCount == startCount &&
        hasNext == startHasNext &&
        page < _args.pages.length &&
        Widget.canUpdate(startWidget, _args.pages[page]);
    if (!open()) return;
    final before = _args.onBeforeNext?.call(page);
    if (before != null) {
      final hookToken = ++_nextHookToken;
      _activeHookToken = hookToken;
      final bool ok;
      try {
        ok = await before();
      } catch (e, s) {
        Loggers.app.warning('IntroPage onBeforeNext failed', e, s);
        return;
      } finally {
        if (_activeHookToken == hookToken) _activeHookToken = null;
      }
      if (!ok || !mounted || _advancing || !sameStep()) return;
    }
    if (!context.mounted || _advancing || !sameStep() || !open()) return;
    _advancing = true;
    try {
      if (hasNext) {
        await _toNext();
      } else {
        _args.onDone(context);
      }
    } finally {
      _advancing = false;
    }
  }

  Future<void> _advanceBypass() async {
    if (_advancing || _activeHookToken != null || !mounted) return;
    _advancing = true;
    try {
      if (hasNext) {
        await _toNext();
      } else {
        _pageGen++;
        _activeHookToken = null;
        _args.onDone(context);
      }
    } finally {
      _advancing = false;
    }
  }

  void _finishNow() {
    if (_advancing || !mounted) return;
    _pageGen++;
    _activeHookToken = null;
    _args.onDone(context);
  }

  Widget _buildCounter(BuildContext context) {
    // `1 / 1` states nothing the page doesn't already show.
    if (_pageCount <= 1) return UIs.placeholder;
    final scheme = Theme.of(context).colorScheme;
    const style = TextStyle(fontSize: 15, fontWeight: FontWeight.w500);
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 9),
      child: Text.rich(
        TextSpan(
          children: [
            TextSpan(text: '${_currentPage.value + 1}'),
            TextSpan(
              text: '/$_pageCount',
              style: TextStyle(color: scheme.onSurfaceVariant),
            ),
          ],
        ),
        style: style.copyWith(fontFeatures: const [FontFeature.tabularFigures()]),
      ),
    );
  }

  /// A track filled to the current page; a hairline when there is one page.
  Widget _buildProgress(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    if (_pageCount <= 1) {
      return Container(height: Hairline.thickness, color: Hairline.color(context));
    }
    return ValBuilder(
      listenable: _currentPage,
      builder: (idx) => TweenAnimationBuilder<double>(
        tween: Tween(end: (idx + 1) / _pageCount),
        duration: context.motion(_switchDuration),
        curve: _switchCurve,
        builder: (_, value, _) => Container(
          height: _progressHeight,
          color: scheme.surfaceContainerHighest,
          alignment: AlignmentDirectional.centerStart,
          child: FractionallySizedBox(
            widthFactor: value,
            child: ColoredBox(color: scheme.primary, child: const SizedBox.expand()),
          ),
        ),
      ),
    );
  }

  Future<void> _toPre() async {
    if (_advancing) return;
    _advancing = true;
    _programmaticBack = true;
    _snapGen++;
    _setScrollState(snappingBack: false);
    try {
      await _pageController.previousPage(
        duration: context.motion(_switchDuration),
        curve: _switchCurve,
      );
    } finally {
      _programmaticBack = false;
      _advancing = false;
      _syncCanDragAfterTransition();
      final stillActive =
          _userDragging || (mounted && _pageController.hasClients && _pageController.position.isScrollingNotifier.value);
      if (!stillActive) {
        _setScrollState(scrolling: false, snappingBack: false);
        if (mounted) {
          _settledPage = _currentPage.value;
          _clearGateListeners();
        }
      } else {
        _setScrollState(scrolling: true, snappingBack: false);
        if (mounted) _syncGateListeners();
      }
    }
  }

  Future<void> _toNext() async {
    _movingOn = true;
    _snapGen++;
    _setScrollState(snappingBack: false);
    try {
      await _pageController.nextPage(
        duration: context.motion(_switchDuration),
        curve: _switchCurve,
      );
    } finally {
      _movingOn = false;
      _syncCanDragAfterTransition();
      final stillActive =
          _userDragging || (mounted && _pageController.hasClients && _pageController.position.isScrollingNotifier.value);
      if (!stillActive) {
        _setScrollState(scrolling: false, snappingBack: false);
        if (mounted) {
          _settledPage = _currentPage.value;
          _clearGateListeners();
        }
      } else {
        _setScrollState(scrolling: true, snappingBack: false);
        if (mounted) _syncGateListeners();
      }
    }
  }

  bool get hasPre => _currentPage.value > 0;
  bool get hasNext => _currentPage.value < _pageCount - 1;
}

/// Swipes forward no further than the [barrier] page (none: anywhere), by a
/// drag or a fling alike, and back freely; [movingOn] (Next,
/// [IntroPage.nextOf], or snapping back to a closed barrier) goes past. One
/// instance reads both live: a [Scrollable] keeps the physics it made its
/// position with while their type stays.
final class _BarrierPhysics extends PageScrollPhysics {
  const _BarrierPhysics({
    required this.barrier,
    required this.movingOn,
    required this.programmaticBack,
    required this.onBlocked,
    required this.rev,
    super.parent,
  });

  final int? Function() barrier;
  final bool Function() movingOn;
  final bool Function() programmaticBack;
  final VoidCallback onBlocked;
  final int rev;

  @override
  _BarrierPhysics applyTo(ScrollPhysics? ancestor) => _BarrierPhysics(
    barrier: barrier,
    movingOn: movingOn,
    programmaticBack: programmaticBack,
    onBlocked: onBlocked,
    rev: rev,
    parent: buildParent(ancestor),
  );

  @override
  bool shouldUpdate(covariant _BarrierPhysics old) {
    if (rev != old.rev) return true;
    return super.shouldUpdate(old);
  }

  @override
  bool shouldAcceptUserOffset(ScrollMetrics position) {
    if (movingOn() || programmaticBack()) {
      onBlocked();
      return false;
    }
    return super.shouldAcceptUserOffset(position);
  }

  @override
  double applyBoundaryConditions(ScrollMetrics position, double value) {
    final page = barrier();
    if (page != null && !movingOn()) {
      final limit = page * position.viewportDimension;
      if (value > limit && value > position.pixels) {
        return value - math.max(position.pixels, limit);
      }
    }
    return super.applyBoundaryConditions(position, value);
  }

  @override
  Simulation? createBallisticSimulation(ScrollMetrics position, double velocity) {
    final page = barrier();
    if (page != null && !movingOn() && position.viewportDimension > 0) {
      final viewport = position.viewportDimension;
      final limit = page * viewport;
      final tol = toleranceFor(position);
      if (position.pixels < position.minScrollExtent ||
          (position.pixels <= position.minScrollExtent + tol.distance && velocity < 0)) {
        return super.createBallisticSimulation(position, velocity);
      }
      if (position.pixels > limit + tol.distance) {
        return ScrollSpringSimulation(spring, position.pixels, limit, 0.0, tolerance: tol);
      }
      if (position.pixels >= limit - tol.distance && velocity > 0) {
        return null;
      }
      // Compute the PageScrollPhysics target page directly and clamp it to
      // `limit` without querying `sim.x(double.infinity)` (which is NaN for
      // underdamped springs).
      var targetPage = position.pixels / viewport;
      if (velocity < -tol.velocity) {
        targetPage -= 0.5;
      } else if (velocity > tol.velocity) {
        targetPage += 0.5;
      }
      final target = math.min(math.max(0.0, targetPage.roundToDouble()) * viewport, limit);
      if ((target - position.pixels).abs() <= tol.distance) return null;
      return ScrollSpringSimulation(spring, position.pixels, target, velocity, tolerance: tol);
    }
    return super.createBallisticSimulation(position, velocity);
  }
}
