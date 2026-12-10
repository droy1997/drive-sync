#!/usr/bin/env bash
# Tests drive-sync against two plain temporary folders standing in for the drives,
# and the Discord integration against a local fake Discord API.
# Needs no root, never touches the real drives, never contacts Discord.
# Usage: tests/run-tests.sh [base-dir-for-temp-files]
set -uo pipefail

REPO="$(cd "$(dirname "$(readlink -f "$0")")/.." && pwd)"
BASE="${1:-${TMPDIR:-/tmp}}"
WORK="$(mktemp -d "$BASE/drive-sync-test.XXXXXX")"
A="$WORK/active" B="$WORK/backup" RUNDIR="$WORK/run" CONF="$WORK/test.conf"
mkdir -p "$A" "$B" "$RUNDIR"

cat >"$CONF" <<EOF
ACTIVE_UUID="TEST-ACTIVE"
ACTIVE_LABEL="Test active"
BACKUP_UUID="TEST-BACKUP"
BACKUP_LABEL="Test backup"
RUN_DIR="$RUNDIR"
LOCK_FILE="$WORK/lock"
DEVICE_WAIT_SECONDS=1
DELETED_DIR_NAME="_deleted"
EXCLUDES_FILE="$REPO/config/excludes.txt"
RSYNC_EXTRA_ARGS=""
GUARD_MAX_PERCENT=20
GUARD_MIN_FILES=5
GUARD_MAX_GB=20
CONFIRM_COMMAND=""
CONFIRM_TIMEOUT_MINUTES=180
NOTIFY_COMMAND="$WORK/record"
PROGRESS_INTERVAL_SECONDS=60
ACTIVE_PATH_OVERRIDE="$A"
BACKUP_PATH_OVERRIDE="$B"
EOF
setconf() { sed -i "s|^$1=.*|$1=\"$2\"|" "$CONF"; }

# A notify command that records every event, to test the interface.
cat >"$WORK/record" <<EOF
#!/usr/bin/env bash
echo "\$SYNC_EVENT|\$SYNC_STATUS|\$SYNC_FILES_NEW|\$SYNC_FILES_CHANGED|\$SYNC_FILES_DELETED|\$SYNC_MOVED_BYTES|\${SYNC_PROGRESS_BYTES:-}" >>"$WORK/events.txt"
EOF
# A fake confirm command: answers with the exit code in $WORK/confirm-answer,
# or sleeps when it says "sleep".
cat >"$WORK/fake-confirm" <<EOF
#!/usr/bin/env bash
env | grep '^SYNC_' >"$WORK/confirm-env"
a=\$(cat "$WORK/confirm-answer")
if [[ \$a == sleep ]]; then sleep 30; exit 2; fi
exit "\$a"
EOF
chmod +x "$WORK/record" "$WORK/fake-confirm"

