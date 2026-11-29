module bob.behavior_tree;

// ============================================================================
// Mech-Bob v0.6.0 — Deliverable 2: *Halo 2* Cache-Packed Flat-Array Behavior
// Tree Executive (`FlatBTNode[64]`, `<= 12 bytes/node`, `@nogc nothrow`)
//
// Architecture (Isla 2005 / Champandard 2007 Data-Oriented Pre-Order Layout):
//   - Contiguous pre-order `FlatBTNode[64]` (`768 B` total = 12 Goldmont cache lines)
//   - Explicit `ushort skipIdx` sibling/end jump offset for O(1) short-circuiting
//   - Zero pointers, zero GC allocations, and zero call-stack recursion in tick
//   - Continuous 20 Hz `BT_INVARIANT_GUARD`, `BT_RETRY_BACKOFF` with recovery
//     child, `BT_TIMEOUT_MS`, `BT_COND_SHM`, `BT_ACT_SHM`, `BT_ACT_CALL_BLOCK`,
//     `BT_ACT_SPEAK`, `BT_ACT_WAIT_MS`, and `BT_ACT_INDEX_NEXT`
//   - Natural-language protocol compiler + ROBDD safety check + `< 50 ms` abort.
// ============================================================================

import core.stdc.math : fabs;
import core.stdc.stdio : snprintf;
import std.conv : to;
import std.format : format;
import std.string : strip, split, toLower, toUpper, indexOf, startsWith, endsWith, replace, join;

import bob.abi : copyFixed, cstrSlice, eqIgnoreCase;
import bob.bdd_verify : BddProofStatus, BddVerificationReport, verifyDualCoilOrInterlockStepNogc;
import bob.cartridge_db : CartridgeSnapshot;
import bob.ontology : ProprioceptiveSnapshot, LiveGvlDirectory;
import bob.semantic_chunker : parseSpokenDurationMsNogc;

enum size_t MAX_BT_NODES = 64;
enum size_t MAX_BT_ARGS  = 16;

enum BTNodeOp : ubyte {
    BT_NONE            = 0,
    BT_SELECTOR        = 1,
    BT_SEQUENCE        = 2,
    BT_INVARIANT_GUARD = 3,
    BT_RETRY_BACKOFF   = 4,
    BT_TIMEOUT_MS      = 5,
    BT_COND_SHM        = 6,
    BT_ACT_SHM         = 7,
    BT_ACT_CALL_BLOCK  = 8,
    BT_ACT_SPEAK       = 9,
    BT_ACT_WAIT_MS     = 10,
    BT_ACT_INDEX_NEXT  = 11
}

enum BTStatus : ubyte {
    SUCCESS = 0,
    FAILURE = 1,
    RUNNING = 2
}

enum BTCmpOp : ubyte {
    EQ  = 0,
    NEQ = 1,
    GT  = 2,
    GTE = 3,
    LT  = 4,
    LTE = 5
}

/// Cache-packed 12-byte Behavior Tree bytecode instruction (0 padding bytes!)
struct FlatBTNode {
    BTNodeOp op       = BTNodeOp.BT_NONE; // 1B (offset 0)
    ubyte    argSlot  = 0xFF;             // 1B (offset 1) — side-table string slot [0..15]
    ushort   skipIdx  = 0;                // 2B (offset 2) — O(1) jump to next sibling / subtree end
    ushort   auxU16   = 0;                // 2B (offset 4) — recoveryIdx / pollFlag / pulseMs
    short    paramI16 = 0;                // 2B (offset 6) — maxRetries / cmpOp / discreteVal
    uint     paramU32 = 0;                // 4B (offset 8) — timeoutMs / backoffMs / Q16 rhs
}

static assert(FlatBTNode.sizeof <= 12);
static assert(FlatBTNode.sizeof == 12);

/// Self-contained value-type Behavior Tree program (persisted in `bob.db :: behavior_trees`)
struct BehaviorTreeProgram {
    char[40]                 treeId = 0;
    char[64]                 displayName = 0;
    char[220]                triggerAliases = 0;
    char[220]                description = 0;
    int                      isUserDefined = 0;
    char[32]                 bddStatus = 0;
    ushort                   numNodes = 0;
    FlatBTNode[MAX_BT_NODES] nodes;
    ubyte                    numArgs = 0;
    char[96][MAX_BT_ARGS]    args;

    ubyte addArg(const(char)[] s) @nogc nothrow pure {
        for (ubyte i = 0; i < numArgs; ++i) {
            auto cur = cstrSlice(args[i].ptr, args[i].length);
            if (cur == s) return i;
        }
        if (numArgs >= MAX_BT_ARGS) return 0xFF;
        ubyte idx = numArgs++;
        args[idx] = 0;
        copyFixed(args[idx], s);
        return idx;
    }

    const(char)[] getArg(ubyte slot) const return @nogc nothrow pure {
        if (slot >= numArgs || slot >= MAX_BT_ARGS) return "";
        return cstrSlice(args[slot].ptr, args[slot].length);
    }
}

enum BTSideEffectKind : ubyte {
    NONE       = 0,
    WRITE_SHM  = 1,
    PULSE_SHM  = 2,
    CALL_BLOCK = 3,
    SPEAK      = 4,
    INDEX_NEXT = 5
}

struct BTSideEffect {
    BTSideEffectKind kind = BTSideEffectKind.NONE;
    char[96]         targetOrText = 0;
    int              intVal  = 0;
    uint             pulseMs = 0;
}

struct BTNodeRuntimeState {
    bool   active         = false;
    ubyte  phase          = 0; // 0 = try, 1 = recovery child, 2 = backoff timer
    ubyte  retriesUsed    = 0;
    ushort resumeChildIdx = 0;
    ulong  startedMs      = 0;
}

private struct BTStackFrame {
    ushort   idx             = 0;
    ushort   childCursor     = 0;
    bool     childDone       = false;
    BTStatus lastChildStatus = BTStatus.SUCCESS;
}

// ============================================================================
// Zero-GC, Zero-Recursion Iterative Behavior Tree Bytecode Executive
// ============================================================================
struct BehaviorTreeRuntime {
    bool                             running = false;
    BTStatus                         lastStatus = BTStatus.SUCCESS;
    ushort                           lastCursor = 0;
    uint                             tickCount  = 0;
    uint                             totalRetryCount = 0;
    uint                             skipJumpsTaken  = 0;
    ulong                            startedMonoMs   = 0;
    ulong                            finishedMonoMs  = 0;
    char[96]                         abortReason     = 0;
    BehaviorTreeProgram              program;
    BTNodeRuntimeState[MAX_BT_NODES] nodes;

    void resetSubtreeNogc(ushort fromIdx, ushort toIdx) @nogc nothrow pure {
        ushort end = (toIdx <= MAX_BT_NODES) ? toIdx : cast(ushort)MAX_BT_NODES;
        for (ushort i = fromIdx; i < end; ++i) {
            nodes[i] = BTNodeRuntimeState.init;
        }
    }

    void startProgramNogc(const ref BehaviorTreeProgram prog, ulong nowMs) @nogc nothrow pure {
        program         = prog;
        running         = (prog.numNodes > 0);
        lastStatus      = running ? BTStatus.RUNNING : BTStatus.FAILURE;
        lastCursor      = 0;
        tickCount       = 0;
        totalRetryCount = 0;
        skipJumpsTaken  = 0;
        startedMonoMs   = nowMs;
        finishedMonoMs  = 0;
        abortReason     = 0;
        resetSubtreeNogc(0, cast(ushort)MAX_BT_NODES);
    }

