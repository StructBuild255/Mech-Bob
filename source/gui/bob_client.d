module gui.bob_client;

// ============================================================================
// Mech-Bob v0.7.4 — Fast Loopback BobDaemon HTTP, Voice Supervision & Auth Client
// Talks to `bobd` on `127.0.0.1:12002` (400 ms bounded timeout) and
// `/run/mech-bob/auth.sock` (`SO_PEERCRED` local desktop UID unlock/lock).
// Automatically spawns `mech-bob-voice --daemon` inside the desktop user session.
// ============================================================================

import core.stdc.string : memset;
import core.sys.posix.sys.socket : socket, connect, send, recv, setsockopt,
    AF_UNIX, SOCK_STREAM, SOL_SOCKET, SO_RCVTIMEO, SO_SNDTIMEO, sockaddr, socklen_t;
import core.sys.posix.sys.time : timeval;
import core.sys.posix.sys.un : sockaddr_un;
import core.sys.posix.unistd : close;
import core.time : dur;
import std.conv : to;
import std.file : exists, readText, write, remove, thisExePath;
import std.format : format;
import std.json;
import std.path : dirName, buildPath;
import std.process : environment, spawnProcess, execute, Config;
import std.socket : TcpSocket, InternetAddress, SocketOptionLevel, SocketOption;
import std.string : strip, splitLines, indexOf, startsWith, toLower;

struct GuiSlotTile {
    int    slot = 0;
    string callableId = "";
    string stationAlias = "";
    string kind = "";
    string name = "";
    string executionClass = "HOST_ACTION";
    int    minTier = 1;
    bool   twoStepGuard = false;
    string paramSummary = "";
    bool   armed = false;
}

struct GuiStationRow {
    string stationId = "";
    string aliasName = "";
    string endpointUrl = "";
    bool   reachable = false;
    long   blocksCount = 0;
    long   tagsCount = 0;
    bool   isDefault = false;
}

struct GuiFeedCard {
    string timestamp = "";
    string query = "";
    string reply = "";
    string spoken = "";
    string proofBadge = "";
    string dialogState = "IDLE";
    long   elapsedUs = 0;
    bool   ok = true;
    bool   proactive = false;
}

struct GuiBobStatus {
    bool   daemonOnline = false;
    string versionStr = "0.7.4";
    string clearanceTier = "L0: LOCKED";
    string stationTier = "L0: LOCKED";
    bool   unrestricted = false;
    long   ttlSec = 0;
    bool   order66Active = false;
    string dialogState = "IDLE";
    string pendingSummary = "";
    string activeStation = "";
    bool   asrReady = false;
    int    asrGear = 0;
    bool   micMuted = false;
    string micSource = "auto";
    bool   pttActive = false;
    bool   ttsMuted = false;
    bool   ttsPlaying = false;
    string preferredVoice = "alan";
    bool   voiceOnline = false;
    string voiceState = "OFFLINE";
    long   voiceAwakeRemMs = 0;
    string sttEngine = "pocketsphinx";
    double micRmsDbfs = -96.0;
    int    osMicPercent = 100;
    bool   osMicMuted = false;
    string captureBackend = "none";
    string captureDevice = "@DEFAULT_SOURCE@";
    string lastHeard = "";
    string lastBobSpoken = "";
    long   pairedStationsCount = 0;
    bool   shmMapped = false;
    double rssMb = 0.0;
    bool   ecatBusUp = false;
    int    healthCode = 0;
    string rootCauseCode = "NOMINAL";
}

struct GuiDeckSnapshot {
    bool          valid = false;
    ulong         deckSeq = 0;
    string        activeStationAlias = "";
    string        activeModule = "ALL";
    int           pageIndex = 0;
    int           totalPages = 1;
    int           totalItems = 0;
    bool          reachable = false;
    string        studioPortalUrl = "http://127.0.0.1:12000";
    int           armedSlot = 0;
    long          armedRemainingMs = 0;
    GuiSlotTile[] slots;
}

