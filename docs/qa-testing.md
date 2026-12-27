# QA & Testing Perspective

The premise of this repo is that a config file that "looks correct" and a system that's actually *proven* to behave correctly under failure are two different deliverables. This document is the test plan and validation methodology applied to this deployment — the same mindset applied to any infrastructure change before it's trusted.

## Test approach

| Layer | Method | Tooling |
|---|---|---|
| WAN failover | **Failure injection** — physically disconnect/reconnect the primary WAN | Cable pull, `mwan3` status, `ip -brief addr`, Telegram timeline |
| VLAN isolation | **Negative testing** — attempt traffic that the policy says should fail | `ping`/`nc` from a device on each VLAN toward each other VLAN |
| Firewall exceptions | **Positive testing** — confirm the narrow, intended exceptions still work | Home Assistant → Zigbee/Tuya device control, verified functionally |
| Monitoring pipeline | **Synthetic events + delivery confirmation** | `router-monitor.sh test`, `router-monitor.sh baseline`, manual threshold trips |
| Home server availability (added after the September export) | **Outside-in probes** from a separate machine | The router checks the server and Home Assistant every 2 minutes, alerts through Telegram after 2 consecutive misses, and sends one alert, not many, when the whole server is down |
| Self-healing | **Fault injection on a non-critical service**, then observe the recovery ladder | `auto-recovery.sh force`, `auto-recovery.sh health`, log/Telegram trace |
| Config integrity | **Intentional drift**, confirm detection | Edit a UCI file, wait one `*/5` monitor cycle, confirm `CFG: config-files` fires |
| Concurrency safety | **Overlap two cron-triggered runs** | Manually invoke a script while its own cron-scheduled instance is running, confirm `flock` skip |

## Failover validation

The written policy in [`config/mwan3`](../config/mwan3) says: primary WAN preferred, Starlink promoted automatically after 2 failed pings, primary reclaimed automatically on recovery. The way to actually trust that statement:

