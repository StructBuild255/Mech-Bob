module bob.voice_siri;

// ============================================================================
// Mech-Bob v0.7.4 — `@nogc nothrow` Siri Earcons, dBFS VAD + Reverb Self-Deafen,
// Dynamic Station Grapheme-to-ARPAbet Fallback & Two-Beat Wake / PTT Engine
// ============================================================================

import core.stdc.math : cosf, log10f, sinf, sqrtf;
import core.stdc.string : memcpy, memset;
import bob.abi : copyFixed, cstrSlice, eqIgnoreCase;
import bob.order66 : isOrder66Utterance;

enum float kSiriPi          = 3.14159265358979323846f;
enum ulong SIRI_AWAKE_MS    = 8_000UL; // 8.0-second Siri wake / follow-up / PTT capture window
enum ulong REVERB_TAIL_MS   = 220UL;   // 220 ms post-playback mic self-deafen guard

enum VoiceListenState : ubyte {
    STANDBY_WAKE      = 0,
    AWAKE_LISTENING   = 1,
    PTT_LISTENING     = 2,
    THINKING          = 3,
    SPEAKING_DEAFENED = 4,
    MUTED             = 5
}

string voiceStateName(VoiceListenState st) @nogc nothrow pure @safe {
    final switch (st) {
        case VoiceListenState.STANDBY_WAKE:      return "STANDBY_WAKE";
        case VoiceListenState.AWAKE_LISTENING:   return "AWAKE_LISTENING";
        case VoiceListenState.PTT_LISTENING:     return "PTT_LISTENING";
        case VoiceListenState.THINKING:          return "THINKING";
        case VoiceListenState.SPEAKING_DEAFENED: return "SPEAKING";
        case VoiceListenState.MUTED:             return "MUTED";
    }
}

enum EarconKind : ubyte {
    NONE             = 0,
    WAKE_CHIME       = 1, // 520 Hz -> 780 Hz rising 2-tone chime (90 ms)
    THINKING_TICK    = 2, // Soft 660 Hz tick (35 ms)
    ERROR_DOUBLE_LOW = 3  // Double 320 Hz tone (150 ms)
}

// ----------------------------------------------------------------------------
// 1. `@nogc nothrow` Siri Earcon PCM Synthesizers (16 kHz S16_LE)
// ----------------------------------------------------------------------------

/// Rising 2-tone Siri Wake / PTT Listening Chime: `520 Hz -> 780 Hz` (`90 ms` = 1,440 samples @ 16 kHz)
size_t synthesizeWakeChime16kNogc(short[] dst16k) @nogc nothrow {
    enum size_t TOTAL = 1440; // 90 ms @ 16,000 Hz
    enum size_t HALF  = 720;  // 45 ms per tone
    if (dst16k.length < TOTAL) return 0;

    float phase = 0.0f;
    for (size_t i = 0; i < TOTAL; ++i) {
        float freq = (i < HALF) ? 520.0f : 780.0f;
        size_t localIdx = (i < HALF) ? i : (i - HALF);

        // Smooth raised-cosine attack (6 ms = 96 samps) & decay (12 ms = 192 samps) per note
        float env = 1.0f;
        if (localIdx < 96) {
            env = 0.5f * (1.0f - cosf(kSiriPi * cast(float)localIdx / 96.0f));
        } else if (localIdx > HALF - 192) {
            size_t rem = HALF - localIdx;
            env = 0.5f * (1.0f - cosf(kSiriPi * cast(float)rem / 192.0f));
        }

        phase += (2.0f * kSiriPi * freq) / 16_000.0f;
        if (phase > 2.0f * kSiriPi) phase -= 2.0f * kSiriPi;

        // Fundamental + subtle 2nd harmonic warmth
        float s = (0.84f * sinf(phase) + 0.16f * sinf(2.0f * phase)) * env * 9200.0f;
        if (s >  32767.0f) s =  32767.0f;
        if (s < -32768.0f) s = -32768.0f;
        dst16k[i] = cast(short)s;
    }
    return TOTAL;
}

