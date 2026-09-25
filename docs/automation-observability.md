# Automation & Observability

Scripts: [`scripts/`](../scripts) · Schedule: [`scheduled-tasks/crontab`](../scheduled-tasks/crontab)

## Scheduled jobs

| Schedule | Script | Purpose |
|---|---|---|
| `* * * * *` | `router-monitor.sh guest` | Guest Wi-Fi activation/session tracking (every minute — the only 1-minute job, kept tight because guest sessions are short-lived) |
| `*/5 * * * *` | `router-monitor.sh monitor` | Full system/network/security snapshot to log |
| `*/5 1-7 * * *` | `auto-recovery.sh check` | Health check + self-heal, restricted to the 01:00–07:55 low-usage window |
| `*/15 * * * *` | `router-monitor.sh critical` | Threshold evaluation + Telegram alert dispatch |
| `0 9 * * 0` | `router-monitor.sh weekly` | Full weekly report + config backup, shipped to Telegram |
| `0 3 * * *` | `router_backup_to_ssd.sh` | Nightly `sysupgrade` backup to external USB, rotated (keep 15) |
| `30 4 * * 1` / `45 4 * * 1` | `update_apk.sh` / `backup_apk.sh` | Weekly package updates + inventory snapshot |
| `30 5 1 * *` | `clear_apk_cache.sh` | Monthly `apk` cache cleanup |
| `0 5 * * 1` | `/sbin/reboot` | Weekly scheduled reboot (clears any slow memory/state leaks proactively rather than reactively) |
| `0 6 * * *` | `logrotate` (conditional) | Guarded with `[ -x /usr/sbin/logrotate ]` — no-ops cleanly if the package isn't installed, rather than erroring |
| `0 0 * * 0` | inline log trim | Weekly hard cap on `router-monitor.log` (tail last 1000 lines) as a belt-and-suspenders backstop to the script's own internal 512 KB rollover |

## `router-monitor.sh` — the core observability engine

A single BusyBox `ash` script (no bash-only syntax — this matters on embedded OpenWrt) that covers system health, network throughput, security posture, and guest-network lifecycle, dispatching structured, prioritized alerts to Telegram.

**Config lookup pattern** — every tunable is read from UCI with a hardcoded fallback:
```sh
_cfg() { uci -q get "router-monitor.${1}" 2>/dev/null || printf '%s\n' "${2:-}"; }
TELEGRAM_BOT_TOKEN="$(_cfg telegram_bot_token)"
```
This means the script is safe to commit and share (as here) with zero secrets in the file itself — credentials live only in the router's own UCI store, never in version control.

**Adaptive baselines instead of static thresholds.** CPU, memory, and temperature each maintain a rolling history (`update_baseline`/`get_baseline`) of up to 100 samples, averaged into a baseline value. Alerting compares *against the device's own learned normal* (e.g. CPU threshold = `2× baseline`, floored at 50%) rather than a fixed "alert if >80%" rule that would either miss a genuinely-abnormal-for-this-device condition or false-positive on a device that's always a bit busy. A `baseline` command resets the learning window on demand (e.g. after intentionally changing the workload profile).

**Config-drift detection** (`check_config_changes`) fingerprints three things on every run and diffs against the previous snapshot:
- MD5 of every file under `/etc/config`
- The installed-package manifest (`apk list --installed --manifest`)
- The active `nft` ruleset — with inline packet/byte counters stripped via `sed` before hashing, specifically so counter increments (which change every packet) don't trigger a false "firewall changed" alert on every single run

**Security signal correlation** (`check_security_enhanced`) combines syslog pattern matching (failed logins, port-scan/SYN-flood signatures, firewall DROP/REJECT counts), ARP-table-based new-device detection with a 5-minute recency window, and a listening-port audit that flags anything not on a maintained known-good allowlist.

