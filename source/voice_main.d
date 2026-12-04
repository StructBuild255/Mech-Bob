module voice_main;

// ============================================================================
// /usr/bin/mech-bob-voice — User-Session PipeWire Siri Voice Engine (v0.7.4)
// Runs inside the logged-in desktop user's session (PipeWire / Bluetooth HFP),
// providing:
//   - Live 16 kHz mono S16_LE PipeWire capture & input policy hot-swap
//   - OS Mic Volume/Mute telemetry + 1-tap 85% unmute/boost guard
//   - @nogc Siri Wake Chime (520->780 Hz), Thinking Tick & Error Double-Tone
//   - Piper Neural TTS user-session playback + 220 ms reverb self-deafening
//   - Dual STT: automatic local Whisper (:8178 / :12088) + dynamic PocketSphinx
// ============================================================================

import core.atomic : atomicLoad, atomicStore, MemoryOrder;
import core.stdc.errno : errno;
import core.stdc.math : sinf;
import core.stdc.signal : signal, SIGINT, SIGTERM, SIG_IGN;
import core.sys.posix.signal : SIGHUP;
import core.stdc.stdio : printf, fprintf, stderr, fflush, stdout, fread;
import core.stdc.stdlib : exit;
import core.stdc.string : memset, memcpy;
import core.sync.mutex : Mutex;
import core.sys.posix.fcntl : open, O_RDWR;
import core.sys.posix.sys.socket : socket, bind, listen, AF_UNIX, SOCK_STREAM, sockaddr, socklen_t;
import core.sys.posix.sys.stat : chmod;
import core.sys.posix.sys.un : sockaddr_un;
import core.sys.posix.unistd : close, unlink, getuid, fork, setsid, dup2;
import core.thread : Thread;
import core.time : dur, MonoTime;

import std.conv : to;
import std.file : exists, write, remove;
import std.format : format;
import std.json;
import std.process : environment, pipeProcess, ProcessPipes, Redirect, execute, spawnProcess, wait, kill, tryWait;
import std.socket : TcpSocket, InternetAddress, SocketOptionLevel, SocketOption;
import std.string : strip, splitLines, split, indexOf, startsWith, toLower, toUpper, toStringz;

import bob.abi : monoMs, cstrSlice, eqIgnoreCase;
import bob.audio_edge : BobSpeechEngine, BOB_GEAR_0_WAKE_HALT, BOB_GEAR_1_SHOP_JSGF;
import bob.config : BobConfig, loadBobConfig;
import bob.phrase_vault : buildWav48kMonoHeader;
import bob.voice_siri;

enum string BOB_VOICE_VERSION = "0.7.4";

private shared bool g_voiceRunning = true;

private extern(C) void onVoiceSignal(int) nothrow @nogc {
    atomicStore!(MemoryOrder.rel)(g_voiceRunning, false);
}

private string resolveVoiceLockSocketPath() {
    string xdg = environment.get("XDG_RUNTIME_DIR", "").strip();
    if (xdg.length > 0 && xdg.length < 80) {
        return xdg ~ "/mech-bob-voice.sock";
    }
    return format("/tmp/mech-bob-voice-%u.sock", cast(uint)getuid());
}

private int acquireSingleInstanceVoiceSocket(string sockPath) nothrow {
    if (sockPath.length == 0 || sockPath.length >= 104) return -1;
    int probeFd = socket(AF_UNIX, SOCK_STREAM, 0);
    if (probeFd < 0) return -1;

    sockaddr_un addr;
    memset(&addr, 0, addr.sizeof);
    addr.sun_family = AF_UNIX;
    char[108] zPath = 0;
    for (size_t i = 0; i < sockPath.length && i + 1 < addr.sun_path.length; ++i) {
        addr.sun_path[i] = sockPath[i];
        zPath[i]         = sockPath[i];
    }

    // Check if an active instance is already listening
    import core.sys.posix.sys.socket : connect;
    if (connect(probeFd, cast(const(sockaddr)*)&addr, cast(socklen_t)addr.sizeof) == 0) {
        close(probeFd);
        return -2; // Already running!
    }
    close(probeFd);
    unlink(zPath.ptr);

    int fd = socket(AF_UNIX, SOCK_STREAM, 0);
    if (fd < 0) return -1;
    if (bind(fd, cast(const(sockaddr)*)&addr, cast(socklen_t)addr.sizeof) != 0) {
        close(fd);
        return -1;
    }
    chmod(zPath.ptr, 0x180 /* 0600 */);
    if (listen(fd, 4) != 0) {
        close(fd);
        unlink(zPath.ptr);
        return -1;
    }
    return fd;
}

private void daemonizeIntoUserSession() {
    auto pid = fork();
    if (pid < 0) return;
    if (pid > 0) exit(0); // Parent exits immediately
    setsid();
    signal(SIGHUP, SIG_IGN);
    int devNull = open("/dev/null", O_RDWR);
    if (devNull >= 0) {
        dup2(devNull, 0);
        dup2(devNull, 1);
        dup2(devNull, 2);
        if (devNull > 2) close(devNull);
    }
}

