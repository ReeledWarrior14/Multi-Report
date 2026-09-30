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

    # --- Overall SMART health + self-test results per drive ---
    #
    # Two independent facts per drive:
    #   1. -H  : the drive's current SMART overall-health assessment. This stays
    #            PASSED even after an individual self-test failed (unless the
    #            failure tripped a SMART threshold), so it is NOT sufficient on
    #            its own to catch a failed test.
    #   2. -l selftest : the self-test result log. A failed short/long test
    #            shows a Status other than "Completed without error" here. This
    #            is the authoritative source for "did a test fail".
    # A drive is marked failed if EITHER the health bit is bad OR its most
    # recent self-test did not complete without error.
    #
    # "SMART tests run today" is also derived from -l selftest (LifeTime hours
    # vs current power-on hours), NOT from the DS_Logs file: with drive_selftest
    # in Silent mode the DS_Logs file records no per-drive test lines at all.
    SMART_HEALTH_LINES=""
    SMART_TEST_LINES=""
    for dev in $(lsblk -d -n -o NAME 2>/dev/null | grep -E '^sd|^nvme'); do
        # (1) current overall-health assessment
        verdict=$(smartctl -H /dev/"$dev" 2>/dev/null \
            | grep -i "overall-health\|SMART Health Status\|test result" \
            | awk -F: '{print $2}' | xargs)
        [[ -z "$verdict" ]] && verdict="UNKNOWN"

        # (2) self-test log: newest entry's status + LifeTime(hours)
        selftest=$(smartctl -l selftest /dev/"$dev" 2>/dev/null)
        # The result table lines start with "# N". Grab the newest (first) one.
        newest_test=$(echo "$selftest" | grep -E '^#[[:space:]]*[0-9]+' | head -1)
        # Any table row whose status is not "Completed without error" = a failure.
        failed_test=$(echo "$selftest" | grep -E '^#[[:space:]]*[0-9]+' \
            | grep -vi "Completed without error" | head -1)

        # Health icon: bad if health bit is not PASSED/OK, OR a self-test failed.
        if echo "$verdict" | grep -qi "PASSED\|OK" && [[ -z "$failed_test" ]]; then
            SMART_HEALTH_LINES="${SMART_HEALTH_LINES}  ✅ ${dev} — ${verdict}\n"
        elif [[ -n "$failed_test" ]]; then
            # Surface the failing self-test status even if -H still says PASSED.
            fail_status=$(echo "$failed_test" | sed -E 's/^#[[:space:]]*[0-9]+[[:space:]]+//' \
                | awk -F'  +' '{print $2}' | xargs)
            [[ -z "$fail_status" ]] && fail_status="self-test failed"
            SMART_HEALTH_LINES="${SMART_HEALTH_LINES}  ❌ ${dev} — ${verdict} (self-test: ${fail_status})\n"
            HAS_TEST_FAILURE=true
        else
            SMART_HEALTH_LINES="${SMART_HEALTH_LINES}  ❌ ${dev} — ${verdict}\n"
        fi

        # --- Was a self-test run in the last ~24h? ---
        # Compare the newest self-test's LifeTime(hours) to the drive's current
        # power-on hours; "today" = within 24 power-on hours.
        if [[ -n "$newest_test" ]]; then
            # Columns: # Num  Test_Description  Status...  Remaining  LifeTime(hours)  LBA
            # Test type is the Test_Description (e.g. "Short offline"/"Extended offline").
            test_type=$(echo "$newest_test" | grep -oiE 'short|extended|long|conveyance' | head -1)
            test_status=$(echo "$newest_test" | grep -oi "Completed without error" | head -1)
            # LifeTime(hours) is the numeric column right AFTER the "NN%" Remaining
            # field. Do NOT use the last number on the line: a FAILED row carries an
            # LBA_of_first_error as its last column, which would be grabbed instead.
            test_hours=$(echo "$newest_test" | sed -E 's/.*[0-9]+%[[:space:]]+([0-9]+).*/\1/')
            # Current power-on hours from the SMART attributes / device stats.
            poh=$(smartctl -A /dev/"$dev" 2>/dev/null \
                | grep -i "Power_On_Hours\|Power On Hours" \
                | grep -oE '[0-9]+' | tail -1)
            if [[ -n "$test_hours" && -n "$poh" ]] && (( poh - test_hours <= 24 )); then
                if [[ -n "$test_status" ]]; then
                    SMART_TEST_LINES="${SMART_TEST_LINES}  ✅ ${dev} — ${test_type^} completed OK\n"
                else
                    SMART_TEST_LINES="${SMART_TEST_LINES}  ❌ ${dev} — ${test_type^}: $(echo "$newest_test" | sed -E 's/^#[[:space:]]*[0-9]+[[:space:]]+//' | awk -F'  +' '{print $2}' | xargs)\n"
                    HAS_TEST_FAILURE=true
                fi
            fi
        fi
    done
    if [[ -z "$SMART_TEST_LINES" ]]; then
        SMART_TEST_LINES="  No tests run today\n"
    fi

    # --- Pool capacity and scrub info ---
    POOL_LINES=""
    SCRUB_LINES=""
    HAS_ISSUES=false
    HAS_TEST_FAILURE=${HAS_TEST_FAILURE:-false}

    while IFS= read -r pool_line; do
        pool_name=$(echo "$pool_line" | awk '{print $1}')
        alloc=$(echo "$pool_line" | awk '{print $2}')
        size=$(echo "$pool_line" | awk '{print $3}')
        health=$(echo "$pool_line" | awk '{print $4}')
        [[ -z "$pool_name" ]] && continue

        if [[ "$health" == "ONLINE" ]]; then
            icon="✅"
        else
            icon="❌"
            HAS_ISSUES=true
        fi
        POOL_LINES="${POOL_LINES}  ${icon} ${pool_name}  ${health}  ${alloc} / ${size} used\n"

        # Extract THIS pool's own block from `zpool status`, then its scan: line.
        #
        # The real header is "  pool: <name>" and each pool's block runs until
        # the next "  pool:" or EOF. The previous code used
        #   awk "/pool: X/,/pool:/"
        # whose end pattern /pool:/ matches the SAME opening line, collapsing the
        # range to one line that never contains scan: -> scrub always "empty".
        pool_block=$(echo "$ZPOOL_STATUS" | awk -v p="$pool_name" '
            /^[[:space:]]*pool:[[:space:]]/ {
                inblk = ($2 == p)     # $2 is the pool name after "pool:"
            }
            inblk { print }
        ')
        scrub_line=$(echo "$pool_block" | grep -E '^[[:space:]]*scan:' | head -1)

        if [[ -z "$scrub_line" ]]; then
            SCRUB_LINES="${SCRUB_LINES}  — ${pool_name}  no scrub data\n"
        elif echo "$scrub_line" | grep -qi "scrub in progress\|scrub started"; then
            # e.g. "scan: scrub in progress since ..."
            SCRUB_LINES="${SCRUB_LINES}  🔄 ${pool_name}  scrub in progress\n"
        elif echo "$scrub_line" | grep -qi "resilver in progress"; then
            SCRUB_LINES="${SCRUB_LINES}  🔄 ${pool_name}  resilver in progress\n"
        elif echo "$scrub_line" | grep -qi "scrub repaired\|resilvered"; then
            # e.g. "scan: scrub repaired 0B in 00:35:15 with 0 errors on Sun Sep 27 00:35:18 2026"
            # Date is the trailing "on <Day Mon DD HH:MM:SS YYYY>".
            scrub_date=$(echo "$scrub_line" | sed -E 's/.* on ([A-Z][a-z]+ [A-Z][a-z]+ +[0-9]+ [0-9:]+ [0-9]{4}).*/\1/')
            scrub_duration=$(echo "$scrub_line" | grep -oE 'in [0-9:]+' | head -1 | sed 's/^in //')
            # "with N errors": extract N.
            err_count=$(echo "$scrub_line" | grep -oE 'with [0-9]+ error' | grep -oE '[0-9]+' | head -1)
            if [[ "$err_count" == "0" ]]; then
                SCRUB_LINES="${SCRUB_LINES}  ✅ ${pool_name}  ${scrub_date}  (${scrub_duration})  no errors\n"
            else
                SCRUB_LINES="${SCRUB_LINES}  ⚠️ ${pool_name}  ${scrub_date}  (${scrub_duration})  ${err_count} errors\n"
                HAS_ISSUES=true
            fi
        elif echo "$scrub_line" | grep -qi "none requested"; then
            # e.g. "scan: none requested" -> pool has never been scrubbed.
            SCRUB_LINES="${SCRUB_LINES}  — ${pool_name}  never scrubbed\n"
        else
            SCRUB_LINES="${SCRUB_LINES}  — ${pool_name}  ${scrub_line#*scan:}\n"
        fi
    done <<< "$ZPOOL_LIST"

    # Check SMART health lines / self-test results for any failures.
    if echo -e "$SMART_HEALTH_LINES" | grep -q "❌" || [[ "$HAS_TEST_FAILURE" == "true" ]]; then
        HAS_ISSUES=true
    fi

    # Overall status line — reflects DRIVE/POOL health only. The upload status
    # is reported separately (see STEP 4) so an upload hiccup no longer
    # masquerades as a hardware "issue".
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

# Upload with retry/backoff. 429 = Too Many Requests (rate limit / brute-force
# throttle) and is transient, so retry a few times honoring Retry-After. Other
# failures are not retried (a 401 will just fail again immediately).
MAX_UPLOAD_TRIES=4
upload_try=1
UPLOAD_RESULT=""
while (( upload_try <= MAX_UPLOAD_TRIES )); do
    # Capture the response headers so we can read Retry-After on a 429.
    UPLOAD_HDRS=$(curl --silent --show-error --dump-header - --output /dev/null \
        --write-out "HTTP_CODE:%{http_code}" \
        --user "${NEXTCLOUD_USER}:${NEXTCLOUD_APP_PASSWORD}" \
        --upload-file "$REPORT_FILE" \
        "$WEBDAV_URL" 2>/dev/null)
    UPLOAD_RESULT=$(echo "$UPLOAD_HDRS" | grep -oE 'HTTP_CODE:[0-9]+' | grep -oE '[0-9]+')

    if [[ "$UPLOAD_RESULT" == "201" || "$UPLOAD_RESULT" == "204" ]]; then
        break
    elif [[ "$UPLOAD_RESULT" == "429" ]]; then
        # Honor a Retry-After header if present, else exponential backoff.
        retry_after=$(echo "$UPLOAD_HDRS" | grep -i '^Retry-After:' | grep -oE '[0-9]+' | head -1)
        if [[ -z "$retry_after" ]]; then
            retry_after=$(( upload_try * 15 ))
        fi
        if (( upload_try < MAX_UPLOAD_TRIES )); then
            echo "Upload rate-limited (HTTP 429), retry ${upload_try}/${MAX_UPLOAD_TRIES} in ${retry_after}s..."
            sleep "$retry_after"
        fi
        (( upload_try++ ))
    else
        # Non-retryable failure — stop immediately.
        break
    fi
done

case "$UPLOAD_RESULT" in
    201|204)
        echo "Upload successful (HTTP $UPLOAD_RESULT)"
        UPLOAD_STATUS="✅ Uploaded"
        ;;
    401)
        echo "Upload failed (HTTP 401 — auth rejected: app password revoked/expired or wrong user)"
        UPLOAD_STATUS="❌ Upload failed (HTTP 401 — check Nextcloud app password)"
        ;;
    403)
        echo "Upload failed (HTTP 403 — forbidden: check folder permissions / quota)"
        UPLOAD_STATUS="❌ Upload failed (HTTP 403 — permissions/quota)"
        ;;
    404|409)
        echo "Upload failed (HTTP $UPLOAD_RESULT — target folder missing: create $NEXTCLOUD_UPLOAD_PATH in Nextcloud)"
        UPLOAD_STATUS="❌ Upload failed (HTTP $UPLOAD_RESULT — upload folder missing)"
        ;;
    429)
        echo "Upload failed (HTTP 429 — still rate-limited after ${MAX_UPLOAD_TRIES} tries)"
        UPLOAD_STATUS="❌ Upload failed (HTTP 429 — rate-limited)"
        ;;
    *)
        echo "Upload failed (HTTP ${UPLOAD_RESULT:-000})"
        UPLOAD_STATUS="❌ Upload failed (HTTP ${UPLOAD_RESULT:-000})"
        ;;
esac

# NOTE: an upload failure is a delivery problem, NOT a drive/pool health issue.
# It is reported on its own "Nextcloud:" line below and must NOT flip OVERALL to
# "Issues detected", which previously made every upload hiccup look like a
# hardware fault. OVERALL reflects HAS_ISSUES (drive/pool/self-test) only.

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
