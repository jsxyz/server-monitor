# Server Health Monitor

A lightweight Bash-based disk and inode monitoring tool for Linux servers. It sends Telegram alerts when usage crosses warning or critical thresholds and performs deeper analysis during critical disk events.

## Features

- Disk usage monitoring for local filesystems
- Inode usage monitoring
- Warning, critical, and recovery notifications
- Telegram Bot notifications with HTML formatting
- Reminder interval to prevent alert spam
- Top directory and largest file analysis on critical alerts
- Detection of deleted files still held open by processes
- Docker disk usage summary
- systemd journal disk usage summary
- State tracking per mount point
- Concurrent execution protection with `flock`
- systemd service and timer
- Log rotation
- GitHub Actions and GitLab CI validation

## Requirements

Required:

- Bash 4+
- curl
- GNU coreutils
- findutils
- util-linux (`flock`)

Optional:

- `lsof` for deleted-open-file detection
- Docker CLI for Docker usage reporting
- systemd/journalctl for journal usage reporting
- `numfmt` for human-readable file sizes
- ShellCheck for local linting

## Repository Layout

```text
server-health-monitor/
├── config/
│   └── disk-monitor.conf.example
├── logrotate/
│   └── disk-monitor
├── systemd/
│   ├── disk-monitor.service
│   └── disk-monitor.timer
├── .github/workflows/
│   └── shellcheck.yml
├── .gitlab-ci.yml
├── .gitignore
├── disk-monitor.sh
├── install.sh
├── VERSION
└── README.md
```

## Installation

Clone the repository:

```bash
git clone <YOUR_REPOSITORY_URL>
cd server-health-monitor
```

Run the installer as root:

```bash
sudo ./install.sh
```

The installer copies:

- Script to `/usr/local/bin/disk-monitor.sh`
- Configuration to `/etc/disk-monitor.conf`
- systemd units to `/etc/systemd/system/`
- Logrotate configuration to `/etc/logrotate.d/disk-monitor`

## Configuration

Edit the configuration file:

```bash
sudo nano /etc/disk-monitor.conf
```

Required values:

```bash
TELEGRAM_BOT_TOKEN="123456789:YOUR_REAL_BOT_TOKEN"
TELEGRAM_CHAT_ID="123456789"
```

For a Telegram group, the Chat ID may be negative:

```bash
TELEGRAM_CHAT_ID="-1001234567890"
```

Default thresholds:

```bash
WARNING_THRESHOLD=85
CRITICAL_THRESHOLD=95
INODE_WARNING_THRESHOLD=85
INODE_CRITICAL_THRESHOLD=95
```

Protect the configuration file:

```bash
sudo chmod 600 /etc/disk-monitor.conf
```

## Test Telegram Bot Access

```bash
curl -sS -X POST \
  "https://api.telegram.org/botYOUR_BOT_TOKEN/sendMessage" \
  --data-urlencode "chat_id=YOUR_CHAT_ID" \
  --data-urlencode "text=Disk monitor test"
```

A successful response contains:

```json
{"ok":true}
```

## Validate the Script

```bash
bash -n disk-monitor.sh
shellcheck disk-monitor.sh install.sh
```

## Manual Test

Run the installed script directly:

```bash
sudo /usr/local/bin/disk-monitor.sh
```

To force a test alert, temporarily lower the thresholds in `/etc/disk-monitor.conf`:

```bash
WARNING_THRESHOLD=50
CRITICAL_THRESHOLD=60
```

Clear old state files before retesting:

```bash
sudo rm -f /var/lib/disk-monitor/*.state
sudo /usr/local/bin/disk-monitor.sh
```

Restore production thresholds after the test.

## Enable the systemd Timer

```bash
sudo systemctl daemon-reload
sudo systemctl enable --now disk-monitor.timer
```

Check timer status:

```bash
systemctl status disk-monitor.timer
systemctl list-timers | grep disk-monitor
```

Run the service manually:

```bash
sudo systemctl start disk-monitor.service
```

View systemd logs:

```bash
journalctl -u disk-monitor.service -n 100 --no-pager
```

View application logs:

```bash
sudo tail -f /var/log/disk-monitor.log
```

## How the Timer and Service Work

```text
disk-monitor.timer
        |
        | every 5 minutes
        v
disk-monitor.service
        |
        v
/usr/local/bin/disk-monitor.sh
```

The timer schedules execution. The service runs the script once with `Type=oneshot` and exits.

## Alert Behavior

The monitor sends a Telegram message when:

- Status changes from `OK` to `WARNING`
- Status changes from `WARNING` to `CRITICAL`
- Status returns to `OK`
- A warning or critical state remains active beyond `REMINDER_INTERVAL`

Critical disk alerts include:

- Top directories
- Largest files
- Deleted open files
- Docker disk usage
- systemd journal disk usage

## Security Notes

- Never commit `/etc/disk-monitor.conf` with real credentials.
- Keep the configuration permissions at `0600`.
- Rotate a Telegram token immediately if it is exposed.
- Run the monitor as root only when filesystem inspection requires it.

## Versioning

The current version is stored in the `VERSION` file.

Suggested release workflow:

```bash
git add .
git commit -m "feat: initial disk monitor release"
git tag -a v1.0.0 -m "Initial release"
git push origin main --tags
```

## Uninstall

```bash
sudo systemctl disable --now disk-monitor.timer
sudo rm -f /usr/local/bin/disk-monitor.sh
sudo rm -f /etc/disk-monitor.conf
sudo rm -f /etc/systemd/system/disk-monitor.service
sudo rm -f /etc/systemd/system/disk-monitor.timer
sudo rm -f /etc/logrotate.d/disk-monitor
sudo systemctl daemon-reload
```

## License

No license is included by default. Add one before publishing publicly if required by your organization.
