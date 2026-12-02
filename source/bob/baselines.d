module bob.baselines;

// ============================================================================
// Mech-Bob v0.4.0 — Pure @nogc Welford Running Baselines & d/dt Drift Watchers
//   - Tracks CPU_TEMP_C, ECAT_JITTER_US, and up to 8 dynamic CYL.<NAME>.StrokeMs
//   - Zero heap allocation (@nogc nothrow) on the 10 Hz / 20 Hz hot path
//   - Emits rising-edge DRIFT_WARN alerts with 300s per-channel cooldown
// ============================================================================

import core.stdc.math : sqrt, fabs, fmax;
import bob.abi : copyFixed, cstrSlice, GVL_QUALITY_GOOD;
import bob.ontology : ProprioceptiveSnapshot, LiveGvlDirectory;

enum ulong DRIFT_WARN_COOLDOWN_MS = 300_000UL; // 300-second per-channel alert cooldown

struct BaselineDriftAlert {
    char[32]  subject = 0;      // e.g. "CYL.CLAMP" or "CPU_THERMAL"
    int       codeInt = 0;      // 1 = CPU thermal slope, 2 = Cylinder stroke drag
    double    observedVal = 0.0;
    double    baselineMean = 0.0;
    double    baselineSigma = 0.0;
    char[192] displaySummary = 0;
    char[160] spokenCallout = 0;
}

/// Fixed-size @nogc Welford online mean/variance + 5-minute (60x5s) linear d/dt ring
struct WelfordSlopeChannel {
    enum size_t RING_CAP = 60; // 60 samples @ 5s spacing = 5-minute window

    ulong  count = 0;
    double mean = 0.0;
    double m2 = 0.0;
    double minVal = 0.0;
    double maxVal = 0.0;
    double lastVal = 0.0;
    ulong  lastUpdateMonoMs = 0;

    double[RING_CAP] ringVal = 0.0;
    ulong[RING_CAP]  ringMs = 0;
    size_t ringHead = 0;
    size_t ringCount = 0;
    ulong  lastRingSampleMs = 0;

    bool   hasWarned = false;
    ulong  lastWarnMonoMs = 0;

    void pushSample(double x, ulong nowMs, ulong minRingStepMs = 5_000UL) @nogc nothrow pure {
        count++;
        if (count == 1) {
            mean   = x;
            m2     = 0.0;
            minVal = x;
            maxVal = x;
        } else {
            double delta  = x - mean;
            mean         += delta / cast(double)count;
            double delta2 = x - mean;
            m2           += delta * delta2;
            if (x < minVal) minVal = x;
            if (x > maxVal) maxVal = x;
        }
        lastVal          = x;
        lastUpdateMonoMs = nowMs;

        if (ringCount == 0 || minRingStepMs == 0 || nowMs >= lastRingSampleMs + minRingStepMs) {
            ringVal[ringHead] = x;
            ringMs[ringHead]  = nowMs;
            ringHead          = (ringHead + 1) % RING_CAP;
            if (ringCount < RING_CAP) ringCount++;
            lastRingSampleMs  = nowMs;
        }
    }

    double variance() const @nogc nothrow pure {
        return count > 1 ? (m2 / cast(double)(count - 1)) : 0.0;
    }

    double stddev() const @nogc nothrow {
        double v = variance();
        return v > 0.0 ? sqrt(v) : 0.0;
    }

    /// Ordinary least squares linear slope in units per minute across the 5-minute ring
    double slopePerMin() const @nogc nothrow pure {
        if (ringCount < 2) return 0.0;
        size_t oldestIdx = (ringCount == RING_CAP) ? ringHead : 0;
        ulong t0 = ringMs[oldestIdx];

        double sumT = 0.0, sumY = 0.0;
        for (size_t k = 0; k < ringCount; ++k) {
            size_t idx = (oldestIdx + k) % RING_CAP;
            double tMin = (ringMs[idx] >= t0) ? (cast(double)(ringMs[idx] - t0) / 60_000.0) : 0.0;
            sumT += tMin;
            sumY += ringVal[idx];
        }
        double meanT = sumT / cast(double)ringCount;
        double meanY = sumY / cast(double)ringCount;

        double num = 0.0, den = 0.0;
        for (size_t k = 0; k < ringCount; ++k) {
            size_t idx = (oldestIdx + k) % RING_CAP;
            double tMin = (ringMs[idx] >= t0) ? (cast(double)(ringMs[idx] - t0) / 60_000.0) : 0.0;
            double dt = tMin - meanT;
            double dy = ringVal[idx] - meanY;
            num += dt * dy;
            den += dt * dt;
        }
        if (den < 1e-9) return 0.0;
        return num / den;
    }

