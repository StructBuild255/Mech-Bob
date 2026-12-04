module bob.command_deck;

// ============================================================================
// Mech-Bob v0.7.1 — Auto-Generated :12002 Station Command Decks, @nogc Slot
// Resolver, Pinned Cross-Station Custom Decks & Local seat0 Portal Launcher
// ============================================================================

import core.stdc.string : memset;
import core.sys.posix.fcntl : open, O_RDWR;
import core.sys.posix.pwd : getpwuid, passwd;
import core.sys.posix.sys.types : pid_t, uid_t, gid_t;
import core.sys.posix.sys.wait : waitpid, WNOHANG;
import core.sys.posix.unistd : fork, execve, _exit, dup2, close, setsid, setgid, setuid, geteuid;

import std.conv : to;
import std.file : exists, isFile, readText, dirEntries, SpanMode;
import std.format : format;
import std.json;
import std.path : buildPath;
import std.process : environment;
import std.string : strip, split, splitLines, indexOf, startsWith, toLower, toUpper, toStringz, fromStringz;

import bob.abi : copyFixed, cstrSlice, eqIgnoreCase;
import bob.cartridge_db : CartridgeSnapshot, PairedStudioRecord, RemoteCallableRecord,
    RemoteTagRecord, StandingRuleRecord, CustomDeckRecord, CustomDeckItemRecord;

enum size_t DECK_SLOTS_PER_PAGE = 9;
enum size_t MAX_DECK_ITEMS      = 96;

enum DeckModuleTab : ubyte {
    ALL       = 0,
    HOST      = 1,
    MOTION    = 2,
    IO        = 3,
    RULES     = 4,
    FAVORITES = 5
}

string deckModuleLabel(DeckModuleTab tab) @nogc nothrow pure @safe {
    final switch (tab) {
        case DeckModuleTab.ALL:       return "ALL";
        case DeckModuleTab.HOST:      return "HOST";
        case DeckModuleTab.MOTION:    return "MOTION";
        case DeckModuleTab.IO:        return "IO";
        case DeckModuleTab.RULES:     return "RULES";
        case DeckModuleTab.FAVORITES: return "FAVORITES";
    }
}

bool parseDeckModuleTabNogc(const(char)[] rawWord, out DeckModuleTab outTab) @nogc nothrow pure {
    outTab = DeckModuleTab.ALL;
    if (rawWord.length == 0) return false;
    if (eqIgnoreCase(rawWord, "all") || eqIgnoreCase(rawWord, "everything") || eqIgnoreCase(rawWord, "main")) {
        outTab = DeckModuleTab.ALL;
        return true;
    }
    if (eqIgnoreCase(rawWord, "host") || eqIgnoreCase(rawWord, "desktop") || eqIgnoreCase(rawWord, "system")) {
        outTab = DeckModuleTab.HOST;
        return true;
    }
    if (eqIgnoreCase(rawWord, "motion") || eqIgnoreCase(rawWord, "axis") || eqIgnoreCase(rawWord, "axes") || eqIgnoreCase(rawWord, "drive")) {
        outTab = DeckModuleTab.MOTION;
        return true;
    }
    if (eqIgnoreCase(rawWord, "io") || eqIgnoreCase(rawWord, "inputs") || eqIgnoreCase(rawWord, "outputs") || eqIgnoreCase(rawWord, "relays")) {
        outTab = DeckModuleTab.IO;
        return true;
    }
    if (eqIgnoreCase(rawWord, "rules") || eqIgnoreCase(rawWord, "rule") || eqIgnoreCase(rawWord, "schedule") || eqIgnoreCase(rawWord, "schedules") || eqIgnoreCase(rawWord, "interlocks")) {
        outTab = DeckModuleTab.RULES;
        return true;
    }
    if (eqIgnoreCase(rawWord, "favorites") || eqIgnoreCase(rawWord, "favorite") || eqIgnoreCase(rawWord, "custom") || eqIgnoreCase(rawWord, "pinned")) {
        outTab = DeckModuleTab.FAVORITES;
        return true;
    }
    return false;
}

struct DeckSlotItem {
    ubyte       slotNum = 0;           // 1..9 on active page
    char[96]    callableId = 0;        // "<station>:<block>" or "<station>:tag:<key>" or "rule:<id>"
    char[32]    stationAlias = 0;
    char[64]    targetName = 0;        // Block name, GVL tag key, or rule_name
    char[64]    displayTitle = 0;      // Clean tile title
    char[16]    itemKind = 0;          // "CALLABLE" | "TAG_TOGGLE" | "RULE"
    DeckModuleTab moduleTab = DeckModuleTab.ALL;
    char[24]    executionClass = 0;    // "HOST_ACTION" | "MACHINE_ACTUATION"
    ubyte       minTier = 1;           // 1 = L1_OPERATOR, 2 = L2_COMMAND
    bool        twoStepGuard = false;  // false = 1-tap L1 HOST_ACTION; true = 5s amber L2 + ROBDD guard
    char[96]    paramSummary = 0;      // e.g. "target=youtube" | "no params"
    char[160]   defaultParamsJson = 0; // e.g. `{"target":"youtube"}`
    char[160]   description = 0;
}

struct CommandDeckPage {
    bool          hasStation = false;
    char[32]      activeStationAlias = 0;
    char[64]      stationId = 0;
    char[128]     endpointUrl = 0;
    char[128]     studioPortalUrl = 0;
    char[32]      customDeckId = 0;
    DeckModuleTab activeModule = DeckModuleTab.ALL;
    uint          pageIndex = 0;
    uint          totalPages = 1;
    uint          totalItems = 0;
    ubyte         numSlots = 0;
    DeckSlotItem[DECK_SLOTS_PER_PAGE] slots;
}

