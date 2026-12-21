import 'dart:async';
import 'dart:math';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../droidspaces/droidspaces_channel.dart';
import '../../l10n/l10n.dart';
import '../../state/hosts_state.dart';
import '../../state/settings_state.dart';
import '../theme/app_icons.dart';
import '../theme/theme.dart';
import 'onboarding_scaffold.dart';
import 'runtime_choice.dart';

/// First-run Android entry: automatically scans installed Droidspaces
/// containers (after Root is granted) and installs + connects the patched DSH
/// in the selected container with one tap.
///
/// This replaces the old proot/runtime choice as the primary Android path; the
/// original on-device runtime and remote hosts stay reachable as secondary
/// actions.
class DroidspacesSetupPage extends ConsumerStatefulWidget {
  const DroidspacesSetupPage({
    super.key,
    required this.onDone,
    this.onRemote,
    this.onLegacy,
    this.onSkip,
    this.channel = const DroidspacesChannel(),
    this.port = 3080,
    this.sshPort = 8022,
  });

  /// Called after the patched DSH is installed, the loopback SSH host is saved
  /// and selected as the active host.
  final VoidCallback onDone;

  /// Fall back to a remote host.
  final VoidCallback? onRemote;

  /// Fall back to the original on-device runtime choice.
  final VoidCallback? onLegacy;

  /// Leave setup without installing anything; the app opens with no engine so
  /// Settings stays reachable.
  final VoidCallback? onSkip;

  final DroidspacesChannel channel;
  final int port;
  final int sshPort;

  @override
  ConsumerState<DroidspacesSetupPage> createState() => _DroidspacesSetupPageState();
}

