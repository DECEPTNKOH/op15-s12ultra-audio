#!/system/bin/sh
export PATH="/data/adb/ksu/bin:/system/bin:/vendor/bin:/odm/bin:$PATH"

MODDIR="/data/adb/modules/op15_s12ultra_dt01pro"
STATE="/data/adb/s12audio"
PATCH_DIR="$STATE/patched"
LOG="$STATE/module.log"

SRC_FX="/odm/etc/audio_effects_config.xml"
SRC_POL="/odm/etc/audio/audio_module_config_primary.xml"
SRC_VOL="/odm/etc/audio/default_volume_tables.xml"
DST_FX="$PATCH_DIR/audio_effects_config.xml"
DST_POL="$PATCH_DIR/audio_module_config_primary.xml"
DST_VOL="$PATCH_DIR/default_volume_tables.xml"

log_msg() {
  mkdir -p "$STATE"
  echo "[$(date '+%m-%d %H:%M:%S')] $*" >> "$LOG"
}

get_awk() {
  if [ -x /data/adb/ksu/bin/busybox ]; then
    echo "/data/adb/ksu/bin/busybox awk"
  else
    echo "awk"
  fi
}

generate_overlays() {
  AWK_CMD="$(get_awk)"
  mkdir -p "$PATCH_DIR"

  # 1. Удаляем Oplus AudioX (libOplusAudioxAidl.so), сохраняя нативный AIDL DynamicsProcessing
  if [ -f "$SRC_FX" ]; then
    $AWK_CMD '!/oplus_audiox_sw/ && !/oplusaudiox/' "$SRC_FX" > "${DST_FX}.tmp"
    if [ -s "${DST_FX}.tmp" ] && grep -q "</audio_effects_conf>" "${DST_FX}.tmp"; then
      mv "${DST_FX}.tmp" "$DST_FX"
      log_msg "Сгенерирован $DST_FX ($(wc -l < "$DST_FX") строк)"
    else
      rm -f "${DST_FX}.tmp"
      log_msg "ОШИБКА: не прошла проверка $DST_FX"
      return 1
    fi
  fi

  # 2. Открываем 96 кГц / 24 бит на deep_buffer_out и 24 бит до 192 кГц на USB, убираем spatializer с USB
  if [ -f "$SRC_POL" ]; then
    $AWK_CMD '
      /<!--/ && !/-->/ { in_cmt=1 }
      in_cmt {
        print
        if (/-->/) in_cmt=0
        next
      }
      /<mixPort name="deep_buffer_out"/ { in_db=1 }
      in_db && /<\/mixPort>/ { in_db=0 }
      in_db && /samplingRates="48000"/ && /pcmType="INT_24_BIT"/ {
        print "            <profile samplingRates=\"48000 96000\" channelLayouts=\"LAYOUT_STEREO\" formatType=\"PCM\" pcmType=\"INT_24_BIT\" />"
        next
      }
      /<devicePort tagName="usb_device_out"/ || /<devicePort tagName="usb_headset"/ { in_usb=1 }
      in_usb && /<\/devicePort>/ { in_usb=0 }
      in_usb && /pcmType="INT_16_BIT"/ {
        print "            <profile samplingRates=\"44100 48000 64000 88200 96000 128000 176400 192000\" channelLayouts=\"LAYOUT_MONO LAYOUT_STEREO\" formatType=\"PCM\" pcmType=\"INT_16_BIT\" />"
        print "            <profile samplingRates=\"44100 48000 64000 88200 96000 128000 176400 192000\" channelLayouts=\"LAYOUT_MONO LAYOUT_STEREO\" formatType=\"PCM\" pcmType=\"INT_24_BIT\" />"
        next
      }
      /sink="usb_device_out"/ || /sink="usb_headset"/ {
        gsub(/,spatializer/, "")
      }
      { print }
    ' "$SRC_POL" > "${DST_POL}.tmp"

    if [ -s "${DST_POL}.tmp" ] && grep -q "</modules>" "${DST_POL}.tmp"; then
      mv "${DST_POL}.tmp" "$DST_POL"
      log_msg "Сгенерирован $DST_POL (96 кГц / 24 бит, $(wc -l < "$DST_POL") строк)"
    else
      rm -f "${DST_POL}.tmp"
      log_msg "ОШИБКА: не прошла проверка $DST_POL"
      return 1
    fi
  fi

  # 3. Разблокируем полную шкалу громкости 0.0 дБ только для USB_HEADSET
  if [ -f "$SRC_VOL" ]; then
    $AWK_CMD '
      /<reference name="DEFAULT_MEDIA_VOLUME_CURVE_USB_HEADSET">/ {
        in_uv=1
        print
        print "        <!-- OP15 S12 Ultra v3.0: полная шкала USB 0.0 дБ -->"
        print "        <point>1,-7000</point>"
        print "        <point>5,-6200</point>"
        print "        <point>10,-5500</point>"
        print "        <point>15,-4800</point>"
        print "        <point>20,-4100</point>"
        print "        <point>25,-3500</point>"
        print "        <point>30,-3000</point>"
        print "        <point>35,-2600</point>"
        print "        <point>40,-2200</point>"
        print "        <point>45,-1800</point>"
        print "        <point>50,-1450</point>"
        print "        <point>55,-1150</point>"
        print "        <point>60,-850</point>"
        print "        <point>65,-600</point>"
        print "        <point>70,-380</point>"
        print "        <point>75,-180</point>"
        print "        <point>80,0</point>"
        next
      }
      in_uv && /<\/reference>/ {
        in_uv=0
        print
        next
      }
      in_uv { next }
      { print }
    ' "$SRC_VOL" > "${DST_VOL}.tmp"

    SRC_REFS="$(grep -c '</reference>' "$SRC_VOL" 2>/dev/null || echo 0)"
    DST_REFS="$(grep -c '</reference>' "${DST_VOL}.tmp" 2>/dev/null || echo -1)"
    if [ -s "${DST_VOL}.tmp" ] && [ "$SRC_REFS" = "$DST_REFS" ] && grep -q "80,0" "${DST_VOL}.tmp"; then
      mv "${DST_VOL}.tmp" "$DST_VOL"
      log_msg "Сгенерирован $DST_VOL ($(wc -l < "$DST_VOL") строк)"
    else
      rm -f "${DST_VOL}.tmp"
      log_msg "ОШИБКА: не прошла проверка $DST_VOL"
      return 1
    fi
  fi

  sha256sum "$SRC_FX" "$SRC_POL" "$SRC_VOL" > "$STATE/stock.sha256" 2>/dev/null || true
  return 0
}

