#!/system/bin/sh
MODDIR="${0%/*}"
. "$MODDIR/common.sh"

while [ "$(getprop sys.boot_completed)" != "1" ]; do
  sleep 2
done

# Поддерживаем актуальность симлинка CLI
[ -d /data/adb/ksu/bin ] && ln -sf "$MODDIR/bin/s12audio" /data/adb/ksu/bin/s12audio 2>/dev/null || true

# --- Watchdog защиты audioserver ---
sleep 15
AS_STATE="$(getprop init.svc.audioserver)"
if [ "$AS_STATE" != "running" ] || ! /system/bin/dumpsys media.audio_flinger >/dev/null 2>&1; then
  log_msg "WATCHDOG: сбой audioserver (статус=$AS_STATE). Автоотключение модуля!"
  touch "$STATE/watchdog_tripped" "$MODDIR/disable"
  peq_stop
  umount "$SRC_FX" 2>/dev/null || true
  umount "$SRC_POL" 2>/dev/null || true
  umount "$SRC_VOL" 2>/dev/null || true
  killall audioserver 2>/dev/null || true
  exit 1
fi
log_msg "Watchdog ОК: audioserver работает штатно."

# --- Демон горячего подключения LETSHUOER DT01 PRO (CX31993, 3302:3344) ---
TARGET_VID="3302"
TARGET_PID="3344"
DAC_ACTIVE=-1

find_dac_sysfs() {
  for d in /sys/bus/usb/devices/*; do
    [ -f "$d/idVendor" ] && [ -f "$d/idProduct" ] || continue
    if [ "$(cat "$d/idVendor" 2>/dev/null)" = "$TARGET_VID" ] && [ "$(cat "$d/idProduct" 2>/dev/null)" = "$TARGET_PID" ]; then
      echo "$d"
      return 0
    fi
  done
  return 1
}

find_usb_card() {
  for c in /proc/asound/card*; do
    [ -f "$c/usbmixer" ] || continue
    if grep -qi "0x${TARGET_VID}${TARGET_PID}" "$c/usbmixer" 2>/dev/null; then
      echo "${c##*card}"
      return 0
    fi
  done
  return 1
}

apply_dac_profile() {
  DEV_PATH="$1"
  log_msg "Подключён DT01 PRO ($DEV_PATH). Применяю чистый USB-профиль."

  /system/bin/settings put system oplus_customize_dirac_sound_effect 0 2>/dev/null || true
  /system/bin/settings put system system_dolby_geq_state 0 2>/dev/null || true
  /system/bin/settings put secure holo_audio_switch 0 2>/dev/null || true
  /system/bin/settings put global audio_safe_volume_state 2 2>/dev/null || true

  [ -w "$DEV_PATH/power/control" ] && echo "on" > "$DEV_PATH/power/control" 2>/dev/null || true
  PARENT_HUB="$(dirname "$(readlink -f "$DEV_PATH")")"
  [ -w "$PARENT_HUB/power/control" ] && echo "on" > "$PARENT_HUB/power/control" 2>/dev/null || true

  sleep 1
  CARD_ID="$(find_usb_card || true)"
  if [ -n "$CARD_ID" ] && command -v tinymix >/dev/null 2>&1; then
    tinymix -D "$CARD_ID" "PCM Playback Switch" 1 >/dev/null 2>&1 || true
    tinymix -D "$CARD_ID" "PCM Playback Volume" 148 148 >/dev/null 2>&1 || true
    log_msg "Микшер CX31993 (card$CARD_ID) зафиксирован на 148/148 (0.0 дБ)"
  fi

  peq_start
}

restore_speaker_profile() {
  log_msg "DT01 PRO отключён. Остановка PEQ и возврат флагов динамиков."
  peq_stop
  /system/bin/settings put system oplus_customize_dirac_sound_effect 1 2>/dev/null || true
  /system/bin/settings put system system_dolby_geq_state 1 2>/dev/null || true
  /system/bin/settings put secure holo_audio_switch 1 2>/dev/null || true
}

while true; do
  DAC_PATH="$(find_dac_sysfs || true)"
  if [ -n "$DAC_PATH" ]; then
    if [ "$DAC_ACTIVE" -ne 1 ]; then
      apply_dac_profile "$DAC_PATH"
      DAC_ACTIVE=1
    else
      PROF="$(cat "$STATE/eq_profile" 2>/dev/null || echo clean)"
      if [ "$PROF" != "off" ] && ! peq_is_running; then
        log_msg "Перезапуск встроенного PEQ..."
        peq_start
      fi
    fi
  else
    if [ "$DAC_ACTIVE" -ne 0 ]; then
      restore_speaker_profile
      DAC_ACTIVE=0
    fi
  fi
  sleep 3
done
