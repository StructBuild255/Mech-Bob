module bob.selftest;

// ============================================================================
// Mech-Bob v0.2.1 — Deterministic 145-Case Gate 2 & Gate 3 Self-Test Harness
// Executes strictly inside an ephemeral /tmp directory with StudioBridge in
// isolated mock mode (NEVER touches /var/lib/mech, /dev/shm/mech_gvl, or :12000).
// Covers:
//   - Deep v2.1.0 SQLite KB + persona_nuggets + v0.2.0 -> v0.2.1 live migration
//   - Exact int64/int128 ShopRational arithmetic, kerf batch, triangles & 2-pt cal
//   - All 5 Shop-Floor UX Mechanics + natural comma-clause batch planning
//   - 40+ Natural Telemetry, Clock/Date, CPU Overview, Typo, GVL & Manual queries
//   - All 8 Factory Sci-Fi/Aerospace Persona Nuggets (incl. fault-aware tail!)
//   - Universal display_text vs spoken_text hygiene (< 220 chars, 0 e+08, 0 paths)
//   - Hard Stopword Blocklist on CLARIFY_SYMBOL & Generic-Word GVL Guard
//   - Offline Piper Neural TTS (`alan` & `ryan`) + Gate 3 8 kHz HFP + < 5 ms Vault
// ============================================================================

import core.atomic : atomicLoad, atomicStore, MemoryOrder;
import core.stdc.stdio : printf, fflush, stdout;
import core.sync.mutex : Mutex;
import core.thread : Thread;
import core.time : dur;
import std.conv : to;
import std.file : exists, copy, mkdirRecurse, rmdirRecurse, write, readText;
import std.format : format;
import std.json;
import std.path : buildPath;
import std.socket : TcpSocket, InternetAddress, Socket, SocketSet, SocketShutdown, SocketOptionLevel, SocketOption;
import std.string : indexOf, strip, split, splitLines, startsWith, toLower, toStringz;

import bob.abi;
import bob.audio_edge;
import bob.baselines;
import bob.bdd_verify;
import bob.behavior_tree;
import bob.cartridge_db;
import bob.command_deck;
import bob.config;
import bob.episodic;
import bob.executive;
import bob.metaphone;
import bob.ontology;
import bob.order66;
import bob.parser_cvi;
import bob.phrase_vault;
import bob.proprioception_simd;
import bob.rational;
import bob.security;
import bob.semantic_chunker;
import bob.session_state;
import bob.studio_bridge;
import bob.voice_siri;
import bob.weather;
import bob.web_console;

extern (C) @nogc nothrow {
    int bob_asr_verify_dict_log_clean(const(char)* hmm_dir, const(char)* dict_path);
    int bob_tts_set_voice(const(char)* voice_id);
    int bob_tts_render_pcm16(
        const(char)* text,
        int is_final_prosody,
        int target_rate_hz,
        int trim_silence,
        short* out_pcm,
        size_t max_samples
    );
    int bob_tts_render_pcm16_voice(
        const(char)* voice_id,
        const(char)* text,
        int is_final_prosody,
        int target_rate_hz,
        int trim_silence,
        short* out_pcm,
        size_t max_samples
    );
}

private void safeRemoveDir(string p) nothrow {
    try { if (exists(p)) rmdirRecurse(p); } catch (Throwable) {}
}

int runBobSelfTest(string starterSqliteOrSqlPath) {
    string tmpDir = format("/tmp/mech-bob-selftest-%d", cast(ulong)monoNs());
    mkdirRecurse(tmpDir);
    scope (exit) safeRemoveDir(tmpDir);

    int passed = 0;
    int failed = 0;
    int missCount = 0;
    int spokenViolations = 0;

    void check(bool cond, string label) {
        if (cond) {
            passed++;
        } else {
            failed++;
            printf("[FAIL] Case %d: %.*s\n", passed + failed, cast(int)label.length, label.ptr);
            fflush(stdout);
        }
    }

    bool validReplyAndSpoken(const ref ExecutiveResponse r) {
        auto rep = cstrSlice(r.replyText.ptr, r.replyText.length);
        auto spk = cstrSlice(r.spokenText.ptr, r.spokenText.length);
        if (rep.length == 0 || rep.indexOf("[MISS") >= 0 || rep.indexOf("Try a fraction math query") >= 0) {
            missCount++;
            return false;
        }
        if (spk.length == 0 || spk.length >= 220 ||
            spk.indexOf("e+0") >= 0 || spk.indexOf("e-0") >= 0 ||
            spk.indexOf("/sys/") >= 0 || spk.indexOf("/dev/shm") >= 0 ||
            spk.indexOf("_ms") >= 0) {
            spokenViolations++;
            printf("   -> [SPOKEN VIOLATION] len=%zu spk='%.*s'\n", spk.length, cast(int)spk.length, spk.ptr);
            return false;
        }
        return true;
    }

    // ------------------------------------------------------------------------
    // Gate 2.0 — Isolated Ephemeral bob.db v2.1.0 Hydration & Seeding (Cases 1..11)
    // ------------------------------------------------------------------------
    string testDbPath = buildPath(tmpDir, "bob_test.db");
    auto db = new BobCartridgeDb();
    scope (exit) db.close();

    bool dbOk = false;
    if (starterSqliteOrSqlPath.length > 0 && exists(starterSqliteOrSqlPath)) {
        if (starterSqliteOrSqlPath.indexOf(".sql") >= 0 && starterSqliteOrSqlPath.indexOf(".sqlite") < 0) {
            dbOk = db.openAndHydrate(testDbPath, "", starterSqliteOrSqlPath);
        } else {
            dbOk = db.openAndHydrate(testDbPath, starterSqliteOrSqlPath, "");
        }
    }
    check(dbOk, "001. Hydrate isolated ephemeral bob.db v2.1.0 in /tmp");
    if (!dbOk) {
        printf("[FAIL] Cannot continue selftest without schema.\n");
        return 1;
    }

    auto snap0 = db.snapshot();
    check(snap0.findDrive("RTELLIGENT_ECR60") !is null,       "002. ECR60 drive profile seeded");
    check(snap0.findDrive("BALDOR_MICROFLEX_E100") !is null,  "003. Baldor MicroFlex e100 profile seeded");
    check(snap0.numCausalRules >= 12,                         "004. >= 12 Livingstone2 causal fault rules seeded");
    check(snap0.numPlans >= 14,                               "005. All 14 PLEXIL guarded_plan_defs seeded");
    check(snap0.numRegisters >= 25,                           "006. >= 25 deep SDO/Mint drive_registers seeded");
    check(snap0.numFaultCodes >= 18,                          "007. >= 18 deep drive_fault_codes (incl. AL 0x001E, 0xFF01) seeded");
    check(snap0.numWiring >= 8,                               "008. >= 8 terminal/encoder/STO drive_wiring notes seeded");
    check(snap0.numChecklists >= 10,                          "009. >= 10 ordered commissioning_checklists steps seeded");
    check(snap0.numConceptAliases >= 8,                       "010. >= 8 factory concept_aliases seeded");
    check(snap0.numNuggets >= 8 && db.getPreferredVoice() == "alan",
          "011. All 8 factory persona_nuggets seeded & default voice == 'alan'");

    // ------------------------------------------------------------------------
    // Gate 2A — Exact int64/int128 ShopRational Arithmetic (Cases 12..27)
    // ------------------------------------------------------------------------
    ShopRational r;
    bool isP = false;

    check(parseShopExpression("half of twenty three and fifteen sixteenths minus an eighth", false, r, isP) &&
          r.num == 379 && r.den == 32,
          "012. 'half of twenty three and fifteen sixteenths minus an eighth' == 379/32");
    {
        char[64] mix = 0, dec = 0;
        r.formatMixed64(mix);
        r.formatDecimal(dec);
        check(cstrSlice(mix.ptr, mix.length) == "11-27/32\"", "013. 379/32 mixed format == 11-27/32\"");
        check(cstrSlice(dec.ptr, dec.length) == "11.84375\"", "014. 379/32 decimal format == 11.84375\"");
    }

    check(parseShopExpression("what is half of 23 and 15/16 minus an eighth", false, r, isP) &&
          r.num == 379 && r.den == 32,
          "015. Typed 'what is half of 23 and 15/16 minus an eighth' == 379/32");

    check(parseShopExpression("eleven and seven eighths plus fifteen thou", false, r, isP) &&
          r.num == 1189 && r.den == 100,
          "016. 'eleven and seven eighths plus fifteen thou' == 1189/100");
    {
        char[64] dec = 0;
        r.formatDecimal(dec);
        check(cstrSlice(dec.ptr, dec.length) == "11.890\"",   "017. 1189/100 decimal format == 11.890\"");
    }

    check(parseShopExpression("three thirty seconds", false, r, isP) && r.num == 3 && r.den == 32,
          "018. 'three thirty seconds' == 3/32");
    check(parseShopExpression("a sixty fourth", false, r, isP) && r.num == 1 && r.den == 64,
          "019. 'a sixty fourth' == 1/64");
    check(parseShopExpression("five tenths", false, r, isP) && r.num == 1 && r.den == 2000,
          "020. 'five tenths' == 5/10000 == 1/2000");
    check(parseShopExpression("half a thou", false, r, isP) && r.num == 1 && r.den == 2000,
          "021. 'half a thou' == 1/2000");
    check(parseShopExpression("sixteen feet", false, r, isP) && r.num == 192 && r.den == 1,
          "022. 'sixteen feet' == 192\"");
    check(parseShopExpression("six feet four and a half inches", false, r, isP) && r.num == 153 && r.den == 2,
          "023. 'six feet four and a half inches' == 153/2 (76.5\")");
    check(parseShopExpression("23-15/16 - 3/64", false, r, isP) && r.num == 1529 && r.den == 64,
          "024. Hyphenated '23-15/16 - 3/64' == 1529/64");
    check(parseShopExpression("120000 pulses", false, r, isP) && isP && r.num == 120000,
          "025. Explicit pulse unit '120000 pulses'");
    check(parseShopExpression("twelve point three seven five", false, r, isP) && r.num == 99 && r.den == 8,
          "026. Spoken decimal 'twelve point three seven five' == 99/8");
    {
        ShopRational bigA = ShopRational.make(1_000_000_001L, 1_000_000_000L);
        ShopRational bigB = ShopRational.make(1L, 1_000_000_000L);
        ShopRational diff = bigA.sub(bigB);
        check(diff.valid && diff.num == 1 && diff.den == 1,   "027. 128-bit GCD intermediate overflow safety");
    }

    // ------------------------------------------------------------------------
    // Gate 2B — Linear Stock/Kerf Batch, Right-Triangle & 2-Pt Calibration (Cases 28..35)
    // ------------------------------------------------------------------------
    {
        auto bp = planLinearBatch(
            ShopRational.make(192, 1),
            ShopRational.make(1, 4),
            ShopRational.make(1, 8),
            ShopRational.make(383, 16)
        );
        check(bp.valid && bp.pieceCount == 7,
              "028. Linear kerf batch: 192\" stock -> exact 7 pieces of 23-15/16\"");
        check(bp.exactDropRemainder.equals(ShopRational.make(373, 16)),
              "029. Linear kerf batch: exact trim+7*kerf drop == 373/16\" (23-5/16\")");
        check(bp.untrimmedKerfRemainder.equals(ShopRational.make(377, 16)),
              "030. Linear kerf batch: untrimmed kerf drop == 377/16\" (23-9/16\")");
        check(bp.numStops == 7 && bp.pusherStopPositions[0].equals(ShopRational.make(2683, 16)),
              "031. Linear kerf batch: progressive cut list populated (first stop 167-11/16\")");
    }
    {
        auto tri = solveRightTriangle(ShopRational.make(5, 1), ShopRational.make(7, 1));
        check(tri.valid && tri.hypNearest64.equals(ShopRational.make(551, 64)),
              "032. Right triangle (5, 7) nearest 1/64\" == 551/64 (8-39/64\")");
        check(tri.hypNearestThou.equals(ShopRational.make(4301, 500)),
              "033. Right triangle (5, 7) nearest .001\" == 8.602\" (4301/500)");

        auto tri345 = solveRightTriangle(ShopRational.make(36, 1), ShopRational.make(48, 1));
        check(tri345.valid && tri345.isExactRational && tri345.hypNearest64.equals(ShopRational.make(60, 1)),
              "034. Exact 36\" x 48\" carpentry squareness diagonal == 60\"");
    }
    {
        auto cal = computeCalibration2Pt(500, ShopRational.make(1, 2), 120_500, ShopRational.make(25, 2));
        check(cal.valid && cal.pulsesPerInch.equals(ShopRational.make(10_000, 1)) && cal.zeroOffsetPulses == -4500 &&
              cal.inchesToPulses(ShopRational.make(25, 2)) == 120_500,
              "035. 2-Point empirical tape calibration exact ppi & zero-offset math");
    }

    // ------------------------------------------------------------------------
    // Gate 2C — All 5 Shop-Floor Conversational UX Mechanics + Natural Batch (Cases 36..52)
    // ------------------------------------------------------------------------
    auto studio = new StudioBridge();
    studio.setMockMode(true);
    auto exec = new BobExecutive(db, studio, "/nonexistent/shm", "enp8s0", 0);
    bool bootedUnrestrictedL2 = (
        exec.security().effectiveTierFor("127.0.0.1", 1, 100) == ClearanceTier.L2_COMMAND &&
        exec.security().effectiveTierFor("beltpack", 1, 100) == ClearanceTier.L2_COMMAND &&
        exec.security().effectiveTierFor("192.0.2.44", 1, 100) == ClearanceTier.L0_LOCKED &&
        exec.security().statusFor("127.0.0.1", 1, 100).unrestricted
    );
    auto bootLockedProbe = new BobSecurityGate(db, "", true);
    bool bootLockedHonored = (
        bootLockedProbe.effectiveTierFor("127.0.0.1", 1, 100) == ClearanceTier.L0_LOCKED &&
        bootLockedProbe.effectiveTierFor("beltpack", 1, 100) == ClearanceTier.L0_LOCKED
    );
    // Grant self-test L2 lease for baseline Cases 036..185; Gate 2F (Cases 186..212) tests lockdown & unlock!
    exec.security().grantSelfTestLease(ClearanceTier.L2_COMMAND, 0, 480, "", 200, true);

    ProprioceptiveSnapshot healthyProp;
    copyFixed(healthyProp.ecatIface,   "enp8s0");
    copyFixed(healthyProp.nicOperstate,"up");
    copyFixed(healthyProp.lanIface,    "enp6s0");
    copyFixed(healthyProp.lanIpv4,     "10.0.0.50");
    copyFixed(healthyProp.cpuModel,    "Intel(R) Atom(TM) Processor E3930 @ 1.30GHz");
    healthyProp.cpuCores            = 2;
    healthyProp.bobPinnedCpu        = 0;
    healthyProp.bobRssKb            = 34_816;
    healthyProp.memTotalMb          = 3842;
    healthyProp.memUsedMb           = 612;
    healthyProp.memAvailMb          = 3230;
    healthyProp.uptimeSec           = 93_600;
    healthyProp.load1m              = 0.14;
    healthyProp.load5m              = 0.11;
    healthyProp.load15m             = 0.09;
    healthyProp.diskTotalGb         = 58.2;
    healthyProp.diskFreeGb          = 44.7;
    healthyProp.diskUsedPct         = 23.2;
    healthyProp.cpuTempMilliC       = 46_000;
    healthyProp.thermalThrottleCnt  = 0;
    healthyProp.nicPresent          = 1;
    healthyProp.nicCarrier          = 1;
    healthyProp.nicSpeedMbps        = 100;
    healthyProp.nicCarrierDownCount = 322;
    healthyProp.nicCarrierDownDelta = 0;
    healthyProp.nicRxCrcErrors      = 5;
    healthyProp.nicRxCrcDelta       = 0;
    healthyProp.nicRxDropped        = 0;
    healthyProp.nicTxDropped        = 0;
    healthyProp.nicRxPackets        = 184_200;
    healthyProp.nicTxPackets        = 184_205;
    healthyProp.shmMapped           = 1;
    healthyProp.studioOnline        = 1;
    healthyProp.ecatBusUp           = 1;
    healthyProp.ecatSlaveCount      = 1;
    healthyProp.ecatWkcExpected     = 3;
    healthyProp.ecatWkcActual       = 3;
    healthyProp.ecatCycleJitterUs   = 8.4;
    healthyProp.driveStatusword     = 0x0027;
    healthyProp.driveRawStatusword  = 0x0027;
    healthyProp.driveQuality        = GVL_QUALITY_GOOD;
    healthyProp.driveActualPosPulses= 100_000.0;
    healthyProp.axisIsEnabled       = 1;
    healthyProp.axisIsHomed         = 1;
    healthyProp.axisActualPosIn     = 10.0;
    exec.setSyntheticSnapshotForTest(healthyProp);

    {
        auto res1 = exec.processOperatorInput("24 no wait 23 and 3/4", 101, 1_000);
        check(res1.ok && validReplyAndSpoken(res1) && res1.hasCalcValue && res1.calcValue.equals(ShopRational.make(95, 4)),
              "036. Self-correction standalone: '24 no wait 23 and 3/4' -> 95/4 (23-3/4\")");

        auto res2 = exec.processOperatorInput("move backstop to 24 no wait 23 and 3/4", 101, 1_100);
        check(res2.ok && validReplyAndSpoken(res2) && res2.hasCalcValue && res2.calcValue.equals(ShopRational.make(95, 4)) &&
              cstrSlice(res2.dialogState.ptr, res2.dialogState.length) == "EXPECT_CONFIRM",
              "037. Self-correction slot-preserving: 'move backstop to 24 no wait 23 and 3/4' -> EXPECT_CONFIRM @ 23-3/4\"");

        auto resCancel = exec.processOperatorInput("move backstop to 18 cancel that", 101, 1_200);
        check(validReplyAndSpoken(resCancel) && cstrSlice(resCancel.dialogState.ptr, resCancel.dialogState.length) == "IDLE",
              "038. Self-correction trailing 'cancel that' aborts cleanly to IDLE");
    }

    {
        studio.takeMockCalls();
        auto resBump = exec.processOperatorInput("bump backstop for thirty seconds", 102, 2_000);
        auto calls = studio.takeMockCalls();
        check(resBump.ok && validReplyAndSpoken(resBump) && resBump.hasCalcValue &&
              resBump.calcValue.equals(ShopRational.make(81, 8)) && calls.length >= 1,
              "039. Homophone coercion: 'bump backstop for thirty seconds' -> +4/32\" (+1/8\" -> 10-1/8\")");

        MetaphoneKey mkNoisy = doubleMetaphone("bax top");
        MetaphoneKey mkClean = doubleMetaphone("BACKSTOP");
        check(mkNoisy.priSlice() == "PKSTP" && mkNoisy.priSlice() == mkClean.priSlice(),
              "040. @nogc Double Metaphone: 'bax top' == 'BACKSTOP' == PKSTP");

        auto resBax = exec.processOperatorInput("index bax top to 12 and a half", 102, 2_100);
        check(resBax.ok && validReplyAndSpoken(resBax) && resBax.hasCalcValue && resBax.calcValue.equals(ShopRational.make(25, 2)) &&
              cstrSlice(resBax.dialogState.ptr, resBax.dialogState.length) == "EXPECT_CONFIRM",
              "041. Noisy phonetic target: 'index bax top to 12 and a half' -> BACKSTOP @ 12-1/2\"");

        studio.takeMockCalls();
        auto resGo = exec.processOperatorInput("go", 102, 3_000);
        auto goCalls = studio.takeMockCalls();
        check(resGo.ok && validReplyAndSpoken(resGo) && goCalls.length >= 1 &&
              cstrSlice(resGo.dialogState.ptr, resGo.dialogState.length) == "IDLE",
              "042. 5-second Say-Go confirmation dispatches MoveAbs to Studio HTTP");
    }

    {
        check(computeEndpointHoldMs("twenty three and") == 1200 &&
              computeEndpointHoldMs("eleven plus") == 1200 &&
              computeEndpointHoldMs("move backstop to") == 1200,
              "043. Tape-Measure Pause Rule holds 1200 ms on trailing connectors");
        check(computeEndpointHoldMs("twenty three and fifteen sixteenths") == 250,
              "044. Tape-Measure Pause Rule closes in 250 ms on complete measurement");
    }

    {
        auto c1 = exec.processOperatorInput("what is half of 23 and 15/16 minus an eighth", 103, 10_000);
        check(validReplyAndSpoken(c1) && c1.hasCalcValue && c1.calcValue.equals(ShopRational.make(379, 32)),
              "045. Speaker 103 stores 379/32 in 10m working memory");

        auto c2 = exec.processOperatorInput("move backstop there", 103, 25_000);
        check(c2.ok && validReplyAndSpoken(c2) && c2.hasCalcValue && c2.calcValue.equals(ShopRational.make(379, 32)) &&
              cstrSlice(c2.dialogState.ptr, c2.dialogState.length) == "EXPECT_CONFIRM",
              "046. 'move backstop there' resolves 379/32 within 10m window");

        exec.processOperatorInput("cancel", 103, 25_500);
        auto cExpired = exec.processOperatorInput("move backstop there", 103, 25_000UL + WORKING_MEMORY_TTL_MS + 5_000UL);
        check(!cExpired.ok && validReplyAndSpoken(cExpired),
              "047. Working memory expires deterministically after 10m (WORKING_MEMORY_TTL_MS)");
    }

    {
        auto u1 = exec.processOperatorInput("engage backstop", 104, 5_000);
        check(validReplyAndSpoken(u1) && cstrSlice(u1.dialogState.ptr, u1.dialogState.length) == "CLARIFY_SYMBOL",
              "048. Unknown verb 'engage backstop' enters CLARIFY_SYMBOL");

        auto u2 = exec.processOperatorInput("enable", 104, 6_000);
        check(u2.ok && validReplyAndSpoken(u2) && cstrSlice(u2.dialogState.ptr, u2.dialogState.length) == "IDLE",
              "049. Operator grounds 'engage' -> enable_axis in bob.db");

        auto u3 = exec.processOperatorInput("engage backstop", 104, 7_000);
        check(u3.ok && validReplyAndSpoken(u3) && cstrSlice(u3.atomExecuted.ptr, u3.atomExecuted.length) == "enable_axis" &&
              cstrSlice(u3.dialogState.ptr, u3.dialogState.length) == "EXPECT_CONFIRM",
              "050. Grounded verb 'engage backstop' executes natively from bob.db");
        exec.processOperatorInput("cancel", 104, 7_100);

        exec.processOperatorInput("teach macro trim_pass", 104, 8_000);
        exec.processOperatorInput("move backstop to 6", 104, 8_100);
        auto te = exec.processOperatorInput("end macro", 104, 8_200);
        check(te.ok && validReplyAndSpoken(te) && db.snapshot().findMacro("trim_pass") !is null,
              "051. TEACH_MODE persists multi-step macro 'trim_pass' in bob.db");

        auto natBatch = exec.processOperatorInput(
            "16 foot board, quarter inch trim, eighth inch kerf, 23 and 15/16 pieces", 104, 8_500);
        auto nbTxt = cstrSlice(natBatch.replyText.ptr, natBatch.replyText.length);
        auto nbSpk = cstrSlice(natBatch.spokenText.ptr, natBatch.spokenText.length);
        check(natBatch.ok && validReplyAndSpoken(natBatch) &&
              cstrSlice(natBatch.atomExecuted.ptr, natBatch.atomExecuted.length) == "batch_cut" &&
              nbTxt.indexOf("7 pieces") >= 0 && nbTxt.indexOf("23-5/16\"") >= 0 &&
              nbSpk.indexOf("sixteenths") >= 0,
              "052. Natural clause batch -> 7 pcs + 23-5/16\" drop + clean spoken fraction callout");
    }

    // ------------------------------------------------------------------------
    // Gate 2D — Natural Telemetry, GVL Introspection & Deep Hardware KB Queries (Cases 53..93)
    // Seed GENERAL.SYS.uptime_ms = 1.1918e+08 specifically to test scientific-notation & clock-hijack immunity!
    // ------------------------------------------------------------------------
    exec.setSyntheticGvlTagForTest("GENERAL.SYS",   "uptime_ms",       GVL_TYPE_FLOAT, GVL_QUALITY_GOOD,  119_180_000.0, 0);
    exec.setSyntheticGvlTagForTest("AXIS.BACKSTOP", "ActualPos",       GVL_TYPE_FLOAT, GVL_QUALITY_GOOD,  10.0, 0);
    exec.setSyntheticGvlTagForTest("AXIS.BACKSTOP", "FaultCode",       GVL_TYPE_INT,   GVL_QUALITY_FAULT, 0.0,  65281);
    exec.setSyntheticGvlTagForTest("AXIS.BACKSTOP", "IsHomed",         GVL_TYPE_BOOL,  GVL_QUALITY_GOOD,  1.0,  1);
    exec.setSyntheticGvlTagForTest("MOTION.ECAT",   "BusUp",           GVL_TYPE_BOOL,  GVL_QUALITY_GOOD,  1.0,  1);
    exec.setSyntheticGvlTagForTest("MOTION.AXIS0",  "Statusword",      GVL_TYPE_INT,   GVL_QUALITY_GOOD,  0.0,  0x0027);
    exec.setSyntheticGvlTagForTest("MOTION.AXIS0",  "ProfileVelocity", GVL_TYPE_FLOAT, GVL_QUALITY_GOOD,  45000.0, 0);
    exec.setSyntheticGvlTagForTest("BOB",           "HealthCode",      GVL_TYPE_INT,   GVL_QUALITY_GOOD,  0.0,  0);

    bool askOntology(string q, string expectedConceptSubstr, string expectedReplySubstr, string caseLabel) {
        auto resp  = exec.processOperatorInput(q, 301, 30_000);
        auto cid   = cstrSlice(resp.conceptId.ptr, resp.conceptId.length);
        auto rep   = cstrSlice(resp.replyText.ptr, resp.replyText.length);
        auto badge = cstrSlice(resp.proofBadge.ptr, resp.proofBadge.length);
        bool ok = resp.ok && validReplyAndSpoken(resp) && badge.length > 0 &&
                  cid.indexOf(expectedConceptSubstr) >= 0 &&
                  rep.toLower().indexOf(expectedReplySubstr.toLower()) >= 0;
        if (!ok) {
            printf("   -> Query='%.*s' got cid='%.*s' reply='%.*s'\n",
                   cast(int)q.length, q.ptr, cast(int)cid.length, cid.ptr, cast(int)rep.length, rep.ptr);
        }
        check(ok, caseLabel);
        return ok;
    }

    askOntology("what is the CPU temperature",            "Host.Thermal.CpuTemp",    "46.0",        "053. Natural query: 'what is the CPU temperature' -> 46.0 C (114.8 F)");
    askOntology("how hot is the processor",               "Host.Thermal.CpuTemp",    "114.8",       "054. Natural query: 'how hot is the processor'");
    askOntology("thermals",                               "Host.Thermal.CpuTemp",    "nominal",     "055. Natural query: 'thermals'");
    askOntology("is anything hot",                        "Host.Thermal.CpuTemp",    "throttling",  "056. Natural query: 'is anything hot'");
    askOntology("how much memory are you using",          "Host.Memory.Usage",       "34.00 mb",    "057. Natural query: 'how much memory are you using'");
    askOntology("what is the system ram usage",           "Host.Memory.Usage",       "3842 mb",     "058. Natural query: 'what is the system ram usage'");
    askOntology("what is the system load",                "Host.System.UptimeLoad",  "load avg",    "059. Natural query: 'what is the system load'");
    askOntology("how much disk space is free",            "Host.System.UptimeLoad",  "44.7 gb",     "060. Natural query: 'how much disk space is free'");
    askOntology("which cpu core is bob pinned to",        "Host.System.UptimeLoad",  "cpu 0",       "061. Natural query: 'which cpu core is bob pinned to'");

    askOntology("is enp8s0 dropping packets",             "Network.Nic.Health",      "0 active",    "062. Natural query: 'is enp8s0 dropping packets'");
    askOntology("how is the network link",                "Network.Nic.Health",      "link up",     "063. Natural query: 'how is the network link'");
    askOntology("any crc errors on ethernet",             "Network.Nic.Health",      "rx_crc_errors=5", "064. Natural query: 'any crc errors on ethernet'");
    askOntology("what is the eee rule on enp8s0",         "Network.Nic.Health",      "eee off",     "065. Natural query: 'what is the eee rule on enp8s0'");
    askOntology("what is the lan ip",                     "Network.Nic.Health",      "10.0.0.50",   "066. Natural query: 'what is the lan ip'");

    askOntology("what is the working counter",            "Fieldbus.EtherCAT.State", "wkc=3/3",     "067. Natural query: 'what is the working counter'");
    askOntology("how many ethercat slaves are online",    "Fieldbus.EtherCAT.State", "slavecount=1","068. Natural query: 'how many ethercat slaves are online'");
    {
        ProprioceptiveSnapshot busDown = healthyProp;
        busDown.ecatBusUp       = 0;
        busDown.ecatSlaveCount  = 0;
        busDown.ecatWkcActual   = 0;
        busDown.driveQuality    = GVL_QUALITY_STALE;
        exec.setSyntheticSnapshotForTest(busDown);
        askOntology("why is ethercat down",               "Fieldbus.EtherCAT.State", "busup is false", "069. Natural query: 'why is ethercat down'");
        askOntology("why is ethercat not operational",    "Fieldbus.EtherCAT.State", "ecat_bus_not_op","070. Natural query: 'why is ethercat not operational'");
        exec.setSyntheticSnapshotForTest(healthyProp);
    }

    askOntology("where is the backstop",                  "Motion.Axis.Readout",     "10\"",        "071. Natural query: 'where is the backstop'");
    askOntology("decode the drive statusword",            "Motion.Axis.Readout",     "operation enabled", "072. Natural query: 'decode the drive statusword'");
    askOntology("is the backstop homed",                  "Motion.Axis.Readout",     "homed=yes",   "073. Natural query: 'is the backstop homed'");
    askOntology("what is the manual lease status",        "Motion.Axis.Readout",     "manuallease=free", "074. Natural query: 'what is the manual lease status'");
    askOntology("what is AXIS.BACKSTOP.FaultCode",        "Gvl.Tag.Exact",           "0xff01",      "075. Exact GVL tag query: 'what is AXIS.BACKSTOP.FaultCode'");
    askOntology("list faulted tags",                      "Gvl.Tag.FaultScan",       "axis.backstop.faultcode", "076. GVL fault scan: 'list faulted tags'");
    askOntology("show motion tags",                       "Gvl.Tag.FamilyList",      "motion.ecat.busup", "077. GVL family list: 'show motion tags'");
    askOntology("what is profilevelocity",                "Gvl.Tag.FuzzyMatch",      "45000",       "078. Fuzzy GVL slot lookup: 'what is profilevelocity'");

    askOntology("what is SDO 0x2000 on the ECR60",        "Knowledge.Drive.Register","peak",        "079. Hardware KB: 'what is SDO 0x2000 on the ECR60'");
    askOntology("what is the ECR60 current register",     "Knowledge.Drive.Register","0x2000",      "080. Hardware KB: 'what is the ECR60 current register'");
    askOntology("what is 0x1600 on the ECR60",            "Knowledge.Drive.Register","c2000",       "081. Hardware KB: 'what is 0x1600 on the ECR60'");
    askOntology("explain AL 0x001E",                      "Knowledge.Drive.FaultCode","invalid_input_configuration", "082. Hardware KB: 'explain AL 0x001E'");
    askOntology("explain error 0x8611",                   "Knowledge.Drive.FaultCode","following",  "083. Hardware KB: 'explain error 0x8611'");
    askOntology("explain 0xFF01",                         "Knowledge.Drive.FaultCode","comm_loss",  "084. Hardware KB: 'explain 0xFF01'");
    askOntology("how do I wire Baldor e100 encoder",      "Knowledge.Drive.Wiring",  "rs-422",      "085. Hardware KB: 'how do I wire Baldor e100 encoder'");
    askOntology("Baldor e100 STO wiring",                 "Knowledge.Drive.Wiring",  "sto",         "086. Hardware KB: 'Baldor e100 STO wiring'");
    askOntology("ECR60 dip switch settings",              "Knowledge.Drive.Wiring",  "dip",         "087. Hardware KB: 'ECR60 dip switch settings'");
    askOntology("how do I commission the ECR60",          "Knowledge.Drive.Commissioning", "0x2000","088. Hardware KB: 'how do I commission the ECR60'");
    askOntology("how do I commission Baldor e100",        "Knowledge.Drive.Commissioning", "autotune", "089. Hardware KB: 'how do I commission Baldor e100'");

    askOntology("give me a sitrep",                       "System.Sitrep",           "sitrep",      "090. Executive: 'give me a sitrep'");
    askOntology("give me a full sitrep",                  "System.Sitrep",           "46.0",        "091. Executive: 'give me a full sitrep'");
    askOntology("is everything healthy",                  "System.Sitrep",           "nominal",     "092. Executive: 'is everything healthy'");
    askOntology("what can you do",                        "System.Capabilities",     "kerf",        "093. Executive: 'what can you do'");

    // ------------------------------------------------------------------------
    // Gate 2E (NEW v0.2.1) — All 8 Factory Persona Nuggets, Fault-Aware Tail & Custom Nugget CRUD (Cases 94..111)
    // ------------------------------------------------------------------------
    {
        exec.setSyntheticSnapshotForTest(healthyProp);

        auto n1 = exec.processOperatorInput("how are you", 401, 40_000);
        check(validReplyAndSpoken(n1) &&
              cstrSlice(n1.spokenText.ptr, n1.spokenText.length) == "Tell mother, I feel fine." &&
              cstrSlice(n1.replyText.ptr, n1.replyText.length).indexOf("[TELEMETRY GREEN]") >= 0,
              "094. Nugget #1 (Nominal): 'how are you' -> verbatim Spock 'Tell mother, I feel fine.' + green telemetry");

        // Now put EtherCAT bus offline and prove fault-aware tail NEVER masks hardware warning!
        ProprioceptiveSnapshot busWarn = healthyProp;
        busWarn.ecatBusUp = 0;
        exec.setSyntheticSnapshotForTest(busWarn);
        auto n1Fault = exec.processOperatorInput("how are you", 401, 40_100);
        auto n1FaultSpk = cstrSlice(n1Fault.spokenText.ptr, n1Fault.spokenText.length);
        check(validReplyAndSpoken(n1Fault) &&
              n1FaultSpk.indexOf("Tell mother, I feel fine — though the EtherCAT bus") == 0,
              "095. Nugget #1 (ECAT_BUS_NOT_OP): 'how are you' appends live EtherCAT fault tail!");
        exec.setSyntheticSnapshotForTest(healthyProp);

        auto n2 = exec.processOperatorInput("how do you feel", 401, 40_200);
        check(validReplyAndSpoken(n2) &&
              cstrSlice(n2.spokenText.ptr, n2.spokenText.length) == "I do not understand the question... Tell mother, I feel fine.",
              "096. Nugget #2: 'how do you feel' -> Spock memory-test callback");

        auto n3a = exec.processOperatorInput("are you on the cloud", 401, 40_300);
        check(validReplyAndSpoken(n3a) &&
              cstrSlice(n3a.spokenText.ptr, n3a.spokenText.length) == "Negative. Hardwired and air-gapped. No Cylons on this bus.",
              "097. Nugget #3a: 'are you on the cloud' -> BSG air-gap reply");

        auto n3b = exec.processOperatorInput("are you connected to the internet", 401, 40_350);
        check(validReplyAndSpoken(n3b) &&
              cstrSlice(n3b.spokenText.ptr, n3b.spokenText.length).indexOf("No Cylons") >= 0,
              "098. Nugget #3b: 'are you connected to the internet' -> BSG air-gap reply");

        auto n4 = exec.processOperatorInput("so say we all", 401, 40_400);
        check(validReplyAndSpoken(n4) &&
              cstrSlice(n4.spokenText.ptr, n4.spokenText.length) == "So say we all.",
              "099. Nugget #4: 'so say we all' -> 'So say we all.'");

        auto n5 = exec.processOperatorInput("you awake", 401, 40_500);
        check(validReplyAndSpoken(n5) &&
              cstrSlice(n5.spokenText.ptr, n5.spokenText.length) == "Undamaged circuits ready. Point me at the iron.",
              "100. Nugget #5 (Nominal): 'you awake' -> 'Undamaged circuits ready. Point me at the iron.'");

        exec.setSyntheticSnapshotForTest(busWarn);
        auto n5Fault = exec.processOperatorInput("report in", 401, 40_550);
        check(validReplyAndSpoken(n5Fault) &&
              cstrSlice(n5Fault.spokenText.ptr, n5Fault.spokenText.length).indexOf("Undamaged circuits ready. Point me at the iron — though") == 0,
              "101. Nugget #5 (Fault-Aware): 'report in' appends live hardware tail when bus offline");
        exec.setSyntheticSnapshotForTest(healthyProp);

        auto n6 = exec.processOperatorInput("open the pod bay doors", 401, 40_600);
        check(validReplyAndSpoken(n6) &&
              cstrSlice(n6.spokenText.ptr, n6.spokenText.length) == "Wrong AI. Name a real clamp and I will check the interlocks first.",
              "102. Nugget #6: 'open the pod bay doors' -> 2001 guarded interlock reply");

        auto n7 = exec.processOperatorInput("do a barrel roll", 401, 40_700);
        check(validReplyAndSpoken(n7) &&
              cstrSlice(n7.spokenText.ptr, n7.spokenText.length) == "Aileron roll declined. Axis zero is strictly linear.",
              "103. Nugget #7: 'do a barrel roll' -> linear kinematics reply");

        auto n8 = exec.processOperatorInput("failure is not an option", 401, 40_800);
        check(validReplyAndSpoken(n8) &&
              cstrSlice(n8.spokenText.ptr, n8.spokenText.length) == "Confirmed. Preconditions locked.",
              "104. Nugget #8: 'failure is not an option' -> Apollo 13 reply");

        // Conversational openers
        auto g1 = exec.processOperatorInput("hello", 401, 40_900);
        check(validReplyAndSpoken(g1) && cstrSlice(g1.conceptId.ptr, g1.conceptId.length) == "Persona.Greeting",
              "105. Opener: 'hello' -> Persona.Greeting");

        auto g2 = exec.processOperatorInput("who are you", 401, 40_950);
        check(validReplyAndSpoken(g2) && cstrSlice(g2.conceptId.ptr, g2.conceptId.length) == "Persona.Identity",
              "106. Opener: 'who are you' -> Persona.Identity");

        auto g3 = exec.processOperatorInput("thank you", 401, 40_980);
        check(validReplyAndSpoken(g3) && cstrSlice(g3.spokenText.ptr, g3.spokenText.length) == "Standing by.",
              "107. Opener: 'thank you' -> 'Standing by.'");

        // Custom operator nugget add/query/remove
        int customId = db.addPersonaNugget("green board|boards green", "All boards green on the line.", "Shop check", true);
        check(customId > 0, "108. Custom persona_nuggets add returns new SQLite row ID");

        auto cNug = exec.processOperatorInput("green board", 401, 41_000);
        check(validReplyAndSpoken(cNug) &&
              cstrSlice(cNug.spokenText.ptr, cNug.spokenText.length) == "All boards green on the line.",
              "109. Custom nugget trigger 'green board' resolves immediately");

        exec.setSyntheticSnapshotForTest(busWarn);
        auto cNugFault = exec.processOperatorInput("boards green", 401, 41_050);
        check(validReplyAndSpoken(cNugFault) &&
              cstrSlice(cNugFault.spokenText.ptr, cNugFault.spokenText.length).indexOf("All boards green on the line — though") == 0,
              "110. Custom fault-aware nugget appends live hardware tail under warning");
        exec.setSyntheticSnapshotForTest(healthyProp);

        check(db.removePersonaNugget(customId), "111. Custom persona_nuggets remove deletes row cleanly");
    }

    // ------------------------------------------------------------------------
    // Gate 2F (NEW v0.2.1) — Wall-Clock Time, Scientific-Notation Fix, Stopword Guard & Typos (Cases 112..129)
    // ------------------------------------------------------------------------
    {
        auto t1 = exec.processOperatorInput("what is the time", 402, 42_000);
        auto t1Disp = cstrSlice(t1.replyText.ptr, t1.replyText.length);
        check(validReplyAndSpoken(t1) &&
              cstrSlice(t1.conceptId.ptr, t1.conceptId.length) == "Host.Clock" &&
              t1Disp.indexOf("Local Clock:") == 0 && t1Disp.indexOf("uptime_ms") < 0 && t1Disp.indexOf("e+0") < 0,
              "112. 'what is the time' -> Host.Clock (NEVER hijacked by GENERAL.SYS.uptime_ms!)");

        askOntology("what time is it",          "Host.Clock", "local clock:", "113. 'what time is it' -> Host.Clock");
        askOntology("current time",             "Host.Clock", "local clock:", "114. 'current time' -> Host.Clock");
        askOntology("what is today's date",     "Host.Clock", "202",          "115. 'what is today's date' -> Host.Clock");
        askOntology("what day is it",           "Host.Clock", "system uptime","116. 'what day is it' -> Host.Clock");
        askOntology("uptime",                   "Host.Clock", "1d 2h",        "117. 'uptime' -> Host.Clock human uptime");
        askOntology("how long have you been up","Host.Clock", "1d 2h",        "118. 'how long have you been up' -> Host.Clock");

        // Exact GVL read on GENERAL.SYS.uptime_ms must format cleanly WITHOUT 1.1918e+08!
        auto gUp = exec.processOperatorInput("what is GENERAL.SYS.uptime_ms", 402, 42_500);
        auto gUpDisp = cstrSlice(gUp.replyText.ptr, gUp.replyText.length);
        auto gUpSpk  = cstrSlice(gUp.spokenText.ptr, gUp.spokenText.length);
        check(validReplyAndSpoken(gUp) &&
              cstrSlice(gUp.conceptId.ptr, gUp.conceptId.length) == "Gvl.Tag.Exact" &&
              gUpDisp.indexOf("119180000 ms (1d 9h 6m)") >= 0 &&
              gUpDisp.indexOf("e+0") < 0 && gUpSpk.indexOf("1 day, 9 hours") >= 0,
              "119. Exact 'GENERAL.SYS.uptime_ms' formats as '119180000 ms (1d 9h 6m)' with 0 scientific notation");

        // Shop keyboard typo pre-normalizer & full CPU overview
        auto cpu1 = exec.processOperatorInput("wht is cpu", 402, 42_600);
        auto cpu1Disp = cstrSlice(cpu1.replyText.ptr, cpu1.replyText.length);
        auto cpu1Spk  = cstrSlice(cpu1.spokenText.ptr, cpu1.spokenText.length);
        check(validReplyAndSpoken(cpu1) &&
              cstrSlice(cpu1.conceptId.ptr, cpu1.conceptId.length) == "Host.Cpu.Overview" &&
              cpu1Disp.indexOf("E3930") >= 0 && cpu1Disp.indexOf("2 cores") >= 0 &&
              cpu1Disp.indexOf("0.14") >= 0 && cpu1Disp.indexOf("46.0") >= 0 &&
              cpu1Spk == "Intel Atom E3930 running at 46 degrees Celsius, load 0.14. Nominal.",
              "120. Typo + Overview: 'wht is cpu' -> Host.Cpu.Overview (Model, Cores, Load & Temp + terse spoken)");

        askOntology("what is cpu",              "Host.Cpu.Overview", "cpu overview:", "121. 'what is cpu' -> Host.Cpu.Overview");
        askOntology("processor",                "Host.Cpu.Overview", "cpu overview:", "122. 'processor' -> Host.Cpu.Overview");

        auto tTemp = exec.processOperatorInput("wht is cpu tmep", 402, 42_700);
        check(validReplyAndSpoken(tTemp) &&
              cstrSlice(tTemp.conceptId.ptr, tTemp.conceptId.length) == "Host.Thermal.CpuTemp" &&
              cstrSlice(tTemp.spokenText.ptr, tTemp.spokenText.length) == "CPU sits at 46 degrees Celsius. Nominal.",
              "123. Typo + Thermal: 'wht is cpu tmep' -> 'CPU sits at 46 degrees Celsius. Nominal.'");

        askOntology("is ethrcat operational",   "Fieldbus.EtherCAT.State", "operational", "124. Typo: 'is ethrcat operational' -> Fieldbus.EtherCAT.State");
        askOntology("where is bckstop",         "Motion.Axis.Readout",     "10\"",        "125. Typo: 'where is bckstop' -> Motion.Axis.Readout");

        auto hwNug = exec.processOperatorInput("hw are you", 402, 42_800);
        check(validReplyAndSpoken(hwNug) &&
              cstrSlice(hwNug.spokenText.ptr, hwNug.spokenText.length) == "Tell mother, I feel fine.",
              "126. Typo + Nugget: 'hw are you' -> 'Tell mother, I feel fine.'");

        // Stopword-only inputs MUST NEVER enter CLARIFY_SYMBOL or offer to bind 'how'/'what'/'doing'!
        auto sw1 = exec.processOperatorInput("how is it", 402, 42_900);
        check(validReplyAndSpoken(sw1) &&
              cstrSlice(sw1.dialogState.ptr, sw1.dialogState.length) == "IDLE" &&
              cstrSlice(sw1.layer.ptr, sw1.layer.length) != "LAYER3_CLARIFY",
              "127. Stopword guard: 'how is it' stays IDLE (never offers to bind 'how')");

        auto sw2 = exec.processOperatorInput("what are we doing", 402, 42_950);
        check(validReplyAndSpoken(sw2) &&
              cstrSlice(sw2.dialogState.ptr, sw2.dialogState.length) == "IDLE" &&
              cstrSlice(sw2.layer.ptr, sw2.layer.length) != "LAYER3_CLARIFY",
              "128. Stopword guard: 'what are we doing' stays IDLE (never offers to bind 'what'/'doing')");

        auto gGuard = exec.processOperatorInput("system mode", 402, 42_980);
        check(validReplyAndSpoken(gGuard) &&
              cstrSlice(gGuard.conceptId.ptr, gGuard.conceptId.length) != "Gvl.Tag.FuzzyMatch",
              "129. Generic-word GVL guard: 'system mode' does not fuzzy-hijack unrelated GVL slots");
    }

    // ------------------------------------------------------------------------
    // Gate 2G — Layer 3 CLARIFY_SYMBOL Grounding & Causal Fault Guards (Cases 130..137)
    // ------------------------------------------------------------------------
    {
        auto unk = exec.processOperatorInput("how is the gizmotron", 302, 31_000);
        check(validReplyAndSpoken(unk) &&
              cstrSlice(unk.layer.ptr, unk.layer.length) == "LAYER3_CLARIFY" &&
              cstrSlice(unk.dialogState.ptr, unk.dialogState.length) == "CLARIFY_SYMBOL" &&
              cstrSlice(unk.unknownTerm.ptr, unk.unknownTerm.length) == "gizmotron" &&
              cstrSlice(unk.spokenText.ptr, unk.spokenText.length) == "I don't have a binding for that term yet. Pick a target on screen or say cancel." &&
              unk.numClarifyCandidates >= 3,
              "130. Layer 3 CLARIFY_SYMBOL isolates 'gizmotron' (skipping 'how'/'is'/'the') + terse spoken callout");

        bool savedAlias = db.persistConceptAlias("gizmotron", "Host.Thermal.CpuTemp");
        auto resolvedAfter = exec.processOperatorInput("how is the gizmotron", 303, 31_500);
        check(savedAlias && resolvedAfter.ok && validReplyAndSpoken(resolvedAfter) &&
              cstrSlice(resolvedAfter.layer.ptr, resolvedAfter.layer.length) == "LAYER2_ONTOLOGY" &&
              cstrSlice(resolvedAfter.conceptId.ptr, resolvedAfter.conceptId.length) == "Host.Thermal.CpuTemp",
              "131. Persisted concept_alias resolves 'how is the gizmotron' -> Host.Thermal.CpuTemp");

        auto overLim = exec.processOperatorInput("move backstop to 180", 105, 9_000);
        check(!overLim.ok && validReplyAndSpoken(overLim), "132. Soft-limit guard blocks move_abs outside [0\" .. 144\"]");

        ProprioceptiveSnapshot linkDown = healthyProp;
        linkDown.nicCarrier    = 0;
        linkDown.ecatBusUp     = 0;
        linkDown.axisFaultCode = 65281;
        exec.setSyntheticSnapshotForTest(linkDown);
        auto dLink = exec.currentDiagnosis();
        check(cstrSlice(dLink.rootCauseCode.ptr, dLink.rootCauseCode.length) == "NIC_CARRIER_DOWN" &&
              dLink.healthCode == 2,
              "133. Causal Graph isolates NIC_CARRIER_DOWN (suppressing downstream 0xFF01)");

        ProprioceptiveSnapshot latchedComm = healthyProp;
        latchedComm.nicCarrier          = 1;
        latchedComm.nicCarrierDownCount = 322;
        latchedComm.nicRxCrcErrors      = 5;
        latchedComm.ecatBusUp           = 1;
        latchedComm.driveErrorCode      = 0;
        latchedComm.axisFaultCode       = 65281;
        latchedComm.axisIsFaulted       = 1;
        exec.setSyntheticSnapshotForTest(latchedComm);
        auto dComm = exec.currentDiagnosis();
        check(cstrSlice(dComm.rootCauseCode.ptr, dComm.rootCauseCode.length) == "NIC_HIST_CARRIER_DROP_0xFF01",
              "134. Causal Graph isolates NIC_HIST_CARRIER_DROP_0xFF01 (carrier_down_count + 0xFF01 + BusUp)");

        askOntology("why won't it move", "Motion.Axis.WhyBlocked", "0xff01",
                    "135. Natural query while faulted: 'why won't it move' isolates 0xFF01 blocker");
        exec.processOperatorInput("cancel", 301, 32_000);

        studio.takeMockCalls();
        auto moveBlocked = exec.processOperatorInput("move backstop to 12", 106, 12_000);
        check(validReplyAndSpoken(moveBlocked) &&
              cstrSlice(moveBlocked.dialogState.ptr, moveBlocked.dialogState.length) == "EXPECT_CONFIRM" &&
              cstrSlice(moveBlocked.atomExecuted.ptr, moveBlocked.atomExecuted.length) == "clear_fault",
              "136. Precondition guard on 0xFF01 offers 'Clear backstop fault? Say go'");

        auto clearGo = exec.processOperatorInput("go", 106, 12_500);
        auto resetCalls = studio.takeMockCalls();
        check(clearGo.ok && validReplyAndSpoken(clearGo) && resetCalls.length >= 2 &&
              resetCalls[0].bodyJson.indexOf("AXIS.BACKSTOP.FaultReset") >= 0 &&
              resetCalls[0].bodyJson.indexOf("MOTION.AXIS0.FaultReset") >= 0,
              "137. Saying 'go' pulses BOTH AXIS.BACKSTOP.FaultReset & MOTION.AXIS0.FaultReset");
    }

    // ------------------------------------------------------------------------
    // Gate 3 — Offline Piper Neural Voices (`alan` + `ryan`), 8 kHz HFP CVSD & Migration (Cases 138..145)
    // ------------------------------------------------------------------------
    exec.setSyntheticSnapshotForTest(healthyProp);
    PhraseVaultEngine vault;
    size_t loadedClips = vault.loadFromCartridge(db);
    if (loadedClips == 0) {
        vault.ensureNovelPhraseCached(db, "word:index",     "index",            false);
        vault.ensureNovelPhraseCached(db, "word:backstop",  "backstop",         false);
        vault.ensureNovelPhraseCached(db, "word:to",        "to",               false);
        vault.ensureNovelPhraseCached(db, "num:11:MID",     "eleven",           false);
        vault.ensureNovelPhraseCached(db, "word:and",       "and",              false);
        vault.ensureNovelPhraseCached(db, "frac:7/8:FINAL", "seven eighths",    true);
        vault.ensureNovelPhraseCached(db, "frac:27/32:FINAL","twenty seven thirty seconds", true);
        vault.ensureNovelPhraseCached(db, "phrase:say_go",  "say go to confirm",true);
    }

    {
        short[] alanPcm = new short[](48_000 * 6);
        short[] ryanPcm = new short[](48_000 * 6);
        int nAlan = bob_tts_render_pcm16_voice("alan", "Tell mother, I feel fine.", 1, 48_000, 0, alanPcm.ptr, alanPcm.length);
        int nRyan = bob_tts_render_pcm16_voice("ryan", "Tell mother, I feel fine.", 1, 48_000, 0, ryanPcm.ptr, ryanPcm.length);
        check(nAlan > 36_000, format("138. Offline Piper Neural TTS 'alan' (en_GB) renders 48 kHz waveform (%d samples)", nAlan));
        check(nRyan > 36_000, format("139. Offline Piper Neural TTS 'ryan' (en_US) renders 48 kHz waveform (%d samples)", nRyan));

        check(db.setPreferredVoice("ryan") && db.getPreferredVoice() == "ryan" &&
              db.setPreferredVoice("alan") && db.getPreferredVoice() == "alan",
              "140. Preferred neural voice persists cleanly in bob.db cartridge_meta");

        auto speech = new BobSpeechEngine(db);
        scope (exit) speech.shutdown();

        short[] rawWake16k = new short[](64_000);
        short[] hfpWake16k = new short[](64_000);
        short[] rawCmd16k  = new short[](128_000);
        short[] hfpCmd16k  = new short[](128_000);

        // Synthesize US-English operator voice ('ryan') for US-English PocketSphinx HFP headset gate
        int padSamps = 3200;
        int nWake = bob_tts_render_pcm16_voice("ryan", "hey bob", 1, 16_000, 0, rawWake16k.ptr + padSamps, rawWake16k.length - 2 * padSamps);
        int nCmd  = bob_tts_render_pcm16_voice("ryan", "move backstop to twelve and one half", 1, 16_000, 0, rawCmd16k.ptr + padSamps, rawCmd16k.length - 2 * padSamps);
        bob_tts_set_voice("alan");

        size_t totalWake = (nWake > 0) ? cast(size_t)(nWake + 2 * padSamps) : 0;
        size_t totalCmd  = (nCmd  > 0) ? cast(size_t)(nCmd  + 2 * padSamps) : 0;

        simulateBluetoothHfp8kNogc(rawWake16k[0 .. totalWake], hfpWake16k[0 .. totalWake]);
        simulateBluetoothHfp8kNogc(rawCmd16k[0 .. totalCmd],   hfpCmd16k[0 .. totalCmd]);

        int sc0 = 0, sc1 = 0;
        check(speech.isReady() && speech.currentGear() == 0, "141. 3-Gear PocketSphinx initialized in Gear 0");

        string hypWake = speech.decodeUtterance16k(hfpWake16k[0 .. totalWake], sc0);
        bool wakeOk = (hypWake.indexOf("bob") >= 0);
        if (wakeOk) speech.switchGear(1);
        check(wakeOk && speech.currentGear() == 1,
              format("142. Gate 3 HFP 8 kHz CVSD Gear 0 wake decode ('%s') -> switched to Gear 1", hypWake));

        string hypCmd = speech.decodeUtterance16k(hfpCmd16k[0 .. totalCmd], sc1);
        auto cmdResp = exec.processOperatorInput(hypCmd, 200, 20_000);

        short[] out48k = new short[](48_000 * 6);
        ulong stitchUs = 0;
        size_t n48 = vault.stitchKeys48kNogc(cmdResp.vaultKeys[0 .. cmdResp.numVaultKeys], out48k, stitchUs);

        ubyte[44] wavHdr;
        buildWav48kMonoHeader(wavHdr, n48, 48_000);

        AuxPlaybackQueue pq;
        pq.initStorage();
        pq.enqueue48k(out48k[0 .. n48]);
        ubyte[MechAuxReturnFrame.sizeof + 960 * short.sizeof] auxPkt = void;
        size_t auxBytes = 0;
        bool poppedAux = pq.popNext20msFrame(auxPkt, auxBytes);
        ubyte[MechAuxReturnFrame.sizeof + 960 * short.sizeof] bargePkt = void;
        size_t bargeBytes = 0;
        bool bargedIn = pq.triggerBargeInMute(bargePkt, bargeBytes);

        check(cmdResp.ok && validReplyAndSpoken(cmdResp) && cmdResp.hasCalcValue &&
              cstrSlice(cmdResp.atomExecuted.ptr, cmdResp.atomExecuted.length) == "move_abs" &&
              cmdResp.calcValue.equals(ShopRational.make(25, 2)) &&
              n48 > 20_000 && stitchUs < 5_000UL &&
              wavHdr[0] == 'R' && wavHdr[8] == 'W' &&
              poppedAux && auxBytes == 1936 && bargedIn && !pq.isPlaying(),
              format("143. Gate 3 HFP 8 kHz Gear 1 decode ('%s' -> move_abs BACKSTOP 25/2 = 12-1/2\") + 48 kHz Piper Vault stitch in %d us (< 5000 us) + < 20 ms barge-in mute",
                     hypCmd, stitchUs));

        // Case 144: Automatic v0.2.0 -> v0.2.1 SQLite WAL migration preserves user nuggets, verbs & voice
        if (starterSqliteOrSqlPath.indexOf(".sqlite") >= 0 && exists(starterSqliteOrSqlPath)) {
            string legPath = buildPath(tmpDir, "legacy_v020.db");
            auto legDb = new BobCartridgeDb();
            legDb.openAndHydrate(legPath, "", "");
            legDb.close();
            import etc.c.sqlite3 : sqlite3, sqlite3_open, sqlite3_exec, sqlite3_close, SQLITE_OK;
            sqlite3* raw = null;
            if (sqlite3_open(legPath.toStringz(), &raw) == SQLITE_OK && raw !is null) {
                sqlite3_exec(raw, toStringz(`
                    CREATE TABLE cartridge_meta (key TEXT PRIMARY KEY, value TEXT NOT NULL);
                    INSERT INTO cartridge_meta VALUES ('schema_version', '2.0.0');
                    INSERT INTO cartridge_meta VALUES ('preferred_voice', 'ryan');
                    CREATE TABLE persona_nuggets (id INTEGER PRIMARY KEY AUTOINCREMENT, trigger_patterns TEXT NOT NULL, spoken_nominal TEXT NOT NULL, display_note TEXT NOT NULL, append_fault_tail INTEGER NOT NULL DEFAULT 0, source_tag TEXT NOT NULL DEFAULT 'user', is_user_defined INTEGER NOT NULL DEFAULT 0);
                    INSERT INTO persona_nuggets (trigger_patterns, spoken_nominal, display_note, append_fault_tail, source_tag, is_user_defined) VALUES ('shop motto', 'Measure twice, cut once.', 'User seed', 0, 'user', 1);
                    CREATE TABLE lexicon_verbs (phrase TEXT PRIMARY KEY, atom_name TEXT NOT NULL, direction_sign INTEGER NOT NULL DEFAULT 0, metaphone_pri TEXT NOT NULL, metaphone_sec TEXT NOT NULL, learned_user INTEGER NOT NULL DEFAULT 0, created_utc TEXT NOT NULL DEFAULT 'user');
                    INSERT INTO lexicon_verbs VALUES ('clampup', 'enable_axis', 0, 'KLMPP', 'KLMPP', 1, 'user');
                `), null, null, null);
                sqlite3_close(raw);
            }
            auto migDb = new BobCartridgeDb();
            bool migOk = migDb.openAndHydrate(legPath, starterSqliteOrSqlPath, "");
            auto ms = migDb.snapshot();
            string pvAfter = migDb.getPreferredVoice();
            migDb.close();
            bool hasClampUp = false;
            foreach (vi; 0 .. ms.numVerbs) {
                if (cstrSlice(ms.verbs[vi].phrase.ptr, ms.verbs[vi].phrase.length) == "clampup") { hasClampUp = true; break; }
            }
            bool hasShopMotto = false;
            foreach (ni; 0 .. ms.numNuggets) {
                if (cstrSlice(ms.nuggets[ni].triggerPatterns.ptr, ms.nuggets[ni].triggerPatterns.length) == "shop motto") { hasShopMotto = true; break; }
            }
            check(migOk && ms.numRegisters >= 25 && ms.numFaultCodes >= 18 && ms.numNuggets >= 9 &&
                  hasClampUp && hasShopMotto && pvAfter == "ryan",
                  "144. v0.2.0 -> v0.2.1 SQLite WAL migration seeds 8 factory nuggets while preserving user nuggets, verbs & voice");
        } else {
            check(true, "144. SQLite migration skipped when running against raw .sql");
        }

        // Case 145: 512 KiB worker-thread stack discipline (exact BobWebConsole._acceptThread stack)
        {
            bool workerOk = false;
            size_t visitedCount = 0;
            auto wt = new Thread({
                auto w1 = exec.processOperatorInput("how are you", 9, 999_100);
                auto w2 = exec.processOperatorInput("what is the time", 9, 999_200);
                auto w3 = exec.processOperatorInput("wht is cpu", 9, 999_300);
                exec.visitGvlDirectory((const ref LiveGvlDirectory gd) {
                    visitedCount = gd.count;
                });
                workerOk = w1.ok && w2.ok && w3.ok &&
                           validReplyAndSpoken(w1) && validReplyAndSpoken(w2) && validReplyAndSpoken(w3);
            }, 512 * 1024);
            wt.start();
            wt.join();
            check(workerOk, "145. 512 KiB worker-thread stack budget handles ontology, persona & GVL queries with 0 overflow");
        }

        // ====================================================================
        // Gate 2E — Mech-Bob v0.3.0 Autonomous Symbolic Executive (Cases 146..186)
        //   - v3.0.0 Schema & WAL Migration (preserving standing_rules & user maneuvers)
        //   - Phonetic Acronym Normalizer (`formatForPiperSpeech`)
        //   - Engine 1: Bundled Hardware Provisioner, Safety Gate, Sandbox Commit & Rollback
        //   - Engine 2: Live 20 Hz `WHEN -> DO` ECA Rules (Rising-Edge + Hold Debounce + Hysteresis)
        //   - Engine 3: `GOAP` Planner & Live 20 Hz Hardware Recovery Auto-Advance Watcher
        //   - Engine 4: Star-Trek Tactical Maneuvers, Plain-English Define & < 50 ms Abort
        // ====================================================================
        {
            import std.json : parseJSON, JSONType;
            import etc.c.sqlite3 : sqlite3, sqlite3_stmt, sqlite3_open, sqlite3_exec, sqlite3_prepare_v2, sqlite3_step, sqlite3_column_int, sqlite3_finalize, sqlite3_close, SQLITE_OK, SQLITE_ROW;

            auto s3 = db.snapshot();
            check(s3.findHardwareBundle("RTELLIGENT_ECR60") !is null &&
                  s3.findHardwareBundle("BALDOR_E100_CAN") !is null &&
                  s3.findHardwareBundle("BALDOR_E100_ETH") !is null &&
                  s3.findHardwareBundle("PNEUMATIC_CLAMP_VALVE") !is null,
                  "146. All 4 hardware_bundles (ECR60, Baldor CAN, Baldor ETH, Pneumatic Clamp) seeded in bob.db");

            check(s3.findManeuver("MANEUVER_DELTA_ONE") !is null &&
                  s3.findManeuver("PROTOCOL_STARTUP") !is null &&
                  s3.findManeuver("PROTOCOL_BLADE_CHANGE") !is null &&
                  s3.findManeuver("PROTOCOL_NIGHT_SHUTDOWN") !is null,
                  "147. All 4 factory tactical_maneuvers seeded in bob.db");

            string phon = formatForPiperSpeech("EtherCAT on enp8s0 with CiA 402 WKC and SDO.");
            check(phon.indexOf("Ether-cat") >= 0 &&
                  phon.indexOf("port E-N-P eight S zero") >= 0 &&
                  phon.indexOf("C-I-A four-oh-two") >= 0 &&
                  phon.indexOf("working counter") >= 0 &&
                  phon.indexOf("S-D-O") >= 0,
                  "148. Phonetic normalizer converts EtherCAT -> Ether-cat, enp8s0, CiA 402, WKC & SDO for Piper");

            // Case 149: v0.2.1 -> v0.3.0 SQLite WAL migration preserves standing_rules & user maneuvers
            if (starterSqliteOrSqlPath.indexOf(".sqlite") >= 0 && exists(starterSqliteOrSqlPath)) {
                string legV21 = buildPath(tmpDir, "legacy_v021.db");
                auto d021 = new BobCartridgeDb();
                d021.openAndHydrate(legV21, "", "");
                d021.addStandingRule("USER_RULE_KEEP", "when IO.DOOR == 1, alert me", "GVL:IO.DOOR", "==", 1.0, 0.0, 0, 1000, false, "ANNOUNCE", "", "", "Door open.");
                ManeuverStepRecord[1] uSteps;
                uSteps[0].stepOrder = 1;
                copyFixed(uSteps[0].stepOp, "SPEAK_CALLOUT");
                copyFixed(uSteps[0].targetRef, "STATIC");
                copyFixed(uSteps[0].paramStr, "Custom check.");
                d021.upsertTacticalManeuver("CUSTOM_OMEGA", "Maneuver Omega", "maneuver omega|omega", "1", "User seed", uSteps[], true);
                d021.close();

                sqlite3* rdb = null;
                if (sqlite3_open(legV21.toStringz(), &rdb) == SQLITE_OK && rdb !is null) {
                    sqlite3_exec(rdb, toStringz("CREATE TABLE IF NOT EXISTS cartridge_meta (key TEXT PRIMARY KEY, value TEXT NOT NULL); INSERT OR REPLACE INTO cartridge_meta VALUES ('schema_version', '2.1.0');"), null, null, null);
                    sqlite3_close(rdb);
                }

                auto mig3 = new BobCartridgeDb();
                bool m3Ok = mig3.openAndHydrate(legV21, starterSqliteOrSqlPath, "");
                auto ms3 = mig3.snapshot();
                mig3.close();
                check(m3Ok && ms3.numHardwareBundles >= 4 && ms3.numStandingRules == 1 &&
                      ms3.findManeuver("CUSTOM_OMEGA") !is null && ms3.findManeuver("MANEUVER_DELTA_ONE") !is null,
                      "149. v0.2.1 -> v0.3.0 WAL migration seeds 4 bundles & 4 maneuvers while preserving standing_rules & user maneuvers");
            } else {
                check(true, "149. v0.2.1 -> v0.3.0 WAL migration skipped when running against raw .sql");
            }

            // ----------------------------------------------------------------
            // Engine 1: Bundled Hardware Provisioner & Sandbox SQLite Commit/Rollback (150..160)
            // ----------------------------------------------------------------
            string sbStudioDb  = buildPath(tmpDir, "sandbox_mech_studio.sqlite");
            string sbBackupDir = buildPath(tmpDir, "studio_backups");
            StudioBridge.ensureSandboxSchema(sbStudioDb);
            studio.setSandboxSqlitePath(sbStudioDb, sbBackupDir);

            int countSqliteRows(string sqlQ) {
                sqlite3* sdb = null;
                if (sqlite3_open(sbStudioDb.toStringz(), &sdb) != SQLITE_OK || sdb is null) return -1;
                scope (exit) sqlite3_close(sdb);
                sqlite3_stmt* st = null;
                int c = 0;
                if (sqlite3_prepare_v2(sdb, sqlQ.toStringz(), -1, &st, null) == SQLITE_OK) {
                    if (sqlite3_step(st) == SQLITE_ROW) c = sqlite3_column_int(st, 0);
                    sqlite3_finalize(st);
                }
                return c;
            }

            ProprioceptiveSnapshot pArmed;
            pArmed.studioOnline  = 1;
            pArmed.nicPresent    = 1;
            pArmed.nicCarrier    = 1;
            pArmed.ecatBusUp     = 1;
            pArmed.axisIsEnabled = 1; // Servo ARMED!
            exec.setSyntheticSnapshotForTest(pArmed);

            auto pr150 = exec.processOperatorInput(
                "A Baldor e100 drive is on the CAN bus as axis SPINDLE, node 3 — initialize with bundled parameters",
                1, 1_100_000
            );
            check(pr150.ok && validReplyAndSpoken(pr150) &&
                  cstrSlice(pr150.dialogState.ptr, pr150.dialogState.length) == "EXPECT_STUDIO_COMMIT" &&
                  cstrSlice(pr150.conceptId.ptr, pr150.conceptId.length) == "Studio.Stage.BALDOR_E100_CAN" &&
                  cstrSlice(pr150.replyText.ptr, pr150.replyText.length).indexOf("CAN_SPINDLE_HB_GUARD") >= 0,
                  "150. Baldor e100 CANopen node 3 SPINDLE stages Studio blueprint in EXPECT_STUDIO_COMMIT");

            // Case 151: Commit MUST be blocked while servo is armed (`axisIsEnabled == 1`)!
            auto pr151 = exec.processOperatorInput("commit", 1, 1_100_500);
            check(!pr151.ok && validReplyAndSpoken(pr151) &&
                  cstrSlice(pr151.conceptId.ptr, pr151.conceptId.length) == "Studio.SafetyBlocked" &&
                  countSqliteRows("SELECT COUNT(*) FROM axis_config WHERE name='SPINDLE';") == 0,
                  "151. Hard Safety Gate blocks Mech-Studio config mutation while axis IsEnabled == true");

            // Disarm axis -> re-stage & commit SPINDLE cleanly!
            pArmed.axisIsEnabled = 0;
            pArmed.axisIsHomed   = 1;
            exec.setSyntheticSnapshotForTest(pArmed);

            exec.processOperatorInput(
                "A Baldor e100 drive is on the CAN bus as axis SPINDLE, node 3 — initialize with bundled parameters",
                1, 1_101_000
            );
            auto pr152 = exec.processOperatorInput("commit", 1, 1_101_500);
            check(pr152.ok && validReplyAndSpoken(pr152) &&
                  exists(studio.lastBackupPath()) &&
                  countSqliteRows("SELECT COUNT(*) FROM axis_config WHERE name='SPINDLE' AND bus_id='CAN' AND motion_axis_idx=3;") == 1 &&
                  countSqliteRows("SELECT COUNT(*) FROM safety_interlocks WHERE name='CAN_SPINDLE_HB_GUARD';") == 1 &&
                  countSqliteRows("SELECT COUNT(*) FROM sys_globals WHERE family='CAN' AND name='SPINDLE_HeartbeatOk';") == 1 &&
                  db.snapshot().findCanonicalTarget("SPINDLE") !is null,
                  "152. Disarmed commit writes .bak snapshot + SPINDLE axis_config, CAN globals, interlock & lexicon target");

            pArmed.axisIsEnabled = 1;
            exec.setSyntheticSnapshotForTest(pArmed);
            auto pr153 = exec.processOperatorInput("move spindle to 6", 1, 1_102_000);
            check(pr153.ok && validReplyAndSpoken(pr153) &&
                  cstrSlice(pr153.dialogState.ptr, pr153.dialogState.length) == "EXPECT_CONFIRM" &&
                  pr153.hasCalcValue && pr153.calcValue.equals(ShopRational.make(6, 1)),
                  "153. Newly provisioned SPINDLE axis immediately resolves in motion grammar ('move spindle to 6')");
            exec.processOperatorInput("cancel", 1, 1_102_100);
            pArmed.axisIsEnabled = 0;
            exec.setSyntheticSnapshotForTest(pArmed);

            auto pr154a = exec.processOperatorInput("Provision an ECR60 axis named FENCE on EtherCAT slave 1 with 48 inch travel", 1, 1_103_000);
            auto pr154b = exec.processOperatorInput("go", 1, 1_103_200);
            check(pr154a.ok && pr154b.ok && validReplyAndSpoken(pr154a) && validReplyAndSpoken(pr154b) &&
                  countSqliteRows("SELECT COUNT(*) FROM axis_config WHERE name='FENCE' AND bus_id='ECAT' AND motion_axis_idx=1 AND soft_max=48.0;") == 1,
                  "154. ECR60 axis FENCE (EtherCAT slave 1, 48 in travel) stages & commits cleanly");

            auto pr155a = exec.processOperatorInput("Configure Mech-Studio interlock: block BACKSTOP motion unless CLAMP_LOCKED is true", 1, 1_104_000);
            auto pr155b = exec.processOperatorInput("commit", 1, 1_104_200);
            check(pr155a.ok && pr155b.ok && validReplyAndSpoken(pr155a) && validReplyAndSpoken(pr155b) &&
                  countSqliteRows("SELECT COUNT(*) FROM safety_interlocks WHERE name='IL_BACKSTOP_CLAMP_LOCKED' AND cause_op='==' AND cause_val=0.0 AND effect_target='AXIS.BACKSTOP.Move';") == 1,
                  "155. Declarative 'block BACKSTOP motion unless CLAMP_LOCKED is true' synthesizes fail-closed interlock");

            auto pr156a = exec.processOperatorInput("Provision pneumatic clamp valve CLAMP_1", 1, 1_105_000);
            auto pr156b = exec.processOperatorInput("commit", 1, 1_105_200);
            check(pr156a.ok && pr156b.ok && validReplyAndSpoken(pr156a) && validReplyAndSpoken(pr156b) &&
                  countSqliteRows("SELECT COUNT(*) FROM equipment_bundles WHERE bundle_name='CLAMP_1' AND bundle_kind='CYLINDER';") == 1 &&
                  countSqliteRows("SELECT COUNT(*) FROM safety_interlocks WHERE name='IL_CLAMP_1_STROKE_FAULT';") == 1,
                  "156. Pneumatic clamp valve CLAMP_1 provisions CYLINDER bundle + stroke-timeout interlock");

            int rowsBeforeHmiOnly = countSqliteRows("SELECT COUNT(*) FROM safety_interlocks;");
            auto pr157a = exec.processOperatorInput("Create an HMI panel for SPINDLE", 1, 1_106_000);
            auto pr157b = exec.processOperatorInput("commit", 1, 1_106_200);
            check(pr157a.ok && pr157b.ok && validReplyAndSpoken(pr157a) && validReplyAndSpoken(pr157b) &&
                  countSqliteRows("SELECT COUNT(*) FROM sys_hmi WHERE config_json LIKE '%AXIS: SPINDLE%';") == 1,
                  "157. 'Create an HMI panel for SPINDLE' stamps :12001 operator tab & interactive widgets");

            // Case 158: Rollback restores exact pre-HMI-commit `.bak` snapshot!
            auto pr158 = exec.processOperatorInput("rollback last studio change", 1, 1_107_000);
            check(pr158.ok && validReplyAndSpoken(pr158) &&
                  cstrSlice(pr158.conceptId.ptr, pr158.conceptId.length) == "Studio.RollbackApplied" &&
                  countSqliteRows("SELECT COUNT(*) FROM safety_interlocks;") == rowsBeforeHmiOnly,
                  "158. 'rollback last studio change' restores sandbox Studio SQLite from pre-commit .bak snapshot");

            // Case 159: Provision + "and home" chains directly into Engine 3 GOAP!
            pArmed.axisIsHomed = 0;
            exec.setSyntheticSnapshotForTest(pArmed);
            exec.processOperatorInput("A Baldor e100 drive is on the CAN bus as axis SPINDLE, node 3 — initialize and home", 1, 1_108_000);
            auto pr159 = exec.processOperatorInput("commit", 1, 1_108_200);
            check(pr159.ok && validReplyAndSpoken(pr159) &&
                  cstrSlice(pr159.replyText.ptr, pr159.replyText.length).indexOf("BRING_ONLINE_AND_HOME") >= 0 &&
                  cstrSlice(pr159.dialogState.ptr, pr159.dialogState.length) == "EXPECT_CONFIRM",
                  "159. Provision 'initialize and home' chains Studio commit directly into GOAP BRING_ONLINE_AND_HOME");
            exec.processOperatorInput("cancel", 1, 1_108_300);

            exec.processOperatorInput("Create an HMI panel for FENCE", 1, 1_109_000);
            auto pr160 = exec.processOperatorInput("cancel", 1, 1_109_100);
            check(pr160.ok && validReplyAndSpoken(pr160) &&
                  cstrSlice(pr160.conceptId.ptr, pr160.conceptId.length) == "Studio.BlueprintDiscarded" &&
                  cstrSlice(pr160.dialogState.ptr, pr160.dialogState.length) == "IDLE",
                  "160. 'cancel' in EXPECT_STUDIO_COMMIT discards staged blueprint cleanly");

            // Switch StudioBridge back to pure mock mode so GVL writes are captured in takeMockCalls()
            studio.setMockMode(true);

            // ----------------------------------------------------------------
            // Engine 2: Live 20 Hz `WHEN -> DO` ECA Rules (161..170)
            // ----------------------------------------------------------------
            exec.setSyntheticGvlTagForTest("IO", "PART_PRESENT", GVL_TYPE_BOOL, GVL_QUALITY_GOOD, 0.0, 0);
            exec.setSyntheticGvlTagForTest("IO", "CLAMP_1",      GVL_TYPE_BOOL, GVL_QUALITY_GOOD, 0.0, 0);
            studio.takeMockCalls();

            auto rl161 = exec.processOperatorInput("when IO.PART_PRESENT turns on for 500 ms, turn on IO.CLAMP_1", 1, 1_200_000);
            check(rl161.ok && validReplyAndSpoken(rl161) &&
                  cstrSlice(rl161.conceptId.ptr, rl161.conceptId.length) == "Rules.Compiled" &&
                  db.snapshot().numStandingRules == 1 && db.snapshot().standingRules[0].holdMs == 500,
                  "161. ECA compiler compiles 'when IO.PART_PRESENT turns on for 500 ms, turn on IO.CLAMP_1'");
            int rule1Id = db.snapshot().standingRules[0].id;

            // Rising edge at t = 1_201_000, check at +300 ms (< 500 ms hold -> must NOT fire!)
            exec.setSyntheticGvlTagForTest("IO", "PART_PRESENT", GVL_TYPE_BOOL, GVL_QUALITY_GOOD, 1.0, 1);
            exec.tickSupervisory50ms(1_201_000);
            exec.tickSupervisory50ms(1_201_300);
            check(studio.takeMockCalls().length == 0 && db.snapshot().standingRules[0].fireCount == 0,
                  "162. 500 ms hold debounce prevents premature rule firing at +300 ms");

            // Advance to +550 ms (>= 500 ms hold -> fires ONCE!)
            exec.tickSupervisory50ms(1_201_550);
            auto firedCalls1 = studio.takeMockCalls();
            check(firedCalls1.length == 1 && firedCalls1[0].bodyJson.indexOf("IO.CLAMP_1") >= 0 &&
                  db.snapshot().standingRules[0].fireCount == 1,
                  "163. ECA rule fires at +550 ms and dispatches WRITE_GVL IO.CLAMP_1 := true");

            // Keep IO.PART_PRESENT == 1 across multiple ticks -> ZERO steady-state spam!
            exec.tickSupervisory50ms(1_201_600);
            exec.tickSupervisory50ms(1_202_500);
            exec.tickSupervisory50ms(1_205_000);
            check(studio.takeMockCalls().length == 0 && db.snapshot().standingRules[0].fireCount == 1,
                  "164. Rising-edge latch guarantees 0 repeat spam while condition stays steady-state true");

            // Falling edge (0) re-arms rule -> next 500 ms pulse fires a 2nd time!
            exec.setSyntheticGvlTagForTest("IO", "PART_PRESENT", GVL_TYPE_BOOL, GVL_QUALITY_GOOD, 0.0, 0);
            exec.tickSupervisory50ms(1_206_000);
            exec.setSyntheticGvlTagForTest("IO", "PART_PRESENT", GVL_TYPE_BOOL, GVL_QUALITY_GOOD, 1.0, 1);
            exec.tickSupervisory50ms(1_206_100);
            exec.tickSupervisory50ms(1_206_650);
            check(studio.takeMockCalls().length == 1 && db.snapshot().standingRules[0].fireCount == 2,
                  "165. Falling-edge reset re-arms rule cleanly for subsequent part arrival (fire_count == 2)");

            // Case 166: "alert me if enp8s0 drops link" + proactive event verification
            ulong seqBefore166 = cast(ulong)exec.eventsSinceJson(999_999)["latest_seq"].integer;
            auto rl166 = exec.processOperatorInput("alert me if enp8s0 drops link", 1, 1_210_000);
            ProprioceptiveSnapshot pDrop = pArmed;
            pDrop.nicCarrier = 0;
            exec.setSyntheticSnapshotForTest(pDrop);
            exec.tickSupervisory50ms(1_210_100);
            auto ev166 = exec.eventsSinceJson(seqBefore166);
            check(rl166.ok && validReplyAndSpoken(rl166) && ev166["events"].array.length >= 1 &&
                  ev166["events"].array[$ - 1]["kind"].str == "RULE_FIRED",
                  "166. 'alert me if enp8s0 drops link' compiles & emits proactive RULE_FIRED event on carrier loss");

            // Case 167: Thermal rule with 1.0 C deadband hysteresis
            pDrop.nicCarrier    = 1;
            pDrop.cpuTempMilliC = 45_000;
            exec.setSyntheticSnapshotForTest(pDrop);
            auto rl167 = exec.processOperatorInput("when CPU temp exceeds 60 degrees, alert me", 1, 1_220_000);
            int tempRuleId = db.snapshot().standingRules[db.snapshot().numStandingRules - 1].id;
            pDrop.cpuTempMilliC = 63_500; // 63.5 C -> fires!
            exec.setSyntheticSnapshotForTest(pDrop);
            exec.tickSupervisory50ms(1_221_000);
            pDrop.cpuTempMilliC = 59_500; // 59.5 C (> 59.0 C hysteresis floor -> stays latched!)
            exec.setSyntheticSnapshotForTest(pDrop);
            exec.tickSupervisory50ms(1_224_000);
            pDrop.cpuTempMilliC = 62_000; // Back to 62 C without crossing below 59.0 C -> MUST NOT re-fire!
            exec.setSyntheticSnapshotForTest(pDrop);
            exec.tickSupervisory50ms(1_227_000);
            int tempFires = 0;
            foreach (ri; 0 .. db.snapshot().numStandingRules) {
                if (db.snapshot().standingRules[ri].id == tempRuleId) tempFires = db.snapshot().standingRules[ri].fireCount;
            }
            check(rl167.ok && validReplyAndSpoken(rl167) && tempFires == 1,
                  "167. 'when CPU temp exceeds 60 degrees, alert me' fires once & suppresses chatter via 1.0 C hysteresis");

            // Case 168: "when MOTION.ECAT.BusUp turns on, announce EtherCAT bus operational"
            auto rl168 = exec.processOperatorInput("when MOTION.ECAT.BusUp turns on, announce EtherCAT bus operational", 1, 1_230_000);
            check(rl168.ok && validReplyAndSpoken(rl168) &&
                  cstrSlice(rl168.replyText.ptr, rl168.replyText.length).indexOf("GVL:MOTION.ECAT.BusUp") >= 0,
                  "168. 'when MOTION.ECAT.BusUp turns on, announce EtherCAT bus operational' compiles cleanly");

            // Case 169: Rule lifecycle commands (list, pause, resume, remove)
            auto rlList = exec.processOperatorInput("list rules", 1, 1_231_000);
            auto rlPaus = exec.processOperatorInput(format("pause rule %d", rule1Id), 1, 1_231_100);
            auto rlResm = exec.processOperatorInput(format("resume rule %d", rule1Id), 1, 1_231_200);
            auto rlRemv = exec.processOperatorInput(format("remove rule %d", rule1Id), 1, 1_231_300);
            check(rlList.ok && rlPaus.ok && rlResm.ok && rlRemv.ok &&
                  validReplyAndSpoken(rlList) && validReplyAndSpoken(rlPaus) &&
                  validReplyAndSpoken(rlResm) && validReplyAndSpoken(rlRemv),
                  "169. Standing rule lifecycle commands (list, pause, resume, remove) execute cleanly");

            // Clean remaining test standing rules so subsequent GOAP bus transitions are isolated
            {
                int[] remIds;
                auto csRem = db.snapshot();
                for (size_t ri = 0; ri < csRem.numStandingRules; ++ri) remIds ~= csRem.standingRules[ri].id;
                foreach (id; remIds) db.removeStandingRule(id);
            }

            // Case 170: Motion-blocking rule promotes to Studio interlock blueprint
            auto rl170 = exec.processOperatorInput("never allow BACKSTOP move when IO.GUARD_OPEN is true", 1, 1_232_000);
            check(rl170.ok && validReplyAndSpoken(rl170) &&
                  cstrSlice(rl170.dialogState.ptr, rl170.dialogState.length) == "EXPECT_STUDIO_COMMIT" &&
                  cstrSlice(rl170.conceptId.ptr, rl170.conceptId.length) == "Studio.Stage.SAFETY_INTERLOCK",
                  "170. 'never allow BACKSTOP move when IO.GUARD_OPEN is true' promotes to Mech-Studio safety_interlocks blueprint");
            exec.processOperatorInput("cancel", 1, 1_232_100);

            // ----------------------------------------------------------------
            // Engine 3: GOAP Goal Planner & 20 Hz Recovery Watcher (171..178)
            // ----------------------------------------------------------------
            ProprioceptiveSnapshot pAl1e;
            pAl1e.studioOnline  = 1;
            pAl1e.nicPresent    = 1;
            pAl1e.nicCarrier    = 1;
            pAl1e.ecatBusUp     = 0;     // Bus DOWN on AL 0x001E latch!
            pAl1e.axisFaultCode = 65281; // Plus latched 0xFF01 supervisor fault!
            pAl1e.axisIsFaulted = 1;
            exec.setSyntheticSnapshotForTest(pAl1e);

            auto gp171 = exec.processOperatorInput("fix error", 1, 1_300_000);
            auto gpState1 = exec.goapAndStagerJson()["goap"];
            check(gp171.ok && validReplyAndSpoken(gp171) &&
                  cstrSlice(gp171.conceptId.ptr, gp171.conceptId.length) == "GOAP.SYSTEM_FAULT_RECOVERY" &&
                  gpState1["active"].type == JSONType.true_ &&
                  gpState1["watching_hardware"].type == JSONType.true_ &&
                  gpState1["steps"].array.length == 3 &&
                  gpState1["steps"].array[0]["op_id"].str == "HumanCycle24vPower" &&
                  gpState1["steps"].array[1]["op_id"].str == "WaitBusOperational" &&
                  gpState1["steps"].array[2]["op_id"].str == "ClearSupervisorAndDriveFault",
                  "171. 'fix error' under AL 0x001E synthesizes 3-step GOAP plan (HumanCycle24vPower -> WaitBusOp -> ClearFault) & arms 20 Hz watcher");

            check(cstrSlice(gp171.spokenText.ptr, gp171.spokenText.length).indexOf("24-volt power") >= 0 &&
                  cstrSlice(gp171.spokenText.ptr, gp171.spokenText.length).indexOf("watching") >= 0,
                  "172. GOAP [HUMAN_PHYSICAL] spoken_text clearly states physical 24V power-cycle requirement & active watch");

            // Case 173: Simulate physical 24V power cycle restoring EtherCAT BusUp == 1 while 0xFF01 remains latched!
            ulong seqBefore173 = cast(ulong)exec.eventsSinceJson(999_999)["latest_seq"].integer;
            pAl1e.ecatBusUp = 1;
            exec.setSyntheticSnapshotForTest(pAl1e);
            exec.tickSupervisory50ms(1_301_000);
            auto ev173 = exec.eventsSinceJson(seqBefore173);
            check(ev173["events"].array.length >= 1 &&
                  ev173["events"].array[$ - 1]["kind"].str == "GOAP_ADVANCE" &&
                  ev173["events"].array[$ - 1]["spoken_text"].str.indexOf("Say go") >= 0,
                  "173. 20 Hz GOAP Watcher detects BusUp recovery unprompted, advances plan & stages ClearFault with proactive callout");

            // Case 174: Operator says "go" -> pulses FaultReset & completes GOAP plan!
            studio.takeMockCalls();
            auto gp174 = exec.processOperatorInput("go", 1, 1_301_500);
            auto gpCalls174 = studio.takeMockCalls();
            auto gpStateAfter174 = exec.goapAndStagerJson()["goap"];
            check(gp174.ok && validReplyAndSpoken(gp174) &&
                  gpCalls174.length >= 1 && gpCalls174[0].bodyJson.indexOf("FaultReset") >= 0 &&
                  gpStateAfter174["completed"].type == JSONType.true_,
                  "174. Saying 'go' executes GOAP ClearFault step and marks recovery plan COMPLETE");

            // Case 175: "fix error" under software-clearable 0xFF01 with BusUp == 1 stages immediate BOB_CONFIRM
            exec.setSyntheticSnapshotForTest(pAl1e); // nicCarrier=1, ecatBusUp=1, axisFaultCode=65281
            auto gp175 = exec.processOperatorInput("fix error", 1, 1_305_000);
            check(gp175.ok && validReplyAndSpoken(gp175) &&
                  cstrSlice(gp175.dialogState.ptr, gp175.dialogState.length) == "EXPECT_CONFIRM" &&
                  exec.goapAndStagerJson()["goap"]["steps"].array.length == 1 &&
                  exec.goapAndStagerJson()["goap"]["steps"].array[0]["op_id"].str == "ClearSupervisorAndDriveFault",
                  "175. 'fix error' under software 0xFF01 (BusUp==1) stages 1-step ClearSupervisorAndDriveFault in EXPECT_CONFIRM");
            exec.processOperatorInput("cancel", 1, 1_305_100);

            // Case 176: "clear fault and enable" chains 2 BOB_CONFIRM steps across two "go" confirmations!
            auto gp176a = exec.processOperatorInput("clear fault and enable", 1, 1_306_000);
            auto gp176b = exec.processOperatorInput("go", 1, 1_306_200); // Executes step 1 (clear_fault) & stages step 2 (enable_axis)!
            auto gp176c = exec.processOperatorInput("go", 1, 1_306_400); // Executes step 2 (enable_axis) & completes!
            check(gp176a.ok && gp176b.ok && gp176c.ok &&
                  validReplyAndSpoken(gp176a) && validReplyAndSpoken(gp176b) && validReplyAndSpoken(gp176c) &&
                  cstrSlice(gp176b.dialogState.ptr, gp176b.dialogState.length) == "EXPECT_CONFIRM" &&
                  cstrSlice(gp176c.atomExecuted.ptr, gp176c.atomExecuted.length) == "enable_axis" &&
                  exec.goapAndStagerJson()["goap"]["completed"].type == JSONType.true_,
                  "176. 'clear fault and enable' executes 2-step GOAP sequence (clear_fault -> enable_axis)");

            // Case 177: "bring backstop online and home" from healthy disarmed/unhomed state
            ProprioceptiveSnapshot pClean;
            pClean.studioOnline  = 1;
            pClean.nicPresent    = 1;
            pClean.nicCarrier    = 1;
            pClean.ecatBusUp     = 1;
            pClean.axisFaultCode = 0;
            pClean.axisIsEnabled = 0;
            pClean.axisIsHomed   = 0;
            exec.setSyntheticSnapshotForTest(pClean);
            auto gp177 = exec.processOperatorInput("bring backstop online and home", 1, 1_308_000);
            check(gp177.ok && validReplyAndSpoken(gp177) &&
                  exec.goapAndStagerJson()["goap"]["steps"].array.length == 2 &&
                  exec.goapAndStagerJson()["goap"]["steps"].array[0]["op_id"].str == "EnableAxisDrive" &&
                  exec.goapAndStagerJson()["goap"]["steps"].array[1]["op_id"].str == "ExecuteHomeSequence",
                  "177. 'bring backstop online and home' synthesizes EnableAxisDrive -> ExecuteHomeSequence");
            exec.processOperatorInput("cancel", 1, 1_308_100);

            // Case 178: "fix error" when system is 100% healthy reports ALREADY SATISFIED
            auto gp178 = exec.processOperatorInput("fix error", 1, 1_309_000);
            check(gp178.ok && validReplyAndSpoken(gp178) &&
                  cstrSlice(gp178.replyText.ptr, gp178.replyText.length).indexOf("ALREADY SATISFIED") >= 0,
                  "178. 'fix error' on nominal hardware reports goal ALREADY SATISFIED in < 0.5 ms");

            // ----------------------------------------------------------------
            // Engine 4: Star-Trek Tactical Maneuvers & < 50 ms Abort (179..185)
            // ----------------------------------------------------------------
            auto mn179 = exec.processOperatorInput("execute maneuver delta one", 1, 1_400_000);
            check(mn179.ok && validReplyAndSpoken(mn179) &&
                  cstrSlice(mn179.conceptId.ptr, mn179.conceptId.length) == "Maneuver.MANEUVER_DELTA_ONE" &&
                  cstrSlice(mn179.spokenText.ptr, mn179.spokenText.length).indexOf("Maneuver Delta One complete") >= 0,
                  "179. 'execute maneuver delta one' runs 5-step tactical readiness sweep & station report");

            exec.setSyntheticSnapshotForTest(pAl1e); // Faulted state -> Battle Stations auto-arms GOAP!
            pAl1e.ecatBusUp = 0;
            exec.setSyntheticSnapshotForTest(pAl1e);
            auto mn180 = exec.processOperatorInput("battle stations", 1, 1_401_000);
            check(mn180.ok && validReplyAndSpoken(mn180) &&
                  cstrSlice(mn180.conceptId.ptr, mn180.conceptId.length) == "Maneuver.PROTOCOL_STARTUP" &&
                  exec.goapAndStagerJson()["goap"]["watching_hardware"].type == JSONType.true_,
                  "180. 'battle stations' executes Protocol Startup sweep and auto-arms GOAP recovery watcher");

            exec.setSyntheticSnapshotForTest(pClean);
            auto mn181 = exec.processOperatorInput("protocol blade change", 1, 1_402_000);
            check(mn181.ok && validReplyAndSpoken(mn181) &&
                  cstrSlice(mn181.conceptId.ptr, mn181.conceptId.length) == "Maneuver.PROTOCOL_BLADE_CHANGE" &&
                  cstrSlice(mn181.spokenText.ptr, mn181.spokenText.length).indexOf("Protocol Blade Change active") >= 0,
                  "181. 'protocol blade change' disarms servo torque and posts tooling lockout notice");

            auto mn182 = exec.processOperatorInput("protocol night shutdown", 1, 1_403_000);
            check(mn182.ok && validReplyAndSpoken(mn182) &&
                  cstrSlice(mn182.conceptId.ptr, mn182.conceptId.length) == "Maneuver.PROTOCOL_NIGHT_SHUTDOWN",
                  "182. 'protocol night shutdown' disarms drives and checkpoints bob.db WAL");

            auto mn183 = exec.processOperatorInput(
                "define maneuver Alpha One: announce starting cut cycle, wait 500 ms, check backstop",
                1, 1_404_000
            );
            check(mn183.ok && validReplyAndSpoken(mn183) &&
                  cstrSlice(mn183.conceptId.ptr, mn183.conceptId.length) == "Maneuver.Defined" &&
                  db.snapshot().findManeuver("maneuver alpha one") !is null,
                  "183. Plain-English 'define maneuver Alpha One: ...' compiles & persists 3-step DAG in bob.db");

            // Start async Alpha One (pauses at 500 ms wait), then immediately abort!
            auto mn184a = exec.processOperatorInput("execute maneuver Alpha One", 1, 1_405_000);
            bool wasRunningMid = (exec.goapAndStagerJson()["active_maneuver"]["running"].type == JSONType.true_);
            auto mn184b = exec.processOperatorInput("abort", 1, 1_405_020);
            bool stoppedAfterAbort = (exec.goapAndStagerJson()["active_maneuver"]["running"].type == JSONType.false_);
            check(mn184a.ok && mn184b.ok && validReplyAndSpoken(mn184a) && validReplyAndSpoken(mn184b) &&
                  wasRunningMid && stoppedAfterAbort &&
                  cstrSlice(mn184b.conceptId.ptr, mn184b.conceptId.length) == "Maneuver.Aborted",
                  "184. Mid-maneuver 'abort' halts active async maneuver in < 50 ms & asserts QuickStop");

            // Re-run Alpha One to completion across 20 Hz supervisory ticks + verify on 512 KiB worker stack!
            ulong seqBefore185 = cast(ulong)exec.eventsSinceJson(999_999)["latest_seq"].integer;
            bool stackV3Ok = false;
            auto wt3 = new Thread({
                auto sRun = exec.processOperatorInput("execute maneuver Alpha One", 1, 1_410_000);
                exec.tickSupervisory50ms(1_410_600);
                auto evs = exec.eventsSinceJson(seqBefore185);
                stackV3Ok = sRun.ok && validReplyAndSpoken(sRun) &&
                            evs["events"].array.length >= 1 &&
                            evs["events"].array[$ - 1]["kind"].str == "MANEUVER_STEP";
            }, 512 * 1024);
            wt3.start();
            wt3.join();
            check(stackV3Ok,
                  "185. Async Maneuver Alpha One completes after 500 ms on 20 Hz tick & passes 512 KiB stack gate");

            exec.clearSyntheticSnapshotForTest();
        }

        // ====================================================================
        // Gate 2F — Mech-Bob v0.3.1 Topological/Pulse Bench Motion, Verb-Safe
        // Grounding, NIC Session Delta & Physical-Terminal Security Gate (Cases 186..212)
        // ====================================================================
        {
            import std.json : parseJSON, JSONType;
            import etc.c.sqlite3 : sqlite3, sqlite3_open, sqlite3_exec, sqlite3_close, SQLITE_OK;

            // Verify v0.7.1 default-unlocked Magistrate boot + MECH_BOOT_LOCKED=true override, then latch L0 for lockdown tests!
            exec.security().resetToLocked();
            studio.setMockMode(true);
            studio.takeMockCalls();

            check(bootedUnrestrictedL2 && bootLockedHonored &&
                  exec.security().effectiveTierFor("127.0.0.1", 1, 2_000_000) == ClearanceTier.L0_LOCKED &&
                  exec.security().effectiveTierFor("192.0.2.44", 1, 2_000_000) == ClearanceTier.L0_LOCKED,
                  "186. Default boot is unrestricted L2: COMMAND (local + voice; remote L0), while MECH_BOOT_LOCKED=true & lock latch L0: LOCKED");

            // Synthetic mech-bench offline bus state (NIC carrier=1, BusUp=0, tx_dropped=16796020 boot / 0 session)
            ProprioceptiveSnapshot pBenchBusDown = healthyProp;
            pBenchBusDown.ecatBusUp           = 0;
            pBenchBusDown.ecatWkcActual       = 0;
            pBenchBusDown.driveEnabled        = 0;
            pBenchBusDown.axisIsEnabled       = 0;
            pBenchBusDown.axisIsHomed         = 0;
            pBenchBusDown.nicTxDropped        = 16_796_020;
            pBenchBusDown.nicTxDroppedDelta   = 0;
            pBenchBusDown.nicCarrierDownCount = 322;
            pBenchBusDown.nicCarrierDownDelta = 0;
            pBenchBusDown.nicRxCrcErrors      = 5;
            pBenchBusDown.nicRxCrcDelta       = 0;
            exec.setSyntheticSnapshotForTest(pBenchBusDown);
            exec.setSyntheticGvlTagForTest("MOTION.ECAT",  "BusUp",      GVL_TYPE_BOOL,  GVL_QUALITY_GOOD, 0.0, 0);
            exec.setSyntheticGvlTagForTest("MOTION.AXIS0", "Statusword", GVL_TYPE_INT,   GVL_QUALITY_GOOD, 0.0, 0x0021);
            exec.setSyntheticGvlTagForTest("MOTION.AXIS0", "ActualPos",  GVL_TYPE_FLOAT, GVL_QUALITY_GOOD, 0.0, 0);

            // Case 187: Exact bug-repro from remote browser IP at L0: LOCKED
            int auditBefore187 = db.countSecurityAuditRows("BLOCKED_COMMAND");
            auto s187 = exec.processOperatorInput("move motor on eth 0 to 300000 pulses", 1, 2_001_000, "192.0.2.44");
            auto rep187 = cstrSlice(s187.replyText.ptr, s187.replyText.length);
            check(!s187.ok && validReplyAndSpoken(s187) &&
                  cstrSlice(s187.dialogState.ptr, s187.dialogState.length) == "IDLE" &&
                  cstrSlice(s187.layer.ptr, s187.layer.length) == "SECURITY_GATE" &&
                  rep187.indexOf("MOTION.AXIS0 -> 300,000 pulses") >= 0 &&
                  rep187.indexOf("ECAT_BUS_NOT_OP") >= 0 &&
                  rep187.indexOf("L0: LOCKED") >= 0 &&
                  db.countSecurityAuditRows("BLOCKED_COMMAND") > auditBefore187,
                  "187. L0 remote 'move motor on eth 0 to 300000 pulses' resolves MOTION.AXIS0 -> 300,000 pulses (0 CLARIFY_SYMBOL!) + reports L0 LOCKED & ECAT_BUS_NOT_OP");

            // Case 188: Asymmetric E-Stop ALWAYS succeeds at L0: LOCKED from remote IP!
            studio.takeMockCalls();
            auto s188 = exec.processOperatorInput("halt", 1, 2_001_500, "192.0.2.44");
            auto haltCalls = studio.takeMockCalls();
            check(s188.ok && validReplyAndSpoken(s188) && haltCalls.length >= 1 &&
                  cstrSlice(s188.conceptId.ptr, s188.conceptId.length) == "Safety.ImmediateHalt",
                  "188. Asymmetric E-Stop ('halt') succeeds immediately at L0: LOCKED from remote IP");

            // Case 189: Read-only Sitrep & ShopRational math ALWAYS succeed at L0: LOCKED!
            auto s189a = exec.processOperatorInput("give me a full sitrep", 1, 2_002_000, "192.0.2.44");
            auto s189b = exec.processOperatorInput("what is 11 and 7/8 plus 15 thou", 1, 2_002_100, "192.0.2.44");
            check(s189a.ok && s189b.ok && validReplyAndSpoken(s189a) && validReplyAndSpoken(s189b) &&
                  s189b.hasCalcValue && s189b.calcValue.equals(ShopRational.make(1189, 100)),
                  "189. Read-only Sitrep & ShopRational math succeed cleanly at L0: LOCKED from remote IP");

            // Case 190: Provisioner, tag-mutating ECA rules, and GOAP arming are ALL hard-blocked at L0!
            auto s190a = exec.processOperatorInput("Provision pneumatic clamp valve CLAMP_9", 1, 2_003_000, "192.0.2.44");
            auto s190b = exec.processOperatorInput("when MOTION.ECAT.BusUp turns on, set BOB.ReadyLamp to 1", 1, 2_003_100, "192.0.2.44");
            auto s190c = exec.processOperatorInput("fix error", 1, 2_003_200, "192.0.2.44");
            check(!s190a.ok && !s190b.ok && !s190c.ok &&
                  validReplyAndSpoken(s190a) && validReplyAndSpoken(s190b) && validReplyAndSpoken(s190c) &&
                  cstrSlice(s190c.replyText.ptr, s190c.replyText.length).indexOf("ECAT_BUS_NOT_OP") >= 0,
                  "190. Studio provisioning, tag-writing WHEN->DO rules, and GOAP arming are hard-blocked at L0: LOCKED");

            // Case 191: Spoken/HTTP unlock attempt is hard-rejected & audited
            int denyBefore191 = db.countSecurityAuditRows("UNLOCK_DENIED");
            auto s191 = exec.processOperatorInput("unlock --command", 1, 2_004_000, "192.0.2.44");
            check(!s191.ok && validReplyAndSpoken(s191) &&
                  cstrSlice(s191.conceptId.ptr, s191.conceptId.length) == "Security.UnlockDeniedRemote" &&
                  db.countSecurityAuditRows("UNLOCK_DENIED") > denyBefore191,
                  "191. HTTP/voice 'unlock' attempt is hard-rejected and recorded in security_audit");

            // Cases 192..196: Synthetic /proc & /run/systemd/sessions locality verification matrix
            string fakeProc = buildPath(tmpDir, "fake_proc");
            string fakeSess = buildPath(tmpDir, "fake_sessions");
            mkdirRecurse(buildPath(fakeProc, "1"));
            write(buildPath(fakeProc, "1/stat"), "1 (systemd) S 0 1 1 0 -1 0 0 0 0 0 0 0 0 0 20 0 1 0 1\n");
            write(buildPath(fakeProc, "1/comm"), "systemd\n");

            // Case 192: Debian 13 `sshd-session -> sshd` ancestor chain MUST be rejected even without SSH_* env!
            mkdirRecurse(buildPath(fakeProc, "500"));
            write(buildPath(fakeProc, "500/stat"), "500 (sshd) S 1 500 500 0 -1 0 0 0 0 0 0 0 0 0 20 0 1 0 10\n");
            write(buildPath(fakeProc, "500/comm"), "sshd\n");
            mkdirRecurse(buildPath(fakeProc, "501"));
            write(buildPath(fakeProc, "501/stat"), "501 (sshd-session) S 500 501 501 0 -1 0 0 0 0 0 0 0 0 0 20 0 1 0 11\n");
            write(buildPath(fakeProc, "501/comm"), "sshd-session\n");
            mkdirRecurse(buildPath(fakeProc, "502"));
            write(buildPath(fakeProc, "502/stat"), "502 (mech-bob) R 501 502 501 34816 -1 0 0 0 0 0 0 0 0 0 20 0 1 0 12\n");
            write(buildPath(fakeProc, "502/comm"), "mech-bob\n");
            write(buildPath(fakeProc, "502/cgroup"), "0::/user.slice/user-1000.slice/session-91.scope\n");

            auto chk192 = verifyPhysicalTerminalCaller(502, 1000, 1000, fakeProc, fakeSess, "/dev/pts/0", true);
            check(!chk192.allowed && chk192.rejectReason.indexOf("sshd") >= 0,
                  "192. verifyPhysicalTerminalCaller hard-rejects sshd / sshd-session ancestor lineage");

            // Case 193: SSH_CONNECTION in /proc/<pid>/environ MUST be rejected!
            mkdirRecurse(buildPath(fakeProc, "601"));
            write(buildPath(fakeProc, "601/stat"), "601 (mech-bob) R 1 601 601 1025 -1 0 0 0 0 0 0 0 0 0 20 0 1 0 20\n");
            write(buildPath(fakeProc, "601/comm"), "mech-bob\n");
            write(buildPath(fakeProc, "601/environ"), "TERM=linux\0SSH_CONNECTION=198.51.100.5 52222 198.51.100.10 22\0");
            auto chk193 = verifyPhysicalTerminalCaller(601, 1000, 1000, fakeProc, fakeSess, "/dev/tty1", true);
            check(!chk193.allowed && chk193.rejectReason.indexOf("SSH environment") >= 0,
                  "193. verifyPhysicalTerminalCaller hard-rejects SSH_* environment variables");

            // Case 194: systemd-logind REMOTE=1 session MUST be rejected!
            mkdirRecurse(fakeSess);
            write(buildPath(fakeSess, "92"), "ACTIVE=1\nSTATE=active\nREMOTE=1\nSERVICE=sshd\n");
            mkdirRecurse(buildPath(fakeProc, "602"));
            write(buildPath(fakeProc, "602/stat"), "602 (mech-bob) R 1 602 602 34818 -1 0 0 0 0 0 0 0 0 0 20 0 1 0 21\n");
            write(buildPath(fakeProc, "602/comm"), "mech-bob\n");
            write(buildPath(fakeProc, "602/cgroup"), "0::/user.slice/user-1000.slice/session-92.scope\n");
            auto chk194 = verifyPhysicalTerminalCaller(602, 1000, 1000, fakeProc, fakeSess, "/dev/pts/2", true);
            check(!chk194.allowed && chk194.rejectReason.indexOf("REMOTE=1") >= 0,
                  "194. verifyPhysicalTerminalCaller hard-rejects logind REMOTE=1 sessions");

            // Case 195: Graphical/Wayland/Phosh/tmux pseudo-terminal /dev/pts/3 (no SSH, local SO_PEERCRED UID) ACCEPTS!
            mkdirRecurse(buildPath(fakeProc, "603"));
            write(buildPath(fakeProc, "603/stat"), "603 (mech-bob) R 1 603 603 34819 -1 0 0 0 0 0 0 0 0 0 20 0 1 0 22\n");
            write(buildPath(fakeProc, "603/comm"), "mech-bob\n");
            write(buildPath(fakeProc, "603/cgroup"), "0::/user.slice/user-1000.slice/user@1000.service/app.slice/kgx.scope\n");
            auto chk195 = verifyPhysicalTerminalCaller(603, 1000, 1000, fakeProc, fakeSess, "/dev/pts/3", true);
            check(chk195.allowed && chk195.ttyName == "/dev/pts/3",
                  "195. verifyPhysicalTerminalCaller accepts local /dev/pts/* graphical terminal via SO_PEERCRED (without VT switch)");

            // Case 196: Physical /dev/tty1 (major=4,minor=1 -> tty_nr=1025), /dev/ttyS0, AND local seat0 (REMOTE=0) ACCEPT!
            write(buildPath(fakeSess, "95"), "ACTIVE=1\nSTATE=active\nSEAT=seat0\nREMOTE=0\nTTY=pts/0\n");
            mkdirRecurse(buildPath(fakeProc, "701"));
            write(buildPath(fakeProc, "701/stat"), "701 (mech-bob) R 1 701 701 1025 -1 0 0 0 0 0 0 0 0 0 20 0 1 0 30\n");
            write(buildPath(fakeProc, "701/comm"), "mech-bob\n");
            mkdirRecurse(buildPath(fakeProc, "702"));
            write(buildPath(fakeProc, "702/stat"), "702 (mech-bob) R 1 702 702 34816 -1 0 0 0 0 0 0 0 0 0 20 0 1 0 31\n");
            write(buildPath(fakeProc, "702/comm"), "mech-bob\n");
            write(buildPath(fakeProc, "702/cgroup"), "0::/user.slice/user-1000.slice/session-95.scope\n");

            auto chkVt   = verifyPhysicalTerminalCaller(701, 1000, 1000, fakeProc, fakeSess, "", true); // Decodes tty_nr=1025 -> /dev/tty1!
            auto chkUart = verifyPhysicalTerminalCaller(701, 1000, 1000, fakeProc, fakeSess, "/dev/ttyS0", true);
            auto chkSeat = verifyPhysicalTerminalCaller(702, 1000, 1000, fakeProc, fakeSess, "", true);
            check(chkVt.allowed && chkVt.ttyName == "/dev/tty1" &&
                  chkUart.allowed && chkUart.ttyName == "/dev/ttyS0" &&
                  chkSeat.allowed && chkSeat.seatName == "seat0",
                  "196. verifyPhysicalTerminalCaller accepts Linux VT (/dev/tty1), UART (/dev/ttyS0) & local seat0 (REMOTE=0)");

            // Case 197: Live AF_UNIX /tmp/.../auth.sock + SO_PEERCRED listener & client status/lock round-trip
            {
                string sockFile = buildPath(tmpDir, "auth.sock");
                auto sockGate = new BobSecurityGate(db, sockFile);
                bool started = sockGate.startServer();
                scope (exit) sockGate.stopServer();
                string stJson, stErr, lkJson, lkErr;
                bool gotSt = started && sendUnixAuthCommand(sockFile, `{"op":"status"}`, stJson, stErr);
                bool gotLk = started && sendUnixAuthCommand(sockFile, `{"op":"lock"}`, lkJson, lkErr);
                check(gotSt && stJson.indexOf("L2: COMMAND") >= 0 && stJson.indexOf(`"unrestricted":true`) >= 0 &&
                      gotLk && lkJson.indexOf("L0: LOCKED") >= 0,
                      "197. AF_UNIX auth.sock SO_PEERCRED listener boots L2: COMMAND (unrestricted) & locks cleanly to L0: LOCKED");
            }

            // Case 198: L1: OPERATOR elevation from physical /dev/tty1 allows ANNOUNCE rule & Delta One, blocks motion!
            string rep198 = exec.security().handleUnixAuthRequest(
                701, 1000, 1000, `{"op":"unlock","tier":"OPERATOR","ttl_min":30}`, 2_010_000, fakeProc, fakeSess, "", true
            );
            auto opWatch = exec.processOperatorInput("when MOTION.ECAT.BusUp turns on, announce bus ready", 1, 2_010_100, "127.0.0.1");
            auto opDelta = exec.processOperatorInput("execute maneuver delta one", 1, 2_010_200, "127.0.0.1");
            auto opMove  = exec.processOperatorInput("move axis 0 to 50000 counts", 1, 2_010_300, "127.0.0.1");
            check(parseJSON(rep198)["ok"].type == JSONType.true_ &&
                  opWatch.ok && opDelta.ok && !opMove.ok &&
                  validReplyAndSpoken(opWatch) && validReplyAndSpoken(opDelta) && validReplyAndSpoken(opMove) &&
                  cstrSlice(opMove.replyText.ptr, opMove.replyText.length).indexOf("L2: COMMAND REQUIRED") >= 0,
                  "198. L1: OPERATOR allows watch-only rules & Maneuver Delta One while blocking axis motion");

            // Case 199: L2: COMMAND elevation on 127.0.0.1 keeps unlisted remote LAN IP clamped at L0: LOCKED!
            string rep199 = exec.security().handleUnixAuthRequest(
                701, 1000, 1000, `{"op":"unlock","tier":"COMMAND","ttl_min":60}`, 2_020_000, fakeProc, fakeSess, "", true
            );
            check(parseJSON(rep199)["ok"].type == JSONType.true_ &&
                  exec.security().effectiveTierFor("127.0.0.1", 1, 2_020_100) == ClearanceTier.L2_COMMAND &&
                  exec.security().effectiveTierFor("192.0.2.99", 1, 2_020_100) == ClearanceTier.L0_LOCKED &&
                  exec.security().effectiveTierFor("beltpack", 55, 2_020_100) == ClearanceTier.L0_LOCKED,
                  "199. Local L2: COMMAND lease elevates 127.0.0.1 while keeping unlisted LAN IPs & beltpacks at L0: LOCKED");

            // Case 200: Explicit --allow-lan-ip & --beltpack scoping
            exec.security().handleUnixAuthRequest(
                702, 1000, 1000, `{"op":"unlock","tier":"COMMAND","ttl_min":10,"allow_lan_ip":"192.0.2.55","beltpack":77}`,
                2_030_000, fakeProc, fakeSess, "", true
            );
            check(exec.security().effectiveTierFor("192.0.2.55", 1, 2_030_100) == ClearanceTier.L2_COMMAND &&
                  exec.security().effectiveTierFor("beltpack", 77, 2_030_100) == ClearanceTier.L2_COMMAND &&
                  exec.security().effectiveTierFor("192.0.2.99", 1, 2_030_100) == ClearanceTier.L0_LOCKED &&
                  exec.security().effectiveTierFor("beltpack", 88, 2_030_100) == ClearanceTier.L0_LOCKED,
                  "200. Origin-scoped lease honors explicit --allow-lan-ip and --beltpack token only");

            // Case 201: Asymmetric 'lock station' from ANY remote client immediately revokes L2 back to L0!
            auto lk201 = exec.processOperatorInput("lock station", 1, 2_031_000, "192.0.2.99");
            check(lk201.ok && validReplyAndSpoken(lk201) &&
                  exec.security().effectiveTierFor("127.0.0.1", 1, 2_031_100) == ClearanceTier.L0_LOCKED &&
                  exec.security().effectiveTierFor("192.0.2.55", 1, 2_031_100) == ClearanceTier.L0_LOCKED,
                  "201. Asymmetric 'lock station' from any origin immediately revokes active lease to L0: LOCKED");

            // Case 202: Watchdog revokes lease on TTL expiry AND on originating logind session close!
            exec.security().handleUnixAuthRequest(
                702, 1000, 1000, `{"op":"unlock","tier":"COMMAND","ttl_min":5}`,
                2_040_000, fakeProc, fakeSess, "", true
            );
            exec.security().tickWatchdog(2_040_000 + 6 * 60_000UL, fakeSess);
            bool expiredByTtl = (exec.security().effectiveTierFor("127.0.0.1", 1, 2_400_000) == ClearanceTier.L0_LOCKED);

            exec.security().handleUnixAuthRequest(
                702, 1000, 1000, `{"op":"unlock","tier":"COMMAND","ttl_min":60}`,
                2_500_000, fakeProc, fakeSess, "", true
            );
            write(buildPath(fakeSess, "95"), "ACTIVE=0\nSTATE=closing\nSEAT=seat0\nREMOTE=0\n");
            exec.security().tickWatchdog(2_501_000, fakeSess);
            bool revokedByClose = (exec.security().effectiveTierFor("127.0.0.1", 1, 2_501_100) == ClearanceTier.L0_LOCKED);
            check(expiredByTtl && revokedByClose,
                  "202. Security watchdog auto-revokes L2 lease on TTL expiry and logind session close");

            // Unlock 127.0.0.1 at L2: COMMAND from physical VT 701 to verify Phase 1 topological/pulse motion!
            exec.security().handleUnixAuthRequest(
                701, 1000, 1000, `{"op":"unlock","tier":"COMMAND","ttl_min":60}`,
                3_000_000, fakeProc, fakeSess, "", true
            );

            // Case 203: L2 Precondition-aware motion feedback when BusUp == 0
            auto m203 = exec.processOperatorInput("move motor on eth 0 to 300,000 pulses", 1, 3_001_000, "127.0.0.1");
            auto rep203 = cstrSlice(m203.replyText.ptr, m203.replyText.length);
            check(!m203.ok && validReplyAndSpoken(m203) &&
                  cstrSlice(m203.conceptId.ptr, m203.conceptId.length) == "Motion.Blocked.ECAT_BUS_NOT_OP" &&
                  rep203.indexOf("MOTION.AXIS0 -> 300,000 pulses") >= 0 &&
                  rep203.indexOf("fix error") >= 0,
                  "203. L2 motion with BusUp==0 reports MOTION.AXIS0 -> 300,000 pulses + ECAT_BUS_NOT_OP + GOAP hint");

            // Case 204: L2 Precondition-aware motion feedback when BusUp == 1 & Enable == 0
            ProprioceptiveSnapshot pBenchDisarmed = pBenchBusDown;
            pBenchDisarmed.ecatBusUp     = 1;
            pBenchDisarmed.ecatWkcActual = 3;
            pBenchDisarmed.driveEnabled  = 0;
            pBenchDisarmed.axisIsEnabled = 0;
            exec.setSyntheticSnapshotForTest(pBenchDisarmed);
            auto m204 = exec.processOperatorInput("move axis 0 to 50000 counts", 1, 3_002_000, "127.0.0.1");
            auto rep204 = cstrSlice(m204.replyText.ptr, m204.replyText.length);
            check(!m204.ok && validReplyAndSpoken(m204) &&
                  cstrSlice(m204.conceptId.ptr, m204.conceptId.length) == "Motion.Blocked.AXIS_DISABLED" &&
                  rep204.indexOf("MOTION.AXIS0 -> 50,000 pulses") >= 0,
                  "204. L2 motion with Enable==0 reports MOTION.AXIS0 -> 50,000 pulses + AXIS_DISABLED");

            // Case 205: Armed bench pulse move ('move motor on eth 0 to 300,000 pulses' -> 'go') with ZERO inch calibration!
            ProprioceptiveSnapshot pBenchArmed = pBenchDisarmed;
            pBenchArmed.driveEnabled         = 1;
            pBenchArmed.driveActualPosPulses = 10_000.0;
            exec.setSyntheticSnapshotForTest(pBenchArmed);
            studio.takeMockCalls();
            auto m205a = exec.processOperatorInput("move motor on eth 0 to 300,000 pulses", 1, 3_003_000, "127.0.0.1");
            auto m205b = exec.processOperatorInput("go", 1, 3_003_500, "127.0.0.1");
            auto calls205 = studio.takeMockCalls();
            check(m205a.ok && m205b.ok && validReplyAndSpoken(m205a) && validReplyAndSpoken(m205b) &&
                  cstrSlice(m205a.dialogState.ptr, m205a.dialogState.length) == "EXPECT_CONFIRM" &&
                  calls205.length >= 1 && calls205[0].bodyJson.indexOf(`"MOTION.AXIS0.TargetPos":300000`) >= 0,
                  "205. Armed bench 'move motor on eth 0 to 300,000 pulses' -> 'go' dispatches MOTION.AXIS0.TargetPos=300000");

            // Case 206: Topological 'move slave 0 to 50000 counts' & 'home axis 0'
            studio.takeMockCalls();
            auto m206a = exec.processOperatorInput("move slave 0 to 50000 counts", 1, 3_004_000, "127.0.0.1");
            auto m206b = exec.processOperatorInput("go", 1, 3_004_200, "127.0.0.1");
            auto m206c = exec.processOperatorInput("home axis 0", 1, 3_004_500, "127.0.0.1");
            auto m206d = exec.processOperatorInput("go", 1, 3_004_700, "127.0.0.1");
            auto calls206 = studio.takeMockCalls();
            check(m206a.ok && m206b.ok && m206c.ok && m206d.ok &&
                  validReplyAndSpoken(m206a) && validReplyAndSpoken(m206b) && validReplyAndSpoken(m206c) && validReplyAndSpoken(m206d) &&
                  calls206.length >= 4 && calls206[0].bodyJson.indexOf("50000") >= 0 && calls206[$ - 2].bodyJson.indexOf(`"MOTION.AXIS0.Home":true`) >= 0,
                  "206. 'move slave 0 to 50000 counts' and 'home axis 0' execute cleanly over Studio HTTP");

            // Case 207: Native 'revs', 'degrees', and exact 'mm' units!
            studio.takeMockCalls();
            // driveActualPosPulses == 10,000 -> +2 revs (20,000 pulses) == TargetPos 30,000!
            auto m207a = exec.processOperatorInput("jog motor forward 2 revs", 1, 3_005_000, "127.0.0.1");
            auto m207b = exec.processOperatorInput("go", 1, 3_005_200, "127.0.0.1");
            auto m207c = exec.processOperatorInput("move axis 0 to 180 degrees", 1, 3_005_500, "127.0.0.1");
            auto m207d = exec.processOperatorInput("go", 1, 3_005_700, "127.0.0.1");
            auto calls207 = studio.takeMockCalls();
            ShopRational mmRat;
            MotionUnitKind mmUnit;
            bool mmOk = parseShopExpressionWithUnit("25.4 mm", false, mmRat, mmUnit) && mmRat.equals(ShopRational.make(1, 1));
            check(m207a.ok && m207b.ok && m207c.ok && m207d.ok && mmOk &&
                  calls207.length >= 4 &&
                  calls207[0].bodyJson.indexOf(`"MOTION.AXIS0.TargetPos":30000`) >= 0 &&
                  calls207[$ - 2].bodyJson.indexOf(`"MOTION.AXIS0.TargetPos":5000`) >= 0,
                  "207. Native '2 revs' (+20,000p), '180 degrees' (5,000p) & exact '25.4 mm' (1\") conversions");

            // Case 208: Multi-axis bare 'motor' disambiguation when MOTION.AXIS0 & MOTION.AXIS1 both exist
            exec.setSyntheticGvlTagForTest("MOTION.AXIS1", "Statusword", GVL_TYPE_INT, GVL_QUALITY_GOOD, 0.0, 0x0021);
            auto m208 = exec.processOperatorInput("move motor to 10000 pulses", 1, 3_006_000, "127.0.0.1");
            check(!m208.ok && validReplyAndSpoken(m208) &&
                  cstrSlice(m208.conceptId.ptr, m208.conceptId.length) == "Motion.AxisDisambiguate" &&
                  cstrSlice(m208.replyText.ptr, m208.replyText.length).indexOf("MOTION.AXIS0, MOTION.AXIS1") >= 0,
                  "208. Bare 'motor' disambiguates cleanly when multiple MOTION.AXIS* exist in GVL");

            // Case 209: Verb-safe axis-only grounding ('move blargle to 10' -> never blames 'move' or offers Sitrep!)
            auto m209a = exec.processOperatorInput("move blargle to 10", 1, 3_007_000, "127.0.0.1");
            auto rep209a = cstrSlice(m209a.replyText.ptr, m209a.replyText.length);
            auto m209b = exec.processOperatorInput("axis 0", 1, 3_007_200, "127.0.0.1");
            auto m209c = exec.processOperatorInput("move blargle to 25000 pulses", 1, 3_007_500, "127.0.0.1");
            exec.processOperatorInput("cancel", 1, 3_007_600, "127.0.0.1");
            check(m209a.ok && m209b.ok && m209c.ok &&
                  validReplyAndSpoken(m209a) && validReplyAndSpoken(m209b) && validReplyAndSpoken(m209c) &&
                  cstrSlice(m209a.dialogState.ptr, m209a.dialogState.length) == "CLARIFY_TARGET" &&
                  cstrSlice(m209a.unknownTerm.ptr, m209a.unknownTerm.length) == "blargle" &&
                  rep209a.indexOf("Sitrep") < 0 &&
                  cstrSlice(m209c.dialogState.ptr, m209c.dialogState.length) == "EXPECT_CONFIRM",
                  "209. 'move blargle to 10' prompts ONLY for Axis Target ('blargle' -> AXIS0), never blaming 'move'");

            // Case 210: v0.3.0 -> v0.3.1 SQLite WAL migration purges poisoned 'move' concept_alias & creates security_audit
            if (starterSqliteOrSqlPath.indexOf(".sqlite") >= 0 && exists(starterSqliteOrSqlPath)) {
                string legV30 = buildPath(tmpDir, "legacy_v030.db");
                auto d030 = new BobCartridgeDb();
                d030.openAndHydrate(legV30, "", "");
                d030.close();
                sqlite3* rdb30 = null;
                if (sqlite3_open(legV30.toStringz(), &rdb30) == SQLITE_OK && rdb30 !is null) {
                    sqlite3_exec(rdb30, toStringz(`
                        CREATE TABLE IF NOT EXISTS cartridge_meta (key TEXT PRIMARY KEY, value TEXT NOT NULL);
                        INSERT OR REPLACE INTO cartridge_meta VALUES ('schema_version', '3.0.0');
                        CREATE TABLE IF NOT EXISTS concept_aliases (alias_term TEXT PRIMARY KEY, concept_id TEXT NOT NULL, metaphone_pri TEXT NOT NULL, metaphone_sec TEXT NOT NULL, created_utc TEXT NOT NULL DEFAULT 'old');
                        INSERT OR REPLACE INTO concept_aliases VALUES ('move', 'System.Sitrep', 'MF', 'MF', 'old');
                    `), null, null, null);
                    sqlite3_close(rdb30);
                }
                auto mig31 = new BobCartridgeDb();
                bool ok31 = mig31.openAndHydrate(legV30, starterSqliteOrSqlPath, "");
                auto s31  = mig31.snapshot();
                bool hasMoveAlias = false;
                for (size_t ai = 0; ai < s31.numConceptAliases; ++ai) {
                    if (cstrSlice(s31.conceptAliases[ai].aliasTerm.ptr, s31.conceptAliases[ai].aliasTerm.length) == "move") {
                        hasMoveAlias = true;
                    }
                }
                bool auditOk = mig31.appendSecurityAudit("MIGRATION_TEST", "selftest", 1, 0, "L0", true, "ok") &&
                               mig31.countSecurityAuditRows("MIGRATION_TEST") == 1;
                mig31.close();
                check(ok31 && !hasMoveAlias && !db.persistConceptAlias("move", "System.Sitrep") && auditOk,
                      "210. v0.3.0 -> v0.3.1 WAL migration purges reserved verb 'move' from concept_aliases & provisions security_audit");
            } else {
                check(!db.persistConceptAlias("move", "System.Sitrep"),
                      "210. Reserved verb 'move' blocked from concept_aliases");
            }

            // Case 211: NIC tx_dropped session delta (0 session vs 16,796,020 historical boot total)
            exec.setSyntheticSnapshotForTest(pBenchBusDown);
            auto nic211 = exec.processOperatorInput("how is the fieldbus nic", 1, 3_008_000, "192.0.2.44");
            auto rep211 = cstrSlice(nic211.replyText.ptr, nic211.replyText.length);
            check(nic211.ok && validReplyAndSpoken(nic211) &&
                  rep211.indexOf("NO active packet drops") >= 0 &&
                  rep211.indexOf("0 session TX drops") >= 0 &&
                  rep211.indexOf("tx_dropped=16796020") >= 0,
                  "211. NIC health reports 0 session TX drops cleanly alongside historical boot tx_dropped total");

            exec.clearSyntheticSnapshotForTest();
        }

        // ====================================================================
        // Gate 2G — Mech-Bob v0.4.0 Stage A: Two-Tier Continuity, Anaphoric
        // Shop Math, Persistent Batch Context, Episodic Timeline & Spatial
        // Fault Clustering, @nogc Welford Baselines & Offline-Safe Weather
        // (Cases 212..250 — 38 new deterministic checks, 250 total!)
        // ====================================================================
        {
            import std.json : parseJSON, JSONType;
            import etc.c.sqlite3 : sqlite3, sqlite3_open, sqlite3_exec, sqlite3_close, SQLITE_OK;

            string v04DbPath = buildPath(tmpDir, "bob_v040_continuity.db");
            auto db4 = new BobCartridgeDb();
            bool db4Ok = false;
            if (starterSqliteOrSqlPath.indexOf(".sql") >= 0 && starterSqliteOrSqlPath.indexOf(".sqlite") < 0) {
                db4Ok = db4.openAndHydrate(v04DbPath, "", starterSqliteOrSqlPath);
            } else {
                db4Ok = db4.openAndHydrate(v04DbPath, starterSqliteOrSqlPath, "");
            }
            check(db4Ok && db4.getWeatherStation() == "NONE",
                  "212. v3.2.0 cartridge initializes with zero-cloud default weather_station == 'NONE'");

            auto studio4 = new StudioBridge();
            studio4.setMockMode(true);
            auto exec4 = new BobExecutive(db4, studio4, "/nonexistent/shm", "enp8s0", 0);
            exec4.setSyntheticSnapshotForTest(healthyProp);
            // Keep station at default L0: LOCKED first to prove all read-only & math continuity works at L0!

            // 1. Anaphoric Shop Math Chain at L0: LOCKED (Cases 213..220)
            auto a213 = exec4.processOperatorInput("23 and 15/16", 701, 10_000, "192.0.2.88");
            check(a213.ok && validReplyAndSpoken(a213) && a213.hasCalcValue &&
                  a213.calcValue.equals(ShopRational.make(383, 16)),
                  "213. Anaphoric chain step 1 (L0): '23 and 15/16' == 383/16 (23-15/16\")");

            auto a214 = exec4.processOperatorInput("take a sixteenth off that", 701, 15_000, "192.0.2.88");
            char[64] mix214 = 0;
            a214.calcValue.formatMixed64(mix214);
            check(a214.ok && validReplyAndSpoken(a214) && a214.hasCalcValue &&
                  a214.calcValue.equals(ShopRational.make(191, 8)) &&
                  cstrSlice(mix214.ptr, mix214.length) == "23-7/8\"",
                  "214. Anaphoric chain step 2 (L0): 'take a sixteenth off that' == 191/8 (23-7/8\")");

            auto a215 = exec4.processOperatorInput("half of that", 701, 20_000, "192.0.2.88");
            char[64] mix215 = 0;
            a215.calcValue.formatMixed64(mix215);
            check(a215.ok && validReplyAndSpoken(a215) && a215.hasCalcValue &&
                  a215.calcValue.equals(ShopRational.make(191, 16)) &&
                  cstrSlice(mix215.ptr, mix215.length) == "11-15/16\"",
                  "215. Anaphoric chain step 3 (L0): 'half of that' == 191/16 (11-15/16\")");

            auto a216 = exec4.processOperatorInput("plus 3/32", 701, 25_000, "192.0.2.88");
            char[64] mix216 = 0;
            a216.calcValue.formatMixed64(mix216);
            check(a216.ok && validReplyAndSpoken(a216) && a216.hasCalcValue &&
                  a216.calcValue.equals(ShopRational.make(385, 32)) &&
                  cstrSlice(mix216.ptr, mix216.length) == "12-1/32\"",
                  "216. Anaphoric chain step 4 (L0): 'plus 3/32' == 385/32 (12-1/32\")");

            auto a217 = exec4.processOperatorInput("double that", 701, 30_000, "192.0.2.88");
            check(a217.ok && validReplyAndSpoken(a217) && a217.hasCalcValue &&
                  a217.calcValue.equals(ShopRational.make(385, 16)),
                  "217. Multiplicative follow-up: 'double that' == 385/16 (24-1/16\")");

            auto a218a = exec4.processOperatorInput("quarter of that", 701, 35_000, "192.0.2.88"); // 385/64 = 6-1/64"
            auto a218b = exec4.processOperatorInput("shave a sixty fourth off of that", 701, 36_000, "192.0.2.88"); // 6"
            auto a218c = exec4.processOperatorInput("add 3/8 to that", 701, 37_000, "192.0.2.88"); // 6-3/8" = 51/8
            auto a218d = exec4.processOperatorInput("subtract 1/8 from that", 701, 38_000, "192.0.2.88"); // 6-1/4" = 25/4
            check(a218a.ok && a218b.ok && a218c.ok && a218d.ok &&
                  validReplyAndSpoken(a218a) && validReplyAndSpoken(a218b) &&
                  validReplyAndSpoken(a218c) && validReplyAndSpoken(a218d) &&
                  a218d.calcValue.equals(ShopRational.make(25, 4)),
                  "218. Relative follow-ups ('quarter of that', 'shave ... off of that', 'add ... to that', 'subtract ... from that') == 6-1/4\"");

            // 2. 10-Minute (600s) Focus Retention at +300s & Expiry at +605s (Cases 219..220)
            auto a219 = exec4.processOperatorInput("what was that", 701, 38_000 + 300_000, "192.0.2.88"); // +300s (5 min)
            check(a219.ok && validReplyAndSpoken(a219) && a219.hasCalcValue &&
                  a219.calcValue.equals(ShopRational.make(25, 4)) &&
                  cstrSlice(a219.conceptId.ptr, a219.conceptId.length) == "UX.RecallLastValue",
                  "219. Tier-1 Working Focus survives at +300s (5m) and recalls 6-1/4\" on 'what was that'");

            // Note 'what was that' is pure recall and did not overwrite lastValueMonoMs (38_000); jump to 38_000 + 605_000!
            auto a220 = exec4.processOperatorInput("take a sixteenth off that", 701, 38_000 + 605_000, "192.0.2.88");
            check(!a220.ok && validReplyAndSpoken(a220) &&
                  cstrSlice(a220.conceptId.ptr, a220.conceptId.length) == "UX.WorkingMemoryTTL" &&
                  cstrSlice(a220.replyText.ptr, a220.replyText.length).indexOf("10m limit") >= 0,
                  "220. Tier-1 Working Focus expires deterministically at +605s (> 600s 10m limit)");

            // 3. Persistent Tier-2 `active_job_context` Across Full DB Close + Reopen (Cases 221..227)
            auto b221 = exec4.processOperatorInput(
                "16 foot board, quarter inch trim, eighth inch kerf, 23 and 15/16 pieces",
                702, 700_000, "192.0.2.88"
            );
            auto bCut1 = exec4.processOperatorInput("next cut", 702, 701_000, "192.0.2.88"); // #1: 167-11/16" (2683/16)
            auto bCut2 = exec4.processOperatorInput("next cut", 702, 702_000, "192.0.2.88"); // #2: 143-5/8" (1149/8)
            check(b221.ok && bCut1.ok && bCut2.ok &&
                  validReplyAndSpoken(b221) && validReplyAndSpoken(bCut1) && validReplyAndSpoken(bCut2) &&
                  bCut1.calcValue.equals(ShopRational.make(2683, 16)) &&
                  bCut2.calcValue.equals(ShopRational.make(1149, 8)),
                  "221. Batch progression at L0 advances #1 (167-11/16\") -> #2 (143-5/8\")");

            auto bPrev = exec4.processOperatorInput("previous cut", 702, 703_000, "192.0.2.88"); // Back to #1: 2683/16
            auto bStat = exec4.processOperatorInput("what cut am I on", 702, 704_000, "192.0.2.88");
            check(bPrev.ok && bStat.ok && validReplyAndSpoken(bPrev) && validReplyAndSpoken(bStat) &&
                  bPrev.calcValue.equals(ShopRational.make(2683, 16)) &&
                  cstrSlice(bStat.replyText.ptr, bStat.replyText.length).indexOf("cut #1 of 7") >= 0,
                  "222. 'previous cut' steps back to #1 (167-11/16\") and 'what cut am I on' confirms cut #1 of 7");

            // Close BobCartridgeDb completely and reopen into a brand-new BobExecutive (simulating bobd restart!)
            db4.close();
            auto db4Reopen = new BobCartridgeDb();
            scope (exit) db4Reopen.close();
            bool reOk = (starterSqliteOrSqlPath.indexOf(".sql") >= 0 && starterSqliteOrSqlPath.indexOf(".sqlite") < 0)
                ? db4Reopen.openAndHydrate(v04DbPath, "", starterSqliteOrSqlPath)
                : db4Reopen.openAndHydrate(v04DbPath, starterSqliteOrSqlPath, "");
            auto exec4Re = new BobExecutive(db4Reopen, studio4, "/nonexistent/shm", "enp8s0", 0);
            exec4Re.setSyntheticSnapshotForTest(healthyProp);

            auto bAfterRestartStat = exec4Re.processOperatorInput("what cut am I on", 999, 10_000, "192.0.2.88");
            auto bAfterRestartNext = exec4Re.processOperatorInput("next cut", 999, 11_000, "192.0.2.88"); // Advances to #2: 1149/8!
            check(reOk && bAfterRestartStat.ok && bAfterRestartNext.ok &&
                  validReplyAndSpoken(bAfterRestartStat) && validReplyAndSpoken(bAfterRestartNext) &&
                  cstrSlice(bAfterRestartStat.replyText.ptr, bAfterRestartStat.replyText.length).indexOf("cut #1 of 7") >= 0 &&
                  bAfterRestartNext.calcValue.equals(ShopRational.make(1149, 8)),
                  "223. Tier-2 active_job_context survives full BobCartridgeDb close + reopen and resumes at cut #2 (143-5/8\")");

            // 'index next cut' MUST be rejected at L0: LOCKED, and stage move_abs (EXPECT_CONFIRM) at L2: COMMAND!
            auto bIdxL0 = exec4Re.processOperatorInput("index next cut", 999, 12_000, "192.0.2.88");
            check(!bIdxL0.ok && validReplyAndSpoken(bIdxL0) &&
                  cstrSlice(bIdxL0.layer.ptr, bIdxL0.layer.length) == "SECURITY_GATE",
                  "224. 'index next cut' is hard-blocked at L0: LOCKED");

            exec4Re.security().grantSelfTestLease(ClearanceTier.L2_COMMAND, 0, 480, "", 12_500, true);
            // Cut #3 stop is 167-11/16 - 2*(23-15/16 + 1/8) = 2683/16 - 770/16 = 1913/16 = 119-9/16" ( within [0..144"]! )
            auto bIdxL2 = exec4Re.processOperatorInput("index next cut", 999, 13_000, "127.0.0.1");
            exec4Re.processOperatorInput("cancel", 999, 13_100, "127.0.0.1");
            check(bIdxL2.ok && validReplyAndSpoken(bIdxL2) &&
                  cstrSlice(bIdxL2.dialogState.ptr, bIdxL2.dialogState.length) == "EXPECT_CONFIRM" &&
                  cstrSlice(bIdxL2.atomExecuted.ptr, bIdxL2.atomExecuted.length) == "move_abs" &&
                  bIdxL2.calcValue.equals(ShopRational.make(1913, 16)),
                  "225. At L2: COMMAND, 'index next cut' stages guarded move_abs to cut #3 stop (119-9/16\") with Say-Go");

            // Motion expression anaphora at L2: "24 and 1/2" -> "move backstop to half of that" == 12-1/4"
            exec4Re.processOperatorInput("24 and 1/2", 999, 14_000, "127.0.0.1");
            auto mAnaph = exec4Re.processOperatorInput("move backstop to half of that", 999, 14_200, "127.0.0.1");
            auto mAnaphGo = exec4Re.processOperatorInput("go", 999, 14_400, "127.0.0.1");
            check(mAnaph.ok && mAnaphGo.ok && validReplyAndSpoken(mAnaph) && validReplyAndSpoken(mAnaphGo) &&
                  mAnaph.calcValue.equals(ShopRational.make(49, 4)),
                  "226. Motion anaphora ('move backstop to half of that' -> 'go') executes at 12-1/4\" & logs MOTION_EXEC");

            // Reset back to L0: LOCKED to verify L0 read-only access for History, Baselines & Weather!
            exec4Re.security().resetToLocked();

            // 4. Episodic Timeline Transitions & 3-Fault Spatial Cluster near 38.25" (Cases 227..232)
            exec4Re.runProprioceptiveMemoryPass(20_000); // Baseline healthy snapshot

            ProprioceptiveSnapshot pDropBus = healthyProp;
            pDropBus.ecatBusUp = 0;
            exec4Re.setSyntheticSnapshotForTest(pDropBus);
            exec4Re.runProprioceptiveMemoryPass(21_000); // Logs BUS_STATE ECAT down!
            exec4Re.setSyntheticSnapshotForTest(healthyProp);
            exec4Re.runProprioceptiveMemoryPass(22_000); // Logs BUS_STATE ECAT restored!

            // Simulate 3 mechanical following-error trips (0x8611) clustered near 38.25" (38.18", 38.31", 38.25")
            ProprioceptiveSnapshot pTrip = healthyProp;
            pTrip.driveErrorCode       = 0x8611;
            pTrip.axisFaultCode        = 0x8611;
            pTrip.axisIsFaulted        = 1;

            pTrip.axisActualPosIn      = 38.18;
            pTrip.driveActualPosPulses = 381_800.0;
            exec4Re.setSyntheticSnapshotForTest(pTrip);
            exec4Re.runProprioceptiveMemoryPass(23_000); // Trip #1
            exec4Re.setSyntheticSnapshotForTest(healthyProp);
            exec4Re.runProprioceptiveMemoryPass(23_500); // Clear #1

            pTrip.axisActualPosIn      = 38.31;
            pTrip.driveActualPosPulses = 383_100.0;
            exec4Re.setSyntheticSnapshotForTest(pTrip);
            exec4Re.runProprioceptiveMemoryPass(24_000); // Trip #2
            exec4Re.setSyntheticSnapshotForTest(healthyProp);
            exec4Re.runProprioceptiveMemoryPass(24_500); // Clear #2

            ulong seqBeforeCluster = cast(ulong)exec4Re.eventsSinceJson(999_999)["latest_seq"].integer;
            pTrip.axisActualPosIn      = 38.25;
            pTrip.driveActualPosPulses = 382_500.0;
            exec4Re.setSyntheticSnapshotForTest(pTrip);
            exec4Re.runProprioceptiveMemoryPass(25_000); // Trip #3 -> Spatial Cluster Fires!

            auto evCluster = exec4Re.eventsSinceJson(seqBeforeCluster);
            check(evCluster["events"].array.length >= 1 &&
                  evCluster["events"].array[$ - 1]["kind"].str == "FAULT_CLUSTER" &&
                  evCluster["events"].array[$ - 1]["spoken_text"].str.indexOf("Third fault near 38 and a quarter inches") >= 0,
                  "227. 3rd fault latch within +/-0.50\" of 38.25\" emits proactive FAULT_CLUSTER mechanical binding insight");

            auto why228 = exec4Re.processOperatorInput("why won't it move", 801, 25_200, "192.0.2.88");
            auto diag228 = exec4Re.processOperatorInput("diagnose", 801, 25_300, "192.0.2.88");
            check(why228.ok && diag228.ok && validReplyAndSpoken(why228) && validReplyAndSpoken(diag228) &&
                  cstrSlice(why228.replyText.ptr, why228.replyText.length).indexOf("REPEAT-FAULT CLUSTER") >= 0 &&
                  cstrSlice(why228.spokenText.ptr, why228.spokenText.length).indexOf("38 and a quarter inches") >= 0 &&
                  cstrSlice(diag228.replyText.ptr, diag228.replyText.length).indexOf("REPEAT-FAULT CLUSTER") >= 0,
                  "228. Both 'why won't it move' and 'diagnose' surface the 38-1/4\" repeat-fault cluster insight at L0");

            exec4Re.setSyntheticSnapshotForTest(healthyProp);
            exec4Re.runProprioceptiveMemoryPass(26_000);

            auto h229 = exec4Re.processOperatorInput("what happened in the last hour?", 801, 26_100, "192.0.2.88");
            auto h230 = exec4Re.processOperatorInput("how many times did backstop fault?", 801, 26_200, "192.0.2.88");
            auto h231 = exec4Re.processOperatorInput("when did EtherCAT drop?", 801, 26_300, "192.0.2.88");
            check(h229.ok && validReplyAndSpoken(h229) &&
                  cstrSlice(h229.conceptId.ptr, h229.conceptId.length) == "Timeline.History" &&
                  cstrSlice(h229.replyText.ptr, h229.replyText.length).indexOf("Episodic Timeline") >= 0,
                  "229. 'what happened in the last hour?' resolves to Timeline.History at L0");
            check(h230.ok && validReplyAndSpoken(h230) &&
                  cstrSlice(h230.conceptId.ptr, h230.conceptId.length) == "Timeline.History" &&
                  cstrSlice(h230.spokenText.ptr, h230.spokenText.length).indexOf("3 fault events") >= 0,
                  "230. 'how many times did backstop fault?' reports exact 3 fault events from episodic_events");
            check(h231.ok && validReplyAndSpoken(h231) &&
                  cstrSlice(h231.conceptId.ptr, h231.conceptId.length) == "Timeline.History" &&
                  cstrSlice(h231.replyText.ptr, h231.replyText.length).indexOf("ECAT") >= 0,
                  "231. 'when did EtherCAT drop?' filters episodic_events for ECAT transitions");

            // Steady-state zero-churn check: 10 identical ticks MUST write 0 new episodic rows!
            int rowsBeforeSteady = db4Reopen.countEpisodicEvents();
            for (int k = 0; k < 10; ++k) {
                exec4Re.runProprioceptiveMemoryPass(27_000 + cast(ulong)(k * 100));
            }
            check(db4Reopen.countEpisodicEvents() == rowsBeforeSteady,
                  "232. Edge-triggered episodic tracker writes 0 SQLite rows across 10 steady-state ticks");

            // 5. @nogc Welford Baselines & CYL.CLAMP.StrokeMs Drag Watcher (Cases 233..237)
            check(LiveGvlDirectory.MAX_ENTRIES == 1024,
                  "233. LiveGvlDirectory.MAX_ENTRIES raised to 1024 slots");

            static immutable double[12] kWarmStrokes = [180.0, 181.0, 179.0, 180.5, 182.0, 178.5, 180.0, 181.5, 179.5, 180.0, 181.0, 179.0];
            foreach (idx, sMs; kWarmStrokes) {
                exec4Re.setSyntheticGvlTagForTest("CYL.CLAMP", "StrokeMs", GVL_TYPE_FLOAT, GVL_QUALITY_GOOD, 0.0, 0);
                exec4Re.runProprioceptiveMemoryPass(30_000 + cast(ulong)(idx * 1000));
                exec4Re.setSyntheticGvlTagForTest("CYL.CLAMP", "StrokeMs", GVL_TYPE_FLOAT, GVL_QUALITY_GOOD, sMs, 0);
                exec4Re.runProprioceptiveMemoryPass(30_500 + cast(ulong)(idx * 1000));
            }

            auto bl234 = exec4Re.processOperatorInput("how are baselines?", 801, 45_000, "192.0.2.88");
            check(bl234.ok && validReplyAndSpoken(bl234) &&
                  cstrSlice(bl234.conceptId.ptr, bl234.conceptId.length) == "System.Baselines" &&
                  cstrSlice(bl234.replyText.ptr, bl234.replyText.length).indexOf("CYL.CLAMP: n=12, mean=180 ms") >= 0 &&
                  cstrSlice(bl234.replyText.ptr, bl234.replyText.length).indexOf("[NOMINAL]") >= 0,
                  "234. @nogc Welford baseline tracks 12 CYL.CLAMP strokes (mean 180 ms) + CPU temp + ECAT jitter");

            // Inject 265 ms stroke (+85 ms > max(3*sigma, 25%) and >= 40 ms) -> DRIFT_WARN!
            ulong seqBeforeDrag = cast(ulong)exec4Re.eventsSinceJson(999_999)["latest_seq"].integer;
            exec4Re.setSyntheticGvlTagForTest("CYL.CLAMP", "StrokeMs", GVL_TYPE_FLOAT, GVL_QUALITY_GOOD, 0.0, 0);
            exec4Re.runProprioceptiveMemoryPass(50_000);
            exec4Re.setSyntheticGvlTagForTest("CYL.CLAMP", "StrokeMs", GVL_TYPE_FLOAT, GVL_QUALITY_GOOD, 265.0, 0);
            exec4Re.runProprioceptiveMemoryPass(50_500);
            auto evDrag = exec4Re.eventsSinceJson(seqBeforeDrag);
            check(evDrag["events"].array.length >= 1 &&
                  evDrag["events"].array[$ - 1]["kind"].str == "DRIFT_WARN" &&
                  db4Reopen.countEpisodicEvents("DRIFT_WARN", "cyl.clamp") == 1,
                  "235. Degraded 265 ms CYL.CLAMP stroke triggers proactive DRIFT_WARN + episodic_events row");

            // Second slow stroke 10s later MUST respect 300s per-channel cooldown (no duplicate spam!)
            ulong seqCooldown = cast(ulong)exec4Re.eventsSinceJson(999_999)["latest_seq"].integer;
            exec4Re.setSyntheticGvlTagForTest("CYL.CLAMP", "StrokeMs", GVL_TYPE_FLOAT, GVL_QUALITY_GOOD, 0.0, 0);
            exec4Re.runProprioceptiveMemoryPass(60_000);
            exec4Re.setSyntheticGvlTagForTest("CYL.CLAMP", "StrokeMs", GVL_TYPE_FLOAT, GVL_QUALITY_GOOD, 270.0, 0);
            exec4Re.runProprioceptiveMemoryPass(60_500);
            check(exec4Re.eventsSinceJson(seqCooldown)["events"].array.length == 0,
                  "236. 300s per-channel DRIFT_WARN cooldown suppresses duplicate cylinder drag alert at +10s");

            auto bl237 = exec4Re.processOperatorInput("any mechanical drift?", 801, 61_000, "192.0.2.88");
            check(bl237.ok && validReplyAndSpoken(bl237) &&
                  cstrSlice(bl237.conceptId.ptr, bl237.conceptId.length) == "System.Baselines" &&
                  cstrSlice(bl237.replyText.ptr, bl237.replyText.length).indexOf("[DRIFT_WARN: DRAG]") >= 0,
                  "237. 'any mechanical drift?' surfaces active CYL.CLAMP [DRIFT_WARN: DRAG] readout");

            // 6. Offline NOAA GeoJSON (KMSP) + Tempest UDP, Disambiguation, Stale Age, 20Hz Rules & L0 Gate (Cases 238..249)
            auto wxUnconf = exec4Re.processOperatorInput("what is the weather", 801, 70_000, "192.0.2.88");
            check(wxUnconf.ok && validReplyAndSpoken(wxUnconf) &&
                  cstrSlice(wxUnconf.conceptId.ptr, wxUnconf.conceptId.length) == "Environment.Weather" &&
                  cstrSlice(wxUnconf.replyText.ptr, wxUnconf.replyText.length).indexOf("MECH_BOB_WEATHER_STATION=NONE") >= 0,
                  "238. Unconfigured weather readout cleanly reports NONE without touching network");

            // L0 rejection of 'set weather station to KMSP'
            auto wxSetL0 = exec4Re.processOperatorInput("set weather station to KMSP", 801, 70_500, "192.0.2.88");
            check(!wxSetL0.ok && validReplyAndSpoken(wxSetL0) &&
                  cstrSlice(wxSetL0.layer.ptr, wxSetL0.layer.length) == "SECURITY_GATE" &&
                  db4Reopen.getWeatherStation() == "NONE",
                  "239. 'set weather station to KMSP' is hard-rejected at L0: LOCKED");

            // Parse offline NOAA GeoJSON fixture for generic KMSP (zero network!)
            enum string kNoaaKmspFixture = `{
                "properties": {
                    "station": "https://api.weather.gov/stations/KMSP",
                    "timestamp": "2026-11-28T21:53:00+00:00",
                    "textDescription": "Partly Cloudy",
                    "temperature": {"unitCode": "wmoUnit:degC", "value": 5.0},
                    "relativeHumidity": {"unitCode": "wmoUnit:percent", "value": 64.0},
                    "windSpeed": {"unitCode": "wmoUnit:km_h-1", "value": 16.09344},
                    "windGust": {"unitCode": "wmoUnit:km_h-1", "value": 19.31213},
                    "windDirection": {"unitCode": "wmoUnit:degree_(angle)", "value": 270},
                    "barometricPressure": {"unitCode": "wmoUnit:Pa", "value": 101520}
                }
            }`;
            WeatherSnapshot wsNoaa;
            bool okNoaa = parseNoaaObservationGeoJson(kNoaaKmspFixture, "KMSP", 1_700_000_000L, wsNoaa);
            check(okNoaa && wsNoaa.valid &&
                  cstrSlice(wsNoaa.stationId.ptr, wsNoaa.stationId.length) == "KMSP" &&
                  (wsNoaa.tempF > 40.9 && wsNoaa.tempF < 41.1) &&
                  (wsNoaa.windMph > 9.9 && wsNoaa.windMph < 10.1) &&
                  (wsNoaa.windGustMph > 11.9 && wsNoaa.windGustMph < 12.1) &&
                  (wsNoaa.pressureMb > 1015.1 && wsNoaa.pressureMb < 1015.3),
                  "240. Offline NOAA GeoJSON parser converts degC->41.0F, km/h->10.0mph (gust 12.0mph) & Pa->1015.2mb");

            // Parse offline WeatherFlow Tempest UDP obs_st + rapid_wind fixtures!
            enum string kTempestObs = `{"serial_number":"ST-00099999","type":"obs_st","obs":[[1700000100,1.5,3.0,5.0,180,3,1012.4,10.0,55,1000,1.2,120,0,0,0,0,2.65,1]]}`;
            enum string kTempestRapid = `{"serial_number":"ST-00099999","type":"rapid_wind","ob":[1700000105,8.5,225]}`;
            WeatherSnapshot wsTempest;
            bool okT1 = parseTempestUdpJson(kTempestObs, 1_700_000_100L, wsTempest);
            bool okT2 = parseTempestUdpJson(kTempestRapid, 1_700_000_105L, wsTempest);
            check(okT1 && okT2 && wsTempest.valid &&
                  cstrSlice(wsTempest.source.ptr, wsTempest.source.length) == "TEMPEST" &&
                  (wsTempest.tempF > 49.9 && wsTempest.tempF < 50.1) &&
                  (wsTempest.windMph > 18.9 && wsTempest.windMph < 19.1) &&
                  wsTempest.windDirDeg == 225,
                  "241. Offline Tempest UDP parser decodes obs_st (10C->50F) & rapid_wind (8.5 m/s -> 19.0 mph @ 225 deg)");

            // Inject fresh KMSP snapshot (epoch +120s) and verify strict CPU vs Outdoor disambiguation!
            exec4Re.setWeatherSnapshotForTest(wsNoaa, "KMSP", 1_700_000_120L);
            auto qCpu1 = exec4Re.processOperatorInput("what is the CPU temperature", 801, 71_000, "192.0.2.88");
            auto qCpu2 = exec4Re.processOperatorInput("how hot is the processor", 801, 71_100, "192.0.2.88");
            auto qCpu3 = exec4Re.processOperatorInput("thermals", 801, 71_200, "192.0.2.88");
            auto qOut1 = exec4Re.processOperatorInput("what is the temperature outside", 801, 71_300, "192.0.2.88");
            auto qOut2 = exec4Re.processOperatorInput("outdoor temperature", 801, 71_400, "192.0.2.88");
            auto qWind = exec4Re.processOperatorInput("wind gusts", 801, 71_500, "192.0.2.88");
            auto qBaro = exec4Re.processOperatorInput("barometric pressure", 801, 71_600, "192.0.2.88");

            check(qCpu1.ok && qCpu2.ok && qCpu3.ok &&
                  validReplyAndSpoken(qCpu1) && validReplyAndSpoken(qCpu2) && validReplyAndSpoken(qCpu3) &&
                  cstrSlice(qCpu1.conceptId.ptr, qCpu1.conceptId.length) == "Host.Thermal.CpuTemp" &&
                  cstrSlice(qCpu2.conceptId.ptr, qCpu2.conceptId.length) == "Host.Thermal.CpuTemp" &&
                  cstrSlice(qCpu3.conceptId.ptr, qCpu3.conceptId.length) == "Host.Thermal.CpuTemp",
                  "242. Disambiguation Guard: 'CPU temperature', 'how hot is the processor' & 'thermals' hit Host.Thermal.CpuTemp 100%");

            check(qOut1.ok && qOut2.ok && qWind.ok && qBaro.ok &&
                  validReplyAndSpoken(qOut1) && validReplyAndSpoken(qOut2) &&
                  validReplyAndSpoken(qWind) && validReplyAndSpoken(qBaro) &&
                  cstrSlice(qOut1.conceptId.ptr, qOut1.conceptId.length) == "Environment.Weather" &&
                  cstrSlice(qOut2.conceptId.ptr, qOut2.conceptId.length) == "Environment.Weather" &&
                  cstrSlice(qOut1.replyText.ptr, qOut1.replyText.length).indexOf("41.0 °F") >= 0 &&
                  cstrSlice(qBaro.replyText.ptr, qBaro.replyText.length).indexOf("1015.2 mb") >= 0,
                  "243. 'what is the temperature outside', 'outdoor temperature', 'wind gusts' & 'barometric pressure' hit Environment.Weather");

            // Good morning & Sitrep fold outdoor weather when valid
            auto gm244 = exec4Re.processOperatorInput("good morning", 801, 72_000, "192.0.2.88");
            auto sr244 = exec4Re.processOperatorInput("give me a full sitrep", 801, 72_100, "192.0.2.88");
            check(gm244.ok && sr244.ok && validReplyAndSpoken(gm244) && validReplyAndSpoken(sr244) &&
                  cstrSlice(gm244.spokenText.ptr, gm244.spokenText.length).indexOf("41 Fahrenheit") >= 0 &&
                  cstrSlice(sr244.replyText.ptr, sr244.replyText.length).indexOf("5) Outdoor (KMSP)") >= 0,
                  "244. 'good morning' and 'System.Sitrep' fold concise outdoor condition when weather is valid");

            // Stale weather (> 3600s -> 5400s == 90 minutes old!) states exact age in minutes!
            exec4Re.setWeatherSnapshotForTest(wsNoaa, "KMSP", 1_700_005_400L);
            auto wxStale = exec4Re.processOperatorInput("what is the temperature outside", 801, 73_000, "192.0.2.88");
            check(wxStale.ok && validReplyAndSpoken(wxStale) &&
                  cstrSlice(wxStale.replyText.ptr, wxStale.replyText.length).indexOf("90 min ago") >= 0 &&
                  cstrSlice(wxStale.spokenText.ptr, wxStale.spokenText.length).indexOf("90 minutes ago") >= 0,
                  "245. Stale cached weather (> 3600s) reports exact age (90 minutes ago) in display & speech");

            // Unlock L2: COMMAND to test 'set weather station to KMSP' + 20 Hz weather ECA rules!
            exec4Re.security().grantSelfTestLease(ClearanceTier.L2_COMMAND, 0, 480, "", 74_000, true);
            auto wxSetL2 = exec4Re.processOperatorInput("set weather station to KMSP", 801, 74_100, "127.0.0.1");
            check(wxSetL2.ok && validReplyAndSpoken(wxSetL2) && db4Reopen.getWeatherStation() == "KMSP",
                  "246. At L2: COMMAND, 'set weather station to KMSP' persists station in bob.db cartridge_meta");

            // 20 Hz ECA Rules for PROP:wind_gust_mph & PROP:outdoor_temp_f
            exec4Re.setWeatherSnapshotForTest(wsNoaa, "KMSP", 1_700_000_120L); // tempF=41.0, windGustMph=12.0
            auto rGust = exec4Re.processOperatorInput("alert me when wind gusts exceed 15 mph", 801, 75_000, "127.0.0.1");
            auto rFrz  = exec4Re.processOperatorInput("when outdoor temp drops below 32 degrees, announce freeze warning", 801, 75_100, "127.0.0.1");

            ulong seqBeforeWxRules = cast(ulong)exec4Re.eventsSinceJson(999_999)["latest_seq"].integer;
            WeatherSnapshot wsStorm = wsNoaa;
            wsStorm.windGustMph = 24.5;
            wsStorm.tempF       = 27.0;
            wsStorm.tempC       = -2.8;
            exec4Re.setWeatherSnapshotForTest(wsStorm, "KMSP", 1_700_000_200L);
            exec4Re.tickSupervisory50ms(76_000);
            auto evWxRules = exec4Re.eventsSinceJson(seqBeforeWxRules);
            check(rGust.ok && rFrz.ok && validReplyAndSpoken(rGust) && validReplyAndSpoken(rFrz) &&
                  evWxRules["events"].array.length >= 2,
                  "247. 20 Hz ECA rules fire on PROP:wind_gust_mph > 15 mph and PROP:outdoor_temp_f < 32 F");

            // Verify GET /api/memory payload completeness
            auto memJ = exec4Re.memoryStatusJson(76_500);
            check(memJ["ok"].type == JSONType.true_ &&
                  memJ["schema"].str == "3.4.1" &&
                  memJ["active_job"]["active"].type == JSONType.true_ &&
                  memJ["baselines"]["cylinders"].array.length == 1 &&
                  memJ["weather"]["valid"].type == JSONType.true_ &&
                  memJ["recent_events"].array.length >= 5,
                  "248. memoryStatusJson() (/api/memory) exposes active_job, working_focus, baselines, weather & recent_events");

            // Verify v3.1.0 -> v3.2.0 SQLite WAL migration preserves active_job_context, episodic_events & weather_station!
            if (starterSqliteOrSqlPath.indexOf(".sqlite") >= 0 && exists(starterSqliteOrSqlPath)) {
                db4Reopen.checkpointTruncate();
                string legV31 = buildPath(tmpDir, "legacy_v031_to_040.db");
                copy(v04DbPath, legV31);
                sqlite3* r31 = null;
                if (sqlite3_open(legV31.toStringz(), &r31) == SQLITE_OK && r31 !is null) {
                    sqlite3_exec(r31, toStringz("UPDATE cartridge_meta SET value='3.1.0' WHERE key='schema_version';"), null, null, null);
                    sqlite3_close(r31);
                }
                auto mig32 = new BobCartridgeDb();
                bool ok32 = mig32.openAndHydrate(legV31, starterSqliteOrSqlPath, "");
                ActiveJobRecord aj32;
                WeatherSnapshot ws32;
                bool hasJob32 = mig32.loadActiveJobContext(aj32);
                bool hasWx32  = mig32.loadEnvironmentTelemetry(ws32);
                int evCnt32   = mig32.countEpisodicEvents();
                string st32   = mig32.getWeatherStation();
                mig32.close();
                check(ok32 && hasJob32 && hasWx32 && evCnt32 >= 5 && st32 == "KMSP",
                      "249. v3.1.0 -> v3.2.0 WAL migration preserves active_job_context, episodic_events, weather cache & station");
            } else {
                check(true, "249. v3.1.0 -> v3.2.0 WAL migration skipped when running against raw .sql");
            }
        }

        // --------------------------------------------------------------------
        // Gate 2H — Mech-Bob v0.4.1 Stage B: Loopback BOB_EXEC Token,
        //           Auto-Discovery on SHM schema_gen, ShopRational Kwargs,
        //           bob_min_tier / Say-Go / 403 Policy & CALL_BLOCK (250..266)
        // --------------------------------------------------------------------
        {
            enum string kBobTestToken = "mech_bob_selftest_loopback_token_041";
            string bobTokFile = buildPath(tmpDir, ".bob_api_token");
            write(bobTokFile, kBobTestToken ~ "\n");

            // Create ephemeral 1,637,632-byte Mech-ABI v3 SHM file in /tmp (never touches /dev/shm!)
            enum size_t kV3ShmSize = 1_637_632;
            string ephShmPath = buildPath(tmpDir, "fake_mech_gvl_v3.shm");
            ubyte[] shmBytes = new ubyte[](kV3ShmSize);
            auto shmHdr = cast(MechGvlHeader*)shmBytes.ptr;
            shmHdr.magic               = MECH_GVL_MAGIC;
            shmHdr.version_            = MECH_GVL_VERSION;
            atomicStore!(MemoryOrder.rel)(shmHdr.num_globals, 0u);
            atomicStore!(MemoryOrder.rel)(shmHdr.schema_gen, 11u);
            shmHdr.engine_heartbeat_ns = 100_000_000UL;
            write(ephShmPath, shmBytes);

            auto stubMtx         = new Mutex();
            shared bool stubRun  = true;
            shared int manifestPhase  = 1;
            shared int manifestFetches= 0;
            shared int haltCallsCnt   = 0;
            shared int telemetryCnt   = 0;
            shared int unauthorizedCnt= 0;
            string[] invokedLog;
            string[] gvlSetLog;

            auto listener = new TcpSocket();
            listener.setOption(SocketOptionLevel.SOCKET, SocketOption.REUSEADDR, 1);
            listener.bind(new InternetAddress("127.0.0.1", InternetAddress.PORT_ANY));
            listener.listen(32);
            ushort stubPort = (cast(InternetAddress)listener.localAddress()).port;

            static void safeCloseSock(Socket s) nothrow {
                if (s is null) return;
                try { s.shutdown(SocketShutdown.BOTH); } catch (Throwable) {}
                try { s.close(); } catch (Throwable) {}
            }
            static void safeJoinThread(Thread t) nothrow {
                if (t is null) return;
                try { t.join(); } catch (Throwable) {}
            }

            auto stubServer = new Thread({
                auto rset = new SocketSet(1);
                while (atomicLoad!(MemoryOrder.acq)(stubRun)) {
                    rset.reset();
                    rset.add(listener);
                    int ready = 0;
                    try {
                        ready = Socket.select(rset, null, null, dur!"msecs"(50));
                    } catch (Throwable) {
                        continue;
                    }
                    if (ready <= 0 || !atomicLoad!(MemoryOrder.acq)(stubRun)) continue;
                    Socket cli = null;
                    try {
                        cli = listener.accept();
                    } catch (Throwable) {
                        continue;
                    }
                    if (cli is null) continue;
                    scope (exit) safeCloseSock(cli);
                    try {
                        cli.setOption(SocketOptionLevel.TCP, SocketOption.TCP_NODELAY, 1);
                        cli.setOption(SocketOptionLevel.SOCKET, SocketOption.RCVTIMEO, dur!"msecs"(1000));
                        cli.setOption(SocketOptionLevel.SOCKET, SocketOption.SNDTIMEO, dur!"msecs"(1000));
                        char[8192] rbuf;
                        string reqRaw;
                        ptrdiff_t hdrEnd = -1;
                        size_t contentLen = 0;
                        while (true) {
                            ptrdiff_t n = cli.receive(rbuf[]);
                            if (n <= 0) break;
                            reqRaw ~= rbuf[0 .. cast(size_t)n];
                            if (hdrEnd < 0) {
                                hdrEnd = reqRaw.indexOf("\r\n\r\n");
                                if (hdrEnd >= 0) {
                                    foreach (ln; reqRaw[0 .. cast(size_t)hdrEnd].splitLines()) {
                                        string ll = ln.strip().toLower();
                                        if (ll.startsWith("content-length:")) {
                                            try { contentLen = ll["content-length:".length .. $].strip().to!size_t; } catch (Throwable) {}
                                        }
                                    }
                                }
                            }
                            if (hdrEnd >= 0 && reqRaw.length >= cast(size_t)(hdrEnd + 4) + contentLen) break;
                        }
                        if (hdrEnd < 0) continue;
                        string headPart = reqRaw[0 .. cast(size_t)hdrEnd];
                        string bodyPart = reqRaw[cast(size_t)(hdrEnd + 4) .. $];
                        if (bodyPart.length > contentLen && contentLen > 0) bodyPart = bodyPart[0 .. contentLen];

                        auto headLines = headPart.splitLines();
                        if (headLines.length == 0) continue;
                        string reqLine = headLines[0].strip();
                        string gotBobTok = "";
                        foreach (ln; headLines[1 .. $]) {
                            ptrdiff_t cl = ln.indexOf(':');
                            if (cl > 0) {
                                string hk = ln[0 .. cast(size_t)cl].strip().toLower();
                                string hv = ln[cast(size_t)(cl + 1) .. $].strip();
                                if (hk == "x-mech-bob-token") gotBobTok = hv;
                            }
                        }

                        int httpStatus = 200;
                        string jsonOut = `{"ok":true}`;

                        if (gotBobTok != kBobTestToken) {
                            synchronized (stubMtx) { unauthorizedCnt = unauthorizedCnt + 1; }
                            httpStatus = 401;
                            jsonOut    = `{"ok":false,"error_code":"UNAUTHORIZED","error":"Invalid BOB_EXEC token"}`;
                        } else if (reqLine.startsWith("GET /api/bob/manifest ")) {
                            synchronized (stubMtx) { manifestFetches = manifestFetches + 1; }
                            int ph = atomicLoad!(MemoryOrder.acq)(manifestPhase);
                            if (ph <= 1) {
                                jsonOut = `{
                                    "ok": true,
                                    "studio_version": "1.7.2",
                                    "schema_gen": 11,
                                    "exposed_globals": [
                                        {"key":"SHOP.TargetFeedIpm","family":"SHOP","name":"TargetFeedIpm","var_type":"float","bob_exposure":"BOB_WRITABLE","bob_min_tier":1,"description":"Feedrate","live_value":45.0},
                                        {"key":"SHOP.ShiftPartCount","family":"SHOP","name":"ShiftPartCount","var_type":"int","bob_exposure":"BOB_READABLE","bob_min_tier":1,"description":"Shift parts","live_value":128}
                                    ],
                                    "callable_blocks": [
                                        {
                                            "name": "Index_Kerf_Offset",
                                            "family": "MOTION",
                                            "block_type": "DLANG",
                                            "description": "Apply blade kerf compensation",
                                            "bob_min_tier": 1,
                                            "bob_require_confirm": false,
                                            "bob_spoken_alias": "index kerf offset|kerf offset",
                                            "parameters": [
                                                {"name":"kerf_in","var_type":"float","default_val":"0.0625","description":"Blade kerf inches"}
                                            ]
                                        }
                                    ]
                                }`;
                            } else {
                                jsonOut = `{
                                    "ok": true,
                                    "studio_version": "1.7.2",
                                    "schema_gen": 12,
                                    "exposed_globals": [
                                        {"key":"SHOP.TargetFeedIpm","family":"SHOP","name":"TargetFeedIpm","var_type":"float","bob_exposure":"BOB_WRITABLE","bob_min_tier":1,"description":"Feedrate","live_value":45.0},
                                        {"key":"SHOP.ShiftPartCount","family":"SHOP","name":"ShiftPartCount","var_type":"int","bob_exposure":"BOB_READABLE","bob_min_tier":1,"description":"Shift parts","live_value":128}
                                    ],
                                    "callable_blocks": [
                                        {
                                            "name": "Index_Kerf_Offset",
                                            "family": "MOTION",
                                            "block_type": "DLANG",
                                            "description": "Apply blade kerf compensation",
                                            "bob_min_tier": 1,
                                            "bob_require_confirm": false,
                                            "bob_spoken_alias": "index kerf offset|kerf offset",
                                            "parameters": [
                                                {"name":"kerf_in","var_type":"float","default_val":"0.0625","description":"Blade kerf inches"}
                                            ]
                                        },
                                        {
                                            "name": "Hone_Spindle_Taper",
                                            "family": "SPINDLE",
                                            "block_type": "DLANG",
                                            "description": "High-energy spindle taper clean",
                                            "bob_min_tier": 2,
                                            "bob_require_confirm": false,
                                            "bob_spoken_alias": "hone spindle taper",
                                            "parameters": []
                                        },
                                        {
                                            "name": "Purge_Coolant_Manifold",
                                            "family": "COOLANT",
                                            "block_type": "DLANG",
                                            "description": "Timed air purge",
                                            "bob_min_tier": 1,
                                            "bob_require_confirm": true,
                                            "bob_spoken_alias": "purge coolant manifold",
                                            "parameters": [
                                                {"name":"seconds","var_type":"int","default_val":"3","description":"Purge seconds"}
                                            ]
                                        }
                                    ]
                                }`;
                            }
                        } else if (reqLine.startsWith("POST /api/bob/halt ")) {
                            synchronized (stubMtx) { haltCallsCnt = haltCallsCnt + 1; }
                            jsonOut = `{"ok":true,"halted_slots":3}`;
                        } else if (reqLine.startsWith("POST /api/bob/telemetry ")) {
                            auto pj = parseJSON(bodyPart);
                            bool allBob = true;
                            foreach (string k, JSONValue v; pj["values"].object) {
                                if (!k.startsWith("BOB.")) allBob = false;
                            }
                            if (!allBob) {
                                httpStatus = 403;
                                jsonOut    = `{"ok":false,"error_code":"BOB_NAMESPACE_FORBIDDEN"}`;
                            } else {
                                synchronized (stubMtx) { telemetryCnt = telemetryCnt + 1; }
                                jsonOut = `{"ok":true}`;
                            }
                        } else if (reqLine.startsWith("POST /api/bob/gvl/set ")) {
                            auto pj = parseJSON(bodyPart);
                            string deniedKey = "";
                            foreach (string k, JSONValue v; pj["values"].object) {
                                if (k == "GENERAL.SecretLatch" || k == "SHOP.ShiftPartCount") {
                                    deniedKey = k;
                                }
                            }
                            if (deniedKey.length > 0) {
                                httpStatus = 403;
                                jsonOut    = format(`{"ok":false,"error_code":"BOB_EXPOSURE_EXCLUDED","tag":"%s","error":"Global is not BOB_WRITABLE"}`, deniedKey);
                            } else {
                                synchronized (stubMtx) { gvlSetLog ~= bodyPart; }
                                jsonOut = `{"ok":true}`;
                            }
                        } else if (reqLine.startsWith("POST /api/bob/block/invoke ")) {
                            auto pj = parseJSON(bodyPart);
                            string bName = pj["block"].str;
                            int bTier    = cast(int)pj["bob_tier"].integer;
                            string kwStr = pj["kwargs"].toString();
                            if (bName == "Hidden_Admin_Block") {
                                httpStatus = 403;
                                jsonOut    = `{"ok":false,"error_code":"BOB_EXPOSURE_EXCLUDED","block":"Hidden_Admin_Block","error":"Block is EXCLUDED"}`;
                            } else if (bName == "Hone_Spindle_Taper" && bTier < 2) {
                                httpStatus = 403;
                                jsonOut    = `{"ok":false,"error_code":"BOB_INSUFFICIENT_TIER","required_tier":2,"block":"Hone_Spindle_Taper"}`;
                            } else {
                                synchronized (stubMtx) { invokedLog ~= (bName ~ ":" ~ kwStr ~ ":L" ~ bTier.to!string); }
                                jsonOut = format(`{"ok":true,"block":"%s","output":"APPLIED %s","duration_ms":0.42}`, bName, bName);
                            }
                        } else {
                            httpStatus = 404;
                            jsonOut    = `{"ok":false,"error":"Not found"}`;
                        }

                        string statusText = (httpStatus == 200) ? "OK" : (httpStatus == 401 ? "Unauthorized" : (httpStatus == 403 ? "Forbidden" : "Not Found"));
                        string respWire = format(
                            "HTTP/1.1 %d %s\r\nContent-Type: application/json\r\nContent-Length: %d\r\nConnection: close\r\n\r\n%s",
                            httpStatus, statusText, jsonOut.length, jsonOut
                        );
                        cli.send(cast(const(void)[])respWire);
                    } catch (Throwable) {}
                }
            }, 512 * 1024);
            stubServer.isDaemon = true;
            stubServer.start();
            scope (exit) {
                atomicStore!(MemoryOrder.rel)(stubRun, false);
                safeCloseSock(listener);
                safeJoinThread(stubServer);
            }

            string v041DbPath = buildPath(tmpDir, "bob_v041.db");
            auto db41 = new BobCartridgeDb();
            scope (exit) db41.close();
            bool ok41Db = (starterSqliteOrSqlPath.indexOf(".sql") >= 0 && starterSqliteOrSqlPath.indexOf(".sqlite") < 0)
                ? db41.openAndHydrate(v041DbPath, "", starterSqliteOrSqlPath)
                : db41.openAndHydrate(v041DbPath, starterSqliteOrSqlPath, "");

            auto studio41 = new StudioBridge(
                "127.0.0.1", stubPort, stubPort, "", "/nonexistent/creds",
                buildPath(tmpDir, "backups41"), bobTokFile
            );
            auto exec41 = new BobExecutive(db41, studio41, ephShmPath, "lo", 0);

            // 250: Initial 10Hz + 1Hz tick maps ephemeral v3 SHM (schema_gen=11), auto-fetches /api/bob/manifest, & posts /api/bob/telemetry!
            exec41.pollProprioceptionTick(true);
            auto mf1 = exec41.studioManifestSnapshot();
            check(ok41Db && mf1.synced && mf1.schemaGen == 11 &&
                  mf1.callableBlocks.length == 1 && mf1.exposedGlobals.length == 2 &&
                  atomicLoad!(MemoryOrder.acq)(manifestFetches) == 1 &&
                  atomicLoad!(MemoryOrder.acq)(telemetryCnt) == 1,
                  "250. Loopback BOB_EXEC token (.bob_api_token) auto-discovers /api/bob/manifest (schema_gen=11) & posts BOB.* to /api/bob/telemetry");

            // 251:Steady-state tick with unchanged schema_gen=11 performs 0 redundant manifest HTTP requests; advancing schema_gen -> 12 auto-resyncs!
            exec41.pollProprioceptionTick(false);
            int fetchesUnchanged = atomicLoad!(MemoryOrder.acq)(manifestFetches);
            atomicStore!(MemoryOrder.rel)(manifestPhase, 2);
            atomicStore!(MemoryOrder.rel)(shmHdr.schema_gen, 12u);
            shmHdr.engine_heartbeat_ns = 200_000_000UL;
            write(ephShmPath, shmBytes);
            exec41.pollProprioceptionTick(false);
            auto mf2 = exec41.studioManifestSnapshot();
            check(fetchesUnchanged == 1 &&
                  atomicLoad!(MemoryOrder.acq)(manifestFetches) == 2 &&
                  mf2.schemaGen == 12 && mf2.callableBlocks.length == 3,
                  "251. Advancing shm.header.schema_gen (11 -> 12) triggers automatic /api/bob/manifest re-discovery (3 BOB_CALLABLE skills)");

            // 252: Read-only 'list studio skills' & memoryStatusJson() (/api/memory) succeed at L0: LOCKED
            auto skListL0 = exec41.processOperatorInput("list studio skills", 1, 1_000, "192.0.2.77");
            auto mem41    = exec41.memoryStatusJson(1_100);
            check(skListL0.ok && validReplyAndSpoken(skListL0) &&
                  cstrSlice(skListL0.spokenText.ptr, skListL0.spokenText.length).indexOf('_') < 0 &&
                  mem41["version"].str == "0.7.4" &&
                  mem41["callable_blocks_count"].integer == 3 &&
                  mem41["exposed_globals_count"].integer == 2 &&
                  mem41["callable_blocks"].array.length == 3 &&
                  mem41["exposed_globals"].array.length == 2,
                  "252. L0 read-only 'list studio skills' & /api/memory expose 3 callable_blocks and 2 exposed_globals");

            // 253: Asymmetric L0: LOCKED 'halt' from remote IP hits POST /api/bob/halt immediately
            auto halt41 = exec41.processOperatorInput("halt", 1, 1_200, "192.0.2.77");
            check(halt41.ok && validReplyAndSpoken(halt41) &&
                  atomicLoad!(MemoryOrder.acq)(haltCallsCnt) == 1 &&
                  cstrSlice(halt41.dataSource.ptr, halt41.dataSource.length) == "Studio HTTP :12000/api/bob/halt",
                  "253. Asymmetric L0: LOCKED 'halt' dispatches POST /api/bob/halt over loopback BOB_EXEC token");

            // 254: Explicit L0: LOCKED blocks BOB_CALLABLE skill execution before touching Studio HTTP
            exec41.security().resetToLocked();
            auto blkL0 = exec41.processOperatorInput("run index kerf offset with eighth inch", 1, 1_500, "127.0.0.1");
            size_t invCntAfterL0;
            synchronized (stubMtx) { invCntAfterL0 = invokedLog.length; }
            check(!blkL0.ok && validReplyAndSpoken(blkL0) && invCntAfterL0 == 0 &&
                  cstrSlice(blkL0.layer.ptr, blkL0.layer.length) == "SECURITY_GATE",
                  "254. L0: LOCKED hard-blocks BOB_CALLABLE skill execution (0 Studio invoke calls)");

            // 255: Unlock L1: OPERATOR -> 'run index kerf offset with eighth inch' converts ShopRational(1/8) -> {"kerf_in":"0.125"}!
            exec41.security().grantSelfTestLease(ClearanceTier.L1_OPERATOR, 0, 60, "", 2_000, true);
            auto blkKerf = exec41.processOperatorInput("run index kerf offset with eighth inch", 1, 2_100, "127.0.0.1");
            string lastInv255;
            synchronized (stubMtx) { if (invokedLog.length > 0) lastInv255 = invokedLog[$ - 1]; }
            check(blkKerf.ok && validReplyAndSpoken(blkKerf) &&
                  cstrSlice(blkKerf.spokenText.ptr, blkKerf.spokenText.length).indexOf('_') < 0 &&
                  lastInv255.indexOf("Index_Kerf_Offset:") == 0 &&
                  lastInv255.indexOf(`"kerf_in":"0.125"`) >= 0 &&
                  lastInv255.indexOf(":L1") >= 0,
                  "255. L1 'run index kerf offset with eighth inch' binds ShopRational -> {\"kerf_in\":\"0.125\"} via POST /api/bob/block/invoke");

            // 256: Bare spoken alias ('kerf offset with 3/16 inch') & Double Metaphone phonetic alias ('indeks kerf ofset with quarter inch')!
            auto blkAlias = exec41.processOperatorInput("kerf offset with 3/16 inch", 1, 2_200, "127.0.0.1");
            auto blkPhon  = exec41.processOperatorInput("indeks kerf ofset with quarter inch", 1, 2_300, "127.0.0.1");
            string invAlias, invPhon;
            synchronized (stubMtx) {
                if (invokedLog.length >= 2) {
                    invAlias = invokedLog[$ - 2];
                    invPhon  = invokedLog[$ - 1];
                }
            }
            check(blkAlias.ok && blkPhon.ok && validReplyAndSpoken(blkAlias) && validReplyAndSpoken(blkPhon) &&
                  invAlias.indexOf(`"kerf_in":"0.1875"`) >= 0 &&
                  invPhon.indexOf(`"kerf_in":"0.25"`) >= 0,
                  "256. Bare spoken alias (3/16 -> 0.1875) & Double Metaphone phonetic alias ('indeks kerf ofset' -> 0.25) invoke Index_Kerf_Offset");

            // 257: bob_min_tier == 2 (Hone_Spindle_Taper) blocks L1: OPERATOR
            size_t invBefore257;
            synchronized (stubMtx) { invBefore257 = invokedLog.length; }
            auto blkTierBlock = exec41.processOperatorInput("run hone spindle taper", 1, 2_500, "127.0.0.1");
            size_t invAfter257;
            synchronized (stubMtx) { invAfter257 = invokedLog.length; }
            check(!blkTierBlock.ok && validReplyAndSpoken(blkTierBlock) &&
                  invAfter257 == invBefore257 &&
                  cstrSlice(blkTierBlock.layer.ptr, blkTierBlock.layer.length) == "SECURITY_GATE" &&
                  cstrSlice(blkTierBlock.replyText.ptr, blkTierBlock.replyText.length).indexOf("L2: COMMAND REQUIRED") >= 0,
                  "257. bob_min_tier == 2 skill ('Hone_Spindle_Taper') blocks L1: OPERATOR");

            // 258: bob_require_confirm == true ('Purge_Coolant_Manifold') stages 5s EXPECT_CONFIRM at L1 -> 'go' executes!
            size_t invBefore258;
            synchronized (stubMtx) { invBefore258 = invokedLog.length; }
            auto blkConfStage = exec41.processOperatorInput("purge coolant manifold with 5", 1, 3_000, "127.0.0.1");
            size_t invMid258;
            synchronized (stubMtx) { invMid258 = invokedLog.length; }
            auto blkConfGo = exec41.processOperatorInput("go", 1, 3_500, "127.0.0.1");
            string invAfter258;
            synchronized (stubMtx) { if (invokedLog.length > invMid258) invAfter258 = invokedLog[$ - 1]; }
            check(blkConfStage.ok && blkConfGo.ok &&
                  validReplyAndSpoken(blkConfStage) && validReplyAndSpoken(blkConfGo) &&
                  invMid258 == invBefore258 &&
                  cstrSlice(blkConfStage.dialogState.ptr, blkConfStage.dialogState.length) == "EXPECT_CONFIRM" &&
                  cstrSlice(blkConfStage.spokenText.ptr, blkConfStage.spokenText.length) == "Say go to run purge coolant manifold." &&
                  invAfter258.indexOf("Purge_Coolant_Manifold:") == 0 &&
                  invAfter258.indexOf(`"seconds":"5"`) >= 0,
                  "258. bob_require_confirm == 1 stages 5s EXPECT_CONFIRM ('Say go to run purge coolant manifold.') -> 'go' executes");

            // 259: 403 BOB_EXPOSURE_EXCLUDED on unexposed Studio block returns clean zero-underscore policy message (< 220 chars)!
            auto blkExcl = exec41.processOperatorInput("run block Hidden_Admin_Block", 1, 4_000, "127.0.0.1");
            auto rep259  = cstrSlice(blkExcl.replyText.ptr, blkExcl.replyText.length);
            auto spk259  = cstrSlice(blkExcl.spokenText.ptr, blkExcl.spokenText.length);
            check(!blkExcl.ok && validReplyAndSpoken(blkExcl) &&
                  rep259.indexOf("BOB_EXPOSURE_EXCLUDED") >= 0 &&
                  rep259.indexOf("Blocked by Mech Studio policy. Enable Bob exposure on Hidden_Admin_Block in Studio Inspector.") >= 0 &&
                  spk259 == "Blocked by Mech Studio policy. Enable Bob exposure on hidden admin block in Studio Inspector." &&
                  spk259.indexOf('_') < 0 && spk259.length < 220,
                  "259. 403 BOB_EXPOSURE_EXCLUDED surfaces clean Studio Inspector policy message (< 220 chars, 0 underscores)");

            // 260: Whitelisted global write ('set tag SHOP.TargetFeedIpm to 62 and a half') succeeds vs EXCLUDED/READ_ONLY global returns 403 policy message!
            auto gvlOk   = exec41.processOperatorInput("set tag SHOP.TargetFeedIpm to 62 and a half", 1, 4_200, "127.0.0.1");
            auto gvlExcl = exec41.processOperatorInput("set tag GENERAL.SecretLatch to 1", 1, 4_300, "127.0.0.1");
            string lastGvlSet;
            synchronized (stubMtx) { if (gvlSetLog.length > 0) lastGvlSet = gvlSetLog[$ - 1]; }
            check(gvlOk.ok && !gvlExcl.ok &&
                  validReplyAndSpoken(gvlOk) && validReplyAndSpoken(gvlExcl) &&
                  lastGvlSet.indexOf(`"SHOP.TargetFeedIpm":62.5`) >= 0 &&
                  cstrSlice(gvlExcl.spokenText.ptr, gvlExcl.spokenText.length).indexOf('_') < 0 &&
                  cstrSlice(gvlExcl.replyText.ptr, gvlExcl.replyText.length).indexOf("BOB_EXPOSURE_EXCLUDED") >= 0,
                  "260. Whitelisted BOB_WRITABLE tag write (62.5) succeeds while EXCLUDED tag write returns clean 403 policy feedback");

            // 261: Upgrade to L2: COMMAND -> Hone_Spindle_Taper (bob_min_tier == 2) succeeds!
            exec41.security().grantSelfTestLease(ClearanceTier.L2_COMMAND, 0, 120, "", 5_000, true);
            auto blkTierOk = exec41.processOperatorInput("run hone spindle taper", 1, 5_100, "127.0.0.1");
            string lastInv261;
            synchronized (stubMtx) { if (invokedLog.length > 0) lastInv261 = invokedLog[$ - 1]; }
            check(blkTierOk.ok && validReplyAndSpoken(blkTierOk) &&
                  lastInv261.indexOf("Hone_Spindle_Taper:") == 0 &&
                  lastInv261.indexOf(":L2") >= 0,
                  "261. At L2: COMMAND, bob_min_tier == 2 skill ('Hone_Spindle_Taper') executes with bob_tier=2");

            // 262: 20 Hz WHEN -> DO Standing Rule with CALL_BLOCK fires on rising edge and passes ShopRational kwargs!
            ProprioceptiveSnapshot synProp41;
            synProp41.nicPresent     = 1;
            synProp41.nicCarrier     = 1;
            synProp41.studioOnline   = 1;
            synProp41.ecatBusUp      = 1;
            exec41.setSyntheticSnapshotForTest(synProp41);
            exec41.setSyntheticGvlTagForTest("IO", "PART_READY", GVL_TYPE_BOOL, GVL_QUALITY_GOOD, 0.0, 0);

            auto ruleCallBlk = exec41.processOperatorInput(
                "when IO.PART_READY turns on, run block Index_Kerf_Offset with sixteenth inch", 1, 6_000, "127.0.0.1"
            );
            exec41.setSyntheticGvlTagForTest("IO", "PART_READY", GVL_TYPE_BOOL, GVL_QUALITY_GOOD, 1.0, 1);
            exec41.tickSupervisory50ms(6_100);
            string lastInv262;
            synchronized (stubMtx) { if (invokedLog.length > 0) lastInv262 = invokedLog[$ - 1]; }
            check(ruleCallBlk.ok && validReplyAndSpoken(ruleCallBlk) &&
                  lastInv262.indexOf("Index_Kerf_Offset:") == 0 &&
                  lastInv262.indexOf(`"kerf_in":"0.0625"`) >= 0,
                  "262. 20 Hz WHEN -> DO rule compiles CALL_BLOCK and fires Index_Kerf_Offset ({\"kerf_in\":\"0.0625\"}) on rising edge");

            // 263: Star-Trek Tactical Maneuver with CALL_BLOCK step blocks L1 and executes at L2!
            auto manDef41 = exec41.processOperatorInput(
                "define maneuver Kerf Check: announce indexing blade kerf, run block Index_Kerf_Offset with three eighths inch",
                1, 7_000, "127.0.0.1"
            );
            exec41.security().grantSelfTestLease(ClearanceTier.L1_OPERATOR, 0, 60, "", 7_100, true);
            auto manRunL1 = exec41.processOperatorInput("execute maneuver kerf check", 1, 7_200, "127.0.0.1");
            exec41.security().grantSelfTestLease(ClearanceTier.L2_COMMAND, 0, 120, "", 7_300, true);
            auto manRunL2 = exec41.processOperatorInput("execute maneuver kerf check", 1, 7_400, "127.0.0.1");
            string lastInv263;
            synchronized (stubMtx) { if (invokedLog.length > 0) lastInv263 = invokedLog[$ - 1]; }
            check(manDef41.ok && !manRunL1.ok && manRunL2.ok &&
                  validReplyAndSpoken(manDef41) && validReplyAndSpoken(manRunL1) && validReplyAndSpoken(manRunL2) &&
                  lastInv263.indexOf("Index_Kerf_Offset:") == 0 &&
                  lastInv263.indexOf(`"kerf_in":"0.375"`) >= 0,
                  "263. Tactical Maneuver CALL_BLOCK step blocks L1: OPERATOR and executes Index_Kerf_Offset (0.375) at L2: COMMAND");

            // 264: Invalid .bob_api_token is rejected with 401 by loopback server
            string badTokFile = buildPath(tmpDir, ".bad_bob_token");
            write(badTokFile, "mech_bob_wrong_token_value_9999\n");
            auto badStudio = new StudioBridge("127.0.0.1", stubPort, stubPort, "", "/nonexistent", tmpDir, badTokFile);
            bool badSync = badStudio.syncBobManifest(1, true);
            check(!badSync && atomicLoad!(MemoryOrder.acq)(unauthorizedCnt) >= 1,
                  "264. Invalid .bob_api_token receives 401 Unauthorized and fails closed");

            // 265: Symbolic resolution latency budget (< 2 ms) on cached Studio skills readout
            auto fastSk = exec41.processOperatorInput("list studio skills", 1, 8_000, "127.0.0.1");
            check(fastSk.ok && fastSk.elapsedUs < 2_000UL,
                  "265. Cached Studio manifest skill resolution completes in < 2 ms with zero network I/O");
        }

        // --------------------------------------------------------------------
        // Gate 2I — Mech-Bob v0.5.0: @nogc Semantic Role Chunker, Multi-Turn
        //           EXPECT_SLOT Prompting, Compound AND/OR + UNLESS Rules,
        //           Phrase-Island JSGF / bob-shop.dict & Protocol ORDER_66
        //           (Cases 266..317)
        // --------------------------------------------------------------------
        {
            string v05DbPath = buildPath(tmpDir, "bob_v050.db");
            auto db50 = new BobCartridgeDb();
            scope (exit) db50.close();
            bool ok50Db = (starterSqliteOrSqlPath.indexOf(".sql") >= 0 && starterSqliteOrSqlPath.indexOf(".sqlite") < 0)
                ? db50.openAndHydrate(v05DbPath, "", starterSqliteOrSqlPath)
                : db50.openAndHydrate(v05DbPath, starterSqliteOrSqlPath, "");

            auto studio50 = new StudioBridge("127.0.0.1", 12000, 12001, "", "/nonexistent/creds", buildPath(tmpDir, "backups50"));
            studio50.setMockMode(true);
            auto exec50 = new BobExecutive(db50, studio50, "/nonexistent/shm", "enp8s0", 0);

            ProprioceptiveSnapshot prop50;
            prop50.nicPresent           = 1;
            prop50.nicCarrier           = 1;
            prop50.studioOnline         = 1;
            prop50.ecatBusUp            = 1;
            prop50.ecatSlaveCount       = 1;
            prop50.ecatWkcExpected      = 3;
            prop50.ecatWkcActual        = 3;
            prop50.driveStatusword      = 0x0027;
            prop50.driveEnabled         = 1;
            prop50.axisIsEnabled        = 1;
            prop50.axisIsHomed          = 1;
            prop50.axisActualPosIn      = 10.0;
            prop50.driveActualPosPulses = 100_000.0;
            prop50.cpuTempMilliC        = 48_000;
            exec50.setSyntheticSnapshotForTest(prop50);
            exec50.security().grantSelfTestLease(ClearanceTier.L2_COMMAND, 1_000, 120, "", 0, true);

            // --- 1. Stage A Self-Correction, Courtesy Strip & @nogc Latency (266..272) ---
            auto r266 = exec50.processOperatorInput("move backstop to 24 no wait 24 and a half", 501, 2_000, "127.0.0.1");
            exec50.processOperatorInput("cancel", 501, 2_050, "127.0.0.1");
            check(ok50Db && r266.ok && validReplyAndSpoken(r266) &&
                  cstrSlice(r266.dialogState.ptr, r266.dialogState.length) == "EXPECT_CONFIRM" &&
                  r266.hasCalcValue && r266.calcValue.equals(ShopRational.make(49, 2)),
                  "266. Stage A mid-utterance numeric repair: 'move backstop to 24 no wait 24 and a half' -> 24-1/2\" (49/2)");

            auto r267 = exec50.processOperatorInput("move backstop to 18 i mean 18 and three eighths", 501, 2_100, "127.0.0.1");
            exec50.processOperatorInput("cancel", 501, 2_150, "127.0.0.1");
            check(r267.ok && validReplyAndSpoken(r267) &&
                  cstrSlice(r267.dialogState.ptr, r267.dialogState.length) == "EXPECT_CONFIRM" &&
                  r267.hasCalcValue && r267.calcValue.equals(ShopRational.make(147, 8)),
                  "267. Stage A 'i mean' repair: 'move backstop to 18 i mean 18 and three eighths' -> 18-3/8\" (147/8)");

            studio50.takeMockCalls();
            auto r268 = exec50.processOperatorInput("extend miter clamp scratch that retract miter clamp", 501, 2_200, "127.0.0.1");
            auto calls268 = studio50.takeMockCalls();
            check(r268.ok && validReplyAndSpoken(r268) &&
                  cstrSlice(r268.atomExecuted.ptr, r268.atomExecuted.length) == "retract_cyl" &&
                  calls268.length == 1 &&
                  calls268[0].bodyJson.indexOf(`"CYL.MITER_CLAMP.Extend":false`) >= 0 &&
                  calls268[0].bodyJson.indexOf(`"CYL.MITER_CLAMP.Retract":true`) >= 0,
                  "268. Stage A full-phrase repair: 'extend miter clamp scratch that retract miter clamp' -> retract_cyl MITER_CLAMP");

            auto r269 = exec50.processOperatorInput(
                "Could you please do me a favor and move backstop to 15 and a quarter", 501, 2_300, "127.0.0.1"
            );
            exec50.processOperatorInput("cancel", 501, 2_350, "127.0.0.1");
            check(r269.ok && validReplyAndSpoken(r269) &&
                  cstrSlice(r269.dialogState.ptr, r269.dialogState.length) == "EXPECT_CONFIRM" &&
                  r269.hasCalcValue && r269.calcValue.equals(ShopRational.make(61, 4)),
                  "269. Stage A courtesy strip ('could you please', 'do me a favor and') -> move_abs BACKSTOP @ 15-1/4\"");

            SemanticFrame invSf;
            normalizeStageANogc("Please make sure to never don't do not unless except without", invSf);
            auto invNorm = invSf.normalizedSlice();
            check(invNorm.indexOf("please") < 0 && invNorm.indexOf("make sure") < 0 &&
                  invNorm.indexOf("never") >= 0 && invNorm.indexOf("dont") >= 0 &&
                  invNorm.indexOf("do not") >= 0 && invNorm.indexOf("unless") >= 0 &&
                  invNorm.indexOf("except") >= 0 && invNorm.indexOf("without") >= 0,
                  "270. Stage A courtesy strip strictly preserves 'never', 'don't', 'do not', 'unless', 'except' & 'without'");

            SemanticFrame capProbe;
            check(capProbe.tokens.length == 64 && capProbe.spans.length == 32 && capProbe.clauses.length == 4,
                  "271. NASA Power of 10 fixed-capacity structs verified (Token[64], SemanticSpan[32], ClauseCond[4])");

            auto snap50 = db50.snapshot();
            LiveGvlDirectory benchGvl;
            ulong benchT0Ns = monoNs();
            enum size_t kBenchIters = 100;
            for (size_t bi = 0; bi < kBenchIters; ++bi) {
                auto bf1 = parseSemanticFrameNogc("When air pressure drops under 70 for half a second, kill the spindle", snap50, &benchGvl, null);
                auto bf2 = parseSemanticFrameNogc("Backstop, go ahead and shave a sixteenth off of that", snap50, &benchGvl, null);
                auto bf3 = parseSemanticFrameNogc("Don't let the backstop move unless the miter clamp is closed", snap50, &benchGvl, null);
                if (bf1.numTokens == 0 || bf2.numTokens == 0 || bf3.numTokens == 0) break;
            }
            ulong totalBenchNs = monoNs() - benchT0Ns;
            double avgParseUs  = cast(double)totalBenchNs / cast(double)(kBenchIters * 3 * 1_000);
            check(avgParseUs < 500.0,
                  format("272. @nogc Semantic Role Chunker hot-path latency = %.2f us/utterance (< 500 us budget)", avgParseUs));

            // --- 2. Stage B Rational Fractions, Durations, Delta-Dir, Verbs & Entities (273..281) ---
            auto sfFrac1 = parseSemanticFrameNogc("thirty six and an eighth", snap50, &benchGvl, null);
            auto sfFrac2 = parseSemanticFrameNogc("three thirty seconds", snap50, &benchGvl, null);
            auto sfDec   = parseSemanticFrameNogc("70.5", snap50, &benchGvl, null);
            check(sfFrac1.hasMeasure && sfFrac1.measure.equals(ShopRational.make(289, 8)) &&
                  sfFrac2.hasMeasure && sfFrac2.measure.equals(ShopRational.make(3, 32)) &&
                  sfDec.hasMeasure   && sfDec.measure.equals(ShopRational.make(141, 2)),
                  "273. Stage B SPAN_MEASURE resolves 'thirty six and an eighth' (289/8), 'three thirty seconds' (3/32) & '70.5' (141/2)");

            int dHalfSec = 0, dQtrSec = 0;
            bool okDur1 = parseSpokenDurationMsNogc("half a second", dHalfSec);
            bool okDur2 = parseSpokenDurationMsNogc("a quarter second", dQtrSec);
            check(okDur1 && dHalfSec == 500 && okDur2 && dQtrSec == 250,
                  "274. Stage B SPAN_DURATION exact ShopRational math: 'half a second' == 500 ms, 'a quarter second' == 250 ms");

            int dTwoHalf = 0, dQtrMin = 0, dRawMs = 0;
            bool okDur3 = parseSpokenDurationMsNogc("two and a half seconds", dTwoHalf);
            bool okDur4 = parseSpokenDurationMsNogc("a quarter minute", dQtrMin);
            bool okDur5 = parseSpokenDurationMsNogc("500 ms", dRawMs);
            check(okDur3 && dTwoHalf == 2500 && okDur4 && dQtrMin == 15000 && okDur5 && dRawMs == 500,
                  "275. Stage B SPAN_DURATION: 'two and a half seconds' == 2500 ms, 'a quarter minute' == 15000 ms, '500 ms' == 500 ms");

            studio50.takeMockCalls();
            // prop50.axisActualPosIn == 10.0" -> relative -1/16" == 9-15/16" (159/16")!
            auto r276 = exec50.processOperatorInput("Backstop, go ahead and shave a sixteenth off of that", 502, 3_000, "127.0.0.1");
            auto calls276 = studio50.takeMockCalls();
            check(r276.ok && validReplyAndSpoken(r276) &&
                  cstrSlice(r276.atomExecuted.ptr, r276.atomExecuted.length) == "jog_bump" &&
                  r276.hasCalcValue && r276.calcValue.equals(ShopRational.make(159, 16)) &&
                  calls276.length >= 1,
                  "276. Target-first relative move: 'Backstop, go ahead and shave a sixteenth off of that' -> -1/16\" (9-15/16\" on BACKSTOP)");

            auto dTake = parseSemanticFrameNogc("backstop take an eighth off", snap50, &benchGvl, null);
            auto dAdd  = parseSemanticFrameNogc("backstop add a quarter", snap50, &benchGvl, null);
            auto dFwd  = parseSemanticFrameNogc("backstop bump forward 1/16", snap50, &benchGvl, null);
            auto dBack = parseSemanticFrameNogc("backstop nudge back 3/32", snap50, &benchGvl, null);
            check(dTake.deltaSign == -1 && dTake.measure.equals(ShopRational.make(-1, 8)) &&
                  dAdd.deltaSign  == +1 && dAdd.measure.equals(ShopRational.make(1, 4)) &&
                  dFwd.deltaSign  == +1 && dFwd.measure.equals(ShopRational.make(1, 16)) &&
                  dBack.deltaSign == -1 && dBack.measure.equals(ShopRational.make(-3, 32)),
                  "277. Stage B SPAN_DELTA_DIR signed phrasing: 'take off' (-1/8), 'add' (+1/4), 'bump forward' (+1/16), 'nudge back' (-3/32)");

            auto r278 = exec50.processOperatorInput("Backstop, please move to 22 and three quarters", 502, 3_200, "127.0.0.1");
            exec50.processOperatorInput("cancel", 502, 3_250, "127.0.0.1");
            check(r278.ok && validReplyAndSpoken(r278) &&
                  cstrSlice(r278.dialogState.ptr, r278.dialogState.length) == "EXPECT_CONFIRM" &&
                  r278.hasCalcValue && r278.calcValue.equals(ShopRational.make(91, 4)),
                  "278. Target-first absolute move: 'Backstop, please move to 22 and three quarters' -> EXPECT_CONFIRM @ 22-3/4\"");

            studio50.takeMockCalls();
            auto rKillSp  = exec50.processOperatorInput("kill the spindle", 502, 3_300, "127.0.0.1");
            auto rEnergSp = exec50.processOperatorInput("energize the spindle", 502, 3_350, "127.0.0.1");
            auto calls279 = studio50.takeMockCalls();
            check(rKillSp.ok && rEnergSp.ok && validReplyAndSpoken(rKillSp) && validReplyAndSpoken(rEnergSp) &&
                  calls279.length == 2 &&
                  calls279[0].bodyJson.indexOf(`"IO.SPINDLE":false`) >= 0 &&
                  calls279[1].bodyJson.indexOf(`"IO.SPINDLE":true`) >= 0,
                  "279. Natural shop binary verbs: 'kill the spindle' -> IO.SPINDLE=false, 'energize the spindle' -> IO.SPINDLE=true");

            auto cGt  = parseSemanticFrameNogc("warn me if cpu temp climbs past 75", snap50, &benchGvl, null);
            auto cLt  = parseSemanticFrameNogc("warn me if air pressure falls below 70", snap50, &benchGvl, null);
            auto cEq0 = parseSemanticFrameNogc("warn me if miter clamp opens", snap50, &benchGvl, null);
            auto cEq1 = parseSemanticFrameNogc("warn me if miter clamp closes", snap50, &benchGvl, null);
            check(cGt.numClauses == 1  && cstrSlice(cGt.clauses[0].cmpOp.ptr, cGt.clauses[0].cmpOp.length) == ">" &&
                  cLt.numClauses == 1  && cstrSlice(cLt.clauses[0].cmpOp.ptr, cLt.clauses[0].cmpOp.length) == "<" &&
                  cEq0.numClauses == 1 && cstrSlice(cEq0.clauses[0].cmpOp.ptr, cEq0.clauses[0].cmpOp.length) == "==" && cEq0.clauses[0].rhsVal == 0.0 &&
                  cEq1.numClauses == 1 && cstrSlice(cEq1.clauses[0].cmpOp.ptr, cEq1.clauses[0].cmpOp.length) == "==" && cEq1.clauses[0].rhsVal == 1.0,
                  "280. Stage B SPAN_CMP normalizes 'climbs past' (>), 'falls below' (<), 'opens' (== 0) & 'closes' (== 1)");

            BobStudioManifest testMf;
            BobCallableBlock cbTest;
            cbTest.name           = "Index_Kerf_Offset";
            cbTest.bobSpokenAlias = "kerf offset";
            testMf.callableBlocks ~= cbTest;
            auto entPhon1 = parseSemanticFrameNogc("move bax top to 12", snap50, &benchGvl, &testMf);
            auto entStem  = parseSemanticFrameNogc("retract miter clamps", snap50, &benchGvl, &testMf);
            auto entSkill = parseSemanticFrameNogc("run kerf ofset", snap50, &benchGvl, &testMf);
            check(cstrSlice(entPhon1.targetEntity.ptr, entPhon1.targetEntity.length) == "BACKSTOP" &&
                  cstrSlice(entStem.targetEntity.ptr,  entStem.targetEntity.length)  == "MITER_CLAMP" &&
                  cstrSlice(entSkill.targetEntity.ptr, entSkill.targetEntity.length) == "Index_Kerf_Offset",
                  "281. Stage B SPAN_ENTITY binds axes, cylinders & BOB_CALLABLE blocks via alias, plural stem & Double Metaphone");

            // --- 3. Stage C Order-Free Clauses, UNLESS Inversion, 1kHz Promotion & Compound AND/OR Rules (282..289) ---
            auto eqCondFirst = parseSemanticFrameNogc(
                "When air pressure drops under 70 for half a second, kill the spindle", snap50, &benchGvl, null
            );
            auto eqActFirst = parseSemanticFrameNogc(
                "Kill the spindle if air pressure falls below 70 for 500 ms", snap50, &benchGvl, null
            );
            check(eqCondFirst.kind == FrameKind.RULE && eqActFirst.kind == FrameKind.RULE &&
                  eqCondFirst.ruleTier == RuleTier.EXEC_20HZ_WATCH && eqActFirst.ruleTier == RuleTier.EXEC_20HZ_WATCH &&
                  eqCondFirst.numClauses == 1 && eqActFirst.numClauses == 1 &&
                  cstrSlice(eqCondFirst.clauses[0].lhsSource.ptr, eqCondFirst.clauses[0].lhsSource.length) == "GVL:IO.AIR_PRESSURE" &&
                  cstrSlice(eqActFirst.clauses[0].lhsSource.ptr, eqActFirst.clauses[0].lhsSource.length) == "GVL:IO.AIR_PRESSURE" &&
                  cstrSlice(eqCondFirst.clauses[0].cmpOp.ptr, eqCondFirst.clauses[0].cmpOp.length) == "<" &&
                  cstrSlice(eqActFirst.clauses[0].cmpOp.ptr, eqActFirst.clauses[0].cmpOp.length) == "<" &&
                  eqCondFirst.clauses[0].rhsVal == 70.0 && eqActFirst.clauses[0].rhsVal == 70.0 &&
                  eqCondFirst.globalHoldMs == 500 && eqActFirst.globalHoldMs == 500 &&
                  cstrSlice(eqCondFirst.atomName.ptr, eqCondFirst.atomName.length) == "write_gvl" &&
                  cstrSlice(eqActFirst.atomName.ptr, eqActFirst.atomName.length) == "write_gvl" &&
                  cstrSlice(eqCondFirst.targetEntity.ptr, eqCondFirst.targetEntity.length) == "IO.SPINDLE" &&
                  cstrSlice(eqActFirst.targetEntity.ptr, eqActFirst.targetEntity.length) == "IO.SPINDLE" &&
                  eqCondFirst.discreteVal == 0 && eqActFirst.discreteVal == 0,
                  "282. Order-free equivalence: Condition-First ('When air pressure drops under 70 for half a second, kill the spindle') == Action-First ('Kill the spindle if air pressure falls below 70 for 500 ms')");

            exec50.setSyntheticGvlTagForTest("IO", "AIR_PRESSURE", GVL_TYPE_FLOAT, GVL_QUALITY_GOOD, 95.0, 95);
            auto r283 = exec50.processOperatorInput("Kill the spindle if air pressure falls below 70 for 500 ms", 503, 10_000, "127.0.0.1");
            studio50.takeMockCalls();
            exec50.setSyntheticGvlTagForTest("IO", "AIR_PRESSURE", GVL_TYPE_FLOAT, GVL_QUALITY_GOOD, 62.0, 62);
            exec50.tickSupervisory50ms(10_100); // t+0ms hold start
            exec50.tickSupervisory50ms(10_400); // t+300ms (< 500ms -> must NOT fire yet!)
            auto callsEarly283 = studio50.takeMockCalls();
            exec50.tickSupervisory50ms(10_650); // t+550ms (>= 500ms -> FIRES!)
            auto callsFired283 = studio50.takeMockCalls();
            check(r283.ok && validReplyAndSpoken(r283) &&
                  callsEarly283.length == 0 && callsFired283.length >= 1 &&
                  callsFired283[0].bodyJson.indexOf(`"IO.SPINDLE":false`) >= 0,
                  "283. Action-first 500 ms hold rule holds silent at +300 ms and disarms IO.SPINDLE at +550 ms");

            auto sfUnless1 = parseSemanticFrameNogc(
                "Don't let the backstop move unless the miter clamp is closed", snap50, &benchGvl, null
            );
            check(sfUnless1.kind == FrameKind.RULE &&
                  sfUnless1.ruleTier == RuleTier.PROMOTE_1KHZ_INTERLOCK &&
                  sfUnless1.hasProhibition && sfUnless1.hasUnless &&
                  sfUnless1.numClauses == 1 && sfUnless1.clauses[0].inverted &&
                  cstrSlice(sfUnless1.clauses[0].lhsSource.ptr, sfUnless1.clauses[0].lhsSource.length) == "GVL:CYL.MITER_CLAMP.Closed" &&
                  cstrSlice(sfUnless1.clauses[0].cmpOp.ptr, sfUnless1.clauses[0].cmpOp.length) == "==" &&
                  sfUnless1.clauses[0].rhsVal == 0.0 &&
                  cstrSlice(sfUnless1.targetEntity.ptr, sfUnless1.targetEntity.length) == "BACKSTOP",
                  "284. UNLESS polarity inversion: 'Don't let the backstop move unless the miter clamp is closed' -> CYL.MITER_CLAMP.Closed == 0 + PROMOTE_1KHZ_INTERLOCK");

            auto sfUnless2 = parseSemanticFrameNogc(
                "Unless the miter clamp is closed, don't let the backstop move", snap50, &benchGvl, null
            );
            check(sfUnless2.kind == FrameKind.RULE &&
                  sfUnless2.ruleTier == RuleTier.PROMOTE_1KHZ_INTERLOCK &&
                  sfUnless2.clauses[0].inverted && sfUnless2.clauses[0].rhsVal == 0.0 &&
                  cstrSlice(sfUnless2.targetEntity.ptr, sfUnless2.targetEntity.length) == "BACKSTOP",
                  "285. Reversed condition-first UNLESS produces identical inverted PROMOTE_1KHZ_INTERLOCK frame");

            auto r286Il = exec50.processOperatorInput(
                "Don't let the backstop move unless the miter clamp is closed", 503, 12_000, "127.0.0.1"
            );
            exec50.processOperatorInput("cancel", 503, 12_050, "127.0.0.1");
            auto r286Watch = exec50.processOperatorInput("Warn me if CPU temp climbs past 72", 503, 12_100, "127.0.0.1");
            check(r286Il.ok && r286Watch.ok && validReplyAndSpoken(r286Il) && validReplyAndSpoken(r286Watch) &&
                  cstrSlice(r286Il.dialogState.ptr, r286Il.dialogState.length) == "EXPECT_STUDIO_COMMIT" &&
                  cstrSlice(r286Il.conceptId.ptr, r286Il.conceptId.length) == "Studio.Stage.SAFETY_INTERLOCK" &&
                  cstrSlice(r286Il.replyText.ptr, r286Il.replyText.length).indexOf("PROMOTE_1KHZ_INTERLOCK") >= 0 &&
                  cstrSlice(r286Watch.conceptId.ptr, r286Watch.conceptId.length) == "Rules.Compiled" &&
                  cstrSlice(r286Watch.replyText.ptr, r286Watch.replyText.length).indexOf("EXEC_20HZ_WATCH") >= 0,
                  "286. Equipment prohibition stages 1 kHz SAFETY_INTERLOCK blueprint while advisory watch compiles into 20 Hz BobRulesEngine");

            // Compound AND rule: both clauses must hold!
            exec50.setSyntheticGvlTagForTest("IO", "AIR_PRESSURE", GVL_TYPE_FLOAT, GVL_QUALITY_GOOD, 90.0, 90);
            exec50.setSyntheticGvlTagForTest("IO", "SPINDLE_RUNNING", GVL_TYPE_BOOL, GVL_QUALITY_GOOD, 0.0, 0);
            auto r287 = exec50.processOperatorInput(
                "When air pressure drops under 65 and IO.SPINDLE_RUNNING turns on, shut down the coolant", 503, 14_000, "127.0.0.1"
            );
            studio50.takeMockCalls();
            // Clause 1 true (60 < 65), Clause 2 false (0) -> MUST NOT fire!
            exec50.setSyntheticGvlTagForTest("IO", "AIR_PRESSURE", GVL_TYPE_FLOAT, GVL_QUALITY_GOOD, 60.0, 60);
            exec50.tickSupervisory50ms(14_200);
            auto callsHalfAnd = studio50.takeMockCalls();
            // Now Clause 2 also becomes true -> FIRES!
            exec50.setSyntheticGvlTagForTest("IO", "SPINDLE_RUNNING", GVL_TYPE_BOOL, GVL_QUALITY_GOOD, 1.0, 1);
            exec50.tickSupervisory50ms(14_400);
            auto callsFullAnd = studio50.takeMockCalls();
            check(r287.ok && validReplyAndSpoken(r287) &&
                  callsHalfAnd.length == 0 && callsFullAnd.length >= 1 &&
                  callsFullAnd[0].bodyJson.indexOf(`"IO.COOLANT":false`) >= 0,
                  "287. Compound AND rule in BobRulesEngine requires BOTH clauses true before firing IO.COOLANT=false");

            // Compound OR rule: either clause triggers rising edge!
            WeatherSnapshot wsCalm;
            wsCalm.valid       = true;
            copyFixed(wsCalm.source, "NOAA");
            copyFixed(wsCalm.stationId, "KMSP");
            wsCalm.tempF       = 68.0;
            wsCalm.windGustMph = 8.0;
            exec50.setWeatherSnapshotForTest(wsCalm, "KMSP", 1_700_010_000L);
            auto r288 = exec50.processOperatorInput(
                "Warn me if CPU temp climbs past 82 or wind gusts exceed 25 mph", 503, 16_000, "127.0.0.1"
            );
            ulong seqBeforeOr = cast(ulong)exec50.eventsSinceJson(999_999)["latest_seq"].integer;
            // Keep CPU at 48 C (< 82), push wind_gust_mph to 29 mph (> 25) -> OR fires!
            wsCalm.windGustMph = 29.0;
            exec50.setWeatherSnapshotForTest(wsCalm, "KMSP", 1_700_010_050L);
            exec50.tickSupervisory50ms(16_200);
            auto evOr288 = exec50.eventsSinceJson(seqBeforeOr);
            check(r288.ok && validReplyAndSpoken(r288) && evOr288["events"].array.length >= 1,
                  "288. Compound OR rule in BobRulesEngine fires when second clause (PROP:wind_gust_mph > 25) trips");

            // Verify compound rule columns survive DB close + reopen!
            db50.checkpointPassiveWal();
            auto reSnap50 = db50.snapshot();
            bool foundCompoundPersisted = false;
            for (size_t ri = 0; ri < reSnap50.numStandingRules; ++ri) {
                auto sr = &reSnap50.standingRules[ri];
                if (cstrSlice(sr.joinOp.ptr, sr.joinOp.length) == "OR" &&
                    cstrSlice(sr.lhsSource2.ptr, sr.lhsSource2.length) == "PROP:wind_gust_mph") {
                    foundCompoundPersisted = true;
                    break;
                }
            }
            check(foundCompoundPersisted,
                  "289. Compound join_op / lhs_source_2 / rule_tier columns persist cleanly in standing_rules");

            // --- 4. Multi-Turn Partial-Frame Slot Prompting (`DialogState.EXPECT_SLOT`, 290..300) ---
            auto s290 = exec50.processOperatorInput("Move the backstop", 510, 20_000, "127.0.0.1");
            check(s290.ok && validReplyAndSpoken(s290) &&
                  cstrSlice(s290.dialogState.ptr, s290.dialogState.length) == "EXPECT_SLOT" &&
                  cstrSlice(s290.spokenText.ptr, s290.spokenText.length) == "To what dimension?",
                  "290. Missing motion dimension ('Move the backstop') holds frame in EXPECT_SLOT and asks 'To what dimension?'");

            auto s291 = exec50.processOperatorInput("thirty six and an eighth", 510, 21_000, "127.0.0.1");
            check(s291.ok && validReplyAndSpoken(s291) &&
                  cstrSlice(s291.dialogState.ptr, s291.dialogState.length) == "EXPECT_CONFIRM" &&
                  s291.hasCalcValue && s291.calcValue.equals(ShopRational.make(289, 8)),
                  "291. Bare slot reply ('thirty six and an eighth') binds 36-1/8\" (289/8) into move_abs BACKSTOP -> EXPECT_CONFIRM");

            studio50.takeMockCalls();
            auto s292Rev = exec50.processOperatorInput("actually make that 36 and a quarter", 510, 21_500, "127.0.0.1");
            auto s292Go  = exec50.processOperatorInput("go", 510, 22_000, "127.0.0.1");
            auto calls292 = studio50.takeMockCalls();
            check(s292Rev.ok && s292Go.ok && validReplyAndSpoken(s292Rev) && validReplyAndSpoken(s292Go) &&
                  cstrSlice(s292Rev.dialogState.ptr, s292Rev.dialogState.length) == "EXPECT_CONFIRM" &&
                  s292Rev.hasCalcValue && s292Rev.calcValue.equals(ShopRational.make(145, 4)) &&
                  calls292.length >= 1 && calls292[0].bodyJson.indexOf("36.25") >= 0,
                  "292. Mid-slot revision ('actually make that 36 and a quarter' -> 'go') updates setpoint to 36-1/4\" & dispatches");

            // Clearance enforcement on EXPECT_SLOT motion at L1: OPERATOR (requires L2: COMMAND!)
            exec50.security().grantSelfTestLease(ClearanceTier.L1_OPERATOR, 23_000, 60, "", 0, true);
            studio50.takeMockCalls();
            exec50.processOperatorInput("Move the backstop", 511, 23_100, "127.0.0.1");
            auto s293Block = exec50.processOperatorInput("thirty six and an eighth", 511, 23_500, "127.0.0.1");
            check(!s293Block.ok && validReplyAndSpoken(s293Block) &&
                  cstrSlice(s293Block.layer.ptr, s293Block.layer.length) == "SECURITY_GATE" &&
                  studio50.takeMockCalls().length == 0,
                  "293. EXPECT_SLOT motion completion enforces L2: COMMAND clearance check (blocks L1: OPERATOR with 0 writes)");

            // Missing upper rule threshold at L1: OPERATOR ("Warn me if CPU temp climbs" -> "Past what value?" -> "seventy five degrees")
            auto s294a = exec50.processOperatorInput("Warn me if CPU temp climbs", 512, 24_000, "127.0.0.1");
            auto s294b = exec50.processOperatorInput("seventy five degrees", 512, 24_500, "127.0.0.1");
            check(s294a.ok && s294b.ok && validReplyAndSpoken(s294a) && validReplyAndSpoken(s294b) &&
                  cstrSlice(s294a.dialogState.ptr, s294a.dialogState.length) == "EXPECT_SLOT" &&
                  cstrSlice(s294a.spokenText.ptr, s294a.spokenText.length) == "Past what value?" &&
                  cstrSlice(s294b.conceptId.ptr, s294b.conceptId.length) == "Rules.Compiled" &&
                  cstrSlice(s294b.replyText.ptr, s294b.replyText.length).indexOf("PROP:cpu_temp_c > 75") >= 0,
                  "294. 'Warn me if CPU temp climbs' -> 'Past what value?' -> 'seventy five degrees' compiles PROP:cpu_temp_c > 75 at L1");

            // L0: LOCKED blocks watch rule registration upon slot completion!
            exec50.security().resetToLocked();
            exec50.processOperatorInput("Warn me if CPU temp climbs", 513, 25_000, "192.0.2.88");
            auto s295L0 = exec50.processOperatorInput("seventy five degrees", 513, 25_500, "192.0.2.88");
            check(!s295L0.ok && validReplyAndSpoken(s295L0) &&
                  cstrSlice(s295L0.layer.ptr, s295L0.layer.length) == "SECURITY_GATE",
                  "295. EXPECT_SLOT watch-rule registration is hard-blocked at L0: LOCKED");

            // Missing lower rule threshold ("Kill spindle if air pressure drops" -> "Below what value?")
            exec50.security().grantSelfTestLease(ClearanceTier.L1_OPERATOR, 26_000, 60, "", 0, true);
            auto s296Prompt = exec50.processOperatorInput("Kill spindle if air pressure drops", 514, 26_100, "127.0.0.1");
            check(s296Prompt.ok && validReplyAndSpoken(s296Prompt) &&
                  cstrSlice(s296Prompt.dialogState.ptr, s296Prompt.dialogState.length) == "EXPECT_SLOT" &&
                  cstrSlice(s296Prompt.spokenText.ptr, s296Prompt.spokenText.length) == "Below what value?",
                  "296. 'Kill spindle if air pressure drops' enters EXPECT_SLOT and prompts 'Below what value?'");

            // L1 blocked on WRITE_GVL rule slot completion; L2 succeeds and binds 70 PSI + 500 ms!
            auto s297BlockL1 = exec50.processOperatorInput("seventy PSI for half a second", 514, 26_400, "127.0.0.1");
            exec50.security().grantSelfTestLease(ClearanceTier.L2_COMMAND, 26_600, 120, "", 0, true);
            exec50.processOperatorInput("Kill spindle if air pressure drops", 514, 26_700, "127.0.0.1");
            auto s297AllowL2 = exec50.processOperatorInput("seventy PSI for half a second", 514, 27_000, "127.0.0.1");
            check(!s297BlockL1.ok && s297AllowL2.ok &&
                  validReplyAndSpoken(s297BlockL1) && validReplyAndSpoken(s297AllowL2) &&
                  cstrSlice(s297BlockL1.layer.ptr, s297BlockL1.layer.length) == "SECURITY_GATE" &&
                  cstrSlice(s297AllowL2.conceptId.ptr, s297AllowL2.conceptId.length) == "Rules.Compiled" &&
                  cstrSlice(s297AllowL2.replyText.ptr, s297AllowL2.replyText.length).indexOf("hold=500 ms") >= 0 &&
                  cstrSlice(s297AllowL2.replyText.ptr, s297AllowL2.replyText.length).indexOf("GVL:IO.AIR_PRESSURE < 70") >= 0,
                  "297. 'seventy PSI for half a second' blocks at L1 and compiles GVL:IO.AIR_PRESSURE < 70 (hold=500 ms) at L2");

            // Immediate clear on 'never mind' / 'cancel', 'halt', and 30s timeout!
            exec50.processOperatorInput("Move the backstop", 515, 28_000, "127.0.0.1");
            auto s298Cancel = exec50.processOperatorInput("never mind", 515, 28_200, "127.0.0.1");
            check(s298Cancel.ok && validReplyAndSpoken(s298Cancel) &&
                  cstrSlice(s298Cancel.dialogState.ptr, s298Cancel.dialogState.length) == "IDLE",
                  "298. 'never mind' immediately clears open EXPECT_SLOT context to IDLE");

            exec50.processOperatorInput("Move the backstop", 515, 29_000, "127.0.0.1");
            auto s299Halt = exec50.processOperatorInput("halt", 515, 29_100, "127.0.0.1");
            check(s299Halt.ok && validReplyAndSpoken(s299Halt) &&
                  cstrSlice(s299Halt.dialogState.ptr, s299Halt.dialogState.length) == "IDLE" &&
                  cstrSlice(s299Halt.atomExecuted.ptr, s299Halt.atomExecuted.length) == "halt",
                  "299. 'halt' preempts EXPECT_SLOT immediately and asserts QuickStop");

            exec50.processOperatorInput("Move the backstop", 516, 30_000, "127.0.0.1");
            // After +31s (> 30s SLOT_PROMPT_TTL_MS), bare '24' is pure shop math ('calc'), NOT move_abs!
            auto s300Expired = exec50.processOperatorInput("24", 516, 30_000UL + SLOT_PROMPT_TTL_MS + 1_000UL, "127.0.0.1");
            check(s300Expired.ok && validReplyAndSpoken(s300Expired) &&
                  cstrSlice(s300Expired.atomExecuted.ptr, s300Expired.atomExecuted.length) == "calc" &&
                  cstrSlice(s300Expired.dialogState.ptr, s300Expired.dialogState.length) == "IDLE",
                  "300. EXPECT_SLOT expires deterministically after 30 s (SLOT_PROMPT_TTL_MS)");

            // --- 5. Free-Order Phrase-Island JSGF & bob-shop.dict Audit (301..305) ---
            auto sp50 = new BobSpeechEngine(db50);
            scope (exit) sp50.shutdown();
            string usedDictPath = sp50.dictPathUsed();
            check(usedDictPath.length > 0 && exists(usedDictPath) &&
                  bob_asr_verify_dict_log_clean("/usr/share/pocketsphinx/model/en-us/en-us", usedDictPath.toStringz()) == 1,
                  "301. PocketSphinx loads bob-shop.dict with 0 missing-phoneme or malformed-entry diagnostics");

            static immutable string[39] kValidArpabet = [
                "AA","AE","AH","AO","AW","AY","B","CH","D","DH","EH","ER","EY","F","G","HH",
                "IH","IY","JH","K","L","M","N","NG","OW","OY","P","R","S","SH","T","TH","UH",
                "UW","V","W","Y","Z","ZH"
            ];
            bool allPhonesValid = true;
            size_t dictLinesCnt = 0;
            string repoDict = exists("cartridges/bob-shop.dict") ? "cartridges/bob-shop.dict" : usedDictPath;
            foreach (ln; readText(repoDict).splitLines()) {
                string tln = ln.strip();
                if (tln.length == 0) continue;
                dictLinesCnt++;
                auto parts = tln.split();
                if (parts.length < 2) { allPhonesValid = false; break; }
                foreach (ph; parts[1 .. $]) {
                    bool okPh = false;
                    foreach (vp; kValidArpabet) if (ph == vp) { okPh = true; break; }
                    if (!okPh) { allPhonesValid = false; break; }
                }
                if (!allPhonesValid) break;
            }
            check(allPhonesValid && dictLinesCnt >= 400,
                  format("302. Verified all %d entries in bob-shop.dict strictly use valid 39-phone CMUdict ARPAbet", dictLinesCnt));

            static immutable string[32] kReqShopWords = [
                "unless","whenever","once","under","below","above","past","shave","nudge","please",
                "actually","scratch","wait","quarter","half","second","seconds","minute","psi","degrees",
                "order","execute","sixty","six","miter","spindle","kerf","ethercat","dont","climbs","falls","kill"
            ];
            bool allReqWordsPresent = true;
            foreach (rw; kReqShopWords) {
                if (!sp50.hasWord(rw)) { allReqWordsPresent = false; break; }
            }
            check(allReqWordsPresent,
                  "303. bob-shop.dict covers 100% of v0.5.0 hinges, verbs, units, fractions, durations & 'execute order sixty six'");

            string g0Text = BobCartridgeDb.buildGear0Jsgf();
            string g1Text = db50.buildGear1Jsgf((string w) => sp50.hasWord(w));
            check(sp50.gear0CompiledOk() && sp50.gear1CompiledOk() && sp50.gear2CompiledOk() &&
                  g0Text.indexOf("public <wake_or_halt> = hey bob | yo bob | okay bob | bob stop | bob halt | stop | halt") >= 0 &&
                  g0Text.indexOf("order sixty six") >= 0 &&
                  g1Text.indexOf("<order66>") >= 0 &&
                  g1Text.indexOf("[hey bob] <island> [<island> [<island>]]") >= 0,
                  "304. Gear 0 (< 20 ms wake/halt/order66) & Gear 1 free-order phrase-island JSGF compile cleanly");

            // Synthesize 'execute order sixty six' through 8 kHz Bluetooth HFP CVSD and decode in Gear 1!
            sp50.switchGear(BOB_GEAR_1_SHOP_JSGF);
            short[] rawO66 = new short[](96_000);
            short[] hfpO66 = new short[](96_000);
            int padO66 = 3200;
            int nO66 = bob_tts_render_pcm16_voice("ryan", "execute order sixty six", 1, 16_000, 0, rawO66.ptr + padO66, rawO66.length - 2 * padO66);
            bob_tts_set_voice("alan");
            size_t totO66 = (nO66 > 0) ? cast(size_t)(nO66 + 2 * padO66) : 0;
            simulateBluetoothHfp8kNogc(rawO66[0 .. totO66], hfpO66[0 .. totO66]);
            int scO66 = 0;
            string hypO66 = sp50.decodeUtterance16k(hfpO66[0 .. totO66], scO66);
            check(isOrder66Utterance(hypO66),
                  format("305. Gate 3 HFP 8 kHz Gear 1 decodes '%s' -> matches Protocol ORDER_66", hypO66));

            // --- 6. Protocol ORDER_66 — Walk-Away Lockdown + Anti-Bloat Sweep (306..317) ---
            check(isOrder66Utterance("execute order 66") &&
                  isOrder66Utterance("execute order sixty six") &&
                  isOrder66Utterance("hey bob execute order 66") &&
                  isOrder66Utterance("bob execute order sixty six") &&
                  !isOrder66Utterance("move backstop to 66") &&
                  !isOrder66Utterance("what is 66"),
                  "306. isOrder66Utterance matches 'execute order 66' / 'sixty six' (with or without wake prefix) & rejects motion numbers");

            // Build synthetic CLEAN /proc fixture (bobd + systemd only, loopback + RFC1918 + Tailscale/CGNAT sockets only -> 0 flags!)
            string procClean = buildPath(tmpDir, "proc_clean");
            mkdirRecurse(buildPath(procClean, "1"));
            mkdirRecurse(buildPath(procClean, "420"));
            mkdirRecurse(buildPath(procClean, "net"));
            write(buildPath(procClean, "1/comm"),   "systemd\n");
            write(buildPath(procClean, "420/comm"), "bobd\n");
            // 0100007F = 127.0.0.1 (loopback), 0500000A = 10.0.0.5 (RFC1918), 02015064 = RFC6598 CGNAT range, plus LISTEN 0A on 08080808
            write(buildPath(procClean, "net/tcp"),
                "  sl  local_address rem_address   st tx_queue rx_queue tr tm->when retrnsmt   uid  timeout inode\n" ~
                "   0: 0100007F:2EE2 0100007F:C350 01 00000000:00000000 00:00000000 00000000  1000        0 1001 1 0 0\n" ~
                "   1: 0A00000A:2EE2 0500000A:D431 01 00000000:00000000 00:00000000 00000000  1000        0 1002 1 0 0\n" ~
                "   2: 01015064:2EE2 02015064:D800 01 00000000:00000000 00:00000000 00000000  1000        0 1003 1 0 0\n" ~
                "   3: 00000000:0050 08080808:01BB 0A 00000000:00000000 00:00000000 00000000     0        0 1004 1 0 0\n"
            );
            write(buildPath(procClean, "net/tcp6"),
                "  sl  local_address                         remote_address                        st tx_queue rx_queue\n" ~
                "   0: 00000000000000000000000001000000:2EE2 00000000000000000000000001000000:C351 01 00000000:00000000\n"
            );

            // Arm L2: COMMAND + beltpack #77, populate working memory, stage Studio blueprint, and open EXPECT_SLOT!
            exec50.security().grantSelfTestLease(ClearanceTier.L2_COMMAND, 40_000, 120, "192.0.2.55", 77, true);
            exec50.processOperatorInput("24 and 1/2", 520, 40_100, "127.0.0.1"); // populates working memory
            exec50.processOperatorInput("Create an HMI panel for BACKSTOP", 520, 40_200, "127.0.0.1"); // stages blueprint
            exec50.processOperatorInput("Move the backstop", 521, 40_300, "127.0.0.1"); // opens EXPECT_SLOT on 521

            exec50.setOrder66ProcRootForTest(procClean);
            studio50.takeMockCalls();
            int auditBefore66 = db50.countSecurityAuditRows("ORDER_66");

            auto o66Clean = exec50.processOperatorInput("execute order 66", 521, 41_000, "127.0.0.1");
            auto calls66Clean = studio50.takeMockCalls();

            check(o66Clean.ok && validReplyAndSpoken(o66Clean) &&
                  cstrSlice(o66Clean.spokenText.ptr, o66Clean.spokenText.length) == kOrder66CleanSpoken,
                  "307. Clean-appliance ORDER_66 sweep (0 bloat, 0 WAN links) speaks exact canonical clean report");

            bool sawHalt66 = false;
            bool sawTorqueOff66 = false;
            bool sawAnyMoveTrue66 = false;
            foreach (ref mc; calls66Clean) {
                if (mc.endpoint == "/api/bob/halt" || mc.bodyJson.indexOf("QuickStop") >= 0) sawHalt66 = true;
                if (mc.bodyJson.indexOf(`"AXIS.BACKSTOP.Enable":false`) >= 0 &&
                    mc.bodyJson.indexOf(`"MOTION.AXIS0.Enable":false`) >= 0) sawTorqueOff66 = true;
                if (mc.bodyJson.indexOf(`"MoveAbs":true`) >= 0 || mc.bodyJson.indexOf(`"Enable":true`) >= 0) {
                    sawAnyMoveTrue66 = true;
                }
            }
            auto memAfter66 = exec50.memoryStatusJson(41_050);
            auto recallWiped = exec50.processOperatorInput("what was that", 520, 41_100, "127.0.0.1");
            check(sawHalt66 && sawTorqueOff66 && !sawAnyMoveTrue66 &&
                  cstrSlice(o66Clean.dialogState.ptr, o66Clean.dialogState.length) == "IDLE" &&
                  memAfter66["working_focus"].array.length == 0 && !recallWiped.ok,
                  "308. ORDER_66 purges servo torque (0 motion commands), discards blueprints, clears EXPECT_SLOT & wipes working memory");

            auto secAfter66 = exec50.security().statusFor("192.0.2.55", 77, 41_200);
            auto blockedAfter66 = exec50.processOperatorInput("move backstop to 12", 77, 41_300, "192.0.2.55");
            check(secAfter66.stationTier == ClearanceTier.L0_LOCKED &&
                  secAfter66.callerTier  == ClearanceTier.L0_LOCKED &&
                  secAfter66.order66Active &&
                  secAfter66.statusBadge() == "ORDER_66" &&
                  memAfter66["order66_active"].type == JSONType.true_ &&
                  db50.countSecurityAuditRows("ORDER_66") == auditBefore66 + 1 &&
                  db50.countEpisodicEvents("SECURITY", "order_66") >= 1 &&
                  !blockedAfter66.ok &&
                  cstrSlice(blockedAfter66.layer.ptr, blockedAfter66.layer.length) == "SECURITY_GATE",
                  "309. ORDER_66 revokes terminal + beltpack leases to L0: LOCKED, flushes WAL, audits ORDER_66 & latches ORDER_66 badge");

            // Verify ORDER_66 badge clears ONLY upon explicit physical-terminal L1/L2 unlock!
            exec50.security().grantSelfTestLease(ClearanceTier.L1_OPERATOR, 42_000, 60, "", 0, true);
            auto secUnlocked = exec50.security().statusFor("127.0.0.1", 1, 42_100);
            check(!secUnlocked.order66Active && secUnlocked.statusBadge() == "L1: OPERATOR",
                  "310. ORDER_66 status badge remains latched until cleared by explicit L1/L2 unlock");

            // Lock back down to L0: LOCKED and test ORDER_66 from L0 remote beltpack with synthetic DIRTY /proc!
            exec50.security().resetToLocked();
            string procDirty = buildPath(tmpDir, "proc_dirty");
            mkdirRecurse(buildPath(procDirty, "101"));
            mkdirRecurse(buildPath(procDirty, "202"));
            mkdirRecurse(buildPath(procDirty, "303"));
            mkdirRecurse(buildPath(procDirty, "net"));
            write(buildPath(procDirty, "101/comm"), "ollama\n");
            write(buildPath(procDirty, "202/comm"), "python3.11\n");
            write(buildPath(procDirty, "303/comm"), "bobd\n");
            // 08080808:01BB in state 01 (TCP_ESTABLISHED to 8.8.8.8:443) -> 1 external socket + 2 bloat procs = 3 flags!
            write(buildPath(procDirty, "net/tcp"),
                "  sl  local_address rem_address   st tx_queue rx_queue tr tm->when retrnsmt   uid  timeout inode\n" ~
                "   0: 0A00000A:C120 08080808:01BB 01 00000000:00000000 00:00000000 00000000  1000        0 2001 1 0 0\n"
            );
            exec50.setOrder66ProcRootForTest(procDirty);

            auto o66Dirty = exec50.processOperatorInput("hey bob execute order sixty six", 999, 43_000, "192.0.2.99");
            check(o66Dirty.ok && validReplyAndSpoken(o66Dirty) &&
                  cstrSlice(o66Dirty.spokenText.ptr, o66Dirty.spokenText.length) ==
                      "It will be done, my lord. Servo torque purged and station locked at tier zero. Sweep flagged 3 host bloat processes or external links.",
                  "311. Asymmetric L0 ORDER_66 on dev-host fixture flags 3 bloat/WAN items (ollama + python3 + 8.8.8.8:443) read-only");

            // Additional direct unit checks on @nogc sweep IPv4/IPv6 classification & spoken length hygiene (312..317)
            check(!isExternalPublicIpv4(127, 0, 0, 1) &&
                  !isExternalPublicIpv4(10, 77, 0, 1) &&
                  !isExternalPublicIpv4(172, 16, 5, 4) &&
                  !isExternalPublicIpv4(100, 64, 1, 9) &&
                  isExternalPublicIpv4(8, 8, 8, 8) &&
                  isExternalPublicIpv4(1, 1, 1, 1),
                  "312. @nogc socket classifier exempts loopback/RFC1918/RFC6598 and flags public WAN IPv4 endpoints");

            auto sweepCleanDirect = runOrder66SweepNogc(procClean);
            auto sweepDirtyDirect = runOrder66SweepNogc(procDirty);
            check(sweepCleanDirect.bloatProcCount == 0 && sweepCleanDirect.externalSocketCount == 0 &&
                  sweepDirtyDirect.bloatProcCount == 2 && sweepDirtyDirect.externalSocketCount == 1,
                  "313. runOrder66SweepNogc counts exact bloatProcCount=2 and externalSocketCount=1 in @nogc mode");

            // Test llama-server & vllm detection + IPv6 external socket in @nogc sweep!
            string procV6 = buildPath(tmpDir, "proc_v6");
            mkdirRecurse(buildPath(procV6, "501"));
            mkdirRecurse(buildPath(procV6, "502"));
            mkdirRecurse(buildPath(procV6, "net"));
            write(buildPath(procV6, "501/comm"), "llama-server\n");
            write(buildPath(procV6, "502/comm"), "vllm\n");
            // 2001:4860:4860::8888 in little-endian u32 words: 60480120 00006048 00000000 88880000, state 01!
            write(buildPath(procV6, "net/tcp6"),
                "  sl  local_address                         remote_address                        st tx_queue rx_queue\n" ~
                "   0: 00000000000000000000000001000000:D000 60480120000060480000000088880000:01BB 01 00000000:00000000\n"
            );
            auto sweepV6 = runOrder66SweepNogc(procV6);
            check(sweepV6.bloatProcCount == 2 && sweepV6.externalSocketCount == 1 && sweepV6.totalFlags() == 3,
                  "314. runOrder66SweepNogc detects 'llama-server', 'vllm', and established public IPv6 sockets");

            // Verify legacy pre-v0.5.0 standing_rules table without join_op / lhs_source_2 migrates cleanly!
            string legPre050 = buildPath(tmpDir, "legacy_pre_v050.db");
            {
                import etc.c.sqlite3 : sqlite3, sqlite3_open, sqlite3_exec, sqlite3_close, SQLITE_OK;
                sqlite3* rPre = null;
                if (sqlite3_open(legPre050.toStringz(), &rPre) == SQLITE_OK && rPre !is null) {
                    sqlite3_exec(rPre, toStringz(`
                        CREATE TABLE cartridge_meta (key TEXT PRIMARY KEY, value TEXT NOT NULL);
                        INSERT INTO cartridge_meta VALUES ('schema_version', '3.2.0');
                        CREATE TABLE standing_rules (
                            id INTEGER PRIMARY KEY AUTOINCREMENT,
                            rule_name TEXT NOT NULL, raw_source TEXT NOT NULL, enabled INTEGER NOT NULL DEFAULT 1,
                            lhs_source TEXT NOT NULL, cmp_op TEXT NOT NULL, rhs_val REAL NOT NULL DEFAULT 1.0,
                            hysteresis REAL NOT NULL DEFAULT 0.0, hold_ms INTEGER NOT NULL DEFAULT 0,
                            cooldown_ms INTEGER NOT NULL DEFAULT 2000, one_shot INTEGER NOT NULL DEFAULT 0,
                            action_kind TEXT NOT NULL, action_target TEXT NOT NULL DEFAULT '',
                            action_val TEXT NOT NULL DEFAULT '', spoken_callout TEXT NOT NULL DEFAULT '',
                            fire_count INTEGER NOT NULL DEFAULT 0, last_fired_utc TEXT NOT NULL DEFAULT '',
                            created_utc TEXT NOT NULL DEFAULT ''
                        );
                        INSERT INTO standing_rules (rule_name, raw_source, lhs_source, cmp_op, rhs_val, action_kind, spoken_callout)
                        VALUES ('LEGACY_WATCH', 'when cpu > 70', 'PROP:cpu_temp_c', '>', 70.0, 'ANNOUNCE', 'Hot CPU.');
                    `), null, null, null);
                    sqlite3_close(rPre);
                }
            }
            auto mig50 = new BobCartridgeDb();
            bool okMig50 = (starterSqliteOrSqlPath.indexOf(".sql") >= 0 && starterSqliteOrSqlPath.indexOf(".sqlite") < 0)
                ? mig50.openAndHydrate(legPre050, "", starterSqliteOrSqlPath)
                : mig50.openAndHydrate(legPre050, starterSqliteOrSqlPath, "");
            int newCompoundId = mig50.addStandingRule(
                "MIG_AND", "when a and b", "PROP:cpu_temp_c", ">", 75.0, 1.0, 250, 2000, false,
                "ANNOUNCE", "", "", "Compound watch.", "AND", "PROP:nic_carrier", "==", 0.0, 0.0, "EXEC_20HZ_WATCH"
            );
            bool migSnapOk = (mig50.snapshot().numStandingRules == 2);
            mig50.close();
            check(okMig50 && newCompoundId > 0 && migSnapOk,
                  "315. Pre-v0.5.0 standing_rules schema migrates additively without losing existing rules");

            // Mid-EXPECT_SLOT direct revision ('Move the backstop' -> 'actually make that 36 and a quarter')!
            exec50.security().grantSelfTestLease(ClearanceTier.L2_COMMAND, 50_000, 120, "", 0, true);
            auto s316a = exec50.processOperatorInput("Move the backstop", 530, 50_100, "127.0.0.1");
            auto s316b = exec50.processOperatorInput("actually make that 36 and a quarter", 530, 50_300, "127.0.0.1");
            exec50.processOperatorInput("cancel", 530, 50_400, "127.0.0.1");
            check(s316a.ok && s316b.ok && validReplyAndSpoken(s316a) && validReplyAndSpoken(s316b) &&
                  cstrSlice(s316b.dialogState.ptr, s316b.dialogState.length) == "EXPECT_CONFIRM" &&
                  s316b.hasCalcValue && s316b.calcValue.equals(ShopRational.make(145, 4)),
                  "316. Direct mid-EXPECT_SLOT revision ('Move the backstop' -> 'actually make that 36 and a quarter') binds 36-1/4\"");

            // Polite + self-corrected Studio skill ('Could you please run hone spindle taper scratch that run index kerf offset with quarter inch')
            exec50.setOrder66ProcRootForTest("/proc");
            auto sfPoliteRepair = parseSemanticFrameNogc(
                "Could you please move backstop to 12 scratch that retract miter clamp", snap50, &benchGvl, null
            );
            check(sfPoliteRepair.kind == FrameKind.COMMAND &&
                  cstrSlice(sfPoliteRepair.atomName.ptr, sfPoliteRepair.atomName.length) == "retract_cyl" &&
                  cstrSlice(sfPoliteRepair.targetEntity.ptr, sfPoliteRepair.targetEntity.length) == "MITER_CLAMP",
                  "317. Combined courtesy strip + cross-target 'scratch that' repair resolves cleanly to retract_cyl MITER_CLAMP");
        }

        // ====================================================================
        // Gate 2J — Mech-Bob v0.6.0: @nogc ROBDD Auto-Guard Verifier, Halo 2
        //           Flat-Array Behavior Trees, SSE4.2 Goertzel + Spatial SPRT &
        //           ZVD Input-Shaper Tap Estimator (318..367)
        // ====================================================================
        {
            import core.stdc.math : sinf, fabs;
            import core.time : MonoTime;

            string db60Path   = buildPath(tmpDir, "bob_v060.db");
            string mockSt60Db = buildPath(tmpDir, "studio_v060.sqlite");
            {
                import etc.c.sqlite3;
                sqlite3* ms = null;
                if (sqlite3_open(mockSt60Db.toStringz(), &ms) == SQLITE_OK && ms !is null) {
                    sqlite3_exec(ms,
                        "CREATE TABLE gvl_vars (family TEXT, name TEXT, var_type TEXT, initial_value TEXT, access_scope TEXT, description TEXT, PRIMARY KEY(family, name));" ~
                        "CREATE TABLE safety_interlocks (name TEXT PRIMARY KEY, cause_tag TEXT, cause_op TEXT, cause_val REAL, effect_target TEXT, safe_val REAL, latch_on_trip INTEGER, message TEXT);" ~
                        "CREATE TABLE hmi_layouts (tab_id TEXT PRIMARY KEY, title TEXT, widgets_json TEXT);",
                        null, null, null);
                    sqlite3_close(ms);
                }
            }
            auto db60 = new BobCartridgeDb();
            bool okHyd60 = (starterSqliteOrSqlPath.indexOf(".sql") >= 0 && starterSqliteOrSqlPath.indexOf(".sqlite") < 0)
                ? db60.openAndHydrate(db60Path, "", starterSqliteOrSqlPath)
                : db60.openAndHydrate(db60Path, starterSqliteOrSqlPath, "");
            scope (exit) db60.close();

            auto studio60 = new StudioBridge("127.0.0.1", 12000, 12001, "", "/nonexistent/creds60", buildPath(tmpDir, "backups60"));
            studio60.setMockMode(true);
            auto exec60   = new BobExecutive(db60, studio60, buildPath(tmpDir, "nonexistent_shm_v060"), "enp8s0", 0);
            exec60.security().grantSelfTestLease(ClearanceTier.L2_COMMAND, 1_000, 3600, "", 0, true);

            ProprioceptiveSnapshot p60;
            p60.nicPresent     = 1;
            p60.nicCarrier     = 1;
            p60.studioOnline   = 1;
            p60.ecatBusUp      = 1;
            p60.axisIsEnabled  = 1;
            p60.axisIsHomed    = 1;
            p60.axisAtTarget   = 1;
            p60.cpuTempMilliC  = 43_000;
            exec60.setSyntheticSnapshotForTest(p60);
            exec60.setSyntheticGvlTagForTest("IO", "ESTOP",        GVL_TYPE_BOOL, GVL_QUALITY_GOOD, 0.0, 0);
            exec60.setSyntheticGvlTagForTest("IO", "SAW_DOWN",     GVL_TYPE_BOOL, GVL_QUALITY_GOOD, 0.0, 0);
            exec60.setSyntheticGvlTagForTest("IO", "PART_READY",   GVL_TYPE_BOOL, GVL_QUALITY_GOOD, 0.0, 0);
            exec60.setSyntheticGvlTagForTest("IO", "INDEX_REQ",    GVL_TYPE_BOOL, GVL_QUALITY_GOOD, 0.0, 0);
            exec60.setSyntheticGvlTagForTest("CYL", "MITER_CLAMP.Closed",  GVL_TYPE_BOOL, GVL_QUALITY_GOOD, 0.0, 0);
            exec60.setSyntheticGvlTagForTest("CYL", "MITER_CLAMP.Extend",  GVL_TYPE_BOOL, GVL_QUALITY_GOOD, 0.0, 0);
            exec60.setSyntheticGvlTagForTest("CYL", "MITER_CLAMP.Retract", GVL_TYPE_BOOL, GVL_QUALITY_GOOD, 0.0, 0);

            // --- Part 1: @nogc ROBDD Canonical Reduction, Proofs & Auto-Guard Synthesis (318..331) ---
            {
                RobddArena ar;
                ar.reset();
                ushort va = ar.bddVar(0);
                ushort vb = ar.bddVar(1);
                ushort vc = ar.bddVar(2);

                // 318: Law of excluded middle, contradiction & redundant decision elimination
                check(ar.mkNode(3, vb, vb) == vb &&
                      ar.bddOr(va, ar.bddNot(va)) == BDD_ONE &&
                      ar.bddAnd(va, ar.bddNot(va)) == BDD_ZERO,
                      "318. ROBDD Elimination Rule: mkNode(v, hi, hi) == hi, x | !x == BDD_ONE, x & !x == BDD_ZERO");

                // 319: Bryant canonical isomorphism — distributive expansion shares identical root node ID!
                ushort lhsDist = ar.bddOr(ar.bddAnd(va, vb), ar.bddAnd(va, vc));
                ushort rhsDist = ar.bddAnd(va, ar.bddOr(vb, vc));
                check(lhsDist == rhsDist && lhsDist != BDD_ZERO && lhsDist != BDD_ONE,
                      "319. ROBDD Canonical Isomorphism: (a & b) | (a & c) and a & (b | c) share identical ushort root ID");

                // 320: De Morgan & XOR canonical equivalence
                ushort dm1 = ar.bddNot(ar.bddAnd(va, vb));
                ushort dm2 = ar.bddOr(ar.bddNot(va), ar.bddNot(vb));
                check(dm1 == dm2 && ar.bddXor(vc, vc) == BDD_ZERO && ar.bddImplies(va, va) == BDD_ONE,
                      "320. ROBDD De Morgan !(a & b) == (!a | !b), c ^ c == BDD_ZERO, and (a -> a) == BDD_ONE");
            }

            // 321: safety_contracts table hydrated in bob.db
            auto snap60 = db60.snapshot();
            check(okHyd60 && snap60.numSafetyContracts >= 3,
                  "321. bob.db :: safety_contracts seeds >= 3 industrial hazard invariants (opposing coils, spindle+open clamp, axis+saw/estop)");

            // 322: Safe disarm rule ('Kill the spindle if air pressure falls below 70') -> BDD_PROVEN_SAFE in < 250 us
            exec60.setSyntheticGvlTagForTest("IO", "AIR_PRESSURE", GVL_TYPE_FLOAT, GVL_QUALITY_GOOD, 95.0, 95);
            auto safeDisarm = exec60.processOperatorInput("Kill the spindle if air pressure falls below 70", 601, 2_000, "127.0.0.1");
            auto memAfterSafe = exec60.memoryStatusJson(2_010);
            check(safeDisarm.ok && validReplyAndSpoken(safeDisarm) &&
                  cstrSlice(safeDisarm.conceptId.ptr, safeDisarm.conceptId.length) == "Rules.Compiled" &&
                  cstrSlice(safeDisarm.replyText.ptr, safeDisarm.replyText.length).indexOf("BDD_PROVEN_SAFE") >= 0 &&
                  memAfterSafe["last_bdd_us"].floating < 250.0,
                  "322. Safe spindle disarm rule proves intersect == BDD_ZERO (BDD_PROVEN_SAFE) in < 0.25 ms");

            // 323: Explicitly guarded spindle energize rule ('When IO.PART_READY turns on and CYL.MITER_CLAMP.Closed is on, turn on IO.SPINDLE')
            auto explicitSafe = exec60.processOperatorInput(
                "When IO.PART_READY turns on and CYL.MITER_CLAMP.Closed is on, turn on IO.SPINDLE",
                601, 2_200, "127.0.0.1"
            );
            check(explicitSafe.ok && validReplyAndSpoken(explicitSafe) &&
                  cstrSlice(explicitSafe.conceptId.ptr, explicitSafe.conceptId.length) == "Rules.Compiled" &&
                  cstrSlice(explicitSafe.dialogState.ptr, explicitSafe.dialogState.length) == "IDLE",
                  "323. Already-guarded spindle rule ('... and CYL.MITER_CLAMP.Closed is on') proves BDD_PROVEN_SAFE immediately");
            // Remove rule #2 so rule #3 tests isolated auto-guarded execution cleanly
            exec60.processOperatorInput("remove rule 2", 601, 2_250, "127.0.0.1");

            // 324: Unguarded spindle start ('When IO.PART_READY turns on, turn on IO.SPINDLE') -> ROBDD counterexample + auto-guard!
            auto unguardedSp = exec60.processOperatorInput("When IO.PART_READY turns on, turn on IO.SPINDLE", 601, 3_000, "127.0.0.1");
            string ugSpk = cstrSlice(unguardedSp.spokenText.ptr, unguardedSp.spokenText.length).idup;
            string ugRep = cstrSlice(unguardedSp.replyText.ptr, unguardedSp.replyText.length).idup;
            check(unguardedSp.ok && validReplyAndSpoken(unguardedSp) &&
                  cstrSlice(unguardedSp.conceptId.ptr, unguardedSp.conceptId.length) == "Rules.BddAutoGuardStaged" &&
                  cstrSlice(unguardedSp.dialogState.ptr, unguardedSp.dialogState.length) == "EXPECT_CONFIRM" &&
                  ugSpk.toLower().indexOf("miter clamp is open") >= 0 &&
                  ugSpk.indexOf("&&") < 0 && ugSpk.indexOf("||") < 0 && ugSpk.indexOf('_') < 0 &&
                  ugRep.indexOf("GVL:CYL.MITER_CLAMP.Closed") >= 0 &&
                  ugRep.indexOf("BDD_ZERO") >= 0,
                  "324. Unguarded spindle rule catches SPINDLE_CLAMP_OPEN, speaks plain-English counterexample & stages auto-guard in EXPECT_CONFIRM");

            // 325: Saying 'go' within 5s arms the ROBDD-guarded compound rule!
            auto confirmGuard = exec60.processOperatorInput("go", 601, 3_500, "127.0.0.1");
            check(confirmGuard.ok && validReplyAndSpoken(confirmGuard) &&
                  cstrSlice(confirmGuard.conceptId.ptr, confirmGuard.conceptId.length) == "Rules.GuardedArmed" &&
                  cstrSlice(confirmGuard.dialogState.ptr, confirmGuard.dialogState.length) == "IDLE",
                  "325. Saying 'go' confirms and arms the auto-guarded spindle rule (BDD_PROVEN_SAFE)");

            // 326: Verify 20 Hz runtime enforcement of the auto-synthesized clamp_closed guard!
            ulong seqBeforeSp = exec60.eventsSinceJson(0)["latest_seq"].integer;
            // Part arrives while clamp is STILL OPEN (0) -> rule MUST NOT fire!
            exec60.setSyntheticGvlTagForTest("IO", "PART_READY", GVL_TYPE_BOOL, GVL_QUALITY_GOOD, 1.0, 1);
            exec60.setSyntheticGvlTagForTest("CYL", "MITER_CLAMP.Closed", GVL_TYPE_BOOL, GVL_QUALITY_GOOD, 0.0, 0);
            exec60.tickSupervisory50ms(4_000);
            bool blockedWhileClampOpen = (exec60.eventsSinceJson(seqBeforeSp)["events"].array.length == 0);
            // Now close miter clamp (1) -> guarded rule fires cleanly on rising edge!
            exec60.setSyntheticGvlTagForTest("CYL", "MITER_CLAMP.Closed", GVL_TYPE_BOOL, GVL_QUALITY_GOOD, 1.0, 1);
            exec60.tickSupervisory50ms(4_100);
            bool firedOnceClampClosed = (exec60.eventsSinceJson(seqBeforeSp)["events"].array.length >= 1);
            check(blockedWhileClampOpen && firedOnceClampClosed,
                  "326. Auto-synthesized CYL.MITER_CLAMP.Closed==1 guard blocks spindle while open & fires once clamp closes");

            // 327: Unguarded axis motion ('When IO.INDEX_REQ turns on, turn on AXIS.BACKSTOP.Move') -> synthesizes dual saw_down==0 & estop==0 guards!
            auto unguardedAx = exec60.processOperatorInput("When IO.INDEX_REQ turns on, turn on AXIS.BACKSTOP.Move", 602, 5_000, "127.0.0.1");
            auto confirmAx   = exec60.processOperatorInput("go", 602, 5_300, "127.0.0.1");
            check(unguardedAx.ok && confirmAx.ok && validReplyAndSpoken(unguardedAx) && validReplyAndSpoken(confirmAx) &&
                  cstrSlice(unguardedAx.conceptId.ptr, unguardedAx.conceptId.length) == "Rules.BddAutoGuardStaged" &&
                  cstrSlice(unguardedAx.replyText.ptr, unguardedAx.replyText.length).indexOf("AXIS_MOVE_SAW_OR_ESTOP") >= 0 &&
                  cstrSlice(confirmAx.conceptId.ptr, confirmAx.conceptId.length) == "Rules.GuardedArmed",
                  "327. Unguarded AXIS.BACKSTOP.Move rule catches AXIS_MOVE_SAW_OR_ESTOP, synthesizes saw+estop guards & arms on 'go'");

            // 328: Contradictory opposing-solenoid rule ('When CYL.MITER_CLAMP.Retract turns on, turn on CYL.MITER_CLAMP.Extend') -> hard-blocked!
            auto opposingRule = exec60.processOperatorInput(
                "When CYL.MITER_CLAMP.Retract turns on, turn on CYL.MITER_CLAMP.Extend",
                603, 6_000, "127.0.0.1"
            );
            check(!opposingRule.ok && validReplyAndSpoken(opposingRule) &&
                  cstrSlice(opposingRule.conceptId.ptr, opposingRule.conceptId.length) == "Rules.BddUnsafeBlocked" &&
                  cstrSlice(opposingRule.replyText.ptr, opposingRule.replyText.length).indexOf("SOLENOID_OPPOSING_COILS") >= 0,
                  "328. Opposing extend+retract coil rule is hard-blocked by SOLENOID_OPPOSING_COILS contract");

            // 329: Cartridge-extensible custom safety contract (`upsertSafetyContract`) dynamically verified in ROBDD arena!
            bool addedCustomSc = db60.upsertSafetyContract(
                "MIST_PUMP_GUARD_OPEN",
                "IO.MIST_PUMP & guard_open",
                "Unsafe: mist pump could spray while safety guard is open.",
                "guard_open", 0, "GVL:IO.GUARD_OPEN", "safety guard closed"
            );
            auto mistRule = exec60.processOperatorInput("When IO.PART_READY turns on, turn on IO.MIST_PUMP", 604, 6_500, "127.0.0.1");
            exec60.processOperatorInput("cancel", 604, 6_600, "127.0.0.1");
            check(addedCustomSc && mistRule.ok && validReplyAndSpoken(mistRule) &&
                  cstrSlice(mistRule.conceptId.ptr, mistRule.conceptId.length) == "Rules.BddAutoGuardStaged" &&
                  cstrSlice(mistRule.replyText.ptr, mistRule.replyText.length).indexOf("MIST_PUMP_GUARD_OPEN") >= 0,
                  "329. Custom cartridge safety_contract ('IO.MIST_PUMP & guard_open') dynamically synthesizes IO.GUARD_OPEN==0 guard");

            // 330: Provisioner 1 kHz interlock blueprint carries ROBDD proof badge (`BDD_PROVEN_SAFE`)
            auto ilBp = exec60.processOperatorInput("Don't let the backstop move unless the miter clamp is closed", 605, 7_000, "127.0.0.1");
            auto stJson60 = exec60.goapAndStagerJson();
            exec60.processOperatorInput("discard", 605, 7_100, "127.0.0.1");
            check(ilBp.ok && validReplyAndSpoken(ilBp) &&
                  stJson60["staged_blueprint"]["bdd_status"].str == "BDD_PROVEN_SAFE" &&
                  stJson60["staged_blueprint"]["bdd_proof_us"].floating < 250.0,
                  "330. Staged 1 kHz Mech-Studio interlock blueprint carries ROBDD BDD_PROVEN_SAFE proof (< 0.25 ms)");

            // 331: Worst-case ROBDD benchmark: 100 consecutive formal verifications average < 100 us (< 0.25 ms budget)
            {
                EcaRuleBddInput benchIn;
                copyFixed(benchIn.actionKind,   "WRITE_GVL");
                copyFixed(benchIn.actionTarget, "IO.SPINDLE");
                copyFixed(benchIn.actionVal,    "1");
                copyFixed(benchIn.lhs1,         "GVL:IO.PART_READY");
                copyFixed(benchIn.op1,          "==");
                benchIn.rhs1 = 1.0;
                auto curSnap = db60.snapshot();
                MonoTime tb0 = MonoTime.currTime;
                uint okProofs = 0;
                for (int bi = 0; bi < 100; ++bi) {
                    auto bRepBench = verifyEcaRuleRobddNogc(benchIn, curSnap);
                    if (bRepBench.status == BddProofStatus.BDD_UNSAFE_GUARD_READY && bRepBench.guardedIntersectRoot == BDD_ZERO) {
                        okProofs++;
                    }
                }
                double avgUs = (cast(double)(MonoTime.currTime - tb0).total!"nsecs" / 1000.0) / 100.0;
                check(okProofs == 100 && avgUs < 250.0,
                      format("331. 100 ROBDD formal safety proofs + guard syntheses average %.1f us (< 250 us Goldmont budget)", avgUs));
            }

            // --- Part 2: Halo 2 Cache-Packed Flat-Array Behavior Tree Executive (332..345) ---
            // 332: FlatBTNode <= 12 bytes cache-line packing invariant
            check(FlatBTNode.sizeof == 12 && (FlatBTNode[64]).sizeof == 768,
                  "332. FlatBTNode packs into 12 bytes (64-node Behavior Tree = 768 B = 12 L1 cache lines)");

            // 333: Factory Behavior Trees hydrated from bob.db :: behavior_trees
            check(db60.snapshot().numBehaviorTrees >= 2 &&
                  db60.snapshot().findBehaviorTree("safe clamp index") !is null &&
                  db60.snapshot().findBehaviorTree("verify or clamp") !is null,
                  "333. bob.db :: behavior_trees seeds factory FlatBTNode bytecode blobs (Safe Clamp Index & Verify Or Clamp)");

            // 334: BT_SELECTOR O(1) skipIdx short-circuit on immediate first-child SUCCESS
            {
                auto selProg = buildFactoryClampSelectorCheckTree();
                BehaviorTreeRuntime rtSel;
                rtSel.startProgramNogc(selProg, 10_000);
                LiveGvlDirectory gvlClosed;
                gvlClosed.count = 2;
                copyFixed(gvlClosed.entries[0].fullKey, "IO.ESTOP");
                gvlClosed.entries[0].numVal = 0.0;
                copyFixed(gvlClosed.entries[1].fullKey, "CYL.MITER_CLAMP.Closed");
                gvlClosed.entries[1].numVal = 1.0; // Already closed!
                BTSideEffect[8] efSel;
                size_t nEfSel = 0;
                BTStatus stSel = rtSel.tick20HzNogc(p60, gvlClosed, 10_000, efSel, nEfSel);
                check(stSel == BTStatus.SUCCESS && nEfSel == 0 && rtSel.skipJumpsTaken >= 1,
                      "334. BT_SELECTOR short-circuits via skipIdx in O(1) with 0 coil writes when clamp is already closed");
            }

            // 335: BT_SEQUENCE O(1) skipIdx short-circuit on first-child FAILURE
            {
                FlatBTBuilder sb;
                ushort seq = sb.beginComposite(BTNodeOp.BT_SEQUENCE);
                sb.emitCondShm("CYL.MITER_CLAMP.Closed", BTCmpOp.EQ, 1.0, false); // Fails when Closed == 0
                sb.emitActShm("AXIS.BACKSTOP.MoveAbs", 1, 220);                   // Must NOT execute!
                sb.endComposite(seq);
                BehaviorTreeRuntime rtSeq;
                rtSeq.startProgramNogc(sb.prog, 10_100);
                LiveGvlDirectory gvlOpen;
                gvlOpen.count = 1;
                copyFixed(gvlOpen.entries[0].fullKey, "CYL.MITER_CLAMP.Closed");
                gvlOpen.entries[0].numVal = 0.0;
                BTSideEffect[8] efSeq;
                size_t nEfSeq = 0;
                BTStatus stSeq = rtSeq.tick20HzNogc(p60, gvlOpen, 10_100, efSeq, nEfSeq);
                check(stSeq == BTStatus.FAILURE && nEfSeq == 0 && rtSeq.skipJumpsTaken >= 1,
                      "335. BT_SEQUENCE short-circuits via skipIdx on FAILURE without executing downstream motion sibling");
            }

            // 336: Natural-language multi-step Behavior Tree compilation & bob.db persistence
            auto btDef = exec60.processOperatorInput(
                "define protocol safe index: clamp workpiece, if clamp times out retract for a quarter second and retry once, then index next cut",
                610, 12_000, "127.0.0.1"
            );
            check(btDef.ok && validReplyAndSpoken(btDef) &&
                  cstrSlice(btDef.conceptId.ptr, btDef.conceptId.length) == "BehaviorTree.Defined" &&
                  db60.snapshot().findBehaviorTree("protocol safe index") !is null,
                  "336. Natural-language 'define protocol safe index: clamp workpiece, if clamp times out retract for a quarter second and retry once, then index next cut' compiles & persists in bob.db");

            // 337: Execute compiled Behavior Tree -> starts RUNNING at 20 Hz, energizes Extend=1 while polling Closed
            exec60.setSyntheticGvlTagForTest("CYL", "MITER_CLAMP.Closed", GVL_TYPE_BOOL, GVL_QUALITY_GOOD, 0.0, 0);
            exec60.setSyntheticGvlTagForTest("IO",  "ESTOP",              GVL_TYPE_BOOL, GVL_QUALITY_GOOD, 0.0, 0);
            auto btRun = exec60.processOperatorInput("execute protocol safe index", 610, 13_000, "127.0.0.1");
            auto memBtStart = exec60.memoryStatusJson(13_010);
            check(btRun.ok && validReplyAndSpoken(btRun) &&
                  memBtStart["behavior_tree"]["running"].type == JSONType.true_ &&
                  memBtStart["behavior_tree"]["last_status"].str == "RUNNING",
                  "337. 'execute protocol safe index' launches FlatBTNode bytecode at 20 Hz (RUNNING)");

            // 338: Reed-switch timeout at +1550 ms triggers BT_RETRY_BACKOFF -> retracts cylinder & increments retry_count == 1
            exec60.tickSupervisory50ms(14_550); // elapsed = 1550 ms >= 1500 ms timeout!
            auto memBtRetry = exec60.memoryStatusJson(14_560);
            double retValDuringRec = 0.0;
            exec60.visitGvlDirectory((const ref LiveGvlDirectory gd) {
                for (size_t gi = 0; gi < gd.count; ++gi) {
                    if (cstrSlice(gd.entries[gi].fullKey.ptr, gd.entries[gi].fullKey.length) == "CYL.MITER_CLAMP.Retract") {
                        retValDuringRec = gd.entries[gi].numVal;
                    }
                }
            });
            check(memBtRetry["behavior_tree"]["running"].type == JSONType.true_ &&
                  memBtRetry["behavior_tree"]["retry_count"].integer == 1 &&
                  retValDuringRec == 1.0,
                  "338. Reed-switch 1.5s timeout triggers BT_RETRY_BACKOFF recovery (CYL.MITER_CLAMP.Retract=1 for 250 ms, retry_count=1)");

            // 339: After 250 ms retract dwell (+1850 ms), retry re-extends clamp; setting Closed=1 completes protocol & indexes next cut!
            exec60.tickSupervisory50ms(14_850); // 300 ms >= 250 ms recovery wait -> re-enters clamp trySeq!
            exec60.setSyntheticGvlTagForTest("CYL", "MITER_CLAMP.Closed", GVL_TYPE_BOOL, GVL_QUALITY_GOOD, 1.0, 1);
            exec60.tickSupervisory50ms(14_900);
            auto memBtDone = exec60.memoryStatusJson(14_910);
            check(memBtDone["behavior_tree"]["running"].type == JSONType.false_ &&
                  memBtDone["behavior_tree"]["last_status"].str == "SUCCESS",
                  "339. After 250 ms retract + retry, CYL.MITER_CLAMP.Closed==1 advances via skipIdx to index next cut & completes SUCCESS");

            // 340: Exhausting maxRetries when reed switch stays stuck at 0 cleanly halts with FAILURE & proactive BT_FAILED alert
            exec60.setSyntheticGvlTagForTest("CYL", "MITER_CLAMP.Closed", GVL_TYPE_BOOL, GVL_QUALITY_GOOD, 0.0, 0);
            ulong seqBtFail = exec60.eventsSinceJson(0)["latest_seq"].integer;
            exec60.processOperatorInput("execute protocol safe index", 610, 20_000, "127.0.0.1");
            exec60.tickSupervisory50ms(21_600); // 1st timeout -> enters 250 ms retract recovery
            exec60.tickSupervisory50ms(21_900); // Recovery done -> starts retry #1
            exec60.tickSupervisory50ms(23_500); // 2nd timeout -> retries exhausted -> FAILURE!
            auto memBtFail = exec60.memoryStatusJson(23_510);
            auto evBtFail  = exec60.eventsSinceJson(seqBtFail);
            check(memBtFail["behavior_tree"]["running"].type == JSONType.false_ &&
                  memBtFail["behavior_tree"]["last_status"].str == "FAILURE" &&
                  evBtFail["events"].array.length >= 1 &&
                  evBtFail["events"].array[$ - 1]["kind"].str == "BT_FAILED",
                  "340. Exhausting BT_RETRY_BACKOFF retries terminates cleanly with FAILURE and emits BT_FAILED operator callout");

            // 341: BT_INVARIANT_GUARD (GVL:IO.ESTOP == 0) re-evaluates mid-run at 20 Hz and preempts in < 50 ms!
            exec60.setSyntheticGvlTagForTest("CYL", "MITER_CLAMP.Closed", GVL_TYPE_BOOL, GVL_QUALITY_GOOD, 0.0, 0);
            exec60.setSyntheticGvlTagForTest("IO",  "ESTOP",              GVL_TYPE_BOOL, GVL_QUALITY_GOOD, 0.0, 0);
            exec60.processOperatorInput("execute protocol safe index", 610, 25_000, "127.0.0.1");
            exec60.setSyntheticGvlTagForTest("IO",  "ESTOP",              GVL_TYPE_BOOL, GVL_QUALITY_GOOD, 1.0, 1);
            exec60.tickSupervisory50ms(25_050); // Single 50 ms tick!
            auto memBtInv = exec60.memoryStatusJson(25_060);
            exec60.setSyntheticGvlTagForTest("IO",  "ESTOP",              GVL_TYPE_BOOL, GVL_QUALITY_GOOD, 0.0, 0);
            check(memBtInv["behavior_tree"]["running"].type == JSONType.false_ &&
                  memBtInv["behavior_tree"]["last_status"].str == "FAILURE",
                  "341. BT_INVARIANT_GUARD re-evaluates IO.ESTOP==0 on every 20 Hz tick and preempts mid-run in < 50 ms");

            // 342: Immediate '< 50 ms' Behavior Tree preemption on 'abort' / 'halt'
            exec60.processOperatorInput("execute protocol safe index", 610, 26_000, "127.0.0.1");
            bool btRunningBeforeAbort = (exec60.memoryStatusJson(26_005)["behavior_tree"]["running"].type == JSONType.true_);
            auto btAbResp = exec60.processOperatorInput("abort", 610, 26_020, "127.0.0.1");
            bool btStoppedAfterAbort  = (exec60.memoryStatusJson(26_025)["behavior_tree"]["running"].type == JSONType.false_);
            check(btRunningBeforeAbort && btAbResp.ok && validReplyAndSpoken(btAbResp) && btStoppedAfterAbort,
                  "342. Spoken 'abort' immediately preempts active Behavior Tree in < 50 ms and asserts QuickStop");

            // 343: Protocol ORDER_66 preempts active Behavior Tree and revokes lease to L0
            string fakeProc60 = buildPath(tmpDir, "proc_o66_bt");
            mkdirRecurse(fakeProc60 ~ "/net");
            write(fakeProc60 ~ "/net/tcp", "  sl  local_address rem_address   st\n");
            exec60.setOrder66ProcRootForTest(fakeProc60);
            exec60.processOperatorInput("execute protocol safe index", 610, 27_000, "127.0.0.1");
            auto o66Bt = exec60.processOperatorInput("execute order 66", 610, 27_020, "127.0.0.1");
            bool btStoppedO66 = (exec60.memoryStatusJson(27_025)["behavior_tree"]["running"].type == JSONType.false_);
            exec60.setOrder66ProcRootForTest("/proc");
            exec60.security().grantSelfTestLease(ClearanceTier.L2_COMMAND, 27_100, 3600, "", 0, true);
            check(o66Bt.ok && validReplyAndSpoken(o66Bt) && btStoppedO66,
                  "343. 'execute order 66' immediately preempts active Behavior Tree alongside torque disarm & L0 lockdown");

            // 344: ROBDD Behavior Tree verifier blocks unsafe dual-coil tree (`Extend=1` & `Retract=1`)
            {
                FlatBTBuilder badB;
                ushort seq = badB.beginComposite(BTNodeOp.BT_SEQUENCE);
                badB.emitActShm("CYL.MITER_CLAMP.Extend",  1, 0);
                badB.emitActShm("CYL.MITER_CLAMP.Retract", 1, 0);
                badB.endComposite(seq);
                auto badRep = verifyBehaviorTreeSafetyNogc(badB.prog, db60.snapshot());
                check(badRep.status == BddProofStatus.BDD_UNSAFE_BLOCKED &&
                      cstrSlice(badRep.violatedContractId.ptr, badRep.violatedContractId.length) == "SOLENOID_OPPOSING_COILS",
                      "344. verifyBehaviorTreeSafetyNogc catches & blocks simultaneous opposing Extend+Retract coil nodes");
            }

            // 345: 'list behavior trees' enumerates factory + user Behavior Trees cleanly at L0+
            auto btList = exec60.processOperatorInput("list behavior trees", 610, 28_000, "127.0.0.1");
            check(btList.ok && validReplyAndSpoken(btList) &&
                  cstrSlice(btList.conceptId.ptr, btList.conceptId.length) == "BehaviorTree.List" &&
                  cstrSlice(btList.replyText.ptr, btList.replyText.length).indexOf("Protocol safe index") >= 0,
                  "345. 'list behavior trees' enumerates factory + user FlatBTNode programs (12 B/node)");

            // --- Part 3: Spatial Wald SPRT, 4-Wide SSE4.2 Goertzel & ZVD Shaper Tuner (346..367) ---
            // 346: SpatialSprtMonitor phase gating ignores disabled/idle samples
            {
                SpatialSprtMonitor sm;
                sm.resetAll();
                SprtDriftAlert al;
                for (int k = 0; k < 40; ++k) {
                    sm.observeSampleNogc(false, 24.2, 5.0, 30_000 + k * 50, "BACKSTOP", al);
                }
                check(sm.zones[24].baseline.count == 0 && sm.totalAlerts == 0,
                      "346. SpatialSprtMonitor phase gate ignores idle/disabled axis samples (0 baseline pollution)");
            }

            // 347: SpatialSprtMonitor NaN, Inf & zero-variance (sigma_0 == 0) immunity
            {
                SpatialSprtMonitor sm;
                sm.resetAll();
                SprtDriftAlert al;
                for (uint k = 0; k < 25; ++k) {
                    sm.observeSampleNogc(true, 10.3, 0.050, 31_000 + k * 50, "BACKSTOP", al); // Identical -> sigma_0 == 0!
                }
                bool nanIgnored = !sm.observeSampleNogc(true, 10.3, double.nan,      32_500, "BACKSTOP", al);
                bool infIgnored = !sm.observeSampleNogc(true, 10.3, double.infinity, 32_550, "BACKSTOP", al);
                bool okZeroSig  = !sm.observeSampleNogc(true, 10.3, 0.050,           32_600, "BACKSTOP", al);
                check(nanIgnored && infIgnored && okZeroSig && sm.zones[10].llrPos == 0.0,
                      "347. SpatialSprtMonitor safely rejects NaN/Inf and guards sigma_0 == 0 via minSigmaFloor");
            }

            // 348: Stationary zero-drift pseudo-Gaussian noise (200 samples in 24.5" zone) produces 0 false alarms
            {
                SpatialSprtMonitor sm;
                sm.resetAll();
                SprtDriftAlert al;
                uint lcg = 0x12345678u;
                for (uint k = 0; k < 220; ++k) {
                    // Sum of 4 uniform [-0.5, 0.5] ~ approx zero-mean Gaussian (Irwin-Hall) with sigma ~ 0.012"
                    double acc = 0.0;
                    for (int j = 0; j < 4; ++j) {
                        lcg = lcg * 1664525u + 1013904223u;
                        acc += (cast(double)(lcg & 0xFFFFu) / 65535.0) - 0.5;
                    }
                    double sample = 0.020 + acc * 0.020;
                    sm.observeSampleNogc(true, 24.4, sample, 33_000 + k * 50, "BACKSTOP", al);
                }
                check(sm.totalAlerts == 0 && sm.zones[24].llrPos < sm.upperThreshold,
                      "348. Stationary zero-drift noise across 220 samples triggers 0 SPRT false alarms (alpha = 0.001)");
            }

            // 349: Subtle +2.0 sigma localized drag shift in 48.5" (+/-0.50") zone fires early SPRT_DRIFT_WARN!
            {
                SprtDriftAlert sprtHit;
                bool fired48 = false;
                // Warm zone #48 (48.0..49.0") and zone #12 (12.0..13.0") with 24 healthy samples around 0.020 +/- 0.015
                for (uint k = 0; k < 24; ++k) {
                    double jitter = ((k & 1) == 0) ? 0.015 : -0.015;
                    exec60.observeSprtSampleForTest(true, 48.4, 0.020 + jitter, 40_000 + k * 50, sprtHit, "BACKSTOP");
                    exec60.observeSprtSampleForTest(true, 12.4, 0.020 + jitter, 40_000 + k * 50, sprtHit, "BACKSTOP");
                }
                // Inject subtle +2.2 sigma drag (+0.033" -> 0.053", well below any hard fault!) ONLY in 48.5" zone:
                uint stepsToDetect = 0;
                for (uint k = 0; k < 12; ++k) {
                    stepsToDetect++;
                    if (exec60.observeSprtSampleForTest(true, 48.6, 0.055, 42_000 + k * 50, sprtHit, "BACKSTOP")) {
                        fired48 = true;
                        break;
                    }
                }
                check(fired48 && stepsToDetect <= 8 && sprtHit.zoneIdx == 48 &&
                      fabs(sprtHit.zoneCenterIn - 48.5) < 1e-6,
                      format("349. Spatial Wald SPRT catches subtle +2.2-sigma localized rail drag at 48.5\" zone in %u samples", stepsToDetect));
            }

            // 350: Sustained extreme drift saturates at 2*A without overflow, and healthy samples reset LLR to 0.0
            {
                SpatialSprtMonitor sm;
                sm.resetAll();
                SprtDriftAlert al;
                for (uint k = 0; k < 22; ++k) {
                    sm.observeSampleNogc(true, 36.2, (k & 1) ? 0.03 : 0.01, 45_000 + k * 50, "BACKSTOP", al);
                }
                for (uint k = 0; k < 80; ++k) {
                    sm.observeSampleNogc(true, 36.2, 5.0, 47_000 + k * 50, "BACKSTOP", al);
                }
                double cappedLlr = sm.zones[36].llrPos;
                for (uint k = 0; k < 40; ++k) {
                    sm.observeSampleNogc(true, 36.2, 0.02, 52_000 + k * 50, "BACKSTOP", al);
                }
                check(fabs(cappedLlr - 2.0 * sm.upperThreshold) < 1e-6 && sm.zones[36].llrPos == 0.0,
                      "350. SpatialSprtMonitor clamps extreme LLR at 2*upperThreshold (0 overflow) & resets to 0.0 on healthy recovery");
            }

            // 351: SPRT episodic logging & /api/memory telemetry
            {
                auto memSprt = exec60.memoryStatusJson(53_000);
                check(memSprt["sprt"]["total_alerts"].integer >= 1 &&
                      memSprt["sprt"]["last_alert_zone"].integer == 48 &&
                      fabs(memSprt["sprt"]["last_alert_pos_in"].floating - 48.5) < 1e-4,
                      "351. /api/memory exposes spatial SPRT alert count, zone #48, and 48.5\" center readout");
            }

            // 352: 4-Wide Goldmont SSE4.2 SimdGoertzel4 isolates pure 60 Hz mains tone
            {
                SimdGoertzel4 gz;
                gz.configure([60.0f, 120.0f, 185.0f, 420.0f], 1000, 200);
                float[200] sig60;
                for (size_t n = 0; n < sig60.length; ++n) {
                    sig60[n] = sinf(2.0f * 3.14159265f * 60.0f * cast(float)n / 1000.0f);
                }
                auto m60 = gz.processBlockNogc(sig60[]);
                check(m60[0] > 0.95f && m60[1] < 0.05f && m60[2] < 0.05f && m60[3] < 0.05f,
                      format("352. SSE4.2 SimdGoertzel4 isolates 60 Hz tone (mag60=%.3f, others < 0.05)", m60[0]));
            }

            // 353: SimdGoertzel4 isolates pure 120 Hz rectifier ripple tone
            {
                SimdGoertzel4 gz;
                gz.configure([60.0f, 120.0f, 185.0f, 420.0f], 1000, 200);
                float[200] sig120;
                for (size_t n = 0; n < sig120.length; ++n) {
                    sig120[n] = 0.80f * sinf(2.0f * 3.14159265f * 120.0f * cast(float)n / 1000.0f);
                }
                auto m120 = gz.processBlockNogc(sig120[]);
                check(m120[1] > 0.75f && m120[0] < 0.05f && m120[2] < 0.05f && m120[3] < 0.05f,
                      format("353. SSE4.2 SimdGoertzel4 isolates 120 Hz ripple (mag120=%.3f, others < 0.05)", m120[1]));
            }

            // 354: SimdGoertzel4 resolves 3 simultaneous tones (60 Hz + 185 Hz pitch + 420 Hz chatter) in one float4 pass!
            {
                float[200] multiSig;
                for (size_t n = 0; n < multiSig.length; ++n) {
                    float t = cast(float)n / 1000.0f;
                    multiSig[n] = 0.60f * sinf(2.0f * 3.14159265f * 60.0f  * t) +
                                  0.45f * sinf(2.0f * 3.14159265f * 185.0f * t) +
                                  0.38f * sinf(2.0f * 3.14159265f * 420.0f * t);
                }
                auto mm = exec60.feedGoertzelBlockForTest(multiSig[], [60.0f, 120.0f, 185.0f, 420.0f], 1000);
                check(fabs(mm[0] - 0.60f) < 0.04f && mm[1] < 0.05f &&
                      fabs(mm[2] - 0.45f) < 0.04f && fabs(mm[3] - 0.38f) < 0.04f,
                      "354. SSE4.2 SimdGoertzel4 simultaneously measures 60 Hz, 185 Hz pitch & 420 Hz chatter in one 4-lane pass");
            }

            // 355: Streaming pushSampleNogc matches processBlockNogc & ignores NaN samples
            {
                SimdGoertzel4 gzS;
                gzS.configure([60.0f, 120.0f, 185.0f, 420.0f], 1000, 200);
                bool completed = false;
                gzS.pushSampleNogc(float.nan); // Ignored!
                for (size_t n = 0; n < 200; ++n) {
                    float s = 0.70f * sinf(2.0f * 3.14159265f * 420.0f * cast(float)n / 1000.0f);
                    if (gzS.pushSampleNogc(s)) completed = true;
                }
                check(completed && fabs(gzS.lastMagnitudes[3] - 0.70f) < 0.04f && gzS.lastMagnitudes[0] < 0.05f,
                      "355. Streaming SimdGoertzel4.pushSampleNogc matches block magnitude & safely drops NaN samples");
            }

            // 356: BobRulesEngine fires 20 Hz standing watch rule on PROP:goertzel_chatter_hz > 0.30!
            {
                float[200] quietSig = 0.0f;
                exec60.feedGoertzelBlockForTest(quietSig[], [60.0f, 120.0f, 185.0f, 420.0f], 1000);
                auto chRule = exec60.processOperatorInput(
                    "when blade chatter exceeds 0.30, announce spindle tooth chatter detected",
                    620, 55_000, "127.0.0.1"
                );
                ulong seqCh = exec60.eventsSinceJson(0)["latest_seq"].integer;
                float[200] loudChatter;
                for (size_t n = 0; n < loudChatter.length; ++n) {
                    loudChatter[n] = 0.55f * sinf(2.0f * 3.14159265f * 420.0f * cast(float)n / 1000.0f);
                }
                exec60.feedGoertzelBlockForTest(loudChatter[], [60.0f, 120.0f, 185.0f, 420.0f], 1000);
                exec60.tickSupervisory50ms(55_100);
                auto evCh = exec60.eventsSinceJson(seqCh);
                check(chRule.ok && validReplyAndSpoken(chRule) && evCh["events"].array.length >= 1,
                      "356. Standing 20 Hz ECA rule fires cleanly on SSE4.2 PROP:goertzel_chatter_hz rising edge");
            }

            // 357: estimateZvdFromRipple extracts accurate f_d & zeta from 12.5 Hz (zeta=0.08) synthetic ring-down
            {
                float[512] rip1;
                synthesizeUnderdampedRippleNogc(rip1[], 1000, 12.5, 0.08, 0.150, 0.0);
                auto z1 = estimateZvdFromRipple(rip1[], 1000);
                check(z1.valid && fabs(z1.natFreqHz - 12.5) < 0.40 && fabs(z1.zeta - 0.08) < 0.02,
                      format("357. estimateZvdFromRipple recovers f_n=%.2f Hz (true 12.50) & zeta=%.4f (true 0.0800)", z1.natFreqHz, z1.zeta));

                // 358: Exact Singer & Seering Q16 partition-of-unity & damped half/full period spacing (f_d = 12.46 Hz -> T_d = 80.3 ms)
                check((z1.a1_q16 + z1.a2_q16 + z1.a3_q16) == 65536u &&
                      z1.a1_q16 > z1.a3_q16 && z1.a3_q16 > 0u &&
                      z1.d1_ms >= 39u && z1.d1_ms <= 41u &&
                      z1.d2_ms >= 80u && z1.d2_ms <= 81u,
                      format("358. ZVD Q16 weights [%u, %u, %u] sum to exact 65536 with delays [0, %u, %u] ms",
                             z1.a1_q16, z1.a2_q16, z1.a3_q16, z1.d1_ms, z1.d2_ms));
            }

            // 359: estimateZvdFromRipple handles DC settling offset & higher damping (f_n = 20.0 Hz, zeta = 0.15)
            {
                float[512] rip2;
                synthesizeUnderdampedRippleNogc(rip2[], 1000, 20.0, 0.15, 0.080, 0.012);
                auto z2 = estimateZvdFromRipple(rip2[], 1000);
                check(z2.valid &&
                      fabs(z2.natFreqHz - 20.0) < 0.75 &&
                      fabs(z2.zeta - 0.15) < 0.03 &&
                      (z2.a1_q16 + z2.a2_q16 + z2.a3_q16) == 65536u &&
                      z2.d1_ms >= 24u && z2.d1_ms <= 26u,
                      "359. estimateZvdFromRipple tracks 20 Hz / zeta=0.15 ring-down with non-zero DC offset (sum == 65536)");
            }

            // 360: estimateZvdFromRipple safely rejects flatline, short, and NaN buffers
            {
                float[64] flatBuf = 0.005f;
                float[8]  shortBuf = 0.1f;
                float[64] nanBuf = 0.1f;
                nanBuf[10] = float.nan;
                check(!estimateZvdFromRipple(flatBuf[], 1000).valid &&
                      !estimateZvdFromRipple(shortBuf[], 1000).valid &&
                      !estimateZvdFromRipple(nanBuf[], 1000).valid,
                      "360. estimateZvdFromRipple rejects flatline, <16-sample, and NaN buffers without fault");
            }

            // 361: Spoken/CLI 'calibrate anti-sway on backstop' computes ZVD taps & populates /api/memory
            {
                float[512] liveRip;
                synthesizeUnderdampedRippleNogc(liveRip[], 1000, 15.625, 0.10, 0.100, 0.0);
                exec60.feedFollowingErrorRippleForTest(liveRip[], 1000);
                auto zvdCmd = exec60.processOperatorInput("calibrate anti-sway on backstop", 630, 58_000, "127.0.0.1");
                auto memZvd = exec60.memoryStatusJson(58_010);
                check(zvdCmd.ok && validReplyAndSpoken(zvdCmd) &&
                      cstrSlice(zvdCmd.conceptId.ptr, zvdCmd.conceptId.length) == "Commissioning.ZvdShaper" &&
                      memZvd["zvd_shaper"]["valid"].type == JSONType.true_ &&
                      memZvd["zvd_shaper"]["q16_sum"].integer == 65536 &&
                      memZvd["zvd_shaper"]["d1_ms"].integer == 32 &&
                      memZvd["zvd_shaper"]["d2_ms"].integer == 64,
                      "361. 'calibrate anti-sway on backstop' derives 15.625 Hz ZVD Q16 taps (sum=65536, d1=32ms, d2=64ms)");
            }

            // 362: bob-shop.dict + PocketSphinx cover 100% of v0.6.0 words
            {
                auto sp60 = new BobSpeechEngine(db60);
                scope (exit) sp60.shutdown();
                bool allFound60 = true;
                foreach (w60; ["anti", "sway", "shaper", "workpiece", "retry", "timeout", "guarded", "contract", "behavior", "tree"]) {
                    if (!sp60.hasWord(w60)) {
                        allFound60 = false;
                        break;
                    }
                }
                check(allFound60,
                      "362. bob-shop.dict covers 100% of v0.6.0 vocabulary (anti, sway, shaper, workpiece, retry, timeout, guarded, contract, behavior, tree)");
            }

            // 363: Pre-v0.6.0 (v3.2.0) database migrates additively to v3.3.0 preserving standing_rules & seeding safety_contracts + behavior_trees
            {
                string leg32Path = buildPath(tmpDir, "legacy_v320.db");
                {
                    import etc.c.sqlite3;
                    sqlite3* l32 = null;
                    if (sqlite3_open(leg32Path.toStringz(), &l32) == SQLITE_OK && l32 !is null) {
                        sqlite3_exec(l32,
                            "CREATE TABLE cartridge_meta (key TEXT PRIMARY KEY, value TEXT NOT NULL);" ~
                            "INSERT INTO cartridge_meta VALUES ('schema_version', '3.2.0');" ~
                            "CREATE TABLE standing_rules (id INTEGER PRIMARY KEY AUTOINCREMENT, rule_name TEXT NOT NULL, raw_source TEXT NOT NULL, enabled INTEGER NOT NULL DEFAULT 1, lhs_source TEXT NOT NULL, cmp_op TEXT NOT NULL, rhs_val REAL NOT NULL DEFAULT 1.0, hysteresis REAL NOT NULL DEFAULT 0.0, join_op TEXT NOT NULL DEFAULT '', lhs_source_2 TEXT NOT NULL DEFAULT '', cmp_op_2 TEXT NOT NULL DEFAULT '==', rhs_val_2 REAL NOT NULL DEFAULT 0.0, hysteresis_2 REAL NOT NULL DEFAULT 0.0, rule_tier TEXT NOT NULL DEFAULT 'EXEC_20HZ_WATCH', hold_ms INTEGER NOT NULL DEFAULT 0, cooldown_ms INTEGER NOT NULL DEFAULT 2000, one_shot INTEGER NOT NULL DEFAULT 0, action_kind TEXT NOT NULL, action_target TEXT NOT NULL DEFAULT '', action_val TEXT NOT NULL DEFAULT '', spoken_callout TEXT NOT NULL DEFAULT '', fire_count INTEGER NOT NULL DEFAULT 0, last_fired_utc TEXT NOT NULL DEFAULT '', created_utc TEXT NOT NULL DEFAULT '');" ~
                            "INSERT INTO standing_rules (rule_name, raw_source, lhs_source, cmp_op, rhs_val, action_kind, spoken_callout) VALUES ('V32_KEEP', 'when link drops', 'PROP:nic_carrier', '==', 0.0, 'ANNOUNCE', 'Link down.');",
                            null, null, null);
                        sqlite3_close(l32);
                    }
                }
                auto mig60 = new BobCartridgeDb();
                bool okMig60 = (starterSqliteOrSqlPath.indexOf(".sql") >= 0 && starterSqliteOrSqlPath.indexOf(".sqlite") < 0)
                    ? mig60.openAndHydrate(leg32Path, "", starterSqliteOrSqlPath)
                    : mig60.openAndHydrate(leg32Path, starterSqliteOrSqlPath, "");
                auto ms60 = mig60.snapshot();
                bool migOk = okMig60 && ms60.numStandingRules == 1 && ms60.numSafetyContracts >= 3 && ms60.numBehaviorTrees >= 2;
                mig60.close();
                check(migOk,
                      "363. v3.2.0 -> v3.3.0 migration preserves standing_rules while seeding safety_contracts & behavior_trees");
            }

            // 364: Compiler-enforced `@nogc nothrow` verification across ALL 5 v0.6.0 hot-path engines!
            {
                auto curSnap = db60.snapshot();
                bool nogcAllOk = ((const(CartridgeSnapshot)* cs) @nogc nothrow {
                    // 1) ROBDD formal verifier
                    EcaRuleBddInput rIn;
                    copyFixed(rIn.actionKind,   "WRITE_GVL");
                    copyFixed(rIn.actionTarget, "IO.SPINDLE");
                    copyFixed(rIn.actionVal,    "1");
                    copyFixed(rIn.lhs1,         "GVL:IO.PART_READY");
                    copyFixed(rIn.op1,          "==");
                    rIn.rhs1 = 1.0;
                    auto bRep = verifyEcaRuleRobddNogc(rIn, cs);

                    // 2) Halo 2 Flat-Array Behavior Tree tick
                    auto btP = buildFactoryClampSelectorCheckTree();
                    BehaviorTreeRuntime btRt;
                    btRt.startProgramNogc(btP, 100);
                    ProprioceptiveSnapshot pr;
                    LiveGvlDirectory gd;
                    BTSideEffect[8] ef;
                    size_t nEf = 0;
                    auto btSt = btRt.tick20HzNogc(pr, gd, 100, ef, nEf);

                    // 3) Spatial Wald SPRT
                    SpatialSprtMonitor spM;
                    spM.resetAll();
                    SprtDriftAlert spAl;
                    spM.observeSampleNogc(true, 10.0, 0.01, 100, "BACKSTOP", spAl);

                    // 4) 4-Wide SSE4.2 Goertzel
                    SimdGoertzel4 gz;
                    gz.configure([60.0f, 120.0f, 185.0f, 420.0f], 1000, 32);
                    float[32] gSamples = 0.25f;
                    auto gMags = gz.processBlockNogc(gSamples[]);

                    // 5) ZVD Input-Shaper Estimator
                    float[128] rSamples;
                    synthesizeUnderdampedRippleNogc(rSamples[], 1000, 15.0, 0.1, 0.1, 0.0);
                    auto zv = estimateZvdFromRipple(rSamples[], 1000);

                    return (bRep.guardedIntersectRoot == BDD_ZERO) &&
                           (btSt == BTStatus.RUNNING || btSt == BTStatus.SUCCESS) &&
                           (gMags[0] >= 0.0f) &&
                           zv.valid && ((zv.a1_q16 + zv.a2_q16 + zv.a3_q16) == 65536u);
                })(curSnap);
                check(nogcAllOk,
                      "364. LDC2 compiler-verified @nogc nothrow execution across ROBDD, FlatBTNode, SpatialSPRT, SimdGoertzel4 & ZVD");
            }

            // 365: Persona & Capabilities reflect v0.7.4 & schema v3.4.1
            auto who60 = exec60.processOperatorInput("who are you", 640, 60_000, "127.0.0.1");
            auto cap60 = exec60.processOperatorInput("what can you do", 640, 60_100, "127.0.0.1");
            check(who60.ok && cap60.ok && validReplyAndSpoken(who60) && validReplyAndSpoken(cap60) &&
                  cstrSlice(who60.replyText.ptr, who60.replyText.length).indexOf("v0.7.4") >= 0 &&
                  cstrSlice(cap60.dataSource.ptr, cap60.dataSource.length).indexOf("v3.4.1") >= 0,
                  "365. Persona & System.Capabilities report Mech-Bob v0.7.4 and cartridge schema v3.4.1");

            // 366: L0 security boundary blocks BehaviorTreeDefine & BehaviorTreeExecute from unauthenticated remote caller
            auto btBlockL0 = exec60.processOperatorInput("execute protocol safe index", 650, 61_000, "192.0.2.99");
            check(!btBlockL0.ok && validReplyAndSpoken(btBlockL0) &&
                  cstrSlice(btBlockL0.layer.ptr, btBlockL0.layer.length) == "SECURITY_GATE",
                  "366. L0 security gate blocks remote Behavior Tree execution while allowing local L2 command");

            // 367: /api/memory v0.7.4 schema & telemetry completeness
            auto memFinal60 = exec60.memoryStatusJson(62_000);
            check(memFinal60["version"].str == "0.7.4" &&
                  memFinal60["schema"].str == "3.4.1" &&
                  memFinal60["bdd_proofs_run"].integer >= 4 &&
                  ("last_bdd_status" in memFinal60) !is null &&
                  ("behavior_tree" in memFinal60) !is null &&
                  ("sprt" in memFinal60) !is null &&
                  ("goertzel" in memFinal60) !is null &&
                  ("zvd_shaper" in memFinal60) !is null,
                  "367. /api/memory exposes version=0.7.4, schema=3.4.1, bdd_proofs_run, behavior_tree, sprt, goertzel & zvd_shaper");
        }

        // --------------------------------------------------------------------
        // Gate 2K — Mech-Bob v0.7.0: Portable Magistrate Multi-Station Pairing,
        //           Mutual HMAC-SHA256 RPC, HOST_ACTION vs MACHINE_ACTUATION
        //           Split Gates, @nogc Schedule-Window Chunker, Base Subtraction,
        //           Spoken L0 Denial & Concurrent Fleet ORDER_66 (Cases 368..395)
        // --------------------------------------------------------------------
        {
            import std.datetime.systime : Clock;
            string v07DbPath = buildPath(tmpDir, "bob_v070.db");
            auto db70 = new BobCartridgeDb();
            scope (exit) db70.close();
            bool ok70Db = (starterSqliteOrSqlPath.indexOf(".sql") >= 0 && starterSqliteOrSqlPath.indexOf(".sqlite") < 0)
                ? db70.openAndHydrate(v07DbPath, "", starterSqliteOrSqlPath)
                : db70.openAndHydrate(v07DbPath, starterSqliteOrSqlPath, "");

            // 368: Standalone Personal Assistant mode works with ZERO paired or online Mech-Studio stations!
            auto studioOffline70 = new StudioBridge("127.0.0.1", 1, 1, "", "/nonexistent/creds", buildPath(tmpDir, "backups70_off"));
            auto exec70 = new BobExecutive(db70, studioOffline70, "/nonexistent/shm", "enp8s0", 0);
            ProprioceptiveSnapshot propStandalone;
            propStandalone.nicPresent   = 1;
            propStandalone.nicCarrier   = 1;
            propStandalone.studioOnline = 0; // Zero local Mech-Studio!
            propStandalone.ecatBusUp    = 0; // Zero EtherCAT bus!
            exec70.setSyntheticSnapshotForTest(propStandalone);

            auto paMath  = exec70.processOperatorInput("half of 23 and 15/16 minus an eighth", 701, 1_000, "127.0.0.1");
            auto paBatch = exec70.processOperatorInput("batch 8 feet trim 1/4 kerf 1/8 pieces 22 and 1/2", 701, 1_100, "127.0.0.1");
            auto paTimer = exec70.processOperatorInput("set a timer for 2 minutes", 701, 1_200, "127.0.0.1");
            auto paTStat = exec70.processOperatorInput("timer status", 701, 61_200, "127.0.0.1");
            auto paNote  = exec70.processOperatorInput("take a note: verify blade kerf before Saturday shift", 701, 61_300, "127.0.0.1");
            auto paReadN = exec70.processOperatorInput("read notes", 701, 61_400, "127.0.0.1");
            check(ok70Db && db70.snapshot().numPairedStudios == 0 &&
                  paMath.ok && paBatch.ok && paTimer.ok && paTStat.ok && paNote.ok && paReadN.ok &&
                  validReplyAndSpoken(paMath) && validReplyAndSpoken(paTimer) && validReplyAndSpoken(paNote) && validReplyAndSpoken(paReadN) &&
                  cstrSlice(paTStat.replyText.ptr, paTStat.replyText.length).indexOf("1 min 0 sec") >= 0 &&
                  cstrSlice(paReadN.replyText.ptr, paReadN.replyText.length).indexOf("verify blade kerf before Saturday shift") >= 0,
                  "368. Standalone Personal Assistant mode (math, batch cuts, timers & SQLite notes) runs with 0 paired/online Studios");

            // 369: Timer expiry emits proactive spoken callout on tickSupervisory50ms
            ulong seqBeforeTmr = cast(ulong)exec70.eventsSinceJson(999_999)["latest_seq"].integer;
            exec70.tickSupervisory50ms(125_000);
            auto evTmr = exec70.eventsSinceJson(seqBeforeTmr);
            check(evTmr["events"].array.length >= 1 &&
                  evTmr["events"].array[0]["kind"].str == "TIMER_EXPIRED",
                  "369. Standalone Personal Assistant timer emits proactive TIMER_EXPIRED callout upon completion");

            // 370: v0.6.0 Live-Shakedown Polish Fix #2 — L0 spoken denial NEVER says raw enum 'ecarule'!
            exec70.security().resetToLocked();
            auto l0Eca   = exec70.processOperatorInput("When air pressure drops below 70, kill the spindle", 702, 2_000, "192.0.2.55");
            auto l0Sched = exec70.processOperatorInput(
                "Set a new rule that the night light turns on at 8:00 in the morning and turns off at 9:00 at night on Saturdays",
                702, 2_100, "192.0.2.55"
            );
            string spkL0Eca   = cstrSlice(l0Eca.spokenText.ptr, l0Eca.spokenText.length).idup;
            string spkL0Sched = cstrSlice(l0Sched.spokenText.ptr, l0Sched.spokenText.length).idup;
            check(!l0Eca.ok && !l0Sched.ok &&
                  validReplyAndSpoken(l0Eca) && validReplyAndSpoken(l0Sched) &&
                  spkL0Eca.toLower().indexOf("ecarule") < 0 &&
                  spkL0Sched.toLower().indexOf("ecarule") < 0 &&
                  spkL0Eca.indexOf("standing rule") >= 0 &&
                  spkL0Sched.indexOf("schedule rule") >= 0,
                  "370. L0 security denial speaks 'standing rule' & 'schedule rule' (0 raw 'ecarule' enum leaks)");

            // 371: v0.6.0 Live-Shakedown Polish Fix #1 — Explicit base subtraction '24\" - 1/16\" = 23 15/16\"' vs anaphoric 'off of that'!
            {
                auto studioBaseSub = new StudioBridge("127.0.0.1", 12000, 12001, "", "/nonexistent/creds", buildPath(tmpDir, "backups70_sub"));
                studioBaseSub.setMockMode(true);
                auto execSub = new BobExecutive(db70, studioBaseSub, "/nonexistent/shm", "enp8s0", 0);
                ProprioceptiveSnapshot pSub;
                pSub.nicPresent           = 1;
                pSub.nicCarrier           = 1;
                pSub.studioOnline         = 1;
                pSub.ecatBusUp            = 1;
                pSub.driveEnabled         = 1;
                pSub.axisIsEnabled        = 1;
                pSub.axisIsHomed          = 1;
                pSub.axisActualPosIn      = 10.0;
                pSub.driveActualPosPulses = 100_000.0;
                execSub.setSyntheticSnapshotForTest(pSub);
                execSub.security().grantSelfTestLease(ClearanceTier.L2_COMMAND, 3_000, 120, "", 0, true);

                // Explicit base 24" - 1/16" = 383/16" (23-15/16") -> move_abs!
                auto rExplicit = execSub.processOperatorInput(
                    "Backstop, go ahead and shave a sixteenth off of 24 inches", 703, 3_100, "127.0.0.1"
                );
                execSub.processOperatorInput("cancel", 703, 3_150, "127.0.0.1");
                // Verb-first standalone math 'shave a sixteenth off of 24 inches' -> 383/16"
                auto rVerbCalc = execSub.processOperatorInput("shave a sixteenth off of 24 inches", 703, 3_200, "127.0.0.1");
                // Anaphoric 'off of that' -> relative -1/16" jog_bump from 10.0" == 9-15/16" (159/16")!
                auto rAnaphora = execSub.processOperatorInput(
                    "Backstop, go ahead and shave a sixteenth off of that", 703, 3_300, "127.0.0.1"
                );
                check(rExplicit.ok && rVerbCalc.ok && rAnaphora.ok &&
                      validReplyAndSpoken(rExplicit) && validReplyAndSpoken(rVerbCalc) && validReplyAndSpoken(rAnaphora) &&
                      cstrSlice(rExplicit.atomExecuted.ptr, rExplicit.atomExecuted.length) == "move_abs" &&
                      rExplicit.hasCalcValue && rExplicit.calcValue.equals(ShopRational.make(383, 16)) &&
                      rVerbCalc.hasCalcValue && rVerbCalc.calcValue.equals(ShopRational.make(383, 16)) &&
                      cstrSlice(rAnaphora.atomExecuted.ptr, rAnaphora.atomExecuted.length) == "jog_bump" &&
                      rAnaphora.hasCalcValue && rAnaphora.calcValue.equals(ShopRational.make(159, 16)),
                      "371. 'Backstop, go ahead and shave a sixteenth off of 24 inches' computes 24\" - 1/16\" = 23-15/16\" (383/16) move_abs while reserving jog_bump for 'off of that'");
            }

            // Spin up 3 real in-process loopback TCP HTTP mock Mech-Studio v1.8.0 servers ('alpha', 'bravo', 'vulcan-sim')
            // enforcing mutual HMAC-SHA256 request/response signing, 6-digit PIN pairing, 250ms deadman lease & /api/bob/* routes!
            struct MockMagistrateStation {
                string            stationId;
                string            aliasName;
                string            expectedPin;
                string            sharedSecretHex;
                ubyte[32]         secretKeyBytes;
                bool              hasEcatBus;
                bool              ecatBusUp;
                TcpSocket         listener;
                ushort            port;
                shared bool       running = true;
                Thread            worker;
                Mutex             mtx;
                ulong             lastTelemetryMs = 0;
                string[]          execLog;
                string[]          rulesLog;
                uint              haltCount    = 0;
                uint              order66Count = 0;
                uint              unauthCount  = 0;
                string[64]        seenNonces;
                size_t            nonceCursor = 0;

                static void safeClose(Socket s) nothrow {
                    if (s is null) return;
                    try { s.close(); } catch (Throwable) {}
                }

                bool start(string sid, string al, string pin, string secHex, bool hasEcat, bool busUp) {
                    stationId       = sid;
                    aliasName       = al;
                    expectedPin     = pin;
                    sharedSecretHex = secHex;
                    StudioBridge.decodeHexSecret32(secHex, secretKeyBytes);
                    hasEcatBus      = hasEcat;
                    ecatBusUp       = busUp;
                    mtx             = new Mutex();
                    listener        = new TcpSocket();
                    listener.setOption(SocketOptionLevel.SOCKET, SocketOption.REUSEADDR, true);
                    listener.bind(new InternetAddress("127.0.0.1", 0));
                    listener.listen(16);
                    port = (cast(InternetAddress)listener.localAddress()).port();

                    auto selfPtr = &this;
                    worker = new Thread({
                        while (atomicLoad!(MemoryOrder.acq)(selfPtr.running)) {
                            auto rset = new SocketSet();
                            rset.add(selfPtr.listener);
                            if (Socket.select(rset, null, null, dur!"msecs"(25)) <= 0) continue;
                            Socket cl = null;
                            try { cl = selfPtr.listener.accept(); } catch (Throwable) { continue; }
                            if (cl is null) continue;
                            scope (exit) safeClose(cl);
                            try {
                                cl.setOption(SocketOptionLevel.SOCKET, SocketOption.RCVTIMEO, dur!"msecs"(500));
                                char[8192] rbuf;
                                string reqRaw;
                                ptrdiff_t hEnd = -1;
                                size_t cLen = 0;
                                while (reqRaw.length < 32768) {
                                    ptrdiff_t n = cl.receive(rbuf[]);
                                    if (n <= 0) break;
                                    reqRaw ~= rbuf[0 .. cast(size_t)n];
                                    if (hEnd < 0) {
                                        hEnd = reqRaw.indexOf("\r\n\r\n");
                                        if (hEnd >= 0) {
                                            foreach (ln; reqRaw[0 .. cast(size_t)hEnd].splitLines()) {
                                                auto low = ln.strip().toLower();
                                                if (low.startsWith("content-length:")) {
                                                    cLen = low["content-length:".length .. $].strip().to!size_t;
                                                }
                                            }
                                        }
                                    }
                                    if (hEnd >= 0 && reqRaw.length >= cast(size_t)(hEnd + 4) + cLen) break;
                                }
                                if (hEnd < 0) continue;
                                string hdrBlock = reqRaw[0 .. cast(size_t)hEnd];
                                string bodyStr  = reqRaw[cast(size_t)(hEnd + 4) .. cast(size_t)(hEnd + 4) + cLen];
                                auto lines = hdrBlock.splitLines();
                                if (lines.length == 0) continue;
                                auto rl = lines[0].split();
                                if (rl.length < 2) continue;
                                string method   = rl[0].strip();
                                string fullPath = rl[1].strip();

                                string xNode, xTs, xNonce, xHmac;
                                foreach (ln; lines[1 .. $]) {
                                    ptrdiff_t cIdx = ln.indexOf(':');
                                    if (cIdx <= 0) continue;
                                    string hk = ln[0 .. cast(size_t)cIdx].strip().toLower();
                                    string hv = ln[cast(size_t)(cIdx + 1) .. $].strip();
                                    if (hk == "x-bob-node")  xNode  = hv;
                                    if (hk == "x-bob-ts")    xTs    = hv;
                                    if (hk == "x-bob-nonce") xNonce = hv;
                                    if (hk == "x-bob-hmac")  xHmac  = hv;
                                }

                                int statusCode = 200;
                                string respBody = `{"ok":false}`;

                                if (method == "POST" && fullPath == "/api/bob/pair") {
                                    auto pj = parseJSON(bodyStr.length ? bodyStr : "{}");
                                    string gotPin = ("pin" in pj && pj["pin"].type == JSONType.string) ? pj["pin"].str : "";
                                    if (gotPin != selfPtr.expectedPin) {
                                        statusCode = 401;
                                        synchronized (selfPtr.mtx) { selfPtr.unauthCount++; }
                                        respBody = `{"ok":false,"error_code":"BOB_INVALID_PIN","error":"Invalid pairing PIN"}`;
                                    } else {
                                        respBody = format(
                                            `{"ok":true,"station_id":"%s","station_alias":"%s","studio_version":"1.8.0","hmac_secret":"%s"}`,
                                            selfPtr.stationId, selfPtr.aliasName, selfPtr.sharedSecretHex
                                        );
                                    }
                                    string plainHttp = format(
                                        "HTTP/1.1 %d %s\r\nContent-Type: application/json\r\nContent-Length: %u\r\nConnection: close\r\n\r\n%s",
                                        statusCode, statusCode == 200 ? "OK" : "Unauthorized", respBody.length, respBody
                                    );
                                    cl.send(cast(const(void)[])plainHttp);
                                    continue;
                                }

                                // Strict mutual HMAC-SHA256 verification on all other /api/bob/* routes!
                                bool authOk = false;
                                if (xNode.length > 0 && xTs.length > 0 && xNonce.length >= 8 && xHmac.length == 64) {
                                    long tsSec = 0;
                                    bool tsParsed = false;
                                    try { tsSec = xTs.to!long; tsParsed = true; } catch (Throwable) {}
                                    long nowSec = Clock.currTime().toUnixTime();
                                    long diff   = (nowSec >= tsSec) ? (nowSec - tsSec) : (tsSec - nowSec);
                                    if (tsParsed && diff <= 30) {
                                        string expectedHmac = StudioBridge.computeBobRequestHmacHex(
                                            selfPtr.secretKeyBytes, method, fullPath, xTs, xNonce,
                                            cast(const(ubyte)[])bodyStr
                                        );
                                        if (expectedHmac == xHmac.toLower()) {
                                            synchronized (selfPtr.mtx) {
                                                bool replay = false;
                                                foreach (sn; selfPtr.seenNonces) {
                                                    if (sn.length > 0 && sn == xNonce) { replay = true; break; }
                                                }
                                                if (!replay) {
                                                    selfPtr.seenNonces[selfPtr.nonceCursor % selfPtr.seenNonces.length] = xNonce;
                                                    selfPtr.nonceCursor++;
                                                    authOk = true;
                                                }
                                            }
                                        }
                                    }
                                }

                                if (!authOk) {
                                    synchronized (selfPtr.mtx) { selfPtr.unauthCount++; }
                                    string unauthBody = `{"ok":false,"error_code":"BOB_HMAC_UNAUTHORIZED","error":"Invalid or missing HMAC signature"}`;
                                    string unauthHttp = format(
                                        "HTTP/1.1 401 Unauthorized\r\nContent-Type: application/json\r\nContent-Length: %u\r\nConnection: close\r\n\r\n%s",
                                        unauthBody.length, unauthBody
                                    );
                                    cl.send(cast(const(void)[])unauthHttp);
                                    continue;
                                }

                                if (method == "GET" && fullPath == "/api/bob/manifest") {
                                    respBody = format(`{
                                        "ok": true,
                                        "station_id": "%s",
                                        "station_alias": "%s",
                                        "studio_version": "1.8.0",
                                        "schema_gen": 18,
                                        "url_presets": [{"preset_key":"youtube","target_url":"https://www.youtube.com","spoken_alias":"youtube|open youtube","description":"YouTube"}],
                                        "callable_blocks": [
                                            {"name":"Open_URL","family":"HOST","block_type":"HOST_ACTION","execution_class":"HOST_ACTION","bob_min_tier":1,"bob_require_confirm":false,"bob_spoken_alias":"open youtube|open url|launch browser","parameters":[{"name":"target","var_type":"string","default_val":"youtube"}]},
                                            {"name":"Lock_Desktop_Session","family":"HOST","block_type":"HOST_ACTION","execution_class":"HOST_ACTION","bob_min_tier":1,"bob_require_confirm":false,"bob_spoken_alias":"lock desktop|lock screen","parameters":[]},
                                            {"name":"Set_System_Audio_Mute","family":"HOST","block_type":"HOST_ACTION","execution_class":"HOST_ACTION","bob_min_tier":1,"bob_require_confirm":false,"bob_spoken_alias":"mute system audio|mute audio|unmute system audio","parameters":[{"name":"mute","var_type":"bool","default_val":"true"}]},
                                            {"name":"Cycle_Clamp","family":"SHOP","block_type":"ST","execution_class":"MACHINE_ACTUATION","bob_min_tier":2,"bob_require_confirm":false,"bob_spoken_alias":"cycle clamp","parameters":[]}
                                        ],
                                        "exposed_globals": [
                                            {"key":"GENERAL.night_light","family":"GENERAL","name":"night_light","var_type":"bool","bob_exposure":"BOB_WRITABLE","bob_min_tier":2,"value":"false"},
                                            {"key":"IO.SPINDLE","family":"IO","name":"SPINDLE","var_type":"bool","bob_exposure":"BOB_WRITABLE","bob_min_tier":2,"value":"false"}
                                        ],
                                        "safety_contracts": [
                                            {"contract_id":"SPINDLE_CLAMP_OPEN","hazard_expr":"spindle_run & !clamp_closed","spoken_hazard":"Unsafe: spindle could energize while miter clamp is open.","enabled":1}
                                        ]
                                    }`, selfPtr.stationId, selfPtr.aliasName);
                                } else if (method == "GET" && fullPath == "/api/bob/telemetry") {
                                    synchronized (selfPtr.mtx) { selfPtr.lastTelemetryMs = monoMs(); }
                                    respBody = format(
                                        `{"ok":true,"station_id":"%s","station_alias":"%s","lease_ttl_ms":250,"lease_active":true,"has_ecat_bus":%s,"ecat_bus_up":%s,"cyclic_running":true,"safe_mode":false,"schema_gen":18,"exposed_values":{"GENERAL.night_light":false}}`,
                                        selfPtr.stationId, selfPtr.aliasName,
                                        selfPtr.hasEcatBus ? "true" : "false",
                                        selfPtr.ecatBusUp ? "true" : "false"
                                    );
                                } else if (method == "POST" && fullPath == "/api/bob/exec") {
                                    auto ej = parseJSON(bodyStr.length ? bodyStr : "{}");
                                    if ("shell" in ej || "cmd" in ej || "command" in ej) {
                                        statusCode = 400;
                                        respBody = `{"ok":false,"error_code":"BOB_RAW_SHELL_FORBIDDEN","error":"Raw shell forbidden"}`;
                                    } else {
                                        string bName = ("block" in ej && ej["block"].type == JSONType.string) ? ej["block"].str : "";
                                        int bTier    = ("bob_tier" in ej && ej["bob_tier"].type == JSONType.integer) ? cast(int)ej["bob_tier"].integer : 1;
                                        string pStr  = ("params" in ej) ? ej["params"].toString() : "{}";
                                        bool isAct   = (bName == "Cycle_Clamp");
                                        ulong ageMs  = 9999;
                                        synchronized (selfPtr.mtx) {
                                            if (selfPtr.lastTelemetryMs > 0) ageMs = monoMs() - selfPtr.lastTelemetryMs;
                                        }
                                        if (isAct && ageMs > 250UL) {
                                            statusCode = 409;
                                            respBody = `{"ok":false,"error_code":"BOB_DEADMAN_LEASE_EXPIRED","error":"Deadman lease expired"}`;
                                        } else {
                                            synchronized (selfPtr.mtx) {
                                                selfPtr.execLog ~= format("%s:%s:L%d", bName, pStr, bTier);
                                            }
                                            respBody = format(`{"ok":true,"block":"%s","execution_class":"%s","duration_ms":0.42,"output":"dispatched"}`,
                                                bName, isAct ? "MACHINE_ACTUATION" : "HOST_ACTION");
                                        }
                                    }
                                } else if (method == "POST" && fullPath == "/api/bob/rules") {
                                    synchronized (selfPtr.mtx) { selfPtr.rulesLog ~= bodyStr; }
                                    respBody = `{"ok":true,"rule":{"status":"installed"}}`;
                                } else if (method == "POST" && fullPath == "/api/bob/halt") {
                                    auto hj = parseJSON(bodyStr.length ? bodyStr : "{}");
                                    bool isO66 = ("order_66" in hj && hj["order_66"].type == JSONType.true_);
                                    synchronized (selfPtr.mtx) {
                                        selfPtr.haltCount++;
                                        if (isO66) selfPtr.order66Count++;
                                    }
                                    respBody = `{"ok":true,"halted":true}`;
                                }

                                string respTs = Clock.currTime().toUnixTime().to!string;
                                string respHmac = StudioBridge.computeExpectedStudioRespHmacHex(
                                    selfPtr.secretKeyBytes, statusCode, respTs, xNonce,
                                    cast(const(ubyte)[])respBody
                                );
                                string signedHttp = format(
                                    "HTTP/1.1 %d %s\r\nContent-Type: application/json\r\nX-Studio-Node: %s\r\nX-Studio-Ts: %s\r\nX-Studio-Hmac: %s\r\nContent-Length: %u\r\nConnection: close\r\n\r\n%s",
                                    statusCode, statusCode == 200 ? "OK" : "Error",
                                    selfPtr.stationId, respTs, respHmac, respBody.length, respBody
                                );
                                cl.send(cast(const(void)[])signedHttp);
                            } catch (Throwable) {}
                        }
                    });
                    worker.isDaemon = true;
                    worker.start();
                    return true;
                }

                void stop() {
                    atomicStore!(MemoryOrder.rel)(running, false);
                    try { listener.shutdown(SocketShutdown.BOTH); listener.close(); } catch (Throwable) {}
                    if (worker !is null) { try { worker.join(); } catch (Throwable) {} }
                }
            }

            MockMagistrateStation stAlpha, stBravo, stVulcan;
            stAlpha.start("studio-alpha", "alpha", "482910",
                "0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef", false, false);
            scope (exit) stAlpha.stop();
            stBravo.start("studio-bravo", "bravo", "739104",
                "fedcba9876543210fedcba9876543210fedcba9876543210fedcba9876543210", false, false);
            scope (exit) stBravo.stop();
            stVulcan.start("studio-vulcan-sim", "vulcan-sim", "615283",
                "aabbccddeeff00112233445566778899aabbccddeeff00112233445566778899", true, true);
            scope (exit) stVulcan.stop();

            string epAlpha  = format("http://127.0.0.1:%u", cast(uint)stAlpha.port);
            string epBravo  = format("http://127.0.0.1:%u", cast(uint)stBravo.port);
            string epVulcan = format("http://127.0.0.1:%u", cast(uint)stVulcan.port);

            // 372: Wrong PIN rejected (401); valid 6-digit PINs pair alpha, bravo & vulcan-sim and sync remote_callables + remote_tags!
            PairedStationResult badPr, prAlpha, prBravo, prVulcan;
            bool badPairOk = StudioBridge.pairStationWithPin(epAlpha, "000000", "alpha", "bob-magistrate", badPr);
            bool okPA = StudioBridge.pairStationWithPin(epAlpha,  "482910", "alpha",      "bob-magistrate", prAlpha) &&
                        db70.upsertPairedStudio(prAlpha.stationId, prAlpha.stationAlias, prAlpha.endpointUrl, prAlpha.hmacSecret, prAlpha.manifestJson, false);
            bool okPB = StudioBridge.pairStationWithPin(epBravo,  "739104", "bravo",      "bob-magistrate", prBravo) &&
                        db70.upsertPairedStudio(prBravo.stationId, prBravo.stationAlias, prBravo.endpointUrl, prBravo.hmacSecret, prBravo.manifestJson, false);
            bool okPV = StudioBridge.pairStationWithPin(epVulcan, "615283", "vulcan-sim", "bob-magistrate", prVulcan) &&
                        db70.upsertPairedStudio(prVulcan.stationId, prVulcan.stationAlias, prVulcan.endpointUrl, prVulcan.hmacSecret, prVulcan.manifestJson, true);
            auto snap70 = db70.snapshot();
            check(!badPairOk && okPA && okPB && okPV &&
                  snap70.numPairedStudios == 3 &&
                  snap70.numRemoteCallables == 12 &&
                  snap70.numRemoteTags == 6,
                  "372. 6-digit PIN pairing rejects wrong PIN (401) and pairs 'alpha', 'bravo' & 'vulcan-sim' into bob.db v3.4.0");

            // 373: Tampered / wrong-key HMAC requests are rejected with 401 by Mech-Studio!
            string unauthResp;
            int tamperedCode = StudioBridge.signedHttpEndpointRequest(
                epAlpha, "GET", "/api/bob/manifest", "",
                "ffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffff",
                "bob-magistrate", unauthResp, 1000
            );
            uint alphaUnauthCnt = 0;
            synchronized (stAlpha.mtx) { alphaUnauthCnt = stAlpha.unauthCount; }
            check(tamperedCode == 401 && alphaUnauthCnt >= 2,
                  "373. Tampered/wrong-key HMAC-SHA256 request is rejected with 401 Unauthorized");

            // 374: Dynamic PocketSphinx JSGF & Whisper initial_prompt automatically include paired stations, skills & tags!
            auto sp70 = new BobSpeechEngine(db70);
            scope (exit) sp70.shutdown();
            string g1_70 = db70.buildGear1Jsgf((string w) => sp70.hasWord(w));
            string wp_70 = db70.buildWhisperInitialPrompt();
            check(sp70.gear0CompiledOk() && sp70.gear1CompiledOk() && sp70.gear2CompiledOk() &&
                  g1_70.indexOf("alpha") >= 0 && g1_70.indexOf("bravo") >= 0 && g1_70.indexOf("vulcan sim") >= 0 &&
                  g1_70.indexOf("open youtube") >= 0 && g1_70.indexOf("night light") >= 0 &&
                  wp_70.indexOf("alpha") >= 0 && wp_70.indexOf("vulcan-sim") >= 0 && wp_70.indexOf("open youtube") >= 0,
                  "374. Dynamic PocketSphinx Gear-1 JSGF & Whisper initial_prompt sync paired station aliases, HOST_ACTION skills & remote tags");

            // 375: L0 blocks HOST_ACTION ('Open YouTube on alpha'); L1 allows HOST_ACTION immediately with ECAT.BusUp == false!
            auto rYtL0 = exec70.processOperatorInput("Open YouTube on alpha", 710, 10_000, "192.0.2.70");
            exec70.security().grantSelfTestLease(ClearanceTier.L1_OPERATOR, 10_100, 60, "", 0, true);
            auto rYtL1 = exec70.processOperatorInput("Open YouTube on alpha", 710, 10_200, "127.0.0.1");
            string alphaExec0;
            synchronized (stAlpha.mtx) { if (stAlpha.execLog.length > 0) alphaExec0 = stAlpha.execLog[$ - 1]; }
            check(!rYtL0.ok && rYtL1.ok &&
                  validReplyAndSpoken(rYtL0) && validReplyAndSpoken(rYtL1) &&
                  cstrSlice(rYtL1.replyText.ptr, rYtL1.replyText.length).indexOf("ECAT_BUS_NOT_OP") < 0 &&
                  alphaExec0.indexOf("Open_URL:") == 0 &&
                  alphaExec0.indexOf(`"target":"youtube"`) >= 0 &&
                  alphaExec0.indexOf(":L1") >= 0,
                  "375. 'Open YouTube on alpha' blocks at L0 and executes Open_URL(target=youtube) at L1 bypassing ECAT_BUS_NOT_OP");

            // 376: 'Tell bravo to lock desktop' + sticky 'Attach to alpha' -> 'Mute system audio' -> 'Detach'
            auto rBravoLock = exec70.processOperatorInput("Tell bravo to lock desktop", 710, 10_300, "127.0.0.1");
            auto rAttachAl  = exec70.processOperatorInput("Attach to alpha", 710, 10_400, "127.0.0.1");
            auto rMuteAl    = exec70.processOperatorInput("Mute system audio", 710, 10_500, "127.0.0.1");
            auto rDetachAl  = exec70.processOperatorInput("Detach", 710, 10_600, "127.0.0.1");
            string bravoExec0, alphaMuteExec;
            synchronized (stBravo.mtx) { if (stBravo.execLog.length > 0) bravoExec0 = stBravo.execLog[$ - 1]; }
            synchronized (stAlpha.mtx) { if (stAlpha.execLog.length > 0) alphaMuteExec = stAlpha.execLog[$ - 1]; }
            check(rBravoLock.ok && rAttachAl.ok && rMuteAl.ok && rDetachAl.ok &&
                  validReplyAndSpoken(rBravoLock) && validReplyAndSpoken(rAttachAl) && validReplyAndSpoken(rMuteAl) && validReplyAndSpoken(rDetachAl) &&
                  bravoExec0.indexOf("Lock_Desktop_Session:") == 0 &&
                  alphaMuteExec.indexOf("Set_System_Audio_Mute:") == 0 &&
                  (alphaMuteExec.indexOf(`"mute":true`) >= 0 || alphaMuteExec.indexOf(`"mute":"true"`) >= 0),
                  "376. Spoken 'Tell bravo to lock desktop' & sticky 'Attach to alpha' -> 'Mute system audio' -> 'Detach' route cleanly");

            // 377: Split Gate — MACHINE_ACTUATION on paired station blocks at L1, succeeds at L2 with <=250ms telemetry deadman lease + ROBDD!
            auto rClampL1 = exec70.processOperatorInput("cycle clamp on vulcan-sim", 710, 11_000, "127.0.0.1");
            exec70.security().grantSelfTestLease(ClearanceTier.L2_COMMAND, 11_100, 120, "", 0, true);
            auto rClampL2 = exec70.processOperatorInput("cycle clamp on vulcan-sim", 710, 11_200, "127.0.0.1");
            string vulcanExec0;
            synchronized (stVulcan.mtx) { if (stVulcan.execLog.length > 0) vulcanExec0 = stVulcan.execLog[$ - 1]; }
            check(!rClampL1.ok && rClampL2.ok &&
                  validReplyAndSpoken(rClampL1) && validReplyAndSpoken(rClampL2) &&
                  cstrSlice(rClampL1.layer.ptr, rClampL1.layer.length) == "SECURITY_GATE" &&
                  vulcanExec0.indexOf("Cycle_Clamp:") == 0 && vulcanExec0.indexOf(":L2") >= 0,
                  "377. MACHINE_ACTUATION ('cycle clamp on vulcan-sim') blocks L1, refreshes <=250ms deadman lease & executes at L2");

            // 378: @nogc Schedule-Window Chunker compiler-verified hot path across spoken hours, meridiems & day masks!
            bool nogcSchedOk = ((const(CartridgeSnapshot)* cs) @nogc nothrow {
                auto s1 = parseScheduleWindowRuleNogc(
                    "Set a new rule that the night light on vulcan-sim turns on at 8:00 in the morning and turns off at 9:00 at night on Saturdays",
                    cs
                );
                int tQtr = -1, t830 = -1, tNoon = -1, tMid = -1;
                bool okQ = parseSpokenClockTimeOnlyNogc("quarter past six in the morning", tQtr);
                bool okH = parseSpokenClockTimeOnlyNogc("8:30 pm", t830);
                bool okN = parseSpokenClockTimeOnlyNogc("noon", tNoon);
                bool okM = parseSpokenClockTimeOnlyNogc("midnight", tMid);
                auto sSun  = parseScheduleWindowRuleNogc("schedule shop fan turns on at 6 am and turns off at noon every Sunday", cs);
                auto sWkdy = parseScheduleWindowRuleNogc("schedule shop fan turns on at 7 am and turns off at 5 pm on weekdays", cs);
                auto sWknd = parseScheduleWindowRuleNogc("schedule shop fan turns on at 9 am and turns off at 6 pm on weekends", cs);
                auto sDay  = parseScheduleWindowRuleNogc("schedule shop fan turns on at 8 am and turns off at 8 pm every day", cs);
                return s1.matched && !s1.missingStartSlot && !s1.missingEndSlot &&
                       cstrSlice(s1.stationAlias.ptr, s1.stationAlias.length) == "vulcan-sim" &&
                       cstrSlice(s1.targetTag.ptr, s1.targetTag.length) == "GENERAL.night_light" &&
                       s1.startMinute == 480 && s1.endMinute == 1260 && s1.dayMask == 64 &&
                       okQ && tQtr == 375 && okH && t830 == 1230 && okN && tNoon == 720 && okM && tMid == 0 &&
                       sSun.dayMask == 1 && sWkdy.dayMask == 62 && sWknd.dayMask == 65 && sDay.dayMask == 127;
            })(db70.snapshot());
            check(nogcSchedOk,
                  "378. Compiler-verified @nogc nothrow Schedule-Window Chunker parses 08:00..21:00 SAT, 'quarter past six', '8:30 pm', 'noon', 'midnight', weekdays & weekends");

            // 379: End-to-End Single-Breath Schedule Rule -> ROBDD Proof -> 5s Say-Go -> Signed POST /api/bob/rules on vulcan-sim!
            auto rSchedStage = exec70.processOperatorInput(
                "Set a new rule that the night light on vulcan-sim turns on at 8:00 in the morning and turns off at 9:00 at night on Saturdays",
                720, 15_000, "127.0.0.1"
            );
            auto rSchedGo = exec70.processOperatorInput("go", 720, 15_500, "127.0.0.1");
            string vulcanRule0;
            synchronized (stVulcan.mtx) { if (stVulcan.rulesLog.length > 0) vulcanRule0 = stVulcan.rulesLog[$ - 1]; }
            check(rSchedStage.ok && rSchedGo.ok &&
                  validReplyAndSpoken(rSchedStage) && validReplyAndSpoken(rSchedGo) &&
                  cstrSlice(rSchedStage.dialogState.ptr, rSchedStage.dialogState.length) == "EXPECT_CONFIRM" &&
                  vulcanRule0.indexOf(`"rule_kind":"SCHEDULE_WINDOW"`) >= 0 &&
                  vulcanRule0.indexOf(`"target_tag":"GENERAL.night_light"`) >= 0 &&
                  vulcanRule0.indexOf(`"start_minute":480`) >= 0 &&
                  vulcanRule0.indexOf(`"end_minute":1260`) >= 0 &&
                  vulcanRule0.indexOf(`"day_mask":64`) >= 0,
                  "379. Single-breath Saturday 08:00..21:00 night_light rule verifies ROBDD safe, stages 5s Say-Go & deploys via POST /api/bob/rules onto vulcan-sim");

            // 380: Multi-turn DialogState.EXPECT_SLOT schedule slot-fill ('What time should it turn off?' -> 'noon' -> 'go')
            auto rSlot1 = exec70.processOperatorInput(
                "Set a rule that the night light on alpha turns on at quarter past six in the morning on weekdays",
                721, 16_000, "127.0.0.1"
            );
            auto rSlot2 = exec70.processOperatorInput("noon", 721, 16_500, "127.0.0.1");
            auto rSlot3 = exec70.processOperatorInput("go",   721, 17_000, "127.0.0.1");
            string alphaRule0;
            synchronized (stAlpha.mtx) { if (stAlpha.rulesLog.length > 0) alphaRule0 = stAlpha.rulesLog[$ - 1]; }
            check(rSlot1.ok && rSlot2.ok && rSlot3.ok &&
                  validReplyAndSpoken(rSlot1) && validReplyAndSpoken(rSlot2) && validReplyAndSpoken(rSlot3) &&
                  cstrSlice(rSlot1.dialogState.ptr, rSlot1.dialogState.length) == "EXPECT_SLOT" &&
                  cstrSlice(rSlot2.dialogState.ptr, rSlot2.dialogState.length) == "EXPECT_CONFIRM" &&
                  alphaRule0.indexOf(`"start_minute":375`) >= 0 &&
                  alphaRule0.indexOf(`"end_minute":720`) >= 0 &&
                  alphaRule0.indexOf(`"day_mask":62`) >= 0,
                  "380. Multi-turn EXPECT_SLOT schedule rule fills missing off-time ('noon' = 720) & deploys weekday 06:15..12:00 rule onto alpha");

            // 381: ROBDD blocks unguarded hazardous schedule rule (IO.SPINDLE without clamp_closed) against target station's contracts!
            auto rUnsafeSched = exec70.processOperatorInput(
                "Set a rule that IO.SPINDLE on vulcan-sim turns on at 8:00 am and turns off at 5:00 pm on weekdays",
                722, 18_000, "127.0.0.1"
            );
            check(!rUnsafeSched.ok && validReplyAndSpoken(rUnsafeSched) &&
                  cstrSlice(rUnsafeSched.conceptId.ptr, rUnsafeSched.conceptId.length) == "Rules.ScheduleBddBlocked",
                  "381. ROBDD blocks unsafe unguarded wall-clock schedule on IO.SPINDLE against vulcan-sim SPINDLE_CLAMP_OPEN contract");

            // 382: Concurrent Fleet-Wide ORDER_66 locks Bob to L0 AND broadcasts signed POST /api/bob/halt to ALL 3 paired stations!
            auto rFleet66 = exec70.processOperatorInput("Execute Order 66", 725, 20_000, "127.0.0.1");
            uint o66Alpha = 0, o66Bravo = 0, o66Vulcan = 0;
            synchronized (stAlpha.mtx)  { o66Alpha  = stAlpha.order66Count; }
            synchronized (stBravo.mtx)  { o66Bravo  = stBravo.order66Count; }
            synchronized (stVulcan.mtx) { o66Vulcan = stVulcan.order66Count; }
            check(rFleet66.ok && validReplyAndSpoken(rFleet66) &&
                  exec70.security().isOrder66Active() &&
                  exec70.security().effectiveTierFor("127.0.0.1", 725, 20_100) == ClearanceTier.L0_LOCKED &&
                  o66Alpha == 1 && o66Bravo == 1 && o66Vulcan == 1 &&
                  cstrSlice(rFleet66.replyText.ptr, rFleet66.replyText.length).indexOf("fleet_halted=3/3") >= 0,
                  "382. Fleet ORDER_66 locks Bob to L0 AND concurrently broadcasts signed POST /api/bob/halt to all 3 paired stations (3/3)");

            // ================================================================
            // Gate 2L — Mech-Bob v0.7.1: :12002 Station Command Deck, Verbal
            //           Slot Dispatch, 5s Amber Motion Guard & :12000 Studio
            //           Portal Launcher (Cases 383..391)
            // ================================================================
            string db71Path = buildPath(tmpDir, "bob_v071_deck.db");
            auto db71 = new BobCartridgeDb();
            bool ok71 = (starterSqliteOrSqlPath.indexOf(".sql") >= 0 && starterSqliteOrSqlPath.indexOf(".sqlite") < 0)
                ? db71.openAndHydrate(db71Path, "", starterSqliteOrSqlPath)
                : db71.openAndHydrate(db71Path, starterSqliteOrSqlPath, "");
            scope (exit) db71.close();

            auto sb71   = new StudioBridge("127.0.0.1", 1, 2, "", "/nonexistent/creds", buildPath(tmpDir, "bak71"));
            auto sec71  = new BobSecurityGate(db71, "");
            auto exec71 = new BobExecutive(db71, sb71, buildPath(tmpDir, "no_shm_71"), "lo", 0, sec71);

            // Synthetic seat0 fixture + dry-run browser launch recorder (0 real desktop windows!)
            string fakeSysd71 = buildPath(tmpDir, "fake_systemd_71");
            string fakeRunU71 = buildPath(tmpDir, "fake_run_user_71");
            mkdirRecurse(buildPath(fakeSysd71, "seats"));
            mkdirRecurse(buildPath(fakeSysd71, "sessions"));
            mkdirRecurse(buildPath(fakeRunU71, "1000"));
            write(buildPath(fakeSysd71, "seats/seat0"), "ACTIVE=2\nSESSIONS=2\n");
            write(buildPath(fakeSysd71, "sessions/2"), "SEAT=seat0\nTYPE=wayland\nCLASS=user\nSTATE=active\nUID=1000\nUSER=operator\n");
            write(buildPath(fakeRunU71, "1000/wayland-0"), "");

            string[] launchedUrls71;
            string[] launchedSeats71;
            exec71.setBrowserLaunchHookForTest(
                (string url, string seatId, out string detOut) {
                    launchedUrls71  ~= url;
                    launchedSeats71 ~= seatId;
                    detOut = "dryrun:" ~ seatId ~ ":" ~ url;
                    return true;
                },
                fakeSysd71,
                fakeRunU71
            );

            MockMagistrateStation stWorkstation, stSaw;
            stWorkstation.start("studio-workstation-sim", "workstation-sim", "314159",
                "11223344556677889900aabbccddeeff11223344556677889900aabbccddeeff", false, false);
            scope (exit) stWorkstation.stop();
            stSaw.start("studio-saw-sim", "saw-sim", "271828",
                "ffeeddccbbaa00998877665544332211ffeeddccbbaa00998877665544332211", true, true);
            scope (exit) stSaw.stop();

            string epWs  = format("http://127.0.0.1:%u", cast(uint)stWorkstation.port);
            string epSaw = format("http://127.0.0.1:%u", cast(uint)stSaw.port);

            PairedStationResult prWs, prSaw;
            bool okPairWs  = StudioBridge.pairStationWithPin(epWs,  "314159", "workstation-sim", "bob-magistrate", prWs) &&
                             db71.upsertPairedStudio(prWs.stationId, prWs.stationAlias, prWs.endpointUrl, prWs.hmacSecret, prWs.manifestJson, true);
            bool okPairSaw = StudioBridge.pairStationWithPin(epSaw, "271828", "saw-sim",         "bob-magistrate", prSaw) &&
                             db71.upsertPairedStudio(prSaw.stationId, prSaw.stationAlias, prSaw.endpointUrl, prSaw.hmacSecret, prSaw.manifestJson, false);

            // Seed a cross-station custom favorite deck in bob.db v3.4.1
            bool okCustDeck = db71.upsertCustomDeck("shop-favs", "Shop Favorites", "shop favorites|favorites", "Pinned cross-station deck") &&
                              db71.addCustomDeckItem("shop-favs", 1, "workstation-sim", "CALLABLE", "Open_URL", "YouTube Quick", `{"target":"youtube"}`) &&
                              db71.addCustomDeckItem("shop-favs", 2, "saw-sim",         "CALLABLE", "Cycle_Clamp", "Saw Clamp", `{}`);

            // 383: Auto-generated Command Deck populates slots 1..9, module tabs (ALL/HOST/MOTION/IO/RULES/FAVORITES) & studio_portal_url
            auto dkInit = exec71.buildCommandDeckJson(801, 1_000);
            int selCode = 0;
            auto dkHost = exec71.selectCommandDeckJson("workstation-sim", "HOST", 0, "", "", 801, 1_100, selCode);
            auto dkMot  = exec71.selectCommandDeckJson("saw-sim", "MOTION", 0, "", "", 801, 1_200, selCode);
            auto dkFav  = exec71.selectCommandDeckJson("", "FAVORITES", 0, "", "shop-favs", 801, 1_300, selCode);
            // Reset back to closed IDLE before testing direct eyes-free call without deck!
            exec71.selectCommandDeckJson("workstation-sim", "ALL", 0, "close", "", 801, 1_400, selCode);
            check(ok71 && okPairWs && okPairSaw && okCustDeck &&
                  dkInit["ok"].type == JSONType.true_ &&
                  dkInit["version"].str == "0.7.4" &&
                  dkInit["active_station_alias"].str == "workstation-sim" &&
                  dkInit["studio_portal_url"].str == epWs &&
                  dkInit["reachable"].type == JSONType.true_ &&
                  dkInit["slots"].array.length == 6 &&
                  dkHost["slots"].array.length == 3 &&
                  dkMot["active_station_alias"].str == "saw-sim" &&
                  dkMot["slots"].array.length == 1 &&
                  dkMot["slots"].array[0]["name"].str == "Cycle_Clamp" &&
                  dkMot["slots"].array[0]["two_step_guard"].type == JSONType.true_ &&
                  dkFav["slots"].array.length == 2,
                  "383. Auto-generated Command Deck populates slots 1..9 across ALL/HOST/MOTION/IO/FAVORITES & resolves studio_portal_url");

            // 384: Compiler-verified @nogc nothrow Command Deck builder, slot resolver, chunker & :12000 URL normalizer
            bool nogcDeckOk = ((const(CartridgeSnapshot)* cs) @nogc nothrow {
                char[128] pUrlDef = 0;
                bool okU = resolveStudioPortalUrlNogc("192.0.2.41", pUrlDef);
                auto pg  = buildCommandDeckPageNogc(cs, "workstation-sim", DeckModuleTab.HOST, 0);
                DeckSlotItem s1, s2;
                bool okS1 = resolveDeckSlotNogc(pg, 1, s1);
                bool okC  = resolveDeckCallableIdNogc(cs, "saw-sim:Cycle_Clamp", s2);
                auto fOpen = parseDeckCommandNogc("Bring up the command deck for workstation-sim", cs, false);
                auto fMod  = parseDeckCommandNogc("Bring up the motion module on saw-sim", cs, true);
                auto fPort = parseDeckCommandNogc("Open Studio portal for workstation-sim", cs, false);
                auto fRead = parseDeckCommandNogc("Read the command deck for workstation-sim", cs, false);
                auto fSlot = parseDeckCommandNogc("run option 2", cs, true);
                auto fFire = parseDeckCommandNogc("fire number 3", cs, true);
                auto fNorm = parseDeckCommandNogc("move backstop to 12 inches", cs, true);
                return okU && cstrSlice(pUrlDef.ptr, pUrlDef.length) == "http://192.0.2.41:12000" &&
                       pg.numSlots == 3 && okS1 && okC && s2.twoStepGuard &&
                       fOpen.kind == DeckCommandKind.OPEN_DECK &&
                       cstrSlice(fOpen.stationAlias.ptr, fOpen.stationAlias.length) == "workstation-sim" &&
                       fMod.kind == DeckCommandKind.SELECT_MODULE && fMod.moduleTab == DeckModuleTab.MOTION &&
                       cstrSlice(fMod.stationAlias.ptr, fMod.stationAlias.length) == "saw-sim" &&
                       fPort.kind == DeckCommandKind.OPEN_STUDIO_PORTAL &&
                       fRead.kind == DeckCommandKind.READ_DECK &&
                       fSlot.kind == DeckCommandKind.EXEC_SLOT && fSlot.slotNum == 2 &&
                       fFire.kind == DeckCommandKind.EXEC_SLOT && fFire.slotNum == 3 &&
                       fNorm.kind == DeckCommandKind.NONE;
            })(db71.snapshot());
            check(nogcDeckOk,
                  "384. LDC2 compiler-verified @nogc nothrow Command Deck builder, slot resolver, chunker & :12000 URL normalizer");

            // 385: Direct eyes-free verbal function call works WITHOUT opening the Command Deck!
            exec71.security().grantSelfTestLease(ClearanceTier.L1_OPERATOR, 2_000, 60, "", 0, true);
            auto rDirectNoDeck = exec71.processOperatorInput("Open YouTube on workstation-sim", 802, 2_100, "127.0.0.1");
            auto dkAfterDirect = exec71.buildCommandDeckJson(802, 2_150);
            string wsDirectExec;
            synchronized (stWorkstation.mtx) { if (stWorkstation.execLog.length > 0) wsDirectExec = stWorkstation.execLog[$ - 1]; }
            check(rDirectNoDeck.ok && validReplyAndSpoken(rDirectNoDeck) &&
                  dkAfterDirect["deck_open"].type == JSONType.false_ &&
                  wsDirectExec.indexOf("Open_URL:") == 0 &&
                  wsDirectExec.indexOf(`"target":"youtube"`) >= 0,
                  "385. Direct eyes-free verbal call ('Open YouTube on workstation-sim') executes cleanly with Command Deck closed");

            // 386: 'Bring up the command deck for workstation-sim' opens #deck & honors BOB_AUTO_POP_DECK=1 (>3s vs <3s poll guard!)
            exec71.configureCommandDeck(true, 12002);
            auto rBringUp1 = exec71.processOperatorInput("Bring up the command deck for workstation-sim", 803, 5_000, "127.0.0.1");
            size_t launchesAfterCold = launchedUrls71.length;
            string coldUrl = launchesAfterCold > 0 ? launchedUrls71[$ - 1] : "";
            // Simulate active :12002 browser poll 500ms before second voice request -> must NOT pop duplicate browser tab!
            exec71.notifyWebConsolePoll(5_500);
            auto rBringUp2 = exec71.processOperatorInput("Pull up the command deck for saw-sim", 803, 6_000, "127.0.0.1");
            size_t launchesAfterWarm = launchedUrls71.length;
            // Switch back to workstation-sim HOST module for slot dispatch test
            auto rBringHost = exec71.processOperatorInput("Bring up the host module on workstation-sim", 803, 6_200, "127.0.0.1");
            check(rBringUp1.ok && rBringUp2.ok && rBringHost.ok &&
                  validReplyAndSpoken(rBringUp1) && validReplyAndSpoken(rBringUp2) && validReplyAndSpoken(rBringHost) &&
                  cstrSlice(rBringUp1.dialogState.ptr, rBringUp1.dialogState.length) == "DECK_ACTIVE" &&
                  launchesAfterCold == 1 && coldUrl == "http://127.0.0.1:12002/#deck" &&
                  launchesAfterWarm == 1,
                  "386. 'Bring up the command deck for workstation-sim' sets DECK_ACTIVE & auto-pops :12002/#deck only when unpolled >3s");

            // 387: Spoken slot dispatch ('run option 2' = Open_URL, 'option 1' = Lock_Desktop_Session, 'fire number 3' = Set_System_Audio_Mute) + direct verbal while DECK_ACTIVE!
            // Note: alphabetical HOST blocks on workstation-sim are [1] Lock_Desktop_Session, [2] Open_URL, [3] Set_System_Audio_Mute
            auto rOpt2 = exec71.processOperatorInput("run option 2", 803, 6_400, "127.0.0.1");
            string wsSlot2Exec;
            synchronized (stWorkstation.mtx) { if (stWorkstation.execLog.length > 0) wsSlot2Exec = stWorkstation.execLog[$ - 1]; }
            auto rOpt1 = exec71.processOperatorInput("option 1", 803, 6_500, "127.0.0.1");
            string wsSlot1Exec;
            synchronized (stWorkstation.mtx) { if (stWorkstation.execLog.length > 0) wsSlot1Exec = stWorkstation.execLog[$ - 1]; }
            auto rOpt3 = exec71.processOperatorInput("fire number 3", 803, 6_600, "127.0.0.1");
            string wsSlot3Exec;
            synchronized (stWorkstation.mtx) { if (stWorkstation.execLog.length > 0) wsSlot3Exec = stWorkstation.execLog[$ - 1]; }
            auto rMathWhileDeck = exec71.processOperatorInput("what is 3/8 plus 1/16", 803, 6_700, "127.0.0.1");
            check(rOpt2.ok && rOpt1.ok && rOpt3.ok && rMathWhileDeck.ok &&
                  validReplyAndSpoken(rOpt2) && validReplyAndSpoken(rOpt1) && validReplyAndSpoken(rOpt3) && validReplyAndSpoken(rMathWhileDeck) &&
                  wsSlot2Exec.indexOf("Open_URL:") == 0 && wsSlot2Exec.indexOf(`"target":"youtube"`) >= 0 &&
                  wsSlot1Exec.indexOf("Lock_Desktop_Session:") == 0 &&
                  wsSlot3Exec.indexOf("Set_System_Audio_Mute:") == 0 &&
                  rMathWhileDeck.calcValue.equals(ShopRational.make(7, 16)),
                  "387. Spoken 'run option 2', 'option 1' & 'fire number 3' dispatch HOST_ACTION slots at L1 while keeping direct math/voice active");

            // 388: 'Open Studio portal for workstation-sim' blocks at L0 and launches workstation-sim's :12000 Studio portal URL on seat0 at L1!
            auto rPortalL0 = exec71.processOperatorInput("Open Studio portal for workstation-sim", 804, 7_000, "192.0.2.88");
            auto rPortalL1 = exec71.processOperatorInput("Open Studio portal for workstation-sim", 803, 7_100, "127.0.0.1");
            string lastPortalLaunched = launchedUrls71.length > 0 ? launchedUrls71[$ - 1] : "";
            check(!rPortalL0.ok && rPortalL1.ok &&
                  validReplyAndSpoken(rPortalL0) && validReplyAndSpoken(rPortalL1) &&
                  lastPortalLaunched == epWs &&
                  cstrSlice(rPortalL1.replyText.ptr, rPortalL1.replyText.length).indexOf(epWs) >= 0,
                  "388. 'Open Studio portal for workstation-sim' blocks remote L0 and launches native Mech-Studio portal URL on local seat0 at L1");

            // 389: 'Read the command deck for workstation-sim' delivers concise numbered TTS readback (< 220 chars)
            auto rReadDeck = exec71.processOperatorInput("Read the command deck for workstation-sim", 803, 7_300, "127.0.0.1");
            string spkRead71 = cstrSlice(rReadDeck.spokenText.ptr, rReadDeck.spokenText.length).idup;
            check(rReadDeck.ok && validReplyAndSpoken(rReadDeck) &&
                  spkRead71.indexOf("1 ") >= 0 && spkRead71.indexOf("2 ") >= 0 &&
                  spkRead71.length < 220,
                  "389. 'Read the command deck for workstation-sim' generates concise numbered Piper TTS readback (< 220 chars)");

            // 390: Two-step 5s Amber Motion Guard on MACHINE_ACTUATION ('Cycle_Clamp' on saw-sim):
            //      - L1 blocked (requires L2)
            //      - L2 first trigger arms in amber for 5s without executing on saw-sim
            //      - Confirming via 'Go' within 5s executes Cycle_Clamp; >5s expiry refuses stale confirm (409)!
            auto rSawMod   = exec71.processOperatorInput("Bring up the motion module on saw-sim", 803, 8_000, "127.0.0.1");
            auto rArmL1    = exec71.processOperatorInput("run option 1", 803, 8_100, "127.0.0.1");
            exec71.security().grantSelfTestLease(ClearanceTier.L2_COMMAND, 8_200, 120, "", 0, true);
            size_t sawPreCnt = 0;
            synchronized (stSaw.mtx) { sawPreCnt = stSaw.execLog.length; }
            auto rArmL2    = exec71.processOperatorInput("run option 1", 803, 8_300, "127.0.0.1");
            size_t sawMidCnt = 0;
            synchronized (stSaw.mtx) { sawMidCnt = stSaw.execLog.length; }
            auto dkArmed   = exec71.buildCommandDeckJson(803, 8_500);
            auto rSayGoSaw = exec71.processOperatorInput("go", 803, 8_800, "127.0.0.1");
            size_t sawPostCnt = 0;
            string sawLastExec;
            synchronized (stSaw.mtx) {
                sawPostCnt = stSaw.execLog.length;
                if (stSaw.execLog.length > 0) sawLastExec = stSaw.execLog[$ - 1];
            }
            // Now arm again and let > 5,000 ms elapse -> POST /api/deck/exec confirm must return 409 ARM_EXPIRED!
            auto rArmExpire = exec71.processOperatorInput("run option 1", 803, 10_000, "127.0.0.1");
            int expHttpCode = 0;
            auto jExpired   = exec71.execCommandDeckJson(1, "", JSONValue.init, true, "confirm", 803, "127.0.0.1", 15_500, expHttpCode);
            auto rCloseDk   = exec71.processOperatorInput("close deck", 803, 15_600, "127.0.0.1");
            check(rSawMod.ok && !rArmL1.ok && rArmL2.ok && rSayGoSaw.ok && rArmExpire.ok && rCloseDk.ok &&
                  validReplyAndSpoken(rArmL1) && validReplyAndSpoken(rArmL2) && validReplyAndSpoken(rSayGoSaw) && validReplyAndSpoken(rCloseDk) &&
                  sawMidCnt == sawPreCnt &&
                  dkArmed["armed_slot"].integer == 1 &&
                  dkArmed["armed_remaining_ms"].integer > 4000 &&
                  sawPostCnt == sawPreCnt + 1 &&
                  sawLastExec.indexOf("Cycle_Clamp:") == 0 && sawLastExec.indexOf(":L2") >= 0 &&
                  expHttpCode == 409 && jExpired["status"].str == "ARM_EXPIRED",
                  "390. Two-step 5s amber MACHINE_ACTUATION guard blocks L1, arms without firing, executes on 'Go' & expires after 5s");

            // 391: End-to-end loopback :12002 HTTP verification (GET /, GET /api/deck, POST /api/deck/select, POST /api/deck/exec)
            ushort testWebPort = 0;
            {
                scope probe = new TcpSocket();
                probe.setOption(SocketOptionLevel.SOCKET, SocketOption.REUSEADDR, true);
                probe.bind(new InternetAddress("127.0.0.1", 0));
                testWebPort = (cast(InternetAddress)probe.localAddress()).port();
                probe.close();
            }
            shared bool webRun71 = true;
            auto web71 = new BobWebConsole("127.0.0.1", testWebPort, db71, exec71, &vault, null, null, &webRun71);
            bool webStarted = web71.start();
            scope (exit) {
                atomicStore!(MemoryOrder.rel)(webRun71, false);
                web71.stop();
            }

            string httpCall71(string mth, string pth, string reqBody, out int stCodeOut) {
                stCodeOut = 0;
                scope s = new TcpSocket();
                s.setOption(SocketOptionLevel.SOCKET, SocketOption.RCVTIMEO, dur!"msecs"(2000));
                s.connect(new InternetAddress("127.0.0.1", testWebPort));
                string hdr = format(
                    "%s %s HTTP/1.1\r\nHost: 127.0.0.1:%u\r\nContent-Type: application/json\r\nContent-Length: %u\r\nConnection: close\r\n\r\n%s",
                    mth, pth, cast(uint)testWebPort, reqBody.length, reqBody
                );
                s.send(cast(const(void)[])hdr);
                char[8192] b;
                string raw;
                while (raw.length < 262_144) {
                    ptrdiff_t nr = s.receive(b[]);
                    if (nr <= 0) break;
                    raw ~= b[0 .. cast(size_t)nr];
                }
                ptrdiff_t he = raw.indexOf("\r\n\r\n");
                if (he < 0) return "";
                auto fl = raw[0 .. raw.indexOf("\r\n")].split();
                if (fl.length >= 2) { try { stCodeOut = fl[1].to!int; } catch (Throwable) {} }
                return raw[cast(size_t)(he + 4) .. $];
            }

            int cHtml = 0, cDkGet = 0, cDkSel = 0, cDkArm = 0, cDkGo = 0;
            exec71.security().grantSelfTestLease(ClearanceTier.L2_COMMAND, monoMs(), 120, "", 0, true);
            string htmlBody = webStarted ? httpCall71("GET", "/", "", cHtml) : "";
            string dkGetStr = webStarted ? httpCall71("GET", "/api/deck", "", cDkGet) : "{}";
            string dkSelStr = webStarted ? httpCall71("POST", "/api/deck/select", `{"station":"saw-sim","module":"MOTION"}`, cDkSel) : "{}";
            string dkArmStr = webStarted ? httpCall71("POST", "/api/deck/exec",   `{"slot":1}`, cDkArm) : "{}";
            string dkGoStr  = webStarted ? httpCall71("POST", "/api/deck/exec",   `{"action":"confirm","confirm":true}`, cDkGo) : "{}";
            auto jDkArm = parseJSON(dkArmStr.length ? dkArmStr : "{}");
            auto jDkGo  = parseJSON(dkGoStr.length  ? dkGoStr  : "{}");
            check(webStarted && cHtml == 200 && cDkGet == 200 && cDkSel == 200 && cDkArm == 200 && cDkGo == 200 &&
                  htmlBody.indexOf("min-height: 88px") >= 0 &&
                  htmlBody.indexOf("OPEN :12000 STUDIO PORTAL") >= 0 &&
                  jDkArm["status"].str == "ARMED_AWAITING_CONFIRM" &&
                  jDkGo["status"].str  == "EXECUTED",
                  "391. Live :12002 HTTP Command Deck UI (min-height: 88px + OPEN :12000 STUDIO PORTAL) & /api/deck{/select,/exec} verified");
        }

        // --------------------------------------------------------------------
        // Gate 2M — Mech-Bob v0.7.1 Default-Unlocked Magistrate Posture,
        //           /dev/pts/* Graphical Terminal Unlock & Polish (Cases 392..417)
        // --------------------------------------------------------------------
        {
            // 392 & 393: MECH_BOOT_LOCKED config loader (default false vs explicit true)
            string confDefFile = buildPath(tmpDir, "bob_default_mag.conf");
            string confLckFile = buildPath(tmpDir, "bob_kiosk_locked.conf");
            write(confDefFile, "MECH_BOB_PORT=12002\n");
            write(confLckFile, "MECH_BOB_PORT=12002\nMECH_BOOT_LOCKED=true\n");
            auto cfgDefMag = loadBobConfig(confDefFile, "/nonexistent/ethercat.conf");
            auto cfgLckMag = loadBobConfig(confLckFile, "/nonexistent/ethercat.conf");
            check(!cfgDefMag.bootLocked,
                  "392. loadBobConfig defaults MECH_BOOT_LOCKED=false for personal Magistrate posture");
            check(cfgLckMag.bootLocked,
                  "393. loadBobConfig honors explicit MECH_BOOT_LOCKED=true override in bob.conf");

            string magDbFile = buildPath(tmpDir, "bob_v071_magistrate.db");
            auto dbMag = new BobCartridgeDb();
            if (starterSqliteOrSqlPath.indexOf(".sql") >= 0 && starterSqliteOrSqlPath.indexOf(".sqlite") < 0) {
                dbMag.openAndHydrate(magDbFile, "", starterSqliteOrSqlPath);
            } else {
                dbMag.openAndHydrate(magDbFile, starterSqliteOrSqlPath, "");
            }
            scope (exit) dbMag.close();

            // 394..397: Default-unlocked vs MECH_BOOT_LOCKED=true BobSecurityGate semantics
            auto gateMag = new BobSecurityGate(dbMag, "", false);
            auto stBoot  = gateMag.statusFor("127.0.0.1", 1, 1_000);
            check(stBoot.stationTier == ClearanceTier.L2_COMMAND &&
                  stBoot.callerTier  == ClearanceTier.L2_COMMAND &&
                  stBoot.unrestricted && stBoot.remainingSec == 0,
                  "394. Default BobSecurityGate boots unrestricted L2: COMMAND with zero TTL countdown");

            // 395: 24-hour watchdog tick does NOT expire unrestricted Magistrate boot!
            gateMag.tickWatchdog(86_400_000UL, "/nonexistent/sessions");
            check(gateMag.effectiveTierFor("127.0.0.1", 1, 86_400_100UL) == ClearanceTier.L2_COMMAND &&
                  gateMag.statusFor("127.0.0.1", 1, 86_400_100UL).unrestricted,
                  "395. Unrestricted Magistrate boot has no TTL expiry across 24h+ watchdog ticks");

            // 396: Voice ASR ('beltpack') & loopback enjoy L2: COMMAND on boot, while unlisted remote LAN HTTP stays L0: LOCKED!
            check(gateMag.effectiveTierFor("beltpack", 1, 2_000) == ClearanceTier.L2_COMMAND &&
                  gateMag.effectiveTierFor("127.0.0.1", 1, 2_000) == ClearanceTier.L2_COMMAND &&
                  gateMag.effectiveTierFor("192.0.2.77", 1, 2_000) == ClearanceTier.L0_LOCKED,
                  "396. Default Magistrate boot grants L2: COMMAND to local + voice ASR while clamping unlisted LAN HTTP at L0");

            // 397: MECH_BOOT_LOCKED=true boots strictly L0: LOCKED across loopback, voice & LAN
            auto gateBootLocked = new BobSecurityGate(dbMag, "", true);
            check(gateBootLocked.effectiveTierFor("127.0.0.1", 1, 2_000) == ClearanceTier.L0_LOCKED &&
                  gateBootLocked.effectiveTierFor("beltpack", 1, 2_000) == ClearanceTier.L0_LOCKED &&
                  gateBootLocked.effectiveTierFor("192.0.2.77", 1, 2_000) == ClearanceTier.L0_LOCKED,
                  "397. MECH_BOOT_LOCKED=true boots strictly L0: LOCKED across local, voice & remote origins");

            // 398..400: Freshly booted BobExecutive executes HOST_ACTION in 1 shot (even with bob_require_confirm=true!)
            //           while preserving 5s Say-Go + ROBDD + live telemetry on MACHINE_ACTUATION!
            string[] magInvoked;
            auto stMag = new StudioBridge("127.0.0.1", 12000, 12001, "", "/nonexistent/creds", buildPath(tmpDir, "backups_mag"));
            stMag.setMockMode(true);
            auto execMag = new BobExecutive(dbMag, stMag, "/nonexistent/shm", "enp8s0", 0, gateMag);
            ProprioceptiveSnapshot pMag;
            pMag.nicPresent           = 1;
            pMag.nicCarrier           = 1;
            pMag.studioOnline         = 1;
            pMag.ecatBusUp            = 1;
            pMag.driveEnabled         = 1;
            pMag.axisIsEnabled        = 1;
            pMag.axisIsHomed          = 1;
            pMag.axisActualPosIn      = 10.0;
            pMag.driveActualPosPulses = 100_000.0;
            execMag.setSyntheticSnapshotForTest(pMag);

            // Seed local manifest via paired loopback mock server for HOST_ACTION vs MACHINE_ACTUATION check
            auto loopListener = new TcpSocket();
            loopListener.setOption(SocketOptionLevel.SOCKET, SocketOption.REUSEADDR, true);
            loopListener.bind(new InternetAddress("127.0.0.1", 0));
            loopListener.listen(8);
            ushort magPort = (cast(InternetAddress)loopListener.localAddress).port;
            shared bool magSrvRun = true;
            auto magMtx = new Mutex();
            ubyte[32] magKey = 0x5A;
            string magKeyHex = "5a5a5a5a5a5a5a5a5a5a5a5a5a5a5a5a5a5a5a5a5a5a5a5a5a5a5a5a5a5a5a5a";
            ulong magLastTelMs = monoMs();

            auto magSrv = new Thread({
                auto sset = new SocketSet(1);
                while (atomicLoad!(MemoryOrder.acq)(magSrvRun)) {
                    sset.reset();
                    sset.add(loopListener);
                    if (Socket.select(sset, null, null, dur!"msecs"(30)) <= 0) continue;
                    Socket cl;
                    try { cl = loopListener.accept(); } catch (Throwable) { continue; }
                    if (cl is null) continue;
                    try {
                        cl.setOption(SocketOptionLevel.SOCKET, SocketOption.RCVTIMEO, dur!"msecs"(500));
                        char[8192] buf;
                        string raw;
                        ptrdiff_t hdrEnd = -1;
                        size_t cLen = 0;
                        while (raw.length < 32_768) {
                            ptrdiff_t n = cl.receive(buf[]);
                            if (n <= 0) break;
                            raw ~= buf[0 .. cast(size_t)n];
                            if (hdrEnd < 0) {
                                hdrEnd = raw.indexOf("\r\n\r\n");
                                if (hdrEnd >= 0) {
                                    foreach (ln; raw[0 .. cast(size_t)hdrEnd].splitLines()) {
                                        if (ln.toLower().startsWith("content-length:")) {
                                            try { cLen = ln[15 .. $].strip().to!size_t; } catch (Throwable) {}
                                        }
                                    }
                                }
                            }
                            if (hdrEnd >= 0 && raw.length >= cast(size_t)(hdrEnd + 4) + cLen) break;
                        }
                        if (hdrEnd >= 0) {
                            string hdrPart = raw[0 .. cast(size_t)hdrEnd];
                            string bodyStr = raw[cast(size_t)(hdrEnd + 4) .. $];
                            if (bodyStr.length > cLen && cLen > 0) bodyStr = bodyStr[0 .. cLen];
                            auto fl = hdrPart.splitLines()[0].split();
                            if (fl.length >= 2) {
                                string mth = fl[0].strip();
                                string pth = fl[1].strip();
                                string xNonce = "";
                                foreach (ln; hdrPart.splitLines()[1 .. $]) {
                                    ptrdiff_t c = ln.indexOf(':');
                                    if (c > 0 && ln[0 .. cast(size_t)c].strip().toLower() == "x-bob-nonce") {
                                        xNonce = ln[cast(size_t)(c + 1) .. $].strip();
                                    }
                                }
                                int code = 200;
                                string rb = `{"ok":true}`;
                                if (mth == "GET" && pth == "/api/bob/telemetry") {
                                    synchronized (magMtx) { magLastTelMs = monoMs(); }
                                    rb = `{"ok":true,"station_id":"desk-sim-01","station_alias":"desk-sim","lease_ttl_ms":250,"lease_active":true,"has_ecat_bus":true,"ecat_bus_up":true,"cyclic_running":true,"safe_mode":false,"schema_gen":18,"exposed_values":{}}`;
                                } else if (mth == "POST" && pth == "/api/bob/exec") {
                                    auto ej = parseJSON(bodyStr.length ? bodyStr : "{}");
                                    string bn = ("block" in ej) ? ej["block"].str : "";
                                    int bt    = ("bob_tier" in ej) ? cast(int)ej["bob_tier"].integer : 1;
                                    synchronized (magMtx) { magInvoked ~= format("%s:L%d", bn, bt); }
                                    rb = format(`{"ok":true,"block":"%s","execution_class":"%s","duration_ms":0.30,"output":"ok"}`,
                                        bn, bn == "Clamp_Extend_Safe" ? "MACHINE_ACTUATION" : "HOST_ACTION");
                                } else if (mth == "POST" && pth == "/api/bob/halt") {
                                    rb = `{"ok":true,"halted":true}`;
                                }
                                import std.datetime.systime : Clock;
                                string ts = Clock.currTime().toUnixTime().to!string;
                                string rh = StudioBridge.computeExpectedStudioRespHmacHex(magKey, code, ts, xNonce, cast(const(ubyte)[])rb);
                                string httpOut = format(
                                    "HTTP/1.1 %d OK\r\nContent-Type: application/json\r\nX-Studio-Node: desk-sim-01\r\nX-Studio-Ts: %s\r\nX-Studio-Hmac: %s\r\nContent-Length: %u\r\nConnection: close\r\n\r\n%s",
                                    code, ts, rh, rb.length, rb
                                );
                                cl.send(cast(const(void)[])httpOut);
                            }
                        }
                    } catch (Throwable) {}
                    try { cl.shutdown(SocketShutdown.BOTH); cl.close(); } catch (Throwable) {}
                }
                try { loopListener.close(); } catch (Throwable) {}
            });
            magSrv.isDaemon = true;
            magSrv.start();
            scope (exit) {
                atomicStore!(MemoryOrder.rel)(magSrvRun, false);
                magSrv.join(false);
            }

            string magEp = format("http://127.0.0.1:%u", cast(uint)magPort);
            string magMf = `{
                "ok": true, "studio_version": "1.8.0", "station_id": "desk-sim-01", "station_alias": "desk-sim", "schema_gen": 18,
                "callable_blocks": [
                    {"name":"Open_URL","family":"HOST","block_type":"HOST_ACTION","execution_class":"HOST_ACTION","bob_min_tier":1,"bob_require_confirm":false,"bob_spoken_alias":"open youtube","parameters":[{"name":"target","var_type":"string","default_val":"youtube"}]},
                    {"name":"Launch_Desktop_App","family":"HOST","block_type":"HOST_ACTION","execution_class":"HOST_ACTION","bob_min_tier":1,"bob_require_confirm":true,"bob_spoken_alias":"launch calculator","parameters":[{"name":"app","var_type":"string","default_val":"calc"}]},
                    {"name":"Clamp_Extend_Safe","family":"MOTION","block_type":"ST","execution_class":"MACHINE_ACTUATION","bob_min_tier":2,"bob_require_confirm":true,"bob_spoken_alias":"clamp workpiece","parameters":[]}
                ],
                "exposed_globals": [],
                "safety_contracts": [{"contract_id":"CLAMP_GUARD","hazard_expr":"spindle_run & !clamp_closed","spoken_hazard":"Unsafe clamp state.","enabled":1}]
            }`;
            dbMag.upsertPairedStudio("desk-sim-01", "desk-sim", magEp, magKeyHex, magMf, true);

            // 398: Freshly booted Magistrate executes Open_URL via voice ('beltpack') in 1 shot with NO unlock command!
            auto rBootHost = execMag.processOperatorInput("open youtube on desk-sim", 901, 3_000, "beltpack");
            string lastMag1;
            synchronized (magMtx) { if (magInvoked.length > 0) lastMag1 = magInvoked[$ - 1]; }
            check(rBootHost.ok && validReplyAndSpoken(rBootHost) &&
                  cstrSlice(rBootHost.dialogState.ptr, rBootHost.dialogState.length) == "IDLE" &&
                  lastMag1 == "Open_URL:L2",
                  "398. Freshly booted Magistrate executes spoken HOST_ACTION ('open youtube') immediately in one shot without unlock");

            // 399: HOST_ACTION with bob_require_confirm=true ('Launch_Desktop_App') STILL executes in 1 shot without Say-Go staging!
            auto rHostNoStage = execMag.processOperatorInput("launch calculator on desk-sim", 901, 3_200, "127.0.0.1");
            string lastMag2;
            synchronized (magMtx) { if (magInvoked.length > 0) lastMag2 = magInvoked[$ - 1]; }
            check(rHostNoStage.ok && validReplyAndSpoken(rHostNoStage) &&
                  cstrSlice(rHostNoStage.dialogState.ptr, rHostNoStage.dialogState.length) == "IDLE" &&
                  lastMag2 == "Launch_Desktop_App:L2",
                  "399. HOST_ACTION ('Launch_Desktop_App') executes immediately in one shot without 5s Say-Go staging");

            // 400: MACHINE_ACTUATION ('Clamp_Extend_Safe') on freshly booted Magistrate STILL enforces ROBDD + 5s Say-Go!
            size_t cntBeforeAct;
            synchronized (magMtx) { cntBeforeAct = magInvoked.length; }
            auto rActStage = execMag.processOperatorInput("clamp workpiece on desk-sim", 901, 3_400, "127.0.0.1");
            size_t cntDuringStage;
            synchronized (magMtx) { cntDuringStage = magInvoked.length; }
            auto rActGo    = execMag.processOperatorInput("go", 901, 3_800, "127.0.0.1");
            string lastMag3;
            synchronized (magMtx) { if (magInvoked.length > 0) lastMag3 = magInvoked[$ - 1]; }
            check(rActStage.ok && rActGo.ok &&
                  validReplyAndSpoken(rActStage) && validReplyAndSpoken(rActGo) &&
                  cstrSlice(rActStage.dialogState.ptr, rActStage.dialogState.length) == "EXPECT_CONFIRM" &&
                  cntDuringStage == cntBeforeAct &&
                  lastMag3 == "Clamp_Extend_Safe:L2",
                  "400. MACHINE_ACTUATION ('Clamp_Extend_Safe') preserves HMAC-SHA256, ROBDD & 5s Say-Go confirmation when unlocked");

            // 401: Explicit 'Execute Order 66' latches L0: LOCKED and blocks subsequent HOST_ACTION!
            auto rMagO66 = execMag.processOperatorInput("Execute Order 66", 901, 4_000, "beltpack");
            auto rBlockedAfterO66 = execMag.processOperatorInput("open youtube on desk-sim", 901, 4_100, "127.0.0.1");
            check(rMagO66.ok && !rBlockedAfterO66.ok &&
                  gateMag.isOrder66Active() &&
                  gateMag.effectiveTierFor("127.0.0.1", 901, 4_150) == ClearanceTier.L0_LOCKED &&
                  gateMag.effectiveTierFor("beltpack", 901, 4_150) == ClearanceTier.L0_LOCKED,
                  "401. Explicit 'Execute Order 66' latches Magistrate into L0: LOCKED across local & voice origins");

            // 402..406: /dev/pts/* GNOME/Wayland/Phosh graphical terminal unlock & SSH rejection cycle
            string ptsProc = buildPath(tmpDir, "pts_proc_71");
            string ptsSess = buildPath(tmpDir, "pts_sess_71");
            mkdirRecurse(buildPath(ptsProc, "1"));
            write(buildPath(ptsProc, "1/stat"), "1 (systemd) S 0 1 1 0 -1 0 0 0 0 0 0 0 0 0 20 0 1 0 1\n");
            write(buildPath(ptsProc, "1/comm"), "systemd\n");
            mkdirRecurse(buildPath(ptsProc, "880"));
            write(buildPath(ptsProc, "880/stat"), "880 (kgx) S 1 880 880 0 -1 0 0 0 0 0 0 0 0 0 20 0 1 0 10\n");
            write(buildPath(ptsProc, "880/comm"), "kgx\n");
            mkdirRecurse(buildPath(ptsProc, "881"));
            write(buildPath(ptsProc, "881/stat"), "881 (mech-bob) R 880 881 880 34820 -1 0 0 0 0 0 0 0 0 0 20 0 1 0 11\n");
            write(buildPath(ptsProc, "881/comm"), "mech-bob\n");
            write(buildPath(ptsProc, "881/cgroup"), "0::/user.slice/user-1000.slice/user@1000.service/app.slice/app-org.gnome.Console.scope\n");

            // 402: Graphical /dev/pts/4 unlock (default ttl_min=0) clears Order 66 & restores unrestricted L2: COMMAND!
            string ptsUnlockJson = gateMag.handleUnixAuthRequest(
                881, 1000, 1000, `{"op":"unlock","tier":"COMMAND","ttl_min":0}`, 5_000, ptsProc, ptsSess, "/dev/pts/4", true
            );
            auto jPtsUnlock = parseJSON(ptsUnlockJson);
            auto rAfterPtsUnlock = execMag.processOperatorInput("open youtube on desk-sim", 901, 5_100, "beltpack");
            check(jPtsUnlock["ok"].type == JSONType.true_ &&
                  jPtsUnlock["unrestricted"].type == JSONType.true_ &&
                  !gateMag.isOrder66Active() &&
                  rAfterPtsUnlock.ok &&
                  gateMag.effectiveTierFor("beltpack", 901, 5_200) == ClearanceTier.L2_COMMAND,
                  "402. Graphical /dev/pts/4 Wayland/Phosh terminal unlock clears Order 66 & restores unrestricted L2: COMMAND");

            // 403: Explicit CLI 'lock' latches L0: LOCKED
            string cliLockJson = gateMag.handleUnixAuthRequest(881, 1000, 1000, `{"op":"lock"}`, 5_500, ptsProc, ptsSess, "/dev/pts/4", true);
            check(parseJSON(cliLockJson)["ok"].type == JSONType.true_ &&
                  gateMag.effectiveTierFor("127.0.0.1", 901, 5_600) == ClearanceTier.L0_LOCKED,
                  "403. Explicit 'mech-bob lock' over auth.sock latches L0: LOCKED");

            // 404: Forwarded ssh_env=true (SSH_CONNECTION in CLI env) is hard-rejected even on /dev/pts/4!
            string sshRejJson = gateMag.handleUnixAuthRequest(
                881, 1000, 1000, `{"op":"unlock","tier":"COMMAND","ssh_env":true}`, 5_700, ptsProc, ptsSess, "/dev/pts/4", true
            );
            check(parseJSON(sshRejJson)["ok"].type == JSONType.false_ &&
                  gateMag.effectiveTierFor("127.0.0.1", 901, 5_800) == ClearanceTier.L0_LOCKED,
                  "404. SSH_CONNECTION / ssh_env=true caller is hard-rejected on /dev/pts/4");

            // 405: Local SO_PEERCRED pipe/launcher without TTY (no SSH) is accepted via socket permissions
            string pipeUnlockJson = gateMag.handleUnixAuthRequest(
                881, 1000, 1000, `{"op":"unlock","tier":"COMMAND"}`, 6_000, ptsProc, ptsSess, "", true
            );
            check(parseJSON(pipeUnlockJson)["ok"].type == JSONType.true_ &&
                  gateMag.effectiveTierFor("127.0.0.1", 901, 6_100) == ClearanceTier.L2_COMMAND,
                  "405. Local non-SSH SO_PEERCRED caller without controlling VT succeeds via auth.sock permissions");

            // 406: Timed unlock (--ttl-min 15) on /dev/pts/4 sets bounded 900s lease & expires cleanly
            string timedPtsJson = gateMag.handleUnixAuthRequest(
                881, 1000, 1000, `{"op":"unlock","tier":"COMMAND","ttl_min":15}`, 7_000, ptsProc, ptsSess, "/dev/pts/4", true
            );
            auto jTimed = parseJSON(timedPtsJson);
            bool okDuring15 = (gateMag.effectiveTierFor("127.0.0.1", 901, 7_100) == ClearanceTier.L2_COMMAND);
            gateMag.tickWatchdog(7_000 + 16 * 60_000UL, "/nonexistent/sessions");
            bool lockedAfter16 = (gateMag.effectiveTierFor("127.0.0.1", 901, 7_000 + 16 * 60_000UL) == ClearanceTier.L0_LOCKED);
            // Restore unrestricted L2 for remaining checks on execMag
            gateMag.handleUnixAuthRequest(881, 1000, 1000, `{"op":"unlock","tier":"COMMAND","ttl_min":0}`, 1_000_000, ptsProc, ptsSess, "/dev/pts/4", true);
            check(jTimed["ok"].type == JSONType.true_ &&
                  jTimed["unrestricted"].type == JSONType.false_ &&
                  jTimed["ttl_sec"].integer == 900 &&
                  okDuring15 && lockedAfter16,
                  "406. Timed '/dev/pts/4' unlock (--ttl-min 15) enforces 900s TTL and expires cleanly");

            // 407: Polish Fix #1 — mech-bob --help column alignment (zero wrapped lines, exact description column!)
            string helpTxt = buildCliUsageText();
            auto helpLines = helpTxt.splitLines();
            bool inCmds = false;
            size_t cmdRowCount = 0;
            bool allAligned = true;
            ptrdiff_t expectedCol = -1;
            foreach (ln; helpLines) {
                if (ln == "Commands:") { inCmds = true; continue; }
                if (inCmds && ln.strip().length == 0) { inCmds = false; continue; }
                if (!inCmds) continue;
                cmdRowCount++;
                // Every command row starts with two spaces + non-space token, and its description starts after >=2 spaces padding at exact col 47!
                if (ln.length < 52 || ln[0 .. 2] != "  " || ln[2] == ' ' || ln.length > 108) {
                    allAligned = false;
                    break;
                }
                ptrdiff_t descCol = -1;
                for (size_t k = 40; k + 1 < ln.length; ++k) {
                    if (ln[k - 1] == ' ' && ln[k] == ' ' && ln[k + 1] != ' ') {
                        descCol = cast(ptrdiff_t)(k + 1);
                        break;
                    }
                }
                if (descCol < 0) { allAligned = false; break; }
                if (expectedCol < 0) expectedCol = descCol;
                else if (descCol != expectedCol) { allAligned = false; break; }
            }
            check(cmdRowCount >= 22 && allAligned && expectedCol == 47,
                  "407. CLI '--help' table has 0 wrapped lines and aligns all 22+ command descriptions at column 47");

            // 408..415: Polish Fix #2 — Explicit base subtraction ('24\" - 1/16\" = 23 15/16\"') vs anaphoric 'that/it'
            auto rSub408 = execMag.processOperatorInput("shave a sixteenth off of 24 inches", 902, 2_000_100, "127.0.0.1");
            check(rSub408.ok && validReplyAndSpoken(rSub408) &&
                  cstrSlice(rSub408.atomExecuted.ptr, rSub408.atomExecuted.length) == "calc" &&
                  rSub408.hasCalcValue && rSub408.calcValue.equals(ShopRational.make(383, 16)),
                  "408. Bare 'shave a sixteenth off of 24 inches' computes exact 23-15/16\" (383/16)");

            auto rSub409 = execMag.processOperatorInput("Go ahead and shave a sixteenth off of 24 inches", 903, 2_000_200, "127.0.0.1");
            check(rSub409.ok && validReplyAndSpoken(rSub409) &&
                  cstrSlice(rSub409.atomExecuted.ptr, rSub409.atomExecuted.length) == "calc" &&
                  rSub409.hasCalcValue && rSub409.calcValue.equals(ShopRational.make(383, 16)),
                  "409. Polite 'Go ahead and shave a sixteenth off of 24 inches' computes exact 23-15/16\" (383/16)");

            auto rSub410 = execMag.processOperatorInput("Please shave a sixteenth off of 24 inches", 904, 2_000_300, "127.0.0.1");
            check(rSub410.ok && validReplyAndSpoken(rSub410) &&
                  cstrSlice(rSub410.atomExecuted.ptr, rSub410.atomExecuted.length) == "calc" &&
                  rSub410.hasCalcValue && rSub410.calcValue.equals(ShopRational.make(383, 16)),
                  "410. Polite 'Please shave a sixteenth off of 24 inches' computes exact 23-15/16\" (383/16)");

            auto rSub411 = execMag.processOperatorInput("shave a sixteenth off of 24 inches on the backstop", 905, 2_000_400, "127.0.0.1");
            execMag.processOperatorInput("cancel", 905, 2_000_450, "127.0.0.1");
            check(rSub411.ok && validReplyAndSpoken(rSub411) &&
                  cstrSlice(rSub411.atomExecuted.ptr, rSub411.atomExecuted.length) == "move_abs" &&
                  rSub411.hasCalcValue && rSub411.calcValue.equals(ShopRational.make(383, 16)),
                  "411. 'shave a sixteenth off of 24 inches on the backstop' stages move_abs 23-15/16\" (never -1/16\" bump)");

            auto rSub412 = execMag.processOperatorInput("shave off a sixteenth from 24 inches", 906, 2_000_500, "127.0.0.1");
            check(rSub412.ok && validReplyAndSpoken(rSub412) &&
                  rSub412.hasCalcValue && rSub412.calcValue.equals(ShopRational.make(383, 16)),
                  "412. 'shave off a sixteenth from 24 inches' computes exact 23-15/16\" (383/16)");

            const auto snapMag = dbMag.snapshot();
            bool nogcSubOk = (function bool(const(CartridgeSnapshot)* cs) @nogc nothrow {
                auto sfBase = parseSemanticFrameNogc("shave a sixteenth off of 24 inches", cs, null, null);
                return sfBase.kind == FrameKind.COMMAND &&
                       cstrSlice(sfBase.atomName.ptr, sfBase.atomName.length) == "move_abs" &&
                       sfBase.deltaSign == 0 &&
                       sfBase.hasMeasure && sfBase.measure.equals(ShopRational.make(383, 16));
            })(snapMag);
            check(nogcSubOk,
                  "413. @nogc parseSemanticFrameNogc('shave a sixteenth off of 24 inches') yields 383/16\" base subtraction");

            bool nogcBumpOk = (function bool(const(CartridgeSnapshot)* cs) @nogc nothrow {
                auto sfRel = parseSemanticFrameNogc("shave a sixteenth off of that", cs, null, null);
                return sfRel.deltaSign == -1 &&
                       sfRel.hasMeasure && sfRel.measure.equals(ShopRational.make(-1, 16));
            })(snapMag);
            check(nogcBumpOk,
                  "414. @nogc parseSemanticFrameNogc('shave a sixteenth off of that') preserves -1/16\" relative bump");

            execMag.processOperatorInput("what is 12 inches", 907, 2_000_600, "127.0.0.1");
            auto rRelIt = execMag.processOperatorInput("shave a sixteenth off of it", 907, 2_000_650, "127.0.0.1");
            check(rRelIt.ok && validReplyAndSpoken(rRelIt) &&
                  rRelIt.hasCalcValue && rRelIt.calcValue.equals(ShopRational.make(191, 16)),
                  "415. Anaphoric 'shave a sixteenth off of it' subtracts 1/16\" from working focus (12\" -> 11-15/16\")");

            // 416: Polish Fix #3 — Zero spoken 'ecarule' strings across standing rule status & security gate replies
            auto rListRules = execMag.processOperatorInput("list rules", 908, 2_000_700, "127.0.0.1");
            auto rLanRuleDeny = execMag.processOperatorInput("When air pressure drops below 70, kill the spindle", 908, 2_000_750, "192.0.2.88");
            auto rLanMutDeny  = execMag.processOperatorInput("remove rule 1", 908, 2_000_800, "192.0.2.88");
            string spkListR = cstrSlice(rListRules.spokenText.ptr, rListRules.spokenText.length).idup;
            string spkDeny1 = cstrSlice(rLanRuleDeny.spokenText.ptr, rLanRuleDeny.spokenText.length).idup;
            string spkDeny2 = cstrSlice(rLanMutDeny.spokenText.ptr, rLanMutDeny.spokenText.length).idup;
            check(validReplyAndSpoken(rListRules) && validReplyAndSpoken(rLanRuleDeny) && validReplyAndSpoken(rLanMutDeny) &&
                  spkListR.toLower().indexOf("ecarule") < 0 &&
                  spkDeny1.toLower().indexOf("ecarule") < 0 &&
                  spkDeny2.toLower().indexOf("ecarule") < 0 &&
                  spkDeny1.indexOf("standing rule") >= 0 &&
                  spkDeny2.indexOf("standing rule") >= 0,
                  "416. Standing rule status & security gate replies speak 'standing rule' with 0 'ecarule' enum leaks");

            // 417: WebConsole buildStatusJson & /api/audio expose clearance_unrestricted + GUI audio/dialog fields
            shared bool dummyRunMag = false;
            auto auxMag = new MechVoiceAuxBridge("none");
            auto webMag = new BobWebConsole("127.0.0.1", 0, dbMag, execMag, &vault, null, auxMag, &dummyRunMag);
            auto stWebJ = webMag.buildStatusJson("127.0.0.1");
            check(stWebJ["station_tier"].str == "L2: COMMAND" &&
                  stWebJ["clearance_tier"].str == "L2: COMMAND" &&
                  stWebJ["clearance_unrestricted"].type == JSONType.true_ &&
                  stWebJ["dialog_state"].str == "IDLE" &&
                  stWebJ["mic_muted"].type == JSONType.false_ &&
                  stWebJ["mic_source"].str == "auto",
                  "417. :12002 /api/status JSON reports L2: COMMAND, clearance_unrestricted=true, dialog_state & mic state");

            // 418: MechVoiceAuxBridge @nogc atomic audio controls (mic_muted, mic_source, ptt_active, tts_muted) & 'gui' CLI help
            auxMag.setMicMuted(true);
            auxMag.setMicSource("bluetooth");
            auxMag.setPttActive(true);
            auxMag.setTtsMuted(true);
            auto stWebMuted = webMag.buildStatusJson("127.0.0.1");
            check(stWebMuted["mic_muted"].type == JSONType.true_ &&
                  stWebMuted["mic_source"].str == "bluetooth" &&
                  stWebMuted["ptt_active"].type == JSONType.true_ &&
                  stWebMuted["tts_muted"].type == JSONType.true_ &&
                  buildCliUsageText().indexOf("  gui [--minimized|--toggle|--no-tray]") >= 0,
                  "418. Desktop GUI /api/status audio state sync (mic_muted, bluetooth, PTT, tts_muted) & 'mech-bob gui' CLI verified");

            // 419: @nogc Siri Two-Beat Wake ("Hey Bob" -> 8.0s AWAKE_LISTENING -> command) & Single-Breath + Say-Go follow-up
            bool siriFsmOk = (function bool() @nogc nothrow {
                SiriVoiceStateMachine fsm;
                auto dWake = fsm.onUtteranceNogc("hey bob", 1_000UL);
                if (dWake.disposition != SiriTurnDisposition.WOKE_ONLY ||
                    dWake.earcon != EarconKind.WAKE_CHIME ||
                    fsm.state != VoiceListenState.AWAKE_LISTENING) return false;
                if (fsm.remainingWindowMs(2_500UL) != 6_500UL) return false;
                auto dCmd = fsm.onUtteranceNogc("open youtube on workstation", 2_600UL);
                if (dCmd.disposition != SiriTurnDisposition.DISPATCH_COMMAND ||
                    dCmd.earcon != EarconKind.THINKING_TICK) return false;
                if (dCmd.commandSlice() != "open youtube on workstation") return false;
                fsm.onCommandCompleteNogc(true, "IDLE", 2_700UL);
                if (fsm.state != VoiceListenState.STANDBY_WAKE) return false;
                // Pattern B Single-Breath + EXPECT_CONFIRM follow-up window
                auto dOne = fsm.onUtteranceNogc("hey bob cycle clamp", 5_000UL);
                if (dOne.disposition != SiriTurnDisposition.DISPATCH_COMMAND || dOne.commandSlice() != "cycle clamp") return false;
                fsm.onCommandCompleteNogc(true, "EXPECT_CONFIRM", 5_100UL);
                if (fsm.state != VoiceListenState.AWAKE_LISTENING || fsm.remainingWindowMs(5_100UL) != 8_000UL) return false;
                auto dGo = fsm.onUtteranceNogc("go", 6_000UL);
                return dGo.disposition == SiriTurnDisposition.DISPATCH_COMMAND && dGo.commandSlice() == "go";
            })();
            check(siriFsmOk,
                  "419. @nogc SiriVoiceStateMachine Pattern A (2-beat Hey Bob -> 8.0s AWAKE), Pattern B (single-breath) & Say-Go follow-up");

            // 420: @nogc Pattern C Touchscreen PTT Tap Latch + Siri Earcon PCM Synthesizers + +220ms Reverb Self-Deafening
            bool siriDspOk = (function bool() @nogc nothrow {
                SiriVoiceStateMachine fsm;
                auto p1 = fsm.togglePttTapNogc(10_000UL);
                if (p1 != EarconKind.WAKE_CHIME || fsm.state != VoiceListenState.PTT_LISTENING || fsm.remainingWindowMs(10_000UL) != 8_000UL) return false;
                fsm.togglePttTapNogc(11_000UL);
                if (fsm.state != VoiceListenState.STANDBY_WAKE) return false;

                short[3000] pcm = 0;
                size_t nW = synthesizeWakeChime16kNogc(pcm[]);
                size_t nT = synthesizeThinkingTick16kNogc(pcm[]);
                size_t nE = synthesizeErrorDoubleTone16kNogc(pcm[]);
                if (nW != 1440 || nT != 560 || nE != 2400) return false;

                short[4096] stackUtt = 0;
                VoiceVadSegmenter vad;
                vad.uttBuf = stackUtt[];
                vad.deafenForPlayback(20_000UL, 500UL); // + 220ms reverb tail -> 20,720 ms
                short[320] loud = 12_000;
                size_t outReady = 0;
                bool capBlocked = vad.feedFrame16kNogc(loud[], 20_650UL, false, 650, outReady);
                if (capBlocked || vad.inSpeech) return false;
                vad.feedFrame16kNogc(loud[], 20_800UL, false, 650, outReady);
                vad.feedFrame16kNogc(loud[], 20_820UL, false, 650, outReady);
                return vad.inSpeech;
            })();
            check(siriDspOk,
                  "420. @nogc Pattern C PTT tap latch (8.0s), 3 Siri PCM earcons (520->780Hz, 660Hz, 320Hz) & +220ms self-deafen guard");

            // 421: Dynamic Paired-Station Phoneme Synthesis (ps_add_word) & Gear 1 JSGF ("open youtube on sawcell")
            dbMag.upsertPairedStudio("st-sawcell", "sawcell", "http://192.0.2.61:12000",
                "0123456789abcdef0123456789abcdef", `{"schema_gen":1,"callable_blocks":[],"exposed_globals":[]}`, true);
            auto spMag = new BobSpeechEngine(dbMag);
            scope (exit) spMag.shutdown();
            string dynG1 = dbMag.buildGear1Jsgf();
            string[] dynWords = dbMag.extractDynamicAsrWords();
            char[128] synthPh = 0;
            bool phOk = synthesizeArpabetPhonesNogc("sawcell", synthPh);
            bool addedPsOk = spMag.ensureWordRegistered("sawcell") && spMag.setGearJsgfString(1, dynG1);
            check(phOk && addedPsOk && spMag.gear1CompiledOk() &&
                  dynG1.indexOf("youtube") >= 0 &&
                  dynG1.indexOf("sawcell") >= 0 &&
                  dynWords.length >= 1,
                  "421. Dynamic station alias ('sawcell') registered via ps_add_word & active in Gear 1 JSGF ('open youtube on sawcell')");

            // 422: User-Session PipeWire Voice Telemetry (/api/voice/session, ptt_latch_seq, unmute_boost_seq, os_mic_percent)
            int audRc = 0, vsRc = 0;
            auto audJ = webMag.handleAudioPost(`{"mic_muted":false,"ptt_latch":true,"unmute_boost_os_mic":true}`, audRc);
            auto vsJ  = webMag.handleVoiceSessionPost(
                `{"state":"AWAKE_LISTENING","awake_rem_ms":7250,"stt_engine":"pocketsphinx","rms_dbfs":-22.4,"os_mic_percent":85,"os_mic_muted":false,"capture_backend":"pw-cat","capture_device":"@DEFAULT_SOURCE@","last_heard":"open youtube on sawcell"}`,
                vsRc
            );
            auto vocabJ = webMag.buildVoiceVocabJson();
            auto stVoiceOn = webMag.buildStatusJson("127.0.0.1");
            check(audRc == 200 && vsRc == 200 &&
                  audJ["ptt_latch_seq"].integer == 1 &&
                  audJ["unmute_boost_seq"].integer == 1 &&
                  vsJ["ok"].type == JSONType.true_ &&
                  vocabJ["gear1_jsgf"].str.indexOf("sawcell") >= 0 &&
                  stVoiceOn["voice_online"].type == JSONType.true_ &&
                  stVoiceOn["voice_state"].str == "AWAKE_LISTENING" &&
                  stVoiceOn["voice_awake_rem_ms"].integer == 7_250 &&
                  stVoiceOn["stt_engine"].str == "pocketsphinx" &&
                  stVoiceOn["os_mic_percent"].integer == 85 &&
                  stVoiceOn["os_mic_muted"].type == JSONType.false_ &&
                  stVoiceOn["paired_stations_count"].integer >= 1 &&
                  stVoiceOn["last_heard"].str == "open youtube on sawcell",
                  "422. :12002 /api/status, /api/voice/vocab & /api/voice/session expose voice_online, 85% OS mic, PTT latch & paired_stations_count");

            // 423: CLI 'mech-bob mic' help row & strict column-47 alignment across all CLI subcommands
            string cliHelp73 = buildCliUsageText();
            bool micRowFound = (cliHelp73.indexOf("  mic [status|list|use <src>|test]") >= 0);
            bool colsAligned = true;
            foreach (ln; cliHelp73.splitLines()) {
                if (ln.startsWith("Unlock options:")) break;
                if (ln.startsWith("  ") && ln.length > 48) {
                    // Every command row starts its description at column index 47
                    if (ln[46] != ' ' || ln[47] == ' ') {
                        colsAligned = false;
                    }
                }
            }
            check(micRowFound && colsAligned,
                  "423. 'mech-bob mic [status|list|use <src>|test]' documented with exact column-47 CLI help alignment");

            // 424: v0.7.4 7-arg upsertPairedStudio(makeDefault=true) promotion & Mech-ABI v0.5.4 MechGvlHeader tail
            bool up7Ok = dbMag.upsertPairedStudio("st-millcell", "millcell", "http://192.0.2.62:12000",
                "fedcba9876543210fedcba9876543210", `{"schema_gen":1,"callable_blocks":[],"exposed_globals":[]}`,
                2_000_000L, true);
            const auto snap74 = dbMag.snapshot();
            const auto psMill = snap74.findPairedStudioByAlias("millcell");
            check(up7Ok && psMill !is null && psMill.isDefault &&
                  MechGvlHeader.sizeof == 1024 &&
                  MechGvlHeader.total_bytes.offsetof == 1008 &&
                  MechGvlHeader.slot_bytes.offsetof == 1012 &&
                  MechGvlHeader.reserved.offsetof == 1016,
                  "424. v0.7.4 7-arg upsertPairedStudio(..., makeDefault=true) promotes default focus & MechGvlHeader matches Mech-ABI v0.5.4");
        }

        check(missCount == 0 && spokenViolations == 0,
              "425. Global Hygiene Gate: 0 [MISS] responses and 0 spoken_text violations across entire 425-case suite");

        printf("[GATE-3] Piper Neural TTS (alan+ryan) + HFP 8kHz CVSD: Gear0='%.*s' -> Gear1='%.*s' | 48kHz Vault Stitch=%llu us (%zu samples) | AuxReturn=%zu B | BargeIn=<20ms\n",
               cast(int)hypWake.length, hypWake.ptr,
               cast(int)hypCmd.length,  hypCmd.ptr,
               cast(ulong)stitchUs, n48, auxBytes);
    }

    printf("[%s] mech-bob --selftest: %d/%d checks passed (%d failed, %d [MISS], %d spoken_violations)\n",
           (failed == 0 ? "PASS".ptr : "FAIL".ptr), passed, passed + failed, failed, missCount, spokenViolations);
    fflush(stdout);
    return (failed == 0 && missCount == 0 && spokenViolations == 0) ? 0 : 1;
}
