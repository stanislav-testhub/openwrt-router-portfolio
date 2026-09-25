#!/bin/sh
# Usage: add-wg-client.sh <client-name>

NAME="$1"
[ -z "$NAME" ] && echo "Usage: $0 <client-name>" && exit 1

# ── Auto-detect everything from UCI ───────────────────────────────────
WG_IF="wg0"
WG_PORT=$(uci get network.${WG_IF}.listen_port)
WG_ADDR=$(uci get network.${WG_IF}.addresses)
VPN_DNS=${WG_ADDR%%/*}
VPN_SUBNET=$(echo "$VPN_DNS" | cut -d. -f1-3)
SERVER_PRIV=$(uci get network.${WG_IF}.private_key)
SERVER_PUB=$(echo "$SERVER_PRIV" | wg pubkey)

WAN_IF=$(uci get network.wan.device 2>/dev/null || uci get network.wan.ifname 2>/dev/null)
ENDPOINT=$(ip -4 addr show "$WAN_IF" 2>/dev/null | awk '/inet /{print $2}' | cut -d/ -f1)
[ -z "$ENDPOINT" ] && ENDPOINT=$(wget -qO- --timeout=3 https://ifconfig.me/ip)
# ──────────────────────────────────────────────────────────────────────

command -v qrencode >/dev/null 2>&1 || apk add qrencode

# Robust next-IP detection: collect all last octets, pick max+1
LAST_OCTET=1
for IP in $(uci show network | grep -E "wireguard_${WG_IF}.*=.*${VPN_SUBNET}" | \
            grep -oE "${VPN_SUBNET}\.[0-9]+" | cut -d. -f4); do
    [ "$IP" -gt "$LAST_OCTET" ] && LAST_OCTET="$IP"
done

# Also check live wg interface (catches peers added outside UCI)
for IP in $(wg show ${WG_IF} allowed-ips 2>/dev/null | \
            grep -oE "${VPN_SUBNET}\.[0-9]+" | cut -d. -f4); do
    [ "$IP" -gt "$LAST_OCTET" ] && LAST_OCTET="$IP"
done

NEXT_OCTET=$((LAST_OCTET + 1))
CLIENT_IP="${VPN_SUBNET}.${NEXT_OCTET}"

# Generate keys
CLIENT_PRIV=$(wg genkey)
CLIENT_PUB=$(echo "$CLIENT_PRIV" | wg pubkey)

# Persist via UCI
uci add network wireguard_${WG_IF}
uci set network.@wireguard_${WG_IF}[-1]=wireguard_${WG_IF}
uci set network.@wireguard_${WG_IF}[-1].public_key="$CLIENT_PUB"
uci set network.@wireguard_${WG_IF}[-1].allowed_ips="${CLIENT_IP}/32"
uci set network.@wireguard_${WG_IF}[-1].description="$NAME"
uci commit network

# Apply LIVE — no network restart, no reconnect
wg set ${WG_IF} peer "$CLIENT_PUB" allowed-ips "${CLIENT_IP}/32"

# Write config to temp file — reliable multiline QR input
TMPCONF="/tmp/wg-${NAME}.conf"
cat > "$TMPCONF" << EOF
[Interface]
PrivateKey = ${CLIENT_PRIV}
Address = ${CLIENT_IP}/32
DNS = ${VPN_DNS}
MTU=1380

[Peer]
PublicKey = ${SERVER_PUB}
AllowedIPs = 0.0.0.0/0
Endpoint = ${ENDPOINT}:${WG_PORT}
PersistentKeepalive = 25
EOF

echo ""
echo "✓ '${NAME}' → ${CLIENT_IP}"
echo "────────────────────────────"
cat "$TMPCONF"
echo "────────────────────────────"
echo ""
qrencode -t ansiutf8 < "$TMPCONF"

rm -f "$TMPCONF"
