module bob.planner_goap;

// ============================================================================
// Mech-Bob v0.3.0 — Engine 3: Goal-Oriented Action Planner (`GOAP`) &
// Live 20 Hz Hardware Recovery Watcher (`< 0.5 ms` @nogc BFS/Dijkstra Search)
//   - Synthesizes multi-step recovery & bring-up plans from live WorldState
//     to target GoalState ("fix error", "recover ethercat", "clear fault and
//     enable", "bring backstop online and home").
//   - Distinguishes [HUMAN_PHYSICAL], [BOB_AUTO], and [BOB_CONFIRM] steps.
//   - Automatically registers an Active Plan Watcher when awaiting physical
//     actions (e.g. 24V ECR60 power cycle for AL 0x001E) and auto-advances
//     unprompted on the 20 Hz loop as soon as link/bus recovers!
// ============================================================================

import std.format : format;
import std.json;
import std.string : strip, split, toLower, toUpper, indexOf, startsWith, join;

import bob.abi : copyFixed, cstrSlice, eqIgnoreCase;
import bob.cartridge_db : CartridgeSnapshot, DriveFaultRecord;
import bob.ontology : ProprioceptiveSnapshot, CausalDiagnosis;

enum uint WS_NIC_CARRIER_UP         = 1u << 0;
enum uint WS_DRIVE_PROVISIONED      = 1u << 1;
enum uint WS_POWER_LATCH_CLEAR      = 1u << 2;
enum uint WS_ECAT_BUS_OP            = 1u << 3;
enum uint WS_INTERLOCKS_CLEAR       = 1u << 4;
enum uint WS_SUPERVISOR_FAULT_CLEAR = 1u << 5;
enum uint WS_DRIVE_ENABLED          = 1u << 6;
enum uint WS_AXIS_HOMED             = 1u << 7;
enum uint WS_MOTION_IDLE            = 1u << 8;

enum GoapActor : ubyte {
    BOB_AUTO       = 0,
    BOB_CONFIRM    = 1,
    HUMAN_PHYSICAL = 2
}

struct GoapOperator {
    string    opId;
    string    title;
    uint      preMask;
    uint      preVal;
    uint      addMask;
    uint      delMask;
    int       cost;
    GoapActor actor;
    string    atomToConfirm; // "clear_fault" | "enable_axis" | "home_axis" | ""
}

