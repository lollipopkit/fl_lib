import 'dart:io';

import 'package:fl_lib_lints/src/raw.dart';
import 'package:test/test.dart';

/// The `fl-lib` skill's replacement map is what a person and an agent read,
/// the tables here are what is checked: one that is only in the map is not
/// enforced, one that is only here is not explained.
void main() {
  /// Named in the map with no rule: what holds snack bars, and tests build.
  const unchecked = {'ScaffoldMessenger'};

  test('every widget of the replacement map has its rule, and back', () {
    final skill = _findSkillFile().readAsStringSync();
    final map = skill.split('## Material to `fl_lib` Replacement Map').last.split('\n## ').first;
    final mapped = {
      for (final line in map.split('\n').where((line) => line.startsWith('| `')))
        for (final name in RegExp(r'`(\w+)(?:\.\w+)?`').allMatches(line.split('|')[1]))
          name[1]!,
    };
    expect(mapped, isNotEmpty);

    expect(
      {...rawWidgets.keys, ...rawDialogs.keys, ...rawRoutes.keys},
      mapped.difference(unchecked),
    );
  });
}

File _findSkillFile() {
  var dir = Directory.current.absolute;
  while (true) {
    final candidate = File('${dir.path}/skills/fl-lib/SKILL.md');
    if (candidate.existsSync()) return candidate;
    final parent = dir.parent;
    if (parent.path == dir.path) {
      fail('Could not locate skills/fl-lib/SKILL.md from ${Directory.current.path}');
    }
    dir = parent;
  }
}
