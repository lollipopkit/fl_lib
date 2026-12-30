import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:dio/dio.dart';
import 'package:fl_lib/src/core/dio.dart';
import 'package:fl_lib/src/core/utils/platform/arch.dart';
import 'package:fl_lib/src/core/utils/platform/base.dart';
import 'package:fl_lib/src/model/update.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:logging/logging.dart';

void main() {
  setUp(() {
    AppUpdate.resetForTest();
  });

  tearDown(() {
    AppUpdate.resetForTest();
  });

  test('github stable release uses release body and platform asset', () {
    AppUpdate.fromGitHubReleasesStr(
      raw: _githubRaw([
        _release(
          tag: 'v1.0.3',
          body: 'stable body',
          assets: [
            _asset('ServerBox_v1.0.3_arm64.apk'),
          ],
        ),
      ]),
      build: 1,
      platform: Pfs.android,
      arch: CpuArch.arm64,
    );

    expect(AppUpdate.version, (3, AppUpdateLevel.normal));
    expect(AppUpdate.changelog, 'stable body');
    expect(AppUpdate.url, 'https://download/ServerBox_v1.0.3_arm64.apk');
  });

  test('github release notes cover every version newer than current', () {
    AppUpdate.fromGitHubReleasesStr(
      raw: _githubRaw([
        _release(
          tag: 'v1.0.5',
          body: 'five',
          publishedAt: '2026-08-14T10:00:00Z',
          assets: [_asset('ServerBox_v1.0.5_arm64.apk')],
        ),
        _release(tag: 'v1.0.3', body: 'three'),
        _release(tag: 'v1.0.4', body: 'four'),
        // Already installed, and older than that: not news.
        _release(tag: 'v1.0.2', body: 'two'),
        _release(tag: 'v1.0.1', body: 'one'),
      ]),
      build: 2,
      platform: Pfs.android,
      arch: CpuArch.arm64,
    );

    expect(AppUpdate.versionName, 'v1.0.5');
    expect(
      AppUpdate.releaseNotes.map((e) => e.title).toList(),
      ['v1.0.5', 'v1.0.4', 'v1.0.3'],
    );
    expect(AppUpdate.releaseNotes.map((e) => e.body).toList(),
        ['five', 'four', 'three']);
    expect(AppUpdate.releaseNotes.first.date, DateTime.utc(2026, 8, 14, 10));
    expect(AppUpdate.releaseNotes.last.date, isNull);
    expect(
      AppUpdate.changelog,
      '## v1.0.5\n\nfive\n\n## v1.0.4\n\nfour\n\n## v1.0.3\n\nthree',
    );
  });

  test('github release notes skip drafts and empty bodies', () {
    AppUpdate.fromGitHubReleasesStr(
      raw: _githubRaw([
        _release(
          tag: 'v1.0.5',
          body: 'five',
          assets: [_asset('ServerBox_v1.0.5_arm64.apk')],
        ),
        _release(tag: 'v1.0.4', body: '  '),
        _release(tag: 'v1.0.3'),
        _release(tag: 'v1.0.6', body: 'six', draft: true),
      ]),
      build: 2,
      platform: Pfs.android,
      arch: CpuArch.arm64,
    );

    expect(AppUpdate.version, (5, AppUpdateLevel.normal));
    expect(AppUpdate.releaseNotes.map((e) => e.title).toList(), ['v1.0.5']);
    expect(AppUpdate.changelog, 'five');
  });

  test('github release notes exclude prereleases on stable channel', () {
    AppUpdate.fromGitHubReleasesStr(
      raw: _githubRaw([
        _release(
          tag: 'v1.0.5',
          body: 'five',
          assets: [_asset('ServerBox_v1.0.5_arm64.apk')],
        ),
        _release(tag: 'v1.0.4', body: 'four beta', prerelease: true),
        _release(tag: 'v1.0.3', body: 'three'),
      ]),
      build: 2,
      platform: Pfs.android,
      arch: CpuArch.arm64,
    );

    expect(
      AppUpdate.releaseNotes.map((e) => e.title).toList(),
      ['v1.0.5', 'v1.0.3'],
    );
  });

  test('github beta channel keeps prereleases in release notes', () {
    AppUpdate.chan = AppUpdateChan.beta;
    AppUpdate.fromGitHubReleasesStr(
      raw: _githubRaw([
        _release(
          tag: 'v1.0.5',
          body: 'five beta',
          prerelease: true,
          assets: [_asset('ServerBox_v1.0.5_arm64.apk')],
        ),
        _release(tag: 'v1.0.4', body: 'four'),
        _release(tag: 'v1.0.3', body: 'three'),
      ]),
      build: 3,
      platform: Pfs.android,
      arch: CpuArch.arm64,
    );

    expect(
      AppUpdate.releaseNotes.map((e) => e.title).toList(),
      ['v1.0.5', 'v1.0.4'],
    );
  });

  test('github release notes stop at the release being offered', () {
    // The newest stable is 4; a newer prerelease exists but this channel is
    // not being offered it, so its notes have no place in the dialog.
    AppUpdate.fromGitHubReleasesStr(
      raw: _githubRaw([
        _release(tag: 'v1.0.5', body: 'five beta', prerelease: true),
        _release(
          tag: 'v1.0.4',
          body: 'four',
          assets: [_asset('ServerBox_v1.0.4_arm64.apk')],
        ),
      ]),
      build: 3,
      platform: Pfs.android,
      arch: CpuArch.arm64,
    );

    expect(AppUpdate.version, (4, AppUpdateLevel.normal));
    expect(AppUpdate.releaseNotes.map((e) => e.title).toList(), ['v1.0.4']);
  });

  test('github release notes are empty when up to date', () {
    AppUpdate.fromGitHubReleasesStr(
      raw: _githubRaw([
        _release(
          tag: 'v1.0.3',
          body: 'three',
          assets: [_asset('ServerBox_v1.0.3_arm64.apk')],
        ),
      ]),
      build: 3,
      platform: Pfs.android,
      arch: CpuArch.arm64,
    );

    expect(AppUpdate.version, (3, AppUpdateLevel.nil));
    expect(AppUpdate.releaseNotes, isEmpty);
    expect(AppUpdate.changelog, isNull);
  });

  test('github version name falls back to release name', () {
    AppUpdate.fromGitHubReleasesStr(
      raw: _githubRaw([
        _release(
          tag: '',
          name: 'ServerBox 1.0.3',
          body: 'three',
          assets: [_asset('ServerBox_v1.0.3_arm64.apk')],
        ),
      ]),
      build: 1,
      platform: Pfs.android,
      arch: CpuArch.arm64,
    );

    expect(AppUpdate.version, (3, AppUpdateLevel.normal));
    expect(AppUpdate.versionName, 'ServerBox 1.0.3');
  });

  test('github stable release ignores drafts and older releases', () {
    AppUpdate.fromGitHubReleasesStr(
      raw: _githubRaw([
        _release(
          tag: 'v1.0.4',
          draft: true,
          assets: [_asset('ServerBox_v1.0.4_arm64.apk')],
        ),
        _release(
          tag: 'v1.0.3',
          assets: [_asset('ServerBox_v1.0.3_arm64.apk')],
        ),
        _release(
          tag: 'v1.0.2',
          assets: [_asset('ServerBox_v1.0.2_arm64.apk')],
        ),
      ]),
      build: 1,
      platform: Pfs.android,
      arch: CpuArch.arm64,
    );

    expect(AppUpdate.version, (3, AppUpdateLevel.normal));
    expect(AppUpdate.url, 'https://download/ServerBox_v1.0.3_arm64.apk');
  });

  test('github release without a build number is not an app release', () {
    // flutter_server_box keeps its theme packages as assets of one release
    // tagged `themes`: newer than any app release, and no build to offer.
    AppUpdate.fromGitHubReleasesStr(
      raw: _githubRaw([
        _release(
          tag: 'themes',
          name: 'Themes',
          assets: [_asset('serverbox.ember-1.0.1.fsbt')],
        ),
        _release(
          tag: 'v1.0.3',
          assets: [_asset('ServerBox_v1.0.3_arm64.apk')],
        ),
      ]),
      build: 1,
      platform: Pfs.android,
      arch: CpuArch.arm64,
    );

    expect(AppUpdate.version, (3, AppUpdateLevel.normal));
    expect(AppUpdate.url, 'https://download/ServerBox_v1.0.3_arm64.apk');
  });

  test('github release of another component is not an app release', () {
    // flutter_server_box also releases its monitor agent, tagged
    // `monitor-v<version>`: its last number is no app build. Here it falls
    // inside the range the notes cover, so only filtering keeps it out.
    AppUpdate.fromGitHubReleasesStr(
      raw: _githubRaw([
        _release(
          tag: 'v1.0.3',
          body: 'three',
          assets: [_asset('ServerBox_v1.0.3_arm64.apk')],
        ),
        _release(
          tag: 'monitor-v0.2.2',
          name: 'Monitor v0.2.2',
          body: 'monitor',
          assets: [_asset('server_box_monitor_linux_arm64')],
        ),
      ]),
      build: 1,
      platform: Pfs.android,
      arch: CpuArch.arm64,
    );

    expect(AppUpdate.version, (3, AppUpdateLevel.normal));
    expect(AppUpdate.releaseNotes.map((e) => e.title).toList(), ['v1.0.3']);
  });

  test('github beta channel uses newer prerelease', () {
    AppUpdate.chan = AppUpdateChan.beta;
    AppUpdate.fromGitHubReleasesStr(
      raw: _githubRaw([
        _release(
          tag: 'v1.0.3',
          prerelease: true,
          assets: [_asset('ServerBox_v1.0.3_amd64.AppImage')],
        ),
        _release(
          tag: 'v1.0.2',
          assets: [_asset('ServerBox_v1.0.2_amd64.AppImage')],
        ),
      ]),
      build: 1,
      platform: Pfs.linux,
      arch: CpuArch.amd64,
    );

    expect(AppUpdate.version, (3, AppUpdateLevel.normal));
    expect(AppUpdate.url, 'https://download/ServerBox_v1.0.3_amd64.AppImage');
  });

  test('github current build is up to date', () {
    AppUpdate.fromGitHubReleasesStr(
      raw: _githubRaw([
        _release(
          tag: 'v1.0.3',
          assets: [_asset('ServerBox_v1.0.3_arm64.apk')],
        ),
      ]),
      build: 3,
      platform: Pfs.android,
      arch: CpuArch.arm64,
    );

    expect(AppUpdate.version, (3, AppUpdateLevel.nil));
    expect(AppUpdate.url, 'https://download/ServerBox_v1.0.3_arm64.apk');
  });

  test('github beta channel falls back to newer stable', () {
    AppUpdate.chan = AppUpdateChan.beta;
    AppUpdate.fromGitHubReleasesStr(
      raw: _githubRaw([
        _release(
          tag: 'v1.0.4',
          prerelease: true,
          assets: [_asset('ServerBox_v1.0.4_windows_amd64.zip')],
        ),
        _release(
          tag: 'v1.0.5',
          assets: [_asset('ServerBox_v1.0.5_windows_amd64.zip')],
        ),
      ]),
      build: 1,
      platform: Pfs.windows,
      arch: CpuArch.amd64,
    );

    expect(AppUpdate.chan, AppUpdateChan.stable);
    expect(AppUpdate.version, (5, AppUpdateLevel.normal));
    expect(
      AppUpdate.url,
      'https://download/ServerBox_v1.0.5_windows_amd64.zip',
    );
  });

  test('github windows prefers the installer over the zip', () {
    AppUpdate.fromGitHubReleasesStr(
      raw: _githubRaw([
        _release(
          tag: 'v1.0.5',
          assets: [
            _asset('ServerBox_v1.0.5_windows_amd64.zip'),
            _asset('ServerBox_v1.0.5_windows_amd64.exe'),
          ],
        ),
      ]),
      build: 1,
      platform: Pfs.windows,
      arch: CpuArch.amd64,
    );

    expect(
      AppUpdate.url,
      'https://download/ServerBox_v1.0.5_windows_amd64.exe',
    );
  });

  test('github linux prefers non legacy AppImage', () {
    AppUpdate.fromGitHubReleasesStr(
      raw: _githubRaw([
        _release(
          tag: 'v1.0.3',
          assets: [
            _asset('ServerBox_v1.0.3_legacy_amd64.AppImage'),
            _asset('ServerBox_v1.0.3_amd64.AppImage'),
          ],
        ),
      ]),
      build: 1,
      platform: Pfs.linux,
      arch: CpuArch.amd64,
    );

    expect(AppUpdate.url, 'https://download/ServerBox_v1.0.3_amd64.AppImage');
  });

  test('github macos uses dmg and falls back to store url', () {
    final raw = _githubRaw([
      _release(
        tag: 'v1.0.3',
        assets: [_asset('ServerBox-1.0.3.dmg')],
      ),
    ]);

    AppUpdate.fromGitHubReleasesStr(
      raw: raw,
      build: 1,
      storeUrl: 'https://apps.apple.com/app/id1586449703',
      platform: Pfs.macos,
      arch: CpuArch.arm64,
    );
    expect(AppUpdate.url, 'https://download/ServerBox-1.0.3.dmg');

    AppUpdate.fromGitHubReleasesStr(
      raw: _githubRaw([
        _release(tag: 'v1.0.3', assets: const []),
      ]),
      build: 1,
      storeUrl: 'https://apps.apple.com/app/id1586449703',
      platform: Pfs.macos,
      arch: CpuArch.arm64,
    );
    expect(AppUpdate.url, 'https://apps.apple.com/app/id1586449703');
  });

  test('github macos prefers current architecture dmg over generic dmg', () {
    AppUpdate.fromGitHubReleasesStr(
      raw: _githubRaw([
        _release(
          tag: 'v1.0.3',
          assets: [
            _asset('App-1.0.3-x86_64.dmg'),
            _asset('App-1.0.3.dmg'),
            _asset('App-1.0.3-arm64.dmg'),
          ],
        ),
      ]),
      build: 1,
      storeUrl: 'https://apps.apple.com/app/id1586449703',
      platform: Pfs.macos,
      arch: CpuArch.arm64,
    );

    expect(AppUpdate.url, 'https://download/App-1.0.3-arm64.dmg');
  });

  test('github macos picks the signed dmg for this architecture', () {
    // What a release ships since the macOS build was split: a notarized dmg
    // per architecture, and CI's ad-hoc signed one beside each of them.
    //
    // Each unsigned one is listed *before* the signed one it stands next to,
    // because the resolver takes the first asset that matches: with the signed
    // ones first this passes whether or not unsigned dmgs are skipped at all,
    // which is the only thing it is here to check.
    String raw() => _githubRaw([
          _release(
            tag: 'v1.0.1580',
            assets: [
              _asset('ServerBox_v1.0.1580_NoSign_amd64.dmg'),
              _asset('ServerBox-1.0.1580-amd64.dmg'),
              _asset('ServerBox_v1.0.1580_NoSign_arm64.dmg'),
              _asset('ServerBox-1.0.1580-arm64.dmg'),
            ],
          ),
        ]);

    AppUpdate.fromGitHubReleasesStr(
      raw: raw(),
      build: 1574,
      platform: Pfs.macos,
      arch: CpuArch.arm64,
    );
    expect(AppUpdate.url, 'https://download/ServerBox-1.0.1580-arm64.dmg');

    AppUpdate.fromGitHubReleasesStr(
      raw: raw(),
      build: 1574,
      platform: Pfs.macos,
      arch: CpuArch.amd64,
    );
    expect(AppUpdate.url, 'https://download/ServerBox-1.0.1580-amd64.dmg');
  });

  test('github macos never offers an unsigned dmg', () {
    // Gatekeeper refuses it, so the store page — which at least opens — is the
    // better answer than a download that cannot be run.
    AppUpdate.fromGitHubReleasesStr(
      raw: _githubRaw([
        _release(
          tag: 'v1.0.1580',
          assets: [_asset('ServerBox_v1.0.1580_NoSign_arm64.dmg')],
        ),
      ]),
      build: 1574,
      storeUrl: 'https://apps.apple.com/app/id1586449703',
      platform: Pfs.macos,
      arch: CpuArch.arm64,
    );
    expect(AppUpdate.url, 'https://apps.apple.com/app/id1586449703');
  });

  test('github ios always uses store url', () {
    final raw = _githubRaw([
      _release(
        tag: 'v1.0.3',
        assets: [_asset('ServerBox-1.0.3.dmg')],
      ),
    ]);

    AppUpdate.fromGitHubReleasesStr(
      raw: raw,
      build: 1,
      storeUrl: 'https://apps.apple.com/app/id1586449703',
      // The release carries a dmg and nothing else; iOS still goes to the
      // store. A store build is needed for anything to be offered at all.
      storeBuild: 3,
      platform: Pfs.ios,
      arch: CpuArch.arm64,
    );
    expect(AppUpdate.url, 'https://apps.apple.com/app/id1586449703');
  });

  test('github invalid tag yields no update', () {
    AppUpdate.fromGitHubReleasesStr(
      raw: _githubRaw([
        _release(tag: 'invalid', assets: [_asset('ServerBox.zip')]),
      ]),
      build: 1,
      platform: Pfs.windows,
      arch: CpuArch.amd64,
    );
    expect(AppUpdate.version, isNull);
    expect(AppUpdate.url, isNull);
  });

  test('github missing platform asset still names the newest version', () {
    // No release has a Windows asset, so there is nothing to install — but the
    // version is known and the settings page should say so rather than
    // "unknown".
    AppUpdate.fromGitHubReleasesStr(
      raw: _githubRaw([
        _release(tag: 'v1.0.3', assets: [_asset('ServerBox.zip')]),
      ]),
      build: 1,
      platform: Pfs.windows,
      arch: CpuArch.amd64,
    );
    expect(AppUpdate.version, (3, AppUpdateLevel.normal));
    expect(AppUpdate.versionName, 'v1.0.3');
    expect(AppUpdate.url, isNull);
  });

  group('release published for some platforms only', () {
    // The shape this was written for: v1.0.1491 shipped a dmg, an AppImage, a
    // Windows zip and an ipa, and no apk at all.
    String raw() => _githubRaw([
          _release(
            tag: 'v1.0.1491',
            body: 'ninety one',
            assets: [
              _asset('ServerBox-1.0.1491.dmg'),
              _asset('ServerBox_v1.0.1491_amd64.AppImage'),
              _asset('ServerBox_v1.0.1491_windows_amd64.zip'),
            ],
          ),
          _release(
            tag: 'v1.0.1480',
            body: 'eighty',
            assets: [
              _asset('ServerBox-1.0.1480.dmg'),
              _asset('ServerBox_v1.0.1480_amd64.apk'),
              _asset('ServerBox_v1.0.1480_arm64.apk'),
              _asset('ServerBox_v1.0.1480_arm.apk'),
              _asset('ServerBox_v1.0.1480_windows_amd64.zip'),
            ],
          ),
        ]);

    test('offers the newest release that has an asset for this platform', () {
      AppUpdate.fromGitHubReleasesStr(
        raw: raw(),
        build: 1466,
        platform: Pfs.android,
        arch: CpuArch.arm64,
      );

      expect(AppUpdate.version, (1480, AppUpdateLevel.normal));
      expect(AppUpdate.versionName, 'v1.0.1480');
      expect(AppUpdate.url, 'https://download/ServerBox_v1.0.1480_arm64.apk');
      // The notes stop at what is being offered: 1491 is not on the way in.
      expect(AppUpdate.releaseNotes.map((e) => e.title).toList(), ['v1.0.1480']);
    });

    test('is up to date on the newest release carrying its asset', () {
      AppUpdate.fromGitHubReleasesStr(
        raw: raw(),
        build: 1480,
        platform: Pfs.android,
        arch: CpuArch.arm64,
      );

      expect(AppUpdate.version, (1480, AppUpdateLevel.nil));
      expect(AppUpdate.releaseNotes, isEmpty);
    });

    test('platforms in that release are unaffected', () {
      AppUpdate.fromGitHubReleasesStr(
        raw: raw(),
        build: 1466,
        platform: Pfs.windows,
        arch: CpuArch.amd64,
      );

      expect(AppUpdate.version, (1491, AppUpdateLevel.normal));
      expect(
        AppUpdate.url,
        'https://download/ServerBox_v1.0.1491_windows_amd64.zip',
      );
      expect(
        AppUpdate.releaseNotes.map((e) => e.title).toList(),
        ['v1.0.1491', 'v1.0.1480'],
      );
    });

    test('an arch with no asset in any release falls back to the newest', () {
      // Linux arm64: every AppImage is amd64, so nothing is installable.
      AppUpdate.fromGitHubReleasesStr(
        raw: raw(),
        build: 1466,
        platform: Pfs.linux,
        arch: CpuArch.arm64,
      );

      expect(AppUpdate.version, (1491, AppUpdateLevel.normal));
      expect(AppUpdate.url, isNull);
    });
  });

  group('ios store build', () {
    String raw() => _githubRaw([
          _release(tag: 'v1.0.1491', body: 'ninety one'),
          _release(tag: 'v1.0.1480', body: 'eighty'),
        ]);

    const storeUrl = 'https://apps.apple.com/app/id1586449703';

    test('a tag still in review is not offered', () {
      AppUpdate.fromGitHubReleasesStr(
        raw: raw(),
        build: 1480,
        storeUrl: storeUrl,
        storeBuild: 1480,
        platform: Pfs.ios,
        arch: CpuArch.arm64,
      );

      // 1491 exists on GitHub but the store still serves 1480, which is what
      // is running: no update, rather than a prompt that cannot be acted on.
      expect(AppUpdate.version, (1480, AppUpdateLevel.nil));
      expect(AppUpdate.versionName, 'v1.0.1480');
      expect(AppUpdate.url, storeUrl);
    });

    test('a released build is offered once the store serves it', () {
      AppUpdate.fromGitHubReleasesStr(
        raw: raw(),
        build: 1480,
        storeUrl: storeUrl,
        storeBuild: 1491,
        platform: Pfs.ios,
        arch: CpuArch.arm64,
      );

      expect(AppUpdate.version, (1491, AppUpdateLevel.normal));
      expect(AppUpdate.url, storeUrl);
      expect(AppUpdate.releaseNotes.map((e) => e.title).toList(), ['v1.0.1491']);
    });

    test('a store ahead of the tag reports what the store serves', () {
      AppUpdate.fromGitHubReleasesStr(
        raw: raw(),
        build: 1466,
        storeUrl: storeUrl,
        storeBuild: 1500,
        platform: Pfs.ios,
        arch: CpuArch.arm64,
      );

      // A version shipped to the store and never tagged. 1491 is the newest
      // tag, but installing sends the user to the store, which serves 1500.
      expect(AppUpdate.version, (1500, AppUpdateLevel.normal));
      expect(AppUpdate.url, storeUrl);
      // No tag carries 1500, so there is no name for it; the caller falls
      // back to `v1.0.<build>`.
      expect(AppUpdate.versionName, isNull);
    });

    test('an unknown store build offers nothing', () {
      AppUpdate.fromGitHubReleasesStr(
        raw: raw(),
        build: 1480,
        storeUrl: storeUrl,
        platform: Pfs.ios,
        arch: CpuArch.arm64,
      );

      // The store is the only place an iOS build updates from, so a lookup
      // that did not answer leaves nothing to compare against.
      expect(AppUpdate.version, isNull);
      expect(AppUpdate.url, isNull);
    });

    test('a store behind every tag reports the store, not the tag', () {
      AppUpdate.fromGitHubReleasesStr(
        raw: raw(),
        build: 1466,
        storeUrl: storeUrl,
        storeBuild: 1466,
        platform: Pfs.ios,
        arch: CpuArch.arm64,
      );

      // Both tags are ahead of what review has let through, and the store
      // serves what is already running: no update. The store page is still
      // where this build came from, so it is still the url.
      expect(AppUpdate.version, (1466, AppUpdateLevel.nil));
      expect(AppUpdate.url, storeUrl);
    });

    test('a store build no tag reaches down to is still offered', () {
      AppUpdate.fromGitHubReleasesStr(
        raw: raw(),
        build: 1466,
        storeUrl: storeUrl,
        storeBuild: 1470,
        platform: Pfs.ios,
        arch: CpuArch.arm64,
      );

      // 1470 is behind every tag the API returned, so no release is
      // installable and none names it. The store still serves it and the
      // user is still behind: deriving the url from a release would report
      // an update with nowhere to get it, which reads as no update at all.
      expect(AppUpdate.version, (1470, AppUpdateLevel.normal));
      expect(AppUpdate.url, storeUrl);
      expect(AppUpdate.versionName, isNull);
      // No tag sits between the installed build and 1470, so there is
      // nothing to show as notes.
      expect(AppUpdate.releaseNotes, isEmpty);
      expect(AppUpdate.changelog, isNull);
    });

    test('a marketing version scheme silences the check', () {
      // `1.4.0` reads as build 0 under [_parseBuild], and `1.4.1`/`1.4.25` as
      // small patch numbers far below the build-number space. Treated as
      // unknown instead, which on iOS means nothing is offered — so a store
      // that stops using `x.y.<build>` mutes the check until it is noticed.
      for (final storeBuild in [0, 1, 25]) {
        AppUpdate.resetForTest();
        AppUpdate.fromGitHubReleasesStr(
          raw: raw(),
          build: 1480,
          storeUrl: storeUrl,
          storeBuild: storeBuild,
          platform: Pfs.ios,
          arch: CpuArch.arm64,
        );

        expect(AppUpdate.version, isNull, reason: 'storeBuild $storeBuild');
        expect(AppUpdate.url, isNull, reason: 'storeBuild $storeBuild');
      }
    });

    test('an installed build ahead of the store reports up to date', () {
      // TestFlight, local profile installs, or a lagging App Store lookup
      // cache can leave the running build ahead of the store build while both
      // are still in the same build-number space.
      AppUpdate.fromGitHubReleasesStr(
        raw: raw(),
        build: 1491,
        storeUrl: storeUrl,
        storeBuild: 1480,
        platform: Pfs.ios,
        arch: CpuArch.arm64,
      );

      expect(AppUpdate.version, (1480, AppUpdateLevel.nil));
      expect(AppUpdate.versionName, 'v1.0.1480');
      expect(AppUpdate.url, storeUrl);
      expect(AppUpdate.releaseNotes, isEmpty);
      expect(AppUpdate.changelog, isNull);
    });

    test('an installed build ahead of a store build older than all tags '
        'still reports up to date', () {
      AppUpdate.fromGitHubReleasesStr(
        raw: raw(),
        build: 1491,
        storeUrl: storeUrl,
        storeBuild: 1470,
        platform: Pfs.ios,
        arch: CpuArch.arm64,
      );

      expect(AppUpdate.version, (1470, AppUpdateLevel.nil));
      expect(AppUpdate.versionName, isNull);
      expect(AppUpdate.url, storeUrl);
      expect(AppUpdate.releaseNotes, isEmpty);
      expect(AppUpdate.changelog, isNull);
    });

    test('store build magnitude cutoff distinguishes marketing patches', () {
      for (final (build, rejected, accepted) in [
        (1480, 739, 740),
        (1481, 740, 741),
      ]) {
        AppUpdate.resetForTest();
        AppUpdate.fromGitHubReleasesStr(
          raw: raw(),
          build: build,
          storeUrl: storeUrl,
          storeBuild: rejected,
          platform: Pfs.ios,
          arch: CpuArch.arm64,
        );
        expect(AppUpdate.version, isNull, reason: 'build $build vs $rejected');
        expect(AppUpdate.url, isNull, reason: 'build $build vs $rejected');

        AppUpdate.resetForTest();
        AppUpdate.fromGitHubReleasesStr(
          raw: raw(),
          build: build,
          storeUrl: storeUrl,
          storeBuild: accepted,
          platform: Pfs.ios,
          arch: CpuArch.arm64,
        );
        expect(
          AppUpdate.version,
          (accepted, AppUpdateLevel.nil),
          reason: 'build $build vs $accepted',
        );
        expect(AppUpdate.url, storeUrl, reason: 'build $build vs $accepted');
      }
    });

    test('the newest tag below the store build names the version', () {
      // The ordinary case: the store has caught up to a tag, so that tag's
      // name and notes are the ones shown.
      AppUpdate.fromGitHubReleasesStr(
        raw: raw(),
        build: 1466,
        storeUrl: storeUrl,
        storeBuild: 1491,
        platform: Pfs.ios,
        arch: CpuArch.arm64,
      );

      expect(AppUpdate.version, (1491, AppUpdateLevel.normal));
      expect(AppUpdate.versionName, 'v1.0.1491');
      expect(AppUpdate.releaseNotes.map((e) => e.title).toList(),
          ['v1.0.1491', 'v1.0.1480']);
    });

    test('the store build does not constrain macos', () {
      AppUpdate.fromGitHubReleasesStr(
        raw: _githubRaw([
          _release(tag: 'v1.0.1491', assets: [_asset('ServerBox-1.0.1491.dmg')]),
        ]),
        build: 1480,
        storeUrl: storeUrl,
        storeBuild: 1480,
        platform: Pfs.macos,
        arch: CpuArch.arm64,
      );

      expect(AppUpdate.version, (1491, AppUpdateLevel.normal));
      expect(AppUpdate.url, 'https://download/ServerBox-1.0.1491.dmg');
    });
  });

  group('app store lookup', () {
    test('lookup url is derived from the store page url with cache bust', () {
      final fixedNow = DateTime.fromMillisecondsSinceEpoch(1700000000123);
      const expectedFixed =
          'https://itunes.apple.com/lookup?id=1586449703&t=1700000000123';

      for (final validUrl in [
        'https://apps.apple.com/app/id1586449703',
        'https://apps.apple.com/us/app/serverbox/id1586449703?mt=8',
        'https://apps.apple.com/cn/app/%E6%9C%8D%E5%8A%A1%E5%99%A8/id1586449703/',
        'https://apps.apple.com/app/id1586449703#details',
        'https://apps.apple.com/us/app/id123/id1586449703',
        'https://itunes.apple.com/app/id1586449703',
        'itms-apps://apps.apple.com/app/id1586449703',
        'itms-apps://itunes.apple.com/WebObjects/MZStore.woa/wa/viewSoftware?id=1586449703',
        '  https://apps.apple.com/app/id1586449703  ',
      ]) {
        expect(
          AppUpdate.appStoreLookupUrl(validUrl, now: fixedNow),
          expectedFixed,
          reason: validUrl,
        );
      }

      final before = DateTime.now().millisecondsSinceEpoch;
      final liveUrl = AppUpdate.appStoreLookupUrl(
        'https://apps.apple.com/app/id1586449703',
      );
      final after = DateTime.now().millisecondsSinceEpoch;
      final match = RegExp(
        r'^https://itunes\.apple\.com/lookup\?id=1586449703&t=(\d+)$',
      ).firstMatch(liveUrl ?? '');
      expect(match, isNotNull);
      final ts = int.parse(match!.group(1)!);
      expect(ts, inInclusiveRange(before, after));

      for (final invalidUrl in [
        null,
        'https://example.com/app',
        'https://example.com/user/id1586449703',
        'https://apps.apple.com/app/id1586449703x',
        'https://apps.apple.com/app/foo?redirect=/id999',
        'https://apps.apple.com/app/foo#/id999',
        'https://apps.apple.com/app/foo?id=123x',
        'https://apps.apple.com/%FF/id1586449703',
        'https://itunes.apple.com/WebObjects/MZStore.woa/wa/viewSoftware?foo=%FF&id=1586449703',
        'javascript://apps.apple.com/app/id1586449703',
      ]) {
        expect(
          AppUpdate.appStoreLookupUrl(invalidUrl, now: fixedNow),
          isNull,
          reason: '$invalidUrl',
        );
      }
    });

    test('build is read from the version string', () {
      expect(
        AppUpdate.parseAppStoreBuild('{"resultCount":1,'
            '"results":[{"version":"1.0.1480"}]}'),
        1480,
      );
    });

    test('a response naming no app yields null', () {
      expect(
        AppUpdate.parseAppStoreBuild('{"resultCount":0,"results":[]}'),
        isNull,
      );
      expect(AppUpdate.parseAppStoreBuild('{"results":[{}]}'), isNull);
      expect(AppUpdate.parseAppStoreBuild('not json'), isNull);
      expect(AppUpdate.parseAppStoreBuild('[]'), isNull);
    });

    test('fromGitHubReleasesUrl fetches cache-busted lookup on iOS only', () async {
      final original = myDio.httpClientAdapter;
      final requests = <Uri>[];
      final fixedNow = DateTime.fromMillisecondsSinceEpoch(1700000000456);
      myDio.httpClientAdapter = _RoutingAdapter((options, _) async {
        requests.add(options.uri);
        if (options.uri.host == 'itunes.apple.com') {
          return ResponseBody.fromString(
            '{"resultCount":1,"results":[{"version":"1.0.2304"}]}',
            200,
          );
        }
        return ResponseBody.fromString(
          _githubRaw([
            _release(
              tag: 'v1.0.2304',
              assets: [_asset('ServerBox-1.0.2304.dmg')],
            ),
          ]),
          200,
        );
      });
      addTearDown(() => myDio.httpClientAdapter = original);

      await AppUpdate.fromGitHubReleasesUrl(
        url: 'https://api.example.invalid/releases',
        build: 2205,
        storeUrl: 'https://apps.apple.com/app/id1586449703',
        platform: Pfs.ios,
        now: fixedNow,
      );

      expect(
        requests,
        contains(
          Uri.parse(
            'https://itunes.apple.com/lookup?id=1586449703&t=1700000000456',
          ),
        ),
      );
      expect(AppUpdate.version, (2304, AppUpdateLevel.normal));
      expect(AppUpdate.url, 'https://apps.apple.com/app/id1586449703');

      // Non-iOS platforms skip the App Store lookup altogether.
      requests.clear();
      await AppUpdate.fromGitHubReleasesUrl(
        url: 'https://api.example.invalid/releases',
        build: 2205,
        storeUrl: 'https://apps.apple.com/app/id1586449703',
        platform: Pfs.macos,
        now: fixedNow,
      );
      expect(
        requests.where((u) => u.host == 'itunes.apple.com'),
        isEmpty,
      );
    });

    test('fromGitHubReleasesUrl ignores non-2xx App Store responses', () async {
      final original = myDio.httpClientAdapter;
      final logs = <LogRecord>[];
      final sub = Logger('AppUpdate').onRecord.listen(logs.add);
      myDio.httpClientAdapter = _RoutingAdapter((options, _) async {
        if (options.uri.host == 'itunes.apple.com') {
          return ResponseBody.fromString(
            '{"resultCount":1,"results":[{"version":"1.0.2304"}]}',
            503,
          );
        }
        return ResponseBody.fromString(
          _githubRaw([_release(tag: 'v1.0.2304')]),
          200,
        );
      });
      addTearDown(() async {
        await sub.cancel();
        myDio.httpClientAdapter = original;
      });

      await AppUpdate.fromGitHubReleasesUrl(
        url: 'https://api.example.invalid/releases',
        build: 2205,
        storeUrl: 'https://apps.apple.com/app/id1586449703',
        platform: Pfs.ios,
      );

      expect(AppUpdate.version, isNull);
      expect(
        logs.any((r) => r.message == 'App Store lookup returned HTTP 503'),
        isTrue,
      );
    });

    test('fromGitHubReleasesUrl degrades when App Store lookup errors', () async {
      final original = myDio.httpClientAdapter;
      final logs = <LogRecord>[];
      final sub = Logger('AppUpdate').onRecord.listen(logs.add);
      myDio.httpClientAdapter = _RoutingAdapter((options, _) async {
        if (options.uri.host == 'itunes.apple.com') {
          throw DioException(requestOptions: options, message: 'lookup down');
        }
        return ResponseBody.fromString(
          _githubRaw([_release(tag: 'v1.0.2304')]),
          200,
        );
      });
      addTearDown(() async {
        await sub.cancel();
        myDio.httpClientAdapter = original;
      });

      await AppUpdate.fromGitHubReleasesUrl(
        url: 'https://api.example.invalid/releases',
        build: 2205,
        storeUrl: 'https://apps.apple.com/app/id1586449703',
        platform: Pfs.ios,
      );

      expect(AppUpdate.version, isNull);
      expect(
        logs.any((r) => r.message == 'App Store lookup failed'),
        isTrue,
      );
    });

    test('fromGitHubReleasesUrl cancels in-flight App Store lookup when releases fetch fails', () async {
      final original = myDio.httpClientAdapter;
      final logs = <LogRecord>[];
      final sub = Logger('AppUpdate').onRecord.listen(logs.add);
      final storeStarted = Completer<void>();
      final storeCancelled = Completer<void>();
      final storeGate = Completer<ResponseBody>();
      myDio.httpClientAdapter = _RoutingAdapter((options, cancelFuture) async {
        if (options.uri.host == 'itunes.apple.com') {
          if (!storeStarted.isCompleted) storeStarted.complete();
          cancelFuture?.whenComplete(() {
            if (!storeCancelled.isCompleted) storeCancelled.complete();
            if (!storeGate.isCompleted) {
              storeGate.completeError(
                DioException.requestCancelled(
                  requestOptions: options,
                  reason: 'cancelled',
                ),
              );
            }
          });
          return storeGate.future;
        }
        await storeStarted.future;
        throw DioException(
          requestOptions: options,
          message: 'offline',
        );
      });
      addTearDown(() async {
        if (!storeGate.isCompleted) {
          storeGate.complete(ResponseBody.fromString('', 200));
        }
        await sub.cancel();
        myDio.httpClientAdapter = original;
      });

      await expectLater(
        AppUpdate.fromGitHubReleasesUrl(
          url: 'https://api.example.invalid/releases',
          build: 2205,
          storeUrl: 'https://apps.apple.com/app/id1586449703',
          platform: Pfs.ios,
        ),
        throwsA(isA<DioException>()),
      );

      await storeCancelled.future.timeout(const Duration(seconds: 2));
      await Future<void>.delayed(Duration.zero);
      expect(
        logs.any((r) => r.message == 'App Store lookup failed'),
        isFalse,
      );
    });

    test('fromGitHubReleasesUrl rejects non-2xx releases response and cancels lookup', () async {
      final original = myDio.httpClientAdapter;
      final storeStarted = Completer<void>();
      final storeCancelled = Completer<void>();
      final storeGate = Completer<ResponseBody>();
      myDio.httpClientAdapter = _RoutingAdapter((options, cancelFuture) async {
        if (options.uri.host == 'itunes.apple.com') {
          if (!storeStarted.isCompleted) storeStarted.complete();
          cancelFuture?.whenComplete(() {
            if (!storeCancelled.isCompleted) storeCancelled.complete();
            if (!storeGate.isCompleted) {
              storeGate.completeError(
                DioException.requestCancelled(
                  requestOptions: options,
                  reason: 'cancelled',
                ),
              );
            }
          });
          return storeGate.future;
        }
        await storeStarted.future;
        return ResponseBody.fromString('[]', 503);
      });
      addTearDown(() {
        if (!storeGate.isCompleted) {
          storeGate.complete(ResponseBody.fromString('', 200));
        }
        myDio.httpClientAdapter = original;
      });

      await expectLater(
        AppUpdate.fromGitHubReleasesUrl(
          url: 'https://api.example.invalid/releases',
          build: 2205,
          storeUrl: 'https://apps.apple.com/app/id1586449703',
          platform: Pfs.ios,
        ),
        throwsA(
          isA<DioException>().having(
            (e) => e.response?.statusCode,
            'statusCode',
            503,
          ),
        ),
      );

      await storeCancelled.future.timeout(const Duration(seconds: 2));
    });
  });

  test('github beta stays on a prerelease that has this platform asset', () {
    // The stable is newer but shipped no apk; downgrading the channel here
    // would hand the beta user an older build than the one waiting for them.
    AppUpdate.chan = AppUpdateChan.beta;
    AppUpdate.fromGitHubReleasesStr(
      raw: _githubRaw([
        _release(tag: 'v1.0.6', assets: [_asset('ServerBox-1.0.6.dmg')]),
        _release(
          tag: 'v1.0.5',
          prerelease: true,
          assets: [_asset('ServerBox_v1.0.5_arm64.apk')],
        ),
        _release(
          tag: 'v1.0.4',
          assets: [_asset('ServerBox_v1.0.4_arm64.apk')],
        ),
      ]),
      build: 1,
      platform: Pfs.android,
      arch: CpuArch.arm64,
    );

    expect(AppUpdate.chan, AppUpdateChan.beta);
    expect(AppUpdate.version, (5, AppUpdateLevel.normal));
    expect(AppUpdate.url, 'https://download/ServerBox_v1.0.5_arm64.apk');
  });

  test('github beta keeps its channel when nothing is installable', () {
    // The installable pass finds no prerelease and no stable, and its channel
    // downgrade must not survive: reporting the newest stable to a beta user,
    // and leaving them on stable, would both be wrong.
    AppUpdate.chan = AppUpdateChan.beta;
    AppUpdate.fromGitHubReleasesStr(
      raw: _githubRaw([
        _release(
          tag: 'v1.0.5',
          body: 'five beta',
          prerelease: true,
          assets: [_asset('ServerBox-1.0.5.dmg')],
        ),
        _release(
          tag: 'v1.0.4',
          body: 'four',
          assets: [_asset('ServerBox-1.0.4.dmg')],
        ),
      ]),
      build: 1,
      platform: Pfs.android,
      arch: CpuArch.arm64,
    );

    expect(AppUpdate.chan, AppUpdateChan.beta);
    expect(AppUpdate.version, (5, AppUpdateLevel.normal));
    expect(AppUpdate.versionName, 'v1.0.5');
    expect(AppUpdate.url, isNull);
    expect(
      AppUpdate.releaseNotes.map((e) => e.title).toList(),
      ['v1.0.5', 'v1.0.4'],
    );
  });
  test('github beta keeps its channel with no prerelease and nothing '
      'installable', () {
    // The fallback that names the newest release is only informational: with
    // no prerelease at all it used to move a beta user to stable for good.
    AppUpdate.chan = AppUpdateChan.beta;
    AppUpdate.fromGitHubReleasesStr(
      raw: _githubRaw([
        _release(
          tag: 'v1.0.4',
          body: 'four',
          assets: [_asset('ServerBox-1.0.4.dmg')],
        ),
      ]),
      build: 1,
      platform: Pfs.android,
      arch: CpuArch.arm64,
    );

    expect(AppUpdate.chan, AppUpdateChan.beta);
    expect(AppUpdate.version, (4, AppUpdateLevel.normal));
    expect(AppUpdate.url, isNull);
  });
}

String _githubRaw(List<Map<String, dynamic>> releases) => json.encode(releases);

Map<String, dynamic> _release({
  required String tag,
  String? name,
  bool prerelease = false,
  bool draft = false,
  String? body,
  String? publishedAt,
  List<Map<String, dynamic>> assets = const [],
}) {
  return {
    'tag_name': tag,
    'name': name ?? tag,
    'draft': draft,
    'prerelease': prerelease,
    'body': body,
    'published_at': publishedAt,
    'assets': assets,
  };
}

Map<String, dynamic> _asset(String name) {
  return {
    'name': name,
    'browser_download_url': 'https://download/$name',
  };
}

final class _RoutingAdapter implements HttpClientAdapter {
  _RoutingAdapter(this._handler);

  final Future<ResponseBody> Function(
    RequestOptions options,
    Future<void>? cancelFuture,
  ) _handler;

  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<Uint8List>? requestStream,
    Future<void>? cancelFuture,
  ) => _handler(options, cancelFuture);

  @override
  void close({bool force = false}) {}
}
