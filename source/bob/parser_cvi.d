module bob.parser_cvi;

// ============================================================================
// Mech-Bob v0.2.0 — Layer 1 @nogc High-Precision Action, Math & Batch Parser
// Preserves all 5 Shop-Floor UX Mechanics and hands informational, telemetry,
// GVL tag, diagnostic, and hardware manual questions cleanly to Layer 2 Ontology.
// ============================================================================

import bob.abi : copyFixed, cstrSlice, eqIgnoreCase;
import bob.cartridge_db : CartridgeSnapshot, LexiconTargetRecord, LexiconVerbRecord;
import bob.metaphone : doubleMetaphone, metaphoneMatches, MetaphoneKey;
import bob.rational : ShopRational, MotionUnitKind, parseShopExpression,
    parseShopExpressionWithUnit, parseShopExpressionWithUnitAnaphoric;
import bob.semantic_chunker : SemanticFrame, FrameKind, MissingSlotKind,
    normalizeStageANogc, parseSemanticFrameNogc;
import bob.session_state : SpeakerSession, DialogState;

enum EndpointRuleMs : uint {
    COMPLETE_CLOSE_MS   = 250,
    TAPE_CONNECTOR_HOLD = 1200
}

enum ParsedKind : ubyte {
    NONE                    = 0, // Delegate to Layer 2 Ontology & Layer 3 Grounding
    CANCELLED               = 1,
    CONFIRM_YES             = 2,
    CONFIRM_NO              = 3,
    ACTION_ATOM             = 4,
    TRIANGLE_CALC           = 5,
    CLARIFY_NEEDED          = 6,
    CLARIFY_ANSWER          = 7,
    TEACH_START             = 8,
    TEACH_END               = 9,
    NEXT_BATCH_CUT          = 10,
    MEMORY_EXPIRED          = 11,
    UNKNOWN_TARGET_FOR_VERB = 12,
    INVALID_MOTION_VALUE    = 13,
    PREV_BATCH_CUT          = 14,
    BATCH_STATUS            = 15,
    CLEAR_BATCH             = 16,
    INDEX_NEXT_CUT          = 17,
    RECALL_LAST_VALUE       = 18,
    MISSING_TARGET_SLOT     = 19
}

struct ParsedUtterance {
    ParsedKind     kind = ParsedKind.NONE;
    char[24]       atomName = 0;
    char[24]       targetName = 0;
    int            directionSign = 0;
    ShopRational   valueInches;
    bool           hasValue = false;
    bool           valueIsPulses = false;
    MotionUnitKind motionUnit = MotionUnitKind.INCHES;

    ShopRational triLegA;
    ShopRational triLegB;

    ShopRational batchStock;
    ShopRational batchTrim;
    ShopRational batchKerf;
    ShopRational batchPart;

    char         calPointLabel = 0;
    long         calPulses = 0;
    ShopRational calTapeInches;

    char[32]     macroName = 0;
    char[32]     unknownSymbol = 0;
    char[256]    cleanedText = 0;
}

size_t splitCleanWords(const(char)[] s, ref const(char)[][64] outWords) @nogc nothrow pure {
    size_t n = 0;
    size_t i = 0;
    while (i < s.length && n < outWords.length) {
        while (i < s.length) {
            char c = s[i];
            if (c == ' ' || c == '\t' || c == '\r' || c == '\n' || c == ',' || c == '?' || c == '!' || c == ';') {
                ++i;
            } else {
                break;
            }
        }
        if (i >= s.length) break;
        size_t start = i;
        while (i < s.length) {
            char c = s[i];
            if (c == ',' && i > start && s[i - 1] >= '0' && s[i - 1] <= '9' &&
                i + 1 < s.length && s[i + 1] >= '0' && s[i + 1] <= '9') {
                ++i;
                continue;
            }
            if (c == ' ' || c == '\t' || c == '\r' || c == '\n' || c == ',' || c == '?' || c == '!' || c == ';') {
                break;
            }
            ++i;
        }
        auto tok = s[start .. i];
        if (tok.length > 1 && tok[$ - 1] == '.') {
            tok = tok[0 .. $ - 1];
        }
        if (tok.length > 0) outWords[n++] = tok;
    }
    return n;
}

private size_t joinWordsInto(const(char)[][] words, ref char[256] dst) @nogc nothrow pure {
    size_t p = 0;
    for (size_t i = 0; i < words.length && p + 1 < dst.length; ++i) {
        if (i > 0 && p + 1 < dst.length) dst[p++] = ' ';
        foreach (ch; words[i]) {
            if (p + 1 < dst.length) dst[p++] = ch;
        }
    }
    dst[p] = 0;
    return p;
}

// ----------------------------------------------------------------------------
// Mechanic 3: Tape-Measure Pause Rule (1200 ms vs 250 ms)
// ----------------------------------------------------------------------------
uint computeEndpointHoldMs(const(char)[] partialTranscript) @nogc nothrow pure {
    const(char)[][64] words;
    size_t nw = splitCleanWords(partialTranscript, words);
    if (nw == 0) return EndpointRuleMs.COMPLETE_CLOSE_MS;

    auto last = words[nw - 1];
    if (eqIgnoreCase(last, "and")     || eqIgnoreCase(last, "plus")    ||
        eqIgnoreCase(last, "minus")   || eqIgnoreCase(last, "divided") ||
        eqIgnoreCase(last, "by")      || eqIgnoreCase(last, "to")      ||
        eqIgnoreCase(last, "of")      || eqIgnoreCase(last, "point")   ||
        eqIgnoreCase(last, "over")    || eqIgnoreCase(last, "times")   ||
        eqIgnoreCase(last, "thirty")  || eqIgnoreCase(last, "sixty")   ||
        eqIgnoreCase(last, "wait")    || eqIgnoreCase(last, "actually")) {
        return EndpointRuleMs.TAPE_CONNECTOR_HOLD;
    }
    return EndpointRuleMs.COMPLETE_CLOSE_MS;
}

// ----------------------------------------------------------------------------
// Mechanic 1: Mid-Sentence Self-Correction
// ----------------------------------------------------------------------------
private bool isCorrectionMarker(const(char)[][] w, size_t idx, out size_t markerLen, out bool isHardCancel) @nogc nothrow pure {
    markerLen    = 0;
    isHardCancel = false;
    if (idx >= w.length) return false;
    if (eqIgnoreCase(w[idx], "actually") || eqIgnoreCase(w[idx], "correction")) {
        markerLen = 1;
        return true;
    }
    if (idx + 1 < w.length) {
        if (eqIgnoreCase(w[idx], "no") && eqIgnoreCase(w[idx + 1], "wait")) {
            markerLen = 2;
            return true;
        }
        if (eqIgnoreCase(w[idx], "scratch") && eqIgnoreCase(w[idx + 1], "that")) {
            markerLen    = 2;
            isHardCancel = true;
            return true;
        }
        if (eqIgnoreCase(w[idx], "cancel") && eqIgnoreCase(w[idx + 1], "that")) {
            markerLen    = 2;
            isHardCancel = true;
            return true;
        }
    }
    return false;
}

private bool isNumberishWord(const(char)[] w) @nogc nothrow pure {
    if (w.length == 0) return false;
    if ((w[0] >= '0' && w[0] <= '9') || w[0] == '.' || w[0] == '-' || w[0] == '+') return true;
    static immutable string[45] kNumWords = [
        "zero", "one", "two", "three", "four", "five", "six", "seven", "eight", "nine", "ten",
        "eleven", "twelve", "thirteen", "fourteen", "fifteen", "sixteen", "seventeen", "eighteen", "nineteen",
        "twenty", "thirty", "forty", "fifty", "sixty", "seventy", "eighty", "ninety", "hundred", "thousand",
        "a", "an", "and", "half", "quarter", "quarters", "fourth", "fourths", "eighth", "eighths",
        "sixteenth", "sixteenths", "second", "seconds", "thou"
    ];
    foreach (kw; kNumWords) {
        if (eqIgnoreCase(w, kw)) return true;
    }
    if (eqIgnoreCase(w, "tenths") || eqIgnoreCase(w, "inch") || eqIgnoreCase(w, "inches") ||
        eqIgnoreCase(w, "feet")   || eqIgnoreCase(w, "foot") || eqIgnoreCase(w, "point") ||
        eqIgnoreCase(w, "plus")   || eqIgnoreCase(w, "minus") || eqIgnoreCase(w, "of") ||
        eqIgnoreCase(w, "pulse")  || eqIgnoreCase(w, "pulses") || eqIgnoreCase(w, "p") ||
        eqIgnoreCase(w, "count")  || eqIgnoreCase(w, "counts") || eqIgnoreCase(w, "step") || eqIgnoreCase(w, "steps") ||
        eqIgnoreCase(w, "rev")    || eqIgnoreCase(w, "revs") || eqIgnoreCase(w, "revolutions") || eqIgnoreCase(w, "turns") ||
        eqIgnoreCase(w, "deg")    || eqIgnoreCase(w, "degree") || eqIgnoreCase(w, "degrees") || eqIgnoreCase(w, "mm")) {
        return true;
    }
    return false;
}

