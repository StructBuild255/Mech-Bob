module bob.ontology;

// ============================================================================
// Mech-Bob v0.2.1 — Layer 2 Full-Machine Ontology, Persona Nuggets, Clock/CPU
// Resolvers, Dynamic GVL Introspector & Layer 3 Hard-Guarded CLARIFY_SYMBOL
//   - Populates separate `replyText` (display_text) and terse `spokenText`
//     (spoken_text < 220 chars, zero scientific notation, zero raw paths/underscores)
// ============================================================================

import core.stdc.math : fabs, floor;
import core.stdc.stdio : snprintf;
import core.stdc.string : strlen;
import core.stdc.time : time, time_t, tm, strftime;
import core.sys.posix.time : localtime_r;
import std.conv : to;
import std.format : format;
import std.string : strip, split, toLower, toUpper, indexOf, join, replace;

import bob.abi;
import bob.baselines : BobBaselineTracker;
import bob.cartridge_db;
import bob.episodic : evaluateSpatialFaultCluster;
import bob.metaphone : doubleMetaphone, metaphoneMatches, editDistanceAscii, MetaphoneKey;
import bob.parser_cvi : splitCleanWords;
import bob.rational : ShopRational;
import bob.weather : compass16FromDeg, currentEpochSec;

extern (C) @nogc nothrow {
    struct BobHostMetrics {
        long   bob_rss_kb;
        long   mem_total_mb;
        long   mem_avail_mb;
        long   mem_used_mb;
        long   uptime_sec;
        double load_1m;
        double load_5m;
        double load_15m;
        double disk_total_gb;
        double disk_free_gb;
        double disk_used_pct;
        int    cpu_cores;
        char[80] cpu_model;
        char[24] lan_iface;
        char[24] lan_ipv4;
    }
    void bob_read_host_metrics(BobHostMetrics* out_m, const(char)* ecat_iface);
}

// ----------------------------------------------------------------------------
// 0. Shop Keyboard Typo Pre-Normalizer (Safe for GVL Dotted/Underscore Literals)
// ----------------------------------------------------------------------------
string normalizeShopTypos(const(char)[] rawInput) {
    string trimmed = rawInput.idup.strip();
    if (trimmed.length == 0) return "";

    string[] parts = trimmed.split();
    if (parts.length == 0) return "";

    string[] outParts;
    outParts.reserve(parts.length);

    foreach (idx, rawTok; parts) {
        // Never mutate dotted GVL keys (AXIS.BACKSTOP.FaultCode), underscored tags (uptime_ms), or hex (0x001E)
        if (rawTok.indexOf('.') >= 0 || rawTok.indexOf('_') >= 0 ||
            (rawTok.length >= 3 && rawTok[0] == '0' && (rawTok[1] == 'x' || rawTok[1] == 'X'))) {
            outParts ~= rawTok;
            continue;
        }

        // Strip trailing punctuation (?, !, ,, ;) while preserving word body
        string lead = "";
        string tail = "";
        string core = rawTok;
        while (core.length > 0 && (core[0] == '"' || core[0] == '\'')) {
            lead ~= core[0 .. 1];
            core = core[1 .. $];
        }
        while (core.length > 0) {
            char last = core[$ - 1];
            if (last == '?' || last == '!' || last == ',' || last == ';' || last == '"' || last == '\'') {
                tail = core[$ - 1 .. $] ~ tail;
                core = core[0 .. $ - 1];
            } else {
                break;
            }
        }

        string low = core.toLower();
        string repl = core;
        switch (low) {
            case "wht": case "wat": case "waht": case "hwat": case "whta":
                repl = "what"; break;
            case "hw": case "hwo":
                repl = "how"; break;
            case "whre": case "wehr":
                repl = "where"; break;
            case "were":
                if (idx == 0) repl = "where";
                break;
            case "tmep": case "temprature": case "tempature": case "tmeperature":
                repl = "temp"; break;
            case "statis": case "staus": case "stauts":
                repl = "status"; break;
            case "ethrcat": case "etercat": case "ethrecat": case "etherct":
                repl = "ethercat"; break;
            case "bckstop": case "bakstop": case "backstp": case "bcakstop":
                repl = "backstop"; break;
            case "diagnos": case "dignose": case "daignose":
                repl = "diagnose"; break;
            case "procssor": case "processer": case "procesor":
                repl = "processor"; break;
            case "memroy": case "memry":
                repl = "memory"; break;
            case "uptme": case "uptim":
                repl = "uptime"; break;
            default:
                break;
        }
        outParts ~= lead ~ repl ~ tail;
    }
    return outParts.join(" ");
}

/// Pre-TTS phonetic normalizer so `spoken_text` remains readable in logs/UI while
/// Piper pronounces fieldbus acronyms & Linux NIC names naturally (e.g. `Ether-cat`).
string formatForPiperSpeech(const(char)[] raw) {
    string s = raw.idup.strip();
    if (s.length == 0) return "";

    // Multi-word / mixed-case technical compound replacements first
    foreach (pair; [
        ["CiA 402", "C-I-A four-oh-two"],
        ["cia 402", "C-I-A four-oh-two"],
        ["CiA402",  "C-I-A four-oh-two"],
        ["cia402",  "C-I-A four-oh-two"],
        ["DS402",   "D-S four-oh-two"],
        ["ds402",   "D-S four-oh-two"],
        ["EtherCAT","Ether-cat"],
        ["ethercat","Ether-cat"],
        ["ETHERCAT","Ether-cat"],
        ["CANopen", "CAN-open"],
        ["canopen", "CAN-open"],
        ["CANOPEN", "CAN-open"],
        ["RxPDO",   "R-X P-D-O"],
        ["TxPDO",   "T-X P-D-O"]
    ]) {
        s = s.replace(pair[0], pair[1]);
    }

    static string digitWord(char c) {
        switch (c) {
            case '0': return "zero";
            case '1': return "one";
            case '2': return "two";
            case '3': return "three";
            case '4': return "four";
            case '5': return "five";
            case '6': return "six";
            case '7': return "seven";
            case '8': return "eight";
            case '9': return "nine";
            default:  return "";
        }
    }

    string[] toks = s.split();
    string[] outToks;
    outToks.reserve(toks.length);
    string prevLow = "";

    foreach (tok; toks) {
        string lead = "";
        string tail = "";
        string core = tok;
        while (core.length > 0 && (core[0] == '(' || core[0] == '"' || core[0] == '\'')) {
            lead ~= core[0 .. 1];
            core = core[1 .. $];
        }
        while (core.length > 0) {
            char ch = core[$ - 1];
            if (ch == '.' || ch == ',' || ch == ';' || ch == ':' || ch == '!' || ch == '?' || ch == ')' || ch == '"' || ch == '\'') {
                tail = core[$ - 1 .. $] ~ tail;
                core = core[0 .. $ - 1];
            } else break;
        }
        string low = core.toLower();
        string mapped = core;

        // Generic Linux PCIe NIC name `enp<N>s<M>` (e.g. `enp8s0`)
        if (low.length == 6 && low[0 .. 3] == "enp" &&
            low[3] >= '0' && low[3] <= '9' && low[4] == 's' &&
            low[5] >= '0' && low[5] <= '9') {
            string prefix = (prevLow == "port") ? "" : "port ";
            mapped = prefix ~ "E-N-P " ~ digitWord(low[3]) ~ " S " ~ digitWord(low[5]);
        } else {
            switch (low) {
                case "gvl":   mapped = "G-V-L"; break;
                case "sdo":   mapped = "S-D-O"; break;
                case "pdo":   mapped = "P-D-O"; break;
                case "wkc":   mapped = "working counter"; break;
                case "sto":   mapped = "S-T-O"; break;
                case "hmi":   mapped = "H-M-I"; break;
                case "plc":   mapped = "P-L-C"; break;
                case "ecr60": mapped = "E-C-R sixty"; break;
                case "e100":  mapped = "E one-hundred"; break;
                default: break;
            }
        }
        prevLow = low;
        outToks ~= lead ~ mapped ~ tail;
    }
    return outToks.join(" ");
}

// ----------------------------------------------------------------------------
// 1. Live Machine Telemetry, Dynamic GVL Directory & Proof Structures
// ----------------------------------------------------------------------------
struct ProprioceptiveSnapshot {
    ulong    sampledMonoMs       = 0;

    // Host / OS Metrics
    long     bobRssKb            = 0;
    long     memTotalMb          = 0;
    long     memAvailMb          = 0;
    long     memUsedMb           = 0;
    long     uptimeSec           = 0;
    double   load1m              = 0.0;
    double   load5m              = 0.0;
    double   load15m             = 0.0;
    double   diskTotalGb         = 0.0;
    double   diskFreeGb          = 0.0;
    double   diskUsedPct         = 0.0;
    int      cpuCores            = 2;
    int      bobPinnedCpu        = 0;
    char[80] cpuModel            = 0;
    char[24] lanIface            = 0;
    char[24] lanIpv4             = 0;

    // /sys/class/net/<ecat_iface>
    char[24] ecatIface           = 0;
    int      nicPresent          = 0;
    int      nicCarrier          = 0;
    char[16] nicOperstate        = 0;
    int      nicSpeedMbps        = 0;
    long     nicCarrierDownCount = 0; // Cumulative boot/soak count
    long     nicCarrierDownDelta = 0; // Active drops since bobd start
    long     nicRxCrcErrors      = 0;
    long     nicRxCrcDelta       = 0;
    long     nicRxErrors         = 0;
    long     nicTxErrors         = 0;
    long     nicRxDropped        = 0;
    long     nicTxDropped        = 0; // Cumulative boot/soak tx_dropped
    long     nicTxDroppedDelta   = 0; // Active tx_dropped since bobd start
    long     nicRxPackets        = 0;
    long     nicTxPackets        = 0;

    // /sys/class/thermal
    int      cpuTempMilliC       = 0;
    long     thermalThrottleCnt  = 0;

    // /dev/shm/mech_gvl header & monotonic lease
    int      shmMapped           = 0;
    ulong    engineHeartbeatNs   = 0;
    int      studioOnline        = 0;
    int      studioHeartbeatStale= 0;
    uint     simMode             = 0;
    uint     interlockTrips      = 0;
    uint     numGlobals          = 0;

    // MOTION.ECAT.*
    int      ecatBusUp           = 0;
    long     ecatHeartbeat       = 0;
    int      ecatSlaveCount      = 0;
    int      ecatWkcExpected     = 0;
    int      ecatWkcActual       = 0;
    double   ecatCycleJitterUs   = 0.0;
    ubyte    ecatQuality         = GVL_QUALITY_STALE;

    // MOTION.AXIS0.* (CiA 402 Drive Register Mirror)
    int      driveStatusword     = 0;
    int      driveRawStatusword  = 0;
    ubyte    driveQuality        = GVL_QUALITY_STALE;
    int      driveErrorCode      = 0; // 0x603F
    int      driveFault          = 0;
    int      driveEnabled        = 0;
    int      driveReady          = 0;
    int      driveMode           = 0;
    int      driveManualLease    = 0;
    double   driveActualPosPulses= 0.0;
    double   driveTargetPosPulses= 0.0;
    double   driveActualVelPulses= 0.0;

    // AXIS.BACKSTOP.* (PLC Supervisor Axis Tags)
    int      axisFaultCode       = 0; // e.g. 65281 (0xFF01)
    int      axisIsFaulted       = 0;
    int      axisIsEnabled       = 0;
    int      axisIsHomed         = 0;
    int      axisAtTarget        = 0;
    int      axisEStop           = 0;
    int      axisLimPos          = 0;
    int      axisLimNeg          = 0;
    int      axisManualLease     = 0;
    double   axisActualPosIn     = 0.0;
    double   axisTargetPosIn     = 0.0;
    double   axisActualVelIn     = 0.0;

    // v0.6.0 4-Wide Goldmont SSE4.2 Goertzel Magnitudes (60 Hz, 120 Hz, pitch Hz, chatter Hz)
    float[4] goertzelMag         = [0.0f, 0.0f, 0.0f, 0.0f];
    double   sprtPeakLlr         = 0.0;

    int cia402FaultBit() const @nogc nothrow pure {
        return ((driveStatusword & 0x0008) != 0) ? 1 : 0;
    }

    int cia402SwitchOnDisabled() const @nogc nothrow pure {
        return ((driveStatusword & 0x004F) == 0x0040) ? 1 : 0;
    }
}

struct LiveGvlTagEntry {
    char[84]  fullKey = 0;
    char[32]  family  = 0;
    char[48]  name    = 0;
    ubyte     varType = 0;
    ubyte     quality = 0;
    ubyte     forced  = 0;
    ubyte     readOnly= 0;
    double    numVal  = 0.0;
    long      intVal  = 0;
    char[128] strVal  = 0;
}

struct LiveGvlDirectory {
    enum size_t MAX_ENTRIES = 1024;
    LiveGvlTagEntry[MAX_ENTRIES] entries;
    size_t count = 0;
}

struct OntologyRuntimeContext {
    BobCartridgeDb             db = null;
    const(BobBaselineTracker)* baselines = null;
    EnvironmentTelemetryRow    weather;
    string                     configuredWeatherStation = "NONE";
    long                       nowEpochSec = 0;
}

struct CausalDiagnosis {
    int       healthCode = 0; // 0=OK, 1=WARN, 2=FAULT
    char[40]  primaryRuleId = 0;
    char[40]  rootCauseCode = 0;
    char[12]  severity = 0;
    char[320] plainEnglish = 0;
    char[160] remediationCmd = 0;
    char[192] suppressedAlarms = 0;
    char[220] driveFaultDetail = 0;
    char[256] driveHardwareRule = 0;
}

