#!/bin/sh

BACKUP_FILE="/etc/backup/installed_apk.txt"
RESTORE_LIST="/tmp/restore_list.txt"
RESTORE_MODE="${1:-user}"   # user (default) | base | all
AUTO_MODE=0
LOG_TAG="restore-apk"

[ "$2" = "-y" ] && AUTO_MODE=1

show_usage() {
    cat <<EOF
Usage: $0 [user|base|all] [-y]
  user  - Restore USER-tagged packages only (default, recommended)
  base  - Restore BASE packages (usually already in firmware)
  all   - Restore all packages
  -y    - Non-interactive (skip confirmation prompt)
EOF
    exit 0
}

[ "$1" = "-h" ] || [ "$1" = "--help" ] && show_usage

[ -f "$BACKUP_FILE" ] || {
    echo "ERROR: Backup file not found: $BACKUP_FILE"
    exit 1
}

echo "Updating apk index..."
apk update 2>&1 | logger -t "$LOG_TAG" || {
    echo "ERROR: apk update failed. Check network/repos."
    exit 2
}

: > "$RESTORE_LIST"
case "$RESTORE_MODE" in
    user) grep " USER$" "$BACKUP_FILE" | awk '{print $1}' >> "$RESTORE_LIST" ;;
    base) grep " BASE$" "$BACKUP_FILE" | awk '{print $1}' >> "$RESTORE_LIST" ;;
    all)  grep -E " (BASE|USER)$" "$BACKUP_FILE" | awk '{print $1}' >> "$RESTORE_LIST" ;;
    *)    echo "Unknown mode: $RESTORE_MODE"; show_usage ;;
esac

BACKUP_COUNT=$(grep -cE " (BASE|USER)$" "$BACKUP_FILE" 2>/dev/null || echo 0)
BASE_COUNT=$(grep -c " BASE$" "$BACKUP_FILE" 2>/dev/null || echo 0)
USER_COUNT=$(grep -c " USER$" "$BACKUP_FILE" 2>/dev/null || echo 0)

echo "Backup contains:"
echo "  Total : $BACKUP_COUNT"
echo "  Base  : $BASE_COUNT"
echo "  User  : $USER_COUNT"
echo "  Mode  : $RESTORE_MODE"
echo ""

# Filter out already installed packages
: > "$RESTORE_LIST.filtered"
while read -r pkg; do
    [ -z "$pkg" ] && continue
    if apk info -e "$pkg" >/dev/null 2>&1; then
        : # already installed, skip
    else
        echo "$pkg" >> "$RESTORE_LIST.filtered"
    fi
done < "$RESTORE_LIST"

PKG_COUNT=$(wc -l < "$RESTORE_LIST.filtered" 2>/dev/null || echo 0)

if [ "$PKG_COUNT" -eq 0 ]; then
    echo "All selected packages are already installed!"
    rm -f "$RESTORE_LIST" "$RESTORE_LIST.filtered"
    exit 0
fi

echo "Packages to install: $PKG_COUNT"
echo ""
head -20 "$RESTORE_LIST.filtered"
[ "$PKG_COUNT" -gt 20 ] && echo "... and $((PKG_COUNT - 20)) more"
echo ""

if [ "$AUTO_MODE" -eq 0 ]; then
    printf "Continue with installation? (y/N): "
    read -r confirm
    if [ "$confirm" != "y" ] && [ "$confirm" != "Y" ]; then
        echo "Installation cancelled."
        rm -f "$RESTORE_LIST" "$RESTORE_LIST.filtered"
        exit 0
    fi
fi

echo ""
echo "Installing packages..."
INSTALLED=0
FAILED=0
FAILED_LIST=""

while read -r pkg; do
    [ -z "$pkg" ] && continue
    printf "Installing: %-30s " "$pkg"
    if apk add "$pkg" >/dev/null 2>&1; then
        echo "✓"
        INSTALLED=$((INSTALLED + 1))
    else
        echo "✗"
        FAILED=$((FAILED + 1))
        FAILED_LIST="${FAILED_LIST} - ${pkg}\n"
    fi
done < "$RESTORE_LIST.filtered"

rm -f "$RESTORE_LIST" "$RESTORE_LIST.filtered"

echo ""
echo "=== Restoration Complete ==="
echo "Installed : $INSTALLED"
echo "Failed    : $FAILED"
[ "$FAILED" -gt 0 ] && {
    echo ""
    echo "Failed packages:"
    printf "%b" "$FAILED_LIST"
}
echo ""
echo "Currently installed (user): $(wc -l < /etc/apk/world 2>/dev/null || echo 0)"
logger -t "$LOG_TAG" -p daemon.info \
    "Restore done (mode=$RESTORE_MODE): installed=$INSTALLED failed=$FAILED"
