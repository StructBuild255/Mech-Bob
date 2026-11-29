# `Mech-Bob` (`v0.4.1`)

**Autonomous Symbolic Executive (Least-Privilege `BOB_EXEC` Studio Skills & Whitelisted Globals, Executive Continuity, Episodic Memory & Spatial Fault Clustering, `@nogc` Welford Baselines, Offline-Safe Weather, `Mech-Studio` Config Synthesizer, Live `WHEN->DO` Rule Engine, `GOAP` Goal Planner, Tactical Maneuvers & Physical-Terminal `L0/L1/L2` Security Gate)** for the Mech Stack (`FHS v1.2`).

`Mech-Bob` pairs compiled Dlang (`ldc2 -mcpu=goldmont`) and C (`gcc -march=goldmont`) symbolic reasoning with an infused SQLite WAL `v3.2.0` industrial knowledge cartridge (`bob.db`), four autonomous executive engines (`Provisioner`, `20 Hz WHEN->DO Rules`, `GOAP Planner + Watcher`, `Star-Trek Tactical Maneuvers`), two-tier working/batch continuity, edge-triggered episodic timeline memory, `@nogc` Welford mechanical drift watchers, offline-resilient NOAA/Tempest weather, a kernel-verified Physical-Terminal Security Gate (`/run/mech-bob/auth.sock`), a 3-Layer Deterministic Ontology Resolver, exact `int64`/`int128` imperial shop math, a 3-Gear finite-state C speech engine (`libpocketsphinx3`), and a persistent warm **Offline Piper Neural TTS** worker (`alan` Ship-AI & `ryan` Shop-US voices + `< 5 ms` LRU WAV cache).

---

## Key Capabilities (`v0.4.1`)

- **Least-Privilege `Mech-Studio v1.7.2` Skill Grounding (`v0.4.1`):** Authenticates exclusively over loopback using `/var/lib/mech/mech-studio/.bob_api_token` (`0640 mech-studio:mech`, `BOB_EXEC` restricted to `/api/bob/*`), auto-discovering `BOB_CALLABLE` Function Blocks and `BOB_READABLE`/`BOB_WRITABLE` globals on `shm.header.schema_gen` bumps with `ShopRational` fraction parameter binding (`"run index kerf offset with eighth inch"` -> `{"kerf_in": "0.125"}`), `L1`/`L2` tier gates, `5s` Say-Go confirmation, `CALL_BLOCK` in `20 Hz` `WHEN->DO` rules and Tactical Maneuvers, and asymmetric `L0` `/api/bob/halt`.

- **Zero Runtime LLMs & Zero Python:** 100% deterministic compiled native code (`bobd` + `mech-bob`) with `< 65 MB` `bobd` RSS and `0` Python dependencies.
- **Intel Atom Goldmont SSE4.2 Safe:** Disassembly-verified (`objdump -d`) to contain **`0`** `AVX`, `AVX2`, `FMA`, `BMI1`, `BMI2`, or `LZCNT` instructions.
- **Physical-Terminal-Only Security Gate (`L0/L1/L2`):** Boots strictly at `L0: LOCKED` (asymmetric `halt`/`stop`/`lock station` + read-only telemetry/math always allowed; actuation & Studio mutation hard-blocked). Tier elevation (`mech-bob unlock --operator|--command`) is verified via `SO_PEERCRED` + `/proc` lineage + `seat0`/VT/UART checks over `/run/mech-bob/auth.sock` — never over HTTP, voice passphrases, `sshd`, or Tailscale, with full audit trail in `security_audit`.
- **Topological Bench Targets & Native Drive Units:** Resolves `"motor on eth 0"`, `"axis 0"`, `"slave 0"`, and bare `"motor"` alongside raw `pulses`/`counts`/`steps`, `revs`, `degrees`, and `mm` without requiring prior inch tape calibration, with verb-safe axis-only grounding.
- **Engine 1 — Bundled Hardware Provisioner & `Mech-Studio` Config Synthesizer:** Stages transactional `Mech-Studio` (`:12000`/`:12001`) blueprints (`RTELLIGENT_ECR60`, `BALDOR_E100_CAN`, `BALDOR_E100_ETH`, `PNEUMATIC_CLAMP_VALVE`, declarative `safety_interlocks`, and `:12001` HMI cards) with automatic `.bak` snapshot backup and atomic `"rollback last studio change"`.
- **Engine 2 — Live `20 Hz` `WHEN -> DO` Reactive Rule Compiler:** Compiles plain-English Event-Condition-Action rules into `standing_rules` in `bob.db`, evaluated at `20 Hz` on `CPU 0` with rising-edge hysteresis, `hold_ms` debounce, and `cooldown_ms`.
- **Engine 3 — Goal-Oriented Action Planner (`GOAP`) & `20 Hz` Recovery Watcher:** Synthesizes multi-step plans on `"fix error"` / `"recover system"` / `"clear fault and enable"` / `"bring backstop online and home"`, arming a live `20 Hz` hardware watcher on `[HUMAN_PHYSICAL]` steps (such as 24V ECR60 power cycles) that auto-advances unprompted when link/bus recovers.
- **Engine 4 — Star-Trek Tactical Maneuvers & Protocols:** Multi-step named command DAGs (`Maneuver Delta One`, `Battle Stations`, `Protocol Blade Change`, `Protocol Night Shutdown`, plus plain-English `"define maneuver ..."` authoring) with `< 50 ms` `"abort"` preemption.
- **Two-Tier Working Focus & Persistent Job Context (`v0.4.0`):** `10-minute` (`600 s`) anaphoric shop math (`"23 and 15/16"` -> `"take a sixteenth off that"` -> `"half of that"` -> `"plus 3/32"`) plus SQLite-persisted `active_job_context` batch cut lists (`"next cut"`, `"previous cut"`, `"what cut am I on"`, `"index next cut"`).
- **Episodic Timeline & `@nogc` Welford Drift Baselines (`v0.4.0`):** Edge-triggered transition ledger (`episodic_events`) with `±0.50"` spatial repeat-fault clustering, `@nogc` Welford thermal/jitter/`CYL.*.StrokeMs` cylinder drag watchers (`DRIFT_WARN`), and offline-safe NOAA GeoJSON + local LAN Tempest UDP `:50222` weather (`PROP:outdoor_temp_f`, `PROP:wind_mph`, `PROP:wind_gust_mph` at `20 Hz`).
- **Offline Piper Neural Voice + Acronym Phonetics + Proactive Push:** Persistent warm Piper ONNX worker (`alan` & `ryan`) with `formatForPiperSpeech` (`EtherCAT` -> `Ether-cat`, `CiA 402` -> `C-I-A four-oh-two`, `enp8s0` -> `port E-N-P eight S zero`) and live `/api/events` proactive browser/`:51998` audio callouts.

