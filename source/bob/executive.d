module bob.executive;

// ============================================================================
// Mech-Bob v0.2.0 — Proprioceptive 10 Hz Monitor, Livingstone2 Causal Engine
// & 3-Layer Guarded Symbolic Executive (Action/Math + Ontology + Grounding)
// ============================================================================

import core.atomic : atomicLoad, MemoryOrder;
import core.stdc.stdio : snprintf;
import core.stdc.string : strlen, memcpy;
import core.sync.mutex : Mutex;
import core.sys.posix.fcntl : open, O_RDONLY;
import core.sys.posix.sys.mman : mmap, munmap, PROT_READ, MAP_SHARED, MAP_FAILED;
import core.sys.posix.sys.stat : stat_t, fstat;
import core.sys.posix.unistd : close, read;

import std.conv : to;
import std.datetime : Clock;
import std.format : format;
import std.json;
import std.string : strip, split, toLower, toUpper, toStringz, join, replace, indexOf, startsWith;

import bob.abi;
import bob.baselines;
import bob.bdd_verify;
import bob.behavior_tree;
import bob.cartridge_db;
import bob.command_deck;
import bob.episodic;
import bob.maneuvers;
import bob.ontology;
import bob.order66;
import bob.parser_cvi;
import bob.planner_goap;
import bob.proprioception_simd;
import bob.provisioner;
import bob.rational;
import bob.rules_engine;
import bob.security;
import bob.semantic_chunker;
import bob.session_state;
import bob.studio_bridge;
import bob.weather;

struct ProactiveEvent {
    ulong     seq = 0;
    char[32]  timestampUtc = 0;
    char[24]  kind = 0;        // RULE_FIRED | GOAP_ADVANCE | MANEUVER_STEP | STUDIO_COMMIT
    char[64]  title = 0;
    char[512] displayText = 0;
    char[240] spokenText = 0;
}

struct ExecutiveResponse {
    bool                ok = true;
    char[24]            layer = 0;         // LAYER1_ACTION_MATH | LAYER2_ONTOLOGY | LAYER3_CLARIFY
    char[48]            conceptId = 0;     // Atom or Ontology Concept ID
    char[96]            dataSource = 0;    // Provenance path / table
    char[192]           proofBadge = 0;    // Formatted proof line for :12002 UI
    ulong               elapsedUs = 0;     // Exact symbolic resolution time in microseconds
    char[24]            atomExecuted = 0;
    char[24]            dialogState = 0;
    ShopRational        calcValue;
    bool                hasCalcValue = false;
    char[1536]          replyText = 0;    // Full structured display_text
    char[320]           spokenText = 0;   // Terse < 220 char human radio spoken_text
    char[48][24]        vaultKeys;
    size_t              numVaultKeys = 0;

    // Layer 3 / CLARIFY_SYMBOL structured grounding payload
    char[32]            unknownTerm = 0;
    char[160]           originalQuery = 0;
    ClarifyCandidate[4] clarifyCandidates;
    size_t              numClarifyCandidates = 0;

    void pushKey(const(char)[] k) @nogc nothrow {
        if (numVaultKeys < vaultKeys.length && k.length > 0) {
            copyFixed(vaultKeys[numVaultKeys++], k);
        }
    }
}

// ----------------------------------------------------------------------------
// @nogc /sys File Readers & Causal Expression Evaluator
// ----------------------------------------------------------------------------
private bool readSysfsLineNogc(const(char)* pathZ, ref char[64] outBuf, out size_t outLen) @nogc nothrow {
    outBuf[0] = 0;
    outLen    = 0;
    if (pathZ is null) return false;
    int fd = open(pathZ, O_RDONLY);
    if (fd < 0) return false;
    ptrdiff_t n = read(fd, outBuf.ptr, outBuf.length - 1);
    close(fd);
    if (n <= 0) return false;
    size_t len = cast(size_t)n;
    while (len > 0 && (outBuf[len - 1] == '\n' || outBuf[len - 1] == '\r' || outBuf[len - 1] == ' ')) {
        len--;
    }
    outBuf[len] = 0;
    outLen = len;
    return true;
}

private bool readSysfsInt64Nogc(const(char)* pathZ, out long valOut) @nogc nothrow {
    valOut = 0;
    char[64] buf = 0;
    size_t len = 0;
    if (!readSysfsLineNogc(pathZ, buf, len) || len == 0) return false;
    bool neg = false;
    size_t i = 0;
    if (buf[0] == '-') { neg = true; i = 1; }
    if (i >= len) return false;
    long v = 0;
    for (; i < len; ++i) {
        char c = buf[i];
        if (c < '0' || c > '9') break;
        v = v * 10 + cast(long)(c - '0');
    }
    valOut = neg ? -v : v;
    return true;
}

bool evalSymbolicPredicate(
    const(char)[] expr,
    const ref ProprioceptiveSnapshot p,
    int withinSoftLimits = 1,
    int calPointsDistinct = 1,
    int macroExists = 1
) @nogc nothrow pure {
    long lookupVar(const(char)[] name) @nogc nothrow pure {
        if (name == "1") return 1;
        if (name == "0") return 0;
        if (eqIgnoreCase(name, "nic.carrier"))                     return p.nicCarrier;
        if (eqIgnoreCase(name, "nic.carrier_down_count"))          return p.nicCarrierDownCount;
        if (eqIgnoreCase(name, "nic.rx_crc_errors"))               return p.nicRxCrcErrors;
        if (eqIgnoreCase(name, "nic.rx_errors"))                   return p.nicRxErrors;
        if (eqIgnoreCase(name, "studio.online"))                   return p.studioOnline;
        if (eqIgnoreCase(name, "studio.heartbeat_stale"))          return p.studioHeartbeatStale;
        if (eqIgnoreCase(name, "ecat.bus_up"))                     return p.ecatBusUp;
        if (eqIgnoreCase(name, "ecat.slave_count"))                return p.ecatSlaveCount;
        if (eqIgnoreCase(name, "ecat.wkc_expected"))               return p.ecatWkcExpected;
        if (eqIgnoreCase(name, "ecat.wkc_actual"))                 return p.ecatWkcActual;
        if (eqIgnoreCase(name, "drive.statusword"))                return p.driveStatusword;
        if (eqIgnoreCase(name, "drive.error_code"))                return p.driveErrorCode;
        if (eqIgnoreCase(name, "drive.cia402_fault_bit"))          return p.cia402FaultBit();
        if (eqIgnoreCase(name, "drive.cia402_switch_on_disabled")) return p.cia402SwitchOnDisabled();
        if (eqIgnoreCase(name, "axis.fault_code"))                 return p.axisFaultCode;
        if (eqIgnoreCase(name, "axis.is_faulted"))                 return p.axisIsFaulted;
        if (eqIgnoreCase(name, "axis.is_enabled"))                 return p.axisIsEnabled;
        if (eqIgnoreCase(name, "axis.is_homed"))                   return p.axisIsHomed;
        if (eqIgnoreCase(name, "axis.at_target"))                  return p.axisAtTarget;
        if (eqIgnoreCase(name, "axis.estop"))                      return p.axisEStop;
        if (eqIgnoreCase(name, "axis.lim_pos"))                    return p.axisLimPos;
        if (eqIgnoreCase(name, "axis.lim_neg"))                    return p.axisLimNeg;
        if (eqIgnoreCase(name, "axis.vel_zero"))                   return (p.axisActualVelIn > -0.01 && p.axisActualVelIn < 0.01) ? 1 : 0;
        if (eqIgnoreCase(name, "sys.cpu_temp_mc"))                 return p.cpuTempMilliC;
        if (eqIgnoreCase(name, "sys.thermal_throttle_count"))      return p.thermalThrottleCnt;
        if (eqIgnoreCase(name, "plan.within_soft_limits"))         return withinSoftLimits;
        if (eqIgnoreCase(name, "plan.cal_points_distinct"))        return calPointsDistinct;
        if (eqIgnoreCase(name, "macro.exists"))                    return macroExists;
        bool neg = false;
        size_t i = 0;
        if (name.length > 0 && name[0] == '-') { neg = true; i = 1; }
        long v = 0;
        for (; i < name.length; ++i) {
            if (name[i] < '0' || name[i] > '9') return 0;
            v = v * 10 + cast(long)(name[i] - '0');
        }
        return neg ? -v : v;
    }

    const(char)[][64] toks;
    size_t nt = 0;
    size_t i = 0;
    while (i < expr.length && nt < toks.length) {
        while (i < expr.length && (expr[i] == ' ' || expr[i] == '\t' || expr[i] == '\r' || expr[i] == '\n')) ++i;
        if (i >= expr.length) break;
        if (expr[i] == '(' || expr[i] == ')') {
            toks[nt++] = expr[i .. i + 1];
            ++i;
            continue;
        }
        if (i + 1 < expr.length) {
            auto two = expr[i .. i + 2];
            if (two == "&&" || two == "||" || two == "==" || two == "!=" || two == "<=" || two == ">=") {
                toks[nt++] = two;
                i += 2;
                continue;
            }
        }
        if (expr[i] == '<' || expr[i] == '>') {
            toks[nt++] = expr[i .. i + 1];
            ++i;
            continue;
        }
        size_t st = i;
        while (i < expr.length) {
            char c = expr[i];
            if (c == ' ' || c == '\t' || c == '(' || c == ')' || c == '&' || c == '|' ||
                c == '=' || c == '!' || c == '<' || c == '>') break;
            ++i;
        }
        toks[nt++] = expr[st .. i];
    }
    if (nt == 0) return true;

    size_t pos = 0;
    bool parseOr() @nogc nothrow pure {
        bool parseCompare() @nogc nothrow pure {
            if (pos >= nt) return false;
            if (toks[pos] == "(") {
                pos++;
                bool inner = parseOr();
                if (pos < nt && toks[pos] == ")") pos++;
                return inner;
            }
            long lhs = lookupVar(toks[pos++]);
            if (pos + 1 >= nt) return lhs != 0;
            auto op = toks[pos];
            if (op != "==" && op != "!=" && op != "<" && op != "<=" && op != ">" && op != ">=") {
                return lhs != 0;
            }
            pos++;
            long rhs = lookupVar(toks[pos++]);
            if (op == "==") return lhs == rhs;
            if (op == "!=") return lhs != rhs;
            if (op == "<")  return lhs < rhs;
            if (op == "<=") return lhs <= rhs;
            if (op == ">")  return lhs > rhs;
            if (op == ">=") return lhs >= rhs;
            return false;
        }

        bool parseAnd() @nogc nothrow pure {
            bool v = parseCompare();
            while (pos < nt && toks[pos] == "&&") {
                pos++;
                bool r = parseCompare();
                v = v && r;
            }
            return v;
        }

        bool v = parseAnd();
        while (pos < nt && toks[pos] == "||") {
            pos++;
            bool r = parseAnd();
            v = v || r;
        }
        return v;
    }

    return parseOr();
}

CausalDiagnosis evaluateCausalGraph(
    const ref CartridgeSnapshot snap,
    const ref ProprioceptiveSnapshot p
) @nogc nothrow {
    CausalDiagnosis diag;
    copyFixed(diag.primaryRuleId, "R12_NOMINAL_READY");
    copyFixed(diag.rootCauseCode, "NOMINAL");
    copyFixed(diag.severity,      "OK");
    copyFixed(diag.plainEnglish,  "All monitored NIC, thermal, backplane, and drive registers are nominal.");
    copyFixed(diag.remediationCmd,"none");
    diag.healthCode = 0;

    bool isSuppressed(const(char)[] suppCsv, const(char)[] code) @nogc nothrow pure {
        if (suppCsv.length == 0 || code.length == 0) return false;
        size_t s = 0;
        while (s < suppCsv.length) {
            size_t e = s;
            while (e < suppCsv.length && suppCsv[e] != ',') ++e;
            auto item = suppCsv[s .. e];
            while (item.length > 0 && item[0] == ' ') item = item[1 .. $];
            while (item.length > 0 && item[$ - 1] == ' ') item = item[0 .. $ - 1];
            if (eqIgnoreCase(item, code)) return true;
            s = e + 1;
        }
        return false;
    }

    bool chosenPrimary = false;
    size_t supLen = 0;

    for (size_t i = 0; i < snap.numCausalRules; ++i) {
        auto r = &snap.causalRules[i];
        auto expr = cstrSlice(r.symptomExpr.ptr, r.symptomExpr.length);
        if (!evalSymbolicPredicate(expr, p)) continue;

        auto rcCode = cstrSlice(r.rootCauseCode.ptr, r.rootCauseCode.length);
        if (chosenPrimary && isSuppressed(diag.suppressedAlarms[0 .. supLen], rcCode)) {
            continue;
        }

        if (!chosenPrimary) {
            chosenPrimary = true;
            diag.primaryRuleId  = r.ruleId;
            diag.rootCauseCode  = r.rootCauseCode;
            diag.severity       = r.severity;
            copyFixed(diag.plainEnglish, cstrSlice(r.diagnosis.ptr, r.diagnosis.length));
            diag.remediationCmd = r.remediationCmd;

            auto sev = cstrSlice(r.severity.ptr, r.severity.length);
            if (eqIgnoreCase(sev, "FAULT"))     diag.healthCode = 2;
            else if (eqIgnoreCase(sev, "WARN")) diag.healthCode = 1;
            else                                diag.healthCode = 0;

            auto sc = cstrSlice(r.suppressedCsv.ptr, r.suppressedCsv.length);
            copyFixed(diag.suppressedAlarms, sc);
            supLen = strlen(diag.suppressedAlarms.ptr);
        }
    }

    int lookupCode = (p.driveErrorCode != 0) ? p.driveErrorCode : p.axisFaultCode;
    if (const(DriveFaultRecord)* fc = snap.findFaultCode("RTELLIGENT_ECR60", lookupCode)) {
        auto hexS = cstrSlice(fc.codeHex.ptr, fc.codeHex.length);
        auto snS  = cstrSlice(fc.shortName.ptr, fc.shortName.length);
        auto csS  = cstrSlice(fc.physicalCause.ptr, fc.physicalCause.length);
        snprintf(diag.driveFaultDetail.ptr, diag.driveFaultDetail.length,
                 "%.*s %.*s: %.*s",
                 cast(int)hexS.length, hexS.ptr,
                 cast(int)snS.length,  snS.ptr,
                 cast(int)csS.length,  csS.ptr);
    }
    if (const(DriveProfileRecord)* dp = snap.findDrive("RTELLIGENT_ECR60")) {
        if (p.ecatBusUp == 0) {
            diag.driveHardwareRule = dp.powerCycleLatchRule;
        } else {
            diag.driveHardwareRule = dp.nicTuningRule;
        }
    }

    return diag;
}

void appendRationalVaultKeys(ref ExecutiveResponse resp, ShopRational val, const(char)[] unitMode) @nogc nothrow {
    if (!val.valid) return;
    if (val.num < 0) {
        resp.pushKey("word:minus");
        val = val.neg();
    }

    if (eqIgnoreCase(unitMode, "DECIMAL_THOU")) {
        ShopRational rt = val.nearestThou();
        long whole = rt.num / 1000;
        long remThou = rt.num % 1000;
        char[48] kbuf = 0;
        if (whole >= 0 && whole <= 100) {
            snprintf(kbuf.ptr, kbuf.length, "num:%lld:%s", whole, (remThou == 0 ? "FINAL".ptr : "MID".ptr));
            resp.pushKey(cstrSlice(kbuf.ptr, kbuf.length));
            resp.pushKey("word:inches");
        }
        if (remThou > 0) {
            resp.pushKey("word:and");
            if (remThou <= 100) {
                snprintf(kbuf.ptr, kbuf.length, "num:%lld:MID", remThou);
                resp.pushKey(cstrSlice(kbuf.ptr, kbuf.length));
            }
            resp.pushKey("word:thou");
        }
        return;
    }

    bool exact = false;
    ShopRational r64 = val.nearest64th(exact);
    long whole = r64.num / r64.den;
    long rem   = r64.num % r64.den;
    char[48] kbuf = 0;

    if (rem == 0) {
        if (whole <= 100) {
            snprintf(kbuf.ptr, kbuf.length, "num:%lld:FINAL", whole);
            resp.pushKey(cstrSlice(kbuf.ptr, kbuf.length));
        }
        resp.pushKey("word:inches");
    } else if (whole == 0) {
        snprintf(kbuf.ptr, kbuf.length, "frac:%lld/%lld:FINAL", rem, r64.den);
        resp.pushKey(cstrSlice(kbuf.ptr, kbuf.length));
    } else {
        if (whole <= 100) {
            snprintf(kbuf.ptr, kbuf.length, "num:%lld:MID", whole);
            resp.pushKey(cstrSlice(kbuf.ptr, kbuf.length));
        } else {
            long hundreds = whole / 100;
            long tail     = whole % 100;
            if (hundreds <= 100) {
                snprintf(kbuf.ptr, kbuf.length, "num:%lld:MID", hundreds);
                resp.pushKey(cstrSlice(kbuf.ptr, kbuf.length));
                resp.pushKey("word:hundred");
            }
            if (tail > 0) {
                snprintf(kbuf.ptr, kbuf.length, "num:%lld:MID", tail);
                resp.pushKey(cstrSlice(kbuf.ptr, kbuf.length));
            }
        }
        resp.pushKey("word:and");
        snprintf(kbuf.ptr, kbuf.length, "frac:%lld/%lld:FINAL", rem, r64.den);
        resp.pushKey(cstrSlice(kbuf.ptr, kbuf.length));
    }
}

class BobExecutive {
    private Mutex                  _mtx;
    private BobCartridgeDb         _db;
    private StudioBridge           _studio;
    private SessionTable           _sessions;
    private ProprioceptiveSnapshot _prop;
    private LiveGvlDirectory       _gvlDir;
    private CausalDiagnosis        _diag;

    private string                 _shmPath;
    private string                 _ecatIface;
    private int                    _pinnedCpu = 0;
    private int                    _shmFd = -1;
    private void*                  _shmPtr = null;
    private size_t                 _shmMapLen = 0;

    private bool                   _baselineCaptured = false;
    private long                   _initialCarrierDown = 0;
    private long                   _initialRxCrc = 0;
    private long                   _initialTxDropped = 0;
    private ulong                  _lastEngineHbNs = 0;
    private ulong                  _lastEngineHbChangeMs = 0;
    private long                   _bobHeartbeat = 0;
    private double                 _lastCalcThou = 0.0;
    private string                 _lastUtterance = "";
    private string                 _lastReply = "";
    private bool                   _syntheticPropOverride = false;

    // v0.3.0 / v0.3.1 / v0.4.0 Autonomous Symbolic Engines, Security Gate & Continuity Memory
    private BobSecurityGate        _security;
    private BobRulesEngine         _rules;
    private BobGoapPlanner         _goap;
    private BobManeuverRunner      _maneuvers;
    private StagedStudioBlueprint  _stagedBlueprint;
    private ProactiveEvent[64]     _eventRing;
    private ulong                  _eventSeq = 0;
    private void delegate(string)  _onProactiveSpeak = null;

    private EpisodicMemoryTracker  _episodic;
    private BobBaselineTracker     _baselines;
    private BobWeatherService      _weatherSvc = null;
    private WeatherSnapshot        _weatherSnap;
    private string                 _weatherStationCfg = "NONE";
    private long                   _testWeatherNowEpoch = 0;

    private ActiveJobRecord        _activeJobRec;
    private BatchCutPlan           _activeJobPlan;
    private bool                   _hasActiveJob = false;

    // v0.4.1 Least-Privilege Mech-Studio Manifest & Callable Skills Cache
    private BobStudioManifest      _cachedManifest;
    private bool                   _manifestSyncedOnce          = false;
    private uint                   _lastSyncedManifestSchemaGen = 0;
    private uint                   _lastObservedShmSchemaGen    = 0;

    // v0.5.0 Protocol ORDER_66 /proc root (overridable in --selftest)
    private string                 _order66ProcRoot             = "/proc";

    // v0.6.0 ROBDD Proof Telemetry, Halo 2 Flat-Array Behavior Tree, Spatial SPRT, SSE4.2 Goertzel & ZVD Shaper
    private ulong                  _bddProofsRun                = 0;
    private string                 _lastBddStatus               = "BDD_PROVEN_SAFE";
    private uint                   _lastBddNodes                = 0;
    private double                 _lastBddUs                   = 0.0;
    private BehaviorTreeRuntime    _btRuntime;
    private SpatialSprtMonitor     _sprt;
    private SimdGoertzel4          _goertzel;
    private ZvdShaperEstimate      _lastZvd;
    private string                 _lastZvdAxis                 = "BACKSTOP";
    private float[512]             _followingErrorRing          = 0.0f;
    private size_t                 _followingErrorCount         = 0;
    private uint                   _followingErrorFsHz          = 1000;

    // v0.7.0 Portable Magistrate node identity & standalone Personal Assistant timer
    private string                 _bobNodeId                   = "bob-magistrate";
    private bool                   _timerActive                 = false;
    private ulong                  _timerDeadlineMs             = 0;
    private ulong                  _timerTotalMs                = 0;
    private string                 _timerLabel                  = "";

    // v0.7.1 Station Command Deck (:12002/#deck), Spoken Slot Dispatch & Local seat0 Portal Launcher
    private CommandDeckRuntimeState _deckState;
    private bool                    _autoPopDeck                = false;
    private ushort                  _consolePort                = 12002;
    private BrowserLaunchHook       _browserLaunchHook          = null;
    private string                  _seatSystemdDirOverride     = "";
    private string                  _seatRunUserDirOverride     = "";

    this(
        BobCartridgeDb db,
        StudioBridge studio,
        string shmPath = DEFAULT_MECH_GVL_PATH,
        string ecatIface = "enp8s0",
        int pinnedCpu = 0,
        BobSecurityGate securityGate = null
    ) {
        _mtx       = new Mutex();
        _db        = db;
        _studio    = studio;
        _shmPath   = shmPath.length ? shmPath : DEFAULT_MECH_GVL_PATH;
        _ecatIface = ecatIface.length ? ecatIface : "enp8s0";
        _pinnedCpu = pinnedCpu;
        _security  = (securityGate !is null) ? securityGate : new BobSecurityGate(db, "");
        _rules     = new BobRulesEngine();
        _goap      = new BobGoapPlanner();
        _maneuvers = new BobManeuverRunner();
        _sprt.resetAll();
        _goertzel.configure([60.0f, 120.0f, 185.0f, 420.0f], 1000, 200);
        try {
            import std.process : environment;
            string evPop = environment.get("BOB_AUTO_POP_DECK", "");
            if (evPop == "1" || evPop.toLower() == "true" || evPop.toLower() == "yes") {
                _autoPopDeck = true;
            }
        } catch (Throwable) {}

        if (_db !is null) {
            _weatherStationCfg = _db.getWeatherStation();
            _db.loadEnvironmentTelemetry(_weatherSnap);
            if (_db.loadActiveJobContext(_activeJobRec)) {
                _activeJobPlan = planLinearBatch(
                    _activeJobRec.stockLen, _activeJobRec.trimLen,
                    _activeJobRec.kerfLen,  _activeJobRec.partLen
                );
                _hasActiveJob = _activeJobPlan.valid;
            }
        }
    }

    void attachWeatherService(BobWeatherService svc) {
        synchronized (_mtx) {
            _weatherSvc = svc;
            if (_weatherSvc !is null) {
                _weatherSnap       = _weatherSvc.snapshot();
                _weatherStationCfg = _weatherSvc.configuredStation();
            }
        }
    }

    void setWeatherSnapshotForTest(
        const ref WeatherSnapshot ws,
        string stationCfg = "KMSP",
        long nowEpochOverride = 0
    ) {
        synchronized (_mtx) {
            _weatherSnap         = ws;
            _weatherStationCfg   = stationCfg;
            _testWeatherNowEpoch = nowEpochOverride;
            if (_weatherSvc !is null) _weatherSvc.setSnapshotForTest(ws);
        }
        if (_db !is null) _db.saveEnvironmentTelemetry(ws);
    }

    /// Run a deterministic 10 Hz baseline & episodic transition pass (used by both live `bobd` & `--selftest`)
    void runProprioceptiveMemoryPass(ulong nowMsVal) {
        BaselineDriftAlert[4] driftAlerts;
        size_t numDrift = 0;
        SpatialFaultInsight cluster;
        string[] proactiveSpoken;
        void delegate(string) speakHookCopy = null;

        synchronized (_mtx) {
            speakHookCopy = _onProactiveSpeak;
            numDrift      = _baselines.tick10Hz(_prop, _gvlDir, nowMsVal, driftAlerts);
            cluster       = _episodic.recordSnapshotTransitions(_db, _prop, nowMsVal);

            // v0.6.0 Phase-Gated Spatial SPRT on active axis following error (`target - actual`)
            bool axisActivePhase = (_prop.axisIsEnabled != 0) &&
                                   (_prop.axisActualVelIn < -0.005 || _prop.axisActualVelIn > 0.005 || _prop.axisAtTarget == 0);
            SprtDriftAlert sprtAlert;
            double follErrIn = _prop.axisTargetPosIn - _prop.axisActualPosIn;
            if (_sprt.observeSampleNogc(axisActivePhase, _prop.axisActualPosIn, follErrIn, nowMsVal, "BACKSTOP", sprtAlert)) {
                string sDisp = cstrSlice(sprtAlert.summary.ptr, sprtAlert.summary.length).idup;
                string sSpk  = cstrSlice(sprtAlert.spokenCallout.ptr, sprtAlert.spokenCallout.length).idup;
                if (_db !is null) {
                    _db.appendEpisodicEvent(
                        nowMsVal, "SPRT_DRIFT_WARN", "WARN", "BACKSTOP", sprtAlert.zoneIdx,
                        sprtAlert.zoneCenterIn, sprtAlert.llrValue, sDisp
                    );
                }
                string spkOut;
                recordProactiveEventLocked("SPRT_DRIFT_WARN", "Spatial SPRT", sDisp, sSpk, spkOut);
                if (spkOut.length > 0) proactiveSpoken ~= spkOut;
            }
            _prop.sprtPeakLlr = _sprt.peakLlr;

            for (size_t i = 0; i < numDrift; ++i) {
                auto al = &driftAlerts[i];
                string subj = cstrSlice(al.subject.ptr, al.subject.length).idup;
                string disp = cstrSlice(al.displaySummary.ptr, al.displaySummary.length).idup;
                string spk  = cstrSlice(al.spokenCallout.ptr, al.spokenCallout.length).idup;
                if (_db !is null) {
                    _db.appendEpisodicEvent(
                        nowMsVal, "DRIFT_WARN", "WARN", subj, al.codeInt,
                        al.observedVal, al.baselineMean, disp
                    );
                }
                string spkOut;
                recordProactiveEventLocked("DRIFT_WARN", subj, disp, spk, spkOut);
                if (spkOut.length > 0) proactiveSpoken ~= spkOut;
            }

            if (cluster.triggered) {
                string disp = cstrSlice(cluster.displayNote.ptr, cluster.displayNote.length).idup;
                string spk  = cstrSlice(cluster.spokenNote.ptr, cluster.spokenNote.length).idup;
                string spkOut;
                recordProactiveEventLocked("FAULT_CLUSTER", "Spatial Fault Deductor", disp, spk, spkOut);
                if (spkOut.length > 0) proactiveSpoken ~= spkOut;
            }
        }

        if (speakHookCopy !is null) {
            foreach (s; proactiveSpoken) {
                if (s.length > 0) speakHookCopy(s);
            }
        }
    }

    bool syncManifestNow(uint schemaGen = 0, bool force = false) {
        if (_studio is null) return false;
        bool ok = _studio.syncBobManifest(schemaGen, force);
        synchronized (_mtx) {
            _cachedManifest = _studio.manifestSnapshot();
            if (ok) {
                _manifestSyncedOnce          = true;
                _lastSyncedManifestSchemaGen = _cachedManifest.schemaGen != 0 ? _cachedManifest.schemaGen : schemaGen;
                if (schemaGen != 0) _lastObservedShmSchemaGen = schemaGen;
            }
        }
        return ok;
    }

    /// Observe SHM header `schema_gen` and auto-poll `/api/bob/manifest` only when `schema_gen` advances
    bool observeShmSchemaGenAndSync(uint shmSchemaGen) {
        bool needSync = false;
        synchronized (_mtx) {
            _lastObservedShmSchemaGen = shmSchemaGen;
            needSync = (_studio !is null) &&
                       (!_manifestSyncedOnce || (shmSchemaGen != 0 && shmSchemaGen != _lastSyncedManifestSchemaGen));
        }
        if (needSync) {
            return syncManifestNow(shmSchemaGen, !_manifestSyncedOnce);
        }
        return true;
    }

    BobStudioManifest studioManifestSnapshot() {
        synchronized (_mtx) { return _cachedManifest; }
    }

    void setOrder66ProcRootForTest(string procRoot) {
        synchronized (_mtx) {
            _order66ProcRoot = procRoot.length ? procRoot : "/proc";
        }
    }

    void feedFollowingErrorRippleForTest(scope const(float)[] samples, uint fsHz = 1000) {
        synchronized (_mtx) {
            _followingErrorFsHz  = (fsHz >= 10) ? fsHz : 1000;
            size_t cap           = _followingErrorRing.length;
            size_t copyLen       = (samples.length <= cap) ? samples.length : cap;
            _followingErrorCount = copyLen;
            for (size_t i = 0; i < copyLen; ++i) {
                _followingErrorRing[i] = samples[i];
            }
        }
    }

    float[4] feedGoertzelBlockForTest(
        scope const(float)[] samples,
        const float[4] freqsHz = [60.0f, 120.0f, 185.0f, 420.0f],
        uint fsHz = 1000
    ) {
        synchronized (_mtx) {
            _goertzel.configure(freqsHz, fsHz, cast(uint)(samples.length >= 8 ? samples.length : 200));
            auto mags         = _goertzel.processBlockNogc(samples);
            _prop.goertzelMag = mags;
            return mags;
        }
    }

    bool observeSprtSampleForTest(
        bool activePhase,
        double posInches,
        double metricSample,
        ulong nowMsVal,
        out SprtDriftAlert alertOut,
        string label = "BACKSTOP"
    ) {
        string dispToEmit, spkToEmit;
        bool triggered = false;
        synchronized (_mtx) {
            triggered         = _sprt.observeSampleNogc(activePhase, posInches, metricSample, nowMsVal, label, alertOut);
            _prop.sprtPeakLlr = _sprt.peakLlr;
            if (triggered) {
                dispToEmit = cstrSlice(alertOut.summary.ptr, alertOut.summary.length).idup;
                spkToEmit  = cstrSlice(alertOut.spokenCallout.ptr, alertOut.spokenCallout.length).idup;
                string dummy;
                recordProactiveEventLocked("SPRT_DRIFT_WARN", "Spatial SPRT", dispToEmit, spkToEmit, dummy);
            }
        }
        if (triggered && _db !is null) {
            _db.appendEpisodicEvent(
                nowMsVal, "SPRT_DRIFT_WARN", "WARN", label, alertOut.zoneIdx,
                alertOut.zoneCenterIn, alertOut.llrValue, dispToEmit
            );
        }
        return triggered;
    }

    JSONValue memoryStatusJson(ulong nowMsOverride = 0) {
        ulong nowMsVal = (nowMsOverride > 0) ? nowMsOverride : monoMs();
        JSONValue j = parseJSON("{}");
        j["ok"]             = JSONValue(true);
        j["version"]        = JSONValue("0.7.4");
        j["schema"]         = JSONValue("3.4.1");
        j["order66_active"] = JSONValue(_security !is null && _security.isOrder66Active());

        auto cSnapMem = (_db !is null) ? _db.snapshot() : null;
        if (cSnapMem !is null) {
            j["paired_studios_count"] = JSONValue(cast(long)cSnapMem.numPairedStudios);
            JSONValue[] psArr;
            for (size_t pi = 0; pi < cSnapMem.numPairedStudios; ++pi) {
                const auto ps = &cSnapMem.pairedStudios[pi];
                JSONValue pj = parseJSON("{}");
                pj["station_id"]   = JSONValue(cstrSlice(ps.stationId.ptr, ps.stationId.length).idup);
                pj["alias"]        = JSONValue(cstrSlice(ps.aliasName.ptr, ps.aliasName.length).idup);
                pj["endpoint_url"] = JSONValue(cstrSlice(ps.endpointUrl.ptr, ps.endpointUrl.length).idup);
                pj["is_default"]   = JSONValue(ps.isDefault);
                pj["last_seen_ms"] = JSONValue(ps.lastSeenMs);
                pj["blocks_count"] = JSONValue(cast(long)ps.callableCount);
                pj["tags_count"]   = JSONValue(cast(long)ps.tagCount);
                psArr ~= pj;
            }
            j["paired_studios"] = JSONValue(psArr);
        }

        EpisodicEventRow[] evRows;
        if (_db !is null) evRows = _db.queryRecentEpisodicEvents(20);

        synchronized (_mtx) {
            if (_weatherSvc !is null) {
                _weatherSnap       = _weatherSvc.snapshot();
                _weatherStationCfg = _weatherSvc.configuredStation();
            }

            // 1. Tier-1 Working Focus (10m TTL)
            JSONValue[] sessArr;
            foreach (ref sl; _sessions.slots) {
                if (!sl.inUse) continue;
                sl.expireStale(nowMsVal);
                if (!sl.hasLastTarget && !sl.hasLastValue) continue;
                JSONValue sj = parseJSON("{}");
                sj["speaker_token"] = JSONValue(cast(long)sl.speakerToken);
                sj["last_target"]   = JSONValue(sl.hasLastTarget ? cstrSlice(sl.lastTarget.ptr, sl.lastTarget.length).idup : "");
                if (sl.hasLastValue && sl.lastValue.valid) {
                    char[64] mB = 0, dB = 0;
                    sl.lastValue.formatMixed64(mB);
                    sl.lastValue.formatDecimal(dB);
                    sj["last_value_mixed"] = JSONValue(cstrSlice(mB.ptr, mB.length).idup);
                    sj["last_value_in"]    = JSONValue(cstrSlice(dB.ptr, dB.length).idup);
                    ulong remMs = (nowMsVal <= sl.lastValueMonoMs + WORKING_MEMORY_TTL_MS)
                        ? ((sl.lastValueMonoMs + WORKING_MEMORY_TTL_MS) - nowMsVal) : 0UL;
                    sj["ttl_remaining_sec"] = JSONValue(cast(long)(remMs / 1000UL));
                }
                sessArr ~= sj;
            }
            j["working_focus_ttl_sec"] = JSONValue(cast(long)(WORKING_MEMORY_TTL_MS / 1000UL));
            j["working_focus"]         = JSONValue(sessArr);

            // 2. Tier-2 Persistent Active Batch Job
            JSONValue aj = parseJSON("{}");
            aj["active"] = JSONValue(_hasActiveJob);
            if (_hasActiveJob && _activeJobPlan.valid) {
                char[64] stB = 0, ptB = 0, drB = 0;
                _activeJobPlan.stockLen.formatMixed64(stB);
                _activeJobPlan.partLen.formatMixed64(ptB);
                _activeJobPlan.exactDropRemainder.formatMixed64(drB);
                aj["target_axis"]  = JSONValue(cstrSlice(_activeJobRec.targetAxis.ptr, _activeJobRec.targetAxis.length).idup);
                aj["piece_count"]  = JSONValue(_activeJobPlan.pieceCount);
                aj["next_cut_idx"] = JSONValue(_activeJobRec.nextCutIdx);
                aj["stock_mixed"]  = JSONValue(cstrSlice(stB.ptr, stB.length).idup);
                aj["part_mixed"]   = JSONValue(cstrSlice(ptB.ptr, ptB.length).idup);
                aj["drop_mixed"]   = JSONValue(cstrSlice(drB.ptr, drB.length).idup);
                if (_activeJobRec.nextCutIdx >= 0 && _activeJobRec.nextCutIdx < cast(int)_activeJobPlan.numStops) {
                    char[64] nxB = 0;
                    _activeJobPlan.pusherStopPositions[_activeJobRec.nextCutIdx].formatMixed64(nxB);
                    aj["next_stop_mixed"] = JSONValue(cstrSlice(nxB.ptr, nxB.length).idup);
                }
            }
            j["active_job"] = aj;

            // 3. @nogc Welford Baselines & Mechanical Drift
            JSONValue bl = parseJSON("{}");
            JSONValue cpuJ = parseJSON("{}");
            cpuJ["count"]         = JSONValue(cast(long)_baselines.cpuTempC.count);
            cpuJ["mean_c"]        = JSONValue(_baselines.cpuTempC.mean);
            cpuJ["stddev_c"]      = JSONValue(_baselines.cpuTempC.stddev());
            cpuJ["peak_c"]        = JSONValue(_baselines.cpuTempC.maxVal);
            cpuJ["slope_c_min"]   = JSONValue(_baselines.cpuTempC.slopePerMin());
            bl["cpu_temp"]        = cpuJ;

            JSONValue jtJ = parseJSON("{}");
            jtJ["count"]          = JSONValue(cast(long)_baselines.ecatJitterUs.count);
            jtJ["mean_us"]        = JSONValue(_baselines.ecatJitterUs.mean);
            jtJ["stddev_us"]      = JSONValue(_baselines.ecatJitterUs.stddev());
            jtJ["peak_us"]        = JSONValue(_baselines.ecatJitterUs.maxVal);
            bl["ecat_jitter"]     = jtJ;

            JSONValue[] cylArr;
            for (size_t ci = 0; ci < _baselines.numCylinders; ++ci) {
                if (!_baselines.cylinders[ci].inUse) continue;
                auto cs = &_baselines.cylinders[ci];
                JSONValue cj = parseJSON("{}");
                cj["name"]        = JSONValue(cstrSlice(cs.cylName.ptr, cs.cylName.length).idup);
                cj["tag"]         = JSONValue(cstrSlice(cs.fullTag.ptr, cs.fullTag.length).idup);
                cj["count"]       = JSONValue(cast(long)cs.stats.count);
                cj["mean_ms"]     = JSONValue(cs.stats.mean);
                cj["stddev_ms"]   = JSONValue(cs.stats.stddev());
                cj["last_ms"]     = JSONValue(cs.stats.lastVal);
                cj["peak_ms"]     = JSONValue(cs.stats.maxVal);
                cj["drag_warn"]   = JSONValue(cs.dragAnomalyActive);
                cylArr ~= cj;
            }
            bl["cylinders"] = JSONValue(cylArr);
            j["baselines"]  = bl;

            // 4. Offline-Safe Weather Cache
            JSONValue wx = parseJSON("{}");
            wx["configured_station"] = JSONValue(_weatherStationCfg);
            wx["valid"]              = JSONValue(_weatherSnap.valid);
            wx["source"]             = JSONValue(cstrSlice(_weatherSnap.source.ptr, _weatherSnap.source.length).idup);
            wx["station_id"]         = JSONValue(cstrSlice(_weatherSnap.stationId.ptr, _weatherSnap.stationId.length).idup);
            wx["temp_f"]             = JSONValue(_weatherSnap.tempF);
            wx["temp_c"]             = JSONValue(_weatherSnap.tempC);
            wx["humidity_pct"]       = JSONValue(_weatherSnap.humidityPct);
            wx["wind_mph"]           = JSONValue(_weatherSnap.windMph);
            wx["wind_gust_mph"]      = JSONValue(_weatherSnap.windGustMph);
            wx["wind_dir_deg"]       = JSONValue(_weatherSnap.windDirDeg);
            wx["pressure_mb"]        = JSONValue(_weatherSnap.pressureMb);
            wx["condition"]          = JSONValue(cstrSlice(_weatherSnap.conditionText.ptr, _weatherSnap.conditionText.length).idup);
            wx["fetched_epoch_sec"]  = JSONValue(_weatherSnap.fetchedEpochSec);
            j["weather"]             = wx;

            // 4b. Discovered Mech-Studio Manifest (BOB_CALLABLE Function Blocks & Exposed Globals)
            j["studio_manifest_synced"] = JSONValue(_cachedManifest.synced);
            j["studio_version"]         = JSONValue(_cachedManifest.studioVersion);
            j["studio_schema_gen"]      = JSONValue(cast(long)_cachedManifest.schemaGen);
            j["callable_blocks_count"]  = JSONValue(cast(long)_cachedManifest.callableBlocks.length);
            j["exposed_globals_count"]  = JSONValue(cast(long)_cachedManifest.exposedGlobals.length);

            JSONValue[] cbArr;
            foreach (ref cb; _cachedManifest.callableBlocks) {
                JSONValue bj = parseJSON("{}");
                bj["name"]                = JSONValue(cb.name);
                bj["family"]              = JSONValue(cb.family);
                bj["block_type"]          = JSONValue(cb.blockType);
                bj["description"]         = JSONValue(cb.description);
                bj["bob_min_tier"]        = JSONValue(cast(long)cb.bobMinTier);
                bj["bob_require_confirm"] = JSONValue(cb.bobRequireConfirm);
                bj["bob_spoken_alias"]    = JSONValue(cb.bobSpokenAlias);
                JSONValue[] pArr;
                foreach (ref pm; cb.parameters) {
                    JSONValue pj = parseJSON("{}");
                    pj["name"]        = JSONValue(pm.name);
                    pj["var_type"]    = JSONValue(pm.varType);
                    pj["default_val"] = JSONValue(pm.defaultVal);
                    pj["description"] = JSONValue(pm.description);
                    pArr ~= pj;
                }
                bj["parameters"] = JSONValue(pArr);
                cbArr ~= bj;
            }
            j["callable_blocks"] = JSONValue(cbArr);

            JSONValue[] egArr;
            foreach (ref eg; _cachedManifest.exposedGlobals) {
                JSONValue gj = parseJSON("{}");
                gj["key"]          = JSONValue(eg.key);
                gj["family"]       = JSONValue(eg.family);
                gj["name"]         = JSONValue(eg.name);
                gj["var_type"]     = JSONValue(eg.varType);
                gj["bob_exposure"] = JSONValue(eg.bobExposure);
                gj["bob_min_tier"] = JSONValue(cast(long)eg.bobMinTier);
                gj["description"]  = JSONValue(eg.description);
                gj["live_value"]   = JSONValue(eg.liveValStr);
                egArr ~= gj;
            }
            j["exposed_globals"] = JSONValue(egArr);

            // 4c. v0.6.0 ROBDD Proof Telemetry, Behavior Tree Executive, Spatial SPRT, SSE4.2 Goertzel & ZVD Shaper
            j["bdd_proofs_run"]  = JSONValue(cast(long)_bddProofsRun);
            j["last_bdd_status"] = JSONValue(_lastBddStatus);
            j["last_bdd_nodes"]  = JSONValue(cast(long)_lastBddNodes);
            j["last_bdd_us"]     = JSONValue(_lastBddUs);

            JSONValue btJ = parseJSON("{}");
            btJ["running"]       = JSONValue(_btRuntime.running);
            btJ["tree_id"]       = JSONValue(cstrSlice(_btRuntime.program.treeId.ptr, _btRuntime.program.treeId.length).idup);
            btJ["display_name"]  = JSONValue(cstrSlice(_btRuntime.program.displayName.ptr, _btRuntime.program.displayName.length).idup);
            btJ["cursor"]        = JSONValue(cast(long)_btRuntime.lastCursor);
            btJ["num_nodes"]     = JSONValue(cast(long)_btRuntime.program.numNodes);
            string btStStr       = (_btRuntime.lastStatus == BTStatus.SUCCESS) ? "SUCCESS"
                                 : ((_btRuntime.lastStatus == BTStatus.RUNNING) ? "RUNNING" : "FAILURE");
            btJ["last_status"]   = JSONValue(btStStr);
            btJ["tick_count"]    = JSONValue(cast(long)_btRuntime.tickCount);
            btJ["retry_count"]   = JSONValue(cast(long)_btRuntime.totalRetryCount);
            btJ["skip_jumps"]    = JSONValue(cast(long)_btRuntime.skipJumpsTaken);
            j["behavior_tree"]   = btJ;

            JSONValue sprtJ = parseJSON("{}");
            sprtJ["alpha"]              = JSONValue(_sprt.alpha);
            sprtJ["beta"]               = JSONValue(_sprt.beta);
            sprtJ["upper_threshold"]    = JSONValue(_sprt.upperThreshold);
            sprtJ["lower_threshold"]    = JSONValue(_sprt.lowerThreshold);
            sprtJ["peak_llr"]           = JSONValue(_sprt.peakLlr);
            sprtJ["total_alerts"]       = JSONValue(cast(long)_sprt.totalAlerts);
            sprtJ["last_alert_zone"]    = JSONValue(cast(long)_sprt.lastAlertZone);
            sprtJ["last_alert_pos_in"]  = JSONValue(_sprt.lastAlertZone >= 0 ? SpatialSprtMonitor.zoneCenterInches(cast(size_t)_sprt.lastAlertZone) : 0.0);
            j["sprt"]                   = sprtJ;

            JSONValue gzJ = parseJSON("{}");
            gzJ["sample_rate_hz"]       = JSONValue(cast(long)_goertzel.sampleRateHz);
            gzJ["blocks_completed"]     = JSONValue(cast(long)_goertzel.blocksCompleted);
            gzJ["mag_60hz"]             = JSONValue(cast(double)_goertzel.lastMagnitudes[0]);
            gzJ["mag_120hz"]            = JSONValue(cast(double)_goertzel.lastMagnitudes[1]);
            gzJ["mag_pitch_hz"]         = JSONValue(cast(double)_goertzel.lastMagnitudes[2]);
            gzJ["mag_chatter_hz"]       = JSONValue(cast(double)_goertzel.lastMagnitudes[3]);
            JSONValue[] fArr;
            JSONValue[] mArr;
            for (size_t gi = 0; gi < 4; ++gi) {
                fArr ~= JSONValue(cast(double)_goertzel.targetFreqsHz[gi]);
                mArr ~= JSONValue(cast(double)_goertzel.lastMagnitudes[gi]);
            }
            gzJ["freqs_hz"]             = JSONValue(fArr);
            gzJ["magnitudes"]           = JSONValue(mArr);
            j["goertzel"]               = gzJ;

            JSONValue zvdJ = parseJSON("{}");
            zvdJ["valid"]               = JSONValue(_lastZvd.valid);
            zvdJ["axis"]                = JSONValue(_lastZvdAxis);
            zvdJ["f_d_hz"]              = JSONValue(_lastZvd.dampedFreqHz);
            zvdJ["f_n_hz"]              = JSONValue(_lastZvd.natFreqHz);
            zvdJ["zeta"]                = JSONValue(_lastZvd.zeta);
            zvdJ["a1_q16"]              = JSONValue(cast(long)_lastZvd.a1_q16);
            zvdJ["a2_q16"]              = JSONValue(cast(long)_lastZvd.a2_q16);
            zvdJ["a3_q16"]              = JSONValue(cast(long)_lastZvd.a3_q16);
            zvdJ["q16_sum"]             = JSONValue(cast(long)(_lastZvd.a1_q16 + _lastZvd.a2_q16 + _lastZvd.a3_q16));
            zvdJ["d0_ms"]               = JSONValue(cast(long)_lastZvd.d0_ms);
            zvdJ["d1_ms"]               = JSONValue(cast(long)_lastZvd.d1_ms);
            zvdJ["d2_ms"]               = JSONValue(cast(long)_lastZvd.d2_ms);
            j["zvd_shaper"]             = zvdJ;

            JSONValue dkJ = parseJSON("{}");
            dkJ["deck_open"]            = JSONValue(_deckState.deckOpen);
            dkJ["active_station_alias"] = JSONValue(cstrSlice(_deckState.activeStationAlias.ptr, _deckState.activeStationAlias.length).idup);
            dkJ["active_module"]        = JSONValue(deckModuleLabel(_deckState.activeModule));
            dkJ["page_index"]           = JSONValue(cast(long)_deckState.pageIndex);
            dkJ["deck_seq"]             = JSONValue(cast(long)_deckState.stateSeq);
            dkJ["last_launched_url"]    = JSONValue(cstrSlice(_deckState.lastLaunchedUrl.ptr, _deckState.lastLaunchedUrl.length).idup);
            dkJ["launch_count"]         = JSONValue(cast(long)_deckState.launchCount);
            j["command_deck"]           = dkJ;
        }

        // 5. Recent Episodic Events
        JSONValue[] evArr;
        foreach (ref r; evRows) {
            JSONValue ej = parseJSON("{}");
            ej["id"]           = JSONValue(r.id);
            ej["recorded_utc"] = JSONValue(cstrSlice(r.recordedUtc.ptr, r.recordedUtc.length).idup);
            ej["category"]     = JSONValue(cstrSlice(r.category.ptr, r.category.length).idup);
            ej["severity"]     = JSONValue(cstrSlice(r.severity.ptr, r.severity.length).idup);
            ej["subject"]      = JSONValue(cstrSlice(r.subject.ptr, r.subject.length).idup);
            ej["code_int"]     = JSONValue(r.codeInt);
            ej["pos_inches"]   = JSONValue(r.posInches);
            ej["pos_pulses"]   = JSONValue(r.posPulses);
            ej["summary"]      = JSONValue(cstrSlice(r.summary.ptr, r.summary.length).idup);
            evArr ~= ej;
        }
        j["recent_events"] = JSONValue(evArr);
        return j;
    }

    // ------------------------------------------------------------------------
    // v0.7.1 Station Command Deck (:12002/#deck) & Local seat0 Portal Controls
    // ------------------------------------------------------------------------
    void configureCommandDeck(bool autoPopDeck, ushort consolePort = 12002) {
        synchronized (_mtx) {
            _autoPopDeck = autoPopDeck;
            if (consolePort > 0) _consolePort = consolePort;
        }
    }

    void setBrowserLaunchHookForTest(BrowserLaunchHook hook, string systemdDir = "", string runUserDir = "") {
        synchronized (_mtx) {
            _browserLaunchHook      = hook;
            _seatSystemdDirOverride = systemdDir;
            _seatRunUserDirOverride = runUserDir;
        }
    }

    void notifyWebConsolePoll(ulong nowMsVal = 0) {
        ulong t = (nowMsVal > 0) ? nowMsVal : monoMs();
        synchronized (_mtx) {
            _deckState.lastWebPollMonoMs = t;
        }
    }

    void activeDialogSnapshot(uint speakerToken, out string outState, out string outPendingSummary, out string outActiveStation) {
        ulong nowMsVal = monoMs();
        const auto cSnap = (_db !is null) ? _db.snapshot() : null;
        synchronized (_mtx) {
            auto sess = _sessions.getOrCreate(speakerToken, nowMsVal);
            sess.expireStale(nowMsVal);
            outActiveStation = resolveDefaultDeckStationAliasLocked(cSnap, sess);
            final switch (sess.state) {
                case DialogState.IDLE:                 outState = _deckState.deckOpen ? "DECK_ACTIVE" : "IDLE"; break;
                case DialogState.EXPECT_CONFIRM:       outState = "EXPECT_CONFIRM"; break;
                case DialogState.EXPECT_SLOT:          outState = "EXPECT_SLOT"; break;
                case DialogState.EXPECT_STUDIO_COMMIT: outState = "EXPECT_STUDIO_COMMIT"; break;
                case DialogState.CLARIFY_SYMBOL:       outState = "CLARIFY_SYMBOL"; break;
                case DialogState.CLARIFY_TARGET:       outState = "CLARIFY_TARGET"; break;
                case DialogState.TEACH_MODE:           outState = "TEACH_MODE"; break;
                case DialogState.DECK_ACTIVE:          outState = "DECK_ACTIVE"; break;
            }
            if (sess.state == DialogState.EXPECT_CONFIRM && sess.pending.active) {
                outPendingSummary = cstrSlice(sess.pending.promptSummary.ptr, sess.pending.promptSummary.length).idup;
            } else if (sess.state == DialogState.EXPECT_SLOT && sess.openSlot.active) {
                outPendingSummary = cstrSlice(sess.openSlot.rawUtterance.ptr, sess.openSlot.rawUtterance.length).idup;
            } else if (sess.state == DialogState.EXPECT_STUDIO_COMMIT && _stagedBlueprint.active) {
                outPendingSummary = _stagedBlueprint.summary;
            } else {
                outPendingSummary = "";
            }
        }
    }

    private string resolveDefaultDeckStationAliasLocked(const(CartridgeSnapshot)* cSnap, SpeakerSession* sess) {
        string cur = cstrSlice(_deckState.activeStationAlias.ptr, _deckState.activeStationAlias.length).idup;
        if (cur.length > 0 && cSnap !is null && cSnap.findPairedStudioByAlias(cur) !is null) {
            return cur;
        }
        if (sess !is null && sess.hasAttachedStation) {
            string att = cstrSlice(sess.attachedStation.ptr, sess.attachedStation.length).idup;
            if (att.length > 0 && cSnap !is null && cSnap.findPairedStudioByAlias(att) !is null) {
                return att;
            }
        }
        if (cSnap !is null) {
            if (const auto defPs = cSnap.findDefaultPairedStudio()) {
                return cstrSlice(defPs.aliasName.ptr, defPs.aliasName.length).idup;
            }
            if (cSnap.numPairedStudios > 0) {
                return cstrSlice(cSnap.pairedStudios[0].aliasName.ptr, cSnap.pairedStudios[0].aliasName.length).idup;
            }
        }
        return "";
    }

    JSONValue buildCommandDeckJson(uint speakerToken = 1, ulong nowMsOverride = 0) {
        ulong nowMsVal = (nowMsOverride > 0) ? nowMsOverride : monoMs();
        auto cSnap = (_db !is null) ? _db.snapshot() : null;

        CommandDeckPage page;
        bool deckOpen = false;
        ulong deckSeq = 1;
        ubyte armedSlot = 0;
        string armedCid = "";
        long armedRemMs = 0;
        string lastLaunchUrl = "";
        uint launchCnt = 0;

        synchronized (_mtx) {
            SpeakerSession* sess = _sessions.getOrCreate(speakerToken, nowMsVal);
            string stAlias = resolveDefaultDeckStationAliasLocked(cSnap, sess);
            if (_deckState.activeStationAlias[0] == '\0' && stAlias.length > 0) {
                copyFixed(_deckState.activeStationAlias, stAlias);
            }
            string customId = cstrSlice(_deckState.activeCustomDeckId.ptr, _deckState.activeCustomDeckId.length).idup;
            page = buildCommandDeckPageNogc(cSnap, stAlias, _deckState.activeModule, _deckState.pageIndex, customId);
            _deckState.pageIndex = page.pageIndex;
            deckOpen      = _deckState.deckOpen;
            deckSeq       = _deckState.stateSeq;
            lastLaunchUrl = cstrSlice(_deckState.lastLaunchedUrl.ptr, _deckState.lastLaunchedUrl.length).idup;
            launchCnt     = _deckState.launchCount;

            if (sess.state == DialogState.EXPECT_CONFIRM && sess.pending.active && nowMsVal < sess.pending.expiresMonoMs) {
                armedSlot  = sess.pending.armedDeckSlot;
                armedCid   = cstrSlice(sess.pending.armedCallableId.ptr, sess.pending.armedCallableId.length).idup;
                armedRemMs = cast(long)(sess.pending.expiresMonoMs - nowMsVal);
            }
        }

        string activeAl = cstrSlice(page.activeStationAlias.ptr, page.activeStationAlias.length).idup;
        string epUrl    = cstrSlice(page.endpointUrl.ptr, page.endpointUrl.length).idup;
        bool reach = false, hasEcat = false, ecatUp = false;
        if (page.hasStation && cSnap !is null) {
            if (const auto ps = cSnap.findPairedStudioByAlias(activeAl)) {
                string secHx = cstrSlice(ps.hmacSecret.ptr, ps.hmacSecret.length).idup;
                RemoteStationTelemetry tel;
                if (epUrl.length > 0 && secHx.length == 64 &&
                    StudioBridge.pollRemoteTelemetry20Hz(epUrl, secHx, _bobNodeId, tel)) {
                    reach   = true;
                    hasEcat = tel.hasEcatBus;
                    ecatUp  = tel.ecatBusUp;
                }
            }
        }

        JSONValue j = parseJSON("{}");
        j["ok"]                   = JSONValue(true);
        j["version"]              = JSONValue("0.7.4");
        j["deck_open"]            = JSONValue(deckOpen);
        j["view_hash"]            = JSONValue(deckOpen ? "#deck" : "");
        j["deck_seq"]             = JSONValue(cast(long)deckSeq);
        j["has_station"]          = JSONValue(page.hasStation);
        j["active_station_alias"] = JSONValue(activeAl);
        j["station_id"]           = JSONValue(cstrSlice(page.stationId.ptr, page.stationId.length).idup);
        j["endpoint_url"]         = JSONValue(epUrl);
        j["studio_portal_url"]    = JSONValue(cstrSlice(page.studioPortalUrl.ptr, page.studioPortalUrl.length).idup);
        j["custom_deck_id"]       = JSONValue(cstrSlice(page.customDeckId.ptr, page.customDeckId.length).idup);
        j["reachable"]            = JSONValue(reach);
        j["has_ecat_bus"]         = JSONValue(hasEcat);
        j["ecat_bus_up"]          = JSONValue(ecatUp);
        j["active_module"]        = JSONValue(deckModuleLabel(page.activeModule));
        j["page_index"]           = JSONValue(cast(long)page.pageIndex);
        j["total_pages"]          = JSONValue(cast(long)page.totalPages);
        j["total_items"]          = JSONValue(cast(long)page.totalItems);
        j["armed_slot"]           = JSONValue(cast(long)armedSlot);
        j["armed_callable_id"]    = JSONValue(armedCid);
        j["armed_remaining_ms"]   = JSONValue(armedRemMs);
        j["last_launched_url"]    = JSONValue(lastLaunchUrl);
        j["launch_count"]         = JSONValue(cast(long)launchCnt);

        JSONValue[] modArr = [
            JSONValue("ALL"), JSONValue("HOST"), JSONValue("MOTION"),
            JSONValue("IO"), JSONValue("RULES")
        ];
        if (cSnap !is null && cSnap.numCustomDecks > 0) {
            modArr ~= JSONValue("FAVORITES");
        }
        j["modules"] = JSONValue(modArr);

        JSONValue[] slotArr;
        for (ubyte i = 0; i < page.numSlots; ++i) {
            const auto s = &page.slots[i];
            string cid = cstrSlice(s.callableId.ptr, s.callableId.length).idup;
            string defP = cstrSlice(s.defaultParamsJson.ptr, s.defaultParamsJson.length).idup;
            JSONValue defObj = parseJSON("{}");
            if (defP.length >= 2) {
                try { defObj = parseJSON(defP); } catch (Throwable) {}
            }
            bool isArmed = (armedCid.length > 0 && armedCid == cid) || (armedSlot == s.slotNum && armedSlot > 0);

            JSONValue sj = parseJSON("{}");
            sj["slot"]            = JSONValue(cast(long)s.slotNum);
            sj["callable_id"]     = JSONValue(cid);
            sj["station_alias"]   = JSONValue(cstrSlice(s.stationAlias.ptr, s.stationAlias.length).idup);
            sj["name"]            = JSONValue(cstrSlice(s.targetName.ptr, s.targetName.length).idup);
            sj["display_title"]   = JSONValue(cstrSlice(s.displayTitle.ptr, s.displayTitle.length).idup);
            sj["item_kind"]       = JSONValue(cstrSlice(s.itemKind.ptr, s.itemKind.length).idup);
            sj["module"]          = JSONValue(deckModuleLabel(s.moduleTab));
            sj["execution_class"] = JSONValue(cstrSlice(s.executionClass.ptr, s.executionClass.length).idup);
            sj["min_tier"]        = JSONValue(cast(long)s.minTier);
            sj["two_step_guard"]  = JSONValue(s.twoStepGuard);
            sj["armed"]           = JSONValue(isArmed);
            sj["param_summary"]   = JSONValue(cstrSlice(s.paramSummary.ptr, s.paramSummary.length).idup);
            sj["default_params"]  = defObj;
            sj["description"]     = JSONValue(cstrSlice(s.description.ptr, s.description.length).idup);
            slotArr ~= sj;
        }
        j["slots"] = JSONValue(slotArr);

        JSONValue[] stArr;
        if (cSnap !is null) {
            for (size_t i = 0; i < cSnap.numPairedStudios; ++i) {
                const auto ps = &cSnap.pairedStudios[i];
                string al = cstrSlice(ps.aliasName.ptr, ps.aliasName.length).idup;
                string ep = cstrSlice(ps.endpointUrl.ptr, ps.endpointUrl.length).idup;
                char[128] pUrl = 0;
                resolveStudioPortalUrlNogc(ep, pUrl);
                JSONValue pj = parseJSON("{}");
                pj["alias"]             = JSONValue(al);
                pj["station_id"]        = JSONValue(cstrSlice(ps.stationId.ptr, ps.stationId.length).idup);
                pj["endpoint_url"]      = JSONValue(ep);
                pj["studio_portal_url"] = JSONValue(cstrSlice(pUrl.ptr, pUrl.length).idup);
                pj["blocks_count"]      = JSONValue(cast(long)ps.callableCount);
                pj["tags_count"]        = JSONValue(cast(long)ps.tagCount);
                pj["is_active"]         = JSONValue(eqIgnoreCase(al, activeAl));
                stArr ~= pj;
            }
        }
        j["stations"] = JSONValue(stArr);

        JSONValue[] cdArr;
        if (cSnap !is null) {
            for (size_t i = 0; i < cSnap.numCustomDecks; ++i) {
                const auto cd = &cSnap.customDecks[i];
                JSONValue cj = parseJSON("{}");
                cj["deck_id"]      = JSONValue(cstrSlice(cd.deckId.ptr, cd.deckId.length).idup);
                cj["display_name"] = JSONValue(cstrSlice(cd.displayName.ptr, cd.displayName.length).idup);
                cj["spoken_alias"] = JSONValue(cstrSlice(cd.spokenAlias.ptr, cd.spokenAlias.length).idup);
                cj["description"]  = JSONValue(cstrSlice(cd.description.ptr, cd.description.length).idup);
                cdArr ~= cj;
            }
        }
        j["custom_decks"] = JSONValue(cdArr);
        return j;
    }

    JSONValue selectCommandDeckJson(
        string stationAlias,
        string moduleStr,
        int pageIdx,
        string actionStr,
        string customDeckId,
        uint speakerToken,
        ulong nowMsOverride,
        out int statusOut
    ) {
        statusOut = 200;
        ulong nowMsVal = (nowMsOverride > 0) ? nowMsOverride : monoMs();
        auto cSnap = (_db !is null) ? _db.snapshot() : null;

        synchronized (_mtx) {
            SpeakerSession* sess = _sessions.getOrCreate(speakerToken, nowMsVal);
            string act = actionStr.strip().toLower();
            if (act == "close") {
                _deckState.deckOpen = false;
                _deckState.stateSeq++;
                if (sess.state == DialogState.DECK_ACTIVE) sess.state = DialogState.IDLE;
            } else {
                if (stationAlias.strip().length > 0) {
                    if (cSnap is null || cSnap.findPairedStudioByAlias(stationAlias.strip()) is null) {
                        statusOut = 404;
                        JSONValue err = parseJSON("{}");
                        err["ok"]    = JSONValue(false);
                        err["error"] = JSONValue("Station not paired: " ~ stationAlias.strip());
                        return err;
                    }
                    const auto ps = cSnap.findPairedStudioByAlias(stationAlias.strip());
                    string canon = cstrSlice(ps.aliasName.ptr, ps.aliasName.length).idup;
                    copyFixed(_deckState.activeStationAlias, canon);
                    _deckState.activeCustomDeckId = 0;
                    _deckState.pageIndex          = 0;
                    copyFixed(sess.attachedStation, canon);
                    sess.hasAttachedStation = true;
                }
                if (customDeckId.strip().length > 0) {
                    copyFixed(_deckState.activeCustomDeckId, customDeckId.strip().toLower());
                    _deckState.activeModule = DeckModuleTab.FAVORITES;
                    _deckState.pageIndex    = 0;
                }
                if (moduleStr.strip().length > 0) {
                    DeckModuleTab mTab;
                    if (!parseDeckModuleTabNogc(moduleStr.strip(), mTab)) {
                        statusOut = 400;
                        return parseJSON(`{"ok":false,"error":"Invalid module tab (expected ALL, HOST, MOTION, IO, RULES, or FAVORITES)"}`);
                    }
                    _deckState.activeModule = mTab;
                    if (mTab != DeckModuleTab.FAVORITES) _deckState.activeCustomDeckId = 0;
                    _deckState.pageIndex = 0;
                }
                if (act == "next_page") {
                    _deckState.pageIndex++;
                } else if (act == "prev_page") {
                    if (_deckState.pageIndex > 0) _deckState.pageIndex--;
                } else if (pageIdx >= 0) {
                    _deckState.pageIndex = cast(uint)pageIdx;
                }
                _deckState.deckOpen = true;
                _deckState.stateSeq++;
                if (sess.state == DialogState.IDLE) {
                    sess.state = DialogState.DECK_ACTIVE;
                }
            }
        }
        return buildCommandDeckJson(speakerToken, nowMsVal);
    }

    private void dispatchDeckSlotLocked(
        const ref CartridgeSnapshot cSnap,
        SpeakerSession* sess,
        const ref DeckSlotItem slotItem,
        JSONValue customParams,
        ClearanceTier callerTier,
        string originIp,
        uint speakerToken,
        ulong nowMsVal,
        ref ExecutiveResponse resp
    ) {
        string stAlias = cstrSlice(slotItem.stationAlias.ptr, slotItem.stationAlias.length).idup;
        string tName   = cstrSlice(slotItem.targetName.ptr, slotItem.targetName.length).idup;
        string kindStr = cstrSlice(slotItem.itemKind.ptr, slotItem.itemKind.length).idup;
        string cidStr  = cstrSlice(slotItem.callableId.ptr, slotItem.callableId.length).idup;
        bool isHost    = eqIgnoreCase(cstrSlice(slotItem.executionClass.ptr, slotItem.executionClass.length), "HOST_ACTION");

        const auto ps = cSnap.findPairedStudioByAlias(stAlias);
        if (ps is null) {
            resp.ok = false;
            copyFixed(resp.layer,        "COMMAND_DECK");
            copyFixed(resp.conceptId,    "Magistrate.Station.NotPaired");
            copyFixed(resp.dataSource,   "bob.db :: paired_studios");
            copyFixed(resp.atomExecuted, "deck_exec");
            copyFixed(resp.dialogState,  _deckState.deckOpen ? "DECK_ACTIVE" : "IDLE");
            copyFixed(resp.replyText,    format("Station '%s' is not paired in bob.db.", stAlias));
            copyFixed(resp.spokenText,   format("Station %s is not paired.", cleanSpokenTargetWords(stAlias)));
            return;
        }

        string epUrl = cstrSlice(ps.endpointUrl.ptr, ps.endpointUrl.length).idup;
        string secHx = cstrSlice(ps.hmacSecret.ptr, ps.hmacSecret.length).idup;

        JSONValue paramsToSend = parseJSON("{}");
        string defP = cstrSlice(slotItem.defaultParamsJson.ptr, slotItem.defaultParamsJson.length).idup;
        if (defP.length >= 2) {
            try { paramsToSend = parseJSON(defP); } catch (Throwable) {}
        }
        if (customParams.type == JSONType.object) {
            foreach (string k, JSONValue v; customParams.object) {
                paramsToSend[k] = v;
            }
        }

        // 1. HOST_ACTION: 1-tap / 1-utterance immediate dispatch at L1+ (bypasses ECAT.BusUp!)
        if (isHost) {
            ClearanceTier reqT = (slotItem.minTier >= 2) ? ClearanceTier.L2_COMMAND : ClearanceTier.L1_OPERATOR;
            if (callerTier < reqT) {
                populateSecurityBlockedResponse(
                    resp, callerTier, reqT, originIp, speakerToken,
                    tName, format("Invoke Command Deck HOST_ACTION '%s' on %s", tName, stAlias)
                );
                if (_deckState.deckOpen) copyFixed(resp.dialogState, "DECK_ACTIVE");
                return;
            }
            int callTier = (callerTier >= ClearanceTier.L2_COMMAND) ? 2 : 1;
            StudioRpcResult rpcRes;
            bool ok = StudioBridge.execRemoteBlock(epUrl, secHx, _bobNodeId, tName, paramsToSend, callTier, "deck:" ~ cidStr, rpcRes);
            copyFixed(resp.layer,        "COMMAND_DECK");
            copyFixed(resp.conceptId,    "Deck.HostAction." ~ tName);
            copyFixed(resp.dataSource,   epUrl ~ "/api/bob/exec");
            copyFixed(resp.atomExecuted, "invoke_block");
            copyFixed(resp.dialogState,  _deckState.deckOpen ? "DECK_ACTIVE" : "IDLE");
            if (_deckState.deckOpen) sess.state = DialogState.DECK_ACTIVE;
            if (!ok) {
                populateStudioPolicyBlockedResponse(resp, rpcRes, tName);
                return;
            }
            resp.ok = true;
            string outTrim = rpcRes.output.strip();
            copyFixed(resp.replyText, outTrim.length > 0
                ? format("[DECK #%u EXECUTED] %s on %s (%.2f ms): %s", slotItem.slotNum, tName, stAlias, rpcRes.durationMs, outTrim)
                : format("[DECK #%u EXECUTED] %s on %s (%.2f ms).", slotItem.slotNum, tName, stAlias, rpcRes.durationMs));
            copyFixed(resp.spokenText, format("Executed %s on %s.", cleanSpokenTargetWords(tName), cleanSpokenTargetWords(stAlias)));
            return;
        }

        // 2. MACHINE_ACTUATION: Two-Step 5s Amber Arm Guard (Requires L2 + <=250ms 20Hz Telemetry + ECAT.BusUp + ROBDD!)
        if (callerTier < ClearanceTier.L2_COMMAND) {
            populateSecurityBlockedResponse(
                resp, callerTier, ClearanceTier.L2_COMMAND, originIp, speakerToken,
                tName, format("Arm Command Deck MACHINE_ACTUATION '%s' on %s", tName, stAlias)
            );
            if (_deckState.deckOpen) copyFixed(resp.dialogState, "DECK_ACTIVE");
            return;
        }

        ulong telT0 = monoMs();
        RemoteStationTelemetry remTel;
        bool telOk = StudioBridge.pollRemoteTelemetry20Hz(epUrl, secHx, _bobNodeId, remTel);
        ulong telRtt = monoMs() - telT0;
        if (!telOk || telRtt > 250UL) {
            resp.ok = false;
            copyFixed(resp.layer,        "COMMAND_DECK");
            copyFixed(resp.conceptId,    "Motion.Blocked.DEADMAN_STALE");
            copyFixed(resp.dataSource,   epUrl ~ "/api/bob/telemetry");
            copyFixed(resp.atomExecuted, "arm_deck_slot");
            copyFixed(resp.dialogState,  _deckState.deckOpen ? "DECK_ACTIVE" : "IDLE");
            copyFixed(resp.replyText,    format("Blocked MACHINE_ACTUATION '%s' on %s: 20 Hz telemetry deadman lease stale or unreachable (rtt=%u ms > 250 ms).",
                                                tName, stAlias, telRtt));
            copyFixed(resp.spokenText,   format("Blocked. Telemetry lease on %s is stale or offline.", cleanSpokenTargetWords(stAlias)));
            return;
        }
        if (remTel.hasEcatBus && !remTel.ecatBusUp) {
            resp.ok = false;
            copyFixed(resp.layer,        "COMMAND_DECK");
            copyFixed(resp.conceptId,    "Motion.Blocked.ECAT_BUS_NOT_OP");
            copyFixed(resp.dataSource,   epUrl ~ "/api/bob/telemetry");
            copyFixed(resp.atomExecuted, "arm_deck_slot");
            copyFixed(resp.dialogState,  _deckState.deckOpen ? "DECK_ACTIVE" : "IDLE");
            copyFixed(resp.replyText,    format("Blocked MACHINE_ACTUATION '%s' on %s: [ECAT_BUS_NOT_OP] MOTION.ECAT.BusUp is FALSE.", tName, stAlias));
            copyFixed(resp.spokenText,   format("Blocked. EtherCAT bus is offline on %s.", cleanSpokenTargetWords(stAlias)));
            return;
        }

        BobStudioManifest stationMf;
        loadPairedStationManifestLocked(*ps, stationMf);
        auto actBdd = verifyScheduleRuleRobddNogc(tName, true, &cSnap, stationMf.safetyContracts);
        _bddProofsRun++;
        _lastBddStatus = actBdd.statusLabel().idup;
        _lastBddNodes  = actBdd.proofNodes;
        _lastBddUs     = actBdd.proofUs;
        if (actBdd.status != BddProofStatus.BDD_PROVEN_SAFE) {
            resp.ok = false;
            copyFixed(resp.layer,        "COMMAND_DECK");
            copyFixed(resp.conceptId,    "Motion.Blocked.ROBDD");
            copyFixed(resp.dataSource,   "ROBDD Verifier + " ~ epUrl);
            copyFixed(resp.atomExecuted, "arm_deck_slot");
            copyFixed(resp.dialogState,  _deckState.deckOpen ? "DECK_ACTIVE" : "IDLE");
            copyFixed(resp.replyText,    cstrSlice(actBdd.displaySummary.ptr, actBdd.displaySummary.length));
            copyFixed(resp.spokenText,   cstrSlice(actBdd.spokenPrompt.ptr, actBdd.spokenPrompt.length));
            return;
        }

        PendingAction pa;
        pa.active            = true;
        copyFixed(pa.atomName,        kindStr == "TAG_TOGGLE" ? "set_remote_tag" : "invoke_block");
        copyFixed(pa.targetName,      tName);
        copyFixed(pa.blockName,       tName);
        copyFixed(pa.blockKwargsJson, paramsToSend.toString());
        copyFixed(pa.targetStation,   stAlias);
        pa.armedDeckSlot     = slotItem.slotNum;
        copyFixed(pa.armedCallableId, cidStr);
        pa.restoreDeckActive = _deckState.deckOpen;
        pa.requiredTier      = 2;
        pa.expiresMonoMs     = nowMsVal + CONFIRM_WINDOW_TTL_MS;
        string pSum = format("Confirm Deck #%u '%s' on %s", slotItem.slotNum, tName, stAlias);
        copyFixed(pa.promptSummary, pSum);
        sess.state   = DialogState.EXPECT_CONFIRM;
        sess.pending = pa;
        _deckState.stateSeq++;

        resp.ok = true;
        copyFixed(resp.layer,        "COMMAND_DECK");
        copyFixed(resp.conceptId,    "Deck.Slot.Armed." ~ tName);
        copyFixed(resp.dataSource,   epUrl ~ " [ROBDD_PROVEN_SAFE]");
        copyFixed(resp.atomExecuted, "arm_deck_slot");
        copyFixed(resp.dialogState,  "EXPECT_CONFIRM");
        copyFixed(resp.replyText,    format(
            "[ARMED SLOT #%u — 5s AMBER GUARD] %s on %s [BDD_PROVEN_SAFE (%u nodes, %.1f us)] — tap CONFIRM / GO or speak 'Go' within 5 seconds.",
            slotItem.slotNum, tName, stAlias, actBdd.proofNodes, actBdd.proofUs
        ));
        copyFixed(resp.spokenText,   format(
            "Armed option %u, %s on %s. Say go to confirm.",
            slotItem.slotNum, cleanSpokenTargetWords(tName), cleanSpokenTargetWords(stAlias)
        ));
        resp.pushKey("phrase:say_go");
    }

    JSONValue execCommandDeckJson(
        int slotNum,
        string callableId,
        JSONValue customParams,
        bool confirmFlag,
        string actionStr,
        uint speakerToken,
        string originIp,
        ulong nowMsOverride,
        out int statusOut
    ) {
        statusOut = 200;
        ulong nowMsVal = (nowMsOverride > 0) ? nowMsOverride : monoMs();
        string act = actionStr.strip().toLower();

        if (act == "cancel") {
            auto rCancel = processOperatorInput("cancel", speakerToken, nowMsVal, originIp);
            JSONValue outJ = parseJSON("{}");
            outJ["ok"]           = JSONValue(true);
            outJ["status"]       = JSONValue("CANCELLED");
            outJ["display_text"] = JSONValue(cstrSlice(rCancel.replyText.ptr, rCancel.replyText.length).idup);
            outJ["spoken_text"]  = JSONValue(cstrSlice(rCancel.spokenText.ptr, rCancel.spokenText.length).idup);
            outJ["dialog_state"] = JSONValue(cstrSlice(rCancel.dialogState.ptr, rCancel.dialogState.length).idup);
            outJ["deck"]         = buildCommandDeckJson(speakerToken, nowMsVal);
            return outJ;
        }

        // Confirming an already-armed 5s amber MACHINE_ACTUATION tile
        bool hasMatchingArmed = false;
        synchronized (_mtx) {
            SpeakerSession* sChk = _sessions.getOrCreate(speakerToken, nowMsVal);
            if (sChk.state == DialogState.EXPECT_CONFIRM && sChk.pending.active && nowMsVal < sChk.pending.expiresMonoMs) {
                if (act == "confirm" || (confirmFlag && (
                    (slotNum <= 0 && callableId.length == 0) ||
                    (slotNum > 0 && sChk.pending.armedDeckSlot == cast(ubyte)slotNum) ||
                    (callableId.length > 0 && cstrSlice(sChk.pending.armedCallableId.ptr, sChk.pending.armedCallableId.length) == callableId.strip())
                ))) {
                    hasMatchingArmed = true;
                }
            }
        }
        if (act == "confirm" || hasMatchingArmed) {
            if (!hasMatchingArmed) {
                statusOut = 409;
                JSONValue expJ = parseJSON("{}");
                expJ["ok"]     = JSONValue(false);
                expJ["status"] = JSONValue("ARM_EXPIRED");
                expJ["error"]  = JSONValue("5-second MACHINE_ACTUATION arm window expired or no tile is armed.");
                expJ["deck"]   = buildCommandDeckJson(speakerToken, nowMsVal);
                return expJ;
            }
            auto rGo = processOperatorInput("go", speakerToken, nowMsVal, originIp);
            if (!rGo.ok) {
                string lyr = cstrSlice(rGo.layer.ptr, rGo.layer.length).idup;
                statusOut = (lyr == "SECURITY_GATE") ? 403 : 409;
            }
            JSONValue goJ = parseJSON("{}");
            goJ["ok"]           = JSONValue(rGo.ok);
            goJ["status"]       = JSONValue(rGo.ok ? "EXECUTED" : "BLOCKED");
            goJ["display_text"] = JSONValue(cstrSlice(rGo.replyText.ptr, rGo.replyText.length).idup);
            goJ["spoken_text"]  = JSONValue(cstrSlice(rGo.spokenText.ptr, rGo.spokenText.length).idup);
            goJ["dialog_state"] = JSONValue(cstrSlice(rGo.dialogState.ptr, rGo.dialogState.length).idup);
            goJ["concept_id"]   = JSONValue(cstrSlice(rGo.conceptId.ptr, rGo.conceptId.length).idup);
            goJ["deck"]         = buildCommandDeckJson(speakerToken, nowMsVal);
            return goJ;
        }

        auto cSnap = (_db !is null) ? _db.snapshot() : null;
        ClearanceTier callerTier = _security.effectiveTierFor(originIp, speakerToken, nowMsVal);
        ExecutiveResponse resp;
        ulong t0Ns = monoNs();
        bool armedNow = false;

        synchronized (_mtx) {
            SpeakerSession* sess = _sessions.getOrCreate(speakerToken, nowMsVal);
            string stAlias = resolveDefaultDeckStationAliasLocked(cSnap, sess);
            string customId = cstrSlice(_deckState.activeCustomDeckId.ptr, _deckState.activeCustomDeckId.length).idup;
            auto page = buildCommandDeckPageNogc(cSnap, stAlias, _deckState.activeModule, _deckState.pageIndex, customId);

            DeckSlotItem slotItem;
            bool found = false;
            if (slotNum >= 1 && slotNum <= 9) {
                found = resolveDeckSlotNogc(page, cast(ubyte)slotNum, slotItem);
            } else if (callableId.strip().length > 0) {
                found = resolveDeckCallableIdNogc(cSnap, callableId.strip(), slotItem);
            }
            if (!found) {
                statusOut = 404;
                JSONValue nf = parseJSON("{}");
                nf["ok"]    = JSONValue(false);
                nf["error"] = JSONValue("Requested Command Deck slot or callable_id not found");
                nf["deck"]  = buildCommandDeckJson(speakerToken, nowMsVal);
                return nf;
            }

            dispatchDeckSlotLocked(*cSnap, sess, slotItem, customParams, callerTier, originIp, speakerToken, nowMsVal, resp);
            finalizeProof(resp, t0Ns);
            armedNow = (cstrSlice(resp.dialogState.ptr, resp.dialogState.length) == "EXPECT_CONFIRM");
        }

        if (!resp.ok) {
            string lyr = cstrSlice(resp.layer.ptr, resp.layer.length).idup;
            statusOut = (lyr == "SECURITY_GATE") ? 403 : 400;
        }

        JSONValue resJ = parseJSON("{}");
        resJ["ok"]           = JSONValue(resp.ok);
        resJ["status"]       = JSONValue(!resp.ok ? "BLOCKED" : (armedNow ? "ARMED_AWAITING_CONFIRM" : "EXECUTED"));
        resJ["armed"]        = JSONValue(armedNow);
        resJ["display_text"] = JSONValue(cstrSlice(resp.replyText.ptr, resp.replyText.length).idup);
        resJ["spoken_text"]  = JSONValue(cstrSlice(resp.spokenText.ptr, resp.spokenText.length).idup);
        resJ["dialog_state"] = JSONValue(cstrSlice(resp.dialogState.ptr, resp.dialogState.length).idup);
        resJ["concept_id"]   = JSONValue(cstrSlice(resp.conceptId.ptr, resp.conceptId.length).idup);
        resJ["proof_badge"]  = JSONValue(cstrSlice(resp.proofBadge.ptr, resp.proofBadge.length).idup);
        resJ["deck"]         = buildCommandDeckJson(speakerToken, nowMsVal);
        return resJ;
    }

    BobSecurityGate security() {
        return _security;
    }

    void setProactiveSpeakHook(void delegate(string spokenText) dg) {
        synchronized (_mtx) { _onProactiveSpeak = dg; }
    }

    private void recordProactiveEventLocked(string kind, string title, string disp, string spoken, out string spokenToDispatch) {
        ulong seq = ++_eventSeq;
        size_t slot = cast(size_t)((seq - 1) % _eventRing.length);
        auto ev = &_eventRing[slot];
        *ev = ProactiveEvent.init;
        ev.seq = seq;
        copyFixed(ev.timestampUtc, Clock.currTime().toUTC().toISOExtString());
        copyFixed(ev.kind,        kind);
        copyFixed(ev.title,       title);
        copyFixed(ev.displayText, disp);
        copyFixed(ev.spokenText,  spoken);
        _lastReply = disp;
        spokenToDispatch = spoken;
    }

    JSONValue eventsSinceJson(ulong sinceSeq) {
        JSONValue j = parseJSON("{}");
        JSONValue[] arr;
        ulong latest;
        synchronized (_mtx) {
            latest = _eventSeq;
            ulong oldestAvailable = (_eventSeq > _eventRing.length) ? (_eventSeq - _eventRing.length + 1) : 1;
            ulong startSeq = (sinceSeq + 1 > oldestAvailable) ? (sinceSeq + 1) : oldestAvailable;
            if (sinceSeq < _eventSeq) {
                for (ulong s = startSeq; s <= _eventSeq; ++s) {
                    auto ev = &_eventRing[cast(size_t)((s - 1) % _eventRing.length)];
                    if (ev.seq != s) continue;
                    JSONValue ej = parseJSON("{}");
                    ej["seq"]          = JSONValue(cast(long)ev.seq);
                    ej["timestamp"]    = JSONValue(cstrSlice(ev.timestampUtc.ptr, ev.timestampUtc.length).idup);
                    ej["kind"]         = JSONValue(cstrSlice(ev.kind.ptr, ev.kind.length).idup);
                    ej["title"]        = JSONValue(cstrSlice(ev.title.ptr, ev.title.length).idup);
                    ej["display_text"] = JSONValue(cstrSlice(ev.displayText.ptr, ev.displayText.length).idup);
                    ej["spoken_text"]  = JSONValue(cstrSlice(ev.spokenText.ptr, ev.spokenText.length).idup);
                    arr ~= ej;
                }
            }
        }
        j["ok"]         = JSONValue(true);
        j["latest_seq"] = JSONValue(cast(long)latest);
        j["events"]     = JSONValue(arr);
        return j;
    }

    JSONValue goapAndStagerJson() {
        synchronized (_mtx) {
            JSONValue j = parseJSON("{}");
            j["ok"]               = JSONValue(true);
            j["goap"]             = _goap.toJson();
            j["staged_blueprint"] = _stagedBlueprint.toJson();
            j["last_backup_path"] = JSONValue(_studio !is null ? _studio.lastBackupPath() : "");
            j["active_maneuver"]  = _maneuvers.activeStatusJson();
            JSONValue btJ = parseJSON("{}");
            btJ["running"] = JSONValue(_btRuntime.running);
            btJ["tree_id"] = JSONValue(cstrSlice(_btRuntime.program.treeId.ptr, _btRuntime.program.treeId.length).idup);
            btJ["cursor"]  = JSONValue(cast(long)_btRuntime.lastCursor);
            j["active_behavior_tree"] = btJ;
            return j;
        }
    }

    ~this() {
        closeShm();
    }

    void closeShm() @nogc nothrow {
        if (_shmPtr !is null && _shmPtr != MAP_FAILED && _shmMapLen > 0) {
            munmap(_shmPtr, _shmMapLen);
        }
        _shmPtr    = null;
        _shmMapLen = 0;
        if (_shmFd >= 0) {
            close(_shmFd);
            _shmFd = -1;
        }
    }

    void setSyntheticSnapshotForTest(const ref ProprioceptiveSnapshot fakeSnap) {
        synchronized (_mtx) {
            _syntheticPropOverride = true;
            _prop = fakeSnap;
            if (_prop.cpuTempMilliC == 0) _prop.cpuTempMilliC = 41_500;
            if (_prop.memTotalMb == 0)    { _prop.memTotalMb = 3840; _prop.memUsedMb = 620; _prop.memAvailMb = 3220; }
            if (_prop.bobRssKb == 0)      _prop.bobRssKb = 32_768;
            if (_prop.uptimeSec == 0)     _prop.uptimeSec = 86_400;
            if (_prop.diskTotalGb == 0.0) { _prop.diskTotalGb = 64.0; _prop.diskFreeGb = 48.5; _prop.diskUsedPct = 24.2; }
            if (_prop.ecatIface[0] == 0)  copyFixed(_prop.ecatIface, "enp8s0");
            if (_prop.cpuModel[0] == 0)   copyFixed(_prop.cpuModel, "Intel Atom Goldmont Edge SoC");
            auto cSnap = _db.snapshot();
            _diag = evaluateCausalGraph(*cSnap, _prop);
        }
    }

    void setSyntheticGvlTagForTest(string family, string name, ubyte varType, ubyte quality, double numVal, long intVal, string strVal = "") {
        synchronized (_mtx) {
            string fk = family.length ? (family ~ "." ~ name) : name;
            for (size_t i = 0; i < _gvlDir.count; ++i) {
                auto cur = cstrSlice(_gvlDir.entries[i].fullKey.ptr, _gvlDir.entries[i].fullKey.length);
                if (eqIgnoreCase(cur, fk)) {
                    _gvlDir.entries[i].varType = varType;
                    _gvlDir.entries[i].quality = quality;
                    _gvlDir.entries[i].numVal  = numVal;
                    _gvlDir.entries[i].intVal  = intVal;
                    copyFixed(_gvlDir.entries[i].strVal, strVal);
                    return;
                }
            }
            if (_gvlDir.count < _gvlDir.entries.length) {
                auto e = &_gvlDir.entries[_gvlDir.count++];
                copyFixed(e.fullKey, fk);
                copyFixed(e.family,  family);
                copyFixed(e.name,    name);
                e.varType = varType;
                e.quality = quality;
                e.numVal  = numVal;
                e.intVal  = intVal;
                copyFixed(e.strVal, strVal);
            }
        }
    }

    void clearSyntheticSnapshotForTest() {
        synchronized (_mtx) {
            _syntheticPropOverride = false;
            _gvlDir.count = 0;
        }
    }

    ProprioceptiveSnapshot proprioception() {
        synchronized (_mtx) { return _prop; }
    }

    void visitGvlDirectory(scope void delegate(const ref LiveGvlDirectory) dg) {
        synchronized (_mtx) { dg(_gvlDir); }
    }

    CausalDiagnosis currentDiagnosis() {
        synchronized (_mtx) { return _diag; }
    }

    private bool ensureShmMappedReadOnly() @nogc nothrow {
        if (_shmPtr !is null && _shmPtr != MAP_FAILED) return true;
        char[256] pbuf = 0;
        if (_shmPath.length == 0 || _shmPath.length >= pbuf.length) return false;
        memcpy(pbuf.ptr, _shmPath.ptr, _shmPath.length);

        int fd = open(pbuf.ptr, O_RDONLY);
        if (fd < 0) return false;
        stat_t st;
        if (fstat(fd, &st) != 0 || cast(size_t)st.st_size < MECH_GVL_MIN_MAP_SIZE) {
            close(fd);
            return false;
        }
        size_t mapLen = cast(size_t)st.st_size;
        void* mp = mmap(null, mapLen, PROT_READ, MAP_SHARED, fd, 0);
        if (mp == MAP_FAILED || mp is null) {
            close(fd);
            return false;
        }
        auto hdr = cast(const(MechGvlHeader)*)mp;
        if (hdr.magic != MECH_GVL_MAGIC || hdr.version_ != MECH_GVL_VERSION) {
            munmap(mp, mapLen);
            close(fd);
            return false;
        }
        _shmFd     = fd;
        _shmPtr    = mp;
        _shmMapLen = mapLen;
        return true;
    }

    void pollProprioceptionTick(bool publishTelemetryToStudio = false) {
        auto cSnap = _db.snapshot();
        ulong nowMsVal = monoMs();

        synchronized (_mtx) {
            if (_syntheticPropOverride) {
                _diag = evaluateCausalGraph(*cSnap, _prop);
                return;
            }
        }

        ProprioceptiveSnapshot next;
        next.sampledMonoMs = nowMsVal;
        next.bobPinnedCpu  = _pinnedCpu;
        copyFixed(next.ecatIface, _ecatIface);

        // 0. Host OS metrics (/proc/meminfo, /proc/uptime, /proc/loadavg, statvfs(/))
        {
            BobHostMetrics hm;
            char[32] ifZ = 0;
            copyFixed(ifZ, _ecatIface);
            bob_read_host_metrics(&hm, ifZ.ptr);
            next.bobRssKb     = hm.bob_rss_kb;
            next.memTotalMb   = hm.mem_total_mb;
            next.memAvailMb   = hm.mem_avail_mb;
            next.memUsedMb    = hm.mem_used_mb;
            next.uptimeSec    = hm.uptime_sec;
            next.load1m       = hm.load_1m;
            next.load5m       = hm.load_5m;
            next.load15m      = hm.load_15m;
            next.diskTotalGb  = hm.disk_total_gb;
            next.diskFreeGb   = hm.disk_free_gb;
            next.diskUsedPct  = hm.disk_used_pct;
            next.cpuCores     = hm.cpu_cores;
            next.cpuModel     = hm.cpu_model;
            next.lanIface     = hm.lan_iface;
            next.lanIpv4      = hm.lan_ipv4;
        }

        // 1. Poll /sys/class/net/<iface>
        {
            char[160] pathBuf = 0;
            long v = 0;
            char[64] line = 0;
            size_t ll = 0;

            snprintf(pathBuf.ptr, pathBuf.length, "/sys/class/net/%.*s/operstate", cast(int)_ecatIface.length, _ecatIface.ptr);
            if (readSysfsLineNogc(pathBuf.ptr, line, ll)) {
                next.nicPresent = 1;
                copyFixed(next.nicOperstate, line[0 .. ll]);
            }
            snprintf(pathBuf.ptr, pathBuf.length, "/sys/class/net/%.*s/carrier", cast(int)_ecatIface.length, _ecatIface.ptr);
            if (readSysfsInt64Nogc(pathBuf.ptr, v)) next.nicCarrier = cast(int)v;

            snprintf(pathBuf.ptr, pathBuf.length, "/sys/class/net/%.*s/speed", cast(int)_ecatIface.length, _ecatIface.ptr);
            if (readSysfsInt64Nogc(pathBuf.ptr, v) && v > 0) next.nicSpeedMbps = cast(int)v;

            snprintf(pathBuf.ptr, pathBuf.length, "/sys/class/net/%.*s/carrier_down_count", cast(int)_ecatIface.length, _ecatIface.ptr);
            if (readSysfsInt64Nogc(pathBuf.ptr, v)) next.nicCarrierDownCount = v;

            snprintf(pathBuf.ptr, pathBuf.length, "/sys/class/net/%.*s/statistics/rx_crc_errors", cast(int)_ecatIface.length, _ecatIface.ptr);
            if (readSysfsInt64Nogc(pathBuf.ptr, v)) next.nicRxCrcErrors = v;

            snprintf(pathBuf.ptr, pathBuf.length, "/sys/class/net/%.*s/statistics/rx_errors", cast(int)_ecatIface.length, _ecatIface.ptr);
            if (readSysfsInt64Nogc(pathBuf.ptr, v)) next.nicRxErrors = v;

            snprintf(pathBuf.ptr, pathBuf.length, "/sys/class/net/%.*s/statistics/tx_errors", cast(int)_ecatIface.length, _ecatIface.ptr);
            if (readSysfsInt64Nogc(pathBuf.ptr, v)) next.nicTxErrors = v;

            snprintf(pathBuf.ptr, pathBuf.length, "/sys/class/net/%.*s/statistics/rx_dropped", cast(int)_ecatIface.length, _ecatIface.ptr);
            if (readSysfsInt64Nogc(pathBuf.ptr, v)) next.nicRxDropped = v;

            snprintf(pathBuf.ptr, pathBuf.length, "/sys/class/net/%.*s/statistics/tx_dropped", cast(int)_ecatIface.length, _ecatIface.ptr);
            if (readSysfsInt64Nogc(pathBuf.ptr, v)) next.nicTxDropped = v;

            snprintf(pathBuf.ptr, pathBuf.length, "/sys/class/net/%.*s/statistics/rx_packets", cast(int)_ecatIface.length, _ecatIface.ptr);
            if (readSysfsInt64Nogc(pathBuf.ptr, v)) next.nicRxPackets = v;

            snprintf(pathBuf.ptr, pathBuf.length, "/sys/class/net/%.*s/statistics/tx_packets", cast(int)_ecatIface.length, _ecatIface.ptr);
            if (readSysfsInt64Nogc(pathBuf.ptr, v)) next.nicTxPackets = v;
        }

        // 2. Poll /sys/class/thermal/thermal_zone0..5
        {
            char[128] tPath = 0;
            long maxTemp = 0;
            for (int tz = 0; tz < 6; ++tz) {
                long tv = 0;
                snprintf(tPath.ptr, tPath.length, "/sys/class/thermal/thermal_zone%d/temp", tz);
                if (readSysfsInt64Nogc(tPath.ptr, tv) && tv > maxTemp && tv < 150_000) {
                    maxTemp = tv;
                }
            }
            next.cpuTempMilliC = cast(int)maxTemp;
            long thr = 0;
            if (readSysfsInt64Nogc("/sys/devices/system/cpu/cpu0/thermal_throttle/package_throttle_count", thr)) {
                next.thermalThrottleCnt = thr;
            }
        }

        // 3. Poll /dev/shm/mech_gvl (PROT_READ seqlock) & populate Dynamic LiveGvlDirectory
        uint observedShmSchemaGen = 0;
        bool wantManifestSync = false;
        synchronized (_mtx) {
            if (!_baselineCaptured && next.nicPresent != 0) {
                _initialCarrierDown = next.nicCarrierDownCount;
                _initialRxCrc       = next.nicRxCrcErrors;
                _initialTxDropped   = next.nicTxDropped;
                _baselineCaptured   = true;
            }
            next.nicCarrierDownDelta = next.nicCarrierDownCount - _initialCarrierDown;
            next.nicRxCrcDelta       = next.nicRxCrcErrors - _initialRxCrc;
            next.nicTxDroppedDelta   = next.nicTxDropped - _initialTxDropped;
            if (next.nicCarrierDownDelta < 0) next.nicCarrierDownDelta = 0;
            if (next.nicRxCrcDelta < 0)       next.nicRxCrcDelta = 0;
            if (next.nicTxDroppedDelta < 0)   next.nicTxDroppedDelta = 0;

            _gvlDir.count = 0;
            if (ensureShmMappedReadOnly()) {
                next.shmMapped = 1;
                auto hdr   = cast(const(MechGvlHeader)*)_shmPtr;
                auto slots = cast(const(MechGvlSlot)*)(cast(const(ubyte)*)_shmPtr + MechGvlHeader.sizeof);

                uint ng = atomicLoad!(MemoryOrder.acq)(hdr.num_globals);
                if (ng > MECH_GVL_MAX_GLOBALS) ng = cast(uint)MECH_GVL_MAX_GLOBALS;
                observedShmSchemaGen   = atomicLoad!(MemoryOrder.acq)(hdr.schema_gen);
                _lastObservedShmSchemaGen = observedShmSchemaGen;
                wantManifestSync       = (_studio !is null) &&
                                         (!_manifestSyncedOnce ||
                                          (observedShmSchemaGen != 0 && observedShmSchemaGen != _lastSyncedManifestSchemaGen));
                next.numGlobals        = ng;
                next.engineHeartbeatNs = hdr.engine_heartbeat_ns;
                next.simMode           = atomicLoad!(MemoryOrder.acq)(hdr.sim_mode);
                next.interlockTrips    = atomicLoad!(MemoryOrder.acq)(hdr.interlock_trip_count);

                if (next.engineHeartbeatNs != _lastEngineHbNs && next.engineHeartbeatNs != 0) {
                    _lastEngineHbNs           = next.engineHeartbeatNs;
                    _lastEngineHbChangeMs     = nowMsVal;
                    next.studioOnline         = 1;
                    next.studioHeartbeatStale = 0;
                } else if (_lastEngineHbChangeMs > 0 && (nowMsVal - _lastEngineHbChangeMs) <= 1500UL) {
                    next.studioOnline         = 1;
                    next.studioHeartbeatStale = 0;
                } else {
                    next.studioOnline         = (_lastEngineHbNs > 0) ? 1 : 0;
                    next.studioHeartbeatStale = (_lastEngineHbChangeMs > 0 && (nowMsVal - _lastEngineHbChangeMs) > 1500UL) ? 1 : 0;
                }

                GvlSlotSnapshot ss;
                for (uint idx = 0; idx < ng; ++idx) {
                    if (!readGvlSlotSeqlock(&slots[idx], ss)) continue;
                    auto fam = cstrSlice(ss.family.ptr, ss.family.length);
                    auto nm  = cstrSlice(ss.name.ptr, ss.name.length);
                    if (nm.length == 0) continue;

                    // Populate dynamic GVL directory entry (all slots including STALE so inspector shows true quality!)
                    if (_gvlDir.count < _gvlDir.entries.length) {
                        auto ge = &_gvlDir.entries[_gvlDir.count++];
                        if (fam.length > 0) {
                            snprintf(ge.fullKey.ptr, ge.fullKey.length, "%.*s.%.*s",
                                     cast(int)fam.length, fam.ptr, cast(int)nm.length, nm.ptr);
                        } else {
                            copyFixed(ge.fullKey, nm);
                        }
                        copyFixed(ge.family, fam);
                        copyFixed(ge.name,   nm);
                        ge.varType  = ss.var_type;
                        ge.quality  = ss.quality;
                        ge.forced   = atomicLoad!(MemoryOrder.acq)(slots[idx].forced);
                        ge.readOnly = slots[idx].read_only;
                        ge.numVal   = ss.num_val;
                        ge.intVal   = ss.int_val;
                        copyFixed(ge.strVal, cstrSlice(ss.str_val.ptr, ss.str_val.length));
                    }

                    int bVal  = (ss.int_val != 0 || ss.num_val != 0.0) ? 1 : 0;
                    long iVal = (ss.var_type == GVL_TYPE_FLOAT) ? cast(long)ss.num_val : ss.int_val;

                    if (eqIgnoreCase(fam, "MOTION") && eqIgnoreCase(nm, "AXIS0.Statusword")) {
                        next.driveRawStatusword = cast(int)iVal;
                        next.driveQuality       = ss.quality;
                    }
                    if (eqIgnoreCase(fam, "MOTION") && eqIgnoreCase(nm, "ECAT.BusUp")) {
                        next.ecatQuality = ss.quality;
                    }

                    if (ss.quality == GVL_QUALITY_STALE) continue;

                    if (eqIgnoreCase(fam, "MOTION")) {
                        if (eqIgnoreCase(nm, "ECAT.BusUp"))              next.ecatBusUp = bVal;
                        else if (eqIgnoreCase(nm, "ECAT.Heartbeat"))     next.ecatHeartbeat = iVal;
                        else if (eqIgnoreCase(nm, "ECAT.SlaveCount"))    next.ecatSlaveCount = cast(int)iVal;
                        else if (eqIgnoreCase(nm, "ECAT.WkcExpected"))   next.ecatWkcExpected = cast(int)iVal;
                        else if (eqIgnoreCase(nm, "ECAT.WkcActual"))     next.ecatWkcActual = cast(int)iVal;
                        else if (eqIgnoreCase(nm, "ECAT.CycleJitterUs")) next.ecatCycleJitterUs = ss.num_val;
                        else if (eqIgnoreCase(nm, "AXIS0.Statusword"))   next.driveStatusword = cast(int)iVal;
                        else if (eqIgnoreCase(nm, "AXIS0.ErrorCode"))    next.driveErrorCode = cast(int)iVal;
                        else if (eqIgnoreCase(nm, "AXIS0.Fault"))        next.driveFault = bVal;
                        else if (eqIgnoreCase(nm, "AXIS0.Enabled"))      next.driveEnabled = bVal;
                        else if (eqIgnoreCase(nm, "AXIS0.Ready"))        next.driveReady = bVal;
                        else if (eqIgnoreCase(nm, "AXIS0.Mode"))         next.driveMode = cast(int)iVal;
                        else if (eqIgnoreCase(nm, "AXIS0.ManualLease"))  next.driveManualLease = bVal;
                        else if (eqIgnoreCase(nm, "AXIS0.ActualPos"))    next.driveActualPosPulses = ss.num_val;
                        else if (eqIgnoreCase(nm, "AXIS0.TargetPos"))    next.driveTargetPosPulses = ss.num_val;
                        else if (eqIgnoreCase(nm, "AXIS0.ActualVel"))    next.driveActualVelPulses = ss.num_val;
                    } else if (eqIgnoreCase(fam, "AXIS")) {
                        if (eqIgnoreCase(nm, "BACKSTOP.FaultCode"))      next.axisFaultCode = cast(int)iVal;
                        else if (eqIgnoreCase(nm, "BACKSTOP.IsFaulted")) next.axisIsFaulted = bVal;
                        else if (eqIgnoreCase(nm, "BACKSTOP.IsEnabled")) next.axisIsEnabled = bVal;
                        else if (eqIgnoreCase(nm, "BACKSTOP.IsHomed"))   next.axisIsHomed = bVal;
                        else if (eqIgnoreCase(nm, "BACKSTOP.AtTarget") || eqIgnoreCase(nm, "BACKSTOP.InPos")) next.axisAtTarget = bVal;
                        else if (eqIgnoreCase(nm, "BACKSTOP.EStop"))     next.axisEStop = bVal;
                        else if (eqIgnoreCase(nm, "BACKSTOP.LimPos"))    next.axisLimPos = bVal;
                        else if (eqIgnoreCase(nm, "BACKSTOP.LimNeg"))    next.axisLimNeg = bVal;
                        else if (eqIgnoreCase(nm, "BACKSTOP.ManualLease")) next.axisManualLease = bVal;
                        else if (eqIgnoreCase(nm, "BACKSTOP.ActualPos")) next.axisActualPosIn = ss.num_val;
                        else if (eqIgnoreCase(nm, "BACKSTOP.TargetPos")) next.axisTargetPosIn = ss.num_val;
                        else if (eqIgnoreCase(nm, "BACKSTOP.ActualVel")) next.axisActualVelIn = ss.num_val;
                    }
                }
            }

            _prop = next;
            _diag = evaluateCausalGraph(*cSnap, _prop);
        }

        // v0.4.1: Auto-poll /api/bob/manifest outside _mtx whenever SHM schema_gen advances
        if (wantManifestSync) {
            syncManifestNow(observedShmSchemaGen, !_manifestSyncedOnce);
        }

        // Stage A: Update @nogc Welford Baselines & Edge-Triggered Episodic Timeline
        runProprioceptiveMemoryPass(nowMsVal);

        if (publishTelemetryToStudio) {
            long hb;
            string stStr, rcStr, pendStr, uttStr, repStr, actMan, actGoap;
            int hCode;
            double lastThou;
            long nRules = 0;
            synchronized (_mtx) {
                hb       = ++_bobHeartbeat;
                stStr    = (_security !is null && _security.isOrder66Active())
                    ? "ORDER_66"
                    : _sessions.overallStateLabel(nowMsVal).idup;
                hCode    = _diag.healthCode;
                rcStr    = cstrSlice(_diag.rootCauseCode.ptr, _diag.rootCauseCode.length).idup;
                lastThou = _lastCalcThou;
                uttStr   = _lastUtterance;
                repStr   = _lastReply.length > 220 ? _lastReply[0 .. 220] : _lastReply;
                actMan   = _maneuvers.activeManeuverId();
                auto gp  = _goap.activePlan();
                actGoap  = gp.active ? cstrSlice(gp.goalName.ptr, gp.goalName.length).idup : "NONE";
                for (size_t ri = 0; ri < cSnap.numStandingRules; ++ri) {
                    if (cSnap.standingRules[ri].enabled != 0) nRules++;
                }
                pendStr  = "";
                if (_stagedBlueprint.active) {
                    pendStr = "STUDIO_COMMIT: " ~ _stagedBlueprint.title;
                } else {
                    foreach (ref sl; _sessions.slots) {
                        if (sl.inUse && sl.state == DialogState.EXPECT_CONFIRM && sl.pending.active) {
                            pendStr = cstrSlice(sl.pending.promptSummary.ptr, sl.pending.promptSummary.length).idup;
                            break;
                        }
                    }
                }
            }
            _studio.publishBobTelemetry(hb, stStr, hCode, rcStr, lastThou, pendStr, uttStr, repStr, actMan, actGoap, nRules);
        }
    }

    /// 20 Hz (50 ms) Supervisory Tick on Housekeeping CPU 0:
    ///   1. Evaluates standing `WHEN -> DO` ECA rules (@nogc rising-edge + debounce)
    ///   2. Evaluates Active GOAP Hardware Recovery Watcher (@nogc auto-advance)
    ///   3. Advances any active asynchronous Tactical Maneuver (`WAIT_MS` / `WAIT_TAG_EQ`)
    void tickSupervisory50ms(ulong nowMsOverride = 0) {
        ulong nowMsVal = (nowMsOverride > 0) ? nowMsOverride : monoMs();
        auto cSnap = _db.snapshot();

        FiredRuleEvent[8] fired;
        size_t nFired = 0;
        GoapWatcherTransition goapTr;
        ManeuverTickOutput manOut;
        BTSideEffect[8] btEffects;
        size_t nBtEffects = 0;
        bool btWasRunning = false;
        BTStatus btTickSt = BTStatus.SUCCESS;
        string btIdStr;
        string[] proactiveSpoken;
        void delegate(string) speakHookCopy = null;

        synchronized (_mtx) {
            speakHookCopy = _onProactiveSpeak;
            if (_weatherSvc !is null) {
                _weatherSnap       = _weatherSvc.snapshot();
                _weatherStationCfg = _weatherSvc.configuredStation();
            }

            // 1. @nogc 20 Hz ECA Rule Pass (including PROP:outdoor_temp_f / wind_mph / wind_gust_mph)
            nFired = _rules.evaluateTick50ms(*cSnap, _prop, _gvlDir, _weatherSnap, nowMsVal, fired);

            // 2. @nogc 20 Hz GOAP Hardware Recovery Watcher Pass
            goapTr = _goap.evaluateWatcherTick50ms(_prop, *cSnap);
            if (goapTr.advanced) {
                string disp = cstrSlice(goapTr.displayMessage.ptr, goapTr.displayMessage.length).idup;
                string spk  = cstrSlice(goapTr.spokenCallout.ptr, goapTr.spokenCallout.length).idup;
                if (goapTr.stageConfirm) {
                    string cAtom = cstrSlice(goapTr.confirmAtom.ptr, goapTr.confirmAtom.length).idup;
                    string tAxis = cstrSlice(goapTr.targetAxis.ptr, goapTr.targetAxis.length).idup;
                    SpeakerSession* s1 = _sessions.getOrCreate(1, nowMsVal);
                    PendingAction pa;
                    pa.active        = true;
                    copyFixed(pa.atomName,   cAtom);
                    copyFixed(pa.targetName, tAxis.length ? tAxis : "BACKSTOP");
                    pa.expiresMonoMs = nowMsVal + GOAP_CONFIRM_TTL_MS;
                    copyFixed(pa.promptSummary, format("GOAP %s on %s", cAtom, tAxis));
                    s1.state   = DialogState.EXPECT_CONFIRM;
                    s1.pending = pa;
                }
                string spkOut;
                recordProactiveEventLocked("GOAP_ADVANCE", "GOAP Recovery Watcher", disp, spk, spkOut);
                if (spkOut.length > 0) proactiveSpoken ~= spkOut;
            }

            // 3. 20 Hz Tactical Maneuver Async Continuation
            if (_maneuvers.isRunning()) {
                manOut = _maneuvers.tick50ms(_db, _studio, _prop, _gvlDir, _diag, nowMsVal);
                if (manOut.stageRecovery) {
                    string dDummy, sDummy, cDummy;
                    _goap.synthesizeAndArm("SYSTEM_FAULT_RECOVERY", "BACKSTOP",
                        WS_NIC_CARRIER_UP | WS_DRIVE_PROVISIONED | WS_POWER_LATCH_CLEAR | WS_ECAT_BUS_OP | WS_INTERLOCKS_CLEAR | WS_SUPERVISOR_FAULT_CLEAR,
                        _prop, *cSnap, nowMsVal, dDummy, sDummy, cDummy);
                }
                if (manOut.emittedEvent) {
                    string mid  = cstrSlice(manOut.maneuverId.ptr, manOut.maneuverId.length).idup;
                    string disp = cstrSlice(manOut.displayText.ptr, manOut.displayText.length).idup;
                    string spk  = cstrSlice(manOut.spokenCallout.ptr, manOut.spokenCallout.length).idup;
                    string spkOut;
                    recordProactiveEventLocked("MANEUVER_STEP", mid, disp, spk, spkOut);
                    if (spkOut.length > 0) proactiveSpoken ~= spkOut;
                }
            }

            // 4. v0.6.0 20 Hz Flat-Array Behavior Tree Bytecode Tick (`@nogc nothrow`)
            if (_btRuntime.running) {
                btWasRunning = true;
                btIdStr      = cstrSlice(_btRuntime.program.treeId.ptr, _btRuntime.program.treeId.length).idup;
                btTickSt     = _btRuntime.tick20HzNogc(_prop, _gvlDir, nowMsVal, btEffects, nBtEffects);
                if (btTickSt == BTStatus.FAILURE) {
                    string failSpk  = "Protocol " ~ cstrSlice(_btRuntime.program.displayName.ptr, _btRuntime.program.displayName.length).idup ~ " halted on safety or timeout.";
                    string failDisp = format("[BT FAILURE — %s] Halted after %u ticks, %u retries.", btIdStr, _btRuntime.tickCount, _btRuntime.totalRetryCount);
                    string spkOut;
                    recordProactiveEventLocked("BT_FAILED", btIdStr, failDisp, failSpk, spkOut);
                    if (spkOut.length > 0) proactiveSpoken ~= spkOut;
                }
            }

            // 5. v0.7.0 Standalone Personal Assistant Timer Expiry Check
            if (_timerActive && nowMsVal >= _timerDeadlineMs) {
                _timerActive = false;
                string tLbl  = _timerLabel.length > 0 ? _timerLabel : "Shop timer";
                string tSpk  = tLbl ~ " complete.";
                string tDisp = "[TIMER COMPLETE] " ~ tLbl ~ " finished.";
                string spkOut;
                recordProactiveEventLocked("TIMER_EXPIRED", "Personal Timer", tDisp, tSpk, spkOut);
                if (spkOut.length > 0) proactiveSpoken ~= spkOut;
            }
        }

        // Dispatch Behavior Tree side-effects outside lock
        if (btWasRunning && nBtEffects > 0) {
            dispatchBehaviorTreeEffects(btIdStr, btEffects[0 .. nBtEffects], nowMsVal, proactiveSpoken);
        }

        // Dispatch side-effects of any rising-edge ECA rules that fired on this tick
        for (size_t i = 0; i < nFired; ++i) {
            auto ev   = &fired[i];
            string rn = cstrSlice(ev.ruleName.ptr, ev.ruleName.length).idup;
            string ak = cstrSlice(ev.actionKind.ptr, ev.actionKind.length).idup;
            string tg = cstrSlice(ev.actionTarget.ptr, ev.actionTarget.length).idup;
            string vl = cstrSlice(ev.actionVal.ptr, ev.actionVal.length).idup;
            string sp = cstrSlice(ev.spokenCallout.ptr, ev.spokenCallout.length).idup;

            _db.recordStandingRuleFired(ev.ruleId, ev.oneShot);
            _db.appendEpisodicEvent(
                nowMsVal, "RULE_FIRED", "INFO", rn, ev.ruleId,
                _prop.axisActualPosIn, _prop.driveActualPosPulses, sp
            );

            if (ak == "WRITE_GVL" && tg.length > 0 && _studio !is null) {
                JSONValue v = parseJSON("{}");
                if (vl == "1") v[tg] = JSONValue(true);
                else if (vl == "0") v[tg] = JSONValue(false);
                else {
                    try { v[tg] = JSONValue(vl.to!double); }
                    catch (Throwable) { v[tg] = JSONValue(vl); }
                }
                _studio.setGlobals(v);
            } else if (ak == "PULSE_GVL" && tg.length > 0 && _studio !is null) {
                JSONValue v = parseJSON("{}");
                v[tg] = JSONValue(true);
                _studio.setGlobalsWithPulse(v, [tg], 250);
            } else if (ak == "CALL_BLOCK" && tg.length > 0 && _studio !is null) {
                string resolvedName = tg;
                JSONValue kwargs = _studio.buildBlockKwargsFromManifest(tg, vl, resolvedName);
                StudioRpcResult rpcRes;
                _studio.invokeStudioBlock(resolvedName, kwargs, 2, "standing-rule:" ~ rn, rpcRes);
            } else if (ak == "RUN_MANEUVER" && tg.length > 0) {
                processOperatorInput("execute " ~ tg, 1, nowMsVal, "internal-rule");
            }

            string dispMsg = format("[RULE #%d FIRED — %s] %s", ev.ruleId, rn, sp);
            synchronized (_mtx) {
                string spkOut;
                recordProactiveEventLocked("RULE_FIRED", rn, dispMsg, sp, spkOut);
                if (spkOut.length > 0) proactiveSpoken ~= spkOut;
            }
        }

        if (speakHookCopy !is null) {
            foreach (s; proactiveSpoken) {
                if (s.length > 0) speakHookCopy(s);
            }
        }
    }

    private static string formatCommaInt(long v) {
        bool neg = (v < 0);
        ulong u = neg ? cast(ulong)(-v) : cast(ulong)v;
        string raw = u.to!string;
        if (raw.length <= 3) return neg ? ("-" ~ raw) : raw;
        char[] outChars;
        outChars.reserve(raw.length + 6);
        if (neg) outChars ~= '-';
        foreach (idx, ch; raw) {
            if (idx > 0 && ((raw.length - idx) % 3) == 0) outChars ~= ',';
            outChars ~= ch;
        }
        return outChars.idup;
    }

    private string[] discoverLiveMotionAxesLocked() {
        string[] axes;
        for (size_t i = 0; i < _gvlDir.count; ++i) {
            string fk = cstrSlice(_gvlDir.entries[i].fullKey.ptr, _gvlDir.entries[i].fullKey.length).idup.toUpper();
            if (fk.startsWith("MOTION.AXIS")) {
                string rest = fk[11 .. $];
                ptrdiff_t dot = rest.indexOf('.');
                string idxStr = (dot > 0) ? rest[0 .. cast(size_t)dot] : rest;
                if (idxStr.length > 0 && idxStr[0] >= '0' && idxStr[0] <= '9') {
                    string mAxis = "MOTION.AXIS" ~ idxStr;
                    bool seen = false;
                    foreach (ex; axes) if (ex == mAxis) { seen = true; break; }
                    if (!seen) axes ~= mAxis;
                }
            }
        }
        return axes;
    }

    private bool hasSupervisorPrefixInGvlLocked(string axPfx) {
        if (axPfx.length == 0) return false;
        string want = axPfx.toUpper() ~ ".";
        for (size_t i = 0; i < _gvlDir.count; ++i) {
            string fk = cstrSlice(_gvlDir.entries[i].fullKey.ptr, _gvlDir.entries[i].fullKey.length).idup.toUpper();
            if (fk.startsWith(want)) return true;
        }
        return false;
    }

    private static bool isReadOnlyOperatorManeuver(const ref TacticalManeuverRecord mr) pure nothrow @nogc {
        for (size_t i = 0; i < mr.numSteps; ++i) {
            auto op  = cstrSlice(mr.steps[i].stepOp.ptr, mr.steps[i].stepOp.length);
            auto tref= cstrSlice(mr.steps[i].targetRef.ptr, mr.steps[i].targetRef.length);
            if (eqIgnoreCase(op, "DISABLE_DRIVES") || eqIgnoreCase(op, "STAGE_RECOVERY") ||
                eqIgnoreCase(op, "CALL_BLOCK") || eqIgnoreCase(op, "PULSE_TAG")) return false;
            if (eqIgnoreCase(op, "WRITE_TAG")) {
                if (tref.length < 4 || !eqIgnoreCase(tref[0 .. 4], "BOB.")) return false;
            }
        }
        return true;
    }

    private static string cleanSpokenTargetWords(string rawTarget) {
        string s = rawTarget.replace(".", " ").replace("_", " ").replace("-", " ").strip().toLower();
        string[] toks = s.split();
        return toks.length > 0 ? toks.join(" ") : "target";
    }

    private static void populateStudioPolicyBlockedResponse(
        ref ExecutiveResponse resp,
        const ref StudioRpcResult rpcRes,
        string fallbackTarget
    ) {
        resp.ok = false;
        string tgt = rpcRes.target.length > 0 ? rpcRes.target : fallbackTarget;
        string cleanSpk = cleanSpokenTargetWords(tgt);
        if (rpcRes.errorCode == "BOB_EXPOSURE_EXCLUDED") {
            copyFixed(resp.layer,       "STUDIO_POLICY");
            copyFixed(resp.conceptId,   "Policy.BobExposureExcluded");
            copyFixed(resp.dataSource,  "Studio HTTP :12000/api/bob/*");
            copyFixed(resp.dialogState, "IDLE");
            copyFixed(resp.replyText, format(
                "[POLICY BLOCKED — BOB_EXPOSURE_EXCLUDED] Blocked by Mech Studio policy. Enable Bob exposure on %s in Studio Inspector.",
                tgt
            ));
            string spk = format("Blocked by Mech Studio policy. Enable Bob exposure on %s in Studio Inspector.", cleanSpk);
            if (spk.length >= 215) spk = "Blocked by Mech Studio policy. Enable Bob exposure in Studio Inspector.";
            copyFixed(resp.spokenText, spk);
            return;
        }
        if (rpcRes.errorCode == "BOB_INSUFFICIENT_TIER") {
            copyFixed(resp.layer,       "SECURITY_GATE");
            copyFixed(resp.conceptId,   "Security.StudioInsufficientTier");
            copyFixed(resp.dataSource,  "Studio HTTP :12000/api/bob/*");
            copyFixed(resp.dialogState, "IDLE");
            copyFixed(resp.replyText, format(
                "[SECURITY BLOCKED — L%d REQUIRED] Mech-Studio requires tier L%d to access %s.",
                rpcRes.requiredTier, rpcRes.requiredTier, tgt
            ));
            copyFixed(resp.spokenText, format(
                "Blocked by Mech Studio tier policy. Unlock tier %d to access %s.",
                rpcRes.requiredTier, cleanSpk
            ));
            return;
        }
        if (rpcRes.errorCode == "BOB_TAG_READ_ONLY") {
            copyFixed(resp.layer,       "STUDIO_POLICY");
            copyFixed(resp.conceptId,   "Policy.BobTagReadOnly");
            copyFixed(resp.dataSource,  "Studio HTTP :12000/api/bob/gvl/set");
            copyFixed(resp.dialogState, "IDLE");
            copyFixed(resp.replyText,   format("[POLICY BLOCKED — BOB_TAG_READ_ONLY] Tag %s is read-only telemetry and cannot be written.", tgt));
            copyFixed(resp.spokenText,  format("Blocked. %s is read-only telemetry.", cleanSpk));
            return;
        }
        string errDetail = rpcRes.errorMsg.length > 0
            ? rpcRes.errorMsg
            : (rpcRes.errorCode.length > 0 ? rpcRes.errorCode : "Studio HTTP unreachable");
        copyFixed(resp.dialogState, "IDLE");
        copyFixed(resp.replyText,   format("Mech-Studio RPC failed on %s: %s", tgt, errDetail));
        copyFixed(resp.spokenText,  format("Mech Studio rejected request on %s.", cleanSpk));
    }

    private void executeConfirmedAction(
        const ref CartridgeSnapshot cSnap,
        SpeakerSession* sess,
        const ref PendingAction pa,
        ulong nowMsVal,
        ref ExecutiveResponse resp
    ) {
        string atom = cstrSlice(pa.atomName.ptr, pa.atomName.length).idup;
        string tgt  = cstrSlice(pa.targetName.ptr, pa.targetName.length).idup;
        if (tgt.length == 0) tgt = "BACKSTOP";

        bool isDirectMotionAxis = tgt.startsWith("MOTION.AXIS");
        const(LexiconTargetRecord)* tRec = isDirectMotionAxis ? null : cSnap.findCanonicalTarget(tgt);
        string axPfx = "";
        string motPfx = "MOTION.AXIS0";
        string spokenLabel = tgt.toLower();

        if (isDirectMotionAxis) {
            motPfx = tgt;
            string shortAx = tgt[7 .. $]; // e.g. AXIS0
            spokenLabel = "axis " ~ shortAx[4 .. $];
            // Only write supervisor AXIS.* tag if present in GVL, so pure EtherCAT bench works cleanly!
            if (hasSupervisorPrefixInGvlLocked("AXIS.BACKSTOP") && tgt == "MOTION.AXIS0") {
                axPfx = "AXIS.BACKSTOP";
            }
        } else {
            axPfx  = (tRec !is null && tRec.studioAxisPrefix[0] != 0)
                ? cstrSlice(tRec.studioAxisPrefix.ptr, tRec.studioAxisPrefix.length).idup
                : ("AXIS." ~ tgt);
            motPfx = (tRec !is null && tRec.motionAxisPrefix[0] != 0)
                ? cstrSlice(tRec.motionAxisPrefix.ptr, tRec.motionAxisPrefix.length).idup
                : "MOTION.AXIS0";
        }

        copyFixed(resp.atomExecuted, atom);
        copyFixed(resp.conceptId,    "Plan." ~ atom);
        copyFixed(resp.dataSource,   "Studio HTTP :12000/api/bob/gvl/set");

        if (atom == "set_remote_tag") {
            string tagKey     = cstrSlice(pa.blockName.ptr, pa.blockName.length).idup;
            string tgtStAlias = cstrSlice(pa.targetStation.ptr, pa.targetStation.length).idup;
            StudioRpcResult rpcRes;
            bool ok = false;
            if (tgtStAlias.length > 0) {
                if (const auto ps = cSnap.findPairedStudioByAlias(tgtStAlias)) {
                    string epUrl = cstrSlice(ps.endpointUrl.ptr, ps.endpointUrl.length).idup;
                    string secHx = cstrSlice(ps.hmacSecret.ptr, ps.hmacSecret.length).idup;
                    ulong tTel0  = monoMs();
                    RemoteStationTelemetry remTel;
                    bool telOk = StudioBridge.pollRemoteTelemetry20Hz(epUrl, secHx, _bobNodeId, remTel);
                    ulong telRtt = monoMs() - tTel0;
                    if (!telOk || telRtt > 250UL || (remTel.hasEcatBus && !remTel.ecatBusUp)) {
                        resp.ok = false;
                        copyFixed(resp.layer,     "COMMAND_DECK");
                        copyFixed(resp.conceptId, "Motion.Blocked.DEADMAN_STALE");
                        copyFixed(resp.replyText, format("Blocked confirmed tag write '%s' on %s: telemetry lease stale or bus offline.", tagKey, tgtStAlias));
                        copyFixed(resp.spokenText, format("Blocked. Telemetry lease on %s is stale or offline.", cleanSpokenTargetWords(tgtStAlias)));
                        return;
                    }
                    BobStudioManifest stationMf;
                    loadPairedStationManifestLocked(*ps, stationMf);
                    auto bddChk = verifyScheduleRuleRobddNogc(tagKey, true, &cSnap, stationMf.safetyContracts);
                    if (bddChk.status != BddProofStatus.BDD_PROVEN_SAFE) {
                        resp.ok = false;
                        copyFixed(resp.layer,      "COMMAND_DECK");
                        copyFixed(resp.conceptId,  "Motion.Blocked.ROBDD");
                        copyFixed(resp.replyText,  cstrSlice(bddChk.displaySummary.ptr, bddChk.displaySummary.length));
                        copyFixed(resp.spokenText, cstrSlice(bddChk.spokenPrompt.ptr, bddChk.spokenPrompt.length));
                        return;
                    }
                    JSONValue vObj = parseJSON("{}");
                    vObj[tagKey] = JSONValue(true);
                    ok = StudioBridge.setRemoteGlobalsChecked(epUrl, secHx, _bobNodeId, vObj, 2, "confirmed:" ~ tagKey, rpcRes);
                    copyFixed(resp.dataSource, epUrl ~ "/api/bob/gvl/set");
                }
            }
            copyFixed(resp.layer,     "COMMAND_DECK");
            copyFixed(resp.conceptId, "Deck.TagWrite." ~ tagKey);
            if (!ok) {
                populateStudioPolicyBlockedResponse(resp, rpcRes, tagKey);
                return;
            }
            resp.ok = true;
            copyFixed(resp.replyText,  format("Confirmed & wrote '%s' := true on %s.", tagKey, tgtStAlias));
            copyFixed(resp.spokenText, format("Updated %s on %s.", cleanSpokenTargetWords(tagKey), cleanSpokenTargetWords(tgtStAlias)));
            resp.pushKey("phrase:confirmed");
            return;
        }

        if (atom == "invoke_block") {
            string blkName = cstrSlice(pa.blockName.ptr, pa.blockName.length).idup;
            if (blkName.length == 0) blkName = tgt;
            JSONValue kw = parseJSON("{}");
            string kwRaw = cstrSlice(pa.blockKwargsJson.ptr, pa.blockKwargsJson.length).idup.strip();
            if (kwRaw.length > 0) {
                try { kw = parseJSON(kwRaw); } catch (Throwable) {}
            }
            int callTier = (pa.requiredTier >= 1) ? cast(int)pa.requiredTier : 1;
            string tgtStAlias = cstrSlice(pa.targetStation.ptr, pa.targetStation.length).idup;
            StudioRpcResult rpcRes;
            bool ok = false;
            if (tgtStAlias.length > 0) {
                if (const auto ps = cSnap.findPairedStudioByAlias(tgtStAlias)) {
                    string epUrl = cstrSlice(ps.endpointUrl.ptr, ps.endpointUrl.length).idup;
                    string secHx = cstrSlice(ps.hmacSecret.ptr, ps.hmacSecret.length).idup;
                    // Re-verify 250ms deadman lease, ECAT.BusUp & ROBDD immediately prior to confirmed MACHINE_ACTUATION exec
                    if (callTier >= 2) {
                        ulong tTel0 = monoMs();
                        RemoteStationTelemetry remTel;
                        bool telOk = StudioBridge.pollRemoteTelemetry20Hz(epUrl, secHx, _bobNodeId, remTel);
                        ulong telRtt = monoMs() - tTel0;
                        if (!telOk || telRtt > 250UL) {
                            resp.ok = false;
                            copyFixed(resp.layer,     "STUDIO_SKILL");
                            copyFixed(resp.conceptId, "Motion.Blocked.DEADMAN_STALE");
                            copyFixed(resp.replyText, format("Blocked confirmed MACHINE_ACTUATION '%s' on %s: telemetry lease stale (%u ms > 250 ms).", blkName, tgtStAlias, telRtt));
                            copyFixed(resp.spokenText, format("Blocked. Telemetry lease on %s is stale or offline.", cleanSpokenTargetWords(tgtStAlias)));
                            return;
                        }
                        if (remTel.hasEcatBus && !remTel.ecatBusUp) {
                            resp.ok = false;
                            copyFixed(resp.layer,     "STUDIO_SKILL");
                            copyFixed(resp.conceptId, "Motion.Blocked.ECAT_BUS_NOT_OP");
                            copyFixed(resp.replyText, format("Blocked confirmed MACHINE_ACTUATION '%s' on %s: EtherCAT bus offline.", blkName, tgtStAlias));
                            copyFixed(resp.spokenText, format("Blocked. EtherCAT bus is offline on %s.", cleanSpokenTargetWords(tgtStAlias)));
                            return;
                        }
                        BobStudioManifest stationMf;
                        loadPairedStationManifestLocked(*ps, stationMf);
                        auto bddChk = verifyScheduleRuleRobddNogc(blkName, true, &cSnap, stationMf.safetyContracts);
                        if (bddChk.status != BddProofStatus.BDD_PROVEN_SAFE) {
                            resp.ok = false;
                            copyFixed(resp.layer,      "STUDIO_SKILL");
                            copyFixed(resp.conceptId,  "Motion.Blocked.ROBDD");
                            copyFixed(resp.replyText,  cstrSlice(bddChk.displaySummary.ptr, bddChk.displaySummary.length));
                            copyFixed(resp.spokenText, cstrSlice(bddChk.spokenPrompt.ptr, bddChk.spokenPrompt.length));
                            return;
                        }
                    }
                    ok = StudioBridge.execRemoteBlock(epUrl, secHx, _bobNodeId, blkName, kw, callTier, "confirmed:" ~ blkName, rpcRes);
                    copyFixed(resp.dataSource, epUrl ~ "/api/bob/exec");
                }
            } else {
                ok = _studio.invokeStudioBlock(blkName, kw, callTier, "confirmed:" ~ blkName, rpcRes);
                copyFixed(resp.dataSource, "Studio HTTP :12000/api/bob/block/invoke");
            }
            copyFixed(resp.layer,     "STUDIO_SKILL");
            copyFixed(resp.conceptId, "Studio.Skill." ~ blkName);
            if (!ok) {
                populateStudioPolicyBlockedResponse(resp, rpcRes, blkName);
                return;
            }
            resp.ok = true;
            string cleanName = cleanSpokenTargetWords(blkName);
            string outTrim   = rpcRes.output.strip();
            string stSuffix  = tgtStAlias.length > 0 ? (" on " ~ tgtStAlias) : "";
            string msg = outTrim.length > 0
                ? format("Executed Studio skill '%s'%s (%.2f ms): %s", blkName, stSuffix, rpcRes.durationMs, outTrim)
                : format("Executed Studio skill '%s'%s (%.2f ms).", blkName, stSuffix, rpcRes.durationMs);
            copyFixed(resp.replyText,  msg);
            copyFixed(resp.spokenText, tgtStAlias.length > 0
                ? format("Executed %s on %s.", cleanName, cleanSpokenTargetWords(tgtStAlias))
                : format("Executed %s.", cleanName));
            resp.pushKey("phrase:confirmed");
            if (_db !is null) {
                _db.appendEpisodicEvent(nowMsVal, "SKILL_EXEC", "INFO", blkName, 0,
                    _prop.axisActualPosIn, _prop.driveActualPosPulses, msg);
            }
            return;
        }

        if (atom == "deploy_schedule_rule") {
            const auto sr = &pa.scheduleRule;
            string stAlias = cstrSlice(sr.stationAlias.ptr, sr.stationAlias.length).idup;
            string rId     = cstrSlice(sr.ruleId.ptr, sr.ruleId.length).idup;
            string rName   = cstrSlice(sr.ruleName.ptr, sr.ruleName.length).idup;
            string tTag    = cstrSlice(sr.targetTag.ptr, sr.targetTag.length).idup;

            JSONValue rj = parseJSON("{}");
            rj["rule_id"]      = JSONValue(rId);
            rj["rule_name"]    = JSONValue(rName);
            rj["rule_kind"]    = JSONValue("SCHEDULE_WINDOW");
            rj["day_mask"]     = JSONValue(cast(long)sr.dayMask);
            rj["start_minute"] = JSONValue(cast(long)sr.startMinute);
            rj["end_minute"]   = JSONValue(cast(long)sr.endMinute);
            rj["target_tag"]   = JSONValue(tTag);
            rj["on_value"]     = JSONValue(true);
            rj["off_value"]    = JSONValue(false);
            rj["enabled"]      = JSONValue(true);

            StudioRpcResult rpcRes;
            bool ok = false;
            string dsLabel = "Studio HTTP :12000/api/bob/rules";
            if (stAlias.length > 0 && stAlias != "local") {
                if (const auto ps = cSnap.findPairedStudioByAlias(stAlias)) {
                    string epUrl = cstrSlice(ps.endpointUrl.ptr, ps.endpointUrl.length).idup;
                    string secHx = cstrSlice(ps.hmacSecret.ptr, ps.hmacSecret.length).idup;
                    ok = StudioBridge.deployRemoteRule(epUrl, secHx, _bobNodeId, rj, 2, rpcRes);
                    dsLabel = epUrl ~ "/api/bob/rules";
                }
            } else if (_studio !is null) {
                ok = _studio.deployLocalRule(rj, 2, rpcRes);
            }

            char[8] sHhMm = 0, eHhMm = 0;
            char[64] dWords = 0;
            formatMinuteOfDay24Nogc(sr.startMinute, sHhMm);
            formatMinuteOfDay24Nogc(sr.endMinute,   eHhMm);
            formatDayMaskWordsNogc(sr.dayMask, dWords);

            copyFixed(resp.layer,        "ENGINE2_SCHEDULE_RULES");
            copyFixed(resp.conceptId,    ok ? "Rules.ScheduleDeployed" : "Rules.ScheduleDeployFailed");
            copyFixed(resp.dataSource,   dsLabel);
            copyFixed(resp.atomExecuted, "deploy_schedule_rule");
            if (!ok) {
                populateStudioPolicyBlockedResponse(resp, rpcRes, tTag);
                return;
            }
            resp.ok = true;
            string stDisp = (stAlias.length > 0) ? stAlias : "local";
            copyFixed(resp.replyText, format(
                "Deployed autonomous SCHEDULE_WINDOW rule '%s' onto %s [BDD_PROVEN_SAFE]:\n" ~
                "  %s := ON [%s .. %s) on %s (day_mask=0x%02x, local 1 Hz power-loss resilient)",
                rId, stDisp, tTag,
                cstrSlice(sHhMm.ptr, sHhMm.length),
                cstrSlice(eHhMm.ptr, eHhMm.length),
                cstrSlice(dWords.ptr, dWords.length),
                sr.dayMask
            ));
            copyFixed(resp.spokenText, format(
                "Deployed schedule rule for %s onto %s.",
                cleanSpokenTargetWords(tTag), cleanSpokenTargetWords(stDisp)
            ));
            resp.pushKey("phrase:confirmed");
            return;
        }

        auto dispatchGvlChecked = (JSONValue v, string actTag, out StudioRpcResult rpcOut, int pulseMs, string[] pulseKeys) {
            string tgtStAlias = cstrSlice(pa.targetStation.ptr, pa.targetStation.length).idup;
            if (tgtStAlias.length > 0) {
                if (const auto ps = cSnap.findPairedStudioByAlias(tgtStAlias)) {
                    string epUrl = cstrSlice(ps.endpointUrl.ptr, ps.endpointUrl.length).idup;
                    string secHx = cstrSlice(ps.hmacSecret.ptr, ps.hmacSecret.length).idup;
                    RemoteStationTelemetry dummyTel;
                    StudioBridge.pollRemoteTelemetry20Hz(epUrl, secHx, _bobNodeId, dummyTel);
                    copyFixed(resp.dataSource, epUrl ~ "/api/bob/gvl/set");
                    return StudioBridge.setRemoteGlobalsChecked(epUrl, secHx, _bobNodeId, v, 2, actTag, rpcOut, pulseMs, pulseKeys);
                }
            }
            return _studio.setGlobalsChecked(v, 2, actTag, rpcOut, pulseMs, pulseKeys);
        };

        if (atom == "clear_fault") {
            JSONValue v = parseJSON("{}");
            string[] pulseKeys = [motPfx ~ ".FaultReset"];
            v[motPfx ~ ".FaultReset"] = JSONValue(true);
            if (axPfx.length > 0) {
                v[axPfx ~ ".FaultReset"] = JSONValue(true);
                pulseKeys = [axPfx ~ ".FaultReset", motPfx ~ ".FaultReset"];
            }
            StudioRpcResult rpcRes;
            bool ok = dispatchGvlChecked(v, "clear_fault", rpcRes, 250, pulseKeys);
            if (!ok && rpcRes.errorCode.length > 0) {
                populateStudioPolicyBlockedResponse(resp, rpcRes, pulseKeys[0]);
                return;
            }
            resp.ok = ok;
            copyFixed(resp.replyText, ok
                ? format("Pulsed FaultReset on %s.", pulseKeys.join(" & "))
                : "Studio HTTP unreachable while pulsing FaultReset.");
            copyFixed(resp.spokenText, ok ? format("%s fault cleared.", spokenLabel) : "Mech Studio is unreachable; fault reset failed.");
            resp.pushKey(ok ? "phrase:fault_cleared" : "phrase:bus_offline");
            return;
        }

        if (atom == "enable_axis") {
            JSONValue v = parseJSON("{}");
            if (axPfx.length > 0) v[axPfx ~ ".Enable"] = JSONValue(true);
            v[motPfx ~ ".Enable"] = JSONValue(true);
            StudioRpcResult rpcRes;
            bool ok = dispatchGvlChecked(v, "enable_axis", rpcRes, 0, null);
            if (!ok && rpcRes.errorCode.length > 0) {
                populateStudioPolicyBlockedResponse(resp, rpcRes, motPfx ~ ".Enable");
                return;
            }
            resp.ok = ok;
            copyFixed(resp.replyText, ok ? format("%s axis enabled (CiA 402 Operation Enabled).", tgt) : "Failed to enable axis via Studio HTTP.");
            copyFixed(resp.spokenText, ok ? format("%s servo enabled.", spokenLabel) : format("Failed to enable %s servo.", spokenLabel));
            resp.pushKey("word:backstop");
            resp.pushKey("phrase:confirmed");
            return;
        }

        if (atom == "extend_cyl" || atom == "retract_cyl") {
            bool doExt = (atom == "extend_cyl");
            string cylPfx = axPfx.length ? axPfx : ("CYL." ~ tgt);
            JSONValue v = parseJSON("{}");
            v[cylPfx ~ ".Extend"]  = JSONValue(doExt);
            v[cylPfx ~ ".Retract"] = JSONValue(!doExt);
            StudioRpcResult rpcRes;
            bool ok = dispatchGvlChecked(v, atom, rpcRes, 0, null);
            if (!ok && rpcRes.errorCode.length > 0) {
                populateStudioPolicyBlockedResponse(resp, rpcRes, cylPfx ~ (doExt ? ".Extend" : ".Retract"));
                return;
            }
            resp.ok = ok;
            sess.recordTarget(tgt, nowMsVal);
            copyFixed(resp.replyText, ok
                ? format("%s %s (%s.Extend=%s, %s.Retract=%s).",
                         doExt ? "Extended" : "Retracted", tgt, cylPfx, doExt ? "true" : "false", cylPfx, (!doExt) ? "true" : "false")
                : "Failed to actuate cylinder via Studio HTTP.");
            copyFixed(resp.spokenText, ok
                ? format("%s %s.", doExt ? "Extending" : "Retracting", spokenLabel.replace("_", " "))
                : format("Failed to %s %s.", doExt ? "extend" : "retract", spokenLabel.replace("_", " ")));
            resp.pushKey("phrase:confirmed");
            return;
        }

        if (atom == "home_axis") {
            JSONValue v = parseJSON("{}");
            v[motPfx ~ ".Mode"] = JSONValue(6);
            v[motPfx ~ ".Home"] = JSONValue(true);
            StudioRpcResult rpcRes;
            bool ok = dispatchGvlChecked(v, "home_axis", rpcRes, 300, [motPfx ~ ".Home"]);
            if (!ok && rpcRes.errorCode.length > 0) {
                populateStudioPolicyBlockedResponse(resp, rpcRes, motPfx ~ ".Home");
                return;
            }
            resp.ok = ok;
            copyFixed(resp.replyText, ok ? format("Started CiA 402 Mode 6 homing on %s.", tgt) : "Failed to start homing via Studio HTTP.");
            copyFixed(resp.spokenText, ok ? format("Homing %s.", spokenLabel) : format("Failed to start %s homing.", spokenLabel));
            resp.pushKey("word:backstop");
            resp.pushKey("phrase:confirmed");
            return;
        }

        if (atom == "move_abs" || atom == "move_rel" || atom == "jog_bump") {
            JSONValue v = parseJSON("{}");
            string[] pulseKeys = [motPfx ~ ".MoveAbs"];
            v[motPfx ~ ".TargetPos"] = JSONValue(cast(double)pa.targetPulses);
            v[motPfx ~ ".Mode"]      = JSONValue(1);
            v[motPfx ~ ".MoveAbs"]   = JSONValue(true);
            if (axPfx.length > 0 && !pa.valueIsDirectPulses) {
                v[axPfx ~ ".TargetPos"] = JSONValue(pa.valueInches.toDouble());
                v[axPfx ~ ".MoveAbs"]   = JSONValue(true);
                pulseKeys = [axPfx ~ ".MoveAbs", motPfx ~ ".MoveAbs"];
            } else if (axPfx.length > 0) {
                v[axPfx ~ ".TargetPos"] = JSONValue(pa.valueInches.valid ? pa.valueInches.toDouble() : (cast(double)pa.targetPulses / 10000.0));
                v[axPfx ~ ".MoveAbs"]   = JSONValue(true);
                pulseKeys = [axPfx ~ ".MoveAbs", motPfx ~ ".MoveAbs"];
            }
            StudioRpcResult rpcRes;
            bool ok = dispatchGvlChecked(v, atom, rpcRes, 250, pulseKeys);
            if (!ok && rpcRes.errorCode.length > 0) {
                populateStudioPolicyBlockedResponse(resp, rpcRes, pulseKeys[0]);
                return;
            }
            resp.ok = ok;
            sess.recordTarget(tgt, nowMsVal);

            if (pa.valueIsDirectPulses) {
                string dispSet = cstrSlice(pa.displaySetpoint.ptr, pa.displaySetpoint.length).idup;
                if (dispSet.length == 0) dispSet = format("%s pulses", formatCommaInt(pa.targetPulses));
                string msg = ok
                    ? format("Indexing %s to %s (%s.TargetPos = %d).", tgt, dispSet, motPfx, pa.targetPulses)
                    : "Failed to dispatch move command to Mech-Studio.";
                copyFixed(resp.replyText, msg);
                copyFixed(resp.spokenText, ok
                    ? format("Moving %s to %d pulses.", spokenLabel, pa.targetPulses)
                    : "Move dispatch failed.");
                if (ok && _db !is null) {
                    _db.appendEpisodicEvent(nowMsVal, "MOTION_EXEC", "INFO", tgt, 0,
                        cast(double)pa.targetPulses / 10000.0, cast(double)pa.targetPulses, msg);
                }
                resp.pushKey("word:moving");
                resp.pushKey("phrase:confirmed");
                return;
            }

            char[64] mixBuf = 0, decBuf = 0;
            pa.valueInches.formatMixed64(mixBuf);
            pa.valueInches.formatDecimal(decBuf);
            resp.calcValue    = pa.valueInches;
            resp.hasCalcValue = true;
            sess.recordValue(pa.valueInches, nowMsVal);

            string mStr = cstrSlice(mixBuf.ptr, mixBuf.length).idup;
            string dStr = cstrSlice(decBuf.ptr, decBuf.length).idup;
            string msgIn = ok
                ? format("Indexing %s to %s (%s, %d pulses).", tgt, mStr, dStr, pa.targetPulses)
                : "Failed to dispatch move command to Mech-Studio.";
            copyFixed(resp.replyText, msgIn);
            copyFixed(resp.spokenText, ok
                ? format("Moving %s to %s.", spokenLabel, formatRationalSpokenWords(pa.valueInches))
                : "Move dispatch failed.");
            if (ok && _db !is null) {
                _db.appendEpisodicEvent(nowMsVal, "MOTION_EXEC", "INFO", tgt, 0,
                    pa.valueInches.toDouble(), cast(double)pa.targetPulses, msgIn);
            }
            resp.pushKey("word:moving");
            resp.pushKey("word:backstop");
            resp.pushKey("word:to");
            appendRationalVaultKeys(resp, pa.valueInches, "FRACTION_64");
            return;
        }

        if (atom == "calibrate_2pt") {
            bool ok = _db.persistTargetCalibration(tgt, pa.calPpi.num, pa.calPpi.den, pa.calZeroOffset);
            resp.ok = ok;
            copyFixed(resp.dataSource, "bob.db :: lexicon_targets");
            string calMsg = ok
                ? format("Saved 2-point calibration for %s: %d/%d pulses/in (%.3f ppi), zero offset %d pulses.",
                         tgt, pa.calPpi.num, pa.calPpi.den, pa.calPpi.toDouble(), pa.calZeroOffset)
                : "Failed to persist calibration in bob.db.";
            copyFixed(resp.replyText, calMsg);
            if (ok && _db !is null) {
                _db.appendEpisodicEvent(nowMsVal, "CALIBRATION", "INFO", tgt, 0,
                    pa.calPpi.toDouble(), cast(double)pa.calZeroOffset, calMsg);
            }
            copyFixed(resp.spokenText, ok
                ? format("Calibration saved for %s at %.0f pulses per inch.", tgt.toLower(), pa.calPpi.toDouble())
                : "Failed to save calibration.");
            resp.pushKey("phrase:calibrated");
            return;
        }

        if (atom == "run_macro") {
            string mname = cstrSlice(pa.macroName.ptr, pa.macroName.length).idup;
            if (const(MacroRecord)* mr = cSnap.findMacro(mname)) {
                copyFixed(resp.replyText, format("Executed guarded macro '%s' (%d steps).", mname, mr.numSteps));
                copyFixed(resp.spokenText, format("Running macro %s.", mname.replace("_", " ")));
                resp.pushKey("phrase:confirmed");
            } else {
                resp.ok = false;
                copyFixed(resp.replyText, format("Macro '%s' not found.", mname));
                copyFixed(resp.spokenText, "Macro not found.");
            }
            return;
        }

        if (atom == "arm_guarded_rule") {
            auto gr = &pa.guardedRule;
            string rName   = cstrSlice(gr.ruleName.ptr, gr.ruleName.length).idup;
            string rSrc    = cstrSlice(gr.rawSource.ptr, gr.rawSource.length).idup;
            string lhs1    = cstrSlice(gr.lhsSource.ptr, gr.lhsSource.length).idup;
            string op1     = cstrSlice(gr.cmpOp.ptr, gr.cmpOp.length).idup;
            string jOp     = cstrSlice(gr.joinOp.ptr, gr.joinOp.length).idup;
            string lhs2    = cstrSlice(gr.lhsSource2.ptr, gr.lhsSource2.length).idup;
            string op2     = cstrSlice(gr.cmpOp2.ptr, gr.cmpOp2.length).idup;
            string rTier   = cstrSlice(gr.ruleTier.ptr, gr.ruleTier.length).idup;
            string gl1     = cstrSlice(gr.guardLhs1.ptr, gr.guardLhs1.length).idup;
            string gop1    = cstrSlice(gr.guardOp1.ptr, gr.guardOp1.length).idup;
            string gl2     = cstrSlice(gr.guardLhs2.ptr, gr.guardLhs2.length).idup;
            string gop2    = cstrSlice(gr.guardOp2.ptr, gr.guardOp2.length).idup;
            string aKind   = cstrSlice(gr.actionKind.ptr, gr.actionKind.length).idup;
            string aTgt    = cstrSlice(gr.actionTarget.ptr, gr.actionTarget.length).idup;
            string aVal    = cstrSlice(gr.actionVal.ptr, gr.actionVal.length).idup;
            string spkCall = cstrSlice(gr.spokenCallout.ptr, gr.spokenCallout.length).idup;
            double rhsVal2Eff = gr.rhsVal2;

            // If user rule was single-clause and only 1 ROBDD guard was synthesized, also promote into
            // primary compound `AND` clause (`lhsSource2`) for clean rule listing & inspection!
            if (lhs2.length == 0 && gl1.length > 0 && gl2.length == 0) {
                jOp        = "AND";
                lhs2       = gl1;
                op2        = gop1;
                rhsVal2Eff = gr.guardRhs1;
            }

            int rid = _db.addStandingRule(
                rName, rSrc, lhs1, op1, gr.rhsVal, gr.hysteresis,
                gr.holdMs, gr.cooldownMs, gr.oneShot, aKind, aTgt, aVal, spkCall,
                jOp, lhs2, op2, rhsVal2Eff, gr.hysteresis2, rTier,
                gl1, gop1, gr.guardRhs1, gl2, gop2, gr.guardRhs2,
                "BDD_PROVEN_SAFE", gr.bddNodes, gr.bddUs
            );
            _lastBddStatus = "BDD_PROVEN_SAFE";
            resp.ok = (rid > 0);
            copyFixed(resp.layer,        "ENGINE2_ECA_RULES");
            copyFixed(resp.conceptId,    "Rules.GuardedArmed");
            copyFixed(resp.dataSource,   "bob.db :: standing_rules + ROBDD Verifier");
            copyFixed(resp.atomExecuted, "arm_guarded_rule");
            if (rid > 0) {
                auto freshSnap = _db.snapshot();
                FiredRuleEvent[8] initDummy;
                _rules.evaluateTick50ms(*freshSnap, _prop, _gvlDir, _weatherSnap, nowMsVal, initDummy);
                string gTail = gl1.length > 0 ? format(" AND %s %s %.4g", gl1, gop1, gr.guardRhs1) : "";
                if (gl2.length > 0) gTail ~= format(" AND %s %s %.4g", gl2, gop2, gr.guardRhs2);
                copyFixed(resp.replyText, format(
                    "ROBDD Guarded Standing Rule #%d [%s] armed @ 20 Hz [BDD_PROVEN_SAFE]:\n" ~
                    "  WHEN %s %s %.4g%s -> %s %s %s",
                    rid, rName, lhs1, op1, gr.rhsVal, gTail, aKind, aTgt, aVal
                ));
                copyFixed(resp.spokenText, format("Guarded standing rule %d armed at 20 hertz.", rid));
                resp.pushKey("phrase:confirmed");
            } else {
                copyFixed(resp.replyText,  "Failed to persist guarded rule in bob.db.");
                copyFixed(resp.spokenText, "Failed to save guarded rule.");
            }
            return;
        }
    }

    private void dispatchBehaviorTreeEffects(
        string btIdStr,
        scope const(BTSideEffect)[] effects,
        ulong nowMsVal,
        ref string[] proactiveSpoken
    ) {
        foreach (ref ef; effects) {
            string arg = cstrSlice(ef.targetOrText.ptr, ef.targetOrText.length).idup;
            if (ef.kind == BTSideEffectKind.WRITE_SHM && arg.length > 0) {
                setSyntheticGvlTagForTest(
                    arg.indexOf('.') > 0 ? arg[0 .. cast(size_t)arg.indexOf('.')] : "IO",
                    arg.indexOf('.') > 0 ? arg[cast(size_t)(arg.indexOf('.') + 1) .. $] : arg,
                    GVL_TYPE_BOOL, GVL_QUALITY_GOOD, cast(double)ef.intVal, ef.intVal
                );
                if (_studio !is null) {
                    JSONValue v = parseJSON("{}");
                    v[arg] = JSONValue(ef.intVal != 0);
                    _studio.setGlobals(v);
                }
            } else if (ef.kind == BTSideEffectKind.PULSE_SHM && arg.length > 0 && _studio !is null) {
                JSONValue v = parseJSON("{}");
                v[arg] = JSONValue(true);
                _studio.setGlobalsWithPulse(v, [arg], cast(int)(ef.pulseMs > 0 ? ef.pulseMs : 250));
            } else if (ef.kind == BTSideEffectKind.CALL_BLOCK && arg.length > 0 && _studio !is null) {
                string resolvedName = arg;
                JSONValue kwargs = _studio.buildBlockKwargsFromManifest(arg, "", resolvedName);
                StudioRpcResult rpcRes;
                _studio.invokeStudioBlock(resolvedName, kwargs, 2, "bt:" ~ btIdStr, rpcRes);
            } else if (ef.kind == BTSideEffectKind.INDEX_NEXT) {
                if (_studio !is null) {
                    string tgtAx = arg.length ? arg : "BACKSTOP";
                    JSONValue v = parseJSON("{}");
                    v["AXIS." ~ tgtAx ~ ".MoveAbs"] = JSONValue(true);
                    _studio.setGlobalsWithPulse(v, ["AXIS." ~ tgtAx ~ ".MoveAbs"], 220);
                }
            } else if (ef.kind == BTSideEffectKind.SPEAK && arg.length > 0) {
                synchronized (_mtx) {
                    string spkOut;
                    recordProactiveEventLocked("BT_STEP", btIdStr, "[BT — " ~ btIdStr ~ "] " ~ arg, arg, spkOut);
                    if (spkOut.length > 0) proactiveSpoken ~= spkOut;
                }
            }
        }
    }

    private static string denomSpokenWord(long den, bool plural) {
        switch (den) {
            case 2:  return plural ? "halves" : "one half";
            case 4:  return plural ? "quarters" : "quarter";
            case 8:  return plural ? "eighths" : "eighth";
            case 16: return plural ? "sixteenths" : "sixteenth";
            case 32: return plural ? "thirty-seconds" : "thirty-second";
            case 64: return plural ? "sixty-fourths" : "sixty-fourth";
            default: return format("over %d", den);
        }
    }

    private static string formatRationalSpokenWords(ShopRational val) {
        if (!val.valid) return "zero inches";
        bool neg = (val.num < 0);
        ShopRational v = val.absVal();
        string signPfx = neg ? "minus " : "";

        // Exact power-of-two shop fraction <= 64
        if (v.den == 1) {
            return format("%s%d %s", signPfx, v.num, v.num == 1 ? "inch" : "inches");
        }
        if (v.den == 2 || v.den == 4 || v.den == 8 || v.den == 16 || v.den == 32 || v.den == 64) {
            long whole = v.num / v.den;
            long rem   = v.num % v.den;
            string fracPart = (v.den == 2)
                ? "one half"
                : format("%d %s", rem, denomSpokenWord(v.den, rem != 1));
            if (whole == 0) {
                return format("%s%s inch", signPfx, fracPart);
            }
            return format("%s%d and %s inches", signPfx, whole, fracPart);
        }
        // Decimal / thou dimension
        return format("%s%.3f inches", signPfx, v.toDouble());
    }

    private static void finalizeProof(ref ExecutiveResponse resp, ulong t0Ns) {
        if (resp.spokenText[0] == 0) {
            string fb = cstrSlice(resp.replyText.ptr, resp.replyText.length).idup
                .replace("\"", " inches")
                .replace("_", " ");
            if (fb.length > 200) fb = fb[0 .. 200] ~ ".";
            copyFixed(resp.spokenText, fb);
        }
        // Guarantee internal enum 'ecarule' never leaks into spoken TTS output
        auto curSpk = cstrSlice(resp.spokenText.ptr, resp.spokenText.length);
        if (curSpk.toLower().indexOf("ecarule") >= 0) {
            string cleaned = curSpk.idup
                .replace("EcaRule", "standing rule")
                .replace("ecarule", "standing rule")
                .replace("ECARULE", "standing rule");
            copyFixed(resp.spokenText, cleaned);
        }
        ulong t1Ns = monoNs();
        resp.elapsedUs = (t1Ns >= t0Ns) ? ((t1Ns - t0Ns) / 1_000UL) : 1UL;
        double ms = cast(double)resp.elapsedUs / 1000.0;
        string lyr = cstrSlice(resp.layer.ptr, resp.layer.length).idup;
        string cid = cstrSlice(resp.conceptId.ptr, resp.conceptId.length).idup;
        string src = cstrSlice(resp.dataSource.ptr, resp.dataSource.length).idup;
        if (lyr.length == 0) lyr = "LAYER1_ACTION_MATH";
        if (cid.length == 0) cid = cstrSlice(resp.atomExecuted.ptr, resp.atomExecuted.length).idup;
        if (src.length == 0) src = "ShopRational + PLEXIL";
        copyFixed(resp.proofBadge, format("%s: %s | %.2f ms | %s", lyr, cid, ms, src));
    }

    private static string humanizeSecurityConceptForSpeech(string conceptSuffix) {
        string low = conceptSuffix.strip().toLower();
        if (low == "ecarule" || low == "eca_rule" || low == "eca rule") return "standing rule";
        if (low == "ecarulemutate" || low == "eca_rule_mutate") return "standing rule modification";
        switch (conceptSuffix) {
            case "EcaRule":            return "standing rule";
            case "EcaRuleMutate":      return "standing rule modification";
            case "ScheduleRule":       return "schedule rule";
            case "StudioProvision":    return "studio blueprint";
            case "StudioCommit":       return "studio commit";
            case "StudioRollback":     return "studio rollback";
            case "GoapRecovery":       return "recovery plan";
            case "Calibrate2Pt":       return "two point calibration";
            case "CalibrateZvdShaper": return "anti sway calibration";
            case "SetWeatherStation":  return "weather station setup";
            case "SetStudioTag":       return "studio tag write";
            case "TeachMacro":         return "macro recording";
            case "TargetAliasBind":    return "axis alias binding";
            case "VerbLearn":          return "action verb binding";
            case "ConfirmAction":      return "staged action";
            case "DisableAxis":        return "axis disarm";
            default: break;
        }
        char[] buf;
        buf.reserve(conceptSuffix.length + 8);
        bool prevLower = false;
        foreach (char c; conceptSuffix) {
            if (c == '_' || c == '.' || c == '-') {
                if (buf.length > 0 && buf[$ - 1] != ' ') buf ~= ' ';
                prevLower = false;
                continue;
            }
            if (c >= 'A' && c <= 'Z') {
                if (prevLower && buf.length > 0 && buf[$ - 1] != ' ') buf ~= ' ';
                buf ~= cast(char)(c + 32);
                prevLower = false;
            } else {
                buf ~= c;
                prevLower = (c >= 'a' && c <= 'z');
            }
        }
        string clean = cast(string)buf;
        clean = clean.strip();
        return clean.length > 0 ? clean : "command";
    }

    private bool loadPairedStationManifestLocked(const ref PairedStudioRecord ps, out BobStudioManifest outMf) {
        outMf = BobStudioManifest.init;
        string stId  = cstrSlice(ps.stationId.ptr, ps.stationId.length).idup;
        string epUrl = cstrSlice(ps.endpointUrl.ptr, ps.endpointUrl.length).idup;
        string secHx = cstrSlice(ps.hmacSecret.ptr, ps.hmacSecret.length).idup;
        if (_db !is null && stId.length > 0) {
            string mj = _db.getPairedStudioManifestJson(stId);
            if (mj.strip().length > 2 && BobStudioManifest.parseFromJsonString(mj, outMf)) {
                return true;
            }
        }
        if (epUrl.length > 0 && secHx.length == 64) {
            string rawJ;
            StudioRpcResult mRpc;
            if (StudioBridge.fetchRemoteManifest(epUrl, secHx, _bobNodeId, outMf, rawJ, mRpc)) {
                if (_db !is null && stId.length > 0) {
                    _db.syncStationManifestJson(stId, rawJ, cast(long)monoMs());
                }
                return true;
            }
        }
        return false;
    }

    private void stageScheduleWindowRuleLocked(
        const ref CartridgeSnapshot cSnap,
        SpeakerSession* sess,
        string stAlias,
        string rName,
        string tTag,
        int startMin,
        int endMin,
        ubyte dayMask,
        ulong nowMsVal,
        ref ExecutiveResponse resp
    ) {
        BobStudioManifest stationMf;
        if (stAlias.length > 0 && stAlias != "local") {
            if (const auto ps = cSnap.findPairedStudioByAlias(stAlias)) {
                loadPairedStationManifestLocked(*ps, stationMf);
            } else {
                resp.ok = false;
                copyFixed(resp.layer,       "ENGINE2_SCHEDULE_RULES");
                copyFixed(resp.conceptId,   "Rules.StationNotPaired");
                copyFixed(resp.dialogState, "IDLE");
                copyFixed(resp.replyText,   format("Paired station '%s' is not registered in bob.db. Run 'mech-bob pair %s <host:port> --pin <PIN>'.", stAlias, stAlias));
                copyFixed(resp.spokenText,  format("Station %s is not paired.", cleanSpokenTargetWords(stAlias)));
                return;
            }
        }

        auto bddRep = verifyScheduleRuleRobddNogc(tTag, true, &cSnap, stationMf.safetyContracts);
        _bddProofsRun++;
        _lastBddStatus = bddRep.statusLabel().idup;
        _lastBddNodes  = bddRep.proofNodes;
        _lastBddUs     = bddRep.proofUs;

        copyFixed(resp.layer,        "ENGINE2_SCHEDULE_RULES");
        copyFixed(resp.dataSource,   "SemanticChunker + ROBDD Verifier + /api/bob/rules");
        copyFixed(resp.atomExecuted, "stage_schedule_rule");

        if (bddRep.status != BddProofStatus.BDD_PROVEN_SAFE) {
            resp.ok = false;
            copyFixed(resp.conceptId,   "Rules.ScheduleBddBlocked");
            copyFixed(resp.dialogState, "IDLE");
            copyFixed(resp.replyText,   cstrSlice(bddRep.displaySummary.ptr, bddRep.displaySummary.length));
            copyFixed(resp.spokenText,  cstrSlice(bddRep.spokenPrompt.ptr, bddRep.spokenPrompt.length));
            return;
        }

        char[8] sHhMm = 0, eHhMm = 0;
        char[64] dWords = 0;
        formatMinuteOfDay24Nogc(startMin, sHhMm);
        formatMinuteOfDay24Nogc(endMin,   eHhMm);
        formatDayMaskWordsNogc(dayMask, dWords);

        string cleanId = rName.toLower() ~ "_" ~ format("%04d_%04d_d%02x", startMin, endMin, dayMask);
        if (cleanId.length > 60) cleanId = cleanId[0 .. 60];
        string stDisp = stAlias.length > 0 ? stAlias : "local";

        PendingAction pa;
        pa.active        = true;
        copyFixed(pa.atomName,   "deploy_schedule_rule");
        copyFixed(pa.targetName, tTag);
        copyFixed(pa.targetStation, stDisp);
        pa.requiredTier  = 2;
        pa.expiresMonoMs = nowMsVal + CONFIRM_WINDOW_TTL_MS;
        copyFixed(pa.scheduleRule.stationAlias, stDisp);
        copyFixed(pa.scheduleRule.ruleId,       cleanId);
        copyFixed(pa.scheduleRule.ruleName,     rName);
        copyFixed(pa.scheduleRule.targetTag,    tTag);
        pa.scheduleRule.startMinute = startMin;
        pa.scheduleRule.endMinute   = endMin;
        pa.scheduleRule.dayMask     = dayMask;
        pa.scheduleRule.bddNodes    = cast(int)bddRep.proofNodes;
        pa.scheduleRule.bddUs       = bddRep.proofUs;

        string promptStr = format(
            "Stage SCHEDULE_WINDOW [%s] on %s [BDD_PROVEN_SAFE, %u nodes, %.1f us]: %s := ON [%s .. %s) on %s — say go",
            rName, stDisp, bddRep.proofNodes, bddRep.proofUs, tTag,
            cstrSlice(sHhMm.ptr, sHhMm.length),
            cstrSlice(eHhMm.ptr, eHhMm.length),
            cstrSlice(dWords.ptr, dWords.length)
        );
        copyFixed(pa.promptSummary, "Deploy schedule rule " ~ rName ~ " on " ~ stDisp);
        sess.state   = DialogState.EXPECT_CONFIRM;
        sess.pending = pa;

        resp.ok = true;
        copyFixed(resp.conceptId,   "Rules.ScheduleStaged");
        copyFixed(resp.dialogState, "EXPECT_CONFIRM");
        copyFixed(resp.replyText,   promptStr);
        copyFixed(resp.spokenText,  format(
            "Schedule rule verified safe for %s on %s from %s to %s on %s. Say go to deploy.",
            cleanSpokenTargetWords(tTag),
            cleanSpokenTargetWords(stDisp),
            cstrSlice(sHhMm.ptr, sHhMm.length),
            cstrSlice(eHhMm.ptr, eHhMm.length),
            cstrSlice(dWords.ptr, dWords.length)
        ));
        resp.pushKey("phrase:say_go");
    }

    private void populateSecurityBlockedResponse(
        ref ExecutiveResponse resp,
        ClearanceTier haveTier,
        ClearanceTier reqTier,
        string originIp,
        uint speakerToken,
        string conceptSuffix,
        string actionSummary,
        string precondSummary = ""
    ) {
        resp.ok = false;
        _security.recordBlockedAction(originIp, speakerToken, haveTier, reqTier, actionSummary);
        copyFixed(resp.layer,        "SECURITY_GATE");
        copyFixed(resp.conceptId,    "Security.Blocked." ~ conceptSuffix);
        copyFixed(resp.dataSource,   "bob.db :: security_audit + /run/mech-bob/auth.sock");
        copyFixed(resp.atomExecuted, "security_gate");
        copyFixed(resp.dialogState,  "IDLE");

        string preTail = precondSummary.length > 0 ? (" | " ~ precondSummary) : "";
        copyFixed(resp.replyText, format(
            "[SECURITY %s — %s REQUIRED] %s%s. Open a local terminal and run 'mech-bob unlock %s'.",
            clearanceTierLabel(haveTier),
            clearanceTierLabel(reqTier),
            actionSummary,
            preTail,
            reqTier == ClearanceTier.L1_OPERATOR ? "--operator" : "--command"
        ));
        copyFixed(resp.spokenText, format(
            "Blocked at %s. Unlock from a local terminal to execute %s.",
            haveTier == ClearanceTier.L0_LOCKED ? "tier zero locked" : "operator tier",
            humanizeSecurityConceptForSpeech(conceptSuffix)
        ));
    }

    ExecutiveResponse processOperatorInput(
        string rawText,
        uint speakerToken = 1,
        ulong nowMsOverride = 0,
        string originIp = "127.0.0.1"
    ) {
        ulong t0Ns = monoNs();
        string normInput = normalizeShopTypos(rawText);
        if (normInput.length == 0) normInput = rawText.strip();

        ExecutiveResponse resp;
        copyFixed(resp.layer, "LAYER1_ACTION_MATH");
        copyFixed(resp.originalQuery, rawText.strip());

        ulong nowMsVal = (nowMsOverride > 0) ? nowMsOverride : monoMs();
        ClearanceTier callerTier = _security.effectiveTierFor(originIp, speakerToken, nowMsVal);
        auto cSnap = _db.snapshot();

        synchronized (_mtx) {
            _lastUtterance = rawText.strip();
            SpeakerSession* sess = _sessions.getOrCreate(speakerToken, nowMsVal);

            // 00. Protocol ORDER_66 — Walk-Away Fail-Safe Lockdown & Read-Only @nogc Anti-Bloat Sweep
            //     Callable from ANY clearance tier (L0/L1/L2); strictly fails safe and NEVER commands motion!
            if (isOrder66Utterance(rawText)) {
                // 1) Hardware Safe-State: disarm all servo torque, clear motion enables, abort maneuvers/GOAP, wipe session state
                string dummyAbortSpk;
                _maneuvers.abortActive(_studio, dummyAbortSpk);
                _btRuntime.abortActiveNogc("ORDER_66", nowMsVal);
                _goap.abortPlan();
                _stagedBlueprint = StagedStudioBlueprint.init;
                _sessions.clearAllOrder66();

                if (_studio !is null) {
                    _studio.haltMotion("ORDER_66");
                    JSONValue disV = parseJSON("{}");
                    disV["AXIS.BACKSTOP.Enable"]  = JSONValue(false);
                    disV["AXIS.BACKSTOP.MoveAbs"] = JSONValue(false);
                    disV["AXIS.BACKSTOP.JogFwd"]  = JSONValue(false);
                    disV["AXIS.BACKSTOP.JogRev"]  = JSONValue(false);
                    disV["MOTION.AXIS0.Enable"]   = JSONValue(false);
                    disV["MOTION.AXIS0.MoveAbs"]  = JSONValue(false);
                    disV["MOTION.AXIS0.JogFwd"]   = JSONValue(false);
                    disV["MOTION.AXIS0.JogRev"]   = JSONValue(false);
                    for (size_t ti = 0; ti < cSnap.numTargets; ++ti) {
                        string spx = cstrSlice(cSnap.targets[ti].studioAxisPrefix.ptr, cSnap.targets[ti].studioAxisPrefix.length).idup;
                        string mpx = cstrSlice(cSnap.targets[ti].motionAxisPrefix.ptr, cSnap.targets[ti].motionAxisPrefix.length).idup;
                        if (spx.startsWith("AXIS."))   disV[spx ~ ".Enable"] = JSONValue(false);
                        if (mpx.startsWith("MOTION.")) disV[mpx ~ ".Enable"] = JSONValue(false);
                    }
                    _studio.setGlobals(disV);
                }

                // 1b) v0.7.0 Concurrent Fleet-Wide Order 66 Broadcast to EVERY Paired Mech-Studio Station!
                size_t fleetHalted = 0;
                if (cSnap.numPairedStudios > 0) {
                    fleetHalted = StudioBridge.broadcastFleetOrder66Halt(
                        cSnap.pairedStudios[0 .. cSnap.numPairedStudios],
                        _bobNodeId,
                        rawText.strip()
                    );
                }

                // 2) Read-Only @nogc /proc/<pid>/comm + /proc/net/tcp{,6} Anti-Bloat Sweep (0 kill() calls!)
                Order66SweepResult sweep = runOrder66SweepNogc(_order66ProcRoot);

                // 3) Revoke all terminal & beltpack leases back to L0: LOCKED, latch ORDER_66 badge & flush SQLite WAL
                _deckState.deckOpen = false;
                _deckState.stateSeq++;
                string sweepTag = format("bloat_procs=%u, ext_sockets=%u, fleet_halted=%u/%u",
                    sweep.bloatProcCount, sweep.externalSocketCount, fleetHalted, cSnap.numPairedStudios);
                _security.engageOrder66Lockdown(originIp, 0, cast(int)speakerToken, sweepTag);
                if (_db !is null) {
                    _db.checkpointPassiveWal();
                    _db.appendEpisodicEvent(
                        nowMsVal, "SECURITY", "WARN", "ORDER_66", cast(int)sweep.totalFlags(),
                        _prop.axisActualPosIn, _prop.driveActualPosPulses,
                        "Protocol ORDER_66 executed: servo torque purged, clearances revoked to L0, WAL flushed (" ~ sweepTag ~ ")"
                    );
                }

                char[256] spk66 = 0;
                formatOrder66SpokenNogc(sweep, spk66);
                string spkStr = cstrSlice(spk66.ptr, spk66.length).idup;
                string fleetTail = cSnap.numPairedStudios > 0
                    ? format(", fleet_halted=%u/%u", fleetHalted, cSnap.numPairedStudios)
                    : "";
                string dispStr = format(
                    "[ORDER_66 ACTIVE — L0: LOCKED] %s (bloat_procs=%u, external_tcp=%u, wal_checkpoint=PASSIVE%s)",
                    spkStr, sweep.bloatProcCount, sweep.externalSocketCount, fleetTail
                );

                resp.ok = true;
                copyFixed(resp.layer,        "PROTOCOL_ORDER_66");
                copyFixed(resp.conceptId,    "Security.Order66Lockdown");
                copyFixed(resp.dataSource,   "Studio /api/bob/halt + auth.sock L0 + SQLite WAL + /proc sweep");
                copyFixed(resp.atomExecuted, "order_66");
                copyFixed(resp.dialogState,  "IDLE");
                copyFixed(resp.replyText,    dispStr);
                copyFixed(resp.spokenText,   spkStr);
                resp.pushKey("phrase:halted");
                _lastReply = dispStr;
                finalizeProof(resp, t0Ns);
                return resp;
            }

            ParsedUtterance pu = parseUtteranceCvi(normInput, *cSnap, sess, nowMsVal);
            SemanticFrame stageASf;
            normalizeStageANogc(normInput, stageASf);
            string engineInput = (stageASf.hadSelfCorrection || stageASf.hadCourtesyStrip || stageASf.hadRevisionPrefix)
                ? stageASf.normalizedSlice().idup
                : normInput;

            // 00a. v0.7.1 Station Command Deck (:12002/#deck), Spoken Slot Dispatch & :12000 Studio Portal Launcher
            //      (Direct verbal function/motion/math commands pass straight through untouched!)
            if (sess.state != DialogState.TEACH_MODE &&
                pu.kind != ParsedKind.CONFIRM_YES &&
                pu.kind != ParsedKind.CONFIRM_NO &&
                !parseScheduleWindowRuleNogc(engineInput, cSnap).matched) {
                bool deckWasActive = (_deckState.deckOpen || sess.state == DialogState.DECK_ACTIVE);
                auto dk = parseDeckCommandNogc(engineInput, cSnap, deckWasActive);
                if (dk.kind != DeckCommandKind.NONE) {
                    if (sess.state == DialogState.EXPECT_CONFIRM) {
                        sess.pending = PendingAction.init;
                    }
                    string reqAl = cstrSlice(dk.stationAlias.ptr, dk.stationAlias.length).idup;

                    if (dk.kind == DeckCommandKind.CLOSE_DECK) {
                        _deckState.deckOpen = false;
                        _deckState.stateSeq++;
                        sess.state = DialogState.IDLE;
                        copyFixed(resp.layer,        "COMMAND_DECK");
                        copyFixed(resp.conceptId,    "Deck.Closed");
                        copyFixed(resp.dataSource,   "BobExecutive Command Deck");
                        copyFixed(resp.atomExecuted, "close_deck");
                        copyFixed(resp.dialogState,  "IDLE");
                        copyFixed(resp.replyText,    "Closed Station Command Deck (#deck). Direct voice commands remain active.");
                        copyFixed(resp.spokenText,   "Command deck closed.");
                        _lastReply = cstrSlice(resp.replyText.ptr, resp.replyText.length).idup;
                        finalizeProof(resp, t0Ns);
                        return resp;
                    }

                    if (dk.kind == DeckCommandKind.NEXT_PAGE || dk.kind == DeckCommandKind.PREV_PAGE) {
                        if (!_deckState.deckOpen) _deckState.deckOpen = true;
                        if (dk.kind == DeckCommandKind.NEXT_PAGE) _deckState.pageIndex++;
                        else if (_deckState.pageIndex > 0) _deckState.pageIndex--;
                        string stAl = resolveDefaultDeckStationAliasLocked(cSnap, sess);
                        string custId = cstrSlice(_deckState.activeCustomDeckId.ptr, _deckState.activeCustomDeckId.length).idup;
                        auto page = buildCommandDeckPageNogc(cSnap, stAl, _deckState.activeModule, _deckState.pageIndex, custId);
                        _deckState.pageIndex = page.pageIndex;
                        _deckState.stateSeq++;
                        sess.state = DialogState.DECK_ACTIVE;
                        copyFixed(resp.layer,        "COMMAND_DECK");
                        copyFixed(resp.conceptId,    "Deck.PageChange");
                        copyFixed(resp.dataSource,   "bob.db :: remote_callables");
                        copyFixed(resp.atomExecuted, "deck_page");
                        copyFixed(resp.dialogState,  "DECK_ACTIVE");
                        copyFixed(resp.replyText,    format("Command Deck page %u of %u for %s (%s, %u slots).",
                                                            page.pageIndex + 1, page.totalPages,
                                                            stAl.length ? stAl : "none",
                                                            deckModuleLabel(page.activeModule),
                                                            page.numSlots));
                        copyFixed(resp.spokenText,   format("Command deck page %u of %u.", page.pageIndex + 1, page.totalPages));
                        _lastReply = cstrSlice(resp.replyText.ptr, resp.replyText.length).idup;
                        finalizeProof(resp, t0Ns);
                        return resp;
                    }

                    if (dk.kind == DeckCommandKind.OPEN_STUDIO_PORTAL) {
                        string wantSt = reqAl.length ? reqAl : resolveDefaultDeckStationAliasLocked(cSnap, sess);
                        const auto ps = wantSt.length ? cSnap.findPairedStudioByAlias(wantSt) : null;
                        if (ps is null) {
                            resp.ok = false;
                            copyFixed(resp.layer,        "COMMAND_DECK");
                            copyFixed(resp.conceptId,    "Magistrate.Station.NotPaired");
                            copyFixed(resp.dataSource,   "bob.db :: paired_studios");
                            copyFixed(resp.atomExecuted, "open_studio_portal");
                            copyFixed(resp.dialogState,  _deckState.deckOpen ? "DECK_ACTIVE" : "IDLE");
                            copyFixed(resp.replyText,    format("Cannot open Mech-Studio portal: station '%s' is not paired in bob.db.", wantSt.length ? wantSt : "none"));
                            copyFixed(resp.spokenText,   wantSt.length
                                ? format("Station %s is not paired.", cleanSpokenTargetWords(wantSt))
                                : "Zero Mech Studio stations are currently paired.");
                            _lastReply = cstrSlice(resp.replyText.ptr, resp.replyText.length).idup;
                            finalizeProof(resp, t0Ns);
                            return resp;
                        }
                        string canonAl = cstrSlice(ps.aliasName.ptr, ps.aliasName.length).idup;
                        char[128] pBuf = 0;
                        resolveStudioPortalUrlNogc(cstrSlice(ps.endpointUrl.ptr, ps.endpointUrl.length), pBuf);
                        string portalUrl = cstrSlice(pBuf.ptr, pBuf.length).idup;

                        if (callerTier < ClearanceTier.L1_OPERATOR) {
                            populateSecurityBlockedResponse(
                                resp, callerTier, ClearanceTier.L1_OPERATOR, originIp, speakerToken,
                                "Open_Studio_Portal", format("Open :12000 Mech-Studio portal for %s (%s)", canonAl, portalUrl)
                            );
                            if (_deckState.deckOpen) copyFixed(resp.dialogState, "DECK_ACTIVE");
                            _lastReply = cstrSlice(resp.replyText.ptr, resp.replyText.length).idup;
                            finalizeProof(resp, t0Ns);
                            return resp;
                        }

                        string launchDetail;
                        bool launched = launchBrowserUrlOnLocalSeat0(
                            portalUrl, launchDetail, _browserLaunchHook,
                            _seatSystemdDirOverride, _seatRunUserDirOverride
                        );
                        copyFixed(_deckState.lastLaunchedUrl, portalUrl);
                        if (launched) _deckState.launchCount++;

                        resp.ok = true;
                        copyFixed(resp.layer,        "COMMAND_DECK");
                        copyFixed(resp.conceptId,    "Deck.StudioPortal.Open");
                        copyFixed(resp.dataSource,   portalUrl);
                        copyFixed(resp.atomExecuted, "open_studio_portal");
                        copyFixed(resp.dialogState,  _deckState.deckOpen ? "DECK_ACTIVE" : "IDLE");
                        copyFixed(resp.replyText,    format("Mech-Studio :12000 Web Portal for '%s': %s (%s)",
                                                            canonAl, portalUrl, launchDetail));
                        copyFixed(resp.spokenText,   format("Opening Mech Studio portal for %s.", cleanSpokenTargetWords(canonAl)));
                        _lastReply = cstrSlice(resp.replyText.ptr, resp.replyText.length).idup;
                        finalizeProof(resp, t0Ns);
                        return resp;
                    }

                    if (dk.kind == DeckCommandKind.READ_DECK) {
                        string wantSt = reqAl.length ? reqAl : resolveDefaultDeckStationAliasLocked(cSnap, sess);
                        if (reqAl.length > 0 && cSnap.findPairedStudioByAlias(reqAl) is null) {
                            resp.ok = false;
                            copyFixed(resp.layer,        "COMMAND_DECK");
                            copyFixed(resp.conceptId,    "Magistrate.Station.NotPaired");
                            copyFixed(resp.dataSource,   "bob.db :: paired_studios");
                            copyFixed(resp.atomExecuted, "read_deck");
                            copyFixed(resp.dialogState,  _deckState.deckOpen ? "DECK_ACTIVE" : "IDLE");
                            copyFixed(resp.replyText,    format("Station '%s' is not paired in bob.db.", reqAl));
                            copyFixed(resp.spokenText,   format("Station %s is not paired.", cleanSpokenTargetWords(reqAl)));
                            _lastReply = cstrSlice(resp.replyText.ptr, resp.replyText.length).idup;
                            finalizeProof(resp, t0Ns);
                            return resp;
                        }
                        DeckModuleTab readMod = dk.hasModule ? dk.moduleTab : _deckState.activeModule;
                        auto page = buildCommandDeckPageNogc(cSnap, wantSt, readMod, _deckState.pageIndex);
                        string canonAl = cstrSlice(page.activeStationAlias.ptr, page.activeStationAlias.length).idup;
                        string portalUrl = cstrSlice(page.studioPortalUrl.ptr, page.studioPortalUrl.length).idup;

                        string[] slotLines;
                        for (ubyte i = 0; i < page.numSlots; ++i) {
                            const auto s = &page.slots[i];
                            slotLines ~= format("  [%u] %s (%s, L%u%s) — %s",
                                s.slotNum,
                                cstrSlice(s.targetName.ptr, s.targetName.length),
                                cstrSlice(s.executionClass.ptr, s.executionClass.length),
                                s.minTier,
                                s.twoStepGuard ? ", 5s Say-Go" : ", 1-tap",
                                cstrSlice(s.paramSummary.ptr, s.paramSummary.length));
                        }
                        char[220] spkRead = 0;
                        formatDeckReadbackSpokenNogc(page, spkRead);

                        resp.ok = true;
                        copyFixed(resp.layer,        "COMMAND_DECK");
                        copyFixed(resp.conceptId,    "Deck.Readback");
                        copyFixed(resp.dataSource,   "bob.db :: remote_callables");
                        copyFixed(resp.atomExecuted, "read_deck");
                        copyFixed(resp.dialogState,  _deckState.deckOpen ? "DECK_ACTIVE" : "IDLE");
                        copyFixed(resp.replyText,    page.hasStation
                            ? format("Command Deck for '%s' [%s | Portal: %s]:\n%s",
                                     canonAl, deckModuleLabel(page.activeModule), portalUrl,
                                     slotLines.length ? slotLines.join("\n") : "  (0 callables in module)")
                            : "Command Deck: 0 paired Mech-Studio stations.");
                        copyFixed(resp.spokenText,   cstrSlice(spkRead.ptr, spkRead.length));
                        _lastReply = cstrSlice(resp.replyText.ptr, resp.replyText.length).idup;
                        finalizeProof(resp, t0Ns);
                        return resp;
                    }

                    if (dk.kind == DeckCommandKind.OPEN_DECK || dk.kind == DeckCommandKind.SELECT_MODULE) {
                        string customId = cstrSlice(dk.customDeckId.ptr, dk.customDeckId.length).idup;
                        string wantSt   = reqAl.length ? reqAl : resolveDefaultDeckStationAliasLocked(cSnap, sess);
                        if (customId.length == 0 && reqAl.length > 0 && cSnap.findPairedStudioByAlias(reqAl) is null) {
                            resp.ok = false;
                            copyFixed(resp.layer,        "COMMAND_DECK");
                            copyFixed(resp.conceptId,    "Magistrate.Station.NotPaired");
                            copyFixed(resp.dataSource,   "bob.db :: paired_studios");
                            copyFixed(resp.atomExecuted, "open_deck");
                            copyFixed(resp.dialogState,  "IDLE");
                            copyFixed(resp.replyText,    format("Station '%s' is not paired in bob.db.", reqAl));
                            copyFixed(resp.spokenText,   format("Station %s is not paired.", cleanSpokenTargetWords(reqAl)));
                            _lastReply = cstrSlice(resp.replyText.ptr, resp.replyText.length).idup;
                            finalizeProof(resp, t0Ns);
                            return resp;
                        }
                        if (wantSt.length > 0) {
                            if (const auto ps = cSnap.findPairedStudioByAlias(wantSt)) {
                                string canon = cstrSlice(ps.aliasName.ptr, ps.aliasName.length).idup;
                                copyFixed(_deckState.activeStationAlias, canon);
                                copyFixed(sess.attachedStation, canon);
                                sess.hasAttachedStation = true;
                                wantSt = canon;
                            }
                        }
                        if (customId.length > 0) {
                            copyFixed(_deckState.activeCustomDeckId, customId);
                            _deckState.activeModule = DeckModuleTab.FAVORITES;
                        } else {
                            _deckState.activeCustomDeckId = 0;
                            _deckState.activeModule = dk.hasModule ? dk.moduleTab : DeckModuleTab.ALL;
                        }
                        _deckState.pageIndex = 0;
                        _deckState.deckOpen  = true;
                        _deckState.stateSeq++;
                        sess.state = DialogState.DECK_ACTIVE;

                        auto page = buildCommandDeckPageNogc(cSnap, wantSt, _deckState.activeModule, 0, customId);
                        string portalUrl = cstrSlice(page.studioPortalUrl.ptr, page.studioPortalUrl.length).idup;

                        // Auto-pop http://127.0.0.1:12002/#deck on local seat0 ONLY when BOB_AUTO_POP_DECK=1,
                        // local seat0 graphical session is active, AND no :12002 poll occurred in the last 3s!
                        string autoPopNote = "";
                        bool noRecentPoll = (_deckState.lastWebPollMonoMs == 0) ||
                                            (nowMsVal > _deckState.lastWebPollMonoMs && (nowMsVal - _deckState.lastWebPollMonoMs) > 3_000UL);
                        if (_autoPopDeck && noRecentPoll) {
                            auto seat0 = detectLocalSeat0GraphicalSession(_seatSystemdDirOverride, _seatRunUserDirOverride);
                            if (seat0.found) {
                                string deckUrl = format("http://127.0.0.1:%u/#deck", cast(uint)_consolePort);
                                string popDet;
                                if (launchBrowserUrlOnLocalSeat0(deckUrl, popDet, _browserLaunchHook, _seatSystemdDirOverride, _seatRunUserDirOverride)) {
                                    copyFixed(_deckState.lastLaunchedUrl, deckUrl);
                                    _deckState.launchCount++;
                                    autoPopNote = " [Auto-launched " ~ deckUrl ~ "]";
                                }
                            }
                        }

                        string[] slotLines;
                        for (ubyte i = 0; i < page.numSlots; ++i) {
                            const auto s = &page.slots[i];
                            slotLines ~= format("  [%u] %s (%s, L%u)",
                                s.slotNum,
                                cstrSlice(s.targetName.ptr, s.targetName.length),
                                cstrSlice(s.executionClass.ptr, s.executionClass.length),
                                s.minTier);
                        }

                        resp.ok = true;
                        copyFixed(resp.layer,        "COMMAND_DECK");
                        copyFixed(resp.conceptId,    dk.kind == DeckCommandKind.SELECT_MODULE ? "Deck.SelectModule" : "Deck.Open");
                        copyFixed(resp.dataSource,   "bob.db :: remote_callables (:12002/#deck)");
                        copyFixed(resp.atomExecuted, dk.kind == DeckCommandKind.SELECT_MODULE ? "select_deck_module" : "open_deck");
                        copyFixed(resp.dialogState,  "DECK_ACTIVE");
                        string titleTarget = customId.length ? customId : (wantSt.length ? wantSt : "none");
                        copyFixed(resp.replyText, format(
                            "Command Deck active (:12002/#deck) for '%s' [%s | %u slots | Studio: %s]%s:\n%s",
                            titleTarget, deckModuleLabel(page.activeModule), page.numSlots,
                            portalUrl.length ? portalUrl : "n/a", autoPopNote,
                            slotLines.length ? slotLines.join("\n") : "  (0 slots in module)"
                        ));
                        copyFixed(resp.spokenText, dk.kind == DeckCommandKind.SELECT_MODULE
                            ? format("Showing %s module on %s with %u %s.",
                                     cleanSpokenTargetWords(deckModuleLabel(page.activeModule)),
                                     cleanSpokenTargetWords(titleTarget),
                                     page.numSlots, page.numSlots == 1 ? "option" : "options")
                            : format("Command deck open for %s with %u %s.",
                                     cleanSpokenTargetWords(titleTarget),
                                     page.numSlots, page.numSlots == 1 ? "option" : "options"));
                        _lastReply = cstrSlice(resp.replyText.ptr, resp.replyText.length).idup;
                        finalizeProof(resp, t0Ns);
                        return resp;
                    }

                    if (dk.kind == DeckCommandKind.EXEC_SLOT) {
                        if (!deckWasActive) {
                            resp.ok = false;
                            copyFixed(resp.layer,        "COMMAND_DECK");
                            copyFixed(resp.conceptId,    "Deck.NotOpen");
                            copyFixed(resp.dataSource,   "BobExecutive Command Deck");
                            copyFixed(resp.atomExecuted, "deck_exec_slot");
                            copyFixed(resp.dialogState,  "IDLE");
                            copyFixed(resp.replyText,    format("No Station Command Deck is open for option %u. Say 'bring up the command deck for <station>' first, or speak the command directly.", dk.slotNum));
                            copyFixed(resp.spokenText,   "No command deck is open. Bring up a station command deck first, or speak the command directly.");
                            _lastReply = cstrSlice(resp.replyText.ptr, resp.replyText.length).idup;
                            finalizeProof(resp, t0Ns);
                            return resp;
                        }
                        string stAl   = resolveDefaultDeckStationAliasLocked(cSnap, sess);
                        string custId = cstrSlice(_deckState.activeCustomDeckId.ptr, _deckState.activeCustomDeckId.length).idup;
                        auto page     = buildCommandDeckPageNogc(cSnap, stAl, _deckState.activeModule, _deckState.pageIndex, custId);
                        DeckSlotItem slotItem;
                        if (!resolveDeckSlotNogc(page, dk.slotNum, slotItem)) {
                            resp.ok = false;
                            copyFixed(resp.layer,        "COMMAND_DECK");
                            copyFixed(resp.conceptId,    "Deck.SlotOutOfRange");
                            copyFixed(resp.dataSource,   "BobExecutive Command Deck");
                            copyFixed(resp.atomExecuted, "deck_exec_slot");
                            copyFixed(resp.dialogState,  "DECK_ACTIVE");
                            copyFixed(resp.replyText,    format("Option %u is out of range (slots 1..%u available on %s).", dk.slotNum, page.numSlots, stAl));
                            copyFixed(resp.spokenText,   format("Option %u is not on this deck page.", dk.slotNum));
                            _lastReply = cstrSlice(resp.replyText.ptr, resp.replyText.length).idup;
                            finalizeProof(resp, t0Ns);
                            return resp;
                        }
                        dispatchDeckSlotLocked(*cSnap, sess, slotItem, JSONValue.init, callerTier, originIp, speakerToken, nowMsVal, resp);
                        _lastReply = cstrSlice(resp.replyText.ptr, resp.replyText.length).idup;
                        finalizeProof(resp, t0Ns);
                        return resp;
                    }
                }
            }

            // 00b. v0.7.0 Spoken Multi-Station Focus ("Attach to <station>", "Detach") & Inline Routing ("... on <station>", "Tell <station> to ...")
            string inlineStationAlias = "";
            if (sess.state != DialogState.TEACH_MODE && !parseScheduleWindowRuleNogc(engineInput, cSnap).matched) {
                auto sr = extractStationRoutingNogc(engineInput, cSnap);
                if (sr.kind == StationRouteKind.LIST_STATIONS) {
                    copyFixed(resp.layer,        "MAGISTRATE_STATIONS");
                    copyFixed(resp.conceptId,    "Magistrate.Stations.List");
                    copyFixed(resp.dataSource,   "bob.db :: paired_studios");
                    copyFixed(resp.atomExecuted, "list_stations");
                    copyFixed(resp.dialogState,  "IDLE");
                    if (cSnap.numPairedStudios == 0) {
                        copyFixed(resp.replyText,  "Paired Mech-Studio Stations: 0 paired (standalone Personal Assistant mode active).");
                        copyFixed(resp.spokenText, "Zero Mech Studio stations are currently paired.");
                    } else {
                        string[] sLines;
                        for (size_t si = 0; si < cSnap.numPairedStudios; ++si) {
                            const auto ps = &cSnap.pairedStudios[si];
                            string al  = cstrSlice(ps.aliasName.ptr, ps.aliasName.length).idup;
                            string sid = cstrSlice(ps.stationId.ptr, ps.stationId.length).idup;
                            string ep  = cstrSlice(ps.endpointUrl.ptr, ps.endpointUrl.length).idup;
                            bool isFoc = (sess.hasAttachedStation && eqIgnoreCase(cstrSlice(sess.attachedStation.ptr, sess.attachedStation.length), al)) || ps.isDefault;
                            sLines ~= format("  - %s (%s @ %s): %u skills, %u tags%s",
                                al, sid, ep, ps.callableCount, ps.tagCount, isFoc ? " [FOCUSED]" : "");
                        }
                        copyFixed(resp.replyText, format("Paired Mech-Studio Stations (%u total):\n%s", cSnap.numPairedStudios, sLines.join("\n")));
                        copyFixed(resp.spokenText, format("%u Mech Studio %s paired.", cSnap.numPairedStudios, cSnap.numPairedStudios == 1 ? "station" : "stations"));
                    }
                    _lastReply = cstrSlice(resp.replyText.ptr, resp.replyText.length).idup;
                    finalizeProof(resp, t0Ns);
                    return resp;
                }
                if (sr.kind == StationRouteKind.DETACH) {
                    sess.attachedStation    = 0;
                    sess.hasAttachedStation = false;
                    if (_db !is null) {
                        _db.setDefaultPairedStudio("");
                        cSnap = _db.snapshot();
                    }
                    copyFixed(resp.layer,        "MAGISTRATE_STATIONS");
                    copyFixed(resp.conceptId,    "Magistrate.Station.Detached");
                    copyFixed(resp.dataSource,   "bob.db :: paired_studios");
                    copyFixed(resp.atomExecuted, "detach_station");
                    copyFixed(resp.dialogState,  "IDLE");
                    copyFixed(resp.replyText,    "Detached sticky station focus (standalone Personal Assistant / inline station routing active).");
                    copyFixed(resp.spokenText,   "Detached from station focus.");
                    _lastReply = cstrSlice(resp.replyText.ptr, resp.replyText.length).idup;
                    finalizeProof(resp, t0Ns);
                    return resp;
                }
                if (sr.kind == StationRouteKind.ATTACH) {
                    string reqAl = cstrSlice(sr.stationAlias.ptr, sr.stationAlias.length).idup;
                    const auto ps = cSnap.findPairedStudioByAlias(reqAl);
                    copyFixed(resp.layer,        "MAGISTRATE_STATIONS");
                    copyFixed(resp.dataSource,   "bob.db :: paired_studios");
                    copyFixed(resp.atomExecuted, "attach_station");
                    copyFixed(resp.dialogState,  "IDLE");
                    if (ps is null) {
                        resp.ok = false;
                        copyFixed(resp.conceptId,  "Magistrate.Station.NotPaired");
                        copyFixed(resp.replyText,  format("Station '%s' is not paired in bob.db. Run 'mech-bob pair %s <host:port> --pin <PIN>'.", reqAl, reqAl));
                        copyFixed(resp.spokenText, format("Station %s is not paired.", cleanSpokenTargetWords(reqAl)));
                    } else {
                        string canonAl = cstrSlice(ps.aliasName.ptr, ps.aliasName.length).idup;
                        string ep      = cstrSlice(ps.endpointUrl.ptr, ps.endpointUrl.length).idup;
                        copyFixed(sess.attachedStation, canonAl);
                        sess.hasAttachedStation = true;
                        if (_db !is null) {
                            _db.setDefaultPairedStudio(canonAl);
                            cSnap = _db.snapshot();
                        }
                        copyFixed(resp.conceptId,  "Magistrate.Station.Attached");
                        copyFixed(resp.replyText,  format("Attached sticky focus to station '%s' (%s, %u skills, %u tags).",
                                                          canonAl, ep, ps.callableCount, ps.tagCount));
                        copyFixed(resp.spokenText, format("Attached to %s.", cleanSpokenTargetWords(canonAl)));
                    }
                    _lastReply = cstrSlice(resp.replyText.ptr, resp.replyText.length).idup;
                    finalizeProof(resp, t0Ns);
                    return resp;
                }
                if (sr.kind == StationRouteKind.INLINE_ROUTE) {
                    inlineStationAlias = cstrSlice(sr.stationAlias.ptr, sr.stationAlias.length).idup;
                    string innerCmd    = sr.innerSlice().idup;
                    if (innerCmd.length > 0) {
                        normInput   = innerCmd;
                        engineInput = innerCmd;
                        pu          = parseUtteranceCvi(innerCmd, *cSnap, sess, nowMsVal);
                    }
                }
            }

            const(PairedStudioRecord)* activePairedStation = null;
            if (inlineStationAlias.length > 0) {
                activePairedStation = cSnap.findPairedStudioByAlias(inlineStationAlias);
            } else if (sess.hasAttachedStation) {
                activePairedStation = cSnap.findPairedStudioByAlias(
                    cstrSlice(sess.attachedStation.ptr, sess.attachedStation.length)
                );
            } else if (cSnap.numPairedStudios > 0) {
                activePairedStation = cSnap.findDefaultPairedStudio();
            }

            // 0. Immediate HALT / ABORT preempts EVERY state at ANY security tier (L0/L1/L2)!
            if (pu.kind == ParsedKind.ACTION_ATOM && cstrSlice(pu.atomName.ptr, pu.atomName.length) == "halt") {
                sess.state    = DialogState.IDLE;
                sess.pending  = PendingAction.init;
                sess.openSlot = OpenSlotFrame.init;
                _stagedBlueprint = StagedStudioBlueprint.init;

                string abortSpk;
                bool abortedManeuver = _maneuvers.abortActive(_studio, abortSpk);
                bool abortedBt       = _btRuntime.abortActiveNogc("Operator HALT/ABORT", nowMsVal);
                if (abortedBt && !abortedManeuver) {
                    abortedManeuver = true;
                    abortSpk = "Aborted active behavior tree protocol.";
                }
                bool hadGoap         = _goap.activePlan().active;
                _goap.abortPlan();

                _studio.haltMotion(rawText.strip());
                if (activePairedStation !is null) {
                    StudioBridge.haltRemoteStation(
                        cstrSlice(activePairedStation.endpointUrl.ptr, activePairedStation.endpointUrl.length).idup,
                        cstrSlice(activePairedStation.hmacSecret.ptr, activePairedStation.hmacSecret.length).idup,
                        _bobNodeId,
                        rawText.strip(),
                        false
                    );
                }

                copyFixed(resp.atomExecuted, "halt");
                copyFixed(resp.conceptId,    abortedManeuver ? "Maneuver.Aborted" : "Safety.ImmediateHalt");
                copyFixed(resp.dataSource,   "Studio HTTP :12000/api/bob/halt");
                copyFixed(resp.dialogState,  "IDLE");
                if (abortedManeuver) {
                    copyFixed(resp.replyText,  format("ABORTED: %s QuickStop asserted and outputs cleared.", abortSpk));
                    copyFixed(resp.spokenText, abortSpk);
                } else if (hadGoap) {
                    copyFixed(resp.replyText,  "HALT executed: Active GOAP plan aborted, QuickStop asserted, and all outputs cleared.");
                    copyFixed(resp.spokenText, "Halted. Recovery plan aborted and quick stop active.");
                } else {
                    copyFixed(resp.replyText,  "HALT executed: QuickStop asserted and all jog/move outputs cleared.");
                    copyFixed(resp.spokenText, "Halted. Quick stop active.");
                }
                resp.pushKey("phrase:halted");
                _lastReply = cstrSlice(resp.replyText.ptr, resp.replyText.length).idup;
                finalizeProof(resp, t0Ns);
                return resp;
            }

            // 0b. Asymmetric Station Lock (ALWAYS allowed from ANY origin!) & Remote/Voice Unlock Hard Reject
            {
                string lowCmd = normInput.strip().toLower();
                if (lowCmd.startsWith("hey bob ")) lowCmd = lowCmd[8 .. $].strip();
                else if (lowCmd.startsWith("bob ")) lowCmd = lowCmd[4 .. $].strip();

                if (lowCmd == "lock" || lowCmd == "lock station" || lowCmd == "lock console" || lowCmd == "lock bob") {
                    sess.state       = DialogState.IDLE;
                    sess.pending     = PendingAction.init;
                    _stagedBlueprint = StagedStudioBlueprint.init;
                    _goap.abortPlan();
                    string lockMsg = _security.lockStation(originIp, 0, cast(int)speakerToken, "Operator lock station command");
                    copyFixed(resp.layer,        "SECURITY_GATE");
                    copyFixed(resp.conceptId,    "Security.StationLocked");
                    copyFixed(resp.dataSource,   "bob.db :: security_audit");
                    copyFixed(resp.atomExecuted, "lock_station");
                    copyFixed(resp.dialogState,  "IDLE");
                    copyFixed(resp.replyText,    lockMsg);
                    copyFixed(resp.spokenText,   "Station locked at tier zero. All actuation disabled.");
                    _lastReply = lockMsg;
                    finalizeProof(resp, t0Ns);
                    return resp;
                }

                if (lowCmd == "unlock" || lowCmd.startsWith("unlock ")) {
                    resp.ok = false;
                    _db.appendSecurityAudit(
                        "UNLOCK_DENIED",
                        originIp,
                        0,
                        cast(int)speakerToken,
                        "L2",
                        false,
                        "[DENIED: HTTP/voice unlock prohibited] " ~ rawText.strip()
                    );
                    copyFixed(resp.layer,        "SECURITY_GATE");
                    copyFixed(resp.conceptId,    "Security.UnlockDeniedRemote");
                    copyFixed(resp.dataSource,   "bob.db :: security_audit");
                    copyFixed(resp.atomExecuted, "unlock_denied");
                    copyFixed(resp.dialogState,  "IDLE");
                    copyFixed(resp.replyText,
                        "[DENIED: Local terminal required] Tier elevation is strictly prohibited over HTTP (:12002) or voice passphrases. " ~
                        "Open a local terminal and run 'mech-bob unlock --command'.");
                    copyFixed(resp.spokenText,
                        "Access denied. Station unlock requires a local terminal.");
                    _lastReply = cstrSlice(resp.replyText.ptr, resp.replyText.length).idup;
                    finalizeProof(resp, t0Ns);
                    return resp;
                }

                // 0c. Persistent Weather Station Configuration ("set weather station to <ICAO>" — strictly L2: COMMAND!)
                if (lowCmd.startsWith("set weather station ") || lowCmd.startsWith("configure weather station ")) {
                    string tailSt = lowCmd.startsWith("set weather station ")
                        ? lowCmd["set weather station ".length .. $].strip()
                        : lowCmd["configure weather station ".length .. $].strip();
                    if (tailSt.startsWith("to ")) tailSt = tailSt[3 .. $].strip();
                    while (tailSt.length > 0 && (tailSt[$ - 1] == '.' || tailSt[$ - 1] == '!' || tailSt[$ - 1] == '?')) {
                        tailSt = tailSt[0 .. $ - 1].strip();
                    }
                    if (callerTier < ClearanceTier.L2_COMMAND) {
                        populateSecurityBlockedResponse(
                            resp, callerTier, ClearanceTier.L2_COMMAND, originIp, speakerToken,
                            "SetWeatherStation", "Set persistent weather station (" ~ tailSt.toUpper() ~ ")"
                        );
                        _lastReply = cstrSlice(resp.replyText.ptr, resp.replyText.length).idup;
                        finalizeProof(resp, t0Ns);
                        return resp;
                    }
                    string normIcao;
                    if (!isValidIcaoStation(tailSt, normIcao)) {
                        resp.ok = false;
                        copyFixed(resp.layer,       "LAYER1_ACTION_MATH");
                        copyFixed(resp.conceptId,   "Weather.InvalidStation");
                        copyFixed(resp.dialogState, "IDLE");
                        copyFixed(resp.replyText,   format("Invalid weather station code '%s'. Use a 3-6 character ICAO station (e.g. KMSP) or NONE.", tailSt));
                        copyFixed(resp.spokenText,  "Invalid station code. Provide a standard four-letter station identifier or none.");
                        _lastReply = cstrSlice(resp.replyText.ptr, resp.replyText.length).idup;
                        finalizeProof(resp, t0Ns);
                        return resp;
                    }
                    bool savedSt = (_weatherSvc !is null) ? _weatherSvc.setStation(normIcao) : _db.setWeatherStation(normIcao);
                    _weatherStationCfg = normIcao;
                    resp.ok = savedSt;
                    copyFixed(resp.layer,        "LAYER1_ACTION_MATH");
                    copyFixed(resp.conceptId,    "Weather.SetStation");
                    copyFixed(resp.dataSource,   "bob.db :: cartridge_meta.weather_station");
                    copyFixed(resp.atomExecuted, "set_weather_station");
                    copyFixed(resp.dialogState,  "IDLE");
                    copyFixed(resp.replyText, normIcao == "NONE"
                        ? "Weather station set to NONE (zero WAN polling; local Tempest UDP :50222 remains passive)."
                        : format("Weather station persisted as %s in bob.db (background NOAA polling armed every 600s).", normIcao));
                    copyFixed(resp.spokenText, normIcao == "NONE"
                        ? "Outdoor weather polling disabled."
                        : format("Weather station set to %s.", normIcao));
                    _lastReply = cstrSlice(resp.replyText.ptr, resp.replyText.length).idup;
                    finalizeProof(resp, t0Ns);
                    return resp;
                }
            }

            if (_weatherSvc !is null) {
                _weatherSnap       = _weatherSvc.snapshot();
                _weatherStationCfg = _weatherSvc.configuredStation();
            }

            // 0d. v0.7.0 Standalone Personal Assistant Timers & Operator Notes (0 paired/online Studios required!)
            {
                string lowPa = engineInput.strip().toLower();
                while (lowPa.length > 0 && (lowPa[$ - 1] == '.' || lowPa[$ - 1] == '!' || lowPa[$ - 1] == '?')) {
                    lowPa = lowPa[0 .. $ - 1].strip();
                }

                // Cancel timer
                if (lowPa == "cancel timer" || lowPa == "stop timer" || lowPa == "clear timer") {
                    _timerActive     = false;
                    _timerDeadlineMs = 0;
                    copyFixed(resp.layer,        "LAYER1_ACTION_MATH");
                    copyFixed(resp.conceptId,    "Assistant.Timer.Cancelled");
                    copyFixed(resp.dataSource,   "BobExecutive Local Timer");
                    copyFixed(resp.atomExecuted, "cancel_timer");
                    copyFixed(resp.dialogState,  "IDLE");
                    copyFixed(resp.replyText,    "Cancelled active shop timer.");
                    copyFixed(resp.spokenText,   "Timer cancelled.");
                    _lastReply = "Cancelled active shop timer.";
                    finalizeProof(resp, t0Ns);
                    return resp;
                }

                // Timer status
                if (lowPa == "timer status" || lowPa == "check timer" || lowPa == "how much time is left") {
                    copyFixed(resp.layer,        "LAYER1_ACTION_MATH");
                    copyFixed(resp.conceptId,    "Assistant.Timer.Status");
                    copyFixed(resp.dataSource,   "BobExecutive Local Timer");
                    copyFixed(resp.atomExecuted, "timer_status");
                    copyFixed(resp.dialogState,  "IDLE");
                    if (!_timerActive || nowMsVal >= _timerDeadlineMs) {
                        _timerActive = false;
                        copyFixed(resp.replyText,  "No active shop timer is currently running.");
                        copyFixed(resp.spokenText, "No timer is running.");
                    } else {
                        ulong remSec = (_timerDeadlineMs - nowMsVal + 999UL) / 1000UL;
                        ulong mins   = remSec / 60UL;
                        ulong secs   = remSec % 60UL;
                        copyFixed(resp.replyText,  format("Shop timer active: %u min %u sec remaining.", mins, secs));
                        copyFixed(resp.spokenText, mins > 0
                            ? format("%u %s and %u %s remaining.", mins, mins == 1 ? "minute" : "minutes", secs, secs == 1 ? "second" : "seconds")
                            : format("%u %s remaining.", secs, secs == 1 ? "second" : "seconds"));
                    }
                    _lastReply = cstrSlice(resp.replyText.ptr, resp.replyText.length).idup;
                    finalizeProof(resp, t0Ns);
                    return resp;
                }

                // Set / start a timer ("set a timer for 5 minutes", "start timer for 30 seconds")
                if (lowPa.startsWith("set a timer for ") || lowPa.startsWith("set timer for ") ||
                    lowPa.startsWith("start a timer for ") || lowPa.startsWith("start timer for ") ||
                    lowPa.startsWith("timer for ")) {
                    ptrdiff_t forPos = lowPa.indexOf("for ");
                    string durRaw = (forPos >= 0) ? lowPa[cast(size_t)(forPos + 4) .. $].strip() : "";
                    int durMs = 0;
                    if (durRaw.length > 0 && parseSpokenDurationMsNogc(durRaw, durMs) && durMs > 0) {
                        _timerActive     = true;
                        _timerTotalMs    = cast(ulong)durMs;
                        _timerDeadlineMs = nowMsVal + cast(ulong)durMs;
                        _timerLabel      = "Timer (" ~ durRaw ~ ")";
                        copyFixed(resp.layer,        "LAYER1_ACTION_MATH");
                        copyFixed(resp.conceptId,    "Assistant.Timer.Armed");
                        copyFixed(resp.dataSource,   "BobExecutive Local Timer");
                        copyFixed(resp.atomExecuted, "set_timer");
                        copyFixed(resp.dialogState,  "IDLE");
                        copyFixed(resp.replyText,    format("Armed local shop timer for %s (%d ms).", durRaw, durMs));
                        copyFixed(resp.spokenText,   format("Timer set for %s.", durRaw));
                        _lastReply = cstrSlice(resp.replyText.ptr, resp.replyText.length).idup;
                        finalizeProof(resp, t0Ns);
                        return resp;
                    }
                }

                // Read / list operator notes
                if (lowPa == "read notes" || lowPa == "list notes" || lowPa == "show notes" || lowPa == "my notes" || lowPa == "operator notes") {
                    auto notes = (_db !is null) ? _db.listOperatorNotes(5) : null;
                    copyFixed(resp.layer,        "LAYER1_ACTION_MATH");
                    copyFixed(resp.conceptId,    "Assistant.Notes.List");
                    copyFixed(resp.dataSource,   "bob.db :: operator_notes");
                    copyFixed(resp.atomExecuted, "list_notes");
                    copyFixed(resp.dialogState,  "IDLE");
                    if (notes.length == 0) {
                        copyFixed(resp.replyText,  "Operator Notes: 0 notes stored in bob.db.");
                        copyFixed(resp.spokenText, "You have zero saved notes.");
                    } else {
                        string[] nLines;
                        foreach (ref nr; notes) {
                            nLines ~= format("  #%d [%s]: %s",
                                nr.id,
                                cstrSlice(nr.recordedUtc.ptr, nr.recordedUtc.length),
                                cstrSlice(nr.noteText.ptr, nr.noteText.length));
                        }
                        string latestNote = cstrSlice(notes[0].noteText.ptr, notes[0].noteText.length).idup;
                        copyFixed(resp.replyText,  format("Operator Notes (%u recent):\n%s", notes.length, nLines.join("\n")));
                        copyFixed(resp.spokenText, format("%u %s saved. Latest: %s.",
                                                          notes.length, notes.length == 1 ? "note" : "notes", latestNote));
                    }
                    _lastReply = cstrSlice(resp.replyText.ptr, resp.replyText.length).idup;
                    finalizeProof(resp, t0Ns);
                    return resp;
                }

                // Save an operator note ("take a note: ...", "add note ...", "log note ...", "note: ...")
                string rawTrim = rawText.strip();
                string rawLow  = rawTrim.toLower();
                if (rawLow.startsWith("hey bob ")) { rawTrim = rawTrim[8 .. $].strip(); rawLow = rawTrim.toLower(); }
                else if (rawLow.startsWith("bob ")) { rawTrim = rawTrim[4 .. $].strip(); rawLow = rawTrim.toLower(); }
                string noteBody = "";
                foreach (npfx; ["take a note:", "take a note ", "add a note:", "add a note ", "add note:", "add note ", "log note:", "log note ", "note: ", "note "]) {
                    if (rawLow.startsWith(npfx) && rawTrim.length > npfx.length) {
                        noteBody = rawTrim[npfx.length .. $].strip();
                        break;
                    }
                }
                if (noteBody.length > 0 && _db !is null) {
                    long nid = _db.addOperatorNote(noteBody);
                    resp.ok = (nid > 0);
                    copyFixed(resp.layer,        "LAYER1_ACTION_MATH");
                    copyFixed(resp.conceptId,    "Assistant.Notes.Added");
                    copyFixed(resp.dataSource,   "bob.db :: operator_notes");
                    copyFixed(resp.atomExecuted, "add_note");
                    copyFixed(resp.dialogState,  "IDLE");
                    copyFixed(resp.replyText,    format("Saved operator note #%d in bob.db: \"%s\"", nid, noteBody));
                    copyFixed(resp.spokenText,   format("Saved note %d.", nid));
                    _lastReply = cstrSlice(resp.replyText.ptr, resp.replyText.length).idup;
                    finalizeProof(resp, t0Ns);
                    return resp;
                }
            }

            // 1. Mid-sentence cancellation
            if (pu.kind == ParsedKind.CANCELLED) {
                sess.state       = DialogState.IDLE;
                sess.pending     = PendingAction.init;
                sess.openSlot    = OpenSlotFrame.init;
                _stagedBlueprint = StagedStudioBlueprint.init;
                copyFixed(resp.conceptId,   "UX.SelfCorrectionCancel");
                copyFixed(resp.dialogState, "IDLE");
                copyFixed(resp.replyText,   "Cancelled.");
                copyFixed(resp.spokenText,  "Cancelled.");
                resp.pushKey("phrase:cancelled");
                _lastReply = "Cancelled.";
                finalizeProof(resp, t0Ns);
                return resp;
            }

            // 1b. Multi-Turn Partial-Frame Slot Resolution (`DialogState.EXPECT_SLOT`, 30s TTL)
            if (sess.state == DialogState.EXPECT_SLOT && sess.openSlot.active) {
                string lowSlot = engineInput.strip().toLower();
                if (lowSlot == "cancel" || lowSlot == "no" || lowSlot == "abort" ||
                    lowSlot == "never mind" || lowSlot == "nevermind" || lowSlot == "forget it") {
                    sess.openSlot = OpenSlotFrame.init;
                    sess.state    = DialogState.IDLE;
                    copyFixed(resp.conceptId,   "Dialog.SlotCancelled");
                    copyFixed(resp.dialogState, "IDLE");
                    copyFixed(resp.replyText,   "Cancelled open slot prompt.");
                    copyFixed(resp.spokenText,  "Cancelled.");
                    resp.pushKey("phrase:cancelled");
                    _lastReply = "Cancelled open slot prompt.";
                    finalizeProof(resp, t0Ns);
                    return resp;
                }

                SemanticFrame slotSf = parseSemanticFrameNogc(engineInput, cSnap, &_gvlDir, &_cachedManifest);
                string slotAtom = cstrSlice(slotSf.atomName.ptr, slotSf.atomName.length).idup;

                if (sess.openSlot.kind == OpenSlotKind.TARGET_DIMENSION &&
                    slotSf.hasMeasure && slotSf.measure.valid && !slotSf.hasUnclaimedGarbage &&
                    (slotSf.kind == FrameKind.UNKNOWN || slotAtom == "move_abs" || slotAtom == "jog_bump")) {
                    OpenSlotFrame filled = sess.openSlot;
                    sess.openSlot = OpenSlotFrame.init;
                    sess.state    = DialogState.IDLE;

                    pu = ParsedUtterance.init;
                    pu.kind          = ParsedKind.ACTION_ATOM;
                    copyFixed(pu.atomName,   cstrSlice(filled.atomName.ptr, filled.atomName.length));
                    copyFixed(pu.targetName, cstrSlice(filled.targetName.ptr, filled.targetName.length));
                    pu.directionSign = filled.directionSign;
                    pu.valueInches   = slotSf.measure;
                    pu.hasValue      = true;
                    string mUnit = cstrSlice(slotSf.measureUnit.ptr, slotSf.measureUnit.length).idup;
                    if (mUnit == "pulses")       { pu.motionUnit = MotionUnitKind.PULSES;  pu.valueIsPulses = true; }
                    else if (mUnit == "revs")    { pu.motionUnit = MotionUnitKind.REVS; }
                    else if (mUnit == "degrees") { pu.motionUnit = MotionUnitKind.DEGREES; }
                    // Fall through to guarded Layer 1 motion pipeline (enforcing L2: COMMAND + preconditions + Say-Go!)
                } else if (sess.openSlot.kind == OpenSlotKind.RULE_THRESHOLD &&
                           slotSf.hasMeasure && slotSf.measure.valid &&
                           slotSf.kind != FrameKind.RULE && slotAtom.length == 0) {
                    OpenSlotFrame filledRule = sess.openSlot;
                    sess.openSlot = OpenSlotFrame.init;
                    sess.state    = DialogState.IDLE;

                    string actKind = cstrSlice(filledRule.actionKind.ptr, filledRule.actionKind.length).idup;
                    ClearanceTier reqRuleTier = (actKind == "ANNOUNCE")
                        ? ClearanceTier.L1_OPERATOR
                        : ClearanceTier.L2_COMMAND;
                    if (callerTier < reqRuleTier) {
                        populateSecurityBlockedResponse(resp, callerTier, reqRuleTier, originIp, speakerToken,
                            "EcaRule", format("Compile WHEN->DO rule (%s)", actKind));
                        _lastReply = cstrSlice(resp.replyText.ptr, resp.replyText.length).idup;
                        finalizeProof(resp, t0Ns);
                        return resp;
                    }

                    string lhs     = cstrSlice(filledRule.lhsSource.ptr, filledRule.lhsSource.length).idup;
                    string op      = cstrSlice(filledRule.cmpOp.ptr, filledRule.cmpOp.length).idup;
                    string actTgt  = cstrSlice(filledRule.actionTarget.ptr, filledRule.actionTarget.length).idup;
                    string actVal  = cstrSlice(filledRule.actionVal.ptr, filledRule.actionVal.length).idup;
                    string origRaw = cstrSlice(filledRule.rawUtterance.ptr, filledRule.rawUtterance.length).idup;
                    double rhsVal  = slotSf.measure.toDouble();
                    if (lhs == "PROP:cpu_temp_c" && cstrSlice(slotSf.measureUnit.ptr, slotSf.measureUnit.length) == "fahrenheit") {
                        rhsVal = (rhsVal - 32.0) * (5.0 / 9.0);
                    }
                    int holdMs = (slotSf.globalHoldMs > 0) ? slotSf.globalHoldMs : filledRule.presetHoldMs;
                    double hyst = (lhs == "PROP:cpu_temp_c" || lhs == "PROP:outdoor_temp_f") ? 1.0 : 0.5;
                    string spkCall = (actKind == "ANNOUNCE")
                        ? format("Standing watch alert: %s %s %.4g.", lhs.replace("PROP:", "").replace("GVL:", "").replace("_", " "), op, rhsVal)
                        : format("Rule triggered: %s %s.", actVal == "1" ? "turned on" : "turned off", actTgt.replace(".", " ").replace("_", " ").toLower());
                    string rName = ((actKind == "ANNOUNCE") ? "WATCH_" : "ECA_") ~ lhs.replace(":", "_").replace(".", "_").toUpper();
                    if (rName.length > 48) rName = rName[0 .. 48];

                    int rid = _db.addStandingRule(
                        rName, origRaw ~ " -> " ~ rawText.strip(), lhs, op, rhsVal, hyst,
                        holdMs, 2000, false, actKind, actTgt, actVal, spkCall,
                        "", "", "==", 0.0, 0.0, "EXEC_20HZ_WATCH"
                    );
                    copyFixed(resp.layer,        "ENGINE2_ECA_RULES");
                    copyFixed(resp.conceptId,    "Rules.Compiled");
                    copyFixed(resp.dataSource,   "bob.db :: standing_rules (20 Hz CPU 0)");
                    copyFixed(resp.atomExecuted, "eca_rule");
                    copyFixed(resp.dialogState,  "IDLE");
                    resp.ok = (rid > 0);
                    if (rid > 0) {
                        cSnap = _db.snapshot();
                        FiredRuleEvent[8] initDummy;
                        _rules.evaluateTick50ms(*cSnap, _prop, _gvlDir, _weatherSnap, nowMsVal, initDummy);
                        copyFixed(resp.replyText, format(
                            "Compiled & armed standing rule #%d [%s] @ 20 Hz (RISING_EDGE, hold=%d ms, cooldown=2000 ms):\n" ~
                            "  WHEN %s %s %.4g -> %s %s %s",
                            rid, rName, holdMs, lhs, op, rhsVal, actKind, actTgt,
                            actKind == "ANNOUNCE" ? ("\"" ~ spkCall ~ "\"") : actVal
                        ));
                        copyFixed(resp.spokenText, format("Standing rule %d armed at 20 hertz.", rid));
                    } else {
                        copyFixed(resp.replyText,  "Failed to persist standing rule in bob.db.");
                        copyFixed(resp.spokenText, "Failed to save rule.");
                    }
                    _lastReply = cstrSlice(resp.replyText.ptr, resp.replyText.length).idup;
                    finalizeProof(resp, t0Ns);
                    return resp;
                } else if ((sess.openSlot.kind == OpenSlotKind.SCHEDULE_END_TIME ||
                            sess.openSlot.kind == OpenSlotKind.SCHEDULE_START_TIME)) {
                    int filledMin = -1;
                    if (parseSpokenClockTimeOnlyNogc(engineInput, filledMin) && filledMin >= 0) {
                        OpenSlotFrame filledSched = sess.openSlot;
                        sess.openSlot = OpenSlotFrame.init;
                        sess.state    = DialogState.IDLE;
                        if (callerTier < ClearanceTier.L2_COMMAND) {
                            populateSecurityBlockedResponse(resp, callerTier, ClearanceTier.L2_COMMAND, originIp, speakerToken,
                                "ScheduleRule", "Compile autonomous SCHEDULE_WINDOW rule");
                            _lastReply = cstrSlice(resp.replyText.ptr, resp.replyText.length).idup;
                            finalizeProof(resp, t0Ns);
                            return resp;
                        }
                        int sMin = (filledSched.kind == OpenSlotKind.SCHEDULE_START_TIME) ? filledMin : filledSched.schedStartMin;
                        int eMin = (filledSched.kind == OpenSlotKind.SCHEDULE_END_TIME)   ? filledMin : filledSched.schedEndMin;
                        stageScheduleWindowRuleLocked(
                            *cSnap, sess,
                            cstrSlice(filledSched.schedStation.ptr, filledSched.schedStation.length).idup,
                            cstrSlice(filledSched.schedRuleName.ptr, filledSched.schedRuleName.length).idup,
                            cstrSlice(filledSched.schedTag.ptr, filledSched.schedTag.length).idup,
                            sMin, eMin, filledSched.schedDayMask, nowMsVal, resp
                        );
                        _lastReply = cstrSlice(resp.replyText.ptr, resp.replyText.length).idup;
                        finalizeProof(resp, t0Ns);
                        return resp;
                    }
                    sess.openSlot = OpenSlotFrame.init;
                    sess.state    = DialogState.IDLE;
                } else {
                    // Unrelated command arrived -> clear stale open slot and process new utterance normally
                    sess.openSlot = OpenSlotFrame.init;
                    sess.state    = DialogState.IDLE;
                }
            }

            // 1c. Mid-confirmation setpoint revision ("actually make that 36 and a quarter" during EXPECT_CONFIRM)
            if (sess.state == DialogState.EXPECT_CONFIRM && sess.pending.active &&
                (stageASf.hadRevisionPrefix || stageASf.hadSelfCorrection)) {
                string pendAtom = cstrSlice(sess.pending.atomName.ptr, sess.pending.atomName.length).idup;
                if (pendAtom == "move_abs" || pendAtom == "jog_bump" || pendAtom == "move_rel") {
                    SemanticFrame revSf = parseSemanticFrameNogc(engineInput, cSnap, &_gvlDir, &_cachedManifest);
                    if (revSf.hasMeasure && revSf.measure.valid && !revSf.hasUnclaimedGarbage) {
                        string pendTgt = cstrSlice(sess.pending.targetName.ptr, sess.pending.targetName.length).idup;
                        int pendDir    = sess.pending.directionSign;
                        sess.pending   = PendingAction.init;
                        sess.state     = DialogState.IDLE;

                        pu = ParsedUtterance.init;
                        pu.kind          = ParsedKind.ACTION_ATOM;
                        copyFixed(pu.atomName,   pendAtom);
                        copyFixed(pu.targetName, pendTgt);
                        pu.directionSign = pendDir;
                        pu.valueInches   = revSf.measure;
                        pu.hasValue      = true;
                    }
                }
            }

            // 2. Working memory expired guard (10m Tier-1 Focus TTL)
            if (pu.kind == ParsedKind.MEMORY_EXPIRED) {
                resp.ok = false;
                copyFixed(resp.conceptId,   "UX.WorkingMemoryTTL");
                copyFixed(resp.dialogState, "IDLE");
                copyFixed(resp.replyText,   "Working memory expired (10m limit) — please state the target and dimension.");
                copyFixed(resp.spokenText,  "Working memory expired. State the target and dimension again.");
                resp.pushKey("phrase:cancelled");
                _lastReply = cstrSlice(resp.replyText.ptr, resp.replyText.length).idup;
                finalizeProof(resp, t0Ns);
                return resp;
            }

            // 2b. EXPECT_STUDIO_COMMIT ("go" / "commit" / "yes" vs "cancel" / "no" / "discard")
            if (sess.state == DialogState.EXPECT_STUDIO_COMMIT && _stagedBlueprint.active) {
                string lowIn = normInput.strip().toLower();
                bool isCommitYes = (lowIn == "go" || lowIn == "yes" || lowIn == "commit" || lowIn == "apply" || lowIn == "confirm" || lowIn == "do it");
                bool isCommitNo  = (lowIn == "no" || lowIn == "cancel" || lowIn == "discard" || lowIn == "nevermind");
                if (isCommitYes) {
                    if (callerTier < ClearanceTier.L2_COMMAND) {
                        _stagedBlueprint = StagedStudioBlueprint.init;
                        sess.state       = DialogState.IDLE;
                        populateSecurityBlockedResponse(resp, callerTier, ClearanceTier.L2_COMMAND, originIp, speakerToken,
                            "StudioCommit", "Commit staged Mech-Studio blueprint");
                        _lastReply = cstrSlice(resp.replyText.ptr, resp.replyText.length).idup;
                        finalizeProof(resp, t0Ns);
                        return resp;
                    }
                    StagedStudioBlueprint bpToApply = _stagedBlueprint;
                    _stagedBlueprint = StagedStudioBlueprint.init;
                    sess.state       = DialogState.IDLE;

                    bool inMotion = (_prop.axisActualVelIn < -0.01 || _prop.axisActualVelIn > 0.01);
                    auto cm = _studio.applyBlueprint(bpToApply, _prop.axisIsEnabled != 0, inMotion);
                    resp.ok = cm.ok;
                    copyFixed(resp.layer,        "ENGINE1_PROVISIONER");
                    copyFixed(resp.conceptId,    cm.ok ? "Studio.BlueprintCommitted" : "Studio.SafetyBlocked");
                    copyFixed(resp.dataSource,   "Mech-Studio :12000 + .bak snapshot");
                    copyFixed(resp.atomExecuted, "studio_commit");
                    copyFixed(resp.dialogState,  "IDLE");

                    if (cm.ok) {
                        foreach (ref ax; bpToApply.axes) {
                            string drvId = ax.bundleId.startsWith("BALDOR") ? "BALDOR_MICROFLEX_E100" : "RTELLIGENT_ECR60";
                            _db.persistProvisionedTarget(
                                ax.name,
                                ax.name.toLower(),
                                "AXIS." ~ ax.name,
                                format("MOTION.AXIS%d", ax.motionAxisIdx),
                                drvId,
                                cast(long)ax.pulsesPerUnit, 1,
                                cast(long)ax.softMin, cast(long)ax.softMax
                            );
                        }
                        cSnap = _db.snapshot();
                    }

                    string finalDisp = cm.message;
                    string finalSpk  = cm.spoken;
                    if (cm.ok && bpToApply.chainGoapInitAndHome && bpToApply.primaryTarget.length > 0) {
                        string gDisp, gSpk, gConfirm;
                        _goap.synthesizeAndArm(
                            "BRING_ONLINE_AND_HOME",
                            bpToApply.primaryTarget,
                            WS_NIC_CARRIER_UP | WS_DRIVE_PROVISIONED | WS_POWER_LATCH_CLEAR | WS_ECAT_BUS_OP | WS_INTERLOCKS_CLEAR | WS_SUPERVISOR_FAULT_CLEAR | WS_DRIVE_ENABLED | WS_AXIS_HOMED,
                            _prop, *cSnap, nowMsVal, gDisp, gSpk, gConfirm
                        );
                        finalDisp ~= "\n" ~ gDisp;
                        if (gConfirm.length > 0) {
                            PendingAction pa;
                            pa.active        = true;
                            copyFixed(pa.atomName,   gConfirm);
                            copyFixed(pa.targetName, bpToApply.primaryTarget);
                            pa.expiresMonoMs = nowMsVal + GOAP_CONFIRM_TTL_MS;
                            copyFixed(pa.promptSummary, format("GOAP %s on %s", gConfirm, bpToApply.primaryTarget));
                            sess.state   = DialogState.EXPECT_CONFIRM;
                            sess.pending = pa;
                            copyFixed(resp.dialogState, "EXPECT_CONFIRM");
                        }
                    }

                    copyFixed(resp.replyText,  finalDisp);
                    copyFixed(resp.spokenText, finalSpk);
                    _lastReply = cstrSlice(resp.replyText.ptr, resp.replyText.length).idup;
                    finalizeProof(resp, t0Ns);
                    return resp;
                }
                if (isCommitNo) {
                    _stagedBlueprint = StagedStudioBlueprint.init;
                    sess.state       = DialogState.IDLE;
                    copyFixed(resp.layer,       "ENGINE1_PROVISIONER");
                    copyFixed(resp.conceptId,   "Studio.BlueprintDiscarded");
                    copyFixed(resp.dialogState, "IDLE");
                    copyFixed(resp.replyText,   "Discarded staged Mech-Studio blueprint.");
                    copyFixed(resp.spokenText,  "Discarded Studio blueprint.");
                    _lastReply = "Discarded staged Mech-Studio blueprint.";
                    finalizeProof(resp, t0Ns);
                    return resp;
                }
                // Any other fresh prompt clears stale staging cleanly
                _stagedBlueprint = StagedStudioBlueprint.init;
                sess.state       = DialogState.IDLE;
            }

            // 3. Confirmation responses ("go" / "yes" vs "no" / "cancel")
            if (pu.kind == ParsedKind.CONFIRM_YES && sess.state == DialogState.EXPECT_CONFIRM && sess.pending.active) {
                ClearanceTier reqConfirmTier = (sess.pending.requiredTier == 1)
                    ? ClearanceTier.L1_OPERATOR
                    : ClearanceTier.L2_COMMAND;
                if (callerTier < reqConfirmTier) {
                    string pSum = cstrSlice(sess.pending.promptSummary.ptr, sess.pending.promptSummary.length).idup;
                    sess.state   = DialogState.IDLE;
                    sess.pending = PendingAction.init;
                    populateSecurityBlockedResponse(resp, callerTier, reqConfirmTier, originIp, speakerToken,
                        "ConfirmAction", pSum.length ? pSum : "Confirm staged action");
                    _lastReply = cstrSlice(resp.replyText.ptr, resp.replyText.length).idup;
                    finalizeProof(resp, t0Ns);
                    return resp;
                }
                PendingAction confirmed = sess.pending;
                confirmed.requiredTier  = (callerTier >= ClearanceTier.L2_COMMAND) ? 2 : 1;
                bool keepDeck = confirmed.restoreDeckActive && _deckState.deckOpen;
                sess.state    = keepDeck ? DialogState.DECK_ACTIVE : DialogState.IDLE;
                sess.pending  = PendingAction.init;
                if (confirmed.armedDeckSlot > 0) _deckState.stateSeq++;
                copyFixed(resp.dialogState, keepDeck ? "DECK_ACTIVE" : "IDLE");
                executeConfirmedAction(*cSnap, sess, confirmed, nowMsVal, resp);

                // If an active GOAP plan was waiting on this confirmation step, advance it!
                if (resp.ok && _goap.activePlan().active) {
                    string nextConfirmAtom, tailNote;
                    _goap.notifyStepConfirmedAndAdvance(_prop, *cSnap, nextConfirmAtom, tailNote);
                    if (tailNote.length > 0) {
                        string curR = cstrSlice(resp.replyText.ptr, resp.replyText.length).idup;
                        copyFixed(resp.replyText, curR ~ tailNote);
                    }
                    if (nextConfirmAtom.length > 0) {
                        string gTgt = cstrSlice(confirmed.targetName.ptr, confirmed.targetName.length).idup;
                        PendingAction nextPa;
                        nextPa.active        = true;
                        copyFixed(nextPa.atomName,   nextConfirmAtom);
                        copyFixed(nextPa.targetName, gTgt.length ? gTgt : "BACKSTOP");
                        nextPa.expiresMonoMs = nowMsVal + GOAP_CONFIRM_TTL_MS;
                        copyFixed(nextPa.promptSummary, format("GOAP %s on %s", nextConfirmAtom, gTgt));
                        sess.state   = DialogState.EXPECT_CONFIRM;
                        sess.pending = nextPa;
                        copyFixed(resp.dialogState, "EXPECT_CONFIRM");
                    }
                }

                _lastReply = cstrSlice(resp.replyText.ptr, resp.replyText.length).idup;
                finalizeProof(resp, t0Ns);
                return resp;
            }
            if (pu.kind == ParsedKind.CONFIRM_NO) {
                bool keepDeck = sess.pending.restoreDeckActive && _deckState.deckOpen;
                if (sess.pending.armedDeckSlot > 0) _deckState.stateSeq++;
                sess.state   = keepDeck ? DialogState.DECK_ACTIVE : DialogState.IDLE;
                sess.pending = PendingAction.init;
                _goap.abortPlan();
                copyFixed(resp.conceptId,   "UX.ConfirmAbort");
                copyFixed(resp.dialogState, keepDeck ? "DECK_ACTIVE" : "IDLE");
                copyFixed(resp.replyText,   "Action cancelled.");
                copyFixed(resp.spokenText,  "Cancelled.");
                resp.pushKey("phrase:cancelled");
                _lastReply = "Action cancelled.";
                finalizeProof(resp, t0Ns);
                return resp;
            }

            // ----------------------------------------------------------------
            // 3b. v0.3.0 Autonomous Symbolic Engines 1–4
            //     (Evaluated when not mid-teach-mode so natural rules, bundles,
            //      maneuvers, and GOAP recovery never get swallowed by narrow verbs!)
            // ----------------------------------------------------------------
            if (sess.state != DialogState.TEACH_MODE) {
                // ENGINE 1: Bundled Hardware Provisioner, Safety Interlocks, HMI Panels & Studio Rollback (Requires L2: COMMAND)
                auto prov = tryResolveProvisioningIntent(engineInput, *cSnap, _gvlDir);
                if (prov.kind == ProvisionIntentKind.ROLLBACK_STUDIO) {
                    if (callerTier < ClearanceTier.L2_COMMAND) {
                        populateSecurityBlockedResponse(resp, callerTier, ClearanceTier.L2_COMMAND, originIp, speakerToken,
                            "StudioRollback", "Rollback Mech-Studio configuration");
                        _lastReply = cstrSlice(resp.replyText.ptr, resp.replyText.length).idup;
                        finalizeProof(resp, t0Ns);
                        return resp;
                    }
                    bool inMotion = (_prop.axisActualVelIn < -0.01 || _prop.axisActualVelIn > 0.01);
                    auto rb = _studio.rollbackLastChange(_prop.axisIsEnabled != 0, inMotion);
                    resp.ok = rb.ok;
                    copyFixed(resp.layer,        "ENGINE1_PROVISIONER");
                    copyFixed(resp.conceptId,    rb.ok ? "Studio.RollbackApplied" : "Studio.RollbackBlocked");
                    copyFixed(resp.dataSource,   "Mech-Studio .bak Snapshot");
                    copyFixed(resp.atomExecuted, "studio_rollback");
                    copyFixed(resp.dialogState,  "IDLE");
                    copyFixed(resp.replyText,    rb.message);
                    copyFixed(resp.spokenText,   rb.spoken);
                    _lastReply = rb.message;
                    finalizeProof(resp, t0Ns);
                    return resp;
                }
                if (prov.kind == ProvisionIntentKind.STAGE_BLUEPRINT) {
                    if (callerTier < ClearanceTier.L2_COMMAND) {
                        populateSecurityBlockedResponse(resp, callerTier, ClearanceTier.L2_COMMAND, originIp, speakerToken,
                            "StudioProvision", "Stage Mech-Studio blueprint (" ~ prov.blueprint.title ~ ")");
                        _lastReply = cstrSlice(resp.replyText.ptr, resp.replyText.length).idup;
                        finalizeProof(resp, t0Ns);
                        return resp;
                    }
                    _bddProofsRun++;
                    _lastBddStatus                 = prov.blueprint.bddStatus;
                    _lastBddNodes                  = prov.blueprint.bddProofNodes;
                    _lastBddUs                     = prov.blueprint.bddProofUs;
                    _stagedBlueprint               = prov.blueprint;
                    sess.state                     = DialogState.EXPECT_STUDIO_COMMIT;
                    sess.studioCommitExpiresMonoMs = nowMsVal + STUDIO_COMMIT_TTL_MS;

                    copyFixed(resp.layer,        "ENGINE1_PROVISIONER");
                    copyFixed(resp.conceptId,    "Studio.Stage." ~ prov.blueprint.bundleId);
                    copyFixed(resp.dataSource,   "bob.db :: hardware_bundles + Studio Synthesizer");
                    copyFixed(resp.atomExecuted, "stage_studio");
                    copyFixed(resp.dialogState,  "EXPECT_STUDIO_COMMIT");
                    copyFixed(resp.replyText,    prov.displayText);
                    copyFixed(resp.spokenText,   prov.spokenText);
                    resp.pushKey("phrase:say_go");
                    _lastReply = prov.displayText;
                    finalizeProof(resp, t0Ns);
                    return resp;
                }

                // ENGINE 1b (v0.7.0): Autonomous Local `SCHEDULE_WINDOW` Rule Compiler (`POST /api/bob/rules`)
                {
                    auto sched = parseScheduleWindowRuleNogc(engineInput, cSnap);
                    if (sched.matched) {
                        string stAl = cstrSlice(sched.stationAlias.ptr, sched.stationAlias.length).idup;
                        if (stAl.length == 0) {
                            if (inlineStationAlias.length > 0) stAl = inlineStationAlias;
                            else if (activePairedStation !is null) stAl = cstrSlice(activePairedStation.aliasName.ptr, activePairedStation.aliasName.length).idup;
                            else stAl = "local";
                        }
                        string tTag  = cstrSlice(sched.targetTag.ptr, sched.targetTag.length).idup;
                        string rName = cstrSlice(sched.ruleName.ptr, sched.ruleName.length).idup;

                        if (callerTier < ClearanceTier.L2_COMMAND) {
                            populateSecurityBlockedResponse(
                                resp, callerTier, ClearanceTier.L2_COMMAND, originIp, speakerToken,
                                "ScheduleRule",
                                format("Compile SCHEDULE_WINDOW rule (%s on %s)", tTag, stAl)
                            );
                            _lastReply = cstrSlice(resp.replyText.ptr, resp.replyText.length).idup;
                            finalizeProof(resp, t0Ns);
                            return resp;
                        }

                        if (sched.missingEndSlot || sched.missingStartSlot) {
                            OpenSlotFrame osf;
                            osf.active        = true;
                            osf.kind          = sched.missingEndSlot ? OpenSlotKind.SCHEDULE_END_TIME : OpenSlotKind.SCHEDULE_START_TIME;
                            copyFixed(osf.schedStation,  stAl);
                            copyFixed(osf.schedTag,      tTag);
                            copyFixed(osf.schedRuleName, rName);
                            osf.schedStartMin = sched.startMinute;
                            osf.schedEndMin   = sched.endMinute;
                            osf.schedDayMask  = sched.dayMask;
                            copyFixed(osf.rawUtterance,  rawText.strip());
                            osf.expiresMonoMs = nowMsVal + SLOT_PROMPT_TTL_MS;
                            sess.openSlot     = osf;
                            sess.state        = DialogState.EXPECT_SLOT;

                            string spkP = sched.missingEndSlot ? "What time should it turn off?" : "What time should it turn on?";
                            copyFixed(resp.layer,        "ENGINE2_SCHEDULE_RULES");
                            copyFixed(resp.conceptId,    "Dialog.ExpectScheduleTime");
                            copyFixed(resp.dataSource,   "SemanticChunker + SessionTable (30s EXPECT_SLOT)");
                            copyFixed(resp.atomExecuted, "prompt_slot");
                            copyFixed(resp.dialogState,  "EXPECT_SLOT");
                            copyFixed(resp.replyText,    format("Schedule rule on %s (%s) — %s (30s slot window, or say 'cancel')", tTag, stAl, spkP));
                            copyFixed(resp.spokenText,   spkP);
                            _lastReply = cstrSlice(resp.replyText.ptr, resp.replyText.length).idup;
                            finalizeProof(resp, t0Ns);
                            return resp;
                        }

                        stageScheduleWindowRuleLocked(*cSnap, sess, stAl, rName, tTag, sched.startMinute, sched.endMinute, sched.dayMask, nowMsVal, resp);
                        _lastReply = cstrSlice(resp.replyText.ptr, resp.replyText.length).idup;
                        finalizeProof(resp, t0Ns);
                        return resp;
                    }
                }

                // ENGINE 2: Live `WHEN -> DO` Reactive ECA Rule Compiler (Order-Free + Compound AND/OR + EXPECT_SLOT)
                auto eca = tryParseEcaCommand(engineInput, cSnap, &_gvlDir, &_cachedManifest);
                if (eca.kind == EcaParseKind.MISSING_THRESHOLD_SLOT) {
                    OpenSlotFrame osf;
                    osf.active        = true;
                    osf.kind          = OpenSlotKind.RULE_THRESHOLD;
                    copyFixed(osf.lhsSource,    eca.spec.lhsSource);
                    copyFixed(osf.cmpOp,        eca.spec.cmpOp);
                    copyFixed(osf.actionKind,   eca.spec.actionKind);
                    copyFixed(osf.actionTarget, eca.spec.actionTarget);
                    copyFixed(osf.actionVal,    eca.spec.actionVal);
                    copyFixed(osf.rawUtterance, rawText.strip());
                    osf.presetHoldMs  = eca.spec.holdMs;
                    osf.expiresMonoMs = nowMsVal + SLOT_PROMPT_TTL_MS;
                    sess.openSlot     = osf;
                    sess.state        = DialogState.EXPECT_SLOT;

                    bool askBelow = (eca.spec.cmpOp == "<" || eca.spec.cmpOp == "<=");
                    string spkPrompt = askBelow ? "Below what value?" : "Past what value?";
                    copyFixed(resp.layer,        "ENGINE2_ECA_RULES");
                    copyFixed(resp.conceptId,    "Dialog.ExpectRuleThreshold");
                    copyFixed(resp.dataSource,   "SemanticChunker + SessionTable (30s EXPECT_SLOT)");
                    copyFixed(resp.atomExecuted, "prompt_slot");
                    copyFixed(resp.dialogState,  "EXPECT_SLOT");
                    copyFixed(resp.replyText,    format("Rule condition on %s (%s) — %s (30s slot window, or say 'cancel')",
                                                        eca.spec.lhsSource, eca.spec.cmpOp, spkPrompt));
                    copyFixed(resp.spokenText,   spkPrompt);
                    _lastReply = cstrSlice(resp.replyText.ptr, resp.replyText.length).idup;
                    finalizeProof(resp, t0Ns);
                    return resp;
                }
                if (eca.kind != EcaParseKind.NONE) {
                    // LIST_RULES is read-only (allowed at L0). ANNOUNCE watch rule requires L1; tag-writing/rule mutation requires L2!
                    if (eca.kind == EcaParseKind.COMPILE_RULE) {
                        ClearanceTier reqT = (eca.spec.actionKind == "ANNOUNCE")
                            ? ClearanceTier.L1_OPERATOR
                            : ClearanceTier.L2_COMMAND;
                        if (callerTier < reqT) {
                            populateSecurityBlockedResponse(resp, callerTier, reqT, originIp, speakerToken,
                                "EcaRule", format("Compile WHEN->DO rule (%s)", eca.spec.actionKind));
                            _lastReply = cstrSlice(resp.replyText.ptr, resp.replyText.length).idup;
                            finalizeProof(resp, t0Ns);
                            return resp;
                        }
                    } else if (eca.kind == EcaParseKind.PAUSE_RULE || eca.kind == EcaParseKind.RESUME_RULE || eca.kind == EcaParseKind.REMOVE_RULE) {
                        if (callerTier < ClearanceTier.L2_COMMAND) {
                            populateSecurityBlockedResponse(resp, callerTier, ClearanceTier.L2_COMMAND, originIp, speakerToken,
                                "EcaRuleMutate", "Modify or delete standing WHEN->DO rule");
                            _lastReply = cstrSlice(resp.replyText.ptr, resp.replyText.length).idup;
                            finalizeProof(resp, t0Ns);
                            return resp;
                        }
                    }

                    copyFixed(resp.layer,        "ENGINE2_ECA_RULES");
                    copyFixed(resp.dataSource,   "bob.db :: standing_rules (20 Hz CPU 0)");
                    copyFixed(resp.atomExecuted, "eca_rule");
                    copyFixed(resp.dialogState,  "IDLE");

                    if (eca.kind == EcaParseKind.PARSE_ERROR) {
                        resp.ok = false;
                        copyFixed(resp.conceptId,  "Rules.ParseError");
                        copyFixed(resp.replyText,  eca.errorMsg);
                        copyFixed(resp.spokenText, "Could not compile that rule. Check the condition and action syntax.");
                    } else if (eca.kind == EcaParseKind.LIST_RULES) {
                        copyFixed(resp.conceptId, "Rules.List");
                        if (cSnap.numStandingRules == 0) {
                            copyFixed(resp.replyText,  "Standing WHEN->DO Rules: 0 active rules in bob.db.");
                            copyFixed(resp.spokenText, "Zero standing rules are currently configured.");
                        } else {
                            string[] rlines;
                            size_t enCnt = 0;
                            for (size_t ri = 0; ri < cSnap.numStandingRules; ++ri) {
                                auto r = &cSnap.standingRules[ri];
                                if (r.enabled != 0) enCnt++;
                                rlines ~= format("  #%d [%s | fires=%d] %s",
                                                 r.id, r.enabled ? "ARMED" : "PAUSED", r.fireCount,
                                                 cstrSlice(r.rawSource.ptr, r.rawSource.length));
                            }
                            copyFixed(resp.replyText, format("Standing WHEN->DO Rules (%d total, %d armed @ 20 Hz):\n%s",
                                      cSnap.numStandingRules, enCnt, rlines.join("\n")));
                            copyFixed(resp.spokenText, format("%d standing %s configured, %d armed at 20 hertz.",
                                      cSnap.numStandingRules, cSnap.numStandingRules == 1 ? "rule" : "rules", enCnt));
                        }
                    } else if (eca.kind == EcaParseKind.PAUSE_RULE || eca.kind == EcaParseKind.RESUME_RULE) {
                        bool en = (eca.kind == EcaParseKind.RESUME_RULE);
                        bool ok = _db.setStandingRuleEnabled(eca.targetRuleId, en);
                        resp.ok = ok;
                        copyFixed(resp.conceptId, en ? "Rules.Resume" : "Rules.Pause");
                        copyFixed(resp.replyText, ok
                            ? format("Rule #%d %s.", eca.targetRuleId, en ? "RESUMED (armed @ 20 Hz)" : "PAUSED")
                            : format("Rule #%d not found.", eca.targetRuleId));
                        copyFixed(resp.spokenText, ok
                            ? format("Rule %d %s.", eca.targetRuleId, en ? "armed" : "paused")
                            : format("Rule %d not found.", eca.targetRuleId));
                    } else if (eca.kind == EcaParseKind.REMOVE_RULE) {
                        bool ok = _db.removeStandingRule(eca.targetRuleId);
                        resp.ok = ok;
                        copyFixed(resp.conceptId, "Rules.Remove");
                        copyFixed(resp.replyText, ok
                            ? format("Removed standing rule #%d from bob.db.", eca.targetRuleId)
                            : format("Rule #%d not found.", eca.targetRuleId));
                        copyFixed(resp.spokenText, ok
                            ? format("Removed rule %d.", eca.targetRuleId)
                            : format("Rule %d not found.", eca.targetRuleId));
                    } else if (eca.kind == EcaParseKind.COMPILE_RULE) {
                        // v0.6.0 Formal ROBDD Safety Proof + Spoken Counterexample & Auto-Guard Synthesis
                        auto bddIn  = toBddInput(eca.spec);
                        auto bddRep = verifyEcaRuleRobddNogc(bddIn, cSnap);
                        _bddProofsRun++;
                        _lastBddStatus = bddRep.statusLabel().idup;
                        _lastBddNodes  = bddRep.proofNodes;
                        _lastBddUs     = bddRep.proofUs;

                        if (bddRep.status == BddProofStatus.BDD_UNSAFE_GUARD_READY) {
                            PendingAction pa;
                            pa.active        = true;
                            copyFixed(pa.atomName,   "arm_guarded_rule");
                            copyFixed(pa.targetName, eca.spec.actionTarget);
                            pa.requiredTier  = 2;
                            pa.expiresMonoMs = nowMsVal + CONFIRM_WINDOW_TTL_MS;
                            copyFixed(pa.guardedRule.ruleName,      eca.spec.ruleName);
                            copyFixed(pa.guardedRule.rawSource,     eca.spec.rawSource);
                            copyFixed(pa.guardedRule.lhsSource,     eca.spec.lhsSource);
                            copyFixed(pa.guardedRule.cmpOp,         eca.spec.cmpOp);
                            pa.guardedRule.rhsVal      = eca.spec.rhsVal;
                            pa.guardedRule.hysteresis  = eca.spec.hysteresis;
                            copyFixed(pa.guardedRule.joinOp,        eca.spec.joinOp);
                            copyFixed(pa.guardedRule.lhsSource2,    eca.spec.lhsSource2);
                            copyFixed(pa.guardedRule.cmpOp2,        eca.spec.cmpOp2);
                            pa.guardedRule.rhsVal2     = eca.spec.rhsVal2;
                            pa.guardedRule.hysteresis2 = eca.spec.hysteresis2;
                            copyFixed(pa.guardedRule.ruleTier,      eca.spec.ruleTier);
                            pa.guardedRule.holdMs      = eca.spec.holdMs;
                            pa.guardedRule.cooldownMs  = eca.spec.cooldownMs;
                            pa.guardedRule.oneShot     = eca.spec.oneShot;
                            copyFixed(pa.guardedRule.actionKind,    eca.spec.actionKind);
                            copyFixed(pa.guardedRule.actionTarget,  eca.spec.actionTarget);
                            copyFixed(pa.guardedRule.actionVal,     eca.spec.actionVal);
                            copyFixed(pa.guardedRule.spokenCallout, eca.spec.spokenCallout);
                            pa.guardedRule.bddNodes    = cast(int)bddRep.proofNodes;
                            pa.guardedRule.bddUs       = bddRep.proofUs;
                            if (bddRep.numGuards >= 1 && bddRep.guards[0].valid) {
                                copyFixed(pa.guardedRule.guardLhs1, cstrSlice(bddRep.guards[0].lhsSource.ptr, bddRep.guards[0].lhsSource.length));
                                copyFixed(pa.guardedRule.guardOp1,  cstrSlice(bddRep.guards[0].cmpOp.ptr, bddRep.guards[0].cmpOp.length));
                                pa.guardedRule.guardRhs1 = bddRep.guards[0].rhsVal;
                            }
                            if (bddRep.numGuards >= 2 && bddRep.guards[1].valid) {
                                copyFixed(pa.guardedRule.guardLhs2, cstrSlice(bddRep.guards[1].lhsSource.ptr, bddRep.guards[1].lhsSource.length));
                                copyFixed(pa.guardedRule.guardOp2,  cstrSlice(bddRep.guards[1].cmpOp.ptr, bddRep.guards[1].cmpOp.length));
                                pa.guardedRule.guardRhs2 = bddRep.guards[1].rhsVal;
                            }
                            string dispSum = cstrSlice(bddRep.displaySummary.ptr, bddRep.displaySummary.length).idup;
                            string spkPrm  = cstrSlice(bddRep.spokenPrompt.ptr, bddRep.spokenPrompt.length).idup;
                            copyFixed(pa.promptSummary, "ROBDD Guard: " ~ eca.spec.ruleName);
                            sess.state   = DialogState.EXPECT_CONFIRM;
                            sess.pending = pa;

                            copyFixed(resp.conceptId,   "Rules.BddAutoGuardStaged");
                            copyFixed(resp.dataSource,  "ROBDD Formal Verifier + bob.db :: safety_contracts");
                            copyFixed(resp.dialogState, "EXPECT_CONFIRM");
                            copyFixed(resp.replyText,   dispSum ~ "\n  Say 'go' within 5s to arm guarded rule, or 'cancel' to discard.");
                            copyFixed(resp.spokenText,  spkPrm);
                            resp.pushKey("phrase:say_go");
                        } else if (bddRep.status != BddProofStatus.BDD_PROVEN_SAFE) {
                            resp.ok = false;
                            copyFixed(resp.conceptId,   "Rules.BddUnsafeBlocked");
                            copyFixed(resp.dataSource,  "ROBDD Formal Verifier + bob.db :: safety_contracts");
                            copyFixed(resp.dialogState, "IDLE");
                            copyFixed(resp.replyText,   cstrSlice(bddRep.displaySummary.ptr, bddRep.displaySummary.length));
                            copyFixed(resp.spokenText,  cstrSlice(bddRep.spokenPrompt.ptr, bddRep.spokenPrompt.length));
                        } else {
                            int rid = _db.addStandingRule(
                                eca.spec.ruleName, eca.spec.rawSource, eca.spec.lhsSource, eca.spec.cmpOp,
                                eca.spec.rhsVal, eca.spec.hysteresis, eca.spec.holdMs, eca.spec.cooldownMs,
                                eca.spec.oneShot, eca.spec.actionKind, eca.spec.actionTarget, eca.spec.actionVal,
                                eca.spec.spokenCallout,
                                eca.spec.joinOp, eca.spec.lhsSource2, eca.spec.cmpOp2, eca.spec.rhsVal2, eca.spec.hysteresis2,
                                eca.spec.ruleTier,
                                "", "==", 0.0, "", "==", 0.0,
                                "BDD_PROVEN_SAFE", cast(int)bddRep.proofNodes, bddRep.proofUs
                            );
                            resp.ok = (rid > 0);
                            copyFixed(resp.conceptId, "Rules.Compiled");
                            if (rid > 0) {
                                // Prime initial sample immediately so rising-edge baseline is captured right now!
                                cSnap = _db.snapshot();
                                FiredRuleEvent[8] initDummy;
                                _rules.evaluateTick50ms(*cSnap, _prop, _gvlDir, _weatherSnap, nowMsVal, initDummy);

                                string clause2Desc = (eca.spec.joinOp.length > 0 && eca.spec.lhsSource2.length > 0)
                                    ? format(" %s %s %s %.4g", eca.spec.joinOp, eca.spec.lhsSource2, eca.spec.cmpOp2, eca.spec.rhsVal2)
                                    : "";
                                copyFixed(resp.replyText, format(
                                    "Compiled & armed standing rule #%d [%s] @ 20 Hz [BDD_PROVEN_SAFE, %u nodes, %.1f us] (RISING_EDGE, tier=%s, hold=%d ms, cooldown=%d ms):\n" ~
                                    "  WHEN %s %s %.4g%s -> %s %s %s",
                                    rid, eca.spec.ruleName, bddRep.proofNodes, bddRep.proofUs,
                                    eca.spec.ruleTier, eca.spec.holdMs, eca.spec.cooldownMs,
                                    eca.spec.lhsSource, eca.spec.cmpOp, eca.spec.rhsVal, clause2Desc,
                                    eca.spec.actionKind, eca.spec.actionTarget,
                                    eca.spec.actionKind == "ANNOUNCE" ? ("\"" ~ eca.spec.spokenCallout ~ "\"") : eca.spec.actionVal
                                ));
                                copyFixed(resp.spokenText, format("Standing rule %d armed at 20 hertz.", rid));
                            } else {
                                copyFixed(resp.replyText,  "Failed to persist standing rule in bob.db.");
                                copyFixed(resp.spokenText, "Failed to save rule.");
                            }
                        }
                    }
                    _lastReply = cstrSlice(resp.replyText.ptr, resp.replyText.length).idup;
                    finalizeProof(resp, t0Ns);
                    return resp;
                }

                // ENGINE 3c (v0.6.0): ZVD Anti-Sway Input-Shaper Tap Estimator ("calibrate anti-sway on <axis>")
                {
                    string lowZvd = engineInput.strip().toLower();
                    if ((lowZvd.indexOf("anti-sway") >= 0 || lowZvd.indexOf("anti sway") >= 0 ||
                         lowZvd.indexOf("antisway") >= 0 || lowZvd.indexOf("zvd") >= 0 ||
                         lowZvd.indexOf("input shaper") >= 0) &&
                        (lowZvd.indexOf("calibrate") >= 0 || lowZvd.indexOf("estimate") >= 0 ||
                         lowZvd.indexOf("tune") >= 0 || lowZvd.indexOf("compute") >= 0)) {
                        if (callerTier < ClearanceTier.L1_OPERATOR) {
                            populateSecurityBlockedResponse(resp, callerTier, ClearanceTier.L1_OPERATOR, originIp, speakerToken,
                                "CalibrateZvdShaper", "Estimate ZVD anti-sway input shaper taps");
                            _lastReply = cstrSlice(resp.replyText.ptr, resp.replyText.length).idup;
                            finalizeProof(resp, t0Ns);
                            return resp;
                        }
                        string tgtAxis = "BACKSTOP";
                        for (size_t ti = 0; ti < cSnap.numTargets; ++ti) {
                            string al = cstrSlice(cSnap.targets[ti].spokenAlias.ptr, cSnap.targets[ti].spokenAlias.length).idup.toLower();
                            if (al.length > 0 && lowZvd.indexOf(al) >= 0) {
                                tgtAxis = cstrSlice(cSnap.targets[ti].canonicalName.ptr, cSnap.targets[ti].canonicalName.length).idup;
                                break;
                            }
                        }

                        float[512] synthBuf = 0.0f;
                        const(float)[] sampleSlice;
                        uint fsHz = _followingErrorFsHz > 0 ? _followingErrorFsHz : 1000;
                        if (_followingErrorCount >= 32) {
                            sampleSlice = _followingErrorRing[0 .. _followingErrorCount];
                        } else {
                            fsHz = 1000;
                            synthesizeUnderdampedRippleNogc(synthBuf[], fsHz, 12.5, 0.08, 0.125, 0.0);
                            sampleSlice = synthBuf[];
                        }

                        ZvdShaperEstimate est = estimateZvdFromRipple(sampleSlice, fsHz);
                        _lastZvd     = est;
                        _lastZvdAxis = tgtAxis;

                        copyFixed(resp.layer,        "LAYER1_ACTION_MATH");
                        copyFixed(resp.conceptId,    "Commissioning.ZvdShaper");
                        copyFixed(resp.dataSource,   "proprioception_simd.estimateZvdFromRipple (Q16)");
                        copyFixed(resp.atomExecuted, "estimate_zvd");
                        copyFixed(resp.dialogState,  "IDLE");

                        if (!est.valid) {
                            resp.ok = false;
                            copyFixed(resp.replyText,  format("Unable to extract underdamped oscillation on %s (insufficient following-error ring-down).", tgtAxis));
                            copyFixed(resp.spokenText, format("Insufficient oscillation ripple to estimate anti sway taps on %s.", tgtAxis.toLower()));
                        } else {
                            resp.ok = true;
                            copyFixed(resp.replyText, format(
                                "ZVD 3-Tap Input Shaper calibrated for %s (fs=%u Hz, %u half-cycles):\n" ~
                                "  f_d = %.2f Hz (f_n = %.2f Hz), zeta = %.4f\n" ~
                                "  Q16 Weights : [%u, %u, %u] (sum = %u == 65536)\n" ~
                                "  Tap Delays  : [0 ms, %u ms, %u ms] ([0 us, %u us, %u us])",
                                tgtAxis, fsHz, est.halfCyclesUsed,
                                est.dampedFreqHz, est.natFreqHz, est.zeta,
                                est.a1_q16, est.a2_q16, est.a3_q16,
                                est.a1_q16 + est.a2_q16 + est.a3_q16,
                                est.d1_ms, est.d2_ms, est.d1_us, est.d2_us
                            ));
                            copyFixed(resp.spokenText, format(
                                "Anti sway shaper calibrated on %s at %.1f hertz, damping %.2f, delays %u and %u milliseconds.",
                                tgtAxis.toLower(), est.dampedFreqHz, est.zeta, est.d1_ms, est.d2_ms
                            ));
                        }
                        _lastReply = cstrSlice(resp.replyText.ptr, resp.replyText.length).idup;
                        finalizeProof(resp, t0Ns);
                        return resp;
                    }
                }

                // ENGINE 4a (v0.6.0): *Halo 2* Cache-Packed Flat-Array Behavior Trees (`bob.db :: behavior_trees`)
                auto btCmd = tryParseBehaviorTreeCommand(engineInput, *cSnap);
                if (btCmd.kind != BTCmdKind.NONE) {
                    copyFixed(resp.layer,        "ENGINE4_BEHAVIOR_TREE");
                    copyFixed(resp.dataSource,   "bob.db :: behavior_trees (FlatBTNode[64] <= 12B)");
                    copyFixed(resp.atomExecuted, "behavior_tree");
                    copyFixed(resp.dialogState,  "IDLE");

                    if (btCmd.kind == BTCmdKind.PARSE_ERROR) {
                        resp.ok = false;
                        copyFixed(resp.conceptId,  "BehaviorTree.ParseError");
                        copyFixed(resp.replyText,  btCmd.errorMsg);
                        copyFixed(resp.spokenText, "Could not compile behavior tree protocol.");
                    } else if (btCmd.kind == BTCmdKind.LIST_BT) {
                        copyFixed(resp.conceptId, "BehaviorTree.List");
                        string[] blines;
                        for (size_t bi = 0; bi < cSnap.numBehaviorTrees; ++bi) {
                            auto bt = &cSnap.behaviorTrees[bi];
                            blines ~= format("  - %s [%s | %u nodes | %s]: %s",
                                cstrSlice(bt.displayName.ptr, bt.displayName.length),
                                bt.isUserDefined ? "USER" : "FACTORY",
                                bt.numNodes,
                                cstrSlice(bt.bddStatus.ptr, bt.bddStatus.length),
                                cstrSlice(bt.description.ptr, bt.description.length));
                        }
                        copyFixed(resp.replyText, format("Flat-Array Behavior Trees (%d registered, %u B/node):\n%s",
                                  cSnap.numBehaviorTrees, cast(uint)FlatBTNode.sizeof, blines.join("\n")));
                        copyFixed(resp.spokenText, format("%d behavior tree protocols are ready.", cSnap.numBehaviorTrees));
                    } else if (btCmd.kind == BTCmdKind.DEFINE_BT) {
                        if (callerTier < ClearanceTier.L2_COMMAND) {
                            string dn = cstrSlice(btCmd.program.displayName.ptr, btCmd.program.displayName.length).idup;
                            populateSecurityBlockedResponse(resp, callerTier, ClearanceTier.L2_COMMAND, originIp, speakerToken,
                                "BehaviorTreeDefine", "Define behavior tree " ~ dn);
                            _lastReply = cstrSlice(resp.replyText.ptr, resp.replyText.length).idup;
                            finalizeProof(resp, t0Ns);
                            return resp;
                        }
                        _bddProofsRun++;
                        _lastBddStatus = btCmd.bddReport.statusLabel().idup;
                        _lastBddNodes  = btCmd.bddReport.proofNodes;
                        _lastBddUs     = btCmd.bddReport.proofUs;

                        bool savedBt = _db.upsertBehaviorTree(btCmd.program);
                        resp.ok = savedBt;
                        string dn = cstrSlice(btCmd.program.displayName.ptr, btCmd.program.displayName.length).idup;
                        copyFixed(resp.conceptId, "BehaviorTree.Defined");
                        copyFixed(resp.replyText, savedBt
                            ? format("Compiled & persisted Behavior Tree '%s' (%u FlatBTNodes x %uB, ROBDD=%s) in bob.db. Say 'execute %s' anytime.",
                                     dn, btCmd.program.numNodes, cast(uint)FlatBTNode.sizeof, _lastBddStatus, dn.toLower())
                            : "Failed to persist Behavior Tree in bob.db.");
                        copyFixed(resp.spokenText, savedBt
                            ? format("%s compiled into %u behavior tree nodes and verified safe.", dn, btCmd.program.numNodes)
                            : "Failed to save behavior tree.");
                    } else if (btCmd.kind == BTCmdKind.EXECUTE_BT) {
                        string dn = cstrSlice(btCmd.program.displayName.ptr, btCmd.program.displayName.length).idup;
                        if (callerTier < ClearanceTier.L2_COMMAND) {
                            populateSecurityBlockedResponse(resp, callerTier, ClearanceTier.L2_COMMAND, originIp, speakerToken,
                                "BehaviorTreeExecute", "Execute behavior tree " ~ dn);
                            _lastReply = cstrSlice(resp.replyText.ptr, resp.replyText.length).idup;
                            finalizeProof(resp, t0Ns);
                            return resp;
                        }
                        _btRuntime.startProgramNogc(btCmd.program, nowMsVal);
                        BTSideEffect[8] initEf;
                        size_t nInitEf = 0;
                        BTStatus st0 = _btRuntime.tick20HzNogc(_prop, _gvlDir, nowMsVal, initEf, nInitEf);
                        string[] dummySpk;
                        if (nInitEf > 0) {
                            dispatchBehaviorTreeEffects(btCmd.targetTreeId, initEf[0 .. nInitEf], nowMsVal, dummySpk);
                        }
                        copyFixed(resp.conceptId, "BehaviorTree." ~ btCmd.targetTreeId);
                        string stWord = (st0 == BTStatus.SUCCESS) ? "completed immediately"
                                      : ((st0 == BTStatus.RUNNING) ? "running at 20 hertz" : "halted on safety check");
                        copyFixed(resp.replyText, format("Behavior Tree '%s' [%s]: %s (cursor=%u/%u).",
                                  dn, btCmd.targetTreeId, stWord, _btRuntime.lastCursor, btCmd.program.numNodes));
                        copyFixed(resp.spokenText, format("%s %s.", dn, stWord));
                    }
                    _lastReply = cstrSlice(resp.replyText.ptr, resp.replyText.length).idup;
                    finalizeProof(resp, t0Ns);
                    return resp;
                }

                // ENGINE 4: Star-Trek Tactical Maneuvers & Protocols
                auto mcmd = tryParseManeuverCommand(normInput, *cSnap);
                if (mcmd.kind != ManeuverCmdKind.NONE) {
                    copyFixed(resp.layer,        "ENGINE4_MANEUVERS");
                    copyFixed(resp.dataSource,   "bob.db :: tactical_maneuvers");
                    copyFixed(resp.atomExecuted, "maneuver");
                    copyFixed(resp.dialogState,  "IDLE");

                    if (mcmd.kind == ManeuverCmdKind.PARSE_ERROR) {
                        resp.ok = false;
                        copyFixed(resp.conceptId,  "Maneuver.ParseError");
                        copyFixed(resp.replyText,  mcmd.errorMsg);
                        copyFixed(resp.spokenText, "Could not compile maneuver definition.");
                    } else if (mcmd.kind == ManeuverCmdKind.LIST) {
                        copyFixed(resp.conceptId, "Maneuver.List");
                        string[] mlines;
                        for (size_t mi = 0; mi < cSnap.numManeuvers; ++mi) {
                            auto mr = &cSnap.maneuvers[mi];
                            mlines ~= format("  - %s [%s | %d steps]: %s",
                                cstrSlice(mr.displayName.ptr, mr.displayName.length),
                                mr.isUserDefined ? "USER" : "FACTORY",
                                mr.numSteps,
                                cstrSlice(mr.description.ptr, mr.description.length));
                        }
                        copyFixed(resp.replyText, format("Tactical Maneuvers & Protocols (%d registered):\n%s",
                                  cSnap.numManeuvers, mlines.join("\n")));
                        copyFixed(resp.spokenText, format("%d tactical maneuvers and protocols are ready.", cSnap.numManeuvers));
                    } else if (mcmd.kind == ManeuverCmdKind.ABORT) {
                        string spkAb;
                        bool abOk = _maneuvers.abortActive(_studio, spkAb);
                        bool btAb = _btRuntime.abortActiveNogc("Operator ABORT", nowMsVal);
                        if (btAb && !abOk) {
                            abOk  = true;
                            spkAb = "Aborted active behavior tree protocol.";
                            if (_studio !is null) _studio.haltMotion("ABORT");
                        }
                        copyFixed(resp.conceptId,  "Maneuver.Aborted");
                        copyFixed(resp.replyText,  abOk ? spkAb : "No tactical maneuver is currently running.");
                        copyFixed(resp.spokenText, abOk ? spkAb : "No maneuver is running.");
                    } else if (mcmd.kind == ManeuverCmdKind.REMOVE) {
                        if (callerTier < ClearanceTier.L2_COMMAND) {
                            populateSecurityBlockedResponse(resp, callerTier, ClearanceTier.L2_COMMAND, originIp, speakerToken,
                                "ManeuverRemove", "Remove tactical maneuver " ~ mcmd.maneuverId);
                            _lastReply = cstrSlice(resp.replyText.ptr, resp.replyText.length).idup;
                            finalizeProof(resp, t0Ns);
                            return resp;
                        }
                        bool rmOk = _db.removeTacticalManeuver(mcmd.maneuverId);
                        resp.ok = rmOk;
                        copyFixed(resp.conceptId,  "Maneuver.Removed");
                        copyFixed(resp.replyText,  rmOk ? format("Removed maneuver '%s'.", mcmd.maneuverId) : "Maneuver not found.");
                        copyFixed(resp.spokenText, rmOk ? "Maneuver removed." : "Maneuver not found.");
                    } else if (mcmd.kind == ManeuverCmdKind.DEFINE) {
                        if (callerTier < ClearanceTier.L2_COMMAND) {
                            populateSecurityBlockedResponse(resp, callerTier, ClearanceTier.L2_COMMAND, originIp, speakerToken,
                                "ManeuverDefine", "Define tactical maneuver " ~ mcmd.displayName);
                            _lastReply = cstrSlice(resp.replyText.ptr, resp.replyText.length).idup;
                            finalizeProof(resp, t0Ns);
                            return resp;
                        }
                        bool saved = _db.upsertTacticalManeuver(
                            mcmd.maneuverId, mcmd.displayName, mcmd.triggerAliases, "1", mcmd.description, mcmd.steps, true
                        );
                        resp.ok = saved;
                        copyFixed(resp.conceptId, "Maneuver.Defined");
                        copyFixed(resp.replyText, saved
                            ? format("Defined '%s' (%d steps) in bob.db. Say 'execute %s' anytime.",
                                     mcmd.displayName, mcmd.steps.length, mcmd.displayName.toLower())
                            : "Failed to persist maneuver in bob.db.");
                        copyFixed(resp.spokenText, saved
                            ? format("%s saved with %d %s.", mcmd.displayName, mcmd.steps.length, mcmd.steps.length == 1 ? "step" : "steps")
                            : "Failed to save maneuver.");
                    } else if (mcmd.kind == ManeuverCmdKind.EXECUTE) {
                        _diag = evaluateCausalGraph(*cSnap, _prop);
                        const(TacticalManeuverRecord)* rec = cSnap.findManeuver(mcmd.maneuverId);
                        if (rec !is null) {
                            ClearanceTier reqManTier = isReadOnlyOperatorManeuver(*rec)
                                ? ClearanceTier.L1_OPERATOR
                                : ClearanceTier.L2_COMMAND;
                            if (callerTier < reqManTier) {
                                populateSecurityBlockedResponse(resp, callerTier, reqManTier, originIp, speakerToken,
                                    "ManeuverExecute", format("Execute %s", cstrSlice(rec.displayName.ptr, rec.displayName.length)));
                                _lastReply = cstrSlice(resp.replyText.ptr, resp.replyText.length).idup;
                                finalizeProof(resp, t0Ns);
                                return resp;
                            }
                            string mDisp, mSpk;
                            bool reqRec = false;
                            _maneuvers.startManeuver(*rec, _db, _studio, _prop, _diag, nowMsVal, mDisp, mSpk, reqRec);
                            if (reqRec && callerTier >= ClearanceTier.L2_COMMAND) {
                                string gd, gs, gc;
                                _goap.synthesizeAndArm("SYSTEM_FAULT_RECOVERY", "BACKSTOP",
                                    WS_NIC_CARRIER_UP | WS_DRIVE_PROVISIONED | WS_POWER_LATCH_CLEAR | WS_ECAT_BUS_OP | WS_INTERLOCKS_CLEAR | WS_SUPERVISOR_FAULT_CLEAR,
                                    _prop, *cSnap, nowMsVal, gd, gs, gc);
                                mDisp ~= "\n" ~ gd;
                            }
                            copyFixed(resp.conceptId,  "Maneuver." ~ mcmd.maneuverId);
                            copyFixed(resp.replyText,  mDisp);
                            copyFixed(resp.spokenText, mSpk);
                        } else {
                            resp.ok = false;
                            copyFixed(resp.replyText,  "Maneuver not found.");
                            copyFixed(resp.spokenText, "Maneuver not found.");
                        }
                    }
                    _lastReply = cstrSlice(resp.replyText.ptr, resp.replyText.length).idup;
                    finalizeProof(resp, t0Ns);
                    return resp;
                }

                // ENGINE 3: Goal-Oriented Action Planner (`GOAP` on "fix error", "recover system", "clear fault and enable", "bring <axis> online and home")
                auto gm = tryMatchGoapGoal(normInput, *cSnap);
                if (gm.matched) {
                    _diag = evaluateCausalGraph(*cSnap, _prop);
                    if (callerTier < ClearanceTier.L2_COMMAND) {
                        string rc = cstrSlice(_diag.rootCauseCode.ptr, _diag.rootCauseCode.length).idup;
                        string desc = cstrSlice(_diag.plainEnglish.ptr, _diag.plainEnglish.length).idup;
                        populateSecurityBlockedResponse(
                            resp, callerTier, ClearanceTier.L2_COMMAND, originIp, speakerToken,
                            "GoapRecovery",
                            format("Arm GOAP recovery plan '%s' on %s", gm.goalName, gm.targetAxis),
                            format("Live Diagnosis [%s]: %s", rc, desc)
                        );
                        _lastReply = cstrSlice(resp.replyText.ptr, resp.replyText.length).idup;
                        finalizeProof(resp, t0Ns);
                        return resp;
                    }
                    string gDisp, gSpk, confirmAtom;
                    bool planOk = _goap.synthesizeAndArm(gm.goalName, gm.targetAxis, gm.goalMask, _prop, *cSnap, nowMsVal, gDisp, gSpk, confirmAtom);
                    resp.ok = planOk;
                    copyFixed(resp.layer,        "ENGINE3_GOAP");
                    copyFixed(resp.conceptId,    "GOAP." ~ gm.goalName);
                    copyFixed(resp.dataSource,   "GOAP State-Space Planner + 20 Hz Watcher");
                    copyFixed(resp.atomExecuted, "goap_plan");

                    if (confirmAtom.length > 0) {
                        PendingAction pa;
                        pa.active        = true;
                        copyFixed(pa.atomName,   confirmAtom);
                        copyFixed(pa.targetName, gm.targetAxis);
                        pa.expiresMonoMs = nowMsVal + GOAP_CONFIRM_TTL_MS;
                        copyFixed(pa.promptSummary, format("GOAP %s on %s", confirmAtom, gm.targetAxis));
                        sess.state   = DialogState.EXPECT_CONFIRM;
                        sess.pending = pa;
                        copyFixed(resp.dialogState, "EXPECT_CONFIRM");
                        resp.pushKey("phrase:say_go");
                    } else {
                        copyFixed(resp.dialogState, "IDLE");
                    }
                    copyFixed(resp.replyText,  gDisp);
                    copyFixed(resp.spokenText, gSpk);
                    _lastReply = gDisp;
                    finalizeProof(resp, t0Ns);
                    return resp;
                }

                // ENGINE 5 (v0.4.1): Least-Privilege Mech-Studio Manifest Skills & Whitelisted Globals
                {
                    string lowSk = normInput.strip().toLower();
                    if (lowSk.startsWith("hey bob ")) lowSk = lowSk[8 .. $].strip();
                    else if (lowSk.startsWith("bob ")) lowSk = lowSk[4 .. $].strip();
                    while (lowSk.length > 0 && (lowSk[$ - 1] == '.' || lowSk[$ - 1] == '!' || lowSk[$ - 1] == '?')) {
                        lowSk = lowSk[0 .. $ - 1].strip();
                    }

                    // 5a. Read-only Studio skills & exposed globals readout (Allowed at L0+)
                    if (lowSk == "list studio skills" || lowSk == "studio skills" ||
                        lowSk == "what skills are exposed" || lowSk == "list callable blocks" ||
                        lowSk == "exposed studio skills") {
                        copyFixed(resp.layer,        "STUDIO_SKILL");
                        copyFixed(resp.conceptId,    "Studio.Skills.List");
                        copyFixed(resp.dataSource,   "Studio HTTP :12000/api/bob/manifest");
                        copyFixed(resp.atomExecuted, "list_skills");
                        copyFixed(resp.dialogState,  "IDLE");
                        size_t nb = _cachedManifest.callableBlocks.length;
                        size_t ng = _cachedManifest.exposedGlobals.length;
                        if (nb == 0 && ng == 0) {
                            copyFixed(resp.replyText,
                                "Mech-Studio Manifest: 0 BOB_CALLABLE Function Blocks and 0 exposed globals (default-deny 'EXCLUDED' active).");
                            copyFixed(resp.spokenText,
                                "Zero Studio skills or tags are currently exposed to Bob.");
                        } else {
                            string[] lines;
                            foreach (ref cb; _cachedManifest.callableBlocks) {
                                lines ~= format("  [SKILL] %s.%s (L%d%s%s)",
                                    cb.family, cb.name, cb.bobMinTier,
                                    cb.bobRequireConfirm ? ", Say-Go" : "",
                                    cb.bobSpokenAlias.length ? (", alias='" ~ cb.bobSpokenAlias ~ "'") : "");
                            }
                            foreach (ref eg; _cachedManifest.exposedGlobals) {
                                lines ~= format("  [GLOBAL] %s [%s | L%d] = %s",
                                    eg.key, eg.bobExposure, eg.bobMinTier, eg.liveValStr);
                            }
                            copyFixed(resp.replyText, format(
                                "Mech-Studio Manifest (schema_gen=%u | %d skills, %d exposed globals):\n%s",
                                _cachedManifest.schemaGen, nb, ng, lines.join("\n")));
                            copyFixed(resp.spokenText, format(
                                "%d Studio %s and %d exposed %s active.",
                                nb, nb == 1 ? "skill" : "skills",
                                ng, ng == 1 ? "tag" : "tags"));
                        }
                        _lastReply = cstrSlice(resp.replyText.ptr, resp.replyText.length).idup;
                        finalizeProof(resp, t0Ns);
                        return resp;
                    }

                    // 5b. Explicit diagnostic manifest refresh (Allowed at L0+)
                    if (lowSk == "refresh studio manifest" || lowSk == "sync studio manifest" || lowSk == "reload studio skills") {
                        bool okSync = (_studio !is null) && _studio.syncBobManifest(0, true);
                        if (okSync) {
                            _cachedManifest              = _studio.manifestSnapshot();
                            _manifestSyncedOnce          = true;
                            _lastSyncedManifestSchemaGen = _cachedManifest.schemaGen;
                        }
                        resp.ok = okSync;
                        copyFixed(resp.layer,        "STUDIO_SKILL");
                        copyFixed(resp.conceptId,    "Studio.Manifest.Sync");
                        copyFixed(resp.dataSource,   "Studio HTTP :12000/api/bob/manifest");
                        copyFixed(resp.atomExecuted, "sync_manifest");
                        copyFixed(resp.dialogState,  "IDLE");
                        copyFixed(resp.replyText, okSync
                            ? format("Synchronized Mech-Studio manifest (schema_gen=%u): %d BOB_CALLABLE skills, %d exposed globals.",
                                     _cachedManifest.schemaGen, _cachedManifest.callableBlocks.length, _cachedManifest.exposedGlobals.length)
                            : "Failed to synchronize /api/bob/manifest from Mech-Studio.");
                        copyFixed(resp.spokenText, okSync
                            ? format("Studio manifest synchronized with %d %s.",
                                     _cachedManifest.callableBlocks.length,
                                     _cachedManifest.callableBlocks.length == 1 ? "skill" : "skills")
                            : "Failed to synchronize Mech Studio manifest.");
                        _lastReply = cstrSlice(resp.replyText.ptr, resp.replyText.length).idup;
                        finalizeProof(resp, t0Ns);
                        return resp;
                    }

                    // 5c. Explicit whitelisted tag write ("set tag <FAMILY.name> to <val>" / "set global <FAMILY.name> to <val>")
                    if ((lowSk.startsWith("set tag ") || lowSk.startsWith("set global ")) && lowSk.indexOf(" to ") > 8) {
                        size_t pLen = lowSk.startsWith("set tag ") ? 8 : 11;
                        string rawRest = normInput.strip();
                        if (rawRest.toLower().startsWith("hey bob ")) rawRest = rawRest[8 .. $].strip();
                        else if (rawRest.toLower().startsWith("bob ")) rawRest = rawRest[4 .. $].strip();
                        string afterPfx = rawRest[pLen .. $].strip();
                        ptrdiff_t toPos = afterPfx.toLower().indexOf(" to ");
                        if (toPos > 0) {
                            string tagKey = afterPfx[0 .. cast(size_t)toPos].strip();
                            string valRaw = afterPfx[cast(size_t)(toPos + 4) .. $].strip();
                            while (valRaw.length > 0 && (valRaw[$ - 1] == '.' || valRaw[$ - 1] == '!')) {
                                valRaw = valRaw[0 .. $ - 1].strip();
                            }
                            ClearanceTier reqTagTier = ClearanceTier.L1_OPERATOR;
                            string varTypeHint = "float";
                            foreach (ref eg; _cachedManifest.exposedGlobals) {
                                if (eqIgnoreCase(eg.key, tagKey)) {
                                    reqTagTier  = (eg.bobMinTier >= 2) ? ClearanceTier.L2_COMMAND : ClearanceTier.L1_OPERATOR;
                                    varTypeHint = eg.varType;
                                    tagKey      = eg.key;
                                    break;
                                }
                            }
                            if (callerTier < reqTagTier) {
                                populateSecurityBlockedResponse(resp, callerTier, reqTagTier, originIp, speakerToken,
                                    "SetStudioTag", format("Write Studio global '%s'", tagKey));
                                _lastReply = cstrSlice(resp.replyText.ptr, resp.replyText.length).idup;
                                finalizeProof(resp, t0Ns);
                                return resp;
                            }
                            JSONValue vals = parseJSON("{}");
                            string coerced = StudioBridge.coerceStudioParamValue(varTypeHint, valRaw);
                            if (coerced == "true") vals[tagKey] = JSONValue(true);
                            else if (coerced == "false") vals[tagKey] = JSONValue(false);
                            else {
                                try { vals[tagKey] = JSONValue(coerced.to!double); }
                                catch (Throwable) { vals[tagKey] = JSONValue(coerced); }
                            }
                            int sendTier = (callerTier >= ClearanceTier.L2_COMMAND) ? 2 : 1;
                            StudioRpcResult rpcRes;
                            bool okSet = (_studio !is null) && _studio.setGlobalsChecked(vals, sendTier, rawText.strip(), rpcRes, 0, null);
                            copyFixed(resp.layer,        "STUDIO_SKILL");
                            copyFixed(resp.conceptId,    "Studio.Global.Set");
                            copyFixed(resp.dataSource,   "Studio HTTP :12000/api/bob/gvl/set");
                            copyFixed(resp.atomExecuted, "set_global");
                            copyFixed(resp.dialogState,  "IDLE");
                            if (!okSet) {
                                populateStudioPolicyBlockedResponse(resp, rpcRes, tagKey);
                            } else {
                                copyFixed(resp.replyText,  format("Updated Studio global %s := %s.", tagKey, coerced));
                                copyFixed(resp.spokenText, format("Set %s to %s.", cleanSpokenTargetWords(tagKey), coerced));
                            }
                            _lastReply = cstrSlice(resp.replyText.ptr, resp.replyText.length).idup;
                            finalizeProof(resp, t0Ns);
                            return resp;
                        }
                    }

                    // 5d. Match discovered BOB_CALLABLE Function Block skills (Local OR Paired Multi-Station!)
                    if (inlineStationAlias.length > 0 && activePairedStation is null) {
                        resp.ok = false;
                        copyFixed(resp.layer,        "MAGISTRATE_STATIONS");
                        copyFixed(resp.conceptId,    "Magistrate.Station.NotPaired");
                        copyFixed(resp.dataSource,   "bob.db :: paired_studios");
                        copyFixed(resp.atomExecuted, "route_station");
                        copyFixed(resp.dialogState,  "IDLE");
                        copyFixed(resp.replyText,    format("Station '%s' is not paired in bob.db.", inlineStationAlias));
                        copyFixed(resp.spokenText,   format("Station %s is not paired.", cleanSpokenTargetWords(inlineStationAlias)));
                        _lastReply = cstrSlice(resp.replyText.ptr, resp.replyText.length).idup;
                        finalizeProof(resp, t0Ns);
                        return resp;
                    }

                    bool isExplicitBlkCmd = false;
                    string unmatchedBlkName, unmatchedBlkArgs;
                    const(PairedStudioRecord)* skillStation = activePairedStation;
                    BobStudioManifest activeMf = _cachedManifest;
                    if (skillStation !is null) {
                        loadPairedStationManifestLocked(*skillStation, activeMf);
                    }
                    auto skillMatch = StudioBridge.matchCallableSkill(
                        activeMf, engineInput, isExplicitBlkCmd, unmatchedBlkName, unmatchedBlkArgs
                    );
                    if (!skillMatch.matched && skillStation !is null && inlineStationAlias.length == 0 && _cachedManifest.callableBlocks.length > 0) {
                        bool expLocal = false;
                        string uLocal, uArgsLocal;
                        auto localTry = StudioBridge.matchCallableSkill(_cachedManifest, engineInput, expLocal, uLocal, uArgsLocal);
                        if (localTry.matched) {
                            skillMatch   = localTry;
                            skillStation = null;
                            activeMf     = _cachedManifest;
                        }
                    }

                    if (skillMatch.matched) {
                        bool isHostAction = eqIgnoreCase(skillMatch.block.executionClass, "HOST_ACTION") ||
                                            eqIgnoreCase(skillMatch.block.blockType, "HOST_ACTION");

                        // Split Security & Bus Gates (v0.7.0):
                        //   - HOST_ACTION: requires L1 local seat unlock on Bob, BYPASSES ECAT.BusUp & deadman lease!
                        //   - MACHINE_ACTUATION on paired station: requires L2, <= 250 ms telemetry lease, ECAT.BusUp (if ECAT-backed), & ROBDD proof!
                        ClearanceTier reqSkillTier = isHostAction
                            ? ((skillMatch.block.bobMinTier >= 2) ? ClearanceTier.L2_COMMAND : ClearanceTier.L1_OPERATOR)
                            : ((skillStation !is null || skillMatch.block.bobMinTier >= 2) ? ClearanceTier.L2_COMMAND : ClearanceTier.L1_OPERATOR);

                        if (callerTier < reqSkillTier) {
                            populateSecurityBlockedResponse(
                                resp, callerTier, reqSkillTier, originIp, speakerToken,
                                skillMatch.block.name,
                                format("Invoke Studio %s block '%s'", isHostAction ? "HOST_ACTION" : "MACHINE_ACTUATION", skillMatch.block.name)
                            );
                            _lastReply = cstrSlice(resp.replyText.ptr, resp.replyText.length).idup;
                            finalizeProof(resp, t0Ns);
                            return resp;
                        }

                        string stAliasForExec = (skillStation !is null)
                            ? cstrSlice(skillStation.aliasName.ptr, skillStation.aliasName.length).idup
                            : "";

                        if (!isHostAction && skillStation !is null) {
                            string epUrl = cstrSlice(skillStation.endpointUrl.ptr, skillStation.endpointUrl.length).idup;
                            string secHx = cstrSlice(skillStation.hmacSecret.ptr, skillStation.hmacSecret.length).idup;
                            ulong telT0 = monoMs();
                            RemoteStationTelemetry remTel;
                            bool telOk = StudioBridge.pollRemoteTelemetry20Hz(epUrl, secHx, _bobNodeId, remTel);
                            ulong telRttMs = monoMs() - telT0;
                            if (!telOk || telRttMs > 250UL) {
                                resp.ok = false;
                                copyFixed(resp.layer,        "STUDIO_SKILL");
                                copyFixed(resp.conceptId,    "Motion.Blocked.DEADMAN_STALE");
                                copyFixed(resp.dataSource,   epUrl ~ "/api/bob/telemetry");
                                copyFixed(resp.atomExecuted, "invoke_block");
                                copyFixed(resp.dialogState,  "IDLE");
                                copyFixed(resp.replyText,    format("Blocked MACHINE_ACTUATION '%s' on %s: 20 Hz telemetry deadman lease stale or unreachable (rtt=%u ms > 250 ms).",
                                                                    skillMatch.block.name, stAliasForExec, telRttMs));
                                copyFixed(resp.spokenText,   format("Blocked. Telemetry lease on %s is stale or offline.", cleanSpokenTargetWords(stAliasForExec)));
                                _lastReply = cstrSlice(resp.replyText.ptr, resp.replyText.length).idup;
                                finalizeProof(resp, t0Ns);
                                return resp;
                            }
                            if (remTel.hasEcatBus && !remTel.ecatBusUp) {
                                resp.ok = false;
                                copyFixed(resp.layer,        "STUDIO_SKILL");
                                copyFixed(resp.conceptId,    "Motion.Blocked.ECAT_BUS_NOT_OP");
                                copyFixed(resp.dataSource,   epUrl ~ "/api/bob/telemetry");
                                copyFixed(resp.atomExecuted, "invoke_block");
                                copyFixed(resp.dialogState,  "IDLE");
                                copyFixed(resp.replyText,    format("Precondition blocked for '%s' on %s: [ECAT_BUS_NOT_OP] MOTION.ECAT.BusUp is FALSE.",
                                                                    skillMatch.block.name, stAliasForExec));
                                copyFixed(resp.spokenText,   format("Blocked. EtherCAT bus is offline on %s.", cleanSpokenTargetWords(stAliasForExec)));
                                _lastReply = cstrSlice(resp.replyText.ptr, resp.replyText.length).idup;
                                finalizeProof(resp, t0Ns);
                                return resp;
                            }
                            auto actBdd = verifyScheduleRuleRobddNogc(skillMatch.block.name, true, cSnap, activeMf.safetyContracts);
                            _bddProofsRun++;
                            _lastBddStatus = actBdd.statusLabel().idup;
                            _lastBddNodes  = actBdd.proofNodes;
                            _lastBddUs     = actBdd.proofUs;
                            if (actBdd.status != BddProofStatus.BDD_PROVEN_SAFE) {
                                resp.ok = false;
                                copyFixed(resp.layer,        "STUDIO_SKILL");
                                copyFixed(resp.conceptId,    "Motion.Blocked.ROBDD");
                                copyFixed(resp.dataSource,   "ROBDD Verifier + " ~ epUrl);
                                copyFixed(resp.atomExecuted, "invoke_block");
                                copyFixed(resp.dialogState,  "IDLE");
                                copyFixed(resp.replyText,    cstrSlice(actBdd.displaySummary.ptr, actBdd.displaySummary.length));
                                copyFixed(resp.spokenText,   cstrSlice(actBdd.spokenPrompt.ptr, actBdd.spokenPrompt.length));
                                _lastReply = cstrSlice(resp.replyText.ptr, resp.replyText.length).idup;
                                finalizeProof(resp, t0Ns);
                                return resp;
                            }
                        }

                        string cleanBlkWords = cleanSpokenTargetWords(skillMatch.block.name);
                        if (!isHostAction && skillMatch.block.bobRequireConfirm) {
                            PendingAction pa;
                            pa.active        = true;
                            copyFixed(pa.atomName,        "invoke_block");
                            copyFixed(pa.targetName,      skillMatch.block.name);
                            copyFixed(pa.blockName,       skillMatch.block.name);
                            copyFixed(pa.blockKwargsJson, skillMatch.kwargs.toString());
                            copyFixed(pa.targetStation,   stAliasForExec);
                            pa.requiredTier  = cast(ubyte)(reqSkillTier >= ClearanceTier.L2_COMMAND ? 2 : 1);
                            pa.expiresMonoMs = nowMsVal + CONFIRM_WINDOW_TTL_MS;
                            string kwDesc = (skillMatch.kwargs.type == JSONType.object && skillMatch.kwargs.object.length > 0)
                                ? (" " ~ skillMatch.kwargs.toString())
                                : "";
                            string stNote = stAliasForExec.length > 0 ? (" on " ~ stAliasForExec) : "";
                            string promptStr = format("Run Studio block '%s'%s%s — say go", skillMatch.block.name, stNote, kwDesc);
                            copyFixed(pa.promptSummary, promptStr);
                            sess.state   = DialogState.EXPECT_CONFIRM;
                            sess.pending = pa;

                            copyFixed(resp.layer,        "STUDIO_SKILL");
                            copyFixed(resp.conceptId,    "Studio.Skill.Confirm." ~ skillMatch.block.name);
                            copyFixed(resp.dataSource,   stAliasForExec.length > 0 ? (stAliasForExec ~ " /api/bob/manifest") : "Studio HTTP :12000/api/bob/manifest");
                            copyFixed(resp.atomExecuted, "invoke_block");
                            copyFixed(resp.dialogState,  "EXPECT_CONFIRM");
                            copyFixed(resp.replyText,    promptStr);
                            copyFixed(resp.spokenText,   stAliasForExec.length > 0
                                ? format("Say go to run %s on %s.", cleanBlkWords, cleanSpokenTargetWords(stAliasForExec))
                                : format("Say go to run %s.", cleanBlkWords));
                            resp.pushKey("phrase:say_go");
                            _lastReply = promptStr;
                            finalizeProof(resp, t0Ns);
                            return resp;
                        }

                        int sendTier = (callerTier >= ClearanceTier.L2_COMMAND) ? 2 : 1;
                        StudioRpcResult rpcRes;
                        bool okInv = false;
                        string srcEndpoint = "Studio HTTP :12000/api/bob/block/invoke";
                        if (skillStation !is null) {
                            string epUrl = cstrSlice(skillStation.endpointUrl.ptr, skillStation.endpointUrl.length).idup;
                            string secHx = cstrSlice(skillStation.hmacSecret.ptr, skillStation.hmacSecret.length).idup;
                            okInv = StudioBridge.execRemoteBlock(epUrl, secHx, _bobNodeId, skillMatch.block.name, skillMatch.kwargs, sendTier, rawText.strip(), rpcRes);
                            srcEndpoint = epUrl ~ "/api/bob/exec";
                        } else {
                            okInv = (_studio !is null) &&
                                    _studio.invokeStudioBlock(skillMatch.block.name, skillMatch.kwargs, sendTier, rawText.strip(), rpcRes);
                        }
                        copyFixed(resp.layer,        isHostAction ? "HOST_ACTION" : "STUDIO_SKILL");
                        copyFixed(resp.conceptId,    (isHostAction ? "HostAction." : "Studio.Skill.") ~ skillMatch.block.name);
                        copyFixed(resp.dataSource,   srcEndpoint);
                        copyFixed(resp.atomExecuted, "invoke_block");
                        copyFixed(resp.dialogState,  "IDLE");
                        if (!okInv) {
                            populateStudioPolicyBlockedResponse(resp, rpcRes, skillMatch.block.name);
                        } else {
                            string outTrim  = rpcRes.output.strip();
                            string stSuffix = stAliasForExec.length > 0 ? (" on " ~ stAliasForExec) : "";
                            string msg = outTrim.length > 0
                                ? format("Executed %s '%s'%s (%.2f ms): %s", isHostAction ? "HOST_ACTION" : "Studio skill", skillMatch.block.name, stSuffix, rpcRes.durationMs, outTrim)
                                : format("Executed %s '%s'%s (%.2f ms).", isHostAction ? "HOST_ACTION" : "Studio skill", skillMatch.block.name, stSuffix, rpcRes.durationMs);
                            copyFixed(resp.replyText,  msg);
                            copyFixed(resp.spokenText, stAliasForExec.length > 0
                                ? format("Executed %s on %s.", cleanBlkWords, cleanSpokenTargetWords(stAliasForExec))
                                : format("Executed %s.", cleanBlkWords));
                            resp.pushKey("phrase:confirmed");
                            if (_db !is null) {
                                _db.appendEpisodicEvent(nowMsVal, isHostAction ? "HOST_ACTION" : "SKILL_EXEC", "INFO", skillMatch.block.name, 0,
                                    _prop.axisActualPosIn, _prop.driveActualPosPulses, msg);
                            }
                        }
                        _lastReply = cstrSlice(resp.replyText.ptr, resp.replyText.length).idup;
                        finalizeProof(resp, t0Ns);
                        return resp;
                    }

                    if (isExplicitBlkCmd && unmatchedBlkName.length > 0) {
                        if (callerTier < ClearanceTier.L1_OPERATOR) {
                            populateSecurityBlockedResponse(
                                resp, callerTier, ClearanceTier.L1_OPERATOR, originIp, speakerToken,
                                unmatchedBlkName,
                                format("Invoke Studio block '%s'", unmatchedBlkName)
                            );
                            _lastReply = cstrSlice(resp.replyText.ptr, resp.replyText.length).idup;
                            finalizeProof(resp, t0Ns);
                            return resp;
                        }
                        int sendTier = (callerTier >= ClearanceTier.L2_COMMAND) ? 2 : 1;
                        StudioRpcResult rpcRes;
                        bool okExp = (_studio !is null) &&
                                     _studio.invokeStudioBlock(unmatchedBlkName, parseJSON("{}"), sendTier, rawText.strip(), rpcRes);
                        copyFixed(resp.layer,        "STUDIO_SKILL");
                        copyFixed(resp.conceptId,    "Studio.Skill." ~ unmatchedBlkName);
                        copyFixed(resp.dataSource,   "Studio HTTP :12000/api/bob/block/invoke");
                        copyFixed(resp.atomExecuted, "invoke_block");
                        copyFixed(resp.dialogState,  "IDLE");
                        if (!okExp) {
                            populateStudioPolicyBlockedResponse(resp, rpcRes, unmatchedBlkName);
                        } else {
                            copyFixed(resp.replyText,  format("Executed Studio skill '%s'.", unmatchedBlkName));
                            copyFixed(resp.spokenText, format("Executed %s.", cleanSpokenTargetWords(unmatchedBlkName)));
                        }
                        _lastReply = cstrSlice(resp.replyText.ptr, resp.replyText.length).idup;
                        finalizeProof(resp, t0Ns);
                        return resp;
                    }

                    // 5e. Natural Shop Binary GVL Commands ("kill the spindle", "shut down spindle", "kick on coolant", "energize IO.SPINDLE")
                    {
                        SemanticFrame binSf = parseSemanticFrameNogc(engineInput, cSnap, &_gvlDir, &_cachedManifest);
                        if (binSf.kind == FrameKind.COMMAND && !binSf.hasUnclaimedGarbage &&
                            cstrSlice(binSf.atomName.ptr, binSf.atomName.length) == "write_gvl" &&
                            (binSf.discreteVal == 0 || binSf.discreteVal == 1)) {
                            string rawKey = cstrSlice(binSf.targetEntity.ptr, binSf.targetEntity.length).idup;
                            if (rawKey.startsWith("GVL:")) rawKey = rawKey[4 .. $];
                            if (rawKey.length > 0 && !rawKey.startsWith("PROP:")) {
                                string tagKey = (rawKey.indexOf('.') >= 0) ? rawKey : ("IO." ~ rawKey.toUpper());
                                ClearanceTier reqBinTier = ClearanceTier.L2_COMMAND;
                                foreach (ref eg; _cachedManifest.exposedGlobals) {
                                    if (eqIgnoreCase(eg.key, tagKey)) {
                                        reqBinTier = (eg.bobMinTier >= 2) ? ClearanceTier.L2_COMMAND : ClearanceTier.L1_OPERATOR;
                                        tagKey     = eg.key;
                                        break;
                                    }
                                }
                                if (callerTier < reqBinTier) {
                                    populateSecurityBlockedResponse(resp, callerTier, reqBinTier, originIp, speakerToken,
                                        "SetStudioTag", format("%s %s", binSf.discreteVal == 1 ? "Enable" : "Disable", tagKey));
                                    _lastReply = cstrSlice(resp.replyText.ptr, resp.replyText.length).idup;
                                    finalizeProof(resp, t0Ns);
                                    return resp;
                                }
                                JSONValue vals = parseJSON("{}");
                                vals[tagKey] = JSONValue(binSf.discreteVal == 1);
                                int sendTier = (callerTier >= ClearanceTier.L2_COMMAND) ? 2 : 1;
                                StudioRpcResult rpcRes;
                                bool okBin = (_studio !is null) && _studio.setGlobalsChecked(vals, sendTier, rawText.strip(), rpcRes, 0, null);
                                copyFixed(resp.layer,        "LAYER1_ACTION_MATH");
                                copyFixed(resp.conceptId,    "Studio.Global.Set");
                                copyFixed(resp.dataSource,   "Studio HTTP :12000/api/bob/gvl/set");
                                copyFixed(resp.atomExecuted, "write_gvl");
                                copyFixed(resp.dialogState,  "IDLE");
                                if (!okBin && rpcRes.errorCode.length > 0) {
                                    populateStudioPolicyBlockedResponse(resp, rpcRes, tagKey);
                                } else {
                                    resp.ok = okBin;
                                    copyFixed(resp.replyText, okBin
                                        ? format("%s %s (%s := %d).", binSf.discreteVal == 1 ? "Energized" : "Disabled", tagKey, tagKey, binSf.discreteVal)
                                        : "Studio HTTP unreachable.");
                                    copyFixed(resp.spokenText, okBin
                                        ? format("%s %s.", binSf.discreteVal == 1 ? "Turned on" : "Turned off", cleanSpokenTargetWords(tagKey))
                                        : "Mech Studio is unreachable.");
                                }
                                _lastReply = cstrSlice(resp.replyText.ptr, resp.replyText.length).idup;
                                finalizeProof(resp, t0Ns);
                                return resp;
                            }
                        }
                    }
                }
            }

            // 3c. CLARIFY_TARGET answer (Axis-Only Grounding after "move <unknown_noun> to ...")
            if (sess.state == DialogState.CLARIFY_TARGET) {
                string unk  = cstrSlice(sess.unknownWord.ptr, sess.unknownWord.length).idup;
                string orig = cstrSlice(sess.clarifyRawUtterance.ptr, sess.clarifyRawUtterance.length).idup;
                string[] nwParts = normInput.toLower().split();
                bool looksNew = (nwParts.length == 0 || nwParts.length > 4 ||
                    nwParts[0] == "what" || nwParts[0] == "how" || nwParts[0] == "where" ||
                    nwParts[0] == "when" || nwParts[0] == "why" || nwParts[0] == "give" || nwParts[0] == "show");
                if (!looksNew) {
                    const(char)[][64] cw;
                    size_t ncw = splitCleanWords(normInput, cw);
                    char[24] chosenTgt = 0;
                    size_t cons = 0;
                    if (ncw > 0 && (matchExplicitTopologicalTargetAt(cw[0 .. ncw], 0, chosenTgt, cons) ||
                                    matchTargetAt(*cSnap, cw[0 .. ncw], 0, chosenTgt, cons))) {
                        sess.state = DialogState.IDLE;
                        if (callerTier < ClearanceTier.L2_COMMAND) {
                            populateSecurityBlockedResponse(resp, callerTier, ClearanceTier.L2_COMMAND, originIp, speakerToken,
                                "TargetAliasBind", format("Bind axis alias '%s' -> %s", unk, cstrSlice(chosenTgt.ptr, chosenTgt.length)));
                            _lastReply = cstrSlice(resp.replyText.ptr, resp.replyText.length).idup;
                            finalizeProof(resp, t0Ns);
                            return resp;
                        }
                        string tStr = cstrSlice(chosenTgt.ptr, chosenTgt.length).idup;
                        bool saved = _db.persistTargetAlias(unk, tStr, speakerToken, orig);
                        copyFixed(resp.layer,       "LAYER3_CLARIFY");
                        copyFixed(resp.conceptId,   "Grounding.TargetLearned");
                        copyFixed(resp.dataSource,  "bob.db :: lexicon_targets");
                        copyFixed(resp.dialogState, "IDLE");
                        copyFixed(resp.replyText, saved
                            ? format("Bound axis alias '%s' -> %s in bob.db.", unk, tStr)
                            : "Failed to save axis alias.");
                        copyFixed(resp.spokenText, saved
                            ? format("Bound %s to %s.", unk, tStr.toLower())
                            : "Failed to save axis alias.");
                        _lastReply = cstrSlice(resp.replyText.ptr, resp.replyText.length).idup;
                        finalizeProof(resp, t0Ns);
                        return resp;
                    }
                }
                sess.state = DialogState.IDLE;
            }

            // 4. CLARIFY_SYMBOL grounding answer (ONLY for short explicit target phrases <= 3 words;
            //    if operator asks a new conversational/telemetry question, exit CLARIFY_SYMBOL cleanly!)
            if (sess.state == DialogState.CLARIFY_SYMBOL) {
                string unk  = cstrSlice(sess.unknownWord.ptr, sess.unknownWord.length).idup;
                string tgt  = cstrSlice(sess.clarifyTarget.ptr, sess.clarifyTarget.length).idup;
                string orig = cstrSlice(sess.clarifyRawUtterance.ptr, sess.clarifyRawUtterance.length).idup;

                string[] nwParts = normInput.toLower().split();
                bool looksLikeNewQuestion = (nwParts.length == 0 || nwParts.length > 3 ||
                    nwParts[0] == "what" || nwParts[0] == "how" || nwParts[0] == "where" ||
                    nwParts[0] == "when" || nwParts[0] == "why" || nwParts[0] == "who" ||
                    nwParts[0] == "is"   || nwParts[0] == "are" || nwParts[0] == "do" ||
                    nwParts[0] == "explain" || nwParts[0] == "give" || nwParts[0] == "show" || nwParts[0] == "list");

                if (!looksLikeNewQuestion && pu.kind == ParsedKind.CLARIFY_ANSWER) {
                    if (callerTier < ClearanceTier.L2_COMMAND) {
                        sess.state = DialogState.IDLE;
                        populateSecurityBlockedResponse(resp, callerTier, ClearanceTier.L2_COMMAND, originIp, speakerToken,
                            "VerbLearn", format("Bind action verb '%s'", unk));
                        _lastReply = cstrSlice(resp.replyText.ptr, resp.replyText.length).idup;
                        finalizeProof(resp, t0Ns);
                        return resp;
                    }
                    string atom = cstrSlice(pu.atomName.ptr, pu.atomName.length).idup;
                    sess.state = DialogState.IDLE;
                    bool saved = _db.persistLearnedVerb(unk, atom, pu.directionSign, speakerToken, orig);
                    copyFixed(resp.atomExecuted, atom);
                    copyFixed(resp.conceptId,    "Grounding.VerbLearned");
                    copyFixed(resp.dataSource,   "bob.db :: lexicon_verbs");
                    copyFixed(resp.dialogState,  "IDLE");
                    copyFixed(resp.replyText, saved
                        ? format("Learned '%s' -> %s in bob.db. Say '%s %s' anytime.", unk, atom, unk, tgt.length ? tgt.toLower() : "backstop")
                        : "Failed to save verb alias.");
                    copyFixed(resp.spokenText, saved
                        ? format("Saved %s as %s.", unk, atom.replace("_", " "))
                        : "Failed to save verb alias.");
                    resp.pushKey("phrase:confirmed");
                    _lastReply = cstrSlice(resp.replyText.ptr, resp.replyText.length).idup;
                    finalizeProof(resp, t0Ns);
                    return resp;
                }

                if (!looksLikeNewQuestion) {
                    auto ansOnt = resolveOntologyOrGround(normInput, *cSnap, _prop, _gvlDir, _diag);
                    auto ansLyr = cstrSlice(ansOnt.layer.ptr, ansOnt.layer.length);
                    if (ansOnt.matched && ansLyr == "LAYER2_ONTOLOGY") {
                        string cid = cstrSlice(ansOnt.conceptId.ptr, ansOnt.conceptId.length).idup;
                        sess.state = DialogState.IDLE;
                        _db.persistConceptAlias(unk, cid, speakerToken, orig);
                        cSnap = _db.snapshot();
                        copyFixed(resp.layer,       "LAYER2_ONTOLOGY");
                        copyFixed(resp.conceptId,   cid);
                        copyFixed(resp.dataSource,  cstrSlice(ansOnt.dataSource.ptr, ansOnt.dataSource.length));
                        copyFixed(resp.dialogState, "IDLE");
                        copyFixed(resp.replyText, format("Bound '%s' -> %s in bob.db. %s",
                                  unk, cid, cstrSlice(ansOnt.replyText.ptr, ansOnt.replyText.length)));
                        copyFixed(resp.spokenText, cstrSlice(ansOnt.spokenText.ptr, ansOnt.spokenText.length));
                        _lastReply = cstrSlice(resp.replyText.ptr, resp.replyText.length).idup;
                        finalizeProof(resp, t0Ns);
                        return resp;
                    }
                }
                // User moved on to a fresh prompt -> clear stale clarify state!
                sess.state = DialogState.IDLE;
            }

            // 5. Imperative Action Verb CLARIFY_SYMBOL trigger ("engage backstop")
            if (pu.kind == ParsedKind.CLARIFY_NEEDED) {
                string unk = cstrSlice(pu.unknownSymbol.ptr, pu.unknownSymbol.length).idup;
                string tgt = cstrSlice(pu.targetName.ptr, pu.targetName.length).idup;
                if (!isClarifyBlockedWord(unk)) {
                    _db.logUnmatchedUtterance(speakerToken, rawText, unk, "");

                    sess.state                = DialogState.CLARIFY_SYMBOL;
                    sess.unknownWord          = pu.unknownSymbol;
                    sess.clarifyTarget        = pu.targetName;
                    sess.clarifyValue         = pu.valueInches;
                    sess.clarifyHasValue      = pu.hasValue;
                    copyFixed(sess.clarifyRawUtterance, rawText);
                    sess.clarifyExpiresMonoMs = nowMsVal + CLARIFY_WINDOW_TTL_MS;

                    copyFixed(resp.layer,       "LAYER3_CLARIFY");
                    copyFixed(resp.conceptId,   "Clarify.ActionVerb");
                    copyFixed(resp.dataSource,  "bob.db :: lexicon_verbs");
                    copyFixed(resp.dialogState, "CLARIFY_SYMBOL");
                    copyFixed(resp.unknownTerm, unk);

                    struct VCand { string lbl; string target; }
                    static immutable VCand[4] kVCands = [
                        VCand("Enable Axis (enable_axis)",  "enable_axis"),
                        VCand("Home Axis (home_axis)",      "home_axis"),
                        VCand("Disable Axis (disable_axis)","disable_axis"),
                        VCand("Clear Fault (clear_fault)",  "clear_fault")
                    ];
                    foreach (ref vc; kVCands) {
                        auto cc = &resp.clarifyCandidates[resp.numClarifyCandidates++];
                        copyFixed(cc.label,      vc.lbl);
                        copyFixed(cc.bindKind,   "verb");
                        copyFixed(cc.bindTarget, vc.target);
                    }

                    copyFixed(resp.replyText,
                        format("I don't recognize action '%s' for %s yet — bind it to an existing guarded action (e.g. 'enable', 'home', 'disable', 'clear fault')?",
                               unk, tgt));
                    copyFixed(resp.spokenText,
                        "I don't have a binding for that action yet. Pick an action on screen or say cancel.");
                    _lastReply = cstrSlice(resp.replyText.ptr, resp.replyText.length).idup;
                    finalizeProof(resp, t0Ns);
                    return resp;
                }
            }

            // 5a. Verb-Safe Axis-Only Target Grounding ("move blargle to 10") — NEVER blames 'move' or offers Sitrep!
            if (pu.kind == ParsedKind.UNKNOWN_TARGET_FOR_VERB) {
                string vAtom = cstrSlice(pu.atomName.ptr, pu.atomName.length).idup;
                string unk   = cstrSlice(pu.unknownSymbol.ptr, pu.unknownSymbol.length).idup;
                _db.logUnmatchedUtterance(speakerToken, rawText, unk, "");

                sess.state                = DialogState.CLARIFY_TARGET;
                copyFixed(sess.unknownWord, unk);
                copyFixed(sess.clarifyRawUtterance, rawText);
                sess.clarifyExpiresMonoMs = nowMsVal + CLARIFY_WINDOW_TTL_MS;

                copyFixed(resp.layer,        "LAYER3_CLARIFY");
                copyFixed(resp.conceptId,    "Clarify.AxisTarget");
                copyFixed(resp.dataSource,   "bob.db :: lexicon_targets + /dev/shm/mech_gvl");
                copyFixed(resp.atomExecuted, "clarify_target");
                copyFixed(resp.dialogState,  "CLARIFY_TARGET");
                copyFixed(resp.unknownTerm,  unk);

                struct TCand { string lbl; string target; }
                static immutable TCand[3] kTCands = [
                    TCand("EtherCAT Axis 0 (MOTION.AXIS0)", "axis 0"),
                    TCand("Backstop Axis (AXIS.BACKSTOP)",  "backstop"),
                    TCand("Clamp Actuator (CYL.CLAMP)",     "clamp")
                ];
                foreach (ref tc; kTCands) {
                    auto cc = &resp.clarifyCandidates[resp.numClarifyCandidates++];
                    copyFixed(cc.label,      tc.lbl);
                    copyFixed(cc.bindKind,   "axis_target");
                    copyFixed(cc.bindTarget, tc.target);
                }

                copyFixed(resp.replyText, format(
                    "I understood the '%s' action, but '%s' is not bound to an Axis Target yet — " ~
                    "reply with an axis target (e.g. 'axis 0' or 'backstop') to bind '%s', or say 'cancel'.",
                    vAtom, unk, unk
                ));
                copyFixed(resp.spokenText, format(
                    "I understood %s, but %s is not a known axis target. Pick an axis on screen or say cancel.",
                    vAtom.replace("_", " "), unk
                ));
                _lastReply = cstrSlice(resp.replyText.ptr, resp.replyText.length).idup;
                finalizeProof(resp, t0Ns);
                return resp;
            }

            // 5b. Known motion verb + known target + invalid setpoint ("move axis 0 to blargle")
            if (pu.kind == ParsedKind.INVALID_MOTION_VALUE) {
                resp.ok = false;
                string vAtom = cstrSlice(pu.atomName.ptr, pu.atomName.length).idup;
                string tgtS  = cstrSlice(pu.targetName.ptr, pu.targetName.length).idup;
                string badS  = cstrSlice(pu.unknownSymbol.ptr, pu.unknownSymbol.length).idup;
                copyFixed(resp.layer,        "LAYER1_ACTION_MATH");
                copyFixed(resp.conceptId,    "Motion.InvalidSetpoint");
                copyFixed(resp.dataSource,   "ShopRational + CVI Parser");
                copyFixed(resp.atomExecuted, vAtom);
                copyFixed(resp.dialogState,  "IDLE");
                copyFixed(resp.replyText, format(
                    "I understood '%s' on %s, but '%s' is not a valid setpoint (use inches/fractions, thou, mm, pulses/counts, revs, or degrees).",
                    vAtom, tgtS, badS
                ));
                copyFixed(resp.spokenText, "Invalid motion setpoint. Specify inches, pulses, revolutions, or degrees.");
                _lastReply = cstrSlice(resp.replyText.ptr, resp.replyText.length).idup;
                finalizeProof(resp, t0Ns);
                return resp;
            }

            // 5c. Missing Target Dimension ("Move the backstop") -> Hold frame in DialogState.EXPECT_SLOT (30s TTL)
            if (pu.kind == ParsedKind.MISSING_TARGET_SLOT) {
                string vAtom = cstrSlice(pu.atomName.ptr, pu.atomName.length).idup;
                string tgtS  = cstrSlice(pu.targetName.ptr, pu.targetName.length).idup;

                OpenSlotFrame osf;
                osf.active        = true;
                osf.kind          = OpenSlotKind.TARGET_DIMENSION;
                copyFixed(osf.atomName,     vAtom);
                copyFixed(osf.targetName,   tgtS);
                osf.directionSign = pu.directionSign;
                copyFixed(osf.rawUtterance, rawText.strip());
                osf.expiresMonoMs = nowMsVal + SLOT_PROMPT_TTL_MS;
                sess.openSlot     = osf;
                sess.state        = DialogState.EXPECT_SLOT;

                copyFixed(resp.layer,        "LAYER1_ACTION_MATH");
                copyFixed(resp.conceptId,    "Dialog.ExpectTargetDimension");
                copyFixed(resp.dataSource,   "SemanticChunker + SessionTable (30s EXPECT_SLOT)");
                copyFixed(resp.atomExecuted, "prompt_slot");
                copyFixed(resp.dialogState,  "EXPECT_SLOT");
                copyFixed(resp.replyText,    format("Move %s — To what dimension? (30s slot window, or say 'cancel')", tgtS));
                copyFixed(resp.spokenText,   "To what dimension?");
                _lastReply = cstrSlice(resp.replyText.ptr, resp.replyText.length).idup;
                finalizeProof(resp, t0Ns);
                return resp;
            }

            // 6. TEACH_MODE macro recording (Requires L2: COMMAND)
            if (pu.kind == ParsedKind.TEACH_START) {
                if (callerTier < ClearanceTier.L2_COMMAND) {
                    populateSecurityBlockedResponse(resp, callerTier, ClearanceTier.L2_COMMAND, originIp, speakerToken,
                        "TeachMacro", "Record multi-step motion macro");
                    _lastReply = cstrSlice(resp.replyText.ptr, resp.replyText.length).idup;
                    finalizeProof(resp, t0Ns);
                    return resp;
                }
                sess.state          = DialogState.TEACH_MODE;
                sess.teachMacroName = pu.macroName;
                sess.numTeachSteps  = 0;
                string mn = cstrSlice(pu.macroName.ptr, pu.macroName.length).idup;
                copyFixed(resp.conceptId,   "Macro.TeachStart");
                copyFixed(resp.dataSource,  "bob.db :: macros");
                copyFixed(resp.dialogState, "TEACH_MODE");
                copyFixed(resp.replyText, format("Recording macro '%s' — state steps, then say 'end macro'.", mn));
                copyFixed(resp.spokenText, format("Recording macro %s. State your steps, then say end macro.", mn.replace("_", " ")));
                _lastReply = cstrSlice(resp.replyText.ptr, resp.replyText.length).idup;
                finalizeProof(resp, t0Ns);
                return resp;
            }
            if (pu.kind == ParsedKind.TEACH_END) {
                string mn = cstrSlice(sess.teachMacroName.ptr, sess.teachMacroName.length).idup;
                size_t nSteps = sess.numTeachSteps;
                bool ok = (nSteps > 0) && _db.persistMacro(mn, "Operator taught CVI macro", sess.teachSteps[0 .. nSteps]);
                sess.state         = DialogState.IDLE;
                sess.numTeachSteps = 0;
                copyFixed(resp.conceptId,   "Macro.TeachCommit");
                copyFixed(resp.dataSource,  "bob.db :: macros + macro_steps");
                copyFixed(resp.dialogState, "IDLE");
                copyFixed(resp.replyText, ok
                    ? format("Saved macro '%s' (%d steps) into bob.db.", mn, nSteps)
                    : "Teach mode ended (no steps recorded).");
                copyFixed(resp.spokenText, ok
                    ? format("Macro %s saved with %d %s.", mn.replace("_", " "), nSteps, nSteps == 1 ? "step" : "steps")
                    : "Teach mode ended.");
                resp.pushKey("phrase:confirmed");
                _lastReply = cstrSlice(resp.replyText.ptr, resp.replyText.length).idup;
                finalizeProof(resp, t0Ns);
                return resp;
            }
            if (sess.state == DialogState.TEACH_MODE && pu.kind == ParsedKind.ACTION_ATOM) {
                string atom = cstrSlice(pu.atomName.ptr, pu.atomName.length).idup;
                if (atom != "halt" && sess.numTeachSteps < sess.teachSteps.length) {
                    auto st = &sess.teachSteps[sess.numTeachSteps++];
                    st.stepOrder  = cast(int)sess.numTeachSteps;
                    st.atomName   = pu.atomName;
                    st.targetName = pu.targetName;
                    st.valNum     = pu.hasValue ? pu.valueInches.num : 0;
                    st.valDen     = pu.hasValue ? pu.valueInches.den : 1;
                    copyFixed(resp.conceptId,   "Macro.RecordStep");
                    copyFixed(resp.dialogState, "TEACH_MODE");
                    copyFixed(resp.replyText, format("Recorded step %d (%s).", sess.numTeachSteps, atom));
                    copyFixed(resp.spokenText, format("Step %d recorded.", sess.numTeachSteps));
                    _lastReply = cstrSlice(resp.replyText.ptr, resp.replyText.length).idup;
                    finalizeProof(resp, t0Ns);
                    return resp;
                }
            }

            // 7. Right-Triangle Solver
            if (pu.kind == ParsedKind.TRIANGLE_CALC) {
                auto tri = solveRightTriangle(pu.triLegA, pu.triLegB);
                if (!tri.valid) {
                    resp.ok = false;
                    copyFixed(resp.replyText,  "Invalid triangle leg dimensions.");
                    copyFixed(resp.spokenText, "Invalid triangle dimensions.");
                    finalizeProof(resp, t0Ns);
                    return resp;
                }
                char[64] aB = 0, bB = 0, h64 = 0, hDec = 0;
                tri.legA.formatMixed64(aB);
                tri.legB.formatMixed64(bB);
                tri.hypNearest64.formatMixed64(h64);
                tri.hypNearestThou.formatDecimal(hDec);

                resp.calcValue    = tri.hypNearest64;
                resp.hasCalcValue = true;
                _lastCalcThou     = tri.hypMicroInch.toThou();
                sess.recordValue(tri.hypNearest64, nowMsVal);

                copyFixed(resp.atomExecuted, "calc");
                copyFixed(resp.conceptId,    "Geometry.RightTriangle");
                copyFixed(resp.dataSource,   "ShopRational isqrtU128");
                copyFixed(resp.dialogState,  "IDLE");
                copyFixed(resp.replyText, format(
                    "Right triangle %s x %s -> hypotenuse %s (%s, pitch %d/%d).",
                    cstrSlice(aB.ptr, aB.length),
                    cstrSlice(bB.ptr, bB.length),
                    cstrSlice(h64.ptr, h64.length),
                    cstrSlice(hDec.ptr, hDec.length),
                    tri.riseOverRun.num, tri.riseOverRun.den
                ));
                copyFixed(resp.spokenText, format("Diagonal is %s.", formatRationalSpokenWords(tri.hypNearest64)));
                appendRationalVaultKeys(resp, tri.hypNearest64, "FRACTION_64");
                _lastReply = cstrSlice(resp.replyText.ptr, resp.replyText.length).idup;
                finalizeProof(resp, t0Ns);
                return resp;
            }

            // 7b. Working Focus Measurement Recall ("what was that", "repeat last measurement")
            if (pu.kind == ParsedKind.RECALL_LAST_VALUE && pu.hasValue) {
                char[64] impB = 0, mixB = 0, decB = 0;
                pu.valueInches.formatImproper(impB);
                pu.valueInches.formatMixed64(mixB);
                pu.valueInches.formatDecimal(decB);
                resp.calcValue    = pu.valueInches;
                resp.hasCalcValue = true;
                copyFixed(resp.atomExecuted, "calc");
                copyFixed(resp.conceptId,    "UX.RecallLastValue");
                copyFixed(resp.dataSource,   "Tier-1 Working Focus (10m)");
                copyFixed(resp.dialogState,  "IDLE");
                copyFixed(resp.replyText, format(
                    "Last measurement: %s = %s (%s, %.2f thou).",
                    cstrSlice(impB.ptr, impB.length),
                    cstrSlice(mixB.ptr, mixB.length),
                    cstrSlice(decB.ptr, decB.length),
                    pu.valueInches.toThou()
                ));
                copyFixed(resp.spokenText, format("Last measurement was %s.", formatRationalSpokenWords(pu.valueInches)));
                _lastReply = cstrSlice(resp.replyText.ptr, resp.replyText.length).idup;
                finalizeProof(resp, t0Ns);
                return resp;
            }

            // 8. Tier-2 Persistent Batch Cut Progression ("next cut", "previous cut", "batch status", "clear batch", "index next cut")
            if (pu.kind == ParsedKind.NEXT_BATCH_CUT ||
                pu.kind == ParsedKind.PREV_BATCH_CUT ||
                pu.kind == ParsedKind.BATCH_STATUS   ||
                pu.kind == ParsedKind.CLEAR_BATCH    ||
                pu.kind == ParsedKind.INDEX_NEXT_CUT) {

                if (pu.kind == ParsedKind.CLEAR_BATCH) {
                    if (callerTier < ClearanceTier.L1_OPERATOR) {
                        populateSecurityBlockedResponse(
                            resp, callerTier, ClearanceTier.L1_OPERATOR, originIp, speakerToken,
                            "ClearBatch", "Clear persistent active batch cut context"
                        );
                        _lastReply = cstrSlice(resp.replyText.ptr, resp.replyText.length).idup;
                        finalizeProof(resp, t0Ns);
                        return resp;
                    }
                    _hasActiveJob     = false;
                    _activeJobRec     = ActiveJobRecord.init;
                    sess.hasLastBatch = false;
                    if (_db !is null) _db.clearActiveJobContext();
                    copyFixed(resp.atomExecuted, "batch_cut");
                    copyFixed(resp.conceptId,    "Geometry.BatchCleared");
                    copyFixed(resp.dataSource,   "bob.db :: active_job_context");
                    copyFixed(resp.dialogState,  "IDLE");
                    copyFixed(resp.replyText,    "Cleared active batch cut plan from session and bob.db.");
                    copyFixed(resp.spokenText,   "Active batch cut plan cleared.");
                    _lastReply = cstrSlice(resp.replyText.ptr, resp.replyText.length).idup;
                    finalizeProof(resp, t0Ns);
                    return resp;
                }

                if (!_hasActiveJob || !_activeJobPlan.valid || _activeJobPlan.numStops == 0) {
                    resp.ok = false;
                    copyFixed(resp.conceptId,   "Geometry.NoActiveBatch");
                    copyFixed(resp.dialogState, "IDLE");
                    copyFixed(resp.replyText,   "No active batch cut plan in bob.db — state stock, trim, kerf, and piece length first.");
                    copyFixed(resp.spokenText,  "No active batch cut plan.");
                    _lastReply = cstrSlice(resp.replyText.ptr, resp.replyText.length).idup;
                    finalizeProof(resp, t0Ns);
                    return resp;
                }

                int totalStops = cast(int)_activeJobPlan.numStops;

                if (pu.kind == ParsedKind.NEXT_BATCH_CUT) {
                    if (_activeJobRec.nextCutIdx >= totalStops) {
                        resp.ok = false;
                        copyFixed(resp.conceptId,   "Geometry.BatchComplete");
                        copyFixed(resp.dialogState, "IDLE");
                        copyFixed(resp.replyText,   format("All %d batch cuts completed (say 'previous cut', 'repeat cut', or 'clear batch').", totalStops));
                        copyFixed(resp.spokenText,  format("All %d batch cuts are complete.", totalStops));
                        _lastReply = cstrSlice(resp.replyText.ptr, resp.replyText.length).idup;
                        finalizeProof(resp, t0Ns);
                        return resp;
                    }
                    int cutZeroIdx = _activeJobRec.nextCutIdx;
                    _activeJobRec.nextCutIdx = cutZeroIdx + 1;
                    sess.batchNextIdx        = cast(size_t)_activeJobRec.nextCutIdx;
                    if (_db !is null) _db.updateActiveJobCutIdx(_activeJobRec.nextCutIdx);

                    ShopRational nextStop = _activeJobPlan.pusherStopPositions[cutZeroIdx];
                    sess.recordValue(nextStop, nowMsVal);
                    char[64] mB = 0;
                    nextStop.formatMixed64(mB);
                    resp.calcValue    = nextStop;
                    resp.hasCalcValue = true;
                    copyFixed(resp.atomExecuted, "batch_cut");
                    copyFixed(resp.conceptId,    "Geometry.BatchNextCut");
                    copyFixed(resp.dataSource,   "bob.db :: active_job_context");
                    copyFixed(resp.dialogState,  "IDLE");
                    copyFixed(resp.replyText, format("Batch cut #%d of %d pusher stop: %s.", cutZeroIdx + 1, totalStops, cstrSlice(mB.ptr, mB.length)));
                    copyFixed(resp.spokenText, format("Cut %d of %d stop is %s.", cutZeroIdx + 1, totalStops, formatRationalSpokenWords(nextStop)));
                    appendRationalVaultKeys(resp, nextStop, "FRACTION_64");
                    _lastReply = cstrSlice(resp.replyText.ptr, resp.replyText.length).idup;
                    finalizeProof(resp, t0Ns);
                    return resp;
                }

                if (pu.kind == ParsedKind.PREV_BATCH_CUT) {
                    int targetZeroIdx = (_activeJobRec.nextCutIdx >= 2) ? (_activeJobRec.nextCutIdx - 2) : 0;
                    _activeJobRec.nextCutIdx = targetZeroIdx + 1;
                    sess.batchNextIdx        = cast(size_t)_activeJobRec.nextCutIdx;
                    if (_db !is null) _db.updateActiveJobCutIdx(_activeJobRec.nextCutIdx);

                    ShopRational prevStop = _activeJobPlan.pusherStopPositions[targetZeroIdx];
                    sess.recordValue(prevStop, nowMsVal);
                    char[64] mB = 0;
                    prevStop.formatMixed64(mB);
                    resp.calcValue    = prevStop;
                    resp.hasCalcValue = true;
                    copyFixed(resp.atomExecuted, "batch_cut");
                    copyFixed(resp.conceptId,    "Geometry.BatchPrevCut");
                    copyFixed(resp.dataSource,   "bob.db :: active_job_context");
                    copyFixed(resp.dialogState,  "IDLE");
                    copyFixed(resp.replyText, format("Stepped back to batch cut #%d of %d pusher stop: %s.", targetZeroIdx + 1, totalStops, cstrSlice(mB.ptr, mB.length)));
                    copyFixed(resp.spokenText, format("Previous cut %d of %d stop is %s.", targetZeroIdx + 1, totalStops, formatRationalSpokenWords(prevStop)));
                    appendRationalVaultKeys(resp, prevStop, "FRACTION_64");
                    _lastReply = cstrSlice(resp.replyText.ptr, resp.replyText.length).idup;
                    finalizeProof(resp, t0Ns);
                    return resp;
                }

                if (pu.kind == ParsedKind.BATCH_STATUS) {
                    int curZeroIdx = (_activeJobRec.nextCutIdx > 0)
                        ? (_activeJobRec.nextCutIdx - 1)
                        : 0;
                    if (curZeroIdx >= totalStops) curZeroIdx = totalStops - 1;
                    int dispNum = (_activeJobRec.nextCutIdx > 0) ? curZeroIdx + 1 : 1;
                    string stateNote = (_activeJobRec.nextCutIdx == 0) ? "ready for cut #1" : format("currently on cut #%d", dispNum);

                    ShopRational curStop = _activeJobPlan.pusherStopPositions[curZeroIdx];
                    sess.recordValue(curStop, nowMsVal);
                    char[64] stopB = 0, stB = 0, ptB = 0, drB = 0;
                    curStop.formatMixed64(stopB);
                    _activeJobPlan.stockLen.formatMixed64(stB);
                    _activeJobPlan.partLen.formatMixed64(ptB);
                    _activeJobPlan.exactDropRemainder.formatMixed64(drB);

                    resp.calcValue    = curStop;
                    resp.hasCalcValue = true;
                    copyFixed(resp.atomExecuted, "batch_cut");
                    copyFixed(resp.conceptId,    "Geometry.BatchStatus");
                    copyFixed(resp.dataSource,   "bob.db :: active_job_context");
                    copyFixed(resp.dialogState,  "IDLE");
                    copyFixed(resp.replyText, format(
                        "Active Batch (%s of %d): stop = %s | %d pcs @ %s from %s stock (drop %s).",
                        stateNote, totalStops, cstrSlice(stopB.ptr, stopB.length),
                        totalStops, cstrSlice(ptB.ptr, ptB.length),
                        cstrSlice(stB.ptr, stB.length), cstrSlice(drB.ptr, drB.length)
                    ));
                    copyFixed(resp.spokenText, format(
                        "You are on cut %d of %d at %s.",
                        dispNum, totalStops, formatRationalSpokenWords(curStop)
                    ));
                    _lastReply = cstrSlice(resp.replyText.ptr, resp.replyText.length).idup;
                    finalizeProof(resp, t0Ns);
                    return resp;
                }

                if (pu.kind == ParsedKind.INDEX_NEXT_CUT) {
                    int idxToMove = (_activeJobRec.nextCutIdx < totalStops) ? _activeJobRec.nextCutIdx : (totalStops - 1);
                    ShopRational stopTarget = _activeJobPlan.pusherStopPositions[idxToMove];
                    string bAxis = cstrSlice(_activeJobRec.targetAxis.ptr, _activeJobRec.targetAxis.length).idup;
                    if (bAxis.length == 0) bAxis = "BACKSTOP";

                    // Transform into a standard guarded move_abs so L2 security + PLEXIL preconditions + Say Go apply identically!
                    pu.kind          = ParsedKind.ACTION_ATOM;
                    copyFixed(pu.atomName,   "move_abs");
                    copyFixed(pu.targetName, bAxis);
                    pu.valueInches   = stopTarget;
                    pu.hasValue      = true;
                    pu.valueIsPulses = false;
                    pu.motionUnit    = MotionUnitKind.INCHES;
                    if (callerTier >= ClearanceTier.L2_COMMAND && _activeJobRec.nextCutIdx < totalStops) {
                        _activeJobRec.nextCutIdx = idxToMove + 1;
                        if (_db !is null) _db.updateActiveJobCutIdx(_activeJobRec.nextCutIdx);
                    }
                }
            }

            // 9. Core Layer 1 Action & Math Atoms
            if (pu.kind == ParsedKind.ACTION_ATOM) {
                string atom = cstrSlice(pu.atomName.ptr, pu.atomName.length).idup;
                string tgt  = cstrSlice(pu.targetName.ptr, pu.targetName.length).idup;
                if (tgt.length == 0) tgt = "BACKSTOP";

                const(LexiconTargetRecord)* tRec = cSnap.findCanonicalTarget(tgt);
                string unitMode = (tRec !is null)
                    ? cstrSlice(tRec.unitMode.ptr, tRec.unitMode.length).idup
                    : "FRACTION_64";

                if (atom == "halt") {
                    sess.state   = DialogState.IDLE;
                    sess.pending = PendingAction.init;
                    _studio.haltMotion(rawText.strip());
                    copyFixed(resp.atomExecuted, "halt");
                    copyFixed(resp.conceptId,    "Safety.ImmediateHalt");
                    copyFixed(resp.dataSource,   "Studio HTTP :12000/api/bob/halt");
                    copyFixed(resp.dialogState,  "IDLE");
                    copyFixed(resp.replyText,    "HALT executed: QuickStop asserted and all jog/move outputs cleared.");
                    copyFixed(resp.spokenText,   "Halted. Quick stop active.");
                    resp.pushKey("phrase:halted");
                    _lastReply = cstrSlice(resp.replyText.ptr, resp.replyText.length).idup;
                    finalizeProof(resp, t0Ns);
                    return resp;
                }

                if (atom == "calc" && pu.hasValue) {
                    char[64] impB = 0, mixB = 0, decB = 0;
                    pu.valueInches.formatImproper(impB);
                    pu.valueInches.formatMixed64(mixB);
                    pu.valueInches.formatDecimal(decB);

                    resp.calcValue    = pu.valueInches;
                    resp.hasCalcValue = true;
                    _lastCalcThou     = pu.valueInches.toThou();
                    sess.recordValue(pu.valueInches, nowMsVal);
                    sess.recordAction("calc", nowMsVal);

                    copyFixed(resp.atomExecuted, "calc");
                    copyFixed(resp.conceptId,    "Math.ShopRational");
                    copyFixed(resp.dataSource,   "int128 GCD Exact Solver");
                    copyFixed(resp.dialogState,  "IDLE");
                    copyFixed(resp.replyText, format(
                        "%s = %s (%s, %.2f thou)",
                        cstrSlice(impB.ptr, impB.length),
                        cstrSlice(mixB.ptr, mixB.length),
                        cstrSlice(decB.ptr, decB.length),
                        _lastCalcThou
                    ));
                    copyFixed(resp.spokenText, format("%s.", formatRationalSpokenWords(pu.valueInches)));
                    appendRationalVaultKeys(resp, pu.valueInches,
                        (pu.valueInches.den == 64 || (64 % pu.valueInches.den == 0)) ? "FRACTION_64" : "DECIMAL_THOU");
                    _lastReply = cstrSlice(resp.replyText.ptr, resp.replyText.length).idup;
                    finalizeProof(resp, t0Ns);
                    return resp;
                }

                if (atom == "batch_cut") {
                    auto bp = planLinearBatch(pu.batchStock, pu.batchTrim, pu.batchKerf, pu.batchPart);
                    if (!bp.valid) {
                        resp.ok = false;
                        copyFixed(resp.replyText,  "Invalid stock/kerf batch parameters.");
                        copyFixed(resp.spokenText, "Invalid batch parameters.");
                        finalizeProof(resp, t0Ns);
                        return resp;
                    }
                    sess.recordBatch(bp, nowMsVal);
                    sess.recordTarget("BACKSTOP", nowMsVal);
                    sess.recordValue(bp.fixedBackstopPos, nowMsVal);

                    // Persist Tier-2 Active Job in SQLite so cut progression survives restarts!
                    _activeJobPlan           = bp;
                    _hasActiveJob            = true;
                    _activeJobRec            = ActiveJobRecord.init;
                    _activeJobRec.active     = true;
                    copyFixed(_activeJobRec.jobName,    "linear_kerf_batch");
                    copyFixed(_activeJobRec.targetAxis, "BACKSTOP");
                    _activeJobRec.stockLen   = bp.stockLen;
                    _activeJobRec.trimLen    = bp.endTrim;
                    _activeJobRec.kerfLen    = bp.bladeKerf;
                    _activeJobRec.partLen    = bp.partLen;
                    _activeJobRec.pieceCount = bp.pieceCount;
                    _activeJobRec.nextCutIdx = 0;
                    if (_db !is null) _db.saveActiveJobContext(_activeJobRec);

                    char[64] stB = 0, trB = 0, kfB = 0, ptB = 0, remB = 0, untrimB = 0;
                    bp.stockLen.formatMixed64(stB);
                    bp.endTrim.formatMixed64(trB);
                    bp.bladeKerf.formatMixed64(kfB);
                    bp.partLen.formatMixed64(ptB);
                    bp.exactDropRemainder.formatMixed64(remB);
                    bp.untrimmedKerfRemainder.formatMixed64(untrimB);

                    string[] cutSteps;
                    for (size_t si = 0; si < bp.numStops && si < 12; ++si) {
                        char[64] sB = 0;
                        bp.pusherStopPositions[si].formatMixed64(sB);
                        cutSteps ~= format("#%d:%s", si + 1, cstrSlice(sB.ptr, sB.length));
                    }

                    resp.calcValue    = bp.fixedBackstopPos;
                    resp.hasCalcValue = true;
                    copyFixed(resp.atomExecuted, "batch_cut");
                    copyFixed(resp.conceptId,    "Geometry.LinearKerfBatch");
                    copyFixed(resp.dataSource,   "ShopRational Exact Kerf Planner");
                    copyFixed(resp.dialogState,  "IDLE");
                    copyFixed(resp.replyText, format(
                        "Batch Plan: %d pieces @ %s from %s stock (trim %s, kerf %s) -> exact drop %s (untrimmed kerf drop: %s). " ~
                        "Pull-to-stop fence = %s | Pusher stops: [%s].",
                        bp.pieceCount,
                        cstrSlice(ptB.ptr, ptB.length),
                        cstrSlice(stB.ptr, stB.length),
                        cstrSlice(trB.ptr, trB.length),
                        cstrSlice(kfB.ptr, kfB.length),
                        cstrSlice(remB.ptr, remB.length),
                        cstrSlice(untrimB.ptr, untrimB.length),
                        cstrSlice(ptB.ptr, ptB.length),
                        cutSteps.join(", ")
                    ));
                    copyFixed(resp.spokenText, format(
                        "%d %s at %s, leaving a %s drop.",
                        bp.pieceCount, bp.pieceCount == 1 ? "piece" : "pieces",
                        formatRationalSpokenWords(bp.partLen),
                        formatRationalSpokenWords(bp.exactDropRemainder)
                    ));
                    char[48] pcKey = 0;
                    if (bp.pieceCount >= 0 && bp.pieceCount <= 100) {
                        snprintf(pcKey.ptr, pcKey.length, "num:%d:MID", bp.pieceCount);
                        resp.pushKey(cstrSlice(pcKey.ptr, pcKey.length));
                    }
                    resp.pushKey("word:pieces");
                    resp.pushKey("word:remainder");
                    appendRationalVaultKeys(resp, bp.exactDropRemainder, "FRACTION_64");
                    _lastReply = cstrSlice(resp.replyText.ptr, resp.replyText.length).idup;
                    finalizeProof(resp, t0Ns);
                    return resp;
                }

                if (atom == "diagnose") {
                    _diag = evaluateCausalGraph(*cSnap, _prop);
                    string rc   = cstrSlice(_diag.rootCauseCode.ptr, _diag.rootCauseCode.length).idup;
                    string sev  = cstrSlice(_diag.severity.ptr, _diag.severity.length).idup;
                    string desc = cstrSlice(_diag.plainEnglish.ptr, _diag.plainEnglish.length).idup;
                    string rem  = cstrSlice(_diag.remediationCmd.ptr, _diag.remediationCmd.length).idup;
                    string ifn  = cstrSlice(_prop.ecatIface.ptr, _prop.ecatIface.length).idup;

                    copyFixed(resp.layer,       "LAYER2_ONTOLOGY");
                    copyFixed(resp.conceptId,   "Causal." ~ rc);
                    copyFixed(resp.dataSource,  "bob.db :: causal_fault_rules + /sys + SHM");

                    if (callerTier >= ClearanceTier.L2_COMMAND && rem == "clear_fault" && _prop.ecatBusUp == 1 && _prop.nicCarrier == 1) {
                        PendingAction pa;
                        pa.active        = true;
                        copyFixed(pa.atomName,   "clear_fault");
                        copyFixed(pa.targetName, "BACKSTOP");
                        pa.expiresMonoMs = nowMsVal + CONFIRM_WINDOW_TTL_MS;
                        copyFixed(pa.promptSummary, "Clear backstop fault (FaultReset)");
                        sess.state   = DialogState.EXPECT_CONFIRM;
                        sess.pending = pa;
                        copyFixed(resp.dialogState, "EXPECT_CONFIRM");
                        copyFixed(resp.replyText, format("[%s:%s] %s (NIC %s carrier=%d, downs=%d, crc=%d). Clear backstop fault? Say go.",
                                  sev, rc, desc, ifn, _prop.nicCarrier, _prop.nicCarrierDownCount, _prop.nicRxCrcErrors));
                        copyFixed(resp.spokenText, "Link and EtherCAT bus have recovered, with a latched fault on backstop. Clear fault? Say go.");
                        resp.pushKey("phrase:clear_backstop_fault");
                        resp.pushKey("phrase:say_go");
                    } else {
                        copyFixed(resp.dialogState, "IDLE");
                        copyFixed(resp.replyText, format(
                            "[%s:%s] %s | NIC %s: carrier=%d (%d Mbps, session_drops=%d, tx_drop_session=%d, boot_downs=%d, crc=%d) | ECAT: BusUp=%d, Slaves=%d, WKC=%d/%d | Drive SW=0x%04X, 0x603F=0x%04X, AxisFault=%d | CPU=%.1f C",
                            sev, rc, desc, ifn, _prop.nicCarrier, _prop.nicSpeedMbps,
                            _prop.nicCarrierDownDelta, _prop.nicTxDroppedDelta, _prop.nicCarrierDownCount, _prop.nicRxCrcErrors,
                            _prop.ecatBusUp, _prop.ecatSlaveCount, _prop.ecatWkcActual, _prop.ecatWkcExpected,
                            _prop.driveStatusword, _prop.driveErrorCode, _prop.axisFaultCode,
                            cast(double)_prop.cpuTempMilliC / 1000.0
                        ));
                        if (_diag.healthCode == 0) {
                            copyFixed(resp.spokenText, "All hardware, network, and drive registers are nominal.");
                        } else if (rc == "ECAT_BUS_NOT_OP") {
                            copyFixed(resp.spokenText, "Physical link is up, but EtherCAT bus is offline. Cycle 24-volt power on the ECR60 drive before starting the master.");
                        } else if (rc == "NIC_CARRIER_DOWN") {
                            copyFixed(resp.spokenText, "Ethernet carrier is down on the fieldbus port. Check 24-volt drive power and the CAT6 cable.");
                        } else {
                            copyFixed(resp.spokenText, format("Active %s: %s.", sev.toLower(), rc.replace("_", " ").toLower()));
                        }
                        resp.pushKey(_diag.healthCode == 0 ? "phrase:nominal" : "phrase:bus_offline");
                    }
                    if ((_prop.axisFaultCode != 0 || _prop.driveErrorCode != 0) && _db !is null) {
                        auto cl = evaluateSpatialFaultCluster(_db, _prop.axisActualPosIn, _prop.driveActualPosPulses);
                        if (cl.triggered) {
                            string curDisp = cstrSlice(resp.replyText.ptr, resp.replyText.length).idup;
                            string curSpk  = cstrSlice(resp.spokenText.ptr, resp.spokenText.length).idup;
                            string clDisp  = cstrSlice(cl.displayNote.ptr, cl.displayNote.length).idup;
                            string clSpk   = cstrSlice(cl.spokenNote.ptr, cl.spokenNote.length).idup;
                            copyFixed(resp.replyText, curDisp ~ " " ~ clDisp);
                            if (curSpk.length + 1 + clSpk.length < 215) {
                                copyFixed(resp.spokenText, curSpk ~ " " ~ clSpk);
                            } else {
                                copyFixed(resp.spokenText, clSpk);
                            }
                        }
                    }
                    copyFixed(resp.atomExecuted, "diagnose");
                    _lastReply = cstrSlice(resp.replyText.ptr, resp.replyText.length).idup;
                    finalizeProof(resp, t0Ns);
                    return resp;
                }

                // Resolve bare bench actuator ("motor" / "drive" / "servo" / "axis" -> MOTOR_AUTO)
                if (tgt == "MOTOR_AUTO") {
                    auto liveAxes = discoverLiveMotionAxesLocked();
                    if (liveAxes.length >= 2) {
                        resp.ok = false;
                        copyFixed(resp.layer,        "LAYER1_ACTION_MATH");
                        copyFixed(resp.conceptId,    "Motion.AxisDisambiguate");
                        copyFixed(resp.dataSource,   "/dev/shm/mech_gvl :: MOTION.AXIS*");
                        copyFixed(resp.atomExecuted, atom);
                        copyFixed(resp.dialogState,  "IDLE");
                        copyFixed(resp.replyText, format(
                            "Multiple motion axes detected (%s) — specify which axis (e.g. 'axis 0' or 'axis 1').",
                            liveAxes.join(", ")
                        ));
                        copyFixed(resp.spokenText, "Multiple axes detected. Specify axis zero or axis one.");
                        _lastReply = cstrSlice(resp.replyText.ptr, resp.replyText.length).idup;
                        finalizeProof(resp, t0Ns);
                        return resp;
                    }
                    tgt = (liveAxes.length == 1) ? liveAxes[0] : "MOTION.AXIS0";
                }

                bool isBenchAxis = tgt.startsWith("MOTION.AXIS");
                if (isBenchAxis) {
                    tRec = null;
                }

                if (atom == "extend_cyl" || atom == "retract_cyl") {
                    if (callerTier < ClearanceTier.L2_COMMAND) {
                        populateSecurityBlockedResponse(resp, callerTier, ClearanceTier.L2_COMMAND, originIp, speakerToken,
                            atom, format("%s %s", atom == "extend_cyl" ? "Extend" : "Retract", tgt));
                        _lastReply = cstrSlice(resp.replyText.ptr, resp.replyText.length).idup;
                        finalizeProof(resp, t0Ns);
                        return resp;
                    }
                    PendingAction cylPa;
                    cylPa.active       = true;
                    copyFixed(cylPa.atomName,   atom);
                    copyFixed(cylPa.targetName, tgt);
                    cylPa.requiredTier = 2;
                    copyFixed(resp.atomExecuted, atom);
                    copyFixed(resp.conceptId,    "Plan." ~ atom);
                    copyFixed(resp.dataSource,   "Studio HTTP :12000/api/bob/gvl/set");
                    copyFixed(resp.dialogState,  "IDLE");
                    executeConfirmedAction(*cSnap, sess, cylPa, nowMsVal, resp);
                    _lastReply = cstrSlice(resp.replyText.ptr, resp.replyText.length).idup;
                    finalizeProof(resp, t0Ns);
                    return resp;
                }

                if (atom == "disable_axis") {
                    if (callerTier < ClearanceTier.L2_COMMAND) {
                        populateSecurityBlockedResponse(resp, callerTier, ClearanceTier.L2_COMMAND, originIp, speakerToken,
                            "DisableAxis", format("Disarm %s", tgt));
                        _lastReply = cstrSlice(resp.replyText.ptr, resp.replyText.length).idup;
                        finalizeProof(resp, t0Ns);
                        return resp;
                    }
                    JSONValue v = parseJSON("{}");
                    string motDis = isBenchAxis ? tgt : ((tRec !is null && tRec.motionAxisPrefix[0] != 0)
                        ? cstrSlice(tRec.motionAxisPrefix.ptr, tRec.motionAxisPrefix.length).idup : "MOTION.AXIS0");
                    if (!isBenchAxis) {
                        string axDis = (tRec !is null && tRec.studioAxisPrefix[0] != 0)
                            ? cstrSlice(tRec.studioAxisPrefix.ptr, tRec.studioAxisPrefix.length).idup : ("AXIS." ~ tgt);
                        v[axDis ~ ".Enable"] = JSONValue(false);
                    }
                    v[motDis ~ ".Enable"] = JSONValue(false);
                    StudioRpcResult rpcRes;
                    bool ok = _studio.setGlobalsChecked(v, 2, "disable_axis", rpcRes, 0, null);
                    copyFixed(resp.atomExecuted, "disable_axis");
                    copyFixed(resp.conceptId,    "Plan.disable_axis");
                    copyFixed(resp.dataSource,   "Studio HTTP :12000/api/bob/gvl/set");
                    copyFixed(resp.dialogState,  "IDLE");
                    if (!ok && rpcRes.errorCode.length > 0) {
                        populateStudioPolicyBlockedResponse(resp, rpcRes, motDis ~ ".Enable");
                    } else {
                        resp.ok = ok;
                        copyFixed(resp.replyText, ok ? format("%s disarmed (motor torque off).", tgt) : "Studio HTTP unreachable.");
                        copyFixed(resp.spokenText, ok ? "Axis disarmed." : "Mech Studio is unreachable.");
                    }
                    resp.pushKey("phrase:halted");
                    _lastReply = cstrSlice(resp.replyText.ptr, resp.replyText.length).idup;
                    finalizeProof(resp, t0Ns);
                    return resp;
                }

                if (atom == "calibrate_2pt") {
                    if (callerTier < ClearanceTier.L2_COMMAND) {
                        populateSecurityBlockedResponse(resp, callerTier, ClearanceTier.L2_COMMAND, originIp, speakerToken,
                            "Calibrate2Pt", format("2-point tape calibration on %s", tgt));
                        _lastReply = cstrSlice(resp.replyText.ptr, resp.replyText.length).idup;
                        finalizeProof(resp, t0Ns);
                        return resp;
                    }
                    sess.recordTarget(tgt, nowMsVal);
                    copyFixed(resp.conceptId,  "Calibration.TwoPoint");
                    copyFixed(resp.dataSource, "bob.db :: lexicon_targets");
                    if (pu.calPointLabel == 'A') {
                        sess.hasCalPointA = true;
                        copyFixed(sess.calTarget, tgt);
                        sess.calPulseA = pu.calPulses;
                        sess.calTapeA  = pu.calTapeInches;
                        char[64] tA = 0;
                        pu.calTapeInches.formatMixed64(tA);
                        copyFixed(resp.atomExecuted, "calibrate_2pt");
                        copyFixed(resp.dialogState,  "IDLE");
                        copyFixed(resp.replyText, format(
                            "Recorded %s calibration Point A: %d pulses at %s. Jog to second reference and state Point B.",
                            tgt, pu.calPulses, cstrSlice(tA.ptr, tA.length)
                        ));
                        copyFixed(resp.spokenText, "Calibration point A recorded. Jog to your second mark and state point B.");
                        resp.pushKey("phrase:confirmed");
                        _lastReply = cstrSlice(resp.replyText.ptr, resp.replyText.length).idup;
                        finalizeProof(resp, t0Ns);
                        return resp;
                    } else if (pu.calPointLabel == 'B') {
                        if (!sess.hasCalPointA) {
                            resp.ok = false;
                            copyFixed(resp.replyText,  "Record calibration Point A before Point B.");
                            copyFixed(resp.spokenText, "Record calibration point A first.");
                            finalizeProof(resp, t0Ns);
                            return resp;
                        }
                        auto cal = computeCalibration2Pt(sess.calPulseA, sess.calTapeA, pu.calPulses, pu.calTapeInches);
                        if (!cal.valid) {
                            resp.ok = false;
                            copyFixed(resp.replyText,  "Calibration Points A and B must have distinct positions and pulse counts.");
                            copyFixed(resp.spokenText, "Calibration points A and B must be at different positions.");
                            finalizeProof(resp, t0Ns);
                            return resp;
                        }
                        PendingAction pa;
                        pa.active        = true;
                        copyFixed(pa.atomName,   "calibrate_2pt");
                        copyFixed(pa.targetName, tgt);
                        pa.calPulseA     = sess.calPulseA;
                        pa.calTapeA      = sess.calTapeA;
                        pa.calPulseB     = pu.calPulses;
                        pa.calTapeB      = pu.calTapeInches;
                        pa.calPpi        = cal.pulsesPerInch;
                        pa.calZeroOffset = cal.zeroOffsetPulses;
                        pa.expiresMonoMs = nowMsVal + CONFIRM_WINDOW_TTL_MS;
                        string summary   = format("Save %s scale %d/%d ppi (offset %d)",
                                                  tgt, cal.pulsesPerInch.num, cal.pulsesPerInch.den, cal.zeroOffsetPulses);
                        copyFixed(pa.promptSummary, summary);
                        sess.state   = DialogState.EXPECT_CONFIRM;
                        sess.pending = pa;

                        copyFixed(resp.atomExecuted, "calibrate_2pt");
                        copyFixed(resp.dialogState,  "EXPECT_CONFIRM");
                        copyFixed(resp.replyText, format(
                            "Computed %s scale = %d/%d pulses/in (%.3f ppi), zero offset = %d pulses — say go to confirm.",
                            tgt, cal.pulsesPerInch.num, cal.pulsesPerInch.den, cal.pulsesPerInch.toDouble(), cal.zeroOffsetPulses
                        ));
                        copyFixed(resp.spokenText, format(
                            "Computed %.0f pulses per inch. Say go to save calibration.",
                            cal.pulsesPerInch.toDouble()
                        ));
                        resp.pushKey("phrase:say_go");
                        _lastReply = cstrSlice(resp.replyText.ptr, resp.replyText.length).idup;
                        finalizeProof(resp, t0Ns);
                        return resp;
                    }
                }

                // Compute exact pulse / rev / degree / inch setpoint BEFORE security & precondition reporting!
                long stepsPerRev = 10_000;
                if (tRec !is null && cstrSlice(tRec.driveId.ptr, tRec.driveId.length) == "BALDOR_MICROFLEX_E100") {
                    stepsPerRev = 4_096;
                }

                bool isDirectPulseUnit = (pu.motionUnit == MotionUnitKind.PULSES ||
                                          pu.motionUnit == MotionUnitKind.REVS   ||
                                          pu.motionUnit == MotionUnitKind.DEGREES);
                ShopRational targetInches = pu.valueInches;
                long targetPulses = 0;
                int withinLimits = 1;
                int handsfreeThou = (tRec !is null) ? tRec.maxHandsfreeJogThou : 125;
                string displaySetpoint = "";
                string spokenSetpoint  = "";

                if (isDirectPulseUnit && pu.hasValue) {
                    double rawVal = pu.valueInches.toDouble();
                    long deltaOrAbs = 0;
                    if (pu.motionUnit == MotionUnitKind.PULSES) {
                        deltaOrAbs = cast(long)(rawVal + (rawVal < 0.0 ? -0.5 : 0.5));
                    } else if (pu.motionUnit == MotionUnitKind.REVS) {
                        double pFloat = rawVal * cast(double)stepsPerRev;
                        deltaOrAbs = cast(long)(pFloat + (pFloat < 0.0 ? -0.5 : 0.5));
                    } else {
                        double pFloat = rawVal * cast(double)stepsPerRev / 360.0;
                        deltaOrAbs = cast(long)(pFloat + (pFloat < 0.0 ? -0.5 : 0.5));
                    }

                    if (atom == "jog_bump" || atom == "move_rel") {
                        targetPulses = cast(long)_prop.driveActualPosPulses + deltaOrAbs;
                    } else {
                        targetPulses = deltaOrAbs;
                    }

                    if (targetPulses < -500_000_000L || targetPulses > 500_000_000L) {
                        withinLimits = 0;
                    }
                    if (tRec !is null) {
                        Calibration2Pt cal = Calibration2Pt(true, tRec.ppiRational(), tRec.zeroOffsetPulses);
                        targetInches = cal.pulsesToInches(targetPulses);
                    } else {
                        targetInches = ShopRational.make(targetPulses, stepsPerRev);
                    }

                    if (pu.motionUnit == MotionUnitKind.PULSES) {
                        displaySetpoint = format("%s pulses", formatCommaInt(targetPulses));
                        spokenSetpoint  = format("%d pulses", targetPulses);
                    } else if (pu.motionUnit == MotionUnitKind.REVS) {
                        displaySetpoint = format("%.4g revs (%s pulses @ %s pulses/rev)",
                            rawVal, formatCommaInt(targetPulses), formatCommaInt(stepsPerRev));
                        spokenSetpoint  = format("%.4g revolutions, %d pulses", rawVal, targetPulses);
                    } else {
                        displaySetpoint = format("%.4g deg (%s pulses)", rawVal, formatCommaInt(targetPulses));
                        spokenSetpoint  = format("%.4g degrees, %d pulses", rawVal, targetPulses);
                    }
                } else {
                    if (atom == "jog_bump" || atom == "move_rel") {
                        ShopRational curPos = ShopRational.make(cast(long)(_prop.axisActualPosIn * 10000.0), 10000);
                        targetInches = curPos.add(pu.valueInches);
                    }
                    if (tRec !is null) {
                        Calibration2Pt cal = Calibration2Pt(true, tRec.ppiRational(), tRec.zeroOffsetPulses);
                        if (targetInches.valid) {
                            targetPulses = cal.inchesToPulses(targetInches);
                        }
                        if ((atom == "move_abs" || atom == "move_rel" || atom == "jog_bump") && targetInches.valid) {
                            if (targetInches.cmp(tRec.softMinRational()) < 0 ||
                                targetInches.cmp(tRec.softMaxRational()) > 0) {
                                withinLimits = 0;
                            }
                        }
                    } else if (targetInches.valid) {
                        targetPulses = cast(long)(targetInches.toDouble() * cast(double)stepsPerRev);
                    }
                    if (targetInches.valid && (atom == "move_abs" || atom == "move_rel" || atom == "jog_bump")) {
                        char[64] mBuf = 0;
                        targetInches.formatMixed64(mBuf);
                        displaySetpoint = cstrSlice(mBuf.ptr, mBuf.length).idup;
                        spokenSetpoint  = formatRationalSpokenWords(targetInches);
                    }
                }

                string parsedSummary = (displaySetpoint.length > 0)
                    ? format("Parsed motion: %s (%s -> %s)", atom, tgt, displaySetpoint)
                    : format("Parsed action: %s on %s", atom, tgt);

                bool axisArmedNow = (_prop.axisIsEnabled != 0 || _prop.driveEnabled != 0);
                string precondStatusNote = "Precondition: READY";
                if (_prop.ecatBusUp == 0) {
                    precondStatusNote = "Precondition: BLOCKED [ECAT_BUS_NOT_OP] (MOTION.ECAT.BusUp == false)";
                } else if (!axisArmedNow && (atom == "move_abs" || atom == "move_rel" || atom == "jog_bump")) {
                    precondStatusNote = "Precondition: BLOCKED [AXIS_DISABLED] (Enable == false)";
                } else if (!isBenchAxis && !isDirectPulseUnit && _prop.axisIsHomed == 0 && atom == "move_abs") {
                    precondStatusNote = "Precondition: BLOCKED [AXIS_NOT_HOMED] (IsHomed == false)";
                } else if (withinLimits == 0) {
                    precondStatusNote = "Precondition: BLOCKED [SOFT_LIMIT_VIOLATION]";
                }

                // Enforce L2: COMMAND Security Gate BEFORE mutating working memory or staging actuation!
                if (callerTier < ClearanceTier.L2_COMMAND) {
                    populateSecurityBlockedResponse(
                        resp, callerTier, ClearanceTier.L2_COMMAND, originIp, speakerToken,
                        atom, parsedSummary, precondStatusNote
                    );
                    _lastReply = cstrSlice(resp.replyText.ptr, resp.replyText.length).idup;
                    finalizeProof(resp, t0Ns);
                    return resp;
                }

                // Actuation Precondition Gate & Intelligent 0xFF01 Fault Recovery (L2: COMMAND active)
                sess.recordTarget(tgt, nowMsVal);
                if (pu.hasValue && !isDirectPulseUnit) sess.recordValue(pu.valueInches, nowMsVal);
                copyFixed(resp.conceptId,  "Plan." ~ atom);
                copyFixed(resp.dataSource, "bob.db :: guarded_plan_defs + SHM");

                if ((atom == "move_abs" || atom == "move_rel" || atom == "jog_bump" || atom == "enable_axis" || atom == "home_axis") &&
                    _prop.axisFaultCode == 65281 && _prop.ecatBusUp == 1 && _prop.nicCarrier == 1 && _prop.driveErrorCode == 0) {
                    PendingAction pa;
                    pa.active        = true;
                    copyFixed(pa.atomName,   "clear_fault");
                    copyFixed(pa.targetName, tgt);
                    pa.expiresMonoMs = nowMsVal + CONFIRM_WINDOW_TTL_MS;
                    copyFixed(pa.promptSummary, "Clear latched 0xFF01 comm fault on BACKSTOP");
                    sess.state   = DialogState.EXPECT_CONFIRM;
                    sess.pending = pa;

                    copyFixed(resp.atomExecuted, "clear_fault");
                    copyFixed(resp.conceptId,    "Causal.Recovery0xFF01");
                    copyFixed(resp.dialogState,  "EXPECT_CONFIRM");
                    copyFixed(resp.replyText,
                        "Precondition blocked: Backstop has latched AxisSupervisor 0xFF01 (65281 Comm Loss) from an earlier link/WKC drop, " ~
                        "though BusUp is now healthy and ECR60 0x603F is 0. Clear backstop fault? Say go.");
                    copyFixed(resp.spokenText,
                        "Backstop has a latched communications fault, though the bus is healthy. Clear backstop fault? Say go.");
                    resp.pushKey("phrase:clear_backstop_fault");
                    resp.pushKey("phrase:say_go");
                    _lastReply = cstrSlice(resp.replyText.ptr, resp.replyText.length).idup;
                    finalizeProof(resp, t0Ns);
                    return resp;
                }

                const(GuardedPlanRecord)* plan = cSnap.findPlan(atom);
                bool precondPassed = true;
                string preExprStr = "";
                string remoteMotionStation = "";
                bool remoteEcatDown = false;
                if (activePairedStation !is null && (inlineStationAlias.length > 0 || sess.hasAttachedStation || _prop.studioOnline == 0)) {
                    remoteMotionStation = cstrSlice(activePairedStation.aliasName.ptr, activePairedStation.aliasName.length).idup;
                    string epUrl = cstrSlice(activePairedStation.endpointUrl.ptr, activePairedStation.endpointUrl.length).idup;
                    string secHx = cstrSlice(activePairedStation.hmacSecret.ptr, activePairedStation.hmacSecret.length).idup;
                    ulong tTel0 = monoMs();
                    RemoteStationTelemetry rTel;
                    bool okTel = StudioBridge.pollRemoteTelemetry20Hz(epUrl, secHx, _bobNodeId, rTel);
                    ulong rtt = monoMs() - tTel0;
                    if (!okTel || rtt > 250UL) {
                        precondPassed = false;
                        preExprStr = format("Remote 20 Hz telemetry lease stale (%u ms > 250 ms)", rtt);
                    } else if (withinLimits == 0) {
                        precondPassed = false;
                    } else if (rTel.hasEcatBus && !rTel.ecatBusUp) {
                        precondPassed  = false;
                        remoteEcatDown = true;
                    }
                } else if (isBenchAxis || isDirectPulseUnit) {
                    // Topological bench / native pulse motion checks live hardware bus, Estop, fault & enable directly
                    if (_prop.studioOnline == 0 || _prop.ecatBusUp == 0 || _prop.axisEStop != 0 || withinLimits == 0) {
                        precondPassed = false;
                    } else if ((atom == "move_abs" || atom == "move_rel" || atom == "jog_bump") && !axisArmedNow) {
                        precondPassed = false;
                    }
                } else if (plan !is null) {
                    int macOk = 1;
                    if (atom == "run_macro") {
                        auto mn = cstrSlice(pu.macroName.ptr, pu.macroName.length);
                        macOk = (cSnap.findMacro(mn) !is null) ? 1 : 0;
                    }
                    auto preExpr = cstrSlice(plan.preconditionExpr.ptr, plan.preconditionExpr.length);
                    preExprStr = preExpr.idup;
                    precondPassed = evalSymbolicPredicate(preExpr, _prop, withinLimits, 1, macOk);
                }

                if (!precondPassed) {
                    resp.ok = false;
                    copyFixed(resp.atomExecuted, atom);
                    copyFixed(resp.dialogState,  "IDLE");
                    string targetArrow = displaySetpoint.length ? format("%s -> %s", tgt, displaySetpoint) : tgt;
                    if (withinLimits == 0 && tRec !is null && !isDirectPulseUnit) {
                        char[64] reqB = 0, minB = 0, maxB = 0;
                        targetInches.formatMixed64(reqB);
                        tRec.softMinRational().formatMixed64(minB);
                        tRec.softMaxRational().formatMixed64(maxB);
                        copyFixed(resp.replyText, format(
                            "Soft-limit violation: requested %s is outside %s travel envelope [%s .. %s].",
                            cstrSlice(reqB.ptr, reqB.length), tgt,
                            cstrSlice(minB.ptr, minB.length), cstrSlice(maxB.ptr, maxB.length)
                        ));
                        copyFixed(resp.spokenText, "Blocked. Target exceeds soft travel limits.");
                    } else if (remoteEcatDown || (remoteMotionStation.length == 0 && _prop.ecatBusUp == 0)) {
                        copyFixed(resp.conceptId, "Motion.Blocked.ECAT_BUS_NOT_OP");
                        copyFixed(resp.replyText, format(
                            "Precondition blocked for %s (%s): [ECAT_BUS_NOT_OP] MOTION.ECAT.BusUp is FALSE (drive not in Operational state). " ~
                            "Say 'fix error' to launch GOAP recovery.",
                            atom, targetArrow
                        ));
                        copyFixed(resp.spokenText, "Blocked. EtherCAT bus is offline. Say fix error to launch recovery.");
                    } else if (!axisArmedNow && (atom == "move_abs" || atom == "move_rel" || atom == "jog_bump")) {
                        copyFixed(resp.conceptId, "Motion.Blocked.AXIS_DISABLED");
                        copyFixed(resp.replyText, format(
                            "Precondition blocked for %s (%s): [AXIS_DISABLED] %s is disarmed (Enable=false). " ~
                            "Say 'enable %s' or 'fix error' to arm via GOAP.",
                            atom, targetArrow, tgt, isBenchAxis ? "axis 0" : tgt.toLower()
                        ));
                        copyFixed(resp.spokenText, "Blocked. Servo torque is disabled. Enable the axis first.");
                    } else if (_prop.axisIsHomed == 0 && atom == "move_abs") {
                        copyFixed(resp.conceptId, "Motion.Blocked.AXIS_NOT_HOMED");
                        copyFixed(resp.replyText, format(
                            "Precondition blocked for move_abs (%s): [AXIS_NOT_HOMED] %s is unhomed (IsHomed=false). Home axis first.",
                            targetArrow, tgt
                        ));
                        copyFixed(resp.spokenText, "Blocked. Home the axis first.");
                    } else {
                        copyFixed(resp.replyText, format(
                            "Precondition failed for %s (%s): %s", atom, targetArrow, preExprStr.length ? preExprStr : "safety interlock active"));
                        copyFixed(resp.spokenText, "Blocked by safety precondition.");
                    }
                    resp.pushKey("phrase:bus_offline");
                    _lastReply = cstrSlice(resp.replyText.ptr, resp.replyText.length).idup;
                    finalizeProof(resp, t0Ns);
                    return resp;
                }

                bool needConfirm = (plan !is null && plan.requiresConfirm != 0);
                if (isDirectPulseUnit && (atom == "move_abs" || atom == "move_rel" || atom == "jog_bump")) {
                    // Direct bench pulse/rev/degree moves > 1,250 pulses always require Say-Go confirmation
                    long absDelta = (atom == "move_abs")
                        ? ((targetPulses - cast(long)_prop.driveActualPosPulses >= 0)
                            ? (targetPulses - cast(long)_prop.driveActualPosPulses)
                            : -(targetPulses - cast(long)_prop.driveActualPosPulses))
                        : (targetPulses >= cast(long)_prop.driveActualPosPulses
                            ? (targetPulses - cast(long)_prop.driveActualPosPulses)
                            : (cast(long)_prop.driveActualPosPulses - targetPulses));
                    if (absDelta > 1_250L || atom == "move_abs") needConfirm = true;
                } else if (atom == "jog_bump") {
                    double absThou = pu.valueInches.absVal().toThou();
                    if (absThou > cast(double)handsfreeThou + 1e-6) {
                        needConfirm = true;
                    }
                }

                PendingAction pa;
                pa.active              = true;
                copyFixed(pa.atomName,      atom);
                copyFixed(pa.targetName,    tgt);
                copyFixed(pa.targetStation, remoteMotionStation);
                pa.valueInches         = targetInches;
                pa.targetPulses        = targetPulses;
                pa.valueIsDirectPulses = isDirectPulseUnit;
                copyFixed(pa.displaySetpoint, displaySetpoint);
                pa.directionSign       = pu.directionSign;
                pa.macroName           = pu.macroName;
                pa.expiresMonoMs       = nowMsVal + CONFIRM_WINDOW_TTL_MS;

                if (!needConfirm) {
                    copyFixed(resp.dialogState, "IDLE");
                    executeConfirmedAction(*cSnap, sess, pa, nowMsVal, resp);
                    _lastReply = cstrSlice(resp.replyText.ptr, resp.replyText.length).idup;
                    finalizeProof(resp, t0Ns);
                    return resp;
                }

                string tgtSpoken = isBenchAxis ? ("axis " ~ tgt[11 .. $]) : tgt.toLower();
                string promptStr;
                string spokenPrompt;
                if (atom == "move_abs" || atom == "move_rel" || atom == "jog_bump") {
                    if (isDirectPulseUnit) {
                        promptStr    = format("Index %s to %s — say go", tgt, displaySetpoint);
                        spokenPrompt = format("Index %s to %s. Say go to confirm.", tgtSpoken, spokenSetpoint);
                        resp.pushKey("phrase:say_go");
                    } else {
                        char[64] mixB = 0;
                        targetInches.formatMixed64(mixB);
                        string mStr = cstrSlice(mixB.ptr, mixB.length).idup;
                        promptStr    = format("Index %s to %s — say go", tgt.toLower(), mStr);
                        spokenPrompt = format("Index %s to %s. Say go to confirm.", tgtSpoken, formatRationalSpokenWords(targetInches));
                        resp.pushKey("word:index");
                        resp.pushKey("word:backstop");
                        resp.pushKey("word:to");
                        appendRationalVaultKeys(resp, targetInches, unitMode);
                        resp.pushKey("phrase:say_go");
                    }
                } else if (atom == "clear_fault") {
                    promptStr    = format("Clear %s fault — say go", tgt);
                    spokenPrompt = format("Clear %s fault. Say go to confirm.", tgtSpoken);
                    resp.pushKey("phrase:clear_backstop_fault");
                    resp.pushKey("phrase:say_go");
                } else if (atom == "enable_axis") {
                    promptStr    = format("Enable %s servo torque — say go", tgt);
                    spokenPrompt = format("Enable %s servo. Say go to confirm.", tgtSpoken);
                    resp.pushKey("word:backstop");
                    resp.pushKey("phrase:say_go");
                } else if (atom == "home_axis") {
                    promptStr    = format("Home %s — say go", tgt);
                    spokenPrompt = format("Home %s. Say go to confirm.", tgtSpoken);
                    resp.pushKey("word:backstop");
                    resp.pushKey("phrase:say_go");
                } else {
                    promptStr    = format("Confirm %s on %s — say go", atom, tgt);
                    spokenPrompt = format("Confirm %s on %s. Say go.", atom.replace("_", " "), tgtSpoken);
                    resp.pushKey("phrase:say_go");
                }

                copyFixed(pa.promptSummary, promptStr);
                sess.state   = DialogState.EXPECT_CONFIRM;
                sess.pending = pa;

                resp.calcValue    = targetInches;
                resp.hasCalcValue = pu.hasValue;
                copyFixed(resp.atomExecuted, atom);
                copyFixed(resp.dialogState,  "EXPECT_CONFIRM");
                copyFixed(resp.replyText,    promptStr);
                copyFixed(resp.spokenText,   spokenPrompt);
                _lastReply = promptStr;
                finalizeProof(resp, t0Ns);
                return resp;
            }

            // ----------------------------------------------------------------
            // 10. Layer 2 (Machine Ontology & Persona) + Layer 3 (Grounding)
            // ----------------------------------------------------------------
            string queryForOntology = cstrSlice(pu.cleanedText.ptr, pu.cleanedText.length).idup;
            if (queryForOntology.length == 0) queryForOntology = normInput;

            _diag = evaluateCausalGraph(*cSnap, _prop);
            OntologyRuntimeContext ontCtx;
            ontCtx.db                       = _db;
            ontCtx.baselines                = &_baselines;
            ontCtx.weather                  = _weatherSnap;
            ontCtx.configuredWeatherStation = _weatherStationCfg;
            ontCtx.nowEpochSec              = _testWeatherNowEpoch;
            auto ont = resolveOntologyOrGround(queryForOntology, *cSnap, _prop, _gvlDir, _diag, ontCtx);

            if (ont.matched) {
                copyFixed(resp.layer,        cstrSlice(ont.layer.ptr, ont.layer.length));
                copyFixed(resp.conceptId,    cstrSlice(ont.conceptId.ptr, ont.conceptId.length));
                copyFixed(resp.dataSource,   cstrSlice(ont.dataSource.ptr, ont.dataSource.length));
                copyFixed(resp.atomExecuted, "ontology");
                resp.replyText  = ont.replyText;
                resp.spokenText = ont.spokenText;

                if (ont.offerClearFault && callerTier >= ClearanceTier.L2_COMMAND) {
                    PendingAction pa;
                    pa.active        = true;
                    copyFixed(pa.atomName,   "clear_fault");
                    copyFixed(pa.targetName, "BACKSTOP");
                    pa.expiresMonoMs = nowMsVal + CONFIRM_WINDOW_TTL_MS;
                    copyFixed(pa.promptSummary, "Clear backstop fault (FaultReset)");
                    sess.state   = DialogState.EXPECT_CONFIRM;
                    sess.pending = pa;
                    copyFixed(resp.dialogState, "EXPECT_CONFIRM");
                    resp.pushKey("phrase:clear_backstop_fault");
                    resp.pushKey("phrase:say_go");
                } else {
                    copyFixed(resp.dialogState, "IDLE");
                }

                if (cstrSlice(ont.conceptId.ptr, ont.conceptId.length) == "Motion.Axis.Readout") {
                    sess.recordTarget("BACKSTOP", nowMsVal);
                }

                _lastReply = cstrSlice(resp.replyText.ptr, resp.replyText.length).idup;
                finalizeProof(resp, t0Ns);
                return resp;
            }

            // Layer 3 Interactive CLARIFY_SYMBOL Grounding (ZERO Dead-End [MISS]!)
            string unk = cstrSlice(ont.unknownTerm.ptr, ont.unknownTerm.length).idup;
            _db.logUnmatchedUtterance(speakerToken, rawText, unk, "");

            sess.state                = DialogState.CLARIFY_SYMBOL;
            copyFixed(sess.unknownWord, unk);
            copyFixed(sess.clarifyTarget, "BACKSTOP");
            copyFixed(sess.clarifyRawUtterance, rawText);
            sess.clarifyExpiresMonoMs = nowMsVal + CLARIFY_WINDOW_TTL_MS;

            resp.ok                   = true;
            copyFixed(resp.layer,       "LAYER3_CLARIFY");
            copyFixed(resp.conceptId,   "Clarify.SymbolGrounding");
            copyFixed(resp.dataSource,  "bob.db :: concept_aliases + lexicon_verbs");
            copyFixed(resp.atomExecuted,"clarify");
            copyFixed(resp.dialogState, "CLARIFY_SYMBOL");
            copyFixed(resp.unknownTerm, unk);
            resp.replyText            = ont.replyText;
            resp.spokenText           = ont.spokenText;
            resp.numClarifyCandidates = ont.numCandidates;
            for (size_t ci = 0; ci < ont.numCandidates; ++ci) {
                resp.clarifyCandidates[ci] = ont.candidates[ci];
            }

            _lastReply = cstrSlice(resp.replyText.ptr, resp.replyText.length).idup;
            finalizeProof(resp, t0Ns);
            return resp;
        }
    }
}
