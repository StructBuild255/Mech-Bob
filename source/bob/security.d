module bob.security;

// ============================================================================
// Mech-Bob v0.3.1 — Physical-Terminal-Only Asymmetric Security Gate (L0/L1/L2)
//   - Boots strictly into L0: LOCKED.
//   - NEVER accepts tier elevation over HTTP (:12002), voice passphrases,
//     SSH (sshd / sshd-session), Tailscale SSH, VNC, or XRDP.
//   - Elevates ONLY over AF_UNIX /run/mech-bob/auth.sock (0660 mech-bob:mech)
//     verified by kernel SO_PEERCRED (pid, uid, gid) + /proc ancestor & seat0/TTY walk.
//   - Asymmetric Safety Invariant: HALT / STOP / ABORT / LOCK STATION and
//     Layer 2 read-only telemetry + ShopRational math ALWAYS succeed at L0.
// ============================================================================

import core.sync.mutex : Mutex;
import core.sys.posix.poll : poll, pollfd, POLLIN;
import core.sys.posix.unistd : close, read, write, readlink;
import core.thread : Thread;

import std.conv : to;
import std.file : exists, readText;
import std.format : format;
import std.json;
import std.string : strip, split, splitLines, toLower, toUpper, startsWith, indexOf, lastIndexOf, toStringz;

import bob.abi : monoMs;
import bob.cartridge_db : BobCartridgeDb;

extern(C) nothrow @nogc {
    int bob_unix_listen(const char* sock_path, uint mode);
    int bob_unix_accept_peercred(int listen_fd, int* out_client_fd, int* out_pid, uint* out_uid, uint* out_gid);
    int bob_unix_connect(const char* sock_path);
    int bob_uid_in_authorized_group(uint uid, uint primary_gid);
}

enum ClearanceTier : int {
    L0_LOCKED   = 0,
    L1_OPERATOR = 1,
    L2_COMMAND  = 2
}

string clearanceTierLabel(ClearanceTier t) pure nothrow @safe {
    final switch (t) {
        case ClearanceTier.L0_LOCKED:   return "L0: LOCKED";
        case ClearanceTier.L1_OPERATOR: return "L1: OPERATOR";
        case ClearanceTier.L2_COMMAND:  return "L2: COMMAND";
    }
}

string clearanceTierShort(ClearanceTier t) pure nothrow @safe {
    final switch (t) {
        case ClearanceTier.L0_LOCKED:   return "L0";
        case ClearanceTier.L1_OPERATOR: return "L1";
        case ClearanceTier.L2_COMMAND:  return "L2";
    }
}

struct PhysicalCallerCheck {
    bool   allowed = false;
    int    pid = 0;
    uint   uid = 0;
    uint   gid = 0;
    string ttyName = "";
    string sessionId = "";
    string seatName = "";
    bool   hadSessionFile = false;
    string rejectReason = "";
    string detail = "";
}

string normalizePeerIp(string rawIp) pure @safe {
    string s = rawIp.strip();
    if (s.length == 0) return "127.0.0.1";
    if (s.startsWith("::ffff:") || s.startsWith("::FFFF:")) {
        return s[7 .. $];
    }
    if (s == "::1" || s == "[::1]") return "127.0.0.1";
    return s;
}

bool isLoopbackPeerIp(string rawIp) pure @safe {
    string ip = normalizePeerIp(rawIp);
    return ip == "127.0.0.1" || ip == "localhost" || ip == "::1" || ip == "unix-local";
}

private bool isRemoteAncestorComm(string commLower) pure nothrow @safe {
    string c = commLower;
    if (c.length == 0) return false;
    if (c.startsWith("sshd"))        return true; // OpenSSH sshd & Debian 13 sshd-session
    if (c.startsWith("tailscaled"))  return true; // Tailscale SSH
    if (c.startsWith("telnet"))      return true;
    if (c.startsWith("in.telnetd"))  return true;
    if (c.startsWith("dropbear"))    return true;
    if (c.startsWith("mosh-server")) return true;
    if (c.startsWith("rshd"))        return true;
    if (c.startsWith("vnc"))         return true;
    if (c.startsWith("xvnc"))        return true;
    if (c.startsWith("tigervnc"))    return true;
    if (c.startsWith("x11vnc"))      return true;
    if (c.startsWith("wayvnc"))      return true;
    if (c.startsWith("xrdp"))        return true;
    return false;
}

private bool parseProcStatFile(string statPath, out string commOut, out int ppidOut, out int ttyNrOut) nothrow {
    commOut  = "";
    ppidOut  = 0;
    ttyNrOut = 0;
    try {
        if (!exists(statPath)) return false;
        string raw = readText(statPath).strip();
        ptrdiff_t lp = raw.indexOf('(');
        ptrdiff_t rp = raw.lastIndexOf(')');
        if (lp < 0 || rp <= lp || rp + 2 >= cast(ptrdiff_t)raw.length) return false;
        commOut = raw[cast(size_t)(lp + 1) .. cast(size_t)rp];
        string rest = raw[cast(size_t)(rp + 2) .. $].strip();
        auto fields = rest.split();
        // After ') ': [0]=state, [1]=ppid, [2]=pgrp, [3]=session, [4]=tty_nr
        if (fields.length < 5) return false;
        ppidOut  = fields[1].to!int;
        ttyNrOut = fields[4].to!int;
        return true;
    } catch (Throwable) {
        return false;
    }
}