size_t applyMidSentenceCorrection(const(char)[] raw, ref char[256] outClean, out bool outCancelled) @nogc nothrow pure {
    outCancelled = false;
    outClean[0]  = 0;
    if (raw.length == 0) return 0;

    SemanticFrame sf;
    normalizeStageANogc(raw, sf);
    if (sf.isCancel) {
        outCancelled = true;
        outClean[0]  = 0;
        return 0;
    }
    const(char)[] norm = sf.normalizedSlice();
    copyFixed(outClean, norm);
    return norm.length < (outClean.length - 1) ? norm.length : (outClean.length - 1);
}

// ----------------------------------------------------------------------------
// Topological & Bench Axis Target Matcher (@nogc nothrow pure)
//   - "motor on eth 0", "drive on ethercat 0", "servo on slave 1" -> MOTION.AXIS<N>
//   - "axis 0", "axis0", "motor 0", "drive 0", "eth 0", "ecat 0", "slave 0" -> MOTION.AXIS<N>
//   - Bare "motor" / "drive" / "servo" / "stepper" / "axis" -> MOTOR_AUTO
// ----------------------------------------------------------------------------
private bool parseAxisIdxToken(const(char)[] tok, out int idxOut) @nogc nothrow pure {
    idxOut = -1;
    if (tok.length == 0) return false;
    if (tok.length <= 2 && tok[0] >= '0' && tok[0] <= '9') {
        int v = cast(int)(tok[0] - '0');
        if (tok.length == 2) {
            if (tok[1] < '0' || tok[1] > '9') return false;
            v = v * 10 + cast(int)(tok[1] - '0');
        }
        if (v >= 0 && v <= 15) { idxOut = v; return true; }
        return false;
    }
    if (eqIgnoreCase(tok, "zero"))  { idxOut = 0; return true; }
    if (eqIgnoreCase(tok, "one"))   { idxOut = 1; return true; }
    if (eqIgnoreCase(tok, "two"))   { idxOut = 2; return true; }
    if (eqIgnoreCase(tok, "three")) { idxOut = 3; return true; }
    if (eqIgnoreCase(tok, "four"))  { idxOut = 4; return true; }
    if (eqIgnoreCase(tok, "five"))  { idxOut = 5; return true; }
    if (eqIgnoreCase(tok, "six"))   { idxOut = 6; return true; }
    if (eqIgnoreCase(tok, "seven")) { idxOut = 7; return true; }
    return false;
}

private bool isBenchActuatorNoun(const(char)[] w) @nogc nothrow pure {
    return eqIgnoreCase(w, "motor") || eqIgnoreCase(w, "drive") ||
           eqIgnoreCase(w, "servo") || eqIgnoreCase(w, "stepper") ||
           eqIgnoreCase(w, "axis");
}

private bool isBenchBusNoun(const(char)[] w) @nogc nothrow pure {
    return eqIgnoreCase(w, "eth") || eqIgnoreCase(w, "ethercat") ||
           eqIgnoreCase(w, "ecat") || eqIgnoreCase(w, "slave") ||
           eqIgnoreCase(w, "port") || eqIgnoreCase(w, "node");
}

private bool parseAttachedPrefixIdx(const(char)[] w, out int idxOut) @nogc nothrow pure {
    idxOut = -1;
    static immutable string[8] kPrefixes = [
        "axis", "motor", "drive", "servo", "stepper", "ethercat", "ecat", "eth"
    ];
    foreach (pfx; kPrefixes) {
        if (w.length > pfx.length && eqIgnoreCase(w[0 .. pfx.length], pfx)) {
            return parseAxisIdxToken(w[pfx.length .. $], idxOut);
        }
    }
    if (w.length > 5 && eqIgnoreCase(w[0 .. 5], "slave")) {
        return parseAxisIdxToken(w[5 .. $], idxOut);
    }
    return false;
}

private void writeMotionAxisCanonical(int axisIdx, ref char[24] dst) @nogc nothrow pure {
    dst[] = 0;
    const(char)[] pfx = "MOTION.AXIS";
    for (size_t i = 0; i < pfx.length; ++i) dst[i] = pfx[i];
    size_t p = pfx.length;
    if (axisIdx >= 10) {
        dst[p++] = cast(char)('0' + (axisIdx / 10));
        dst[p++] = cast(char)('0' + (axisIdx % 10));
    } else {
        dst[p++] = cast(char)('0' + axisIdx);
    }
    dst[p] = 0;
}

bool matchExplicitTopologicalTargetAt(
    const(char)[][] words,
    size_t idx,
    out char[24] outCanonical,
    out size_t consumedWords
) @nogc nothrow pure {
    outCanonical[0] = 0;
    consumedWords   = 0;
    if (idx >= words.length) return false;

    int axIdx = -1;

    // 4-word: "motor on eth 0" / "drive on ethercat 0" / "servo on slave 1"
    if (idx + 3 < words.length &&
        isBenchActuatorNoun(words[idx]) &&
        eqIgnoreCase(words[idx + 1], "on") &&
        isBenchBusNoun(words[idx + 2]) &&
        parseAxisIdxToken(words[idx + 3], axIdx)) {
        writeMotionAxisCanonical(axIdx, outCanonical);
        consumedWords = 4;
        return true;
    }

    // 3-word: "motor on eth0" / "drive on slave0"
    if (idx + 2 < words.length &&
        isBenchActuatorNoun(words[idx]) &&
        eqIgnoreCase(words[idx + 1], "on") &&
        parseAttachedPrefixIdx(words[idx + 2], axIdx)) {
        writeMotionAxisCanonical(axIdx, outCanonical);
        consumedWords = 3;
        return true;
    }

    // 2-word: "axis 0", "motor 0", "drive 0", "servo 0", "eth 0", "ethercat 0", "ecat 0", "slave 0"
    if (idx + 1 < words.length &&
        (isBenchActuatorNoun(words[idx]) || isBenchBusNoun(words[idx])) &&
        parseAxisIdxToken(words[idx + 1], axIdx)) {
        writeMotionAxisCanonical(axIdx, outCanonical);
        consumedWords = 2;
        return true;
    }

    // 1-word attached: "axis0", "motor0", "drive0", "eth0", "ecat0", "slave0"
    if (parseAttachedPrefixIdx(words[idx], axIdx)) {
        writeMotionAxisCanonical(axIdx, outCanonical);
        consumedWords = 1;
        return true;
    }

    return false;
}

bool matchBareBenchActuatorAt(
    const(char)[][] words,
    size_t idx,
    out char[24] outCanonical,
    out size_t consumedWords
) @nogc nothrow pure {
    outCanonical[0] = 0;
    consumedWords   = 0;
    if (idx >= words.length) return false;
    if (isBenchActuatorNoun(words[idx])) {
        copyFixed(outCanonical, "MOTOR_AUTO");
        consumedWords = 1;
        return true;
    }
    return false;
}

private bool isMotionConnectorOrDirWord(const(char)[] w) @nogc nothrow pure {
    return eqIgnoreCase(w, "forward") || eqIgnoreCase(w, "out") || eqIgnoreCase(w, "up") || eqIgnoreCase(w, "right") ||
           eqIgnoreCase(w, "back") || eqIgnoreCase(w, "backward") || eqIgnoreCase(w, "in") || eqIgnoreCase(w, "down") || eqIgnoreCase(w, "left") ||
           eqIgnoreCase(w, "to") || eqIgnoreCase(w, "by") || eqIgnoreCase(w, "for") || eqIgnoreCase(w, "fault") ||
           eqIgnoreCase(w, "there") || eqIgnoreCase(w, "that");
}

