#!/bin/sh
set -e

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
WORK="$ROOT/build/test_run"
rm -rf "$WORK"
mkdir -p "$WORK/state" "$WORK/patched" "$WORK/mock"

echo "=== 1. Тест валидной генерации XML-оверлеев ==="
STATE="$WORK/state" \
PATCH_DIR="$WORK/patched" \
LOG="$WORK/test.log" \
SRC_FX="$ROOT/tests/fixtures/audio_effects_config.xml" \
SRC_POL="$ROOT/tests/fixtures/audio_module_config_primary.xml" \
SRC_VOL="$ROOT/tests/fixtures/default_volume_tables.xml" \
DST_FX="$WORK/patched/audio_effects_config.xml" \
DST_POL="$WORK/patched/audio_module_config_primary.xml" \
DST_VOL="$WORK/patched/default_volume_tables.xml" \
sh -c ". '$ROOT/module/common.sh' && generate_overlays"

python3 - "$WORK/patched" <<'PY'
import sys, xml.etree.ElementTree as ET
base = sys.argv[1]

fx = ET.tostring(ET.parse(f"{base}/audio_effects_config.xml").getroot(), encoding="unicode")
assert "oplusaudiox" not in fx and "oplus_audiox_sw" not in fx, "AudioX не удалён"
assert "dynamics_processing" in fx, "DynamicsProcessing потерян"

pol = ET.tostring(ET.parse(f"{base}/audio_module_config_primary.xml").getroot(), encoding="unicode")
assert "48000 96000" in pol, "96 кГц не добавлены в deep_buffer_out"
assert "INT_24_BIT" in pol, "24 бит не добавлены на USB"
assert "spatializer" not in pol, "spatializer не удалён с USB"

vol_root = ET.parse(f"{base}/default_volume_tables.xml").getroot()
usb_ref = vol_root.find(".//reference[@name='DEFAULT_MEDIA_VOLUME_CURVE_USB_HEADSET']")
assert usb_ref is not None, "USB reference не найден"
pts = [p.text for p in usb_ref.findall("point")]
assert "80,0" in pts and "80,-150" not in pts, "USB кривая 0.0 дБ не применилась"
assert vol_root.find(".//reference[@name='DEFAULT_MEDIA_VOLUME_CURVE_SPEAKER']") is not None, "Кривая динамика повреждена"
print("[ОК] Все 3 XML валидны по ElementTree")
PY

echo "=== 2. Edge-case тест XML (однострочный комментарий, дубли INT_16_BIT, без spatializer) ==="
STATE="$WORK/state_edge" \
PATCH_DIR="$WORK/patched_edge" \
LOG="$WORK/test_edge.log" \
SRC_FX="$ROOT/tests/fixtures/audio_effects_config.xml" \
SRC_POL="$ROOT/tests/fixtures/edge_audio_module_config.xml" \
SRC_VOL="$ROOT/tests/fixtures/default_volume_tables.xml" \
DST_FX="$WORK/patched_edge/audio_effects_config.xml" \
DST_POL="$WORK/patched_edge/audio_module_config_primary.xml" \
DST_VOL="$WORK/patched_edge/default_volume_tables.xml" \
sh -c ". '$ROOT/module/common.sh' && generate_overlays"

python3 - "$WORK/patched_edge/audio_module_config_primary.xml" <<'PY'
import sys, xml.etree.ElementTree as ET
root = ET.parse(sys.argv[1]).getroot()
spk = root.find(".//devicePort[@tagName='speaker']")
usb = root.find(".//devicePort[@tagName='usb_headset']")
assert len(spk.findall("profile")) == 1, "Комментарий повредил speaker!"
assert len(usb.findall("profile")) == 2, f"Ожидалось ровно 2 профиля (16+24 бит) без дублей, получено {len(usb.findall('profile'))}"
print("[ОК] Однострочный комментарий, дубли INT_16_BIT и отсутствие spatializer обработаны чисто")
PY

