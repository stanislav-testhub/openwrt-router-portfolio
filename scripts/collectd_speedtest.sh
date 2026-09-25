#!/bin/sh

# Hostname detection
HOSTNAME="$(uci get system.@system[0].hostname)"
TIMESTAMP=$(date +%s)

# Run speedtest and capture output
OUTPUT=$(speedtest-go 2>/dev/null)

# Parse results
LATENCY=$(echo "$OUTPUT" | grep "Latency:"  | grep -vE "Download|Upload" | awk '{print $3}' | sed 's/ms//')
DOWNLOAD=$(echo "$OUTPUT" | grep "Download:" | awk '{print $3}')
UPLOAD=$(echo "$OUTPUT"   | grep "Upload:"   | awk '{print $3}')

# Log results to a file
LOG_FILE="/tmp/speedtest_results.log"

echo "$TIMESTAMP | Host: $HOSTNAME | Latency: ${LATENCY}ms | Download: ${DOWNLOAD} Mbps | Upload: ${UPLOAD} Mbps" >> "$LOG_FILE"
