module bob.bdd_verify;

// ============================================================================
// Mech-Bob v0.6.0 — Deliverable 1: @nogc ROBDD Formal Safety Verifier,
// Plain-English Counterexample Walker & Automatic Minimal Guard Synthesizer
//
// Implements Bryant (1986) / Brace-Rudell-Bryant (1990) canonical Reduced
// Ordered Binary Decision Diagrams inside a fixed, zero-GC value arena:
//   - Fixed `BddNode[2048]` arena + open-addressed `ushort[4096]` unique table
//   - Direct-mapped `IteCacheEntry[2048]` memo table for `ite(f, g, h)`
//   - Up to 32 ordered boolean propositions (`BDD_ZERO = 0`, `BDD_ONE = 1`)
//   - Sub-250 microsecond formal safety proof against `bob.db :: safety_contracts`
//   - Shortest-path counterexample extraction -> plain-English Piper TTS speech
//   - Automatic minimal missing-guard synthesis verified to collapse hazard
//     intersection to `BDD_ZERO` before staging 5s Say-Go confirmation.
// ============================================================================

import core.stdc.stdio : snprintf;
import core.stdc.math : fabs;
import core.time : MonoTime;

import bob.abi : copyFixed, cstrSlice, eqIgnoreCase;
import bob.cartridge_db : CartridgeSnapshot, SafetyContractRecord;

enum ushort BDD_ZERO    = 0;
enum ushort BDD_ONE     = 1;
enum ushort BDD_INVALID = 0xFFFF;

enum ubyte  MAX_BDD_VARS       = 32;
enum size_t MAX_BDD_NODES      = 2048;
enum size_t BDD_UNIQUE_BUCKETS = 4096; // Power of two (load factor <= 0.5)
enum size_t BDD_ITE_CACHE_SIZE = 2048; // Power of two

// Canonical pre-registered proposition indices (deterministic variable ordering)
enum ubyte VAR_ESTOP_ACTIVE = 0;
enum ubyte VAR_SAW_DOWN     = 1;
enum ubyte VAR_CLAMP_CLOSED = 2;
enum ubyte VAR_GUARD_OPEN   = 3;
enum ubyte VAR_AIR_LOW      = 4;
enum ubyte VAR_EXTEND_SOL   = 5;
enum ubyte VAR_RETRACT_SOL  = 6;
enum ubyte VAR_SPINDLE_RUN  = 7;
enum ubyte VAR_AXIS_MOVE    = 8;

enum BddProofStatus : ubyte {
    BDD_PROVEN_SAFE        = 0,
    BDD_UNSAFE_GUARD_READY = 1,
    BDD_UNSAFE_BLOCKED     = 2,
    BDD_ARENA_OVERFLOW     = 3
}

struct BddNode {
    ubyte  varIdx = 0xFF; // 0..31 for internal nodes, 0xFF for terminals
    ubyte  pad    = 0;
    ushort lo     = 0;
    ushort hi     = 0;
}

static assert(BddNode.sizeof <= 8);

struct IteCacheEntry {
    ulong  key   = 0;
    ushort res   = 0;
    bool   valid = false;
}

struct BddVarMeta {
    bool     inUse = false;
    bool     isControlledActuator = false;
    bool     defaultSafeVal = false;
    char[32] name = 0;
    char[64] gvlTag = 0;
    char[48] spokenWhenZero = 0;
    char[48] spokenWhenOne  = 0;
}

struct BddLiteral {
    ubyte varIdx = 0xFF;
    bool  value  = false;
}

struct SynthesizedGuardClause {
    bool     valid = false;
    ubyte    varIdx = 0xFF;
    bool     requiredBool = true;
    char[64] lhsSource = 0;
    char[8]  cmpOp     = 0;
    double   rhsVal    = 1.0;
    char[48] spokenGuard = 0;
}

struct BddVerificationReport {
    BddProofStatus            status = BddProofStatus.BDD_PROVEN_SAFE;
    ushort                    transitionRoot = BDD_ZERO;
    ushort                    hazardRoot     = BDD_ZERO;
    ushort                    intersectRoot  = BDD_ZERO;
    ushort                    guardedIntersectRoot = BDD_ZERO;
    uint                      proofNodes     = 0;
    double                    proofUs        = 0.0;
    char[48]                  violatedContractId = 0;
    BddLiteral[MAX_BDD_VARS]  counterexample;
    size_t                    numCounterexampleLits = 0;
    SynthesizedGuardClause[2] guards;
    size_t                    numGuards = 0;
    char[200]                 spokenExplanation = 0;
    char[220]                 spokenPrompt      = 0;
    char[320]                 displaySummary    = 0;

    string statusLabel() const @nogc nothrow pure {
        final switch (status) {
            case BddProofStatus.BDD_PROVEN_SAFE:        return "BDD_PROVEN_SAFE";
            case BddProofStatus.BDD_UNSAFE_GUARD_READY: return "BDD_UNSAFE_GUARD_READY";
            case BddProofStatus.BDD_UNSAFE_BLOCKED:     return "BDD_UNSAFE_BLOCKED";
            case BddProofStatus.BDD_ARENA_OVERFLOW:     return "BDD_ARENA_OVERFLOW";
        }
    }
}

struct EcaRuleBddInput {
    char[24] actionKind = 0;
    char[64] actionTarget = 0;
    char[64] actionVal = 0;
    char[64] lhs1 = 0;
    char[12] op1  = 0;
    double   rhs1 = 0.0;
    char[8]  joinOp = 0;
    char[64] lhs2 = 0;
    char[12] op2  = 0;
    double   rhs2 = 0.0;
    char[64] guardLhs1 = 0;
    char[12] guardOp1  = 0;
    double   guardRhs1 = 0.0;
    char[64] guardLhs2 = 0;
    char[12] guardOp2  = 0;
    double   guardRhs2 = 0.0;
}

// ============================================================================
// @nogc Static Arena Reduced Ordered Binary Decision Diagram Engine
// ============================================================================
struct RobddArena {
    BddNode[MAX_BDD_NODES]          nodes;
    ushort[BDD_UNIQUE_BUCKETS]      uniqueTable;
    IteCacheEntry[BDD_ITE_CACHE_SIZE] iteCache;
    BddVarMeta[MAX_BDD_VARS]        vars;
    ushort                          nodeCount = 0;
    ubyte                           numVars   = 0;
    bool                            overflow  = false;

    void reset() @nogc nothrow pure {
        for (size_t i = 0; i < BDD_UNIQUE_BUCKETS; ++i) {
            uniqueTable[i] = BDD_INVALID;
        }
        for (size_t i = 0; i < BDD_ITE_CACHE_SIZE; ++i) {
            iteCache[i] = IteCacheEntry.init;
        }
        for (size_t i = 0; i < MAX_BDD_VARS; ++i) {
            vars[i] = BddVarMeta.init;
        }
        nodes[BDD_ZERO] = BddNode(0xFF, 0, BDD_ZERO, BDD_ZERO);
        nodes[BDD_ONE]  = BddNode(0xFF, 0, BDD_ONE,  BDD_ONE);
        nodeCount = 2;
        numVars   = 0;
        overflow  = false;

        // Seed canonical 9 industrial propositions in deterministic order
        registerStandardVar(VAR_ESTOP_ACTIVE, "estop_active", "GVL:IO.ESTOP",
            "emergency stop clear", "emergency stop is active", false, false);
        registerStandardVar(VAR_SAW_DOWN, "saw_down", "GVL:IO.SAW_DOWN",
            "saw head clear", "saw head is down", false, false);
        registerStandardVar(VAR_CLAMP_CLOSED, "clamp_closed", "GVL:CYL.MITER_CLAMP.Closed",
            "miter clamp is open", "miter clamp closed", false, true);
        registerStandardVar(VAR_GUARD_OPEN, "guard_open", "GVL:IO.GUARD_OPEN",
            "safety guard closed", "safety guard is open", false, false);
        registerStandardVar(VAR_AIR_LOW, "air_low", "GVL:IO.AIR_PRESSURE",
            "shop air nominal", "shop air is low", false, false);
        registerStandardVar(VAR_EXTEND_SOL, "extend_sol", "GVL:CYL.MITER_CLAMP.Extend",
            "extend coil off", "extend coil energized", true, false);
        registerStandardVar(VAR_RETRACT_SOL, "retract_sol", "GVL:CYL.MITER_CLAMP.Retract",
            "retract coil off", "retract coil energized", true, false);
        registerStandardVar(VAR_SPINDLE_RUN, "spindle_run", "GVL:IO.SPINDLE",
            "spindle off", "spindle energized", true, false);
        registerStandardVar(VAR_AXIS_MOVE, "axis_move", "GVL:AXIS.BACKSTOP.Move",
            "axis motion inhibited", "axis motion commanded", true, false);
    }

