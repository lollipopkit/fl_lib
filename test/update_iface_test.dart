import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:dio/dio.dart';
import 'package:fl_lib/fl_lib.dart';
import 'package:fl_lib/src/res/l10n.dart' as lib_res;
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

void main() {
  late HttpClientAdapter original;
  late _StubAdapter stub;

  setUp(() {
    original = myDio.httpClientAdapter;
    stub = _StubAdapter();
    myDio.httpClientAdapter = stub;
    AppUpdate.resetForTest();
    AppUpdateIface.resetForTest();
    Toast.dismissAll();
  });

  tearDown(() {
    myDio.httpClientAdapter = original;
    AppUpdate.resetForTest();
    AppUpdateIface.resetForTest();
    Toast.dismissAll();
  });

  /// Runs a check against [releases].
  ///
  /// Through [WidgetTester.runAsync] because the response arrives on the real
  /// event loop, which the fake-async zone a `testWidgets` body runs in never
  /// pumps.
  Future<void> check(
    WidgetTester tester,
    BuildContext ctx, {
    required List<Map<String, dynamic>> releases,
    required int build,
    bool manual = false,
    bool force = false,
    Widget? Function(BuildContext)? noticeBuilder,
  }) async {
    stub.body = json.encode(releases);
    await tester.runAsync(
      () => AppUpdateIface.doUpdate(
        context: ctx,
        githubReleasesUrl: 'https://example.invalid/releases',
        build: build,
        manual: manual,
        force: force,
        noticeBuilder: noticeBuilder,
      ),
    );
  }

  Future<BuildContext> pumpCtx(WidgetTester tester) async {
    late BuildContext ctx;
    await tester.pumpWidget(
      MaterialApp(
        builder: (context, child) => ToastHost(child: child!),
        home: Scaffold(
          body: Builder(
            builder: (c) {
              ctx = c;
              return const SizedBox();
            },
          ),
        ),
      ),
    );
    return ctx;
  }

  testWidgets('a check with no asset clears what an earlier one published', (
    tester,
  ) async {
    final ctx = await pumpCtx(tester);

    await check(
      tester,
      ctx,
      releases: [_release(tag: 'v1.0.200', assets: _hostAssets('1.0.200'))],
      build: 200,
    );
    expect(
      AppUpdateIface.newestBuild.value,
      200,
      reason: 'an installable build is published',
    );

    await check(
      tester,
      ctx,
      releases: [_release(tag: 'v1.0.300'), _release(tag: 'v1.0.200')],
      build: 200,
    );
    expect(AppUpdateIface.newestBuild.value, isNull);
  });

  testWidgets('the running build is published even with no asset', (
    tester,
  ) async {
    final ctx = await pumpCtx(tester);

    await check(
      tester,
      ctx,
      releases: [_release(tag: 'v1.0.100')],
      build: 100,
    );
    expect(AppUpdateIface.newestBuild.value, 100);
  });

  testWidgets(
    'automatic check stays silent on up-to-date/error/empty and shows toast for normal updates',
    (tester) async {
      final ctx = await pumpCtx(tester);

      await check(
        tester,
        ctx,
        releases: [_release(tag: 'v1.0.100', assets: _hostAssets('1.0.100'))],
        build: 100,
        manual: false,
      );
      await tester.pump();
      expect(find.text(lib_res.l10n.versionUpdated(100)), findsNothing);

      // Empty releases -> silent.
      await check(tester, ctx, releases: const [], build: 100, manual: false);
      await tester.pump();
      expect(find.text(lib_res.l10n.fail), findsNothing);

      // Network failure -> silent.
      stub.error = DioException(
        requestOptions: RequestOptions(path: '/releases'),
        message: 'offline',
      );
      await tester.runAsync(
        () => AppUpdateIface.doUpdate(
          context: ctx,
          githubReleasesUrl: 'https://example.invalid/releases',
          build: 100,
          manual: false,
        ),
      );
      await tester.pump();
      expect(find.text(lib_res.l10n.fail), findsNothing);

      // Normal update available -> shows toast (not modal sheet).
      stub.error = null;
      await check(
        tester,
        ctx,
        releases: [_release(tag: 'v1.0.200', assets: _hostAssets('1.0.200'))],
        build: 100,
        manual: false,
      );
      await tester.pump();
      expect(find.text('v1.0.200'), findsOneWidget);
      expect(find.byType(Dialog), findsNothing);
    },
  );

  testWidgets(
    'manual check handles up-to-date, empty releases, no-asset, error, force, and opens update sheet directly',
    (tester) async {
      final ctx = await pumpCtx(tester);

      // Up to date -> shows info toast.
      await check(
        tester,
        ctx,
        releases: [_release(tag: 'v1.0.100', assets: _hostAssets('1.0.100'))],
        build: 100,
        manual: true,
      );
      await tester.pump();
      expect(find.text(lib_res.l10n.versionUpdated(100)), findsOneWidget);

      // Empty releases (version == null) -> error toast & clears newestBuild.
      Toast.dismissAll();
      await tester.pump();
      await check(tester, ctx, releases: const [], build: 100, manual: true);
      await tester.pump();
      expect(AppUpdateIface.newestBuild.value, isNull);
      expect(find.text(lib_res.l10n.fail), findsOneWidget);

      // Newer release with no asset for this platform -> unavailable toast
      // (must not falsely report up-to-date).
      Toast.dismissAll();
      await tester.pump();
      await check(
        tester,
        ctx,
        releases: [_release(tag: 'v1.0.200')],
        build: 100,
        manual: true,
      );
      await tester.pump();
      expect(find.text(lib_res.l10n.notAvailable), findsOneWidget);
      expect(find.text(lib_res.l10n.versionUpdated(100)), findsNothing);

      // Network failure -> error toast.
      Toast.dismissAll();
      await tester.pump();
      stub.error = DioException(
        requestOptions: RequestOptions(path: '/releases'),
        message: 'offline',
      );
      await tester.runAsync(
        () => AppUpdateIface.doUpdate(
          context: ctx,
          githubReleasesUrl: 'https://example.invalid/releases',
          build: 100,
          manual: true,
        ),
      );
      await tester.pump();
      expect(find.text(lib_res.l10n.fail), findsOneWidget);

      // Forced check on current build (AppUpdateLevel.nil) opens sheet.
      stub.error = null;
      Toast.dismissAll();
      await tester.pump();
      await check(
        tester,
        ctx,
        releases: [_release(tag: 'v1.0.100', assets: _hostAssets('1.0.100'))],
        build: 100,
        force: true,
      );
      await tester.pumpAndSettle();
      expect(find.text('v1.0.100'), findsOneWidget);
      expect(find.text(lib_res.l10n.update), findsOneWidget);
      Navigator.of(ctx).pop();
      await tester.pumpAndSettle();

      // Newer release available -> manual check opens update sheet directly.
      Toast.dismissAll();
      await tester.pump();
      await check(
        tester,
        ctx,
        releases: [_release(tag: 'v1.0.200', assets: _hostAssets('1.0.200'))],
        build: 100,
        manual: true,
      );
      await tester.pumpAndSettle();
      expect(AppUpdateIface.newestBuild.value, 200);
      expect(find.text('v1.0.200'), findsOneWidget);
      expect(find.text(lib_res.l10n.update), findsOneWidget);
    },
  );

  testWidgets(
    're-entrant manual check awaits in-flight auto check, uses latest mounted context, and preserves noticeBuilder',
    (tester) async {
      final showFirst = ValueNotifier(true);
      addTearDown(showFirst.dispose);
      late BuildContext firstCtx;
      late BuildContext secondCtx;

      await tester.pumpWidget(
        MaterialApp(
          builder: (context, child) => ToastHost(child: child!),
          home: Scaffold(
            body: Column(
              children: [
                ValueListenableBuilder<bool>(
                  valueListenable: showFirst,
                  builder: (_, visible, _) => visible
                      ? Builder(
                          builder: (c) {
                            firstCtx = c;
                            return const SizedBox();
                          },
                        )
                      : const SizedBox.shrink(),
                ),
                Builder(
                  builder: (c) {
                    secondCtx = c;
                    return const SizedBox();
                  },
                ),
              ],
            ),
          ),
        ),
      );

      stub.body = json.encode([
        _release(tag: 'v1.0.200', assets: _hostAssets('1.0.200')),
      ]);

      final states = <bool>[];
      void recordState() => states.add(AppUpdateIface.checking.value);
      AppUpdateIface.checking.addListener(recordState);
      addTearDown(() => AppUpdateIface.checking.removeListener(recordState));

      await tester.runAsync(() async {
        final gate = Completer<void>();
        final started = Completer<void>();
        stub.gate = gate;
        stub.started = started;

        final first = AppUpdateIface.doUpdate(
          context: firstCtx,
          githubReleasesUrl: 'https://example.invalid/releases',
          build: 100,
          manual: false,
        );
        expect(AppUpdateIface.checking.value, isTrue);
        await started.future;

        // Second manual call promotes the in-flight check and supplies a fresh
        // context and noticeBuilder.
        var secondDone = false;
        final second = AppUpdateIface.doUpdate(
          context: secondCtx,
          githubReleasesUrl: 'https://example.invalid/releases',
          build: 100,
          manual: true,
          noticeBuilder: (_) => const Text('custom-notice'),
        ).then((_) => secondDone = true);

        // A third non-manual call must not downgrade manual promotion.
        final third = AppUpdateIface.doUpdate(
          context: secondCtx,
          githubReleasesUrl: 'https://example.invalid/releases',
          build: 100,
          manual: false,
        );

        expect(stub.fetchCount, 1);
        expect(secondDone, isFalse);

        // Unmount the first caller's context before the response lands.
        showFirst.value = false;
        await tester.pump();
        expect(firstCtx.mounted, isFalse);

        gate.complete();
        await Future.wait([first, second, third]);
        expect(secondDone, isTrue);
      });

      await tester.pumpAndSettle();
      expect(AppUpdateIface.checking.value, isFalse);
      expect(states, [true, false]);
      // Sheet opened via secondCtx with the promoted noticeBuilder.
      expect(find.text('v1.0.200'), findsOneWidget);
      expect(find.text('custom-notice'), findsOneWidget);
    },
  );
}

