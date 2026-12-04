module cli_main;

// ============================================================================
// /usr/bin/mech-bob — Operator, Commissioning & Build-Time CLI Tool
// Commands:
//   mech-bob status
//   mech-bob diagnose [--json]
//   mech-bob ask "<utterance>"
//   mech-bob commission
//   mech-bob --build-cartridge <bob_base.sql> <out_bob_base.sqlite>
//   mech-bob --selftest
// ============================================================================

import core.stdc.stdio : printf, fprintf, stderr, stdout, fflush;
import core.thread : Thread;
import core.time : dur;
import std.conv : to;
import std.file : exists, remove;
import std.format : format;
import std.json;
import std.process : environment, execute, pipeProcess, Redirect, kill, wait;
import std.socket : TcpSocket, InternetAddress, SocketOptionLevel, SocketOption;
import std.string : strip, join, indexOf, splitLines, toLower, toUpper;

import bob.abi : cstrSlice, monoMs;
import bob.cartridge_db : BobCartridgeDb;
import bob.config : BobConfig, loadBobConfig, buildCliUsageText;
import bob.executive : BobExecutive;
import bob.phrase_vault : populateFullPhraseVault;
import bob.security : BobSecurityGate, sendUnixAuthCommand;
import bob.selftest : runBobSelfTest;
import bob.studio_bridge : StudioBridge, PairedStationResult, BobStudioManifest, StudioRpcResult, RemoteStationTelemetry;
import bob.voice_siri : computePcmRmsDbfsNogc;
import bob.web_console : BobWebConsole;

extern (C) void bob_tts_shutdown() @nogc nothrow;

private bool httpCallLocalBob(ushort port, string method, string path, string jsonBody, out string outResp) {
    outResp = "";
    try {
        scope sock = new TcpSocket();
        sock.setOption(SocketOptionLevel.SOCKET, SocketOption.RCVTIMEO, dur!"msecs"(1500));
        sock.setOption(SocketOptionLevel.SOCKET, SocketOption.SNDTIMEO, dur!"msecs"(1500));
        sock.connect(new InternetAddress("127.0.0.1", port));
        scope (exit) sock.close();

        string req = (method == "POST")
            ? format("POST %s HTTP/1.1\r\nHost: 127.0.0.1:%d\r\nContent-Type: application/json\r\nContent-Length: %d\r\nConnection: close\r\n\r\n%s",
                     path, port, jsonBody.length, jsonBody)
            : format("GET %s HTTP/1.1\r\nHost: 127.0.0.1:%d\r\nConnection: close\r\n\r\n", path, port);
        sock.send(cast(const(void)[])req);

        char[8192] buf;
        string raw;
        while (true) {
            ptrdiff_t n = sock.receive(buf[]);
            if (n <= 0) break;
            raw ~= buf[0 .. cast(size_t)n];
        }
        ptrdiff_t hdrEnd = raw.indexOf("\r\n\r\n");
        if (hdrEnd < 0) return false;
        outResp = raw[cast(size_t)(hdrEnd + 4) .. $];
        return outResp.length > 0;
    } catch (Throwable) {
        return false;
    }
}

private void printUsage() {
    string u = buildCliUsageText();
    printf("%.*s", cast(int)u.length, u.ptr);
}

