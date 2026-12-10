import 'dart:async';
import 'dart:collection';
import 'dart:convert';
import 'dart:isolate';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../security/secure_secret_store.dart';
import '../services/ai_companion_controller.dart';
import '../services/ai_companion_models.dart';
import '../theme/fluid_theme.dart';

/// Full-featured Cyber Glass AI Companion Tab for Flutter Mobile/Tablet/Desktop.
/// Mirrors every Web AI Companion capability:
/// - Multi-PC targeting (Single PC / Selected Subset / All PCs / Saved Groups + @mentions)
/// - BYO API Key Cloud + Open-Source Free Tier + Self-Hosted Ollama / LM Studio / Host-PC Relay
/// - 3-Mode Autonomy (Ask / Smart Auto / Full Auto)
/// - Hybrid Host-Synced + Hive-Cached Per-PC Persistent Memory + Interactive Browser/App Choice Cards
/// - Screen Vision snapshots, Fleet Health Audit, Saved AI Routines, Smart Clipboard Relay & WoL Wake & Retry
class AiCompanionTab extends ConsumerStatefulWidget {
  final List<AiTargetHost> hosts;

  const AiCompanionTab({
    super.key,
    required this.hosts,
  });

  @override
  ConsumerState<AiCompanionTab> createState() => _AiCompanionTabState();
}

class _AiCompanionTabState extends ConsumerState<AiCompanionTab> {
  final TextEditingController _inputCtrl = TextEditingController();
  final ScrollController _scrollCtrl = ScrollController();
  bool _showTargetPicker = false;
  final Map<String, Set<String>> _planChecks = <String, Set<String>>{};
  final Map<String, bool> _rememberChoice = <String, bool>{};
  static const int _maxDecodedCacheEntries = 16;
  final LinkedHashMap<String, Uint8List?> _decodedVisionCache =
      LinkedHashMap<String, Uint8List?>();
  final Set<String> _decodingVisionKeys = <String>{};
  bool _isDisposed = false;

  void _evictCachedImage(Uint8List? bytes) {
    if (bytes == null || bytes.isEmpty) return;
    try {
      PaintingBinding.instance.imageCache.evict(MemoryImage(bytes));
    } catch (_) {}
  }

  Uint8List? _getOrScheduleVisionDecode(String rawBase64) {
    if (_decodedVisionCache.containsKey(rawBase64)) {
      final hit = _decodedVisionCache.remove(rawBase64);
      _decodedVisionCache[rawBase64] = hit;
      return hit;
    }
    if (!_decodingVisionKeys.contains(rawBase64)) {
      _decodingVisionKeys.add(rawBase64);
      unawaited(_decodeVisionAsync(rawBase64));
    }
    return null;
  }

  Future<void> _decodeVisionAsync(String rawBase64) async {
    Uint8List? decoded;
    try {
      if (rawBase64.length > 16384) {
        decoded = await Isolate.run(() => base64Decode(rawBase64));
      } else {
        await Future<void>.delayed(Duration.zero);
        decoded = base64Decode(rawBase64);
      }
    } catch (_) {
      decoded = null;
    }
    _decodingVisionKeys.remove(rawBase64);
    if (_isDisposed || !mounted) return;
    if (_decodedVisionCache.length >= _maxDecodedCacheEntries) {
      final oldestKey = _decodedVisionCache.keys.first;
      final oldestBytes = _decodedVisionCache.remove(oldestKey);
      _evictCachedImage(oldestBytes);
    }
    _decodedVisionCache[rawBase64] = decoded;
    setState(() {});
  }

  @override
  void dispose() {
    _isDisposed = true;
    for (final bytes in _decodedVisionCache.values) {
      _evictCachedImage(bytes);
    }
    _decodedVisionCache.clear();
    _decodingVisionKeys.clear();
    _inputCtrl.dispose();
    _scrollCtrl.dispose();
    super.dispose();
  }

