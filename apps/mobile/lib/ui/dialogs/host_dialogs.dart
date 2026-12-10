import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../../security/network_validators.dart';
import '../../state/fleet_state.dart';
import '../../theme/fluid_theme.dart';

const Color _kDangerColor = Color(0xFFFF3B5C);

class HostEditorDialog extends StatefulWidget {
  final HostState? existing;
  final int defaultPort;
  final String defaultSecret;
  final bool defaultTls;
  final Future<bool> Function(String rawLink) onPastePairingLink;
  final Future<String?> Function({
    required String name,
    required String ip,
    required int port,
    required String normalizedMac,
    required String rawSecret,
    required bool useTls,
  }) onSave;

  const HostEditorDialog({
    super.key,
    required this.existing,
    required this.defaultPort,
    required this.defaultSecret,
    required this.defaultTls,
    required this.onPastePairingLink,
    required this.onSave,
  });

  @override
  State<HostEditorDialog> createState() => _HostEditorDialogState();
}

class _HostEditorDialogState extends State<HostEditorDialog> {
  late final TextEditingController _nameCtrl;
  late final TextEditingController _ipCtrl;
  late final TextEditingController _portCtrl;
  late final TextEditingController _macCtrl;
  late final TextEditingController _secretCtrl;
  late bool _useTls;
  String? _validationError;
  bool _isSaving = false;

  @override
  void initState() {
    super.initState();
    final existing = widget.existing;
    _nameCtrl = TextEditingController(text: existing?.name ?? '');
    _ipCtrl = TextEditingController(text: existing?.ip ?? '');
    _portCtrl = TextEditingController(text: widget.defaultPort.toString());
    _macCtrl = TextEditingController(
      text: (existing != null && existing.mac != '00:00:00:00:00:00')
          ? existing.mac
          : '',
    );
    _secretCtrl = TextEditingController(text: widget.defaultSecret);
    _useTls = widget.defaultTls;
  }

