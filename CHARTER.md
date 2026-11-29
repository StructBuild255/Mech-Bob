# `Mech-Bob` (`v0.6.0`) — Architectural Charter

**Subsystem:** Autonomous Symbolic Executive, `@nogc` `ROBDD` Formal Safety Verifier & Auto-Guard Synthesizer, *Halo 2* Flat-Array Behavior Tree Executive, Welford + Spatial `SPRT` & `SSE4.2` Goertzel Proprioception, Two-Tier Working/Job Continuity, Physical-Terminal Security Gate (`L0/L1/L2`), Studio Config Synthesizer, Live ECA Rule Engine, GOAP Planner & Neural CVI Sidecar  
**Binary Targets:** `/usr/lib/mech/mech-bob/bobd`, `/usr/bin/mech-bob`, `/usr/lib/mech/mech-bob/piper/piper`  
**ISA Baseline:** Intel Atom Goldmont SSE4.2 (`-mcpu=goldmont`, `0` AVX/AVX2/FMA/BMI1/BMI2/LZCNT instructions)  
**Runtime Policy:** Zero Runtime LLMs | Zero Python | `@nogc` Hot Paths | Offline Piper Neural TTS (`alan` & `ryan`)

---

## 1. Core Thesis: Knowledge Compilation ("The Forge vs. Runtime Symbolic VI")

Industrial machine tools cannot tolerate stochastic hallucinations, multi-second GPU token latency, or gigabyte-scale neural weights competing with `1 kHz` `SCHED_FIFO` EtherCAT motion loops. At the same time, shop-floor operators and commissioning engineers need an executive partner that genuinely understands drive manuals, physical wire faults, imperial tape-measure fractions, blade kerfs, and spoken shop shorthand.

`Mech-Bob` resolves this tension by strictly separating **Design-Time Knowledge Compilation ("The Forge")** from **Run-Time Symbolic Execution ("B.O.B. Symbolic VI")**:

```text
+-------------------------------------------------------------------------+
| DESIGN TIME ("THE FORGE" — Offline Workstation / Package Build)         |
|   * Drive Manuals (RTelligent ECR60 CoE, Baldor MicroFlex e100, Mint)   |
|   * Deep SDO/Mint Registers, AL/CiA Faults, Wiring & Checklists (v2.0)  |
|   * Fieldbus Failure Modes (NIC carrier drops, CRC/WKC latches, 0xFF01) |
|   * Shop Lexicon, Double Metaphone Keys & 64th-Inch Prosodic Clips      |
|                                  |                                      |
|                     [mech-bob --build-cartridge]                        |
|                                  v                                      |
|        Immutable Blueprint: /usr/share/mech/cartridges/bob-base.sqlite  |
+-------------------------------------------------------------------------+
                                   |
            First-Boot Stamp + In-Place WAL Schema Migration
                                   v
+-------------------------------------------------------------------------+
| RUN TIME ("BOBD" — Edge Controller Housekeeping Core, < 65 MB RSS)      |
|   * /var/lib/mech/mech-bob/bob.db (SQLite WAL + learned aliases/verbs)  |
|   * 3-Layer Symbolic Resolver:                                          |
|       L1: Exact Action, Calibration, Macro & ShopRational Math          |
|       L2: Weighted Machine Ontology + Dynamic /dev/shm/mech_gvl Graph   |
|       L3: Interactive CLARIFY_SYMBOL Grounding (0 dead-end [MISS]!)     |
|   * < 5 ms @nogc 48 kHz Cosine-Crossfade Phrase Vault + /api/tts.wav    |
|   * 3-Gear Finite-State C Speech Engine (SSE4.2 PocketSphinx + eSpeak)  |
+-------------------------------------------------------------------------+
```

Heavy manuals, object dictionaries, and acoustic prosody are compiled **once** at package build time into normalized relational tables inside `bob-base.sqlite`. At runtime on an Intel Atom edge controller, `bobd` executes deterministic graph walks, exact 128-bit-safe rational arithmetic, and PLEXIL precondition checks in **`< 1 ms`** with **`0%` background CPU** when idle.

---

## 2. Five Permanent Engineering Laws

### Law 1 — Zero Runtime LLMs & Zero Python
Every binary, cartridge compiler, CLI utility, web console, and self-test in `Mech-Bob` is compiled native Dlang (`ldc2`) and C (`gcc`), backed by `libsqlite3`, `libopus`, `libpocketsphinx3`, and `libespeak-ng1`. No `.py` scripts or Python interpreters exist anywhere in the build, test, or `.deb` dependency graph.