// ----------------------------------------------------------------------------
// Headless `--selftest` for `mech-bob-voice`
// ----------------------------------------------------------------------------
private int runVoiceSelfTest() {
    int passed = 0;
    int failed = 0;
    void check(bool cond, string label) {
        if (cond) {
            passed++;
        } else {
            failed++;
            fprintf(stderr, "[FAIL] %.*s\n", cast(int)label.length, label.ptr);
        }
    }

    // 1. @nogc Earcon synthesizers (Wake Chime 90ms, Thinking Tick 35ms, Error Double-Low 150ms)
    bool earconsOk = (function bool() @nogc nothrow {
        short[2400] buf = 0;
        size_t nWake = synthesizeWakeChime16kNogc(buf[]);
        float rWake = 0.0f;
        float dbWake = computePcmRmsDbfsNogc(buf[0 .. nWake], rWake);

        size_t nTick = synthesizeThinkingTick16kNogc(buf[]);
        float rTick = 0.0f;
        float dbTick = computePcmRmsDbfsNogc(buf[0 .. nTick], rTick);

        size_t nErr = synthesizeErrorDoubleTone16kNogc(buf[]);
        float rErr = 0.0f;
        float dbErr = computePcmRmsDbfsNogc(buf[0 .. nErr], rErr);

        return nWake == 1440 && dbWake > -30.0f &&
               nTick == 560  && dbTick > -35.0f &&
               nErr  == 2400 && dbErr  > -32.0f;
    })();
    check(earconsOk, "1. @nogc Siri earcon chimes (520->780Hz wake, 660Hz tick, 320Hz error) synthesize cleanly");

    // 2. @nogc VAD pre-roll, endpointing & +220ms reverb self-deafen guard
    VoiceVadSegmenter vad;
    vad.initStorage();
    bool vadOk = (function bool(ref VoiceVadSegmenter v) @nogc nothrow {
        short[320] silence = 0;
        short[320] tone    = 0;
        for (size_t i = 0; i < 320; ++i) {
            tone[i] = cast(short)(8000.0f * sinf(2.0f * kSiriPi * 440.0f * cast(float)i / 16_000.0f));
        }
        size_t ready = 0;
        // Feed 100ms ambient pre-roll
        for (ulong t = 0; t < 100; t += 20) v.feedFrame16kNogc(silence[], 1_000 + t, false, 650, ready);
        // Feed 300ms speech
        for (ulong t = 0; t < 300; t += 20) v.feedFrame16kNogc(tone[], 1_100 + t, false, 650, ready);
        bool activeDb = (v.lastRmsDbfs > -25.0f);
        // Feed 700ms trailing silence -> must emit utterance > 300ms (includes pre-roll!)
        bool fired = false;
        for (ulong t = 0; t <= 700; t += 20) {
            if (v.feedFrame16kNogc(silence[], 1_400 + t, false, 650, ready)) {
                fired = true;
                break;
            }
        }
        // Verify self-deafening blocks speech during playback + 220ms reverb tail
        v.deafenForPlayback(3_000, 500); // deafened until 3_720
        size_t deafReady = 0;
        bool ignoredDuringDeafen = !v.feedFrame16kNogc(tone[], 3_650, false, 650, deafReady) && !v.inSpeech;
        return activeDb && fired && ready >= 4800 && ignoredDuringDeafen;
    })(vad);
    check(vadOk, "2. @nogc VAD pre-roll segmenter & +220ms post-TTS reverb self-deafen verified");

    // 3. @nogc Siri State Machine: Pattern A (Two-Beat), Pattern B (Single-Breath + Say-Go), Pattern C (PTT Latch)
    bool smOk = (function bool() @nogc nothrow {
        SiriVoiceStateMachine sm;
        // Pattern A: "Hey Bob" -> WOKE_ONLY + WAKE_CHIME + 8.0s AWAKE_LISTENING
        auto dWake = sm.onUtteranceNogc("Hey Bob", 10_000);
        if (dWake.disposition != SiriTurnDisposition.WOKE_ONLY ||
            dWake.earcon != EarconKind.WAKE_CHIME ||
            sm.state != VoiceListenState.AWAKE_LISTENING ||
            sm.remainingWindowMs(11_000) != 7_000) return false;

        // Beat 2 without repeating wake word -> DISPATCH_COMMAND
        auto dCmd = sm.onUtteranceNogc("Open YouTube on workstation-sim", 11_500);
        if (dCmd.disposition != SiriTurnDisposition.DISPATCH_COMMAND ||
            dCmd.earcon != EarconKind.THINKING_TICK ||
            dCmd.commandSlice() != "Open YouTube on workstation-sim") return false;
        sm.onCommandCompleteNogc(true, "IDLE", 12_000);
        if (sm.state != VoiceListenState.STANDBY_WAKE) return false;

        // Pattern B: Single-breath + EXPECT_CONFIRM opens 8.0s follow-up window for "Go"!
        auto dSingle = sm.onUtteranceNogc("Hey Bob, move backstop to 12 inches", 20_000);
        if (dSingle.disposition != SiriTurnDisposition.DISPATCH_COMMAND ||
            dSingle.commandSlice() != "move backstop to 12 inches") return false;
        sm.onCommandCompleteNogc(true, "EXPECT_CONFIRM", 21_000);
        if (sm.state != VoiceListenState.AWAKE_LISTENING) return false;
        auto dGo = sm.onUtteranceNogc("Go", 22_000);
        if (dGo.disposition != SiriTurnDisposition.DISPATCH_COMMAND || dGo.commandSlice() != "Go") return false;
        sm.onCommandCompleteNogc(true, "IDLE", 22_500);

        // Pattern C: Touchscreen 1-tap PTT latch (8.0s) + 2nd tap cancel
        auto ch = sm.togglePttTapNogc(30_000);
        if (ch != EarconKind.WAKE_CHIME || sm.state != VoiceListenState.PTT_LISTENING) return false;
        auto ch2 = sm.togglePttTapNogc(31_000);
        if (ch2 != EarconKind.NONE || sm.state != VoiceListenState.STANDBY_WAKE) return false;
        return true;
    })();
    check(smOk, "3. @nogc Siri state machine (Pattern A 2-beat wake, Pattern B Say-Go follow-up, Pattern C PTT latch) verified");

    // 4. Dynamic PocketSphinx station-alias registration & JSGF compilation
    auto speech = new BobSpeechEngine(null);
    scope (exit) speech.shutdown();
    bool okReg = speech.isReady() &&
                 speech.ensureWordRegistered("sawcell") &&
                 speech.ensureWordRegistered("workstation") &&
                 speech.setGearJsgfString(BOB_GEAR_0_WAKE_HALT,
                     "#JSGF V1.0;\ngrammar g0;\npublic <w> = hey bob | stop | execute order sixty six;\n") &&
                 speech.setGearJsgfString(BOB_GEAR_1_SHOP_JSGF,
                     "#JSGF V1.0;\ngrammar g1;\npublic <c> = [hey bob] open youtube on (sawcell | workstation);\n");
    check(okReg, "4. PocketSphinx dynamic station-alias phoneme registration & JSGF compilation verified");

    printf("[%s] mech-bob-voice --selftest: %d/%d checks passed\n",
           failed == 0 ? "PASS".ptr : "FAIL".ptr, passed, passed + failed);
    return failed == 0 ? 0 : 1;
}

// ----------------------------------------------------------------------------
// User-Session PipeWire Voice Engine Runtime
// ----------------------------------------------------------------------------
final class UserVoiceDaemon {
    private string                _bobHost = "127.0.0.1";
    private ushort                _bobPort = 12002;
    private Mutex                 _mtx;
    private BobSpeechEngine       _psEngine;
    private VoiceVadSegmenter     _vad;
    private SiriVoiceStateMachine _siri;

    private string                _whisperUrl = "";
    private bool                  _whisperOnline = false;
    private ulong                 _lastWhisperProbeMs = 0;
    private string                _whisperPrompt = "Mech-Bob, Order 66, YouTube, Command Deck.";
    private ulong                 _syncedManifestSeq = 0;

