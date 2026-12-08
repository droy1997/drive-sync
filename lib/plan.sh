# shellcheck shell=bash
# Planning (dry run), the large-change guard with confirmation, and the sync itself.

# Every itemized line is "<11-char code> <size> <path>", e.g.
#   >f+++++++++ 1234 photos/a.jpg     new file
#   >f.st...... 99 docs/report.txt    changed file (old version moves to _deleted/)
#   *deleting   0 old/notes.md        deleted (moves to _deleted/)
ITEM_FORMAT='%i %l %n'

build_rsync_args() {
  # -rt: contents + modification times only (exFAT has no Linux permissions/owners/symlinks)
  # --modify-window=1: tolerate exFAT timestamp rounding
  # --delete + --backup-dir: mirror, but move removed/overwritten files instead of erasing them
  RSYNC_ARGS=(
    -rt --modify-window=1
    --delete
    --backup --backup-dir="$BACKUP_PATH/$DELETED_DIR_NAME/$RUN_ID"
    --exclude="/$DELETED_DIR_NAME/"
  )
  if [[ -r $EXCLUDES_FILE ]]; then
    RSYNC_ARGS+=(--exclude-from="$EXCLUDES_FILE")
  else
    log "Note: excludes file $EXCLUDES_FILE not found, nothing extra excluded"
  fi
  if [[ -n ${RSYNC_EXTRA_ARGS:-} ]]; then
    local -a extra
    read -ra extra <<<"$RSYNC_EXTRA_ARGS"
    RSYNC_ARGS+=("${extra[@]}")
  fi
  RSYNC_ARGS+=(--out-format="$ITEM_FORMAT")
}

# count_changes FILE -> "NEW CHANGED DELETED COPY_BYTES" (files only, not folders)
count_changes() {
  awk '
    /^\*deleting/ { name = $0; sub(/^\*deleting +[0-9]+ /, "", name); if (name !~ /\/$/) d++; next }
    /^>f\+\+\+\+\+\+\+\+\+ / { n++; b += $2; next }
    /^>f/ { c++; b += $2; next }
    END { printf "%d %d %d %.0f\n", n, c, d, b }
  ' "$1"
}

# moved_paths FILE [marked] -> paths whose backup version moves to _deleted/
# ("marked" prefixes "- " for deleted and "~ " for overwritten).
moved_paths() {
  awk -v marked="${2:-}" '
    /^\*deleting/ { name = $0; sub(/^\*deleting +[0-9]+ /, "", name)
                    if (name !~ /\/$/) print (marked ? "- " : "") name; next }
    /^>f/ && !/^>f\+\+\+\+\+\+\+\+\+ / { name = $0; sub(/^[^ ]+ +[0-9]+ /, "", name)
                    print (marked ? "~ " : "") name }
  ' "$1"
}

# Total size of those files on the backup (reads sizes only, never contents).
moved_bytes() {
  moved_paths "$1" \
    | (cd "$BACKUP_PATH" && xargs -r -d '\n' stat -c %s -- 2>/dev/null) \
    | awk '{ s += $1 } END { printf "%.0f\n", s }'
}

human_bytes() { numfmt --to=si --suffix=B --format='%.1f' "${1:-0}" 2>/dev/null || echo "${1:-0} B"; }

rsync_error_tail() { tail -n 5 "$1" | tr '\n' ' '; }

# Logs every file that would be removed (-) or overwritten (~) on the backup.
show_moved_list() {
  (( COUNT_CHANGED + COUNT_DELETED > 0 )) || return 0
  log "Files whose backup copy would move to $DELETED_DIR_NAME/ (- removed, ~ overwritten):"
  moved_paths "$PLAN_FILE" marked | sed 's/^/    /'
}

