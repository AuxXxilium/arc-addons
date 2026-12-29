#!/usr/bin/env bash
#
# Copyright (C) 2026 AuxXxilium <https://github.com/AuxXxilium>
#
# This is free software, licensed under the MIT License.
# See /LICENSE for more information.
#

# Remove set -e to handle errors explicitly
set -u

# Already root (the arc-control package runs as root) - nothing to escalate.
# Otherwise re-exec through arcsu, by absolute path: a CGI inherits nginx's
# minimal PATH, which need not contain /usr/bin.
if [ "$(id -u)" -ne 0 ]; then
  if [ ! -x /usr/bin/arcsu ]; then
    echo "Error: This script must be run as root or with 'arcsu'."
    exit 1
  fi
  exec env ARCSU_ACTIVE=1 /usr/bin/arcsu "$0" "$@"
fi

reset_arcsu() {
  unset ARCSU_ACTIVE
}

LOADER_DISK="/dev/synoboot"
LOADER_PARTS="/dev/synoboot1 /dev/synoboot2 /dev/synoboot3"
RAMDISK_PATH="/mnt/initrd"
INITRD_TOOLPATH="/usr/mountloader"

# The loader ramdisk on p3, resolved rather than assumed.
#
# This was hardcoded to /mnt/p3/initrd-arc, which is arc's ARC_RAMDISK_FILE
# constant - a name the loader defines and never writes. grub boots
# /initrd-${system_version}, normally initrd-apex, with initrd-user as an
# optional overlay. So the -f test below missed on every current release, and
# because that is a soft branch that only warns, "mountLoaderDisk -all" returned
# success having extracted nothing at all.
#
# Order: what grubenv actually names, then the usual apex, then any other
# initrd-* on p3 - skipping initrd-dsm, which is the built DSM image, and
# initrd-user, which is the user's own overlay. Neither is the loader.
find_ramdisk_file() {
  local version candidate
  version="$(grep -o 'system_version=[A-Za-z0-9._-]*' /mnt/p1/boot/grub/grubenv 2>/dev/null | head -1 | cut -d= -f2)"
  if [ -n "${version}" ] && [ -s "/mnt/p3/initrd-${version}" ]; then
    echo "/mnt/p3/initrd-${version}"; return 0
  fi
  if [ -s "/mnt/p3/initrd-apex" ]; then
    echo "/mnt/p3/initrd-apex"; return 0
  fi
  for candidate in /mnt/p3/initrd-*; do
    [ -s "${candidate}" ] || continue
    case "$(basename "${candidate}")" in
      initrd-dsm|initrd-user) continue ;;
    esac
    echo "${candidate}"; return 0
  done
  return 1
}
LOCK_FILE="/var/run/arc-loaderdisk.lock"
MAX_RETRY=3
RETRY_DELAY=2

# The log and the mount state live in /run, which is RAM: in /var/log and
# /usr/arc they were writes to DSM's system partition, which is a RAID across
# the data disks - every mount (opening an Arc Control page that reads the
# loader) spun sleeping disks up. The old paths are symlinks to these
# (mountloader's install.sh), so everything that reads them still finds them.
STATE_DIR="/run/arc-loaderdisk"
MOUNT_STATE="${STATE_DIR}/mountloader"
LOG_FILE_RUN="${STATE_DIR}/arc-loaderdisk.log"
mkdir -p "${STATE_DIR}" 2>/dev/null

# Logging function: the last 2000 lines or so, in RAM.
log() {
  echo "[$(date '+%Y-%m-%d %H:%M:%S')] $*" >> "${LOG_FILE_RUN}"
  if [ "$(wc -l < "${LOG_FILE_RUN}" 2>/dev/null || echo 0)" -gt 4000 ]; then
    tail -n 2000 "${LOG_FILE_RUN}" > "${LOG_FILE_RUN}.t" 2>/dev/null && mv -f "${LOG_FILE_RUN}.t" "${LOG_FILE_RUN}"
  fi
}

