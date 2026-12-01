import 'dart:async';

import 'package:flutter/material.dart';

import '../../channel/channel_setup.dart' show ChannelSetup;
import '../../kernel/agent_kernel.dart';
import '../../kernel/kernel_types.dart';
import '../../l10n/l10n.dart';
import '../../models/model_provider.dart' show ProviderProtocol, parseModelRef;
import '../../models/model_providers.dart';
import '../../models/model_runtime.dart' show codexService;
import '../../models/model_welcome.dart';
import '../../settings/settings_dialog.dart'
    show SettingsOpener, SettingsSection;
import '../../theme/app_theme.dart';
import '../../theme/codicons.dart';
import '../chat_session.dart';
import '../resume_after_reset.dart';
import '../widgets/hover_builder.dart';
import 'composer_picker.dart';
import 'pickers_row.dart';

/// Two-level cascading picker for [session]'s channel (provider/group) and
/// model, with each model's settings (its effort, its context) beside it:
/// the composer's, and the one a plan is started with. With no model to run
/// on, one that sets a model up ([showModelWelcome]); nothing where the
/// kernel picks no model.
class SessionModelPicker extends StatefulWidget {
  const SessionModelPicker({
    super.key,
    required this.session,
    this.pickerKey,
    this.tooltip,
    this.tapRegionGroupId,
    this.focusNode,
  });

  final ChatSession session;

  /// The model picker's own, to open it from a keybinding.
  final GlobalKey<ComposerPickerState>? pickerKey;

  /// See [ComposerPicker.tooltip], [ComposerPicker.tapRegionGroupId] and
  /// [ComposerPicker.focusNode].
  final String? tooltip;
  final Object? tapRegionGroupId;
  final FocusNode? focusNode;

  @override
  State<SessionModelPicker> createState() => _SessionModelPickerState();
}

class _SessionModelPickerState extends State<SessionModelPicker> {
  final GlobalKey<ComposerPickerState> _ownModelPickerKey = GlobalKey();
  final Map<String, String> _lastModelByChannel = {};

  GlobalKey<ComposerPickerState> get _modelPickerKey =>
      widget.pickerKey ?? _ownModelPickerKey;

  /// The model with its settings, e.g. "Opus · 1M · High": the context
  /// only when it is not the standard one. The one answering in its place
  /// ([fallback]) in its stead.
  String _label(KernelOption model, {String? fallback}) => [
    fallback ?? model.label,
    for (final setting in widget.session.modelSettings(model.id))
      if (setting.selected case final selected?
          when setting.kind != KernelChoiceKind.context ||
              selected != setting.options.first)
        selected.label,
  ].join(' · ');

  /// Beside a model of the account's plan, last: whether an agent stopped
  /// at its usage limit goes on by itself once it resets. Not where it
  /// cannot be set.
  ModelSettingChoice? _resumeAfterLimit(BuildContext context, String model) {
    final write = ResumeAfterResetSetting.write;
    if (write == null || !widget.session.continuesAfterLimit(model)) {
      return null;
    }
    final on = KernelOption(
      'on',
      context.l10n.resumeAfterLimitToggle,
      Icons.schedule_send_rounded,
      '',
    );
    final enabled = ResumeAfterResetSetting.current();
    return ModelSettingChoice(
      kind: null,
      options: [on],
      selected: enabled ? on : null,
      toggle: true,
      onSelected: (_) => write(!enabled),
    );
  }

  /// Beside a model of ChatGPT accounts, last: whether an account out of
  /// quota uses up a reset credit of its own by itself.
  ModelSettingChoice? _autoResetCredits(BuildContext context, String model) {
    final providers = ModelProviders.current;
    final provider = providers.provider(parseModelRef(model)?.provider);
    // Reset credits are ChatGPT's.
    if (provider == null || provider.protocol != ProviderProtocol.codex) {
      return null;
    }
    final on = KernelOption(
      'on',
      context.l10n.autoResetCreditsToggle,
      Icons.restart_alt_rounded,
      '',
    );
    final enabled = provider.autoResetCredits;
    return ModelSettingChoice(
      kind: null,
      options: [on],
      selected: enabled ? on : null,
      toggle: true,
      onSelected: (_) => unawaited(() async {
        final now = providers.provider(provider.id) ?? provider;
        await providers.save(now.copyWith(autoResetCredits: !enabled));
        // Turned on: one out of quota already uses its credit now.
        if (!enabled) {
          await codexService.refreshUsage(
            providers.provider(provider.id) ?? now,
          );
        }
      }()),
    );
  }

  List<ComposerPickerFooter> _manageFooters(BuildContext context) {
    final l10n = context.l10n;
    return [
      if (SettingsOpener.maybeOf(context) case final open?)
        (
          label: ChannelSetup.channelBuild
              ? l10n.channelAccountTitle
              : l10n.modelsManage,
          icon: Icons.tune_rounded,
          onTap: () => open(SettingsSection.models),
        ),
    ];
  }

