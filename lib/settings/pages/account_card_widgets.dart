import 'package:flutter/material.dart';

import '../../ide/ide_spinning.dart';
import '../../models/model_provider.dart';
import '../../theme/app_theme.dart';
import '../../theme/codicons.dart';
import '../../theme/workbench_theme.dart' show themeColors;
import 'settings_widgets.dart';

/// Shared visual threshold color for a remaining quota percentage (0–100).
Color accountQuotaBarColor(int percent) {
  final pct = percent.clamp(0, 100);
  if (pct < 30) return themeColors['errorForeground'];
  if (pct < 60) return const Color(0xFFD97706);
  return AppColors.added;
}

/// Formats numeric credit totals cleanly (strips trailing `.0` / `.00`).
String formatAccountCredits(double value) {
  if (value == value.roundToDouble()) return value.round().toString();
  final fixed = value.toStringAsFixed(1);
  return fixed.endsWith('.0') ? fixed.substring(0, fixed.length - 2) : fixed;
}

/// Responsive multi-column grid where every card in a row has identical width
/// AND identical height (via [IntrinsicHeight] + stretched [Row]).
class AccountCardGrid extends StatelessWidget {
  const AccountCardGrid({
    super.key,
    required this.children,
    this.minCardWidth = 318,
    this.spacing = 14,
  });

  final List<Widget> children;
  final double minCardWidth;
  final double spacing;

  @override
  Widget build(BuildContext context) {
    if (children.isEmpty) return const SizedBox.shrink();
    return LayoutBuilder(
      builder: (context, constraints) {
        final maxWidth = constraints.maxWidth.isFinite
            ? constraints.maxWidth
            : minCardWidth * 2 + spacing;
        final columns = ((maxWidth + spacing) / (minCardWidth + spacing))
            .floor()
            .clamp(1, 6);
        final rows = <Widget>[];
        for (var i = 0; i < children.length; i += columns) {
          if (i > 0) rows.add(SizedBox(height: spacing));
          rows.add(
            IntrinsicHeight(
              child: Row(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  for (var col = 0; col < columns; col++) ...[
                    if (col > 0) SizedBox(width: spacing),
                    Expanded(
                      child: i + col < children.length
                          ? children[i + col]
                          : const SizedBox.shrink(),
                    ),
                  ],
                ],
              ),
            ),
          );
        }
        return Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: rows,
        );
      },
    );
  }
}

/// Unified translucent pill badge used across all account cards & list rows.
class AccountCardBadge extends StatelessWidget {
  const AccountCardBadge({
    super.key,
    required this.label,
    required this.color,
  });

  final String label;
  final Color color;

  @override
  Widget build(BuildContext context) => Container(
    padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 2),
    decoration: BoxDecoration(
      color: color.withValues(alpha: 0.14),
      borderRadius: BorderRadius.circular(10),
      border: Border.all(color: color.withValues(alpha: 0.4)),
    ),
    child: Text(
      label,
      style: SettingsText.description.copyWith(
        fontSize: 10.5,
        fontWeight: FontWeight.w600,
        color: color,
        height: 1.2,
      ),
    ),
  );
}

/// Unified compact action icon button for account card & list footers.
class AccountCardActionIcon extends StatelessWidget {
  const AccountCardActionIcon({
    super.key,
    required this.icon,
    required this.tooltip,
    this.color,
    this.spinning = false,
    this.onTap,
  });

  final IconData icon;
  final String tooltip;
  final Color? color;
  final bool spinning;
  final VoidCallback? onTap;

  @override
  Widget build(BuildContext context) {
    final effectiveColor = onTap == null && color == null
        ? SettingsColors.textQuaternary
        : (color ?? SettingsColors.textSecondary);
    final iconWidget = Icon(icon, size: 14, color: effectiveColor);
    return Tooltip(
      message: tooltip,
      child: InkWell(
        borderRadius: BorderRadius.circular(6),
        onTap: onTap,
        child: SizedBox(
          width: 28,
          height: 26,
          child: Center(
            child: spinning ? IdeSpinning(iconWidget) : iconWidget,
          ),
        ),
      ),
    );
  }
}