private static immutable GoapOperator[8] kGoapOperators = [
    GoapOperator(
        "VerifyNicLink",
        "Restore physical CAT6 fieldbus link & 24V drive power",
        WS_NIC_CARRIER_UP, 0u,
        WS_NIC_CARRIER_UP, 0u,
        20, GoapActor.HUMAN_PHYSICAL, ""
    ),
    GoapOperator(
        "ProvisionDriveBundle",
        "Commit Mech-Studio hardware bundle & AxisSupervisor slots",
        WS_DRIVE_PROVISIONED, 0u,
        WS_DRIVE_PROVISIONED, 0u,
        15, GoapActor.BOB_CONFIRM, ""
    ),
    GoapOperator(
        "HumanCycle24vPower",
        "Cycle 24V DC power on drive (3s OFF -> ON) to clear latched DSP SyncManager RAM",
        WS_NIC_CARRIER_UP | WS_POWER_LATCH_CLEAR, WS_NIC_CARRIER_UP,
        WS_POWER_LATCH_CLEAR, 0u,
        25, GoapActor.HUMAN_PHYSICAL, ""
    ),
    GoapOperator(
        "WaitBusOperational",
        "Monitor EtherCAT master transition Pre-Op -> Safe-Op -> Operational (BusUp == 1)",
        WS_NIC_CARRIER_UP | WS_POWER_LATCH_CLEAR | WS_ECAT_BUS_OP, WS_NIC_CARRIER_UP | WS_POWER_LATCH_CLEAR,
        WS_ECAT_BUS_OP, 0u,
        5, GoapActor.BOB_AUTO, ""
    ),
    GoapOperator(
        "ReleaseEStopInterlock",
        "Release physical E-Stop circuit and verify safety interlocks",
        WS_INTERLOCKS_CLEAR, 0u,
        WS_INTERLOCKS_CLEAR, 0u,
        20, GoapActor.HUMAN_PHYSICAL, ""
    ),
    GoapOperator(
        "ClearSupervisorAndDriveFault",
        "Pulse FaultReset on AxisSupervisor & CiA 402 Controlword (0x0080)",
        WS_ECAT_BUS_OP | WS_INTERLOCKS_CLEAR | WS_SUPERVISOR_FAULT_CLEAR, WS_ECAT_BUS_OP | WS_INTERLOCKS_CLEAR,
        WS_SUPERVISOR_FAULT_CLEAR, 0u,
        10, GoapActor.BOB_CONFIRM, "clear_fault"
    ),
    GoapOperator(
        "EnableAxisDrive",
        "Arm servo power stage (CiA 402 0x0006 -> 0x0007 -> 0x000F Operation Enabled)",
        WS_ECAT_BUS_OP | WS_INTERLOCKS_CLEAR | WS_SUPERVISOR_FAULT_CLEAR | WS_DRIVE_ENABLED,
        WS_ECAT_BUS_OP | WS_INTERLOCKS_CLEAR | WS_SUPERVISOR_FAULT_CLEAR,
        WS_DRIVE_ENABLED, 0u,
        10, GoapActor.BOB_CONFIRM, "enable_axis"
    ),
    GoapOperator(
        "ExecuteHomeSequence",
        "Run supervised homing reference search to zero index/home switch",
        WS_ECAT_BUS_OP | WS_INTERLOCKS_CLEAR | WS_SUPERVISOR_FAULT_CLEAR | WS_DRIVE_ENABLED | WS_MOTION_IDLE | WS_AXIS_HOMED,
        WS_ECAT_BUS_OP | WS_INTERLOCKS_CLEAR | WS_SUPERVISOR_FAULT_CLEAR | WS_DRIVE_ENABLED | WS_MOTION_IDLE,
        WS_AXIS_HOMED, 0u,
        15, GoapActor.BOB_CONFIRM, "home_axis"
    )
];

struct GoapStepInstance {
    int       stepIndex = 0;
    char[36]  opId = 0;
    char[96]  title = 0;
    GoapActor actor = GoapActor.BOB_AUTO;
    char[24]  atomToConfirm = 0;
    bool      completed = false;
}

struct ActiveGoapPlan {
    bool                active = false;
    bool                watchingHardware = false;
    bool                completed = false;
    char[32]            goalName = 0;
    char[24]            targetAxis = 0;
    uint                goalMask = 0;
    uint                initialWorld = 0;
    GoapStepInstance[8] steps;
    size_t              numSteps = 0;
    size_t              currentIdx = 0;
    ulong               createdMonoMs = 0;
}

struct GoapWatcherTransition {
    bool      advanced       = false;
    bool      planCompleted  = false;
    bool      stageConfirm   = false;
    char[24]  confirmAtom    = 0;
    char[24]  targetAxis     = 0;
    char[320] displayMessage = 0;
    char[220] spokenCallout  = 0;
}