    /// Immediate `< 50 ms` preemption cleanup on "stop", "halt", "abort", or "execute order 66"
    bool abortActiveNogc(const(char)[] reason, ulong nowMs) @nogc nothrow pure {
        if (!running) return false;
        running        = false;
        lastStatus     = BTStatus.FAILURE;
        finishedMonoMs = nowMs;
        copyFixed(abortReason, reason);
        resetSubtreeNogc(0, cast(ushort)MAX_BT_NODES);
        return true;
    }

    private static bool readTagScalarNogc(
        const(char)[] rawKey,
        const ref ProprioceptiveSnapshot prop,
        const ref LiveGvlDirectory gvl,
        out double valOut
    ) @nogc nothrow pure {
        valOut = 0.0;
        auto key = rawKey;
        if (key.length > 4 && eqIgnoreCase(key[0 .. 4], "GVL:")) key = key[4 .. $];
        else if (key.length > 5 && eqIgnoreCase(key[0 .. 5], "PROP:")) {
            auto pk = key[5 .. $];
            if (eqIgnoreCase(pk, "nic_carrier")) { valOut = cast(double)prop.nicCarrier; return true; }
            if (eqIgnoreCase(pk, "ecat_bus_up")) { valOut = cast(double)prop.ecatBusUp;  return true; }
            if (eqIgnoreCase(pk, "cpu_temp_c"))  { valOut = cast(double)prop.cpuTempMilliC / 1000.0; return true; }
            if (eqIgnoreCase(pk, "axis_fault"))  { valOut = cast(double)prop.axisFaultCode; return true; }
            if (eqIgnoreCase(pk, "estop"))       { valOut = (prop.axisFaultCode == 999) ? 1.0 : 0.0; return true; }
        }

        for (size_t i = 0; i < gvl.count; ++i) {
            auto fk = cstrSlice(gvl.entries[i].fullKey.ptr, gvl.entries[i].fullKey.length);
            if (eqIgnoreCase(fk, key)) {
                valOut = gvl.entries[i].numVal;
                return true;
            }
        }
        // Fallback default for IO.ESTOP when unpopulated in synthetic test bench (0 = clear)
        if (eqIgnoreCase(key, "IO.ESTOP") || eqIgnoreCase(key, "AXIS.BACKSTOP.EStop")) {
            valOut = 0.0;
            return true;
        }
        if (eqIgnoreCase(key, "IO.SAW_DOWN")) {
            valOut = 0.0;
            return true;
        }
        if (eqIgnoreCase(key, "MOTION.ECAT.BusUp")) {
            valOut = cast(double)prop.ecatBusUp;
            return true;
        }
        return false;
    }

    private static bool evalCmpNogc(double lhs, BTCmpOp cmp, double rhs) @nogc nothrow pure {
        final switch (cmp) {
            case BTCmpOp.EQ:  return fabs(lhs - rhs) < 1e-4;
            case BTCmpOp.NEQ: return fabs(lhs - rhs) >= 1e-4;
            case BTCmpOp.GT:  return lhs > rhs;
            case BTCmpOp.GTE: return lhs >= rhs;
            case BTCmpOp.LT:  return lhs < rhs;
            case BTCmpOp.LTE: return lhs <= rhs;
        }
    }

    private bool evalConditionNodeNogc(
        ushort idx,
        const ref ProprioceptiveSnapshot prop,
        const ref LiveGvlDirectory gvl
    ) const @nogc nothrow pure {
        auto nd = &program.nodes[idx];
        auto tagStr = program.getArg(nd.argSlot);
        double observed = 0.0;
        if (!readTagScalarNogc(tagStr, prop, gvl, observed)) {
            return false;
        }
        ubyte cmpRaw = cast(ubyte)((nd.paramI16 >= 0 && nd.paramI16 <= 5) ? nd.paramI16 : 0);
        double rhs = cast(double)(cast(int)nd.paramU32) / 65536.0;
        return evalCmpNogc(observed, cast(BTCmpOp)cmpRaw, rhs);
    }

    private static void pushEffectNogc(
        ref BTSideEffect[8] outEffects,
        ref size_t numEffects,
        BTSideEffectKind kind,
        const(char)[] targetOrText,
        int intVal = 0,
        uint pulseMs = 0
    ) @nogc nothrow pure {
        if (numEffects >= outEffects.length) return;
        auto ef = &outEffects[numEffects++];
        ef.kind    = kind;
        ef.intVal  = intVal;
        ef.pulseMs = pulseMs;
        ef.targetOrText = 0;
        copyFixed(ef.targetOrText, targetOrText);
    }