plan_changes() {
  build_rsync_args
  PLAN_FILE="$RUN_TMP/plan.txt"
  local err="$RUN_TMP/plan.err" rc

  log "Planning: comparing the drives (dry run, nothing is changed)"
  rsync --dry-run "${RSYNC_ARGS[@]}" "$ACTIVE_PATH/" "$BACKUP_PATH/" >"$PLAN_FILE" 2>"$err"
  rc=$?
  if (( rc != 0 && rc != 24 )); then
    fail "planning step failed (rsync exit $rc): $(rsync_error_tail "$err")"
  fi

  read -r COUNT_NEW COUNT_CHANGED COUNT_DELETED COPY_BYTES < <(count_changes "$PLAN_FILE")
  MOVED_BYTES=$(moved_bytes "$PLAN_FILE")
  BACKUP_FILE_COUNT=$(find "$BACKUP_PATH" -path "$BACKUP_PATH/$DELETED_DIR_NAME" -prune -o -type f -print 2>/dev/null | wc -l)

  log "Plan: $COUNT_NEW new, $COUNT_CHANGED changed, $COUNT_DELETED deleted;" \
      "$(human_bytes "$COPY_BYTES") to copy, $(human_bytes "$MOVED_BYTES") to move into $DELETED_DIR_NAME/" \
      "(backup holds $BACKUP_FILE_COUNT files)"
  emit_event planned
}

# evaluate_guard enforce|report
evaluate_guard() {
  local how=$1
  local affected=$((COUNT_CHANGED + COUNT_DELETED))
  local base=$(( BACKUP_FILE_COUNT > 0 ? BACKUP_FILE_COUNT : 1 ))
  local pct=$(( affected * 100 / base ))
  local max_bytes=$(( GUARD_MAX_GB * 1000000000 ))
  local -a reasons=()

  if (( affected >= GUARD_MIN_FILES && affected * 100 > GUARD_MAX_PERCENT * base )); then
    reasons+=("$affected of $BACKUP_FILE_COUNT backup files (${pct}%) would be deleted or overwritten, limit ${GUARD_MAX_PERCENT}%")
  fi
  if (( MOVED_BYTES > max_bytes )); then
    reasons+=("$(human_bytes "$MOVED_BYTES") would move into $DELETED_DIR_NAME/, limit ${GUARD_MAX_GB} GB")
  fi
  if (( ${#reasons[@]} == 0 )); then
    log "Guard: OK ($affected files / $(human_bytes "$MOVED_BYTES") affected, ${pct}% of backup)"
    return 0
  fi

  GUARD_REASON="${reasons[0]}${reasons[1]:+; ${reasons[1]}}"

  if (( FORCE )); then
    GUARD_NOTE="Large change allowed by --force ($GUARD_REASON)"
    log "Guard: $GUARD_NOTE"
    return 0
  fi
  if [[ $how == report ]]; then
    GUARD_NOTE="A real sync would need confirmation: $GUARD_REASON"
    log "Guard: $GUARD_NOTE"
    return 0
  fi

  log "Guard: large change ($GUARD_REASON). Asking for confirmation."
  show_moved_list
  request_confirmation
  case $? in
    0) GUARD_NOTE="Large change confirmed ($GUARD_REASON)"
       log "Guard: confirmed, continuing" ;;
    1) abort "Cancelled by you: $GUARD_REASON. Nothing was changed." ;;
    2) abort "No confirmation within $CONFIRM_TIMEOUT_MINUTES minutes, cancelled: $GUARD_REASON. Nothing was changed. To sync anyway: sudo drive-sync --force" ;;
    4) abort "The $ACTIVE_LABEL was unplugged while waiting for confirmation. Nothing was changed." ;;
    *) abort "Large change ($GUARD_REASON) and confirmation could not be requested. Nothing was changed. If it is expected: sudo drive-sync --force" ;;
  esac
}

active_still_connected() {
  if [[ ${ACTIVE_OVERRIDE:-0} == 1 ]]; then [[ -d $ACTIVE_PATH ]]; else [[ -e /dev/disk/by-uuid/$ACTIVE_UUID ]]; fi
}

# Runs CONFIRM_COMMAND and returns its answer: 0 yes, 1 no, 2 no answer,
# 3 could not ask, 4 active drive unplugged meanwhile.
request_confirmation() {
  if [[ -z ${CONFIRM_COMMAND:-} ]]; then
    log "Confirmation: no CONFIRM_COMMAND configured"
    return 3
  fi
  local -a cmd
  read -ra cmd <<<"$CONFIRM_COMMAND"
  local timeout_s=$(( CONFIRM_TIMEOUT_MINUTES * 60 )) rc

  emit_event waiting_confirmation
  export_result
  export SYNC_EVENT="confirm" SYNC_CONFIRM_TIMEOUT_SECONDS="$timeout_s"

  "${cmd[@]}" 9>&- &               # 9>&-: never hand the run lock to the command
  CONFIRM_PID=$!
  local deadline=$(( $(date +%s) + timeout_s + 60 ))
  while kill -0 "$CONFIRM_PID" 2>/dev/null; do
    if ! active_still_connected; then
      stop_pid "$CONFIRM_PID"; CONFIRM_PID=""
      return 4
    fi
    if (( $(date +%s) > deadline )); then
      stop_pid "$CONFIRM_PID"; CONFIRM_PID=""
      return 2
    fi
    sleep 2
  done
  wait "$CONFIRM_PID"
  rc=$?
  CONFIRM_PID=""
  log "Confirmation: answer code $rc"
  return "$rc"
}

