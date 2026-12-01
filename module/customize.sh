#!/system/bin/sh
# shellcheck disable=SC2034
SKIPUNZIP=0

MOD_VER="$(grep '^version=' "$MODPATH/module.prop" 2>/dev/null | cut -d= -f2)"

ui_print "=============================================="
ui_print "  OP15 Чистый USB-звук (S12 Ultra / DT01 PRO) "
ui_print "  Версия: ${MOD_VER:-v3.3}                    "
ui_print "=============================================="

MODEL="$(getprop ro.product.model)"
DEVICE="$(getprop ro.product.device)"
SDK="$(getprop ro.build.version.sdk)"
ANDROID_VER="$(getprop ro.build.version.release)"
ui_print "- Устройство: ${MODEL:-неизвестно} / ${DEVICE:-?} (Android ${ANDROID_VER:-?}, SDK ${SDK:-?})"

STATE="/data/adb/s12audio"

if [ ! -f "$MODPATH/s12peq.dex" ]; then
  abort "! Ошибка: в архиве отсутствует s12peq.dex. Используйте готовый релиз из GitHub Actions."
fi

if [ ! -x /data/adb/ksu/bin/busybox ] && ! command -v awk >/dev/null 2>&1; then
  abort "! Ошибка: не найден awk (требуется busybox KernelSU или системный awk)."
fi

if [ "$MODEL" != "CPH2747" ] && [ ! -f "$STATE/force_install" ]; then
  abort "! Ошибка: модуль предназначен строго для OnePlus 15 (CPH2747). Для принудительной установки выполните: mkdir -p $STATE && touch $STATE/force_install"
fi

REQ_FX="/odm/etc/audio_effects_config.xml"
REQ_POL="/odm/etc/audio/audio_module_config_primary.xml"
REQ_VOL="/odm/etc/audio/default_volume_tables.xml"

for f in "$REQ_FX" "$REQ_POL" "$REQ_VOL"; do
  if [ ! -f "$f" ]; then
    abort "! Ошибка: отсутствует обязательный файл прошивки: $f"
  fi
done

if grep -Fq " $REQ_FX " /proc/mounts 2>/dev/null; then
  ui_print "- Обнаружен активный оверлей audio_effects_config.xml (обновление поверх модуля)"
  if ! grep -q '</audio_effects_conf>' "$REQ_FX"; then
    abort "! Ошибка: смонтированный $REQ_FX повреждён"
  fi
elif ! grep -Eq 'oplus_audiox_sw|oplusaudiox' "$REQ_FX"; then
  abort "! Ошибка: в $REQ_FX не найдена секция Oplus AudioX — структура прошивки отличается"
fi

if ! grep -q 'name="deep_buffer_out"' "$REQ_POL" || ! grep -q 'tagName="usb_headset"' "$REQ_POL"; then
  abort "! Ошибка: в $REQ_POL не найдены порты deep_buffer_out / usb_headset"
fi
if ! grep -q 'DEFAULT_MEDIA_VOLUME_CURVE_USB_HEADSET' "$REQ_VOL"; then
  abort "! Ошибка: в $REQ_VOL не найдена кривая громкости DEFAULT_MEDIA_VOLUME_CURVE_USB_HEADSET"
fi
ui_print "- Проверка совместимости /odm пройдена (3/3 XML)"

mkdir -p "$STATE"
[ -f "$STATE/eq_profile" ] || echo "clean" > "$STATE/eq_profile"
if [ ! -f /sdcard/S12_Ultra_Custom_PEQ.txt ]; then
  cp "$MODPATH/presets/clean.txt" /sdcard/S12_Ultra_Custom_PEQ.txt 2>/dev/null || true
fi

rm -rf "$STATE/patched" "$STATE/build.sig" "$STATE/stock.sha256" "$STATE/watchdog_tripped"

chmod 0755 \
  "$MODPATH/common.sh" \
  "$MODPATH/post-fs-data.sh" \
  "$MODPATH/service.sh" \
  "$MODPATH/action.sh" \
  "$MODPATH/uninstall.sh" \
  "$MODPATH/bin/s12audio"
chmod 0644 \
  "$MODPATH/module.prop" \
  "$MODPATH/system.prop" \
  "$MODPATH/s12peq.dex" \
  "$MODPATH/presets/clean.txt"

if [ -d /data/adb/ksu/bin ]; then
  ln -sf /data/adb/modules/op15_s12ultra_dt01pro/bin/s12audio /data/adb/ksu/bin/s12audio
  ui_print "- Утилита s12audio подключена в /data/adb/ksu/bin/s12audio"
fi

TERMUX_DIR="/data/data/com.termux/files/usr/bin"
TERMUX_BIN="$TERMUX_DIR/s12audio"
if [ -d "$TERMUX_DIR" ]; then
  cat <<'TEOF' > "$TERMUX_BIN"
#!/data/data/com.termux/files/usr/bin/sh
CMD="/data/adb/modules/op15_s12ultra_dt01pro/bin/s12audio"
ARGS=""
for a in "$@"; do
  esc="$(printf '%s' "$a" | sed "s/'/'\\\\''/g")"
  ARGS="$ARGS '$esc'"
done
exec su -c "$CMD$ARGS"
TEOF
  chmod 0755 "$TERMUX_BIN"
  chown --reference="$TERMUX_DIR" "$TERMUX_BIN" 2>/dev/null || true
  ui_print "- Обновлена безопасная обёртка s12audio для Termux"
fi

ui_print "----------------------------------------------"
ui_print " Установка ${MOD_VER:-v3.3} завершена!"
ui_print " ВАЖНО: перед перезагрузкой отключите ЦАП     "
ui_print " DT01 PRO, чтобы встроенный звук занял card0. "
ui_print "----------------------------------------------"