struct CommandDeckRuntimeState {
    bool          deckOpen = false;
    char[32]      activeStationAlias = 0;
    char[32]      activeCustomDeckId = 0;
    DeckModuleTab activeModule = DeckModuleTab.ALL;
    uint          pageIndex = 0;
    ulong         stateSeq = 1;
    ulong         lastWebPollMonoMs = 0;
    char[160]     lastLaunchedUrl = 0;
    uint          launchCount = 0;
}

private char asciiLowerChar(char c) @nogc nothrow pure @safe {
    return (c >= 'A' && c <= 'Z') ? cast(char)(c + 32) : c;
}

private bool containsSubstrInsensitiveNogc(const(char)[] hay, const(char)[] needle) @nogc nothrow pure @safe {
    if (needle.length == 0) return true;
    if (hay.length < needle.length) return false;
    size_t limit = hay.length - needle.length;
    for (size_t i = 0; i <= limit; ++i) {
        bool ok = true;
        for (size_t k = 0; k < needle.length; ++k) {
            if (asciiLowerChar(hay[i + k]) != asciiLowerChar(needle[k])) {
                ok = false;
                break;
            }
        }
        if (ok) return true;
    }
    return false;
}

private void appendCharsNogc(size_t N)(ref char[N] buf, ref size_t pos, const(char)[] src) @nogc nothrow pure {
    for (size_t i = 0; i < src.length && pos + 1 < N; ++i) {
        buf[pos++] = src[i];
    }
    buf[pos] = '\0';
}

private void humanizeIdentifierTitleNogc(const(char)[] raw, ref char[64] outTitle) @nogc nothrow pure {
    memset(outTitle.ptr, 0, outTitle.length);
    size_t p = 0;
    bool capNext = true;
    for (size_t i = 0; i < raw.length && p + 1 < outTitle.length; ++i) {
        char c = raw[i];
        if (c == '_' || c == '.') {
            if (p > 0 && outTitle[p - 1] != ' ') outTitle[p++] = ' ';
            capNext = true;
        } else {
            if (capNext && c >= 'a' && c <= 'z') {
                outTitle[p++] = cast(char)(c - 32);
            } else {
                outTitle[p++] = c;
            }
            capNext = false;
        }
    }
    outTitle[p] = '\0';
}

/// Normalize a paired station's `endpoint_url` into its native `:12000` (or explicit host:port)
/// Mech-Studio web portal URL (`@nogc nothrow pure`).
bool resolveStudioPortalUrlNogc(const(char)[] rawEndpoint, ref char[128] outPortalUrl) @nogc nothrow pure {
    memset(outPortalUrl.ptr, 0, outPortalUrl.length);
    size_t a = 0, b = rawEndpoint.length;
    while (a < b && (rawEndpoint[a] == ' ' || rawEndpoint[a] == '\t' || rawEndpoint[a] == '\r' || rawEndpoint[a] == '\n')) ++a;
    while (b > a && (rawEndpoint[b - 1] == ' ' || rawEndpoint[b - 1] == '\t' || rawEndpoint[b - 1] == '\r' || rawEndpoint[b - 1] == '\n')) --b;
    if (a >= b) return false;

    const(char)[] s = rawEndpoint[a .. b];
    bool isHttps = false;
    if (s.length >= 8 && eqIgnoreCase(s[0 .. 8], "https://")) {
        isHttps = true;
        s = s[8 .. $];
    } else if (s.length >= 7 && eqIgnoreCase(s[0 .. 7], "http://")) {
        s = s[7 .. $];
    }

    // Strip any path suffix ("/api/...")
    size_t slash = s.length;
    for (size_t i = 0; i < s.length; ++i) {
        if (s[i] == '/') { slash = i; break; }
    }
    const(char)[] hostPort = s[0 .. slash];
    if (hostPort.length == 0) return false;

    bool hasPort = false;
    for (size_t i = 0; i < hostPort.length; ++i) {
        if (hostPort[i] == ':') { hasPort = true; break; }
    }

    size_t p = 0;
    appendCharsNogc(outPortalUrl, p, isHttps ? "https://" : "http://");
    appendCharsNogc(outPortalUrl, p, hostPort);
    if (!hasPort) {
        appendCharsNogc(outPortalUrl, p, ":12000");
    }
    return p > 8;
}

/// Extract a JSON string value for `"key":"val"` inside a single flat JSON object slice (`@nogc nothrow pure`).
private bool extractFlatJsonStringFieldNogc(
    const(char)[] objSlice,
    const(char)[] keyName,
    ref char[64] outVal
) @nogc nothrow pure {
    memset(outVal.ptr, 0, outVal.length);
    if (objSlice.length < keyName.length + 4) return false;
    for (size_t i = 0; i + keyName.length + 3 <= objSlice.length; ++i) {
        if (objSlice[i] != '"') continue;
        if (i + 1 + keyName.length >= objSlice.length) break;
        if (objSlice[i + 1 .. i + 1 + keyName.length] != keyName) continue;
        if (objSlice[i + 1 + keyName.length] != '"') continue;
        size_t k = i + 2 + keyName.length;
        while (k < objSlice.length && (objSlice[k] == ' ' || objSlice[k] == '\t')) ++k;
        if (k >= objSlice.length || objSlice[k] != ':') continue;
        ++k;
        while (k < objSlice.length && (objSlice[k] == ' ' || objSlice[k] == '\t')) ++k;
        if (k >= objSlice.length) return false;
        if (objSlice[k] == '"') {
            ++k;
            size_t vp = 0;
            while (k < objSlice.length && objSlice[k] != '"' && vp + 1 < outVal.length) {
                if (objSlice[k] == '\\' && k + 1 < objSlice.length) ++k;
                outVal[vp++] = objSlice[k++];
            }
            outVal[vp] = '\0';
            return true;
        } else {
            size_t vp = 0;
            while (k < objSlice.length && objSlice[k] != ',' && objSlice[k] != '}' && objSlice[k] != ' ' && vp + 1 < outVal.length) {
                outVal[vp++] = objSlice[k++];
            }
            outVal[vp] = '\0';
            return vp > 0;
        }
    }
    return false;
}

