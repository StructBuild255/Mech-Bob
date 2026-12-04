module bob.web_console;

// ============================================================================
// Mech-Bob v0.2.1 — Ship-Grade :12002 Engineering Cockpit, Ontology API &
// Persistent Warm Piper Neural TTS (Alan / Ryan + 32-Slot LRU WAV Cache)
// Routes:
//   GET  /               — Dual-Pane Dark Industrial Executive Cockpit
//   GET  /api/status     — Daemon RSS, Host OS, Preferred Voice, ASR & :51998
//   GET  /api/diagnose   — Livingstone2 root-cause + Host/NIC/EtherCAT/ECR60
//   GET  /api/gvl        — Dynamic /dev/shm/mech_gvl tag directory
//   GET  /api/cartridges — Deep SDO registers, fault codes, wiring, nuggets
//   GET  /api/nuggets    — List factory & user-defined persona_nuggets
//   POST /api/nuggets    — Add or remove persona_nuggets live
//   POST /api/voice      — Switch & persist neural voice ("alan" | "ryan")
//   POST /api/command    — 3-Layer Symbolic Resolver (display_text + spoken_text)
//   POST /api/alias      — One-click CLARIFY_SYMBOL binding into bob.db + rerun
//   POST /api/calibrate  — 2-point empirical tape-measure calibration
//   GET  /api/tts.wav    — 48 kHz mono RIFF WAV (Piper Neural TTS + LRU Cache)
// ============================================================================

import core.atomic : atomicLoad, MemoryOrder;
import core.sync.mutex : Mutex;
import core.stdc.string : memcpy, strlen;
import core.thread : Thread;
import core.time : dur;
import std.conv : to;
import std.format : format;
import std.json;
import std.socket : Socket, TcpSocket, InternetAddress, SocketOptionLevel, SocketOption;
import std.string : strip, split, splitLines, indexOf, startsWith, toLower, toStringz;

import bob.abi : cstrSlice, monoNs;
import bob.audio_edge : BobSpeechEngine, MechVoiceAuxBridge;
import bob.cartridge_db : BobCartridgeDb;
import bob.executive : BobExecutive, ExecutiveResponse;
import bob.ontology : ProprioceptiveSnapshot, LiveGvlDirectory, CausalDiagnosis,
    decodeCia402Statusword, formatGvlEntryValue, formatGvlQualityLabel, formatForPiperSpeech;
import bob.phrase_vault : PhraseVaultEngine, buildWav48kMonoHeader;
import bob.rational : ShopRational, parseShopExpression, computeCalibration2Pt;
import bob.security : ClearanceTier, clearanceTierLabel, normalizePeerIp;
import bob.studio_bridge : StudioBridge, PairedStationResult, BobStudioManifest, StudioRpcResult, RemoteStationTelemetry;

extern (C) @nogc nothrow {
    long        bob_get_rss_kb();
    int         bob_tts_set_voice(const(char)* voice_id);
    const(char)* bob_tts_get_voice();
    int         bob_tts_warmup(const(char)* voice_id);
    int         bob_tts_render_pcm16_voice(
        const(char)* voice_id,
        const(char)* text,
        int is_final_prosody,
        int target_rate_hz,
        int trim_silence,
        short* out_pcm,
        size_t max_samples
    );
}

private ulong fnv1a64(const(char)[] s) @nogc nothrow pure {
    ulong h = 14695981039346656037UL;
    foreach (char c; s) {
        h ^= cast(ulong)cast(ubyte)c;
        h *= 1099511628211UL;
    }
    return h;
}

private string urlDecodeParam(string raw) {
    char[] outBuf;
    outBuf.reserve(raw.length);
    size_t i = 0;
    while (i < raw.length) {
        if (raw[i] == '+') {
            outBuf ~= ' ';
            i++;
        } else if (raw[i] == '%' && i + 2 < raw.length) {
            int hexVal(char c) {
                if (c >= '0' && c <= '9') return c - '0';
                if (c >= 'a' && c <= 'f') return c - 'a' + 10;
                if (c >= 'A' && c <= 'F') return c - 'A' + 10;
                return -1;
            }
            int hi = hexVal(raw[i + 1]);
            int lo = hexVal(raw[i + 2]);
            if (hi >= 0 && lo >= 0) {
                outBuf ~= cast(char)((hi << 4) | lo);
                i += 3;
                continue;
            }
            outBuf ~= raw[i++];
        } else {
            outBuf ~= raw[i++];
        }
    }
    return cast(string)outBuf;
}

private string queryParamValue(string queryStr, string key) {
    if (queryStr.length == 0) return "";
    foreach (part; queryStr.split("&")) {
        ptrdiff_t eq = part.indexOf('=');
        if (eq > 0 && part[0 .. cast(size_t)eq] == key) {
            return urlDecodeParam(part[cast(size_t)(eq + 1) .. $]);
        }
    }
    return "";
}

private struct LruWavEntry {
    bool    inUse = false;
    string  voiceId;
    ulong   textHash = 0;
    ulong   lastUsedTick = 0;
    ubyte[] wavBytes;
}

class BobWebConsole {
    private string             _bindHost;
    private ushort             _bindPort;
    private BobCartridgeDb     _db;
    private BobExecutive       _exec;
    private PhraseVaultEngine* _vault;
    private BobSpeechEngine    _speech;
    private MechVoiceAuxBridge _aux;
    private shared(bool)*      _runningFlag;
    private TcpSocket          _listener;
    private Thread             _acceptThread;

    private Mutex              _wavMtx;
    private short[]            _apiStitchScratch;
    private string             _lastSpokenText = "Online and listening. Ready when you are.";
    private ulong              _ttsSeq = 1;
    private ulong              _lruTick = 0;
    private LruWavEntry[24]    _lruCache; // Bounded 24-utterance neural WAV cache (~6-10 MB max)
    private bool               _micMutedLocal = false;
    private bool               _ttsMutedLocal = false;
    private bool               _pttActiveLocal = false;
    private string             _micSourceLocal = "auto";

    // v0.7.4 User-Session PipeWire Voice Engine (`mech-bob-voice`) live bridge state
    private ulong              _voiceHeartbeatMs = 0;
    private string             _voiceState = "OFFLINE";
    private long               _voiceAwakeRemMs = 0;
    private string             _voiceSttEngine = "pocketsphinx";
    private double             _voiceRmsDbfs = -90.0;
    private int                _osMicPercent = 100;
    private bool               _osMicMuted = false;
    private string             _captureBackend = "pipewire";
    private string             _captureDevice = "default";
    private string             _lastHeardText = "";
    private ulong              _pttLatchSeq = 0;
    private ulong              _unmuteBoostSeq = 0;
    private ulong              _manifestVocabSeq = 1;

    this(
        string bindHost,
        ushort bindPort,
        BobCartridgeDb db,
        BobExecutive exec,
        PhraseVaultEngine* vault,
        BobSpeechEngine speech,
        MechVoiceAuxBridge aux,
        shared(bool)* runningFlag
    ) {
        _bindHost         = bindHost.length ? bindHost : "0.0.0.0";
        _bindPort         = bindPort > 0 ? bindPort : 12002;
        _db               = db;
        _exec             = exec;
        _vault            = vault;
        _speech           = speech;
        _aux              = aux;
        _runningFlag      = runningFlag;
        _wavMtx           = new Mutex();
        _apiStitchScratch = new short[](48_000 * 14);

        string initVoice = _db !is null ? _db.getPreferredVoice() : "alan";
        bob_tts_set_voice(initVoice.toStringz());
    }

    /// Synthesize or serve cached 48 kHz mono RIFF WAV for `(voiceId, spokenText)`
    private ubyte[] synthesizeOrGetCachedWav(
        string voiceId,
        string spokenText,
        out bool cacheHit,
        out ulong elapsedUs,
        out string resolvedVoice
    ) {
        ulong t0 = monoNs();
        resolvedVoice = (voiceId.strip().toLower() == "ryan") ? "ryan" : "alan";
        string cleanText = spokenText.strip();
        if (cleanText.length == 0) cleanText = "Standing by.";
        if (cleanText.length > 260) cleanText = cleanText[0 .. 260];
        ulong h = fnv1a64(cleanText);

        synchronized (_wavMtx) {
            // 1. Fast O(1) LRU lookup (< 0.1 ms on repeat playback!)
            foreach (ref slot; _lruCache) {
                if (slot.inUse && slot.voiceId == resolvedVoice && slot.textHash == h && slot.wavBytes.length > 44) {
                    slot.lastUsedTick = ++_lruTick;
                    ubyte[] copyOut = slot.wavBytes.dup;
                    cacheHit  = true;
                    ulong t1  = monoNs();
                    elapsedUs = (t1 >= t0) ? ((t1 - t0) / 1_000UL) : 1UL;
                    return copyOut;
                }
            }

            cacheHit = false;
            string piperPhoneticText = formatForPiperSpeech(cleanText);
            int rendered = bob_tts_render_pcm16_voice(
                resolvedVoice.toStringz(),
                piperPhoneticText.toStringz(),
                1,
                48_000,
                0,
                _apiStitchScratch.ptr,
                _apiStitchScratch.length
            );
            size_t n48 = (rendered > 0) ? cast(size_t)rendered : 4800;
            if (rendered <= 0) {
                _apiStitchScratch[0 .. n48] = 0;
            }

            ubyte[44] hdr;
            buildWav48kMonoHeader(hdr, n48, 48_000);
            size_t totalBytes = 44 + n48 * short.sizeof;
            ubyte[] wavBuf = new ubyte[](totalBytes);
            memcpy(wavBuf.ptr, hdr.ptr, 44);
            memcpy(wavBuf.ptr + 44, _apiStitchScratch.ptr, n48 * short.sizeof);

            // Insert into LRU cache if synthesis succeeded and size <= 1.2 MB
            if (rendered > 0 && totalBytes <= 1_200_000) {
                size_t victim = 0;
                ulong oldest  = ulong.max;
                for (size_t i = 0; i < _lruCache.length; ++i) {
                    if (!_lruCache[i].inUse) {
                        victim = i;
                        break;
                    }
                    if (_lruCache[i].lastUsedTick < oldest) {
                        oldest = _lruCache[i].lastUsedTick;
                        victim = i;
                    }
                }
                _lruCache[victim].inUse        = true;
                _lruCache[victim].voiceId      = resolvedVoice;
                _lruCache[victim].textHash     = h;
                _lruCache[victim].lastUsedTick = ++_lruTick;
                _lruCache[victim].wavBytes     = wavBuf;
            }

            ulong t1  = monoNs();
            elapsedUs = (t1 >= t0) ? ((t1 - t0) / 1_000UL) : 1UL;
            return wavBuf.dup;
        }
    }

    short[] renderProactivePcm48k(string spokenText) {
        bool hit = false;
        ulong us = 0;
        string usedV;
        string prefV = _db !is null ? _db.getPreferredVoice() : "alan";
        ubyte[] wav = synthesizeOrGetCachedWav(prefV, spokenText, hit, us, usedV);
        if (wav.length <= 44) return null;
        size_t nSamps = (wav.length - 44) / short.sizeof;
        short[] outPcm = new short[](nSamps);
        memcpy(outPcm.ptr, wav.ptr + 44, nSamps * short.sizeof);
        return outPcm;
    }

    bool start() {
        try {
            _listener = new TcpSocket();
            _listener.setOption(SocketOptionLevel.SOCKET, SocketOption.REUSEADDR, true);
            _listener.setOption(SocketOptionLevel.SOCKET, SocketOption.RCVTIMEO, dur!"msecs"(250));
            _listener.bind(new InternetAddress(_bindHost, _bindPort));
            _listener.listen(16);

            _acceptThread = new Thread(&acceptLoop, 512 * 1024);
            _acceptThread.isDaemon = true;
            _acceptThread.start();
            return true;
        } catch (Throwable) {
            return false;
        }
    }

    void stop() {
        try {
            if (_listener !is null) {
                _listener.close();
                _listener = null;
            }
        } catch (Throwable) {}
    }

    private static void safeCloseSocket(Socket s) nothrow {
        if (s is null) return;
        try { s.close(); } catch (Throwable) {}
    }

    private void acceptLoop() {
        while (_runningFlag is null || atomicLoad!(MemoryOrder.acq)(*_runningFlag)) {
            Socket client = null;
            try {
                if (_listener is null) break;
                client = _listener.accept();
            } catch (Throwable) {
                client = null;
            }
            if (client is null) continue;
            handleClient(client);
        }
    }

    private void handleClient(Socket sock) {
        scope (exit) safeCloseSocket(sock);
        try {
            string peerIp = "127.0.0.1";
            try {
                auto ra = sock.remoteAddress();
                if (ra !is null) peerIp = normalizePeerIp(ra.toAddrString());
            } catch (Throwable) {}

            sock.setOption(SocketOptionLevel.SOCKET, SocketOption.RCVTIMEO, dur!"msecs"(3000));
            sock.setOption(SocketOptionLevel.SOCKET, SocketOption.SNDTIMEO, dur!"msecs"(15000));

            char[8192] buf;
            string raw;
            ptrdiff_t hdrEnd = -1;
            size_t contentLen = 0;

            while (raw.length < 65536) {
                ptrdiff_t n = sock.receive(buf[]);
                if (n <= 0) break;
                raw ~= buf[0 .. cast(size_t)n];
                if (hdrEnd < 0) {
                    hdrEnd = raw.indexOf("\r\n\r\n");
                    if (hdrEnd >= 0) {
                        foreach (ln; raw[0 .. cast(size_t)hdrEnd].splitLines()) {
                            string low = ln.strip().toLower();
                            if (low.startsWith("content-length:")) {
                                contentLen = low["content-length:".length .. $].strip().to!size_t;
                            }
                        }
                    }
                }
                if (hdrEnd >= 0 && raw.length >= cast(size_t)(hdrEnd + 4) + contentLen) {
                    break;
                }
            }
            if (hdrEnd < 0) return;

            auto firstLine = raw[0 .. raw.indexOf("\r\n")].strip();
            ptrdiff_t sp1 = firstLine.indexOf(' ');
            ptrdiff_t sp2 = (sp1 > 0) ? firstLine.indexOf(' ', cast(size_t)(sp1 + 1)) : -1;
            if (sp1 <= 0 || sp2 <= sp1) return;

            string method   = firstLine[0 .. cast(size_t)sp1];
            string fullPath = firstLine[cast(size_t)(sp1 + 1) .. cast(size_t)sp2];
            ptrdiff_t qIdx  = fullPath.indexOf('?');
            string path     = (qIdx >= 0) ? fullPath[0 .. cast(size_t)qIdx] : fullPath;
            string queryStr = (qIdx >= 0 && cast(size_t)(qIdx + 1) < fullPath.length)
                ? fullPath[cast(size_t)(qIdx + 1) .. $] : "";
            string bodyStr  = raw[cast(size_t)(hdrEnd + 4) .. $];

            // Binary 48 kHz RIFF WAV route (Piper Neural TTS + LRU Cache)
            if (method == "GET" && path == "/api/tts.wav") {
                string qVoice = queryParamValue(queryStr, "voice");
                string qText  = queryParamValue(queryStr, "text");
                string prefV  = (qVoice.length > 0) ? qVoice : (_db !is null ? _db.getPreferredVoice() : "alan");
                string spkTxt;
                synchronized (_wavMtx) {
                    spkTxt = (qText.strip().length > 0) ? qText : _lastSpokenText;
                }

                bool hit = false;
                ulong synthUs = 0;
                string usedVoice;
                ubyte[] wavOut = synthesizeOrGetCachedWav(prefV, spkTxt, hit, synthUs, usedVoice);

                string hdrStr = format(
                    "HTTP/1.1 200 OK\r\n" ~
                    "Content-Type: audio/wav\r\n" ~
                    "Content-Length: %d\r\n" ~
                    "X-Bob-Voice: %s\r\n" ~
                    "X-Bob-Cache: %s\r\n" ~
                    "X-Bob-Synth-Us: %d\r\n" ~
                    "Cache-Control: no-store\r\n" ~
                    "Connection: close\r\n\r\n",
                    wavOut.length,
                    usedVoice,
                    hit ? "HIT" : "MISS",
                    synthUs
                );
                sock.send(cast(const(void)[])hdrStr);
                if (wavOut.length > 0) sock.send(wavOut);
                return;
            }

            int status = 200;
            string contentType = "application/json; charset=utf-8";
            string respPayload;

            if (method == "GET" && (path == "/" || path == "/index.html")) {
                _exec.notifyWebConsolePoll();
                contentType = "text/html; charset=utf-8";
                respPayload = buildConsoleHtml();
            } else if (method == "GET" && path == "/api/status") {
                _exec.notifyWebConsolePoll();
                respPayload = buildStatusJson(peerIp).toString();
            } else if (method == "GET" && path == "/api/deck") {
                _exec.notifyWebConsolePoll();
                uint tok = 1u;
                string tokStr = queryParamValue(queryStr, "speaker_token").strip();
                if (tokStr.length > 0) {
                    try { tok = tokStr.to!uint; } catch (Throwable) {}
                }
                respPayload = _exec.buildCommandDeckJson(tok).toString();
            } else if (method == "POST" && path == "/api/deck/select") {
                _exec.notifyWebConsolePoll();
                respPayload = handleDeckSelectPost(bodyStr, status).toString();
            } else if (method == "POST" && path == "/api/deck/exec") {
                _exec.notifyWebConsolePoll();
                respPayload = handleDeckExecPost(bodyStr, peerIp, status).toString();
            } else if (method == "GET" && path == "/api/security") {
                respPayload = buildSecurityJson(peerIp);
            } else if (method == "GET" && path == "/api/memory") {
                respPayload = _exec.memoryStatusJson().toString();
            } else if (method == "GET" && path == "/api/diagnose") {
                _exec.pollProprioceptionTick(false);
                auto curProp = _exec.proprioception();
                auto curDiag = _exec.currentDiagnosis();
                respPayload = buildDiagnoseJson(curProp, curDiag).toString();
            } else if (method == "GET" && path == "/api/gvl") {
                respPayload = buildGvlJson(queryStr).toString();
            } else if (method == "GET" && path == "/api/cartridges") {
                respPayload = buildCartridgesJson().toString();
            } else if (method == "GET" && path == "/api/events") {
                ulong sinceSeq = 0;
                string sParam = queryParamValue(queryStr, "since").strip();
                if (sParam.length > 0) {
                    try { sinceSeq = sParam.to!ulong; } catch (Throwable) {}
                }
                respPayload = _exec.eventsSinceJson(sinceSeq).toString();
            } else if (method == "GET" && path == "/api/rules") {
                respPayload = buildRulesJson().toString();
            } else if (method == "POST" && path == "/api/rules") {
                respPayload = handleRulesPost(bodyStr, peerIp, status).toString();
            } else if (method == "GET" && path == "/api/goap") {
                respPayload = _exec.goapAndStagerJson().toString();
            } else if (method == "POST" && path == "/api/goap") {
                respPayload = handleGoapPost(bodyStr, peerIp, status).toString();
            } else if (method == "GET" && path == "/api/maneuvers") {
                respPayload = buildManeuversJson().toString();
            } else if (method == "POST" && path == "/api/maneuvers") {
                respPayload = handleManeuversPost(bodyStr, peerIp, status).toString();
            } else if (method == "GET" && path == "/api/nuggets") {
                respPayload = buildNuggetsJson().toString();
            } else if (method == "POST" && path == "/api/nuggets") {
                respPayload = handleNuggetsPost(bodyStr, peerIp, status).toString();
            } else if (method == "POST" && path == "/api/voice") {
                respPayload = handleVoicePost(bodyStr, status).toString();
            } else if (method == "GET" && path == "/api/voice/vocab") {
                respPayload = buildVoiceVocabJson().toString();
            } else if (method == "POST" && path == "/api/voice/session") {
                respPayload = handleVoiceSessionPost(bodyStr, status).toString();
            } else if (method == "POST" && path == "/api/audio") {
                respPayload = handleAudioPost(bodyStr, status).toString();
            } else if (method == "POST" && (path == "/api/command" || path == "/api/ask")) {
                respPayload = handleCommandPost(bodyStr, peerIp, status).toString();
            } else if (method == "POST" && path == "/api/alias") {
                respPayload = handleAliasPost(bodyStr, peerIp, status).toString();
            } else if (method == "POST" && path == "/api/calibrate") {
                respPayload = handleCalibratePost(bodyStr, peerIp, status).toString();
            } else if (method == "GET" && path == "/api/stations") {
                respPayload = buildStationsJson().toString();
            } else if (method == "POST" && path == "/api/stations") {
                respPayload = handleStationsPost(bodyStr, status).toString();
            } else {
                status = 404;
                respPayload = `{"ok":false,"error":"Not Found"}`;
            }

            string statusMsg = (status == 200) ? "OK"
                             : (status == 403 ? "Forbidden"
                             : (status == 409 ? "Conflict"
                             : (status == 400 ? "Bad Request" : "Not Found")));
            string httpOut = format(
                "HTTP/1.1 %d %s\r\n" ~
                "Content-Type: %s\r\n" ~
                "Content-Length: %d\r\n" ~
                "Cache-Control: no-store\r\n" ~
                "Connection: close\r\n\r\n%s",
                status, statusMsg, contentType, respPayload.length, respPayload
            );
            sock.send(cast(const(void)[])httpOut);
        } catch (Throwable) {}
    }