/// Data model for a single tile inside [AccountQuotaPanel].
class AccountQuotaTileData {
  const AccountQuotaTileData({
    required this.label,
    required this.percent,
    this.subtitle,
    this.trailingSubtitle,
  });

  final String label;
  final int percent;
  final String? subtitle;
  final String? trailingSubtitle;
}

/// Data model for the top summary bar of [AccountQuotaPanel] (e.g.
/// "当前总积分  3252 / 5181 · 63%" for CodeBuddy, or "综合配额  85%" for
/// Antigravity).
class AccountQuotaSummaryData {
  const AccountQuotaSummaryData({
    required this.label,
    required this.valueText,
    this.secondaryText,
    this.percent,
  });

  final String label;
  final String valueText;
  final String? secondaryText;
  final int? percent;
}

/// Unified quota container with top summary bar + 2-column tile grid and a
/// consistent minimum height so cards with 0–4 tiles share identical height.
class AccountQuotaPanel extends StatelessWidget {
  const AccountQuotaPanel({
    super.key,
    required this.summary,
    required this.tiles,
    required this.emptyText,
    this.isError = false,
    this.minHeight = 192,
  });

  final AccountQuotaSummaryData summary;
  final List<AccountQuotaTileData> tiles;
  final String emptyText;
  final bool isError;
  final double minHeight;

  @override
  Widget build(BuildContext context) {
    final pct = summary.percent?.clamp(0, 100);
    final barColor = pct != null
        ? accountQuotaBarColor(pct)
        : SettingsColors.stroke;
    return Container(
      constraints: BoxConstraints(minHeight: minHeight),
      padding: const EdgeInsets.all(10),
      decoration: BoxDecoration(
        color: AppColors.code,
        borderRadius: BorderRadius.circular(10),
        border: Border.all(color: SettingsColors.divider),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          // Top summary bar (Total Credits / Composite Quota)
          Row(
            children: [
              Text(
                summary.label,
                style: SettingsText.description.copyWith(
                  fontSize: 11.5,
                  color: SettingsColors.textSecondary,
                  fontWeight: FontWeight.w500,
                ),
              ),
              const Spacer(),
              Text(
                summary.valueText,
                style: SettingsText.label.copyWith(
                  fontSize: 12.5,
                  fontWeight: FontWeight.w700,
                  color: SettingsColors.textPrimary,
                  fontFeatures: const [FontFeature.tabularFigures()],
                ),
              ),
              if (summary.secondaryText != null &&
                  summary.secondaryText!.isNotEmpty) ...[
                const SizedBox(width: 5),
                Text(
                  summary.secondaryText!,
                  style: SettingsText.description.copyWith(
                    fontSize: 11,
                    fontWeight: FontWeight.w600,
                    color: pct != null ? barColor : SettingsColors.textTertiary,
                    fontFeatures: const [FontFeature.tabularFigures()],
                  ),
                ),
              ],
            ],
          ),
          const SizedBox(height: 5),
          ClipRRect(
            borderRadius: BorderRadius.circular(3),
            child: LinearProgressIndicator(
              value: pct != null ? pct / 100.0 : 0,
              minHeight: 4.5,
              backgroundColor: SettingsColors.stroke,
              valueColor: AlwaysStoppedAnimation(barColor),
            ),
          ),
          const SizedBox(height: 8),
          Divider(height: 1, color: SettingsColors.divider),
          const SizedBox(height: 8),
          if (tiles.isEmpty)
            ConstrainedBox(
              constraints: const BoxConstraints(minHeight: 92),
              child: Center(
                child: Padding(
                  padding: const EdgeInsets.symmetric(vertical: 12),
                  child: Text(
                    emptyText,
                    textAlign: TextAlign.center,
                    style: SettingsText.description.copyWith(
                      fontSize: 11.5,
                      color: isError
                          ? themeColors['errorForeground']
                          : SettingsColors.textSecondary,
                    ),
                  ),
                ),
              ),
            )
          else
            Column(
              children: [
                for (var row = 0; row < tiles.length; row += 2) ...[
                  if (row > 0) const SizedBox(height: 6),
                  Row(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Expanded(child: _QuotaTile(tile: tiles[row])),
                      const SizedBox(width: 6),
                      Expanded(
                        child: row + 1 < tiles.length
                            ? _QuotaTile(tile: tiles[row + 1])
                            : const SizedBox.shrink(),
                      ),
                    ],
                  ),
                ],
              ],
            ),
        ],
      ),
    );
  }
}