echo "=== 3. Негативный тест повреждённого XML (должен отклоняться) ==="
if STATE="$WORK/state_bad" \
   PATCH_DIR="$WORK/patched_bad" \
   LOG="$WORK/test_bad.log" \
   SRC_FX="$ROOT/tests/fixtures/broken_audio_effects.xml" \
   SRC_POL="$ROOT/tests/fixtures/audio_module_config_primary.xml" \
   SRC_VOL="$ROOT/tests/fixtures/default_volume_tables.xml" \
   DST_FX="$WORK/patched_bad/audio_effects_config.xml" \
   DST_POL="$WORK/patched_bad/audio_module_config_primary.xml" \
   DST_VOL="$WORK/patched_bad/default_volume_tables.xml" \
   sh -c ". '$ROOT/module/common.sh' && generate_overlays"; then
  echo "[ОШИБКА] Повреждённый XML ошибочно прошёл валидацию!"
  exit 1
fi
echo "[ОК] Повреждённый XML корректно отклонён"

echo "=== 4. Тест парсера маршрутов AudioFlinger (6 сценариев) ==="
check_route() {
  FIX="$1"
  EXP="$2"
  GOT="$(sh -c ". '$ROOT/module/common.sh' && detect_audio_route_from_file '$FIX'")"
  if [ "$GOT" != "$EXP" ]; then
    echo "[ОШИБКА] $FIX: ожидалось '$EXP', получено '$GOT'"
    exit 1
  fi
  echo "[ОК] $(basename "$FIX") -> $GOT"
}

check_route "$ROOT/tests/fixtures/af_route_usb.txt" "usb"
check_route "$ROOT/tests/fixtures/af_route_bt.txt" "bt"
check_route "$ROOT/tests/fixtures/af_route_other_fast.txt" "other"
check_route "$ROOT/tests/fixtures/af_route_mixed.txt" "mixed"
check_route "$ROOT/tests/fixtures/af_route_idle.txt" "idle"
check_route "$ROOT/tests/fixtures/af_route_empty.txt" "unknown"

echo "=== 5. Тест проверки обоих каналов микшера ==="
sh -c ". '$ROOT/module/common.sh' && verify_mixer_148 'PCM Playback Volume: 148, 148 (range 0->148)'"
if sh -c ". '$ROOT/module/common.sh' && verify_mixer_148 'PCM Playback Volume: 148, 120 (range 0->148)'"; then
  echo "[ОШИБКА] Разбаланс каналов 148/120 ошибочно принят!"
  exit 1
fi
echo "[ОК] Проверка микшера 148/148 работает точно"

echo "=== 6. Тест транзакции сохранения и восстановления настроек ==="
MOCK_DB="$WORK/mock/settings.db"
MOCK_BIN="$WORK/mock/settings"
cat <<'MEOF' > "$MOCK_DB"
system:oplus_customize_dirac_sound_effect=0
system:system_dolby_geq_state=1
global:audio_safe_volume_state=3
MEOF

cat <<'SEOF' > "$MOCK_BIN"
#!/bin/sh
DB="$MOCK_SETTINGS_DB"
OP="$1"; NS="$2"; KEY="$3"; VAL="$4"
K="${NS}:${KEY}"
case "$OP" in
  get)
    LINE="$(grep "^${K}=" "$DB" 2>/dev/null | head -n 1 || true)"
    if [ -n "$LINE" ]; then
      printf '%s\n' "${LINE#*=}"
    else
      echo "null"
    fi
    ;;
  put)
    grep -v "^${K}=" "$DB" > "${DB}.tmp" 2>/dev/null || true
    printf '%s=%s\n' "$K" "$VAL" >> "${DB}.tmp"
    mv "${DB}.tmp" "$DB"
    ;;
  delete)
    grep -v "^${K}=" "$DB" > "${DB}.tmp" 2>/dev/null || true
    mv "${DB}.tmp" "$DB"
    ;;
esac
SEOF
chmod 0755 "$MOCK_BIN"

