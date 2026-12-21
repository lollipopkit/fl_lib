import 'package:fl_lib/fl_lib.dart';
import 'package:fl_lib/src/res/l10n.dart';
import 'package:flutter/foundation.dart' show ValueListenable, visibleForTesting;
import 'package:material_ui/material_ui.dart';

final class _InFlightUpdate {
  _InFlightUpdate({
    required BuildContext context,
    required this.manual,
    required this.force,
    required this.noticeBuilder,
  }) : contexts = [context];

  final List<BuildContext> contexts;
  bool manual;
  bool force;
  Widget? Function(BuildContext ctx)? noticeBuilder;
  late Future<void> future;

  BuildContext? get latestMountedContext {
    for (var i = contexts.length - 1; i >= 0; i--) {
      if (contexts[i].mounted) return contexts[i];
    }
    return null;
  }
}

abstract final class AppUpdateIface {
  static final newestBuild = ValueNotifier<int?>(null);

  static final _checking = ValueNotifier<bool>(false);

  /// Whether an update check is currently in flight.
  static ValueListenable<bool> get checking => _checking;

  static _InFlightUpdate? _inFlight;

  /// Resets in-memory update check state between tests.
  @visibleForTesting
  static void resetForTest() {
    _inFlight = null;
    _checking.value = false;
    newestBuild.value = null;
  }

  /// Overrides [checking] for widget tests that verify loading indicators.
  @visibleForTesting
  static void setCheckingForTest(bool value) {
    _checking.value = value;
  }

  /// - [manual] shows user-facing feedback for an explicit check: a toast when
  ///   already up to date or when fetching fails, and opens the update sheet
  ///   directly when a newer build is available instead of showing only a
  ///   transient toast.
  /// - [noticeBuilder] is shown above the release notes, for whatever this
  ///   particular app has to say alongside an update — which build the user is
  ///   running, where else it can be had. Returning null shows nothing.
  static Future<void> doUpdate({
    required BuildContext context,
    required String githubReleasesUrl,
    required int build,
    String? storeUrl,
    bool force = false,
    bool beta = false,
    bool manual = false,
    Widget? Function(BuildContext ctx)? noticeBuilder,
  }) {
    if (isWeb) return Future.value();

    final active = _inFlight;
    if (active != null) {
      active.contexts.add(context);
      if (manual) active.manual = true;
      if (force) active.force = true;
      if (noticeBuilder != null) active.noticeBuilder = noticeBuilder;
      return active.future;
    }

    final flight = _InFlightUpdate(
      context: context,
      manual: manual,
      force: force,
      noticeBuilder: noticeBuilder,
    );
    _inFlight = flight;
    flight.future = _runUpdate(
      flight: flight,
      githubReleasesUrl: githubReleasesUrl,
      build: build,
      storeUrl: storeUrl,
    );
    _checking.value = true;
    return flight.future;
  }