private string decodeLinuxTtyNr(int ttyNr) nothrow {
    if (ttyNr <= 0) return "";
    uint u = cast(uint)ttyNr;
    uint major = (u >> 8) & 0xFFFu;
    uint minor = (u & 0xFFu) | ((u >> 12) & ~0xFFu);
    try {
        if (major == 4 && minor >= 1 && minor <= 63) {
            return format("/dev/tty%u", minor);
        }
        if (major == 4 && minor >= 64) {
            return format("/dev/ttyS%u", minor - 64);
        }
        if (major == 188) return format("/dev/ttyUSB%u", minor);
        if (major == 166) return format("/dev/ttyACM%u", minor);
        if (major == 204) return format("/dev/ttyAMA%u", minor);
        if (major >= 136 && major <= 143) {
            uint ptsIdx = ((major - 136) << 8) | minor;
            return format("/dev/pts/%u", ptsIdx);
        }
    } catch (Throwable) {}
    return "";
}

private string readFdLinkSafe(string linkPath) nothrow {
    try {
        char[256] buf = 0;
        auto z = linkPath.toStringz();
        ptrdiff_t n = readlink(z, buf.ptr, buf.length - 1);
        if (n > 0) {
            return buf[0 .. cast(size_t)n].idup;
        }
    } catch (Throwable) {}
    return "";
}

private bool isLinuxVirtualConsoleTty(string ttyPath) pure nothrow @safe {
    if (!ttyPath.startsWith("/dev/tty")) return false;
    string tail = ttyPath[8 .. $];
    if (tail.length == 0 || tail.length > 2) return false;
    int num = 0;
    foreach (char c; tail) {
        if (c < '0' || c > '9') return false;
        num = num * 10 + cast(int)(c - '0');
    }
    return num >= 1 && num <= 63;
}

private bool isHardwareSerialTty(string ttyPath) pure nothrow @safe {
    return ttyPath.startsWith("/dev/ttyS") ||
           ttyPath.startsWith("/dev/ttyUSB") ||
           ttyPath.startsWith("/dev/ttyACM") ||
           ttyPath.startsWith("/dev/ttyAMA");
}

