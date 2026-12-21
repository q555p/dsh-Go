import 'package:dsh_app/droidspaces/droidspaces_channel.dart';
import 'package:dsh_app/ui/settings/droidspaces_page.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../shell/golden_harness.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const channel = MethodChannel('dsh/droidspaces_test');
  final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  late List<MethodCall> calls;

  setUp(() {
    SharedPreferences.setMockInitialValues({});
    calls = [];
    messenger.setMockMethodCallHandler(SystemChannels.platform, (call) async => null);
    messenger.setMockMethodCallHandler(channel, (call) async {
      calls.add(call);
      switch (call.method) {
        case 'status':
          return {'root': true, 'script': true, 'error': null};
        case 'scan':
          return {
            'code': 0,
            'out': '',
            'err': '',
            'containers': [
              {
                'name': 'debian13',
                'netMode': 'host',
                'running': true,
                'selected': false,
                'engine': 'no',
                'config': '/data/local/Droidspaces/Containers/debian13/container.config',
              },
              {
                'name': 'ubuntu',
                'netMode': 'bridge',
                'running': false,
                'selected': false,
                'engine': 'yes',
                'config': '/data/local/Droidspaces/Containers/ubuntu/container.config',
              },
            ],
          };
        case 'install':
          return {'code': 0, 'out': 'DRY-RUN: would extract engine layer', 'err': '', 'archive': '/tmp/rootfs.tar.xz'};
        case 'token':
          return {
            'code': 0,
            'out': 'DSH 登录令牌: secret-token\n'
                '实例启动链接: http://127.0.0.1:3080/?token=secret-token\n'
                '在 dsh-Go「设置 › 远程主机 › 添加 SSH 主机」中：',
            'err': '',
            'token': 'secret-token',
            'link': 'http://127.0.0.1:3080/?token=secret-token',
          };
        default:
          return {'code': 0, 'out': '', 'err': ''};
      }
    });
  });

  tearDown(() {
    messenger.setMockMethodCallHandler(channel, null);
    messenger.setMockMethodCallHandler(SystemChannels.platform, null);
  });

  testWidgets('扫描容器、选择后预演安装，并隐藏读取日志里的登录令牌', (tester) async {
    usePhoneSurface(tester);
    tester.view.physicalSize = const Size(390 * 2, 1400 * 2);
    await tester.pumpWidget(
      goldenApp(
        home: const DroidspacesPage(channel: DroidspacesChannel(channel)),
        brightness: Brightness.light,
      ),
    );
    await tester.pumpAndSettle();

    expect(find.text('已授权'), findsOneWidget);
    expect(find.text('debian13'), findsOneWidget);
    expect(find.text('ubuntu'), findsOneWidget);

    await tester.tap(find.byKey(const ValueKey('droidspaces-container-ubuntu')));
    await tester.pumpAndSettle();
    await tester.ensureVisible(find.byKey(const ValueKey('droidspaces-preview')));
    await tester.tap(find.byKey(const ValueKey('droidspaces-preview')));
    await tester.pumpAndSettle();

    final install = calls.firstWhere((call) => call.method == 'install');
    expect(install.arguments, containsPair('container', 'ubuntu'));
    expect(install.arguments, containsPair('dryRun', true));
    expect(install.arguments, containsPair('hostNet', true));
    expect(install.arguments, containsPair('port', 3080));
    expect(install.arguments, containsPair('sshPort', 8022));
    expect(install.arguments, containsPair('desktop', true));
    expect(find.textContaining('DRY-RUN'), findsOneWidget);

    await tester.ensureVisible(find.byKey(const ValueKey('droidspaces-token')));
    await tester.tap(find.byKey(const ValueKey('droidspaces-token')));
    await tester.pumpAndSettle();
    expect(find.text('secret-token'), findsOneWidget);
    final log = tester.widgetList<SelectableText>(find.byType(SelectableText)).map((text) => text.data).join();
    expect(log, isNot(contains('secret-token')));
  });
}