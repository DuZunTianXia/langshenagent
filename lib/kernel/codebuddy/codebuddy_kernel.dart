import 'package:flutter/material.dart';

import '../acp/acp_kernel.dart';
import '../agent_kernel.dart';
import '../kernel_types.dart';
import 'codebuddy_accounts.dart';
import 'codebuddy_process.dart';

/// Adapts Tencent's CodeBuddy Code CLI (`codebuddy --acp`) to [AgentKernel]
/// via the shared [AcpKernel] protocol adapter.
class CodeBuddyKernel extends AcpKernel {
  CodeBuddyKernel(
    super.descriptor,
    super.context, {
    super.start = startCodeBuddyAcp,
    AcpKernelConfig? config,
  }) : super(config: config ?? _buildConfig()) {
    _seedModelsFromStore();
  }

  static final _group = KernelOptionGroup(
    'codebuddy',
    'CodeBuddy',
    iconBuilder: (size, _) => Image.asset(
      'assets/provider_logos/codebuddy.png',
      width: size + 2,
      height: size + 2,
    ),
  );

  void _seedModelsFromStore() {
    final store = CodeBuddyAccountsStore.instance;
    final enabled = store.enabledModels;
    if (enabled.isEmpty) return;
    final current = model;
    if (current is LocalChoice && current.options.isEmpty) {
      current.options = [
        for (final m in enabled)
          KernelOption(
            m.id,
            m.name,
            Icons.code_rounded,
            m.description,
            group: _group,
          ),
      ];
    }
  }

  static AcpKernelConfig _buildConfig() => AcpKernelConfig(
    defaultContextWindow: 1000000,
    modelIcon: Icons.code_rounded,
    unavailableMessage:
        'CodeBuddy CLI not found. Install @tencent-ai/codebuddy-code and try again.',
    modelFilter: (modelId) {
      final store = CodeBuddyAccountsStore.instance;
      if (store.models.isEmpty) return true;
      return store.models.any((m) => m.id == modelId && m.enabled);
    },
    onModelsDiscovered: (List<KernelOption> options) {
      final store = CodeBuddyAccountsStore.instance;
      if (store.models.isEmpty && options.isNotEmpty) {
        store.setModels([
          for (final o in options)
            CodeBuddyModelEntry(
              id: o.id,
              name: o.label,
              description: o.description,
            ),
        ]);
      }
    },
  );
}
