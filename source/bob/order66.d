module bob.order66;

// ============================================================================
// Mech-Bob v0.5.0 — Protocol ORDER_66 (Walk-Away Fail-Safe Lockdown &
// Read-Only @nogc /proc + /proc/net/tcp{,6} Anti-Bloat Sweep)
//
// HARD SAFETY & REAL-TIME INVARIANTS:
//   1. Asymmetric Fail-Safe: Callable from ANY clearance tier (L0, L1, L2).
//      Strictly fails safe — NEVER commands motion or arms drives.
//   2. NASA Power of 10 (@nogc nothrow): Zero heap allocation across utterance
//      detection, /proc/<pid>/comm scan, and /proc/net/tcp{,6} socket parsing.
//   3. Strictly Read-Only Host Sweep: NEVER calls kill(), tgkill(), or sends
//      signals to external OS processes.
// ============================================================================

import core.stdc.string : memcpy, memset;
import core.sys.posix.dirent : DIR, dirent, opendir, readdir, closedir;
import core.sys.posix.fcntl : open, O_RDONLY;
import core.sys.posix.unistd : read, close;

import bob.abi : copyFixed, cstrSlice, eqIgnoreCase;

enum string kOrder66CleanSpoken =
    "It will be done, my lord. Servo torque purged, operator clearances terminated at tier zero, and all cores swept—zero rogue neural models or cloud links survived.";

struct Order66SweepResult {
    uint       bloatProcCount      = 0;
    uint       externalSocketCount = 0;
    char[128]  sampleHits          = 0;
    ubyte      sampleLen           = 0;

    uint totalFlags() const @nogc nothrow pure {
        return bloatProcCount + externalSocketCount;
    }

    private void appendSample(const(char)[] tag) @nogc nothrow pure {
        if (tag.length == 0 || sampleLen >= 116) return;
        if (sampleLen > 0) {
            if (sampleLen + 2 >= sampleHits.length) return;
            sampleHits[sampleLen++] = ',';
            sampleHits[sampleLen++] = ' ';
        }
        size_t rem = (sampleHits.length - 1) - sampleLen;
        size_t n   = tag.length < rem ? tag.length : rem;
        for (size_t i = 0; i < n; ++i) {
            sampleHits[sampleLen++] = tag[i];
        }
        sampleHits[sampleLen] = '\0';
    }
}

