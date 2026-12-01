import '../claude_code/claude_code_transport.dart';

Future<ClaudeCodeTransport> startCodeBuddyTransport(ClaudeLaunch launch) =>
    throw const ClaudeUnavailable(
      'CodeBuddy CLI is not supported on this platform.',
    );
