#!/usr/bin/env bash
set -euo pipefail

install -m 0750 disk-monitor.sh /usr/local/bin/disk-monitor.sh
install -m 0600 config/disk-monitor.conf.example /etc/disk-monitor.conf
install -m 0644 systemd/disk-monitor.service /etc/systemd/system/disk-monitor.service
install -m 0644 systemd/disk-monitor.timer /etc/systemd/system/disk-monitor.timer
install -m 0644 logrotate/disk-monitor /etc/logrotate.d/disk-monitor

systemctl daemon-reload

echo "Installed successfully."
echo "Edit /etc/disk-monitor.conf, then run:"
echo "  systemctl enable --now disk-monitor.timer"