/// Build concise `paramSummary` and typed `defaultParamsJson` from `RemoteCallableRecord.paramsJson` (`@nogc nothrow pure`).
void extractCallableDefaultsNogc(
    const(char)[] paramsJson,
    ref char[96] outSummary,
    ref char[160] outDefaultJson
) @nogc nothrow pure {
    memset(outSummary.ptr, 0, outSummary.length);
    memset(outDefaultJson.ptr, 0, outDefaultJson.length);

    size_t sp = 0;
    size_t jp = 0;
    appendCharsNogc(outDefaultJson, jp, "{");
    uint count = 0;

    size_t i = 0;
    while (i < paramsJson.length) {
        if (paramsJson[i] != '{') { ++i; continue; }
        size_t startObj = i;
        int depth = 0;
        while (i < paramsJson.length) {
            if (paramsJson[i] == '{') ++depth;
            else if (paramsJson[i] == '}') {
                --depth;
                if (depth == 0) { ++i; break; }
            }
            ++i;
        }
        const(char)[] obj = paramsJson[startObj .. i];
        char[64] pName = 0, pType = 0, pDef = 0;
        if (!extractFlatJsonStringFieldNogc(obj, "name", pName)) continue;
        extractFlatJsonStringFieldNogc(obj, "var_type", pType);
        bool hasDef = extractFlatJsonStringFieldNogc(obj, "default_val", pDef);

        const(char)[] nSl = cstrSlice(pName.ptr, pName.length);
        const(char)[] tSl = cstrSlice(pType.ptr, pType.length);
        const(char)[] dSl = cstrSlice(pDef.ptr, pDef.length);
        if (nSl.length == 0) continue;

        if (count > 0) appendCharsNogc(outSummary, sp, ", ");
        appendCharsNogc(outSummary, sp, nSl);
        if (hasDef && dSl.length > 0) {
            appendCharsNogc(outSummary, sp, "=");
            appendCharsNogc(outSummary, sp, dSl);
        } else if (tSl.length > 0) {
            appendCharsNogc(outSummary, sp, ":");
            appendCharsNogc(outSummary, sp, tSl);
        }

        if (hasDef && dSl.length > 0) {
            if (jp > 1) appendCharsNogc(outDefaultJson, jp, ",");
            appendCharsNogc(outDefaultJson, jp, "\"");
            appendCharsNogc(outDefaultJson, jp, nSl);
            appendCharsNogc(outDefaultJson, jp, "\":");
            if (eqIgnoreCase(tSl, "bool") || eqIgnoreCase(tSl, "boolean")) {
                bool bTrue = eqIgnoreCase(dSl, "true") || dSl == "1";
                appendCharsNogc(outDefaultJson, jp, bTrue ? "true" : "false");
            } else if ((eqIgnoreCase(tSl, "int") || eqIgnoreCase(tSl, "float") || eqIgnoreCase(tSl, "double")) &&
                       ((dSl[0] >= '0' && dSl[0] <= '9') || dSl[0] == '-')) {
                appendCharsNogc(outDefaultJson, jp, dSl);
            } else {
                appendCharsNogc(outDefaultJson, jp, "\"");
                appendCharsNogc(outDefaultJson, jp, dSl);
                appendCharsNogc(outDefaultJson, jp, "\"");
            }
        }
        ++count;
    }

    appendCharsNogc(outDefaultJson, jp, "}");
    if (count == 0) {
        copyFixed(outSummary, "no params");
    }
}

DeckModuleTab classifyCallableModuleNogc(const ref RemoteCallableRecord rc) @nogc nothrow pure {
    const(char)[] ec = cstrSlice(rc.executionClass.ptr, rc.executionClass.length);
    if (eqIgnoreCase(ec, "HOST_ACTION")) {
        return DeckModuleTab.HOST;
    }
    const(char)[] bn   = cstrSlice(rc.blockName.ptr, rc.blockName.length);
    const(char)[] desc = cstrSlice(rc.description.ptr, rc.description.length);
    bool hasMotionCue = containsSubstrInsensitiveNogc(bn, "clamp") ||
                        containsSubstrInsensitiveNogc(bn, "axis") ||
                        containsSubstrInsensitiveNogc(bn, "move") ||
                        containsSubstrInsensitiveNogc(bn, "jog") ||
                        containsSubstrInsensitiveNogc(bn, "home") ||
                        containsSubstrInsensitiveNogc(bn, "index") ||
                        containsSubstrInsensitiveNogc(bn, "saw") ||
                        containsSubstrInsensitiveNogc(bn, "spindle");
    if (!hasMotionCue && (
        containsSubstrInsensitiveNogc(bn, "io_") ||
        containsSubstrInsensitiveNogc(bn, "light") ||
        containsSubstrInsensitiveNogc(bn, "fan") ||
        containsSubstrInsensitiveNogc(bn, "relay") ||
        containsSubstrInsensitiveNogc(bn, "valve") ||
        containsSubstrInsensitiveNogc(bn, "coolant") ||
        containsSubstrInsensitiveNogc(desc, "digital output") ||
        containsSubstrInsensitiveNogc(desc, "relay"))) {
        return DeckModuleTab.IO;
    }
    return DeckModuleTab.MOTION;
}

