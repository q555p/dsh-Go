#!/bin/sh
# dsh-container-engine.sh — side-load the patched dsh-Go engine into an existing
# Droidspaces container and register it as a loopback DSH host.
#
# Flow: scan installed Droidspaces containers -> pick one -> auto-install the
# patched DSH engine layer -> systemd unit -> token / loopback sshd.
# Runs in a ROOT shell on the Android host (or on Linux for testing). No PRoot.
# Only paths owned by dsh-Go's ENGINE_PATHS are written into the container rootfs;
# the distro's /usr, /etc (except etc/dsh-app + profile.d/dsh-app.sh) stay intact.
#
#   dsh-container-engine.sh [--workspace DIR] [--cli PATH] [--dry-run] <command> [args]
#
# commands:
#   check                                root / backend / kernel / tar readiness
#   scan [--json]                        list installed containers (installed != running)
#   select [name]                        remember the chosen container (no arg = interactive pick)
#   install [archive] [--container NAME] scan -> pick -> auto-install patched DSH (main entry)
#             [--port N] [--set-host-net] [--expect-sha256 HEX] [--no-enable]
#             [--no-desktop] [--no-phone]
#   deploy <name> <archive>              explicit-name form of install
#   enable-ssh <name> [--ssh-port N]     loopback sshd for SSH "only connect"
#   start|stop|restart <name>            container lifecycle via droidspaces CLI
#   status <name>                        container + engine state
#   token <name>                         print DSH login token and host config
#   unit <name> [--port N]               print the systemd unit (no writes)
#
# Exit codes: 0 ok, 2 usage, 3 precondition, 4 injection safety, 5 CLI failure.

set -eu

WORKSPACE=/data/local/Droidspaces
CLI=""
DRY_RUN=0
PORT=3080
SET_HOST_NET=0
NO_ENABLE=0
DESKTOP=1
PHONE=1
JSON=0
SSH_PORT=8022
CONTAINER=""
EXPECT_SHA=""

# From runtime/lib/rtbuild.py ENGINE_PATHS — the app-owned "engine layer".
ENGINE_PATHS="opt/dsh opt/node opt/dsh-go etc/dsh-app etc/profile.d/dsh-app.sh usr/local/lib/node_modules/pnpm usr/local/bin/dsh usr/local/bin/node usr/local/bin/npm usr/local/bin/npx usr/local/bin/corepack usr/local/bin/pnpm usr/local/bin/pnpx usr/local/bin/pn usr/local/bin/pnx"
DSH_WEB_PATCH=/etc/dsh-app/dsh-web.patch.yml
UNIT_NAME=dsh-go.service
UNIT_LOG=/run/dsh-go/web.log

SCRIPT_DIR=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)

log()  { printf '%s\n' "$*" >&2; }
die()  { log "ERROR: $*"; exit "${2:-3}"; }
need() { command -v "$1" >/dev/null 2>&1 || die "missing tool: $1" 3; }

usage() {
  cat <<'EOF'
dsh-container-engine.sh — side-load the patched dsh-Go engine into an existing
Droidspaces container and register it as a loopback DSH host.

  dsh-container-engine.sh [--workspace DIR] [--cli PATH] [--dry-run] <command> [args]

commands:
  check                                root / backend / kernel / tar readiness
  scan [--json]                        list installed containers (installed != running)
  select [name]                        remember the chosen container (no arg = interactive pick)
  install [archive] [--container NAME] scan -> pick -> auto-install patched DSH (main entry)
            [--port N] [--set-host-net] [--expect-sha256 HEX] [--no-enable]
            [--no-desktop] [--no-phone]
  deploy <name> <archive>              explicit-name form of install
  enable-ssh <name> [--ssh-port N]     loopback sshd for SSH "only connect"
  start|stop|restart <name>            container lifecycle via droidspaces CLI
  status <name>                        container + engine state
  token <name>                         print DSH login token and host config
  unit <name> [--port N]               print the systemd unit (no writes)

If install gets no archive argument, it looks at $DSH_ROOTFS_ARCHIVE, the script
directory, $WORKSPACE and /sdcard/Download for rootfs-*.tar.xz.
If install gets no --container and no saved selection, it scans installed
containers and asks for a number or name on stdin (interactive root shell).

Exit codes: 0 ok, 2 usage, 3 precondition, 4 injection safety, 5 CLI failure.
EOF
  exit 2
}

valid_port() {
  case "$1" in (*[!0-9]*|'') return 1 ;; esac
  [ "$1" -ge 1 ] && [ "$1" -le 65535 ]
}

