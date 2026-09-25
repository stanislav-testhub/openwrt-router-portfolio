#!/bin/sh

# ── Constants ────────────────────────────────────────────────
LOCKFILE=/var/lock/router_backup_to_ssd.lock
MOUNT_POINT=/mnt/usb_storage
BACKUP_DIR="$MOUNT_POINT/share/router_backups"
KEEP=15
LOG_TAG="router-backup"

# ── Lock ─────────────────────────────────────────────────────
[ -e "$LOCKFILE" ] && {
    logger -t "$LOG_TAG" -p daemon.warn "Already running, exiting."
    exit 1
}
trap 'rm -f "$LOCKFILE"' EXIT
touch "$LOCKFILE"

# ── Pre-flight: verify USB storage is mounted ─────────────────
if ! grep -qs "$MOUNT_POINT" /proc/mounts; then
    logger -t "$LOG_TAG" -p daemon.err \
        "Mount point $MOUNT_POINT is NOT mounted. Aborting backup."
    exit 2
fi

# ── Backup ────────────────────────────────────────────────────
TIMESTAMP=$(date +%Y-%m-%d_%H%M)
BACKUP_FILE="$BACKUP_DIR/config-backup-$TIMESTAMP.tar.gz"

mkdir -p "$BACKUP_DIR" || {
    logger -t "$LOG_TAG" -p daemon.err \
        "Cannot create $BACKUP_DIR. Check Samba/mount permissions."
    exit 3
}

sysupgrade -b "$BACKUP_FILE" && \
    chmod 666 "$BACKUP_FILE" && \
    logger -t "$LOG_TAG" -p daemon.info \
        "Backup OK: $BACKUP_FILE" || {
    logger -t "$LOG_TAG" -p daemon.err \
        "sysupgrade -b FAILED for $BACKUP_FILE"
    exit 4
}

# ── Rotation: keep last $KEEP backups ─────────────────────────
ls -1t "$BACKUP_DIR"/config-backup-*.tar.gz 2>/dev/null \
    | tail -n "+$((KEEP + 1))" \
    | while IFS= read -r old; do
        rm -f "$old" && \
            logger -t "$LOG_TAG" -p daemon.info "Removed old backup: $old"
    done

logger -t "$LOG_TAG" -p daemon.info "Done."
