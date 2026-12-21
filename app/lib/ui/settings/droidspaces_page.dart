import 'dart:async';
import 'dart:math';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../droidspaces/droidspaces_channel.dart';
import '../../l10n/l10n.dart';
import '../../state/hosts_state.dart';
import '../common/status_chip.dart';
import '../providers/provider_widgets.dart';
import '../shell/page_frame.dart';
import '../theme/app_icons.dart';
import '../theme/theme.dart';
import 'settings_widgets.dart';

/// The row in 设置 · 能力 that opens [DroidspacesPage] (Android only).
class DroidspacesTile extends ConsumerWidget {
  const DroidspacesTile({super.key, this.tint = 0});
  final int tint;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final l10n = context.l10n;
    return SettingsTile(
      key: const ValueKey('settings-droidspaces'),
      spot: SettingsIndex.entry(SettingsPageId.droidspaces),
      icon: AppIcons.command,
      tint: tint,
      title: l10n.droidspacesTitle,
      subtitle: l10n.droidspacesEntryHint,
      onTap: () => Navigator.of(context).push(MaterialPageRoute<void>(builder: (_) => const DroidspacesPage())),
    );
  }
}

String _engineLabel(L10n l10n, String engine) => switch (engine) {
  'yes' => l10n.droidspacesEngineYes,
  'partial' => l10n.droidspacesEnginePartial,
  'unknown' => l10n.droidspacesEngineUnknown,
  _ => l10n.droidspacesEngineNo,
};

class DroidspacesPage extends ConsumerStatefulWidget {
  const DroidspacesPage({super.key, this.channel = const DroidspacesChannel()});

  final DroidspacesChannel channel;

  @override
  ConsumerState<DroidspacesPage> createState() => _DroidspacesPageState();
}

class _DroidspacesPageState extends ConsumerState<DroidspacesPage> {
  final _port = TextEditingController(text: '3080');
  final _sshPort = TextEditingController(text: '8022');