private void populateSlotFromCallableNogc(
    const ref RemoteCallableRecord rc,
    const(char)[] stAlias,
    ref DeckSlotItem item
) @nogc nothrow pure {
    item = DeckSlotItem.init;
    const(char)[] bn = cstrSlice(rc.blockName.ptr, rc.blockName.length);
    const(char)[] ec = cstrSlice(rc.executionClass.ptr, rc.executionClass.length);
    bool isHost = eqIgnoreCase(ec, "HOST_ACTION");

    size_t cidPos = 0;
    appendCharsNogc(item.callableId, cidPos, stAlias);
    appendCharsNogc(item.callableId, cidPos, ":");
    appendCharsNogc(item.callableId, cidPos, bn);

    copyFixed(item.stationAlias, stAlias);
    copyFixed(item.targetName, bn);
    humanizeIdentifierTitleNogc(bn, item.displayTitle);
    copyFixed(item.itemKind, "CALLABLE");
    item.moduleTab = classifyCallableModuleNogc(rc);
    copyFixed(item.executionClass, isHost ? "HOST_ACTION" : "MACHINE_ACTUATION");
    item.minTier      = isHost ? cast(ubyte)(rc.bobMinTier >= 2 ? 2 : 1) : 2;
    item.twoStepGuard = !isHost; // HOST_ACTION = 1-tap L1; MACHINE_ACTUATION = 5s amber 2-step L2 + ROBDD!
    extractCallableDefaultsNogc(
        cstrSlice(rc.paramsJson.ptr, rc.paramsJson.length),
        item.paramSummary,
        item.defaultParamsJson
    );
    copyFixed(item.description, cstrSlice(rc.description.ptr, rc.description.length));
}

private void populateSlotFromWritableTagNogc(
    const ref RemoteTagRecord rt,
    const(char)[] stAlias,
    ref DeckSlotItem item
) @nogc nothrow pure {
    item = DeckSlotItem.init;
    const(char)[] tk = cstrSlice(rt.tagKey.ptr, rt.tagKey.length);
    const(char)[] vt = cstrSlice(rt.varType.ptr, rt.varType.length);

    size_t cidPos = 0;
    appendCharsNogc(item.callableId, cidPos, stAlias);
    appendCharsNogc(item.callableId, cidPos, ":tag:");
    appendCharsNogc(item.callableId, cidPos, tk);

    copyFixed(item.stationAlias, stAlias);
    copyFixed(item.targetName, tk);
    humanizeIdentifierTitleNogc(tk, item.displayTitle);
    copyFixed(item.itemKind, "TAG_TOGGLE");
    item.moduleTab = DeckModuleTab.IO;
    copyFixed(item.executionClass, "MACHINE_ACTUATION");
    item.minTier      = 2;
    item.twoStepGuard = true;

    size_t sp = 0;
    appendCharsNogc(item.paramSummary, sp, vt.length ? vt : "bool");
    appendCharsNogc(item.paramSummary, sp, " := true");
    copyFixed(item.defaultParamsJson, `{"value":true}`);
    copyFixed(item.description, cstrSlice(rt.description.ptr, rt.description.length));
}

private void appendUintNogc(size_t N)(ref char[N] buf, ref size_t pos, uint val) @nogc nothrow pure {
    char[12] rev = 0;
    size_t rl = 0;
    if (val == 0) {
        rev[rl++] = '0';
    } else {
        uint v = val;
        while (v > 0 && rl < rev.length) {
            rev[rl++] = cast(char)('0' + (v % 10u));
            v /= 10u;
        }
    }
    while (rl > 0 && pos + 1 < N) {
        buf[pos++] = rev[--rl];
    }
    buf[pos] = '\0';
}

private void populateSlotFromStandingRuleNogc(
    const ref StandingRuleRecord sr,
    const(char)[] stAlias,
    ref DeckSlotItem item
) @nogc nothrow pure {
    item = DeckSlotItem.init;
    const(char)[] rn = cstrSlice(sr.ruleName.ptr, sr.ruleName.length);
    size_t cidPos = 0;
    appendCharsNogc(item.callableId, cidPos, "rule:");
    appendUintNogc(item.callableId, cidPos, sr.id > 0 ? cast(uint)sr.id : 0u);
    copyFixed(item.stationAlias, stAlias);
    copyFixed(item.targetName, rn);
    humanizeIdentifierTitleNogc(rn, item.displayTitle);
    copyFixed(item.itemKind, "RULE");
    item.moduleTab = DeckModuleTab.RULES;
    copyFixed(item.executionClass, "MACHINE_ACTUATION");
    item.minTier      = 2;
    item.twoStepGuard = true;
    copyFixed(item.paramSummary, sr.enabled != 0 ? "ARMED (20Hz)" : "PAUSED");
    copyFixed(item.defaultParamsJson, `{}`);
    copyFixed(item.description, cstrSlice(sr.rawSource.ptr, sr.rawSource.length));
}

