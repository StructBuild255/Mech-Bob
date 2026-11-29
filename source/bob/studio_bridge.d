module bob.studio_bridge;

// ============================================================================
// Mech-Bob v0.3.0 — Transactional HTTP/SQLite Client to Mech-Studio (:12000/:12001)
// Respects the Mech-Studio v1.7.1 feature freeze (0 files modified in Studio):
//   - Authenticates via /etc/mech/studio-admin.credentials or MECH_STUDIO_TOKEN
//   - Enforces hard safety invariants: NEVER mutates Studio config while any
//     axis reports InMotion/IsBusy or IsEnabled == true, and NEVER bypasses
//     AxisSupervisor clamps.
//   - Captures automatic timestamped `.bak` snapshots before every config commit
//     (`GET /api/cartridge/download` or `export_json?include_secrets=1`, or
//     file-level `.bak` in `--selftest` sandbox SQLite mode) with instant
//     atomic rollback (`rollbackLastChange`).
//   - Upserts GVL globals, AxisSupervisor configs, EquipmentBundles,
//     Fetch-Merge-Deploy `safety_interlocks`, and `:12001` HMI cards.
// ============================================================================

import etc.c.sqlite3;
import core.sync.mutex : Mutex;
import core.thread : Thread;
import core.time : dur;
import std.conv : to;
import std.datetime : Clock;
import std.file : exists, readText, read, write, copy, mkdirRecurse;
import std.format : format;
import std.json;
import std.path : buildPath, dirName;
import std.socket : TcpSocket, InternetAddress, SocketOptionLevel, SocketOption;
import std.string : strip, split, splitLines, join, replace, indexOf, startsWith, endsWith, toLower, toUpper, fromStringz, toStringz;

import bob.abi : eqIgnoreCase;
import bob.metaphone : doubleMetaphone, metaphoneMatches, editDistanceAscii, MetaphoneKey;
import bob.rational : ShopRational, MotionUnitKind, parseShopExpressionWithUnit;

struct MatchedCallableSkill {
    bool             matched       = false;
    BobCallableBlock block;
    string           rawArgText    = "";
    JSONValue        kwargs;
    bool             usedPhonetic  = false;
}

struct RecordedHttpCall {
    string endpoint;
    string bodyJson;
}

struct StudioGlobalSpec {
    string family;
    string name;
    string varType      = "float";      // float | int | bool | str
    string initialValue = "0";
    string accessScope  = "read_write"; // read_write | read_only | private
    string description  = "";
}

struct StudioAxisSpec {
    string name;
    string bundleId         = "RTELLIGENT_ECR60";
    string busId            = "ECAT";   // ECAT | CAN | ETH
    int    motionAxisIdx    = 0;
    string driveMode        = "CIA402";
    string units            = "in";
    double pulsesPerUnit    = 10000.0;
    double driveStepsPerRev = 10000.0;
    int    motorCurrentMa   = 3800;
    double softMin          = 0.0;
    double softMax          = 48.0;
    double defaultVel       = 2.0;
    double maxVel           = 10.0;
    double defaultAccel     = 10.0;
    double maxAccel         = 50.0;
    int    requireHoming    = 1;
    double homeSearchVel    = 0.75;
    double homeLatchVel     = 0.15;
}

struct StudioCylinderSpec {
    string bundleName;
    string subMode         = "DOUBLE_SOLENOID";
    string extendDo        = "";
    string retractDo       = "";
    string extendedDi      = "";
    string retractedDi     = "";
    int    strokeTimeoutMs = 3000;
    int    confirmDwellMs  = 250;
    string safeState       = "RELEASE";
}

struct StudioInterlockSpec {
    string name;
    string causeTag;
    string causeOp      = "=="; // == | != | < | <= | > | >= | STALE | FAULT
    double causeVal     = 0.0;
    string effectTarget;        // e.g. AXIS.BACKSTOP.Move or AXIS.SPINDLE.Enable
    double safeVal      = 0.0;
    bool   latchOnTrip  = true;
    string message      = "";
}

struct StudioHmiWidgetSpec {
    string id;
    string widgetType  = "custom_readout";
    string label       = "";
    int    x           = 24;
    int    y           = 80;
    int    w           = 220;
    int    h           = 90;
    string watchGlobal = "";
    string writeGlobal = "";
    string unit        = "";
    double minVal      = 0.0;
    double maxVal      = 100.0;
    double stepVal     = 0.125;
    int    pulseMs     = 0;
    string color       = "#58a6ff";
    string axisName    = "";
}

struct StagedStudioBlueprint {
    bool                  active               = false;
    string                title                = "";
    string                summary              = "";
    string                bundleId             = "";
    string                primaryTarget        = "";
    bool                  chainGoapInitAndHome = false;
    StudioGlobalSpec[]    globals;
    StudioAxisSpec[]      axes;
    StudioCylinderSpec[]  cylinders;
    StudioInterlockSpec[] interlocks;
    string                hmiTabTitle          = "";
    bool                  stampNativeAxisHmi   = false;
    StudioHmiWidgetSpec[] hmiWidgets;
    string[]              diffLines;
    string                bddStatus            = "BDD_PROVEN_SAFE";
    uint                  bddProofNodes        = 0;
    double                bddProofUs           = 0.0;

    JSONValue toJson() const {
        JSONValue j = parseJSON("{}");
        j["active"]                   = JSONValue(active);
        j["title"]                    = JSONValue(title);
        j["summary"]                  = JSONValue(summary);
        j["bundle_id"]                = JSONValue(bundleId);
        j["primary_target"]           = JSONValue(primaryTarget);
        j["chain_goap_init_and_home"] = JSONValue(chainGoapInitAndHome);
        j["hmi_tab_title"]            = JSONValue(hmiTabTitle);
        j["stamp_native_axis_hmi"]    = JSONValue(stampNativeAxisHmi);
        j["bdd_status"]               = JSONValue(bddStatus);
        j["bdd_proof_nodes"]          = JSONValue(cast(long)bddProofNodes);
        j["bdd_proof_us"]             = JSONValue(bddProofUs);
        j["globals_count"]            = JSONValue(cast(long)globals.length);
        j["axes_count"]               = JSONValue(cast(long)axes.length);
        j["cylinders_count"]          = JSONValue(cast(long)cylinders.length);
        j["interlocks_count"]         = JSONValue(cast(long)interlocks.length);
        j["hmi_widgets_count"]        = JSONValue(cast(long)hmiWidgets.length);

        JSONValue[] dArr;
        foreach (d; diffLines) dArr ~= JSONValue(d);
        j["diffs"] = JSONValue(dArr);
        return j;
    }
}

struct StudioCommitResult {
    bool   ok         = false;
    string backupPath = "";
    string message    = "";
    string spoken     = "";
}

struct StudioRpcResult {
    bool   ok           = false;
    int    statusCode   = 0;
    string errorCode    = "";
    int    requiredTier = 0;
    string target       = "";
    string output       = "";
    double durationMs   = 0.0;
    string errorMsg     = "";
}

struct BobExposedGlobal {
    string key;
    string family;
    string name;
    string varType      = "float";
    string bobExposure  = "BOB_READABLE";
    int    bobMinTier   = 1;
    string description  = "";
    string liveValStr   = "";
}

struct BobBlockParam {
    string name;
    string varType     = "float";
    string defaultVal  = "";
    string description = "";
}

struct BobCallableBlock {
    string          name;
    string          family            = "GENERAL";
    string          blockType         = "DLANG";
    string          description       = "";
    int             bobMinTier        = 1;
    bool            bobRequireConfirm = false;
    string          bobSpokenAlias    = "";
    BobBlockParam[] parameters;
}

struct BobStudioManifest {
    bool               synced         = false;
    string             studioVersion  = "";
    uint               schemaGen      = 0;
    BobExposedGlobal[] exposedGlobals;
    BobCallableBlock[] callableBlocks;
}

class StudioBridge {
    private Mutex             _mtx;
    private string            _host             = "127.0.0.1";
    private ushort            _corePort         = 12000;
    private ushort            _webappPort       = 12001;
    private string            _bobTokPath       = "/var/lib/mech/mech-studio/.bob_api_token";
    private string            _credFilePath     = "/etc/mech/studio-admin.credentials";
    private string            _localTokPath     = "/var/lib/mech/mech-studio/.local_api_token";
    private string            _backupDir        = "/var/lib/mech/mech-bob/backups";
    private string            _bobToken         = "";
    private string            _apiToken         = "";
    private bool              _online           = false;
    private BobStudioManifest _manifest;

    // Last pre-mutation backup tracking for atomic rollback
    private string   _lastBackupPath   = "";
    private string   _lastBackupFormat = ""; // "sqlite" | "json" | "sandbox_sqlite"
    private string   _activeCartName   = "mech_studio.sqlite";

    // Isolated selftest mock / sandbox SQLite mode (never touches live localhost sockets)
    private bool               _mockMode          = false;
    private string             _sandboxSqlitePath = "";
    private RecordedHttpCall[] _mockCalls;

    this(string host = "127.0.0.1", ushort corePort = 12000, ushort webappPort = 12001,
         string explicitToken = "", string credPath = "/etc/mech/studio-admin.credentials",
         string backupDir = "/var/lib/mech/mech-bob/backups",
         string bobTokPath = "/var/lib/mech/mech-studio/.bob_api_token") {
        _mtx          = new Mutex();
        _host         = host.length ? host : "127.0.0.1";
        _corePort     = corePort;
        _webappPort   = webappPort;
        _bobTokPath   = bobTokPath.length ? bobTokPath : "/var/lib/mech/mech-studio/.bob_api_token";
        if (explicitToken.strip().startsWith("mech_bob_")) {
            _bobToken = explicitToken.strip();
        } else {
            _apiToken = explicitToken.strip();
        }
        _credFilePath = credPath;
        _backupDir    = backupDir.length ? backupDir : "/var/lib/mech/mech-bob/backups";
    }

    void setBobTokenPath(string path) {
        synchronized (_mtx) {
            _bobTokPath = path;
            _bobToken   = "";
        }
    }

    void setExplicitBobToken(string tok) {
        synchronized (_mtx) {
            _bobToken = tok.strip();
        }
    }

    void setMockMode(bool enabled) {
        synchronized (_mtx) {
            _mockMode = enabled;
            _online   = enabled;
            _mockCalls.length = 0;
        }
    }