# ---- argument parsing (options may precede or follow the command) ----
ARGS=""
while [ $# -gt 0 ]; do
  case "$1" in
    --workspace) WORKSPACE=$2; shift 2 ;;
    --cli)       CLI=$2; shift 2 ;;
    --dry-run)   DRY_RUN=1; shift ;;
    --port)      PORT=$2; shift 2 ;;
    --ssh-port)  SSH_PORT=$2; shift 2 ;;
    --set-host-net) SET_HOST_NET=1; shift ;;
    --expect-sha256) EXPECT_SHA=$2; shift 2 ;;
    --container) CONTAINER=$2; shift 2 ;;
    --no-enable) NO_ENABLE=1; shift ;;
    --desktop)   DESKTOP=1; shift ;;
    --no-desktop) DESKTOP=0; shift ;;
    --phone)     PHONE=1; shift ;;
    --no-phone)  PHONE=0; shift ;;
    --json)      JSON=1; shift ;;
    -h|--help)   usage ;;
    --)          shift; ARGS="$ARGS $*"; break ;;
    *)           ARGS="$ARGS $1"; shift ;;
  esac
done
# shellcheck disable=SC2086
set -- $ARGS
[ $# -ge 1 ] || usage
CMD=$1; shift
[ -n "$CLI" ] || CLI="$WORKSPACE/bin/droidspaces"

valid_port "$PORT" || die "invalid --port: $PORT" 2
valid_port "$SSH_PORT" || die "invalid --ssh-port: $SSH_PORT" 2

CONF() { printf '%s/Containers/%s/container.config' "$WORKSPACE" "$1"; }

valid_name() {
  case "$1" in
    ''|*[/]*|'.'*|*'..'*|*[!A-Za-z0-9._-]*) return 1 ;;
  esac
  return 0
}

read_config() { # <name> <key> -> value (key=value, no spaces around '=')
  local f; f=$(CONF "$1")
  [ -f "$f" ] || return 1
  sed -n "s/^$2=//p" "$f" | head -n 1
}

cli() { # run the backend CLI; dry-run only prints
  if [ "$DRY_RUN" = 1 ]; then log "DRY-RUN: $CLI $*"; return 0; fi
  "$CLI" "$@"
}

cli_query() { # read-only query, never suppressed by --dry-run
  "$CLI" "$@" 2>/dev/null
}

in_container() { # <name> <command...>
  local n=$1; shift
  cli --name="$n" run sh -c "$*"
}

# ---------------------------------------------------------------- check
have_gnu_tar() {
  tar --version 2>/dev/null | grep -qi 'GNU tar'
}

xz_tool() {
  if command -v xz >/dev/null 2>&1; then printf 'xz'; return 0; fi
  if [ -x "$WORKSPACE/bin/busybox" ] && "$WORKSPACE/bin/busybox" --list 2>/dev/null | grep -qx unxz; then
    printf '%s/bin/busybox unxz' "$WORKSPACE"; return 0
  fi
  if command -v busybox >/dev/null 2>&1 && busybox --list 2>/dev/null | grep -qx unxz; then
    printf 'busybox unxz'; return 0
  fi
  return 1
}

xz_decompress() { # <archive> -> stdout
  local tool; tool=$(xz_tool)
  case "$tool" in
    'xz') xz -dc "$1" ;;
    *)    $tool < "$1" ;;
  esac
}

cmd_check() {
  local uid; uid=$(id -u)
  [ "$uid" = 0 ] || die "must run as root (uid=$uid); Shizuku/ADB shell (uid 2000) is not enough" 3
  [ -x "$CLI" ] || die "backend not found: $CLI (install the Droidspaces APK first)" 3
  [ -d "$WORKSPACE/Containers" ] || die "no container workspace: $WORKSPACE/Containers" 3
  need tar
  local xz; xz=$(xz_tool) || die "no xz decompressor (xz / busybox unxz)" 3
  log "xz: $xz"
  if have_gnu_tar; then
    log "tar: GNU tar ($(tar --version | head -n 1))"
  else
    log "tar: non-GNU ($(command -v tar)); install will extract to staging and copy only ENGINE_PATHS"
  fi
  "$CLI" check --json || die "kernel requirements not met (see 'droidspaces check')" 5
  log "OK: root=$uid cli=$CLI workspace=$WORKSPACE"
}

# ---------------------------------------------------------------- containers
container_names() {
  local cfg n
  for cfg in "$WORKSPACE/Containers"/*/container.config; do
    [ -f "$cfg" ] || continue
    n=${cfg%/container.config}
    n=${n##*/}
    valid_name "$n" || continue
    printf '%s\n' "$n"
  done | LC_ALL=C sort
}

is_running() {
  cli_query show --json | grep -q "\"name\"[[:space:]]*:[[:space:]]*\"$1\""
}

container_root() { # <name> -> host-side path of the container's rootfs
  local n=$1 p
  p=$(read_config "$n" rootfs_path) || p=""
  if [ -n "$p" ] && [ -d "$p" ]; then printf '%s' "$p"; return 0; fi
  # sparse image: Droidspaces loop-mounts it at /mnt/Droidspaces/<name> while running
  if [ -d "/mnt/Droidspaces/$n" ]; then printf '/mnt/Droidspaces/%s' "$n"; return 0; fi
  # directory rootfs stored next to the config
  if [ -d "$WORKSPACE/Containers/$n/rootfs" ]; then printf '%s/Containers/%s/rootfs' "$WORKSPACE" "$n"; return 0; fi
  return 1
}

