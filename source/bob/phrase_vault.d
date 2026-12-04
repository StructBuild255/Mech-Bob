module bob.phrase_vault;

// ============================================================================
// Mech-Bob v0.1.0 — @nogc < 5 ms 48 kHz Cosine-Crossfade Phrase Vault Stitcher
//   - Pre-allocates static PCM16 arena loaded from `bob.db` at startup
//   - Stitches MID/FINAL numbers (0..100) + all 63 reduced fractions (1/64..63/64)
//     at 48,000 Hz with 5.0 ms (240-sample) raised-cosine crossfades in < 1 ms
//   - SSE4.2 eSpeak-NG fallback for novel tokens, caching into `bob.db`
// ============================================================================

import core.stdc.math : cosf;
import core.stdc.stdio : snprintf;
import core.stdc.string : memcpy, memset;

import std.format : format;
import std.string : toStringz;

import bob.abi : monoNs, copyFixed, cstrSlice, eqIgnoreCase;
import bob.cartridge_db : BobCartridgeDb;
import bob.rational : gcdU64;

extern (C) @nogc nothrow {
    int bob_tts_init();
    int bob_tts_render_pcm16(
        const(char)* text,
        int is_final_prosody,
        int target_rate_hz,
        int trim_silence,
        short* out_pcm,
        size_t max_samples
    );
    int bob_opus_encode_stream(
        const(short)* pcm16,
        size_t num_samples,
        int sample_rate_hz,
        ubyte* out_blob,
        size_t max_blob_bytes
    );
}

enum float  kVaultPi           = 3.14159265358979323846f;
enum int    VAULT_STORAGE_RATE = 16_000;
enum int    VAULT_RENDER_RATE  = 48_000;
enum size_t CROSSFADE_48K_SAMPS= 240; // Exact 5.0 ms @ 48 kHz

struct VaultClipSlot {
    char[48] key = 0;
    uint     offsetSamps = 0;
    uint     lengthSamps = 0;
    int      sampleRate  = VAULT_STORAGE_RATE;
    bool     used        = false;
}

/// Pre-allocated static arena (~4.6 MB RSS) holding all Phrase Vault clips for @nogc stitching
struct PhraseVaultEngine {
    enum size_t MAX_CLIPS       = 512;
    enum size_t ARENA_SAMPS_CAP = 4_500_000; // Fits all 294 clips (~3.87M samps) + learned cache in ~9.0 MB

    VaultClipSlot[MAX_CLIPS] slots;
    size_t                   numClips  = 0;
    uint                     arenaUsed = 0;
    short[]                  arenaStorage;

    void initArena() {
        if (arenaStorage.length == 0) {
            arenaStorage = new short[](ARENA_SAMPS_CAP);
        }
        numClips  = 0;
        arenaUsed = 0;
        for (size_t i = 0; i < MAX_CLIPS; ++i) {
            slots[i] = VaultClipSlot.init;
        }
    }

    size_t loadFromCartridge(BobCartridgeDb db) {
        initArena();
        return db.loadAllPhraseClips((string key, int sr, const(short)[] pcm) {
            insertClipArena(key, sr, pcm);
        });
    }

    bool insertClipArena(const(char)[] key, int sr, const(short)[] pcm) @nogc nothrow {
        if (key.length == 0 || pcm.length == 0 || arenaStorage.length == 0) return false;
        // Check update in-place if key exists and fits
        for (size_t i = 0; i < numClips; ++i) {
            auto ks = cstrSlice(slots[i].key.ptr, slots[i].key.length);
            if (eqIgnoreCase(ks, key)) {
                return true;
            }
        }
        if (numClips >= MAX_CLIPS) return false;
        if (arenaUsed + cast(uint)pcm.length > cast(uint)arenaStorage.length) return false;

        auto sl = &slots[numClips++];
        copyFixed(sl.key, key);
        sl.offsetSamps = arenaUsed;
        sl.lengthSamps = cast(uint)pcm.length;
        sl.sampleRate  = sr > 0 ? sr : VAULT_STORAGE_RATE;
        sl.used        = true;

        memcpy(arenaStorage.ptr + arenaUsed, pcm.ptr, pcm.length * short.sizeof);
        arenaUsed += cast(uint)pcm.length;
        return true;
    }

