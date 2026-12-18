import 'package:flutter/material.dart';

import '../controller/host_controller.dart';
import '../theme/cyber_glass_theme.dart';
import '../widgets/glass_card.dart';

/// Persisted Desktop UI & daemon settings: control API URL + Control Token/PIN,
/// poll cadence, capture FPS, listener port, mDNS/autostart, and Cyber-Glass
/// appearance controls.
class SettingsScreen extends StatefulWidget {
  const SettingsScreen({super.key, required this.controller});

  final HostController controller;

  @override
  State<SettingsScreen> createState() => _SettingsScreenState();
}

class _SettingsScreenState extends State<SettingsScreen> {
  late final TextEditingController _endpointCtrl;
  late final TextEditingController _tokenCtrl;
  late final TextEditingController _portCtrl;
  late final FocusNode _portFocus;
  String? _endpointError;
  String? _portError;
  int _lastSyncedPort = 0;

  @override
  void initState() {
    super.initState();
    _endpointCtrl = TextEditingController(
      text: widget.controller.controlBaseUri.toString(),
    );
    _tokenCtrl = TextEditingController(
      text: widget.controller.controlToken ?? '',
    );
    _lastSyncedPort = widget.controller.daemon.port;
    _portCtrl = TextEditingController(text: _lastSyncedPort.toString());
    _portFocus = FocusNode();
  }

  @override
  void didUpdateWidget(covariant SettingsScreen oldWidget) {
    super.didUpdateWidget(oldWidget);
    _syncPortFieldIfIdle();
  }

  void _syncPortFieldIfIdle() {
    final currentPort = widget.controller.daemon.port;
    if (!_portFocus.hasFocus &&
        currentPort > 0 &&
        currentPort != _lastSyncedPort) {
      _lastSyncedPort = currentPort;
      _portCtrl.text = currentPort.toString();
    }
  }

  @override
  void dispose() {
    _endpointCtrl.dispose();
    _tokenCtrl.dispose();
    _portCtrl.dispose();
    _portFocus.dispose();
    super.dispose();
  }

  Future<void> _applyEndpoint() async {
    final raw = _endpointCtrl.text.trim();
    final parsed = Uri.tryParse(raw);
    if (parsed == null ||
        !parsed.hasScheme ||
        (parsed.scheme != 'http' && parsed.scheme != 'https') ||
        parsed.host.isEmpty) {
      setState(() {
        _endpointError = 'Enter a valid http:// or https:// control API URL.';
      });
      return;
    }
    setState(() {
      _endpointError = null;
    });
    await widget.controller.reconnectEndpoint(
      parsed,
      controlToken: _tokenCtrl.text.trim(),
    );
  }

  Future<void> _applyPort() async {
    final parsed = int.tryParse(_portCtrl.text.trim());
    if (parsed == null || parsed < 1024 || parsed > 65535) {
      setState(() {
        _portError = 'Port must be an integer between 1024 and 65535.';
      });
      return;
    }
    setState(() {
      _portError = null;
    });
    await widget.controller.updateDaemonPort(parsed);
  }