engine_state() {
  local n=$1 r
  if ! r=$(container_root "$n" 2>/dev/null); then printf 'unknown'; return 0; fi
  if [ -f "$r/etc/systemd/system/$UNIT_NAME" ] && [ -f "$r/usr/local/bin/dsh" ]; then
    printf 'yes'
  elif [ -f "$r/usr/local/bin/dsh" ] || [ -d "$r/opt/dsh" ]; then
    printf 'partial'
  else
    printf 'no'
  fi
}

# ---------------------------------------------------------------- selection state
selected_file() { printf '%s/.dsh-go-selected' "$WORKSPACE"; }

load_selection() { # echoes saved name; 0 found, 1 none/stale, 4 unsafe
  local f n
  f=$(selected_file)
  [ -f "$f" ] || return 1
  n=$(head -n 1 "$f" | tr -d '\r')
  [ -n "$n" ] || return 1
  valid_name "$n" || return 4
  [ -f "$(CONF "$n")" ] || return 1
  printf '%s' "$n"
}

saved_or_die() { # echoes saved selection, ignores missing/stale, refuses unsafe
  local s rc=0
  s=$(load_selection) || rc=$?
  case "$rc" in
    0) printf '%s' "$s" ;;
    4) die "unsafe container name in selection: $(head -n 1 "$(selected_file)" | tr -d '\r')" 4 ;;
    *) : ;;
  esac
}

pick_container() { # interactive: scan list + read number/name from stdin, echo chosen name
  local names saved n i=0 net running mark pick
  names=$(container_names)
  [ -n "$names" ] || die "no installed Droidspaces containers found under $WORKSPACE/Containers" 3
  saved=$(saved_or_die)
  log "扫描到已安装的 Droidspaces 容器："
  for n in $names; do
    i=$((i+1))
    net=$(read_config "$n" net_mode) || net=unknown
    if is_running "$n"; then running=yes; else running=no; fi
    mark=""
    [ "$n" = "$saved" ] && mark="  (上次选择)"
    log "$(printf '  %2d) %-20s net=%-5s running=%-3s%s' "$i" "$n" "$net" "$running" "$mark")"
  done
  if [ -n "$saved" ]; then
    printf '选择要安装打补丁 DSH 的容器 [1-%d，回车=%s]: ' "$i" "$saved" >&2
  else
    printf '选择要安装打补丁 DSH 的容器 [1-%d 或名称]: ' "$i" >&2
  fi
  pick=""
  IFS= read -r pick || true
  pick=$(printf '%s' "$pick" | tr -d '\r')
  if [ -z "$pick" ]; then
    [ -n "$saved" ] || die "未选择容器（非交互环境请用 --container <name>）" 2
    pick=$saved
  fi
  case "$pick" in
    *[!0-9]*)
      valid_name "$pick" || die "invalid container name: $pick" 4
      [ -f "$(CONF "$pick")" ] || die "container not found: $pick" 3
      printf '%s' "$pick" ;;
    *)
      if [ "$pick" -lt 1 ] || [ "$pick" -gt "$i" ]; then
        die "invalid choice: $pick (expected 1-$i)" 2
      fi
      printf '%s' "$(printf '%s\n' "$names" | sed -n "${pick}p")" ;;
  esac
}

resolve_target_container() {
  local names count saved
  if [ -n "$CONTAINER" ]; then
    valid_name "$CONTAINER" || die "unsafe container name: $CONTAINER" 4
    [ -f "$(CONF "$CONTAINER")" ] || die "container not found: $CONTAINER (run: scan)" 3
    printf '%s' "$CONTAINER"; return 0
  fi
  names=$(container_names)
  [ -n "$names" ] || die "no installed Droidspaces containers found under $WORKSPACE/Containers" 3
  count=$(printf '%s\n' "$names" | grep -c . || true)
  saved=$(saved_or_die)
  if [ -t 0 ]; then
    # interactive root shell: always show the scanned list and let the user pick
    pick_container
  elif [ -n "$saved" ]; then
    printf '%s' "$saved"
  elif [ "$count" -eq 1 ]; then
    log "only one container installed: $names"
    printf '%s' "$names"
  else
    pick_container
  fi
}

# ---------------------------------------------------------------- scan
cmd_scan() {
  local names saved name cfg net running selected engine first=1
  names=$(container_names)
  if [ -z "$names" ]; then
    if [ "$JSON" = 1 ]; then printf '[]\n'; else log "no installed containers under $WORKSPACE/Containers"; fi
    return 0
  fi
  saved=$(load_selection 2>/dev/null || true)
  if [ "$JSON" = 1 ]; then printf '['; else
    printf '%-20s %-6s %-8s %-8s %s\n' NAME NET RUNNING ENGINE SELECTED
  fi
  for name in $names; do
    cfg=$(CONF "$name")
    net=$(read_config "$name" net_mode) || net=unknown
    if is_running "$name"; then running=true; else running=false; fi
    if [ "$name" = "$saved" ]; then selected=true; mark='*'; else selected=false; mark=''; fi
    engine=$(engine_state "$name")
    if [ "$JSON" = 1 ]; then
      [ "$first" = 1 ] || printf ','
      first=0
      printf '{"name":"%s","netMode":"%s","running":%s,"selected":%s,"engine":"%s","config":"%s"}' \
        "$name" "$net" "$running" "$selected" "$engine" "$cfg"
    else
      printf '%-20s %-6s %-8s %-8s %s\n' "$name" "$net" "$running" "$engine" "$mark"
    fi
  done
  if [ "$JSON" = 1 ]; then printf ']\n'; else log "-- tip: $CLI show --json lists RUNNING containers only; this list comes from Containers/*/container.config"; fi
}

