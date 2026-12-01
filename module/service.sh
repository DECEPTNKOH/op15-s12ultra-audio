#!/system/bin/sh
MODDIR="${0%/*}"
. "$MODDIR/common.sh"

mkdir -p "$STATE" "$RUN"

TARGET_VID="3302"
TARGET_PID="3344"

get_as_pid() {
  pidof audioserver 2>/dev/null | run_awk '{print $1}'
}

check_audioserver_health() {
  AS_ST="$(getprop init.svc.audioserver)"
  AS_P="$(get_as_pid || true)"
  [ "$AS_ST" = "running" ] && [ -n "$AS_P" ] || return 1
  run_timeout 5 /system/bin/dumpsys media.audio_flinger > "$RUN/.wd_af" 2>/dev/null || return 1
  grep -q "Output thread" "$RUN/.wd_af"
}

trigger_watchdog_rollback() {
  REASON="$1"
  log_msg "WATCHDOG АВАРИЙНЫЙ ОТКАТ: $REASON"
  touch "$STATE/watchdog_tripped" "$MODDIR/disable"
  atomic_write "$RUN/peq.state" "watchdog_tripped"
  peq_stop
  restore_orig_settings
  if unmount_all_overlays; then
    log_msg "WATCHDOG: все ODM-оверлеи успешно размонтированы"
  else
    log_msg "WATCHDOG: часть оверлеев размонтируется после перезагрузки"
  fi
  killall audioserver 2>/dev/null || true
  exit 1
}

# --- Ограниченное по времени ожидание загрузки + ранняя защита audioserver ---
BOOT_WAIT=0
while [ "$(getprop sys.boot_completed)" != "1" ]; do
  if [ -f "$MODDIR/disable" ] || [ -f "$MODDIR/remove" ]; then
    exit 0
  fi
  if [ "$BOOT_WAIT" -ge 45 ]; then
    AS_EARLY="$(getprop init.svc.audioserver)"
    if [ "$AS_EARLY" != "running" ]; then
      trigger_watchdog_rollback "audioserver не поднялся при загрузке (статус=$AS_EARLY, ${BOOT_WAIT}с)"
    fi
  fi
  if [ "$BOOT_WAIT" -ge 120 ]; then
    log_msg "ПРЕДУПРЕЖДЕНИЕ: таймаут ожидания boot_completed (120с), продолжаю проверку audioserver"
    break
  fi
  sleep 2
  BOOT_WAIT=$((BOOT_WAIT + 2))
done

if [ -d /data/adb/ksu/bin ]; then
  ln -sf "$MODDIR/bin/s12audio" /data/adb/ksu/bin/s12audio 2>/dev/null || true
fi

sleep 12
if ! check_audioserver_health; then
  trigger_watchdog_rollback "audioserver не прошёл стартовую проверку (статус=$(getprop init.svc.audioserver))"
fi

LAST_AS_PID="$(get_as_pid || true)"
CRASH_CNT=0
CRASH_WIN_START="$(date +%s)"
log_msg "Watchdog ОК: audioserver активен (pid=$LAST_AS_PID)"

# --- Вспомогательные функции ЦАПа и маршрутизации ---
CACHED_DAC=""

