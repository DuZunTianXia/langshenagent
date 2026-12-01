import 'package:bao_remote/acp.dart';

import '../agent_kernel.dart';
import 'codebuddy_process_stub.dart'
    if (dart.library.io) 'codebuddy_process_io.dart'
    as platform;

/// Starts a local `codebuddy --acp` process wrapped as an [AcpTransport].
Future<AcpTransport> startCodeBuddyAcp(KernelContext context) =>
    platform.startCodeBuddyAcp(context);
