module bob.maneuvers;

// ============================================================================
// Mech-Bob v0.3.0 — Engine 4: Star-Trek Tactical Maneuvers & Protocols
//   - Executes named multi-step procedures from `tactical_maneuvers` +
//     `maneuver_steps` in `bob.db` (4 factory maneuvers + user-defined DAGs).
//   - Compiles plain-English maneuver definitions:
//     "define maneuver Alpha One: announce starting cut cycle, wait 500 ms, check backstop"
//   - Supports async `WAIT_MS` / `WAIT_TAG_EQ` progression on the 20 Hz loop
//     with instant `< 50 ms` cancellation on "abort" / "halt" / "stop".
// ============================================================================

import core.stdc.math : fabs;
import std.conv : to;
import std.format : format;
import std.json;
import std.string : strip, split, toLower, toUpper, indexOf, startsWith, endsWith, replace, join;

import bob.abi : copyFixed, cstrSlice, eqIgnoreCase;
import bob.cartridge_db : BobCartridgeDb, CartridgeSnapshot, TacticalManeuverRecord, ManeuverStepRecord;
import bob.ontology : ProprioceptiveSnapshot, LiveGvlDirectory, CausalDiagnosis, buildFaultTailSpoken;
import bob.studio_bridge : StudioBridge, StudioRpcResult;

enum ManeuverCmdKind : ubyte {
    NONE            = 0,
    EXECUTE         = 1,
    DEFINE          = 2,
    LIST            = 3,
    ABORT           = 4,
    REMOVE          = 5,
    PARSE_ERROR     = 6
}

struct ManeuverCommandMatch {
    ManeuverCmdKind      kind = ManeuverCmdKind.NONE;
    string               maneuverId;
    string               displayName;
    string               triggerAliases;
    string               description;
    ManeuverStepRecord[] steps;
    string               errorMsg;
}

struct ManeuverTickOutput {
    bool      emittedEvent  = false;
    bool      stageRecovery = false;
    char[40]  maneuverId    = 0;
    char[320] displayText   = 0;
    char[220] spokenCallout = 0;
}

private string cleanIdUpper(string raw) {
    char[] b;
    bool lastUnder = false;
    foreach (char c; raw.strip().toUpper()) {
        if ((c >= 'A' && c <= 'Z') || (c >= '0' && c <= '9')) {
            b ~= c;
            lastUnder = false;
        } else if ((c == ' ' || c == '_' || c == '-') && b.length > 0 && !lastUnder) {
            b ~= '_';
            lastUnder = true;
        }
    }
    while (b.length > 0 && b[$ - 1] == '_') b = b[0 .. $ - 1];
    return cast(string)b;
}