  @override
  void dispose() {
    _nameCtrl.dispose();
    _ipCtrl.dispose();
    _portCtrl.dispose();
    _macCtrl.dispose();
    _secretCtrl.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final dlgPalette = context.palette;
    final primary = dlgPalette.primary;
    final existing = widget.existing;
    final secretTrimmed = _secretCtrl.text.trim();

    return AlertDialog(
      insetPadding: const EdgeInsets.symmetric(horizontal: 16, vertical: 16),
      backgroundColor: dlgPalette.surfaceElevated,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(20),
        side: BorderSide(color: dlgPalette.dividerColor),
      ),
      title: Text(
        existing == null ? 'Add Workstation' : 'Edit Workstation',
        style: TextStyle(
          color: dlgPalette.textPrimary,
          fontSize: 16,
          fontWeight: FontWeight.bold,
        ),
      ),
      content: SingleChildScrollView(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            if (existing == null)
              Container(
                margin: const EdgeInsets.only(bottom: 10),
                padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
                decoration: BoxDecoration(
                  color: primary.withValues(alpha: 0.10),
                  borderRadius: BorderRadius.circular(12),
                  border: Border.all(color: primary.withValues(alpha: 0.30)),
                ),
                child: TextButton.icon(
                  style: TextButton.styleFrom(
                    visualDensity: VisualDensity.compact,
                    padding: EdgeInsets.zero,
                  ),
                  icon: Icon(Icons.qr_code_2_rounded, size: 16, color: primary),
                  label: Text(
                    '1-Tap Paste ainet:// Pairing Link',
                    style: TextStyle(
                      color: primary,
                      fontSize: 12,
                      fontWeight: FontWeight.bold,
                    ),
                  ),
                  onPressed: _isSaving
                      ? null
                      : () async {
                          final nav = Navigator.of(context);
                          setState(() {
                            _isSaving = true;
                            _validationError = null;
                          });
                          try {
                            final clip = await Clipboard.getData('text/plain');
                            final txt = clip?.text?.trim() ?? '';
                            if (txt.isEmpty || !mounted) {
                              if (mounted) setState(() => _isSaving = false);
                              return;
                            }
                            final ok = await widget.onPastePairingLink(txt);
                            if (ok && nav.mounted) {
                              nav.pop();
                            } else if (mounted) {
                              setState(() {
                                _isSaving = false;
                                _validationError =
                                    'Clipboard does not contain a valid ainet://pair or #pair_ip= link.';
                              });
                            }
                          } catch (e) {
                            if (mounted) {
                              setState(() {
                                _isSaving = false;
                                _validationError =
                                    'Clipboard pairing failed: $e';
                              });
                            }
                          }
                        },
                ),
              ),
            TextField(
              controller: _nameCtrl,
              style: TextStyle(color: dlgPalette.textPrimary, fontSize: 13),
              decoration: const InputDecoration(
                labelText: 'PC Name (Hostname)',
                hintText: 'e.g. Studio-Desktop',
              ),
            ),
            const SizedBox(height: 10),
            TextField(
              controller: _ipCtrl,
              style: TextStyle(
                color: dlgPalette.textPrimary,
                fontSize: 13,
                fontFamily: 'monospace',
              ),
              decoration: const InputDecoration(
                labelText: 'PC Wi-Fi IP Address',
                hintText: '192.168.1.50',
              ),
            ),
            const SizedBox(height: 10),
            TextField(
              controller: _secretCtrl,
              obscureText: secretTrimmed.length > 6 &&
                  !RegExp(r'^\d+$').hasMatch(secretTrimmed),
              onChanged: (_) => setState(() {}),
              style: TextStyle(
                color: dlgPalette.textPrimary,
                fontSize: 13,
                fontFamily: 'monospace',
              ),
              decoration: const InputDecoration(
                labelText: '6-Digit PIN (Shown in PC Agent)',
                hintText: 'e.g. 482910',
              ),
            ),
            const SizedBox(height: 6),
            ExpansionTile(
              initiallyExpanded: existing != null,
              maintainState: true,
              tilePadding: EdgeInsets.zero,
              childrenPadding: const EdgeInsets.only(top: 6),
              title: Text(
                'Advanced & Wake-on-LAN (Optional)',
                style: TextStyle(
                  color: dlgPalette.textSecondary,
                  fontSize: 12,
                  fontWeight: FontWeight.w600,
                ),
              ),
              children: [
                Row(
                  children: [
                    Expanded(
                      flex: 2,
                      child: TextField(
                        controller: _portCtrl,
                        keyboardType: TextInputType.number,
                        style: TextStyle(
                          color: dlgPalette.textPrimary,
                          fontSize: 13,
                          fontFamily: 'monospace',
                        ),
                        decoration: const InputDecoration(
                          labelText: 'Port',
                          hintText: '8765',
                        ),
                      ),
                    ),
                    const SizedBox(width: 8),
                    Expanded(
                      flex: 3,
                      child: TextField(
                        controller: _macCtrl,
                        style: TextStyle(
                          color: dlgPalette.textPrimary,
                          fontSize: 13,
                          fontFamily: 'monospace',
                        ),
                        decoration: const InputDecoration(
                          labelText: 'MAC (Optional WoL)',
                          hintText: 'AA:BB:CC:DD:EE:FF',
                        ),
                      ),
                    ),
                  ],
                ),
                SwitchListTile.adaptive(
                  contentPadding: EdgeInsets.zero,
                  dense: true,
                  activeThumbColor: primary,
                  activeTrackColor: primary.withValues(alpha: 0.45),
                  title: Text(
                    'Require WSS TLS',
                    style: TextStyle(
                      color: dlgPalette.textSecondary,
                      fontSize: 12,
                    ),
                  ),
                  value: _useTls,
                  onChanged:
                      _isSaving ? null : (v) => setState(() => _useTls = v),
                ),
              ],
            ),
            if (_validationError != null) ...[
              const SizedBox(height: 10),
              Text(
                _validationError!,
                style: const TextStyle(color: _kDangerColor, fontSize: 11.5),
              ),
            ],
          ],
        ),
      ),
      actions: [
        TextButton(
          onPressed: _isSaving ? null : () => Navigator.of(context).pop(),
          child: Text(
            'Cancel',
            style: TextStyle(color: dlgPalette.textSecondary),
          ),
        ),
        ElevatedButton(
          style: ElevatedButton.styleFrom(
            backgroundColor: primary,
            foregroundColor: dlgPalette.onPrimary,
          ),
          onPressed: _isSaving
              ? null
              : () async {
                  final ip = _ipCtrl.text.trim();
                  final parsedPort = int.tryParse(_portCtrl.text.trim());
                  final rawMac = _macCtrl.text.trim();

                  if (!NetworkValidators.isValidIpOrHost(ip)) {
                    setState(() {
                      _validationError =
                          'Enter a valid IPv4 address or LAN hostname.';
                    });
                    return;
                  }
                  if (!NetworkValidators.isValidPort(parsedPort)) {
                    setState(() {
                      _validationError = 'Port must be between 1 and 65535.';
                    });
                    return;
                  }

                  String normalizedMac = '00:00:00:00:00:00';
                  if (rawMac.isNotEmpty) {
                    final maybeMac = NetworkValidators.normalizeMac(rawMac);
                    if (maybeMac == null) {
                      setState(() {
                        _validationError =
                            'MAC must be 12 hex characters (AA:BB:CC:DD:EE:FF).';
                      });
                      return;
                    }
                    normalizedMac = maybeMac;
                  }

                  setState(() {
                    _validationError = null;
                    _isSaving = true;
                  });

                  final name = _nameCtrl.text.trim().isNotEmpty
                      ? NetworkValidators.sanitizeLabel(_nameCtrl.text)
                      : 'PC-$ip';

                  final navigator = Navigator.of(context);
                  try {
                    final err = await widget.onSave(
                      name: name,
                      ip: ip,
                      port: parsedPort!,
                      normalizedMac: normalizedMac,
                      rawSecret: _secretCtrl.text.trim(),
                      useTls: _useTls,
                    );
                    if (!mounted) return;
                    if (err != null) {
                      setState(() {
                        _isSaving = false;
                        _validationError = err;
                      });
                      return;
                    }
                    navigator.pop();
                  } catch (e) {
                    if (!mounted) return;
                    setState(() {
                      _isSaving = false;
                      _validationError = 'Failed to save workstation: $e';
                    });
                  }
                },
          child: Text(
            _isSaving
                ? 'Pairing...'
                : (existing == null ? 'Save PC' : 'Update PC'),
            style: const TextStyle(fontWeight: FontWeight.bold),
          ),
        ),
      ],
    );
  }
}