/// Sample live symbolic `WorldState` bitmask in `@nogc`
uint sampleWorldStateNogc(
    const ref ProprioceptiveSnapshot p,
    const ref CartridgeSnapshot snap,
    const(char)[] targetAxis = "BACKSTOP"
) @nogc nothrow pure {
    uint w = 0u;
    if (p.nicCarrier != 0) w |= WS_NIC_CARRIER_UP;
    if (snap.findCanonicalTarget(targetAxis) !is null) w |= WS_DRIVE_PROVISIONED;

    // Determine whether hardware power-cycle latch is suspected/active:
    //   - Either active drive error code has requires_repower == 1, OR
    //   - Physical NIC carrier is UP on an ECAT axis while MOTION.ECAT.BusUp == 0 (classic ECR60 AL 0x001E latch!)
    bool repowerNeeded = false;
    if (p.driveErrorCode != 0) {
        if (const(DriveFaultRecord)* fc = snap.findFaultCode("RTELLIGENT_ECR60", p.driveErrorCode)) {
            if (fc.requiresRepower != 0) repowerNeeded = true;
        }
    }
    if (p.nicCarrier != 0 && p.ecatBusUp == 0) {
        repowerNeeded = true;
    }
    if (!repowerNeeded) w |= WS_POWER_LATCH_CLEAR;

    if (p.ecatBusUp != 0) w |= WS_ECAT_BUS_OP;
    if (p.axisEStop == 0) w |= WS_INTERLOCKS_CLEAR;

    bool hasFault = (p.axisFaultCode != 0) || (p.driveErrorCode != 0) || (p.axisIsFaulted != 0) || (p.cia402FaultBit() != 0);
    if (!hasFault) w |= WS_SUPERVISOR_FAULT_CLEAR;

    if (p.axisIsEnabled != 0) w |= WS_DRIVE_ENABLED;
    if (p.axisIsHomed != 0)   w |= WS_AXIS_HOMED;
    if (p.axisActualVelIn > -0.01 && p.axisActualVelIn < 0.01) w |= WS_MOTION_IDLE;

    return w;
}

/// Deterministic `@nogc` minimum-cost Dijkstra/BFS state-space planner (`512` states max -> `< 0.1 ms`)
bool solveGoapPlanNogc(
    uint startWorld,
    uint goalMask,
    out size_t[8] outOpIndices,
    out size_t outLen
) @nogc nothrow pure {
    outLen = 0;
    if ((startWorld & goalMask) == goalMask) return true;

    enum size_t NUM_STATES = 512;
    int[NUM_STATES] bestCost;
    int[NUM_STATES] parentState;
    int[NUM_STATES] parentOp;
    bool[NUM_STATES] visited;
    for (size_t i = 0; i < NUM_STATES; ++i) {
        bestCost[i]    = 1_000_000;
        parentState[i] = -1;
        parentOp[i]    = -1;
        visited[i]     = false;
    }

    uint s0 = startWorld & 0x1FFu;
    bestCost[s0] = 0;
    int goalReachedState = -1;

    for (size_t iter = 0; iter < NUM_STATES; ++iter) {
        int u = -1;
        int minC = 1_000_000;
        for (size_t s = 0; s < NUM_STATES; ++s) {
            if (!visited[s] && bestCost[s] < minC) {
                minC = bestCost[s];
                u    = cast(int)s;
            }
        }
        if (u < 0) break;
        visited[u] = true;
        if (((cast(uint)u) & goalMask) == goalMask) {
            goalReachedState = u;
            break;
        }

        uint curW = cast(uint)u;
        for (size_t oi = 0; oi < kGoapOperators.length; ++oi) {
            auto op = &kGoapOperators[oi];
            if ((curW & op.preMask) != op.preVal) continue;
            uint nextW = ((curW & ~op.delMask) | op.addMask) & 0x1FFu;
            int nc = minC + op.cost;
            if (nc < bestCost[nextW]) {
                bestCost[nextW]    = nc;
                parentState[nextW] = u;
                parentOp[nextW]    = cast(int)oi;
            }
        }
    }

    if (goalReachedState < 0) return false;

    int[8] revOps;
    size_t rCount = 0;
    int cur = goalReachedState;
    while (cur >= 0 && parentOp[cur] >= 0 && rCount < revOps.length) {
        revOps[rCount++] = parentOp[cur];
        cur = parentState[cur];
    }
    for (size_t i = 0; i < rCount; ++i) {
        outOpIndices[i] = cast(size_t)revOps[rCount - 1 - i];
    }
    outLen = rCount;
    return true;
}

string actorBadge(GoapActor a) pure nothrow @nogc {
    final switch (a) {
        case GoapActor.BOB_AUTO:       return "BOB_AUTO";
        case GoapActor.BOB_CONFIRM:    return "BOB_CONFIRM";
        case GoapActor.HUMAN_PHYSICAL: return "HUMAN_PHYSICAL";
    }
}

