module bob.rational;

// ============================================================================
// Mech-Bob v0.1.0 — @nogc Exact int64/int128 ShopRational, Geometry & Calibration
// Zero IEEE-754 drift across 64ths, thousandths ("thou"), tenths (1/10000"),
// feet/inches, linear kerf batch planning, right-triangle diagonals & 2-pt cal.
// ============================================================================

import core.stdc.stdio : snprintf;
import bob.abi : copyFixed, eqIgnoreCase;

// ----------------------------------------------------------------------------
// 1. Overflow-Safe Unsigned & Signed 128-bit Integer Helpers (@nogc nothrow pure)
// ----------------------------------------------------------------------------
struct UInt128 {
    ulong lo = 0;
    ulong hi = 0;

    bool isZero() const @nogc nothrow pure { return lo == 0 && hi == 0; }
}

int cmpU128(UInt128 a, UInt128 b) @nogc nothrow pure {
    if (a.hi != b.hi) return (a.hi < b.hi) ? -1 : 1;
    if (a.lo != b.lo) return (a.lo < b.lo) ? -1 : 1;
    return 0;
}

UInt128 addU128(UInt128 a, UInt128 b) @nogc nothrow pure {
    ulong lo = a.lo + b.lo;
    ulong carry = (lo < a.lo) ? 1UL : 0UL;
    return UInt128(lo, a.hi + b.hi + carry);
}

UInt128 subU128(UInt128 a, UInt128 b) @nogc nothrow pure {
    ulong borrow = (a.lo < b.lo) ? 1UL : 0UL;
    return UInt128(a.lo - b.lo, a.hi - b.hi - borrow);
}

UInt128 shl1U128(UInt128 a) @nogc nothrow pure {
    return UInt128(a.lo << 1, (a.hi << 1) | (a.lo >> 63));
}

UInt128 shr1U128(UInt128 a) @nogc nothrow pure {
    return UInt128((a.lo >> 1) | (a.hi << 63), a.hi >> 1);
}

UInt128 mulU64(ulong a, ulong b) @nogc nothrow pure {
    ulong aLo = a & 0xFFFF_FFFFUL;
    ulong aHi = a >> 32;
    ulong bLo = b & 0xFFFF_FFFFUL;
    ulong bHi = b >> 32;

    ulong p0 = aLo * bLo;
    ulong p1 = aLo * bHi;
    ulong p2 = aHi * bLo;
    ulong p3 = aHi * bHi;

    ulong mid1 = (p0 >> 32) + (p1 & 0xFFFF_FFFFUL) + (p2 & 0xFFFF_FFFFUL);
    ulong lo   = (p0 & 0xFFFF_FFFFUL) | (mid1 << 32);
    ulong hi   = p3 + (p1 >> 32) + (p2 >> 32) + (mid1 >> 32);
    return UInt128(lo, hi);
}

void divRemU128(UInt128 num, UInt128 den, out UInt128 quot, out UInt128 rem) @nogc nothrow pure {
    quot = UInt128(0, 0);
    rem  = UInt128(0, 0);
    if (den.isZero()) return;
    if (den.hi == 0 && num.hi == 0) {
        quot.lo = num.lo / den.lo;
        rem.lo  = num.lo % den.lo;
        return;
    }
    for (int bit = 127; bit >= 0; --bit) {
        rem = shl1U128(rem);
        ulong b = (bit >= 64) ? ((num.hi >> (bit - 64)) & 1UL) : ((num.lo >> bit) & 1UL);
        rem.lo |= b;
        if (cmpU128(rem, den) >= 0) {
            rem = subU128(rem, den);
            if (bit >= 64) quot.hi |= (1UL << (bit - 64));
            else           quot.lo |= (1UL << bit);
        }
    }
}

UInt128 gcdU128(UInt128 a, UInt128 b) @nogc nothrow pure {
    while (!b.isZero()) {
        UInt128 q, r;
        divRemU128(a, b, q, r);
        a = b;
        b = r;
    }
    return a;
}

ulong isqrtU128(UInt128 x) @nogc nothrow pure {
    if (x.isZero()) return 0;
    ulong lo = 0;
    ulong hi = 0xFFFF_FFFF_FFFF_FFFFUL;
    ulong ans = 0;
    while (lo <= hi) {
        ulong mid = lo + ((hi - lo) >> 1);
        UInt128 sq = mulU64(mid, mid);
        int c = cmpU128(sq, x);
        if (c == 0) return mid;
        if (c < 0) {
            ans = mid;
            if (mid == 0xFFFF_FFFF_FFFF_FFFFUL) break;
            lo = mid + 1;
        } else {
            if (mid == 0) break;
            hi = mid - 1;
        }
    }
    return ans;
}

ulong absI64(long v) @nogc nothrow pure {
    return (v < 0) ? (cast(ulong)(-(v + 1)) + 1UL) : cast(ulong)v;
}

ulong gcdU64(ulong a, ulong b) @nogc nothrow pure {
    while (b != 0) {
        ulong t = a % b;
        a = b;
        b = t;
    }
    return a;
}

// ----------------------------------------------------------------------------
// 2. Exact GCD-Normalized ShopRational (Canonical Base Unit: Inches)
// ----------------------------------------------------------------------------
struct ShopRational {
    long num = 0;
    long den = 1;
    bool valid = true;

    static ShopRational invalid() @nogc nothrow pure {
        return ShopRational(0, 1, false);
    }

    static ShopRational make(long n, long d = 1) @nogc nothrow pure {
        if (d == 0) return invalid();
        bool neg = (n < 0) ^ (d < 0);
        ulong un = absI64(n);
        ulong ud = absI64(d);
        if (un == 0) return ShopRational(0, 1, true);
        ulong g = gcdU64(un, ud);
        un /= g;
        ud /= g;
        if (un > cast(ulong)long.max || ud > cast(ulong)long.max) {
            return invalid();
        }
        long sn = neg ? -cast(long)un : cast(long)un;
        return ShopRational(sn, cast(long)ud, true);
    }

    static ShopRational fromS128(bool neg, UInt128 un, UInt128 ud) @nogc nothrow pure {
        if (ud.isZero()) return invalid();
        if (un.isZero()) return ShopRational(0, 1, true);
        UInt128 g = gcdU128(un, ud);
        UInt128 rn, rd, rem;
        divRemU128(un, g, rn, rem);
        divRemU128(ud, g, rd, rem);
        if (rn.hi != 0 || rd.hi != 0 || rn.lo > cast(ulong)long.max || rd.lo > cast(ulong)long.max) {
            return invalid();
        }
        long sn = neg ? -cast(long)rn.lo : cast(long)rn.lo;
        return ShopRational(sn, cast(long)rd.lo, true);
    }

