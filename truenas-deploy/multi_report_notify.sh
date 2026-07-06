#!/bin/bash
# multi_report_notify.sh
# Wrapper around multi_report.sh that sends a Telegram summary
# and uploads a plain-text report to Nextcloud via WebDAV.
#
# Cron should point to this script instead of multi_report.sh directly.
# This script calls multi_report.sh internally.
#
# Usage:
#   bash multi_report_notify.sh           normal run
#   bash multi_report_notify.sh -test     skip multi_report.sh, use dummy data
#                                         verifies Telegram and Nextcloud are wired up

LANG="en_US.UTF-8"
SCRIPT_DIR=$( cd -- "$( dirname -- "${BASH_SOURCE[0]}" )" &> /dev/null && pwd )

# Parse arguments
TEST_MODE=false
if [[ "$1" == "-test" ]]; then
    TEST_MODE=true
    echo "=== TEST MODE — multi_report.sh will NOT be run ==="
    echo ""
fi

# Load credentials and config
CONFIG_FILE="$SCRIPT_DIR/notify_config.txt"
if [[ ! -f "$CONFIG_FILE" ]]; then
    echo "ERROR: notify_config.txt not found at $CONFIG_FILE"
    exit 1
fi
source "$CONFIG_FILE"

# Validate required config values are set
for VAR in TELEGRAM_BOT_TOKEN TELEGRAM_CHAT_ID NEXTCLOUD_URL NEXTCLOUD_USER NEXTCLOUD_APP_PASSWORD NEXTCLOUD_UPLOAD_PATH; do
    if [[ -z "${!VAR}" ]]; then
        echo "ERROR: $VAR is not set in notify_config.txt"
        exit 1
    fi
done

DATESTAMP=$(date +%Y-%m-%d)
TIMESTAMP=$(date +"%Y-%m-%d %H:%M")
REPORT_FILE="/tmp/truenas_report_${DATESTAMP}.txt"
LOG_DIR="$SCRIPT_DIR/DS_Logs"
LOG_FILE="$LOG_DIR/drive_test_$(date +%d).txt"

##############################################################################
# STEP 1 — Run multi_report.sh (skipped in test mode)
##############################################################################

if [[ "$TEST_MODE" == "false" ]]; then
    echo "[$TIMESTAMP] Running multi_report.sh..."
    bash "$SCRIPT_DIR/multi_report.sh"
    MR_EXIT=$?
    if [[ $MR_EXIT -ne 0 ]]; then
        echo "WARNING: multi_report.sh exited with code $MR_EXIT"
    fi
else
    echo "Skipping multi_report.sh (test mode)"
fi

##############################################################################
# STEP 2 — Collect data (or inject dummy data in test mode)
##############################################################################

if [[ "$TEST_MODE" == "true" ]]; then

    # Dummy data — exactly mirrors real output format so you see what the real
    # message will look like. Change these values to simulate error states too.
    UPTIME_STR="12d 4h (dummy)"
    ZPOOL_STATUS="(dummy — not collected in test mode)"
    POOL_LINES="  ✅ tank  ONLINE  3.2T / 8.0T used\n  ✅ fast  ONLINE  180G / 500G used\n"
    SCRUB_LINES="  ✅ tank  Jun 28 2026  2:14:05  no errors\n  ✅ fast  Jun 28 2026  0:22:11  no errors\n"
    SMART_TEST_LINES="  ✅ sda — Short initiated\n  ✅ nvme0 — Long initiated\n"
    SMART_HEALTH_LINES="  ✅ sda — PASSED\n  ✅ sdb — PASSED\n  ✅ sdc — PASSED\n  ✅ nvme0 — PASSED\n"
    HAS_ISSUES=false
    OVERALL="✅ All clear  (TEST MODE — dummy data)"

