import android.media.audiofx.AudioEffect;
import android.media.audiofx.DynamicsProcessing;
import java.io.BufferedReader;
import java.io.FileReader;
import java.util.Locale;

public class S12Peq {
    private static final int EXIT_ARGS = 1;
    private static final int EXIT_RUNTIME = 2;
    private static final int EXIT_PRESET = 3;
    private static final int EXIT_CONTROL_LOST = 4;

    private static final int MAX_FILTERS = 32;
    private static final double MIN_PREAMP_DB = -24.0;
    private static final double[] CUTOFFS = {
        25, 32, 40, 50, 63, 80, 100, 125,
        160, 200, 250, 315, 400, 500, 630, 800,
        1000, 1300, 1650, 2100, 2650, 3400, 4200, 5000,
        6100, 7200, 8900, 10800, 13000, 15500, 18500, 22000
    };

    private static volatile boolean running = true;
    private static volatile DynamicsProcessing activeDp = null;

    private static double parseFiniteDouble(String token, String name, double min, double max, int lineNo) {
        final double val;
        try {
            val = Double.parseDouble(token);
        } catch (NumberFormatException e) {
            throw new IllegalArgumentException("Строка " + lineNo + ": некорректное число для " + name + " (" + token + ")");
        }
        if (Double.isNaN(val) || Double.isInfinite(val)) {
            throw new IllegalArgumentException("Строка " + lineNo + ": недопустимое значение NaN/Infinity для " + name);
        }
        if (val < min || val > max) {
            throw new IllegalArgumentException(
                String.format(Locale.US, "Строка %d: %s=%.3f вне диапазона [%.1f..%.1f]", lineNo, name, val, min, max)
            );
        }
        return val;
    }

    private static double evalFilterDb(int type, double fc, double gainDb, double q, double f) {
        if (Math.abs(gainDb) < 1e-6) return 0.0;
        double A = Math.pow(10.0, gainDb / 40.0);
        double u = f / fc;
        double u2 = u * u;
        double mag2;
        if (type == 1) { // PK
            double t = 1.0 - u2;
            double num = t * t + (A * u / q) * (A * u / q);
            double den = t * t + (u / (A * q)) * (u / (A * q));
            mag2 = num / den;
        } else if (type == 2) { // LSC
            double mid = (A * u2) / (q * q);
            double num = (A - u2) * (A - u2) + mid;
            double den = (1.0 - A * u2) * (1.0 - A * u2) + mid;
            mag2 = (A * A) * (num / den);
        } else { // HSC
            double mid = (A * u2) / (q * q);
            double num = (1.0 - A * u2) * (1.0 - A * u2) + mid;
            double den = (A - u2) * (A - u2) + mid;
            mag2 = (A * A) * (num / den);
        }
        if (Double.isNaN(mag2) || Double.isInfinite(mag2)) {
            return 0.0;
        }
        return 10.0 * Math.log10(Math.max(mag2, 1e-12));
    }

    private static double evalTotalDb(int[] fType, double[] fFc, double[] fGain, double[] fQ, int fCount, double f) {
        double total = 0.0;
        for (int k = 0; k < fCount; k++) {
            total += evalFilterDb(fType[k], fFc[k], fGain[k], fQ[k], f);
        }
        return total;
    }

    private static void safeRelease() {
        DynamicsProcessing dp = activeDp;
        activeDp = null;
        if (dp != null) {
            try {
                dp.setEnabled(false);
            } catch (Throwable ignored) {
            }
            try {
                dp.release();
            } catch (Throwable ignored) {
            }
        }
    }

