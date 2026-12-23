#!/bin/sh
# check-updates-wrapper.sh -- makes Venus OS GUI firmware updates work on USB/SSD boot.
#
# Installed as /opt/victronenergy/swupdate-scripts/check-updates.sh, with the
# original moved aside to check-updates.sh.orig. Both the GUI button and the
# nightly auto-update cron go through this file, so a single wrapper covers
# every path that can start an update.
#
# The problem it solves:
#   swupdate writes the new image to a HARDCODED /dev/mmcblk0p2 or p3. On an
#   SSD-booted Pi those nodes do not exist (the SSD is /dev/sda), so the update
#   either fails or -- much worse, if an SD card happens to be inserted -- gets
#   flashed onto the SD card while you keep running from the SSD.
#
# What it does before handing over to the original script:
#   - refuses to run if a REAL SD card is present (see SD guard below)
#   - creates /dev/mmcblk0* -> /dev/sda* symlinks so swupdate hits the SSD
#   - sets /data/skip-slot-switch so the Pi reboots into the OLD slot first
#   - sets /data/.pending-slot-patch so rcS.local runs post-swupdate-patches.sh
#   - snapshots settings.xml
#   - unmounts the target slot, which Venus has auto-mounted read-write
#
# When setup is needed:
#   -check                        -> no setup (version query only)
#   -auto + AutoUpdate=0          -> no setup (the original does nothing anyway)
#   -auto + AutoUpdate=1/2        -> setup (a real update may follow)
#   -update | -swu | (no args)    -> setup (real update)
#
# A false-positive setup (e.g. -update with no newer version) is harmless:
# post-swupdate-patches.sh detects Target==Running on the next boot and cleans
# the flags up again.

ORIG=/opt/victronenergy/swupdate-scripts/check-updates.sh.orig
LOGF=/var/log/check-updates-wrapper.log
log() { printf '[%s] %s\n' "$(date '+%H:%M:%S')" "$1" | tee -a "$LOGF"; }

if [ ! -f "$ORIG" ]; then
  log "FATAL: check-updates.sh.orig missing -- wrapper not installed correctly"
  exit 1
fi

# --- parse arguments -------------------------------------------------------
IS_CHECK=0
IS_AUTO=0
IS_UPDATE=0
HAS_FORCE=0
HAS_SWU=0
for arg in "$@"; do
  case "$arg" in
    -check)  IS_CHECK=1  ;;
    -auto)   IS_AUTO=1   ;;
    -update) IS_UPDATE=1 ;;
    -force)  HAS_FORCE=1 ;;
    -swu)    HAS_SWU=1   ;;
  esac
done

# --- decide whether setup is needed ---------------------------------------
SETUP=1
[ "$IS_CHECK" = "1" ] && SETUP=0

if [ "$IS_AUTO" = "1" ] && [ "$SETUP" = "1" ]; then
  AUTO_SETTING=$(dbus -y com.victronenergy.settings /Settings/System/AutoUpdate GetValue 2>/dev/null || echo "")
  # AutoUpdate: 0 = off, 1 = check AND install, 2 = check only (never installs).
  # Only 1 can lead to a write, so only 1 needs the setup. Setting up for 2 left
  # stale flags behind every time a new release showed up.
  if [ "$AUTO_SETTING" != "1" ]; then
    SETUP=0
    log "auto mode + AutoUpdate=$AUTO_SETTING (not 1, will not install) -> no setup needed"
  fi
fi

# Pre-check for -auto/-update without -force/-swu: only set up when a newer
# version really exists. Without this, every nightly auto-check would leave
# stale flags behind, and a stale skip-slot-switch is a boot-loop waiting to
# happen.
if [ "$SETUP" = "1" ] && [ "$HAS_FORCE" = "0" ] && [ "$HAS_SWU" = "0" ] && ([ "$IS_AUTO" = "1" ] || [ "$IS_UPDATE" = "1" ]); then
  CHECK_OUT=$("$ORIG" -check 2>&1)
  INSTALLED=$(echo "$CHECK_OUT" | awk '/^installed:/ {print $2}')
  AVAILABLE=$(echo "$CHECK_OUT" | awk '/^available:/ {print $2}')
  # Treat it as an upgrade when available is numerically NEWER than installed
  # (build timestamps, YYYYMMDDHHMMSS). For -auto this also protects against
  # downgrade feeds (e.g. switching from candidate back to release).
  # A manual -update (the GUI button) to a DIFFERENT version is a deliberate
  # downgrade and gets the setup as well -- see pitfall 22.
  # -force bypasses this check.
  UPGRADE=0
  if [ -n "$INSTALLED" ] && [ -n "$AVAILABLE" ]; then
    if [ "$AVAILABLE" -gt "$INSTALLED" ] 2>/dev/null; then
      UPGRADE=1
      log "pre-check: upgrade available (installed=$INSTALLED < available=$AVAILABLE) -> setup"
    elif [ "$IS_UPDATE" = "1" ] && [ "$AVAILABLE" != "$INSTALLED" ]; then
      UPGRADE=1
      log "pre-check: downgrade requested via GUI (installed=$INSTALLED -> available=$AVAILABLE) -> setup"
    fi
  fi
  if [ "$UPGRADE" = "0" ]; then
    SETUP=0
    log "pre-check: no upgrade (installed=$INSTALLED, available=$AVAILABLE) -> no setup"
    # The stock script installs on -update even when the version is OLDER. Passing
    # an -update through without the setup writes an unpatched slot and switches
    # U-Boot to it (pitfall 22). Never do that.
    if [ "$IS_UPDATE" = "1" ]; then
      log "ABORT: -update without USB/SSD setup would write an unpatched slot -- not starting the stock script"
      exit 1
    fi
  fi
