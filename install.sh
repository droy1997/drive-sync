#!/usr/bin/env bash
# Install (or update) drive-sync. Run as: sudo ./install.sh
# Safe to re-run. Installing never starts a sync; plugging in the active drive does.
set -euo pipefail

SRC="$(cd "$(dirname "$(readlink -f "$0")")" && pwd)"
LIB=/usr/local/lib/drive-sync
ETC=/etc/drive-sync
CONF="$ETC/drive-sync.env"
RULE=/etc/udev/rules.d/90-drive-sync.rules
UNIT=/etc/systemd/system/drive-sync.service

(( EUID == 0 )) || { echo "Run as root: sudo $0" >&2; exit 1; }
for cmd in rsync flock findmnt mountpoint stdbuf numfmt python3 udevadm systemctl; do
  command -v "$cmd" >/dev/null || { echo "Missing required command: $cmd" >&2; exit 1; }
done

echo "Installing program to $LIB"
rm -rf "$LIB"
install -d "$LIB/lib" "$LIB/integrations"
install -m 0755 "$SRC/drive-sync" "$LIB/drive-sync"
install -m 0644 "$SRC"/lib/*.sh "$LIB/lib/"
install -m 0755 "$SRC/integrations/discord.py" "$LIB/integrations/discord.py"
install -m 0644 "$SRC/README.md" "$LIB/README.md"
ln -sfn "$LIB/drive-sync" /usr/local/sbin/drive-sync

echo "Installing systemd unit $UNIT"
install -m 0644 "$SRC/systemd/drive-sync.service" "$UNIT"

# Settings: a local ./drive-sync.env (yours, not in git) or the example.
install -d -m 0755 "$ETC"
[[ -e $ETC/excludes.txt ]] || install -m 0644 "$SRC/config/excludes.txt" "$ETC/excludes.txt"
if [[ ! -e $CONF ]]; then
  if [[ -e $SRC/drive-sync.env ]]; then
    install -m 0600 "$SRC/drive-sync.env" "$CONF"
    echo "Installed your settings from ./drive-sync.env to $CONF"
  else
    install -m 0600 "$SRC/config/drive-sync.env.example" "$CONF"
    echo "Installed example settings to $CONF"
  fi
else
  chmod 600 "$CONF"
  echo "Kept existing settings $CONF"
fi

# Read the UUIDs with the same parser the program uses.
errors=$(mktemp)
trap 'rm -f "$errors"' EXIT
if ! settings=$(bash -c 'source "$1/lib/config.sh"; load_config "$2" &&
                printf "%s\n%s\n%s\n" "$ACTIVE_UUID" "$BACKUP_UUID" "$ACTIVE_LABEL"' _ "$SRC" "$CONF" 2>"$errors"); then
  rm -f "$RULE"
  systemctl daemon-reload; udevadm control --reload
  echo
  echo "Not active yet: $(cat "$errors")"
  echo "Edit $CONF (sudo nano $CONF), then run this installer again."
  exit 1
fi
cat "$errors" >&2                  # warnings, e.g. unknown settings
{ read -r ACTIVE_UUID; read -r BACKUP_UUID; read -r ACTIVE_LABEL; } <<<"$settings"

echo "Installing udev rule $RULE (active $ACTIVE_UUID, backup $BACKUP_UUID)"
sed -e "s/@ACTIVE_UUID@/$ACTIVE_UUID/g" -e "s/@BACKUP_UUID@/$BACKUP_UUID/g" \
  "$SRC/udev/90-drive-sync.rules.in" >"$RULE"
chmod 0644 "$RULE"

systemctl daemon-reload
udevadm control --reload

echo
echo "Installed. Nothing has been synced."
if ! grep -qE '^(export )?DISCORD_BOT_TOKEN=.+' "$CONF"; then
  echo "  Discord: add your bot token to $CONF (DISCORD_BOT_TOKEN=...), see README > Setup."
fi
cat <<EOF
  Check Discord: sudo $LIB/integrations/discord.py test
  Preview:       sudo drive-sync --dry-run
  Sync by hand:  sudo drive-sync
  Automatic:     unplug and re-plug the $ACTIVE_LABEL
  Log:           journalctl -u drive-sync   (follow live: journalctl -fu drive-sync)
EOF
