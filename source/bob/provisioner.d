module bob.provisioner;

// ============================================================================
// Mech-Bob v0.3.0 — Engine 1: Bundled Hardware Provisioner & Studio Synthesizer
// Resolves natural-language hardware bring-up, safety interlock, HMI panel,
// and Studio rollback utterances into deterministic `StagedStudioBlueprint`s:
//   - "A Baldor e100 drive is on the CAN bus as axis SPINDLE, node 3 — initialize with bundled parameters"
//   - "Provision an ECR60 axis named FENCE on EtherCAT slave 1 with 48 inch travel"
//   - "Configure Mech-Studio interlock: block BACKSTOP motion unless CLAMP_LOCKED is true"
//   - "Create an HMI panel for SPINDLE"
//   - "Rollback last studio change"
// ============================================================================

import std.conv : to;
import std.format : format;
import std.string : strip, split, toLower, toUpper, indexOf, startsWith, endsWith, replace, join;

import bob.abi : cstrSlice, eqIgnoreCase;
import bob.bdd_verify : verifyDualCoilOrInterlockStepNogc;
import bob.cartridge_db : CartridgeSnapshot, HardwareBundleRecord;
import bob.ontology : LiveGvlDirectory;
import bob.semantic_chunker : SemanticFrame, FrameKind, RuleTier, parseSemanticFrameNogc;
import bob.studio_bridge;

enum ProvisionIntentKind : ubyte {
    NONE            = 0,
    STAGE_BLUEPRINT = 1,
    ROLLBACK_STUDIO = 2
}

struct ProvisionResolution {
    ProvisionIntentKind   kind = ProvisionIntentKind.NONE;
    StagedStudioBlueprint blueprint;
    string                displayText;
    string                spokenText;
}