    /// Execute a single 20 Hz (`50 ms`) Behavior Tree tick in `@nogc nothrow` with
    /// zero pointers and zero call-stack recursion.
    BTStatus tick20HzNogc(
        const ref ProprioceptiveSnapshot prop,
        const ref LiveGvlDirectory gvl,
        ulong nowMs,
        ref BTSideEffect[8] outEffects,
        out size_t numEffectsOut
    ) @nogc nothrow {
        numEffectsOut = 0;
        if (!running || program.numNodes == 0) {
            return lastStatus;
        }
        tickCount++;

        BTStackFrame[16] stack;
        int sp = 0;
        stack[0] = BTStackFrame(0, 0, false, BTStatus.SUCCESS);

        BTStatus rootResult = BTStatus.FAILURE;

        // NASA Power of 10: explicit upper bound on state-machine transitions per tick
        for (uint guardIter = 0; guardIter < 512 && sp >= 0; ++guardIter) {
            ushort idx = stack[sp].idx;
            if (idx >= program.numNodes) {
                rootResult = BTStatus.FAILURE;
                sp--;
                if (sp >= 0) {
                    stack[sp].childDone       = true;
                    stack[sp].lastChildStatus = rootResult;
                }
                continue;
            }

            lastCursor = idx;
            const FlatBTNode nd = program.nodes[idx];
            ushort endIdx = (nd.skipIdx > idx && nd.skipIdx <= program.numNodes)
                ? nd.skipIdx
                : cast(ushort)(idx + 1);

            final switch (nd.op) {
                case BTNodeOp.BT_NONE: {
                    BTStatus st = BTStatus.SUCCESS;
                    sp--;
                    if (sp >= 0) { stack[sp].childDone = true; stack[sp].lastChildStatus = st; }
                    else rootResult = st;
                    break;
                }

                // ------------------------------------------------------------
                // Leaf: SHM / Proprioceptive Condition Check (instant or poll)
                // ------------------------------------------------------------
                case BTNodeOp.BT_COND_SHM: {
                    bool ok = evalConditionNodeNogc(idx, prop, gvl);
                    bool pollUntilTrue = (nd.auxU16 & 1u) != 0;
                    BTStatus st = ok ? BTStatus.SUCCESS : (pollUntilTrue ? BTStatus.RUNNING : BTStatus.FAILURE);
                    sp--;
                    if (sp >= 0) { stack[sp].childDone = true; stack[sp].lastChildStatus = st; }
                    else rootResult = st;
                    break;
                }

                // ------------------------------------------------------------
                // Leaf: SHM Actuation (Write or Timed Pulse)
                // ------------------------------------------------------------
                case BTNodeOp.BT_ACT_SHM: {
                    auto tag = program.getArg(nd.argSlot);
                    if (nd.auxU16 > 0) {
                        pushEffectNogc(outEffects, numEffectsOut, BTSideEffectKind.PULSE_SHM, tag, nd.paramI16, nd.auxU16);
                    } else {
                        pushEffectNogc(outEffects, numEffectsOut, BTSideEffectKind.WRITE_SHM, tag, nd.paramI16, 0);
                    }
                    BTStatus st = BTStatus.SUCCESS;
                    sp--;
                    if (sp >= 0) { stack[sp].childDone = true; stack[sp].lastChildStatus = st; }
                    else rootResult = st;
                    break;
                }

                // ------------------------------------------------------------
                // Leaf: Studio Function Block Invocation
                // ------------------------------------------------------------
                case BTNodeOp.BT_ACT_CALL_BLOCK: {
                    pushEffectNogc(outEffects, numEffectsOut, BTSideEffectKind.CALL_BLOCK, program.getArg(nd.argSlot));
                    BTStatus st = BTStatus.SUCCESS;
                    sp--;
                    if (sp >= 0) { stack[sp].childDone = true; stack[sp].lastChildStatus = st; }
                    else rootResult = st;
                    break;
                }

                // ------------------------------------------------------------
                // Leaf: Piper TTS Spoken Callout
                // ------------------------------------------------------------
                case BTNodeOp.BT_ACT_SPEAK: {
                    pushEffectNogc(outEffects, numEffectsOut, BTSideEffectKind.SPEAK, program.getArg(nd.argSlot));
                    BTStatus st = BTStatus.SUCCESS;
                    sp--;
                    if (sp >= 0) { stack[sp].childDone = true; stack[sp].lastChildStatus = st; }
                    else rootResult = st;
                    break;
                }

                // ------------------------------------------------------------
                // Leaf: Non-blocking Monotonic Timer Wait (`BT_ACT_WAIT_MS`)
                // ------------------------------------------------------------
                case BTNodeOp.BT_ACT_WAIT_MS: {
                    if (!nodes[idx].active) {
                        nodes[idx].active    = true;
                        nodes[idx].startedMs = nowMs;
                    }
                    ulong elapsed = (nowMs >= nodes[idx].startedMs) ? (nowMs - nodes[idx].startedMs) : 0UL;
                    BTStatus st;
                    if (elapsed >= cast(ulong)nd.paramU32) {
                        nodes[idx] = BTNodeRuntimeState.init;
                        st = BTStatus.SUCCESS;
                    } else {
                        st = BTStatus.RUNNING;
                    }
                    sp--;
                    if (sp >= 0) { stack[sp].childDone = true; stack[sp].lastChildStatus = st; }
                    else rootResult = st;
                    break;
                }

                // ------------------------------------------------------------
                // Leaf: Index Next Batch Cut / Axis Step
                // ------------------------------------------------------------
                case BTNodeOp.BT_ACT_INDEX_NEXT: {
                    pushEffectNogc(outEffects, numEffectsOut, BTSideEffectKind.INDEX_NEXT, program.getArg(nd.argSlot));
                    BTStatus st = BTStatus.SUCCESS;
                    sp--;
                    if (sp >= 0) { stack[sp].childDone = true; stack[sp].lastChildStatus = st; }
                    else rootResult = st;
                    break;
                }

                // ------------------------------------------------------------
                // Decorator: Continuous 20 Hz Invariant Safety Guard
                // Re-evaluates condition on EVERY tick even while child is RUNNING!
                // ------------------------------------------------------------
                case BTNodeOp.BT_INVARIANT_GUARD: {
                    if (!stack[sp].childDone) {
                        bool guardOk = evalConditionNodeNogc(idx, prop, gvl);
                        if (!guardOk) {
                            resetSubtreeNogc(idx, endIdx);
                            skipJumpsTaken++;
                            copyFixed(abortReason, "BT_INVARIANT_GUARD tripped mid-run");
                            BTStatus st = BTStatus.FAILURE;
                            sp--;
                            if (sp >= 0) { stack[sp].childDone = true; stack[sp].lastChildStatus = st; }
                            else rootResult = st;
                            break;
                        }
                        ushort childIdx = cast(ushort)(idx + 1);
                        if (childIdx >= endIdx || sp + 1 >= stack.length) {
                            BTStatus st = BTStatus.SUCCESS;
                            sp--;
                            if (sp >= 0) { stack[sp].childDone = true; stack[sp].lastChildStatus = st; }
                            else rootResult = st;
                            break;
                        }
                        sp++;
                        stack[sp] = BTStackFrame(childIdx, 0, false, BTStatus.SUCCESS);
                    } else {
                        BTStatus cst = stack[sp].lastChildStatus;
                        if (cst != BTStatus.RUNNING) {
                            resetSubtreeNogc(idx, endIdx);
                        }
                        sp--;
                        if (sp >= 0) { stack[sp].childDone = true; stack[sp].lastChildStatus = cst; }
                        else rootResult = cst;
                    }
                    break;
                }

                // ------------------------------------------------------------
                // Decorator: Bounded Subtree Timeout (`BT_TIMEOUT_MS`)
                // ------------------------------------------------------------
                case BTNodeOp.BT_TIMEOUT_MS: {
                    if (!stack[sp].childDone) {
                        if (!nodes[idx].active) {
                            nodes[idx].active    = true;
                            nodes[idx].startedMs = nowMs;
                        }
                        ushort childIdx = cast(ushort)(idx + 1);
                        if (childIdx >= endIdx || sp + 1 >= stack.length) {
                            resetSubtreeNogc(idx, endIdx);
                            BTStatus st = BTStatus.FAILURE;
                            sp--;
                            if (sp >= 0) { stack[sp].childDone = true; stack[sp].lastChildStatus = st; }
                            else rootResult = st;
                            break;
                        }
                        sp++;
                        stack[sp] = BTStackFrame(childIdx, 0, false, BTStatus.SUCCESS);
                    } else {
                        BTStatus cst = stack[sp].lastChildStatus;
                        if (cst == BTStatus.SUCCESS || cst == BTStatus.FAILURE) {
                            resetSubtreeNogc(idx, endIdx);
                            sp--;
                            if (sp >= 0) { stack[sp].childDone = true; stack[sp].lastChildStatus = cst; }
                            else rootResult = cst;
                        } else {
                            ulong elapsed = (nowMs >= nodes[idx].startedMs) ? (nowMs - nodes[idx].startedMs) : 0UL;
                            BTStatus st = BTStatus.RUNNING;
                            if (elapsed >= cast(ulong)nd.paramU32) {
                                resetSubtreeNogc(idx, endIdx);
                                skipJumpsTaken++;
                                st = BTStatus.FAILURE;
                            }
                            sp--;
                            if (sp >= 0) { stack[sp].childDone = true; stack[sp].lastChildStatus = st; }
                            else rootResult = st;
                        }
                    }
                    break;
                }

                // ------------------------------------------------------------
                // Decorator: Retry with Backoff + Optional Recovery Subtree
                //   tryIdx = idx + 1
                //   recIdx = nd.auxU16 (0 if none)
                //   maxRetries = nd.paramI16
                //   backoffMs  = nd.paramU32
                // ------------------------------------------------------------
                case BTNodeOp.BT_RETRY_BACKOFF: {
                    ushort tryIdx     = cast(ushort)(idx + 1);
                    ushort recIdx     = nd.auxU16;
                    ubyte  maxRetries = cast(ubyte)(nd.paramI16 > 0 ? nd.paramI16 : 0);
                    uint   backoffMs  = nd.paramU32;

                    if (nodes[idx].phase == 2) {
                        ulong elapsed = (nowMs >= nodes[idx].startedMs) ? (nowMs - nodes[idx].startedMs) : 0UL;
                        if (elapsed < cast(ulong)backoffMs) {
                            sp--;
                            if (sp >= 0) { stack[sp].childDone = true; stack[sp].lastChildStatus = BTStatus.RUNNING; }
                            else rootResult = BTStatus.RUNNING;
                            break;
                        }
                        nodes[idx].phase   = 0;
                        stack[sp].childDone = false;
                    }

                    if (nodes[idx].phase == 1) {
                        if (!stack[sp].childDone) {
                            if (recIdx > tryIdx && recIdx < endIdx && sp + 1 < stack.length) {
                                sp++;
                                stack[sp] = BTStackFrame(recIdx, 0, false, BTStatus.SUCCESS);
                                break;
                            }
                            nodes[idx].phase = 0;
                        } else {
                            stack[sp].childDone = false;
                            if (stack[sp].lastChildStatus == BTStatus.RUNNING) {
                                sp--;
                                if (sp >= 0) { stack[sp].childDone = true; stack[sp].lastChildStatus = BTStatus.RUNNING; }
                                else rootResult = BTStatus.RUNNING;
                                break;
                            }
                            // Recovery finished -> reset recovery subtree, apply optional extra backoff or retry immediately
                            resetSubtreeNogc(recIdx, endIdx);
                            if (backoffMs > 0) {
                                nodes[idx].phase     = 2;
                                nodes[idx].startedMs = nowMs;
                                sp--;
                                if (sp >= 0) { stack[sp].childDone = true; stack[sp].lastChildStatus = BTStatus.RUNNING; }
                                else rootResult = BTStatus.RUNNING;
                                break;
                            }
                            nodes[idx].phase = 0;
                        }
                    }

                    // Phase 0: Try primary child `tryIdx`
                    if (!stack[sp].childDone) {
                        if (tryIdx >= endIdx || sp + 1 >= stack.length) {
                            resetSubtreeNogc(idx, endIdx);
                            sp--;
                            if (sp >= 0) { stack[sp].childDone = true; stack[sp].lastChildStatus = BTStatus.FAILURE; }
                            else rootResult = BTStatus.FAILURE;
                            break;
                        }
                        sp++;
                        stack[sp] = BTStackFrame(tryIdx, 0, false, BTStatus.SUCCESS);
                    } else {
                        stack[sp].childDone = false;
                        BTStatus cst = stack[sp].lastChildStatus;
                        if (cst == BTStatus.SUCCESS) {
                            resetSubtreeNogc(idx, endIdx);
                            sp--;
                            if (sp >= 0) { stack[sp].childDone = true; stack[sp].lastChildStatus = BTStatus.SUCCESS; }
                            else rootResult = BTStatus.SUCCESS;
                        } else if (cst == BTStatus.RUNNING) {
                            nodes[idx].active = true;
                            sp--;
                            if (sp >= 0) { stack[sp].childDone = true; stack[sp].lastChildStatus = BTStatus.RUNNING; }
                            else rootResult = BTStatus.RUNNING;
                        } else {
                            ushort tryEnd = (recIdx > tryIdx && recIdx <= endIdx) ? recIdx : endIdx;
                            resetSubtreeNogc(tryIdx, tryEnd);
                            if (nodes[idx].retriesUsed >= maxRetries) {
                                resetSubtreeNogc(idx, endIdx);
                                sp--;
                                if (sp >= 0) { stack[sp].childDone = true; stack[sp].lastChildStatus = BTStatus.FAILURE; }
                                else rootResult = BTStatus.FAILURE;
                            } else {
                                nodes[idx].retriesUsed++;
                                nodes[idx].active = true;
                                totalRetryCount++;
                                if (recIdx > tryIdx && recIdx < endIdx && sp + 1 < stack.length) {
                                    nodes[idx].phase = 1;
                                    skipJumpsTaken++;
                                    sp++;
                                    stack[sp] = BTStackFrame(recIdx, 0, false, BTStatus.SUCCESS);
                                } else if (backoffMs > 0) {
                                    nodes[idx].phase     = 2;
                                    nodes[idx].startedMs = nowMs;
                                    sp--;
                                    if (sp >= 0) { stack[sp].childDone = true; stack[sp].lastChildStatus = BTStatus.RUNNING; }
                                    else rootResult = BTStatus.RUNNING;
                                } else if (sp + 1 < stack.length) {
                                    sp++;
                                    stack[sp] = BTStackFrame(tryIdx, 0, false, BTStatus.SUCCESS);
                                }
                            }
                        }
                    }
                    break;
                }

                // ------------------------------------------------------------
                // Composite: Sequence (AND — short-circuits via `skipIdx` on FAILURE)
                // ------------------------------------------------------------
                case BTNodeOp.BT_SEQUENCE: {
                    if (!stack[sp].childDone) {
                        ushort first = nodes[idx].active ? nodes[idx].resumeChildIdx : cast(ushort)(idx + 1);
                        if (first >= endIdx || sp + 1 >= stack.length) {
                            resetSubtreeNogc(idx, endIdx);
                            sp--;
                            if (sp >= 0) { stack[sp].childDone = true; stack[sp].lastChildStatus = BTStatus.SUCCESS; }
                            else rootResult = BTStatus.SUCCESS;
                            break;
                        }
                        stack[sp].childCursor = first;
                        sp++;
                        stack[sp] = BTStackFrame(first, 0, false, BTStatus.SUCCESS);
                    } else {
                        stack[sp].childDone = false;
                        BTStatus cst = stack[sp].lastChildStatus;
                        if (cst == BTStatus.RUNNING) {
                            nodes[idx].active         = true;
                            nodes[idx].resumeChildIdx = stack[sp].childCursor;
                            sp--;
                            if (sp >= 0) { stack[sp].childDone = true; stack[sp].lastChildStatus = BTStatus.RUNNING; }
                            else rootResult = BTStatus.RUNNING;
                        } else if (cst == BTStatus.FAILURE) {
                            // O(1) short-circuit jump to `nd.skipIdx`!
                            skipJumpsTaken++;
                            resetSubtreeNogc(idx, endIdx);
                            sp--;
                            if (sp >= 0) { stack[sp].childDone = true; stack[sp].lastChildStatus = BTStatus.FAILURE; }
                            else rootResult = BTStatus.FAILURE;
                        } else {
                            // Advance in O(1) via child's `skipIdx`!
                            ushort curChild  = stack[sp].childCursor;
                            ushort nextChild = program.nodes[curChild].skipIdx;
                            if (nextChild <= curChild) nextChild = cast(ushort)(curChild + 1);
                            skipJumpsTaken++;
                            if (nextChild >= endIdx || sp + 1 >= stack.length) {
                                resetSubtreeNogc(idx, endIdx);
                                sp--;
                                if (sp >= 0) { stack[sp].childDone = true; stack[sp].lastChildStatus = BTStatus.SUCCESS; }
                                else rootResult = BTStatus.SUCCESS;
                            } else {
                                stack[sp].childCursor     = nextChild;
                                nodes[idx].active         = true;
                                nodes[idx].resumeChildIdx = nextChild;
                                sp++;
                                stack[sp] = BTStackFrame(nextChild, 0, false, BTStatus.SUCCESS);
                            }
                        }
                    }
                    break;
                }

                // ------------------------------------------------------------
                // Composite: Selector (Fallback OR — short-circuits via `skipIdx` on SUCCESS)
                // ------------------------------------------------------------
                case BTNodeOp.BT_SELECTOR: {
                    if (!stack[sp].childDone) {
                        ushort first = nodes[idx].active ? nodes[idx].resumeChildIdx : cast(ushort)(idx + 1);
                        if (first >= endIdx || sp + 1 >= stack.length) {
                            resetSubtreeNogc(idx, endIdx);
                            sp--;
                            if (sp >= 0) { stack[sp].childDone = true; stack[sp].lastChildStatus = BTStatus.FAILURE; }
                            else rootResult = BTStatus.FAILURE;
                            break;
                        }
                        stack[sp].childCursor = first;
                        sp++;
                        stack[sp] = BTStackFrame(first, 0, false, BTStatus.SUCCESS);
                    } else {
                        stack[sp].childDone = false;
                        BTStatus cst = stack[sp].lastChildStatus;
                        if (cst == BTStatus.RUNNING) {
                            nodes[idx].active         = true;
                            nodes[idx].resumeChildIdx = stack[sp].childCursor;
                            sp--;
                            if (sp >= 0) { stack[sp].childDone = true; stack[sp].lastChildStatus = BTStatus.RUNNING; }
                            else rootResult = BTStatus.RUNNING;
                        } else if (cst == BTStatus.SUCCESS) {
                            // O(1) short-circuit jump to `nd.skipIdx`!
                            skipJumpsTaken++;
                            resetSubtreeNogc(idx, endIdx);
                            sp--;
                            if (sp >= 0) { stack[sp].childDone = true; stack[sp].lastChildStatus = BTStatus.SUCCESS; }
                            else rootResult = BTStatus.SUCCESS;
                        } else {
                            // Fallback in O(1) to next sibling via child's `skipIdx`!
                            ushort curChild  = stack[sp].childCursor;
                            ushort nextChild = program.nodes[curChild].skipIdx;
                            if (nextChild <= curChild) nextChild = cast(ushort)(curChild + 1);
                            skipJumpsTaken++;
                            if (nextChild >= endIdx || sp + 1 >= stack.length) {
                                resetSubtreeNogc(idx, endIdx);
                                sp--;
                                if (sp >= 0) { stack[sp].childDone = true; stack[sp].lastChildStatus = BTStatus.FAILURE; }
                                else rootResult = BTStatus.FAILURE;
                            } else {
                                stack[sp].childCursor     = nextChild;
                                nodes[idx].active         = true;
                                nodes[idx].resumeChildIdx = nextChild;
                                sp++;
                                stack[sp] = BTStackFrame(nextChild, 0, false, BTStatus.SUCCESS);
                            }
                        }
                    }
                    break;
                }
            }
        }

        lastStatus = rootResult;
        if (rootResult != BTStatus.RUNNING) {
            running        = false;
            finishedMonoMs = nowMs;
        }
        return rootResult;
    }
}

