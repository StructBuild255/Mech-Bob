module bob.audio_edge;

// ============================================================================
// Mech-Bob v0.1.0 — Goldmont 3-Gear Speech Engine, 8 kHz HFP CVSD Filter
// & :51998 Mech-Voice AuxSend/AuxReturn Bridge (< 20 ms Barge-In Mute)
// ============================================================================

import core.atomic : atomicLoad, atomicStore, MemoryOrder;
import core.stdc.errno : errno, EAGAIN, EWOULDBLOCK, EINTR, EINPROGRESS;
import core.stdc.math : cosf, sinf, sqrtf, tanf;
import core.stdc.string : memcpy, memset, memmove;
import core.sys.posix.fcntl : fcntl, F_GETFL, F_SETFL, O_NONBLOCK;
import core.sys.posix.netinet.in_ : sockaddr_in, AF_INET, htons, htonl, IPPROTO_TCP;
import core.sys.posix.netinet.tcp : TCP_NODELAY;
import core.sys.posix.sys.socket : socket, connect, send, recv, sendto, setsockopt,
    sockaddr, socklen_t, SOCK_STREAM, SOCK_DGRAM;
import core.sys.posix.unistd : close;

import std.conv : to;
import std.file : exists;
import std.format : format;
import std.json;
import std.process : environment;
import std.socket : TcpSocket, InternetAddress, SocketOptionLevel, SocketOption;
import std.string : strip, indexOf, startsWith, toLower, toStringz;
import core.time : dur;

import bob.abi;
import bob.cartridge_db : BobCartridgeDb;
import bob.executive : BobExecutive, ExecutiveResponse;
import bob.order66 : isOrder66Utterance;
import bob.parser_cvi : computeEndpointHoldMs, EndpointRuleMs;
import bob.phrase_vault : PhraseVaultEngine, buildWav48kMonoHeader;
import bob.session_state : DialogState;
import bob.voice_siri : synthesizeArpabetPhonesNogc;

extern (C) @nogc nothrow {
    struct BobAsrEngine;

    enum int BOB_GEAR_0_WAKE_HALT = 0;
    enum int BOB_GEAR_1_SHOP_JSGF = 1;
    enum int BOB_GEAR_2_PHONETIC  = 2;

    BobAsrEngine* bob_asr_create(const(char)* hmm_dir, const(char)* dict_path, const(char)* phone_lm_path);
    void          bob_asr_destroy(BobAsrEngine* eng);
    int           bob_asr_set_gear_jsgf(BobAsrEngine* eng, int gear_id, const(char)* jsgf_text);
    int           bob_asr_switch_gear(BobAsrEngine* eng, int gear_id);
    int           bob_asr_get_gear(const(BobAsrEngine)* eng);
    int           bob_asr_has_word(BobAsrEngine* eng, const(char)* word);
    int           bob_asr_add_word(BobAsrEngine* eng, const(char)* word, const(char)* phones, int update);
    int           bob_asr_decode_utt(
        BobAsrEngine* eng,
        const(short)* pcm16_16k,
        size_t num_samples,
        char* out_hyp,
        size_t out_cap,
        int* out_score
    );
}

enum int MSG_NOSIGNAL_BOB = 0x4000;
enum float kAudioPi       = 3.14159265358979323846f;

// ----------------------------------------------------------------------------
// 1. @nogc 220 Hz - 3,700 Hz Bluetooth HFP 8 kHz CVSD Band-Limiting Filter
//    (Used in Gate 3 to prove recognition over real narrowband headset audio!)
// ----------------------------------------------------------------------------
struct BiquadFilter {
    float b0 = 1.0f, b1 = 0.0f, b2 = 0.0f;
    float a1 = 0.0f, a2 = 0.0f;
    float z1 = 0.0f, z2 = 0.0f;

    static BiquadFilter highPass(float fs, float fc, float q = 0.70710678f) @nogc nothrow {
        BiquadFilter f;
        float w0    = 2.0f * kAudioPi * fc / fs;
        float cosw0 = cosf(w0);
        float alpha = sinf(w0) / (2.0f * q);
        float a0    = 1.0f + alpha;
        f.b0 =  ((1.0f + cosw0) * 0.5f) / a0;
        f.b1 = -(1.0f + cosw0) / a0;
        f.b2 =  ((1.0f + cosw0) * 0.5f) / a0;
        f.a1 = (-2.0f * cosw0) / a0;
        f.a2 = (1.0f - alpha) / a0;
        return f;
    }

    static BiquadFilter lowPass(float fs, float fc, float q = 0.70710678f) @nogc nothrow {
        BiquadFilter f;
        float w0    = 2.0f * kAudioPi * fc / fs;
        float cosw0 = cosf(w0);
        float alpha = sinf(w0) / (2.0f * q);
        float a0    = 1.0f + alpha;
        f.b0 = ((1.0f - cosw0) * 0.5f) / a0;
        f.b1 = (1.0f - cosw0) / a0;
        f.b2 = ((1.0f - cosw0) * 0.5f) / a0;
        f.a1 = (-2.0f * cosw0) / a0;
        f.a2 = (1.0f - alpha) / a0;
        return f;
    }

