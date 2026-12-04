module bob.episodic;

// ============================================================================
// Mech-Bob v0.4.0 — Episodic Timeline Memory & Spatial Repeat-Fault Deductor
//   - Zero heap allocation on 10 Hz steady-state ticks; writes to SQLite ONLY
//     on genuine hardware/fault/bus/interlock state transitions!
//   - Detects spatial repeat-fault clusters (>= 3 trips within +/-0.50" in 24h)
// ============================================================================

import std.format : format;
import std.math : round;
import std.string : strip;

import bob.abi : copyFixed, cstrSlice;
import bob.cartridge_db : BobCartridgeDb, EpisodicEventRow;
import bob.ontology : ProprioceptiveSnapshot;
import bob.rational : ShopRational;

private string formatSpokenInchesLocal(ShopRational v) {
    if (!v.valid || v.den <= 0) return "0 inches";
    long whole = v.num / v.den;
    long rem   = v.num % v.den;
    if (rem < 0) rem = -rem;
    if (rem == 0) return format("%d inches", whole);
    string fracWord;
    if (v.den == 2 && rem == 1) fracWord = "a half";
    else if (v.den == 4 && rem == 1) fracWord = "a quarter";
    else if (v.den == 4 && rem == 3) fracWord = "three quarters";
    else if (v.den == 8 && rem == 1) fracWord = "an eighth";
    else if (v.den == 8) fracWord = format("%d eighths", rem);
    else if (v.den == 16 && rem == 1) fracWord = "a sixteenth";
    else if (v.den == 16) fracWord = format("%d sixteenths", rem);
    else if (v.den == 32 && rem == 1) fracWord = "a thirty-second";
    else if (v.den == 32) fracWord = format("%d thirty-seconds", rem);
    else if (v.den == 64 && rem == 1) fracWord = "a sixty-fourth";
    else if (v.den == 64) fracWord = format("%d sixty-fourths", rem);
    else fracWord = format("%d over %d", rem, v.den);
    if (whole == 0) return fracWord ~ " inch";
    return format("%d and %s inches", whole, fracWord);
}

struct SpatialFaultInsight {
    bool      triggered = false;
    int       tripCount24h = 0;
    double    clusterPosInches = 0.0;
    char[220] displayNote = 0;
    char[180] spokenNote = 0;
}

private string ordinalCapitalized(int n) {
    switch (n) {
        case 1: return "First";
        case 2: return "Second";
        case 3: return "Third";
        case 4: return "Fourth";
        case 5: return "Fifth";
        case 6: return "Sixth";
        default: return format("%dth", n);
    }
}

/// Evaluate whether `posInches` / `posPulses` lies inside a >= 3-trip spatial fault cluster (last 24h)
SpatialFaultInsight evaluateSpatialFaultCluster(
    BobCartridgeDb db,
    double posInches,
    double posPulses
) {
    SpatialFaultInsight res;
    if (db is null) return res;

    double meanIn = posInches;
    int cnt = db.countSpatialFaultCluster24h(posInches, posPulses, 0.50, 5000.0, meanIn);
    if (cnt < 3) return res;

    res.triggered        = true;
    res.tripCount24h     = cnt;
    res.clusterPosInches = meanIn;

    long qtr64 = cast(long)round(posInches * 64.0);
    ShopRational approxPos = ShopRational.make(qtr64, 64);
    char[64] mixB = 0;
    approxPos.formatMixed64(mixB);
    auto mixStr = cstrSlice(mixB.ptr, mixB.length);

    string spkPos = formatSpokenInchesLocal(approxPos);
    string ordStr = ordinalCapitalized(cnt);

    copyFixed(res.displayNote, format(
        "[REPEAT-FAULT CLUSTER: %s trip (%d in 24h) within +/-0.50\" of %s (%.3f\"). Inspect mechanical binding, rail debris, or coupler slip at that travel mark.]",
        ordStr, cnt, mixStr, posInches
    ));
    copyFixed(res.spokenNote, format(
        "%s fault near %s today. Inspect mechanical binding at that travel mark.",
        ordStr, spkPos
    ));
    return res;
}

/// 10 Hz edge-triggered state transition detector (`@nogc` fast-path when steady)
struct EpisodicMemoryTracker {
    bool initialized = false;
    int  prevNicCarrier = -1;
    int  prevEcatBusUp = -1;
    int  prevAxisEStop = 0;
    uint prevInterlockTrips = 0;
    int  prevEffectiveFault = 0;

    private static int effectiveFaultCode(const ref ProprioceptiveSnapshot p) @nogc nothrow pure {
        if (p.driveErrorCode != 0) return p.driveErrorCode;
        if (p.axisFaultCode != 0)  return p.axisFaultCode;
        return 0;
    }