class SendFileDialog extends StatefulWidget {
  final String hostName;

  const SendFileDialog({super.key, required this.hostName});

  @override
  State<SendFileDialog> createState() => _SendFileDialogState();
}

class _SendFileDialogState extends State<SendFileDialog> {
  late final TextEditingController _pathCtrl;
  late final TextEditingController _noteNameCtrl;
  late final TextEditingController _noteBodyCtrl;

  @override
  void initState() {
    super.initState();
    _pathCtrl = TextEditingController();
    _noteNameCtrl = TextEditingController(text: 'mobile_note.txt');
    _noteBodyCtrl = TextEditingController();
  }

  @override
  void dispose() {
    _pathCtrl.dispose();
    _noteNameCtrl.dispose();
    _noteBodyCtrl.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final dlgPalette = context.palette;
    return AlertDialog(
      backgroundColor: dlgPalette.surfaceElevated,
      title: Text('Send Encrypted File -> ${widget.hostName}'),
      content: SingleChildScrollView(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            TextField(
              controller: _pathCtrl,
              decoration: const InputDecoration(
                labelText: 'Local File Path (optional)',
                hintText: '/storage/emulated/0/Download/file.bin',
              ),
            ),
            const SizedBox(height: 12),
            Text(
              'Or send a text note payload directly:',
              style: TextStyle(fontSize: 11, color: dlgPalette.textSecondary),
            ),
            const SizedBox(height: 8),
            TextField(
              controller: _noteNameCtrl,
              decoration: const InputDecoration(labelText: 'Target Filename'),
            ),
            const SizedBox(height: 8),
            TextField(
              controller: _noteBodyCtrl,
              maxLines: 3,
              decoration:
                  const InputDecoration(labelText: 'Quick Text Content'),
            ),
          ],
        ),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.of(context).pop(),
          child: const Text('Cancel'),
        ),
        ElevatedButton(
          style: ElevatedButton.styleFrom(
            backgroundColor: dlgPalette.primary,
            foregroundColor: dlgPalette.onPrimary,
          ),
          onPressed: () {
            final noteName = _noteNameCtrl.text.trim().isNotEmpty
                ? _noteNameCtrl.text.trim()
                : 'mobile_note.txt';
            Navigator.of(context).pop((
              filePath: _pathCtrl.text.trim(),
              noteName: noteName,
              noteBody: _noteBodyCtrl.text,
            ));
          },
          child: const Text('Send AEAD'),
        ),
      ],
    );
  }
}

class PairingSecretDialog extends StatefulWidget {
  final HostState? targetHost;
  final Future<({bool? pinPaired, String nextSecret})> Function({
    required String secretInput,
    required String pin,
  }) onSubmit;

  const PairingSecretDialog({
    super.key,
    required this.targetHost,
    required this.onSubmit,
  });

