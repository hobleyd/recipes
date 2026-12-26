import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import 'github_sync_service.dart';
import 'providers.dart';

/// Returns true if the repo setting was saved.
Future<bool> showGitHubSettingsDialog(
    BuildContext context, WidgetRef ref) async {
  final current = await ref.read(githubRepoProvider.future);
  if (!context.mounted) return false;
  final repo = await showDialog<String>(
    context: context,
    builder: (_) => _GitHubSettingsDialog(initial: current ?? ''),
  );
  if (repo == null) return false;
  await ref
      .read(githubRepoProvider.notifier)
      .save(GitHubSyncService.normaliseRepo(repo));
  return true;
}

class _GitHubSettingsDialog extends StatefulWidget {
  final String initial;
  const _GitHubSettingsDialog({required this.initial});

  @override
  State<_GitHubSettingsDialog> createState() => _GitHubSettingsDialogState();
}

class _GitHubSettingsDialogState extends State<_GitHubSettingsDialog> {
  final _formKey = GlobalKey<FormState>();
  late final _repoCtrl = TextEditingController(text: widget.initial);
  String? _publicKey;
  String? _keyError;
  bool _copied = false;

  String get _sshDir {
    final env = Platform.environment;
    return '${env['HOME'] ?? env['USERPROFILE']}/.ssh';
  }

  @override
  void initState() {
    super.initState();
    _loadKey();
  }

  @override
  void dispose() {
    _repoCtrl.dispose();
    super.dispose();
  }

  Future<void> _loadKey() async {
    for (final name in ['id_ed25519', 'id_ecdsa', 'id_rsa']) {
      final file = File('$_sshDir/$name.pub');
      if (await file.exists()) {
        final key = (await file.readAsString()).trim();
        if (mounted) setState(() => _publicKey = key);
        return;
      }
    }
  }

  Future<void> _createKey() async {
    setState(() => _keyError = null);
    try {
      final path = '$_sshDir/id_ed25519';
      if (await File(path).exists()) {
        throw 'A private key already exists at $path, but its .pub file is missing.';
      }
      final dir = Directory(_sshDir);
      if (!await dir.exists()) {
        await dir.create();
        if (!Platform.isWindows) await Process.run('chmod', ['700', _sshDir]);
      }
      final result = await Process.run('ssh-keygen',
          ['-q', '-t', 'ed25519', '-N', '', '-C', 'recipe-manager', '-f', path]);
      if (result.exitCode != 0) throw result.stderr.toString().trim();
      await _loadKey();
    } catch (e) {
      if (mounted) setState(() => _keyError = 'Could not create a key: $e');
    }
  }

  void _submit() {
    if (_formKey.currentState!.validate()) {
      Navigator.pop(context, _repoCtrl.text.trim());
    }
  }

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    return AlertDialog(
      title: const Text('GitHub Sharing'),
      content: SizedBox(
        width: 480,
        child: Form(
          key: _formKey,
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              TextFormField(
                controller: _repoCtrl,
                autofocus: true,
                decoration: const InputDecoration(
                  labelText: 'GitHub repo',
                  hintText: 'owner/repo',
                  helperText: 'Everyone sharing recipes uses the same repo. '
                      'Leave blank to turn sharing off.',
                  helperMaxLines: 2,
                  border: OutlineInputBorder(),
                ),
                validator: (v) => (v?.trim().isEmpty ?? true) ||
                        GitHubSyncService.normaliseRepo(v!) != null
                    ? null
                    : 'Enter a GitHub repo, such as owner/repo',
                onFieldSubmitted: (_) => _submit(),
              ),
              const SizedBox(height: 20),
              Text("This computer's SSH key",
                  style: Theme.of(context).textTheme.titleSmall),
              const SizedBox(height: 4),
              if (_publicKey != null) ...[
                const Text('Send this to the repo owner so they can give you '
                    'access. It is safe to share.'),
                const SizedBox(height: 8),
                SelectableText(_publicKey!,
                    style:
                        const TextStyle(fontFamily: 'monospace', fontSize: 11)),
                TextButton.icon(
                  icon: Icon(_copied ? Icons.check : Icons.copy, size: 16),
                  label: Text(_copied ? 'Copied' : 'Copy key'),
                  onPressed: () async {
                    await Clipboard.setData(ClipboardData(text: _publicKey!));
                    if (mounted) setState(() => _copied = true);
                  },
                ),
              ] else ...[
                const Text("This computer doesn't have one yet."),
                TextButton.icon(
                  icon: const Icon(Icons.key_outlined, size: 16),
                  label: const Text('Create key'),
                  onPressed: _createKey,
                ),
              ],
              if (_keyError != null)
                Text(_keyError!, style: TextStyle(color: cs.error)),
            ],
          ),
        ),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.pop(context),
          child: const Text('Cancel'),
        ),
        FilledButton(onPressed: _submit, child: const Text('Save')),
      ],
    );
  }
}