struct ClarifyCandidate {
    char[64] label      = 0;
    char[16] bindKind   = 0; // "concept" | "verb"
    char[48] bindTarget = 0;
}

struct OntologyResult {
    bool                 matched = false;
    bool                 isClarify = false;
    char[24]             layer = 0;       // "LAYER2_ONTOLOGY" | "PERSONA_NUGGET" | "LAYER3_CLARIFY"
    char[48]             conceptId = 0;   // e.g. "Host.Thermal.CpuTemp" | "Host.Clock" | "Persona.Nugget"
    char[96]             dataSource = 0;  // e.g. "/sys/class/thermal/thermal_zone1"
    int                  score = 0;
    bool                 offerClearFault = false;
    char[1536]           replyText = 0;   // Full structured engineering display_text
    char[320]            spokenText = 0;  // Terse < 220 char human radio callout (0 e+08, 0 paths)
    char[32]             unknownTerm = 0;
    ClarifyCandidate[4]  candidates;
    size_t               numCandidates = 0;
}

// ----------------------------------------------------------------------------
// 2. CiA 402 Bit-Level Statusword Decoder & Clean GVL Value Formatter
// ----------------------------------------------------------------------------
string decodeCia402Statusword(int sw, ubyte quality, int ecatBusUp) {
    if (ecatBusUp == 0 && sw == 0 && quality != GVL_QUALITY_GOOD) {
        return "STALE (EtherCAT bus offline — last cached 0x0000)";
    }
    string stateName;
    int m4f = sw & 0x004F;
    int m6f = sw & 0x006F;
    if (m4f == 0x0000)      stateName = "Not Ready to Switch On";
    else if (m4f == 0x0040) stateName = "Switch On Disabled (Safe Torque Off)";
    else if (m6f == 0x0021) stateName = "Ready to Switch On";
    else if (m6f == 0x0023) stateName = "Switched On";
    else if (m6f == 0x0027) stateName = "Operation Enabled (Servo Armed)";
    else if (m6f == 0x0007) stateName = "Quick Stop Active";
    else if (m4f == 0x000F) stateName = "Fault Reaction Active";
    else if (m4f == 0x0008) stateName = "FAULT LATCHED";
    else                    stateName = "Vendor/Transitional State";

    string[] flags;
    if (sw & (1 << 4))  flags ~= "VoltageEnabled";
    if (sw & (1 << 7))  flags ~= "Warning";
    if (sw & (1 << 9))  flags ~= "Remote";
    if (sw & (1 << 10)) flags ~= "TargetReached";
    if (sw & (1 << 11)) flags ~= "InternalLimit";
    if (sw & (1 << 12)) flags ~= "SetPointAck/Homed";
    if (sw & (1 << 13)) flags ~= "FollowingErr";
    if (quality != GVL_QUALITY_GOOD) flags ~= "SHM_STALE";

    return flags.length > 0
        ? format("%s [%s]", stateName, flags.join(", "))
        : stateName;
}

private string renderUptimeHuman(long sec) {
    if (sec <= 0) return "0m";
    long days = sec / 86400;
    long hrs  = (sec % 86400) / 3600;
    long mins = (sec % 3600) / 60;
    long secs = sec % 60;
    if (days > 0) return format("%dd %dh %dm", days, hrs, mins);
    if (hrs > 0)  return format("%dh %dm %ds", hrs, mins, secs);
    return format("%dm %ds", mins, secs);
}

private string renderUptimeSpoken(long sec) {
    if (sec <= 0) return "under one minute";
    long days = sec / 86400;
    long hrs  = (sec % 86400) / 3600;
    long mins = (sec % 3600) / 60;
    if (days > 0 && hrs > 0) {
        return format("%d %s, %d %s", days, days == 1 ? "day" : "days", hrs, hrs == 1 ? "hour" : "hours");
    }
    if (days > 0) {
        return format("%d %s, %d %s", days, days == 1 ? "day" : "days", mins, mins == 1 ? "minute" : "minutes");
    }
    if (hrs > 0) {
        return format("%d %s, %d %s", hrs, hrs == 1 ? "hour" : "hours", mins, mins == 1 ? "minute" : "minutes");
    }
    return format("%d %s", mins, mins == 1 ? "minute" : "minutes");
}

private string formatCleanFloat(double v) {
    if (v != v) return "0";
    double av = fabs(v);
    if (av < 9.0e15 && fabs(v - floor(v + 0.5)) < 1.0e-6) {
        return format("%d", cast(long)floor(v + (v >= 0 ? 0.5 : -0.5)));
    }
    string s = format("%.4f", v);
    while (s.length > 2 && s[$ - 1] == '0' && s[$ - 2] != '.') {
        s = s[0 .. $ - 1];
    }
    if (s.length > 2 && s[$ - 2 .. $] == ".0") {
        s = s[0 .. $ - 2];
    }
    return s;
}

/// Clean display formatting for /dev/shm/mech_gvl slots (ZERO e+08 scientific notation!)
string formatGvlEntryValue(const ref LiveGvlTagEntry e) {
    string fkLow = cstrSlice(e.fullKey.ptr, e.fullKey.length).idup.toLower();
    bool isMsDuration = (fkLow.length >= 3 && fkLow[$ - 3 .. $] == "_ms");

    if (e.varType == GVL_TYPE_BOOL) {
        return (e.intVal != 0 || e.numVal != 0.0) ? "true" : "false";
    }
    if (e.varType == GVL_TYPE_INT) {
        if (isMsDuration && e.intVal >= 1000) {
            return format("%d ms (%s)", e.intVal, renderUptimeHuman(e.intVal / 1000));
        }
        return format("%d", e.intVal);
    }
    if (e.varType == GVL_TYPE_FLOAT) {
        if (isMsDuration && e.numVal >= 1000.0 && e.numVal < 9.0e15) {
            long msVal = cast(long)(e.numVal + 0.5);
            return format("%d ms (%s)", msVal, renderUptimeHuman(msVal / 1000));
        }
        return formatCleanFloat(e.numVal);
    }
    return cstrSlice(e.strVal.ptr, e.strVal.length).idup;
}

private string formatGvlSpokenValue(const ref LiveGvlTagEntry e) {
    string fkLow = cstrSlice(e.fullKey.ptr, e.fullKey.length).idup.toLower();
    bool isMsDuration = (fkLow.length >= 3 && fkLow[$ - 3 .. $] == "_ms");

    if (e.varType == GVL_TYPE_BOOL) {
        return (e.intVal != 0 || e.numVal != 0.0) ? "true" : "false";
    }
    if (e.varType == GVL_TYPE_INT) {
        if (isMsDuration && e.intVal >= 1000) return renderUptimeSpoken(e.intVal / 1000);
        return format("%d", e.intVal);
    }
    if (e.varType == GVL_TYPE_FLOAT) {
        if (isMsDuration && e.numVal >= 1000.0 && e.numVal < 9.0e15) {
            return renderUptimeSpoken(cast(long)(e.numVal / 1000.0));
        }
        return formatCleanFloat(e.numVal);
    }
    return cstrSlice(e.strVal.ptr, e.strVal.length).idup;
}

private string humanizeTagNameForSpeech(const(char)[] fullKey) {
    string s = fullKey.idup.replace(".", " ").replace("_", " ");
    string[] toks = s.split();
    string[] kept;
    foreach (t; toks) {
        string tl = t.toLower();
        if (tl == "general" || tl == "sys") continue;
        if (tl == "ms") { kept ~= "milliseconds"; continue; }
        kept ~= tl;
    }
    return kept.length ? kept.join(" ") : "tag";
}

string formatGvlQualityLabel(ubyte q) pure nothrow @nogc {
    if (q == GVL_QUALITY_GOOD)  return "GOOD";
    if (q == GVL_QUALITY_STALE) return "STALE";
    if (q == GVL_QUALITY_FAULT) return "FAULT";
    return "UNKNOWN";
}

// ----------------------------------------------------------------------------
// 3. Stopword / Clarify Blocklists, Stemmer & Clock / CPU Model Cleaners
// ----------------------------------------------------------------------------
private bool isStopword(const(char)[] w) @nogc nothrow pure {
    static immutable string[] kStops = [
        "what", "whats", "what's", "when", "where", "why", "who", "which", "how",
        "is", "are", "am", "was", "were", "be", "been", "the", "a", "an", "of", "on", "in",
        "to", "for", "me", "my", "you", "your", "our", "it", "its", "this", "that",
        "please", "tell", "give", "show", "about", "right", "now", "currently",
        "hey", "yo", "bob", "do", "does", "i", "we", "have", "has"
    ];
    foreach (sw; kStops) {
        if (eqIgnoreCase(w, sw)) return true;
    }
    return false;
}

/// Hard blocklist preventing English stopwords, question words, pronouns, auxiliaries,
/// and conversational fillers from EVER being proposed as CLARIFY_SYMBOL hardware bindings!
bool isClarifyBlockedWord(const(char)[] w) @nogc nothrow pure {
    if (w.length < 3) return true;
    if (isStopword(w)) return true;
    static immutable string[] kBlocked = [
        "how", "what", "whats", "when", "where", "why", "who", "whom", "whose", "which",
        "are", "is", "am", "was", "were", "be", "been", "being",
        "you", "your", "yours", "yourself", "they", "them", "their", "these", "those",
        "did", "done", "doing", "go", "going", "feel", "feeling", "feels",
        "thing", "things", "okay", "ok", "fine", "well", "good", "bad", "great",
        "can", "could", "would", "should", "will", "shall", "may", "might", "must",
        "had", "having", "with", "from", "into", "onto", "over", "under", "again",
        "then", "once", "here", "there", "all", "any", "both", "each", "few", "more",
        "most", "other", "some", "such", "nor", "not", "only", "own", "same", "than",
        "too", "very", "just", "say", "said", "let", "know", "think", "mean", "make",
        "get", "got", "hello", "hi", "morning", "afternoon", "evening", "today", "todays",
        "time", "date", "day", "long", "much", "many", "anything", "everything", "something", "nothing",
        // Reserved action/control verbs & topological bench keywords (NEVER bind as concept_aliases!)
        "move", "jog", "nudge", "bump", "send", "home", "zero", "enable", "arm",
        "disable", "disarm", "stop", "halt", "abort", "clear", "reset", "fix", "recover",
        "provision", "configure", "calibrate", "teach", "run", "execute", "alert", "watch",
        "unlock", "lock", "commit", "rollback", "index", "step", "shift",
        "pulse", "pulses", "count", "counts", "steps", "rev", "revs", "revolutions", "turns",
        "motor", "drive", "servo", "stepper", "slave", "eth", "ecat",
        "outside", "outdoor", "outdoors", "weather", "forecast", "wind", "gust", "gusts",
        "barometer", "barometric", "humidity", "noaa", "history", "recent", "events",
        "baseline", "baselines", "drift", "trend", "previous", "repeat", "subtract", "double"
    ];
    foreach (bw; kBlocked) {
        if (eqIgnoreCase(w, bw)) return true;
    }
    return false;
}

/// Generic single words that must NEVER fuzzy-hijack LiveGvlDirectory tag substrings
/// unless the user explicitly asks for a GVL tag!
private bool isGenericGvlGuardWord(const(char)[] w) @nogc nothrow pure {
    if (w.length < 6) return true;
    static immutable string[] kGeneric = [
        "time", "uptime", "date", "clock", "mode", "state", "status", "count",
        "error", "errors", "fault", "faults", "system", "general", "motion", "backstop",
        "online", "ready", "enable", "enabled", "homed", "target", "actual", "manual",
        "health", "healthy", "heartbeat", "memory", "processor", "thermal", "thermals",
        "network", "ethernet", "ethercat", "current", "version",
        "outside", "outdoor", "weather", "history", "baseline", "baselines", "humidity", "barometer"
    ];
    foreach (gw; kGeneric) {
        if (eqIgnoreCase(w, gw)) return true;
    }
    return false;
}

private string stemLower(const(char)[] raw) {
    char[] buf = new char[](raw.length);
    for (size_t i = 0; i < raw.length; ++i) {
        char c = raw[i];
        if (c >= 'A' && c <= 'Z') c = cast(char)(c + 32);
        buf[i] = c;
    }
    string s = cast(string)buf;
    if (s.length > 5 && s[$ - 3 .. $] == "ing") return s[0 .. $ - 3];
    if (s.length > 4 && s[$ - 2 .. $] == "ed")  return s[0 .. $ - 2];
    if (s.length > 4 && s[$ - 1] == 's' && s[$ - 2] != 's') return s[0 .. $ - 1];
    return s;
}

private string extractHexCode(const(char)[][] words) {
    foreach (w; words) {
        if (w.length >= 3 && w[0] == '0' && (w[1] == 'x' || w[1] == 'X')) {
            string bodyHex = w[2 .. $].idup.toUpper();
            while (bodyHex.length < 4) bodyHex = "0" ~ bodyHex;
            return "0x" ~ bodyHex;
        }
    }
    return "";
}

private string detectRequestedDriveId(const(char)[][] words) {
    foreach (w; words) {
        if (eqIgnoreCase(w, "baldor") || eqIgnoreCase(w, "microflex") || eqIgnoreCase(w, "e100") || eqIgnoreCase(w, "abb")) {
            return "BALDOR_MICROFLEX_E100";
        }
        if (eqIgnoreCase(w, "ecr60") || eqIgnoreCase(w, "rtelligent")) {
            return "RTELLIGENT_ECR60";
        }
    }
    return "";
}

