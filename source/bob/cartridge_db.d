module bob.cartridge_db;

// ============================================================================
// Mech-Bob v0.2.0 — SQLite WAL Deep Hardware Cartridge Loader, Migrator & Mutator
//   - Hydrates & auto-migrates v0.1.0 -> v0.2.0 live bob.db while preserving
//     user calibrations, learned verbs, concept aliases, and macros.
//   - Exposes drive_registers, drive_fault_codes, drive_wiring,
//     commissioning_checklists, and concept_aliases in @nogc CartridgeSnapshot.
// ============================================================================

import etc.c.sqlite3;
import core.sync.mutex : Mutex;
import core.stdc.string : strlen, memcpy;
import std.conv : to;
import std.datetime : Clock;
import std.file : exists, copy, mkdirRecurse, readText, remove;
import std.format : format;
import std.path : dirName;
import std.string : strip, toLower, toUpper, split, join, replace, indexOf, fromStringz, toStringz;
import std.json;

import bob.abi : copyFixed, cstrSlice, eqIgnoreCase;
import bob.behavior_tree : BehaviorTreeProgram, FlatBTNode, MAX_BT_NODES, MAX_BT_ARGS,
    buildFactorySafeClampIndexTree, buildFactoryClampSelectorCheckTree;
import bob.metaphone : doubleMetaphone, MetaphoneKey;
import bob.rational : ShopRational;

struct DriveProfileRecord {
    char[32]  driveId = 0;
    char[48]  vendorName = 0;
    char[64]  modelName = 0;
    char[48]  protocol = 0;
    char[16]  vendorHex = 0;
    char[16]  productHex = 0;
    int       cia402 = 1;
    char[128] peakCurrentObj = 0;
    char[128] stepsPerRevObj = 0;
    char[160] controlwordObj = 0;
    char[220] statuswordObj = 0;
    char[64]  errorCodeObj = 0;
    char[256] rxpdoAlignmentRule = 0;
    char[256] powerCycleLatchRule = 0;
    char[256] nicTuningRule = 0;
    char[256] commissioningNotes = 0;
}

struct DriveRegisterRecord {
    char[32]  driveId = 0;
    char[12]  indexHex = 0;
    char[12]  subindexHex = 0;
    char[64]  name = 0;
    char[24]  dataType = 0;
    char[24]  access = 0;
    char[24]  units = 0;
    char[32]  defaultVal = 0;
    char[320] notes = 0;
}

struct DriveFaultRecord {
    char[32]  driveId = 0;
    int       errorCodeInt = 0;
    char[12]  codeHex = 0;
    char[24]  domain = 0; // ECAT_AL | CIA402_0x603F | STUDIO_SUPV | CIA402_SW
    char[40]  shortName = 0;
    char[12]  severity = 0;
    char[280] physicalCause = 0;
    char[340] fixSteps = 0;
    int       requiresRepower = 0;
}

struct DriveWiringRecord {
    char[32]  driveId = 0;
    char[32]  subsystem = 0;
    char[64]  connector = 0;
    char[320] pinoutSummary = 0;
    char[320] shieldNotes = 0;
}

struct CommissioningStepRecord {
    char[32]  driveId = 0;
    int       stepNum = 0;
    char[32]  phase = 0;
    char[280] instruction = 0;
    char[128] verifyTagOrCmd = 0;
}

struct ConceptAliasRecord {
    char[48] aliasTerm = 0;
    char[48] conceptId = 0;
    char[8]  metaphonePri = 0;
    char[8]  metaphoneSec = 0;
}

struct CausalRuleRecord {
    char[40]  ruleId = 0;
    int       priority = 100;
    char[12]  severity = 0;
    char[160] symptomExpr = 0;
    char[40]  rootCauseCode = 0;
    char[128] upstreamCheck = 0;
    char[160] suppressedCsv = 0;
    char[280] diagnosis = 0;
    char[160] remediationCmd = 0;
}

struct GuardedPlanRecord {
    char[24]  atomName = 0;
    char[20]  category = 0;
    int       requiresConfirm = 0;
    int       confirmWindowMs = 5000;
    char[180] preconditionExpr = 0;
    char[128] invariantExpr = 0;
    char[320] httpActionTemplate = 0;
    char[128] postconditionExpr = 0;
    int       timeoutMs = 3000;
    char[180] description = 0;
}

struct LexiconTargetRecord {
    char[24]     targetId = 0;
    char[24]     canonicalName = 0;
    char[32]     spokenAlias = 0;
    char[8]      metaphonePri = 0;
    char[8]      metaphoneSec = 0;
    char[32]     studioAxisPrefix = 0;
    char[32]     motionAxisPrefix = 0;
    char[32]     driveId = 0;
    char[16]     unitMode = 0;
    long         ppiNum = 10000;
    long         ppiDen = 1;
    long         zeroOffsetPulses = 0;
    long         softMinNum = 0;
    long         softMinDen = 1;
    long         softMaxNum = 144;
    long         softMaxDen = 1;
    int          maxHandsfreeJogThou = 125;
    char[32]     calibratedAtUtc = 0;

    ShopRational ppiRational() const @nogc nothrow pure {
        return ShopRational.make(ppiNum, ppiDen);
    }
    ShopRational softMinRational() const @nogc nothrow pure {
        return ShopRational.make(softMinNum, softMinDen);
    }
    ShopRational softMaxRational() const @nogc nothrow pure {
        return ShopRational.make(softMaxNum, softMaxDen);
    }
}

struct LexiconVerbRecord {
    char[32] phrase = 0;
    char[24] atomName = 0;
    int      directionSign = 0;
    char[8]  metaphonePri = 0;
    char[8]  metaphoneSec = 0;
    int      learnedUser = 0;
}

struct MacroStepSpec {
    int      stepOrder = 0;
    char[24] atomName = 0;
    char[24] targetName = 0;
    long     valNum = 0;
    long     valDen = 1;
}

struct MacroRecord {
    char[32]          macroName = 0;
    char[128]         description = 0;
    MacroStepSpec[16] steps;
    size_t            numSteps = 0;
}

struct PersonaNuggetRecord {
    int       id = 0;
    char[256] triggerPatterns = 0; // Pipe-delimited lowercased patterns
    char[240] spokenNominal = 0;
    char[240] displayNote = 0;
    int       appendFaultTail = 0;
    char[40]  sourceTag = 0;
    int       isUserDefined = 0;
}

struct HardwareBundleRecord {
    char[32]  bundleId = 0;
    char[96]  vendorModel = 0;
    char[12]  busKind = 0;    // ECAT | CAN | ETH | DIO
    char[24]  studioKind = 0; // AXIS_CIA402 | EQUIP_CYLINDER
    double    defaultPulsesPerUnit = 10000.0;
    double    defaultStepsPerRev   = 10000.0;
    int       defaultCurrentMa     = 3800;
    double    defaultSoftMin       = 0.0;
    double    defaultSoftMax       = 48.0;
    double    defaultVel           = 2.0;
    double    maxVel               = 10.0;
    double    defaultAccel         = 10.0;
    char[280] pdoOrParamNotes      = 0;
    char[220] interlockSummary     = 0;
    char[220] hmiSummary           = 0;
}

struct StandingRuleRecord {
    int       id = 0;
    char[64]  ruleName = 0;
    char[192] rawSource = 0;
    int       enabled = 1;
    char[64]  lhsSource = 0;   // PROP:nic_carrier | PROP:ecat_bus_up | PROP:cpu_temp_c | GVL:<tag>
    char[12]  cmpOp = 0;       // == | != | > | >= | < | <=
    double    rhsVal = 1.0;
    double    hysteresis = 0.0;
    char[8]   joinOp = 0;      // "" | "AND" | "OR"
    char[64]  lhsSource2 = 0;
    char[12]  cmpOp2 = 0;
    double    rhsVal2 = 0.0;
    double    hysteresis2 = 0.0;
    char[24]  ruleTier = 0;    // EXEC_20HZ_WATCH | PROMOTE_1KHZ_INTERLOCK
    char[64]  guardLhs1 = 0;
    char[12]  guardOp1  = 0;
    double    guardRhs1 = 0.0;
    char[64]  guardLhs2 = 0;
    char[12]  guardOp2  = 0;
    double    guardRhs2 = 0.0;
    char[32]  bddStatus = 0;
    int       bddNodes  = 0;
    double    bddUs     = 0.0;
    int       holdMs = 0;
    int       cooldownMs = 2000;
    int       oneShot = 0;
    char[24]  actionKind = 0;  // ANNOUNCE | WRITE_GVL | PULSE_GVL | RUN_MANEUVER | CALL_BLOCK
    char[64]  actionTarget = 0;
    char[64]  actionVal = 0;
    char[200] spokenCallout = 0;
    int       fireCount = 0;
    char[32]  lastFiredUtc = 0;
}

struct ManeuverStepRecord {
    int       stepOrder = 0;
    char[24]  stepOp = 0;
    char[64]  targetRef = 0;
    char[200] paramStr = 0;
    int       timeoutMs = 2000;
}

struct TacticalManeuverRecord {
    char[40]               maneuverId = 0;
    char[64]               displayName = 0;
    char[220]              triggerAliases = 0;
    char[96]               preconditionExpr = 0;
    char[220]              description = 0;
    int                    isUserDefined = 0;
    ManeuverStepRecord[12] steps;
    size_t                 numSteps = 0;
}

struct SafetyContractRecord {
    char[48]  contractId = 0;
    char[160] hazardExpr = 0;
    char[180] spokenHazard = 0;
    char[32]  preferredGuardVar = 0;
    int       preferredGuardVal = 1;
    char[64]  preferredGuardTag = 0;
    char[48]  preferredGuardSpoken = 0;
    char[32]  secondaryGuardVar = 0;
    int       secondaryGuardVal = 0;
    char[64]  secondaryGuardTag = 0;
    char[48]  secondaryGuardSpoken = 0;
    int       enabled = 1;
}

/// Persistent Tier-2 Active Job / Batch Cut Ledger (`active_job_context` id=1)
struct ActiveJobRecord {
    bool         active = false;
    char[64]     jobName = 0;
    char[24]     targetAxis = 0;
    ShopRational stockLen;
    ShopRational trimLen;
    ShopRational kerfLen;
    ShopRational partLen;
    int          pieceCount = 0;
    int          nextCutIdx = 0;
    char[32]     updatedUtc = 0;
}

/// Persistent Episodic Timeline Event Row (`episodic_events`)
struct EpisodicEventRow {
    long      id = 0;
    char[32]  recordedUtc = 0;
    ulong     monoMs = 0;
    char[24]  category = 0;
    char[12]  severity = 0;
    char[32]  subject = 0;
    int       codeInt = 0;
    double    posInches = 0.0;
    double    posPulses = 0.0;
    char[192] summary = 0;
}

/// Persistent Offline-Resilient Weather Telemetry Row (`environment_telemetry` id=1)
struct EnvironmentTelemetryRow {
    bool     valid = false;
    char[16] source = 0;
    char[16] stationId = 0;
    double   tempF = 0.0;
    double   tempC = 0.0;
    double   humidityPct = 0.0;
    double   windMph = 0.0;
    double   windGustMph = 0.0;
    int      windDirDeg = 0;
    double   pressureMb = 0.0;
    char[64] conditionText = 0;
    char[32] observedUtc = 0;
    long     fetchedEpochSec = 0;
}

/// v0.7.0 Paired Mech-Studio Station Record (`paired_studios`)
struct PairedStudioRecord {
    char[64]  stationId = 0;
    char[32]  aliasName = 0;
    char[128] endpointUrl = 0;
    char[68]  hmacSecret = 0;
    long      lastSeenMs = 0;
    int       isDefault = 0;
    int       callableCount = 0;
    int       tagCount = 0;
}

/// v0.7.0 Station-Scoped Remote Callable Record (`remote_callables`)
struct RemoteCallableRecord {
    char[64]  stationId = 0;
    char[32]  stationAlias = 0;
    char[64]  blockName = 0;
    char[24]  executionClass = 0; // "HOST_ACTION" | "MACHINE_ACTUATION"
    int       bobMinTier = 1;
    int       requireConfirm = 0;
    char[160] spokenAlias = 0;
    char[256] paramsJson = 0;
    char[160] description = 0;
}

/// v0.7.0 Station-Scoped Remote Tag Record (`remote_tags`)
struct RemoteTagRecord {
    char[64]  stationId = 0;
    char[32]  stationAlias = 0;
    char[64]  tagKey = 0;
    char[16]  varType = 0;
    char[20]  bobExposure = 0;
    int       bobMinTier = 1;
    char[128] description = 0;
}

/// v0.7.0 Standalone Operator Note Row (`operator_notes`)
struct OperatorNoteRow {
    long      id = 0;
    char[32]  recordedUtc = 0;
    char[256] noteText = 0;
}

/// v0.7.1 Custom Cross-Station Command Deck (`custom_decks`)
struct CustomDeckRecord {
    char[32]  deckId = 0;
    char[64]  displayName = 0;
    char[128] spokenAlias = 0;
    char[128] description = 0;
}

/// v0.7.1 Pinned Custom Command Deck Slot Item (`custom_deck_items`)
struct CustomDeckItemRecord {
    char[32]  deckId = 0;
    int       slotOrder = 0;
    char[32]  stationAlias = 0;
    char[16]  itemKind = 0; // "CALLABLE" | "TAG" | "RULE"
    char[64]  targetRef = 0;
    char[64]  labelOverride = 0;
    char[128] paramsJson = 0;
}

/// Fixed-size @nogc-readable runtime snapshot of `bob.db` v0.4.0 (heap-resident)
struct CartridgeSnapshot {
    char[16]                    preferredVoice = 0;

    DriveProfileRecord[8]       drives;
    size_t                      numDrives = 0;

    DriveRegisterRecord[48]     registers;
    size_t                      numRegisters = 0;

    DriveFaultRecord[48]        faultCodes;
    size_t                      numFaultCodes = 0;

    DriveWiringRecord[24]       wiring;
    size_t                      numWiring = 0;

    CommissioningStepRecord[32] checklists;
    size_t                      numChecklists = 0;

    ConceptAliasRecord[96]      conceptAliases;
    size_t                      numConceptAliases = 0;

    PersonaNuggetRecord[48]     nuggets;
    size_t                      numNuggets = 0;

    CausalRuleRecord[24]        causalRules;
    size_t                      numCausalRules = 0;

    GuardedPlanRecord[24]       plans;
    size_t                      numPlans = 0;

    LexiconTargetRecord[24]     targets;
    size_t                      numTargets = 0;

    LexiconVerbRecord[96]       verbs;
    size_t                      numVerbs = 0;

    MacroRecord[16]             macros;
    size_t                      numMacros = 0;

    HardwareBundleRecord[8]     hardwareBundles;
    size_t                      numHardwareBundles = 0;

    StandingRuleRecord[64]      standingRules;
    size_t                      numStandingRules = 0;

    TacticalManeuverRecord[24]  maneuvers;
    size_t                      numManeuvers = 0;

    SafetyContractRecord[16]    safetyContracts;
    size_t                      numSafetyContracts = 0;

    BehaviorTreeProgram[16]     behaviorTrees;
    size_t                      numBehaviorTrees = 0;

    PairedStudioRecord[16]      pairedStudios;
    size_t                      numPairedStudios = 0;

    RemoteCallableRecord[64]    remoteCallables;
    size_t                      numRemoteCallables = 0;

    RemoteTagRecord[128]        remoteTags;
    size_t                      numRemoteTags = 0;

    CustomDeckRecord[16]        customDecks;
    size_t                      numCustomDecks = 0;

    CustomDeckItemRecord[64]    customDeckItems;
    size_t                      numCustomDeckItems = 0;

    const(CustomDeckRecord)* findCustomDeck(const(char)[] aliasOrId) const return @nogc nothrow pure {
        if (aliasOrId.length == 0) return null;
        for (size_t i = 0; i < numCustomDecks; ++i) {
            auto id = cstrSlice(customDecks[i].deckId.ptr, customDecks[i].deckId.length);
            auto dn = cstrSlice(customDecks[i].displayName.ptr, customDecks[i].displayName.length);
            if (eqStationAliasFlex(id, aliasOrId) || eqStationAliasFlex(dn, aliasOrId)) {
                return &customDecks[i];
            }
            auto alStr = cstrSlice(customDecks[i].spokenAlias.ptr, customDecks[i].spokenAlias.length);
            size_t s = 0;
            while (s < alStr.length) {
                size_t e = s;
                while (e < alStr.length && alStr[e] != '|') ++e;
                auto pat = alStr[s .. e];
                while (pat.length > 0 && pat[0] == ' ') pat = pat[1 .. $];
                while (pat.length > 0 && pat[$ - 1] == ' ') pat = pat[0 .. $ - 1];
                if (pat.length > 0 && eqStationAliasFlex(pat, aliasOrId)) return &customDecks[i];
                s = e + 1;
            }
        }
        return null;
    }

    static bool eqStationAliasFlex(const(char)[] a, const(char)[] b) @nogc nothrow pure {
        if (a.length == 0 || b.length == 0) return false;
        if (eqIgnoreCase(a, b)) return true;
        if (a.length != b.length) return false;
        for (size_t i = 0; i < a.length; ++i) {
            char ca = (a[i] >= 'A' && a[i] <= 'Z') ? cast(char)(a[i] + 32) : a[i];
            char cb = (b[i] >= 'A' && b[i] <= 'Z') ? cast(char)(b[i] + 32) : b[i];
            if (ca == '-' || ca == '_') ca = ' ';
            if (cb == '-' || cb == '_') cb = ' ';
            if (ca != cb) return false;
        }
        return true;
    }

    const(PairedStudioRecord)* findPairedStudioByAlias(const(char)[] aliasOrId) const return @nogc nothrow pure {
        if (aliasOrId.length == 0) return null;
        for (size_t i = 0; i < numPairedStudios; ++i) {
            auto al = cstrSlice(pairedStudios[i].aliasName.ptr, pairedStudios[i].aliasName.length);
            auto id = cstrSlice(pairedStudios[i].stationId.ptr, pairedStudios[i].stationId.length);
            if (eqStationAliasFlex(al, aliasOrId) || eqIgnoreCase(id, aliasOrId)) {
                return &pairedStudios[i];
            }
        }
        return null;
    }

    const(PairedStudioRecord)* findDefaultPairedStudio() const return @nogc nothrow pure {
        for (size_t i = 0; i < numPairedStudios; ++i) {
            if (pairedStudios[i].isDefault != 0) return &pairedStudios[i];
        }
        return null;
    }

    const(BehaviorTreeProgram)* findBehaviorTree(const(char)[] queryOrId) const return @nogc nothrow pure {
        for (size_t i = 0; i < numBehaviorTrees; ++i) {
            auto id = cstrSlice(behaviorTrees[i].treeId.ptr, behaviorTrees[i].treeId.length);
            auto dn = cstrSlice(behaviorTrees[i].displayName.ptr, behaviorTrees[i].displayName.length);
            if (eqIgnoreCase(id, queryOrId) || eqIgnoreCase(dn, queryOrId)) return &behaviorTrees[i];
            auto alStr = cstrSlice(behaviorTrees[i].triggerAliases.ptr, behaviorTrees[i].triggerAliases.length);
            size_t s = 0;
            while (s < alStr.length) {
                size_t e = s;
                while (e < alStr.length && alStr[e] != '|') e++;
                auto tok = alStr[s .. e];
                if (tok.length > 0 && eqIgnoreCase(tok, queryOrId)) return &behaviorTrees[i];
                s = e + 1;
            }
        }
        return null;
    }

    const(LexiconTargetRecord)* findCanonicalTarget(const(char)[] name) const return @nogc nothrow pure {
        for (size_t i = 0; i < numTargets; ++i) {
            auto cn = cstrSlice(targets[i].canonicalName.ptr, targets[i].canonicalName.length);
            auto ti = cstrSlice(targets[i].targetId.ptr, targets[i].targetId.length);
            if (eqIgnoreCase(cn, name) || eqIgnoreCase(ti, name)) {
                return &targets[i];
            }
        }
        return null;
    }

    const(GuardedPlanRecord)* findPlan(const(char)[] atom) const return @nogc nothrow pure {
        for (size_t i = 0; i < numPlans; ++i) {
            auto an = cstrSlice(plans[i].atomName.ptr, plans[i].atomName.length);
            if (eqIgnoreCase(an, atom)) return &plans[i];
        }
        return null;
    }

    const(DriveProfileRecord)* findDrive(const(char)[] driveId) const return @nogc nothrow pure {
        for (size_t i = 0; i < numDrives; ++i) {
            auto id = cstrSlice(drives[i].driveId.ptr, drives[i].driveId.length);
            if (eqIgnoreCase(id, driveId)) return &drives[i];
        }
        return null;
    }

    const(DriveFaultRecord)* findFaultCode(const(char)[] driveId, int codeInt) const return @nogc nothrow pure {
        for (size_t i = 0; i < numFaultCodes; ++i) {
            auto id = cstrSlice(faultCodes[i].driveId.ptr, faultCodes[i].driveId.length);
            if ((driveId.length == 0 || eqIgnoreCase(id, driveId)) && faultCodes[i].errorCodeInt == codeInt) {
                return &faultCodes[i];
            }
        }
        return null;
    }

    const(DriveFaultRecord)* findFaultByHex(const(char)[] hexStr, const(char)[] driveId = "") const return @nogc nothrow pure {
        for (size_t i = 0; i < numFaultCodes; ++i) {
            auto hx = cstrSlice(faultCodes[i].codeHex.ptr, faultCodes[i].codeHex.length);
            auto id = cstrSlice(faultCodes[i].driveId.ptr, faultCodes[i].driveId.length);
            if (eqIgnoreCase(hx, hexStr) && (driveId.length == 0 || eqIgnoreCase(id, driveId))) {
                return &faultCodes[i];
            }
        }
        return null;
    }

    const(DriveRegisterRecord)* findRegisterByHex(const(char)[] idxHex, const(char)[] driveId = "") const return @nogc nothrow pure {
        for (size_t i = 0; i < numRegisters; ++i) {
            auto ix = cstrSlice(registers[i].indexHex.ptr, registers[i].indexHex.length);
            auto id = cstrSlice(registers[i].driveId.ptr, registers[i].driveId.length);
            if (eqIgnoreCase(ix, idxHex) && (driveId.length == 0 || eqIgnoreCase(id, driveId))) {
                return &registers[i];
            }
        }
        return null;
    }

    const(MacroRecord)* findMacro(const(char)[] mname) const return @nogc nothrow pure {
        for (size_t i = 0; i < numMacros; ++i) {
            auto mn = cstrSlice(macros[i].macroName.ptr, macros[i].macroName.length);
            if (eqIgnoreCase(mn, mname)) return &macros[i];
        }
        return null;
    }

    const(HardwareBundleRecord)* findHardwareBundle(const(char)[] bid) const return @nogc nothrow pure {
        for (size_t i = 0; i < numHardwareBundles; ++i) {
            auto id = cstrSlice(hardwareBundles[i].bundleId.ptr, hardwareBundles[i].bundleId.length);
            if (eqIgnoreCase(id, bid)) return &hardwareBundles[i];
        }
        return null;
    }

    const(TacticalManeuverRecord)* findManeuver(const(char)[] queryOrId) const return @nogc nothrow pure {
        for (size_t i = 0; i < numManeuvers; ++i) {
            auto id  = cstrSlice(maneuvers[i].maneuverId.ptr, maneuvers[i].maneuverId.length);
            auto dn  = cstrSlice(maneuvers[i].displayName.ptr, maneuvers[i].displayName.length);
            if (eqIgnoreCase(id, queryOrId) || eqIgnoreCase(dn, queryOrId)) return &maneuvers[i];
            auto alStr = cstrSlice(maneuvers[i].triggerAliases.ptr, maneuvers[i].triggerAliases.length);
            size_t s = 0;
            while (s < alStr.length) {
                size_t e = s;
                while (e < alStr.length && alStr[e] != '|') ++e;
                auto pat = alStr[s .. e];
                while (pat.length > 0 && pat[0] == ' ') pat = pat[1 .. $];
                while (pat.length > 0 && pat[$ - 1] == ' ') pat = pat[0 .. $ - 1];
                if (pat.length > 0 && eqIgnoreCase(pat, queryOrId)) return &maneuvers[i];
                s = e + 1;
            }
        }
        return null;
    }
}

private string colText(sqlite3_stmt* st, int idx) {
    auto p = cast(const(char)*)sqlite3_column_text(st, idx);
    if (p is null) return "";
    return fromStringz(p).idup;
}

class BobCartridgeDb {
    private sqlite3*                  _db = null;
    private Mutex                     _mtx;
    private string                    _dbPath;
    private const(CartridgeSnapshot)* _snap;

    this() {
        _mtx  = new Mutex();
        _snap = new CartridgeSnapshot();
    }

    ~this() {
        if (_db !is null) {
            sqlite3_close(_db);
            _db = null;
        }
    }

    string dbPath() const { return _dbPath; }

    void close() {
        synchronized (_mtx) {
            if (_db !is null) {
                sqlite3_close(_db);
                _db = null;
            }
        }
    }

