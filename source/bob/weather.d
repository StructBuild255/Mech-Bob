module bob.weather;

// ============================================================================
// Mech-Bob v0.4.0 — Offline-Resilient NOAA Weather & Local Tempest UDP :50222
//   - Zero-cloud default (`MECH_BOB_WEATHER_STATION=NONE`)
//   - Pure deterministic GeoJSON (NWS/NOAA) & Tempest (`obs_st`/`rapid_wind`)
//     parsers callable offline in `--selftest`
//   - Background worker (`CPU 0`, `Nice=5`) — NEVER runs I/O on command path!
// ============================================================================

import core.atomic : atomicLoad, MemoryOrder;
import core.sync.mutex : Mutex;
import core.sys.posix.time : time;
import core.thread : Thread;
import core.time : dur;
import std.conv : to;
import std.file : exists;
import std.format : format;
import std.json : JSONValue, JSONType, parseJSON;
import std.math : isNaN, isInfinity, round;
import std.process : execute;
import std.socket : UdpSocket, InternetAddress, Address, SocketOptionLevel, SocketOption;
import std.string : strip, toUpper, toLower, indexOf;

import bob.abi : copyFixed, cstrSlice;
import bob.cartridge_db : BobCartridgeDb, EnvironmentTelemetryRow;

alias WeatherSnapshot = EnvironmentTelemetryRow;

extern (C) @nogc nothrow {
    int bob_pin_housekeeping_cpu(int cpu_id, int nice_val);
}

/// Strict ICAO / station identifier sanitizer (blocks paths, URLs, and metacharacters)
bool isValidIcaoStation(string raw, out string normalizedOut) pure nothrow {
    string s;
    try {
        s = raw.strip().toUpper();
    } catch (Throwable) {
        normalizedOut = "";
        return false;
    }
    if (s == "NONE" || s == "OFF" || s == "DISABLE" || s == "DISABLED") {
        normalizedOut = "NONE";
        return true;
    }
    if (s.length < 3 || s.length > 6) {
        normalizedOut = "";
        return false;
    }
    foreach (char c; s) {
        bool ok = (c >= 'A' && c <= 'Z') || (c >= '0' && c <= '9');
        if (!ok) {
            normalizedOut = "";
            return false;
        }
    }
    normalizedOut = s;
    return true;
}

const(char)[] compass16FromDeg(int deg) @nogc nothrow pure {
    static immutable string[16] kDirs = [
        "N", "NNE", "NE", "ENE", "E", "ESE", "SE", "SSE",
        "S", "SSW", "SW", "WSW", "W", "WNW", "NW", "NNW"
    ];
    int norm = ((deg % 360) + 360) % 360;
    size_t idx = cast(size_t)(((norm * 10 + 112) / 225) % 16);
    return kDirs[idx];
}

private bool jsonNum(JSONValue v, out double outVal) nothrow {
    outVal = 0.0;
    try {
        if (v.type == JSONType.integer) {
            outVal = cast(double)v.integer;
            return true;
        }
        if (v.type == JSONType.uinteger) {
            outVal = cast(double)v.uinteger;
            return true;
        }
        if (v.type == JSONType.float_) {
            double f = v.floating;
            if (!isNaN(f) && !isInfinity(f)) {
                outVal = f;
                return true;
            }
        }
    } catch (Throwable) {}
    return false;
}

private bool extractNoaaMeasure(JSONValue props, string key, out double valOut, out string unitOut) nothrow {
    valOut = 0.0;
    unitOut = "";
    try {
        if (props.type != JSONType.object) return false;
        auto p = key in props;
        if (p is null || p.type != JSONType.object) return false;
        if ("unitCode" in *p && (*p)["unitCode"].type == JSONType.string) {
            unitOut = (*p)["unitCode"].str;
        }
        if ("value" in *p) {
            return jsonNum((*p)["value"], valOut);
        }
    } catch (Throwable) {}
    return false;
}

private double convertWindToMph(double rawVal, string unitCode) nothrow {
    try {
        string u = unitCode.toLower();
        if (u.indexOf("km_h") >= 0 || u.indexOf("km/h") >= 0) return rawVal * 0.621371192;
        if (u.indexOf("m_s") >= 0 || u.indexOf("m/s") >= 0)   return rawVal * 2.23693629;
        if (u.indexOf(":kn") >= 0 || u.indexOf(":kt") >= 0)   return rawVal * 1.15077945;
    } catch (Throwable) {}
    return rawVal;
}

