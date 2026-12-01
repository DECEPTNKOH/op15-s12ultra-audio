#!/system/bin/sh
SKIPUNZIP=0

ui_print "=============================================="
ui_print "  OP15 Чистый USB-звук (S12 Ultra / DT01 PRO) "
ui_print "  Версия: v3.0                                "
ui_print "=============================================="

MODEL="$(getprop ro.product.model)"
ANDROID_VER="$(getprop ro.build.version.release)"
ui_print "- Устройство: ${MODEL:-неизвестно} (Android ${ANDROID_VER:-?})"

if [ "$MODEL" != "CPH2747" ]; then
  ui_print "! Внимание: модуль создан для OnePlus 15 (CPH2747)."
  ui_print "! Установка продолжится, но проверьте совместимость /odm."
fi

if [ ! -f /odm/etc/audio/audio_module_config_primary.xml ]; then
  abort "! Ошибка: не найден /odm/etc/audio/audio_module_config_primary.xml. Прошивка не поддерживается."
fi

STATE="/data/adb/s12audio"
mkdir -p "$STATE"
[ -f "$STATE/eq_profile" ] || echo "clean" > "$STATE/eq_profile"
[ -f /sdcard/S12_Ultra_Custom_PEQ.txt ] || cp "$MODPATH/presets/clean.txt" /sdcard/S12_Ultra_Custom_PEQ.txt 2>/dev/null || true

# Сбрасываем кэш оверлеев для чистой генерации из актуального /odm
rm -rf "$STATE/patched" "$STATE/stock.sha256" "$STATE/watchdog_tripped"

# Выставляем права на скрипты модуля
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

# Симлинк CLI в KernelSU (работает без метамодуля)
if [ -d /data/adb/ksu/bin ]; then
  ln -sf /data/adb/modules/op15_s12ultra_dt01pro/bin/s12audio /data/adb/ksu/bin/s12audio
  ui_print "- Утилита s12audio подключена в /data/adb/ksu/bin/s12audio"
fi

# Обновляем обёртку для Termux, если она установлена
TERMUX_BIN="/data/data/com.termux/files/usr/bin/s12audio"
if [ -d /data/data/com.termux/files/usr/bin ]; then
  cat <<'TEOF' > "$TERMUX_BIN"
#!/data/data/com.termux/files/usr/bin/sh
exec su -c "/data/adb/modules/op15_s12ultra_dt01pro/bin/s12audio $*"
TEOF
  chmod 0755 "$TERMUX_BIN"
  ui_print "- Обновлена команда s12audio для Termux"
fi

ui_print "----------------------------------------------"
ui_print " Установка завершена!"
ui_print " ВАЖНО: перед перезагрузкой отключите ЦАП     "
ui_print " DT01 PRO, чтобы встроенный звук занял card0. "
ui_print "----------------------------------------------"
