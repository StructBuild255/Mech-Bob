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
    CLARIFY_TARGET       = 5
}

enum ulong WORKING_MEMORY_TTL_MS = 600_000UL; // 10-minute (600s) shop working focus
enum ulong CONFIRM_WINDOW_TTL_MS = 5_000UL;  // 5-second "Say go" confirmation window
enum ulong GOAP_CONFIRM_TTL_MS   = 30_000UL; // 30-second GOAP recovery step confirmation window
enum ulong STUDIO_COMMIT_TTL_MS  = 60_000UL; // 60-second Staged Studio Blueprint review window
enum ulong CLARIFY_WINDOW_TTL_MS = 30_000UL; // 30-second symbol grounding window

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
    ubyte        requiredTier = 2; // 1 = L1_OPERATOR, 2 = L2_COMMAND
    ulong        expiresMonoMs = 0;
    char[160]    promptSummary = 0;
}

struct SpeakerSession {
    bool              inUse = false;
    uint              speakerToken = 0;
    ulong             lastActiveMonoMs = 0;
    DialogState       state = DialogState.IDLE;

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
            state = DialogState.IDLE;
            pending = PendingAction.init;
        }
        if (state == DialogState.EXPECT_STUDIO_COMMIT && nowMs > studioCommitExpiresMonoMs) {
            state = DialogState.IDLE;
            studioCommitExpiresMonoMs = 0;
        }
        if ((state == DialogState.CLARIFY_SYMBOL || state == DialogState.CLARIFY_TARGET) && nowMs > clarifyExpiresMonoMs) {
            state = DialogState.IDLE;
            unknownWord[0] = 0;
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
            if (slots[i].state == DialogState.CLARIFY_SYMBOL)       return "CLARIFY_SYMBOL";
            if (slots[i].state == DialogState.TEACH_MODE)           return "TEACH_MODE";
        }
        return "IDLE";
    }
}