    const(VaultClipSlot)* findClip(const(char)[] key) const return @nogc nothrow pure {
        for (size_t i = 0; i < numClips; ++i) {
            if (!slots[i].used) continue;
            auto ks = cstrSlice(slots[i].key.ptr, slots[i].key.length);
            if (eqIgnoreCase(ks, key)) return &slots[i];
        }
        return null;
    }

    /// @nogc zero-allocation 48 kHz stitcher with 5.0 ms raised-cosine crossfades!
    /// Returns number of 48 kHz samples written into `out48k`, plus elapsed stitch time in us.
    size_t stitchKeys48kNogc(
        const(char[48])[] keys,
        ref short[] out48k,
        out ulong elapsedUs
    ) const @nogc nothrow {
        ulong t0 = monoNs();
        size_t writeLen = 0;
        if (out48k.length == 0 || arenaStorage.length == 0) {
            elapsedUs = 0;
            return 0;
        }

        const(short)* arenaPtr = arenaStorage.ptr;

        for (size_t k = 0; k < keys.length; ++k) {
            auto keySlice = cstrSlice(keys[k].ptr, keys[k].length);
            if (keySlice.length == 0) continue;
            const(VaultClipSlot)* sl = findClip(keySlice);
            if (sl is null || sl.lengthSamps == 0) continue;

            const(short)* src = arenaPtr + sl.offsetSamps;
            size_t srcLen     = sl.lengthSamps;

            // Compute upsampled 48 kHz length (3x when stored at 16 kHz)
            size_t clip48Len = (sl.sampleRate == 16_000)
                ? (srcLen * 3)
                : cast(size_t)((cast(ulong)srcLen * 48_000UL) / cast(ulong)sl.sampleRate);
            if (clip48Len == 0) continue;

            // Helper nested function to sample upsampled clip at 48 kHz index `idx48`
            float sampleAt48(size_t idx48) @nogc nothrow pure {
                if (sl.sampleRate == 16_000) {
                    size_t base = idx48 / 3;
                    size_t rem  = idx48 % 3;
                    float s0 = (base < srcLen) ? cast(float)src[base] : 0.0f;
                    if (rem == 0) return s0;
                    float s1 = (base + 1 < srcLen) ? cast(float)src[base + 1] : s0;
                    return s0 + (s1 - s0) * (cast(float)rem * (1.0f / 3.0f));
                } else if (sl.sampleRate == 48_000) {
                    return (idx48 < srcLen) ? cast(float)src[idx48] : 0.0f;
                } else {
                    double pos = cast(double)idx48 * cast(double)sl.sampleRate / 48_000.0;
                    size_t b = cast(size_t)pos;
                    float frac = cast(float)(pos - cast(double)b);
                    float s0 = (b < srcLen) ? cast(float)src[b] : 0.0f;
                    float s1 = (b + 1 < srcLen) ? cast(float)src[b + 1] : s0;
                    return s0 + (s1 - s0) * frac;
                }
            }

            if (writeLen == 0) {
                // First clip: 5.0 ms cosine fade-in at onset to eliminate DC step click
                size_t take = (clip48Len <= out48k.length) ? clip48Len : out48k.length;
                size_t fade = (take < CROSSFADE_48K_SAMPS) ? take : CROSSFADE_48K_SAMPS;
                for (size_t i = 0; i < take; ++i) {
                    float v = sampleAt48(i);
                    if (i < fade && fade > 0) {
                        float wIn = 0.5f * (1.0f - cosf(kVaultPi * cast(float)i / cast(float)fade));
                        v *= wIn;
                    }
                    if (v >  32767.0f) v =  32767.0f;
                    if (v < -32768.0f) v = -32768.0f;
                    out48k[i] = cast(short)v;
                }
                writeLen = take;
            } else {
                // Subsequent clips: 5.0 ms (240-sample @ 48 kHz) raised-cosine crossfade overlap!
                size_t overlap = CROSSFADE_48K_SAMPS;
                if (overlap > writeLen)  overlap = writeLen;
                if (overlap > clip48Len) overlap = clip48Len;

                size_t overlapStart = writeLen - overlap;
                for (size_t i = 0; i < overlap; ++i) {
                    float phase = kVaultPi * cast(float)i / cast(float)(overlap > 0 ? overlap : 1);
                    float wOut  = 0.5f * (1.0f + cosf(phase));
                    float wIn   = 0.5f * (1.0f - cosf(phase));
                    float mixed = cast(float)out48k[overlapStart + i] * wOut + sampleAt48(i) * wIn;
                    if (mixed >  32767.0f) mixed =  32767.0f;
                    if (mixed < -32768.0f) mixed = -32768.0f;
                    out48k[overlapStart + i] = cast(short)mixed;
                }

                size_t remNew = clip48Len - overlap;
                size_t space  = out48k.length - writeLen;
                size_t copyN  = (remNew < space) ? remNew : space;
                for (size_t i = 0; i < copyN; ++i) {
                    float v = sampleAt48(overlap + i);
                    if (v >  32767.0f) v =  32767.0f;
                    if (v < -32768.0f) v = -32768.0f;
                    out48k[writeLen + i] = cast(short)v;
                }
                writeLen += copyN;
            }
        }

        // Smooth 5.0 ms cosine fade-out on final tail
        if (writeLen > 0) {
            size_t tailFade = (writeLen < CROSSFADE_48K_SAMPS) ? writeLen : CROSSFADE_48K_SAMPS;
            size_t tStart   = writeLen - tailFade;
            for (size_t i = 0; i < tailFade; ++i) {
                float wOut = 0.5f * (1.0f + cosf(kVaultPi * cast(float)i / cast(float)tailFade));
                out48k[tStart + i] = cast(short)(cast(float)out48k[tStart + i] * wOut);
            }
        }

        ulong t1 = monoNs();
        elapsedUs = (t1 >= t0) ? ((t1 - t0) / 1_000UL) : 0UL;
        return writeLen;
    }