/// Soft Capture-Done / Thinking Tick: `660 Hz` (`35 ms` = 560 samples @ 16 kHz)
size_t synthesizeThinkingTick16kNogc(short[] dst16k) @nogc nothrow {
    enum size_t TOTAL = 560; // 35 ms @ 16,000 Hz
    if (dst16k.length < TOTAL) return 0;

    float phase = 0.0f;
    for (size_t i = 0; i < TOTAL; ++i) {
        // Smooth Hann window envelope across 35 ms for zero click
        float env = 0.5f * (1.0f - cosf(2.0f * kSiriPi * cast(float)i / cast(float)(TOTAL - 1)));
        phase += (2.0f * kSiriPi * 660.0f) / 16_000.0f;
        float s = sinf(phase) * env * 6400.0f;
        dst16k[i] = cast(short)s;
    }
    return TOTAL;
}

/// Error / Blocked Double-Low Tone: `320 Hz` double pulse (`150 ms` = 2,400 samples @ 16 kHz)
size_t synthesizeErrorDoubleTone16kNogc(short[] dst16k) @nogc nothrow {
    enum size_t TOTAL = 2400; // 150 ms @ 16,000 Hz (55ms pulse + 30ms gap + 65ms pulse)
    if (dst16k.length < TOTAL) return 0;

    float phase = 0.0f;
    for (size_t i = 0; i < TOTAL; ++i) {
        float env = 0.0f;
        if (i < 880) {
            env = 1.0f;
            if (i < 80) env = cast(float)i / 80.0f;
            else if (i > 720) env = cast(float)(880 - i) / 160.0f;
        } else if (i >= 1360) {
            size_t k = i - 1360;
            size_t len2 = TOTAL - 1360; // 1040
            env = 1.0f;
            if (k < 80) env = cast(float)k / 80.0f;
            else if (k > len2 - 200) env = cast(float)(len2 - k) / 200.0f;
        }
        phase += (2.0f * kSiriPi * 320.0f) / 16_000.0f;
        if (phase > 2.0f * kSiriPi) phase -= 2.0f * kSiriPi;
        float s = (0.80f * sinf(phase) + 0.20f * sinf(2.0f * phase)) * env * 9000.0f;
        dst16k[i] = cast(short)s;
    }
    return TOTAL;
}

size_t synthesizeEarcon16kNogc(EarconKind kind, short[] dst16k) @nogc nothrow {
    final switch (kind) {
        case EarconKind.NONE:             return 0;
        case EarconKind.WAKE_CHIME:       return synthesizeWakeChime16kNogc(dst16k);
        case EarconKind.THINKING_TICK:    return synthesizeThinkingTick16kNogc(dst16k);
        case EarconKind.ERROR_DOUBLE_LOW: return synthesizeErrorDoubleTone16kNogc(dst16k);
    }
}

// ----------------------------------------------------------------------------
// 2. `@nogc nothrow` Frame RMS / dBFS & Reverb-Deafened Pre-Roll VAD Segmenter
// ----------------------------------------------------------------------------

float computePcmRmsDbfsNogc(const(short)[] samples, out float outRmsNorm) @nogc nothrow {
    outRmsNorm = 0.0f;
    if (samples.length == 0) return -90.0f;
    double sumSq = 0.0;
    for (size_t i = 0; i < samples.length; ++i) {
        double v = cast(double)samples[i] / 32768.0;
        sumSq += v * v;
    }
    float rms = sqrtf(cast(float)(sumSq / cast(double)samples.length));
    outRmsNorm = rms;
    if (rms <= 0.0000316228f) return -90.0f; // <= -90 dBFS
    float db = 20.0f * log10f(rms);
    if (db < -90.0f) db = -90.0f;
    if (db >   0.0f) db =   0.0f;
    return db;
}

float computePcmRmsDbfsNogc(const(short)[] samples) @nogc nothrow {
    float dummy = 0.0f;
    return computePcmRmsDbfsNogc(samples, dummy);
}

struct VoiceVadSegmenter {
    enum size_t PREROLL_SAMPS = 3840;      // 240 ms @ 16 kHz pre-roll ring so leading consonants never clip
    enum size_t MAX_UTT_SAMPS = 16_000 * 9; // 9.0 seconds max utterance