else

    # --- Pool status ---
    ZPOOL_STATUS=$(zpool status 2>/dev/null)
    ZPOOL_LIST=$(zpool list -H -o name,allocated,size,health 2>/dev/null)

    # --- Uptime ---
    UPTIME_DAYS=$(awk '{print int($1/86400)}' /proc/uptime 2>/dev/null)
    UPTIME_HOURS=$(awk '{print int(($1%86400)/3600)}' /proc/uptime 2>/dev/null)
    if [[ $UPTIME_DAYS -gt 0 ]]; then
        UPTIME_STR="${UPTIME_DAYS}d ${UPTIME_HOURS}h"
    else
        UPTIME_STR="${UPTIME_HOURS}h"
    fi

    # --- Overall SMART health per drive (pass/fail verdict only) ---
    SMART_HEALTH_LINES=""
    for dev in $(lsblk -d -n -o NAME 2>/dev/null | grep -E '^sd|^nvme'); do
        verdict=$(smartctl -H /dev/$dev 2>/dev/null | grep -i "overall-health\|result" | awk -F: '{print $2}' | xargs)
        if [[ -z "$verdict" ]]; then
            verdict="UNKNOWN"
        fi
        if echo "$verdict" | grep -qi "PASSED\|OK"; then
            SMART_HEALTH_LINES="${SMART_HEALTH_LINES}  ✅ ${dev} — ${verdict}\n"
        else
            SMART_HEALTH_LINES="${SMART_HEALTH_LINES}  ❌ ${dev} — ${verdict}\n"
        fi
    done

    # --- SMART tests run today (from DS_Logs) ---
    SMART_TEST_LINES=""
    if [[ -f "$LOG_FILE" ]]; then
        while IFS= read -r line; do
            if echo "$line" | grep -qiE "short test|long test|short smart|long smart"; then
                drive=$(echo "$line" | grep -oE 'sd[a-z]+|nvme[0-9]+' | head -1)
                type=$(echo "$line" | grep -oiE 'short|long' | head -1)
                if echo "$line" | grep -qi "started\|initiated\|running\|accepted"; then
                    SMART_TEST_LINES="${SMART_TEST_LINES}  ✅ ${drive} — ${type^} initiated\n"
                elif echo "$line" | grep -qi "fail\|error"; then
                    SMART_TEST_LINES="${SMART_TEST_LINES}  ❌ ${drive} — ${type^} FAILED\n"
                fi
            fi
        done < "$LOG_FILE"
    fi
    if [[ -z "$SMART_TEST_LINES" ]]; then
        SMART_TEST_LINES="  No tests run today\n"
    fi

    # --- Pool capacity and scrub info ---
    POOL_LINES=""
    SCRUB_LINES=""
    HAS_ISSUES=false

    while IFS= read -r pool_line; do
        pool_name=$(echo "$pool_line" | awk '{print $1}')
        alloc=$(echo "$pool_line" | awk '{print $2}')
        size=$(echo "$pool_line" | awk '{print $3}')
        health=$(echo "$pool_line" | awk '{print $4}')

        if [[ "$health" == "ONLINE" ]]; then
            icon="✅"
        else
            icon="❌"
            HAS_ISSUES=true
        fi
        POOL_LINES="${POOL_LINES}  ${icon} ${pool_name}  ${health}  ${alloc} / ${size} used\n"

        # Scrub info for this pool from zpool status
        scrub_line=$(echo "$ZPOOL_STATUS" | awk "/pool: ${pool_name}/,/pool:/" | grep "scan:")
        if [[ -n "$scrub_line" ]]; then
            if echo "$scrub_line" | grep -qi "scrub repaired"; then
                scrub_date=$(echo "$scrub_line" | grep -oE '[A-Z][a-z]+ [0-9]+ [0-9]+' | head -1)
                scrub_duration=$(echo "$scrub_line" | grep -oE '[0-9]+:[0-9]+:[0-9]+' | head -1)
                scrub_errors=$(echo "$scrub_line" | grep -oE '[0-9]+ errors' | head -1)
                if echo "$scrub_line" | grep -qi " 0 errors\|with 0 "; then
                    SCRUB_LINES="${SCRUB_LINES}  ✅ ${pool_name}  ${scrub_date}  ${scrub_duration}  no errors\n"
                else
                    SCRUB_LINES="${SCRUB_LINES}  ⚠️ ${pool_name}  ${scrub_date}  ${scrub_duration}  ${scrub_errors}\n"
                    HAS_ISSUES=true
                fi
            elif echo "$scrub_line" | grep -qi "in progress"; then
                SCRUB_LINES="${SCRUB_LINES}  🔄 ${pool_name}  scrub in progress\n"
            else
                SCRUB_LINES="${SCRUB_LINES}  — ${pool_name}  no scrub data\n"
            fi
        else
            SCRUB_LINES="${SCRUB_LINES}  — ${pool_name}  no scrub data\n"
        fi
    done <<< "$ZPOOL_LIST"

    # Check SMART health for any failures
    if echo -e "$SMART_HEALTH_LINES" | grep -q "❌"; then
        HAS_ISSUES=true
    fi

    # Overall status line
    if [[ "$HAS_ISSUES" == "true" ]]; then
        OVERALL="⚠️ Issues detected — check Nextcloud for full report"
    else
        OVERALL="✅ All clear"
    fi