    private void registerStandardVar(
        ubyte idx,
        const(char)[] name,
        const(char)[] tag,
        const(char)[] spkZero,
        const(char)[] spkOne,
        bool isActuator,
        bool safeVal
    ) @nogc nothrow pure {
        if (idx >= MAX_BDD_VARS) return;
        vars[idx].inUse                = true;
        vars[idx].isControlledActuator = isActuator;
        vars[idx].defaultSafeVal       = safeVal;
        copyFixed(vars[idx].name,           name);
        copyFixed(vars[idx].gvlTag,         tag);
        copyFixed(vars[idx].spokenWhenZero, spkZero);
        copyFixed(vars[idx].spokenWhenOne,  spkOne);
        if (idx + 1 > numVars) numVars = cast(ubyte)(idx + 1);
    }

    private static bool looksLikeActuatorVarNogc(const(char)[] rawName) @nogc nothrow pure {
        return containsAsciiCI(rawName, "PUMP") ||
               containsAsciiCI(rawName, "MOTOR") ||
               containsAsciiCI(rawName, "SOL") ||
               containsAsciiCI(rawName, "VALVE") ||
               containsAsciiCI(rawName, "COIL") ||
               containsAsciiCI(rawName, "COOLANT") ||
               containsAsciiCI(rawName, "_LAMP") ||
               containsAsciiCI(rawName, ".LAMP") ||
               (rawName.length > 3 && eqIgnoreCase(rawName[0 .. 3], "DO."));
    }

    ubyte findOrRegisterVar(
        const(char)[] rawName,
        const(char)[] gvlTagHint = "",
        bool isActuator = false
    ) @nogc nothrow pure {
        if (rawName.length == 0) return 0xFF;
        bool actFlag = isActuator || looksLikeActuatorVarNogc(rawName);
        for (ubyte i = 0; i < numVars; ++i) {
            if (!vars[i].inUse) continue;
            auto nm = cstrSlice(vars[i].name.ptr, vars[i].name.length);
            if (eqIgnoreCase(nm, rawName)) {
                // Never overwrite canonical sensor/actuator classification on standard vars 0..8
                if (i >= 9 && actFlag) vars[i].isControlledActuator = true;
                return i;
            }
        }
        if (numVars >= MAX_BDD_VARS) {
            overflow = true;
            return 0xFF;
        }
        ubyte idx = numVars++;
        vars[idx].inUse                = true;
        vars[idx].isControlledActuator = actFlag;
        vars[idx].defaultSafeVal       = false;
        copyFixed(vars[idx].name, rawName);
        if (gvlTagHint.length > 0) {
            copyFixed(vars[idx].gvlTag, gvlTagHint);
        } else {
            copyFixed(vars[idx].gvlTag, rawName);
        }
        copyFixed(vars[idx].spokenWhenZero, rawName);
        copyFixed(vars[idx].spokenWhenOne,  rawName);
        return idx;
    }

    /// Bryant's canonical node constructor: enforces Elimination + Unique-Table Merging
    ushort mkNode(ubyte varIdx, ushort lo, ushort hi) @nogc nothrow pure {
        if (lo == BDD_INVALID || hi == BDD_INVALID || varIdx >= MAX_BDD_VARS) {
            overflow = true;
            return BDD_INVALID;
        }
        // Reduction Rule 1: Redundant decision elimination
        if (lo == hi) return lo;

        // Reduction Rule 2: Subgraph isomorphism sharing via open-addressed unique table
        uint h = (cast(uint)varIdx * 2654435761u) ^
                 (cast(uint)lo     * 40503u)      ^
                 (cast(uint)hi     * 65537u);
        size_t mask = BDD_UNIQUE_BUCKETS - 1;
        for (size_t probe = 0; probe < BDD_UNIQUE_BUCKETS; ++probe) {
            size_t slot = (cast(size_t)h + probe) & mask;
            ushort cur  = uniqueTable[slot];
            if (cur == BDD_INVALID) {
                if (nodeCount >= MAX_BDD_NODES) {
                    overflow = true;
                    return BDD_INVALID;
                }
                ushort id = nodeCount++;
                nodes[id]         = BddNode(varIdx, 0, lo, hi);
                uniqueTable[slot] = id;
                return id;
            }
            if (nodes[cur].varIdx == varIdx && nodes[cur].lo == lo && nodes[cur].hi == hi) {
                return cur;
            }
        }
        overflow = true;
        return BDD_INVALID;
    }

    ushort bddVar(ubyte varIdx) @nogc nothrow pure {
        return mkNode(varIdx, BDD_ZERO, BDD_ONE);
    }

    ushort bddLit(ubyte varIdx, bool positive) @nogc nothrow pure {
        return positive ? mkNode(varIdx, BDD_ZERO, BDD_ONE)
                        : mkNode(varIdx, BDD_ONE,  BDD_ZERO);
    }

    /// Canonical If-Then-Else operator (`f ? g : h`).
    /// Strictly bounded recursion depth <= MAX_BDD_VARS (32) because topVar strictly increases.
    ushort ite(ushort f, ushort g, ushort h) @nogc nothrow pure {
        if (f == BDD_INVALID || g == BDD_INVALID || h == BDD_INVALID) {
            overflow = true;
            return BDD_INVALID;
        }
        // Terminal base cases
        if (f == BDD_ONE)  return g;
        if (f == BDD_ZERO) return h;
        if (g == h)        return g;
        if (g == BDD_ONE && h == BDD_ZERO) return f;

        // Direct-mapped memo cache lookup
        ulong key = (cast(ulong)f << 32) | (cast(ulong)g << 16) | cast(ulong)h;
        size_t cSlot = cast(size_t)(((key * 11400714819323198485UL) >> 53) & (BDD_ITE_CACHE_SIZE - 1));
        if (iteCache[cSlot].valid && iteCache[cSlot].key == key) {
            return iteCache[cSlot].res;
        }

        // Top variable selection (terminals carry varIdx = 0xFF)
        ubyte topVar = nodes[f].varIdx;
        if (nodes[g].varIdx < topVar) topVar = nodes[g].varIdx;
        if (nodes[h].varIdx < topVar) topVar = nodes[h].varIdx;
        if (topVar >= MAX_BDD_VARS) {
            overflow = true;
            return BDD_INVALID;
        }

        // Shannon cofactors on `topVar`
        ushort fLo = (nodes[f].varIdx == topVar) ? nodes[f].lo : f;
        ushort fHi = (nodes[f].varIdx == topVar) ? nodes[f].hi : f;
        ushort gLo = (nodes[g].varIdx == topVar) ? nodes[g].lo : g;
        ushort gHi = (nodes[g].varIdx == topVar) ? nodes[g].hi : g;
        ushort hLo = (nodes[h].varIdx == topVar) ? nodes[h].lo : h;
        ushort hHi = (nodes[h].varIdx == topVar) ? nodes[h].hi : h;

        ushort rLo = ite(fLo, gLo, hLo);
        ushort rHi = ite(fHi, gHi, hHi);
        ushort res = mkNode(topVar, rLo, rHi);
        if (res != BDD_INVALID) {
            iteCache[cSlot] = IteCacheEntry(key, res, true);
        }
        return res;
    }

    ushort bddNot(ushort f) @nogc nothrow pure {
        return ite(f, BDD_ZERO, BDD_ONE);
    }

    ushort bddAnd(ushort f, ushort g) @nogc nothrow pure {
        return ite(f, g, BDD_ZERO);
    }

    ushort bddOr(ushort f, ushort g) @nogc nothrow pure {
        return ite(f, BDD_ONE, g);
    }

    ushort bddXor(ushort f, ushort g) @nogc nothrow pure {
        return ite(f, bddNot(g), g);
    }

    ushort bddImplies(ushort f, ushort g) @nogc nothrow pure {
        return ite(f, g, BDD_ONE);
    }

