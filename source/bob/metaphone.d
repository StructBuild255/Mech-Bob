module bob.metaphone;

// ============================================================================
// Mech-Bob v0.1.0 — @nogc Double Metaphone & Bounded Edit-Distance Matcher
// Matches noisy Bluetooth HFP / shop utterances (e.g. "bax top" -> "PKSTP" ==
// "BACKSTOP") with zero heap allocations.
// ============================================================================

struct MetaphoneKey {
    char[8] pri = 0;
    char[8] sec = 0;
    size_t  priLen = 0;
    size_t  secLen = 0;

    const(char)[] priSlice() const return @nogc nothrow pure { return pri[0 .. priLen]; }
    const(char)[] secSlice() const return @nogc nothrow pure { return sec[0 .. secLen]; }
}

private bool isVowel(char c) @nogc nothrow pure {
    return c == 'A' || c == 'E' || c == 'I' || c == 'O' || c == 'U' || c == 'Y';
}

private bool matchAt(const(char)[] buf, size_t idx, const(char)[] pat) @nogc nothrow pure {
    if (idx + pat.length > buf.length) return false;
    for (size_t i = 0; i < pat.length; ++i) {
        if (buf[idx + i] != pat[i]) return false;
    }
    return true;
}

/// Compute Lawrence Philips Double Metaphone keys (up to 6 phonetic chars) in @nogc
MetaphoneKey doubleMetaphone(const(char)[] raw) @nogc nothrow pure {
    MetaphoneKey res;
    char[48] w = 0;
    size_t n = 0;

    // Normalize uppercase letters only (collapsing spaces/hyphens so "bax top" -> "BAXTOP")
    for (size_t i = 0; i < raw.length && n + 2 < w.length; ++i) {
        char c = raw[i];
        if (c >= 'a' && c <= 'z') c = cast(char)(c - 32);
        if (c >= 'A' && c <= 'Z') {
            w[n++] = c;
        }
    }
    if (n == 0) return res;
    const(char)[] s = w[0 .. n];

    enum size_t kMaxCode = 6;
    void addBoth(char c) @nogc nothrow pure {
        if (res.priLen < kMaxCode) res.pri[res.priLen++] = c;
        if (res.secLen < kMaxCode) res.sec[res.secLen++] = c;
    }
    void addAlt(char p, char a) @nogc nothrow pure {
        if (res.priLen < kMaxCode) res.pri[res.priLen++] = p;
        if (res.secLen < kMaxCode) res.sec[res.secLen++] = a;
    }
    void addStrBoth(const(char)[] str) @nogc nothrow pure {
        foreach (ch; str) addBoth(ch);
    }

    size_t cur = 0;
    if (matchAt(s, 0, "GN") || matchAt(s, 0, "KN") || matchAt(s, 0, "PN") ||
        matchAt(s, 0, "WR") || matchAt(s, 0, "PS")) {
        cur = 1;
    } else if (s[0] == 'X') {
        addBoth('S');
        cur = 1;
    }

    while (cur < n && (res.priLen < kMaxCode || res.secLen < kMaxCode)) {
        char c = s[cur];
        char next = (cur + 1 < n) ? s[cur + 1] : 0;
        char prev = (cur > 0)     ? s[cur - 1] : 0;

        switch (c) {
            case 'A': case 'E': case 'I': case 'O': case 'U': case 'Y':
                if (cur == 0) addBoth('A');
                cur++;
                break;

            case 'B':
                addBoth('P');
                cur += (next == 'B') ? 2 : 1;
                break;

            case 'C':
                if (matchAt(s, cur, "CH")) {
                    addBoth('X');
                    cur += 2;
                } else if (matchAt(s, cur, "CK")) {
                    addBoth('K');
                    cur += 2;
                } else if (next == 'I' || next == 'E' || next == 'Y') {
                    addBoth('S');
                    cur += 1;
                } else {
                    addBoth('K');
                    cur += (next == 'C' || next == 'K' || next == 'Q') ? 2 : 1;
                }
                break;

            case 'D':
                if (matchAt(s, cur, "DG") && cur + 2 < n &&
                    (s[cur + 2] == 'I' || s[cur + 2] == 'E' || s[cur + 2] == 'Y')) {
                    addBoth('J');
                    cur += 3;
                } else {
                    addBoth('T');
                    cur += (next == 'D' || next == 'T') ? 2 : 1;
                }
                break;

            case 'F':
                addBoth('F');
                cur += (next == 'F') ? 2 : 1;
                break;

            case 'G':
                if (next == 'H') {
                    if (cur > 0 && !isVowel(prev)) {
                        addBoth('K');
                    } else if (cur == 0) {
                        addBoth('K');
                    }
                    cur += 2;
                } else if (next == 'N') {
                    if (cur > 0) addBoth('N');
                    cur += 2;
                } else if (next == 'I' || next == 'E' || next == 'Y') {
                    addAlt('J', 'K');
                    cur += 1;
                } else {
                    addBoth('K');
                    cur += (next == 'G') ? 2 : 1;
                }
                break;

            case 'H':
                if ((cur == 0 || isVowel(prev)) && isVowel(next)) {
                    addBoth('H');
                    cur += 2;
                } else {
                    cur += 1;
                }
                break;

            case 'J':
                addBoth('J');
                cur += (next == 'J') ? 2 : 1;
                break;

            case 'K':
                if (prev != 'C') addBoth('K');
                cur += (next == 'K') ? 2 : 1;
                break;

            case 'L':
                addBoth('L');
                cur += (next == 'L') ? 2 : 1;
                break;

            case 'M':
                addBoth('M');
                cur += (next == 'M') ? 2 : 1;
                break;

            case 'N':
                addBoth('N');
                cur += (next == 'N') ? 2 : 1;
                break;

            case 'P':
                if (next == 'H') {
                    addBoth('F');
                    cur += 2;
                } else {
                    addBoth('P');
                    cur += (next == 'P' || next == 'B') ? 2 : 1;
                }
                break;

            case 'Q':
                addBoth('K');
                cur += (next == 'Q') ? 2 : 1;
                break;

            case 'R':
                addBoth('R');
                cur += (next == 'R') ? 2 : 1;
                break;

            case 'S':
                if (matchAt(s, cur, "SH")) {
                    addBoth('X');
                    cur += 2;
                } else {
                    addBoth('S');
                    cur += (next == 'S' || next == 'Z') ? 2 : 1;
                }
                break;

            case 'T':
                if (matchAt(s, cur, "TH")) {
                    addAlt('0', 'T');
                    cur += 2;
                } else if (matchAt(s, cur, "TIA") || matchAt(s, cur, "TIO")) {
                    addBoth('X');
                    cur += 3;
                } else {
                    addBoth('T');
                    cur += (next == 'T' || next == 'D') ? 2 : 1;
                }
                break;

            case 'V':
                addBoth('F');
                cur += (next == 'V') ? 2 : 1;
                break;

            case 'W':
                if (matchAt(s, cur, "WH") && cur == 0) {
                    addBoth('H');
                    cur += 2;
                } else if (isVowel(next)) {
                    addBoth('A');
                    cur += 1;
                } else {
                    cur += 1;
                }
                break;

            case 'X':
                addStrBoth("KS");
                cur += (next == 'X') ? 2 : 1;
                break;

            case 'Z':
                addBoth('S');
                cur += (next == 'Z') ? 2 : 1;
                break;

            default:
                cur++;
                break;
        }
    }
    return res;
}

