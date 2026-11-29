module bob.config;

// ============================================================================
// Mech-Bob v0.1.0 — FHS v1.2 Conffile Loader (/etc/mech/bob.conf)
// ============================================================================

import std.conv : to;
import std.file : exists, readText;
import std.process : environment;
import std.string : strip, splitLines, indexOf, toLower;

struct BobConfig {
    string dbPath             = "/var/lib/mech/mech-bob/bob.db";
    string starterCartridge   = "/usr/share/mech/cartridges/bob-base.sqlite";
    string fallbackSqlPath    = "";
    string shmPath            = "/dev/shm/mech_gvl";
    string ecatIface          = "auto";
    string studioHost         = "127.0.0.1";
    ushort studioCorePort     = 12000;
    ushort studioWebappPort   = 12001;
    string studioBobTokenPath = "/var/lib/mech/mech-studio/.bob_api_token";
    string studioToken        = "";
    string studioCredsPath    = "/etc/mech/studio-admin.credentials";
    string consoleBindHost    = "0.0.0.0";
    ushort consolePort        = 12002;
    string voiceAuxHost       = "none";
    string authSockPath       = "/run/mech-bob/auth.sock";
    string weatherStation     = "NONE";
    ushort tempestUdpPort     = 50222;
    int    housekeepingCpu    = 0;
    int    niceLevel          = 5;
}

private void applyKv(ref BobConfig cfg, string key, string val) {
    string k = key.strip();
    string v = val.strip();
    if (v.length >= 2 && ((v[0] == '"' && v[$ - 1] == '"') || (v[0] == '\'' && v[$ - 1] == '\''))) {
        v = v[1 .. $ - 1];
    }
    try {
        switch (k) {
            case "MECH_BOB_DB_PATH":           if (v.length) cfg.dbPath = v; break;
            case "MECH_BOB_STARTER_CARTRIDGE": if (v.length) cfg.starterCartridge = v; break;
            case "MECH_SHM_PATH":              if (v.length) cfg.shmPath = v; break;
            case "MECH_ECAT_IFACE":            if (v.length) cfg.ecatIface = v; break;
            case "MECH_STUDIO_HOST":           if (v.length) cfg.studioHost = v; break;
            case "MECH_STUDIO_PORT":           if (v.length) cfg.studioCorePort = v.to!ushort; break;
            case "MECH_WEBAPP_PORT":           if (v.length) cfg.studioWebappPort = v.to!ushort; break;
            case "MECH_STUDIO_BOB_TOKEN_PATH": if (v.length) cfg.studioBobTokenPath = v; break;
            case "MECH_STUDIO_TOKEN":          cfg.studioToken = v; break;
            case "MECH_STUDIO_CREDS_PATH":     if (v.length) cfg.studioCredsPath = v; break;
            case "MECH_BOB_BIND":              if (v.length) cfg.consoleBindHost = v; break;
            case "MECH_BOB_PORT":              if (v.length) cfg.consolePort = v.to!ushort; break;
            case "MECH_VOICE_AUX_HOST":        if (v.length) cfg.voiceAuxHost = v; break;
            case "MECH_BOB_AUTH_SOCK":         if (v.length) cfg.authSockPath = v; break;
            case "MECH_BOB_WEATHER_STATION":   if (v.length) cfg.weatherStation = v; break;
            case "MECH_BOB_TEMPEST_UDP_PORT":  cfg.tempestUdpPort = v.to!ushort; break;
            case "MECH_BOB_CPU_CORE":          if (v.length) cfg.housekeepingCpu = v.to!int; break;
            case "MECH_BOB_NICE":              if (v.length) cfg.niceLevel = v.to!int; break;
            default: break;
        }
    } catch (Throwable) {}
}

BobConfig loadBobConfig(string confPath = "/etc/mech/bob.conf", string ecatConfPath = "/etc/mech/ethercat.conf") {
    BobConfig cfg;

    // 1. Parse /etc/mech/bob.conf if present
    if (confPath.length > 0 && exists(confPath)) {
        try {
            foreach (line; readText(confPath).splitLines()) {
                string s = line.strip();
                if (s.length == 0 || s[0] == '#') continue;
                ptrdiff_t eq = s.indexOf('=');
                if (eq <= 0) continue;
                applyKv(cfg, s[0 .. cast(size_t)eq], s[cast(size_t)(eq + 1) .. $]);
            }
        } catch (Throwable) {}
    }

    // 2. Environment overrides (systemd EnvironmentFile=-/etc/mech/bob.conf)
    static immutable string[18] kEnvKeys = [
        "MECH_BOB_DB_PATH", "MECH_BOB_STARTER_CARTRIDGE", "MECH_SHM_PATH",
        "MECH_ECAT_IFACE", "MECH_STUDIO_HOST", "MECH_STUDIO_PORT",
        "MECH_WEBAPP_PORT", "MECH_STUDIO_BOB_TOKEN_PATH", "MECH_STUDIO_TOKEN", "MECH_STUDIO_CREDS_PATH",
        "MECH_BOB_BIND", "MECH_BOB_PORT", "MECH_VOICE_AUX_HOST",
        "MECH_BOB_AUTH_SOCK", "MECH_BOB_WEATHER_STATION", "MECH_BOB_TEMPEST_UDP_PORT",
        "MECH_BOB_CPU_CORE", "MECH_BOB_NICE"
    ];
    foreach (ek; kEnvKeys) {
        auto ev = environment.get(ek, "");
        if (ev.length > 0) applyKv(cfg, ek, ev);
    }

    // 3. Auto-discover dedicated EtherCAT NIC from /etc/mech/ethercat.conf when MECH_ECAT_IFACE == "auto"
    if (cfg.ecatIface.toLower() == "auto" && ecatConfPath.length > 0 && exists(ecatConfPath)) {
        try {
            foreach (line; readText(ecatConfPath).splitLines()) {
                string s = line.strip();
                if (s.length == 0 || s[0] == '#') continue;
                ptrdiff_t eq = s.indexOf('=');
                if (eq <= 0) continue;
                string k = s[0 .. cast(size_t)eq].strip();
                string v = s[cast(size_t)(eq + 1) .. $].strip();
                if (k == "MECH_ECAT_IFACE" && v.length > 0 && v != "none") {
                    cfg.ecatIface = v;
                    break;
                }
            }
        } catch (Throwable) {}
    }
    if (cfg.ecatIface.toLower() == "auto") {
        cfg.ecatIface = "enp8s0";
    }

    return cfg;
}