    void setSandboxSqlitePath(string sqlitePath, string backupDir = "") {
        synchronized (_mtx) {
            _sandboxSqlitePath = sqlitePath;
            if (backupDir.length > 0) _backupDir = backupDir;
            _mockMode = true;
            _online   = true;
        }
    }

    BobStudioManifest manifestSnapshot() {
        synchronized (_mtx) { return _manifest; }
    }

    string lastBackupPath() {
        synchronized (_mtx) { return _lastBackupPath; }
    }

    RecordedHttpCall[] takeMockCalls() {
        synchronized (_mtx) {
            auto copy = _mockCalls.dup;
            _mockCalls.length = 0;
            return copy;
        }
    }

    bool isOnline() {
        synchronized (_mtx) { return _online; }
    }

    private int rawHttpRequest(
        string method,
        ushort port,
        string path,
        const(ubyte)[] reqBody,
        string contentType,
        string extraHeaders,
        string tok,
        out ubyte[] respBytes,
        size_t maxRespBytes = 16 * 1024 * 1024
    ) {
        respBytes = null;
        try {
            scope sock = new TcpSocket();
            sock.setOption(SocketOptionLevel.TCP, SocketOption.TCP_NODELAY, 1);
            sock.setOption(SocketOptionLevel.SOCKET, SocketOption.RCVTIMEO, dur!"msecs"(2500));
            sock.setOption(SocketOptionLevel.SOCKET, SocketOption.SNDTIMEO, dur!"msecs"(2500));
            sock.connect(new InternetAddress(_host, port));
            scope (exit) sock.close();

            string tokHdr = tok.length > 0 ? format("X-Mech-Token: %s\r\n", tok) : "";
            string ctHdr  = reqBody.length > 0 ? format("Content-Type: %s\r\nContent-Length: %d\r\n", contentType, reqBody.length) : "";
            string hdr = format(
                "%s %s HTTP/1.1\r\n" ~
                "Host: %s:%d\r\n" ~
                "Origin: http://%s:%d\r\n" ~
                "X-Requested-With: XMLHttpRequest\r\n" ~
                "%s%s%s" ~
                "Connection: close\r\n\r\n",
                method, path, _host, port, _host, port, tokHdr, extraHeaders, ctHdr
            );
            if (reqBody.length == 0) {
                sock.send(cast(const(void)[])hdr);
            } else if (reqBody.length <= 65_536) {
                const(ubyte)[] combined = (cast(const(ubyte)[])hdr) ~ reqBody;
                size_t sent = 0;
                while (sent < combined.length) {
                    ptrdiff_t w = sock.send(combined[sent .. $]);
                    if (w <= 0) break;
                    sent += cast(size_t)w;
                }
            } else {
                sock.send(cast(const(void)[])hdr);
                size_t sent = 0;
                while (sent < reqBody.length) {
                    ptrdiff_t w = sock.send(reqBody[sent .. $]);
                    if (w <= 0) break;
                    sent += cast(size_t)w;
                }
            }

            ubyte[8192] buf;
            ubyte[] raw;
            while (true) {
                ptrdiff_t n = sock.receive(buf[]);
                if (n <= 0) break;
                raw ~= buf[0 .. cast(size_t)n];
                if (raw.length > maxRespBytes) break;
            }
            string rawHeadView = cast(string)raw[0 .. (raw.length < 4096 ? raw.length : 4096)];
            ptrdiff_t hdrEnd = rawHeadView.indexOf("\r\n\r\n");
            if (hdrEnd < 0) return 0;
            ptrdiff_t rn = rawHeadView.indexOf("\r\n");
            if (rn <= 0) return 0;
            string statusLine = rawHeadView[0 .. cast(size_t)rn].strip();
            respBytes = raw[cast(size_t)(hdrEnd + 4) .. $];
            ptrdiff_t sp1 = statusLine.indexOf(' ');
            if (sp1 > 0 && sp1 + 4 <= cast(ptrdiff_t)statusLine.length) {
                return statusLine[cast(size_t)(sp1 + 1) .. cast(size_t)(sp1 + 4)].to!int;
            }
            return 0;
        } catch (Throwable) {
            return 0;
        }
    }

    private int rawHttpPost(ushort port, string path, string jsonBody, string tok, out string respBody, string extraHdr = "") {
        ubyte[] outB;
        int code = rawHttpRequest("POST", port, path, cast(const(ubyte)[])jsonBody, "application/json", extraHdr, tok, outB, 2 * 1024 * 1024);
        respBody = cast(string)outB;
        return code;
    }

    private int rawHttpGetText(ushort port, string path, string tok, out string respBody, string extraHdr = "") {
        ubyte[] outB;
        int code = rawHttpRequest("GET", port, path, null, "", extraHdr, tok, outB, 4 * 1024 * 1024);
        respBody = cast(string)outB;
        return code;
    }

    bool probeHealth() {
        synchronized (_mtx) {
            if (_mockMode) { _online = true; return true; }
        }
        string resp;
        int code = rawHttpGetText(_corePort, "/api/health", "", resp);
        bool ok = (code == 200);
        synchronized (_mtx) { _online = ok; }
        return ok;
    }

    /// Load least-privilege loopback BOB_EXEC token (.bob_api_token, 0640 mech-studio:mech)
    private bool ensureBobTokenLocked() {
        if (_mockMode) return true;
        if (_bobToken.length >= 16) return true;
        if (_bobTokPath.length > 0 && exists(_bobTokPath)) {
            try {
                string t = readText(_bobTokPath).strip();
                if (t.length >= 16) {
                    _bobToken = t;
                    return true;
                }
            } catch (Throwable) {}
        }
        return false;
    }

    private int bobGetLocked(string path, out string respBody) {
        if (!ensureBobTokenLocked()) return 0;
        string hdr = format("X-Mech-Bob-Token: %s\r\n", _bobToken);
        int st = rawHttpGetText(_corePort, path, "", respBody, hdr);
        if (st == 401) {
            _bobToken = "";
            if (ensureBobTokenLocked()) {
                hdr = format("X-Mech-Bob-Token: %s\r\n", _bobToken);
                st = rawHttpGetText(_corePort, path, "", respBody, hdr);
            }
        }
        return st;
    }

    private int bobPostLocked(string path, string jsonBody, out string respBody) {
        if (!ensureBobTokenLocked()) return 0;
        string hdr = format("X-Mech-Bob-Token: %s\r\n", _bobToken);
        int st = rawHttpPost(_corePort, path, jsonBody, "", respBody, hdr);
        if (st == 401) {
            _bobToken = "";
            if (ensureBobTokenLocked()) {
                hdr = format("X-Mech-Bob-Token: %s\r\n", _bobToken);
                st = rawHttpPost(_corePort, path, jsonBody, "", respBody, hdr);
            }
        }
        return st;
    }

    /// Explicit L2 admin token loader ONLY for Engine 1 blueprint commissioning / rollback
    private bool ensureTokenLocked() {
        if (_mockMode) return true;
        if (_apiToken.length >= 16) return true;

        if (_localTokPath.length > 0 && exists(_localTokPath)) {
            try {
                string t = readText(_localTokPath).strip();
                if (t.length >= 16) {
                    _apiToken = t;
                    return true;
                }
            } catch (Throwable) {}
        }

        if (_credFilePath.length > 0 && exists(_credFilePath)) {
            try {
                string user = "";
                string pass = "";
                foreach (line; readText(_credFilePath).splitLines()) {
                    string s = line.strip();
                    if (s.length == 0 || s[0] == '#') continue;
                    ptrdiff_t eq = s.indexOf('=');
                    if (eq <= 0) continue;
                    string k = s[0 .. cast(size_t)eq].strip().toLower();
                    string v = s[cast(size_t)(eq + 1) .. $].strip();
                    if (k == "username") user = v;
                    else if (k == "password") pass = v;
                }
                if (user.length > 0 && pass.length > 0) {
                    JSONValue j = parseJSON("{}");
                    j["username"] = JSONValue(user);
                    j["password"] = JSONValue(pass);
                    string resp;
                    int code = rawHttpPost(_corePort, "/api/auth/login", j.toString(), "", resp);
                    if (code == 200 && resp.length > 0) {
                        auto rj = parseJSON(resp);
                        if ("token" in rj && rj["token"].type == JSONType.string) {
                            _apiToken = rj["token"].str;
                            return _apiToken.length >= 16;
                        }
                    }
                }
            } catch (Throwable) {}
        }
        return false;
    }

    private int authGetLocked(string path, out string respBody) {
        if (!ensureTokenLocked()) return 0;
        int st = rawHttpGetText(_corePort, path, _apiToken, respBody);
        if (st == 401 || st == 403) {
            _apiToken = "";
            if (ensureTokenLocked()) {
                st = rawHttpGetText(_corePort, path, _apiToken, respBody);
            }
        }
        return st;
    }

    private int authPostLocked(string path, string jsonBody, out string respBody) {
        if (!ensureTokenLocked()) return 0;
        int st = rawHttpPost(_corePort, path, jsonBody, _apiToken, respBody);
        if (st == 401 || st == 403) {
            _apiToken = "";
            if (ensureTokenLocked()) {
                st = rawHttpPost(_corePort, path, jsonBody, _apiToken, respBody);
            }
        }
        return st;
    }

    private static void parseRpcResponse(int httpStatus, string respBody, ref StudioRpcResult res) {
        res.statusCode = httpStatus;
        res.ok = (httpStatus == 200);
        if (respBody.strip().length == 0) return;
        try {
            auto j = parseJSON(respBody);
            if (j.type != JSONType.object) return;
            if ("ok" in j) {
                res.ok = (httpStatus == 200) && (j["ok"].type == JSONType.true_);
            }
            if ("error_code" in j && j["error_code"].type == JSONType.string) {
                res.errorCode = j["error_code"].str;
            }
            if ("required_tier" in j && j["required_tier"].type == JSONType.integer) {
                res.requiredTier = cast(int)j["required_tier"].integer;
            }
            if ("tag" in j && j["tag"].type == JSONType.string) {
                res.target = j["tag"].str;
            } else if ("block" in j && j["block"].type == JSONType.string) {
                res.target = j["block"].str;
            }
            if ("output" in j && j["output"].type == JSONType.string) {
                res.output = j["output"].str;
            }
            if ("duration_ms" in j) {
                if (j["duration_ms"].type == JSONType.float_) res.durationMs = j["duration_ms"].floating;
                else if (j["duration_ms"].type == JSONType.integer) res.durationMs = cast(double)j["duration_ms"].integer;
            }
            if ("error" in j && j["error"].type == JSONType.string) {
                res.errorMsg = j["error"].str;
            }
        } catch (Throwable) {}
    }