    float step(float x) @nogc nothrow pure {
        float y = b0 * x + z1;
        z1 = b1 * x - a1 * y + z2;
        z2 = b2 * x - a2 * y;
        return y;
    }
}

/// Pass 16 kHz PCM16 through a 220 Hz HPF + 3,700 Hz LPF + 8 kHz CVSD decimate/reconstruct channel!
void simulateBluetoothHfp8kNogc(const(short)[] src16k, short[] dst16k) @nogc nothrow {
    size_t n = src16k.length < dst16k.length ? src16k.length : dst16k.length;
    if (n == 0) return;

    auto hp  = BiquadFilter.highPass(16_000.0f, 220.0f);
    auto lp1 = BiquadFilter.lowPass(16_000.0f, 3_700.0f);
    auto lp2 = BiquadFilter.lowPass(16_000.0f, 3_700.0f);

    // Pass 1: 220..3700 Hz band-limit, 2:1 decimate to 8 kHz + 12-bit CVSD slope quantization,
    // then 1:2 linear + LPF reconstruction back to 16 kHz PocketSphinx front-end rate
    float prev8k = 0.0f;
    for (size_t i = 0; i < n; i += 2) {
        float x0 = cast(float)src16k[i] / 32768.0f;
        float x1 = (i + 1 < n) ? (cast(float)src16k[i + 1] / 32768.0f) : x0;
        float y0 = lp1.step(hp.step(x0));
        float y1 = lp1.step(hp.step(x1));

        // 8 kHz sample with subtle CVSD quantization step
        float s8 = 0.5f * (y0 + y1);
        int q12  = cast(int)(s8 * 2048.0f);
        if (q12 >  2047) q12 =  2047;
        if (q12 < -2048) q12 = -2048;
        float cur8k = cast(float)q12 / 2048.0f;

        float r0 = lp2.step(0.5f * (prev8k + cur8k));
        float r1 = lp2.step(cur8k);
        prev8k   = cur8k;

        float out0 = r0 * 32767.0f;
        float out1 = r1 * 32767.0f;
        if (out0 >  32767.0f) out0 =  32767.0f;
        if (out0 < -32768.0f) out0 = -32768.0f;
        if (out1 >  32767.0f) out1 =  32767.0f;
        if (out1 < -32768.0f) out1 = -32768.0f;

        dst16k[i] = cast(short)out0;
        if (i + 1 < n) dst16k[i + 1] = cast(short)out1;
    }
}

// ----------------------------------------------------------------------------
// 2. 3-Gear PocketSphinx Speech Wrapper
// ----------------------------------------------------------------------------
class BobSpeechEngine {
    private BobAsrEngine*  _asr = null;
    private BobCartridgeDb _dbRef = null;
    private string         _whisperAuxUrl = "";
    private ulong          _gear1ActiveUntilMs = 0;
    private string         _dictPathUsed = "";
    private bool           _gear0Ok = false;
    private bool           _gear1Ok = false;
    private bool           _gear2Ok = false;
    private string[string] _cmudictCache;
    private bool           _cmudictLoaded = false;

    this(BobCartridgeDb db,
         string hmmDir = "/usr/share/pocketsphinx/model/en-us/en-us",
         string dictPath = "",
         string phoneLmPath = "") {
        _dbRef        = db;
        _whisperAuxUrl = environment.get("MECH_WHISPER_AUX_URL", "").strip();
        string resolvedDict = dictPath;
        if (resolvedDict.length == 0) {
            string envDict = environment.get("BOB_SHOP_DICT", "");
            if (envDict.length > 0 && exists(envDict)) {
                resolvedDict = envDict;
            } else if (exists("/usr/share/mech/cartridges/bob-shop.dict")) {
                resolvedDict = "/usr/share/mech/cartridges/bob-shop.dict";
            } else if (exists("cartridges/bob-shop.dict")) {
                resolvedDict = "cartridges/bob-shop.dict";
            } else {
                resolvedDict = "/usr/share/pocketsphinx/model/en-us/cmudict-en-us.dict";
            }
        }
        _dictPathUsed = resolvedDict;
        _asr = bob_asr_create(hmmDir.toStringz(), resolvedDict.toStringz(), phoneLmPath.toStringz());
        if (_asr !is null && db !is null) {
            reloadGrammars(db);
        }
    }

    ~this() {
        shutdown();
    }

    void shutdown() @nogc nothrow {
        if (_asr !is null) {
            bob_asr_destroy(_asr);
            _asr = null;
        }
    }

    bool isReady() const @nogc nothrow {
        return _asr !is null;
    }

    int currentGear() const @nogc nothrow {
        return (_asr !is null) ? bob_asr_get_gear(_asr) : 0;
    }

    bool switchGear(int gearId) @nogc nothrow {
        if (_asr is null) return false;
        return bob_asr_switch_gear(_asr, gearId) == 0;
    }

