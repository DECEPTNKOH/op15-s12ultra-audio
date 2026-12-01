#!/system/bin/sh
MODDIR="${0%/*}"
if [ -f "$MODDIR/common.sh" ]; then
  . "$MODDIR/common.sh"
  peq_stop
  restore_orig_settings || true
fi
rm -f /data/adb/ksu/bin/s12audio /data/data/com.termux/files/usr/bin/s12audio
rm -rf /data/adb/s12audio /dev/.s12audio