final class BobDaemonClient {
    private string _host = "127.0.0.1";
    private ushort _port = 12002;
    private string _authSockPath = "/run/mech-bob/auth.sock";
    private bool   _hasWpctl = false;
    private bool   _probedAudioTools = false;
    private string _wavPlayerBin = "";
    private bool   _lastVoiceOnline = false;
    private ulong  _lastVoiceSpawnMs = 0;

    this() {
        loadPortAndSockFromConf();
    }

    ushort consolePort() const pure nothrow @safe { return _port; }
    string authSockPath() const pure nothrow @safe { return _authSockPath; }

    private void loadPortAndSockFromConf() {
        string[2] paths = ["/etc/mech/bob.conf", "/etc/mech-bob/bob.conf"];
        foreach (p; paths) {
            if (!exists(p)) continue;
            try {
                foreach (ln; readText(p).splitLines()) {
                    string s = ln.strip();
                    if (s.length == 0 || s[0] == '#') continue;
                    ptrdiff_t eq = s.indexOf('=');
                    if (eq <= 0) continue;
                    string k = s[0 .. cast(size_t)eq].strip();
                    string v = s[cast(size_t)(eq + 1) .. $].strip();
                    if (v.length >= 2 && ((v[0] == '"' && v[$ - 1] == '"') || (v[0] == '\'' && v[$ - 1] == '\''))) {
                        v = v[1 .. $ - 1];
                    }
                    if (k == "MECH_BOB_PORT" && v.length > 0) {
                        try { _port = v.to!ushort; } catch (Throwable) {}
                    } else if (k == "MECH_BOB_AUTH_SOCK" && v.length > 0) {
                        _authSockPath = v;
                    }
                }
            } catch (Throwable) {}
        }
        string envPort = environment.get("MECH_BOB_PORT", "").strip();
        if (envPort.length > 0) {
            try { _port = envPort.to!ushort; } catch (Throwable) {}
        }
        string envSock = environment.get("MECH_BOB_AUTH_SOCK", "").strip();
        if (envSock.length > 0) _authSockPath = envSock;
    }

    private void probeDesktopAudioOnce() {
        if (_probedAudioTools) return;
        _probedAudioTools = true;
        if (exists("/usr/bin/wpctl")) _hasWpctl = true;
        if (exists("/usr/bin/pw-play")) _wavPlayerBin = "/usr/bin/pw-play";
        else if (exists("/usr/bin/paplay")) _wavPlayerBin = "/usr/bin/paplay";
        else if (exists("/usr/bin/aplay")) _wavPlayerBin = "/usr/bin/aplay";
    }

    bool httpRequest(string method, string path, string jsonBody, out string respOut, uint timeoutMs = 450) {
        respOut = "";
        try {
            scope sock = new TcpSocket();
            sock.setOption(SocketOptionLevel.SOCKET, SocketOption.RCVTIMEO, dur!"msecs"(timeoutMs));
            sock.setOption(SocketOptionLevel.SOCKET, SocketOption.SNDTIMEO, dur!"msecs"(timeoutMs));
            sock.connect(new InternetAddress(_host, _port));
            scope (exit) sock.close();

            string req = (method == "POST")
                ? format("POST %s HTTP/1.1\r\nHost: %s:%u\r\nContent-Type: application/json\r\nContent-Length: %u\r\nConnection: close\r\n\r\n%s",
                         path, _host, cast(uint)_port, jsonBody.length, jsonBody)
                : format("GET %s HTTP/1.1\r\nHost: %s:%u\r\nConnection: close\r\n\r\n",
                         path, _host, cast(uint)_port);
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

    private bool httpGetBinary(string path, out ubyte[] dataOut, uint timeoutMs = 1500) {
        dataOut = null;
        try {
            scope sock = new TcpSocket();
            sock.setOption(SocketOptionLevel.SOCKET, SocketOption.RCVTIMEO, dur!"msecs"(timeoutMs));
            sock.setOption(SocketOptionLevel.SOCKET, SocketOption.SNDTIMEO, dur!"msecs"(timeoutMs));
            sock.connect(new InternetAddress(_host, _port));
            scope (exit) sock.close();

            string req = format("GET %s HTTP/1.1\r\nHost: %s:%u\r\nConnection: close\r\n\r\n",
                                path, _host, cast(uint)_port);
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
                    dataOut = raw[i + 4 .. $];
                    return dataOut.length > 44;
                }
            }
            return false;
        } catch (Throwable) {
            return false;
        }
    }