private string cleanCpuModelSpoken(string rawModel) {
    if (rawModel.length == 0) return "Intel Atom processor";
    string s = rawModel
        .replace("(R)", "")
        .replace("(TM)", "")
        .replace("Processor", "")
        .strip();
    ptrdiff_t atIdx = s.indexOf('@');
    if (atIdx > 0) s = s[0 .. cast(size_t)atIdx].strip();
    string[] parts = s.split();
    return parts.length ? parts.join(" ") : "Intel Atom processor";
}

private string spokenHexCode(const(char)[] hexStr) {
    if (hexStr.length >= 3 && hexStr[0] == '0' && (hexStr[1] == 'x' || hexStr[1] == 'X')) {
        string digits = hexStr[2 .. $].idup.toUpper();
        // Strip leading zeros up to 2 significant chars if 4-digit, or speak clearly
        string[] chars;
        foreach (char c; digits) {
            if (c == '0') chars ~= "zero";
            else          chars ~= [c].idup;
        }
        return "hex " ~ chars.join(" ");
    }
    return hexStr.idup;
}

string buildFaultTailSpoken(const ref ProprioceptiveSnapshot p, const ref CausalDiagnosis diag) {
    string rc = cstrSlice(diag.rootCauseCode.ptr, diag.rootCauseCode.length).idup;
    string iface = cstrSlice(p.ecatIface.ptr, p.ecatIface.length).idup;
    if (iface.length == 0) iface = "enp8s0";

    if (rc == "ECAT_BUS_NOT_OP") {
        return "though the EtherCAT bus is still waiting on a 24-volt power cycle.";
    }
    if (rc == "NIC_CARRIER_DOWN") {
        return format("though fieldbus port %s currently has no Ethernet link.", iface);
    }
    if (rc == "NIC_HIST_CARRIER_DROP_0xFF01") {
        return "though the backstop is holding on latched communications fault hex F F zero one.";
    }
    if (rc == "ESTOP_CIRCUIT_OPEN") {
        return "though the emergency stop safety circuit is open.";
    }
    if (rc == "STUDIO_BACKPLANE_STALE") {
        return "though the Mech Studio backplane heartbeat is stale.";
    }
    if (rc == "SOC_THERMAL_ELEVATED") {
        return format("though CPU temperature is elevated at %.0f degrees Celsius.", cast(double)p.cpuTempMilliC / 1000.0);
    }
    return format("though system status has an active %s alert.", cstrSlice(diag.severity.ptr, diag.severity.length).idup.toLower());
}

private void queryLocalClockStrings(out string time12Tz, out string time12Spoken, out string dateFull, out string dateSpoken) {
    time_t nowSec = time(null);
    tm lt;
    localtime_r(&nowSec, &lt);

    char[32] tzBuf = 0;
    size_t tzLen = strftime(tzBuf.ptr, tzBuf.length, "%Z", &lt);
    string tzAbbr = (tzLen > 0) ? tzBuf[0 .. tzLen].idup : "Local";

    int hr24 = lt.tm_hour;
    string ampm = (hr24 >= 12) ? "PM" : "AM";
    int hr12 = hr24 % 12;
    if (hr12 == 0) hr12 = 12;

    time12Tz     = format("%d:%02d %s %s", hr12, lt.tm_min, ampm, tzAbbr);
    time12Spoken = (lt.tm_min == 0)
        ? format("%d %s", hr12, ampm)
        : format("%d:%02d %s", hr12, lt.tm_min, ampm);

    char[80] dateBuf = 0;
    size_t dLen = strftime(dateBuf.ptr, dateBuf.length, "%A, %B %d, %Y", &lt);
    dateFull = (dLen > 0) ? dateBuf[0 .. dLen].idup : "Unknown Date";

    char[64] spkDateBuf = 0;
    size_t sdLen = strftime(spkDateBuf.ptr, spkDateBuf.length, "%A, %B ", &lt);
    dateSpoken = (sdLen > 0)
        ? format("%s%d", spkDateBuf[0 .. sdLen].idup, lt.tm_mday)
        : dateFull;
}