    double toDouble() const @nogc nothrow pure {
        if (!valid || den == 0) return 0.0;
        return cast(double)num / cast(double)den;
    }

    double toThou() const @nogc nothrow pure {
        return toDouble() * 1000.0;
    }

    ShopRational neg() const @nogc nothrow pure {
        if (!valid || num == 0) return this;
        if (num == long.min) return invalid();
        return ShopRational(-num, den, true);
    }

    ShopRational absVal() const @nogc nothrow pure {
        if (!valid) return this;
        return (num < 0) ? neg() : this;
    }

    ShopRational add(ShopRational rhs) const @nogc nothrow pure {
        if (!valid || !rhs.valid) return invalid();
        UInt128 p1 = mulU64(absI64(num), absI64(rhs.den));
        UInt128 p2 = mulU64(absI64(rhs.num), absI64(den));
        UInt128 cd = mulU64(absI64(den), absI64(rhs.den));
        bool n1 = (num < 0);
        bool n2 = (rhs.num < 0);
        if (n1 == n2) {
            return fromS128(n1, addU128(p1, p2), cd);
        }
        int c = cmpU128(p1, p2);
        if (c == 0) return ShopRational(0, 1, true);
        if (c > 0)  return fromS128(n1, subU128(p1, p2), cd);
        return fromS128(n2, subU128(p2, p1), cd);
    }

    ShopRational sub(ShopRational rhs) const @nogc nothrow pure {
        return add(rhs.neg());
    }

    ShopRational mul(ShopRational rhs) const @nogc nothrow pure {
        if (!valid || !rhs.valid) return invalid();
        if (num == 0 || rhs.num == 0) return ShopRational(0, 1, true);
        bool negOut = (num < 0) ^ (rhs.num < 0);
        return fromS128(negOut, mulU64(absI64(num), absI64(rhs.num)), mulU64(absI64(den), absI64(rhs.den)));
    }

    ShopRational div(ShopRational rhs) const @nogc nothrow pure {
        if (!valid || !rhs.valid || rhs.num == 0) return invalid();
        bool negOut = (num < 0) ^ (rhs.num < 0);
        return fromS128(negOut, mulU64(absI64(num), absI64(rhs.den)), mulU64(absI64(den), absI64(rhs.num)));
    }

    int cmp(ShopRational rhs) const @nogc nothrow pure {
        ShopRational d = this.sub(rhs);
        if (d.num < 0) return -1;
        if (d.num > 0) return 1;
        return 0;
    }

    bool equals(ShopRational rhs) const @nogc nothrow pure {
        return valid && rhs.valid && num == rhs.num && den == rhs.den;
    }

    /// Nearest 1/64" representation (exact when den divides 64)
    ShopRational nearest64th(out bool isExact) const @nogc nothrow pure {
        isExact = false;
        if (!valid || den <= 0) return invalid();
        isExact = (64 % den == 0);
        bool isNeg = (num < 0);
        UInt128 scaled = mulU64(absI64(num), 64UL);
        UInt128 halfD  = UInt128(cast(ulong)den / 2UL, 0);
        UInt128 q, r;
        divRemU128(addU128(scaled, halfD), UInt128(cast(ulong)den, 0), q, r);
        long n64 = isNeg ? -cast(long)q.lo : cast(long)q.lo;
        return ShopRational.make(n64, 64);
    }

    /// Nearest .001" (1 thou) representation
    ShopRational nearestThou() const @nogc nothrow pure {
        if (!valid || den <= 0) return invalid();
        bool isNeg = (num < 0);
        UInt128 scaled = mulU64(absI64(num), 1000UL);
        UInt128 halfD  = UInt128(cast(ulong)den / 2UL, 0);
        UInt128 q, r;
        divRemU128(addU128(scaled, halfD), UInt128(cast(ulong)den, 0), q, r);
        long n1000 = isNeg ? -cast(long)q.lo : cast(long)q.lo;
        return ShopRational.make(n1000, 1000);
    }

    /// Format reduced fraction "379/32" or integer "192"
    size_t formatImproper(ref char[64] outBuf) const @nogc nothrow {
        if (!valid) { copyFixed(outBuf, "INVALID"); return 7; }
        int n = (den == 1)
            ? snprintf(outBuf.ptr, outBuf.length, "%lld", cast(long)num)
            : snprintf(outBuf.ptr, outBuf.length, "%lld/%lld", cast(long)num, cast(long)den);
        return (n > 0) ? cast(size_t)n : 0;
    }

    /// Format carpentry mixed fraction: e.g. 11-27/32" (rounds to nearest 1/64" with ~ prefix if inexact)
    size_t formatMixed64(ref char[64] outBuf) const @nogc nothrow {
        if (!valid) { copyFixed(outBuf, "INVALID"); return 7; }
        bool exact = false;
        ShopRational r64 = nearest64th(exact);
        const(char)* approx = exact ? "".ptr : "~".ptr;
        bool isNeg = (r64.num < 0);
        long an = isNeg ? -r64.num : r64.num;
        long whole = an / r64.den;
        long rem   = an % r64.den;
        const(char)* sign = isNeg ? "-".ptr : "".ptr;
        int n = 0;
        if (rem == 0) {
            n = snprintf(outBuf.ptr, outBuf.length, "%s%s%lld\"", approx, sign, whole);
        } else if (whole == 0) {
            n = snprintf(outBuf.ptr, outBuf.length, "%s%s%lld/%lld\"", approx, sign, rem, r64.den);
        } else {
            n = snprintf(outBuf.ptr, outBuf.length, "%s%s%lld-%lld/%lld\"", approx, sign, whole, rem, r64.den);
        }
        return (n > 0) ? cast(size_t)n : 0;
    }

    /// Format decimal inches (5 decimal places trimmed to min 3)
    size_t formatDecimal(ref char[64] outBuf) const @nogc nothrow {
        if (!valid) { copyFixed(outBuf, "INVALID"); return 7; }
        double d = toDouble();
        int n = snprintf(outBuf.ptr, outBuf.length, "%.5f", d);
        if (n <= 0) return 0;
        size_t len = cast(size_t)n;
        // Keep at least 3 decimals (e.g. 11.890"), preserve 5 for 64ths (11.84375")
        size_t dotPos = len;
        for (size_t i = 0; i < len; ++i) {
            if (outBuf[i] == '.') { dotPos = i; break; }
        }
        if (dotPos < len) {
            while (len > dotPos + 4 && outBuf[len - 1] == '0') {
                len--;
            }
        }
        if (len + 1 < outBuf.length) {
            outBuf[len++] = '"';
            outBuf[len] = 0;
        }
        return len;
    }
}