find_dac_sysfs() {
  if [ -n "$CACHED_DAC" ] \
     && [ "$(cat "$CACHED_DAC/idVendor" 2>/dev/null)" = "$TARGET_VID" ] \
     && [ "$(cat "$CACHED_DAC/idProduct" 2>/dev/null)" = "$TARGET_PID" ]; then
    echo "$CACHED_DAC"
    return 0
  fi
  CACHED_DAC=""
  for d in /sys/bus/usb/devices/*; do
    [ -f "$d/idVendor" ] && [ -f "$d/idProduct" ] || continue
    if [ "$(cat "$d/idVendor" 2>/dev/null)" = "$TARGET_VID" ] && [ "$(cat "$d/idProduct" 2>/dev/null)" = "$TARGET_PID" ]; then
      CACHED_DAC="$d"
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

detect_audio_route() {
  if ! run_timeout 4 /system/bin/dumpsys media.audio_flinger > "$RUN/.route_af" 2>/dev/null; then
    echo "unknown"
    return 1
  fi
  run_awk '
    /^Output thread / { active=0; dev=""; deep=0; next }
    /Standby: no/ { active=1 }
    /Output devices:/ { dev=$0 }
    /AUDIO_OUTPUT_FLAG_DEEP_BUFFER/ { deep=1 }
    /Local log:/ {
      if (active) {
        if (dev ~ /BLUETOOTH_A2DP|BLE_HEADSET|BLE_SPEAKER|BLUETOOTH_SCO/) bt=1
        else if (deep && dev !~ /USB_HEADSET|USB_DEVICE/ && dev !~ /Empty device/) other=1
      }
      active=0; dev=""; deep=0
    }
    END {
      if (bt) print "bt"
      else if (other) print "other"
      else print "usb"
    }
  ' "$RUN/.route_af"
}

apply_dac_profile() {
  DEV_PATH="$1"
  log_msg "Подключён DT01 PRO ($DEV_PATH). Применяю USB-профиль."

  save_orig_settings_once
  /system/bin/settings put system oplus_customize_dirac_sound_effect 0 2>/dev/null || true
  /system/bin/settings put system system_dolby_geq_state 0 2>/dev/null || true
  /system/bin/settings put secure holo_audio_switch 0 2>/dev/null || true
  /system/bin/settings put global audio_safe_volume_state 2 2>/dev/null || true
  touch "$STATE/dac_settings_applied"

  # Отключаем autosuspend ТОЛЬКО на самом ЦАПе (родительский хаб не трогаем)
  if [ -r "$DEV_PATH/power/control" ] && [ -w "$DEV_PATH/power/control" ]; then
    cat "$DEV_PATH/power/control" > "$RUN/usb_power_orig" 2>/dev/null || true
    echo "on" > "$DEV_PATH/power/control" 2>/dev/null || true
  fi

  sleep 1
  CARD_ID="$(find_usb_card || true)"
  if [ -n "$CARD_ID" ] && command -v tinymix >/dev/null 2>&1; then
    if tinymix -D "$CARD_ID" "PCM Playback Switch" 1 >/dev/null 2>&1 \
       && tinymix -D "$CARD_ID" "PCM Playback Volume" 148 148 >/dev/null 2>&1; then
      READBACK="$(tinymix -D "$CARD_ID" "PCM Playback Volume" 2>/dev/null || true)"
      if echo "$READBACK" | grep -q "148"; then
        log_msg "Микшер CX31993 (card$CARD_ID) подтверждён: $READBACK"
      else
        log_msg "ПРЕДУПРЕЖДЕНИЕ: микшер card$CARD_ID вернул неожиданное значение: $READBACK"
      fi
    else
      log_msg "ПРЕДУПРЕЖДЕНИЕ: сбой установки tinymix для card$CARD_ID"
    fi
  fi
}

restore_usb_power() {
  if [ -n "$CACHED_DAC" ] && [ -f "$RUN/usb_power_orig" ] && [ -w "$CACHED_DAC/power/control" ]; then
    ORIG_PWR="$(cat "$RUN/usb_power_orig" 2>/dev/null || true)"
    [ -n "$ORIG_PWR" ] && echo "$ORIG_PWR" > "$CACHED_DAC/power/control" 2>/dev/null || true
  fi
  rm -f "$RUN/usb_power_orig"
}

# --- Единственный владелец жизненного цикла S12Peq ---
PEQ_FAILS=0
PEQ_NEXT_TRY=0
PEQ_STATE="stopped"

set_peq_state() {
  PEQ_STATE="$1"
  atomic_write "$RUN/peq.state" "$1"
}

reset_peq_backoff() {
  PEQ_FAILS=0
  PEQ_NEXT_TRY=0
}

schedule_peq_backoff() {
  PEQ_FAILS=$((PEQ_FAILS + 1))
  case "$PEQ_FAILS" in
    1) DELAY=1 ;;
    2) DELAY=2 ;;
    3) DELAY=4 ;;
    4) DELAY=8 ;;
    5) DELAY=16 ;;
    6) DELAY=30 ;;
    *)
      set_peq_state "failed"
      log_msg "PEQ переведён в состояние failed после 6 неудач подряд (ожидание смены пресета или переподключения ЦАПа)"
      return 0
      ;;
  esac
  PEQ_NEXT_TRY=$(( $(date +%s) + DELAY ))
  set_peq_state "retrying"
  log_msg "Повтор запуска PEQ #$PEQ_FAILS через ${DELAY}с"
}

start_peq_owned() {
  PROF="$(cat "$STATE/eq_profile" 2>/dev/null || echo clean)"
  case "$PROF" in
    off)
      peq_stop
      set_peq_state "off"
      return 0
      ;;
    custom)
      PFILE="/sdcard/S12_Ultra_Custom_PEQ.txt"
      ;;
    *)
      PROF="clean"
      PFILE="$MODDIR/presets/clean.txt"
      ;;
  esac

  if [ ! -f "$PFILE" ] || [ ! -f "$MODDIR/s12peq.dex" ]; then
    log_msg "ОШИБКА: отсутствует пресет ($PFILE) или DEX ($MODDIR/s12peq.dex)"
    set_peq_state "failed_preset"
    return 1
  fi

  peq_stop
  : > "$RUN/peq.log"
  ANDROID_ROOT=/system ANDROID_DATA=/data CLASSPATH="$MODDIR/s12peq.dex" \
    /system/bin/app_process64 /system/bin S12Peq "$PFILE" 0 </dev/null >"$RUN/peq.log" 2>&1 &
  NEW_PID=$!
  NEW_ST="$(get_proc_starttime "$NEW_PID" || true)"
  atomic_write "$RUN/peq.pid" "$NEW_PID"
  atomic_write "$RUN/peq.starttime" "${NEW_ST:-0}"

  # Ждём подтверждения S12PEQ_OK (до 3с) или раннего завершения с кодом ошибки
  READY=0
  TRY_W=0
  while [ "$TRY_W" -lt 3 ]; do
    if ! kill -0 "$NEW_PID" 2>/dev/null; then
      wait "$NEW_PID" 2>/dev/null
      EXIT_RC=$?
      rm -f "$RUN/peq.pid" "$RUN/peq.starttime"
      ERR_LINE="$(head -n 1 "$RUN/peq.log" 2>/dev/null || true)"
      log_msg "PEQ завершился при старте (код=$EXIT_RC): $ERR_LINE"
      if [ "$EXIT_RC" -eq 3 ]; then
        set_peq_state "failed_preset"
      else
        schedule_peq_backoff
      fi
      return 1
    fi
    if grep -q "S12PEQ_OK" "$RUN/peq.log" 2>/dev/null; then
      READY=1
      break
    fi
    sleep 1
    TRY_W=$((TRY_W + 1))
  done

  if [ "$READY" -eq 1 ] && peq_is_running; then
    reset_peq_backoff
    atomic_write "$RUN/peq.active_profile" "$PROF"
    set_peq_state "running"
    log_msg "PEQ запущен (профиль=$PROF, pid=$NEW_PID): $(head -n 1 "$RUN/peq.log")"
    return 0
  fi

  log_msg "ОШИБКА: таймаут подтверждения запуска S12Peq (лог: $(head -n 1 "$RUN/peq.log" 2>/dev/null))"
  peq_stop
  schedule_peq_backoff
  return 1
}

# --- Основной цикл ---
DAC_ACTIVE=-1
TICK=0
CUR_ROUTE="none"
atomic_write "$RUN/dac.state" "disconnected"
atomic_write "$RUN/route.state" "none"
set_peq_state "stopped"

while true; do
  # 1. Мгновенная реакция на disable / remove / watchdog
  if [ -f "$MODDIR/disable" ] || [ -f "$MODDIR/remove" ] || [ -f "$STATE/watchdog_tripped" ]; then
    log_msg "Обнаружено отключение/удаление модуля. Останавливаю PEQ и возвращаю настройки."
    peq_stop
    restore_usb_power
    restore_orig_settings
    set_peq_state "disabled"
    rm -f "$RUN/reload.req"
    exit 0
  fi

  # 2. Непрерывный контроль audioserver (каждые ~3-4с)
  if [ "$((TICK % 3))" -eq 0 ]; then
    CUR_AS_PID="$(get_as_pid || true)"
    if [ -z "$CUR_AS_PID" ]; then
      sleep 3
      CUR_AS_PID="$(get_as_pid || true)"
    fi
    if [ -z "$CUR_AS_PID" ]; then
      trigger_watchdog_rollback "audioserver перестал отвечать в процессе работы"
    elif [ "$CUR_AS_PID" != "$LAST_AS_PID" ]; then
      NOW_TS="$(date +%s)"
      if [ "$((NOW_TS - CRASH_WIN_START))" -gt 180 ]; then
        CRASH_CNT=1
        CRASH_WIN_START="$NOW_TS"
      else
        CRASH_CNT=$((CRASH_CNT + 1))
      fi
      log_msg "ПРЕДУПРЕЖДЕНИЕ: перезапуск audioserver ($LAST_AS_PID -> $CUR_AS_PID), сбой #$CRASH_CNT за 180с"
      LAST_AS_PID="$CUR_AS_PID"
      peq_stop
      reset_peq_backoff
      if [ "$CRASH_CNT" -ge 3 ]; then
        trigger_watchdog_rollback "циклические падения audioserver ($CRASH_CNT раза за 180с)"
      fi
    fi
  fi

  # 3. Мониторинг ЦАПа DT01 PRO и активного маршрута
  DAC_PATH="$(find_dac_sysfs || true)"
  if [ -n "$DAC_PATH" ]; then
    if [ "$DAC_ACTIVE" -ne 1 ]; then
      apply_dac_profile "$DAC_PATH"
      DAC_ACTIVE=1
      atomic_write "$RUN/dac.state" "connected"
      reset_peq_backoff
      TICK=0
    fi

    # Запрос на смену профиля от CLI или Action
    if [ -f "$RUN/reload.req" ]; then
      rm -f "$RUN/reload.req"
      reset_peq_backoff
      peq_stop
      set_peq_state "reloading"
      TICK=0
    fi

    # Проверка маршрута звука каждые 3с (и сразу при подключении/смене профиля)
    if [ "$((TICK % 3))" -eq 0 ]; then
      NEW_ROUTE="$(detect_audio_route || echo "unknown")"
      if [ "$NEW_ROUTE" != "unknown" ]; then
        if [ "$NEW_ROUTE" != "$CUR_ROUTE" ]; then
          log_msg "Маршрут звука: $CUR_ROUTE -> $NEW_ROUTE"
          CUR_ROUTE="$NEW_ROUTE"
          atomic_write "$RUN/route.state" "$CUR_ROUTE"
          [ "$CUR_ROUTE" = "usb" ] && reset_peq_backoff
        fi
      fi
    fi

    WANT_PROF="$(cat "$STATE/eq_profile" 2>/dev/null || echo clean)"
    if [ "$WANT_PROF" = "off" ]; then
      if peq_is_running || [ "$PEQ_STATE" != "off" ]; then
        peq_stop
        set_peq_state "off"
      fi
    elif [ "$CUR_ROUTE" != "usb" ]; then
      if peq_is_running || [ "$PEQ_STATE" != "paused_route" ]; then
        peq_stop
        set_peq_state "paused_route"
      fi
    else
      if ! peq_is_running; then
        if [ "$PEQ_STATE" != "failed" ] && [ "$PEQ_STATE" != "failed_preset" ]; then
          NOW_TS="$(date +%s)"
          if [ "$NOW_TS" -ge "$PEQ_NEXT_TRY" ]; then
            start_peq_owned || true
          fi
        fi
      fi
    fi

    TICK=$((TICK + 1))
    sleep 1
  else
    if [ "$DAC_ACTIVE" -eq 1 ]; then
      log_msg "DT01 PRO отключён. Остановка PEQ и восстановление исходных настроек."
      peq_stop
      restore_usb_power
      restore_orig_settings
      CACHED_DAC=""
      reset_peq_backoff
    fi
    if [ "$DAC_ACTIVE" -ne 0 ]; then
      # При старте без ЦАПа (-1 -> 0) системные настройки НЕ трогаем
      DAC_ACTIVE=0
      CUR_ROUTE="none"
      atomic_write "$RUN/dac.state" "disconnected"
      atomic_write "$RUN/route.state" "none"
      set_peq_state "stopped"
    fi
    if [ -f "$RUN/reload.req" ]; then
      rm -f "$RUN/reload.req"
    fi
    TICK=$((TICK + 3))
    sleep 4
  fi
done