    /// Shannon cofactor `f|_{varIdx = val}`
    ushort bddRestrict(ushort f, ubyte varIdx, bool val) @nogc nothrow pure {
        if (f == BDD_ZERO || f == BDD_ONE || f == BDD_INVALID || varIdx >= MAX_BDD_VARS) return f;
        ubyte v = nodes[f].varIdx;
        if (v > varIdx)  return f;
        if (v == varIdx) return val ? nodes[f].hi : nodes[f].lo;
        ushort rLo = bddRestrict(nodes[f].lo, varIdx, val);
        ushort rHi = bddRestrict(nodes[f].hi, varIdx, val);
        return mkNode(v, rLo, rHi);
    }

    /// Existential quantification `\exists varIdx . f` = `f|_{v=0} | f|_{v=1}`
    ushort bddExists(ushort f, ubyte varIdx) @nogc nothrow pure {
        ushort c0 = bddRestrict(f, varIdx, false);
        ushort c1 = bddRestrict(f, varIdx, true);
        return bddOr(c0, c1);
    }

    /// Evaluate a canonical ROBDD under a full 32-bit boolean assignment bitmask
    bool evalAssignment(ushort root, uint bitmask) const @nogc nothrow pure {
        ushort cur = root;
        for (uint guard = 0; guard <= MAX_BDD_VARS; ++guard) {
            if (cur == BDD_ZERO) return false;
            if (cur == BDD_ONE)  return true;
            if (cur >= nodeCount) return false;
            ubyte v = nodes[cur].varIdx;
            if (v >= MAX_BDD_VARS) return false;
            bool bit = ((bitmask >> v) & 1u) != 0;
            cur = bit ? nodes[cur].hi : nodes[cur].lo;
        }
        return false;
    }

    /// Extract the shortest satisfying path from `root` to `BDD_ONE` in O(nodeCount)
    /// dynamic programming (zero recursion, zero heap allocation).
    size_t extractShortestSatPathNogc(
        ushort root,
        ref BddLiteral[MAX_BDD_VARS] outPath
    ) const @nogc nothrow pure {
        if (root == BDD_ZERO || root == BDD_INVALID || root >= nodeCount) return 0;
        if (root == BDD_ONE) return 0;

        enum ushort INF_DIST = 0x7FFF;
        ushort[MAX_BDD_NODES] dist;
        ubyte[MAX_BDD_NODES]  pickHi;
        for (size_t i = 0; i < nodeCount; ++i) {
            dist[i]   = INF_DIST;
            pickHi[i] = 0;
        }
        dist[BDD_ZERO] = INF_DIST;
        dist[BDD_ONE]  = 0;

        // Every mkNode(v, lo, hi) is allocated AFTER its children `lo` and `hi`!
        // Therefore iterating id = 2 .. nodeCount-1 visits children strictly before parents!
        for (ushort id = 2; id < nodeCount; ++id) {
            ushort lo = nodes[id].lo;
            ushort hi = nodes[id].hi;
            ushort dLo = (lo < nodeCount && dist[lo] < INF_DIST) ? cast(ushort)(1 + dist[lo]) : INF_DIST;
            ushort dHi = (hi < nodeCount && dist[hi] < INF_DIST) ? cast(ushort)(1 + dist[hi]) : INF_DIST;
            if (dLo <= dHi) {
                dist[id]   = dLo;
                pickHi[id] = 0;
            } else {
                dist[id]   = dHi;
                pickHi[id] = 1;
            }
        }

        if (dist[root] >= INF_DIST) return 0;

        size_t nLits = 0;
        ushort cur   = root;
        for (size_t step = 0; step < MAX_BDD_VARS && cur >= 2 && cur < nodeCount; ++step) {
            bool takeHi = (pickHi[cur] != 0);
            outPath[nLits++] = BddLiteral(nodes[cur].varIdx, takeHi);
            cur = takeHi ? nodes[cur].hi : nodes[cur].lo;
        }
        return nLits;
    }
}

// ============================================================================
// @nogc Boolean Formula Parser for `safety_contracts.hazard_expr`
// Supports: `&`, `&&`, `AND`, `|`, `||`, `OR`, `!`, `~`, `NOT`, `(`, `)`, `0`, `1`
// ============================================================================
private struct ExprCursor {
    const(char)[] src;
    size_t        pos = 0;
    bool          err = false;
}

private void skipWsNogc(ref ExprCursor c) @nogc nothrow pure {
    while (c.pos < c.src.length) {
        char ch = c.src[c.pos];
        if (ch == ' ' || ch == '\t' || ch == '\r' || ch == '\n') c.pos++;
        else break;
    }
}

private bool isIdentCharNogc(char ch) @nogc nothrow pure {
    return (ch >= 'a' && ch <= 'z') ||
           (ch >= 'A' && ch <= 'Z') ||
           (ch >= '0' && ch <= '9') ||
           ch == '_' || ch == '.';
}

private bool matchKeywordOpNogc(ref ExprCursor c, const(char)[] kw) @nogc nothrow pure {
    skipWsNogc(c);
    if (c.pos + kw.length > c.src.length) return false;
    if (!eqIgnoreCase(c.src[c.pos .. c.pos + kw.length], kw)) return false;
    if (c.pos + kw.length < c.src.length && isIdentCharNogc(c.src[c.pos + kw.length])) return false;
    c.pos += kw.length;
    return true;
}

private ushort parseOrExprNogc(ref RobddArena arena, ref ExprCursor c, uint depth) @nogc nothrow pure {
    if (depth > 16) { c.err = true; return BDD_INVALID; }
    ushort lhs = parseAndExprNogc(arena, c, depth + 1);
    while (!c.err) {
        skipWsNogc(c);
        bool isOr = false;
        if (c.pos + 1 < c.src.length && c.src[c.pos] == '|' && c.src[c.pos + 1] == '|') {
            c.pos += 2;
            isOr = true;
        } else if (c.pos < c.src.length && c.src[c.pos] == '|') {
            c.pos += 1;
            isOr = true;
        } else if (matchKeywordOpNogc(c, "OR")) {
            isOr = true;
        }
        if (!isOr) break;
        ushort rhs = parseAndExprNogc(arena, c, depth + 1);
        lhs = arena.bddOr(lhs, rhs);
    }
    return lhs;
}

private ushort parseAndExprNogc(ref RobddArena arena, ref ExprCursor c, uint depth) @nogc nothrow pure {
    if (depth > 16) { c.err = true; return BDD_INVALID; }
    ushort lhs = parseUnaryExprNogc(arena, c, depth + 1);
    while (!c.err) {
        skipWsNogc(c);
        bool isAnd = false;
        if (c.pos + 1 < c.src.length && c.src[c.pos] == '&' && c.src[c.pos + 1] == '&') {
            c.pos += 2;
            isAnd = true;
        } else if (c.pos < c.src.length && c.src[c.pos] == '&') {
            c.pos += 1;
            isAnd = true;
        } else if (matchKeywordOpNogc(c, "AND")) {
            isAnd = true;
        }
        if (!isAnd) break;
        ushort rhs = parseUnaryExprNogc(arena, c, depth + 1);
        lhs = arena.bddAnd(lhs, rhs);
    }
    return lhs;
}

private ushort parseUnaryExprNogc(ref RobddArena arena, ref ExprCursor c, uint depth) @nogc nothrow pure {
    if (depth > 20) { c.err = true; return BDD_INVALID; }
    skipWsNogc(c);
    if (c.pos < c.src.length && (c.src[c.pos] == '!' || c.src[c.pos] == '~')) {
        c.pos++;
        ushort sub = parseUnaryExprNogc(arena, c, depth + 1);
        return arena.bddNot(sub);
    }
    if (matchKeywordOpNogc(c, "NOT")) {
        ushort sub = parseUnaryExprNogc(arena, c, depth + 1);
        return arena.bddNot(sub);
    }
    if (c.pos < c.src.length && c.src[c.pos] == '(') {
        c.pos++;
        ushort inner = parseOrExprNogc(arena, c, depth + 1);
        skipWsNogc(c);
        if (c.pos < c.src.length && c.src[c.pos] == ')') {
            c.pos++;
        } else {
            c.err = true;
            return BDD_INVALID;
        }
        return inner;
    }

    skipWsNogc(c);
    size_t start = c.pos;
    while (c.pos < c.src.length && isIdentCharNogc(c.src[c.pos])) {
        c.pos++;
    }
    if (c.pos == start) {
        c.err = true;
        return BDD_INVALID;
    }
    auto tok = c.src[start .. c.pos];
    if (tok == "0" || eqIgnoreCase(tok, "false")) return BDD_ZERO;
    if (tok == "1" || eqIgnoreCase(tok, "true"))  return BDD_ONE;

    ubyte v = arena.findOrRegisterVar(tok);
    if (v == 0xFF) {
        c.err = true;
        return BDD_INVALID;
    }
    return arena.bddVar(v);
}

