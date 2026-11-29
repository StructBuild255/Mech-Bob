module bob.semantic_chunker;

// ============================================================================
// Mech-Bob v0.5.0 — Deterministic 3-Stage @nogc Semantic Role Chunker
//   Stage A: Mid-utterance self-correction ("no wait", "scratch that",
//            "cancel that", "actually", "i mean") & courtesy-scaffolding strip
//            (strictly preserving negations & safety inverters).
//   Stage B: Bottom-up fixed-capacity island tagging (SemanticSpan[32]):
//            SPAN_DURATION, SPAN_MEASURE (ShopRational), SPAN_DELTA_DIR,
//            SPAN_HINGE, SPAN_ENTITY (alias + stem + Double Metaphone),
//            SPAN_CMP, and SPAN_ACT.
//   Stage C: Order-free clause splitting, UNLESS polarity inversion,
//            RuleTier (PROMOTE_1KHZ_INTERLOCK vs EXEC_20HZ_WATCH) tagging,
//            compound AND/OR synthesis, and missing-slot detection.
//
// NASA POWER OF 10 INVARIANT:
//   100% @nogc nothrow hot path using fixed-capacity stack structs:
//   Token[64], SemanticSpan[32], ClauseCond[4], SemanticFrame (< 0.5 ms).
// ============================================================================

import core.stdc.string : memset;

import bob.abi : copyFixed, cstrSlice, eqIgnoreCase;
import bob.cartridge_db : CartridgeSnapshot, LexiconTargetRecord;
import bob.metaphone : MetaphoneKey, doubleMetaphone;
import bob.ontology : LiveGvlDirectory;
import bob.rational : ShopRational, parseShopExpression;
import bob.studio_bridge : BobStudioManifest;

private ShopRational parseRational64(const(char)[] raw, bool coerceHomophones) @nogc nothrow pure {
    ShopRational outRat;
    bool dummyPulses = false;
    if (!parseShopExpression(raw, coerceHomophones, outRat, dummyPulses)) {
        return ShopRational.invalid();
    }
    return outRat;
}

enum size_t MAX_SEM_TOKENS  = 64;
enum size_t MAX_SEM_SPANS   = 32;
enum size_t MAX_SEM_CLAUSES = 4;

enum SpanKind : ubyte {
    SPAN_NONE      = 0,
    SPAN_MEASURE   = 1,
    SPAN_DURATION  = 2,
    SPAN_DELTA_DIR = 3,
    SPAN_ENTITY    = 4,
    SPAN_ACT       = 5,
    SPAN_CMP       = 6,
    SPAN_HINGE     = 7
}

enum HingeSubKind : ubyte {
    NONE     = 0,
    IF_WHEN  = 1,
    UNLESS   = 2,
    PROHIBIT = 3,
    FOR_DUR  = 4,
    THEN_SEP = 5,
    AND_JOIN = 6,
    OR_JOIN  = 7
}

enum RuleTier : ubyte {
    NONE                   = 0,
    EXEC_20HZ_WATCH        = 1,
    PROMOTE_1KHZ_INTERLOCK = 2
}

enum FrameKind : ubyte {
    UNKNOWN = 0,
    COMMAND = 1,
    RULE    = 2,
    CANCEL  = 3
}

enum MissingSlotKind : ubyte {
    NONE                 = 0,
    TARGET_DIMENSION     = 1,
    RULE_THRESHOLD_ABOVE = 2,
    RULE_THRESHOLD_BELOW = 3
}

struct Token {
    char[32] text = 0;
    ubyte    len  = 0;
    ushort   startByte = 0;
    ushort   endByte   = 0;

    const(char)[] slice() const return @nogc nothrow pure {
        return text[0 .. len];
    }
}

struct SemanticSpan {
    SpanKind     kind     = SpanKind.SPAN_NONE;
    ubyte        tokStart = 0; // inclusive
    ubyte        tokEnd   = 0; // exclusive
    HingeSubKind hingeKind = HingeSubKind.NONE;
    int          signOrVal = 0;
    int          durationMs = 0;
    bool         needsRhs   = false;
    ShopRational ratVal;
    char[16]     subTag   = 0; // unit / comparator / targetKind
    char[64]     boundRef = 0; // canonical entity / atom / GVL tag
}

struct ClauseCond {
    bool         valid      = false;
    bool         hasRhs     = false;
    bool         inverted   = false;
    char[64]     lhsSource  = 0; // PROP:cpu_temp_c | GVL:IO.AIR_PRESSURE | ...
    char[8]      cmpOp      = 0; // >, >=, <, <=, ==, !=
    ShopRational rhsRat;
    double       rhsVal     = 0.0;
    double       hysteresis = 0.0;
    int          holdMs     = 0;
    char[16]     rhsUnit    = 0;
}

struct SemanticFrame {
    FrameKind                kind        = FrameKind.UNKNOWN;
    RuleTier                 ruleTier    = RuleTier.NONE;
    MissingSlotKind          missingSlot = MissingSlotKind.NONE;
    bool                     isCancel    = false;
    bool                     hadSelfCorrection = false;
    bool                     hadCourtesyStrip  = false;
    bool                     hadRevisionPrefix = false;
    bool                     hasProhibition    = false;
    bool                     hasUnless         = false;

    char[256]                normalizedUtterance = 0;
    ushort                   normalizedLen       = 0;

    Token[MAX_SEM_TOKENS]    tokens;
    ubyte                    numTokens = 0;

    SemanticSpan[MAX_SEM_SPANS] spans;
    ubyte                    numSpans  = 0;

    // Synthesized Command / Rule Action
    char[32]                 atomName     = 0; // move_abs, jog_bump, extend_cyl, retract_cyl, write_gvl, call_block, announce, disable_axis, enable_axis, block_motion
    char[64]                 targetEntity = 0; // BACKSTOP, MITER_CLAMP, IO.SPINDLE, Index_Kerf_Offset, ...
    char[16]                 targetKind   = 0; // AXIS, CYLINDER, GVL, PROP, CALL_BLOCK
    ShopRational             measure;
    bool                     hasMeasure   = false;
    char[16]                 measureUnit  = 0;
    int                      deltaSign    = 0; // -1, 0, +1
    int                      discreteVal  = -1; // 0 or 1 for binary shop verbs
    bool                     hasUnclaimedGarbage = false;
    char[128]                announceText = 0;

    // Synthesized Rule Clauses (up to 4 parsed, up to 2 evaluated in BobRulesEngine)
    ClauseCond[MAX_SEM_CLAUSES] clauses;
    ubyte                    numClauses = 0;
    char[8][3]               joinOps = 0; // "AND" or "OR" between clauses[i] and clauses[i+1]
    int                      globalHoldMs = 0;

    const(char)[] normalizedSlice() const return @nogc nothrow pure {
        return normalizedUtterance[0 .. normalizedLen];
    }
}

// ----------------------------------------------------------------------------
// Low-level @nogc ASCII & Token Helpers
// ----------------------------------------------------------------------------
private char asciiLower(char c) @nogc nothrow pure {
    return (c >= 'A' && c <= 'Z') ? cast(char)(c + 32) : c;
}