    short[PREROLL_SAMPS] preroll = 0;
    size_t               prerollPos = 0;
    size_t               prerollFilled = 0;

    short[]              uttBuf;
    size_t               uttLen = 0;
    bool                 inSpeech = false;
    ubyte                onsetFrames = 0;
    ulong                speechStartMs = 0;
    ulong                lastVoiceMs = 0;
    float                noiseFloorDbfs = -54.0f;
    float                lastRmsDbfs = -90.0f;
    ulong                deafenUntilMs = 0;

    void initStorage() {
        if (uttBuf.length == 0) {
            uttBuf = new short[](MAX_UTT_SAMPS);
        }
        resetCapture();
    }

    void resetCapture() @nogc nothrow {
        uttLen         = 0;
        inSpeech       = false;
        onsetFrames    = 0;
        speechStartMs  = 0;
        lastVoiceMs    = 0;
        prerollPos     = 0;
        prerollFilled  = 0;
    }

    void deafenForPlayback(ulong nowMs, ulong playbackDurationMs) @nogc nothrow {
        ulong target = nowMs + playbackDurationMs + REVERB_TAIL_MS;
        if (target > deafenUntilMs) deafenUntilMs = target;
        resetCapture();
        lastRmsDbfs = -90.0f;
    }

    bool isDeafened(ulong nowMs) const @nogc nothrow pure {
        return nowMs < deafenUntilMs;
    }

    private void pushPreroll(const(short)[] frame) @nogc nothrow {
        for (size_t i = 0; i < frame.length; ++i) {
            preroll[prerollPos] = frame[i];
            prerollPos = (prerollPos + 1) % PREROLL_SAMPS;
            if (prerollFilled < PREROLL_SAMPS) prerollFilled++;
        }
    }

    private void flushPrerollToUtt() @nogc nothrow {
        if (prerollFilled == 0 || uttBuf.length == 0) return;
        size_t start = (prerollFilled < PREROLL_SAMPS) ? 0 : prerollPos;
        for (size_t i = 0; i < prerollFilled && uttLen < uttBuf.length; ++i) {
            size_t idx = (start + i) % PREROLL_SAMPS;
            uttBuf[uttLen++] = preroll[idx];
        }
        prerollFilled = 0;
        prerollPos    = 0;
    }

    /// Feed a 16 kHz PCM chunk (typically 20 ms = 320 samples). Returns `true` when
    /// a complete spoken utterance `[0 .. outSamples]` is ready for STT!
    bool feedFrame16kNogc(
        const(short)[] frame16k,
        ulong nowMs,
        bool micMuted,
        uint silenceCloseMs,
        out size_t outReadySamples
    ) @nogc nothrow {
        outReadySamples = 0;
        if (micMuted || isDeafened(nowMs)) {
            resetCapture();
            lastRmsDbfs = -90.0f;
            return false;
        }
        if (frame16k.length == 0 || uttBuf.length == 0) return false;

        float rmsNorm = 0.0f;
        float dbfs = computePcmRmsDbfsNogc(frame16k, rmsNorm);
        lastRmsDbfs = dbfs;

        // Track background room noise floor smoothly when not speaking
        if (!inSpeech) {
            if (dbfs < noiseFloorDbfs + 4.0f) {
                noiseFloorDbfs = 0.96f * noiseFloorDbfs + 0.04f * dbfs;
            } else {
                noiseFloorDbfs = 0.995f * noiseFloorDbfs + 0.005f * dbfs;
            }
            if (noiseFloorDbfs < -72.0f) noiseFloorDbfs = -72.0f;
            if (noiseFloorDbfs > -34.0f) noiseFloorDbfs = -34.0f;
        }

        float onsetThresh = noiseFloorDbfs + 11.0f;
        if (onsetThresh < -39.0f) onsetThresh = -39.0f;
        float holdThresh  = onsetThresh - 4.0f;

        bool voicePresent = inSpeech ? (dbfs >= holdThresh) : (dbfs >= onsetThresh);

        if (!inSpeech) {
            if (voicePresent) {
                if (onsetFrames < 10) onsetFrames++;
                pushPreroll(frame16k);
                if (onsetFrames >= 2) {
                    inSpeech      = true;
                    onsetFrames   = 0;
                    speechStartMs = nowMs;
                    lastVoiceMs   = nowMs;
                    uttLen        = 0;
                    flushPrerollToUtt();
                }
            } else {
                onsetFrames = 0;
                pushPreroll(frame16k);
            }
            return false;
        }

        // Currently in speech
        size_t space = uttBuf.length - uttLen;
        size_t take  = frame16k.length < space ? frame16k.length : space;
        if (take > 0) {
            memcpy(uttBuf.ptr + uttLen, frame16k.ptr, take * short.sizeof);
            uttLen += take;
        }
        if (voicePresent) {
            lastVoiceMs = nowMs;
        }

        bool silenceDone = (nowMs >= lastVoiceMs + silenceCloseMs);
        bool maxCapHit   = (uttLen + 320 >= uttBuf.length) || (nowMs >= speechStartMs + 8_200UL);
        if (silenceDone || maxCapHit) {
            inSpeech      = false;
            prerollFilled = 0;
            prerollPos    = 0;
            // Require >= 160 ms (2,560 samples) including pre-roll so keyboard clicks are ignored
            if (uttLen >= 2560) {
                outReadySamples = uttLen;
                uttLen = 0;
                return true;
            }
            uttLen = 0;
        }
        return false;
    }