// ----------------------------------------------------------------------------
// Mechanic 2: Lexicon + Double Metaphone Target & Verb Matching
// ----------------------------------------------------------------------------
bool matchTargetAt(
    const ref CartridgeSnapshot snap,
    const(char)[][] words,
    size_t idx,
    out char[24] outCanonical,
    out size_t consumedWords
) @nogc nothrow pure {
    outCanonical[0] = 0;
    consumedWords   = 0;
    if (idx >= words.length) return false;

    if (idx + 1 < words.length) {
        char[48] twoWord = 0;
        size_t p = 0;
        foreach (ch; words[idx])     if (p + 1 < twoWord.length) twoWord[p++] = ch;
        if (p + 1 < twoWord.length) twoWord[p++] = ' ';
        foreach (ch; words[idx + 1]) if (p + 1 < twoWord.length) twoWord[p++] = ch;
        const(char)[] twoSlice = twoWord[0 .. p];

        for (size_t t = 0; t < snap.numTargets; ++t) {
            auto al = cstrSlice(snap.targets[t].spokenAlias.ptr, snap.targets[t].spokenAlias.length);
            if (eqIgnoreCase(twoSlice, al)) {
                auto cn = cstrSlice(snap.targets[t].canonicalName.ptr, snap.targets[t].canonicalName.length);
                copyFixed(outCanonical, cn);
                consumedWords = 2;
                return true;
            }
        }
    }

    for (size_t t = 0; t < snap.numTargets; ++t) {
        auto al = cstrSlice(snap.targets[t].spokenAlias.ptr, snap.targets[t].spokenAlias.length);
        auto cn = cstrSlice(snap.targets[t].canonicalName.ptr, snap.targets[t].canonicalName.length);
        if (eqIgnoreCase(words[idx], al) || eqIgnoreCase(words[idx], cn)) {
            copyFixed(outCanonical, cn);
            consumedWords = 1;
            return true;
        }
    }

    if (idx + 1 < words.length && (words[idx].length + words[idx + 1].length) >= 5) {
        auto w2 = words[idx + 1];
        if (!eqIgnoreCase(w2, "to") && !eqIgnoreCase(w2, "for") && !eqIgnoreCase(w2, "at") &&
            !eqIgnoreCase(w2, "forward") && !eqIgnoreCase(w2, "back") && !eqIgnoreCase(w2, "fault") &&
            !eqIgnoreCase(w2, "position") && !eqIgnoreCase(w2, "status") && !eqIgnoreCase(w2, "is")) {
            char[48] joined = 0;
            size_t p = 0;
            foreach (ch; words[idx])     if (p + 1 < joined.length) joined[p++] = ch;
            foreach (ch; words[idx + 1]) if (p + 1 < joined.length) joined[p++] = ch;
            MetaphoneKey mk2 = doubleMetaphone(joined[0 .. p]);
            if (mk2.priLen >= 4) {
                for (size_t t = 0; t < snap.numTargets; ++t) {
                    auto tp = cstrSlice(snap.targets[t].metaphonePri.ptr, snap.targets[t].metaphonePri.length);
                    auto ts = cstrSlice(snap.targets[t].metaphoneSec.ptr, snap.targets[t].metaphoneSec.length);
                    if (tp.length >= 4 && metaphoneMatches(mk2, tp, ts)) {
                        auto cn = cstrSlice(snap.targets[t].canonicalName.ptr, snap.targets[t].canonicalName.length);
                        copyFixed(outCanonical, cn);
                        consumedWords = 2;
                        return true;
                    }
                }
            }
        }
    }

    if (words[idx].length >= 4) {
        MetaphoneKey mk1 = doubleMetaphone(words[idx]);
        if (mk1.priLen >= 3) {
            for (size_t t = 0; t < snap.numTargets; ++t) {
                auto tp = cstrSlice(snap.targets[t].metaphonePri.ptr, snap.targets[t].metaphonePri.length);
                auto ts = cstrSlice(snap.targets[t].metaphoneSec.ptr, snap.targets[t].metaphoneSec.length);
                if (tp.length >= 3 && (mk1.priSlice() == tp || mk1.secSlice() == ts)) {
                    auto cn = cstrSlice(snap.targets[t].canonicalName.ptr, snap.targets[t].canonicalName.length);
                    copyFixed(outCanonical, cn);
                    consumedWords = 1;
                    return true;
                }
            }
        }
    }

    return false;
}

bool matchVerbAt(
    const ref CartridgeSnapshot snap,
    const(char)[][] words,
    size_t idx,
    out char[24] outAtom,
    out int outDirSign,
    out size_t consumedWords
) @nogc nothrow pure {
    outAtom[0]    = 0;
    outDirSign    = 0;
    consumedWords = 0;
    if (idx >= words.length) return false;

    if (idx + 1 < words.length) {
        char[48] two = 0;
        size_t p = 0;
        foreach (ch; words[idx])     if (p + 1 < two.length) two[p++] = ch;
        if (p + 1 < two.length) two[p++] = ' ';
        foreach (ch; words[idx + 1]) if (p + 1 < two.length) two[p++] = ch;
        auto twoSlice = two[0 .. p];
        for (size_t v = 0; v < snap.numVerbs; ++v) {
            auto ph = cstrSlice(snap.verbs[v].phrase.ptr, snap.verbs[v].phrase.length);
            if (eqIgnoreCase(twoSlice, ph)) {
                auto an = cstrSlice(snap.verbs[v].atomName.ptr, snap.verbs[v].atomName.length);
                copyFixed(outAtom, an);
                outDirSign    = snap.verbs[v].directionSign;
                consumedWords = 2;
                return true;
            }
        }
    }

    for (size_t v = 0; v < snap.numVerbs; ++v) {
        auto ph = cstrSlice(snap.verbs[v].phrase.ptr, snap.verbs[v].phrase.length);
        if (eqIgnoreCase(words[idx], ph)) {
            auto an = cstrSlice(snap.verbs[v].atomName.ptr, snap.verbs[v].atomName.length);
            copyFixed(outAtom, an);
            outDirSign    = snap.verbs[v].directionSign;
            consumedWords = 1;
            return true;
        }
    }

    return false;
}