    bool canEmitWarn(ulong nowMs) const @nogc nothrow pure {
        if (!hasWarned) return true;
        return nowMs >= lastWarnMonoMs + DRIFT_WARN_COOLDOWN_MS;
    }

    void markWarned(ulong nowMs) @nogc nothrow pure {
        hasWarned      = true;
        lastWarnMonoMs = nowMs;
    }
}

struct CylinderStrokeBaseline {
    bool                inUse = false;
    char[32]            cylName = 0;
    char[64]            fullTag = 0;
    WelfordSlopeChannel stats;
    double              prevRawStrokeMs = 0.0;
    bool                prevValid = false;
    bool                dragAnomalyActive = false;
    double              lastAnomalyMs = 0.0;
}

private bool asciiStartsWithIgnoreCase(const(char)[] s, const(char)[] pfx) @nogc nothrow pure {
    if (s.length < pfx.length) return false;
    for (size_t i = 0; i < pfx.length; ++i) {
        char a = s[i];
        char b = pfx[i];
        if (a >= 'A' && a <= 'Z') a = cast(char)(a + 32);
        if (b >= 'A' && b <= 'Z') b = cast(char)(b + 32);
        if (a != b) return false;
    }
    return true;
}

private bool asciiEndsWithIgnoreCase(const(char)[] s, const(char)[] sfx) @nogc nothrow pure {
    if (s.length < sfx.length) return false;
    size_t off = s.length - sfx.length;
    for (size_t i = 0; i < sfx.length; ++i) {
        char a = s[off + i];
        char b = sfx[i];
        if (a >= 'A' && a <= 'Z') a = cast(char)(a + 32);
        if (b >= 'A' && b <= 'Z') b = cast(char)(b + 32);
        if (a != b) return false;
    }
    return true;
}

private void appendStrNogc(ref char[192] buf, ref size_t pos, const(char)[] s) @nogc nothrow pure {
    foreach (char c; s) {
        if (pos + 1 >= buf.length) break;
        buf[pos++] = c;
    }
    buf[pos] = 0;
}

private void appendStrNogc160(ref char[160] buf, ref size_t pos, const(char)[] s) @nogc nothrow pure {
    foreach (char c; s) {
        if (pos + 1 >= buf.length) break;
        buf[pos++] = c;
    }
    buf[pos] = 0;
}

private void appendIntNogc(size_t N)(ref char[N] buf, ref size_t pos, long val) @nogc nothrow pure {
    if (val < 0) {
        if (pos + 1 < N) buf[pos++] = '-';
        val = -val;
    }
    char[24] tmp = 0;
    size_t n = 0;
    ulong u = cast(ulong)val;
    do {
        tmp[n++] = cast(char)('0' + (u % 10));
        u /= 10;
    } while (u > 0 && n < tmp.length);
    while (n > 0 && pos + 1 < N) {
        buf[pos++] = tmp[--n];
    }
    buf[pos] = 0;
}

private void appendTenthsNogc(size_t N)(ref char[N] buf, ref size_t pos, double val) @nogc nothrow pure {
    if (val < 0.0) {
        if (pos + 1 < N) buf[pos++] = '-';
        val = -val;
    }
    long tenths = cast(long)(val * 10.0 + 0.5);
    appendIntNogc(buf, pos, tenths / 10);
    if (pos + 1 < N) buf[pos++] = '.';
    appendIntNogc(buf, pos, tenths % 10);
}

/// Pure @nogc running baseline tracker for CPU thermals, EtherCAT jitter & cylinder strokes
struct BobBaselineTracker {
    enum size_t MAX_CYLINDERS = 8;

    WelfordSlopeChannel                   cpuTempC;
    WelfordSlopeChannel                   ecatJitterUs;
    CylinderStrokeBaseline[MAX_CYLINDERS] cylinders;
    size_t                                numCylinders = 0;