  ComposerPicker _buildModelPicker(
    BuildContext context, {
    required List<KernelOption> options,
    required KernelOption selected,
    required ValueChanged<KernelOption> onSelected,
  }) {
    final l10n = context.l10n;
    // Another answering in the picked one's place: its name, cautioned,
    // the picked one a click away.
    final fallback = widget.session.fallbackModel;
    final picked = selected.label;
    return ComposerPicker(
      key: _modelPickerKey,
      options: options,
      selected: selected,
      label: _label(selected, fallback: fallback),
      foreground: fallback == null ? null : AppColors.caution,
      // Each its name alone, one line; its maker's logo tells the rest.
      describes: false,
      settingsOf: (option) => [
        ...widget.session.modelSettings(option.id),
        ?_resumeAfterLimit(context, option.id),
        ?_autoResetCredits(context, option.id),
      ],
      tooltip: fallback == null
          ? widget.tooltip
          : l10n.modelsFallbackHint(picked, fallback),
      menuWidth: 260,
      searchPlaceholder: l10n.modelsSearch,
      footers: [
        if (fallback != null)
          (
            label: l10n.modelsFallbackSwitchBack(picked),
            icon: Icons.undo_rounded,
            onTap: widget.session.endModelFallback,
          ),
        ..._manageFooters(context),
      ],
      tapRegionGroupId: widget.tapRegionGroupId,
      focusNode: widget.focusNode,
      onSelected: onSelected,
    );
  }

  @override
  Widget build(BuildContext context) => ListenableBuilder(
    // Its switches turned, as settings.json says.
    listenable: Listenable.merge([
      ?ResumeAfterResetSetting.changes,
      ModelProviders.current,
    ]),
    builder: (context, _) => _build(context),
  );

  Widget _build(BuildContext context) {
    final model = widget.session.models;
    final l10n = context.l10n;
    if (model == null) {
      if (!widget.session.health.noModel) return const SizedBox.shrink();
      return _SetUpPill(
        label: l10n.modelSetUp,
        onTap: () => unawaited(showModelWelcome(context)),
      );
    }

    final hasGroups = model.options.any((o) => o.group != null);
    if (!hasGroups) {
      return _buildModelPicker(
        context,
        options: model.options,
        selected: model.selected,
        onSelected: model.onSelected,
      );
    }

    KernelOptionGroup groupOf(KernelOption option) =>
        option.group ??
        KernelOptionGroup(widget.session.kernel.id, widget.session.kernel.label);

    final groups = <KernelOptionGroup>[];
    final seenIds = <String>{};
    for (final option in model.options) {
      final g = groupOf(option);
      if (seenIds.add(g.id)) {
        groups.add(g);
      }
    }

    final selectedGroup = groupOf(model.selected);
    _lastModelByChannel[selectedGroup.id] = model.selected.id;

    final channelOptions = [
      for (final g in groups)
        KernelOption(
          g.id,
          g.label,
          Icons.hub_outlined,
          g.warning ?? '',
          caution: g.warning != null,
          iconBuilder: g.iconBuilder,
        ),
    ];
    final selectedChannel = channelOptions.firstWhere(
      (c) => c.id == selectedGroup.id,
      orElse: () => channelOptions.first,
    );
    final channelModels = [
      for (final o in model.options)
        if (groupOf(o).id == selectedChannel.id) o,
    ];
    final selectedModel = channelModels.contains(model.selected)
        ? model.selected
        : channelModels.first;

    final channelPicker = ComposerPicker(
      options: channelOptions,
      selected: selectedChannel,
      describes: channelOptions.any((c) => c.description.isNotEmpty),
      descriptionAside: true,
      menuWidth: 240,
      searchPlaceholder: l10n.channelsSearch,
      footers: _manageFooters(context),
      tapRegionGroupId: widget.tapRegionGroupId,
      focusNode: widget.focusNode,
      onSelected: (channel) {
        if (channel.id == selectedChannel.id) return;
        final targetModels = [
          for (final o in model.options)
            if (groupOf(o).id == channel.id) o,
        ];
        if (targetModels.isEmpty) return;
        final lastId = _lastModelByChannel[channel.id];
        final next = targetModels.firstWhere(
          (o) => o.id == lastId,
          orElse: () => targetModels.first,
        );
        model.onSelected(next);
        WidgetsBinding.instance.addPostFrameCallback((_) {
          if (mounted) _modelPickerKey.currentState?.open();
        });
      },
    );

    final modelPicker = _buildModelPicker(
      context,
      options: channelModels,
      selected: selectedModel,
      onSelected: model.onSelected,
    );

    return LayoutBuilder(
      builder: (context, constraints) {
        final channel = Semantics(container: true, child: channelPicker);
        final model = Semantics(container: true, child: modelPicker);
        if (constraints.hasBoundedWidth) {
          return PickersRow(
            maxWidth: constraints.maxWidth,
            children: [
              channel,
              const SizedBox(width: 2),
              model,
            ],
          );
        }
        return Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            channel,
            const SizedBox(width: 2),
            model,
          ],
        );
      },
    );
  }
}

/// In the model's place while there is none: as its pill, in the accent,
/// a click away from setting one up.
class _SetUpPill extends StatelessWidget {
  const _SetUpPill({required this.label, required this.onTap});

  final String label;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final accent = AppColors.accent;
    return HoverBuilder(
      cursor: SystemMouseCursors.click,
      builder: (context, hovered) => GestureDetector(
        onTap: onTap,
        child: AnimatedContainer(
          duration: const Duration(milliseconds: 120),
          height: 22,
          padding: const EdgeInsets.symmetric(horizontal: 8),
          decoration: BoxDecoration(
            color: accent.withValues(alpha: hovered ? .2 : .12),
            border: Border.all(color: accent.withValues(alpha: .4)),
            borderRadius: BorderRadius.circular(11),
          ),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              Icon(Codicons.sparkle, size: 13, color: accent),
              const SizedBox(width: 4),
              Text(label, style: TextStyle(color: accent, fontSize: 12)),
            ],
          ),
        ),
      ),
    );
  }
}