/// Auto-generate a paired station's (or pinned custom deck's) paginated 9-slot Command Deck
/// with zero heap allocation (`@nogc nothrow pure`).
CommandDeckPage buildCommandDeckPageNogc(
    const(CartridgeSnapshot)* cSnap,
    const(char)[] requestedStationAlias,
    DeckModuleTab moduleTab,
    uint requestedPageIndex,
    const(char)[] customDeckId = ""
) @nogc nothrow pure {
    CommandDeckPage page;
    page.activeModule = moduleTab;
    page.pageIndex    = requestedPageIndex;
    page.totalPages   = 1;
    if (cSnap is null) return page;

    // Resolve active station: requested -> default paired -> first paired
    const(PairedStudioRecord)* ps = null;
    if (requestedStationAlias.length > 0) {
        ps = cSnap.findPairedStudioByAlias(requestedStationAlias);
    }
    if (ps is null) {
        ps = cSnap.findDefaultPairedStudio();
    }
    if (ps is null && cSnap.numPairedStudios > 0) {
        ps = &cSnap.pairedStudios[0];
    }

    if (ps !is null) {
        page.hasStation = true;
        copyFixed(page.activeStationAlias, cstrSlice(ps.aliasName.ptr, ps.aliasName.length));
        copyFixed(page.stationId,          cstrSlice(ps.stationId.ptr, ps.stationId.length));
        copyFixed(page.endpointUrl,        cstrSlice(ps.endpointUrl.ptr, ps.endpointUrl.length));
        resolveStudioPortalUrlNogc(cstrSlice(ps.endpointUrl.ptr, ps.endpointUrl.length), page.studioPortalUrl);
    }

    DeckSlotItem[MAX_DECK_ITEMS] allItems;
    size_t total = 0;

    // Custom Cross-Station Favorites Deck (`FAVORITES` or explicit `customDeckId`)
    if ((moduleTab == DeckModuleTab.FAVORITES || customDeckId.length > 0) && cSnap.numCustomDeckItems > 0) {
        const(char)[] wantDeck = customDeckId;
        if (wantDeck.length == 0 && cSnap.numCustomDecks > 0) {
            wantDeck = cstrSlice(cSnap.customDecks[0].deckId.ptr, cSnap.customDecks[0].deckId.length);
        }
        copyFixed(page.customDeckId, wantDeck);
        for (size_t i = 0; i < cSnap.numCustomDeckItems && total < MAX_DECK_ITEMS; ++i) {
            const auto ci = &cSnap.customDeckItems[i];
            if (wantDeck.length > 0 && !eqIgnoreCase(cstrSlice(ci.deckId.ptr, ci.deckId.length), wantDeck)) {
                continue;
            }
            const(char)[] itemSt  = cstrSlice(ci.stationAlias.ptr, ci.stationAlias.length);
            const(char)[] itemRef = cstrSlice(ci.targetRef.ptr, ci.targetRef.length);
            const(char)[] lblOv   = cstrSlice(ci.labelOverride.ptr, ci.labelOverride.length);
            const(char)[] pOv     = cstrSlice(ci.paramsJson.ptr, ci.paramsJson.length);

            for (size_t k = 0; k < cSnap.numRemoteCallables; ++k) {
                const auto rc = &cSnap.remoteCallables[k];
                if (CartridgeSnapshot.eqStationAliasFlex(cstrSlice(rc.stationAlias.ptr, rc.stationAlias.length), itemSt) &&
                    eqIgnoreCase(cstrSlice(rc.blockName.ptr, rc.blockName.length), itemRef)) {
                    DeckSlotItem slot;
                    populateSlotFromCallableNogc(*rc, cstrSlice(rc.stationAlias.ptr, rc.stationAlias.length), slot);
                    if (lblOv.length > 0) copyFixed(slot.displayTitle, lblOv);
                    if (pOv.length > 2)   copyFixed(slot.defaultParamsJson, pOv);
                    allItems[total++] = slot;
                    break;
                }
            }
        }
    } else if (ps !is null) {
        const(char)[] stId    = cstrSlice(ps.stationId.ptr, ps.stationId.length);
        const(char)[] stAlias = cstrSlice(ps.aliasName.ptr, ps.aliasName.length);

        // 1. Station `remote_callables` (HOST_ACTION first in ALL tab for quick 1-tap access, or deterministic block order)
        for (size_t i = 0; i < cSnap.numRemoteCallables && total < MAX_DECK_ITEMS; ++i) {
            const auto rc = &cSnap.remoteCallables[i];
            if (!eqIgnoreCase(cstrSlice(rc.stationId.ptr, rc.stationId.length), stId)) continue;
            DeckSlotItem slot;
            populateSlotFromCallableNogc(*rc, stAlias, slot);
            if (moduleTab == DeckModuleTab.ALL || slot.moduleTab == moduleTab) {
                allItems[total++] = slot;
            }
        }

        // 2. Station `BOB_WRITABLE` `remote_tags` (included in IO and ALL)
        if (moduleTab == DeckModuleTab.ALL || moduleTab == DeckModuleTab.IO) {
            for (size_t i = 0; i < cSnap.numRemoteTags && total < MAX_DECK_ITEMS; ++i) {
                const auto rt = &cSnap.remoteTags[i];
                if (!eqIgnoreCase(cstrSlice(rt.stationId.ptr, rt.stationId.length), stId)) continue;
                if (!eqIgnoreCase(cstrSlice(rt.bobExposure.ptr, rt.bobExposure.length), "BOB_WRITABLE")) continue;
                DeckSlotItem slot;
                populateSlotFromWritableTagNogc(*rt, stAlias, slot);
                allItems[total++] = slot;
            }
        }

        // 3. Standing Rules (included in RULES tab)
        if (moduleTab == DeckModuleTab.RULES) {
            for (size_t i = 0; i < cSnap.numStandingRules && total < MAX_DECK_ITEMS; ++i) {
                DeckSlotItem slot;
                populateSlotFromStandingRuleNogc(cSnap.standingRules[i], stAlias, slot);
                allItems[total++] = slot;
            }
        }
    }

    page.totalItems = cast(uint)total;
    page.totalPages = (total == 0) ? 1u : cast(uint)((total + DECK_SLOTS_PER_PAGE - 1) / DECK_SLOTS_PER_PAGE);
    if (page.pageIndex >= page.totalPages) {
        page.pageIndex = page.totalPages - 1;
    }

    size_t startIdx = cast(size_t)page.pageIndex * DECK_SLOTS_PER_PAGE;
    ubyte outCount = 0;
    for (size_t idx = startIdx; idx < total && outCount < DECK_SLOTS_PER_PAGE; ++idx) {
        page.slots[outCount]         = allItems[idx];
        page.slots[outCount].slotNum = cast(ubyte)(outCount + 1);
        outCount++;
    }
    page.numSlots = outCount;
    return page;
}

