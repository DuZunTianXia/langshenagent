import 'package:flutter/material.dart';
import 'package:flutter_svg/flutter_svg.dart';

import 'l10n.dart';
import '../md/md_theme.dart';

import '../../chat/chat_models.dart';
import '../../chat/compaction_text.dart';
import '../md/markdown_view.dart';

/// A line from the runtime rather than the agent: a compaction divider, a
/// retry or error, a hint, or the output of a command run in the session.
class NoticeRow extends StatelessWidget {
  const NoticeRow({super.key, required this.item});

  final NoticeItem item;

  @override
  Widget build(BuildContext context) {
    final text = switch (item.compaction) {
      final note? => note.describe(context.l10n),
      null => item.text,
    };
    switch (item.kind) {
      case NoticeKind.compaction:
        return Padding(
          padding: const EdgeInsets.symmetric(vertical: 4),
          child: Row(
            children: [
              Expanded(child: Divider(color: AppColors.partBorder)),
              const SizedBox(width: 10),
              Icon(
                Icons.compress_rounded,
                size: 13,
                color: AppColors.textFaint,
              ),
              const SizedBox(width: 6),
              Flexible(
                child: Text(
                  text,
                  style: TextStyle(color: AppColors.textFaint, fontSize: 12),
                ),
              ),
              const SizedBox(width: 10),
              Expanded(child: Divider(color: AppColors.partBorder)),
            ],
          ),
        );
      case NoticeKind.command:
        return Container(
          padding: const EdgeInsets.fromLTRB(12, 8, 12, 8),
          decoration: BoxDecoration(
            color: AppColors.surface,
            borderRadius: BorderRadius.circular(8),
            border: Border.all(color: AppColors.partBorder),
          ),
          child: MarkdownView(
            text,
            style: MarkdownView.baseStyle.copyWith(fontSize: 13),
          ),
        );
      case NoticeKind.retry ||
          NoticeKind.error ||
          NoticeKind.info ||
          NoticeKind.warning:
        final error = themeColors['errorForeground'];
        final (icon, color) = switch (item.kind) {
          NoticeKind.error => (Icons.error_outline_rounded, error),
          NoticeKind.warning || NoticeKind.retry => (
            Icons.warning_amber_rounded,
            themeColors['notificationsWarningIcon.foreground'],
          ),
          _ => (Icons.info_outline_rounded, AppColors.textMuted),
        };
        return Padding(
          padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 3),
          child: Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Padding(
                padding: const EdgeInsets.only(top: 2),
                child: Icon(icon, size: 14, color: color),
              ),
              const SizedBox(width: 8),
              Expanded(
                child: Text(
                  text,
                  style: TextStyle(
                    color: item.kind == NoticeKind.error
                        ? error
                        : AppColors.textMuted,
                    fontSize: 12.5,
                    height: 1.45,
                  ),
                ),
              ),
            ],
          ),
        );
    }
  }
}

/// Inline handoff divider shown when a conversation switches between two
/// kernels (`[from icon] --- 已无缝传递上下文到 {target} ---> [to icon]`).
class KernelSwitchRow extends StatelessWidget {
  const KernelSwitchRow({super.key, required this.item});

  final KernelSwitchItem item;

  static String resolveName(String id, [String? name]) {
    if (name != null && name.isNotEmpty) return name;
    return switch (id) {
      'claude-code' || 'claude' => 'Claude Code',
      'antigravity-acp' || 'antigravity' || 'agy' => 'Antigravity',
      'codebuddy-acp' || 'codebuddy' => 'CodeBuddy',
      'codex' => 'Codex',
      _ => id,
    };
  }

  static String? _iconAsset(String id) => switch (id) {
    'claude-code' || 'claude' => 'assets/model_icons/claudecode.svg',
    'antigravity-acp' || 'antigravity' || 'agy' => 'assets/model_icons/google.svg',
    'codex' => 'assets/model_icons/openai.svg',
    _ => null,
  };

  Widget _kernelIcon(String id) {
    final asset = _iconAsset(id);
    if (asset != null) {
      return SvgPicture.asset(
        asset,
        width: 14,
        height: 14,
        colorFilter: ColorFilter.mode(AppColors.textMuted, BlendMode.srcIn),
      );
    }
    if (id == 'codebuddy-acp' || id == 'codebuddy') {
      return Image.asset(
        'assets/provider_logos/codebuddy.png',
        width: 14,
        height: 14,
      );
    }
    return Icon(Icons.auto_awesome_outlined, size: 14, color: AppColors.textMuted);
  }

  @override
  Widget build(BuildContext context) {
    final targetName = resolveName(item.toKernel, item.toName);
    final lineColor = AppColors.partBorder;
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 8),
      child: Row(
        children: [
          _kernelIcon(item.fromKernel),
          const SizedBox(width: 6),
          Expanded(child: Divider(color: lineColor, height: 1)),
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 8),
            child: Text(
              '已无缝传递上下文到 $targetName',
              style: TextStyle(fontSize: 11.5, color: AppColors.textFaint),
            ),
          ),
          Expanded(child: Divider(color: lineColor, height: 1)),
          const SizedBox(width: 6),
          _kernelIcon(item.toKernel),
        ],
      ),
    );
  }
}
