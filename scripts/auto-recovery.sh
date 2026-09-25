#!/bin/sh
# /usr/bin/auto-recovery.sh
# Usage: auto-recovery.sh {check|force|health|reset}

set -u  # catch undefined vars; NOT -e: recovery logic must survive partial failures

# ── Constants ─────────────────────────────────────────────────
readonly LOG_TAG="auto-recovery"
readonly RECOVERY_LOG="/tmp/auto-recovery.log"
readonly BACKUP_DIR="/etc/backup"
readonly BACKUP_PKG_FILE="$BACKUP_DIR/installed_apk.txt"  # matches backup_apk.sh
readonly RECOVERY_ATTEMPT_FILE="/tmp/recovery_attempts"
readonly MAX_RECOVERY_ATTEMPTS=3
readonly APK_LOCK="/run/apk/lock"

# Critical services in restart/check order — firewall4 on 25.12 (nftables)
readonly CRIT_SERVICES="network dnsmasq firewall4 uhttpd"

# Telegram: load from UCI (preferred) or environment; never hardcode
TELEGRAM_BOT_TOKEN="${TELEGRAM_BOT_TOKEN:-$(uci -q get system.telegram.bot_token 2>/dev/null || true)}"
TELEGRAM_CHAT_ID="${TELEGRAM_CHAT_ID:-$(uci -q get system.telegram.chat_id 2>/dev/null || true)}"

# ── Logging ───────────────────────────────────────────────────
log_message() {
    local level="$1"
    local message="$2"
    local prio

    case "$level" in
        INFO)     prio="daemon.info"   ;;
        WARN)     prio="daemon.warn"   ;;
        ERROR)    prio="daemon.err"    ;;
        CRITICAL) prio="daemon.crit"  ;;
        SUCCESS)  prio="daemon.notice" ;;
        *)        prio="daemon.info"   ;;
    esac

    printf '%s [%s] %s\n' "$(date '+%Y-%m-%d %H:%M:%S')" "$level" "$message" \
        | tee -a "$RECOVERY_LOG"
    logger -t "$LOG_TAG" -p "$prio" "${level}: ${message}"
}

# ── Telegram ──────────────────────────────────────────────────
send_telegram() {
    # Silently skip if credentials not configured
    [ -z "${TELEGRAM_BOT_TOKEN:-}" ] || [ -z "${TELEGRAM_CHAT_ID:-}" ] && return 0

    local message="$1"
    local router_name
    router_name="$(uci -q get system.@system[0].hostname 2>/dev/null || echo 'OpenWrt')"

    # --data-urlencode handles emojis, newlines, HTML entities safely
    curl -sf --max-time 10 \
        --data-urlencode "chat_id=${TELEGRAM_CHAT_ID}" \
        --data-urlencode "text=🚨 ${router_name}: ${message}" \
        --data-urlencode "parse_mode=HTML" \
        "https://api.telegram.org/bot${TELEGRAM_BOT_TOKEN}/sendMessage" \
        >/dev/null 2>&1 || true   # network may be down during recovery; never fatal
}

# ── Recovery counter ──────────────────────────────────────────
get_recovery_attempts() {
    [ -f "$RECOVERY_ATTEMPT_FILE" ] && cat "$RECOVERY_ATTEMPT_FILE" || echo "0"
}

increment_recovery_attempts() {
    local attempts
    attempts="$(get_recovery_attempts)"
    attempts=$((attempts + 1))
    echo "$attempts" > "$RECOVERY_ATTEMPT_FILE"
    echo "$attempts"
}

reset_recovery_attempts() {
    rm -f "$RECOVERY_ATTEMPT_FILE"
    log_message "INFO" "Recovery attempt counter reset"
}

# ── Health check ──────────────────────────────────────────────
check_system_health() {
    local issues=0

    # Check critical services are registered in procd/ubus
    for svc in network dnsmasq; do
        if ! ubus -t 2 call service list "{\"name\":\"${svc}\"}" >/dev/null 2>&1; then
            log_message "WARN" "Health: service '${svc}' not found in procd"
            issues=$((issues + 1))
        fi
    done

    # Basic internet connectivity test
    if ! ping -c 2 -W 3 -q 8.8.8.8 >/dev/null 2>&1; then
        log_message "WARN" "Health: no internet connectivity (8.8.8.8 unreachable)"
        issues=$((issues + 1))
    fi

    # Stale APK lock — should not be present outside of apk runs
    if [ -f "$APK_LOCK" ]; then
        log_message "WARN" "Health: stale APK lock at ${APK_LOCK}"
        issues=$((issues + 1))
    fi

    # Recent critical kernel/daemon errors — logread -l is the native efficient way
    if logread -l 50 2>/dev/null \
            | grep -qi -E "(kernel panic|Oops:|segfault|hostapd.*FAILED|ubus.*error)"; then
        log_message "WARN" "Health: critical errors detected in recent syslog"
        issues=$((issues + 1))
    fi

    if [ "$issues" -gt 0 ]; then
        log_message "ERROR" "Health check FAILED: ${issues} issue(s)"
        return 1
    fi

    log_message "INFO" "Health check PASSED"
    return 0
}