cmd_select() { # [<name>]
  local name
  if [ $# -ge 1 ]; then
    name=$1
    valid_name "$name" || die "unsafe container name: $name" 4
    [ -f "$(CONF "$name")" ] || die "container not found: $name (run: scan)" 3
  else
    name=$(pick_container)
  fi
  if [ "$DRY_RUN" = 1 ]; then log "DRY-RUN: would select '$name'"; return 0; fi
  printf '%s\n' "$name" > "$(selected_file)"
  log "selected: $name — next: $0 install <rootfs.tar.xz>"
}

# ---------------------------------------------------------------- unit
unit_text() { # <name> <port>
  local phone_arg=""
  [ "$PHONE" = 1 ] && phone_arg=" --patch /opt/dsh-app/phone/phone.patch.yml"
  cat <<EOF
[Unit]
Description=DSH Go patched engine (Droidspaces sidecar: $1)
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
RuntimeDirectory=dsh-go
RuntimeDirectoryPreserve=yes
WorkingDirectory=/root
Environment=HOME=/root USER=root LOGNAME=root SHELL=/bin/bash NO_COLOR=1
Environment=DSH_HOME=/root/.dsh
Environment=PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin
Environment=LANG=C.UTF-8 TERM=xterm-256color TMPDIR=/tmp
Environment=XDG_DATA_DIRS=/usr/local/share:/usr/share
Environment=pnpm_config_registry=https://registry.npmmirror.com/
Environment=NODE_OPTIONS=--dns-result-order=ipv4first
Environment=UV_USE_IO_URING=0 NARB_DISABLE_NATIVE_CACHE=1
ExecStartPre=/bin/sh -c 'mkdir -p /run/dsh-go; : > $UNIT_LOG'
ExecStart=/bin/sh -c 'exec /usr/local/bin/dsh web --patch $DSH_WEB_PATCH$phone_arg --host 127.0.0.1 --port $2 --no-open >> $UNIT_LOG 2>&1'
Restart=on-failure
RestartSec=2

[Install]
WantedBy=multi-user.target
EOF
}

cmd_unit() { unit_text "$1" "$PORT"; }

# ---------------------------------------------------------------- install
resolve_archive() { # [arg] -> archive path
  local arg=${1:-} cand
  if [ -n "$arg" ]; then
    [ -f "$arg" ] || die "engine archive not found: $arg" 3
    printf '%s' "$arg"; return 0
  fi
  for cand in "${DSH_ROOTFS_ARCHIVE:-}" "$SCRIPT_DIR"/rootfs-*.tar.xz "$WORKSPACE"/rootfs-*.tar.xz /sdcard/Download/rootfs-*.tar.xz; do
    [ -n "$cand" ] || continue
    if [ -f "$cand" ]; then printf '%s' "$cand"; return 0; fi
  done
  die "engine archive not found: pass rootfs-<abi>.tar.xz as argument or set DSH_ROOTFS_ARCHIVE" 3
}

cmd_install() { # [<archive>] — scan -> pick -> install
  local archive name saved
  archive=$(resolve_archive "${1:-}")
  name=$(resolve_target_container)
  saved=$(saved_or_die)
  if [ "$DRY_RUN" = 1 ]; then
    log "DRY-RUN: would select '$name'"
  else
    log "selected: $name"
  fi
  log "auto-install patched DSH into container: $name"
  cmd_deploy "$name" "$archive"
  if [ "$DRY_RUN" = 0 ] && [ "$name" != "$saved" ]; then
    printf '%s\n' "$name" > "$(selected_file)"
  fi
}

# ---------------------------------------------------------------- deploy
cmd_deploy() {
  local name=$1 archive=$2 root stage list member m p
  valid_name "$name" || die "unsafe container name: $name" 4
  [ -f "$(CONF "$name")" ] || die "container not found: $name (run: scan)" 3
  [ -f "$archive" ] || die "engine archive not found: $archive" 3
  if [ -n "$EXPECT_SHA" ]; then
    need sha256sum
    local actual
    actual=$(sha256sum "$archive" | cut -d' ' -f1)
    [ "$actual" = "$EXPECT_SHA" ] || die "rootfsSha256 mismatch: got $actual, expected $EXPECT_SHA (see runtime/out/<abi>/assets/runtime/manifest.json)" 4
    log "archive sha256: $actual"
  fi
  need tar; xz_tool >/dev/null || die "no xz decompressor" 3

  local net; net=$(read_config "$name" net_mode) || net=unknown
  if [ "$net" != host ]; then
    if [ "$SET_HOST_NET" = 1 ]; then
      local cfg; cfg=$(CONF "$name")
      log "setting net_mode=host in $cfg (backup: $cfg.bak-dshgo)"
      if [ "$DRY_RUN" = 0 ]; then
        cp -a "$cfg" "$cfg.bak-dshgo"
        if grep -q '^net_mode=' "$cfg"; then sed -i 's/^net_mode=.*/net_mode=host/' "$cfg"
        else printf 'net_mode=host\n' >> "$cfg"; fi
      fi
      if is_running "$name"; then cli --name="$name" restart || die "restart after net_mode change failed" 5; fi
      net=host
    else
      die "container '$name' is net_mode=$net, but DSH binds 127.0.0.1 only and the App's loopback fence requires a shared network stack. Re-run with --set-host-net (backs up container.config and restarts the container), or switch it to Host mode in the Droidspaces app." 3
    fi
  fi

  if ! is_running "$name"; then
    log "container '$name' is stopped; starting it"
    cli --name="$name" start || die "start failed" 5
  fi

  root=$(container_root "$name") || die "cannot locate a writable rootfs for '$name' (start the container first; sparse images are mounted at /mnt/Droidspaces/<name>)" 3
  [ -d "$root" ] || die "rootfs not a directory: $root" 3
  log "rootfs: $root"

  # Only engine-owned members are extracted; refuse absolute / traversal names.
  stage="$WORKSPACE/.dsh-go-stage/$name"
  list="$stage/members.txt"
  rm -rf "$stage"; mkdir -p "$stage/payload"
  xz_decompress "$archive" | tar -tf - > "$stage/all-members.txt" 2>/dev/null || die "cannot list archive (needs xz + tar)" 5
  : > "$stage/members.txt.tmp"
  while IFS= read -r member; do
    m=$member
    # toybox/busybox `tar -t` prints symlink/hardlink targets after the member
    # (`name -> target`, `name link to target`). Validate only the member path;
    # a relative link target such as ../../usr/bin/mawk is legal inside a rootfs.
    case "$m" in *' -> '*) m=${m%% -> *} ;; esac
    case "$m" in *' link to '*) m=${m%% link to *} ;; esac
    while :; do case "$m" in ./*) m=${m#./} ;; *) break ;; esac; done
    case "$m" in /*|*'..'*) die "unsafe archive member: $member" 4 ;; esac
    for p in $ENGINE_PATHS; do
      case "$m" in "$p"|"$p"/*) printf '%s\n' "$m" >> "$stage/members.txt.tmp"; break ;; esac
    done
  done < "$stage/all-members.txt"
  [ -s "$stage/members.txt.tmp" ] || die "archive contains none of ENGINE_PATHS — wrong tarball? expected rootfs-<abi>.tar.xz from runtime/out/<abi>/assets/runtime/" 4
  mv "$stage/members.txt.tmp" "$list"
  log "engine members: $(wc -l < "$list" | tr -d ' ')"

  if [ "$DRY_RUN" = 1 ]; then
    if [ "$DESKTOP" = 1 ]; then
      log "DRY-RUN: would extract engine layer to $root, write /etc/systemd/system/$UNIT_NAME and /usr/share/applications/dsh-go.desktop"
    else
      log "DRY-RUN: would extract engine layer to $root and write /etc/systemd/system/$UNIT_NAME (desktop entry disabled)"
    fi
    [ "$PHONE" = 1 ] || log "DRY-RUN: phone bridge disabled (--no-phone)"
    unit_text "$name" "$PORT" >&2
    return 0
  fi

  if have_gnu_tar; then
    xz_decompress "$archive" | tar -xf - -C "$stage/payload" -T "$list" \
      || die "extract failed (GNU tar with -T)" 5
  else
    log "tar is not GNU tar; extracting full archive to staging and copying only ENGINE_PATHS"
    xz_decompress "$archive" | tar -xf - -C "$stage/payload" \
      || die "extract failed (non-GNU tar full extract)" 5
  fi
  # /opt/dsh-go must exist even if the archive has no standalone dir member.
  mkdir -p "$stage/payload/opt/dsh-go" "$stage/payload/etc/dsh-app"
  if have_gnu_tar; then
    cp -a "$stage/payload/." "$root/" || die "copy engine layer into rootfs failed" 5
  else
    # never copy base-layer files onto an existing distro
    for p in $ENGINE_PATHS; do
      if [ -e "$stage/payload/$p" ] || [ -L "$stage/payload/$p" ]; then
        mkdir -p "$root/$(dirname "$p")"
        rm -rf "$root/$p"
        cp -a "$stage/payload/$p" "$root/$p" || die "copy $p into rootfs failed" 5
      fi
    done
  fi
  [ -x "$root/usr/local/bin/dsh" ] || chmod 0755 "$root/usr/local/bin/dsh" 2>/dev/null || true
  [ -f "$root$DSH_WEB_PATCH" ] || die "missing $DSH_WEB_PATCH in engine layer" 4
  [ -d "$root/opt/dsh-go/dsh-go-bridge" ] || die "missing /opt/dsh-go/dsh-go-bridge in engine layer" 4

  if [ "$PHONE" = 1 ]; then
    # Android phone bridge (手机操控): the App's native PhoneBridge owns accessibility and
    # system APIs; this container-side relay forwards MCP stdio to the App over loopback TCP.
    # bridge.json is written by the App at runtime (0600); until then the relay exits and the
    # MCP client retries, so the DSH service still starts cleanly.
    mkdir -p "$root/opt/dsh-app/phone" "$root/var/lib/dsh-app/phone"
    cat > "$root/opt/dsh-app/phone/relay.cjs" <<'PHONE_RELAY_EOF'
#!/usr/bin/env node
'use strict'
const fs = require('fs')
const net = require('net')

const CONFIG = process.argv[2] || '/var/lib/dsh-app/phone/bridge.json'
function say (line) { try { process.stderr.write('[phone-relay] ' + line + '\n') } catch (e) {} }

let cfg
try {
  cfg = JSON.parse(fs.readFileSync(globalThis[Symbol.for('dsh.go.direct')]?.toHost(CONFIG) ?? CONFIG, 'utf8'))
} catch (e) {
  say('phone control is not available (' + CONFIG + ': ' + (e.code || e.message) + ')')
  process.exit(1)
}
const targets = []
if (typeof cfg.abstract === 'string' && cfg.abstract) targets.push({ path: '\0' + cfg.abstract, what: 'unix @' + cfg.abstract })
if (Number.isInteger(cfg.tcpPort) && cfg.tcpPort > 0) targets.push({ host: '127.0.0.1', port: cfg.tcpPort, what: 'tcp 127.0.0.1:' + cfg.tcpPort })

process.stdout.on('error', function (e) { process.exit(e.code === 'EPIPE' ? 0 : 1) })

function attempt (i) {
  if (i >= targets.length) { say('phone bridge unreachable'); process.exit(1) }
  const t = targets[i]
  const sock = net.connect(t.port ? { host: t.host, port: t.port } : { path: t.path })
  let up = false
  const timer = setTimeout(function () { sock.destroy(new Error('connect timeout')) }, 3000)
  sock.once('connect', function () {
    up = true
    clearTimeout(timer)
    if (sock.setNoDelay) sock.setNoDelay(true)
    sock.write(JSON.stringify({ dshPhone: 1, token: String(cfg.token || '') }) + '\n')
    process.stdin.pipe(sock)
    sock.pipe(process.stdout)
  })
  sock.on('error', function (e) {
    clearTimeout(timer)
    if (!up) { say(t.what + ': ' + (e.code || e.message)); attempt(i + 1); return }
    say('bridge connection error: ' + (e.code || e.message))
    process.exit(1)
  })
  sock.on('close', function () { if (up) process.exit(0) })
}
attempt(0)
PHONE_RELAY_EOF
    chmod 0755 "$root/opt/dsh-app/phone/relay.cjs"
    cat > "$root/opt/dsh-app/phone/phone.patch.yml" <<'PHONE_PATCH_EOF'
# dsh-app: phone control overlay for the Droidspaces container engine.
# relay.cjs connects to the App's loopback bridge; the MCP client keeps retrying so
# reopening the App restores tools without restarting DSH inside the container.
- insert:
    - id: dsh-app-phone
      name: '@deepseek-ai/dsh-mcp-client'
      config:
        serverName: phone
        transport: stdio
        command: !!js process.execPath
        args:
          - /opt/dsh-app/phone/relay.cjs
          - /var/lib/dsh-app/phone/bridge.json
        env:
          NODE_OPTIONS: !!js (process.env.NODE_OPTIONS || '').split(/\s+/).filter(a => a && !(a.startsWith('--import=') && a.endsWith('proot-dns.mjs'))).join(' ')
        toolCallTimeoutMs: 660000
        failOnStartupError: false
        reconnect:
          maxAttempts: 1000000
PHONE_PATCH_EOF
    chmod 0644 "$root/opt/dsh-app/phone/phone.patch.yml"
    chmod 0755 "$root/var/lib/dsh-app" "$root/var/lib/dsh-app/phone" 2>/dev/null || true
    log "wrote phone bridge files: /opt/dsh-app/phone (auto Android bridge)"

  else
    log "phone bridge disabled (--no-phone)"
  fi

  # systemd unit (fall back to a plain script for non-systemd inits)
  if [ -d "$root/etc/systemd/system" ] || [ -d "$root/usr/lib/systemd/system" ]; then
    unit_text "$name" "$PORT" > "$root/etc/systemd/system/$UNIT_NAME"
    log "wrote $root/etc/systemd/system/$UNIT_NAME"
  else
    die "no systemd unit directory in rootfs (OpenRC/runit need a service script — see README)" 3
  fi

  # Desktop launcher for container GUI app menus (KDE/GNOME/XFCE), optional.
  # The wrapper reads the current one-time login link from web.log on each
  # launch, so it keeps working after the container/engine restarts.
  if [ "$DESKTOP" = 1 ]; then
  mkdir -p "$root/usr/local/bin" "$root/usr/share/applications" "$root/usr/share/icons/hicolor/scalable/apps"
  cat > "$root/usr/local/bin/dsh-go-open" <<'DESKTOP_WRAPPER_EOF'
#!/bin/sh
LOG=${DSH_GO_WEB_LOG:-/run/dsh-go/web.log}
url=""
i=0
while [ "$i" -lt 90 ]; do
  if [ "$i" -eq 0 ] && command -v systemctl >/dev/null 2>&1 && ! systemctl is-active --quiet dsh-go.service >/dev/null 2>&1; then
    systemctl reset-failed dsh-go.service >/dev/null 2>&1 || true
    systemctl start dsh-go.service >/dev/null 2>&1 \
      || sudo -n systemctl start dsh-go.service >/dev/null 2>&1 \
      || true
  fi
  if [ -r "$LOG" ]; then
    url=$(sed -n 's/^dsh web: \(http:\/\/127\.0\.0\.1:[0-9][0-9]*\/[^ ]*\).*/\1/p' "$LOG" 2>/dev/null | tail -n 1)
  fi
  [ -n "$url" ] && break
  i=$((i + 1))
  sleep 1
