module bob.proprioception_simd;

// ============================================================================
// Mech-Bob v0.6.0 — Deliverable 3: Welford-Seeded Spatial Wald `SPRT`,
// 4-Wide Goldmont `SSE4.2` Goertzel Filter & `ZVD` Input-Shaper Tap Estimator
//
// Strictly `@nogc nothrow` on all hot paths and Goldmont `SSE4.2`-clean:
//   1. `SpatialSprtMonitor`: Phase-gated sequential log-likelihood ratio
//      paired with warmed Welford baselines (`n >= 20`) across `±0.50"`
//      (`1.0"`) spatial travel zones, emitting early `SPRT_DRIFT_WARN`.
//   2. `SimdGoertzel4`: 4-lane `core.simd.float4` (`128-bit` XMM `addps`,
//      `subps`, `mulps`) simultaneous frequency monitor (`60 Hz`, `120 Hz`,
//      ballscrew pitch Hz, blade chatter Hz).
//   3. `estimateZvdFromRipple`: Zero-crossing + logarithmic decrement damped
//      resonance identifier producing Singer & Seering 3-tap `Q16` `ZVD`
//      shaper weights (`a1_q16 + a2_q16 + a3_q16 == 65536`).
// ============================================================================

import core.simd : float4;
import core.stdc.math : cosf, sinf, sqrtf, fmaxf, fabs, log, exp, sqrt, isnan, isinf;
import core.stdc.stdio : snprintf;

import bob.abi : copyFixed, cstrSlice;
import bob.baselines : WelfordSlopeChannel;

private enum double PI_D = 3.14159265358979323846;
private enum float  PI_F = 3.14159265f;

// ============================================================================
// 1. Phase-Gated Spatial Wald Sequential Probability Ratio Test (`SPRT`)
// ============================================================================
enum size_t MAX_SPATIAL_ZONES = 145; // 1.0" zones centered at 0.5", 1.5", ... (±0.50" across 0..144")

struct SpatialWelfordStats {
    ulong  count = 0;
    double mean  = 0.0;
    double m2    = 0.0;

    void push(double x, ulong nowMs = 0) @nogc nothrow pure {
        cast(void)nowMs;
        count++;
        if (count == 1) {
            mean = x;
            m2   = 0.0;
        } else {
            double d1 = x - mean;
            mean     += d1 / cast(double)count;
            double d2 = x - mean;
            m2       += d1 * d2;
        }
    }

    void seedFromChannel(const ref WelfordSlopeChannel ch) @nogc nothrow pure {
        count = ch.count;
        mean  = ch.mean;
        m2    = ch.m2;
    }

    double variance() const @nogc nothrow pure {
        return (count > 1) ? (m2 / cast(double)(count - 1)) : 0.0;
    }

    double stddev() const @nogc nothrow {
        double v = variance();
        return (v > 0.0) ? sqrt(v) : 0.0;
    }
}

struct SpatialZoneCell {
    SpatialWelfordStats baseline;
    double              llrPos     = 0.0;
    double              llrNeg     = 0.0;
    bool                warnActive = false;
    uint                warnTrips  = 0;
}

struct SprtDriftAlert {
    bool     triggered       = false;
    int      zoneIdx         = 0;
    double   zoneCenterIn    = 0.0; // Zone spans [zoneCenterIn - 0.50", zoneCenterIn + 0.50"]
    double   observedVal     = 0.0;
    double   baselineMean    = 0.0;
    double   baselineStddev  = 0.0;
    double   llrValue        = 0.0;
    double   upperThreshold  = 0.0;
    bool     positiveShift   = true;
    char[192] summary        = 0;
    char[180] spokenCallout  = 0;
}

struct SpatialSprtMonitor {
    double                             alpha          = 0.001; // False-alarm probability
    double                             beta           = 0.01;  // Missed-fault probability
    double                             shiftSigmaK    = 1.5;   // Target shift delta = ±k * sigma_0
    double                             minSigmaFloor  = 0.015; // Guards against sigma_0 ~ 0 division
    double                             upperThreshold = 6.897704943128636;  // ln((1 - 0.01) / 0.001)
    double                             lowerThreshold = -4.604169685769001; // ln(0.01 / (1 - 0.001))
    uint                               warmupSamples  = 20;
    uint                               totalAlerts    = 0;
    int                                lastAlertZone  = -1;
    double                             peakLlr        = 0.0;
    SpatialZoneCell[MAX_SPATIAL_ZONES] zones;

