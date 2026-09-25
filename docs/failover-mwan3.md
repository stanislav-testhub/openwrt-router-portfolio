# Starlink Failover System (Multi-WAN / mwan3)

Full config: [`config/mwan3`](../config/mwan3) · Interfaces: [`config/network`](../config/network) (`WAN`, `starlink`)

## Why a second WAN link

The primary connection is a residential ISP (cable/fiber, DHCP-assigned). It's reliable but not infallible — a single outage takes the whole household (including anything self-hosted, like AdGuard Home's DNS resolution) offline. Starlink, connected as a **Wi-Fi station uplink** to a stock Starlink router, serves as an automatic cold-standby that mwan3 promotes to active without any manual intervention.

## How the two links are tracked

Both WAN members ping the same four well-known, highly-available resolvers (`1.1.1.1`, `8.8.8.8`, `1.0.0.1`, `9.9.9.9`) — chosen specifically because they're operated by four different organizations, so a single provider's outage can't produce a false "WAN is down" reading.

| Parameter | Primary (`WAN`) | Starlink (`starlink`) | Rationale |
|---|---|---|---|
| `interval` (between probes) | 5s | **1s** | Starlink is the emergency path — detect its failure fast since it's already the fallback of last resort |
| `failure_interval` | 3s | 5s | |
| `recovery_interval` | 1s | 5s | Primary recovers fast (metric 1, preferred) once it comes back; Starlink recovery is checked less aggressively since it's not urgent |
| `down` / `up` threshold | 2 / 1 | 2 / 1 | 2 consecutive failed probes to mark down; 1 success to mark back up |
| `metric` | **1** (preferred) | **10** (standby) | |

## Failover policy

```
config policy 'WAN_then_SL'
    option last_resort 'default'
    list use_member 'WAN_member'      # metric 1
    list use_member 'starlink_member' # metric 2
```

`WAN_then_SL` is a **strict-preference policy**, not load-balanced: all traffic prefers the primary WAN; Starlink only carries traffic when the primary is marked down. This is intentional — Starlink has a metered/variable-latency profile better suited to "keep the lights on" than to carrying 100% of normal household traffic long-term.

`list flush_conntrack 'ifup'` / `'ifdown'` on the `starlink` interface ensures existing connections are flushed on transition, so clients establish fresh connections over the new path immediately instead of black-holing on stale conntrack entries pointing at the dead link.

## What actually happens during a failover event

1. `mwan3track` detects 2 consecutive failed probes on `WAN` (≥ ~10–15s depending on where in the probe cycle the outage started).
2. The `WAN` member is marked down; `mwan3` recalculates the routing policy and the `starlink` member becomes the sole active path in `WAN_then_SL`.
3. `flush_conntrack` clears existing connection-tracking state tied to the dead link.
4. `router-monitor.sh`'s periodic config/security check (every 5 minutes) or a `hotplug.d/mwan3` event would surface this in the next monitoring cycle — see [automation-observability.md](automation-observability.md) for how the same monitoring stack that watches CPU/memory/security also has visibility into interface state via `ip -brief addr show` and `check_bandwidth_multi`, both included in the weekly report.
5. When `WAN` recovers (1 successful probe after `recovery_interval`), traffic is switched back — `last_resort 'default'` and the metric ordering mean the primary always reclaims priority automatically, no manual re-enable needed.

## How this was validated

See [qa-testing.md](qa-testing.md#failover-validation) for the actual failure-injection procedure (physically disconnecting the primary WAN, timing the cutover, and verifying failback) — the short version is: this isn't a "should work on paper" config, it's been pulled-cable tested.
