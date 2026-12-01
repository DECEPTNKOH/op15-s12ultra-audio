#!/system/bin/sh
. /data/adb/modules/op15_s12ultra_dt01pro/common.sh

CUR="$(cat "$STATE/eq_profile" 2>/dev/null || echo clean)"
if [ "$CUR" = "off" ]; then
  PREV="$(cat "$STATE/eq_profile.prev" 2>/dev/null || echo clean)"
  case "$PREV" in
    clean|custom) NEXT="$PREV" ;;
    *) NEXT="clean" ;;
  esac
else
  atomic_write "$STATE/eq_profile.prev" "$CUR"
  NEXT="off"
fi

atomic_write "$STATE/eq_profile" "$NEXT"
mkdir -p "$RUN"
touch "$RUN/reload.req"

echo "=== OP15 Чистый USB-звук ($(get_mod_version)) ==="
echo "Запрос переключения PEQ: $CUR -> $NEXT"

if [ "$(cat "$RUN/dac.state" 2>/dev/null)" = "connected" ]; then
  W=0
  while [ -f "$RUN/reload.req" ] && [ "$W" -lt 5 ]; do
    sleep 1
    W=$((W + 1))
  done
  sleep 1
  ST="$(cat "$RUN/peq.state" 2>/dev/null || echo unknown)"
  echo "Состояние PEQ: $ST"
  if [ "$ST" = "running" ]; then
    echo "Детали: $(head -n 1 "$RUN/peq.log" 2>/dev/null)"
  elif [ "$ST" = "paused_route" ]; then
    echo "Примечание: активен не USB-маршрут ($(cat "$RUN/route.state" 2>/dev/null)), PEQ на паузе."
  fi
else
  echo "ЦАП DT01 PRO не подключён — профиль '$NEXT' применится при подключении."
fi
