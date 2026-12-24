import 'package:analysis_server_plugin/plugin.dart';
import 'package:analysis_server_plugin/registry.dart';
import 'package:fl_lib_lints/src/bare_scroll_row.dart';
import 'package:fl_lib_lints/src/raw.dart';
import 'package:fl_lib_lints/src/raw_fix.dart';

/// What the analysis server loads.
final plugin = FlLibLints();

/// Every rule is a lint rather than a warning, so off until the app's
/// `analysis_options.yaml` turns it on.
class FlLibLints extends Plugin {
  @override
  String get name => 'fl_lib_lints';

  @override
  void register(PluginRegistry registry) {
    for (final rule in [AvoidRawWidget(), AvoidRawDialog(), AvoidMaterialPageRoute()]) {
      registry.registerLintRule(rule);
      registry.registerFixForRule(
        rule.diagnosticCode,
        ({required context}) => UseReplacement(rule.table, context: context),
      );
    }
    registry.registerLintRule(AvoidBareScrollRow());
    registry.registerFixForRule(AvoidBareScrollRow.code, UseEdgeFadeRow.new);
  }
}
