module bobd_main;

// ============================================================================
// /usr/lib/mech/mech-bob/bobd — Symbolic Autonomous Executive & CVI Daemon
//   - Housekeeping CPU core affinity (CPU 0) & Nice 5 (zero RT interference)
//   - 512 KiB worker stacks, zero mlockall, RSS < 65 MB
//   - 20 ms :51998 Mech-Voice Aux loop + 10 Hz /sys & SHM causal monitor
//   - :12002 Dark-Mode Executive Console & JSON REST API
// ============================================================================

import core.atomic : atomicLoad, atomicStore, MemoryOrder;
import core.memory : GC;
import core.stdc.stdio : printf, fprintf, stderr, stdout, fflush;
import core.sys.posix.signal : signal, SIGINT, SIGTERM, SIGPIPE, SIG_IGN;
import core.thread : Thread;
import core.time : dur;

import std.file : exists;
import std.path : dirName, buildPath;
import std.string : toStringz;

import bob.abi : monoMs;
import bob.audio_edge : BobSpeechEngine, MechVoiceAuxBridge;
import bob.cartridge_db : BobCartridgeDb;
import bob.config : BobConfig, loadBobConfig;
import bob.executive : BobExecutive;
import bob.phrase_vault : PhraseVaultEngine;
import bob.security : BobSecurityGate;
import bob.selftest : runBobSelfTest;
import bob.studio_bridge : StudioBridge;
import bob.weather : BobWeatherService;
import bob.web_console : BobWebConsole;

extern (C) @nogc nothrow {
    int  bob_pin_housekeeping_cpu(int cpu_id, int nice_val);
    long bob_get_rss_kb();
    int  bob_tts_warmup(const(char)* voice_id);
    void bob_tts_shutdown();
}

private shared bool g_bobd_running = true;

extern (C) private void onBobdSignal(int) nothrow @nogc {
    atomicStore!(MemoryOrder.rel)(g_bobd_running, false);
}