class _QuotaTile extends StatelessWidget {
  const _QuotaTile({required this.tile});

  final AccountQuotaTileData tile;

  @override
  Widget build(BuildContext context) {
    final pct = tile.percent.clamp(0, 100);
    final barColor = accountQuotaBarColor(pct);
    final bgTint = pct < 30 ? barColor.withValues(alpha: 0.08) : null;
    final sub = tile.subtitle ?? '';
    final trailing = tile.trailingSubtitle ?? '';

    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 6),
      decoration: BoxDecoration(
        color: bgTint ?? Colors.transparent,
        borderRadius: BorderRadius.circular(7),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Expanded(
                child: Text(
                  tile.label,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: SettingsText.description.copyWith(
                    fontSize: 11,
                    fontWeight: FontWeight.w500,
                    color: SettingsColors.textPrimary,
                  ),
                ),
              ),
              const SizedBox(width: 4),
              Text(
                '$pct%',
                style: SettingsText.description.copyWith(
                  fontSize: 11,
                  fontWeight: FontWeight.w600,
                  color: barColor,
                  fontFeatures: const [FontFeature.tabularFigures()],
                ),
              ),
            ],
          ),
          const SizedBox(height: 4),
          ClipRRect(
            borderRadius: BorderRadius.circular(3),
            child: LinearProgressIndicator(
              value: pct / 100.0,
              minHeight: 4,
              backgroundColor: SettingsColors.stroke,
              valueColor: AlwaysStoppedAnimation(barColor),
            ),
          ),
          const SizedBox(height: 3),
          SizedBox(
            height: 14,
            child: Row(
              children: [
                if (sub.isNotEmpty)
                  Expanded(
                    child: Text(
                      sub,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: SettingsText.description.copyWith(
                        fontSize: 10.5,
                        color: pct < 30
                            ? barColor
                            : SettingsColors.textTertiary,
                        fontFeatures: const [FontFeature.tabularFigures()],
                      ),
                    ),
                  )
                else
                  const Spacer(),
                if (trailing.isNotEmpty)
                  Text(
                    trailing,
                    style: SettingsText.description.copyWith(
                      fontSize: 10,
                      color: SettingsColors.textQuaternary,
                    ),
                  ),
              ],
            ),
          ),
        ],
      ),
    );
  }
}

/// Uniform desktop account card frame shared by CodeBuddy & Antigravity so all
/// account card types look identical and align cleanly in [AccountCardGrid].
class AccountCardFrame extends StatelessWidget {
  const AccountCardFrame({
    super.key,
    required this.isActive,
    required this.selected,
    required this.onSelectedChanged,
    required this.displayName,
    required this.nameTooltip,
    required this.badges,
    required this.tags,
    this.note,
    required this.onEditMeta,
    required this.quotaPanel,
    required this.switchTimeText,
    required this.hasProxy,
    required this.hasOwnProxy,
    required this.proxyTooltip,
    required this.onEditProxy,
    required this.actions,
  });