    /// Open `liveDbPath`, stamping on first start OR migrating v0.1.0 -> v0.2.0 in-place cleanly!
    bool openAndHydrate(string liveDbPath, string starterSqlitePath = "", string fallbackSqlPath = "") {
        synchronized (_mtx) {
            if (_db !is null) {
                sqlite3_close(_db);
                _db = null;
            }
            _dbPath = liveDbPath;
            string parentDir = dirName(liveDbPath);
            if (parentDir.length > 0 && parentDir != "." && !exists(parentDir)) {
                mkdirRecurse(parentDir);
            }

            bool newlyStamped = false;
            if (!exists(liveDbPath) && starterSqlitePath.length > 0 && exists(starterSqlitePath)) {
                copy(starterSqlitePath, liveDbPath);
                newlyStamped = true;
            }

            if (sqlite3_open(liveDbPath.toStringz(), &_db) != SQLITE_OK || _db is null) {
                _db = null;
                return false;
            }

            sqlite3_busy_timeout(_db, 3000);
            execSqlLocked("PRAGMA journal_mode = WAL; PRAGMA synchronous = NORMAL; PRAGMA foreign_keys = ON;");

            if (!newlyStamped && fallbackSqlPath.length > 0 && exists(fallbackSqlPath)) {
                if (!tableExistsLocked("drive_registers") || !tableExistsLocked("persona_nuggets") ||
                    !tableExistsLocked("hardware_bundles") || !tableExistsLocked("tactical_maneuvers")) {
                    if (tableExistsLocked("drive_fault_codes") && !columnExistsLocked("drive_fault_codes", "al_or_cia_domain")) {
                        execSqlLocked("DROP TABLE IF EXISTS drive_fault_codes;");
                    }
                    string schemaSql = readText(fallbackSqlPath);
                    if (!execSqlLocked(schemaSql)) return false;
                }
            }

            // Live v0.1.0 / v0.2.x / v0.3.x -> v0.4.0 automatic migration from /usr/share/mech/cartridges/bob-base.sqlite
            if (!newlyStamped && starterSqlitePath.length > 0 && exists(starterSqlitePath) && starterSqlitePath != liveDbPath) {
                string curVer = getMetaLocked("schema_version");
                if (curVer != "3.4.1" ||
                    !tableExistsLocked("drive_registers") ||
                    !tableExistsLocked("persona_nuggets") ||
                    !tableExistsLocked("hardware_bundles") ||
                    !tableExistsLocked("standing_rules") ||
                    !tableExistsLocked("tactical_maneuvers") ||
                    !tableExistsLocked("safety_contracts") ||
                    !tableExistsLocked("behavior_trees") ||
                    !tableExistsLocked("security_audit") ||
                    !tableExistsLocked("active_job_context") ||
                    !tableExistsLocked("episodic_events") ||
                    !tableExistsLocked("environment_telemetry") ||
                    rowCountLocked("drive_registers") == 0 ||
                    rowCountLocked("drive_fault_codes") < 15 ||
                    rowCountLocked("persona_nuggets") < 8 ||
                    rowCountLocked("hardware_bundles") < 4 ||
                    rowCountLocked("tactical_maneuvers") < 4) {
                    migrateFromStarterSqliteLocked(starterSqlitePath);
                }
            }

            ensureSecurityAuditAndVerbHygieneLocked();
            reloadSnapshotLocked();
            return true;
        }
    }

    private void ensureSecurityAuditAndVerbHygieneLocked() {
        execSqlLocked(`
            CREATE TABLE IF NOT EXISTS security_audit (
                id             INTEGER PRIMARY KEY AUTOINCREMENT,
                recorded_utc   TEXT NOT NULL DEFAULT (datetime('now')),
                event_kind     TEXT NOT NULL,
                origin         TEXT NOT NULL DEFAULT '',
                caller_pid     INTEGER NOT NULL DEFAULT 0,
                caller_uid     INTEGER NOT NULL DEFAULT -1,
                requested_tier TEXT NOT NULL DEFAULT '',
                granted        INTEGER NOT NULL DEFAULT 0,
                detail         TEXT NOT NULL DEFAULT ''
            );
            CREATE TABLE IF NOT EXISTS active_job_context (
                id           INTEGER PRIMARY KEY CHECK (id = 1),
                active       INTEGER NOT NULL DEFAULT 0,
                job_name     TEXT NOT NULL DEFAULT '',
                target_axis  TEXT NOT NULL DEFAULT 'BACKSTOP',
                stock_num    INTEGER NOT NULL DEFAULT 0,
                stock_den    INTEGER NOT NULL DEFAULT 1,
                trim_num     INTEGER NOT NULL DEFAULT 0,
                trim_den     INTEGER NOT NULL DEFAULT 1,
                kerf_num     INTEGER NOT NULL DEFAULT 1,
                kerf_den     INTEGER NOT NULL DEFAULT 8,
                part_num     INTEGER NOT NULL DEFAULT 0,
                part_den     INTEGER NOT NULL DEFAULT 1,
                piece_count  INTEGER NOT NULL DEFAULT 0,
                next_cut_idx INTEGER NOT NULL DEFAULT 0,
                updated_utc  TEXT NOT NULL DEFAULT ''
            );
            INSERT OR IGNORE INTO active_job_context (id, active, target_axis) VALUES (1, 0, 'BACKSTOP');
            CREATE TABLE IF NOT EXISTS episodic_events (
                id           INTEGER PRIMARY KEY AUTOINCREMENT,
                recorded_utc TEXT NOT NULL DEFAULT (datetime('now')),
                mono_ms      INTEGER NOT NULL DEFAULT 0,
                category     TEXT NOT NULL,
                severity     TEXT NOT NULL DEFAULT 'INFO',
                subject      TEXT NOT NULL DEFAULT '',
                code_int     INTEGER NOT NULL DEFAULT 0,
                pos_inches   REAL NOT NULL DEFAULT 0.0,
                pos_pulses   REAL NOT NULL DEFAULT 0.0,
                summary      TEXT NOT NULL
            );
            CREATE INDEX IF NOT EXISTS idx_episodic_cat_subj ON episodic_events(category, subject, id DESC);
            CREATE TABLE IF NOT EXISTS environment_telemetry (
                id                INTEGER PRIMARY KEY CHECK (id = 1),
                source            TEXT NOT NULL DEFAULT 'NONE',
                station_id        TEXT NOT NULL DEFAULT 'NONE',
                temp_f            REAL NOT NULL DEFAULT 0.0,
                temp_c            REAL NOT NULL DEFAULT 0.0,
                humidity_pct      REAL NOT NULL DEFAULT 0.0,
                wind_mph          REAL NOT NULL DEFAULT 0.0,
                wind_gust_mph     REAL NOT NULL DEFAULT 0.0,
                wind_dir_deg      INTEGER NOT NULL DEFAULT 0,
                pressure_mb       REAL NOT NULL DEFAULT 0.0,
                condition_text    TEXT NOT NULL DEFAULT '',
                observed_utc      TEXT NOT NULL DEFAULT '',
                fetched_epoch_sec INTEGER NOT NULL DEFAULT 0,
                valid             INTEGER NOT NULL DEFAULT 0
            );
            INSERT OR IGNORE INTO environment_telemetry (id, source, station_id, valid) VALUES (1, 'NONE', 'NONE', 0);
        `);
        if (tableExistsLocked("concept_aliases")) {
            execSqlLocked(`
                DELETE FROM concept_aliases WHERE lower(alias_term) IN (
                    'move','jog','nudge','bump','send','go','home','zero','enable','arm',
                    'disable','disarm','stop','halt','abort','clear','reset','fix','recover',
                    'provision','configure','calibrate','teach','run','execute','when',
                    'whenever','alert','watch','unlock','lock','commit','rollback','index','step','shift',
                    'extend','retract','kill','shut','kick','fire','energize','warn','unless','order'
                );
            `);
        }
        if (tableExistsLocked("standing_rules")) {
            if (!columnExistsLocked("standing_rules", "join_op")) {
                execSqlLocked("ALTER TABLE standing_rules ADD COLUMN join_op TEXT NOT NULL DEFAULT '';");
            }
            if (!columnExistsLocked("standing_rules", "lhs_source_2")) {
                execSqlLocked("ALTER TABLE standing_rules ADD COLUMN lhs_source_2 TEXT NOT NULL DEFAULT '';");
            }
            if (!columnExistsLocked("standing_rules", "cmp_op_2")) {
                execSqlLocked("ALTER TABLE standing_rules ADD COLUMN cmp_op_2 TEXT NOT NULL DEFAULT '==';");
            }
            if (!columnExistsLocked("standing_rules", "rhs_val_2")) {
                execSqlLocked("ALTER TABLE standing_rules ADD COLUMN rhs_val_2 REAL NOT NULL DEFAULT 0.0;");
            }
            if (!columnExistsLocked("standing_rules", "hysteresis_2")) {
                execSqlLocked("ALTER TABLE standing_rules ADD COLUMN hysteresis_2 REAL NOT NULL DEFAULT 0.0;");
            }
            if (!columnExistsLocked("standing_rules", "rule_tier")) {
                execSqlLocked("ALTER TABLE standing_rules ADD COLUMN rule_tier TEXT NOT NULL DEFAULT 'EXEC_20HZ_WATCH';");
            }
            if (!columnExistsLocked("standing_rules", "guard_lhs_1")) {
                execSqlLocked("ALTER TABLE standing_rules ADD COLUMN guard_lhs_1 TEXT NOT NULL DEFAULT '';");
            }
            if (!columnExistsLocked("standing_rules", "guard_op_1")) {
                execSqlLocked("ALTER TABLE standing_rules ADD COLUMN guard_op_1 TEXT NOT NULL DEFAULT '==';");
            }
            if (!columnExistsLocked("standing_rules", "guard_rhs_1")) {
                execSqlLocked("ALTER TABLE standing_rules ADD COLUMN guard_rhs_1 REAL NOT NULL DEFAULT 0.0;");
            }
            if (!columnExistsLocked("standing_rules", "guard_lhs_2")) {
                execSqlLocked("ALTER TABLE standing_rules ADD COLUMN guard_lhs_2 TEXT NOT NULL DEFAULT '';");
            }
            if (!columnExistsLocked("standing_rules", "guard_op_2")) {
                execSqlLocked("ALTER TABLE standing_rules ADD COLUMN guard_op_2 TEXT NOT NULL DEFAULT '==';");
            }
            if (!columnExistsLocked("standing_rules", "guard_rhs_2")) {
                execSqlLocked("ALTER TABLE standing_rules ADD COLUMN guard_rhs_2 REAL NOT NULL DEFAULT 0.0;");
            }
            if (!columnExistsLocked("standing_rules", "bdd_status")) {
                execSqlLocked("ALTER TABLE standing_rules ADD COLUMN bdd_status TEXT NOT NULL DEFAULT 'BDD_PROVEN_SAFE';");
            }
            if (!columnExistsLocked("standing_rules", "bdd_nodes")) {
                execSqlLocked("ALTER TABLE standing_rules ADD COLUMN bdd_nodes INTEGER NOT NULL DEFAULT 0;");
            }
            if (!columnExistsLocked("standing_rules", "bdd_us")) {
                execSqlLocked("ALTER TABLE standing_rules ADD COLUMN bdd_us REAL NOT NULL DEFAULT 0.0;");
            }
        }
        execSqlLocked(`
            CREATE TABLE IF NOT EXISTS safety_contracts (
                contract_id            TEXT PRIMARY KEY,
                hazard_expr            TEXT NOT NULL,
                spoken_hazard          TEXT NOT NULL,
                preferred_guard_var    TEXT NOT NULL DEFAULT '',
                preferred_guard_val    INTEGER NOT NULL DEFAULT 1,
                preferred_guard_tag    TEXT NOT NULL DEFAULT '',
                preferred_guard_spoken TEXT NOT NULL DEFAULT '',
                secondary_guard_var    TEXT NOT NULL DEFAULT '',
                secondary_guard_val    INTEGER NOT NULL DEFAULT 0,
                secondary_guard_tag    TEXT NOT NULL DEFAULT '',
                secondary_guard_spoken TEXT NOT NULL DEFAULT '',
                enabled                INTEGER NOT NULL DEFAULT 1
            );
            INSERT OR IGNORE INTO safety_contracts (
                contract_id, hazard_expr, spoken_hazard,
                preferred_guard_var, preferred_guard_val, preferred_guard_tag, preferred_guard_spoken,
                secondary_guard_var, secondary_guard_val, secondary_guard_tag, secondary_guard_spoken, enabled
            ) VALUES
                ('SOLENOID_OPPOSING_COILS',
                 'extend_sol & retract_sol',
                 'Unsafe: opposing extend and retract solenoid coils could energize simultaneously.',
                 'retract_sol', 0, 'GVL:CYL.MITER_CLAMP.Retract', 'retract coil off',
                 '', 0, '', '', 1),
                ('SPINDLE_CLAMP_OPEN',
                 'spindle_run & !clamp_closed',
                 'Unsafe: spindle could energize while miter clamp is open.',
                 'clamp_closed', 1, 'GVL:CYL.MITER_CLAMP.Closed', 'miter clamp closed',
                 '', 0, '', '', 1),
                ('AXIS_MOVE_SAW_OR_ESTOP',
                 'axis_move & (saw_down | estop_active)',
                 'Unsafe: axis could move while saw head is down or emergency stop is active.',
                 'saw_down', 0, 'GVL:IO.SAW_DOWN', 'saw head clear',
                 'estop_active', 0, 'GVL:IO.ESTOP', 'emergency stop clear', 1);
            CREATE TABLE IF NOT EXISTS behavior_trees (
                tree_id         TEXT PRIMARY KEY,
                display_name    TEXT NOT NULL,
                trigger_aliases TEXT NOT NULL,
                description     TEXT NOT NULL,
                is_user_defined INTEGER NOT NULL DEFAULT 0,
                bdd_status      TEXT NOT NULL DEFAULT 'BDD_PROVEN_SAFE',
                num_nodes       INTEGER NOT NULL DEFAULT 0,
                nodes_blob      BLOB NOT NULL,
                num_args        INTEGER NOT NULL DEFAULT 0,
                args_blob       BLOB NOT NULL
            );
            CREATE TABLE IF NOT EXISTS paired_studios (
                station_id    TEXT PRIMARY KEY,
                alias         TEXT NOT NULL UNIQUE,
                endpoint_url  TEXT NOT NULL,
                hmac_secret   TEXT NOT NULL,
                last_seen_ms  INTEGER NOT NULL DEFAULT 0,
                manifest_json TEXT NOT NULL DEFAULT '{}',
                is_default    INTEGER NOT NULL DEFAULT 0
            );
            CREATE TABLE IF NOT EXISTS remote_callables (
                station_id      TEXT NOT NULL,
                block_name      TEXT NOT NULL,
                execution_class TEXT NOT NULL DEFAULT 'MACHINE_ACTUATION',
                bob_min_tier    INTEGER NOT NULL DEFAULT 1,
                require_confirm INTEGER NOT NULL DEFAULT 0,
                spoken_alias    TEXT NOT NULL DEFAULT '',
                params_json     TEXT NOT NULL DEFAULT '[]',
                description     TEXT NOT NULL DEFAULT '',
                PRIMARY KEY (station_id, block_name),
                FOREIGN KEY (station_id) REFERENCES paired_studios(station_id) ON DELETE CASCADE
            );
            CREATE TABLE IF NOT EXISTS remote_tags (
                station_id   TEXT NOT NULL,
                tag_key      TEXT NOT NULL,
                var_type     TEXT NOT NULL DEFAULT 'float',
                bob_exposure TEXT NOT NULL DEFAULT 'BOB_READABLE',
                bob_min_tier INTEGER NOT NULL DEFAULT 1,
                description  TEXT NOT NULL DEFAULT '',
                PRIMARY KEY (station_id, tag_key),
                FOREIGN KEY (station_id) REFERENCES paired_studios(station_id) ON DELETE CASCADE
            );
            CREATE TABLE IF NOT EXISTS operator_notes (
                id           INTEGER PRIMARY KEY AUTOINCREMENT,
                recorded_utc TEXT NOT NULL DEFAULT (datetime('now')),
                note_text    TEXT NOT NULL
            );
            CREATE TABLE IF NOT EXISTS custom_decks (
                deck_id      TEXT PRIMARY KEY,
                display_name TEXT NOT NULL,
                spoken_alias TEXT NOT NULL DEFAULT '',
                description  TEXT NOT NULL DEFAULT '',
                created_utc  TEXT NOT NULL DEFAULT (datetime('now'))
            );
            CREATE TABLE IF NOT EXISTS custom_deck_items (
                deck_id        TEXT NOT NULL,
                slot_order     INTEGER NOT NULL DEFAULT 0,
                station_alias  TEXT NOT NULL,
                item_kind      TEXT NOT NULL DEFAULT 'CALLABLE',
                target_ref     TEXT NOT NULL,
                label_override TEXT NOT NULL DEFAULT '',
                params_json    TEXT NOT NULL DEFAULT '{}',
                PRIMARY KEY (deck_id, slot_order, station_alias, target_ref),
                FOREIGN KEY (deck_id) REFERENCES custom_decks(deck_id) ON DELETE CASCADE
            );
        `);
        // Seed factory FlatBTNode bytecode blobs if not yet present
        if (rowCountLocked("behavior_trees") == 0) {
            auto bt1 = buildFactorySafeClampIndexTree();
            auto bt2 = buildFactoryClampSelectorCheckTree();
            upsertBehaviorTreeLocked(bt1);
            upsertBehaviorTreeLocked(bt2);
        }
        if (tableExistsLocked("guarded_plan_defs")) {
            execSqlLocked(`
                INSERT OR IGNORE INTO guarded_plan_defs (atom_name, category, requires_confirm, confirm_ttl_ms, precondition_expr, maintain_expr, action_json, postcondition_expr, timeout_ms, description) VALUES
                    ('extend_cyl',  'ACTUATION', 0, 0, 'studio.online == 1 && axis.estop == 0', 'axis.estop == 0', '{"endpoint":"/api/gvl/set","values":{"CYL.$TARGET.Extend":true,"CYL.$TARGET.Retract":false}}', '1 == 1', 3000, 'Extend / close pneumatic workholding clamp cylinder'),
                    ('retract_cyl', 'ACTUATION', 0, 0, 'studio.online == 1', '1 == 1', '{"endpoint":"/api/gvl/set","values":{"CYL.$TARGET.Extend":false,"CYL.$TARGET.Retract":true}}', '1 == 1', 3000, 'Retract / open pneumatic workholding clamp cylinder');
            `);
        }
        if (tableExistsLocked("lexicon_targets")) {
            execSqlLocked(`
                INSERT OR IGNORE INTO lexicon_targets (target_id, canonical_name, spoken_alias, metaphone_pri, metaphone_sec, studio_axis_prefix, motion_axis_prefix, drive_id, unit_mode, ppi_num, ppi_den, zero_offset_pulses, soft_min_num, soft_min_den, soft_max_num, soft_max_den, max_handsfree_jog_thou) VALUES
                    ('MITER_CLAMP', 'MITER_CLAMP', 'miter clamp', 'MTRKLP', 'MTRKLP', 'CYL.MITER_CLAMP', 'MOTION.AXIS3', 'RTELLIGENT_ECR60', 'DECIMAL_THOU', 5000, 1, 0, 0, 1, 12, 1, 63);
            `);
        }
        if (tableExistsLocked("lexicon_verbs")) {
            execSqlLocked(`
                INSERT OR IGNORE INTO lexicon_verbs (phrase, atom_name, direction_sign, metaphone_pri, metaphone_sec, learned_user) VALUES
                    ('extend',  'extend_cyl',   1, 'AKSTNT', 'AKSTNT', 0),
                    ('retract', 'retract_cyl', -1, 'RTRKT',  'RTRKT',  0),
                    ('unclamp', 'retract_cyl', -1, 'ANKLMP', 'ANKLMP', 0);
            `);
        }
    }

    private int rowCountLocked(string table) {
        if (!tableExistsLocked(table)) return 0;
        sqlite3_stmt* st = null;
        string q = format("SELECT COUNT(*) FROM %s;", table);
        if (sqlite3_prepare_v2(_db, q.toStringz(), -1, &st, null) != SQLITE_OK) return 0;
        scope (exit) sqlite3_finalize(st);
        if (sqlite3_step(st) == SQLITE_ROW) return sqlite3_column_int(st, 0);
        return 0;
    }

    private string getMetaLocked(string key) {
        if (!tableExistsLocked("cartridge_meta")) return "";
        sqlite3_stmt* st = null;
        if (sqlite3_prepare_v2(_db, "SELECT value FROM cartridge_meta WHERE key=?1 LIMIT 1;", -1, &st, null) != SQLITE_OK) {
            return "";
        }
        scope (exit) sqlite3_finalize(st);
        sqlite3_bind_text(st, 1, key.toStringz(), -1, SQLITE_TRANSIENT);
        if (sqlite3_step(st) == SQLITE_ROW) return colText(st, 0);
        return "";
    }

    private bool columnExistsLocked(string table, string col) {
        sqlite3_stmt* st = null;
        string q = format("PRAGMA table_info(%s);", table);
        if (sqlite3_prepare_v2(_db, q.toStringz(), -1, &st, null) != SQLITE_OK) return false;
        scope (exit) sqlite3_finalize(st);
        while (sqlite3_step(st) == SQLITE_ROW) {
            if (colText(st, 1).toLower() == col.toLower()) return true;
        }
        return false;
    }

    private static void safeRemoveFile(string p) nothrow {
        try { if (exists(p)) remove(p); } catch (Throwable) {}
    }

