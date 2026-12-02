#!/bin/sh
# Silent in-place updater for the Linux collectors. Prints nothing; logs to a file; exit code only.
#   sh agent-maint.sh [--check-only] [--where]
# Finds the collector itself: from the running process, then the service, then a file search.
# --where prints (only) what it found: host, binary, folder, service, version, config.
# Works with systemd / SysV / OpenRC; curl or wget; x86_64 and aarch64. Config and state are never touched.
REPO=mayankfct/log-collector-releases
KNOWN="linux-collector rocky-collector centos7-collector oraclelinux-collector log-collector"
CHECK_ONLY=0; WHERE=0
for a in "$@"; do
  case "$a" in
    --check-only) CHECK_ONLY=1 ;;
    --where) WHERE=1 ;;
  esac
done

STATE=/var/lib/log-collector/maint
mkdir -p "$STATE" 2>/dev/null || STATE=/var/tmp
LOG=$STATE/maint.log
RUN=/var/tmp/.am.$$; T=
SD=$(cd "$(dirname "$0")" 2>/dev/null && pwd); [ -w "$SD" ] || SD=/var/tmp
log() { l="$(date '+%Y-%m-%d %H:%M:%S') $*"; echo "$l" >> "$LOG" 2>/dev/null; echo "$l" >> "$RUN" 2>/dev/null; }
# one report file per host, next to the script, for the person running it to send back
finish() {
  rc=$?
  { echo "host: $(hostname)"; echo "exit_code: $rc"; cat "$RUN" 2>/dev/null; } > "$SD/agent-maint-$(hostname).txt" 2>/dev/null
  rm -f "$RUN"; [ -n "$T" ] && rm -rf "$T"
}
trap finish EXIT
exec 3>&1 >/dev/null 2>&1          # fd 3 = real stdout, used only by --where
die() { log "ABORT: $*"; [ "$WHERE" -eq 1 ] && echo "not found: $*" >&3; exit "${2:-1}"; }
[ "$(id -u)" -eq 0 ] || die "not root"

is_known() { for k in $KNOWN; do [ "$1" = "$k" ] && return 0; done; return 1; }

# 1. a running process: /proc/<pid>/exe tells the real path, wherever it was installed
BIN=; PID=
for d in /proc/[0-9]*; do
  e=$(readlink "$d/exe" 2>/dev/null) || continue
  e=${e% (deleted)}
  if is_known "${e##*/}"; then BIN=$e; PID=${d#/proc/}; break; fi
done
# 2. the standard location, PATH, then a search of the local disks
if [ -z "$BIN" ]; then
  for n in $KNOWN; do
    for c in /usr/local/bin/$n "$(command -v $n 2>/dev/null)"; do
      [ -n "$c" ] && [ -x "$c" ] && { BIN=$c; break 2; }
    done
  done
fi
if [ -z "$BIN" ]; then
  for n in $KNOWN; do
    c=$(find / -xdev \( -path /proc -o -path /sys -o -path /var/lib/docker \) -prune -o -type f -name "$n" -perm -u+x -print 2>/dev/null | head -1)
    [ -n "$c" ] && { BIN=$c; break; }
  done
fi
[ -n "$BIN" ] || die "no collector found on this host"
NAME=${BIN##*/}
DIR=${BIN%/*}

# the service that runs it
SVC=
if command -v systemctl >/dev/null 2>&1 && [ -d /run/systemd/system ]; then
  INIT=systemd
  for u in $(systemctl list-unit-files --type=service --no-legend 2>/dev/null | awk '{print $1}' | grep -i collector); do
    if systemctl show "$u" -p ExecStart 2>/dev/null | grep -q "$NAME"; then SVC=$u; break; fi
  done
  [ -z "$SVC" ] && systemctl cat "$NAME" >/dev/null 2>&1 && SVC=$NAME
elif command -v rc-service >/dev/null 2>&1; then
  INIT=openrc; [ -x /etc/init.d/$NAME ] && SVC=$NAME
else
  INIT=sysv; [ -x /etc/init.d/$NAME ] && SVC=$NAME
fi

CUR=$("$BIN" --version 2>/dev/null | awk '{print $NF}')
CONF=$(ls /etc/log-collector/agent.toml /etc/$NAME/agent.toml 2>/dev/null | head -1)
log "found binary=$BIN service=${SVC:-none} init=$INIT version=$CUR config=${CONF:-unknown}"
if [ "$WHERE" -eq 1 ]; then
  {
    echo "host:     $(hostname)"
    echo "binary:   $BIN"
    echo "folder:   $DIR"
    echo "service:  ${SVC:-not found} ($INIT)"
    echo "version:  ${CUR:-unknown}"
    echo "running:  ${PID:+yes, pid $PID}${PID:-no}"
    echo "config:   ${CONF:-not found}"
  } >&3
  exit 0
fi
[ -n "$SVC" ] || die "service for $BIN not found"

case "$(uname -m)" in
  x86_64|amd64)  ARCH=x86_64 ;;
  aarch64|arm64) ARCH=aarch64 ;;
  *) die "unsupported CPU $(uname -m)" ;;
esac
ASSET=$NAME-linux-$ARCH

# kernels older than 3.2 (RHEL 6) need the legacy build, which this release does not carry
KMAJ=$(uname -r | cut -d. -f1); KMIN=$(uname -r | cut -d. -f2 | tr -cd '0-9')
if [ "$KMAJ" -lt 3 ] 2>/dev/null || { [ "$KMAJ" -eq 3 ] && [ "${KMIN:-0}" -lt 2 ]; } 2>/dev/null; then
  die "kernel $(uname -r) is too old for this build: use the legacy build, no change made" 2
fi

if command -v curl >/dev/null 2>&1; then
  dl()  { curl -fsSL -m 300 -o "$2" "$1"; }
  tag() { curl -sSI -m 20 -o /dev/null -w '%{redirect_url}' "https://github.com/$REPO/releases/latest" | sed 's#.*/##' | tr -d '\r\n'; }
elif command -v wget >/dev/null 2>&1; then
  dl()  { wget -q -T 300 -O "$2" "$1"; }
  tag() { wget -q -S --spider --max-redirect=0 "https://github.com/$REPO/releases/latest" 2>&1 | grep -i '^ *location:' | head -1 | sed 's#.*/##' | tr -d '\r\n '; }
else
  die "neither curl nor wget"
fi
sha() {
  if command -v sha256sum >/dev/null 2>&1; then sha256sum "$1" | awk '{print $1}'
  elif command -v shasum >/dev/null 2>&1; then shasum -a 256 "$1" | awk '{print $1}'
  else openssl dgst -sha256 "$1" | awk '{print $NF}'; fi
}

case "$INIT" in
  systemd)
    svc_stop()   { systemctl stop "$SVC"; }
    svc_start()  { systemctl start "$SVC"; }
    svc_active() { systemctl is-active --quiet "$SVC"; } ;;
  openrc)
    svc_stop()   { rc-service "$SVC" stop; }
    svc_start()  { rc-service "$SVC" start; }
    svc_active() { rc-service "$SVC" status | grep -q started; } ;;
  *)
    svc_stop()   { service "$SVC" stop || /etc/init.d/$SVC stop; }
    svc_start()  { service "$SVC" start || /etc/init.d/$SVC start; }
    svc_active() { service "$SVC" status || /etc/init.d/$SVC status; } ;;