# Flush the loader disk's own filesystems, not the whole system: a plain
# sync also writes out whatever is dirty on DSM's system partition and wakes
# its disks for it.
sync_loader() {
  local m
  for m in /mnt/p1 /mnt/p2 /mnt/p3; do
    grep -q " ${m} " /proc/mounts 2>/dev/null || continue
    # A sync without -f (an old coreutils) still has to happen: losing the
    # loader's writes is worse than waking a disk.
    sync -f "${m}" 2>/dev/null || { sync; return 0; }
  done
  return 0
}

# Read-only and read-write.
#
# "mountLoaderDisk ro" mounts the three partitions read-only: a page that only
# reads the loader (its configuration, the addon list, the module pack) then
# writes nothing to the boot drive - no ext4 superblock, no FAT dirty flag.
# "mountLoaderDisk rw" mounts them read-write, or remounts a read-only mount
# read-write. Without a mode it is rw, as it always was, for the callers that
# predate the modes (Arx's own scripts, older Arc Control releases).
#
# Who is writing is kept as one file per caller in RW_HOLDERS, named after its
# process. An unmount request takes the caller's file away; once no live
# writer is left, the partitions are flushed and remounted read-only for the
# idle time before the deferred unmount. A read-only request while the disk is
# mounted read-write leaves it read-write: someone else may be writing.
RW_HOLDERS="${STATE_DIR}/rw-holders"

# The request's mode: ro or rw among the arguments, rw without one.
request_mode() {
  local a mode="rw"
  for a in "$@"; do
    case "${a}" in ro|rw) mode="${a}" ;; esac
  done
  echo "${mode}"
}

# The process that asked: this script's parent, past arcsu (which runs the
# script for callers that are not root) and an env or sudo in between.
caller_pid() {
  local p="${PPID}" n=0 comm
  while [ "${n}" -lt 4 ]; do
    comm="$(cat "/proc/${p}/comm" 2>/dev/null)"
    case "${comm}" in
      arcsu|sudo|env|arc-loaderdisk*) ;;
      *) break ;;
    esac
    p="$(awk '/^PPid:/ {print $2}' "/proc/${p}/status" 2>/dev/null)"
    [ -n "${p}" ] && [ "${p}" -gt 1 ] 2>/dev/null || break
    n=$((n + 1))
  done
  echo "${p:-${PPID}}"
}

# How /mnt/pN is mounted now: ro, rw, or nothing.
part_mode() {
  awk -v m="/mnt/p${1}" '$2 == m { split($4, o, ","); r = o[1] } END { print r }' /proc/mounts 2>/dev/null
}

