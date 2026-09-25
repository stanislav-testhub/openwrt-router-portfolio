# Firewall & Security Policies

Full ruleset: [`config/firewall`](../config/firewall) · Backend: `fw4` (nftables), OpenWrt 25.12.

## Zone policy matrix

| Zone | Input | Output | Forward | Masquerade |
|---|---|---|---|---|
| `lan` | ACCEPT | ACCEPT | ACCEPT | — |
| `wan` | DROP | ACCEPT | DROP | Yes |
| `iot` | **REJECT** | ACCEPT | **REJECT** | Yes |
| `guest` | **REJECT** | ACCEPT | **REJECT** | Yes |
| `vpn_t` (WireGuard) | ACCEPT | ACCEPT | ACCEPT | — |
| `tailscale` | ACCEPT | ACCEPT | ACCEPT | Yes |
| `docker` | ACCEPT | ACCEPT | ACCEPT | — |

Two zones default to **REJECT** rather than DROP for input/forward: `iot` and `guest`. This is deliberate — a `REJECT` gives misbehaving IoT firmware an immediate connection-refused instead of a silent timeout, which measurably reduces retry storms from cheap smart-home devices compared to a silent `DROP`.

## Isolation tactics

**IoT VLAN (`iot`, 192.168.3.0/24) is default-deny in both directions**, with narrow, explicit exceptions:

- `Block-IoT-to-LAN` / `Block-IoT-to-Guest` — explicit REJECT, defense-in-depth on top of the zone default.
- `Allow-HA-to-IoT` / `Allow-LocalTuya-TCP-to-IoT` — **host-pinned** (`src_ip` restricted to the Home Assistant host only) exceptions for local device control (Zigbee coordinator, LocalTuya integration on port 6668), rather than opening the IoT VLAN to the whole LAN.
- `Allow-Tuya-Discovery-{LAN,IoT}` — UDP 6666/6667 bridged both directions for Tuya's local discovery broadcast, scoped to that protocol only.
- `Allow-mDNS-{LAN-to-IoT,IoT-to-LAN}` / `Allow-{LAN,IoT}-mDNS-input` — mDNS (UDP 5353, multicast `224.0.0.251`) explicitly bridged so LAN clients can discover IoT devices (Chromecasts, printers, etc.) without opening general cross-VLAN traffic.
- `Allow-SSDP` — UDP 1900 to `239.255.255.250`, LAN → IoT only, for UPnP/SSDP discovery.

**Guest VLAN (`guest`, 192.168.4.0/24) is fully isolated** — no exceptions beyond DHCP (UDP 67) and DNS (to the router's own resolver, forced by the DNS-hijack rules below). It cannot reach `lan` or `iot` under any circumstance.

**Management-plane blocking**: `Block-Guest-Management` / `Block-IoT-Management` explicitly REJECT TCP to ports `80 443 <SSH_WAN_PORT> 23` from `guest` — redundant with the zone default, but written explicitly so the intent survives a future policy change to the zone defaults (a reviewer reading the ruleset doesn't have to infer it from a REJECT-all zone policy).

## DNS enforcement

- `Block-DNS-to-WAN` rejects outbound TCP/UDP 53 from `lan` and `guest` toward `wan` — forces all clients through the router's local resolver (dnsmasq on `127.0.0.1#5354` → AdGuard Home), so DNS-based filtering and the corporate-VPN rebind-protection allowlist can't be bypassed by pointing a device at a public resolver.
- Three `Intercept-DNS*` transparent-redirect rules exist for LAN/Guest/IoT but ship **disabled** (`option enabled '0'`) — a stronger enforcement mode (DNAT any port-53 traffic, not just reject it) held in reserve rather than active, avoiding unnecessary complexity until it's actually needed.

## WAN-facing attack surface

- **Default policy is DROP** on `wan` input/forward; only a minimal, protocol-specific allowlist is open: DHCP renew, DHCPv6, IGMP, MLD, ICMPv6 (rate-limited: 100/sec input, 50/sec forward), and WireGuard on its configured UDP port.
- **SSH from WAN is disabled by default** (`Allow-SSH-WAN-limited`, `enabled '0'`) and even when enabled is rate-limited to 3/min with a burst of 5. A companion always-on `SSH Brute Force Protection` rule DROPs the same port from `wan` regardless, so enabling the limited-allow rule requires a deliberate double opt-in.
- **SYN flood protection** at two layers: `flow_offloading`/`synflood_protect` in `config defaults`, plus an explicit `Prevent SYN Flood` rule (25/sec, burst 50) on top.
- **IPv6 hardening**: `Drop Invalid IPv6` catches anything not matched by the explicit ICMPv6/MLD allowlist; `option drop_invalid '1'` globally drops connection-tracking-invalid packets.
- **NetBIOS/SMB egress is blocked to WAN** from every internal zone (`Block-NetBIOS-to-WAN-{UDP,TCP}` ×3, one per zone) — prevents credential-leaking SMB probes from ever reaching the internet if a device is compromised or misconfigured.

## Reserved-but-disabled rules

Several rules exist in the config with `enabled '0'` — not because they don't work, but because they represent capabilities kept ready for specific situations rather than always-on attack surface: IPSec/ISAKMP for an alternate VPN mode, a scoped IoT-control rule for LAN → IoT on specific service ports, and a pinned Zigbee-dongle TCP rule. Keeping them in the committed config (disabled) rather than deleting them documents intent and makes re-enabling a one-line change instead of a from-scratch rule-write under time pressure.
