#!/system/bin/sh
MODDIR="${0%/*}"
. "$MODDIR/common.sh"

mkdir -p "$STATE" "$RUN"
rm -f "$RUN/overlays.ready"
# Сохраняем прошлый журнал (включая причину Watchdog) перед новой загрузкой
if [ -s "$LOG" ]; then
  mv "$LOG" "${LOG}.prev" 2>/dev/null || true
fi
log_msg "=== Старт post-fs-data ($(get_mod_version), code $(get_mod_version_code)) ==="

if [ -f "$STATE/watchdog_tripped" ]; then
  log_msg "Пропуск монтирования ODM: ранее сработал Watchdog"
  atomic_write "$RUN/overlays.state" "watchdog_skipped"
  exit 0
fi

CUR_SIG="$(compute_build_sig)"
OLD_SIG="$(cat "$STATE/build.sig" 2>/dev/null || true)"

NEED_GEN=0
if [ ! -f "$DST_FX" ] || [ ! -f "$DST_POL" ] || [ ! -f "$DST_VOL" ] || [ "$CUR_SIG" != "$OLD_SIG" ]; then
  NEED_GEN=1
fi

if [ "$NEED_GEN" = "0" ]; then
  CUR_PATCH_SIG="$(sha256sum "$DST_FX" "$DST_POL" "$DST_VOL" 2>/dev/null || true)"
  OLD_PATCH_SIG="$(cat "$STATE/patched.sha256" 2>/dev/null || true)"
  if [ -z "$OLD_PATCH_SIG" ]; then
    NEED_GEN=1
  elif [ "$CUR_PATCH_SIG" != "$OLD_PATCH_SIG" ]; then
    log_msg "ПРЕДУПРЕЖДЕНИЕ: кэш оверлеев повреждён (patched.sha256 не совпал) — перегенерация"
    NEED_GEN=1
  fi
fi

if [ "$NEED_GEN" = "1" ]; then
  log_msg "Генерация ODM-оверлеев (v$PATCHER_VER) из актуальной прошивки..."
  if ! generate_overlays; then
    log_msg "ОТКАТ: генерация оверлеев не прошла валидацию, система запускается на стоке"
    atomic_write "$RUN/overlays.state" "gen_failed"
    exit 0
  fi
fi

MOUNT_ERR=0
if bind_one "$SRC_FX" "$DST_FX"; then
  log_msg "Смонтирован $SRC_FX"
else
  log_msg "ОШИБКА монтирования $SRC_FX"
  MOUNT_ERR=1
fi

if [ "$MOUNT_ERR" -eq 0 ]; then
  if bind_one "$SRC_POL" "$DST_POL"; then
    log_msg "Смонтирован $SRC_POL"
  else
    log_msg "ОШИБКА монтирования $SRC_POL"
    MOUNT_ERR=1
  fi
fi

if [ "$MOUNT_ERR" -eq 0 ]; then
  if bind_one "$SRC_VOL" "$DST_VOL"; then
    log_msg "Смонтирован $SRC_VOL"
  else
    log_msg "ОШИБКА монтирования $SRC_VOL"
    MOUNT_ERR=1
  fi
fi

if [ "$MOUNT_ERR" -ne 0 ]; then
  log_msg "ОТКАТ: частичное монтирование отменено, размонтирую все собственные оверлеи"
  if unmount_all_overlays; then
    atomic_write "$RUN/overlays.state" "mount_rolled_back"
  else
    atomic_write "$RUN/overlays.state" "rollback_failed"
  fi
  exit 0
fi

atomic_write "$RUN/overlays.ready" "1"
atomic_write "$RUN/overlays.state" "ready"
log_msg "Все 3 ODM-оверлея готовы (overlays.ready=1)"