---

## FHS v1.2 Layout

| Path | Purpose |
| :--- | :--- |
| `/usr/lib/mech/mech-bob/bobd` | Symbolic Autonomous Executive & CVI daemon |
| `/usr/bin/mech-bob` | Operator, diagnostic & commissioning CLI |
| `/etc/mech/bob.conf` | Site configuration conffile (`MECH_VOICE_AUX_HOST`, ports, NIC) |
| `/etc/mech/packages.d/mech-bob.json` | Package manifest (`owned_tag_prefixes: ["BOB."]`) |
| `/usr/share/mech/cartridges/bob-base.sqlite` | Immutable starter cartridge + prosodic Phrase Vault |
| `/var/lib/mech/mech-bob/bob.db` | Mutable SQLite WAL cartridge (calibrations, learned verbs, macros) |
| `/lib/systemd/system/mech-bob.service` | Housekeeping-pinned (`CPUAffinity=0`, `Nice=5`) systemd unit |

---

## Build, Verify & Package

```bash
./scripts/build_deb.sh
./scripts/audit_sanitization.sh
```

## Operator CLI & HTTP API

```bash
mech-bob status
mech-bob auth-status
mech-bob unlock --command --ttl-min 60
mech-bob lock
mech-bob diagnose
mech-bob ask "move motor on eth 0 to 300000 pulses"
mech-bob ask "what is the CPU temperature"
mech-bob ask "give me a full sitrep"
mech-bob ask "explain AL 0x001E"
mech-bob ask "16 foot board, quarter inch trim, eighth inch kerf, 23 and 15/16 pieces"
mech-bob history
mech-bob baselines
mech-bob weather
mech-bob commission
mech-bob --selftest
```

HTTP endpoints on `:12002`:
- `GET  /` — Dual-Pane Dark Industrial Engineering Cockpit
- `GET  /api/status` — Daemon RSS, 3-Gear ASR, `:51998` Aux & GVL health
- `GET  /api/memory` — Tier-1 focus, active batch job, `@nogc` baselines, weather & recent episodic events
- `GET  /api/diagnose` — Livingstone2 root-cause + Host/NIC/EtherCAT/CiA 402 readout
- `GET  /api/gvl` — Live `/dev/shm/mech_gvl` tag directory (`?q=` & `?family=` filters)
- `POST /api/command` — Execute 3-Layer Symbolic CVI query/action (`{"text": "..."}`)
- `POST /api/alias` — Persist Layer 3 `CLARIFY_SYMBOL` alias or verb grounding
- `POST /api/calibrate` — 2-point empirical calibration
- `GET  /api/cartridges` — Infused `v2.0.0` registers, fault codes, wiring & checklists
- `GET  /api/tts.wav` — `48 kHz` mono WAV render (`?last=1` or `?text=...`)