    private void migrateFromStarterSqliteLocked(string starterPath) {
        // Stage starter cartridge inside writable DB directory so SQLite ATTACH never
        // fails on ProtectSystem=strict read-only /usr/share mounts!
        string migTmp = _dbPath ~ ".starter_mig";
        try {
            if (exists(migTmp)) remove(migTmp);
            copy(starterPath, migTmp);
        } catch (Throwable) {
            return;
        }
        scope (exit) {
            safeRemoveFile(migTmp);
            safeRemoveFile(migTmp ~ "-wal");
            safeRemoveFile(migTmp ~ "-shm");
        }

        sqlite3_stmt* att = null;
        if (sqlite3_prepare_v2(_db, "ATTACH DATABASE ?1 AS base_cart;", -1, &att, null) != SQLITE_OK) return;
        sqlite3_bind_text(att, 1, migTmp.toStringz(), -1, SQLITE_TRANSIENT);
        bool attached = (sqlite3_step(att) == SQLITE_DONE);
        sqlite3_finalize(att);
        if (!attached) return;
        scope (exit) execSqlLocked("DETACH DATABASE base_cart;");

        execSqlLocked("PRAGMA foreign_keys = OFF;");
        scope (exit) execSqlLocked("PRAGMA foreign_keys = ON;");

        // Drop & recreate immutable factory knowledge tables so schema upgrades (e.g. v0.1.0 -> v0.2.0
        // cia402_supported on drive_profiles, al_or_cia_domain on drive_fault_codes) never hit column mismatches,
        // while strictly preserving user-mutable tables (lexicon_targets calibrations, lexicon_verbs, concept_aliases, macros).
        string prevVoice   = getMetaLocked("preferred_voice");
        string prevStation = getMetaLocked("weather_station");

        execSqlLocked(`
            DROP TABLE IF EXISTS main.drive_registers;
            DROP TABLE IF EXISTS main.drive_fault_codes;
            DROP TABLE IF EXISTS main.drive_wiring;
            DROP TABLE IF EXISTS main.commissioning_checklists;
            DROP TABLE IF EXISTS main.drive_profiles;
            DROP TABLE IF EXISTS main.causal_fault_rules;
            DROP TABLE IF EXISTS main.guarded_plan_defs;
            DROP TABLE IF EXISTS main.slot_templates;

            CREATE TABLE IF NOT EXISTS main.cartridge_meta (key TEXT PRIMARY KEY, value TEXT NOT NULL);
            CREATE TABLE main.drive_profiles (
                drive_id TEXT PRIMARY KEY, vendor_name TEXT NOT NULL, model_name TEXT NOT NULL,
                fieldbus_protocol TEXT NOT NULL, vendor_id_hex TEXT NOT NULL, product_code_hex TEXT NOT NULL,
                cia402_supported INTEGER NOT NULL DEFAULT 1, peak_current_obj TEXT NOT NULL,
                steps_per_rev_obj TEXT NOT NULL, controlword_obj TEXT NOT NULL, statusword_obj TEXT NOT NULL,
                error_code_obj TEXT NOT NULL, rxpdo_alignment_rule TEXT NOT NULL,
                power_cycle_latch_rule TEXT NOT NULL, nic_tuning_rule TEXT NOT NULL, commissioning_notes TEXT NOT NULL
            );
            CREATE TABLE main.drive_registers (
                drive_id TEXT NOT NULL, index_hex TEXT NOT NULL, subindex_hex TEXT NOT NULL,
                name TEXT NOT NULL, data_type TEXT NOT NULL, access TEXT NOT NULL,
                units TEXT NOT NULL, default_val TEXT NOT NULL, notes TEXT NOT NULL,
                PRIMARY KEY (drive_id, index_hex, subindex_hex)
            );
            CREATE TABLE main.drive_fault_codes (
                drive_id TEXT NOT NULL, error_code_int INTEGER NOT NULL, code_hex TEXT NOT NULL,
                al_or_cia_domain TEXT NOT NULL, short_name TEXT NOT NULL, severity TEXT NOT NULL,
                physical_cause TEXT NOT NULL, fix_steps TEXT NOT NULL, requires_repower INTEGER NOT NULL DEFAULT 0,
                PRIMARY KEY (drive_id, al_or_cia_domain, error_code_int)
            );
            CREATE TABLE main.drive_wiring (
                drive_id TEXT NOT NULL, subsystem TEXT NOT NULL, connector TEXT NOT NULL,
                pinout_summary TEXT NOT NULL, shield_and_dip_notes TEXT NOT NULL,
                PRIMARY KEY (drive_id, subsystem)
            );
            CREATE TABLE main.commissioning_checklists (
                drive_id TEXT NOT NULL, step_num INTEGER NOT NULL, phase TEXT NOT NULL,
                instruction TEXT NOT NULL, verify_tag_or_cmd TEXT NOT NULL,
                PRIMARY KEY (drive_id, step_num)
            );
            CREATE TABLE IF NOT EXISTS main.concept_aliases (
                alias_term TEXT PRIMARY KEY, concept_id TEXT NOT NULL,
                metaphone_pri TEXT NOT NULL, metaphone_sec TEXT NOT NULL,
                created_utc TEXT NOT NULL DEFAULT (datetime('now'))
            );
            CREATE TABLE IF NOT EXISTS main.persona_nuggets (
                id INTEGER PRIMARY KEY AUTOINCREMENT,
                trigger_patterns TEXT NOT NULL,
                spoken_nominal TEXT NOT NULL,
                display_note TEXT NOT NULL,
                append_fault_tail INTEGER NOT NULL DEFAULT 0,
                source_tag TEXT NOT NULL DEFAULT 'custom',
                is_user_defined INTEGER NOT NULL DEFAULT 0
            );
            CREATE TABLE main.causal_fault_rules (
                rule_id TEXT PRIMARY KEY, priority INTEGER NOT NULL, severity TEXT NOT NULL,
                symptom_expr TEXT NOT NULL, root_cause_code TEXT NOT NULL, upstream_check TEXT NOT NULL,
                suppressed_downstream_alarms TEXT NOT NULL, plain_english_diagnosis TEXT NOT NULL, remediation_cmd TEXT NOT NULL
            );
            CREATE TABLE main.guarded_plan_defs (
                atom_name TEXT PRIMARY KEY, category TEXT NOT NULL, requires_confirm INTEGER NOT NULL DEFAULT 0,
                confirm_window_ms INTEGER NOT NULL DEFAULT 5000, precondition_expr TEXT NOT NULL,
                invariant_expr TEXT NOT NULL, http_action_template TEXT NOT NULL,
                postcondition_expr TEXT NOT NULL, timeout_ms INTEGER NOT NULL DEFAULT 3000, description TEXT NOT NULL
            );
            CREATE TABLE main.slot_templates (
                template_id TEXT PRIMARY KEY, atom_name TEXT NOT NULL, pattern_syntax TEXT NOT NULL, example_phrase TEXT NOT NULL
            );
            DROP TABLE IF EXISTS main.hardware_bundles;
            CREATE TABLE main.hardware_bundles (
                bundle_id TEXT PRIMARY KEY,
                vendor_model TEXT NOT NULL,
                bus_kind TEXT NOT NULL,
                studio_kind TEXT NOT NULL,
                default_pulses_per_unit REAL NOT NULL DEFAULT 10000.0,
                default_steps_per_rev REAL NOT NULL DEFAULT 10000.0,
                default_current_ma INTEGER NOT NULL DEFAULT 3800,
                default_soft_min REAL NOT NULL DEFAULT 0.0,
                default_soft_max REAL NOT NULL DEFAULT 48.0,
                default_vel REAL NOT NULL DEFAULT 2.0,
                max_vel REAL NOT NULL DEFAULT 10.0,
                default_accel REAL NOT NULL DEFAULT 10.0,
                pdo_or_param_notes TEXT NOT NULL,
                interlock_summary TEXT NOT NULL,
                hmi_summary TEXT NOT NULL
            );
            CREATE TABLE IF NOT EXISTS main.standing_rules (
                id INTEGER PRIMARY KEY AUTOINCREMENT,
                rule_name TEXT NOT NULL,
                raw_source TEXT NOT NULL,
                enabled INTEGER NOT NULL DEFAULT 1,
                lhs_source TEXT NOT NULL,
                cmp_op TEXT NOT NULL,
                rhs_val REAL NOT NULL DEFAULT 1.0,
                hysteresis REAL NOT NULL DEFAULT 0.0,
                hold_ms INTEGER NOT NULL DEFAULT 0,
                cooldown_ms INTEGER NOT NULL DEFAULT 2000,
                one_shot INTEGER NOT NULL DEFAULT 0,
                action_kind TEXT NOT NULL,
                action_target TEXT NOT NULL DEFAULT '',
                action_val TEXT NOT NULL DEFAULT '',
                spoken_callout TEXT NOT NULL DEFAULT '',
                fire_count INTEGER NOT NULL DEFAULT 0,
                last_fired_utc TEXT NOT NULL DEFAULT '',
                created_utc TEXT NOT NULL DEFAULT (datetime('now'))
            );
            CREATE TABLE IF NOT EXISTS main.tactical_maneuvers (
                maneuver_id TEXT PRIMARY KEY,
                display_name TEXT NOT NULL,
                trigger_aliases TEXT NOT NULL,
                precondition_expr TEXT NOT NULL DEFAULT '1',
                description TEXT NOT NULL,
                is_user_defined INTEGER NOT NULL DEFAULT 0
            );
            CREATE TABLE IF NOT EXISTS main.maneuver_steps (
                maneuver_id TEXT NOT NULL,
                step_order INTEGER NOT NULL,
                step_op TEXT NOT NULL,
                target_ref TEXT NOT NULL DEFAULT '',
                param_str TEXT NOT NULL DEFAULT '',
                timeout_ms INTEGER NOT NULL DEFAULT 2000,
                PRIMARY KEY (maneuver_id, step_order),
                FOREIGN KEY (maneuver_id) REFERENCES tactical_maneuvers(maneuver_id) ON DELETE CASCADE
            );
            CREATE TABLE IF NOT EXISTS main.security_audit (
                id             INTEGER PRIMARY KEY AUTOINCREMENT,
                recorded_utc   TEXT NOT NULL DEFAULT (datetime('now')),
                event_kind     TEXT NOT NULL,
                origin         TEXT NOT NULL DEFAULT '',
                caller_pid     INTEGER NOT NULL DEFAULT 0,
                caller_uid     INTEGER NOT NULL DEFAULT -1,
                requested_tier TEXT NOT NULL DEFAULT '',
                granted        INTEGER NOT NULL DEFAULT 0,
                detail         TEXT NOT NULL DEFAULT ''
            );
        `);

        execSqlLocked("INSERT OR REPLACE INTO main.cartridge_meta SELECT * FROM base_cart.cartridge_meta;");
        if (prevVoice == "ryan" || prevVoice == "alan") {
            setMetaLocked("preferred_voice", prevVoice);
        }
        if (prevStation.length > 0 && prevStation != "NONE") {
            setMetaLocked("weather_station", prevStation);
        }
        execSqlLocked("INSERT OR REPLACE INTO main.drive_profiles SELECT * FROM base_cart.drive_profiles;");
        execSqlLocked("INSERT OR REPLACE INTO main.drive_registers SELECT * FROM base_cart.drive_registers;");
        execSqlLocked("INSERT OR REPLACE INTO main.drive_fault_codes SELECT * FROM base_cart.drive_fault_codes;");
        execSqlLocked("INSERT OR REPLACE INTO main.drive_wiring SELECT * FROM base_cart.drive_wiring;");
        execSqlLocked("INSERT OR REPLACE INTO main.commissioning_checklists SELECT * FROM base_cart.commissioning_checklists;");
        execSqlLocked("INSERT OR IGNORE  INTO main.concept_aliases SELECT * FROM base_cart.concept_aliases;");
        // Refresh factory persona_nuggets (is_user_defined=0) while strictly preserving user-added nuggets (is_user_defined=1)!
        execSqlLocked("DELETE FROM main.persona_nuggets WHERE is_user_defined = 0;");
        execSqlLocked("INSERT INTO main.persona_nuggets (trigger_patterns, spoken_nominal, display_note, append_fault_tail, source_tag, is_user_defined) " ~
                      "SELECT trigger_patterns, spoken_nominal, display_note, append_fault_tail, source_tag, 0 FROM base_cart.persona_nuggets WHERE is_user_defined = 0;");
        // Refresh hardware_bundles & factory tactical_maneuvers while strictly preserving standing_rules & user maneuvers!
        execSqlLocked("INSERT OR REPLACE INTO main.hardware_bundles SELECT * FROM base_cart.hardware_bundles;");
        execSqlLocked("DELETE FROM main.maneuver_steps WHERE maneuver_id IN (SELECT maneuver_id FROM main.tactical_maneuvers WHERE is_user_defined = 0);");
        execSqlLocked("DELETE FROM main.tactical_maneuvers WHERE is_user_defined = 0;");
        execSqlLocked("INSERT OR IGNORE INTO main.tactical_maneuvers SELECT * FROM base_cart.tactical_maneuvers WHERE is_user_defined = 0;");
        execSqlLocked("INSERT OR IGNORE INTO main.maneuver_steps SELECT * FROM base_cart.maneuver_steps WHERE maneuver_id IN (SELECT maneuver_id FROM base_cart.tactical_maneuvers WHERE is_user_defined = 0);");
        execSqlLocked("INSERT OR REPLACE INTO main.causal_fault_rules SELECT * FROM base_cart.causal_fault_rules;");
        execSqlLocked("INSERT OR REPLACE INTO main.guarded_plan_defs SELECT * FROM base_cart.guarded_plan_defs;");
        execSqlLocked("INSERT OR REPLACE INTO main.slot_templates SELECT * FROM base_cart.slot_templates;");
        execSqlLocked("INSERT OR IGNORE  INTO main.lexicon_targets SELECT * FROM base_cart.lexicon_targets;");
        execSqlLocked("INSERT OR IGNORE  INTO main.lexicon_verbs SELECT * FROM base_cart.lexicon_verbs;");
        setMetaLocked("schema_version", "3.4.1");
        setMetaLocked("package_version", "0.7.4");
        if (tableExistsLocked("phrase_vault")) {
            execSqlLocked("INSERT OR REPLACE INTO main.phrase_vault SELECT * FROM base_cart.phrase_vault;");
        }
    }

    bool checkpointTruncate() {
        synchronized (_mtx) {
            if (_db is null) return false;
            return execSqlLocked("PRAGMA wal_checkpoint(TRUNCATE);");
        }
    }

    bool finalizeImmutableStarter() {
        synchronized (_mtx) {
            if (_db is null) return false;
            return execSqlLocked("PRAGMA wal_checkpoint(TRUNCATE); PRAGMA journal_mode = DELETE;");
        }
    }

    const(CartridgeSnapshot)* snapshot() {
        synchronized (_mtx) {
            return _snap;
        }
    }

    private bool tableExistsLocked(string tname) {
        sqlite3_stmt* st = null;
        string q = "SELECT 1 FROM sqlite_master WHERE type='table' AND name=?1 LIMIT 1;";
        if (sqlite3_prepare_v2(_db, q.toStringz(), -1, &st, null) != SQLITE_OK) return false;
        scope (exit) sqlite3_finalize(st);
        sqlite3_bind_text(st, 1, tname.toStringz(), -1, SQLITE_TRANSIENT);
        return sqlite3_step(st) == SQLITE_ROW;
    }

    private bool execSqlLocked(string sql) {
        if (_db is null) return false;
        char* errMsg = null;
        int rc = sqlite3_exec(_db, sql.toStringz(), null, null, &errMsg);
        if (errMsg !is null) sqlite3_free(errMsg);
        return rc == SQLITE_OK;
    }

