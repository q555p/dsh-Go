import 'package:flutter/services.dart';

/// Client for the Android `dsh/droidspaces` channel.
///
/// The channel reuses an installed Droidspaces container instead of creating
/// one: scan containers, pick one, side-load the bundled patched DSH engine
/// and optionally register it as an SSH "only connect" host.
class DroidspacesChannel {
  const DroidspacesChannel([this.channel = const MethodChannel('dsh/droidspaces')]);

  final MethodChannel channel;

  Future<DroidspacesStatus> status() async => DroidspacesStatus.fromMap(await _call('status'));

  Future<DroidspacesScan> scan() async => DroidspacesScan.fromMap(await _call('scan'));

  Future<DroidspacesResult> install({
    required String container,
    required bool dryRun,
    required bool hostNet,
    required int port,
    required int sshPort,
    bool desktop = true,
    bool phone = true,
  }) async => DroidspacesResult.fromMap(
    await _call('install', {
      'container': container,
      'dryRun': dryRun,
      'hostNet': hostNet,
      'port': port,
      'sshPort': sshPort,
      'desktop': desktop,
      'phone': phone,
    }),
  );

  Future<DroidspacesResult> enableSsh({required String container, required int sshPort}) async =>
      DroidspacesResult.fromMap(await _call('enableSsh', {'container': container, 'sshPort': sshPort}));

  Future<DroidspacesResult> setupSsh({
    required String container,
    required int sshPort,
    required String password,
  }) async => DroidspacesResult.fromMap(
    await _call('setupSsh', {'container': container, 'sshPort': sshPort, 'password': password}),
  );

  Future<DroidspacesToken> token({required String container, required int port, required int sshPort}) async =>
      DroidspacesToken.fromMap(await _call('token', {'container': container, 'port': port, 'sshPort': sshPort}));

  Future<DroidspacesResult> detail({required String container, required int port, required int sshPort}) async =>
      DroidspacesResult.fromMap(await _call('detail', {'container': container, 'port': port, 'sshPort': sshPort}));

  Future<DroidspacesResult> lifecycle({
    required String container,
    required String action,
    required int port,
    required int sshPort,
  }) async => DroidspacesResult.fromMap(
    await _call('lifecycle', {'container': container, 'action': action, 'port': port, 'sshPort': sshPort}),
  );

  Future<Map<Object?, Object?>> _call(String method, [Map<String, Object?>? args]) async {
    final raw = await channel.invokeMethod<Object?>(method, args);
    return raw is Map ? raw : const {};
  }
}

String _text(Object? value) => value is String ? value : '';

int _number(Object? value, [int fallback = 0]) => value is num ? value.toInt() : fallback;

class DroidspacesStatus {
  const DroidspacesStatus({required this.root, required this.script, this.error});

  factory DroidspacesStatus.fromMap(Map<Object?, Object?> map) => DroidspacesStatus(
    root: map['root'] == true,
    script: map['script'] == true,
    error: map['error'] is String ? map['error'] as String : null,
  );

  final bool root;
  final bool script;
  final String? error;
}

class DroidspacesContainer {
  const DroidspacesContainer({
    required this.name,
    required this.netMode,
    required this.running,
    required this.engine,
    required this.config,
    this.selected = false,
  });

  factory DroidspacesContainer.fromMap(Map<Object?, Object?> map) => DroidspacesContainer(
    name: _text(map['name']),
    netMode: _text(map['netMode']),
    running: map['running'] == true,
    engine: _text(map['engine']),
    config: _text(map['config']),
    selected: map['selected'] == true,
  );

  final String name;
  final String netMode;
  final bool running;

  /// `yes`, `partial`, `no` or `unknown`.
  final String engine;
  final String config;
  final bool selected;
}

class DroidspacesResult {
  const DroidspacesResult({required this.code, required this.out, required this.err});

  factory DroidspacesResult.fromMap(Map<Object?, Object?> map) =>
      DroidspacesResult(code: _number(map['code'], -1), out: _text(map['out']), err: _text(map['err']));

  final int code;
  final String out;
  final String err;

  bool get ok => code == 0;

  String get output => [out.trim(), err.trim()].where((part) => part.isNotEmpty).join('\n');
}

class DroidspacesScan {
  const DroidspacesScan({required this.code, required this.out, required this.err, required this.containers});

  factory DroidspacesScan.fromMap(Map<Object?, Object?> map) {
    final raw = map['containers'];
    final containers = <DroidspacesContainer>[];
    if (raw is List) {
      for (final item in raw) {
        if (item is Map) containers.add(DroidspacesContainer.fromMap(item));
      }
    }
    return DroidspacesScan(
      code: _number(map['code'], -1),
      out: _text(map['out']),
      err: _text(map['err']),
      containers: containers,
    );
  }

  final int code;
  final String out;
  final String err;
  final List<DroidspacesContainer> containers;

  bool get ok => code == 0;

  String get output => [out.trim(), err.trim()].where((part) => part.isNotEmpty).join('\n');
}

class DroidspacesToken {
  const DroidspacesToken({required this.code, required this.out, required this.err, this.token, this.link});

  factory DroidspacesToken.fromMap(Map<Object?, Object?> map) => DroidspacesToken(
    code: _number(map['code'], -1),
    out: _text(map['out']),
    err: _text(map['err']),
    token: map['token'] is String && (map['token'] as String).isNotEmpty ? map['token'] as String : null,
    link: map['link'] is String && (map['link'] as String).isNotEmpty ? map['link'] as String : null,
  );

  final int code;
  final String out;
  final String err;
  final String? token;
  final String? link;

  bool get ok => code == 0;

  String get output => [out.trim(), err.trim()].where((part) => part.isNotEmpty).join('\n');
}