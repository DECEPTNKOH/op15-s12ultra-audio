#!/system/bin/sh
# shellcheck disable=SC2034
export PATH="/data/adb/ksu/bin:/system/bin:/vendor/bin:/odm/bin:$PATH"

: "${MODDIR:=/data/adb/modules/op15_s12ultra_dt01pro}"
: "${STATE:=/data/adb/s12audio}"
: "${RUN:=/dev/.s12audio}"
: "${PATCH_DIR:=$STATE/patched}"
: "${LOG:=$STATE/module.log}"

: "${SRC_FX:=/odm/etc/audio_effects_config.xml}"
: "${SRC_POL:=/odm/etc/audio/audio_module_config_primary.xml}"
: "${SRC_VOL:=/odm/etc/audio/default_volume_tables.xml}"
: "${DST_FX:=$PATCH_DIR/audio_effects_config.xml}"
: "${DST_POL:=$PATCH_DIR/audio_module_config_primary.xml}"
: "${DST_VOL:=$PATCH_DIR/default_volume_tables.xml}"

get_mod_version() {
  if [ -f "$MODDIR/module.prop" ]; then
    grep '^version=' "$MODDIR/module.prop" 2>/dev/null | head -n 1 | cut -d= -f2
  else
    echo "unknown"
  fi
}

log_msg() {
  mkdir -p "$STATE"
  printf '[%s] %s\n' "$(date '+%m-%d %H:%M:%S')" "$*" >> "$LOG"
  # Ограничиваем размер файла журнала (ротация при >300 строках)
  LINES="$(wc -l < "$LOG" 2>/dev/null || echo 0)"
  if [ "$LINES" -gt 300 ] 2>/dev/null; then
    tail -n 200 "$LOG" > "${LOG}.tmp" 2>/dev/null && mv "${LOG}.tmp" "$LOG" 2>/dev/null || true
  fi
}

run_awk() {
  if [ -x /data/adb/ksu/bin/busybox ]; then
    /data/adb/ksu/bin/busybox awk "$@"
  else
    awk "$@"
  fi
}

run_timeout() {
  T_SEC="$1"
  shift
  if command -v timeout >/dev/null 2>&1; then
    timeout "$T_SEC" "$@"
  else
    "$@"
  fi
}

atomic_write() {
  AW_DST="$1"
  AW_VAL="$2"
  mkdir -p "$(dirname "$AW_DST")"
  printf '%s\n' "$AW_VAL" > "${AW_DST}.tmp" && mv "${AW_DST}.tmp" "$AW_DST"
}

is_mounted() {
  grep -Fq " $1 " /proc/mounts 2>/dev/null
}

