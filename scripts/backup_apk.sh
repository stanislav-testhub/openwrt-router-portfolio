#!/bin/sh

LOCKFILE="/var/lock/backup_apk.lock"
BACKUP_DIR="/etc/backup"
BACKUP_FILE="$BACKUP_DIR/installed_apk.txt"
TEMP_FILE="$BACKUP_DIR/apk.tmp"
LOG_TAG="backup-apk"

[ -e "$LOCKFILE" ] && { logger -t "$LOG_TAG" -p daemon.warn "Already running."; exit 1; }
trap 'rm -f "$LOCKFILE" "$TEMP_FILE"' EXIT
touch "$LOCKFILE"

mkdir -p "$BACKUP_DIR"
logger -t "$LOG_TAG" -p daemon.info "Package backup started."

# Read world list once into a variable (user-installed packages)
WORLD=$(cat /etc/apk/world 2>/dev/null)

# apk list --installed --manifest gives: "name version" per line — single fast call
: > "$TEMP_FILE"
apk list --installed --manifest 2>/dev/null | \
while read -r pkg_name pkg_version _rest; do
    [ -z "$pkg_name" ] && continue
    if echo "$WORLD" | grep -qxF "$pkg_name"; then
        echo "${pkg_name} ${pkg_version:-unknown} USER"
    else
        echo "${pkg_name} ${pkg_version:-unknown} BASE"
    fi
done | sort >> "$TEMP_FILE"

if [ ! -s "$TEMP_FILE" ]; then
    logger -t "$LOG_TAG" -p daemon.err "Package list empty — apk failed?"
    exit 2
fi

BASE_COUNT=$(grep -c " BASE$" "$TEMP_FILE" 2>/dev/null || echo 0)
USER_COUNT=$(grep -c " USER$" "$TEMP_FILE" 2>/dev/null || echo 0)
TOTAL_COUNT=$((BASE_COUNT + USER_COUNT))

{
    echo "# OpenWrt APK Package Backup"
    echo "# Generated: $(date)"
    echo "# Format: <name> <version> <BASE|USER>"
    echo "# BASE = built into firmware | USER = explicitly installed"
    echo "# Total: $TOTAL_COUNT | Base: $BASE_COUNT | User: $USER_COUNT"
    cat "$TEMP_FILE"
} > "$BACKUP_FILE"

logger -t "$LOG_TAG" -p daemon.info \
    "Backup OK: $BACKUP_FILE | Total=$TOTAL_COUNT Base=$BASE_COUNT User=$USER_COUNT"
echo "=== Backup Complete ==="
echo "Total: $TOTAL_COUNT | Base: $BASE_COUNT | User: $USER_COUNT"
echo "File: $BACKUP_FILE"

exit 0
