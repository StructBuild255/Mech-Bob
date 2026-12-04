module bob.session_state;

// ============================================================================
// Mech-Bob v0.1.0 — @nogc Per-Speaker 60s Working Memory & Dialog State Machine
// Keyed by 32-bit `speaker_token` across up to 32 concurrent crew beltpacks/web
// sessions. Enforces 60s pronoun decay, 5s EXPECT_CONFIRM, CLARIFY_SYMBOL, and
// multi-step TEACH_MODE macro recording.
// ============================================================================

import bob.abi : copyFixed, cstrSlice, eqIgnoreCase;
import bob.cartridge_db : MacroStepSpec;
import bob.rational : ShopRational, BatchCutPlan;

enum DialogState : ubyte {
    IDLE                 = 0,
    EXPECT_CONFIRM       = 1,
    CLARIFY_SYMBOL       = 2,
    TEACH_MODE           = 3,
    EXPECT_STUDIO_COMMIT = 4,
    CLARIFY_TARGET       = 5,
    EXPECT_SLOT          = 6,
    DECK_ACTIVE          = 7
}

enum OpenSlotKind : ubyte {
    NONE                = 0,
    TARGET_DIMENSION    = 1,
    RULE_THRESHOLD      = 2,
    SCHEDULE_START_TIME = 3,
    SCHEDULE_END_TIME   = 4
}

enum ulong WORKING_MEMORY_TTL_MS = 600_000UL; // 10-minute (600s) shop working focus
enum ulong CONFIRM_WINDOW_TTL_MS = 5_000UL;  // 5-second "Say go" confirmation window
enum ulong GOAP_CONFIRM_TTL_MS   = 30_000UL; // 30-second GOAP recovery step confirmation window
enum ulong STUDIO_COMMIT_TTL_MS  = 60_000UL; // 60-second Staged Studio Blueprint review window
enum ulong CLARIFY_WINDOW_TTL_MS = 30_000UL; // 30-second symbol grounding window
enum ulong SLOT_PROMPT_TTL_MS    = 30_000UL; // 30-second partial-frame slot filling window

struct OpenSlotFrame {
    bool         active = false;
    OpenSlotKind kind   = OpenSlotKind.NONE;
    char[32]     atomName      = 0;
    char[64]     targetName    = 0;
    int          directionSign = 0;
    char[64]     lhsSource     = 0;
    char[8]      cmpOp         = 0;
    char[16]     actionKind    = 0;
    char[64]     actionTarget  = 0;
    char[64]     actionVal     = 0;
    char[128]    spokenCallout = 0;
    char[128]    rawUtterance  = 0;
    int          presetHoldMs  = 0;
    // v0.7.0 multi-turn schedule-window slot filling
    char[32]     schedStation  = 0;
    char[64]     schedTag      = 0;
    char[64]     schedRuleName = 0;
    int          schedStartMin = -1;
    int          schedEndMin   = -1;
    ubyte        schedDayMask  = 127;
    ulong        expiresMonoMs = 0;
}

struct PendingScheduleRule {
    char[32] stationAlias = 0;
    char[64] ruleId       = 0;
    char[64] ruleName     = 0;
    char[64] targetTag    = 0;
    int      startMinute  = 0;
    int      endMinute    = 0;
    ubyte    dayMask      = 127;
    int      bddNodes     = 0;
    double   bddUs        = 0.0;
}

struct PendingGuardedRule {
    char[64]  ruleName = 0;
    char[192] rawSource = 0;
    char[64]  lhsSource = 0;
    char[12]  cmpOp = 0;
    double    rhsVal = 1.0;
    double    hysteresis = 0.0;
    char[8]   joinOp = 0;
    char[64]  lhsSource2 = 0;
    char[12]  cmpOp2 = 0;
    double    rhsVal2 = 0.0;
    double    hysteresis2 = 0.0;
    char[24]  ruleTier = 0;
    char[64]  guardLhs1 = 0;
    char[12]  guardOp1  = 0;
    double    guardRhs1 = 0.0;
    char[64]  guardLhs2 = 0;
    char[12]  guardOp2  = 0;
    double    guardRhs2 = 0.0;
    int       holdMs = 0;
    int       cooldownMs = 2000;
    bool      oneShot = false;
    char[24]  actionKind = 0;
    char[64]  actionTarget = 0;
    char[64]  actionVal = 0;
    char[200] spokenCallout = 0;
    int       bddNodes = 0;
    double    bddUs = 0.0;
}