fi

# --- setup for a real update ----------------------------------------------
if [ "$SETUP" = "1" ]; then
  log "=== update setup for USB/SSD (args: $*) ==="

  # 0. SD CARD GUARD.
  # With a real SD card inserted, /dev/mmcblk0 is a genuine block device and
  # our symlinks below cannot be created -- swupdate would then flash the SD
  # card instead of the SSD. You would keep booting the old firmware from the
  # SSD and wonder why the update "did nothing". Abort hard instead.
  if [ -b /dev/mmcblk0 ] && [ ! -L /dev/mmcblk0 ]; then
    log "ABORT: real SD card detected (/dev/mmcblk0) - swupdate would flash the SD card instead of the SSD! Remove the SD card, then retry."
    exit 1
  fi

  # 0b. Optional hook: tell your monitoring that an update is starting.
  # The Pi goes offline twice during an update (reboot into the old slot, then
  # into the new one). If something pings it, give it a way to stay quiet:
  # /data/etc/update-started-hook.sh is called now and every 10 minutes while
  # this wrapper or swupdate is still running (at most 6 times, for slow
  # downloads). It cannot run after the reboots, so whatever it sets on the
  # monitoring side should expire by itself (we use a flag file that is valid
  # for 30 minutes after its last refresh). A failing hook never stops the update.
  HOOK_START=/data/etc/update-started-hook.sh
  if [ -x "$HOOK_START" ]; then
    if "$HOOK_START" </dev/null >> "$LOGF" 2>&1; then
      log "update-started hook OK"
    else
      log "WARN: update-started hook failed -- update continues"
    fi
    # $$ stays the wrapper's PID inside the subshell; the wrapper waits for
    # .orig below. (pgrep -f on the script name also matches unrelated shells
    # whose command line contains it -- hence the PID.)
    MAIN_PID=$$
    ( n=0
      while [ "$n" -lt "${HOOK_START_REPEAT:-6}" ]; do
        sleep "${HOOK_START_INTERVAL:-600}"
        kill -0 "$MAIN_PID" 2>/dev/null || pgrep -x swupdate >/dev/null 2>&1 || break
        "$HOOK_START" </dev/null >/dev/null 2>&1
        n=$((n + 1))
      done ) </dev/null >/dev/null 2>&1 &
  fi

  # 1. Skip flag: makes the Pi reboot into the OLD (still working) slot after
  # swupdate. Without it the Pi tries to boot a slot whose cmdline.txt, fstab
  # and fw_env.config have not been patched yet -> boot loop, no network.
  touch /data/skip-slot-switch
  log "skip-slot-switch set"

  # 2. Marker that makes rcS.local run post-swupdate-patches.sh after reboot.
  touch /data/.pending-slot-patch
  log ".pending-slot-patch marker set"

  # 3. Snapshot settings.xml (device instances, VRM IDs, display settings).
  cp /data/conf/settings.xml /data/conf/settings.xml.pre-update 2>/dev/null || true
  log "settings.xml.pre-update saved"

  # 4. mmcblk0 -> sda symlinks, so swupdate writes to the SSD.
  # ADJUST if your layout differs (see README).
  if [ -b /dev/sda ] && [ -b /dev/mmcblk0 ] && [ ! -L /dev/mmcblk0 ]; then
    rm -f /dev/mmcblk0 /dev/mmcblk0p1 /dev/mmcblk0p2 /dev/mmcblk0p3 /dev/mmcblk0p4
    ln -sf /dev/sda  /dev/mmcblk0
    ln -sf /dev/sda1 /dev/mmcblk0p1
    ln -sf /dev/sda2 /dev/mmcblk0p2
    ln -sf /dev/sda3 /dev/mmcblk0p3
    ln -sf /dev/sda4 /dev/mmcblk0p4
    log "mmcblk0 -> sda symlinks created"
  else
    log "mmcblk0 already a symlink -- skipped symlink setup (flags are set)"
  fi

  # 5. Unmount the target slot (see pitfall 20).
  # Venus auto-mounts the inactive slot read-write at /run/media/sdaX. swupdate
  # then writes the raw image onto that very device while the old filesystem
  # is still mounted on top of it. At the next reboot the old mount is torn
  # down and writes its superblock back -- onto the NEW image. On v3.80 the
  # downloaded image was "clean", yet the freshly written slot was already
  # "clean with errors" at its very first mount: the error state of the old
  # filesystem had been carried over.
  # Remount read-only first (flushes and freezes; a read-only mount writes
  # nothing back), then unmount. If it is still busy, -l is safe because the
  # filesystem is already read-only.
  RUN_SLOT=$(tr ' ' '\n' < /proc/cmdline | sed -n 's|^root=/dev/||p' | head -n 1)
  case "$RUN_SLOT" in
    sda2) TGT_SLOT=sda3 ;;   # ADJUST if your layout differs
    sda3) TGT_SLOT=sda2 ;;
    *)    TGT_SLOT="" ;;
  esac
  if [ -n "$TGT_SLOT" ]; then
    # The usual holder is vrmlogger: when a "storage device" is mounted it
    # keeps its backlog database there (ExternalStorageDir), open for writing.
    # With it running, remount,ro fails with "busy" and only a lazy unmount
    # of a still read-write filesystem is left. Stop it for the update.
    if svstat /service/vrmlogger 2>/dev/null | grep -q ': up'; then
      svc -d /service/vrmlogger && VRM_STOPPED=1 && sleep 2 && log "vrmlogger stopped (was holding the target slot)"
    fi
    for MP in $(awk -v d="/dev/$TGT_SLOT" '$1==d {print $2}' /proc/mounts); do
      mount -o remount,ro "$MP" 2>/dev/null && log "$MP (/dev/$TGT_SLOT) remounted read-only" \
        || log "WARN: remount,ro $MP failed"
      if umount "$MP" 2>/dev/null; then
        log "$MP unmounted"
      else
        log "WARN: $MP busy, held by PID(s): $(fuser -m "$MP" 2>/dev/null)"
        umount -l "$MP" 2>/dev/null && log "$MP lazily unmounted (was busy)" \
          || log "WARN: could not unmount $MP"
      fi
    done
    grep -q "^/dev/$TGT_SLOT " /proc/mounts && log "WARN: /dev/$TGT_SLOT is still mounted" \
      || log "target slot /dev/$TGT_SLOT not mounted -- swupdate writes to a quiet filesystem"
  else
    log "WARN: running slot unknown ($RUN_SLOT) -- target slot not unmounted"
  fi

  log "setup complete -- starting check-updates.sh.orig $*"