# Background loop: every PROGRESS_INTERVAL_SECONDS, report bytes copied so far.
# Started with "&" (one subshell, so MONITOR_PID is this loop itself).
# On TERM it finishes the notification it is sending, then exits.
progress_monitor() {
  exec 9>&-                         # never hold the run lock
  trap - EXIT INT HUP
  trap 'kill "$sleeper" 2>/dev/null; exit 0' TERM
  local line bytes started sleeper
  started=$(date +%s)
  while :; do
    sleep "$PROGRESS_INTERVAL_SECONDS" & sleeper=$!
    wait "$sleeper"
    [[ -s $PROGRESS_FILE ]] || continue
    read -r line <"$PROGRESS_FILE" || continue
    bytes=${line%%[ B]*}            # first field, e.g. "1,234,567B"
    bytes=${bytes//,/}
    [[ $bytes =~ ^[0-9]+$ ]] || continue
    export SYNC_PROGRESS_BYTES="$bytes"
    export SYNC_PROGRESS_TOTAL_BYTES="$COPY_BYTES"
    export SYNC_PROGRESS_PERCENT=$(( COPY_BYTES > 0 ? (bytes * 100 / COPY_BYTES > 99 ? 99 : bytes * 100 / COPY_BYTES) : 99 ))
    export SYNC_PROGRESS_ELAPSED_SECONDS=$(( $(date +%s) - started ))
    emit_event progress
  done
}

# Reads rsync output line by line (unbuffered, so progress stays current):
# progress lines replace PROGRESS_FILE atomically, everything else goes to CHANGES_FILE.
split_rsync_output() {
  local line re='^ +[0-9,]+B? +[0-9]+% '
  while IFS= read -r line; do
    if [[ $line =~ $re ]]; then
      printf '%s\n' "$line" >"$PROGRESS_FILE.tmp" && mv -f "$PROGRESS_FILE.tmp" "$PROGRESS_FILE"
    elif [[ -n $line ]]; then
      printf '%s\n' "$line" >&3
    fi
  done 3>>"$CHANGES_FILE"
}

run_sync() {
  CHANGES_FILE="$RUN_TMP/changes.txt"
  PROGRESS_FILE="$RUN_TMP/progress"
  local err="$RUN_TMP/sync.err" rc

  log "Syncing $ACTIVE_LABEL -> $BACKUP_LABEL ($(human_bytes "$COPY_BYTES") to copy)"
  emit_event syncing
  progress_monitor &
  MONITOR_PID=$!

  # stdout mixes itemized changes and \r-separated progress updates: split them.
  rsync "${RSYNC_ARGS[@]}" --info=progress2 --stats "$ACTIVE_PATH/" "$BACKUP_PATH/" 2>"$err" \
    | stdbuf -oL tr '\r' '\n' \
    | split_rsync_output
  rc=${PIPESTATUS[0]}

  stop_pid "$MONITOR_PID"; MONITOR_PID=""

  read -r COUNT_NEW COUNT_CHANGED COUNT_DELETED COPY_BYTES < <(count_changes "$CHANGES_FILE")
  [[ -d $BACKUP_PATH/$DELETED_DIR_NAME/$RUN_ID ]] && MOVED_TO="$DELETED_DIR_NAME/$RUN_ID"
  sed -n '/^Number of files:/,$p' "$CHANGES_FILE" | while IFS= read -r line; do log "  $line"; done

  case $rc in
    0)  ;;
    24) RSYNC_WARNING="some files vanished from the $ACTIVE_LABEL while syncing (rsync exit 24)" ;;
    *)  fail "rsync failed (exit $rc), the backup may be partly updated; re-plugging the drive will retry. $(rsync_error_tail "$err")" ;;
  esac
}