    GuiBobStatus fetchStatus() {
        GuiBobStatus st;
        string bodyStr;
        if (!httpRequest("GET", "/api/status", "", bodyStr, 350)) {
            st.daemonOnline = false;
            return st;
        }
        try {
            auto j = parseJSON(bodyStr);
            st.daemonOnline   = true;
            if ("version" in j && j["version"].type == JSONType.string) st.versionStr = j["version"].str;
            if ("clearance_tier" in j && j["clearance_tier"].type == JSONType.string) st.clearanceTier = j["clearance_tier"].str;
            if ("station_tier" in j && j["station_tier"].type == JSONType.string) st.stationTier = j["station_tier"].str;
            if ("clearance_unrestricted" in j) st.unrestricted = (j["clearance_unrestricted"].type == JSONType.true_);
            if ("clearance_ttl_sec" in j && j["clearance_ttl_sec"].type == JSONType.integer) st.ttlSec = j["clearance_ttl_sec"].integer;
            if ("order66_active" in j) st.order66Active = (j["order66_active"].type == JSONType.true_);
            if ("dialog_state" in j && j["dialog_state"].type == JSONType.string) st.dialogState = j["dialog_state"].str;
            if ("pending_summary" in j && j["pending_summary"].type == JSONType.string) st.pendingSummary = j["pending_summary"].str;
            if ("active_station" in j && j["active_station"].type == JSONType.string) st.activeStation = j["active_station"].str;
            if ("asr_ready" in j) st.asrReady = (j["asr_ready"].type == JSONType.true_);
            if ("asr_gear" in j && j["asr_gear"].type == JSONType.integer) st.asrGear = cast(int)j["asr_gear"].integer;
            if ("mic_muted" in j) st.micMuted = (j["mic_muted"].type == JSONType.true_);
            if ("mic_source" in j && j["mic_source"].type == JSONType.string) st.micSource = j["mic_source"].str;
            if ("ptt_active" in j) st.pttActive = (j["ptt_active"].type == JSONType.true_);
            if ("tts_muted" in j) st.ttsMuted = (j["tts_muted"].type == JSONType.true_);
            if ("tts_playing" in j) st.ttsPlaying = (j["tts_playing"].type == JSONType.true_);
            if ("preferred_voice" in j && j["preferred_voice"].type == JSONType.string) st.preferredVoice = j["preferred_voice"].str;
            if ("voice_online" in j) st.voiceOnline = (j["voice_online"].type == JSONType.true_);
            if ("voice_state" in j && j["voice_state"].type == JSONType.string) st.voiceState = j["voice_state"].str;
            if ("voice_awake_rem_ms" in j && j["voice_awake_rem_ms"].type == JSONType.integer) st.voiceAwakeRemMs = j["voice_awake_rem_ms"].integer;
            if ("stt_engine" in j && j["stt_engine"].type == JSONType.string) st.sttEngine = j["stt_engine"].str;
            if ("mic_rms_dbfs" in j) {
                st.micRmsDbfs = (j["mic_rms_dbfs"].type == JSONType.float_) ? j["mic_rms_dbfs"].floating : cast(double)j["mic_rms_dbfs"].integer;
            }
            if ("os_mic_percent" in j && j["os_mic_percent"].type == JSONType.integer) st.osMicPercent = cast(int)j["os_mic_percent"].integer;
            if ("os_mic_muted" in j) st.osMicMuted = (j["os_mic_muted"].type == JSONType.true_);
            if ("capture_backend" in j && j["capture_backend"].type == JSONType.string) st.captureBackend = j["capture_backend"].str;
            if ("capture_device" in j && j["capture_device"].type == JSONType.string) st.captureDevice = j["capture_device"].str;
            if ("last_heard" in j && j["last_heard"].type == JSONType.string) st.lastHeard = j["last_heard"].str;
            if ("last_bob_spoken" in j && j["last_bob_spoken"].type == JSONType.string) st.lastBobSpoken = j["last_bob_spoken"].str;
            if ("paired_stations_count" in j && j["paired_stations_count"].type == JSONType.integer) st.pairedStationsCount = j["paired_stations_count"].integer;
            if ("shm_mapped" in j) st.shmMapped = (j["shm_mapped"].type == JSONType.true_);
            if ("rss_mb" in j) {
                st.rssMb = (j["rss_mb"].type == JSONType.float_) ? j["rss_mb"].floating : cast(double)j["rss_mb"].integer;
            }
            if ("ecat_bus_up" in j) st.ecatBusUp = (j["ecat_bus_up"].type == JSONType.true_);
            if ("health_code" in j && j["health_code"].type == JSONType.integer) st.healthCode = cast(int)j["health_code"].integer;
            if ("root_cause_code" in j && j["root_cause_code"].type == JSONType.string) st.rootCauseCode = j["root_cause_code"].str;
            _lastVoiceOnline = st.voiceOnline;
        } catch (Throwable) {
            st.daemonOnline = false;
            _lastVoiceOnline = false;
        }
        return st;
    }