ushort compileBooleanFormulaNogc(ref RobddArena arena, const(char)[] expr) @nogc nothrow pure {
    ExprCursor cur;
    cur.src = expr;
    cur.pos = 0;
    ushort root = parseOrExprNogc(arena, cur, 0);
    skipWsNogc(cur);
    if (cur.err || cur.pos != cur.src.length) return BDD_INVALID;
    return root;
}

// ============================================================================
// Tag / Clause -> Canonical ROBDD Proposition Mapping (@nogc nothrow)
// ============================================================================
private bool containsAsciiCI(const(char)[] hay, const(char)[] needle) @nogc nothrow pure {
    if (needle.length == 0 || hay.length < needle.length) return false;
    for (size_t i = 0; i + needle.length <= hay.length; ++i) {
        if (eqIgnoreCase(hay[i .. i + needle.length], needle)) return true;
    }
    return false;
}

private bool endsWithAsciiCI(const(char)[] hay, const(char)[] suffix) @nogc nothrow pure {
    if (hay.length < suffix.length) return false;
    return eqIgnoreCase(hay[hay.length - suffix.length .. $], suffix);
}

private const(char)[] stripSourcePrefixNogc(const(char)[] raw) @nogc nothrow pure {
    if (raw.length > 4 && (eqIgnoreCase(raw[0 .. 4], "GVL:") || eqIgnoreCase(raw[0 .. 4], "TAG:"))) {
        return raw[4 .. $];
    }
    if (raw.length > 5 && eqIgnoreCase(raw[0 .. 5], "PROP:")) {
        return raw[5 .. $];
    }
    return raw;
}

private bool evalThresholdAsPositiveBoolNogc(const(char)[] cmpOp, double rhsVal) @nogc nothrow pure {
    if (cmpOp == "==") return fabs(rhsVal) >= 0.5;
    if (cmpOp == "!=") return fabs(rhsVal) < 0.5;
    if (cmpOp == ">" || cmpOp == ">=") return rhsVal >= 0.0;
    if (cmpOp == "<" || cmpOp == "<=") return false;
    return fabs(rhsVal) >= 0.5;
}

/// Maps a PLC/proprioceptive tag + comparison (`tag cmpOp rhsVal`) into `(varIdx, boolVal)`.
bool mapTagClauseToBddLiteralNogc(
    ref RobddArena arena,
    const(char)[] rawTag,
    const(char)[] cmpOp,
    double rhsVal,
    bool isActuatorWrite,
    out ubyte varIdxOut,
    out bool boolValOut
) @nogc nothrow pure {
    varIdxOut  = 0xFF;
    boolValOut = true;
    auto clean = stripSourcePrefixNogc(rawTag);
    if (clean.length == 0) return false;

    bool posState = evalThresholdAsPositiveBoolNogc(cmpOp, rhsVal);

    // 1. E-Stop propositions
    if (containsAsciiCI(clean, "ESTOP") || containsAsciiCI(clean, "E_STOP")) {
        bool invertedOk = containsAsciiCI(clean, "ESTOP_OK") || containsAsciiCI(clean, "E_STOP_OK");
        varIdxOut  = VAR_ESTOP_ACTIVE;
        boolValOut = invertedOk ? !posState : posState;
        return true;
    }

    // 2. Saw / Tool head down sensor
    if (containsAsciiCI(clean, "SAW_DOWN") || containsAsciiCI(clean, "HEAD_DOWN") ||
        containsAsciiCI(clean, "SAW_HEAD.Extended") || containsAsciiCI(clean, "BLADE_DOWN")) {
        varIdxOut  = VAR_SAW_DOWN;
        boolValOut = posState;
        return true;
    }
    if (containsAsciiCI(clean, "SAW_UP") || containsAsciiCI(clean, "SAW_CLEAR") ||
        containsAsciiCI(clean, "HEAD_UP")) {
        varIdxOut  = VAR_SAW_DOWN;
        boolValOut = !posState;
        return true;
    }

    // 3. Clamp closed / open feedback sensors (distinct from Extend/Retract coils!)
    if (!endsWithAsciiCI(clean, ".Extend") && !endsWithAsciiCI(clean, ".Retract") &&
        !endsWithAsciiCI(clean, "_EXTEND") && !endsWithAsciiCI(clean, "_RETRACT")) {
        if (containsAsciiCI(clean, "CLAMP") &&
            (containsAsciiCI(clean, "CLOSED") || containsAsciiCI(clean, "LOCKED") ||
             containsAsciiCI(clean, "CLAMPED") || eqIgnoreCase(clean, "clamp_closed"))) {
            varIdxOut  = VAR_CLAMP_CLOSED;
            boolValOut = posState;
            return true;
        }
        if (containsAsciiCI(clean, "CLAMP") &&
            (containsAsciiCI(clean, "OPEN") || containsAsciiCI(clean, "UNCLAMP"))) {
            varIdxOut  = VAR_CLAMP_CLOSED;
            boolValOut = !posState;
            return true;
        }
    }

    // 4. Safety guard door
    if (containsAsciiCI(clean, "GUARD_OPEN") || eqIgnoreCase(clean, "guard_open")) {
        varIdxOut  = VAR_GUARD_OPEN;
        boolValOut = posState;
        return true;
    }
    if (containsAsciiCI(clean, "GUARD_CLOSED")) {
        varIdxOut  = VAR_GUARD_OPEN;
        boolValOut = !posState;
        return true;
    }

    // 5. Shop air pressure
    if (containsAsciiCI(clean, "AIR_PRESSURE") || eqIgnoreCase(clean, "air_low")) {
        varIdxOut = VAR_AIR_LOW;
        if (eqIgnoreCase(clean, "air_low")) {
            boolValOut = posState;
        } else if (cmpOp == "<" || cmpOp == "<=") {
            boolValOut = true;
        } else if (cmpOp == ">" || cmpOp == ">=") {
            boolValOut = false;
        } else {
            boolValOut = (rhsVal < 70.0);
        }
        return true;
    }

    // 6. Dual-acting cylinder opposing solenoid coils
    if (endsWithAsciiCI(clean, ".Extend") || endsWithAsciiCI(clean, "_EXTEND") ||
        eqIgnoreCase(clean, "extend_sol") || containsAsciiCI(clean, "EXTEND_SOL")) {
        varIdxOut  = VAR_EXTEND_SOL;
        boolValOut = posState;
        return true;
    }
    if (endsWithAsciiCI(clean, ".Retract") || endsWithAsciiCI(clean, "_RETRACT") ||
        eqIgnoreCase(clean, "retract_sol") || containsAsciiCI(clean, "RETRACT_SOL")) {
        varIdxOut  = VAR_RETRACT_SOL;
        boolValOut = posState;
        return true;
    }

    // 7. Spindle / Saw blade motor actuation
    if ((containsAsciiCI(clean, "SPINDLE") || containsAsciiCI(clean, "SAW_MOTOR") || containsAsciiCI(clean, "BLADE_MOTOR")) &&
        !containsAsciiCI(clean, "SPINDLE_RUNNING") && !containsAsciiCI(clean, "RPM") && !containsAsciiCI(clean, "LOAD")) {
        varIdxOut  = VAR_SPINDLE_RUN;
        boolValOut = posState;
        return true;
    }

    // 8. Axis motion command bits (`AXIS.*.Move`, `AXIS.*.MoveAbs`, `MOTION.AXIS*.MoveAbs`, `*.JogFwd`, `*.JogRev`)
    if (endsWithAsciiCI(clean, ".Move") || endsWithAsciiCI(clean, ".MoveAbs") ||
        endsWithAsciiCI(clean, ".JogFwd") || endsWithAsciiCI(clean, ".JogRev") ||
        eqIgnoreCase(clean, "axis_move")) {
        varIdxOut  = VAR_AXIS_MOVE;
        boolValOut = posState;
        return true;
    }

    // 9. Dynamic proposition for custom cartridge contracts & user sensor tags
    ubyte dynIdx = arena.findOrRegisterVar(clean, rawTag, isActuatorWrite);
    if (dynIdx == 0xFF) return false;
    varIdxOut  = dynIdx;
    boolValOut = posState;
    return true;
}