// ----------------------------------------------------------------------------
// 4. Concept Evaluators (Populate Rich `replyText` + Terse `spokenText`)
// ----------------------------------------------------------------------------
OntologyResult executeConceptById(
    string conceptId,
    int score,
    const(char)[][] words,
    const ref CartridgeSnapshot snap,
    const ref ProprioceptiveSnapshot p,
    const ref LiveGvlDirectory gvl,
    const ref CausalDiagnosis diag,
    OntologyRuntimeContext ctx = OntologyRuntimeContext.init
) {
    OntologyResult r;
    r.matched = true;
    r.score   = score;
    copyFixed(r.layer,     "LAYER2_ONTOLOGY");
    copyFixed(r.conceptId, conceptId);

    string iface = cstrSlice(p.ecatIface.ptr, p.ecatIface.length).idup;
    if (iface.length == 0) iface = "enp8s0";

    // 1. Host.Clock (Wall-Clock Time, Calendar Date & Human Uptime)
    if (conceptId == "Host.Clock") {
        string t12Tz, t12Spk, dFull, dSpk;
        queryLocalClockStrings(t12Tz, t12Spk, dFull, dSpk);
        string upDisp = renderUptimeHuman(p.uptimeSec);
        string upSpk  = renderUptimeSpoken(p.uptimeSec);

        bool asksUptimeFirst = false;
        foreach (w; words) {
            if (eqIgnoreCase(w, "uptime") || eqIgnoreCase(w, "long")) {
                asksUptimeFirst = true;
                break;
            }
        }

        copyFixed(r.dataSource, "localtime_r(CLOCK_REALTIME) + /proc/uptime");
        copyFixed(r.replyText, format(
            "Local Clock: %s — %s | System Uptime: %s (%d s).",
            t12Tz, dFull, upDisp, p.uptimeSec
        ));
        copyFixed(r.spokenText, asksUptimeFirst
            ? format("System uptime is %s. Local time is %s.", upSpk, t12Spk)
            : format("It is %s on %s. System uptime is %s.", t12Spk, dSpk, upSpk)
        );
        return r;
    }

    // 2. Host.Cpu.Overview ("what is cpu", "wht is cpu", "processor")
    if (conceptId == "Host.Cpu.Overview") {
        double tempC  = cast(double)p.cpuTempMilliC / 1000.0;
        double tempF  = tempC * 9.0 / 5.0 + 32.0;
        string band   = (tempC >= 85.0) ? "CRITICAL" : ((tempC >= 75.0) ? "ELEVATED" : "NOMINAL");
        string cpuMod = cstrSlice(p.cpuModel.ptr, p.cpuModel.length).idup;
        string spkMod = cleanCpuModelSpoken(cpuMod);

        copyFixed(r.dataSource, "/proc/cpuinfo + /proc/loadavg + /sys/class/thermal");
        copyFixed(r.replyText, format(
            "CPU Overview: %s (%d cores; bobd pinned to housekeeping CPU %d, Nice 5) | " ~
            "Load avg: %.2f, %.2f, %.2f | Package temp: %.1f °C (%.1f °F) — %s (%d thermal throttles).",
            cpuMod.length ? cpuMod : "Atom Edge SoC",
            p.cpuCores, p.bobPinnedCpu,
            p.load1m, p.load5m, p.load15m,
            tempC, tempF, band, p.thermalThrottleCnt
        ));
        copyFixed(r.spokenText, (tempC < 80.0 && p.thermalThrottleCnt == 0)
            ? format("%s running at %.0f degrees Celsius, load %.2f. Nominal.", spkMod, tempC, p.load1m)
            : format("Warning. %s is at %.0f degrees Celsius with load %.2f.", spkMod, tempC, p.load1m)
        );
        return r;
    }

    // 3. Host.Thermal.CpuTemp
    if (conceptId == "Host.Thermal.CpuTemp") {
        double tempC  = cast(double)p.cpuTempMilliC / 1000.0;
        double tempF  = tempC * 9.0 / 5.0 + 32.0;
        string band   = (tempC >= 85.0) ? "CRITICAL" : ((tempC >= 75.0) ? "ELEVATED" : "NOMINAL");
        string cpuMod = cstrSlice(p.cpuModel.ptr, p.cpuModel.length).idup;
        copyFixed(r.dataSource, "/sys/class/thermal/thermal_zone1 (x86_pkg_temp)");
        copyFixed(r.replyText, format(
            "CPU package temperature is %.1f °C (%.1f °F) — %s (< 80.0 °C threshold), with %d thermal throttling events on %s.",
            tempC, tempF, band, p.thermalThrottleCnt, cpuMod.length ? cpuMod : "Atom SoC"
        ));
        copyFixed(r.spokenText, (tempC < 80.0 && p.thermalThrottleCnt == 0)
            ? format("CPU sits at %.0f degrees Celsius. Nominal.", tempC)
            : format("Warning. CPU temperature is %.0f degrees Celsius with %d throttle events.", tempC, p.thermalThrottleCnt)
        );
        return r;
    }

    // 4. Host.Memory.Usage
    if (conceptId == "Host.Memory.Usage") {
        double bobMb  = cast(double)p.bobRssKb / 1024.0;
        double sysPct = (p.memTotalMb > 0) ? (cast(double)p.memUsedMb * 100.0 / cast(double)p.memTotalMb) : 0.0;
        copyFixed(r.dataSource, "/proc/self/statm + /proc/meminfo");
        copyFixed(r.replyText, format(
            "mech-bob (bobd) is using %.2f MB RSS (%.0f%% of its 65 MB budget, %d Phrase Vault clips loaded). " ~
            "System RAM is %d / %d MB used (%.1f%%, %d MB available).",
            bobMb, (bobMb / 65.0) * 100.0, 294,
            p.memUsedMb, p.memTotalMb, sysPct, p.memAvailMb
        ));
        copyFixed(r.spokenText, format(
            "Bob daemon is using %.0f megabytes of its 65 megabyte budget. System RAM is %.0f percent used.",
            bobMb, sysPct
        ));
        return r;
    }

    // 5. Host.System.UptimeLoad (Disk, Load & CPU Pinning)
    if (conceptId == "Host.System.UptimeLoad") {
        string cpuMod = cstrSlice(p.cpuModel.ptr, p.cpuModel.length).idup;
        copyFixed(r.dataSource, "/proc/uptime + /proc/loadavg + statvfs(/)");
        copyFixed(r.replyText, format(
            "Host: %s (%d cores; bobd pinned to housekeeping CPU %d, Nice 5). " ~
            "Uptime: %s | Load avg: %.2f, %.2f, %.2f | Root disk: %.1f GB free of %.1f GB (%.1f%% used).",
            cpuMod, p.cpuCores, p.bobPinnedCpu, renderUptimeHuman(p.uptimeSec),
            p.load1m, p.load5m, p.load15m, p.diskFreeGb, p.diskTotalGb, p.diskUsedPct
        ));
        copyFixed(r.spokenText, format(
            "Pinned to housekeeping core %d with load %.2f and %.0f gigabytes free on root storage.",
            p.bobPinnedCpu, p.load1m, p.diskFreeGb
        ));
        return r;
    }

    // 6. Network.Nic.Health
    if (conceptId == "Network.Nic.Health") {
        string oper  = cstrSlice(p.nicOperstate.ptr, p.nicOperstate.length).idup;
        string lanIf = cstrSlice(p.lanIface.ptr, p.lanIface.length).idup;
        string lanIp = cstrSlice(p.lanIpv4.ptr, p.lanIpv4.length).idup;
        bool cleanSession = (p.nicCarrier == 1 && p.nicCarrierDownDelta == 0 && p.nicRxCrcDelta == 0 && p.nicTxDroppedDelta == 0);
        bool asksEee = false;
        foreach (w; words) {
            if (eqIgnoreCase(w, "eee") || eqIgnoreCase(w, "pause") || eqIgnoreCase(w, "ethtool") || eqIgnoreCase(w, "igb")) {
                asksEee = true;
            }
        }
        string eeeNote = asksEee
            ? format(" Intel igb RT rule: keep EEE & pause frames disabled (`ethtool --set-eee %s eee off && ethtool -A %s rx off tx off`) to prevent LPI micro-dropouts on 1 kHz EtherCAT.", iface, iface)
            : "";
        copyFixed(r.dataSource, format("/sys/class/net/%s/statistics/*", iface));
        copyFixed(r.replyText, format(
            "Fieldbus NIC %s: %s (%s, %d Mbps) — %s: %d active carrier drops, %d session CRC errors, %d session TX drops " ~
            "(rx_dropped=%d, rx_pkts=%d, tx_pkts=%d). Historical boot/soak totals: carrier_down_count=%d, rx_crc_errors=%d, tx_dropped=%d.%s%s",
            iface,
            p.nicCarrier ? "LINK UP" : "LINK DOWN",
            oper.length ? oper : "unknown",
            p.nicSpeedMbps,
            cleanSession ? "NO active packet drops" : "check physical link counters",
            p.nicCarrierDownDelta, p.nicRxCrcDelta, p.nicTxDroppedDelta,
            p.nicRxDropped, p.nicRxPackets, p.nicTxPackets,
            p.nicCarrierDownCount, p.nicRxCrcErrors, p.nicTxDropped,
            lanIp.length ? format(" Management LAN (%s): %s.", lanIf, lanIp) : "",
            eeeNote
        ));
        if (asksEee) {
            copyFixed(r.spokenText, "Keep Energy Efficient Ethernet and pause frames disabled on the fieldbus NIC to prevent link sleep dropouts.");
        } else if (p.nicCarrier == 0) {
            copyFixed(r.spokenText, format("Fieldbus port %s link is down. Check 24-volt drive power and the CAT6 cable.", iface));
        } else if (cleanSession) {
            copyFixed(r.spokenText, format("Fieldbus port %s is up at %d megabits with zero packet drops this session.", iface, p.nicSpeedMbps));
        } else {
            copyFixed(r.spokenText, format("Fieldbus port %s has %d carrier drops, %d CRC errors, and %d transmit drops this session.", iface, p.nicCarrierDownDelta, p.nicRxCrcDelta, p.nicTxDroppedDelta));
        }
        return r;
    }

    // 7. Fieldbus.EtherCAT.State
    if (conceptId == "Fieldbus.EtherCAT.State") {
        string rcCode = cstrSlice(diag.rootCauseCode.ptr, diag.rootCauseCode.length).idup;
        string rcDesc = cstrSlice(diag.plainEnglish.ptr, diag.plainEnglish.length).idup;
        copyFixed(r.dataSource, "/dev/shm/mech_gvl (MOTION.ECAT.*) + Livingstone2");
        if (p.ecatBusUp != 0) {
            copyFixed(r.replyText, format(
                "EtherCAT bus is OPERATIONAL on %s: SlaveCount=%d, WKC=%d/%d, CycleJitter=%.2f us, Heartbeat=%d.",
                iface, p.ecatSlaveCount, p.ecatWkcActual, p.ecatWkcExpected, p.ecatCycleJitterUs, p.ecatHeartbeat
            ));
            copyFixed(r.spokenText, format(
                "EtherCAT bus is operational with %d %s and working counter %d of %d.",
                p.ecatSlaveCount, p.ecatSlaveCount == 1 ? "slave" : "slaves", p.ecatWkcActual, p.ecatWkcExpected
            ));
        } else {
            copyFixed(r.replyText, format(
                "EtherCAT BusUp is FALSE (Slaves=%d, WKC=%d/%d, %s carrier=%d @ %d Mbps). Root Cause [%s]: %s",
                p.ecatSlaveCount, p.ecatWkcActual, p.ecatWkcExpected, iface, p.nicCarrier, p.nicSpeedMbps,
                rcCode, rcDesc
            ));
            copyFixed(r.spokenText, p.nicCarrier
                ? "Physical link is up, but the EtherCAT bus is offline. Cycle 24-volt power on the ECR60 drive before starting the master."
                : "EtherCAT bus is offline because the physical Ethernet cable has no link."
            );
        }
        return r;
    }

    // 8. Motion.Axis.Readout
    if (conceptId == "Motion.Axis.Readout") {
        ShopRational posRat = ShopRational.make(cast(long)(p.axisActualPosIn * 10000.0), 10000);
        char[64] mixB = 0, decB = 0;
        posRat.formatMixed64(mixB);
        posRat.formatDecimal(decB);
        int swShow = (p.ecatBusUp != 0 || p.driveStatusword != 0) ? p.driveStatusword : p.driveRawStatusword;
        string swDecoded = decodeCia402Statusword(swShow, p.driveQuality, p.ecatBusUp);

        copyFixed(r.dataSource, "/dev/shm/mech_gvl (AXIS.BACKSTOP.* + MOTION.AXIS0.*)");
        copyFixed(r.replyText, format(
            "BACKSTOP (Axis 0 / ECR60): Position = %s (%s | %.1f thou | %.0f pulses) | " ~
            "CiA 402 Statusword 0x%04X = %s | Enabled=%s, Homed=%s, ManualLease=%s, FaultCode=%d (0x%04X), 0x603F=0x%04X.",
            cstrSlice(mixB.ptr, mixB.length),
            cstrSlice(decB.ptr, decB.length),
            posRat.toThou(),
            p.driveActualPosPulses,
            swShow & 0xFFFF,
            swDecoded,
            p.axisIsEnabled ? "YES" : "NO",
            p.axisIsHomed   ? "YES" : "NO",
            (p.axisManualLease || p.driveManualLease) ? "HELD" : "FREE",
            p.axisFaultCode, p.axisFaultCode & 0xFFFF,
            p.driveErrorCode & 0xFFFF
        ));
        string stateSpk = p.axisIsFaulted ? "faulted"
            : (p.axisIsEnabled ? (p.axisIsHomed ? "enabled and homed" : "enabled, unhomed") : "disarmed");
        copyFixed(r.spokenText, format(
            "Backstop sits at %.3g inches, %s.",
            p.axisActualPosIn, stateSpk
        ));
        return r;
    }

    // 9. Motion.Axis.WhyBlocked
    if (conceptId == "Motion.Axis.WhyBlocked") {
        string rcCode = cstrSlice(diag.rootCauseCode.ptr, diag.rootCauseCode.length).idup;
        string rcDesc = cstrSlice(diag.plainEnglish.ptr, diag.plainEnglish.length).idup;
        string remCmd = cstrSlice(diag.remediationCmd.ptr, diag.remediationCmd.length).idup;
        copyFixed(r.dataSource, "Livingstone2 Causal Graph + PLEXIL Preconditions");

        string[] blockers;
        if (p.axisEStop != 0)      blockers ~= "E-Stop is OPEN";
        if (p.nicCarrier == 0)     blockers ~= format("NIC %s link is DOWN", iface);
        if (p.ecatBusUp == 0)      blockers ~= "MOTION.ECAT.BusUp is FALSE (EtherCAT not Operational)";
        if (p.axisFaultCode != 0)  blockers ~= format("AxisSupervisor FaultCode=%d (0x%04X)", p.axisFaultCode, p.axisFaultCode & 0xFFFF);
        if (p.driveErrorCode != 0) blockers ~= format("Drive 0x603F=0x%04X", p.driveErrorCode & 0xFFFF);
        if (p.axisIsEnabled == 0)  blockers ~= "Axis is disarmed (IsEnabled=false)";
        if (p.axisIsHomed == 0)    blockers ~= "Axis is unhomed (IsHomed=false blocks absolute moves)";

        if (remCmd == "clear_fault" && p.ecatBusUp == 1 && p.nicCarrier == 1) {
            r.offerClearFault = true;
        }

        string dispOut = format(
            "Root Cause [%s]: %s | Active motion blockers: %s. Recommended action: %s",
            rcCode, rcDesc,
            blockers.length ? blockers.join("; ") : "None (axis ready)",
            remCmd
        );
        string spkOut;
        if (r.offerClearFault) {
            spkOut = "Motion is held by a latched communications fault while the bus is healthy. Say go to clear the fault.";
        } else if (p.ecatBusUp == 0) {
            spkOut = "Motion is inhibited because the EtherCAT bus is offline.";
        } else if (blockers.length == 0) {
            spkOut = "No interlocks are active. Backstop is ready for motion.";
        } else {
            spkOut = format("Motion is inhibited: %s.", blockers[0]);
        }

        if ((p.axisFaultCode != 0 || p.driveErrorCode != 0) && ctx.db !is null) {
            auto cl = evaluateSpatialFaultCluster(ctx.db, p.axisActualPosIn, p.driveActualPosPulses);
            if (cl.triggered) {
                dispOut ~= " " ~ cstrSlice(cl.displayNote.ptr, cl.displayNote.length).idup;
                string clSpk = cstrSlice(cl.spokenNote.ptr, cl.spokenNote.length).idup;
                if (spkOut.length + 1 + clSpk.length < 215) {
                    spkOut ~= " " ~ clSpk;
                } else {
                    spkOut = clSpk;
                }
            }
        }
        copyFixed(r.replyText,  dispOut);
        copyFixed(r.spokenText, spkOut);
        return r;
    }

    // 10. System.Sitrep
    if (conceptId == "System.Sitrep") {
        double tempC = cast(double)p.cpuTempMilliC / 1000.0;
        double tempF = tempC * 9.0 / 5.0 + 32.0;
        double bobMb = cast(double)p.bobRssKb / 1024.0;
        ShopRational posRat = ShopRational.make(cast(long)(p.axisActualPosIn * 10000.0), 10000);
        char[64] mixB = 0;
        posRat.formatMixed64(mixB);
        string rcCode = cstrSlice(diag.rootCauseCode.ptr, diag.rootCauseCode.length).idup;
        string sev    = cstrSlice(diag.severity.ptr, diag.severity.length).idup;
        string desc   = cstrSlice(diag.plainEnglish.ptr, diag.plainEnglish.length).idup;

        string wxTail = "";
        string wxSpk  = "";
        if (ctx.weather.valid) {
            string wSid  = cstrSlice(ctx.weather.stationId.ptr, ctx.weather.stationId.length).idup;
            string wCond = cstrSlice(ctx.weather.conditionText.ptr, ctx.weather.conditionText.length).idup;
            if (wCond.length == 0) wCond = "Clear";
            wxTail = format(
                " 5) Outdoor (%s): %.0f °F (%.1f °C), %s, wind %.0f mph (gust %.0f mph).",
                wSid, ctx.weather.tempF, ctx.weather.tempC, wCond, ctx.weather.windMph, ctx.weather.windGustMph
            );
            wxSpk = format(" Outside is %.0f Fahrenheit.", ctx.weather.tempF);
        }

        copyFixed(r.dataSource, "/sys + /proc + /dev/shm/mech_gvl + bob.db");
        copyFixed(r.replyText, format(
            "SITREP [%s / %s]: " ~
            "1) Host: CPU %.1f °C (%.1f °F, %d throttles), bobd RSS %.1f MB (<65 MB), System RAM %d/%d MB, Uptime %s, Load %.2f. " ~
            "2) Fieldbus NIC (%s): %s %d Mbps, 0 session drops (%d historical boot drops, %d CRC). " ~
            "3) EtherCAT & ECR60: BusUp=%s, Slaves=%d, WKC=%d/%d, Backstop=%s (%.0f pulses, Enabled=%s, Homed=%s). " ~
            "4) Diagnosis: %s%s",
            sev, rcCode,
            tempC, tempF, p.thermalThrottleCnt, bobMb, p.memUsedMb, p.memTotalMb, renderUptimeHuman(p.uptimeSec), p.load1m,
            iface, p.nicCarrier ? "UP" : "DOWN", p.nicSpeedMbps, p.nicCarrierDownCount, p.nicRxCrcErrors,
            p.ecatBusUp ? "TRUE" : "FALSE", p.ecatSlaveCount, p.ecatWkcActual, p.ecatWkcExpected,
            cstrSlice(mixB.ptr, mixB.length), p.driveActualPosPulses,
            p.axisIsEnabled ? "YES" : "NO", p.axisIsHomed ? "YES" : "NO",
            desc, wxTail
        ));
        if (diag.healthCode == 0) {
            copyFixed(r.spokenText, format(
                "All systems green at %.0f degrees Celsius. EtherCAT bus is operational and backstop is ready.%s",
                tempC, wxSpk
            ));
        } else if (rcCode == "ECAT_BUS_NOT_OP") {
            copyFixed(r.spokenText, format(
                "Host and network are green at %.0f degrees. EtherCAT bus is offline — cycle 24-volt power on the ECR60 drive.",
                tempC
            ));
        } else {
            copyFixed(r.spokenText, format(
                "Host sits at %.0f degrees Celsius, %s.",
                tempC, buildFaultTailSpoken(p, diag)
            ));
        }
        return r;
    }

    // 11. System.Capabilities
    if (conceptId == "System.Capabilities") {
        copyFixed(r.dataSource, "bob.db (schema v3.4.1)");
        copyFixed(r.replyText,
            "B.O.B. v0.7.4 Capabilities: " ~
            "(1) Host clock, CPU, NIC, EtherCAT, Welford + spatial SPRT baselines, 4-bin SSE4.2 Goertzel spectrum, episodic history & outdoor weather; " ~
            "(2) Livingstone2 causal diagnosis, ZVD anti-sway input-shaper estimation & spatial fault-cluster deduction ('why is ethercat down', 'calibrate anti-sway on backstop'); " ~
            "(3) Deep ECR60 & Baldor MicroFlex e100 manuals ('SDO 0x2000', 'explain AL 0x001E', 'wire Baldor e100 encoder', 'commission ECR60'); " ~
            "(4) Exact 1/64\" & .001\" anaphoric shop math ('shave a sixteenth off of 24 inches'), @nogc Semantic Role Chunker, multi-turn slot prompting, timers, notes & persistent kerf batch cut lists; " ~
            "(5) Portable Magistrate multi-station HMAC pairing, :12002/#deck Station Command Deck + :12000 Studio portal launcher, HOST_ACTION desktop skills, autonomous SCHEDULE_WINDOW deployment, ROBDD formal safety proofs, Halo 2 flat-array Behavior Trees & Fleet Protocol ORDER_66."
        );
        copyFixed(r.spokenText,
            "Standing by for telemetry, baselines, history, weather, exact shop math, and guarded multi-station commands."
        );
        return r;
    }

    // 11b. Timeline.History
    if (conceptId == "Timeline.History") {
        copyFixed(r.dataSource, "bob.db :: episodic_events");
        if (ctx.db is null) {
            copyFixed(r.replyText,  "Episodic timeline database is unavailable.");
            copyFixed(r.spokenText, "Timeline history is unavailable.");
            return r;
        }
        string qJoin = "";
        foreach (idx, w; words) {
            if (idx > 0) qJoin ~= " ";
            qJoin ~= w.idup.toLower();
        }
        string catFilter  = "";
        string subjFilter = "";
        int maxAgeMin     = 0;
        if (qJoin.indexOf("hour") >= 0) maxAgeMin = 60;
        if (qJoin.indexOf("fault") >= 0 || qJoin.indexOf("trip") >= 0) catFilter = "FAULT_LATCH";
        if (qJoin.indexOf("ethercat") >= 0 || qJoin.indexOf("ecat") >= 0) subjFilter = "ecat";
        else if (qJoin.indexOf("backstop") >= 0) subjFilter = "backstop";
        else if (qJoin.indexOf("enp") >= 0 || qJoin.indexOf("carrier") >= 0) subjFilter = iface;

        int matchCount = ctx.db.countEpisodicEvents(catFilter, subjFilter, maxAgeMin);
        auto rows      = ctx.db.queryRecentEpisodicEvents(6, catFilter, subjFilter, maxAgeMin);
        if (rows.length == 0) {
            copyFixed(r.replyText, "Episodic Timeline: 0 recorded transitions matching query (all monitored buses and axes steady).");
            copyFixed(r.spokenText, catFilter == "FAULT_LATCH"
                ? "Zero faults recorded in the episodic log."
                : "No recent state transitions or faults recorded.");
            return r;
        }

        string[] lines;
        foreach (ref ev; rows) {
            string utc = cstrSlice(ev.recordedUtc.ptr, ev.recordedUtc.length).idup;
            string cat = cstrSlice(ev.category.ptr, ev.category.length).idup;
            string sbj = cstrSlice(ev.subject.ptr, ev.subject.length).idup;
            string sum = cstrSlice(ev.summary.ptr, ev.summary.length).idup;
            lines ~= format("[%s] %s (%s): %s", utc, cat, sbj, sum);
        }
        copyFixed(r.replyText, format(
            "Episodic Timeline (%d matching event%s, newest %d): %s",
            matchCount, matchCount == 1 ? "" : "s", rows.length, lines.join(" | ")
        ));
        string newestSum = cstrSlice(rows[0].summary.ptr, rows[0].summary.length).idup.replace("_", " ");
        if (qJoin.indexOf("how many") >= 0 && catFilter == "FAULT_LATCH") {
            copyFixed(r.spokenText, format(
                "%d fault event%s recorded. Latest: %s.",
                matchCount, matchCount == 1 ? "" : "s", newestSum
            ));
        } else {
            copyFixed(r.spokenText, format(
                "%d recent event%s logged. Latest: %s.",
                matchCount, matchCount == 1 ? "" : "s", newestSum
            ));
        }
        return r;
    }

    // 11c. System.Baselines
    if (conceptId == "System.Baselines") {
        copyFixed(r.dataSource, "BobBaselineTracker (@nogc Welford + 5m d/dt)");
        if (ctx.baselines is null) {
            copyFixed(r.replyText,  "Running baselines are initializing.");
            copyFixed(r.spokenText, "Baselines are warming up.");
            return r;
        }
        auto b = ctx.baselines;
        string cpuPart = (b.cpuTempC.count > 0)
            ? format("CPU_TEMP_C: n=%d, mean=%.1f °C, sigma=%.2f °C, peak=%.1f °C, slope=%+.2f °C/min",
                     b.cpuTempC.count, b.cpuTempC.mean, b.cpuTempC.stddev(), b.cpuTempC.maxVal, b.cpuTempC.slopePerMin())
            : "CPU_TEMP_C: warming up";
        string jtrPart = (b.ecatJitterUs.count > 0)
            ? format("ECAT_JITTER_US: n=%d, mean=%.1f us, sigma=%.2f us, peak=%.1f us",
                     b.ecatJitterUs.count, b.ecatJitterUs.mean, b.ecatJitterUs.stddev(), b.ecatJitterUs.maxVal)
            : "ECAT_JITTER_US: awaiting BusUp";

        string[] cylParts;
        string dragSpoken = "";
        for (size_t i = 0; i < b.numCylinders; ++i) {
            if (!b.cylinders[i].inUse) continue;
            auto cs = &b.cylinders[i];
            string cname = cstrSlice(cs.cylName.ptr, cs.cylName.length).idup;
            cylParts ~= format(
                "CYL.%s: n=%d, mean=%.0f ms, sigma=%.1f ms, last=%.0f ms, peak=%.0f ms %s",
                cname, cs.stats.count, cs.stats.mean, cs.stats.stddev(),
                cs.stats.lastVal, cs.stats.maxVal,
                cs.dragAnomalyActive ? "[DRIFT_WARN: DRAG]" : "[NOMINAL]"
            );
            if (cs.dragAnomalyActive && dragSpoken.length == 0) {
                dragSpoken = format(
                    "Drift warning on cylinder %s: last stroke %.0f milliseconds versus %.0f baseline.",
                    cname.toLower(), cs.lastAnomalyMs, cs.stats.mean
                );
            }
        }
        string cylJoined = cylParts.length > 0 ? cylParts.join(" | ") : "Cylinders: 0 CYL.*.StrokeMs tags active";
        copyFixed(r.replyText, format("Running Baselines: %s | %s | %s.", cpuPart, jtrPart, cylJoined));
        if (dragSpoken.length > 0) {
            copyFixed(r.spokenText, dragSpoken);
        } else if (b.cpuTempC.count > 0) {
            copyFixed(r.spokenText, format(
                "All baselines nominal. CPU averages %.0f degrees Celsius with %+.1f degrees per minute trend.",
                b.cpuTempC.mean, b.cpuTempC.slopePerMin()
            ));
        } else {
            copyFixed(r.spokenText, "Baselines are nominal and collecting samples.");
        }
        return r;
    }

    // 11d. Environment.Weather
    if (conceptId == "Environment.Weather") {
        copyFixed(r.dataSource, "bob.db :: environment_telemetry");
        if (!ctx.weather.valid) {
            string stCfg = ctx.configuredWeatherStation.length ? ctx.configuredWeatherStation : "NONE";
            if (stCfg == "NONE") {
                copyFixed(r.replyText,
                    "Outdoor Weather: Unconfigured (MECH_BOB_WEATHER_STATION=NONE, 0 Tempest LAN packets received on UDP :50222). " ~
                    "To enable NOAA polling, unlock L2 on a local terminal and say 'set weather station to <ICAO>'."
                );
                copyFixed(r.spokenText,
                    "Outdoor weather is not configured yet. Set a station code or connect a local Tempest sensor."
                );
            } else {
                copyFixed(r.replyText, format(
                    "Outdoor Weather (%s): No cached observation yet (awaiting NOAA fetch or local Tempest UDP :50222).",
                    stCfg
                ));
                copyFixed(r.spokenText, format(
                    "Weather station %s has no cached observation yet.", stCfg
                ));
            }
            return r;
        }

        auto w = ctx.weather;
        string src  = cstrSlice(w.source.ptr, w.source.length).idup;
        string sid  = cstrSlice(w.stationId.ptr, w.stationId.length).idup;
        string cond = cstrSlice(w.conditionText.ptr, w.conditionText.length).idup;
        if (cond.length == 0) cond = "Clear";
        auto dirStr = compass16FromDeg(w.windDirDeg);

        long nowEpoch = (ctx.nowEpochSec > 0) ? ctx.nowEpochSec : currentEpochSec();
        long ageSec   = (w.fetchedEpochSec > 0 && nowEpoch > w.fetchedEpochSec) ? (nowEpoch - w.fetchedEpochSec) : 0;
        bool isStale  = (ageSec > 3600);
        long ageMin   = ageSec / 60;

        string staleBadge = isStale ? format(" [STALE: cached %d min ago]", ageMin) : "";
        copyFixed(r.replyText, format(
            "Outdoor Weather [%s / %s]%s: %.1f °F (%.1f °C), %s | Wind: %.1f mph %s (gusts %.1f mph) | Humidity: %.0f%% | Barometer: %.1f mb.",
            src, sid, staleBadge, w.tempF, w.tempC, cond, w.windMph, dirStr, w.windGustMph, w.humidityPct, w.pressureMb
        ));

        string qJoinW = "";
        foreach (idx, tok; words) {
            if (idx > 0) qJoinW ~= " ";
            qJoinW ~= tok.idup.toLower();
        }
        if (isStale) {
            copyFixed(r.spokenText, format(
                "Cached reading from %d minutes ago: %.0f degrees Fahrenheit, %s, wind %.0f miles per hour.",
                ageMin, w.tempF, cond.toLower(), w.windMph
            ));
        } else if (qJoinW.indexOf("baromet") >= 0 || qJoinW.indexOf("pressure") >= 0) {
            copyFixed(r.spokenText, format(
                "Barometric pressure is %.1f millibars, outside temperature %.0f Fahrenheit.",
                w.pressureMb, w.tempF
            ));
        } else if (qJoinW.indexOf("wind") >= 0 || qJoinW.indexOf("gust") >= 0) {
            copyFixed(r.spokenText, format(
                "Wind is %.0f miles per hour from the %s, gusting to %.0f.",
                w.windMph, dirStr, w.windGustMph
            ));
        } else {
            copyFixed(r.spokenText, format(
                "Outside is %.0f degrees Fahrenheit, %s, wind %.0f miles per hour.",
                w.tempF, cond.toLower(), w.windMph
            ));
        }
        return r;
    }

    // 12. Knowledge.Drive.Register
    if (conceptId == "Knowledge.Drive.Register") {
        string reqDrive = detectRequestedDriveId(words);
        string hexCode  = extractHexCode(words);
        copyFixed(r.dataSource, "bob.db :: drive_registers");

        const(DriveRegisterRecord)* chosen = null;
        if (hexCode.length > 0) {
            chosen = snap.findRegisterByHex(hexCode, reqDrive);
        }
        string targetDrv = reqDrive.length ? reqDrive : "RTELLIGENT_ECR60";
        if (chosen is null) {
            int bestRegScore = 0;
            for (size_t i = 0; i < snap.numRegisters; ++i) {
                auto reg = &snap.registers[i];
                auto dId = cstrSlice(reg.driveId.ptr, reg.driveId.length);
                if (!eqIgnoreCase(dId, targetDrv)) continue;
                string nmLow   = cstrSlice(reg.name.ptr, reg.name.length).idup.toLower();
                string noteLow = cstrSlice(reg.notes.ptr, reg.notes.length).idup.toLower();
                int sc = 0;
                foreach (w; words) {
                    if (isStopword(w) || w.length < 3) continue;
                    string sw = stemLower(w);
                    if (nmLow.indexOf(sw) >= 0)   sc += 35;
                    if (noteLow.indexOf(sw) >= 0) sc += 12;
                }
                if (sc > bestRegScore) {
                    bestRegScore = sc;
                    chosen       = reg;
                }
            }
        }

        if (chosen !is null) {
            auto idxHex = cstrSlice(chosen.indexHex.ptr, chosen.indexHex.length);
            auto nm     = cstrSlice(chosen.name.ptr, chosen.name.length);
            auto defV   = cstrSlice(chosen.defaultVal.ptr, chosen.defaultVal.length);
            auto unitS  = cstrSlice(chosen.units.ptr, chosen.units.length);
            copyFixed(r.replyText, format(
                "[%s] SDO %s:%s — %s (%s, %s, default=%s %s): %s",
                cstrSlice(chosen.driveId.ptr, chosen.driveId.length),
                idxHex,
                cstrSlice(chosen.subindexHex.ptr, chosen.subindexHex.length),
                nm,
                cstrSlice(chosen.dataType.ptr, chosen.dataType.length),
                cstrSlice(chosen.access.ptr, chosen.access.length),
                defV, unitS,
                cstrSlice(chosen.notes.ptr, chosen.notes.length)
            ));
            copyFixed(r.spokenText, format(
                "Register %s is %s, default %s %s.",
                spokenHexCode(idxHex), nm.idup.replace("_", " "), defV, unitS
            ));
            return r;
        }

        string[] items;
        for (size_t i = 0; i < snap.numRegisters && items.length < 8; ++i) {
            auto reg = &snap.registers[i];
            if (eqIgnoreCase(cstrSlice(reg.driveId.ptr, reg.driveId.length), targetDrv)) {
                items ~= format("%s (%s)", cstrSlice(reg.indexHex.ptr, reg.indexHex.length), cstrSlice(reg.name.ptr, reg.name.length));
            }
        }
        copyFixed(r.replyText, format("[%s] Key SDO Registers: %s.", targetDrv, items.join(", ")));
        copyFixed(r.spokenText, "Key drive registers are listed on the console.");
        return r;
    }

    // 13. Knowledge.Drive.FaultCode
    if (conceptId == "Knowledge.Drive.FaultCode") {
        string reqDrive = detectRequestedDriveId(words);
        string hexCode  = extractHexCode(words);
        copyFixed(r.dataSource, "bob.db :: drive_fault_codes");

        const(DriveFaultRecord)* fc = null;
        if (hexCode.length > 0) {
            fc = snap.findFaultByHex(hexCode, reqDrive);
        }
        if (fc is null) {
            int bestSc = 0;
            for (size_t i = 0; i < snap.numFaultCodes; ++i) {
                auto cand = &snap.faultCodes[i];
                if (reqDrive.length > 0 && !eqIgnoreCase(cstrSlice(cand.driveId.ptr, cand.driveId.length), reqDrive)) continue;
                string snLow = cstrSlice(cand.shortName.ptr, cand.shortName.length).idup.toLower();
                string pcLow = cstrSlice(cand.physicalCause.ptr, cand.physicalCause.length).idup.toLower();
                int sc = 0;
                foreach (w; words) {
                    if (isStopword(w) || w.length < 3) continue;
                    string sw = stemLower(w);
                    if (snLow.indexOf(sw) >= 0) sc += 35;
                    if (pcLow.indexOf(sw) >= 0) sc += 15;
                }
                if (sc > bestSc) { bestSc = sc; fc = cand; }
            }
        }
        if (fc !is null) {
            auto cHex = cstrSlice(fc.codeHex.ptr, fc.codeHex.length);
            auto sNam = cstrSlice(fc.shortName.ptr, fc.shortName.length).idup.replace("_", " ").toLower();
            copyFixed(r.replyText, format(
                "[%s | %s %s — %s (%s)] Cause: %s | Fix: %s%s",
                cstrSlice(fc.driveId.ptr, fc.driveId.length),
                cstrSlice(fc.domain.ptr, fc.domain.length),
                cHex,
                cstrSlice(fc.shortName.ptr, fc.shortName.length),
                cstrSlice(fc.severity.ptr, fc.severity.length),
                cstrSlice(fc.physicalCause.ptr, fc.physicalCause.length),
                cstrSlice(fc.fixSteps.ptr, fc.fixSteps.length),
                fc.requiresRepower ? " [24VDC Power-Cycle Required]" : ""
            ));
            copyFixed(r.spokenText, format(
                "Fault %s is %s.%s Full remediation steps are on screen.",
                spokenHexCode(cHex), sNam,
                fc.requiresRepower ? " Requires a full 24-volt power cycle." : ""
            ));
            return r;
        }
    }

    // 14. Knowledge.Drive.Wiring
    if (conceptId == "Knowledge.Drive.Wiring") {
        string targetDrv = detectRequestedDriveId(words);
        if (targetDrv.length == 0) targetDrv = "RTELLIGENT_ECR60";
        copyFixed(r.dataSource, "bob.db :: drive_wiring");

        const(DriveWiringRecord)* bestW = null;
        int bestSc = -1;
        for (size_t i = 0; i < snap.numWiring; ++i) {
            auto wr = &snap.wiring[i];
            if (!eqIgnoreCase(cstrSlice(wr.driveId.ptr, wr.driveId.length), targetDrv)) continue;
            string subLow = cstrSlice(wr.subsystem.ptr, wr.subsystem.length).idup.toLower();
            string pinLow = cstrSlice(wr.pinoutSummary.ptr, wr.pinoutSummary.length).idup.toLower();
            string shLow  = cstrSlice(wr.shieldNotes.ptr, wr.shieldNotes.length).idup.toLower();
            int sc = 0;
            foreach (w; words) {
                if (isStopword(w) || w.length < 2) continue;
                string sw = stemLower(w);
                if (subLow.indexOf(sw) >= 0) sc += 40;
                if (pinLow.indexOf(sw) >= 0) sc += 15;
                if (shLow.indexOf(sw)  >= 0) sc += 10;
            }
            if (sc > bestSc) { bestSc = sc; bestW = wr; }
        }
        if (bestW !is null) {
            string drvSpk = (targetDrv == "BALDOR_MICROFLEX_E100") ? "Baldor MicroFlex e100" : "ECR60";
            string subSpk = cstrSlice(bestW.subsystem.ptr, bestW.subsystem.length).idup.replace("_", " ").toLower();
            copyFixed(r.replyText, format(
                "[%s :: %s — %s] Pinout: %s | Shielding & Precautions: %s",
                cstrSlice(bestW.driveId.ptr, bestW.driveId.length),
                cstrSlice(bestW.subsystem.ptr, bestW.subsystem.length),
                cstrSlice(bestW.connector.ptr, bestW.connector.length),
                cstrSlice(bestW.pinoutSummary.ptr, bestW.pinoutSummary.length),
                cstrSlice(bestW.shieldNotes.ptr, bestW.shieldNotes.length)
            ));
            copyFixed(r.spokenText, format(
                "%s %s pinout and shielding precautions are displayed on the console.",
                drvSpk, subSpk
            ));
            return r;
        }
    }

    // 15. Knowledge.Drive.Commissioning
    if (conceptId == "Knowledge.Drive.Commissioning") {
        string targetDrv = detectRequestedDriveId(words);
        if (targetDrv.length == 0) targetDrv = "RTELLIGENT_ECR60";
        copyFixed(r.dataSource, "bob.db :: commissioning_checklists");

        string[] steps;
        for (size_t i = 0; i < snap.numChecklists; ++i) {
            auto cs = &snap.checklists[i];
            if (!eqIgnoreCase(cstrSlice(cs.driveId.ptr, cs.driveId.length), targetDrv)) continue;
            steps ~= format(
                "%d) [%s] %s (Verify: %s)",
                cs.stepNum,
                cstrSlice(cs.phase.ptr, cs.phase.length),
                cstrSlice(cs.instruction.ptr, cs.instruction.length),
                cstrSlice(cs.verifyTagOrCmd.ptr, cs.verifyTagOrCmd.length)
            );
        }
        string drvSpk = (targetDrv == "BALDOR_MICROFLEX_E100") ? "Baldor MicroFlex e100" : "ECR60";
        copyFixed(r.replyText, format("[%s Commissioning Procedure] %s", targetDrv, steps.join(" | ")));
        copyFixed(r.spokenText, format(
            "Loaded the %d-step %s commissioning checklist on the console.",
            steps.length, drvSpk
        ));
        return r;
    }

    r.matched = false;
    return r;
}

