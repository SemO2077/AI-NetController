import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../services/ai_companion_controller.dart';
import '../../services/app_preferences.dart';
import '../../state/fleet_state.dart';
import '../../theme/fluid_theme.dart';
import '../widgets/telemetry_summary_strip.dart';

/// Sandboxed command console tab/pane for executing host commands and inspecting logs.
class TerminalConsoleTab extends ConsumerWidget {
  final HostState? host;
  final bool isEmbedded;
  final List<HostState> hosts;
  final TextEditingController commandController;
  final List<CommandLogItem> commandLogs;
  final Future<void> Function(String cmd, HostState? targetHost)
      onDispatchCommand;
  final VoidCallback onClearLogs;
  final void Function(HostState host, {String? draftPrompt}) onOpenAiForHost;
  final VoidCallback onSwitchToAiTab;
  final void Function(String message) onShowToast;

  const TerminalConsoleTab({
    super.key,
    required this.host,
    required this.isEmbedded,
    required this.hosts,
    required this.commandController,
    required this.commandLogs,
    required this.onDispatchCommand,
    required this.onClearLogs,
    required this.onOpenAiForHost,
    required this.onSwitchToAiTab,
    required this.onShowToast,
  });

  static const List<String> _presetCommands = [
    'Get-Process | Sort-Object CPU -Descending | Select -First 8',
    'ipconfig /all',
    'Get-Service | Where-Object Status -eq "Running"',
    'systeminfo',
    'nvidia-smi',
  ];

