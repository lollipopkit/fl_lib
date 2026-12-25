import 'dart:io';

import 'package:flutter_rust_bridge_hooks/flutter_rust_bridge_hooks.dart';

import 'prebuilt.dart';

const _prebuiltConfig = PrebuiltRustConfig(
  baseUrl: 'https://github.com/lollipopkit/fl_lib/releases/download/prebuilt/',
  crateName: 'fl_lib_ffi',
  assetName: 'src/rust/frb_generated.io.dart',
);

/// Downloads a verified prebuilt `fl_lib_ffi` library for the current target
/// when available, or builds `rust/ffi` from source via Cargo as a fallback.
void main(List<String> args) async {
  await build(args, (input, output) async {
    if (await tryFetchPrebuiltRustAsset(
      input: input,
      output: output,
      config: _prebuiltConfig,
    )) {
      return;
    }

    await FlutterRustBridgeNativeAssetsBuilder(
      cratePath: 'rust/ffi',
      extraCargoEnvironmentVariables: {
        ...reproducibleCargoEnvironment(
          environment: Platform.environment,
          packageRoot: Directory.fromUri(input.packageRoot).path,
          isWindows: Platform.isWindows,
          input: input,
        ),
        ...debugBuildCargoEnvironment(
          linkingEnabled: input.config.linkingEnabled,
        ),
        ...deploymentTargetEnvironment(input),
      },
    ).run(input: input, output: output);
  });
}