  void _scrollToBottom() {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (_scrollCtrl.hasClients) {
        _scrollCtrl.animateTo(
          _scrollCtrl.position.maxScrollExtent,
          duration: const Duration(milliseconds: 220),
          curve: Curves.easeOutCubic,
        );
      }
    });
  }

  Future<void> _handleSend([String? overrideText]) async {
    final text = (overrideText ?? _inputCtrl.text).trim();
    if (text.isEmpty) return;
    if (overrideText == null) _inputCtrl.clear();
    unawaited(HapticFeedback.lightImpact().catchError((_) {}));
    _scrollToBottom();
    await ref
        .read(aiCompanionProvider.notifier)
        .sendMessage(text, allHosts: widget.hosts);
    if (!mounted) return;
    _scrollToBottom();
  }

  @override
  Widget build(BuildContext context) {
    final palette = context.palette;
    final state = ref.watch(aiCompanionProvider);
    final ctrl = ref.read(aiCompanionProvider.notifier);

    // Hydrate staged draft prompt from contextual "Ask AI" jumps
    if (state.pendingDraftPrompt != null &&
        state.pendingDraftPrompt!.isNotEmpty &&
        _inputCtrl.text.isEmpty) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (!mounted) return;
        final draft = ref.read(aiCompanionProvider).pendingDraftPrompt;
        if (draft != null && draft.isNotEmpty) {
          _inputCtrl.text = draft;
          _inputCtrl.selection =
              TextSelection.collapsed(offset: _inputCtrl.text.length);
          ctrl.stageContextLaunch(draftPrompt: '');
        }
      });
    }

    final activeTargets = ctrl.resolveActiveTargets(widget.hosts);
    final int memCount = activeTargets.fold<int>(
      ctrl.getMemoryFor('__global__').facts.length,
      (sum, h) {
        final m = ctrl.getMemoryFor(h.id);
        return sum + m.defaults.length + m.facts.length;
      },
    );

    final String autonomyLabel = switch (state.autonomy) {
      AutonomyMode.askAlways => 'Ask',
      AutonomyMode.smartAuto => 'Smart Auto',
      AutonomyMode.fullAuto => 'Full Auto',
    };

    return Column(
      children: [
        // 1. HEADER: Active Model + Autonomy + Memory / Routines / Providers
        Padding(
          padding: const EdgeInsets.fromLTRB(12, 6, 12, 6),
          child: Container(
            padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
            decoration: BoxDecoration(
              color: palette.surfaceElevated.withValues(alpha: 0.86),
              borderRadius: BorderRadius.circular(24),
              border: Border.all(color: palette.glassBorderIdle, width: 1.1),
            ),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Row(
                  children: [
                    Container(
                      width: 36,
                      height: 36,
                      decoration: BoxDecoration(
                        gradient: palette.heroGradient,
                        borderRadius: BorderRadius.circular(12),
                      ),
                      child: const Icon(Icons.auto_awesome_rounded,
                          color: Colors.white, size: 19),
                    ),
                    const SizedBox(width: 10),
                    Expanded(
                      child: InkWell(
                        onTap: () => _openProvidersSheet(context),
                        borderRadius: BorderRadius.circular(12),
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Text(
                              'AI Companion',
                              style: TextStyle(
                                fontWeight: FontWeight.w800,
                                fontSize: 13.5,
                                color: palette.textPrimary,
                              ),
                            ),
                            Row(
                              children: [
                                Flexible(
                                  child: Text(
                                    state.activeModel.name,
                                    maxLines: 1,
                                    overflow: TextOverflow.ellipsis,
                                    style: TextStyle(
                                      fontSize: 11,
                                      fontWeight: FontWeight.w600,
                                      color: palette.primary,
                                    ),
                                  ),
                                ),
                                Icon(Icons.expand_more_rounded,
                                    size: 14, color: palette.primary),
                              ],
                            ),
                          ],
                        ),
                      ),
                    ),
                    _HeaderPill(
                      icon: Icons.shield_outlined,
                      label: autonomyLabel,
                      accent: state.autonomy == AutonomyMode.fullAuto
                          ? palette.success
                          : palette.primary,
                      onTap: () {
                        HapticFeedback.selectionClick();
                        ctrl.cycleAutonomy();
                      },
                    ),
                    const SizedBox(width: 6),
                    _HeaderIconBtn(
                      icon: Icons.memory_rounded,
                      tooltip: 'Per-PC Memory ($memCount)',
                      badge: memCount > 0 ? '$memCount' : null,
                      onTap: () => _openMemorySheet(context, activeTargets),
                    ),
                    const SizedBox(width: 4),
                    _HeaderIconBtn(
                      icon: Icons.bolt_rounded,
                      tooltip: 'AI Routines',
                      onTap: () => _openRoutinesSheet(context),
                    ),
                    const SizedBox(width: 4),
                    _HeaderIconBtn(
                      icon: Icons.tune_rounded,
                      tooltip: 'Models & API Keys',
                      onTap: () => _openProvidersSheet(context),
                    ),
                  ],
                ),
                const SizedBox(height: 8),

                // 2. MULTI-PC TARGET SCOPE BAR
                SingleChildScrollView(
                  scrollDirection: Axis.horizontal,
                  child: Row(
                    children: [
                      _ScopeChip(
                        label: 'Single PC',
                        icon: Icons.computer_rounded,
                        selected: state.scope == TargetScopeMode.single,
                        onTap: () {
                          ctrl.setScope(TargetScopeMode.single);
                          setState(() => _showTargetPicker = true);
                        },
                      ),
                      const SizedBox(width: 6),
                      _ScopeChip(
                        label: 'Selected (${state.selectedHostIds.length})',
                        icon: Icons.checklist_rounded,
                        selected: state.scope == TargetScopeMode.selected,
                        onTap: () {
                          ctrl.setScope(TargetScopeMode.selected);
                          setState(() => _showTargetPicker = true);
                        },
                      ),
                      const SizedBox(width: 6),
                      _ScopeChip(
                        label: 'All PCs (${widget.hosts.length})',
                        icon: Icons.public_rounded,
                        selected: state.scope == TargetScopeMode.all,
                        onTap: () {
                          ctrl.setScope(TargetScopeMode.all);
                          setState(() => _showTargetPicker = false);
                        },
                      ),
                      const SizedBox(width: 6),
                      _ScopeChip(
                        label: 'Groups',
                        icon: Icons.workspaces_outline,
                        selected: state.scope == TargetScopeMode.group,
                        onTap: () {
                          ctrl.setScope(TargetScopeMode.group);
                          setState(() => _showTargetPicker = true);
                        },
                      ),
                      const SizedBox(width: 8),
                      _HeaderPill(
                        icon: Icons.visibility_rounded,
                        label: 'Vision',
                        accent: state.attachVisionNext
                            ? palette.secondary
                            : palette.textSecondary,
                        filled: state.attachVisionNext,
                        onTap: () => ctrl.toggleAttachVision(),
                      ),
                      const SizedBox(width: 6),
                      _HeaderPill(
                        icon: Icons.health_and_safety_outlined,
                        label: 'Health',
                        accent: palette.success,
                        onTap: state.isBusy
                            ? null
                            : () => _handleSend(
                                'Run a Fleet Health & Anomaly Audit on the targeted PC(s) and recommend fixes.'),
                      ),
                      const SizedBox(width: 6),
                      _HeaderPill(
                        icon: Icons.content_paste_go_rounded,
                        label: 'Clipboard',
                        accent: palette.sky,
                        onTap: () => _openClipboardSheet(context, activeTargets),
                      ),
                    ],
                  ),
                ),

                if (_showTargetPicker && state.scope != TargetScopeMode.all) ...[
                  const SizedBox(height: 8),
                  if (state.scope == TargetScopeMode.group) ...[
                    Wrap(
                      spacing: 6,
                      runSpacing: 6,
                      children: [
                        for (final g in state.groups)
                          InputChip(
                            label: Text('${g.name} (${g.hostIds.length})',
                                style: const TextStyle(fontSize: 11)),
                            selected: state.activeGroupId == g.id,
                            onSelected: (_) => ctrl.setActiveGroup(g.id),
                            onDeleted: () => ctrl.deleteGroup(g.id),
                          ),
                        ActionChip(
                          avatar: const Icon(Icons.add_rounded, size: 15),
                          label: const Text('Save Group',
                              style: TextStyle(fontSize: 11)),
                          onPressed: () => _promptCreateGroup(context),
                        ),
                      ],
                    ),
                    const SizedBox(height: 6),
                  ],
                  Wrap(
                    spacing: 6,
                    runSpacing: 6,
                    children: [
                      for (final h in widget.hosts)
                        FilterChip(
                          label: Text(
                            '${h.name}${ctrl.getMemoryFor(h.id).defaults['browser'] != null ? ' · ${ctrl.getMemoryFor(h.id).defaults['browser']!.name}' : ''}',
                            style: const TextStyle(fontSize: 11),
                          ),
                          avatar: CircleAvatar(
                            radius: 4,
                            backgroundColor:
                                h.isOnline ? palette.success : palette.warning,
                          ),
                          selected: state.selectedHostIds.contains(h.id),
                          onSelected: (_) => ctrl.toggleHostSelection(h.id),
                        ),
                    ],
                  ),
                ],
              ],
            ),
          ),
        ),

        if (state.statusBanner != null)
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 2),
            child: Container(
              width: double.infinity,
              padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
              decoration: BoxDecoration(
                color: palette.primary.withValues(alpha: 0.14),
                borderRadius: BorderRadius.circular(14),
                border: Border.all(color: palette.primary.withValues(alpha: 0.35)),
              ),
              child: Text(
                state.statusBanner!,
                style: TextStyle(fontSize: 11, color: palette.textPrimary),
              ),
            ),
          ),

        if (state.activeModel.provider.requiresApiKey &&
            !appSecretStore.hasAiApiKey(state.activeModel.provider.wireKey) &&
            state.discoveredModels.isEmpty)
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 4),
            child: Container(
              width: double.infinity,
              padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
              decoration: BoxDecoration(
                color: palette.warning.withValues(alpha: 0.12),
                borderRadius: BorderRadius.circular(14),
                border: Border.all(color: palette.warning.withValues(alpha: 0.4)),
              ),
              child: Row(
                children: [
                  Icon(Icons.key_rounded, size: 16, color: palette.warning),
                  const SizedBox(width: 8),
                  Expanded(
                    child: Text(
                      'Add an API key or tap Scan Local for Ollama/LM Studio to activate AI.',
                      style: TextStyle(
                        fontSize: 11.5,
                        color: palette.textPrimary,
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                  ),
                  const SizedBox(width: 8),
                  FilledButton.tonal(
                    style: FilledButton.styleFrom(
                      visualDensity: VisualDensity.compact,
                      padding: const EdgeInsets.symmetric(horizontal: 10),
                    ),
                    onPressed: () => _openProvidersSheet(context),
                    child: const Text('Configure AI',
                        style: TextStyle(fontSize: 11)),
                  ),
                ],
              ),
            ),
          ),

        // 3. CONVERSATION THREAD
        Expanded(
          child: ListView.builder(
            controller: _scrollCtrl,
            padding: const EdgeInsets.fromLTRB(12, 4, 12, 12),
            itemCount: state.messages.length + (state.isBusy ? 1 : 0),
            itemBuilder: (context, index) {
              if (index >= state.messages.length) {
                return Align(
                  alignment: Alignment.centerLeft,
                  child: Container(
                    margin: const EdgeInsets.symmetric(vertical: 6),
                    padding: const EdgeInsets.symmetric(
                        horizontal: 14, vertical: 10),
                    decoration: BoxDecoration(
                      color: palette.surfaceElevated.withValues(alpha: 0.85),
                      borderRadius: BorderRadius.circular(20),
                      border: Border.all(
                          color: palette.primary.withValues(alpha: 0.4)),
                    ),
                    child: Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        SizedBox(
                          width: 14,
                          height: 14,
                          child: CircularProgressIndicator(
                              strokeWidth: 2, color: palette.primary),
                        ),
                        const SizedBox(width: 10),
                        Text(
                          'AI Companion reasoning & orchestrating...',
                          style: TextStyle(
                              fontSize: 12, color: palette.textPrimary),
                        ),
                      ],
                    ),
                  ),
                );
              }

              final msg = state.messages[index];
              return _buildMessageBubble(context, msg, palette);
            },
          ),
        ),

        // 4. COMPOSER BAR
        Padding(
          padding: const EdgeInsets.fromLTRB(12, 4, 12, 8),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              if (state.messages.length <= 1 && !state.isBusy)
                SingleChildScrollView(
                  scrollDirection: Axis.horizontal,
                  padding: const EdgeInsets.only(bottom: 6),
                  child: Row(
                    children: [
                      for (final chip in const [
                        (
                          label: 'Open my browser',
                          prompt:
                              'Open my preferred browser on the targeted PC(s).'
                        ),
                        (
                          label: 'Fleet Health Audit',
                          prompt:
                              'Run a quick CPU, RAM, and disk health check across my connected PCs.'
                        ),
                        (
                          label: 'Look at my screen',
                          prompt:
                              'Inspect my live screen and suggest helpful next actions.'
                        ),
                        (
                          label: 'Mute all PCs',
                          prompt: 'Mute system audio on all connected PCs.'
                        ),
                      ])
                        Padding(
                          padding: const EdgeInsets.only(right: 6),
                          child: ActionChip(
                            visualDensity: VisualDensity.compact,
                            label: Text(
                              chip.label,
                              style: TextStyle(
                                fontSize: 11,
                                color: palette.textPrimary,
                                fontWeight: FontWeight.w600,
                              ),
                            ),
                            onPressed: () {
                              if (activeTargets.isNotEmpty) {
                                _handleSend(chip.prompt);
                              } else {
                                _inputCtrl.text = chip.prompt;
                              }
                            },
                          ),
                        ),
                    ],
                  ),
                ),
              if (state.attachVisionNext || state.stagedImages.isNotEmpty)
                Padding(
                  padding: const EdgeInsets.only(left: 10, bottom: 4),
                  child: Row(
                    children: [
                      Icon(Icons.visibility_rounded,
                          size: 13, color: palette.secondary),
                      const SizedBox(width: 6),
                      Expanded(
                        child: Text(
                          state.stagedImages.isNotEmpty
                              ? '${state.stagedImages.length} screen snapshot attached'
                              : 'Will capture live screen from ${activeTargets.length} PC(s)',
                          style: TextStyle(
                              fontSize: 11, color: palette.secondary),
                        ),
                      ),
                      GestureDetector(
                        onTap: ctrl.clearStagedInputs,
                        child: Icon(Icons.close_rounded,
                            size: 15, color: palette.textSecondary),
                      ),
                    ],
                  ),
                ),
              Container(
                padding: const EdgeInsets.fromLTRB(14, 6, 8, 6),
                decoration: BoxDecoration(
                  color: palette.surfaceElevated.withValues(alpha: 0.92),
                  borderRadius: BorderRadius.circular(28),
                  border: Border.all(
                    color: palette.primary.withValues(alpha: 0.45),
                    width: 1.2,
                  ),
                ),
                child: Row(
                  children: [
                    Expanded(
                      child: TextField(
                        controller: _inputCtrl,
                        minLines: 1,
                        maxLines: 4,
                        textInputAction: TextInputAction.send,
                        onSubmitted: (_) => _handleSend(),
                        style: TextStyle(
                            fontSize: 13, color: palette.textPrimary),
                        decoration: InputDecoration(
                          isDense: true,
                          border: InputBorder.none,
                          hintText:
                              'e.g. "Open the browser", "@All Mute audio"...',
                          hintStyle: TextStyle(
                              fontSize: 12.5, color: palette.textSecondary),
                        ),
                      ),
                    ),
                    IconButton(
                      icon: Icon(Icons.delete_outline_rounded,
                          size: 19, color: palette.textSecondary),
                      tooltip: 'Clear chat',
                      onPressed: state.messages.length > 1
                          ? ctrl.clearConversation
                          : null,
                    ),
                    FilledButton(
                      style: FilledButton.styleFrom(
                        shape: const CircleBorder(),
                        padding: const EdgeInsets.all(10),
                        backgroundColor: palette.primary,
                      ),
                      onPressed: state.isBusy ? null : () => _handleSend(),
                      child: const Icon(Icons.arrow_upward_rounded,
                          size: 18, color: Colors.white),
                    ),
                  ],
                ),
              ),
            ],
          ),
        ),
      ],
    );
  }

  Widget _buildMessageBubble(
    BuildContext context,
    AiChatMessage msg,
    CyberPalette palette,
  ) {
    final ctrl = ref.read(aiCompanionProvider.notifier);

    return Align(
      alignment: msg.isUser ? Alignment.centerRight : Alignment.centerLeft,
      child: Container(
        constraints: BoxConstraints(
          maxWidth: MediaQuery.sizeOf(context).width * (msg.isUser ? 0.84 : 0.94),
        ),
        margin: const EdgeInsets.symmetric(vertical: 5),
        padding: const EdgeInsets.all(13),
        decoration: BoxDecoration(
          gradient: msg.isUser ? palette.heroGradient : null,
          color: msg.isUser
              ? null
              : palette.surfaceElevated.withValues(alpha: 0.88),
          borderRadius: BorderRadius.circular(22),
          border: Border.all(
            color: msg.isUser
                ? Colors.white.withValues(alpha: 0.35)
                : palette.glassBorderIdle,
          ),
        ),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            if (!msg.isUser) ...[
              Row(
                mainAxisAlignment: MainAxisAlignment.spaceBetween,
                children: [
                  Flexible(
                    child: Text(
                      '${msg.modelUsed ?? 'AI'}${msg.stepsExecuted != null && msg.stepsExecuted! > 1 ? ' · ${msg.stepsExecuted} steps' : ''}',
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        fontSize: 10.5,
                        fontWeight: FontWeight.w700,
                        color: palette.primary,
                      ),
                    ),
                  ),
                  if (msg.durationMs != null)
                    Text(
                      '${msg.durationMs}ms',
                      style: TextStyle(
                          fontSize: 10, color: palette.textSecondary),
                    ),
                ],
              ),
              const SizedBox(height: 6),
            ],

            if (msg.images.isNotEmpty) ...[
              SizedBox(
                height: 92,
                child: ListView.separated(
                  scrollDirection: Axis.horizontal,
                  itemCount: msg.images.length,
                  separatorBuilder: (_, _) => const SizedBox(width: 8),
                  itemBuilder: (_, i) {
                    final img = msg.images[i];
                    final Uint8List? imgBytes =
                        _getOrScheduleVisionDecode(img.base64);
                    return ClipRRect(
                      borderRadius: BorderRadius.circular(12),
                      child: Stack(
                        children: [
                          if (imgBytes != null && imgBytes.isNotEmpty)
                            Image.memory(
                              imgBytes,
                              width: 150,
                              height: 92,
                              cacheWidth: 320,
                              fit: BoxFit.cover,
                              gaplessPlayback: true,
                              errorBuilder: (_, _, _) => const SizedBox(
                                width: 100,
                                height: 92,
                                child: Center(
                                  child: Icon(Icons.broken_image_outlined, size: 22),
                                ),
                              ),
                            )
                          else if (_decodingVisionKeys.contains(img.base64))
                            const SizedBox(
                              width: 150,
                              height: 92,
                              child: Center(
                                child: SizedBox(
                                  width: 18,
                                  height: 18,
                                  child: CircularProgressIndicator(strokeWidth: 2),
                                ),
                              ),
                            )
                          else
                            const SizedBox(
                              width: 100,
                              height: 92,
                              child: Center(
                                child: Icon(Icons.broken_image_outlined, size: 22),
                              ),
                            ),
                          Positioned(
                            left: 6,
                            bottom: 4,
                            child: Container(
                              padding: const EdgeInsets.symmetric(
                                  horizontal: 6, vertical: 2),
                              decoration: BoxDecoration(
                                color: Colors.black54,
                                borderRadius: BorderRadius.circular(8),
                              ),
                              child: Text(img.hostName,
                                  style: const TextStyle(
                                      color: Colors.white, fontSize: 9.5)),
                            ),
                          ),
                        ],
                      ),
                    );
                  },
                ),
              ),
              const SizedBox(height: 8),
            ],

            SelectableText(
              msg.content,
              style: TextStyle(
                fontSize: 13,
                height: 1.4,
                color: msg.isUser ? Colors.white : palette.textPrimary,
              ),
            ),

            // Memory saved chips with Undo
            if (msg.memoryEvents.isNotEmpty) ...[
              const SizedBox(height: 8),
              Wrap(
                spacing: 6,
                runSpacing: 6,
                children: [
                  for (final ev in msg.memoryEvents)
                    Container(
                      padding: const EdgeInsets.symmetric(
                          horizontal: 10, vertical: 5),
                      decoration: BoxDecoration(
                        color: palette.secondary.withValues(alpha: 0.14),
                        borderRadius: BorderRadius.circular(14),
                        border: Border.all(
                            color: palette.secondary.withValues(alpha: 0.35)),
                      ),
                      child: Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          Icon(Icons.memory_rounded,
                              size: 13, color: palette.secondary),
                          const SizedBox(width: 5),
                          Flexible(
                            child: Text(
                              ev.summary,
                              style: TextStyle(
                                fontSize: 11,
                                decoration: ev.undone
                                    ? TextDecoration.lineThrough
                                    : null,
                                color: palette.textPrimary,
                              ),
                            ),
                          ),
                          if (!ev.undone && ev.undoPatch.isNotEmpty) ...[
                            const SizedBox(width: 6),
                            GestureDetector(
                              onTap: () => ctrl.undoMemoryEvent(
                                  msg.id, ev, widget.hosts),
                              child: Text(
                                'Undo',
                                style: TextStyle(
                                  fontSize: 11,
                                  fontWeight: FontWeight.w800,
                                  color: palette.primary,
                                ),
                              ),
                            ),
                          ],
                        ],
                      ),
                    ),
                ],
              ),
            ],

            // Interactive Disambiguation Choice Cards (Browser/App Default Picker!)
            if (msg.disambiguations.isNotEmpty) ...[
              const SizedBox(height: 10),
              for (final card in msg.disambiguations) ...[
                Container(
                  margin: const EdgeInsets.only(bottom: 8),
                  padding: const EdgeInsets.all(11),
                  decoration: BoxDecoration(
                    color: palette.primary.withValues(alpha: 0.10),
                    borderRadius: BorderRadius.circular(16),
                    border:
                        Border.all(color: palette.primary.withValues(alpha: 0.4)),
                  ),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Row(
                        children: [
                          Icon(Icons.language_rounded,
                              size: 16, color: palette.primary),
                          const SizedBox(width: 6),
                          Expanded(
                            child: Text(
                              'Choose ${card.category} for ${card.hostName}',
                              style: TextStyle(
                                fontWeight: FontWeight.w800,
                                fontSize: 12,
                                color: palette.textPrimary,
                              ),
                            ),
                          ),
                          if (card.resolved)
                            Text(
                              '✓ ${card.chosenAppName}',
                              style: TextStyle(
                                fontSize: 11,
                                fontWeight: FontWeight.w700,
                                color: palette.success,
                              ),
                            ),
                        ],
                      ),
                      if (!card.resolved) ...[
                        Row(
                          children: [
                            Checkbox(
                              visualDensity: VisualDensity.compact,
                              value: _rememberChoice[card.id] ?? true,
                              onChanged: (v) => setState(
                                  () => _rememberChoice[card.id] = v ?? true),
                            ),
                            Expanded(
                              child: Text(
                                'Remember as default for ${card.hostName}',
                                style: TextStyle(
                                    fontSize: 11, color: palette.textSecondary),
                              ),
                            ),
                          ],
                        ),
                        Wrap(
                          spacing: 6,
                          runSpacing: 6,
                          children: [
                            for (final app in card.choices)
                              FilledButton.icon(
                                style: FilledButton.styleFrom(
                                  padding: const EdgeInsets.symmetric(
                                      horizontal: 12, vertical: 6),
                                  textStyle: const TextStyle(
                                      fontSize: 11.5,
                                      fontWeight: FontWeight.w700),
                                ),
                                icon: const Icon(Icons.play_arrow_rounded,
                                    size: 15),
                                label: Text(app.name),
                                onPressed: () => ctrl.resolveChoiceCard(
                                  messageId: msg.id,
                                  card: card,
                                  chosen: app,
                                  remember: _rememberChoice[card.id] ?? true,
                                  allHosts: widget.hosts,
                                ),
                              ),
                          ],
                        ),
                      ],
                    ],
                  ),
                ),
              ],
            ],

            // Multi-PC Execution Plan & Per-PC Results
            if (msg.planSteps.isNotEmpty) ...[
              const SizedBox(height: 10),
              for (final step in msg.planSteps)
                _buildPlanStepCard(context, msg.id, step, palette),
            ],

            // Offline / Sleeping PCs Banner with 1-Tap Wake & Retry (WoL)
            if (msg.offlineWakeables.isNotEmpty) ...[
              const SizedBox(height: 8),
              Container(
                padding: const EdgeInsets.all(10),
                decoration: BoxDecoration(
                  color: palette.warning.withValues(alpha: 0.14),
                  borderRadius: BorderRadius.circular(14),
                  border: Border.all(
                      color: palette.warning.withValues(alpha: 0.4)),
                ),
                child: Row(
                  children: [
                    Icon(Icons.power_settings_new_rounded,
                        size: 16, color: palette.warning),
                    const SizedBox(width: 8),
                    Expanded(
                      child: Text(
                        'Sleeping: ${msg.offlineWakeables.map((e) => e.hostName).join(', ')}',
                        style: TextStyle(
                            fontSize: 11.5, color: palette.textPrimary),
                      ),
                    ),
                    TextButton(
                      onPressed: () =>
                          ctrl.wakeOfflineTargets(msg.offlineWakeables),
                      child: const Text('Wake (WoL)',
                          style: TextStyle(
                              fontSize: 11.5, fontWeight: FontWeight.w800)),
                    ),
                  ],
                ),
              ),
            ],
          ],
        ),
      ),
    );
  }

  Widget _buildPlanStepCard(
    BuildContext context,
    String msgId,
    AiActionPlanStep step,
    CyberPalette palette,
  ) {
    final ctrl = ref.read(aiCompanionProvider.notifier);
    final bool isPending = step.status == 'pending';
    final Set<String> checked =
        _planChecks.putIfAbsent(step.id, () => step.targetHostIds.toSet());

    return Container(
      margin: const EdgeInsets.only(bottom: 8),
      padding: const EdgeInsets.all(10),
      decoration: BoxDecoration(
        color: palette.surface.withValues(alpha: 0.65),
        borderRadius: BorderRadius.circular(14),
        border: Border.all(
          color: step.scopeExpansion
              ? palette.warning
              : (step.status == 'executed'
                  ? palette.success.withValues(alpha: 0.5)
                  : palette.glassBorderIdle),
        ),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      step.label,
                      style: TextStyle(
                        fontWeight: FontWeight.w700,
                        fontSize: 12,
                        color: palette.textPrimary,
                      ),
                    ),
                    Text(
                      '${step.tool.toUpperCase()} · ${step.targetNames.join(', ')}${step.scopeExpansion ? ' · ⚠ Expands Scope' : ''}',
                      style:
                          TextStyle(fontSize: 10, color: palette.textSecondary),
                    ),
                  ],
                ),
              ),
              if (isPending) ...[
                TextButton(
                  onPressed: () => ctrl.cancelPlanStep(msgId, step.id),
                  child: const Text('Cancel', style: TextStyle(fontSize: 11)),
                ),
                FilledButton(
                  style: FilledButton.styleFrom(
                    padding:
                        const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
                    textStyle: const TextStyle(
                        fontSize: 11, fontWeight: FontWeight.w700),
                  ),
                  onPressed: checked.isEmpty
                      ? null
                      : () => ctrl.executeApprovedPlanStep(
                            messageId: msgId,
                            step: step,
                            selectedHostIds: checked.toList(),
                            allHosts: widget.hosts,
                          ),
                  child: Text('Run (${checked.length})'),
                ),
              ] else
                Text(
                  step.status.toUpperCase(),
                  style: TextStyle(
                    fontSize: 10,
                    fontWeight: FontWeight.w800,
                    color: step.status == 'executed'
                        ? palette.success
                        : palette.warning,
                  ),
                ),
            ],
          ),
          if (isPending && step.targetHostIds.isNotEmpty) ...[
            const SizedBox(height: 6),
            Wrap(
              spacing: 6,
              children: [
                for (int i = 0; i < step.targetHostIds.length; i++)
                  FilterChip(
                    label: Text(
                      i < step.targetNames.length
                          ? step.targetNames[i]
                          : step.targetHostIds[i],
                      style: const TextStyle(fontSize: 10.5),
                    ),
                    selected: checked.contains(step.targetHostIds[i]),
                    onSelected: (v) {
                      setState(() {
                        if (v) {
                          checked.add(step.targetHostIds[i]);
                        } else {
                          checked.remove(step.targetHostIds[i]);
                        }
                      });
                    },
                  ),
              ],
            ),
          ],
          if (step.results.isNotEmpty) ...[
            const SizedBox(height: 6),
            for (final r in step.results)
              Padding(
                padding: const EdgeInsets.only(top: 4),
                child: Row(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Icon(
                      r.status == 'success'
                          ? Icons.check_circle_rounded
                          : Icons.warning_amber_rounded,
                      size: 14,
                      color: r.status == 'success'
                          ? palette.success
                          : palette.warning,
                    ),
                    const SizedBox(width: 6),
                    Expanded(
                      child: Text(
                        '${r.hostName}: ${r.summary}',
                        style: TextStyle(
                            fontSize: 11, color: palette.textSecondary),
                      ),
                    ),
                  ],
                ),
              ),
          ],
        ],
      ),
    );
  }

  // -------------------------------------------------------------------
  // MODAL SHEETS: PROVIDERS & API KEYS · PER-PC MEMORY · ROUTINES · CLIPBOARD
  // -------------------------------------------------------------------
  void _openProvidersSheet(BuildContext context) {
    showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      useSafeArea: true,
      builder: (ctx) => _ProvidersAndKeysSheet(hosts: widget.hosts),
    );
  }

  void _openMemorySheet(BuildContext context, List<AiTargetHost> activeTargets) {
    showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      useSafeArea: true,
      builder: (ctx) => _PerPcMemorySheet(
        hosts: widget.hosts,
        initialHostId: activeTargets.isNotEmpty
            ? activeTargets.first.id
            : (widget.hosts.isNotEmpty ? widget.hosts.first.id : '__global__'),
      ),
    );
  }

  void _openRoutinesSheet(BuildContext context) {
    showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      useSafeArea: true,
      builder: (ctx) => _RoutinesSheet(
        onRun: (rt) {
          ref.read(aiCompanionProvider.notifier).setScope(rt.defaultScope);
          Navigator.of(ctx).pop();
          _handleSend(rt.prompt);
        },
      ),
    );
  }

  void _openClipboardSheet(
      BuildContext context, List<AiTargetHost> activeTargets) {
    final textCtrl = TextEditingController();
    final List<AiTargetHost> hosts = widget.hosts;
    String? sourceId = hosts.isNotEmpty ? hosts.first.id : null;
    unawaited(
      showModalBottomSheet<void>(
        context: context,
        isScrollControlled: true,
        builder: (ctx) => Padding(
          padding: EdgeInsets.fromLTRB(
              18, 18, 18, MediaQuery.viewInsetsOf(ctx).bottom + 20),
          child: StatefulBuilder(
            builder: (ctx, setModalState) {
              final String? effectiveSourceId =
                  hosts.any((h) => h.id == sourceId)
                      ? sourceId
                      : (hosts.isNotEmpty ? hosts.first.id : null);
              return Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  const Text('Cross-PC Smart Clipboard',
                      style:
                          TextStyle(fontSize: 16, fontWeight: FontWeight.w800)),
                  const SizedBox(height: 10),
                  if (hosts.isNotEmpty)
                    Row(
                      children: [
                        Expanded(
                          child: DropdownButton<String>(
                            isExpanded: true,
                            value: effectiveSourceId,
                            items: hosts
                                .map((h) => DropdownMenuItem(
                                    value: h.id, child: Text('From: ${h.name}')))
                                .toList(),
                            onChanged: (v) =>
                                setModalState(() => sourceId = v),
                          ),
                        ),
                        const SizedBox(width: 8),
                        FilledButton(
                          onPressed: () {
                            final src = hosts.firstWhere(
                                (h) => h.id == effectiveSourceId,
                                orElse: () => hosts.first);
                            Navigator.of(ctx).pop();
                            ref
                                .read(aiCompanionProvider.notifier)
                                .relayClipboard(
                                  sourceHost: src,
                                  targets: activeTargets
                                      .where((h) => h.isOnline)
                                      .toList(),
                                );
                          },
                          child: const Text('Relay → Targets'),
                        ),
                      ],
                    ),
                  const SizedBox(height: 10),
                  TextField(
                    controller: textCtrl,
                    decoration: const InputDecoration(
                      labelText: 'Or push custom text to targeted PCs',
                      border: OutlineInputBorder(),
                    ),
                  ),
                  const SizedBox(height: 10),
                  SizedBox(
                    width: double.infinity,
                    child: FilledButton(
                      onPressed: () {
                        final txt = textCtrl.text.trim();
                        if (txt.isEmpty) return;
                        Navigator.of(ctx).pop();
                        ref.read(aiCompanionProvider.notifier).relayClipboard(
                              customText: txt,
                              targets: activeTargets
                                  .where((h) => h.isOnline)
                                  .toList(),
                            );
                      },
                      child:
                          Text('Push to ${activeTargets.length} Target PC(s)'),
                    ),
                  ),
                ],
              );
            },
          ),
        ),
      ).whenComplete(textCtrl.dispose),
    );
  }

  void _promptCreateGroup(BuildContext context) {
    final nameCtrl = TextEditingController();
    final selectedIds = ref.read(aiCompanionProvider).selectedHostIds;
    unawaited(
      showDialog<void>(
        context: context,
        builder: (ctx) => AlertDialog(
          title: const Text('Create PC Group'),
          content: TextField(
            controller: nameCtrl,
            decoration: const InputDecoration(
                labelText: 'Group Name (e.g. Gaming, Office)'),
          ),
          actions: [
            TextButton(
                onPressed: () => Navigator.of(ctx).pop(),
                child: const Text('Cancel')),
            FilledButton(
              onPressed: () {
                if (nameCtrl.text.trim().isNotEmpty && selectedIds.isNotEmpty) {
                  ref
                      .read(aiCompanionProvider.notifier)
                      .saveGroup(nameCtrl.text.trim(), selectedIds);
                  Navigator.of(ctx).pop();
                }
              },
              child: const Text('Save'),
            ),
          ],
        ),
      ).whenComplete(nameCtrl.dispose),
    );
  }
}