    JSONValue buildStatusJson(string peerIp = "127.0.0.1") {
        auto prop = _exec.proprioception();
        auto diag = _exec.currentDiagnosis();
        auto sec  = _exec.security().statusFor(peerIp, 1);
        long rssKb = bob_get_rss_kb();
        string prefV = _db !is null ? _db.getPreferredVoice() : "alan";

        JSONValue j = parseJSON("{}");
        j["ok"]               = JSONValue(true);
        string dlgState, pendSum, actSt;
        _exec.activeDialogSnapshot(1, dlgState, pendSum, actSt);
        bool micM = _aux !is null ? _aux.micMuted()  : _micMutedLocal;
        bool ttsM = _aux !is null ? _aux.ttsMuted()  : _ttsMutedLocal;
        bool pttA = _aux !is null ? _aux.pttActive() : _pttActiveLocal;
        string micSrc = _aux !is null ? _aux.micSourceLabel() : _micSourceLocal;
        bool ttsPlay  = _aux !is null && _aux.isPlaying();

        ulong nowMsVal = monoNs() / 1_000_000UL;
        bool vOnline = false;
        string vState = "OFFLINE";
        long vAwakeRem = 0;
        string vStt = (_speech !is null && _speech.hasWhisperAux()) ? "whisper" : "pocketsphinx";
        double vDbfs = -90.0;
        int osMicPct = 100;
        bool osMicMut = false;
        string capBack = "pipewire";
        string capDev = "default";
        string lastHeard;
        string lastSpk;
        synchronized (_wavMtx) {
            vOnline = (_voiceHeartbeatMs > 0 && nowMsVal >= _voiceHeartbeatMs && (nowMsVal - _voiceHeartbeatMs) <= 2_500UL);
            if (vOnline) {
                vState    = _voiceState;
                vAwakeRem = _voiceAwakeRemMs;
                vStt      = _voiceSttEngine;
                vDbfs     = _voiceRmsDbfs;
            }
            osMicPct  = _osMicPercent;
            osMicMut  = _osMicMuted;
            capBack   = _captureBackend;
            capDev    = _captureDevice;
            lastHeard = _lastHeardText;
            lastSpk   = _lastSpokenText;
        }
        long pairedCnt = (_db !is null) ? cast(long)_db.snapshot().numPairedStudios : 0L;
        if (vOnline && (vState == "PTT_LISTENING" || vState == "AWAKE_LISTENING")) {
            pttA = (vState == "PTT_LISTENING");
        }
        if (vOnline && vState == "SPEAKING") {
            ttsPlay = true;
        }

        j["service"]          = JSONValue("mech-bob");
        j["version"]          = JSONValue("0.7.4");
        auto memDk = _exec.memoryStatusJson()["command_deck"];
        j["deck_open"]        = memDk["deck_open"];
        j["deck_seq"]         = memDk["deck_seq"];
        j["dialog_state"]     = JSONValue(dlgState);
        j["pending_summary"]  = JSONValue(pendSum);
        j["active_station"]   = JSONValue(actSt);
        j["paired_stations_count"] = JSONValue(pairedCnt);
        j["voice_online"]     = JSONValue(vOnline);
        j["voice_state"]      = JSONValue(vState);
        j["voice_awake_rem_ms"] = JSONValue(vAwakeRem);
        j["stt_engine"]       = JSONValue(vStt);
        j["mic_rms_dbfs"]     = JSONValue(vDbfs);
        j["os_mic_percent"]   = JSONValue(osMicPct);
        j["os_mic_muted"]     = JSONValue(osMicMut);
        j["capture_backend"]  = JSONValue(capBack);
        j["capture_device"]   = JSONValue(capDev);
        j["last_heard"]       = JSONValue(lastHeard);
        j["last_bob_spoken"]  = JSONValue(lastSpk);
        j["mic_muted"]        = JSONValue(micM);
        j["mic_source"]       = JSONValue(micSrc);
        j["ptt_active"]       = JSONValue(pttA);
        j["tts_muted"]        = JSONValue(ttsM);
        j["tts_playing"]      = JSONValue(ttsPlay);
        j["clearance_tier"]   = JSONValue(clearanceTierLabel(sec.callerTier));
        j["station_tier"]     = JSONValue(clearanceTierLabel(sec.stationTier));
        j["status_badge"]     = JSONValue(sec.statusBadge());
        j["order66_active"]   = JSONValue(sec.order66Active);
        j["caller_is_local"]  = JSONValue(sec.callerIsLocal);
        j["clearance_unrestricted"] = JSONValue(sec.unrestricted);
        j["clearance_ttl_sec"]= JSONValue(sec.remainingSec);
        j["granted_tty"]      = JSONValue(sec.grantedTty);
        j["preferred_voice"]  = JSONValue(prefV);
        j["tts_engine"]       = JSONValue("piper-neural-onnx");
        j["rss_kb"]           = JSONValue(rssKb);
        j["rss_mb"]           = JSONValue(cast(double)rssKb / 1024.0);
        j["rss_budget_mb"]    = JSONValue(65.0);
        j["mem_total_mb"]     = JSONValue(prop.memTotalMb);
        j["mem_used_mb"]      = JSONValue(prop.memUsedMb);
        j["mem_avail_mb"]     = JSONValue(prop.memAvailMb);
        j["uptime_sec"]       = JSONValue(prop.uptimeSec);
        j["load_1m"]          = JSONValue(prop.load1m);
        j["disk_free_gb"]     = JSONValue(prop.diskFreeGb);
        j["disk_total_gb"]    = JSONValue(prop.diskTotalGb);
        j["db_path"]          = JSONValue(_db.dbPath());
        j["vault_clips"]      = JSONValue(_vault !is null ? cast(long)_vault.numClips : 0L);
        j["asr_ready"]        = JSONValue(_speech !is null && _speech.isReady());
        j["asr_gear"]         = JSONValue(_speech !is null ? _speech.currentGear() : 0);
        j["aux_configured"]   = JSONValue(_aux !is null && _aux.isConfigured());
        j["aux_connected"]    = JSONValue(_aux !is null && _aux.isConnected());
        j["aux_rx_frames"]    = JSONValue(_aux !is null ? cast(long)_aux.rxFrames() : 0L);
        j["aux_tx_frames"]    = JSONValue(_aux !is null ? cast(long)_aux.txFrames() : 0L);
        j["barge_in_mutes"]   = JSONValue(_aux !is null ? cast(long)_aux.bargeInCount() : 0L);
        j["shm_mapped"]       = JSONValue(prop.shmMapped != 0);
        j["ecat_bus_up"]      = JSONValue(prop.ecatBusUp != 0);
        j["health_code"]      = JSONValue(diag.healthCode);
        j["root_cause_code"]  = JSONValue(cstrSlice(diag.rootCauseCode.ptr, diag.rootCauseCode.length).idup);
        return j;
    }

    private string buildSecurityJson(string peerIp) {
        auto sec = _exec.security().statusFor(peerIp, 1);
        JSONValue j = parseJSON("{}");
        j["ok"]                = JSONValue(true);
        j["caller_ip"]         = JSONValue(peerIp);
        j["caller_is_local"]   = JSONValue(sec.callerIsLocal);
        j["caller_tier"]         = JSONValue(clearanceTierLabel(sec.callerTier));
        j["station_tier"]        = JSONValue(clearanceTierLabel(sec.stationTier));
        j["status_badge"]        = JSONValue(sec.statusBadge());
        j["order66_active"]      = JSONValue(sec.order66Active);
        j["unrestricted"]        = JSONValue(sec.unrestricted);
        j["ttl_sec"]             = JSONValue(sec.remainingSec);
        j["granted_pid"]       = JSONValue(sec.grantedPid);
        j["granted_uid"]       = JSONValue(sec.grantedUid);
        j["granted_tty"]       = JSONValue(sec.grantedTty);
        j["allowed_lan_ip"]    = JSONValue(sec.allowedLanIp);
        j["beltpack_token"]    = JSONValue(sec.allowedBeltpackToken);
        j["http_unlock_allowed"] = JSONValue(false);
        j["recent_audit"]      = parseJSON(_db !is null ? _db.recentSecurityAuditJson(20) : "[]");
        return j.toString();
    }

    static JSONValue buildDiagnoseJson(const ref ProprioceptiveSnapshot prop, const ref CausalDiagnosis diag) {
        JSONValue j = parseJSON("{}");
        j["ok"]                           = JSONValue(true);
        j["version"]                      = JSONValue("0.7.4");
        j["health_code"]                  = JSONValue(diag.healthCode);
        j["severity"]                     = JSONValue(cstrSlice(diag.severity.ptr, diag.severity.length).idup);
        j["primary_rule_id"]              = JSONValue(cstrSlice(diag.primaryRuleId.ptr, diag.primaryRuleId.length).idup);
        j["root_cause_code"]              = JSONValue(cstrSlice(diag.rootCauseCode.ptr, diag.rootCauseCode.length).idup);
        j["plain_english"]                = JSONValue(cstrSlice(diag.plainEnglish.ptr, diag.plainEnglish.length).idup);
        j["remediation_cmd"]              = JSONValue(cstrSlice(diag.remediationCmd.ptr, diag.remediationCmd.length).idup);
        j["suppressed_downstream_alarms"] = JSONValue(cstrSlice(diag.suppressedAlarms.ptr, diag.suppressedAlarms.length).idup);
        j["drive_fault_detail"]           = JSONValue(cstrSlice(diag.driveFaultDetail.ptr, diag.driveFaultDetail.length).idup);
        j["drive_hardware_rule"]          = JSONValue(cstrSlice(diag.driveHardwareRule.ptr, diag.driveHardwareRule.length).idup);

        double tempC = cast(double)prop.cpuTempMilliC / 1000.0;
        JSONValue host = parseJSON("{}");
        host["cpu_model"]      = JSONValue(cstrSlice(prop.cpuModel.ptr, prop.cpuModel.length).idup);
        host["cpu_cores"]      = JSONValue(prop.cpuCores);
        host["bob_pinned_cpu"] = JSONValue(prop.bobPinnedCpu);
        host["cpu_temp_c"]     = JSONValue(tempC);
        host["cpu_temp_f"]     = JSONValue(tempC * 9.0 / 5.0 + 32.0);
        host["throttle_count"] = JSONValue(prop.thermalThrottleCnt);
        host["bob_rss_mb"]     = JSONValue(cast(double)prop.bobRssKb / 1024.0);
        host["mem_total_mb"]   = JSONValue(prop.memTotalMb);
        host["mem_used_mb"]    = JSONValue(prop.memUsedMb);
        host["mem_avail_mb"]   = JSONValue(prop.memAvailMb);
        host["uptime_sec"]     = JSONValue(prop.uptimeSec);
        host["load_1m"]        = JSONValue(prop.load1m);
        host["load_5m"]        = JSONValue(prop.load5m);
        host["disk_total_gb"]  = JSONValue(prop.diskTotalGb);
        host["disk_free_gb"]   = JSONValue(prop.diskFreeGb);
        host["disk_used_pct"]  = JSONValue(prop.diskUsedPct);
        j["host"] = host;

        JSONValue nic = parseJSON("{}");
        nic["iface"]               = JSONValue(cstrSlice(prop.ecatIface.ptr, prop.ecatIface.length).idup);
        nic["present"]             = JSONValue(prop.nicPresent != 0);
        nic["carrier"]             = JSONValue(prop.nicCarrier);
        nic["operstate"]           = JSONValue(cstrSlice(prop.nicOperstate.ptr, prop.nicOperstate.length).idup);
        nic["speed_mbps"]          = JSONValue(prop.nicSpeedMbps);
        nic["carrier_down_count"]  = JSONValue(prop.nicCarrierDownCount);
        nic["carrier_down_delta"]  = JSONValue(prop.nicCarrierDownDelta);
        nic["rx_crc_errors"]       = JSONValue(prop.nicRxCrcErrors);
        nic["rx_crc_delta"]        = JSONValue(prop.nicRxCrcDelta);
        nic["rx_errors"]           = JSONValue(prop.nicRxErrors);
        nic["tx_errors"]           = JSONValue(prop.nicTxErrors);
        nic["rx_dropped"]          = JSONValue(prop.nicRxDropped);
        nic["tx_dropped"]          = JSONValue(prop.nicTxDropped);
        nic["tx_dropped_delta"]    = JSONValue(prop.nicTxDroppedDelta);
        nic["rx_packets"]          = JSONValue(prop.nicRxPackets);
        nic["tx_packets"]          = JSONValue(prop.nicTxPackets);
        nic["lan_iface"]           = JSONValue(cstrSlice(prop.lanIface.ptr, prop.lanIface.length).idup);
        nic["lan_ipv4"]            = JSONValue(cstrSlice(prop.lanIpv4.ptr, prop.lanIpv4.length).idup);
        j["nic"] = nic;

        JSONValue ecat = parseJSON("{}");
        ecat["shm_mapped"]         = JSONValue(prop.shmMapped != 0);
        ecat["studio_online"]      = JSONValue(prop.studioOnline != 0);
        ecat["heartbeat_stale"]    = JSONValue(prop.studioHeartbeatStale != 0);
        ecat["num_globals"]        = JSONValue(prop.numGlobals);
        ecat["bus_up"]             = JSONValue(prop.ecatBusUp != 0);
        ecat["heartbeat"]          = JSONValue(prop.ecatHeartbeat);
        ecat["slave_count"]        = JSONValue(prop.ecatSlaveCount);
        ecat["wkc_expected"]       = JSONValue(prop.ecatWkcExpected);
        ecat["wkc_actual"]         = JSONValue(prop.ecatWkcActual);
        ecat["cycle_jitter_us"]    = JSONValue(prop.ecatCycleJitterUs);
        j["ethercat"] = ecat;

        ShopRational posRat = ShopRational.make(cast(long)(prop.axisActualPosIn * 10000.0), 10000);
        char[64] mixB = 0, decB = 0;
        posRat.formatMixed64(mixB);
        posRat.formatDecimal(decB);
        int swShow = (prop.ecatBusUp != 0 || prop.driveStatusword != 0) ? prop.driveStatusword : prop.driveRawStatusword;

        JSONValue drv = parseJSON("{}");
        drv["statusword"]          = JSONValue(swShow);
        drv["statusword_hex"]      = JSONValue(format("0x%04X", swShow & 0xFFFF));
        drv["statusword_quality"]  = JSONValue(decodeCia402Statusword(swShow, prop.driveQuality, prop.ecatBusUp));
        drv["error_code"]          = JSONValue(prop.driveErrorCode);
        drv["error_code_hex"]      = JSONValue(format("0x%04X", prop.driveErrorCode & 0xFFFF));
        drv["actual_pos_pulses"]   = JSONValue(prop.driveActualPosPulses);
        drv["axis_fault_code"]     = JSONValue(prop.axisFaultCode);
        drv["axis_is_enabled"]     = JSONValue(prop.axisIsEnabled != 0);
        drv["axis_is_homed"]       = JSONValue(prop.axisIsHomed != 0);
        drv["manual_lease"]        = JSONValue((prop.axisManualLease != 0) || (prop.driveManualLease != 0));
        drv["axis_actual_pos_in"]  = JSONValue(prop.axisActualPosIn);
        drv["pos_mixed_64"]        = JSONValue(cstrSlice(mixB.ptr, mixB.length).idup);
        drv["pos_decimal_in"]      = JSONValue(cstrSlice(decB.ptr, decB.length).idup);
        drv["axis_estop"]          = JSONValue(prop.axisEStop != 0);
        j["drive"] = drv;

        JSONValue th = parseJSON("{}");
        th["cpu_temp_c"]           = JSONValue(tempC);
        th["cpu_temp_f"]           = JSONValue(tempC * 9.0 / 5.0 + 32.0);
        th["throttle_count"]       = JSONValue(prop.thermalThrottleCnt);
        j["thermal"] = th;
        return j;
    }

    private JSONValue buildGvlJson(string queryStr = "") {
        string qFilter   = queryParamValue(queryStr, "q").strip().toLower();
        string famFilter = queryParamValue(queryStr, "family").strip().toLower();

        JSONValue j = parseJSON("{}");
        j["ok"]    = JSONValue(true);

        static immutable string[4] kTypes = ["FLOAT", "INT", "BOOL", "STRING"];
        JSONValue[] rows;
        _exec.visitGvlDirectory((const ref LiveGvlDirectory gvl) {
            for (size_t i = 0; i < gvl.count; ++i) {
                auto e = &gvl.entries[i];
                string fk  = cstrSlice(e.fullKey.ptr, e.fullKey.length).idup;
                string fam = cstrSlice(e.family.ptr, e.family.length).idup;
                if (famFilter.length > 0 && fam.toLower().indexOf(famFilter) != 0 && fk.toLower().indexOf(famFilter ~ ".") != 0) {
                    continue;
                }
                string valStr = formatGvlEntryValue(*e);
                if (qFilter.length > 0 && fk.toLower().indexOf(qFilter) < 0 && valStr.toLower().indexOf(qFilter) < 0) {
                    continue;
                }

                JSONValue r = parseJSON("{}");
                r["tag"]       = JSONValue(fk);
                r["family"]    = JSONValue(fam);
                r["name"]      = JSONValue(cstrSlice(e.name.ptr, e.name.length).idup);
                r["type"]      = JSONValue(e.varType < 4 ? kTypes[e.varType] : "FLOAT");
                r["quality"]   = JSONValue(formatGvlQualityLabel(e.quality));
                r["value"]     = JSONValue(valStr);
                r["forced"]    = JSONValue(e.forced != 0);
                r["read_only"] = JSONValue(e.readOnly != 0);
                rows ~= r;
            }
        });
        j["count"] = JSONValue(cast(long)rows.length);
        j["tags"]  = JSONValue(rows);
        return j;
    }

    private JSONValue packExecutiveResponseJson(const ref ExecutiveResponse r) {
        JSONValue outJ = parseJSON("{}");
        string dispStr = cstrSlice(r.replyText.ptr, r.replyText.length).idup;
        string spkStr  = cstrSlice(r.spokenText.ptr, r.spokenText.length).idup;
        if (spkStr.length == 0) spkStr = dispStr;
        string dState  = cstrSlice(r.dialogState.ptr, r.dialogState.length).idup;
        string prefV   = _db !is null ? _db.getPreferredVoice() : "alan";

        ulong seq;
        synchronized (_wavMtx) {
            _lastSpokenText = spkStr;
            seq = ++_ttsSeq;
        }

        ulong stitchUs = 0;
        if (_aux !is null && _aux.isConfigured() && _vault !is null && r.numVaultKeys > 0) {
            _aux.enqueueReplyAudio(*_vault, r);
        }

        outJ["ok"]           = JSONValue(r.ok);
        outJ["layer"]        = JSONValue(cstrSlice(r.layer.ptr, r.layer.length).idup);
        outJ["concept_id"]   = JSONValue(cstrSlice(r.conceptId.ptr, r.conceptId.length).idup);
        outJ["data_source"]  = JSONValue(cstrSlice(r.dataSource.ptr, r.dataSource.length).idup);
        outJ["proof_badge"]  = JSONValue(cstrSlice(r.proofBadge.ptr, r.proofBadge.length).idup);
        outJ["elapsed_us"]   = JSONValue(cast(long)r.elapsedUs);
        outJ["elapsed_ms"]   = JSONValue(cast(double)r.elapsedUs / 1000.0);
        outJ["stitch_us"]    = JSONValue(cast(long)stitchUs);
        outJ["atom"]         = JSONValue(cstrSlice(r.atomExecuted.ptr, r.atomExecuted.length).idup);
        outJ["dialog_state"] = JSONValue(dState);
        outJ["display_text"] = JSONValue(dispStr);
        outJ["spoken_text"]  = JSONValue(spkStr);
        outJ["reply"]        = JSONValue(dispStr);
        outJ["voice"]        = JSONValue(prefV);
        outJ["audio_url"]    = JSONValue(format("/api/tts.wav?last=1&voice=%s&seq=%d", prefV, seq));

        if (r.hasCalcValue && r.calcValue.valid) {
            char[64] impB = 0, mixB = 0, decB = 0;
            r.calcValue.formatImproper(impB);
            r.calcValue.formatMixed64(mixB);
            r.calcValue.formatDecimal(decB);
            outJ["rational"]   = JSONValue(cstrSlice(impB.ptr, impB.length).idup);
            outJ["mixed_64"]   = JSONValue(cstrSlice(mixB.ptr, mixB.length).idup);
            outJ["decimal_in"] = JSONValue(cstrSlice(decB.ptr, decB.length).idup);
            outJ["thou"]       = JSONValue(r.calcValue.toThou());
        }

        JSONValue[] actions;
        if (dState == "EXPECT_CONFIRM") {
            actions ~= parseJSON(`{"label":"SAY GO (Confirm)","kind":"cmd","cmd":"go","style":"go"}`);
            actions ~= parseJSON(`{"label":"CANCEL","kind":"cmd","cmd":"cancel","style":"warn"}`);
        } else if (dState == "EXPECT_SLOT") {
            actions ~= parseJSON(`{"label":"CANCEL SLOT","kind":"cmd","cmd":"cancel","style":"warn"}`);
        } else if (dState == "EXPECT_STUDIO_COMMIT") {
            actions ~= parseJSON(`{"label":"COMMIT TO MECH-STUDIO (.bak + apply)","kind":"cmd","cmd":"commit","style":"go"}`);
            actions ~= parseJSON(`{"label":"DISCARD BLUEPRINT","kind":"cmd","cmd":"cancel","style":"warn"}`);
        } else if (dState == "CLARIFY_SYMBOL" || dState == "CLARIFY_TARGET") {
            string unkTerm = cstrSlice(r.unknownTerm.ptr, r.unknownTerm.length).idup;
            string origQ   = cstrSlice(r.originalQuery.ptr, r.originalQuery.length).idup;
            outJ["unknown_term"]   = JSONValue(unkTerm);
            outJ["original_query"] = JSONValue(origQ);

            JSONValue[] cands;
            for (size_t i = 0; i < r.numClarifyCandidates; ++i) {
                auto c = &r.clarifyCandidates[i];
                JSONValue cj = parseJSON("{}");
                cj["label"]       = JSONValue(cstrSlice(c.label.ptr, c.label.length).idup);
                cj["bind_kind"]   = JSONValue(cstrSlice(c.bindKind.ptr, c.bindKind.length).idup);
                cj["bind_target"] = JSONValue(cstrSlice(c.bindTarget.ptr, c.bindTarget.length).idup);
                cj["term"]        = JSONValue(unkTerm);
                cj["rerun_query"] = JSONValue(origQ);
                cands ~= cj;
            }
            outJ["clarify_candidates"] = JSONValue(cands);
        }
        outJ["contextual_actions"] = JSONValue(actions);
        return outJ;
    }