fi

if [ "$SETUP" = "1" ]; then
  # Always wait for .orig after a setup, whether or not vrmlogger was running. (Until v1.6.1 this
  # branch depended on vrmlogger having been stopped; otherwise the wrapper exec'ed .orig and the
  # markers stayed armed after a failed download.)
  FW_BEFORE=$(fw_printenv version 2>/dev/null)
  "$ORIG" "$@"
  RC=$?
  FW_AFTER=$(fw_printenv version 2>/dev/null)

  # Success: swupdate has flipped the boot environment and the reboot is pending. .orig returns here
  # for a moment before the Pi goes down (seen on v3.87). Do NOT start vrmlogger again, it would write
  # to the freshly written slot. The markers stay, the slot patcher needs them. If the reboot never
  # comes, vrmlogger is started again after 10 minutes.
  if [ -n "$FW_BEFORE" ] && [ -n "$FW_AFTER" ] && [ "$FW_AFTER" != "$FW_BEFORE" ]; then
    log ".orig returned (rc=$RC), slot switched ($FW_BEFORE -> $FW_AFTER) -- reboot pending, vrmlogger stays down"
    if [ "${VRM_STOPPED:-0}" = "1" ]; then
      ( sleep "${VRM_RESTART_DELAY:-600}"; svc -u /service/vrmlogger; log "no reboot -- vrmlogger restarted" ) </dev/null >/dev/null 2>&1 &
    fi
    exit $RC
  fi

  if [ "${VRM_STOPPED:-0}" = "1" ]; then
    svc -u /service/vrmlogger
    log ".orig returned (rc=$RC) -- vrmlogger restarted"
  else
    log ".orig returned (rc=$RC)"
  fi

  # Failure path. Do NOT trust RC: the stock script returned 0 after swupdate had stopped with
  # "exitcode 1" (download target unreachable, tested on the device). The boot environment is the
  # truth: swupdate flips "version" when it has written a slot, so an unchanged value means nothing
  # was switched and the target slot is unreferenced (a half-written image there is harmless, the
  # next update overwrites it completely). The two markers would otherwise stay armed until the next
  # boot. Clear them and, if present, call an optional hook (send a notification, write a log...).
  # If the environment cannot be read, touch nothing.
  if [ -n "$FW_BEFORE" ] && [ "$FW_AFTER" = "$FW_BEFORE" ]; then
    rm -f /data/skip-slot-switch /data/.pending-slot-patch
    log "swupdate ended without switching the slot (rc=$RC, boot env unchanged: $FW_AFTER) -- markers removed"
    [ -x /data/etc/update-failed-hook.sh ] && /data/etc/update-failed-hook.sh "$RC" >> "$LOGF" 2>&1
  fi
  exit $RC
fi

exec "$ORIG" "$@"