    /// Zero-logout user-session voice daemon supervisor:
    /// Spawns `mech-bob-voice --daemon` inside the user's PipeWire session if not running.
    void ensureUserVoiceDaemonRunning(ulong nowMs) {
        if (_lastVoiceSpawnMs != 0 && nowMs > _lastVoiceSpawnMs && (nowMs - _lastVoiceSpawnMs) < 5500UL) {
            return;
        }
        _lastVoiceSpawnMs = (nowMs == 0) ? 1UL : nowMs;
        string voiceBin = "";
        try {
            string sib = buildPath(dirName(thisExePath()), "mech-bob-voice");
            if (exists(sib)) voiceBin = sib;
        } catch (Throwable) {}
        if (voiceBin.length == 0 && exists("/usr/bin/mech-bob-voice")) {
            voiceBin = "/usr/bin/mech-bob-voice";
        } else if (voiceBin.length == 0 && exists("/usr/lib/mech/mech-bob/mech-bob-voice")) {
            voiceBin = "/usr/lib/mech/mech-bob/mech-bob-voice";
        }
        if (voiceBin.length == 0) return;
        try {
            spawnProcess([voiceBin, "--daemon"]);
        } catch (Throwable) {}
    }

    GuiDeckSnapshot fetchDeck() {
        GuiDeckSnapshot dk;
        string bodyStr;
        if (!httpRequest("GET", "/api/deck", "", bodyStr, 450)) return dk;
        return parseDeckJson(bodyStr);
    }

    GuiDeckSnapshot selectDeck(string stationAlias, string moduleTab, int pageIdx = -1) {
        JSONValue req = parseJSON("{}");
        if (stationAlias.length > 0) req["station"] = JSONValue(stationAlias);
        if (moduleTab.length > 0)    req["module"]  = JSONValue(moduleTab);
        if (pageIdx >= 0)            req["page"]    = JSONValue(pageIdx);
        string bodyStr;
        if (!httpRequest("POST", "/api/deck/select", req.toString(), bodyStr, 600)) {
            return GuiDeckSnapshot.init;
        }
        return parseDeckJson(bodyStr);
    }