// =====================================================================
// HELPER CHIPS & MODAL SHEETS
// =====================================================================
class _HeaderPill extends StatelessWidget {
  final IconData icon;
  final String label;
  final Color accent;
  final bool filled;
  final VoidCallback? onTap;

  const _HeaderPill({
    required this.icon,
    required this.label,
    required this.accent,
    this.filled = false,
    this.onTap,
  });

  @override
  Widget build(BuildContext context) {
    return InkWell(
      onTap: onTap,
      borderRadius: BorderRadius.circular(18),
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 5),
        decoration: BoxDecoration(
          color: accent.withValues(alpha: filled ? 0.24 : 0.12),
          borderRadius: BorderRadius.circular(18),
          border: Border.all(color: accent.withValues(alpha: 0.4)),
        ),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(icon, size: 13, color: accent),
            const SizedBox(width: 4),
            Text(
              label,
              style: TextStyle(
                fontSize: 11,
                fontWeight: FontWeight.w700,
                color: accent,
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class _HeaderIconBtn extends StatelessWidget {
  final IconData icon;
  final String tooltip;
  final String? badge;
  final VoidCallback onTap;

  const _HeaderIconBtn({
    required this.icon,
    required this.tooltip,
    this.badge,
    required this.onTap,
  });

  @override
  Widget build(BuildContext context) {
    final palette = context.palette;
    return Tooltip(
      message: tooltip,
      child: InkWell(
        onTap: onTap,
        borderRadius: BorderRadius.circular(18),
        child: Container(
          padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 6),
          decoration: BoxDecoration(
            color: palette.surface.withValues(alpha: 0.6),
            borderRadius: BorderRadius.circular(18),
            border: Border.all(color: palette.glassBorderIdle),
          ),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              Icon(icon, size: 15, color: palette.primary),
              if (badge != null) ...[
                const SizedBox(width: 3),
                Text(badge!,
                    style: TextStyle(
                        fontSize: 10,
                        fontWeight: FontWeight.w800,
                        color: palette.primary)),
              ],
            ],
          ),
        ),
      ),
    );
  }
}

class _ScopeChip extends StatelessWidget {
  final String label;
  final IconData icon;
  final bool selected;
  final VoidCallback onTap;