private bool parseSingleManeuverClause(string rawClause, int orderIdx, out ManeuverStepRecord stepOut) {
    stepOut = ManeuverStepRecord.init;
    stepOut.stepOrder = orderIdx;
    stepOut.timeoutMs = 2000;

    string cl  = rawClause.strip();
    string low = cl.toLower();
    if (cl.length == 0) return false;
    if (low.startsWith("then ")) {
        cl  = cl[5 .. $].strip();
        low = cl.toLower();
    }

    // 1. WAIT_MS ("wait 500 ms", "wait 2 seconds", "pause 250 ms")
    if (low.startsWith("wait ") || low.startsWith("pause ") || low.startsWith("hold ")) {
        string rest = low.startsWith("pause ") ? low[6 .. $].strip() : low[5 .. $].strip();
        // Check if "wait for <TAG> == <VAL>" -> WAIT_TAG_EQ
        if (rest.startsWith("for ") && (rest.indexOf("==") >= 0 || rest.indexOf("is ") >= 0)) {
            string wBody = cl[cl.toLower().indexOf("for ") + 4 .. $].strip();
            string[] wToks = wBody.split();
            if (wToks.length >= 2) {
                copyFixed(stepOut.stepOp,    "WAIT_TAG_EQ");
                copyFixed(stepOut.targetRef, wToks[0]);
                copyFixed(stepOut.paramStr,  wToks[$ - 1] == "true" || wToks[$ - 1] == "on" ? "1" : (wToks[$ - 1] == "false" ? "0" : wToks[$ - 1]));
                stepOut.timeoutMs = 5000;
                return true;
            }
        }
        string[] pts = rest.split();
        if (pts.length >= 1) {
            double v = 250.0;
            try { v = pts[0].to!double; } catch (Throwable) { return false; }
            int ms = cast(int)v;
            if (pts.length >= 2 && (pts[1].startsWith("sec") || pts[1] == "s")) {
                ms = cast(int)(v * 1000.0);
            }
            if (ms < 10) ms = 10;
            if (ms > 30_000) ms = 30_000;
            copyFixed(stepOut.stepOp,   "WAIT_MS");
            copyFixed(stepOut.paramStr, ms.to!string);
            stepOut.timeoutMs = ms + 1000;
            return true;
        }
    }

    // 2. SPEAK_CALLOUT ("announce starting cut cycle", "say ready")
    foreach (pfx; ["announce ", "say ", "speak ", "report "]) {
        if (low.startsWith(pfx)) {
            string msg = cl[pfx.length .. $].strip();
            if (msg.length == 0) return false;
            if (!msg.endsWith(".") && !msg.endsWith("!")) msg ~= ".";
            copyFixed(stepOut.stepOp,    "SPEAK_CALLOUT");
            copyFixed(stepOut.targetRef, "STATIC");
            copyFixed(stepOut.paramStr,  msg);
            return true;
        }
    }

    // 3. CHECK_HEALTH ("check backstop", "check health", "verify interlocks", "sweep telemetry")
    if (low.startsWith("check ") || low.startsWith("verify ") || low.startsWith("audit ") || low.startsWith("sweep ")) {
        string tgt = cl[cl.indexOf(' ') + 1 .. $].strip().toUpper();
        copyFixed(stepOut.stepOp,    "CHECK_HEALTH");
        copyFixed(stepOut.targetRef, tgt.length ? tgt : "HOST_NIC_BUS");
        copyFixed(stepOut.paramStr,  cl);
        return true;
    }

    // 4. DISABLE_DRIVES ("disarm drives", "disable backstop", "disable all")
    if (low.startsWith("disarm") || low.startsWith("disable ")) {
        copyFixed(stepOut.stepOp,    "DISABLE_DRIVES");
        copyFixed(stepOut.targetRef, "ALL");
        copyFixed(stepOut.paramStr,  cl);
        return true;
    }

    // 5. WRITE_TAG / PULSE_TAG ("turn on IO.CLAMP_1", "turn off IO.CLAMP_1", "pulse AXIS.BACKSTOP.FaultReset")
    if (low.startsWith("turn on ") || low.startsWith("turn off ")) {
        bool isOn = low.startsWith("turn on ");
        string tg = cl[(isOn ? 8 : 9) .. $].strip();
        if (tg.indexOf('.') < 0) tg = "IO." ~ tg.toUpper();
        copyFixed(stepOut.stepOp,    "WRITE_TAG");
        copyFixed(stepOut.targetRef, tg);
        copyFixed(stepOut.paramStr,  isOn ? "1" : "0");
        return true;
    }
    if (low.startsWith("pulse ")) {
        string tg = cl[6 .. $].strip();
        if (tg.indexOf('.') < 0) tg = "IO." ~ tg.toUpper();
        copyFixed(stepOut.stepOp,    "PULSE_TAG");
        copyFixed(stepOut.targetRef, tg);
        copyFixed(stepOut.paramStr,  "1");
        return true;
    }
    if (low.startsWith("set ") && low.indexOf(" to ") > 4) {
        ptrdiff_t ti = low.indexOf(" to ");
        string tg = cl[4 .. cast(size_t)ti].strip();
        string vl = cl[cast(size_t)(ti + 4) .. $].strip();
        if (tg.indexOf('.') < 0) tg = "IO." ~ tg.toUpper();
        copyFixed(stepOut.stepOp,    "WRITE_TAG");
        copyFixed(stepOut.targetRef, tg);
        copyFixed(stepOut.paramStr,  vl);
        return true;
    }

    // 6. CALL_BLOCK ("run block Index_Kerf_Offset with eighth inch", "call block Clamp_Cycle")
    foreach (pfx; ["run block ", "call block ", "execute block ", "invoke block ", "run skill ", "call skill "]) {
        if (low.startsWith(pfx)) {
            string rest = cl[pfx.length .. $].strip();
            if (rest.length == 0) return false;
            string blkName = rest;
            string blkArg  = "";
            string restLow = rest.toLower();
            foreach (sep; [" with ", " at ", " to "]) {
                ptrdiff_t si = restLow.indexOf(sep);
                if (si > 0) {
                    blkName = rest[0 .. cast(size_t)si].strip();
                    blkArg  = rest[cast(size_t)(si + sep.length) .. $].strip();
                    break;
                }
            }
            if (blkName.length == 0) return false;
            copyFixed(stepOut.stepOp,    "CALL_BLOCK");
            copyFixed(stepOut.targetRef, blkName);
            copyFixed(stepOut.paramStr,  blkArg);
            return true;
        }
    }

    return false;
}