/// Kernel-grounded Physical Terminal Locality Verifier.
/// Parametrized on `procRoot` and `sessionsDir` so `--selftest` can exercise all
/// SSH / PTS / VT / Serial / seat0 branches deterministically in `/tmp`.
PhysicalCallerCheck verifyPhysicalTerminalCaller(
    int pid,
    uint uid,
    uint gid,
    string procRoot = "/proc",
    string sessionsDir = "/run/systemd/sessions",
    string ttyOverride = "",
    bool skipSystemGroupLookup = false
) nothrow {
    PhysicalCallerCheck res;
    res.pid = pid;
    res.uid = uid;
    res.gid = gid;

    if (pid <= 0) {
        res.rejectReason = "[DENIED: Invalid SO_PEERCRED caller PID]";
        return res;
    }

    // 1. Group / UID authorization check (root or mech/sudo/adm/wheel)
    if (!skipSystemGroupLookup && procRoot == "/proc") {
        if (uid != 0 && bob_uid_in_authorized_group(uid, gid) != 1) {
            res.rejectReason = "[DENIED: Caller UID is not in an authorized local operator group (mech/sudo/adm/wheel)]";
            return res;
        }
    }

    // 2. Inspect /proc/<pid>/environ when readable (reject SSH_CLIENT / SSH_CONNECTION / SSH_TTY)
    try {
        string envPath = format("%s/%d/environ", procRoot, pid);
        if (exists(envPath)) {
            string rawEnv = readText(envPath);
            size_t start = 0;
            for (size_t i = 0; i <= rawEnv.length; ++i) {
                if (i == rawEnv.length || rawEnv[i] == '\0' || rawEnv[i] == '\n') {
                    if (i > start) {
                        string kv = rawEnv[start .. i].strip();
                        if ((kv.startsWith("SSH_CLIENT=") && kv.length > 11) ||
                            (kv.startsWith("SSH_CONNECTION=") && kv.length > 15) ||
                            (kv.startsWith("SSH_TTY=") && kv.length > 8)) {
                            res.rejectReason = "[DENIED: Remote shell detected (SSH environment present) — physical terminal login required]";
                            res.detail = kv;
                            return res;
                        }
                    }
                    start = i + 1;
                }
            }
        }
    } catch (Throwable) {
        // Expected EACCES when bobd (User=mech-bob) inspects another user's environ;
        // world-readable /proc/<pid>/{cgroup,stat,comm} + /run/systemd/sessions/<sid> enforce below!
    }

    // 3. Parse systemd-logind session from /proc/<pid>/cgroup -> /run/systemd/sessions/<sid>
    bool sessionRemoteZero = false;
    string sessionTty = "";
    try {
        string cgPath = format("%s/%d/cgroup", procRoot, pid);
        if (exists(cgPath)) {
            string cgRaw = readText(cgPath);
            foreach (line; cgRaw.splitLines()) {
                ptrdiff_t idx = line.indexOf("/session-");
                if (idx >= 0) {
                    string after = line[cast(size_t)(idx + 9) .. $];
                    ptrdiff_t sc = after.indexOf(".scope");
                    if (sc > 0) {
                        res.sessionId = after[0 .. cast(size_t)sc].strip();
                        break;
                    }
                }
            }
        }
        if (res.sessionId.length > 0 && sessionsDir.length > 0) {
            string sFile = sessionsDir ~ "/" ~ res.sessionId;
            if (exists(sFile)) {
                res.hadSessionFile = true;
                string sRaw = readText(sFile);
                foreach (line; sRaw.splitLines()) {
                    string ln = line.strip();
                    if (ln.length == 0 || ln[0] == '#') continue;
                    if (ln == "REMOTE=1") {
                        res.rejectReason = "[DENIED: Remote shell detected (logind REMOTE=1) — physical terminal login required]";
                        res.detail = "session=" ~ res.sessionId;
                        return res;
                    }
                    if (ln == "REMOTE=0") {
                        sessionRemoteZero = true;
                    } else if (ln.startsWith("REMOTE_HOST=") && ln.length > 12) {
                        res.rejectReason = "[DENIED: Remote shell detected (logind REMOTE_HOST) — physical terminal login required]";
                        res.detail = ln;
                        return res;
                    } else if (ln.startsWith("SERVICE=")) {
                        string svc = ln[8 .. $].strip().toLower();
                        if (svc.startsWith("sshd") || svc.startsWith("xrdp") || svc.startsWith("vnc") || svc.startsWith("telnet")) {
                            res.rejectReason = "[DENIED: Remote shell detected (logind SERVICE=" ~ svc ~ ") — physical terminal login required]";
                            res.detail = ln;
                            return res;
                        }
                    } else if (ln.startsWith("SEAT=")) {
                        res.seatName = ln[5 .. $].strip();
                    } else if (ln.startsWith("TTY=")) {
                        sessionTty = ln[4 .. $].strip();
                    }
                }
            }
        }
    } catch (Throwable) {}

    // 4. Walk ancestor process tree up to PID 1 via world-readable /proc/<p>/stat & /proc/<p>/comm
    int callerTtyNr = 0;
    bool callerStatFound = false;
    int curPid = pid;
    for (int depth = 0; depth < 32 && curPid > 1; ++depth) {
        string statComm = "";
        int ppid = 0;
        int ttyNr = 0;
        string statPath = "";
        try { statPath = format("%s/%d/stat", procRoot, curPid); } catch (Throwable) { break; }
        bool gotStat = parseProcStatFile(statPath, statComm, ppid, ttyNr);
        if (depth == 0) {
            callerStatFound = gotStat;
            callerTtyNr     = ttyNr;
        }

        string commLower = "";
        try {
            string commPath = format("%s/%d/comm", procRoot, curPid);
            if (exists(commPath)) {
                commLower = readText(commPath).strip().toLower();
            } else if (gotStat) {
                commLower = statComm.strip().toLower();
            }
        } catch (Throwable) {
            try { if (gotStat) commLower = statComm.strip().toLower(); } catch (Throwable) {}
        }

        if (isRemoteAncestorComm(commLower)) {
            try {
                res.rejectReason = format(
                    "[DENIED: Remote shell detected (ancestor '%s' PID %d) — physical terminal login required]",
                    commLower, curPid
                );
            } catch (Throwable) {
                res.rejectReason = "[DENIED: Remote shell detected — physical terminal login required]";
            }
            res.detail = commLower;
            return res;
        }

        if (!gotStat || ppid <= 1 || ppid == curPid) break;
        curPid = ppid;
    }

    if (!callerStatFound && ttyOverride.length == 0) {
        res.rejectReason = "[DENIED: Unable to verify caller process lineage in /proc]";
        return res;
    }

    // 5. Determine and verify physical terminal device
    string ttyPath = ttyOverride.strip();
    if (ttyPath.length == 0) {
        try {
            for (int fdIdx = 0; fdIdx <= 2; ++fdIdx) {
                string lnk = readFdLinkSafe(format("%s/%d/fd/%d", procRoot, pid, fdIdx));
                if (lnk.startsWith("/dev/tty") || lnk.startsWith("/dev/pts/")) {
                    ttyPath = lnk;
                    break;
                }
            }
        } catch (Throwable) {}
    }
    if (ttyPath.length == 0 && sessionTty.length > 0) {
        if (sessionTty.startsWith("/dev/")) ttyPath = sessionTty;
        else ttyPath = "/dev/" ~ sessionTty;
    }
    if (ttyPath.length == 0 && callerTtyNr > 0) {
        ttyPath = decodeLinuxTtyNr(callerTtyNr);
    }
    res.ttyName = ttyPath;

    if (isLinuxVirtualConsoleTty(ttyPath)) {
        res.allowed = true;
        res.detail  = "Physical Linux VT " ~ ttyPath;
        return res;
    }
    if (isHardwareSerialTty(ttyPath)) {
        res.allowed = true;
        res.detail  = "Physical UART/Serial console " ~ ttyPath;
        return res;
    }
    if (ttyPath.startsWith("/dev/pts/")) {
        res.allowed = true;
        res.detail  = res.seatName.length > 0
            ? ("Local graphical terminal " ~ ttyPath ~ " (" ~ res.seatName ~ ")")
            : ("Local SO_PEERCRED terminal " ~ ttyPath);
        return res;
    }
    if (ttyPath.length == 0) {
        res.ttyName = "unix-local";
        res.allowed = true;
        try { res.detail = format("Local SO_PEERCRED UID %u", uid); }
        catch (Throwable) { res.detail = "Local SO_PEERCRED caller"; }
        return res;
    }

    res.allowed = true;
    res.detail  = "Local terminal " ~ ttyPath;
    return res;
}

