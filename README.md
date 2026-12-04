# Mech-Bob (`B.O.B.` `v0.7.4`)

**Portable Magistrate Executive, Siri-Style PipeWire User Voice Engine (`mech-bob-voice`), Native GTK3/Cairo Desktop Deck (`mech-bob-gui`), Formal `ROBDD` Safety Verifier & Neural CVI Sidecar for `Mech-Studio` Industrial Controllers**

![Zero Runtime LLMs](https://img.shields.io/badge/Runtime_LLMs-0-success?style=flat-square)
![Zero Python](https://img.shields.io/badge/Runtime_Python-0-success?style=flat-square)
![Language](https://img.shields.io/badge/Dlang_%2B_C-%40nogc_Hot_Paths-007ec6?style=flat-square)
![ISA Baseline](https://img.shields.io/badge/ISA-Goldmont_SSE4.2_(0_AVX%2FFMA)-informational?style=flat-square)
![Reasoning Latency](https://img.shields.io/badge/Symbolic_Parse-%3C_0.5_ms-brightgreen?style=flat-square)
![Formal Safety](https://img.shields.io/badge/Safety_Verifier-ROBDD_Proven-orange?style=flat-square)
![License](https://img.shields.io/badge/License-GPL--3.0-blue?style=flat-square)

---

## Why B.O.B. Exists

Shop-floor saws, backstops, miter clamps, and multi-axis EtherCAT machines are hostile environments for stochastic AI. A controller pinned to a fanless Intel Atom `E3930` (`2 GiB–4 GiB` RAM, no GPU, no AVX) running a `1 kHz` `SCHED_FIFO` fieldbus loop cannot spare gigabytes of RAM for transformer weights, wait two seconds for cloud tokens, approximate `24 13/16" - 1/16"` in IEEE-754 floating-point, or gamble an unguarded spindle start on a prompt.

**`Mech-Bob` (`bobd` + `mech-bob`)** takes the opposite engineering path: **compile domain knowledge offline, execute deterministic symbolic algorithms online.** Drive manuals, CiA 402 fault trees, Boolean safety contracts, phonetic shop vocabulary, and pre-rendered neural speech clips are compiled at build time into an immutable SQLite cartridge (`bob-base.sqlite`), while `bobd` runs on housekeeping `CPU 0` in `< 65 MB` RSS—proving hardware rules with Reduced Ordered Binary Decision Diagrams (`ROBDD`), ticking `12`-byte cache-packed Behavior Trees at `20 Hz`, and monitoring machine health via `128-bit` `SSE4.2` SIMD.

| Metric / Capability | Typical LLM Voice Agent | `Mech-Bob` (`bobd` + `mech-bob-voice` + `mech-bob-gui` `v0.7.4`) |
| :--- | :--- | :--- |
| **Runtime Footprint (`RSS`)** | `4 GiB – 24 GiB+` VRAM / RAM + Python venv | **`< 65 MB` RSS** static-Dlang + C ELF (`0` Python) |
| **Minimum CPU ISA** | `AVX2` / `AVX-512` / CUDA / NPU | **Intel Atom Goldmont `SSE4.2`** (`objdump`-verified `0` AVX/FMA/BMI) |
| **Intent & Math Latency** | `400 ms – 3,500 ms` stochastic token stream | **`< 0.5 ms`** `@nogc` bottom-up semantic role chunker |
| **Emergency Stop Reflex** | Full ASR transcript + LLM tool-call roundtrip | **`< 20 ms` Gear-0 acoustic keyword spotter** (`stop` / `halt` / `abort`) |
| **Imperial Tape-Measure Math** | Hallucination-prone decimal float conversion | **Exact `128`-bit rational `p/q`** (`1/64"` & `.001"` + kerf batch planner) |
| **Actuation Rule Safety** | Unverified generated code / prompt instructions | **`< 0.25 ms` `@nogc` `ROBDD` formal proof** + automatic guard synthesis |
| **Network Dependency** | Cloud API keys & outbound HTTPS | **100% Air-Gapped** (offline PocketSphinx + Piper ONNX neural voices) |

---

## Shop-Floor Voice Transcripts

### 1. Exact `1/64"` Rational Cut-List Math, Anaphora & Mid-Sentence Repair
```text
Operator : "Move backstop to 24 and 13 sixteenths no wait 24 and 7 eighths."
B.O.B.   : "Target 24 and 7 eighths inches on backstop. Say go to move."
Operator : "Go."
B.O.B.   : "Moving backstop to 24 and 7 eighths inches."          [248,750 pulses]

Operator : "Take a sixteenth off that."
B.O.B.   : "Target 24 and 13 sixteenths inches on backstop. Say go to move."

Operator : "Plan 6 pieces at 14 and 3 eighths from a 96 inch bar with an eighth inch kerf."
B.O.B.   : "Batch armed: 6 pieces at 14 and 3 eighths inches, leaving 9 and 1 eighth drop."
```

### 2. Formal `ROBDD` Hazard Interception & Automatic Guard Synthesis
```text
Operator : "When IO.PART_READY turns on, energize IO.SPINDLE."
B.O.B.   : "Unsafe: spindle could energize while miter clamp is open.
            Add miter clamp closed guard and arm? Say go to confirm."
           [ROBDD: SPINDLE_CLAMP_OPEN intersect != BDD_ZERO |
            Auto-guard AND GVL:CYL.MITER_CLAMP.Closed == 1 -> re-proven BDD_ZERO in 18.4 us]

Operator : "Go."
B.O.B.   : "Guarded standing rule 1 armed at 20 hertz."
```

### 3. *Halo 2* Flat-Array Behavior Tree with Reed-Timeout Cylinder Recovery
```text
Operator : "Define protocol safe index: clamp workpiece, if clamp times out retract
            for a quarter second and retry once, then index next cut."
B.O.B.   : "Protocol safe index compiled into 13 behavior tree nodes and verified safe."

Operator : "Execute protocol safe index."
B.O.B.   : "Protocol safe index running at 20 hertz."
           [t=1500ms: CYL.MITER_CLAMP.Closed timeout -> BT_RETRY_BACKOFF retracts 250ms ->
            retries clamp -> Closed==1 -> pulses AXIS.BACKSTOP.MoveAbs]
B.O.B.   : "Protocol safe index complete."
```

### 4. Live `20 Hz` `GOAP` Fieldbus Recovery & `Execute Order 66` Lockdown
```text
Operator : "Fix error."
B.O.B.   : "Root cause: Ethernet carrier down on enp8s0. Step 1: check RJ45 cable on
            slave 0; watching link at 20 hertz."
           [Operator plugs in EtherCAT cable -> carrier==1 & BusUp==1 auto-detected]
B.O.B.   : "EtherCAT bus operational. Say go to clear drive fault on backstop."

Operator : "Execute Order 66."
B.O.B.   : "Order 66 executed. All drives disarmed, clearances revoked to tier zero,
            cartridge flushed, and host verified clean."
```

---

## Architecture

```text
  DESIGN-TIME CARTRIDGE FORGE (Build Host — Zero Runtime Footprint)
  ┌─────────────────────────────────────────────────────────────────────────┐
  │ cartridges/bob_base.sql  +  cartridges/bob-shop.dict (39-phone ARPAbet) │
  │   • Drive SDO maps & CiA 402 / AL fault trees (ECR60, Baldor e100)      │
  │   • ROBDD `safety_contracts` & pre-order `behavior_trees` bytecode      │
  │   • Offline Piper ONNX (`alan` + `ryan`) -> Opus Prosodic Phrase Vault  │
  └───────────────────────────────────┬─────────────────────────────────────┘
                                      │ immutable /usr/share/mech/cartridges/bob-base.sqlite
                                      ▼
  HOUSEKEEPING CPU 0 (`bobd` — Nice +5, < 65 MB RSS)        ISOLATED RT CPU 1..N (`SCHED_FIFO`)
  ┌──────────────────────────────────────────────────────┐  ┌──────────────────────────────────┐
  │ 3-Gear Audio Reflex (`8/16/48 kHz` HFP / Mech-Com)   │  │ `Mech-Studio` 1 kHz PLC Scan     │
  │   Gear 0 (<20ms Halt) · Gear 1 (Phrase-Island JSGF)  │  │   • AxisSupervisor & Soft Limits │
  │   Gear 2 (Free Dictation) · Piper Neural TTS         │  │   • 1 kHz Safety Interlocks      │
  ├──────────────────────────────────────────────────────┤  │   • BOB_CALLABLE Function Blocks │
  │ `@nogc` Symbolic Executive & Formal Verifier         │  ├──────────────────────────────────┤
  │   • 3-Stage `@nogc` Semantic Chunker + `EXPECT_SLOT` │  │ `/dev/shm/mech_gvl` Backplane    │
  │   • `ROBDD` Arena (`BddNode[2048]`, `<0.25ms` Proof) │◄─┼─► `PROT_READ` Seqlock Telemetry  │
  │   • `FlatBTNode[64]` (`12 B/node`) 20 Hz Executive   │  │ Loopback `:12000/api/bob/*`      │
  │   • `20 Hz` ECA Rules · `GOAP` Planner · Livingstone2│──┼─► Authenticated `BOB_EXEC` RPC   │
  │   • Spatial Wald `SPRT` · `SSE4.2` Goertzel · `ZVD`  │  ├──────────────────────────────────┤
  │   • Physical-Terminal Security (`L0`/`L1`/`L2`)      │  │ `Mech-EtherCAT` Master (`enp*`)  │
  └──────────────────────────────────────────────────────┘  └──────────────────────────────────┘
```

---

## Core Capabilities

- **`@nogc` `ROBDD` Formal Safety Verifier & Auto-Guard Synthesis (`bdd_verify.d`):** Compiles proposed `WHEN -> DO` hardware rules, `1 kHz` Studio interlocks, and Behavior Trees into canonical Reduced Ordered Binary Decision Diagrams (`BddNode[2048]`, open-addressed unique table + `ite` memo cache) against `bob.db :: safety_contracts`. Unsafe transitions extract a shortest-path counterexample in plain shop English and synthesize the minimal missing guard literal (`intersect == BDD_ZERO`) in `< 0.25 ms`.
- **Cache-Packed Flat-Array Behavior Trees (`behavior_tree.d`):** Compiles spoken multi-step protocols with timeouts, fallbacks, and cylinder retry/backoff recovery into `12`-byte `FlatBTNode[64]` pre-order arrays (`768 B` total = 12 L1 cache lines) with `O(1)` `skipIdx` sibling jumps, continuous `20 Hz` `BT_INVARIANT_GUARD` supervision, zero pointers, zero recursion, and `< 50 ms` immediate abort.
- **Welford-Seeded Spatial `SPRT`, `SSE4.2` Goertzel & `ZVD` Shaper Tuner (`proprioception_simd.d`):**
  - **Phase-Gated Spatial Wald `SPRT`:** Tracks sequential log-likelihood ratios across `±0.50"` travel zones against warmed Welford baselines (`n >= 20`, $\alpha = 0.001, \beta = 0.01$), raising early `SPRT_DRIFT_WARN` alerts before hard servo faults trip.
  - **4-Wide `SSE4.2` `SimdGoertzel4`:** Computes `60 Hz` mains, `120 Hz` rectifier ripple, ballscrew pitch, and blade tooth chatter simultaneously in a single `128-bit` `core.simd.float4` (`addps`/`subps`/`mulps`) loop.
  - **Singer & Seering `ZVD` Input-Shaper Estimator:** Extracts damped natural frequency $f_d$ and damping ratio $\zeta$ from a single jog ring-down (`"calibrate anti-sway on backstop"`) and outputs exact `Q16` 3-tap weights (`a1_q16 + a2_q16 + a3_q16 == 65536`).
- **3-Stage `@nogc` Semantic Role Chunker & Multi-Turn `EXPECT_SLOT` (`semantic_chunker.d`):** Normalizes mid-sentence repairs (`"no wait"`, `"scratch that"`), strips courtesy filler while preserving safety negations (`"never"`, `"don't"`, `"unless"`), resolves order-free intents, and opens `30s` `EXPECT_SLOT` follow-ups when dimensions or thresholds are omitted.
- **Magistrate Security Posture (`L0`/`L1`/`L2`), `/dev/pts/*` Local Socket Trust & Protocol `ORDER_66` (`security.d`, `order66.d`):** Boots unlocked at unrestricted `L2: COMMAND` by default (`MECH_BOOT_LOCKED=false`) for personal Magistrate tablets/workstations while clamping unlisted external LAN HTTP origins at `L0: LOCKED` (set `MECH_BOOT_LOCKED=true` in `/etc/mech/bob.conf` for shared shop kiosks). Saying `"Execute Order 66"` or running `mech-bob lock` latches the station into `L0: LOCKED`; local `mech-bob unlock` authenticates via `/run/mech-bob/auth.sock` (`0660`) + kernel `SO_PEERCRED` UID trust across Linux VTs, serial consoles, and graphical `/dev/pts/*` terminals (GNOME/Wayland/Phosh) while rejecting SSH sessions and remote HTTP/voice unlock attempts.

---

## Quickstart, CLI & HTTP API

### Build & Run Self-Test Suite (Debian Bookworm / Trixie `amd64`)
```bash
# Build Goldmont SSE4.2 binaries, verify 0 AVX/FMA/BMI via objdump, build Phrase Vault,
# execute the 424-assertion offline self-test suite, and package dist/mech-bob_0.7.4_amd64.deb:
./scripts/build_deb.sh

# Run sanitization & zero-PII verification gate:
./scripts/audit_sanitization.sh

# Install the FHS v1.2 Debian package (daemon + CLI + Siri PipeWire voice engine + GTK3/Cairo GUI):
sudo apt install ./dist/mech-bob_0.7.4_amd64.deb

# (Optional, AVX2 workstations only) Provision local whisper.cpp auxiliary ASR sidecar:
sudo ./scripts/setup_whisper_aux.sh
```

### `mech-bob` Operator & Commissioning CLI
| Command | Clearance | Purpose |
| :--- | :---: | :--- |
| `mech-bob status` / `mech-bob diagnose` | `L0+` | Live `CPU 0` health, RSS, Siri voice status, NIC carrier/CRC deltas & Livingstone2 root-cause report |
| `mech-bob mic [status\|list\|use <src>\|test]` | Desktop | Inspect PipeWire mic volume/mute, switch `auto`/`internal`/`bluetooth`, boost muted OS mic to `85%`, or run live dBFS meter |
| `mech-bob gui [--minimized\|--toggle\|--no-tray]` | Desktop | Launch or focus the native GTK3/Cairo Magistrate GUI (`mech-bob-gui`) & top-bar panel applet (auto-spawns `mech-bob-voice`) |
| `mech-bob ask "<utterance>"` | `L0–L2` | Execute any diagnostic question, `1/64"` calculation, host action, schedule rule, or guarded move |
| `mech-bob pair <alias> <host:port> --pin <6-digit>` | Local TTY | Pair a local or remote `Mech-Studio` (`v1.8.0+`) via one-time PIN -> 256-bit `HMAC-SHA256` |
| `mech-bob stations` / `attach <alias>` / `detach` | `L0+` | Inspect paired `Mech-Studio` stations, switch sticky station focus, or `sync` / `unpair` |
| `mech-bob skills` / `mech-bob sync-manifest` | `L0+` | Inspect or refresh `BOB_CALLABLE` Function Blocks & whitelisted globals |
| `mech-bob unlock [--operator\|--command]` | Local Socket | Restore unrestricted `L2`/`L1` (or timed `--ttl-min N`) from any local VT or `/dev/pts/*` terminal |
| `mech-bob lock` | Any | Immediately latch clearances back to `L0: LOCKED` |
| `mech-bob --selftest` | Offline | Run isolated `415+` assertion verification harness in `/tmp` without touching live state |

### `:12002` Executive Deck Endpoints (`127.0.0.1:12002` Default)
| Endpoint | Method | Purpose |
| :--- | :---: | :--- |
| `/api/status`, `/api/diagnose`, `/api/gvl` | `GET` | Real-time host/NIC/EtherCAT telemetry, causal fault tree & `/dev/shm/mech_gvl` snapshot |
| `/api/memory` | `GET` | Tier-1/2 focus, `ROBDD` proof stats, Behavior Tree cursor, `SPRT`, `SSE4.2` Goertzel & `ZVD` |
| `/api/ask` | `POST` | Submit text/voice utterance (`reply_text`, `spoken_text`, `proof_badge`, `dialog_state`) |
| `/api/deck`, `/api/deck/select`, `/api/deck/exec` | `GET`/`POST` | Auto-populated `1..9` Station Command Deck (`#deck`), module filter (`ALL`/`HOST`/`MOTION`/`IO`/`RULES`), 2-step motion guard & `:12000` Studio portal link |
| `/api/stations` | `GET`/`POST` | Inspect paired `Mech-Studio` stations or trigger PIN pairing, focus `attach`/`detach`, & `sync` |
| `/api/audio`, `/api/voice` | `POST` | Microphone mute/source/PTT control & offline Piper neural voice switch (`alan` / `ryan`) |
| `/api/rules`, `/api/maneuvers`, `/api/goap` | `GET`/`POST` | Inspect/manage `20 Hz` standing rules, Behavior Trees/maneuvers, GOAP plans & `.bak` stager |
| `/api/tts.wav` | `GET` | Stream last synthesized `16 kHz` offline Piper neural audio response (`alan` / `ryan`) |

---

## FHS v1.2 Layout

| Path | Ownership & Purpose |
| :--- | :--- |
| `/usr/lib/mech/mech-bob/bobd` | Goldmont `SSE4.2` Symbolic Executive & 3-Gear CVI daemon (`CPUQuota=35%`, `MemoryMax=128M`) |
| `/usr/lib/mech/mech-bob/mech-bob-voice` | User-session PipeWire `16 kHz` Siri voice daemon (2-beat `"Hey Bob"` wake, `@nogc` earcons, dual Whisper + dynamic PocketSphinx STT, `+220 ms` self-deafening) |
| `/usr/lib/mech/mech-bob/mech-bob-gui` | Pure compiled Dlang + GTK3/Cairo native Magistrate desktop deck, Siri pulse orb & Ayatana panel applet (`0` Electron) |
| `/usr/lib/mech/mech-bob/piper/` | Bundled offline `x86_64` Piper neural TTS binary & runtime shared libraries |
| `/usr/bin/mech-bob`, `mech-bob-voice`, `mech-bob-gui` | Turnkey operator CLI, user PipeWire voice daemon, native desktop GUI launcher & `--selftest` verifier |
| `/usr/lib/systemd/user/mech-bob-voice.service` | User-session systemd unit for `mech-bob-voice` |
| `/usr/share/applications/mech-bob.desktop` | Desktop launcher (`StartupWMClass=mech-bob`) + Desktop Actions (`Command Deck`, `Toggle Mic Mute`, `Execute Order 66`) |
| `/etc/xdg/autostart/mech-bob-{applet,voice}.desktop` | Desktop login autostart entries for top-bar panel indicator & PipeWire voice engine |
| `/usr/share/icons/hicolor/scalable/apps/mech-bob*.svg` | Scalable vector application & dynamic status icons (`mech-bob`, `-listening`, `-muted`, `-locked`) |
| `/usr/share/mech/cartridges/bob-base.sqlite` | Immutable factory cartridge (`v3.4.1`: SDOs, `safety_contracts`, `behavior_trees`, Phrase Vault) |
| `/usr/share/mech/cartridges/bob-shop.dict` | Verified `39`-phone ARPAbet shop acoustic lexicon (`0` missing-word grammar drops) |
| `/usr/share/mech/mech-bob/voices/` | Offline ONNX neural voice models (`en_GB-alan-medium`, `en_US-ryan-medium`) |
| `/etc/mech/bob.conf` | Site conffile (`MECH_BOOT_LOCKED`, NIC interface, bind port, optional `MECH_WHISPER_AUX_URL`) |
| `/var/lib/mech/mech-bob/bob.db` | Live SQLite WAL state (paired stations, calibrations, standing rules, operator notes, security audit) |

---

## Companion `Mech-Stack` Repositories

- **[`Mech-ABI`](https://github.com/StructBuild255/Mech-ABI)** — Zero-dependency Dlang/C shared-memory (`/dev/shm/mech_gvl` v2 seqlock) & UDP `:51999` wire contract.
- **[`Mech-Studio`](https://github.com/StructBuild255/Mech-Studio)** — Core `1 kHz` PLC runtime, `AxisSupervisor`, Web/Raylib HMI & `BOB_EXEC` gateway.
- **[`Mech-EtherCAT`](https://github.com/StructBuild255/Mech-EtherCAT)** — Deterministic CiA 402 EtherCAT master & `ZVD`-ready motion coordinator.
- **[`Mech-Com`](https://github.com/StructBuild255/Mech-Com)** — `48 kHz` Opus UDP mix-minus intercom hub & `COM.*` backplane sidecar.
- **[`Aparoid`](https://github.com/StructBuild255/Aparoid)** — Autonomous edge diagnostics & deterministic vision/telemetry cartridge suite.
- **[`Mech-Historian`](https://github.com/StructBuild255/Mech-Historian)** — Isolated SQLite WAL contactor & offline-resilient METAR weather historian.
- **[`Mech-Appliance`](https://github.com/StructBuild255/Mech-Appliance)** & **[`Mech-Manager`](https://github.com/StructBuild255/Mech-Manager)** — Turnkey `mech-init` appliance tooling & WireGuard fleet orchestrator.

---

## License

Copyright (c) 2026 StructBuild255. Released under the **GNU General Public License v3.0 (`GPL-3.0`)** — see [`LICENSE`](LICENSE) and [`NOTICE`](NOTICE).
