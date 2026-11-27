#!/usr/bin/env bash
# Route a rooted (Magisk) Android device's traffic through Burp Suite over USB.
#
# Usage: ./burp-android.sh [-s SERIAL] [-p PORT] [-H HOST] <command> [args]
#
# Options:
#   -s SERIAL      adb device serial (only needed if several devices are connected;
#                  with one device it is picked automatically). See: adb devices
#   -p PORT        Burp proxy port (default 8080; same port is used on the device)
#   -H HOST        Burp proxy host on this machine (default 127.0.0.1)
#
# Commands:
#   setup          cert + on + test (the usual one-shot)
#   cert [FILE]    install Burp's CA as a system cert. Without FILE it is fetched
#                  live from the running Burp (avoids stale/regenerated CA mismatch)
#   on             adb reverse tunnel + set device proxy to Burp
#   off            clear device proxy + remove tunnel (do this before unplugging!)
#   reconnect      re-create the tunnel after replug/reboot (proxy setting persists)
#   status         show proxy, tunnel, and whether device trusts Burp's current CA
#   test           send HTTP + HTTPS CONNECT through the proxy from the device
#   uninstall      off + remove the Magisk module (reboot to fully clear)
#
# Examples:
#   ./burp-android.sh setup
#   ./burp-android.sh -s 0123456789ABCDEF -p 8081 setup

set -euo pipefail

BURP_HOST=127.0.0.1
BURP_PORT=8080
SERIAL=

usage() { sed -n '2,/^$/p' "$0" | sed 's/^# \{0,1\}//'; exit "${1:-1}"; }

while getopts ":s:p:H:h" o; do
  case $o in
    s) SERIAL=$OPTARG ;;
    p) BURP_PORT=$OPTARG ;;
    H) BURP_HOST=$OPTARG ;;
    h) usage 0 ;;
    *) usage ;;
  esac
done
shift $((OPTIND - 1))
DEVICE_PORT=$BURP_PORT
unset ANDROID_SERIAL   # only -s selects the device
HERE=$(cd "$(dirname "$0")" && pwd)
WORK=$(mktemp -d)
trap 'rm -rf "$WORK"' EXIT

log()  { printf '\e[32m[+]\e[0m %s\n' "$*"; }
warn() { printf '\e[33m[!]\e[0m %s\n' "$*" >&2; }
die()  { printf '\e[31m[x]\e[0m %s\n' "$*" >&2; exit 1; }

need() { command -v "$1" >/dev/null || die "missing dependency: $1"; }
need adb; need openssl; need curl

# All adb calls go to the selected device when -s is given
adb()  { command adb ${SERIAL:+-s "$SERIAL"} "$@"; }
dsh()  { adb shell "$@" | tr -d '\r'; }
dsu()  { adb shell "su -c '$*'" | tr -d '\r'; }

check_device() {
  local list n
  list=$(command adb devices | awk 'NR>1 && $2=="device" {print $1}')
  n=$(printf '%s' "$list" | grep -c . || true)
  if [ -n "$SERIAL" ]; then
    printf '%s\n' "$list" | grep -qxF "$SERIAL" || die "device '$SERIAL' not connected. Connected: ${list:-none}"
    return
  fi
  [ "$n" -ge 1 ] || die "no adb device connected"
  if [ "$n" -gt 1 ]; then
    printf '\e[31m[x]\e[0m multiple devices connected, pick one with -s SERIAL:\n' >&2
    command adb devices -l | awk 'NR>1 && $2=="device"' | sed 's/^/      /' >&2
    exit 1
  fi
}

check_root() {
  dsu id | grep -q 'uid=0' || die "device is not rooted / su denied (grant shell root in Magisk)"
}

check_burp() {
  curl -s -m 3 -x "$BURP_HOST:$BURP_PORT" http://burp/ -o /dev/null \
    || die "Burp not reachable at $BURP_HOST:$BURP_PORT (is it running? proxy listener enabled?)"
}

# Fetch Burp's live CA (DER) -> PEM named <subject_hash_old>.0 ; prints path
fetch_ca() {
  local src=${1:-}
  if [ -n "$src" ]; then
    [ -f "$src" ] || die "no such file: $src"
    openssl x509 -in "$src" -out "$WORK/ca.pem" 2>/dev/null \
      || openssl x509 -inform der -in "$src" -out "$WORK/ca.pem" \
      || die "not a valid certificate: $src"
  else
    check_burp
    curl -s -x "$BURP_HOST:$BURP_PORT" http://burp/cert -o "$WORK/ca.der"
    openssl x509 -inform der -in "$WORK/ca.der" -out "$WORK/ca.pem" || die "failed to parse Burp CA"
  fi
  local h; h=$(openssl x509 -in "$WORK/ca.pem" -noout -subject_hash_old)
  cp "$WORK/ca.pem" "$WORK/$h.0"
  echo "$WORK/$h.0"
}

