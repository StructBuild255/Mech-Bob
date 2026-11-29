module bob.rules_engine;

// ============================================================================
// Mech-Bob v0.3.0 — Engine 2: Live `WHEN -> DO` Reactive ECA Rule Compiler &
// 20 Hz (50 ms) @nogc Edge-Triggered Supervisory Evaluator
//   - Compiles natural-language rules into `standing_rules` in `bob.db`
//   - Evaluates at 20 Hz on CPU 0 with RISING_EDGE hysteresis, `hold_ms`
//     debounce timer, `cooldown_ms`, and `one_shot` vs `repeating` discipline
//     (fires ONCE per transition — zero level-triggered spam!).
// ============================================================================

import core.stdc.math : fabs;
import std.conv : to;
import std.format : format;
import std.string : strip, split, toLower, toUpper, indexOf, startsWith, endsWith, replace, join;

import bob.abi : copyFixed, cstrSlice, eqIgnoreCase;
import bob.cartridge_db : BobCartridgeDb, CartridgeSnapshot, StandingRuleRecord, EnvironmentTelemetryRow;
import bob.ontology : ProprioceptiveSnapshot, LiveGvlDirectory;

enum EcaParseKind : ubyte {
    NONE         = 0,
    COMPILE_RULE = 1,
    LIST_RULES   = 2,
    PAUSE_RULE   = 3,
    RESUME_RULE  = 4,
    REMOVE_RULE  = 5,
    PARSE_ERROR  = 6
}

struct CompiledEcaSpec {
    string ruleName;
    string rawSource;
    string lhsSource;
    string cmpOp      = "==";
    double rhsVal     = 1.0;
    double hysteresis = 0.0;
    int    holdMs     = 0;
    int    cooldownMs = 2000;
    bool   oneShot    = false;
    string actionKind = "ANNOUNCE"; // ANNOUNCE | WRITE_GVL | PULSE_GVL | RUN_MANEUVER
    string actionTarget;
    string actionVal;
    string spokenCallout;
}

struct EcaCommandResolution {
    EcaParseKind    kind = EcaParseKind.NONE;
    int             targetRuleId = 0;
    CompiledEcaSpec spec;
    string          errorMsg;
}

struct FiredRuleEvent {
    int       ruleId = 0;
    bool      oneShot = false;
    char[64]  ruleName = 0;
    char[24]  actionKind = 0;
    char[64]  actionTarget = 0;
    char[64]  actionVal = 0;
    char[200] spokenCallout = 0;
    double    observedVal = 0.0;
}

private struct RuleRuntimeSlot {
    int   ruleId       = 0;
    bool  initialized  = false;
    bool  holding      = false;
    bool  latchedFired = false;
    ulong holdStartMs  = 0;
    ulong lastFireMs   = 0;
}