  final bool isActive;
  final bool selected;
  final ValueChanged<bool> onSelectedChanged;
  final String displayName;
  final String nameTooltip;
  final List<Widget> badges;
  final List<String> tags;
  final String? note;
  final VoidCallback onEditMeta;
  final Widget quotaPanel;
  final String switchTimeText;
  final bool hasProxy;
  final bool hasOwnProxy;
  final String proxyTooltip;
  final VoidCallback onEditProxy;
  final List<Widget> actions;

  @override
  Widget build(BuildContext context) {
    final accent = themeColors['focusBorder'];
    return Container(
      padding: const EdgeInsets.all(14),
      decoration: BoxDecoration(
        color: SettingsColors.card,
        borderRadius: BorderRadius.circular(14),
        border: Border.all(
          color: isActive ? accent : SettingsColors.stroke,
          width: isActive ? 1.5 : 1,
        ),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          // 1. Header: Checkbox + Display name + Unified Badges
          Row(
            children: [
              SizedBox(
                width: 18,
                height: 18,
                child: Checkbox(
                  value: selected,
                  onChanged: (v) => onSelectedChanged(v == true),
                ),
              ),
              const SizedBox(width: 8),
              Expanded(
                child: Tooltip(
                  message: nameTooltip,
                  child: Text(
                    displayName,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: SettingsText.label.copyWith(
                      fontWeight: FontWeight.w600,
                      fontSize: 13.5,
                    ),
                  ),
                ),
              ),
              for (final badge in badges) ...[
                const SizedBox(width: 5),
                badge,
              ],
            ],
          ),
          const SizedBox(height: 10),

          // 2. Note & Tags strip
          Wrap(
            spacing: 6,
            runSpacing: 4,
            crossAxisAlignment: WrapCrossAlignment.center,
            children: [
              InkWell(
                borderRadius: BorderRadius.circular(10),
                onTap: onEditMeta,
                child: Container(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 8,
                    vertical: 3,
                  ),
                  decoration: BoxDecoration(
                    color: accent.withValues(alpha: 0.12),
                    borderRadius: BorderRadius.circular(10),
                  ),
                  child: Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Icon(Codicons.note, size: 11, color: accent),
                      const SizedBox(width: 4),
                      Text(
                        '账号备注',
                        style: SettingsText.description.copyWith(
                          fontSize: 11,
                          color: accent,
                          fontWeight: FontWeight.w500,
                        ),
                      ),
                    ],
                  ),
                ),
              ),
              for (final tag in tags)
                Container(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 7,
                    vertical: 2,
                  ),
                  decoration: BoxDecoration(
                    color: AppColors.code,
                    borderRadius: BorderRadius.circular(10),
                    border: Border.all(color: SettingsColors.stroke),
                  ),
                  child: Text(
                    tag,
                    style: SettingsText.description.copyWith(fontSize: 11),
                  ),
                ),
            ],
          ),
          if (note != null && note!.isNotEmpty) ...[
            const SizedBox(height: 6),
            Text(
              note!,
              maxLines: 2,
              overflow: TextOverflow.ellipsis,
              style: SettingsText.description.copyWith(
                fontSize: 12,
                color: SettingsColors.textSecondary,
              ),
            ),
          ],

          const SizedBox(height: 10),

          // 3. Stretched Quota Panel (keeps footers aligned across row!)
          Expanded(child: quotaPanel),

          const SizedBox(height: 10),

          // 4. Switch timestamp
          Row(
            children: [
              Icon(
                Codicons.history,
                size: 12,
                color: SettingsColors.textQuaternary,
              ),
              const SizedBox(width: 5),
              Text(
                switchTimeText,
                style: SettingsText.description.copyWith(
                  fontSize: 11.5,
                  color: SettingsColors.textTertiary,
                ),
              ),
            ],
          ),

          const SizedBox(height: 10),
          Divider(height: 1, color: SettingsColors.divider),
          const SizedBox(height: 8),

          // 5. Bottom action bar: Proxy pill + Action icons
          Row(
            children: [
              Tooltip(
                message: proxyTooltip,
                child: InkWell(
                  borderRadius: BorderRadius.circular(10),
                  onTap: onEditProxy,
                  child: Container(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 8,
                      vertical: 4,
                    ),
                    decoration: BoxDecoration(
                      color: hasProxy
                          ? accent.withValues(alpha: 0.12)
                          : AppColors.code,
                      borderRadius: BorderRadius.circular(10),
                      border: Border.all(
                        color: hasProxy
                            ? accent.withValues(alpha: 0.45)
                            : SettingsColors.stroke,
                      ),
                    ),
                    child: Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Icon(
                          Codicons.shield,
                          size: 12,
                          color: hasProxy
                              ? accent
                              : SettingsColors.textSecondary,
                        ),
                        const SizedBox(width: 4),
                        Text(
                          hasOwnProxy ? '专属代理' : '代理',
                          style: SettingsText.description.copyWith(
                            fontSize: 11.5,
                            color: hasProxy
                                ? accent
                                : SettingsColors.textSecondary,
                          ),
                        ),
                      ],
                    ),
                  ),
                ),
              ),
              const Spacer(),
              ...actions,
            ],
          ),
        ],
      ),
    );
  }
}