PASS=0 FAILS=0
ok()   { PASS=$((PASS + 1)); echo "  ok   $*"; }
bad()  { FAILS=$((FAILS + 1)); echo "  FAIL $*"; }
check() { local desc=$1; shift; if "$@"; then ok "$desc"; else bad "$desc"; fi; }
run()  { : >"$WORK/events.txt"; DRIVE_SYNC_CONFIG="$CONF" "$REPO/drive-sync" "$@" >"$WORK/last-output" 2>&1; RC=$?; sleep 1.1; }
last_status() { sed -n 's/.*  Result: \([A-Z_]*\) - .*/\1/p' "$WORK/last-output"; }
last_msg() { sed -n 's/.*  Result: [A-Z_]* - //p' "$WORK/last-output"; }
output_has() { grep -q -- "$1" "$WORK/last-output"; }
moved_dir() { ls -d "$B"/_deleted/*/ 2>/dev/null | tail -n1; }
same_tree() { diff -r --exclude=_deleted --exclude='System Volume Information' --exclude=node_modules --exclude=__pycache__ --exclude=old "$A" "$B" >/dev/null; }
tree_sum() { find "$B" -printf '%P %s %T@\n' | sort | md5sum; }
events() { cut -d'|' -f1 "$WORK/events.txt" | grep -v '^progress$' | tr '\n' ' '; }
# Creates 10 files and syncs them, then deletes them: the next run needs confirmation.
mass_delete_setup() { mkdir -p "$A/batch"; for i in $(seq 10); do echo "$i" >"$A/batch/f$i"; done; run; rm -r "$A/batch"; }

echo "Test folder: $WORK"

echo "1. First sync copies everything"
mkdir -p "$A/docs/sub" "$A/photos" "$A/System Volume Information"
for i in 1 2 3 4 5 6 7 8 9 10; do echo "photo $i" >"$A/photos/p$i.jpg"; done
echo "report v1" >"$A/docs/report.txt"
echo "notes" >"$A/docs/sub/notes.md"
echo "name with spaces" >"$A/docs/my file (1).txt"
echo "windows junk" >"$A/System Volume Information/x"
mkdir -p "$A/code/app/node_modules/lib" "$A/code/app/src/__pycache__" "$B/old/node_modules"
echo "dep" >"$A/code/app/node_modules/lib/index.js"
echo "cache" >"$A/code/app/src/__pycache__/m.pyc"
echo "src" >"$A/code/app/src/main.py"
echo "old dep" >"$B/old/node_modules/x.js"     # already on the backup, not on the active drive
run
check "exit code 0" test "$RC" -eq 0
check "status SUCCESS" test "$(last_status)" = SUCCESS
check "backup equals active" same_tree
check "excluded OS folder not copied" test ! -e "$B/System Volume Information"
check "node_modules and __pycache__ not copied" test ! -e "$B/code/app/node_modules" -a ! -e "$B/code/app/src/__pycache__"
check "project source still copied" test -f "$B/code/app/src/main.py"
check "excluded folder already on the backup is kept" test -f "$B/old/node_modules/x.js"
check "no _deleted folder when nothing removed" test ! -d "$B/_deleted"
check "14 new files counted" grep -q '^finished|SUCCESS|14|0|0|' "$WORK/events.txt"
check "events: started planned syncing finished" test "$(events)" = "started planned syncing finished "
check "no files left behind in the run folder" test -z "$(ls -A "$RUNDIR")"

echo "2. Unchanged run copies nothing"
run
check "status SUCCESS, message 'No changes'" test "$(last_status)|$(last_msg)" = "SUCCESS|No changes"

echo "3. Edit + delete + add: old versions moved to _deleted with folder structure"
echo "report v2 (longer)" >"$A/docs/report.txt"
rm "$A/docs/sub/notes.md"
echo "new" >"$A/docs/new.txt"
run
D=$(moved_dir)
check "status SUCCESS" test "$(last_status)" = SUCCESS
check "backup equals active" same_tree
check "old report kept in _deleted" grep -q 'report v1' "$D/docs/report.txt"
check "deleted notes kept in _deleted" test -f "$D/docs/sub/notes.md"
check "counts 1 new / 1 changed / 1 deleted, 16 B moved" grep -q '^finished|SUCCESS|1|1|1|16|' "$WORK/events.txt"

echo "4. Next sync leaves earlier _deleted folders alone"
echo "another" >"$A/another.txt"
run
check "earlier _deleted folder still there" test -f "$D/docs/report.txt"

echo "5. Dry run changes nothing"
rm "$A/photos/p1.jpg"
before=$(tree_sum)
run --dry-run
check "status DRY_RUN" test "$(last_status)" = DRY_RUN
check "backup untouched" test "$before" = "$(tree_sum)"
check "output lists the file that would be removed" output_has '    - photos/p1.jpg'

echo "6. Guard without a confirm command: stops, nothing changed"
rm "$A"/photos/*.jpg
before=$(tree_sum)
run --dry-run
check "dry run says it would need confirmation" output_has 'would need confirmation'
run
check "exit code 2" test "$RC" -eq 2
check "status ABORTED" test "$(last_status)" = ABORTED
check "message says it could not ask" grep -q 'could not be requested' <(last_msg)
check "backup untouched" test "$before" = "$(tree_sum)"
check "full list logged before asking" output_has '    - photos/p10.jpg'

echo "7. --force lets it through"
run --force
check "status SUCCESS" test "$(last_status)" = SUCCESS
check "backup equals active" same_tree
check "message mentions --force" grep -q 'allowed by --force' <(last_msg)

setconf CONFIRM_COMMAND "$WORK/fake-confirm"

echo "8. Confirmation: approved"
mass_delete_setup
echo 0 >"$WORK/confirm-answer"
run
check "status SUCCESS" test "$(last_status)" = SUCCESS
check "message says confirmed" grep -q 'Large change confirmed' <(last_msg)
check "deleted files kept in _deleted" test -f "$(moved_dir)batch/f1"
check "confirm command got the details" grep -q '^SYNC_FILES_DELETED=10$' "$WORK/confirm-env"
check "events include waiting_confirmation" grep -q 'waiting_confirmation' <(events)

echo "9. Confirmation: rejected"
mass_delete_setup
echo 1 >"$WORK/confirm-answer"
before=$(tree_sum)
run
check "status ABORTED, cancelled by you" grep -q 'Cancelled by you' <(last_msg)
check "backup untouched" test "$before" = "$(tree_sum)"

echo "10. Confirmation: no answer"
echo 2 >"$WORK/confirm-answer"
run
check "status ABORTED, no confirmation" grep -q '^No confirmation within 180 minutes' <(last_msg)
check "backup untouched" test "$before" = "$(tree_sum)"

echo "11. Active drive unplugged while waiting"
echo sleep >"$WORK/confirm-answer"
( sleep 3; mv "$A" "$A.away" ) &
run
mv "$A.away" "$A"
check "status ABORTED, unplugged" grep -q 'unplugged while waiting' <(last_msg)
check "backup untouched" test "$before" = "$(tree_sum)"
check "confirm command was stopped" test -z "$(pgrep -f "$WORK/fake-confirm")"

echo "12. Size limit alone triggers confirmation"
run --force                       # accept the pending deletions first
setconf GUARD_MAX_GB 0
echo "bigger report" >"$A/docs/report.txt"
echo 1 >"$WORK/confirm-answer"
run
check "status ABORTED by size rule" grep -q "would move into _deleted/, limit 0 GB" <(last_msg)
setconf GUARD_MAX_GB 20
run

echo "13. Progress is reported while copying"
setconf RSYNC_EXTRA_ARGS "--bwlimit=400"
setconf PROGRESS_INTERVAL_SECONDS 1
head -c 2500000 /dev/urandom >"$A/big.bin"
run
check "status SUCCESS" test "$(last_status)" = SUCCESS
check "progress events with byte counts" \
  awk -F'|' '$1 == "progress" && $7 > 0 { n++ } END { exit !(n >= 2) }' "$WORK/events.txt"
setconf RSYNC_EXTRA_ARGS ""
setconf PROGRESS_INTERVAL_SECONDS 60

echo "14. Active drive missing -> FAILED"
setconf ACTIVE_PATH_OVERRIDE "$WORK/nope"
run
check "exit code 1, status FAILED" test "$RC|$(last_status)" = "1|FAILED"
check "finished event still sent" grep -q '^finished|FAILED' "$WORK/events.txt"
setconf ACTIVE_PATH_OVERRIDE "$A"

echo "15. A second run while one holds the lock is refused"
exec 8>"$WORK/lock"; flock 8
run
check "status FAILED (in progress)" grep -q 'in progress' <(last_msg)
exec 8>&-

echo "16. Broken notify command does not change the result"
printf '#!/bin/sh\nexit 3\n' >"$WORK/broken"; chmod +x "$WORK/broken"
setconf NOTIFY_COMMAND "$WORK/broken"
run
check "status SUCCESS" test "$(last_status)" = SUCCESS
check "failure logged" output_has 'Notify (finished): failed (exit 3)'

echo "17. Discord (fake API on localhost)"
USER_ID=424242
mkdir -p "$WORK/discord"
python3 "$REPO/tests/mock_discord.py" "$WORK/discord" "$USER_ID" &
MOCK=$!
trap 'kill $MOCK 2>/dev/null' EXIT
for _ in $(seq 50); do [[ -s $WORK/discord/port ]] && break; sleep 0.1; done
export DISCORD_API_BASE="http://127.0.0.1:$(cat "$WORK/discord/port")"
export DRIVE_SYNC_DISCORD_POLL_SECONDS=1
printf 'DISCORD_BOT_TOKEN=testtoken123\nDISCORD_CHANNEL_ID=777   # a comment\nexport DISCORD_USER_ID="%s"\n' "$USER_ID" >>"$CONF"
setconf NOTIFY_COMMAND "python3 $REPO/integrations/discord.py notify"
setconf CONFIRM_COMMAND "python3 $REPO/integrations/discord.py confirm"
REQ="$WORK/discord/requests.jsonl"
reqs() { python3 -c 'import json,sys; [print(json.dumps(json.loads(l), ensure_ascii=False)) for l in open(sys.argv[1])]' "$REQ"; }

echo "new file" >"$A/discord1.txt"
run
check "status SUCCESS" test "$(last_status)" = SUCCESS
check "start message posted with @mention" grep -q "\"POST\".*<@$USER_ID> 🔌 Test active detected" <(reqs)
check "status message edited with the plan" grep -q '"PATCH".*Checked: 1 new' <(reqs)
check "final message posted: Sync passed" grep -q "\"POST\".*<@$USER_ID>.*Sync passed" <(reqs)
check "only the user may be pinged" python3 -c '
import json, sys
for l in open(sys.argv[1]):
    b = json.loads(l)["body"] or {}
    am = b.get("allowed_mentions")
    if am and am not in ({"parse": []}, {"users": [sys.argv[2]]}): sys.exit(1)' "$REQ" "$USER_ID"
check "bot token sent as Authorization header" grep -q '"auth": "Bot testtoken123"' "$REQ"
printf '#!/bin/sh\nenv > "%s/notify-env"\nexec python3 %s/integrations/discord.py notify\n' "$WORK" "$REPO" >"$WORK/env-spy"
chmod +x "$WORK/env-spy"
setconf NOTIFY_COMMAND "$WORK/env-spy"
run
check "token is not passed to child processes" test -z "$(grep testtoken123 "$WORK/notify-env")"
check "children get the config path" grep -q "^DRIVE_SYNC_CONFIG=$CONF$" "$WORK/notify-env"
rm -f "$WORK/notify-env"
setconf NOTIFY_COMMAND "python3 $REPO/integrations/discord.py notify"

: >"$REQ"
mass_delete_setup
echo yes >"$WORK/discord/answer"
run
check "approved via reaction -> SUCCESS" test "$(last_status)" = SUCCESS
check "confirmation message lists examples" grep -q 'Large change, confirm.*- batch/f' <(reqs)
check "bot added ✅ and ❌ reactions" test "$(grep -c '"PUT".*reactions/[✅❌]/@me' <(reqs))" -eq 2
check "confirmation message marked approved" grep -q 'Approved, syncing' <(reqs)

: >"$REQ"
mass_delete_setup
echo no >"$WORK/discord/answer"
before=$(tree_sum)
run
check "rejected via reaction -> ABORTED" grep -q 'Cancelled by you' <(last_msg)
check "backup untouched" test "$before" = "$(tree_sum)"
check "final message says cancelled" grep -q 'Sync cancelled, nothing changed' <(reqs)

echo "18. Discord unreachable"
export DISCORD_API_BASE="http://127.0.0.1:9"     # nothing listens there
run
check "large change cancelled when it cannot ask" grep -q 'could not be requested' <(last_msg)
run --force                       # accept the pending deletions
echo "small change" >"$A/discord-down.txt"
run
check "normal sync still succeeds" test "$(last_status)" = SUCCESS

echo "19. Final Discord message wording"
export DISCORD_API_BASE="http://127.0.0.1:$(cat "$WORK/discord/port")"
: >"$REQ"
SYNC_EVENT=finished SYNC_STATUS=FAILED SYNC_MESSAGE="rsync failed (exit 23)" SYNC_SAFE_TO_UNPLUG=yes \
  SYNC_ACTIVE_LABEL="Work SSD" SYNC_BACKUP_LABEL=Backup SYNC_DURATION_SECONDS=75 DRIVE_SYNC_CONFIG="$CONF" \
  python3 "$REPO/integrations/discord.py" notify
check "failed + safe to unplug" grep -q 'Sync FAILED.*rsync failed.*Took 1m 15s.*Safe to unplug.*Work SSD' <(reqs)
: >"$REQ"
SYNC_EVENT=finished SYNC_STATUS=SUCCESS SYNC_MESSAGE="Synced" SYNC_SAFE_TO_UNPLUG=NO SYNC_ACTIVE_LABEL="Work SSD" \
  DRIVE_SYNC_CONFIG="$CONF" python3 "$REPO/integrations/discord.py" notify
check "not unmounted -> do NOT unplug" grep -q 'Do NOT unplug yet' <(reqs)
: >"$REQ"
SYNC_EVENT=progress SYNC_PROGRESS_BYTES=0 SYNC_PROGRESS_TOTAL_BYTES=0 SYNC_PROGRESS_PERCENT=0 \
  SYNC_PROGRESS_ELAPSED_SECONDS=200 SYNC_FILES_DELETED=353 SYNC_DELETED_DIR_NAME=_deleted SYNC_STARTED="2026-12-08 10:35:07" \
  DRIVE_SYNC_CONFIG="$CONF" python3 "$REPO/integrations/discord.py" notify
check "nothing to copy: no fake percentage" grep -q 'Applying changes (nothing to copy): moving 353 files into `_deleted/`, updating folder dates · running 3m 20s' <(reqs)
check "nothing to copy: no '99%' shown" test -z "$(grep -E '99%|0 B of 0 B' <(reqs))"

echo "20. Nothing is written outside the drives"
check "run folder empty after all runs" test -z "$(ls -A "$RUNDIR")"
check "only the test's own files in the test folder" \
  test -z "$(ls -A "$WORK" | grep -vxE 'active|backup|run|test.conf|record|fake-confirm|broken|events.txt|confirm-env|confirm-answer|last-output|discord|lock|bad.env|env-spy')"

echo "21. Settings file parsing"
cfg() { printf '%s\n' "$@" >"$WORK/bad.env"; DRIVE_SYNC_CONFIG="$WORK/bad.env" "$REPO/drive-sync" --dry-run >"$WORK/last-output" 2>&1; RC=$?; }
cfg 'BACKUP_UUID=X'
check "missing ACTIVE_UUID is refused" test "$RC" -eq 78 -a -n "$(grep 'ACTIVE_UUID is not set' "$WORK/last-output")"
cfg 'ACTIVE_UUID=A' 'BACKUP_UUID=B' 'this is not a setting'
check "malformed line is refused with its line number" grep -q 'line 3 is not KEY=value' "$WORK/last-output"
cfg 'ACTIVE_UUID=A' 'BACKUP_UUID=B' 'GUARD_MAX_GB=lots'
check "non-numeric limit is refused" grep -q 'GUARD_MAX_GB must be a whole number' "$WORK/last-output"
cfg 'ACTIVE_UUID=A' 'BACKUP_UUID=A'
check "same UUID twice is refused" grep -q 'are the same' "$WORK/last-output"
cfg 'ACTIVE_UUID=A' 'BACKUP_UUID=B' 'NOT_A_SETTING=1' 'ACTIVE_PATH_OVERRIDE=/nonexistent' 'BACKUP_PATH_OVERRIDE=/nonexistent' "RUN_DIR=$RUNDIR" "LOCK_FILE=$WORK/lock" 'NOTIFY_COMMAND='
check "unknown setting only warns" grep -q 'unknown setting NOT_A_SETTING (ignored)' "$WORK/last-output"
check "...and the run continues past config" output_has 'drive-sync started'
printf '%s\n' 'echo pwned >/tmp/should-not-exist-$$' 'ACTIVE_UUID=$(touch /tmp/pwned)' >"$WORK/bad.env"
DRIVE_SYNC_CONFIG="$WORK/bad.env" "$REPO/drive-sync" --dry-run >/dev/null 2>&1
check "settings file is parsed, never executed" test ! -e /tmp/pwned
bash -c 'source "$1/lib/config.sh"; printf "%s\n" "ACTIVE_UUID=\"A B\"  # c" "export BACKUP_UUID='"'"'x#y'"'"'" "ACTIVE_LABEL=My drive   # note" "GUARD_MAX_GB=5" >"$2"; load_config "$2"; echo "$ACTIVE_UUID|$BACKUP_UUID|$ACTIVE_LABEL|$GUARD_MAX_GB|$GUARD_MIN_FILES"' _ "$REPO" "$WORK/bad.env" >"$WORK/last-output" 2>&1
check "quotes, export, inline comments, defaults" test "$(cat "$WORK/last-output")" = "A B|x#y|My drive|5|50"

echo "22. Active drive unplugged mid-run: its dead mount is cleaned up"
# Fake findmnt/mountpoint/umount over a mount table file ("target source uuid" per
# line), so the real mount code can be tested without root or drives. A device that
# was unplugged has no UUID any more, like findmnt shows for a dead mount.
M="$WORK/mounts"; mkdir -p "$M/bin" "$M/run/active"
cat >"$M/bin/findmnt" <<EOF
#!/usr/bin/env bash
col=\$3 key=\$4 val=\$5
while read -r t s u; do
  case "\$key" in -S) [[ "UUID=\$u" == "\$val" ]] || continue ;; -M) [[ \$t == "\$val" ]] || continue ;; esac
  case "\$col" in TARGET) echo "\$t" ;; SOURCE) echo "\$s" ;; UUID) echo "\$u" ;; OPTIONS) echo ro ;; esac
done <"$M/table"
EOF
cat >"$M/bin/mountpoint" <<EOF
#!/usr/bin/env bash
grep -q "^\$2 " "$M/table"
EOF
cat >"$M/bin/umount" <<EOF
#!/usr/bin/env bash
p=\${!#}; echo "\$*" >>"$M/umount-calls"
grep -q "^\$p " "$M/table" || exit 32
grep -v "^\$p " "$M/table" >"$M/table.new"; mv "$M/table.new" "$M/table"
EOF
printf '#!/bin/sh\n' >"$M/bin/sync"
chmod +x "$M"/bin/*
# mounts_lib CODE [ARGS]: runs CODE with the mount functions loaded and the fakes first in PATH.
mounts_lib() { PATH="$M/bin:$PATH" bash -c 'source "$1/lib/run.sh"; source "$1/lib/mounts.sh"; code=$2; shift 2; eval "$code"' _ "$REPO" "$@"; }
dead_run() { MODE=sync ACTIVE_UUID=TEST-ACTIVE ACTIVE_LABEL=Act RUN_DIR="$M/run" ACTIVE_PREPARED=1 \
  ACTIVE_OVERRIDE=0 ACTIVE_WE_MOUNTED=1 ACTIVE_PATH="$M/run/active" \
  mounts_lib "sleep() { :; }; release_drives; echo \"unmounted=\$ACTIVE_UNMOUNTED\"" >"$WORK/last-output" 2>&1; }

echo "$M/run/active /dev/gone-sdc1 " >"$M/table"; : >"$M/umount-calls"
dead_run
check "end of run unmounts our dead mount" test ! -s "$M/table"
check "...and only then says safe to unplug" output_has 'unmounted=yes'

echo "$M/run/active /dev/gone-sdc1 " >"$M/table"; : >"$M/umount-calls"
printf '#!/bin/sh\nexit 32\n' >"$M/bin/umount"     # a mount that cannot be removed
dead_run
check "a mount that stays is NOT reported safe to unplug" output_has 'unmounted=no'

cat >"$M/bin/umount" <<EOF
#!/usr/bin/env bash
p=\${!#}; echo "\$*" >>"$M/umount-calls"
grep -v "^\$p " "$M/table" >"$M/table.new"; mv "$M/table.new" "$M/table"
EOF
chmod +x "$M/bin/umount"
echo "$M/run/active /dev/gone-sdc1 " >"$M/table"; : >"$M/umount-calls"
mounts_lib 'clear_leftover_mount "$1" Act' "$M/run/active" >"$WORK/last-output" 2>&1
check "next run removes a leftover dead mount" test ! -s "$M/table"
check "...and logs it" output_has 'removed a leftover mount of /dev/gone-sdc1'
echo "$M/run/active /dev/null TEST-OTHER" >"$M/table"; : >"$M/umount-calls"   # /dev/null: a device that exists
mounts_lib 'clear_leftover_mount "$1" Act' "$M/run/active" >"$WORK/last-output" 2>&1
check "a mount whose device still exists is left alone" test ! -s "$M/umount-calls"
rm -rf "$M"

echo
echo "Passed: $PASS  Failed: $FAILS"
(( FAILS == 0 ))