    private static GuiDeckSnapshot parseDeckJson(string bodyStr) {
        GuiDeckSnapshot dk;
        try {
            auto j = parseJSON(bodyStr);
            if ("deck" in j && j["deck"].type == JSONType.object) {
                j = j["deck"];
            }
            if ("ok" !in j || j["ok"].type != JSONType.true_) return dk;
            dk.valid = true;
            if ("deck_seq" in j && j["deck_seq"].type == JSONType.integer) dk.deckSeq = cast(ulong)j["deck_seq"].integer;
            if ("active_station_alias" in j && j["active_station_alias"].type == JSONType.string) dk.activeStationAlias = j["active_station_alias"].str;
            if ("active_module" in j && j["active_module"].type == JSONType.string) dk.activeModule = j["active_module"].str;
            if ("page_index" in j && j["page_index"].type == JSONType.integer) dk.pageIndex = cast(int)j["page_index"].integer;
            if ("total_pages" in j && j["total_pages"].type == JSONType.integer) dk.totalPages = cast(int)j["total_pages"].integer;
            if ("total_items" in j && j["total_items"].type == JSONType.integer) dk.totalItems = cast(int)j["total_items"].integer;
            if ("reachable" in j) dk.reachable = (j["reachable"].type == JSONType.true_);
            if ("studio_portal_url" in j && j["studio_portal_url"].type == JSONType.string) dk.studioPortalUrl = j["studio_portal_url"].str;
            if ("armed_slot" in j && j["armed_slot"].type == JSONType.integer) dk.armedSlot = cast(int)j["armed_slot"].integer;
            if ("armed_remaining_ms" in j && j["armed_remaining_ms"].type == JSONType.integer) dk.armedRemainingMs = j["armed_remaining_ms"].integer;

            if ("slots" in j && j["slots"].type == JSONType.array) {
                foreach (ref s; j["slots"].array) {
                    GuiSlotTile t;
                    if ("slot" in s && s["slot"].type == JSONType.integer) t.slot = cast(int)s["slot"].integer;
                    if ("callable_id" in s && s["callable_id"].type == JSONType.string) t.callableId = s["callable_id"].str;
                    if ("station_alias" in s && s["station_alias"].type == JSONType.string) t.stationAlias = s["station_alias"].str;
                    else if ("station" in s && s["station"].type == JSONType.string) t.stationAlias = s["station"].str;
                    if ("item_kind" in s && s["item_kind"].type == JSONType.string) t.kind = s["item_kind"].str;
                    else if ("kind" in s && s["kind"].type == JSONType.string) t.kind = s["kind"].str;
                    if ("display_title" in s && s["display_title"].type == JSONType.string) t.name = s["display_title"].str;
                    else if ("name" in s && s["name"].type == JSONType.string) t.name = s["name"].str;
                    if ("execution_class" in s && s["execution_class"].type == JSONType.string) t.executionClass = s["execution_class"].str;
                    if ("min_tier" in s && s["min_tier"].type == JSONType.integer) t.minTier = cast(int)s["min_tier"].integer;
                    if ("two_step_guard" in s) t.twoStepGuard = (s["two_step_guard"].type == JSONType.true_);
                    if ("param_summary" in s && s["param_summary"].type == JSONType.string) t.paramSummary = s["param_summary"].str;
                    if ("armed" in s) t.armed = (s["armed"].type == JSONType.true_);
                    dk.slots ~= t;
                }
            }
        } catch (Throwable) {
            dk.valid = false;
        }
        return dk;
    }

    bool execDeckSlot(int slotNum, bool confirmArmed, out GuiFeedCard cardOut, out GuiDeckSnapshot deckOut, bool playTtsIfUnmuted = false) {
        cardOut = GuiFeedCard.init;
        deckOut = GuiDeckSnapshot.init;
        JSONValue req = parseJSON("{}");
        if (confirmArmed) {
            req["action"]  = JSONValue("confirm");
            req["confirm"] = JSONValue(true);
        } else {
            req["slot"] = JSONValue(slotNum);
        }
        string bodyStr;
        if (!httpRequest("POST", "/api/deck/exec", req.toString(), bodyStr, 1500)) {
            cardOut.ok    = false;
            cardOut.reply = "bobd on 127.0.0.1:12002 is unreachable.";
            return false;
        }
        try {
            auto j = parseJSON(bodyStr);
            cardOut.ok          = ("ok" in j && j["ok"].type == JSONType.true_);
            cardOut.query       = confirmArmed ? "CONFIRM (GO)" : format("Deck Slot [%d]", slotNum);
            cardOut.reply       = ("display_text" in j && j["display_text"].type == JSONType.string) ? j["display_text"].str
                                : (("error" in j && j["error"].type == JSONType.string) ? j["error"].str : bodyStr);
            cardOut.spoken      = ("spoken_text" in j && j["spoken_text"].type == JSONType.string) ? j["spoken_text"].str : "";
            cardOut.proofBadge  = ("proof_badge" in j && j["proof_badge"].type == JSONType.string) ? j["proof_badge"].str : "";
            cardOut.dialogState = ("dialog_state" in j && j["dialog_state"].type == JSONType.string) ? j["dialog_state"].str : "IDLE";
            if ("elapsed_us" in j && j["elapsed_us"].type == JSONType.integer) cardOut.elapsedUs = j["elapsed_us"].integer;
            if ("deck" in j && j["deck"].type == JSONType.object) {
                deckOut = parseDeckJson(j["deck"].toString());
            }
            if (playTtsIfUnmuted && !_lastVoiceOnline && "audio_url" in j && j["audio_url"].type == JSONType.string) {
                playTtsWavAsync(j["audio_url"].str);
            }
            return true;
        } catch (Throwable) {
            return false;
        }
    }