struct PendingAction {
    bool         active = false;
    char[24]     atomName = 0;
    char[24]     targetName = 0;
    ShopRational valueInches;
    long         targetPulses = 0;
    bool         valueIsDirectPulses = false;
    char[48]     displaySetpoint = 0;
    int          directionSign = 0;
    // Calibration 2-pt payload
    long         calPulseA = 0;
    ShopRational calTapeA;
    long         calPulseB = 0;
    ShopRational calTapeB;
    ShopRational calPpi;
    long         calZeroOffset = 0;
    // Macro & Studio Function Block payload
    char[32]     macroName = 0;
    char[64]     blockName = 0;
    char[256]    blockKwargsJson = 0;
    // v0.6.0 ROBDD Auto-Synthesized Guarded Rule payload
    PendingGuardedRule guardedRule;
    // v0.7.0 Portable Magistrate target station & Schedule-Window Rule payload
    char[32]            targetStation = 0;
    PendingScheduleRule scheduleRule;
    // v0.7.1 Station Command Deck 2-Step Motion Guard slot tracking
    ubyte        armedDeckSlot = 0;
    char[96]     armedCallableId = 0;
    bool         restoreDeckActive = false;
    ubyte        requiredTier = 2; // 1 = L1_OPERATOR, 2 = L2_COMMAND
    ulong        expiresMonoMs = 0;
    char[160]    promptSummary = 0;
}

struct SpeakerSession {
    bool              inUse = false;
    uint              speakerToken = 0;
    ulong             lastActiveMonoMs = 0;
    DialogState       state = DialogState.IDLE;

    // v0.7.0 Sticky paired station focus ("Attach to <station>" .. "Detach")
    char[32]          attachedStation = 0;
    bool              hasAttachedStation = false;

    // 60-second per-speaker working memory
    char[24]          lastTarget = 0;
    bool              hasLastTarget = false;
    ulong             lastTargetMonoMs = 0;

    ShopRational      lastValue;
    bool              hasLastValue = false;
    ulong             lastValueMonoMs = 0;

    BatchCutPlan      lastBatch;
    bool              hasLastBatch = false;
    size_t            batchNextIdx = 0;
    ulong             lastBatchMonoMs = 0;

    char[24]          lastAction = 0;

    // EXPECT_CONFIRM (5s / 30s GOAP window)
    PendingAction     pending;

    // EXPECT_SLOT (30s multi-turn partial-frame slot filling)
    OpenSlotFrame     openSlot;

    // EXPECT_STUDIO_COMMIT (60s window)
    ulong             studioCommitExpiresMonoMs = 0;

    // CLARIFY_SYMBOL grounding context
    char[32]          unknownWord = 0;
    char[24]          clarifyTarget = 0;
    ShopRational      clarifyValue;
    bool              clarifyHasValue = false;
    char[160]         clarifyRawUtterance = 0;
    ulong             clarifyExpiresMonoMs = 0;

    // TEACH_MODE macro buffer
    char[32]          teachMacroName = 0;
    MacroStepSpec[16] teachSteps;
    size_t            numTeachSteps = 0;

    // 2-Point empirical calibration point-A staging
    bool              hasCalPointA = false;
    char[24]          calTarget = 0;
    long              calPulseA = 0;
    ShopRational      calTapeA;

    void expireStale(ulong nowMs) @nogc nothrow {
        if (hasLastTarget && nowMs > lastTargetMonoMs && (nowMs - lastTargetMonoMs) > WORKING_MEMORY_TTL_MS) {
            hasLastTarget = false;
            lastTarget[0] = 0;
        }
        if (hasLastValue && nowMs > lastValueMonoMs && (nowMs - lastValueMonoMs) > WORKING_MEMORY_TTL_MS) {
            hasLastValue = false;
        }
        if (hasLastBatch && nowMs > lastBatchMonoMs && (nowMs - lastBatchMonoMs) > WORKING_MEMORY_TTL_MS) {
            hasLastBatch = false;
        }
        if (state == DialogState.EXPECT_CONFIRM && nowMs > pending.expiresMonoMs) {
            bool backToDeck = pending.restoreDeckActive;
            pending = PendingAction.init;
            state   = backToDeck ? DialogState.DECK_ACTIVE : DialogState.IDLE;
        }
        if (state == DialogState.EXPECT_STUDIO_COMMIT && nowMs > studioCommitExpiresMonoMs) {
            state = DialogState.IDLE;
            studioCommitExpiresMonoMs = 0;
        }
        if ((state == DialogState.CLARIFY_SYMBOL || state == DialogState.CLARIFY_TARGET) && nowMs > clarifyExpiresMonoMs) {
            state = DialogState.IDLE;
            unknownWord[0] = 0;
        }
        if (state == DialogState.EXPECT_SLOT && nowMs > openSlot.expiresMonoMs) {
            state    = DialogState.IDLE;
            openSlot = OpenSlotFrame.init;
        }
    }