  @override
  State<PairingSecretDialog> createState() => _PairingSecretDialogState();
}

class _PairingSecretDialogState extends State<PairingSecretDialog> {
  late final TextEditingController _secretCtrl;
  late final TextEditingController _pinCtrl;
  bool _isSaving = false;

  @override
  void initState() {
    super.initState();
    _secretCtrl = TextEditingController();
    _pinCtrl = TextEditingController();
  }

  @override
  void dispose() {
    _secretCtrl.dispose();
    _pinCtrl.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final dlgPalette = context.palette;
    final primary = dlgPalette.primary;
    final targetHost = widget.targetHost;
    return AlertDialog(
      insetPadding: const EdgeInsets.symmetric(horizontal: 16, vertical: 16),
      scrollable: true,
      backgroundColor: dlgPalette.surfaceElevated,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(20),
        side: BorderSide(color: dlgPalette.dividerColor),
      ),
      title: Text(
        'Pair Workstation Credentials',
        style: TextStyle(color: dlgPalette.textPrimary, fontSize: 16),
      ),
      content: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          TextField(
            controller: _secretCtrl,
            obscureText: true,
            style: TextStyle(
              color: dlgPalette.textPrimary,
              fontSize: 13,
              fontFamily: 'monospace',
            ),
            decoration: const InputDecoration(
              labelText: 'New Global Pairing Token (ainet_...)',
              hintText: 'Leave blank to keep current token',
            ),
          ),
          if (targetHost != null) ...[
            const SizedBox(height: 12),
            TextField(
              controller: _pinCtrl,
              keyboardType: TextInputType.number,
              style: TextStyle(
                color: dlgPalette.textPrimary,
                fontSize: 13,
                fontFamily: 'monospace',
              ),
              decoration: InputDecoration(
                labelText: 'Or Pair ${targetHost.ip} with 6-Digit PIN',
                hintText: 'e.g. 482910',
              ),
            ),
          ],
        ],
      ),
      actions: [
        TextButton(
          onPressed: _isSaving ? null : () => Navigator.of(context).pop(),
          child: Text(
            'Cancel',
            style: TextStyle(color: dlgPalette.textSecondary),
          ),
        ),
        ElevatedButton(
          style: ElevatedButton.styleFrom(
            backgroundColor: primary,
            foregroundColor: dlgPalette.onPrimary,
          ),
          onPressed: _isSaving
              ? null
              : () async {
                  final navigator = Navigator.of(context);
                  setState(() => _isSaving = true);
                  try {
                    final res = await widget.onSubmit(
                      secretInput: _secretCtrl.text.trim(),
                      pin: _pinCtrl.text.trim(),
                    );
                    if (!mounted) return;
                    navigator.pop(res);
                  } catch (_) {
                    if (mounted) {
                      setState(() => _isSaving = false);
                    }
                  }
                },
          child: Text(
            _isSaving ? 'Pairing...' : 'Save & Pair',
            style: const TextStyle(fontWeight: FontWeight.bold),
          ),
        ),
      ],
    );
  }
}

class ScanPortDialog extends StatefulWidget {
  final int initialPort;

  const ScanPortDialog({super.key, required this.initialPort});

  @override
  State<ScanPortDialog> createState() => _ScanPortDialogState();
}

class _ScanPortDialogState extends State<ScanPortDialog> {
  late final TextEditingController _portCtrl;
  String? _errorMsg;

  @override
  void initState() {
    super.initState();
    _portCtrl = TextEditingController(text: widget.initialPort.toString());
  }

  @override
  void dispose() {
    _portCtrl.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final palette = context.palette;
    return AlertDialog(
      backgroundColor: palette.surfaceElevated,
      title: const Text('LAN Discovery Port'),
      content: TextField(
        controller: _portCtrl,
        keyboardType: TextInputType.number,
        decoration: InputDecoration(
          labelText: 'TCP WebSocket Port',
          hintText: '8765',
          errorText: _errorMsg,
        ),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.of(context).pop(),
          child: const Text('Cancel'),
        ),
        ElevatedButton(
          style: ElevatedButton.styleFrom(
            backgroundColor: palette.primary,
            foregroundColor: palette.onPrimary,
          ),
          onPressed: () {
            final parsed = int.tryParse(_portCtrl.text.trim());
            if (!NetworkValidators.isValidPort(parsed)) {
              setState(() => _errorMsg = 'Enter a valid port (1 - 65535)');
              return;
            }
            Navigator.of(context).pop(parsed);
          },
          child: const Text('Save'),
        ),
      ],
    );
  }
}