private string cleanTagToken(string s) {
    char[] outB;
    foreach (char c; s.strip()) {
        if ((c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') || (c >= '0' && c <= '9') || c == '_' || c == '.') {
            outB ~= c;
        }
    }
    return cast(string)outB;
}

private bool parseHoldDurationMs(ref string condText, out int holdMsOut) {
    holdMsOut = 0;
    string low = condText.toLower();
    ptrdiff_t fPos = low.indexOf(" for ");
    if (fPos < 0) return false;

    string before = condText[0 .. cast(size_t)fPos].strip();
    string after  = low[cast(size_t)(fPos + 5) .. $].strip();
    string[] parts = after.split();
    if (parts.length < 2) return false;

    double num = 0.0;
    try {
        num = parts[0].to!double;
    } catch (Throwable) {
        return false;
    }
    string unit = parts[1];
    if (unit.startsWith("ms") || unit.startsWith("millisecond")) {
        holdMsOut = cast(int)num;
    } else if (unit.startsWith("sec") || unit == "s") {
        holdMsOut = cast(int)(num * 1000.0);
    } else if (unit.startsWith("min")) {
        holdMsOut = cast(int)(num * 60_000.0);
    } else {
        return false;
    }
    condText = before;
    return true;
}

private bool parseConditionClause(
    string rawCond,
    out string lhsOut,
    out string opOut,
    out double rhsOut,
    out double hystOut,
    out int holdMsOut,
    out string humanDescOut
) {
    lhsOut       = "";
    opOut        = "==";
    rhsOut       = 1.0;
    hystOut      = 0.0;
    holdMsOut    = 0;
    humanDescOut = "";

    string cond = rawCond.strip();
    if (cond.length == 0) return false;
    parseHoldDurationMs(cond, holdMsOut);

    string low = cond.toLower();

    // 1. Natural NIC carrier link transitions ("enp8s0 drops link", "network link drops", "enp8s0 comes up")
    if ((low.indexOf("enp") >= 0 || low.indexOf("link") >= 0 || low.indexOf("carrier") >= 0 || low.indexOf("nic") >= 0) &&
        (low.indexOf("drop") >= 0 || low.indexOf("down") >= 0 || low.indexOf("lost") >= 0 || low.indexOf("disconnect") >= 0)) {
        lhsOut       = "PROP:nic_carrier";
        opOut        = "==";
        rhsOut       = 0.0;
        humanDescOut = "fieldbus Ethernet link drops";
        return true;
    }
    if ((low.indexOf("enp") >= 0 || low.indexOf("link") >= 0 || low.indexOf("carrier") >= 0) &&
        (low.indexOf("comes up") >= 0 || low.indexOf("restored") >= 0 || low.indexOf("up") >= 0)) {
        lhsOut       = "PROP:nic_carrier";
        opOut        = "==";
        rhsOut       = 1.0;
        humanDescOut = "fieldbus Ethernet link comes up";
        return true;
    }

    // 2. Natural EtherCAT bus state transitions ("EtherCAT bus comes up", "MOTION.ECAT.BusUp turns on")
    if ((low.indexOf("ethercat") >= 0 || low.indexOf("ecat") >= 0 || low.indexOf("motion.ecat.busup") >= 0) &&
        (low.indexOf("comes up") >= 0 || low.indexOf("turns on") >= 0 || low.indexOf("is up") >= 0 ||
         low.indexOf("operational") >= 0 || low.indexOf("== 1") >= 0 || low.indexOf("is true") >= 0)) {
        lhsOut       = "GVL:MOTION.ECAT.BusUp";
        opOut        = "==";
        rhsOut       = 1.0;
        humanDescOut = "EtherCAT bus reaches Operational";
        return true;
    }
    if ((low.indexOf("ethercat") >= 0 || low.indexOf("ecat") >= 0 || low.indexOf("motion.ecat.busup") >= 0) &&
        (low.indexOf("drops") >= 0 || low.indexOf("turns off") >= 0 || low.indexOf("goes down") >= 0 ||
         low.indexOf("offline") >= 0 || low.indexOf("== 0") >= 0 || low.indexOf("is false") >= 0)) {
        lhsOut       = "GVL:MOTION.ECAT.BusUp";
        opOut        = "==";
        rhsOut       = 0.0;
        humanDescOut = "EtherCAT bus drops offline";
        return true;
    }

    // 3. CPU thermal threshold ("CPU temp exceeds 60 degrees", "cpu temperature > 60")
    if (low.indexOf("cpu") >= 0 && (low.indexOf("temp") >= 0 || low.indexOf("thermal") >= 0 || low.indexOf("degree") >= 0)) {
        lhsOut  = "PROP:cpu_temp_c";
        opOut   = (low.indexOf("below") >= 0 || low.indexOf("<") >= 0) ? "<" : ">";
        rhsOut  = 60.0;
        hystOut = 1.0;
        foreach (tk; low.split()) {
            string numCand = cleanTagToken(tk);
            if (numCand.length > 0 && numCand[0] >= '0' && numCand[0] <= '9') {
                try { rhsOut = numCand.to!double; break; } catch (Throwable) {}
            }
        }
        humanDescOut = format("CPU temperature %s %.1f degrees Celsius", opOut == "<" ? "drops below" : "exceeds", rhsOut);
        return true;
    }

    // 3b. Outdoor weather thresholds ("when outdoor temp drops below 32 degrees", "when wind gusts exceed 15 mph")
    if ((low.indexOf("outdoor") >= 0 || low.indexOf("outside") >= 0) &&
        (low.indexOf("temp") >= 0 || low.indexOf("degree") >= 0 || low.indexOf("freez") >= 0 ||
         low.indexOf("cold") >= 0 || low.indexOf("hot") >= 0)) {
        lhsOut  = "PROP:outdoor_temp_f";
        opOut   = (low.indexOf("below") >= 0 || low.indexOf("drops") >= 0 || low.indexOf("under") >= 0 || low.indexOf("<") >= 0) ? "<" : ">";
        rhsOut  = (opOut == "<") ? 32.0 : 90.0;
        hystOut = 1.0;
        foreach (tk; low.split()) {
            string numCand = cleanTagToken(tk);
            if (numCand.length > 0 && ((numCand[0] >= '0' && numCand[0] <= '9') || (numCand[0] == '-' && numCand.length > 1))) {
                try { rhsOut = numCand.to!double; break; } catch (Throwable) {}
            }
        }
        humanDescOut = format("outdoor temperature %s %.1f degrees Fahrenheit", opOut == "<" ? "drops below" : "exceeds", rhsOut);
        return true;
    }
    if (low.indexOf("gust") >= 0) {
        lhsOut  = "PROP:wind_gust_mph";
        opOut   = (low.indexOf("below") >= 0 || low.indexOf("<") >= 0) ? "<" : ">";
        rhsOut  = 15.0;
        hystOut = 1.0;
        foreach (tk; low.split()) {
            string numCand = cleanTagToken(tk);
            if (numCand.length > 0 && numCand[0] >= '0' && numCand[0] <= '9') {
                try { rhsOut = numCand.to!double; break; } catch (Throwable) {}
            }
        }
        humanDescOut = format("wind gusts %s %.1f mph", opOut == "<" ? "drop below" : "exceed", rhsOut);
        return true;
    }
    if (low.indexOf("wind") >= 0) {
        lhsOut  = "PROP:wind_mph";
        opOut   = (low.indexOf("below") >= 0 || low.indexOf("<") >= 0) ? "<" : ">";
        rhsOut  = 15.0;
        hystOut = 1.0;
        foreach (tk; low.split()) {
            string numCand = cleanTagToken(tk);
            if (numCand.length > 0 && numCand[0] >= '0' && numCand[0] <= '9') {
                try { rhsOut = numCand.to!double; break; } catch (Throwable) {}
            }
        }
        humanDescOut = format("wind speed %s %.1f mph", opOut == "<" ? "drops below" : "exceeds", rhsOut);
        return true;
    }

    // 4. Explicit GVL tag / sensor expressions ("IO.PART_PRESENT turns on", "AXIS.BACKSTOP.FaultCode != 0")
    string[] toks = cond.split();
    if (toks.length == 0) return false;
    string rawTag = cleanTagToken(toks[0]);
    if (rawTag.length == 0) return false;
    string normTag = (rawTag.indexOf('.') >= 0) ? rawTag : ("IO." ~ rawTag.toUpper());
    lhsOut = "GVL:" ~ normTag;

    if (low.indexOf("turns on") >= 0 || low.indexOf("goes high") >= 0 || low.indexOf("is on") >= 0 || low.indexOf("is true") >= 0 || low.indexOf("becomes true") >= 0) {
        opOut  = "==";
        rhsOut = 1.0;
    } else if (low.indexOf("turns off") >= 0 || low.indexOf("goes low") >= 0 || low.indexOf("is off") >= 0 || low.indexOf("is false") >= 0 || low.indexOf("drops") >= 0) {
        opOut  = "==";
        rhsOut = 0.0;
    } else if (low.indexOf("exceeds") >= 0 || low.indexOf("above") >= 0 || low.indexOf("greater than") >= 0) {
        opOut   = ">";
        hystOut = 0.5;
        foreach (tk; toks[1 .. $]) {
            try { rhsOut = cleanTagToken(tk).to!double; break; } catch (Throwable) {}
        }
    } else if (low.indexOf("below") >= 0 || low.indexOf("less than") >= 0 || low.indexOf("under") >= 0) {
        opOut   = "<";
        hystOut = 0.5;
        foreach (tk; toks[1 .. $]) {
            try { rhsOut = cleanTagToken(tk).to!double; break; } catch (Throwable) {}
        }
    } else if (toks.length >= 3 && (toks[1] == "==" || toks[1] == "!=" || toks[1] == ">" || toks[1] == ">=" || toks[1] == "<" || toks[1] == "<=")) {
        opOut = toks[1];
        string vTok = toks[2].toLower();
        if (vTok == "true" || vTok == "on") rhsOut = 1.0;
        else if (vTok == "false" || vTok == "off") rhsOut = 0.0;
        else {
            try { rhsOut = cleanTagToken(toks[2]).to!double; } catch (Throwable) { return false; }
        }
    } else {
        return false;
    }

    humanDescOut = format("%s %s %.4g", normTag, opOut, rhsOut);
    return true;
}

private bool parseActionClause(
    string rawAct,
    string defaultAlertDesc,
    out string kindOut,
    out string targetOut,
    out string valOut,
    out string spokenOut
) {
    kindOut   = "ANNOUNCE";
    targetOut = "";
    valOut    = "";
    spokenOut = "";

    string act = rawAct.strip();
    string low = act.toLower();
    if (act.length == 0 || low == "alert me" || low == "notify me" || low == "tell me" || low == "warn me") {
        kindOut   = "ANNOUNCE";
        spokenOut = format("Standing watch alert: %s.", defaultAlertDesc);
        return true;
    }
    foreach (pfx; ["announce ", "say ", "speak ", "alert "]) {
        if (low.startsWith(pfx)) {
            string msg = act[pfx.length .. $].strip();
            if (msg.length > 0 && (msg[0] == '"' || msg[0] == '\'')) msg = msg[1 .. $];
            if (msg.length > 0 && (msg[$ - 1] == '"' || msg[$ - 1] == '\'')) msg = msg[0 .. $ - 1];
            kindOut   = "ANNOUNCE";
            spokenOut = msg.length ? (msg.endsWith(".") ? msg : (msg ~ ".")) : ("Standing watch alert: " ~ defaultAlertDesc ~ ".");
            return true;
        }
    }
    foreach (pfx; ["turn on ", "enable ", "energize ", "assert "]) {
        if (low.startsWith(pfx)) {
            string tg = cleanTagToken(act[pfx.length .. $]);
            if (tg.length == 0) return false;
            if (tg.indexOf('.') < 0) tg = "IO." ~ tg.toUpper();
            kindOut   = "WRITE_GVL";
            targetOut = tg;
            valOut    = "1";
            spokenOut = format("Rule triggered: turned on %s.", tg.replace(".", " ").replace("_", " "));
            return true;
        }
    }
    foreach (pfx; ["turn off ", "disable ", "de-energize ", "clear "]) {
        if (low.startsWith(pfx)) {
            string tg = cleanTagToken(act[pfx.length .. $]);
            if (tg.length == 0) return false;
            if (tg.indexOf('.') < 0) tg = "IO." ~ tg.toUpper();
            kindOut   = "WRITE_GVL";
            targetOut = tg;
            valOut    = "0";
            spokenOut = format("Rule triggered: turned off %s.", tg.replace(".", " ").replace("_", " "));
            return true;
        }
    }
    if (low.startsWith("pulse ")) {
        string tg = cleanTagToken(act["pulse ".length .. $]);
        if (tg.length == 0) return false;
        if (tg.indexOf('.') < 0) tg = "IO." ~ tg.toUpper();
        kindOut   = "PULSE_GVL";
        targetOut = tg;
        valOut    = "1";
        spokenOut = format("Rule triggered: pulsed %s.", tg.replace(".", " ").replace("_", " "));
        return true;
    }
    if (low.startsWith("set ")) {
        ptrdiff_t toIdx = low.indexOf(" to ");
        if (toIdx > 4) {
            string tg = cleanTagToken(act[4 .. cast(size_t)toIdx]);
            string vl = act[cast(size_t)(toIdx + 4) .. $].strip();
            if (tg.length > 0 && vl.length > 0) {
                if (tg.indexOf('.') < 0) tg = "IO." ~ tg.toUpper();
                if (vl.toLower() == "true" || vl.toLower() == "on") vl = "1";
                else if (vl.toLower() == "false" || vl.toLower() == "off") vl = "0";
                kindOut   = "WRITE_GVL";
                targetOut = tg;
                valOut    = vl;
                spokenOut = format("Rule triggered: set %s to %s.", tg.replace(".", " ").replace("_", " "), vl);
                return true;
            }
        }
    }
    foreach (pfx; ["execute maneuver ", "run maneuver ", "execute protocol ", "run protocol "]) {
        if (low.startsWith(pfx)) {
            string mn = act[pfx.length .. $].strip();
            if (mn.length == 0) return false;
            kindOut   = "RUN_MANEUVER";
            targetOut = mn;
            spokenOut = format("Rule triggered: executing %s.", mn);
            return true;
        }
    }
    foreach (pfx; ["run block ", "call block ", "execute block ", "invoke block ", "run skill ", "call skill "]) {
        if (low.startsWith(pfx)) {
            string rest = act[pfx.length .. $].strip();
            while (rest.length > 0 && (rest[$ - 1] == '.' || rest[$ - 1] == '!')) {
                rest = rest[0 .. $ - 1].strip();
            }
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
            kindOut   = "CALL_BLOCK";
            targetOut = blkName;
            valOut    = blkArg;
            spokenOut = format("Rule triggered: executed block %s.", blkName.replace(".", " ").replace("_", " "));
            return true;
        }
    }
    return false;
}

EcaCommandResolution tryParseEcaCommand(string rawInput) {
    EcaCommandResolution res;
    string trimmed = rawInput.strip();
    if (trimmed.length == 0) return res;
    string low = trimmed.toLower();

    // 1. Rule management commands
    if (low == "list rules" || low == "show rules" || low == "standing rules" || low == "active rules" || low == "what rules are active") {
        res.kind = EcaParseKind.LIST_RULES;
        return res;
    }
    foreach (pair; [
        ["pause rule ",   "PAUSE"],
        ["disable rule ", "PAUSE"],
        ["resume rule ",  "RESUME"],
        ["enable rule ",  "RESUME"],
        ["remove rule ",  "REMOVE"],
        ["delete rule ",  "REMOVE"]
    ]) {
        if (low.startsWith(pair[0])) {
            string idStr = cleanTagToken(low[pair[0].length .. $]);
            try {
                int id = idStr.to!int;
                res.targetRuleId = id;
                if (pair[1] == "PAUSE")       res.kind = EcaParseKind.PAUSE_RULE;
                else if (pair[1] == "RESUME") res.kind = EcaParseKind.RESUME_RULE;
                else                          res.kind = EcaParseKind.REMOVE_RULE;
                return res;
            } catch (Throwable) {}
        }
    }

    // 2. "alert me if <cond>" / "tell me when <cond>" / "notify me when <cond>"
    foreach (pfx; ["alert me if ", "alert me when ", "notify me if ", "notify me when ", "tell me when ", "tell me if ", "warn me if ", "warn me when "]) {
        if (low.startsWith(pfx)) {
            string condPart = trimmed[pfx.length .. $].strip();
            CompiledEcaSpec sp;
            sp.rawSource = trimmed;
            string humanCond;
            if (!parseConditionClause(condPart, sp.lhsSource, sp.cmpOp, sp.rhsVal, sp.hysteresis, sp.holdMs, humanCond)) {
                res.kind     = EcaParseKind.PARSE_ERROR;
                res.errorMsg = "Could not parse watch condition in '" ~ condPart ~ "'.";
                return res;
            }
            sp.actionKind    = "ANNOUNCE";
            sp.spokenCallout = format("Watch alert: %s.", humanCond);
            sp.ruleName      = "WATCH_" ~ cleanTagToken(sp.lhsSource).replace(".", "_").toUpper();
            if (sp.ruleName.length > 48) sp.ruleName = sp.ruleName[0 .. 48];
            res.kind = EcaParseKind.COMPILE_RULE;
            res.spec = sp;
            return res;
        }
    }

    // 3. "when <cond> [for <dur>], <action>" / "whenever <cond>, <action>"
    string condAndAct = "";
    bool oneShotFlag  = false;
    if (low.startsWith("once ")) {
        oneShotFlag = true;
        condAndAct  = trimmed[5 .. $].strip();
        low         = condAndAct.toLower();
    }
    if (low.startsWith("when ")) {
        condAndAct = (condAndAct.length ? condAndAct : trimmed)[5 .. $].strip();
    } else if (low.startsWith("whenever ")) {
        condAndAct = (condAndAct.length ? condAndAct : trimmed)[9 .. $].strip();
    } else {
        return res;
    }

    // Guard against questions ("when was Backstop calibrated?", "when is maintenance?")
    string caLow = condAndAct.toLower();
    if (caLow.startsWith("was ") || caLow.startsWith("is ") || caLow.startsWith("did ") || caLow.endsWith("?")) {
        return res;
    }

    ptrdiff_t sepIdx = condAndAct.indexOf(',');
    size_t sepLen = 1;
    if (sepIdx < 0) {
        sepIdx = caLow.indexOf(" then ");
        sepLen = 6;
    }
    if (sepIdx <= 0 || cast(size_t)(sepIdx + sepLen) >= condAndAct.length) {
        res.kind     = EcaParseKind.PARSE_ERROR;
        res.errorMsg = "Separate condition and action with a comma or 'then' (e.g. 'when IO.PART_PRESENT turns on for 500 ms, turn on IO.CLAMP_1').";
        return res;
    }

    string condStr = condAndAct[0 .. cast(size_t)sepIdx].strip();
    string actStr  = condAndAct[cast(size_t)(sepIdx + sepLen) .. $].strip();
    if (actStr.toLower().startsWith("do ")) actStr = actStr[3 .. $].strip();

    CompiledEcaSpec sp;
    sp.rawSource = trimmed;
    sp.oneShot   = oneShotFlag;
    string humanCond;
    if (!parseConditionClause(condStr, sp.lhsSource, sp.cmpOp, sp.rhsVal, sp.hysteresis, sp.holdMs, humanCond)) {
        res.kind     = EcaParseKind.PARSE_ERROR;
        res.errorMsg = "Unrecognized rule condition '" ~ condStr ~ "'.";
        return res;
    }
    if (!parseActionClause(actStr, humanCond, sp.actionKind, sp.actionTarget, sp.actionVal, sp.spokenCallout)) {
        res.kind     = EcaParseKind.PARSE_ERROR;
        res.errorMsg = "Unrecognized rule action '" ~ actStr ~ "'.";
        return res;
    }
    sp.ruleName = "ECA_" ~ cleanTagToken(sp.lhsSource).replace(".", "_").toUpper();
    if (sp.ruleName.length > 48) sp.ruleName = sp.ruleName[0 .. 48];

    res.kind = EcaParseKind.COMPILE_RULE;
    res.spec = sp;
    return res;
}

// ============================================================================
// 20 Hz (50 ms) @nogc Rising-Edge + Hold-Debounce + Hysteresis Evaluator
// ============================================================================
class BobRulesEngine {
    private RuleRuntimeSlot[64] _slots;

    void resetAllState() @nogc nothrow {
        for (size_t i = 0; i < _slots.length; ++i) {
            _slots[i] = RuleRuntimeSlot.init;
        }
    }

    private RuleRuntimeSlot* slotForRule(int ruleId) return @nogc nothrow {
        for (size_t i = 0; i < _slots.length; ++i) {
            if (_slots[i].ruleId == ruleId) return &_slots[i];
        }
        for (size_t i = 0; i < _slots.length; ++i) {
            if (_slots[i].ruleId == 0) {
                _slots[i]        = RuleRuntimeSlot.init;
                _slots[i].ruleId = ruleId;
                return &_slots[i];
            }
        }
        _slots[0]        = RuleRuntimeSlot.init;
        _slots[0].ruleId = ruleId;
        return &_slots[0];
    }

    private static bool readLhsScalarNogc(
        const(char)[] lhs,
        const ref ProprioceptiveSnapshot prop,
        const ref LiveGvlDirectory gvl,
        const ref EnvironmentTelemetryRow weather,
        out double valOut
    ) @nogc nothrow {
        valOut = 0.0;
        if (eqIgnoreCase(lhs, "PROP:nic_carrier")) {
            valOut = cast(double)prop.nicCarrier;
            return true;
        }
        if (eqIgnoreCase(lhs, "PROP:ecat_bus_up")) {
            valOut = cast(double)prop.ecatBusUp;
            return true;
        }
        if (eqIgnoreCase(lhs, "PROP:cpu_temp_c")) {
            valOut = cast(double)prop.cpuTempMilliC / 1000.0;
            return true;
        }
        if (eqIgnoreCase(lhs, "PROP:outdoor_temp_f")) {
            if (!weather.valid) return false;
            valOut = weather.tempF;
            return true;
        }
        if (eqIgnoreCase(lhs, "PROP:wind_mph")) {
            if (!weather.valid) return false;
            valOut = weather.windMph;
            return true;
        }
        if (eqIgnoreCase(lhs, "PROP:wind_gust_mph")) {
            if (!weather.valid) return false;
            valOut = weather.windGustMph;
            return true;
        }
        if (lhs.length > 4 && eqIgnoreCase(lhs[0 .. 4], "GVL:")) {
            auto tagName = lhs[4 .. $];
            for (size_t i = 0; i < gvl.count; ++i) {
                auto fk = cstrSlice(gvl.entries[i].fullKey.ptr, gvl.entries[i].fullKey.length);
                if (eqIgnoreCase(fk, tagName)) {
                    valOut = gvl.entries[i].numVal;
                    return true;
                }
            }
            // Fallback to mirrored proprioceptive registers when SHM directory hasn't populated yet
            if (eqIgnoreCase(tagName, "MOTION.ECAT.BusUp")) {
                valOut = cast(double)prop.ecatBusUp;
                return true;
            }
            if (eqIgnoreCase(tagName, "AXIS.BACKSTOP.FaultCode")) {
                valOut = cast(double)prop.axisFaultCode;
                return true;
            }
            if (eqIgnoreCase(tagName, "AXIS.BACKSTOP.IsEnabled")) {
                valOut = cast(double)prop.axisIsEnabled;
                return true;
            }
        }
        return false;
    }

    private static bool evalWithHysteresisNogc(
        double val,
        const(char)[] op,
        double rhs,
        double hyst,
        bool isLatched
    ) @nogc nothrow pure {
        if (op == "==") return fabs(val - rhs) < 1e-4;
        if (op == "!=") return fabs(val - rhs) >= 1e-4;
        if (op == ">") {
            return isLatched ? (val > (rhs - hyst)) : (val > rhs);
        }
        if (op == ">=") {
            return isLatched ? (val >= (rhs - hyst)) : (val >= rhs);
        }
        if (op == "<") {
            return isLatched ? (val < (rhs + hyst)) : (val < rhs);
        }
        if (op == "<=") {
            return isLatched ? (val <= (rhs + hyst)) : (val <= rhs);
        }
        return false;
    }

    /// Zero-GC 20 Hz (50 ms) evaluation pass across all active `standing_rules`
    size_t evaluateTick50ms(
        const ref CartridgeSnapshot snap,
        const ref ProprioceptiveSnapshot prop,
        const ref LiveGvlDirectory gvl,
        const ref EnvironmentTelemetryRow weather,
        ulong nowMs,
        ref FiredRuleEvent[8] outEvents
    ) @nogc nothrow {
        size_t nFired = 0;
        for (size_t i = 0; i < snap.numStandingRules; ++i) {
            auto r = &snap.standingRules[i];
            if (r.id <= 0) continue;
            RuleRuntimeSlot* st = slotForRule(r.id);
            if (r.enabled == 0) {
                st.initialized  = false;
                st.holding      = false;
                st.latchedFired = false;
                continue;
            }

            auto lhs = cstrSlice(r.lhsSource.ptr, r.lhsSource.length);
            auto op  = cstrSlice(r.cmpOp.ptr, r.cmpOp.length);
            double val = 0.0;
            if (!readLhsScalarNogc(lhs, prop, gvl, weather, val)) continue;

            bool condTrue = evalWithHysteresisNogc(val, op, r.rhsVal, r.hysteresis, st.latchedFired);

            // First sample after registration/enable: latch if already true so only genuine
            // FALSE -> TRUE rising-edge transitions fire!
            if (!st.initialized) {
                st.initialized  = true;
                st.holding      = false;
                st.latchedFired = condTrue;
                st.holdStartMs  = 0;
                continue;
            }

            if (!condTrue) {
                st.holding      = false;
                st.holdStartMs  = 0;
                st.latchedFired = false; // Re-armed on falling edge!
                continue;
            }

            if (st.latchedFired) {
                // Steady-state true -> hold silent (zero spam!)
                continue;
            }

            if (!st.holding) {
                st.holding     = true;
                st.holdStartMs = nowMs;
            }

            ulong heldMs = (nowMs >= st.holdStartMs) ? (nowMs - st.holdStartMs) : 0UL;
            if (heldMs < cast(ulong)(r.holdMs > 0 ? r.holdMs : 0)) {
                continue;
            }

            ulong cdMs = cast(ulong)(r.cooldownMs > 0 ? r.cooldownMs : 0);
            if (st.lastFireMs > 0 && nowMs < st.lastFireMs + cdMs) {
                continue;
            }

            st.latchedFired = true;
            st.lastFireMs   = nowMs;

            if (nFired < outEvents.length) {
                auto ev = &outEvents[nFired++];
                ev.ruleId        = r.id;
                ev.oneShot       = (r.oneShot != 0);
                ev.ruleName      = r.ruleName;
                ev.actionKind    = r.actionKind;
                ev.actionTarget  = r.actionTarget;
                ev.actionVal     = r.actionVal;
                ev.spokenCallout = r.spokenCallout;
                ev.observedVal   = val;
            }
        }
        return nFired;
    }
}