    bool sendCommand(string query, out GuiFeedCard cardOut, bool playTtsIfUnmuted = false) {
        cardOut = GuiFeedCard.init;
        cardOut.query = query;
        JSONValue req = parseJSON("{}");
        req["text"]          = JSONValue(query);
        req["speaker_token"] = JSONValue(1);
        string bodyStr;
        if (!httpRequest("POST", "/api/command", req.toString(), bodyStr, 2000)) {
            cardOut.ok    = false;
            cardOut.reply = "bobd on 127.0.0.1:12002 is unreachable.";
            return false;
        }
        try {
            auto j = parseJSON(bodyStr);
            cardOut.ok          = ("ok" in j && j["ok"].type == JSONType.true_);
            cardOut.reply       = ("display_text" in j && j["display_text"].type == JSONType.string) ? j["display_text"].str
                                : (("reply" in j && j["reply"].type == JSONType.string) ? j["reply"].str : bodyStr);
            cardOut.spoken      = ("spoken_text" in j && j["spoken_text"].type == JSONType.string) ? j["spoken_text"].str : "";
            cardOut.proofBadge  = ("proof_badge" in j && j["proof_badge"].type == JSONType.string) ? j["proof_badge"].str : "";
            cardOut.dialogState = ("dialog_state" in j && j["dialog_state"].type == JSONType.string) ? j["dialog_state"].str : "IDLE";
            if ("elapsed_us" in j && j["elapsed_us"].type == JSONType.integer) cardOut.elapsedUs = j["elapsed_us"].integer;
            if (playTtsIfUnmuted && !_lastVoiceOnline && "audio_url" in j && j["audio_url"].type == JSONType.string) {
                playTtsWavAsync(j["audio_url"].str);
            }
            return true;
        } catch (Throwable) {
            return false;
        }
    }

    GuiStationRow[] fetchStations() {
        GuiStationRow[] outRows;
        string bodyStr;
        if (!httpRequest("GET", "/api/stations", "", bodyStr, 600)) return outRows;
        try {
            auto j = parseJSON(bodyStr);
            if ("stations" !in j || j["stations"].type != JSONType.array) return outRows;
            foreach (ref st; j["stations"].array) {
                GuiStationRow r;
                if ("station_id" in st && st["station_id"].type == JSONType.string) r.stationId = st["station_id"].str;
                if ("alias" in st && st["alias"].type == JSONType.string) r.aliasName = st["alias"].str;
                if ("endpoint_url" in st && st["endpoint_url"].type == JSONType.string) r.endpointUrl = st["endpoint_url"].str;
                if ("reachable" in st) r.reachable = (st["reachable"].type == JSONType.true_);
                if ("blocks_count" in st && st["blocks_count"].type == JSONType.integer) r.blocksCount = st["blocks_count"].integer;
                if ("tags_count" in st && st["tags_count"].type == JSONType.integer) r.tagsCount = st["tags_count"].integer;
                if ("is_default" in st) {
                    r.isDefault = (st["is_default"].type == JSONType.true_) ||
                                  (st["is_default"].type == JSONType.integer && st["is_default"].integer != 0);
                }
                outRows ~= r;
            }
        } catch (Throwable) {}
        return outRows;
    }

