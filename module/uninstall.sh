#!/system/bin/sh
MODDIR="${0%/*}"
RESTORED=1
if [ -f "$MODDIR/common.sh" ]; then
  . "$MODDIR/common.sh"
  peq_stop
  if ! restore_orig_settings; then
    RESTORED=0
  fi
fi
rm -f /data/adb/ksu/bin/s12audio /data/data/com.termux/files/usr/bin/s12audio
rm -rf /dev/.s12audio
if [ "$RESTORED" -eq 1 ]; then
  rm -rf /data/adb/s12audio
fi
