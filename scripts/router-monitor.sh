#!/bin/ash
# /usr/bin/router-monitor.sh
# Router health, security, performance and network monitor with Telegram alerts.
# OpenWrt 25.12+ / BusyBox ash / fw4 (nftables) / apk package manager
#
# Configuration: /etc/config/router-monitor  (only Telegram credentials required)
# Deploy:        chmod 755 /usr/bin/router-monitor.sh
# Test:          router-monitor.sh test

set -eu

# ─── LOAD CONFIG FROM UCI ─────────────────────────────────────────────────────
# The config section type is "monitor", named "settings".
# Only Telegram credentials are read from UCI; all other thresholds use
# hardcoded defaults below (override with UCI options if desired).
_cfg() { uci -q get "router-monitor.settings.${1}" 2>/dev/null || printf '%s\n' "${2:-}"; }

TELEGRAM_BOT_TOKEN="$(_cfg telegram_bot_token)"
TELEGRAM_CHAT_ID="$(_cfg telegram_chat_id)"

MONITOR_LOG="/var/log/router-monitor.log"
STATE_DIR="/tmp/monitor_state"
BASELINE_DIR="/etc/monitor_baseline"
GUEST_SESSION_LOG="/var/log/guest_session.log"

# Network interfaces — defaults match GL-MT6000 stock layout.
IF_LAN="$(_cfg  if_lan    "br-lan")"
IF_IOT="$(_cfg  if_iot    "phy0-ap1")"
IF_GUEST="$(_cfg if_guest "br-guest")"
# UCI section is "WAN" (uppercase) on GL-MT6000.
IF_WAN="$(_cfg  if_wan    "$(uci -q get network.WAN.device 2>/dev/null || echo eth1)")"

# ── Alert thresholds ───────────────────────────────────────────────────────────
TEMP_WARN="$(_cfg temp_warn 65)"
TEMP_CRIT="$(_cfg temp_crit 80)"

MEM_ALERT_PCT="$(_cfg  mem_alert_pct    70)"
CPU_SUSTAINED_MIN="$(_cfg cpu_sustained_min 15)"
CPU_HIGH_PCT="$(_cfg   cpu_high_pct     80)"
CPU_MIN_BASELINE="$(_cfg cpu_min_baseline 5)"

ALERT_COOLDOWN="$(_cfg alert_cooldown 1800)"

# ─── BOOTSTRAP ────────────────────────────────────────────────────────────────
HOSTNAME="$(uci get system.@system[0].hostname 2>/dev/null \
    || cat /proc/sys/kernel/hostname)"
mkdir -p "$STATE_DIR" "$BASELINE_DIR"
TAG="router-monitor"

# ─── CONCURRENCY LOCK ─────────────────────────────────────────────────────────
_acquire_lock() {
    LOCKFILE="/tmp/router-monitor.lock"
    exec 9>"$LOCKFILE"
    flock -n 9 || { logger -t "$TAG" "already running, skipping"; exit 0; }
}

# ─── LOGGING ──────────────────────────────────────────────────────────────────
log_event() {
    local level="$1" message="$2"
    if [ -f "$MONITOR_LOG" ]; then
        local sz
        sz="$(wc -c < "$MONITOR_LOG" 2>/dev/null)" || sz=0
        sz="${sz##* }"
        case "$sz" in ''|*[!0-9]*) sz=0 ;; esac
        if [ "$sz" -gt 524288 ]; then
            mv "$MONITOR_LOG" "${MONITOR_LOG%.log}_$(date '+%Y%m%d').old"
        fi
    fi
    printf '%s [%s] %s\n' "$(date '+%Y-%m-%d %H:%M:%S')" "$level" "$message" \
        >> "$MONITOR_LOG"
    logger -t "$TAG" "${level}: ${message}"
}

# ─── HTML ESCAPING ────────────────────────────────────────────────────────────
html_escape() {
    printf '%s' "$1" | sed 's/&/\&amp;/g; s/</\&lt;/g; s/>/\&gt;/g'
}

# ─── TELEGRAM ─────────────────────────────────────────────────────────────────
send_telegram() {
    local message="$1"
    local priority="${2:-info}"

    # Deferred credential check: commands that don't send (status, interfaces)
    # must still work when Telegram is not configured.
    if [ -z "$TELEGRAM_BOT_TOKEN" ] || [ -z "$TELEGRAM_CHAT_ID" ]; then
        log_event "WARN" "Telegram not configured; dropped: $(printf '%s' "$message" | head -c 80)"
        return 0
    fi

    local icon prefix
    case "$priority" in
        critical) icon="🚨"; prefix="CRITICAL" ;;
        warning)  icon="⚠️";  prefix="WARNING"  ;;
        security) icon="🔒"; prefix="SECURITY" ;;
        info)     icon="ℹ️";  prefix="INFO"     ;;
        *)        icon="📡"; prefix="MONITOR"  ;;
    esac

    local tmp; tmp="$(mktemp /tmp/tg_msg.XXXXXX)"

    # Strip C0 control chars, escape for JSON, fold newlines.
    local body
    body="$(printf '%s' "$message" \
        | tr -d '\r\000-\010\013\014\016-\037' \
        | sed 's/\\/\\\\/g; s/"/\\"/g' \
        | awk '{printf "%s\\n", $0}' \
        | sed 's/\\n$//')"

    printf '{"chat_id":"%s","text":"%s <b>%s</b> — %s\\n%s","parse_mode":"HTML"}\n' \
        "$TELEGRAM_CHAT_ID" "$icon" "$prefix" \
        "$(html_escape "$HOSTNAME")" "$body" > "$tmp"

    curl -s -X POST \
        "https://api.telegram.org/bot${TELEGRAM_BOT_TOKEN}/sendMessage" \
        -H "Content-Type: application/json" \
        -d "@${tmp}" >/dev/null 2>&1 || true

    rm -f "$tmp"
    log_event "TELEGRAM" "${priority}: $(printf '%s' "$message" | head -c 120)"
}