    bool hasWord(string w) {
        if (_asr is null || w.length == 0) return false;
        return bob_asr_has_word(_asr, w.toStringz()) != 0;
    }

    private void loadCmudictFallbackOnce() {
        if (_cmudictLoaded) return;
        _cmudictLoaded = true;
        string cmuPath = "/usr/share/pocketsphinx/model/en-us/cmudict-en-us.dict";
        if (!exists(cmuPath)) return;
        try {
            import std.file : readText;
            import std.string : splitLines;
            foreach (ln; readText(cmuPath).splitLines()) {
                if (ln.length == 0 || ln[0] == ';') continue;
                ptrdiff_t sp = ln.indexOf(' ');
                if (sp <= 0) continue;
                string w = ln[0 .. cast(size_t)sp].strip().toLower();
                if (w.indexOf('(') >= 0) continue;
                string ph = ln[cast(size_t)(sp + 1) .. $].strip();
                if (w.length > 0 && ph.length > 0) {
                    _cmudictCache[w] = ph;
                }
            }
        } catch (Throwable) {}
    }

    /// Ensure `word` exists in PocketSphinx's live dictionary (`bob-shop.dict` -> `cmudict` -> `@nogc` ARPAbet fallback).
    bool ensureWordRegistered(string rawWord) {
        if (_asr is null) return false;
        string w = rawWord.strip().toLower();
        if (w.length == 0) return false;
        if (hasWord(w)) return true;

        loadCmudictFallbackOnce();
        if (auto p = (w in _cmudictCache)) {
            if (bob_asr_add_word(_asr, w.toStringz(), (*p).toStringz(), 1) == 0) {
                return true;
            }
        }

        char[128] synthPhones = 0;
        if (synthesizeArpabetPhonesNogc(w, synthPhones)) {
            if (bob_asr_add_word(_asr, w.toStringz(), synthPhones.ptr, 1) == 0) {
                return true;
            }
        }
        return false;
    }

    bool setGearJsgfString(int gearId, string jsgfText) {
        if (_asr is null || jsgfText.length == 0) return false;
        bool ok = (bob_asr_set_gear_jsgf(_asr, gearId, jsgfText.toStringz()) == 0);
        if (gearId == BOB_GEAR_0_WAKE_HALT) _gear0Ok = ok;
        else if (gearId == BOB_GEAR_1_SHOP_JSGF) _gear1Ok = ok;
        else if (gearId == BOB_GEAR_2_PHONETIC) _gear2Ok = ok;
        return ok;
    }

    bool gear0CompiledOk() const @nogc nothrow { return _gear0Ok; }
    bool gear1CompiledOk() const @nogc nothrow { return _gear1Ok; }
    bool gear2CompiledOk() const @nogc nothrow { return _gear2Ok; }
    string dictPathUsed() const nothrow { return _dictPathUsed; }

    void reloadGrammars(BobCartridgeDb db) {
        if (_asr is null || db is null) return;
        string g0 = BobCartridgeDb.buildGear0Jsgf();
        string g1 = db.buildGear1Jsgf((string w) => ensureWordRegistered(w));
        string g2 = BobCartridgeDb.buildGear2Jsgf();
        _gear0Ok = (bob_asr_set_gear_jsgf(_asr, BOB_GEAR_0_WAKE_HALT, g0.toStringz()) == 0);
        _gear1Ok = (bob_asr_set_gear_jsgf(_asr, BOB_GEAR_1_SHOP_JSGF, g1.toStringz()) == 0);
        _gear2Ok = (bob_asr_set_gear_jsgf(_asr, BOB_GEAR_2_PHONETIC,  g2.toStringz()) == 0);
        bob_asr_switch_gear(_asr, BOB_GEAR_0_WAKE_HALT);
    }

    string decodeUtterance16k(const(short)[] pcm16k, out int outScore) {
        outScore = 0;
        if (_asr is null || pcm16k.length == 0) return "";
        char[256] hypBuf = 0;
        int sc = 0;
        int ok = bob_asr_decode_utt(_asr, pcm16k.ptr, pcm16k.length, hypBuf.ptr, hypBuf.length, &sc);
        outScore = sc;
        if (ok <= 0) return "";
        return cstrSlice(hypBuf.ptr, hypBuf.length).idup;
    }

    void configureWhisperAux(string whisperUrl, BobCartridgeDb db = null) {
        if (whisperUrl.strip().length > 0 && whisperUrl.strip().toLower() != "none") {
            _whisperAuxUrl = whisperUrl.strip();
        }
        if (db !is null) _dbRef = db;
    }

    bool hasWhisperAux() const nothrow {
        return _whisperAuxUrl.length > 0;
    }