  const _ScopeChip({
    required this.label,
    required this.icon,
    required this.selected,
    required this.onTap,
  });

  @override
  Widget build(BuildContext context) {
    final palette = context.palette;
    return InkWell(
      onTap: onTap,
      borderRadius: BorderRadius.circular(18),
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 5),
        decoration: BoxDecoration(
          gradient: selected ? palette.heroGradient : null,
          color: selected ? null : palette.surface.withValues(alpha: 0.6),
          borderRadius: BorderRadius.circular(18),
          border: Border.all(
            color: selected
                ? Colors.white.withValues(alpha: 0.45)
                : palette.glassBorderIdle,
          ),
        ),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(icon,
                size: 13,
                color: selected ? Colors.white : palette.textSecondary),
            const SizedBox(width: 4),
            Text(
              label,
              style: TextStyle(
                fontSize: 11,
                fontWeight: FontWeight.w700,
                color: selected ? Colors.white : palette.textSecondary,
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class _ProvidersAndKeysSheet extends ConsumerStatefulWidget {
  final List<AiTargetHost> hosts;
  const _ProvidersAndKeysSheet({required this.hosts});

  @override
  ConsumerState<_ProvidersAndKeysSheet> createState() =>
      _ProvidersAndKeysSheetState();
}

class _ProvidersAndKeysSheetState
    extends ConsumerState<_ProvidersAndKeysSheet> {
  int _tab = 0; // 0=Models, 1=API Keys & Self-Hosted, 2=Custom Model
  bool _discovering = false;
  final Map<String, TextEditingController> _keyCtrls =
      <String, TextEditingController>{};
  final Map<String, TextEditingController> _epCtrls =
      <String, TextEditingController>{};

  final TextEditingController _cId = TextEditingController();
  final TextEditingController _cName = TextEditingController();
  final TextEditingController _cEp = TextEditingController();
  final TextEditingController _cKey = TextEditingController();
  AiProviderId _cProv = AiProviderId.custom;
  bool _cVision = false;

  @override
  void dispose() {
    for (final c in _keyCtrls.values) {
      c.dispose();
    }
    for (final c in _epCtrls.values) {
      c.dispose();
    }
    _cId.dispose();
    _cName.dispose();
    _cEp.dispose();
    _cKey.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final state = ref.watch(aiCompanionProvider);
    final ctrl = ref.read(aiCompanionProvider.notifier);

    return DraggableScrollableSheet(
      expand: false,
      initialChildSize: 0.82,
      maxChildSize: 0.94,
      builder: (ctx, scrollController) => Column(
        children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 14, 12, 8),
            child: Row(
              children: [
                const Expanded(
                  child: Text('AI Models, API Keys & Local Engines',
                      style:
                          TextStyle(fontSize: 15, fontWeight: FontWeight.w800)),
                ),
                TextButton.icon(
                  onPressed: _discovering
                      ? null
                      : () async {
                          setState(() => _discovering = true);
                          await ctrl.discoverSelfHostedAndRelayModels(
                              widget.hosts);
                          if (mounted) setState(() => _discovering = false);
                        },
                  icon: _discovering
                      ? const SizedBox(
                          width: 13,
                          height: 13,
                          child: CircularProgressIndicator(strokeWidth: 2))
                      : const Icon(Icons.radar_rounded, size: 16),
                  label: const Text('Scan Local'),
                ),
              ],
            ),
          ),
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 0, 16, 8),
            child: Text(
              'Free local models (Ollama / LM Studio) need zero API key — tap Scan Local above or paste a Gemini / OpenAI / Claude key under API Keys.',
              style: TextStyle(
                fontSize: 11,
                color: Theme.of(context).colorScheme.onSurfaceVariant,
              ),
            ),
          ),
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 14),
            child: SegmentedButton<int>(
              segments: const [
                ButtonSegment(value: 0, label: Text('Models')),
                ButtonSegment(value: 1, label: Text('API Keys')),
                ButtonSegment(value: 2, label: Text('+ Custom')),
              ],
              selected: {_tab},
              onSelectionChanged: (s) => setState(() => _tab = s.first),
            ),
          ),
          const SizedBox(height: 8),
          Expanded(
            child: ListView(
              controller: scrollController,
              padding: const EdgeInsets.all(14),
              children: [
                if (_tab == 0)
                  for (final m in state.allModels)
                    ListTile(
                      dense: true,
                      shape: RoundedRectangleBorder(
                          borderRadius: BorderRadius.circular(14)),
                      selected: state.selectedModelId == m.id,
                      title: Text(m.name,
                          style: const TextStyle(
                              fontWeight: FontWeight.w700, fontSize: 13)),
                      subtitle: Text(
                        '${m.provider.wireKey.toUpperCase()}${m.isFreeTier ? ' · FREE OSS' : ''}${m.isSelfHosted ? ' · SELF-HOSTED' : ''}${m.supportsVision ? ' · VISION' : ''}\n${m.description}',
                        style: const TextStyle(fontSize: 11),
                      ),
                      trailing: state.selectedModelId == m.id
                          ? const Icon(Icons.check_circle_rounded,
                              color: Colors.green)
                          : (m.isCustom
                              ? IconButton(
                                  icon: const Icon(Icons.delete_outline_rounded,
                                      size: 18),
                                  onPressed: () => ctrl.deleteCustomModel(m.id),
                                )
                              : null),
                      onTap: () {
                        ctrl.selectModel(m.id);
                        Navigator.of(context).pop();
                      },
                    ),
                if (_tab == 1)
                  for (final p in kDefaultAiProviders)
                    Card(
                      margin: const EdgeInsets.only(bottom: 10),
                      child: Padding(
                        padding: const EdgeInsets.all(12),
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Row(
                              children: [
                                Expanded(
                                  child: Text(p.name,
                                      style: const TextStyle(
                                          fontWeight: FontWeight.w800,
                                          fontSize: 13)),
                                ),
                                if (p.id.requiresApiKey)
                                  Text(
                                    appSecretStore.hasAiApiKey(p.id.wireKey)
                                        ? 'Key: ${appSecretStore.getAiApiKeyHint(p.id.wireKey)}'
                                        : 'No Key',
                                    style: TextStyle(
                                      fontSize: 11,
                                      fontWeight: FontWeight.w700,
                                      color: appSecretStore
                                              .hasAiApiKey(p.id.wireKey)
                                          ? Colors.green
                                          : Colors.orange,
                                    ),
                                  )
                                else
                                  const Text('Local / Self-Hosted',
                                      style: TextStyle(
                                          fontSize: 11, color: Colors.cyan)),
                              ],
                            ),
                            Text(p.docsHint,
                                style: const TextStyle(fontSize: 11)),
                            if (p.id != AiProviderId.hostRelay) ...[
                              const SizedBox(height: 8),
                              if (p.id.requiresApiKey)
                                TextField(
                                  controller: _keyCtrls.putIfAbsent(
                                      p.id.wireKey, TextEditingController.new),
                                  obscureText: true,
                                  decoration: const InputDecoration(
                                    isDense: true,
                                    labelText:
                                        'API Key (saved in Android Keystore)',
                                    border: OutlineInputBorder(),
                                  ),
                                ),
                              if (p.id.isSelfHosted)
                                TextField(
                                  controller: _epCtrls.putIfAbsent(
                                    p.id.wireKey,
                                    () => TextEditingController(
                                      text: state.providerEndpoints[
                                              p.id.wireKey] ??
                                          p.defaultEndpoint,
                                    ),
                                  ),
                                  decoration: const InputDecoration(
                                    isDense: true,
                                    labelText: 'Server URL (e.g. LAN IP)',
                                    border: OutlineInputBorder(),
                                  ),
                                ),
                              const SizedBox(height: 6),
                              Row(
                                mainAxisAlignment: MainAxisAlignment.end,
                                children: [
                                  if (p.id.requiresApiKey &&
                                      appSecretStore.hasAiApiKey(p.id.wireKey))
                                    TextButton(
                                      onPressed: () async {
                                        await ctrl.saveProviderConfig(p.id,
                                            clearApiKey: true);
                                        if (mounted) setState(() {});
                                      },
                                      child: const Text('Clear Key'),
                                    ),
                                  FilledButton(
                                    onPressed: () async {
                                      try {
                                        await ctrl.saveProviderConfig(
                                          p.id,
                                          apiKey: _keyCtrls[p.id.wireKey]?.text,
                                          endpointUrl:
                                              _epCtrls[p.id.wireKey]?.text,
                                        );
                                        if (!mounted) return;
                                        _keyCtrls[p.id.wireKey]?.clear();
                                        setState(() {});
                                      } catch (e) {
                                        if (ctx.mounted) {
                                          ScaffoldMessenger.maybeOf(ctx)
                                            ?..hideCurrentSnackBar()
                                            ..showSnackBar(
                                              SnackBar(content: Text('$e')),
                                            );
                                        }
                                      }
                                    },
                                    child: const Text('Save'),
                                  ),
                                ],
                              ),
                            ],
                          ],
                        ),
                      ),
                    ),
                if (_tab == 2) ...[
                  TextField(
                    controller: _cId,
                    decoration: const InputDecoration(
                        labelText: 'Model ID (e.g. llama3.2:latest)',
                        border: OutlineInputBorder()),
                  ),
                  const SizedBox(height: 10),
                  TextField(
                    controller: _cName,
                    decoration: const InputDecoration(
                        labelText: 'Display Name',
                        border: OutlineInputBorder()),
                  ),
                  const SizedBox(height: 10),
                  DropdownButtonFormField<AiProviderId>(
                    initialValue: _cProv,
                    decoration: const InputDecoration(
                        labelText: 'Provider', border: OutlineInputBorder()),
                    items: AiProviderId.values
                        .map((p) => DropdownMenuItem(
                            value: p, child: Text(p.wireKey.toUpperCase())))
                        .toList(),
                    onChanged: (v) =>
                        setState(() => _cProv = v ?? AiProviderId.custom),
                  ),
                  const SizedBox(height: 10),
                  TextField(
                    controller: _cEp,
                    decoration: const InputDecoration(
                        labelText: 'Endpoint URL',
                        border: OutlineInputBorder()),
                  ),
                  const SizedBox(height: 10),
                  TextField(
                    controller: _cKey,
                    obscureText: true,
                    decoration: const InputDecoration(
                        labelText: 'API Key (Optional)',
                        border: OutlineInputBorder()),
                  ),
                  CheckboxListTile(
                    value: _cVision,
                    title: const Text('Supports Screen Vision'),
                    onChanged: (v) => setState(() => _cVision = v ?? false),
                  ),
                  FilledButton(
                    onPressed: () async {
                      if (_cId.text.trim().isEmpty ||
                          _cName.text.trim().isEmpty) {
                        return;
                      }
                      try {
                        await ctrl.addCustomModel(
                          AiModelOption(
                            id: _cId.text.trim(),
                            name: _cName.text.trim(),
                            provider: _cProv,
                            description: 'Custom ${_cProv.wireKey} model',
                            supportsVision: _cVision,
                            isSelfHosted: _cProv.isSelfHosted,
                            isCustom: true,
                            endpointUrl: _cEp.text.trim().isNotEmpty
                                ? _cEp.text.trim()
                                : null,
                          ),
                          apiKey: _cKey.text.trim(),
                        );
                        if (ctx.mounted) Navigator.of(ctx).pop();
                      } catch (e) {
                        if (ctx.mounted) {
                          ScaffoldMessenger.maybeOf(ctx)
                            ?..hideCurrentSnackBar()
                            ..showSnackBar(SnackBar(content: Text('$e')));
                        }
                      }
                    },
                    child: const Text('Save & Use Model'),
                  ),
                ],
              ],
            ),
          ),
        ],
      ),
    );
  }
}