    private bool                  _micMuted = false;
    private bool                  _ttsMuted = false;
    private string                _micSourcePolicy = "auto";
    private string                _activeCapturePolicy = "";
    private string                _captureBackend = "pipewire";
    private string                _captureDevice = "default";
    private int                   _osMicPercent = 100;
    private bool                  _osMicMuted = false;
    private string                _lastHeard = "";

    private ulong                 _handledPttLatchSeq = 0;
    private ulong                 _handledBoostSeq = 0;
    private ulong                 _handledTtsSeq = 0;
    private bool                  _seededSeqs = false;
    private shared bool           _restartCaptureFlag = false;

    this(ushort bobPort, string whisperCfgUrl) {
        _bobPort = bobPort > 0 ? bobPort : 12002;
        _mtx     = new Mutex();
        _vad.initStorage();
        _psEngine = new BobSpeechEngine(null);
        if (_psEngine.isReady()) {
            _psEngine.setGearJsgfString(
                BOB_GEAR_0_WAKE_HALT,
                "#JSGF V1.0;\ngrammar bob_gear0;\npublic <w> = hey bob | bob | ok bob | okay bob | yo bob | bob stop | bob halt | stop | halt | order sixty six | execute order sixty six;\n"
            );
            _psEngine.switchGear(BOB_GEAR_0_WAKE_HALT);
        }
        if (whisperCfgUrl.length > 0 && whisperCfgUrl.toLower() != "none") {
            _whisperUrl = whisperCfgUrl;
        }
    }

    ~this() {
        if (_psEngine !is null) _psEngine.shutdown();
    }

    private bool httpBob(string method, string path, string jsonBody, out string respOut, uint timeoutMs = 600) {
        respOut = "";
        try {
            scope sock = new TcpSocket();
            sock.setOption(SocketOptionLevel.SOCKET, SocketOption.RCVTIMEO, dur!"msecs"(timeoutMs));
            sock.setOption(SocketOptionLevel.SOCKET, SocketOption.SNDTIMEO, dur!"msecs"(timeoutMs));
            sock.connect(new InternetAddress(_bobHost, _bobPort));
            scope (exit) sock.close();

            string req = (method == "POST")
                ? format("POST %s HTTP/1.1\r\nHost: %s:%u\r\nContent-Type: application/json\r\nContent-Length: %u\r\nConnection: close\r\n\r\n%s",
                         path, _bobHost, cast(uint)_bobPort, jsonBody.length, jsonBody)
                : format("GET %s HTTP/1.1\r\nHost: %s:%u\r\nConnection: close\r\n\r\n",
                         path, _bobHost, cast(uint)_bobPort);
            sock.send(cast(const(void)[])req);

            char[8192] buf;
            string raw;
            while (raw.length < 262_144) {
                ptrdiff_t n = sock.receive(buf[]);
                if (n <= 0) break;
                raw ~= buf[0 .. cast(size_t)n];
            }
            ptrdiff_t hdrEnd = raw.indexOf("\r\n\r\n");
            if (hdrEnd < 0) return false;
            respOut = raw[cast(size_t)(hdrEnd + 4) .. $];
            return respOut.length > 0;
        } catch (Throwable) {
            return false;
        }
    }

    private bool httpBobBinary(string path, out ubyte[] bytesOut, uint timeoutMs = 2000) {
        bytesOut = null;
        try {
            scope sock = new TcpSocket();
            sock.setOption(SocketOptionLevel.SOCKET, SocketOption.RCVTIMEO, dur!"msecs"(timeoutMs));
            sock.setOption(SocketOptionLevel.SOCKET, SocketOption.SNDTIMEO, dur!"msecs"(timeoutMs));
            sock.connect(new InternetAddress(_bobHost, _bobPort));
            scope (exit) sock.close();

            string req = format("GET %s HTTP/1.1\r\nHost: %s:%u\r\nConnection: close\r\n\r\n",
                                path, _bobHost, cast(uint)_bobPort);
            sock.send(cast(const(void)[])req);

            ubyte[8192] buf;
            ubyte[] raw;
            while (raw.length < 4 * 1024 * 1024) {
                ptrdiff_t n = sock.receive(buf[]);
                if (n <= 0) break;
                raw ~= buf[0 .. cast(size_t)n];
            }
            for (size_t i = 0; i + 4 <= raw.length; ++i) {
                if (raw[i] == '\r' && raw[i + 1] == '\n' && raw[i + 2] == '\r' && raw[i + 3] == '\n') {
                    bytesOut = raw[i + 4 .. $];
                    return bytesOut.length > 44;
                }
            }
            return false;
        } catch (Throwable) {
            return false;
        }
    }

    // ------------------------------------------------------------------------
    // OS PipeWire / PulseAudio Mic Volume, Source Selection & Audio Playback
    // ------------------------------------------------------------------------
    private void pollOsMicVolume() {
        try {
            if (exists("/usr/bin/wpctl")) {
                auto r = execute(["/usr/bin/wpctl", "get-volume", "@DEFAULT_AUDIO_SOURCE@"]);
                if (r.status == 0 && r.output.length > 0) {
                    string outStr = r.output.strip();
                    bool muted = (outStr.indexOf("[MUTED]") >= 0);
                    int pct = 100;
                    ptrdiff_t col = outStr.indexOf(':');
                    if (col >= 0) {
                        string tail = outStr[cast(size_t)(col + 1) .. $].strip();
                        auto parts = tail.split();
                        if (parts.length > 0) {
                            try { pct = cast(int)(parts[0].to!double * 100.0 + 0.5); } catch (Throwable) {}
                        }
                    }
                    synchronized (_mtx) {
                        _osMicMuted   = muted;
                        _osMicPercent = pct;
                    }
                    return;
                }
            }
            if (exists("/usr/bin/pactl")) {
                auto m = execute(["/usr/bin/pactl", "get-source-mute", "@DEFAULT_SOURCE@"]);
                auto v = execute(["/usr/bin/pactl", "get-source-volume", "@DEFAULT_SOURCE@"]);
                bool muted = (m.status == 0 && m.output.toLower().indexOf("yes") >= 0);
                int pct = 100;
                ptrdiff_t pIdx = v.output.indexOf('%');
                if (v.status == 0 && pIdx > 0) {
                    size_t s = cast(size_t)pIdx;
                    while (s > 0 && v.output[s - 1] >= '0' && v.output[s - 1] <= '9') --s;
                    if (s < cast(size_t)pIdx) {
                        try { pct = v.output[s .. cast(size_t)pIdx].to!int; } catch (Throwable) {}
                    }
                }
                synchronized (_mtx) {
                    _osMicMuted   = muted;
                    _osMicPercent = pct;
                }
            }
        } catch (Throwable) {}
    }