struct GoapIntentMatch {
    bool   matched    = false;
    string goalName   = "";
    string targetAxis = "BACKSTOP";
    uint   goalMask   = 0u;
}

GoapIntentMatch tryMatchGoapGoal(string rawInput, const ref CartridgeSnapshot snap) {
    GoapIntentMatch m;
    string low = rawInput.strip().toLower();
    if (low.length == 0) return m;

    // Detect target axis if named
    for (size_t i = 0; i < snap.numTargets; ++i) {
        string cn = cstrSlice(snap.targets[i].canonicalName.ptr, snap.targets[i].canonicalName.length).idup;
        string al = cstrSlice(snap.targets[i].spokenAlias.ptr, snap.targets[i].spokenAlias.length).idup;
        if ((cn.length > 0 && low.indexOf(cn.toLower()) >= 0) || (al.length > 0 && low.indexOf(al.toLower()) >= 0)) {
            m.targetAxis = cn;
            break;
        }
    }

    enum uint HEALTHY_BUS_AND_DRIVE =
        WS_NIC_CARRIER_UP | WS_DRIVE_PROVISIONED | WS_POWER_LATCH_CLEAR | WS_ECAT_BUS_OP | WS_INTERLOCKS_CLEAR | WS_SUPERVISOR_FAULT_CLEAR;

    // 1. Bring online + enable + home ("bring backstop online and home", "recover and home")
    if ((low.indexOf("bring ") >= 0 || low.indexOf("recover") >= 0 || low.indexOf("initialize") >= 0) &&
        low.indexOf("home") >= 0 && low.indexOf("can bus") < 0 && low.indexOf("bundled") < 0 && low.indexOf("provision") < 0) {
        m.matched  = true;
        m.goalName = "BRING_ONLINE_AND_HOME";
        m.goalMask = HEALTHY_BUS_AND_DRIVE | WS_DRIVE_ENABLED | WS_AXIS_HOMED;
        return m;
    }

    // 2. Clear fault AND enable ("clear fault and enable", "recover and enable")
    if ((low.indexOf("clear fault") >= 0 || low.indexOf("fix") >= 0 || low.indexOf("recover") >= 0) &&
        (low.indexOf("and enable") >= 0 || low.indexOf("and arm") >= 0 || low.indexOf("then enable") >= 0)) {
        m.matched  = true;
        m.goalName = "RECOVER_AND_ENABLE";
        m.goalMask = HEALTHY_BUS_AND_DRIVE | WS_DRIVE_ENABLED;
        return m;
    }

    // 3. Fault recovery ("fix error", "fix fault", "fix it", "recover system", "recover ethercat", "resolve fault")
    if (low == "fix error" || low == "fix fault" || low == "fix errors" || low == "fix it" || low == "recover" ||
        low.startsWith("fix the ") || low.startsWith("recover ") || low.startsWith("resolve fault") ||
        low.startsWith("repair ") || low == "auto recover") {
        m.matched  = true;
        m.goalName = "SYSTEM_FAULT_RECOVERY";
        m.goalMask = HEALTHY_BUS_AND_DRIVE;
        return m;
    }

    return m;
}

class BobGoapPlanner {
    private ActiveGoapPlan _plan;

    const(ActiveGoapPlan)* activePlan() const return @nogc nothrow {
        return &_plan;
    }

    void abortPlan() @nogc nothrow {
        _plan = ActiveGoapPlan.init;
    }