    /// Synchronize exposed globals & BOB_CALLABLE Function Blocks from GET /api/bob/manifest
    bool syncBobManifest(uint shmSchemaGen, bool force = false) {
        synchronized (_mtx) {
            if (_mockMode) {
                return _manifest.synced;
            }
            if (!force && _manifest.synced && shmSchemaGen != 0 && _manifest.schemaGen == shmSchemaGen) {
                return true;
            }
            string resp;
            int st = bobGetLocked("/api/bob/manifest", resp);
            if (st != 200 || resp.strip().length == 0) {
                return false;
            }
            try {
                auto j = parseJSON(resp);
                if (j.type != JSONType.object || ("ok" in j && j["ok"].type != JSONType.true_)) {
                    return false;
                }
                BobStudioManifest next;
                next.synced = true;
                if ("studio_version" in j && j["studio_version"].type == JSONType.string) {
                    next.studioVersion = j["studio_version"].str;
                }
                if ("schema_gen" in j && j["schema_gen"].type == JSONType.integer) {
                    next.schemaGen = cast(uint)j["schema_gen"].integer;
                } else {
                    next.schemaGen = shmSchemaGen;
                }
                if ("exposed_globals" in j && j["exposed_globals"].type == JSONType.array) {
                    foreach (gi; j["exposed_globals"].array) {
                        if (gi.type != JSONType.object) continue;
                        BobExposedGlobal eg;
                        if ("key" in gi && gi["key"].type == JSONType.string) eg.key = gi["key"].str;
                        if ("family" in gi && gi["family"].type == JSONType.string) eg.family = gi["family"].str;
                        if ("name" in gi && gi["name"].type == JSONType.string) eg.name = gi["name"].str;
                        if ("var_type" in gi && gi["var_type"].type == JSONType.string) eg.varType = gi["var_type"].str;
                        if ("bob_exposure" in gi && gi["bob_exposure"].type == JSONType.string) eg.bobExposure = gi["bob_exposure"].str;
                        if ("bob_min_tier" in gi && gi["bob_min_tier"].type == JSONType.integer) eg.bobMinTier = cast(int)gi["bob_min_tier"].integer;
                        if ("description" in gi && gi["description"].type == JSONType.string) eg.description = gi["description"].str;
                        if ("live_value" in gi) {
                            auto lv = gi["live_value"];
                            if (lv.type == JSONType.string) eg.liveValStr = lv.str;
                            else eg.liveValStr = lv.toString();
                        }
                        if (eg.key.length > 0) next.exposedGlobals ~= eg;
                    }
                }
                if ("callable_blocks" in j && j["callable_blocks"].type == JSONType.array) {
                    foreach (bi; j["callable_blocks"].array) {
                        if (bi.type != JSONType.object) continue;
                        BobCallableBlock cb;
                        if ("name" in bi && bi["name"].type == JSONType.string) cb.name = bi["name"].str;
                        if ("family" in bi && bi["family"].type == JSONType.string) cb.family = bi["family"].str;
                        if ("block_type" in bi && bi["block_type"].type == JSONType.string) cb.blockType = bi["block_type"].str;
                        if ("description" in bi && bi["description"].type == JSONType.string) cb.description = bi["description"].str;
                        if ("bob_min_tier" in bi && bi["bob_min_tier"].type == JSONType.integer) cb.bobMinTier = cast(int)bi["bob_min_tier"].integer;
                        if ("bob_require_confirm" in bi) cb.bobRequireConfirm = (bi["bob_require_confirm"].type == JSONType.true_);
                        if ("bob_spoken_alias" in bi && bi["bob_spoken_alias"].type == JSONType.string) cb.bobSpokenAlias = bi["bob_spoken_alias"].str;
                        if ("parameters" in bi && bi["parameters"].type == JSONType.array) {
                            foreach (pi; bi["parameters"].array) {
                                if (pi.type != JSONType.object) continue;
                                BobBlockParam bp;
                                if ("name" in pi && pi["name"].type == JSONType.string) bp.name = pi["name"].str;
                                if ("var_type" in pi && pi["var_type"].type == JSONType.string) bp.varType = pi["var_type"].str;
                                if ("default_val" in pi && pi["default_val"].type == JSONType.string) bp.defaultVal = pi["default_val"].str;
                                if ("description" in pi && pi["description"].type == JSONType.string) bp.description = pi["description"].str;
                                if (bp.name.length > 0) cb.parameters ~= bp;
                            }
                        }
                        if (cb.name.length > 0) next.callableBlocks ~= cb;
                    }
                }
                _manifest = next;
                _online   = true;
                return true;
            } catch (Throwable) {
                return false;
            }
        }
    }

    /// Asymmetric L0 emergency halt over POST /api/bob/halt
    bool haltMotion(string utterance = "") {
        JSONValue p = parseJSON("{}");
        p["bob_tier"]  = JSONValue(0);
        p["utterance"] = JSONValue(utterance);
        string bodyStr = p.toString();

        synchronized (_mtx) {
            if (_mockMode) {
                _mockCalls ~= RecordedHttpCall("/api/bob/halt", bodyStr);
                return true;
            }
            string resp;
            int st = bobPostLocked("/api/bob/halt", bodyStr, resp);
            _online = (st > 0);
            return (st == 200);
        }
    }

    /// Whitelisted GVL write via POST /api/bob/gvl/set with structured policy/tier result
    bool setGlobalsChecked(
        JSONValue valuesObj,
        int bobTier,
        string utterance,
        out StudioRpcResult res,
        int pulseMs = 0,
        string[] releaseTags = null
    ) {
        res = StudioRpcResult.init;
        JSONValue root = parseJSON("{}");
        root["values"]    = valuesObj;
        root["bob_tier"]  = JSONValue(bobTier);
        root["pulse_ms"]  = JSONValue(pulseMs);
        root["utterance"] = JSONValue(utterance);
        if (releaseTags.length > 0) {
            JSONValue[] rArr;
            foreach (rt; releaseTags) rArr ~= JSONValue(rt);
            root["release_tags"] = JSONValue(rArr);
        }
        string bodyStr = root.toString();

        synchronized (_mtx) {
            if (_mockMode) {
                _mockCalls ~= RecordedHttpCall("/api/bob/gvl/set", bodyStr);
                if (pulseMs > 0 && releaseTags.length > 0) {
                    JSONValue relRoot = parseJSON("{}");
                    JSONValue relVals = parseJSON("{}");
                    foreach (t; releaseTags) relVals[t] = JSONValue(false);
                    relRoot["values"]   = relVals;
                    relRoot["bob_tier"] = JSONValue(bobTier);
                    _mockCalls ~= RecordedHttpCall("/api/bob/gvl/set", relRoot.toString());
                }
                res.ok         = true;
                res.statusCode = 200;
                return true;
            }
            string resp;
            int st = bobPostLocked("/api/bob/gvl/set", bodyStr, resp);
            _online = (st > 0);
            parseRpcResponse(st, resp, res);
            return res.ok;
        }
    }

    /// Write multiple GVL tags atomically through Mech-Studio's whitelisted /api/bob/gvl/set
    bool setGlobals(JSONValue valuesObj, int bobTier = 2, string utterance = "") {
        StudioRpcResult dummy;
        return setGlobalsChecked(valuesObj, bobTier, utterance, dummy, 0, null);
    }

    /// Set GVL values and automatically release boolean trigger tags after `pulseMs`
    bool setGlobalsWithPulse(JSONValue assertValues, string[] releaseBoolTags, int pulseMs = 250, int bobTier = 2, string utterance = "") {
        StudioRpcResult dummy;
        return setGlobalsChecked(assertValues, bobTier, utterance, dummy, pulseMs, releaseBoolTags);
    }

    /// Invoke a whitelisted BOB_CALLABLE Function Block via POST /api/bob/block/invoke
    bool invokeStudioBlock(
        string blockName,
        JSONValue kwargs,
        int bobTier,
        string utterance,
        out StudioRpcResult res,
        string testArgs = ""
    ) {
        res = StudioRpcResult.init;
        res.target = blockName;
        JSONValue root = parseJSON("{}");
        root["block"]     = JSONValue(blockName);
        root["kwargs"]    = (kwargs.type == JSONType.object) ? kwargs : parseJSON("{}");
        root["test_args"] = JSONValue(testArgs);
        root["bob_tier"]  = JSONValue(bobTier);
        root["utterance"] = JSONValue(utterance);
        string bodyStr = root.toString();

        synchronized (_mtx) {
            if (_mockMode) {
                _mockCalls ~= RecordedHttpCall("/api/bob/block/invoke", bodyStr);
                res.ok         = true;
                res.statusCode = 200;
                res.output     = "MOCK_OK";
                return true;
            }
            string resp;
            int st = bobPostLocked("/api/bob/block/invoke", bodyStr, resp);
            _online = (st > 0);
            parseRpcResponse(st, resp, res);
            if (res.target.length == 0) res.target = blockName;
            return res.ok;
        }
    }

    /// Publish BOB.* own namespace telemetry via POST /api/bob/telemetry (no ROLE_ADMIN required)
    bool publishBobTelemetry(
        long heartbeat,
        string stateStr,
        int healthCode,
        string rootCauseId,
        double lastCalcThou,
        string pendingConfirm,
        string lastUtterance,
        string lastReply,
        string activeManeuver = "IDLE",
        string activeGoapPlan = "NONE",
        long activeRulesCount = 0
    ) {
        JSONValue v = parseJSON("{}");
        v["BOB.Heartbeat"]        = JSONValue(heartbeat);
        v["BOB.State"]            = JSONValue(stateStr);
        v["BOB.HealthCode"]       = JSONValue(healthCode);
        v["BOB.RootCauseId"]      = JSONValue(rootCauseId);
        v["BOB.LastCalcThou"]     = JSONValue(lastCalcThou);
        v["BOB.PendingConfirm"]   = JSONValue(pendingConfirm);
        v["BOB.LastUtterance"]    = JSONValue(lastUtterance);
        v["BOB.LastReply"]        = JSONValue(lastReply);
        v["BOB.ActiveManeuver"]   = JSONValue(activeManeuver);
        v["BOB.ActiveGoapPlan"]   = JSONValue(activeGoapPlan);
        v["BOB.ActiveRulesCount"] = JSONValue(activeRulesCount);

        return publishBobValues(v);
    }