/// Bounded Levenshtein edit distance on short ASCII / Metaphone strings (@nogc)
uint editDistanceAscii(const(char)[] a, const(char)[] b) @nogc nothrow pure {
    enum size_t kCap = 24;
    size_t la = a.length < kCap ? a.length : kCap;
    size_t lb = b.length < kCap ? b.length : kCap;
    if (la == 0) return cast(uint)lb;
    if (lb == 0) return cast(uint)la;

    uint[kCap + 1] prev;
    uint[kCap + 1] curr;
    for (size_t j = 0; j <= lb; ++j) prev[j] = cast(uint)j;

    for (size_t i = 1; i <= la; ++i) {
        curr[0] = cast(uint)i;
        char ca = (a[i - 1] >= 'a' && a[i - 1] <= 'z') ? cast(char)(a[i - 1] - 32) : a[i - 1];
        for (size_t j = 1; j <= lb; ++j) {
            char cb = (b[j - 1] >= 'a' && b[j - 1] <= 'z') ? cast(char)(b[j - 1] - 32) : b[j - 1];
            uint cost = (ca == cb) ? 0u : 1u;
            uint del  = prev[j] + 1u;
            uint ins  = curr[j - 1] + 1u;
            uint sub  = prev[j - 1] + cost;
            uint m    = del < ins ? del : ins;
            if (sub < m) m = sub;
            curr[j] = m;
        }
        for (size_t j = 0; j <= lb; ++j) prev[j] = curr[j];
    }
    return prev[lb];
}

bool metaphoneMatches(const ref MetaphoneKey cand, const(char)[] targetPri, const(char)[] targetSec) @nogc nothrow pure {
    auto cp = cand.priSlice();
    auto cs = cand.secSlice();
    if (cp.length == 0) return false;
    if (cp == targetPri || cp == targetSec || cs == targetPri || cs == targetSec) {
        return true;
    }
    // Allow distance-1 match ONLY on longer (>= 4 phoneme) multi-syllable shop targets
    if (cp.length >= 4 && targetPri.length >= 4 && editDistanceAscii(cp, targetPri) <= 1) {
        return true;
    }
    return false;
}