    /// Record a completed cylinder stroke duration (`> 0 ms`) in `@nogc` and check for mechanical drag
    void recordCylinderStrokeSample(
        const(char)[] cylName,
        const(char)[] fullTag,
        double strokeMs,
        ulong nowMs,
        ref BaselineDriftAlert[4] outAlerts,
        ref size_t numAlerts
    ) @nogc nothrow {
        if (strokeMs <= 0.0) return;

        CylinderStrokeBaseline* slot = null;
        for (size_t i = 0; i < numCylinders; ++i) {
            if (cylinders[i].inUse && cstrSlice(cylinders[i].fullTag.ptr, cylinders[i].fullTag.length) == fullTag) {
                slot = &cylinders[i];
                break;
            }
        }
        if (slot is null) {
            if (numCylinders >= MAX_CYLINDERS) return;
            slot = &cylinders[numCylinders++];
            *slot = CylinderStrokeBaseline.init;
            slot.inUse = true;
            copyFixed(slot.cylName, cylName);
            copyFixed(slot.fullTag, fullTag);
        }

        // Check warmup baseline (N >= 10) BEFORE updating Welford so outliers do not mask seal wear
        if (slot.stats.count >= 10) {
            double baseMean  = slot.stats.mean;
            double baseSigma = slot.stats.stddev();
            double margin    = fmax(3.0 * baseSigma, baseMean * 0.25);
            double deltaMs   = strokeMs - baseMean;

            if (deltaMs > margin && deltaMs >= 40.0) {
                slot.dragAnomalyActive = true;
                slot.lastAnomalyMs     = strokeMs;
                slot.stats.lastVal     = strokeMs;
                if (strokeMs > slot.stats.maxVal) slot.stats.maxVal = strokeMs;
                slot.stats.lastUpdateMonoMs = nowMs;

                if (slot.stats.canEmitWarn(nowMs) && numAlerts < outAlerts.length) {
                    slot.stats.markWarned(nowMs);
                    auto al = &outAlerts[numAlerts++];
                    *al = BaselineDriftAlert.init;
                    size_t sp = 0;
                    char[32] subjBuf = 0;
                    copyFixed(subjBuf, "CYL.");
                    size_t sl = cstrSlice(subjBuf.ptr, subjBuf.length).length;
                    foreach (char c; cylName) {
                        if (sl + 1 >= subjBuf.length) break;
                        subjBuf[sl++] = c;
                    }
                    al.subject       = subjBuf;
                    al.codeInt       = 2;
                    al.observedVal   = strokeMs;
                    al.baselineMean  = baseMean;
                    al.baselineSigma = baseSigma;

                    appendStrNogc(al.displaySummary, sp, "Cylinder ");
                    appendStrNogc(al.displaySummary, sp, cylName);
                    appendStrNogc(al.displaySummary, sp, " stroke drag detected: ");
                    appendIntNogc(al.displaySummary, sp, cast(long)(strokeMs + 0.5));
                    appendStrNogc(al.displaySummary, sp, " ms vs ");
                    appendIntNogc(al.displaySummary, sp, cast(long)(baseMean + 0.5));
                    appendStrNogc(al.displaySummary, sp, " ms baseline (+");
                    appendIntNogc(al.displaySummary, sp, cast(long)(deltaMs + 0.5));
                    appendStrNogc(al.displaySummary, sp, " ms). Inspect air pressure, flow control, or seal wear.");

                    size_t kp = 0;
                    appendStrNogc160(al.spokenCallout, kp, "Mechanical drift warning: cylinder ");
                    appendStrNogc160(al.spokenCallout, kp, cylName);
                    appendStrNogc160(al.spokenCallout, kp, " stroke slowed to ");
                    appendIntNogc(al.spokenCallout, kp, cast(long)(strokeMs + 0.5));
                    appendStrNogc160(al.spokenCallout, kp, " milliseconds versus ");
                    appendIntNogc(al.spokenCallout, kp, cast(long)(baseMean + 0.5));
                    appendStrNogc160(al.spokenCallout, kp, " baseline. Check air pressure or seals.");
                }
                return;
            } else {
                slot.dragAnomalyActive = false;
            }
        }

        slot.stats.pushSample(strokeMs, nowMs, 0);
    }

