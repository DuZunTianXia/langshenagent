import 'codebuddy_accounts.dart';
import 'codebuddy_models_stub.dart'
    if (dart.library.io) 'codebuddy_models_io.dart'
    as platform;

/// Queries `codebuddy --acp` for its available models (and CLI version).
Future<({String? version, List<CodeBuddyModelEntry> models})>
probeCodeBuddyCli() => platform.probeCodeBuddyCli();

/// Reports whether the app-managed CodeBuddy CLI is installed (or if a global
/// fallback is present) along with its detected version.
Future<({bool managed, String? path, String? version})> codeBuddyCliStatus() =>
    platform.codeBuddyCliStatus();

typedef CodeBuddyCliProgressCallback =
    void Function(double progress, String stage, {String? detail});

/// Installs or updates `@tencent-ai/codebuddy-code` into the app-managed
/// isolated directory (`<dataDir>/codebuddy/cli`).
Future<({bool ok, String message})> installCodeBuddyCli({
  CodeBuddyCliProgressCallback? onProgress,
}) => platform.installCodeBuddyCli(onProgress: onProgress);