    /// Optional local 127.0.0.1 AVX2 `whisper.cpp` (`whisper-server`) inference worker
    /// auto-seeded with `bob.db` vocabulary via `initial_prompt` (used ONLY after Gear-0
    /// PocketSphinx sub-20ms STOP/HALT/ORDER_66 check!).
    string transcribeWhisperAux16k(const(short)[] pcm16k) {
        if (_whisperAuxUrl.length == 0 || pcm16k.length < 800) return "";
        try {
            string u = _whisperAuxUrl;
            if (u.toLower().startsWith("http://")) u = u[7 .. $];
            ptrdiff_t sl = u.indexOf('/');
            string hostPort = (sl >= 0) ? u[0 .. cast(size_t)sl] : u;
            string path     = (sl >= 0) ? u[cast(size_t)sl .. $] : "/inference";
            string host     = "127.0.0.1";
            ushort port     = 12088;
            ptrdiff_t col   = hostPort.indexOf(':');
            if (col > 0) {
                host = hostPort[0 .. cast(size_t)col];
                port = hostPort[cast(size_t)(col + 1) .. $].to!ushort;
            } else if (hostPort.length > 0) {
                host = hostPort;
            }

            ubyte[44] wavHdr;
            buildWav48kMonoHeader(wavHdr, pcm16k.length, 16_000);
            string initPrompt = (_dbRef !is null) ? _dbRef.buildWhisperInitialPrompt() : "Mech-Bob, Order 66, backstop, sixteenth.";
            string boundary   = "----MechBobWhisperBoundary70";
            string partA = "--" ~ boundary ~ "\r\n" ~
                           "Content-Disposition: form-data; name=\"response_format\"\r\n\r\njson\r\n" ~
                           "--" ~ boundary ~ "\r\n" ~
                           "Content-Disposition: form-data; name=\"temperature\"\r\n\r\n0.0\r\n" ~
                           "--" ~ boundary ~ "\r\n" ~
                           "Content-Disposition: form-data; name=\"prompt\"\r\n\r\n" ~ initPrompt ~ "\r\n" ~
                           "--" ~ boundary ~ "\r\n" ~
                           "Content-Disposition: form-data; name=\"file\"; filename=\"utt.wav\"\r\n" ~
                           "Content-Type: audio/wav\r\n\r\n";
            string partB = "\r\n--" ~ boundary ~ "--\r\n";
            size_t totalLen = partA.length + wavHdr.length + pcm16k.length * short.sizeof + partB.length;

            scope sock = new TcpSocket();
            sock.setOption(SocketOptionLevel.SOCKET, SocketOption.RCVTIMEO, dur!"msecs"(1200));
            sock.setOption(SocketOptionLevel.SOCKET, SocketOption.SNDTIMEO, dur!"msecs"(1200));
            sock.connect(new InternetAddress(host, port));
            scope (exit) sock.close();

            string reqHdr = format(
                "POST %s HTTP/1.1\r\nHost: %s:%u\r\nContent-Type: multipart/form-data; boundary=%s\r\nContent-Length: %u\r\nConnection: close\r\n\r\n",
                path, host, cast(uint)port, boundary, totalLen
            );
            sock.send(cast(const(void)[])reqHdr);
            sock.send(cast(const(void)[])partA);
            sock.send(wavHdr[]);
            sock.send((cast(const(ubyte)*)pcm16k.ptr)[0 .. pcm16k.length * short.sizeof]);
            sock.send(cast(const(void)[])partB);

            char[4096] rbuf;
            string raw;
            while (raw.length < 32768) {
                ptrdiff_t nr = sock.receive(rbuf[]);
                if (nr <= 0) break;
                raw ~= rbuf[0 .. cast(size_t)nr];
            }
            ptrdiff_t hEnd = raw.indexOf("\r\n\r\n");
            if (hEnd < 0) return "";
            auto j = parseJSON(raw[cast(size_t)(hEnd + 4) .. $].strip());
            if ("text" in j && j["text"].type == JSONType.string) {
                return j["text"].str.strip();
            }
        } catch (Throwable) {}
        return "";
    }
}

// ----------------------------------------------------------------------------
// 3. :51998 Mech-Voice Client + < 20 ms Barge-In Priority Return Streamer
// ----------------------------------------------------------------------------
private bool parseHostPortIpv4(const(char)[] raw, out uint hostOrderIp, out ushort portOut, ushort defaultPort = 51998) @nogc nothrow pure {
    hostOrderIp = 0;
    portOut     = defaultPort;
    if (raw.length == 0 || eqIgnoreCase(raw, "none") || eqIgnoreCase(raw, "off")) return false;

    ptrdiff_t colon = -1;
    for (size_t i = 0; i < raw.length; ++i) {
        if (raw[i] == ':') { colon = cast(ptrdiff_t)i; break; }
    }
    const(char)[] hp = (colon > 0) ? raw[0 .. cast(size_t)colon] : raw;
    uint[4] octs = 0;
    size_t part = 0;
    bool hasD = false;
    for (size_t i = 0; i < hp.length; ++i) {
        char c = hp[i];
        if (c >= '0' && c <= '9') {
            octs[part] = octs[part] * 10u + cast(uint)(c - '0');
            if (octs[part] > 255u) return false;
            hasD = true;
        } else if (c == '.') {
            if (!hasD || part >= 3) return false;
            part++;
            hasD = false;
        } else {
            return false;
        }
    }
    if (!hasD || part != 3) return false;
    hostOrderIp = (octs[0] << 24) | (octs[1] << 16) | (octs[2] << 8) | octs[3];

    if (colon > 0 && cast(size_t)(colon + 1) < raw.length) {
        uint p = 0;
        for (size_t j = cast(size_t)(colon + 1); j < raw.length; ++j) {
            char c = raw[j];
            if (c < '0' || c > '9') return false;
            p = p * 10u + cast(uint)(c - '0');
            if (p > 65535u) return false;
        }
        if (p > 0) portOut = cast(ushort)p;
    }
    return true;
}