/// Interactive model chip shared by Antigravity & CodeBuddy settings tabs:
/// left portion toggles enablement, right icon opens [showModelEditDialog] so
/// each model's context window, effort levels, display name, images, and
/// pricing can be configured individually.
class AccountModelChip extends StatelessWidget {
  const AccountModelChip({
    super.key,
    required this.model,
    required this.onToggle,
    required this.onEdit,
    this.onDelete,
  });

  final ProviderModel model;
  final ValueChanged<bool> onToggle;
  final VoidCallback onEdit;
  final VoidCallback? onDelete;

  String? _metaSummary() {
    final parts = <String>[];
    if (model.contextWindow case final tokens?) {
      parts.add(formatTokens(tokens));
    } else if (model.contexts case final list? when list.isNotEmpty) {
      parts.add(formatTokens(model.initialContext));
    }
    if (model.efforts case final efforts?) {
      parts.add(efforts.isEmpty ? '无思考' : '思考${efforts.length}档');
    }
    if (!model.images) {
      parts.add('纯文本');
    }
    return parts.isEmpty ? null : parts.join('·');
  }

  @override
  Widget build(BuildContext context) {
    final accent = themeColors['focusBorder'];
    final enabled = model.enabled;
    final meta = _metaSummary();
    return Container(
      decoration: BoxDecoration(
        color: enabled ? accent.withValues(alpha: 0.14) : AppColors.code,
        borderRadius: BorderRadius.circular(8),
        border: Border.all(
          color: enabled
              ? accent.withValues(alpha: 0.45)
              : SettingsColors.stroke,
        ),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          InkWell(
            borderRadius: const BorderRadius.horizontal(
              left: Radius.circular(7),
            ),
            onTap: () => onToggle(!enabled),
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 5),
              child: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  if (enabled) ...[
                    Icon(Codicons.check, size: 12, color: accent),
                    const SizedBox(width: 4),
                  ],
                  Text(
                    model.displayName,
                    style: SettingsText.description.copyWith(
                      fontSize: 11.5,
                      fontWeight: enabled ? FontWeight.w500 : FontWeight.w400,
                      color: enabled
                          ? SettingsColors.textPrimary
                          : SettingsColors.textSecondary,
                    ),
                  ),
                  if (meta != null) ...[
                    const SizedBox(width: 5),
                    Text(
                      meta,
                      style: SettingsText.description.copyWith(
                        fontSize: 10.5,
                        color: enabled ? accent : SettingsColors.textTertiary,
                        fontFeatures: const [FontFeature.tabularFigures()],
                      ),
                    ),
                  ],
                ],
              ),
            ),
          ),
          Container(width: 1, height: 14, color: SettingsColors.divider),
          Tooltip(
            message: '编辑模型（上下文长度、思考强度、名称等）',
            child: InkWell(
              borderRadius: onDelete == null
                  ? const BorderRadius.horizontal(right: Radius.circular(7))
                  : BorderRadius.zero,
              onTap: onEdit,
              child: Padding(
                padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 5),
                child: Icon(
                  Codicons.edit,
                  size: 11.5,
                  color: enabled ? accent : SettingsColors.textTertiary,
                ),
              ),
            ),
          ),
          if (onDelete != null) ...[
            Container(width: 1, height: 14, color: SettingsColors.divider),
            Tooltip(
              message: '删除自定义模型',
              child: InkWell(
                borderRadius: const BorderRadius.horizontal(
                  right: Radius.circular(7),
                ),
                onTap: onDelete,
                child: Padding(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 5,
                    vertical: 5,
                  ),
                  child: Icon(
                    Codicons.close,
                    size: 11,
                    color: SettingsColors.textTertiary,
                  ),
                ),
              ),
            ),
          ],
        ],
      ),
    );
  }
}