    private void executeUnmuteAndBoostOsMic() {
        try {
            if (exists("/usr/bin/wpctl")) {
                execute(["/usr/bin/wpctl", "set-mute", "@DEFAULT_AUDIO_SOURCE@", "0"]);
                execute(["/usr/bin/wpctl", "set-volume", "@DEFAULT_AUDIO_SOURCE@", "0.85"]);
            } else if (exists("/usr/bin/pactl")) {
                execute(["/usr/bin/pactl", "set-source-mute", "@DEFAULT_SOURCE@", "0"]);
                execute(["/usr/bin/pactl", "set-source-volume", "@DEFAULT_SOURCE@", "85%"]);
            }
            synchronized (_mtx) {
                _micMuted     = false;
                _osMicMuted   = false;
                _osMicPercent = 85;
            }
        } catch (Throwable) {}
    }

    private string[] buildCaptureCommand(string policy, out string backendOut, out string deviceOut) {
        backendOut = "pipewire";
        deviceOut  = "default (@DEFAULT_SOURCE@)";
        string targetNode = "";

        if (policy == "bluetooth" && exists("/usr/bin/pactl")) {
            try {
                // Switch Bluetooth card to HFP/HSP profile if currently on A2DP without mic
                auto cards = execute(["/usr/bin/pactl", "list", "short", "cards"]);
                if (cards.status == 0) {
                    foreach (ln; cards.output.splitLines()) {
                        auto cols = ln.split();
                        if (cols.length >= 2 && cols[1].startsWith("bluez_card.")) {
                            execute(["/usr/bin/pactl", "set-card-profile", cols[1], "headset-head-unit"]);
                        }
                    }
                }
                auto srcs = execute(["/usr/bin/pactl", "list", "short", "sources"]);
                if (srcs.status == 0) {
                    foreach (ln; srcs.output.splitLines()) {
                        auto cols = ln.split();
                        if (cols.length >= 2 && cols[1].startsWith("bluez_input.") && cols[1].indexOf(".monitor") < 0) {
                            targetNode = cols[1];
                            deviceOut  = cols[1];
                            break;
                        }
                    }
                }
            } catch (Throwable) {}
        } else if (policy == "internal" && exists("/usr/bin/pactl")) {
            try {
                auto srcs = execute(["/usr/bin/pactl", "list", "short", "sources"]);
                if (srcs.status == 0) {
                    foreach (ln; srcs.output.splitLines()) {
                        auto cols = ln.split();
                        if (cols.length >= 2 && cols[1].startsWith("alsa_input.") &&
                            cols[1].indexOf("bluez") < 0 && cols[1].indexOf(".monitor") < 0) {
                            targetNode = cols[1];
                            deviceOut  = cols[1];
                            break;
                        }
                    }
                }
            } catch (Throwable) {}
        }

        if (exists("/usr/bin/pw-cat")) {
            backendOut = "pipewire";
            string[] cmd = ["/usr/bin/pw-cat", "--record", "--rate", "16000", "--channels", "1", "--format", "s16"];
            if (targetNode.length > 0) cmd ~= ["--target", targetNode];
            cmd ~= "-";
            return cmd;
        }
        if (exists("/usr/bin/parec")) {
            backendOut = "pulse";
            string[] cmd = ["/usr/bin/parec", "--rate=16000", "--channels=1", "--format=s16le", "--latency-msec=20"];
            if (targetNode.length > 0) cmd ~= ["-d", targetNode];
            return cmd;
        }
        backendOut = "alsa";
        deviceOut  = "alsa:default";
        return ["/usr/bin/arecord", "-q", "-f", "S16_LE", "-r", "16000", "-c", "1", "-t", "raw"];
    }

    private void playWavBytesInSession(const(ubyte)[] wavBytes, ulong estDurationMs) {
        if (wavBytes.length <= 44) return;
        ulong nowMsVal = monoMs();
        synchronized (_mtx) {
            _vad.deafenForPlayback(nowMsVal, estDurationMs);
        }
        try {
            string xdg = environment.get("XDG_RUNTIME_DIR", "/tmp").strip();
            if (xdg.length == 0) xdg = "/tmp";
            string tmpWav = format("%s/mech-bob-voice-out-%u.wav", xdg, cast(uint)getuid());
            write(tmpWav, wavBytes);
            string player = exists("/usr/bin/pw-cat") ? "/usr/bin/pw-cat"
                          : (exists("/usr/bin/paplay") ? "/usr/bin/paplay" : "/usr/bin/aplay");
            string[] args = (player == "/usr/bin/pw-cat") ? [player, "--playback", tmpWav] : [player, tmpWav];
            auto pid = spawnProcess(args);
            wait(pid);
            try { remove(tmpWav); } catch (Throwable) {}
        } catch (Throwable) {}
        synchronized (_mtx) {
            _vad.deafenForPlayback(monoMs(), 40); // Guarantee clean +220 ms reverb tail post-exit!
        }
    }

    private void playEarcon(EarconKind kind) {
        if (kind == EarconKind.NONE) return;
        bool mutedTts = false;
        synchronized (_mtx) { mutedTts = _ttsMuted; }
        if (mutedTts) return;

        short[2400] pcm = 0;
        size_t nSamps = synthesizeEarcon16kNogc(kind, pcm[]);
        if (nSamps == 0) return;

        ubyte[44] hdr;
        buildWav48kMonoHeader(hdr, nSamps, 16_000);
        ubyte[] wav = new ubyte[](44 + nSamps * short.sizeof);
        memcpy(wav.ptr, hdr.ptr, 44);
        memcpy(wav.ptr + 44, pcm.ptr, nSamps * short.sizeof);

        ulong durMs = (nSamps * 1000UL) / 16_000UL + 25UL;
        auto worker = new Thread({
            playWavBytesInSession(wav, durMs);
        }, 256 * 1024);
        worker.isDaemon = true;
        worker.start();
    }