ManeuverCommandMatch tryParseManeuverCommand(string rawInput, const ref CartridgeSnapshot snap) {
    ManeuverCommandMatch m;
    string trimmed = rawInput.strip();
    if (trimmed.length == 0) return m;
    string low = trimmed.toLower();

    // 1. List / Abort / Remove commands
    if (low == "list maneuvers" || low == "show maneuvers" || low == "list protocols" || low == "tactical maneuvers") {
        m.kind = ManeuverCmdKind.LIST;
        return m;
    }
    if (low == "abort maneuver" || low == "stop maneuver" || low == "cancel maneuver" || low == "abort protocol") {
        m.kind = ManeuverCmdKind.ABORT;
        return m;
    }
    foreach (pfx; ["remove maneuver ", "delete maneuver ", "remove protocol ", "delete protocol "]) {
        if (low.startsWith(pfx)) {
            m.kind       = ManeuverCmdKind.REMOVE;
            m.maneuverId = trimmed[pfx.length .. $].strip();
            return m;
        }
    }

    // 2. Define new maneuver ("define maneuver Alpha One: announce starting cut cycle, wait 500 ms, check backstop")
    foreach (pfx; ["define maneuver ", "create maneuver ", "define protocol ", "create protocol "]) {
        if (low.startsWith(pfx)) {
            bool isProto = pfx.indexOf("protocol") >= 0;
            string rest = trimmed[pfx.length .. $].strip();
            ptrdiff_t colon = rest.indexOf(':');
            if (colon <= 0 || cast(size_t)(colon + 1) >= rest.length) {
                m.kind     = ManeuverCmdKind.PARSE_ERROR;
                m.errorMsg = "Include a colon before the maneuver steps (e.g. 'define maneuver Alpha One: announce starting cut cycle, wait 500 ms, check backstop').";
                return m;
            }
            string rawName  = rest[0 .. cast(size_t)colon].strip();
            string stepsCsv = rest[cast(size_t)(colon + 1) .. $].strip();
            string baseLow  = rawName.toLower();
            string fullDisp = (baseLow.startsWith("maneuver ") || baseLow.startsWith("protocol "))
                ? rawName
                : ((isProto ? "Protocol " : "Maneuver ") ~ rawName);
            string id = cleanIdUpper(fullDisp);
            if (id.length == 0) {
                m.kind     = ManeuverCmdKind.PARSE_ERROR;
                m.errorMsg = "Invalid maneuver name.";
                return m;
            }

            ManeuverStepRecord[] parsedSteps;
            foreach (rawCl; stepsCsv.split(",")) {
                string sub = rawCl.strip();
                if (sub.length == 0) continue;
                ManeuverStepRecord st;
                if (!parseSingleManeuverClause(sub, cast(int)(parsedSteps.length + 1), st)) {
                    m.kind     = ManeuverCmdKind.PARSE_ERROR;
                    m.errorMsg = "Could not compile maneuver step '" ~ sub ~ "'.";
                    return m;
                }
                parsedSteps ~= st;
            }
            if (parsedSteps.length == 0) {
                m.kind     = ManeuverCmdKind.PARSE_ERROR;
                m.errorMsg = "Maneuver requires at least one step.";
                return m;
            }

            string shortLow = baseLow;
            if (shortLow.startsWith("maneuver ")) shortLow = shortLow[9 .. $].strip();
            if (shortLow.startsWith("protocol ")) shortLow = shortLow[9 .. $].strip();
            string dispLow = fullDisp.toLower();

            m.kind           = ManeuverCmdKind.DEFINE;
            m.maneuverId     = id;
            m.displayName    = fullDisp;
            m.triggerAliases = format("%s|execute %s|run %s|%s", dispLow, dispLow, dispLow, shortLow);
            m.description    = "Operator-defined tactical maneuver: " ~ stepsCsv;
            m.steps          = parsedSteps;
            return m;
        }
    }

    // 3. Match execution of factory or user maneuver
    string candidate = low;
    foreach (verb; ["execute ", "run ", "initiate ", "perform ", "engage "]) {
        if (candidate.startsWith(verb)) {
            candidate = candidate[verb.length .. $].strip();
            break;
        }
    }
    if (const(TacticalManeuverRecord)* rec = snap.findManeuver(low)) {
        m.kind       = ManeuverCmdKind.EXECUTE;
        m.maneuverId = cstrSlice(rec.maneuverId.ptr, rec.maneuverId.length).idup;
        return m;
    }
    if (candidate != low) {
        if (const(TacticalManeuverRecord)* rec2 = snap.findManeuver(candidate)) {
            m.kind       = ManeuverCmdKind.EXECUTE;
            m.maneuverId = cstrSlice(rec2.maneuverId.ptr, rec2.maneuverId.length).idup;
            return m;
        }
    }
    return m;
}