/// Resolve 1-based slot (`1..9`) on `page` (`@nogc nothrow pure`).
bool resolveDeckSlotNogc(
    const ref CommandDeckPage page,
    ubyte slot1Based,
    out DeckSlotItem outItem
) @nogc nothrow pure {
    outItem = DeckSlotItem.init;
    if (slot1Based < 1 || slot1Based > page.numSlots) return false;
    outItem = page.slots[slot1Based - 1];
    return true;
}

/// Resolve a `callable_id` (`"<station>:<block>"` or `"<station>:tag:<tag>"`) across `cSnap` (`@nogc nothrow pure`).
bool resolveDeckCallableIdNogc(
    const(CartridgeSnapshot)* cSnap,
    const(char)[] callableId,
    out DeckSlotItem outItem
) @nogc nothrow pure {
    outItem = DeckSlotItem.init;
    if (cSnap is null || callableId.length < 3) return false;
    ptrdiff_t colon = -1;
    for (size_t i = 0; i < callableId.length; ++i) {
        if (callableId[i] == ':') { colon = cast(ptrdiff_t)i; break; }
    }
    if (colon <= 0 || cast(size_t)(colon + 1) >= callableId.length) return false;
    const(char)[] stPart  = callableId[0 .. cast(size_t)colon];
    const(char)[] remPart = callableId[cast(size_t)(colon + 1) .. $];
    const auto ps = cSnap.findPairedStudioByAlias(stPart);
    if (ps is null) return false;
    const(char)[] stId    = cstrSlice(ps.stationId.ptr, ps.stationId.length);
    const(char)[] stAlias = cstrSlice(ps.aliasName.ptr, ps.aliasName.length);

    if (remPart.length > 4 && eqIgnoreCase(remPart[0 .. 4], "tag:")) {
        const(char)[] wantTag = remPart[4 .. $];
        for (size_t i = 0; i < cSnap.numRemoteTags; ++i) {
            const auto rt = &cSnap.remoteTags[i];
            if (eqIgnoreCase(cstrSlice(rt.stationId.ptr, rt.stationId.length), stId) &&
                eqIgnoreCase(cstrSlice(rt.tagKey.ptr, rt.tagKey.length), wantTag)) {
                populateSlotFromWritableTagNogc(*rt, stAlias, outItem);
                outItem.slotNum = 1;
                return true;
            }
        }
        return false;
    }

    for (size_t i = 0; i < cSnap.numRemoteCallables; ++i) {
        const auto rc = &cSnap.remoteCallables[i];
        if (eqIgnoreCase(cstrSlice(rc.stationId.ptr, rc.stationId.length), stId) &&
            eqIgnoreCase(cstrSlice(rc.blockName.ptr, rc.blockName.length), remPart)) {
            populateSlotFromCallableNogc(*rc, stAlias, outItem);
            outItem.slotNum = 1;
            return true;
        }
    }
    return false;
}

private void appendSpokenCleanWordsNogc(size_t N)(ref char[N] buf, ref size_t pos, const(char)[] raw) @nogc nothrow pure {
    for (size_t i = 0; i < raw.length && pos + 1 < N; ++i) {
        char c = raw[i];
        if (c == '_' || c == '-' || c == '.') {
            if (pos > 0 && buf[pos - 1] != ' ') buf[pos++] = ' ';
        } else {
            buf[pos++] = asciiLowerChar(c);
        }
    }
    buf[pos] = '\0';
}