    /// Force-flush buffered speech on early second tap of PUSH TO TALK
    bool flushActiveSpeechNogc(out size_t outReadySamples) @nogc nothrow {
        outReadySamples = 0;
        if (inSpeech && uttLen >= 2400) {
            outReadySamples = uttLen;
            resetCapture();
            return true;
        }
        resetCapture();
        return false;
    }
}

// ----------------------------------------------------------------------------
// 3. `@nogc nothrow` Two-Beat Siri Wake, Single-Breath & PTT State Machine
// ----------------------------------------------------------------------------

enum SiriTurnDisposition : ubyte {
    IGNORE_NOISE      = 0,
    WOKE_ONLY         = 1, // Pattern A: "Hey Bob" -> Wake Chime + 8.0s AWAKE_LISTENING
    DISPATCH_COMMAND  = 2  // Pattern B / C: Thinking Tick + dispatch commandText to bobd
}

struct SiriTurnDecision {
    SiriTurnDisposition disposition = SiriTurnDisposition.IGNORE_NOISE;
    EarconKind          earcon = EarconKind.NONE;
    char[256]           commandBuf = 0;
    char[256]           heardBuf = 0;

    const(char)[] commandSlice() const @nogc nothrow pure {
        return cstrSlice(commandBuf.ptr, commandBuf.length);
    }
    const(char)[] heardSlice() const @nogc nothrow pure {
        return cstrSlice(heardBuf.ptr, heardBuf.length);
    }
}

private const(char)[] trimAsciiSpacesAndPunctNogc(const(char)[] s) @nogc nothrow pure {
    size_t a = 0;
    size_t b = s.length;
    while (a < b) {
        char c = s[a];
        if (c == ' ' || c == '\t' || c == '\r' || c == '\n' || c == ',' || c == '.' || c == '!' || c == '?' || c == ':' || c == '-') ++a;
        else break;
    }
    while (b > a) {
        char c = s[b - 1];
        if (c == ' ' || c == '\t' || c == '\r' || c == '\n' || c == '.' || c == '!' || c == '?') --b;
        else break;
    }
    return s[a .. b];
}

private bool startsWithPrefixWordBoundaryNogc(const(char)[] text, const(char)[] pfx, out const(char)[] remainder) @nogc nothrow pure {
    remainder = "";
    if (text.length < pfx.length) return false;
    if (!eqIgnoreCase(text[0 .. pfx.length], pfx)) return false;
    if (text.length == pfx.length) {
        remainder = "";
        return true;
    }
    char next = text[pfx.length];
    if (next == ' ' || next == ',' || next == ':' || next == '.' || next == '!' || next == '?') {
        remainder = trimAsciiSpacesAndPunctNogc(text[pfx.length .. $]);
        return true;
    }
    return false;
}