// ----------------------------------------------------------------------------
// 3. Spoken & Typed Shop Expression Parser (@nogc nothrow pure)
// ----------------------------------------------------------------------------
enum MotionUnitKind : ubyte {
    INCHES  = 0,
    PULSES  = 1,
    REVS    = 2,
    DEGREES = 3
}

struct ExprToken {
    enum Kind : ubyte {
        NUM,
        DENOM,       // e.g. 16 from "sixteenths", 2 from "half"
        PLUS,
        MINUS,
        MUL,
        DIV,
        AND,
        OF,          // "half of <operand>"
        UNIT_INCH,
        UNIT_FEET,
        UNIT_MM,     // exact 5/127"
        UNIT_THOU,   // 1/1000"
        UNIT_TENTHS, // 1/10000"
        UNIT_PULSES, // pulses / counts / steps / p
        UNIT_REVS,   // rev / revs / revolutions / turns
        UNIT_DEGREES,// deg / degree / degrees
        LPAREN,
        RPAREN
    }
    Kind         kind;
    ShopRational val;
}

private bool parseCardWord(const(char)[] w, bool coerceHomophones, out long outVal, out bool isScaleWord) @nogc nothrow pure {
    outVal = 0;
    isScaleWord = false;
    if (eqIgnoreCase(w, "zero") || eqIgnoreCase(w, "oh"))  { outVal = 0; return true; }
    if (eqIgnoreCase(w, "one") || eqIgnoreCase(w, "a") || eqIgnoreCase(w, "an")) { outVal = 1; return true; }
    if (eqIgnoreCase(w, "two"))       { outVal = 2; return true; }
    if (eqIgnoreCase(w, "three"))     { outVal = 3; return true; }
    if (eqIgnoreCase(w, "four"))      { outVal = 4; return true; }
    if (eqIgnoreCase(w, "five"))      { outVal = 5; return true; }
    if (eqIgnoreCase(w, "six"))       { outVal = 6; return true; }
    if (eqIgnoreCase(w, "seven"))     { outVal = 7; return true; }
    if (eqIgnoreCase(w, "eight"))     { outVal = 8; return true; }
    if (eqIgnoreCase(w, "nine"))      { outVal = 9; return true; }
    if (eqIgnoreCase(w, "ten"))       { outVal = 10; return true; }
    if (eqIgnoreCase(w, "eleven"))    { outVal = 11; return true; }
    if (eqIgnoreCase(w, "twelve"))    { outVal = 12; return true; }
    if (eqIgnoreCase(w, "thirteen"))  { outVal = 13; return true; }
    if (eqIgnoreCase(w, "fourteen"))  { outVal = 14; return true; }
    if (eqIgnoreCase(w, "fifteen"))   { outVal = 15; return true; }
    if (eqIgnoreCase(w, "sixteen"))   { outVal = 16; return true; }
    if (eqIgnoreCase(w, "seventeen")) { outVal = 17; return true; }
    if (eqIgnoreCase(w, "eighteen"))  { outVal = 18; return true; }
    if (eqIgnoreCase(w, "nineteen"))  { outVal = 19; return true; }
    if (eqIgnoreCase(w, "twenty"))    { outVal = 20; return true; }
    if (eqIgnoreCase(w, "thirty"))    { outVal = 30; return true; }
    if (eqIgnoreCase(w, "forty"))     { outVal = 40; return true; }
    if (eqIgnoreCase(w, "fifty"))     { outVal = 50; return true; }
    if (eqIgnoreCase(w, "sixty"))     { outVal = 60; return true; }
    if (eqIgnoreCase(w, "seventy"))   { outVal = 70; return true; }
    if (eqIgnoreCase(w, "eighty"))    { outVal = 80; return true; }
    if (eqIgnoreCase(w, "ninety"))    { outVal = 90; return true; }
    if (eqIgnoreCase(w, "hundred"))   { outVal = 100; isScaleWord = true; return true; }
    if (eqIgnoreCase(w, "thousand"))  { outVal = 1000; isScaleWord = true; return true; }

    if (coerceHomophones) {
        if (eqIgnoreCase(w, "won"))                        { outVal = 1; return true; }
        if (eqIgnoreCase(w, "to") || eqIgnoreCase(w, "too")) { outVal = 2; return true; }
        if (eqIgnoreCase(w, "for") || eqIgnoreCase(w, "fore")) { outVal = 4; return true; }
        if (eqIgnoreCase(w, "ate"))                        { outVal = 8; return true; }
    }
    return false;
}

private bool parseDenomSingleWord(const(char)[] w, out long denOut) @nogc nothrow pure {
    denOut = 0;
    if (eqIgnoreCase(w, "half") || eqIgnoreCase(w, "halves"))       { denOut = 2;  return true; }
    if (eqIgnoreCase(w, "third") || eqIgnoreCase(w, "thirds"))      { denOut = 3;  return true; }
    if (eqIgnoreCase(w, "quarter") || eqIgnoreCase(w, "quarters") ||
        eqIgnoreCase(w, "fourth")  || eqIgnoreCase(w, "fourths"))   { denOut = 4;  return true; }
    if (eqIgnoreCase(w, "eighth")  || eqIgnoreCase(w, "eighths"))   { denOut = 8;  return true; }
    if (eqIgnoreCase(w, "sixteenth") || eqIgnoreCase(w, "sixteenths")) { denOut = 16; return true; }
    if (eqIgnoreCase(w, "thirty-second") || eqIgnoreCase(w, "thirty-seconds") ||
        eqIgnoreCase(w, "32nd") || eqIgnoreCase(w, "32nds"))        { denOut = 32; return true; }
    if (eqIgnoreCase(w, "sixty-fourth") || eqIgnoreCase(w, "sixty-fourths") ||
        eqIgnoreCase(w, "64th") || eqIgnoreCase(w, "64ths"))        { denOut = 64; return true; }
    return false;
}