    private void playBobTtsUrlAsync(string audioUrlPath) {
        bool mutedTts = false;
        synchronized (_mtx) { mutedTts = _ttsMuted; }
        if (mutedTts || audioUrlPath.length == 0) return;

        auto worker = new Thread({
            ubyte[] wav;
            if (!httpBobBinary(audioUrlPath, wav, 2500)) return;
            uint sampleRate = 48_000;
            if (wav.length >= 28) {
                sampleRate = cast(uint)wav[24] | (cast(uint)wav[25] << 8) |
                             (cast(uint)wav[26] << 16) | (cast(uint)wav[27] << 24);
                if (sampleRate < 8_000 || sampleRate > 96_000) sampleRate = 48_000;
            }
            ulong dataBytes = wav.length > 44 ? (wav.length - 44) : 0;
            ulong durMs = (dataBytes * 1000UL) / (cast(ulong)sampleRate * 2UL) + 40UL;
            playWavBytesInSession(wav, durMs);
        }, 512 * 1024);
        worker.isDaemon = true;
        worker.start();
    }

    // ------------------------------------------------------------------------
    // Dual STT: Local Whisper (:8178 / :12088) + Dynamic PocketSphinx
    // ------------------------------------------------------------------------
    private void probeWhisperEndpointIfDue(ulong nowMsVal) {
        if (_lastWhisperProbeMs > 0 && (nowMsVal - _lastWhisperProbeMs) < 8_000UL) return;
        _lastWhisperProbeMs = nowMsVal;

        string[3] candidates = [
            _whisperUrl,
            "http://127.0.0.1:8178/inference",
            "http://127.0.0.1:12088/inference"
        ];
        foreach (cand; candidates) {
            if (cand.length == 0) continue;
            string u = cand;
            if (u.toLower().startsWith("http://")) u = u[7 .. $];
            ptrdiff_t sl = u.indexOf('/');
            string hp = (sl >= 0) ? u[0 .. cast(size_t)sl] : u;
            ptrdiff_t col = hp.indexOf(':');
            if (col <= 0) continue;
            string h = hp[0 .. cast(size_t)col];
            ushort p = 0;
            try { p = hp[cast(size_t)(col + 1) .. $].to!ushort; } catch (Throwable) { continue; }
            try {
                scope s = new TcpSocket();
                s.setOption(SocketOptionLevel.SOCKET, SocketOption.RCVTIMEO, dur!"msecs"(120));
                s.setOption(SocketOptionLevel.SOCKET, SocketOption.SNDTIMEO, dur!"msecs"(120));
                s.connect(new InternetAddress(h, p));
                s.close();
                synchronized (_mtx) {
                    _whisperUrl    = cand;
                    _whisperOnline = true;
                }
                return;
            } catch (Throwable) {}
        }
        synchronized (_mtx) {
            _whisperOnline = false;
        }
    }

    private string callWhisperServer(const(short)[] pcm16k) {
        string url, prompt;
        bool online = false;
        synchronized (_mtx) {
            online = _whisperOnline;
            url    = _whisperUrl;
            prompt = _whisperPrompt;
        }
        if (!online || url.length == 0 || pcm16k.length < 1600) return "";

        try {
            string u = url;
            if (u.toLower().startsWith("http://")) u = u[7 .. $];
            ptrdiff_t sl = u.indexOf('/');
            string hp   = (sl >= 0) ? u[0 .. cast(size_t)sl] : u;
            string path = (sl >= 0) ? u[cast(size_t)sl .. $] : "/inference";
            ptrdiff_t col = hp.indexOf(':');
            string host = (col > 0) ? hp[0 .. cast(size_t)col] : "127.0.0.1";
            ushort port = (col > 0) ? hp[cast(size_t)(col + 1) .. $].to!ushort : 8178;

            ubyte[44] wavHdr;
            buildWav48kMonoHeader(wavHdr, pcm16k.length, 16_000);
            string boundary = "----MechBobSiriWhisper73";
            string partA = "--" ~ boundary ~ "\r\n" ~
                           "Content-Disposition: form-data; name=\"response_format\"\r\n\r\njson\r\n" ~
                           "--" ~ boundary ~ "\r\n" ~
                           "Content-Disposition: form-data; name=\"temperature\"\r\n\r\n0.0\r\n" ~
                           "--" ~ boundary ~ "\r\n" ~
                           "Content-Disposition: form-data; name=\"prompt\"\r\n\r\n" ~ prompt ~ "\r\n" ~
                           "--" ~ boundary ~ "\r\n" ~
                           "Content-Disposition: form-data; name=\"file\"; filename=\"utt.wav\"\r\n" ~
                           "Content-Type: audio/wav\r\n\r\n";
            string partB = "\r\n--" ~ boundary ~ "--\r\n";
            size_t totalLen = partA.length + 44 + pcm16k.length * short.sizeof + partB.length;

            scope sock = new TcpSocket();
            sock.setOption(SocketOptionLevel.SOCKET, SocketOption.RCVTIMEO, dur!"msecs"(3500));
            sock.setOption(SocketOptionLevel.SOCKET, SocketOption.SNDTIMEO, dur!"msecs"(1500));
            sock.connect(new InternetAddress(host, port));
            scope (exit) sock.close();

            string hdr = format(
                "POST %s HTTP/1.1\r\nHost: %s:%u\r\nContent-Type: multipart/form-data; boundary=%s\r\nContent-Length: %u\r\nConnection: close\r\n\r\n",
                path, host, cast(uint)port, boundary, totalLen
            );
            sock.send(cast(const(void)[])hdr);
            sock.send(cast(const(void)[])partA);
            sock.send(wavHdr[]);
            sock.send((cast(const(ubyte)*)pcm16k.ptr)[0 .. pcm16k.length * short.sizeof]);
            sock.send(cast(const(void)[])partB);

            char[4096] rbuf;
            string raw;
            while (raw.length < 32_768) {
                ptrdiff_t nr = sock.receive(rbuf[]);
                if (nr <= 0) break;
                raw ~= rbuf[0 .. cast(size_t)nr];
            }
            ptrdiff_t he = raw.indexOf("\r\n\r\n");
            if (he < 0) return "";
            auto j = parseJSON(raw[cast(size_t)(he + 4) .. $].strip());
            if ("text" in j && j["text"].type == JSONType.string) {
                return j["text"].str.strip();
            }
        } catch (Throwable) {
            synchronized (_mtx) { _whisperOnline = false; }
        }
        return "";
    }

