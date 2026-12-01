# Техническая архитектура модуля

Документ описывает устройство аудиотракта **OnePlus 15 (SM8850 / платформа `canoe`, ColorOS 17 / Android 17)** и принципы работы модуля **v3.0**.

## 1. Особенности аудиостека ColorOS 17

- **Полный переход на AIDL Audio HAL:** сервисы `android.hardware.audio.core.IModule/*` и `android.hardware.audio.effect.IFactory/default` работают поверх AIDL (`libaudiocorehal.qti.so` + Qualcomm PAL/AGM). Устаревшие HIDL-эффекты несовместимы и приводят к падению `audioserver`.
- **Маршрутизация USB через Primary HAL:** вывод на `AUDIO_DEVICE_OUT_USB_HEADSET` обслуживается не классическим `/vendor/etc/usb_audio_policy_configuration.xml`, а конфигом `/odm/etc/audio/audio_module_config_primary.xml` через Qualcomm ADSP USB Offload.
- **Раздельный раздел `/odm` (`erofs`):** в KernelSU 3.x без метамодуля папка `system/odm/` игнорируется, поэтому модуль применяет точечный `mount --bind` в `post-fs-data.sh` с копированием SELinux-контекста исходных файлов.

## 2. Три динамических ODM-оверлея (`post-fs-data.sh`)

При старте системы до запуска `audioserver` проверяются контрольные суммы `SHA-256` стоковых файлов. При первом запуске или после OTA-обновления ColorOS патчи генерируются заново:

1. **`/odm/etc/audio_effects_config.xml`**
   Удаляются строки подключения `oplus_audiox_sw` / `oplusaudiox` (`libOplusAudioxAidl.so`). Нативный `libdynamicsprocessingaidl.so` остаётся нетронутым для встроенного PEQ.
2. **`/odm/etc/audio/audio_module_config_primary.xml`**
   - В `deep_buffer_out` открывается профиль `48000 96000` (`INT_24_BIT`). Встроенные динамики остаются на своих штатных `48000 Гц`, а USB-выход переходит на `96000 Гц / 24 бит`.
   - В `usb_device_out` и `usb_headset` добавляется 24-битный профиль до `192000 Гц`.
   - Из маршрутов USB убирается `spatializer` (динамики и Bluetooth не затрагиваются).
3. **`/odm/etc/audio/default_volume_tables.xml`**
   В таблице `DEFAULT_MEDIA_VOLUME_CURVE_USB_HEADSET` верхняя точка громкости `80` поднимается со стоковых `-150` (`-1.5 дБ`) до `0` (`0.0 дБ`) с более плавным распределением шагов в верхней зоне.

## 3. Системные свойства (`system.prop`)

- `af.resampler.quality=7` — включает `AudioResamplerDyn` в режиме `DYN_HIGH_QUALITY` (32-битный float Kaiser sinc). Важно: значения `1..4` (`AudioResamplerSinc`) поддерживают только 16 бит и вызывают падение `audioserver` на 24-битном тракте ColorOS 17.
- `audio.safemedia.bypass=true` — отключает искусственное ограничение громкости Android.
- `ro.audio.flinger_standbytime_ms=8000` — удерживает USB-поток открытым 8 секунд вместо 1 секунды, сокращая повторную инициализацию UAC2-интерфейса на паузах и переключениях треков.

## 4. Фоновый демон и встроенный PEQ (`service.sh` + `s12peq.dex`)

1. **Watchdog:** через 15 секунд после завершения загрузки проверяет состояние `init.svc.audioserver` и отзывчивость `dumpsys media.audio_flinger`. При сбое создаёт файл `disable`, размонтирует оверлеи и перезапускает `audioserver`.
2. **Горячее подключение ЦАПа:** отслеживает появление устройства `3302:3344` в `/sys/bus/usb/devices/*`:
   - при подключении обнуляет программные флаги Oplus (`dirac`, `dolby_geq`, `holo`), отключает `power/control` autosuspend у донгла и родительского хаба, фиксирует `tinymix` в `148/148` (`0.0 дБ`) и запускает `s12peq.dex`;
   - при отключении немедленно завершает `S12Peq` и возвращает заводские флаги динамиков (`1`).
3. **Встроенный PEQ (`S12Peq.java`):** запускается через системный `/system/bin/app_process64`, аналитически рассчитывает АЧХ заданных фильтров (`PK`, `LSC`, `HSC`) на 32 логарифмических полосах (`25 Гц – 22 кГц`) и применяет их через `DynamicsProcessing` на глобальной сессии `0` (поток `AudioOut_25`).

## 5. Правило перезагрузки

Перед перезагрузкой смартфона отключайте DT01 PRO от USB-порта. Если оставить донгл подключённым во время старта ядра, USB-аудиодрайвер может перехватить слот `card0` раньше встроенного кодека `canoemtpsndcard`.