  bool _hostNet = true;
  bool _desktopEntry = true;
  bool _phoneBridge = true;
  bool _busy = false;
  bool? _root;
  bool _scriptOk = false;
  String? _statusLine;
  List<DroidspacesContainer> _containers = const [];
  String? _selected;
  DroidspacesToken? _token;
  String _log = '';

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) unawaited(_refreshAll());
    });
  }

  @override
  void dispose() {
    _port.dispose();
    _sshPort.dispose();
    super.dispose();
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
    setState(() => _log = next.length > 12000 ? next.substring(next.length - 12000) : next);
  }

  String _resultText(DroidspacesResult result) {
    final output = result.output;
    return output.isEmpty ? '[退出码 ${result.code}]' : '$output\n[退出码 ${result.code}]';
  }

  int? _parsePort(TextEditingController controller) {
    final value = int.tryParse(controller.text.trim());
    if (value == null || value < 1 || value > 65535) return null;
    return value;
  }

  Future<void> _refreshAll() async {
    if (_busy) return;
    final l10n = context.l10n;
    if (defaultTargetPlatform != TargetPlatform.android) {
      setState(() => _statusLine = l10n.droidspacesPlatformUnsupported);
      return;
    }
    setState(() {
      _busy = true;
      _root = null;
      _statusLine = l10n.droidspacesRootChecking;
    });
    try {
      final status = await widget.channel.status();
      if (!mounted) return;
      _scriptOk = status.script;
      if (!status.root || !status.script) {
        setState(() {
          _busy = false;
          _root = status.root && status.script;
          _containers = const [];
          _selected = null;
          _token = null;
          _statusLine = status.root ? l10n.droidspacesScriptFailed : l10n.droidspacesRootRequired;
        });
        if (status.error != null && status.error!.isNotEmpty) {
          _appendLog(l10n.droidspacesRoot, status.error!);
        }
        return;
      }
      final scan = await widget.channel.scan();
      if (!mounted) return;
      var selected = _selected;
      if (!scan.containers.any((item) => item.name == selected)) {
        selected = null;
        for (final item in scan.containers) {
          if (item.selected) {
            selected = item.name;
            break;
          }
        }
        selected ??= scan.containers.isEmpty ? null : scan.containers.first.name;
      }
      setState(() {
        _busy = false;
        _root = true;
        _containers = scan.containers;
        _selected = selected;
        _statusLine = scan.ok ? l10n.droidspacesScanSummary(scan.containers.length) : l10n.droidspacesFailed(scan.code);
      });
      if (scan.output.isNotEmpty) _appendLog(l10n.droidspacesContainersTitle, scan.output);
    } catch (error) {
      if (!mounted) return;
      setState(() {
        _busy = false;
        _root = false;
        _statusLine = _errorText(error);
      });
      _appendLog(l10n.droidspacesRefresh, _errorText(error));
    }
  }

  Future<void> _scan() async {
    if (_busy) return;
    final l10n = context.l10n;
    setState(() {
      _busy = true;
      _statusLine = l10n.droidspacesScanning;
    });
    try {
      final scan = await widget.channel.scan();
      if (!mounted) return;
      var selected = _selected;
      if (!scan.containers.any((item) => item.name == selected)) {
        selected = null;
        for (final item in scan.containers) {
          if (item.selected) {
            selected = item.name;
            break;
          }
        }
        selected ??= scan.containers.isEmpty ? null : scan.containers.first.name;
      }
      setState(() {
        _busy = false;
        _containers = scan.containers;
        _selected = selected;
        _statusLine = scan.ok ? l10n.droidspacesScanSummary(scan.containers.length) : l10n.droidspacesFailed(scan.code);
      });
      if (scan.output.isNotEmpty) _appendLog(l10n.droidspacesScanning, scan.output);
    } catch (error) {
      if (!mounted) return;
      setState(() {
        _busy = false;
        _statusLine = _errorText(error);
      });
      _appendLog(l10n.droidspacesScanning, _errorText(error));
    }
  }

  Future<void> _install({required bool dryRun}) async {
    if (_busy) return;
    final l10n = context.l10n;
    final name = _selected;
    if (name == null) {
      _notify(l10n.droidspacesSelectFirst);
      return;
    }
    final port = _parsePort(_port);
    final sshPort = _parsePort(_sshPort);
    if (port == null || sshPort == null) {
      _notify(l10n.droidspacesInvalidPort);
      return;
    }
    setState(() {
      _busy = true;
      _statusLine = dryRun ? l10n.droidspacesPreview : l10n.droidspacesInstall;
    });
    try {
      final result = await widget.channel.install(
        container: name,
        dryRun: dryRun,
        hostNet: _hostNet,
        port: port,
        sshPort: sshPort,
        desktop: _desktopEntry,
        phone: _phoneBridge,
      );
      if (!mounted) return;
      _appendLog(
        '${dryRun ? l10n.droidspacesPreview : l10n.droidspacesInstall} · $name',
        _resultText(result),
      );
      setState(() {
        _busy = false;
        _statusLine = result.ok
            ? (dryRun ? l10n.droidspacesPreviewDone : l10n.droidspacesInstallDone)
            : l10n.droidspacesFailed(result.code);
      });
      if (!result.ok) {
        _notify(l10n.droidspacesFailed(result.code));
        return;
      }
      _notify(dryRun ? l10n.droidspacesPreviewDone : l10n.droidspacesInstallDone);
      if (dryRun) return;
      await _scan();
      await Future<void>.delayed(const Duration(milliseconds: 2600));
      if (mounted && _selected == name) await _fetchToken(silent: true);
    } catch (error) {
      if (!mounted) return;
      setState(() {
        _busy = false;
        _statusLine = _errorText(error);
      });
      _appendLog(l10n.droidspacesInstall, _errorText(error));
      _notify(_errorText(error));
    }
  }

  Future<void> _fetchToken({bool silent = false}) async {
    if (_busy) return;
    final l10n = context.l10n;
    final name = _selected;
    if (name == null) {
      if (!silent) _notify(l10n.droidspacesSelectFirst);
      return;
    }
    final port = _parsePort(_port) ?? 3080;
    final sshPort = _parsePort(_sshPort) ?? 8022;
    setState(() {
      _busy = true;
      _statusLine = l10n.droidspacesToken;
    });
    try {
      final result = await widget.channel.token(container: name, port: port, sshPort: sshPort);
      if (!mounted) return;
      final token = result.token;
      setState(() {
        _busy = false;
        if (token != null) _token = result;
        _statusLine = token == null
            ? (silent ? l10n.droidspacesTokenHint : l10n.droidspacesFailed(result.code))
            : l10n.droidspacesToken;
      });
      if (result.output.isNotEmpty) {
        // The token itself is not logged; only the script's non-secret lines are kept in the UI log.
        final safe = result.output.split('\n').where((line) => !line.contains('token=') && !line.startsWith('DSH 登录令牌:')).join('\n');
        if (safe.trim().isNotEmpty) _appendLog(l10n.droidspacesToken, safe);
      }
      if (token == null && !silent) _notify(l10n.droidspacesFailed(result.code));
    } catch (error) {
      if (!mounted) return;
      setState(() {
        _busy = false;
        _statusLine = _errorText(error);
      });
      if (!silent) _notify(_errorText(error));
    }
  }

  String _randomPassword() {
    const chars = 'ABCDEFGHJKLMNPQRSTUVWXYZabcdefghijkmnopqrstuvwxyz23456789';
    final random = Random.secure();
    return List.generate(20, (_) => chars[random.nextInt(chars.length)]).join();
  }

  Future<void> _addSshHost() async {
    if (_busy) return;
    final l10n = context.l10n;
    final name = _selected;
    if (name == null) {
      _notify(l10n.droidspacesSelectFirst);
      return;
    }
    final port = _parsePort(_port);
    final sshPort = _parsePort(_sshPort);
    if (port == null || sshPort == null) {
      _notify(l10n.droidspacesInvalidPort);
      return;
    }
    var token = _token;
    if (token?.token == null) {
      await _fetchToken(silent: true);
      if (!mounted) return;
      token = _token;
    }
    final tokenValue = token?.token;
    if (tokenValue == null) {
      _notify(l10n.droidspacesTokenRequired);
      return;
    }
    final password = _randomPassword();
    setState(() {
      _busy = true;
      _statusLine = l10n.droidspacesAddHost;
    });
    try {
      final setup = await widget.channel.setupSsh(container: name, sshPort: sshPort, password: password);
      if (!mounted) return;
      if (!setup.ok) {
        final log = setup.output.toLowerCase();
        final message = log.contains('sshd') || log.contains('openssh')
            ? l10n.droidspacesSshFailed
            : l10n.droidspacesPasswordFailed;
        setState(() {
          _busy = false;
          _statusLine = message;
        });
        _appendLog(l10n.droidspacesAddHost, _resultText(setup));
        _notify(message);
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
        port: sshPort,
        user: 'root',
        auth: SshAuthMethod.password,
        dshMode: SshDshMode.attachOnly,
        remotePort: port,
        droidspacesContainer: name,
      );
      final saved = await ref.read(hostsProvider.notifier).saveSsh(
        config,
        secrets: SshSecrets(password: password, attachToken: tokenValue),
      );
      if (!mounted) return;
      final done = l10n.droidspacesAddHostDone(hostName, sshPort);
      setState(() {
        _busy = false;
        _statusLine = saved ? done : l10n.droidspacesHostSaveFailed;
      });
      _appendLog(l10n.droidspacesAddHost, saved ? done : l10n.droidspacesHostSaveFailed);
      _notify(saved ? done : l10n.droidspacesHostSaveFailed);
    } catch (error) {
      if (!mounted) return;
      setState(() {
        _busy = false;
        _statusLine = _errorText(error);
      });
      _appendLog(l10n.droidspacesAddHost, _errorText(error));
      _notify(_errorText(error));
    }
  }

  Future<void> _runSimple(String label, Future<DroidspacesResult> Function() action, {bool rescan = false}) async {
    if (_busy) return;
    final l10n = context.l10n;
    final name = _selected;
    if (name == null) {
      _notify(l10n.droidspacesSelectFirst);
      return;
    }
    setState(() {
      _busy = true;
      _statusLine = label;
    });
    try {
      final result = await action();
      if (!mounted) return;
      _appendLog('$label · $name', _resultText(result));
      setState(() {
        _busy = false;
        _statusLine = result.ok ? l10n.droidspacesActionDone(label) : l10n.droidspacesFailed(result.code);
      });
      if (!result.ok) _notify(l10n.droidspacesFailed(result.code));
      if (rescan && result.ok) await _scan();
    } catch (error) {
      if (!mounted) return;
      setState(() {
        _busy = false;
        _statusLine = _errorText(error);
      });
      _appendLog(label, _errorText(error));
      _notify(_errorText(error));
    }
  }

  Future<void> _lifecycle(String action, String label) {
    final name = _selected;
    final port = _parsePort(_port) ?? 3080;
    final sshPort = _parsePort(_sshPort) ?? 8022;
    return _runSimple(
      label,
      () => widget.channel.lifecycle(container: name!, action: action, port: port, sshPort: sshPort),
      rescan: true,
    );
  }

  Future<void> _copyLog() async {
    final l10n = context.l10n;
    if (_log.trim().isEmpty) {
      _notify(l10n.droidspacesCopyEmpty);
      return;
    }
    await Clipboard.setData(ClipboardData(text: _log));
    _notify(l10n.droidspacesLogCopied);
  }

  Future<void> _copyToken() async {
    if (_busy) return;
    final l10n = context.l10n;
    if (_token?.token == null) await _fetchToken(silent: false);
    if (!mounted) return;
    final token = _token?.token;
    if (token == null) return;
    await Clipboard.setData(ClipboardData(text: token));
    _notify(l10n.droidspacesTokenCopied);
  }

  Widget _portField({
    required Key key,
    required TextEditingController controller,
    required String label,
    required String helper,
    required String hint,
  }) => FormFieldBlock(
    label: label,
    helper: helper,
    child: TextField(
      key: key,
      controller: controller,
      enabled: !_busy,
      keyboardType: TextInputType.number,
      decoration: InputDecoration(hintText: hint),
    ),
  );

  List<Widget> _buildPage(BuildContext context) {
    final l10n = context.l10n;
    final theme = Theme.of(context);
    final colors = DshColors.of(context);
    final (rootTone, rootLabel) = switch ((_root, _scriptOk)) {
      (null, _) => (StatusTone.busy, l10n.droidspacesRootChecking),
      (true, true) => (StatusTone.ok, l10n.droidspacesRootOk),
      (true, false) => (StatusTone.error, l10n.droidspacesScriptFailed),
      _ => (StatusTone.error, l10n.droidspacesRootDenied),
    };
    final selected = _selected;
    final token = _token?.token;
    DroidspacesContainer? selectedContainer;
    for (final container in _containers) {
      if (container.name == selected) {
        selectedContainer = container;
        break;
      }
    }
    final engineInstalled = selectedContainer?.engine == 'yes';

    return [
      SettingsSection(
        title: l10n.droidspacesEnvTitle,
        footer: Text(l10n.droidspacesEnvFooter),
        children: [
          SettingsTile(
            title: l10n.droidspacesRoot,
            value: StatusChip(tone: rootTone, label: rootLabel),
            chevron: false,
          ),
          SettingsTile(
            key: const ValueKey('droidspaces-refresh'),
            title: l10n.droidspacesRefresh,
            subtitle: _statusLine,
            icon: AppIcons.refresh,
            tinted: false,
            onTap: _busy ? null : () => unawaited(_refreshAll()),
          ),
        ],
      ),
      SettingsSection(
        title: l10n.droidspacesContainersTitle,
        footer: Text(l10n.droidspacesContainersFooter),
        children: [
          if (_busy && _containers.isEmpty)
            SettingsTile(title: l10n.droidspacesScanning, chevron: false)
          else if (_containers.isEmpty)
            SettingsTile(title: l10n.droidspacesEmpty, subtitle: l10n.droidspacesEmptyHint, chevron: false)
          else
            for (final container in _containers)
              SettingsTile(
                key: ValueKey('droidspaces-container-${container.name}'),
                title: container.name,
                subtitle: [
                  'net=${container.netMode}',
                  container.running ? l10n.droidspacesRunning : l10n.droidspacesStopped,
                  _engineLabel(l10n, container.engine),
                ].join(' · '),
                trailing: Icon(
                  container.name == selected ? AppIcons.radioOn : AppIcons.radioOff,
                  size: 24,
                ),
                titleMaxLines: 1,
                onTap: _busy
                    ? null
                    : () => setState(() {
                        _selected = container.name;
                        _token = null;
                        _statusLine = container.name;
                      }),
              ),
        ],
      ),
      if (selected != null) ...[
        SettingsSection(
          title: l10n.droidspacesInstallTitle,
          footer: Text(l10n.droidspacesInstallFooter),
          children: [
            FormFieldGroup(
              children: [
                _portField(
                  key: const ValueKey('droidspaces-port'),
                  controller: _port,
                  label: l10n.droidspacesPortLabel,
                  helper: l10n.droidspacesPortHint,
                  hint: '3080',
                ),
                _portField(
                  key: const ValueKey('droidspaces-ssh-port'),
                  controller: _sshPort,
                  label: l10n.droidspacesSshPortLabel,
                  helper: l10n.droidspacesSshPortHint,
                  hint: '8022',
                ),
              ],
            ),
            SettingsSwitchTile(
              key: const ValueKey('droidspaces-host-net'),
              title: l10n.droidspacesHostNet,
              subtitle: l10n.droidspacesHostNetHint,
              value: _hostNet,
              onChanged: _busy ? null : (value) => setState(() => _hostNet = value),
            ),
            SettingsSwitchTile(
              key: const ValueKey('droidspaces-desktop-entry'),
              title: l10n.droidspacesDesktopEntry,
              subtitle: l10n.droidspacesDesktopEntryHint,
              value: _desktopEntry,
              onChanged: _busy ? null : (value) => setState(() => _desktopEntry = value),
            ),
            SettingsSwitchTile(
              key: const ValueKey('droidspaces-phone-bridge'),
              title: l10n.droidspacesPhoneBridge,
              subtitle: l10n.droidspacesPhoneBridgeHint,
              value: _phoneBridge,
              onChanged: _busy ? null : (value) => setState(() => _phoneBridge = value),
            ),
            SettingsTile(
              key: const ValueKey('droidspaces-preview'),
              icon: AppIcons.command,
              tinted: false,
              title: l10n.droidspacesPreview,
              subtitle: l10n.droidspacesPreviewHint,
              onTap: _busy ? null : () => unawaited(_install(dryRun: true)),
            ),
            SettingsTile(
              key: const ValueKey('droidspaces-install'),
              icon: AppIcons.done,
              tinted: false,
              title: engineInstalled ? l10n.droidspacesReinstall : l10n.droidspacesInstall,
              subtitle: engineInstalled ? l10n.droidspacesReinstallHint : l10n.droidspacesInstallHint,
              onTap: _busy ? null : () => unawaited(_install(dryRun: false)),
            ),
          ],
        ),
        SettingsSection(
          title: l10n.droidspacesAfterTitle,
          footer: Text(l10n.droidspacesAfterFooter),
          children: [
            SettingsTile(
              key: const ValueKey('droidspaces-token'),
              title: l10n.droidspacesToken,
              subtitle: token ?? l10n.droidspacesTokenHint,
              onTap: _busy ? null : () => unawaited(_copyToken()),
            ),
            SettingsTile(
              key: const ValueKey('droidspaces-add-host'),
              title: l10n.droidspacesAddHost,
              subtitle: l10n.droidspacesAddHostHint,
              onTap: _busy ? null : () => unawaited(_addSshHost()),
            ),
            SettingsTile(
              key: const ValueKey('droidspaces-detail'),
              title: l10n.droidspacesStatus,
              subtitle: l10n.droidspacesStatusHint,
              onTap: _busy
                  ? null
                  : () => unawaited(
                      _runSimple(
                        l10n.droidspacesStatus,
                        () => widget.channel.detail(
                          container: selected,
                          port: _parsePort(_port) ?? 3080,
                          sshPort: _parsePort(_sshPort) ?? 8022,
                        ),
                      ),
                    ),
            ),
            SettingsTile(
              key: const ValueKey('droidspaces-start'),
              title: l10n.droidspacesStart,
              onTap: _busy ? null : () => unawaited(_lifecycle('start', l10n.droidspacesStart)),
            ),
            SettingsTile(
              key: const ValueKey('droidspaces-restart'),
              title: l10n.droidspacesRestart,
              onTap: _busy ? null : () => unawaited(_lifecycle('restart', l10n.droidspacesRestart)),
            ),
            SettingsTile(
              key: const ValueKey('droidspaces-stop'),
              title: l10n.droidspacesStop,
              onTap: _busy ? null : () => unawaited(_lifecycle('stop', l10n.droidspacesStop)),
            ),
          ],
        ),
      ],
      if (_log.isNotEmpty)
        SettingsSection(
          title: l10n.droidspacesLogTitle,
          children: [
            SettingsTile(
              key: const ValueKey('droidspaces-copy-log'),
              title: l10n.droidspacesCopyLog,
              icon: AppIcons.files,
              tinted: false,
              onTap: () => unawaited(_copyLog()),
            ),
            Padding(
              padding: const EdgeInsets.fromLTRB(SettingsMetrics.inset, 8, SettingsMetrics.inset, 14),
              child: ConstrainedBox(
                constraints: const BoxConstraints(maxHeight: 260),
                child: SingleChildScrollView(
                  child: SelectableText(
                    _log,
                    style: AppType.monoSmall(color: theme.colorScheme.onSurfaceVariant),
                  ),
                ),
              ),
            ),
          ],
        ),
      if (_busy)
        Padding(
          padding: const EdgeInsets.fromLTRB(24, 8, 24, 0),
          child: LinearProgressIndicator(color: theme.colorScheme.primary, backgroundColor: colors.textTertiary.withValues(alpha: 0.15)),
        ),
      const SizedBox(height: 72),
    ];
  }

  @override
  Widget build(BuildContext context) {
    final l10n = context.l10n;
    return AppPage.list(
      title: l10n.droidspacesTitle,
      subtitle: Text(l10n.droidspacesSubtitle),
      children: _buildPage(context),
    );
  }
}