    void configureThresholds(
        double alphaIn = 0.001,
        double betaIn  = 0.01,
        double sigmaK  = 1.5,
        double sigmaFloor = 0.015
    ) @nogc nothrow {
        if (alphaIn > 1e-9 && alphaIn < 0.49) alpha = alphaIn;
        if (betaIn  > 1e-9 && betaIn  < 0.49) beta  = betaIn;
        if (sigmaK  > 0.25 && sigmaK  < 10.0) shiftSigmaK = sigmaK;
        if (sigmaFloor > 1e-6) minSigmaFloor = sigmaFloor;
        upperThreshold = log((1.0 - beta) / alpha);
        lowerThreshold = log(beta / (1.0 - alpha));
    }

    void resetAll() @nogc nothrow {
        configureThresholds(alpha, beta, shiftSigmaK, minSigmaFloor);
        totalAlerts   = 0;
        lastAlertZone = -1;
        peakLlr       = 0.0;
        for (size_t i = 0; i < MAX_SPATIAL_ZONES; ++i) {
            zones[i] = SpatialZoneCell.init;
        }
    }

    /// Map position in inches to `±0.50"` spatial zone index `[0 .. 144]`
    /// Zone `idx` represents `[idx, idx + 1.0"]` = `(idx + 0.50") ± 0.50"`.
    static size_t posToZoneIdx(double posInches) @nogc nothrow pure {
        if (isnan(posInches) || isinf(posInches) || posInches <= 0.0) return 0;
        if (posInches >= cast(double)(MAX_SPATIAL_ZONES - 1)) return MAX_SPATIAL_ZONES - 1;
        return cast(size_t)posInches;
    }

    static double zoneCenterInches(size_t idx) @nogc nothrow pure {
        return cast(double)idx + 0.5;
    }