private bool parseDigitToken(const(char)[] s, out ShopRational rOut, out ExprToken.Kind trailingUnit) @nogc nothrow pure {
    rOut = ShopRational.invalid();
    trailingUnit = ExprToken.Kind.NUM;
    if (s.length == 0) return false;

    // Strip optional trailing unit suffix (", ', in, ft, mm, p)
    if (s[$ - 1] == '"') {
        trailingUnit = ExprToken.Kind.UNIT_INCH;
        s = s[0 .. $ - 1];
    } else if (s[$ - 1] == '\'') {
        trailingUnit = ExprToken.Kind.UNIT_FEET;
        s = s[0 .. $ - 1];
    } else if (s.length > 2 && eqIgnoreCase(s[$ - 2 .. $], "ft")) {
        trailingUnit = ExprToken.Kind.UNIT_FEET;
        s = s[0 .. $ - 2];
    } else if (s.length > 2 && eqIgnoreCase(s[$ - 2 .. $], "in")) {
        trailingUnit = ExprToken.Kind.UNIT_INCH;
        s = s[0 .. $ - 2];
    } else if (s.length > 2 && eqIgnoreCase(s[$ - 2 .. $], "mm")) {
        trailingUnit = ExprToken.Kind.UNIT_MM;
        s = s[0 .. $ - 2];
    } else if (s.length > 1 && (s[$ - 1] == 'p' || s[$ - 1] == 'P')) {
        trailingUnit = ExprToken.Kind.UNIT_PULSES;
        s = s[0 .. $ - 1];
    }
    if (s.length == 0) return false;

    bool neg = false;
    if (s[0] == '-') { neg = true; s = s[1 .. $]; }
    else if (s[0] == '+') { s = s[1 .. $]; }
    if (s.length == 0) return false;

    // Mixed hyphenated fraction: e.g. 23-15/16 (also allow comma-grouped digits e.g. 300,000)
    ptrdiff_t dashIdx = -1;
    ptrdiff_t slashIdx = -1;
    ptrdiff_t dotIdx = -1;
    for (size_t i = 0; i < s.length; ++i) {
        char c = s[i];
        if (c == ',') continue;
        if (c == '-' && dashIdx < 0) dashIdx = cast(ptrdiff_t)i;
        else if (c == '/' && slashIdx < 0) slashIdx = cast(ptrdiff_t)i;
        else if (c == '.' && dotIdx < 0) dotIdx = cast(ptrdiff_t)i;
        else if (c < '0' || c > '9') return false;
    }

    auto parseU = (const(char)[] sub, out long v) @nogc nothrow pure {
        v = 0;
        if (sub.length == 0 || sub.length > 20) return false;
        size_t digits = 0;
        foreach (ch; sub) {
            if (ch == ',') continue;
            if (ch < '0' || ch > '9') return false;
            if (++digits > 15) return false;
            v = v * 10 + cast(long)(ch - '0');
        }
        return digits > 0;
    };

    if (dashIdx > 0 && slashIdx > dashIdx) {
        long w, n, d;
        if (!parseU(s[0 .. cast(size_t)dashIdx], w)) return false;
        if (!parseU(s[cast(size_t)dashIdx + 1 .. cast(size_t)slashIdx], n)) return false;
        if (!parseU(s[cast(size_t)slashIdx + 1 .. $], d) || d == 0) return false;
        ShopRational m = ShopRational.make(w, 1).add(ShopRational.make(n, d));
        rOut = neg ? m.neg() : m;
        return rOut.valid;
    }
    if (slashIdx > 0 && dashIdx < 0 && dotIdx < 0) {
        long n, d;
        if (!parseU(s[0 .. cast(size_t)slashIdx], n)) return false;
        if (!parseU(s[cast(size_t)slashIdx + 1 .. $], d) || d == 0) return false;
        ShopRational m = ShopRational.make(n, d);
        rOut = neg ? m.neg() : m;
        return rOut.valid;
    }
    if (dotIdx >= 0 && dashIdx < 0 && slashIdx < 0) {
        long ip = 0;
        if (dotIdx > 0 && !parseU(s[0 .. cast(size_t)dotIdx], ip)) return false;
        auto fracSlice = s[cast(size_t)dotIdx + 1 .. $];
        long fp = 0;
        long scale = 1;
        if (fracSlice.length > 9) fracSlice = fracSlice[0 .. 9];
        foreach (ch; fracSlice) {
            if (ch < '0' || ch > '9') return false;
            fp = fp * 10 + cast(long)(ch - '0');
            scale *= 10;
        }
        ShopRational m = ShopRational.make(ip, 1).add(ShopRational.make(fp, scale));
        rOut = neg ? m.neg() : m;
        return rOut.valid;
    }
    if (dashIdx < 0 && slashIdx < 0 && dotIdx < 0) {
        long v = 0;
        if (!parseU(s, v)) return false;
        rOut = ShopRational.make(neg ? -v : v, 1);
        return rOut.valid;
    }
    return false;
}

/// Parse spoken or typed shop measurement/arithmetic into exact ShopRational
/// with full unit classification (`INCHES`, `PULSES`, `REVS`, `DEGREES`).
bool parseShopExpressionWithUnit(
    const(char)[] raw,
    bool coerceHomophones,
    out ShopRational resultOut,
    out MotionUnitKind unitOut
) @nogc nothrow pure {
    bool dummyExpired = false;
    return parseShopExpressionWithUnitAnaphoric(
        raw, coerceHomophones, false, ShopRational.invalid(), resultOut, unitOut, dummyExpired
    );
}