    public static void main(String[] args) {
        boolean validateOnly = false;
        String peqPath;
        int sessionId = 0;

        if (args.length == 2 && "--validate-only".equals(args[0])) {
            validateOnly = true;
            peqPath = args[1];
        } else if (args.length >= 2) {
            peqPath = args[0];
            try {
                sessionId = Integer.parseInt(args[1]);
            } catch (NumberFormatException e) {
                System.err.println("S12PEQ_ERR некорректный id_сессии: " + args[1]);
                System.exit(EXIT_ARGS);
                return;
            }
        } else {
            System.err.println("Использование: S12Peq <файл_пресета> <id_сессии> | S12Peq --validate-only <файл_пресета>");
            System.exit(EXIT_ARGS);
            return;
        }

        double preamp = 0.0;
        int[] fType = new int[MAX_FILTERS];
        double[] fFc = new double[MAX_FILTERS];
        double[] fGain = new double[MAX_FILTERS];
        double[] fQ = new double[MAX_FILTERS];
        int fCount = 0;

        // 1. Строгий разбор и валидация пресета до запуска DSP
        BufferedReader br = null;
        try {
            br = new BufferedReader(new FileReader(peqPath));
            String line;
            int lineNo = 0;
            while ((line = br.readLine()) != null) {
                lineNo++;
                line = line.trim();
                if (line.isEmpty() || line.startsWith("#")) continue;

                String[] p = line.split("\\s+");
                if (p[0].equalsIgnoreCase("Preamp:")) {
                    if (p.length < 2) {
                        throw new IllegalArgumentException("Строка " + lineNo + ": отсутствует значение Preamp");
                    }
                    preamp = parseFiniteDouble(p[1], "Preamp", MIN_PREAMP_DB, 12.0, lineNo);
                } else if (p[0].equalsIgnoreCase("Filter")) {
                    if (p.length < 3) {
                        throw new IllegalArgumentException("Строка " + lineNo + ": неполная строка Filter");
                    }
                    if (p[2].equalsIgnoreCase("OFF")) {
                        continue;
                    }
                    if (!p[2].equalsIgnoreCase("ON")) {
                        throw new IllegalArgumentException("Строка " + lineNo + ": ожидалось ON или OFF, получено " + p[2]);
                    }
                    if (p.length < 12
                            || !p[4].equalsIgnoreCase("Fc")
                            || !p[6].equalsIgnoreCase("Hz")
                            || !p[7].equalsIgnoreCase("Gain")
                            || !p[9].equalsIgnoreCase("dB")
                            || !p[10].equalsIgnoreCase("Q")) {
                        throw new IllegalArgumentException("Строка " + lineNo + ": неверный формат Filter (ожидается: Filter N: ON PK|LSC|HSC Fc <Hz> Hz Gain <dB> dB Q <Q>)");
                    }

                    int type;
                    if (p[3].equalsIgnoreCase("PK")) {
                        type = 1;
                    } else if (p[3].equalsIgnoreCase("LSC")) {
                        type = 2;
                    } else if (p[3].equalsIgnoreCase("HSC")) {
                        type = 3;
                    } else {
                        throw new IllegalArgumentException("Строка " + lineNo + ": неизвестный тип фильтра '" + p[3] + "' (допустимы PK, LSC, HSC)");
                    }

                    if (fCount >= MAX_FILTERS) {
                        throw new IllegalArgumentException("Строка " + lineNo + ": превышен лимит в " + MAX_FILTERS + " фильтров");
                    }

                    fType[fCount] = type;
                    fFc[fCount] = parseFiniteDouble(p[5], "Fc", 10.0, 24000.0, lineNo);
                    fGain[fCount] = parseFiniteDouble(p[8], "Gain", -24.0, 24.0, lineNo);
                    fQ[fCount] = parseFiniteDouble(p[11], "Q", 0.1, 20.0, lineNo);
                    fCount++;
                } else {
                    throw new IllegalArgumentException("Строка " + lineNo + ": неизвестная директива '" + p[0] + "'");
                }
            }
        } catch (IllegalArgumentException e) {
            System.out.println("S12PEQ_PRESET_ERR " + e.getMessage());
            System.out.flush();
            System.exit(EXIT_PRESET);
            return;
        } catch (Throwable t) {
            System.out.println("S12PEQ_PRESET_ERR ошибка чтения файла " + peqPath + ": " + t.getMessage());
            System.out.flush();
            System.exit(EXIT_PRESET);
            return;
        } finally {
            if (br != null) {
                try {
                    br.close();
                } catch (Throwable ignored) {
                }
            }
        }

        // 2. Расчёт 32 полос и строгий расчёт суммарного пика (защита от перегрузки)
        int nBands = CUTOFFS.length;
        double[] bandGains = new double[nBands];
        double maxBoostDb = 0.0;

        for (int i = 0; i < nBands; i++) {
            double center = (i == 0) ? 20.0 : Math.sqrt(CUTOFFS[i - 1] * CUTOFFS[i]);
            double db = evalTotalDb(fType, fFc, fGain, fQ, fCount, center);
            bandGains[i] = db;
            if (db > maxBoostDb) maxBoostDb = db;
        }

        double logMin = Math.log(20.0);
        double logMax = Math.log(22000.0);
        for (int s = 0; s < 200; s++) {
            double f = Math.exp(logMin + (logMax - logMin) * s / 199.0);
            double db = evalTotalDb(fType, fFc, fGain, fQ, fCount, f);
            if (db > maxBoostDb) maxBoostDb = db;
        }

        double requiredPreamp = -maxBoostDb;
        if (requiredPreamp < MIN_PREAMP_DB) {
            System.out.println(String.format(
                    Locale.US,
                    "S12PEQ_PRESET_ERR суммарный подъём АЧХ (+%.2f дБ) превышает доступный запас предусиления (%.1f дБ)",
                    maxBoostDb, MIN_PREAMP_DB
            ));
            System.out.flush();
            System.exit(EXIT_PRESET);
            return;
        }

        double effectivePreamp = preamp;
        boolean autoClamped = false;
        if (effectivePreamp + maxBoostDb > 0.05) {
            effectivePreamp = requiredPreamp;
            autoClamped = true;
        }

        if (validateOnly) {
            System.out.println(String.format(
                    Locale.US,
                    "S12PEQ_VALID преамп=%.2f пик=%.2f автозапас=%s фильтров=%d",
                    effectivePreamp, maxBoostDb, autoClamped ? "да" : "нет", fCount
            ));
            System.out.flush();
            System.exit(0);
            return;
        }

        // 3. Применение эффекта и верификация контроля
        Runtime.getRuntime().addShutdownHook(new Thread(new Runnable() {
            @Override
            public void run() {
                running = false;
                safeRelease();
            }
        }));

        try {
            DynamicsProcessing.Eq preEq = new DynamicsProcessing.Eq(true, true, nBands);
            for (int i = 0; i < nBands; i++) {
                preEq.setBand(i, new DynamicsProcessing.EqBand(true, (float) CUTOFFS[i], (float) bandGains[i]));
            }

            DynamicsProcessing.Config cfg = new DynamicsProcessing.Config.Builder(
                    DynamicsProcessing.VARIANT_FAVOR_FREQUENCY_RESOLUTION,
                    2, true, nBands, false, 0, false, 0, false)
                    .setPreferredFrameDuration(10.0f)
                    .setInputGainAllChannelsTo((float) effectivePreamp)
                    .setPreEqAllChannelsTo(preEq)
                    .build();

            DynamicsProcessing dp = new DynamicsProcessing(0, sessionId, cfg);
            activeDp = dp;

            int rc = dp.setEnabled(true);
            boolean enabled = dp.getEnabled();
            boolean control = dp.hasControl();
            int effectId = dp.getId();

            if (rc != AudioEffect.SUCCESS || !enabled || !control) {
                System.out.println("S12PEQ_ERR сессия=" + sessionId + " effectId=" + effectId
                        + " rc=" + rc + " активен=" + enabled + " контроль=" + control);
                System.out.flush();
                safeRelease();
                System.exit(EXIT_RUNTIME);
                return;
            }

            System.out.println(String.format(
                    Locale.US,
                    "S12PEQ_OK сессия=%d effectId=%d активен=true контроль=true rc=0 преамп=%.2f пик=%.2f автозапас=%s фильтров=%d",
                    sessionId, effectId, effectivePreamp, maxBoostDb, autoClamped ? "да" : "нет", fCount
            ));
            System.out.flush();

            while (running) {
                Thread.sleep(5000L);
                if (!running) break;
                if (!dp.getEnabled() || !dp.hasControl()) {
                    System.out.println("S12PEQ_LOST сессия=" + sessionId + " effectId=" + effectId
                            + " активен=" + dp.getEnabled() + " контроль=" + dp.hasControl());
                    System.out.flush();
                    safeRelease();
                    System.exit(EXIT_CONTROL_LOST);
                    return;
                }
            }
            safeRelease();
        } catch (InterruptedException e) {
            safeRelease();
        } catch (Throwable t) {
            System.out.println("S12PEQ_ERR сессия=" + sessionId + " ошибка=" + t);
            t.printStackTrace(System.out);
            System.out.flush();
            safeRelease();
            System.exit(EXIT_RUNTIME);
        }
    }
}
