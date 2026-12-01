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

    private static String stripUnit(String token, String unit) {
        if (token.length() > unit.length()
                && token.regionMatches(true, token.length() - unit.length(), unit, 0, unit.length())) {
            return token.substring(0, token.length() - unit.length());
        }
        return token;
    }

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
                String.format(Locale.US, "Строка %d: %s=%.3f вне диапазона [%.2f..%.1f]", lineNo, name, val, min, max)
            );
        }
        return val;
    }

    // Точные аналитические передаточные функции 2-го порядка из RBJ Audio EQ Cookbook
    // в непрерывной s-области (s = j*f/fc, без частотного сжатия у границы Найквиста).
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
        } else if (type == 2) { // LSC / LS
            double mid = (A * u2) / (q * q);
            double num = (A - u2) * (A - u2) + mid;
            double den = (1.0 - A * u2) * (1.0 - A * u2) + mid;
            mag2 = (A * A) * (num / den);
        } else { // HSC / HS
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

    private static void assertNear(String name, double actual, double expected, double tol) {
        if (Math.abs(actual - expected) > tol) {
            throw new AssertionError(String.format(
                    Locale.US, "%s: получено %.4f дБ, ожидалось %.4f +- %.4f дБ", name, actual, expected, tol));
        }
    }

    private static void runSelfTest() {
        double qButter = 1.0 / Math.sqrt(2.0);
        assertNear("PK@fc", evalFilterDb(1, 1000.0, 6.0, 1.414, 1000.0), 6.0, 0.01);
        assertNear("PK@dc", evalFilterDb(1, 1000.0, 6.0, 1.414, 20.0), 0.0, 0.05);
        assertNear("PK@hf", evalFilterDb(1, 1000.0, 6.0, 1.414, 20000.0), 0.0, 0.05);

        assertNear("LSC@dc", evalFilterDb(2, 100.0, 6.0, qButter, 10.0), 6.0, 0.05);
        assertNear("LSC@fc", evalFilterDb(2, 100.0, 6.0, qButter, 100.0), 3.0, 0.01);
        assertNear("LSC@hf", evalFilterDb(2, 100.0, 6.0, qButter, 10000.0), 0.0, 0.05);

        assertNear("HSC@dc", evalFilterDb(3, 10000.0, -6.0, qButter, 100.0), 0.0, 0.05);
        assertNear("HSC@fc", evalFilterDb(3, 10000.0, -6.0, qButter, 10000.0), -3.0, 0.01);
        assertNear("HSC@hf", evalFilterDb(3, 10000.0, -6.0, qButter, 100000.0), -6.0, 0.05);

        System.out.println("S12PEQ_SELFTEST_OK (9/9 RBJ s-domain checks)");
        System.exit(0);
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

        if (args.length == 1 && "--self-test".equals(args[0])) {
            runSelfTest();
            return;
        }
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
                    String valTok = stripUnit(p[1], "dB");
                    preamp = parseFiniteDouble(valTok, "Preamp", MIN_PREAMP_DB, 12.0, lineNo);
                } else if (p[0].equalsIgnoreCase("Filter") || p[0].equalsIgnoreCase("Filter:")) {
                    int idx = p[0].equalsIgnoreCase("Filter:") ? 1 : 2;
                    if (p.length <= idx) {
                        throw new IllegalArgumentException("Строка " + lineNo + ": неполная строка Filter");
                    }
                    if (p[idx].equalsIgnoreCase("OFF")) {
                        continue;
                    }
                    if (!p[idx].equalsIgnoreCase("ON")) {
                        throw new IllegalArgumentException("Строка " + lineNo + ": ожидалось ON или OFF, получено " + p[idx]);
                    }
                    if (p.length <= idx + 1) {
                        throw new IllegalArgumentException("Строка " + lineNo + ": отсутствует тип фильтра");
                    }

                    String typeTok = p[idx + 1];
                    int type;
                    if (typeTok.equalsIgnoreCase("PK")) {
                        type = 1;
                    } else if (typeTok.equalsIgnoreCase("LSC") || typeTok.equalsIgnoreCase("LS")) {
                        type = 2;
                    } else if (typeTok.equalsIgnoreCase("HSC") || typeTok.equalsIgnoreCase("HS")) {
                        type = 3;
                    } else {
                        throw new IllegalArgumentException("Строка " + lineNo + ": неизвестный тип фильтра '" + typeTok + "' (допустимы PK, LSC/LS, HSC/HS)");
                    }

                    Double fcVal = null;
                    Double gainVal = null;
                    Double qVal = null;

                    int j = idx + 2;
                    while (j < p.length) {
                        if (p[j].equalsIgnoreCase("Fc") && j + 1 < p.length) {
                            fcVal = parseFiniteDouble(stripUnit(p[j + 1], "Hz"), "Fc", 10.0, 24000.0, lineNo);
                            j += 2;
                            if (j < p.length && p[j].equalsIgnoreCase("Hz")) j++;
                        } else if (p[j].equalsIgnoreCase("Gain") && j + 1 < p.length) {
                            gainVal = parseFiniteDouble(stripUnit(p[j + 1], "dB"), "Gain", -24.0, 24.0, lineNo);
                            j += 2;
                            if (j < p.length && p[j].equalsIgnoreCase("dB")) j++;
                        } else if (p[j].equalsIgnoreCase("Q") && j + 1 < p.length) {
                            qVal = parseFiniteDouble(p[j + 1], "Q", 0.1, 20.0, lineNo);
                            j += 2;
                        } else if (p[j].equalsIgnoreCase("BW") && j + 2 < p.length && p[j + 1].equalsIgnoreCase("Oct")) {
                            double bw = parseFiniteDouble(p[j + 2], "BW Oct", 0.05, 10.0, lineNo);
                            double twoPow = Math.pow(2.0, bw);
                            double computedQ = Math.sqrt(twoPow) / (twoPow - 1.0);
                            if (Double.isNaN(computedQ) || Double.isInfinite(computedQ) || computedQ < 0.1 || computedQ > 20.0) {
                                throw new IllegalArgumentException("Строка " + lineNo + ": BW Oct=" + bw + " даёт Q вне диапазона [0.1..20.0]");
                            }
                            qVal = computedQ;
                            j += 3;
                        } else {
                            throw new IllegalArgumentException("Строка " + lineNo + ": неожиданный токен '" + p[j] + "' в Filter");
                        }
                    }

                    if (fcVal == null || gainVal == null || qVal == null) {
                        throw new IllegalArgumentException("Строка " + lineNo + ": в Filter требуются Fc, Gain и Q (или BW Oct)");
                    }
                    if (fCount >= MAX_FILTERS) {
                        throw new IllegalArgumentException("Строка " + lineNo + ": превышен лимит в " + MAX_FILTERS + " фильтров");
                    }

                    fType[fCount] = type;
                    fFc[fCount] = fcVal;
                    fGain[fCount] = gainVal;
                    fQ[fCount] = qVal;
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
        for (int s = 0; s < 2048; s++) {
            double f = Math.exp(logMin + (logMax - logMin) * s / 2047.0);
            double db = evalTotalDb(fType, fFc, fGain, fQ, fCount, f);
            if (db > maxBoostDb) maxBoostDb = db;
        }
        for (int k = 0; k < fCount; k++) {
            double db = evalTotalDb(fType, fFc, fGain, fQ, fCount, fFc[k]);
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