/// Outbound 48 kHz priority playback buffer with immediate < 20 ms crew barge-in mute
struct AuxPlaybackQueue {
    enum size_t CAP_SAMPS = 48_000 * 10; // 10 seconds @ 48 kHz
    short[]     pcm48;
    size_t      writeLen = 0;
    size_t      readPos  = 0;
    ushort      seq      = 0;
    uint        bargeInMutes = 0;

    void initStorage() {
        if (pcm48.length == 0) pcm48 = new short[](CAP_SAMPS);
        writeLen = 0;
        readPos  = 0;
    }

    bool isPlaying() const @nogc nothrow pure {
        return readPos < writeLen;
    }

    void enqueue48k(const(short)[] samples) @nogc nothrow {
        if (pcm48.length == 0 || samples.length == 0) return;
        size_t n = samples.length < pcm48.length ? samples.length : pcm48.length;
        memcpy(pcm48.ptr, samples.ptr, n * short.sizeof);
        readPos  = 0;
        writeLen = n;
    }

    /// Triggered within single 20 ms frame when crew speech arrives -> < 20 ms barge-in mute!
    bool triggerBargeInMute(ref ubyte[MechAuxReturnFrame.sizeof + 960 * short.sizeof] outFadeFrame, out size_t outBytes) @nogc nothrow {
        outBytes = 0;
        if (!isPlaying()) return false;
        // Emit one 5 ms cosine ramp-down frame and flush remainder immediately
        MechAuxReturnFrame hdr;
        hdr.format        = AUX_FMT_PCM16_48K;
        hdr.lane          = LANE_PRIORITY_VOICE;
        hdr.channel_group = 0;
        hdr.seq           = seq++;
        hdr.sample_rate   = 48_000;
        hdr.payload_len   = 960 * 2;

        short[960] fade = 0;
        size_t avail = writeLen - readPos;
        size_t ramp  = avail < 240 ? avail : 240; // 5.0 ms smooth mute
        for (size_t i = 0; i < ramp; ++i) {
            float w = 0.5f * (1.0f + cosf(kAudioPi * cast(float)i / cast(float)ramp));
            fade[i] = cast(short)(cast(float)pcm48[readPos + i] * w);
        }
        memcpy(outFadeFrame.ptr, &hdr, MechAuxReturnFrame.sizeof);
        memcpy(outFadeFrame.ptr + MechAuxReturnFrame.sizeof, fade.ptr, fade.sizeof);
        outBytes = outFadeFrame.sizeof;

        readPos  = 0;
        writeLen = 0;
        bargeInMutes++;
        return true;
    }

    bool popNext20msFrame(ref ubyte[MechAuxReturnFrame.sizeof + 960 * short.sizeof] outPkt, out size_t outBytes) @nogc nothrow {
        outBytes = 0;
        if (!isPlaying()) return false;
        size_t rem  = writeLen - readPos;
        size_t take = rem < 960 ? rem : 960;

        short[960] chunk = 0;
        memcpy(chunk.ptr, pcm48.ptr + readPos, take * short.sizeof);
        readPos += take;
        if (readPos >= writeLen) {
            readPos  = 0;
            writeLen = 0;
        }

        MechAuxReturnFrame hdr;
        hdr.format        = AUX_FMT_PCM16_48K;
        hdr.lane          = LANE_PRIORITY_VOICE;
        hdr.channel_group = 0;
        hdr.seq           = seq++;
        hdr.sample_rate   = 48_000;
        hdr.payload_len   = 960 * 2;

        memcpy(outPkt.ptr, &hdr, MechAuxReturnFrame.sizeof);
        memcpy(outPkt.ptr + MechAuxReturnFrame.sizeof, chunk.ptr, chunk.sizeof);
        outBytes = outPkt.sizeof;
        return true;
    }
}

/// Non-blocking :51998 AuxSend/AuxReturn bridge to `mech-voice`
class MechVoiceAuxBridge {
    private uint               _targetIpHost = 0;
    private ushort             _targetPort   = 51998;
    private bool               _configured   = false;
    private int                _tcpFd        = -1;
    private int                _udpFd        = -1;
    private bool               _connected    = false;
    private ulong              _lastRetryMs  = 0;

    private ubyte[8192]        _rxStreamBuf;
    private size_t             _rxStreamLen  = 0;