done
if [ -z "$url" ]; then
  msg="DSH 引擎没有启动，找不到 dsh web 地址。可运行 systemctl status dsh-go.service 查看。"
  if command -v notify-send >/dev/null 2>&1; then notify-send "DSH" "$msg" >/dev/null 2>&1 || true; fi
  if command -v kdialog >/dev/null 2>&1; then kdialog --error "$msg" >/dev/null 2>&1 || true
  elif command -v zenity >/dev/null 2>&1; then zenity --error --text="$msg" >/dev/null 2>&1 || true
  fi
  printf '%s\n' "$msg" >&2
  exit 1
fi
for opener in xdg-open sensible-browser x-www-browser firefox chromium chromium-browser google-chrome konqueror; do
  if command -v "$opener" >/dev/null 2>&1; then
    exec "$opener" "$url" >/dev/null 2>&1
  fi
done
msg="找不到可用浏览器，请手动打开：$url"
if command -v notify-send >/dev/null 2>&1; then notify-send "DSH" "$msg" >/dev/null 2>&1 || true; fi
if command -v kdialog >/dev/null 2>&1; then kdialog --error "$msg" >/dev/null 2>&1 || true
elif command -v zenity >/dev/null 2>&1; then zenity --error --text="$msg" >/dev/null 2>&1 || true
fi
printf '%s\n' "$msg" >&2
exit 1
DESKTOP_WRAPPER_EOF
  chmod 0755 "$root/usr/local/bin/dsh-go-open"
  cat > "$root/usr/share/applications/dsh-go.desktop" <<'DESKTOP_ENTRY_EOF'