/// Live progress banner shown while installing or updating a managed CLI
/// (Antigravity / CodeBuddy). Displays stage text, percentage, elapsed time,
/// a determinate/indeterminate progress bar, and an optional live log line.
class CliInstallProgressBanner extends StatelessWidget {
  const CliInstallProgressBanner({
    super.key,
    required this.stage,
    this.progress,
    this.detail,
    this.elapsed,
  });

  final String stage;
  final double? progress;
  final String? detail;
  final Duration? elapsed;

  @override
  Widget build(BuildContext context) {
    final pct = progress == null
        ? null
        : (progress!.clamp(0.0, 1.0) * 100).round();
    final elapsedText = elapsed == null ? null : '${elapsed!.inSeconds}s';
    final accent = AppColors.accent;
    return Container(
      margin: const EdgeInsets.only(top: 10),
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
      decoration: BoxDecoration(
        color: accent.withValues(alpha: 0.06),
        borderRadius: BorderRadius.circular(8),
        border: Border.all(color: accent.withValues(alpha: 0.28)),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Row(
            children: [
              SizedBox(
                width: 13,
                height: 13,
                child: CircularProgressIndicator(
                  strokeWidth: 1.8,
                  color: accent,
                ),
              ),
              const SizedBox(width: 8),
              Expanded(
                child: Text(
                  stage,
                  style: SettingsText.label.copyWith(
                    fontSize: 12,
                    fontWeight: FontWeight.w500,
                  ),
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                ),
              ),
              if (pct != null) ...[
                const SizedBox(width: 8),
                Text(
                  '$pct%',
                  style: SettingsText.label.copyWith(
                    fontSize: 12,
                    fontWeight: FontWeight.w600,
                    color: accent,
                  ),
                ),
              ],
              if (elapsedText != null) ...[
                const SizedBox(width: 8),
                Text(
                  elapsedText,
                  style: SettingsText.description.copyWith(fontSize: 11),
                ),
              ],
            ],
          ),
          const SizedBox(height: 8),
          ClipRRect(
            borderRadius: BorderRadius.circular(4),
            child: LinearProgressIndicator(
              value: progress?.clamp(0.0, 1.0),
              minHeight: 5,
              backgroundColor: SettingsColors.stroke.withValues(alpha: 0.5),
              valueColor: AlwaysStoppedAnimation<Color>(accent),
            ),
          ),
          if (detail != null && detail!.trim().isNotEmpty) ...[
            const SizedBox(height: 6),
            Text(
              detail!.trim(),
              style: SettingsText.description.copyWith(
                fontFamily: 'monospace',
                fontSize: 10.5,
                color: SettingsColors.textTertiary,
              ),
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
            ),
          ],
        ],
      ),
    );
  }
}