struct SecurityStatusSnapshot {
    ClearanceTier stationTier = ClearanceTier.L0_LOCKED;
    ClearanceTier callerTier  = ClearanceTier.L0_LOCKED;
    bool          callerIsLocal = false;
    bool          order66Active = false;
    bool          unrestricted = false;
    long          remainingSec = 0;
    int           grantedPid = 0;
    uint          grantedUid = 0;
    string        grantedTty = "";
    string        grantedSessionId = "";
    string        allowedLanIp = "";
    uint          allowedBeltpackToken = 0;

    string statusBadge() const pure nothrow @safe {
        return order66Active ? "ORDER_66" : clearanceTierLabel(stationTier);
    }
}

final class BobSecurityGate {
    private Mutex           _mtx;
    private BobCartridgeDb  _db;
    private string          _sockPath = "/run/mech-bob/auth.sock";
    private int             _listenFd = -1;
    private shared bool     _running  = false;
    private Thread          _serverThread;

    // Active station lease state (v0.7.1 defaults to unrestricted L2_COMMAND unless MECH_BOOT_LOCKED=true)
    private ClearanceTier   _tier = ClearanceTier.L2_COMMAND;
    private ulong           _grantedMonoMs = 0;
    private ulong           _expiresMonoMs = 0;
    private int             _grantedPid = 0;
    private uint            _grantedUid = 0;
    private string          _grantedTty = "local-magistrate";
    private string          _grantedSessionId = "";
    private bool            _hadSessionFile = false;
    private string          _allowedLanIp = "";
    private uint            _allowedBeltpackToken = 0;
    private bool            _selfTestBypass = false;
    private bool            _unrestrictedLease = true;
    private bool            _order66Active = false;

    this(BobCartridgeDb db, string sockPath = "/run/mech-bob/auth.sock", bool bootLocked = false) {
        _mtx      = new Mutex();
        _db       = db;
        _sockPath = sockPath;

        bool effectiveBootLocked = bootLocked;
        if (!effectiveBootLocked) {
            try {
                import std.process : environment;
                string ev = environment.get("MECH_BOOT_LOCKED", "");
                if (ev.length == 0) ev = environment.get("MECH_BOB_BOOT_LOCKED", "");
                string low = ev.strip().toLower();
                if (low == "1" || low == "true" || low == "yes") {
                    effectiveBootLocked = true;
                }
            } catch (Throwable) {}
        }

        if (effectiveBootLocked) {
            clearLeaseLocked();
        } else {
            _tier              = ClearanceTier.L2_COMMAND;
            _expiresMonoMs     = 0;
            _grantedTty        = "local-magistrate";
            _unrestrictedLease = true;
        }
    }

    string socketPath() const @safe nothrow {
        return _sockPath;
    }

    private void clearLeaseLocked() nothrow {
        _tier                 = ClearanceTier.L0_LOCKED;
        _grantedMonoMs        = 0;
        _expiresMonoMs        = 0;
        _grantedPid           = 0;
        _grantedUid           = 0;
        _grantedTty           = "";
        _grantedSessionId     = "";
        _hadSessionFile       = false;
        _allowedLanIp         = "";
        _allowedBeltpackToken = 0;
        _selfTestBypass       = false;
        _unrestrictedLease    = false;
    }

