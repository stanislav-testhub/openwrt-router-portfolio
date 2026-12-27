# Network Topology & Routing

## Design goals

1. **Segment by trust level, not convenience.** IoT devices, guests, and trusted personal/work devices never share a broadcast domain.
2. **No single point of WAN failure.** A residential ISP outage should not take the household offline — see [failover-mwan3.md](failover-mwan3.md).
3. **Remote access without exposing management surfaces to the internet.** WireGuard and Tailscale provide admin access; the WAN-facing SSH rule exists but ships **disabled** with rate limiting and a non-default port as defense-in-depth if ever turned on.

## Topology diagram

```
                              ┌────────────────────────┐
                              │   Primary WAN (ISP)     │
                              │   dhcp on br-WAN/eth1    │
                              └────────────┬─────────────┘
                                           │  metric 1 (preferred)
                              ┌────────────┴─────────────┐
                              │        mwan3 policy       │
                              │      WAN_then_SL           │◄── Starlink STA uplink
                              │  (see failover-mwan3.md)   │    (radio1, wifinet7)
                              └────────────┬─────────────┘        metric 10 (standby)
                                           │
                    ┌──────────────────────┼──────────────────────┐
                    │              OpenWrt Router (fw4/nftables)    │
                    │              192.168.2.1 · GL-MT6000 (Filogic) │
                    └───┬─────────┬─────────┬─────────┬─────────┬──┘
                        │         │         │         │         │
                 ┌──────┴───┐ ┌───┴────┐ ┌──┴─────┐ ┌─┴──────┐ ┌┴─────────┐
                 │   LAN     │ │  IoT   │ │ Guest  │ │ WireGuard│ │ Tailscale│
                 │ zone:lan  │ │zone:iot│ │zone:guest│ │ zone:vpn_t│ │zone:tailscale│
                 │192.168.2.0/24│192.168.3.0/24│192.168.4.0/24│10.148.87.0/24│mesh (CGNAT)│
                 │ br-lan    │ │lan_iot │ │br-guest│ │  wg0    │ │tailscale0│
                 │ (trusted) │ │(isolated)│(isolated)│(trusted)│ │(trusted) │
                 └───────────┘ └────────┘ └────────┘ └─────────┘ └──────────┘
                        │
                 ┌──────┴────────────────────────────┐
                 │  Docker bridge — zone:docker         │
                 │  docker0 (container workloads,        │
                 │  e.g. AdGuard Home @ 192.168.2.1:3001) │
                 └────────────────────────────────────────┘
```

## Address plan

| Network | CIDR | Zone | Trust | Notes |
|---|---|---|---|---|
| LAN | `192.168.2.0/24` | `lan` | Trusted | Personal devices, workstation, home server (runs Home Assistant and other services) |
| IoT | `192.168.3.0/24` | `iot` | Isolated | Smart plugs, sensors, Zigbee/Tuya devices, hidden SSID |
| Guest | `192.168.4.0/24` | `guest` | Isolated | Wi-Fi disabled by default, enabled on demand |
| WireGuard | `10.148.87.0/24` | `vpn_t` | Trusted | Remote admin access from personal devices |
| Tailscale | mesh (CGNAT range) | `tailscale` | Trusted | Overlay mesh VPN |
| Docker | internal bridge | `docker` | Trusted (host-local) | Hosts self-managed services (AdGuard Home) |

DHCP ranges are `.100`–`.250` on every VLAN (`config/dhcp`); everything below `.100` is reserved for static reservations, of which 20 are currently defined (device MACs redacted — see the repo-level anonymization notice).

## Routing logic

- **LAN → WAN**, **IoT → WAN**, **Guest → WAN**: all NAT-masqueraded (`option masq '1'`) forwardings to the `wan` zone, which itself contains both physical WAN members (`WAN`, `starlink`) plus `WAN6` — so failover is transparent to routing; only `mwan3` decides which physical link carries the packet.
- **LAN ↔ VPN zones**: bidirectional forwarding to/from `tailscale` and `vpn_t`, plus `vpn_t → wan` so WireGuard clients get full-tunnel internet access through the router.
- **IoT and Guest have no forwarding to `lan`, to each other, or to `vpn_t`/`tailscale`** by default — see [firewall-security.md](firewall-security.md) for the explicit accept/reject rules that enforce this.
- **DNS is centralized**: `Block-DNS-to-WAN` rejects outbound port 53 from `lan` and `guest` so all resolution is forced through the router's local resolver stack (dnsmasq → AdGuard Home on `127.0.0.1:5354`), guaranteeing filtering can't be trivially bypassed by pointing a device at `8.8.8.8`.

## Notable engineering details

- **Starlink is a Wi-Fi station (STA) uplink, not a wired WAN.** `wifinet7` on radio1 associates to the Starlink router's own Wi-Fi in client mode, feeding the `starlink` mwan3 member. This lets a stock Starlink Gen-3 dish/router act as a pure secondary uplink with zero cabling changes.
- **Dual-stack, dual-family failover.** `WAN6`/DHCPv6 is tracked separately (`option auto '0'`, `reqaddress 'force'`) so IPv6 doesn't silently break independently of the IPv4 failover path.
- **WireGuard runs on a non-default MTU (1380)** to avoid fragmentation over the ISP's encapsulated uplink — a detail that's easy to miss and causes intermittent "works on LAN, breaks over VPN" bug reports if wrong.
