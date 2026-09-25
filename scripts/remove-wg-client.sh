#!/bin/sh
# Usage: remove-wg-client.sh <client-name>

NAME="$1"
[ -z "$NAME" ] && echo "Usage: $0 <client-name>" && exit 1

WG_IF="wg0"

# Find UCI index by description
INDEX=""
i=0
while uci get network.@wireguard_${WG_IF}[$i] >/dev/null 2>&1; do
    DESC=$(uci get network.@wireguard_${WG_IF}[$i].description 2>/dev/null)
    if [ "$DESC" = "$NAME" ]; then
        INDEX=$i
        break
    fi
    i=$((i + 1))
done

if [ -z "$INDEX" ]; then
    echo "✗ Client '${NAME}' not found"
    exit 1
fi

# Get public key before deletion
PUBKEY=$(uci get network.@wireguard_${WG_IF}[$INDEX].public_key)
ALLOWED=$(uci get network.@wireguard_${WG_IF}[$INDEX].allowed_ips)

# Remove from live WireGuard session (no reconnect needed)
wg set ${WG_IF} peer "$PUBKEY" remove

# Remove from UCI and persist
uci delete network.@wireguard_${WG_IF}[$INDEX]
uci commit network

echo ""
echo "✓ '${NAME}' removed"
echo "  Index  : $INDEX"
echo "  IP     : $ALLOWED"
echo "  PubKey : $PUBKEY"