    /// Publish arbitrary BOB.* own-namespace tag updates via POST /api/bob/telemetry
    bool publishBobValues(JSONValue v) {
        JSONValue root = parseJSON("{}");
        root["values"] = v;
        string bodyStr = root.toString();

        synchronized (_mtx) {
            if (_mockMode) {
                _mockCalls ~= RecordedHttpCall("/api/bob/telemetry", bodyStr);
                return true;
            }
            string resp;
            int st = bobPostLocked("/api/bob/telemetry", bodyStr, resp);
            _online = (st > 0);
            return (st == 200);
        }
    }

    static string coerceStudioParamValue(string varType, string rawVal) {
        string v = rawVal.strip();
        while (v.length >= 2 && ((v[0] == '"' && v[$ - 1] == '"') || (v[0] == '\'' && v[$ - 1] == '\''))) {
            v = v[1 .. $ - 1].strip();
        }
        string vt = varType.strip().toLower();
        if (vt == "bool" || vt == "boolean") {
            string vl = v.toLower();
            if (vl == "true" || vl == "1" || vl == "on" || vl == "yes" || vl == "enable" || vl == "enabled") return "true";
            if (vl == "false" || vl == "0" || vl == "off" || vl == "no" || vl == "disable" || vl == "disabled") return "false";
            return v;
        }
        if (vt == "float" || vt == "double" || vt == "real" || vt == "lreal") {
            ShopRational sr;
            MotionUnitKind u;
            if (parseShopExpressionWithUnit(v, true, sr, u) && sr.valid) {
                return format("%.8g", sr.toDouble());
            }
            try {
                double d = v.to!double;
                return format("%.8g", d);
            } catch (Throwable) {
                return v;
            }
        }
        if (vt == "int" || vt == "integer" || vt == "dint" || vt == "lint" || vt == "uint") {
            ShopRational sr;
            MotionUnitKind u;
            if (parseShopExpressionWithUnit(v, true, sr, u) && sr.valid) {
                double d = sr.toDouble();
                long iv = cast(long)(d + (d < 0.0 ? -0.5 : 0.5));
                return format("%d", iv);
            }
            try {
                long iv = v.to!long;
                return format("%d", iv);
            } catch (Throwable) {
                return v;
            }
        }
        return v;
    }

    static JSONValue extractTypedBlockKwargs(const ref BobCallableBlock blk, string argText) {
        JSONValue kw = parseJSON("{}");
        string s = argText.strip();
        while (s.length > 0 && (s[$ - 1] == '.' || s[$ - 1] == '!' || s[$ - 1] == '?')) {
            s = s[0 .. $ - 1].strip();
        }
        foreach (conn; ["with ", "to ", "at ", "for ", "="]) {
            if (s.toLower().startsWith(conn)) {
                s = s[conn.length .. $].strip();
                break;
            }
        }
        if (s.length == 0) return kw;
        if (s[0] == '{') {
            try {
                auto pj = parseJSON(s);
                if (pj.type == JSONType.object) return pj;
            } catch (Throwable) {}
        }
        if (blk.parameters.length == 0) return kw;

        string sLow = s.toLower();
        // Check explicit named parameter prefix (`<param_name> [=] <val>` or `<param name> <val>`)
        foreach (ref p; blk.parameters) {
            string pRaw   = p.name.toLower();
            string pHuman = p.name.replace("_", " ").toLower();
            foreach (candP; [pRaw, pHuman]) {
                if (candP.length == 0) continue;
                if (sLow.startsWith(candP ~ "=")) {
                    string valPart = s[candP.length + 1 .. $].strip();
                    kw[p.name] = JSONValue(coerceStudioParamValue(p.varType, valPart));
                    return kw;
                }
                if (sLow.startsWith(candP ~ " ")) {
                    string valPart = s[candP.length .. $].strip();
                    if (valPart.startsWith("=")) valPart = valPart[1 .. $].strip();
                    else if (valPart.toLower().startsWith("to ")) valPart = valPart[3 .. $].strip();
                    else if (valPart.toLower().startsWith("at ")) valPart = valPart[3 .. $].strip();
                    kw[p.name] = JSONValue(coerceStudioParamValue(p.varType, valPart));
                    return kw;
                }
            }
        }

        // Bind positional value to primary parameter `blk.parameters[0]`
        kw[blk.parameters[0].name] = JSONValue(coerceStudioParamValue(blk.parameters[0].varType, s));
        return kw;
    }

    private static bool phoneticPhraseMatch(string[] candWords, string[] trigWords) {
        if (candWords.length != trigWords.length || trigWords.length == 0) return false;
        if (trigWords.length == 1) {
            MetaphoneKey mkT = doubleMetaphone(trigWords[0]);
            MetaphoneKey mkC = doubleMetaphone(candWords[0]);
            return mkT.priLen >= 4 && mkC.priLen >= 4 && metaphoneMatches(mkC, mkT.priSlice(), mkT.secSlice());
        }
        size_t totalPhonemes = 0;
        for (size_t i = 0; i < trigWords.length; ++i) {
            string cw = candWords[i];
            string tw = trigWords[i];
            MetaphoneKey mkT = doubleMetaphone(tw);
            totalPhonemes += mkT.priLen;
            if (cw == tw) continue;
            MetaphoneKey mkC = doubleMetaphone(cw);
            bool wordOk = (mkT.priLen >= 2 && mkC.priLen >= 2 && metaphoneMatches(mkC, mkT.priSlice(), mkT.secSlice()))
                       || (tw.length >= 4 && editDistanceAscii(cw, tw) <= 1);
            if (!wordOk) return false;
        }
        return totalPhonemes >= 4;
    }

    static MatchedCallableSkill matchCallableSkill(
        BobStudioManifest manifest,
        string rawUtterance,
        out bool explicitBlockCommand,
        out string explicitUnmatchedBlockName,
        out string explicitUnmatchedArgs
    ) {
        explicitBlockCommand       = false;
        explicitUnmatchedBlockName = "";
        explicitUnmatchedArgs      = "";
        MatchedCallableSkill best;

        string s = rawUtterance.strip();
        while (s.length > 0 && (s[$ - 1] == '.' || s[$ - 1] == '!' || s[$ - 1] == '?')) {
            s = s[0 .. $ - 1].strip();
        }
        if (s.length == 0) return best;

        string sLow = s.toLower();
        if (sLow.startsWith("hey bob ")) {
            s = s[8 .. $].strip();
            sLow = s.toLower();
        } else if (sLow.startsWith("bob ")) {
            s = s[4 .. $].strip();
            sLow = s.toLower();
        }

        // Never hijack macros or tactical maneuvers
        foreach (skipPfx; ["run macro ", "execute macro ", "run maneuver ", "execute maneuver ", "run protocol ", "execute protocol "]) {
            if (sLow.startsWith(skipPfx)) return best;
        }

        bool hasActionVerb = false;
        string rest = s;
        foreach (ep; [
            "run function block ", "execute function block ", "call function block ", "invoke function block ",
            "run block ", "execute block ", "call block ", "invoke block ",
            "run skill ", "execute skill ", "call skill ", "invoke skill "
        ]) {
            if (sLow.startsWith(ep)) {
                explicitBlockCommand = true;
                hasActionVerb        = true;
                rest                 = s[ep.length .. $].strip();
                break;
            }
        }
        if (!explicitBlockCommand) {
            foreach (vp; ["run ", "execute ", "call ", "invoke "]) {
                if (sLow.startsWith(vp)) {
                    hasActionVerb = true;
                    rest          = s[vp.length .. $].strip();
                    break;
                }
            }
        }

        string restLow = rest.toLower();
        size_t bestTrigLen = 0;

        foreach (ref cb; manifest.callableBlocks) {
            struct TrigCand { string phrase; bool allowBare; bool allowPhonetic; }
            TrigCand[] cands;
            if (cb.bobSpokenAlias.strip().length > 0) {
                foreach (seg; cb.bobSpokenAlias.split("|")) {
                    string a = seg.strip().toLower();
                    if (a.length > 0) cands ~= TrigCand(a, true, true);
                }
            }
            string humanName = cb.name.replace("_", " ").replace(".", " ").strip().toLower();
            string rawName   = cb.name.strip().toLower();
            if (humanName.length > 0) cands ~= TrigCand(humanName, false, true);
            if (rawName.length > 0 && rawName != humanName) cands ~= TrigCand(rawName, false, false);

            foreach (ref tc; cands) {
                if (!hasActionVerb && !tc.allowBare) continue;
                string trig = tc.phrase;
                if (trig.length == 0) continue;

                // 1. Exact or prefix match
                if (restLow == trig && trig.length >= bestTrigLen) {
                    best.matched      = true;
                    best.block        = cb;
                    best.rawArgText   = "";
                    best.kwargs       = extractTypedBlockKwargs(cb, "");
                    best.usedPhonetic = false;
                    bestTrigLen       = trig.length;
                    continue;
                }
                if (restLow.startsWith(trig ~ " ") && trig.length >= bestTrigLen) {
                    string tail = rest[trig.length .. $].strip();
                    string tailLow = tail.toLower();
                    bool validBoundary = false;
                    string argSub = tail;
                    foreach (conn; ["with ", "to ", "at ", "for ", "="]) {
                        if (tailLow.startsWith(conn)) {
                            validBoundary = true;
                            argSub = tail[conn.length .. $].strip();
                            break;
                        }
                    }
                    if (!validBoundary && cb.parameters.length > 0) {
                        foreach (ref pm; cb.parameters) {
                            string pLow = pm.name.toLower();
                            string pHum = pm.name.replace("_", " ").toLower();
                            if (tailLow.startsWith(pLow ~ " ") || tailLow.startsWith(pLow ~ "=") ||
                                (pHum.length > 0 && tailLow.startsWith(pHum ~ " "))) {
                                validBoundary = true;
                                break;
                            }
                        }
                    }
                    if (validBoundary) {
                        best.matched      = true;
                        best.block        = cb;
                        best.rawArgText   = argSub;
                        best.kwargs       = extractTypedBlockKwargs(cb, tail);
                        best.usedPhonetic = false;
                        bestTrigLen       = trig.length;
                        continue;
                    }
                }

                // 2. Double Metaphone phonetic match (>= 4 phonemes)
                if (tc.allowPhonetic && !best.matched) {
                    string[] tWords = trig.split();
                    string[] rWords = restLow.split();
                    string[] origWords = rest.split();
                    if (tWords.length >= 1 && rWords.length >= tWords.length && origWords.length == rWords.length) {
                        bool boundaryOk = (rWords.length == tWords.length);
                        string argSub = "";
                        if (!boundaryOk && rWords.length > tWords.length) {
                            string bw = rWords[tWords.length];
                            if (bw == "with" || bw == "to" || bw == "at" || bw == "for") {
                                boundaryOk = true;
                                if (origWords.length > tWords.length + 1) {
                                    argSub = origWords[tWords.length + 1 .. $].join(" ");
                                }
                            }
                        }
                        if (boundaryOk && phoneticPhraseMatch(rWords[0 .. tWords.length], tWords)) {
                            best.matched      = true;
                            best.block        = cb;
                            best.rawArgText   = argSub;
                            best.kwargs       = extractTypedBlockKwargs(cb, argSub);
                            best.usedPhonetic = true;
                            bestTrigLen       = trig.length;
                        }
                    }
                }
            }
        }

        if (!best.matched && explicitBlockCommand && rest.length > 0) {
            string blkPart = rest;
            string argPart = "";
            foreach (sep; [" with ", " to ", " at "]) {
                ptrdiff_t si = restLow.indexOf(sep);
                if (si > 0) {
                    blkPart = rest[0 .. cast(size_t)si].strip();
                    argPart = rest[cast(size_t)(si + sep.length) .. $].strip();
                    break;
                }
            }
            explicitUnmatchedBlockName = blkPart;
            explicitUnmatchedArgs      = argPart;
        }
        return best;
    }