cmd_cert() {
  check_device; check_root
  local f; f=$(fetch_ca "${1:-}")
  local name; name=$(basename "$f")
  log "CA: $(openssl x509 -in "$f" -noout -subject | sed 's/^subject=//')"
  log "SHA256: $(openssl x509 -in "$f" -noout -fingerprint -sha256 | cut -d= -f2)"
  mkdir -p "$HERE/certs"; cp "$f" "$HERE/certs/$name"
  log "saved copy: $HERE/certs/$name"
  adb push "$f" "/data/local/tmp/$name" >/dev/null
  adb push "$HERE/device/install-ca.sh" /data/local/tmp/install-ca.sh >/dev/null
  dsu "sh /data/local/tmp/install-ca.sh /data/local/tmp/$name"
  dsu "rm -f /data/local/tmp/$name /data/local/tmp/install-ca.sh"
  warn "force-stop/reopen apps that were already running (or reboot) so they pick up the new CA"
}

cmd_on() {
  check_device
  adb reverse "tcp:$DEVICE_PORT" "tcp:$BURP_PORT" >/dev/null
  dsh settings put global http_proxy "127.0.0.1:$DEVICE_PORT"
  log "tunnel device:$DEVICE_PORT -> host:$BURP_PORT, proxy set to 127.0.0.1:$DEVICE_PORT"
}

cmd_reconnect() {
  check_device
  adb reverse "tcp:$DEVICE_PORT" "tcp:$BURP_PORT" >/dev/null
  log "tunnel restored (device:$DEVICE_PORT -> host:$BURP_PORT)"
}

cmd_off() {
  check_device
  dsh settings put global http_proxy :0
  adb reverse --remove "tcp:$DEVICE_PORT" 2>/dev/null || true
  log "proxy cleared, tunnel removed"
}

cmd_status() {
  check_device
  echo "device:        $(dsh getprop ro.product.model) (Android $(dsh getprop ro.build.version.release), SDK $(dsh getprop ro.build.version.sdk))"
  echo "http_proxy:    $(dsh settings get global http_proxy)"
  echo "adb reverse:   $(adb reverse --list | tr '\n' ' ')"
  if curl -s -m 3 -x "$BURP_HOST:$BURP_PORT" http://burp/ -o /dev/null; then
    local f name live dev
    f=$(fetch_ca); name=$(basename "$f")
    live=$(sha256sum "$f" | cut -d' ' -f1)
    dev=$(dsh "sha256sum /system/etc/security/cacerts/$name 2>/dev/null" | cut -d' ' -f1)
    echo "burp:          up at $BURP_HOST:$BURP_PORT (CA $name)"
    if [ -z "$dev" ]; then echo "device CA:     MISSING -> run: $0 cert"
    elif [ "$dev" = "$live" ]; then echo "device CA:     OK (matches Burp's current CA)"
    else echo "device CA:     STALE (different from Burp's current CA) -> run: $0 cert"
    fi
  else
    echo "burp:          NOT reachable at $BURP_HOST:$BURP_PORT"
  fi
  echo "magisk module: $(dsu 'ls -d /data/adb/modules/burp_cacert 2>/dev/null' || true)"
}

cmd_test() {
  check_device
  local r
  r=$(adb shell "(printf 'GET http://burp/ HTTP/1.1\r\nHost: burp\r\nConnection: close\r\n\r\n'; sleep 2) | toybox nc 127.0.0.1 $DEVICE_PORT" | head -1 | tr -d '\r')
  [[ $r == *200* ]] && log "HTTP via proxy:  $r" || warn "HTTP via proxy failed: '${r}'"
  r=$(adb shell "(printf 'CONNECT example.com:443 HTTP/1.1\r\nHost: example.com:443\r\n\r\n'; sleep 2) | toybox nc 127.0.0.1 $DEVICE_PORT" | head -1 | tr -d '\r')
  [[ $r == *200* ]] && log "HTTPS CONNECT:   $r" || warn "HTTPS CONNECT failed: '${r}'"
}

cmd_uninstall() {
  cmd_off
  check_root
  dsu "rm -rf /data/adb/modules/burp_cacert"
  log "Magisk module removed; reboot the device to drop the cert from the trust store"
}

case "${1:-}" in
  setup)     cmd_cert "${2:-}"; cmd_on; cmd_test ;;
  cert)      cmd_cert "${2:-}" ;;
  on)        cmd_on ;;
  off)       cmd_off ;;
  reconnect) cmd_reconnect ;;
  status)    cmd_status ;;
  test)      cmd_test ;;
  uninstall) cmd_uninstall ;;
  -h|help|"") usage 0 ;;
  *) warn "unknown command: $1"; usage ;;
esac