    bool stationAction(string action, string aliasName, string endpoint, string pin, out string msgOut) {
        msgOut = "";
        JSONValue req = parseJSON("{}");
        req["action"] = JSONValue(action);
        if (aliasName.length > 0) req["alias"]    = JSONValue(aliasName);
        if (endpoint.length > 0)  req["endpoint"] = JSONValue(endpoint);
        if (pin.length > 0)       req["pin"]      = JSONValue(pin);

        string bodyStr;
        if (!httpRequest("POST", "/api/stations", req.toString(), bodyStr, 2500)) {
            msgOut = "bobd on 127.0.0.1:12002 is unreachable.";
            return false;
        }
        try {
            auto j = parseJSON(bodyStr);
            bool ok = ("ok" in j && j["ok"].type == JSONType.true_);
            if ("display_text" in j && j["display_text"].type == JSONType.string) {
                msgOut = j["display_text"].str;
            } else if ("error" in j && j["error"].type == JSONType.string) {
                msgOut = j["error"].str;
            } else if (ok) {
                msgOut = format("[OK] %s %s", action, aliasName);
            } else {
                msgOut = bodyStr;
            }
            return ok;
        } catch (Throwable) {
            msgOut = bodyStr;
            return false;
        }
    }

    GuiFeedCard[] pollEventsSince(ref ulong lastSeq) {
        GuiFeedCard[] cards;
        string bodyStr;
        if (!httpRequest("GET", format("/api/events?since=%u", lastSeq), "", bodyStr, 300)) return cards;
        try {
            auto j = parseJSON(bodyStr);
            if ("latest_seq" in j && j["latest_seq"].type == JSONType.integer) {
                ulong lsq = cast(ulong)j["latest_seq"].integer;
                if (lastSeq == 0) {
                    // Seed cursor on startup without flooding historical events
                    lastSeq = lsq;
                    return cards;
                }
                lastSeq = lsq;
            }
            if ("events" in j && j["events"].type == JSONType.array) {
                foreach (ref ev; j["events"].array) {
                    GuiFeedCard c;
                    c.proactive = true;
                    c.ok        = true;
                    c.query     = ("kind" in ev && ev["kind"].type == JSONType.string) ? ("[" ~ ev["kind"].str ~ "]") : "[EVENT]";
                    c.reply     = ("display_text" in ev && ev["display_text"].type == JSONType.string) ? ev["display_text"].str : "";
                    c.spoken    = ("spoken_text" in ev && ev["spoken_text"].type == JSONType.string) ? ev["spoken_text"].str : "";
                    cards ~= c;
                }
            }
        } catch (Throwable) {}
        return cards;
    }

    bool updateAudioControls(string jsonPayload) {
        probeDesktopAudioOnce();
        string resp;
        bool ok = httpRequest("POST", "/api/audio", jsonPayload, resp, 400);
        try {
            auto j = parseJSON(jsonPayload);
            if (_hasWpctl && "unmute_boost_os_mic" in j && j["unmute_boost_os_mic"].type == JSONType.true_) {
                spawnProcess(["/usr/bin/wpctl", "set-mute", "@DEFAULT_AUDIO_SOURCE@", "0"], null, Config.none);
                spawnProcess(["/usr/bin/wpctl", "set-volume", "@DEFAULT_AUDIO_SOURCE@", "0.85"], null, Config.none);
            } else if (_hasWpctl && "mic_muted" in j) {
                bool m = (j["mic_muted"].type == JSONType.true_);
                spawnProcess(["/usr/bin/wpctl", "set-mute", "@DEFAULT_AUDIO_SOURCE@", m ? "1" : "0"],
                             null, Config.none);
            } else if (_hasWpctl && "toggle_mic" in j && j["toggle_mic"].type == JSONType.true_) {
                spawnProcess(["/usr/bin/wpctl", "set-mute", "@DEFAULT_AUDIO_SOURCE@", "toggle"],
                             null, Config.none);
            }
        } catch (Throwable) {}
        return ok;
    }