private string cleanIdentifier(string raw) {
    char[] buf;
    foreach (char c; raw.strip()) {
        if ((c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') || (c >= '0' && c <= '9') || c == '_' || c == '.') {
            buf ~= c;
        }
    }
    return cast(string)buf;
}

private string cleanUpperSymbol(string raw) {
    char[] buf;
    foreach (char c; raw.strip().toUpper()) {
        if ((c >= 'A' && c <= 'Z') || (c >= '0' && c <= '9') || c == '_') {
            buf ~= c;
        }
    }
    return cast(string)buf;
}

private bool isReservedProvisionWord(string up) {
    switch (up) {
        case "A": case "AN": case "THE": case "ON": case "IN": case "AS": case "AT":
        case "TO": case "FOR": case "WITH": case "AND": case "OR": case "IS": case "ARE":
        case "AXIS": case "DRIVE": case "NODE": case "SLAVE": case "BUS": case "CAN":
        case "CANOPEN": case "ETHERCAT": case "ECAT": case "ETHERNET": case "BALDOR":
        case "E100": case "MICROFLEX": case "ECR60": case "RTELLIGENT": case "BUNDLED":
        case "PARAMETERS": case "PARAMS": case "INITIALIZE": case "INIT": case "PROVISION":
        case "ADD": case "CREATE": case "CONFIGURE": case "SETUP": case "PANEL": case "HMI":
        case "CARD": case "TRAVEL": case "INCH": case "INCHES": case "HOME": case "NAMED":
        case "CALLED": case "VALVE": case "PNEUMATIC":
            return true;
        default:
            return false;
    }
}

private StudioHmiWidgetSpec[] buildAxisHmiCardWidgets(string axName, double softMin, double softMax, string extraWatchTag = "", string extraWatchLabel = "") {
    string low = axName.toLower();
    string pfx = "w_bob_" ~ low ~ "_";
    StudioHmiWidgetSpec[] ws;

    StudioHmiWidgetSpec banner;
    banner.id          = pfx ~ "spotlight";
    banner.widgetType  = "custom_alarm_banner";
    banner.label       = axName ~ " SUPERVISOR STATUS";
    banner.x           = 24; banner.y = 76; banner.w = 976; banner.h = 68;
    banner.watchGlobal = "AXIS." ~ axName ~ ".FaultCode";
    banner.axisName    = axName;
    banner.color       = "#3fb950";
    ws ~= banner;

    StudioHmiWidgetSpec pos;
    pos.id          = pfx ~ "actual_pos";
    pos.widgetType  = "custom_readout";
    pos.label       = axName ~ " ACTUAL POS";
    pos.x           = 24; pos.y = 158; pos.w = 230; pos.h = 104;
    pos.watchGlobal = "AXIS." ~ axName ~ ".ActualPos";
    pos.unit        = "in";
    pos.minVal      = softMin;
    pos.maxVal      = softMax;
    pos.color       = "#58a6ff";
    ws ~= pos;

    StudioHmiWidgetSpec sp;
    sp.id          = pfx ~ "target_pos";
    sp.widgetType  = "gui_spinner";
    sp.label       = axName ~ " TARGET SETPOINT";
    sp.x           = 270; sp.y = 158; sp.w = 250; sp.h = 104;
    sp.watchGlobal = "AXIS." ~ axName ~ ".TargetPos";
    sp.writeGlobal = "AXIS." ~ axName ~ ".TargetPos";
    sp.unit        = "in";
    sp.minVal      = softMin;
    sp.maxVal      = softMax;
    sp.stepVal     = 0.0625;
    sp.color       = "#58a6ff";
    ws ~= sp;

    StudioHmiWidgetSpec en;
    en.id          = pfx ~ "enable";
    en.widgetType  = "gui_toggle_slider";
    en.label       = "SERVO TORQUE";
    en.x           = 536; en.y = 158; en.w = 210; en.h = 104;
    en.watchGlobal = "AXIS." ~ axName ~ ".IsEnabled";
    en.writeGlobal = "AXIS." ~ axName ~ ".Enable";
    en.color       = "#3fb950";
    ws ~= en;

    StudioHmiWidgetSpec mv;
    mv.id          = pfx ~ "move_abs";
    mv.widgetType  = "gui_button";
    mv.label       = "INDEX TO TARGET";
    mv.x           = 762; mv.y = 158; mv.w = 238; mv.h = 104;
    mv.watchGlobal = "AXIS." ~ axName ~ ".InPos";
    mv.writeGlobal = "AXIS." ~ axName ~ ".MoveAbs";
    mv.pulseMs     = 220;
    mv.color       = "#58a6ff";
    ws ~= mv;

    StudioHmiWidgetSpec rst;
    rst.id          = pfx ~ "fault_reset";
    rst.widgetType  = "gui_button";
    rst.label       = "FAULT RESET";
    rst.x           = 24; rst.y = 278; rst.w = 230; rst.h = 84;
    rst.watchGlobal = "AXIS." ~ axName ~ ".IsFaulted";
    rst.writeGlobal = "AXIS." ~ axName ~ ".FaultReset";
    rst.pulseMs     = 250;
    rst.color       = "#d29922";
    ws ~= rst;

    if (extraWatchTag.length > 0) {
        StudioHmiWidgetSpec ex;
        ex.id          = pfx ~ "bus_guard";
        ex.widgetType  = "custom_led";
        ex.label       = extraWatchLabel.length ? extraWatchLabel : "BUS LINK OK";
        ex.x           = 270; ex.y = 278; ex.w = 250; ex.h = 84;
        ex.watchGlobal = extraWatchTag;
        ex.color       = "#3fb950";
        ws ~= ex;
    }

    return ws;
}

private bool tagExistsInGvl(const ref LiveGvlDirectory gvl, string fullTag) {
    for (size_t i = 0; i < gvl.count; ++i) {
        auto fk = cstrSlice(gvl.entries[i].fullKey.ptr, gvl.entries[i].fullKey.length);
        if (eqIgnoreCase(fk, fullTag)) return true;
    }
    return false;
}

private string qualifyTag(string rawTag, const ref LiveGvlDirectory gvl, out string famOut, out string nameOut) {
    string clean = cleanIdentifier(rawTag);
    if (clean.length == 0) {
        famOut  = "GENERAL";
        nameOut = "INTERLOCK_PERM";
        return "GENERAL.INTERLOCK_PERM";
    }
    ptrdiff_t dot = clean.indexOf('.');
    if (dot > 0) {
        famOut  = clean[0 .. cast(size_t)dot].toUpper();
        nameOut = clean[cast(size_t)(dot + 1) .. $];
        return famOut ~ "." ~ nameOut;
    }
    // Check if an existing GVL tag ends with `.clean`
    for (size_t i = 0; i < gvl.count; ++i) {
        auto nm = cstrSlice(gvl.entries[i].name.ptr, gvl.entries[i].name.length);
        if (eqIgnoreCase(nm, clean)) {
            famOut  = cstrSlice(gvl.entries[i].family.ptr, gvl.entries[i].family.length).idup;
            nameOut = nm.idup;
            return famOut ~ "." ~ nameOut;
        }
    }
    famOut  = "IO";
    nameOut = clean.toUpper();
    return famOut ~ "." ~ nameOut;
}

private void stampBlueprintRobddProof(ref StagedStudioBlueprint bp, const ref CartridgeSnapshot snap) @nogc nothrow {
    bool extOn = false;
    bool retOn = false;
    bool spOn  = false;
    bool mvOn  = false;
    foreach (ref g; bp.globals) {
        if (g.initialValue == "1" || eqIgnoreCase(g.initialValue, "true")) {
            if (g.name.length >= 6 && eqIgnoreCase(g.name[$ - 6 .. $], "EXTEND")) extOn = true;
            if (g.name.length >= 7 && eqIgnoreCase(g.name[$ - 7 .. $], "RETRACT")) retOn = true;
        }
    }
    foreach (ref il; bp.interlocks) {
        if (il.safeVal != 0.0) {
            if (eqIgnoreCase(il.effectTarget, "IO.SPINDLE") || eqIgnoreCase(il.effectTarget, "AXIS.SPINDLE.Enable")) spOn = true;
            if (il.effectTarget.length >= 5 && eqIgnoreCase(il.effectTarget[$ - 5 .. $], ".Move")) mvOn = true;
        }
    }
    auto rep = verifyDualCoilOrInterlockStepNogc(extOn, retOn, spOn, mvOn, false, false, false, &snap);
    bp.bddStatus     = rep.statusLabel();
    bp.bddProofNodes = rep.proofNodes;
    bp.bddProofUs    = rep.proofUs;
}

ProvisionResolution tryResolveProvisioningIntent(
    string rawText,
    const ref CartridgeSnapshot snap,
    const ref LiveGvlDirectory gvl
) {
    ProvisionResolution res;
    string trimmed = rawText.strip();
    if (trimmed.length == 0) return res;
    string low = trimmed.toLower();

    // ------------------------------------------------------------------------
    // 1. Studio Rollback Command
    // ------------------------------------------------------------------------
    if ((low.indexOf("rollback") >= 0 || low.indexOf("roll back") >= 0 || low.indexOf("undo") >= 0 || low.indexOf("restore") >= 0) &&
        (low.indexOf("studio") >= 0 || low.indexOf("blueprint") >= 0 || low.indexOf("commit") >= 0 || low.indexOf("backup") >= 0)) {
        res.kind = ProvisionIntentKind.ROLLBACK_STUDIO;
        return res;
    }

    // ------------------------------------------------------------------------
    // 2. Declarative Mech-Studio Safety Interlock Synthesis
    //    - "Configure Mech-Studio interlock: block BACKSTOP motion unless CLAMP_LOCKED is true"
    //    - "never allow BACKSTOP move when IO.GUARD_OPEN is true"
    //    - "interlock: disable SPINDLE if E_STOP_OK is false"
    // ------------------------------------------------------------------------
    bool looksLikeInterlock =
        (low.indexOf("interlock") >= 0) ||
        (low.startsWith("never allow ") && (low.indexOf(" move") >= 0 || low.indexOf(" motion") >= 0)) ||
        (low.startsWith("block ") && (low.indexOf(" motion ") >= 0 || low.indexOf(" move ")) && (low.indexOf(" unless ") >= 0 || low.indexOf(" when ") >= 0));

    if (looksLikeInterlock) {
        string bodyLow = low;
        ptrdiff_t colon = trimmed.indexOf(':');
        string bodyOrig = (colon >= 0 && cast(size_t)(colon + 1) < trimmed.length)
            ? trimmed[cast(size_t)(colon + 1) .. $].strip()
            : trimmed;
        bodyLow = bodyOrig.toLower();

        bool isUnless = false;
        ptrdiff_t splitPos = bodyLow.indexOf(" unless ");
        string joinKw = " unless ";
        if (splitPos >= 0) {
            isUnless = true;
        } else {
            foreach (kw; [" when ", " if "]) {
                ptrdiff_t p = bodyLow.indexOf(kw);
                if (p >= 0) { splitPos = p; joinKw = kw; break; }
            }
        }
        if (splitPos > 0) {
            string effectClause = bodyOrig[0 .. cast(size_t)splitPos].strip();
            string condClause   = bodyOrig[cast(size_t)(splitPos + joinKw.length) .. $].strip();

            // Extract target axis & whether we block Move or disarm Enable
            bool clampMoveOnly = (effectClause.toLower().indexOf("motion") >= 0 || effectClause.toLower().indexOf("move") >= 0);
            string axisName = "BACKSTOP";
            foreach (tok; effectClause.split()) {
                string up = cleanUpperSymbol(tok);
                if (up.length >= 2 && up != "BLOCK" && up != "NEVER" && up != "ALLOW" && up != "DISABLE" &&
                    up != "DISARM" && up != "STOP" && up != "MOTION" && up != "MOVE" && up != "MOVEMENT" &&
                    up != "CONFIGURE" && up != "MECH" && up != "STUDIO" && up != "INTERLOCK" && up != "AXIS") {
                    axisName = up;
                    break;
                }
            }

            // Parse condition tag & state ("CLAMP_LOCKED is true", "IO.GUARD_OPEN == 1", "TEMP > 75")
            string[] cToks = condClause.split();
            string rawCondTag = cToks.length > 0 ? cToks[0] : "CLAMP_LOCKED";
            string condLow = condClause.toLower();
            string op = "==";
            double val = 1.0;

            if (condLow.indexOf("is false") >= 0 || condLow.indexOf("== 0") >= 0 || condLow.indexOf("is off") >= 0 || condLow.indexOf("turns off") >= 0) {
                op  = "==";
                val = 0.0;
            } else if (condLow.indexOf("is true") >= 0 || condLow.indexOf("== 1") >= 0 || condLow.indexOf("is on") >= 0 || condLow.indexOf("turns on") >= 0) {
                op  = "==";
                val = 1.0;
            } else {
                foreach (idx, tk; cToks) {
                    if ((tk == ">" || tk == ">=" || tk == "<" || tk == "<=" || tk == "!=" || tk == "==") && idx + 1 < cToks.length) {
                        op = tk;
                        try { val = cToks[idx + 1].to!double; } catch (Throwable) { val = 1.0; }
                        break;
                    }
                }
            }

            // If operator wrote "block X unless COND is true", the interlock TRIPS when COND is NOT true!
            if (isUnless) {
                if (op == "==" && val == 1.0)      val = 0.0;
                else if (op == "==" && val == 0.0) val = 1.0;
                else if (op == "!=")               op  = "==";
                else if (op == ">")                op  = "<=";
                else if (op == ">=")               op  = "<";
                else if (op == "<")                op  = ">=";
                else if (op == "<=")               op  = ">";
            }

            string fam, nm;
            string fullCauseTag = qualifyTag(rawCondTag, gvl, fam, nm);
            string effectTarget = clampMoveOnly ? ("AXIS." ~ axisName ~ ".Move") : ("AXIS." ~ axisName ~ ".Enable");
            string ilName       = cleanUpperSymbol("IL_" ~ axisName ~ "_" ~ nm);
            if (ilName.length > 40) ilName = ilName[0 .. 40];

            StagedStudioBlueprint bp;
            bp.active        = true;
            bp.bundleId      = "SAFETY_INTERLOCK";
            bp.primaryTarget = axisName;
            bp.title         = format("Mech-Studio Safety Interlock %s", ilName);

            if (!tagExistsInGvl(gvl, fullCauseTag)) {
                StudioGlobalSpec gs;
                gs.family       = fam;
                gs.name         = nm;
                gs.varType      = "bool";
                gs.initialValue = (isUnless && val == 0.0) ? "1" : "0";
                gs.accessScope  = "read_write";
                gs.description  = "Permissive/interlock input synthesized by Mech-Bob";
                bp.globals ~= gs;
                bp.diffLines ~= format("[+ GLOBAL] %s (bool, read_write, init=%s)", fullCauseTag, gs.initialValue);
            }

            StudioInterlockSpec il;
            il.name         = ilName;
            il.causeTag     = fullCauseTag;
            il.causeOp      = op;
            il.causeVal     = val;
            il.effectTarget = effectTarget;
            il.safeVal      = 0.0;
            il.latchOnTrip  = true;
            il.message      = format("Interlock %s tripped (%s %s %.4g) -> %s clamped to 0", ilName, fullCauseTag, op, val, effectTarget);
            bp.interlocks ~= il;
            bp.diffLines  ~= format("[+ INTERLOCK] %s: IF %s %s %.4g THEN %s := 0 (latch=true)", ilName, fullCauseTag, op, val, effectTarget);
            stampBlueprintRobddProof(bp, snap);
            bp.diffLines  ~= format("[ROBDD PROOF] %s (%u nodes, %.1f us)", bp.bddStatus, bp.bddProofNodes, bp.bddProofUs);
            bp.summary     = bp.diffLines.join(" | ");

            res.kind        = ProvisionIntentKind.STAGE_BLUEPRINT;
            res.blueprint   = bp;
            res.displayText = format(
                "Staged Mech-Studio Declarative Interlock Blueprint (HOLDING IN EXPECT_STUDIO_COMMIT):\n  %s\n" ~
                "Say 'go' or 'commit' to snapshot Mech-Studio (.bak) and deploy to :12000, or 'cancel' to discard.",
                bp.diffLines.join("\n  ")
            );
            res.spokenText  = format("Staged safety interlock %s clamping %s. Say go to commit to Mech Studio.",
                                     nm.replace("_", " ").toLower(), axisName.toLower());
            return res;
        }
    }

    // 2b. v0.5.0 Semantic Role Chunker — Equipment-Protection Prohibition & UNLESS Promotion
    //     ("Don't let the backstop move unless the miter clamp is closed") -> PROMOTE_1KHZ_INTERLOCK
    {
        SemanticFrame sf = parseSemanticFrameNogc(trimmed, &snap, &gvl, null);
        if (sf.kind == FrameKind.RULE && sf.ruleTier == RuleTier.PROMOTE_1KHZ_INTERLOCK &&
            sf.numClauses >= 1 && sf.clauses[0].valid && sf.clauses[0].hasRhs) {
            string rawLhs = cstrSlice(sf.clauses[0].lhsSource.ptr, sf.clauses[0].lhsSource.length).idup;
            if (rawLhs.startsWith("GVL:"))      rawLhs = rawLhs[4 .. $];
            else if (rawLhs.startsWith("PROP:")) rawLhs = rawLhs[5 .. $];

            string axisName = cstrSlice(sf.targetEntity.ptr, sf.targetEntity.length).idup.toUpper();
            if (axisName.length == 0) axisName = "BACKSTOP";
            ptrdiff_t dotAx = axisName.indexOf('.');
            if (dotAx >= 0 && cast(size_t)(dotAx + 1) < axisName.length) {
                axisName = axisName[cast(size_t)(dotAx + 1) .. $];
            }

            string fam, nm;
            string fullCauseTag = qualifyTag(rawLhs, gvl, fam, nm);
            string op           = cstrSlice(sf.clauses[0].cmpOp.ptr, sf.clauses[0].cmpOp.length).idup;
            double val          = sf.clauses[0].rhsVal;
            string effectTarget = "AXIS." ~ axisName ~ ".Move";
            string ilName       = cleanUpperSymbol("IL_" ~ axisName ~ "_" ~ nm);
            if (ilName.length > 40) ilName = ilName[0 .. 40];

            StagedStudioBlueprint bp;
            bp.active        = true;
            bp.bundleId      = "SAFETY_INTERLOCK";
            bp.primaryTarget = axisName;
            bp.title         = format("Mech-Studio 1 kHz Safety Interlock %s [PROMOTE_1KHZ_INTERLOCK]", ilName);

            if (!tagExistsInGvl(gvl, fullCauseTag)) {
                StudioGlobalSpec gs;
                gs.family       = fam;
                gs.name         = nm;
                gs.varType      = "bool";
                gs.initialValue = (sf.hasUnless && val == 0.0) ? "1" : "0";
                gs.accessScope  = "read_write";
                gs.description  = "Permissive/interlock input synthesized by Mech-Bob";
                bp.globals ~= gs;
                bp.diffLines ~= format("[+ GLOBAL] %s (bool, read_write, init=%s)", fullCauseTag, gs.initialValue);
            }

            StudioInterlockSpec il;
            il.name         = ilName;
            il.causeTag     = fullCauseTag;
            il.causeOp      = op;
            il.causeVal     = val;
            il.effectTarget = effectTarget;
            il.safeVal      = 0.0;
            il.latchOnTrip  = true;
            il.message      = format("1 kHz Interlock %s tripped (%s %s %.4g) -> %s clamped to 0", ilName, fullCauseTag, op, val, effectTarget);
            bp.interlocks ~= il;
            bp.diffLines  ~= format("[+ INTERLOCK 1kHz] %s: IF %s %s %.4g THEN %s := 0 (latch=true, tier=PROMOTE_1KHZ_INTERLOCK)",
                                    ilName, fullCauseTag, op, val, effectTarget);
            stampBlueprintRobddProof(bp, snap);
            bp.diffLines  ~= format("[ROBDD PROOF] %s (%u nodes, %.1f us)", bp.bddStatus, bp.bddProofNodes, bp.bddProofUs);
            bp.summary     = bp.diffLines.join(" | ");

            res.kind        = ProvisionIntentKind.STAGE_BLUEPRINT;
            res.blueprint   = bp;
            res.displayText = format(
                "Staged Mech-Studio 1 kHz Declarative Interlock Blueprint [PROMOTE_1KHZ_INTERLOCK / EXPECT_STUDIO_COMMIT]:\n  %s\n" ~
                "Say 'go' or 'commit' to snapshot Mech-Studio (.bak) and promote to :12000 1 kHz scan, or 'cancel' to discard.",
                bp.diffLines.join("\n  ")
            );
            res.spokenText  = format("Promoted %s prohibition to a one kilohertz Mech Studio interlock. Say go to commit.",
                                     axisName.toLower());
            return res;
        }
    }

    // ------------------------------------------------------------------------
    // 3. Standalone `:12001` HMI Panel Synthesis
    //    - "Create an HMI panel for SPINDLE" / "Stamp HMI card for FENCE"
    // ------------------------------------------------------------------------
    if ((low.indexOf("hmi") >= 0 || low.indexOf("operator panel") >= 0 || low.indexOf("operator card") >= 0) &&
        (low.indexOf("create") >= 0 || low.indexOf("build") >= 0 || low.indexOf("stamp") >= 0 || low.indexOf("make") >= 0 || low.indexOf("add") >= 0)) {
        string targetAxis = "SPINDLE";
        string[] toks = trimmed.split();
        foreach (idx, tk; toks) {
            string ltk = tk.toLower();
            if ((ltk == "for" || ltk == "axis" || ltk == "named") && idx + 1 < toks.length) {
                string cand = cleanUpperSymbol(toks[idx + 1]);
                if (cand.length >= 2) { targetAxis = cand; break; }
            }
        }

        StagedStudioBlueprint bp;
        bp.active             = true;
        bp.bundleId           = "HMI_OPERATOR_PANEL";
        bp.primaryTarget      = targetAxis;
        bp.title              = format(":12001 Operator HMI Panel — AXIS: %s", targetAxis);
        bp.hmiTabTitle        = "AXIS: " ~ targetAxis;
        bp.stampNativeAxisHmi = true;
        bp.hmiWidgets         = buildAxisHmiCardWidgets(targetAxis, 0.0, 60.0);
        bp.diffLines ~= format("[+ HMI TAB :12001] '%s' (%d interactive/telemetry widgets)", bp.hmiTabTitle, bp.hmiWidgets.length);
        foreach (ref w; bp.hmiWidgets) {
            bp.diffLines ~= format("  [+ WIDGET] %s (%s) watch=%s write=%s", w.id, w.widgetType, w.watchGlobal, w.writeGlobal.length ? w.writeGlobal : "-");
        }
        bp.summary = bp.diffLines[0];

        res.kind        = ProvisionIntentKind.STAGE_BLUEPRINT;
        res.blueprint   = bp;
        res.displayText = format(
            "Staged :12001 Operator HMI Blueprint for %s (%d widgets):\n  %s\nSay 'go' or 'commit' to deploy to Mech-Studio :12001.",
            targetAxis, bp.hmiWidgets.length, bp.diffLines.join("\n  ")
        );
        res.spokenText  = format("Staged operator HMI panel for %s with %d widgets. Say go to commit.",
                                 targetAxis.toLower(), bp.hmiWidgets.length);
        return res;
    }

    // ------------------------------------------------------------------------
    // 4. Bundled Hardware Drive / Axis / Pneumatic Valve Provisioning
    //    - "A Baldor e100 drive is on the CAN bus as axis SPINDLE, node 3 — initialize with bundled parameters"
    //    - "Provision an ECR60 axis named FENCE on EtherCAT slave 1 with 48 inch travel"
    //    - "Provision pneumatic clamp valve CLAMP_1"
    // ------------------------------------------------------------------------
    bool mentionsBundleHw =
        (low.indexOf("baldor") >= 0 || low.indexOf("e100") >= 0 || low.indexOf("microflex") >= 0 ||
         low.indexOf("ecr60") >= 0 || low.indexOf("rtelligent") >= 0 ||
         low.indexOf("pneumatic") >= 0 || low.indexOf("solenoid") >= 0 || low.indexOf("clamp valve") >= 0);
    bool mentionsProvisionVerb =
        (low.indexOf("provision") >= 0 || low.indexOf("initialize") >= 0 || low.indexOf("bundled") >= 0 ||
         low.indexOf("configure") >= 0 || low.indexOf("add axis") >= 0 || low.indexOf("register axis") >= 0 ||
         (mentionsBundleHw && (low.indexOf("can bus") >= 0 || low.indexOf("canopen") >= 0 || low.indexOf("slave ") >= 0 || low.indexOf("node ") >= 0 || low.indexOf("as axis") >= 0 || low.indexOf("named ") >= 0)));
    // Guard against pure manual/reference questions ("what is peak current on Baldor e100?", "how do I wire Baldor e100?")
    bool isPureQuestion = low.startsWith("what ") || low.startsWith("how ") || low.startsWith("why ") ||
                          low.startsWith("where ") || low.startsWith("explain ") || low.startsWith("decode ") ||
                          low.startsWith("show ") || low.startsWith("list ");

    if (mentionsBundleHw && mentionsProvisionVerb && !isPureQuestion) {
        string bundleId = "RTELLIGENT_ECR60";
        if (low.indexOf("pneumatic") >= 0 || low.indexOf("clamp valve") >= 0 || low.indexOf("solenoid") >= 0) {
            bundleId = "PNEUMATIC_CLAMP_VALVE";
        } else if (low.indexOf("baldor") >= 0 || low.indexOf("e100") >= 0 || low.indexOf("microflex") >= 0) {
            if (low.indexOf("can") >= 0 || low.indexOf("ds402") >= 0 || low.indexOf("node") >= 0) {
                bundleId = "BALDOR_E100_CAN";
            } else {
                bundleId = "BALDOR_E100_ETH";
            }
        }

        const(HardwareBundleRecord)* hb = snap.findHardwareBundle(bundleId);

        // Extract target name ("as axis SPINDLE", "named FENCE", "axis SPINDLE", "valve CLAMP_1")
        string targetName = (bundleId == "PNEUMATIC_CLAMP_VALVE") ? "CLAMP_1"
                          : (bundleId.startsWith("BALDOR") ? "SPINDLE" : "FENCE");
        string[] toks = trimmed.split();
        for (size_t i = 0; i < toks.length; ++i) {
            string ltk = cleanIdentifier(toks[i]).toLower();
            if ((ltk == "axis" || ltk == "named" || ltk == "called" || ltk == "as" || ltk == "valve") && i + 1 < toks.length) {
                string nextClean = cleanUpperSymbol(toks[i + 1]);
                if (nextClean == "AXIS" && i + 2 < toks.length) {
                    nextClean = cleanUpperSymbol(toks[i + 2]);
                }
                if (nextClean.length >= 2 && !isReservedProvisionWord(nextClean)) {
                    targetName = nextClean;
                    break;
                }
            }
        }

        // Extract node / slave index & optional travel in inches
        int nodeOrSlave = (bundleId == "BALDOR_E100_CAN") ? 3 : 1;
        double travelIn = (hb !is null) ? hb.defaultSoftMax : 48.0;
        for (size_t i = 0; i < toks.length; ++i) {
            string ltk = cleanIdentifier(toks[i]).toLower();
            if ((ltk == "node" || ltk == "slave" || ltk == "id" || ltk == "slot") && i + 1 < toks.length) {
                try { nodeOrSlave = cleanIdentifier(toks[i + 1]).to!int; } catch (Throwable) {}
            }
            if ((ltk == "inch" || ltk == "inches" || ltk == "in") && i > 0) {
                try {
                    double tv = cleanIdentifier(toks[i - 1]).to!double;
                    if (tv > 0.5 && tv <= 1000.0) travelIn = tv;
                } catch (Throwable) {}
            }
        }

        bool chainHome = (low.indexOf("and home") >= 0 || low.indexOf("then home") >= 0);

        StagedStudioBlueprint bp;
        bp.active               = true;
        bp.bundleId             = bundleId;
        bp.primaryTarget        = targetName;
        bp.chainGoapInitAndHome = chainHome;

        if (bundleId == "PNEUMATIC_CLAMP_VALVE") {
            bp.title       = format("Provision Pneumatic Clamp Bundle %s (DOUBLE_SOLENOID)", targetName);
            bp.hmiTabTitle = "EQUIP: " ~ targetName;

            StudioCylinderSpec cyl;
            cyl.bundleName      = targetName;
            cyl.subMode         = "DOUBLE_SOLENOID";
            cyl.extendDo        = "DO." ~ targetName ~ "_EXTEND";
            cyl.retractDo       = "DO." ~ targetName ~ "_RETRACT";
            cyl.extendedDi      = "DI." ~ targetName ~ "_CLOSED";
            cyl.retractedDi     = "DI." ~ targetName ~ "_OPEN";
            cyl.strokeTimeoutMs = 3000;
            cyl.confirmDwellMs  = 250;
            bp.cylinders ~= cyl;

            foreach (pinSpec; [
                [cyl.extendDo,    "DO", "Solenoid extend coil"],
                [cyl.retractDo,   "DO", "Solenoid retract coil"],
                [cyl.extendedDi,  "DI", "Reed switch closed feedback"],
                [cyl.retractedDi, "DI", "Reed switch open feedback"]
            ]) {
                ptrdiff_t d = pinSpec[0].indexOf('.');
                StudioGlobalSpec gs;
                gs.family       = pinSpec[0][0 .. cast(size_t)d];
                gs.name         = pinSpec[0][cast(size_t)(d + 1) .. $];
                gs.varType      = "bool";
                gs.initialValue = "0";
                gs.accessScope  = "read_write";
                gs.description  = pinSpec[2];
                bp.globals ~= gs;
            }

            StudioInterlockSpec il;
            il.name         = "IL_" ~ targetName ~ "_STROKE_FAULT";
            il.causeTag     = "CYL." ~ targetName ~ ".Fault";
            il.causeOp      = "==";
            il.causeVal     = 1.0;
            il.effectTarget = "AXIS.BACKSTOP.Move";
            il.safeVal      = 0.0;
            il.latchOnTrip  = true;
            il.message      = targetName ~ " reed-switch stroke timeout -> Backstop motion blocked";
            bp.interlocks ~= il;

            StudioHmiWidgetSpec w1;
            w1.id = "w_bob_" ~ targetName.toLower() ~ "_clamp"; w1.widgetType = "gui_button";
            w1.label = "CLAMP " ~ targetName; w1.x = 24; w1.y = 80; w1.w = 220; w1.h = 96;
            w1.watchGlobal = "CYL." ~ targetName ~ ".IsExtended"; w1.writeGlobal = "CYL." ~ targetName ~ ".CmdExtend";
            w1.pulseMs = 250; w1.color = "#3fb950";
            StudioHmiWidgetSpec w2;
            w2.id = "w_bob_" ~ targetName.toLower() ~ "_unclamp"; w2.widgetType = "gui_button";
            w2.label = "UNCLAMP " ~ targetName; w2.x = 260; w2.y = 80; w2.w = 220; w2.h = 96;
            w2.watchGlobal = "CYL." ~ targetName ~ ".IsRetracted"; w2.writeGlobal = "CYL." ~ targetName ~ ".CmdRetract";
            w2.pulseMs = 250; w2.color = "#d29922";
            bp.hmiWidgets = [w1, w2];

            bp.diffLines ~= format("[+ BUNDLE] CYL.%s.* (DOUBLE_SOLENOID, stroke_timeout=3000ms)", targetName);
            bp.diffLines ~= format("[+ GLOBALS] %s, %s, %s, %s + 9 CYL.%s.* slots", cyl.extendDo, cyl.retractDo, cyl.extendedDi, cyl.retractedDi, targetName);
            bp.diffLines ~= format("[+ INTERLOCK] %s: IF CYL.%s.Fault == 1 THEN AXIS.BACKSTOP.Move := 0", il.name, targetName);
            bp.diffLines ~= format("[+ HMI :12001] Tab '%s' (2 clamp/unclamp widgets)", bp.hmiTabTitle);
        } else {
            StudioAxisSpec ax;
            ax.name             = targetName;
            ax.bundleId         = bundleId;
            ax.busId            = (hb !is null) ? cstrSlice(hb.busKind.ptr, hb.busKind.length).idup : "ECAT";
            ax.motionAxisIdx    = (nodeOrSlave >= 0 && nodeOrSlave <= 7) ? nodeOrSlave : 1;
            ax.driveMode        = "CIA402";
            ax.units            = "in";
            ax.pulsesPerUnit    = (hb !is null) ? hb.defaultPulsesPerUnit : 10000.0;
            ax.driveStepsPerRev = (hb !is null) ? hb.defaultStepsPerRev   : 10000.0;
            ax.motorCurrentMa   = (hb !is null) ? hb.defaultCurrentMa     : 3800;
            ax.softMin          = (hb !is null) ? hb.defaultSoftMin       : 0.0;
            ax.softMax          = travelIn;
            ax.defaultVel       = (hb !is null) ? hb.defaultVel           : 2.0;
            ax.maxVel           = (hb !is null) ? hb.maxVel               : 10.0;
            ax.defaultAccel     = (hb !is null) ? hb.defaultAccel         : 10.0;
            ax.maxAccel         = ax.defaultAccel * 4.0;
            ax.requireHoming    = 1;
            bp.axes ~= ax;

            string extraGuardTag = "";
            string extraGuardLbl = "";
            if (bundleId == "BALDOR_E100_CAN") {
                bp.title = format("Provision Baldor MicroFlex e100 (CANopen DS402 Node %d) -> AXIS.%s", nodeOrSlave, targetName);
                extraGuardTag = "CAN." ~ targetName ~ "_HeartbeatOk";
                extraGuardLbl = format("CAN NODE %d HEARTBEAT", nodeOrSlave);

                bp.globals ~= StudioGlobalSpec("CAN", targetName ~ "_NodeId",      "int",   nodeOrSlave.to!string, "read_write", "CANopen DS402 Node Address (S1/S2)");
                bp.globals ~= StudioGlobalSpec("CAN", targetName ~ "_HeartbeatOk", "bool",  "1",                   "read_write", "CANopen NMT Node Guard / Heartbeat OK");
                bp.globals ~= StudioGlobalSpec("CAN", targetName ~ "_EncoderPpr",  "int",   "4096",                "read_write", "0x608F:01 Quadrature + Z counts/rev");
                bp.globals ~= StudioGlobalSpec("CAN", targetName ~ "_PeakRmsPct",  "float", "200.0",               "read_write", "0x6073 / Mint DRIVEPEAKCURRENT (%)");

                StudioInterlockSpec il;
                il.name         = "CAN_" ~ targetName ~ "_HB_GUARD";
                il.causeTag     = extraGuardTag;
                il.causeOp      = "==";
                il.causeVal     = 0.0;
                il.effectTarget = "AXIS." ~ targetName ~ ".Enable";
                il.safeVal      = 0.0;
                il.latchOnTrip  = true;
                il.message      = format("Baldor e100 CANopen Node %d heartbeat lost -> AXIS.%s disarmed", nodeOrSlave, targetName);
                bp.interlocks ~= il;
            } else if (bundleId == "BALDOR_E100_ETH") {
                bp.title = format("Provision Baldor MicroFlex e100 (Ethernet / Mint) -> AXIS.%s", targetName);
                extraGuardTag = "ETH." ~ targetName ~ "_LinkAndStoOk";
                extraGuardLbl = "EPL/MINT LINK & STO";

                bp.globals ~= StudioGlobalSpec("ETH", targetName ~ "_LinkAndStoOk", "bool", "1",    "read_write", "Baldor e100 Ethernet Link + X4 STO closed");
                bp.globals ~= StudioGlobalSpec("ETH", targetName ~ "_EncoderPpr",   "int",  "4096", "read_write", "X8 RS-422 Quadrature + Z counts/rev");

                StudioInterlockSpec il;
                il.name         = "ETH_" ~ targetName ~ "_STO_GUARD";
                il.causeTag     = extraGuardTag;
                il.causeOp      = "==";
                il.causeVal     = 0.0;
                il.effectTarget = "AXIS." ~ targetName ~ ".Enable";
                il.safeVal      = 0.0;
                il.latchOnTrip  = true;
                il.message      = format("Baldor e100 Ethernet/STO open -> AXIS.%s disarmed", targetName);
                bp.interlocks ~= il;
            } else {
                bp.title = format("Provision RTelligent ECR60 (EtherCAT Slave %d) -> AXIS.%s", nodeOrSlave, targetName);
                extraGuardTag = "MOTION.ECAT.BusUp";
                extraGuardLbl = "ETHERCAT OP BUS";
            }

            bp.hmiTabTitle        = "AXIS: " ~ targetName;
            bp.stampNativeAxisHmi = true;
            bp.hmiWidgets         = buildAxisHmiCardWidgets(targetName, ax.softMin, ax.softMax, extraGuardTag, extraGuardLbl);

            bp.diffLines ~= format("[+ AXIS SUPERVISOR] AXIS.%s.* (26 slots, bus=%s, idx=%d, %.0f ppi, %d mA, travel=[%.1f..%.1f in])",
                                   targetName, ax.busId, ax.motionAxisIdx, ax.pulsesPerUnit, ax.motorCurrentMa, ax.softMin, ax.softMax);
            if (bp.globals.length > 0) {
                bp.diffLines ~= format("[+ BUNDLE GLOBALS] %d %s.%s_* supervisory parameter tags", bp.globals.length, ax.busId, targetName);
            }
            foreach (ref il; bp.interlocks) {
                bp.diffLines ~= format("[+ INTERLOCK] %s: IF %s %s %.1f THEN %s := 0", il.name, il.causeTag, il.causeOp, il.causeVal, il.effectTarget);
            }
            bp.diffLines ~= format("[+ HMI :12001] Tab '%s' (Axis Supervisor + %d operator widgets)", bp.hmiTabTitle, bp.hmiWidgets.length);
            if (chainHome) {
                bp.diffLines ~= format("[+ GOAP CHAIN] Auto-stage Initialize & Home sequence for %s immediately after Studio commit", targetName);
            }
        }

        stampBlueprintRobddProof(bp, snap);
        bp.summary      = bp.diffLines.join(" | ");
        res.kind        = ProvisionIntentKind.STAGE_BLUEPRINT;
        res.blueprint   = bp;
        res.displayText = format(
            "Staged %s Blueprint [EXPECT_STUDIO_COMMIT]:\n  %s\n" ~
            "Say 'go' or 'commit' to snapshot Mech-Studio (.bak) and apply transactionally, or 'cancel' to discard.",
            bp.title, bp.diffLines.join("\n  ")
        );
        res.spokenText  = format(
            "Staged %s bundle for %s with %d interlock%s and an HMI card. Say go to commit to Mech Studio.",
            bundleId.startsWith("BALDOR") ? "Baldor e100" : (bundleId == "RTELLIGENT_ECR60" ? "ECR60" : "pneumatic clamp"),
            targetName.toLower(),
            bp.interlocks.length, bp.interlocks.length == 1 ? "" : "s"
        );
        return res;
    }

    return res;
}