send_telegram_file() {
    local file_path="$1" caption="${2:-}"
    if [ ! -f "$file_path" ]; then
        log_event "WARN" "send_telegram_file: not found: $file_path"
        return 0
    fi
    if [ -z "$TELEGRAM_BOT_TOKEN" ] || [ -z "$TELEGRAM_CHAT_ID" ]; then
        log_event "WARN" "Telegram not configured; file not sent: $(basename "$file_path")"
        return 0
    fi
    curl -s -X POST \
        "https://api.telegram.org/bot${TELEGRAM_BOT_TOKEN}/sendDocument" \
        -F "chat_id=${TELEGRAM_CHAT_ID}" \
        -F "document=@${file_path}" \
        -F "caption=${caption}" >/dev/null 2>&1 || true
    log_event "TELEGRAM" "file_sent: $(basename "$file_path")"
}

# ─── ALERT COOLDOWN ───────────────────────────────────────────────────────────
alert_allowed() {
    local key="$1"
    local state_file="$STATE_DIR/alert_cd_${key}"
    local now; now="$(date +%s)"
    if [ -f "$state_file" ]; then
        local last; last="$(cat "$state_file")"
        # Guard: empty or non-numeric file (power-loss mid-write) must not crash.
        case "$last" in ''|*[!0-9]*) rm -f "$state_file"; return 0 ;; esac
        [ $(( now - last )) -lt "$ALERT_COOLDOWN" ] && return 1
    fi
    printf '%s\n' "$now" > "$state_file"
    return 0
}

# ─── BASELINE ─────────────────────────────────────────────────────────────────
update_baseline() {
    local component="$1" value="$2"
    case "$value" in ''|N/A|*[!0-9]*) return 0 ;; esac
    local hf="$BASELINE_DIR/${component}_history"
    local bf="$BASELINE_DIR/${component}_baseline"
    printf '%s:%s\n' "$(date +%s)" "$value" >> "$hf"
    local lc; lc="$(wc -l < "$hf" 2>/dev/null || echo 0)"
    lc="${lc##* }"
    if [ "${lc:-0}" -gt 100 ]; then
        local tmp; tmp="$(mktemp /tmp/bl.XXXXXX)"
        tail -100 "$hf" > "$tmp" && mv "$tmp" "$hf"
    fi
    lc="$(wc -l < "$hf" 2>/dev/null || echo 0)"
    lc="${lc##* }"
    [ "${lc:-0}" -ge 10 ] && \
        awk -F: '{s+=$2;n++} END{if(n>0) printf "%d\n",s/n}' "$hf" > "$bf"
}

get_baseline() {
    local bf="$BASELINE_DIR/${1}_baseline"
    [ -f "$bf" ] && cat "$bf" || printf '%s\n' "${2:-0}"
}

# ─── SYSTEM STATS ─────────────────────────────────────────────────────────────
get_system_stats() {
    local cpu_idle=0 cpu_usage=0
    local cpu_line; cpu_line="$(top -bn1 2>/dev/null | grep '^CPU:')" || true
    if [ -n "$cpu_line" ]; then
        cpu_idle="$(printf '%s\n' "$cpu_line" \
            | grep -o '[0-9]*% idle' | grep -o '[0-9][0-9]*')" || cpu_idle=0
        cpu_usage=$(( 100 - ${cpu_idle:-0} ))
    fi

    local mem_total mem_available mem_usage=0
    mem_total="$(awk '/^MemTotal:/{print $2}' /proc/meminfo)"
    mem_available="$(awk '/^MemAvailable:/{print $2}' /proc/meminfo)"
    if [ "${mem_total:-0}" -gt 0 ]; then
        local mem_used=$(( mem_total - mem_available ))
        mem_usage=$(( mem_used * 100 / mem_total ))
    fi

    local load1; load1="$(awk '{print $1}' /proc/loadavg)"; load1="${load1:-0}"

    local disk_usage=0
    disk_usage="$(df /overlay 2>/dev/null \
        | awk 'NR==2{gsub(/%/,"",$5); print $5}')" || true
    disk_usage="${disk_usage:-0}"

    local temp="N/A"
    if [ -f /sys/class/thermal/thermal_zone0/temp ]; then
        local raw; raw="$(cat /sys/class/thermal/thermal_zone0/temp)"
        # Guard against MT7986 pre-patch kernel bug returning -274000.
        # Only accept positive readings that convert to a plausible SoC range.
        case "$raw" in
            ''|*[!0-9-]*) ;;
            -*)           ;;
            *)
                local t=$(( raw / 1000 ))
                if [ "$t" -ge 1 ] && [ "$t" -le 120 ]; then
                    temp="$t"
                fi
                ;;
        esac
    fi

    # FIX: awk int() is slightly more portable than cut for decimal truncation.
    local uptime_sec; uptime_sec="$(awk '{print int($1)}' /proc/uptime)"
    local upd=$(( uptime_sec / 86400 ))
    local uph=$(( (uptime_sec % 86400) / 3600 ))
    local upm=$(( (uptime_sec % 3600) / 60 ))

    update_baseline "cpu"    "$cpu_usage"
    update_baseline "memory" "$mem_usage"
    [ "$temp" != "N/A" ] && update_baseline "temp" "$temp"

    printf 'CPU:%s|MEM:%s|LOAD:%s|DISK:%s|TEMP:%s|UPTIME:%dd%dh%dm\n' \
        "$cpu_usage" "$mem_usage" "$load1" "$disk_usage" "$temp" \
        "$upd" "$uph" "$upm"
}

