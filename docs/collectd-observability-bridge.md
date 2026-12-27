# collectd → Home Assistant Observability Bridge

Config: [`config/collectd`](../config/collectd) · [`config/collectd-runtime-generated.conf`](../config/collectd-runtime-generated.conf) · [`config/luci-statistics.legacy`](../config/luci-statistics.legacy)

## Current status: mostly live; one plugin deliberately disabled pending a rewrite

This doc originally described the pipeline as fully dormant. **Update, one day later:** `luci-app-statistics` was reinstalled and the pipeline came back — most of it now genuinely runs. It's still not presented as 100% complete, because one part of it had to be emergency-disabled the same day it came back, for a concrete reason explained below. See [qa-testing.md — Findings from this audit](qa-testing.md#findings-from-this-audit-2026-09-24) for the original discovery.

**Confirmed running (September 2026):** the `collectd` daemon (`collectd-5.12.0-r56`) with 13 active plugins — `conntrack, contextswitch, cpu, cpufreq, df, disk, interface, iwinfo, load, memory, mqtt, rrdtool, thermal`. The `mqtt` plugin loads cleanly and publishes to the MQTT broker Home Assistant reads from, which is the actual point of this bridge: router system/network metrics are flowing into Home Assistant again.

**Deliberately disabled:** the `exec` plugin (the speedtest-to-HA hook). When the pipeline first came back online, this plugin immediately started re-spawning `collectd_speedtest.sh` back-to-back every ~30 seconds with no cooldown — the script is written as a one-shot (run a full throughput test, log a line, exit), so collectd kept restarting it the instant it exited, meaning a *full download+upload speedtest ran continuously, 24/7*. That's a genuine operational hazard (easily hundreds of GB/hour), not a cosmetic bug, so it was turned off at the source (`uci set luci_statistics.collectd_exec.enable='0'`) the same day, rather than left running while a proper fix was designed. Speedtest data is not currently reaching Home Assistant as a result — that's the accepted trade-off of the safe stopgap.

**Why it was dormant in the first place:** the OpenWrt package that bridges UCI configuration to collectd's actual plugin config — `luci-app-statistics` — had gone missing (likely dropped during an OpenWrt version upgrade / the `opkg`→`apk` package-manager migration and never reinstalled). Its UCI config, `/etc/config/luci_statistics`, survived as an orphan the whole time ([reproduced, anonymized, here](../config/luci-statistics.legacy)) — which is exactly why reinstalling the package alone was enough to bring most of it straight back: the design was always there, just unread.

## What the design already shows

The orphaned config isn't guesswork about what *should* be built — it's a record of a system that worked before:

- **System metrics** (CPU, memory, load, per-interface throughput, disk, thermal, conntrack, context switches) collected locally every 30 seconds.
- **MQTT as the transport to Home Assistant** — `collectd_mqtt` publishing every metric under a `collectd/` topic prefix to the broker Home Assistant uses (`<HOME_SERVER_IP>:1883`; since October 2026 both run as containers on a shared home server), which is exactly the kind of bridge that lets a router's internal stats show up as native Home Assistant entities/dashboards without a custom integration.
- **A speedtest hook via the `exec` plugin** — intended to run [`scripts/collectd_speedtest.sh`](../scripts/collectd_speedtest.sh) as an unprivileged `collectd-exec` user and feed its output into the same MQTT pipeline as everything else.

## What's still not done

1. ~~`luci-app-statistics` needs to be (re)installed~~ — **done.** Reinstalling it alone was enough to bring 13 of 14 plugins straight back, unchanged, from the orphaned config — a decent argument for not deleting orphaned intent even when it can't run.
2. **The speedtest exec hook needs a real rewrite, not just a re-enable.** Two independent problems, not one: `collectd_speedtest.sh` is a one-shot script, which is *why* re-enabling the `exec` plugin caused the runaway 24/7 loop described above (see [qa-testing.md](qa-testing.md#findings-from-this-audit-2026-09-24)) — it needs to either loop internally with a real sleep interval, or go back to being cron-scheduled instead of exec-plugin-managed. Separately, even paced correctly, it still doesn't speak collectd's exec-plugin protocol (`PUTVAL host/plugin-instance/type-instance interval=N epoch:value` on stdout) — it only appends a human-readable line to a local log file. Both need fixing before speedtest data reaches Home Assistant again.
3. **The config is still stale in the two ways originally flagged**, and reactivating the package didn't fix either: it still lists wireless interfaces (`phy0-ap0`, `radio1.network3`) that don't exist in the current [`config/wireless`](../config/wireless), and iptables match rules targeting a `luci_fw_postrouting` chain and subnets from the pre-nftables era, neither of which reconciles with the current [`config/network`](../config/network) / [`config/firewall`](../config/firewall). Harmless no-ops today (the `interface` plugin just doesn't report on interfaces that don't exist), but worth cleaning up while the exec plugin is being rebuilt anyway.
4. **The MQTT credential still needs rotating** — more urgently now than when this was first flagged, since it's back to being used live rather than sitting inert in an orphaned file.

## Where this goes next

The remaining work — rewriting the speedtest script's execution model and output format, reconciling the stale interface/firewall references, and rotating the MQTT credential — is being designed together with the Home Assistant side (broker confirmation, entity/sensor mapping, dashboard) in a dedicated Home Assistant–focused conversation rather than folded into this repo's history. This document exists so the router side of that story stays accurately represented here in the meantime, including the parts that are already working again and the one part that was deliberately turned back off.