    /// O(1) @nogc check — returns false immediately on steady-state ticks (99.99% of ticks)
    bool checkAndAdvanceEdgesNogc(
        const ref ProprioceptiveSnapshot p,
        out int oldCarrier,
        out int oldBusUp,
        out int oldEStop,
        out uint oldIlTrips,
        out int oldFault
    ) @nogc nothrow {
        int curFault = effectiveFaultCode(p);
        if (!initialized) {
            initialized        = true;
            prevNicCarrier     = p.nicCarrier;
            prevEcatBusUp      = p.ecatBusUp;
            prevAxisEStop      = p.axisEStop;
            prevInterlockTrips = p.interlockTrips;
            prevEffectiveFault = curFault;
            return false;
        }

        bool changed = (p.nicCarrier != prevNicCarrier) ||
                       (p.ecatBusUp != prevEcatBusUp) ||
                       (p.axisEStop != prevAxisEStop) ||
                       (p.interlockTrips > prevInterlockTrips) ||
                       (curFault != prevEffectiveFault);
        if (!changed) return false;

        oldCarrier = prevNicCarrier;
        oldBusUp   = prevEcatBusUp;
        oldEStop   = prevAxisEStop;
        oldIlTrips = prevInterlockTrips;
        oldFault   = prevEffectiveFault;

        prevNicCarrier     = p.nicCarrier;
        prevEcatBusUp      = p.ecatBusUp;
        prevAxisEStop      = p.axisEStop;
        prevInterlockTrips = p.interlockTrips;
        prevEffectiveFault = curFault;
        return true;
    }

    /// Persist genuine state transitions to `episodic_events` and check spatial fault clustering
    SpatialFaultInsight recordSnapshotTransitions(
        BobCartridgeDb db,
        const ref ProprioceptiveSnapshot p,
        ulong nowMonoMs
    ) {
        SpatialFaultInsight cluster;
        if (db is null) return cluster;

        int oldCarrier = 0, oldBusUp = 0, oldEStop = 0, oldFault = 0;
        uint oldIlTrips = 0;
        if (!checkAndAdvanceEdgesNogc(p, oldCarrier, oldBusUp, oldEStop, oldIlTrips, oldFault)) {
            return cluster;
        }

        string iface = cstrSlice(p.ecatIface.ptr, p.ecatIface.length).idup;
        if (iface.length == 0) iface = "enp8s0";

        if (p.nicCarrier != oldCarrier) {
            if (p.nicCarrier == 0) {
                db.appendEpisodicEvent(
                    nowMonoMs, "BUS_STATE", "FAULT", iface, 0,
                    p.axisActualPosIn, p.driveActualPosPulses,
                    format("Fieldbus NIC %s carrier dropped offline", iface)
                );
            } else {
                db.appendEpisodicEvent(
                    nowMonoMs, "BUS_STATE", "INFO", iface, 1,
                    p.axisActualPosIn, p.driveActualPosPulses,
                    format("Fieldbus NIC %s carrier link restored", iface)
                );
            }
        }

        if (p.ecatBusUp != oldBusUp) {
            if (p.ecatBusUp == 0) {
                db.appendEpisodicEvent(
                    nowMonoMs, "BUS_STATE", "WARN", "ECAT", 0,
                    p.axisActualPosIn, p.driveActualPosPulses,
                    "EtherCAT fieldbus dropped out of Operational state"
                );
            } else {
                db.appendEpisodicEvent(
                    nowMonoMs, "BUS_STATE", "INFO", "ECAT", 1,
                    p.axisActualPosIn, p.driveActualPosPulses,
                    format("EtherCAT fieldbus Operational (%d slaves, WKC %d/%d)",
                           p.ecatSlaveCount, p.ecatWkcActual, p.ecatWkcExpected)
                );
            }
        }

        if (p.axisEStop != oldEStop) {
            if (p.axisEStop != 0) {
                db.appendEpisodicEvent(
                    nowMonoMs, "INTERLOCK_TRIP", "FAULT", "ESTOP", 1,
                    p.axisActualPosIn, p.driveActualPosPulses,
                    format("Emergency Stop asserted at %.3f in", p.axisActualPosIn)
                );
            } else {
                db.appendEpisodicEvent(
                    nowMonoMs, "FAULT_CLEARED", "INFO", "ESTOP", 0,
                    p.axisActualPosIn, p.driveActualPosPulses,
                    "Emergency Stop circuit released"
                );
            }
        }

        if (p.interlockTrips > oldIlTrips) {
            db.appendEpisodicEvent(
                nowMonoMs, "INTERLOCK_TRIP", "WARN", "SAFETY_INTERLOCK", cast(int)p.interlockTrips,
                p.axisActualPosIn, p.driveActualPosPulses,
                format("Safety interlock tripped (count=%u)", p.interlockTrips)
            );
        }

        int curFault = effectiveFaultCode(p);
        if (curFault != oldFault) {
            if (curFault != 0) {
                db.appendEpisodicEvent(
                    nowMonoMs, "FAULT_LATCH", "FAULT", "BACKSTOP", curFault,
                    p.axisActualPosIn, p.driveActualPosPulses,
                    format("Fault 0x%04X latched on BACKSTOP at %.3f in (%.0f pulses)",
                           curFault & 0xFFFF, p.axisActualPosIn, p.driveActualPosPulses)
                );
                cluster = evaluateSpatialFaultCluster(db, p.axisActualPosIn, p.driveActualPosPulses);
            } else {
                db.appendEpisodicEvent(
                    nowMonoMs, "FAULT_CLEARED", "INFO", "BACKSTOP", 0,
                    p.axisActualPosIn, p.driveActualPosPulses,
                    format("Fault 0x%04X cleared on BACKSTOP", oldFault & 0xFFFF)
                );
            }
        }

        return cluster;
    }
}