1. **Baseline** — confirm normal state: `mwan3interfaces` shows `WAN` as `online, active`, `starlink` as `online, standby`; active default route via the primary.
2. **Inject the failure** — physically unplug the primary WAN cable (the most honest failure to test: it exercises link-down detection, not just a routing-table toggle).
3. **Time the cutover** — with a 5s probe interval and a 2-probe-down threshold, expect the primary to be marked down within roughly one probe cycle after the interval, and Starlink to become the active path shortly after (its own 1s/2-down thresholds resolve faster, since it's the side being promoted). Confirm with `mwan3interfaces` and by checking that the default route now points out through the Starlink station interface.
4. **Confirm actual traffic uses the new path**, not just that the routing table changed — a `curl` to an external IP-echo service from a LAN client should now return the Starlink egress IP.
5. **Reconnect the primary** and confirm automatic failback (not just failover) — this is the step that's easiest to skip in testing and is exactly where a `last_resort`/metric misconfiguration would otherwise hide until the next real outage.
6. **Cross-check against the monitoring stack** — the same event should be visible in the next `router-monitor.sh weekly` report's `=== ROUTES ===` / `=== INTERFACES ===` sections, and any correlated CPU/conntrack blip should show up in the config-drift or bandwidth sections rather than triggering an unrelated false alert.

## VLAN isolation validation

For each pair of zones the firewall policy claims is isolated (`iot`↔`lan`, `iot`↔`guest`, `guest`↔`lan`), the test is symmetric: from a device on the source VLAN, attempt to reach a device on the destination VLAN over ICMP, then over the specific ports covered by the zone's management-block rules (80/443/`<SSH_WAN_PORT>`/23). Expected result in every case is an immediate connection-refused (matching the zones' `REJECT` policy, not a silent timeout) — the [firewall-security.md](firewall-security.md#zone-policy-matrix) table documents *why* REJECT was chosen over DROP here, and that choice is itself verifiable: a REJECT is fast and unambiguous in a test, a DROP would require a timeout to distinguish "blocked" from "route doesn't exist."

The inverse test matters just as much: the explicit, narrow exceptions (`Allow-HA-to-IoT`, `Allow-LocalTuya-TCP-to-IoT`) must be confirmed to *actually work* for the one host they're pinned to (Home Assistant successfully controlling a Zigbee/Tuya device end-to-end) and *actually fail* for every other host on `lan` — a rule that's too broad is a security bug that "the firewall works" testing alone won't catch; you have to test the boundary from both sides.

## Monitoring & alerting validation

- `router-monitor.sh test` sends a synthetic Telegram message end-to-end — validates the entire delivery chain (UCI credential lookup → Telegram Bot API → chat delivery) independent of whether any real condition has actually triggered.
- `router-monitor.sh status` prints the live values of everything the alerting logic evaluates (CPU/mem/temp, bandwidth per interface, security counters, current baselines) — used to sanity-check that a threshold *should* have fired before assuming a missing alert means the pipeline is broken.
- `router-monitor.sh baseline` resets the adaptive-threshold learning window — used after intentionally changing the workload profile (e.g. installing a new service) so the next real anomaly is compared against a fresh baseline instead of triggering false positives against stale history.
- Alert **cooldown behavior** is independently testable: trip a condition, confirm the alert fires once, confirm it does *not* re-fire on the next `*/15` cycle while the condition persists, confirm it *does* clear and re-arm once the condition resolves (verified via the per-alert-key files under `/tmp/monitor_state`).

## Self-healing validation

`auto-recovery.sh` is tested independently of waiting for a real failure:

- `auto-recovery.sh health` — read-only check, safe to run anytime, used to confirm the health-check logic itself is sound before trusting it to gate the recovery ladder.
- `auto-recovery.sh force` — deliberately invokes the full recovery sequence (conflict resolution → package restore → service restart → re-check) against a known-good system, to confirm the ladder completes cleanly and reports success via Telegram, without needing to actually break anything first.
- The **escalation ceiling** (3 attempts → emergency failsafe restoring ROM configs) is reviewed by code-reading + the attempt counter mechanics rather than exercised against a production system — deliberately, since the failsafe path is destructive-adjacent (config restore) and belongs in a staging/lab profile rather than a live router. This is a documented, intentional limit on what gets destructively tested in place — the kind of judgment call that separates "tested" from "tested safely."
- `auto-recovery.sh reset` clears the attempt counter — used to return to a clean state between test runs so the 3-attempt ceiling isn't accidentally reached by testing itself.

## Config-drift detection validation

Since `check_config_changes` hashes `/etc/config`, the installed-package manifest, and a counter-stripped `nft` ruleset dump, the test is direct: make one intentional, isolated change (e.g. toggle a disabled firewall rule to enabled), wait for the next `*/15` `critical` cron cycle, and confirm the resulting Telegram alert correctly attributes the change to `config-files` (not `firewall` or `packages`) — proving the diff classification logic, not just that *something* changed, is correct. This also incidentally validates the counter-stripping logic: running the same check twice with **no** config change should *not* alert, even though `nft` packet/byte counters are incrementing on every single check.

## Findings from this audit (2026-09-24)

Putting a "QA & Testing" doc in a repo is easy to write as aspirational filler. To keep it honest, here's what a live config-review pass over this exact deployment actually caught, verified, and fixed before publishing:

| Finding | Verification | Resolution |
|---|---|---|
| **`Remove WG client` LuCI custom command was silently broken.** Configured as `Remove-wg-client.sh` (capital R/W); the deployed script is `remove-wg-client.sh`. On a case-sensitive filesystem these don't match. | `command -v Remove-wg-client.sh` → not found; `command -v remove-wg-client.sh` → resolves. | Corrected in [`config/custom-commands`](../config/custom-commands). |
| **`scripts/update_apk.sh` was missing its shebang line** (and the start of the following comment) — the file on disk began with `penWrt 25+ APK updater` instead of `#!/bin/sh\n# OpenWrt 25+...`. | Raw byte inspection of the file (not a display artifact). It likely still ran via the POSIX shell ENOEXEC fallback, but that's implementation-defined behavior to depend on, not a guarantee. | Shebang restored in [`scripts/update_apk.sh`](../scripts/update_apk.sh). |
| **The `collectd` daemon runs but collects nothing.** `luci-app-statistics` (the package that generates active plugin config from UCI into `/tmp/collectd.d/`) is not installed, even though its UCI config (`/etc/config/luci_statistics`) survives as an orphan with a fully-designed monitoring pipeline (CPU/memory/interfaces/thermal + an MQTT publish target + an exec-plugin hook into `collectd_speedtest.sh`). | `/tmp/collectd.d/` is empty; `apk list --installed` has no `luci-app-statistics`; the orphaned config also references stale interface names (`phy0-ap0`, `radio1.network3`) and pre-nftables iptables chains that no longer exist — evidence it predates at least two migrations (wireless re-config, fw3→fw4) and was never regenerated since. | Out of scope for this repo — tracked separately as a rebuild task, since the fix requires re-architecting the collectd→Home-Assistant bridge rather than a one-line patch. |

Two of these three were shipped-and-forgotten defects a config-only review (reading the files and nodding along) would have missed — they only surfaced by actually running `command -v` against the live filesystem and inspecting raw file bytes instead of trusting how they render. That's the point of this section: the rest of this repo's documentation describes intended behavior, and this table is the receipt that intended behavior was checked against actual behavior, not assumed.

## Incident case study: a misdiagnosis, corrected by checking (2026-09-25)

A related system (Home Assistant, receiving router metrics over MQTT) reported a specific symptom the next day: a WAN-speedtest value that appeared to have been frozen since roughly February — with a plausible-sounding hypothesis attached (a wrapper script caching a last-good result and silently replaying it on failure). That hypothesis could not be checked from the Home Assistant side — no SSH access to the router — so it arrived here as something to investigate, not something to assume.

**It didn't hold up.** [`scripts/collectd_speedtest.sh`](../scripts/collectd_speedtest.sh) had already been read in full during the original audit — no cache file, no fallback-on-failure branch, nothing in it capable of replaying a stale value. Re-reading it to check the specific claim, rather than accepting a plausible-sounding explanation for a symptom no one could observe directly, ruled it out in under a minute.

**Checking further changed the picture entirely.** A live SSH session found that `collectd` — dormant since the original audit one day earlier — had come back online in the interim: `luci-app-statistics` was now installed, and the daemon was running with a fully populated plugin set. The stale-since-February symptom now had a far more mundane explanation than a caching bug: MQTT's `Retain: true` setting means the last successfully published value stays parked on the broker forever once publishing stops — exactly what a months-dead pipeline (confirmed dead the day before) would produce, no caching logic required.

**And checking surfaced a second, more urgent problem the original report never mentioned.** The freshly-revived `exec` plugin was re-spawning `collectd_speedtest.sh` back-to-back roughly every 30 seconds, because the script is a one-shot (run a test, log a line, exit) rather than a persistent process, and collectd immediately restarts an exec-plugin child the instant it dies. That's a full download+upload throughput test running continuously — a real, active bandwidth/data-cap risk, not a documentation nit — and it was live at the moment it was found.

**Response:** disabled the `exec` plugin at the UCI source (`luci_statistics.collectd_exec.enable='0'`, committed, service restarted) rather than killing the process once — the fix had to survive the next reboot or config regeneration, not just stop the immediate symptom. Verified afterward: no speedtest processes remained, and the other 13 plugins (including `mqtt`) were confirmed still loading and publishing.

The lesson this earns a place in the doc for: the original symptom report and its hypothesis were reasonable given what was visible from the other side of the fence, but neither the diagnosis nor the fix could be trusted without direct access to check them — and checking found a different bug than the one being looked for. See [collectd-observability-bridge.md](collectd-observability-bridge.md) for the current state of this pipeline.

## What "done" looks like

A change to this router is not considered complete when the config applies without error. It's complete when:
1. The intended behavior is confirmed positively (the exception works for who it should).
2. The unintended behavior is confirmed absent (the exception doesn't leak to who it shouldn't).
3. The monitoring stack correctly reports the change (or correctly stays silent, if the change was expected/benign).
4. Failure modes adjacent to the change have been considered — not necessarily always exercised destructively in production, but at minimum reviewed for what the recovery path would be if this specific change caused a problem.