# ─── TRAFFIC STATS ────────────────────────────────────────────────────────────
_sysfs_bytes() {
    local f="/sys/class/net/${1}/statistics/${2}_bytes"
    [ -f "$f" ] && cat "$f" || printf '0\n'
}

_human_bytes() {
    local b="${1:-0}"
    if   [ "$b" -ge 1073741824 ]; then printf '%d GB' $(( b / 1073741824 ))
    elif [ "$b" -ge 1048576 ];    then printf '%d MB' $(( b / 1048576 ))
    elif [ "$b" -ge 1024 ];       then printf '%d KB' $(( b / 1024 ))
    else                               printf '%d B'  "$b"
    fi
}

# ── Guest traffic persistence ─────────────────────────────────────────────────
_guest_save_counters() {
    local rx; rx="$(_sysfs_bytes "$IF_GUEST" rx)"
    local tx; tx="$(_sysfs_bytes "$IF_GUEST" tx)"
    [ "$rx" -gt 0 ] || [ "$tx" -gt 0 ] || return 0
    printf '%s %s %s\n' "$(date +%s)" "$rx" "$tx" \
        >> "$BASELINE_DIR/guest_traffic_history"
    local lc; lc="$(wc -l < "$BASELINE_DIR/guest_traffic_history" 2>/dev/null || echo 0)"
    lc="${lc##* }"
    if [ "${lc:-0}" -gt 10080 ]; then
        local tmp; tmp="$(mktemp /tmp/gth.XXXXXX)"
        tail -10080 "$BASELINE_DIR/guest_traffic_history" > "$tmp" \
            && mv "$tmp" "$BASELINE_DIR/guest_traffic_history"
    fi
    printf '%s %s\n' "$rx" "$tx" > "$BASELINE_DIR/guest_last_counters"
}

_guest_total_traffic() {
    local rx=0 tx=0
    if [ -f "$BASELINE_DIR/guest_traffic_history" ]; then
        rx="$(awk 'BEGIN{m=0}{if($2>m)m=$2}END{print m}' \
            "$BASELINE_DIR/guest_traffic_history")"
        tx="$(awk 'BEGIN{m=0}{if($3>m)m=$3}END{print m}' \
            "$BASELINE_DIR/guest_traffic_history")"
    elif [ -f "$BASELINE_DIR/guest_last_counters" ]; then
        read -r rx tx < "$BASELINE_DIR/guest_last_counters" || true
    fi
    printf 'IN: %s / OUT: %s\n' "$(_human_bytes "${rx:-0}")" "$(_human_bytes "${tx:-0}")"
}

_iface_bw() {
    local iface="$1" label="$2"

    if [ ! -d "/sys/class/net/${iface}" ]; then
        if [ "$iface" = "$IF_GUEST" ]; then
            if [ -f "$BASELINE_DIR/guest_last_counters" ]; then
                local lrx ltx
                read -r lrx ltx < "$BASELINE_DIR/guest_last_counters" || true
                printf '  %-8s (offline — last seen: IN %s / OUT %s)\n' \
                    "$label" \
                    "$(_human_bytes "${lrx:-0}")" \
                    "$(_human_bytes "${ltx:-0}")"
            else
                printf '  %-8s (offline — no data yet)\n' "$label"
            fi
        else
            printf '  %-8s interface not found — check if_%s in /etc/config/router-monitor\n' \
                "$label" "$(printf '%s' "$label" | tr '[:upper:]' '[:lower:]')"
        fi
        return 0
    fi

    local now; now="$(date +%s)"
    local rx; rx="$(_sysfs_bytes "$iface" rx)"
    local tx; tx="$(_sysfs_bytes "$iface" tx)"

    local pf_rx="$STATE_DIR/bw_${iface}_rx"
    local pf_tx="$STATE_DIR/bw_${iface}_tx"
    local pf_ts="$STATE_DIR/bw_${iface}_ts"

    local prev_rx prev_tx prev_ts
    prev_rx="$(cat "$pf_rx" 2>/dev/null || printf '%s' "$rx")"
    prev_tx="$(cat "$pf_tx" 2>/dev/null || printf '%s' "$tx")"
    prev_ts="$(cat "$pf_ts" 2>/dev/null || printf '%s' "$now")"

    printf '%s\n' "$rx"  > "$pf_rx"
    printf '%s\n' "$tx"  > "$pf_tx"
    printf '%s\n' "$now" > "$pf_ts"

    local dt=$(( now - prev_ts )); [ "$dt" -le 0 ] && dt=1

    # Guard sysfs counter reset on interface recreate / reboot.
    local drx dtx
    drx=$(( rx - prev_rx )); [ "$drx" -lt 0 ] && drx=0
    dtx=$(( tx - prev_tx )); [ "$dtx" -lt 0 ] && dtx=0

    local rx_kbps=$(( drx * 8 / 1000 / dt ))
    local tx_kbps=$(( dtx * 8 / 1000 / dt ))

    local rx_rate tx_rate
    if [ "$rx_kbps" -ge 1000 ]; then rx_rate="$(( rx_kbps / 1000 )) Mbps"
    else rx_rate="${rx_kbps} kbps"; fi
    if [ "$tx_kbps" -ge 1000 ]; then tx_rate="$(( tx_kbps / 1000 )) Mbps"
    else tx_rate="${tx_kbps} kbps"; fi

    [ "$iface" = "$IF_GUEST" ] && _guest_save_counters

    printf '  %-8s IN: %-12s OUT: %-12s  (total IN: %s / OUT: %s)\n' \
        "$label" "$rx_rate" "$tx_rate" \
        "$(_human_bytes "$rx")" "$(_human_bytes "$tx")"
}