# Writers that are still running. The files of processes that are gone are
# removed on the way: a caller that never sent its unmount request (it was
# killed, or it is a one-off mount like loaderDisk.cgi's) holds nothing.
live_rw_holders() {
  local f n=0
  for f in "${RW_HOLDERS}"/*; do
    [ -e "${f}" ] || continue
    if kill -0 "$(basename "${f}")" 2>/dev/null; then
      n=$((n + 1))
    else
      rm -f "${f}"
    fi
  done
  echo "${n}"
}

add_rw_holder() {
  mkdir -p "${RW_HOLDERS}" 2>/dev/null
  : > "${RW_HOLDERS}/$(caller_pid)"
}

drop_rw_holder() {
  rm -f "${RW_HOLDERS}/$(caller_pid)" 2>/dev/null
}

# Each mounted partition read-write; checked, not assumed. DSM's kernel refuses
# to make a synoboot partition writable (EINVAL, "mount point not mounted or
# bad option") while syno_install_flag is 0, and something in DSM puts it back
# to 0 while the disk stays mounted: so it is set again here, as a fresh mount
# sets it. Without it, every write within the five idle minutes after a read
# (a CPU setting saved to the loader right after the page read it) failed.
remount_rw() {
  local i
  echo 1 | tee /proc/sys/kernel/syno_install_flag >/dev/null 2>&1 || true
  for i in 1 2 3; do
    [ "$(part_mode "${i}")" = "ro" ] || continue
    if mount -o remount,rw "/mnt/p${i}" 2>/dev/null && [ "$(part_mode "${i}")" = "rw" ]; then
      log "Remounted /mnt/p${i} read-write"
    else
      log "ERROR: could not remount /mnt/p${i} read-write"
      return 1
    fi
  done
  return 0
}

# Each mounted partition read-only, after a flush. A partition with a file
# still open for writing refuses (busy) and stays read-write; that is logged,
# and the deferred unmount deals with it later.
remount_ro() {
  local i
  sync_loader
  for i in 1 2 3; do
    [ "$(part_mode "${i}")" = "rw" ] || continue
    if mount -o remount,ro "/mnt/p${i}" 2>/dev/null && [ "$(part_mode "${i}")" = "ro" ]; then
      log "Remounted /mnt/p${i} read-only"
    else
      log "WARNING: /mnt/p${i} stays read-write (busy)"
    fi
  done
}

# Acquire lock to prevent concurrent execution
#
# Up to 15 seconds, in quarter seconds: a page of Arc Control asks for the disk
# from several requests at once, and three tries two seconds apart let five of
# eight simultaneous requests fail while the first one mounted.
LOCK_TRIES=60
LOCK_DELAY=0.25
acquire_lock() {
  local retry=0
  while [ $retry -lt $LOCK_TRIES ]; do
    if mkdir "$LOCK_FILE" 2>/dev/null; then
      trap release_lock EXIT INT TERM
      log "Lock acquired"
      return 0
    fi
    [ $((retry % 8)) -eq 0 ] && log "Lock exists, waiting... (attempt $((retry+1))/$LOCK_TRIES)"
    sleep $LOCK_DELAY 2>/dev/null || sleep 1
    retry=$((retry+1))
  done
  log "Failed to acquire lock after $LOCK_TRIES attempts"
  return 1
}

# Release lock
release_lock() {
  if [ -d "$LOCK_FILE" ]; then
    rmdir "$LOCK_FILE" 2>/dev/null || true
    log "Lock released"
  fi
  trap - EXIT INT TERM
}

# What is mounted at or below a directory, in the order it can be unmounted:
# the deepest first, of two on one place the later one first. From
# /proc/self/mountinfo, which writes a space in a path as \040.
mounts_at() {
  awk -v r="${1}" '{
    p = $5
    while (match(p, /\\[0-7][0-7][0-7]/)) {
      o = substr(p, RSTART + 1, 3)
      p = substr(p, 1, RSTART - 1) sprintf("%c", substr(o, 1, 1) * 64 + substr(o, 2, 1) * 8 + substr(o, 3, 1)) substr(p, RSTART + 4)
    }
    if (p == r || index(p, r "/") == 1) print length(p) "\t" NR "\t" p
  }' /proc/self/mountinfo | sort -k1,1nr -k2,2nr | cut -f3-
}

# Removes the loader's unpacked root, and never through a mount.
#
# Arc Control builds in there with DSM's own /dev and the loader's partitions
# bound into it. An rm -rf while they were still there went through them: it
# emptied /dev of the running DSM and the loader's first partition (GRUB and
# the configuration), after a restart asked for right after a rebuild.
#
# So: everything below is unmounted first, without a lazy unmount, which would
# only hide what is still there. When one stays, nothing is deleted and this
# fails. While another process still writes to the loader (Arc Control's job
# until it has cleaned up after itself), it gets a few seconds to finish and
# nothing of it is taken away.
remove_ramdisk() {
  local m n=0
  [ -d "${RAMDISK_PATH}" ] || return 0
  [ -L "${RAMDISK_PATH}" ] && { log "ERROR: ${RAMDISK_PATH} is a link - NOT removing it"; return 1; }
  while [ -n "$(mounts_at "${RAMDISK_PATH}")" ] && [ "$(live_rw_holders)" -gt 0 ]; do
    if [ "${n}" -ge 12 ]; then
      log "ERROR: a loader job still works in ${RAMDISK_PATH} - NOT removing it"
      echo "A loader job is still running. Wait until it has finished."
      return 1
    fi
    sleep 0.25 2>/dev/null || sleep 1
    n=$((n + 1))
  done
  while IFS= read -r m; do
    [ -n "${m}" ] || continue
    umount "${m}" 2>/dev/null && continue
    # One retry: a process that just ended lets go within a second.
    sleep 1
    umount "${m}" 2>/dev/null && continue
    log "ERROR: ${m} is busy - NOT removing ${RAMDISK_PATH}"
    echo "${m} is still in use."
    return 1
  done <<EOF
$(mounts_at "${RAMDISK_PATH}")
EOF
  # Read again: only what is surely no mount any more is deleted.
  if [ ! -r /proc/self/mountinfo ] || [ -n "$(mounts_at "${RAMDISK_PATH}")" ]; then
    log "ERROR: something is still mounted under ${RAMDISK_PATH} - NOT removing it"
    echo "Something is still mounted under ${RAMDISK_PATH}."
    return 1
  fi
  [ -d "${RAMDISK_PATH}" ] || return 0
  rm -rf --one-file-system "${RAMDISK_PATH}" 2>/dev/null
  log "Cleaned up ramdisk"
  return 0
}

cleanup() {
  log "Running cleanup"

  # Sync before unmounting
  sync_loader

  # Unmount, then remove the mount point only if it is genuinely empty.
  #
  # This used to be "umount || umount -l || true" followed by an unconditional
  # "rm -rf /mnt/pN", and that pairing destroys data. A lazy unmount detaches
  # the NAME while the filesystem stays attached for anything still holding a
  # reference - another namespace, a bind mount, an open file - so the rm then
  # deletes through a partition that is still live. It has emptied p1, and left
  # p2 and p3 half-deleted, on a running system.
  #
  # So: no lazy fallback, and no rm that is not conditional on the directory
  # actually being an empty, unmounted one. A mount point that cannot be
  # released is left in place and logged; the disk stays mounted, which is
  # recoverable, rather than being deleted through, which is not.
  for i in 1 2 3; do
    if mount | grep -q " /mnt/p${i} "; then
      if umount "/mnt/p${i}" 2>/dev/null; then
        log "Unmounted /mnt/p${i}"
      else
        # One retry after a short pause: a process that just finished with the
        # mount usually lets go within a second.
        sleep 1
        if umount "/mnt/p${i}" 2>/dev/null; then
          log "Unmounted /mnt/p${i} (second attempt)"
        else
          log "WARNING: /mnt/p${i} is busy and was left mounted - NOT removing it"
          continue
        fi
      fi
    fi

    # Only now, with nothing mounted there, is removing it safe. rmdir rather
    # than rm -rf: it refuses a non-empty directory, so if anything unexpected
    # is present it is kept rather than destroyed.
    if [ -d "/mnt/p${i}" ] && ! mount | grep -q " /mnt/p${i} "; then
      rmdir "/mnt/p${i}" 2>/dev/null || log "Left /mnt/p${i} in place (not empty)"
    fi
  done

  # The extracted ramdisk is a directory tree, not a mount: see remove_ramdisk.
  remove_ramdisk || true

  echo 0 | tee /proc/sys/kernel/syno_install_flag >/dev/null 2>&1 || true
  reset_arcsu
}

function mountLoaderDisk() {
  local mode
  mode="$(request_mode "$@")"
  log "mountLoaderDisk called with args: $* (${mode}, by $(caller_pid))"
  # In use again: a pending deferred unmount does not happen.
  rm -f "${UNMOUNT_AT}" 2>/dev/null
  
  # Acquire lock
  if ! acquire_lock; then
    log "ERROR: Could not acquire lock"
    return 1
  fi
  
  # Check if already mounted
  if [ -f "${MOUNT_STATE}" ]; then
    log "Loader already mounted, checking validity..."
    local all_mounted=true
    for i in 1 2 3; do
      if ! mount | grep -q " /mnt/p${i} "; then
        log "WARNING: Partition p${i} not mounted despite .mountloader exists"
        all_mounted=false
        break
      fi
    done
    
    if $all_mounted; then
      if [ "${mode}" = "rw" ]; then
        if ! remount_rw; then
          release_lock
          return 1
        fi
        add_rw_holder
      fi
      log "All partitions already mounted ($(part_mode 1)/$(part_mode 2)/$(part_mode 3))"
      release_lock
      return 0
    else
      log "Stale mount detected, cleaning up..."
      rm -f "${MOUNT_STATE}"
    fi
  fi
  
  # Validate loader disk exists
  if [ ! -b "$LOADER_DISK" ]; then
    log "ERROR: Loader disk $LOADER_DISK not found"
    release_lock
    return 1
  fi
  
  # Validate all partitions exist
  for part in $LOADER_PARTS; do
    if [ ! -b "$part" ]; then
      log "ERROR: Partition $part not found"
      cleanup
      release_lock
      return 1
    fi
  done
  
  # Load required modules
  log "Loading kernel modules"
  modprobe -q vfat 2>/dev/null || true
  modprobe -q ext2 2>/dev/null || true
  modprobe -q ext4 2>/dev/null || true
  echo 1 | tee /proc/sys/kernel/syno_install_flag >/dev/null 2>&1 || true
  
  # Mount partitions with retry logic
  for i in 1 2 3; do
    if mount | grep -q " /mnt/p${i} "; then
      log "Partition p${i} already mounted, skipping"
      if [ "${mode}" = "rw" ] && [ "$(part_mode "${i}")" = "ro" ]; then
        if ! { mount -o remount,rw "/mnt/p${i}" 2>/dev/null && [ "$(part_mode "${i}")" = "rw" ]; }; then
          log "ERROR: could not remount /mnt/p${i} read-write"
          release_lock
          return 1
        fi
      fi
      continue
    fi
    
    log "Mounting /dev/synoboot${i} to /mnt/p${i}"
    # Not "rm -rf" first. The loop above has already established that nothing is
    # mounted here, but a stale mount this script cannot see - one in another
    # namespace, or a bind whose name was lazily detached - would turn that into
    # a delete through a live partition, which is the fault this file exists to
    # avoid. mkdir -p is all that is needed: mounting over a non-empty directory
    # is fine, and its contents reappear when the mount is released.
    mkdir -p "/mnt/p${i}"
    
    local retry=0
    local fstype
    fstype="$(blkid -o value -s TYPE "/dev/synoboot${i}" 2>/dev/null || echo "")"
    while [ $retry -lt $MAX_RETRY ]; do
      if mount ${fstype:+-t "${fstype}"} -o "${mode}" "/dev/synoboot${i}" "/mnt/p${i}" 2>/dev/null; then
        log "Successfully mounted /dev/synoboot${i} (type: ${fstype:-auto}, ${mode})"
        break
      fi
      log "Mount failed, retrying... (attempt $((retry+1))/$MAX_RETRY)"
      sleep 1
      retry=$((retry+1))
    done
    
    if [ $retry -eq $MAX_RETRY ]; then
      log "ERROR: Failed to mount /dev/synoboot${i} after $MAX_RETRY attempts"
      cleanup
      release_lock
      return 1
    fi
  done
  
  # Mount ramdisk if the file exists and -all flag is present
  if echo "$@" | grep -wq "\-all"; then
    log "Mounting ramdisk (-all flag detected)"
    # Resolved here rather than at the top of the file: p3 has only just been
    # mounted, so this is the first point at which the image can be found.
    RAMDISK_FILE="$(find_ramdisk_file || echo "")"
    [ -n "${RAMDISK_FILE}" ] && log "Ramdisk image: ${RAMDISK_FILE}" \
      || log "WARN: no loader ramdisk found on /mnt/p3"
    if [ -n "${RAMDISK_FILE}" ] && [ -f "${RAMDISK_FILE}" ] && [ -d "${INITRD_TOOLPATH}" ]; then
      if ! remove_ramdisk; then
        release_lock
        return 1
      fi
      mkdir -p "${RAMDISK_PATH}"

      PATH=${INITRD_TOOLPATH}/bin:$PATH
      LD_LIBRARY_PATH=${INITRD_TOOLPATH}/lib:${LD_LIBRARY_PATH:-}
      export LD_LIBRARY_PATH
      export MAGIC=${INITRD_TOOLPATH}/share/misc/magic.mgc
      
      # Detect the ramdisk format
      INITRD_FORMAT=$(file -b --mime-type "${RAMDISK_FILE}" 2>/dev/null || echo "unknown")
      log "Ramdisk format detected: $INITRD_FORMAT"
      
      case "${INITRD_FORMAT}" in
        *'x-cpio'*) sh -c "cd ${RAMDISK_PATH} && cpio -idm <${RAMDISK_FILE} >/dev/null 2>&1" || log "WARN: cpio extraction failed" ;;
        *'x-xz'*) sh -c "cd ${RAMDISK_PATH} && xz -dc ${RAMDISK_FILE} | cpio -idm >/dev/null 2>&1" || log "WARN: xz extraction failed" ;;
        *'x-lz4'*) sh -c "cd ${RAMDISK_PATH} && lz4 -dc ${RAMDISK_FILE} | cpio -idm >/dev/null 2>&1" || log "WARN: lz4 extraction failed" ;;
        *'x-lzma'*) sh -c "cd ${RAMDISK_PATH} && lzma -dc ${RAMDISK_FILE} | cpio -idm >/dev/null 2>&1" || log "WARN: lzma extraction failed" ;;
        *'x-bzip2'*) sh -c "cd ${RAMDISK_PATH} && bzip2 -dc ${RAMDISK_FILE} | cpio -idm >/dev/null 2>&1" || log "WARN: bzip2 extraction failed" ;;
        *'gzip'*) sh -c "cd ${RAMDISK_PATH} && gzip -dc ${RAMDISK_FILE} | cpio -idm >/dev/null 2>&1" || log "WARN: gzip extraction failed" ;;
        *'zstd'*) sh -c "cd ${RAMDISK_PATH} && zstd -dc ${RAMDISK_FILE} | cpio -idm >/dev/null 2>&1" || log "WARN: zstd extraction failed" ;;
        *) 
          log "ERROR: Unknown ramdisk format: $INITRD_FORMAT"
          cleanup
          release_lock
          return 1
          ;;
      esac
      
      if [ ! -f "${RAMDISK_PATH}/opt/arc/arc.sh" ]; then
        log "ERROR: Ramdisk extraction failed - arc.sh not found"
        cleanup
        release_lock
        return 1
      fi
      log "Ramdisk mounted successfully"
    else
      log "WARN: Ramdisk file or tools not found, skipping ramdisk mount"
    fi
  fi

  # Create mount state file
  log "Creating mount state file"
  {
    echo 'export LOADER_DISK="/dev/synoboot"'
    echo 'export LOADER_DISK_PART1="/dev/synoboot1"'
    echo 'export LOADER_DISK_PART2="/dev/synoboot2"'
    echo 'export LOADER_DISK_PART3="/dev/synoboot3"'
    if [ -f "${RAMDISK_PATH}/opt/arc/arc.sh" ]; then
      echo 'export ARC_PATH="${RAMDISK_PATH}/opt/arc"'
      echo 'export ARC_MODE="config"'
    fi
  } > "${MOUNT_STATE}"

  if [ ! -f "${MOUNT_STATE}" ]; then
    log "ERROR: Failed to create mount state file"
    cleanup
    release_lock
    return 1
  fi

  chmod a+x "${MOUNT_STATE}"
  
  # Source the mount state
  . "${MOUNT_STATE}"
  
  [ "${mode}" = "rw" ] && add_rw_holder
  log "Loader disk mounted successfully (${mode})"
  release_lock
  return 0
}

# Unmounting waits until the loader disk has been left alone for a while.
# Arc Control mounts it for every page and request that reads it, and every
# mount and unmount writes to the boot drive (ext4's superblock, FAT's dirty
# flag) - thirty in an hour of having the app open. Now an unmount request
# flushes the loader's filesystems at once and leaves them mounted; the real
# unmount happens UNMOUNT_DELAY seconds after the last request, and a mount in
# between finds them still there (cancelling the pending unmount). So an app
# session is one mount and one unmount. "unmountLoaderDisk now" is the old,
# immediate unmount.
UNMOUNT_DELAY=300
UNMOUNT_AT="${STATE_DIR}/unmount-at"
SELF="$(readlink -f "${0}" 2>/dev/null || echo "${0}")"

function unmountLoaderDisk() {
  log "unmountLoaderDisk called with args: $*"
  case "${1:-}" in
    now) ;;
    --deferred)
      # The timer of an earlier request: only if nothing asked since.
      local at
      at="$(cat "${UNMOUNT_AT}" 2>/dev/null)"
      case "${at}" in ''|*[!0-9]*) log "Deferred unmount: cancelled by a newer mount"; return 0 ;; esac
      if [ "$(date +%s)" -lt "${at}" ]; then
        log "Deferred unmount: a newer request moved it to later"
        return 0
      fi
      # A writer that has not finished yet (a rebuild takes minutes): its
      # own unmount request sets the next timer.
      if [ "$(live_rw_holders)" -gt 0 ]; then
        log "Deferred unmount: still in use for writing, left mounted"
        return 0
      fi
      rm -f "${UNMOUNT_AT}"
      ;;
    *)
      drop_rw_holder
      if [ -f "${MOUNT_STATE}" ]; then
        # The last writer done: read-only until the unmount. Under the lock,
        # so a writer that mounts at the same moment cannot be remounted
        # read-only between its remount and its first write.
        if acquire_lock; then
          if [ "$(live_rw_holders)" -eq 0 ]; then
            remount_ro
          else
            sync_loader
          fi
          release_lock
        else
          sync_loader
        fi
        echo $(( $(date +%s) + UNMOUNT_DELAY )) > "${UNMOUNT_AT}"
        # Every inherited descriptor closed, not only 0-2: a CGI that called
        # this with its answer on another descriptor would otherwise not end
        # for the web server until this timer did, five minutes later.
        setsid bash "${SELF}" unmountLoaderDisk --deferred-wait </dev/null >/dev/null 2>&1           3>&- 4>&- 5>&- 6>&- 7>&- 8>&- 9>&- &
        log "Flushed ($(part_mode 1)/$(part_mode 2)/$(part_mode 3)); unmounting in ${UNMOUNT_DELAY}s unless it is used again"
      fi
      return 0
      ;;
  esac
  
  # Acquire lock
  if ! acquire_lock; then
    log "ERROR: Could not acquire lock"
    return 1
  fi
  
  if [ -f "${MOUNT_STATE}" ]; then
    log "Unmounting loader disk"

    # The unpacked root first, and nothing else when it cannot go: the
    # partitions are in use through it.
    local had_ramdisk=false
    [ -d "${RAMDISK_PATH}" ] && had_ramdisk=true
    if ! remove_ramdisk; then
      release_lock
      return 1
    fi

    # Clear environment variables
    {
      echo 'export LOADER_DISK=""'
      echo 'export LOADER_DISK_PART1=""'
      echo 'export LOADER_DISK_PART2=""'
      echo 'export LOADER_DISK_PART3=""'
      if ${had_ramdisk}; then
        echo 'export ARC_PATH=""'
        echo 'export ARC_MODE=""'
      fi
    } > "${MOUNT_STATE}"
    
    chmod a+x "${MOUNT_STATE}"
    . "${MOUNT_STATE}" 2>/dev/null || true
    rm -f "${MOUNT_STATE}"
    
    # Sync before cleanup
    log "Syncing filesystems"
    sync_loader
    sleep 1
    
    # Run cleanup
    cleanup
    
    rm -rf "${RW_HOLDERS}" 2>/dev/null

    log "Loader disk unmounted successfully"
  else
    log "Loader not mounted (no .mountloader file)"
  fi
  
  release_lock
  return 0
}

case "${1:-}" in
  mountLoaderDisk)
    mountLoaderDisk "$@"
    ;;
  unmountLoaderDisk)
    shift
    if [ "${1:-}" = "--deferred-wait" ]; then
      sleep "${UNMOUNT_DELAY}"
      unmountLoaderDisk --deferred
    else
      unmountLoaderDisk "$@"
    fi
    ;;
  status)
    # Show mount status
    if [ -f "${MOUNT_STATE}" ]; then
      echo "Loader disk: MOUNTED"
      for i in 1 2 3; do
        if mount | grep -q " /mnt/p${i} "; then
          echo "  /mnt/p${i}: mounted $(part_mode "${i}")"
        else
          echo "  /mnt/p${i}: NOT mounted (ERROR)"
        fi
      done
      if [ -d "${RAMDISK_PATH}" ]; then
        echo "  Ramdisk: mounted"
      fi
      echo "  Writers: $(live_rw_holders)"
    else
      echo "Loader disk: NOT MOUNTED"
    fi
    ;;
  *)
    echo "Usage: $0 {mountLoaderDisk [ro|rw] [-all]|unmountLoaderDisk [now]|status}"
    exit 1
    ;;
esac