  static Future<void> _runUpdate({
    required _InFlightUpdate flight,
    required String githubReleasesUrl,
    required int build,
    required String? storeUrl,
  }) async {
    try {
      try {
        await AppUpdate.fromGitHubReleasesUrl(
          url: githubReleasesUrl,
          build: build,
          storeUrl: storeUrl,
        );
      } catch (e, s) {
        Loggers.app.warning('Check update failed', e, s);
        if (flight.manual) {
          Toast.error(l10n.fail, body: '$e', tag: 'app_update');
        }
        return;
      }

      final result = AppUpdate.version;
      if (result == null) {
        Loggers.app.warning('Update not available on ${Pfs.type}');
        newestBuild.value = null;
        if (flight.manual) {
          Toast.error(l10n.fail, tag: 'app_update');
        }
        return;
      }

      final newest = result.$1;
      final fileUrl = AppUpdate.url;

      // Only a build that can be installed from here, or the one already
      // running, belongs on screen. The settings page reads "click to update"
      // off [newestBuild], so publishing a version with no asset for this
      // platform would put a tap there with nothing behind it.
      //
      // Cleared rather than left alone in that case: this notifier outlives the
      // check, so an earlier one that did find an asset would otherwise keep
      // offering that build after it stopped being on offer. A null [fileUrl]
      // means no release carries an asset for this platform at all, so there is
      // nothing left to point at.
      newestBuild.value = fileUrl != null || newest <= build ? newest : null;

      if (!flight.force && newest <= build) {
        Loggers.app.info('Update ignored: $build >= $newest');
        if (flight.manual) {
          Toast.info(l10n.versionUpdated(build), tag: 'app_update');
        }
        return;
      }
      Loggers.app.info('Update available: $newest');

      if (fileUrl == null) {
        // A newer build exists, but no release carries an asset for this
        // platform — an arch the project does not ship, in practice. Silence is
        // deliberate for automatic checks: there is nothing the user could act
        // on, and the state does not clear on its own, so a notice would repeat
        // on every launch.
        Loggers.app.warning('No update asset for ${Pfs.type} at build $newest');
        if (flight.manual) {
          Toast.info(
            l10n.notAvailable,
            body: AppUpdate.versionName ?? 'v1.0.$newest',
            tag: 'app_update',
          );
        }
        return;
      }

      final changelog = AppUpdate.changelog ?? '~';
      final notes = AppUpdate.releaseNotes;
      final title = AppUpdate.versionName ?? 'v1.0.$newest';

      final ctx = flight.latestMountedContext;
      if (ctx == null || !ctx.mounted) return;
      final size = MediaQuery.sizeOf(ctx);

      void showUpdateSheet([bool forced = false]) {
        ctx.showSheet(
          title: title,
          childBuilder: (sheetCtx) {
            final notice = flight.noticeBuilder?.call(sheetCtx);
            return SizedBox(
              width: size.width * 0.8,
              child: SingleChildScrollView(
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    if (notice != null) ...[notice, const SizedBox(height: 13)],
                    _changelogView(sheetCtx, changelog, notes),
                  ],
                ),
              ),
            );
          },
          dismissible: !forced,
          actions: [
            TextButton(
              onPressed: () {
                if (!forced) ctx.popSheet();
                _doUpdate(ctx, fileUrl);
              },
              child: Text(l10n.update),
            ),
          ],
        );
      }

      switch (result.$2) {
        case AppUpdateLevel.normal:
          if (flight.manual) {
            showUpdateSheet();
          } else {
            Toast.show(
              title,
              level: ToastLevel.info,
              tag: 'app_update',
              // Longer than the default: an update notice whose button is gone
              // after three seconds is a notice the user cannot act on.
              duration: const Duration(seconds: 10),
              action: ToastAction(label: l10n.update, onTap: showUpdateSheet),
            );
          }
        case AppUpdateLevel.recommended:
          showUpdateSheet();
        case AppUpdateLevel.forced:
          showUpdateSheet(true);
        case AppUpdateLevel.nil:
          if (flight.force) {
            showUpdateSheet();
          } else if (flight.manual) {
            Toast.info(l10n.versionUpdated(build), tag: 'app_update');
          }
      }
    } finally {
      if (identical(_inFlight, flight)) {
        _inFlight = null;
      }
      _checking.value = false;
    }
  }

  /// The notes of every version the user is about to skip over.
  ///
  /// Each version is one collapsed row, the way a finished tool call is one row
  /// in the agent view: several release bodies at full length would push the
  /// update button off the screen. Only the version being installed is open,
  /// since that is the one the user came for.
  static Widget _changelogView(
    BuildContext context,
    String changelog,
    List<AppUpdateReleaseNote> notes,
  ) {
    // One version, or a source that has no per-version notes (the JSON
    // manifest): the sheet title already names it, so an expander would only
    // hide the text behind a tap.
    if (notes.length <= 1) return SimpleMarkdown(data: changelog);

    final theme = Theme.of(context);
    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        for (final (idx, note) in notes.indexed)
          ExpandTile(
            initiallyExpanded: idx == 0,
            tilePadding: EdgeInsets.zero,
            childrenPadding: const EdgeInsets.only(bottom: 11),
            title: Row(
              children: [
                Expanded(
                  child: Text(
                    note.title,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: theme.textTheme.bodyMedium,
                  ),
                ),
                if (note.date != null)
                  Text(
                    note.date!.ymd(),
                    style: theme.textTheme.bodySmall?.copyWith(
                      color: theme.colorScheme.onSurfaceVariant,
                    ),
                  ),
              ],
            ),
            children: [SimpleMarkdown(data: note.body)],
          ),
      ],
    );
  }

  static Future<void> _doUpdate(BuildContext context, String url) async {
    switch (Pfs.type) {
      case Pfs.windows || Pfs.linux || Pfs.ios || Pfs.macos || Pfs.android:
        await url.launchUrl();
        break;
      default:
        context.showSheet(
          title: 'Error',
          child: Text('Unsupported platform: ${Pfs.type}'),
        );
        break;
    }
  }
}
