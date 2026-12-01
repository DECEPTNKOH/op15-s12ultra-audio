#!/system/bin/sh
MODDIR="${0%/*}"
. "$MODDIR/common.sh"

mkdir -p "$STATE" "$RUN"
: > "$LOG"
log_msg "=== Старт post-fs-data ($(get_mod_version)) ==="

if [ -f "$STATE/watchdog_tripped" ]; then
  log_msg "Пропуск монтирования ODM: ранее сработал Watchdog"
  exit 0
fi

NEED_GEN=0
if [ ! -f "$DST_FX" ] || [ ! -f "$DST_POL" ] || [ ! -f "$DST_VOL" ]; then
  NEED_GEN=1
elif [ -f "$STATE/stock.sha256" ]; then
  if ! sha256sum -c "$STATE/stock.sha256" >/dev/null 2>&1; then
    NEED_GEN=1
  fi
else
  NEED_GEN=1
fi

if [ "$NEED_GEN" = "1" ]; then
  log_msg "Генерация ODM-оверлеев из актуальной прошивки..."
  if ! generate_overlays; then
    log_msg "ОТКАТ: генерация оверлеев не прошла валидацию, система запускается на стоке"
    exit 0
  fi
fi

# Транзакционное монтирование: либо все 3 файла, либо ни одного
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
  log_msg "ОТКАТ: частичное монтирование отменено, размонтирую все оверлеи"
  unmount_all_overlays || true
fi