/// Deterministic offline-testable parser for NOAA `api.weather.gov/stations/<ID>/observations/latest`
bool parseNoaaObservationGeoJson(
    string jsonText,
    string fallbackStation,
    long nowEpochSec,
    out WeatherSnapshot outSnap
) nothrow {
    outSnap = WeatherSnapshot.init;
    if (jsonText.length == 0) return false;
    try {
        JSONValue root = parseJSON(jsonText);
        JSONValue props = ("properties" in root && root["properties"].type == JSONType.object)
            ? root["properties"] : root;
        if (props.type != JSONType.object) return false;

        double rawTemp = 0.0;
        string tempUnit;
        if (!extractNoaaMeasure(props, "temperature", rawTemp, tempUnit)) {
            return false;
        }
        if (tempUnit.toLower().indexOf("degf") >= 0) {
            outSnap.tempF = rawTemp;
            outSnap.tempC = (rawTemp - 32.0) * 5.0 / 9.0;
        } else {
            outSnap.tempC = rawTemp;
            outSnap.tempF = rawTemp * 9.0 / 5.0 + 32.0;
        }

        double rh = 0.0;
        string rhUnit;
        if (extractNoaaMeasure(props, "relativeHumidity", rh, rhUnit)) {
            outSnap.humidityPct = rh;
        }

        double ws = 0.0;
        string wsUnit;
        if (extractNoaaMeasure(props, "windSpeed", ws, wsUnit)) {
            outSnap.windMph = convertWindToMph(ws, wsUnit);
        }

        double wg = 0.0;
        string wgUnit;
        if (extractNoaaMeasure(props, "windGust", wg, wgUnit)) {
            outSnap.windGustMph = convertWindToMph(wg, wgUnit);
        } else {
            outSnap.windGustMph = outSnap.windMph;
        }

        double wd = 0.0;
        string wdUnit;
        if (extractNoaaMeasure(props, "windDirection", wd, wdUnit)) {
            outSnap.windDirDeg = cast(int)round(wd);
        }

        double pr = 0.0;
        string prUnit;
        if (extractNoaaMeasure(props, "barometricPressure", pr, prUnit)) {
            string pu = prUnit.toLower();
            if (pu.indexOf(":pa") >= 0 && pu.indexOf("hpa") < 0) {
                outSnap.pressureMb = pr / 100.0;
            } else {
                outSnap.pressureMb = pr;
            }
        }

        string condStr = "Clear";
        if ("textDescription" in props && props["textDescription"].type == JSONType.string) {
            string td = props["textDescription"].str.strip();
            if (td.length > 0) condStr = td;
        }
        string obsUtc = "";
        if ("timestamp" in props && props["timestamp"].type == JSONType.string) {
            obsUtc = props["timestamp"].str.strip();
        }

        string stId = fallbackStation.strip().toUpper();
        if (stId.length == 0 || stId == "NONE") {
            if ("station" in props && props["station"].type == JSONType.string) {
                string sUrl = props["station"].str;
                ptrdiff_t lastSlash = -1;
                foreach (i, char c; sUrl) {
                    if (c == '/') lastSlash = cast(ptrdiff_t)i;
                }
                if (lastSlash >= 0 && cast(size_t)(lastSlash + 1) < sUrl.length) {
                    stId = sUrl[cast(size_t)(lastSlash + 1) .. $].strip().toUpper();
                }
            }
        }
        if (stId.length == 0) stId = "NOAA";

        copyFixed(outSnap.source,        "NOAA");
        copyFixed(outSnap.stationId,     stId);
        copyFixed(outSnap.conditionText, condStr);
        copyFixed(outSnap.observedUtc,   obsUtc);
        outSnap.fetchedEpochSec = nowEpochSec;
        outSnap.valid           = true;
        return true;
    } catch (Throwable) {
        outSnap = WeatherSnapshot.init;
        return false;
    }
}