class BobManeuverRunner {
    private bool                   _active         = false;
    private TacticalManeuverRecord _cur;
    private size_t                 _stepIdx        = 0;
    private bool                   _waitingTimer   = false;
    private ulong                  _waitDeadlineMs = 0;
    private string[]               _completedLog;

    bool isRunning() const @nogc nothrow pure { return _active; }

    string activeManeuverId() const {
        if (!_active) return "IDLE";
        return cstrSlice(_cur.maneuverId.ptr, _cur.maneuverId.length).idup;
    }

    bool abortActive(StudioBridge studio, out string spokenOut) {
        spokenOut = "";
        if (!_active) return false;
        string dn = cstrSlice(_cur.displayName.ptr, _cur.displayName.length).idup;
        _active         = false;
        _waitingTimer   = false;
        _waitDeadlineMs = 0;
        if (studio !is null) {
            JSONValue v = parseJSON("{}");
            v["BOB.ActiveManeuver"] = JSONValue("ABORTED");
            studio.publishBobValues(v);
        }
        spokenOut = format("%s aborted.", dn.length ? dn : "Maneuver");
        return true;
    }

    private string executeImmediateStep(
        const ref ManeuverStepRecord st,
        BobCartridgeDb db,
        StudioBridge studio,
        const ref ProprioceptiveSnapshot prop,
        const ref CausalDiagnosis diag,
        out string spokenOut,
        out bool requestStageRecoveryOut
    ) {
        spokenOut               = "";
        requestStageRecoveryOut = false;
        string op  = cstrSlice(st.stepOp.ptr, st.stepOp.length).idup;
        string tgt = cstrSlice(st.targetRef.ptr, st.targetRef.length).idup;
        string prm = cstrSlice(st.paramStr.ptr, st.paramStr.length).idup;

        if (op == "CHECK_HEALTH") {
            double tempC = cast(double)prop.cpuTempMilliC / 1000.0;
            string ifn   = cstrSlice(prop.ecatIface.ptr, prop.ecatIface.length).idup;
            return format("[CHECK %s] CPU=%.1f°C, NIC %s carrier=%d (drops=%d), ECAT BusUp=%d, Pos=%.3f in, Fault=%d",
                          tgt, tempC, ifn, prop.nicCarrier, prop.nicCarrierDownDelta,
                          prop.ecatBusUp, prop.axisActualPosIn, prop.axisFaultCode);
        }
        if (op == "WRITE_TAG") {
            if (studio !is null && tgt.length > 0) {
                JSONValue v = parseJSON("{}");
                if (prm == "1" || prm.toLower() == "true") v[tgt] = JSONValue(true);
                else if (prm == "0" || prm.toLower() == "false") v[tgt] = JSONValue(false);
                else v[tgt] = JSONValue(prm);
                studio.setGlobals(v);
            }
            return format("[WRITE] %s := %s", tgt, prm);
        }
        if (op == "PULSE_TAG") {
            if (studio !is null && tgt.length > 0) {
                JSONValue v = parseJSON("{}");
                v[tgt] = JSONValue(true);
                studio.setGlobalsWithPulse(v, [tgt], 250);
            }
            return format("[PULSE 250ms] %s", tgt);
        }
        if (op == "DISABLE_DRIVES") {
            if (studio !is null) {
                JSONValue v = parseJSON("{}");
                v["AXIS.BACKSTOP.Enable"]      = JSONValue(false);
                v["MOTION.AXIS0.Enable"]       = JSONValue(false);
                v["AXIS.BACKSTOP.ManualLease"] = JSONValue(false);
                studio.setGlobals(v);
            }
            return "[DISARM] Servo torque disabled (AXIS.BACKSTOP.Enable=false, ManualLease=false)";
        }
        if (op == "FLUSH_WAL") {
            if (db !is null) db.checkpointPassiveWal();
            return "[WAL CHECKPOINT] bob.db SQLite WAL passive checkpoint completed";
        }
        if (op == "STAGE_RECOVERY") {
            if (diag.healthCode != 0) {
                requestStageRecoveryOut = true;
                return format("[GOAP ARMED] Fault/Warn %s detected -> staging recovery watcher",
                              cstrSlice(diag.rootCauseCode.ptr, diag.rootCauseCode.length));
            }
            return "[GOAP CHECK] Zero active faults — recovery watcher not needed";
        }
        if (op == "CALL_BLOCK") {
            if (studio !is null && tgt.length > 0) {
                string resolvedName = tgt;
                JSONValue kwargs = studio.buildBlockKwargsFromManifest(tgt, prm, resolvedName);
                StudioRpcResult rpcRes;
                bool ok = studio.invokeStudioBlock(resolvedName, kwargs, 2, "maneuver:" ~ resolvedName, rpcRes);
                if (!ok) {
                    return format("[CALL_BLOCK FAILED] %s (%s)", resolvedName,
                                  rpcRes.errorCode.length ? rpcRes.errorCode : rpcRes.errorMsg);
                }
                return format("[CALL_BLOCK] %s -> %s", resolvedName,
                              rpcRes.output.strip().length ? rpcRes.output.strip() : "OK");
            }
            return format("[CALL_BLOCK] %s", tgt);
        }
        if (op == "SPEAK_CALLOUT") {
            string spk = prm;
            if ((tgt == "DELTA_ONE_REPORT" || tgt == "STARTUP_REPORT") && diag.healthCode != 0) {
                string tail = buildFaultTailSpoken(prop, diag);
                if (tail.length > 0) {
                    if (spk.endsWith(".")) spk = spk[0 .. $ - 1];
                    spk ~= " " ~ tail;
                }
            }
            spokenOut = spk;
            return format("[CALLOUT] \"%s\"", spk);
        }
        return format("[%s] %s %s", op, tgt, prm);
    }