    bool setPreferredVoice(string voiceId) {
        JSONValue req = parseJSON("{}");
        req["voice"] = JSONValue(voiceId);
        string resp;
        return httpRequest("POST", "/api/voice", req.toString(), resp, 500);
    }

    /// Unlock or lock `bobd` directly over `/run/mech-bob/auth.sock` using kernel `SO_PEERCRED`
    bool unixAuthUnlock(out string messageOut) {
        messageOut = "";
        bool hasSsh = (environment.get("SSH_CONNECTION", "").strip().length > 0 ||
                       environment.get("SSH_CLIENT", "").strip().length > 0 ||
                       environment.get("SSH_TTY", "").strip().length > 0);
        JSONValue req = parseJSON("{}");
        req["op"]      = JSONValue("unlock");
        req["tier"]    = JSONValue("COMMAND");
        req["ttl_min"] = JSONValue(0);
        req["ssh_env"] = JSONValue(hasSsh);
        return sendAuthSockJson(req.toString(), messageOut);
    }

    private bool sendAuthSockJson(string reqJson, out string msgOut) {
        msgOut = "";
        if (_authSockPath.length == 0 || _authSockPath.length >= 104) {
            msgOut = "Invalid auth socket path.";
            return false;
        }
        int fd = socket(AF_UNIX, SOCK_STREAM, 0);
        if (fd < 0) {
            msgOut = "Failed to open AF_UNIX socket.";
            return false;
        }
        scope (exit) close(fd);

        timeval tv;
        tv.tv_sec  = 1;
        tv.tv_usec = 500_000;
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, cast(socklen_t)tv.sizeof);
        setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &tv, cast(socklen_t)tv.sizeof);

        sockaddr_un addr;
        memset(&addr, 0, addr.sizeof);
        addr.sun_family = AF_UNIX;
        for (size_t i = 0; i < _authSockPath.length && i + 1 < addr.sun_path.length; ++i) {
            addr.sun_path[i] = _authSockPath[i];
        }
        if (connect(fd, cast(const(sockaddr)*)&addr, cast(socklen_t)addr.sizeof) != 0) {
            msgOut = "Cannot connect to " ~ _authSockPath ~ " (check mech group membership or bobd status).";
            return false;
        }

        string line = reqJson ~ "\n";
        if (send(fd, line.ptr, line.length, 0) <= 0) {
            msgOut = "Failed to send auth request.";
            return false;
        }

        char[2048] rbuf = 0;
        ptrdiff_t nr = recv(fd, rbuf.ptr, rbuf.length - 1, 0);
        if (nr <= 0) {
            msgOut = "Empty response from auth.sock.";
            return false;
        }
        string raw = (cast(const(char)[])rbuf[0 .. cast(size_t)nr]).idup.strip();
        try {
            auto j = parseJSON(raw);
            bool ok = ("ok" in j && j["ok"].type == JSONType.true_);
            if ("message" in j && j["message"].type == JSONType.string) msgOut = j["message"].str;
            else msgOut = raw;
            return ok;
        } catch (Throwable) {
            msgOut = raw;
            return false;
        }
    }

    void openPortalUrl(string url) {
        if (url.length == 0) return;
        try {
            if (exists("/usr/bin/xdg-open")) {
                spawnProcess(["/usr/bin/xdg-open", url]);
            }
        } catch (Throwable) {}
    }

    void playTtsWavAsync(string audioUrlPath) {
        probeDesktopAudioOnce();
        if (_wavPlayerBin.length == 0 || audioUrlPath.length == 0) return;
        ubyte[] wavBytes;
        if (!httpGetBinary(audioUrlPath, wavBytes, 1500)) return;
        try {
            string xdg = environment.get("XDG_RUNTIME_DIR", "/tmp").strip();
            if (xdg.length == 0) xdg = "/tmp";
            string wavTmp = xdg ~ "/mech-bob-last-tts.wav";
            write(wavTmp, wavBytes);
            spawnProcess([_wavPlayerBin, wavTmp]);
        } catch (Throwable) {}
    }
}
