#!/system/bin/sh
/system/bin/settings put system oplus_customize_dirac_sound_effect 1 2>/dev/null || true
/system/bin/settings put system system_dolby_geq_state 1 2>/dev/null || true
/system/bin/settings put secure holo_audio_switch 1 2>/dev/null || true
rm -f /data/adb/ksu/bin/s12audio /data/data/com.termux/files/usr/bin/s12audio
rm -rf /data/adb/s12audio
