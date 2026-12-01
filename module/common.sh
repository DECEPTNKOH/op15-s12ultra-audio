#!/system/bin/sh
# shellcheck disable=SC2034
export PATH="/data/adb/ksu/bin:/system/bin:/vendor/bin:/odm/bin:$PATH"

: "${MODDIR:=/data/adb/modules/op15_s12ultra_dt01pro}"
: "${STATE:=/data/adb/s12audio}"
: "${RUN:=/dev/.s12audio}"
: "${PATCH_DIR:=$STATE/patched}"
: "${LOG:=$STATE/module.log}"
: "${SETTINGS_BIN:=/system/bin/settings}"
: "${PATCHER_VER:=3.5}"
: "${TARGET_VID:=3302}"
: "${TARGET_PID:=3344}"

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

get_mod_version_code() {
  if [ -f "$MODDIR/module.prop" ]; then
    grep '^versionCode=' "$MODDIR/module.prop" 2>/dev/null | head -n 1 | cut -d= -f2
  else
    echo "0"
  fi
}

log_msg() {
  mkdir -p "$STATE"
  printf '[%s] %s\n' "$(date '+%m-%d %H:%M:%S')" "$*" >> "$LOG"
  LINES="$(wc -l < "$LOG" 2>/dev/null || echo 0)"
  if [ "$LINES" -gt 300 ] 2>/dev/null; then
    if tail -n 200 "$LOG" > "${LOG}.tmp.$$" 2>/dev/null; then
      mv "${LOG}.tmp.$$" "$LOG" 2>/dev/null || rm -f "${LOG}.tmp.$$"
    else
      rm -f "${LOG}.tmp.$$"
    fi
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
  elif [ -x /data/adb/ksu/bin/busybox ]; then
    /data/adb/ksu/bin/busybox timeout "$T_SEC" "$@"
  else
    "$@"
  fi
}

get_uptime_sec() {
  if [ -r /proc/uptime ]; then
    run_awk '{ print int($1) }' /proc/uptime 2>/dev/null
  else
    date +%s
  fi
}

atomic_write() {
  AW_DST="$1"
  AW_VAL="$2"
  AW_TMP="${AW_DST}.tmp.$$"
  mkdir -p "$(dirname "$AW_DST")" || return 1
  if printf '%s\n' "$AW_VAL" > "$AW_TMP" && mv "$AW_TMP" "$AW_DST"; then
    return 0
  fi
  rm -f "$AW_TMP"
  return 1
}

find_usb_card() {
  for c in /proc/asound/card*; do
    [ -f "$c/usbmixer" ] || continue
    if grep -qi "0x${TARGET_VID}${TARGET_PID}" "$c/usbmixer" 2>/dev/null; then
      echo "${c##*card}"
      return 0
    fi
  done
  return 1
}

compute_build_sig() {
  printf 'PATCHER_VER=%s\n' "$PATCHER_VER"
  sha256sum "$SRC_FX" "$SRC_POL" "$SRC_VOL" 2>/dev/null
}