check_bandwidth_multi() {
    _iface_bw "$IF_LAN"   "LAN"
    _iface_bw "$IF_IOT"   "IoT"
    _iface_bw "$IF_GUEST" "Guest"
    _iface_bw "$IF_WAN"   "WAN"
}

# ─── CPU SUSTAINED LOAD ───────────────────────────────────────────────────────
check_cpu_sustained() {
    local current_cpu="$1"
    local hf="$STATE_DIR/cpu_load_history"
    local now; now="$(date +%s)"

    printf '%s:%s\n' "$now" "$current_cpu" >> "$hf"

    # Keep 2× the window to bound file growth.
    local trim_cutoff=$(( now - CPU_SUSTAINED_MIN * 120 ))
    local tmp; tmp="$(mktemp /tmp/cpuh.XXXXXX)"
    awk -F: -v c="$trim_cutoff" '$1>=c' "$hf" > "$tmp" && mv "$tmp" "$hf"

    local baseline; baseline="$(get_baseline cpu "$CPU_MIN_BASELINE")"
    local threshold=$(( baseline * 2 ))
    [ "$threshold" -lt 50 ] && threshold=50

    local window=$(( now - CPU_SUSTAINED_MIN * 60 ))
    local total_count high_count
    total_count="$(awk -F: -v w="$window" '$1>=w {c++} END{print c+0}' "$hf")"
    high_count="$(awk -F: -v w="$window" -v t="$threshold" \
        '$1>=w && $2>t {c++} END{print c+0}' "$hf")"

    # Require ≥2 samples and ≥CPU_HIGH_PCT% of them above threshold.
    [ "$total_count" -ge 2 ] && \
        [ $(( high_count * 100 )) -ge $(( total_count * CPU_HIGH_PCT )) ]
}