[Desktop Entry]
Type=Application
Name=DSH
Name[zh_CN]=DSH
GenericName=DSH Web UI
Comment=Open DSH Web UI in this container
Exec=/usr/local/bin/dsh-go-open
Icon=dsh-go
Terminal=false
Categories=Network;Utility;Development;
Keywords=DSH;AI;Chat;
StartupNotify=true
DESKTOP_ENTRY_EOF
  chmod 0644 "$root/usr/share/applications/dsh-go.desktop"
  cat > "$root/usr/share/icons/hicolor/scalable/apps/dsh-go.svg" <<'DESKTOP_ICON_EOF'
<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 128 128">
  <rect width="128" height="128" rx="28" fill="#1f6feb"/>
  <text x="64" y="79" font-family="sans-serif" font-size="38" font-weight="700" fill="#ffffff" text-anchor="middle">DSH</text>
  <circle cx="100" cy="28" r="10" fill="#7ee787"/>
</svg>
DESKTOP_ICON_EOF
  chmod 0644 "$root/usr/share/icons/hicolor/scalable/apps/dsh-go.svg"
  log "wrote desktop entry: /usr/share/applications/dsh-go.desktop"
  else
    log "desktop entry disabled (--no-desktop)"
  fi

  if [ "$NO_ENABLE" = 0 ]; then
    local refresh_desktop=""
    if [ "$DESKTOP" = 1 ]; then
      refresh_desktop=" && { command -v update-desktop-database >/dev/null 2>&1 && update-desktop-database -q /usr/share/applications || true; }"
    fi
    in_container "$name" "systemctl daemon-reload && systemctl enable $UNIT_NAME && systemctl restart $UNIT_NAME$refresh_desktop" \
      || die "systemctl enable/restart $UNIT_NAME failed; read the container log" 5
  fi
  rm -rf "$stage"
  log "deployed. Next: $0 token $name ; then register an SSH 'only connect' host in dsh-Go."
}