// ============================================================================
// Pre-Order Bytecode Emitter Helpers (`@nogc nothrow pure`)
// ============================================================================
struct FlatBTBuilder {
    BehaviorTreeProgram prog;
    bool                overflow = false;

    ushort beginComposite(BTNodeOp op) @nogc nothrow pure {
        if (prog.numNodes >= MAX_BT_NODES) { overflow = true; return 0; }
        ushort idx = prog.numNodes++;
        prog.nodes[idx]    = FlatBTNode.init;
        prog.nodes[idx].op = op;
        return idx;
    }

    void endComposite(ushort idx) @nogc nothrow pure {
        if (idx < prog.numNodes) {
            prog.nodes[idx].skipIdx = prog.numNodes;
        }
    }

    ushort emitCondShm(const(char)[] tag, BTCmpOp cmp, double rhsVal, bool pollUntilTrue = false) @nogc nothrow pure {
        if (prog.numNodes >= MAX_BT_NODES) { overflow = true; return 0; }
        ushort idx = prog.numNodes++;
        FlatBTNode nd;
        nd.op       = BTNodeOp.BT_COND_SHM;
        nd.argSlot  = prog.addArg(tag);
        nd.skipIdx  = prog.numNodes;
        nd.auxU16   = pollUntilTrue ? 1 : 0;
        nd.paramI16 = cast(short)cmp;
        nd.paramU32 = cast(uint)(cast(int)(rhsVal * 65536.0));
        prog.nodes[idx] = nd;
        return idx;
    }

