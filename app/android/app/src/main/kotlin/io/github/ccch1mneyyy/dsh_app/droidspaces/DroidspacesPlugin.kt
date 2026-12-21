package io.github.ccch1mneyyy.dsh_app.droidspaces

import android.content.Context
import android.os.Build
import android.os.Handler
import android.os.Looper
import io.flutter.embedding.engine.plugins.FlutterPlugin
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import org.json.JSONArray
import java.io.BufferedReader
import java.io.File
import java.io.InputStream
import java.io.InputStreamReader
import java.nio.charset.StandardCharsets
import kotlin.concurrent.thread

/**
 * MethodChannel `dsh/droidspaces`: reuses an already-installed Droidspaces
 * container as the host for dsh-Go's bundled patched DSH engine.
 *
 * - `status` → `{root, script, error?}`
 * - `scan` → `{code, out, err, containers: [{name, netMode, running, selected, engine, config}]}`
 * - `install {container, dryRun, hostNet, desktop, port, sshPort}` → `{code, out, err, archive}`
 * - `enableSsh {container, sshPort}` / `setupSsh {container, sshPort, password}`
 * - `token {container, port}` → `{code, out, err, token, link}`
 * - `detail {container, port}` / `lifecycle {container, action}` → `{code, out, err}`
 *
 * The shell script is the same `dsh-container-engine.sh` as the standalone tool;
 * it runs in a root shell and only writes dsh-Go's engine layer into the chosen
 * container's rootfs. The bundled runtime archive (`runtime/rootfs-<abi>.tar.xz`)
 * is streamed to `/data/local/tmp/dsh-go-app/` on the first install/preview.
 */
class DroidspacesPlugin : FlutterPlugin, MethodChannel.MethodCallHandler {
    private var methods: MethodChannel? = null
    private lateinit var context: Context
    private val main = Handler(Looper.getMainLooper())

    @Volatile
    private var scriptReady = false

    override fun onAttachedToEngine(binding: FlutterPlugin.FlutterPluginBinding) {
        context = binding.applicationContext
        methods = MethodChannel(binding.binaryMessenger, CHANNEL).also { it.setMethodCallHandler(this) }
    }

    override fun onDetachedFromEngine(binding: FlutterPlugin.FlutterPluginBinding) {
        methods?.setMethodCallHandler(null)
        methods = null
    }

    override fun onMethodCall(call: MethodCall, result: MethodChannel.Result) {
        val work: () -> Any? = {
            when (call.method) {
                "status" -> status()
                "scan" -> scan()
                "install" -> install(call.arguments as? Map<*, *> ?: emptyMap<String, Any?>())
                "enableSsh" -> enableSsh(args(call))
                "setupSsh" -> setupSsh(args(call))
                "token" -> token(args(call))
                "detail" -> simple(engineBase(args(call)) + " status " + q(container(args(call))))
                "lifecycle" -> lifecycle(args(call))
                else -> throw IllegalArgumentException("unknown method: ${call.method}")
            }
        }
        thread(name = "dsh-droidspaces") {
            val outcome = runCatching(work)
            main.post {
                outcome.fold(
                    { result.success(it) },
                    { result.error("droidspaces", it.message ?: it.javaClass.simpleName, null) },
                )
            }
        }
    }

    // ------------------------------------------------------------------ commands

    private fun status(): Map<String, Any?> {
        val root = shell("id -u")
        val isRoot = root.code == 0 && root.out.trim() == "0"
        if (!isRoot) {
            val message = root.err.trim().ifEmpty { root.out.trim() }.ifEmpty { "su 返回 ${root.code}" }
            return mapOf("root" to false, "script" to false, "error" to message)
        }
        val script = ensureScript()
        return mapOf("root" to true, "script" to script, "error" to null)
    }

    private fun scan(): Map<String, Any?> {
        if (!ensureRoot()) return mapOf("code" to -1, "out" to "", "err" to "Root 未授权", "containers" to emptyList<Any>())
        if (!ensureScript()) return mapOf("code" to -1, "out" to "", "err" to "内置脚本写入失败", "containers" to emptyList<Any>())
        val r = shell(engineBase(emptyMap<String, Any?>()) + " scan --json")
        if (r.code != 0) return r.toMap() + ("containers" to emptyList<Any>())
        val start = r.out.indexOf('[')
        val end = r.out.lastIndexOf(']')
        if (start < 0 || end < start) {
            return mapOf("code" to 1, "out" to r.out, "err" to "扫描输出无法解析", "containers" to emptyList<Any>())
        }
        val containers = ArrayList<Map<String, Any?>>()
        val array = JSONArray(r.out.substring(start, end + 1))
        for (i in 0 until array.length()) {
            val item = array.getJSONObject(i)
            containers.add(
                mapOf(
                    "name" to item.optString("name"),
                    "netMode" to item.optString("netMode", "unknown"),
                    "running" to item.optBoolean("running", false),
                    "selected" to item.optBoolean("selected", false),
                    "engine" to item.optString("engine", "unknown"),
                    "config" to item.optString("config", ""),
                ),
            )
        }
        return r.toMap() + ("containers" to containers)
    }

