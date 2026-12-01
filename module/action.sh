#!/system/bin/sh
. /data/adb/modules/op15_s12ultra_dt01pro/common.sh

CUR="$(cat "$STATE/eq_profile" 2>/dev/null || echo clean)"
if [ "$CUR" = "off" ]; then
  NEXT="clean"
else
  NEXT="off"
fi

echo "$NEXT" > "$STATE/eq_profile"
echo "=== OP15 Чистый USB-звук (v3.0) ==="
echo "Профиль PEQ: $CUR -> $NEXT"

if awk '/DT01 PRO/{found=1} END{exit !found}' /proc/asound/cards 2>/dev/null; then
  peq_start
  if [ "$NEXT" = "off" ]; then
    echo "Статус: встроенный PEQ выключен (чистый 96 кГц / 24 бит без коррекции)"
  else
    echo "Статус: $(head -n 1 "$STATE/peq.log" 2>/dev/null)"
  fi
else
  peq_stop
  echo "ЦАП DT01 PRO не подключён — профиль '$NEXT' применится при подключении."
fi