    /// Synthesize and arm a fresh GOAP plan from live telemetry
    bool synthesizeAndArm(
        string goalName,
        string targetAxis,
        uint goalMask,
        const ref ProprioceptiveSnapshot prop,
        const ref CartridgeSnapshot snap,
        ulong nowMs,
        out string displayOut,
        out string spokenOut,
        out string stageConfirmAtomOut
    ) {
        stageConfirmAtomOut = "";
        uint curW = sampleWorldStateNogc(prop, snap, targetAxis);

        size_t[8] opIdx;
        size_t nSteps = 0;
        if (!solveGoapPlanNogc(curW, goalMask, opIdx, nSteps)) {
            displayOut = "GOAP Planner could not find a valid safety-compliant action path for goal " ~ goalName ~ ".";
            spokenOut  = "Unable to synthesize a valid recovery plan for that goal.";
            return false;
        }

        _plan = ActiveGoapPlan.init;
        copyFixed(_plan.goalName,   goalName);
        copyFixed(_plan.targetAxis, targetAxis);
        _plan.goalMask      = goalMask;
        _plan.initialWorld  = curW;
        _plan.createdMonoMs = nowMs;

        if (nSteps == 0) {
            _plan.completed = true;
            displayOut = format("GOAP Goal '%s' on %s is ALREADY SATISFIED (NIC carrier=UP, BusUp=OP, FaultCode=0).", goalName, targetAxis);
            spokenOut  = format("Goal already satisfied on %s. All registers are nominal.", targetAxis.toLower());
            return true;
        }

        _plan.active   = true;
        _plan.numSteps = nSteps;
        string[] lines;
        for (size_t i = 0; i < nSteps; ++i) {
            auto op = &kGoapOperators[opIdx[i]];
            auto st = &_plan.steps[i];
            st.stepIndex = cast(int)(i + 1);
            copyFixed(st.opId,          op.opId);
            copyFixed(st.title,         op.title);
            st.actor = op.actor;
            copyFixed(st.atomToConfirm, op.atomToConfirm);
            st.completed = false;
            lines ~= format("  Step %d [%s]: %s", i + 1, actorBadge(op.actor), op.title);
        }

        string ifn = cstrSlice(prop.ecatIface.ptr, prop.ecatIface.length).idup;
        if (ifn.length == 0) ifn = "enp8s0";

        auto first = &_plan.steps[0];
        auto firstOpId = cstrSlice(first.opId.ptr, first.opId.length);

        if (first.actor == GoapActor.HUMAN_PHYSICAL) {
            _plan.watchingHardware = true;
            displayOut = format(
                "GOAP Recovery Plan Synthesized (%d steps -> %s on %s) [LIVE 20 Hz WATCHER ARMED]:\n%s\n" ~
                "-> Waiting on Step 1 [HUMAN_PHYSICAL]: Watching %s + MOTION.ECAT.BusUp at 20 Hz; B.O.B. will advance automatically as soon as hardware responds.",
                nSteps, goalName, targetAxis, lines.join("\n"), ifn
            );
            if (firstOpId == "HumanCycle24vPower") {
                spokenOut = format(
                    "I cannot cycle physical 24-volt power in software. Flip the ECR60 breaker off for 3 seconds and back on — I am watching %s and the EtherCAT bus now and will advance as soon as it responds.",
                    ifn
                );
            } else if (firstOpId == "VerifyNicLink") {
                spokenOut = format(
                    "Ethernet carrier is down on %s. Seat the CAT6 cable and turn on 24-volt drive power — I am watching the link now and will advance automatically.",
                    ifn
                );
            } else {
                spokenOut = "Release the physical E-Stop button — I am watching safety interlocks at 20 hertz and will advance automatically.";
            }
        } else if (first.actor == GoapActor.BOB_CONFIRM) {
            _plan.watchingHardware = false;
            stageConfirmAtomOut = cstrSlice(first.atomToConfirm.ptr, first.atomToConfirm.length).idup;
            displayOut = format(
                "GOAP Plan Synthesized (%d steps -> %s on %s) [STEP 1 STAGED IN EXPECT_CONFIRM]:\n%s\n" ~
                "-> Say 'go' to execute Step 1 (%s) on %s.",
                nSteps, goalName, targetAxis, lines.join("\n"), firstOpId.idup, targetAxis
            );
            spokenOut = format("Recovery plan ready: %d %s. Say go to %s on %s.",
                               nSteps, nSteps == 1 ? "step" : "steps",
                               stageConfirmAtomOut == "clear_fault" ? "pulse fault reset"
                               : (stageConfirmAtomOut == "enable_axis" ? "enable servo torque" : "start homing"),
                               targetAxis.toLower());
        } else {
            _plan.watchingHardware = true;
            displayOut = format("GOAP Plan Synthesized (%d steps -> %s) [WATCHING BUS]:\n%s", nSteps, goalName, lines.join("\n"));
            spokenOut  = "Watching EtherCAT bus transition to operational state.";
        }
        return true;
    }

