# shellcheck shell=bash
# Logging, locking and the end of a run.

# Log to stdout; under systemd this goes to the journal (journalctl -u drive-sync).
log() { printf '%s  %s\n' "$(date '+%F %T')" "$*"; }

acquire_lock() {
  exec 9>"$LOCK_FILE" || fail "cannot open lock file $LOCK_FILE"
  flock -n 9 || fail "another drive-sync run is in progress"
}

# finish_with STATUS MESSAGE: set the outcome and exit (the EXIT trap does the rest).
finish_with() {
  STATUS="$1"
  MESSAGE="$2"
  case "$STATUS" in
    SUCCESS|WARNING|DRY_RUN) exit 0 ;;
    ABORTED) exit 2 ;;
    *) exit 1 ;;
  esac
}

fail()  { log "ERROR: $*"; finish_with FAILED "$*"; }
abort() { log "STOPPED: $*"; finish_with ABORTED "$*"; }

stop_pid() {
  [[ -n ${1:-} ]] || return 0
  kill "$1" 2>/dev/null
  wait "$1" 2>/dev/null
  return 0
}

# EXIT trap: stop helpers, release the drives, then announce the result.
on_exit() {
  local code=$?
  (( FINISHING )) && return
  FINISHING=1
  trap '' INT TERM HUP

  stop_pid "$MONITOR_PID"
  stop_pid "$CONFIRM_PID"
  release_drives

  if [[ $MODE == sync && $ACTIVE_UNMOUNTED == no ]]; then
    MESSAGE="$MESSAGE. WARNING: the $ACTIVE_LABEL could not be unmounted, it is NOT safe to unplug yet"
    [[ $STATUS == SUCCESS ]] && STATUS="WARNING"
  fi

  log "Result: $STATUS - $MESSAGE"
  emit_event finished
  rm -rf "$RUN_TMP"
  exit "$code"
}