/// Inspect a raw STT transcript for standalone wake ("Hey Bob") vs wake-prefixed command ("Hey Bob, open YouTube").
bool classifyWakeUtteranceNogc(
    const(char)[] rawTranscript,
    out bool isStandaloneWake,
    out bool hadWakePrefix,
    out const(char)[] strippedCommand
) @nogc nothrow pure {
    isStandaloneWake = false;
    hadWakePrefix    = false;
    strippedCommand  = "";

    const(char)[] clean = trimAsciiSpacesAndPunctNogc(rawTranscript);
    if (clean.length == 0) return false;

    static immutable string[6] kWakePrefixes = [
        "hey bob", "okay bob", "ok bob", "yo bob", "hi bob", "bob"
    ];
    foreach (pfx; kWakePrefixes) {
        const(char)[] rem;
        if (startsWithPrefixWordBoundaryNogc(clean, pfx, rem)) {
            hadWakePrefix = true;
            if (rem.length == 0) {
                isStandaloneWake = true;
                return true;
            }
            strippedCommand = rem;
            return true;
        }
    }
    strippedCommand = clean;
    return false;
}

bool isEmergencyReflexUtteranceNogc(const(char)[] rawTranscript) @nogc nothrow pure {
    const(char)[] c = trimAsciiSpacesAndPunctNogc(rawTranscript);
    if (c.length == 0) return false;
    if (eqIgnoreCase(c, "stop") || eqIgnoreCase(c, "halt") ||
        eqIgnoreCase(c, "bob stop") || eqIgnoreCase(c, "bob halt") ||
        eqIgnoreCase(c, "abort") || eqIgnoreCase(c, "estop")) {
        return true;
    }
    return isOrder66Utterance(c);
}

struct SiriVoiceStateMachine {
    VoiceListenState state = VoiceListenState.STANDBY_WAKE;
    ulong            windowExpiresMs = 0;

    void setMuted(bool muted, ulong nowMs) @nogc nothrow {
        if (muted) {
            state           = VoiceListenState.MUTED;
            windowExpiresMs = 0;
        } else if (state == VoiceListenState.MUTED) {
            state           = VoiceListenState.STANDBY_WAKE;
            windowExpiresMs = 0;
        }
        tickExpiry(nowMs);
    }

    void tickExpiry(ulong nowMs) @nogc nothrow {
        if ((state == VoiceListenState.AWAKE_LISTENING || state == VoiceListenState.PTT_LISTENING) &&
            windowExpiresMs > 0 && nowMs >= windowExpiresMs) {
            state           = VoiceListenState.STANDBY_WAKE;
            windowExpiresMs = 0;
        }
    }

    ulong remainingWindowMs(ulong nowMs) const @nogc nothrow pure {
        if ((state == VoiceListenState.AWAKE_LISTENING || state == VoiceListenState.PTT_LISTENING) &&
            windowExpiresMs > nowMs) {
            return windowExpiresMs - nowMs;
        }
        return 0;
    }

    /// Pattern C — Touchscreen Tap-to-Talk:
    /// 1st tap latches `PTT_LISTENING` for 8.0s + Wake Chime;
    /// 2nd tap cancels back to `STANDBY_WAKE` (caller flushes any buffered speech first!).
    EarconKind togglePttTapNogc(ulong nowMs) @nogc nothrow {
        if (state == VoiceListenState.MUTED) {
            state = VoiceListenState.STANDBY_WAKE;
        }
        if (state == VoiceListenState.PTT_LISTENING && windowExpiresMs > nowMs) {
            state           = VoiceListenState.STANDBY_WAKE;
            windowExpiresMs = 0;
            return EarconKind.NONE;
        }
        state           = VoiceListenState.PTT_LISTENING;
        windowExpiresMs = nowMs + SIRI_AWAKE_MS;
        return EarconKind.WAKE_CHIME;
    }