    /// 10 Hz @nogc proprioceptive & GVL baseline update
    size_t tick10Hz(
        const ref ProprioceptiveSnapshot prop,
        const ref LiveGvlDirectory gvl,
        ulong nowMs,
        ref BaselineDriftAlert[4] outAlerts
    ) @nogc nothrow {
        size_t numAlerts = 0;

        // 1. CPU Thermal Channel (°C & °C/min slope)
        if (prop.cpuTempMilliC > 0) {
            double tempC = cast(double)prop.cpuTempMilliC / 1000.0;
            cpuTempC.pushSample(tempC, nowMs, 5_000UL);
            double slope = cpuTempC.slopePerMin();
            if (cpuTempC.ringCount >= 3 && tempC >= 65.0 && slope >= 2.5 && cpuTempC.canEmitWarn(nowMs)) {
                if (numAlerts < outAlerts.length) {
                    cpuTempC.markWarned(nowMs);
                    auto al = &outAlerts[numAlerts++];
                    *al = BaselineDriftAlert.init;
                    copyFixed(al.subject, "CPU_THERMAL");
                    al.codeInt       = 1;
                    al.observedVal   = tempC;
                    al.baselineMean  = cpuTempC.mean;
                    al.baselineSigma = slope;

                    size_t sp = 0;
                    appendStrNogc(al.displaySummary, sp, "Rapid CPU thermal rise: ");
                    appendTenthsNogc(al.displaySummary, sp, tempC);
                    appendStrNogc(al.displaySummary, sp, " C (+");
                    appendTenthsNogc(al.displaySummary, sp, slope);
                    appendStrNogc(al.displaySummary, sp, " C/min). Inspect enclosure airflow.");

                    size_t kp = 0;
                    appendStrNogc160(al.spokenCallout, kp, "Thermal drift warning: CPU rising at ");
                    appendTenthsNogc(al.spokenCallout, kp, slope);
                    appendStrNogc160(al.spokenCallout, kp, " degrees per minute, now at ");
                    appendIntNogc(al.spokenCallout, kp, cast(long)(tempC + 0.5));
                    appendStrNogc160(al.spokenCallout, kp, " Celsius.");
                }
            }
        }

        // 2. EtherCAT Cycle Jitter Channel (when BusUp == 1)
        if (prop.ecatBusUp != 0 && prop.ecatCycleJitterUs >= 0.0) {
            ecatJitterUs.pushSample(prop.ecatCycleJitterUs, nowMs, 5_000UL);
        }

        // 3. Dynamic Cylinder Stroke Watchers (`CYL.<NAME>.StrokeMs`)
        for (size_t i = 0; i < gvl.count; ++i) {
            auto e = &gvl.entries[i];
            if (e.quality != GVL_QUALITY_GOOD) continue;
            auto fk = cstrSlice(e.fullKey.ptr, e.fullKey.length);
            if (fk.length <= 13) continue; // Minimum "CYL.X.StrokeMs"
            if (!asciiStartsWithIgnoreCase(fk, "CYL.") || !asciiEndsWithIgnoreCase(fk, ".StrokeMs")) continue;

            const(char)[] cylMid = fk[4 .. fk.length - 9];
            double val = (e.varType == 1) ? cast(double)e.intVal : e.numVal;

            // Locate or create slot to track raw transitions (0 -> strokeMs or strokeA -> strokeB)
            CylinderStrokeBaseline* slot = null;
            for (size_t c = 0; c < numCylinders; ++c) {
                if (cylinders[c].inUse && cstrSlice(cylinders[c].fullTag.ptr, cylinders[c].fullTag.length) == fk) {
                    slot = &cylinders[c];
                    break;
                }
            }
            if (slot is null && numCylinders < MAX_CYLINDERS) {
                slot = &cylinders[numCylinders++];
                *slot = CylinderStrokeBaseline.init;
                slot.inUse = true;
                copyFixed(slot.cylName, cylMid);
                copyFixed(slot.fullTag, fk);
            }
            if (slot !is null) {
                if (val <= 0.0) {
                    slot.prevRawStrokeMs = 0.0;
                    slot.prevValid       = true;
                } else if (!slot.prevValid || fabs(val - slot.prevRawStrokeMs) >= 0.05) {
                    slot.prevRawStrokeMs = val;
                    slot.prevValid       = true;
                    recordCylinderStrokeSample(cylMid, fk, val, nowMs, outAlerts, numAlerts);
                }
            }
        }

        return numAlerts;
    }

    bool hasAnyAnomaly() const @nogc nothrow pure {
        for (size_t i = 0; i < numCylinders; ++i) {
            if (cylinders[i].inUse && cylinders[i].dragAnomalyActive) return true;
        }
        return false;
    }
}
