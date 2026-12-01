#!/system/bin/sh
MODDIR="${0%/*}"
. "$MODDIR/common.sh"

mkdir -p "$STATE" "$RUN"

LOCK_DIR="$RUN/service.lock"
acquire_service_lock() {
  if mkdir "$LOCK_DIR" 2>/dev/null; then
    printf '%s\n' "$$" > "$LOCK_DIR/pid"
    return 0
  fi
  OLD_LOCK_PID="$(cat "$LOCK_DIR/pid" 2>/dev/null || true)"
  if [ -n "$OLD_LOCK_PID" ] && [ -d "/proc/$OLD_LOCK_PID" ] \
     && tr '\0' ' ' < "/proc/$OLD_LOCK_PID/cmdline" 2>/dev/null | grep -q "service.sh"; then
    log_msg "Дубликат service.sh обнаружен (активен pid=$OLD_LOCK_PID) — выход"
    return 1
  fi
  rm -rf "$LOCK_DIR"
  mkdir "$LOCK_DIR" 2>/dev/null || return 1
  printf '%s\n' "$$" > "$LOCK_DIR/pid"
  return 0
}
acquire_service_lock || exit 0
trap 'rm -rf "$LOCK_DIR"' EXIT INT TERM

CACHED_DAC=""
DAC_PATH=""

# Без зависимости от awk
get_as_pid() {
  PIDS="$(pidof audioserver 2>/dev/null || true)"
  # shellcheck disable=SC2086
  set -- $PIDS
  [ -n "${1:-}" ] && printf '%s\n' "$1"
}

check_audioserver_health() {
  AS_ST="$(getprop init.svc.audioserver)"
  AS_P="$(get_as_pid || true)"
  [ "$AS_ST" = "running" ] && [ -n "$AS_P" ] || return 1
  # Успешный непустой ответ dumpsys подтверждает живость Binder (не зависит от формата текста)
  run_timeout 5 /system/bin/dumpsys media.audio_flinger > "$RUN/.wd_af" 2>/dev/null || return 1
  [ -s "$RUN/.wd_af" ]
}

restore_usb_power() {
  if [ -n "$CACHED_DAC" ] && [ -f "$RUN/usb_power_orig" ] && [ -w "$CACHED_DAC/power/control" ]; then
    ORIG_PWR="$(cat "$RUN/usb_power_orig" 2>/dev/null || true)"
    if [ -n "$ORIG_PWR" ]; then
      echo "$ORIG_PWR" > "$CACHED_DAC/power/control" 2>/dev/null || true
    fi
  fi
  rm -f "$RUN/usb_power_orig"
}

trigger_watchdog_rollback() {
  REASON="$1"
  log_msg "WATCHDOG АВАРИЙНЫЙ ОТКАТ: $REASON"
  touch "$STATE/watchdog_tripped" "$MODDIR/disable"
  rm -f "$RUN/overlays.ready"
  atomic_write "$RUN/peq.state" "watchdog_tripped"
  peq_stop
  restore_usb_power
  restore_orig_settings || true
  if unmount_all_overlays; then
    atomic_write "$RUN/overlays.state" "partial_rollback_reboot_required"
    log_msg "WATCHDOG: оверлеи размонтированы (полный сброс system.prop после перезагрузки)"
  else
    atomic_write "$RUN/overlays.state" "rollback_failed"
    log_msg "WATCHDOG: rollback_failed — часть оверлеев снимется после перезагрузки"
  fi
  killall audioserver 2>/dev/null || true
  exit 1
}