    /// Phase-gated spatial Wald SPRT update (`@nogc nothrow`).
    /// Ignores samples when `!activePhase` (e.g. axis disabled or idle standstill).
    bool observeSampleNogc(
        bool activePhase,
        double posInches,
        double metricSample,
        ulong nowMs,
        const(char)[] metricLabel,
        out SprtDriftAlert alertOut
    ) @nogc nothrow {
        alertOut = SprtDriftAlert.init;
        if (!activePhase) return false;
        if (isnan(metricSample) || isinf(metricSample)) return false;

        if (upperThreshold <= 0.0) {
            configureThresholds(alpha, beta, shiftSigmaK, minSigmaFloor);
        }

        size_t zIdx = posToZoneIdx(posInches);
        auto cell   = &zones[zIdx];

        // Phase 1: Warm Welford baseline for this ±0.50" zone (`n < warmupSamples`)
        if (cell.baseline.count < warmupSamples) {
            cell.baseline.push(metricSample, nowMs);
            cell.llrPos     = 0.0;
            cell.llrNeg     = 0.0;
            cell.warnActive = false;
            return false;
        }

        double mu0  = cell.baseline.mean;
        double sig0 = cell.baseline.stddev();
        double dynFloor = fabs(mu0) * 0.02;
        if (dynFloor < minSigmaFloor) dynFloor = minSigmaFloor;
        double sigEff = (sig0 > dynFloor && !isnan(sig0) && !isinf(sig0)) ? sig0 : dynFloor;

        // Standardized innovation `z`, clamped to [-20, +20] to guarantee zero overflow
        double z = (metricSample - mu0) / sigEff;
        if (z >  20.0) z =  20.0;
        if (z < -20.0) z = -20.0;

        double k = shiftSigmaK;
        // Exact Gaussian sequential log-likelihood increments for mu_1 = mu_0 ± k*sigma_0:
        double dPos =  k * (z - 0.5 * k);
        double dNeg = -k * (z + 0.5 * k);

        cell.llrPos += dPos;
        cell.llrNeg += dNeg;

        // Wald healthy confirmation / reflective lower barrier at 0.0
        if (cell.llrPos <= 0.0 || cell.llrPos <= lowerThreshold) cell.llrPos = 0.0;
        if (cell.llrNeg <= 0.0 || cell.llrNeg <= lowerThreshold) cell.llrNeg = 0.0;

        // Upper saturation clamp at 2 * A so sustained drift never overflows
        double maxCap = 2.0 * upperThreshold;
        if (cell.llrPos > maxCap) cell.llrPos = maxCap;
        if (cell.llrNeg > maxCap) cell.llrNeg = maxCap;

        double domLlr = (cell.llrPos >= cell.llrNeg) ? cell.llrPos : cell.llrNeg;
        if (domLlr > peakLlr) peakLlr = domLlr;

        // Slowly adapt baseline ONLY when zone is strictly healthy (`domLlr < 0.25 * A`)
        if (domLlr < 0.25 * upperThreshold) {
            cell.baseline.push(metricSample, nowMs);
        }

        // Hysteresis reset once LLR drops back below 25% of upper decision threshold
        if (cell.warnActive && domLlr < 0.25 * upperThreshold) {
            cell.warnActive = false;
        }

        if (!cell.warnActive && domLlr >= upperThreshold) {
            cell.warnActive = true;
            cell.warnTrips++;
            totalAlerts++;
            lastAlertZone = cast(int)zIdx;

            bool isPos = (cell.llrPos >= cell.llrNeg);
            double zCenter = zoneCenterInches(zIdx);

            alertOut.triggered      = true;
            alertOut.zoneIdx        = cast(int)zIdx;
            alertOut.zoneCenterIn   = zCenter;
            alertOut.observedVal    = metricSample;
            alertOut.baselineMean   = mu0;
            alertOut.baselineStddev = sigEff;
            alertOut.llrValue       = domLlr;
            alertOut.upperThreshold = upperThreshold;
            alertOut.positiveShift  = isPos;

            snprintf(alertOut.summary.ptr, alertOut.summary.length,
                "SPRT_DRIFT_WARN on %.*s at %.1f in (+/-0.50 in zone #%d): observed %.3f vs baseline %.3f +/- %.3f (LLR=%.2f >= %.2f)",
                cast(int)metricLabel.length, metricLabel.ptr,
                zCenter, cast(int)zIdx, metricSample, mu0, sigEff, domLlr, upperThreshold);

            snprintf(alertOut.spokenCallout.ptr, alertOut.spokenCallout.length,
                "Early drift warning on %.*s near %.1f inches. Sequential ratio reached %.1f.",
                cast(int)metricLabel.length, metricLabel.ptr, zCenter, domLlr);
            return true;
        }
        return false;
    }
}

// ============================================================================
// 2. 4-Channel Simultaneous Goldmont `SSE4.2` Goertzel Filter (`core.simd.float4`)
// ============================================================================
struct SimdGoertzel4 {
    float[4] targetFreqsHz  = [60.0f, 120.0f, 185.0f, 420.0f]; // Mains, rectifier, ballscrew pitch, blade chatter
    uint     sampleRateHz   = 1000;
    uint     blockSize      = 200;
    float4   coeff2Cos      = 0.0f;
    float4   s1             = 0.0f;
    float4   s2             = 0.0f;
    uint     samplesInBlock = 0;
    uint     blocksCompleted = 0;
    float[4] lastMagnitudes = [0.0f, 0.0f, 0.0f, 0.0f];

    void configure(
        const float[4] freqsHz,
        uint fsHz = 1000,
        uint nSamples = 200
    ) @nogc nothrow {
        targetFreqsHz = freqsHz;
        sampleRateHz  = (fsHz >= 10) ? fsHz : 1000;
        blockSize     = (nSamples >= 8) ? nSamples : 200;

        float[4] c2;
        for (size_t i = 0; i < 4; ++i) {
            float f = freqsHz[i];
            if (f < 0.0f) f = 0.0f;
            if (f > 0.499f * cast(float)sampleRateHz) f = 0.499f * cast(float)sampleRateHz;
            float omega = (2.0f * PI_F * f) / cast(float)sampleRateHz;
            c2[i] = 2.0f * cosf(omega);
        }
        coeff2Cos.array = c2;
        s1              = 0.0f;
        s2              = 0.0f;
        samplesInBlock  = 0;
    }