    /// Fallback synthesis for novel phrases not yet in `phrase_vault`, caching into `bob.db`
    bool ensureNovelPhraseCached(BobCartridgeDb db, string clipKey, string spokenText, bool isFinal = true) {
        if (findClip(clipKey) !is null) return true;
        short[32_000] pcmBuf = void;
        int nSamps = bob_tts_render_pcm16(
            spokenText.toStringz(),
            isFinal ? 1 : 0,
            VAULT_STORAGE_RATE,
            1,
            pcmBuf.ptr,
            pcmBuf.length
        );
        if (nSamps <= 0) return false;

        ubyte[8192] opusBuf = void;
        int opusBytes = bob_opus_encode_stream(pcmBuf.ptr, cast(size_t)nSamps, VAULT_STORAGE_RATE, opusBuf.ptr, opusBuf.length);
        const(ubyte)[] opSlice = (opusBytes > 0) ? opusBuf[0 .. cast(size_t)opusBytes] : null;

        db.upsertPhraseClip(clipKey, spokenText, isFinal ? "FINAL" : "MID", VAULT_STORAGE_RATE, pcmBuf[0 .. cast(size_t)nSamps], opSlice);
        insertClipArena(clipKey, VAULT_STORAGE_RATE, pcmBuf[0 .. cast(size_t)nSamps]);
        return true;
    }
}

