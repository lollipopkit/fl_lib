## fl_lib
Common library for the my Flutter projects.

### Usage
1. First, add dep.
   ```yaml
   dependencies:
     fl_lib:
       git:
         url: https://github.com/lppcg/fl_lib.git
         ref: main
   ```

2. Set `localizationsDelegates`
   ```dart
   MaterialApp(
     localizationsDelegates: const [
       LibLocalizations.delegate,
       ...AppLocalizations.localizationsDelegates,
     ],
     supportedLocales: AppLocalizations.supportedLocales,
   )
   ```

3. Update lib l10n
   ```dart
   void didChangeDependencies() {
     super.didChangeDependencies();
     context.setLibL10n();
   }
   ```

4. Init `Paths`
   ```dart
   void main() async {
     await Paths.init();
     runApp(MyApp());
   }
   ```

### Optional sub-packages

#### `fl_lib_scan` (`packages/fl_lib_scan`)
Provides `BarcodeScannerPage` (depends on `qr_code_dart_scan` / `camera`). Kept separate so apps that do not scan codes do not link camera plugins or inherit camera permission requirements.

With `fl_lib` as a git submodule:
```yaml
dependencies:
  fl_lib:
    path: packages/fl_lib
  fl_lib_scan:
    path: packages/fl_lib/packages/fl_lib_scan
```

If consumed via `git:` instead of a submodule, pin both `fl_lib` and `fl_lib_scan` to the same full 40-character commit SHA (or add a `dependency_overrides` entry for `fl_lib`), because `fl_lib_scan` references `fl_lib` via `path: ../..`.

#### `fl_lib_lints` (`packages/fl_lib_lints`)
Analyzer rules against the raw widgets `fl_lib` replaces, shown in the IDE and by `flutter analyze` (Dart 3.14+). Every rule is off until the app's root `analysis_options.yaml` turns it on; it is not a dependency in `pubspec.yaml`.

```yaml
plugins:
  fl_lib_lints:
    path: packages/fl_lib/packages/fl_lib_lints # from this file
    diagnostics:
      avoid_raw_widget: true
      avoid_raw_dialog: true
      avoid_material_page_route: true
      avoid_bare_scroll_row: true
```

Without a submodule: `git: {url: https://github.com/lollipopkit/fl_lib, path: packages/fl_lib_lints, ref: <commit>}`. Suppress one place with `// ignore: fl_lib_lints/<rule>`.

### Agent Skill

```bash
npx skills add lppcg/fl_lib
```

Skill source lives in [`skills/fl-lib/SKILL.md`](skills/fl-lib/SKILL.md).

### Attention
`lib/fl_lib.dart` is maintained directly; add exports manually (preserving `show`/`hide` clauses) when introducing public APIs.