    private JSONValue handleVoicePost(string bodyStr, out int statusOut) {
        statusOut = 200;
        JSONValue outJ = parseJSON("{}");
        try {
            auto req = parseJSON(bodyStr.length ? bodyStr : "{}");
            string rawV = ("voice" in req && req["voice"].type == JSONType.string) ? req["voice"].str.strip().toLower() : "alan";
            string chosen = (rawV == "ryan") ? "ryan" : "alan";

            if (_db !is null) _db.setPreferredVoice(chosen);

            // Spawn background warm-up so switching voice is instant over HTTP while ONNX loads on CPU 0
            string bgVoice = chosen;
            auto warmThread = new Thread({
                bob_tts_warmup(bgVoice.toStringz());
            }, 512 * 1024);
            warmThread.isDaemon = true;
            warmThread.start();

            outJ["ok"]              = JSONValue(true);
            outJ["preferred_voice"] = JSONValue(chosen);
            outJ["label"]           = JSONValue(chosen == "ryan" ? "RYAN [Shop US]" : "ALAN [Ship AI]");
            return outJ;
        } catch (Throwable e) {
            statusOut = 400;
            outJ["ok"] = JSONValue(false);
            outJ["error"] = JSONValue(e.msg);
            return outJ;
        }
    }

    JSONValue handleAudioPost(string bodyStr, out int statusOut) {
        statusOut = 200;
        JSONValue outJ = parseJSON("{}");
        try {
            auto req = parseJSON(bodyStr.length ? bodyStr : "{}");
            synchronized (_wavMtx) {
                if ("toggle_mic" in req && req["toggle_mic"].type == JSONType.true_) {
                    bool cur = _aux !is null ? _aux.micMuted() : _micMutedLocal;
                    _micMutedLocal = !cur;
                    if (_aux !is null) _aux.setMicMuted(_micMutedLocal);
                } else if ("mic_muted" in req && (req["mic_muted"].type == JSONType.true_ || req["mic_muted"].type == JSONType.false_)) {
                    _micMutedLocal = (req["mic_muted"].type == JSONType.true_);
                    if (_aux !is null) _aux.setMicMuted(_micMutedLocal);
                }
                if ("tts_muted" in req && (req["tts_muted"].type == JSONType.true_ || req["tts_muted"].type == JSONType.false_)) {
                    _ttsMutedLocal = (req["tts_muted"].type == JSONType.true_);
                    if (_aux !is null) _aux.setTtsMuted(_ttsMutedLocal);
                }
                if ("ptt_active" in req && (req["ptt_active"].type == JSONType.true_ || req["ptt_active"].type == JSONType.false_)) {
                    _pttActiveLocal = (req["ptt_active"].type == JSONType.true_);
                    if (_aux !is null) _aux.setPttActive(_pttActiveLocal);
                    if (_speech !is null && _speech.isReady()) {
                        _speech.switchGear(_pttActiveLocal ? 1 : 0);
                    }
                }
                if ("ptt_latch" in req && req["ptt_latch"].type == JSONType.true_) {
                    _micMutedLocal  = false;
                    _pttActiveLocal = !_pttActiveLocal;
                    _pttLatchSeq++;
                    if (_aux !is null) {
                        _aux.setMicMuted(false);
                        _aux.setPttActive(_pttActiveLocal);
                    }
                    if (_speech !is null && _speech.isReady()) {
                        _speech.switchGear(_pttActiveLocal ? 1 : 0);
                    }
                }
                if ("unmute_boost_os_mic" in req && req["unmute_boost_os_mic"].type == JSONType.true_) {
                    _micMutedLocal = false;
                    _osMicMuted    = false;
                    _osMicPercent  = 85;
                    _unmuteBoostSeq++;
                    if (_aux !is null) _aux.setMicMuted(false);
                }
                if ("mic_source" in req && req["mic_source"].type == JSONType.string) {
                    string ms = req["mic_source"].str.strip().toLower();
                    if (ms == "internal" || ms == "bluetooth" || ms == "auto") {
                        _micSourceLocal = ms;
                        if (_aux !is null) _aux.setMicSource(ms);
                    }
                }
            }
            outJ["ok"]               = JSONValue(true);
            outJ["mic_muted"]        = JSONValue(_aux !is null ? _aux.micMuted()  : _micMutedLocal);
            outJ["tts_muted"]        = JSONValue(_aux !is null ? _aux.ttsMuted()  : _ttsMutedLocal);
            outJ["ptt_active"]       = JSONValue(_aux !is null ? _aux.pttActive() : _pttActiveLocal);
            outJ["ptt_latch_seq"]    = JSONValue(cast(long)_pttLatchSeq);
            outJ["unmute_boost_seq"] = JSONValue(cast(long)_unmuteBoostSeq);
            outJ["mic_source"]       = JSONValue(_aux !is null ? _aux.micSourceLabel() : _micSourceLocal);
            return outJ;
        } catch (Throwable e) {
            statusOut = 400;
            outJ["ok"]    = JSONValue(false);
            outJ["error"] = JSONValue(e.msg);
            return outJ;
        }
    }

    JSONValue buildVoiceVocabJson() {
        JSONValue j = parseJSON("{}");
        j["ok"] = JSONValue(true);
        ulong mSeq;
        synchronized (_wavMtx) { mSeq = _manifestVocabSeq; }
        j["manifest_seq"]   = JSONValue(cast(long)mSeq);
        j["whisper_prompt"] = JSONValue(_db !is null ? _db.buildWhisperInitialPrompt() : "Mech-Bob, Order 66, YouTube, Command Deck.");
        j["gear0_jsgf"]     = JSONValue(BobCartridgeDb.buildGear0Jsgf());
        j["gear1_jsgf"]     = JSONValue(_db !is null ? _db.buildGear1Jsgf(null) : BobCartridgeDb.buildGear0Jsgf());
        JSONValue[] cw;
        if (_db !is null) {
            foreach (w; _db.extractDynamicAsrWords()) cw ~= JSONValue(w);
        }
        j["custom_words"]   = JSONValue(cw);
        return j;
    }

    JSONValue handleVoiceSessionPost(string bodyStr, out int statusOut) {
        statusOut = 200;
        JSONValue outJ = parseJSON("{}");
        try {
            auto req = parseJSON(bodyStr.length ? bodyStr : "{}");
            ulong nowMsVal = monoNs() / 1_000_000UL;
            bool micM, ttsM;
            string micSrc, lastSpk, prefV;
            ulong pttSeq, boostSeq, manSeq, ttsSeqCur;

            synchronized (_wavMtx) {
                _voiceHeartbeatMs = nowMsVal;
                if ("state" in req && req["state"].type == JSONType.string) _voiceState = req["state"].str;
                if ("awake_rem_ms" in req && req["awake_rem_ms"].type == JSONType.integer) _voiceAwakeRemMs = req["awake_rem_ms"].integer;
                if ("stt_engine" in req && req["stt_engine"].type == JSONType.string) _voiceSttEngine = req["stt_engine"].str;
                if ("rms_dbfs" in req) {
                    _voiceRmsDbfs = (req["rms_dbfs"].type == JSONType.float_) ? req["rms_dbfs"].floating : cast(double)req["rms_dbfs"].integer;
                }
                if ("os_mic_percent" in req && req["os_mic_percent"].type == JSONType.integer) _osMicPercent = cast(int)req["os_mic_percent"].integer;
                if ("os_mic_muted" in req) _osMicMuted = (req["os_mic_muted"].type == JSONType.true_);
                if ("capture_backend" in req && req["capture_backend"].type == JSONType.string) _captureBackend = req["capture_backend"].str;
                if ("capture_device" in req && req["capture_device"].type == JSONType.string) _captureDevice = req["capture_device"].str;
                if ("last_heard" in req && req["last_heard"].type == JSONType.string && req["last_heard"].str.length > 0) {
                    _lastHeardText = req["last_heard"].str;
                }
                if ("ptt_cleared" in req && req["ptt_cleared"].type == JSONType.true_) {
                    _pttActiveLocal = false;
                    if (_aux !is null) _aux.setPttActive(false);
                }

                micM      = _aux !is null ? _aux.micMuted()  : _micMutedLocal;
                ttsM      = _aux !is null ? _aux.ttsMuted()  : _ttsMutedLocal;
                micSrc    = _aux !is null ? _aux.micSourceLabel() : _micSourceLocal;
                pttSeq    = _pttLatchSeq;
                boostSeq  = _unmuteBoostSeq;
                manSeq    = _manifestVocabSeq;
                ttsSeqCur = _ttsSeq;
                lastSpk   = _lastSpokenText;
            }
            prefV = _db !is null ? _db.getPreferredVoice() : "alan";

            outJ["ok"]               = JSONValue(true);
            outJ["mic_muted"]        = JSONValue(micM);
            outJ["tts_muted"]        = JSONValue(ttsM);
            outJ["mic_source"]       = JSONValue(micSrc);
            outJ["preferred_voice"]  = JSONValue(prefV);
            outJ["ptt_latch_seq"]    = JSONValue(cast(long)pttSeq);
            outJ["unmute_boost_seq"] = JSONValue(cast(long)boostSeq);
            outJ["manifest_seq"]     = JSONValue(cast(long)manSeq);
            outJ["tts_seq"]          = JSONValue(cast(long)ttsSeqCur);
            outJ["last_spoken"]      = JSONValue(lastSpk);
            return outJ;
        } catch (Throwable e) {
            statusOut = 400;
            outJ["ok"]    = JSONValue(false);
            outJ["error"] = JSONValue(e.msg);
            return outJ;
        }
    }

    private JSONValue buildNuggetsJson() {
        auto s = _db.snapshot();
        JSONValue j = parseJSON("{}");
        j["ok"]    = JSONValue(true);
        j["count"] = JSONValue(cast(long)s.numNuggets);

        JSONValue[] rows;
        foreach (i; 0 .. s.numNuggets) {
            auto n = &s.nuggets[i];
            JSONValue nj = parseJSON("{}");
            nj["id"]                = JSONValue(n.id);
            nj["trigger_patterns"]  = JSONValue(cstrSlice(n.triggerPatterns.ptr, n.triggerPatterns.length).idup);
            nj["spoken_nominal"]    = JSONValue(cstrSlice(n.spokenNominal.ptr, n.spokenNominal.length).idup);
            nj["display_note"]      = JSONValue(cstrSlice(n.displayNote.ptr, n.displayNote.length).idup);
            nj["append_fault_tail"] = JSONValue(n.appendFaultTail != 0);
            nj["source_tag"]        = JSONValue(cstrSlice(n.sourceTag.ptr, n.sourceTag.length).idup);
            nj["is_user_defined"]   = JSONValue(n.isUserDefined != 0);
            rows ~= nj;
        }
        j["nuggets"] = JSONValue(rows);
        return j;
    }

    private JSONValue handleNuggetsPost(string bodyStr, string peerIp, out int statusOut) {
        statusOut = 200;
        JSONValue outJ = parseJSON("{}");
        try {
            if (_exec.security().effectiveTierFor(peerIp, 1) < ClearanceTier.L1_OPERATOR) {
                statusOut = 403;
                _exec.security().recordBlockedAction(peerIp, 1, ClearanceTier.L0_LOCKED, ClearanceTier.L1_OPERATOR, "Mutate persona_nuggets");
                return parseJSON(`{"ok":false,"error":"[SECURITY L0: LOCKED] Local physical terminal unlock (--operator) required to modify persona nuggets."}`);
            }
            auto req = parseJSON(bodyStr.length ? bodyStr : "{}");
            string act = ("action" in req && req["action"].type == JSONType.string) ? req["action"].str.strip().toLower() : "add";
            if (act == "remove") {
                int id = ("id" in req && req["id"].type == JSONType.integer) ? cast(int)req["id"].integer : 0;
                bool ok = _db.removePersonaNugget(id);
                if (!ok) statusOut = 400;
                outJ["ok"] = JSONValue(ok);
                outJ["removed_id"] = JSONValue(id);
                return outJ;
            }

            string trigs = ("triggers" in req && req["triggers"].type == JSONType.string) ? req["triggers"].str.strip() : "";
            string spk   = ("spoken_nominal" in req && req["spoken_nominal"].type == JSONType.string) ? req["spoken_nominal"].str.strip() : "";
            string note  = ("display_note" in req && req["display_note"].type == JSONType.string) ? req["display_note"].str.strip() : "";
            bool faultAw = ("append_fault_tail" in req && req["append_fault_tail"].type == JSONType.true_);

            int newId = _db.addPersonaNugget(trigs, spk, note, faultAw, "user", true);
            if (newId <= 0) {
                statusOut = 400;
                outJ["ok"] = JSONValue(false);
                outJ["error"] = JSONValue("Both 'triggers' and 'spoken_nominal' are required");
                return outJ;
            }
            outJ["ok"] = JSONValue(true);
            outJ["id"] = JSONValue(newId);
            return outJ;
        } catch (Throwable e) {
            statusOut = 400;
            outJ["ok"] = JSONValue(false);
            outJ["error"] = JSONValue(e.msg);
            return outJ;
        }
    }

    private JSONValue handleCommandPost(string bodyStr, string peerIp, out int statusOut) {
        statusOut = 200;
        try {
            auto req = parseJSON(bodyStr.length ? bodyStr : "{}");
            string text = ("text" in req && req["text"].type == JSONType.string) ? req["text"].str : "";
            uint token  = ("speaker_token" in req && req["speaker_token"].type == JSONType.integer)
                ? cast(uint)req["speaker_token"].integer : 1u;
            if (text.strip().length == 0) {
                statusOut = 400;
                return parseJSON(`{"ok":false,"error":"Missing 'text' field"}`);
            }
            synchronized (_wavMtx) {
                if ("heard" in req && req["heard"].type == JSONType.string && req["heard"].str.strip().length > 0) {
                    _lastHeardText = req["heard"].str.strip();
                } else {
                    _lastHeardText = text.strip();
                }
            }
            auto r = _exec.processOperatorInput(text, token, 0, peerIp);
            return packExecutiveResponseJson(r);
        } catch (Throwable e) {
            statusOut = 400;
            JSONValue err = parseJSON("{}");
            err["ok"] = JSONValue(false);
            err["error"] = JSONValue(e.msg);
            return err;
        }
    }

    private JSONValue handleAliasPost(string bodyStr, string peerIp, out int statusOut) {
        statusOut = 200;
        try {
            auto req = parseJSON(bodyStr.length ? bodyStr : "{}");
            string term       = ("term" in req && req["term"].type == JSONType.string) ? req["term"].str.strip() : "";
            string bindKind   = ("bind_kind" in req && req["bind_kind"].type == JSONType.string) ? req["bind_kind"].str.strip() : "concept";
            string bindTarget = ("bind_target" in req && req["bind_target"].type == JSONType.string) ? req["bind_target"].str.strip() : "";
            string rerunQ     = ("rerun_query" in req && req["rerun_query"].type == JSONType.string) ? req["rerun_query"].str.strip() : "";

            if (term.length == 0 || bindTarget.length == 0) {
                statusOut = 400;
                return parseJSON(`{"ok":false,"error":"Both 'term' and 'bind_target' are required"}`);
            }

            ClearanceTier haveT = _exec.security().effectiveTierFor(peerIp, 1);
            ClearanceTier reqT  = (bindKind == "verb" || bindKind == "axis_target") ? ClearanceTier.L2_COMMAND : ClearanceTier.L1_OPERATOR;
            if (haveT < reqT) {
                statusOut = 403;
                _exec.security().recordBlockedAction(peerIp, 1, haveT, reqT, format("Bind %s '%s' -> %s", bindKind, term, bindTarget));
                return parseJSON(`{"ok":false,"error":"[SECURITY L0: LOCKED] Local physical terminal unlock required to persist lexicon bindings."}`);
            }

            bool saved = false;
            if (bindKind == "verb") {
                saved = _db.persistLearnedVerb(term, bindTarget, 0, 1, rerunQ);
                if (_speech !is null) _speech.reloadGrammars(_db);
            } else if (bindKind == "axis_target") {
                saved = _db.persistTargetAlias(term, bindTarget, 1, rerunQ);
                if (_speech !is null) _speech.reloadGrammars(_db);
            } else {
                saved = _db.persistConceptAlias(term, bindTarget, 1, rerunQ);
            }

            if (!saved) {
                statusOut = 400;
                return parseJSON(`{"ok":false,"error":"Failed to persist alias into bob.db (reserved verbs cannot be bound as aliases)"}`);
            }

            _exec.processOperatorInput("cancel", 1, 0, peerIp);

            if (rerunQ.length > 0) {
                auto r = _exec.processOperatorInput(rerunQ, 1, 0, peerIp);
                JSONValue outJ = packExecutiveResponseJson(r);
                outJ["alias_saved"] = JSONValue(true);
                outJ["bound_term"]  = JSONValue(term);
                outJ["bound_to"]    = JSONValue(bindTarget);
                return outJ;
            }

            JSONValue okJ = parseJSON("{}");
            okJ["ok"]           = JSONValue(true);
            okJ["alias_saved"]  = JSONValue(true);
            okJ["bound_term"]   = JSONValue(term);
            okJ["bound_to"]     = JSONValue(bindTarget);
            string msg          = format("Saved permanent alias '%s' -> %s in bob.db.", term, bindTarget);
            okJ["display_text"] = JSONValue(msg);
            okJ["spoken_text"]  = JSONValue(format("Saved alias %s.", term));
            okJ["reply"]        = JSONValue(msg);
            return okJ;
        } catch (Throwable e) {
            statusOut = 400;
            JSONValue err = parseJSON("{}");
            err["ok"] = JSONValue(false);
            err["error"] = JSONValue(e.msg);
            return err;
        }
    }