/// Write a standard 44-byte RIFF WAV header + mono 16-bit PCM payload (@nogc)
size_t buildWav48kMonoHeader(ref ubyte[44] wavHdr, size_t numSamples, uint sampleRate = 48_000) @nogc nothrow pure {
    uint dataBytes = cast(uint)(numSamples * short.sizeof);
    uint riffSize  = 36u + dataBytes;
    uint byteRate  = sampleRate * 2u;

    memset(wavHdr.ptr, 0, wavHdr.sizeof);
    wavHdr[0] = 'R'; wavHdr[1] = 'I'; wavHdr[2] = 'F'; wavHdr[3] = 'F';
    *cast(uint*)(wavHdr.ptr + 4)    = riffSize;
    wavHdr[8] = 'W'; wavHdr[9] = 'A'; wavHdr[10]= 'V'; wavHdr[11]= 'E';
    wavHdr[12]= 'f'; wavHdr[13]= 'm'; wavHdr[14]= 't'; wavHdr[15]= ' ';
    *cast(uint*)(wavHdr.ptr + 16)   = 16u;
    *cast(ushort*)(wavHdr.ptr + 20) = 1u; // PCM
    *cast(ushort*)(wavHdr.ptr + 22) = 1u; // Mono
    *cast(uint*)(wavHdr.ptr + 24)   = sampleRate;
    *cast(uint*)(wavHdr.ptr + 28)   = byteRate;
    *cast(ushort*)(wavHdr.ptr + 32) = 2u;
    *cast(ushort*)(wavHdr.ptr + 34) = 16u;
    wavHdr[36]= 'd'; wavHdr[37]= 'a'; wavHdr[38]= 't'; wavHdr[39]= 'a';
    *cast(uint*)(wavHdr.ptr + 40)   = dataBytes;
    return 44;
}

// ----------------------------------------------------------------------------
// Build-Time Cartridge Seeder (`mech-bob --build-cartridge`)
// Generates:
//   - 0..100 in MID and FINAL prosody (202 clips)
//   - All 63 reduced fractions 1/64..63/64 as single fluid clips (63 clips)
//   - Units, connectors, shop target names, and confirmation/fault prompts
// ----------------------------------------------------------------------------
private string cardinalWords0To100(int n) {
    static immutable string[20] kUnder20 = [
        "zero", "one", "two", "three", "four", "five", "six", "seven", "eight", "nine",
        "ten", "eleven", "twelve", "thirteen", "fourteen", "fifteen", "sixteen", "seventeen", "eighteen", "nineteen"
    ];
    static immutable string[10] kTens = [
        "", "", "twenty", "thirty", "forty", "fifty", "sixty", "seventy", "eighty", "ninety"
    ];
    if (n < 0) return "minus " ~ cardinalWords0To100(-n);
    if (n < 20) return kUnder20[n];
    if (n == 100) return "one hundred";
    int t = n / 10;
    int r = n % 10;
    return (r == 0) ? kTens[t] : (kTens[t] ~ " " ~ kUnder20[r]);
}

private string fractionSpokenWords(int num, int den) {
    string nw = cardinalWords0To100(num);
    bool plural = (num != 1);
    switch (den) {
        case 2:  return "one half";
        case 4:  return plural ? (nw ~ " quarters")      : "one quarter";
        case 8:  return plural ? (nw ~ " eighths")       : "one eighth";
        case 16: return plural ? (nw ~ " sixteenths")    : "one sixteenth";
        case 32: return plural ? (nw ~ " thirty seconds"): "one thirty second";
        case 64: return plural ? (nw ~ " sixty fourths") : "one sixty fourth";
        default: return format("%s over %d", nw, den);
    }
}