// ============================================================================
// Factory Fallback Contracts (used if CartridgeSnapshot has 0 loaded contracts)
// ============================================================================
private struct BuiltinContractSpec {
    const(char)[] id;
    const(char)[] expr;
    const(char)[] spokenHazard;
    const(char)[] guard1Var;
    int           guard1Val;
    const(char)[] guard1Tag;
    const(char)[] guard1Spoken;
    const(char)[] guard2Var;
    int           guard2Val;
    const(char)[] guard2Tag;
    const(char)[] guard2Spoken;
}

private immutable BuiltinContractSpec[3] FACTORY_SAFETY_CONTRACTS = [
    BuiltinContractSpec(
        "SOLENOID_OPPOSING_COILS",
        "extend_sol & retract_sol",
        "Unsafe: opposing extend and retract solenoid coils could energize simultaneously.",
        "retract_sol", 0, "GVL:CYL.MITER_CLAMP.Retract", "retract coil off",
        "", 0, "", ""
    ),
    BuiltinContractSpec(
        "SPINDLE_CLAMP_OPEN",
        "spindle_run & !clamp_closed",
        "Unsafe: spindle could energize while miter clamp is open.",
        "clamp_closed", 1, "GVL:CYL.MITER_CLAMP.Closed", "miter clamp closed",
        "", 0, "", ""
    ),
    BuiltinContractSpec(
        "AXIS_MOVE_SAW_OR_ESTOP",
        "axis_move & (saw_down | estop_active)",
        "Unsafe: axis could move while saw head is down or emergency stop is active.",
        "saw_down", 0, "GVL:IO.SAW_DOWN", "saw head clear",
        "estop_active", 0, "GVL:IO.ESTOP", "emergency stop clear"
    )
];

private struct CompiledContractSlot {
    bool          valid = false;
    ushort        hazardBdd = BDD_ZERO;
    char[48]      contractId = 0;
    char[180]     spokenHazard = 0;
    char[32]      guard1Var = 0;
    int           guard1Val = 1;
    char[64]      guard1Tag = 0;
    char[48]      guard1Spoken = 0;
    char[32]      guard2Var = 0;
    int           guard2Val = 0;
    char[64]      guard2Tag = 0;
    char[48]      guard2Spoken = 0;
}

private size_t compileActiveContractsNogc(
    ref RobddArena arena,
    const(CartridgeSnapshot)* snap,
    ref CompiledContractSlot[16] outSlots,
    out ushort unionHazardOut
) @nogc nothrow pure {
    unionHazardOut = BDD_ZERO;
    size_t n = 0;

    if (snap !is null && snap.numSafetyContracts > 0) {
        for (size_t i = 0; i < snap.numSafetyContracts && n < outSlots.length; ++i) {
            auto sc = &snap.safetyContracts[i];
            if (sc.enabled == 0) continue;
            auto expr = cstrSlice(sc.hazardExpr.ptr, sc.hazardExpr.length);
            if (expr.length == 0) continue;
            ushort hb = compileBooleanFormulaNogc(arena, expr);
            if (hb == BDD_INVALID) continue;
            auto sl = &outSlots[n++];
            sl.valid     = true;
            sl.hazardBdd = hb;
            copyFixed(sl.contractId,   cstrSlice(sc.contractId.ptr, sc.contractId.length));
            copyFixed(sl.spokenHazard, cstrSlice(sc.spokenHazard.ptr, sc.spokenHazard.length));
            copyFixed(sl.guard1Var,    cstrSlice(sc.preferredGuardVar.ptr, sc.preferredGuardVar.length));
            sl.guard1Val = sc.preferredGuardVal;
            copyFixed(sl.guard1Tag,    cstrSlice(sc.preferredGuardTag.ptr, sc.preferredGuardTag.length));
            copyFixed(sl.guard1Spoken, cstrSlice(sc.preferredGuardSpoken.ptr, sc.preferredGuardSpoken.length));
            copyFixed(sl.guard2Var,    cstrSlice(sc.secondaryGuardVar.ptr, sc.secondaryGuardVar.length));
            sl.guard2Val = sc.secondaryGuardVal;
            copyFixed(sl.guard2Tag,    cstrSlice(sc.secondaryGuardTag.ptr, sc.secondaryGuardTag.length));
            copyFixed(sl.guard2Spoken, cstrSlice(sc.secondaryGuardSpoken.ptr, sc.secondaryGuardSpoken.length));
            unionHazardOut = arena.bddOr(unionHazardOut, hb);
        }
    }

    for (size_t i = 0; i < FACTORY_SAFETY_CONTRACTS.length && n < outSlots.length; ++i) {
        auto fc = &FACTORY_SAFETY_CONTRACTS[i];
        bool presentInSnap = false;
        if (snap !is null) {
            for (size_t k = 0; k < snap.numSafetyContracts; ++k) {
                auto scId = cstrSlice(snap.safetyContracts[k].contractId.ptr, snap.safetyContracts[k].contractId.length);
                if (eqIgnoreCase(scId, fc.id)) {
                    presentInSnap = true;
                    break;
                }
            }
        }
        if (presentInSnap) continue;
        ushort hb = compileBooleanFormulaNogc(arena, fc.expr);
        if (hb == BDD_INVALID) continue;
        auto sl = &outSlots[n++];
        sl.valid     = true;
        sl.hazardBdd = hb;
        copyFixed(sl.contractId,   fc.id);
        copyFixed(sl.spokenHazard, fc.spokenHazard);
        copyFixed(sl.guard1Var,    fc.guard1Var);
        sl.guard1Val = fc.guard1Val;
        copyFixed(sl.guard1Tag,    fc.guard1Tag);
        copyFixed(sl.guard1Spoken, fc.guard1Spoken);
        copyFixed(sl.guard2Var,    fc.guard2Var);
        sl.guard2Val = fc.guard2Val;
        copyFixed(sl.guard2Tag,    fc.guard2Tag);
        copyFixed(sl.guard2Spoken, fc.guard2Spoken);
        unionHazardOut = arena.bddOr(unionHazardOut, hb);
    }
    return n;
}

private bool parseActionBoolValNogc(const(char)[] valStr) @nogc nothrow pure {
    if (valStr.length == 0) return true;
    if (valStr == "0" || eqIgnoreCase(valStr, "false") || eqIgnoreCase(valStr, "off")) return false;
    return true;
}

private void pushGuardCandidateNogc(
    ref RobddArena arena,
    const(char)[] varName,
    int reqIntVal,
    const(char)[] tagHint,
    const(char)[] spokenHint,
    ref SynthesizedGuardClause[2] guards,
    ref size_t numGuards
) @nogc nothrow pure {
    if (varName.length == 0 || numGuards >= guards.length) return;
    ubyte vIdx = arena.findOrRegisterVar(varName, tagHint);
    if (vIdx == 0xFF) return;
    for (size_t i = 0; i < numGuards; ++i) {
        if (guards[i].valid && guards[i].varIdx == vIdx) return;
    }
    auto g = &guards[numGuards++];
    g.valid        = true;
    g.varIdx       = vIdx;
    g.requiredBool = (reqIntVal != 0);
    if (tagHint.length > 0) {
        copyFixed(g.lhsSource, tagHint);
    } else {
        copyFixed(g.lhsSource, cstrSlice(arena.vars[vIdx].gvlTag.ptr, arena.vars[vIdx].gvlTag.length));
    }
    copyFixed(g.cmpOp, "==");
    g.rhsVal = g.requiredBool ? 1.0 : 0.0;
    if (spokenHint.length > 0) {
        copyFixed(g.spokenGuard, spokenHint);
    } else {
        auto spkFallback = g.requiredBool
            ? cstrSlice(arena.vars[vIdx].spokenWhenOne.ptr, arena.vars[vIdx].spokenWhenOne.length)
            : cstrSlice(arena.vars[vIdx].spokenWhenZero.ptr, arena.vars[vIdx].spokenWhenZero.length);
        copyFixed(g.spokenGuard, spkFallback);
    }
}

