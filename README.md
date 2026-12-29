# OpenWrt Resilient Home-Lab Router — Config, Automation & QA Portfolio

[![CI](https://github.com/stanislav-testhub/openwrt-router-portfolio/actions/workflows/ci.yml/badge.svg)](https://github.com/stanislav-testhub/openwrt-router-portfolio/actions/workflows/ci.yml)

> **A production OpenWrt deployment, documented and validated the way a QA/network engineer would ship it:** segmented VLANs, dual-WAN failover to Starlink, self-healing automation with Telegram observability, and a documented test plan that includes physically pulling the WAN cable to prove the failover actually works.

This repository is a sanitized, real-world export of a home-lab router running **OpenWrt 25.12 on MediaTek Filogic (aarch64) hardware**. It is published as a technical portfolio piece — every config file, cron job, and shell script below was exported from the deployed router, not written as a lab demo.

[![Network topology: primary ISP and a Starlink backup feed the OpenWrt router, which serves separate LAN, IoT, Guest and VPN networks](docs/images/network-topology.png)](docs/network-topology.md)

> **Snapshot date: September 2026.** The live router has moved on since (more scheduled checks, a larger monitoring script, health probes for the home server). The files here are the September state.

**All secrets, credentials, MAC addresses, personal identifiers and third-party corporate domains have been stripped and replaced with `<PLACEHOLDER>` tokens.** See [Anonymization Notice](#anonymization-notice) at the bottom.

---

## Why this exists

I test and build infrastructure for a living. This router is where I dog-food that: every rule, script, and alert here had to survive real conditions — an ISP outage, a wireless client wedging the guest network, a low-storage embedded filesystem filling up with logs, an `apk` upgrade leaving conflicting configs behind. The [QA & Testing](docs/qa-testing.md) doc is the part I'd point a client to first — it's the difference between "I configured a firewall" and "I configured a firewall and then tried to break it."

## Repository structure

```
.
├── config/                    # Anonymized UCI (OpenWrt) config files, as deployed
│   ├── network                # Interfaces, bridges, WireGuard, VLANs
│   ├── wireless                # Radios, SSIDs, Starlink STA uplink
│   ├── firewall                # fw4/nftables zones, rules, isolation policy
│   ├── mwan3                   # Multi-WAN failover policy (WAN → Starlink)
│   ├── dhcp                    # dnsmasq/odhcpd, static leases, rebind protection
│   ├── custom-commands          # LuCI "Custom Commands" one-click actions
│   ├── adguardhome.yaml         # Network-wide DNS filtering config
│   ├── collectd                 # Stats daemon config (currently inactive — see docs/collectd-observability-bridge.md)
│   ├── collectd-runtime-generated.conf  # What collectd is actually running with, captured live
│   └── luci-statistics.legacy   # Orphaned MQTT→Home Assistant bridge design (anonymized)
├── scripts/                   # Automation shell scripts (BusyBox ash / OpenWrt 25.12)
│   ├── router-monitor.sh        # Health + security + traffic monitor, Telegram alerts
│   ├── auto-recovery.sh         # Self-healing: health check → recover → failsafe
│   ├── router_backup_to_ssd.sh  # Nightly sysupgrade backup to external USB
│   ├── backup_apk.sh / restore_apk.sh   # Package inventory backup & restore
│   ├── update_apk.sh / clear_apk_cache.sh
│   ├── review_apk_new.sh        # Interactive .apk-new config-merge reviewer
│   ├── collectd_speedtest.sh    # WAN speedtest — logs locally; not currently on a cron schedule (see docs/automation-observability.md)
│   └── add-wg-client.sh / remove-wg-client.sh   # Zero-downtime WireGuard peer management
├── scheduled-tasks/
│   └── crontab                  # System crontab driving all of the above
└── docs/
    ├── network-topology.md      # VLAN layout, addressing, routing
    ├── firewall-security.md     # Zoning, isolation tactics, rule-by-rule rationale
    ├── failover-mwan3.md        # Starlink failover design + how it was tested
    ├── automation-observability.md  # Monitoring, alerting, self-healing internals
    ├── qa-testing.md            # Validation methodology, failure injection, results
    └── collectd-observability-bridge.md  # collectd → Home Assistant MQTT bridge: design, current status, rebuild plan
```

## Stack at a glance

| Layer | Technology |
|---|---|
| Firmware | OpenWrt 25.12.5, MediaTek Filogic (`aarch64_cortex-a53`) |
| Package manager | `apk` (OpenWrt's post-24.x replacement for `opkg`) |
| Firewall | `fw4` / nftables, zone-based |
| Multi-WAN | `mwan3` — primary ISP + Starlink cold-standby-to-active failover |
| VPN | WireGuard (remote admin access) + Tailscale (mesh) |
| DNS filtering | AdGuard Home (self-hosted, network-wide ad/tracker/malware blocking) |
| Monitoring / alerting | Custom BusyBox `ash` scripts + Telegram Bot API |
| Scheduling | System crontab (12 jobs, documented in [scheduled-tasks/crontab](scheduled-tasks/crontab)) |

## Highlights

- **[Network segmentation](docs/network-topology.md)** — LAN, isolated IoT VLAN (hidden SSID, client-isolated), isolated Guest Wi-Fi, dedicated Docker bridge, WireGuard and Tailscale overlay networks — each with its own firewall zone and explicit, auditable forwarding rules.
- **[Starlink failover](docs/failover-mwan3.md)** — `mwan3` tracks both WAN links independently (asymmetric ping intervals: 5s on the stable primary, 1s on the emergency path) and fails over automatically. Validated by physically disconnecting the primary WAN and timing recovery.
- **[Self-healing automation](docs/automation-observability.md)** — a 954-line monitoring script with baseline learning (adaptive CPU/mem/temp thresholds instead of static ones), config-drift detection, ARP-based new-device alerts, and a separate `auto-recovery.sh` that escalates from safe package restoration up to a ROM-config emergency failsafe — every step reported to Telegram in real time.
- **[Security isolation](docs/firewall-security.md)** — IoT and Guest VLANs are default-reject with explicit, narrowly-scoped exceptions (e.g. only the Home Assistant host may reach into the IoT VLAN, and only for the specific protocols local device control needs).
- **[QA methodology](docs/qa-testing.md)** — this is not "set it and forget it": failover, isolation, and self-healing were all validated through deliberate failure injection, not just assumed to work because the config looks right. It also documents two real defects this audit caught and fixed (a broken LuCI command, a corrupted script) — receipts, not just claims.
- **[Observability bridge to Home Assistant](docs/collectd-observability-bridge.md)** — a collectd → MQTT pipeline surfacing router metrics as Home Assistant entities. Documented transparently through its actual lifecycle: found completely dormant (root cause identified — a missing package), reinstalled and brought back live, then had one plugin deliberately disabled again hours later after it turned out to be quietly hammering the WAN link with a nonstop back-to-back speedtest. Presented as it actually is at each point, not smoothed over. **The link is one-way by design** — the router publishes telemetry outward and Home Assistant only ever subscribes, so nothing on the Home Assistant side has a path to issue commands back to the router. Companion repo: [ha-smart-home-portfolio](https://github.com/stanislav-testhub/ha-smart-home-portfolio).

## Continuous validation

Every push runs [`ShellCheck`](https://www.shellcheck.net/) against `scripts/` (targeting BusyBox `ash`, not bash) and a [gitleaks](https://github.com/gitleaks/gitleaks) secret scan against the full diff — see [`.github/workflows/ci.yml`](.github/workflows/ci.yml). Same QA instinct that shows up in [qa-testing.md](docs/qa-testing.md): don't just claim the scripts and the anonymization pass are clean, let CI keep proving it on every change.

## Anonymization Notice

This is a live personal deployment, not a lab fixture, so the raw exports contained real secrets and personal data before cleanup. The following were located and replaced with `<PLACEHOLDER>` tokens (or generalized) before anything was committed:

- Wi-Fi passwords (main + IoT networks)
- WireGuard server private key and client public keys
- AdGuard Home admin username and bcrypt password hash
- An MQTT username/password pair found in an orphaned legacy config (see [collectd-observability-bridge.md](docs/collectd-observability-bridge.md))
- All MAC addresses (20 static DHCP leases + 2 device interfaces)
- Corporate VPN split-DNS domains and a corporate proxy hostname that appeared in DNS rebind-protection and DNS-filter allowlists (this router's owner uses it for remote work — those entries are functional but reveal a third-party employer's infrastructure, so they were generalized to `<CORPORATE_VPN_DOMAIN_N>`)
- The router's WAN-facing SSH port and WireGuard listen port
- Device hostnames that embedded a personal name were renamed to their device type/role (all other hostnames were already generic, e.g. `kitchen-socket`, and were left as-is for topology clarity)
- Wireless country code and internal ULA/DUID identifiers

Nothing in `scripts/` required redaction — the automation reads Telegram credentials from UCI (`uci get system.telegram.*` / `router-monitor.settings.*`) at runtime rather than hardcoding them, which is itself a deliberate secrets-hygiene decision (see [automation-observability.md](docs/automation-observability.md)).