esac

LATEST=$(tag); LATEST=${LATEST#v}
[ -n "$LATEST" ] || die "could not read the latest release (no route to github.com?)"
log "installed=$CUR latest=$LATEST collector=$NAME arch=$ARCH"

if [ "$CUR" = "$LATEST" ]; then
  # file is current; restart only if the running process is older than the file
  if [ -n "$PID" ] && [ "$(stat -c %Y "$BIN" 2>/dev/null || echo 0)" -gt "$(stat -c %Y /proc/$PID 2>/dev/null || echo 0)" ]; then
    [ "$CHECK_ONLY" -eq 1 ] && { log "check-only: restart needed"; exit 0; }
    log "file is current, process is older: restarting"
    svc_stop; svc_start; sleep 5
    svc_active && log "restarted OK" || die "service not active after restart"
  else
    log "up to date"
  fi
  exit 0
fi
[ "$CHECK_ONLY" -eq 1 ] && { log "check-only: update available $CUR -> $LATEST"; exit 0; }

FREE=$(df -Pm "$DIR" | awk 'NR==2{print $4}')
[ "${FREE:-0}" -ge 100 ] || die "less than 100 MB free in $DIR"

T=$(mktemp -d 2>/dev/null) || { T=/var/tmp/lc-m.$$; mkdir -p "$T"; }
URL=https://github.com/$REPO/releases/download/v$LATEST
dl "$URL/$ASSET" "$T/$ASSET" || die "download of $ASSET failed"
dl "$URL/SHA256SUMS" "$T/SUMS" || die "download of SHA256SUMS failed"
WANT=$(grep " $ASSET\$" "$T/SUMS" | awk '{print $1}')
[ -n "$WANT" ] && [ "$WANT" = "$(sha "$T/$ASSET")" ] || die "hash mismatch, no change made"
chmod 0755 "$T/$ASSET"
"$T/$ASSET" --version >/dev/null 2>&1 || die "downloaded binary does not run here, no change made"

cp -p "$BIN" "$STATE/$NAME.prev" 2>/dev/null
svc_stop
cp "$T/$ASSET" "$BIN.new" && chmod 0755 "$BIN.new" && mv -f "$BIN.new" "$BIN"
svc_start
sleep 6
if svc_active; then
  log "updated $CUR -> $("$BIN" --version | awk '{print $NF}')"
else
  log "service not active after update: rolling back"
  svc_stop; cp -p "$STATE/$NAME.prev" "$BIN"; svc_start
  die "rolled back to $CUR"
fi
exit 0