**Alert taxonomy & cooldown.** Every alert carries a priority (`info` / `warning` / `security` / `critical`) mapped to a distinct emoji+label in the Telegram message, and every alert *type* has its own cooldown key (`alert_allowed`) stored in `/tmp` so a persistent condition pages once per `ALERT_COOLDOWN` window (default 30 min) instead of spamming every 5-minute cycle.

**Concurrency safety.** `_acquire_lock` uses `flock -n` on a fixed lockfile before any state-mutating command runs, so overlapping cron invocations (e.g. a slow `weekly` report still running when the next `*/5` monitor fires) skip cleanly instead of corrupting shared state files.

## `auto-recovery.sh` — escalating self-healing

Runs on a schedule restricted to the low-traffic overnight window (01:00–07:55), separate from the monitoring script, with its own attempt-counted escalation ladder:

1. **`check`** — runs a lightweight health check (procd service presence, internet reachability, stale `apk` lock detection, recent kernel/daemon error scan). If healthy, resets the attempt counter; if not, triggers recovery.
2. **Recovery attempt** (up to `MAX_RECOVERY_ATTEMPTS = 3`) — resolves known package conflicts, restores packages from the `backup_apk.sh` inventory (critical packages — `dropbear`, `uhttpd`, `luci`, `dnsmasq`, `firewall4` — installed first, deliberately, so SSH/web access is never the last thing to come back), restarts core services, then re-runs the health check.
3. **Emergency failsafe** — only after 3 failed attempts: restores `network`, `wireless`, and `system` configs from the **read-only `/rom` firmware partition** (never touches other configs, and explicitly does *not* bulk-disable services, which the code comments flag as something that "would permanently brick the router" — a documented guardrail against an overly-aggressive recovery action).

Every stage — attempt start, package-restore failure, success, failsafe entry — sends a distinct Telegram message, so a 3am self-heal event is fully reconstructable from chat history the next morning without SSHing in to read logs.

## Backup ecosystem

- **`backup_apk.sh` / `restore_apk.sh`** — snapshot the installed-package list tagged `BASE` (shipped with firmware) vs `USER` (explicitly installed), enabling a clean `restore_apk.sh user -y` to rebuild just the user's customizations onto a fresh firmware image.
- **`router_backup_to_ssd.sh`** — nightly `sysupgrade -b` full config backup to external USB storage (pre-flight checks the mount is actually present before writing — fails loudly rather than silently writing nowhere), with automatic rotation keeping the last 15 backups.
- **`router-monitor.sh weekly`** — a second, independent backup path: tries `sysupgrade --create-backup` first, and if that fails, falls back to a manual `tar` of the same critical paths (configs, SSH host keys, TLS certs, `/etc/passwd`/`shadow`, monitor baselines) — then ships *both* the backup and a full weekly system report as Telegram file attachments, giving off-site, human-reachable backup copies independent of the local USB storage.
- **`review_apk_new.sh`** — after `apk upgrade`, config files with local modifications land as `.apk-new` siblings rather than overwriting them. This script diffs each against the original and offers delete/keep/replace-with-backup per file (plus `--auto-clean` and `--dry-run` modes for unattended or CI-style use) — turning a manual, easy-to-forget cleanup chore into a repeatable, auditable one.

## WireGuard client lifecycle — `add-wg-client.sh` / `remove-wg-client.sh`

Fully self-configuring from UCI state — no parameters beyond a client name:
- Server public key, subnet, and DNS are derived live from `network.wg0.*` (never hand-entered, so they can't drift out of sync with the actual interface).
- Next free client IP is computed by scanning **both** UCI peer entries and the live `wg show` peer table, so it's correct even if a peer was added outside UCI.
- WAN endpoint is auto-detected from the WAN interface's public IP, falling back to `ifconfig.me` if the interface isn't directly publicly addressed.
- New peers are applied **live** via `wg set` — no `ifdown`/`ifup`, no dropped connections for existing peers — with the UCI commit persisting the change for the next boot.
- Client config is rendered as a scannable QR code (`qrencode`) for one-step mobile onboarding, and the temp file holding the private key is deleted immediately after display.