# ─── PORT → SERVICE ───────────────────────────────────────────────────────────
check_suspicious_ports() {
    local known="22 53 80 139 179 443 445 853 1900 3001 36055 4365 47672 5000 5353 5354 7681 8080 8125 9050 19999"

    local tmp;  tmp="$(mktemp  /tmp/portcheck.XXXXXX)"
    local tmp2; tmp2="$(mktemp /tmp/portcheck2.XXXXXX)"

    if command -v ss >/dev/null 2>&1; then
        ss -tlnp 2>/dev/null | awk 'NR>1 {
            n = split($4, a, ":"); port = a[n]
            if (port+0 == 0) next
            proc = "unknown"
            for (i=5; i<=NF; i++) {
                if ($i ~ /^users:/) {
                    f = $i
                    sub(/.*users:\(\("/, "", f)
                    sub(/".*/, "", f)
                    proc = f; break
                }
            }
            printf "%s %s\n", port, proc
        }' > "$tmp"
    else
        netstat -tulpn 2>/dev/null | awk '/LISTEN/ {
            n = split($4, a, ":"); port = a[n]
            if (port+0 == 0) next
            proc = "unknown"
            if (NF >= 7 && $7 ~ /\//) { split($7, p, "/"); proc = p[2] }
            printf "%s %s\n", port, proc
        }' > "$tmp"
    fi

    sort -k1,1n "$tmp" | awk '!seen[$1]++' | while read -r port proc; do
        case "$port" in *[!0-9]*) continue ;; esac
        if ! printf ' %s ' "$known" | grep -q " $port "; then
            printf '%s/%s\n' "$port" "$proc" >> "$tmp2"
        fi
    done

    local result=""
    [ -s "$tmp2" ] && result="$(tr '\n' ' ' < "$tmp2" | sed 's/ $//')"

    rm -f "$tmp" "$tmp2"
    printf '%s\n' "${result:-none}"
}

# ─── SECURITY ─────────────────────────────────────────────────────────────────
resolve_hostname() {
    local ip="$1" hn=""
    [ -f /tmp/dhcp.leases ] && \
        hn="$(awk -v i="$ip" '$3==i{print $4; exit}' /tmp/dhcp.leases)"
    printf '%s\n' "${hn:-$ip}"
}

check_config_changes() {
    local snap="/tmp/cfg_snap" prev="$STATE_DIR/cfg_snap_prev"
    {
        find /etc/config -type f -exec md5sum {} \; 2>/dev/null | sort
        apk list --installed --manifest 2>/dev/null | sort
        # Strip inline fw4 packet/byte counters so they don't trigger false
        # "firewall changed" alerts on every run.
        nft list ruleset 2>/dev/null \
            | sed 's/counter packets [0-9]* bytes [0-9]*/counter/g' \
            | md5sum
    } > "$snap"

    local changes=""
    if [ -f "$prev" ]; then
        if ! diff -q "$prev" "$snap" >/dev/null 2>&1; then
            local d; d="$(diff "$prev" "$snap" 2>/dev/null || true)"
            printf '%s\n' "$d" | grep -qF '/etc/config' && changes="${changes}config-files "
            printf '%s\n' "$d" | grep -q '^[<>].*\S.*\S' && {
                printf '%s\n' "$d" | grep -qF 'installed' && changes="${changes}packages "
            }
            printf '%s\n' "$d" | grep -q 'counter' && changes="${changes}firewall "
        fi
    fi
    mv "$snap" "$prev"
    printf '%s\n' "${changes:-none}"
}

check_security_enhanced() {
    local log_lines; log_lines="$(logread 2>/dev/null | tail -300)"

    local failed_logins port_scans fw_blocks
    failed_logins="$(printf '%s\n' "$log_lines" \
        | grep -ciE 'authentication failure|failed password|invalid user' || echo 0)"
    port_scans="$(printf '%s\n' "$log_lines" \
        | grep -ciE 'port.?scan|syn.?flood' || echo 0)"
    fw_blocks="$(printf '%s\n' "$log_lines" \
        | grep -ciE 'kernel.*DROP|kernel.*REJECT|nf_tables.*drop' || echo 0)"

    local known_file="$BASELINE_DIR/known_devices"
    local new_count=0

    # Epoch timestamp stored so BusyBox awk can compare integers directly
    # (BusyBox awk has no mktime()).
    awk 'NR>1 && $3!="0x0" && $4!="00:00:00:00:00:00" {print $1,$4}' \
        /proc/net/arp 2>/dev/null | \
    while read -r ip mac; do
        local hn; hn="$(resolve_hostname "$ip")"
        if ! grep -qsF "$mac" "$known_file" 2>/dev/null; then
            printf '%s|%s|%s|%s\n' \
                "$mac" "$ip" "$hn" "$(date +%s)" >> "$known_file"
        fi
    done

    if [ -f "$known_file" ]; then
        local cutoff; cutoff=$(( $(date +%s) - 300 ))
        new_count="$(awk -F'|' -v c="$cutoff" \
            '$4+0 >= c {n++} END{print n+0}' \
            "$known_file" 2>/dev/null || echo 0)"
    fi

    local cfg_changes; cfg_changes="$(check_config_changes)"
    local susp_ports;  susp_ports="$(check_suspicious_ports)"

    printf 'FAILED:%s|SCANS:%s|FW_DROPS:%s|NEW_DEV_COUNT:%s|CFG:%s|PORTS:%s\n' \
        "$failed_logins" "$port_scans" "$fw_blocks" \
        "$new_count" "$cfg_changes" "$susp_ports"
}

# ─── GUEST NETWORK ────────────────────────────────────────────────────────────
# Guest active = bridge IF_GUEST exists and has at least one wireless AP port.
# Client count = sum of stations across ALL wireless bridge ports (both radios).
_guest_client_count() {
    local count=0 port
    for port in "/sys/class/net/${IF_GUEST}/brif"/*; do
        [ -e "$port" ] || continue
        port="${port##*/}"
        local c
        c="$(iw dev "$port" station dump 2>/dev/null \
            | grep -c '^Station')" || c=0
        count=$(( count + c ))
    done
    printf '%d\n' "$count"
}

monitor_guest_network() {
    local active=0

    if [ -d "/sys/class/net/${IF_GUEST}/brif" ]; then
        local _port
        for _port in "/sys/class/net/${IF_GUEST}/brif"/*; do
            [ -e "$_port" ] || continue
            _port="${_port##*/}"
            if iw dev "$_port" info 2>/dev/null | grep -q 'type AP'; then
                active=1
                break
            fi
        done
    fi

    local prev_file="$STATE_DIR/guest_active"
    local prev; prev="$(cat "$prev_file" 2>/dev/null || echo 0)"
    printf '%s\n' "$active" > "$prev_file"

    if [ "$active" = "1" ] && [ "$prev" = "0" ]; then
        printf '%s:START\n' "$(date +%s)" >> "$GUEST_SESSION_LOG"
        rm -f "$BASELINE_DIR/guest_traffic_history" "$BASELINE_DIR/guest_last_counters"
        log_event "GUEST" "Guest network activated"
        send_telegram "Guest network <b>activated</b>" "info"

    elif [ "$active" = "0" ] && [ "$prev" = "1" ]; then
        [ -d "/sys/class/net/${IF_GUEST}" ] && _guest_save_counters
        _guest_session_report
    fi

    if [ "$active" = "1" ]; then
        local clients; clients="$(_guest_client_count)"
        printf '%s:C:%s\n' "$(date +%s)" "$clients" >> "$GUEST_SESSION_LOG"
        _guest_save_counters
    fi
}

_guest_session_report() {
    [ -f "$GUEST_SESSION_LOG" ] || return 0
    local start_ts
    start_ts="$(awk -F: '/START$/{ts=$1} END{print ts+0}' "$GUEST_SESSION_LOG")"
    [ "${start_ts:-0}" -le 0 ] && return 0

    local dur_min=$(( ( $(date +%s) - start_ts ) / 60 ))

    local max_clients
    max_clients="$(awk -F: '/:C:/{if($3+0>m)m=$3+0} END{print m+0}' \
        "$GUEST_SESSION_LOG")"

    local traffic; traffic="$(_guest_total_traffic)"

    send_telegram "Guest session ended.
Duration: ${dur_min} min
Peak clients: ${max_clients:-0}
Traffic: ${traffic}" "info"

    mv "$GUEST_SESSION_LOG" "${GUEST_SESSION_LOG%.log}_$(date '+%Y%m%d_%H%M%S').log"
}