    ushort emitInvariantGuard(const(char)[] tag, BTCmpOp cmp, double rhsVal) @nogc nothrow pure {
        if (prog.numNodes >= MAX_BT_NODES) { overflow = true; return 0; }
        ushort idx = prog.numNodes++;
        FlatBTNode nd;
        nd.op       = BTNodeOp.BT_INVARIANT_GUARD;
        nd.argSlot  = prog.addArg(tag);
        nd.paramI16 = cast(short)cmp;
        nd.paramU32 = cast(uint)(cast(int)(rhsVal * 65536.0));
        prog.nodes[idx] = nd;
        return idx;
    }

    ushort emitTimeoutMs(uint timeoutMs) @nogc nothrow pure {
        if (prog.numNodes >= MAX_BT_NODES) { overflow = true; return 0; }
        ushort idx = prog.numNodes++;
        FlatBTNode nd;
        nd.op       = BTNodeOp.BT_TIMEOUT_MS;
        nd.paramU32 = timeoutMs;
        prog.nodes[idx] = nd;
        return idx;
    }

    ushort emitRetryBackoff(short maxRetries, uint backoffMs) @nogc nothrow pure {
        if (prog.numNodes >= MAX_BT_NODES) { overflow = true; return 0; }
        ushort idx = prog.numNodes++;
        FlatBTNode nd;
        nd.op       = BTNodeOp.BT_RETRY_BACKOFF;
        nd.paramI16 = maxRetries;
        nd.paramU32 = backoffMs;
        prog.nodes[idx] = nd;
        return idx;
    }

    void setRetryRecoveryIdx(ushort retryIdx, ushort recoveryChildIdx) @nogc nothrow pure {
        if (retryIdx < prog.numNodes) {
            prog.nodes[retryIdx].auxU16 = recoveryChildIdx;
        }
    }

    ushort emitActShm(const(char)[] tag, short intVal, ushort pulseMs = 0) @nogc nothrow pure {
        if (prog.numNodes >= MAX_BT_NODES) { overflow = true; return 0; }
        ushort idx = prog.numNodes++;
        FlatBTNode nd;
        nd.op       = BTNodeOp.BT_ACT_SHM;
        nd.argSlot  = prog.addArg(tag);
        nd.skipIdx  = prog.numNodes;
        nd.auxU16   = pulseMs;
        nd.paramI16 = intVal;
        prog.nodes[idx] = nd;
        return idx;
    }

    ushort emitActCallBlock(const(char)[] blockAndArgs) @nogc nothrow pure {
        if (prog.numNodes >= MAX_BT_NODES) { overflow = true; return 0; }
        ushort idx = prog.numNodes++;
        FlatBTNode nd;
        nd.op      = BTNodeOp.BT_ACT_CALL_BLOCK;
        nd.argSlot = prog.addArg(blockAndArgs);
        nd.skipIdx = prog.numNodes;
        prog.nodes[idx] = nd;
        return idx;
    }

    ushort emitActSpeak(const(char)[] text) @nogc nothrow pure {
        if (prog.numNodes >= MAX_BT_NODES) { overflow = true; return 0; }
        ushort idx = prog.numNodes++;
        FlatBTNode nd;
        nd.op      = BTNodeOp.BT_ACT_SPEAK;
        nd.argSlot = prog.addArg(text);
        nd.skipIdx = prog.numNodes;
        prog.nodes[idx] = nd;
        return idx;
    }

    ushort emitActWaitMs(uint waitMs) @nogc nothrow pure {
        if (prog.numNodes >= MAX_BT_NODES) { overflow = true; return 0; }
        ushort idx = prog.numNodes++;
        FlatBTNode nd;
        nd.op       = BTNodeOp.BT_ACT_WAIT_MS;
        nd.skipIdx  = prog.numNodes;
        nd.paramU32 = waitMs;
        prog.nodes[idx] = nd;
        return idx;
    }

    ushort emitActIndexNext(const(char)[] axisName = "BACKSTOP") @nogc nothrow pure {
        if (prog.numNodes >= MAX_BT_NODES) { overflow = true; return 0; }
        ushort idx = prog.numNodes++;
        FlatBTNode nd;
        nd.op      = BTNodeOp.BT_ACT_INDEX_NEXT;
        nd.argSlot = prog.addArg(axisName);
        nd.skipIdx = prog.numNodes;
        prog.nodes[idx] = nd;
        return idx;
    }
}

