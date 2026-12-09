#!/usr/bin/env bash
# Install the shipper on a Linux DB host. Run as root from the linux/ directory.
#   ./install.sh            install/upgrade files, create user and state dir (does NOT start the timer)
#   ./install.sh --enable   additionally enable and start the timer
# Copy-only: no packages are installed. AWS CLI v2 and aws_signing_helper must already be present
# (see docs/roles-anywhere.md).
set -euo pipefail
here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
[ "$(id -u)" -eq 0 ] || { echo "run as root" >&2; exit 1; }

id dblogs >/dev/null 2>&1 || useradd --system --home-dir /var/lib/db-logs-to-s3 --shell /usr/sbin/nologin dblogs
install -d -o dblogs -g dblogs -m 0700 /var/lib/db-logs-to-s3
install -d -o root -g dblogs -m 0750 /etc/db-logs
install -m 0755 "$here/db-logs-to-s3.sh" /usr/local/bin/db-logs-to-s3.sh
[ -f /etc/db-logs-to-s3.conf ] || install -m 0640 -o root -g dblogs "$here/db-logs-to-s3.conf.example" /etc/db-logs-to-s3.conf
install -m 0644 "$here/systemd/db-logs-to-s3.service" /etc/systemd/system/db-logs-to-s3.service
install -m 0644 "$here/systemd/db-logs-to-s3.timer" /etc/systemd/system/db-logs-to-s3.timer
systemctl daemon-reload
if [ "${1:-}" = "--enable" ]; then
  systemctl enable --now db-logs-to-s3.timer
  echo "timer enabled"
else
  echo "installed. Edit /etc/db-logs-to-s3.conf and /etc/db-logs/aws_config, run once with:"
  echo "  sudo -u dblogs env AWS_CONFIG_FILE=/etc/db-logs/aws_config /usr/local/bin/db-logs-to-s3.sh"
  echo "then: ./install.sh --enable"
fi
