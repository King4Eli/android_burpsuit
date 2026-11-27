#!/system/bin/sh
# Runs ON THE DEVICE as root (pushed and invoked by burp-android.sh).
# Usage: sh install-ca.sh <path-to-hash.0> [--no-module]
#
# Installs a CA into the system trust store without remounting /system:
#   1. tmpfs overlay on /system/etc/security/cacerts  (immediate, lost on reboot)
#   2. Android 14+: also overlays the APEX conscrypt store in zygote + app namespaces
#   3. Magisk module so it is re-applied on every boot (systemless)

set -e

CERT="$1"
NO_MODULE="$2"
[ -f "$CERT" ] || { echo "cert not found: $CERT" >&2; exit 1; }

NAME=$(basename "$CERT")
SDK=$(getprop ro.build.version.sdk)
SYS=/system/etc/security/cacerts
APEX=/apex/com.android.conscrypt/cacerts
TMP=/data/local/tmp/burp-cacerts-stage

# Build a staging dir: all existing system certs + ours
rm -rf "$TMP"; mkdir -p "$TMP"
cp "$SYS"/* "$TMP"/
[ -d "$APEX" ] && cp "$APEX"/* "$TMP"/ 2>/dev/null || true
cp "$CERT" "$TMP/$NAME"
chown root:root "$TMP"/*; chmod 644 "$TMP"/*
chcon u:object_r:system_file:s0 "$TMP"/*

overlay() { # $1 = target dir
  # Mount a fresh tmpfs unless the dir is already writable (e.g. our own earlier
  # tmpfs). A Magisk module mount is read-only, so we stack a tmpfs on top of it.
  if ! touch "$1/.burp_w" 2>/dev/null; then
    mount -t tmpfs tmpfs "$1"
  fi
  rm -f "$1/.burp_w"
  cp "$TMP"/* "$1"/
  chown root:root "$1"/*; chmod 644 "$1"/*
  chcon u:object_r:system_file:s0 "$1"/*
  chcon u:object_r:system_file:s0 "$1"
}

overlay "$SYS"
echo "[+] overlaid $SYS"

if [ "$SDK" -ge 34 ] && [ -d "$APEX" ]; then
  # Android 14+: conscrypt reads certs from the APEX, and each app has its own
  # mount namespace, so inject the bind mount into zygote(s) and running apps.
  for Z in $(pidof zygote zygote64); do
    nsenter --mount=/proc/$Z/ns/mnt -- /bin/mount --bind "$SYS" "$APEX" || true
  done
  for Z in $(pidof zygote zygote64); do
    for P in $(ps -o PID -P "$Z" | grep -v PID); do
      nsenter --mount=/proc/$P/ns/mnt -- /bin/mount --bind "$SYS" "$APEX" 2>/dev/null || true
    done
  done
  echo "[+] injected into APEX conscrypt store (Android $SDK)"
fi

if [ "$NO_MODULE" != "--no-module" ] && [ -d /data/adb/modules ]; then
  M=/data/adb/modules/burp_cacert
  mkdir -p "$M/system/etc/security/cacerts"
  rm -f "$M/system/etc/security/cacerts"/*
  cp "$CERT" "$M/system/etc/security/cacerts/$NAME"
  chmod 644 "$M/system/etc/security/cacerts/$NAME"
  chcon u:object_r:system_file:s0 "$M/system/etc/security/cacerts/$NAME"
  cat > "$M/module.prop" <<EOF
id=burp_cacert
name=Burp CA system cert
version=1
versionCode=1
author=local
description=Installs Burp CA ($NAME) into system trust store
EOF
  if [ "$SDK" -ge 34 ]; then
    # On 14+ the module's /system overlay is not enough; re-run the APEX injection at boot.
    cp "$0" "$M/install-ca.sh"
    cat > "$M/service.sh" <<'EOF'
#!/system/bin/sh
until [ "$(getprop sys.boot_completed)" = 1 ]; do sleep 2; done
sh "${0%/*}/install-ca.sh" "${0%/*}/system/etc/security/cacerts/"*.0 --no-module
EOF
    chmod 755 "$M/service.sh"
  else
    rm -f "$M/service.sh" "$M/install-ca.sh"
  fi
  rm -f "$M/disable" "$M/remove"
  echo "[+] Magisk module installed: $M (persists across reboots)"
fi

rm -rf "$TMP"
ls -lZ "$SYS/$NAME"