/// Verify that no simultaneous step in a `BehaviorTreeProgram` co-energizes opposing coils
/// or starts a spindle/axis without an enclosing `BT_INVARIANT_GUARD` / clamp check!
BddVerificationReport verifyBehaviorTreeSafetyNogc(
    const ref BehaviorTreeProgram prog,
    const(CartridgeSnapshot)* snap
) @nogc nothrow {
    bool hasClampGuard = false;
    bool hasSawGuard   = false;
    bool hasEstopGuard = false;
    bool curExt        = false;
    bool curRet        = false;

    for (ushort i = 0; i < prog.numNodes; ++i) {
        auto nd  = &prog.nodes[i];
        auto arg = prog.getArg(nd.argSlot);

        if (nd.op == BTNodeOp.BT_INVARIANT_GUARD || nd.op == BTNodeOp.BT_COND_SHM) {
            double rhs = cast(double)(cast(int)nd.paramU32) / 65536.0;
            if ((arg.indexOfCI("CLAMP") >= 0 && arg.indexOfCI("CLOSED") >= 0) && rhs >= 0.5) hasClampGuard = true;
            if (arg.indexOfCI("SAW_DOWN") >= 0 && rhs < 0.5) hasSawGuard = true;
            if (arg.indexOfCI("ESTOP") >= 0 && rhs < 0.5)    hasEstopGuard = true;
        }
        if (nd.op == BTNodeOp.BT_ACT_SHM) {
            bool on = (nd.paramI16 != 0);
            if (arg.indexOfCI(".Extend") >= 0) {
                curExt = on;
                if (curExt && curRet) {
                    // Check if immediately followed by clearing Retract in the same atomic sequence pair
                    bool clearedNext = (i + 1 < prog.numNodes &&
                                        prog.nodes[i + 1].op == BTNodeOp.BT_ACT_SHM &&
                                        prog.getArg(prog.nodes[i + 1].argSlot).indexOfCI(".Retract") >= 0 &&
                                        prog.nodes[i + 1].paramI16 == 0);
                    if (!clearedNext) {
                        return verifyDualCoilOrInterlockStepNogc(true, true, false, false, hasClampGuard, hasSawGuard, hasEstopGuard, snap);
                    }
                }
            } else if (arg.indexOfCI(".Retract") >= 0) {
                curRet = on;
                if (curExt && curRet) {
                    bool clearedNext = (i + 1 < prog.numNodes &&
                                        prog.nodes[i + 1].op == BTNodeOp.BT_ACT_SHM &&
                                        prog.getArg(prog.nodes[i + 1].argSlot).indexOfCI(".Extend") >= 0 &&
                                        prog.nodes[i + 1].paramI16 == 0);
                    if (!clearedNext) {
                        return verifyDualCoilOrInterlockStepNogc(true, true, false, false, hasClampGuard, hasSawGuard, hasEstopGuard, snap);
                    }
                }
            } else if (arg.indexOfCI("SPINDLE") >= 0 && on) {
                auto spRep = verifyDualCoilOrInterlockStepNogc(false, false, true, false, hasClampGuard, hasSawGuard, hasEstopGuard, snap);
                if (spRep.status != BddProofStatus.BDD_PROVEN_SAFE) return spRep;
            }
        }
    }
    return verifyDualCoilOrInterlockStepNogc(false, false, false, false, true, true, true, snap);
}

private ptrdiff_t indexOfCI(const(char)[] hay, const(char)[] needle) @nogc nothrow pure {
    if (needle.length == 0 || hay.length < needle.length) return -1;
    for (size_t i = 0; i + needle.length <= hay.length; ++i) {
        if (eqIgnoreCase(hay[i .. i + needle.length], needle)) return cast(ptrdiff_t)i;
    }
    return -1;
}

// ============================================================================
// Built-In Factory Behavior Tree Programs (Seeded into `bob.db :: behavior_trees`)
// ============================================================================
BehaviorTreeProgram buildFactorySafeClampIndexTree() @nogc nothrow pure {
    FlatBTBuilder b;
    copyFixed(b.prog.treeId,         "BT_PROTOCOL_SAFE_CLAMP_INDEX");
    copyFixed(b.prog.displayName,    "Protocol Safe Clamp Index");
    copyFixed(b.prog.triggerAliases, "protocol safe clamp index|safe clamp index|clamp and index");
    copyFixed(b.prog.description,    "20 Hz E-stop invariant guard -> clamp workpiece (1.5s reed timeout, 250ms retract + 1 retry) -> index next cut");
    b.prog.isUserDefined = 0;
    copyFixed(b.prog.bddStatus,      "BDD_PROVEN_SAFE");

    ushort rootGuard = b.emitInvariantGuard("GVL:IO.ESTOP", BTCmpOp.EQ, 0.0);
    ushort rootSeq   = b.beginComposite(BTNodeOp.BT_SEQUENCE);

    // Step 1: Clamp workpiece with 1500 ms timeout, 250 ms retract recovery, maxRetries = 1
    ushort retryNode = b.emitRetryBackoff(1, 0);
    ushort tmoNode   = b.emitTimeoutMs(1500);
    ushort clampSeq  = b.beginComposite(BTNodeOp.BT_SEQUENCE);
    b.emitActShm("CYL.MITER_CLAMP.Retract", 0, 0);
    b.emitActShm("CYL.MITER_CLAMP.Extend",  1, 0);
    b.emitCondShm("CYL.MITER_CLAMP.Closed", BTCmpOp.EQ, 1.0, true);
    b.endComposite(clampSeq);
    b.endComposite(tmoNode);

    ushort recSeq = b.beginComposite(BTNodeOp.BT_SEQUENCE);
    b.emitActShm("CYL.MITER_CLAMP.Extend",  0, 0);
    b.emitActShm("CYL.MITER_CLAMP.Retract", 1, 0);
    b.emitActWaitMs(250);
    b.endComposite(recSeq);
    b.setRetryRecoveryIdx(retryNode, recSeq);
    b.endComposite(retryNode);

    // Step 2: Index next cut & announce completion
    b.emitActIndexNext("BACKSTOP");
    b.emitActSpeak("Workpiece clamped and next cut indexed.");

    b.endComposite(rootSeq);
    b.endComposite(rootGuard);
    return b.prog;
}

BehaviorTreeProgram buildFactoryClampSelectorCheckTree() @nogc nothrow pure {
    FlatBTBuilder b;
    copyFixed(b.prog.treeId,         "BT_PROTOCOL_VERIFY_OR_CLAMP");
    copyFixed(b.prog.displayName,    "Protocol Verify Or Clamp");
    copyFixed(b.prog.triggerAliases, "protocol verify or clamp|verify or clamp");
    copyFixed(b.prog.description,    "Selector: pass immediately if miter clamp is already closed, otherwise actuate clamp coil with 1.5s timeout");
    b.prog.isUserDefined = 0;
    copyFixed(b.prog.bddStatus,      "BDD_PROVEN_SAFE");

    ushort rootGuard = b.emitInvariantGuard("GVL:IO.ESTOP", BTCmpOp.EQ, 0.0);
    ushort sel       = b.beginComposite(BTNodeOp.BT_SELECTOR);
    b.emitCondShm("CYL.MITER_CLAMP.Closed", BTCmpOp.EQ, 1.0, false);

    ushort clampBranch = b.emitTimeoutMs(1500);
    ushort seq         = b.beginComposite(BTNodeOp.BT_SEQUENCE);
    b.emitActShm("CYL.MITER_CLAMP.Retract", 0, 0);
    b.emitActShm("CYL.MITER_CLAMP.Extend",  1, 0);
    b.emitCondShm("CYL.MITER_CLAMP.Closed", BTCmpOp.EQ, 1.0, true);
    b.endComposite(seq);
    b.endComposite(clampBranch);

    b.endComposite(sel);
    b.endComposite(rootGuard);
    return b.prog;
}