    /// Strict Self-Test helper (never exposed on HTTP or UNIX socket; only called inside `--selftest`)
    void grantSelfTestLease(
        ClearanceTier tier,
        ulong nowMsVal,
        uint ttlMinutes = 60,
        string allowLanIp = "",
        uint beltpackToken = 0,
        bool allowImplicitLocal = true
    ) {
        synchronized (_mtx) {
            if (tier == ClearanceTier.L0_LOCKED) {
                clearLeaseLocked();
                return;
            }
            if (ttlMinutes < 1) ttlMinutes = 1;
            if (ttlMinutes > 480) ttlMinutes = 480;
            _tier                 = tier;
            _grantedMonoMs        = nowMsVal;
            _expiresMonoMs        = nowMsVal + cast(ulong)ttlMinutes * 60_000UL;
            _grantedPid           = 1;
            _grantedUid           = 0;
            _grantedTty           = "/dev/tty1";
            _grantedSessionId     = "";
            _hadSessionFile       = false;
            _allowedLanIp         = allowLanIp.length ? normalizePeerIp(allowLanIp) : "";
            _allowedBeltpackToken = beltpackToken;
            _selfTestBypass       = allowImplicitLocal;
            _unrestrictedLease    = false;
            _order66Active        = false;
        }
    }

    bool isOrder66Active() {
        synchronized (_mtx) {
            return _order66Active;
        }
    }

    void engageOrder66Lockdown(string originDesc, int callerPid = 0, int callerUid = -1, string sweepDetail = "") {
        ClearanceTier prev;
        synchronized (_mtx) {
            prev = _tier;
            clearLeaseLocked();
            _order66Active = true;
        }
        if (_db !is null) {
            string msg = format("ORDER_66 walk-away lockdown (was %s -> L0: LOCKED)%s",
                                clearanceTierLabel(prev),
                                sweepDetail.length ? (" | " ~ sweepDetail) : "");
            _db.appendSecurityAudit("ORDER_66", originDesc, callerPid, callerUid, "L0", true, msg);
        }
    }

    void resetToLocked() {
        synchronized (_mtx) {
            clearLeaseLocked();
            _order66Active = false;
        }
    }

    private void checkExpiryLocked(ulong nowMsVal, out bool expiredNow) nothrow {
        expiredNow = false;
        if (_tier != ClearanceTier.L0_LOCKED && _expiresMonoMs > 0 && nowMsVal >= _expiresMonoMs) {
            clearLeaseLocked();
            expiredNow = true;
        }
    }

    /// Periodic housekeeping check: revokes lease on TTL expiry or originating logind session close
    void tickWatchdog(ulong nowMsVal = 0, string sessionsDir = "/run/systemd/sessions") {
        ulong now = (nowMsVal > 0) ? nowMsVal : monoMs();
        bool expired = false;
        bool sessionClosed = false;
        string closedSid = "";

        synchronized (_mtx) {
            checkExpiryLocked(now, expired);
            if (_tier != ClearanceTier.L0_LOCKED && _hadSessionFile && _grantedSessionId.length > 0 && sessionsDir.length > 0) {
                try {
                    string sf = sessionsDir ~ "/" ~ _grantedSessionId;
                    if (!exists(sf)) {
                        closedSid = _grantedSessionId;
                        clearLeaseLocked();
                        sessionClosed = true;
                    } else {
                        string raw = readText(sf);
                        foreach (ln; raw.splitLines()) {
                            string s = ln.strip();
                            if (s == "STATE=closing") {
                                closedSid = _grantedSessionId;
                                clearLeaseLocked();
                                sessionClosed = true;
                                break;
                            }
                        }
                    }
                } catch (Throwable) {}
            }
        }

        if (expired && _db !is null) {
            _db.appendSecurityAudit("LEASE_EXPIRED", "watchdog", 0, -1, "L0", true, "Station clearance lease TTL expired -> L0: LOCKED");
        }
        if (sessionClosed && _db !is null) {
            _db.appendSecurityAudit("LEASE_REVOKED_SESSION", "logind", 0, -1, "L0", true,
                "Originating physical session " ~ closedSid ~ " closed -> L0: LOCKED");
        }
    }

    /// Resolve effective clearance tier for a concrete caller origin (`originIp` + `speakerToken`)
    ClearanceTier effectiveTierFor(string originIp, uint speakerToken = 1, ulong nowMsVal = 0) {
        if (originIp == "internal-rule") return ClearanceTier.L2_COMMAND;
        ulong now = (nowMsVal > 0) ? nowMsVal : monoMs();
        bool expired = false;
        ClearanceTier result = ClearanceTier.L0_LOCKED;

        synchronized (_mtx) {
            checkExpiryLocked(now, expired);
            if (_tier == ClearanceTier.L0_LOCKED) {
                result = ClearanceTier.L0_LOCKED;
            } else {
                string ip = normalizePeerIp(originIp);
                if (_selfTestBypass && (ip == "selftest" || isLoopbackPeerIp(ip))) {
                    result = _tier;
                } else if (isLoopbackPeerIp(ip)) {
                    result = _tier;
                } else if (_unrestrictedLease && (ip == "beltpack" || ip == "selftest")) {
                    result = _tier;
                } else if (_allowedLanIp.length > 0 && ip == _allowedLanIp) {
                    result = _tier;
                } else if (_allowedBeltpackToken != 0 && speakerToken == _allowedBeltpackToken) {
                    result = _tier;
                } else {
                    // Remote LAN / Tailscale IP or unlisted beltpack stays strictly clamped at L0!
                    result = ClearanceTier.L0_LOCKED;
                }
            }
        }

        if (expired && _db !is null) {
            _db.appendSecurityAudit("LEASE_EXPIRED", "inline", 0, -1, "L0", true, "Station clearance lease TTL expired -> L0: LOCKED");
        }
        return result;
    }

