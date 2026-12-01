package android.media.audiofx;

public final class DynamicsProcessing extends AudioEffect {
    public static final int VARIANT_FAVOR_FREQUENCY_RESOLUTION = 0;

    public DynamicsProcessing(int priority, int audioSession, Config cfg) {}

    public static final class Config {
        public static final class Builder {
            public Builder(int variant, int channelCount,
                           boolean preEqInUse, int preEqBandCount,
                           boolean mbcInUse, int mbcBandCount,
                           boolean postEqInUse, int postEqBandCount,
                           boolean limiterInUse) {}
            public Builder setPreferredFrameDuration(float frameDuration) { return this; }
            public Builder setInputGainAllChannelsTo(float inputGain) { return this; }
            public Builder setPreEqAllChannelsTo(Eq preEq) { return this; }
            public Config build() { return null; }
        }
    }

    public static final class Eq {
        public Eq(boolean inUse, boolean enabled, int bandCount) {}
        public void setBand(int band, EqBand eqBand) {}
    }

    public static final class EqBand {
        public EqBand(boolean enabled, float cutoffFrequency, float gain) {}
    }
}