/// Concise Piper-safe spoken deck readback (`< 205` chars so `validReplyAndSpoken` `< 220` always holds!).
void formatDeckReadbackSpokenNogc(const ref CommandDeckPage page, ref char[220] outSpoken) @nogc nothrow pure {
    memset(outSpoken.ptr, 0, outSpoken.length);
    size_t p = 0;
    if (!page.hasStation) {
        copyFixed(outSpoken, "Zero paired Mech Studio stations available on the command deck.");
        return;
    }
    const(char)[] stAl = cstrSlice(page.activeStationAlias.ptr, page.activeStationAlias.length);
    appendSpokenCleanWordsNogc(outSpoken, p, stAl);
    appendCharsNogc(outSpoken, p, " ");
    if (page.activeModule != DeckModuleTab.ALL) {
        appendSpokenCleanWordsNogc(outSpoken, p, deckModuleLabel(page.activeModule));
        appendCharsNogc(outSpoken, p, " ");
    }
    appendCharsNogc(outSpoken, p, "deck: ");
    if (page.numSlots == 0) {
        appendCharsNogc(outSpoken, p, "zero skills in this module.");
        return;
    }

    ubyte limit = page.numSlots > 4 ? 4 : page.numSlots;
    for (ubyte i = 0; i < limit; ++i) {
        const auto s = &page.slots[i];
        const(char)[] nm = cstrSlice(s.targetName.ptr, s.targetName.length);
        if (p + nm.length + 18 >= 200) break;
        if (i > 0) appendCharsNogc(outSpoken, p, ", ");
        appendUintNogc(outSpoken, p, cast(uint)s.slotNum);
        appendCharsNogc(outSpoken, p, " ");
        appendSpokenCleanWordsNogc(outSpoken, p, nm);
    }
    if (page.numSlots > limit && p + 18 < 205) {
        appendCharsNogc(outSpoken, p, ", plus ");
        appendUintNogc(outSpoken, p, cast(uint)(page.numSlots - limit));
        appendCharsNogc(outSpoken, p, " more");
    }
    appendCharsNogc(outSpoken, p, ".");
}

// ============================================================================
// Local `seat0` Graphical Session Detector & Safe Browser Launcher (0 Shell!)
// ============================================================================
alias BrowserLaunchHook = bool delegate(string url, string seatId, out string detailOut);

struct LocalSeat0Session {
    bool   found = false;
    string sessionId;
    uint   uid = 0;
    uint   gid = 0;
    string username;
    string homeDir;
    string xdgRuntimeDir;
    string dbusAddr;
    string display;
    string waylandDisplay;
}

bool isSafePortalHttpUrl(string rawUrl) pure nothrow @safe {
    if (rawUrl.length < 10 || rawUrl.length > 256) return false;
    bool okScheme = (rawUrl.length >= 7 && rawUrl[0 .. 7] == "http://") ||
                    (rawUrl.length >= 8 && rawUrl[0 .. 8] == "https://");
    if (!okScheme) return false;
    foreach (char c; rawUrl) {
        if (c <= 0x20 || c >= 0x7F) return false;
        if (c == '"' || c == '\'' || c == '`' || c == '$' || c == ';' || c == '|' || c == '&' || c == '<' || c == '>') {
            return false;
        }
    }
    return true;
}

LocalSeat0Session detectLocalSeat0GraphicalSession(
    string systemdDirOverride = "",
    string runUserDirOverride = ""
) {
    string sysdRoot = systemdDirOverride.length ? systemdDirOverride : "/run/systemd";
    string runUser  = runUserDirOverride.length ? runUserDirOverride : "/run/user";
    LocalSeat0Session res;

    try {
        string sessionsDir = buildPath(sysdRoot, "sessions");
        string seat0File   = buildPath(sysdRoot, "seats", "seat0");
        string[] sids;
        if (exists(seat0File) && isFile(seat0File)) {
            foreach (ln; readText(seat0File).splitLines()) {
                string s = ln.strip();
                if (s.startsWith("ACTIVE=") && s.length > 7) sids ~= s[7 .. $].strip();
                else if (s.startsWith("SESSIONS=") && s.length > 9) {
                    foreach (tok; s[9 .. $].split()) {
                        if (tok.strip().length > 0) sids ~= tok.strip();
                    }
                }
            }
        }
        if (sids.length == 0 && exists(sessionsDir)) {
            foreach (de; dirEntries(sessionsDir, SpanMode.shallow)) {
                string nm = de.name[sessionsDir.length .. $];
                while (nm.length > 0 && nm[0] == '/') nm = nm[1 .. $];
                if (nm.length > 0 && nm.indexOf(".ref") < 0) sids ~= nm;
            }
        }

        foreach (sid; sids) {
            string sf = buildPath(sessionsDir, sid);
            if (!exists(sf) || !isFile(sf)) continue;
            string seat = "", stype = "", sclass = "user", state = "", disp = "", usr = "";
            uint uidVal = 0;
            bool hasUid = false;
            foreach (ln; readText(sf).splitLines()) {
                string s = ln.strip();
                if (s.startsWith("SEAT="))        seat   = s[5 .. $].strip();
                else if (s.startsWith("TYPE="))   stype  = s[5 .. $].strip().toLower();
                else if (s.startsWith("CLASS="))  sclass = s[6 .. $].strip().toLower();
                else if (s.startsWith("STATE="))  state  = s[6 .. $].strip().toLower();
                else if (s.startsWith("DISPLAY="))disp   = s[8 .. $].strip();
                else if (s.startsWith("USER="))   usr    = s[5 .. $].strip();
                else if (s.startsWith("UID=")) {
                    try { uidVal = s[4 .. $].strip().to!uint; hasUid = true; } catch (Exception) {}
                }
            }
            if (seat.length > 0 && seat != "seat0") continue;
            if (sclass == "greeter" || sclass == "manager" || sclass == "background") continue;
            if (stype != "wayland" && stype != "x11" && stype != "mir") continue;
            if (!hasUid) continue;

            LocalSeat0Session cand;
            cand.found         = true;
            cand.sessionId     = sid;
            cand.uid           = uidVal;
            cand.gid           = uidVal;
            cand.username      = usr;
            cand.display       = disp;
            cand.xdgRuntimeDir = buildPath(runUser, to!string(uidVal));
            cand.dbusAddr      = "unix:path=" ~ buildPath(cand.xdgRuntimeDir, "bus");
            passwd* pw = getpwuid(cast(uid_t)uidVal);
            if (pw !is null) {
                cand.gid = cast(uint)pw.pw_gid;
                if (pw.pw_dir !is null) cand.homeDir = fromStringz(pw.pw_dir).idup;
                if (cand.username.length == 0 && pw.pw_name !is null) cand.username = fromStringz(pw.pw_name).idup;
            }
            if (exists(buildPath(cand.xdgRuntimeDir, "wayland-0"))) cand.waylandDisplay = "wayland-0";
            else if (exists(buildPath(cand.xdgRuntimeDir, "wayland-1"))) cand.waylandDisplay = "wayland-1";
            if (cand.display.length == 0 && (stype == "x11" || exists("/tmp/.X11-unix/X0"))) cand.display = ":0";

            if (state == "active") return cand;
            if (!res.found) res = cand;
        }
    } catch (Throwable) {}

    if (!res.found && systemdDirOverride.length == 0) {
        try {
            string d = environment.get("DISPLAY", "");
            string w = environment.get("WAYLAND_DISPLAY", "");
            if (d.length > 0 || w.length > 0) {
                res.found          = true;
                res.sessionId      = "env-local";
                res.uid            = cast(uint)geteuid();
                res.gid            = res.uid;
                res.display        = d;
                res.waylandDisplay = w;
                res.xdgRuntimeDir  = environment.get("XDG_RUNTIME_DIR", format("/run/user/%u", res.uid));
                res.dbusAddr       = environment.get("DBUS_SESSION_BUS_ADDRESS", "unix:path=" ~ buildPath(res.xdgRuntimeDir, "bus"));
                res.homeDir        = environment.get("HOME", "/tmp");
            }
        } catch (Throwable) {}
    }
    return res;
}

