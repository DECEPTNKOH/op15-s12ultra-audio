#!/system/bin/sh
MODDIR="${0%/*}"
. "$MODDIR/common.sh"

mkdir -p "$STATE"
: > "$LOG"
log_msg "=== Старт post-fs-data (v3.0) ==="

if [ -f "$STATE/watchdog_tripped" ]; then
  log_msg "Пропуск монтирования ODM: сработал Watchdog"
  exit 0
fi

NEED_GEN=0
[ ! -f "$DST_FX" ] || [ ! -f "$DST_POL" ] || [ ! -f "$DST_VOL" ] && NEED_GEN=1
if [ -f "$STATE/stock.sha256" ]; then
  sha256sum -c "$STATE/stock.sha256" >/dev/null 2>&1 || NEED_GEN=1
else
  NEED_GEN=1
fi

if [ "$NEED_GEN" = "1" ]; then
  log_msg "Генерация ODM-оверлеев из актуальной прошивки..."
    generate_overlays || { log_msg "Сбой генерации, монтирование отменено"; exit 0; }
fi

bind_one "$SRC_FX" "$DST_FX" && log_msg "Смонтирован $SRC_FX" || log_msg "СБОЙ монтирования $SRC_FX"
bind_one "$SRC_POL" "$DST_POL" && log_msg "Смонтирован $SRC_POL" || log_msg "СБОЙ монтирования $SRC_POL"
bind_one "$SRC_VOL" "$DST_VOL" && log_msg "Смонтирован $SRC_VOL" || log_msg "СБОЙ монтирования $SRC_VOL"