    void resetState() @nogc nothrow pure {
        s1             = 0.0f;
        s2             = 0.0f;
        samplesInBlock = 0;
    }

    /// Push one streaming sample; returns `true` and updates `lastMagnitudes` every `blockSize` samples
    bool pushSampleNogc(float sample) @nogc nothrow {
        if (isnan(sample) || isinf(sample)) return false;
        if (blockSize == 0) configure(targetFreqsHz, 1000, 200);

        float4 xVec = sample;
        float4 s0   = xVec + coeff2Cos * s1 - s2;
        s2 = s1;
        s1 = s0;
        samplesInBlock++;

        if (samplesInBlock >= blockSize) {
            finalizeWindowNogc(samplesInBlock);
            s1             = 0.0f;
            s2             = 0.0f;
            samplesInBlock = 0;
            blocksCompleted++;
            return true;
        }
        return false;
    }

    /// Process a full contiguous sample buffer in one 4-wide `SSE` `float4` hot loop
    float[4] processBlockNogc(scope const(float)[] samples) @nogc nothrow {
        if (samples.length == 0) {
            lastMagnitudes = [0.0f, 0.0f, 0.0f, 0.0f];
            return lastMagnitudes;
        }
        if (blockSize == 0) {
            configure(targetFreqsHz, sampleRateHz > 0 ? sampleRateHz : 1000, cast(uint)samples.length);
        }

        float4 v1 = 0.0f;
        float4 v2 = 0.0f;
        float4 c2 = coeff2Cos;

        for (size_t i = 0; i < samples.length; ++i) {
            float x = samples[i];
            if (isnan(x) || isinf(x)) x = 0.0f;
            float4 xVec = x;
            float4 v0   = xVec + c2 * v1 - v2;
            v2 = v1;
            v1 = v0;
        }

        s1 = v1;
        s2 = v2;
        finalizeWindowNogc(cast(uint)samples.length);
        s1             = 0.0f;
        s2             = 0.0f;
        samplesInBlock = 0;
        blocksCompleted++;
        return lastMagnitudes;
    }

    private void finalizeWindowNogc(uint n) @nogc nothrow {
        if (n == 0) return;
        float4 power = s1 * s1 + s2 * s2 - coeff2Cos * s1 * s2;
        float[4] pArr = power.array;
        float invHalfN = 2.0f / cast(float)n;
        for (size_t i = 0; i < 4; ++i) {
            float p = fmaxf(0.0f, pArr[i]);
            lastMagnitudes[i] = sqrtf(p) * invHalfN;
        }
    }
}

// ============================================================================
// 3. Singer & Seering 3-Tap `ZVD` Input-Shaper Estimator (`@nogc nothrow`)
// ============================================================================
struct ZvdShaperEstimate {
    bool   valid        = false;
    double dampedFreqHz = 0.0; // f_d (Hz)
    double natFreqHz    = 0.0; // f_n = f_d / sqrt(1 - zeta^2) (Hz)
    double zeta         = 0.0; // Damping ratio [0, 0.90]
    uint   a1_q16       = 0;   // Exact Q16 tap 1 weight
    uint   a2_q16       = 0;   // Exact Q16 tap 2 weight
    uint   a3_q16       = 0;   // Exact Q16 tap 3 weight (`a1_q16 + a2_q16 + a3_q16 == 65536`)
    uint   d0_ms        = 0;
    uint   d1_ms        = 0;   // round(500 / f_d) ms
    uint   d2_ms        = 0;   // round(1000 / f_d) ms
    uint   d1_us        = 0;   // round(500_000 / f_d) us
    uint   d2_us        = 0;   // round(1_000_000 / f_d) us
    uint   halfCyclesUsed = 0;
}