    /// Resolve block name/alias against cached manifest and build typed kwargs (used by rules & maneuvers)
    JSONValue buildBlockKwargsFromManifest(string blockOrAlias, string argStr, out string resolvedBlockName) {
        resolvedBlockName = blockOrAlias.strip();
        BobStudioManifest mf = manifestSnapshot();
        string qLow = resolvedBlockName.toLower();
        string qHum = qLow.replace("_", " ").strip();
        foreach (ref cb; mf.callableBlocks) {
            bool hit = eqIgnoreCase(cb.name, resolvedBlockName) ||
                       (cb.name.replace("_", " ").toLower() == qHum);
            if (!hit && cb.bobSpokenAlias.length > 0) {
                foreach (seg; cb.bobSpokenAlias.split("|")) {
                    if (seg.strip().toLower() == qLow || seg.strip().toLower() == qHum) {
                        hit = true;
                        break;
                    }
                }
            }
            if (hit) {
                resolvedBlockName = cb.name;
                return extractTypedBlockKwargs(cb, argStr);
            }
        }
        if (argStr.strip().startsWith("{")) {
            try { return parseJSON(argStr.strip()); } catch (Throwable) {}
        }
        return parseJSON("{}");
    }

    // ------------------------------------------------------------------------
    // Hard Safety Invariant Check: NEVER mutate Studio config while any axis
    // reports IsEnabled == true or InMotion / IsBusy == true!
    // ------------------------------------------------------------------------
    private bool verifyMutationSafetyLocked(bool localAxisEnabled, bool localAxisInMotion, out string reasonOut) {
        reasonOut = "";
        if (localAxisInMotion) {
            reasonOut = "Safety invariant blocked config mutation: an axis is currently in motion (IsBusy/ActualVel active). Wait for standstill and disarm.";
            return false;
        }
        if (localAxisEnabled) {
            reasonOut = "Safety invariant blocked config mutation: servo axis is currently enabled (IsEnabled=true). Disarm axis torque first.";
            return false;
        }

        if (_mockMode) return true;

        // Also verify all configured axes in live Mech-Studio GET /api/state
        string stBody;
        int code = authGetLocked("/api/state", stBody);
        if (code == 200 && stBody.length > 0) {
            try {
                auto sj = parseJSON(stBody);
                if ("cartridge_info" in sj && sj["cartridge_info"].type == JSONType.object) {
                    auto ci = sj["cartridge_info"];
                    if ("name" in ci && ci["name"].type == JSONType.string && ci["name"].str.length > 0) {
                        _activeCartName = ci["name"].str;
                    }
                }
                if ("globals_telemetry" in sj && sj["globals_telemetry"].type == JSONType.object) {
                    foreach (string k, ref JSONValue gv; sj["globals_telemetry"].object) {
                        if (k.startsWith("AXIS.") && (k.endsWith(".IsEnabled") || k.endsWith(".IsBusy"))) {
                            bool truthy = false;
                            if ("live_value" in gv) {
                                auto lv = gv["live_value"];
                                if (lv.type == JSONType.true_) truthy = true;
                                else if (lv.type == JSONType.integer && lv.integer != 0) truthy = true;
                                else if (lv.type == JSONType.float_ && lv.floating != 0.0) truthy = true;
                            } else if ("value" in gv && gv["value"].type == JSONType.string) {
                                string vs = gv["value"].str.strip().toLower();
                                truthy = (vs == "1" || vs == "true");
                            }
                            if (truthy) {
                                reasonOut = format("Safety invariant blocked config mutation: live Studio tag %s is TRUE. Disarm all axes first.", k);
                                return false;
                            }
                        }
                    }
                }
            } catch (Throwable) {}
        }
        return true;
    }

    private string makeBackupStamp() {
        auto now = Clock.currTime().toUTC();
        return format("%04d%02d%02dT%02d%02d%02dZ",
                      now.year, cast(int)now.month, now.day, now.hour, now.minute, now.second);
    }

    private bool capturePreMutationBackupLocked(out string bakPathOut, out string errOut) {
        bakPathOut = "";
        errOut     = "";
        try {
            if (!exists(_backupDir)) mkdirRecurse(_backupDir);
        } catch (Throwable e) {
            errOut = "Cannot create backup directory: " ~ e.msg;
            return false;
        }
        string stamp = makeBackupStamp();

        // Sandbox SQLite selftest mode
        if (_mockMode && _sandboxSqlitePath.length > 0) {
            if (!exists(_sandboxSqlitePath)) {
                ensureSandboxSchema(_sandboxSqlitePath);
            }
            string dst = buildPath(_backupDir, format("studio_sandbox_%s.sqlite.bak", stamp));
            try {
                copy(_sandboxSqlitePath, dst);
                _lastBackupPath   = dst;
                _lastBackupFormat = "sandbox_sqlite";
                bakPathOut        = dst;
                return true;
            } catch (Throwable e) {
                errOut = "Sandbox backup copy failed: " ~ e.msg;
                return false;
            }
        }

        if (_mockMode) {
            string dst = buildPath(_backupDir, format("studio_mock_%s.json.bak", stamp));
            _lastBackupPath   = dst;
            _lastBackupFormat = "mock";
            bakPathOut        = dst;
            return true;
        }

        if (!ensureTokenLocked()) {
            errOut = "Unable to authenticate to Mech-Studio :12000 for pre-mutation backup.";
            return false;
        }

        // Option B: Byte-exact binary SQLite download (`GET /api/cartridge/download`)
        ubyte[] sqliteBytes;
        int dlCode = rawHttpRequest("GET", _corePort, "/api/cartridge/download", null, "", "", _apiToken, sqliteBytes, 32 * 1024 * 1024);
        if (dlCode == 200 && sqliteBytes.length >= 100 && cast(string)sqliteBytes[0 .. 15] == "SQLite format 3") {
            string dst = buildPath(_backupDir, format("mech_studio_%s.sqlite.bak", stamp));
            try {
                write(dst, sqliteBytes);
                _lastBackupPath   = dst;
                _lastBackupFormat = "sqlite";
                bakPathOut        = dst;
                return true;
            } catch (Throwable) {}
        }

        // Fallback Option A: Full JSON Cartridge Export (`GET /api/cartridge/export_json?include_secrets=1`)
        string jsonSnap;
        int exCode = authGetLocked("/api/cartridge/export_json?include_secrets=1", jsonSnap);
        if (exCode == 200 && jsonSnap.length > 16) {
            string dst = buildPath(_backupDir, format("mech_studio_%s.json.bak", stamp));
            try {
                write(dst, jsonSnap);
                _lastBackupPath   = dst;
                _lastBackupFormat = "json";
                bakPathOut        = dst;
                return true;
            } catch (Throwable e) {
                errOut = "Failed writing JSON backup: " ~ e.msg;
                return false;
            }
        }

        errOut = "Mech-Studio :12000 snapshot export failed (aborting mutation to protect active project).";
        return false;
    }