    private fun install(args: Map<*, *>): Map<String, Any?> {
        val name = container(args)
        val dryRun = args["dryRun"] == true
        val hostNet = args["hostNet"] != false
        val desktop = args["desktop"] != false
        val phone = args["phone"] != false
        if (!ensureRoot()) return mapOf("code" to -1, "out" to "", "err" to "Root 未授权")
        if (!ensureScript()) return mapOf("code" to -1, "out" to "", "err" to "内置脚本写入失败")
        val archive = try {
            ensureArchive()
        } catch (e: Exception) {
            return mapOf("code" to -1, "out" to "", "err" to (e.message ?: "内置运行时资产不可用"))
        }
        val cmd = buildString {
            append(engineBase(args))
            append(" --container ").append(q(name))
            append(" install ").append(q(archive))
            if (hostNet) append(" --set-host-net")
            if (!desktop) append(" --no-desktop")
            if (!phone) append(" --no-phone")
            if (dryRun) append(" --dry-run")
        }
        return shell(cmd).toMap() + ("archive" to archive)
    }

    private fun enableSsh(args: Map<*, *>): Map<String, Any?> {
        val name = container(args)
        if (!prepare()) return mapOf("code" to -1, "out" to "", "err" to "Root 未授权")
        return shell(engineBase(args) + " enable-ssh " + q(name)).toMap()
    }

    /** Installs the loopback sshd config and sets a fresh root password for "only connect". */
    private fun setupSsh(args: Map<*, *>): Map<String, Any?> {
        val name = container(args)
        val password = args["password"] as? String ?: ""
        if (!Regex("^[A-Za-z0-9]{12,64}$").matches(password)) {
            return mapOf("code" to 2, "out" to "", "err" to "invalid password")
        }
        if (!prepare()) return mapOf("code" to -1, "out" to "", "err" to "Root 未授权")
        val ssh = shell(engineBase(args) + " enable-ssh " + q(name))
        if (ssh.code != 0) return ssh.toMap()
        val inner = "printf 'root:$password\\n' | chpasswd"
        val passwd = shell("${q(CLI)} --name=${q(name)} run sh -c ${q(inner)}")
        return mapOf(
            "code" to passwd.code,
            "out" to (ssh.out + passwd.out).trim(),
            "err" to (ssh.err + passwd.err).trim(),
        )
    }

    private fun token(args: Map<*, *>): Map<String, Any?> {
        val name = container(args)
        if (!prepare()) return mapOf("code" to -1, "out" to "", "err" to "Root 未授权", "token" to null, "link" to null)
        val r = shell(engineBase(args) + " token " + q(name))
        var token: String? = null
        var link: String? = null
        for (line in r.out.lines()) {
            val trimmed = line.trim()
            if (trimmed.startsWith("DSH 登录令牌:")) token = trimmed.substringAfter("DSH 登录令牌:").trim()
            if (trimmed.startsWith("实例启动链接:")) link = trimmed.substringAfter("实例启动链接:").trim()
        }
        return r.toMap() + mapOf("token" to token, "link" to link)
    }

    private fun lifecycle(args: Map<*, *>): Map<String, Any?> {
        val name = container(args)
        val action = args["action"] as? String ?: ""
        if (action != "start" && action != "stop" && action != "restart") {
            return mapOf("code" to 2, "out" to "", "err" to "unknown action: $action")
        }
        if (!prepare()) return mapOf("code" to -1, "out" to "", "err" to "Root 未授权")
        return shell(engineBase(args) + " " + action + " " + q(name)).toMap()
    }

    private fun simple(cmd: String): Map<String, Any?> {
        if (!prepare()) return mapOf("code" to -1, "out" to "", "err" to "Root 未授权")
        return shell(cmd).toMap()
    }

    // ------------------------------------------------------------------ helpers

    private fun args(call: MethodCall): Map<*, *> = call.arguments as? Map<*, *> ?: emptyMap<String, Any?>()

    private fun container(args: Map<*, *>): String {
        val name = (args["container"] as? String ?: "").trim()
        require(name.matches(Regex("^[A-Za-z0-9][A-Za-z0-9._-]{0,63}$"))) { "invalid container name: $name" }
        return name
    }

    private fun port(value: Any?, fallback: Int): Int {
        val number = when (value) {
            is Int -> value
            is Number -> value.toInt()
            is String -> value.trim().toIntOrNull()
            else -> null
        }
        return if (number != null && number in 1..65535) number else fallback
    }