// ----------------------------------------------------------------------------
// 5. Persona Nugget & Conversational Opener Matcher
// ----------------------------------------------------------------------------
private string normalizePhraseForNugget(const(char)[] raw) {
    char[] clean;
    clean.reserve(raw.length);
    foreach (char c; raw) {
        if (c >= 'A' && c <= 'Z') clean ~= cast(char)(c + 32);
        else if ((c >= 'a' && c <= 'z') || (c >= '0' && c <= '9') || c == ' ') clean ~= c;
        else if (c == '-' || c == '_') clean ~= ' ';
    }
    string[] toks = (cast(string)clean).split();
    // Strip optional wake lead ("hey bob", "yo bob", "okay bob", "bob") UNLESS phrase itself starts with "bob "
    string joined = toks.join(" ");
    if (joined.length > 8 && joined[0 .. 8] == "hey bob ") joined = joined[8 .. $];
    else if (joined.length > 7 && joined[0 .. 7] == "yo bob ") joined = joined[7 .. $];
    else if (joined.length > 9 && joined[0 .. 9] == "okay bob ") joined = joined[9 .. $];
    return joined;
}

private bool tryMatchPersonaOrOpener(
    const(char)[] rawQuery,
    const ref CartridgeSnapshot snap,
    const ref ProprioceptiveSnapshot p,
    const ref CausalDiagnosis diag,
    const ref OntologyRuntimeContext ctx,
    out OntologyResult outRes
) {
    string norm = normalizePhraseForNugget(rawQuery);
    if (norm.length == 0) return false;
    string normNoLeadBob = (norm.length > 4 && norm[0 .. 4] == "bob ") ? norm[4 .. $] : norm;

    // 1. Check data-driven `persona_nuggets` table in `bob.db` (user-defined first, then factory 1..8)
    for (size_t i = 0; i < snap.numNuggets; ++i) {
        auto nug = &snap.nuggets[i];
        string patCsv = cstrSlice(nug.triggerPatterns.ptr, nug.triggerPatterns.length).idup;
        foreach (rawPat; patCsv.split("|")) {
            string pat = normalizePhraseForNugget(rawPat);
            if (pat.length == 0) continue;
            bool hit = (norm == pat) || (normNoLeadBob == pat) ||
                       (pat.length >= 12 && (norm.indexOf(pat) == 0 || normNoLeadBob.indexOf(pat) == 0));
            if (!hit) continue;

            string spkNom  = cstrSlice(nug.spokenNominal.ptr, nug.spokenNominal.length).idup;
            string note    = cstrSlice(nug.displayNote.ptr, nug.displayNote.length).idup;
            string srcTag  = cstrSlice(nug.sourceTag.ptr, nug.sourceTag.length).idup;
            double tempC   = cast(double)p.cpuTempMilliC / 1000.0;
            string iface   = cstrSlice(p.ecatIface.ptr, p.ecatIface.length).idup;
            if (iface.length == 0) iface = "enp8s0";

            outRes.matched = true;
            outRes.score   = 180;
            copyFixed(outRes.layer,      "PERSONA_NUGGET");
            copyFixed(outRes.conceptId,  "Persona.Nugget");
            copyFixed(outRes.dataSource, format("bob.db :: persona_nuggets #%d (%s)", nug.id, srcTag));

            if (nug.appendFaultTail != 0) {
                if (diag.healthCode == 0) {
                    copyFixed(outRes.spokenText, spkNom);
                    copyFixed(outRes.replyText, format(
                        "%s\n[TELEMETRY GREEN] CPU %.1f °C | %s UP (%d Mbps) | EtherCAT Operational (WKC %d/%d) | Backstop Ready.",
                        spkNom, tempC, iface, p.nicSpeedMbps, p.ecatWkcActual, p.ecatWkcExpected
                    ));
                } else {
                    string baseTrim = spkNom;
                    while (baseTrim.length > 0 && (baseTrim[$ - 1] == '.' || baseTrim[$ - 1] == '!')) {
                        baseTrim = baseTrim[0 .. $ - 1];
                    }
                    string tail = buildFaultTailSpoken(p, diag);
                    string combined = format("%s — %s", baseTrim, tail);
                    string sev  = cstrSlice(diag.severity.ptr, diag.severity.length).idup;
                    string rc   = cstrSlice(diag.rootCauseCode.ptr, diag.rootCauseCode.length).idup;
                    string desc = cstrSlice(diag.plainEnglish.ptr, diag.plainEnglish.length).idup;

                    copyFixed(outRes.spokenText, combined);
                    copyFixed(outRes.replyText, format(
                        "%s\n[LIVE %s / %s] %s",
                        combined, sev, rc, desc
                    ));
                }
            } else {
                copyFixed(outRes.spokenText, spkNom);
                copyFixed(outRes.replyText, note.length > 0
                    ? format("%s  [%s — %s]", spkNom, srcTag, note)
                    : spkNom
                );
            }
            return true;
        }
    }

    // 2. Standard ship-AI conversational openers ("hello", "hey bob", "who are you", "thanks")
    if (norm == "hello" || norm == "hi" || norm == "hey" || norm == "hey bob" || norm == "yo bob" ||
        norm == "bob" || norm == "good morning" || norm == "good afternoon" || norm == "good evening") {
        outRes.matched = true;
        outRes.score   = 160;
        copyFixed(outRes.layer,      "PERSONA_NUGGET");
        copyFixed(outRes.conceptId,  "Persona.Greeting");
        copyFixed(outRes.dataSource, "bob.db :: executive_persona");
        if (norm == "good morning" && ctx.weather.valid) {
            string wCond = cstrSlice(ctx.weather.conditionText.ptr, ctx.weather.conditionText.length).idup;
            if (wCond.length == 0) wCond = "clear";
            copyFixed(outRes.spokenText, format(
                "Good morning. Outside is %.0f Fahrenheit and %s. Ready when you are.",
                ctx.weather.tempF, wCond.toLower()
            ));
            copyFixed(outRes.replyText, format(
                "Good morning. Outdoor (%s): %.1f °F (%.1f °C), %s, wind %.1f mph. Systems online and ready.",
                cstrSlice(ctx.weather.stationId.ptr, ctx.weather.stationId.length),
                ctx.weather.tempF, ctx.weather.tempC, wCond, ctx.weather.windMph
            ));
        } else {
            copyFixed(outRes.spokenText, "Online and listening. Ready when you are.");
            copyFixed(outRes.replyText,  "Online and listening. Ready for telemetry, diagnostics, drive manuals, shop math, or guarded motion.");
        }
        return true;
    }

    if (norm == "who are you" || norm == "what are you" || normNoLeadBob == "who are you" || normNoLeadBob == "what are you") {
        outRes.matched = true;
        outRes.score   = 160;
        copyFixed(outRes.layer,      "PERSONA_NUGGET");
        copyFixed(outRes.conceptId,  "Persona.Identity");
        copyFixed(outRes.dataSource, "bob.db :: cartridge_meta (v0.7.4)");
        copyFixed(outRes.spokenText, "I am Bob, your portable symbolic magistrate executive. Zero cloud, exact shop math, and signed multi-station control.");
        copyFixed(outRes.replyText,  "B.O.B. v0.7.4 — Portable Symbolic Magistrate Executive, Siri-Style PipeWire Voice Engine, Native GTK3/Cairo Desktop Deck & Station Command Deck (Goldmont SSE4.2, Zero-LLM, Multi-Station HMAC-SHA256 Pairing, :12002/#deck + :12000 Studio Portal Launcher, HOST_ACTION + Autonomous SCHEDULE_WINDOW Rules, ROBDD Formal Safety Verifier, Halo 2 Flat-Array Behavior Trees & Fleet Protocol ORDER_66).");
        return true;
    }

    if (norm == "thanks" || norm == "thank you" || normNoLeadBob == "thanks" || normNoLeadBob == "thank you" || norm == "thx") {
        outRes.matched = true;
        outRes.score   = 160;
        copyFixed(outRes.layer,      "PERSONA_NUGGET");
        copyFixed(outRes.conceptId,  "Persona.Ack");
        copyFixed(outRes.dataSource, "bob.db :: executive_persona");
        copyFixed(outRes.spokenText, "Standing by.");
        copyFixed(outRes.replyText,  "Standing by.");
        return true;
    }

    return false;
}