int main(string[] args) {
    string confPath = "/etc/mech/bob.conf";
    bool runSelfTest = false;

    for (size_t i = 1; i < args.length; ++i) {
        if (args[i] == "--selftest") {
            runSelfTest = true;
        } else if (args[i] == "--config" && i + 1 < args.length) {
            confPath = args[++i];
        } else if (args[i] == "--version" || args[i] == "-v") {
            printf("mech-bob (bobd) v0.7.4 [Goldmont SSE4.2 | Zero-LLM | Portable Magistrate & Siri PipeWire Voice]\n");
            return 0;
        }
    }

    if (runSelfTest) {
        scope (exit) bob_tts_shutdown();
        string starter = "/usr/share/mech/cartridges/bob-base.sqlite";
        if (!exists(starter) && exists("cartridges/bob_base.sql")) {
            starter = "cartridges/bob_base.sql";
        }
        return runBobSelfTest(starter);
    }

    signal(SIGINT,  &onBobdSignal);
    signal(SIGTERM, &onBobdSignal);
    signal(SIGPIPE, SIG_IGN);

    BobConfig cfg = loadBobConfig(confPath);
    if (!exists(cfg.shmPath) && cfg.housekeepingCpu == 0 && cfg.niceLevel == 5) {
        cfg.housekeepingCpu = -1;
        cfg.niceLevel       = 0;
    }
    if (cfg.housekeepingCpu >= 0) {
        bob_pin_housekeeping_cpu(cfg.housekeepingCpu, cfg.niceLevel);
    }

    string fallbackSql = exists("cartridges/bob_base.sql") ? "cartridges/bob_base.sql" : "";
    auto db = new BobCartridgeDb();
    if (!db.openAndHydrate(cfg.dbPath, cfg.starterCartridge, fallbackSql)) {
        fprintf(stderr, "[BOBD] FATAL: Failed to open/hydrate SQLite WAL cartridge at %.*s\n",
                cast(int)cfg.dbPath.length, cfg.dbPath.ptr);
        return 1;
    }
    scope (exit) db.close();

    PhraseVaultEngine vault;
    size_t nClips = vault.loadFromCartridge(db);

    auto studio = new StudioBridge(
        cfg.studioHost,
        cfg.studioCorePort,
        cfg.studioWebappPort,
        cfg.studioToken,
        cfg.studioCredsPath,
        "/var/lib/mech/mech-bob/backups",
        cfg.studioBobTokenPath
    );
    auto security = new BobSecurityGate(db, cfg.authSockPath, cfg.bootLocked);
    bool authSockUp = security.startServer();
    scope (exit) security.stopServer();

    auto exec = new BobExecutive(db, studio, cfg.shmPath, cfg.ecatIface, cfg.housekeepingCpu, security);
    exec.configureCommandDeck(cfg.autoPopDeck, cfg.consolePort);
    auto weatherSvc = new BobWeatherService(
        db, cfg.weatherStation, cfg.tempestUdpPort,
        cfg.housekeepingCpu, cfg.niceLevel, &g_bobd_running
    );
    exec.attachWeatherService(weatherSvc);
    weatherSvc.start();
    scope (exit) weatherSvc.stop();

    auto speech = new BobSpeechEngine(db);
    speech.configureWhisperAux(cfg.whisperAuxUrl, db);
    scope (exit) speech.shutdown();

    auto aux    = new MechVoiceAuxBridge(cfg.voiceAuxHost);
    scope (exit) aux.closeSockets();

    // Initial proprioceptive, manifest & causal pass before opening :12002
    exec.syncManifestNow(0, true);
    exec.pollProprioceptionTick(true);
    GC.collect();
    GC.minimize();

    auto web = new BobWebConsole(
        cfg.consoleBindHost,
        cfg.consolePort,
        db,
        exec,
        &vault,
        speech,
        aux,
        &g_bobd_running
    );
    if (!web.start()) {
        fprintf(stderr, "[BOBD] FATAL: Failed to bind Web Console on %.*s:%u\n",
                cast(int)cfg.consoleBindHost.length, cfg.consoleBindHost.ptr, cast(uint)cfg.consolePort);
        return 1;
    }
    scope (exit) {
        web.stop();
        bob_tts_shutdown();
    }

    // Wire proactive background callouts (WHEN->DO rules, GOAP watcher, Maneuvers) to :51998 AuxReturn when connected
    exec.setProactiveSpeakHook((string spk) {
        if (!aux.isConnected() || spk.length == 0) return;
        string msgCopy = spk;
        auto pushWorker = new Thread({
            short[] pcm48 = web.renderProactivePcm48k(msgCopy);
            if (pcm48.length > 0) aux.enqueuePcm48k(pcm48);
        }, 512 * 1024);
        pushWorker.isDaemon = true;
        pushWorker.start();
    });

    // Pre-warm preferred Piper Neural TTS voice ("alan" default) asynchronously on CPU 0
    string prefVoice = db.getPreferredVoice();
    auto ttsWarm = new Thread({
        bob_tts_warmup(prefVoice.toStringz());
    }, 512 * 1024);
    ttsWarm.isDaemon = true;
    ttsWarm.start();

    long rssKb = bob_get_rss_kb();
    string wSt = weatherSvc.configuredStation();
    string bootTierStr = cfg.bootLocked ? "L0_LOCKED" : "L2_COMMAND_UNRESTRICTED";
    printf("[BOBD] v0.7.4 ONLINE | CPU=%d Nice=%d | RSS=%.1f MB | Tier=%.*s (AuthSock=%s) | Voice=%.*s | Weather=%.*s | Vault=%zu clips | ASR=%s | Console=%.*s:%u | NIC=%.*s\n",
           cfg.housekeepingCpu, cfg.niceLevel, cast(double)rssKb / 1024.0,
           cast(int)bootTierStr.length, bootTierStr.ptr,
           authSockUp ? cfg.authSockPath.toStringz() : "OFF".ptr,
           cast(int)prefVoice.length, prefVoice.ptr,
           cast(int)wSt.length, wSt.ptr,
           nClips, speech.isReady() ? "3-Gear-OK".ptr : "OFF".ptr,
           cast(int)cfg.consoleBindHost.length, cfg.consoleBindHost.ptr, cast(uint)cfg.consolePort,
           cast(int)cfg.ecatIface.length, cfg.ecatIface.ptr);
    fflush(stdout);

    // Unified housekeeping event loop:
    //   - Every 20 ms (50 Hz) when Aux configured: :51998 AuxSend/AuxReturn & <20 ms barge-in mute
    //   - Every 50 ms (20 Hz): Standing WHEN->DO ECA rules + GOAP recovery watcher + Maneuvers
    //   - Every 100 ms (PLC SHM present) or 1000 ms (Magistrate tablet): proprioceptive causal walk
    //   - Every 1000 ms (1 Hz): BOB.* heartbeat publish + physical session/TTL lease watchdog
    bool hasShmLocal  = exists(cfg.shmPath);
    ulong lastPropMs  = monoMs();
    ulong lastOneHzMs = lastPropMs;
    ulong lastSup50ms = lastPropMs;
    while (atomicLoad!(MemoryOrder.acq)(g_bobd_running)) {
        ulong nowMsVal = monoMs();
        if (aux.isConfigured()) {
            aux.tick20ms(speech, exec, vault, nowMsVal);
        }

        ulong propPeriodMs = hasShmLocal ? 100UL : 1_000UL;
        if (nowMsVal >= lastPropMs + propPeriodMs) {
            lastPropMs   = nowMsVal;
            hasShmLocal  = exists(cfg.shmPath);
            bool pushOneHz = (nowMsVal >= lastOneHzMs + 1_000UL);
            if (pushOneHz) {
                lastOneHzMs = nowMsVal;
            }
            exec.pollProprioceptionTick(pushOneHz);
            if (pushOneHz) {
                security.tickWatchdog(nowMsVal);
            }
        }
        if (nowMsVal >= lastSup50ms + 50UL) { // 50 ms = 20 Hz
            lastSup50ms = nowMsVal;
            exec.tickSupervisory50ms(nowMsVal);
        }

        Thread.sleep(dur!"msecs"(aux.isConfigured() ? 20 : 50));
    }

    printf("[BOBD] Shutting down cleanly.\n");
    fflush(stdout);
    return 0;
}