/// Anaphoric-aware ShopRational parser supporting `"that"`, `"last"`, `"it"` and `"double"`
bool parseShopExpressionWithUnitAnaphoric(
    const(char)[] raw,
    bool coerceHomophones,
    bool hasAnchor,
    ShopRational anchorVal,
    out ShopRational resultOut,
    out MotionUnitKind unitOut,
    out bool expiredAnchorOut
) @nogc nothrow pure {
    resultOut        = ShopRational.invalid();
    unitOut          = MotionUnitKind.INCHES;
    expiredAnchorOut = false;

    // Step 1: Split into word/symbol slices (max 64 raw words; preserve comma-grouped digits e.g. 300,000)
    const(char)[][64] words;
    size_t nw = 0;
    size_t i = 0;
    while (i < raw.length && nw < words.length) {
        char c = raw[i];
        if (c == ' ' || c == '\t' || c == '\r' || c == '\n' || c == ',' || c == '?') {
            ++i;
            continue;
        }
        if (c == '(' || c == ')' || c == '+' || c == '*') {
            words[nw++] = raw[i .. i + 1];
            ++i;
            continue;
        }
        size_t start = i;
        while (i < raw.length) {
            char cc = raw[i];
            if (cc == ',' && i > start && raw[i - 1] >= '0' && raw[i - 1] <= '9' &&
                i + 1 < raw.length && raw[i + 1] >= '0' && raw[i + 1] <= '9') {
                ++i;
                continue;
            }
            if (cc == ' ' || cc == '\t' || cc == '\r' || cc == '\n' || cc == ',' || cc == '?' ||
                cc == '(' || cc == ')' || cc == '+' || cc == '*') {
                break;
            }
            ++i;
        }
        words[nw++] = raw[start .. i];
    }
    if (nw == 0) return false;

    // Strip leading conversational query fillers ("what", "is", "calculate", "compute", "equals")
    size_t wIdx = 0;
    while (wIdx < nw) {
        auto w = words[wIdx];
        if (eqIgnoreCase(w, "what") || eqIgnoreCase(w, "whats") || eqIgnoreCase(w, "what's") ||
            eqIgnoreCase(w, "is") || eqIgnoreCase(w, "calculate") || eqIgnoreCase(w, "compute") ||
            eqIgnoreCase(w, "hey") || eqIgnoreCase(w, "bob")) {
            wIdx++;
        } else {
            break;
        }
    }
    if (wIdx >= nw) return false;

    // Step 2: Lexical collapse into ExprTokens (combining multi-word cardinals & denominators)
    ExprToken[64] toks;
    size_t nt = 0;
    bool sawAnchorToken = false;

    while (wIdx < nw && nt + 2 < toks.length) {
        auto w = words[wIdx];

        if (w == "(") { toks[nt++] = ExprToken(ExprToken.Kind.LPAREN, ShopRational.make(0)); wIdx++; continue; }
        if (w == ")") { toks[nt++] = ExprToken(ExprToken.Kind.RPAREN, ShopRational.make(0)); wIdx++; continue; }
        if (w == "+" || eqIgnoreCase(w, "plus") || eqIgnoreCase(w, "add")) {
            toks[nt++] = ExprToken(ExprToken.Kind.PLUS, ShopRational.make(0)); wIdx++; continue;
        }
        if (w == "-" || eqIgnoreCase(w, "minus") || eqIgnoreCase(w, "less") || eqIgnoreCase(w, "subtract")) {
            toks[nt++] = ExprToken(ExprToken.Kind.MINUS, ShopRational.make(0)); wIdx++; continue;
        }
        if (eqIgnoreCase(w, "take") && wIdx + 1 < nw && eqIgnoreCase(words[wIdx + 1], "away")) {
            toks[nt++] = ExprToken(ExprToken.Kind.MINUS, ShopRational.make(0)); wIdx += 2; continue;
        }
        if (eqIgnoreCase(w, "double") || eqIgnoreCase(w, "twice")) {
            toks[nt++] = ExprToken(ExprToken.Kind.NUM, ShopRational.make(2, 1));
            toks[nt++] = ExprToken(ExprToken.Kind.MUL, ShopRational.make(0));
            if (wIdx + 1 < nw && eqIgnoreCase(words[wIdx + 1], "of")) wIdx += 2;
            else wIdx++;
            continue;
        }
        if (eqIgnoreCase(w, "that") || eqIgnoreCase(w, "last") || eqIgnoreCase(w, "it")) {
            sawAnchorToken = true;
            ShopRational sub = (hasAnchor && anchorVal.valid) ? anchorVal : ShopRational.make(1, 1);
            toks[nt++] = ExprToken(ExprToken.Kind.NUM, sub);
            wIdx++;
            continue;
        }
        if (w == "*" || eqIgnoreCase(w, "times")) {
            toks[nt++] = ExprToken(ExprToken.Kind.MUL, ShopRational.make(0)); wIdx++; continue;
        }
        if (eqIgnoreCase(w, "multiplied") && wIdx + 1 < nw && eqIgnoreCase(words[wIdx + 1], "by")) {
            toks[nt++] = ExprToken(ExprToken.Kind.MUL, ShopRational.make(0)); wIdx += 2; continue;
        }
        if (w == "/" || eqIgnoreCase(w, "over")) {
            toks[nt++] = ExprToken(ExprToken.Kind.DIV, ShopRational.make(0)); wIdx++; continue;
        }
        if (eqIgnoreCase(w, "divided") && wIdx + 1 < nw && eqIgnoreCase(words[wIdx + 1], "by")) {
            toks[nt++] = ExprToken(ExprToken.Kind.DIV, ShopRational.make(0)); wIdx += 2; continue;
        }
        if (eqIgnoreCase(w, "and")) {
            toks[nt++] = ExprToken(ExprToken.Kind.AND, ShopRational.make(0)); wIdx++; continue;
        }
        if (eqIgnoreCase(w, "of")) {
            toks[nt++] = ExprToken(ExprToken.Kind.OF, ShopRational.make(0)); wIdx++; continue;
        }

        // Units
        if (eqIgnoreCase(w, "inch") || eqIgnoreCase(w, "inches") || eqIgnoreCase(w, "in")) {
            toks[nt++] = ExprToken(ExprToken.Kind.UNIT_INCH, ShopRational.make(1)); wIdx++; continue;
        }
        if (eqIgnoreCase(w, "foot") || eqIgnoreCase(w, "feet") || eqIgnoreCase(w, "ft")) {
            toks[nt++] = ExprToken(ExprToken.Kind.UNIT_FEET, ShopRational.make(12)); wIdx++; continue;
        }
        if (eqIgnoreCase(w, "mm") || eqIgnoreCase(w, "millimeter") || eqIgnoreCase(w, "millimeters") ||
            eqIgnoreCase(w, "millimetre") || eqIgnoreCase(w, "millimetres")) {
            toks[nt++] = ExprToken(ExprToken.Kind.UNIT_MM, ShopRational.make(5, 127)); wIdx++; continue;
        }
        if (eqIgnoreCase(w, "thou") || eqIgnoreCase(w, "thousandth") || eqIgnoreCase(w, "thousandths") ||
            eqIgnoreCase(w, "mil")  || eqIgnoreCase(w, "mils")) {
            toks[nt++] = ExprToken(ExprToken.Kind.UNIT_THOU, ShopRational.make(1, 1000)); wIdx++; continue;
        }
        if (eqIgnoreCase(w, "tenth") || eqIgnoreCase(w, "tenths")) {
            toks[nt++] = ExprToken(ExprToken.Kind.UNIT_TENTHS, ShopRational.make(1, 10000)); wIdx++; continue;
        }
        if (eqIgnoreCase(w, "pulse") || eqIgnoreCase(w, "pulses") || eqIgnoreCase(w, "p") ||
            eqIgnoreCase(w, "count") || eqIgnoreCase(w, "counts") ||
            eqIgnoreCase(w, "step")  || eqIgnoreCase(w, "steps")) {
            toks[nt++] = ExprToken(ExprToken.Kind.UNIT_PULSES, ShopRational.make(1)); wIdx++; continue;
        }
        if (eqIgnoreCase(w, "rev") || eqIgnoreCase(w, "revs") ||
            eqIgnoreCase(w, "revolution") || eqIgnoreCase(w, "revolutions") ||
            eqIgnoreCase(w, "turn") || eqIgnoreCase(w, "turns")) {
            toks[nt++] = ExprToken(ExprToken.Kind.UNIT_REVS, ShopRational.make(1)); wIdx++; continue;
        }
        if (eqIgnoreCase(w, "deg") || eqIgnoreCase(w, "degree") || eqIgnoreCase(w, "degrees")) {
            toks[nt++] = ExprToken(ExprToken.Kind.UNIT_DEGREES, ShopRational.make(1)); wIdx++; continue;
        }

        // Two-word denominators BEFORE cardinal consumption: "thirty second(s)" / "sixty fourth(s)"
        if (wIdx + 1 < nw) {
            if (eqIgnoreCase(w, "thirty") && (eqIgnoreCase(words[wIdx + 1], "second") || eqIgnoreCase(words[wIdx + 1], "seconds"))) {
                toks[nt++] = ExprToken(ExprToken.Kind.DENOM, ShopRational.make(32));
                wIdx += 2;
                continue;
            }
            if (eqIgnoreCase(w, "sixty") && (eqIgnoreCase(words[wIdx + 1], "fourth") || eqIgnoreCase(words[wIdx + 1], "fourths"))) {
                toks[nt++] = ExprToken(ExprToken.Kind.DENOM, ShopRational.make(64));
                wIdx += 2;
                continue;
            }
        }

        // Single-word denominators: half, quarter, eighth, sixteenth, 32nds, 64ths
        long singleDen = 0;
        if (parseDenomSingleWord(w, singleDen)) {
            toks[nt++] = ExprToken(ExprToken.Kind.DENOM, ShopRational.make(singleDen));
            wIdx++;
            continue;
        }

        // Spoken decimal "point five two"
        if (eqIgnoreCase(w, "point")) {
            wIdx++;
            long fp = 0;
            long scale = 1;
            bool anyD = false;
            while (wIdx < nw) {
                long dVal = 0;
                bool isSc = false;
                if (parseCardWord(words[wIdx], coerceHomophones, dVal, isSc) && !isSc && dVal >= 0 && dVal <= 9) {
                    fp = fp * 10 + dVal;
                    scale *= 10;
                    anyD = true;
                    wIdx++;
                } else {
                    break;
                }
            }
            if (!anyD) return false;
            if (nt > 0 && toks[nt - 1].kind == ExprToken.Kind.NUM) {
                toks[nt - 1].val = toks[nt - 1].val.add(ShopRational.make(fp, scale));
            } else {
                toks[nt++] = ExprToken(ExprToken.Kind.NUM, ShopRational.make(fp, scale));
            }
            continue;
        }

        // Digit literal ("23", "15/16", "23-15/16", "11.875", "16ft")
        ShopRational digVal;
        ExprToken.Kind trUnit;
        if (parseDigitToken(w, digVal, trUnit)) {
            toks[nt++] = ExprToken(ExprToken.Kind.NUM, digVal);
            if (trUnit != ExprToken.Kind.NUM) {
                toks[nt++] = ExprToken(trUnit, ShopRational.make(1));
            }
            wIdx++;
            continue;
        }

        // Spoken cardinal sequence ("twenty three", "one hundred twenty", "a" before denominator/unit)
        long cVal = 0;
        bool cScale = false;
        if (parseCardWord(w, coerceHomophones, cVal, cScale)) {
            // Special check: "half a thou" -> preceding token is DENOM(2), w is "a", next is "thou"
            if ((eqIgnoreCase(w, "a") || eqIgnoreCase(w, "an")) && nt > 0 && toks[nt - 1].kind == ExprToken.Kind.DENOM) {
                wIdx++;
                continue;
            }
            long current = 0;
            long total   = 0;
            while (wIdx < nw) {
                // Stop BEFORE "thirty seconds" or "sixty fourths"!
                if (wIdx + 1 < nw) {
                    if ((eqIgnoreCase(words[wIdx], "thirty") && (eqIgnoreCase(words[wIdx + 1], "second") || eqIgnoreCase(words[wIdx + 1], "seconds"))) ||
                        (eqIgnoreCase(words[wIdx], "sixty")  && (eqIgnoreCase(words[wIdx + 1], "fourth") || eqIgnoreCase(words[wIdx + 1], "fourths")))) {
                        break;
                    }
                }
                long v = 0;
                bool sc = false;
                if (!parseCardWord(words[wIdx], coerceHomophones, v, sc)) break;
                if (sc) {
                    if (current == 0) current = 1;
                    current *= v;
                    if (v >= 1000) { total += current; current = 0; }
                } else {
                    current += v;
                }
                wIdx++;
                // Don't merge "a" / "an" across separate number words unless starting
                if (eqIgnoreCase(words[wIdx - 1], "a") || eqIgnoreCase(words[wIdx - 1], "an")) break;
            }
            toks[nt++] = ExprToken(ExprToken.Kind.NUM, ShopRational.make(total + current, 1));
            continue;
        }

        return false; // Unrecognized token inside math expression
    }

    if (nt == 0) return false;
    if (sawAnchorToken && (!hasAnchor || !anchorVal.valid)) {
        expiredAnchorOut = true;
        return false;
    }

    // Step 3: Recursive-descent evaluation with shop precedence:
    //   MeasureAtom: mixed numbers ("23 and 15 sixteenths", "23 15/16"), fractions ("an eighth", "half a thou"),
    //                feet+inches ("6 feet 4 and a half inches"), thou/tenths
    //   PrefixOf:    "<fraction> [of] <PrefixOf>" (so "half of 23 and 15/16 minus 1/8" == (1/2 * 23_15/16) - 1/8!)
    //   MulDiv:      PrefixOf ( (* | /) PrefixOf )*
    //   AddSub:      MulDiv ( (+ | -) MulDiv )*
    size_t pos = 0;

    ShopRational parseAddSub() @nogc nothrow pure {
        ShopRational parseAtom() @nogc nothrow pure {
            if (pos >= nt) return ShopRational.invalid();
            if (toks[pos].kind == ExprToken.Kind.PLUS) {
                pos++;
                return parseAtom();
            }
            if (toks[pos].kind == ExprToken.Kind.MINUS) {
                pos++;
                return parseAtom().neg();
            }
            if (toks[pos].kind == ExprToken.Kind.LPAREN) {
                pos++;
                ShopRational inner = parseAddSub();
                if (pos < nt && toks[pos].kind == ExprToken.Kind.RPAREN) pos++;
                return inner;
            }

            ShopRational baseVal = ShopRational.invalid();
            if (toks[pos].kind == ExprToken.Kind.DENOM) {
                // Standalone denominator: "half", "quarter" -> 1/den
                baseVal = ShopRational.make(1, toks[pos].val.num);
                pos++;
            } else if (toks[pos].kind == ExprToken.Kind.NUM) {
                baseVal = toks[pos].val;
                pos++;
                // Check for immediate spoken denominator: "15 sixteenths", "three thirty seconds", "a sixty fourth"
                if (pos < nt && toks[pos].kind == ExprToken.Kind.DENOM) {
                    baseVal = baseVal.div(toks[pos].val);
                    pos++;
                } else if (pos + 1 < nt && toks[pos].kind == ExprToken.Kind.AND) {
                    // Mixed number: "23 and 15/16" or "23 and 15 sixteenths" or "23 and a half"
                    size_t save = pos;
                    pos++; // skip AND
                    ShopRational fracPart = ShopRational.invalid();
                    if (pos < nt && toks[pos].kind == ExprToken.Kind.DENOM) {
                        fracPart = ShopRational.make(1, toks[pos].val.num);
                        pos++;
                    } else if (pos < nt && toks[pos].kind == ExprToken.Kind.NUM) {
                        ShopRational nPart = toks[pos].val;
                        if (pos + 1 < nt && toks[pos + 1].kind == ExprToken.Kind.DENOM) {
                            fracPart = nPart.div(toks[pos + 1].val);
                            pos += 2;
                        } else if (nPart.den > 1) {
                            // Digit fraction "15/16"
                            fracPart = nPart;
                            pos++;
                        }
                    }
                    if (fracPart.valid) {
                        baseVal = (baseVal.num < 0) ? baseVal.sub(fracPart) : baseVal.add(fracPart);
                    } else {
                        pos = save;
                    }
                } else if (pos < nt && toks[pos].kind == ExprToken.Kind.NUM && toks[pos].val.den > 1 && baseVal.den == 1) {
                    // Space-separated typed mixed number: "23 15/16"
                    ShopRational fracPart = toks[pos].val;
                    pos++;
                    baseVal = (baseVal.num < 0) ? baseVal.sub(fracPart) : baseVal.add(fracPart);
                }
            } else {
                return ShopRational.invalid();
            }

            // Apply unit suffix (feet, inches, thou, tenths, pulses)
            if (pos < nt) {
                auto uk = toks[pos].kind;
                if (uk == ExprToken.Kind.UNIT_INCH) {
                    pos++;
                } else if (uk == ExprToken.Kind.UNIT_FEET) {
                    pos++;
                    baseVal = baseVal.mul(ShopRational.make(12, 1));
                    // Optional trailing inches after feet: e.g. "6 feet 4 and a half inches"
                    if (pos < nt && (toks[pos].kind == ExprToken.Kind.NUM || toks[pos].kind == ExprToken.Kind.DENOM)) {
                        ShopRational inchRem = parseAtom();
                        if (inchRem.valid) baseVal = baseVal.add(inchRem);
                    }
                } else if (uk == ExprToken.Kind.UNIT_MM) {
                    pos++;
                    baseVal = baseVal.mul(ShopRational.make(5, 127));
                } else if (uk == ExprToken.Kind.UNIT_THOU) {
                    pos++;
                    baseVal = baseVal.mul(ShopRational.make(1, 1000));
                } else if (uk == ExprToken.Kind.UNIT_TENTHS) {
                    pos++;
                    baseVal = baseVal.mul(ShopRational.make(1, 10000));
                } else if (uk == ExprToken.Kind.UNIT_PULSES) {
                    pos++;
                    unitOut = MotionUnitKind.PULSES;
                } else if (uk == ExprToken.Kind.UNIT_REVS) {
                    pos++;
                    unitOut = MotionUnitKind.REVS;
                } else if (uk == ExprToken.Kind.UNIT_DEGREES) {
                    pos++;
                    unitOut = MotionUnitKind.DEGREES;
                }
            }
            return baseVal;
        }

        ShopRational parsePrefixOf() @nogc nothrow pure {
            ShopRational lhs = parseAtom();
            if (!lhs.valid) return lhs;
            if (pos < nt && toks[pos].kind == ExprToken.Kind.OF) {
                pos++;
                ShopRational rhs = parsePrefixOf();
                return lhs.mul(rhs);
            }
            return lhs;
        }

        ShopRational parseMulDiv() @nogc nothrow pure {
            ShopRational lhs = parsePrefixOf();
            while (lhs.valid && pos < nt) {
                if (toks[pos].kind == ExprToken.Kind.MUL) {
                    pos++;
                    lhs = lhs.mul(parsePrefixOf());
                } else if (toks[pos].kind == ExprToken.Kind.DIV) {
                    pos++;
                    lhs = lhs.div(parsePrefixOf());
                } else {
                    break;
                }
            }
            return lhs;
        }

        ShopRational lhs = parseMulDiv();
        while (lhs.valid && pos < nt) {
            if (toks[pos].kind == ExprToken.Kind.PLUS) {
                pos++;
                lhs = lhs.add(parseMulDiv());
            } else if (toks[pos].kind == ExprToken.Kind.MINUS) {
                pos++;
                lhs = lhs.sub(parseMulDiv());
            } else {
                break;
            }
        }
        return lhs;
    }

    ShopRational res = parseAddSub();
    if (!res.valid || pos != nt) return false;
    resultOut = res;
    return true;
}