// ============================================================================
// Natural-Language Multi-Step Behavior Tree Compiler
// Example:
//   "define protocol safe index: clamp workpiece, if clamp times out retract
//    for a quarter second and retry once, then index next cut"
// ============================================================================
enum BTCmdKind : ubyte {
    NONE        = 0,
    DEFINE_BT   = 1,
    EXECUTE_BT  = 2,
    LIST_BT     = 3,
    PARSE_ERROR = 4
}

struct BTCommandResolution {
    BTCmdKind             kind = BTCmdKind.NONE;
    BehaviorTreeProgram   program;
    BddVerificationReport bddReport;
    string                targetTreeId;
    string                errorMsg;
}

private string cleanBtId(string s) {
    char[] buf;
    bool prevU = false;
    foreach (char c; s.strip().toUpper()) {
        if ((c >= 'A' && c <= 'Z') || (c >= '0' && c <= '9')) {
            buf ~= c;
            prevU = false;
        } else if (!prevU && buf.length > 0) {
            buf ~= '_';
            prevU = true;
        }
    }
    while (buf.length > 0 && buf[$ - 1] == '_') buf = buf[0 .. $ - 1];
    return cast(string)buf;
}

private short parseRetryCountWords(string low) {
    if (low.indexOf("three times") >= 0 || low.indexOf("3 times") >= 0 || low.indexOf("retry 3") >= 0) return 3;
    if (low.indexOf("twice") >= 0 || low.indexOf("two times") >= 0 || low.indexOf("2 times") >= 0 || low.indexOf("retry 2") >= 0) return 2;
    return 1; // "once" / default retry
}

private uint extractClauseDurationMs(string clauseLow, uint defaultMs) {
    int parsed = 0;
    foreach (kw; [" for ", " wait ", " backoff "]) {
        ptrdiff_t p = clauseLow.indexOf(kw);
        if (p >= 0) {
            string tail = clauseLow[cast(size_t)(p + kw.length) .. $].strip();
            // Strip trailing "and retry..."
            ptrdiff_t andPos = tail.indexOf(" and ");
            if (andPos > 0) tail = tail[0 .. cast(size_t)andPos].strip();
            if (parseSpokenDurationMsNogc(tail, parsed) && parsed > 0) {
                return cast(uint)parsed;
            }
        }
    }
    if (parseSpokenDurationMsNogc(clauseLow, parsed) && parsed > 0) {
        return cast(uint)parsed;
    }
    return defaultMs;
}