int main(string[] args) {
    if (args.length < 2) {
        printUsage();
        return 1;
    }

    string cmd = args[1].strip();
    if (cmd == "--help" || cmd == "-h" || cmd == "help") {
        printUsage();
        return 0;
    }
    if (cmd == "--version" || cmd == "-v") {
        printf("mech-bob v0.7.4 [Goldmont SSE4.2 | Zero-LLM | Portable Magistrate, Siri Voice & GTK3 Deck]\n");
        return 0;
    }

    if (cmd == "gui") {
        import std.process : spawnProcess, wait;
        import std.file : thisExePath;
        import std.path : dirName, buildPath;
        string guiBin = "/usr/bin/mech-bob-gui";
        try {
            string sib = buildPath(dirName(thisExePath()), "mech-bob-gui");
            if (exists(sib)) guiBin = sib;
        } catch (Throwable) {}
        if (!exists(guiBin) && exists("/usr/lib/mech/mech-bob/mech-bob-gui")) {
            guiBin = "/usr/lib/mech/mech-bob/mech-bob-gui";
        }
        if (!exists(guiBin)) {
            fprintf(stderr, "mech-bob-gui binary not found at %.*s\n", cast(int)guiBin.length, guiBin.ptr);
            return 1;
        }
        string[] spawnArgs = [guiBin];
        if (args.length > 2) spawnArgs ~= args[2 .. $];
        try {
            auto pid = spawnProcess(spawnArgs);
            // If caller passed immediate IPC flags (--toggle/--minimized/--version/--help/--toggle-mic/--order-66), wait cleanly;
            // otherwise spawn detached desktop window and return 0!
            bool waitSync = false;
            foreach (a; args[2 .. $]) {
                string s = a.strip();
                if (s == "--version" || s == "-v" || s == "--help" || s == "-h" ||
                    s == "--toggle" || s == "--toggle-mic" || s == "--order-66" || s == "--deck") {
                    waitSync = true;
                }
            }
            if (waitSync) return wait(pid);
            return 0;
        } catch (Throwable e) {
            fprintf(stderr, "[GUI ERROR] %.*s\n", cast(int)e.msg.length, e.msg.ptr);
            return 1;
        }
    }

    // 1. Build-time Cartridge Compiler (`mech-bob --build-cartridge <bob_base.sql> <bob-base.sqlite>`)
    if (cmd == "--build-cartridge") {
        scope (exit) bob_tts_shutdown();
        if (args.length < 4) {
            fprintf(stderr, "Usage: mech-bob --build-cartridge <bob_base.sql> <out.sqlite>\n");
            return 1;
        }
        string sqlIn = args[2];
        string dbOut = args[3];
        if (!exists(sqlIn)) {
            fprintf(stderr, "[FAIL] Missing SQL input: %.*s\n", cast(int)sqlIn.length, sqlIn.ptr);
            return 1;
        }
        if (exists(dbOut)) remove(dbOut);
        if (exists(dbOut ~ "-wal")) remove(dbOut ~ "-wal");
        if (exists(dbOut ~ "-shm")) remove(dbOut ~ "-shm");

        auto db = new BobCartridgeDb();
        if (!db.openAndHydrate(dbOut, "", sqlIn)) {
            fprintf(stderr, "[FAIL] Failed to create SQLite cartridge %.*s\n", cast(int)dbOut.length, dbOut.ptr);
            return 1;
        }
        size_t nClips = populateFullPhraseVault(db);
        db.finalizeImmutableStarter();
        db.close();
        if (exists(dbOut ~ "-wal")) remove(dbOut ~ "-wal");
        if (exists(dbOut ~ "-shm")) remove(dbOut ~ "-shm");

        if (nClips < 280) {
            fprintf(stderr, "[FAIL] Phrase Vault seeded only %zu clips (expected >= 280)\n", nClips);
            return 1;
        }
        printf("[PASS] Built infused cartridge %.*s (%zu Piper neural Phrase Vault clips + 2 drive profiles + 8 persona nuggets)\n",
               cast(int)dbOut.length, dbOut.ptr, nClips);
        return 0;
    }

    // 2. Deterministic Self-Test (`mech-bob --selftest`)
    if (cmd == "--selftest") {
        scope (exit) bob_tts_shutdown();
        string srcPath = (args.length >= 3) ? args[2] : "/usr/share/mech/cartridges/bob-base.sqlite";
        if (!exists(srcPath) && exists("cartridges/bob_base.sql")) {
            srcPath = "cartridges/bob_base.sql";
        }
        return runBobSelfTest(srcPath);
    }

    BobConfig cfg = loadBobConfig();

    // 2a. Whisper initial_prompt helper (`mech-bob --whisper-prompt`)
    if (cmd == "--whisper-prompt") {
        auto db = new BobCartridgeDb();
        string fb = exists("cartridges/bob_base.sql") ? "cartridges/bob_base.sql" : "";
        string dbFile = exists(cfg.dbPath) ? cfg.dbPath : "/tmp/mech-bob-cli-ro.db";
        db.openAndHydrate(dbFile, cfg.starterCartridge, fb);
        scope (exit) db.close();
        string p = db.buildWhisperInitialPrompt();
        printf("%.*s\n", cast(int)p.length, p.ptr);
        return 0;
    }

    // 2a-ii. Multi-Station Magistrate Pairing & Registry CLI (`pair | stations | attach | detach | sync | unpair`)
    if (cmd == "pair") {
        if (args.length < 5) {
            fprintf(stderr, "Usage: mech-bob pair <alias> <host:port> --pin <6-digit>\n");
            return 1;
        }
        string aliasName = args[2].strip();
        string hostPort  = args[3].strip();
        string pin       = "";
        for (size_t i = 4; i < args.length; ++i) {
            if (args[i].strip() == "--pin" && i + 1 < args.length) {
                pin = args[++i].strip();
            } else if (pin.length == 0 && args[i].strip().length == 6) {
                pin = args[i].strip();
            }
        }
        if (pin.length != 6) {
            fprintf(stderr, "Usage: mech-bob pair <alias> <host:port> --pin <6-digit>\n");
            return 1;
        }

        JSONValue req = parseJSON("{}");
        req["action"]   = JSONValue("pair");
        req["alias"]    = JSONValue(aliasName);
        req["endpoint"] = JSONValue(hostPort);
        req["pin"]      = JSONValue(pin);
        string bodyStr;
        if (httpCallLocalBob(cfg.consolePort, "POST", "/api/stations", req.toString(), bodyStr)) {
            auto j = parseJSON(bodyStr);
            if ("ok" in j && j["ok"].type == JSONType.true_) {
                string sid = j["station_id"].str;
                string al  = j["alias"].str;
                string ep  = j["endpoint_url"].str;
                printf("[OK] Paired station '%.*s' (%.*s @ %.*s) — %lld BOB_CALLABLE blocks, %lld tags synced.\n",
                       cast(int)al.length, al.ptr, cast(int)sid.length, sid.ptr, cast(int)ep.length, ep.ptr,
                       j["blocks_count"].integer, j["tags_count"].integer);
                return 0;
            }
            string err = ("error" in j && j["error"].type == JSONType.string) ? j["error"].str : bodyStr;
            fprintf(stderr, "[PAIR FAILED] %.*s\n", cast(int)err.length, err.ptr);
            return 1;
        }

        // Direct fallback when bobd is offline
        PairedStationResult pr;
        if (!StudioBridge.pairStationWithPin(hostPort, pin, aliasName, "bob-magistrate", pr)) {
            fprintf(stderr, "[PAIR FAILED] %.*s\n", cast(int)pr.errorMsg.length, pr.errorMsg.ptr);
            return 1;
        }
        auto db = new BobCartridgeDb();
        string fb = exists("cartridges/bob_base.sql") ? "cartridges/bob_base.sql" : "";
        db.openAndHydrate(cfg.dbPath, cfg.starterCartridge, fb);
        scope (exit) db.close();
        if (!db.upsertPairedStudio(pr.stationId, pr.stationAlias, pr.endpointUrl, pr.hmacSecret, pr.manifestJson, cast(long)monoMs(), true)) {
            fprintf(stderr, "[PAIR FAILED] Could not persist paired station to %.*s\n", cast(int)cfg.dbPath.length, cfg.dbPath.ptr);
            return 1;
        }
        printf("[OK] Paired station '%.*s' (%.*s @ %.*s) — %zu BOB_CALLABLE blocks, %zu tags synced.\n",
               cast(int)pr.stationAlias.length, pr.stationAlias.ptr,
               cast(int)pr.stationId.length, pr.stationId.ptr,
               cast(int)pr.endpointUrl.length, pr.endpointUrl.ptr,
               pr.manifest.callableBlocks.length, pr.manifest.exposedGlobals.length);
        return 0;
    }

    if (cmd == "stations") {
        string bodyStr;
        if (httpCallLocalBob(cfg.consolePort, "GET", "/api/stations", "", bodyStr)) {
            auto j = parseJSON(bodyStr);
            auto arr = j["stations"].array;
            printf("%-14s %-22s %-26s %-10s %-8s %-6s %-8s\n",
                   "ALIAS".ptr, "STATION_ID".ptr, "ENDPOINT".ptr, "REACHABLE".ptr, "BLOCKS".ptr, "TAGS".ptr, "FOCUS".ptr);
            printf("----------------------------------------------------------------------------------------------------\n");
            foreach (ref st; arr) {
                string al  = st["alias"].str;
                string sid = st["station_id"].str;
                string ep  = st["endpoint_url"].str;
                bool rch   = st["reachable"].type == JSONType.true_;
                bool foc   = st["is_default"].type == JSONType.true_ ||
                             (st["is_default"].type == JSONType.integer && st["is_default"].integer != 0);
                printf("%-14.*s %-22.*s %-26.*s %-10s %-8lld %-6lld %-8s\n",
                       cast(int)al.length, al.ptr,
                       cast(int)sid.length, sid.ptr,
                       cast(int)ep.length, ep.ptr,
                       rch ? "ONLINE".ptr : "OFFLINE".ptr,
                       st["blocks_count"].integer,
                       st["tags_count"].integer,
                       foc ? "FOCUSED".ptr : "-".ptr);
            }
            return 0;
        }

        auto db = new BobCartridgeDb();
        string fb = exists("cartridges/bob_base.sql") ? "cartridges/bob_base.sql" : "";
        string dbFile = exists(cfg.dbPath) ? cfg.dbPath : "/tmp/mech-bob-cli-ro.db";
        db.openAndHydrate(dbFile, cfg.starterCartridge, fb);
        scope (exit) db.close();
        auto s = db.snapshot();
        printf("%-14s %-22s %-26s %-10s %-8s %-6s %-8s\n",
               "ALIAS".ptr, "STATION_ID".ptr, "ENDPOINT".ptr, "REACHABLE".ptr, "BLOCKS".ptr, "TAGS".ptr, "FOCUS".ptr);
        printf("----------------------------------------------------------------------------------------------------\n");
        for (size_t i = 0; i < s.numPairedStudios; ++i) {
            const auto ps = &s.pairedStudios[i];
            auto al  = cstrSlice(ps.aliasName.ptr, ps.aliasName.length);
            auto sid = cstrSlice(ps.stationId.ptr, ps.stationId.length);
            auto ep  = cstrSlice(ps.endpointUrl.ptr, ps.endpointUrl.length);
            auto sec = cstrSlice(ps.hmacSecret.ptr, ps.hmacSecret.length);
            RemoteStationTelemetry tel;
            bool rch = StudioBridge.pollRemoteTelemetry20Hz(ep.idup, sec.idup, "bob-magistrate", tel);
            printf("%-14.*s %-22.*s %-26.*s %-10s %-8u %-6u %-8s\n",
                   cast(int)al.length, al.ptr,
                   cast(int)sid.length, sid.ptr,
                   cast(int)ep.length, ep.ptr,
                   rch ? "ONLINE".ptr : "OFFLINE".ptr,
                   ps.callableCount,
                   ps.tagCount,
                   ps.isDefault ? "FOCUSED".ptr : "-".ptr);
        }
        return 0;
    }

    if (cmd == "attach" || cmd == "detach" || cmd == "sync" || cmd == "unpair") {
        string al = (args.length >= 3) ? args[2].strip() : "";
        if (cmd != "detach" && al.length == 0) {
            fprintf(stderr, "Usage: mech-bob %.*s <alias>\n", cast(int)cmd.length, cmd.ptr);
            return 1;
        }
        JSONValue req = parseJSON("{}");
        req["action"] = JSONValue(cmd);
        req["alias"]  = JSONValue(al);
        string bodyStr;
        if (httpCallLocalBob(cfg.consolePort, "POST", "/api/stations", req.toString(), bodyStr)) {
            auto j = parseJSON(bodyStr);
            bool ok = ("ok" in j && j["ok"].type == JSONType.true_);
            if ("display_text" in j && j["display_text"].type == JSONType.string) {
                string d = j["display_text"].str;
                printf("%.*s\n", cast(int)d.length, d.ptr);
            } else if (ok) {
                printf("[OK] %.*s %.*s\n", cast(int)cmd.length, cmd.ptr, cast(int)al.length, al.ptr);
            } else {
                string err = ("error" in j && j["error"].type == JSONType.string) ? j["error"].str : bodyStr;
                fprintf(stderr, "[FAIL] %.*s\n", cast(int)err.length, err.ptr);
            }
            return ok ? 0 : 1;
        }

        // Offline DB fallback
        auto db = new BobCartridgeDb();
        string fb = exists("cartridges/bob_base.sql") ? "cartridges/bob_base.sql" : "";
        db.openAndHydrate(cfg.dbPath, cfg.starterCartridge, fb);
        scope (exit) db.close();
        if (cmd == "detach") {
            db.setDefaultPairedStudio("");
            printf("[OK] Detached paired station focus.\n");
            return 0;
        }
        if (cmd == "attach") {
            bool ok = db.setDefaultPairedStudio(al);
            if (!ok) { fprintf(stderr, "[FAIL] Station not paired: %.*s\n", cast(int)al.length, al.ptr); return 1; }
            printf("[OK] Attached sticky focus to '%.*s'.\n", cast(int)al.length, al.ptr);
            return 0;
        }
        if (cmd == "unpair") {
            bool ok = db.removePairedStudio(al);
            if (!ok) { fprintf(stderr, "[FAIL] Station not paired: %.*s\n", cast(int)al.length, al.ptr); return 1; }
            printf("[OK] Unpaired station '%.*s'.\n", cast(int)al.length, al.ptr);
            return 0;
        }
        if (cmd == "sync") {
            auto s = db.snapshot();
            const auto ps = s.findPairedStudioByAlias(al);
            if (ps is null) { fprintf(stderr, "[FAIL] Station not paired: %.*s\n", cast(int)al.length, al.ptr); return 1; }
            BobStudioManifest mf;
            string rawJ;
            StudioRpcResult rpcRes;
            if (!StudioBridge.fetchRemoteManifest(
                    cstrSlice(ps.endpointUrl.ptr, ps.endpointUrl.length).idup,
                    cstrSlice(ps.hmacSecret.ptr, ps.hmacSecret.length).idup,
                    "bob-magistrate", mf, rawJ, rpcRes)) {
                fprintf(stderr, "[FAIL] Could not sync /api/bob/manifest from '%.*s'.\n", cast(int)al.length, al.ptr);
                return 1;
            }
            db.syncStationManifestJson(cstrSlice(ps.stationId.ptr, ps.stationId.length).idup,
                rawJ, 0L);
            printf("[OK] Synced '%.*s' (%zu blocks, %zu tags).\n",
                   cast(int)al.length, al.ptr, mf.callableBlocks.length, mf.exposedGlobals.length);
            return 0;
        }
    }

    if (cmd == "deck") {
        string wantAl  = (args.length >= 3) ? args[2].strip() : "";
        string wantMod = (args.length >= 4) ? args[3].strip().toUpper() : "";
        string resp;
        bool gotHttp = false;
        if (wantAl.length > 0 || wantMod.length > 0) {
            JSONValue req = parseJSON("{}");
            if (wantAl.length > 0)  req["station"] = JSONValue(wantAl);
            if (wantMod.length > 0) req["module"]  = JSONValue(wantMod);
            gotHttp = httpCallLocalBob(cfg.consolePort, "POST", "/api/deck/select", req.toString(), resp);
        } else {
            gotHttp = httpCallLocalBob(cfg.consolePort, "GET", "/api/deck", "", resp);
        }
        if (gotHttp) {
            auto j = parseJSON(resp);
            if ("ok" !in j || j["ok"].type != JSONType.true_) {
                string err = ("error" in j) ? j["error"].str : resp;
                fprintf(stderr, "[FAIL] %.*s\n", cast(int)err.length, err.ptr);
                return 1;
            }
            string stAl = j["active_station_alias"].str;
            string mod  = j["active_module"].str;
            string purl = j["studio_portal_url"].str;
            printf("=== MECH-BOB v0.7.4 COMMAND DECK (%.*s | %.*s | Portal: %.*s) ===\n",
                   cast(int)stAl.length, stAl.ptr, cast(int)mod.length, mod.ptr, cast(int)purl.length, purl.ptr);
            foreach (ref s; j["slots"].array) {
                long sn   = s["slot"].integer;
                string nm = s["name"].str;
                string ec = s["execution_class"].str;
                long mt   = s["min_tier"].integer;
                string ps = s["param_summary"].str;
                printf("  [%lld] %.*s (%.*s, L%lld) — %.*s\n",
                       sn, cast(int)nm.length, nm.ptr, cast(int)ec.length, ec.ptr, mt, cast(int)ps.length, ps.ptr);
            }
            return 0;
        }
        import bob.command_deck : DeckModuleTab, parseDeckModuleTabNogc, buildCommandDeckPageNogc, deckModuleLabel;
        auto db = new BobCartridgeDb();
        string fb = exists("cartridges/bob_base.sql") ? "cartridges/bob_base.sql" : "";
        string dbFile = exists(cfg.dbPath) ? cfg.dbPath : "/tmp/mech-bob-cli-ro.db";
        db.openAndHydrate(dbFile, cfg.starterCartridge, fb);
        scope (exit) db.close();
        DeckModuleTab mTab = DeckModuleTab.ALL;
        if (wantMod.length > 0) parseDeckModuleTabNogc(wantMod, mTab);
        auto pg = buildCommandDeckPageNogc(db.snapshot(), wantAl, mTab, 0);
        auto stSl = cstrSlice(pg.activeStationAlias.ptr, pg.activeStationAlias.length);
        auto puSl = cstrSlice(pg.studioPortalUrl.ptr, pg.studioPortalUrl.length);
        string mLbl = deckModuleLabel(pg.activeModule);
        printf("=== MECH-BOB v0.7.4 COMMAND DECK (%.*s | %.*s | Portal: %.*s) ===\n",
               cast(int)stSl.length, stSl.ptr, cast(int)mLbl.length, mLbl.ptr, cast(int)puSl.length, puSl.ptr);
        for (ubyte i = 0; i < pg.numSlots; ++i) {
            const auto sl = &pg.slots[i];
            auto nm = cstrSlice(sl.targetName.ptr, sl.targetName.length);
            auto ec = cstrSlice(sl.executionClass.ptr, sl.executionClass.length);
            auto ps = cstrSlice(sl.paramSummary.ptr, sl.paramSummary.length);
            printf("  [%u] %.*s (%.*s, L%u) — %.*s\n",
                   cast(uint)sl.slotNum, cast(int)nm.length, nm.ptr, cast(int)ec.length, ec.ptr,
                   cast(uint)sl.minTier, cast(int)ps.length, ps.ptr);
        }
        return 0;
    }

    // 2b. Physical-Terminal Security Gate CLI (`mech-bob unlock | lock | auth-status`)
    if (cmd == "unlock" || cmd == "lock" || cmd == "auth-status") {
        JSONValue req = parseJSON("{}");
        if (cmd == "lock") {
            req["op"] = JSONValue("lock");
        } else if (cmd == "auth-status") {
            req["op"] = JSONValue("status");
        } else {
            req["op"]   = JSONValue("unlock");
            string tier = "COMMAND";
            uint ttlMin = 0;
            string allowLan = "";
            uint beltpackTok = 0;

            for (size_t i = 2; i < args.length; ++i) {
                string a = args[i].strip();
                if (a == "--operator" || a == "-1") {
                    tier = "OPERATOR";
                } else if (a == "--command" || a == "-2") {
                    tier = "COMMAND";
                } else if (a == "--ttl-min" && i + 1 < args.length) {
                    try { ttlMin = args[++i].to!uint; } catch (Throwable) {}
                } else if (a == "--allow-lan-ip" && i + 1 < args.length) {
                    allowLan = args[++i].strip();
                } else if (a == "--beltpack" && i + 1 < args.length) {
                    try { beltpackTok = args[++i].to!uint; } catch (Throwable) {}
                }
            }
            bool hasSshEnv = (environment.get("SSH_CONNECTION", "").strip().length > 0 ||
                              environment.get("SSH_CLIENT", "").strip().length > 0 ||
                              environment.get("SSH_TTY", "").strip().length > 0);
            req["tier"]         = JSONValue(tier);
            req["ttl_min"]      = JSONValue(ttlMin);
            req["ssh_env"]      = JSONValue(hasSshEnv);
            req["allow_lan_ip"] = JSONValue(allowLan);
            req["beltpack"]     = JSONValue(beltpackTok);
        }

        string respJson, errMsg;
        if (!sendUnixAuthCommand(cfg.authSockPath, req.toString(), respJson, errMsg)) {
            fprintf(stderr, "[AUTH ERROR] %.*s\n", cast(int)errMsg.length, errMsg.ptr);
            return 1;
        }
        try {
            auto rj = parseJSON(respJson);
            bool ok = ("ok" in rj && rj["ok"].type == JSONType.true_);
            string msg = ("message" in rj && rj["message"].type == JSONType.string) ? rj["message"].str : respJson;
            if (ok) {
                printf("%.*s\n", cast(int)msg.length, msg.ptr);
                return 0;
            } else {
                fprintf(stderr, "%.*s\n", cast(int)msg.length, msg.ptr);
                return 1;
            }
        } catch (Throwable) {
            printf("%.*s\n", cast(int)respJson.length, respJson.ptr);
            return 1;
        }
    }

    // 2c. User-Session PipeWire Microphone & Siri Voice Engine CLI (`mech-bob mic [status|list|use|fix|test]`)
    if (cmd == "mic") {
        string sub = (args.length >= 3) ? args[2].strip().toLower() : "status";

        if (sub == "status") {
            string bodyStr;
            if (httpCallLocalBob(cfg.consolePort, "GET", "/api/status", "", bodyStr)) {
                auto j = parseJSON(bodyStr);
                bool vOn     = ("voice_online" in j && j["voice_online"].type == JSONType.true_);
                string vSt   = ("voice_state" in j && j["voice_state"].type == JSONType.string) ? j["voice_state"].str : "OFFLINE";
                string stt   = ("stt_engine" in j && j["stt_engine"].type == JSONType.string) ? j["stt_engine"].str : "pocketsphinx";
                string mSrc  = ("mic_source" in j && j["mic_source"].type == JSONType.string) ? j["mic_source"].str : "auto";
                bool mMuted  = ("mic_muted" in j && j["mic_muted"].type == JSONType.true_);
                long osPct   = ("os_mic_percent" in j && j["os_mic_percent"].type == JSONType.integer) ? j["os_mic_percent"].integer : 100;
                bool osMute  = ("os_mic_muted" in j && j["os_mic_muted"].type == JSONType.true_);
                double dbfs  = ("mic_rms_dbfs" in j)
                    ? (j["mic_rms_dbfs"].type == JSONType.float_ ? j["mic_rms_dbfs"].floating : cast(double)j["mic_rms_dbfs"].integer)
                    : -96.0;
                string back  = ("capture_backend" in j && j["capture_backend"].type == JSONType.string) ? j["capture_backend"].str : "none";
                string dev   = ("capture_device" in j && j["capture_device"].type == JSONType.string) ? j["capture_device"].str : "@DEFAULT_SOURCE@";

                printf("=== MECH-BOB v0.7.4 SIRI VOICE & PIPEWIRE MIC STATUS ===\n");
                printf("  Voice Daemon  : %s (%.*s)\n", vOn ? "ONLINE".ptr : "OFFLINE".ptr, cast(int)vSt.length, vSt.ptr);
                printf("  Active STT    : %.*s\n", cast(int)stt.length, stt.ptr);
                printf("  Input Policy  : %.*s [%s] (backend=%.*s, device=%.*s)\n",
                       cast(int)mSrc.length, mSrc.ptr,
                       mMuted ? "APP MUTED".ptr : "LIVE".ptr,
                       cast(int)back.length, back.ptr,
                       cast(int)dev.length, dev.ptr);
                printf("  OS Mic Volume : %lld%% [%s]\n", osPct, osMute ? "OS MUTED".ptr : "UNMUTED".ptr);
                printf("  Live Level    : %.1f dBFS\n", dbfs);
                if (osMute || osPct < 20) {
                    printf("  [WARN] OS microphone is muted or < 20%%! Run: mech-bob mic fix\n");
                }
                return 0;
            }
            // Fallback when bobd is offline: inspect wpctl directly
            printf("=== MECH-BOB v0.7.4 PIPEWIRE MIC STATUS (bobd offline) ===\n");
            if (exists("/usr/bin/wpctl")) {
                auto res = execute(["/usr/bin/wpctl", "get-volume", "@DEFAULT_AUDIO_SOURCE@"]);
                string o = res.output.strip();
                printf("  PipeWire Default Source : %.*s\n", cast(int)o.length, o.ptr);
            } else {
                printf("  PipeWire wpctl not found; install pipewire-bin or pulseaudio-utils.\n");
            }
            return 0;
        }

        if (sub == "list" || sub == "ls") {
            printf("=== MECH-BOB v0.7.4 AUDIO INPUT SOURCES ===\n");
            bool printed = false;
            if (exists("/usr/bin/pactl")) {
                auto r = execute(["/usr/bin/pactl", "list", "short", "sources"]);
                if (r.status == 0 && r.output.strip().length > 0) {
                    foreach (ln; r.output.splitLines()) {
                        string s = ln.strip();
                        if (s.length == 0) continue;
                        bool isMon = (s.indexOf(".monitor") >= 0);
                        printf("  %s %.*s\n", isMon ? "[MON]".ptr : "[MIC]".ptr, cast(int)s.length, s.ptr);
                        printed = true;
                    }
                }
            }
            if (!printed && exists("/usr/bin/wpctl")) {
                auto r = execute(["/usr/bin/wpctl", "status"]);
                if (r.status == 0) {
                    string o = r.output;
                    printf("%.*s\n", cast(int)o.length, o.ptr);
                    printed = true;
                }
            }
            if (!printed) {
                printf("  No PipeWire/PulseAudio source listing utility (pactl/wpctl) detected.\n");
            }
            return 0;
        }

        if (sub == "use" || sub == "source") {
            if (args.length < 4) {
                fprintf(stderr, "Usage: mech-bob mic use <auto|internal|bluetooth>\n");
                return 1;
            }
            string wantSrc = args[3].strip().toLower();
            if (wantSrc != "auto" && wantSrc != "internal" && wantSrc != "bluetooth") {
                fprintf(stderr, "Invalid mic source '%.*s'. Expected: auto, internal, or bluetooth.\n",
                        cast(int)wantSrc.length, wantSrc.ptr);
                return 1;
            }
            JSONValue req = parseJSON("{}");
            req["mic_source"] = JSONValue(wantSrc);
            req["mic_muted"]  = JSONValue(false);
            string bodyStr;
            if (httpCallLocalBob(cfg.consolePort, "POST", "/api/audio", req.toString(), bodyStr)) {
                printf("[OK] Microphone input policy set to '%.*s' (LIVE).\n",
                       cast(int)wantSrc.length, wantSrc.ptr);
                return 0;
            }
            fprintf(stderr, "[FAIL] bobd on 127.0.0.1:%u is offline.\n", cast(uint)cfg.consolePort);
            return 1;
        }

        if (sub == "fix" || sub == "boost" || sub == "unmute") {
            if (exists("/usr/bin/wpctl")) {
                execute(["/usr/bin/wpctl", "set-mute", "@DEFAULT_AUDIO_SOURCE@", "0"]);
                execute(["/usr/bin/wpctl", "set-volume", "@DEFAULT_AUDIO_SOURCE@", "0.85"]);
            } else if (exists("/usr/bin/pactl")) {
                execute(["/usr/bin/pactl", "set-source-mute", "@DEFAULT_SOURCE@", "0"]);
                execute(["/usr/bin/pactl", "set-source-volume", "@DEFAULT_SOURCE@", "85%"]);
            }
            string bodyStr;
            httpCallLocalBob(cfg.consolePort, "POST", "/api/audio",
                             `{"mic_muted":false,"unmute_boost_os_mic":true}`, bodyStr);
            printf("[OK] Unmuted @DEFAULT_AUDIO_SOURCE@ and boosted PipeWire capture volume to 85%%.\n");
            return 0;
        }

        if (sub == "test") {
            printf("=== MECH-BOB v0.7.4 LIVE MICROPHONE LEVEL METER (2.5s @ 16 kHz) ===\n");
            string initBody;
            bool voiceDaemonUp = false;
            string sttName = "pocketsphinx";
            if (httpCallLocalBob(cfg.consolePort, "GET", "/api/status", "", initBody)) {
                try {
                    auto j0 = parseJSON(initBody);
                    voiceDaemonUp = ("voice_online" in j0 && j0["voice_online"].type == JSONType.true_);
                    if ("stt_engine" in j0 && j0["stt_engine"].type == JSONType.string) sttName = j0["stt_engine"].str;
                } catch (Throwable) {}
            }

            float peakDbfs = -96.0f;
            if (voiceDaemonUp) {
                for (int step = 0; step < 25; ++step) {
                    string b;
                    float db = -96.0f;
                    string vSt = "LISTENING_WAKE";
                    if (httpCallLocalBob(cfg.consolePort, "GET", "/api/status", "", b)) {
                        try {
                            auto j = parseJSON(b);
                            if ("mic_rms_dbfs" in j) {
                                db = cast(float)(j["mic_rms_dbfs"].type == JSONType.float_
                                    ? j["mic_rms_dbfs"].floating : cast(double)j["mic_rms_dbfs"].integer);
                            }
                            if ("stt_engine" in j && j["stt_engine"].type == JSONType.string) sttName = j["stt_engine"].str;
                            if ("voice_state" in j && j["voice_state"].type == JSONType.string) vSt = j["voice_state"].str;
                        } catch (Throwable) {}
                    }
                    if (db > peakDbfs) peakDbfs = db;
                    int filled = cast(int)((db + 60.0f) * 20.0f / 60.0f);
                    if (filled < 0) filled = 0;
                    if (filled > 20) filled = 20;
                    char[20] bar = '.';
                    for (int k = 0; k < filled; ++k) bar[k] = '#';
                    printf("\r  [%.*s] %6.1f dBFS  |  STT: %.*s  |  State: %-16.*s",
                           20, bar.ptr, cast(double)db,
                           cast(int)sttName.length, sttName.ptr,
                           cast(int)vSt.length, vSt.ptr);
                    fflush(stdout);
                    Thread.sleep(dur!"msecs"(100));
                }
                printf("\n[DONE] Peak level: %.1f dBFS (active STT: %.*s)\n",
                       cast(double)peakDbfs, cast(int)sttName.length, sttName.ptr);
                return 0;
            }

            // Direct 16 kHz PipeWire/Pulse/ALSA capture probe when mech-bob-voice isn't running
            string[] capCmd;
            if (exists("/usr/bin/pw-cat")) {
                capCmd = ["/usr/bin/pw-cat", "--record", "--rate", "16000", "--channels", "1", "--format", "s16", "-"];
            } else if (exists("/usr/bin/parec")) {
                capCmd = ["/usr/bin/parec", "--rate=16000", "--channels=1", "--format=s16le", "--latency-msec=40"];
            } else if (exists("/usr/bin/arecord")) {
                capCmd = ["/usr/bin/arecord", "-q", "-r", "16000", "-c", "1", "-f", "S16_LE", "-t", "raw"];
            } else {
                fprintf(stderr, "[FAIL] No audio capture tool (pw-cat/parec/arecord) available.\n");
                return 1;
            }

            try {
                auto pipes = pipeProcess(capCmd, Redirect.stdout | Redirect.stderr);
                static void stopCapPid(typeof(pipes.pid) p) nothrow {
                    try { kill(p, 15); wait(p); } catch (Throwable) {}
                }
                scope (exit) stopCapPid(pipes.pid);
                short[1600] pcm;
                for (int step = 0; step < 25; ++step) {
                    auto rawSlice = pipes.stdout.rawRead((cast(ubyte*)pcm.ptr)[0 .. pcm.sizeof]);
                    if (rawSlice.length < 2) break;
                    size_t nSamp = rawSlice.length / 2;
                    float db = computePcmRmsDbfsNogc(pcm[0 .. nSamp]);
                    if (db > peakDbfs) peakDbfs = db;
                    int filled = cast(int)((db + 60.0f) * 20.0f / 60.0f);
                    if (filled < 0) filled = 0;
                    if (filled > 20) filled = 20;
                    char[20] bar = '.';
                    for (int k = 0; k < filled; ++k) bar[k] = '#';
                    printf("\r  [%.*s] %6.1f dBFS  |  STT: %.*s (direct PipeWire probe)",
                           20, bar.ptr, cast(double)db, cast(int)sttName.length, sttName.ptr);
                    fflush(stdout);
                }
                printf("\n[DONE] Peak level: %.1f dBFS\n", cast(double)peakDbfs);
                return 0;
            } catch (Throwable e) {
                fprintf(stderr, "\n[MIC TEST ERROR] %.*s\n", cast(int)e.msg.length, e.msg.ptr);
                return 1;
            }
        }

        fprintf(stderr, "Usage: mech-bob mic [status | list | use <auto|internal|bluetooth> | fix | test]\n");
        return 1;
    }

    // 3. `mech-bob status`
    if (cmd == "status") {
        string bodyStr;
        if (httpCallLocalBob(cfg.consolePort, "GET", "/api/status", "", bodyStr)) {
            auto j = parseJSON(bodyStr);
            string stTier = ("station_tier" in j && j["station_tier"].type == JSONType.string) ? j["station_tier"].str : "L0: LOCKED";
            bool unr      = ("clearance_unrestricted" in j && j["clearance_unrestricted"].type == JSONType.true_);
            long ttlSec   = ("clearance_ttl_sec" in j) ? j["clearance_ttl_sec"].integer : 0;
            bool vOnline  = ("voice_online" in j && j["voice_online"].type == JSONType.true_);
            string vState = ("voice_state" in j && j["voice_state"].type == JSONType.string) ? j["voice_state"].str : "OFFLINE";
            string sttEng = ("stt_engine" in j && j["stt_engine"].type == JSONType.string) ? j["stt_engine"].str : "pocketsphinx";
            long osPct    = ("os_mic_percent" in j && j["os_mic_percent"].type == JSONType.integer) ? j["os_mic_percent"].integer : 100;
            bool osMute   = ("os_mic_muted" in j && j["os_mic_muted"].type == JSONType.true_);
            bool shmMap   = ("shm_mapped" in j && j["shm_mapped"].type == JSONType.true_);
            long nPaired  = ("paired_stations_count" in j && j["paired_stations_count"].type == JSONType.integer) ? j["paired_stations_count"].integer : 0;
            string rcCode = ("root_cause_code" in j && j["root_cause_code"].type == JSONType.string) ? j["root_cause_code"].str : "NOMINAL";

            printf("mech-bob v%.*s — ONLINE (:12002)\n",
                   cast(int)j["version"].str.length, j["version"].str.ptr);
            if (unr) {
                printf("  Clearance Tier  : %.*s (unrestricted)\n",
                       cast(int)stTier.length, stTier.ptr);
            } else {
                printf("  Clearance Tier  : %.*s (TTL %llds)\n",
                       cast(int)stTier.length, stTier.ptr, ttlSec);
            }
            printf("  RSS Memory      : %.2f MB (budget < %.0f MB)\n",
                   j["rss_mb"].floating, j["rss_budget_mb"].floating);
            printf("  Phrase Vault    : %lld clips loaded\n", j["vault_clips"].integer);
            printf("  Siri Voice      : %s (STT=%.*s, state=%.*s, OS mic=%lld%%%s)\n",
                   vOnline ? "ONLINE".ptr : "OFFLINE".ptr,
                   cast(int)sttEng.length, sttEng.ptr,
                   cast(int)vState.length, vState.ptr,
                   osPct, osMute ? " MUTED".ptr : "".ptr);
            printf("  3-Gear ASR      : %s (Gear %lld)\n",
                   j["asr_ready"].type == JSONType.true_ ? "READY".ptr : "OFF".ptr,
                   j["asr_gear"].integer);
            if (!shmMap && (nPaired >= 1 || rcCode == "NO_SHARED_MEMORY" || rcCode == "SHM_UNMAPPED")) {
                printf("  Operating Mode  : Mode: MAGISTRATE | Health: NOMINAL (REMOTE, paired_stations=%lld)\n", nPaired);
            } else {
                printf("  Backplane & Bus : shm_mapped=%s ecat_bus_up=%s root_cause=%.*s\n",
                       shmMap ? "yes".ptr : "no".ptr,
                       j["ecat_bus_up"].type == JSONType.true_ ? "yes".ptr : "no".ptr,
                       cast(int)rcCode.length, rcCode.ptr);
            }
            return 0;
        }
        printf("mech-bob: daemon on 127.0.0.1:%u is currently offline.\n", cast(uint)cfg.consolePort);
        return 1;
    }

    // 4. `mech-bob diagnose [--json]`
    if (cmd == "diagnose") {
        bool wantJson = (args.length >= 3 && args[2] == "--json");
        string bodyStr;
        JSONValue j;
        if (httpCallLocalBob(cfg.consolePort, "GET", "/api/diagnose", "", bodyStr)) {
            j = parseJSON(bodyStr);
        } else {
            // Direct local read-only fallback if bobd is stopped
            auto db = new BobCartridgeDb();
            string fb = exists("cartridges/bob_base.sql") ? "cartridges/bob_base.sql" : "";
            string dbFile = exists(cfg.dbPath) ? cfg.dbPath : "/tmp/mech-bob-cli-ro.db";
            db.openAndHydrate(dbFile, cfg.starterCartridge, fb);
            scope (exit) db.close();
            auto st = new StudioBridge(cfg.studioHost, cfg.studioCorePort, cfg.studioWebappPort, cfg.studioToken, cfg.studioCredsPath, "/var/lib/mech/mech-bob/backups", cfg.studioBobTokenPath);
            auto sec = new BobSecurityGate(db, "", cfg.bootLocked);
            auto ex = new BobExecutive(db, st, cfg.shmPath, cfg.ecatIface, cfg.housekeepingCpu, sec);
            ex.pollProprioceptionTick(false);
            auto curProp = ex.proprioception();
            auto curDiag = ex.currentDiagnosis();
            j = BobWebConsole.buildDiagnoseJson(curProp, curDiag);
        }

        if (wantJson) {
            string js = j.toPrettyString();
            printf("%.*s\n", cast(int)js.length, js.ptr);
            return 0;
        }

        auto nic  = j["nic"];
        auto ecat = j["ethercat"];
        auto drv  = j["drive"];
        auto th   = j["thermal"];
        printf("=== MECH-BOB v0.2.1 CAUSAL HARDWARE DIAGNOSIS ===\n");
        printf("Severity / Rule : [%.*s] %.*s -> %.*s\n",
               cast(int)j["severity"].str.length, j["severity"].str.ptr,
               cast(int)j["primary_rule_id"].str.length, j["primary_rule_id"].str.ptr,
               cast(int)j["root_cause_code"].str.length, j["root_cause_code"].str.ptr);
        printf("Diagnosis       : %.*s\n",
               cast(int)j["plain_english"].str.length, j["plain_english"].str.ptr);
        printf("Remediation     : %.*s\n",
               cast(int)j["remediation_cmd"].str.length, j["remediation_cmd"].str.ptr);
        if (j["suppressed_downstream_alarms"].str.length > 0) {
            printf("Suppressed      : %.*s\n",
                   cast(int)j["suppressed_downstream_alarms"].str.length,
                   j["suppressed_downstream_alarms"].str.ptr);
        }
        if (j["drive_hardware_rule"].str.length > 0) {
            printf("ECR60 HW Rule   : %.*s\n",
                   cast(int)j["drive_hardware_rule"].str.length,
                   j["drive_hardware_rule"].str.ptr);
        }
        printf("--- Physical NIC (%.*s) ---\n", cast(int)nic["iface"].str.length, nic["iface"].str.ptr);
        printf("  carrier=%lld operstate=%.*s speed=%lld Mbps carrier_down_count=%lld (delta=%lld) rx_crc=%lld rx_err=%lld\n",
               nic["carrier"].integer,
               cast(int)nic["operstate"].str.length, nic["operstate"].str.ptr,
               nic["speed_mbps"].integer,
               nic["carrier_down_count"].integer,
               nic["carrier_down_delta"].integer,
               nic["rx_crc_errors"].integer,
               nic["rx_errors"].integer);
        printf("--- EtherCAT & CiA 402 Registers (/dev/shm/mech_gvl) ---\n");
        printf("  shm_mapped=%s BusUp=%s Slaves=%lld WKC=%lld/%lld Jitter=%.2f us\n",
               ecat["shm_mapped"].type == JSONType.true_ ? "true".ptr : "false".ptr,
               ecat["bus_up"].type == JSONType.true_ ? "true".ptr : "false".ptr,
               ecat["slave_count"].integer,
               ecat["wkc_actual"].integer, ecat["wkc_expected"].integer,
               ecat["cycle_jitter_us"].type == JSONType.float_ ? ecat["cycle_jitter_us"].floating : cast(double)ecat["cycle_jitter_us"].integer);
        printf("  Statusword=%.*s 0x603F=%.*s AxisFaultCode=%lld Enabled=%s Homed=%s Pos=%.4f\" CPU=%.1f C\n",
               cast(int)drv["statusword_hex"].str.length, drv["statusword_hex"].str.ptr,
               cast(int)drv["error_code_hex"].str.length, drv["error_code_hex"].str.ptr,
               drv["axis_fault_code"].integer,
               drv["axis_is_enabled"].type == JSONType.true_ ? "true".ptr : "false".ptr,
               drv["axis_is_homed"].type == JSONType.true_ ? "true".ptr : "false".ptr,
               drv["axis_actual_pos_in"].type == JSONType.float_ ? drv["axis_actual_pos_in"].floating : cast(double)drv["axis_actual_pos_in"].integer,
               th["cpu_temp_c"].type == JSONType.float_ ? th["cpu_temp_c"].floating : cast(double)th["cpu_temp_c"].integer);
        return 0;
    }

    // 5. `mech-bob ask "..."`
    if (cmd == "ask") {
        if (args.length < 3) {
            fprintf(stderr, "Usage: mech-bob ask \"<question or command>\"\n");
            return 1;
        }
        string query = args[2 .. $].join(" ").strip();
        JSONValue req = parseJSON("{}");
        req["text"] = JSONValue(query);
        req["speaker_token"] = JSONValue(1);

        string bodyStr;
        if (httpCallLocalBob(cfg.consolePort, "POST", "/api/command", req.toString(), bodyStr)) {
            auto j = parseJSON(bodyStr);
            string st    = ("dialog_state" in j) ? j["dialog_state"].str : "IDLE";
            string disp  = ("display_text" in j) ? j["display_text"].str : (("reply" in j) ? j["reply"].str : bodyStr);
            string spk   = ("spoken_text" in j)  ? j["spoken_text"].str  : "";
            string badge = ("proof_badge" in j)  ? j["proof_badge"].str  : "";
            long elUs    = ("elapsed_us" in j)   ? j["elapsed_us"].integer : 0;
            printf("[B.O.B. | %.*s | eval=%lld us] %.*s\n",
                   cast(int)st.length, st.ptr, elUs, cast(int)disp.length, disp.ptr);
            if (spk.length > 0) {
                printf("  Spoken: \"%.*s\"\n", cast(int)spk.length, spk.ptr);
            }
            if (badge.length > 0) {
                printf("  Proof : %.*s\n", cast(int)badge.length, badge.ptr);
            }
            return ("ok" in j && j["ok"].type == JSONType.false_) ? 1 : 0;
        }

        // Offline fallback when daemon is not running
        auto db = new BobCartridgeDb();
        string fb = exists("cartridges/bob_base.sql") ? "cartridges/bob_base.sql" : "";
        string dbFile = exists(cfg.dbPath) ? cfg.dbPath : "/tmp/mech-bob-cli-ro.db";
        db.openAndHydrate(dbFile, cfg.starterCartridge, fb);
        scope (exit) db.close();
        auto st = new StudioBridge(cfg.studioHost, cfg.studioCorePort, cfg.studioWebappPort, cfg.studioToken, cfg.studioCredsPath, "/var/lib/mech/mech-bob/backups", cfg.studioBobTokenPath);
        auto sec = new BobSecurityGate(db, "", cfg.bootLocked);
        auto ex = new BobExecutive(db, st, cfg.shmPath, cfg.ecatIface, cfg.housekeepingCpu, sec);
        ex.syncManifestNow(0, true);
        ex.pollProprioceptionTick(false);
        auto r = ex.processOperatorInput(query, 1);
        auto disp = cstrSlice(r.replyText.ptr, r.replyText.length);
        auto spk  = cstrSlice(r.spokenText.ptr, r.spokenText.length);
        auto dst  = cstrSlice(r.dialogState.ptr, r.dialogState.length);
        auto bdg  = cstrSlice(r.proofBadge.ptr, r.proofBadge.length);
        printf("[B.O.B. local | %.*s | eval=%llu us] %.*s\n",
               cast(int)dst.length, dst.ptr, cast(ulong)r.elapsedUs, cast(int)disp.length, disp.ptr);
        if (spk.length > 0) {
            printf("  Spoken: \"%.*s\"\n", cast(int)spk.length, spk.ptr);
        }
        if (bdg.length > 0) {
            printf("  Proof : %.*s\n", cast(int)bdg.length, bdg.ptr);
        }
        return r.ok ? 0 : 1;
    }

    // 5b. `mech-bob nugget {list|add|remove}`
    if (cmd == "nugget") {
        if (args.length < 3) {
            fprintf(stderr, "Usage: mech-bob nugget {list | add \"<triggers>\" \"<reply>\" [--fault-aware] | remove <id>}\n");
            return 1;
        }
        string sub = args[2].strip().toLower();
        if (sub == "list") {
            string bodyStr;
            if (httpCallLocalBob(cfg.consolePort, "GET", "/api/nuggets", "", bodyStr)) {
                auto j = parseJSON(bodyStr);
                printf("=== MECH-BOB v0.2.1 PERSONA NUGGETS (%lld total) ===\n", j["count"].integer);
                foreach (n; j["nuggets"].array) {
                    string src = n["source_tag"].str;
                    string trg = n["trigger_patterns"].str;
                    string spk = n["spoken_nominal"].str;
                    bool fa    = n["append_fault_tail"].type == JSONType.true_;
                    bool usr   = n["is_user_defined"].type == JSONType.true_;
                    printf("  #%lld [%.*s%s%s]\n    Triggers: %.*s\n    Spoken  : \"%.*s\"\n",
                           n["id"].integer,
                           cast(int)src.length, src.ptr,
                           usr ? " | USER".ptr : "".ptr,
                           fa  ? " | FAULT-AWARE".ptr : "".ptr,
                           cast(int)trg.length, trg.ptr,
                           cast(int)spk.length, spk.ptr);
                }
                return 0;
            }
            auto db = new BobCartridgeDb();
            string fb = exists("cartridges/bob_base.sql") ? "cartridges/bob_base.sql" : "";
            string dbFile = exists(cfg.dbPath) ? cfg.dbPath : "/tmp/mech-bob-cli-ro.db";
            db.openAndHydrate(dbFile, cfg.starterCartridge, fb);
            scope (exit) db.close();
            auto s = db.snapshot();
            printf("=== MECH-BOB v0.2.1 PERSONA NUGGETS (%zu total, local) ===\n", s.numNuggets);
            foreach (i; 0 .. s.numNuggets) {
                auto n = &s.nuggets[i];
                auto src = cstrSlice(n.sourceTag.ptr, n.sourceTag.length);
                auto trg = cstrSlice(n.triggerPatterns.ptr, n.triggerPatterns.length);
                auto spk = cstrSlice(n.spokenNominal.ptr, n.spokenNominal.length);
                printf("  #%d [%.*s%s%s]\n    Triggers: %.*s\n    Spoken  : \"%.*s\"\n",
                       n.id, cast(int)src.length, src.ptr,
                       n.isUserDefined ? " | USER".ptr : "".ptr,
                       n.appendFaultTail ? " | FAULT-AWARE".ptr : "".ptr,
                       cast(int)trg.length, trg.ptr,
                       cast(int)spk.length, spk.ptr);
            }
            return 0;
        }

        if (sub == "add") {
            if (args.length < 5) {
                fprintf(stderr, "Usage: mech-bob nugget add \"<pipe_triggers>\" \"<spoken_reply>\" [--fault-aware]\n");
                return 1;
            }
            string trigs = args[3].strip();
            string spk   = args[4].strip();
            bool faultAw = false;
            foreach (extra; args[5 .. $]) {
                if (extra == "--fault-aware") faultAw = true;
            }
            JSONValue req = parseJSON("{}");
            req["action"]            = JSONValue("add");
            req["triggers"]          = JSONValue(trigs);
            req["spoken_nominal"]    = JSONValue(spk);
            req["append_fault_tail"] = JSONValue(faultAw);

            string bodyStr;
            if (httpCallLocalBob(cfg.consolePort, "POST", "/api/nuggets", req.toString(), bodyStr)) {
                auto j = parseJSON(bodyStr);
                if ("ok" in j && j["ok"].type == JSONType.true_) {
                    printf("[OK] Added persona nugget #%lld (%s)\n",
                           j["id"].integer, faultAw ? "fault-aware".ptr : "static".ptr);
                    return 0;
                }
            }
            auto db = new BobCartridgeDb();
            string fb = exists("cartridges/bob_base.sql") ? "cartridges/bob_base.sql" : "";
            db.openAndHydrate(cfg.dbPath, cfg.starterCartridge, fb);
            scope (exit) db.close();
            int id = db.addPersonaNugget(trigs, spk, "CLI operator nugget", faultAw, "user", true);
            if (id <= 0) {
                fprintf(stderr, "[FAIL] Could not persist nugget to %.*s\n", cast(int)cfg.dbPath.length, cfg.dbPath.ptr);
                return 1;
            }
            printf("[OK] Added persona nugget #%d (%s)\n", id, faultAw ? "fault-aware".ptr : "static".ptr);
            return 0;
        }

        if (sub == "remove" || sub == "rm" || sub == "del") {
            if (args.length < 4) {
                fprintf(stderr, "Usage: mech-bob nugget remove <id>\n");
                return 1;
            }
            int id = args[3].strip().to!int;
            JSONValue req = parseJSON("{}");
            req["action"] = JSONValue("remove");
            req["id"]     = JSONValue(id);

            string bodyStr;
            if (httpCallLocalBob(cfg.consolePort, "POST", "/api/nuggets", req.toString(), bodyStr)) {
                auto j = parseJSON(bodyStr);
                if ("ok" in j && j["ok"].type == JSONType.true_) {
                    printf("[OK] Removed persona nugget #%d\n", id);
                    return 0;
                }
            }
            auto db = new BobCartridgeDb();
            string fb = exists("cartridges/bob_base.sql") ? "cartridges/bob_base.sql" : "";
            db.openAndHydrate(cfg.dbPath, cfg.starterCartridge, fb);
            scope (exit) db.close();
            if (!db.removePersonaNugget(id)) {
                fprintf(stderr, "[FAIL] Nugget #%d not found.\n", id);
                return 1;
            }
            printf("[OK] Removed persona nugget #%d\n", id);
            return 0;
        }

        fprintf(stderr, "Unknown nugget subcommand '%.*s'. Use list, add, or remove.\n", cast(int)sub.length, sub.ptr);
        return 1;
    }

    // 5b. `mech-bob rule {list|add|pause|resume|remove}`
    if (cmd == "rule" || cmd == "rules") {
        string sub = (args.length >= 3) ? args[2].strip().toLower() : "list";
        if (sub == "list" || sub == "ls") {
            string bodyStr;
            if (httpCallLocalBob(cfg.consolePort, "GET", "/api/rules", "", bodyStr)) {
                auto j = parseJSON(bodyStr);
                printf("=== MECH-BOB v0.3.0 STANDING WHEN->DO RULES (%lld total) ===\n", j["count"].integer);
                foreach (ref r; j["rules"].array) {
                    string raw = r["raw_source"].str;
                    string lhs = r["lhs_source"].str;
                    string op  = r["cmp_op"].str;
                    bool en    = (r["enabled"].type == JSONType.true_);
                    printf("  #%lld [%s | fires=%lld | hold=%lld ms] %.*s (%.*s %.*s %.4g)\n",
                           r["id"].integer, en ? "ARMED".ptr : "PAUSED".ptr,
                           r["fire_count"].integer, r["hold_ms"].integer,
                           cast(int)raw.length, raw.ptr,
                           cast(int)lhs.length, lhs.ptr,
                           cast(int)op.length,  op.ptr,
                           r["rhs_val"].type == JSONType.float_ ? r["rhs_val"].floating : cast(double)r["rhs_val"].integer);
                }
                return 0;
            }
            fprintf(stderr, "bobd on 127.0.0.1:%u is offline.\n", cast(uint)cfg.consolePort);
            return 1;
        }
        if (sub == "add") {
            if (args.length < 4) {
                fprintf(stderr, "Usage: mech-bob rule add \"when <condition>, <action>\"\n");
                return 1;
            }
            string rText = args[3 .. $].join(" ").strip();
            JSONValue req = parseJSON("{}");
            req["action"] = JSONValue("add");
            req["text"]   = JSONValue(rText);
            string bodyStr;
            if (httpCallLocalBob(cfg.consolePort, "POST", "/api/rules", req.toString(), bodyStr)) {
                auto j = parseJSON(bodyStr);
                string disp = ("display_text" in j) ? j["display_text"].str : bodyStr;
                printf("%.*s\n", cast(int)disp.length, disp.ptr);
                return ("ok" in j && j["ok"].type == JSONType.true_) ? 0 : 1;
            }
            return 1;
        }
        if (sub == "pause" || sub == "resume" || sub == "remove" || sub == "del" || sub == "rm") {
            if (args.length < 4) {
                fprintf(stderr, "Usage: mech-bob rule %.*s <id>\n", cast(int)sub.length, sub.ptr);
                return 1;
            }
            int id = args[3].strip().to!int;
            string act = (sub == "del" || sub == "rm") ? "remove" : sub;
            JSONValue req = parseJSON("{}");
            req["action"] = JSONValue(act);
            req["id"]     = JSONValue(id);
            string bodyStr;
            if (httpCallLocalBob(cfg.consolePort, "POST", "/api/rules", req.toString(), bodyStr)) {
                auto j = parseJSON(bodyStr);
                bool ok = ("ok" in j && j["ok"].type == JSONType.true_);
                printf("[%s] Rule #%d -> %.*s\n", ok ? "OK".ptr : "FAIL".ptr, id, cast(int)act.length, act.ptr);
                return ok ? 0 : 1;
            }
            return 1;
        }
        fprintf(stderr, "Unknown rule subcommand '%.*s'. Use list, add, pause, resume, or remove.\n", cast(int)sub.length, sub.ptr);
        return 1;
    }

    // 5c. `mech-bob maneuver {list|run|abort|remove}`
    if (cmd == "maneuver" || cmd == "maneuvers") {
        string sub = (args.length >= 3) ? args[2].strip().toLower() : "list";
        if (sub == "list" || sub == "ls") {
            string bodyStr;
            if (httpCallLocalBob(cfg.consolePort, "GET", "/api/maneuvers", "", bodyStr)) {
                auto j = parseJSON(bodyStr);
                printf("=== MECH-BOB v0.3.0 TACTICAL MANEUVERS & PROTOCOLS (%lld total) ===\n", j["count"].integer);
                foreach (ref m; j["maneuvers"].array) {
                    string dn  = m["display_name"].str;
                    string dsc = m["description"].str;
                    bool usr   = (m["is_user_defined"].type == JSONType.true_);
                    printf("  - %.*s [%s | %lld steps]: %.*s\n",
                           cast(int)dn.length, dn.ptr,
                           usr ? "USER".ptr : "FACTORY".ptr,
                           m["step_count"].integer,
                           cast(int)dsc.length, dsc.ptr);
                }
                return 0;
            }
            fprintf(stderr, "bobd on 127.0.0.1:%u is offline.\n", cast(uint)cfg.consolePort);
            return 1;
        }
        if (sub == "abort" || sub == "stop") {
            JSONValue req = parseJSON(`{"action":"abort"}`);
            string bodyStr;
            if (httpCallLocalBob(cfg.consolePort, "POST", "/api/maneuvers", req.toString(), bodyStr)) {
                auto j = parseJSON(bodyStr);
                string disp = ("display_text" in j) ? j["display_text"].str : bodyStr;
                printf("%.*s\n", cast(int)disp.length, disp.ptr);
                return 0;
            }
            return 1;
        }
        if (sub == "run" || sub == "remove") {
            if (args.length < 4) {
                fprintf(stderr, "Usage: mech-bob maneuver %.*s \"<name>\"\n", cast(int)sub.length, sub.ptr);
                return 1;
            }
            string mname = args[3 .. $].join(" ").strip();
            JSONValue req = parseJSON("{}");
            req["action"] = JSONValue(sub);
            req["name"]   = JSONValue(mname);
            string bodyStr;
            if (httpCallLocalBob(cfg.consolePort, "POST", "/api/maneuvers", req.toString(), bodyStr)) {
                auto j = parseJSON(bodyStr);
                if ("display_text" in j) {
                    string disp = j["display_text"].str;
                    printf("%.*s\n", cast(int)disp.length, disp.ptr);
                } else {
                    printf("%.*s\n", cast(int)bodyStr.length, bodyStr.ptr);
                }
                return ("ok" in j && j["ok"].type == JSONType.true_) ? 0 : 1;
            }
            return 1;
        }
        fprintf(stderr, "Unknown maneuver subcommand '%.*s'. Use list, run, abort, or remove.\n", cast(int)sub.length, sub.ptr);
        return 1;
    }

    // 5d. `mech-bob history`, `mech-bob baselines`, `mech-bob weather [set-station <ICAO>]`
    if (cmd == "history" || cmd == "baselines" || cmd == "weather") {
        string askCmd;
        if (cmd == "history") {
            askCmd = "recent events";
        } else if (cmd == "baselines") {
            askCmd = "how are baselines";
        } else {
            if (args.length >= 4 && (args[2].strip().toLower() == "set-station" || args[2].strip().toLower() == "set")) {
                string icao = args[3].strip();
                askCmd = "set weather station to " ~ icao;
            } else {
                askCmd = "what is the weather";
            }
        }
        JSONValue req = parseJSON("{}");
        req["text"] = JSONValue(askCmd);
        string bodyStr;
        if (httpCallLocalBob(cfg.consolePort, "POST", "/api/command", req.toString(), bodyStr)) {
            auto j = parseJSON(bodyStr);
            string disp = ("display_text" in j) ? j["display_text"].str : bodyStr;
            printf("%.*s\n", cast(int)disp.length, disp.ptr);
            return ("ok" in j && j["ok"].type == JSONType.true_) ? 0 : 1;
        }
        fprintf(stderr, "bobd on 127.0.0.1:%u is offline.\n", cast(uint)cfg.consolePort);
        return 1;
    }

    // 5e. `mech-bob skills [--refresh]`
    if (cmd == "skills") {
        bool wantRefresh = (args.length >= 3 && (args[2].strip().toLower() == "--refresh" || args[2].strip().toLower() == "refresh"));
        string bodyStr;
        if (wantRefresh) {
            JSONValue req = parseJSON(`{"text":"refresh studio manifest"}`);
            if (httpCallLocalBob(cfg.consolePort, "POST", "/api/command", req.toString(), bodyStr)) {
                auto j = parseJSON(bodyStr);
                string disp = ("display_text" in j) ? j["display_text"].str : bodyStr;
                printf("%.*s\n", cast(int)disp.length, disp.ptr);
                return ("ok" in j && j["ok"].type == JSONType.true_) ? 0 : 1;
            }
        } else if (httpCallLocalBob(cfg.consolePort, "GET", "/api/memory", "", bodyStr)) {
            auto j = parseJSON(bodyStr);
            long nBlk = ("callable_blocks_count" in j) ? j["callable_blocks_count"].integer : 0;
            long nGlb = ("exposed_globals_count" in j) ? j["exposed_globals_count"].integer : 0;
            printf("=== MECH-BOB v0.7.4 EXPOSED STUDIO SKILLS & GLOBALS (blocks=%lld, globals=%lld) ===\n", nBlk, nGlb);
            if ("callable_blocks" in j && j["callable_blocks"].type == JSONType.array) {
                foreach (ref b; j["callable_blocks"].array) {
                    string nm  = b["name"].str;
                    string fam = b["family"].str;
                    string al  = b["bob_spoken_alias"].str;
                    long minT  = b["bob_min_tier"].integer;
                    bool reqC  = b["bob_require_confirm"].type == JSONType.true_;
                    printf("  [BLOCK] %.*s.%.*s (min_tier=L%lld, confirm=%s, alias='%.*s')\n",
                           cast(int)fam.length, fam.ptr, cast(int)nm.length, nm.ptr,
                           minT, reqC ? "yes".ptr : "no".ptr,
                           cast(int)al.length, al.ptr);
                }
            }
            if ("exposed_globals" in j && j["exposed_globals"].type == JSONType.array) {
                foreach (ref g; j["exposed_globals"].array) {
                    string ky  = g["key"].str;
                    string ex  = g["bob_exposure"].str;
                    long minT  = g["bob_min_tier"].integer;
                    string lv  = g["live_value"].str;
                    printf("  [GLOBAL] %.*s [%.*s | min_tier=L%lld] = %.*s\n",
                           cast(int)ky.length, ky.ptr, cast(int)ex.length, ex.ptr,
                           minT, cast(int)lv.length, lv.ptr);
                }
            }
            return 0;
        }
        // Direct StudioBridge manifest fallback if bobd is offline
        auto st = new StudioBridge(cfg.studioHost, cfg.studioCorePort, cfg.studioWebappPort, cfg.studioToken, cfg.studioCredsPath, "/var/lib/mech/mech-bob/backups", cfg.studioBobTokenPath);
        if (st.syncBobManifest(0, true)) {
            auto mf = st.manifestSnapshot();
            printf("=== MECH-BOB v0.7.4 EXPOSED STUDIO SKILLS (direct :%u/api/bob/manifest, schema_gen=%u) ===\n",
                   cast(uint)cfg.studioCorePort, mf.schemaGen);
            foreach (ref b; mf.callableBlocks) {
                printf("  [BLOCK] %.*s.%.*s (min_tier=L%d, confirm=%s, alias='%.*s')\n",
                       cast(int)b.family.length, b.family.ptr, cast(int)b.name.length, b.name.ptr,
                       b.bobMinTier, b.bobRequireConfirm ? "yes".ptr : "no".ptr,
                       cast(int)b.bobSpokenAlias.length, b.bobSpokenAlias.ptr);
            }
            foreach (ref g; mf.exposedGlobals) {
                printf("  [GLOBAL] %.*s [%.*s | min_tier=L%d] = %.*s\n",
                       cast(int)g.key.length, g.key.ptr, cast(int)g.bobExposure.length, g.bobExposure.ptr,
                       g.bobMinTier, cast(int)g.liveValStr.length, g.liveValStr.ptr);
            }
            return 0;
        }
        fprintf(stderr, "Neither bobd (127.0.0.1:%u) nor Mech-Studio /api/bob/manifest (127.0.0.1:%u) is reachable.\n",
                cast(uint)cfg.consolePort, cast(uint)cfg.studioCorePort);
        return 1;
    }

    // 6. `mech-bob commission`
    if (cmd == "commission") {
        auto db = new BobCartridgeDb();
        string fb = exists("cartridges/bob_base.sql") ? "cartridges/bob_base.sql" : "";
        string dbFile = exists(cfg.dbPath) ? cfg.dbPath : "/tmp/mech-bob-cli-ro.db";
        db.openAndHydrate(dbFile, cfg.starterCartridge, fb);
        scope (exit) db.close();
        auto snap = db.snapshot();

        printf("=== MECH-BOB v0.3.0 DRIVE & CALIBRATION COMMISSIONING BRIEF ===\n");
        printf("Infused KB: %zu drives | %zu registers | %zu fault codes | %zu wiring notes | %zu checklist steps\n",
               snap.numDrives, snap.numRegisters, snap.numFaultCodes, snap.numWiring, snap.numChecklists);
        foreach (i; 0 .. snap.numDrives) {
            auto d = &snap.drives[i];
            auto id  = cstrSlice(d.driveId.ptr, d.driveId.length);
            auto mod = cstrSlice(d.modelName.ptr, d.modelName.length);
            auto cur = cstrSlice(d.peakCurrentObj.ptr, d.peakCurrentObj.length);
            auto pdo = cstrSlice(d.rxpdoAlignmentRule.ptr, d.rxpdoAlignmentRule.length);
            auto pwr = cstrSlice(d.powerCycleLatchRule.ptr, d.powerCycleLatchRule.length);
            auto nic = cstrSlice(d.nicTuningRule.ptr, d.nicTuningRule.length);
            printf("\n[%.*s] %.*s\n", cast(int)id.length, id.ptr, cast(int)mod.length, mod.ptr);
            printf("  Peak Current : %.*s\n", cast(int)cur.length, cur.ptr);
            printf("  PDO Rule     : %.*s\n", cast(int)pdo.length, pdo.ptr);
            printf("  Latch Rule   : %.*s\n", cast(int)pwr.length, pwr.ptr);
            printf("  NIC Rule     : %.*s\n", cast(int)nic.length, nic.ptr);
            printf("  Ordered Bring-Up Steps:\n");
            foreach (k; 0 .. snap.numChecklists) {
                auto ck = &snap.checklists[k];
                if (cstrSlice(ck.driveId.ptr, ck.driveId.length) == id) {
                    auto ph  = cstrSlice(ck.phase.ptr, ck.phase.length);
                    auto ins = cstrSlice(ck.instruction.ptr, ck.instruction.length);
                    auto vrf = cstrSlice(ck.verifyTagOrCmd.ptr, ck.verifyTagOrCmd.length);
                    printf("    %d. [%.*s] %.*s (Verify: %.*s)\n",
                           ck.stepNum, cast(int)ph.length, ph.ptr,
                           cast(int)ins.length, ins.ptr, cast(int)vrf.length, vrf.ptr);
                }
            }
        }
        printf("\n2-Point Empirical Calibration Command:\n");
        printf("  mech-bob ask \"calibrate backstop point a 0 pulses at 0\"\n");
        printf("  mech-bob ask \"calibrate backstop point b 120000 pulses at 12\"\n");
        return 0;
    }

    printUsage();
    return 1;
}