bool parseShopExpression(
    const(char)[] raw,
    bool coerceHomophones,
    out ShopRational resultOut,
    out bool outIsPulses
) @nogc nothrow pure {
    MotionUnitKind uk = MotionUnitKind.INCHES;
    bool ok = parseShopExpressionWithUnit(raw, coerceHomophones, resultOut, uk);
    outIsPulses = (uk == MotionUnitKind.PULSES);
    return ok;
}

// ----------------------------------------------------------------------------
// 4. Linear Stock & Blade-Kerf Batch Planner (@nogc nothrow pure)
// ----------------------------------------------------------------------------
struct BatchCutPlan {
    bool              valid = false;
    ShopRational      stockLen;
    ShopRational      endTrim;
    ShopRational      bladeKerf;
    ShopRational      partLen;
    int               pieceCount = 0;
    ShopRational      usableAfterTrim;
    ShopRational      exactDropRemainder;     // After trim + N*(part + kerf)
    ShopRational      untrimmedKerfRemainder; // Stock - N*(part + kerf), e.g. 23-9/16" on 192"
    ShopRational      fixedBackstopPos;       // Pull-to-stop fence setpoint (= partLen)
    ShopRational[64]  pusherStopPositions;    // Progressive pusher index positions
    size_t            numStops = 0;
}