    void recordTarget(const(char)[] tname, ulong nowMs) @nogc nothrow {
        if (tname.length == 0) return;
        copyFixed(lastTarget, tname);
        hasLastTarget    = true;
        lastTargetMonoMs = nowMs;
        lastActiveMonoMs = nowMs;
    }

    void recordValue(ShopRational v, ulong nowMs) @nogc nothrow {
        if (!v.valid) return;
        lastValue        = v;
        hasLastValue     = true;
        lastValueMonoMs  = nowMs;
        lastActiveMonoMs = nowMs;
    }

    void recordBatch(const ref BatchCutPlan b, ulong nowMs) @nogc nothrow {
        if (!b.valid) return;
        lastBatch        = b;
        hasLastBatch     = true;
        batchNextIdx     = 0;
        lastBatchMonoMs  = nowMs;
        lastActiveMonoMs = nowMs;
    }

    void recordAction(const(char)[] act, ulong nowMs) @nogc nothrow {
        copyFixed(lastAction, act);
        lastActiveMonoMs = nowMs;
    }
}

struct SessionTable {
    enum size_t MAX_SESSIONS = 32;
    SpeakerSession[MAX_SESSIONS] slots;

    SpeakerSession* getOrCreate(uint speakerToken, ulong nowMs) return @nogc nothrow {
        for (size_t i = 0; i < MAX_SESSIONS; ++i) {
            if (slots[i].inUse && slots[i].speakerToken == speakerToken) {
                slots[i].expireStale(nowMs);
                slots[i].lastActiveMonoMs = nowMs;
                return &slots[i];
            }
        }
        size_t victim = 0;
        ulong oldest = ulong.max;
        for (size_t i = 0; i < MAX_SESSIONS; ++i) {
            if (!slots[i].inUse) {
                slots[i] = SpeakerSession.init;
                slots[i].inUse            = true;
                slots[i].speakerToken     = speakerToken;
                slots[i].lastActiveMonoMs = nowMs;
                return &slots[i];
            }
            if (slots[i].lastActiveMonoMs < oldest) {
                oldest = slots[i].lastActiveMonoMs;
                victim = i;
            }
        }
        slots[victim] = SpeakerSession.init;
        slots[victim].inUse            = true;
        slots[victim].speakerToken     = speakerToken;
        slots[victim].lastActiveMonoMs = nowMs;
        return &slots[victim];
    }

    const(char)[] overallStateLabel(ulong nowMs) @nogc nothrow {
        for (size_t i = 0; i < MAX_SESSIONS; ++i) {
            if (!slots[i].inUse) continue;
            slots[i].expireStale(nowMs);
            if (slots[i].state == DialogState.EXPECT_STUDIO_COMMIT) return "EXPECT_STUDIO_COMMIT";
            if (slots[i].state == DialogState.EXPECT_CONFIRM)       return "EXPECT_CONFIRM";
            if (slots[i].state == DialogState.EXPECT_SLOT)          return "EXPECT_SLOT";
            if (slots[i].state == DialogState.CLARIFY_SYMBOL)       return "CLARIFY_SYMBOL";
            if (slots[i].state == DialogState.CLARIFY_TARGET)       return "CLARIFY_TARGET";
            if (slots[i].state == DialogState.TEACH_MODE)           return "TEACH_MODE";
            if (slots[i].state == DialogState.DECK_ACTIVE)          return "DECK_ACTIVE";
        }
        return "IDLE";
    }

    void clearAllOrder66() @nogc nothrow {
        for (size_t i = 0; i < MAX_SESSIONS; ++i) {
            if (!slots[i].inUse) continue;
            uint tok = slots[i].speakerToken;
            slots[i]              = SpeakerSession.init;
            slots[i].inUse        = true;
            slots[i].speakerToken = tok;
        }
    }
}