/// Assets named so one release matches whichever host the suite runs on.
///
/// `arm64_amd64` satisfies [CpuArch.arm64] and [CpuArch.amd64] alike, and the
/// dmg carries no arch at all, which is what the macOS branch falls back to.
List<Map<String, dynamic>> _hostAssets(String version) => [
  _asset('App-$version.dmg'),
  _asset('App_v${version}_arm64_amd64.apk'),
  _asset('App_v${version}_arm64_amd64.AppImage'),
  _asset('App_v${version}_windows_arm64_amd64.zip'),
];

final class _StubAdapter implements HttpClientAdapter {
  String body = '[]';
  Object? error;
  Completer<void>? gate;
  Completer<void>? started;
  int fetchCount = 0;

  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<Uint8List>? requestStream,
    Future<void>? cancelFuture,
  ) async {
    fetchCount++;
    if (started case final s? when !s.isCompleted) s.complete();
    if (gate case final g?) {
      await g.future;
    }
    if (error case final err?) {
      throw err;
    }
    return ResponseBody.fromString(
      body,
      200,
      headers: {
        Headers.contentTypeHeader: [Headers.jsonContentType],
      },
    );
  }

  @override
  void close({bool force = false}) {}
}

Map<String, dynamic> _release({
  required String tag,
  List<Map<String, dynamic>> assets = const [],
}) {
  return {
    'tag_name': tag,
    'name': tag,
    'draft': false,
    'prerelease': false,
    'body': 'notes',
    'assets': assets,
  };
}

Map<String, dynamic> _asset(String name) {
  return {'name': name, 'browser_download_url': 'https://download/$name'};
}