    private void reloadSnapshotLocked() {
        auto next = new CartridgeSnapshot();
        if (_db is null) {
            _snap = next;
            return;
        }

        // 1. drive_profiles
        {
            sqlite3_stmt* st = null;
            string q = "SELECT drive_id, vendor_name, model_name, fieldbus_protocol, vendor_id_hex, product_code_hex, " ~
                       "cia402_supported, peak_current_obj, steps_per_rev_obj, controlword_obj, statusword_obj, error_code_obj, " ~
                       "rxpdo_alignment_rule, power_cycle_latch_rule, nic_tuning_rule, commissioning_notes " ~
                       "FROM drive_profiles ORDER BY drive_id ASC;";
            if (sqlite3_prepare_v2(_db, q.toStringz(), -1, &st, null) == SQLITE_OK) {
                scope (exit) sqlite3_finalize(st);
                while (sqlite3_step(st) == SQLITE_ROW && next.numDrives < next.drives.length) {
                    auto d = &next.drives[next.numDrives++];
                    copyFixed(d.driveId,             colText(st, 0));
                    copyFixed(d.vendorName,          colText(st, 1));
                    copyFixed(d.modelName,           colText(st, 2));
                    copyFixed(d.protocol,            colText(st, 3));
                    copyFixed(d.vendorHex,           colText(st, 4));
                    copyFixed(d.productHex,          colText(st, 5));
                    d.cia402 = sqlite3_column_int(st, 6);
                    copyFixed(d.peakCurrentObj,      colText(st, 7));
                    copyFixed(d.stepsPerRevObj,      colText(st, 8));
                    copyFixed(d.controlwordObj,      colText(st, 9));
                    copyFixed(d.statuswordObj,       colText(st, 10));
                    copyFixed(d.errorCodeObj,        colText(st, 11));
                    copyFixed(d.rxpdoAlignmentRule,  colText(st, 12));
                    copyFixed(d.powerCycleLatchRule, colText(st, 13));
                    copyFixed(d.nicTuningRule,       colText(st, 14));
                    copyFixed(d.commissioningNotes,  colText(st, 15));
                }
            }
        }

        // 2. drive_registers
        if (tableExistsLocked("drive_registers")) {
            sqlite3_stmt* st = null;
            string q = "SELECT drive_id, index_hex, subindex_hex, name, data_type, access, units, default_val, notes " ~
                       "FROM drive_registers ORDER BY drive_id ASC, index_hex ASC, subindex_hex ASC;";
            if (sqlite3_prepare_v2(_db, q.toStringz(), -1, &st, null) == SQLITE_OK) {
                scope (exit) sqlite3_finalize(st);
                while (sqlite3_step(st) == SQLITE_ROW && next.numRegisters < next.registers.length) {
                    auto r = &next.registers[next.numRegisters++];
                    copyFixed(r.driveId,     colText(st, 0));
                    copyFixed(r.indexHex,    colText(st, 1));
                    copyFixed(r.subindexHex, colText(st, 2));
                    copyFixed(r.name,        colText(st, 3));
                    copyFixed(r.dataType,    colText(st, 4));
                    copyFixed(r.access,      colText(st, 5));
                    copyFixed(r.units,       colText(st, 6));
                    copyFixed(r.defaultVal,  colText(st, 7));
                    copyFixed(r.notes,       colText(st, 8));
                }
            }
        }

        // 3. drive_fault_codes
        if (tableExistsLocked("drive_fault_codes")) {
            sqlite3_stmt* st = null;
            string q = "SELECT drive_id, error_code_int, code_hex, al_or_cia_domain, short_name, severity, physical_cause, fix_steps, requires_repower " ~
                       "FROM drive_fault_codes ORDER BY drive_id ASC, error_code_int ASC;";
            if (sqlite3_prepare_v2(_db, q.toStringz(), -1, &st, null) == SQLITE_OK) {
                scope (exit) sqlite3_finalize(st);
                while (sqlite3_step(st) == SQLITE_ROW && next.numFaultCodes < next.faultCodes.length) {
                    auto f = &next.faultCodes[next.numFaultCodes++];
                    copyFixed(f.driveId,       colText(st, 0));
                    f.errorCodeInt = sqlite3_column_int(st, 1);
                    copyFixed(f.codeHex,       colText(st, 2));
                    copyFixed(f.domain,        colText(st, 3));
                    copyFixed(f.shortName,     colText(st, 4));
                    copyFixed(f.severity,      colText(st, 5));
                    copyFixed(f.physicalCause, colText(st, 6));
                    copyFixed(f.fixSteps,      colText(st, 7));
                    f.requiresRepower = sqlite3_column_int(st, 8);
                }
            }
        }

        // 4. drive_wiring
        if (tableExistsLocked("drive_wiring")) {
            sqlite3_stmt* st = null;
            string q = "SELECT drive_id, subsystem, connector, pinout_summary, shield_and_dip_notes " ~
                       "FROM drive_wiring ORDER BY drive_id ASC, subsystem ASC;";
            if (sqlite3_prepare_v2(_db, q.toStringz(), -1, &st, null) == SQLITE_OK) {
                scope (exit) sqlite3_finalize(st);
                while (sqlite3_step(st) == SQLITE_ROW && next.numWiring < next.wiring.length) {
                    auto w = &next.wiring[next.numWiring++];
                    copyFixed(w.driveId,       colText(st, 0));
                    copyFixed(w.subsystem,     colText(st, 1));
                    copyFixed(w.connector,     colText(st, 2));
                    copyFixed(w.pinoutSummary, colText(st, 3));
                    copyFixed(w.shieldNotes,   colText(st, 4));
                }
            }
        }

        // 5. commissioning_checklists
        if (tableExistsLocked("commissioning_checklists")) {
            sqlite3_stmt* st = null;
            string q = "SELECT drive_id, step_num, phase, instruction, verify_tag_or_cmd " ~
                       "FROM commissioning_checklists ORDER BY drive_id ASC, step_num ASC;";
            if (sqlite3_prepare_v2(_db, q.toStringz(), -1, &st, null) == SQLITE_OK) {
                scope (exit) sqlite3_finalize(st);
                while (sqlite3_step(st) == SQLITE_ROW && next.numChecklists < next.checklists.length) {
                    auto c = &next.checklists[next.numChecklists++];
                    copyFixed(c.driveId,        colText(st, 0));
                    c.stepNum = sqlite3_column_int(st, 1);
                    copyFixed(c.phase,          colText(st, 2));
                    copyFixed(c.instruction,    colText(st, 3));
                    copyFixed(c.verifyTagOrCmd, colText(st, 4));
                }
            }
        }

        // 6. concept_aliases
        if (tableExistsLocked("concept_aliases")) {
            sqlite3_stmt* st = null;
            string q = "SELECT alias_term, concept_id FROM concept_aliases ORDER BY length(alias_term) DESC, alias_term ASC;";
            if (sqlite3_prepare_v2(_db, q.toStringz(), -1, &st, null) == SQLITE_OK) {
                scope (exit) sqlite3_finalize(st);
                while (sqlite3_step(st) == SQLITE_ROW && next.numConceptAliases < next.conceptAliases.length) {
                    auto a = &next.conceptAliases[next.numConceptAliases++];
                    string term = colText(st, 0);
                    MetaphoneKey mk = doubleMetaphone(term);
                    copyFixed(a.aliasTerm,    term);
                    copyFixed(a.conceptId,    colText(st, 1));
                    copyFixed(a.metaphonePri, mk.priSlice());
                    copyFixed(a.metaphoneSec, mk.secSlice());
                }
            }
        }

        // 7. causal_fault_rules
        {
            sqlite3_stmt* st = null;
            string q = "SELECT rule_id, priority, severity, symptom_expr, root_cause_code, upstream_check, " ~
                       "suppressed_downstream_alarms, plain_english_diagnosis, remediation_cmd " ~
                       "FROM causal_fault_rules ORDER BY priority ASC, rule_id ASC;";
            if (sqlite3_prepare_v2(_db, q.toStringz(), -1, &st, null) == SQLITE_OK) {
                scope (exit) sqlite3_finalize(st);
                while (sqlite3_step(st) == SQLITE_ROW && next.numCausalRules < next.causalRules.length) {
                    auto r = &next.causalRules[next.numCausalRules++];
                    copyFixed(r.ruleId,         colText(st, 0));
                    r.priority = sqlite3_column_int(st, 1);
                    copyFixed(r.severity,       colText(st, 2));
                    copyFixed(r.symptomExpr,    colText(st, 3));
                    copyFixed(r.rootCauseCode,  colText(st, 4));
                    copyFixed(r.upstreamCheck,  colText(st, 5));
                    copyFixed(r.suppressedCsv,  colText(st, 6));
                    copyFixed(r.diagnosis,      colText(st, 7));
                    copyFixed(r.remediationCmd, colText(st, 8));
                }
            }
        }

        // 8. guarded_plan_defs
        {
            sqlite3_stmt* st = null;
            string q = "SELECT atom_name, category, requires_confirm, confirm_window_ms, precondition_expr, " ~
                       "invariant_expr, http_action_template, postcondition_expr, timeout_ms, description " ~
                       "FROM guarded_plan_defs ORDER BY atom_name ASC;";
            if (sqlite3_prepare_v2(_db, q.toStringz(), -1, &st, null) == SQLITE_OK) {
                scope (exit) sqlite3_finalize(st);
                while (sqlite3_step(st) == SQLITE_ROW && next.numPlans < next.plans.length) {
                    auto p = &next.plans[next.numPlans++];
                    copyFixed(p.atomName,           colText(st, 0));
                    copyFixed(p.category,           colText(st, 1));
                    p.requiresConfirm = sqlite3_column_int(st, 2);
                    p.confirmWindowMs = sqlite3_column_int(st, 3);
                    copyFixed(p.preconditionExpr,   colText(st, 4));
                    copyFixed(p.invariantExpr,      colText(st, 5));
                    copyFixed(p.httpActionTemplate, colText(st, 6));
                    copyFixed(p.postconditionExpr,  colText(st, 7));
                    p.timeoutMs = sqlite3_column_int(st, 8);
                    copyFixed(p.description,        colText(st, 9));
                }
            }
        }

        // 9. lexicon_targets
        {
            sqlite3_stmt* st = null;
            string q = "SELECT target_id, canonical_name, spoken_alias, studio_axis_prefix, motion_axis_prefix, " ~
                       "drive_id, unit_mode, ppi_num, ppi_den, zero_offset_pulses, soft_min_num, soft_min_den, " ~
                       "soft_max_num, soft_max_den, max_handsfree_jog_thou, calibrated_at_utc " ~
                       "FROM lexicon_targets ORDER BY target_id ASC;";
            if (sqlite3_prepare_v2(_db, q.toStringz(), -1, &st, null) == SQLITE_OK) {
                scope (exit) sqlite3_finalize(st);
                while (sqlite3_step(st) == SQLITE_ROW && next.numTargets < next.targets.length) {
                    auto t = &next.targets[next.numTargets++];
                    string spAlias = colText(st, 2);
                    MetaphoneKey mk = doubleMetaphone(spAlias);
                    copyFixed(t.targetId,         colText(st, 0));
                    copyFixed(t.canonicalName,    colText(st, 1));
                    copyFixed(t.spokenAlias,      spAlias);
                    copyFixed(t.metaphonePri,     mk.priSlice());
                    copyFixed(t.metaphoneSec,     mk.secSlice());
                    copyFixed(t.studioAxisPrefix, colText(st, 3));
                    copyFixed(t.motionAxisPrefix, colText(st, 4));
                    copyFixed(t.driveId,          colText(st, 5));
                    copyFixed(t.unitMode,         colText(st, 6));
                    t.ppiNum              = sqlite3_column_int64(st, 7);
                    t.ppiDen              = sqlite3_column_int64(st, 8);
                    t.zeroOffsetPulses    = sqlite3_column_int64(st, 9);
                    t.softMinNum          = sqlite3_column_int64(st, 10);
                    t.softMinDen          = sqlite3_column_int64(st, 11);
                    t.softMaxNum          = sqlite3_column_int64(st, 12);
                    t.softMaxDen          = sqlite3_column_int64(st, 13);
                    t.maxHandsfreeJogThou = sqlite3_column_int(st, 14);
                    copyFixed(t.calibratedAtUtc,  colText(st, 15));
                }
            }
        }

        // 10. lexicon_verbs
        {
            sqlite3_stmt* st = null;
            string q = "SELECT phrase, atom_name, direction_sign, learned_user " ~
                       "FROM lexicon_verbs ORDER BY length(phrase) DESC, phrase ASC;";
            if (sqlite3_prepare_v2(_db, q.toStringz(), -1, &st, null) == SQLITE_OK) {
                scope (exit) sqlite3_finalize(st);
                while (sqlite3_step(st) == SQLITE_ROW && next.numVerbs < next.verbs.length) {
                    auto v = &next.verbs[next.numVerbs++];
                    string ph = colText(st, 0);
                    MetaphoneKey mk = doubleMetaphone(ph);
                    copyFixed(v.phrase,       ph);
                    copyFixed(v.atomName,     colText(st, 1));
                    v.directionSign = sqlite3_column_int(st, 2);
                    copyFixed(v.metaphonePri, mk.priSlice());
                    copyFixed(v.metaphoneSec, mk.secSlice());
                    v.learnedUser   = sqlite3_column_int(st, 3);
                }
            }
        }

        // 11. macros & macro_steps
        {
            sqlite3_stmt* st = null;
            string q = "SELECT macro_name, description FROM macros ORDER BY macro_name ASC;";
            if (sqlite3_prepare_v2(_db, q.toStringz(), -1, &st, null) == SQLITE_OK) {
                scope (exit) sqlite3_finalize(st);
                while (sqlite3_step(st) == SQLITE_ROW && next.numMacros < next.macros.length) {
                    auto m = &next.macros[next.numMacros++];
                    string mn = colText(st, 0);
                    copyFixed(m.macroName,   mn);
                    copyFixed(m.description, colText(st, 1));

                    sqlite3_stmt* st2 = null;
                    string q2 = "SELECT step_order, atom_name, target_name, val_num, val_den " ~
                                "FROM macro_steps WHERE macro_name=?1 ORDER BY step_order ASC;";
                    if (sqlite3_prepare_v2(_db, q2.toStringz(), -1, &st2, null) == SQLITE_OK) {
                        scope (exit) sqlite3_finalize(st2);
                        sqlite3_bind_text(st2, 1, mn.toStringz(), -1, SQLITE_TRANSIENT);
                        while (sqlite3_step(st2) == SQLITE_ROW && m.numSteps < m.steps.length) {
                            auto s = &m.steps[m.numSteps++];
                            s.stepOrder = sqlite3_column_int(st2, 0);
                            copyFixed(s.atomName,   colText(st2, 1));
                            copyFixed(s.targetName, colText(st2, 2));
                            s.valNum = sqlite3_column_int64(st2, 3);
                            s.valDen = sqlite3_column_int64(st2, 4);
                        }
                    }
                }
            }
        }

        // 12. persona_nuggets (user-defined first so custom triggers override factory defaults if overlapping)
        if (tableExistsLocked("persona_nuggets")) {
            sqlite3_stmt* st = null;
            string q = "SELECT id, trigger_patterns, spoken_nominal, display_note, append_fault_tail, source_tag, is_user_defined " ~
                       "FROM persona_nuggets ORDER BY is_user_defined DESC, id ASC;";
            if (sqlite3_prepare_v2(_db, q.toStringz(), -1, &st, null) == SQLITE_OK) {
                scope (exit) sqlite3_finalize(st);
                while (sqlite3_step(st) == SQLITE_ROW && next.numNuggets < next.nuggets.length) {
                    auto n = &next.nuggets[next.numNuggets++];
                    n.id = sqlite3_column_int(st, 0);
                    copyFixed(n.triggerPatterns, colText(st, 1).toLower());
                    copyFixed(n.spokenNominal,   colText(st, 2));
                    copyFixed(n.displayNote,     colText(st, 3));
                    n.appendFaultTail = sqlite3_column_int(st, 4);
                    copyFixed(n.sourceTag,       colText(st, 5));
                    n.isUserDefined   = sqlite3_column_int(st, 6);
                }
            }
        }

        // 13. hardware_bundles
        if (tableExistsLocked("hardware_bundles")) {
            sqlite3_stmt* st = null;
            string q = "SELECT bundle_id, vendor_model, bus_kind, studio_kind, default_pulses_per_unit, default_steps_per_rev, " ~
                       "default_current_ma, default_soft_min, default_soft_max, default_vel, max_vel, default_accel, " ~
                       "pdo_or_param_notes, interlock_summary, hmi_summary " ~
                       "FROM hardware_bundles ORDER BY bundle_id ASC;";
            if (sqlite3_prepare_v2(_db, q.toStringz(), -1, &st, null) == SQLITE_OK) {
                scope (exit) sqlite3_finalize(st);
                while (sqlite3_step(st) == SQLITE_ROW && next.numHardwareBundles < next.hardwareBundles.length) {
                    auto b = &next.hardwareBundles[next.numHardwareBundles++];
                    copyFixed(b.bundleId,         colText(st, 0));
                    copyFixed(b.vendorModel,      colText(st, 1));
                    copyFixed(b.busKind,          colText(st, 2));
                    copyFixed(b.studioKind,       colText(st, 3));
                    b.defaultPulsesPerUnit = sqlite3_column_double(st, 4);
                    b.defaultStepsPerRev   = sqlite3_column_double(st, 5);
                    b.defaultCurrentMa     = sqlite3_column_int(st, 6);
                    b.defaultSoftMin       = sqlite3_column_double(st, 7);
                    b.defaultSoftMax       = sqlite3_column_double(st, 8);
                    b.defaultVel           = sqlite3_column_double(st, 9);
                    b.maxVel               = sqlite3_column_double(st, 10);
                    b.defaultAccel         = sqlite3_column_double(st, 11);
                    copyFixed(b.pdoOrParamNotes,  colText(st, 12));
                    copyFixed(b.interlockSummary, colText(st, 13));
                    copyFixed(b.hmiSummary,       colText(st, 14));
                }
            }
        }

        // 14. standing_rules
        if (tableExistsLocked("standing_rules")) {
            sqlite3_stmt* st = null;
            string q = "SELECT id, rule_name, raw_source, enabled, lhs_source, cmp_op, rhs_val, hysteresis, " ~
                       "hold_ms, cooldown_ms, one_shot, action_kind, action_target, action_val, spoken_callout, " ~
                       "fire_count, last_fired_utc, join_op, lhs_source_2, cmp_op_2, rhs_val_2, hysteresis_2, rule_tier, " ~
                       "guard_lhs_1, guard_op_1, guard_rhs_1, guard_lhs_2, guard_op_2, guard_rhs_2, bdd_status, bdd_nodes, bdd_us " ~
                       "FROM standing_rules ORDER BY id ASC;";
            if (sqlite3_prepare_v2(_db, q.toStringz(), -1, &st, null) == SQLITE_OK) {
                scope (exit) sqlite3_finalize(st);
                while (sqlite3_step(st) == SQLITE_ROW && next.numStandingRules < next.standingRules.length) {
                    auto r = &next.standingRules[next.numStandingRules++];
                    r.id = sqlite3_column_int(st, 0);
                    copyFixed(r.ruleName,      colText(st, 1));
                    copyFixed(r.rawSource,     colText(st, 2));
                    r.enabled = sqlite3_column_int(st, 3);
                    copyFixed(r.lhsSource,     colText(st, 4));
                    copyFixed(r.cmpOp,         colText(st, 5));
                    r.rhsVal     = sqlite3_column_double(st, 6);
                    r.hysteresis = sqlite3_column_double(st, 7);
                    r.holdMs     = sqlite3_column_int(st, 8);
                    r.cooldownMs = sqlite3_column_int(st, 9);
                    r.oneShot    = sqlite3_column_int(st, 10);
                    copyFixed(r.actionKind,    colText(st, 11));
                    copyFixed(r.actionTarget,  colText(st, 12));
                    copyFixed(r.actionVal,     colText(st, 13));
                    copyFixed(r.spokenCallout, colText(st, 14));
                    r.fireCount  = sqlite3_column_int(st, 15);
                    copyFixed(r.lastFiredUtc,  colText(st, 16));
                    copyFixed(r.joinOp,        colText(st, 17));
                    copyFixed(r.lhsSource2,    colText(st, 18));
                    copyFixed(r.cmpOp2,        colText(st, 19));
                    r.rhsVal2     = sqlite3_column_double(st, 20);
                    r.hysteresis2 = sqlite3_column_double(st, 21);
                    string rt     = colText(st, 22);
                    copyFixed(r.ruleTier,      rt.length ? rt : "EXEC_20HZ_WATCH");
                    copyFixed(r.guardLhs1,     colText(st, 23));
                    copyFixed(r.guardOp1,      colText(st, 24));
                    r.guardRhs1   = sqlite3_column_double(st, 25);
                    copyFixed(r.guardLhs2,     colText(st, 26));
                    copyFixed(r.guardOp2,      colText(st, 27));
                    r.guardRhs2   = sqlite3_column_double(st, 28);
                    string bs     = colText(st, 29);
                    copyFixed(r.bddStatus,     bs.length ? bs : "BDD_PROVEN_SAFE");
                    r.bddNodes    = sqlite3_column_int(st, 30);
                    r.bddUs       = sqlite3_column_double(st, 31);
                }
            }
        }

        // 15. tactical_maneuvers & maneuver_steps
        if (tableExistsLocked("tactical_maneuvers")) {
            sqlite3_stmt* st = null;
            string q = "SELECT maneuver_id, display_name, trigger_aliases, precondition_expr, description, is_user_defined " ~
                       "FROM tactical_maneuvers ORDER BY is_user_defined DESC, maneuver_id ASC;";
            if (sqlite3_prepare_v2(_db, q.toStringz(), -1, &st, null) == SQLITE_OK) {
                scope (exit) sqlite3_finalize(st);
                while (sqlite3_step(st) == SQLITE_ROW && next.numManeuvers < next.maneuvers.length) {
                    auto m = &next.maneuvers[next.numManeuvers++];
                    string mid = colText(st, 0);
                    copyFixed(m.maneuverId,       mid);
                    copyFixed(m.displayName,      colText(st, 1));
                    copyFixed(m.triggerAliases,   colText(st, 2).toLower());
                    copyFixed(m.preconditionExpr, colText(st, 3));
                    copyFixed(m.description,      colText(st, 4));
                    m.isUserDefined = sqlite3_column_int(st, 5);

                    if (tableExistsLocked("maneuver_steps")) {
                        sqlite3_stmt* st2 = null;
                        string q2 = "SELECT step_order, step_op, target_ref, param_str, timeout_ms " ~
                                    "FROM maneuver_steps WHERE maneuver_id=?1 ORDER BY step_order ASC;";
                        if (sqlite3_prepare_v2(_db, q2.toStringz(), -1, &st2, null) == SQLITE_OK) {
                            scope (exit) sqlite3_finalize(st2);
                            sqlite3_bind_text(st2, 1, mid.toStringz(), -1, SQLITE_TRANSIENT);
                            while (sqlite3_step(st2) == SQLITE_ROW && m.numSteps < m.steps.length) {
                                auto s = &m.steps[m.numSteps++];
                                s.stepOrder = sqlite3_column_int(st2, 0);
                                copyFixed(s.stepOp,    colText(st2, 1));
                                copyFixed(s.targetRef, colText(st2, 2));
                                copyFixed(s.paramStr,  colText(st2, 3));
                                s.timeoutMs = sqlite3_column_int(st2, 4);
                            }
                        }
                    }
                }
            }
        }

        // 16. safety_contracts (v0.6.0 ROBDD formal safety invariants)
        if (tableExistsLocked("safety_contracts")) {
            sqlite3_stmt* st = null;
            string q = "SELECT contract_id, hazard_expr, spoken_hazard, " ~
                       "preferred_guard_var, preferred_guard_val, preferred_guard_tag, preferred_guard_spoken, " ~
                       "secondary_guard_var, secondary_guard_val, secondary_guard_tag, secondary_guard_spoken, enabled " ~
                       "FROM safety_contracts ORDER BY contract_id ASC;";
            if (sqlite3_prepare_v2(_db, q.toStringz(), -1, &st, null) == SQLITE_OK) {
                scope (exit) sqlite3_finalize(st);
                while (sqlite3_step(st) == SQLITE_ROW && next.numSafetyContracts < next.safetyContracts.length) {
                    auto sc = &next.safetyContracts[next.numSafetyContracts++];
                    copyFixed(sc.contractId,           colText(st, 0));
                    copyFixed(sc.hazardExpr,           colText(st, 1));
                    copyFixed(sc.spokenHazard,         colText(st, 2));
                    copyFixed(sc.preferredGuardVar,    colText(st, 3));
                    sc.preferredGuardVal = sqlite3_column_int(st, 4);
                    copyFixed(sc.preferredGuardTag,    colText(st, 5));
                    copyFixed(sc.preferredGuardSpoken, colText(st, 6));
                    copyFixed(sc.secondaryGuardVar,    colText(st, 7));
                    sc.secondaryGuardVal = sqlite3_column_int(st, 8);
                    copyFixed(sc.secondaryGuardTag,    colText(st, 9));
                    copyFixed(sc.secondaryGuardSpoken, colText(st, 10));
                    sc.enabled = sqlite3_column_int(st, 11);
                }
            }
        }

        // 17. behavior_trees (v0.6.0 FlatBTNode[64] pre-order bytecode blobs)
        if (tableExistsLocked("behavior_trees")) {
            sqlite3_stmt* st = null;
            string q = "SELECT tree_id, display_name, trigger_aliases, description, is_user_defined, " ~
                       "bdd_status, num_nodes, nodes_blob, num_args, args_blob " ~
                       "FROM behavior_trees ORDER BY is_user_defined DESC, tree_id ASC;";
            if (sqlite3_prepare_v2(_db, q.toStringz(), -1, &st, null) == SQLITE_OK) {
                scope (exit) sqlite3_finalize(st);
                while (sqlite3_step(st) == SQLITE_ROW && next.numBehaviorTrees < next.behaviorTrees.length) {
                    auto bt = &next.behaviorTrees[next.numBehaviorTrees++];
                    copyFixed(bt.treeId,         colText(st, 0));
                    copyFixed(bt.displayName,    colText(st, 1));
                    copyFixed(bt.triggerAliases, colText(st, 2).toLower());
                    copyFixed(bt.description,    colText(st, 3));
                    bt.isUserDefined = sqlite3_column_int(st, 4);
                    copyFixed(bt.bddStatus,      colText(st, 5));

                    int nNodes = sqlite3_column_int(st, 6);
                    if (nNodes > cast(int)MAX_BT_NODES) nNodes = cast(int)MAX_BT_NODES;
                    if (nNodes < 0) nNodes = 0;
                    const(void)* nPtr = sqlite3_column_blob(st, 7);
                    int nBytes = sqlite3_column_bytes(st, 7);
                    if (nPtr !is null && nNodes > 0 && cast(size_t)nBytes >= cast(size_t)nNodes * FlatBTNode.sizeof) {
                        memcpy(bt.nodes.ptr, nPtr, cast(size_t)nNodes * FlatBTNode.sizeof);
                        bt.numNodes = cast(ushort)nNodes;
                    }

                    int nArgs = sqlite3_column_int(st, 8);
                    if (nArgs > cast(int)MAX_BT_ARGS) nArgs = cast(int)MAX_BT_ARGS;
                    if (nArgs < 0) nArgs = 0;
                    const(void)* aPtr = sqlite3_column_blob(st, 9);
                    int aBytes = sqlite3_column_bytes(st, 9);
                    size_t argSlotBytes = bt.args[0].sizeof;
                    if (aPtr !is null && nArgs > 0 && cast(size_t)aBytes >= cast(size_t)nArgs * argSlotBytes) {
                        memcpy(bt.args.ptr, aPtr, cast(size_t)nArgs * argSlotBytes);
                        bt.numArgs = cast(ubyte)nArgs;
                    }
                }
            }
        }

        // 18. v0.7.0 paired_studios, remote_callables & remote_tags
        if (tableExistsLocked("paired_studios")) {
            sqlite3_stmt* st = null;
            string q = "SELECT p.station_id, p.alias, p.endpoint_url, p.hmac_secret, p.last_seen_ms, p.is_default, " ~
                       "(SELECT COUNT(*) FROM remote_callables c WHERE c.station_id = p.station_id), " ~
                       "(SELECT COUNT(*) FROM remote_tags t WHERE t.station_id = p.station_id) " ~
                       "FROM paired_studios p ORDER BY p.is_default DESC, p.alias ASC;";
            if (sqlite3_prepare_v2(_db, q.toStringz(), -1, &st, null) == SQLITE_OK) {
                scope (exit) sqlite3_finalize(st);
                while (sqlite3_step(st) == SQLITE_ROW && next.numPairedStudios < next.pairedStudios.length) {
                    auto ps = &next.pairedStudios[next.numPairedStudios++];
                    copyFixed(ps.stationId,   colText(st, 0));
                    copyFixed(ps.aliasName,   colText(st, 1).toLower());
                    copyFixed(ps.endpointUrl, colText(st, 2));
                    copyFixed(ps.hmacSecret,  colText(st, 3));
                    ps.lastSeenMs    = sqlite3_column_int64(st, 4);
                    ps.isDefault     = sqlite3_column_int(st, 5);
                    ps.callableCount = sqlite3_column_int(st, 6);
                    ps.tagCount      = sqlite3_column_int(st, 7);
                }
            }
        }
        if (tableExistsLocked("remote_callables")) {
            sqlite3_stmt* st = null;
            string q = "SELECT c.station_id, COALESCE(p.alias, ''), c.block_name, c.execution_class, c.bob_min_tier, " ~
                       "c.require_confirm, c.spoken_alias, c.params_json, c.description " ~
                       "FROM remote_callables c LEFT JOIN paired_studios p ON p.station_id = c.station_id " ~
                       "ORDER BY COALESCE(p.is_default, 0) DESC, c.station_id ASC, c.block_name ASC;";
            if (sqlite3_prepare_v2(_db, q.toStringz(), -1, &st, null) == SQLITE_OK) {
                scope (exit) sqlite3_finalize(st);
                while (sqlite3_step(st) == SQLITE_ROW && next.numRemoteCallables < next.remoteCallables.length) {
                    auto rc = &next.remoteCallables[next.numRemoteCallables++];
                    copyFixed(rc.stationId,      colText(st, 0));
                    copyFixed(rc.stationAlias,   colText(st, 1).toLower());
                    copyFixed(rc.blockName,      colText(st, 2));
                    copyFixed(rc.executionClass, colText(st, 3));
                    rc.bobMinTier     = sqlite3_column_int(st, 4);
                    rc.requireConfirm = sqlite3_column_int(st, 5);
                    copyFixed(rc.spokenAlias,    colText(st, 6));
                    copyFixed(rc.paramsJson,     colText(st, 7));
                    copyFixed(rc.description,    colText(st, 8));
                }
            }
        }
        if (tableExistsLocked("remote_tags")) {
            sqlite3_stmt* st = null;
            string q = "SELECT t.station_id, COALESCE(p.alias, ''), t.tag_key, t.var_type, t.bob_exposure, t.bob_min_tier, t.description " ~
                       "FROM remote_tags t LEFT JOIN paired_studios p ON p.station_id = t.station_id " ~
                       "ORDER BY COALESCE(p.is_default, 0) DESC, t.station_id ASC, t.tag_key ASC;";
            if (sqlite3_prepare_v2(_db, q.toStringz(), -1, &st, null) == SQLITE_OK) {
                scope (exit) sqlite3_finalize(st);
                while (sqlite3_step(st) == SQLITE_ROW && next.numRemoteTags < next.remoteTags.length) {
                    auto rt = &next.remoteTags[next.numRemoteTags++];
                    copyFixed(rt.stationId,    colText(st, 0));
                    copyFixed(rt.stationAlias, colText(st, 1).toLower());
                    copyFixed(rt.tagKey,       colText(st, 2));
                    copyFixed(rt.varType,      colText(st, 3));
                    copyFixed(rt.bobExposure,  colText(st, 4));
                    rt.bobMinTier = sqlite3_column_int(st, 5);
                    copyFixed(rt.description,  colText(st, 6));
                }
            }
        }
        if (tableExistsLocked("custom_decks")) {
            sqlite3_stmt* st = null;
            string q = "SELECT deck_id, display_name, spoken_alias, description FROM custom_decks ORDER BY deck_id ASC;";
            if (sqlite3_prepare_v2(_db, q.toStringz(), -1, &st, null) == SQLITE_OK) {
                scope (exit) sqlite3_finalize(st);
                while (sqlite3_step(st) == SQLITE_ROW && next.numCustomDecks < next.customDecks.length) {
                    auto cd = &next.customDecks[next.numCustomDecks++];
                    copyFixed(cd.deckId,      colText(st, 0).toLower());
                    copyFixed(cd.displayName, colText(st, 1));
                    copyFixed(cd.spokenAlias, colText(st, 2));
                    copyFixed(cd.description, colText(st, 3));
                }
            }
        }
        if (tableExistsLocked("custom_deck_items")) {
            sqlite3_stmt* st = null;
            string q = "SELECT deck_id, slot_order, station_alias, item_kind, target_ref, label_override, params_json " ~
                       "FROM custom_deck_items ORDER BY deck_id ASC, slot_order ASC, target_ref ASC;";
            if (sqlite3_prepare_v2(_db, q.toStringz(), -1, &st, null) == SQLITE_OK) {
                scope (exit) sqlite3_finalize(st);
                while (sqlite3_step(st) == SQLITE_ROW && next.numCustomDeckItems < next.customDeckItems.length) {
                    auto ci = &next.customDeckItems[next.numCustomDeckItems++];
                    copyFixed(ci.deckId,        colText(st, 0).toLower());
                    ci.slotOrder = sqlite3_column_int(st, 1);
                    copyFixed(ci.stationAlias,  colText(st, 2).toLower());
                    copyFixed(ci.itemKind,      colText(st, 3).toUpper());
                    copyFixed(ci.targetRef,     colText(st, 4));
                    copyFixed(ci.labelOverride, colText(st, 5));
                    copyFixed(ci.paramsJson,    colText(st, 6));
                }
            }
        }

        string pv = getMetaLocked("preferred_voice").strip().toLower();
        copyFixed(next.preferredVoice, (pv == "ryan") ? "ryan" : "alan");

        _snap = next;
    }

    private bool setMetaLocked(string key, string val) {
        if (_db is null) return false;
        execSqlLocked("CREATE TABLE IF NOT EXISTS cartridge_meta (key TEXT PRIMARY KEY, value TEXT NOT NULL);");
        sqlite3_stmt* st = null;
        if (sqlite3_prepare_v2(_db, "INSERT OR REPLACE INTO cartridge_meta (key, value) VALUES (?1, ?2);", -1, &st, null) != SQLITE_OK) {
            return false;
        }
        scope (exit) sqlite3_finalize(st);
        sqlite3_bind_text(st, 1, key.toStringz(), -1, SQLITE_TRANSIENT);
        sqlite3_bind_text(st, 2, val.toStringz(), -1, SQLITE_TRANSIENT);
        return sqlite3_step(st) == SQLITE_DONE;
    }

    string getPreferredVoice() {
        auto s = snapshot();
        auto v = cstrSlice(s.preferredVoice.ptr, s.preferredVoice.length);
        return (v == "ryan") ? "ryan" : "alan";
    }

    bool setPreferredVoice(string voiceId) {
        string clean = (voiceId.strip().toLower() == "ryan") ? "ryan" : "alan";
        synchronized (_mtx) {
            if (_db is null) return false;
            if (!setMetaLocked("preferred_voice", clean)) return false;
            reloadSnapshotLocked();
            return true;
        }
    }

    int addPersonaNugget(
        string triggerPatterns,
        string spokenNominal,
        string displayNote = "",
        bool appendFaultTail = false,
        string sourceTag = "user",
        bool isUserDefined = true
    ) {
        string trig = triggerPatterns.strip().toLower();
        string spk  = spokenNominal.strip();
        string note = displayNote.strip().length ? displayNote.strip() : "User-defined operator persona nugget.";
        string src  = sourceTag.strip().length ? sourceTag.strip() : "user";
        if (trig.length == 0 || spk.length == 0) return -1;

        synchronized (_mtx) {
            if (_db is null) return -1;
            execSqlLocked(`CREATE TABLE IF NOT EXISTS persona_nuggets (
                id INTEGER PRIMARY KEY AUTOINCREMENT,
                trigger_patterns TEXT NOT NULL,
                spoken_nominal TEXT NOT NULL,
                display_note TEXT NOT NULL,
                append_fault_tail INTEGER NOT NULL DEFAULT 0,
                source_tag TEXT NOT NULL DEFAULT 'custom',
                is_user_defined INTEGER NOT NULL DEFAULT 0
            );`);
            sqlite3_stmt* st = null;
            string sql = "INSERT INTO persona_nuggets " ~
                         "(trigger_patterns, spoken_nominal, display_note, append_fault_tail, source_tag, is_user_defined) " ~
                         "VALUES (?1, ?2, ?3, ?4, ?5, ?6);";
            if (sqlite3_prepare_v2(_db, sql.toStringz(), -1, &st, null) != SQLITE_OK) return -1;
            sqlite3_bind_text(st, 1, trig.toStringz(), -1, SQLITE_TRANSIENT);
            sqlite3_bind_text(st, 2, spk.toStringz(),  -1, SQLITE_TRANSIENT);
            sqlite3_bind_text(st, 3, note.toStringz(), -1, SQLITE_TRANSIENT);
            sqlite3_bind_int(st,  4, appendFaultTail ? 1 : 0);
            sqlite3_bind_text(st, 5, src.toStringz(),  -1, SQLITE_TRANSIENT);
            sqlite3_bind_int(st,  6, isUserDefined ? 1 : 0);
            bool ok = (sqlite3_step(st) == SQLITE_DONE);
            int newId = ok ? cast(int)sqlite3_last_insert_rowid(_db) : -1;
            sqlite3_finalize(st);
            if (ok) reloadSnapshotLocked();
            return newId;
        }
    }

    bool removePersonaNugget(int id) {
        if (id <= 0) return false;
        synchronized (_mtx) {
            if (_db is null || !tableExistsLocked("persona_nuggets")) return false;
            sqlite3_stmt* st = null;
            if (sqlite3_prepare_v2(_db, "DELETE FROM persona_nuggets WHERE id=?1;", -1, &st, null) != SQLITE_OK) return false;
            sqlite3_bind_int(st, 1, id);
            bool ok = (sqlite3_step(st) == SQLITE_DONE && sqlite3_changes(_db) > 0);
            sqlite3_finalize(st);
            if (ok) reloadSnapshotLocked();
            return ok;
        }
    }

