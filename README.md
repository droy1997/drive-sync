# drive-sync

Keep a backup USB drive in sync with the drive you actually use, on a Linux server, hands-free.

Plug in your **active drive** and drive-sync mirrors it onto the **backup drive** that stays connected to the server, reports progress to Discord, and unmounts the active drive so you know it's safe to unplug. Nothing is ever erased from the backup: files you deleted or changed are moved into a dated `_deleted/` folder instead.

Built for exFAT drives (the kind you also plug into Windows/macOS), but works with any filesystem Linux can mount.

## What a run does

1. Waits for both drives (matched by filesystem UUID) and mounts them under `/run/drive-sync/`. The active drive is mounted **read-only**, so the sync can never change it. A drive that is already mounted is used where it is.
2. Checks that each mount really is the expected drive, so nothing is ever written to the server's own disk by mistake.
3. Does a **dry run** to count what would be copied, overwritten and removed, with sizes.
4. **Large-change guard:** asks for confirmation if the files that would be deleted or overwritten are at least 50 *and* more than 20% of the backup, **or** if more than 20 GB would move to `_deleted/`. That catches the wrong drive, a drive that mounted empty, or a big reorganisation. You answer on Discord by reacting ✅ or ❌. If there's no answer within 3 hours, Discord can't be reached, or the drive is unplugged while waiting, nothing is changed. `sudo drive-sync --force` skips the question.
5. Syncs with `rsync -rt --modify-window=1 --delete --backup-dir=…`. New and changed files are copied. Files deleted or overwritten on the backup are **moved** to `_deleted/<YYYY-MM-DD_HHMMSS>/`, keeping their folder structure.
6. Unmounts the active drive, whether the run succeeded or failed, so it is then **safe to unplug**. The backup is unmounted too if this run mounted it.

Nothing is written outside the drives. Temporary files live in `/run/drive-sync/` during a run and are removed afterwards.

## Discord messages

Each run posts one status message that @mentions you. The bot then edits it as the run goes: checked (counts and sizes), waiting for confirmation, syncing NN% with time left. Edits don't ping. Anything that needs you is a **new message that @mentions you**: the confirmation request, and the final result, which says passed, failed or cancelled, and whether it's 🔌 safe to unplug.

Only reactions from your user ID count. Everything goes out from the server, so no open ports are needed. If Discord is down, syncs still run, but a run that needs confirmation is cancelled.

## Requirements

Linux with systemd and udev, `rsync` 3.1+, `python3` (standard library only), coreutils and util-linux. Tested on Ubuntu with rsync 3.5 and systemd 259.

## Setup

1. **Find your drives' UUIDs** with both plugged in: `lsblk -f`.
2. **Create a Discord bot** (Developer Portal → New Application → Bot → Reset Token). Invite it to your server with these permissions: View Channel, Send Messages, Read Message History, Add Reactions. Use a private channel. To copy the channel ID and your user ID, turn on Developer Mode (Settings → Advanced), then right-click → Copy ID.
3. **Write your settings:** `cp config/drive-sync.env.example drive-sync.env`, then fill in the UUIDs, labels, channel ID and user ID. Git ignores this file. You can leave `DISCORD_BOT_TOKEN` empty here and add it to the installed copy only.
4. **Install:** `sudo ./install.sh`. This copies your settings to `/etc/drive-sync/drive-sync.env` (mode 600, root only) and installs the program, the systemd service and the udev rule. It never starts a sync.
5. **Add the token** to `/etc/drive-sync/drive-sync.env`, for example: `sudo nano /etc/drive-sync/drive-sync.env`.
6. **Check Discord:** `sudo /usr/local/lib/drive-sync/integrations/discord.py test`. This posts a message and waits for your ✅.
7. **Preview:** `sudo drive-sync --dry-run`. Then unplug and re-plug the active drive to run a real sync.

All settings, with defaults, are documented in [`config/drive-sync.env.example`](config/drive-sync.env.example). After changing a UUID, run `sudo ./install.sh` again.

## Commands

```
sudo drive-sync --dry-run    # preview, changes nothing
sudo drive-sync              # sync now without re-plugging
sudo drive-sync --force      # sync without asking, even for a large change
journalctl -u drive-sync     # full log of every run (-f to follow a running sync)
sudo ./uninstall.sh          # remove (keeps /etc/drive-sync)
tests/run-tests.sh           # self-test on temp folders + fake Discord, no root needed
```

## Layout

```
drive-sync               main script: the order of the steps
lib/config.sh            settings: defaults + env file parser (never executes the file)
lib/run.sh               logging, lock, end of run
lib/mounts.sh            finding, mounting, checking and unmounting the drives
lib/plan.sh              dry run, guard + confirmation, rsync + progress
lib/notify.sh            run events -> NOTIFY_COMMAND (list of SYNC_* variables)
integrations/discord.py  Discord status messages and confirmation
config/                  drive-sync.env.example, excludes.txt
udev/, systemd/          start a sync when the active drive is plugged in
tests/                   test suite and a fake Discord API
```

To use something other than Discord, set `NOTIFY_COMMAND` and `CONFIRM_COMMAND` to your own programs. The interface is described in `lib/notify.sh` and in the example settings.

## Things to know

- The desktop no longer auto-mounts either drive (udev sets `UDISKS_AUTO=0`). You can still mount them by hand from the file manager.
- Renaming or moving a folder on the active drive looks like delete + add. The old paths go to `_deleted/`, and a big reorganisation will ask for confirmation.
- Nothing cleans up `_deleted/`. Delete old dated folders by hand.
- A file created and deleted between two syncs never reaches the backup.
- If the active drive is plugged in while the server boots, a sync runs at boot.
- A folder named `_deleted` at the root of the active drive is not synced.
- Drives are matched by filesystem UUID, so reformatting a drive changes its UUID. Update the settings and re-run `install.sh` afterwards.

## License

MIT, see [LICENSE](LICENSE).