    // Utterance capture buffer @ 16 kHz (up to 8 seconds = 128,000 samples)
    private short[]            _uttBuf16k;
    private size_t             _uttLen       = 0;
    private uint               _uttSpeaker   = 1;
    private ulong              _lastVoiceMs  = 0;
    private uint               _holdWindowMs = EndpointRuleMs.COMPLETE_CLOSE_MS;

    private AuxPlaybackQueue   _playQueue;
    private short[]            _stitchBuf48k;
    private ulong              _rxFrames     = 0;
    private ulong              _txFrames     = 0;
    private shared bool        _micMuted     = false;
    private shared bool        _ttsMuted     = false;
    private shared bool        _pttActive    = false;
    private shared ubyte       _micSource    = 0; // 0=auto, 1=internal, 2=bluetooth

    this(string auxEndpoint) {
        _playQueue.initStorage();
        _uttBuf16k    = new short[](128_000);
        _stitchBuf48k = new short[](48_000 * 8);
        _configured   = parseHostPortIpv4(auxEndpoint, _targetIpHost, _targetPort, 51998);
        if (_configured) {
            _udpFd = socket(AF_INET, SOCK_DGRAM, 0);
            if (_udpFd >= 0) {
                int fl = fcntl(_udpFd, F_GETFL, 0);
                if (fl >= 0) fcntl(_udpFd, F_SETFL, fl | O_NONBLOCK);
            }
        }
    }

    ~this() {
        closeSockets();
    }

    bool isConfigured() const @nogc nothrow { return _configured; }
    bool isConnected()  const @nogc nothrow { return _connected && _tcpFd >= 0; }
    bool isPlaying()    const @nogc nothrow { return _playQueue.isPlaying(); }
    ulong rxFrames()    const @nogc nothrow { return _rxFrames; }
    ulong txFrames()    const @nogc nothrow { return _txFrames; }
    uint  bargeInCount()const @nogc nothrow { return _playQueue.bargeInMutes; }

    bool micMuted()  const @nogc nothrow { return atomicLoad!(MemoryOrder.acq)(_micMuted); }
    bool ttsMuted()  const @nogc nothrow { return atomicLoad!(MemoryOrder.acq)(_ttsMuted); }
    bool pttActive() const @nogc nothrow { return atomicLoad!(MemoryOrder.acq)(_pttActive); }
    string micSourceLabel() const @nogc nothrow {
        ubyte v = atomicLoad!(MemoryOrder.acq)(_micSource);
        if (v == 1) return "internal";
        if (v == 2) return "bluetooth";
        return "auto";
    }
    void setMicMuted(bool m)  @nogc nothrow { atomicStore!(MemoryOrder.rel)(_micMuted, m); }
    void setTtsMuted(bool m)  @nogc nothrow { atomicStore!(MemoryOrder.rel)(_ttsMuted, m); }
    void setPttActive(bool p) @nogc nothrow { atomicStore!(MemoryOrder.rel)(_pttActive, p); }
    void setMicSource(string s) @nogc nothrow {
        ubyte v = 0;
        if (eqIgnoreCase(s, "internal")) v = 1;
        else if (eqIgnoreCase(s, "bluetooth")) v = 2;
        atomicStore!(MemoryOrder.rel)(_micSource, v);
    }

    void closeSockets() @nogc nothrow {
        if (_tcpFd >= 0) { close(_tcpFd); _tcpFd = -1; }
        if (_udpFd >= 0) { close(_udpFd); _udpFd = -1; }
        _connected = false;
    }

    private void tryConnectNonBlocking(ulong nowMsVal) @nogc nothrow {
        if (!_configured || _tcpFd >= 0) return;
        if (_lastRetryMs > 0 && (nowMsVal - _lastRetryMs) < 5_000UL) return;
        _lastRetryMs = nowMsVal;

        int fd = socket(AF_INET, SOCK_STREAM, 0);
        if (fd < 0) return;
        int fl = fcntl(fd, F_GETFL, 0);
        if (fl >= 0) fcntl(fd, F_SETFL, fl | O_NONBLOCK);
        int one = 1;
        setsockopt(fd, IPPROTO_TCP, TCP_NODELAY, &one, cast(socklen_t)one.sizeof);

        sockaddr_in addr;
        memset(&addr, 0, addr.sizeof);
        addr.sin_family      = AF_INET;
        addr.sin_port        = htons(_targetPort);
        addr.sin_addr.s_addr = htonl(_targetIpHost);

        int rc = connect(fd, cast(const(sockaddr)*)&addr, cast(socklen_t)addr.sizeof);
        if (rc != 0 && errno != EINPROGRESS) {
            close(fd);
            return;
        }
        _tcpFd       = fd;
        _connected   = false;
        _rxStreamLen = 0;
    }