BatchCutPlan planLinearBatch(
    ShopRational stockLen,
    ShopRational endTrim,
    ShopRational bladeKerf,
    ShopRational partLen
) @nogc nothrow pure {
    BatchCutPlan p;
    if (!stockLen.valid || !endTrim.valid || !bladeKerf.valid || !partLen.valid) return p;
    if (stockLen.num <= 0 || partLen.num <= 0 || endTrim.num < 0 || bladeKerf.num < 0) return p;

    ShopRational usable = stockLen.sub(endTrim);
    if (!usable.valid || usable.num <= 0) return p;

    p.stockLen        = stockLen;
    p.endTrim         = endTrim;
    p.bladeKerf       = bladeKerf;
    p.partLen         = partLen;
    p.usableAfterTrim = usable;
    p.fixedBackstopPos= partLen;

    ShopRational step = partLen.add(bladeKerf); // Each cut consumes part + kerf
    ShopRational rem  = usable;
    int count = 0;

    while (count < 10_000) {
        if (rem.cmp(step) >= 0) {
            rem = rem.sub(step);
            if (p.numStops < p.pusherStopPositions.length) {
                p.pusherStopPositions[p.numStops++] = rem;
            }
            count++;
        } else if (rem.cmp(partLen) >= 0) {
            // Final piece fits cleanly with no trailing cut needed (or blade kerf trims into zero waste)
            rem = ShopRational.make(0, 1);
            if (p.numStops < p.pusherStopPositions.length) {
                p.pusherStopPositions[p.numStops++] = rem;
            }
            count++;
            break;
        } else {
            break;
        }
    }

    p.pieceCount             = count;
    p.exactDropRemainder     = rem;
    p.untrimmedKerfRemainder = stockLen.sub(step.mul(ShopRational.make(count, 1)));
    if (p.untrimmedKerfRemainder.num < 0) {
        p.untrimmedKerfRemainder = ShopRational.make(0, 1);
    }
    p.valid = true;
    return p;
}