    private JSONValue handleCalibratePost(string bodyStr, string peerIp, out int statusOut) {
        statusOut = 200;
        JSONValue outJ = parseJSON("{}");
        try {
            auto req = parseJSON(bodyStr.length ? bodyStr : "{}");
            string target   = ("target" in req && req["target"].type == JSONType.string) ? req["target"].str : "BACKSTOP";
            long pulseA     = ("pulse_a" in req) ? req["pulse_a"].integer : 0;
            long pulseB     = ("pulse_b" in req) ? req["pulse_b"].integer : 0;
            string tapeAStr = ("tape_a" in req && req["tape_a"].type == JSONType.string) ? req["tape_a"].str : "0";
            string tapeBStr = ("tape_b" in req && req["tape_b"].type == JSONType.string) ? req["tape_b"].str : "0";
            bool confirm    = ("confirm" in req && req["confirm"].type == JSONType.true_);

            ShopRational tA, tB;
            bool dummyP = false;
            if (!parseShopExpression(tapeAStr, true, tA, dummyP) || !parseShopExpression(tapeBStr, true, tB, dummyP)) {
                statusOut = 400;
                outJ["ok"] = JSONValue(false);
                outJ["error"] = JSONValue("Invalid tape_a or tape_b ShopRational expression");
                return outJ;
            }

            auto cal = computeCalibration2Pt(pulseA, tA, pulseB, tB);
            if (!cal.valid) {
                statusOut = 400;
                outJ["ok"] = JSONValue(false);
                outJ["error"] = JSONValue("Calibration points must have distinct pulses and tape positions");
                return outJ;
            }

            bool persisted = false;
            if (confirm) {
                ClearanceTier haveT = _exec.security().effectiveTierFor(peerIp, 1);
                if (haveT < ClearanceTier.L2_COMMAND) {
                    statusOut = 403;
                    _exec.security().recordBlockedAction(peerIp, 1, haveT, ClearanceTier.L2_COMMAND, "Save 2-point calibration for " ~ target);
                    outJ["ok"] = JSONValue(false);
                    outJ["error"] = JSONValue("[SECURITY L0: LOCKED] Local physical terminal unlock (--command) required to save calibration.");
                    return outJ;
                }
                persisted = _db.persistTargetCalibration(target, cal.pulsesPerInch.num, cal.pulsesPerInch.den, cal.zeroOffsetPulses);
            }

            outJ["ok"]                 = JSONValue(true);
            outJ["target"]             = JSONValue(target);
            outJ["ppi_num"]            = JSONValue(cal.pulsesPerInch.num);
            outJ["ppi_den"]            = JSONValue(cal.pulsesPerInch.den);
            outJ["ppi_decimal"]        = JSONValue(cal.pulsesPerInch.toDouble());
            outJ["zero_offset_pulses"] = JSONValue(cal.zeroOffsetPulses);
            outJ["persisted"]          = JSONValue(persisted);
            return outJ;
        } catch (Throwable e) {
            statusOut = 400;
            outJ["ok"] = JSONValue(false);
            outJ["error"] = JSONValue(e.msg);
            return outJ;
        }
    }

    private JSONValue buildRulesJson() {
        auto s = _db.snapshot();
        JSONValue j = parseJSON("{}");
        j["ok"]    = JSONValue(true);
        j["count"] = JSONValue(cast(long)s.numStandingRules);
        JSONValue[] rows;
        foreach (i; 0 .. s.numStandingRules) {
            auto r = &s.standingRules[i];
            JSONValue rj = parseJSON("{}");
            rj["id"]             = JSONValue(r.id);
            rj["rule_name"]      = JSONValue(cstrSlice(r.ruleName.ptr, r.ruleName.length).idup);
            rj["raw_source"]     = JSONValue(cstrSlice(r.rawSource.ptr, r.rawSource.length).idup);
            rj["enabled"]        = JSONValue(r.enabled != 0);
            rj["lhs_source"]     = JSONValue(cstrSlice(r.lhsSource.ptr, r.lhsSource.length).idup);
            rj["cmp_op"]         = JSONValue(cstrSlice(r.cmpOp.ptr, r.cmpOp.length).idup);
            rj["rhs_val"]        = JSONValue(r.rhsVal);
            rj["hysteresis"]     = JSONValue(r.hysteresis);
            rj["hold_ms"]        = JSONValue(r.holdMs);
            rj["cooldown_ms"]    = JSONValue(r.cooldownMs);
            rj["one_shot"]       = JSONValue(r.oneShot != 0);
            rj["action_kind"]    = JSONValue(cstrSlice(r.actionKind.ptr, r.actionKind.length).idup);
            rj["action_target"]  = JSONValue(cstrSlice(r.actionTarget.ptr, r.actionTarget.length).idup);
            rj["action_val"]     = JSONValue(cstrSlice(r.actionVal.ptr, r.actionVal.length).idup);
            rj["spoken_callout"] = JSONValue(cstrSlice(r.spokenCallout.ptr, r.spokenCallout.length).idup);
            rj["fire_count"]     = JSONValue(r.fireCount);
            rj["last_fired_utc"] = JSONValue(cstrSlice(r.lastFiredUtc.ptr, r.lastFiredUtc.length).idup);
            rows ~= rj;
        }
        j["rules"] = JSONValue(rows);
        return j;
    }

    private JSONValue handleRulesPost(string bodyStr, string peerIp, out int statusOut) {
        statusOut = 200;
        JSONValue outJ = parseJSON("{}");
        try {
            auto req = parseJSON(bodyStr.length ? bodyStr : "{}");
            string act = ("action" in req && req["action"].type == JSONType.string) ? req["action"].str.strip().toLower() : "add";
            if (act == "pause" || act == "resume" || act == "remove") {
                ClearanceTier haveT = _exec.security().effectiveTierFor(peerIp, 1);
                if (haveT < ClearanceTier.L2_COMMAND) {
                    statusOut = 403;
                    _exec.security().recordBlockedAction(peerIp, 1, haveT, ClearanceTier.L2_COMMAND, "Rule " ~ act);
                    return parseJSON(`{"ok":false,"error":"[SECURITY L0: LOCKED] Local physical terminal unlock (--command) required to mutate standing rules."}`);
                }
                int id = ("id" in req && req["id"].type == JSONType.integer) ? cast(int)req["id"].integer : 0;
                bool ok = (act == "remove")
                    ? _db.removeStandingRule(id)
                    : _db.setStandingRuleEnabled(id, act == "resume");
                if (!ok) statusOut = 400;
                outJ["ok"] = JSONValue(ok);
                outJ["id"] = JSONValue(id);
                return outJ;
            }
            string ruleText = ("text" in req && req["text"].type == JSONType.string) ? req["text"].str.strip() : "";
            if (ruleText.length == 0) {
                statusOut = 400;
                outJ["ok"] = JSONValue(false);
                outJ["error"] = JSONValue("Missing 'text' field for rule compilation");
                return outJ;
            }
            auto r = _exec.processOperatorInput(ruleText, 1, 0, peerIp);
            if (!r.ok) statusOut = 400;
            return packExecutiveResponseJson(r);
        } catch (Throwable e) {
            statusOut = 400;
            outJ["ok"] = JSONValue(false);
            outJ["error"] = JSONValue(e.msg);
            return outJ;
        }
    }

    private JSONValue buildManeuversJson() {
        auto s = _db.snapshot();
        JSONValue j = parseJSON("{}");
        j["ok"]              = JSONValue(true);
        j["count"]           = JSONValue(cast(long)s.numManeuvers);
        j["active_maneuver"] = _exec.goapAndStagerJson()["active_maneuver"];

        JSONValue[] rows;
        foreach (i; 0 .. s.numManeuvers) {
            auto m = &s.maneuvers[i];
            JSONValue mj = parseJSON("{}");
            mj["maneuver_id"]     = JSONValue(cstrSlice(m.maneuverId.ptr, m.maneuverId.length).idup);
            mj["display_name"]    = JSONValue(cstrSlice(m.displayName.ptr, m.displayName.length).idup);
            mj["trigger_aliases"] = JSONValue(cstrSlice(m.triggerAliases.ptr, m.triggerAliases.length).idup);
            mj["description"]     = JSONValue(cstrSlice(m.description.ptr, m.description.length).idup);
            mj["is_user_defined"] = JSONValue(m.isUserDefined != 0);
            mj["step_count"]      = JSONValue(cast(long)m.numSteps);
            rows ~= mj;
        }
        j["maneuvers"] = JSONValue(rows);
        return j;
    }

    private JSONValue handleManeuversPost(string bodyStr, string peerIp, out int statusOut) {
        statusOut = 200;
        JSONValue outJ = parseJSON("{}");
        try {
            auto req = parseJSON(bodyStr.length ? bodyStr : "{}");
            string act = ("action" in req && req["action"].type == JSONType.string) ? req["action"].str.strip().toLower() : "run";
            if (act == "abort") {
                auto r = _exec.processOperatorInput("abort maneuver", 1, 0, peerIp);
                return packExecutiveResponseJson(r);
            }
            string name = ("name" in req && req["name"].type == JSONType.string) ? req["name"].str.strip() : "";
            if (act == "remove") {
                ClearanceTier haveT = _exec.security().effectiveTierFor(peerIp, 1);
                if (haveT < ClearanceTier.L2_COMMAND) {
                    statusOut = 403;
                    _exec.security().recordBlockedAction(peerIp, 1, haveT, ClearanceTier.L2_COMMAND, "Remove maneuver " ~ name);
                    return parseJSON(`{"ok":false,"error":"[SECURITY L0: LOCKED] Local physical terminal unlock (--command) required to delete maneuvers."}`);
                }
                bool ok = _db.removeTacticalManeuver(name);
                if (!ok) statusOut = 400;
                outJ["ok"] = JSONValue(ok);
                return outJ;
            }
            if (name.length == 0) {
                statusOut = 400;
                outJ["ok"] = JSONValue(false);
                outJ["error"] = JSONValue("Missing maneuver 'name'");
                return outJ;
            }
            auto r = _exec.processOperatorInput("execute " ~ name, 1, 0, peerIp);
            if (!r.ok) statusOut = 400;
            return packExecutiveResponseJson(r);
        } catch (Throwable e) {
            statusOut = 400;
            outJ["ok"] = JSONValue(false);
            outJ["error"] = JSONValue(e.msg);
            return outJ;
        }
    }

    private JSONValue handleGoapPost(string bodyStr, string peerIp, out int statusOut) {
        statusOut = 200;
        JSONValue outJ = parseJSON("{}");
        try {
            auto req = parseJSON(bodyStr.length ? bodyStr : "{}");
            string act = ("action" in req && req["action"].type == JSONType.string) ? req["action"].str.strip().toLower() : "fix";
            string cmd = "fix error";
            if (act == "commit_studio") cmd = "commit";
            else if (act == "discard_studio" || act == "abort") cmd = "cancel";
            else if (act == "rollback_studio") cmd = "rollback last studio change";
            else if (act == "confirm") cmd = "go";
            else if ("text" in req && req["text"].type == JSONType.string && req["text"].str.strip().length > 0) {
                cmd = req["text"].str.strip();
            }
            auto r = _exec.processOperatorInput(cmd, 1, 0, peerIp);
            return packExecutiveResponseJson(r);
        } catch (Throwable e) {
            statusOut = 400;
            outJ["ok"] = JSONValue(false);
            outJ["error"] = JSONValue(e.msg);
            return outJ;
        }
    }

    private JSONValue buildStationsJson() {
        auto s = _db.snapshot();
        JSONValue j = parseJSON("{}");
        j["ok"]      = JSONValue(true);
        j["version"] = JSONValue("0.7.4");
        j["count"]   = JSONValue(cast(long)s.numPairedStudios);
        JSONValue[] arr;
        for (size_t i = 0; i < s.numPairedStudios; ++i) {
            const auto ps = &s.pairedStudios[i];
            string ep  = cstrSlice(ps.endpointUrl.ptr, ps.endpointUrl.length).idup;
            string sec = cstrSlice(ps.hmacSecret.ptr, ps.hmacSecret.length).idup;
            RemoteStationTelemetry tel;
            bool reach = (ep.length > 0 && sec.length == 64) &&
                         StudioBridge.pollRemoteTelemetry20Hz(ep, sec, "bob-magistrate", tel);
            JSONValue pj = parseJSON("{}");
            pj["station_id"]   = JSONValue(cstrSlice(ps.stationId.ptr, ps.stationId.length).idup);
            pj["alias"]        = JSONValue(cstrSlice(ps.aliasName.ptr, ps.aliasName.length).idup);
            pj["endpoint_url"] = JSONValue(ep);
            pj["reachable"]    = JSONValue(reach);
            pj["blocks_count"] = JSONValue(cast(long)ps.callableCount);
            pj["tags_count"]   = JSONValue(cast(long)ps.tagCount);
            pj["is_default"]   = JSONValue(ps.isDefault != 0);
            pj["last_seen_ms"] = JSONValue(ps.lastSeenMs);
            arr ~= pj;
        }
        j["stations"] = JSONValue(arr);
        return j;
    }

    private JSONValue handleStationsPost(string bodyStr, out int statusOut) {
        statusOut = 200;
        JSONValue outJ = parseJSON("{}");
        try {
            auto req   = parseJSON(bodyStr.length ? bodyStr : "{}");
            string act = ("action" in req && req["action"].type == JSONType.string) ? req["action"].str.strip().toLower() : "";
            string al  = ("alias" in req && req["alias"].type == JSONType.string) ? req["alias"].str.strip() : "";

            if (act == "pair") {
                string ep  = ("endpoint" in req && req["endpoint"].type == JSONType.string) ? req["endpoint"].str.strip() : "";
                string pin = ("pin" in req && req["pin"].type == JSONType.string) ? req["pin"].str.strip() : "";
                PairedStationResult pr;
                if (!StudioBridge.pairStationWithPin(ep, pin, al, "bob-magistrate", pr)) {
                    statusOut     = 400;
                    outJ["ok"]    = JSONValue(false);
                    outJ["error"] = JSONValue(pr.errorMsg);
                    return outJ;
                }
                bool saved = _db.upsertPairedStudio(
                    pr.stationId, pr.stationAlias, pr.endpointUrl, pr.hmacSecret,
                    pr.manifestJson, cast(long)(monoNs() / 1_000_000UL), true
                );
                if (_speech !is null) _speech.reloadGrammars(_db);
                synchronized (_wavMtx) { _manifestVocabSeq++; }
                outJ["ok"]           = JSONValue(saved);
                outJ["station_id"]   = JSONValue(pr.stationId);
                outJ["alias"]        = JSONValue(pr.stationAlias);
                outJ["endpoint_url"] = JSONValue(pr.endpointUrl);
                outJ["blocks_count"] = JSONValue(cast(long)pr.manifest.callableBlocks.length);
                outJ["tags_count"]   = JSONValue(cast(long)pr.manifest.exposedGlobals.length);
                return outJ;
            }
            if (act == "attach") {
                auto r = _exec.processOperatorInput("attach to " ~ al, 1, 0, "127.0.0.1");
                if (!r.ok) statusOut = 404;
                return packExecutiveResponseJson(r);
            }
            if (act == "detach") {
                auto r = _exec.processOperatorInput("detach", 1, 0, "127.0.0.1");
                return packExecutiveResponseJson(r);
            }
            if (act == "sync") {
                auto s = _db.snapshot();
                const auto ps = s.findPairedStudioByAlias(al);
                if (ps is null) {
                    statusOut     = 404;
                    outJ["ok"]    = JSONValue(false);
                    outJ["error"] = JSONValue("Station not paired: " ~ al);
                    return outJ;
                }
                string stId  = cstrSlice(ps.stationId.ptr, ps.stationId.length).idup;
                string epUrl = cstrSlice(ps.endpointUrl.ptr, ps.endpointUrl.length).idup;
                string secHx = cstrSlice(ps.hmacSecret.ptr, ps.hmacSecret.length).idup;
                BobStudioManifest mf;
                string rawJ;
                StudioRpcResult rpcRes;
                if (!StudioBridge.fetchRemoteManifest(epUrl, secHx, "bob-magistrate", mf, rawJ, rpcRes)) {
                    statusOut     = 502;
                    outJ["ok"]    = JSONValue(false);
                    outJ["error"] = JSONValue(rpcRes.errorMsg.length ? rpcRes.errorMsg : "Failed to fetch /api/bob/manifest");
                    return outJ;
                }
                _db.syncStationManifestJson(stId, rawJ, cast(long)monoNs() / 1_000_000L);
                if (_speech !is null) _speech.reloadGrammars(_db);
                synchronized (_wavMtx) { _manifestVocabSeq++; }
                outJ["ok"]           = JSONValue(true);
                outJ["alias"]        = JSONValue(cstrSlice(ps.aliasName.ptr, ps.aliasName.length).idup);
                outJ["blocks_count"] = JSONValue(cast(long)mf.callableBlocks.length);
                outJ["tags_count"]   = JSONValue(cast(long)mf.exposedGlobals.length);
                return outJ;
            }
            if (act == "unpair") {
                bool okRm = _db.removePairedStudio(al);
                if (_speech !is null) _speech.reloadGrammars(_db);
                synchronized (_wavMtx) { _manifestVocabSeq++; }
                if (!okRm) statusOut = 404;
                outJ["ok"]    = JSONValue(okRm);
                outJ["alias"] = JSONValue(al);
                return outJ;
            }

            statusOut     = 400;
            outJ["ok"]    = JSONValue(false);
            outJ["error"] = JSONValue("Unknown /api/stations action");
            return outJ;
        } catch (Throwable e) {
            statusOut     = 400;
            outJ["ok"]    = JSONValue(false);
            outJ["error"] = JSONValue(e.msg);
            return outJ;
        }
    }

    private JSONValue handleDeckSelectPost(string bodyStr, out int statusOut) {
        statusOut = 200;
        try {
            auto req   = parseJSON(bodyStr.length ? bodyStr : "{}");
            string st  = ("station" in req && req["station"].type == JSONType.string) ? req["station"].str : "";
            string mod = ("module" in req && req["module"].type == JSONType.string) ? req["module"].str : "";
            int pg     = ("page" in req && req["page"].type == JSONType.integer) ? cast(int)req["page"].integer : -1;
            string act = ("action" in req && req["action"].type == JSONType.string) ? req["action"].str : "";
            string cd  = ("custom_deck_id" in req && req["custom_deck_id"].type == JSONType.string) ? req["custom_deck_id"].str : "";
            uint tok   = ("speaker_token" in req && req["speaker_token"].type == JSONType.integer)
                ? cast(uint)req["speaker_token"].integer : 1u;
            return _exec.selectCommandDeckJson(st, mod, pg, act, cd, tok, 0, statusOut);
        } catch (Throwable e) {
            statusOut = 400;
            JSONValue err = parseJSON("{}");
            err["ok"]    = JSONValue(false);
            err["error"] = JSONValue(e.msg);
            return err;
        }
    }

    private JSONValue handleDeckExecPost(string bodyStr, string peerIp, out int statusOut) {
        statusOut = 200;
        try {
            auto req   = parseJSON(bodyStr.length ? bodyStr : "{}");
            int slot   = ("slot" in req && req["slot"].type == JSONType.integer) ? cast(int)req["slot"].integer : 0;
            string cid = ("callable_id" in req && req["callable_id"].type == JSONType.string) ? req["callable_id"].str : "";
            JSONValue customP = ("params" in req && req["params"].type == JSONType.object) ? req["params"] : JSONValue.init;
            bool conf  = ("confirm" in req && req["confirm"].type == JSONType.true_);
            string act = ("action" in req && req["action"].type == JSONType.string) ? req["action"].str : "";
            uint tok   = ("speaker_token" in req && req["speaker_token"].type == JSONType.integer)
                ? cast(uint)req["speaker_token"].integer : 1u;

            JSONValue res = _exec.execCommandDeckJson(slot, cid, customP, conf, act, tok, peerIp, 0, statusOut);
            if ("spoken_text" in res && res["spoken_text"].type == JSONType.string && res["spoken_text"].str.length > 0) {
                string prefV = _db !is null ? _db.getPreferredVoice() : "alan";
                ulong seq;
                synchronized (_wavMtx) {
                    _lastSpokenText = res["spoken_text"].str;
                    seq = ++_ttsSeq;
                }
                res["voice"]     = JSONValue(prefV);
                res["audio_url"] = JSONValue(format("/api/tts.wav?last=1&voice=%s&seq=%d", prefV, seq));
            }
            return res;
        } catch (Throwable e) {
            statusOut = 400;
            JSONValue err = parseJSON("{}");
            err["ok"]    = JSONValue(false);
            err["error"] = JSONValue(e.msg);
            return err;
        }
    }