/// Detect `"execute order 66"` / `"execute order sixty six"` (with or without wake prefix).
bool isOrder66Utterance(const(char)[] raw) @nogc nothrow pure {
    char[24][16] toks = void;
    ubyte[16]    lens = 0;
    size_t       nt   = 0;

    size_t i = 0;
    while (i < raw.length && nt < 16) {
        while (i < raw.length) {
            char c = raw[i];
            bool isWord = (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') || (c >= '0' && c <= '9');
            if (isWord) break;
            ++i;
        }
        if (i >= raw.length) break;
        ubyte wl = 0;
        while (i < raw.length) {
            char c = raw[i];
            bool isWord = (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') || (c >= '0' && c <= '9');
            if (!isWord) break;
            if (wl < 23) {
                toks[nt][wl++] = (c >= 'A' && c <= 'Z') ? cast(char)(c + 32) : c;
            }
            ++i;
        }
        toks[nt][wl] = '\0';
        lens[nt] = wl;
        ++nt;
    }

    if (nt == 0) return false;

    size_t idx = 0;
    while (idx < nt) {
        const(char)[] w = toks[idx][0 .. lens[idx]];
        if (w == "hey" || w == "yo" || w == "okay" || w == "ok" || w == "bob" || w == "please") {
            ++idx;
        } else {
            break;
        }
    }

    if (idx < nt && toks[idx][0 .. lens[idx]] == "execute") {
        ++idx;
    }
    if (idx < nt && toks[idx][0 .. lens[idx]] == "protocol") {
        ++idx;
    }
    if (idx >= nt || toks[idx][0 .. lens[idx]] != "order") {
        return false;
    }
    ++idx;
    if (idx >= nt) return false;

    const(char)[] n0 = toks[idx][0 .. lens[idx]];
    if (n0 == "66" && idx + 1 == nt) {
        return true;
    }
    if (n0 == "sixty" && idx + 2 == nt && toks[idx + 1][0 .. lens[idx + 1]] == "six") {
        return true;
    }
    return false;
}

/// Format exact spoken response into fixed buffer (`@nogc nothrow pure`).
void formatOrder66SpokenNogc(const ref Order66SweepResult sweep, ref char[256] outBuf) @nogc nothrow pure {
    memset(outBuf.ptr, 0, outBuf.length);
    uint total = sweep.totalFlags();
    if (total == 0) {
        copyFixed(outBuf, kOrder66CleanSpoken);
        return;
    }

    enum string pfx = "It will be done, my lord. Servo torque purged and station locked at tier zero. Sweep flagged ";
    enum string sfx = " host bloat processes or external links.";

    size_t pos = 0;
    foreach (char c; pfx) {
        if (pos + 1 < outBuf.length) outBuf[pos++] = c;
    }

    char[16] numRev = 0;
    size_t nDig = 0;
    uint v = total;
    do {
        numRev[nDig++] = cast(char)('0' + (v % 10u));
        v /= 10u;
    } while (v > 0 && nDig < numRev.length);
    while (nDig > 0 && pos + 1 < outBuf.length) {
        outBuf[pos++] = numRev[--nDig];
    }

    foreach (char c; sfx) {
        if (pos + 1 < outBuf.length) outBuf[pos++] = c;
    }
    outBuf[pos] = '\0';
}

private bool isRogueBloatComm(const(char)[] comm) @nogc nothrow pure {
    if (comm.length == 0) return false;
    if (comm == "ollama" || comm == "llama-server" || comm == "vllm" || comm == "python") {
        return true;
    }
    if (comm.length >= 7 && comm[0 .. 7] == "python3") {
        return true;
    }
    return false;
}

private bool parseHexNibble(char c, out ubyte nib) @nogc nothrow pure {
    if (c >= '0' && c <= '9') { nib = cast(ubyte)(c - '0'); return true; }
    if (c >= 'a' && c <= 'f') { nib = cast(ubyte)(10 + (c - 'a')); return true; }
    if (c >= 'A' && c <= 'F') { nib = cast(ubyte)(10 + (c - 'A')); return true; }
    nib = 0;
    return false;
}

private bool parseHexU32(const(char)[] hex8, out uint outVal) @nogc nothrow pure {
    outVal = 0;
    if (hex8.length != 8) return false;
    uint acc = 0;
    for (size_t i = 0; i < 8; ++i) {
        ubyte nib = 0;
        if (!parseHexNibble(hex8[i], nib)) return false;
        acc = (acc << 4) | cast(uint)nib;
    }
    outVal = acc;
    return true;
}

/// Return true if IPv4 address `b0.b1.b2.b3` is an external routable address
/// (i.e. NOT unspecified, loopback, RFC1918, RFC6598 CGNAT/Tailscale, link-local, or multicast).
bool isExternalPublicIpv4(ubyte b0, ubyte b1, ubyte b2, ubyte b3) @nogc nothrow pure {
    cast(void)b2;
    cast(void)b3;
    if (b0 == 0) return false;                             // 0.0.0.0/8
    if (b0 == 127) return false;                           // 127.0.0.0/8 loopback
    if (b0 == 10) return false;                            // 10.0.0.0/8 RFC1918
    if (b0 == 172 && b1 >= 16 && b1 <= 31) return false;   // RFC1918 /12 private block
    if (b0 == 192 && b1 == 168) return false;              // RFC1918 /16 private block
    if (b0 == 100 && b1 >= 64 && b1 <= 127) return false;  // RFC6598 /10 CGNAT & Tailscale
    if (b0 == 169 && b1 == 254) return false;              // 169.254.0.0/16 link-local
    if (b0 >= 224) return false;                           // 224.0.0.0/4 multicast + reserved
    return true;
}

private bool isExternalIpv6Bytes(const ref ubyte[16] ip6) @nogc nothrow pure {
    bool first10Zero = true;
    for (size_t i = 0; i < 10; ++i) {
        if (ip6[i] != 0) { first10Zero = false; break; }
    }
    // IPv4-mapped IPv6 ::ffff:a.b.c.d
    if (first10Zero && ip6[10] == 0xFF && ip6[11] == 0xFF) {
        return isExternalPublicIpv4(ip6[12], ip6[13], ip6[14], ip6[15]);
    }
    // :: unspecified or ::1 loopback
    if (first10Zero && ip6[10] == 0 && ip6[11] == 0 && ip6[12] == 0 && ip6[13] == 0 && ip6[14] == 0) {
        if (ip6[15] == 0 || ip6[15] == 1) return false;
    }
    // fe80::/10 link-local
    if (ip6[0] == 0xFE && (ip6[1] & 0xC0) == 0x80) return false;
    // fc00::/7 unique-local (ULA)
    if ((ip6[0] & 0xFE) == 0xFC) return false;
    // ff00::/8 multicast
    if (ip6[0] == 0xFF) return false;
    return true;
}

private void inspectTcpTableLineNogc(const(char)[] line, bool isV6, ref Order66SweepResult res) @nogc nothrow pure {
    // Format: sl local_address rem_address st ...
    // Field 0: sl, Field 1: local_address, Field 2: rem_address, Field 3: st ("01" = TCP_ESTABLISHED)
    const(char)[][5] fields = void;
    size_t nf = 0;
    size_t i = 0;
    while (i < line.length && nf < 5) {
        while (i < line.length && (line[i] == ' ' || line[i] == '\t')) ++i;
        if (i >= line.length) break;
        size_t s = i;
        while (i < line.length && line[i] != ' ' && line[i] != '\t' && line[i] != '\r' && line[i] != '\n') ++i;
        fields[nf++] = line[s .. i];
    }
    if (nf < 4) return;

    const(char)[] remField = fields[2];
    const(char)[] stField  = fields[3];
    if (stField != "01") return; // Only count TCP_ESTABLISHED (01)

    ptrdiff_t colon = -1;
    for (size_t k = 0; k < remField.length; ++k) {
        if (remField[k] == ':') { colon = cast(ptrdiff_t)k; break; }
    }
    if (colon <= 0) return;
    const(char)[] hexIp = remField[0 .. cast(size_t)colon];

    if (!isV6) {
        uint leIp = 0;
        if (!parseHexU32(hexIp, leIp)) return;
        // Linux /proc/net/tcp stores sin_addr.s_addr hex in host (little-endian on x86_64) order:
        // e.g. 127.0.0.1 -> 0x0100007F -> leIp & 0xFF == 127.
        ubyte b0 = cast(ubyte)(leIp & 0xFFu);
        ubyte b1 = cast(ubyte)((leIp >> 8) & 0xFFu);
        ubyte b2 = cast(ubyte)((leIp >> 16) & 0xFFu);
        ubyte b3 = cast(ubyte)((leIp >> 24) & 0xFFu);
        if (isExternalPublicIpv4(b0, b1, b2, b3)) {
            res.externalSocketCount++;
            res.appendSample("tcp_ext");
        }
    } else {
        if (hexIp.length != 32) return;
        ubyte[16] ip6 = 0;
        for (size_t w = 0; w < 4; ++w) {
            uint leWord = 0;
            if (!parseHexU32(hexIp[w * 8 .. w * 8 + 8], leWord)) return;
            ip6[w * 4 + 0] = cast(ubyte)(leWord & 0xFFu);
            ip6[w * 4 + 1] = cast(ubyte)((leWord >> 8) & 0xFFu);
            ip6[w * 4 + 2] = cast(ubyte)((leWord >> 16) & 0xFFu);
            ip6[w * 4 + 3] = cast(ubyte)((leWord >> 24) & 0xFFu);
        }
        if (isExternalIpv6Bytes(ip6)) {
            res.externalSocketCount++;
            res.appendSample("tcp6_ext");
        }
    }
}

private void scanProcTcpFileNogc(const(char)[] root, const(char)[] relPath, bool isV6, ref Order66SweepResult res) @nogc nothrow {
    if (root.length + 1 + relPath.length >= 255) return;
    char[256] pathBuf = 0;
    size_t p = 0;
    for (size_t i = 0; i < root.length; ++i) pathBuf[p++] = root[i];
    if (p > 0 && pathBuf[p - 1] != '/') pathBuf[p++] = '/';
    for (size_t i = 0; i < relPath.length; ++i) pathBuf[p++] = relPath[i];
    pathBuf[p] = '\0';

    int fd = open(pathBuf.ptr, O_RDONLY);
    if (fd < 0) return;
    scope (exit) close(fd);

    char[4096] chunk = void;
    char[512]  lineBuf = void;
    size_t     lineLen = 0;
    uint       lineIdx = 0;
    uint       guardChunks = 0;

    while (guardChunks < 256) {
        guardChunks++;
        auto n = read(fd, chunk.ptr, chunk.length);
        if (n <= 0) break;
        for (size_t i = 0; i < cast(size_t)n; ++i) {
            char c = chunk[i];
            if (c == '\n') {
                if (lineIdx > 0 && lineLen > 0) {
                    inspectTcpTableLineNogc(lineBuf[0 .. lineLen], isV6, res);
                }
                lineLen = 0;
                lineIdx++;
            } else if (lineLen + 1 < lineBuf.length) {
                lineBuf[lineLen++] = c;
            }
        }
    }
    if (lineIdx > 0 && lineLen > 0) {
        inspectTcpTableLineNogc(lineBuf[0 .. lineLen], isV6, res);
    }
}

/// Bounded, 100% read-only `@nogc nothrow` scan of `<procRoot>/<pid>/comm` and `<procRoot>/net/tcp{,6}`.
/// NEVER kills or signals any process.
Order66SweepResult runOrder66SweepNogc(const(char)[] procRoot = "/proc") @nogc nothrow {
    Order66SweepResult res;
    if (procRoot.length == 0 || procRoot.length >= 200) return res;

    char[256] dirZ = 0;
    for (size_t i = 0; i < procRoot.length; ++i) dirZ[i] = procRoot[i];
    dirZ[procRoot.length] = '\0';

    DIR* dp = opendir(dirZ.ptr);
    if (dp !is null) {
        scope (exit) closedir(dp);
        uint scannedEntries = 0;
        while (scannedEntries < 8192) {
            dirent* de = readdir(dp);
            if (de is null) break;
            scannedEntries++;

            const(char)[] dname = cstrSlice(de.d_name.ptr, de.d_name.length);
            if (dname.length == 0 || dname.length > 12) continue;
            bool allDigits = true;
            for (size_t k = 0; k < dname.length; ++k) {
                if (dname[k] < '0' || dname[k] > '9') { allDigits = false; break; }
            }
            if (!allDigits) continue;

            // Build <procRoot>/<pid>/comm
            char[256] commPath = 0;
            size_t cp = 0;
            for (size_t k = 0; k < procRoot.length; ++k) commPath[cp++] = procRoot[k];
            if (cp > 0 && commPath[cp - 1] != '/') commPath[cp++] = '/';
            for (size_t k = 0; k < dname.length; ++k) commPath[cp++] = dname[k];
            enum string kCommSfx = "/comm";
            for (size_t k = 0; k < kCommSfx.length; ++k) commPath[cp++] = kCommSfx[k];
            commPath[cp] = '\0';

            int fd = open(commPath.ptr, O_RDONLY);
            if (fd < 0) continue;
            char[64] cbuf = 0;
            auto nr = read(fd, cbuf.ptr, cbuf.length - 1);
            close(fd);
            if (nr <= 0) continue;

            size_t clen = cast(size_t)nr;
            while (clen > 0 && (cbuf[clen - 1] == '\n' || cbuf[clen - 1] == '\r' || cbuf[clen - 1] == ' ' || cbuf[clen - 1] == '\0')) {
                --clen;
            }
            const(char)[] commSlice = cbuf[0 .. clen];
            if (isRogueBloatComm(commSlice)) {
                res.bloatProcCount++;
                res.appendSample(commSlice);
            }
        }
    }

    scanProcTcpFileNogc(procRoot, "net/tcp",  false, res);
    scanProcTcpFileNogc(procRoot, "net/tcp6", true,  res);
    return res;
}