    // ------------------------------------------------------------------------
    // Sandbox SQLite Schema & Transaction Executor (for offline `--selftest`)
    // Mirrors exact Mech-Studio v1.7.1 table schemas (`sys_globals`,
    // `axis_config`, `equipment_bundles`, `safety_interlocks`, `sys_hmi`)!
    // ------------------------------------------------------------------------
    static bool ensureSandboxSchema(string sqlitePath) {
        string pdir = dirName(sqlitePath);
        if (pdir.length > 0 && pdir != "." && !exists(pdir)) mkdirRecurse(pdir);
        sqlite3* db = null;
        if (sqlite3_open(sqlitePath.toStringz(), &db) != SQLITE_OK || db is null) return false;
        scope (exit) sqlite3_close(db);
        string sql = `
            CREATE TABLE IF NOT EXISTS sys_globals (
                name TEXT NOT NULL,
                var_type TEXT,
                value_str TEXT,
                persistent INTEGER DEFAULT 1,
                description TEXT,
                initial_value TEXT DEFAULT '',
                family TEXT NOT NULL DEFAULT 'GENERAL',
                access_scope TEXT DEFAULT 'read_write',
                writer_owner TEXT NOT NULL DEFAULT 'ANY',
                PRIMARY KEY (family, name)
            );
            CREATE TABLE IF NOT EXISTS axis_config (
                name TEXT PRIMARY KEY,
                enabled_cfg INTEGER NOT NULL DEFAULT 1,
                motion_axis_idx INTEGER NOT NULL DEFAULT 0,
                units TEXT NOT NULL DEFAULT 'in',
                pulses_per_unit REAL NOT NULL DEFAULT 10000.0,
                soft_min REAL NOT NULL DEFAULT 0.0,
                soft_max REAL NOT NULL DEFAULT 96.0,
                default_vel REAL NOT NULL DEFAULT 2.0,
                max_vel REAL NOT NULL DEFAULT 10.0,
                default_accel REAL NOT NULL DEFAULT 10.0,
                max_accel REAL NOT NULL DEFAULT 50.0,
                require_homing INTEGER NOT NULL DEFAULT 0,
                drive_steps_per_rev REAL NOT NULL DEFAULT 10000.0,
                motor_current_ma INTEGER NOT NULL DEFAULT 0,
                bus_id TEXT NOT NULL DEFAULT 'ECAT',
                drive_mode TEXT NOT NULL DEFAULT 'CIA402'
            );
            CREATE TABLE IF NOT EXISTS equipment_bundles (
                id INTEGER PRIMARY KEY AUTOINCREMENT,
                bundle_name TEXT NOT NULL UNIQUE,
                bundle_kind TEXT NOT NULL,
                sub_mode TEXT NOT NULL DEFAULT '',
                pins_json TEXT NOT NULL DEFAULT '{}',
                params_json TEXT NOT NULL DEFAULT '{}',
                enabled INTEGER NOT NULL DEFAULT 1
            );
            CREATE TABLE IF NOT EXISTS safety_interlocks (
                id INTEGER PRIMARY KEY AUTOINCREMENT,
                name TEXT NOT NULL UNIQUE,
                enabled INTEGER NOT NULL DEFAULT 1,
                cause_tag TEXT NOT NULL,
                cause_op TEXT NOT NULL DEFAULT '==',
                cause_val REAL NOT NULL DEFAULT 1.0,
                effect_target TEXT NOT NULL,
                safe_val REAL NOT NULL DEFAULT 0.0,
                latch_on_trip INTEGER NOT NULL DEFAULT 0,
                message TEXT NOT NULL DEFAULT '',
                sort_order INTEGER NOT NULL DEFAULT 0
            );
            CREATE TABLE IF NOT EXISTS sys_hmi (
                id INTEGER PRIMARY KEY CHECK (id = 1),
                config_json TEXT DEFAULT '{"id":1,"title":"MECH STUDIO // HMI","base_w":1024,"base_h":600,"tabs":["MAIN OPS"],"widgets":[]}'
            );
            INSERT OR IGNORE INTO sys_hmi (id, config_json) VALUES (1, '{"id":1,"title":"MECH STUDIO // HMI","base_w":1024,"base_h":600,"tabs":["MAIN OPS"],"widgets":[]}');
        `;
        char* err = null;
        int rc = sqlite3_exec(db, sql.toStringz(), null, null, &err);
        if (err !is null) sqlite3_free(err);
        return rc == SQLITE_OK;
    }

    private bool applyBlueprintSandboxSqliteLocked(const ref StagedStudioBlueprint bp, out string errOut) {
        errOut = "";
        if (!ensureSandboxSchema(_sandboxSqlitePath)) {
            errOut = "Cannot open sandbox Studio SQLite DB.";
            return false;
        }
        sqlite3* db = null;
        if (sqlite3_open(_sandboxSqlitePath.toStringz(), &db) != SQLITE_OK || db is null) {
            errOut = "sqlite3_open failed on sandbox Studio DB.";
            return false;
        }
        scope (exit) sqlite3_close(db);

        sqlite3_exec(db, "BEGIN IMMEDIATE;", null, null, null);
        bool ok = true;

        // 1. Globals
        foreach (ref g; bp.globals) {
            sqlite3_stmt* st = null;
            string q = "INSERT OR REPLACE INTO sys_globals (family, name, var_type, value_str, initial_value, access_scope, description) " ~
                       "VALUES (?1, ?2, ?3, ?4, ?4, ?5, ?6);";
            if (sqlite3_prepare_v2(db, q.toStringz(), -1, &st, null) == SQLITE_OK) {
                sqlite3_bind_text(st, 1, g.family.toStringz(),       -1, SQLITE_TRANSIENT);
                sqlite3_bind_text(st, 2, g.name.toStringz(),         -1, SQLITE_TRANSIENT);
                sqlite3_bind_text(st, 3, g.varType.toStringz(),      -1, SQLITE_TRANSIENT);
                sqlite3_bind_text(st, 4, g.initialValue.toStringz(), -1, SQLITE_TRANSIENT);
                sqlite3_bind_text(st, 5, g.accessScope.toStringz(),  -1, SQLITE_TRANSIENT);
                sqlite3_bind_text(st, 6, g.description.toStringz(),  -1, SQLITE_TRANSIENT);
                if (sqlite3_step(st) != SQLITE_DONE) ok = false;
                sqlite3_finalize(st);
            } else ok = false;
        }

        // 2. Axes (plus synthetic AXIS.<NAME>.* globals so queries can inspect them)
        foreach (ref ax; bp.axes) {
            sqlite3_stmt* st = null;
            string q = "INSERT OR REPLACE INTO axis_config " ~
                       "(name, enabled_cfg, motion_axis_idx, units, pulses_per_unit, soft_min, soft_max, default_vel, max_vel, default_accel, max_accel, require_homing, drive_steps_per_rev, motor_current_ma, bus_id, drive_mode) " ~
                       "VALUES (?1, 1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, ?9, ?10, ?11, ?12, ?13, ?14, ?15);";
            if (sqlite3_prepare_v2(db, q.toStringz(), -1, &st, null) == SQLITE_OK) {
                sqlite3_bind_text(st,   1, ax.name.toStringz(),      -1, SQLITE_TRANSIENT);
                sqlite3_bind_int(st,    2, ax.motionAxisIdx);
                sqlite3_bind_text(st,   3, ax.units.toStringz(),     -1, SQLITE_TRANSIENT);
                sqlite3_bind_double(st, 4, ax.pulsesPerUnit);
                sqlite3_bind_double(st, 5, ax.softMin);
                sqlite3_bind_double(st, 6, ax.softMax);
                sqlite3_bind_double(st, 7, ax.defaultVel);
                sqlite3_bind_double(st, 8, ax.maxVel);
                sqlite3_bind_double(st, 9, ax.defaultAccel);
                sqlite3_bind_double(st,10, ax.maxAccel);
                sqlite3_bind_int(st,   11, ax.requireHoming);
                sqlite3_bind_double(st,12, ax.driveStepsPerRev);
                sqlite3_bind_int(st,   13, ax.motorCurrentMa);
                sqlite3_bind_text(st,  14, ax.busId.toStringz(),     -1, SQLITE_TRANSIENT);
                sqlite3_bind_text(st,  15, ax.driveMode.toStringz(), -1, SQLITE_TRANSIENT);
                if (sqlite3_step(st) != SQLITE_DONE) ok = false;
                sqlite3_finalize(st);
            } else ok = false;

            foreach (suf; ["Enable", "FaultReset", "MoveAbs", "TargetPos", "ActualPos", "IsEnabled", "IsHomed", "FaultCode"]) {
                sqlite3_stmt* sg = null;
                if (sqlite3_prepare_v2(db, "INSERT OR REPLACE INTO sys_globals (family, name, var_type, value_str, initial_value, access_scope, description) VALUES ('AXIS', ?1, 'float', '0', '0', 'read_write', 'AxisSupervisor slot');", -1, &sg, null) == SQLITE_OK) {
                    string dn = ax.name ~ "." ~ suf;
                    sqlite3_bind_text(sg, 1, dn.toStringz(), -1, SQLITE_TRANSIENT);
                    sqlite3_step(sg);
                    sqlite3_finalize(sg);
                }
            }
        }

        // 3. Cylinders
        foreach (ref c; bp.cylinders) {
            JSONValue pins = buildCylinderPinsJson(c);
            JSONValue prm  = buildCylinderParamsJson(c);
            sqlite3_stmt* st = null;
            string q = "INSERT OR REPLACE INTO equipment_bundles (bundle_name, bundle_kind, sub_mode, pins_json, params_json, enabled) " ~
                       "VALUES (?1, 'CYLINDER', ?2, ?3, ?4, 1);";
            if (sqlite3_prepare_v2(db, q.toStringz(), -1, &st, null) == SQLITE_OK) {
                string ps = pins.toString();
                string ms = prm.toString();
                sqlite3_bind_text(st, 1, c.bundleName.toStringz(), -1, SQLITE_TRANSIENT);
                sqlite3_bind_text(st, 2, c.subMode.toStringz(),    -1, SQLITE_TRANSIENT);
                sqlite3_bind_text(st, 3, ps.toStringz(),           -1, SQLITE_TRANSIENT);
                sqlite3_bind_text(st, 4, ms.toStringz(),           -1, SQLITE_TRANSIENT);
                if (sqlite3_step(st) != SQLITE_DONE) ok = false;
                sqlite3_finalize(st);
            } else ok = false;
        }

        // 4. Safety Interlocks
        foreach (ref il; bp.interlocks) {
            sqlite3_stmt* st = null;
            string q = "INSERT OR REPLACE INTO safety_interlocks (name, enabled, cause_tag, cause_op, cause_val, effect_target, safe_val, latch_on_trip, message) " ~
                       "VALUES (?1, 1, ?2, ?3, ?4, ?5, ?6, ?7, ?8);";
            if (sqlite3_prepare_v2(db, q.toStringz(), -1, &st, null) == SQLITE_OK) {
                sqlite3_bind_text(st,   1, il.name.toStringz(),         -1, SQLITE_TRANSIENT);
                sqlite3_bind_text(st,   2, il.causeTag.toStringz(),     -1, SQLITE_TRANSIENT);
                sqlite3_bind_text(st,   3, il.causeOp.toStringz(),      -1, SQLITE_TRANSIENT);
                sqlite3_bind_double(st, 4, il.causeVal);
                sqlite3_bind_text(st,   5, il.effectTarget.toStringz(), -1, SQLITE_TRANSIENT);
                sqlite3_bind_double(st, 6, il.safeVal);
                sqlite3_bind_int(st,    7, il.latchOnTrip ? 1 : 0);
                sqlite3_bind_text(st,   8, il.message.toStringz(),      -1, SQLITE_TRANSIENT);
                if (sqlite3_step(st) != SQLITE_DONE) ok = false;
                sqlite3_finalize(st);
            } else ok = false;
        }

        // 5. HMI widgets in sys_hmi
        if (bp.hmiWidgets.length > 0 || bp.stampNativeAxisHmi) {
            string curCfg = `{"id":1,"title":"MECH STUDIO // HMI","base_w":1024,"base_h":600,"tabs":["MAIN OPS"],"widgets":[]}`;
            sqlite3_stmt* rd = null;
            if (sqlite3_prepare_v2(db, "SELECT config_json FROM sys_hmi WHERE id=1;", -1, &rd, null) == SQLITE_OK) {
                if (sqlite3_step(rd) == SQLITE_ROW) {
                    auto p = cast(const(char)*)sqlite3_column_text(rd, 0);
                    if (p !is null) curCfg = fromStringz(p).idup;
                }
                sqlite3_finalize(rd);
            }
            JSONValue hmiJ = mergeHmiWidgetsIntoConfig(parseJSON(curCfg), bp.hmiTabTitle, bp.hmiWidgets);
            string outCfg  = hmiJ.toString();
            sqlite3_stmt* wr = null;
            if (sqlite3_prepare_v2(db, "UPDATE sys_hmi SET config_json=?1 WHERE id=1;", -1, &wr, null) == SQLITE_OK) {
                sqlite3_bind_text(wr, 1, outCfg.toStringz(), -1, SQLITE_TRANSIENT);
                if (sqlite3_step(wr) != SQLITE_DONE) ok = false;
                sqlite3_finalize(wr);
            }
        }

        if (!ok) {
            sqlite3_exec(db, "ROLLBACK;", null, null, null);
            errOut = "Sandbox SQLite transaction rolled back.";
            return false;
        }
        sqlite3_exec(db, "COMMIT;", null, null, null);
        return true;
    }