size_t populateFullPhraseVault(BobCartridgeDb db) {
    if (bob_tts_init() <= 0) return 0;

    short[32_000] pcmBuf = void;
    ubyte[8192]   opusBuf = void;
    size_t count = 0;

    auto addClip = (string key, string spoken, bool isFinal) {
        int nSamps = bob_tts_render_pcm16(
            spoken.toStringz(),
            isFinal ? 1 : 0,
            VAULT_STORAGE_RATE,
            1,
            pcmBuf.ptr,
            pcmBuf.length
        );
        if (nSamps <= 0) return;
        int opusBytes = bob_opus_encode_stream(pcmBuf.ptr, cast(size_t)nSamps, VAULT_STORAGE_RATE, opusBuf.ptr, opusBuf.length);
        const(ubyte)[] opSlice = (opusBytes > 0) ? opusBuf[0 .. cast(size_t)opusBytes] : null;
        if (db.upsertPhraseClip(key, spoken, isFinal ? "FINAL" : "MID", VAULT_STORAGE_RATE, pcmBuf[0 .. cast(size_t)nSamps], opSlice)) {
            count++;
        }
    };

    // 1. Integers 0..100 in both MID and FINAL prosody
    foreach (n; 0 .. 101) {
        string w = cardinalWords0To100(n);
        addClip(format("num:%d:MID", n),   w, false);
        addClip(format("num:%d:FINAL", n), w, true);
    }

    // 2. All 63 reduced fractions 1/64..63/64 as single fluid clips!
    foreach (k; 1 .. 64) {
        ulong g = gcdU64(cast(ulong)k, 64UL);
        int rn = cast(int)(cast(ulong)k / g);
        int rd = cast(int)(64UL / g);
        // Only synthesize each reduced fraction once (63 distinct 64th steps!)
        string fkey = format("frac:%d/%d:FINAL", rn, rd);
        string fspk = fractionSpokenWords(rn, rd);
        addClip(fkey, fspk, true);
    }

    // 3. Shop units, connectors, targets, and executive prompts
    struct WordSeed { string key; string spoken; bool isFinal; }
    static immutable WordSeed[29] kSeeds = [
        WordSeed("word:and",                  "and",                     false),
        WordSeed("word:point",                "point",                   false),
        WordSeed("word:minus",                "minus",                   false),
        WordSeed("word:plus",                 "plus",                    false),
        WordSeed("word:hundred",              "hundred",                 false),
        WordSeed("word:inches",               "inches",                  true),
        WordSeed("word:inch",                 "inch",                    true),
        WordSeed("word:thou",                 "thou",                    true),
        WordSeed("word:tenths",               "tenths",                  true),
        WordSeed("word:feet",                 "feet",                    true),
        WordSeed("word:pulses",               "pulses",                  true),
        WordSeed("word:pieces",               "pieces",                  false),
        WordSeed("word:remainder",            "remainder",               false),
        WordSeed("word:backstop",             "backstop",                false),
        WordSeed("word:clamp",                "clamp",                   false),
        WordSeed("word:saw",                  "saw",                     false),
        WordSeed("word:index",                "index",                   false),
        WordSeed("word:moving",               "indexing",                false),
        WordSeed("word:to",                   "to",                      false),
        WordSeed("word:at",                   "at",                      false),
        WordSeed("phrase:say_go",             "say go to confirm",       true),
        WordSeed("phrase:clear_backstop_fault","clear backstop fault",   false),
        WordSeed("phrase:fault_cleared",      "backstop fault cleared",  true),
        WordSeed("phrase:halted",             "stopped",                 true),
        WordSeed("phrase:cancelled",          "cancelled",               true),
        WordSeed("phrase:confirmed",          "confirmed",               true),
        WordSeed("phrase:calibrated",         "calibration saved",       true),
        WordSeed("phrase:nominal",            "all systems nominal",     true),
        WordSeed("phrase:bus_offline",        "check fieldbus status",   true),
    ];
    foreach (ref ws; kSeeds) {
        addClip(ws.key, ws.spoken, ws.isFinal);
    }

    return count;
}
