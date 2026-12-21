import 'package:dsh_app/droidspaces/droidspaces_channel.dart';
import 'package:dsh_app/remote/secret_store.dart';
import 'package:dsh_app/state/hosts_state.dart';
import 'package:dsh_app/state/settings_state.dart';
import 'package:dsh_app/ui/onboarding/droidspaces_setup_page.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../shell/golden_harness.dart';

class _FakeDroidspacesChannel extends DroidspacesChannel {
  _FakeDroidspacesChannel({this.containers = const [
    DroidspacesContainer(
      name: 'debian13',
      netMode: 'host',
      running: true,
      engine: 'no',
      config: '/data/local/Droidspaces/Containers/debian13/container.config',
    ),
  ]});

  final List<DroidspacesContainer> containers;
  int scanCalls = 0;
  final installCalls = <Map<String, Object?>>[];
  final lifecycleCalls = <Map<String, Object?>>[];

  @override
  Future<DroidspacesStatus> status() async => const DroidspacesStatus(root: true, script: true);

  @override
  Future<DroidspacesScan> scan() async {
    scanCalls++;
    return DroidspacesScan(
      code: 0,
      out: containers.map((c) => '${c.name} ${c.netMode} ${c.running} ${c.engine}').join('\n'),
      err: '',
      containers: containers,
    );
  }

  @override
  Future<DroidspacesResult> lifecycle({
    required String container,
    required String action,
    required int port,
    required int sshPort,
  }) async {
    lifecycleCalls.add({'container': container, 'action': action, 'port': port, 'sshPort': sshPort});
    return const DroidspacesResult(code: 0, out: 'started', err: '');
  }