  Widget _buildSectionHeader(BuildContext context, String title) {
    final palette = context.palette;
    final primary = palette.primary;
    return Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        Container(
          width: 3,
          height: 12,
          margin: const EdgeInsets.only(right: 7),
          decoration: BoxDecoration(
            color: primary,
            borderRadius: BorderRadius.circular(2),
            boxShadow: [
              BoxShadow(
                color: primary.withValues(alpha: 0.55),
                blurRadius: 6,
              ),
            ],
          ),
        ),
        Flexible(
          child: Text(
            title,
            style: TextStyle(
              color: palette.textSecondary,
              fontSize: context.fluidFont(10),
              fontWeight: FontWeight.bold,
              letterSpacing: 1.5,
            ),
          ),
        ),
      ],
    );
  }

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final palette = context.palette;
    final primary = palette.primary;
    final terminalHistory = ref.watch(
      appPreferencesProvider.select((p) => p.terminalHistory),
    );
    final activeHost = host;
    final targetHeader = activeHost != null
        ? 'Command Console · ${activeHost.name} (${activeHost.ip})'
        : 'Command Console · Select or Add a Host';

    return ListView(
      physics: const BouncingScrollPhysics(),
      padding: isEmbedded ? EdgeInsets.zero : FluidSize.pagePadding(context),
      children: [
        Wrap(
          alignment: WrapAlignment.spaceBetween,
          crossAxisAlignment: WrapCrossAlignment.center,
          spacing: 8,
          runSpacing: 6,
          children: [
            _buildSectionHeader(context, targetHeader),
            if (!isEmbedded && hosts.length > 1 && activeHost != null)
              ConstrainedBox(
                constraints: const BoxConstraints(maxWidth: 180),
                child: DropdownButtonHideUnderline(
                  child: DropdownButton<String>(
                    value: activeHost.id,
                    isExpanded: true,
                    isDense: true,
                    dropdownColor: palette.surfaceElevated,
                    style: TextStyle(
                      color: primary,
                      fontFamily: 'monospace',
                      fontWeight: FontWeight.w700,
                      fontSize: 11.5,
                    ),
                    items: hosts
                        .map(
                          (h) => DropdownMenuItem<String>(
                            value: h.id,
                            child: Text(
                              h.name,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                            ),
                          ),
                        )
                        .toList(),
                    onChanged: (nextId) {
                      if (nextId != null) {
                        ref.read(selectedHostIdProvider.notifier).state =
                            nextId;
                      }
                    },
                  ),
                ),
              ),
          ],
        ),
        if (activeHost != null) ...[
          const SizedBox(height: 8),
          TelemetrySummaryStrip(host: activeHost),
        ],
        const SizedBox(height: 10),
        Row(
          children: [
            Expanded(
              child: ValueListenableBuilder<TextEditingValue>(
                valueListenable: commandController,
                builder: (context, cmdVal, _) {
                  return TextField(
                    controller: commandController,
                    onSubmitted: (val) => onDispatchCommand(val, activeHost),
                    style: TextStyle(
                      color: palette.terminalText,
                      fontFamily: 'monospace',
                      fontSize: 12.5,
                    ),
                    decoration: InputDecoration(
                      hintText: 'Enter PowerShell or Bash command...',
                      hintStyle: TextStyle(
                        color: palette.textSecondary,
                        fontFamily: 'monospace',
                        fontSize: 12,
                      ),
                      suffixIcon: cmdVal.text.isNotEmpty
                          ? IconButton(
                              tooltip: 'Clear command',
                              icon: const Icon(Icons.close_rounded, size: 17),
                              onPressed: commandController.clear,
                            )
                          : null,
                      filled: true,
                      fillColor: palette.terminalBackground,
                      contentPadding: const EdgeInsets.symmetric(
                        horizontal: 16,
                        vertical: 13,
                      ),
                      border: OutlineInputBorder(
                        borderRadius: BorderRadius.circular(24),
                        borderSide: BorderSide(color: palette.glassBorderIdle),
                      ),
                      enabledBorder: OutlineInputBorder(
                        borderRadius: BorderRadius.circular(24),
                        borderSide: BorderSide(color: palette.glassBorderIdle),
                      ),
                      focusedBorder: OutlineInputBorder(
                        borderRadius: BorderRadius.circular(24),
                        borderSide: BorderSide(color: primary, width: 1.5),
                      ),
                    ),
                  );
                },
              ),
            ),
            const SizedBox(width: 8),
            FluidPressScale(
              pressedScale: 0.91,
              child: ElevatedButton(
                style: ElevatedButton.styleFrom(
                  backgroundColor: primary,
                  foregroundColor: palette.onPrimary,
                  elevation: 6,
                  shadowColor: primary.withValues(alpha: 0.45),
                  shape: RoundedRectangleBorder(
                    borderRadius: BorderRadius.circular(24),
                  ),
                  padding: const EdgeInsets.symmetric(
                    horizontal: 18,
                    vertical: 14,
                  ),
                ),
                onPressed: () =>
                    onDispatchCommand(commandController.text, activeHost),
                child: const Text(
                  'Run',
                  style: TextStyle(fontWeight: FontWeight.w800, fontSize: 12.5),
                ),
              ),
            ),
          ],
        ),
        const SizedBox(height: 12),
        Wrap(
          spacing: 8,
          runSpacing: 8,
          children: _presetCommands.map((cmd) {
            return FluidPressScale(
              pressedScale: 0.92,
              child: ActionChip(
                backgroundColor: palette.terminalBackground,
                side: BorderSide(color: primary.withValues(alpha: 0.35)),
                shape: RoundedRectangleBorder(
                  borderRadius: BorderRadius.circular(20),
                ),
                label: Text(
                  cmd.split('|').first.trim(),
                  style: TextStyle(
                    color: primary,
                    fontSize: context.fluidFont(11),
                    fontWeight: FontWeight.w600,
                    fontFamily: 'monospace',
                  ),
                ),
                onPressed: () => onDispatchCommand(cmd, activeHost),
              ),
            );
          }).toList(),
        ),
        if (terminalHistory.isNotEmpty) ...[
          const SizedBox(height: 14),
          Row(
            children: [
              Expanded(
                child: _buildSectionHeader(context, 'Recent Command History'),
              ),
              TextButton(
                onPressed: () => ref
                    .read(appPreferencesProvider.notifier)
                    .clearTerminalHistory(),
                child: Text(
                  'Clear History',
                  style: TextStyle(
                    color: palette.textSecondary,
                    fontSize: 11,
                  ),
                ),
              ),
            ],
          ),
          SingleChildScrollView(
            scrollDirection: Axis.horizontal,
            child: Row(
              children: terminalHistory.map((item) {
                return Padding(
                  padding: const EdgeInsets.only(right: 6),
                  child: ActionChip(
                    backgroundColor: palette.terminalBackground,
                    side: BorderSide(color: palette.glassBorderIdle),
                    shape: RoundedRectangleBorder(
                      borderRadius: BorderRadius.circular(20),
                    ),
                    label: Text(
                      item,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        color: palette.terminalText,
                        fontFamily: 'monospace',
                        fontSize: 10.5,
                      ),
                    ),
                    onPressed: () {
                      commandController.value = TextEditingValue(
                        text: item,
                        selection: TextSelection.collapsed(offset: item.length),
                      );
                    },
                  ),
                );
              }).toList(),
            ),
          ),
        ],
        const SizedBox(height: 16),
        Row(
          children: [
            Expanded(
              child: _buildSectionHeader(
                context,
                'Terminal Output · Sandboxed Job Object',
              ),
            ),
            if (commandLogs.isNotEmpty)
              TextButton(
                onPressed: onClearLogs,
                child: Text(
                  'Clear Log',
                  style: TextStyle(
                    color: palette.textSecondary,
                    fontSize: 11,
                  ),
                ),
              ),
          ],
        ),
        const SizedBox(height: 8),
        RepaintBoundary(
          child: Container(
            width: double.infinity,
            padding: const EdgeInsets.all(16),
            decoration: BoxDecoration(
              color: palette.terminalBackground,
              borderRadius: BorderRadius.circular(24),
              border: Border.all(
                color: palette.isDaylight
                    ? Colors.white.withValues(alpha: 0.90)
                    : primary.withValues(alpha: 0.34),
                width: 1.2,
              ),
              boxShadow: palette.elevationShadows(isSelected: false),
            ),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                const FluidSpecularBar(
                  isSelected: true,
                  height: 1.2,
                  margin: EdgeInsets.only(bottom: 12),
                ),
                commandLogs.isEmpty
                    ? Text(
                        activeHost != null
                            ? 'Ready on ${activeHost.name} (${activeHost.ip}:${activeHost.wsPort}). Select a preset or type a command above to execute.'
                            : 'No active command session. Add a workstation in the Fleet tab to execute remote commands.',
                        style: TextStyle(
                          fontFamily: 'monospace',
                          color: palette.textSecondary,
                          fontSize: context.fluidFont(11),
                        ),
                      )
                    : Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: commandLogs.map((entry) {
                          return Padding(
                            padding: const EdgeInsets.only(bottom: 12),
                            child: Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                Row(
                                  children: [
                                    Expanded(
                                      child: Text(
                                        '[${entry.timestamp}] ${entry.hostName} > ${entry.command}',
                                        style: TextStyle(
                                          fontFamily: 'monospace',
                                          color: primary,
                                          fontWeight: FontWeight.bold,
                                          fontSize: context.fluidFont(10.5),
                                        ),
                                      ),
                                    ),
                                    IconButton(
                                      padding: EdgeInsets.zero,
                                      constraints: const BoxConstraints(
                                        minWidth: 28,
                                        minHeight: 28,
                                      ),
                                      tooltip: entry.isError
                                          ? 'Ask AI to fix error'
                                          : 'Ask AI about output',
                                      icon: Icon(
                                        Icons.auto_awesome_rounded,
                                        size: 14,
                                        color: entry.isError
                                            ? palette.accent
                                            : palette.secondary,
                                      ),
                                      onPressed: () {
                                        final allHosts = ref.read(fleetProvider);
                                        HostState? target = activeHost;
                                        if (target == null && allHosts.isNotEmpty) {
                                          target = allHosts.firstWhere(
                                            (h) => h.name == entry.hostName,
                                            orElse: () => allHosts.first,
                                          );
                                        }
                                        final snippet = entry.status.length > 600
                                            ? '${entry.status.substring(0, 600)}...'
                                            : entry.status;
                                        final prompt = entry.isError
                                            ? 'This command failed on @${entry.hostName}: `${entry.command}`\nOutput:\n$snippet\nExplain the cause and suggest or run a fix.'
                                            : 'Explain this command output from @${entry.hostName}: `${entry.command}`\nOutput:\n$snippet';
                                        if (target != null) {
                                          onOpenAiForHost(
                                            target,
                                            draftPrompt: prompt,
                                          );
                                        } else {
                                          ref
                                              .read(
                                                aiCompanionProvider.notifier,
                                              )
                                              .stageContextLaunch(
                                                draftPrompt: prompt,
                                              );
                                          onSwitchToAiTab();
                                        }
                                      },
                                    ),
                                    IconButton(
                                      padding: EdgeInsets.zero,
                                      constraints: const BoxConstraints(
                                        minWidth: 28,
                                        minHeight: 28,
                                      ),
                                      tooltip: 'Copy output',
                                      icon: Icon(
                                        Icons.copy_rounded,
                                        size: 14,
                                        color: palette.textSecondary,
                                      ),
                                      onPressed: () {
                                        Clipboard.setData(
                                          ClipboardData(text: entry.status),
                                        );
                                        onShowToast(
                                          'Output copied to clipboard',
                                        );
                                      },
                                    ),
                                  ],
                                ),
                                const SizedBox(height: 2),
                                SelectableText(
                                  entry.status,
                                  style: TextStyle(
                                    fontFamily: 'monospace',
                                    color: entry.isError
                                        ? palette.accent
                                        : palette.terminalText,
                                    fontSize: context.fluidFont(10.5),
                                  ),
                                ),
                              ],
                            ),
                          );
                        }).toList(),
                      ),
              ],
            ),
          ),
        ),
      ],
    );
  }
}