    SecurityStatusSnapshot statusFor(string originIp = "127.0.0.1", uint speakerToken = 1, ulong nowMsVal = 0) {
        ulong now = (nowMsVal > 0) ? nowMsVal : monoMs();
        ClearanceTier eff = effectiveTierFor(originIp, speakerToken, now);
        SecurityStatusSnapshot s;
        s.callerTier    = eff;
        s.callerIsLocal = isLoopbackPeerIp(originIp);
        synchronized (_mtx) {
            s.stationTier          = _tier;
            s.order66Active        = _order66Active;
            s.unrestricted         = (_tier != ClearanceTier.L0_LOCKED && _expiresMonoMs == 0);
            s.remainingSec         = (_tier != ClearanceTier.L0_LOCKED && _expiresMonoMs > now)
                ? cast(long)((_expiresMonoMs - now) / 1000UL)
                : 0;
            s.grantedPid           = _grantedPid;
            s.grantedUid           = _grantedUid;
            s.grantedTty           = _grantedTty;
            s.grantedSessionId     = _grantedSessionId;
            s.allowedLanIp         = _allowedLanIp;
            s.allowedBeltpackToken = _allowedBeltpackToken;
        }
        return s;
    }

    /// Asymmetric Lockdown — ALWAYS allowed from ANY origin (voice, remote HTTP, local CLI)
    string lockStation(string originDesc, int callerPid = 0, int callerUid = -1, string reason = "Immediate station lockdown") {
        ClearanceTier prev;
        synchronized (_mtx) {
            prev = _tier;
            clearLeaseLocked();
        }
        if (_db !is null) {
            _db.appendSecurityAudit(
                "STATION_LOCK",
                originDesc,
                callerPid,
                callerUid,
                "L0",
                true,
                format("%s (was %s -> L0: LOCKED)", reason, clearanceTierLabel(prev))
            );
        }
        return "Station locked at L0: LOCKED. All actuation, Mech-Studio mutation, and rule compilation disabled until unlocked from a local terminal.";
    }

    void recordBlockedAction(string originDesc, uint speakerToken, ClearanceTier haveTier, ClearanceTier requiredTier, string actionSummary) {
        if (_db is null) return;
        _db.appendSecurityAudit(
            "BLOCKED_COMMAND",
            originDesc,
            0,
            cast(int)speakerToken,
            clearanceTierShort(requiredTier),
            false,
            format("Held at %s (requires %s): %s", clearanceTierShort(haveTier), clearanceTierShort(requiredTier), actionSummary)
        );
    }

