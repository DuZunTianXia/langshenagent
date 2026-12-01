import 'codebuddy_accounts.dart';
import 'codebuddy_models_stub.dart'
    if (dart.library.io) 'codebuddy_models_io.dart'
    as platform;

/// Queries `codebuddy --acp` for its available models (and CLI version).
Future<({String? version, List<CodeBuddyModelEntry> models})>
probeCodeBuddyCli() => platform.probeCodeBuddyCli();