    /// Evaluate a completed STT transcript in the current state (`@nogc nothrow`).
    SiriTurnDecision onUtteranceNogc(const(char)[] rawTranscript, ulong nowMs) @nogc nothrow {
        SiriTurnDecision dec;
        tickExpiry(nowMs);
        if (state == VoiceListenState.MUTED) return dec;

        const(char)[] clean = trimAsciiSpacesAndPunctNogc(rawTranscript);
        if (clean.length == 0) return dec;
        // Ignore Whisper silence hallucinations ("[BLANK_AUDIO]", "(silence)", "you")
        if (clean[0] == '[' || clean[0] == '(' || clean[0] == '*') return dec;

        // 1. Sub-20ms Emergency Reflex ALWAYS executes from ANY state!
        if (isEmergencyReflexUtteranceNogc(clean)) {
            dec.disposition = SiriTurnDisposition.DISPATCH_COMMAND;
            dec.earcon      = EarconKind.THINKING_TICK;
            copyFixed(dec.heardBuf, clean);
            copyFixed(dec.commandBuf, isOrder66Utterance(clean) ? "execute order 66" : "halt");
            state           = VoiceListenState.THINKING;
            windowExpiresMs = 0;
            return dec;
        }

        bool onlyWake = false;
        bool hadWake  = false;
        const(char)[] stripped;
        classifyWakeUtteranceNogc(clean, onlyWake, hadWake, stripped);

        // 2. Pattern A — Two-Beat Siri Wake ("Hey Bob" ... pause ... "Open YouTube")
        if (onlyWake) {
            state               = VoiceListenState.AWAKE_LISTENING;
            windowExpiresMs     = nowMs + SIRI_AWAKE_MS;
            dec.disposition     = SiriTurnDisposition.WOKE_ONLY;
            dec.earcon          = EarconKind.WAKE_CHIME;
            copyFixed(dec.heardBuf, "Hey Bob");
            return dec;
        }

        // 3. Pattern B — Single-Breath ("Hey Bob, open YouTube on workstation-sim")
        if (hadWake && stripped.length > 0) {
            state           = VoiceListenState.THINKING;
            windowExpiresMs = 0;
            dec.disposition = SiriTurnDisposition.DISPATCH_COMMAND;
            dec.earcon      = EarconKind.THINKING_TICK;
            copyFixed(dec.heardBuf, clean);
            copyFixed(dec.commandBuf, stripped);
            return dec;
        }

        // 4. Pattern A beat-2 / Pattern C PTT — Active 8.0s listening window
        if (state == VoiceListenState.AWAKE_LISTENING || state == VoiceListenState.PTT_LISTENING) {
            state           = VoiceListenState.THINKING;
            windowExpiresMs = 0;
            dec.disposition = SiriTurnDisposition.DISPATCH_COMMAND;
            dec.earcon      = EarconKind.THINKING_TICK;
            copyFixed(dec.heardBuf, clean);
            copyFixed(dec.commandBuf, stripped.length > 0 ? stripped : clean);
            return dec;
        }

        return dec;
    }

    /// Transition after `bobd` evaluates a command (opens 8.0s follow-up window on `EXPECT_CONFIRM` / `EXPECT_SLOT`!)
    EarconKind onCommandCompleteNogc(bool bobOk, const(char)[] bobDialogState, ulong afterPlaybackMs) @nogc nothrow {
        bool needsFollowUp =
            eqIgnoreCase(bobDialogState, "EXPECT_CONFIRM") ||
            eqIgnoreCase(bobDialogState, "EXPECT_SLOT") ||
            eqIgnoreCase(bobDialogState, "EXPECT_STUDIO_COMMIT") ||
            eqIgnoreCase(bobDialogState, "CLARIFY_SYMBOL") ||
            eqIgnoreCase(bobDialogState, "CLARIFY_TARGET");

        if (needsFollowUp) {
            state           = VoiceListenState.AWAKE_LISTENING;
            windowExpiresMs = afterPlaybackMs + SIRI_AWAKE_MS;
        } else if (state != VoiceListenState.MUTED) {
            state           = VoiceListenState.STANDBY_WAKE;
            windowExpiresMs = 0;
        }
        return bobOk ? EarconKind.NONE : EarconKind.ERROR_DOUBLE_LOW;
    }
}