// ----------------------------------------------------------------------------
// 5. Right-Triangle / Squareness Diagonal Solver (@nogc nothrow pure)
// ----------------------------------------------------------------------------
struct RightTriangleResult {
    bool         valid = false;
    ShopRational legA;
    ShopRational legB;
    ShopRational hypMicroInch; // Exact micro-inch isqrt rational
    ShopRational hypNearest64;
    ShopRational hypNearestThou;
    ShopRational riseOverRun;
    bool         isExactRational = false;
}

RightTriangleResult solveRightTriangle(ShopRational a, ShopRational b) @nogc nothrow pure {
    RightTriangleResult r;
    if (!a.valid || !b.valid || a.num <= 0 || b.num <= 0) return r;
    r.legA        = a;
    r.legB        = b;
    r.riseOverRun = a.div(b);

    // Scale legs to micro-inches (10^6) -> square fits cleanly inside UInt128 up to > 100,000 inches
    enum ulong kScale = 1_000_000UL;
    UInt128 qA, rA, qB, rB;
    divRemU128(mulU64(cast(ulong)a.num, kScale), UInt128(cast(ulong)a.den, 0), qA, rA);
    divRemU128(mulU64(cast(ulong)b.num, kScale), UInt128(cast(ulong)b.den, 0), qB, rB);

    UInt128 sumSq = addU128(mulU64(qA.lo, qA.lo), mulU64(qB.lo, qB.lo));
    ulong rootMicro = isqrtU128(sumSq);
    UInt128 checkSq = mulU64(rootMicro, rootMicro);
    r.isExactRational = (cmpU128(checkSq, sumSq) == 0 && rA.isZero() && rB.isZero());

    r.hypMicroInch   = ShopRational.make(cast(long)rootMicro, cast(long)kScale);
    bool dummyExact  = false;
    r.hypNearest64   = r.hypMicroInch.nearest64th(dummyExact);
    r.hypNearestThou = r.hypMicroInch.nearestThou();
    r.valid          = true;
    return r;
}

// ----------------------------------------------------------------------------
// 6. 2-Point Empirical Tape-Measure Calibration (@nogc nothrow pure)
// ----------------------------------------------------------------------------
struct Calibration2Pt {
    bool         valid = false;
    ShopRational pulsesPerInch;     // Exact signed or positive rational scale
    long         zeroOffsetPulses = 0;

    long inchesToPulses(ShopRational posInches) const @nogc nothrow pure {
        if (!valid || !posInches.valid) return 0;
        ShopRational p = posInches.mul(pulsesPerInch);
        if (!p.valid || p.den == 0) return zeroOffsetPulses;
        bool isNeg = (p.num < 0);
        ulong an = absI64(p.num);
        ulong ud = cast(ulong)p.den;
        ulong rounded = (an + ud / 2UL) / ud;
        long delta = isNeg ? -cast(long)rounded : cast(long)rounded;
        return zeroOffsetPulses + delta;
    }

    ShopRational pulsesToInches(long pulses) const @nogc nothrow pure {
        if (!valid || pulsesPerInch.num == 0) return ShopRational.invalid();
        ShopRational net = ShopRational.make(pulses - zeroOffsetPulses, 1);
        return net.div(pulsesPerInch);
    }
}

Calibration2Pt computeCalibration2Pt(
    long pulseA, ShopRational tapeInchesA,
    long pulseB, ShopRational tapeInchesB
) @nogc nothrow pure {
    Calibration2Pt cal;
    if (!tapeInchesA.valid || !tapeInchesB.valid) return cal;
    ShopRational dInches = tapeInchesB.sub(tapeInchesA);
    long dPulses = pulseB - pulseA;
    if (!dInches.valid || dInches.num == 0 || dPulses == 0) return cal;

    ShopRational ppi = ShopRational.make(dPulses, 1).div(dInches);
    if (!ppi.valid || ppi.num == 0) return cal;

    cal.pulsesPerInch = ppi;
    cal.valid         = true;
    cal.zeroOffsetPulses = 0;
    long expectedAtA  = cal.inchesToPulses(tapeInchesA);
    cal.zeroOffsetPulses = pulseA - expectedAtA;
    return cal;
}