    private void syncVocabularyFromBobd(ulong remoteManifestSeq) {
        string bodyStr;
        if (!httpBob("GET", "/api/voice/vocab", "", bodyStr, 800)) return;
        try {
            auto j = parseJSON(bodyStr);
            if ("ok" !in j || j["ok"].type != JSONType.true_) return;
            string wp = ("whisper_prompt" in j && j["whisper_prompt"].type == JSONType.string) ? j["whisper_prompt"].str : "";
            string g0 = ("gear0_jsgf" in j && j["gear0_jsgf"].type == JSONType.string) ? j["gear0_jsgf"].str : "";
            string g1 = ("gear1_jsgf" in j && j["gear1_jsgf"].type == JSONType.string) ? j["gear1_jsgf"].str : "";

            synchronized (_mtx) {
                if (wp.length > 0) _whisperPrompt = wp;
                if (_psEngine !is null && _psEngine.isReady()) {
                    if ("custom_words" in j && j["custom_words"].type == JSONType.array) {
                        foreach (ref cw; j["custom_words"].array) {
                            if (cw.type == JSONType.string && cw.str.length > 0) {
                                _psEngine.ensureWordRegistered(cw.str);
                            }
                        }
                    }
                    if (g0.length > 0) _psEngine.setGearJsgfString(BOB_GEAR_0_WAKE_HALT, g0);
                    if (g1.length > 0) _psEngine.setGearJsgfString(BOB_GEAR_1_SHOP_JSGF, g1);
                }
                _syncedManifestSeq = remoteManifestSeq;
            }
        } catch (Throwable) {}
    }

    private static bool isWhisperSilenceHallucination(const(char)[] rawText) @nogc nothrow pure {
        size_t a = 0;
        size_t b = rawText.length;
        while (a < b && (rawText[a] == ' ' || rawText[a] == '\t' || rawText[a] == '\r' || rawText[a] == '\n')) ++a;
        while (b > a && (rawText[b - 1] == ' ' || rawText[b - 1] == '\t' || rawText[b - 1] == '\r' || rawText[b - 1] == '\n')) --b;
        const(char)[] s = rawText[a .. b];
        if (s.length == 0) return true;
        if (s[0] == '[' || s[0] == '(' || s[0] == '*') return true;
        while (s.length > 0 &&
               (s[$ - 1] == '.' || s[$ - 1] == '!' || s[$ - 1] == '?' || s[$ - 1] == ',' || s[$ - 1] == ' ')) {
            s = s[0 .. $ - 1];
        }
        if (s.length == 0) return true;
        if (eqIgnoreCase(s, "you") ||
            eqIgnoreCase(s, "thank you") ||
            eqIgnoreCase(s, "thanks for watching") ||
            eqIgnoreCase(s, "thank you for watching")) {
            return true;
        }
        return false;
    }

    private string transcribeUtterance(const(short)[] pcm16k, VoiceListenState curState) {
        bool hasLocalPlc = exists("/dev/shm/mech_gvl");
        bool wOnline = false;
        synchronized (_mtx) { wOnline = _whisperOnline; }

        // 1. Whisper-First STT when whisper-server is online so closed-grammar PocketSphinx
        //    never force-matches ambient room speech into false "stop", "halt", or "Order 66".
        if (wOnline) {
            string wTxt = callWhisperServer(pcm16k);
            bool stillOnline = false;
            synchronized (_mtx) { stillOnline = _whisperOnline; }
            if (stillOnline) {
                if (isWhisperSilenceHallucination(wTxt)) return "";
                if (!hasLocalPlc && curState == VoiceListenState.STANDBY_WAKE) {
                    bool onlyW = false, hadW = false;
                    const(char)[] rem;
                    if (!classifyWakeUtteranceNogc(wTxt, onlyW, hadW, rem) || !hadW) {
                        return "";
                    }
                }
                return wTxt;
            }
        }

        // 2. PocketSphinx Offline Fallback (when _whisperOnline is false)
        if (curState == VoiceListenState.STANDBY_WAKE) {
            string psG0 = "";
            synchronized (_mtx) {
                if (_psEngine !is null && _psEngine.isReady()) {
                    int sc0 = 0;
                    _psEngine.switchGear(BOB_GEAR_0_WAKE_HALT);
                    psG0 = _psEngine.decodeUtterance16k(pcm16k, sc0).strip();
                }
            }
            if (hasLocalPlc && isEmergencyReflexUtteranceNogc(psG0)) {
                return psG0;
            }
            bool onlyW = false, hadW = false;
            const(char)[] rem;
            if (psG0.length > 0 && pcm16k.length >= 4_800 && pcm16k.length <= 21_600 &&
                classifyWakeUtteranceNogc(psG0, onlyW, hadW, rem) && onlyW) {
                return psG0;
            }
            if (!hasLocalPlc) {
                return "";
            }
            string psG1 = "";
            synchronized (_mtx) {
                if (_psEngine !is null && _psEngine.isReady()) {
                    int sc1 = 0;
                    if (_psEngine.switchGear(BOB_GEAR_1_SHOP_JSGF)) {
                        psG1 = _psEngine.decodeUtterance16k(pcm16k, sc1).strip();
                    }
                }
            }
            return psG1;
        }

        // 3. AWAKE_LISTENING / PTT_LISTENING: decode strictly with BOB_GEAR_1_SHOP_JSGF
        //    (never let Gear-0 hijack post-wake questions/commands).
        string psAwake = "";
        synchronized (_mtx) {
            if (_psEngine !is null && _psEngine.isReady()) {
                int sc1 = 0;
                if (_psEngine.switchGear(BOB_GEAR_1_SHOP_JSGF)) {
                    psAwake = _psEngine.decodeUtterance16k(pcm16k, sc1).strip();
                }
            }
        }
        return psAwake;
    }

    private void processReadyUtterance(const(short)[] pcmCopy) {
        ulong nowMsVal = monoMs();
        VoiceListenState stBefore;
        synchronized (_mtx) {
            _siri.tickExpiry(nowMsVal);
            stBefore = _siri.state;
        }

        string hyp = transcribeUtterance(pcmCopy, stBefore);
        if (hyp.length == 0) return;

        SiriTurnDecision dec;
        synchronized (_mtx) {
            dec = _siri.onUtteranceNogc(hyp, monoMs());
            if (dec.disposition != SiriTurnDisposition.IGNORE_NOISE) {
                _lastHeard = dec.heardSlice().idup;
            }
        }

        if (dec.disposition == SiriTurnDisposition.IGNORE_NOISE) {
            return;
        }

        if (dec.disposition == SiriTurnDisposition.WOKE_ONLY) {
            playEarcon(EarconKind.WAKE_CHIME);
            return;
        }

        // Pattern B / C: Dispatch command to bobd!
        playEarcon(EarconKind.THINKING_TICK);
        string cmdStr   = dec.commandSlice().idup;
        string heardStr = dec.heardSlice().idup;

        JSONValue req = parseJSON("{}");
        req["text"]          = JSONValue(cmdStr);
        req["heard"]         = JSONValue(heardStr);
        req["speaker_token"] = JSONValue(1);

        string respStr;
        bool httpOk = httpBob("POST", "/api/command", req.toString(), respStr, 2500);
        bool cmdOk  = false;
        string dlgState = "IDLE";
        string audioUrl = "";

        if (httpOk) {
            try {
                auto j = parseJSON(respStr);
                cmdOk = ("ok" in j && j["ok"].type == JSONType.true_);
                if ("dialog_state" in j && j["dialog_state"].type == JSONType.string) dlgState = j["dialog_state"].str;
                if ("audio_url" in j && j["audio_url"].type == JSONType.string) audioUrl = j["audio_url"].str;
            } catch (Throwable) {}
        }

        // Advance _handledTtsSeq via next heartbeat and play reply WAV directly in user PipeWire session!
        EarconKind postEarcon;
        synchronized (_mtx) {
            postEarcon = _siri.onCommandCompleteNogc(cmdOk, dlgState, monoMs() + 900UL);
        }
        if (!cmdOk && postEarcon == EarconKind.ERROR_DOUBLE_LOW) {
            playEarcon(EarconKind.ERROR_DOUBLE_LOW);
        }
        if (audioUrl.length > 0) {
            synchronized (_mtx) { _handledTtsSeq = ulong.max - 1; } // Mark handled until synced
            playBobTtsUrlAsync(audioUrl);
        }
    }