  @override
  Widget build(BuildContext context) {
    final controller = widget.controller;
    return ListenableBuilder(
      listenable: Listenable.merge(<Listenable>[
        controller.connectionRevision,
        controller.streamRevision,
        controller.themeRevision,
      ]),
      builder: (context, _) {
        _syncPortFieldIfIdle();
        final palette = CyberPalette.of(context);
        final d = controller.daemon;
        final online = controller.connected && d.isRunning;
        final daemonActionsEnabled = online && !controller.busyAction;

        return SingleChildScrollView(
          padding: const EdgeInsets.all(20),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: <Widget>[
              GlassCard(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: <Widget>[
                    Text(
                      'Daemon Connection',
                      style: Theme.of(context).textTheme.titleMedium,
                    ),
                    const SizedBox(height: 4),
                    Text(
                      'Communicates strictly over the Host Daemon HTTP Control API. Preferences persist under %LOCALAPPDATA%\\AI NetController.',
                      style: Theme.of(context).textTheme.bodySmall,
                    ),
                    const SizedBox(height: 14),
                    Wrap(
                      spacing: 10,
                      runSpacing: 10,
                      crossAxisAlignment: WrapCrossAlignment.start,
                      children: <Widget>[
                        SizedBox(
                          width: 340,
                          child: TextField(
                            key: const Key('settings_endpoint_field'),
                            controller: _endpointCtrl,
                            decoration: InputDecoration(
                              labelText: 'Control API Base URL',
                              hintText: 'http://127.0.0.1:3000',
                              errorText: _endpointError,
                            ),
                            onSubmitted: (_) => _applyEndpoint(),
                          ),
                        ),
                        SizedBox(
                          width: 240,
                          child: TextField(
                            key: const Key('settings_token_field'),
                            controller: _tokenCtrl,
                            obscureText: true,
                            decoration: const InputDecoration(
                              labelText: 'Control Token / PIN (LAN Auth)',
                              hintText: 'Optional Bearer token',
                            ),
                            onSubmitted: (_) => _applyEndpoint(),
                          ),
                        ),
                        FilledButton.icon(
                          key: const Key('settings_reconnect_button'),
                          onPressed: _applyEndpoint,
                          icon: const Icon(Icons.link, size: 16),
                          label: const Text('Reconnect'),
                        ),
                      ],
                    ),
                    const SizedBox(height: 16),
                    Wrap(
                      spacing: 16,
                      runSpacing: 10,
                      alignment: WrapAlignment.spaceBetween,
                      crossAxisAlignment: WrapCrossAlignment.center,
                      children: <Widget>[
                        Text(
                          'Telemetry Poll Interval',
                          style: Theme.of(context).textTheme.titleSmall,
                        ),
                        SegmentedButton<int>(
                          key: const Key('settings_poll_interval'),
                          segments: const <ButtonSegment<int>>[
                            ButtonSegment<int>(value: 1, label: Text('1s')),
                            ButtonSegment<int>(value: 2, label: Text('2s')),
                            ButtonSegment<int>(value: 5, label: Text('5s')),
                          ],
                          selected: <int>{
                            const <int>[1, 2, 5]
                                    .contains(controller.pollInterval.inSeconds)
                                ? controller.pollInterval.inSeconds
                                : 2,
                          },
                          onSelectionChanged: (selection) {
                            controller.setPollInterval(
                              Duration(seconds: selection.first),
                            );
                          },
                        ),
                      ],
                    ),
                  ],
                ),
              ),
              const SizedBox(height: 16),
              GlassCard(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: <Widget>[
                    Text(
                      'Host Stream & Network',
                      style: Theme.of(context).textTheme.titleMedium,
                    ),
                    const SizedBox(height: 12),
                    Wrap(
                      spacing: 16,
                      runSpacing: 10,
                      alignment: WrapAlignment.spaceBetween,
                      crossAxisAlignment: WrapCrossAlignment.center,
                      children: <Widget>[
                        Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          mainAxisSize: MainAxisSize.min,
                          children: <Widget>[
                            Text(
                              'Target Capture Rate',
                              style: Theme.of(context).textTheme.titleSmall,
                            ),
                            Text(
                              'Upper FPS cap for DXGI hardware capture',
                              style: Theme.of(context).textTheme.bodySmall,
                            ),
                          ],
                        ),
                        SegmentedButton<int>(
                          key: const Key('settings_target_fps'),
                          segments: const <ButtonSegment<int>>[
                            ButtonSegment<int>(value: 15, label: Text('15')),
                            ButtonSegment<int>(value: 30, label: Text('30')),
                            ButtonSegment<int>(value: 60, label: Text('60')),
                            ButtonSegment<int>(value: 120, label: Text('120')),
                          ],
                          selected: <int>{
                            const <int>[15, 30, 60, 120].contains(d.targetFps)
                                ? d.targetFps
                                : 60,
                          },
                          onSelectionChanged: !daemonActionsEnabled
                              ? null
                              : (sel) => controller.setTargetFps(sel.first),
                        ),
                      ],
                    ),
                    const Divider(height: 24),
                    Row(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: <Widget>[
                        Expanded(
                          child: TextField(
                            key: const Key('settings_port_field'),
                            controller: _portCtrl,
                            focusNode: _portFocus,
                            keyboardType: TextInputType.number,
                            decoration: InputDecoration(
                              labelText: 'Daemon WebSocket Port',
                              hintText: '8765',
                              errorText: _portError,
                            ),
                            onSubmitted: (_) => _applyPort(),
                          ),
                        ),
                        const SizedBox(width: 10),
                        OutlinedButton(
                          key: const Key('settings_port_save_button'),
                          onPressed: !daemonActionsEnabled ? null : _applyPort,
                          child: const Text('Save Port'),
                        ),
                      ],
                    ),
                    const SizedBox(height: 8),
                    SwitchListTile(
                      key: const Key('settings_mdns_toggle'),
                      contentPadding: EdgeInsets.zero,
                      title: Text(
                        'LAN Discovery (mDNS)',
                        style: Theme.of(context).textTheme.titleSmall,
                      ),
                      subtitle: Text(
                        'Advertise host workstation on the local network',
                        style: Theme.of(context).textTheme.bodySmall,
                      ),
                      value: d.mdnsEnabled,
                      onChanged: !daemonActionsEnabled
                          ? null
                          : (_) => controller.sendAction('toggle_mdns'),
                    ),
                    const Divider(height: 1),
                    SwitchListTile(
                      key: const Key('settings_autostart_toggle'),
                      contentPadding: EdgeInsets.zero,
                      title: Text(
                        'Start Daemon on Windows Sign-In',
                        style: Theme.of(context).textTheme.titleSmall,
                      ),
                      subtitle: Text(
                        'Register host daemon in HKCU Run at startup',
                        style: Theme.of(context).textTheme.bodySmall,
                      ),
                      value: d.autoStartOnBoot,
                      onChanged: !daemonActionsEnabled
                          ? null
                          : (_) => controller.sendAction('toggle_autostart'),
                    ),
                  ],
                ),
              ),
              const SizedBox(height: 16),
              GlassCard(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: <Widget>[
                    Text(
                      'Cyber-Glass Appearance',
                      style: Theme.of(context).textTheme.titleMedium,
                    ),
                    const SizedBox(height: 12),
                    Text(
                      'CURATED ATMOSPHERES',
                      style: Theme.of(context).textTheme.labelSmall,
                    ),
                    const SizedBox(height: 8),
                    Wrap(
                      spacing: 8,
                      runSpacing: 8,
                      children: <Widget>[
                        for (final preset in kDesktopAtmospherePresets)
                          ChoiceChip(
                            key: Key('desktop_atmo_${preset.id}'),
                            selected:
                                controller.activeAtmosphereId == preset.id,
                            label: Text(preset.name),
                            avatar: Container(
                              width: 12,
                              height: 12,
                              decoration: BoxDecoration(
                                shape: BoxShape.circle,
                                color: preset.accent
                                    .resolvedPrimary(preset.themeMode),
                              ),
                            ),
                            selectedColor:
                                palette.primary.withValues(alpha: 0.24),
                            onSelected: (_) =>
                                controller.applyAtmospherePreset(preset.id),
                          ),
                      ],
                    ),
                    const SizedBox(height: 14),
                    Wrap(
                      spacing: 16,
                      runSpacing: 10,
                      alignment: WrapAlignment.spaceBetween,
                      crossAxisAlignment: WrapCrossAlignment.center,
                      children: <Widget>[
                        Text(
                          'Surface Polarity',
                          style: Theme.of(context).textTheme.titleSmall,
                        ),
                        SegmentedButton<AppThemeMode>(
                          key: const Key('settings_theme_mode'),
                          segments: const <ButtonSegment<AppThemeMode>>[
                            ButtonSegment<AppThemeMode>(
                              value: AppThemeMode.dark,
                              icon: Icon(Icons.dark_mode, size: 15),
                              label: Text('Dark'),
                            ),
                            ButtonSegment<AppThemeMode>(
                              value: AppThemeMode.amoled,
                              icon: Icon(Icons.contrast_rounded, size: 15),
                              label: Text('OLED'),
                            ),
                            ButtonSegment<AppThemeMode>(
                              value: AppThemeMode.daylight,
                              icon: Icon(Icons.light_mode, size: 15),
                              label: Text('Daylight'),
                            ),
                          ],
                          selected: <AppThemeMode>{controller.themeMode},
                          onSelectionChanged: (sel) =>
                              controller.setThemeMode(sel.first),
                        ),
                      ],
                    ),
                    const SizedBox(height: 14),
                    Text(
                      'ACCENT PRESET',
                      style: Theme.of(context).textTheme.labelSmall,
                    ),
                    const SizedBox(height: 8),
                    Wrap(
                      spacing: 8,
                      runSpacing: 8,
                      children: <Widget>[
                        for (final preset in CyberAccentPreset.values)
                          ChoiceChip(
                            key: Key('accent_${preset.name}'),
                            selected: controller.accentPreset == preset,
                            label: Text(preset.label),
                            avatar: Container(
                              width: 12,
                              height: 12,
                              decoration: BoxDecoration(
                                color: preset
                                    .resolvedPrimary(controller.themeMode),
                                shape: BoxShape.circle,
                              ),
                            ),
                            selectedColor:
                                palette.primary.withValues(alpha: 0.22),
                            onSelected: (_) =>
                                controller.setAccentPreset(preset),
                          ),
                      ],
                    ),
                    const SizedBox(height: 14),
                    Text(
                      'RIM SPECULAR & CORNER GEOMETRY',
                      style: Theme.of(context).textTheme.labelSmall,
                    ),
                    const SizedBox(height: 8),
                    Wrap(
                      spacing: 8,
                      runSpacing: 8,
                      children: <Widget>[
                        for (final rim in DesktopRimStyle.values)
                          ChoiceChip(
                            key: Key('desktop_rim_${rim.name}'),
                            selected: controller.rimStyle == rim,
                            label: Text('Rim: ${rim.label}'),
                            onSelected: (_) => controller.setRimStyle(rim),
                          ),
                        for (final corner in DesktopCornerStyle.values)
                          ChoiceChip(
                            key: Key('desktop_corner_${corner.name}'),
                            selected: controller.cornerStyle == corner,
                            label: Text(corner.label),
                            onSelected: (_) =>
                                controller.setCornerStyle(corner),
                          ),
                      ],
                    ),
                    const SizedBox(height: 14),
                    Text(
                      'LIVE BACKGROUND ENGINE',
                      style: Theme.of(context).textTheme.labelSmall,
                    ),
                    const SizedBox(height: 8),
                    Wrap(
                      spacing: 8,
                      runSpacing: 8,
                      children: <Widget>[
                        for (final mode in DesktopBackdropMode.values)
                          ChoiceChip(
                            key: Key('desktop_backdrop_${mode.name}'),
                            selected: controller.backdropMode == mode,
                            label: Text(mode.label),
                            onSelected: (_) =>
                                controller.setBackdropMode(mode),
                          ),
                      ],
                    ),
                  ],
                ),
              ),
            ],
          ),
        );
      },
    );
  }
}