    private JSONValue buildCartridgesJson() {
        auto s = _db.snapshot();
        JSONValue j = parseJSON("{}");
        j["ok"]              = JSONValue(true);
        j["version"]         = JSONValue("0.7.4");
        j["preferred_voice"] = JSONValue(_db.getPreferredVoice());

        JSONValue[] drvs;
        foreach (i; 0 .. s.numDrives) {
            auto d = &s.drives[i];
            JSONValue dj = parseJSON("{}");
            dj["drive_id"]              = JSONValue(cstrSlice(d.driveId.ptr, d.driveId.length).idup);
            dj["vendor"]                = JSONValue(cstrSlice(d.vendorName.ptr, d.vendorName.length).idup);
            dj["model"]                 = JSONValue(cstrSlice(d.modelName.ptr, d.modelName.length).idup);
            dj["protocol"]              = JSONValue(cstrSlice(d.protocol.ptr, d.protocol.length).idup);
            dj["peak_current_obj"]      = JSONValue(cstrSlice(d.peakCurrentObj.ptr, d.peakCurrentObj.length).idup);
            dj["rxpdo_alignment_rule"]  = JSONValue(cstrSlice(d.rxpdoAlignmentRule.ptr, d.rxpdoAlignmentRule.length).idup);
            dj["power_cycle_latch_rule"]= JSONValue(cstrSlice(d.powerCycleLatchRule.ptr, d.powerCycleLatchRule.length).idup);
            dj["nic_tuning_rule"]       = JSONValue(cstrSlice(d.nicTuningRule.ptr, d.nicTuningRule.length).idup);
            drvs ~= dj;
        }
        j["drive_profiles"] = JSONValue(drvs);

        JSONValue[] regs;
        foreach (i; 0 .. s.numRegisters) {
            auto r = &s.registers[i];
            JSONValue rj = parseJSON("{}");
            rj["drive_id"]    = JSONValue(cstrSlice(r.driveId.ptr, r.driveId.length).idup);
            rj["index_hex"]   = JSONValue(cstrSlice(r.indexHex.ptr, r.indexHex.length).idup);
            rj["subindex_hex"]= JSONValue(cstrSlice(r.subindexHex.ptr, r.subindexHex.length).idup);
            rj["name"]        = JSONValue(cstrSlice(r.name.ptr, r.name.length).idup);
            rj["data_type"]   = JSONValue(cstrSlice(r.dataType.ptr, r.dataType.length).idup);
            rj["access"]      = JSONValue(cstrSlice(r.access.ptr, r.access.length).idup);
            rj["units"]       = JSONValue(cstrSlice(r.units.ptr, r.units.length).idup);
            rj["default_val"] = JSONValue(cstrSlice(r.defaultVal.ptr, r.defaultVal.length).idup);
            rj["notes"]       = JSONValue(cstrSlice(r.notes.ptr, r.notes.length).idup);
            regs ~= rj;
        }
        j["drive_registers"] = JSONValue(regs);

        JSONValue[] flts;
        foreach (i; 0 .. s.numFaultCodes) {
            auto f = &s.faultCodes[i];
            JSONValue fj = parseJSON("{}");
            fj["drive_id"]         = JSONValue(cstrSlice(f.driveId.ptr, f.driveId.length).idup);
            fj["code_hex"]         = JSONValue(cstrSlice(f.codeHex.ptr, f.codeHex.length).idup);
            fj["domain"]           = JSONValue(cstrSlice(f.domain.ptr, f.domain.length).idup);
            fj["short_name"]       = JSONValue(cstrSlice(f.shortName.ptr, f.shortName.length).idup);
            fj["severity"]         = JSONValue(cstrSlice(f.severity.ptr, f.severity.length).idup);
            fj["physical_cause"]   = JSONValue(cstrSlice(f.physicalCause.ptr, f.physicalCause.length).idup);
            fj["fix_steps"]        = JSONValue(cstrSlice(f.fixSteps.ptr, f.fixSteps.length).idup);
            fj["requires_repower"] = JSONValue(f.requiresRepower != 0);
            flts ~= fj;
        }
        j["drive_fault_codes"] = JSONValue(flts);

        JSONValue[] wir;
        foreach (i; 0 .. s.numWiring) {
            auto w = &s.wiring[i];
            JSONValue wj = parseJSON("{}");
            wj["drive_id"]       = JSONValue(cstrSlice(w.driveId.ptr, w.driveId.length).idup);
            wj["subsystem"]      = JSONValue(cstrSlice(w.subsystem.ptr, w.subsystem.length).idup);
            wj["connector"]      = JSONValue(cstrSlice(w.connector.ptr, w.connector.length).idup);
            wj["pinout_summary"] = JSONValue(cstrSlice(w.pinoutSummary.ptr, w.pinoutSummary.length).idup);
            wj["shield_notes"]   = JSONValue(cstrSlice(w.shieldNotes.ptr, w.shieldNotes.length).idup);
            wir ~= wj;
        }
        j["drive_wiring"] = JSONValue(wir);

        JSONValue[] chk;
        foreach (i; 0 .. s.numChecklists) {
            auto c = &s.checklists[i];
            JSONValue cj = parseJSON("{}");
            cj["drive_id"]    = JSONValue(cstrSlice(c.driveId.ptr, c.driveId.length).idup);
            cj["step_num"]    = JSONValue(c.stepNum);
            cj["phase"]       = JSONValue(cstrSlice(c.phase.ptr, c.phase.length).idup);
            cj["instruction"] = JSONValue(cstrSlice(c.instruction.ptr, c.instruction.length).idup);
            cj["verify"]      = JSONValue(cstrSlice(c.verifyTagOrCmd.ptr, c.verifyTagOrCmd.length).idup);
            chk ~= cj;
        }
        j["commissioning_checklists"] = JSONValue(chk);

        JSONValue[] nugs;
        foreach (i; 0 .. s.numNuggets) {
            auto n = &s.nuggets[i];
            JSONValue nj = parseJSON("{}");
            nj["id"]                = JSONValue(n.id);
            nj["trigger_patterns"]  = JSONValue(cstrSlice(n.triggerPatterns.ptr, n.triggerPatterns.length).idup);
            nj["spoken_nominal"]    = JSONValue(cstrSlice(n.spokenNominal.ptr, n.spokenNominal.length).idup);
            nj["append_fault_tail"] = JSONValue(n.appendFaultTail != 0);
            nj["source_tag"]        = JSONValue(cstrSlice(n.sourceTag.ptr, n.sourceTag.length).idup);
            nj["is_user_defined"]   = JSONValue(n.isUserDefined != 0);
            nugs ~= nj;
        }
        j["persona_nuggets"] = JSONValue(nugs);

        JSONValue[] tgts;
        foreach (i; 0 .. s.numTargets) {
            auto t = &s.targets[i];
            JSONValue tj = parseJSON("{}");
            tj["target_id"]          = JSONValue(cstrSlice(t.targetId.ptr, t.targetId.length).idup);
            tj["canonical_name"]     = JSONValue(cstrSlice(t.canonicalName.ptr, t.canonicalName.length).idup);
            tj["spoken_alias"]       = JSONValue(cstrSlice(t.spokenAlias.ptr, t.spokenAlias.length).idup);
            tj["unit_mode"]          = JSONValue(cstrSlice(t.unitMode.ptr, t.unitMode.length).idup);
            tj["ppi"]                = JSONValue(format("%d/%d", t.ppiNum, t.ppiDen));
            tj["zero_offset_pulses"] = JSONValue(t.zeroOffsetPulses);
            tj["calibrated_at"]      = JSONValue(cstrSlice(t.calibratedAtUtc.ptr, t.calibratedAtUtc.length).idup);
            tgts ~= tj;
        }
        j["lexicon_targets"] = JSONValue(tgts);

        JSONValue[] aliases;
        foreach (i; 0 .. s.numConceptAliases) {
            auto a = &s.conceptAliases[i];
            JSONValue aj = parseJSON("{}");
            aj["term"]   = JSONValue(cstrSlice(a.aliasTerm.ptr, a.aliasTerm.length).idup);
            aj["kind"]   = JSONValue("concept");
            aj["target"] = JSONValue(cstrSlice(a.conceptId.ptr, a.conceptId.length).idup);
            aliases ~= aj;
        }
        foreach (i; 0 .. s.numVerbs) {
            auto v = &s.verbs[i];
            if (v.learnedUser == 0) continue;
            JSONValue vj = parseJSON("{}");
            vj["term"]   = JSONValue(cstrSlice(v.phrase.ptr, v.phrase.length).idup);
            vj["kind"]   = JSONValue("verb");
            vj["target"] = JSONValue(cstrSlice(v.atomName.ptr, v.atomName.length).idup);
            aliases ~= vj;
        }
        j["learned_aliases"]    = JSONValue(aliases);
        j["nugget_count"]       = JSONValue(cast(long)s.numNuggets);
        j["causal_rule_count"]  = JSONValue(cast(long)s.numCausalRules);
        j["guarded_plan_count"] = JSONValue(cast(long)s.numPlans);
        j["verb_count"]         = JSONValue(cast(long)s.numVerbs);
        j["macro_count"]        = JSONValue(cast(long)s.numMacros);
        return j;
    }