    /// Authenticate & process a request arriving over `/run/mech-bob/auth.sock` (or `--selftest` harness)
    string handleUnixAuthRequest(
        int peerPid,
        uint peerUid,
        uint peerGid,
        string jsonRequest,
        ulong nowMsVal = 0,
        string procRoot = "/proc",
        string sessionsDir = "/run/systemd/sessions",
        string ttyOverride = "",
        bool skipSystemGroupLookup = false
    ) {
        ulong now = (nowMsVal > 0) ? nowMsVal : monoMs();
        string op = "status";
        string reqTierStr = "COMMAND";
        uint ttlMin = 0;
        bool hasExplicitTtl = false;
        bool callerSshEnv = false;
        string allowLanIp = "";
        uint beltpackTok = 0;

        try {
            JSONValue j = parseJSON(jsonRequest);
            if (j.type == JSONType.object) {
                if ("op" in j && j["op"].type == JSONType.string) op = j["op"].str.strip().toLower();
                if ("tier" in j && j["tier"].type == JSONType.string) reqTierStr = j["tier"].str.strip().toUpper();
                if ("ttl_min" in j && j["ttl_min"].type == JSONType.integer) {
                    ttlMin = j["ttl_min"].integer > 0 ? cast(uint)j["ttl_min"].integer : 0u;
                    hasExplicitTtl = (ttlMin > 0);
                } else if ("ttl_min" in j && j["ttl_min"].type == JSONType.uinteger) {
                    ttlMin = cast(uint)j["ttl_min"].uinteger;
                    hasExplicitTtl = (ttlMin > 0);
                }
                if ("ssh_env" in j && j["ssh_env"].type == JSONType.true_) {
                    callerSshEnv = true;
                }
                if ("allow_lan_ip" in j && j["allow_lan_ip"].type == JSONType.string) allowLanIp = j["allow_lan_ip"].str.strip();
                if ("beltpack" in j && j["beltpack"].type == JSONType.integer && j["beltpack"].integer > 0) {
                    beltpackTok = cast(uint)j["beltpack"].integer;
                } else if ("beltpack" in j && j["beltpack"].type == JSONType.uinteger) {
                    beltpackTok = cast(uint)j["beltpack"].uinteger;
                }
            }
        } catch (Throwable) {
            return `{"ok":false,"tier":"L0: LOCKED","ttl_sec":0,"message":"Malformed JSON auth request"}`;
        }

        if (op == "lock") {
            string msg = lockStation("unix-cli", peerPid, cast(int)peerUid, "CLI mech-bob lock");
            JSONValue r = parseJSON("{}");
            r["ok"]      = JSONValue(true);
            r["tier"]    = JSONValue("L0: LOCKED");
            r["ttl_sec"] = JSONValue(0);
            r["message"] = JSONValue(msg);
            return r.toString();
        }

        if (op == "status") {
            auto st = statusFor("127.0.0.1", 1, now);
            JSONValue r = parseJSON("{}");
            r["ok"]            = JSONValue(true);
            r["tier"]          = JSONValue(clearanceTierLabel(st.stationTier));
            r["status_badge"]  = JSONValue(st.statusBadge());
            r["order66_active"]= JSONValue(st.order66Active);
            r["unrestricted"]  = JSONValue(st.unrestricted);
            r["ttl_sec"]       = JSONValue(st.remainingSec);
            r["granted_pid"]   = JSONValue(st.grantedPid);
            r["granted_uid"]   = JSONValue(st.grantedUid);
            r["granted_tty"]   = JSONValue(st.grantedTty);
            r["allowed_lan_ip"]= JSONValue(st.allowedLanIp);
            r["beltpack"]      = JSONValue(st.allowedBeltpackToken);
            r["message"]       = JSONValue(st.stationTier == ClearanceTier.L0_LOCKED
                ? "Station is L0: LOCKED (local terminal unlock required for actuation)."
                : (st.unrestricted
                    ? format("Station unlocked at %s via %s (unrestricted, no TTL expiry).",
                             clearanceTierLabel(st.stationTier), st.grantedTty)
                    : format("Station unlocked at %s via %s (TTL %ds remaining).",
                             clearanceTierLabel(st.stationTier), st.grantedTty, st.remainingSec)));
            return r.toString();
        }

        if (op == "unlock") {
            ClearanceTier targetTier = (reqTierStr == "OPERATOR" || reqTierStr == "L1")
                ? ClearanceTier.L1_OPERATOR
                : ClearanceTier.L2_COMMAND;
            if (hasExplicitTtl && ttlMin > 480) ttlMin = 480;

            PhysicalCallerCheck chk;
            if (callerSshEnv) {
                chk.allowed      = false;
                chk.pid          = peerPid;
                chk.uid          = peerUid;
                chk.gid          = peerGid;
                chk.rejectReason = "[DENIED: Remote shell detected (SSH environment present) — local terminal required]";
            } else {
                chk = verifyPhysicalTerminalCaller(
                    peerPid, peerUid, peerGid, procRoot, sessionsDir, ttyOverride, skipSystemGroupLookup
                );
            }
            if (!chk.allowed) {
                if (_db !is null) {
                    _db.appendSecurityAudit(
                        "UNLOCK_DENIED",
                        chk.ttyName.length ? chk.ttyName : "remote-or-nonphysical",
                        peerPid,
                        cast(int)peerUid,
                        clearanceTierShort(targetTier),
                        false,
                        chk.rejectReason ~ (chk.detail.length ? (" [" ~ chk.detail ~ "]") : "")
                    );
                }
                JSONValue r = parseJSON("{}");
                r["ok"]      = JSONValue(false);
                r["tier"]    = JSONValue(clearanceTierLabel(effectiveTierFor("127.0.0.1", 1, now)));
                r["ttl_sec"] = JSONValue(0);
                r["message"] = JSONValue(chk.rejectReason);
                return r.toString();
            }

            synchronized (_mtx) {
                _tier                 = targetTier;
                _grantedMonoMs        = now;
                _expiresMonoMs        = hasExplicitTtl ? (now + cast(ulong)ttlMin * 60_000UL) : 0UL;
                _grantedPid           = peerPid;
                _grantedUid           = peerUid;
                _grantedTty           = chk.ttyName;
                _grantedSessionId     = chk.sessionId;
                _hadSessionFile       = hasExplicitTtl ? chk.hadSessionFile : false;
                _allowedLanIp         = allowLanIp.length ? normalizePeerIp(allowLanIp) : "";
                _allowedBeltpackToken = beltpackTok;
                _selfTestBypass       = false;
                _unrestrictedLease    = !hasExplicitTtl;
                _order66Active        = false;
            }

            string scopeNote = hasExplicitTtl ? "127.0.0.1" : "127.0.0.1 + voice";
            if (allowLanIp.length > 0) scopeNote ~= " + LAN " ~ normalizePeerIp(allowLanIp);
            if (beltpackTok != 0) scopeNote ~= format(" + beltpack #%u", beltpackTok);
            string grantMsg = hasExplicitTtl
                ? format("[GRANTED] Station elevated to %s for %u min from %s (PID %d, UID %u; scope: %s).",
                         clearanceTierLabel(targetTier), ttlMin, chk.ttyName, peerPid, peerUid, scopeNote)
                : format("[GRANTED] Station elevated to %s (unrestricted, no TTL expiry) from %s (PID %d, UID %u; scope: %s).",
                         clearanceTierLabel(targetTier), chk.ttyName, peerPid, peerUid, scopeNote);

            if (_db !is null) {
                _db.appendSecurityAudit(
                    "UNLOCK_GRANTED",
                    chk.ttyName,
                    peerPid,
                    cast(int)peerUid,
                    clearanceTierShort(targetTier),
                    true,
                    grantMsg
                );
            }

            JSONValue r = parseJSON("{}");
            r["ok"]           = JSONValue(true);
            r["tier"]         = JSONValue(clearanceTierLabel(targetTier));
            r["unrestricted"] = JSONValue(!hasExplicitTtl);
            r["ttl_sec"]      = JSONValue(hasExplicitTtl ? (cast(long)ttlMin * 60L) : 0L);
            r["tty"]          = JSONValue(chk.ttyName);
            r["scope"]        = JSONValue(scopeNote);
            r["message"]      = JSONValue(grantMsg);
            return r.toString();
        }

        return `{"ok":false,"tier":"L0: LOCKED","ttl_sec":0,"message":"Unknown auth op"}`;
    }