is_our_mount() {
  M_TGT="$1"
  [ -r /proc/self/mountinfo ] || return 1
  run_awk -v tgt="$M_TGT" '
    $5 == tgt { last_root = $4 }
    END { exit !(last_root ~ /s12audio\/patched\//) }
  ' /proc/self/mountinfo 2>/dev/null
}

has_foreign_mount() {
  M_TGT="$1"
  [ -r /proc/self/mountinfo ] || return 1
  run_awk -v tgt="$M_TGT" '
    $5 == tgt { last_root = $4; seen = 1 }
    END { exit !(seen && last_root !~ /s12audio\/patched\//) }
  ' /proc/self/mountinfo 2>/dev/null
}

generate_overlays() {
  mkdir -p "$STATE" "$PATCH_DIR"

  for S_FILE in "$SRC_FX" "$SRC_POL" "$SRC_VOL"; do
    if [ ! -f "$S_FILE" ]; then
      log_msg "ОШИБКА: отсутствует исходный файл $S_FILE"
      return 1
    fi
  done

  CNT_FILE="${PATCH_DIR}/.cnt"
  rm -f "$CNT_FILE" "${DST_FX}.tmp" "${DST_POL}.tmp" "${DST_VOL}.tmp"

  # 1. Удаление Oplus AudioX с проверкой структуры и сохранности DynamicsProcessing
  run_awk -v cf="$CNT_FILE" '
    /<!--/ && /-->/ { print; next }
    /<!--/ && !/-->/ { in_cmt=1 }
    in_cmt { print; if (/-->/) in_cmt=0; next }
    /oplus_audiox_sw/ || /oplusaudiox/ { rem++; next }
    { print }
    END { print rem + 0 > cf }
  ' "$SRC_FX" > "${DST_FX}.tmp"
  FX_REM="$(cat "$CNT_FILE" 2>/dev/null || echo 0)"
  rm -f "$CNT_FILE"

  if [ ! -s "${DST_FX}.tmp" ] \
     || [ "$FX_REM" -lt 1 ] 2>/dev/null \
     || ! grep -q "<audio_effects_conf" "${DST_FX}.tmp" \
     || ! grep -q "</audio_effects_conf>" "${DST_FX}.tmp" \
     || ! grep -Eqi "dynamics_processing|dynamicsprocessing" "${DST_FX}.tmp"; then
    rm -f "${DST_FX}.tmp"
    log_msg "ОШИБКА: валидация $DST_FX провалена (удалено строк=$FX_REM)"
    return 1
  fi

  # 2. Политика USB: 96 кГц / 24 бит, один блок профилей на порт, безопасная обработка комментариев
  run_awk -v cf="$CNT_FILE" '
    /<!--/ && /-->/ {
      print
      next
    }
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
    /<devicePort tagName="usb_device_out"/ || /<devicePort tagName="usb_headset"/ {
      in_usb=1
      usb_port_done=0
    }
    in_usb && /<\/devicePort>/ {
      in_usb=0
      usb_port_done=0
    }
    in_usb && /pcmType="INT_16_BIT"/ {
      if (!usb_port_done) {
        usb_port_done=1
        usb_hit++
        print "            <profile samplingRates=\"44100 48000 64000 88200 96000 128000 176400 192000\" channelLayouts=\"LAYOUT_MONO LAYOUT_STEREO\" formatType=\"PCM\" pcmType=\"INT_16_BIT\" />"
        print "            <profile samplingRates=\"44100 48000 64000 88200 96000 128000 176400 192000\" channelLayouts=\"LAYOUT_MONO LAYOUT_STEREO\" formatType=\"PCM\" pcmType=\"INT_24_BIT\" />"
      }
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
     || ! grep -q "<modules" "${DST_POL}.tmp" \
     || ! grep -q "</modules>" "${DST_POL}.tmp"; then
    rm -f "${DST_FX}.tmp" "${DST_POL}.tmp"
    log_msg "ОШИБКА: валидация $DST_POL провалена (db=$DB_HIT usb=$USB_HIT spat=$SPAT_HIT)"
    return 1
  fi
  if [ "$SPAT_HIT" -lt 1 ] 2>/dev/null; then
    log_msg "ПРЕДУПРЕЖДЕНИЕ: в $SRC_POL не найден ,spatializer на USB-маршрутах (продолжаю)"
  fi

  # 3. Полная шкала громкости 0.0 дБ строго внутри DEFAULT_MEDIA_VOLUME_CURVE_USB_HEADSET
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

  SRC_REFS="$(grep -c '</reference>' "$SRC_VOL" 2>/dev/null || true)"
  DST_REFS="$(grep -c '</reference>' "${DST_VOL}.tmp" 2>/dev/null || true)"
  HAS_80_0="$(run_awk '
    /<reference name="DEFAULT_MEDIA_VOLUME_CURVE_USB_HEADSET">/ { in_uv=1; next }
    in_uv && /<\/reference>/ { in_uv=0 }
    in_uv && /<point>80,0<\/point>/ { ok=1 }
    END { print ok + 0 }
  ' "${DST_VOL}.tmp" 2>/dev/null || echo 0)"

  if [ ! -s "${DST_VOL}.tmp" ] \
     || [ "$UV_HIT" -ne 1 ] 2>/dev/null \
     || [ -z "$SRC_REFS" ] || [ "$SRC_REFS" != "$DST_REFS" ] \
     || [ "$HAS_80_0" -ne 1 ] 2>/dev/null \
     || ! grep -Eq "</(volumeTables|volumes)>" "${DST_VOL}.tmp"; then
    rm -f "${DST_FX}.tmp" "${DST_POL}.tmp" "${DST_VOL}.tmp"
    log_msg "ОШИБКА: валидация $DST_VOL провалена (uv=$UV_HIT refs=$SRC_REFS/$DST_REFS has80=$HAS_80_0)"
    return 1
  fi

  if mv "${DST_FX}.tmp" "$DST_FX" \
     && mv "${DST_POL}.tmp" "$DST_POL" \
     && mv "${DST_VOL}.tmp" "$DST_VOL" \
     && compute_build_sig > "$STATE/build.sig.tmp.$$" \
     && mv "$STATE/build.sig.tmp.$$" "$STATE/build.sig" \
     && sha256sum "$DST_FX" "$DST_POL" "$DST_VOL" > "$STATE/patched.sha256.tmp.$$" \
     && mv "$STATE/patched.sha256.tmp.$$" "$STATE/patched.sha256"; then
    log_msg "Оверлеи сгенерированы (v$PATCHER_VER): fx(-$FX_REM), pol(db=$DB_HIT,usb=$USB_HIT,spat=$SPAT_HIT), vol(uv=$UV_HIT)"
    return 0
  fi
  rm -f "$STATE/build.sig.tmp.$$" "$STATE/patched.sha256.tmp.$$"
  log_msg "ОШИБКА: сбой фиксации файлов оверлеев или контрольных сумм"
  return 1
}

bind_one() {
  B_SRC="$1"
  B_DST="$2"
  [ -f "$B_SRC" ] && [ -f "$B_DST" ] || return 1
  chmod 0644 "$B_DST" || return 1
  chown 0:0 "$B_DST" || return 1
  # shellcheck disable=SC2012
  B_CTX="$(ls -Z "$B_SRC" 2>/dev/null | run_awk '{print $1}')"
  if [ -n "$B_CTX" ] && [ "$B_CTX" != "?" ]; then
    if ! chcon "$B_CTX" "$B_DST" 2>/dev/null; then
      chcon --reference="$B_SRC" "$B_DST" 2>/dev/null || log_msg "ПРЕДУПРЕЖДЕНИЕ: не удалось выставить SELinux-контекст $B_CTX на $B_DST"
    fi
  fi
  if has_foreign_mount "$B_SRC"; then
    log_msg "ОШИБКА: на $B_SRC уже смонтирован чужой оверлей"
    return 1
  fi
  mount --bind "$B_DST" "$B_SRC" || return 1
  is_our_mount "$B_SRC" && [ -r "$B_SRC" ]
}

unmount_all_overlays() {
  UM_OK=0
  for M_TGT in "$SRC_FX" "$SRC_POL" "$SRC_VOL"; do
    if is_our_mount "$M_TGT"; then
      umount "$M_TGT" 2>/dev/null || umount -l "$M_TGT" 2>/dev/null || true
      if is_our_mount "$M_TGT"; then
        log_msg "ОШИБКА: не удалось размонтировать собственный оверлей $M_TGT"
        UM_OK=1
      fi
    fi
  done
  return "$UM_OK"
}

# --- Точный разбор маршрута звука из дампа AudioFlinger ---
detect_audio_route_from_file() {
  AF_FILE="$1"
  [ -s "$AF_FILE" ] || { echo "unknown"; return 1; }
  run_awk '
    function flush_blk() {
      if (!in_blk) return
      if (active) {
        if (dev ~ /BLUETOOTH_A2DP|BLE_HEADSET|BLE_SPEAKER|BLUETOOTH_SCO/) bt_act=1
        if (dev ~ /USB_HEADSET|USB_DEVICE/) usb_act=1
        rem = dev
        gsub(/AUDIO_DEVICE_OUT_(USB_HEADSET|USB_DEVICE|BLUETOOTH_A2DP[A-Z0-9_]*|BLE_HEADSET|BLE_SPEAKER|BLUETOOTH_SCO[A-Z0-9_]*)/, "", rem)
        if (rem ~ /AUDIO_DEVICE_OUT_|SPEAKER|EARPIECE|WIRED_HEADSET|WIRED_HEADPHONE|HDMI|LINE|AUX_DIGITAL/) other_act=1
        else if (dev !~ /BLUETOOTH_A2DP|BLE_HEADSET|BLE_SPEAKER|BLUETOOTH_SCO|USB_HEADSET|USB_DEVICE|Empty device/ && dev != "") other_act=1
      }
      in_blk=0; active=0; dev=""
    }
    /^Output thread / {
      flush_blk()
      seen_thread=1; in_blk=1; active=0; dev=""
      next
    }
    in_blk && /Standby: no/ { active=1 }
    in_blk && /Output devices:/ { dev=$0 }
    in_blk && /Local log:/ { flush_blk() }
    END {
      flush_blk()
      if (!seen_thread) print "unknown"
      else if (usb_act && (bt_act || other_act)) print "mixed"
      else if (bt_act) print "bt"
      else if (other_act) print "other"
      else if (usb_act) print "usb"
      else print "idle"
    }
  ' "$AF_FILE"
}

verify_mixer_148() {
  printf '%s\n' "$1" | run_awk '
    {
      sub(/\(.*$/, "")
      gsub(/,/, " ")
      c=0
      for (i=1; i<=NF; i++) if ($i == "148") c++
      if (c >= 2) ok=1
    }
    END { exit !ok }
  '
}

# --- Безопасное управление процессом S12Peq (PID + starttime) ---
get_proc_starttime() {
  [ -r "/proc/$1/stat" ] || return 1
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

# --- Транзакционное сохранение и восстановление системных настроек (с таймаутом) ---
read_setting_raw() {
  if ! RS_VAL="$(run_timeout 4 "$SETTINGS_BIN" get "$1" "$2" 2>/dev/null)"; then
    return 1
  fi
  if [ -z "$RS_VAL" ] || [ "$RS_VAL" = "null" ]; then
    echo "__UNSET__"
  else
    echo "$RS_VAL"
  fi
  return 0
}

write_setting_exact() {
  if [ "$3" = "__UNSET__" ]; then
    run_timeout 4 "$SETTINGS_BIN" delete "$1" "$2" >/dev/null 2>&1
  else
    run_timeout 4 "$SETTINGS_BIN" put "$1" "$2" "$3" >/dev/null 2>&1
  fi
}

read_kv_file() {
  RKV_LINE="$(grep "^${2}=" "$1" 2>/dev/null | head -n 1 || true)"
  if [ -z "$RKV_LINE" ]; then
    echo "__UNSET__"
  else
    printf '%s\n' "${RKV_LINE#*=}" | tr -d "'"
  fi
}

begin_dac_settings_tx() {
  mkdir -p "$STATE" || return 1
  if [ ! -f "$STATE/settings_tx.pending" ]; then
    O_DIRAC="$(read_setting_raw system oplus_customize_dirac_sound_effect)" || { log_msg "ОШИБКА: не удалось прочитать dirac (транзакция отменена)"; return 1; }
    O_GEQ="$(read_setting_raw system system_dolby_geq_state)" || { log_msg "ОШИБКА: не удалось прочитать dolby_geq (транзакция отменена)"; return 1; }
    O_HOLO="$(read_setting_raw secure holo_audio_switch)" || { log_msg "ОШИБКА: не удалось прочитать holo (транзакция отменена)"; return 1; }
    O_SAFE="$(read_setting_raw global audio_safe_volume_state)" || { log_msg "ОШИБКА: не удалось прочитать safe_vol (транзакция отменена)"; return 1; }
    SNAP_TMP="$STATE/orig_settings.env.tmp.$$"
    if ! {
      printf 'ORIG_DIRAC=%s\n' "$O_DIRAC"
      printf 'ORIG_GEQ=%s\n' "$O_GEQ"
      printf 'ORIG_HOLO=%s\n' "$O_HOLO"
      printf 'ORIG_SAFE=%s\n' "$O_SAFE"
    } > "$SNAP_TMP"; then
      rm -f "$SNAP_TMP"
      log_msg "ОШИБКА: не удалось записать снимок orig_settings.env (настройки не изменены)"
      return 1
    fi
    if ! mv "$SNAP_TMP" "$STATE/orig_settings.env"; then
      rm -f "$SNAP_TMP"
      log_msg "ОШИБКА: не удалось сохранить orig_settings.env (настройки не изменены)"
      return 1
    fi
    if ! atomic_write "$STATE/settings_tx.pending" "1"; then
      rm -f "$STATE/orig_settings.env"
      log_msg "ОШИБКА: не удалось создать маркер settings_tx.pending (настройки не изменены)"
      return 1
    fi
    log_msg "Открыта транзакция настроек: dirac=$O_DIRAC geq=$O_GEQ holo=$O_HOLO safe_vol=$O_SAFE"
  fi

  TX_ERR=0
  run_timeout 4 "$SETTINGS_BIN" put system oplus_customize_dirac_sound_effect 0 >/dev/null 2>&1 || TX_ERR=1
  run_timeout 4 "$SETTINGS_BIN" put system system_dolby_geq_state 0 >/dev/null 2>&1 || TX_ERR=1
  run_timeout 4 "$SETTINGS_BIN" put secure holo_audio_switch 0 >/dev/null 2>&1 || TX_ERR=1
  run_timeout 4 "$SETTINGS_BIN" put global audio_safe_volume_state 2 >/dev/null 2>&1 || TX_ERR=1
  if [ "$TX_ERR" -ne 0 ]; then
    log_msg "ПРЕДУПРЕЖДЕНИЕ: часть системных флагов Oplus/safe_vol не применилась"
  fi
  return "$TX_ERR"
}

restore_orig_settings() {
  if [ ! -f "$STATE/settings_tx.pending" ] && [ ! -f "$STATE/orig_settings.env" ]; then
    return 0
  fi
  if [ ! -f "$STATE/orig_settings.env" ]; then
    log_msg "ПРЕДУПРЕЖДЕНИЕ: найден маркер транзакции без файла снимка orig_settings.env"
    rm -f "$STATE/settings_tx.pending"
    return 1
  fi

  ORIG_DIRAC="$(read_kv_file "$STATE/orig_settings.env" ORIG_DIRAC)"
  ORIG_GEQ="$(read_kv_file "$STATE/orig_settings.env" ORIG_GEQ)"
  ORIG_HOLO="$(read_kv_file "$STATE/orig_settings.env" ORIG_HOLO)"
  ORIG_SAFE="$(read_kv_file "$STATE/orig_settings.env" ORIG_SAFE)"

  REST_ERR=0
  write_setting_exact system oplus_customize_dirac_sound_effect "$ORIG_DIRAC" || REST_ERR=1
  write_setting_exact system system_dolby_geq_state "$ORIG_GEQ" || REST_ERR=1
  write_setting_exact secure holo_audio_switch "$ORIG_HOLO" || REST_ERR=1
  write_setting_exact global audio_safe_volume_state "$ORIG_SAFE" || REST_ERR=1

  if [ "$REST_ERR" -eq 0 ]; then
    rm -f "$STATE/settings_tx.pending" "$STATE/orig_settings.env"
    log_msg "Транзакция настроек закрыта: исходные значения восстановлены"
    return 0
  fi
  log_msg "ОШИБКА: не удалось восстановить часть настроек, снимок сохранён для повтора"
  return 1
}

test_overlays_dry_run() {
  echo "=== Диагностика ODM-оверлеев (dry-run) ==="
  if is_our_mount "$SRC_FX" || is_our_mount "$SRC_POL" || is_our_mount "$SRC_VOL"; then
    echo "[ИНФО] Оверлеи уже смонтированы поверх /odm. Живой dry-run невозможен поверх патченых файлов."
    if [ -f "$STATE/build.sig" ]; then
      echo "--- Сохранённая сигнатура исходников (build.sig) ---"
      cat "$STATE/build.sig"
    fi
    return 0
  fi
  DR_DIR="$RUN/dry_run"
  rm -rf "$DR_DIR"
  mkdir -p "$DR_DIR/state" "$DR_DIR/patched"
  if (
    STATE="$DR_DIR/state"
    PATCH_DIR="$DR_DIR/patched"
    LOG="$DR_DIR/dry_run.log"
    DST_FX="$DR_DIR/patched/audio_effects_config.xml"
    DST_POL="$DR_DIR/patched/audio_module_config_primary.xml"
    DST_VOL="$DR_DIR/patched/default_volume_tables.xml"
    generate_overlays
  ); then
    cat "$DR_DIR/dry_run.log" 2>/dev/null || true
    echo "[ОК] Все 3 оверлея успешно сгенерированы и прошли валидацию на текущем /odm"
    rm -rf "$DR_DIR"
    return 0
  else
    cat "$DR_DIR/dry_run.log" 2>/dev/null || true
    echo "[ОШИБКА] Генерация на текущем /odm не прошла валидацию"
    rm -rf "$DR_DIR"
    return 1
  fi
}