private bool isAlpha(char c) @nogc nothrow pure {
    return (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z');
}

private bool isDigit(char c) @nogc nothrow pure {
    return (c >= '0' && c <= '9');
}

private void setTok(ref Token t, const(char)[] s, ushort sb = 0, ushort eb = 0) @nogc nothrow pure {
    memset(t.text.ptr, 0, t.text.length);
    size_t n = s.length < (t.text.length - 1) ? s.length : (t.text.length - 1);
    for (size_t i = 0; i < n; ++i) {
        t.text[i] = asciiLower(s[i]);
    }
    t.text[n]   = '\0';
    t.len       = cast(ubyte)n;
    t.startByte = sb;
    t.endByte   = eb;
}

private bool tokEq(const ref Token t, const(char)[] lit) @nogc nothrow pure {
    return t.slice() == lit;
}

private void rebuildNormalizedString(ref SemanticFrame f) @nogc nothrow pure {
    memset(f.normalizedUtterance.ptr, 0, f.normalizedUtterance.length);
    size_t pos = 0;
    for (size_t i = 0; i < f.numTokens; ++i) {
        const(char)[] w = f.tokens[i].slice();
        if (w.length == 0) continue;
        if (pos > 0 && pos + 1 < f.normalizedUtterance.length) {
            f.normalizedUtterance[pos++] = ' ';
        }
        for (size_t k = 0; k < w.length && pos + 1 < f.normalizedUtterance.length; ++k) {
            f.normalizedUtterance[pos++] = w[k];
        }
    }
    f.normalizedUtterance[pos] = '\0';
    f.normalizedLen = cast(ushort)pos;
}

private size_t tokenizeNogc(const(char)[] raw, ref Token[MAX_SEM_TOKENS] outToks) @nogc nothrow pure {
    size_t nt = 0;
    size_t i  = 0;
    while (i < raw.length && nt < MAX_SEM_TOKENS) {
        // Skip whitespace and clause punctuation
        while (i < raw.length) {
            char c = raw[i];
            if (c == '>' || c == '<' || c == '=' || c == '!') break;
            if (isAlpha(c) || isDigit(c) || (c == '-' && i + 1 < raw.length && isDigit(raw[i + 1]))) break;
            ++i;
        }
        if (i >= raw.length) break;

        ushort sb = cast(ushort)(i <= ushort.max ? i : ushort.max);

        // Symbolic comparator operators: >=, <=, ==, !=, >, <
        if (raw[i] == '>' || raw[i] == '<' || raw[i] == '=' || raw[i] == '!') {
            if (i + 1 < raw.length && raw[i + 1] == '=') {
                setTok(outToks[nt++], raw[i .. i + 2], sb, cast(ushort)(i + 2));
                i += 2;
                continue;
            }
            if (raw[i] == '>' || raw[i] == '<') {
                setTok(outToks[nt++], raw[i .. i + 1], sb, cast(ushort)(i + 1));
                ++i;
                continue;
            }
            ++i;
            continue;
        }

        // Mixed hyphenated fraction like "24-1/2" -> emit "24" then "1/2"
        char[32] buf = 0;
        size_t bl = 0;
        while (i < raw.length) {
            char c = raw[i];
            if (c == '\'' && bl > 0 && i + 1 < raw.length && isAlpha(raw[i + 1])) {
                // Fold apostrophe in contractions ("don't" -> "dont")
                ++i;
                continue;
            }
            if (c == ',' && bl > 0 && isDigit(buf[bl - 1]) && i + 1 < raw.length && isDigit(raw[i + 1])) {
                // Fold thousands separator comma inside numbers ("300,000" -> "300000")
                ++i;
                continue;
            }
            if (c == '-' && bl > 0 && isDigit(buf[0]) && i + 1 < raw.length && isDigit(raw[i + 1])) {
                // Split "24-1/2" cleanly at '-'
                break;
            }
            bool okChar = isAlpha(c) || isDigit(c) || c == '_' ||
                          (c == '.' && bl > 0) ||
                          (c == ':' && bl > 0) ||
                          (c == '/' && bl > 0 && isDigit(buf[bl - 1])) ||
                          (c == '-' && bl == 0 && i + 1 < raw.length && isDigit(raw[i + 1]));
            if (!okChar) break;
            if (bl + 1 < buf.length) {
                buf[bl++] = asciiLower(c);
            }
            ++i;
        }
        // Strip trailing '.' if sentence period rather than GVL separator or decimal
        while (bl > 0 && buf[bl - 1] == '.') {
            --bl;
        }
        if (bl > 0 && nt < MAX_SEM_TOKENS) {
            setTok(outToks[nt++], buf[0 .. bl], sb, cast(ushort)(i <= ushort.max ? i : ushort.max));
        }
        if (i < raw.length && raw[i] == '-' && i + 1 < raw.length && isDigit(raw[i + 1])) {
            ++i; // advance past mixed-number '-' so next token reads "1/2"
        }
    }
    return nt;
}

private bool isClauseOrActionStarterWord(const(char)[] w) @nogc nothrow pure {
    return w == "move" || w == "index" || w == "send" || w == "set" || w == "go" ||
           w == "bump" || w == "nudge" || w == "jog" || w == "shave" || w == "take" || w == "add" ||
           w == "extend" || w == "retract" || w == "clamp" || w == "unclamp" || w == "close" || w == "open" ||
           w == "enable" || w == "arm" || w == "disable" || w == "disarm" || w == "home" ||
           w == "clear" || w == "reset" || w == "kill" || w == "shut" || w == "drop" ||
           w == "kick" || w == "fire" || w == "energize" || w == "deenergize" ||
           w == "warn" || w == "alert" || w == "announce" || w == "tell" || w == "notify" ||
           w == "block" || w == "prevent" || w == "run" || w == "call" || w == "invoke" ||
           w == "when" || w == "whenever" || w == "if" || w == "once" || w == "unless" ||
           w == "never" || w == "dont" || w == "do";
}

private bool isMeasureLikeWord(const(char)[] w) @nogc nothrow pure {
    if (w.length == 0) return false;
    if (isDigit(w[0]) || (w[0] == '-' && w.length > 1 && isDigit(w[1]))) return true;
    return w == "zero" || w == "oh" || w == "one" || w == "a" || w == "an" ||
           w == "two" || w == "too" || w == "three" || w == "four" || w == "fore" ||
           w == "five" || w == "six" || w == "seven" || w == "eight" || w == "ate" || w == "nine" ||
           w == "ten" || w == "eleven" || w == "twelve" || w == "thirteen" || w == "fourteen" ||
           w == "fifteen" || w == "sixteen" || w == "seventeen" || w == "eighteen" || w == "nineteen" ||
           w == "twenty" || w == "thirty" || w == "forty" || w == "fifty" || w == "sixty" ||
           w == "seventy" || w == "eighty" || w == "ninety" || w == "hundred" || w == "thousand" ||
           w == "and" || w == "point" || w == "half" || w == "halves" || w == "quarter" || w == "quarters" ||
           w == "fourth" || w == "fourths" || w == "eighth" || w == "eighths" ||
           w == "sixteenth" || w == "sixteenths" || w == "second" || w == "seconds" ||
           w == "minute" || w == "minutes" || w == "ms" || w == "millisecond" || w == "milliseconds" ||
           w == "inch" || w == "inches" || w == "foot" || w == "feet" || w == "ft" ||
           w == "thou" || w == "tenths" || w == "pulses" || w == "counts" || w == "steps" ||
           w == "revs" || w == "degrees" || w == "deg" || w == "mm" || w == "psi" ||
           w == "fahrenheit" || w == "celsius" || w == "mph" ||
           w == "plus" || w == "minus" || w == "of";
}

private bool isPrepBeforeMeasure(const(char)[] w) @nogc nothrow pure {
    return w == "to" || w == "at" || w == "past" || w == "above" || w == "over" ||
           w == "below" || w == "under" || w == "for";
}

// ----------------------------------------------------------------------------
// Stage A — Mid-Utterance Self-Correction & Polite Scaffolding Normalization
// ----------------------------------------------------------------------------
void normalizeStageANogc(const(char)[] raw, ref SemanticFrame f) @nogc nothrow pure {
    f.numTokens = cast(ubyte)tokenizeNogc(raw, f.tokens);

    // Strip leading wake prefix ("hey bob", "yo bob", "okay bob", "ok bob", "bob" unless "bob report")
    if (f.numTokens >= 2) {
        size_t drop = 0;
        const(char)[] w0 = f.tokens[0].slice();
        const(char)[] w1 = f.tokens[1].slice();
        if ((w0 == "hey" || w0 == "yo" || w0 == "okay" || w0 == "ok") && w1 == "bob") {
            drop = 2;
        } else if (w0 == "bob" && w1 != "report") {
            drop = 1;
        }
        if (drop > 0 && drop < f.numTokens) {
            size_t rem = f.numTokens - drop;
            for (size_t i = 0; i < rem; ++i) f.tokens[i] = f.tokens[i + drop];
            f.numTokens = cast(ubyte)rem;
        }
    }

    // 1. Mid-utterance self-correction repair loop (max 8 passes, NASA Power of 10 bounded)
    for (uint pass = 0; pass < 8; ++pass) {
        ptrdiff_t rStart = -1;
        size_t    rEnd   = 0;

        for (size_t i = 0; i < f.numTokens; ++i) {
            const(char)[] w0 = f.tokens[i].slice();
            const(char)[] w1 = (i + 1 < f.numTokens) ? f.tokens[i + 1].slice() : "";
            const(char)[] w2 = (i + 2 < f.numTokens) ? f.tokens[i + 2].slice() : "";

            if ((w0 == "no" || w0 == "wait") && w1 == "make" && (w2 == "it" || w2 == "that")) {
                rStart = cast(ptrdiff_t)i; rEnd = i + 3; break;
            }
            if (w0 == "no" && w1 == "wait") {
                rStart = cast(ptrdiff_t)i; rEnd = i + 2; break;
            }
            if ((w0 == "scratch" || w0 == "cancel") && (w1 == "that" || w1 == "it")) {
                rStart = cast(ptrdiff_t)i; rEnd = i + 2; break;
            }
            if (w0 == "i" && w1 == "mean") {
                rStart = cast(ptrdiff_t)i; rEnd = i + 2; break;
            }
            if (w0 == "actually" || w0 == "correction") {
                rStart = cast(ptrdiff_t)i; rEnd = i + 1; break;
            }
        }

        if (rStart < 0) break;
        f.hadSelfCorrection = true;

        // Trailing abort ("move backstop to 18 cancel that" / "... scratch that")
        if (rEnd >= f.numTokens) {
            f.isCancel  = true;
            f.kind      = FrameKind.CANCEL;
            f.numTokens = 0;
            rebuildNormalizedString(f);
            return;
        }

        // Optional "make that" / "make it" right after the repair marker ("actually make that 36 and a quarter")
        size_t afterIdx = rEnd;
        if (afterIdx + 2 <= f.numTokens &&
            f.tokens[afterIdx].slice() == "make" &&
            (f.tokens[afterIdx + 1].slice() == "that" || f.tokens[afterIdx + 1].slice() == "it")) {
            afterIdx += 2;
            f.hadRevisionPrefix = true;
        } else if (rStart == 0) {
            f.hadRevisionPrefix = true;
        }

        if (afterIdx >= f.numTokens) {
            f.isCancel  = true;
            f.kind      = FrameKind.CANCEL;
            f.numTokens = 0;
            rebuildNormalizedString(f);
            return;
        }

        if (rStart == 0) {
            // Leading "actually [make that] ..." -> keep post-marker tokens
            size_t rem = f.numTokens - afterIdx;
            for (size_t k = 0; k < rem; ++k) f.tokens[k] = f.tokens[afterIdx + k];
            f.numTokens = cast(ubyte)rem;
            continue;
        }

        // Check whether post-repair tokens contain any clause/action starter verb
        bool tailHasActionOrHinge = false;
        for (size_t k = afterIdx; k < f.numTokens; ++k) {
            const(char)[] wk = f.tokens[k].slice();
            if (isClauseOrActionStarterWord(wk)) {
                // Note: "for" is not in isClauseOrActionStarterWord; "to" is not; "go" only if not missing
                tailHasActionOrHinge = true;
                break;
            }
        }

        Token[MAX_SEM_TOKENS] merged;
        size_t nm = 0;

        if (tailHasActionOrHinge) {
            // Full phrase repair ("extend miter clamp scratch that retract miter clamp" -> "retract miter clamp")
            for (size_t k = afterIdx; k < f.numTokens && nm < MAX_SEM_TOKENS; ++k) {
                merged[nm++] = f.tokens[k];
            }
        } else {
            // Slot/measure repair ("move backstop to 24 no wait 24 and a half" -> "move backstop to 24 and a half")
            size_t keepEnd = cast(size_t)rStart;
            while (keepEnd > 0 && isMeasureLikeWord(f.tokens[keepEnd - 1].slice())) {
                // Do not strip axis index in "axis 0" or "slave 0" or "eth 0"
                if (keepEnd >= 2) {
                    const(char)[] prev = f.tokens[keepEnd - 2].slice();
                    if ((prev == "axis" || prev == "slave" || prev == "eth" || prev == "node") &&
                        isDigit(f.tokens[keepEnd - 1].slice()[0])) {
                        break;
                    }
                }
                --keepEnd;
            }
            // Deduplicate preposition if both prefix end and tail start carry one ("to 24 no wait to 25")
            if (keepEnd > 0 && isPrepBeforeMeasure(f.tokens[keepEnd - 1].slice()) &&
                isPrepBeforeMeasure(f.tokens[afterIdx].slice())) {
                --keepEnd;
            }
            for (size_t k = 0; k < keepEnd && nm < MAX_SEM_TOKENS; ++k) {
                merged[nm++] = f.tokens[k];
            }
            for (size_t k = afterIdx; k < f.numTokens && nm < MAX_SEM_TOKENS; ++k) {
                merged[nm++] = f.tokens[k];
            }
        }

        for (size_t k = 0; k < nm; ++k) f.tokens[k] = merged[k];
        f.numTokens = cast(ubyte)nm;
    }

    // 2. Strip zero-meaning polite scaffolding while strictly preserving negations/safety inverters
    //    ("never", "dont", "do not", "unless", "except", "without")
    Token[MAX_SEM_TOKENS] clean;
    size_t nc = 0;
    size_t idx = 0;
    while (idx < f.numTokens) {
        const(char)[] w0 = f.tokens[idx].slice();
        const(char)[] w1 = (idx + 1 < f.numTokens) ? f.tokens[idx + 1].slice() : "";
        const(char)[] w2 = (idx + 2 < f.numTokens) ? f.tokens[idx + 2].slice() : "";
        const(char)[] w3 = (idx + 3 < f.numTokens) ? f.tokens[idx + 3].slice() : "";
        const(char)[] w4 = (idx + 4 < f.numTokens) ? f.tokens[idx + 4].slice() : "";

        // "do me a favor and" (5)
        if (w0 == "do" && w1 == "me" && w2 == "a" && w3 == "favor" && w4 == "and") {
            f.hadCourtesyStrip = true;
            idx += 5;
            continue;
        }
        // "i need you to" / "we need you to" (4)
        if ((w0 == "i" || w0 == "we") && w1 == "need" && w2 == "you" && w3 == "to") {
            f.hadCourtesyStrip = true;
            idx += 4;
            continue;
        }
        // "could/would/can/will you please" (3)
        if ((w0 == "could" || w0 == "would" || w0 == "can" || w0 == "will") && w1 == "you" && w2 == "please") {
            f.hadCourtesyStrip = true;
            idx += 3;
            continue;
        }
        // "go ahead and" (3)
        if (w0 == "go" && w1 == "ahead" && w2 == "and") {
            f.hadCourtesyStrip = true;
            idx += 3;
            continue;
        }
        // "need you to" / "make sure to" / "make sure you" / "be sure to" (3)
        if ((w0 == "need" && w1 == "you" && w2 == "to") ||
            (w0 == "make" && w1 == "sure" && (w2 == "to" || w2 == "you")) ||
            (w0 == "be" && w1 == "sure" && w2 == "to")) {
            f.hadCourtesyStrip = true;
            idx += 3;
            continue;
        }
        // "please" / "kindly" (1)
        if (w0 == "please" || w0 == "kindly") {
            f.hadCourtesyStrip = true;
            idx += 1;
            continue;
        }
        // "make that <measure>" at start when revising an open slot
        if (idx == 0 && w0 == "make" && (w1 == "that" || w1 == "it") && idx + 2 < f.numTokens) {
            f.hadRevisionPrefix = true;
            idx += 2;
            continue;
        }

        clean[nc++] = f.tokens[idx++];
    }

    for (size_t k = 0; k < nc; ++k) f.tokens[k] = clean[k];
    f.numTokens = cast(ubyte)nc;
    rebuildNormalizedString(f);
}

// ----------------------------------------------------------------------------
// Stage B — Spoken Duration & ShopRational Measure Helpers (@nogc nothrow)
// ----------------------------------------------------------------------------
private bool parseDurationUnitScaleMs(const(char)[] w, out long scaleMs) @nogc nothrow pure {
    scaleMs = 0;
    if (w == "ms" || w == "millisecond" || w == "milliseconds" || w == "msec") {
        scaleMs = 1L;
        return true;
    }
    if (w == "second" || w == "seconds" || w == "sec" || w == "secs" || w == "s") {
        scaleMs = 1_000L;
        return true;
    }
    if (w == "minute" || w == "minutes" || w == "min" || w == "mins") {
        scaleMs = 60_000L;
        return true;
    }
    return false;
}

private void joinTokensToBuf(const(Token)[] toks, ref char[128] outBuf, out size_t outLen) @nogc nothrow pure {
    memset(outBuf.ptr, 0, outBuf.length);
    size_t p = 0;
    for (size_t i = 0; i < toks.length; ++i) {
        const(char)[] s = toks[i].slice();
        if (s.length == 0) continue;
        if (p > 0 && p + 1 < outBuf.length) outBuf[p++] = ' ';
        for (size_t k = 0; k < s.length && p + 1 < outBuf.length; ++k) {
            outBuf[p++] = s[k];
        }
    }
    outBuf[p] = '\0';
    outLen = p;
}

/// Parse natural spoken durations ("half a second" -> 500 ms, "a quarter second" -> 250 ms,
/// "two and a half seconds" -> 2500 ms, "a quarter minute" -> 15000 ms, "500 ms" -> 500 ms)
/// using exact ShopRational integer/rational arithmetic (`@nogc nothrow pure`).
bool parseSpokenDurationTokensNogc(const(Token)[] toks, out int outMs, out ShopRational outSecondsRat) @nogc nothrow pure {
    outMs = 0;
    outSecondsRat = ShopRational.invalid();
    if (toks.length == 0) return false;

    size_t s = 0;
    if (toks[0].slice() == "for" && toks.length >= 2) {
        s = 1;
    }
    if (toks.length - s < 2) return false;
    // Never swallow tokens across an internal "for" boundary ("under 70 for half a second")
    for (size_t k = s; k + 1 < toks.length; ++k) {
        if (toks[k].slice() == "for") return false;
    }

    long scaleMs = 0;
    if (!parseDurationUnitScaleMs(toks[$ - 1].slice(), scaleMs)) {
        return false;
    }

    const(Token)[] valToks = toks[s .. $ - 1];
    // Strip trailing "of a" / "a" after "half" or "quarter" ("half a second", "quarter of a second", "three quarters of a second")
    if (valToks.length >= 2 && (valToks[$ - 1].slice() == "a" || valToks[$ - 1].slice() == "an")) {
        if (valToks.length >= 3 && valToks[$ - 2].slice() == "of") {
            valToks = valToks[0 .. $ - 2];
        } else {
            const(char)[] prev = valToks[$ - 2].slice();
            if (prev == "half" || prev == "quarter") {
                valToks = valToks[0 .. $ - 1];
            }
        }
    }
    if (valToks.length == 0) return false;

    ShopRational qty = ShopRational.invalid();
    if (valToks.length == 1 && valToks[0].slice() == "half") {
        qty = ShopRational.make(1, 2);
    } else if (valToks.length == 1 && valToks[0].slice() == "quarter") {
        qty = ShopRational.make(1, 4);
    } else if (valToks.length == 2 && (valToks[0].slice() == "a" || valToks[0].slice() == "an" || valToks[0].slice() == "one") && valToks[1].slice() == "half") {
        qty = ShopRational.make(1, 2);
    } else if (valToks.length == 2 && (valToks[0].slice() == "a" || valToks[0].slice() == "an" || valToks[0].slice() == "one") && valToks[1].slice() == "quarter") {
        qty = ShopRational.make(1, 4);
    } else {
        char[128] numBuf = 0;
        size_t numLen = 0;
        joinTokensToBuf(valToks, numBuf, numLen);
        qty = parseRational64(numBuf[0 .. numLen], false);
    }

    if (!qty.valid || qty.num <= 0 || qty.den <= 0) return false;

    long msCalc = (qty.num * scaleMs) / qty.den;
    if (msCalc <= 0 || msCalc > 3_600_000L) return false;
    outMs = cast(int)msCalc;
    outSecondsRat = ShopRational.make(qty.num * scaleMs, qty.den * 1_000L);
    return true;
}

/// Public `@nogc nothrow pure` helper for direct unit tests ("half a second" -> 500).
bool parseSpokenDurationMsNogc(const(char)[] raw, out int outMs) @nogc nothrow pure {
    outMs = 0;
    Token[MAX_SEM_TOKENS] toks;
    size_t nt = tokenizeNogc(raw, toks);
    if (nt == 0) return false;
    ShopRational secRat;
    return parseSpokenDurationTokensNogc(toks[0 .. nt], outMs, secRat);
}

private bool isPhysicalUnitWord(const(char)[] w, out const(char)[] canonUnit) @nogc nothrow pure {
    canonUnit = "";
    if (w == "inch" || w == "inches" || w == "in")            { canonUnit = "inches";     return true; }
    if (w == "foot" || w == "feet" || w == "ft")              { canonUnit = "feet";       return true; }
    if (w == "thou" || w == "thousandth" || w == "thousandths" || w == "mil" || w == "mils") { canonUnit = "thou"; return true; }
    if (w == "tenth" || w == "tenths")                        { canonUnit = "tenths";     return true; }
    if (w == "pulse" || w == "pulses" || w == "count" || w == "counts" || w == "steps") { canonUnit = "pulses"; return true; }
    if (w == "rev" || w == "revs" || w == "revolution" || w == "revolutions") { canonUnit = "revs"; return true; }
    if (w == "degree" || w == "degrees" || w == "deg")        { canonUnit = "degrees";    return true; }
    if (w == "mm" || w == "millimeter" || w == "millimeters") { canonUnit = "mm";         return true; }
    if (w == "psi")                                           { canonUnit = "psi";        return true; }
    if (w == "fahrenheit" || w == "f")                        { canonUnit = "fahrenheit"; return true; }
    if (w == "celsius" || w == "c")                           { canonUnit = "celsius";    return true; }
    if (w == "mph")                                           { canonUnit = "mph";        return true; }
    return false;
}

private bool parseMeasureTokensNogc(const(Token)[] toks, bool coerceHomophones, out ShopRational outRat, out const(char)[] outUnit) @nogc nothrow pure {
    outRat  = ShopRational.invalid();
    outUnit = "";
    if (toks.length == 0) return false;

    // Reject bare articles/prepositions ("a", "an", "to", "for", "and", "of") with no actual number/denom
    if (toks.length == 1) {
        const(char)[] only = toks[0].slice();
        if (only == "a" || only == "an" || only == "to" || only == "for" || only == "and" || only == "of" || only == "in") {
            return false;
        }
    }

    const(Token)[] numPart = toks;
    const(char)[] trailingUnit = "";
    if (isPhysicalUnitWord(toks[$ - 1].slice(), trailingUnit)) {
        // Keep inches/feet/thou/tenths inside parseRational64 if needed, or scale explicitly for custom units
        if (trailingUnit == "psi" || trailingUnit == "degrees" || trailingUnit == "fahrenheit" ||
            trailingUnit == "celsius" || trailingUnit == "mph" || trailingUnit == "pulses" ||
            trailingUnit == "revs" || trailingUnit == "mm") {
            if (toks.length < 2) return false;
            numPart = toks[0 .. $ - 1];
        }
    }

    // Handle bare "a sixteenth" / "an eighth" / "a quarter" / "a half" cleanly
    char[128] buf = 0;
    size_t bl = 0;
    joinTokensToBuf(numPart, buf, bl);
    if (bl == 0) return false;

    ShopRational r = parseRational64(buf[0 .. bl], coerceHomophones);
    if (!r.valid) return false;

    if (trailingUnit == "mm") {
        // Exact 1 inch = 25.4 mm = 127 / 5 mm -> inches = mm * 5 / 127
        r = ShopRational.make(r.num * 5L, r.den * 127L);
    }
    outRat  = r;
    outUnit = trailingUnit.length ? trailingUnit : "inches";
    return true;
}

private void addSpan(ref SemanticFrame f, SemanticSpan sp) @nogc nothrow pure {
    if (f.numSpans < MAX_SEM_SPANS) {
        f.spans[f.numSpans++] = sp;
    }
}

private void markClaimed(ref bool[MAX_SEM_TOKENS] claimed, size_t s, size_t e) @nogc nothrow pure {
    for (size_t i = s; i < e && i < MAX_SEM_TOKENS; ++i) claimed[i] = true;
}

private bool anyClaimed(const ref bool[MAX_SEM_TOKENS] claimed, size_t s, size_t e) @nogc nothrow pure {
    for (size_t i = s; i < e && i < MAX_SEM_TOKENS; ++i) {
        if (claimed[i]) return true;
    }
    return false;
}

private void stemTokenNogc(const(char)[] src, ref char[32] outStem, out size_t outLen) @nogc nothrow pure {
    memset(outStem.ptr, 0, outStem.length);
    size_t n = src.length < 31 ? src.length : 31;
    for (size_t i = 0; i < n; ++i) outStem[i] = asciiLower(src[i]);
    if (n > 4 && outStem[n - 2] == 'e' && outStem[n - 1] == 's') {
        n -= 2;
    } else if (n > 3 && outStem[n - 1] == 's' && outStem[n - 2] != 's') {
        n -= 1;
    }
    outStem[n] = '\0';
    outLen = n;
}

private size_t countSpacesNogc(const(char)[] s) @nogc nothrow pure {
    size_t cnt = 0;
    for (size_t i = 0; i < s.length; ++i) {
        if (s[i] == ' ') ++cnt;
    }
    return cnt;
}

private bool isNonEntityGrammarWord(const(char)[] w) @nogc nothrow pure {
    if (w.length == 0) return true;
    if (isDigit(w[0]) || w[0] == '-' || w[0] == '>' || w[0] == '<' || w[0] == '=' || w[0] == '!') return true;
    return w == "move" || w == "index" || w == "send" || w == "set" || w == "bump" || w == "nudge" ||
           w == "jog" || w == "shave" || w == "take" || w == "add" || w == "plus" || w == "minus" ||
           w == "subtract" || w == "extend" || w == "retract" || w == "unclamp" || w == "close" || w == "open" ||
           w == "opens" || w == "closes" || w == "closed" || w == "makes" || w == "enable" || w == "arm" ||
           w == "disable" || w == "disarm" || w == "home" || w == "clear" || w == "reset" ||
           w == "kill" || w == "shut" || w == "drop" || w == "drops" || w == "kick" || w == "fire" ||
           w == "energize" || w == "deenergize" || w == "warn" || w == "alert" || w == "announce" ||
           w == "tell" || w == "notify" || w == "block" || w == "prevent" || w == "run" || w == "call" ||
           w == "climbs" || w == "climb" || w == "rises" || w == "rise" || w == "exceeds" || w == "exceed" ||
           w == "falls" || w == "fall" || w == "sags" || w == "sag" || w == "goes" || w == "turns" ||
           w == "is" || w == "are" || w == "past" || w == "above" || w == "over" || w == "below" ||
           w == "under" || w == "out" || w == "on" || w == "off" || w == "in" || w == "to" || w == "at" ||
           w == "for" || w == "by" || w == "with" || w == "from" || w == "of" || w == "and" || w == "or" ||
           w == "if" || w == "when" || w == "whenever" || w == "once" || w == "unless" || w == "except" ||
           w == "without" || w == "then" || w == "never" || w == "dont" || w == "not" || w == "let" ||
           w == "forward" || w == "back" || w == "backward" || w == "there" || w == "that" || w == "it";
}

private bool matchPhraseAliasOrMetaphoneNogc(const(char)[] candPhrase, const(char)[] targetAlias) @nogc nothrow pure {
    if (candPhrase.length == 0 || targetAlias.length == 0) return false;
    if (eqIgnoreCase(candPhrase, targetAlias)) return true;
    size_t cSp = countSpacesNogc(candPhrase);
    size_t tSp = countSpacesNogc(targetAlias);
    if (cSp > tSp + 1 || tSp > cSp + 1) return false;
    if (candPhrase.length > targetAlias.length + 3 || targetAlias.length > candPhrase.length + 3) return false;

    char[32] sA = 0, sB = 0;
    size_t lA = 0, lB = 0;
    stemTokenNogc(candPhrase, sA, lA);
    stemTokenNogc(targetAlias, sB, lB);
    if (lA >= 3 && lA == lB && sA[0 .. lA] == sB[0 .. lB]) return true;

    if (candPhrase.length >= 4 && targetAlias.length >= 4) {
        MetaphoneKey mkA = doubleMetaphone(candPhrase);
        MetaphoneKey mkB = doubleMetaphone(targetAlias);
        if (mkA.priSlice().length >= 3 && mkA.priSlice() == mkB.priSlice()) {
            return true;
        }
    }
    return false;
}

private bool normalizeGvlIdentifierWordsNogc(const(char)[] ident, ref char[64] outWords, out size_t outLen) @nogc nothrow pure {
    memset(outWords.ptr, 0, outWords.length);
    size_t p = 0;
    bool prevWasLower = false;
    for (size_t i = 0; i < ident.length && p + 2 < outWords.length; ++i) {
        char c = ident[i];
        if (c == '.' || c == '_' || c == '-') {
            if (p > 0 && outWords[p - 1] != ' ') outWords[p++] = ' ';
            prevWasLower = false;
            continue;
        }
        if (c >= 'A' && c <= 'Z') {
            if (prevWasLower && p > 0 && outWords[p - 1] != ' ') {
                outWords[p++] = ' ';
            }
            outWords[p++] = cast(char)(c + 32);
            prevWasLower = false;
        } else {
            outWords[p++] = asciiLower(c);
            prevWasLower = (c >= 'a' && c <= 'z');
        }
    }
    while (p > 0 && outWords[p - 1] == ' ') --p;
    outWords[p] = '\0';
    outLen = p;
    return p > 0;
}

private bool resolveEntityIslandNogc(
    const(char)[] phrase,
    const(CartridgeSnapshot)* cSnap,
    const(LiveGvlDirectory)* gvlDir,
    const(BobStudioManifest)* manifest,
    out char[16] kindOut,
    out char[64] refOut
) @nogc nothrow {
    memset(kindOut.ptr, 0, kindOut.length);
    memset(refOut.ptr,  0, refOut.length);
    if (phrase.length == 0) return false;

    // 1. Built-in PROP:* host, bus & weather telemetry entities
    if (phrase == "cpu temp" || phrase == "cpu temperature" || phrase == "processor temp" || phrase == "processor temperature") {
        copyFixed(kindOut, "PROP");
        copyFixed(refOut,  "PROP:cpu_temp_c");
        return true;
    }
    if (phrase == "outdoor temp" || phrase == "outdoor temperature" || phrase == "outside temp" || phrase == "outside temperature") {
        copyFixed(kindOut, "PROP");
        copyFixed(refOut,  "PROP:outdoor_temp_f");
        return true;
    }
    if (phrase == "wind gusts" || phrase == "wind gust") {
        copyFixed(kindOut, "PROP");
        copyFixed(refOut,  "PROP:wind_gust_mph");
        return true;
    }
    if (phrase == "wind speed" || phrase == "wind") {
        copyFixed(kindOut, "PROP");
        copyFixed(refOut,  "PROP:wind_mph");
        return true;
    }
    if (phrase == "nic carrier" || phrase == "network link" || phrase == "ethernet link") {
        copyFixed(kindOut, "PROP");
        copyFixed(refOut,  "PROP:nic_carrier");
        return true;
    }
    if (phrase == "ethercat" || phrase == "ethercat bus" || phrase == "ecat" || phrase == "ecat bus") {
        copyFixed(kindOut, "GVL");
        copyFixed(refOut,  "MOTION.ECAT.BusUp");
        return true;
    }

    // 2.BOB_CALLABLE Function Blocks from BobStudioManifest (exact, alias, stem, Double Metaphone)
    if (manifest !is null) {
        foreach (ref blk; manifest.callableBlocks) {
            char[64] normBlk = 0;
            size_t nbLen = 0;
            if (normalizeGvlIdentifierWordsNogc(blk.name, normBlk, nbLen)) {
                if (matchPhraseAliasOrMetaphoneNogc(phrase, normBlk[0 .. nbLen])) {
                    copyFixed(kindOut, "CALL_BLOCK");
                    copyFixed(refOut,  blk.name);
                    return true;
                }
            }
            // Check pipe-separated bob_spoken_alias
            size_t s = 0;
            for (size_t k = 0; k <= blk.bobSpokenAlias.length; ++k) {
                if (k == blk.bobSpokenAlias.length || blk.bobSpokenAlias[k] == '|') {
                    if (k > s) {
                        const(char)[] al = blk.bobSpokenAlias[s .. k];
                        while (al.length > 0 && al[0] == ' ') al = al[1 .. $];
                        while (al.length > 0 && al[$ - 1] == ' ') al = al[0 .. $ - 1];
                        if (matchPhraseAliasOrMetaphoneNogc(phrase, al)) {
                            copyFixed(kindOut, "CALL_BLOCK");
                            copyFixed(refOut,  blk.name);
                            return true;
                        }
                    }
                    s = k + 1;
                }
            }
        }

        // Exposed Mech-Studio GVL globals
        foreach (ref eg; manifest.exposedGlobals) {
            if (eqIgnoreCase(eg.bobExposure, "EXCLUDED")) continue;
            if (eqIgnoreCase(phrase, eg.key)) {
                copyFixed(kindOut, "GVL");
                copyFixed(refOut,  eg.key);
                return true;
            }
            char[64] normName = 0;
            size_t nnLen = 0;
            if (normalizeGvlIdentifierWordsNogc(eg.name, normName, nnLen) &&
                matchPhraseAliasOrMetaphoneNogc(phrase, normName[0 .. nnLen])) {
                copyFixed(kindOut, "GVL");
                copyFixed(refOut,  eg.key);
                return true;
            }
        }
    }

    // 3. Cartridge lexicon_targets (axes & pneumatic cylinders via alias, stem & Double Metaphone)
    if (cSnap !is null) {
        for (size_t i = 0; i < cSnap.numTargets; ++i) {
            const LexiconTargetRecord* t = &cSnap.targets[i];
            const(char)[] al  = cstrSlice(t.spokenAlias.ptr, t.spokenAlias.length);
            const(char)[] can = cstrSlice(t.canonicalName.ptr, t.canonicalName.length);
            const(char)[] spx = cstrSlice(t.studioAxisPrefix.ptr, t.studioAxisPrefix.length);
            if (matchPhraseAliasOrMetaphoneNogc(phrase, al) || eqIgnoreCase(phrase, can)) {
                bool isCyl = (spx.length >= 4 && eqIgnoreCase(spx[0 .. 4], "cyl."));
                copyFixed(kindOut, isCyl ? "CYLINDER" : "AXIS");
                copyFixed(refOut,  can);
                return true;
            }
        }
    }

    // Topological bench targets ("axis 0", "slave 0", "motor")
    if (phrase == "axis 0" || phrase == "axis zero" || phrase == "slave 0" || phrase == "slave zero") {
        copyFixed(kindOut, "AXIS");
        copyFixed(refOut,  "BACKSTOP");
        return true;
    }

    // 4. Live /dev/shm/mech_gvl directory match (exact key or normalized tag name)
    if (gvlDir !is null) {
        for (size_t i = 0; i < gvlDir.count; ++i) {
            const auto e = &gvlDir.entries[i];
            const(char)[] fk = cstrSlice(e.fullKey.ptr, e.fullKey.length);
            const(char)[] nm = cstrSlice(e.name.ptr, e.name.length);
            if (eqIgnoreCase(phrase, fk)) {
                copyFixed(kindOut, "GVL");
                copyFixed(refOut,  fk);
                return true;
            }
            if (phrase.length >= 4) {
                char[64] normNm = 0;
                size_t nl = 0;
                if (normalizeGvlIdentifierWordsNogc(nm, normNm, nl) &&
                    eqIgnoreCase(phrase, normNm[0 .. nl])) {
                    copyFixed(kindOut, "GVL");
                    copyFixed(refOut,  fk);
                    return true;
                }
            }
        }
    }

    // 5. Canonical shop I/O & equipment fallbacks (for standalone rules/interlocks before GVL creation)
    if (matchPhraseAliasOrMetaphoneNogc(phrase, "air pressure") || phrase == "shop air" || phrase == "line pressure") {
        copyFixed(kindOut, "GVL");
        copyFixed(refOut,  "IO.AIR_PRESSURE");
        return true;
    }
    if (matchPhraseAliasOrMetaphoneNogc(phrase, "spindle")) {
        copyFixed(kindOut, "GVL");
        copyFixed(refOut,  "IO.SPINDLE");
        return true;
    }
    if (matchPhraseAliasOrMetaphoneNogc(phrase, "miter clamp")) {
        copyFixed(kindOut, "CYLINDER");
        copyFixed(refOut,  "MITER_CLAMP");
        return true;
    }
    if (phrase == "coolant" || phrase == "coolant pump") {
        copyFixed(kindOut, "GVL");
        copyFixed(refOut,  "IO.COOLANT");
        return true;
    }
    if (phrase == "guard" || phrase == "guard door" || phrase == "safety guard") {
        copyFixed(kindOut, "GVL");
        copyFixed(refOut,  "IO.GUARD_OPEN");
        return true;
    }
    // Explicit single-token dotted GVL tag (e.g. "io.part_ready", "io.spindle_running") — never decimals like "70.5"!
    if (isAlpha(phrase[0]) && countSpacesNogc(phrase) == 0) {
        for (size_t i = 1; i + 1 < phrase.length; ++i) {
            if (phrase[i] == '.' && isAlpha(phrase[i + 1])) {
                char[64] up = 0;
                size_t ul = phrase.length < 63 ? phrase.length : 63;
                for (size_t k = 0; k < ul; ++k) {
                    char c = phrase[k];
                    up[k] = (c >= 'a' && c <= 'z') ? cast(char)(c - 32) : c;
                }
                copyFixed(kindOut, "GVL");
                copyFixed(refOut,  up[0 .. ul]);
                return true;
            }
        }
    }

    return false;
}

private bool utteranceHasRuleHingeWord(const(Token)[] toks) @nogc nothrow pure {
    for (size_t i = 0; i < toks.length; ++i) {
        const(char)[] w = toks[i].slice();
        if (w == "if" || w == "when" || w == "whenever" || w == "once" || w == "unless" || w == "without" || w == "except") {
            return true;
        }
        if ((w == "never" || w == "dont") && i + 1 < toks.length && (toks[i + 1].slice() == "let" || toks[i + 1].slice() == "allow")) {
            return true;
        }
        if (w == "do" && i + 2 < toks.length && toks[i + 1].slice() == "not" && (toks[i + 2].slice() == "let" || toks[i + 2].slice() == "allow")) {
            return true;
        }
    }
    return false;
}

private bool utteranceHasLinearMotionVerb(const(Token)[] toks) @nogc nothrow pure {
    for (size_t i = 0; i < toks.length; ++i) {
        const(char)[] w = toks[i].slice();
        if (w == "move" || w == "index" || w == "send" || w == "bump" || w == "nudge" || w == "jog" || w == "shave" || w == "take" || w == "add") {
            return true;
        }
    }
    return false;
}

// ----------------------------------------------------------------------------
// Stage B — Bottom-Up Island Tagging (`SemanticSpan[32]`, `@nogc nothrow`)
// ----------------------------------------------------------------------------
void tagIslandsStageBNogc(
    ref SemanticFrame f,
    const(CartridgeSnapshot)* cSnap,
    const(LiveGvlDirectory)* gvlDir,
    const(BobStudioManifest)* manifest
) @nogc nothrow {
    bool[MAX_SEM_TOKENS] claimed = false;
    size_t n = f.numTokens;
    if (n == 0) return;

    bool hasRuleHinge = utteranceHasRuleHingeWord(f.tokens[0 .. n]);
    bool hasLinMotion = utteranceHasLinearMotionVerb(f.tokens[0 .. n]);

    // 1. SPAN_DURATION (before SPAN_MEASURE so "half a second", "two and a half seconds",
    //    "a quarter minute", "500 ms" bind as durations while preserving 1/32" "thirty seconds"!)
    for (size_t end = n; end >= 2; --end) {
        long unitScale = 0;
        if (!parseDurationUnitScaleMs(f.tokens[end - 1].slice(), unitScale)) continue;
        if (claimed[end - 1]) continue;

        // Preserve 1/32" fraction ("three thirty seconds", "bump backstop for thirty seconds")
        if (unitScale == 1_000L && end >= 2 && f.tokens[end - 2].slice() == "thirty") {
            if (!hasRuleHinge && hasLinMotion) continue;
            if (end >= 3 && f.tokens[end - 3].slice() != "for" && !hasRuleHinge) continue;
        }

        size_t minStart = (end > 8) ? (end - 8) : 0;
        for (size_t start = minStart; start + 2 <= end; ++start) {
            if (anyClaimed(claimed, start, end)) continue;
            int durMs = 0;
            ShopRational secRat;
            if (parseSpokenDurationTokensNogc(f.tokens[start .. end], durMs, secRat)) {
                SemanticSpan sp;
                sp.kind       = SpanKind.SPAN_DURATION;
                sp.tokStart   = cast(ubyte)start;
                sp.tokEnd     = cast(ubyte)end;
                sp.durationMs = durMs;
                sp.ratVal     = secRat;
                copyFixed(sp.subTag, "ms");
                addSpan(f, sp);
                markClaimed(claimed, start, end);
                break;
            }
        }
    }

    // 2. SPAN_HINGE (Prohibitions, UNLESS, IF/WHEN, THEN — before measure so "once" or "for" hinges are crisp)
    for (size_t i = 0; i < n; ++i) {
        if (claimed[i]) continue;
        const(char)[] w0 = f.tokens[i].slice();
        const(char)[] w1 = (i + 1 < n) ? f.tokens[i + 1].slice() : "";
        const(char)[] w2 = (i + 2 < n) ? f.tokens[i + 2].slice() : "";

        if (w0 == "do" && w1 == "not" && (w2 == "let" || w2 == "allow") && !anyClaimed(claimed, i, i + 3)) {
            SemanticSpan sp;
            sp.kind = SpanKind.SPAN_HINGE; sp.hingeKind = HingeSubKind.PROHIBIT;
            sp.tokStart = cast(ubyte)i; sp.tokEnd = cast(ubyte)(i + 3);
            copyFixed(sp.boundRef, "PROHIBIT");
            addSpan(f, sp);
            markClaimed(claimed, i, i + 3);
            continue;
        }
        if ((w0 == "never" || w0 == "dont") && (w1 == "let" || w1 == "allow") && !anyClaimed(claimed, i, i + 2)) {
            SemanticSpan sp;
            sp.kind = SpanKind.SPAN_HINGE; sp.hingeKind = HingeSubKind.PROHIBIT;
            sp.tokStart = cast(ubyte)i; sp.tokEnd = cast(ubyte)(i + 2);
            copyFixed(sp.boundRef, "PROHIBIT");
            addSpan(f, sp);
            markClaimed(claimed, i, i + 2);
            continue;
        }
        if (w0 == "except" && (w1 == "when" || w1 == "if") && !anyClaimed(claimed, i, i + 2)) {
            SemanticSpan sp;
            sp.kind = SpanKind.SPAN_HINGE; sp.hingeKind = HingeSubKind.UNLESS;
            sp.tokStart = cast(ubyte)i; sp.tokEnd = cast(ubyte)(i + 2);
            copyFixed(sp.boundRef, "UNLESS");
            addSpan(f, sp);
            markClaimed(claimed, i, i + 2);
            continue;
        }
        if (w0 == "unless" || w0 == "without" || w0 == "except") {
            SemanticSpan sp;
            sp.kind = SpanKind.SPAN_HINGE; sp.hingeKind = HingeSubKind.UNLESS;
            sp.tokStart = cast(ubyte)i; sp.tokEnd = cast(ubyte)(i + 1);
            copyFixed(sp.boundRef, "UNLESS");
            addSpan(f, sp);
            markClaimed(claimed, i, i + 1);
            continue;
        }
        if (w0 == "if" || w0 == "when" || w0 == "whenever" || w0 == "once") {
            SemanticSpan sp;
            sp.kind = SpanKind.SPAN_HINGE; sp.hingeKind = HingeSubKind.IF_WHEN;
            sp.tokStart = cast(ubyte)i; sp.tokEnd = cast(ubyte)(i + 1);
            copyFixed(sp.boundRef, "IF");
            addSpan(f, sp);
            markClaimed(claimed, i, i + 1);
            continue;
        }
        if (w0 == "then") {
            SemanticSpan sp;
            sp.kind = SpanKind.SPAN_HINGE; sp.hingeKind = HingeSubKind.THEN_SEP;
            sp.tokStart = cast(ubyte)i; sp.tokEnd = cast(ubyte)(i + 1);
            copyFixed(sp.boundRef, "THEN");
            addSpan(f, sp);
            markClaimed(claimed, i, i + 1);
            continue;
        }
    }

    // 3. SPAN_ENTITY (axes, cylinders, PROP:*, exposed GVL tags & BOB_CALLABLE skills — 3..1 token greedy)
    for (size_t i = 0; i < n; ++i) {
        if (claimed[i]) continue;
        if (f.tokens[i].slice() == "the") continue; // skip article before noun
        if (isNonEntityGrammarWord(f.tokens[i].slice())) continue;

        bool matchedEnt = false;
        for (size_t len = 3; len >= 1; --len) {
            if (i + len > n) continue;
            if (anyClaimed(claimed, i, i + len)) continue;
            if (isNonEntityGrammarWord(f.tokens[i + len - 1].slice()) &&
                !(len == 2 && (f.tokens[i].slice() == "axis" || f.tokens[i].slice() == "slave"))) {
                if (len == 1) break;
                continue;
            }
            char[128] pbuf = 0;
            size_t pl = 0;
            joinTokensToBuf(f.tokens[i .. i + len], pbuf, pl);
            char[16] ek = 0;
            char[64] er = 0;
            if (resolveEntityIslandNogc(pbuf[0 .. pl], cSnap, gvlDir, manifest, ek, er)) {
                size_t claimStart = (i > 0 && !claimed[i - 1] && f.tokens[i - 1].slice() == "the") ? (i - 1) : i;
                SemanticSpan sp;
                sp.kind     = SpanKind.SPAN_ENTITY;
                sp.tokStart = cast(ubyte)claimStart;
                sp.tokEnd   = cast(ubyte)(i + len);
                copyFixed(sp.subTag,   cstrSlice(ek.ptr, ek.length));
                copyFixed(sp.boundRef, cstrSlice(er.ptr, er.length));
                addSpan(f, sp);
                markClaimed(claimed, claimStart, i + len);
                i = (i + len) - 1;
                matchedEnt = true;
                break;
            }
            if (len == 1) break;
        }
        cast(void)matchedEnt;
    }

    // 4. SPAN_MEASURE (greedy longest ShopRational + optional unit on unclaimed tokens)
    for (size_t i = 0; i < n; ++i) {
        if (claimed[i]) continue;
        const(char)[] wi = f.tokens[i].slice();
        // Keep leading signed delta words ("add", "plus", "minus", "subtract") outside SPAN_MEASURE so SPAN_DELTA_DIR tags them!
        if (wi == "add" || wi == "plus" || wi == "minus" || wi == "subtract") continue;
        // Skip leading "for" unless homophone "for thirty seconds" in linear motion
        if (wi == "for" && !(hasLinMotion && !hasRuleHinge && i + 2 < n && f.tokens[i + 1].slice() == "thirty")) {
            continue;
        }
        size_t maxEnd = (i + 8 <= n) ? (i + 8) : n;
        for (size_t end = maxEnd; end > i; --end) {
            if (anyClaimed(claimed, i, end)) continue;
            bool coerceHomo = hasLinMotion && !hasRuleHinge && (end - i >= 2);
            ShopRational mRat;
            const(char)[] mUnit;
            if (parseMeasureTokensNogc(f.tokens[i .. end], coerceHomo, mRat, mUnit)) {
                SemanticSpan sp;
                sp.kind     = SpanKind.SPAN_MEASURE;
                sp.tokStart = cast(ubyte)i;
                sp.tokEnd   = cast(ubyte)end;
                sp.ratVal   = mRat;
                copyFixed(sp.subTag, mUnit);
                addSpan(f, sp);
                markClaimed(claimed, i, end);
                i = end - 1;
                break;
            }
        }
    }

    // 5. Remaining logical AND / OR / FOR hinges (now that "24 and a half" is safely inside SPAN_MEASURE!)
    for (size_t i = 0; i < n; ++i) {
        if (claimed[i]) continue;
        const(char)[] w = f.tokens[i].slice();
        if (w == "and" || w == "or") {
            SemanticSpan sp;
            sp.kind      = SpanKind.SPAN_HINGE;
            sp.hingeKind = (w == "and") ? HingeSubKind.AND_JOIN : HingeSubKind.OR_JOIN;
            sp.tokStart  = cast(ubyte)i;
            sp.tokEnd    = cast(ubyte)(i + 1);
            copyFixed(sp.boundRef, w == "and" ? "AND" : "OR");
            addSpan(f, sp);
            markClaimed(claimed, i, i + 1);
        } else if (w == "for") {
            SemanticSpan sp;
            sp.kind      = SpanKind.SPAN_HINGE;
            sp.hingeKind = HingeSubKind.FOR_DUR;
            sp.tokStart  = cast(ubyte)i;
            sp.tokEnd    = cast(ubyte)(i + 1);
            copyFixed(sp.boundRef, "FOR");
            addSpan(f, sp);
            markClaimed(claimed, i, i + 1);
        }
    }

    // 6. SPAN_DELTA_DIR ("shave <M> off [of that]", "take <M> off", "bump forward <M>", "nudge back <M>", "add <M>")
    for (size_t sIdx = 0; sIdx < f.numSpans; ++sIdx) {
        if (f.spans[sIdx].kind != SpanKind.SPAN_MEASURE) continue;
        ubyte ms = f.spans[sIdx].tokStart;
        ubyte me = f.spans[sIdx].tokEnd;

        int dSign = 0;
        size_t claimL = ms;
        size_t claimR = me;

        if (ms >= 1 && !claimed[ms - 1]) {
            const(char)[] p1 = f.tokens[ms - 1].slice();
            const(char)[] p2 = (ms >= 2 && !claimed[ms - 2]) ? f.tokens[ms - 2].slice() : "";
            if (p1 == "shave" || p1 == "take" || p1 == "subtract" || p1 == "minus") {
                dSign  = -1;
                claimL = ms - 1;
            } else if (p1 == "back" || p1 == "backward") {
                dSign  = -1;
                claimL = (p2 == "bump" || p2 == "nudge" || p2 == "jog" || p2 == "move" || p2 == "step") ? (ms - 2) : (ms - 1);
            } else if (p1 == "forward") {
                dSign  = +1;
                claimL = (p2 == "bump" || p2 == "nudge" || p2 == "jog" || p2 == "move" || p2 == "step") ? (ms - 2) : (ms - 1);
            } else if (p1 == "add" || p1 == "plus" || p1 == "bump" || p1 == "nudge" || p1 == "jog") {
                dSign  = +1;
                claimL = ms - 1;
            }
        }
        // Trailing "off [of that | that | it]"
        if (me < n && !claimed[me] && f.tokens[me].slice() == "off") {
            if (dSign == 0) dSign = -1;
            claimR = me + 1;
            if (claimR < n && !claimed[claimR] && f.tokens[claimR].slice() == "of") {
                ++claimR;
            }
            if (claimR < n && (f.tokens[claimR].slice() == "that" || f.tokens[claimR].slice() == "it")) {
                ++claimR;
            }
        } else if (dSign != 0 && me + 1 < n && !claimed[me] && f.tokens[me].slice() == "to" &&
                   (f.tokens[me + 1].slice() == "that" || f.tokens[me + 1].slice() == "it")) {
            claimR = me + 2;
        }

        if (dSign != 0) {
            SemanticSpan dsp;
            dsp.kind      = SpanKind.SPAN_DELTA_DIR;
            dsp.tokStart  = cast(ubyte)claimL;
            dsp.tokEnd    = cast(ubyte)claimR;
            dsp.signOrVal = dSign;
            dsp.ratVal    = (dSign < 0) ? f.spans[sIdx].ratVal.neg() : f.spans[sIdx].ratVal;
            copyFixed(dsp.boundRef, "jog_bump");
            addSpan(f, dsp);
            markClaimed(claimed, claimL, ms);
            markClaimed(claimed, me, claimR);
        }
    }

    // 7. SPAN_CMP & SPAN_ACT on remaining unclaimed tokens
    for (size_t i = 0; i < n; ++i) {
        if (claimed[i]) continue;
        const(char)[] w0 = f.tokens[i].slice();
        const(char)[] w1 = (i + 1 < n && !claimed[i + 1]) ? f.tokens[i + 1].slice() : "";

        // Comparators first when in a rule or adjacent to an entity/measure
        // Binary state predicates ("drops out", "opens", "is open", "closes", "is closed", "closed", "makes", "turns on", "turns off")
        if (w0 == "drops" && w1 == "out") {
            SemanticSpan sp;
            sp.kind = SpanKind.SPAN_CMP; sp.tokStart = cast(ubyte)i; sp.tokEnd = cast(ubyte)(i + 2);
            sp.signOrVal = 0; sp.needsRhs = false; sp.ratVal = ShopRational.make(0, 1);
            copyFixed(sp.subTag, "=="); copyFixed(sp.boundRef, "==0");
            addSpan(f, sp); markClaimed(claimed, i, i + 2); ++i; continue;
        }
        if ((w0 == "is" && (w1 == "open" || w1 == "off" || w1 == "false")) ||
            (w0 == "turns" && w1 == "off") || (w0 == "goes" && w1 == "low")) {
            SemanticSpan sp;
            sp.kind = SpanKind.SPAN_CMP; sp.tokStart = cast(ubyte)i; sp.tokEnd = cast(ubyte)(i + 2);
            sp.signOrVal = 0; sp.needsRhs = false; sp.ratVal = ShopRational.make(0, 1);
            copyFixed(sp.subTag, "=="); copyFixed(sp.boundRef, "==0");
            addSpan(f, sp); markClaimed(claimed, i, i + 2); ++i; continue;
        }
        if ((w0 == "is" && (w1 == "closed" || w1 == "on" || w1 == "true" || w1 == "made")) ||
            (w0 == "turns" && w1 == "on") || (w0 == "goes" && w1 == "high")) {
            SemanticSpan sp;
            sp.kind = SpanKind.SPAN_CMP; sp.tokStart = cast(ubyte)i; sp.tokEnd = cast(ubyte)(i + 2);
            sp.signOrVal = 1; sp.needsRhs = false; sp.ratVal = ShopRational.make(1, 1);
            copyFixed(sp.subTag, "=="); copyFixed(sp.boundRef, "==1");
            addSpan(f, sp); markClaimed(claimed, i, i + 2); ++i; continue;
        }
        if (w0 == "opens") {
            SemanticSpan sp;
            sp.kind = SpanKind.SPAN_CMP; sp.tokStart = cast(ubyte)i; sp.tokEnd = cast(ubyte)(i + 1);
            sp.signOrVal = 0; sp.needsRhs = false; sp.ratVal = ShopRational.make(0, 1);
            copyFixed(sp.subTag, "=="); copyFixed(sp.boundRef, "==0");
            addSpan(f, sp); markClaimed(claimed, i, i + 1); continue;
        }
        if (w0 == "closes" || w0 == "closed" || w0 == "makes" || w0 == "trips" || w0 == "faults") {
            SemanticSpan sp;
            sp.kind = SpanKind.SPAN_CMP; sp.tokStart = cast(ubyte)i; sp.tokEnd = cast(ubyte)(i + 1);
            sp.signOrVal = 1; sp.needsRhs = false; sp.ratVal = ShopRational.make(1, 1);
            copyFixed(sp.subTag, "=="); copyFixed(sp.boundRef, "==1");
            addSpan(f, sp); markClaimed(claimed, i, i + 1); continue;
        }

        // Threshold comparators (>, >=, <, <=)
        if ((w0 == "climbs" || w0 == "climb" || w0 == "rises" || w0 == "rise" || w0 == "goes") &&
            (w1 == "past" || w1 == "above" || w1 == "over")) {
            SemanticSpan sp;
            sp.kind = SpanKind.SPAN_CMP; sp.tokStart = cast(ubyte)i; sp.tokEnd = cast(ubyte)(i + 2);
            sp.signOrVal = 1; sp.needsRhs = true; copyFixed(sp.subTag, ">");
            addSpan(f, sp); markClaimed(claimed, i, i + 2); ++i; continue;
        }
        if ((w0 == "greater" || w0 == "more") && w1 == "than") {
            SemanticSpan sp;
            sp.kind = SpanKind.SPAN_CMP; sp.tokStart = cast(ubyte)i; sp.tokEnd = cast(ubyte)(i + 2);
            sp.signOrVal = 1; sp.needsRhs = true; copyFixed(sp.subTag, ">");
            addSpan(f, sp); markClaimed(claimed, i, i + 2); ++i; continue;
        }
        if ((w0 == "falls" || w0 == "fall" || w0 == "drops" || w0 == "drop" || w0 == "sags" || w0 == "sag") &&
            (w1 == "below" || w1 == "under")) {
            SemanticSpan sp;
            sp.kind = SpanKind.SPAN_CMP; sp.tokStart = cast(ubyte)i; sp.tokEnd = cast(ubyte)(i + 2);
            sp.signOrVal = -1; sp.needsRhs = true; copyFixed(sp.subTag, "<");
            addSpan(f, sp); markClaimed(claimed, i, i + 2); ++i; continue;
        }
        if (w0 == "less" && w1 == "than") {
            SemanticSpan sp;
            sp.kind = SpanKind.SPAN_CMP; sp.tokStart = cast(ubyte)i; sp.tokEnd = cast(ubyte)(i + 2);
            sp.signOrVal = -1; sp.needsRhs = true; copyFixed(sp.subTag, "<");
            addSpan(f, sp); markClaimed(claimed, i, i + 2); ++i; continue;
        }
        if (w0 == "climbs" || w0 == "climb" || w0 == "rises" || w0 == "rise" ||
            w0 == "exceeds" || w0 == "exceed" || w0 == "above" || w0 == "over" || w0 == ">") {
            SemanticSpan sp;
            sp.kind = SpanKind.SPAN_CMP; sp.tokStart = cast(ubyte)i; sp.tokEnd = cast(ubyte)(i + 1);
            sp.signOrVal = 1; sp.needsRhs = true; copyFixed(sp.subTag, ">");
            addSpan(f, sp); markClaimed(claimed, i, i + 1); continue;
        }
        if (w0 == ">=") {
            SemanticSpan sp;
            sp.kind = SpanKind.SPAN_CMP; sp.tokStart = cast(ubyte)i; sp.tokEnd = cast(ubyte)(i + 1);
            sp.signOrVal = 1; sp.needsRhs = true; copyFixed(sp.subTag, ">=");
            addSpan(f, sp); markClaimed(claimed, i, i + 1); continue;
        }
        if (w0 == "falls" || w0 == "fall" || w0 == "drops" || w0 == "under" || w0 == "below" || w0 == "<") {
            SemanticSpan sp;
            sp.kind = SpanKind.SPAN_CMP; sp.tokStart = cast(ubyte)i; sp.tokEnd = cast(ubyte)(i + 1);
            sp.signOrVal = -1; sp.needsRhs = true; copyFixed(sp.subTag, "<");
            addSpan(f, sp); markClaimed(claimed, i, i + 1); continue;
        }
        if (w0 == "<=") {
            SemanticSpan sp;
            sp.kind = SpanKind.SPAN_CMP; sp.tokStart = cast(ubyte)i; sp.tokEnd = cast(ubyte)(i + 1);
            sp.signOrVal = -1; sp.needsRhs = true; copyFixed(sp.subTag, "<=");
            addSpan(f, sp); markClaimed(claimed, i, i + 1); continue;
        }
        if (w0 == "==" || w0 == "equals" || w0 == "reaches" || w0 == "hits") {
            SemanticSpan sp;
            sp.kind = SpanKind.SPAN_CMP; sp.tokStart = cast(ubyte)i; sp.tokEnd = cast(ubyte)(i + 1);
            sp.signOrVal = 0; sp.needsRhs = true; copyFixed(sp.subTag, "==");
            addSpan(f, sp); markClaimed(claimed, i, i + 1); continue;
        }

        // Shop Action Verbs (SPAN_ACT)
        if (w0 == "shut" && (w1 == "down" || w1 == "off")) {
            SemanticSpan sp;
            sp.kind = SpanKind.SPAN_ACT; sp.tokStart = cast(ubyte)i; sp.tokEnd = cast(ubyte)(i + 2);
            sp.signOrVal = 0; copyFixed(sp.boundRef, "write_off");
            addSpan(f, sp); markClaimed(claimed, i, i + 2); ++i; continue;
        }
        if (w0 == "turn" && w1 == "off") {
            SemanticSpan sp;
            sp.kind = SpanKind.SPAN_ACT; sp.tokStart = cast(ubyte)i; sp.tokEnd = cast(ubyte)(i + 2);
            sp.signOrVal = 0; copyFixed(sp.boundRef, "write_off");
            addSpan(f, sp); markClaimed(claimed, i, i + 2); ++i; continue;
        }
        if ((w0 == "kick" && w1 == "on") || (w0 == "fire" && w1 == "up") || (w0 == "turn" && w1 == "on")) {
            SemanticSpan sp;
            sp.kind = SpanKind.SPAN_ACT; sp.tokStart = cast(ubyte)i; sp.tokEnd = cast(ubyte)(i + 2);
            sp.signOrVal = 1; copyFixed(sp.boundRef, "write_on");
            addSpan(f, sp); markClaimed(claimed, i, i + 2); ++i; continue;
        }
        if ((w0 == "warn" || w0 == "alert" || w0 == "tell" || w0 == "notify") && w1 == "me") {
            SemanticSpan sp;
            sp.kind = SpanKind.SPAN_ACT; sp.tokStart = cast(ubyte)i; sp.tokEnd = cast(ubyte)(i + 2);
            sp.signOrVal = 1; copyFixed(sp.boundRef, "announce");
            addSpan(f, sp); markClaimed(claimed, i, i + 2); ++i; continue;
        }
        if (w0 == "go" && w1 == "to") {
            SemanticSpan sp;
            sp.kind = SpanKind.SPAN_ACT; sp.tokStart = cast(ubyte)i; sp.tokEnd = cast(ubyte)(i + 2);
            sp.signOrVal = 0; copyFixed(sp.boundRef, "move_abs");
            addSpan(f, sp); markClaimed(claimed, i, i + 2); ++i; continue;
        }
        if (w0 == "kill" || w0 == "drop" || w0 == "deenergize" || w0 == "disable" || w0 == "disarm") {
            SemanticSpan sp;
            sp.kind = SpanKind.SPAN_ACT; sp.tokStart = cast(ubyte)i; sp.tokEnd = cast(ubyte)(i + 1);
            sp.signOrVal = 0; copyFixed(sp.boundRef, (w0 == "disable" || w0 == "disarm") ? "disable_axis" : "write_off");
            addSpan(f, sp); markClaimed(claimed, i, i + 1); continue;
        }
        if (w0 == "fire" || w0 == "energize" || w0 == "enable" || w0 == "arm") {
            SemanticSpan sp;
            sp.kind = SpanKind.SPAN_ACT; sp.tokStart = cast(ubyte)i; sp.tokEnd = cast(ubyte)(i + 1);
            sp.signOrVal = 1; copyFixed(sp.boundRef, (w0 == "enable" || w0 == "arm") ? "enable_axis" : "write_on");
            addSpan(f, sp); markClaimed(claimed, i, i + 1); continue;
        }
        if (w0 == "extend" || w0 == "close") {
            SemanticSpan sp;
            sp.kind = SpanKind.SPAN_ACT; sp.tokStart = cast(ubyte)i; sp.tokEnd = cast(ubyte)(i + 1);
            sp.signOrVal = 1; copyFixed(sp.boundRef, "extend_cyl");
            addSpan(f, sp); markClaimed(claimed, i, i + 1); continue;
        }
        if (w0 == "retract" || w0 == "open" || w0 == "unclamp") {
            SemanticSpan sp;
            sp.kind = SpanKind.SPAN_ACT; sp.tokStart = cast(ubyte)i; sp.tokEnd = cast(ubyte)(i + 1);
            sp.signOrVal = 0; copyFixed(sp.boundRef, "retract_cyl");
            addSpan(f, sp); markClaimed(claimed, i, i + 1); continue;
        }
        if (w0 == "move" || w0 == "index" || w0 == "send" || w0 == "set") {
            SemanticSpan sp;
            sp.kind = SpanKind.SPAN_ACT; sp.tokStart = cast(ubyte)i; sp.tokEnd = cast(ubyte)(i + 1);
            sp.signOrVal = 0; copyFixed(sp.boundRef, "move_abs");
            addSpan(f, sp); markClaimed(claimed, i, i + 1); continue;
        }
        if (w0 == "bump" || w0 == "nudge" || w0 == "jog" || w0 == "shave" || w0 == "shift" || w0 == "step") {
            SemanticSpan sp;
            sp.kind = SpanKind.SPAN_ACT; sp.tokStart = cast(ubyte)i; sp.tokEnd = cast(ubyte)(i + 1);
            sp.signOrVal = (w0 == "shave") ? -1 : 1; copyFixed(sp.boundRef, "jog_bump");
            addSpan(f, sp); markClaimed(claimed, i, i + 1); continue;
        }
        if (w0 == "home") {
            SemanticSpan sp;
            sp.kind = SpanKind.SPAN_ACT; sp.tokStart = cast(ubyte)i; sp.tokEnd = cast(ubyte)(i + 1);
            sp.signOrVal = 0; copyFixed(sp.boundRef, "home_axis");
            addSpan(f, sp); markClaimed(claimed, i, i + 1); continue;
        }
        if (w0 == "warn" || w0 == "alert" || w0 == "announce") {
            SemanticSpan sp;
            sp.kind = SpanKind.SPAN_ACT; sp.tokStart = cast(ubyte)i; sp.tokEnd = cast(ubyte)(i + 1);
            sp.signOrVal = 1; copyFixed(sp.boundRef, "announce");
            addSpan(f, sp); markClaimed(claimed, i, i + 1); continue;
        }
        if (w0 == "block" || w0 == "prevent") {
            SemanticSpan sp;
            sp.kind = SpanKind.SPAN_ACT; sp.tokStart = cast(ubyte)i; sp.tokEnd = cast(ubyte)(i + 1);
            sp.signOrVal = 0; copyFixed(sp.boundRef, "block_motion");
            addSpan(f, sp); markClaimed(claimed, i, i + 1); continue;
        }
        if (w0 == "run" || w0 == "call" || w0 == "invoke") {
            SemanticSpan sp;
            sp.kind = SpanKind.SPAN_ACT; sp.tokStart = cast(ubyte)i; sp.tokEnd = cast(ubyte)(i + 1);
            sp.signOrVal = 1; copyFixed(sp.boundRef, "call_block");
            addSpan(f, sp); markClaimed(claimed, i, i + 1); continue;
        }
    }

    // Check if any unclaimed non-connector garbage token exists (so "move blargle to 10" or "move axis 0 to blargle" isn't treated as bare "Move the backstop"!)
    for (size_t i = 0; i < n; ++i) {
        if (claimed[i]) continue;
        const(char)[] w = f.tokens[i].slice();
        if (w == "the" || w == "to" || w == "at" || w == "by" || w == "with" || w == "on" || w == "in" || w == "from" || w == "of") {
            continue;
        }
        f.hasUnclaimedGarbage = true;
        break;
    }

    // Insertion-sort spans by tokStart so Stage C walks left-to-right deterministically
    for (size_t i = 1; i < f.numSpans; ++i) {
        SemanticSpan key = f.spans[i];
        size_t j = i;
        while (j > 0 && f.spans[j - 1].tokStart > key.tokStart) {
            f.spans[j] = f.spans[j - 1];
            --j;
        }
        f.spans[j] = key;
    }
}

// ----------------------------------------------------------------------------
// Stage C — Order-Free Clause Splitting, UNLESS Inversion & Rule Synthesis
// ----------------------------------------------------------------------------
private void invertClausePolarityNogc(ref ClauseCond c) @nogc nothrow pure {
    const(char)[] op = cstrSlice(c.cmpOp.ptr, c.cmpOp.length);
    c.inverted = !c.inverted;
    if (op == "==" && !c.rhsRat.valid) {
        c.rhsVal = (c.rhsVal != 0.0) ? 0.0 : 1.0;
        return;
    }
    if (op == "==" && (c.rhsVal == 0.0 || c.rhsVal == 1.0)) {
        c.rhsVal = (c.rhsVal == 1.0) ? 0.0 : 1.0;
        c.rhsRat = ShopRational.make(cast(long)c.rhsVal, 1);
        return;
    }
    if (op == "==")      copyFixed(c.cmpOp, "!=");
    else if (op == "!=") copyFixed(c.cmpOp, "==");
    else if (op == ">")  copyFixed(c.cmpOp, "<=");
    else if (op == ">=") copyFixed(c.cmpOp, "<");
    else if (op == "<")  copyFixed(c.cmpOp, ">=");
    else if (op == "<=") copyFixed(c.cmpOp, ">");
}

private void entityToRuleLhsNogc(const(char)[] entKind, const(char)[] entRef, ref char[64] outLhs) @nogc nothrow pure {
    memset(outLhs.ptr, 0, outLhs.length);
    if (entKind == "PROP") {
        copyFixed(outLhs, entRef);
        return;
    }
    if (entKind == "CYLINDER") {
        // Canonical reed-closed feedback tag for cylinder clamp conditions ("miter clamp is closed")
        enum string pfx = "GVL:CYL.";
        enum string sfx = ".Closed";
        size_t p = 0;
        foreach (char c; pfx) if (p + 1 < outLhs.length) outLhs[p++] = c;
        foreach (char c; entRef) if (p + 1 < outLhs.length) outLhs[p++] = c;
        foreach (char c; sfx) if (p + 1 < outLhs.length) outLhs[p++] = c;
        outLhs[p] = '\0';
        return;
    }
    if (entKind == "AXIS") {
        enum string pfx = "GVL:AXIS.";
        enum string sfx = ".ActualPos";
        size_t p = 0;
        foreach (char c; pfx) if (p + 1 < outLhs.length) outLhs[p++] = c;
        foreach (char c; entRef) if (p + 1 < outLhs.length) outLhs[p++] = c;
        foreach (char c; sfx) if (p + 1 < outLhs.length) outLhs[p++] = c;
        outLhs[p] = '\0';
        return;
    }
    // GVL tag -> ensure "GVL:" prefix
    if (entRef.length >= 4 && entRef[0 .. 4] == "GVL:") {
        copyFixed(outLhs, entRef);
    } else {
        size_t p = 0;
        foreach (char c; "GVL:") if (p + 1 < outLhs.length) outLhs[p++] = c;
        foreach (char c; entRef) if (p + 1 < outLhs.length) outLhs[p++] = c;
        outLhs[p] = '\0';
    }
}

private bool isBinaryCarrierOrBusLhs(const(char)[] lhs) @nogc nothrow pure {
    return lhs == "PROP:nic_carrier" || lhs == "PROP:ecat_bus_up" || lhs == "GVL:MOTION.ECAT.BusUp";
}

private void parseSingleCondRangeNogc(
    ref SemanticFrame f,
    ubyte tokLo,
    ubyte tokHi,
    bool invertUnless,
    ref ClauseCond outCond
) @nogc nothrow pure {
    outCond = ClauseCond.init;
    bool sawCmp = false;
    bool cmpNeedsRhs = false;

    for (size_t i = 0; i < f.numSpans; ++i) {
        const auto sp = &f.spans[i];
        if (sp.tokStart < tokLo || sp.tokEnd > tokHi) continue;

        if (sp.kind == SpanKind.SPAN_ENTITY && outCond.lhsSource[0] == '\0') {
            entityToRuleLhsNogc(
                cstrSlice(sp.subTag.ptr, sp.subTag.length),
                cstrSlice(sp.boundRef.ptr, sp.boundRef.length),
                outCond.lhsSource
            );
        } else if (sp.kind == SpanKind.SPAN_CMP && !sawCmp) {
            sawCmp = true;
            cmpNeedsRhs = sp.needsRhs;
            copyFixed(outCond.cmpOp, cstrSlice(sp.subTag.ptr, sp.subTag.length));
            if (!sp.needsRhs) {
                outCond.rhsRat = sp.ratVal;
                outCond.rhsVal = sp.ratVal.toDouble();
                outCond.hasRhs = true;
            }
        } else if (sp.kind == SpanKind.SPAN_MEASURE && !outCond.hasRhs) {
            outCond.rhsRat = sp.ratVal;
            outCond.rhsVal = sp.ratVal.toDouble();
            outCond.hasRhs = true;
            copyFixed(outCond.rhsUnit, cstrSlice(sp.subTag.ptr, sp.subTag.length));
        } else if (sp.kind == SpanKind.SPAN_DURATION) {
            outCond.holdMs = sp.durationMs;
            if (f.globalHoldMs == 0) f.globalHoldMs = sp.durationMs;
        }
    }

    const(char)[] lhs = cstrSlice(outCond.lhsSource.ptr, outCond.lhsSource.length);
    if (lhs.length == 0) return;

    // Binary carrier/bus "drops" ("when ethercat drops", "when link drops") needs no threshold
    if (sawCmp && cmpNeedsRhs && !outCond.hasRhs && isBinaryCarrierOrBusLhs(lhs) &&
        cstrSlice(outCond.cmpOp.ptr, outCond.cmpOp.length) == "<") {
        copyFixed(outCond.cmpOp, "==");
        outCond.rhsRat = ShopRational.make(0, 1);
        outCond.rhsVal = 0.0;
        outCond.hasRhs = true;
        cmpNeedsRhs    = false;
    }

    if (!sawCmp) {
        // Default bare boolean condition ("when IO.PART_READY and spindle is on") -> "== 1"
        copyFixed(outCond.cmpOp, "==");
        outCond.rhsRat = ShopRational.make(1, 1);
        outCond.rhsVal = 1.0;
        outCond.hasRhs = true;
    }

    // Convert Fahrenheit threshold on PROP:cpu_temp_c if operator explicitly said "fahrenheit"
    if (lhs == "PROP:cpu_temp_c" && outCond.hasRhs &&
        cstrSlice(outCond.rhsUnit.ptr, outCond.rhsUnit.length) == "fahrenheit") {
        outCond.rhsVal = (outCond.rhsVal - 32.0) * (5.0 / 9.0);
    }

    const(char)[] opStr = cstrSlice(outCond.cmpOp.ptr, outCond.cmpOp.length);
    if (opStr == ">" || opStr == ">=" || opStr == "<" || opStr == "<=") {
        outCond.hysteresis = (lhs == "PROP:cpu_temp_c" || lhs == "PROP:outdoor_temp_f") ? 1.0 : 0.5;
    }

    outCond.valid = true;
    if (invertUnless && outCond.hasRhs) {
        invertClausePolarityNogc(outCond);
    }
}

private void extractActionFromRangeNogc(ref SemanticFrame f, ubyte tokLo, ubyte tokHi) @nogc nothrow pure {
    bool sawDelta = false;
    for (size_t i = 0; i < f.numSpans; ++i) {
        const auto sp = &f.spans[i];
        if (sp.tokStart < tokLo || sp.tokEnd > tokHi) continue;

        if (sp.kind == SpanKind.SPAN_HINGE && sp.hingeKind == HingeSubKind.PROHIBIT) {
            f.hasProhibition = true;
        } else if (sp.kind == SpanKind.SPAN_ENTITY && f.targetEntity[0] == '\0') {
            copyFixed(f.targetKind,   cstrSlice(sp.subTag.ptr, sp.subTag.length));
            copyFixed(f.targetEntity, cstrSlice(sp.boundRef.ptr, sp.boundRef.length));
        } else if (sp.kind == SpanKind.SPAN_DELTA_DIR && !sawDelta) {
            sawDelta       = true;
            f.deltaSign    = sp.signOrVal;
            f.measure      = sp.ratVal;
            f.hasMeasure   = sp.ratVal.valid;
            copyFixed(f.atomName, "jog_bump");
        } else if (sp.kind == SpanKind.SPAN_ACT && f.atomName[0] == '\0') {
            copyFixed(f.atomName, cstrSlice(sp.boundRef.ptr, sp.boundRef.length));
            if (sp.signOrVal == 0 || sp.signOrVal == 1) {
                f.discreteVal = sp.signOrVal;
            }
        } else if (sp.kind == SpanKind.SPAN_MEASURE && !f.hasMeasure) {
            f.measure    = sp.ratVal;
            f.hasMeasure = sp.ratVal.valid;
            copyFixed(f.measureUnit, cstrSlice(sp.subTag.ptr, sp.subTag.length));
        } else if (sp.kind == SpanKind.SPAN_DURATION && f.globalHoldMs == 0) {
            f.globalHoldMs = sp.durationMs;
        }
    }

    const(char)[] act = cstrSlice(f.atomName.ptr, f.atomName.length);
    const(char)[] tk  = cstrSlice(f.targetKind.ptr, f.targetKind.length);

    if (f.hasProhibition) {
        copyFixed(f.atomName, "block_motion");
        f.discreteVal = 0;
        return;
    }
    if (tk == "CALL_BLOCK" && (act.length == 0 || act == "call_block")) {
        copyFixed(f.atomName, "call_block");
        return;
    }
    if (act == "write_off") {
        if (tk == "AXIS") {
            copyFixed(f.atomName, "disable_axis");
        } else if (tk == "CYLINDER") {
            copyFixed(f.atomName, "retract_cyl");
        } else {
            copyFixed(f.atomName, "write_gvl");
        }
        f.discreteVal = 0;
    } else if (act == "write_on") {
        if (tk == "AXIS") {
            copyFixed(f.atomName, "enable_axis");
        } else if (tk == "CYLINDER") {
            copyFixed(f.atomName, "extend_cyl");
        } else {
            copyFixed(f.atomName, "write_gvl");
        }
        f.discreteVal = 1;
    } else if (act == "announce") {
        // Capture trailing spoken text after "announce" / "warn me" if present
        for (size_t i = 0; i < f.numSpans; ++i) {
            const auto sp = &f.spans[i];
            if (sp.tokStart >= tokLo && sp.tokEnd <= tokHi && sp.kind == SpanKind.SPAN_ACT) {
                if (sp.tokEnd < tokHi) {
                    size_t nl = 0;
                    joinTokensToBuf(f.tokens[sp.tokEnd .. tokHi], f.announceText, nl);
                }
                break;
            }
        }
    }
}

void synthesizeFrameStageCNogc(ref SemanticFrame f) @nogc nothrow pure {
    if (f.isCancel) {
        f.kind = FrameKind.CANCEL;
        return;
    }
    if (f.numTokens == 0) return;

    // Locate primary condition-introducing hinge (IF_WHEN or UNLESS) and any PROHIBIT hinge
    ptrdiff_t condHingeSpanIdx = -1;
    for (size_t i = 0; i < f.numSpans; ++i) {
        if (f.spans[i].kind != SpanKind.SPAN_HINGE) continue;
        auto hk = f.spans[i].hingeKind;
        if (hk == HingeSubKind.PROHIBIT) {
            f.hasProhibition = true;
        } else if ((hk == HingeSubKind.IF_WHEN || hk == HingeSubKind.UNLESS) && condHingeSpanIdx < 0) {
            condHingeSpanIdx = cast(ptrdiff_t)i;
            if (hk == HingeSubKind.UNLESS) f.hasUnless = true;
        }
    }

    // ------------------------------------------------------------------------
    // Branch 1: Rule / Interlock Frame (Condition-First OR Action-First!)
    // ------------------------------------------------------------------------
    if (condHingeSpanIdx >= 0) {
        f.kind = FrameKind.RULE;
        const auto hSpan = f.spans[cast(size_t)condHingeSpanIdx];

        ubyte condLo = 0, condHi = 0;
        ubyte actLo  = 0, actHi  = 0;

        if (hSpan.tokStart == 0) {
            // Condition-First: "When air pressure drops under 70 for half a second, kill the spindle"
            // Split at explicit THEN_SEP or at the first SPAN_ACT / PROHIBIT after the condition entity/comparator!
            ubyte splitTok = f.numTokens;
            for (size_t i = cast(size_t)condHingeSpanIdx + 1; i < f.numSpans; ++i) {
                const auto sp = &f.spans[i];
                if (sp.kind == SpanKind.SPAN_HINGE && sp.hingeKind == HingeSubKind.THEN_SEP) {
                    splitTok = sp.tokStart;
                    break;
                }
                if ((sp.kind == SpanKind.SPAN_ACT ||
                    (sp.kind == SpanKind.SPAN_HINGE && sp.hingeKind == HingeSubKind.PROHIBIT)) &&
                    sp.tokStart > hSpan.tokEnd) {
                    splitTok = sp.tokStart;
                    break;
                }
            }
            condLo = hSpan.tokEnd;
            condHi = splitTok;
            actLo  = (splitTok < f.numTokens && f.tokens[splitTok].slice() == "then") ? cast(ubyte)(splitTok + 1) : splitTok;
            actHi  = f.numTokens;
        } else {
            // Action-First: "Kill the spindle if air pressure falls below 70 for 500 ms"
            //               "Don't let the backstop move unless the miter clamp is closed"
            actLo  = 0;
            actHi  = hSpan.tokStart;
            condLo = hSpan.tokEnd;
            condHi = f.numTokens;
        }

        extractActionFromRangeNogc(f, actLo, actHi);

        // Split [condLo .. condHi] across logical AND_JOIN / OR_JOIN spans into up to 4 ClauseConds
        ubyte segStart = condLo;
        for (size_t i = 0; i < f.numSpans && f.numClauses < MAX_SEM_CLAUSES; ++i) {
            const auto sp = &f.spans[i];
            if (sp.tokStart < condLo || sp.tokEnd > condHi) continue;
            if (sp.kind == SpanKind.SPAN_HINGE &&
                (sp.hingeKind == HingeSubKind.AND_JOIN || sp.hingeKind == HingeSubKind.OR_JOIN)) {
                ClauseCond cc;
                parseSingleCondRangeNogc(f, segStart, sp.tokStart, f.hasUnless, cc);
                if (cc.valid) {
                    if (f.numClauses < 3) {
                        copyFixed(f.joinOps[f.numClauses], sp.hingeKind == HingeSubKind.AND_JOIN ? "AND" : "OR");
                    }
                    f.clauses[f.numClauses++] = cc;
                }
                segStart = sp.tokEnd;
            }
        }
        if (segStart < condHi && f.numClauses < MAX_SEM_CLAUSES) {
            ClauseCond lastCc;
            parseSingleCondRangeNogc(f, segStart, condHi, f.hasUnless, lastCc);
            if (lastCc.valid) {
                f.clauses[f.numClauses++] = lastCc;
            }
        }

        // Propagate trailing duration ("... for 500 ms" / "... for half a second") across clauses
        if (f.globalHoldMs > 0 && f.numClauses > 0 && f.clauses[0].holdMs == 0) {
            f.clauses[0].holdMs = f.globalHoldMs;
        } else if (f.numClauses > 0 && f.clauses[0].holdMs > 0 && f.globalHoldMs == 0) {
            f.globalHoldMs = f.clauses[0].holdMs;
        }

        // Classify RuleTier: equipment-protection prohibitions promote to Mech-Studio 1 kHz interlock;
        // reactive watches & supervisory callouts run in BobRulesEngine (20 Hz).
        const(char)[] actName = cstrSlice(f.atomName.ptr, f.atomName.length);
        const(char)[] tgtKind = cstrSlice(f.targetKind.ptr, f.targetKind.length);
        if (f.hasProhibition || actName == "block_motion" ||
            (f.hasUnless && tgtKind == "AXIS" && (actName == "move_abs" || actName == "jog_bump" || actName == "enable_axis"))) {
            f.ruleTier = RuleTier.PROMOTE_1KHZ_INTERLOCK;
            if (actName != "block_motion") {
                copyFixed(f.atomName, "block_motion");
                f.discreteVal = 0;
            }
        } else {
            f.ruleTier = RuleTier.EXEC_20HZ_WATCH;
        }

        // Detect missing rule threshold ("Warn me if CPU temp climbs", "Kill spindle if air pressure drops")
        if (f.numClauses == 1 && !f.clauses[0].hasRhs) {
            const(char)[] op0 = cstrSlice(f.clauses[0].cmpOp.ptr, f.clauses[0].cmpOp.length);
            if (op0 == "<" || op0 == "<=") {
                f.missingSlot = MissingSlotKind.RULE_THRESHOLD_BELOW;
            } else {
                f.missingSlot = MissingSlotKind.RULE_THRESHOLD_ABOVE;
            }
        }
        return;
    }

    // ------------------------------------------------------------------------
    // Branch 2: Order-Free Direct / Target-First / Partial Command Frame
    // ------------------------------------------------------------------------
    extractActionFromRangeNogc(f, 0, f.numTokens);
    const(char)[] act = cstrSlice(f.atomName.ptr, f.atomName.length);
    const(char)[] tgt = cstrSlice(f.targetEntity.ptr, f.targetEntity.length);
    const(char)[] tk  = cstrSlice(f.targetKind.ptr, f.targetKind.length);

    if (act.length > 0 || (tgt.length > 0 && f.deltaSign != 0 && f.hasMeasure)) {
        f.kind = FrameKind.COMMAND;
        if (act.length == 0 && f.deltaSign != 0) {
            copyFixed(f.atomName, "jog_bump");
        }
        // Detect missing motion dimension ("Move the backstop", "Index the backstop")
        // Only when target is a valid AXIS, no measure, no "there"/"that" pronoun, and zero garbage words!
        bool hasAnaphoraWord = false;
        for (size_t k = 0; k < f.numTokens; ++k) {
            const(char)[] w = f.tokens[k].slice();
            if (w == "there" || w == "that" || w == "it") { hasAnaphoraWord = true; break; }
        }
        if ((cstrSlice(f.atomName.ptr, f.atomName.length) == "move_abs") &&
            tk == "AXIS" && tgt.length > 0 && !f.hasMeasure &&
            !hasAnaphoraWord && !f.hasUnclaimedGarbage) {
            f.missingSlot = MissingSlotKind.TARGET_DIMENSION;
        }
    }
}

/// Top-level 3-stage `@nogc nothrow` entry point (`< 0.5 ms` on Goldmont Atom E3930).
SemanticFrame parseSemanticFrameNogc(
    const(char)[] raw,
    const(CartridgeSnapshot)* cSnap = null,
    const(LiveGvlDirectory)* gvlDir = null,
    const(BobStudioManifest)* manifest = null
) @nogc nothrow {
    SemanticFrame frame;
    normalizeStageANogc(raw, frame);
    if (frame.isCancel || frame.numTokens == 0) {
        return frame;
    }
    tagIslandsStageBNogc(frame, cSnap, gvlDir, manifest);
    synthesizeFrameStageCNogc(frame);
    return frame;
}
