import '../claude_code/claude_code_transport.dart';
import 'codebuddy_transport_stub.dart'
    if (dart.library.io) 'codebuddy_transport_io.dart'
    as platform;

/// Starts CodeBuddy CLI (`codebuddy --acp`) wrapped as a [ClaudeCodeTransport],
/// matching Antigravity's `startAgy`.
Future<ClaudeCodeTransport> startCodeBuddyTransport(ClaudeLaunch launch) =>
    platform.startCodeBuddyTransport(launch);