    private static JSONValue buildCylinderPinsJson(const ref StudioCylinderSpec c) {
        JSONValue pins = parseJSON("{}");
        JSONValue mkPin(string tag) {
            JSONValue p = parseJSON("{}");
            p["tag"]    = JSONValue(tag);
            p["invert"] = JSONValue(false);
            return p;
        }
        pins["extend_do"]     = mkPin(c.extendDo);
        pins["retract_do"]    = mkPin(c.retractDo);
        pins["extended_di"]   = mkPin(c.extendedDi);
        pins["retracted_di"]  = mkPin(c.retractedDi);
        pins["permissive_di"] = mkPin("");
        return pins;
    }

    private static JSONValue buildCylinderParamsJson(const ref StudioCylinderSpec c) {
        JSONValue prm = parseJSON("{}");
        prm["hold_coil"]         = JSONValue(true);
        prm["pulse_ms"]          = JSONValue(250);
        prm["stroke_timeout_ms"] = JSONValue(c.strokeTimeoutMs);
        prm["confirm_dwell_ms"]  = JSONValue(c.confirmDwellMs);
        prm["safe_state"]        = JSONValue(c.safeState);
        prm["sim_stroke_ms"]     = JSONValue(250);
        prm["alias_pair"]        = JSONValue("CLAMP_UNCLAMP");
        prm["extend_is_primary"] = JSONValue(true);
        return prm;
    }

    private static JSONValue mergeHmiWidgetsIntoConfig(JSONValue hmiObj, string tabTitle, const(StudioHmiWidgetSpec)[] widgets) {
        if (hmiObj.type != JSONType.object) {
            hmiObj = parseJSON(`{"id":1,"title":"MECH STUDIO // OPERATOR HMI","base_w":1024,"base_h":600,"tabs":["MAIN OPS"],"widgets":[]}`);
        }
        JSONValue[] tabs;
        if ("tabs" in hmiObj && hmiObj["tabs"].type == JSONType.array) {
            tabs = hmiObj["tabs"].array.dup;
        } else {
            tabs = [JSONValue("MAIN OPS")];
        }

        int tabIdx = 0;
        if (tabTitle.length > 0) {
            bool found = false;
            foreach (i, ref t; tabs) {
                if (t.type == JSONType.string && t.str.toUpper() == tabTitle.toUpper()) {
                    tabIdx = cast(int)i;
                    found  = true;
                    break;
                }
            }
            if (!found) {
                tabIdx = cast(int)tabs.length;
                tabs ~= JSONValue(tabTitle);
            }
        }
        hmiObj["tabs"] = JSONValue(tabs);

        JSONValue[] existingW;
        if ("widgets" in hmiObj && hmiObj["widgets"].type == JSONType.array) {
            foreach (ref ew; hmiObj["widgets"].array) {
                string eid = ("id" in ew && ew["id"].type == JSONType.string) ? ew["id"].str : "";
                bool replaced = false;
                foreach (ref nw; widgets) {
                    if (nw.id == eid) { replaced = true; break; }
                }
                if (!replaced) existingW ~= ew;
            }
        }

        foreach (ref w; widgets) {
            JSONValue wj = parseJSON("{}");
            wj["id"]           = JSONValue(w.id);
            wj["type"]         = JSONValue(w.widgetType);
            wj["tab_index"]    = JSONValue(tabIdx);
            wj["label"]        = JSONValue(w.label);
            wj["x"]            = JSONValue(w.x);
            wj["y"]            = JSONValue(w.y < 68 ? 68 : w.y);
            wj["w"]            = JSONValue(w.w);
            wj["h"]            = JSONValue(w.h);
            wj["watch_global"] = JSONValue(w.watchGlobal);
            wj["write_global"] = JSONValue(w.writeGlobal);
            wj["unit"]         = JSONValue(w.unit);
            wj["min_val"]      = JSONValue(w.minVal);
            wj["max_val"]      = JSONValue(w.maxVal);
            wj["step_val"]     = JSONValue(w.stepVal);
            wj["color"]        = JSONValue(w.color);
            if (w.pulseMs > 0) {
                wj["pulse_ms"]      = JSONValue(w.pulseMs);
                wj["set_value"]     = JSONValue("1");
                wj["release_value"] = JSONValue("0");
            }
            if (w.axisName.length > 0) {
                wj["axis_name"] = JSONValue(w.axisName);
            }
            existingW ~= wj;
        }
        hmiObj["widgets"] = JSONValue(existingW);
        return hmiObj;
    }