// ----------------------------------------------------------------------------
// Flexible Batch-Cut Clause Extractor (Supports BOTH prefix & natural shop clauses!)
//   e.g. "batch 16 feet trim 1/4 kerf 1/8 pieces 23 and 15/16"
//   AND  "16 foot board, quarter inch trim, eighth inch kerf, 23 and 15/16 pieces"
// ----------------------------------------------------------------------------
private bool tryParseBatchUtterance(
    const(char)[][] w,
    out ShopRational outStock,
    out ShopRational outTrim,
    out ShopRational outKerf,
    out ShopRational outPart
) @nogc nothrow pure {
    outStock = ShopRational.invalid();
    outTrim  = ShopRational.make(0, 1);
    outKerf  = ShopRational.make(1, 8);
    outPart  = ShopRational.invalid();

    bool startsBatch = (w.length >= 4) &&
        (eqIgnoreCase(w[0], "batch") || (eqIgnoreCase(w[0], "cut") && eqIgnoreCase(w[1], "list")));

    bool hasKerfOrBoard = false;
    bool hasPieceWord   = false;
    foreach (tok; w) {
        if (eqIgnoreCase(tok, "kerf") || eqIgnoreCase(tok, "board") || eqIgnoreCase(tok, "stock")) {
            hasKerfOrBoard = true;
        }
        if (eqIgnoreCase(tok, "pieces") || eqIgnoreCase(tok, "parts") || eqIgnoreCase(tok, "cuts") || eqIgnoreCase(tok, "into")) {
            hasPieceWord = true;
        }
    }
    if (!startsBatch && !(hasKerfOrBoard && hasPieceWord)) return false;

    bool parseCleanSpan(const(char)[][] span, out ShopRational rVal) @nogc nothrow pure {
        rVal = ShopRational.invalid();
        size_t s = 0, e = span.length;
        while (s < e) {
            auto fw = span[s];
            if (eqIgnoreCase(fw, "from") || eqIgnoreCase(fw, "with") || eqIgnoreCase(fw, "cut") ||
                eqIgnoreCase(fw, "into") || eqIgnoreCase(fw, "at")   || eqIgnoreCase(fw, "of")) {
                s++;
            } else if ((eqIgnoreCase(fw, "a") || eqIgnoreCase(fw, "an")) && (s + 1 < e) &&
                       (span[s + 1][0] >= '0' && span[s + 1][0] <= '9')) {
                // Strip article "a" before digit ("a 16 foot board"), keep "a" before denom ("a quarter")
                s++;
            } else {
                break;
            }
        }
        while (e > s && (eqIgnoreCase(span[e - 1], "long") || eqIgnoreCase(span[e - 1], "blade") ||
                         eqIgnoreCase(span[e - 1], "end"))) {
            e--;
        }
        if (s >= e) return false;
        char[256] buf = 0;
        size_t bl = joinWordsInto(span[s .. e], buf);
        bool dummyP = false;
        return parseShopExpression(buf[0 .. bl], true, rVal, dummyP);
    }

    // Mode A: Prefix style ("batch 16 feet trim 1/4 kerf 1/8 pieces 23 and 15/16")
    if (startsBatch) {
        size_t idx = eqIgnoreCase(w[0], "batch") ? 1 : 2;
        size_t trimPos = w.length, kerfPos = w.length, partPos = w.length;
        for (size_t k = idx; k < w.length; ++k) {
            if (eqIgnoreCase(w[k], "trim") && trimPos == w.length) trimPos = k;
            else if (eqIgnoreCase(w[k], "kerf") && kerfPos == w.length) kerfPos = k;
            else if ((eqIgnoreCase(w[k], "pieces") || eqIgnoreCase(w[k], "parts") ||
                      eqIgnoreCase(w[k], "into")   || eqIgnoreCase(w[k], "part")) && partPos == w.length) {
                partPos = k;
            }
        }
        size_t stockEnd = trimPos < kerfPos ? trimPos : kerfPos;
        if (partPos < stockEnd) stockEnd = partPos;
        if (stockEnd > idx && partPos < w.length && partPos + 1 < w.length) {
            if (parseCleanSpan(w[idx .. stockEnd], outStock) &&
                parseCleanSpan(w[partPos + 1 .. $], outPart)) {
                if (trimPos < w.length) {
                    size_t te = (kerfPos > trimPos ? kerfPos : w.length);
                    if (partPos > trimPos && partPos < te) te = partPos;
                    ShopRational tv;
                    if (parseCleanSpan(w[trimPos + 1 .. te], tv)) outTrim = tv;
                }
                if (kerfPos < w.length) {
                    size_t ke = partPos > kerfPos ? partPos : w.length;
                    ShopRational kv;
                    if (parseCleanSpan(w[kerfPos + 1 .. ke], kv)) outKerf = kv;
                }
                return true;
            }
        }
    }

    // Mode B: Suffix/Clause style ("16 foot board, quarter inch trim, eighth inch kerf, 23 and 15/16 pieces")
    size_t segStart = 0;
    for (size_t k = 0; k < w.length; ++k) {
        auto tok = w[k];
        int role = 0; // 1=stock, 2=trim, 3=kerf, 4=part
        if (eqIgnoreCase(tok, "board") || eqIgnoreCase(tok, "stock")) role = 1;
        else if (eqIgnoreCase(tok, "trim"))                           role = 2;
        else if (eqIgnoreCase(tok, "kerf"))                           role = 3;
        else if (eqIgnoreCase(tok, "pieces") || eqIgnoreCase(tok, "parts") || eqIgnoreCase(tok, "cuts")) role = 4;

        if (role != 0 && k > segStart) {
            ShopRational val;
            if (parseCleanSpan(w[segStart .. k], val)) {
                if (role == 1)      outStock = val;
                else if (role == 2) outTrim  = val;
                else if (role == 3) outKerf  = val;
                else if (role == 4) outPart  = val;
                segStart = k + 1;
            }
        }
    }

    return outStock.valid && outPart.valid && outStock.num > 0 && outPart.num > 0;
}

private bool isInterrogativeOrInfoLead(const(char)[] w0) @nogc nothrow pure {
    static immutable string[26] kLeads = [
        "what", "whats", "what's", "how", "why", "where", "who", "when", "which",
        "is", "are", "does", "do", "can", "could", "show", "list", "explain",
        "describe", "tell", "give", "wire", "wiring", "commission", "commissioning", "help"
    ];
    foreach (kw; kLeads) {
        if (eqIgnoreCase(w0, kw)) return true;
    }
    return false;
}

