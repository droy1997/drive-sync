# shellcheck shell=bash
# Sending run events to NOTIFY_COMMAND (Discord by default).
#
# The command is run once per event with the details in environment variables.
# SYNC_EVENT, in order (each run gets a subset):
#   started               lock taken, about to look for the drives
#   planned               dry run done, counts and sizes known
#   waiting_confirmation  large change, CONFIRM_COMMAND is asking
#   syncing               copying starts
#   progress              every PROGRESS_INTERVAL_SECONDS while copying
#   finished              drives released; status and safe-to-unplug are final
# Other variables: see export_result below, plus SYNC_PROGRESS_BYTES,
# SYNC_PROGRESS_TOTAL_BYTES, SYNC_PROGRESS_PERCENT, SYNC_PROGRESS_ELAPSED_SECONDS
# on progress events. A failing or slow (>60 s) command is logged, never fatal.

safe_to_unplug() {
  if [[ ${ACTIVE_OVERRIDE:-0} == 1 ]]; then echo "n/a"
  elif [[ $ACTIVE_UNMOUNTED == yes ]]; then echo "yes"
  elif [[ $ACTIVE_UNMOUNTED == no ]]; then echo "NO"
  else echo "n/a"
  fi
}

export_result() {
  export SYNC_STATUS="$STATUS"                  # RUNNING, then SUCCESS|WARNING|DRY_RUN|ABORTED|FAILED
  export SYNC_MESSAGE="$MESSAGE"                # one-line summary
  export SYNC_MODE="$MODE"                      # sync | dry-run
  export SYNC_STARTED="$(date -d "@$STARTED_EPOCH" '+%F %T')"
  export SYNC_DURATION_SECONDS="$(( $(date +%s) - STARTED_EPOCH ))"
  export SYNC_FILES_NEW="$COUNT_NEW"
  export SYNC_FILES_CHANGED="$COUNT_CHANGED"    # old versions move to _deleted/
  export SYNC_FILES_DELETED="$COUNT_DELETED"    # move to _deleted/
  export SYNC_COPY_BYTES="$COPY_BYTES"
  export SYNC_MOVED_BYTES="$MOVED_BYTES"
  export SYNC_BACKUP_FILE_COUNT="$BACKUP_FILE_COUNT"
  export SYNC_GUARD_REASON="$GUARD_REASON"      # why confirmation is needed (empty if not)
  export SYNC_DELETED_DIR_NAME="$DELETED_DIR_NAME"
  export SYNC_SAFE_TO_UNPLUG="$(safe_to_unplug)" # yes | NO | n/a
  export SYNC_PLAN_FILE="${PLAN_FILE:-}"         # itemized rsync plan (exists during the run)
  export SYNC_STATE_DIR="$RUN_TMP"               # scratch folder for the notifier, per run
  export SYNC_ACTIVE_LABEL="$ACTIVE_LABEL"
  export SYNC_BACKUP_LABEL="$BACKUP_LABEL"
}

emit_event() {
  [[ -n ${NOTIFY_COMMAND:-} ]] || return 0
  local -a cmd
  local rc
  read -ra cmd <<<"$NOTIFY_COMMAND"
  export_result
  export SYNC_EVENT="$1"
  timeout 60 "${cmd[@]}" 9>&-        # 9>&-: never hand the run lock to the notifier
  rc=$?
  (( rc == 0 )) || log "Notify ($1): failed (exit $rc)"
  return 0
}