// ============================================================================
// Core @nogc Verifier for Standing ECA Rules (`WHEN -> DO`)
// ============================================================================
BddVerificationReport verifyEcaRuleRobddNogc(
    const ref EcaRuleBddInput rule,
    const(CartridgeSnapshot)* snap
) @nogc nothrow {
    BddVerificationReport rep;
    MonoTime t0 = MonoTime.currTime;

    RobddArena arena;
    arena.reset();

    CompiledContractSlot[16] contracts;
    ushort totalHazard = BDD_ZERO;
    size_t numContracts = compileActiveContractsNogc(arena, snap, contracts, totalHazard);
    rep.hazardRoot = totalHazard;

    auto actKind = cstrSlice(rule.actionKind.ptr, rule.actionKind.length);
    auto actTgt  = cstrSlice(rule.actionTarget.ptr, rule.actionTarget.length);
    auto actVal  = cstrSlice(rule.actionVal.ptr, rule.actionVal.length);

    // Pure ANNOUNCE watch rules never drive PLC outputs -> trivially safe (transition & hazard == 0)
    if (eqIgnoreCase(actKind, "ANNOUNCE") || actTgt.length == 0) {
        rep.status        = BddProofStatus.BDD_PROVEN_SAFE;
        rep.intersectRoot = BDD_ZERO;
        rep.proofNodes    = arena.nodeCount;
        rep.proofUs       = cast(double)(MonoTime.currTime - t0).total!"nsecs" / 1000.0;
        snprintf(rep.displaySummary.ptr, rep.displaySummary.length,
            "ROBDD: BDD_PROVEN_SAFE (read-only ANNOUNCE, %u nodes, %.1f us)", rep.proofNodes, rep.proofUs);
        copyFixed(rep.spokenExplanation, "Rule verified safe.");
        return rep;
    }

    bool[MAX_BDD_VARS] touchedVar = false;

    // 1. Encode Condition Clauses (`WHEN c1 [AND|OR c2] [AND guards]`)
    ushort condBdd = BDD_ONE;
    auto lhs1 = cstrSlice(rule.lhs1.ptr, rule.lhs1.length);
    auto op1  = cstrSlice(rule.op1.ptr, rule.op1.length);
    if (lhs1.length > 0) {
        ubyte v1; bool b1;
        if (mapTagClauseToBddLiteralNogc(arena, lhs1, op1, rule.rhs1, false, v1, b1)) {
            condBdd = arena.bddLit(v1, b1);
            touchedVar[v1] = true;
        }
    }

    auto jOp  = cstrSlice(rule.joinOp.ptr, rule.joinOp.length);
    auto lhs2 = cstrSlice(rule.lhs2.ptr, rule.lhs2.length);
    auto op2  = cstrSlice(rule.op2.ptr, rule.op2.length);
    if (lhs2.length > 0 && (eqIgnoreCase(jOp, "AND") || eqIgnoreCase(jOp, "OR"))) {
        ubyte v2; bool b2;
        if (mapTagClauseToBddLiteralNogc(arena, lhs2, op2, rule.rhs2, false, v2, b2)) {
            ushort lit2 = arena.bddLit(v2, b2);
            touchedVar[v2] = true;
            condBdd = eqIgnoreCase(jOp, "OR") ? arena.bddOr(condBdd, lit2) : arena.bddAnd(condBdd, lit2);
        }
    }

    auto gLhs1 = cstrSlice(rule.guardLhs1.ptr, rule.guardLhs1.length);
    auto gOp1  = cstrSlice(rule.guardOp1.ptr, rule.guardOp1.length);
    if (gLhs1.length > 0) {
        ubyte gv1; bool gb1;
        if (mapTagClauseToBddLiteralNogc(arena, gLhs1, gOp1, rule.guardRhs1, false, gv1, gb1)) {
            condBdd = arena.bddAnd(condBdd, arena.bddLit(gv1, gb1));
            touchedVar[gv1] = true;
        }
    }

    auto gLhs2 = cstrSlice(rule.guardLhs2.ptr, rule.guardLhs2.length);
    auto gOp2  = cstrSlice(rule.guardOp2.ptr, rule.guardOp2.length);
    if (gLhs2.length > 0) {
        ubyte gv2; bool gb2;
        if (mapTagClauseToBddLiteralNogc(arena, gLhs2, gOp2, rule.guardRhs2, false, gv2, gb2)) {
            condBdd = arena.bddAnd(condBdd, arena.bddLit(gv2, gb2));
            touchedVar[gv2] = true;
        }
    }

    // 2. Encode Commanded Hardware Transition (`DO actionTarget := actionVal`)
    bool cmdBool = eqIgnoreCase(actKind, "PULSE_GVL") ? true : parseActionBoolValNogc(actVal);
    ubyte actVar = 0xFF;
    bool  actLitVal = cmdBool;
    mapTagClauseToBddLiteralNogc(arena, actTgt, "==", cmdBool ? 1.0 : 0.0, true, actVar, actLitVal);

    ushort transBdd = condBdd;
    if (actVar < MAX_BDD_VARS) {
        // Existentially quantify pre-state value of `actVar`, then conjoin commanded post-state literal:
        transBdd = arena.bddAnd(arena.bddExists(condBdd, actVar), arena.bddLit(actVar, actLitVal));
        touchedVar[actVar] = true;
    }

    // Frame axiom for untouched controlled actuators (uncommanded coils/axes stay quiescent = 0),
    // while uncontrolled plant sensors (`clamp_closed`, `saw_down`, `estop_active`, `guard_open`)
    // remain unconstrained free variables in `{0, 1}`!
    for (ubyte v = 0; v < arena.numVars; ++v) {
        if (arena.vars[v].inUse && arena.vars[v].isControlledActuator && !touchedVar[v]) {
            transBdd = arena.bddAnd(transBdd, arena.bddLit(v, arena.vars[v].defaultSafeVal));
        }
    }

    rep.transitionRoot = transBdd;
    ushort inter = arena.bddAnd(transBdd, totalHazard);
    rep.intersectRoot = inter;

    if (arena.overflow || inter == BDD_INVALID) {
        rep.status     = BddProofStatus.BDD_ARENA_OVERFLOW;
        rep.proofNodes = arena.nodeCount;
        rep.proofUs    = cast(double)(MonoTime.currTime - t0).total!"nsecs" / 1000.0;
        copyFixed(rep.spokenExplanation, "Safety proof arena limit reached; actuation rule blocked.");
        copyFixed(rep.displaySummary,    "ROBDD: BDD_ARENA_OVERFLOW — rule blocked fail-safe.");
        return rep;
    }

    if (inter == BDD_ZERO) {
        rep.status     = BddProofStatus.BDD_PROVEN_SAFE;
        rep.proofNodes = arena.nodeCount;
        rep.proofUs    = cast(double)(MonoTime.currTime - t0).total!"nsecs" / 1000.0;
        snprintf(rep.displaySummary.ptr, rep.displaySummary.length,
            "ROBDD: BDD_PROVEN_SAFE (intersect=BDD_ZERO, %u nodes, %.1f us)",
            rep.proofNodes, rep.proofUs);
        copyFixed(rep.spokenExplanation, "Safety contracts proven satisfied.");
        return rep;
    }

    // 3. Unsafe transition detected (`inter != BDD_ZERO`):
    //    Identify first violated contract, extract shortest satisfying counterexample path,
    //    and synthesize the minimal missing safety guard literal(s)!
    rep.numCounterexampleLits = arena.extractShortestSatPathNogc(inter, rep.counterexample);

    const(CompiledContractSlot)* primaryViolated = null;
    for (size_t ci = 0; ci < numContracts; ++ci) {
        if (!contracts[ci].valid) continue;
        ushort ciInter = arena.bddAnd(transBdd, contracts[ci].hazardBdd);
        if (ciInter != BDD_ZERO && ciInter != BDD_INVALID) {
            if (primaryViolated is null) {
                primaryViolated = &contracts[ci];
                copyFixed(rep.violatedContractId, cstrSlice(contracts[ci].contractId.ptr, contracts[ci].contractId.length));
            }
            auto g1v = cstrSlice(contracts[ci].guard1Var.ptr, contracts[ci].guard1Var.length);
            if (g1v.length > 0) {
                ubyte gvIdx = arena.findOrRegisterVar(g1v);
                // Only synthesize a guard on a variable that isn't the actuator we're intentionally energizing!
                if (gvIdx != actVar) {
                    pushGuardCandidateNogc(
                        arena, g1v, contracts[ci].guard1Val,
                        cstrSlice(contracts[ci].guard1Tag.ptr, contracts[ci].guard1Tag.length),
                        cstrSlice(contracts[ci].guard1Spoken.ptr, contracts[ci].guard1Spoken.length),
                        rep.guards, rep.numGuards
                    );
                } else if (gvIdx == VAR_RETRACT_SOL && actVar == VAR_RETRACT_SOL) {
                    // When energizing retract coil while extend coil is high, guard on extend_sol == 0
                    pushGuardCandidateNogc(
                        arena, "extend_sol", 0, "GVL:CYL.MITER_CLAMP.Extend", "extend coil off",
                        rep.guards, rep.numGuards
                    );
                }
            }
            auto g2v = cstrSlice(contracts[ci].guard2Var.ptr, contracts[ci].guard2Var.length);
            if (g2v.length > 0) {
                ubyte gv2Idx = arena.findOrRegisterVar(g2v);
                if (gv2Idx != actVar) {
                    pushGuardCandidateNogc(
                        arena, g2v, contracts[ci].guard2Val,
                        cstrSlice(contracts[ci].guard2Tag.ptr, contracts[ci].guard2Tag.length),
                        cstrSlice(contracts[ci].guard2Spoken.ptr, contracts[ci].guard2Spoken.length),
                        rep.guards, rep.numGuards
                    );
                }
            }
        }
    }

    // Fallback: if a custom contract had no explicit preferred_guard_var, derive minimal literal
    // directly from the shortest counterexample path by negating the first uncontrolled sensor literal!
    if (rep.numGuards == 0) {
        for (size_t li = 0; li < rep.numCounterexampleLits; ++li) {
            ubyte v = rep.counterexample[li].varIdx;
            if (v < arena.numVars && v != actVar) {
                bool safeBool = !rep.counterexample[li].value;
                pushGuardCandidateNogc(
                    arena,
                    cstrSlice(arena.vars[v].name.ptr, arena.vars[v].name.length),
                    safeBool ? 1 : 0,
                    cstrSlice(arena.vars[v].gvlTag.ptr, arena.vars[v].gvlTag.length),
                    "",
                    rep.guards, rep.numGuards
                );
                break;
            }
        }
    }

    // 4. Verify in the ROBDD arena that conjoining the synthesized guard(s) collapses
    //    `guardedTrans & totalHazard` strictly to `BDD_ZERO`!
    ushort guardedTrans = transBdd;
    for (size_t gi = 0; gi < rep.numGuards; ++gi) {
        if (!rep.guards[gi].valid) continue;
        guardedTrans = arena.bddAnd(guardedTrans, arena.bddLit(rep.guards[gi].varIdx, rep.guards[gi].requiredBool));
    }
    ushort guardedInter = arena.bddAnd(guardedTrans, totalHazard);
    rep.guardedIntersectRoot = guardedInter;
    rep.proofNodes           = arena.nodeCount;
    rep.proofUs              = cast(double)(MonoTime.currTime - t0).total!"nsecs" / 1000.0;

    auto spkHaz = (primaryViolated !is null)
        ? cstrSlice(primaryViolated.spokenHazard.ptr, primaryViolated.spokenHazard.length)
        : "Unsafe: rule could energize hardware while a safety permissive is open.";
    copyFixed(rep.spokenExplanation, spkHaz);

    if (rep.numGuards > 0 && guardedInter == BDD_ZERO && guardedTrans != BDD_ZERO) {
        rep.status = BddProofStatus.BDD_UNSAFE_GUARD_READY;
        auto g1Spk = cstrSlice(rep.guards[0].spokenGuard.ptr, rep.guards[0].spokenGuard.length);
        auto g1Tag = cstrSlice(rep.guards[0].lhsSource.ptr, rep.guards[0].lhsSource.length);
        if (rep.numGuards == 1) {
            snprintf(rep.spokenPrompt.ptr, rep.spokenPrompt.length,
                "%.*s Add %.*s guard and arm? Say go to confirm.",
                cast(int)spkHaz.length, spkHaz.ptr,
                cast(int)g1Spk.length, g1Spk.ptr);
            snprintf(rep.displaySummary.ptr, rep.displaySummary.length,
                "[ROBDD COUNTEREXAMPLE — %.*s] %.*s\n" ~
                "  Auto-Synthesized Guard: AND %.*s == %.0f (re-verified intersect=BDD_ZERO in %.1f us, %u nodes).",
                cast(int)cstrSlice(rep.violatedContractId.ptr, rep.violatedContractId.length).length,
                rep.violatedContractId.ptr,
                cast(int)spkHaz.length, spkHaz.ptr,
                cast(int)g1Tag.length, g1Tag.ptr,
                rep.guards[0].rhsVal, rep.proofUs, rep.proofNodes);
        } else {
            auto g2Spk = cstrSlice(rep.guards[1].spokenGuard.ptr, rep.guards[1].spokenGuard.length);
            auto g2Tag = cstrSlice(rep.guards[1].lhsSource.ptr, rep.guards[1].lhsSource.length);
            snprintf(rep.spokenPrompt.ptr, rep.spokenPrompt.length,
                "%.*s Add %.*s and %.*s guards and arm? Say go to confirm.",
                cast(int)spkHaz.length, spkHaz.ptr,
                cast(int)g1Spk.length, g1Spk.ptr,
                cast(int)g2Spk.length, g2Spk.ptr);
            snprintf(rep.displaySummary.ptr, rep.displaySummary.length,
                "[ROBDD COUNTEREXAMPLE — %.*s] %.*s\n" ~
                "  Auto-Synthesized Guards: AND %.*s == %.0f AND %.*s == %.0f (re-verified intersect=BDD_ZERO in %.1f us, %u nodes).",
                cast(int)cstrSlice(rep.violatedContractId.ptr, rep.violatedContractId.length).length,
                rep.violatedContractId.ptr,
                cast(int)spkHaz.length, spkHaz.ptr,
                cast(int)g1Tag.length, g1Tag.ptr, rep.guards[0].rhsVal,
                cast(int)g2Tag.length, g2Tag.ptr, rep.guards[1].rhsVal,
                rep.proofUs, rep.proofNodes);
        }
    } else {
        // Contradictory rule (e.g., `WHEN retract_sol == 1 DO extend_sol := 1` where adding `retract_sol == 0`
        // makes `guardedTrans == BDD_ZERO` dead code, or unresolvable hazard)
        rep.status = BddProofStatus.BDD_UNSAFE_BLOCKED;
        snprintf(rep.spokenPrompt.ptr, rep.spokenPrompt.length,
            "%.*s Rule blocked by formal safety contract.",
            cast(int)spkHaz.length, spkHaz.ptr);
        snprintf(rep.displaySummary.ptr, rep.displaySummary.length,
            "[ROBDD BLOCKED — %.*s] %.*s (intersect=%u, %u nodes, %.1f us)",
            cast(int)cstrSlice(rep.violatedContractId.ptr, rep.violatedContractId.length).length,
            rep.violatedContractId.ptr,
            cast(int)spkHaz.length, spkHaz.ptr,
            cast(uint)inter, rep.proofNodes, rep.proofUs);
    }
    return rep;
}