    /// Persist a newly grounded verb alias permanently into `bob.db`
    bool persistLearnedVerb(string phrase, string atomName, int dirSign, uint speakerToken, string rawText) {
        string cleanPhrase = phrase.strip().toLower();
        string cleanAtom   = atomName.strip().toLower();
        if (cleanPhrase.length == 0 || cleanAtom.length == 0) return false;
        MetaphoneKey mk = doubleMetaphone(cleanPhrase);
        string mp = mk.priSlice().idup;
        string ms = mk.secSlice().idup;
        string nowUtc = Clock.currTime().toUTC().toISOExtString();

        synchronized (_mtx) {
            if (_db is null) return false;
            sqlite3_stmt* st = null;
            string sql = "INSERT OR REPLACE INTO lexicon_verbs " ~
                         "(phrase, atom_name, direction_sign, metaphone_pri, metaphone_sec, learned_user, created_utc) " ~
                         "VALUES (?1, ?2, ?3, ?4, ?5, 1, ?6);";
            if (sqlite3_prepare_v2(_db, sql.toStringz(), -1, &st, null) != SQLITE_OK) return false;
            sqlite3_bind_text(st, 1, cleanPhrase.toStringz(), -1, SQLITE_TRANSIENT);
            sqlite3_bind_text(st, 2, cleanAtom.toStringz(), -1, SQLITE_TRANSIENT);
            sqlite3_bind_int(st,  3, dirSign);
            sqlite3_bind_text(st, 4, mp.toStringz(), -1, SQLITE_TRANSIENT);
            sqlite3_bind_text(st, 5, ms.toStringz(), -1, SQLITE_TRANSIENT);
            sqlite3_bind_text(st, 6, nowUtc.toStringz(), -1, SQLITE_TRANSIENT);
            bool ok = (sqlite3_step(st) == SQLITE_DONE);
            sqlite3_finalize(st);

            if (ok && rawText.length > 0) {
                logUnmatchedLocked(speakerToken, rawText, cleanPhrase, cleanAtom);
            }
            if (ok) reloadSnapshotLocked();
            return ok;
        }
    }

    private static bool isReservedActionVerbWord(string w) pure nothrow @nogc {
        switch (w) {
            case "move", "jog", "nudge", "bump", "send", "go", "home", "zero",
                 "enable", "arm", "disable", "disarm", "stop", "halt", "abort",
                 "clear", "reset", "fix", "recover", "provision", "configure",
                 "calibrate", "teach", "run", "execute", "when", "whenever",
                 "alert", "watch", "unlock", "lock", "commit", "rollback",
                 "index", "step", "shift":
                return true;
            default:
                return false;
        }
    }

    /// Persist a newly grounded Ontology Concept Alias permanently into `bob.db`
    bool persistConceptAlias(string aliasTerm, string conceptId, uint speakerToken = 1, string rawText = "") {
        string cleanTerm = aliasTerm.strip().toLower();
        string cleanCid  = conceptId.strip();
        if (cleanTerm.length == 0 || cleanCid.length == 0) return false;
        if (isReservedActionVerbWord(cleanTerm)) return false;
        MetaphoneKey mk = doubleMetaphone(cleanTerm);
        string mp = mk.priSlice().idup;
        string ms = mk.secSlice().idup;
        string nowUtc = Clock.currTime().toUTC().toISOExtString();

        synchronized (_mtx) {
            if (_db is null) return false;
            sqlite3_stmt* st = null;
            string sql = "INSERT OR REPLACE INTO concept_aliases " ~
                         "(alias_term, concept_id, metaphone_pri, metaphone_sec, created_utc) " ~
                         "VALUES (?1, ?2, ?3, ?4, ?5);";
            if (sqlite3_prepare_v2(_db, sql.toStringz(), -1, &st, null) != SQLITE_OK) return false;
            sqlite3_bind_text(st, 1, cleanTerm.toStringz(), -1, SQLITE_TRANSIENT);
            sqlite3_bind_text(st, 2, cleanCid.toStringz(), -1, SQLITE_TRANSIENT);
            sqlite3_bind_text(st, 3, mp.toStringz(), -1, SQLITE_TRANSIENT);
            sqlite3_bind_text(st, 4, ms.toStringz(), -1, SQLITE_TRANSIENT);
            sqlite3_bind_text(st, 5, nowUtc.toStringz(), -1, SQLITE_TRANSIENT);
            bool ok = (sqlite3_step(st) == SQLITE_DONE);
            sqlite3_finalize(st);

            if (ok && rawText.length > 0) {
                logUnmatchedLocked(speakerToken, rawText, cleanTerm, cleanCid);
            }
            if (ok) reloadSnapshotLocked();
            return ok;
        }
    }

    void logUnmatchedUtterance(uint speakerToken, string rawText, string unknownSym, string resolvedTo = "") {
        synchronized (_mtx) {
            logUnmatchedLocked(speakerToken, rawText, unknownSym, resolvedTo);
        }
    }

    private void logUnmatchedLocked(uint speakerToken, string rawText, string unknownSym, string resolvedTo) {
        if (_db is null) return;
        sqlite3_stmt* st = null;
        string sql = "INSERT INTO unmatched_utterances (speaker_token, raw_text, unknown_symbol, resolved_to) " ~
                     "VALUES (?1, ?2, ?3, ?4);";
        if (sqlite3_prepare_v2(_db, sql.toStringz(), -1, &st, null) == SQLITE_OK) {
            sqlite3_bind_int64(st, 1, cast(long)speakerToken);
            sqlite3_bind_text(st,  2, rawText.toStringz(), -1, SQLITE_TRANSIENT);
            sqlite3_bind_text(st,  3, unknownSym.toStringz(), -1, SQLITE_TRANSIENT);
            sqlite3_bind_text(st,  4, resolvedTo.toStringz(), -1, SQLITE_TRANSIENT);
            sqlite3_step(st);
            sqlite3_finalize(st);
        }
    }

    bool persistTargetCalibration(string canonicalName, long ppiNum, long ppiDen, long zeroOffsetPulses) {
        if (ppiNum == 0 || ppiDen == 0) return false;
        string nowUtc = Clock.currTime().toUTC().toISOExtString();
        synchronized (_mtx) {
            if (_db is null) return false;
            sqlite3_stmt* st = null;
            string sql = "UPDATE lexicon_targets SET ppi_num=?1, ppi_den=?2, zero_offset_pulses=?3, calibrated_at_utc=?4 " ~
                         "WHERE upper(canonical_name)=upper(?5);";
            if (sqlite3_prepare_v2(_db, sql.toStringz(), -1, &st, null) != SQLITE_OK) return false;
            sqlite3_bind_int64(st, 1, ppiNum);
            sqlite3_bind_int64(st, 2, ppiDen);
            sqlite3_bind_int64(st, 3, zeroOffsetPulses);
            sqlite3_bind_text(st,  4, nowUtc.toStringz(), -1, SQLITE_TRANSIENT);
            sqlite3_bind_text(st,  5, canonicalName.toStringz(), -1, SQLITE_TRANSIENT);
            bool ok = (sqlite3_step(st) == SQLITE_DONE && sqlite3_changes(_db) > 0);
            sqlite3_finalize(st);
            if (ok) reloadSnapshotLocked();
            return ok;
        }
    }

    bool checkpointPassiveWal() {
        synchronized (_mtx) {
            if (_db is null) return false;
            return execSqlLocked("PRAGMA wal_checkpoint(PASSIVE);");
        }
    }

    int addStandingRule(
        string ruleName,
        string rawSource,
        string lhsSource,
        string cmpOp,
        double rhsVal,
        double hysteresis,
        int holdMs,
        int cooldownMs,
        bool oneShot,
        string actionKind,
        string actionTarget,
        string actionVal,
        string spokenCallout,
        string joinOp = "",
        string lhsSource2 = "",
        string cmpOp2 = "==",
        double rhsVal2 = 0.0,
        double hysteresis2 = 0.0,
        string ruleTier = "EXEC_20HZ_WATCH",
        string guardLhs1 = "",
        string guardOp1 = "==",
        double guardRhs1 = 0.0,
        string guardLhs2 = "",
        string guardOp2 = "==",
        double guardRhs2 = 0.0,
        string bddStatus = "BDD_PROVEN_SAFE",
        int bddNodes = 0,
        double bddUs = 0.0
    ) {
        if (lhsSource.length == 0 || cmpOp.length == 0 || actionKind.length == 0) return -1;
        synchronized (_mtx) {
            if (_db is null) return -1;
            execSqlLocked(`CREATE TABLE IF NOT EXISTS standing_rules (
                id INTEGER PRIMARY KEY AUTOINCREMENT,
                rule_name TEXT NOT NULL,
                raw_source TEXT NOT NULL,
                enabled INTEGER NOT NULL DEFAULT 1,
                lhs_source TEXT NOT NULL,
                cmp_op TEXT NOT NULL,
                rhs_val REAL NOT NULL DEFAULT 1.0,
                hysteresis REAL NOT NULL DEFAULT 0.0,
                join_op TEXT NOT NULL DEFAULT '',
                lhs_source_2 TEXT NOT NULL DEFAULT '',
                cmp_op_2 TEXT NOT NULL DEFAULT '==',
                rhs_val_2 REAL NOT NULL DEFAULT 0.0,
                hysteresis_2 REAL NOT NULL DEFAULT 0.0,
                rule_tier TEXT NOT NULL DEFAULT 'EXEC_20HZ_WATCH',
                guard_lhs_1 TEXT NOT NULL DEFAULT '',
                guard_op_1 TEXT NOT NULL DEFAULT '==',
                guard_rhs_1 REAL NOT NULL DEFAULT 0.0,
                guard_lhs_2 TEXT NOT NULL DEFAULT '',
                guard_op_2 TEXT NOT NULL DEFAULT '==',
                guard_rhs_2 REAL NOT NULL DEFAULT 0.0,
                bdd_status TEXT NOT NULL DEFAULT 'BDD_PROVEN_SAFE',
                bdd_nodes INTEGER NOT NULL DEFAULT 0,
                bdd_us REAL NOT NULL DEFAULT 0.0,
                hold_ms INTEGER NOT NULL DEFAULT 0,
                cooldown_ms INTEGER NOT NULL DEFAULT 2000,
                one_shot INTEGER NOT NULL DEFAULT 0,
                action_kind TEXT NOT NULL,
                action_target TEXT NOT NULL DEFAULT '',
                action_val TEXT NOT NULL DEFAULT '',
                spoken_callout TEXT NOT NULL DEFAULT '',
                fire_count INTEGER NOT NULL DEFAULT 0,
                last_fired_utc TEXT NOT NULL DEFAULT '',
                created_utc TEXT NOT NULL DEFAULT (datetime('now'))
            );`);
            ensureSecurityAuditAndVerbHygieneLocked();
            sqlite3_stmt* st = null;
            string sql = "INSERT INTO standing_rules " ~
                         "(rule_name, raw_source, enabled, lhs_source, cmp_op, rhs_val, hysteresis, hold_ms, cooldown_ms, one_shot, " ~
                         "action_kind, action_target, action_val, spoken_callout, join_op, lhs_source_2, cmp_op_2, rhs_val_2, hysteresis_2, rule_tier, " ~
                         "guard_lhs_1, guard_op_1, guard_rhs_1, guard_lhs_2, guard_op_2, guard_rhs_2, bdd_status, bdd_nodes, bdd_us) " ~
                         "VALUES (?1, ?2, 1, ?3, ?4, ?5, ?6, ?7, ?8, ?9, ?10, ?11, ?12, ?13, ?14, ?15, ?16, ?17, ?18, ?19, ?20, ?21, ?22, ?23, ?24, ?25, ?26, ?27, ?28);";
            if (sqlite3_prepare_v2(_db, sql.toStringz(), -1, &st, null) != SQLITE_OK) return -1;
            string rtClean = ruleTier.length ? ruleTier : "EXEC_20HZ_WATCH";
            string bddClean = bddStatus.length ? bddStatus : "BDD_PROVEN_SAFE";
            sqlite3_bind_text(st,   1, ruleName.toStringz(),      -1, SQLITE_TRANSIENT);
            sqlite3_bind_text(st,   2, rawSource.toStringz(),     -1, SQLITE_TRANSIENT);
            sqlite3_bind_text(st,   3, lhsSource.toStringz(),     -1, SQLITE_TRANSIENT);
            sqlite3_bind_text(st,   4, cmpOp.toStringz(),         -1, SQLITE_TRANSIENT);
            sqlite3_bind_double(st, 5, rhsVal);
            sqlite3_bind_double(st, 6, hysteresis);
            sqlite3_bind_int(st,    7, holdMs);
            sqlite3_bind_int(st,    8, cooldownMs);
            sqlite3_bind_int(st,    9, oneShot ? 1 : 0);
            sqlite3_bind_text(st,  10, actionKind.toStringz(),    -1, SQLITE_TRANSIENT);
            sqlite3_bind_text(st,  11, actionTarget.toStringz(),  -1, SQLITE_TRANSIENT);
            sqlite3_bind_text(st,  12, actionVal.toStringz(),     -1, SQLITE_TRANSIENT);
            sqlite3_bind_text(st,  13, spokenCallout.toStringz(), -1, SQLITE_TRANSIENT);
            sqlite3_bind_text(st,  14, joinOp.toStringz(),        -1, SQLITE_TRANSIENT);
            sqlite3_bind_text(st,  15, lhsSource2.toStringz(),    -1, SQLITE_TRANSIENT);
            sqlite3_bind_text(st,  16, cmpOp2.toStringz(),        -1, SQLITE_TRANSIENT);
            sqlite3_bind_double(st,17, rhsVal2);
            sqlite3_bind_double(st,18, hysteresis2);
            sqlite3_bind_text(st,  19, rtClean.toStringz(),       -1, SQLITE_TRANSIENT);
            sqlite3_bind_text(st,  20, guardLhs1.toStringz(),     -1, SQLITE_TRANSIENT);
            sqlite3_bind_text(st,  21, guardOp1.toStringz(),      -1, SQLITE_TRANSIENT);
            sqlite3_bind_double(st,22, guardRhs1);
            sqlite3_bind_text(st,  23, guardLhs2.toStringz(),     -1, SQLITE_TRANSIENT);
            sqlite3_bind_text(st,  24, guardOp2.toStringz(),      -1, SQLITE_TRANSIENT);
            sqlite3_bind_double(st,25, guardRhs2);
            sqlite3_bind_text(st,  26, bddClean.toStringz(),      -1, SQLITE_TRANSIENT);
            sqlite3_bind_int(st,   27, bddNodes);
            sqlite3_bind_double(st,28, bddUs);
            bool ok = (sqlite3_step(st) == SQLITE_DONE);
            int newId = ok ? cast(int)sqlite3_last_insert_rowid(_db) : -1;
            sqlite3_finalize(st);
            if (ok) reloadSnapshotLocked();
            return newId;
        }
    }

    private bool upsertBehaviorTreeLocked(const ref BehaviorTreeProgram prog) {
        if (_db is null || prog.numNodes == 0) return false;
        string tid   = cstrSlice(prog.treeId.ptr, prog.treeId.length).idup.strip();
        string dname = cstrSlice(prog.displayName.ptr, prog.displayName.length).idup;
        string tal   = cstrSlice(prog.triggerAliases.ptr, prog.triggerAliases.length).idup.toLower();
        string desc  = cstrSlice(prog.description.ptr, prog.description.length).idup;
        string bddSt = cstrSlice(prog.bddStatus.ptr, prog.bddStatus.length).idup;
        if (bddSt.length == 0) bddSt = "BDD_PROVEN_SAFE";
        if (tid.length == 0) return false;

        sqlite3_stmt* st = null;
        string sql = "INSERT OR REPLACE INTO behavior_trees " ~
                     "(tree_id, display_name, trigger_aliases, description, is_user_defined, bdd_status, num_nodes, nodes_blob, num_args, args_blob) " ~
                     "VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, ?9, ?10);";
        if (sqlite3_prepare_v2(_db, sql.toStringz(), -1, &st, null) != SQLITE_OK) return false;
        scope (exit) sqlite3_finalize(st);

        int nBytes = cast(int)(cast(size_t)prog.numNodes * FlatBTNode.sizeof);
        int aBytes = cast(int)(cast(size_t)prog.numArgs * prog.args[0].sizeof);

        sqlite3_bind_text(st, 1, tid.toStringz(),   -1, SQLITE_TRANSIENT);
        sqlite3_bind_text(st, 2, dname.toStringz(), -1, SQLITE_TRANSIENT);
        sqlite3_bind_text(st, 3, tal.toStringz(),   -1, SQLITE_TRANSIENT);
        sqlite3_bind_text(st, 4, desc.toStringz(),  -1, SQLITE_TRANSIENT);
        sqlite3_bind_int(st,  5, prog.isUserDefined);
        sqlite3_bind_text(st, 6, bddSt.toStringz(), -1, SQLITE_TRANSIENT);
        sqlite3_bind_int(st,  7, cast(int)prog.numNodes);
        sqlite3_bind_blob(st, 8, prog.nodes.ptr, nBytes, SQLITE_TRANSIENT);
        sqlite3_bind_int(st,  9, cast(int)prog.numArgs);
        sqlite3_bind_blob(st, 10, prog.args.ptr, aBytes, SQLITE_TRANSIENT);
        return sqlite3_step(st) == SQLITE_DONE;
    }

    bool upsertBehaviorTree(const ref BehaviorTreeProgram prog) {
        synchronized (_mtx) {
            if (_db is null) return false;
            ensureSecurityAuditAndVerbHygieneLocked();
            bool ok = upsertBehaviorTreeLocked(prog);
            if (ok) reloadSnapshotLocked();
            return ok;
        }
    }

    bool upsertSafetyContract(
        string contractId,
        string hazardExpr,
        string spokenHazard,
        string guardVar1,
        int guardVal1,
        string guardTag1,
        string guardSpoken1
    ) {
        if (contractId.strip().length == 0 || hazardExpr.strip().length == 0) return false;
        synchronized (_mtx) {
            if (_db is null) return false;
            ensureSecurityAuditAndVerbHygieneLocked();
            sqlite3_stmt* st = null;
            string sql = "INSERT OR REPLACE INTO safety_contracts " ~
                         "(contract_id, hazard_expr, spoken_hazard, preferred_guard_var, preferred_guard_val, preferred_guard_tag, preferred_guard_spoken, enabled) " ~
                         "VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, 1);";
            if (sqlite3_prepare_v2(_db, sql.toStringz(), -1, &st, null) != SQLITE_OK) return false;
            scope (exit) sqlite3_finalize(st);
            sqlite3_bind_text(st, 1, contractId.strip().toUpper().toStringz(), -1, SQLITE_TRANSIENT);
            sqlite3_bind_text(st, 2, hazardExpr.strip().toStringz(),           -1, SQLITE_TRANSIENT);
            sqlite3_bind_text(st, 3, spokenHazard.strip().toStringz(),         -1, SQLITE_TRANSIENT);
            sqlite3_bind_text(st, 4, guardVar1.strip().toStringz(),            -1, SQLITE_TRANSIENT);
            sqlite3_bind_int(st,  5, guardVal1);
            sqlite3_bind_text(st, 6, guardTag1.strip().toStringz(),            -1, SQLITE_TRANSIENT);
            sqlite3_bind_text(st, 7, guardSpoken1.strip().toStringz(),         -1, SQLITE_TRANSIENT);
            bool ok = (sqlite3_step(st) == SQLITE_DONE);
            if (ok) reloadSnapshotLocked();
            return ok;
        }
    }

    bool setStandingRuleEnabled(int id, bool en) {
        if (id <= 0) return false;
        synchronized (_mtx) {
            if (_db is null || !tableExistsLocked("standing_rules")) return false;
            sqlite3_stmt* st = null;
            if (sqlite3_prepare_v2(_db, "UPDATE standing_rules SET enabled=?1 WHERE id=?2;", -1, &st, null) != SQLITE_OK) return false;
            sqlite3_bind_int(st, 1, en ? 1 : 0);
            sqlite3_bind_int(st, 2, id);
            bool ok = (sqlite3_step(st) == SQLITE_DONE && sqlite3_changes(_db) > 0);
            sqlite3_finalize(st);
            if (ok) reloadSnapshotLocked();
            return ok;
        }
    }

    void recordStandingRuleFired(int id, bool autoDisableOneShot = false) {
        if (id <= 0) return;
        string nowUtc = Clock.currTime().toUTC().toISOExtString();
        synchronized (_mtx) {
            if (_db is null || !tableExistsLocked("standing_rules")) return;
            sqlite3_stmt* st = null;
            string q = autoDisableOneShot
                ? "UPDATE standing_rules SET fire_count = fire_count + 1, last_fired_utc = ?1, enabled = 0 WHERE id = ?2;"
                : "UPDATE standing_rules SET fire_count = fire_count + 1, last_fired_utc = ?1 WHERE id = ?2;";
            if (sqlite3_prepare_v2(_db, q.toStringz(), -1, &st, null) == SQLITE_OK) {
                sqlite3_bind_text(st, 1, nowUtc.toStringz(), -1, SQLITE_TRANSIENT);
                sqlite3_bind_int(st,  2, id);
                sqlite3_step(st);
                sqlite3_finalize(st);
                reloadSnapshotLocked();
            }
        }
    }

    bool removeStandingRule(int id) {
        if (id <= 0) return false;
        synchronized (_mtx) {
            if (_db is null || !tableExistsLocked("standing_rules")) return false;
            sqlite3_stmt* st = null;
            if (sqlite3_prepare_v2(_db, "DELETE FROM standing_rules WHERE id=?1;", -1, &st, null) != SQLITE_OK) return false;
            sqlite3_bind_int(st, 1, id);
            bool ok = (sqlite3_step(st) == SQLITE_DONE && sqlite3_changes(_db) > 0);
            sqlite3_finalize(st);
            if (ok) reloadSnapshotLocked();
            return ok;
        }
    }

    bool upsertTacticalManeuver(
        string maneuverId,
        string displayName,
        string triggerAliases,
        string preconditionExpr,
        string description,
        const(ManeuverStepRecord)[] steps,
        bool isUserDefined = true
    ) {
        string cleanId = maneuverId.strip().toUpper();
        if (cleanId.length == 0 || steps.length == 0) return false;
        synchronized (_mtx) {
            if (_db is null) return false;
            execSqlLocked(`
                CREATE TABLE IF NOT EXISTS tactical_maneuvers (
                    maneuver_id TEXT PRIMARY KEY,
                    display_name TEXT NOT NULL,
                    trigger_aliases TEXT NOT NULL,
                    precondition_expr TEXT NOT NULL DEFAULT '1',
                    description TEXT NOT NULL,
                    is_user_defined INTEGER NOT NULL DEFAULT 0
                );
                CREATE TABLE IF NOT EXISTS maneuver_steps (
                    maneuver_id TEXT NOT NULL,
                    step_order INTEGER NOT NULL,
                    step_op TEXT NOT NULL,
                    target_ref TEXT NOT NULL DEFAULT '',
                    param_str TEXT NOT NULL DEFAULT '',
                    timeout_ms INTEGER NOT NULL DEFAULT 2000,
                    PRIMARY KEY (maneuver_id, step_order),
                    FOREIGN KEY (maneuver_id) REFERENCES tactical_maneuvers(maneuver_id) ON DELETE CASCADE
                );
            `);
            execSqlLocked("BEGIN IMMEDIATE;");
            sqlite3_stmt* st1 = null;
            string q1 = "INSERT OR REPLACE INTO tactical_maneuvers " ~
                        "(maneuver_id, display_name, trigger_aliases, precondition_expr, description, is_user_defined) " ~
                        "VALUES (?1, ?2, ?3, ?4, ?5, ?6);";
            if (sqlite3_prepare_v2(_db, q1.toStringz(), -1, &st1, null) != SQLITE_OK) {
                execSqlLocked("ROLLBACK;");
                return false;
            }
            sqlite3_bind_text(st1, 1, cleanId.toStringz(),                       -1, SQLITE_TRANSIENT);
            sqlite3_bind_text(st1, 2, displayName.toStringz(),                   -1, SQLITE_TRANSIENT);
            sqlite3_bind_text(st1, 3, triggerAliases.toLower().toStringz(),      -1, SQLITE_TRANSIENT);
            sqlite3_bind_text(st1, 4, (preconditionExpr.length ? preconditionExpr : "1").toStringz(), -1, SQLITE_TRANSIENT);
            sqlite3_bind_text(st1, 5, description.toStringz(),                   -1, SQLITE_TRANSIENT);
            sqlite3_bind_int(st1,  6, isUserDefined ? 1 : 0);
            bool ok = (sqlite3_step(st1) == SQLITE_DONE);
            sqlite3_finalize(st1);

            if (ok) {
                sqlite3_stmt* delSt = null;
                if (sqlite3_prepare_v2(_db, "DELETE FROM maneuver_steps WHERE maneuver_id=?1;", -1, &delSt, null) == SQLITE_OK) {
                    sqlite3_bind_text(delSt, 1, cleanId.toStringz(), -1, SQLITE_TRANSIENT);
                    sqlite3_step(delSt);
                    sqlite3_finalize(delSt);
                }
                string q2 = "INSERT INTO maneuver_steps (maneuver_id, step_order, step_op, target_ref, param_str, timeout_ms) " ~
                            "VALUES (?1, ?2, ?3, ?4, ?5, ?6);";
                foreach (i, ref s; steps) {
                    sqlite3_stmt* st2 = null;
                    if (sqlite3_prepare_v2(_db, q2.toStringz(), -1, &st2, null) != SQLITE_OK) { ok = false; break; }
                    string op = cstrSlice(s.stepOp.ptr, s.stepOp.length).idup;
                    string tr = cstrSlice(s.targetRef.ptr, s.targetRef.length).idup;
                    string ps = cstrSlice(s.paramStr.ptr, s.paramStr.length).idup;
                    sqlite3_bind_text(st2, 1, cleanId.toStringz(), -1, SQLITE_TRANSIENT);
                    sqlite3_bind_int(st2,  2, cast(int)(i + 1));
                    sqlite3_bind_text(st2, 3, op.toStringz(),      -1, SQLITE_TRANSIENT);
                    sqlite3_bind_text(st2, 4, tr.toStringz(),      -1, SQLITE_TRANSIENT);
                    sqlite3_bind_text(st2, 5, ps.toStringz(),      -1, SQLITE_TRANSIENT);
                    sqlite3_bind_int(st2,  6, s.timeoutMs > 0 ? s.timeoutMs : 1000);
                    if (sqlite3_step(st2) != SQLITE_DONE) ok = false;
                    sqlite3_finalize(st2);
                    if (!ok) break;
                }
            }
            if (!ok) {
                execSqlLocked("ROLLBACK;");
                return false;
            }
            execSqlLocked("COMMIT;");
            reloadSnapshotLocked();
            return true;
        }
    }

