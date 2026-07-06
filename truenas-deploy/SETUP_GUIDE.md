# Multi-Report Setup Guide
## TrueNAS Scale — 3 HDDs + 1 NVMe SSD
## Test Schedule: Short weekly (1 drive/day) | Long monthly (1 drive/day)

---

## Files in This Folder

| File | Purpose |
|------|---------|
| `multi_report.sh` | Main reporting script (v3.31) |
| `drive_selftest.sh` | SMART test scheduler (v1.09) |
| `multi_report_config.txt` | Pre-configured settings file |
| `multi_report_notify.sh` | Wrapper — runs multi_report.sh, sends Telegram, uploads to Nextcloud |
| `notify_config.txt` | Credentials for Telegram and Nextcloud (keep permissions tight) |

---

## Step 1 — Choose a Location on Your TrueNAS Server

Place all three files in a **persistent location on a dataset**, not in `/tmp` or the boot pool.

A good path is something like:
```
/mnt/YourPoolName/scripts/
```

If you don't have a scripts dataset yet, create one in TrueNAS > Datasets.

---

## Step 2 — Transfer the Files

Use SCP, SFTP, or the TrueNAS web shell to upload all five files to your chosen directory.

From your Windows machine (PowerShell):
```powershell
scp "multi_report.sh" "drive_selftest.sh" "multi_report_config.txt" "multi_report_notify.sh" "notify_config.txt" root@TRUENAS_IP:/mnt/YourPoolName/scripts/
```

---

## Step 3 — Set Permissions via SSH

SSH into your TrueNAS server:
```bash
ssh root@TRUENAS_IP
```

Then make the scripts executable and lock down the credentials file:
```bash
chmod 755 /mnt/YourPoolName/scripts/multi_report.sh
chmod 755 /mnt/YourPoolName/scripts/drive_selftest.sh
chmod 755 /mnt/YourPoolName/scripts/multi_report_notify.sh
chmod 600 /mnt/YourPoolName/scripts/notify_config.txt
```

The `600` on `notify_config.txt` means only root can read it, which matters since it contains your Telegram token and Nextcloud app password.

---

## Step 4 — Edit the Config Files

### multi_report_config.txt — email settings
```bash
nano /mnt/YourPoolName/scripts/multi_report_config.txt
```
Change the two `Email=` lines to your actual address.

### notify_config.txt — Telegram and Nextcloud credentials

```bash
nano /mnt/YourPoolName/scripts/notify_config.txt
```

