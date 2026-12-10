import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../../security/network_validators.dart';
import '../../theme/fluid_theme.dart';

/// Modal dialog for editing the TCP WebSocket port used for LAN discovery.
class DiscoveryPortDialog extends StatefulWidget {
  final int initialPort;

  const DiscoveryPortDialog({super.key, required this.initialPort});

  @override
  State<DiscoveryPortDialog> createState() => _DiscoveryPortDialogState();
}

class _DiscoveryPortDialogState extends State<DiscoveryPortDialog> {
  late final TextEditingController _ctrl;
  String? _errorMsg;

  @override
  void initState() {
    super.initState();
    _ctrl = TextEditingController(text: widget.initialPort.toString());
  }

  @override
  void dispose() {
    _ctrl.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final palette = context.palette;
    return AlertDialog(
      backgroundColor: palette.surfaceElevated,
      title: const Text('LAN Discovery Port'),
      content: TextField(
        controller: _ctrl,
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
            final parsed = int.tryParse(_ctrl.text.trim());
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

/// Modal dialog for pasting and importing a sanitized JSON configuration backup.
class ImportConfigDialog extends StatefulWidget {
  final Future<
          ({bool ok, String message, List<Map<String, dynamic>> importedHosts})>
      Function(String rawJson) onImport;

  const ImportConfigDialog({super.key, required this.onImport});

  @override
  State<ImportConfigDialog> createState() => _ImportConfigDialogState();
}

class _ImportConfigDialogState extends State<ImportConfigDialog> {
  late final TextEditingController _ctrl;
  String? _errorMsg;
  bool _isImporting = false;

  @override
  void initState() {
    super.initState();
    _ctrl = TextEditingController();
  }

  @override
  void dispose() {
    _ctrl.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final palette = context.palette;
    return AlertDialog(
      backgroundColor: palette.surfaceElevated,
      insetPadding: const EdgeInsets.symmetric(horizontal: 20, vertical: 24),
      title: const Text('Import Config JSON'),
      content: SingleChildScrollView(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Text(
              'Paste a version 1 Config JSON backup. Preferences and sanitized host records will be validated; saved secrets remain protected.',
              style: TextStyle(color: palette.textSecondary, fontSize: 12),
            ),
            const SizedBox(height: 10),
            TextField(
              key: const ValueKey('import-config-json-input'),
              controller: _ctrl,
              minLines: 4,
              maxLines: 8,
              style: TextStyle(
                fontFamily: 'monospace',
                fontSize: 11.5,
                color: palette.textPrimary,
              ),
              decoration: InputDecoration(
                hintText: '{"version": 1, "preferences": {...}}',
                errorText: _errorMsg,
                border: OutlineInputBorder(
                  borderRadius: BorderRadius.circular(12),
                ),
              ),
            ),
            const SizedBox(height: 8),
            Align(
              alignment: Alignment.centerLeft,
              child: TextButton.icon(
                onPressed: _isImporting
                    ? null
                    : () async {
                        final data = await Clipboard.getData(
                          Clipboard.kTextPlain,
                        );
                        final text = data?.text ?? '';
                        if (text.trim().isNotEmpty && mounted) {
                          _ctrl.text = text;
                          setState(() => _errorMsg = null);
                        }
                      },
                icon: const Icon(Icons.content_paste_rounded, size: 16),
                label: const Text(
                  'Paste Clipboard',
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                ),
              ),
            ),
          ],
        ),
      ),
      actions: [
        TextButton(
          onPressed: _isImporting ? null : () => Navigator.of(context).pop(),
          child: const Text('Cancel'),
        ),
        ElevatedButton(
          key: const ValueKey('import-config-json-submit'),
          style: ElevatedButton.styleFrom(
            backgroundColor: palette.primary,
            foregroundColor: palette.onPrimary,
          ),
          onPressed: _isImporting
              ? null
              : () async {
                  final navigator = Navigator.of(context);
                  setState(() => _isImporting = true);
                  final res = await widget.onImport(_ctrl.text);
                  if (!mounted) return;
                  if (!res.ok) {
                    setState(() {
                      _isImporting = false;
                      _errorMsg = res.message;
                    });
                    return;
                  }
                  navigator.pop(res);
                },
          child: Text(_isImporting ? 'Importing...' : 'Import'),
        ),
      ],
    );
  }
}