    /// Persist a newly grounded Axis Target Alias (e.g. 'blargle' -> 'BACKSTOP' or 'MOTION.AXIS0')
    bool persistTargetAlias(string aliasWord, string canonicalTarget, uint speakerToken = 1, string rawText = "") {
        string cleanAlias = aliasWord.strip().toLower();
        string cleanTgt   = canonicalTarget.strip().toUpper();
        if (cleanAlias.length == 0 || cleanTgt.length == 0) return false;
        if (isReservedActionVerbWord(cleanAlias)) return false;

        string targetId = "USR_" ~ cleanAlias.toUpper();
        if (targetId.length > 22) targetId = targetId[0 .. 22];
        MetaphoneKey mk = doubleMetaphone(cleanAlias);
        string mp = mk.priSlice().idup;
        string ms = mk.secSlice().idup;

        synchronized (_mtx) {
            if (_db is null) return false;
            string canon = "BACKSTOP";
            string studioPfx = "AXIS.BACKSTOP";
            string motionPfx = "MOTION.AXIS0";
            string driveId   = "RTELLIGENT_ECR60";
            string unitMode  = "FRACTION_64";
            long ppiNum = 10000, ppiDen = 1, zOff = 0;
            long sMinN = 0, sMinD = 1, sMaxN = 144, sMaxD = 1;
            int maxJog = 125;

            if (const(LexiconTargetRecord)* base = _snap.findCanonicalTarget(cleanTgt)) {
                canon     = cstrSlice(base.canonicalName.ptr, base.canonicalName.length).idup;
                studioPfx = cstrSlice(base.studioAxisPrefix.ptr, base.studioAxisPrefix.length).idup;
                motionPfx = cstrSlice(base.motionAxisPrefix.ptr, base.motionAxisPrefix.length).idup;
                driveId   = cstrSlice(base.driveId.ptr, base.driveId.length).idup;
                unitMode  = cstrSlice(base.unitMode.ptr, base.unitMode.length).idup;
                ppiNum    = base.ppiNum;
                ppiDen    = base.ppiDen;
                zOff      = base.zeroOffsetPulses;
                sMinN     = base.softMinNum;
                sMinD     = base.softMinDen;
                sMaxN     = base.softMaxNum;
                sMaxD     = base.softMaxDen;
                maxJog    = base.maxHandsfreeJogThou;
            } else if (cleanTgt.length >= 5 && cleanTgt[0 .. 4] == "AXIS") {
                canon     = cleanTgt;
                studioPfx = "AXIS." ~ cleanTgt;
                motionPfx = "MOTION." ~ cleanTgt;
                unitMode  = "DECIMAL_THOU";
            } else if (cleanTgt.length >= 11 && cleanTgt[0 .. 11] == "MOTION.AXIS") {
                canon     = cleanTgt[7 .. $];
                studioPfx = "AXIS." ~ canon;
                motionPfx = cleanTgt;
                unitMode  = "DECIMAL_THOU";
            }

            sqlite3_stmt* st = null;
            string sql = "INSERT OR REPLACE INTO lexicon_targets (" ~
                         "target_id, canonical_name, spoken_alias, metaphone_pri, metaphone_sec, " ~
                         "studio_axis_prefix, motion_axis_prefix, drive_id, unit_mode, " ~
                         "ppi_num, ppi_den, zero_offset_pulses, soft_min_num, soft_min_den, " ~
                         "soft_max_num, soft_max_den, max_handsfree_jog_thou) " ~
                         "VALUES (?1,?2,?3,?4,?5,?6,?7,?8,?9,?10,?11,?12,?13,?14,?15,?16,?17);";
            if (sqlite3_prepare_v2(_db, sql.toStringz(), -1, &st, null) != SQLITE_OK) return false;
            sqlite3_bind_text(st,   1, targetId.toStringz(),   -1, SQLITE_TRANSIENT);
            sqlite3_bind_text(st,   2, canon.toStringz(),      -1, SQLITE_TRANSIENT);
            sqlite3_bind_text(st,   3, cleanAlias.toStringz(), -1, SQLITE_TRANSIENT);
            sqlite3_bind_text(st,   4, mp.toStringz(),         -1, SQLITE_TRANSIENT);
            sqlite3_bind_text(st,   5, ms.toStringz(),         -1, SQLITE_TRANSIENT);
            sqlite3_bind_text(st,   6, studioPfx.toStringz(),  -1, SQLITE_TRANSIENT);
            sqlite3_bind_text(st,   7, motionPfx.toStringz(),  -1, SQLITE_TRANSIENT);
            sqlite3_bind_text(st,   8, driveId.toStringz(),    -1, SQLITE_TRANSIENT);
            sqlite3_bind_text(st,   9, unitMode.toStringz(),   -1, SQLITE_TRANSIENT);
            sqlite3_bind_int64(st, 10, ppiNum);
            sqlite3_bind_int64(st, 11, ppiDen);
            sqlite3_bind_int64(st, 12, zOff);
            sqlite3_bind_int64(st, 13, sMinN);
            sqlite3_bind_int64(st, 14, sMinD);
            sqlite3_bind_int64(st, 15, sMaxN);
            sqlite3_bind_int64(st, 16, sMaxD);
            sqlite3_bind_int(st,   17, maxJog);
            bool ok = (sqlite3_step(st) == SQLITE_DONE);
            sqlite3_finalize(st);
            if (ok && rawText.length > 0) {
                logUnmatchedLocked(speakerToken, rawText, cleanAlias, "TARGET:" ~ canon);
            }
            if (ok) reloadSnapshotLocked();
            return ok;
        }
    }

    /// Append a tamper-evident entry to the `security_audit` SQLite table
    bool appendSecurityAudit(
        string eventKind,
        string origin,
        int callerPid,
        int callerUid,
        string requestedTier,
        bool granted,
        string detail
    ) {
        string nowUtc = Clock.currTime().toUTC().toISOExtString();
        synchronized (_mtx) {
            if (_db is null) return false;
            ensureSecurityAuditAndVerbHygieneLocked();
            sqlite3_stmt* st = null;
            string sql = "INSERT INTO security_audit " ~
                         "(recorded_utc, event_kind, origin, caller_pid, caller_uid, requested_tier, granted, detail) " ~
                         "VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8);";
            if (sqlite3_prepare_v2(_db, sql.toStringz(), -1, &st, null) != SQLITE_OK) return false;
            sqlite3_bind_text(st, 1, nowUtc.toStringz(),        -1, SQLITE_TRANSIENT);
            sqlite3_bind_text(st, 2, eventKind.toStringz(),     -1, SQLITE_TRANSIENT);
            sqlite3_bind_text(st, 3, origin.toStringz(),        -1, SQLITE_TRANSIENT);
            sqlite3_bind_int(st,  4, callerPid);
            sqlite3_bind_int(st,  5, callerUid);
            sqlite3_bind_text(st, 6, requestedTier.toStringz(), -1, SQLITE_TRANSIENT);
            sqlite3_bind_int(st,  7, granted ? 1 : 0);
            sqlite3_bind_text(st, 8, detail.toStringz(),        -1, SQLITE_TRANSIENT);
            bool ok = (sqlite3_step(st) == SQLITE_DONE);
            sqlite3_finalize(st);
            return ok;
        }
    }

    int countSecurityAuditRows(string eventFilter = "") {
        synchronized (_mtx) {
            if (_db is null || !tableExistsLocked("security_audit")) return 0;
            sqlite3_stmt* st = null;
            string q = eventFilter.length > 0
                ? "SELECT COUNT(*) FROM security_audit WHERE event_kind = ?1;"
                : "SELECT COUNT(*) FROM security_audit;";
            if (sqlite3_prepare_v2(_db, q.toStringz(), -1, &st, null) != SQLITE_OK) return 0;
            scope (exit) sqlite3_finalize(st);
            if (eventFilter.length > 0) {
                sqlite3_bind_text(st, 1, eventFilter.toStringz(), -1, SQLITE_TRANSIENT);
            }
            if (sqlite3_step(st) == SQLITE_ROW) return sqlite3_column_int(st, 0);
            return 0;
        }
    }

    private static string jsonEscAudit(string s) {
        char[] o;
        o.reserve(s.length + 8);
        foreach (char c; s) {
            if (c == '"') o ~= `\"`;
            else if (c == '\\') o ~= `\\`;
            else if (c == '\n') o ~= `\n`;
            else if (c == '\r') {}
            else if (c == '\t') o ~= `\t`;
            else if (cast(ubyte)c >= 0x20) o ~= c;
        }
        return o.idup;
    }

    string recentSecurityAuditJson(size_t limit = 20) {
        synchronized (_mtx) {
            if (_db is null || !tableExistsLocked("security_audit")) return "[]";
            sqlite3_stmt* st = null;
            string q = "SELECT id, recorded_utc, event_kind, origin, caller_pid, caller_uid, requested_tier, granted, detail " ~
                       "FROM security_audit ORDER BY id DESC LIMIT ?1;";
            if (sqlite3_prepare_v2(_db, q.toStringz(), -1, &st, null) != SQLITE_OK) return "[]";
            scope (exit) sqlite3_finalize(st);
            sqlite3_bind_int(st, 1, cast(int)limit);
            string[] items;
            while (sqlite3_step(st) == SQLITE_ROW) {
                int id          = sqlite3_column_int(st, 0);
                string utc      = colText(st, 1);
                string kind     = colText(st, 2);
                string orig     = colText(st, 3);
                int pid         = sqlite3_column_int(st, 4);
                int uid         = sqlite3_column_int(st, 5);
                string rtier    = colText(st, 6);
                bool granted    = sqlite3_column_int(st, 7) != 0;
                string det      = colText(st, 8);
                items ~= format(
                    `{"id":%d,"recorded_utc":"%s","event_kind":"%s","origin":"%s","caller_pid":%d,"caller_uid":%d,"requested_tier":"%s","granted":%s,"detail":"%s"}`,
                    id, jsonEscAudit(utc), jsonEscAudit(kind), jsonEscAudit(orig),
                    pid, uid, jsonEscAudit(rtier), granted ? "true" : "false", jsonEscAudit(det)
                );
            }
            return "[" ~ items.join(",") ~ "]";
        }
    }

    // ------------------------------------------------------------------------
    // Stage A v3.2.0 — Weather Station Meta, Active Job Context, Episodic
    //                  Timeline Events & Environment Telemetry Cache
    // ------------------------------------------------------------------------
    private ulong _episodicInsertCounter = 0;

    string getWeatherStation() {
        synchronized (_mtx) {
            if (_db is null) return "NONE";
            string st = getMetaLocked("weather_station").strip().toUpper();
            return st.length > 0 ? st : "NONE";
        }
    }

    bool setWeatherStation(string icao) {
        string clean = icao.strip().toUpper();
        if (clean.length == 0 || clean == "OFF" || clean == "DISABLE") clean = "NONE";
        synchronized (_mtx) {
            if (_db is null) return false;
            return setMetaLocked("weather_station", clean);
        }
    }

    bool saveActiveJobContext(const ref ActiveJobRecord rec) {
        synchronized (_mtx) {
            if (_db is null) return false;
            ensureSecurityAuditAndVerbHygieneLocked();
            sqlite3_stmt* st = null;
            string sql =
                "INSERT OR REPLACE INTO active_job_context (" ~
                "id, active, job_name, target_axis, stock_num, stock_den, trim_num, trim_den, " ~
                "kerf_num, kerf_den, part_num, part_den, piece_count, next_cut_idx, updated_utc) " ~
                "VALUES (1, ?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, ?9, ?10, ?11, ?12, ?13, datetime('now'));";
            if (sqlite3_prepare_v2(_db, sql.toStringz(), -1, &st, null) != SQLITE_OK) return false;
            scope (exit) sqlite3_finalize(st);
            string jn  = cstrSlice(rec.jobName.ptr, rec.jobName.length).idup;
            string tgt = cstrSlice(rec.targetAxis.ptr, rec.targetAxis.length).idup;
            if (tgt.length == 0) tgt = "BACKSTOP";
            sqlite3_bind_int(st,    1, rec.active ? 1 : 0);
            sqlite3_bind_text(st,   2, jn.toStringz(),  -1, SQLITE_TRANSIENT);
            sqlite3_bind_text(st,   3, tgt.toStringz(), -1, SQLITE_TRANSIENT);
            sqlite3_bind_int64(st,  4, rec.stockLen.num);
            sqlite3_bind_int64(st,  5, rec.stockLen.den != 0 ? rec.stockLen.den : 1);
            sqlite3_bind_int64(st,  6, rec.trimLen.num);
            sqlite3_bind_int64(st,  7, rec.trimLen.den != 0 ? rec.trimLen.den : 1);
            sqlite3_bind_int64(st,  8, rec.kerfLen.num);
            sqlite3_bind_int64(st,  9, rec.kerfLen.den != 0 ? rec.kerfLen.den : 8);
            sqlite3_bind_int64(st, 10, rec.partLen.num);
            sqlite3_bind_int64(st, 11, rec.partLen.den != 0 ? rec.partLen.den : 1);
            sqlite3_bind_int(st,   12, rec.pieceCount);
            sqlite3_bind_int(st,   13, rec.nextCutIdx);
            return sqlite3_step(st) == SQLITE_DONE;
        }
    }

    bool loadActiveJobContext(out ActiveJobRecord outRec) {
        outRec = ActiveJobRecord.init;
        synchronized (_mtx) {
            if (_db is null || !tableExistsLocked("active_job_context")) return false;
            sqlite3_stmt* st = null;
            string sql =
                "SELECT active, job_name, target_axis, stock_num, stock_den, trim_num, trim_den, " ~
                "kerf_num, kerf_den, part_num, part_den, piece_count, next_cut_idx, updated_utc " ~
                "FROM active_job_context WHERE id = 1 LIMIT 1;";
            if (sqlite3_prepare_v2(_db, sql.toStringz(), -1, &st, null) != SQLITE_OK) return false;
            scope (exit) sqlite3_finalize(st);
            if (sqlite3_step(st) != SQLITE_ROW) return false;
            outRec.active     = sqlite3_column_int(st, 0) != 0;
            copyFixed(outRec.jobName,    colText(st, 1));
            copyFixed(outRec.targetAxis, colText(st, 2).length ? colText(st, 2) : "BACKSTOP");
            outRec.stockLen   = ShopRational.make(sqlite3_column_int64(st, 3), sqlite3_column_int64(st, 4));
            outRec.trimLen    = ShopRational.make(sqlite3_column_int64(st, 5), sqlite3_column_int64(st, 6));
            outRec.kerfLen    = ShopRational.make(sqlite3_column_int64(st, 7), sqlite3_column_int64(st, 8));
            outRec.partLen    = ShopRational.make(sqlite3_column_int64(st, 9), sqlite3_column_int64(st, 10));
            outRec.pieceCount = sqlite3_column_int(st, 11);
            outRec.nextCutIdx = sqlite3_column_int(st, 12);
            copyFixed(outRec.updatedUtc, colText(st, 13));
            return outRec.active && outRec.pieceCount > 0;
        }
    }

    bool updateActiveJobCutIdx(int nextIdx) {
        synchronized (_mtx) {
            if (_db is null || !tableExistsLocked("active_job_context")) return false;
            sqlite3_stmt* st = null;
            string sql = "UPDATE active_job_context SET next_cut_idx = ?1, updated_utc = datetime('now') WHERE id = 1;";
            if (sqlite3_prepare_v2(_db, sql.toStringz(), -1, &st, null) != SQLITE_OK) return false;
            scope (exit) sqlite3_finalize(st);
            sqlite3_bind_int(st, 1, nextIdx);
            return sqlite3_step(st) == SQLITE_DONE;
        }
    }

    bool clearActiveJobContext() {
        synchronized (_mtx) {
            if (_db is null || !tableExistsLocked("active_job_context")) return false;
            return execSqlLocked("UPDATE active_job_context SET active = 0, next_cut_idx = 0, updated_utc = datetime('now') WHERE id = 1;");
        }
    }

    bool appendEpisodicEvent(
        ulong monoMs,
        string category,
        string severity,
        string subject,
        int codeInt,
        double posInches,
        double posPulses,
        string summary
    ) {
        synchronized (_mtx) {
            if (_db is null) return false;
            ensureSecurityAuditAndVerbHygieneLocked();
            sqlite3_stmt* st = null;
            string sql =
                "INSERT INTO episodic_events " ~
                "(recorded_utc, mono_ms, category, severity, subject, code_int, pos_inches, pos_pulses, summary) " ~
                "VALUES (datetime('now'), ?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8);";
            if (sqlite3_prepare_v2(_db, sql.toStringz(), -1, &st, null) != SQLITE_OK) return false;
            sqlite3_bind_int64(st,  1, cast(long)monoMs);
            sqlite3_bind_text(st,   2, category.toStringz(), -1, SQLITE_TRANSIENT);
            sqlite3_bind_text(st,   3, severity.toStringz(), -1, SQLITE_TRANSIENT);
            sqlite3_bind_text(st,   4, subject.toStringz(),  -1, SQLITE_TRANSIENT);
            sqlite3_bind_int(st,    5, codeInt);
            sqlite3_bind_double(st, 6, posInches);
            sqlite3_bind_double(st, 7, posPulses);
            sqlite3_bind_text(st,   8, summary.toStringz(),  -1, SQLITE_TRANSIENT);
            bool ok = (sqlite3_step(st) == SQLITE_DONE);
            sqlite3_finalize(st);

            // Periodically prune oldest rows beyond 10,000 so bob.db stays bounded forever
            if (ok && (++_episodicInsertCounter % 128UL) == 0) {
                execSqlLocked(
                    "DELETE FROM episodic_events WHERE id <= " ~
                    "COALESCE((SELECT id FROM episodic_events ORDER BY id DESC LIMIT 1 OFFSET 10000), 0);"
                );
            }
            return ok;
        }
    }

    EpisodicEventRow[] queryRecentEpisodicEvents(
        int limit = 25,
        string categoryFilter = "",
        string subjectFilter = "",
        int maxAgeMinutes = 0
    ) {
        EpisodicEventRow[] rows;
        synchronized (_mtx) {
            if (_db is null || !tableExistsLocked("episodic_events")) return rows;
            string sql = "SELECT id, recorded_utc, mono_ms, category, severity, subject, code_int, pos_inches, pos_pulses, summary FROM episodic_events WHERE 1=1";
            if (categoryFilter.length > 0) sql ~= " AND category = ?1";
            if (subjectFilter.length > 0)  sql ~= " AND lower(subject) LIKE ?2";
            if (maxAgeMinutes > 0)         sql ~= format(" AND recorded_utc >= datetime('now', '-%d minutes')", maxAgeMinutes);
            sql ~= format(" ORDER BY id DESC LIMIT %d;", limit > 0 ? limit : 25);

            sqlite3_stmt* st = null;
            if (sqlite3_prepare_v2(_db, sql.toStringz(), -1, &st, null) != SQLITE_OK) return rows;
            scope (exit) sqlite3_finalize(st);
            if (categoryFilter.length > 0) sqlite3_bind_text(st, 1, categoryFilter.toStringz(), -1, SQLITE_TRANSIENT);
            if (subjectFilter.length > 0) {
                string pat = "%" ~ subjectFilter.toLower() ~ "%";
                sqlite3_bind_text(st, 2, pat.toStringz(), -1, SQLITE_TRANSIENT);
            }
            while (sqlite3_step(st) == SQLITE_ROW) {
                EpisodicEventRow r;
                r.id        = sqlite3_column_int64(st, 0);
                copyFixed(r.recordedUtc, colText(st, 1));
                r.monoMs    = cast(ulong)sqlite3_column_int64(st, 2);
                copyFixed(r.category,    colText(st, 3));
                copyFixed(r.severity,    colText(st, 4));
                copyFixed(r.subject,     colText(st, 5));
                r.codeInt   = sqlite3_column_int(st, 6);
                r.posInches = sqlite3_column_double(st, 7);
                r.posPulses = sqlite3_column_double(st, 8);
                copyFixed(r.summary,     colText(st, 9));
                rows ~= r;
            }
            return rows;
        }
    }

    int countEpisodicEvents(string categoryFilter = "", string subjectFilter = "", int maxAgeMinutes = 0) {
        synchronized (_mtx) {
            if (_db is null || !tableExistsLocked("episodic_events")) return 0;
            string sql = "SELECT COUNT(*) FROM episodic_events WHERE 1=1";
            if (categoryFilter.length > 0) sql ~= " AND category = ?1";
            if (subjectFilter.length > 0)  sql ~= " AND lower(subject) LIKE ?2";
            if (maxAgeMinutes > 0)         sql ~= format(" AND recorded_utc >= datetime('now', '-%d minutes')", maxAgeMinutes);
            sql ~= ";";
            sqlite3_stmt* st = null;
            if (sqlite3_prepare_v2(_db, sql.toStringz(), -1, &st, null) != SQLITE_OK) return 0;
            scope (exit) sqlite3_finalize(st);
            if (categoryFilter.length > 0) sqlite3_bind_text(st, 1, categoryFilter.toStringz(), -1, SQLITE_TRANSIENT);
            if (subjectFilter.length > 0) {
                string pat = "%" ~ subjectFilter.toLower() ~ "%";
                sqlite3_bind_text(st, 2, pat.toStringz(), -1, SQLITE_TRANSIENT);
            }
            if (sqlite3_step(st) == SQLITE_ROW) return sqlite3_column_int(st, 0);
            return 0;
        }
    }

    int countSpatialFaultCluster24h(
        double posInches,
        double posPulses,
        double tolInches,
        double tolPulses,
        out double meanPosInchesOut
    ) {
        meanPosInchesOut = posInches;
        synchronized (_mtx) {
            if (_db is null || !tableExistsLocked("episodic_events")) return 0;
            string sql =
                "SELECT COUNT(*), AVG(pos_inches) FROM episodic_events " ~
                "WHERE category = 'FAULT_LATCH' " ~
                "AND recorded_utc >= datetime('now', '-24 hours') " ~
                "AND (ABS(pos_inches - ?1) <= ?2 OR (?3 != 0.0 AND ABS(pos_pulses - ?3) <= ?4));";
            sqlite3_stmt* st = null;
            if (sqlite3_prepare_v2(_db, sql.toStringz(), -1, &st, null) != SQLITE_OK) return 0;
            scope (exit) sqlite3_finalize(st);
            sqlite3_bind_double(st, 1, posInches);
            sqlite3_bind_double(st, 2, tolInches);
            sqlite3_bind_double(st, 3, posPulses);
            sqlite3_bind_double(st, 4, tolPulses);
            if (sqlite3_step(st) == SQLITE_ROW) {
                int cnt = sqlite3_column_int(st, 0);
                if (cnt > 0) meanPosInchesOut = sqlite3_column_double(st, 1);
                return cnt;
            }
            return 0;
        }
    }

    bool saveEnvironmentTelemetry(const ref EnvironmentTelemetryRow row) {
        synchronized (_mtx) {
            if (_db is null) return false;
            ensureSecurityAuditAndVerbHygieneLocked();
            sqlite3_stmt* st = null;
            string sql =
                "INSERT OR REPLACE INTO environment_telemetry (" ~
                "id, source, station_id, temp_f, temp_c, humidity_pct, wind_mph, wind_gust_mph, " ~
                "wind_dir_deg, pressure_mb, condition_text, observed_utc, fetched_epoch_sec, valid) " ~
                "VALUES (1, ?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, ?9, ?10, ?11, ?12, ?13);";
            if (sqlite3_prepare_v2(_db, sql.toStringz(), -1, &st, null) != SQLITE_OK) return false;
            scope (exit) sqlite3_finalize(st);
            string src  = cstrSlice(row.source.ptr, row.source.length).idup;
            string sid  = cstrSlice(row.stationId.ptr, row.stationId.length).idup;
            string cond = cstrSlice(row.conditionText.ptr, row.conditionText.length).idup;
            string obs  = cstrSlice(row.observedUtc.ptr, row.observedUtc.length).idup;
            sqlite3_bind_text(st,    1, src.toStringz(),  -1, SQLITE_TRANSIENT);
            sqlite3_bind_text(st,    2, sid.toStringz(),  -1, SQLITE_TRANSIENT);
            sqlite3_bind_double(st,  3, row.tempF);
            sqlite3_bind_double(st,  4, row.tempC);
            sqlite3_bind_double(st,  5, row.humidityPct);
            sqlite3_bind_double(st,  6, row.windMph);
            sqlite3_bind_double(st,  7, row.windGustMph);
            sqlite3_bind_int(st,     8, row.windDirDeg);
            sqlite3_bind_double(st,  9, row.pressureMb);
            sqlite3_bind_text(st,   10, cond.toStringz(), -1, SQLITE_TRANSIENT);
            sqlite3_bind_text(st,   11, obs.toStringz(),  -1, SQLITE_TRANSIENT);
            sqlite3_bind_int64(st,  12, row.fetchedEpochSec);
            sqlite3_bind_int(st,    13, row.valid ? 1 : 0);
            return sqlite3_step(st) == SQLITE_DONE;
        }
    }

