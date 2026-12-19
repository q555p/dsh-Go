import 'package:dsh_app/droidspaces/droidspaces_channel.dart';
import 'package:dsh_app/remote/secret_store.dart';
import 'package:dsh_app/state/hosts_state.dart';
import 'package:dsh_app/ui/onboarding/droidspaces_setup_page.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../shell/golden_harness.dart';

class _FakeDroidspacesChannel extends DroidspacesChannel {
  int scanCalls = 0;
  final installCalls = <Map<String, Object?>>[];

  @override
  Future<DroidspacesStatus> status() async => const DroidspacesStatus(root: true, script: true);

  @override
  Future<DroidspacesScan> scan() async {
    scanCalls++;
    return const DroidspacesScan(
      code: 0,
      out: 'debian13 host true no',
      err: '',
      containers: [
        DroidspacesContainer(
          name: 'debian13',
          netMode: 'host',
          running: true,
          engine: 'no',
          config: '/data/local/Droidspaces/Containers/debian13/container.config',
        ),
      ],
    );
  }

  @override
  Future<DroidspacesResult> install({
    required String container,
    required bool dryRun,
    required bool hostNet,
    required int port,
    required int sshPort,
  }) async {
    installCalls.add({
      'container': container,
      'dryRun': dryRun,
      'hostNet': hostNet,
      'port': port,
      'sshPort': sshPort,
    });
    return const DroidspacesResult(code: 0, out: 'installed', err: '');
  }

  @override
  Future<DroidspacesToken> token({required String container, required int port, required int sshPort}) async =>
      const DroidspacesToken(code: 0, out: 'DSH 登录令牌: test-token', err: '', token: 'test-token');

  @override
  Future<DroidspacesResult> setupSsh({
    required String container,
    required int sshPort,
    required String password,
  }) async => const DroidspacesResult(code: 0, out: 'ssh ready', err: '');
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUp(() {
    SharedPreferences.setMockInitialValues({});
    final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(SystemChannels.platform, (call) async => null);
  });

  tearDown(() {
    final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(SystemChannels.platform, null);
  });

  testWidgets('首启自动扫描容器，一键安装并选中回环 SSH 主机', (tester) async {
    debugDefaultTargetPlatformOverride = TargetPlatform.android;
    try {
    usePhoneSurface(tester);
    tester.view.physicalSize = const Size(390 * 2, 1100 * 2);
    final fake = _FakeDroidspacesChannel();
    var done = 0;
    final secrets = MemorySecretStore();

    await tester.pumpWidget(
      goldenApp(
        home: DroidspacesSetupPage(channel: fake, onDone: () => done++),
        brightness: Brightness.light,
        overrides: [secretStoreProvider.overrideWithValue(secrets)],
      ),
    );
    await tester.pumpAndSettle();

    expect(fake.scanCalls, 1, reason: '页面打开后应自动扫描已安装容器');
    expect(find.text('debian13'), findsOneWidget);
    expect(find.textContaining('发现 1 个已安装容器'), findsOneWidget);

    await tester.ensureVisible(find.byKey(const ValueKey('droidspaces-one-tap')));
    await tester.tap(find.byKey(const ValueKey('droidspaces-one-tap')));
    await tester.pumpAndSettle();

    expect(fake.installCalls, hasLength(1));
    expect(fake.installCalls.single['container'], 'debian13');
    expect(fake.installCalls.single['dryRun'], false);
    expect(fake.installCalls.single['hostNet'], true);
    expect(done, 1);

    final container = ProviderScope.containerOf(tester.element(find.byType(DroidspacesSetupPage)));
    final host = container.read(hostsProvider).ssh.single;
    expect(host.name, 'Droidspaces · debian13');
    expect(host.host, '127.0.0.1');
    expect(host.port, 8022);
    expect(host.dshMode, SshDshMode.attachOnly);
    expect(container.read(activeHostProvider), HostRef.ssh(host.id));
    } finally {
      debugDefaultTargetPlatformOverride = null;
    }
  });
}