# ---------------------------------------------------------------- ssh
cmd_enable_ssh() {
  local name=$1
  valid_name "$name" || die "unsafe container name: $name" 4
  valid_port "$SSH_PORT" || die "invalid --ssh-port: $SSH_PORT" 2
  is_running "$name" || die "container '$name' is not running" 3
  log "enabling loopback sshd on 127.0.0.1:$SSH_PORT inside '$name'"
  in_container "$name" "command -v sshd >/dev/null || { echo 'install openssh-server inside the container first' >&2; exit 1; }; mkdir -p /etc/ssh/sshd_config.d /run/sshd; printf 'Port $SSH_PORT\\nListenAddress 127.0.0.1\\nPermitRootLogin yes\\n' > /etc/ssh/sshd_config.d/dsh-go.conf; (systemctl enable ssh >/dev/null 2>&1 || systemctl enable sshd >/dev/null 2>&1 || true); (systemctl restart ssh 2>/dev/null || systemctl restart sshd 2>/dev/null || /usr/sbin/sshd -p $SSH_PORT)" \
    || die "sshd setup failed" 5
  log "set a root password (passwd) or install an authorized key inside the container, then use SSH 'only connect'."
}

# ---------------------------------------------------------------- lifecycle
cmd_lifecycle() {
  local action=$1 name=$2
  valid_name "$name" || die "unsafe container name: $name" 4
  cli --name="$name" "$action" || die "$action $name failed" 5
}

