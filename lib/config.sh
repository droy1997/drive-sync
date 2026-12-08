# shellcheck shell=bash
# Settings: built-in defaults, overridden by the env file (KEY=value lines).
# The file is parsed, never executed. DISCORD_* keys are read by discord.py itself
# and are never loaded into this script (so they never reach child processes).

CONFIG_KEYS=(
  ACTIVE_UUID ACTIVE_LABEL BACKUP_UUID BACKUP_LABEL
  RUN_DIR LOCK_FILE DEVICE_WAIT_SECONDS
  DELETED_DIR_NAME EXCLUDES_FILE RSYNC_EXTRA_ARGS
  GUARD_MAX_PERCENT GUARD_MIN_FILES GUARD_MAX_GB
  CONFIRM_COMMAND CONFIRM_TIMEOUT_MINUTES NOTIFY_COMMAND PROGRESS_INTERVAL_SECONDS
  ACTIVE_PATH_OVERRIDE BACKUP_PATH_OVERRIDE
)

config_defaults() {
  ACTIVE_UUID=""
  ACTIVE_LABEL="active drive"
  BACKUP_UUID=""
  BACKUP_LABEL="backup drive"
  RUN_DIR="/run/drive-sync"
  LOCK_FILE="/run/lock/drive-sync.lock"
  DEVICE_WAIT_SECONDS=30
  DELETED_DIR_NAME="_deleted"
  EXCLUDES_FILE="/etc/drive-sync/excludes.txt"
  RSYNC_EXTRA_ARGS=""
  GUARD_MAX_PERCENT=20
  GUARD_MIN_FILES=50
  GUARD_MAX_GB=20
  CONFIRM_COMMAND="/usr/local/lib/drive-sync/integrations/discord.py confirm"
  CONFIRM_TIMEOUT_MINUTES=180
  NOTIFY_COMMAND="/usr/local/lib/drive-sync/integrations/discord.py notify"
  PROGRESS_INTERVAL_SECONDS=60
  ACTIVE_PATH_OVERRIDE=""
  BACKUP_PATH_OVERRIDE=""
}

config_error() { echo "drive-sync: config $CONFIG_FILE: $*" >&2; exit 78; }

# load_config FILE: apply defaults, then the file's KEY=value lines.
# Accepts "export KEY=...", quotes ('...' or "..."), comments and blank lines.
load_config() {
  CONFIG_FILE=$1
  config_defaults
  [[ -r $CONFIG_FILE ]] || config_error "cannot read the file"
  local line key value n=0
  while IFS= read -r line || [[ -n $line ]]; do
    n=$((n + 1))
    line="${line#"${line%%[![:space:]]*}"}"                 # trim leading space
    [[ -z $line || $line == \#* ]] && continue
    line="${line#export }"
    [[ $line =~ ^([A-Z_][A-Z0-9_]*)=(.*)$ ]] || config_error "line $n is not KEY=value"
    key=${BASH_REMATCH[1]}
    value=${BASH_REMATCH[2]}
    if [[ $value =~ ^\"(.*)\"[[:space:]]*(#.*)?$ || $value =~ ^\'(.*)\'[[:space:]]*(#.*)?$ ]]; then
      value=${BASH_REMATCH[1]}
    else
      value="${value%%[[:space:]]#*}"                        # drop an inline comment
      value="${value%"${value##*[![:space:]]}"}"             # trim trailing space
    fi
    [[ $key == DISCORD_* ]] && continue
    if [[ " ${CONFIG_KEYS[*]} " == *" $key "* ]]; then
      printf -v "$key" '%s' "$value"
    else
      echo "drive-sync: config line $n: unknown setting $key (ignored)" >&2
    fi
  done <"$CONFIG_FILE"
  validate_config
}

validate_config() {
  [[ -n $ACTIVE_UUID ]] || config_error "ACTIVE_UUID is not set"
  [[ -n $BACKUP_UUID ]] || config_error "BACKUP_UUID is not set"
  [[ $ACTIVE_UUID != "$BACKUP_UUID" ]] || config_error "ACTIVE_UUID and BACKUP_UUID are the same"
  local key
  for key in DEVICE_WAIT_SECONDS GUARD_MAX_PERCENT GUARD_MIN_FILES GUARD_MAX_GB \
             CONFIRM_TIMEOUT_MINUTES PROGRESS_INTERVAL_SECONDS; do
    [[ ${!key} =~ ^[0-9]+$ ]] || config_error "$key must be a whole number (got '${!key}')"
  done
  (( PROGRESS_INTERVAL_SECONDS > 0 )) || config_error "PROGRESS_INTERVAL_SECONDS must be at least 1"
  [[ -n $DELETED_DIR_NAME && $DELETED_DIR_NAME != */* ]] || config_error "DELETED_DIR_NAME must be a plain folder name"
}