/// Notice on contradictory rules (e.g. `WHEN CYL.MITER_CLAMP.Retract == 1 DO CYL.MITER_CLAMP.Extend := 1`):
/// Note that if `condBdd` already asserts `retract_sol == 1` and the synthesized guard adds `retract_sol == 0`,
/// `guardedTrans` becomes `BDD_ZERO` (unsatisfiable dead rule)! Let's explicitly check `guardedTrans != BDD_ZERO`
/// when deciding between `BDD_UNSAFE_GUARD_READY` vs `BDD_UNSAFE_BLOCKED`!
BddVerificationReport verifyDualCoilOrInterlockStepNogc(
    bool cmdExtendSol,
    bool cmdRetractSol,
    bool cmdSpindleRun,
    bool cmdAxisMove,
    bool hasClampClosedGuard,
    bool hasSawClearGuard,
    bool hasEstopClearGuard,
    const(CartridgeSnapshot)* snap
) @nogc nothrow {
    BddVerificationReport rep;
    MonoTime t0 = MonoTime.currTime;

    RobddArena arena;
    arena.reset();

    CompiledContractSlot[16] contracts;
    ushort totalHazard = BDD_ZERO;
    compileActiveContractsNogc(arena, snap, contracts, totalHazard);
    rep.hazardRoot = totalHazard;

    ushort trans = BDD_ONE;
    trans = arena.bddAnd(trans, arena.bddLit(VAR_EXTEND_SOL,  cmdExtendSol));
    trans = arena.bddAnd(trans, arena.bddLit(VAR_RETRACT_SOL, cmdRetractSol));
    trans = arena.bddAnd(trans, arena.bddLit(VAR_SPINDLE_RUN, cmdSpindleRun));
    trans = arena.bddAnd(trans, arena.bddLit(VAR_AXIS_MOVE,   cmdAxisMove));
    if (hasClampClosedGuard) trans = arena.bddAnd(trans, arena.bddLit(VAR_CLAMP_CLOSED, true));
    if (hasSawClearGuard)    trans = arena.bddAnd(trans, arena.bddLit(VAR_SAW_DOWN,     false));
    if (hasEstopClearGuard)  trans = arena.bddAnd(trans, arena.bddLit(VAR_ESTOP_ACTIVE, false));
    // Frame axiom: uncommanded dynamic actuators in custom contracts stay quiescent (false)
    for (ubyte v = 9; v < arena.numVars; ++v) {
        if (arena.vars[v].inUse && arena.vars[v].isControlledActuator) {
            trans = arena.bddAnd(trans, arena.bddLit(v, arena.vars[v].defaultSafeVal));
        }
    }

    rep.transitionRoot = trans;
    ushort inter = arena.bddAnd(trans, totalHazard);
    rep.intersectRoot = inter;
    rep.proofNodes    = arena.nodeCount;
    rep.proofUs       = cast(double)(MonoTime.currTime - t0).total!"nsecs" / 1000.0;

    if (inter == BDD_ZERO) {
        rep.status = BddProofStatus.BDD_PROVEN_SAFE;
        copyFixed(rep.spokenExplanation, "Blueprint verified safe.");
        snprintf(rep.displaySummary.ptr, rep.displaySummary.length,
            "ROBDD: BDD_PROVEN_SAFE (intersect=BDD_ZERO, %u nodes, %.1f us)", rep.proofNodes, rep.proofUs);
    } else {
        rep.status = BddProofStatus.BDD_UNSAFE_BLOCKED;
        rep.numCounterexampleLits = arena.extractShortestSatPathNogc(inter, rep.counterexample);
        for (size_t ci = 0; ci < contracts.length; ++ci) {
            if (!contracts[ci].valid) continue;
            if (arena.bddAnd(trans, contracts[ci].hazardBdd) != BDD_ZERO) {
                copyFixed(rep.violatedContractId, cstrSlice(contracts[ci].contractId.ptr, contracts[ci].contractId.length));
                copyFixed(rep.spokenExplanation,  cstrSlice(contracts[ci].spokenHazard.ptr, contracts[ci].spokenHazard.length));
                break;
            }
        }
        auto spk = cstrSlice(rep.spokenExplanation.ptr, rep.spokenExplanation.length);
        copyFixed(rep.spokenPrompt, spk);
        snprintf(rep.displaySummary.ptr, rep.displaySummary.length,
            "ROBDD: BDD_UNSAFE_BLOCKED [%.*s] %.*s (%u nodes, %.1f us)",
            cast(int)cstrSlice(rep.violatedContractId.ptr, rep.violatedContractId.length).length,
            rep.violatedContractId.ptr,
            cast(int)spk.length, spk.ptr, rep.proofNodes, rep.proofUs);
    }
    return rep;
}