// ----------------------------------------------------------------------------
// Main Layer 1 Utterance Parser (@nogc nothrow)
// ----------------------------------------------------------------------------
ParsedUtterance parseUtteranceCvi(
    const(char)[] rawInput,
    const ref CartridgeSnapshot snap,
    SpeakerSession* sess,
    ulong nowMs
) @nogc nothrow {
    ParsedUtterance res;
    if (sess !is null) sess.expireStale(nowMs);

    bool wasCancelled = false;
    size_t cleanLen = applyMidSentenceCorrection(rawInput, res.cleanedText, wasCancelled);
    if (wasCancelled) {
        res.kind = ParsedKind.CANCELLED;
        return res;
    }
    if (cleanLen == 0) return res;

    const(char)[][64] allWords;
    size_t nw = splitCleanWords(res.cleanedText[0 .. cleanLen], allWords);
    if (nw == 0) return res;

    size_t startIdx = 0;
    if (nw >= 2 && (eqIgnoreCase(allWords[0], "hey") || eqIgnoreCase(allWords[0], "yo") ||
                    eqIgnoreCase(allWords[0], "ok")  || eqIgnoreCase(allWords[0], "okay")) &&
        eqIgnoreCase(allWords[1], "bob")) {
        startIdx = 2;
    } else if (nw >= 2 && eqIgnoreCase(allWords[0], "bob")) {
        startIdx = 1;
    }
    // Strip leading courtesy phrases ("please", "go ahead and", "can/could/would/will you [please]")
    while (startIdx < nw) {
        if (eqIgnoreCase(allWords[startIdx], "please") || eqIgnoreCase(allWords[startIdx], "kindly")) {
            startIdx += 1;
            continue;
        }
        if (startIdx + 3 < nw && eqIgnoreCase(allWords[startIdx], "go") &&
            eqIgnoreCase(allWords[startIdx + 1], "ahead") && eqIgnoreCase(allWords[startIdx + 2], "and")) {
            startIdx += 3;
            continue;
        }
        if (startIdx + 2 < nw &&
            (eqIgnoreCase(allWords[startIdx], "can")   || eqIgnoreCase(allWords[startIdx], "could") ||
             eqIgnoreCase(allWords[startIdx], "would") || eqIgnoreCase(allWords[startIdx], "will")) &&
            eqIgnoreCase(allWords[startIdx + 1], "you")) {
            startIdx += 2;
            if (startIdx < nw && eqIgnoreCase(allWords[startIdx], "please")) startIdx += 1;
            continue;
        }
        break;
    }
    if (startIdx >= nw) return res;
    auto w = allWords[startIdx .. nw];

    // Priority 0: Immediate HALT preempts EVERY state
    if (w.length <= 3) {
        foreach (tok; w) {
            if (eqIgnoreCase(tok, "stop") || eqIgnoreCase(tok, "halt") ||
                eqIgnoreCase(tok, "abort") || eqIgnoreCase(tok, "freeze") || eqIgnoreCase(tok, "estop")) {
                res.kind = ParsedKind.ACTION_ATOM;
                copyFixed(res.atomName, "halt");
                return res;
            }
        }
    }

    // Priority 1: Active EXPECT_CONFIRM ("go", "yes", "confirm" vs "no", "cancel")
    if (sess !is null && sess.state == DialogState.EXPECT_CONFIRM) {
        if (w.length <= 3) {
            if (eqIgnoreCase(w[0], "go") || eqIgnoreCase(w[0], "yes") ||
                eqIgnoreCase(w[0], "confirm") || eqIgnoreCase(w[0], "affirmative") ||
                (w.length == 2 && eqIgnoreCase(w[0], "do") && eqIgnoreCase(w[1], "it"))) {
                res.kind = ParsedKind.CONFIRM_YES;
                return res;
            }
            if (eqIgnoreCase(w[0], "no") || eqIgnoreCase(w[0], "cancel") || eqIgnoreCase(w[0], "abort")) {
                res.kind = ParsedKind.CONFIRM_NO;
                return res;
            }
        }
    }

    // Priority 2: Active CLARIFY_SYMBOL grounding answer ("enable axis", "cancel")
    if (sess !is null && sess.state == DialogState.CLARIFY_SYMBOL) {
        if (eqIgnoreCase(w[0], "cancel") || eqIgnoreCase(w[0], "nevermind")) {
            res.kind = ParsedKind.CONFIRM_NO;
            return res;
        }
        for (size_t i = 0; i < w.length; ++i) {
            char[24] mappedAtom = 0;
            int mappedDir = 0;
            size_t vc = 0;
            if (matchVerbAt(snap, w, i, mappedAtom, mappedDir, vc)) {
                auto ma = cstrSlice(mappedAtom.ptr, mappedAtom.length);
                if (!eqIgnoreCase(ma, "calc")) {
                    res.kind          = ParsedKind.CLARIFY_ANSWER;
                    res.atomName      = mappedAtom;
                    res.directionSign = mappedDir;
                    return res;
                }
            }
        }
    }

    // Priority 3: TEACH_MODE start / end
    if (w.length >= 2 && (eqIgnoreCase(w[0], "teach") || eqIgnoreCase(w[0], "record")) && eqIgnoreCase(w[1], "macro")) {
        res.kind = ParsedKind.TEACH_START;
        if (w.length >= 3) copyFixed(res.macroName, w[2]);
        else               copyFixed(res.macroName, "custom_macro");
        return res;
    }
    if (w.length >= 2 && (eqIgnoreCase(w[0], "end") || eqIgnoreCase(w[0], "save") || eqIgnoreCase(w[0], "finish")) &&
        eqIgnoreCase(w[1], "macro")) {
        res.kind = ParsedKind.TEACH_END;
        return res;
    }

    // Priority 4: Tier-2 Persistent Batch Cut Progression & Status
    if (w.length == 2 && eqIgnoreCase(w[0], "next") && eqIgnoreCase(w[1], "cut")) {
        res.kind = ParsedKind.NEXT_BATCH_CUT;
        return res;
    }
    if (w.length == 2 && (eqIgnoreCase(w[0], "previous") || eqIgnoreCase(w[0], "prev")) && eqIgnoreCase(w[1], "cut")) {
        res.kind = ParsedKind.PREV_BATCH_CUT;
        return res;
    }
    if ((w.length == 2 && eqIgnoreCase(w[0], "repeat") && eqIgnoreCase(w[1], "cut")) ||
        (w.length == 2 && eqIgnoreCase(w[0], "batch") && eqIgnoreCase(w[1], "status")) ||
        (w.length >= 4 && (eqIgnoreCase(w[0], "what") || eqIgnoreCase(w[0], "which")) &&
         eqIgnoreCase(w[1], "cut") && eqIgnoreCase(w[2], "am") && eqIgnoreCase(w[3], "i"))) {
        res.kind = ParsedKind.BATCH_STATUS;
        return res;
    }
    if (w.length == 2 && eqIgnoreCase(w[0], "clear") && eqIgnoreCase(w[1], "batch")) {
        res.kind = ParsedKind.CLEAR_BATCH;
        return res;
    }
    if ((w.length == 3 && eqIgnoreCase(w[0], "index") && eqIgnoreCase(w[1], "next") && eqIgnoreCase(w[2], "cut")) ||
        (w.length == 4 && eqIgnoreCase(w[0], "index") && eqIgnoreCase(w[1], "to") && eqIgnoreCase(w[2], "next") && eqIgnoreCase(w[3], "cut")) ||
        (w.length == 4 && eqIgnoreCase(w[0], "move") && eqIgnoreCase(w[1], "to") && eqIgnoreCase(w[2], "next") && eqIgnoreCase(w[3], "cut"))) {
        res.kind = ParsedKind.INDEX_NEXT_CUT;
        return res;
    }

    // Priority 4b: Tier-1 Working Focus Recall & Relative Shop Follow-Ups
    if ((w.length == 3 && eqIgnoreCase(w[0], "what") && eqIgnoreCase(w[1], "was") && eqIgnoreCase(w[2], "that")) ||
        (w.length == 3 && eqIgnoreCase(w[0], "repeat") && eqIgnoreCase(w[1], "last") && eqIgnoreCase(w[2], "measurement")) ||
        (w.length == 2 && eqIgnoreCase(w[0], "last") && eqIgnoreCase(w[1], "measurement"))) {
        if (sess !is null && sess.hasLastValue && sess.lastValue.valid) {
            res.kind        = ParsedKind.RECALL_LAST_VALUE;
            res.valueInches = sess.lastValue;
            res.hasValue    = true;
        } else {
            res.kind = ParsedKind.MEMORY_EXPIRED;
        }
        return res;
    }

    // "take <expr> off [of] that" / "shave <expr> off [of] that" / "subtract <expr> from that" / "add <expr> to that"
    if (w.length >= 4) {
        auto lastW = w[$ - 1];
        bool endsPronoun = eqIgnoreCase(lastW, "that") || eqIgnoreCase(lastW, "it") || eqIgnoreCase(lastW, "last");
        if (endsPronoun) {
            bool isSubFollow = false;
            bool isAddFollow = false;
            size_t exprEnd = 0;
            if ((eqIgnoreCase(w[0], "take") || eqIgnoreCase(w[0], "shave")) && w.length >= 4) {
                if (w.length >= 5 && eqIgnoreCase(w[$ - 3], "off") && eqIgnoreCase(w[$ - 2], "of")) {
                    isSubFollow = true;
                    exprEnd = w.length - 3;
                } else if (eqIgnoreCase(w[$ - 2], "off")) {
                    isSubFollow = true;
                    exprEnd = w.length - 2;
                }
            } else if (eqIgnoreCase(w[0], "subtract") && eqIgnoreCase(w[$ - 2], "from")) {
                isSubFollow = true;
                exprEnd = w.length - 2;
            } else if (eqIgnoreCase(w[0], "add") && eqIgnoreCase(w[$ - 2], "to")) {
                isAddFollow = true;
                exprEnd = w.length - 2;
            }

            if ((isSubFollow || isAddFollow) && exprEnd > 1) {
                char[256] dBuf = 0;
                size_t dl = joinWordsInto(w[1 .. exprEnd], dBuf);
                ShopRational delta;
                bool dummyP = false;
                if (parseShopExpression(dBuf[0 .. dl], true, delta, dummyP) && delta.valid) {
                    if (sess !is null && sess.hasLastValue && sess.lastValue.valid) {
                        res.valueInches = isSubFollow ? sess.lastValue.sub(delta) : sess.lastValue.add(delta);
                        res.kind        = ParsedKind.ACTION_ATOM;
                        copyFixed(res.atomName, "calc");
                        res.hasValue    = true;
                    } else {
                        res.kind = ParsedKind.MEMORY_EXPIRED;
                    }
                    return res;
                }
            }
        }
    }

    // Explicit base subtraction / addition ("shave a sixteenth off of 24 inches",
    // "shave backstop a sixteenth off of 24 inches", "subtract 1/16 from 24",
    // "shave a sixteenth off of 24 inches on the backstop")
    if (w.length >= 4 &&
        (eqIgnoreCase(w[0], "shave") || eqIgnoreCase(w[0], "take") ||
         eqIgnoreCase(w[0], "subtract") || eqIgnoreCase(w[0], "trim") ||
         eqIgnoreCase(w[0], "cut") || eqIgnoreCase(w[0], "kiss") ||
         eqIgnoreCase(w[0], "add"))) {
        bool isSubBase = !eqIgnoreCase(w[0], "add");
        size_t deltaStart = 1;
        if (isSubBase && deltaStart < w.length && eqIgnoreCase(w[deltaStart], "off")) deltaStart++;
        if (deltaStart < w.length && eqIgnoreCase(w[deltaStart], "the")) deltaStart++;
        char[24] optTgt = 0;
        size_t optTc = 0;
        bool hasOptTgt = false;
        if (deltaStart < w.length &&
            (matchExplicitTopologicalTargetAt(w, deltaStart, optTgt, optTc) ||
             matchTargetAt(snap, w, deltaStart, optTgt, optTc))) {
            hasOptTgt = true;
            deltaStart += optTc;
            if (deltaStart < w.length && eqIgnoreCase(w[deltaStart], "by")) deltaStart++;
        }
        ptrdiff_t prepIdx = -1;
        size_t baseIdx = 0;
        for (size_t k = deltaStart + 1; k + 1 < w.length; ++k) {
            if (isSubBase && eqIgnoreCase(w[k], "off")) {
                prepIdx = cast(ptrdiff_t)k;
                baseIdx = (k + 2 < w.length && eqIgnoreCase(w[k + 1], "of")) ? (k + 2) : (k + 1);
                break;
            }
            if (isSubBase && eqIgnoreCase(w[k], "from")) {
                prepIdx = cast(ptrdiff_t)k;
                baseIdx = k + 1;
                break;
            }
            if (!isSubBase && (eqIgnoreCase(w[k], "to") || eqIgnoreCase(w[k], "onto"))) {
                prepIdx = cast(ptrdiff_t)k;
                baseIdx = k + 1;
                break;
            }
        }
        if (baseIdx < w.length && eqIgnoreCase(w[baseIdx], "the")) baseIdx++;
        size_t baseEnd = w.length;
        if (!hasOptTgt && baseIdx + 2 < w.length) {
            for (size_t k = baseIdx + 1; k + 1 < w.length; ++k) {
                if (eqIgnoreCase(w[k], "on") || eqIgnoreCase(w[k], "for")) {
                    size_t tPos = (k + 2 < w.length && eqIgnoreCase(w[k + 1], "the")) ? (k + 2) : (k + 1);
                    char[24] tailTgt = 0;
                    size_t tailTc = 0;
                    if (tPos < w.length &&
                        (matchExplicitTopologicalTargetAt(w, tPos, tailTgt, tailTc) ||
                         matchTargetAt(snap, w, tPos, tailTgt, tailTc)) &&
                        tPos + tailTc == w.length) {
                        hasOptTgt = true;
                        optTgt    = tailTgt;
                        baseEnd   = k;
                        break;
                    }
                }
            }
        }
        if (prepIdx > cast(ptrdiff_t)deltaStart && baseIdx < baseEnd &&
            !eqIgnoreCase(w[baseIdx], "that") && !eqIgnoreCase(w[baseIdx], "it") && !eqIgnoreCase(w[baseIdx], "last")) {
            char[256] dBuf = 0, bBuf = 0;
            size_t dl = joinWordsInto(w[deltaStart .. cast(size_t)prepIdx], dBuf);
            size_t bl = joinWordsInto(w[baseIdx .. baseEnd], bBuf);
            ShopRational deltaRat, baseRat;
            MotionUnitKind bUnit = MotionUnitKind.INCHES;
            bool dummyP = false;
            if (parseShopExpression(dBuf[0 .. dl], true, deltaRat, dummyP) && deltaRat.valid &&
                parseShopExpressionWithUnit(bBuf[0 .. bl], true, baseRat, bUnit) && baseRat.valid) {
                res.valueInches   = isSubBase ? baseRat.sub(deltaRat) : baseRat.add(deltaRat);
                res.motionUnit    = bUnit;
                res.valueIsPulses = (bUnit == MotionUnitKind.PULSES);
                res.hasValue      = true;
                res.kind          = ParsedKind.ACTION_ATOM;
                if (hasOptTgt) {
                    copyFixed(res.atomName, "move_abs");
                    res.targetName = optTgt;
                } else {
                    copyFixed(res.atomName, "calc");
                }
                return res;
            }
        }
    }

    // Leading binary operator follow-up: "plus <expr>" / "minus <expr>" / "subtract <expr>" / "add <expr>"
    if (w.length >= 2) {
        bool leadAdd = eqIgnoreCase(w[0], "plus") || w[0] == "+" || eqIgnoreCase(w[0], "add");
        bool leadSub = eqIgnoreCase(w[0], "minus") || eqIgnoreCase(w[0], "subtract");
        if (leadAdd || leadSub) {
            char[256] rBuf = 0;
            size_t rl = joinWordsInto(w[1 .. $], rBuf);
            ShopRational rhs;
            bool dummyP = false;
            if (parseShopExpression(rBuf[0 .. rl], true, rhs, dummyP) && rhs.valid) {
                if (sess !is null && sess.hasLastValue && sess.lastValue.valid) {
                    res.valueInches = leadAdd ? sess.lastValue.add(rhs) : sess.lastValue.sub(rhs);
                    res.kind        = ParsedKind.ACTION_ATOM;
                    copyFixed(res.atomName, "calc");
                    res.hasValue    = true;
                } else {
                    res.kind = ParsedKind.MEMORY_EXPIRED;
                }
                return res;
            }
        }
    }

    // Priority 5: Right-Triangle / Diagonal / Squareness Solver
    if (eqIgnoreCase(w[0], "hypotenuse") || eqIgnoreCase(w[0], "diagonal") || eqIgnoreCase(w[0], "triangle")) {
        size_t p = 1;
        if (p < w.length && (eqIgnoreCase(w[p], "of") || eqIgnoreCase(w[p], "for") || eqIgnoreCase(w[p], "legs"))) p++;
        ptrdiff_t sep = -1;
        for (size_t k = p + 1; k + 1 < w.length; ++k) {
            if (eqIgnoreCase(w[k], "by")) { sep = cast(ptrdiff_t)k; break; }
        }
        if (sep < 0) {
            for (size_t k = p + 1; k + 1 < w.length; ++k) {
                if (eqIgnoreCase(w[k], "and")) {
                    ShopRational testA, testB;
                    bool ipA, ipB;
                    char[256] bA = 0, bB = 0;
                    size_t lA = joinWordsInto(w[p .. k], bA);
                    size_t lB = joinWordsInto(w[k + 1 .. $], bB);
                    if (parseShopExpression(bA[0 .. lA], true, testA, ipA) &&
                        parseShopExpression(bB[0 .. lB], true, testB, ipB) && testB.den == 1) {
                        sep = cast(ptrdiff_t)k;
                        break;
                    }
                }
            }
        }
        if (sep > cast(ptrdiff_t)p) {
            char[256] bA = 0, bB = 0;
            size_t lA = joinWordsInto(w[p .. cast(size_t)sep], bA);
            size_t lB = joinWordsInto(w[cast(size_t)sep + 1 .. $], bB);
            bool ipA = false, ipB = false;
            if (parseShopExpression(bA[0 .. lA], true, res.triLegA, ipA) &&
                parseShopExpression(bB[0 .. lB], true, res.triLegB, ipB)) {
                res.kind = ParsedKind.TRIANGLE_CALC;
                copyFixed(res.atomName, "calc");
                return res;
            }
        }
    }

    // Priority 6: Linear Stock & Blade-Kerf Batch Planner (Prefix & Natural Clauses!)
    if (tryParseBatchUtterance(w, res.batchStock, res.batchTrim, res.batchKerf, res.batchPart)) {
        res.kind = ParsedKind.ACTION_ATOM;
        copyFixed(res.atomName, "batch_cut");
        return res;
    }

    // Priority 7: 2-Point Empirical Calibration
    if (eqIgnoreCase(w[0], "calibrate") && w.length >= 5) {
        size_t p = 1;
        char[24] calTgt = 0;
        size_t tc = 0;
        if (matchTargetAt(snap, w, p, calTgt, tc)) {
            p += tc;
        } else {
            copyFixed(calTgt, "BACKSTOP");
        }
        if (p + 3 < w.length && eqIgnoreCase(w[p], "point")) {
            char pt = 0;
            if (eqIgnoreCase(w[p + 1], "a") || eqIgnoreCase(w[p + 1], "one") || w[p + 1] == "1") pt = 'A';
            else if (eqIgnoreCase(w[p + 1], "b") || eqIgnoreCase(w[p + 1], "two") || w[p + 1] == "2") pt = 'B';
            p += 2;
            ptrdiff_t atPos = -1;
            for (size_t k = p; k < w.length; ++k) {
                if (eqIgnoreCase(w[k], "at")) { atPos = cast(ptrdiff_t)k; break; }
            }
            if (pt != 0 && atPos > cast(ptrdiff_t)p && cast(size_t)(atPos + 1) < w.length) {
                char[256] pulseBuf = 0, tapeBuf = 0;
                size_t l1 = joinWordsInto(w[p .. cast(size_t)atPos], pulseBuf);
                size_t l2 = joinWordsInto(w[cast(size_t)atPos + 1 .. $], tapeBuf);
                ShopRational pRat;
                bool dummyP = false;
                if (parseShopExpression(pulseBuf[0 .. l1], true, pRat, dummyP) &&
                    parseShopExpression(tapeBuf[0 .. l2], true, res.calTapeInches, dummyP)) {
                    res.kind          = ParsedKind.ACTION_ATOM;
                    copyFixed(res.atomName, "calibrate_2pt");
                    res.targetName    = calTgt;
                    res.calPointLabel = pt;
                    res.calPulses     = pRat.num / (pRat.den != 0 ? pRat.den : 1);
                    return res;
                }
            }
        }
    }

    // Priority 8: "clear <target> fault" / "reset <target> fault"
    if ((eqIgnoreCase(w[0], "clear") || eqIgnoreCase(w[0], "reset")) && eqIgnoreCase(w[$ - 1], "fault")) {
        res.kind = ParsedKind.ACTION_ATOM;
        copyFixed(res.atomName, "clear_fault");
        if (w.length >= 3) {
            char[24] tgt = 0;
            size_t tc = 0;
            size_t p = 1;
            if (p < w.length && eqIgnoreCase(w[p], "the")) p++;
            if (matchExplicitTopologicalTargetAt(w, p, tgt, tc) ||
                matchTargetAt(snap, w, p, tgt, tc) ||
                matchBareBenchActuatorAt(w, p, tgt, tc)) {
                res.targetName = tgt;
            }
        }
        if (res.targetName[0] == 0) copyFixed(res.targetName, "BACKSTOP");
        return res;
    }

    // Priority 9: Leading Verb -> Target -> Direction/Preposition -> Numeric/Pronoun Slot
    char[24] verbAtom = 0;
    int verbDir = 0;
    size_t verbWords = 0;
    if (matchVerbAt(snap, w, 0, verbAtom, verbDir, verbWords)) {
        auto atomSlice = cstrSlice(verbAtom.ptr, verbAtom.length);

        if (eqIgnoreCase(atomSlice, "calc")) {
            // Guard against treating hex fault/SDO codes ("what is 0x2000") as pure math!
            bool hasHex = false;
            foreach (tok; w[verbWords .. $]) {
                if (tok.length >= 3 && tok[0] == '0' && (tok[1] == 'x' || tok[1] == 'X')) {
                    hasHex = true;
                    break;
                }
            }
            if (!hasHex) {
                char[256] exprBuf = 0;
                size_t el = joinWordsInto(w[verbWords .. $], exprBuf);
                bool hasAnc = (sess !is null && sess.hasLastValue && sess.lastValue.valid);
                ShopRational ancVal = hasAnc ? sess.lastValue : ShopRational.invalid();
                bool expAnc = false;
                if (parseShopExpressionWithUnitAnaphoric(exprBuf[0 .. el], true, hasAnc, ancVal, res.valueInches, res.motionUnit, expAnc)) {
                    res.valueIsPulses = (res.motionUnit == MotionUnitKind.PULSES);
                    res.kind     = ParsedKind.ACTION_ATOM;
                    res.atomName = verbAtom;
                    res.hasValue = true;
                    return res;
                }
                if (expAnc) {
                    res.kind = ParsedKind.MEMORY_EXPIRED;
                    return res;
                }
            }
            // Otherwise ("what is the CPU temperature", "what is SDO 0x2000") -> delegate to Layer 2 Ontology!
            return res;
        }

        // Delegate rich telemetry / causal queries ("where is the backstop", "diagnose ...") to Layer 2 UNLESS standalone diagnose
        if (eqIgnoreCase(atomSlice, "query") || eqIgnoreCase(atomSlice, "batch_cut") || eqIgnoreCase(atomSlice, "calibrate_2pt")) {
            return res;
        }
        if (eqIgnoreCase(atomSlice, "diagnose")) {
            if (w.length <= 2) {
                res.kind     = ParsedKind.ACTION_ATOM;
                res.atomName = verbAtom;
                copyFixed(res.targetName, "BACKSTOP");
            }
            return res;
        }

        if (eqIgnoreCase(atomSlice, "run_macro") && verbWords < w.length) {
            res.kind     = ParsedKind.ACTION_ATOM;
            res.atomName = verbAtom;
            copyFixed(res.macroName, w[verbWords]);
            return res;
        }

        size_t cursor = verbWords;
        if (cursor < w.length && eqIgnoreCase(w[cursor], "the")) cursor++;

        char[24] tgt = 0;
        size_t tgtWords = 0;
        if (cursor < w.length && eqIgnoreCase(w[cursor], "it")) {
            cursor++;
            if (sess !is null && sess.hasLastTarget) {
                tgt = sess.lastTarget;
            } else {
                res.kind = ParsedKind.MEMORY_EXPIRED;
                return res;
            }
        } else if (cursor < w.length && matchExplicitTopologicalTargetAt(w, cursor, tgt, tgtWords)) {
            cursor += tgtWords;
        } else if (cursor < w.length && matchTargetAt(snap, w, cursor, tgt, tgtWords)) {
            cursor += tgtWords;
        } else if (cursor < w.length && matchBareBenchActuatorAt(w, cursor, tgt, tgtWords)) {
            cursor += tgtWords;
        } else if (cursor < w.length &&
                   !isMotionConnectorOrDirWord(w[cursor]) &&
                   !isNumberishWord(w[cursor])) {
            bool hasInfoTopicWord = false;
            foreach (tw; w[cursor .. $]) {
                if (eqIgnoreCase(tw, "voice") || eqIgnoreCase(tw, "manual") || eqIgnoreCase(tw, "register") ||
                    eqIgnoreCase(tw, "checklist") || eqIgnoreCase(tw, "rule") || eqIgnoreCase(tw, "maneuver") ||
                    eqIgnoreCase(tw, "protocol")) {
                    hasInfoTopicWord = true;
                    break;
                }
            }
            if (hasInfoTopicWord) return res;
            // Known motion/control verb followed by an unrecognized target noun ("move blargle to 10"):
            // NEVER let this fall through to Layer 3 and blame the verb ('move')!
            res.kind     = ParsedKind.UNKNOWN_TARGET_FOR_VERB;
            res.atomName = verbAtom;
            copyFixed(res.unknownSymbol, w[cursor]);
            return res;
        } else if (sess !is null && sess.hasLastTarget) {
            tgt = sess.lastTarget;
        } else {
            copyFixed(tgt, "BACKSTOP");
        }

        res.atomName      = verbAtom;
        res.targetName    = tgt;
        res.directionSign = verbDir;

        while (cursor < w.length) {
            auto cw = w[cursor];
            if (eqIgnoreCase(cw, "forward") || eqIgnoreCase(cw, "out") || eqIgnoreCase(cw, "up") || eqIgnoreCase(cw, "right")) {
                res.directionSign = 1;
                cursor++;
            } else if (eqIgnoreCase(cw, "back") || eqIgnoreCase(cw, "backward") || eqIgnoreCase(cw, "in") || eqIgnoreCase(cw, "down") || eqIgnoreCase(cw, "left")) {
                res.directionSign = -1;
                cursor++;
            } else if (eqIgnoreCase(cw, "to") && eqIgnoreCase(atomSlice, "move_abs")) {
                cursor++;
                break;
            } else if (eqIgnoreCase(cw, "by") && (eqIgnoreCase(atomSlice, "jog_bump") || eqIgnoreCase(atomSlice, "move_rel"))) {
                cursor++;
                break;
            } else if (eqIgnoreCase(cw, "axis") || eqIgnoreCase(cw, "fault")) {
                cursor++;
            } else {
                break;
            }
        }

        if (cursor < w.length) {
            if (w.length - cursor == 1 && (eqIgnoreCase(w[cursor], "there") || eqIgnoreCase(w[cursor], "that"))) {
                if (sess !is null && sess.hasLastValue) {
                    res.valueInches = sess.lastValue;
                    res.hasValue    = true;
                    res.kind        = ParsedKind.ACTION_ATOM;
                    return res;
                } else {
                    res.kind = ParsedKind.MEMORY_EXPIRED;
                    return res;
                }
            }

            char[256] numSlot = 0;
            size_t nl = joinWordsInto(w[cursor .. $], numSlot);
            bool hasAncM = (sess !is null && sess.hasLastValue && sess.lastValue.valid);
            ShopRational ancValM = hasAncM ? sess.lastValue : ShopRational.invalid();
            bool expAncM = false;
            if (parseShopExpressionWithUnitAnaphoric(numSlot[0 .. nl], true, hasAncM, ancValM, res.valueInches, res.motionUnit, expAncM)) {
                res.valueIsPulses = (res.motionUnit == MotionUnitKind.PULSES);
                if (res.directionSign < 0 && res.valueInches.num > 0) {
                    res.valueInches = res.valueInches.neg();
                }
                res.hasValue = true;
                res.kind     = ParsedKind.ACTION_ATOM;
                return res;
            }
            if (expAncM) {
                res.kind = ParsedKind.MEMORY_EXPIRED;
                return res;
            }
            // Known motion verb + known target + unparseable setpoint -> report cleanly without CLARIFY_SYMBOL!
            if (eqIgnoreCase(atomSlice, "move_abs") || eqIgnoreCase(atomSlice, "move_rel") || eqIgnoreCase(atomSlice, "jog_bump")) {
                res.kind       = ParsedKind.INVALID_MOTION_VALUE;
                res.atomName   = verbAtom;
                res.targetName = tgt;
                copyFixed(res.unknownSymbol, numSlot[0 .. nl]);
                return res;
            }
        } else {
            if (eqIgnoreCase(atomSlice, "enable_axis")  || eqIgnoreCase(atomSlice, "disable_axis") ||
                eqIgnoreCase(atomSlice, "home_axis")    || eqIgnoreCase(atomSlice, "clear_fault")  ||
                eqIgnoreCase(atomSlice, "extend_cyl")   || eqIgnoreCase(atomSlice, "retract_cyl")) {
                res.kind = ParsedKind.ACTION_ATOM;
                return res;
            }
            if (eqIgnoreCase(atomSlice, "move_abs") && tgt[0] != 0) {
                res.kind       = ParsedKind.MISSING_TARGET_SLOT;
                res.atomName   = verbAtom;
                res.targetName = tgt;
                return res;
            }
        }
    }

    // Priority 9b: Target-First Semantic Role Chunker ("Backstop, go ahead and shave a sixteenth off of that",
    //              "Backstop, move to 24 and a half", "Miter clamp, retract")
    {
        size_t tProbe = (w.length >= 2 && eqIgnoreCase(w[0], "the")) ? 1 : 0;
        char[24] leadTgt = 0;
        size_t leadTc = 0;
        if (tProbe < w.length && (matchTargetAt(snap, w, tProbe, leadTgt, leadTc) || matchExplicitTopologicalTargetAt(w, tProbe, leadTgt, leadTc))) {
            SemanticFrame sf = parseSemanticFrameNogc(res.cleanedText[0 .. cleanLen], &snap, null, null);
            if (sf.kind == FrameKind.COMMAND && !sf.hasUnclaimedGarbage) {
                const(char)[] sfAtom = cstrSlice(sf.atomName.ptr, sf.atomName.length);
                if (sfAtom == "jog_bump" || sfAtom == "move_abs" || sfAtom == "extend_cyl" ||
                    sfAtom == "retract_cyl" || sfAtom == "enable_axis" || sfAtom == "disable_axis" || sfAtom == "home_axis") {
                    copyFixed(res.atomName, sfAtom);
                    res.targetName    = leadTgt;
                    res.directionSign = sf.deltaSign;
                    if (sf.missingSlot == MissingSlotKind.TARGET_DIMENSION) {
                        res.kind = ParsedKind.MISSING_TARGET_SLOT;
                        return res;
                    }
                    if (sf.hasMeasure && sf.measure.valid) {
                        res.valueInches = sf.measure;
                        res.hasValue    = true;
                        const(char)[] mUnit = cstrSlice(sf.measureUnit.ptr, sf.measureUnit.length);
                        if (mUnit == "pulses")       { res.motionUnit = MotionUnitKind.PULSES;  res.valueIsPulses = true; }
                        else if (mUnit == "revs")    { res.motionUnit = MotionUnitKind.REVS; }
                        else if (mUnit == "degrees") { res.motionUnit = MotionUnitKind.DEGREES; }
                    }
                    if (sf.hasMeasure || sfAtom == "extend_cyl" || sfAtom == "retract_cyl" ||
                        sfAtom == "enable_axis" || sfAtom == "disable_axis" || sfAtom == "home_axis") {
                        res.kind = ParsedKind.ACTION_ATOM;
                        return res;
                    }
                }
            }
        }
    }

    // Priority 10: Bare math/fraction expression ("half of 23 and 15/16 minus an eighth", "24 no wait 23 and 3/4")
    {
        bool hasHex = false;
        foreach (tok; w) {
            if (tok.length >= 3 && tok[0] == '0' && (tok[1] == 'x' || tok[1] == 'X')) { hasHex = true; break; }
        }
        bool isSinglePronoun = (w.length == 1 &&
            (eqIgnoreCase(w[0], "it") || eqIgnoreCase(w[0], "that") || eqIgnoreCase(w[0], "last")));
        if (!hasHex && !isSinglePronoun) {
            char[256] exprBuf = 0;
            size_t el = joinWordsInto(w, exprBuf);
            bool hasAncB = (sess !is null && sess.hasLastValue && sess.lastValue.valid);
            ShopRational ancValB = hasAncB ? sess.lastValue : ShopRational.invalid();
            bool expAncB = false;
            if (parseShopExpressionWithUnitAnaphoric(exprBuf[0 .. el], true, hasAncB, ancValB, res.valueInches, res.motionUnit, expAncB)) {
                res.valueIsPulses = (res.motionUnit == MotionUnitKind.PULSES);
                res.kind     = ParsedKind.ACTION_ATOM;
                copyFixed(res.atomName, "calc");
                res.hasValue = true;
                return res;
            }
            if (expAncB) {
                res.kind = ParsedKind.MEMORY_EXPIRED;
                return res;
            }
        }
    }

    // Priority 11: Imperative unknown action verb + known physical target ("engage backstop")
    //   Skip if w[0] is an interrogative/info word ("where", "what", "how", "why", "show", "explain")
    //    OR if w[0] is already a known concept alias in bob.db!
    if (w.length >= 2 && w.length <= 4 && !isInterrogativeOrInfoLead(w[0])) {
        bool isConceptAlias = false;
        for (size_t i = 0; i < snap.numConceptAliases; ++i) {
            auto at = cstrSlice(snap.conceptAliases[i].aliasTerm.ptr, snap.conceptAliases[i].aliasTerm.length);
            if (eqIgnoreCase(w[0], at)) { isConceptAlias = true; break; }
        }
        if (!isConceptAlias) {
            char[24] knownTgt = 0;
            size_t tc = 0;
            size_t tgtIdx = 1;
            if (eqIgnoreCase(w[1], "the") && w.length >= 3) tgtIdx = 2;
            if (tgtIdx + 1 == w.length && matchTargetAt(snap, w, tgtIdx, knownTgt, tc)) {
                res.kind       = ParsedKind.CLARIFY_NEEDED;
                res.targetName = knownTgt;
                copyFixed(res.unknownSymbol, w[0]);
                return res;
            }
        }
    }

    // Delegate everything else cleanly to Layer 2 Ontology & Layer 3 Grounding!
    return res;
}