/// Deterministic offline-testable parser for local WeatherFlow Tempest UDP `:50222` broadcasts
bool parseTempestUdpJson(
    string jsonText,
    long nowEpochSec,
    ref WeatherSnapshot ioSnap
) nothrow {
    if (jsonText.length == 0) return false;
    try {
        JSONValue root = parseJSON(jsonText);
        if (root.type != JSONType.object) return false;
        if ("type" !in root || root["type"].type != JSONType.string) return false;
        string pktType = root["type"].str;

        string serial = "TEMPEST_LAN";
        if ("serial_number" in root && root["serial_number"].type == JSONType.string) {
            string sn = root["serial_number"].str.strip();
            if (sn.length > 0) serial = sn;
        }

        if (pktType == "obs_st") {
            if ("obs" !in root || root["obs"].type != JSONType.array || root["obs"].array.length == 0) {
                return false;
            }
            auto obs0 = root["obs"].array[0];
            if (obs0.type != JSONType.array || obs0.array.length < 9) return false;

            double windAvgMs = 0.0, windGustMs = 0.0, windDir = 0.0;
            double pressMb = 0.0, airTempC = 0.0, rhPct = 0.0;
            jsonNum(obs0.array[2], windAvgMs);
            jsonNum(obs0.array[3], windGustMs);
            jsonNum(obs0.array[4], windDir);
            jsonNum(obs0.array[6], pressMb);
            if (!jsonNum(obs0.array[7], airTempC)) return false;
            jsonNum(obs0.array[8], rhPct);

            ioSnap.tempC           = airTempC;
            ioSnap.tempF           = airTempC * 9.0 / 5.0 + 32.0;
            ioSnap.humidityPct     = rhPct;
            ioSnap.windMph         = windAvgMs * 2.23693629;
            ioSnap.windGustMph     = windGustMs * 2.23693629;
            if (ioSnap.windGustMph < ioSnap.windMph) ioSnap.windGustMph = ioSnap.windMph;
            ioSnap.windDirDeg      = cast(int)round(windDir);
            ioSnap.pressureMb      = pressMb;
            copyFixed(ioSnap.source,        "TEMPEST");
            copyFixed(ioSnap.stationId,     serial);
            copyFixed(ioSnap.conditionText, "Local Tempest Station");
            copyFixed(ioSnap.observedUtc,   format("epoch:%d", nowEpochSec));
            ioSnap.fetchedEpochSec = nowEpochSec;
            ioSnap.valid           = true;
            return true;
        } else if (pktType == "rapid_wind") {
            if ("ob" !in root || root["ob"].type != JSONType.array || root["ob"].array.length < 3) {
                return false;
            }
            double spdMs = 0.0, dirDeg = 0.0;
            if (!jsonNum(root["ob"].array[1], spdMs)) return false;
            jsonNum(root["ob"].array[2], dirDeg);

            double mph = spdMs * 2.23693629;
            ioSnap.windMph    = mph;
            if (mph > ioSnap.windGustMph) ioSnap.windGustMph = mph;
            ioSnap.windDirDeg = cast(int)round(dirDeg);
            copyFixed(ioSnap.source,    "TEMPEST");
            copyFixed(ioSnap.stationId, serial);
            ioSnap.fetchedEpochSec = nowEpochSec;
            return ioSnap.valid;
        }
    } catch (Throwable) {}
    return false;
}

long currentEpochSec() @nogc nothrow {
    return cast(long)time(null);
}

/// Background offline-resilient weather poller & UDP `:50222` listener (NEVER started in `--selftest`)
class BobWeatherService {
    private BobCartridgeDb  _db;
    private Mutex           _mtx;
    private WeatherSnapshot _snap;
    private string          _stationId = "NONE";
    private ushort          _udpPort = 50222;
    private int             _cpuCore = 0;
    private int             _niceLevel = 5;
    private shared(bool)*   _runningFlag;
    private UdpSocket       _udpSock;
    private Thread          _worker;
    private long            _lastTempestEpoch = 0;
    private long            _lastNoaaEpoch = 0;
    private bool            _forcePoll = false;

    this(
        BobCartridgeDb db,
        string confStation,
        ushort tempestPort,
        int cpuCore,
        int niceLevel,
        shared(bool)* runningFlag
    ) {
        _db          = db;
        _mtx         = new Mutex();
        _udpPort     = tempestPort;
        _cpuCore     = cpuCore;
        _niceLevel   = niceLevel;
        _runningFlag = runningFlag;

        string norm;
        if (isValidIcaoStation(confStation, norm) && norm != "NONE") {
            _stationId = norm;
        } else if (_db !is null) {
            string dbSt = _db.getWeatherStation();
            if (isValidIcaoStation(dbSt, norm)) _stationId = norm;
        }

        if (_db !is null) {
            WeatherSnapshot cached;
            if (_db.loadEnvironmentTelemetry(cached)) {
                _snap = cached;
            }
        }
        if (_stationId != "NONE") _forcePoll = true;
    }

    WeatherSnapshot snapshot() {
        synchronized (_mtx) {
            return _snap;
        }
    }

    string configuredStation() {
        synchronized (_mtx) {
            return _stationId;
        }
    }