# ─── CRITICAL EVENTS ──────────────────────────────────────────────────────────
process_critical_events() {
    local sys_stats; sys_stats="$(get_system_stats)"

    local cpu mem temp
    cpu="$(printf '%s\n'  "$sys_stats" | grep -o 'CPU:[0-9]*'  | cut -d: -f2)"
    mem="$(printf '%s\n'  "$sys_stats" | grep -o 'MEM:[0-9]*'  | cut -d: -f2)"
    temp="$(printf '%s\n' "$sys_stats" | grep -o 'TEMP:[^|]*'  | cut -d: -f2)"

    local events=""

    if check_cpu_sustained "${cpu:-0}"; then
        if alert_allowed "cpu_high"; then
            local bl; bl="$(get_baseline cpu "$CPU_MIN_BASELINE")"
            events="${events}CPU sustained high: ${cpu}% (baseline ${bl}%, ${CPU_SUSTAINED_MIN}+ min)
"
        fi
    else
        rm -f "$STATE_DIR/alert_cd_cpu_high"
    fi

    if [ "${mem:-0}" -gt "$MEM_ALERT_PCT" ]; then
        alert_allowed "mem_high" && \
            events="${events}Memory high: ${mem}% used
"
    else
        rm -f "$STATE_DIR/alert_cd_mem_high"
    fi

    # Temperature: only evaluate when a valid reading was obtained.
    if [ "$temp" != "N/A" ]; then
        local temp_bl; temp_bl="$(get_baseline temp 50)"
        local temp_threshold=$(( temp_bl + 15 ))
        [ "$temp_threshold" -lt "$TEMP_WARN" ] && temp_threshold="$TEMP_WARN"
        [ "$temp_threshold" -gt "$TEMP_CRIT" ] && temp_threshold="$TEMP_CRIT"
        local temp_clear=$(( temp_threshold - 5 ))

        if [ "$temp" -ge "$temp_threshold" ]; then
            if alert_allowed "temp_high"; then
                events="${events}Temperature high: ${temp}°C (threshold ${temp_threshold}°C)
"
            fi
        elif [ "$temp" -le "$temp_clear" ]; then
            rm -f "$STATE_DIR/alert_cd_temp_high"
        fi
    fi

    local sec; sec="$(check_security_enhanced)"
    local new_cnt cfg_chg fw_drops susp_ports
    new_cnt="$(printf '%s\n'    "$sec" | grep -o 'NEW_DEV_COUNT:[0-9]*' | cut -d: -f2)"
    cfg_chg="$(printf '%s\n'    "$sec" | grep -o 'CFG:[^|]*'            | cut -d: -f2-)"
    fw_drops="$(printf '%s\n'   "$sec" | grep -o 'FW_DROPS:[0-9]*'      | cut -d: -f2)"
    susp_ports="$(printf '%s\n' "$sec" | grep -o 'PORTS:[^|]*'          | cut -d: -f2-)"

    if [ "${new_cnt:-0}" -gt 0 ]; then
    local dev_cutoff; dev_cutoff=$(( $(date +%s) - 300 ))
    local dev_details
    dev_details="$(awk -F'|' -v c="$dev_cutoff" \
        '$4+0 >= c {printf "  %s  %s  [%s]\n", $2, $3, $1}' \
        "$BASELINE_DIR/known_devices" 2>/dev/null || true)"
    events="${events}New device(s) seen (${new_cnt}):
${dev_details}
"
	fi
    [ "${cfg_chg:-none}" != "none" ] && [ -n "$cfg_chg" ] && \
        alert_allowed "cfg_change" && \
        events="${events}Config changed: ${cfg_chg}
"
    [ "${fw_drops:-0}" -gt 30 ] && alert_allowed "fw_high" && \
        events="${events}Firewall drops high: ${fw_drops}
"
    if [ "${susp_ports:-none}" != "none" ] && [ -n "$susp_ports" ]; then
        alert_allowed "susp_ports" && \
            events="${events}Suspicious listening ports: ${susp_ports}
"
    fi

    if [ -n "$events" ]; then
        local uptime; uptime="$(printf '%s\n' "$sys_stats" \
            | grep -o 'UPTIME:[^|]*' | cut -d: -f2-)"
        send_telegram "Uptime: ${uptime}

${events}" "critical"
    fi
}

# ─── DAILY REPORT ─────────────────────────────────────────────────────────────
generate_daily_report() {
    local sys_stats; sys_stats="$(get_system_stats)"
    local sec;       sec="$(check_security_enhanced)"
    local bw;        bw="$(check_bandwidth_multi)"

    local cpu mem load disk temp uptime
    cpu="$(printf '%s\n'    "$sys_stats" | grep -o 'CPU:[0-9]*'   | cut -d: -f2)"
    mem="$(printf '%s\n'    "$sys_stats" | grep -o 'MEM:[0-9]*'   | cut -d: -f2)"
    load="$(printf '%s\n'   "$sys_stats" | grep -o 'LOAD:[^|]*'   | cut -d: -f2)"
    disk="$(printf '%s\n'   "$sys_stats" | grep -o 'DISK:[0-9]*'  | cut -d: -f2)"
    temp="$(printf '%s\n'   "$sys_stats" | grep -o 'TEMP:[^|]*'   | cut -d: -f2)"
    uptime="$(printf '%s\n' "$sys_stats" | grep -o 'UPTIME:[^|]*' | cut -d: -f2)"

    local failed fw_drops new_cnt susp
    failed="$(printf '%s\n'   "$sec" | grep -o 'FAILED:[0-9]*'        | cut -d: -f2)"
    fw_drops="$(printf '%s\n' "$sec" | grep -o 'FW_DROPS:[0-9]*'      | cut -d: -f2)"
    new_cnt="$(printf '%s\n'  "$sec" | grep -o 'NEW_DEV_COUNT:[0-9]*' | cut -d: -f2)"
    susp="$(printf '%s\n'     "$sec" | grep -o 'PORTS:[^|]*'          | cut -d: -f2-)"

    local guest_state="Inactive"
    [ "$(cat "$STATE_DIR/guest_active" 2>/dev/null || echo 0)" = "1" ] && \
        guest_state="Active"

    local report
    report="$(printf \
'<b>📊 Daily Report — %s</b>

<b>System</b>
CPU: %s%%   Mem: %s%%   Load: %s
Disk: %s%%   Temp: %s°C
Uptime: %s

<b>Network</b>
%s
<b>Security</b>
Failed logins: %s
Firewall drops: %s
New devices: %s
Suspicious ports: %s

<b>Guest Wi-Fi:</b> %s' \
        "$(date '+%Y-%m-%d')" \
        "$cpu" "$mem" "$load" \
        "$disk" "$temp" "$uptime" \
        "$bw" \
        "${failed:-0}" "${fw_drops:-0}" \
        "${new_cnt:-0}" "${susp:-none}" \
        "$guest_state")"

    send_telegram "$report" "info"
}