  @override
  Future<DroidspacesResult> install({
    required String container,
    required bool dryRun,
    required bool hostNet,
    required int port,
    required int sshPort,
    bool desktop = true,
    bool phone = true,
  }) async {
    installCalls.add({
      'container': container,
      'dryRun': dryRun,
      'hostNet': hostNet,
      'port': port,
      'sshPort': sshPort,
      'desktop': desktop,
      'phone': phone,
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
        overrides: [
          secretStoreProvider.overrideWithValue(secrets),
          settingsProvider.overrideWith(
            () => FakeSettings(
              const AppSettings(loaded: true, autoStartLocal: true, autoStartLocalExplicit: true),
            ),
          ),
        ],
      ),
    );
    await tester.pumpAndSettle();

    expect(fake.scanCalls, 1, reason: '页面打开后应自动扫描已安装容器');
    expect(find.text('debian13'), findsOneWidget);
    expect(find.textContaining('发现 1 个已安装容器'), findsOneWidget);

    final desktopSwitch = tester.widget<SwitchListTile>(
      find.byKey(const ValueKey('droidspaces-desktop-entry')),
    );
    expect(desktopSwitch.value, isTrue);
    await tester.ensureVisible(find.byKey(const ValueKey('droidspaces-desktop-entry')));
    await tester.tap(find.byKey(const ValueKey('droidspaces-desktop-entry')));
    await tester.pumpAndSettle();
    await tester.ensureVisible(find.byKey(const ValueKey('droidspaces-one-tap')));
    await tester.tap(find.byKey(const ValueKey('droidspaces-one-tap')));
    await tester.pumpAndSettle();

    expect(fake.installCalls, hasLength(1));
    expect(fake.installCalls.single['container'], 'debian13');
    expect(fake.installCalls.single['dryRun'], false);
    expect(fake.installCalls.single['hostNet'], true);
    expect(fake.installCalls.single['desktop'], false);
    expect(fake.installCalls.single['phone'], true);
    expect(done, 1);

    final container = ProviderScope.containerOf(tester.element(find.byType(DroidspacesSetupPage)));
    final host = container.read(hostsProvider).ssh.single;
    expect(host.name, 'Droidspaces · debian13');
    expect(host.host, '127.0.0.1');
    expect(host.port, 8022);
    expect(host.dshMode, SshDshMode.attachOnly);
    expect(container.read(activeHostProvider), HostRef.ssh(host.id));
    expect(container.read(settingsProvider).autoStartLocal, isFalse);
    expect(container.read(settingsProvider).autoStartLocalExplicit, isTrue);
    } finally {
      debugDefaultTargetPlatformOverride = null;
    }
  });

  testWidgets('容器已装打补丁 DSH 时跳过重复安装，启动容器并直接连接', (tester) async {
    debugDefaultTargetPlatformOverride = TargetPlatform.android;
    try {
      usePhoneSurface(tester);
      tester.view.physicalSize = const Size(390 * 2, 1100 * 2);
      final fake = _FakeDroidspacesChannel(
        containers: const [
          DroidspacesContainer(
            name: 'debian13',
            netMode: 'host',
            running: false,
            engine: 'yes',
            config: '/data/local/Droidspaces/Containers/debian13/container.config',
          ),
        ],
      );
      var done = 0;
      final secrets = MemorySecretStore();

      await tester.pumpWidget(
        goldenApp(
          home: DroidspacesSetupPage(channel: fake, onDone: () => done++),
          brightness: Brightness.light,
          overrides: [
            secretStoreProvider.overrideWithValue(secrets),
            settingsProvider.overrideWith(
              () => FakeSettings(
                const AppSettings(loaded: true, autoStartLocal: true, autoStartLocalExplicit: true),
              ),
            ),
          ],
        ),
      );
      await tester.pumpAndSettle();

      expect(find.text('直接连接'), findsOneWidget);
      await tester.ensureVisible(find.byKey(const ValueKey('droidspaces-one-tap')));
      await tester.tap(find.byKey(const ValueKey('droidspaces-one-tap')));
      await tester.pumpAndSettle();

      expect(fake.installCalls, isEmpty);
      expect(fake.lifecycleCalls, hasLength(1));
      expect(fake.lifecycleCalls.single['action'], 'start');
      expect(done, 1);
      final container = ProviderScope.containerOf(tester.element(find.byType(DroidspacesSetupPage)));
      final host = container.read(hostsProvider).ssh.single;
      expect(host.name, 'Droidspaces · debian13');
      expect(host.dshMode, SshDshMode.attachOnly);
      expect(container.read(activeHostProvider), HostRef.ssh(host.id));
      expect(container.read(settingsProvider).autoStartLocal, isFalse);
    } finally {
      debugDefaultTargetPlatformOverride = null;
    }
  });

  testWidgets('已装引擎的容器可以重新安装，强制重写容器内服务与桌面项', (tester) async {
    debugDefaultTargetPlatformOverride = TargetPlatform.android;
    try {
      usePhoneSurface(tester);
      tester.view.physicalSize = const Size(390 * 2, 1100 * 2);
      final fake = _FakeDroidspacesChannel(
        containers: const [
          DroidspacesContainer(
            name: 'debian13',
            netMode: 'host',
            running: true,
            engine: 'yes',
            config: '/data/local/Droidspaces/Containers/debian13/container.config',
          ),
        ],
      );
      var done = 0;

      await tester.pumpWidget(
        goldenApp(
          home: DroidspacesSetupPage(channel: fake, onDone: () => done++),
          brightness: Brightness.light,
          overrides: [
            secretStoreProvider.overrideWithValue(MemorySecretStore()),
            settingsProvider.overrideWith(
              () => FakeSettings(
                const AppSettings(loaded: true, autoStartLocal: true, autoStartLocalExplicit: true),
              ),
            ),
          ],
        ),
      );
      await tester.pumpAndSettle();

      expect(find.text('直接连接'), findsOneWidget);
      await tester.ensureVisible(find.byKey(const ValueKey('droidspaces-reinstall')));
      await tester.tap(find.byKey(const ValueKey('droidspaces-reinstall')));
      await tester.pumpAndSettle();

      expect(fake.installCalls, hasLength(1), reason: '重新安装必须真的执行 install');
      expect(fake.installCalls.single['container'], 'debian13');
      expect(fake.installCalls.single['dryRun'], false);
      expect(fake.installCalls.single['desktop'], isTrue);
      expect(fake.installCalls.single['phone'], isTrue);
      expect(fake.lifecycleCalls, isEmpty);
      expect(done, 1);
    } finally {
      debugDefaultTargetPlatformOverride = null;
    }
  });

  testWidgets('可以跳过安装直接进入设置，不触发任何安装', (tester) async {
    debugDefaultTargetPlatformOverride = TargetPlatform.android;
    try {
      usePhoneSurface(tester);
      tester.view.physicalSize = const Size(390 * 2, 1100 * 2);
      final fake = _FakeDroidspacesChannel(
        containers: const [
          DroidspacesContainer(
            name: 'debian13',
            netMode: 'host',
            running: true,
            engine: 'no',
            config: '/data/local/Droidspaces/Containers/debian13/container.config',
          ),
        ],
      );
      var skipped = 0;

      await tester.pumpWidget(
        goldenApp(
          home: DroidspacesSetupPage(
            channel: fake,
            onDone: () {},
            onSkip: () => skipped++,
          ),
          brightness: Brightness.light,
          overrides: [
            secretStoreProvider.overrideWithValue(MemorySecretStore()),
            settingsProvider.overrideWith(
              () => FakeSettings(
                const AppSettings(loaded: true, autoStartLocal: true, autoStartLocalExplicit: true),
              ),
            ),
          ],
        ),
      );
      await tester.pumpAndSettle();

      await tester.ensureVisible(find.byKey(const ValueKey('droidspaces-skip')));
      await tester.tap(find.byKey(const ValueKey('droidspaces-skip')));
      await tester.pumpAndSettle();

      expect(skipped, 1);
      expect(fake.installCalls, isEmpty);
      expect(fake.lifecycleCalls, isEmpty);
    } finally {
      debugDefaultTargetPlatformOverride = null;
    }
  });
}