    /// Called when operator confirms a `[BOB_CONFIRM]` GOAP step ("go")
    void notifyStepConfirmedAndAdvance(
        const ref ProprioceptiveSnapshot prop,
        const ref CartridgeSnapshot snap,
        out string nextConfirmAtomOut,
        out string tailNoteOut
    ) {
        nextConfirmAtomOut = "";
        tailNoteOut        = "";
        if (!_plan.active || _plan.currentIdx >= _plan.numSteps) return;

        _plan.steps[_plan.currentIdx].completed = true;
        _plan.currentIdx++;
        if (_plan.currentIdx >= _plan.numSteps) {
            _plan.active           = false;
            _plan.watchingHardware = false;
            _plan.completed        = true;
            tailNoteOut = " [GOAP Plan COMPLETE]";
            return;
        }

        auto nxt = &_plan.steps[_plan.currentIdx];
        if (nxt.actor == GoapActor.BOB_CONFIRM) {
            nextConfirmAtomOut = cstrSlice(nxt.atomToConfirm.ptr, nxt.atomToConfirm.length).idup;
            tailNoteOut = format(" | Next GOAP Step %d: %s — say 'go' to continue.",
                                 nxt.stepIndex, cstrSlice(nxt.title.ptr, nxt.title.length));
        } else {
            _plan.watchingHardware = true;
            tailNoteOut = format(" | Watching hardware for GOAP Step %d (%s).",
                                 nxt.stepIndex, cstrSlice(nxt.title.ptr, nxt.title.length));
        }
    }

