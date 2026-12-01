import android.media.audiofx.DynamicsProcessing;
import java.io.BufferedReader;
import java.io.FileReader;

public class S12Peq {
    private static final double[] CUTOFFS = {
        25, 32, 40, 50, 63, 80, 100, 125,
        160, 200, 250, 315, 400, 500, 630, 800,
        1000, 1300, 1650, 2100, 2650, 3400, 4200, 5000,
        6100, 7200, 8900, 10800, 13000, 15500, 18500, 22000
    };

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
        return 10.0 * Math.log10(Math.max(mag2, 1e-12));
    }

    public static void main(String[] args) {
        if (args.length < 2) {
            System.err.println("Использование: S12Peq <файл_пресета> <id_сессии>");
            System.exit(1);
        }
        String peqPath = args[0];
        int sessionId = Integer.parseInt(args[1]);

        float preamp = 0.0f;
        int[] fType = new int[32];
        double[] fFc = new double[32];
        double[] fGain = new double[32];
        double[] fQ = new double[32];
        int fCount = 0;

        try {
            BufferedReader br = new BufferedReader(new FileReader(peqPath));
            String line;
            while ((line = br.readLine()) != null) {
                line = line.trim();
                if (line.isEmpty() || line.startsWith("#")) continue;
                String[] p = line.split("\\s+");
                if (p[0].equalsIgnoreCase("Preamp:") && p.length >= 2) {
                    preamp = Float.parseFloat(p[1]);
                } else if (p[0].equalsIgnoreCase("Filter") && p.length >= 12 && p[2].equalsIgnoreCase("ON")) {
                    int type = p[3].equalsIgnoreCase("PK") ? 1 : (p[3].equalsIgnoreCase("LSC") ? 2 : 3);
                    if (fCount < fType.length) {
                        fType[fCount] = type;
                        fFc[fCount] = Double.parseDouble(p[5]);
                        fGain[fCount] = Double.parseDouble(p[8]);
                        fQ[fCount] = Double.parseDouble(p[11]);
                        fCount++;
                    }
                }
            }
            br.close();

            int nBands = CUTOFFS.length;
            DynamicsProcessing.Eq preEq = new DynamicsProcessing.Eq(true, true, nBands);
            for (int i = 0; i < nBands; i++) {
                double center = (i == 0) ? 20.0 : Math.sqrt(CUTOFFS[i - 1] * CUTOFFS[i]);
                double totalDb = 0.0;
                for (int k = 0; k < fCount; k++) {
                    totalDb += evalFilterDb(fType[k], fFc[k], fGain[k], fQ[k], center);
                }
                preEq.setBand(i, new DynamicsProcessing.EqBand(true, (float) CUTOFFS[i], (float) totalDb));
            }

            DynamicsProcessing.Config cfg = new DynamicsProcessing.Config.Builder(
                    DynamicsProcessing.VARIANT_FAVOR_FREQUENCY_RESOLUTION,
                    2, true, nBands, false, 0, false, 0, false)
                    .setPreferredFrameDuration(10.0f)
                    .setInputGainAllChannelsTo(preamp)
                    .setPreEqAllChannelsTo(preEq)
                    .build();

            DynamicsProcessing dp = new DynamicsProcessing(0, sessionId, cfg);
            int res = dp.setEnabled(true);
            System.out.println("S12PEQ_OK сессия=" + sessionId + " effectId=" + dp.getId()
                    + " активен=" + dp.getEnabled() + " rc=" + res
                    + " преамп=" + preamp + " фильтров=" + fCount);
            System.out.flush();

            while (true) {
                Thread.sleep(60000L);
            }
        } catch (Throwable t) {
            System.out.println("S12PEQ_ERR сессия=" + sessionId + " ошибка=" + t);
            t.printStackTrace(System.out);
            System.exit(2);
        }
    }
}