fi  # end test/live branch

##############################################################################
# STEP 3 — Build report file (uploaded to Nextcloud)
##############################################################################

{
echo "TrueNAS Daily Report — $TIMESTAMP"
if [[ "$TEST_MODE" == "true" ]]; then
    echo "*** TEST MODE — dummy data ***"
fi
echo "========================================"
echo ""
echo "POOLS"
echo -e "$POOL_LINES"
echo "LAST SCRUB"
echo -e "$SCRUB_LINES"
echo "SMART TESTS RUN TODAY"
echo -e "$SMART_TEST_LINES"
echo "OVERALL SMART HEALTH"
echo -e "$SMART_HEALTH_LINES"
echo "UPTIME: $UPTIME_STR"
echo ""
echo "----------------------------------------"
echo "FULL ZPOOL STATUS"
echo "----------------------------------------"
echo "$ZPOOL_STATUS"
echo ""
echo "----------------------------------------"
echo "DRIVE SELFTEST LOG"
echo "----------------------------------------"
if [[ -f "$LOG_FILE" ]]; then
    cat "$LOG_FILE"
else
    echo "No log file found at $LOG_FILE"
fi
} > "$REPORT_FILE"

##############################################################################
# STEP 4 — Upload to Nextcloud via WebDAV
##############################################################################

if [[ "$TEST_MODE" == "true" ]]; then
    REPORT_FILENAME="truenas_report_TEST_${DATESTAMP}.txt"
else
    REPORT_FILENAME="truenas_report_${DATESTAMP}.txt"
fi

WEBDAV_URL="${NEXTCLOUD_URL}/remote.php/dav/files/${NEXTCLOUD_USER}${NEXTCLOUD_UPLOAD_PATH}${REPORT_FILENAME}"

echo "Uploading report to Nextcloud..."
UPLOAD_RESULT=$(curl --silent --output /dev/null --write-out "%{http_code}" \
    --user "${NEXTCLOUD_USER}:${NEXTCLOUD_APP_PASSWORD}" \
    --upload-file "$REPORT_FILE" \
    "$WEBDAV_URL")

if [[ "$UPLOAD_RESULT" == "201" ]] || [[ "$UPLOAD_RESULT" == "204" ]]; then
    echo "Upload successful (HTTP $UPLOAD_RESULT)"
    UPLOAD_STATUS="✅ Uploaded"
else
    echo "Upload failed (HTTP $UPLOAD_RESULT)"
    UPLOAD_STATUS="❌ Upload failed (HTTP $UPLOAD_RESULT)"
    HAS_ISSUES=true
    OVERALL="⚠️ Issues detected — upload also failed"
fi

##############################################################################
# STEP 5 — Send Telegram message
##############################################################################

TELEGRAM_MSG=$(printf "🖥 <b>TrueNAS — %s</b>\n\n<b>Pools</b>\n%s\n<b>Last Scrub</b>\n%s\n<b>SMART Tests Today</b>\n%s\n<b>Overall SMART Health</b>\n%s\nUptime: %s\n\nNextcloud: %s\n\n%s" \
    "$TIMESTAMP" \
    "$(echo -e "$POOL_LINES")" \
    "$(echo -e "$SCRUB_LINES")" \
    "$(echo -e "$SMART_TEST_LINES")" \
    "$(echo -e "$SMART_HEALTH_LINES")" \
    "$UPTIME_STR" \
    "$UPLOAD_STATUS" \
    "$OVERALL")

echo "Sending Telegram notification..."
TELEGRAM_RESULT=$(curl --silent --output /dev/null --write-out "%{http_code}" \
    --data-urlencode "chat_id=${TELEGRAM_CHAT_ID}" \
    --data-urlencode "text=${TELEGRAM_MSG}" \
    --data-urlencode "parse_mode=HTML" \
    "https://api.telegram.org/bot${TELEGRAM_BOT_TOKEN}/sendMessage")

if [[ "$TELEGRAM_RESULT" == "200" ]]; then
    echo "Telegram notification sent successfully"
else
    echo "Telegram notification failed (HTTP $TELEGRAM_RESULT)"
fi

##############################################################################
# Cleanup
##############################################################################

rm -f "$REPORT_FILE"

echo "[$( date +"%Y-%m-%d %H:%M")] Done."
