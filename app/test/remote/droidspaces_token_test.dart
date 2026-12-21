import 'package:dsh_app/remote/ssh/droidspaces_token.dart';
import 'package:dsh_app/remote/ssh/remote_shell.dart';
import 'package:flutter_test/flutter_test.dart';

class _ScriptedShell implements RemoteShell {
  _ScriptedShell(this.result);
  RemoteExecResult result;
  String? script;

  @override
  Future<RemoteExecResult> run(String script, {Duration timeout = const Duration(seconds: 30)}) async {
    this.script = script;
    return result;
  }
}

void main() {
  test('reads the current container launch token on the configured port', () async {
    final shell = _ScriptedShell(
      const RemoteExecResult(
        0,
        'login noise\nDSHAPPDTOKEN dsh web: http://127.0.0.1:3080/?token=abc_DEF-123\n',
        '',
      ),
    );
    final token = await refreshDroidspacesAttachToken(shell, port: 3080);
    expect(token, 'abc_DEF-123');
    expect(shell.script, contains('systemctl is-active --quiet dsh-go.service'));
    expect(shell.script, contains(': > /run/dsh-go/web.log'));
    expect(shell.script, contains('systemctl start dsh-go.service'));
    expect(shell.script, contains('grep "^dsh web: " /run/dsh-go/web.log'));
  });

  test('rejects a launch line for another port or malformed token and falls back', () async {
    final wrongPort = _ScriptedShell(
      const RemoteExecResult(0, 'DSHAPPDTOKEN dsh web: http://127.0.0.1:3081/?token=abc\n', ''),
    );
    expect(await refreshDroidspacesAttachToken(wrongPort, port: 3080), isNull);

    final badToken = _ScriptedShell(
      const RemoteExecResult(0, 'DSHAPPDTOKEN dsh web: http://127.0.0.1:3080/?token=a.b\n', ''),
    );
    expect(await refreshDroidspacesAttachToken(badToken, port: 3080), isNull);

    final failed = _ScriptedShell(const RemoteExecResult(3, 'DSHAPPDTOKEN dsh web: http://127.0.0.1:3080/?token=abc\n', ''));
    expect(await refreshDroidspacesAttachToken(failed, port: 3080), isNull);

    expect(await refreshDroidspacesAttachToken(_ScriptedShell(const RemoteExecResult(0, '', '')), port: 0), isNull);
  });
}