# ── Emergency failsafe ────────────────────────────────────────
# SAFE: only restores ROM configs + restarts core services.
# Does NOT bulk-disable services (that would permanently brick the router).
emergency_failsafe() {
    log_message "CRITICAL" "Entering emergency failsafe mode"
    send_telegram "🆘 CRITICAL: Emergency failsafe started — restoring ROM configs"

    for cfg in network wireless system; do
        local src="/rom/etc/config/${cfg}"
        local dst="/etc/config/${cfg}"
        if [ -f "$src" ]; then
            cp "$src" "$dst"
            log_message "INFO" "Failsafe: restored ${dst} from ROM"
        else
            log_message "WARN" "Failsafe: ROM config missing: ${src} — skipping"
        fi
    done

    # Restart only the minimal set needed for SSH access + web UI
    /etc/init.d/network restart 2>/dev/null  || true; sleep 10
    /etc/init.d/dnsmasq restart  2>/dev/null || true; sleep 3
    /etc/init.d/uhttpd  restart  2>/dev/null || true

    log_message "CRITICAL" "Failsafe complete — manual intervention required"
    send_telegram "⚠️ Failsafe done. Core services restarted from ROM defaults. Please log in manually."
}

# ── Package conflict resolution ───────────────────────────────
resolve_package_conflicts() {
    log_message "INFO" "Resolving package conflicts"

    if [ -f "$APK_LOCK" ]; then
        log_message "WARN" "Removing stale APK lock: ${APK_LOCK}"
        rm -f "$APK_LOCK"
    fi

    apk update >/dev/null 2>&1 || {
        log_message "ERROR" "apk update failed — network may be down"
        return 1
    }

    # Format: "conflicting_pkg:replacement_pkg"
    # apk resolves deps automatically; we only remove known hard conflicts
    for pair in "tor:tor-basic" "python3:python3-light"; do
        local pkg="${pair%%:*}"
        if apk info -e "$pkg" >/dev/null 2>&1; then
            log_message "INFO" "Removing conflicting package: ${pkg}"
            apk del "$pkg" >/dev/null 2>&1 || true
        fi
    done

    log_message "INFO" "Package conflict resolution done"
}