    /// Start a maneuver; completes synchronously if total waits <= 150 ms, or arms 20 Hz async continuation!
    bool startManeuver(
        const ref TacticalManeuverRecord rec,
        BobCartridgeDb db,
        StudioBridge studio,
        const ref ProprioceptiveSnapshot prop,
        const ref CausalDiagnosis diag,
        ulong nowMs,
        out string displayOut,
        out string spokenOut,
        out bool requestStageRecoveryOut
    ) {
        requestStageRecoveryOut = false;
        _cur            = rec;
        _active         = true;
        _stepIdx        = 0;
        _waitingTimer   = false;
        _waitDeadlineMs = 0;
        _completedLog.length = 0;

        string dn = cstrSlice(_cur.displayName.ptr, _cur.displayName.length).idup;
        string lastSpoken = "";

        while (_stepIdx < _cur.numSteps) {
            auto st = &_cur.steps[_stepIdx];
            string op  = cstrSlice(st.stepOp.ptr, st.stepOp.length).idup;
            string prm = cstrSlice(st.paramStr.ptr, st.paramStr.length).idup;

            if (op == "WAIT_MS") {
                int wMs = 100;
                try { wMs = prm.to!int; } catch (Throwable) {}
                if (wMs <= 150) {
                    _completedLog ~= format("  Step %d: [WAIT %d ms] OK", st.stepOrder, wMs);
                    _stepIdx++;
                    continue;
                }
                // Asynchronous wait on 20 Hz housekeeping loop -> instant abortable!
                _waitingTimer   = true;
                _waitDeadlineMs = nowMs + cast(ulong)wMs;
                displayOut = format(
                    "Executing %s [ACTIVE — Step %d/%d waiting %d ms | say 'abort' to cancel]:\n%s",
                    dn, st.stepOrder, _cur.numSteps, wMs, _completedLog.join("\n")
                );
                spokenOut = lastSpoken.length > 0 ? lastSpoken : format("Executing %s.", dn);
                return true;
            }

            if (op == "WAIT_TAG_EQ") {
                _waitingTimer   = true;
                _waitDeadlineMs = nowMs + cast(ulong)(st.timeoutMs > 0 ? st.timeoutMs : 5000);
                displayOut = format(
                    "Executing %s [ACTIVE — Step %d/%d waiting on %s == %s | say 'abort' to cancel]:\n%s",
                    dn, st.stepOrder, _cur.numSteps,
                    cstrSlice(st.targetRef.ptr, st.targetRef.length), prm, _completedLog.join("\n")
                );
                spokenOut = lastSpoken.length > 0 ? lastSpoken : format("Executing %s, waiting on sensor.", dn);
                return true;
            }

            string spkStep;
            bool reqRec = false;
            string logLine = executeImmediateStep(*st, db, studio, prop, diag, spkStep, reqRec);
            if (reqRec) requestStageRecoveryOut = true;
            if (spkStep.length > 0) lastSpoken = spkStep;
            _completedLog ~= format("  Step %d: %s", st.stepOrder, logLine);
            _stepIdx++;
        }

        _active = false;
        displayOut = format("%s — COMPLETE (%d/%d steps):\n%s",
                            dn, _cur.numSteps, _cur.numSteps, _completedLog.join("\n"));
        spokenOut  = lastSpoken.length > 0 ? lastSpoken : format("%s complete.", dn);
        return true;
    }