ZvdShaperEstimate estimateZvdFromRipple(
    scope const(float)[] followingErrorSamples,
    uint sampleRateHz
) @nogc nothrow {
    ZvdShaperEstimate est;
    size_t n = followingErrorSamples.length;
    if (n < 16 || sampleRateHz < 10) return est;

    for (size_t i = 0; i < n; ++i) {
        if (isnan(followingErrorSamples[i]) || isinf(followingErrorSamples[i])) {
            return est;
        }
    }

    // 1. Estimate steady-state settling offset from final 25% of ring-down window
    size_t tailStart = n - (n / 4);
    if (tailStart >= n) tailStart = 0;
    double dcSum = 0.0;
    for (size_t i = tailStart; i < n; ++i) {
        dcSum += cast(double)followingErrorSamples[i];
    }
    double dcOffset = dcSum / cast(double)(n - tailStart);

    double maxAbs = 0.0;
    for (size_t i = 0; i < n; ++i) {
        double a = fabs(cast(double)followingErrorSamples[i] - dcOffset);
        if (a > maxAbs) maxAbs = a;
    }
    if (maxAbs < 1e-6) return est;

    // 2. Collect sub-sample zero-crossings and peak magnitudes between crossings
    enum size_t MAX_CROSSINGS = 64;
    double[MAX_CROSSINGS] zcIndex;
    size_t numZc = 0;

    double prevY = cast(double)followingErrorSamples[0] - dcOffset;
    for (size_t i = 1; i < n && numZc < MAX_CROSSINGS; ++i) {
        double curY = cast(double)followingErrorSamples[i] - dcOffset;
        if ((prevY <= 0.0 && curY > 0.0) || (prevY >= 0.0 && curY < 0.0)) {
            double denom = fabs(prevY) + fabs(curY);
            double frac  = (denom > 1e-12) ? (fabs(prevY) / denom) : 0.5;
            double zPos  = cast(double)(i - 1) + frac;
            // Debounce micro-jitter crossings closer than 2 samples
            if (numZc == 0 || (zPos - zcIndex[numZc - 1]) >= 2.0) {
                zcIndex[numZc++] = zPos;
            }
        }
        prevY = curY;
    }
    if (numZc < 3) return est;

    // 3. Extract peak excursion inside each half-cycle [zc[k], zc[k+1]] with parabolic refinement
    double[MAX_CROSSINGS] halfPeak;
    size_t numPeaks = 0;
    for (size_t k = 0; k + 1 < numZc; ++k) {
        size_t sIdx = cast(size_t)zcIndex[k];
        size_t eIdx = cast(size_t)zcIndex[k + 1];
        if (eIdx >= n) eIdx = n - 1;
        if (eIdx <= sIdx) continue;

        double bestA = 0.0;
        size_t bestI = sIdx;
        for (size_t j = sIdx; j <= eIdx; ++j) {
            double a = fabs(cast(double)followingErrorSamples[j] - dcOffset);
            if (a > bestA) {
                bestA = a;
                bestI = j;
            }
        }
        // 3-point parabolic peak interpolation for sub-sample peak amplitude accuracy
        if (bestI > 0 && bestI + 1 < n) {
            double y0 = fabs(cast(double)followingErrorSamples[bestI - 1] - dcOffset);
            double y1 = bestA;
            double y2 = fabs(cast(double)followingErrorSamples[bestI + 1] - dcOffset);
            double denom = 2.0 * (2.0 * y1 - y0 - y2);
            if (denom > 1e-12) {
                double delta = (y0 - y2) / denom;
                if (delta > -0.5 && delta < 0.5) {
                    double interp = y1 - 0.25 * (y0 - y2) * delta;
                    if (interp > bestA) bestA = interp;
                }
            }
        }
        halfPeak[numPeaks++] = bestA;
    }
    if (numPeaks < 2) return est;

    // Keep consecutive strong half-cycles above 6% of initial peak `halfPeak[0]`
    double p0 = halfPeak[0];
    if (p0 < 1e-6) return est;
    size_t usableHalfCycles = 0;
    for (size_t k = 0; k < numPeaks; ++k) {
        if (halfPeak[k] >= 0.06 * p0) usableHalfCycles = k + 1;
        else break;
    }
    if (usableHalfCycles < 2) usableHalfCycles = 2;
    if (usableHalfCycles > numZc - 1) usableHalfCycles = numZc - 1;

    // 4. Damped frequency `f_d` from total span of `usableHalfCycles` half-periods
    double totalSamples = zcIndex[usableHalfCycles] - zcIndex[0];
    if (totalSamples <= 1.0) return est;
    double halfPeriodSec = (totalSamples / cast(double)usableHalfCycles) / cast(double)sampleRateHz;
    double periodSec     = 2.0 * halfPeriodSec;
    if (periodSec <= 1e-5) return est;
    double fd = 1.0 / periodSec;

    // 5. Logarithmic decrement across half-cycle peaks `p0 -> halfPeak[lastK]`
    size_t lastK = usableHalfCycles - 1;
    double pk = halfPeak[lastK];
    double logDec = 0.0;
    if (pk > 1e-9 && p0 > pk && lastK >= 1) {
        // `lastK` half-cycles == `lastK / 2.0` full oscillation periods
        logDec = (2.0 / cast(double)lastK) * log(p0 / pk);
    }
    if (logDec < 0.0)  logDec = 0.0;
    if (logDec > 12.0) logDec = 12.0;

    double zeta = logDec / sqrt(4.0 * PI_D * PI_D + logDec * logDec);
    if (zeta < 0.0)  zeta = 0.0;
    if (zeta > 0.90) zeta = 0.90;

    double oneMinusZ2 = 1.0 - zeta * zeta;
    double sqrtOMZ2   = sqrt(oneMinusZ2 > 1e-6 ? oneMinusZ2 : 1e-6);
    double fn         = fd / sqrtOMZ2;

    // 6. Singer & Seering 3-tap ZVD Shaper weights & exact Q16 quantization (`sum == 65536`)
    double capK  = exp((-zeta * PI_D) / sqrtOMZ2);
    double denom = (1.0 + capK) * (1.0 + capK);
    double a1    = 1.0 / denom;
    double a3    = (capK * capK) / denom;

    uint q1 = cast(uint)(a1 * 65536.0 + 0.5);
    uint q3 = cast(uint)(a3 * 65536.0 + 0.5);
    if (q1 + q3 > 65536u) {
        q3 = (q1 <= 65536u) ? (65536u - q1) : 0u;
    }
    uint q2 = 65536u - q1 - q3;

    double dtSec = 0.5 / fd; // Half damped period = pi / omega_d

    est.valid          = true;
    est.dampedFreqHz   = fd;
    est.natFreqHz      = fn;
    est.zeta           = zeta;
    est.a1_q16         = q1;
    est.a2_q16         = q2;
    est.a3_q16         = q3;
    est.d0_ms          = 0;
    est.d1_ms          = cast(uint)(dtSec * 1000.0 + 0.5);
    est.d2_ms          = cast(uint)(2.0 * dtSec * 1000.0 + 0.5);
    est.d1_us          = cast(uint)(dtSec * 1_000_000.0 + 0.5);
    est.d2_us          = cast(uint)(2.0 * dtSec * 1_000_000.0 + 0.5);
    est.halfCyclesUsed = cast(uint)usableHalfCycles;
    return est;
}

/// Deterministic `@nogc` synthetic underdamped jog ring-down generator (used for
/// commissioning bench fallback & self-tests when live axis sample buffer is quiet)
void synthesizeUnderdampedRippleNogc(
    scope float[] outSamples,
    uint sampleRateHz,
    double natFreqHz,
    double zeta,
    double initialAmp = 0.125,
    double dcOffset   = 0.0
) @nogc nothrow {
    if (outSamples.length == 0 || sampleRateHz == 0) return;
    double omz2   = 1.0 - zeta * zeta;
    double omegaN = 2.0 * PI_D * natFreqHz;
    double omegaD = omegaN * sqrt(omz2 > 1e-6 ? omz2 : 1e-6);
    for (size_t i = 0; i < outSamples.length; ++i) {
        double t   = cast(double)i / cast(double)sampleRateHz;
        double env = initialAmp * exp(-zeta * omegaN * t);
        // Cosine starting at peak deflection (jog step stop transient)
        double val = dcOffset + env * cast(double)cosf(cast(float)(omegaD * t));
        outSamples[i] = cast(float)val;
    }
}
