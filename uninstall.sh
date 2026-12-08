#!/usr/bin/env bash
# Remove drive-sync. Run as: sudo ./uninstall.sh
# Keeps /etc/drive-sync (settings incl. Discord token). Never touches the drives.
set -euo pipefail
(( EUID == 0 )) || { echo "Run as root: sudo $0" >&2; exit 1; }

rm -f /etc/udev/rules.d/90-drive-sync.rules
rm -f /etc/systemd/system/drive-sync.service
rm -f /usr/local/sbin/drive-sync
rm -rf /usr/local/lib/drive-sync
systemctl daemon-reload
udevadm control --reload
echo "Removed. Config in /etc/drive-sync was kept (delete it by hand if no longer needed)."