class _DroidspacesSetupPageState extends ConsumerState<DroidspacesSetupPage> {
  bool _busy = false;
  bool? _root;
  String? _statusLine;
  String? _error;
  List<DroidspacesContainer> _containers = const [];
  String? _selected;
  String _log = '';
  bool _desktopEntry = true;
  bool _phoneBridge = true;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) unawaited(_refreshAll());
    });
  }

  String _errorText(Object error) => error is PlatformException ? (error.message ?? error.code) : error.toString();

  void _notify(String text) {
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(text)));
  }

  void _appendLog(String label, String body) {
    final text = body.trim();
    final entry = text.isEmpty ? '▶ $label' : '▶ $label\n$text';
    final next = _log.isEmpty ? entry : '$_log\n\n$entry';
    _log = next.length > 12000 ? next.substring(next.length - 12000) : next;
  }

  String _engineLabel(L10n l10n, String engine) => switch (engine) {
    'yes' => l10n.droidspacesEngineYes,
    'partial' => l10n.droidspacesEnginePartial,
    'unknown' => l10n.droidspacesEngineUnknown,
    _ => l10n.droidspacesEngineNo,
  };

  String _output(DroidspacesResult result) =>
      result.output.isEmpty ? '[退出码 ${result.code}]' : '${result.output}\n[退出码 ${result.code}]';

  String? _pickSelected(List<DroidspacesContainer> containers) {
    if (_selected != null && containers.any((item) => item.name == _selected)) return _selected;
    for (final item in containers) {
      if (item.selected) return item.name;
    }
    return containers.isEmpty ? null : containers.first.name;
  }

  Future<void> _refreshAll() async {
    if (_busy) return;
    final l10n = context.l10n;
    if (defaultTargetPlatform != TargetPlatform.android) {
      setState(() {
        _statusLine = l10n.droidspacesPlatformUnsupported;
        _error = l10n.droidspacesPlatformUnsupported;
      });
      return;
    }
    setState(() {
      _busy = true;
      _root = null;
      _error = null;
      _statusLine = l10n.droidspacesRootChecking;
    });
    try {
      final status = await widget.channel.status();
      if (!mounted) return;
      if (!status.root || !status.script) {
        final message = status.root ? l10n.droidspacesScriptFailed : l10n.droidspacesRootRequired;
        setState(() {
          _busy = false;
          _root = status.root && status.script;
          _containers = const [];
          _selected = null;
          _statusLine = message;
          _error = message;
        });
        if (status.error != null && status.error!.isNotEmpty) {
          _appendLog(l10n.droidspacesRoot, status.error!);
        }
        return;
      }
      setState(() => _statusLine = l10n.droidspacesScanning);
      final scan = await widget.channel.scan();
      if (!mounted) return;
      final selected = _pickSelected(scan.containers);
      setState(() {
        _busy = false;
        _root = true;
        _containers = scan.containers;
        _selected = selected;
        _statusLine = scan.ok ? l10n.droidspacesScanSummary(scan.containers.length) : l10n.droidspacesFailed(scan.code);
        _error = scan.ok
            ? (scan.containers.isEmpty ? '${l10n.droidspacesEmpty}\n${l10n.droidspacesEmptyHint}' : null)
            : '${l10n.droidspacesFailed(scan.code)}\n${scan.output}'.trim();
      });
      if (scan.output.isNotEmpty) _appendLog(l10n.droidspacesContainersTitle, scan.output);
    } catch (error) {
      if (!mounted) return;
      final message = _errorText(error);
      setState(() {
        _busy = false;
        _root = false;
        _statusLine = message;
        _error = message;
      });
      _appendLog(l10n.droidspacesRefresh, message);
    }
  }

  String _randomPassword() {
    const chars = 'ABCDEFGHJKLMNPQRSTUVWXYZabcdefghijkmnopqrstuvwxyz23456789';
    final random = Random.secure();
    return List.generate(20, (_) => chars[random.nextInt(chars.length)]).join();
  }

  DroidspacesContainer? _containerNamed(String name) {
    for (final container in _containers) {
      if (container.name == name) return container;
    }
    return null;
  }

  bool _canConnectDirectly(DroidspacesContainer? container) =>
      container != null && container.engine == 'yes' && container.netMode == 'host';

  Future<void> _installAndConnect({bool reinstall = false}) async {
    if (_busy) return;
    final l10n = context.l10n;
    final name = _selected;
    if (name == null) {
      _notify(l10n.droidspacesSelectFirst);
      return;
    }
    final selectedContainer = _containerNamed(name);
    final direct = !reinstall && _canConnectDirectly(selectedContainer);
    setState(() {
      _busy = true;
      _error = null;
      _statusLine = reinstall
          ? l10n.droidspacesReinstall
          : (direct ? l10n.droidspacesDirectConnect : l10n.droidspacesInstall);
    });
    try {
      if (direct) {
        _appendLog(l10n.droidspacesDirectConnect, l10n.droidspacesAlreadyInstalled);
        if (selectedContainer != null && !selectedContainer.running) {
          setState(() => _statusLine = l10n.droidspacesStart);
          final started = await widget.channel.lifecycle(
            container: name,
            action: 'start',
            port: widget.port,
            sshPort: widget.sshPort,
          );
          if (!mounted) return;
          _appendLog(l10n.droidspacesStart, _output(started));
          if (!started.ok) {
            final message = l10n.droidspacesFailed(started.code);
            setState(() {
              _busy = false;
              _statusLine = message;
              _error = message;
            });
            return;
          }
        }
      } else {
        final result = await widget.channel.install(
          container: name,
          dryRun: false,
          hostNet: true,
          port: widget.port,
          sshPort: widget.sshPort,
          desktop: _desktopEntry,
          phone: _phoneBridge,
        );
        if (!mounted) return;
        _appendLog(
          '${reinstall ? l10n.droidspacesReinstall : l10n.droidspacesInstall} · $name',
          _output(result),
        );
        if (!result.ok) {
          final message = l10n.droidspacesFailed(result.code);
          setState(() {
            _busy = false;
            _statusLine = message;
            _error = message;
          });
          return;
        }
      }
      setState(() => _statusLine = l10n.droidspacesToken);
      final tokenResult = await widget.channel.token(container: name, port: widget.port, sshPort: widget.sshPort);
      if (!mounted) return;
      final tokenValue = tokenResult.token;
      final tokenOutput = tokenResult.output;
      if (tokenOutput.isNotEmpty) {
        final safe = tokenOutput
            .split('\n')
            .where((line) => !line.contains('token=') && !line.startsWith('DSH 登录令牌:'))
            .join('\n');
        if (safe.trim().isNotEmpty) _appendLog(l10n.droidspacesToken, safe);
      }
      if (tokenValue == null) {
        final message = l10n.droidspacesTokenRequired;
        setState(() {
          _busy = false;
          _statusLine = message;
          _error = message;
        });
        return;
      }

      setState(() => _statusLine = l10n.droidspacesAddHost);
      final password = _randomPassword();
      final setup = await widget.channel.setupSsh(container: name, sshPort: widget.sshPort, password: password);
      if (!mounted) return;
      if (!setup.ok) {
        final log = setup.output.toLowerCase();
        final message = log.contains('sshd') || log.contains('openssh')
            ? l10n.droidspacesSshFailed
            : l10n.droidspacesPasswordFailed;
        _appendLog(l10n.droidspacesAddHost, _output(setup));
        setState(() {
          _busy = false;
          _statusLine = message;
          _error = message;
        });
        return;
      }

      final hostName = 'Droidspaces · $name';
      SshHostConfig? existing;
      for (final host in ref.read(hostsProvider).ssh) {
        if (host.name == hostName) {
          existing = host;
          break;
        }
      }
      final config = SshHostConfig(
        id: existing?.id ?? SshHostConfig.newId(),
        name: hostName,
        host: '127.0.0.1',
        port: widget.sshPort,
        user: 'root',
        auth: SshAuthMethod.password,
        dshMode: SshDshMode.attachOnly,
        remotePort: widget.port,
        droidspacesContainer: name,
      );
      final saved = await ref
          .read(hostsProvider.notifier)
          .saveSsh(config, secrets: SshSecrets(password: password, attachToken: tokenValue));
      if (!mounted) return;
      if (!saved) {
        final message = l10n.droidspacesHostSaveFailed;
        setState(() {
          _busy = false;
          _statusLine = message;
          _error = message;
        });
        return;
      }
      ref.read(activeHostProvider.notifier).select(HostRef.ssh(config.id));
      // The engine now lives in the container; don't also boot the bundled
      // PRoot runtime on every launch and waste memory/battery.
      await ref.read(settingsProvider.notifier).setAutoStartLocal(false);
      if (!mounted) return;
      final done = l10n.droidspacesAddHostDone(hostName, widget.sshPort);
      _appendLog(l10n.droidspacesAddHost, done);
      setState(() {
        _busy = false;
        _statusLine = done;
        _error = null;
      });
      widget.onDone();
    } catch (error) {
      if (!mounted) return;
      final message = _errorText(error);
      setState(() {
        _busy = false;
        _statusLine = message;
        _error = message;
      });
      _appendLog(l10n.droidspacesOneTap, message);
    }
  }

  @override
  Widget build(BuildContext context) {
    final l10n = context.l10n;
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final colors = DshColors.of(context);
    final selected = _selected;
    final rootDenied = _root == false;
    final scanning = _busy && _containers.isEmpty && _error == null;

    return OnboardingScaffold(
      children: [
        const SizedBox(height: 8),
        OnboardingHeader(
          icon: AppIcons.command,
          title: l10n.droidspacesTitle,
          message: l10n.droidspacesSubtitle,
        ),
        const SizedBox(height: 20),
        DecoratedBox(
          decoration: ShapeDecoration(
            color: scheme.surfaceContainerHighest.withValues(alpha: 0.45),
            shape: Squircle.border(AppShape.md),
          ),
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 12),
            child: Row(
              children: [
                if (_busy)
                  const SizedBox.square(dimension: 18, child: CircularProgressIndicator(strokeWidth: 2))
                else
                  Icon(
                    rootDenied ? AppIcons.warning : (_containers.isEmpty ? AppIcons.info : AppIcons.success),
                    size: 20,
                    color: rootDenied ? colors.danger : scheme.primary,
                  ),
                const SizedBox(width: 10),
                Expanded(
                  child: Text(
                    _statusLine ?? l10n.droidspacesRootChecking,
                    key: const ValueKey('droidspaces-status-line'),
                    style: theme.textTheme.bodyMedium,
                  ),
                ),
                const SizedBox(width: 8),
                IconButton(
                  key: const ValueKey('droidspaces-refresh-onboarding'),
                  tooltip: l10n.droidspacesRefresh,
                  onPressed: _busy ? null : () => unawaited(_refreshAll()),
                  icon: const Icon(AppIcons.refresh, size: 20),
                ),
              ],
            ),
          ),
        ),
        const SizedBox(height: 16),
        if (scanning)
          Padding(
            padding: const EdgeInsets.symmetric(vertical: 28),
            child: Column(
              children: [
                const SizedBox.square(dimension: 28, child: CircularProgressIndicator(strokeWidth: 2.5)),
                const SizedBox(height: 14),
                Text(l10n.droidspacesScanning, style: theme.textTheme.bodyMedium),
              ],
            ),
          )
        else if (_containers.isNotEmpty) ...[
          Text(l10n.droidspacesContainersTitle, style: theme.textTheme.titleSmall),
          const SizedBox(height: 10),
          for (final container in _containers) ...[
            RuntimeOptionCard(
              key: ValueKey('droidspaces-onboarding-container-${container.name}'),
              icon: AppIcons.command,
              title: container.name,
              detail: [
                'net=${container.netMode}',
                container.running ? l10n.droidspacesRunning : l10n.droidspacesStopped,
                _engineLabel(l10n, container.engine),
              ].join(' · '),
              selected: container.name == selected,
              onTap: _busy
                  ? null
                  : () => setState(() {
                      _selected = container.name;
                      _error = null;
                    }),
            ),
            const SizedBox(height: RuntimeOptionCard.gap),
          ],
          const SizedBox(height: 6),
          SwitchListTile.adaptive(
            key: const ValueKey('droidspaces-desktop-entry'),
            contentPadding: const EdgeInsets.symmetric(horizontal: 4),
            title: Text(l10n.droidspacesDesktopEntry, style: theme.textTheme.bodyMedium),
            subtitle: Text(l10n.droidspacesDesktopEntryHint, style: theme.textTheme.bodySmall),
            value: _desktopEntry,
            onChanged: _busy ? null : (value) => setState(() => _desktopEntry = value),
          ),
          SwitchListTile.adaptive(
            key: const ValueKey('droidspaces-phone-bridge'),
            contentPadding: const EdgeInsets.symmetric(horizontal: 4),
            title: Text(l10n.droidspacesPhoneBridge, style: theme.textTheme.bodyMedium),
            subtitle: Text(l10n.droidspacesPhoneBridgeHint, style: theme.textTheme.bodySmall),
            value: _phoneBridge,
            onChanged: _busy ? null : (value) => setState(() => _phoneBridge = value),
          ),
          const SizedBox(height: 6),
          FilledButton(
            key: const ValueKey('droidspaces-one-tap'),
            onPressed: _busy || selected == null ? null : () => unawaited(_installAndConnect()),
            child: Text(
              _busy
                  ? (_statusLine ?? l10n.droidspacesBusy)
                  : (_canConnectDirectly(_containerNamed(selected ?? ''))
                        ? l10n.droidspacesDirectConnect
                        : l10n.droidspacesOneTap),
            ),
          ),
          const SizedBox(height: 8),
          Text(
            _canConnectDirectly(_containerNamed(selected ?? ''))
                ? l10n.droidspacesAlreadyInstalled
                : l10n.droidspacesOneTapHint,
            textAlign: TextAlign.center,
            style: theme.textTheme.bodySmall?.copyWith(color: scheme.onSurfaceVariant),
          ),
          if (_canConnectDirectly(_containerNamed(selected ?? ''))) ...[
            const SizedBox(height: 8),
            OutlinedButton(
              key: const ValueKey('droidspaces-reinstall'),
              onPressed: _busy ? null : () => unawaited(_installAndConnect(reinstall: true)),
              child: Text(l10n.droidspacesReinstall),
            ),
            const SizedBox(height: 6),
            Text(
              l10n.droidspacesReinstallHint,
              textAlign: TextAlign.center,
              style: theme.textTheme.bodySmall?.copyWith(color: scheme.onSurfaceVariant),
            ),
          ],
        ] else if (_error != null) ...[
          Padding(
            padding: const EdgeInsets.symmetric(vertical: 12),
            child: Text(
              _error!,
              key: const ValueKey('droidspaces-error'),
              style: theme.textTheme.bodyMedium?.copyWith(color: colors.danger),
            ),
          ),
        ],
        if (_log.trim().isNotEmpty && _error != null) ...[
          const SizedBox(height: 10),
          Container(
            constraints: const BoxConstraints(maxHeight: 150),
            padding: const EdgeInsets.all(12),
            decoration: ShapeDecoration(
              color: scheme.surfaceContainerHighest.withValues(alpha: 0.35),
              shape: Squircle.border(AppShape.sm),
            ),
            child: SingleChildScrollView(
              child: SelectableText(
                _log,
                style: theme.textTheme.bodySmall?.copyWith(fontFamily: 'monospace'),
              ),
            ),
          ),
        ],
        const Spacer(),
        const SizedBox(height: 18),
        Wrap(
          alignment: WrapAlignment.center,
          spacing: 8,
          runSpacing: 4,
          children: [
            if (widget.onLegacy != null)
              TextButton(
                key: const ValueKey('droidspaces-use-legacy'),
                onPressed: _busy ? null : widget.onLegacy,
                child: Text(l10n.droidspacesUseLegacy),
              ),
            if (widget.onRemote != null)
              TextButton(
                key: const ValueKey('droidspaces-use-remote'),
                onPressed: _busy ? null : widget.onRemote,
                child: Text(l10n.droidspacesUseRemote),
              ),
            if (widget.onSkip != null)
              TextButton(
                key: const ValueKey('droidspaces-skip'),
                onPressed: _busy ? null : widget.onSkip,
                child: Text(l10n.droidspacesSkipSetup),
              ),
          ],
        ),
      ],
    );
  }
}