**Telegram setup:**
1. Message [@BotFather](https://t.me/BotFather) on Telegram, send `/newbot`, follow the prompts
2. Copy the bot token into `TELEGRAM_BOT_TOKEN`
3. Start a chat with your new bot, then visit `https://api.telegram.org/bot<YOUR_TOKEN>/getUpdates` in a browser
4. Find the `"id"` value inside `"chat"` — that's your `TELEGRAM_CHAT_ID`

**Nextcloud setup:**
1. In Nextcloud go to **Settings → Security → App passwords**
2. Create a new app password named "TrueNAS" and copy it into `NEXTCLOUD_APP_PASSWORD`
3. Create the upload folder in Nextcloud first (e.g. `/Reports/TrueNAS/`) — the script won't create it automatically
4. Fill in `NEXTCLOUD_URL`, `NEXTCLOUD_USER`, and `NEXTCLOUD_UPLOAD_PATH`

---

## Step 5 — First Run (Initial Setup)

Run the main script once interactively to let it generate a config file and
download any companion scripts (sendemail.py, smr-check.sh):

```bash
cd /mnt/YourPoolName/scripts/
bash multi_report.sh -config
```

This walks you through a guided configuration. When prompted about SMART
testing, confirm that `drive_selftest.sh` is in the same directory.

After `-config` completes, do a test run of the full notify wrapper:
```bash
bash multi_report_notify.sh
```

You should receive a Telegram message and see the report appear in your Nextcloud folder. Check your email too — multi_report.sh sends that independently as always.

---

## Step 6 — Set Up the Cron Job in TrueNAS

Go to: **System → Advanced → Cron Jobs → Add**

### One Daily Cron Job (handles everything)

| Field | Value |
|-------|-------|
| Description | Multi-Report Daily |
| Command | `/mnt/YourPoolName/scripts/multi_report_notify.sh` |
| Run As User | `root` |
| Minute | `0` |
| Hour | `1` |
| Day of Month | `*` |
| Month | `*` |
| Day of Week | `*` |

Note the command now points to `multi_report_notify.sh`, not `multi_report.sh` directly. The wrapper calls `multi_report.sh` internally.

---

## Step 7 — Verify Everything is Working

After your first cron run, check the log directory:
```bash
ls /mnt/YourPoolName/scripts/DS_Logs/
```

You should see log files like `drive_test_01.txt`. Review one:
```bash
cat /mnt/YourPoolName/scripts/DS_Logs/drive_test_01.txt
```

---

## How the Test Modes Work for Your Setup

### Short Tests (weekly, spread across 7 days)
- `Short_Test_Mode=1` with `Short_Drives_Test_Period="Week"`
- The script tests **1 drive per day**, cycling through all 4 drives over ~7 days
- Each drive gets a short test roughly once a week (~2 min per drive)
- If a drive is missed due to a scrub, `Track_Drive_Testing_Dates` catches it up

### Long Tests (monthly, spread across the month)
- `Long_Test_Mode=1` with `Long_Drives_Test_Period="Month"`
- The script tests **1 drive per day**, cycling through all 4 drives across the month
- Each drive gets a long test once a month (30 min–4 hours per HDD depending on size)
- Tests are staggered so your system is never hammering all drives at once

### Scrub Protection
- If a ZFS scrub is running with more than 60 minutes remaining, the long test
  is automatically downgraded to a short test to avoid competing with the scrub
- Configured via `SCRUB_Minutes_Remaining=60`

### Daily Report Email
- Every morning you get one email with the report from whatever ran that night
- On long-test days it includes SMART test results; on short-test days it's quicker

---

## Testing Notifications

Before your first real run, verify Telegram and Nextcloud are working:

```bash
bash /mnt/YourPoolName/scripts/multi_report_notify.sh -test
```

This skips `multi_report.sh` entirely and sends a dummy message with fake drive/pool data. You should see:
- A Telegram message arrive with dummy stats and "TEST MODE" marked in the overall status
- A file called `truenas_report_TEST_YYYY-MM-DD.txt` appear in your Nextcloud folder

If either fails, the terminal output will show the HTTP error code to help diagnose the issue.

---



To check for and apply updates, SSH in and run:
```bash
bash /mnt/YourPoolName/scripts/multi_report.sh -update_all
```

---

## Troubleshooting

| Problem | Fix |
|---------|-----|
| No email received | Run `bash multi_report.sh -config` and recheck email settings |
| No Telegram message | Check `TELEGRAM_BOT_TOKEN` and `TELEGRAM_CHAT_ID` in notify_config.txt. Make sure you've started a chat with your bot first |
| Nextcloud upload failing (HTTP 404) | Confirm the upload folder exists in Nextcloud and the path in `NEXTCLOUD_UPLOAD_PATH` matches exactly including trailing slash |
| Nextcloud upload failing (HTTP 401) | Wrong username or app password — regenerate the app password in Nextcloud Settings → Security |
| NVMe not tested | Confirm `Test_ONLY_NVMe_Drives="disable"` in config |
| Script not found error | Double-check paths; `SCRIPT_DIR` auto-detects based on where the script lives |
| Permission denied | Re-run `chmod 755` on `.sh` files and `chmod 600` on `notify_config.txt` |
| Cron not firing | In TrueNAS GUI, check System > Advanced > Cron Jobs and confirm "Enabled" |