    void setSnapshotForTest(const ref WeatherSnapshot ws) {
        synchronized (_mtx) {
            _snap = ws;
        }
    }

    bool setStation(string rawIcao) {
        string norm;
        if (!isValidIcaoStation(rawIcao, norm)) return false;
        synchronized (_mtx) {
            _stationId = norm;
            if (norm == "NONE") {
                if (cstrSlice(_snap.source.ptr, _snap.source.length) != "TEMPEST") {
                    _snap = WeatherSnapshot.init;
                }
                _forcePoll = false;
            } else {
                _forcePoll = true;
            }
        }
        if (_db !is null) {
            _db.setWeatherStation(norm);
            if (norm == "NONE") {
                auto cur = snapshot();
                _db.saveEnvironmentTelemetry(cur);
            }
        }
        return true;
    }

    bool start() {
        try {
            if (_udpPort > 0) {
                try {
                    _udpSock = new UdpSocket();
                    _udpSock.setOption(SocketOptionLevel.SOCKET, SocketOption.REUSEADDR, true);
                    _udpSock.setOption(SocketOptionLevel.SOCKET, SocketOption.RCVTIMEO, dur!"msecs"(250));
                    _udpSock.bind(new InternetAddress("0.0.0.0", _udpPort));
                } catch (Throwable) {
                    if (_udpSock !is null) {
                        try { _udpSock.close(); } catch (Throwable) {}
                        _udpSock = null;
                    }
                }
            }
            _worker = new Thread(&workerLoop, 512 * 1024);
            _worker.isDaemon = true;
            _worker.start();
            return true;
        } catch (Throwable) {
            return false;
        }
    }

    void stop() {
        try {
            if (_udpSock !is null) {
                _udpSock.close();
                _udpSock = null;
            }
        } catch (Throwable) {}
    }

    private void workerLoop() {
        bob_pin_housekeeping_cpu(_cpuCore, _niceLevel);
        char[2048] udpBuf;

        while (_runningFlag is null || atomicLoad!(MemoryOrder.acq)(*_runningFlag)) {
            long nowSec = currentEpochSec();

            // 1. Poll local LAN WeatherFlow Tempest UDP broadcast (:50222)
            if (_udpSock !is null) {
                try {
                    Address fromAddr;
                    ptrdiff_t n = _udpSock.receiveFrom(udpBuf[], fromAddr);
                    if (n > 0) {
                        WeatherSnapshot cur = snapshot();
                        if (parseTempestUdpJson(udpBuf[0 .. cast(size_t)n].idup, nowSec, cur)) {
                            synchronized (_mtx) {
                                _snap = cur;
                                _lastTempestEpoch = nowSec;
                            }
                            if (_db !is null) _db.saveEnvironmentTelemetry(cur);
                        }
                    }
                } catch (Throwable) {}
            } else {
                Thread.sleep(dur!"msecs"(250));
            }

            // 2. Poll NOAA GeoJSON every 600s when station != "NONE" and no fresh (< 120s) Tempest packet arrived
            string stToPoll = "NONE";
            bool doPoll = false;
            synchronized (_mtx) {
                bool tempestFresh = (_lastTempestEpoch > 0 && (nowSec - _lastTempestEpoch) < 120);
                if (!tempestFresh && _stationId.length > 0 && _stationId != "NONE") {
                    if (_forcePoll || _lastNoaaEpoch == 0 || (nowSec - _lastNoaaEpoch) >= 600) {
                        stToPoll = _stationId;
                        _forcePoll = false;
                        _lastNoaaEpoch = nowSec;
                        doPoll = true;
                    }
                }
            }

            if (doPoll && exists("/usr/bin/curl")) {
                try {
                    string url = "https://api.weather.gov/stations/" ~ stToPoll ~ "/observations/latest";
                    auto res = execute([
                        "/usr/bin/curl",
                        "-fsSL",
                        "--max-time", "6",
                        "-H", "Accept: application/geo+json",
                        "-A", "Mech-Bob/0.6.0",
                        url
                    ]);
                    if (res.status == 0 && res.output.length > 0) {
                        WeatherSnapshot parsed;
                        long fetchedNow = currentEpochSec();
                        if (parseNoaaObservationGeoJson(res.output, stToPoll, fetchedNow, parsed)) {
                            synchronized (_mtx) {
                                _snap = parsed;
                            }
                            if (_db !is null) _db.saveEnvironmentTelemetry(parsed);
                        }
                    }
                } catch (Throwable) {}
            }
        }
    }
}