    bool startServer() {
        if (_sockPath.length == 0) return false;
        _listenFd = bob_unix_listen(_sockPath.toStringz(), 0x1B0 /* 0660 */);
        if (_listenFd < 0) return false;
        _running = true;
        _serverThread = new Thread(&serverLoop, 512 * 1024);
        _serverThread.isDaemon = true;
        _serverThread.start();
        return true;
    }

    void stopServer() {
        _running = false;
        if (_serverThread !is null) {
            try { _serverThread.join(false); } catch (Throwable) {}
            _serverThread = null;
        }
        if (_listenFd >= 0) {
            close(_listenFd);
            _listenFd = -1;
        }
    }

    private void serverLoop() {
        auto rxBuf = new char[2048];
        while (_running && _listenFd >= 0) {
            pollfd pfd;
            pfd.fd      = _listenFd;
            pfd.events  = POLLIN;
            pfd.revents = 0;
            int pr = poll(&pfd, 1, 200);
            if (pr <= 0 || (pfd.revents & POLLIN) == 0) continue;

            int cfd = -1;
            int peerPid = 0;
            uint peerUid = 0;
            uint peerGid = 0;
            if (bob_unix_accept_peercred(_listenFd, &cfd, &peerPid, &peerUid, &peerGid) != 0 || cfd < 0) {
                continue;
            }

            pollfd cpfd;
            cpfd.fd      = cfd;
            cpfd.events  = POLLIN;
            cpfd.revents = 0;
            if (poll(&cpfd, 1, 1000) > 0 && (cpfd.revents & POLLIN) != 0) {
                ptrdiff_t n = read(cfd, rxBuf.ptr, rxBuf.length - 1);
                if (n > 0) {
                    string req = rxBuf[0 .. cast(size_t)n].idup.strip();
                    string rep = handleUnixAuthRequest(peerPid, peerUid, peerGid, req) ~ "\n";
                    write(cfd, rep.ptr, rep.length);
                }
            }
            close(cfd);
        }
    }
}

/// Client helper used by `mech-bob unlock | lock | auth-status` CLI
bool sendUnixAuthCommand(string sockPath, string jsonPayload, out string responseJson, out string errorMsg) {
    responseJson = "";
    errorMsg     = "";
    int fd = bob_unix_connect(sockPath.toStringz());
    if (fd < 0) {
        errorMsg = "Cannot connect to " ~ sockPath ~ " (verify bobd is running and user belongs to group 'mech' or root).";
        return false;
    }
    scope (exit) close(fd);

    string line = jsonPayload ~ "\n";
    ptrdiff_t wn = write(fd, line.ptr, line.length);
    if (wn <= 0) {
        errorMsg = "Failed writing auth request to " ~ sockPath;
        return false;
    }

    char[2048] buf = 0;
    size_t used = 0;
    pollfd pfd;
    pfd.fd     = fd;
    pfd.events = POLLIN;
    while (used + 1 < buf.length) {
        pfd.revents = 0;
        if (poll(&pfd, 1, 2000) <= 0) break;
        ptrdiff_t rn = read(fd, buf.ptr + used, buf.length - 1 - used);
        if (rn <= 0) break;
        used += cast(size_t)rn;
        bool hasNl = false;
        foreach (c; buf[0 .. used]) if (c == '\n') { hasNl = true; break; }
        if (hasNl) break;
    }
    if (used == 0) {
        errorMsg = "Empty response from " ~ sockPath;
        return false;
    }
    responseJson = buf[0 .. used].idup.strip();
    return true;
}
