# shellcheck shell=bash
# Mounting and unmounting the drives.
#
# prepare_drive sets, per role (ACTIVE / BACKUP):
#   <ROLE>_PATH        where the drive's files are
#   <ROLE>_PREPARED    1 once this run is responsible for releasing the drive
#   <ROLE>_WE_MOUNTED  1 if this run mounted it (vs. it was already mounted)
#   <ROLE>_OVERRIDE    1 if a test directory is used instead of the drive

role_label() { if [[ $1 == active ]]; then echo "$ACTIVE_LABEL"; else echo "$BACKUP_LABEL"; fi; }

set_role() { printf -v "${1^^}_$2" '%s' "$3"; }

# All current mountpoints of the filesystem with this UUID, one per line.
mountpoints_of() { findmnt -nl -o TARGET -S "UUID=$1" 2>/dev/null; }

# prepare_drive ROLE UUID ro|rw [TEST_DIR]
prepare_drive() {
  local role=$1 uuid=$2 mode=$3 override=${4:-} label
  label=$(role_label "$role")

  if [[ -n $override ]]; then
    [[ -d $override ]] || fail "$label: test directory $override does not exist"
    set_role "$role" PATH "$override"
    set_role "$role" OVERRIDE 1
    set_role "$role" WE_MOUNTED 0
    set_role "$role" PREPARED 1
    log "$label: using test directory $override (not mounting anything)"
    return
  fi

  local link="/dev/disk/by-uuid/$uuid" waited=0
  while [[ ! -e $link ]]; do
    (( waited >= DEVICE_WAIT_SECONDS )) && fail "$label (UUID $uuid) is not connected"
    sleep 1
    waited=$((waited + 1))
  done
  local dev
  dev=$(readlink -f "$link")
  set_role "$role" OVERRIDE 0
  set_role "$role" WE_MOUNTED 0
  set_role "$role" PREPARED 1

  local existing path
  existing=$(mountpoints_of "$uuid" | head -n1)
  if [[ -n $existing ]]; then
    local opts
    opts=$(findmnt -nl -o OPTIONS -M "$existing")
    if [[ $mode == rw && ,$opts, == *,ro,* ]]; then
      fail "$label is already mounted read-only at $existing; unmount it and try again"
    fi
    path=$existing
    log "$label: already mounted at $existing, using that"
  else
    path="$RUN_DIR/$role"
    mkdir -p "$path" || fail "cannot create mount folder $path"
    clear_leftover_mount "$path" "$label"
    if mountpoint -q "$path"; then
      fail "something else is already mounted at $path (see: findmnt $path)"
    fi
    mount -t exfat -o "$mode,noatime" "$dev" "$path" \
      || fail "could not mount $label ($dev) at $path"
    set_role "$role" WE_MOUNTED 1
    log "$label: mounted $dev at $path ($mode)"
  fi
  set_role "$role" PATH "$path"

  # Safety: the path must really be this drive. Otherwise rsync could end up
  # writing into a plain folder on the server's internal disk.
  local actual
  actual=$(findmnt -nl -o UUID -M "$path" 2>/dev/null)
  [[ $actual == "$uuid" ]] \
    || fail "$label: $path is not the expected drive (found UUID '${actual:-none}', expected $uuid)"
}

# unmount_path PATH LABEL: retries for a while if the drive is busy.
unmount_path() {
  local path=$1 label=$2 try
  sync
  for try in 1 2 3 4 5; do
    if umount "$path" 2>/dev/null; then
      log "$label: unmounted $path"
      return 0
    fi
    sleep 3
  done
  # The device may already be gone (unplugged mid-run): detach the stale mount.
  if umount -l "$path" 2>/dev/null; then
    log "$label: lazily unmounted $path (device busy or gone)"
    return 0
  fi
  log "$label: could not unmount $path: $(umount "$path" 2>&1)"
  return 1
}

# clear_leftover_mount PATH LABEL: if a mount at PATH (one of our own mount folders)
# belongs to a device that no longer exists, an earlier run lost its drive mid-run
# and could not clean up. Detach that dead mount so this run can proceed. A mount
# whose device still exists is left alone.
clear_leftover_mount() {
  local path=$1 label=$2 src
  mountpoint -q "$path" || return 0
  src=$(findmnt -nl -o SOURCE -M "$path" 2>/dev/null)
  [[ -n $src && ! -e $src ]] || return 0
  if umount -l "$path" 2>/dev/null; then
    log "$label: removed a leftover mount of $src at $path (device no longer exists)"
  else
    log "$label: could not remove the leftover mount of $src at $path"
  fi
}

release_drives() {
  # Backup: put it back the way we found it (only unmount it if we mounted it).
  if [[ ${BACKUP_PREPARED:-0} == 1 && ${BACKUP_WE_MOUNTED:-0} == 1 ]]; then
    unmount_path "$BACKUP_PATH" "$BACKUP_LABEL" && rmdir "$BACKUP_PATH" 2>/dev/null
  fi

  # Active: after a real sync, unmount it everywhere (= safe to unplug).
  # After a dry run, only undo our own mount.
  if [[ ${ACTIVE_PREPARED:-0} == 1 && ${ACTIVE_OVERRIDE:-0} != 1 ]]; then
    local mp
    if [[ $MODE == sync ]]; then
      while IFS= read -r mp; do
        [[ -n $mp ]] && unmount_path "$mp" "$ACTIVE_LABEL"
      done < <(mountpoints_of "$ACTIVE_UUID")
    fi
    # Our own mount, even if the lookup by UUID missed it: when the drive is
    # unplugged mid-run, its UUID no longer resolves, but the dead mount remains
    # and would block every later run.
    if [[ ${ACTIVE_WE_MOUNTED:-0} == 1 ]] && mountpoint -q "$ACTIVE_PATH"; then
      unmount_path "$ACTIVE_PATH" "$ACTIVE_LABEL"
    fi
    [[ ${ACTIVE_WE_MOUNTED:-0} == 1 ]] && rmdir "$RUN_DIR/active" 2>/dev/null
    if [[ -z $(mountpoints_of "$ACTIVE_UUID") ]] \
       && ! { [[ ${ACTIVE_WE_MOUNTED:-0} == 1 ]] && mountpoint -q "$ACTIVE_PATH"; }; then
      ACTIVE_UNMOUNTED="yes"
    else
      ACTIVE_UNMOUNTED="no"
    fi
  fi
}