generate_overlays() {
  mkdir -p "$PATCH_DIR"

  # Все 3 исходных файла обязательны
  for S_FILE in "$SRC_FX" "$SRC_POL" "$SRC_VOL"; do
    if [ ! -f "$S_FILE" ]; then
      log_msg "ОШИБКА: отсутствует исходный файл $S_FILE"
      return 1
    fi
  done

  CNT_FILE="${PATCH_DIR}/.cnt"
  rm -f "$CNT_FILE" "${DST_FX}.tmp" "${DST_POL}.tmp" "${DST_VOL}.tmp"

  # 1. Удаление Oplus AudioX с проверкой счётчика замен и сохранности DynamicsProcessing
  run_awk -v cf="$CNT_FILE" '
    /oplus_audiox_sw/ || /oplusaudiox/ { rem++; next }
    { print }
    END { print rem + 0 > cf }
  ' "$SRC_FX" > "${DST_FX}.tmp"
  FX_REM="$(cat "$CNT_FILE" 2>/dev/null || echo 0)"
  rm -f "$CNT_FILE"

  if [ ! -s "${DST_FX}.tmp" ] \
     || [ "$FX_REM" -lt 1 ] 2>/dev/null \
     || ! grep -q "</audio_effects_conf>" "${DST_FX}.tmp" \
     || ! grep -qi "dynamics_processing\|dynamicsprocessing" "${DST_FX}.tmp"; then
    rm -f "${DST_FX}.tmp"
    log_msg "ОШИБКА: валидация $DST_FX провалена (удалено строк=$FX_REM)"
    return 1
  fi

  # 2. Политика USB: 96 кГц / 24 бит на deep_buffer_out, 24 бит на USB, без spatializer на USB
  run_awk -v cf="$CNT_FILE" '
    /<!--/ && !/-->/ { in_cmt=1 }
    in_cmt {
      print
      if (/-->/) in_cmt=0
      next
    }
    /<mixPort name="deep_buffer_out"/ { in_db=1 }
    in_db && /<\/mixPort>/ { in_db=0 }
    in_db && /samplingRates="48000"/ && /pcmType="INT_24_BIT"/ {
      db_hit++
      print "            <profile samplingRates=\"48000 96000\" channelLayouts=\"LAYOUT_STEREO\" formatType=\"PCM\" pcmType=\"INT_24_BIT\" />"
      next
    }
    /<devicePort tagName="usb_device_out"/ || /<devicePort tagName="usb_headset"/ { in_usb=1 }
    in_usb && /<\/devicePort>/ { in_usb=0 }
    in_usb && /pcmType="INT_16_BIT"/ {
      usb_hit++
      print "            <profile samplingRates=\"44100 48000 64000 88200 96000 128000 176400 192000\" channelLayouts=\"LAYOUT_MONO LAYOUT_STEREO\" formatType=\"PCM\" pcmType=\"INT_16_BIT\" />"
      print "            <profile samplingRates=\"44100 48000 64000 88200 96000 128000 176400 192000\" channelLayouts=\"LAYOUT_MONO LAYOUT_STEREO\" formatType=\"PCM\" pcmType=\"INT_24_BIT\" />"
      next
    }
    /sink="usb_device_out"/ || /sink="usb_headset"/ {
      if (gsub(/,spatializer/, "") > 0) spat_hit++
    }
    { print }
    END { printf "%d %d %d\n", db_hit + 0, usb_hit + 0, spat_hit + 0 > cf }
  ' "$SRC_POL" > "${DST_POL}.tmp"
  read -r DB_HIT USB_HIT SPAT_HIT < "$CNT_FILE" 2>/dev/null || { DB_HIT=0; USB_HIT=0; SPAT_HIT=0; }
  rm -f "$CNT_FILE"

  if [ ! -s "${DST_POL}.tmp" ] \
     || [ "$DB_HIT" -lt 1 ] 2>/dev/null \
     || [ "$USB_HIT" -lt 1 ] 2>/dev/null \
     || [ "$SPAT_HIT" -lt 1 ] 2>/dev/null \
     || ! grep -q "</modules>" "${DST_POL}.tmp"; then
    rm -f "${DST_FX}.tmp" "${DST_POL}.tmp"
    log_msg "ОШИБКА: валидация $DST_POL провалена (db=$DB_HIT usb=$USB_HIT spat=$SPAT_HIT)"
    return 1
  fi

  # 3. Полная шкала громкости 0.0 дБ только для DEFAULT_MEDIA_VOLUME_CURVE_USB_HEADSET
  run_awk -v cf="$CNT_FILE" '
    /<reference name="DEFAULT_MEDIA_VOLUME_CURVE_USB_HEADSET">/ {
      in_uv=1
      uv_hit++
      print
      print "        <!-- OP15 S12 Ultra: полная шкала USB 0.0 дБ -->"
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
    END { print uv_hit + 0 > cf }
  ' "$SRC_VOL" > "${DST_VOL}.tmp"
  UV_HIT="$(cat "$CNT_FILE" 2>/dev/null || echo 0)"
  rm -f "$CNT_FILE"

  SRC_REFS="$(grep -c '</reference>' "$SRC_VOL" 2>/dev/null || echo 0)"
  DST_REFS="$(grep -c '</reference>' "${DST_VOL}.tmp" 2>/dev/null || echo -1)"
  if [ ! -s "${DST_VOL}.tmp" ] \
     || [ "$UV_HIT" -ne 1 ] 2>/dev/null \
     || [ "$SRC_REFS" != "$DST_REFS" ] \
     || ! grep -q "80,0" "${DST_VOL}.tmp"; then
    rm -f "${DST_FX}.tmp" "${DST_POL}.tmp" "${DST_VOL}.tmp"
    log_msg "ОШИБКА: валидация $DST_VOL провалена (uv=$UV_HIT refs=$SRC_REFS/$DST_REFS)"
    return 1
  fi

  # Атомарная фиксация всех 3 файлов только после прохождения всех проверок
  mv "${DST_FX}.tmp" "$DST_FX"
  mv "${DST_POL}.tmp" "$DST_POL"
  mv "${DST_VOL}.tmp" "$DST_VOL"
  sha256sum "$SRC_FX" "$SRC_POL" "$SRC_VOL" > "$STATE/stock.sha256" 2>/dev/null || true
  log_msg "Оверлеи сгенерированы: fx(-$FX_REM), pol(db=$DB_HIT,usb=$USB_HIT,spat=$SPAT_HIT), vol(uv=$UV_HIT)"
  return 0
}

bind_one() {
  B_SRC="$1"
  B_DST="$2"
  [ -f "$B_SRC" ] && [ -f "$B_DST" ] || return 1
  chmod 0644 "$B_DST"
  chown 0:0 "$B_DST"
  # shellcheck disable=SC2012
  B_CTX="$(ls -Z "$B_SRC" 2>/dev/null | run_awk '{print $1}')"
  if [ -n "$B_CTX" ]; then
    chcon "$B_CTX" "$B_DST" 2>/dev/null || chcon --reference="$B_SRC" "$B_DST" 2>/dev/null || true
  else
    chcon --reference="$B_SRC" "$B_DST" 2>/dev/null || true
  fi
  mount --bind "$B_DST" "$B_SRC" || return 1
  is_mounted "$B_SRC" && [ -r "$B_SRC" ]
}

unmount_all_overlays() {
  UM_OK=0
  for M_TGT in "$SRC_FX" "$SRC_POL" "$SRC_VOL"; do
    if is_mounted "$M_TGT"; then
      umount "$M_TGT" 2>/dev/null || umount -l "$M_TGT" 2>/dev/null || true
      if is_mounted "$M_TGT"; then
        log_msg "ПРЕДУПРЕЖДЕНИЕ: не удалось размонтировать $M_TGT"
        UM_OK=1
      fi
    fi
  done
  return "$UM_OK"
}

# --- Безопасное управление процессом S12Peq (PID + starttime) ---
get_proc_starttime() {
  [ -r "/proc/$1/stat" ] || return 1
  # Поле 22 (starttime), безопасно к пробелам в comm внутри скобок (...)
  run_awk '{ sub(/^.*\)[[:space:]]+/, ""); print $20 }' "/proc/$1/stat" 2>/dev/null
}

peq_is_running() {
  [ -f "$RUN/peq.pid" ] && [ -f "$RUN/peq.starttime" ] || return 1
  P_PID="$(cat "$RUN/peq.pid" 2>/dev/null)"
  P_ST="$(cat "$RUN/peq.starttime" 2>/dev/null)"
  [ -n "$P_PID" ] && [ -n "$P_ST" ] && [ -d "/proc/$P_PID" ] || return 1
  CUR_ST="$(get_proc_starttime "$P_PID" || true)"
  [ "$CUR_ST" = "$P_ST" ] || return 1
  tr '\0' ' ' < "/proc/$P_PID/cmdline" 2>/dev/null | grep -q "S12Peq"
}

peq_stop() {
  if peq_is_running; then
    P_PID="$(cat "$RUN/peq.pid" 2>/dev/null)"
    kill -TERM "$P_PID" 2>/dev/null || true
    WAIT_I=0
    while [ "$WAIT_I" -lt 4 ]; do
      if ! peq_is_running; then
        break
      fi
      sleep 1
      WAIT_I=$((WAIT_I + 1))
    done
    if peq_is_running; then
      kill -KILL "$P_PID" 2>/dev/null || true
    fi
  fi
  rm -f "$RUN/peq.pid" "$RUN/peq.starttime"
}

# --- Сохранение и точное восстановление системных настроек ---
read_setting_raw() {
  RS_VAL="$(/system/bin/settings get "$1" "$2" 2>/dev/null || true)"
  if [ -z "$RS_VAL" ] || [ "$RS_VAL" = "null" ]; then
    echo "__UNSET__"
  else
    echo "$RS_VAL"
  fi
}

write_setting_exact() {
  if [ "$3" = "__UNSET__" ]; then
    /system/bin/settings delete "$1" "$2" >/dev/null 2>&1 || true
  else
    /system/bin/settings put "$1" "$2" "$3" >/dev/null 2>&1 || true
  fi
}

save_orig_settings_once() {
  [ -f "$STATE/orig_settings.env" ] && return 0
  mkdir -p "$STATE"
  O_DIRAC="$(read_setting_raw system oplus_customize_dirac_sound_effect)"
  O_GEQ="$(read_setting_raw system system_dolby_geq_state)"
  O_HOLO="$(read_setting_raw secure holo_audio_switch)"
  O_SAFE="$(read_setting_raw global audio_safe_volume_state)"
  {
    printf "ORIG_DIRAC='%s'\n" "$O_DIRAC"
    printf "ORIG_GEQ='%s'\n" "$O_GEQ"
    printf "ORIG_HOLO='%s'\n" "$O_HOLO"
    printf "ORIG_SAFE='%s'\n" "$O_SAFE"
  } > "$STATE/orig_settings.env.tmp" && mv "$STATE/orig_settings.env.tmp" "$STATE/orig_settings.env"
  log_msg "Сохранены исходные настройки: dirac=$O_DIRAC geq=$O_GEQ holo=$O_HOLO safe_vol=$O_SAFE"
}

restore_orig_settings() {
  [ -f "$STATE/dac_settings_applied" ] || return 0
  if [ -f "$STATE/orig_settings.env" ]; then
    ORIG_DIRAC="__UNSET__"
    ORIG_GEQ="__UNSET__"
    ORIG_HOLO="__UNSET__"
    ORIG_SAFE="__UNSET__"
    # shellcheck disable=SC1090
    . "$STATE/orig_settings.env"
    write_setting_exact system oplus_customize_dirac_sound_effect "$ORIG_DIRAC"
    write_setting_exact system system_dolby_geq_state "$ORIG_GEQ"
    write_setting_exact secure holo_audio_switch "$ORIG_HOLO"
    write_setting_exact global audio_safe_volume_state "$ORIG_SAFE"
    log_msg "Восстановлены исходные настройки пользователя"
  fi
  rm -f "$STATE/dac_settings_applied"
}