# ── Safe package restoration ──────────────────────────────────
restore_packages_safe() {
    log_message "INFO" "Starting safe package restoration"

    if [ ! -f "$BACKUP_PKG_FILE" ]; then
        log_message "ERROR" "Package backup not found: ${BACKUP_PKG_FILE}"
        return 1
    fi

    # Unique temp files to prevent collision with concurrent runs
    local restore_list="/tmp/restore_list.$$"
    local failed_list="/tmp/failed_pkgs.$$"
    local apk_err="/tmp/apk_err.$$"

    # NOTE: `trap ... RETURN` is a bash-ism BusyBox ash silently ignores, so it
    # is not used here — every explicit `return` below cleans up these temp
    # files itself instead.

    # Parse format from backup_apk.sh: "<name> <version> USER|BASE"
    grep " USER$" "$BACKUP_PKG_FILE" | awk '{print $1}' > "$restore_list"

    local total_packages
    total_packages="$(wc -l < "$restore_list")"
    log_message "INFO" "Found ${total_packages} USER packages to restore"

    if [ "$total_packages" -eq 0 ]; then
        log_message "WARN" "No USER packages in backup — nothing to restore"
        rm -f "$restore_list" "$failed_list" "$apk_err"
        return 0
    fi

    # Install critical packages first to ensure SSH/web access remains available
    for package in dropbear uhttpd luci dnsmasq firewall4; do
        if grep -qx "$package" "$restore_list"; then
            log_message "INFO" "Installing critical package: ${package}"
            apk add "$package" >/dev/null 2>&1 \
                || log_message "WARN" "Critical package install failed: ${package}"
            # Remove from list so it is not re-attempted in the main loop
            sed -i "/^${package}$/d" "$restore_list"
        fi
    done

    local failed_count=0
    while IFS= read -r package; do
        [ -z "$package" ] && continue

        # Skip already-installed packages (idempotent)
        if apk info -e "$package" >/dev/null 2>&1; then
            continue
        fi

        if apk add "$package" >"$apk_err" 2>&1; then
            log_message "INFO" "Installed: ${package}"
        else
            local err_msg
            err_msg="$(head -1 "$apk_err" 2>/dev/null || echo 'unknown error')"
            case "$err_msg" in
                *conflict*|*blocked*)
                    log_message "WARN" "Conflict installing ${package}: ${err_msg}"
                    resolve_package_conflicts
                    apk add "$package" >/dev/null 2>&1 || {
                        failed_count=$((failed_count + 1))
                        echo "$package" >> "$failed_list"
                    }
                    ;;
                *"No space"*|*"space left"*)
                    log_message "ERROR" "Disk full installing ${package} — aborting loop"
                    failed_count=$((failed_count + 1))
                    echo "$package" >> "$failed_list"
                    break
                    ;;
                *)
                    log_message "WARN" "Failed ${package}: ${err_msg}"
                    failed_count=$((failed_count + 1))
                    echo "$package" >> "$failed_list"
                    ;;
            esac
        fi
    done < "$restore_list"

    local success_rate=100
    [ "$total_packages" -gt 0 ] && \
        success_rate=$(( (total_packages - failed_count) * 100 / total_packages ))
    log_message "INFO" "Restoration: ${success_rate}% success (${failed_count} failed)"

    if [ -f "$failed_list" ]; then
        local failed_names
        failed_names="$(tr '\n' ' ' < "$failed_list")"
        send_telegram "⚠️ Package restore had failures: ${failed_names}"
    fi

    rm -f "$restore_list" "$failed_list" "$apk_err"
    return "$failed_count"
}

# ── Service restart ───────────────────────────────────────────
restart_services() {
    log_message "INFO" "Restarting critical services"

    for svc in $CRIT_SERVICES; do
        log_message "INFO" "Restarting: ${svc}"
        /etc/init.d/"$svc" restart 2>/dev/null \
            || log_message "WARN" "Service restart failed (may not be installed): ${svc}"
        sleep 2
    done

    # Reload netifd (handles Wi-Fi and all interfaces) — proper 25.12 way
    log_message "INFO" "Reloading netifd (network + wireless)"
    ubus call network reload 2>/dev/null || true
    sleep 5

    log_message "INFO" "Service restart complete"
}

# ── Main recovery ─────────────────────────────────────────────
main_recovery() {
    local attempts
    attempts="$(increment_recovery_attempts)"
    log_message "INFO" "Auto-recovery attempt #${attempts}/${MAX_RECOVERY_ATTEMPTS}"
    send_telegram "🔧 Auto-recovery attempt #${attempts}/${MAX_RECOVERY_ATTEMPTS}"

    if [ "$attempts" -gt "$MAX_RECOVERY_ATTEMPTS" ]; then
        log_message "CRITICAL" "Max attempts exceeded — entering emergency failsafe"
        emergency_failsafe
        return 1
    fi

    resolve_package_conflicts

    if ! restore_packages_safe; then
        log_message "ERROR" "Package restore failed on attempt #${attempts}"
        send_telegram "❌ Package restore failed (attempt #${attempts})"
        return 1
    fi

    restart_services
    sleep 10

    if check_system_health; then
        log_message "SUCCESS" "Auto-recovery succeeded after ${attempts} attempt(s)"
        send_telegram "✅ Auto-recovery succeeded after ${attempts} attempt(s)"
        reset_recovery_attempts
        return 0
    else
        log_message "ERROR" "Health check failed after recovery attempt #${attempts}"
        send_telegram "❌ Attempt #${attempts} completed but health check still failing"
        return 1
    fi
}

# ── Entry point ───────────────────────────────────────────────
case "${1:-check}" in
    check)
        if ! check_system_health; then
            main_recovery
        else
            reset_recovery_attempts
        fi
        ;;
    force)
        main_recovery
        ;;
    health)
        check_system_health \
            && echo "System healthy" \
            || echo "System has issues — see: logread -e auto-recovery"
        ;;
    reset)
        reset_recovery_attempts
        ;;
    *)
        echo "Usage: $0 {check|force|health|reset}"
        exit 1
        ;;
esac