    private void sendAuxPacket(const(ubyte)* ptr, size_t len) @nogc nothrow {
        if (len == 0) return;
        if (_tcpFd >= 0 && _connected) {
            ptrdiff_t w = send(_tcpFd, ptr, len, MSG_NOSIGNAL_BOB);
            if (w > 0) {
                _txFrames++;
                return;
            }
            if (w < 0 && errno != EAGAIN && errno != EWOULDBLOCK && errno != EINTR) {
                close(_tcpFd);
                _tcpFd = -1;
                _connected = false;
            }
        }
        if (_udpFd >= 0 && _configured) {
            sockaddr_in addr;
            memset(&addr, 0, addr.sizeof);
            addr.sin_family      = AF_INET;
            addr.sin_port        = htons(_targetPort);
            addr.sin_addr.s_addr = htonl(_targetIpHost);
            sendto(_udpFd, ptr, len, 0, cast(const(sockaddr)*)&addr, cast(socklen_t)addr.sizeof);
            _txFrames++;
        }
    }

    void enqueueReplyAudio(const ref PhraseVaultEngine vault, const ref ExecutiveResponse resp) @nogc nothrow {
        if (ttsMuted() || resp.numVaultKeys == 0) return;
        ulong stUs = 0;
        size_t n48 = vault.stitchKeys48kNogc(resp.vaultKeys[0 .. resp.numVaultKeys], _stitchBuf48k, stUs);
        if (n48 > 0) {
            _playQueue.enqueue48k(_stitchBuf48k[0 .. n48]);
        }
    }

    void enqueuePcm48k(const(short)[] samples) @nogc nothrow {
        if (!ttsMuted() && samples.length > 0) {
            _playQueue.enqueue48k(samples);
        }
    }