    private static string buildConsoleHtml() {
        return q"HTML
<!DOCTYPE html>
<html lang="en">
<head>
<meta charset="utf-8">
<meta name="viewport" content="width=device-width,initial-scale=1">
<title>B.O.B. v0.7.4 // Portable Magistrate &amp; Station Command Deck</title>
<style>
  :root {
    --bg: #05080d; --panel: #0c1118; --panel-2: #111823; --border: #1e293b;
    --text: #e2e8f0; --muted: #8b9bb4; --accent: #38bdf8; --blue: #2563eb;
    --ok: #22c55e; --warn: #f59e0b; --fault: #ef4444;
  }
  * { box-sizing: border-box; }
  html, body { margin: 0; padding: 0; height: 100vh; background: var(--bg); color: var(--text); font-family: "JetBrains Mono", "Fira Code", Consolas, monospace; overflow: hidden; display: flex; flex-direction: column; }
  header { background: #070b12; border-bottom: 1px solid var(--border); padding: 8px 16px; display: flex; align-items: center; justify-content: space-between; gap: 12px; flex-shrink: 0; }
  .brand { display: flex; align-items: center; gap: 10px; font-size: 13.5px; font-weight: 800; color: var(--accent); letter-spacing: 0.04em; }
  .dot { width: 9px; height: 9px; border-radius: 50%; background: var(--ok); box-shadow: 0 0 8px var(--ok); display: inline-block; }
  .dot.warn { background: var(--warn); box-shadow: 0 0 8px var(--warn); }
  .dot.fault { background: var(--fault); box-shadow: 0 0 10px var(--fault); }
  .hdr-right { display: flex; align-items: center; gap: 7px; flex-wrap: wrap; }
  .pill { padding: 4px 10px; border-radius: 999px; font-size: 11px; font-weight: 700; background: var(--panel); border: 1px solid var(--border); color: var(--text); }
  .pill.ok { border-color: rgba(34,197,94,0.5); color: #4ade80; background: rgba(34,197,94,0.1); }
  .pill.warn { border-color: rgba(245,158,11,0.5); color: #fbbf24; background: rgba(245,158,11,0.12); }
  .pill.fault { border-color: rgba(239,68,68,0.6); color: #f87171; background: rgba(239,68,68,0.15); }
  button, select.hdr-sel { background: var(--panel-2); color: var(--text); border: 1px solid #334155; border-radius: 6px; padding: 6px 10px; font-family: inherit; font-size: 11px; font-weight: 700; cursor: pointer; transition: all 0.12s; }
  button:hover, select.hdr-sel:hover { border-color: var(--accent); color: #fff; }
  button.primary { background: var(--blue); border-color: #3b82f6; color: #fff; }
  button.go { background: #15803d; border-color: #22c55e; color: #fff; }
  button.halt { background: #b91c1c; border-color: #ef4444; color: #fff; letter-spacing: 0.05em; }
  button.speak-on { background: rgba(56,189,248,0.18); border-color: var(--accent); color: var(--accent); }

  #rcBanner { display: none; padding: 8px 16px; border-bottom: 1px solid var(--border); font-size: 11.5px; align-items: center; justify-content: space-between; gap: 12px; flex-shrink: 0; }
  #rcBanner.warn { display: flex; background: linear-gradient(90deg, rgba(120,53,15,0.45), rgba(15,23,42,0.9)); border-bottom-color: rgba(245,158,11,0.45); }
  #rcBanner.fault { display: flex; background: linear-gradient(90deg, rgba(127,29,29,0.55), rgba(15,23,42,0.9)); border-bottom-color: rgba(239,68,68,0.6); }
  .rc-main { display: flex; flex-direction: column; gap: 2px; }
  .rc-title { font-weight: 800; color: #fde68a; }
  #rcBanner.fault .rc-title { color: #fca5a5; }
  .rc-sub { color: var(--muted); font-size: 10.5px; }

  .cockpit { flex: 1; min-height: 0; display: grid; grid-template-columns: minmax(420px, 1.12fr) minmax(440px, 1fr); gap: 12px; padding: 12px; }
  @media (max-width: 1024px) { html, body { height: auto; overflow: auto; } .cockpit { grid-template-columns: 1fr; } }

  .comms-pane { background: var(--panel); border: 1px solid var(--border); border-radius: 8px; display: flex; flex-direction: column; min-height: 0; overflow: hidden; }
  .pane-hdr { padding: 8px 12px; border-bottom: 1px solid var(--border); background: #090e16; display: flex; justify-content: space-between; align-items: center; font-size: 11px; font-weight: 800; color: var(--muted); text-transform: uppercase; letter-spacing: 0.06em; }
  .chips-bar { padding: 7px 10px; border-bottom: 1px solid var(--border); display: flex; gap: 6px; flex-wrap: wrap; background: #080c13; }
  .chip { padding: 4px 9px; font-size: 10.5px; border-radius: 999px; background: #111927; border: 1px solid #263449; color: #cbd5e1; cursor: pointer; }
  .chip:hover { border-color: var(--accent); color: var(--accent); }
  .feed { flex: 1; min-height: 0; overflow-y: auto; padding: 12px; display: flex; flex-direction: column; gap: 10px; }
  .msg { border-radius: 8px; padding: 10px 12px; font-size: 12.5px; line-height: 1.5; border: 1px solid var(--border); }
  .msg.user { align-self: flex-end; max-width: 86%; background: #132238; border-color: #1d4ed8; color: #f8fafc; }
  .msg.bob { align-self: stretch; background: #09111d; border-color: #1e3a5f; }
  .msg.proactive { align-self: stretch; background: rgba(120,53,15,0.28); border-color: #f59e0b; }
  .msg-meta { font-size: 10px; color: var(--muted); margin-bottom: 4px; display: flex; justify-content: space-between; gap: 8px; }
  .msg-text { white-space: pre-wrap; word-break: break-word; color: #f1f5f9; font-weight: 500; }
  details.proof { margin-top: 8px; background: #060a10; border: 1px solid #172234; border-radius: 5px; padding: 4px 8px; font-size: 10.5px; color: #7dd3fc; }
  details.proof summary { cursor: pointer; font-weight: 700; user-select: none; }
  .proof-body { margin-top: 4px; color: var(--muted); font-size: 10px; line-height: 1.45; }
  .ctx-actions { margin-top: 8px; display: flex; gap: 6px; flex-wrap: wrap; }
  .composer { padding: 9px 10px; border-top: 1px solid var(--border); background: #080c13; display: flex; gap: 8px; align-items: center; }
  .composer input { flex: 1; background: #05080d; border: 1px solid #2d3d54; color: #f8fafc; padding: 9px 12px; border-radius: 6px; font-family: inherit; font-size: 12.5px; outline: none; }
  .composer input:focus { border-color: var(--accent); }

  .right-pane { display: flex; flex-direction: column; gap: 10px; min-height: 0; overflow: hidden; }
  .cards-row { display: grid; grid-template-columns: repeat(3, 1fr); gap: 8px; flex-shrink: 0; }
  @media (max-width: 1360px) { .cards-row { grid-template-columns: 1fr; } }
  .hw-card { background: var(--panel); border: 1px solid var(--border); border-radius: 8px; padding: 10px; display: flex; flex-direction: column; gap: 6px; }
  .hw-hdr { display: flex; justify-content: space-between; align-items: center; font-size: 10.5px; font-weight: 800; color: var(--muted); text-transform: uppercase; }
  .kv-row { display: flex; justify-content: space-between; font-size: 11px; gap: 6px; }
  .kv-k { color: var(--muted); }
  .kv-v { font-weight: 700; color: #f1f5f9; text-align: right; }
  .bar-bg { height: 5px; background: #162030; border-radius: 999px; overflow: hidden; }
  .bar-fill { height: 100%; background: var(--accent); transition: width 0.25s; }

  .drawer { flex: 1; min-height: 0; background: var(--panel); border: 1px solid var(--border); border-radius: 8px; display: flex; flex-direction: column; overflow: hidden; }
  .tabs { display: flex; border-bottom: 1px solid var(--border); background: #080c13; flex-shrink: 0; overflow-x: auto; }
  .tab-btn { flex: 1; border: none; border-right: 1px solid var(--border); border-radius: 0; padding: 8px 6px; font-size: 10px; background: transparent; color: var(--muted); white-space: nowrap; }
  .tab-btn.active { background: var(--panel); color: var(--accent); border-bottom: 2px solid var(--accent); }
  .tab-body { flex: 1; min-height: 0; overflow-y: auto; padding: 10px; display: none; flex-direction: column; gap: 8px; }
  .tab-body.active { display: flex; }
  .filter-bar { display: flex; gap: 6px; flex-shrink: 0; }
  .filter-bar input, .filter-bar select { background: #05080d; border: 1px solid #29384d; color: var(--text); padding: 6px 8px; border-radius: 5px; font-family: inherit; font-size: 11px; }
  .filter-bar input { flex: 1; }
  table { width: 100%; border-collapse: collapse; font-size: 11px; }
  th { text-align: left; padding: 6px; border-bottom: 1px solid var(--border); color: var(--muted); font-size: 10px; text-transform: uppercase; position: sticky; top: 0; background: var(--panel); }
  td { padding: 5px 6px; border-bottom: 1px solid #141d2b; vertical-align: top; }
  tr.clickable:hover { background: #121c2c; cursor: pointer; }
  .q-good { color: #4ade80; font-weight: 700; }
  .q-stale { color: #fbbf24; font-weight: 700; }
  .q-fault { color: #f87171; font-weight: 700; }
  .form-grid { display: grid; grid-template-columns: 1fr 1fr; gap: 8px; background: #080d15; padding: 10px; border: 1px solid var(--border); border-radius: 6px; }
  .form-grid label { font-size: 10px; color: var(--muted); display: flex; flex-direction: column; gap: 4px; }
  .form-grid input, .form-grid select { background: #05080d; border: 1px solid #29384d; color: var(--text); padding: 6px; border-radius: 4px; font-family: inherit; font-size: 11.5px; }
  .box-card { background: #080d15; border: 1px solid var(--border); border-radius: 6px; padding: 9px; font-size: 11px; }
  pre.raw-debug { margin: 0; font-size: 10.5px; color: #94a3b8; white-space: pre-wrap; word-break: break-word; }

  /* v0.7.1 Station Command Deck (:12002/#deck) — Glove-Friendly Touchscreen Tiles & 5s Amber Motion Guard */
  .deck-hdr-bar { display: flex; flex-wrap: wrap; align-items: center; justify-content: space-between; gap: 8px; background: #070d16; border: 1px solid #223249; border-radius: 7px; padding: 8px 10px; flex-shrink: 0; }
  .deck-mod-bar { display: flex; gap: 5px; flex-wrap: wrap; align-items: center; flex-shrink: 0; }
  .mod-pill { padding: 6px 11px; border-radius: 6px; font-size: 11px; font-weight: 800; background: #0d1624; border: 1px solid #2b3c56; color: #94a3b8; cursor: pointer; }
  .mod-pill.active { background: rgba(56,189,248,0.18); border-color: var(--accent); color: #f8fafc; }
  a.portal-btn { display: inline-flex; align-items: center; gap: 5px; padding: 7px 12px; border-radius: 6px; background: #1d4ed8; border: 1px solid #60a5fa; color: #fff; font-size: 11px; font-weight: 800; text-decoration: none; letter-spacing: 0.03em; }
  a.portal-btn:hover { background: #2563eb; border-color: #93c5fd; }
  .deck-arm-bar { display: none; align-items: center; justify-content: space-between; gap: 10px; padding: 10px 12px; border-radius: 7px; background: rgba(245,158,11,0.18); border: 2px solid #f59e0b; color: #fef3c7; font-size: 12px; font-weight: 800; flex-shrink: 0; }
  .deck-arm-bar.active { display: flex; }
  .deck-grid { display: grid; grid-template-columns: repeat(3, 1fr); gap: 8px; flex: 1; align-content: start; }
  @media (max-width: 900px) { .deck-grid { grid-template-columns: repeat(2, 1fr); } }
  .deck-tile { min-height: 88px; background: #09121e; border: 1.5px solid #24354d; border-radius: 8px; padding: 9px 10px; display: flex; flex-direction: column; justify-content: space-between; gap: 6px; cursor: pointer; text-align: left; user-select: none; transition: transform 0.08s, border-color 0.12s, background 0.12s; }
  .deck-tile:hover { border-color: var(--accent); background: #0e1a2b; }
  .deck-tile:active { transform: scale(0.985); }
  .deck-tile.host-cls { border-left: 4px solid #38bdf8; }
  .deck-tile.act-cls { border-left: 4px solid #f59e0b; }
  .deck-tile.armed { background: rgba(245,158,11,0.22); border: 2px solid #fbbf24; box-shadow: 0 0 14px rgba(245,158,11,0.35); }
  .tile-top { display: flex; align-items: center; justify-content: space-between; gap: 6px; }
  .slot-num { display: inline-flex; align-items: center; justify-content: center; min-width: 24px; height: 22px; padding: 0 6px; border-radius: 5px; background: #162438; border: 1px solid #38bdf8; color: #7dd3fc; font-size: 11.5px; font-weight: 900; }
  .cls-badge { font-size: 9.5px; font-weight: 800; padding: 2px 6px; border-radius: 4px; letter-spacing: 0.03em; }
  .cls-badge.host { background: rgba(56,189,248,0.14); color: #7dd3fc; border: 1px solid rgba(56,189,248,0.4); }
  .cls-badge.act { background: rgba(245,158,11,0.15); color: #fcd34d; border: 1px solid rgba(245,158,11,0.45); }
  .tile-title { font-size: 12px; font-weight: 800; color: #f8fafc; line-height: 1.25; word-break: break-word; }
  .tile-params { font-size: 10px; color: #94a3b8; white-space: nowrap; overflow: hidden; text-overflow: ellipsis; }
  .deck-ftr { display: flex; justify-content: space-between; align-items: center; gap: 8px; padding-top: 4px; font-size: 11px; color: var(--muted); flex-shrink: 0; }
</style>
</head>
<body>
<header>
  <div class="brand">
    <span id="hdrDot" class="dot"></span>
    <span>MECH-BOB v0.7.4 // PORTABLE MAGISTRATE &amp; COMMAND DECK</span>
  </div>
  <div class="hdr-right">
    <button id="hdrDeckBtn" class="primary" onclick="openDeckView()" title="Open Station Command Deck (#deck)">COMMAND DECK</button>
    <span id="secPill" class="pill ok" title="Clearance tier (lock via Order 66 or mech-bob lock; unlock via local terminal: mech-bob unlock)">CLEARANCE: L2 COMMAND</span>
    <span id="healthPill" class="pill ok">LOADING</span>
    <span id="rssPill" class="pill">RSS -- MB</span>
    <span id="asrPill" class="pill">ASR GEAR 0</span>
    <select id="voiceSel" class="hdr-sel" onchange="changeVoice(this.value)" title="Select offline Piper Neural Voice">
      <option value="alan">VOICE: ALAN [Ship AI]</option>
      <option value="ryan">VOICE: RYAN [Shop US]</option>
    </select>
    <button id="speakBtn" onclick="toggleSpeak()">SPEAK OFF</button>
    <button onclick="stopAudio()" title="Cut active audio playback immediately">STOP AUDIO</button>
    <button onclick="replayAudio()" title="Replay last spoken B.O.B. response">REPLAY</button>
    <button onclick="askBob('lock station')" title="Immediately lock station back to L0: LOCKED">LOCK</button>
    <button class="halt" onclick="askBob('bob stop')">HALT / ABORT</button>
  </div>
</header>

<div id="rcBanner">
  <div class="rc-main">
    <div id="rcTitle" class="rc-title"></div>
    <div id="rcDesc"></div>
    <div id="rcSupp" class="rc-sub"></div>
  </div>
  <div style="display:flex;gap:6px;flex-shrink:0;">
    <button class="go" onclick="askBob('fix error')">FIX ERROR (GOAP)</button>
    <button onclick="askBob('why is ethercat down')">EXPLAIN ROOT CAUSE</button>
    <button onclick="askBob('commission ECR60')">COMMISSIONING</button>
  </div>
</div>

<div class="cockpit">
  <section class="comms-pane">
    <div class="pane-hdr">
      <span>Executive Comms, Proactive Watch &amp; Reasoning Feed</span>
      <span id="dialogBadge" class="pill">STATE: IDLE</span>
    </div>
    <div class="chips-bar">
      <span class="chip" onclick="askBob('fix error')">Fix Error (GOAP)</span>
      <span class="chip" onclick="askBob('execute maneuver delta one')">Maneuver Delta One</span>
      <span class="chip" onclick="askBob('battle stations')">Battle Stations</span>
      <span class="chip" onclick="askBob('when MOTION.ECAT.BusUp turns on, announce EtherCAT bus operational')">Watch BusUp</span>
      <span class="chip" onclick="askBob('how are you')">How Are You?</span>
      <span class="chip" onclick="askBob('list studio skills')">Studio Skills</span>
      <span class="chip" onclick="askBob('how are baselines')">Baselines &amp; Drift</span>
      <span class="chip" onclick="askBob('recent events')">Episodic History</span>
      <span class="chip" onclick="askBob('what is the temperature outside')">Outdoor Weather</span>
      <span class="chip" onclick="askBob('what is cpu')">CPU Overview</span>
      <span class="chip" onclick="askBob('give me a full sitrep')">Full Sitrep</span>
    </div>
    <div id="feed" class="feed"></div>
    <div class="composer">
      <input id="cmdIn" type="text" autocomplete="off" placeholder="Try: 'fix error', 'execute maneuver delta one', 'when CPU temp exceeds 60 degrees, alert me', 'provision Baldor e100 on CAN bus as axis SPINDLE, node 3'..." />
      <button class="primary" onclick="submitInput()">ASK B.O.B.</button>
    </div>
  </section>

  <section class="right-pane">
    <div class="cards-row">
      <div class="hw-card">
        <div class="hw-hdr"><span>Karbon 300 Host</span><span id="hostDot" class="dot"></span></div>
        <div class="kv-row"><span class="kv-k">CPU Temp</span><span id="cTemp" class="kv-v">--</span></div>
        <div class="bar-bg"><div id="cTempBar" class="bar-fill" style="width:0%"></div></div>
        <div class="kv-row"><span class="kv-k">bobd RSS (&lt;65M)</span><span id="cRss" class="kv-v">--</span></div>
        <div class="bar-bg"><div id="cRssBar" class="bar-fill" style="width:0%"></div></div>
        <div class="kv-row"><span class="kv-k">System RAM</span><span id="cRam" class="kv-v">--</span></div>
        <div class="kv-row"><span class="kv-k">Uptime / Load</span><span id="cUp" class="kv-v">--</span></div>
      </div>

      <div class="hw-card">
        <div class="hw-hdr"><span id="nicTitle">Fieldbus NIC</span><span id="nicDot" class="dot"></span></div>
        <div class="kv-row"><span class="kv-k">Link / Speed</span><span id="nLink" class="kv-v">--</span></div>
        <div class="kv-row"><span class="kv-k">Session Drops</span><span id="nSessDrops" class="kv-v">--</span></div>
        <div class="kv-row"><span class="kv-k">Boot Link Downs</span><span id="nBootDowns" class="kv-v">--</span></div>
        <div class="kv-row"><span class="kv-k">RX CRC / TX Drop</span><span id="nCrc" class="kv-v">--</span></div>
        <div class="kv-row"><span class="kv-k">Mgmt LAN</span><span id="nLan" class="kv-v">--</span></div>
      </div>

      <div class="hw-card">
        <div class="hw-hdr"><span>EtherCAT &amp; Axis 0</span><span id="ecatDot" class="dot"></span></div>
        <div class="kv-row"><span class="kv-k">Bus / WKC</span><span id="eBus" class="kv-v">--</span></div>
        <div class="kv-row"><span class="kv-k">CiA 402 State</span><span id="eSw" class="kv-v" style="font-size:10px">--</span></div>
        <div class="kv-row"><span class="kv-k">Position</span><span id="ePos" class="kv-v">--</span></div>
        <div class="kv-row"><span class="kv-k">Homed / Lease</span><span id="eFlags" class="kv-v">--</span></div>
        <div class="kv-row"><span class="kv-k">Fault / 0x603F</span><span id="eFault" class="kv-v">--</span></div>
      </div>
    </div>

    <div class="drawer">
      <div class="tabs">
        <button id="deckTabBtn" class="tab-btn" onclick="openDeckView()">0. Command Deck</button>
        <button class="tab-btn active" onclick="switchTab(0)">1. GVL Tags</button>
        <button class="tab-btn" onclick="switchTab(1)">2. Rules (WHEN-&gt;DO)</button>
        <button class="tab-btn" onclick="switchTab(2)">3. GOAP &amp; Stager</button>
        <button class="tab-btn" onclick="switchTab(3)">4. Maneuvers</button>
        <button class="tab-btn" onclick="switchTab(4)">5. Hardware KB</button>
        <button class="tab-btn" onclick="switchTab(5)">6. Calibrate</button>
        <button class="tab-btn" onclick="switchTab(6)">7. Continuity</button>
        <button class="tab-btn" onclick="switchTab(7)">8. Raw JSON</button>
      </div>

      <!-- COMMAND DECK (#deck): Auto-Populated StationBOB_CALLABLE Tiles + :12000 Studio Portal -->
      <div id="tabDeck" class="tab-body">
        <div class="deck-hdr-bar">
          <div style="display:flex;align-items:center;gap:8px;flex-wrap:wrap;">
            <b style="color:var(--accent);font-size:11.5px;">STATION:</b>
            <select id="deckStationSel" class="hdr-sel" onchange="selectDeckStation(this.value)">
              <option value="">(0 PAIRED STATIONS)</option>
            </select>
            <span id="deckLinkBadge" class="pill warn">STANDALONE</span>
          </div>
          <div style="display:flex;align-items:center;gap:6px;flex-wrap:wrap;">
            <button onclick="readCurrentDeckAloud()" title="Read numbered Command Deck options aloud via Piper TTS">READ DECK</button>
            <button onclick="syncActiveDeckStation()" title="Sync /api/bob/manifest from active Mech-Studio station">SYNC</button>
            <a id="studioPortalLink" class="portal-btn" href="http://127.0.0.1:12000" target="_blank" rel="noopener">OPEN :12000 STUDIO PORTAL &#8599;</a>
          </div>
        </div>

        <div id="deckModBar" class="deck-mod-bar">
          <button class="mod-pill active" onclick="selectDeckModule('ALL')">ALL</button>
          <button class="mod-pill" onclick="selectDeckModule('HOST')">HOST</button>
          <button class="mod-pill" onclick="selectDeckModule('MOTION')">MOTION</button>
          <button class="mod-pill" onclick="selectDeckModule('IO')">IO</button>
          <button class="mod-pill" onclick="selectDeckModule('RULES')">RULES</button>
        </div>

        <div id="deckArmBar" class="deck-arm-bar">
          <span id="deckArmText">ARMED MACHINE_ACTUATION — 5s WINDOW</span>
          <div style="display:flex;gap:8px;flex-shrink:0;">
            <button class="go" style="padding:8px 16px;font-size:12px;" onclick="confirmArmedDeckSlot()">CONFIRM / GO</button>
            <button class="halt" style="padding:8px 12px;" onclick="cancelArmedDeckSlot()">CANCEL</button>
          </div>
        </div>

        <div id="deckGrid" class="deck-grid"></div>

        <div class="deck-ftr">
          <button onclick="changeDeckPage('prev_page')">&larr; PREV PAGE</button>
          <span id="deckPageInfo">PAGE 1 / 1 &bull; Say "option 1..9" or tap tile</span>
          <button onclick="changeDeckPage('next_page')">NEXT PAGE &rarr;</button>
        </div>
      </div>

      <!-- TAB 0: GVL Tags -->
      <div id="tab0" class="tab-body active">
        <div class="filter-bar">
          <input id="gvlSearch" type="text" placeholder="Filter live /dev/shm/mech_gvl tags..." oninput="renderGvlTable()" />
          <select id="gvlFam" onchange="renderGvlTable()">
            <option value="">ALL FAMILIES</option>
            <option value="AXIS">AXIS</option>
            <option value="MOTION">MOTION</option>
            <option value="BOB">BOB</option>
            <option value="GENERAL">GENERAL</option>
          </select>
        </div>
        <div style="overflow-y:auto;flex:1;">
          <table>
            <thead><tr><th>Tag</th><th>Type</th><th>Quality</th><th>Value</th></tr></thead>
            <tbody id="gvlTbody"></tbody>
          </table>
        </div>
      </div>

      <!-- TAB 1: Standing WHEN -> DO Rules -->
      <div id="tab1" class="tab-body">
        <div class="filter-bar">
          <input id="ruleIn" type="text" placeholder="e.g. when MOTION.ECAT.BusUp turns on, announce EtherCAT bus operational" />
          <button class="primary" onclick="submitNewRule()">ARM RULE</button>
        </div>
        <div style="overflow-y:auto;flex:1;">
          <table>
            <thead><tr><th>ID / State</th><th>Condition &amp; Action</th><th>Fires</th><th>Controls</th></tr></thead>
            <tbody id="rulesTbody"></tbody>
          </table>
        </div>
      </div>

      <!-- TAB 2: Active GOAP Plan & Mech-Studio Blueprint Stager -->
      <div id="tab2" class="tab-body">
        <div class="box-card">
          <div style="display:flex;justify-content:space-between;align-items:center;margin-bottom:6px;">
            <b style="color:var(--accent)">Active GOAP Recovery / Bring-Up Plan</b>
            <div style="display:flex;gap:5px;">
              <button class="go" onclick="askBob('fix error')">SYNTHESIZE FIX</button>
              <button onclick="goapAction('confirm')">SAY GO</button>
              <button onclick="goapAction('abort')">ABORT</button>
            </div>
          </div>
          <div id="goapBox" style="color:var(--muted);">No active GOAP plan.</div>
        </div>
        <div class="box-card">
          <div style="display:flex;justify-content:space-between;align-items:center;margin-bottom:6px;">
            <b style="color:#4ade80">Mech-Studio (:12000/:12001) Blueprint Stager</b>
            <div style="display:flex;gap:5px;">
              <button class="go" onclick="goapAction('commit_studio')">COMMIT (.bak)</button>
              <button onclick="goapAction('discard_studio')">DISCARD</button>
              <button onclick="goapAction('rollback_studio')">ROLLBACK LAST</button>
            </div>
          </div>
          <pre id="stagerBox" class="raw-debug">No staged Mech-Studio blueprint.</pre>
        </div>
      </div>

      <!-- TAB 3: Star-Trek Tactical Maneuvers & Protocols -->
      <div id="tab3" class="tab-body">
        <div class="filter-bar">
          <input id="manDefIn" type="text" placeholder="define maneuver Alpha One: announce starting cut cycle, wait 500 ms, check backstop" />
          <button class="primary" onclick="defineManeuverUi()">DEFINE</button>
          <button class="halt" onclick="maneuverAction('abort','')">ABORT ACTIVE</button>
        </div>
        <div style="overflow-y:auto;flex:1;">
          <table>
            <thead><tr><th>Maneuver / Protocol</th><th>Steps</th><th>Description</th><th>Action</th></tr></thead>
            <tbody id="manTbody"></tbody>
          </table>
        </div>
      </div>

      <!-- TAB 4: Hardware KB -->
      <div id="tab4" class="tab-body">
        <div class="filter-bar">
          <select id="drvSelect" onchange="renderDriveRef()">
            <option value="">ALL DRIVES</option>
            <option value="RTELLIGENT_ECR60">RTelligent ECR60</option>
            <option value="BALDOR_MICROFLEX_E100">Baldor MicroFlex e100</option>
          </select>
          <select id="drvSec" onchange="renderDriveRef()">
            <option value="regs">SDO Registers</option>
            <option value="faults">Fault &amp; AL Codes</option>
            <option value="wiring">Wiring &amp; Shielding</option>
            <option value="check">Commissioning Steps</option>
            <option value="nuggets">Persona Nuggets</option>
          </select>
          <input id="drvSearch" type="text" placeholder="Search hex, name, pinout, trigger, or symptom..." oninput="renderDriveRef()" />
        </div>
        <div style="overflow-y:auto;flex:1;">
          <table>
            <thead id="drvThead"></thead>
            <tbody id="drvTbody"></tbody>
          </table>
        </div>
      </div>

      <!-- TAB 5: Calibrate & Teach -->
      <div id="tab5" class="tab-body">
        <div style="font-size:11px;font-weight:800;color:var(--accent);">2-Point Empirical Tape-Measure Calibration</div>
        <div class="form-grid">
          <label>Target Axis<select id="calTgt"><option value="BACKSTOP">BACKSTOP</option><option value="SPINDLE">SPINDLE</option><option value="FENCE">FENCE</option></select></label>
          <label>Commit Mode<select id="calConfirm"><option value="false">Preview Scale Only</option><option value="true">Save to bob.db</option></select></label>
          <label>Point A Pulses<input id="calPa" type="number" value="0" /></label>
          <label>Point A Tape (in)<input id="calTa" type="text" value="0" /></label>
          <label>Point B Pulses<input id="calPb" type="number" value="120000" /></label>
          <label>Point B Tape (in)<input id="calTb" type="text" value="12" /></label>
        </div>
        <div style="display:flex;gap:8px;align-items:center;">
          <button class="primary" onclick="submitCalibrate()">COMPUTE / SAVE CALIBRATION</button>
          <span id="calOut" style="font-size:11px;color:#4ade80;"></span>
        </div>

        <div style="font-size:11px;font-weight:800;color:var(--accent);margin-top:8px;">Teach Permanent Vocabulary / Ontology Alias (bob.db)</div>
        <div class="filter-bar">
          <input id="aliasTerm" type="text" placeholder="Spoken/typed term (e.g. 'spindle temp')" />
          <select id="aliasTarget">
            <option value="concept:Host.Cpu.Overview">Host.Cpu.Overview</option>
            <option value="concept:Host.Thermal.CpuTemp">Host.Thermal.CpuTemp</option>
            <option value="concept:Host.Clock">Host.Clock</option>
            <option value="concept:Network.Nic.Health">Network.Nic.Health</option>
            <option value="concept:Fieldbus.EtherCAT.State">Fieldbus.EtherCAT.State</option>
            <option value="concept:Motion.Axis.Readout">Motion.Axis.Readout</option>
            <option value="concept:System.Sitrep">System.Sitrep</option>
            <option value="concept:Timeline.History">Timeline.History</option>
            <option value="concept:System.Baselines">System.Baselines</option>
            <option value="concept:Environment.Weather">Environment.Weather</option>
            <option value="verb:enable_axis">Action: enable_axis</option>
            <option value="verb:home_axis">Action: home_axis</option>
            <option value="verb:clear_fault">Action: clear_fault</option>
          </select>
          <button onclick="submitManualAlias()">BIND ALIAS</button>
        </div>
        <table>
          <thead><tr><th>Term / Alias</th><th>Kind</th><th>Mapped Concept / Action</th></tr></thead>
          <tbody id="aliasTbody"></tbody>
        </table>
      </div>

      <!-- TAB 6: Executive Continuity, Baselines, Weather & Episodic Log -->
      <div id="tab6" class="tab-body">
        <div class="box-card">
          <div style="display:flex;justify-content:space-between;align-items:center;margin-bottom:4px;">
            <b style="color:var(--accent)">Tier-1 Focus (10m) &amp; Tier-2 Active Batch Job</b>
            <div style="display:flex;gap:5px;">
              <button onclick="askBob('next cut')">NEXT CUT</button>
              <button onclick="askBob('previous cut')">PREV CUT</button>
              <button onclick="askBob('batch status')">BATCH STATUS</button>
            </div>
          </div>
          <div id="memJobBox" style="color:var(--muted);">No active batch job.</div>
        </div>
        <div class="box-card">
          <div style="display:flex;justify-content:space-between;align-items:center;">
            <b style="color:#38bdf8">Mech-Studio Manifest Skills &amp; Exposed Globals (BOB_EXEC)</b>
            <button onclick="askBob('refresh studio manifest')">SYNC MANIFEST</button>
          </div>
          <div id="memSkillsBox" style="margin-top:4px;color:var(--muted);">0 BOB_CALLABLE skills | 0 exposed globals</div>
        </div>
        <div class="box-card">
          <div style="display:flex;justify-content:space-between;align-items:center;">
            <b style="color:#f59e0b">ROBDD Proofs, Flat-Array Behavior Tree, Spatial SPRT, SSE4.2 Goertzel &amp; ZVD</b>
            <button onclick="askBob('calibrate anti-sway on backstop')">CALIBRATE ZVD</button>
          </div>
          <div id="memV06Box" style="margin-top:4px;color:#e2e8f0;">Loading v0.6.0 formal &amp; SIMD telemetry...</div>
        </div>
        <div class="box-card">
          <b style="color:#4ade80">@nogc Welford Baselines &amp; Outdoor Weather Cache</b>
          <div id="memBaseBox" style="margin-top:4px;color:#e2e8f0;">Loading baselines...</div>
          <div id="memWxBox" style="margin-top:4px;color:var(--muted);">Weather: unconfigured</div>
        </div>
        <div style="overflow-y:auto;flex:1;">
          <table>
            <thead><tr><th>UTC</th><th>Category</th><th>Subject</th><th>Summary</th></tr></thead>
            <tbody id="memEvTbody"></tbody>
          </table>
        </div>
      </div>

      <!-- TAB 7: Raw JSON -->
      <div id="tab7" class="tab-body">
        <pre id="rawJsonOut" class="raw-debug">Loading diagnostic snapshot...</pre>
      </div>
    </div>
  </section>
</div>

<audio id="bobAudio" preload="none"></audio>

<script>
let speakEnabled = (localStorage.getItem('bob_speak_enabled') === '1');
let activeVoice = 'alan';
let lastAudioUrl = '/api/tts.wav?last=1';
let audioPlayGen = 0;
let cmdHistory = [];
let histIdx = -1;
let gvlCache = [];
let cartCache = null;
let lastEventSeq = -1;
let lastSeenDeckSeq = 0;
let deckViewActive = false;
let currentDeckState = null;

function syncSpeakBtn() {
  const b = document.getElementById('speakBtn');
  b.textContent = speakEnabled ? 'SPEAK ON' : 'SPEAK OFF';
  b.className = speakEnabled ? 'speak-on' : '';
}
syncSpeakBtn();

function esc(s) {
  return String(s == null ? '' : s)
    .replace(/&/g, '&amp;').replace(/</g, '&lt;').replace(/>/g, '&gt;').replace(/"/g, '&quot;');
}

function fmtUp(sec) {
  sec = Number(sec || 0);
  const d = Math.floor(sec / 86400), h = Math.floor((sec % 86400) / 3600), m = Math.floor((sec % 3600) / 60);
  return d > 0 ? `${d}d ${h}h ${m}m` : (h > 0 ? `${h}h ${m}m` : `${m}m`);
}

function stopAudio() {
  audioPlayGen++;
  const a = document.getElementById('bobAudio');
  try {
    a.pause();
    a.removeAttribute('src');
    a.load();
  } catch (e) {}
}

function playAudioUrl(url) {
  stopAudio();
  const myGen = audioPlayGen;
  const a = document.getElementById('bobAudio');
  const sep = url.includes('?') ? '&' : '?';
  a.src = `${url}${sep}t=${Date.now()}`;
  a.play().catch(() => {
    if (myGen !== audioPlayGen) return;
  });
}

function toggleSpeak() {
  speakEnabled = !speakEnabled;
  localStorage.setItem('bob_speak_enabled', speakEnabled ? '1' : '0');
  syncSpeakBtn();
  if (speakEnabled) replayAudio();
  else stopAudio();
}

function replayAudio() {
  playAudioUrl(`/api/tts.wav?last=1&voice=${encodeURIComponent(activeVoice)}`);
}

async function changeVoice(v) {
  stopAudio();
  activeVoice = (v === 'ryan') ? 'ryan' : 'alan';
  try {
    await fetch('/api/voice', {
      method: 'POST',
      headers: {'Content-Type': 'application/json'},
      body: JSON.stringify({voice: activeVoice})
    });
    if (speakEnabled) replayAudio();
  } catch (e) {}
}

function switchTab(idx) {
  deckViewActive = false;
  if (window.location.hash === '#deck') {
    history.replaceState(null, '', window.location.pathname);
  }
  const deckBtn = document.getElementById('deckTabBtn');
  const deckPanel = document.getElementById('tabDeck');
  if (deckBtn) deckBtn.classList.remove('active');
  if (deckPanel) deckPanel.classList.remove('active');
  const stdBtns = Array.from(document.querySelectorAll('.tab-btn')).filter(b => b.id !== 'deckTabBtn');
  const stdPanels = Array.from(document.querySelectorAll('.tab-body')).filter(p => p.id !== 'tabDeck');
  stdBtns.forEach((b, i) => b.classList.toggle('active', i === idx));
  stdPanels.forEach((p, i) => p.classList.toggle('active', i === idx));
}

function openDeckView(pushHash = true) {
  deckViewActive = true;
  if (pushHash && window.location.hash !== '#deck') {
    history.replaceState(null, '', '#deck');
  }
  document.querySelectorAll('.tab-btn').forEach(b => b.classList.toggle('active', b.id === 'deckTabBtn'));
  document.querySelectorAll('.tab-body').forEach(p => p.classList.toggle('active', p.id === 'tabDeck'));
  refreshCommandDeck();
}

async function refreshCommandDeck() {
  try {
    const r = await fetch('/api/deck');
    const d = await r.json();
    renderCommandDeck(d);
  } catch (e) {}
}

function renderCommandDeck(d) {
  if (!d || !d.ok) return;
  currentDeckState = d;
  if (Number(d.deck_seq || 0) > lastSeenDeckSeq) {
    const prev = lastSeenDeckSeq;
    lastSeenDeckSeq = Number(d.deck_seq || 0);
    if (prev > 0 && d.deck_open && !deckViewActive) {
      openDeckView(true);
    }
  }

  const sel = document.getElementById('deckStationSel');
  const stations = d.stations || [];
  if (stations.length === 0) {
    sel.innerHTML = '<option value="">(0 PAIRED STATIONS — STANDALONE)</option>';
  } else {
    sel.innerHTML = stations.map(s =>
      `<option value="${esc(s.alias)}" ${s.is_active ? 'selected' : ''}>${esc(s.alias)} (${s.blocks_count} skills, ${s.tags_count} tags)</option>`
    ).join('');
  }

  const lb = document.getElementById('deckLinkBadge');
  if (!d.has_station) {
    lb.className = 'pill warn';
    lb.textContent = 'NO PAIRED STUDIO';
  } else if (d.reachable) {
    lb.className = 'pill ok';
    lb.textContent = d.has_ecat_bus
      ? (d.ecat_bus_up ? 'ONLINE 20Hz • ECAT OP' : 'ONLINE 20Hz • ECAT OFFLINE')
      : 'ONLINE 20Hz • HOST READY';
  } else {
    lb.className = 'pill fault';
    lb.textContent = 'STATION OFFLINE';
  }

  const pLink = document.getElementById('studioPortalLink');
  pLink.href = d.studio_portal_url || 'http://127.0.0.1:12000';
  pLink.title = d.studio_portal_url
    ? `Open ${d.active_station_alias} Mech-Studio Web Portal (${d.studio_portal_url})`
    : 'Open local Mech-Studio :12000 Web Portal';

  const mods = d.modules || ['ALL', 'HOST', 'MOTION', 'IO', 'RULES'];
  document.getElementById('deckModBar').innerHTML = mods.map(m =>
    `<button class="mod-pill ${d.active_module === m ? 'active' : ''}" onclick="selectDeckModule('${esc(m)}')">${esc(m)}</button>`
  ).join('');

  const armBar = document.getElementById('deckArmBar');
  if (Number(d.armed_slot || 0) > 0 && Number(d.armed_remaining_ms || 0) > 0) {
    armBar.className = 'deck-arm-bar active';
    const remS = (Number(d.armed_remaining_ms) / 1000).toFixed(1);
    document.getElementById('deckArmText').textContent =
      `ARMED [SLOT #${d.armed_slot}] ${d.armed_callable_id} (${remS}s left) — Tap CONFIRM / GO or speak "Go"`;
  } else {
    armBar.className = 'deck-arm-bar';
  }

  const slots = d.slots || [];
  const grid = document.getElementById('deckGrid');
  if (slots.length === 0) {
    grid.innerHTML = `<div class="box-card" style="grid-column:1/-1;color:var(--muted);padding:16px;">` +
      (d.has_station
        ? `0 synced callables in <b>${esc(d.active_module)}</b> module on <b>${esc(d.active_station_alias)}</b>.`
        : `Pair a Mech-Studio station via <code>mech-bob pair &lt;alias&gt; &lt;host:12000&gt; --pin &lt;6-digit&gt;</code> to populate Command Deck tiles.`) +
      `</div>`;
  } else {
    grid.innerHTML = slots.map(s => {
      const isHost = (s.execution_class === 'HOST_ACTION');
      const clsTile = `deck-tile ${isHost ? 'host-cls' : 'act-cls'}${s.armed ? ' armed' : ''}`;
      const badgeCls = isHost ? 'cls-badge host' : 'cls-badge act';
      const badgeTxt = s.armed
        ? 'ARMED • TAP TO CONFIRM'
        : (isHost ? `HOST_ACTION • L${s.min_tier}` : `MACHINE_ACTUATION • L${s.min_tier} 2-STEP`);
      return `<button class="${clsTile}" onclick="triggerDeckTile(${s.slot}, ${s.armed ? 'true' : 'false'})">` +
             `<div class="tile-top"><span class="slot-num">[${s.slot}]</span><span class="${badgeCls}">${esc(badgeTxt)}</span></div>` +
             `<div class="tile-title">${esc(s.display_title || s.name)}</div>` +
             `<div class="tile-params">${esc(s.name)} &bull; ${esc(s.param_summary || 'no params')}</div>` +
             `</button>`;
    }).join('');
  }

  document.getElementById('deckPageInfo').textContent =
    `PAGE ${(d.page_index || 0) + 1} / ${d.total_pages || 1} (${d.total_items || 0} items) • Say "option 1..9" or speak skill name directly`;
}

async function selectDeckStation(stationAlias) {
  if (!stationAlias) return;
  const r = await fetch('/api/deck/select', {
    method: 'POST', headers: {'Content-Type': 'application/json'},
    body: JSON.stringify({station: stationAlias})
  });
  renderCommandDeck(await r.json());
}

async function selectDeckModule(mod) {
  const r = await fetch('/api/deck/select', {
    method: 'POST', headers: {'Content-Type': 'application/json'},
    body: JSON.stringify({module: mod})
  });
  renderCommandDeck(await r.json());
}

async function changeDeckPage(action) {
  const r = await fetch('/api/deck/select', {
    method: 'POST', headers: {'Content-Type': 'application/json'},
    body: JSON.stringify({action})
  });
  renderCommandDeck(await r.json());
}

async function triggerDeckTile(slotNum, alreadyArmed) {
  stopAudio();
  const r = await fetch('/api/deck/exec', {
    method: 'POST', headers: {'Content-Type': 'application/json'},
    body: JSON.stringify({slot: Number(slotNum), confirm: !!alreadyArmed})
  });
  const j = await r.json();
  appendBobMsg(j, true);
  if (j.deck) renderCommandDeck(j.deck);
  else refreshCommandDeck();
}

async function confirmArmedDeckSlot() {
  stopAudio();
  const r = await fetch('/api/deck/exec', {
    method: 'POST', headers: {'Content-Type': 'application/json'},
    body: JSON.stringify({action: 'confirm', confirm: true})
  });
  const j = await r.json();
  appendBobMsg(j, true);
  if (j.deck) renderCommandDeck(j.deck);
  else refreshCommandDeck();
}

async function cancelArmedDeckSlot() {
  const r = await fetch('/api/deck/exec', {
    method: 'POST', headers: {'Content-Type': 'application/json'},
    body: JSON.stringify({action: 'cancel'})
  });
  const j = await r.json();
  appendBobMsg(j, true);
  if (j.deck) renderCommandDeck(j.deck);
}

function readCurrentDeckAloud() {
  const st = (currentDeckState && currentDeckState.active_station_alias) ? (' for ' + currentDeckState.active_station_alias) : '';
  askBob('read the command deck' + st, true);
}

async function syncActiveDeckStation() {
  if (!currentDeckState || !currentDeckState.active_station_alias) return;
  await fetch('/api/stations', {
    method: 'POST', headers: {'Content-Type': 'application/json'},
    body: JSON.stringify({action: 'sync', alias: currentDeckState.active_station_alias})
  });
  refreshCommandDeck();
}

function appendUserMsg(text) {
  const feed = document.getElementById('feed');
  const div = document.createElement('div');
  div.className = 'msg user';
  div.innerHTML = `<div class="msg-meta"><span>OPERATOR</span><span>${new Date().toLocaleTimeString()}</span></div><div class="msg-text">${esc(text)}</div>`;
  feed.appendChild(div);
  feed.scrollTop = feed.scrollHeight;
}

function appendProactiveCard(ev) {
  const feed = document.getElementById('feed');
  const div = document.createElement('div');
  div.className = 'msg proactive';
  div.innerHTML =
    `<div class="msg-meta"><span style="color:#fbbf24;font-weight:800;">PROACTIVE // ${esc(ev.kind)} (${esc(ev.title)})</span><span>#${ev.seq}</span></div>` +
    `<div class="msg-text">${esc(ev.display_text)}</div>`;
  feed.appendChild(div);
  feed.scrollTop = feed.scrollHeight;
  if (speakEnabled && ev.spoken_text) {
    playAudioUrl(`/api/tts.wav?voice=${encodeURIComponent(activeVoice)}&text=${encodeURIComponent(ev.spoken_text)}`);
  }
}

function appendBobMsg(j, autoSpeak = true) {
  const feed = document.getElementById('feed');
  const div = document.createElement('div');
  div.className = 'msg bob';

  const disp = j.display_text || j.reply || j.error || '';
  const spk  = j.spoken_text || '';
  const proof = j.proof_badge || `${j.layer || 'SYMBOLIC'}: ${j.concept_id || j.atom || 'exec'}`;
  let actionsHtml = '';

  if (Array.isArray(j.contextual_actions) && j.contextual_actions.length > 0) {
    actionsHtml += '<div class="ctx-actions">';
    for (const a of j.contextual_actions) {
      const cls = a.style === 'go' ? 'go' : '';
      actionsHtml += `<button class="${cls}" data-cmd="${esc(a.cmd)}" onclick="askBob(this.dataset.cmd)">${esc(a.label)}</button>`;
    }
    actionsHtml += '</div>';
  }

  if (Array.isArray(j.clarify_candidates) && j.clarify_candidates.length > 0) {
    actionsHtml += '<div class="ctx-actions">';
    for (const c of j.clarify_candidates) {
      actionsHtml += `<button class="primary" data-term="${esc(c.term)}" data-kind="${esc(c.bind_kind)}" data-target="${esc(c.bind_target)}" data-rerun="${esc(c.rerun_query)}" onclick="bindCandidate(this)">Bind '${esc(c.term)}' &rarr; ${esc(c.label)}</button>`;
    }
    actionsHtml += `<button onclick="askBob('cancel')">Cancel</button></div>`;
  }

  div.innerHTML =
    `<div class="msg-meta"><span>B.O.B. EXECUTIVE (${esc(j.dialog_state || 'IDLE')})</span><span>${Number(j.elapsed_ms || 0).toFixed(2)} ms | voice: ${esc(j.voice || activeVoice)}</span></div>` +
    `<div class="msg-text">${esc(disp)}</div>` +
    `<details class="proof"><summary>Symbolic Proof: ${esc(proof)}</summary>` +
    `<div class="proof-body">` +
    (spk ? `<div><b>Spoken Callout:</b> "${esc(spk)}"</div>` : '') +
    `<div>Layer: ${esc(j.layer || '')} | Concept: ${esc(j.concept_id || '')} | Source: ${esc(j.data_source || '')} | Exec: ${j.elapsed_us || 0} us</div></div></details>` +
    actionsHtml;

  feed.appendChild(div);
  feed.scrollTop = feed.scrollHeight;

  document.getElementById('dialogBadge').textContent = 'STATE: ' + (j.dialog_state || 'IDLE');
  if (j.audio_url) {
    lastAudioUrl = j.audio_url;
    if (autoSpeak && speakEnabled) playAudioUrl(j.audio_url);
  }
}

async function askBob(text, autoSpeak = true) {
  const clean = String(text || '').trim();
  if (!clean) return;
  stopAudio();
  appendUserMsg(clean);
  try {
    const r = await fetch('/api/command', {
      method: 'POST',
      headers: {'Content-Type': 'application/json'},
      body: JSON.stringify({text: clean, speaker_token: 1})
    });
    const j = await r.json();
    appendBobMsg(j, autoSpeak);
    refreshTelemetry();
    refreshExecutiveDeck();
  } catch (e) {
    appendBobMsg({reply: 'Console communication error: ' + e.message, dialog_state: 'IDLE'}, false);
  }
}

async function pollProactiveEvents() {
  try {
    if (lastEventSeq < 0) {
      const r0 = await fetch('/api/events?since=999999999');
      const j0 = await r0.json();
      lastEventSeq = Number(j0.latest_seq || 0);
      return;
    }
    const r = await fetch(`/api/events?since=${lastEventSeq}`);
    const j = await r.json();
    if (Array.isArray(j.events) && j.events.length > 0) {
      for (const ev of j.events) {
        if (ev.seq > lastEventSeq) lastEventSeq = ev.seq;
        appendProactiveCard(ev);
      }
      refreshExecutiveDeck();
    }
  } catch (e) {}
}

async function refreshExecutiveDeck() {
  try {
    const [rlR, gpR, mnR, mmR] = await Promise.all([
      fetch('/api/rules'), fetch('/api/goap'), fetch('/api/maneuvers'), fetch('/api/memory')
    ]);
    const rl = await rlR.json();
    const gp = await gpR.json();
    const mn = await mnR.json();
    const mm = await mmR.json();

    // Render Standing Rules
    let rb = '';
    for (const r of (rl.rules || [])) {
      const stCls = r.enabled ? 'q-good' : 'q-stale';
      rb += `<tr><td><b>#${r.id}</b> <span class="${stCls}">${r.enabled ? 'ARMED' : 'PAUSED'}</span></td>` +
            `<td><b>${esc(r.raw_source)}</b><br><span style="color:var(--muted)">${esc(r.lhs_source)} ${esc(r.cmp_op)} ${r.rhs_val} (hold ${r.hold_ms}ms) &rarr; ${esc(r.action_kind)}</span></td>` +
            `<td>${r.fire_count}</td>` +
            `<td style="display:flex;gap:4px;">` +
            `<button onclick="ruleCtrl(${r.id}, '${r.enabled ? 'pause' : 'resume'}')">${r.enabled ? 'PAUSE' : 'RESUME'}</button>` +
            `<button onclick="ruleCtrl(${r.id}, 'remove')">DEL</button></td></tr>`;
    }
    document.getElementById('rulesTbody').innerHTML = rb || '<tr><td colspan="4" style="color:var(--muted)">0 standing rules armed. Add one above!</td></tr>';

    // Render GOAP & Stager
    const g = gp.goap || {};
    if (g.active || (g.steps && g.steps.length > 0)) {
      let gh = `<div style="margin-bottom:4px;">Goal: <b>${esc(g.goal_name)}</b> on <b>${esc(g.target_axis)}</b> ${g.watching_hardware ? '<span class="q-stale">[20Hz WATCHER ARMED]</span>' : (g.completed ? '<span class="q-good">[COMPLETE]</span>' : '')}</div>`;
      for (const s of (g.steps || [])) {
        const mark = s.completed ? '[DONE]' : (s.current ? '[ACTIVE ->]' : '[PENDING]');
        const col = s.completed ? '#4ade80' : (s.current ? '#38bdf8' : '#94a3b8');
        gh += `<div style="color:${col}">${mark} Step ${s.step} [${esc(s.actor)}]: ${esc(s.title)}</div>`;
      }
      document.getElementById('goapBox').innerHTML = gh;
    } else {
      document.getElementById('goapBox').textContent = 'No active GOAP plan.';
    }

    const sb = gp.staged_blueprint || {};
    if (sb.active) {
      document.getElementById('stagerBox').textContent = `${sb.title}\n` + (sb.diffs || []).join('\n');
    } else {
      document.getElementById('stagerBox').textContent = gp.last_backup_path
        ? `No pending blueprint. Last backup: ${gp.last_backup_path}`
        : 'No staged Mech-Studio blueprint.';
    }

    // Render Maneuvers
    let mb = '';
    for (const m of (mn.maneuvers || [])) {
      mb += `<tr><td><b>${esc(m.display_name)}</b><br><span style="color:var(--muted)">${m.is_user_defined ? 'USER' : 'FACTORY'}</span></td>` +
            `<td>${m.step_count}</td><td>${esc(m.description)}</td>` +
            `<td><button class="primary" data-id="${esc(m.display_name)}" onclick="maneuverAction('run', this.dataset.id)">EXECUTE</button></td></tr>`;
    }
    document.getElementById('manTbody').innerHTML = mb;

    // Render Stage A Continuity, Baselines, Weather & Episodic Events
    const aj = mm.active_job || {};
    const wf = (mm.working_focus || [])[0];
    let jh = wf && wf.last_value_mixed
      ? `Focus: <b>${esc(wf.last_value_mixed)}</b> (${esc(wf.last_target || 'BACKSTOP')}, TTL ${wf.ttl_remaining_sec || 0}s) | `
      : 'Focus: idle | ';
    if (aj.active) {
      jh += `Batch: <b>${aj.piece_count} pcs @ ${esc(aj.part_mixed)}</b> from ${esc(aj.stock_mixed)} (next #${(aj.next_cut_idx || 0) + 1}: <b>${esc(aj.next_stop_mixed || 'done')}</b>)`;
    } else {
      jh += 'Batch: none active';
    }
    document.getElementById('memJobBox').innerHTML = jh;

    const cbs = mm.callable_blocks || [], egs = mm.exposed_globals || [];
    let skHtml = `schema_gen=${mm.studio_schema_gen || 0} | <b>${cbs.length}</b> BOB_CALLABLE skills, <b>${egs.length}</b> exposed globals`;
    if (cbs.length > 0) {
      skHtml += '<br>' + cbs.map(b => `<span style="color:#38bdf8;cursor:pointer;" data-cmd="${esc('run block ' + b.name)}" onclick="askBob(this.dataset.cmd)">[SKILL ${esc(b.name)} L${b.bob_min_tier}${b.bob_require_confirm ? ' Say-Go' : ''}]</span>`).join(' ');
    }
    if (egs.length > 0) {
      skHtml += '<br>' + egs.slice(0, 8).map(g => `<span style="color:#86efac">[${esc(g.key)} ${esc(g.bob_exposure)}=${esc(g.live_value)}]</span>`).join(' ');
    }
    document.getElementById('memSkillsBox').innerHTML = skHtml;

    const bt = mm.behavior_tree || {}, sp = mm.sprt || {}, gz = mm.goertzel || {}, zv = mm.zvd_shaper || {};
    let v6Html = `ROBDD: <b>${esc(mm.last_bdd_status || 'BDD_PROVEN_SAFE')}</b> (${mm.bdd_proofs_run || 0} proofs, ${mm.last_bdd_nodes || 0} nodes, ${Number(mm.last_bdd_us || 0).toFixed(1)} us) | ` +
                 `BT: <b>${bt.running ? 'RUNNING' : (bt.last_status || 'IDLE')}</b> (${esc(bt.tree_id || 'none')} cur=${bt.cursor || 0}/${bt.num_nodes || 0}, retries=${bt.retry_count || 0})<br>` +
                 `SPRT: peak LLR <b>${Number(sp.peak_llr || 0).toFixed(2)}</b> / ${Number(sp.upper_threshold || 6.90).toFixed(2)} (alerts=${sp.total_alerts || 0}) | ` +
                 `SSE4.2 Goertzel: 60Hz=${Number(gz.mag_60hz || 0).toFixed(3)}, 120Hz=${Number(gz.mag_120hz || 0).toFixed(3)}, pitch=${Number(gz.mag_pitch_hz || 0).toFixed(3)}, chatter=${Number(gz.mag_chatter_hz || 0).toFixed(3)}`;
    if (zv.valid) {
      v6Html += `<br>ZVD Shaper (${esc(zv.axis || 'BACKSTOP')}): f_d=${Number(zv.f_d_hz || 0).toFixed(2)}Hz, zeta=${Number(zv.zeta || 0).toFixed(3)}, Q16=[${zv.a1_q16},${zv.a2_q16},${zv.a3_q16}] (sum=${zv.q16_sum}), delays=[0,${zv.d1_ms},${zv.d2_ms}]ms`;
    }
    const v6El = document.getElementById('memV06Box');
    if (v6El) v6El.innerHTML = v6Html;

    const bl = mm.baselines || {}, bc = bl.cpu_temp || {}, bj = bl.ecat_jitter || {};
    let bh = `CPU: n=${bc.count || 0}, mean ${Number(bc.mean_c || 0).toFixed(1)} °C, slope ${Number(bc.slope_c_min || 0).toFixed(2)} °C/m | ` +
             `ECAT Jitter: mean ${Number(bj.mean_us || 0).toFixed(1)} us`;
    for (const cy of (bl.cylinders || [])) {
      bh += ` | CYL.${esc(cy.name)}: mean ${Math.round(cy.mean_ms || 0)}ms (last ${Math.round(cy.last_ms || 0)}ms) ${cy.drag_warn ? '<span class="q-fault">[DRAG]</span>' : ''}`;
    }
    document.getElementById('memBaseBox').innerHTML = bh;

    const wx = mm.weather || {};
    document.getElementById('memWxBox').textContent = wx.valid
      ? `Outdoor [${wx.source}/${wx.station_id}]: ${Number(wx.temp_f || 0).toFixed(1)} °F (${wx.condition}), wind ${Number(wx.wind_mph || 0).toFixed(1)} mph (gust ${Number(wx.wind_gust_mph || 0).toFixed(1)} mph), ${Number(wx.pressure_mb || 0).toFixed(1)} mb`
      : `Weather: station=${wx.configured_station || 'NONE'} (offline / zero-WAN default)`;

    let evHtml = '';
    for (const ev of (mm.recent_events || [])) {
      evHtml += `<tr><td style="color:var(--muted)">${esc(ev.recorded_utc)}</td><td><b>${esc(ev.category)}</b></td><td>${esc(ev.subject)}</td><td>${esc(ev.summary)}</td></tr>`;
    }
    document.getElementById('memEvTbody').innerHTML = evHtml || '<tr><td colspan="4" style="color:var(--muted)">0 episodic transitions recorded yet.</td></tr>';
  } catch (e) {}
}

async function submitNewRule() {
  const el = document.getElementById('ruleIn');
  const v = el.value.trim();
  if (!v) return;
  el.value = '';
  await askBob(v, true);
}

async function ruleCtrl(id, action) {
  await fetch('/api/rules', {method:'POST', headers:{'Content-Type':'application/json'}, body:JSON.stringify({action, id})});
  refreshExecutiveDeck();
}

async function goapAction(action) {
  const r = await fetch('/api/goap', {method:'POST', headers:{'Content-Type':'application/json'}, body:JSON.stringify({action})});
  const j = await r.json();
  appendBobMsg(j, true);
  refreshExecutiveDeck();
}

async function defineManeuverUi() {
  const el = document.getElementById('manDefIn');
  const v = el.value.trim();
  if (!v) return;
  el.value = '';
  await askBob(v, true);
}

async function maneuverAction(action, name) {
  const r = await fetch('/api/maneuvers', {method:'POST', headers:{'Content-Type':'application/json'}, body:JSON.stringify({action, name})});
  const j = await r.json();
  appendBobMsg(j, true);
  refreshExecutiveDeck();
}

async function bindCandidate(btn) {
  stopAudio();
  const payload = {
    term: btn.dataset.term,
    bind_kind: btn.dataset.kind,
    bind_target: btn.dataset.target,
    rerun_query: btn.dataset.rerun
  };
  const r = await fetch('/api/alias', {
    method: 'POST',
    headers: {'Content-Type': 'application/json'},
    body: JSON.stringify(payload)
  });
  const j = await r.json();
  appendBobMsg(j, true);
  loadCartridges();
  refreshTelemetry();
}

function submitInput() {
  const el = document.getElementById('cmdIn');
  const v = el.value.trim();
  if (!v) return;
  cmdHistory.unshift(v);
  if (cmdHistory.length > 50) cmdHistory.pop();
  histIdx = -1;
  el.value = '';
  askBob(v, true);
}

document.getElementById('cmdIn').addEventListener('keydown', e => {
  if (e.key === 'Enter') {
    submitInput();
  } else if (e.key === 'ArrowUp') {
    if (cmdHistory.length > 0 && histIdx + 1 < cmdHistory.length) {
      histIdx++;
      e.target.value = cmdHistory[histIdx];
      e.preventDefault();
    }
  } else if (e.key === 'ArrowDown') {
    if (histIdx > 0) {
      histIdx--;
      e.target.value = cmdHistory[histIdx];
    } else {
      histIdx = -1;
      e.target.value = '';
    }
  }
});

async function refreshTelemetry() {
  try {
    const [stR, dgR, gvR] = await Promise.all([
      fetch('/api/status'), fetch('/api/diagnose'), fetch('/api/gvl')
    ]);
    const st = await stR.json();
    const dg = await dgR.json();
    const gv = await gvR.json();

    if (st.preferred_voice && (st.preferred_voice === 'alan' || st.preferred_voice === 'ryan')) {
      activeVoice = st.preferred_voice;
      const vs = document.getElementById('voiceSel');
      if (vs.value !== activeVoice) vs.value = activeVoice;
    }

    const sp = document.getElementById('secPill');
    const cTier = st.clearance_tier || 'L0: LOCKED';
    const isLoc = !!st.caller_is_local;
    const isUnr = !!st.clearance_unrestricted;
    const ttlMin = Math.max(0, Math.ceil(Number(st.clearance_ttl_sec || 0) / 60));
    const scopeLbl = isUnr ? `${isLoc ? 'LOCAL' : 'LAN'} UNRESTRICTED` : `${isLoc ? 'LOCAL' : 'LAN'} TTL ${ttlMin}m`;
    if (st.order66_active) {
      sp.className = 'pill fault';
      sp.textContent = 'ORDER_66: LOCKED [L0]';
    } else if (cTier.startsWith('L2')) {
      sp.className = 'pill ok';
      sp.textContent = `CLEARANCE: L2 COMMAND [${scopeLbl}]`;
    } else if (cTier.startsWith('L1')) {
      sp.className = 'pill ok';
      sp.textContent = `CLEARANCE: L1 OPERATOR [${scopeLbl}]`;
    } else {
      sp.className = 'pill warn';
      sp.textContent = `CLEARANCE: L0 LOCKED [${isLoc ? 'LOCAL' : 'REMOTE'}]`;
    }

    const hc = dg.health_code || 0;
    const cls = hc >= 2 ? 'fault' : (hc === 1 ? 'warn' : 'ok');
    document.getElementById('hdrDot').className = 'dot ' + (cls === 'ok' ? '' : cls);
    const hp = document.getElementById('healthPill');
    hp.className = 'pill ' + cls;
    hp.textContent = `${dg.severity || 'OK'}: ${dg.root_cause_code || 'NOMINAL'}`;
    document.getElementById('rssPill').textContent = `RSS ${st.rss_mb.toFixed(1)} / 65 MB`;
    document.getElementById('asrPill').textContent = `ASR GEAR ${st.asr_gear} | ${st.vault_clips} CLIPS`;

    const banner = document.getElementById('rcBanner');
    if (hc > 0) {
      banner.className = cls;
      document.getElementById('rcTitle').textContent = `[${dg.severity}] ${dg.primary_rule_id} -> ${dg.root_cause_code}`;
      document.getElementById('rcDesc').textContent = dg.plain_english;
      document.getElementById('rcSupp').textContent = dg.suppressed_downstream_alarms
        ? `Suppressed downstream alarms: ${dg.suppressed_downstream_alarms}` : '';
    } else {
      banner.className = '';
    }

    const h = dg.host || {};
    const tC = Number(h.cpu_temp_c || 0);
    document.getElementById('hostDot').className = 'dot ' + (tC >= 80 ? 'warn' : '');
    document.getElementById('cTemp').textContent = `${tC.toFixed(1)} °C (${Number(h.cpu_temp_f || 32).toFixed(1)} °F)`;
    document.getElementById('cTempBar').style.width = Math.min(100, Math.max(5, tC)) + '%';
    document.getElementById('cRss').textContent = `${st.rss_mb.toFixed(1)} MB`;
    document.getElementById('cRssBar').style.width = Math.min(100, (st.rss_mb / 65.0) * 100) + '%';
    document.getElementById('cRam').textContent = `${h.mem_used_mb || 0} / ${h.mem_total_mb || 0} MB`;
    document.getElementById('cUp').textContent = `${fmtUp(h.uptime_sec)} | L1 ${Number(h.load_1m || 0).toFixed(2)}`;

    const n = dg.nic || {};
    document.getElementById('nicTitle').textContent = `Fieldbus NIC (${n.iface || 'enp8s0'})`;
    document.getElementById('nicDot').className = 'dot ' + (n.carrier === 1 ? '' : 'fault');
    document.getElementById('nLink').textContent = `${n.carrier === 1 ? 'UP' : 'DOWN'} (${n.speed_mbps || 0} Mbps)`;
    document.getElementById('nSessDrops').textContent = `${n.carrier_down_delta || 0} carrier / ${n.tx_dropped_delta || 0} TX (session)`;
    document.getElementById('nBootDowns').textContent = `${n.carrier_down_count || 0} down / ${n.tx_dropped || 0} tx (boot)`;
    document.getElementById('nCrc').textContent = `${n.rx_crc_delta || 0} session (${n.rx_crc_errors || 0} boot CRC)`;
    document.getElementById('nLan').textContent = n.lan_ipv4 ? `${n.lan_iface}: ${n.lan_ipv4}` : 'local';

    const ec = dg.ethercat || {}, dr = dg.drive || {};
    document.getElementById('ecatDot').className = 'dot ' + (ec.bus_up ? '' : 'warn');
    document.getElementById('eBus').textContent = `${ec.bus_up ? 'OP' : 'OFFLINE'} | WKC ${ec.wkc_actual}/${ec.wkc_expected}`;
    document.getElementById('eSw').textContent = `${dr.statusword_hex} (${dr.statusword_quality})`;
    document.getElementById('ePos').textContent = `${dr.pos_mixed_64 || '0"'} (${Math.round(dr.actual_pos_pulses || 0)}p)`;
    document.getElementById('eFlags').textContent = `Homed:${dr.axis_is_homed ? 'Y' : 'N'} | Lease:${dr.manual_lease ? 'HELD' : 'FREE'}`;
    document.getElementById('eFault').textContent = `Supv:${dr.axis_fault_code || 0} | 603F:${dr.error_code_hex || '0x0000'}`;

    gvlCache = gv.tags || [];
    renderGvlTable();
    if (Number(st.deck_seq || 0) > lastSeenDeckSeq && st.deck_open) {
      openDeckView(true);
    } else if (deckViewActive) {
      refreshCommandDeck();
    }
    document.getElementById('rawJsonOut').textContent = JSON.stringify({status: st, diagnose: dg}, null, 2);
  } catch (e) {}
}

function renderGvlTable() {
  const q = document.getElementById('gvlSearch').value.trim().toLowerCase();
  const fam = document.getElementById('gvlFam').value.toLowerCase();
  const tbody = document.getElementById('gvlTbody');
  let html = '';
  for (const t of gvlCache) {
    if (fam && !t.family.toLowerCase().startsWith(fam) && !t.tag.toLowerCase().startsWith(fam + '.')) continue;
    if (q && !t.tag.toLowerCase().includes(q) && !String(t.value).toLowerCase().includes(q)) continue;
    const qCls = t.quality === 'GOOD' ? 'q-good' : (t.quality === 'STALE' ? 'q-stale' : 'q-fault');
    html += `<tr class="clickable" data-tag="${esc(t.tag)}" onclick="askBob('what is ' + this.dataset.tag)">` +
            `<td>${esc(t.tag)}</td><td>${esc(t.type)}</td><td class="${qCls}">${esc(t.quality)}</td><td>${esc(t.value)}</td></tr>`;
  }
  tbody.innerHTML = html || '<tr><td colspan="4" style="color:var(--muted)">No matching GVL tags.</td></tr>';
}

async function loadCartridges() {
  try {
    const r = await fetch('/api/cartridges');
    cartCache = await r.json();
    renderDriveRef();
    renderAliases();
  } catch (e) {}
}

function renderDriveRef() {
  if (!cartCache) return;
  const drv = document.getElementById('drvSelect').value;
  const sec = document.getElementById('drvSec').value;
  const q = document.getElementById('drvSearch').value.trim().toLowerCase();
  const thead = document.getElementById('drvThead');
  const tbody = document.getElementById('drvTbody');
  let h = '', b = '';

  if (sec === 'regs') {
    h = '<tr><th>Drive</th><th>Index</th><th>Name / Type</th><th>Notes</th></tr>';
    for (const r of (cartCache.drive_registers || [])) {
      if (drv && r.drive_id !== drv) continue;
      const blob = `${r.index_hex} ${r.name} ${r.notes}`.toLowerCase();
      if (q && !blob.includes(q)) continue;
      b += `<tr class="clickable" data-idx="${esc(r.index_hex)}" data-drv="${esc(r.drive_id)}" onclick="askBob('what is SDO ' + this.dataset.idx + ' on ' + this.dataset.drv)">` +
           `<td>${esc(r.drive_id.replace('RTELLIGENT_','').replace('BALDOR_',''))}</td>` +
           `<td style="color:var(--accent);font-weight:700">${esc(r.index_hex)}:${esc(r.subindex_hex)}</td>` +
           `<td><b>${esc(r.name)}</b><br><span style="color:var(--muted)">${esc(r.data_type)} | def ${esc(r.default_val)} ${esc(r.units)}</span></td>` +
           `<td>${esc(r.notes)}</td></tr>`;
    }
  } else if (sec === 'faults') {
    h = '<tr><th>Drive / Domain</th><th>Code</th><th>Fault</th><th>Cause &amp; Fix</th></tr>';
    for (const f of (cartCache.drive_fault_codes || [])) {
      if (drv && f.drive_id !== drv) continue;
      const blob = `${f.code_hex} ${f.domain} ${f.short_name} ${f.physical_cause} ${f.fix_steps}`.toLowerCase();
      if (q && !blob.includes(q)) continue;
      b += `<tr class="clickable" data-code="${esc(f.code_hex)}" onclick="askBob('explain error ' + this.dataset.code)">` +
           `<td>${esc(f.domain)}</td><td style="color:#f87171;font-weight:700">${esc(f.code_hex)}</td>` +
           `<td><b>${esc(f.short_name)}</b></td><td>${esc(f.physical_cause)}<br><span style="color:#86efac">Fix: ${esc(f.fix_steps)}</span></td></tr>`;
    }
  } else if (sec === 'wiring') {
    h = '<tr><th>Drive</th><th>Subsystem / Connector</th><th>Pinout &amp; Shielding</th></tr>';
    for (const w of (cartCache.drive_wiring || [])) {
      if (drv && w.drive_id !== drv) continue;
      const blob = `${w.subsystem} ${w.connector} ${w.pinout_summary} ${w.shield_notes}`.toLowerCase();
      if (q && !blob.includes(q)) continue;
      b += `<tr><td>${esc(w.drive_id)}</td><td><b>${esc(w.subsystem)}</b><br><span style="color:var(--accent)">${esc(w.connector)}</span></td>` +
           `<td>${esc(w.pinout_summary)}<br><span style="color:#fde68a">${esc(w.shield_notes)}</span></td></tr>`;
    }
  } else if (sec === 'nuggets') {
    h = '<tr><th>ID / Source</th><th>Triggers</th><th>Spoken Nominal / Fault-Aware</th></tr>';
    for (const n of (cartCache.persona_nuggets || [])) {
      const blob = `${n.source_tag} ${n.trigger_patterns} ${n.spoken_nominal}`.toLowerCase();
      if (q && !blob.includes(q)) continue;
      const firstTrig = String(n.trigger_patterns || '').split('|')[0];
      b += `<tr class="clickable" data-trig="${esc(firstTrig)}" onclick="askBob(this.dataset.trig)">` +
           `<td><b>#${n.id}</b> ${esc(n.source_tag)}</td><td style="color:var(--accent)">${esc(n.trigger_patterns)}</td>` +
           `<td>"${esc(n.spoken_nominal)}" ${n.append_fault_tail ? '<span class="q-good">[FAULT-AWARE]</span>' : ''}</td></tr>`;
    }
  } else {
    h = '<tr><th>Drive</th><th>Step</th><th>Instruction &amp; Verification</th></tr>';
    for (const c of (cartCache.commissioning_checklists || [])) {
      if (drv && c.drive_id !== drv) continue;
      const blob = `${c.phase} ${c.instruction} ${c.verify}`.toLowerCase();
      if (q && !blob.includes(q)) continue;
      b += `<tr><td>${esc(c.drive_id)}</td><td><b>#${c.step_num} ${esc(c.phase)}</b></td>` +
           `<td>${esc(c.instruction)}<br><span style="color:var(--accent)">Verify: ${esc(c.verify)}</span></td></tr>`;
    }
  }
  thead.innerHTML = h;
  tbody.innerHTML = b || '<tr><td colspan="4" style="color:var(--muted)">No matching entries.</td></tr>';
}

function renderAliases() {
  if (!cartCache) return;
  const tbody = document.getElementById('aliasTbody');
  let b = '';
  for (const a of (cartCache.learned_aliases || [])) {
    b += `<tr><td><b>${esc(a.term)}</b></td><td>${esc(a.kind)}</td><td style="color:var(--accent)">${esc(a.target)}</td></tr>`;
  }
  tbody.innerHTML = b || '<tr><td colspan="3" style="color:var(--muted)">No aliases recorded yet.</td></tr>';
}

async function submitCalibrate() {
  const payload = {
    target: document.getElementById('calTgt').value,
    pulse_a: Number(document.getElementById('calPa').value),
    tape_a: document.getElementById('calTa').value,
    pulse_b: Number(document.getElementById('calPb').value),
    tape_b: document.getElementById('calTb').value,
    confirm: document.getElementById('calConfirm').value === 'true'
  };
  const r = await fetch('/api/calibrate', {method:'POST', headers:{'Content-Type':'application/json'}, body:JSON.stringify(payload)});
  const j = await r.json();
  document.getElementById('calOut').textContent = j.ok
    ? `${j.ppi_num}/${j.ppi_den} ppi (${j.ppi_decimal.toFixed(2)}), offset ${j.zero_offset_pulses}p ${j.persisted ? '[SAVED]' : '[PREVIEW]'}`
    : ('Error: ' + j.error);
  if (j.persisted) loadCartridges();
}

async function submitManualAlias() {
  const term = document.getElementById('aliasTerm').value.trim();
  const raw = document.getElementById('aliasTarget').value;
  if (!term) return;
  const [kind, target] = raw.split(':');
  const r = await fetch('/api/alias', {
    method:'POST', headers:{'Content-Type':'application/json'},
    body: JSON.stringify({term, bind_kind: kind, bind_target: target})
  });
  const j = await r.json();
  document.getElementById('aliasTerm').value = '';
  appendBobMsg(j, true);
  loadCartridges();
}

window.addEventListener('hashchange', () => {
  if (window.location.hash === '#deck') openDeckView(false);
});
if (window.location.hash === '#deck') {
  openDeckView(false);
}
loadCartridges();
refreshTelemetry();
refreshCommandDeck();
refreshExecutiveDeck();
pollProactiveEvents();
setInterval(refreshTelemetry, 2000);
setInterval(() => { if (deckViewActive) refreshCommandDeck(); }, 1000);
setInterval(refreshExecutiveDeck, 2500);
setInterval(pollProactiveEvents, 1000);
askBob('give me a full sitrep', false);
</script>
</body>
</html>
HTML";
    }
}