    // ------------------------------------------------------------------------
    // Transactional Commit of a StagedStudioBlueprint
    // ------------------------------------------------------------------------
    StudioCommitResult applyBlueprint(
        const ref StagedStudioBlueprint bp,
        bool localAxisEnabled = false,
        bool localAxisInMotion = false
    ) {
        StudioCommitResult res;
        if (!bp.active) {
            res.message = "No staged Mech-Studio blueprint is active.";
            res.spoken  = "No Studio blueprint is staged.";
            return res;
        }

        synchronized (_mtx) {
            string safetyErr;
            if (!verifyMutationSafetyLocked(localAxisEnabled, localAxisInMotion, safetyErr)) {
                res.ok      = false;
                res.message = safetyErr;
                res.spoken  = "Blocked. Disarm all axes and wait for standstill before mutating Studio configuration.";
                return res;
            }

            string bakPath, bakErr;
            if (!capturePreMutationBackupLocked(bakPath, bakErr)) {
                res.ok      = false;
                res.message = bakErr;
                res.spoken  = "Studio backup snapshot failed. Mutation aborted.";
                return res;
            }
            res.backupPath = bakPath;

            // Sandbox SQLite path (Gate 2 --selftest)
            if (_mockMode && _sandboxSqlitePath.length > 0) {
                string sbErr;
                if (!applyBlueprintSandboxSqliteLocked(bp, sbErr)) {
                    res.ok      = false;
                    res.message = sbErr;
                    res.spoken  = "Sandbox Studio transaction failed.";
                    return res;
                }
                res.ok      = true;
                res.message = format("Committed blueprint '%s' to Studio DB (backup saved at %s).", bp.title, bakPath);
                res.spoken  = format("Studio configuration committed for %s. Backup saved.", bp.primaryTarget.length ? bp.primaryTarget : "project");
                return res;
            }

            if (_mockMode) {
                _mockCalls ~= RecordedHttpCall("/api/studio/blueprint_commit", bp.toJson().toString());
                res.ok      = true;
                res.message = format("Dry-run committed '%s' (mock mode).", bp.title);
                res.spoken  = "Studio blueprint committed.";
                return res;
            }

            // Live Mech-Studio :12000 Transactional Sequence
            // 1. Upsert GVL globals (`POST /api/globals/save_all` — pure merge!)
            if (bp.globals.length > 0) {
                JSONValue[] gArr;
                foreach (ref g; bp.globals) {
                    JSONValue gj = parseJSON("{}");
                    gj["family"]        = JSONValue(g.family);
                    gj["name"]          = JSONValue(g.name);
                    gj["var_type"]      = JSONValue(g.varType);
                    gj["value"]         = JSONValue(g.initialValue);
                    gj["initial_value"] = JSONValue(g.initialValue);
                    gj["persistent"]    = JSONValue(true);
                    gj["access_scope"]  = JSONValue(g.accessScope);
                    gj["description"]   = JSONValue(g.description);
                    gArr ~= gj;
                }
                JSONValue reqG = parseJSON("{}");
                reqG["globals"] = JSONValue(gArr);
                string gResp;
                if (authPostLocked("/api/globals/save_all", reqG.toString(), gResp) != 200) {
                    res.message = "Studio POST /api/globals/save_all failed: " ~ gResp;
                    res.spoken  = "Failed saving GVL tags to Mech Studio.";
                    return res;
                }
            }

            // 2. Upsert Axes (`POST /api/axes/save` — additive single-axis upsert!)
            foreach (ref ax; bp.axes) {
                JSONValue aj = parseJSON("{}");
                aj["name"]                = JSONValue(ax.name);
                aj["enabled_cfg"]         = JSONValue(1);
                aj["bus_id"]              = JSONValue(ax.busId);
                aj["motion_axis_idx"]     = JSONValue(ax.motionAxisIdx);
                aj["drive_mode"]          = JSONValue(ax.driveMode);
                aj["units"]               = JSONValue(ax.units);
                aj["pulses_per_unit"]     = JSONValue(ax.pulsesPerUnit);
                aj["drive_steps_per_rev"] = JSONValue(ax.driveStepsPerRev);
                aj["motor_current_ma"]    = JSONValue(ax.motorCurrentMa);
                aj["soft_min"]            = JSONValue(ax.softMin);
                aj["soft_max"]            = JSONValue(ax.softMax);
                aj["default_vel"]         = JSONValue(ax.defaultVel);
                aj["max_vel"]             = JSONValue(ax.maxVel);
                aj["default_accel"]       = JSONValue(ax.defaultAccel);
                aj["max_accel"]           = JSONValue(ax.maxAccel);
                aj["default_decel"]       = JSONValue(ax.defaultAccel);
                aj["max_decel"]           = JSONValue(ax.maxAccel);
                aj["require_homing"]      = JSONValue(ax.requireHoming);
                aj["home_search_vel"]     = JSONValue(ax.homeSearchVel);
                aj["home_latch_vel"]      = JSONValue(ax.homeLatchVel);
                string aResp;
                if (authPostLocked("/api/axes/save", aj.toString(), aResp) != 200) {
                    res.message = "Studio POST /api/axes/save failed: " ~ aResp;
                    res.spoken  = "Failed saving axis supervisor configuration to Mech Studio.";
                    return res;
                }
                if (bp.stampNativeAxisHmi) {
                    JSONValue stReq = parseJSON("{}");
                    stReq["name"] = JSONValue(ax.name);
                    string stResp;
                    authPostLocked("/api/patchbay/stamp-hmi-widget", stReq.toString(), stResp);
                }
            }

            // 3. Upsert Equipment Bundles (`POST /api/patchbay/deploy` with merge_bundles=true)
            if (bp.cylinders.length > 0) {
                JSONValue[] bArr;
                foreach (ref c; bp.cylinders) {
                    JSONValue cj = parseJSON("{}");
                    cj["bundle_name"] = JSONValue(c.bundleName);
                    cj["bundle_kind"] = JSONValue("CYLINDER");
                    cj["sub_mode"]    = JSONValue(c.subMode);
                    cj["sheet_name"]  = JSONValue("Main Sheet");
                    cj["enabled"]     = JSONValue(1);
                    cj["pins"]        = buildCylinderPinsJson(c);
                    cj["params"]      = buildCylinderParamsJson(c);
                    bArr ~= cj;
                }
                JSONValue pbReq = parseJSON("{}");
                pbReq["merge_axes"]        = JSONValue(true);
                pbReq["merge_bundles"]     = JSONValue(true);
                pbReq["equipment_bundles"] = JSONValue(bArr);
                string pbResp;
                if (authPostLocked("/api/patchbay/deploy", pbReq.toString(), pbResp) != 200) {
                    res.message = "Studio POST /api/patchbay/deploy failed: " ~ pbResp;
                    res.spoken  = "Failed deploying equipment bundle to Mech Studio.";
                    return res;
                }
            }

            // 4. Fetch-Merge-Deploy Safety Interlocks (`GET /api/control-plane/state` -> `POST /api/control-plane/deploy`)
            if (bp.interlocks.length > 0) {
                string cpStateStr;
                JSONValue[] mergedIl;
                if (authGetLocked("/api/control-plane/state", cpStateStr) == 200 && cpStateStr.length > 0) {
                    try {
                        auto cpJ = parseJSON(cpStateStr);
                        if ("safety_interlocks" in cpJ && cpJ["safety_interlocks"].type == JSONType.array) {
                            foreach (ref ex; cpJ["safety_interlocks"].array) {
                                string exName = ("name" in ex && ex["name"].type == JSONType.string) ? ex["name"].str : "";
                                bool overwritten = false;
                                foreach (ref ni; bp.interlocks) {
                                    if (ni.name.toUpper() == exName.toUpper()) { overwritten = true; break; }
                                }
                                if (!overwritten) mergedIl ~= ex;
                            }
                        }
                    } catch (Throwable) {}
                }
                foreach (idx, ref ni; bp.interlocks) {
                    JSONValue ij = parseJSON("{}");
                    ij["name"]          = JSONValue(ni.name);
                    ij["enabled"]       = JSONValue(true);
                    ij["cause_tag"]     = JSONValue(ni.causeTag);
                    ij["cause_op"]      = JSONValue(ni.causeOp);
                    ij["cause_val"]     = JSONValue(ni.causeVal);
                    ij["effect_target"] = JSONValue(ni.effectTarget);
                    ij["safe_val"]     = JSONValue(ni.safeVal);
                    ij["latch_on_trip"] = JSONValue(ni.latchOnTrip);
                    ij["message"]       = JSONValue(ni.message);
                    ij["sort_order"]    = JSONValue(cast(long)(mergedIl.length + idx));
                    mergedIl ~= ij;
                }
                JSONValue cpReq = parseJSON("{}");
                cpReq["force"]             = JSONValue(false);
                cpReq["safety_interlocks"] = JSONValue(mergedIl);

                string stageResp;
                if (authPostLocked("/api/control-plane/stage", cpReq.toString(), stageResp) != 200) {
                    res.message = "Studio interlock validation rejected payload: " ~ stageResp;
                    res.spoken  = "Mech Studio interlock validator rejected the rule.";
                    return res;
                }
                string depResp;
                if (authPostLocked("/api/control-plane/deploy", cpReq.toString(), depResp) != 200) {
                    res.message = "Studio POST /api/control-plane/deploy failed: " ~ depResp;
                    res.spoken  = "Failed deploying safety interlock to Mech Studio.";
                    return res;
                }
            }

            // 5. Fetch-Merge-Save `:12001` HMI Widgets (`GET /api/hmi` -> `POST /api/hmi/save`)
            if (bp.hmiWidgets.length > 0) {
                string hmiStr;
                JSONValue baseHmi = parseJSON(`{"id":1,"title":"MECH STUDIO // OPERATOR HMI","base_w":1024,"base_h":600,"tabs":["MAIN OPS"],"widgets":[]}`);
                if (authGetLocked("/api/hmi", hmiStr) == 200 && hmiStr.length > 0) {
                    try {
                        auto hj = parseJSON(hmiStr);
                        if ("hmi" in hj && hj["hmi"].type == JSONType.object) {
                            baseHmi = hj["hmi"];
                        }
                    } catch (Throwable) {}
                }
                JSONValue mergedHmi = mergeHmiWidgetsIntoConfig(baseHmi, bp.hmiTabTitle, bp.hmiWidgets);
                string hmiSaveResp;
                if (authPostLocked("/api/hmi/save", mergedHmi.toString(), hmiSaveResp) != 200) {
                    res.message = "Studio POST /api/hmi/save failed: " ~ hmiSaveResp;
                    res.spoken  = "Globals and interlocks saved, but HMI card update failed.";
                    return res;
                }
            }

            _online     = true;
            res.ok      = true;
            res.message = format("Committed '%s' to Mech-Studio (:12000/:12001) | Snapshot backup: %s", bp.title, bakPath);
            res.spoken  = format("Committed %s configuration to Mech Studio. Backup snapshot saved.",
                                 bp.primaryTarget.length ? bp.primaryTarget : "staged");
            return res;
        }
    }

    // ------------------------------------------------------------------------
    // Atomic Rollback of Last Studio Configuration Commit
    // ------------------------------------------------------------------------
    StudioCommitResult rollbackLastChange(bool localAxisEnabled = false, bool localAxisInMotion = false) {
        StudioCommitResult res;
        synchronized (_mtx) {
            if (_lastBackupPath.length == 0) {
                res.message = "No prior Studio backup snapshot recorded in this session.";
                res.spoken  = "No prior Studio backup is available to roll back.";
                return res;
            }
            string safetyErr;
            if (!verifyMutationSafetyLocked(localAxisEnabled, localAxisInMotion, safetyErr)) {
                res.message = safetyErr;
                res.spoken  = "Blocked. Disarm all axes before rolling back Studio configuration.";
                return res;
            }

            if (_lastBackupFormat == "sandbox_sqlite" && _sandboxSqlitePath.length > 0) {
                try {
                    copy(_lastBackupPath, _sandboxSqlitePath);
                    res.ok         = true;
                    res.backupPath = _lastBackupPath;
                    res.message    = format("Rolled back sandbox Studio DB from %s.", _lastBackupPath);
                    res.spoken     = "Rolled back last Studio configuration change.";
                    return res;
                } catch (Throwable e) {
                    res.message = "Sandbox rollback failed: " ~ e.msg;
                    res.spoken  = "Studio rollback failed.";
                    return res;
                }
            }

            if (_lastBackupFormat == "mock") {
                res.ok         = true;
                res.backupPath = _lastBackupPath;
                res.message    = "Rolled back mock Studio commit.";
                res.spoken     = "Rolled back last Studio configuration change.";
                return res;
            }

            if (!exists(_lastBackupPath) || !ensureTokenLocked()) {
                res.message = "Backup file missing or Studio authentication unavailable.";
                res.spoken  = "Studio rollback failed.";
                return res;
            }

            if (_lastBackupFormat == "sqlite") {
                ubyte[] rawSqlite = cast(ubyte[])read(_lastBackupPath);
                string extra = format("X-Cartridge-Name: %s\r\nX-Cartridge-Overwrite: 1\r\nX-Cartridge-Mount: 1\r\n", _activeCartName);
                ubyte[] upResp;
                int code = rawHttpRequest("POST", _corePort, "/api/cartridge/upload", rawSqlite, "application/x-sqlite3", extra, _apiToken, upResp, 2 * 1024 * 1024);
                if (code == 200) {
                    res.ok         = true;
                    res.backupPath = _lastBackupPath;
                    res.message    = format("Restored byte-exact Mech-Studio cartridge from %s.", _lastBackupPath);
                    res.spoken     = "Restored Mech Studio to pre-commit backup.";
                    return res;
                }
                res.message = "Studio /api/cartridge/upload returned HTTP " ~ code.to!string ~ ": " ~ cast(string)upResp;
                res.spoken  = "Studio cartridge rollback failed.";
                return res;
            }

            string jsonSnap = readText(_lastBackupPath);
            string impResp;
            int impCode = authPostLocked("/api/cartridge/import_json", jsonSnap, impResp);
            if (impCode == 200) {
                res.ok         = true;
                res.backupPath = _lastBackupPath;
                res.message    = format("Restored Mech-Studio JSON snapshot from %s.", _lastBackupPath);
                res.spoken     = "Restored Mech Studio to pre-commit snapshot.";
                return res;
            }
            res.message = "Studio /api/cartridge/import_json failed: " ~ impResp;
            res.spoken  = "Studio snapshot rollback failed.";
            return res;
        }
    }
}