    private void runCaptureLoop() {
        short[] localCopy = new short[](VoiceVadSegmenter.MAX_UTT_SAMPS);

        while (atomicLoad!(MemoryOrder.acq)(g_voiceRunning)) {
            string policy;
            synchronized (_mtx) { policy = _micSourcePolicy; }

            string backendName, deviceName;
            string[] cmd = buildCaptureCommand(policy, backendName, deviceName);
            synchronized (_mtx) {
                _activeCapturePolicy = policy;
                _captureBackend      = backendName;
                _captureDevice       = deviceName;
            }
            atomicStore!(MemoryOrder.rel)(_restartCaptureFlag, false);

            ProcessPipes pipes;
            bool spawned = false;
            try {
                pipes   = pipeProcess(cmd, Redirect.stdout | Redirect.stderr);
                spawned = true;
            } catch (Throwable) {
                spawned = false;
            }

            if (!spawned) {
                Thread.sleep(dur!"msecs"(1000));
                continue;
            }

            short[320] frame = 0; // 20 ms @ 16 kHz
            auto fp = pipes.stdout.getFP();
            while (atomicLoad!(MemoryOrder.acq)(g_voiceRunning) &&
                   !atomicLoad!(MemoryOrder.acq)(_restartCaptureFlag)) {
                size_t got = (fp !is null) ? fread(frame.ptr, short.sizeof, frame.length, fp) : 0;
                if (got == 0) break;

                size_t readyN = 0;
                bool hasUtt = false;
                ulong nowMsVal = monoMs();
                synchronized (_mtx) {
                    _siri.tickExpiry(nowMsVal);
                    uint silMs = (_siri.state == VoiceListenState.STANDBY_WAKE) ? 520u : 650u;
                    if (_vad.feedFrame16kNogc(frame[0 .. got], nowMsVal, _micMuted, silMs, readyN)) {
                        if (readyN <= localCopy.length) {
                            memcpy(localCopy.ptr, _vad.uttBuf.ptr, readyN * short.sizeof);
                            hasUtt = true;
                        }
                    }
                }
                if (hasUtt && readyN > 0) {
                    short[] dispatchSlice = localCopy[0 .. readyN].dup;
                    auto uttWorker = new Thread({
                        processReadyUtterance(dispatchSlice);
                    }, 512 * 1024);
                    uttWorker.isDaemon = true;
                    uttWorker.start();
                }
            }

            try {
                kill(pipes.pid);
                wait(pipes.pid);
            } catch (Throwable) {}
            Thread.sleep(dur!"msecs"(120));
        }
    }