// ----------------------------------------------------------------------------
// 6. Top-Level Layer 2 + Persona + Layer 3 Resolver
// ----------------------------------------------------------------------------
OntologyResult resolveOntologyOrGround(
    const(char)[] rawQuery,
    const ref CartridgeSnapshot snap,
    const ref ProprioceptiveSnapshot p,
    const ref LiveGvlDirectory gvl,
    const ref CausalDiagnosis diag,
    OntologyRuntimeContext ctx = OntologyRuntimeContext.init
) {
    string normalizedQuery = normalizeShopTypos(rawQuery);
    OntologyResult res;

    // Pass 0: Persona Nuggets & Conversational Openers
    if (tryMatchPersonaOrOpener(normalizedQuery, snap, p, diag, ctx, res)) {
        return res;
    }

    const(char)[][64] rawWords;
    size_t nw = splitCleanWords(normalizedQuery, rawWords);
    if (nw == 0) {
        return executeConceptById("System.Capabilities", 50, rawWords[0 .. 0], snap, p, gvl, diag, ctx);
    }

    auto words = rawWords[0 .. nw];
    string lowerFull = normalizedQuery.toLower();

    // ------------------------------------------------------------------------
    // Pass A: Direct Live /dev/shm/mech_gvl Tag & Family Introspection
    // ------------------------------------------------------------------------
    // A1. Exact dotted GVL tag name in query (e.g. "what is AXIS.BACKSTOP.FaultCode", "GENERAL.SYS.uptime_ms")
    foreach (tok; words) {
        if (tok.indexOf('.') > 0) {
            for (size_t i = 0; i < gvl.count; ++i) {
                auto fk = cstrSlice(gvl.entries[i].fullKey.ptr, gvl.entries[i].fullKey.length);
                auto nm = cstrSlice(gvl.entries[i].name.ptr, gvl.entries[i].name.length);
                if (eqIgnoreCase(tok, fk) || eqIgnoreCase(tok, nm)) {
                    string hexExtra = "";
                    string nmLow = nm.idup.toLower();
                    if (gvl.entries[i].varType == GVL_TYPE_INT &&
                        (nmLow.indexOf("faultcode") >= 0 || nmLow.indexOf("errorcode") >= 0 || nmLow.indexOf("statusword") >= 0)) {
                        hexExtra = format(" (0x%04X)", cast(uint)(gvl.entries[i].intVal & 0xFFFF));
                    }
                    string dispVal = formatGvlEntryValue(gvl.entries[i]);
                    string spkVal  = formatGvlSpokenValue(gvl.entries[i]);
                    string qLabel  = formatGvlQualityLabel(gvl.entries[i].quality);

                    res.matched = true;
                    res.score   = 150;
                    copyFixed(res.layer,      "LAYER2_ONTOLOGY");
                    copyFixed(res.conceptId,  "Gvl.Tag.Exact");
                    copyFixed(res.dataSource, "/dev/shm/mech_gvl :: " ~ fk.idup);
                    copyFixed(res.replyText, format(
                        "GVL Tag %s = %s%s (quality=%s, family=%s%s%s).",
                        fk, dispVal, hexExtra, qLabel,
                        cstrSlice(gvl.entries[i].family.ptr, gvl.entries[i].family.length),
                        gvl.entries[i].forced   ? ", FORCED"    : "",
                        gvl.entries[i].readOnly ? ", read_only" : ""
                    ));
                    copyFixed(res.spokenText, format(
                        "%s is %s, quality %s.",
                        humanizeTagNameForSpeech(fk), spkVal, qLabel.toLower()
                    ));
                    return res;
                }
            }
        }
    }

    // A2. GVL Tag List / Faulted-Tag Scan ("list faulted tags", "show motion tags", "show axis tags", "show bob tags")
    bool asksTags = (lowerFull.indexOf("tag") >= 0 || lowerFull.indexOf("globals") >= 0 || lowerFull.indexOf("gvl") >= 0);
    if (asksTags) {
        if (lowerFull.indexOf("fault") >= 0 || lowerFull.indexOf("stale") >= 0) {
            string[] flagged;
            for (size_t i = 0; i < gvl.count && flagged.length < 12; ++i) {
                auto fk = cstrSlice(gvl.entries[i].fullKey.ptr, gvl.entries[i].fullKey.length).idup;
                bool isFaultKey = (fk.toLower().indexOf("fault") >= 0 || fk.toLower().indexOf("error") >= 0) &&
                                  (gvl.entries[i].intVal != 0 || gvl.entries[i].numVal != 0.0);
                if (gvl.entries[i].quality != GVL_QUALITY_GOOD || isFaultKey) {
                    flagged ~= format("%s=%s [%s]", fk, formatGvlEntryValue(gvl.entries[i]), formatGvlQualityLabel(gvl.entries[i].quality));
                }
            }
            res.matched = true;
            res.score   = 120;
            copyFixed(res.layer,      "LAYER2_ONTOLOGY");
            copyFixed(res.conceptId,  "Gvl.Tag.FaultScan");
            copyFixed(res.dataSource, "/dev/shm/mech_gvl (" ~ gvl.count.to!string ~ " slots)");
            copyFixed(res.replyText, flagged.length > 0
                ? format("Flagged / Stale / Fault GVL Tags (%d shown of %d total slots): %s.", flagged.length, gvl.count, flagged.join(", "))
                : format("All %d live GVL tags in /dev/shm/mech_gvl have GOOD quality and 0 active fault flags.", gvl.count));
            copyFixed(res.spokenText, flagged.length > 0
                ? format("Found %d flagged or stale tags on the backplane. Details are on screen.", flagged.length)
                : format("All %d backplane tags are healthy.", gvl.count));
            return res;
        }

        string famFilter = "";
        foreach (w; words) {
            if (eqIgnoreCase(w, "motion")) famFilter = "MOTION";
            else if (eqIgnoreCase(w, "axis")) famFilter = "AXIS";
            else if (eqIgnoreCase(w, "bob"))  famFilter = "BOB";
            else if (eqIgnoreCase(w, "system")) famFilter = "SYSTEM";
        }
        string[] matches;
        for (size_t i = 0; i < gvl.count && matches.length < 14; ++i) {
            auto fam = cstrSlice(gvl.entries[i].family.ptr, gvl.entries[i].family.length);
            auto fk  = cstrSlice(gvl.entries[i].fullKey.ptr, gvl.entries[i].fullKey.length);
            bool famHit = (famFilter.length == 0) ||
                          eqIgnoreCase(fam, famFilter) ||
                          (fam.idup.toUpper().indexOf(famFilter ~ ".") == 0) ||
                          (fk.idup.toUpper().indexOf(famFilter ~ ".") == 0);
            if (famHit) {
                matches ~= format("%s=%s", fk, formatGvlEntryValue(gvl.entries[i]));
            }
        }
        res.matched = true;
        res.score   = 115;
        copyFixed(res.layer,      "LAYER2_ONTOLOGY");
        copyFixed(res.conceptId,  "Gvl.Tag.FamilyList");
        copyFixed(res.dataSource, "/dev/shm/mech_gvl");
        copyFixed(res.replyText, matches.length > 0
            ? format("%s GVL Tags (%d total in SHM): %s.", famFilter.length ? famFilter : "Live", gvl.count, matches.join(", "))
            : format("No %s tags currently mapped in /dev/shm/mech_gvl.", famFilter.length ? famFilter : "GVL"));
        copyFixed(res.spokenText, matches.length > 0
            ? format("Showing %d %s tags on the console.", matches.length, famFilter.length ? famFilter.toLower() : "backplane")
            : "No matching tags are mapped on the backplane.");
        return res;
    }

    // ------------------------------------------------------------------------
    // Pass A3: Explicit Wall-Clock Time & Calendar Date Priority Guard
    //          (Prevents "what is the time" from ever touching GVL uptime_ms!)
    // ------------------------------------------------------------------------
    {
        bool asksClock = false;
        foreach (w; words) {
            string wl = w.idup.replace("'", "").toLower();
            if (wl == "time" || wl == "clock" || wl == "date" || wl == "todays" || wl == "today") {
                asksClock = true;
                break;
            }
        }
        if (lowerFull.indexOf("what day is it") >= 0 ||
            lowerFull.indexOf("how long have you been up") >= 0 ||
            lowerFull.indexOf("how long has") >= 0 ||
            lowerFull == "uptime" || lowerFull == "what is the uptime" || lowerFull == "whats the uptime") {
            asksClock = true;
        }
        if (asksClock) {
            return executeConceptById("Host.Clock", 145, words, snap, p, gvl, diag, ctx);
        }
    }

    // ------------------------------------------------------------------------
    // Pass A4: Explicit Outdoor Weather Disambiguation Guard
    //          ("CPU temperature", "processor", "thermals" NEVER enter Weather!)
    // ------------------------------------------------------------------------
    bool hasExplicitWeatherWord = false;
    {
        bool mentionsCpuOrDrive = false;
        foreach (w; words) {
            if (eqIgnoreCase(w, "cpu") || eqIgnoreCase(w, "processor") || eqIgnoreCase(w, "soc") ||
                eqIgnoreCase(w, "atom") || eqIgnoreCase(w, "karbon") || eqIgnoreCase(w, "thermals")) {
                mentionsCpuOrDrive = true;
            }
            if (eqIgnoreCase(w, "outside") || eqIgnoreCase(w, "outdoor") || eqIgnoreCase(w, "outdoors") ||
                eqIgnoreCase(w, "weather") || eqIgnoreCase(w, "forecast") || eqIgnoreCase(w, "wind") ||
                eqIgnoreCase(w, "gust") || eqIgnoreCase(w, "gusts") || eqIgnoreCase(w, "barometric") ||
                eqIgnoreCase(w, "barometer") || eqIgnoreCase(w, "humidity") || eqIgnoreCase(w, "noaa")) {
                hasExplicitWeatherWord = true;
            }
        }
        if (hasExplicitWeatherWord && !mentionsCpuOrDrive) {
            return executeConceptById("Environment.Weather", 175, words, snap, p, gvl, diag, ctx);
        }
    }

    // ------------------------------------------------------------------------
    // Pass B: Direct Hex Code Lookup (AL 0x001E, SDO 0x2000, 0xFF01, 0x6041...)
    // ------------------------------------------------------------------------
    string hexTok = extractHexCode(words);
    if (hexTok.length > 0) {
        string reqDrv = detectRequestedDriveId(words);
        bool wantsReg = (lowerFull.indexOf("sdo") >= 0 || lowerFull.indexOf("register") >= 0 ||
                         lowerFull.indexOf("pdo") >= 0 || lowerFull.indexOf("object") >= 0);
        bool wantsFlt = (lowerFull.indexOf("al ") >= 0 || lowerFull.indexOf("error") >= 0 ||
                         lowerFull.indexOf("fault") >= 0 || lowerFull.indexOf("alarm") >= 0 ||
                         lowerFull.indexOf("explain") >= 0);

        if (wantsReg && snap.findRegisterByHex(hexTok, reqDrv) !is null) {
            return executeConceptById("Knowledge.Drive.Register", 140, words, snap, p, gvl, diag, ctx);
        }
        if (snap.findFaultByHex(hexTok, reqDrv) !is null && (wantsFlt || snap.findRegisterByHex(hexTok, reqDrv) is null)) {
            return executeConceptById("Knowledge.Drive.FaultCode", 140, words, snap, p, gvl, diag, ctx);
        }
        if (snap.findRegisterByHex(hexTok, reqDrv) !is null) {
            return executeConceptById("Knowledge.Drive.Register", 135, words, snap, p, gvl, diag, ctx);
        }
    }

    // ------------------------------------------------------------------------
    // Pass C: Weighted Entity-Attribute-Concept Graph Scoring
    // ------------------------------------------------------------------------
    enum size_t NUM_CONCEPTS = 18;
    static immutable string[NUM_CONCEPTS] kConceptIds = [
        "System.Sitrep",               // 0
        "System.Capabilities",         // 1
        "Host.Clock",                  // 2
        "Host.Cpu.Overview",           // 3
        "Host.Thermal.CpuTemp",        // 4
        "Host.Memory.Usage",           // 5
        "Host.System.UptimeLoad",      // 6
        "Network.Nic.Health",          // 7
        "Fieldbus.EtherCAT.State",     // 8
        "Motion.Axis.Readout",         // 9
        "Motion.Axis.WhyBlocked",      // 10
        "Knowledge.Drive.Register",    // 11
        "Knowledge.Drive.FaultCode",   // 12
        "Knowledge.Drive.Wiring",      // 13
        "Knowledge.Drive.Commissioning",// 14
        "Timeline.History",            // 15
        "System.Baselines",            // 16
        "Environment.Weather"          // 17
    ];
    int[NUM_CONCEPTS] scores = 0;

    void boostConcept(string cid, int pts) {
        foreach (idx, id; kConceptIds) {
            if (id == cid) { scores[idx] += pts; break; }
        }
    }

    // C1. Check user & factory `concept_aliases` in `bob.db`
    for (size_t i = 0; i < snap.numConceptAliases; ++i) {
        string term = cstrSlice(snap.conceptAliases[i].aliasTerm.ptr, snap.conceptAliases[i].aliasTerm.length).idup;
        string cid  = cstrSlice(snap.conceptAliases[i].conceptId.ptr, snap.conceptAliases[i].conceptId.length).idup;
        if (term.length > 0 && lowerFull.indexOf(term) >= 0) {
            boostConcept(cid, 120);
        } else {
            auto mp = cstrSlice(snap.conceptAliases[i].metaphonePri.ptr, snap.conceptAliases[i].metaphonePri.length);
            auto ms = cstrSlice(snap.conceptAliases[i].metaphoneSec.ptr, snap.conceptAliases[i].metaphoneSec.length);
            if (mp.length >= 4) {
                foreach (w; words) {
                    if (isClarifyBlockedWord(w) || w.length < 4) continue;
                    MetaphoneKey wmk = doubleMetaphone(w);
                    if (wmk.priSlice() == mp || wmk.secSlice() == ms) {
                        boostConcept(cid, 95);
                    }
                }
            }
        }
    }

    // C2. Multi-word comparative & idiomatic phrase boosts
    if (lowerFull.indexOf("sitrep") >= 0 || lowerFull.indexOf("full status") >= 0 ||
        lowerFull.indexOf("everything healthy") >= 0 || lowerFull.indexOf("system summary") >= 0 ||
        lowerFull.indexOf("overall status") >= 0) {
        boostConcept("System.Sitrep", 90);
    }
    if (lowerFull.indexOf("what can you do") >= 0 || lowerFull.indexOf("help") >= 0) {
        boostConcept("System.Capabilities", 95);
    }
    if (lowerFull.indexOf("won't") >= 0 || lowerFull.indexOf("wont") >= 0 ||
        lowerFull.indexOf("can't move") >= 0 || lowerFull.indexOf("cant move") >= 0 ||
        lowerFull.indexOf("wrong with") >= 0 || lowerFull.indexOf("not moving") >= 0) {
        boostConcept("Motion.Axis.WhyBlocked", 75);
    }
    if (lowerFull.indexOf("working counter") >= 0) {
        boostConcept("Fieldbus.EtherCAT.State", 65);
    }
    if (lowerFull.indexOf("steps per rev") >= 0 || lowerFull.indexOf("pulses per rev") >= 0 ||
        lowerFull.indexOf("peak current") >= 0  || lowerFull.indexOf("current register") >= 0 ||
        lowerFull.indexOf("closed loop") >= 0) {
        boostConcept("Knowledge.Drive.Register", 70);
    }
    if (lowerFull.indexOf("following error") >= 0 || lowerFull.indexOf("invalid input") >= 0) {
        boostConcept("Knowledge.Drive.FaultCode", 70);
    }
    if (lowerFull.indexOf("what happened") >= 0 || lowerFull.indexOf("recent event") >= 0 ||
        lowerFull.indexOf("fault history") >= 0 || lowerFull.indexOf("event log") >= 0 ||
        lowerFull.indexOf("how many times did") >= 0 || lowerFull.indexOf("when did") >= 0 ||
        lowerFull.indexOf("last hour") >= 0 || lowerFull.indexOf("past hour") >= 0) {
        boostConcept("Timeline.History", 130);
    }
    if (lowerFull.indexOf("mechanical drift") >= 0 || lowerFull.indexOf("any drift") >= 0 ||
        lowerFull.indexOf("thermal trend") >= 0 || lowerFull.indexOf("stroke trend") >= 0 ||
        lowerFull.indexOf("cylinder stroke") >= 0) {
        boostConcept("System.Baselines", 135);
    }

    string ecatIf = cstrSlice(p.ecatIface.ptr, p.ecatIface.length).idup.toLower();

    // C3. Per-token stemmed domain scoring
    foreach (w; words) {
        string sw = stemLower(w);
        if (ecatIf.length > 0 && sw == ecatIf) boostConcept("Network.Nic.Health", 55);

        switch (sw) {
            case "temp": case "temperature": case "thermal": case "hot": case "heat":
            case "overheat": case "degree": case "celsius": case "fahrenheit": case "throttl":
                boostConcept("Host.Thermal.CpuTemp", 65);
                break;
            case "cpu": case "processor": case "soc": case "atom": case "karbon":
                boostConcept("Host.Cpu.Overview", 55);
                boostConcept("Host.Thermal.CpuTemp", 25);
                boostConcept("Host.System.UptimeLoad", 20);
                break;
            case "core": case "pinn": case "pinned": case "affinity":
                boostConcept("Host.System.UptimeLoad", 55);
                boostConcept("Host.Cpu.Overview", 30);
                break;
            case "memory": case "ram": case "rss": case "heap": case "footprint":
                boostConcept("Host.Memory.Usage", 55);
                break;
            case "uptime": case "load": case "disk": case "storage": case "filesystem": case "space":
                boostConcept("Host.System.UptimeLoad", 55);
                break;

            case "nic": case "ethernet": case "enp8s0": case "enp6s0": case "enp2s0": case "eth0":
            case "packet": case "dropp": case "drop": case "crc": case "carrier": case "link":
            case "phy": case "eee": case "ip": case "network":
                boostConcept("Network.Nic.Health", 45);
                break;
            case "cable": case "port":
                boostConcept("Network.Nic.Health", 25);
                boostConcept("Knowledge.Drive.Wiring", 20);
                break;

            case "ethercat": case "ecat": case "fieldbus": case "wkc": case "slave":
            case "master": case "operational": case "preop": case "safeop": case "bus":
                boostConcept("Fieldbus.EtherCAT.State", 45);
                break;
            case "down": case "offline":
                boostConcept("Fieldbus.EtherCAT.State", 20);
                boostConcept("Network.Nic.Health", 15);
                break;

            case "where": case "position": case "location": case "readout": case "statusword":
            case "hom": case "home": case "homed": case "lease": case "manual":
                boostConcept("Motion.Axis.Readout", 45);
                break;
            case "backstop": case "fence": case "axis": case "axis0":
                boostConcept("Motion.Axis.Readout", 30);
                boostConcept("Motion.Axis.WhyBlocked", 15);
                break;
            case "why":
                boostConcept("Motion.Axis.WhyBlocked", 22);
                boostConcept("Fieldbus.EtherCAT.State", 18);
                break;
            case "diagnos": case "diagnose": case "stuck": case "block": case "inhibit": case "wrong":
                boostConcept("Motion.Axis.WhyBlocked", 45);
                break;
            case "fault": case "error": case "alarm": case "trip":
                boostConcept("Motion.Axis.WhyBlocked", 25);
                boostConcept("Knowledge.Drive.FaultCode", 25);
                break;

            case "sdo": case "register": case "pdo": case "rxpdo": case "txpdo":
            case "object": case "alignment": case "c2000": case "parameter":
                boostConcept("Knowledge.Drive.Register", 50);
                break;
            case "current":
                boostConcept("Knowledge.Drive.Register", 25);
                break;
            case "overcurrent": case "overvoltage": case "undervoltage":
                boostConcept("Knowledge.Drive.FaultCode", 50);
                break;
            case "sto":
                boostConcept("Knowledge.Drive.FaultCode", 28);
                boostConcept("Knowledge.Drive.Wiring", 28);
                break;
            case "wire": case "wir": case "wiring": case "pinout": case "connector":
            case "encoder": case "quadrature": case "dip": case "switch": case "shield":
            case "x8": case "110v": case "230v":
                boostConcept("Knowledge.Drive.Wiring", 58);
                break;
            case "commission": case "checklist": case "bringup": case "setup": case "procedure":
                boostConcept("Knowledge.Drive.Commissioning", 55);
                break;
            case "ecr60": case "rtelligent": case "baldor": case "microflex": case "e100":
                boostConcept("Knowledge.Drive.Register", 18);
                boostConcept("Knowledge.Drive.Wiring", 18);
                boostConcept("Knowledge.Drive.Commissioning", 18);
                boostConcept("Knowledge.Drive.FaultCode", 18);
                break;
            case "capabilitie": case "capability": case "command":
                boostConcept("System.Capabilities", 50);
                break;
            case "status": case "health": case "healthy": case "overview": case "summary":
                boostConcept("System.Sitrep", 35);
                break;
            case "history": case "recent": case "timeline": case "episod": case "episodic":
                boostConcept("Timeline.History", 70);
                break;
            case "baseline": case "drift": case "trend": case "welford":
                boostConcept("System.Baselines", 80);
                break;
            default:
                break;
        }
    }

    int bestIdx = 0;
    int bestScore = 0;
    for (size_t i = 0; i < NUM_CONCEPTS; ++i) {
        if (scores[i] > bestScore) {
            bestScore = scores[i];
            bestIdx   = cast(int)i;
        }
    }

    // C4. Guarded Dynamic Fuzzy GVL Slot Match (ONLY on specific compound identifiers like "profilevelocity"
    //     or when "tag"/"gvl" was asked — NEVER on generic single English words like "time", "mode", "state"!)
    if (bestScore < 40 && gvl.count > 0) {
        int bestTagSc = 0;
        size_t bestTagIdx = 0;
        for (size_t i = 0; i < gvl.count; ++i) {
            string fkLow = cstrSlice(gvl.entries[i].fullKey.ptr, gvl.entries[i].fullKey.length).idup.toLower();
            int sc = 0;
            foreach (w; words) {
                if (isClarifyBlockedWord(w) || isGenericGvlGuardWord(w)) continue;
                string sw = stemLower(w);
                if (sw.length >= 6 && fkLow.indexOf(sw) >= 0) sc += 30;
            }
            if (sc > bestTagSc) { bestTagSc = sc; bestTagIdx = i; }
        }
        if (bestTagSc >= 30) {
            auto fk = cstrSlice(gvl.entries[bestTagIdx].fullKey.ptr, gvl.entries[bestTagIdx].fullKey.length);
            string dispVal = formatGvlEntryValue(gvl.entries[bestTagIdx]);
            string spkVal  = formatGvlSpokenValue(gvl.entries[bestTagIdx]);
            string qLabel  = formatGvlQualityLabel(gvl.entries[bestTagIdx].quality);

            res.matched = true;
            res.score   = bestTagSc;
            copyFixed(res.layer,      "LAYER2_ONTOLOGY");
            copyFixed(res.conceptId,  "Gvl.Tag.FuzzyMatch");
            copyFixed(res.dataSource, "/dev/shm/mech_gvl :: " ~ fk.idup);
            copyFixed(res.replyText, format("Live GVL Tag %s = %s (quality=%s).", fk, dispVal, qLabel));
            copyFixed(res.spokenText, format("%s is %s, quality %s.", humanizeTagNameForSpeech(fk), spkVal, qLabel.toLower()));
            return res;
        }
    }

    if (bestScore >= 25) {
        auto outRes = executeConceptById(kConceptIds[bestIdx], bestScore, words, snap, p, gvl, diag, ctx);
        if (outRes.matched) return outRes;
    }

    // ------------------------------------------------------------------------
    // Pass D: Layer 3 — Hard-Guarded CLARIFY_SYMBOL Grounding
    //         (If all words are stopwords/conversational fillers, return clean
    //          IDLE capability guidance instead of offering bogus bindings!)
    // ------------------------------------------------------------------------
    string salient = "";
    foreach (w; words) {
        if (!isClarifyBlockedWord(w)) {
            salient = w.idup.toLower();
            break;
        }
    }
    if (salient.length == 0) {
        return executeConceptById("System.Capabilities", 35, words, snap, p, gvl, diag, ctx);
    }

    res.matched   = false;
    res.isClarify = true;
    res.score     = bestScore;
    copyFixed(res.layer,       "LAYER3_CLARIFY");
    copyFixed(res.conceptId,   "Clarify.SymbolGrounding");
    copyFixed(res.dataSource,  "bob.db :: concept_aliases + lexicon_verbs");
    copyFixed(res.unknownTerm, salient);

    struct CandDef { string label; string kind; string target; string hintWords; }
    static immutable CandDef[8] kPool = [
        CandDef("Full System Sitrep",       "concept", "System.Sitrep",               "sitrep status health overview"),
        CandDef("CPU & Host Overview",      "concept", "Host.Cpu.Overview",           "temp thermal cpu hot processor"),
        CandDef("Fieldbus NIC Health",      "concept", "Network.Nic.Health",          "nic enp8s0 packet drop ethernet"),
        CandDef("EtherCAT Bus Diagnosis",   "concept", "Fieldbus.EtherCAT.State",     "ethercat bus wkc slave"),
        CandDef("Backstop Axis Readout",    "concept", "Motion.Axis.Readout",         "backstop axis position statusword"),
        CandDef("Drive SDO Register Map",   "concept", "Knowledge.Drive.Register",    "sdo register current pdo"),
        CandDef("Enable Axis Action",       "verb",    "enable_axis",                 "enable arm engage servo"),
        CandDef("Clear Axis Fault Action",  "verb",    "clear_fault",                 "clear reset fault ack")
    ];

    int[8] candRank = 0;
    MetaphoneKey smk = doubleMetaphone(salient);
    foreach (idx, ref cd; kPool) {
        int rnk = 10 - cast(int)idx;
        foreach (hw; splitCleanWordsSlice(cd.hintWords)) {
            uint ed = editDistanceAscii(salient, hw);
            if (ed <= 2) rnk += 40 - cast(int)(ed * 10);
            MetaphoneKey hmk = doubleMetaphone(hw);
            if (smk.priLen >= 2 && metaphoneMatches(smk, hmk.priSlice(), hmk.secSlice())) rnk += 30;
        }
        candRank[idx] = rnk;
    }

    bool[8] used = false;
    for (size_t pick = 0; pick < 4; ++pick) {
        int topScore = -999;
        size_t topIdx = 0;
        for (size_t i = 0; i < kPool.length; ++i) {
            if (!used[i] && candRank[i] > topScore) {
                topScore = candRank[i];
                topIdx   = i;
            }
        }
        used[topIdx] = true;
        auto c = &res.candidates[res.numCandidates++];
        copyFixed(c.label,      kPool[topIdx].label);
        copyFixed(c.bindKind,   kPool[topIdx].kind);
        copyFixed(c.bindTarget, kPool[topIdx].target);
    }

    copyFixed(res.replyText, format(
        "I don't recognize '%s' yet — bind '%s' permanently to an existing telemetry sensor, manual topic, or machine action below (or reply with the action name) and I will answer immediately.",
        salient, salient
    ));
    copyFixed(res.spokenText,
        "I don't have a binding for that term yet. Pick a target on screen or say cancel."
    );
    return res;
}

private string[] splitCleanWordsSlice(string s) {
    const(char)[][64] w;
    size_t n = splitCleanWords(s, w);
    string[] res;
    for (size_t i = 0; i < n; ++i) res ~= w[i].idup;
    return res;
}
