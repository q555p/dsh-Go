import 'dart:convert';

import 'remote_shell.dart';

/// Marker prefixed to the captured `dsh web:` line so login-shell chatter on
/// the container's SSH account cannot be mistaken for the launch URL.
const _tokenMarker = 'DSHAPPDTOKEN';

/// Must match the systemd unit installed by `dsh-container-engine.sh`.
const _webLog = '/run/dsh-go/web.log';
const _unit = 'dsh-go.service';

/// Reads the launch token of the DSH process running inside a Droidspaces
/// container, starting the container's `dsh-go.service` when it is stopped.
///
/// DSH mints a fresh launch token for every process. An attach-only host keeps
/// the token in its saved secrets, so after a container reboot, service
/// restart, or engine reinstall that cached token belongs to the previous
/// process and DSH answers 401. Refreshing over the already-authenticated SSH
/// connection keeps the saved token in step without needing host-side root.
///
/// Returns null (never throws) when the log is unavailable, the launch URL is
/// not on [port], or the token has an unexpected shape; callers fall back to
/// their cached token in that case.
Future<String?> refreshDroidspacesAttachToken(
  RemoteShell shell, {
  required int port,
  Duration timeout = const Duration(seconds: 24),
}) async {
  if (port < 1 || port > 65535) return null;
  final script =
      '''
if ! systemctl is-active --quiet $_unit 2>/dev/null; then
  mkdir -p /run/dsh-go 2>/dev/null || true
  : > $_webLog 2>/dev/null || true
  systemctl reset-failed $_unit >/dev/null 2>&1 || true
  systemctl start $_unit >/dev/null 2>&1 || true
fi
i=0
while [ "\$i" -lt 20 ]; do
  L=\$(grep "^dsh web: " $_webLog 2>/dev/null | tail -n 1)
  if [ -n "\$L" ]; then printf '$_tokenMarker %s\\n' "\$L"; exit 0; fi
  i=\$((i+1))
  sleep 1
done
exit 3
''';
  try {
    final result = await shell.run(script, timeout: timeout);
    if (!result.ok) return null;
    String? line;
    for (final raw in const LineSplitter().convert(result.stdout)) {
      final trimmed = raw.trim();
      if (trimmed.startsWith('$_tokenMarker ')) {
        line = trimmed.substring(_tokenMarker.length + 1).trim();
      }
    }
    if (line == null || !line.startsWith('dsh web: ')) return null;
    final url = Uri.tryParse(line.substring('dsh web: '.length).trim());
    if (url == null || url.scheme != 'http' || url.host != '127.0.0.1' || url.port != port) return null;
    final token = url.queryParameters['token']?.trim();
    if (token == null || token.isEmpty || !RegExp(r'^[A-Za-z0-9_-]+$').hasMatch(token)) return null;
    return token;
  } catch (_) {
    return null;
  }
}