/// v0.7.0 `@nogc nothrow` ROBDD safety/conflict verifier for autonomous `SCHEDULE_WINDOW` rules
/// against both `bob.db :: safety_contracts` and the target paired station's `safety_contracts`.
BddVerificationReport verifyScheduleRuleRobddNogc(
    const(char)[] targetTag,
    bool assertOn,
    const(CartridgeSnapshot)* snap,
    const(SafetyContractRecord)[] stationContracts = null
) @nogc nothrow {
    BddVerificationReport rep;
    MonoTime t0 = MonoTime.currTime;

    RobddArena arena;
    arena.reset();

    CompiledContractSlot[16] contracts;
    ushort totalHazard = BDD_ZERO;
    size_t numContracts = compileActiveContractsNogc(arena, snap, contracts, totalHazard);

    // Merge remote station's safety contracts if provided in `/api/bob/manifest`
    for (size_t si = 0; si < stationContracts.length && numContracts < contracts.length; ++si) {
        const auto sc = &stationContracts[si];
        if (sc.enabled == 0) continue;
        auto expr = cstrSlice(sc.hazardExpr.ptr, sc.hazardExpr.length);
        if (expr.length == 0) continue;
        auto scId = cstrSlice(sc.contractId.ptr, sc.contractId.length);
        bool dup = false;
        for (size_t k = 0; k < numContracts; ++k) {
            if (eqIgnoreCase(cstrSlice(contracts[k].contractId.ptr, contracts[k].contractId.length), scId)) {
                dup = true;
                break;
            }
        }
        if (dup) continue;
        ushort hb = compileBooleanFormulaNogc(arena, expr);
        if (hb == BDD_INVALID) continue;
        auto sl = &contracts[numContracts++];
        sl.valid     = true;
        sl.hazardBdd = hb;
        copyFixed(sl.contractId,   scId);
        copyFixed(sl.spokenHazard, cstrSlice(sc.spokenHazard.ptr, sc.spokenHazard.length));
        totalHazard = arena.bddOr(totalHazard, hb);
    }
    rep.hazardRoot = totalHazard;

    bool[MAX_BDD_VARS] touchedVar = false;
    ubyte actVar = 0xFF;
    bool  actLit = assertOn;
    mapTagClauseToBddLiteralNogc(arena, targetTag, "==", assertOn ? 1.0 : 0.0, true, actVar, actLit);

    ushort transBdd = BDD_ONE;
    if (actVar < MAX_BDD_VARS) {
        transBdd = arena.bddLit(actVar, actLit);
        touchedVar[actVar] = true;
    }
    for (ubyte v = 0; v < arena.numVars; ++v) {
        if (arena.vars[v].inUse && arena.vars[v].isControlledActuator && !touchedVar[v]) {
            transBdd = arena.bddAnd(transBdd, arena.bddLit(v, arena.vars[v].defaultSafeVal));
        }
    }

    rep.transitionRoot = transBdd;
    ushort inter = arena.bddAnd(transBdd, totalHazard);
    rep.intersectRoot        = inter;
    rep.guardedIntersectRoot = inter;
    rep.proofNodes           = arena.nodeCount;
    rep.proofUs              = cast(double)(MonoTime.currTime - t0).total!"nsecs" / 1000.0;

    if (arena.overflow || inter == BDD_INVALID) {
        rep.status = BddProofStatus.BDD_ARENA_OVERFLOW;
        copyFixed(rep.spokenExplanation, "Safety proof arena limit reached; schedule rule blocked.");
        copyFixed(rep.spokenPrompt,      "Safety proof arena limit reached; schedule rule blocked.");
        copyFixed(rep.displaySummary,    "ROBDD: BDD_ARENA_OVERFLOW — schedule rule blocked fail-safe.");
        return rep;
    }

    if (inter == BDD_ZERO) {
        rep.status = BddProofStatus.BDD_PROVEN_SAFE;
        copyFixed(rep.spokenExplanation, "Schedule rule verified safe against station contracts.");
        snprintf(rep.displaySummary.ptr, rep.displaySummary.length,
            "ROBDD: BDD_PROVEN_SAFE (intersect=BDD_ZERO, %u nodes, %.1f us)",
            rep.proofNodes, rep.proofUs);
        return rep;
    }

    rep.status = BddProofStatus.BDD_UNSAFE_BLOCKED;
    rep.numCounterexampleLits = arena.extractShortestSatPathNogc(inter, rep.counterexample);
    for (size_t ci = 0; ci < numContracts; ++ci) {
        if (!contracts[ci].valid) continue;
        if (arena.bddAnd(transBdd, contracts[ci].hazardBdd) != BDD_ZERO) {
            copyFixed(rep.violatedContractId, cstrSlice(contracts[ci].contractId.ptr, contracts[ci].contractId.length));
            copyFixed(rep.spokenExplanation,  cstrSlice(contracts[ci].spokenHazard.ptr, contracts[ci].spokenHazard.length));
            break;
        }
    }
    auto spk = cstrSlice(rep.spokenExplanation.ptr, rep.spokenExplanation.length);
    if (spk.length == 0) spk = "Unsafe: unguarded wall-clock schedule could energize hazard-governed hardware.";
    snprintf(rep.spokenPrompt.ptr, rep.spokenPrompt.length,
        "%.*s Schedule rule blocked by formal safety contract.",
        cast(int)spk.length, spk.ptr);
    snprintf(rep.displaySummary.ptr, rep.displaySummary.length,
        "[ROBDD BLOCKED — %.*s] %.*s (%u nodes, %.1f us)",
        cast(int)cstrSlice(rep.violatedContractId.ptr, rep.violatedContractId.length).length,
        rep.violatedContractId.ptr,
        cast(int)spk.length, spk.ptr, rep.proofNodes, rep.proofUs);
    return rep;
}