class _PerPcMemorySheet extends ConsumerStatefulWidget {
  final List<AiTargetHost> hosts;
  final String initialHostId;
  const _PerPcMemorySheet({required this.hosts, required this.initialHostId});

  @override
  ConsumerState<_PerPcMemorySheet> createState() => _PerPcMemorySheetState();
}

class _PerPcMemorySheetState extends ConsumerState<_PerPcMemorySheet> {
  late String _hostId;
  bool _syncing = false;
  final TextEditingController _factCtrl = TextEditingController();

  @override
  void initState() {
    super.initState();
    _hostId = widget.initialHostId;
  }

  @override
  void dispose() {
    _factCtrl.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final state = ref.watch(aiCompanionProvider);
    final ctrl = ref.read(aiCompanionProvider.notifier);
    final String effectiveHostId = (_hostId == '__global__' ||
            widget.hosts.any((h) => h.id == _hostId))
        ? _hostId
        : '__global__';
    final mem = state.memoryByHost[effectiveHostId] ?? const HostAiMemory();
    final hostMatches = widget.hosts.where((h) => h.id == effectiveHostId);
    final AiTargetHost? hostObj = hostMatches.isNotEmpty ? hostMatches.first : null;

    return DraggableScrollableSheet(
      expand: false,
      initialChildSize: 0.80,
      builder: (ctx, scrollController) => ListView(
        controller: scrollController,
        padding: const EdgeInsets.all(16),
        children: [
          const Text('Per-PC Persistent AI Memory',
              style: TextStyle(fontSize: 16, fontWeight: FontWeight.w800)),
          const SizedBox(height: 4),
          Text(
            'Choose a PC to remember its default browser (Zen, Chrome, Firefox) or custom facts automatically.',
            style: TextStyle(
              fontSize: 11,
              color: Theme.of(context).colorScheme.onSurfaceVariant,
            ),
          ),
          const SizedBox(height: 10),
          Row(
            children: [
              Expanded(
                child: DropdownButton<String>(
                  isExpanded: true,
                  value: effectiveHostId,
                  items: [
                    const DropdownMenuItem(
                        value: '__global__',
                        child: Text('Global Fleet Memory (All PCs)')),
                    for (final h in widget.hosts)
                      DropdownMenuItem(
                          value: h.id, child: Text('${h.name} (${h.ip})')),
                  ],
                  onChanged: (v) => setState(() => _hostId = v ?? '__global__'),
                ),
              ),
              if (hostObj != null)
                FilledButton.icon(
                  onPressed: _syncing
                      ? null
                      : () async {
                          setState(() => _syncing = true);
                          await ctrl.syncHostMemory(hostObj);
                          if (mounted) setState(() => _syncing = false);
                        },
                  icon: _syncing
                      ? const SizedBox(
                          width: 13,
                          height: 13,
                          child: CircularProgressIndicator(strokeWidth: 2))
                      : const Icon(Icons.sync_rounded, size: 16),
                  label: const Text('Sync PC'),
                ),
            ],
          ),
          const SizedBox(height: 14),
          const Text('Remembered App Defaults',
              style: TextStyle(fontWeight: FontWeight.w800, fontSize: 13)),
          const SizedBox(height: 6),
          for (final cat in const ['browser', 'editor', 'terminal', 'media'])
            Card(
              child: ListTile(
                dense: true,
                title: Text('Default ${cat[0].toUpperCase()}${cat.substring(1)}'),
                subtitle: Text(mem.defaults[cat]?.name ??
                    'Not set (AI asks you when multiple are installed)'),
                trailing: mem.defaults[cat] != null
                    ? IconButton(
                        icon: const Icon(Icons.clear_rounded, size: 18),
                        onPressed: () => ctrl.updateHostMemoryHybrid(
                          effectiveHostId,
                          {'op': 'clear_default', 'category': cat},
                          host: hostObj,
                        ),
                      )
                    : null,
              ),
            ),
          const SizedBox(height: 14),
          Text('Persistent Facts (${mem.facts.length})',
              style: const TextStyle(fontWeight: FontWeight.w800, fontSize: 13)),
          const SizedBox(height: 6),
          Row(
            children: [
              Expanded(
                child: TextField(
                  controller: _factCtrl,
                  decoration: const InputDecoration(
                    isDense: true,
                    hintText: 'Add a rule/fact for this PC...',
                    border: OutlineInputBorder(),
                  ),
                ),
              ),
              const SizedBox(width: 8),
              FilledButton(
                onPressed: () {
                  final f = _factCtrl.text.trim();
                  if (f.isEmpty) return;
                  _factCtrl.clear();
                  ctrl.updateHostMemoryHybrid(
                    effectiveHostId,
                    {'op': 'add_fact', 'fact': f},
                    host: hostObj,
                  );
                },
                child: const Text('Add'),
              ),
            ],
          ),
          const SizedBox(height: 8),
          for (final fact in mem.facts)
            ListTile(
              dense: true,
              title: Text(fact, style: const TextStyle(fontSize: 12.5)),
              trailing: IconButton(
                icon: const Icon(Icons.delete_outline_rounded, size: 18),
                onPressed: () => ctrl.updateHostMemoryHybrid(
                  effectiveHostId,
                  {'op': 'remove_fact', 'fact': fact},
                  host: hostObj,
                ),
              ),
            ),
        ],
      ),
    );
  }
}