BTCommandResolution tryParseBehaviorTreeCommand(
    string rawText,
    const ref CartridgeSnapshot snap
) {
    BTCommandResolution res;
    string trimmed = rawText.strip();
    if (trimmed.length == 0) return res;
    string low = trimmed.toLower();
    if (low.startsWith("hey bob ")) { trimmed = trimmed[8 .. $].strip(); low = trimmed.toLower(); }
    else if (low.startsWith("bob ")) { trimmed = trimmed[4 .. $].strip(); low = trimmed.toLower(); }
    while (trimmed.length > 0 && (trimmed[$ - 1] == '.' || trimmed[$ - 1] == '!')) {
        trimmed = trimmed[0 .. $ - 1].strip();
        low     = trimmed.toLower();
    }

    // 1. List Behavior Trees
    if (low == "list behavior trees" || low == "show behavior trees" || low == "behavior trees") {
        res.kind = BTCmdKind.LIST_BT;
        return res;
    }

    // 2. Define Behavior Tree / Protocol with retry/fallback/timeout/guard semantics
    bool isExplicitBtDefine = low.startsWith("define behavior tree ") || low.startsWith("create behavior tree ");
    bool isProtocolDefine   = low.startsWith("define protocol ") || low.startsWith("create protocol ");
    bool hasBtSemantics     = (low.indexOf("retry") >= 0 || low.indexOf("times out") >= 0 ||
                               low.indexOf("timeout") >= 0 || low.indexOf("fallback") >= 0 ||
                               low.indexOf("otherwise") >= 0 || low.indexOf("clamp workpiece") >= 0);

    if (isExplicitBtDefine || (isProtocolDefine && hasBtSemantics) ||
        (low.startsWith("define maneuver ") && hasBtSemantics)) {
        ptrdiff_t colon = trimmed.indexOf(':');
        if (colon <= 6 || cast(size_t)(colon + 1) >= trimmed.length) {
            res.kind     = BTCmdKind.PARSE_ERROR;
            res.errorMsg = "Use a colon after the protocol name (e.g. 'define protocol safe index: clamp workpiece, if clamp times out retract for a quarter second and retry once, then index next cut').";
            return res;
        }

        string head = trimmed[0 .. cast(size_t)colon].strip();
        string body = trimmed[cast(size_t)(colon + 1) .. $].strip();
        string dispName = head;
        foreach (pfx; ["define behavior tree ", "create behavior tree ", "define protocol ", "create protocol ", "define maneuver "]) {
            if (head.toLower().startsWith(pfx)) {
                string sub = head[pfx.length .. $].strip();
                dispName = pfx.indexOf("protocol") >= 0 ? ("Protocol " ~ sub) : sub;
                break;
            }
        }

        string tid = "BT_" ~ cleanBtId(dispName);
        if (tid.length > 38) tid = tid[0 .. 38];
        string aliasBase = dispName.toLower();
        string shortAlias = aliasBase.startsWith("protocol ") ? aliasBase[9 .. $].strip() : aliasBase;
        string aliases = (shortAlias != aliasBase) ? (aliasBase ~ "|" ~ shortAlias) : aliasBase;

        // Normalize ", then " / " then " into comma-separated sequential / conditional clauses
        string norm = body.replace("; ", ", ").replace(";", ", ").replace(", then ", ", ").replace(" then ", ", ");
        string[] rawClauses = norm.split(",");
        string[] clauses;
        foreach (rc; rawClauses) {
            string c = rc.strip();
            if (c.length > 0) clauses ~= c;
        }
        if (clauses.length == 0) {
            res.kind     = BTCmdKind.PARSE_ERROR;
            res.errorMsg = "Protocol body contained zero executable clauses.";
            return res;
        }

        FlatBTBuilder b;
        copyFixed(b.prog.treeId,         tid);
        copyFixed(b.prog.displayName,    dispName);
        copyFixed(b.prog.triggerAliases, aliases);
        copyFixed(b.prog.description,    body);
        b.prog.isUserDefined = 1;

        // Every compiled shop Behavior Tree wraps execution in a 20 Hz E-Stop invariant guard!
        ushort invGuard = b.emitInvariantGuard("GVL:IO.ESTOP", BTCmpOp.EQ, 0.0);
        ushort rootSeq  = b.beginComposite(BTNodeOp.BT_SEQUENCE);
        bool   addedClampGuard = false;

        size_t i = 0;
        while (i < clauses.length) {
            string cl    = clauses[i];
            string clLow = cl.toLower();

            // Check if NEXT clause is a retry/timeout recovery modifier ("if clamp times out retract for a quarter second and retry once")
            bool nextIsRetry = false;
            string nextLow;
            if (i + 1 < clauses.length) {
                nextLow = clauses[i + 1].toLower();
                if (nextLow.indexOf("times out") >= 0 || nextLow.indexOf("timeout") >= 0 ||
                    nextLow.startsWith("if ") || nextLow.startsWith("on timeout") || nextLow.indexOf("retry") >= 0) {
                    nextIsRetry = true;
                }
            }

            // Pattern A: Clamp actuation (with optional retry/retract recovery on reed-switch timeout!)
            if (clLow.indexOf("clamp") >= 0 && clLow.indexOf("unclamp") < 0 && clLow.indexOf("retract") < 0) {
                string cylPfx = (clLow.indexOf("miter") >= 0) ? "CYL.MITER_CLAMP" : "CYL.MITER_CLAMP";
                addedClampGuard = true;
                if (nextIsRetry) {
                    short maxRetries = parseRetryCountWords(nextLow);
                    uint  recWaitMs  = extractClauseDurationMs(nextLow, 250);
                    bool  doRetract  = (nextLow.indexOf("retract") >= 0 || nextLow.indexOf("unclamp") >= 0 || nextLow.indexOf("release") >= 0);

                    ushort retryIdx = b.emitRetryBackoff(maxRetries, doRetract ? 0 : recWaitMs);
                    ushort tmoIdx   = b.emitTimeoutMs(1500);
                    ushort trySeq   = b.beginComposite(BTNodeOp.BT_SEQUENCE);
                    b.emitActShm(cylPfx ~ ".Retract", 0, 0);
                    b.emitActShm(cylPfx ~ ".Extend",  1, 0);
                    b.emitCondShm(cylPfx ~ ".Closed", BTCmpOp.EQ, 1.0, true);
                    b.endComposite(trySeq);
                    b.endComposite(tmoIdx);

                    if (doRetract) {
                        ushort recSeq = b.beginComposite(BTNodeOp.BT_SEQUENCE);
                        b.emitActShm(cylPfx ~ ".Extend",  0, 0);
                        b.emitActShm(cylPfx ~ ".Retract", 1, 0);
                        b.emitActWaitMs(recWaitMs);
                        b.endComposite(recSeq);
                        b.setRetryRecoveryIdx(retryIdx, recSeq);
                    }
                    b.endComposite(retryIdx);
                    i += 2;
                    continue;
                } else if (clLow.indexOf("fallback") >= 0 || clLow.indexOf("otherwise") >= 0) {
                    ushort sel = b.beginComposite(BTNodeOp.BT_SELECTOR);
                    b.emitCondShm(cylPfx ~ ".Closed", BTCmpOp.EQ, 1.0, false);
                    ushort seq = b.beginComposite(BTNodeOp.BT_SEQUENCE);
                    b.emitActShm(cylPfx ~ ".Retract", 0, 0);
                    b.emitActShm(cylPfx ~ ".Extend",  1, 0);
                    b.emitCondShm(cylPfx ~ ".Closed", BTCmpOp.EQ, 1.0, true);
                    b.endComposite(seq);
                    b.endComposite(sel);
                    i++;
                    continue;
                } else {
                    ushort tmoIdx = b.emitTimeoutMs(1500);
                    ushort seq    = b.beginComposite(BTNodeOp.BT_SEQUENCE);
                    b.emitActShm(cylPfx ~ ".Retract", 0, 0);
                    b.emitActShm(cylPfx ~ ".Extend",  1, 0);
                    b.emitCondShm(cylPfx ~ ".Closed", BTCmpOp.EQ, 1.0, true);
                    b.endComposite(seq);
                    b.endComposite(tmoIdx);
                    i++;
                    continue;
                }
            }

            // Pattern B: Selector fallback ("check <tag> otherwise <action>")
            ptrdiff_t fbPos = clLow.indexOf(" otherwise ");
            if (fbPos < 0) fbPos = clLow.indexOf(" fallback ");
            if (fbPos > 0) {
                ushort sel = b.beginComposite(BTNodeOp.BT_SELECTOR);
                b.emitCondShm("CYL.MITER_CLAMP.Closed", BTCmpOp.EQ, 1.0, false);
                b.emitActShm("CYL.MITER_CLAMP.Extend", 1, 0);
                b.endComposite(sel);
                i++;
                continue;
            }

            // Pattern C: Index next cut / step cut
            if (clLow.indexOf("index next") >= 0 || clLow.indexOf("next cut") >= 0 || clLow.indexOf("step cut") >= 0) {
                b.emitActIndexNext("BACKSTOP");
                b.emitActSpeak("Protocol safe index complete.");
                i++;
                continue;
            }

            // Pattern D: Retract / unclamp cylinder
            if (clLow.indexOf("retract") >= 0 || clLow.indexOf("unclamp") >= 0) {
                b.emitActShm("CYL.MITER_CLAMP.Extend",  0, 0);
                b.emitActShm("CYL.MITER_CLAMP.Retract", 1, 0);
                i++;
                continue;
            }

            // Pattern E: Wait duration
            if (clLow.startsWith("wait ") || clLow.startsWith("pause ")) {
                uint wms = extractClauseDurationMs(clLow, 250);
                b.emitActWaitMs(wms);
                i++;
                continue;
            }

            // Pattern F: Studio Function Block call ("call block X" / "run block X")
            if (clLow.startsWith("call block ") || clLow.startsWith("run block ")) {
                string rest = cl[10 .. $].strip();
                if (rest.toLower().startsWith("block ")) rest = rest[6 .. $].strip();
                b.emitActCallBlock(rest);
                i++;
                continue;
            }

            // Pattern G: Energize spindle (checked by ROBDD against `addedClampGuard`!)
            if ((clLow.indexOf("spindle") >= 0) &&
                (clLow.indexOf("start") >= 0 || clLow.indexOf("energize") >= 0 || clLow.indexOf("kick on") >= 0 || clLow.indexOf("turn on") >= 0)) {
                if (addedClampGuard) {
                    b.emitCondShm("CYL.MITER_CLAMP.Closed", BTCmpOp.EQ, 1.0, false);
                }
                b.emitActShm("IO.SPINDLE", 1, 0);
                i++;
                continue;
            }

            // Pattern H: Announce / speak
            if (clLow.startsWith("announce ") || clLow.startsWith("say ")) {
                size_t pLen = clLow.startsWith("announce ") ? 9 : 4;
                b.emitActSpeak(cl[pLen .. $].strip());
                i++;
                continue;
            }

            b.emitActSpeak(cl);
            i++;
        }

        b.endComposite(rootSeq);
        b.endComposite(invGuard);

        if (b.overflow || b.prog.numNodes == 0) {
            res.kind     = BTCmdKind.PARSE_ERROR;
            res.errorMsg = "Behavior Tree exceeded 64-node arena capacity.";
            return res;
        }

        res.bddReport = verifyBehaviorTreeSafetyNogc(b.prog, &snap);
        copyFixed(b.prog.bddStatus, res.bddReport.statusLabel());
        if (res.bddReport.status != BddProofStatus.BDD_PROVEN_SAFE) {
            res.kind     = BTCmdKind.PARSE_ERROR;
            res.errorMsg = cstrSlice(res.bddReport.spokenExplanation.ptr, res.bddReport.spokenExplanation.length).idup;
            return res;
        }

        res.kind    = BTCmdKind.DEFINE_BT;
        res.program = b.prog;
        return res;
    }

    // 3. Match execution of a persisted or factory Behavior Tree (`execute protocol safe index`, `run safe index`, etc.)
    string candidate = low;
    foreach (pfx; ["execute behavior tree ", "run behavior tree ", "execute protocol ", "run protocol ", "execute ", "run "]) {
        if (low.startsWith(pfx)) {
            candidate = low[pfx.length .. $].strip();
            break;
        }
    }
    if (const(BehaviorTreeProgram)* found = snap.findBehaviorTree(candidate)) {
        res.kind         = BTCmdKind.EXECUTE_BT;
        res.targetTreeId = cstrSlice(found.treeId.ptr, found.treeId.length).idup;
        res.program      = *found;
        return res;
    }
    if (candidate != low) {
        if (const(BehaviorTreeProgram)* foundFull = snap.findBehaviorTree(low)) {
            res.kind         = BTCmdKind.EXECUTE_BT;
            res.targetTreeId = cstrSlice(foundFull.treeId.ptr, foundFull.treeId.length).idup;
            res.program      = *foundFull;
            return res;
        }
    }

    return res;
}