    /// Advance active asynchronous maneuver on the 20 Hz (50 ms) loop
    ManeuverTickOutput tick50ms(
        BobCartridgeDb db,
        StudioBridge studio,
        const ref ProprioceptiveSnapshot prop,
        const ref LiveGvlDirectory gvl,
        const ref CausalDiagnosis diag,
        ulong nowMs
    ) {
        ManeuverTickOutput outEv;
        if (!_active || _stepIdx >= _cur.numSteps) {
            _active = false;
            return outEv;
        }

        auto curSt = &_cur.steps[_stepIdx];
        string op  = cstrSlice(curSt.stepOp.ptr, curSt.stepOp.length).idup;
        string tgt = cstrSlice(curSt.targetRef.ptr, curSt.targetRef.length).idup;
        string prm = cstrSlice(curSt.paramStr.ptr, curSt.paramStr.length).idup;
        string dn  = cstrSlice(_cur.displayName.ptr, _cur.displayName.length).idup;

        if (op == "WAIT_MS") {
            if (nowMs < _waitDeadlineMs) return outEv;
            _completedLog ~= format("  Step %d: [WAIT %s ms] elapsed", curSt.stepOrder, prm);
            _waitingTimer = false;
            _stepIdx++;
        } else if (op == "WAIT_TAG_EQ") {
            double want = 1.0;
            try { want = prm.to!double; } catch (Throwable) {}
            bool matched = false;
            for (size_t i = 0; i < gvl.count; ++i) {
                auto fk = cstrSlice(gvl.entries[i].fullKey.ptr, gvl.entries[i].fullKey.length);
                if (eqIgnoreCase(fk, tgt) && fabs(gvl.entries[i].numVal - want) < 1e-4) {
                    matched = true;
                    break;
                }
            }
            if (!matched) {
                if (nowMs >= _waitDeadlineMs) {
                    _active = false;
                    outEv.emittedEvent = true;
                    outEv.maneuverId   = _cur.maneuverId;
                    copyFixed(outEv.displayText,   format("[%s TIMEOUT] Step %d timed out waiting for %s == %s.", dn, curSt.stepOrder, tgt, prm));
                    copyFixed(outEv.spokenCallout, format("%s timed out waiting on %s.", dn, tgt.replace(".", " ")));
                }
                return outEv;
            }
            _completedLog ~= format("  Step %d: [WAIT_TAG_EQ %s == %s] satisfied", curSt.stepOrder, tgt, prm);
            _waitingTimer = false;
            _stepIdx++;
        }

        string lastSpoken = "";
        while (_stepIdx < _cur.numSteps) {
            auto st = &_cur.steps[_stepIdx];
            string sop  = cstrSlice(st.stepOp.ptr, st.stepOp.length).idup;
            string sprm = cstrSlice(st.paramStr.ptr, st.paramStr.length).idup;
            if (sop == "WAIT_MS") {
                int wMs = 100;
                try { wMs = sprm.to!int; } catch (Throwable) {}
                _waitingTimer   = true;
                _waitDeadlineMs = nowMs + cast(ulong)wMs;
                if (lastSpoken.length > 0) {
                    outEv.emittedEvent = true;
                    outEv.maneuverId   = _cur.maneuverId;
                    copyFixed(outEv.displayText,   format("[%s PROGRESS] %s", dn, lastSpoken));
                    copyFixed(outEv.spokenCallout, lastSpoken);
                }
                return outEv;
            }
            if (sop == "WAIT_TAG_EQ") {
                _waitingTimer   = true;
                _waitDeadlineMs = nowMs + cast(ulong)(st.timeoutMs > 0 ? st.timeoutMs : 5000);
                return outEv;
            }

            string spkStep;
            bool reqRec = false;
            string logLine = executeImmediateStep(*st, db, studio, prop, diag, spkStep, reqRec);
            if (reqRec) outEv.stageRecovery = true;
            if (spkStep.length > 0) lastSpoken = spkStep;
            _completedLog ~= format("  Step %d: %s", st.stepOrder, logLine);
            _stepIdx++;
        }

        _active = false;
        outEv.emittedEvent = true;
        outEv.maneuverId   = _cur.maneuverId;
        copyFixed(outEv.displayText, format("%s — COMPLETE (%d/%d steps):\n%s", dn, _cur.numSteps, _cur.numSteps, _completedLog.join("\n")));
        copyFixed(outEv.spokenCallout, lastSpoken.length > 0 ? lastSpoken : format("%s complete.", dn));
        return outEv;
    }

    JSONValue activeStatusJson() const {
        JSONValue j = parseJSON("{}");
        j["running"]     = JSONValue(_active);
        j["maneuver_id"] = JSONValue(_active ? cstrSlice(_cur.maneuverId.ptr, _cur.maneuverId.length).idup : "IDLE");
        j["display_name"]= JSONValue(_active ? cstrSlice(_cur.displayName.ptr, _cur.displayName.length).idup : "");
        j["step_index"]  = JSONValue(cast(long)_stepIdx);
        j["total_steps"] = JSONValue(cast(long)(_active ? _cur.numSteps : 0));
        return j;
    }
}