class _RoutinesSheet extends ConsumerStatefulWidget {
  final ValueChanged<AiRoutineModel> onRun;
  const _RoutinesSheet({required this.onRun});

  @override
  ConsumerState<_RoutinesSheet> createState() => _RoutinesSheetState();
}

class _RoutinesSheetState extends ConsumerState<_RoutinesSheet> {
  bool _creating = false;
  final TextEditingController _name = TextEditingController();
  final TextEditingController _prompt = TextEditingController();
  TargetScopeMode _scope = TargetScopeMode.all;

  @override
  void dispose() {
    _name.dispose();
    _prompt.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final state = ref.watch(aiCompanionProvider);
    final ctrl = ref.read(aiCompanionProvider.notifier);

    return DraggableScrollableSheet(
      expand: false,
      initialChildSize: 0.72,
      builder: (ctx, scrollController) => ListView(
        controller: scrollController,
        padding: const EdgeInsets.all(16),
        children: [
          Row(
            children: [
              const Expanded(
                child: Text('Saved AI Routines & Playbooks',
                    style:
                        TextStyle(fontSize: 16, fontWeight: FontWeight.w800)),
              ),
              TextButton.icon(
                onPressed: () => setState(() => _creating = !_creating),
                icon: Icon(_creating ? Icons.arrow_back : Icons.add_rounded,
                    size: 16),
                label: Text(_creating ? 'Back' : 'New'),
              ),
            ],
          ),
          const SizedBox(height: 8),
          if (_creating) ...[
            TextField(
              controller: _name,
              decoration: const InputDecoration(
                  labelText: 'Routine Name', border: OutlineInputBorder()),
            ),
            const SizedBox(height: 10),
            TextField(
              controller: _prompt,
              maxLines: 3,
              decoration: const InputDecoration(
                  labelText: 'AI Instruction', border: OutlineInputBorder()),
            ),
            const SizedBox(height: 10),
            DropdownButtonFormField<TargetScopeMode>(
              initialValue: _scope,
              decoration: const InputDecoration(
                  labelText: 'Default Scope', border: OutlineInputBorder()),
              items: const [
                DropdownMenuItem(
                    value: TargetScopeMode.all, child: Text('All PCs')),
                DropdownMenuItem(
                    value: TargetScopeMode.selected,
                    child: Text('Selected PCs')),
                DropdownMenuItem(
                    value: TargetScopeMode.single, child: Text('Single PC')),
              ],
              onChanged: (v) => setState(() => _scope = v ?? TargetScopeMode.all),
            ),
            const SizedBox(height: 12),
            FilledButton(
              onPressed: () async {
                if (_name.text.trim().isEmpty || _prompt.text.trim().isEmpty) {
                  return;
                }
                await ctrl.saveCustomRoutine(AiRoutineModel(
                  id: 'rtn-${DateTime.now().millisecondsSinceEpoch}',
                  name: _name.text.trim(),
                  description: _prompt.text.trim(),
                  prompt: _prompt.text.trim(),
                  defaultScope: _scope,
                ));
                if (!mounted) return;
                _name.clear();
                _prompt.clear();
                setState(() => _creating = false);
              },
              child: const Text('Save Routine'),
            ),
          ] else
            for (final rt in state.allRoutines)
              Card(
                margin: const EdgeInsets.only(bottom: 8),
                child: ListTile(
                  title: Text(rt.name,
                      style: const TextStyle(
                          fontWeight: FontWeight.w700, fontSize: 13.5)),
                  subtitle: Text('${rt.defaultScope.name.toUpperCase()} · ${rt.description}',
                      style: const TextStyle(fontSize: 11.5)),
                  trailing: Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      if (!rt.isBuiltIn)
                        IconButton(
                          icon: const Icon(Icons.delete_outline_rounded,
                              size: 18),
                          onPressed: () => ctrl.deleteCustomRoutine(rt.id),
                        ),
                      FilledButton(
                        onPressed: () => widget.onRun(rt),
                        child: const Text('Run'),
                      ),
                    ],
                  ),
                ),
              ),
        ],
      ),
    );
  }
}