    bool loadEnvironmentTelemetry(out EnvironmentTelemetryRow outRow) {
        outRow = EnvironmentTelemetryRow.init;
        synchronized (_mtx) {
            if (_db is null || !tableExistsLocked("environment_telemetry")) return false;
            sqlite3_stmt* st = null;
            string sql =
                "SELECT source, station_id, temp_f, temp_c, humidity_pct, wind_mph, wind_gust_mph, " ~
                "wind_dir_deg, pressure_mb, condition_text, observed_utc, fetched_epoch_sec, valid " ~
                "FROM environment_telemetry WHERE id = 1 LIMIT 1;";
            if (sqlite3_prepare_v2(_db, sql.toStringz(), -1, &st, null) != SQLITE_OK) return false;
            scope (exit) sqlite3_finalize(st);
            if (sqlite3_step(st) != SQLITE_ROW) return false;
            copyFixed(outRow.source,        colText(st, 0));
            copyFixed(outRow.stationId,     colText(st, 1));
            outRow.tempF           = sqlite3_column_double(st, 2);
            outRow.tempC           = sqlite3_column_double(st, 3);
            outRow.humidityPct     = sqlite3_column_double(st, 4);
            outRow.windMph         = sqlite3_column_double(st, 5);
            outRow.windGustMph     = sqlite3_column_double(st, 6);
            outRow.windDirDeg      = sqlite3_column_int(st, 7);
            outRow.pressureMb      = sqlite3_column_double(st, 8);
            copyFixed(outRow.conditionText, colText(st, 9));
            copyFixed(outRow.observedUtc,   colText(st, 10));
            outRow.fetchedEpochSec = sqlite3_column_int64(st, 11);
            outRow.valid           = sqlite3_column_int(st, 12) != 0;
            return outRow.valid;
        }
    }

    bool removeTacticalManeuver(string idOrName) {
        string qStr = idOrName.strip();
        if (qStr.length == 0) return false;
        synchronized (_mtx) {
            if (_db is null || !tableExistsLocked("tactical_maneuvers")) return false;
            auto m = _snap.findManeuver(qStr);
            string targetId = (m !is null) ? cstrSlice(m.maneuverId.ptr, m.maneuverId.length).idup : qStr.toUpper();
            sqlite3_stmt* d1 = null;
            if (sqlite3_prepare_v2(_db, "DELETE FROM maneuver_steps WHERE maneuver_id=?1;", -1, &d1, null) == SQLITE_OK) {
                sqlite3_bind_text(d1, 1, targetId.toStringz(), -1, SQLITE_TRANSIENT);
                sqlite3_step(d1);
                sqlite3_finalize(d1);
            }
            sqlite3_stmt* d2 = null;
            if (sqlite3_prepare_v2(_db, "DELETE FROM tactical_maneuvers WHERE maneuver_id=?1;", -1, &d2, null) != SQLITE_OK) return false;
            sqlite3_bind_text(d2, 1, targetId.toStringz(), -1, SQLITE_TRANSIENT);
            bool ok = (sqlite3_step(d2) == SQLITE_DONE && sqlite3_changes(_db) > 0);
            sqlite3_finalize(d2);
            if (ok) reloadSnapshotLocked();
            return ok;
        }
    }

    bool persistProvisionedTarget(
        string canonicalName,
        string spokenAlias,
        string studioAxisPrefix,
        string motionAxisPrefix,
        string driveId,
        long ppiNum,
        long ppiDen,
        long softMinIn,
        long softMaxIn
    ) {
        string cn = canonicalName.strip().toUpper();
        string sp = spokenAlias.strip().toLower();
        if (cn.length == 0 || sp.length == 0) return false;
        MetaphoneKey mk = doubleMetaphone(sp);
        string mp = mk.priSlice().idup;
        string ms = mk.secSlice().idup;
        string nowUtc = Clock.currTime().toUTC().toISOExtString();
        synchronized (_mtx) {
            if (_db is null) return false;
            sqlite3_stmt* st = null;
            string q = "INSERT OR REPLACE INTO lexicon_targets " ~
                       "(target_id, canonical_name, spoken_alias, metaphone_pri, metaphone_sec, studio_axis_prefix, " ~
                       "motion_axis_prefix, drive_id, unit_mode, ppi_num, ppi_den, zero_offset_pulses, soft_min_num, " ~
                       "soft_min_den, soft_max_num, soft_max_den, max_handsfree_jog_thou, calibrated_at_utc) " ~
                       "VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, 'FRACTION_64', ?9, ?10, 0, ?11, 1, ?12, 1, 125, ?13);";
            if (sqlite3_prepare_v2(_db, q.toStringz(), -1, &st, null) != SQLITE_OK) return false;
            sqlite3_bind_text(st,   1, (cn ~ "_PRIMARY").toStringz(), -1, SQLITE_TRANSIENT);
            sqlite3_bind_text(st,   2, cn.toStringz(),                -1, SQLITE_TRANSIENT);
            sqlite3_bind_text(st,   3, sp.toStringz(),                -1, SQLITE_TRANSIENT);
            sqlite3_bind_text(st,   4, mp.toStringz(),                -1, SQLITE_TRANSIENT);
            sqlite3_bind_text(st,   5, ms.toStringz(),                -1, SQLITE_TRANSIENT);
            sqlite3_bind_text(st,   6, studioAxisPrefix.toStringz(),  -1, SQLITE_TRANSIENT);
            sqlite3_bind_text(st,   7, motionAxisPrefix.toStringz(),  -1, SQLITE_TRANSIENT);
            sqlite3_bind_text(st,   8, driveId.toStringz(),           -1, SQLITE_TRANSIENT);
            sqlite3_bind_int64(st,  9, ppiNum > 0 ? ppiNum : 10000);
            sqlite3_bind_int64(st, 10, ppiDen > 0 ? ppiDen : 1);
            sqlite3_bind_int64(st, 11, softMinIn);
            sqlite3_bind_int64(st, 12, softMaxIn > softMinIn ? softMaxIn : 48);
            sqlite3_bind_text(st,  13, nowUtc.toStringz(),            -1, SQLITE_TRANSIENT);
            bool ok = (sqlite3_step(st) == SQLITE_DONE);
            sqlite3_finalize(st);
            if (ok) reloadSnapshotLocked();
            return ok;
        }
    }

    bool persistMacro(string macroName, string desc, const(MacroStepSpec)[] steps) {
        string cleanName = macroName.strip().toLower();
        if (cleanName.length == 0 || steps.length == 0) return false;
        string nowUtc = Clock.currTime().toUTC().toISOExtString();

        synchronized (_mtx) {
            if (_db is null) return false;
            execSqlLocked(`
                CREATE TABLE IF NOT EXISTS tactical_maneuvers (
                    maneuver_id TEXT PRIMARY KEY,
                    display_name TEXT NOT NULL,
                    trigger_aliases TEXT NOT NULL,
                    precondition_expr TEXT NOT NULL DEFAULT '1',
                    description TEXT NOT NULL,
                    is_user_defined INTEGER NOT NULL DEFAULT 0
                );
                CREATE TABLE IF NOT EXISTS maneuver_steps (
                    maneuver_id TEXT NOT NULL,
                    step_order INTEGER NOT NULL,
                    step_op TEXT NOT NULL,
                    target_ref TEXT NOT NULL DEFAULT '',
                    param_str TEXT NOT NULL DEFAULT '',
                    timeout_ms INTEGER NOT NULL DEFAULT 2000,
                    PRIMARY KEY (maneuver_id, step_order),
                    FOREIGN KEY (maneuver_id) REFERENCES tactical_maneuvers(maneuver_id) ON DELETE CASCADE
                );
            `);
            execSqlLocked("BEGIN IMMEDIATE;");
            sqlite3_stmt* st1 = null;
            string q1 = "INSERT OR REPLACE INTO macros (macro_name, description, created_utc) VALUES (?1, ?2, ?3);";
            if (sqlite3_prepare_v2(_db, q1.toStringz(), -1, &st1, null) != SQLITE_OK) {
                execSqlLocked("ROLLBACK;");
                return false;
            }
            sqlite3_bind_text(st1, 1, cleanName.toStringz(), -1, SQLITE_TRANSIENT);
            sqlite3_bind_text(st1, 2, desc.toStringz(), -1, SQLITE_TRANSIENT);
            sqlite3_bind_text(st1, 3, nowUtc.toStringz(), -1, SQLITE_TRANSIENT);
            bool ok = (sqlite3_step(st1) == SQLITE_DONE);
            sqlite3_finalize(st1);

            if (ok) {
                sqlite3_stmt* delSt = null;
                if (sqlite3_prepare_v2(_db, "DELETE FROM macro_steps WHERE macro_name=?1;", -1, &delSt, null) == SQLITE_OK) {
                    sqlite3_bind_text(delSt, 1, cleanName.toStringz(), -1, SQLITE_TRANSIENT);
                    sqlite3_step(delSt);
                    sqlite3_finalize(delSt);
                }
                string q2 = "INSERT INTO macro_steps (macro_name, step_order, atom_name, target_name, val_num, val_den) " ~
                            "VALUES (?1, ?2, ?3, ?4, ?5, ?6);";
                foreach (i, ref s; steps) {
                    sqlite3_stmt* st2 = null;
                    if (sqlite3_prepare_v2(_db, q2.toStringz(), -1, &st2, null) != SQLITE_OK) { ok = false; break; }
                    string an = cstrSlice(s.atomName.ptr, s.atomName.length).idup;
                    string tn = cstrSlice(s.targetName.ptr, s.targetName.length).idup;
                    sqlite3_bind_text(st2,  1, cleanName.toStringz(), -1, SQLITE_TRANSIENT);
                    sqlite3_bind_int(st2,   2, cast(int)(i + 1));
                    sqlite3_bind_text(st2,  3, an.toStringz(), -1, SQLITE_TRANSIENT);
                    sqlite3_bind_text(st2,  4, tn.toStringz(), -1, SQLITE_TRANSIENT);
                    sqlite3_bind_int64(st2, 5, s.valNum);
                    sqlite3_bind_int64(st2, 6, s.valDen);
                    if (sqlite3_step(st2) != SQLITE_DONE) ok = false;
                    sqlite3_finalize(st2);
                    if (!ok) break;
                }
            }

            if (!ok) {
                execSqlLocked("ROLLBACK;");
                return false;
            }
            execSqlLocked("COMMIT;");
            reloadSnapshotLocked();
            return true;
        }
    }

    bool upsertPhraseClip(
        string clipKey,
        string spokenText,
        string prosody,
        int sampleRateHz,
        const(short)[] pcm16,
        const(ubyte)[] opusBlob
    ) {
        if (clipKey.length == 0 || pcm16.length == 0) return false;
        synchronized (_mtx) {
            if (_db is null) return false;
            sqlite3_stmt* st = null;
            string sql = "INSERT OR REPLACE INTO phrase_vault " ~
                         "(clip_key, spoken_text, prosody, sample_rate_hz, sample_count, pcm16_blob, opus_blob) " ~
                         "VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7);";
            if (sqlite3_prepare_v2(_db, sql.toStringz(), -1, &st, null) != SQLITE_OK) return false;
            sqlite3_bind_text(st, 1, clipKey.toStringz(), -1, SQLITE_TRANSIENT);
            sqlite3_bind_text(st, 2, spokenText.toStringz(), -1, SQLITE_TRANSIENT);
            sqlite3_bind_text(st, 3, prosody.toStringz(), -1, SQLITE_TRANSIENT);
            sqlite3_bind_int(st,  4, sampleRateHz);
            sqlite3_bind_int(st,  5, cast(int)pcm16.length);
            sqlite3_bind_blob(st, 6, pcm16.ptr, cast(int)(pcm16.length * short.sizeof), SQLITE_TRANSIENT);
            if (opusBlob.length > 0) {
                sqlite3_bind_blob(st, 7, opusBlob.ptr, cast(int)opusBlob.length, SQLITE_TRANSIENT);
            } else {
                ubyte[1] z = [0];
                sqlite3_bind_blob(st, 7, z.ptr, 1, SQLITE_TRANSIENT);
            }
            bool ok = (sqlite3_step(st) == SQLITE_DONE);
            sqlite3_finalize(st);
            return ok;
        }
    }

    size_t loadAllPhraseClips(scope void delegate(string key, int sr, const(short)[] pcm) sink) {
        synchronized (_mtx) {
            if (_db is null) return 0;
            sqlite3_stmt* st = null;
            string q = "SELECT clip_key, sample_rate_hz, sample_count, pcm16_blob FROM phrase_vault ORDER BY clip_key ASC;";
            if (sqlite3_prepare_v2(_db, q.toStringz(), -1, &st, null) != SQLITE_OK) return 0;
            scope (exit) sqlite3_finalize(st);
            size_t cnt = 0;
            while (sqlite3_step(st) == SQLITE_ROW) {
                string key = colText(st, 0);
                int sr     = sqlite3_column_int(st, 1);
                int nSamps = sqlite3_column_int(st, 2);
                int nBytes = sqlite3_column_bytes(st, 3);
                auto ptr   = cast(const(short)*)sqlite3_column_blob(st, 3);
                if (ptr !is null && nSamps > 0 && nBytes >= cast(int)(nSamps * short.sizeof)) {
                    sink(key, sr, ptr[0 .. cast(size_t)nSamps]);
                    cnt++;
                }
            }
            return cnt;
        }
    }

    // ------------------------------------------------------------------------
    // v0.7.0 Multi-Station Registry, Remote Manifest Sync & Standalone Notes
    // ------------------------------------------------------------------------
    bool upsertPairedStudio(
        string stationId,
        string aliasName,
        string endpointUrl,
        string hmacSecret,
        string manifestJson = "{}",
        long lastSeenMs = 0,
        bool makeDefault = false
    ) {
        string cleanId = stationId.strip();
        string cleanAlias = aliasName.strip().toLower();
        string cleanUrl = endpointUrl.strip();
        string cleanSec = hmacSecret.strip().toLower();
        if (cleanId.length == 0 || cleanAlias.length == 0 || cleanUrl.length == 0 || cleanSec.length == 0) {
            return false;
        }
        synchronized (_mtx) {
            if (_db is null) return false;
            bool firstStation = (rowCountLocked("paired_studios") == 0);
            int defFlag = (makeDefault || firstStation) ? 1 : 0;
            if (defFlag != 0) {
                execSqlLocked("UPDATE paired_studios SET is_default = 0;");
            } else {
                // Preserve existing is_default if updating an already-default station
                sqlite3_stmt* chk = null;
                if (sqlite3_prepare_v2(_db, "SELECT is_default FROM paired_studios WHERE station_id=?1 OR lower(alias)=?2 LIMIT 1;", -1, &chk, null) == SQLITE_OK) {
                    scope (exit) sqlite3_finalize(chk);
                    sqlite3_bind_text(chk, 1, cleanId.toStringz(), -1, SQLITE_TRANSIENT);
                    sqlite3_bind_text(chk, 2, cleanAlias.toStringz(), -1, SQLITE_TRANSIENT);
                    if (sqlite3_step(chk) == SQLITE_ROW && sqlite3_column_int(chk, 0) != 0) {
                        defFlag = 1;
                    }
                }
            }
            // Remove any stale station_id holding the same alias
            sqlite3_stmt* delDup = null;
            if (sqlite3_prepare_v2(_db, "DELETE FROM paired_studios WHERE lower(alias)=?1 AND station_id!=?2;", -1, &delDup, null) == SQLITE_OK) {
                scope (exit) sqlite3_finalize(delDup);
                sqlite3_bind_text(delDup, 1, cleanAlias.toStringz(), -1, SQLITE_TRANSIENT);
                sqlite3_bind_text(delDup, 2, cleanId.toStringz(), -1, SQLITE_TRANSIENT);
                sqlite3_step(delDup);
            }
            sqlite3_stmt* st = null;
            enum string sql = "INSERT INTO paired_studios (station_id, alias, endpoint_url, hmac_secret, last_seen_ms, manifest_json, is_default) " ~
                              "VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7) " ~
                              "ON CONFLICT(station_id) DO UPDATE SET alias=excluded.alias, endpoint_url=excluded.endpoint_url, " ~
                              "hmac_secret=excluded.hmac_secret, last_seen_ms=excluded.last_seen_ms, manifest_json=excluded.manifest_json, is_default=excluded.is_default;";
            if (sqlite3_prepare_v2(_db, sql.toStringz(), -1, &st, null) != SQLITE_OK) return false;
            sqlite3_bind_text(st, 1, cleanId.toStringz(), -1, SQLITE_TRANSIENT);
            sqlite3_bind_text(st, 2, cleanAlias.toStringz(), -1, SQLITE_TRANSIENT);
            sqlite3_bind_text(st, 3, cleanUrl.toStringz(), -1, SQLITE_TRANSIENT);
            sqlite3_bind_text(st, 4, cleanSec.toStringz(), -1, SQLITE_TRANSIENT);
            sqlite3_bind_int64(st, 5, lastSeenMs);
            sqlite3_bind_text(st, 6, (manifestJson.length ? manifestJson : "{}").toStringz(), -1, SQLITE_TRANSIENT);
            sqlite3_bind_int(st, 7, defFlag);
            bool ok = (sqlite3_step(st) == SQLITE_DONE);
            sqlite3_finalize(st);
            if (ok && manifestJson.length > 2) {
                syncStationManifestJsonLocked(cleanId, manifestJson, lastSeenMs);
            }
            if (ok) reloadSnapshotLocked();
            return ok;
        }
    }

    private void syncStationManifestJsonLocked(string stationId, string manifestJson, long lastSeenMs) {
        if (_db is null || stationId.length == 0 || manifestJson.length < 2) return;
        try {
            auto j = parseJSON(manifestJson);
            if (j.type != JSONType.object) return;

            sqlite3_stmt* upSt = null;
            if (sqlite3_prepare_v2(_db, "UPDATE paired_studios SET manifest_json=?1, last_seen_ms=?2 WHERE station_id=?3;", -1, &upSt, null) == SQLITE_OK) {
                scope (exit) sqlite3_finalize(upSt);
                sqlite3_bind_text(upSt, 1, manifestJson.toStringz(), -1, SQLITE_TRANSIENT);
                sqlite3_bind_int64(upSt, 2, lastSeenMs);
                sqlite3_bind_text(upSt, 3, stationId.toStringz(), -1, SQLITE_TRANSIENT);
                sqlite3_step(upSt);
            }

            sqlite3_stmt* dc = null;
            if (sqlite3_prepare_v2(_db, "DELETE FROM remote_callables WHERE station_id=?1;", -1, &dc, null) == SQLITE_OK) {
                scope (exit) sqlite3_finalize(dc);
                sqlite3_bind_text(dc, 1, stationId.toStringz(), -1, SQLITE_TRANSIENT);
                sqlite3_step(dc);
            }
            if ("callable_blocks" in j && j["callable_blocks"].type == JSONType.array) {
                sqlite3_stmt* ic = null;
                enum string cSql = "INSERT OR REPLACE INTO remote_callables (station_id, block_name, execution_class, bob_min_tier, require_confirm, spoken_alias, params_json, description) VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8);";
                if (sqlite3_prepare_v2(_db, cSql.toStringz(), -1, &ic, null) == SQLITE_OK) {
                    scope (exit) sqlite3_finalize(ic);
                    foreach (bi; j["callable_blocks"].array) {
                        if (bi.type != JSONType.object || "name" !in bi || bi["name"].type != JSONType.string) continue;
                        string bName = bi["name"].str.strip();
                        if (bName.length == 0) continue;
                        string execCls = ("execution_class" in bi && bi["execution_class"].type == JSONType.string)
                            ? bi["execution_class"].str : "MACHINE_ACTUATION";
                        int minT = ("bob_min_tier" in bi && bi["bob_min_tier"].type == JSONType.integer)
                            ? cast(int)bi["bob_min_tier"].integer : 1;
                        int reqC = ("bob_require_confirm" in bi && bi["bob_require_confirm"].type == JSONType.true_) ? 1 : 0;
                        string spAl = ("bob_spoken_alias" in bi && bi["bob_spoken_alias"].type == JSONType.string)
                            ? bi["bob_spoken_alias"].str : "";
                        string pJson = ("parameters" in bi) ? bi["parameters"].toString() : "[]";
                        string desc = ("description" in bi && bi["description"].type == JSONType.string)
                            ? bi["description"].str : "";

                        sqlite3_reset(ic);
                        sqlite3_clear_bindings(ic);
                        sqlite3_bind_text(ic, 1, stationId.toStringz(), -1, SQLITE_TRANSIENT);
                        sqlite3_bind_text(ic, 2, bName.toStringz(), -1, SQLITE_TRANSIENT);
                        sqlite3_bind_text(ic, 3, execCls.toStringz(), -1, SQLITE_TRANSIENT);
                        sqlite3_bind_int(ic,  4, minT);
                        sqlite3_bind_int(ic,  5, reqC);
                        sqlite3_bind_text(ic, 6, spAl.toStringz(), -1, SQLITE_TRANSIENT);
                        sqlite3_bind_text(ic, 7, pJson.toStringz(), -1, SQLITE_TRANSIENT);
                        sqlite3_bind_text(ic, 8, desc.toStringz(), -1, SQLITE_TRANSIENT);
                        sqlite3_step(ic);
                    }
                }
            }

            sqlite3_stmt* dt = null;
            if (sqlite3_prepare_v2(_db, "DELETE FROM remote_tags WHERE station_id=?1;", -1, &dt, null) == SQLITE_OK) {
                scope (exit) sqlite3_finalize(dt);
                sqlite3_bind_text(dt, 1, stationId.toStringz(), -1, SQLITE_TRANSIENT);
                sqlite3_step(dt);
            }
            if ("exposed_globals" in j && j["exposed_globals"].type == JSONType.array) {
                sqlite3_stmt* it = null;
                enum string tSql = "INSERT OR REPLACE INTO remote_tags (station_id, tag_key, var_type, bob_exposure, bob_min_tier, description) VALUES (?1, ?2, ?3, ?4, ?5, ?6);";
                if (sqlite3_prepare_v2(_db, tSql.toStringz(), -1, &it, null) == SQLITE_OK) {
                    scope (exit) sqlite3_finalize(it);
                    foreach (gi; j["exposed_globals"].array) {
                        if (gi.type != JSONType.object || "key" !in gi || gi["key"].type != JSONType.string) continue;
                        string tk = gi["key"].str.strip();
                        if (tk.length == 0) continue;
                        string vt = ("var_type" in gi && gi["var_type"].type == JSONType.string) ? gi["var_type"].str : "float";
                        string be = ("bob_exposure" in gi && gi["bob_exposure"].type == JSONType.string) ? gi["bob_exposure"].str : "BOB_READABLE";
                        int minT = ("bob_min_tier" in gi && gi["bob_min_tier"].type == JSONType.integer) ? cast(int)gi["bob_min_tier"].integer : 1;
                        string desc = ("description" in gi && gi["description"].type == JSONType.string) ? gi["description"].str : "";

                        sqlite3_reset(it);
                        sqlite3_clear_bindings(it);
                        sqlite3_bind_text(it, 1, stationId.toStringz(), -1, SQLITE_TRANSIENT);
                        sqlite3_bind_text(it, 2, tk.toStringz(), -1, SQLITE_TRANSIENT);
                        sqlite3_bind_text(it, 3, vt.toStringz(), -1, SQLITE_TRANSIENT);
                        sqlite3_bind_text(it, 4, be.toStringz(), -1, SQLITE_TRANSIENT);
                        sqlite3_bind_int(it,  5, minT);
                        sqlite3_bind_text(it, 6, desc.toStringz(), -1, SQLITE_TRANSIENT);
                        sqlite3_step(it);
                    }
                }
            }
        } catch (Throwable) {}
    }

    bool syncStationManifestJson(string stationId, string manifestJson, long lastSeenMs) {
        synchronized (_mtx) {
            if (_db is null) return false;
            syncStationManifestJsonLocked(stationId, manifestJson, lastSeenMs);
            reloadSnapshotLocked();
            return true;
        }
    }

    string getPairedStudioManifestJson(string stationIdOrAlias) {
        string q = stationIdOrAlias.strip();
        if (q.length == 0) return "{}";
        synchronized (_mtx) {
            if (_db is null || !tableExistsLocked("paired_studios")) return "{}";
            sqlite3_stmt* st = null;
            if (sqlite3_prepare_v2(_db, "SELECT manifest_json FROM paired_studios WHERE station_id=?1 OR lower(alias)=lower(?1) LIMIT 1;", -1, &st, null) == SQLITE_OK) {
                scope (exit) sqlite3_finalize(st);
                sqlite3_bind_text(st, 1, q.toStringz(), -1, SQLITE_TRANSIENT);
                if (sqlite3_step(st) == SQLITE_ROW) {
                    string mj = colText(st, 0);
                    return mj.length ? mj : "{}";
                }
            }
        }
        return "{}";
    }