// ----------------------------------------------------------------------------
// 4. `@nogc nothrow` Grapheme-to-ARPAbet Fallback for Custom Station Aliases
//    Emits strictly valid 39-phone CMUdict ARPAbet tokens so `ps_add_word`
//    can register ANY paired station alias at runtime without external tools.
// ----------------------------------------------------------------------------
bool synthesizeArpabetPhonesNogc(const(char)[] word, ref char[128] outPhones) @nogc nothrow pure {
    memset(outPhones.ptr, 0, outPhones.length);
    if (word.length == 0) return false;

    size_t pos = 0;
    void pushPhone(const(char)[] ph) @nogc nothrow pure {
        if (pos > 0 && pos + 1 < outPhones.length) outPhones[pos++] = ' ';
        for (size_t k = 0; k < ph.length && pos + 1 < outPhones.length; ++k) {
            outPhones[pos++] = ph[k];
        }
    }

    size_t i = 0;
    while (i < word.length && pos + 6 < outPhones.length) {
        char c = word[i];
        if (c >= 'A' && c <= 'Z') c = cast(char)(c + 32);
        if (c < 'a' || c > 'z') { ++i; continue; }

        char n1 = (i + 1 < word.length) ? word[i + 1] : '\0';
        if (n1 >= 'A' && n1 <= 'Z') n1 = cast(char)(n1 + 32);

        // Common English digraphs first
        if (c == 's' && n1 == 'h') { pushPhone("SH"); i += 2; continue; }
        if (c == 'c' && n1 == 'h') { pushPhone("CH"); i += 2; continue; }
        if (c == 't' && n1 == 'h') { pushPhone("TH"); i += 2; continue; }
        if (c == 'p' && n1 == 'h') { pushPhone("F");  i += 2; continue; }
        if (c == 'c' && n1 == 'k') { pushPhone("K");  i += 2; continue; }
        if (c == 'n' && n1 == 'g') { pushPhone("NG"); i += 2; continue; }
        if (c == 'e' && n1 == 'e') { pushPhone("IY"); i += 2; continue; }
        if (c == 'o' && n1 == 'o') { pushPhone("UW"); i += 2; continue; }
        if (c == 'a' && n1 == 'i') { pushPhone("EY"); i += 2; continue; }
        if (c == 'a' && n1 == 'y') { pushPhone("EY"); i += 2; continue; }
        if (c == 'o' && n1 == 'w') { pushPhone("OW"); i += 2; continue; }
        if (c == 'e' && n1 == 'r') { pushPhone("ER"); i += 2; continue; }
        if (c == 'a' && n1 == 'r') { pushPhone("AA"); pushPhone("R"); i += 2; continue; }
        if (c == 'o' && n1 == 'r') { pushPhone("AO"); pushPhone("R"); i += 2; continue; }

        // Silent trailing 'e' on words >= 4 chars (e.g. "lathe", "blade")
        if (c == 'e' && i + 1 == word.length && word.length >= 4 && pos > 0) {
            ++i;
            continue;
        }

        switch (c) {
            case 'a': pushPhone("AE"); break;
            case 'b': pushPhone("B");  break;
            case 'c': pushPhone((n1 == 'e' || n1 == 'i' || n1 == 'y') ? "S" : "K"); break;
            case 'd': pushPhone("D");  break;
            case 'e': pushPhone("EH"); break;
            case 'f': pushPhone("F");  break;
            case 'g': pushPhone("G");  break;
            case 'h': pushPhone("HH"); break;
            case 'i': pushPhone("IH"); break;
            case 'j': pushPhone("JH"); break;
            case 'k': pushPhone("K");  break;
            case 'l': pushPhone("L");  break;
            case 'm': pushPhone("M");  break;
            case 'n': pushPhone("N");  break;
            case 'o': pushPhone("AA"); break;
            case 'p': pushPhone("P");  break;
            case 'q': pushPhone("K");  break;
            case 'r': pushPhone("R");  break;
            case 's': pushPhone("S");  break;
            case 't': pushPhone("T");  break;
            case 'u': pushPhone("AH"); break;
            case 'v': pushPhone("V");  break;
            case 'w': pushPhone("W");  break;
            case 'x': pushPhone("K"); pushPhone("S"); break;
            case 'y': pushPhone(i == 0 ? "Y" : "IY"); break;
            case 'z': pushPhone("Z");  break;
            default: break;
        }
        ++i;
    }

    outPhones[pos] = '\0';
    return pos > 0;
}