    void runMainLoop() {
        ulong lastVolPollMs = 0;
        pollOsMicVolume();
        probeWhisperEndpointIfDue(monoMs());
        syncVocabularyFromBobd(1);

        auto capThread = new Thread(&runCaptureLoop, 512 * 1024);
        capThread.isDaemon = true;
        capThread.start();

        while (atomicLoad!(MemoryOrder.acq)(g_voiceRunning)) {
            ulong nowMsVal = monoMs();
            if (nowMsVal >= lastVolPollMs + 2_500UL) {
                lastVolPollMs = nowMsVal;
                pollOsMicVolume();
            }
            probeWhisperEndpointIfDue(nowMsVal);

            // Build heartbeat telemetry payload for bobd (:12002/api/voice/session)
            string stStr, sttStr, capB, capD, heardCur;
            long awakeRem = 0;
            double dbfsCur = -90.0;
            int osPct = 100;
            bool osMut = false;
            bool pttClearedNow = false;

            synchronized (_mtx) {
                VoiceListenState prevSt = _siri.state;
                _siri.tickExpiry(nowMsVal);
                if (prevSt == VoiceListenState.PTT_LISTENING && _siri.state != VoiceListenState.PTT_LISTENING) {
                    pttClearedNow = true;
                }
                bool isDeaf = _vad.isDeafened(nowMsVal);
                stStr    = isDeaf ? "SPEAKING" : voiceStateName(_siri.state);
                awakeRem = cast(long)_siri.remainingWindowMs(nowMsVal);
                sttStr   = _whisperOnline ? "whisper" : "pocketsphinx";
                dbfsCur  = _vad.lastRmsDbfs;
                osPct    = _osMicPercent;
                osMut    = _osMicMuted;
                capB     = _captureBackend;
                capD     = _captureDevice;
                heardCur = _lastHeard;
                _lastHeard = "";
            }

            JSONValue hb = parseJSON("{}");
            hb["state"]           = JSONValue(stStr);
            hb["awake_rem_ms"]    = JSONValue(awakeRem);
            hb["stt_engine"]      = JSONValue(sttStr);
            hb["rms_dbfs"]        = JSONValue(dbfsCur);
            hb["os_mic_percent"]  = JSONValue(osPct);
            hb["os_mic_muted"]    = JSONValue(osMut);
            hb["capture_backend"] = JSONValue(capB);
            hb["capture_device"]  = JSONValue(capD);
            if (heardCur.length > 0) hb["last_heard"] = JSONValue(heardCur);
            if (pttClearedNow) hb["ptt_cleared"] = JSONValue(true);

            string respStr;
            if (httpBob("POST", "/api/voice/session", hb.toString(), respStr, 400)) {
                try {
                    auto r = parseJSON(respStr);
                    bool remMicM  = ("mic_muted" in r && r["mic_muted"].type == JSONType.true_);
                    bool remTtsM  = ("tts_muted" in r && r["tts_muted"].type == JSONType.true_);
                    string remSrc = ("mic_source" in r && r["mic_source"].type == JSONType.string) ? r["mic_source"].str : "auto";
                    string prefV  = ("preferred_voice" in r && r["preferred_voice"].type == JSONType.string) ? r["preferred_voice"].str : "alan";
                    ulong pttSeq  = ("ptt_latch_seq" in r && r["ptt_latch_seq"].type == JSONType.integer) ? cast(ulong)r["ptt_latch_seq"].integer : 0;
                    ulong bstSeq  = ("unmute_boost_seq" in r && r["unmute_boost_seq"].type == JSONType.integer) ? cast(ulong)r["unmute_boost_seq"].integer : 0;
                    ulong manSeq  = ("manifest_seq" in r && r["manifest_seq"].type == JSONType.integer) ? cast(ulong)r["manifest_seq"].integer : 0;
                    ulong ttsSeq  = ("tts_seq" in r && r["tts_seq"].type == JSONType.integer) ? cast(ulong)r["tts_seq"].integer : 0;

                    bool triggerBoost = false;
                    bool triggerVocab = false;
                    EarconKind pttEarcon = EarconKind.NONE;
                    short[] earlyFlushSlice = null;
                    string proactiveAudioUrl = "";

                    synchronized (_mtx) {
                        if (!_seededSeqs) {
                            _seededSeqs          = true;
                            _handledPttLatchSeq  = pttSeq;
                            _handledBoostSeq     = bstSeq;
                            _handledTtsSeq       = ttsSeq;
                        } else {
                            if (bstSeq > _handledBoostSeq) {
                                _handledBoostSeq = bstSeq;
                                triggerBoost     = true;
                            }
                            if (pttSeq > _handledPttLatchSeq) {
                                _handledPttLatchSeq = pttSeq;
                                if (_siri.state == VoiceListenState.PTT_LISTENING) {
                                    size_t flN = 0;
                                    if (_vad.flushActiveSpeechNogc(flN) && flN > 0) {
                                        earlyFlushSlice = _vad.uttBuf[0 .. flN].dup;
                                    }
                                }
                                pttEarcon = _siri.togglePttTapNogc(monoMs());
                            }
                            if (_handledTtsSeq == ulong.max - 1) {
                                // Resync after our own command playback
                                _handledTtsSeq = ttsSeq;
                            } else if (ttsSeq > _handledTtsSeq) {
                                _handledTtsSeq    = ttsSeq;
                                proactiveAudioUrl = format("/api/tts.wav?last=1&voice=%s&seq=%u", prefV, ttsSeq);
                            }
                        }

                        _micMuted = remMicM;
                        _ttsMuted = remTtsM;
                        _siri.setMuted(remMicM, monoMs());

                        if (remSrc != _micSourcePolicy) {
                            _micSourcePolicy = remSrc;
                            if (remSrc != _activeCapturePolicy) {
                                atomicStore!(MemoryOrder.rel)(_restartCaptureFlag, true);
                            }
                        }
                        if (manSeq > 0 && manSeq != _syncedManifestSeq) {
                            triggerVocab = true;
                        }
                    }

                    if (triggerBoost) executeUnmuteAndBoostOsMic();
                    if (triggerVocab) syncVocabularyFromBobd(manSeq);
                    if (pttEarcon != EarconKind.NONE) playEarcon(pttEarcon);
                    if (earlyFlushSlice.length > 0) {
                        short[] copyS = earlyFlushSlice;
                        auto w = new Thread({ processReadyUtterance(copyS); }, 512 * 1024);
                        w.isDaemon = true;
                        w.start();
                    }
                    if (proactiveAudioUrl.length > 0) {
                        playBobTtsUrlAsync(proactiveAudioUrl);
                    }
                } catch (Throwable) {}
            }

            // 80 ms (~12.5 Hz) when actively listening/speaking/deafened; 400 ms (2.5 Hz) idle in STANDBY_WAKE
            bool activeNow = false;
            synchronized (_mtx) {
                activeNow = (_siri.state != VoiceListenState.STANDBY_WAKE &&
                             _siri.state != VoiceListenState.MUTED) ||
                            _vad.inSpeech || _vad.isDeafened(monoMs());
            }
            Thread.sleep(dur!"msecs"(activeNow ? 80 : 400));
        }
    }
}

int main(string[] args) {
    bool wantDaemon = false;
    string confPath = "/etc/mech/bob.conf";

    for (size_t i = 1; i < args.length; ++i) {
        string s = args[i].strip();
        if (s == "--version" || s == "-v") {
            printf("mech-bob-voice v%.*s [Goldmont SSE4.2 | User-Session PipeWire + Siri Wake + Dual Whisper/PocketSphinx]\n",
                   cast(int)BOB_VOICE_VERSION.length, BOB_VOICE_VERSION.ptr);
            return 0;
        }
        if (s == "--help" || s == "-h" || s == "help") {
            printf("Usage: mech-bob-voice [--daemon] [--config <path>] [--selftest] [--version]\n" ~
                   "  User-session PipeWire voice daemon, Siri earcon player & Whisper/PocketSphinx STT bridge for Mech-Bob.\n");
            return 0;
        }
        if (s == "--selftest") {
            return runVoiceSelfTest();
        }
        if (s == "--daemon" || s == "-d") {
            wantDaemon = true;
        } else if (s == "--config" && i + 1 < args.length) {
            confPath = args[++i].strip();
        }
    }

    string lockSock = resolveVoiceLockSocketPath();
    if (wantDaemon) {
        daemonizeIntoUserSession();
    }

    int lockFd = acquireSingleInstanceVoiceSocket(lockSock);
    if (lockFd == -2) {
        // Another mech-bob-voice instance is already running in this user session!
        return 0;
    }
    scope (exit) {
        if (lockFd >= 0) {
            close(lockFd);
            char[108] zp = 0;
            for (size_t i = 0; i < lockSock.length && i + 1 < zp.length; ++i) zp[i] = lockSock[i];
            unlink(zp.ptr);
        }
    }

    signal(SIGINT,  &onVoiceSignal);
    signal(SIGTERM, &onVoiceSignal);

    BobConfig cfg = loadBobConfig(confPath);
    auto daemon = new UserVoiceDaemon(cfg.consolePort, cfg.whisperAuxUrl);
    daemon.runMainLoop();
    return 0;
}
