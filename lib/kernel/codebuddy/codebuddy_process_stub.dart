import 'package:bao_remote/acp.dart';

import '../acp/acp_kernel.dart';
import '../agent_kernel.dart';

Future<AcpTransport> startCodeBuddyAcp(KernelContext context) =>
    throw const AcpLaunchException(
      'CodeBuddy CLI is not supported on this platform.',
    );