    private fun engineBase(args: Map<*, *>): String {
        val port = port(args["port"], 3080)
        val sshPort = port(args["sshPort"], 8022)
        return "sh ${q(SCRIPT)} --workspace ${q(WORKSPACE)} --cli ${q(CLI)} --port $port --ssh-port $sshPort"
    }

    private fun prepare(): Boolean = ensureRoot() && ensureScript()

    private fun ensureRoot(): Boolean {
        val r = shell("id -u")
        return r.code == 0 && r.out.trim() == "0"
    }

    private fun ensureScript(): Boolean {
        if (scriptReady) return true
        val source = try {
            context.assets.open(SCRIPT_ASSET).bufferedReader(StandardCharsets.UTF_8).use { it.readText() }
        } catch (_: Exception) {
            return false
        }
        val cmd = "mkdir -p ${q(TMP_DIR)} && cat > ${q(SCRIPT)} && chmod 0755 ${q(SCRIPT)}"
        val r = shell(cmd, stdin = source)
        if (r.code == 0) scriptReady = true
        return scriptReady
    }

    private fun abi(): String {
        val supported = Build.SUPPORTED_ABIS
        return supported.firstOrNull { it == "arm64-v8a" || it == "x86_64" }
            ?: supported.firstOrNull { it == "armeabi-v7a" }
            ?: "arm64-v8a"
    }

    private fun ensureArchive(): String {
        val abi = abi()
        val asset = "runtime/rootfs-$abi.tar.xz"
        val dest = "$TMP_DIR/rootfs-$abi.tar.xz"
        val expected = try {
            context.assets.openFd(asset).use { it.length }
        } catch (_: Exception) {
            -1L
        }
        if (expected > 0) {
            val actual = shell("stat -c %s ${q(dest)} 2>/dev/null || true").out.trim().toLongOrNull()
            if (actual == expected) return dest
        } else if (File(dest).let { it.exists() && it.length() > 0 && expected < 0 }) {
            // Compressed assets cannot report an uncompressed length; copy once per process.
            if (archiveCopiedThisProcess) return dest
        }
        val cmd = "mkdir -p ${q(TMP_DIR)} && cat > ${q(dest)} && chmod 0644 ${q(dest)}"
        val copy = context.assets.open(asset).use { input -> shell(cmd, input = input) }
        if (copy.code != 0) {
            throw IllegalStateException("无法释放内置运行时（$asset）：${copy.err.trim().ifEmpty { copy.out.trim() }}")
        }
        archiveCopiedThisProcess = true
        return dest
    }

    private var archiveCopiedThisProcess = false

    private fun q(value: String): String = "'" + value.replace("'", "'\\''") + "'"

    private class ShellResult(val code: Int, val out: String, val err: String) {
        fun toMap(): Map<String, Any?> = mapOf("code" to code, "out" to out, "err" to err)
    }

    private fun shell(cmd: String, stdin: String? = null, input: InputStream? = null): ShellResult {
        var process: Process? = null
        return try {
            val p = ProcessBuilder("su", "-c", cmd).apply { redirectErrorStream(false) }.start()
            process = p
            val out = StringBuffer()
            val err = StringBuffer()
            val outReader = Thread { drain(p.inputStream, out) }
            val errReader = Thread { drain(p.errorStream, err) }
            outReader.start()
            errReader.start()
            try {
                p.outputStream.use { stream ->
                    if (stdin != null) stream.write(stdin.toByteArray(StandardCharsets.UTF_8))
                    if (input != null) input.copyTo(stream)
                    stream.flush()
                }
            } catch (_: Exception) {
                // The process may have exited early; its exit code and stderr tell why.
            }
            val code = p.waitFor()
            outReader.join(3000)
            errReader.join(3000)
            ShellResult(code, out.toString(), err.toString())
        } catch (e: Exception) {
            ShellResult(-1, "", e.message ?: e.toString())
        } finally {
            process?.destroy()
        }
    }

    private fun drain(stream: InputStream, target: StringBuffer) {
        try {
            BufferedReader(InputStreamReader(stream, StandardCharsets.UTF_8)).use { reader ->
                val buffer = CharArray(2048)
                while (true) {
                    val n = reader.read(buffer)
                    if (n <= 0) break
                    target.append(buffer, 0, n)
                }
            }
        } catch (_: Exception) {
        }
    }

    private companion object {
        const val CHANNEL = "dsh/droidspaces"
        const val WORKSPACE = "/data/local/Droidspaces"
        const val CLI = "/data/local/Droidspaces/bin/droidspaces"
        const val TMP_DIR = "/data/local/tmp/dsh-go-app"
        const val SCRIPT = "$TMP_DIR/engine.sh"
        const val SCRIPT_ASSET = "droidspaces/dsh-container-engine.sh"
    }
}