bind_one() {
  SRC="$1"
  DST="$2"
  [ -f "$SRC" ] && [ -f "$DST" ] || return 1
  chmod 0644 "$DST"
  chown 0:0 "$DST"
  CTX="$(ls -Z "$SRC" 2>/dev/null | awk '{print $1}')"
  if [ -n "$CTX" ]; then
    chcon "$CTX" "$DST" 2>/dev/null || chcon --reference="$SRC" "$DST" 2>/dev/null || true
  else
    chcon --reference="$SRC" "$DST" 2>/dev/null || true
  fi
  mount --bind "$DST" "$SRC"
}

peq_is_running() {
  [ -f "$STATE/peq.pid" ] || return 1
  PID="$(cat "$STATE/peq.pid" 2>/dev/null)"
  [ -n "$PID" ] && [ -d "/proc/$PID" ] || return 1
  tr '\0' ' ' < "/proc/$PID/cmdline" 2>/dev/null | grep -q "S12Peq"
}

peq_stop() {
  if [ -f "$STATE/peq.pid" ]; then
    PID="$(cat "$STATE/peq.pid" 2>/dev/null)"
    [ -n "$PID" ] && kill "$PID" 2>/dev/null || true
    rm -f "$STATE/peq.pid"
  fi
  for p in /proc/[0-9]*; do
    [ -r "$p/cmdline" ] || continue
    if tr '\0' ' ' < "$p/cmdline" 2>/dev/null | grep -q "S12Peq"; then
      kill "${p##*/}" 2>/dev/null || true
    fi
  done
}

peq_start() {
  PROF="$(cat "$STATE/eq_profile" 2>/dev/null || echo clean)"
  if [ "$PROF" = "off" ]; then
    peq_stop
    log_msg "Встроенный PEQ выключен (профиль=off)"
    return 0
  fi
  case "$PROF" in
    custom) PFILE="/sdcard/S12_Ultra_Custom_PEQ.txt" ;;
    *)      PFILE="$MODDIR/presets/clean.txt" ;;
  esac
  if [ ! -f "$PFILE" ] || [ ! -f "$MODDIR/s12peq.dex" ]; then
    log_msg "ОШИБКА: отсутствует пресет ($PFILE) или DEX ($MODDIR/s12peq.dex)"
    return 1
  fi
  peq_stop
  ANDROID_ROOT=/system ANDROID_DATA=/data CLASSPATH="$MODDIR/s12peq.dex" \
    /system/bin/app_process64 /system/bin S12Peq "$PFILE" 0 </dev/null >"$STATE/peq.log" 2>&1 &
  echo "$!" > "$STATE/peq.pid"
  sleep 1
  if peq_is_running; then
    log_msg "Встроенный PEQ запущен (профиль=$PROF, pid=$(cat "$STATE/peq.pid")): $(head -n 1 "$STATE/peq.log")"
    return 0
  else
    log_msg "ОШИБКА запуска PEQ: $(cat "$STATE/peq.log" 2>/dev/null)"
    rm -f "$STATE/peq.pid"
    return 1
  fi
}