find_dac_sysfs() {
  DAC_PATH=""
  if [ -n "$CACHED_DAC" ] \
     && [ "$(cat "$CACHED_DAC/idVendor" 2>/dev/null)" = "$TARGET_VID" ] \
     && [ "$(cat "$CACHED_DAC/idProduct" 2>/dev/null)" = "$TARGET_PID" ]; then
    DAC_PATH="$CACHED_DAC"
    return 0
  fi
  CACHED_DAC=""
  for d in /sys/bus/usb/devices/*; do
    [ -f "$d/idVendor" ] && [ -f "$d/idProduct" ] || continue
    if [ "$(cat "$d/idVendor" 2>/dev/null)" = "$TARGET_VID" ] && [ "$(cat "$d/idProduct" 2>/dev/null)" = "$TARGET_PID" ]; then
      CACHED_DAC="$d"
      DAC_PATH="$d"
      return 0
    fi
  done
  return 1
}

# Возвращает 2 при реальном сбое Binder/таймауте dumpsys, 0 при успешном ответе (даже если формат=unknown)
detect_audio_route() {
  if ! run_timeout 4 /system/bin/dumpsys media.audio_flinger > "$RUN/.route_af" 2>/dev/null || [ ! -s "$RUN/.route_af" ]; then
    return 2
  fi
  ROUTE_OUT="$(detect_audio_route_from_file "$RUN/.route_af" 2>/dev/null || echo "unknown")"
  printf '%s\n' "$ROUTE_OUT"
  return 0
}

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
    log_msg "ПРЕДУПРЕЖДЕНИЕ: таймаут ожидания boot_completed (120с), перехожу к проверке audioserver"
    break
  fi
  sleep 2
  BOOT_WAIT=$((BOOT_WAIT + 2))
done

if [ -d /data/adb/ksu/bin ]; then
  ln -sf "$MODDIR/bin/s12audio" /data/adb/ksu/bin/s12audio 2>/dev/null || true
fi

if [ -f "$STATE/settings_tx.pending" ] && ! find_dac_sysfs; then
  log_msg "Обнаружена незавершённая транзакция настроек с прошлого запуска — восстанавливаю"
  restore_orig_settings || true
fi

if [ ! -f "$RUN/overlays.ready" ]; then
  log_msg "ОСТАНОВКА: отсутствует overlays.ready ($(cat "$RUN/overlays.state" 2>/dev/null || echo none)). Профиль USB и PEQ не активированы."
  atomic_write "$RUN/peq.state" "blocked_no_overlays"
  exit 0
fi

sleep 12
if ! check_audioserver_health; then
  trigger_watchdog_rollback "audioserver не прошёл стартовую проверку (статус=$(getprop init.svc.audioserver))"
fi

LAST_AS_PID="$(get_as_pid || true)"
CRASH_CNT=0
CRASH_WIN_START="$(get_uptime_sec)"
BINDER_FAILS=0
log_msg "Watchdog ОК: audioserver активен (pid=$LAST_AS_PID)"

apply_dac_profile() {
  DEV_PATH="$1"
  log_msg "Подключён DT01 PRO ($DEV_PATH). Применяю USB-профиль."

  if ! begin_dac_settings_tx; then
    log_msg "ПРЕДУПРЕЖДЕНИЕ: транзакция USB-флагов Oplus не выполнена"
  fi

  if [ -r "$DEV_PATH/power/control" ] && [ -w "$DEV_PATH/power/control" ]; then
    cat "$DEV_PATH/power/control" > "$RUN/usb_power_orig" 2>/dev/null || true
    echo "on" > "$DEV_PATH/power/control" 2>/dev/null || true
  fi

  atomic_write "$RUN/mixer.state" "pending"
  MIX_TRY=0
  MIX_OK=0
  while [ "$MIX_TRY" -lt 5 ]; do
    CARD_ID="$(find_usb_card || true)"
    if [ -n "$CARD_ID" ] && command -v tinymix >/dev/null 2>&1; then
      if tinymix -D "$CARD_ID" "PCM Playback Switch" 1 >/dev/null 2>&1 \
         && tinymix -D "$CARD_ID" "PCM Playback Volume" 148 148 >/dev/null 2>&1; then
        READBACK="$(tinymix -D "$CARD_ID" "PCM Playback Volume" 2>/dev/null || true)"
        if verify_mixer_148 "$READBACK"; then
          MIX_OK=1
          atomic_write "$RUN/mixer.state" "148/148"
          log_msg "Микшер CX31993 (card$CARD_ID) подтверждён по обоим каналам: $READBACK"
          break
        fi
        log_msg "Попытка #$((MIX_TRY + 1)): микшер card$CARD_ID вернул '$READBACK'"
      fi
    fi
    MIX_TRY=$((MIX_TRY + 1))
    sleep 1
  done

  if [ "$MIX_OK" -ne 1 ]; then
    atomic_write "$RUN/mixer.state" "unverified"
    log_msg "ПРЕДУПРЕЖДЕНИЕ: не удалось подтвердить 148/148 на CX31993 за 5 попыток"
  fi
}

PEQ_FAILS=0
PEQ_NEXT_TRY=0
PEQ_STARTED_AT=0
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
      log_msg "PEQ переведён в состояние failed после 6 неудач подряд"
      return 0
      ;;
  esac
  PEQ_NEXT_TRY=$(( $(get_uptime_sec) + DELAY ))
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

  if [ ! -f "$MODDIR/s12peq.dex" ]; then
    log_msg "ОШИБКА: отсутствует $MODDIR/s12peq.dex"
    set_peq_state "failed_dex"
    return 1
  fi
  if [ ! -f "$PFILE" ]; then
    log_msg "ОШИБКА: отсутствует файл пресета $PFILE"
    set_peq_state "failed_preset"
    return 1
  fi

  peq_stop
  : > "$RUN/peq.log"
  ANDROID_ROOT=/system ANDROID_DATA=/data CLASSPATH="$MODDIR/s12peq.dex" \
    /system/bin/app_process64 /system/bin S12Peq "$PFILE" 0 </dev/null >"$RUN/peq.log" 2>&1 &
  NEW_PID=$!
  NEW_ST="$(get_proc_starttime "$NEW_PID" || true)"
  if [ -n "$NEW_ST" ]; then
    atomic_write "$RUN/peq.pid" "$NEW_PID"
    atomic_write "$RUN/peq.starttime" "$NEW_ST"
  fi

  READY=0
  TRY_W=0
  while [ "$TRY_W" -lt 8 ]; do
    if ! kill -0 "$NEW_PID" 2>/dev/null; then
      EXIT_RC=0
      wait "$NEW_PID" 2>/dev/null || EXIT_RC=$?
      rm -f "$RUN/peq.pid" "$RUN/peq.starttime"
      ERR_MSG="$(tr '\n' ' ' < "$RUN/peq.log" 2>/dev/null | cut -c1-350)"
      log_msg "PEQ завершился при старте (код=$EXIT_RC): ${ERR_MSG:-пустой лог}"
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

  if [ "$READY" -eq 1 ] && [ ! -f "$RUN/peq.starttime" ]; then
    NEW_ST="$(get_proc_starttime "$NEW_PID" || true)"
    if [ -n "$NEW_ST" ]; then
      atomic_write "$RUN/peq.pid" "$NEW_PID"
      atomic_write "$RUN/peq.starttime" "$NEW_ST"
    fi
  fi

  if [ "$READY" -eq 1 ] && peq_is_running; then
    PEQ_STARTED_AT="$(get_uptime_sec)"
    atomic_write "$RUN/peq.active_profile" "$PROF"
    set_peq_state "running"
    log_msg "PEQ запущен (профиль=$PROF, pid=$NEW_PID): $(head -n 1 "$RUN/peq.log")"
    return 0
  fi

  ERR_MSG="$(tr '\n' ' ' < "$RUN/peq.log" 2>/dev/null | cut -c1-350)"
  log_msg "ОШИБКА: таймаут ожидания S12PEQ_OK (8с). Лог: ${ERR_MSG:-пустой}"
  peq_stop
  schedule_peq_backoff
  return 1
}

DAC_ACTIVE=-1
TICK=0
IDLE_TICKS=0
CUR_ROUTE="none"
atomic_write "$RUN/dac.state" "disconnected"
atomic_write "$RUN/route.state" "none"
atomic_write "$RUN/mixer.state" "disconnected"
set_peq_state "stopped"

while true; do
  if [ -f "$MODDIR/disable" ] || [ -f "$MODDIR/remove" ] || [ -f "$STATE/watchdog_tripped" ]; then
    log_msg "Обнаружено отключение/удаление модуля. Останавливаю PEQ и возвращаю настройки."
    peq_stop
    restore_usb_power
    restore_orig_settings || true
    set_peq_state "disabled"
    rm -f "$RUN/reload.req"
    exit 0
  fi

  CUR_AS_PID="$(get_as_pid || true)"
  if [ -z "$CUR_AS_PID" ]; then
    sleep 3
    CUR_AS_PID="$(get_as_pid || true)"
  fi
  if [ -z "$CUR_AS_PID" ]; then
    trigger_watchdog_rollback "audioserver исчез из списка процессов"
  elif [ "$CUR_AS_PID" != "$LAST_AS_PID" ]; then
    NOW_UP="$(get_uptime_sec)"
    if [ "$((NOW_UP - CRASH_WIN_START))" -gt 180 ]; then
      CRASH_CNT=1
      CRASH_WIN_START="$NOW_UP"
    else
      CRASH_CNT=$((CRASH_CNT + 1))
    fi
    log_msg "ПРЕДУПРЕЖДЕНИЕ: перезапуск audioserver ($LAST_AS_PID -> $CUR_AS_PID), сбой #$CRASH_CNT за 180с"
    LAST_AS_PID="$CUR_AS_PID"
    BINDER_FAILS=0
    peq_stop
    set_peq_state "reloading"
    reset_peq_backoff
    if [ "$CRASH_CNT" -ge 3 ]; then
      trigger_watchdog_rollback "циклические падения audioserver ($CRASH_CNT раза за 180с)"
    fi
  fi

  if find_dac_sysfs; then
    IDLE_TICKS=0
    if [ "$DAC_ACTIVE" -ne 1 ]; then
      apply_dac_profile "$DAC_PATH"
      DAC_ACTIVE=1
      atomic_write "$RUN/dac.state" "connected"
      reset_peq_backoff
      TICK=0
    fi

    if [ -f "$RUN/reload.req" ]; then
      rm -f "$RUN/reload.req"
      reset_peq_backoff
      peq_stop
      set_peq_state "reloading"
      TICK=0
    fi

    WANT_PROF="$(cat "$STATE/eq_profile" 2>/dev/null || echo clean)"
    POLL_MOD=2
    [ "$WANT_PROF" = "off" ] && POLL_MOD=10
    if [ "$((TICK % POLL_MOD))" -eq 0 ]; then
      if NEW_ROUTE="$(detect_audio_route)"; then
        BINDER_FAILS=0
      else
        NEW_ROUTE="unknown"
        BINDER_FAILS=$((BINDER_FAILS + 1))
        log_msg "ПРЕДУПРЕЖДЕНИЕ: сбой опроса AudioFlinger Binder (#$BINDER_FAILS/3)"
        if [ "$BINDER_FAILS" -ge 3 ]; then
          trigger_watchdog_rollback "AudioFlinger (Binder) не отвечает 3 раза подряд"
        fi
      fi

      if [ "$NEW_ROUTE" != "$CUR_ROUTE" ]; then
        log_msg "Маршрут звука: $CUR_ROUTE -> $NEW_ROUTE"
        CUR_ROUTE="$NEW_ROUTE"
        atomic_write "$RUN/route.state" "$CUR_ROUTE"
        if [ "$CUR_ROUTE" = "usb" ] || [ "$CUR_ROUTE" = "idle" ]; then
          reset_peq_backoff
        fi
      fi
    fi
    if [ "$WANT_PROF" = "off" ]; then
      if peq_is_running || [ "$PEQ_STATE" != "off" ]; then
        peq_stop
        set_peq_state "off"
      fi
    elif [ "$CUR_ROUTE" != "usb" ] && [ "$CUR_ROUTE" != "idle" ]; then
      if peq_is_running || [ "$PEQ_STATE" != "paused_route" ]; then
        peq_stop
        set_peq_state "paused_route"
      fi
    else
      if peq_is_running; then
        if [ "$PEQ_FAILS" -gt 0 ]; then
          NOW_UP="$(get_uptime_sec)"
          if [ "$((NOW_UP - PEQ_STARTED_AT))" -ge 30 ]; then
            reset_peq_backoff
            log_msg "PEQ стабилен более 30с — счётчик повторов сброшен"
          fi
        fi
      else
        if [ "$PEQ_STATE" = "running" ]; then
          ERR_TAIL="$(tail -n 1 "$RUN/peq.log" 2>/dev/null || true)"
          log_msg "ПРЕДУПРЕЖДЕНИЕ: S12Peq завершился после запуска (${ERR_TAIL:-нет вывода})"
          rm -f "$RUN/peq.pid" "$RUN/peq.starttime"
          schedule_peq_backoff
        fi
        if [ "$PEQ_STATE" != "failed" ] && [ "$PEQ_STATE" != "failed_preset" ] && [ "$PEQ_STATE" != "failed_dex" ]; then
          NOW_UP="$(get_uptime_sec)"
          if [ "$NOW_UP" -ge "$PEQ_NEXT_TRY" ]; then
            start_peq_owned || true
          fi
        fi
      fi
    fi

    TICK=$((TICK + 1))
    sleep 2
  else
    if [ "$DAC_ACTIVE" -eq 1 ]; then
      log_msg "DT01 PRO отключён. Остановка PEQ и восстановление исходных настроек."
      peq_stop
      restore_usb_power
      restore_orig_settings || true
      CACHED_DAC=""
      DAC_PATH=""
      reset_peq_backoff
    fi
    if [ "$DAC_ACTIVE" -ne 0 ]; then
      DAC_ACTIVE=0
      CUR_ROUTE="none"
      atomic_write "$RUN/dac.state" "disconnected"
      atomic_write "$RUN/route.state" "none"
      atomic_write "$RUN/mixer.state" "disconnected"
      set_peq_state "stopped"
    fi
    if [ -f "$RUN/reload.req" ]; then
      rm -f "$RUN/reload.req"
    fi
    if [ -f "$STATE/settings_tx.pending" ]; then
      restore_orig_settings || true
    fi
    IDLE_TICKS=$((IDLE_TICKS + 1))
    if [ "$((IDLE_TICKS % 20))" -eq 0 ]; then
      if check_audioserver_health; then
        BINDER_FAILS=0
      else
        BINDER_FAILS=$((BINDER_FAILS + 1))
        log_msg "ПРЕДУПРЕЖДЕНИЕ: audioserver не ответил на фоновой проверке (#$BINDER_FAILS/3)"
        if [ "$BINDER_FAILS" -ge 3 ]; then
          trigger_watchdog_rollback "audioserver завис в фоновом режиме (Binder не отвечает)"
        fi
      fi
    fi
    sleep 6
  fi
done