### Law 2 — Goldmont SSE4.2 Silicon Discipline
Field motion controllers such as the OnLogic Karbon 300 (`Intel Atom E3930 / x7-E3950`) execute up to `SSE4.2` and trap immediately with `SIGILL` on `AVX`, `AVX2`, `FMA`, `BMI1`, `BMI2`, or `LZCNT` opcodes. Every compilation unit and packaged binary is verified via `objdump -d` disassembly gating to guarantee **`0` non-Goldmont vector or bit-manipulation instructions**.

### Law 3 — Backplane Read-Only Proprioception & Single-Writer Commands
`Mech-Studio` is the sole lifecycle owner of `/dev/shm/mech_gvl` (`Mech-ABI v3`). `bobd` maps `/dev/shm/mech_gvl` strictly read-only (`PROT_READ`), validating odd/even seqlock counters, slot quality flags, and monotonic `engine_heartbeat_ns` progression alongside `/sys/class/net/<iface>/*` and `/sys/class/thermal/*` at `10 Hz`.
- All `BOB.*` telemetry updates and all operator-confirmed machine commands flow exclusively through `Mech-Studio`'s canonical `127.0.0.1:12000` / `:12001` HTTP APIs.
- `bobd` never opens raw `AF_PACKET` EtherCAT sockets and never mutates foreign SHM slots directly.

### Law 4 — Livingstone2 Root-Cause Isolation & PLEXIL Guarded Execution
When a physical disturbance occurs (for example, a transient Ethernet carrier drop incrementing `/sys/class/net/<iface>/carrier_down_count`, causing a momentary EtherCAT `WKC` drop that latches `AxisSupervisor` `0xFF01` `AXIS_FAULT_COMM_LOSS` even after `MOTION.ECAT.BusUp` recovers and drive `0x603F == 0`), `bobd` walks its ordered acyclic `causal_fault_rules` graph from physical layer upward:
1. Identifies the true upstream root cause rather than repeating downstream symptom cascades.
2. Suppresses derivative alarms (`suppressed_downstream_alarms`).
3. Enforces PLEXIL-style preconditions (`guarded_plan_defs`): `halt` executes immediately without confirmation, whereas motion/arming commands (`move_abs`, `home_axis`, `enable_axis`, `clear_fault`) require verified preconditions plus an explicit `5 s` `EXPECT_CONFIRM` (`"Say go"`) operator handshake.

### Law 5 — Shop-Floor Conversational Ergonomics & `< 5 ms` Prosodic Vault
Shop speech arrives over noisy `8 kHz CVSD` / `16 kHz mSBC` headsets with mid-sentence corrections, homophones, and tape-measure pauses:
- **Exact `ShopRational` (`int64` / `int128` GCD):** Computes compound imperial fractions (`64ths`), machinist `thou` (`1/1000"`), `tenths` (`1/10000"`), linear kerf/trim cut lists, right-triangle diagonals, and 2-point empirical pulse-per-inch calibrations with zero IEEE-754 rounding drift.
- **Five Conversational UX Mechanics & Two-Tier Continuity:** Mid-sentence self-correction (`"no wait"`, `"scratch that"`), numeric-slot homophone coercion (`"for thirty seconds"` -> `4/32"` = `1/8"`), `@nogc` Double Metaphone target matching (`"bax top"` -> `BACKSTOP`), `1200 ms` tape-measure connector hold (`250 ms` terminal close), `10-minute` (`600 s`) anaphoric shop focus (`"take a sixteenth off that"`, `"half of that"`, `"plus 3/32"`), SQLite-persisted active batch cut ledger (`active_job_context`), episodic transition memory + spatial repeat-fault clustering (`episodic_events`), `@nogc` Welford running baselines (`baselines.d`), and persistent `CLARIFY_SYMBOL` / `TEACH_MODE` grounding into `bob.db` (`v3.2.0`).
- **Prosodic Phrase Vault:** Pre-synthesized `MID`/`FINAL` numbers `0..100` and all `63` reduced fractions `1/64..63/64` stitch at `48 kHz` with `5 ms` raised-cosine crossfades in `< 5 ms` (`0%` synthesis CPU), injected on `LANE_PRIORITY_VOICE` (`:51998`) with `< 20 ms` crew barge-in mute.

### Law 6 — Physical-Terminal-Only Asymmetric Clearance (`L0 / L1 / L2`)
`bobd` boots strictly into **`L0: LOCKED`**. Safety-critical stops (`stop`, `halt`, `abort`, `lock station`) and read-only telemetry/math always succeed at `L0` from any client, whereas moving steel, mutating `Mech-Studio` configs, or compiling tag-writing rules requires **`L2: COMMAND`** granted **only** over `/run/mech-bob/auth.sock` (`SO_PEERCRED` + `/proc` lineage + `seat0`/VT/UART verification — never over HTTP, voice passphrases, `sshd`, or Tailscale).