/// Launch `url` (`http://` or `https://` only) in the active local `seat0` desktop browser
/// with zero shell interpolation (`execve("/usr/bin/xdg-open", ...)`).
bool launchBrowserUrlOnLocalSeat0(
    string url,
    out string detailOut,
    BrowserLaunchHook hook = null,
    string systemdDirOverride = "",
    string runUserDirOverride = ""
) {
    detailOut = "";
    string cleanUrl = url.strip();
    if (!isSafePortalHttpUrl(cleanUrl)) {
        detailOut = "Rejected unsafe or non-HTTP(S) portal URL";
        return false;
    }

    auto seat = detectLocalSeat0GraphicalSession(systemdDirOverride, runUserDirOverride);
    if (hook !is null) {
        return hook(cleanUrl, seat.found ? ("seat0:" ~ seat.sessionId) : "headless", detailOut);
    }

    if (!seat.found) {
        detailOut = "No active local seat0 graphical desktop session detected";
        return false;
    }

    string xdgBin = exists("/usr/bin/xdg-open") ? "/usr/bin/xdg-open" : "/bin/xdg-open";
    if (!exists(xdgBin)) {
        detailOut = "xdg-open binary not installed on host";
        return false;
    }

    const(char)* cBin = xdgBin.toStringz();
    const(char)* cUrl = cleanUrl.toStringz();
    const(char)*[3] argv;
    argv[0] = cBin;
    argv[1] = cUrl;
    argv[2] = null;

    string[] envStrings;
    envStrings ~= "HOME=" ~ (seat.homeDir.length ? seat.homeDir : "/tmp");
    envStrings ~= "USER=" ~ (seat.username.length ? seat.username : to!string(seat.uid));
    envStrings ~= "PATH=/usr/local/bin:/usr/bin:/bin";
    envStrings ~= "XDG_RUNTIME_DIR=" ~ seat.xdgRuntimeDir;
    envStrings ~= "DBUS_SESSION_BUS_ADDRESS=" ~ seat.dbusAddr;
    if (seat.display.length > 0)        envStrings ~= "DISPLAY=" ~ seat.display;
    if (seat.waylandDisplay.length > 0) envStrings ~= "WAYLAND_DISPLAY=" ~ seat.waylandDisplay;

    const(char)*[] envp;
    foreach (es; envStrings) envp ~= es.toStringz();
    envp ~= null;

    pid_t pid = fork();
    if (pid < 0) {
        detailOut = "fork() failed for seat0 browser launch";
        return false;
    }
    if (pid == 0) {
        // Double-fork detached grandchild so no zombie processes accumulate
        setsid();
        if (geteuid() == 0 && seat.uid > 0) {
            setgid(cast(gid_t)seat.gid);
            setuid(cast(uid_t)seat.uid);
        }
        int devNull = open("/dev/null", O_RDWR);
        if (devNull >= 0) {
            dup2(devNull, 0);
            dup2(devNull, 1);
            dup2(devNull, 2);
            if (devNull > 2) close(devNull);
        }
        pid_t pid2 = fork();
        if (pid2 == 0) {
            execve(cBin, argv.ptr, envp.ptr);
            _exit(127);
        }
        _exit(0);
    }

    int status = 0;
    waitpid(pid, &status, 0);
    detailOut = format("Launched %s on local seat0 session %s", cleanUrl, seat.sessionId);
    return true;
}