MOCK_SETTINGS_DB="$MOCK_DB" STATE="$WORK/tx_state" LOG="$WORK/tx.log" SETTINGS_BIN="$MOCK_BIN" sh -c "
  set -e
  . '$ROOT/module/common.sh'
  begin_dac_settings_tx
  [ -f \"\$STATE/settings_tx.pending\" ]
  [ \"\$(read_setting_raw system oplus_customize_dirac_sound_effect)\" = '0' ]
  [ \"\$(read_setting_raw secure holo_audio_switch)\" = '0' ]
  restore_orig_settings
  [ ! -f \"\$STATE/settings_tx.pending\" ]
  [ ! -f \"\$STATE/orig_settings.env\" ]
  [ \"\$(read_setting_raw system oplus_customize_dirac_sound_effect)\" = '0' ]
  [ \"\$(read_setting_raw system system_dolby_geq_state)\" = '1' ]
  [ \"\$(read_setting_raw secure holo_audio_switch)\" = '__UNSET__' ]
  [ \"\$(read_setting_raw global audio_safe_volume_state)\" = '3' ]
"
echo "[ОК] Транзакция настроек сохраняет, восстанавливает (включая __UNSET__) и очищает маркер"

echo "=== 7. Тест формата громкости ColorOS 17 (<volumes>) ==="
STATE="$WORK/state_cos17" \
PATCH_DIR="$WORK/patched_cos17" \
LOG="$WORK/test_cos17.log" \
SRC_FX="$ROOT/tests/fixtures/audio_effects_config.xml" \
SRC_POL="$ROOT/tests/fixtures/audio_module_config_primary.xml" \
SRC_VOL="$ROOT/tests/fixtures/coloros17_volume_tables.xml" \
DST_FX="$WORK/patched_cos17/audio_effects_config.xml" \
DST_POL="$WORK/patched_cos17/audio_module_config_primary.xml" \
DST_VOL="$WORK/patched_cos17/default_volume_tables.xml" \
sh -c ". '$ROOT/module/common.sh' && generate_overlays"

python3 - "$WORK/patched_cos17/default_volume_tables.xml" <<'PY'
import sys, xml.etree.ElementTree as ET
root = ET.parse(sys.argv[1]).getroot()
assert root.tag == "volumes", f"Ожидался корневой тег <volumes>, получен {root.tag}"
usb_ref = root.find(".//reference[@name='DEFAULT_MEDIA_VOLUME_CURVE_USB_HEADSET']")
assert "80,0" in [p.text for p in usb_ref.findall("point")]
print("[ОК] Формат ColorOS 17 (<volumes>) валиден и пропатчен")
PY

echo "=== 8. Тесты v3.5 (мульти-устройства, комментарий AudioX, отказ транзакции, read_kv_file) ==="
check_route "$ROOT/tests/fixtures/af_route_multidev.txt" "mixed"

if STATE="$WORK/state_cmt" \
   PATCH_DIR="$WORK/patched_cmt" \
   LOG="$WORK/test_cmt.log" \
   SRC_FX="$ROOT/tests/fixtures/commented_audio_effects.xml" \
   SRC_POL="$ROOT/tests/fixtures/audio_module_config_primary.xml" \
   SRC_VOL="$ROOT/tests/fixtures/default_volume_tables.xml" \
   DST_FX="$WORK/patched_cmt/audio_effects_config.xml" \
   DST_POL="$WORK/patched_cmt/audio_module_config_primary.xml" \
   DST_VOL="$WORK/patched_cmt/default_volume_tables.xml" \
   sh -c ". '$ROOT/module/common.sh' && generate_overlays"; then
  echo "[ОШИБКА] Закомментированный AudioX ошибочно засчитан как удаление!"
  exit 1
fi
echo "[ОК] Закомментированный AudioX корректно отклонён"

FAIL_BIN="$WORK/mock/settings_fail"
cat <<'FEOF' > "$FAIL_BIN"
#!/bin/sh
exit 1
FEOF
chmod 0755 "$FAIL_BIN"

if STATE="$WORK/tx_fail" LOG="$WORK/tx_fail.log" SETTINGS_BIN="$FAIL_BIN" \
   sh -c ". '$ROOT/module/common.sh' && begin_dac_settings_tx"; then
  echo "[ОШИБКА] Сбой чтения settings не прервал транзакцию!"
  exit 1
fi
[ ! -f "$WORK/tx_fail/orig_settings.env" ] && [ ! -f "$WORK/tx_fail/settings_tx.pending" ]
echo "[ОК] Сбой чтения settings безопасно отменяет транзакцию без артефактов"

mkdir -p "$WORK/kv_test"
printf "ORIG_DIRAC='1'\nORIG_HOLO=__UNSET__\n" > "$WORK/kv_test/orig.env"
sh -c "
  set -e
  . '$ROOT/module/common.sh'
  [ \"\$(read_kv_file '$WORK/kv_test/orig.env' ORIG_DIRAC)\" = '1' ]
  [ \"\$(read_kv_file '$WORK/kv_test/orig.env' ORIG_HOLO)\" = '__UNSET__' ]
"
echo "[ОК] Безопасное чтение orig_settings.env (без sourcing) работает"