cmd_status() {
  local name=$1
  valid_name "$name" || die "unsafe container name: $name" 4
  log "-- backend --"
  cli show --json || true
  log "-- engine unit --"
  in_container "$name" "systemctl is-active $UNIT_NAME 2>/dev/null; systemctl status $UNIT_NAME --no-pager -n 5 2>/dev/null" || true
  log "-- health --"
  in_container "$name" "if command -v curl >/dev/null 2>&1; then curl -s -o /dev/null -w 'GET / -> %{http_code}\\n' http://127.0.0.1:$PORT/; elif command -v wget >/dev/null 2>&1; then wget -S -O /dev/null http://127.0.0.1:$PORT/ 2>&1 | head -n 1; else echo 'no curl/wget in container'; fi" || true
}

cmd_token() {
  local name=$1 line token
  valid_name "$name" || die "unsafe container name: $name" 4
  line=$(in_container "$name" 'if ! systemctl is-active --quiet dsh-go.service 2>/dev/null; then mkdir -p /run/dsh-go; : > /run/dsh-go/web.log 2>/dev/null || true; systemctl reset-failed dsh-go.service >/dev/null 2>&1 || true; systemctl start dsh-go.service >/dev/null 2>&1 || true; fi; i=0; while [ $i -lt 40 ]; do L=$(grep "^dsh web: " /run/dsh-go/web.log 2>/dev/null | tail -n 1); if [ -n "$L" ]; then printf "%s\n" "$L"; exit 0; fi; i=$((i+1)); sleep 2; done; exit 3') || line=""
  if [ -z "$line" ]; then
    in_container "$name" "echo '-- dsh-go.service --'; systemctl is-active $UNIT_NAME 2>&1 || true; systemctl status $UNIT_NAME --no-pager -l -n 20 2>&1 || true; echo '-- web.log --'; tail -n 60 $UNIT_LOG 2>&1 || true; echo '-- files --'; ls -l /usr/local/bin/dsh /opt/node/bin/node /etc/dsh-app/dsh-web.patch.yml 2>&1 || true" >&2 || true
    die "no 'dsh web:' line in $UNIT_LOG after 80s (engine did not start; see diagnostics above)" 3
  fi
  token=$(printf '%s\n' "$line" | sed -n 's|^dsh web: http://127\.0\.0\.1:[0-9]*/?token=\([A-Za-z0-9_-]*\).*|\1|p')
  [ -n "$token" ] || die "cannot parse token from: $line" 3
  printf 'DSH 登录令牌: %s\n' "$token"
  printf '实例启动链接: %s\n' "$line"
  printf '\n在 dsh-Go「设置 › 远程主机 › 添加 SSH 主机」中：\n'
  printf '  主机 127.0.0.1  端口 %s  用户名 root\n' "$SSH_PORT"
  printf '  实例管理: 只连接  远端 DSH 端口: %s  DSH 登录令牌: %s\n' "$PORT" "$token"
  printf '  并关闭「设置 › 本机引擎 › 打开 App 时自动启动」以免抢占 %s\n' "$PORT"
}

# ---------------------------------------------------------------- dispatch
case "$CMD" in
  check)       cmd_check ;;
  scan)        cmd_scan ;;
  unit)        [ $# -ge 1 ] || usage; cmd_unit "$1" ;;
  select)      cmd_select "$@" ;;
  install)     cmd_install "$@" ;;
  deploy)      [ $# -ge 2 ] || usage; cmd_deploy "$1" "$2" ;;
  enable-ssh)  [ $# -ge 1 ] || usage; cmd_enable_ssh "$1" ;;
  start|stop|restart) [ $# -ge 1 ] || usage; cmd_lifecycle "$CMD" "$1" ;;
  status)      [ $# -ge 1 ] || usage; cmd_status "$1" ;;
  token)       [ $# -ge 1 ] || usage; cmd_token "$1" ;;
  *)           usage ;;
esac
