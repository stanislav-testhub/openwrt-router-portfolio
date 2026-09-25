#!/bin/sh
# review_apk_new.sh - Review and selectively delete .apk-new config files
# Usage: review_apk_new.sh [--auto-clean] [--dry-run]

LOG_TAG="review-apk-new"
MODE="${1:-interactive}"
STATS_FILE="/tmp/review_apk_stats.$$"

FILES=$(find /etc -name '*.apk-new' 2>/dev/null)

if [ -z "$FILES" ]; then
    echo "No .apk-new files found. Nothing to review."
    logger -t "$LOG_TAG" -p daemon.info "No .apk-new files found."
    exit 0
fi

TOTAL=$(echo "$FILES" | wc -l)
# Use a temp file to pass counters out of the subshell
printf "DELETED=0\\nKEPT=0\\nSKIPPED=0\\n" > "$STATS_FILE"

echo "Found $TOTAL .apk-new file(s) in /etc"
echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"

echo "$FILES" | while IFS= read -r apk_new_file; do
    orig="${apk_new_file%.apk-new}"
    echo ""
    echo "File: $apk_new_file"

    if [ ! -f "$orig" ]; then
        echo "  WARNING: Original does not exist: $orig"
        echo "  -> New config would be placed here."
    else
        echo "  Diff vs original ($orig):"
        echo "  ──────────────────────────────"
        diff_out=$(diff "$orig" "$apk_new_file" 2>/dev/null)
        if [ -z "$diff_out" ]; then
            echo "  Identical — safe to delete .apk-new"
        else
            echo "$diff_out" | sed 's/^/  /'
        fi
        echo "  ──────────────────────────────"
    fi

    case "$MODE" in
    "--dry-run")
        echo "  [dry-run] Would prompt for action."
        . "$STATS_FILE"; SKIPPED=$((SKIPPED + 1)); printf "DELETED=%d\\nKEPT=%d\\nSKIPPED=%d\\n" "$DELETED" "$KEPT" "$SKIPPED" > "$STATS_FILE"
        ;;
    "--auto-clean")
        rm -f "$apk_new_file"
        echo "  Deleted (auto-clean mode)."
        logger -t "$LOG_TAG" -p daemon.info "Deleted: $apk_new_file"
        . "$STATS_FILE"; DELETED=$((DELETED + 1)); printf "DELETED=%d\\nKEPT=%d\\nSKIPPED=%d\\n" "$DELETED" "$KEPT" "$SKIPPED" > "$STATS_FILE"
        ;;
    *)
        printf "  Action: [d]elete / [k]eep / [r]eplace original / [s]kip all? (d/k/r/s): "
        read -r answer </dev/tty
        case "$answer" in
        d|D)
            rm -f "$apk_new_file"
            echo "  Deleted."
            logger -t "$LOG_TAG" -p daemon.info "Deleted: $apk_new_file"
            . "$STATS_FILE"; DELETED=$((DELETED + 1)); printf "DELETED=%d\\nKEPT=%d\\nSKIPPED=%d\\n" "$DELETED" "$KEPT" "$SKIPPED" > "$STATS_FILE"
            ;;
        r|R)
            if [ -f "$orig" ]; then
                cp "$orig" "${orig}.bak"
                mv "$apk_new_file" "$orig"
                echo "  Original replaced (backup: ${orig}.bak)."
                logger -t "$LOG_TAG" -p daemon.info "Replaced $orig with $apk_new_file (backup saved)"
            else
                mv "$apk_new_file" "$orig"
                echo "  Placed as new config: $orig"
                logger -t "$LOG_TAG" -p daemon.info "Placed new: $orig"
            fi
            . "$STATS_FILE"; DELETED=$((DELETED + 1)); printf "DELETED=%d\\nKEPT=%d\\nSKIPPED=%d\\n" "$DELETED" "$KEPT" "$SKIPPED" > "$STATS_FILE"
            ;;
        s|S)
            echo "  Skipping all remaining."
            logger -t "$LOG_TAG" -p daemon.warn "User skipped all remaining."
            break
            ;;
        *)
            echo "  Kept."
            logger -t "$LOG_TAG" -p daemon.info "Kept: $apk_new_file"
            . "$STATS_FILE"; KEPT=$((KEPT + 1)); printf "DELETED=%d\\nKEPT=%d\\nSKIPPED=%d\\n" "$DELETED" "$KEPT" "$SKIPPED" > "$STATS_FILE"
            ;;
        esac
        ;;
    esac
done

# Read final counters from temp file (survives subshell)
. "$STATS_FILE"
rm -f "$STATS_FILE"

echo ""
echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
echo "Done. Total=$TOTAL | Deleted=$DELETED | Kept=$KEPT"
logger -t "$LOG_TAG" -p daemon.info "Review complete: total=$TOTAL deleted=$DELETED kept=$KEPT"
