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
    final skill = File('../../skills/fl-lib/SKILL.md').readAsStringSync();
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