# ─── WEEKLY REPORT + BACKUP ───────────────────────────────────────────────────
generate_weekly_report() {
    local ts; ts="$(date '+%Y%m%d_%H%M%S')"
    local report_file="/tmp/weekly_report_${ts}.txt"
    local backup_file="/tmp/router_backup_${ts}.tar.gz"

    log_event "WEEKLY" "Starting weekly report generation"

    # Cache stats once to avoid running top/thermal twice.
    local cached_stats; cached_stats="$(get_system_stats)"

    {
        printf '=== WEEKLY ROUTER REPORT ===\n'
        printf 'Generated : %s\n' "$(date)"
        printf 'Hostname  : %s\n\n' "$HOSTNAME"

        printf '=== SYSTEM OVERVIEW ===\n'
        printf '%s\n' "$cached_stats" | tr '|' '\n'
        printf '\nBaselines:\n'
        printf '  CPU      : %s%%\n'   "$(get_baseline cpu    N/A)"
        printf '  Memory   : %s%%\n'   "$(get_baseline memory N/A)"
        printf '  Temp     : %s°C\n\n' "$(get_baseline temp   N/A)"

        printf '=== NETWORK TRAFFIC ===\n'
        check_bandwidth_multi
        printf '\nGuest traffic (week total): %s\n\n' "$(_guest_total_traffic)"

        printf '=== SECURITY EVENTS ===\n'
        check_security_enhanced | tr '|' '\n'
        printf '\nKnown devices:\n'
        if [ -f "$BASELINE_DIR/known_devices" ]; then
            awk -F'|' '{printf "  %-17s  %-15s  %-20s  %s\n",$1,$2,$3,$4}' \
                "$BASELINE_DIR/known_devices" | head -50
        fi
        printf '\n'

        printf '=== SYSTEM INFORMATION ===\n'
        uname -a
        printf '\n'
        cat /etc/openwrt_release 2>/dev/null || true
        printf '\n'
        grep -E 'system type|machine|Hardware' /proc/cpuinfo 2>/dev/null | head -3 || true

        printf '\n=== FILESYSTEM ===\n'
        df -h

        printf '\n=== MEMORY ===\n'
        grep -E '^Mem|^Swap' /proc/meminfo

        printf '\n=== INTERFACES ===\n'
        ip -brief addr show

        printf '\n=== ROUTES ===\n'
        ip route show

        printf '\n=== WI-FI ===\n'
        iw dev 2>/dev/null | awk '/Interface/{print $2}' | while read -r d; do
            printf 'Interface %s:\n' "$d"
            iw dev "$d" station dump 2>/dev/null \
                | grep -E 'Station|signal:|tx bitrate:|rx bitrate:' || true
        done

        printf '\n=== DHCP LEASES ===\n'
        cat /tmp/dhcp.leases 2>/dev/null || printf '(none)\n'

        printf '\n=== LISTENING PORTS ===\n'
        ss -tlnp 2>/dev/null || netstat -tulpn 2>/dev/null || true

        printf '\n=== NFTABLES SUMMARY ===\n'
        nft list ruleset 2>/dev/null \
            | grep -E 'chain|policy|counter' | head -40 || true

        printf '\n=== CRON JOBS ===\n'
        crontab -l 2>/dev/null || printf '(none)\n'

        printf '\n=== PROCESS LIST ===\n'
        ps w 2>/dev/null | head -30

        printf '\n=== SYSLOG TAIL (100 lines) ===\n'
        logread 2>/dev/null | tail -100

        printf '\n=== MONITOR LOG TAIL (50 lines) ===\n'
        tail -50 "$MONITOR_LOG" 2>/dev/null || printf '(empty)\n'
    } > "$report_file" 2>&1
    log_event "WEEKLY" "Report written: $report_file"

    if sysupgrade --create-backup "$backup_file" >/dev/null 2>&1; then
        log_event "BACKUP" "sysupgrade backup created: $backup_file"
    else
        log_event "BACKUP" "sysupgrade failed — falling back to manual tar"
        tar -czf "$backup_file" \
            /etc/config           \
            /etc/crontabs         \
            /etc/dropbear         \
            /etc/nftables.d       \
            /etc/apk              \
            /etc/ssl              \
            /etc/passwd /etc/shadow /etc/group /etc/hosts \
            /etc/rc.local         \
            /etc/sysctl.conf      \
            /etc/sysupgrade.conf  \
            /etc/uhttpd.crt /etc/uhttpd.key \
            /etc/adguardhome.yaml \
            /etc/backup/          \
            /etc/monitor_baseline/ \
            /usr/bin/*.sh         \
            2>/dev/null || true
        log_event "BACKUP" "Manual tar backup created: $backup_file"
    fi

    send_telegram_file "$report_file" "Weekly report — $HOSTNAME — $(date '+%Y-%m-%d')"
    send_telegram_file "$backup_file" "Config backup  — $HOSTNAME — $(date '+%Y-%m-%d')"

    local uptime_str; uptime_str="$(printf '%s\n' "$cached_stats" \
        | grep -o 'UPTIME:[^|]*' | cut -d: -f2-)"

    local r_kb t_kb
    r_kb="$(wc -c < "$report_file" 2>/dev/null | awk '{printf "%d",$1/1024}')"
    t_kb="$(wc -c < "$backup_file" 2>/dev/null | awk '{printf "%d",$1/1024}')"

    send_telegram "Weekly report + backup sent.
Report : ${r_kb} KB
Backup : ${t_kb} KB
Uptime : ${uptime_str}
Avg CPU: $(get_baseline cpu N/A)%   Avg Temp: $(get_baseline temp N/A)°C
Guest traffic (week): $(_guest_total_traffic)" "info"

    log_event "WEEKLY" "Done — report ${r_kb}KB backup ${t_kb}KB"

    ( sleep 300 && rm -f "$report_file" "$backup_file" ) &
}

# ─── INTERFACE DETECTION HELPER ───────────────────────────────────────────────
show_interfaces() {
    printf '=== Kernel interfaces (ip link) ===\n'
    ip -brief link show | awk '{printf "  %-20s %s\n", $1, $3}'

    printf '\n=== Bridges and their ports ===\n'
    command -v bridge >/dev/null 2>&1 && \
        bridge link show 2>/dev/null \
        | awk '{printf "  master=%-12s port=%s\n", $7, $2}' || true

    printf '\n=== Wireless interfaces (iw dev) ===\n'
    iw dev 2>/dev/null | awk '
        /Interface/ { iface=$2; type=""; ssid="" }
        /type/      { type=$2 }
        /ssid/      { ssid=$2 }
        /channel/   { printf "  %-12s type=%-10s ssid=%s\n", iface, type, ssid }
    ' || true

    printf '\n=== UCI logical → kernel device mapping ===\n'
    for net in $(uci show network 2>/dev/null \
        | grep '=interface' | cut -d. -f2 | cut -d= -f1); do
        local dev
        dev="$(uci get "network.${net}.device" 2>/dev/null \
            || uci get "network.${net}.ifname" 2>/dev/null \
            || echo "(unset)")"
        printf '  UCI %-15s → kernel %s\n' "$net" "$dev"
    done

    printf '\n=== Paste these into /etc/config/router-monitor ===\n'
    printf "  option if_lan    \"%s\"\n" \
        "$(ip -br link | awk '/^br-lan /{print $1}')"
    printf "  option if_iot    \"%s\"\n" \
        "$(ip -br link | awk '/^br-iot|^lan_iot/{print $1}' | head -1)"
    printf "  option if_guest  \"%s\"\n" \
        "$(ip -br link | awk '/^br-guest/{print $1}' | head -1)"
    printf "  option if_wan    \"%s\"\n" \
        "$(uci -q get network.wan.device 2>/dev/null \
            || uci -q get network.WAN.device 2>/dev/null \
            || ip -br link | awk '!/^lo|^br-|^wlan/{print $1}' | head -1)"
}

# ─── MAIN DISPATCH ────────────────────────────────────────────────────────────
CMD="${1:-monitor}"

case "$CMD" in
    monitor|critical|guest|daily|weekly|baseline)
        _acquire_lock
        ;;
esac

case "$CMD" in
    monitor)
        SUB="${2:-all}"
        case "$SUB" in
            system)   log_event "MONITOR" "SYS: $(get_system_stats)" ;;
            network)  log_event "MONITOR" "NET: $(check_bandwidth_multi | tr '\n' '|')" ;;
            security) log_event "MONITOR" "SEC: $(check_security_enhanced)" ;;
            guest)    monitor_guest_network ;;
            all)
                log_event "MONITOR" "SYS: $(get_system_stats)"
                log_event "MONITOR" "NET: $(check_bandwidth_multi | tr '\n' '|')"
                log_event "MONITOR" "SEC: $(check_security_enhanced)"
                monitor_guest_network
                ;;
            *) log_event "WARN" "unknown sub-command: $SUB" ;;
        esac
        ;;
    critical)    process_critical_events ;;
    guest)       monitor_guest_network ;;
    daily)       generate_daily_report ;;
    weekly)      generate_weekly_report ;;
    interfaces)  show_interfaces ;;
    baseline)
        rm -f "$BASELINE_DIR"/*_baseline "$BASELINE_DIR"/*_history
        send_telegram "Baselines reset — recalibrating over the next few hours." "info"
        ;;
    status)
        printf '=== Router Monitor Status ===\n'
        printf 'System:\n'; get_system_stats | tr '|' '\n'
        printf '\nNetwork:\n'; check_bandwidth_multi
        printf '\nGuest traffic (week): %s\n' "$(_guest_total_traffic)"
        printf '\nSecurity:\n'; check_security_enhanced | tr '|' '\n'
        printf '\nBaselines — CPU: %s%%  Mem: %s%%  Temp: %s°C\n' \
            "$(get_baseline cpu N/A)" \
            "$(get_baseline memory N/A)" \
            "$(get_baseline temp N/A)"
        ;;
    test)
        send_telegram "✅ Test — monitoring operational on <b>$(html_escape "$HOSTNAME")</b>." "info"
        ;;
    *)
        cat <<'EOF'
Usage: router-monitor.sh <command> [sub]

  monitor [system|network|security|guest|all]  Run monitoring checks (default: all)
  critical      Evaluate and alert on critical conditions
  guest         Monitor guest Wi-Fi session
  daily         Send daily summary to Telegram
  weekly        Send weekly report + sysupgrade backup to Telegram
  interfaces    Auto-detect kernel interface names and print config snippet
  baseline      Reset all baseline history
  status        Print current stats to stdout
  test          Send a test Telegram message
EOF
        exit 1
        ;;
esac