    /// Zero-GC 20 Hz (50 ms) hardware recovery watcher!
    /// Automatically advances `[HUMAN_PHYSICAL]` and `[BOB_AUTO]` steps as soon as live telemetry satisfies their effects!
    GoapWatcherTransition evaluateWatcherTick50ms(
        const ref ProprioceptiveSnapshot prop,
        const ref CartridgeSnapshot snap
    ) @nogc nothrow {
        GoapWatcherTransition tr;
        if (!_plan.active || !_plan.watchingHardware || _plan.currentIdx >= _plan.numSteps) {
            return tr;
        }

        auto tgt = cstrSlice(_plan.targetAxis.ptr, _plan.targetAxis.length);
        uint curW = sampleWorldStateNogc(prop, snap, tgt);

        bool progressed = false;
        while (_plan.currentIdx < _plan.numSteps) {
            auto st   = &_plan.steps[_plan.currentIdx];
            auto opId = cstrSlice(st.opId.ptr, st.opId.length);

            bool stepSatisfied = false;
            if (opId == "VerifyNicLink" && (curW & WS_NIC_CARRIER_UP) != 0) {
                stepSatisfied = true;
            } else if (opId == "HumanCycle24vPower" && (curW & WS_POWER_LATCH_CLEAR) != 0) {
                stepSatisfied = true;
            } else if (opId == "WaitBusOperational" && (curW & WS_ECAT_BUS_OP) != 0) {
                stepSatisfied = true;
            } else if (opId == "ReleaseEStopInterlock" && (curW & WS_INTERLOCKS_CLEAR) != 0) {
                stepSatisfied = true;
            } else if (opId == "ClearSupervisorAndDriveFault" && (curW & WS_SUPERVISOR_FAULT_CLEAR) != 0) {
                stepSatisfied = true;
            }

            if (stepSatisfied) {
                st.completed = true;
                _plan.currentIdx++;
                progressed = true;
            } else {
                break;
            }
        }

        if (!progressed) return tr;
        tr.advanced   = true;
        tr.targetAxis = _plan.targetAxis;

        // Did the entire goal succeed cleanly?
        if (_plan.currentIdx >= _plan.numSteps || (curW & _plan.goalMask) == _plan.goalMask) {
            for (size_t k = _plan.currentIdx; k < _plan.numSteps; ++k) _plan.steps[k].completed = true;
            _plan.currentIdx       = _plan.numSteps;
            _plan.active           = false;
            _plan.watchingHardware = false;
            _plan.completed        = true;
            tr.planCompleted       = true;
            copyFixed(tr.displayMessage, "[GOAP AUTO-ADVANCE] Hardware recovery detected — EtherCAT bus is Operational and all fault registers are clear. Plan COMPLETE.");
            copyFixed(tr.spokenCallout,  "EtherCAT bus is Operational and all fault registers are clear. Recovery plan complete.");
            return tr;
        }

        // Otherwise check the newly reached step
        auto nextSt = &_plan.steps[_plan.currentIdx];
        if (nextSt.actor == GoapActor.BOB_CONFIRM) {
            _plan.watchingHardware = false;
            tr.stageConfirm  = true;
            tr.confirmAtom   = nextSt.atomToConfirm;
            auto ca = cstrSlice(nextSt.atomToConfirm.ptr, nextSt.atomToConfirm.length);
            if (ca == "clear_fault") {
                copyFixed(tr.displayMessage, "[GOAP AUTO-ADVANCE] Link & EtherCAT BusUp recovered! Staged next step: Clear latched fault — say 'go' to pulse FaultReset.");
                copyFixed(tr.spokenCallout,  "EtherCAT bus is back in Operational state. Say go to pulse fault reset on Backstop.");
            } else if (ca == "enable_axis") {
                copyFixed(tr.displayMessage, "[GOAP AUTO-ADVANCE] Faults clear! Staged next step: Enable servo drive — say 'go' to arm.");
                copyFixed(tr.spokenCallout,  "Faults clear. Say go to enable servo torque.");
            } else {
                copyFixed(tr.displayMessage, "[GOAP AUTO-ADVANCE] Ready for next confirmation step — say 'go' to proceed.");
                copyFixed(tr.spokenCallout,  "Hardware ready. Say go to execute the next recovery step.");
            }
        } else {
            copyFixed(tr.displayMessage, "[GOAP AUTO-ADVANCE] Physical step verified; continuing hardware watch.");
            copyFixed(tr.spokenCallout,  "Link detected. Watching EtherCAT bus transition to Operational.");
        }
        return tr;
    }

    JSONValue toJson() const {
        JSONValue j = parseJSON("{}");
        j["active"]            = JSONValue(_plan.active);
        j["watching_hardware"] = JSONValue(_plan.watchingHardware);
        j["completed"]         = JSONValue(_plan.completed);
        j["goal_name"]         = JSONValue(cstrSlice(_plan.goalName.ptr, _plan.goalName.length).idup);
        j["target_axis"]       = JSONValue(cstrSlice(_plan.targetAxis.ptr, _plan.targetAxis.length).idup);
        j["current_step_idx"]  = JSONValue(cast(long)_plan.currentIdx);

        JSONValue[] sArr;
        for (size_t i = 0; i < _plan.numSteps; ++i) {
            auto s = &_plan.steps[i];
            JSONValue sj = parseJSON("{}");
            sj["step"]      = JSONValue(s.stepIndex);
            sj["op_id"]     = JSONValue(cstrSlice(s.opId.ptr, s.opId.length).idup);
            sj["title"]     = JSONValue(cstrSlice(s.title.ptr, s.title.length).idup);
            sj["actor"]     = JSONValue(actorBadge(s.actor));
            sj["completed"] = JSONValue(s.completed);
            sj["current"]   = JSONValue(_plan.active && i == _plan.currentIdx);
            sArr ~= sj;
        }
        j["steps"] = JSONValue(sArr);
        return j;
    }
}