    /// 20 ms tick: polls :51998 MUXS crew frames, enforces < 20 ms barge-in mute, runs 3-Gear ASR & streams MUXR
    void tick20ms(
        BobSpeechEngine speech,
        BobExecutive exec,
        ref PhraseVaultEngine vault,
        ulong nowMsVal
    ) {
        if (!_configured) return;
        tryConnectNonBlocking(nowMsVal);

        if (_tcpFd >= 0 && !_connected) {
            // Send 16-byte zero-payload MUXR handshake to switch mech-voice TCP slot into TCP_AUX_MODE_MUXS
            MechAuxReturnFrame hello;
            hello.payload_len = 0;
            ptrdiff_t w = send(_tcpFd, &hello, MechAuxReturnFrame.sizeof, MSG_NOSIGNAL_BOB);
            if (w == cast(ptrdiff_t)MechAuxReturnFrame.sizeof) {
                _connected = true;
            } else if (w < 0 && errno != EAGAIN && errno != EWOULDBLOCK && errno != EINTR) {
                close(_tcpFd);
                _tcpFd = -1;
            }
        }

        // 1. Drain incoming MechAuxSendFrame stream
        if (_tcpFd >= 0 && _connected) {
            while (_rxStreamLen < _rxStreamBuf.length) {
                ptrdiff_t nr = recv(_tcpFd, _rxStreamBuf.ptr + _rxStreamLen,
                                    _rxStreamBuf.length - _rxStreamLen, 0);
                if (nr < 0) {
                    if (errno == EINTR) continue;
                    if (errno != EAGAIN && errno != EWOULDBLOCK) {
                        close(_tcpFd);
                        _tcpFd     = -1;
                        _connected = false;
                    }
                    break;
                }
                if (nr == 0) {
                    close(_tcpFd);
                    _tcpFd     = -1;
                    _connected = false;
                    break;
                }
                _rxStreamLen += cast(size_t)nr;
            }

            while (_rxStreamLen >= MechAuxSendFrame.sizeof) {
                MechAuxSendFrame shdr = void;
                memcpy(&shdr, _rxStreamBuf.ptr, MechAuxSendFrame.sizeof);
                if (shdr.magic != MECH_AUX_SEND_MAGIC || shdr.version_ != MECH_AUX_VERSION || shdr.payload_len > 3840) {
                    _rxStreamLen = 0;
                    break;
                }
                size_t total = MechAuxSendFrame.sizeof + cast(size_t)shdr.payload_len;
                if (_rxStreamLen < total) break;

                _rxFrames++;
                const(short)* pcmPtr = cast(const(short)*)(_rxStreamBuf.ptr + MechAuxSendFrame.sizeof);
                size_t nSamps = shdr.payload_len / short.sizeof;

                // Crew voice activity & < 20 ms Barge-In Mute!
                if (!micMuted() && shdr.rms_q15 > 420) {
                    if (_playQueue.isPlaying()) {
                        ubyte[MechAuxReturnFrame.sizeof + 960 * short.sizeof] mutePkt = void;
                        size_t muteBytes = 0;
                        if (_playQueue.triggerBargeInMute(mutePkt, muteBytes)) {
                            sendAuxPacket(mutePkt.ptr, muteBytes);
                        }
                    }

                    _lastVoiceMs = nowMsVal;
                    if (shdr.speaker_token != 0) _uttSpeaker = shdr.speaker_token;

                    if (shdr.format == AUX_FMT_PCM16_16K) {
                        size_t space = _uttBuf16k.length - _uttLen;
                        size_t copyN = nSamps < space ? nSamps : space;
                        if (copyN > 0) {
                            memcpy(_uttBuf16k.ptr + _uttLen, pcmPtr, copyN * short.sizeof);
                            _uttLen += copyN;
                        }
                    } else if (shdr.format == AUX_FMT_PCM16_48K) {
                        size_t decN = nSamps / 3;
                        for (size_t i = 0; i < decN && _uttLen < _uttBuf16k.length; ++i) {
                            int avg = (cast(int)pcmPtr[i * 3] + 2 * cast(int)pcmPtr[i * 3 + 1] + cast(int)pcmPtr[i * 3 + 2]) / 4;
                            _uttBuf16k[_uttLen++] = cast(short)avg;
                        }
                    }
                }

                size_t rem = _rxStreamLen - total;
                if (rem > 0) memmove(_rxStreamBuf.ptr, _rxStreamBuf.ptr + total, rem);
                _rxStreamLen = rem;
            }
        }

        // 2. Endpoint detection with Tape-Measure Pause Rule (250 ms vs 1200 ms)
        if (_uttLen >= 1600 && (nowMsVal - _lastVoiceMs) >= _holdWindowMs) {
            if (speech !is null && speech.isReady()) {
                int score = 0;
                string hyp = speech.decodeUtterance16k(_uttBuf16k[0 .. _uttLen], score);
                if (hyp.length > 0) {
                    uint reqHold = computeEndpointHoldMs(hyp);
                    if (reqHold > _holdWindowMs && (nowMsVal - _lastVoiceMs) < reqHold) {
                        // Trailing connector ("and", "plus", "to") -> extend hold window to 1200 ms!
                        _holdWindowMs = reqHold;
                    } else {
                        const size_t capturedLen = _uttLen;
                        _uttLen       = 0;
                        _holdWindowMs = EndpointRuleMs.COMPLETE_CLOSE_MS;

                        int gear = speech.currentGear();
                        if (gear == BOB_GEAR_0_WAKE_HALT) {
                            if (eqIgnoreCase(hyp, "bob stop") || eqIgnoreCase(hyp, "bob halt") ||
                                eqIgnoreCase(hyp, "stop")     || eqIgnoreCase(hyp, "halt")) {
                                auto r = exec.processOperatorInput("bob stop", _uttSpeaker, nowMsVal, "beltpack");
                                enqueueReplyAudio(vault, r);
                            } else if (isOrder66Utterance(hyp)) {
                                auto r = exec.processOperatorInput("execute order 66", _uttSpeaker, nowMsVal, "beltpack");
                                enqueueReplyAudio(vault, r);
                            } else {
                                // Wake phrase ("hey bob") -> shift into Gear 1 Shop Domain Grammar!
                                speech.switchGear(BOB_GEAR_1_SHOP_JSGF);
                            }
                        } else {
                            // Sub-20ms Gear-0 emergency reflex preempts everything; otherwise allow optional AVX2 Whisper enrichment
                            if (!eqIgnoreCase(hyp, "stop") && !eqIgnoreCase(hyp, "halt") &&
                                !eqIgnoreCase(hyp, "bob stop") && !eqIgnoreCase(hyp, "bob halt") &&
                                !isOrder66Utterance(hyp) && speech.hasWhisperAux()) {
                                string wHyp = speech.transcribeWhisperAux16k(_uttBuf16k[0 .. capturedLen]);
                                if (wHyp.length > 0) hyp = wHyp;
                            }
                            auto r = exec.processOperatorInput(hyp, _uttSpeaker, nowMsVal, "beltpack");
                            enqueueReplyAudio(vault, r);
                            auto ds = cstrSlice(r.dialogState.ptr, r.dialogState.length);
                            if (eqIgnoreCase(ds, "CLARIFY_SYMBOL") || eqIgnoreCase(ds, "CLARIFY_TARGET")) {
                                speech.switchGear(BOB_GEAR_2_PHONETIC);
                            } else if (eqIgnoreCase(ds, "EXPECT_CONFIRM") || eqIgnoreCase(ds, "EXPECT_SLOT") || eqIgnoreCase(ds, "EXPECT_STUDIO_COMMIT") || eqIgnoreCase(ds, "TEACH_MODE")) {
                                speech.switchGear(BOB_GEAR_1_SHOP_JSGF);
                            } else {
                                speech.switchGear(BOB_GEAR_0_WAKE_HALT);
                            }
                        }
                    }
                } else {
                    _uttLen       = 0;
                    _holdWindowMs = EndpointRuleMs.COMPLETE_CLOSE_MS;
                }
            } else {
                _uttLen = 0;
            }
        }

        // 3. Stream next 20 ms (960-sample @ 48 kHz) LANE_PRIORITY_VOICE return frame
        if (_playQueue.isPlaying()) {
            ubyte[MechAuxReturnFrame.sizeof + 960 * short.sizeof] outPkt = void;
            size_t outBytes = 0;
            if (_playQueue.popNext20msFrame(outPkt, outBytes)) {
                sendAuxPacket(outPkt.ptr, outBytes);
            }
        }
    }
}
