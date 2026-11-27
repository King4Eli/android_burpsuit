# android_burpsuit

Send a rooted (Magisk) Android device's HTTP and HTTPS traffic through Burp Suite over USB.

## Quick start

1. Start Burp. Its proxy listener should be on `127.0.0.1:8080`, which is the default.
2. Connect the phone with USB debugging on, and allow root for the Shell in Magisk.
3. Run:
   ```sh
   ./burp-android.sh setup
   ```

## Commands

| Command | What it does |
|---|---|
| `setup` | Runs `cert`, then `on`, then `test` |
| `cert [FILE]` | Installs Burp's CA as a system cert. Without `FILE`, the CA is fetched from the running Burp, so it always matches Burp's current CA |
| `on` | Starts `adb reverse` and sets the phone's proxy to `127.0.0.1:8080` |
| `off` | Clears the phone's proxy and removes the tunnel. **Run this before unplugging**, or the phone loses internet access |
| `reconnect` | Recreates the tunnel after a replug or reboot. The proxy setting survives those, the tunnel doesn't |
| `status` | Shows the proxy, the tunnel, and whether the phone has Burp's current CA (OK / STALE / MISSING) |
| `test` | Sends an HTTP request and an HTTPS CONNECT through the proxy from the phone |
| `uninstall` | Runs `off` and removes the Magisk module. Reboot afterwards |

## Options

Put options before the command:

| Option | Default | Meaning |
|---|---|---|
| `-s SERIAL` | the one connected device | Which device to use. You only need it when several are connected, and the script lists them if you leave it out. Get serials from `adb devices` |
| `-p PORT` | `8080` | Burp's proxy port. The phone uses the same port |
| `-H HOST` | `127.0.0.1` | The address Burp listens on, on this machine |

```sh
./burp-android.sh setup
./burp-android.sh -s 0123456789ABCDEF -p 8081 setup
```

## How it works

- `/system` is never remounted, because it's read-only (dm-verity). Instead a tmpfs is mounted over `/system/etc/security/cacerts`, filled with the existing certs plus Burp's, and given the `system_file` SELinux label.
- A Magisk module (`/data/adb/modules/burp_cacert`) puts the cert back in place on every boot without modifying the partition.
- On Android 14 and later, the cert is also bind-mounted over the APEX conscrypt store inside the zygote and app mount namespaces. The module's `service.sh` repeats this at every boot. This path hasn't been tested on a real device yet.
- `adb reverse` sends the phone's `127.0.0.1:8080` over USB to Burp on this machine, so there's no Wi-Fi or listener setup.

## Troubleshooting

- **Browser shows "not secure" for every site:** run `status`. If it says STALE, Burp has regenerated its CA, so run `cert` again.
- **No traffic at all:** run `reconnect`, then `test`. If requests hang, turn off Burp's Intercept.
- **A particular app fails while others work:** the app probably uses certificate pinning (needs Frida/objection) or ignores the system proxy, as Flutter apps do (needs iptables plus Burp's invisible proxying).
- **Firefox:** it uses its own cert store. Turn on its setting to use third-party CA certificates.