    bool setDefaultPairedStudio(string aliasOrId) {
        string q = aliasOrId.strip();
        synchronized (_mtx) {
            if (_db is null || !tableExistsLocked("paired_studios")) return false;
            execSqlLocked("UPDATE paired_studios SET is_default = 0;");
            if (q.length == 0) {
                reloadSnapshotLocked();
                return true;
            }
            sqlite3_stmt* st = null;
            if (sqlite3_prepare_v2(_db, "UPDATE paired_studios SET is_default = 1 WHERE lower(alias)=lower(?1) OR station_id=?1;", -1, &st, null) != SQLITE_OK) {
                return false;
            }
            sqlite3_bind_text(st, 1, q.toStringz(), -1, SQLITE_TRANSIENT);
            bool ok = (sqlite3_step(st) == SQLITE_DONE && sqlite3_changes(_db) > 0);
            sqlite3_finalize(st);
            reloadSnapshotLocked();
            return ok;
        }
    }

    bool removePairedStudio(string aliasOrId) {
        string q = aliasOrId.strip();
        if (q.length == 0) return false;
        synchronized (_mtx) {
            if (_db is null || !tableExistsLocked("paired_studios")) return false;
            string foundId = "";
            sqlite3_stmt* fSt = null;
            if (sqlite3_prepare_v2(_db, "SELECT station_id FROM paired_studios WHERE lower(alias)=lower(?1) OR station_id=?1 LIMIT 1;", -1, &fSt, null) == SQLITE_OK) {
                scope (exit) sqlite3_finalize(fSt);
                sqlite3_bind_text(fSt, 1, q.toStringz(), -1, SQLITE_TRANSIENT);
                if (sqlite3_step(fSt) == SQLITE_ROW) foundId = colText(fSt, 0);
            }
            if (foundId.length == 0) return false;
            sqlite3_stmt* d1 = null;
            if (sqlite3_prepare_v2(_db, "DELETE FROM remote_callables WHERE station_id=?1;", -1, &d1, null) == SQLITE_OK) {
                sqlite3_bind_text(d1, 1, foundId.toStringz(), -1, SQLITE_TRANSIENT);
                sqlite3_step(d1);
                sqlite3_finalize(d1);
            }
            sqlite3_stmt* d2 = null;
            if (sqlite3_prepare_v2(_db, "DELETE FROM remote_tags WHERE station_id=?1;", -1, &d2, null) == SQLITE_OK) {
                sqlite3_bind_text(d2, 1, foundId.toStringz(), -1, SQLITE_TRANSIENT);
                sqlite3_step(d2);
                sqlite3_finalize(d2);
            }
            sqlite3_stmt* d3 = null;
            if (sqlite3_prepare_v2(_db, "DELETE FROM paired_studios WHERE station_id=?1;", -1, &d3, null) != SQLITE_OK) return false;
            sqlite3_bind_text(d3, 1, foundId.toStringz(), -1, SQLITE_TRANSIENT);
            bool ok = (sqlite3_step(d3) == SQLITE_DONE && sqlite3_changes(_db) > 0);
            sqlite3_finalize(d3);
            if (ok) reloadSnapshotLocked();
            return ok;
        }
    }

    long addOperatorNote(string noteText) {
        string clean = noteText.strip();
        if (clean.length == 0) return 0;
        synchronized (_mtx) {
            if (_db is null) return 0;
            sqlite3_stmt* st = null;
            if (sqlite3_prepare_v2(_db, "INSERT INTO operator_notes (note_text) VALUES (?1);", -1, &st, null) != SQLITE_OK) return 0;
            sqlite3_bind_text(st, 1, clean.toStringz(), -1, SQLITE_TRANSIENT);
            bool ok = (sqlite3_step(st) == SQLITE_DONE);
            sqlite3_finalize(st);
            return ok ? cast(long)sqlite3_last_insert_rowid(_db) : 0;
        }
    }

    OperatorNoteRow[] listOperatorNotes(int limit = 10) {
        OperatorNoteRow[] rows;
        synchronized (_mtx) {
            if (_db is null || !tableExistsLocked("operator_notes")) return rows;
            sqlite3_stmt* st = null;
            if (sqlite3_prepare_v2(_db, "SELECT id, recorded_utc, note_text FROM operator_notes ORDER BY id DESC LIMIT ?1;", -1, &st, null) == SQLITE_OK) {
                scope (exit) sqlite3_finalize(st);
                sqlite3_bind_int(st, 1, limit > 0 ? limit : 10);
                while (sqlite3_step(st) == SQLITE_ROW) {
                    OperatorNoteRow r;
                    r.id = sqlite3_column_int64(st, 0);
                    copyFixed(r.recordedUtc, colText(st, 1));
                    copyFixed(r.noteText, colText(st, 2));
                    rows ~= r;
                }
            }
        }
        return rows;
    }

    bool upsertCustomDeck(string deckId, string displayName, string spokenAlias = "", string description = "") {
        string cleanId   = deckId.strip().toLower();
        string cleanName = displayName.strip();
        if (cleanId.length == 0 || cleanName.length == 0) return false;
        synchronized (_mtx) {
            if (_db is null) return false;
            sqlite3_stmt* st = null;
            enum string q = "INSERT INTO custom_decks (deck_id, display_name, spoken_alias, description) VALUES (?1, ?2, ?3, ?4) " ~
                            "ON CONFLICT(deck_id) DO UPDATE SET display_name=excluded.display_name, spoken_alias=excluded.spoken_alias, description=excluded.description;";
            if (sqlite3_prepare_v2(_db, q.toStringz(), -1, &st, null) != SQLITE_OK) return false;
            sqlite3_bind_text(st, 1, cleanId.toStringz(), -1, SQLITE_TRANSIENT);
            sqlite3_bind_text(st, 2, cleanName.toStringz(), -1, SQLITE_TRANSIENT);
            sqlite3_bind_text(st, 3, spokenAlias.strip().toStringz(), -1, SQLITE_TRANSIENT);
            sqlite3_bind_text(st, 4, description.strip().toStringz(), -1, SQLITE_TRANSIENT);
            bool ok = (sqlite3_step(st) == SQLITE_DONE);
            sqlite3_finalize(st);
            if (ok) reloadSnapshotLocked();
            return ok;
        }
    }

    bool addCustomDeckItem(
        string deckId,
        int slotOrder,
        string stationAlias,
        string itemKind,
        string targetRef,
        string labelOverride = "",
        string paramsJson = "{}"
    ) {
        string cleanDeck = deckId.strip().toLower();
        string cleanSt   = stationAlias.strip().toLower();
        string cleanRef  = targetRef.strip();
        if (cleanDeck.length == 0 || cleanSt.length == 0 || cleanRef.length == 0) return false;
        string cleanKind = itemKind.strip().length ? itemKind.strip().toUpper() : "CALLABLE";
        synchronized (_mtx) {
            if (_db is null) return false;
            sqlite3_stmt* st = null;
            enum string q = "INSERT OR REPLACE INTO custom_deck_items (deck_id, slot_order, station_alias, item_kind, target_ref, label_override, params_json) " ~
                            "VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7);";
            if (sqlite3_prepare_v2(_db, q.toStringz(), -1, &st, null) != SQLITE_OK) return false;
            sqlite3_bind_text(st, 1, cleanDeck.toStringz(), -1, SQLITE_TRANSIENT);
            sqlite3_bind_int(st,  2, slotOrder);
            sqlite3_bind_text(st, 3, cleanSt.toStringz(), -1, SQLITE_TRANSIENT);
            sqlite3_bind_text(st, 4, cleanKind.toStringz(), -1, SQLITE_TRANSIENT);
            sqlite3_bind_text(st, 5, cleanRef.toStringz(), -1, SQLITE_TRANSIENT);
            sqlite3_bind_text(st, 6, labelOverride.strip().toStringz(), -1, SQLITE_TRANSIENT);
            sqlite3_bind_text(st, 7, (paramsJson.strip().length ? paramsJson.strip() : "{}").toStringz(), -1, SQLITE_TRANSIENT);
            bool ok = (sqlite3_step(st) == SQLITE_DONE);
            sqlite3_finalize(st);
            if (ok) reloadSnapshotLocked();
            return ok;
        }
    }

    bool removeCustomDeck(string deckId) {
        string cleanId = deckId.strip().toLower();
        if (cleanId.length == 0) return false;
        synchronized (_mtx) {
            if (_db is null) return false;
            sqlite3_stmt* d1 = null;
            if (sqlite3_prepare_v2(_db, "DELETE FROM custom_deck_items WHERE lower(deck_id)=?1;", -1, &d1, null) == SQLITE_OK) {
                sqlite3_bind_text(d1, 1, cleanId.toStringz(), -1, SQLITE_TRANSIENT);
                sqlite3_step(d1);
                sqlite3_finalize(d1);
            }
            sqlite3_stmt* d2 = null;
            if (sqlite3_prepare_v2(_db, "DELETE FROM custom_decks WHERE lower(deck_id)=?1;", -1, &d2, null) != SQLITE_OK) return false;
            sqlite3_bind_text(d2, 1, cleanId.toStringz(), -1, SQLITE_TRANSIENT);
            bool ok = (sqlite3_step(d2) == SQLITE_DONE && sqlite3_changes(_db) > 0);
            sqlite3_finalize(d2);
            if (ok) reloadSnapshotLocked();
            return ok;
        }
    }

    string buildWhisperInitialPrompt() {
        auto s = snapshot();
        string[] vocab = [
            "Mech-Bob", "Mech-Studio", "Order 66", "Command Deck", "Studio portal",
            "backstop", "miter clamp", "spindle", "sixteenth", "thirty-second",
            "sixty-fourth", "EtherCAT", "YouTube", "night light", "Saturdays", "weekdays", "weekends"
        ];
        foreach (i; 0 .. s.numPairedStudios) {
            string al = cstrSlice(s.pairedStudios[i].aliasName.ptr, s.pairedStudios[i].aliasName.length).idup.strip();
            if (al.length > 0) vocab ~= al;
        }
        foreach (i; 0 .. s.numRemoteCallables) {
            string bn = cstrSlice(s.remoteCallables[i].blockName.ptr, s.remoteCallables[i].blockName.length).idup.strip();
            if (bn.length > 0) vocab ~= bn.replace("_", " ");
            string sp = cstrSlice(s.remoteCallables[i].spokenAlias.ptr, s.remoteCallables[i].spokenAlias.length).idup.strip();
            foreach (part; sp.split("|")) {
                string clean = part.strip();
                if (clean.length > 0) vocab ~= clean;
            }
        }
        foreach (i; 0 .. s.numRemoteTags) {
            string tk = cstrSlice(s.remoteTags[i].tagKey.ptr, s.remoteTags[i].tagKey.length).idup.strip();
            ptrdiff_t dot = tk.indexOf('.');
            string leaf = (dot >= 0 && dot + 1 < cast(ptrdiff_t)tk.length) ? tk[cast(size_t)(dot + 1) .. $] : tk;
            if (leaf.length > 0) vocab ~= leaf.replace("_", " ").toLower();
        }
        string[] dedup;
        foreach (v; vocab) {
            bool seen = false;
            foreach (d; dedup) if (d.toLower() == v.toLower()) { seen = true; break; }
            if (!seen) dedup ~= v;
            if (dedup.length >= 64) break;
        }
        return "Industrial shop voice commands and stations: " ~ dedup.join(", ") ~ ".";
    }

    string buildGear1Jsgf(scope bool delegate(string word) wordKnown = null) {
        bool phraseAllowed(string ph) {
            if (!isCleanAsciiWords(ph)) return false;
            if (wordKnown is null) return true;
            foreach (tok; ph.split()) {
                if (tok.length > 0 && !wordKnown(tok)) return false;
            }
            return true;
        }

        string[] filterAlts(const(string)[] rawAlts, string fallbackWord) {
            string[] outList;
            foreach (a; rawAlts) {
                string clean = a.strip().toLower();
                if (clean.length == 0 || !phraseAllowed(clean)) continue;
                bool dup = false;
                foreach (ex; outList) if (ex == clean) { dup = true; break; }
                if (!dup) outList ~= clean;
            }
            if (outList.length == 0) outList ~= fallbackWord;
            return outList;
        }

        auto s = snapshot();
        string[] seedTargets = [
            "backstop", "the backstop", "fence", "gauge", "clamp", "miter clamp", "the miter clamp",
            "vise", "saw", "blade", "spindle", "the spindle", "air pressure", "cpu temp", "cpu temperature",
            "outdoor temp", "wind gusts", "ethercat", "motor", "axis zero", "it", "that"
        ];
        foreach (i; 0 .. s.numTargets) {
            string al = cstrSlice(s.targets[i].spokenAlias.ptr, s.targets[i].spokenAlias.length).idup.strip().toLower();
            if (al.length > 0) seedTargets ~= al;
        }
        foreach (i; 0 .. s.numRemoteTags) {
            string tk = cstrSlice(s.remoteTags[i].tagKey.ptr, s.remoteTags[i].tagKey.length).idup.strip();
            ptrdiff_t dot = tk.indexOf('.');
            string leaf = (dot >= 0 && dot + 1 < cast(ptrdiff_t)tk.length) ? tk[cast(size_t)(dot + 1) .. $] : tk;
            string normLeaf = leaf.replace("_", " ").replace(".", " ").strip().toLower();
            if (normLeaf.length > 0) seedTargets ~= normLeaf;
        }
        string[] targetAlts = filterAlts(seedTargets, "backstop");

        string[] seedStations = ["alpha", "bravo", "vulcan sim", "workstation sim", "saw sim"];
        string[] seedPresets  = ["youtube", "browser", "calculator", "terminal"];
        foreach (i; 0 .. s.numPairedStudios) {
            string stAl = cstrSlice(s.pairedStudios[i].aliasName.ptr, s.pairedStudios[i].aliasName.length).idup
                .replace("-", " ").replace("_", " ").strip().toLower();
            if (stAl.length > 0) seedStations ~= stAl;

            // Extract URL preset spoken aliases from stored station manifest JSON if present
            string stId = cstrSlice(s.pairedStudios[i].stationId.ptr, s.pairedStudios[i].stationId.length).idup;
            if (stId.length > 0) {
                string mj = getPairedStudioManifestJson(stId);
                if (mj.length > 2) {
                    try {
                        auto rootJ = parseJSON(mj);
                        if ("url_presets" in rootJ && rootJ["url_presets"].type == JSONType.array) {
                            foreach (ref pj; rootJ["url_presets"].array) {
                                if ("preset_key" in pj && pj["preset_key"].type == JSONType.string) {
                                    string pk = pj["preset_key"].str.replace("_", " ").replace("-", " ").strip().toLower();
                                    if (pk.length > 0) seedPresets ~= pk;
                                }
                                if ("spoken_alias" in pj && pj["spoken_alias"].type == JSONType.string) {
                                    foreach (pa; pj["spoken_alias"].str.split("|")) {
                                        string cl = pa.replace("_", " ").replace("-", " ").strip().toLower();
                                        if (cl.length > 5 && cl[0 .. 5] == "open ") cl = cl[5 .. $].strip();
                                        if (cl.length > 0) seedPresets ~= cl;
                                    }
                                }
                            }
                        }
                    } catch (Throwable) {}
                }
            }
        }
        string[] stationAlts = filterAlts(seedStations, "alpha");
        string[] presetAlts  = filterAlts(seedPresets, "youtube");

        string[] seedVerbs = [
            "move", "index", "send", "set", "go to", "bump", "nudge", "jog", "shave",
            "enable", "arm", "disable", "disarm", "home", "extend", "retract", "unclamp",
            "kill", "shut down", "shut off", "drop", "kick on", "fire", "energize",
            "warn me", "alert me", "announce", "diagnose", "status",
            "where is", "what is", "calculate", "clear", "reset", "stop", "halt"
        ];
        foreach (i; 0 .. s.numVerbs) {
            string vp = cstrSlice(s.verbs[i].phrase.ptr, s.verbs[i].phrase.length).idup.strip().toLower();
            if (vp.length > 0) seedVerbs ~= vp;
        }
        foreach (i; 0 .. s.numRemoteCallables) {
            string sp = cstrSlice(s.remoteCallables[i].spokenAlias.ptr, s.remoteCallables[i].spokenAlias.length).idup;
            foreach (part; sp.split("|")) {
                string clean = part.replace("_", " ").strip().toLower();
                if (clean.length > 0) seedVerbs ~= clean;
            }
            string bn = cstrSlice(s.remoteCallables[i].blockName.ptr, s.remoteCallables[i].blockName.length).idup
                .replace("_", " ").strip().toLower();
            if (bn.length > 0) seedVerbs ~= bn;
        }
        string[] verbAlts = filterAlts(seedVerbs, "move");

        string[] politeAlts = filterAlts([
            "please", "could you please", "go ahead and", "i need you to",
            "do me a favor and", "make sure to", "actually", "make that", "actually make that"
        ], "please");

        string[] corrAlts = filterAlts([
            "no wait", "scratch that", "cancel that", "actually", "i mean"
        ], "no wait");

        string[] hingeAlts = filterAlts([
            "if", "when", "whenever", "once", "unless", "except", "without",
            "never let", "dont let", "do not let", "block", "then", "and", "or"
        ], "when");

        string[] cmpAlts = filterAlts([
            "climbs", "climbs past", "climbs above", "exceeds", "goes over", "above", "over",
            "falls", "falls below", "drops", "drops under", "drops below", "under", "below",
            "drops out", "opens", "is open", "closes", "is closed", "closed", "makes", "turns on", "turns off"
        ], "above");

        string[] unitAlts = filterAlts([
            "inch", "inches", "feet", "foot", "thou", "tenths", "pulses", "degrees", "psi", "mph"
        ], "inches");

        string[] durAlts = filterAlts([
            "half a second", "a quarter second", "a quarter minute", "five hundred milliseconds"
        ], "half a second");

        string[] order66Alts = filterAlts([
            "execute order sixty six", "hey bob execute order sixty six", "bob execute order sixty six", "order sixty six"
        ], "stop");

        string[] confirmAlts = filterAlts([
            "go", "yes", "confirm", "cancel", "no", "stop", "halt", "abort", "never mind", "nevermind", "commit"
        ], "go");

        // Bounded Free-Order Phrase-Island JSGF:
        // Supports standard verb-first commands, target-first commands ("backstop go ahead and shave..."),
        // condition-first & action-first rules, UNLESS prohibitions, bare EXPECT_SLOT replies,
        // mid-utterance repairs, and explicit <order66> fast-path without requiring <verb> at index 0.
        return "#JSGF V1.0;\n" ~
               "grammar bob_gear1;\n" ~
               "<ones>    = one | two | three | four | five | six | seven | eight | nine;\n" ~
               "<teens>   = ten | eleven | twelve | thirteen | fourteen | fifteen | sixteen | seventeen | eighteen | nineteen;\n" ~
               "<tens>    = twenty | thirty | forty | fifty | sixty | seventy | eighty | ninety;\n" ~
               "<whole>   = zero | <ones> | <teens> | <tens> [<ones>] | one hundred;\n" ~
               "<fnum>    = a | an | <ones> | <teens> | <tens> [<ones>] | for | to;\n" ~
               "<denom>   = half | quarter | quarters | fourth | fourths | eighth | eighths |\n" ~
               "            sixteenth | sixteenths | thirty second | thirty seconds | sixty fourth | sixty fourths;\n" ~
               "<frac>    = <fnum> <denom>;\n" ~
               "<unit>    = " ~ unitAlts.join(" | ") ~ ";\n" ~
               "<meas>    = <whole> [and <frac>] [<unit>] | <frac> [<unit>];\n" ~
               "<expr>    = [half of] <meas> [(plus | minus) <meas>];\n" ~
               "<dur>     = [for] (" ~ durAlts.join(" | ") ~ " | <whole> [and a half] (second | seconds | minute | minutes));\n" ~
               "<polite>  = " ~ politeAlts.join(" | ") ~ ";\n" ~
               "<corr>    = " ~ corrAlts.join(" | ") ~ ";\n" ~
               "<station> = " ~ stationAlts.join(" | ") ~ ";\n" ~
               "<preset>  = " ~ presetAlts.join(" | ") ~ ";\n" ~
               "<target>  = " ~ targetAlts.join(" | ") ~ ";\n" ~
               "<verb>    = " ~ verbAlts.join(" | ") ~ ";\n" ~
               "<hinge>   = " ~ hingeAlts.join(" | ") ~ ";\n" ~
               "<cmp>     = " ~ cmpAlts.join(" | ") ~ ";\n" ~
               "<dir>     = forward | back | to | there;\n" ~
               "<delta>   = (shave | take) <meas> [off [of that | that | [of] <meas>]] | (add | bump | nudge) [forward | back] <meas>;\n" ~
               "<confirm> = " ~ confirmAlts.join(" | ") ~ ";\n" ~
               "<order66> = " ~ order66Alts.join(" | ") ~ ";\n" ~
               "<wake>    = hey bob | ok bob | okay bob | yo bob;\n" ~
               "<hostcmd> = (open | launch) <preset> [on <station>];\n" ~
               "<deckmod> = all | host | motion | io | rules;\n" ~
               "<deckcmd> = (bring up | open | read) [the] command deck [(for | on) <station>] |\n" ~
               "            bring up [the] <deckmod> module [on <station>] |\n" ~
               "            open studio portal [(for | on) <station>] |\n" ~
               "            [run] option <ones> | close deck;\n" ~
               "<island>  = [<polite>] <verb> [<target>] [<dir>] [<expr>] [on <station>] [fault] |\n" ~
               "            attach to <station> | detach [station] | tell <station> to <verb> [<target>] |\n" ~
               "            [<polite>] <target> [<polite>] (<delta> | <verb> [<dir>] [<expr>] | move) |\n" ~
               "            [<hinge>] <target> <cmp> [<meas>] [<dur>] |\n" ~
               "            <hinge> (<target> [<verb>] | <verb> [<target>]) |\n" ~
               "            [<polite>] <expr> [<dur>] |\n" ~
               "            <dur> |\n" ~
               "            <corr>;\n" ~
               "public <command> = <order66> |\n" ~
               "                   <confirm> |\n" ~
               "                   <wake> |\n" ~
               "                   [<wake>] <hostcmd> |\n" ~
               "                   [<wake>] <deckcmd> |\n" ~
               "                   [hey bob] <island> [<island> [<island>]];\n";
    }

    string[] extractDynamicAsrWords() {
        auto s = snapshot();
        string[] rawPhrases;
        foreach (i; 0 .. s.numPairedStudios) {
            rawPhrases ~= cstrSlice(s.pairedStudios[i].aliasName.ptr, s.pairedStudios[i].aliasName.length).idup;
            string stId = cstrSlice(s.pairedStudios[i].stationId.ptr, s.pairedStudios[i].stationId.length).idup;
            if (stId.length > 0) {
                string mj = getPairedStudioManifestJson(stId);
                if (mj.length > 2) {
                    try {
                        auto rootJ = parseJSON(mj);
                        if ("url_presets" in rootJ && rootJ["url_presets"].type == JSONType.array) {
                            foreach (ref pj; rootJ["url_presets"].array) {
                                if ("preset_key" in pj && pj["preset_key"].type == JSONType.string) rawPhrases ~= pj["preset_key"].str;
                                if ("spoken_alias" in pj && pj["spoken_alias"].type == JSONType.string) {
                                    foreach (pa; pj["spoken_alias"].str.split("|")) rawPhrases ~= pa;
                                }
                            }
                        }
                    } catch (Throwable) {}
                }
            }
        }
        foreach (i; 0 .. s.numRemoteCallables) {
            rawPhrases ~= cstrSlice(s.remoteCallables[i].blockName.ptr, s.remoteCallables[i].blockName.length).idup;
            string sp = cstrSlice(s.remoteCallables[i].spokenAlias.ptr, s.remoteCallables[i].spokenAlias.length).idup;
            foreach (part; sp.split("|")) rawPhrases ~= part;
        }
        string[] words;
        foreach (ph; rawPhrases) {
            string norm = ph.replace("-", " ").replace("_", " ").replace(".", " ").strip().toLower();
            foreach (tok; norm.split()) {
                if (!isCleanAsciiWords(tok)) continue;
                bool seen = false;
                foreach (w; words) if (w == tok) { seen = true; break; }
                if (!seen) words ~= tok;
            }
        }
        return words;
    }

    static string buildGear0Jsgf() {
        return "#JSGF V1.0;\n" ~
               "grammar bob_gear0;\n" ~
               "public <wake_or_halt> = hey bob | yo bob | okay bob | bob stop | bob halt | stop | halt | ok bob | bob | order sixty six | execute order sixty six;\n";
    }

    static string buildGear2Jsgf() {
        return "#JSGF V1.0;\n" ~
               "grammar bob_gear2;\n" ~
               "<alias_word> = engage | release | retract | advance | cycle | lock | unlock | park | clamp | home | enable | disable | move | bump | clear | cancel;\n" ~
               "public <teach> = [<alias_word>] [means] <alias_word> [axis | fault];\n";
    }
}

private bool isCleanAsciiWords(string s) pure nothrow @nogc {
    foreach (char c; s) {
        bool ok = (c >= 'a' && c <= 'z') || c == ' ';
        if (!ok) return false;
    }
    return s.length > 0;
}
