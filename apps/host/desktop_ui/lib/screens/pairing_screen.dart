import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../controller/host_controller.dart';
import '../theme/cyber_glass_theme.dart';
import '../widgets/glass_card.dart';
import '../widgets/qr_code_view.dart';

/// ISO/IEC 18004 QR pairing card with live 6-digit PIN TTL countdown and
/// one-click PIN rotation.
class PairingScreen extends StatelessWidget {
  const PairingScreen({super.key, required this.controller});

  final HostController controller;

  String _formatTtl(int seconds) {
    final mins = seconds ~/ 60;
    final secs = seconds % 60;
    return '${mins.toString().padLeft(2, '0')}:${secs.toString().padLeft(2, '0')}';
  }

  Future<void> _copy(BuildContext context, String text, String label) async {
    await Clipboard.setData(ClipboardData(text: text));
    if (!context.mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(content: Text('$label copied to clipboard.')),
    );
  }

  @override
  Widget build(BuildContext context) {
    return ListenableBuilder(
      listenable: Listenable.merge(<Listenable>[
        controller.pinClockRevision,
        controller.connectionRevision,
      ]),
      builder: (context, _) {
        final palette = CyberPalette.of(context);
        final d = controller.daemon;
        final online = controller.connected && d.isRunning;
        final pin = controller.activePin;
        final pairUri = controller.activePairUri;

        return ListView(
          padding: const EdgeInsets.all(20),
          children: <Widget>[
            GlassCard(
              highlighted: true,
              padding: const EdgeInsets.all(20),
              child: LayoutBuilder(
                builder: (context, constraints) {
                  final horizontal = constraints.maxWidth >= 660;
                  final qrColumn = Column(
                    mainAxisSize: MainAxisSize.min,
                    children: <Widget>[
                      QrCodeView(
                        key: const Key('pairing_qr_view'),
                        data: pairUri,
                        size: 220,
                      ),
                      const SizedBox(height: 10),
                      Text(
                        'SCAN WITH MOBILE APP',
                        style: Theme.of(context).textTheme.labelSmall?.copyWith(
                              color: palette.primary,
                            ),
                      ),
                    ],
                  );

                  final detailsColumn = Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: <Widget>[
                      Wrap(
                        spacing: 10,
                        runSpacing: 8,
                        crossAxisAlignment: WrapCrossAlignment.center,
                        children: <Widget>[
                          Text(
                            'Mobile Companion Pairing',
                            style: Theme.of(context).textTheme.headlineSmall,
                          ),
                          StatusPill(
                            label: d.requireTls ? 'TLS / WSS' : 'LAN WS',
                            color: d.requireTls ? palette.success : palette.sky,
                            icon: d.requireTls ? Icons.lock : Icons.wifi,
                          ),
                        ],
                      ),
                      const SizedBox(height: 6),
                      Text(
                        'ISO/IEC 18004 QR encodes the host WebSocket endpoint and ephemeral 6-digit pairing PIN.',
                        style: Theme.of(context).textTheme.bodySmall,
                      ),
                      const SizedBox(height: 18),
                      Text(
                        'EPHEMERAL PAIRING PIN',
                        style: Theme.of(context).textTheme.labelSmall,
                      ),
                      const SizedBox(height: 6),
                      RepaintBoundary(
                        child: ListenableBuilder(
                          listenable: controller.pinClockRevision,
                          builder: (context, _) {
                            final remaining = controller.pinSecondsRemaining;
                            final fraction = controller.pinTtlFraction;
                            final lowTtl = remaining <= 60;
                            return Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: <Widget>[
                                Wrap(
                                  spacing: 10,
                                  runSpacing: 10,
                                  crossAxisAlignment: WrapCrossAlignment.center,
                                  children: <Widget>[
                                    Container(
                                      padding: const EdgeInsets.symmetric(
                                        horizontal: 16,
                                        vertical: 10,
                                      ),
                                      decoration: BoxDecoration(
                                        color: palette.terminalBackground,
                                        borderRadius: BorderRadius.circular(10),
                                        border: Border.all(
                                          color: lowTtl
                                              ? palette.warning
                                              : palette.glassBorderActive,
                                        ),
                                      ),
                                      child: SelectableText(
                                        key: const Key('pairing_pin_value'),
                                        pin.isNotEmpty
                                            ? '${pin.substring(0, pin.length >= 3 ? 3 : pin.length)}'
                                                '${pin.length > 3 ? ' ${pin.substring(3)}' : ''}'
                                            : '--- ---',
                                        style: TextStyle(
                                          fontFamily: 'Consolas',
                                          fontSize: 26,
                                          fontWeight: FontWeight.w700,
                                          letterSpacing: 3.0,
                                          color: palette.primary,
                                        ),
                                      ),
                                    ),
                                    FilledButton.icon(
                                      key: const Key('rotate_pin_button'),
                                      onPressed:
                                          (!online || controller.rotatingPin)
                                              ? null
                                              : controller.rotatePin,
                                      icon: const Icon(Icons.refresh, size: 16),
                                      label: Text(
                                        controller.rotatingPin
                                            ? 'Rotating...'
                                            : 'Rotate PIN',
                                      ),
                                    ),
                                    if (pin.isNotEmpty)
                                      OutlinedButton.icon(
                                        onPressed: () =>
                                            _copy(context, pin, 'Pairing PIN'),
                                        icon: const Icon(Icons.copy, size: 15),
                                        label: const Text('Copy'),
                                      ),
                                  ],
                                ),
                                const SizedBox(height: 14),
                                Row(
                                  children: <Widget>[
                                    Icon(
                                      Icons.timer_outlined,
                                      size: 15,
                                      color: lowTtl
                                          ? palette.warning
                                          : palette.textSecondary,
                                    ),
                                    const SizedBox(width: 6),
                                    Text(
                                      key: const Key('pin_ttl_countdown'),
                                      pin.isEmpty
                                          ? 'No active PIN'
                                          : 'PIN expires in ${_formatTtl(remaining)}',
                                      style: Theme.of(context)
                                          .textTheme
                                          .bodySmall
                                          ?.copyWith(
                                            color: lowTtl
                                                ? palette.warning
                                                : palette.textSecondary,
                                            fontWeight: FontWeight.w600,
                                          ),
                                    ),
                                  ],
                                ),
                                const SizedBox(height: 6),
                                ClipRRect(
                                  borderRadius: BorderRadius.circular(999),
                                  child: LinearProgressIndicator(
                                    key: const Key('pin_ttl_bar'),
                                    value: fraction,
                                    minHeight: 7,
                                    backgroundColor: palette.dividerColor,
                                    color: lowTtl
                                        ? palette.warning
                                        : palette.primary,
                                  ),
                                ),
                              ],
                            );
                          },
                        ),
                      ),
                      const SizedBox(height: 16),
                      Text(
                        'PAIRING URI',
                        style: Theme.of(context).textTheme.labelSmall,
                      ),
                      const SizedBox(height: 6),
                      Row(
                        children: <Widget>[
                          Expanded(
                            child: Container(
                              padding: const EdgeInsets.symmetric(
                                horizontal: 12,
                                vertical: 9,
                              ),
                              decoration: BoxDecoration(
                                color: palette.terminalBackground,
                                borderRadius: BorderRadius.circular(8),
                                border: Border.all(color: palette.dividerColor),
                              ),
                              child: SelectableText(
                                key: const Key('pairing_uri_text'),
                                pairUri,
                                style: TextStyle(
                                  fontFamily: 'Consolas',
                                  fontSize: 12,
                                  color: palette.terminalText,
                                ),
                              ),
                            ),
                          ),
                          const SizedBox(width: 8),
                          OutlinedButton.icon(
                            onPressed: () =>
                                _copy(context, pairUri, 'Pairing URI'),
                            icon: const Icon(Icons.link, size: 15),
                            label: const Text('Copy URI'),
                          ),
                        ],
                      ),
                    ],
                  );

                  if (horizontal) {
                    return Row(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: <Widget>[
                        qrColumn,
                        const SizedBox(width: 24),
                        Expanded(child: detailsColumn),
                      ],
                    );
                  }
                  return Column(
                    children: <Widget>[
                      qrColumn,
                      const SizedBox(height: 20),
                      detailsColumn,
                    ],
                  );
                },
              ),
            ),
            const SizedBox(height: 16),
            GlassCard(
              child: Wrap(
                spacing: 24,
                runSpacing: 12,
                children: <Widget>[
                  _InfoTile(
                    label: 'LAN ADDRESS',
                    value: d.localIp.isNotEmpty
                        ? '${d.localIp}:${d.port}'
                        : '127.0.0.1:${d.port}',
                  ),
                  _InfoTile(
                    label: 'WEBSOCKET ENDPOINT',
                    value: d.wsUri.isNotEmpty
                        ? d.wsUri
                        : 'ws://127.0.0.1:${d.port}',
                  ),
                  _InfoTile(
                    label: 'TLS CERT FINGERPRINT',
                    value: d.tlsFingerprint ?? 'Not configured (AEAD active)',
                  ),
                ],
              ),
            ),
          ],
        );
      },
    );
  }
}

class _InfoTile extends StatelessWidget {
  const _InfoTile({required this.label, required this.value});

  final String label;
  final String value;

  @override
  Widget build(BuildContext context) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      mainAxisSize: MainAxisSize.min,
      children: <Widget>[
        Text(label, style: Theme.of(context).textTheme.labelSmall),
        const SizedBox(height: 4),
        SelectableText(
          value,
          style: Theme.of(context).textTheme.bodyMedium?.copyWith(
                fontFamily: 'Consolas',
              ),
        ),
      ],
    );
  }
}
