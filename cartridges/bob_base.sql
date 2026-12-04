-- ============================================================================
-- Mech-Bob v0.7.1 — Deep Infused Symbolic Knowledge Cartridge Schema & Data
-- Compiled at package build time into /usr/share/mech/cartridges/bob-base.sqlite
-- Stamped/migrated into /var/lib/mech/mech-bob/bob.db (SQLite WAL)
-- ============================================================================

PRAGMA journal_mode = WAL;
PRAGMA synchronous = NORMAL;
PRAGMA foreign_keys = ON;

CREATE TABLE IF NOT EXISTS cartridge_meta (
    key   TEXT PRIMARY KEY,
    value TEXT NOT NULL
);

INSERT OR REPLACE INTO cartridge_meta (key, value) VALUES
    ('schema_version', '3.4.1'),
    ('package_version', '0.7.4'),
    ('cartridge_id', 'bob-base'),
    ('architecture', 'portable-magistrate-executive-v3.4'),
    ('preferred_voice', 'alan'),
    ('weather_station', 'NONE');

-- ----------------------------------------------------------------------------
-- 1. Industrial Drive Profiles, SDO Register Maps, Faults, Wiring & Checklists
-- ----------------------------------------------------------------------------
CREATE TABLE IF NOT EXISTS drive_profiles (
    drive_id               TEXT PRIMARY KEY,
    vendor_name            TEXT NOT NULL,
    model_name             TEXT NOT NULL,
    fieldbus_protocol      TEXT NOT NULL,
    vendor_id_hex          TEXT NOT NULL,
    product_code_hex       TEXT NOT NULL,
    cia402_supported       INTEGER NOT NULL DEFAULT 1,
    peak_current_obj       TEXT NOT NULL,
    steps_per_rev_obj      TEXT NOT NULL,
    controlword_obj        TEXT NOT NULL,
    statusword_obj         TEXT NOT NULL,
    error_code_obj         TEXT NOT NULL,
    rxpdo_alignment_rule   TEXT NOT NULL,
    power_cycle_latch_rule TEXT NOT NULL,
    nic_tuning_rule        TEXT NOT NULL,
    commissioning_notes    TEXT NOT NULL
);

INSERT OR REPLACE INTO drive_profiles (
    drive_id, vendor_name, model_name, fieldbus_protocol,
    vendor_id_hex, product_code_hex, cia402_supported,
    peak_current_obj, steps_per_rev_obj, controlword_obj, statusword_obj, error_code_obj,
    rxpdo_alignment_rule, power_cycle_latch_rule, nic_tuning_rule, commissioning_notes
) VALUES
(
    'RTELLIGENT_ECR60',
    'RTelligent',
    'ECR60 Closed-Loop EtherCAT Stepper/Servo (24-48VDC)',
    'EtherCAT CoE (CiA 402)',
    '0x00000A79',
    '0x00002000',
    1,
    '0x2000:00 (UINT16 peak phase current in mA; 1500 mA safe bench, 3800 mA rated)',
    '0x2001:00 (UINT32 pulses/rev; default 10000 pulses/rev; 0 in ethercat.conf keeps drive EEPROM)',
    '0x6040:00 (UINT16 CiA 402 Controlword: 0x0006 Shutdown -> 0x0007 SwitchOn -> 0x000F EnableOp, 0x0080 FaultReset)',
    '0x6041:00 (UINT16 CiA 402 Statusword: 0x0040 SwitchOnDisabled, 0x0021 ReadyToSwitchOn, 0x0023 SwitchedOn, 0x0027 OpEnabled, bit3=0x0008 Fault, bit10=0x0400 TargetReached, bit12=0x1000 SetpointAck)',
    '0x603F:00 (UINT16 CoE Error Code)',
    'TI C2000 16-bit DSP architecture requires strict even-byte PDO alignment on RxPDO 0x1600 and TxPDO 0x1A00; never insert 0x0000:00 dummy bit-padding entries or odd-byte SM lengths (causes AL 0x001D / 0x001E).',
    'If any prior master wrote a 0x0000:00 dummy PDO entry into 0x1600/0x1A00, the ECR60 C2000 DSP latches AL 0x001E Invalid Input Configuration across warm resets; a full 24V DC power-cycle of the ECR60 is mandatory before Pre-Op -> Safe-Op -> Op succeeds.',
    'Dedicated Intel igb/i210/i211 NIC must disable Energy-Efficient Ethernet (ethtool --set-eee <iface> eee off) and flow-control pause frames (ethtool -A <iface> rx off tx off) to prevent 100BASE-TX LPI wake glitches and carrier_down_count increments.',
    'Verify 24-48V DC bus and closed-loop encoder seating before enabling motor current. Leave disarmed in Ready to Switch On (0x0021) when idle.'
),
(
    'BALDOR_MICROFLEX_E100',
    'ABB / Baldor',
    'MicroFlex e100 110/230VAC Rotary/Linear Servo Drive',
    'Ethernet Powerlink / EtherCAT / CANopen DS402 / Mint',
    '0x000000B7',
    '0x00000100',
    1,
    '0x6073:00 Max Current (per-thousand rated) / Mint DRIVEPEAKCURRENT (up to 300% RMS overload)',
    '0x608F:01 Encoder Increments (post-4x differential RS-422 quadrature counts/rev on X8)',
    '0x6040:00 DS402 Controlword (requires hardware Enable X3-IN0 +24V AND dual-channel STO closed)',
    '0x6041:00 DS402 Statusword (bit3 Fault, bit7 Warning, bit9 Remote active, bit10 Target reached)',
    '0x603F:00 Last DS402 Emergency / Trip Code',
    'Clear 0x1C12:00=0 and 0x1C13:00=0 in Pre-Operational state before remapping PDO sub-indices; align 16/32-bit objects cleanly.',
    'Encoder phasing, Hall commutation angle changes, or Mint NVRAM parameter commits require drive software reset or AC + 24VDC logic power-cycle.',
    'Ground braided motor and encoder shields 360-degrees at chassis clamp; route 110/230VAC UVW motor leads >= 100 mm away from X8 differential encoder cable.',
    '110-230VAC 1-ph/3-ph servo drive: verify X8 RS-422 A+/A-, B+/B-, Z+/Z- termination, +5V encoder sense leads, STO X4 jumper, RMS current limit, and following-error window (0x6065) before closing position loop.'
);

CREATE TABLE IF NOT EXISTS drive_registers (
    drive_id      TEXT NOT NULL,
    index_hex     TEXT NOT NULL,
    subindex_hex  TEXT NOT NULL,
    name          TEXT NOT NULL,
    data_type     TEXT NOT NULL,
    access        TEXT NOT NULL,
    units         TEXT NOT NULL,
    default_val   TEXT NOT NULL,
    notes         TEXT NOT NULL,
    PRIMARY KEY (drive_id, index_hex, subindex_hex),
    FOREIGN KEY (drive_id) REFERENCES drive_profiles(drive_id) ON DELETE CASCADE
);

INSERT OR REPLACE INTO drive_registers (
    drive_id, index_hex, subindex_hex, name, data_type, access, units, default_val, notes
) VALUES
    -- RTelligent ECR60 SDO & PDO Register Map
    ('RTELLIGENT_ECR60', '0x1600', '0x00', 'RxPDO 1 Mapping Count & Entries', 'UINT8/ARRAY', 'RW (Pre-Op)', 'entries', '8', 'Master->Drive cyclic RxPDO map. TI C2000 16-bit DSP requires even-byte total length and ZERO 0x0000:00 dummy padding entries; pair 8-bit 0x6060 cleanly or keep strict 16/32-bit object alignment.'),
    ('RTELLIGENT_ECR60', '0x1A00', '0x00', 'TxPDO 1 Mapping Count & Entries', 'UINT8/ARRAY', 'RW (Pre-Op)', 'entries', '6', 'Drive->Master cyclic TxPDO map (0x6041 Statusword, 0x603F ErrorCode, 0x6064 ActualPos, 0x606C ActualVel, 0x60FD DigitalInputs, 0x6061 ModeDisplay). Must never include 0x0000:00 dummy entries or C2000 DSP raises AL 0x001E.'),
    ('RTELLIGENT_ECR60', '0x1C12', '0x00', 'SyncManager 2 RxPDO Assignment',  'UINT8/UINT16','RW (Pre-Op)', 'index',   '0x1600', 'Write 0x1C12:00 = 0 first in Pre-Op, write 0x1C12:01 = 0x1600, then write 0x1C12:00 = 1 before Safe-Op transition.'),
    ('RTELLIGENT_ECR60', '0x1C13', '0x00', 'SyncManager 3 TxPDO Assignment',  'UINT8/UINT16','RW (Pre-Op)', 'index',   '0x1A00', 'Write 0x1C13:00 = 0 first in Pre-Op, write 0x1C13:01 = 0x1A00, then write 0x1C13:00 = 1 before Safe-Op transition.'),
    ('RTELLIGENT_ECR60', '0x2000', '0x00', 'Peak Phase Current',              'UINT16',      'RW',          'mA',      '3800',   'Sets closed-loop peak motor phase current in milliamps (1500 mA conservative unloaded bench test; 3800 mA rated NEMA24/60mm frame). Configured via MECH_ECAT_MOTOR_CURRENT_MA.'),
    ('RTELLIGENT_ECR60', '0x2001', '0x00', 'Pulses Per Revolution',           'UINT32',      'RW',          'pulses/rev','10000', 'Electronic gearing / microstep resolution per motor shaft revolution (typically 4000 or 10000 pulses/rev). 0 in ethercat.conf preserves drive EEPROM setting.'),
    ('RTELLIGENT_ECR60', '0x2002', '0x00', 'Standstill Current Percentage',   'UINT16',      'RW',          '%',       '50',     'Holding current percentage at zero velocity when closed-loop position error is zero; reduces motor heating.'),
    ('RTELLIGENT_ECR60', '0x2005', '0x00', 'Closed-Loop Control Enable',      'UINT16',      'RW',          'bool',    '1',      '1 = Closed-loop servo/stepper hybrid mode using rear optical/magnetic quadrature encoder; 0 = Open-loop stepper mode.'),
    ('RTELLIGENT_ECR60', '0x2007', '0x00', 'Following Error Fault Window',    'UINT32',      'RW',          'pulses',  '4000',   'Maximum allowable lag between commanded and encoder position before tripping CoE 0x8611 Following Error (1 full rev at 4000 ppr).'),
    ('RTELLIGENT_ECR60', '0x603F', '0x00', 'CiA 402 Error Code',              'UINT16',      'RO',          'hex',     '0x0000', 'Active drive hardware fault register (0x0000=None, 0x2220=Overcurrent, 0x3210=Overvoltage, 0x3220=Undervoltage, 0x7300=Encoder, 0x8611=Following Error).'),
    ('RTELLIGENT_ECR60', '0x6040', '0x00', 'CiA 402 Controlword',             'UINT16',      'RW',          'bitmask', '0x0000', 'State machine command: 0x0006 Shutdown -> 0x0007 Switch On -> 0x000F Enable Operation; 0x0002 Quick Stop; 0x0080 rising-edge Fault Reset; bit4 (0x0010) PP New Setpoint / HM Start; bit8 (0x0100) Halt.'),
    ('RTELLIGENT_ECR60', '0x6041', '0x00', 'CiA 402 Statusword',              'UINT16',      'RO',          'bitmask', '0x0040', 'Drive state feedback: (SW & 0x004F)==0x0040 Switch On Disabled; (SW & 0x006F)==0x0021 Ready to Switch On; 0x0023 Switched On; 0x0027 Operation Enabled; 0x0007 Quick Stop Active; bit3 (0x0008) Fault; bit10 (0x0400) Target Reached; bit12 (0x1000) Setpoint Ack.'),
    ('RTELLIGENT_ECR60', '0x6060', '0x00', 'Modes of Operation',              'INT8',        'RW',          'mode',    '8',      'Commanded CiA 402 control mode: 1 = Profile Position (PP), 3 = Profile Velocity (PV), 6 = Homing (HM), 8 = Cyclic Synchronous Position (CSP).'),
    ('RTELLIGENT_ECR60', '0x6061', '0x00', 'Modes of Operation Display',      'INT8',        'RO',          'mode',    '8',      'Active control mode confirmed by ECR60 DSP; verify 0x6061 matches 0x6060 before asserting bit4 start.'),
    ('RTELLIGENT_ECR60', '0x6064', '0x00', 'Position Actual Value',           'INT32',       'RO',          'pulses',  '0',      'Live signed 32-bit encoder position feedback in drive pulses (mirrored to MOTION.AXIS0.ActualPos).'),
    ('RTELLIGENT_ECR60', '0x607A', '0x00', 'Target Position',                 'INT32',       'RW',          'pulses',  '0',      'Signed 32-bit target position in pulses for Profile Position (Mode 1) and CSP (Mode 8).'),
    ('RTELLIGENT_ECR60', '0x6081', '0x00', 'Profile Velocity',                'UINT32',      'RW',          'pulses/s','10000',  'Slew velocity during Mode 1 Profile Position moves.'),
    ('RTELLIGENT_ECR60', '0x6083', '0x00', 'Profile Acceleration',            'UINT32',      'RW',          'pulses/s2','100000','Trapezoidal ramp acceleration in pulses/s^2 (0x6084 sets matching Profile Deceleration).'),
    -- Baldor MicroFlex e100 Register & Parameter Map
    ('BALDOR_MICROFLEX_E100', '0x1000', '0x00', 'Device Type (DS402 Servo)',      'UINT32', 'RO', 'hex',      '0x00020192', 'Identifies Baldor MicroFlex e100 DS402 AC servo drive (110-230VAC single/three-phase input, 1.5A-9A RMS ratings).'),
    ('BALDOR_MICROFLEX_E100', '0x2100', '0x00', 'AC Supply & Regen Configuration','UINT16', 'RW', 'VAC',      '230',        'Selects 110VAC or 230VAC bus thresholds and internal/external braking resistor thermal protection.'),
    ('BALDOR_MICROFLEX_E100', '0x2110', '0x00', 'Network Node ID & Protocol Mode','UINT16', 'RW', 'node_id',  '1',          'Rotary hex switches S1/S2 set EPL/EtherCAT/CANopen node address (1..239); 0x00 selects Mint standalone/Host mode.'),
    ('BALDOR_MICROFLEX_E100', '0x2120', '0x00', 'Current & Velocity Loop Gains',  'UINT32', 'RW', 'Mint Kp/Ki','autotuned', 'Mint KPROP, KINT, KVEL, KVELINT current/velocity PI loop gains; run Mint Workbench inertia autotune with load coupled safely.'),
    ('BALDOR_MICROFLEX_E100', '0x6040', '0x00', 'DS402 Controlword',              'UINT16', 'RW', 'bitmask',  '0x0000',     '0x0006->0x0007->0x000F arming sequence; hardware opto Enable input X3-IN0 (+24V) and Safe Torque Off X4 must be closed first.'),
    ('BALDOR_MICROFLEX_E100', '0x6041', '0x00', 'DS402 Statusword',               'UINT16', 'RO', 'bitmask',  '0x0040',     'Bit9=Remote network control granted, Bit3=Fault, Bit7=Warning, Bit10=Target Reached.'),
    ('BALDOR_MICROFLEX_E100', '0x6065', '0x00', 'Following Error Window',         'UINT32', 'RW', 'counts',   '2000',       'Maps to Mint FOLERRORFATAL; trips 0x8611 if actual quadrature position lags demand beyond window.'),
    ('BALDOR_MICROFLEX_E100', '0x6073', '0x00', 'Max Peak Current',               'UINT16', 'RW', '0.1% rated','2000',      'Maps to Mint DRIVEPEAKCURRENT (e.g. 2000 = 200.0% of motor continuous rated RMS current).'),
    ('BALDOR_MICROFLEX_E100', '0x608F', '0x01', 'Encoder Quadrature Increments',  'UINT32', 'RW', 'counts/rev','4096',      'Post-4x quadrature edge counts per motor rev (e.g. 1024-line incremental encoder = 4096 counts/rev; verify index Z pulse once per rev).'),
    ('BALDOR_MICROFLEX_E100', '0x6098', '0x00', 'Homing Method',                  'INT8',   'RW', 'method',   '33',         'DS402 Homing Method: 33/34 home on next encoder Z index pulse; 17/18 home on negative/positive limit switch release.');

CREATE TABLE IF NOT EXISTS drive_fault_codes (
    drive_id         TEXT NOT NULL,
    error_code_int   INTEGER NOT NULL,
    code_hex         TEXT NOT NULL,
    al_or_cia_domain TEXT NOT NULL,
    short_name       TEXT NOT NULL,
    severity         TEXT NOT NULL,
    physical_cause   TEXT NOT NULL,
    fix_steps        TEXT NOT NULL,
    requires_repower INTEGER NOT NULL DEFAULT 0,
    PRIMARY KEY (drive_id, al_or_cia_domain, error_code_int),
    FOREIGN KEY (drive_id) REFERENCES drive_profiles(drive_id) ON DELETE CASCADE
);

INSERT OR REPLACE INTO drive_fault_codes (
    drive_id, error_code_int, code_hex, al_or_cia_domain, short_name, severity, physical_cause, fix_steps, requires_repower
) VALUES
    ('RTELLIGENT_ECR60', 0,     '0x0000', 'CIA402_0x603F', 'NO_DRIVE_ERROR',              'INFO',  'Drive internal 0x603F error register is clear.', '1. If axis still shows faulted in Mech-Studio, inspect AxisSupervisor 0xFF01 comm-loss latch. 2. Verify BusUp==true and pulse FaultReset.', 0),
    ('RTELLIGENT_ECR60', 29,    '0x001D', 'ECAT_AL',       'INVALID_OUTPUT_CONFIGURATION','FAULT', 'EtherCAT SyncManager 2 (RxPDO 0x1600) byte size or alignment rejected by ECR60 TI C2000 16-bit DSP during Pre-Op -> Safe-Op.', '1. Remove any 0x0000:00 dummy PDO entries from 0x1600. 2. Ensure even-byte SM2 length. 3. Power-cycle 24VDC on the ECR60 and restart mech-ethercat.', 1),
    ('RTELLIGENT_ECR60', 30,    '0x001E', 'ECAT_AL',       'INVALID_INPUT_CONFIGURATION', 'FAULT', 'EtherCAT SyncManager 3 (TxPDO 0x1A00) rejected by ECR60 C2000 16-bit DSP, OR a previous 0x0000:00 dummy PDO entry latched invalid SM3 layout in DSP RAM across warm resets.', '1. Verify 0x1A00/0x1600 contain zero 0x0000:00 dummy gap entries and use even-byte word alignment. 2. Set 0x1C12:00=0 and 0x1C13:00=0 in Pre-Op before remapping. 3. Perform a full 24V DC power-cycle on the ECR60 (warm reset will NOT clear latched C2000 SM RAM), then start mech-ethercat.', 1),
    ('RTELLIGENT_ECR60', 27,    '0x001B', 'ECAT_AL',       'SYNC_MANAGER_WATCHDOG',       'FAULT', 'Operational PDO cyclic frames stopped arriving within SM watchdog timeout (cable unplug, EEE PHY sleep, or master pause).', '1. Check enp8s0 carrier and rx_crc_errors. 2. Confirm ethtool --set-eee enp8s0 eee off. 3. Re-enter Operational state and pulse FaultReset.', 0),
    ('RTELLIGENT_ECR60', 8736,  '0x2220', 'CIA402_0x603F', 'PHASE_OVERCURRENT',           'FAULT', 'Motor H-bridge/inverter phase current exceeded hardware overcurrent trip.', '1. Power down 24V and check A+/A-/B+/B- for phase-to-phase or ground shorts. 2. Verify 0x2000:00 mA limit matches motor rating. 3. Reduce ProfileAccel and pulse FaultReset.', 0),
    ('RTELLIGENT_ECR60', 12816, '0x3210', 'CIA402_0x603F', 'DC_BUS_OVERVOLTAGE',          'FAULT', 'Regenerative back-EMF during rapid deceleration pushed DC bus above ECR60 overvoltage threshold.', '1. Verify 24-48VDC PSU voltage. 2. Lower ProfileDecel (0x6084) or add external regen clamp. 3. Pulse FaultReset.', 0),
    ('RTELLIGENT_ECR60', 12832, '0x3220', 'CIA402_0x603F', 'DC_BUS_UNDERVOLTAGE',         'FAULT', '24-48VDC supply sagged below brownout threshold under load or E-Stop contactor opened.', '1. Measure DC voltage at ECR60 terminals during move. 2. Check E-Stop relay and PSU current rating.', 0),
    ('RTELLIGENT_ECR60', 16912, '0x4210', 'CIA402_0x603F', 'DRIVE_OVERTEMPERATURE',       'FAULT', 'ECR60 power stage heatsink exceeded thermal trip threshold.', '1. Disarm drive (Enable=false) to allow cooldown. 2. Lower standstill current 0x2002:00 and check cabinet airflow.', 0),
    ('RTELLIGENT_ECR60', 29440, '0x7300', 'CIA402_0x603F', 'ENCODER_OPEN_WIRE_FAULT',     'FAULT', 'Closed-loop differential encoder A/B channel broken wire, unplugged connector, or quadrature count loss.', '1. Turn off 24VDC power. 2. Reseat encoder connector and verify EA+/EA-/EB+/EB-/+5V/GND continuity. 3. Repower 24VDC and re-home axis.', 1),
    ('RTELLIGENT_ECR60', 34321, '0x8611', 'CIA402_0x603F', 'FOLLOWING_ERROR_STALL',       'FAULT', 'Closed-loop position error exceeded 0x2007:00 window due to mechanical jam, hard stop, or excessive accel.', '1. Inspect backstop carriage and leadscrew/belt for physical obstruction. 2. Verify soft limits and travel switches. 3. Pulse FaultReset and re-verify home.', 0),
    ('RTELLIGENT_ECR60', 65281, '0xFF01', 'STUDIO_SUPV',   'AXIS_FAULT_COMM_LOSS',        'FAULT', 'Mech-Studio AxisSupervisor latched a communication/WKC loss fault when EtherCAT WKC dropped or BusUp went false.', '1. Verify NIC carrier==1 and MOTION.ECAT.BusUp==true. 2. Check if 0x603F==0x0000. 3. Issue Clear Fault (pulses AXIS.BACKSTOP.FaultReset + MOTION.AXIS0.FaultReset).', 0),
    ('RTELLIGENT_ECR60', 65297, '0xFF11', 'STUDIO_SUPV',   'PP_SETPOINT_ACK_TIMEOUT',     'FAULT', 'CiA 402 Mode 1 Profile Position handshake did not receive Statusword bit12 Setpoint-Ack within timeout.', '1. Confirm drive is in Operation Enabled (0x0027) and ModeDisplay 0x6061==1. 2. Pulse FaultReset.', 0),
    ('RTELLIGENT_ECR60', 65298, '0xFF12', 'STUDIO_SUPV',   'HOMING_HANDSHAKE_ERROR',      'FAULT', 'CiA 402 Mode 6 Homing raised Statusword bit13 error or timed out before home switch capture.', '1. Verify home switch input (0x60FD) toggles cleanly. 2. Pulse FaultReset and retry homing.', 0),
    ('BALDOR_MICROFLEX_E100', 64,    '0x0040', 'CIA402_SW',     'STO_OR_HARDWARE_DISABLE',     'WARN',  'Drive stuck in Switch On Disabled (0x0040) because Safe Torque Off (X4) or hardware Drive Enable (X3-IN0 +24V) is open.', '1. Verify dual-channel +24V STO inputs on X4 are closed. 2. Assert +24V on X3-IN0 hardware Enable input before sending 0x6040=0x0006/0x000F.', 0),
    ('BALDOR_MICROFLEX_E100', 8976,  '0x2310', 'CIA402_0x603F', 'SERVO_I2T_OVERCURRENT',       'FAULT', 'Continuous or peak servo current exceeded motor/drive I2t thermal foldback limit.', '1. Check mechanical brake release (+24V) and axis binding. 2. Verify 0x6073 / DRIVEPEAKCURRENT and Hall phasing.', 0),
    ('BALDOR_MICROFLEX_E100', 12816, '0x3210', 'CIA402_0x603F', 'AC_DC_BUS_OVERVOLTAGE',       'FAULT', 'DC bus exceeded ~400VDC (230VAC mode) during regenerative braking.', '1. Verify external braking resistor wiring across R1/R2 and Mint regen wattage settings. 2. Lengthen decel ramp.', 0),
    ('BALDOR_MICROFLEX_E100', 12832, '0x3220', 'CIA402_0x603F', 'AC_MAINS_UNDERVOLTAGE',       'FAULT', 'AC mains dropped out while drive power stage was enabled.', '1. Check 110/230VAC mains contactor on X1; keep 24VDC logic backup powered to retain encoder position.', 0),
    ('BALDOR_MICROFLEX_E100', 29445, '0x7305', 'CIA402_0x603F', 'ENCODER_WIRE_BREAK_X8',       'FAULT', 'Differential RS-422 wire-break detector on X8 detected missing A+/A-, B+/B-, Z+/Z-, or Hall signals.', '1. Power down drive. 2. Check X8 15-pin high-density D-Sub twisted pairs, +5V sense wires, and 360-deg shield termination.', 1),
    ('BALDOR_MICROFLEX_E100', 34321, '0x8611', 'CIA402_0x603F', 'FOLLOWING_ERROR_TRIP',        'FAULT', 'Position error exceeded 0x6065 (FOLERRORFATAL) window.', '1. Verify encoder quadrature direction matches motor UVW rotation. 2. Retune velocity/position loop gains and clear fault.', 0);

CREATE TABLE IF NOT EXISTS drive_wiring (
    drive_id             TEXT NOT NULL,
    subsystem            TEXT NOT NULL,
    connector            TEXT NOT NULL,
    pinout_summary       TEXT NOT NULL,
    shield_and_dip_notes TEXT NOT NULL,
    PRIMARY KEY (drive_id, subsystem),
    FOREIGN KEY (drive_id) REFERENCES drive_profiles(drive_id) ON DELETE CASCADE
);

INSERT OR REPLACE INTO drive_wiring (
    drive_id, subsystem, connector, pinout_summary, shield_and_dip_notes
) VALUES
    ('RTELLIGENT_ECR60', 'POWER_AND_MOTOR', 'Green Phoenix 6-pin Power/Motor', 'VDC (+24V to +48VDC, 5A+ PSU), GND (0V DC return); Motor phases: A+, A-, B+, B- (2-phase closed-loop stepper/hybrid).', 'Never unplug motor A/B connector while 24-48VDC is energized. Twist phase pairs tightly and ground motor frame to chassis PE.'),
    ('RTELLIGENT_ECR60', 'ENCODER', '6-pin / DB15 Encoder Port', 'Differential 5V incremental quadrature: EA+, EA-, EB+, EB-, VCC (+5VDC), EGND (0V). Default 1000-line = 4000 quadrature counts/rev.', 'Use twisted-pair shielded encoder cable separated from motor A/B leads; broken wire immediately raises CoE 0x7300.'),
    ('RTELLIGENT_ECR60', 'ETHERCAT_AND_DIP', 'Dual RJ45 (ECAT IN / ECAT OUT) + Rotary/DIP', 'Connect controller NIC (enp8s0) strictly to ECAT IN (top port); ECAT OUT chains to next slave. DIP switches set station alias if required (default 0 = auto-position).', 'Use shielded CAT6 patch cords. Disable EEE and pause frames on host NIC (ethtool --set-eee enp8s0 eee off).'),
    ('RTELLIGENT_ECR60', 'DIGITAL_IO', 'Control I/O Header', 'Opto-isolated 24V inputs IN1..IN6 (mapped to 0x60FD: Home, PosLimit, NegLimit, Probe) and opto outputs OUT1 (Brake), OUT2 (Alarm).', 'Wire limit switches NC (fail-safe open on wire break) when supported by cell safety wiring.'),
    ('BALDOR_MICROFLEX_E100', 'ENCODER', 'X8 — 15-Pin High-Density D-Sub (Universal Feedback)', 'Twisted pairs: Ch A (A+ Pin 1 / A- Pin 2), Ch B (B+ Pin 3 / B- Pin 4), Index Z (Z+ Pin 5 / Z- Pin 6), Hall U/V/W (Pins 7..9 & complements), +5VDC Supply & Sense (+5V Pin 13, 0V Pin 14). Internal 120-ohm RS-422 differential termination built in.', 'CRITICAL: Clamp cable braid 360-degrees inside metallic X8 D-Sub hood (never pigtail shield!). Connect +5V sense wires on cables > 5m to prevent 0x7305 encoder undervoltage/wire-break trips. Verify positive shaft rotation increments 0x6064 positively and triggers 1 clean Z index pulse per rev.'),
    ('BALDOR_MICROFLEX_E100', 'POWER_AND_REGEN', 'X1 Mains / 24VDC Logic + X2 Motor UVW', 'X1: L1, L2, (L3) 110-230VAC 50/60Hz + separate +24VDC / 0V Control Logic supply; R1/R2 External Braking Resistor; X2: U, V, W, PE to servo motor.', 'Keep +24VDC control logic powered independently of AC mains E-Stop contactor so X8 encoder tracking and EtherCAT/EPL comms stay alive when AC power stage is dropped.'),
    ('BALDOR_MICROFLEX_E100', 'STO_AND_ENABLE', 'X4 Safe Torque Off + X3 Digital I/O', 'X4: Dual-channel SIL3 Safe Torque Off (STO1+, STO1-, STO2+, STO2- must receive +24V to enable IGBT gate drive). X3-IN0: Hardware Drive Enable (+24V required alongside 0x6040=0x000F).', 'If Statusword stays locked at 0x0040 (Switch On Disabled), check X4 STO +24V dual channels and X3-IN0 Enable LED first.'),
    ('BALDOR_MICROFLEX_E100', 'FIELDBUS_NODE_SETUP', 'X10/X11 Dual RJ45 + S1/S2 Rotary Hex Switches', 'X10/X11 real-time Ethernet (Powerlink / EtherCAT) + CANopen RJ45/DB9. Front rotary switches S1 (x16) and S2 (x1) set Node ID (0x01..0xEF).', 'Power-cycle 24VDC logic after changing S1/S2 rotary switches so boot firmware latches the new Node ID.');

CREATE TABLE IF NOT EXISTS commissioning_checklists (
    drive_id          TEXT NOT NULL,
    step_num          INTEGER NOT NULL,
    phase             TEXT NOT NULL,
    instruction       TEXT NOT NULL,
    verify_tag_or_cmd TEXT NOT NULL,
    PRIMARY KEY (drive_id, step_num),
    FOREIGN KEY (drive_id) REFERENCES drive_profiles(drive_id) ON DELETE CASCADE
);

INSERT OR REPLACE INTO commissioning_checklists (
    drive_id, step_num, phase, instruction, verify_tag_or_cmd
) VALUES
    ('RTELLIGENT_ECR60', 1, 'PHYSICAL_WIRING',  'With 24-48VDC OFF, verify motor A+/A-/B+/B-, encoder 6-pin/DB15 seating, and shielded CAT6 from host NIC (enp8s0) into ECR60 ECAT IN.', 'cat /sys/class/net/enp8s0/carrier == 1'),
    ('RTELLIGENT_ECR60', 2, 'NIC_RT_TUNING',    'Disable Energy-Efficient Ethernet (EEE) and Ethernet pause frames on dedicated EtherCAT NIC so PHY never enters LPI sleep.', 'ethtool --set-eee enp8s0 eee off && ethtool -A enp8s0 rx off tx off'),
    ('RTELLIGENT_ECR60', 3, 'CLEAN_POWER_BOOT', 'Apply 24-48VDC to ECR60. If any prior master ever wrote a 0x0000:00 dummy PDO map (AL 0x001E), cycle 24VDC completely to clear C2000 DSP RAM.', 'sudo mech-ethercat --scan'),
    ('RTELLIGENT_ECR60', 4, 'CURRENT_AND_PPR',  'Verify MECH_ECAT_MOTOR_CURRENT_MA (0x2000:00, 1500 mA bench / 3800 mA rated) and MECH_ECAT_STEPS_PER_REV (0x2001:00) in /etc/mech/ethercat.conf.', 'MOTION.ECAT.BusUp == true && MOTION.ECAT.WkcActual == 3'),
    ('RTELLIGENT_ECR60', 5, 'SAFE_IDLE_CHECK',  'Confirm drive enters Operational PDO exchange disarmed in CiA 402 Ready to Switch On (0x0021) or Switch On Disabled (0x0040) with 0x603F == 0x0000.', 'MOTION.AXIS0.Statusword & 0x0008 == 0 && MOTION.AXIS0.ErrorCode == 0'),
    ('RTELLIGENT_ECR60', 6, 'LOW_SPEED_JOG',    'With carriage centered clear of hard stops, enable axis and command a bounded 1/8-inch jog bump verifying encoder ActualPos tracks positively.', 'mech-bob ask "bump backstop forward an eighth"'),
    ('RTELLIGENT_ECR60', 7, 'TAPE_CALIBRATION', 'Measure two physical stop positions with a shop rule and run 2-point empirical calibration to persist exact rational pulses_per_inch in bob.db.', 'POST /api/calibrate (confirm=true)'),

    ('BALDOR_MICROFLEX_E100', 1, 'LOGIC_AND_STO',    'Power +24VDC control logic (AC mains OFF) and verify dual-channel STO on X4 plus +24V Hardware Enable on X3-IN0.', 'Statusword != 0x0040 once enabled'),
    ('BALDOR_MICROFLEX_E100', 2, 'ENCODER_X8_CHECK', 'Rotate motor shaft by hand and verify X8 RS-422 quadrature A/B counts increment smoothly with 1 Z index pulse per rev and zero 0x7305 wire-break trips.', '0x6064 ActualPos & 0x603F == 0x0000'),
    ('BALDOR_MICROFLEX_E100', 3, 'NODE_ID_SWITCHES', 'Set front rotary switches S1/S2 to desired Node ID (e.g. 0x01) and verify 110/230VAC supply rating (0x2100) + braking resistor setup.', 'S1=0, S2=1 -> Node 1'),
    ('BALDOR_MICROFLEX_E100', 4, 'CURRENT_LIMITS',   'Configure motor continuous RMS current and 0x6073 Peak Current (DRIVEPEAKCURRENT) plus 0x6065 Following Error Window (FOLERRORFATAL).', '0x6073 <= 2000 (200%) for initial test'),
    ('BALDOR_MICROFLEX_E100', 5, 'AUTOTUNE_PHASING', 'Energize 110/230VAC with shaft uncoupled, run Hall/commutation phasing and current/velocity loop autotune, then couple mechanical axis.', '0x6041 == 0x0027 OpEnabled');

-- ----------------------------------------------------------------------------
-- 2. User-Learned Concept Aliases (Layer 2 / Layer 3 Ontology Persistence)
-- ----------------------------------------------------------------------------
CREATE TABLE IF NOT EXISTS concept_aliases (
    alias_term    TEXT PRIMARY KEY,
    concept_id    TEXT NOT NULL,
    metaphone_pri TEXT NOT NULL,
    metaphone_sec TEXT NOT NULL,
    created_utc   TEXT NOT NULL DEFAULT (datetime('now'))
);

INSERT OR REPLACE INTO concept_aliases (alias_term, concept_id, metaphone_pri, metaphone_sec, created_utc) VALUES
    ('sitrep',        'System.Sitrep',               'STRP',  'STRP',  'factory-seed'),
    ('thermals',      'Host.Thermal.CpuTemp',        '0RMLS', 'TRMLS', 'factory-seed'),
    ('al 0x001e',     'Knowledge.Drive.FaultCode',   'AL',    'AL',    'factory-seed'),
    ('wkc',           'Fieldbus.EtherCAT.State',     'K',     'K',     'factory-seed'),
    ('c2000',         'Knowledge.Drive.Register',    'K',     'K',     'factory-seed'),
    ('dip switch',    'Knowledge.Drive.Wiring',      'TPSX',  'TPSX',  'factory-seed'),
    ('sto wiring',    'Knowledge.Drive.Wiring',      'STWRNK','STWRNK','factory-seed'),
    ('mint parameter','Knowledge.Drive.Register',    'MNTPRM','MNTPRM','factory-seed'),
    ('history',       'Timeline.History',            'HSTR',  'HSTR',  'factory-seed'),
    ('baselines',     'System.Baselines',            'PSLNS', 'PSLNS', 'factory-seed'),
    ('weather',       'Environment.Weather',         '0R',    'TR',    'factory-seed');

-- ----------------------------------------------------------------------------
-- 3. Livingstone2-Style Acyclic Causal Root-Cause Rules
-- ----------------------------------------------------------------------------
CREATE TABLE IF NOT EXISTS causal_fault_rules (
    rule_id                      TEXT PRIMARY KEY,
    priority                     INTEGER NOT NULL,
    severity                     TEXT NOT NULL,
    symptom_expr                 TEXT NOT NULL,
    root_cause_code              TEXT NOT NULL,
    upstream_check               TEXT NOT NULL,
    suppressed_downstream_alarms TEXT NOT NULL,
    plain_english_diagnosis      TEXT NOT NULL,
    remediation_cmd              TEXT NOT NULL
);

INSERT OR REPLACE INTO causal_fault_rules (
    rule_id, priority, severity, symptom_expr, root_cause_code,
    upstream_check, suppressed_downstream_alarms, plain_english_diagnosis, remediation_cmd
) VALUES
(
    'R01_ESTOP_OPEN', 10, 'FAULT', 'axis.estop == 1', 'ESTOP_CIRCUIT_OPEN', 'AXIS.BACKSTOP.EStop',
    'CIA402_SWITCH_ON_DISABLED,AXIS_DISABLED,MOTION_AXIS_FAULT',
    'Emergency Stop safety loop is open (AXIS.BACKSTOP.EStop is TRUE). Drive power stage is inhibited by hardware.',
    'Release twist-lock E-Stop mushroom button and verify 24V safety relay before clearing faults.'
),
(
    'R02_NIC_PHYSICAL_LINK_DOWN', 20, 'FAULT', 'nic.carrier == 0', 'NIC_CARRIER_DOWN', '/sys/class/net/<ecat_iface>/carrier == 0',
    'ECAT_MASTER_OFFLINE,WKC_LOSS_ACTIVE,AXIS_FAULT_COMM_LOSS_0xFF01,MOTION_AXIS_FAULT,CIA402_SWITCH_ON_DISABLED',
    'Physical Ethernet carrier is DOWN on the EtherCAT port. Either the CAT6 cable to the ECR60 IN port is unplugged or 24V DC drive power is off.',
    'Check 24V DC supply on the RTelligent ECR60 and seat the CAT6 patch cable into the drive IN port.'
),
(
    'R03_LATCHED_COMM_FAULT_0xFF01', 30, 'FAULT', 'nic.carrier == 1 && ecat.bus_up == 1 && axis.fault_code == 65281 && drive.error_code == 0',
    'NIC_HIST_CARRIER_DROP_0xFF01', '/sys/class/net/<ecat_iface>/carrier_down_count > 0 || rx_crc_errors > 0 -> WKC drop -> AxisSupervisor 0xFF01',
    'MOTION_AXIS_FAULT,AXIS_DISABLED,CIA402_SWITCH_ON_DISABLED',
    'Physical link and EtherCAT BusUp have recovered and ECR60 error 0x603F is 0, but a prior link/CRC glitch dropped WKC and latched AxisSupervisor fault 0xFF01 (65281 Comm Loss). Ready to clear backstop fault.',
    'clear_fault'
),
(
    'R04_ACTIVE_WKC_MISMATCH', 35, 'FAULT', 'nic.carrier == 1 && ecat.bus_up == 1 && ecat.wkc_expected > 0 && ecat.wkc_actual < ecat.wkc_expected',
    'ECAT_WKC_DEGRADED', 'MOTION.ECAT.WkcActual < MOTION.ECAT.WkcExpected + /sys rx_crc_errors',
    'AXIS_FAULT_COMM_LOSS_0xFF01,MOTION_AXIS_FAULT',
    'EtherCAT Working Counter is degraded below expected slave count, indicating active frame loss or a slave dropping out of Operational state.',
    'Verify ethtool EEE/pause off on EtherCAT NIC and inspect CAT6 shielding; if ECR60 latched AL 0x001E from an old 0x0000:00 PDO map, cycle 24V drive power.'
),
(
    'R05_ECAT_MASTER_OFFLINE', 40, 'WARN', 'nic.carrier == 1 && ecat.bus_up == 0', 'ECAT_BUS_NOT_OP',
    '/sys/class/net/<ecat_iface>/carrier == 1 && MOTION.ECAT.BusUp == false',
    'MOTION_AXIS_FAULT,CIA402_SWITCH_ON_DISABLED,AXIS_DISABLED',
    'Physical 100BASE-TX carrier is UP on the EtherCAT NIC, but MOTION.ECAT.BusUp is FALSE (cyclic OP master inactive or slave in Pre-Op/Safe-Op). If ECR60 previously latched AL 0x001E from a 0x0000:00 dummy PDO map on its C2000 DSP, cycle 24V power before starting mech-ethercat.',
    'Verify ECR60 24V power state and mech-ethercat.service status; leave motor disarmed until cyclic OP is green.'
),
(
    'R06_DRIVE_INTERNAL_FAULT_0x603F', 50, 'FAULT', 'ecat.bus_up == 1 && (drive.error_code != 0 || drive.cia402_fault_bit == 1)',
    'DRIVE_CIA402_FAULT', 'MOTION.AXIS0.ErrorCode (0x603F) & Statusword bit 3 (0x0008)', 'AXIS_DISABLED',
    'ECR60 drive hardware reported an active CiA 402 fault in Statusword (0x0008) / CoE 0x603F.',
    'clear_fault'
),
(
    'R07_HARDWARE_LIMIT_ACTIVE', 60, 'WARN', 'axis.lim_pos == 1 || axis.lim_neg == 1', 'TRAVEL_LIMIT_SWITCH_ACTIVE',
    'AXIS.BACKSTOP.LimPos / LimNeg', 'AXIS_MOTION_BLOCKED',
    'Hardware overtravel limit switch is asserted on the axis carriage; motion toward the tripped limit is interlocked.',
    'Jog away from the active travel limit switch slowly after verifying carriage clearance.'
),
(
    'R08_STUDIO_LEASE_EXPIRED', 70, 'FAULT', 'studio.heartbeat_stale == 1', 'STUDIO_BACKPLANE_STALE',
    '/dev/shm/mech_gvl engine_heartbeat_ns age > 1500 ms', 'ECAT_BUS_NOT_OP,AXIS_DISABLED',
    'Mech-Studio /dev/shm/mech_gvl cyclic heartbeat has stopped advancing; dead-man lease is stale and all physical commands are locked out.',
    'Inspect systemctl status mech-studio.service before issuing any motion commands.'
),
(
    'R09_CPU_THERMAL_THROTTLE', 80, 'WARN', 'sys.cpu_temp_mc >= 80000 || sys.thermal_throttle_count > 0',
    'SOC_THERMAL_ELEVATED', '/sys/class/thermal/thermal_zone*/temp >= 80000 mC', 'RT_JITTER_ELEVATED',
    'Atom SoC package temperature exceeds 80 C or thermal throttling events were recorded, risking 1 kHz EtherCAT cycle jitter.',
    'Check enclosure heatsink airflow and ambient shop cabinet temperature.'
),
(
    'R10_CIA402_SWITCH_ON_DISABLED', 90, 'INFO', 'ecat.bus_up == 1 && drive.cia402_switch_on_disabled == 1',
    'CIA402_SWITCH_ON_DISABLED', 'MOTION.AXIS0.Statusword & 0x004F == 0x0040', 'AXIS_DISABLED',
    'EtherCAT BusUp is healthy and drive is sitting safely in CiA 402 Switch On Disabled (0x0040) with motor torque off.',
    'enable_axis'
),
(
    'R11_AXIS_UNHOMED_NOTICE', 100, 'INFO', 'ecat.bus_up == 1 && axis.is_homed == 0 && axis.fault_code == 0 && drive.error_code == 0',
    'AXIS_UNHOMED_SAFE', 'AXIS.BACKSTOP.IsHomed == false', '',
    'EtherCAT bus and drive are healthy (disarmed/ready), and axis reference home has not been established yet; absolute moves require homing first.',
    'home_axis'
),
(
    'R12_NOMINAL_READY', 200, 'OK', '1 == 1', 'NOMINAL', 'All /sys + /dev/shm/mech_gvl checks nominal', '',
    'All monitored NIC, thermal, backplane, and drive registers are nominal.',
    'none'
);

-- ----------------------------------------------------------------------------
-- 4. PLEXIL-Style Guarded Plan Definitions (14 Core Atoms)
-- ----------------------------------------------------------------------------
CREATE TABLE IF NOT EXISTS guarded_plan_defs (
    atom_name            TEXT PRIMARY KEY,
    category             TEXT NOT NULL,
    requires_confirm     INTEGER NOT NULL DEFAULT 0,
    confirm_window_ms    INTEGER NOT NULL DEFAULT 5000,
    precondition_expr    TEXT NOT NULL,
    invariant_expr       TEXT NOT NULL,
    http_action_template TEXT NOT NULL,
    postcondition_expr   TEXT NOT NULL,
    timeout_ms           INTEGER NOT NULL DEFAULT 3000,
    description          TEXT NOT NULL
);

INSERT OR REPLACE INTO guarded_plan_defs (
    atom_name, category, requires_confirm, confirm_window_ms,
    precondition_expr, invariant_expr, http_action_template, postcondition_expr, timeout_ms, description
) VALUES
    ('halt',          'SAFETY',      0, 0,    'studio.online == 1', '1 == 1', '{"endpoint":"/api/gvl/set","pulse_ms":250,"values":{"MOTION.AXIS0.QuickStop":true,"AXIS.BACKSTOP.JogFwd":false,"AXIS.BACKSTOP.JogRev":false,"MOTION.AXIS0.JogFwd":false,"MOTION.AXIS0.JogRev":false,"AXIS.BACKSTOP.MoveAbs":false,"MOTION.AXIS0.MoveAbs":false}}', 'axis.vel_zero == 1', 500, 'Immediate zero-confirmation emergency motion halt & jog cancel'),
    ('calc',          'SYMBOLIC',    0, 0,    '1 == 1', '1 == 1', '{"endpoint":"local_symbolic"}', '1 == 1', 50, 'Pure @nogc ShopRational fraction/thou/triangle arithmetic'),
    ('batch_cut',     'SYMBOLIC',    0, 0,    '1 == 1', '1 == 1', '{"endpoint":"local_batch_planner"}', '1 == 1', 50, 'Linear stock, end-trim & blade-kerf cut yield planner'),
    ('query',         'TELEMETRY',   0, 0,    '1 == 1', '1 == 1', '{"endpoint":"local_shm_read"}', '1 == 1', 100, 'Read-only live position/status readout in target unit mode'),
    ('diagnose',      'DIAGNOSTIC',  0, 0,    '1 == 1', '1 == 1', '{"endpoint":"local_causal_graph"}', '1 == 1', 100, 'Livingstone2 root-cause walk across /sys + /dev/shm/mech_gvl'),
    ('clear_fault',   'RECOVERY',    1, 5000, 'studio.online == 1 && nic.carrier == 1 && axis.estop == 0', 'nic.carrier == 1 && axis.estop == 0', '{"endpoint":"/api/gvl/set","pulse_ms":250,"values":{"AXIS.BACKSTOP.FaultReset":true,"MOTION.AXIS0.FaultReset":true}}', 'axis.fault_code == 0 && drive.cia402_fault_bit == 0', 2000, 'Pulse AXIS.BACKSTOP.FaultReset and MOTION.AXIS0.FaultReset after operator confirm'),
    ('enable_axis',   'ACTUATION',   1, 5000, 'studio.online == 1 && ecat.bus_up == 1 && axis.estop == 0 && axis.fault_code == 0 && drive.cia402_fault_bit == 0', 'ecat.bus_up == 1 && axis.estop == 0', '{"endpoint":"/api/gvl/set","values":{"AXIS.BACKSTOP.Enable":true,"MOTION.AXIS0.Enable":true}}', 'axis.is_enabled == 1', 2500, 'Arm CiA 402 Operation Enabled (0x0027) after 5s Say-Go confirm'),
    ('disable_axis',  'SAFETY',      0, 0,    'studio.online == 1', '1 == 1', '{"endpoint":"/api/gvl/set","values":{"AXIS.BACKSTOP.Enable":false,"MOTION.AXIS0.Enable":false,"AXIS.BACKSTOP.JogFwd":false,"AXIS.BACKSTOP.JogRev":false}}', 'axis.is_enabled == 0', 1000, 'Immediate disarm to CiA 402 Ready to Switch On / Switch On Disabled'),
    ('home_axis',     'ACTUATION',   1, 5000, 'studio.online == 1 && ecat.bus_up == 1 && axis.estop == 0 && axis.fault_code == 0 && drive.cia402_fault_bit == 0', 'ecat.bus_up == 1 && axis.estop == 0', '{"endpoint":"/api/gvl/set","pulse_ms":300,"values":{"MOTION.AXIS0.Mode":6,"MOTION.AXIS0.Home":true}}', 'axis.is_homed == 1', 30000, 'Execute CiA 402 Mode 6 Homing cycle after 5s Say-Go confirm'),
    ('move_abs',      'ACTUATION',   1, 5000, 'studio.online == 1 && ecat.bus_up == 1 && axis.estop == 0 && axis.fault_code == 0 && axis.is_enabled == 1 && axis.is_homed == 1 && plan.within_soft_limits == 1', 'ecat.bus_up == 1 && axis.estop == 0 && axis.fault_code == 0', '{"endpoint":"/api/gvl/set","pulse_ms":250,"values":{"AXIS.BACKSTOP.TargetPos":"$TARGET_INCHES","MOTION.AXIS0.TargetPos":"$TARGET_PULSES","MOTION.AXIS0.Mode":1,"AXIS.BACKSTOP.MoveAbs":true,"MOTION.AXIS0.MoveAbs":true}}', 'axis.at_target == 1', 15000, 'Guarded absolute positioning to exact ShopRational setpoint after 5s Say-Go confirm'),
    ('move_rel',      'ACTUATION',   1, 5000, 'studio.online == 1 && ecat.bus_up == 1 && axis.estop == 0 && axis.fault_code == 0 && axis.is_enabled == 1 && plan.within_soft_limits == 1', 'ecat.bus_up == 1 && axis.estop == 0 && axis.fault_code == 0', '{"endpoint":"/api/gvl/set","pulse_ms":250,"values":{"AXIS.BACKSTOP.TargetPos":"$TARGET_INCHES","MOTION.AXIS0.TargetPos":"$TARGET_PULSES","MOTION.AXIS0.Mode":1,"AXIS.BACKSTOP.MoveAbs":true,"MOTION.AXIS0.MoveAbs":true}}', 'axis.at_target == 1', 10000, 'Guarded relative index move from current ActualPos after 5s Say-Go confirm'),
    ('jog_bump',      'ACTUATION',   0, 5000, 'studio.online == 1 && ecat.bus_up == 1 && axis.estop == 0 && axis.fault_code == 0 && axis.is_enabled == 1 && plan.within_soft_limits == 1', 'ecat.bus_up == 1 && axis.estop == 0', '{"endpoint":"/api/gvl/set","pulse_ms":200,"values":{"AXIS.BACKSTOP.NudgeDelta":"$DELTA_INCHES","MOTION.AXIS0.TargetPos":"$TARGET_PULSES","MOTION.AXIS0.Mode":1,"MOTION.AXIS0.MoveAbs":true}}', 'axis.at_target == 1', 5000, 'Micro-nudge bump (hands-free when <= max_handsfree_jog_thou, else 5s Say-Go confirm)'),
    ('calibrate_2pt', 'CALIBRATION', 1, 5000, 'plan.cal_points_distinct == 1', '1 == 1', '{"endpoint":"local_sqlite_calibration"}', 'target.ppi_valid == 1', 1000, 'Persist 2-point empirical rational pulses_per_inch & zero offset into bob.db after Say-Go confirm'),
    ('run_macro',     'AUTOMATION',  1, 5000, 'macro.exists == 1 && studio.online == 1', 'axis.estop == 0', '{"endpoint":"local_macro_runner"}', 'macro.completed == 1', 30000, 'Execute operator-taught multi-step guarded macro after Say-Go confirm'),
    ('extend_cyl',    'ACTUATION',   0, 0,    'studio.online == 1 && axis.estop == 0', 'axis.estop == 0', '{"endpoint":"/api/gvl/set","values":{"CYL.$TARGET.Extend":true,"CYL.$TARGET.Retract":false}}', '1 == 1', 3000, 'Extend / close pneumatic workholding clamp cylinder'),
    ('retract_cyl',   'ACTUATION',   0, 0,    'studio.online == 1', '1 == 1', '{"endpoint":"/api/gvl/set","values":{"CYL.$TARGET.Extend":false,"CYL.$TARGET.Retract":true}}', '1 == 1', 3000, 'Retract / open pneumatic workholding clamp cylinder');

-- ----------------------------------------------------------------------------
-- 5. Shop Lexicon Targets, Verbs, Slot Templates, Macros & Unmatched Grounding
-- ----------------------------------------------------------------------------
CREATE TABLE IF NOT EXISTS lexicon_targets (
    target_id              TEXT PRIMARY KEY,
    canonical_name         TEXT NOT NULL,
    spoken_alias           TEXT NOT NULL,
    metaphone_pri          TEXT NOT NULL,
    metaphone_sec          TEXT NOT NULL,
    studio_axis_prefix     TEXT NOT NULL,
    motion_axis_prefix     TEXT NOT NULL,
    drive_id               TEXT NOT NULL,
    unit_mode              TEXT NOT NULL CHECK (unit_mode IN ('FRACTION_64', 'DECIMAL_THOU', 'PULSES')),
    ppi_num                INTEGER NOT NULL,
    ppi_den                INTEGER NOT NULL,
    zero_offset_pulses     INTEGER NOT NULL DEFAULT 0,
    soft_min_num           INTEGER NOT NULL,
    soft_min_den           INTEGER NOT NULL,
    soft_max_num           INTEGER NOT NULL,
    soft_max_den           INTEGER NOT NULL,
    max_handsfree_jog_thou INTEGER NOT NULL DEFAULT 125,
    calibrated_at_utc      TEXT NOT NULL DEFAULT 'factory-seed'
);

INSERT OR REPLACE INTO lexicon_targets (
    target_id, canonical_name, spoken_alias, metaphone_pri, metaphone_sec,
    studio_axis_prefix, motion_axis_prefix, drive_id, unit_mode,
    ppi_num, ppi_den, zero_offset_pulses,
    soft_min_num, soft_min_den, soft_max_num, soft_max_den, max_handsfree_jog_thou
) VALUES
    ('BACKSTOP',    'BACKSTOP', 'backstop',   'PKSTP', 'PKSTP', 'AXIS.BACKSTOP', 'MOTION.AXIS0', 'RTELLIGENT_ECR60', 'FRACTION_64',  10000, 1, 0, 0, 1, 144, 1, 125),
    ('FENCE',       'BACKSTOP', 'fence',      'FNS',   'FNS',   'AXIS.BACKSTOP', 'MOTION.AXIS0', 'RTELLIGENT_ECR60', 'FRACTION_64',  10000, 1, 0, 0, 1, 144, 1, 125),
    ('GAUGE',       'BACKSTOP', 'gauge',      'KJ',    'KK',    'AXIS.BACKSTOP', 'MOTION.AXIS0', 'RTELLIGENT_ECR60', 'FRACTION_64',  10000, 1, 0, 0, 1, 144, 1, 125),
    ('AXIS_ZERO',   'BACKSTOP', 'axis zero',  'AKSSSR','AKSSSR','AXIS.BACKSTOP', 'MOTION.AXIS0', 'RTELLIGENT_ECR60', 'DECIMAL_THOU', 10000, 1, 0, 0, 1, 144, 1, 125),
    ('CLAMP',       'CLAMP',       'clamp',       'KLMP',   'KLMP',   'CYL.CLAMP',       'MOTION.AXIS1', 'RTELLIGENT_ECR60', 'DECIMAL_THOU', 5000,  1, 0, 0, 1, 12,  1, 63),
    ('VISE',        'CLAMP',       'vise',        'FS',     'FS',     'CYL.CLAMP',       'MOTION.AXIS1', 'RTELLIGENT_ECR60', 'DECIMAL_THOU', 5000,  1, 0, 0, 1, 12,  1, 63),
    ('MITER_CLAMP', 'MITER_CLAMP', 'miter clamp', 'MTRKLP', 'MTRKLP', 'CYL.MITER_CLAMP', 'MOTION.AXIS3', 'RTELLIGENT_ECR60', 'DECIMAL_THOU', 5000,  1, 0, 0, 1, 12,  1, 63),
    ('SAW',         'SAW',         'saw',         'S',      'S',      'GENERAL.SAW',     'MOTION.AXIS2', 'BALDOR_MICROFLEX_E100', 'DECIMAL_THOU', 20000, 1, 0, 0, 1, 24, 1, 50),
    ('BLADE',       'SAW',         'blade',       'PLT',    'PLT',    'GENERAL.SAW',     'MOTION.AXIS2', 'BALDOR_MICROFLEX_E100', 'DECIMAL_THOU', 20000, 1, 0, 0, 1, 24, 1, 50);

CREATE TABLE IF NOT EXISTS lexicon_verbs (
    phrase         TEXT PRIMARY KEY,
    atom_name      TEXT NOT NULL,
    direction_sign INTEGER NOT NULL DEFAULT 0,
    metaphone_pri  TEXT NOT NULL,
    metaphone_sec  TEXT NOT NULL,
    learned_user   INTEGER NOT NULL DEFAULT 0,
    created_utc    TEXT NOT NULL DEFAULT 'factory-seed',
    FOREIGN KEY (atom_name) REFERENCES guarded_plan_defs(atom_name)
);

INSERT OR REPLACE INTO lexicon_verbs (phrase, atom_name, direction_sign, metaphone_pri, metaphone_sec, learned_user) VALUES
    ('stop',           'halt',          0,  'STP',    'STP',    0),
    ('halt',           'halt',          0,  'HLT',    'HLT',    0),
    ('abort',          'halt',          0,  'APRT',   'APRT',   0),
    ('freeze',         'halt',          0,  'FRS',    'FRS',    0),
    ('e stop',         'halt',          0,  'ASTP',   'ASTP',   0),
    ('what is',        'calc',          0,  'HTS',    'HTS',    0),
    ('calculate',      'calc',          0,  'KLKLT',  'KLKLT',  0),
    ('compute',        'calc',          0,  'KMPT',   'KMPT',   0),
    ('batch',          'batch_cut',     0,  'PX',     'PX',     0),
    ('cut list',       'batch_cut',     0,  'KTLST',  'KTLST',  0),
    ('stock',          'batch_cut',     0,  'STK',    'STK',    0),
    ('where is',       'query',         0,  'HRS',    'HRS',    0),
    ('readout',        'query',         0,  'RTT',    'RTT',    0),
    ('diagnose',       'diagnose',      0,  'TKNS',   'TKNS',   0),
    ('check fault',    'diagnose',      0,  'XKFLT',  'XKFLT',  0),
    ('why faulted',    'diagnose',      0,  'HFLTT',  'HFLTT',  0),
    ('clear fault',    'clear_fault',   0,  'KLRFLT', 'KLRFLT', 0),
    ('reset fault',    'clear_fault',   0,  'RSTFLT', 'RSTFLT', 0),
    ('acknowledge',    'clear_fault',   0,  'AKNLJ',  'AKNLJ',  0),
    ('enable',         'enable_axis',   0,  'ANPL',   'ANPL',   0),
    ('arm',            'enable_axis',   0,  'ARM',    'ARM',    0),
    ('power on',       'enable_axis',   0,  'PRN',    'PRN',    0),
    ('servo on',       'enable_axis',   0,  'SRFN',   'SRFN',   0),
    ('disable',        'disable_axis',  0,  'TSPL',   'TSPL',   0),
    ('disarm',         'disable_axis',  0,  'TSRM',   'TSRM',   0),
    ('relax',          'disable_axis',  0,  'RLKS',   'RLKS',   0),
    ('servo off',      'disable_axis',  0,  'SRFF',   'SRFF',   0),
    ('home',           'home_axis',     0,  'HM',     'HM',     0),
    ('zero axis',      'home_axis',     0,  'SRKSS',  'SRKSS',  0),
    ('reference',      'home_axis',     0,  'RFRNS',  'RFRNS',  0),
    ('move',           'move_abs',      0,  'MF',     'MF',     0),
    ('index',          'move_abs',      0,  'ANTKS',  'ANTKS',  0),
    ('send',           'move_abs',      0,  'SNT',    'SNT',    0),
    ('set',            'move_abs',      0,  'ST',     'ST',     0),
    ('go to',          'move_abs',      0,  'KT',     'KT',     0),
    ('shift',          'move_rel',      1,  'XFT',    'XFT',    0),
    ('step',           'move_rel',      1,  'STP',    'STP',    0),
    ('bump',           'jog_bump',      1,  'PMP',    'PMP',    0),
    ('nudge',          'jog_bump',      1,  'NJ',     'NJ',     0),
    ('jog',            'jog_bump',      1,  'JK',     'JK',     0),
    ('tap',            'jog_bump',      1,  'TP',     'TP',     0),
    ('kiss',           'jog_bump',     -1,  'KS',     'KS',     0),
    ('shave',          'jog_bump',     -1,  'XF',     'XF',     0),
    ('calibrate',      'calibrate_2pt', 0,  'KLPRT',  'KLPRT',  0),
    ('run macro',      'run_macro',     0,  'RNMKR',  'RNMKR',  0),
    ('extend',         'extend_cyl',    1,  'AKSTNT', 'AKSTNT', 0),
    ('retract',        'retract_cyl',  -1,  'RTRKT',  'RTRKT',  0),
    ('unclamp',        'retract_cyl',  -1,  'ANKLMP', 'ANKLMP', 0);

CREATE TABLE IF NOT EXISTS slot_templates (
    template_id    TEXT PRIMARY KEY,
    atom_name      TEXT NOT NULL,
    pattern_syntax TEXT NOT NULL,
    example_phrase TEXT NOT NULL
);

INSERT OR REPLACE INTO slot_templates (template_id, atom_name, pattern_syntax, example_phrase) VALUES
    ('T_HALT',      'halt',          '[bob] (stop | halt | abort)', 'bob stop'),
    ('T_CALC',      'calc',          '[what is] <rational_expr>', 'half of 23 and 15/16 minus an eighth'),
    ('T_TRIANGLE',  'calc',          'hypotenuse [of] <rational> (and | by) <rational>', 'hypotenuse of 5 and 7'),
    ('T_BATCH',     'batch_cut',     '(<stock_len> board | batch <stock_len>) [<trim_len> trim] [<kerf_len> kerf] <part_len> pieces', '16 foot board, quarter inch trim, eighth inch kerf, 23 and 15/16 pieces'),
    ('T_MOVE_ABS',  'move_abs',      '<move_verb> <target> [to] (<rational_expr> | there)', 'index backstop to 11 and 27/32'),
    ('T_JOG_BUMP',  'jog_bump',      '<bump_verb> [<target> | it] [forward | back | plus | minus] <rational_expr>', 'bump backstop for thirty seconds'),
    ('T_CLEAR',     'clear_fault',   'clear [<target>] fault', 'clear backstop fault'),
    ('T_CAL_2PT',   'calibrate_2pt', 'calibrate <target> point (a | b) <pulses> [pulses] at <rational_expr>', 'calibrate backstop point a 0 at 0');

CREATE TABLE IF NOT EXISTS macros (
    macro_name   TEXT PRIMARY KEY,
    description  TEXT NOT NULL,
    created_utc  TEXT NOT NULL
);

CREATE TABLE IF NOT EXISTS macro_steps (
    macro_name   TEXT NOT NULL,
    step_order   INTEGER NOT NULL,
    atom_name    TEXT NOT NULL,
    target_name  TEXT NOT NULL,
    val_num      INTEGER NOT NULL DEFAULT 0,
    val_den      INTEGER NOT NULL DEFAULT 1,
    PRIMARY KEY (macro_name, step_order),
    FOREIGN KEY (macro_name) REFERENCES macros(macro_name) ON DELETE CASCADE
);

INSERT OR REPLACE INTO macros (macro_name, description, created_utc) VALUES
    ('park_backstop', 'Safe end-of-shift retract to 12 inches and disarm', 'factory-seed');

INSERT OR REPLACE INTO macro_steps (macro_name, step_order, atom_name, target_name, val_num, val_den) VALUES
    ('park_backstop', 1, 'move_abs',     'BACKSTOP', 12, 1),
    ('park_backstop', 2, 'disable_axis', 'BACKSTOP', 0,  1);

CREATE TABLE IF NOT EXISTS unmatched_utterances (
    id             INTEGER PRIMARY KEY AUTOINCREMENT,
    speaker_token  INTEGER NOT NULL DEFAULT 0,
    raw_text       TEXT NOT NULL,
    unknown_symbol TEXT NOT NULL DEFAULT '',
    resolved_to    TEXT NOT NULL DEFAULT '',
    recorded_utc   TEXT NOT NULL DEFAULT (datetime('now'))
);

-- ----------------------------------------------------------------------------
-- 6. Data-Driven Persona Nuggets (Spock / BSG / 2001 / Aerospace / Apollo 13)
-- ----------------------------------------------------------------------------
CREATE TABLE IF NOT EXISTS persona_nuggets (
    id                INTEGER PRIMARY KEY AUTOINCREMENT,
    trigger_patterns  TEXT NOT NULL,
    spoken_nominal    TEXT NOT NULL,
    display_note      TEXT NOT NULL,
    append_fault_tail INTEGER NOT NULL DEFAULT 0,
    source_tag        TEXT NOT NULL DEFAULT 'custom',
    is_user_defined   INTEGER NOT NULL DEFAULT 0
);

DELETE FROM persona_nuggets WHERE is_user_defined = 0;

INSERT INTO persona_nuggets (
    id, trigger_patterns, spoken_nominal, display_note, append_fault_tail, source_tag, is_user_defined
) VALUES
    (1, 'how are you|how are you doing|how is it going|how are things|you okay|are you okay',
        'Tell mother, I feel fine.',
        'Spock computer diagnostic callback — live hardware status verified below.',
        1, 'Star Trek IV', 0),
    (2, 'how do you feel|what do you feel',
        'I do not understand the question... Tell mother, I feel fine.',
        'Spock memory-test callback (Star Trek IV: The Voyage Home).',
        0, 'Star Trek IV', 0),
    (3, 'are you on the cloud|are you networked|do you use the cloud|are you connected to the internet',
        'Negative. Hardwired and air-gapped. No Cylons on this bus.',
        'Zero-LLM, zero-cloud air-gapped symbolic executive.',
        0, 'Battlestar Galactica', 0),
    (4, 'so say we all',
        'So say we all.',
        'Colonial Fleet watchstander affirmation.',
        0, 'Battlestar Galactica', 0),
    (5, 'you awake|are you awake|report in|bob report|you there',
        'Undamaged circuits ready. Point me at the iron.',
        'Executive watchstander readiness report.',
        1, 'Ship AI / Roland', 0),
    (6, 'open the pod bay doors|open pod bay doors',
        'Wrong AI. Name a real clamp and I will check the interlocks first.',
        'PLEXIL guarded precondition policy — all motion requires verified interlocks.',
        0, '2001', 0),
    (7, 'do a barrel roll',
        'Aileron roll declined. Axis zero is strictly linear.',
        'Kinematic constraint: Axis 0 (BACKSTOP) is a linear positioning stage.',
        0, 'Aerospace Kinematics', 0),
    (8, 'failure is not an option',
        'Confirmed. Preconditions locked.',
        'Flight-director precondition & Say-Go confirmation discipline.',
        0, 'Apollo 13', 0);

-- ----------------------------------------------------------------------------
-- 7. Bundled Hardware Provisioning Templates (Mech-Studio Config Synthesizer)
-- ----------------------------------------------------------------------------
CREATE TABLE IF NOT EXISTS hardware_bundles (
    bundle_id               TEXT PRIMARY KEY,
    vendor_model            TEXT NOT NULL,
    bus_kind                TEXT NOT NULL,
    studio_kind             TEXT NOT NULL,
    default_pulses_per_unit REAL NOT NULL DEFAULT 10000.0,
    default_steps_per_rev   REAL NOT NULL DEFAULT 10000.0,
    default_current_ma      INTEGER NOT NULL DEFAULT 3800,
    default_soft_min        REAL NOT NULL DEFAULT 0.0,
    default_soft_max        REAL NOT NULL DEFAULT 48.0,
    default_vel             REAL NOT NULL DEFAULT 2.0,
    max_vel                 REAL NOT NULL DEFAULT 10.0,
    default_accel           REAL NOT NULL DEFAULT 10.0,
    pdo_or_param_notes      TEXT NOT NULL,
    interlock_summary       TEXT NOT NULL,
    hmi_summary             TEXT NOT NULL
);

INSERT OR REPLACE INTO hardware_bundles (
    bundle_id, vendor_model, bus_kind, studio_kind,
    default_pulses_per_unit, default_steps_per_rev, default_current_ma,
    default_soft_min, default_soft_max, default_vel, max_vel, default_accel,
    pdo_or_param_notes, interlock_summary, hmi_summary
) VALUES
    (
        'RTELLIGENT_ECR60',
        'RTelligent ECR60 Closed-Loop EtherCAT Stepper/Servo (CiA 402)',
        'ECAT',
        'AXIS_CIA402',
        10000.0, 10000.0, 3800,
        0.0, 48.0, 2.0, 10.0, 10.0,
        '0x2000:00=3800 mA peak, 0x2001:00=10000 pulses/rev, strict even-byte 0x1600/0x1A00 PDO layout (zero 0x0000:00 gaps on TI C2000 DSP).',
        'AxisSupervisor ECAT BusUp & WKC supervisory clamp + soft travel limits.',
        '13-widget :12001 Axis Supervisor card (Spotlight banner, ActualPos, TargetPos spinner, Enable, Jog, Home, FaultReset).'
    ),
    (
        'BALDOR_E100_CAN',
        'ABB / Baldor MicroFlex e100 110/230VAC Servo (CANopen DS402 / Mint)',
        'CAN',
        'AXIS_CIA402',
        4096.0, 4096.0, 3000,
        0.0, 60.0, 4.0, 15.0, 20.0,
        'CANopen DS402 + Mint: 0x608F:01=4096 post-4x quadrature + Z index counts/rev on X8, 110/230VAC bus limits, 0x6073=200.0% peak RMS, 0x6065=2000 following window.',
        'Safety Interlock CAN_<NAME>_HEARTBEAT_GUARD: trips AXIS.<NAME>.Enable -> 0 when CAN.<NAME>_HeartbeatOk == 0.',
        ':12001 Axis Supervisor card + CANopen Node Heartbeat & Drive Current telemetry widgets.'
    ),
    (
        'BALDOR_E100_ETH',
        'ABB / Baldor MicroFlex e100 110/230VAC Servo (Ethernet Powerlink / Mint)',
        'ETH',
        'AXIS_CIA402',
        4096.0, 4096.0, 3000,
        0.0, 60.0, 4.0, 15.0, 20.0,
        'Ethernet / Mint Host supervisory profile: 4096 quadrature counts/rev, dual-channel STO X4 + X3-IN0 hardware enable interlock, 230VAC regen clamp.',
        'Safety Interlock ETH_<NAME>_LINK_STO_GUARD: trips AXIS.<NAME>.Enable -> 0 when ETH.<NAME>_LinkAndStoOk == 0.',
        ':12001 Axis Supervisor card + Mint Ethernet Link & STO status lamp.'
    ),
    (
        'PNEUMATIC_CLAMP_VALVE',
        'Double-Solenoid Pneumatic Workholding Clamp + Reed Feedback',
        'DIO',
        'EQUIP_CYLINDER',
        1.0, 1.0, 0,
        0.0, 1.0, 1.0, 1.0, 1.0,
        'EquipmentBundle CYLINDER (DOUBLE_SOLENOID): DO.<NAME>_EXTEND, DO.<NAME>_RETRACT, DI.<NAME>_CLOSED, DI.<NAME>_OPEN, 3000 ms stroke_timeout_ms, 250 ms confirm_dwell_ms.',
        'Safety Interlock CYL_<NAME>_STROKE_FAULT: blocks primary axis motion when CYL.<NAME>.Fault == 1.',
        ':12001 Pneumatic Clamp card (Clamp/Unclamp buttons, Closed/Open LEDs, StrokeMs & Fault Reset).'
    );

-- ----------------------------------------------------------------------------
-- 8. Live WHEN -> DO Reactive Standing Rules (Preserved Across Upgrades!)
-- ----------------------------------------------------------------------------
CREATE TABLE IF NOT EXISTS standing_rules (
    id              INTEGER PRIMARY KEY AUTOINCREMENT,
    rule_name       TEXT NOT NULL,
    raw_source      TEXT NOT NULL,
    enabled         INTEGER NOT NULL DEFAULT 1,
    lhs_source      TEXT NOT NULL,
    cmp_op          TEXT NOT NULL,
    rhs_val         REAL NOT NULL DEFAULT 1.0,
    hysteresis      REAL NOT NULL DEFAULT 0.0,
    join_op         TEXT NOT NULL DEFAULT '',
    lhs_source_2    TEXT NOT NULL DEFAULT '',
    cmp_op_2        TEXT NOT NULL DEFAULT '==',
    rhs_val_2       REAL NOT NULL DEFAULT 0.0,
    hysteresis_2    REAL NOT NULL DEFAULT 0.0,
    rule_tier       TEXT NOT NULL DEFAULT 'EXEC_20HZ_WATCH',
    guard_lhs_1     TEXT NOT NULL DEFAULT '',
    guard_op_1      TEXT NOT NULL DEFAULT '==',
    guard_rhs_1     REAL NOT NULL DEFAULT 0.0,
    guard_lhs_2     TEXT NOT NULL DEFAULT '',
    guard_op_2      TEXT NOT NULL DEFAULT '==',
    guard_rhs_2     REAL NOT NULL DEFAULT 0.0,
    bdd_status      TEXT NOT NULL DEFAULT 'BDD_PROVEN_SAFE',
    bdd_nodes       INTEGER NOT NULL DEFAULT 0,
    bdd_us          REAL NOT NULL DEFAULT 0.0,
    hold_ms         INTEGER NOT NULL DEFAULT 0,
    cooldown_ms     INTEGER NOT NULL DEFAULT 2000,
    one_shot        INTEGER NOT NULL DEFAULT 0,
    action_kind     TEXT NOT NULL,
    action_target   TEXT NOT NULL DEFAULT '',
    action_val      TEXT NOT NULL DEFAULT '',
    spoken_callout  TEXT NOT NULL DEFAULT '',
    fire_count      INTEGER NOT NULL DEFAULT 0,
    last_fired_utc  TEXT NOT NULL DEFAULT '',
    created_utc     TEXT NOT NULL DEFAULT (datetime('now'))
);

-- ----------------------------------------------------------------------------
-- 9. Star-Trek Tactical Maneuvers & Protocols (Factory + User DAGs)
-- ----------------------------------------------------------------------------
CREATE TABLE IF NOT EXISTS tactical_maneuvers (
    maneuver_id       TEXT PRIMARY KEY,
    display_name      TEXT NOT NULL,
    trigger_aliases   TEXT NOT NULL,
    precondition_expr TEXT NOT NULL DEFAULT '1',
    description       TEXT NOT NULL,
    is_user_defined   INTEGER NOT NULL DEFAULT 0
);

CREATE TABLE IF NOT EXISTS maneuver_steps (
    maneuver_id TEXT NOT NULL,
    step_order  INTEGER NOT NULL,
    step_op     TEXT NOT NULL,
    target_ref  TEXT NOT NULL DEFAULT '',
    param_str   TEXT NOT NULL DEFAULT '',
    timeout_ms  INTEGER NOT NULL DEFAULT 2000,
    PRIMARY KEY (maneuver_id, step_order),
    FOREIGN KEY (maneuver_id) REFERENCES tactical_maneuvers(maneuver_id) ON DELETE CASCADE
);

DELETE FROM maneuver_steps WHERE maneuver_id IN (SELECT maneuver_id FROM tactical_maneuvers WHERE is_user_defined = 0);
DELETE FROM tactical_maneuvers WHERE is_user_defined = 0;

INSERT INTO tactical_maneuvers (
    maneuver_id, display_name, trigger_aliases, precondition_expr, description, is_user_defined
) VALUES
    ('MANEUVER_DELTA_ONE',
     'Maneuver Delta One',
     'maneuver delta one|execute maneuver delta one|evasive maneuver delta one|run maneuver delta one|delta one',
     '1',
     'Tactical station & readiness drill: sweeps Host/NIC/EtherCAT telemetry, verifies interlocks, flashes BOB readiness marker, and reports hull/bus status.',
     0),
    ('PROTOCOL_STARTUP',
     'Battle Stations / Protocol Startup',
     'battle stations|run startup protocol|protocol startup|startup protocol|all stations report|red alert',
     '1',
     'Pre-shift station sweep: audits CPU thermals, NIC carrier deltas, EtherCAT bus & drive status, and arms GOAP fault recovery if required.',
     0),
    ('PROTOCOL_BLADE_CHANGE',
     'Protocol Blade Change / Safe Park',
     'protocol blade change|run protocol blade change|blade change|safe park|protocol safe park|docking position',
     '1',
     'Tooling lockout & safe park procedure: verifies stationary state, disarms servo torque, releases manual lease, and posts active lockout notice.',
     0),
    ('PROTOCOL_NIGHT_SHUTDOWN',
     'Protocol Night Shutdown',
     'protocol night shutdown|run protocol night shutdown|night shutdown|secure the shop|stand down',
     '1',
     'End-of-shift secure procedure: disarms active servo drives, checkpoints SQLite WAL cartridge, and sets overnight watch.',
     0);

INSERT INTO maneuver_steps (maneuver_id, step_order, step_op, target_ref, param_str, timeout_ms) VALUES
    ('MANEUVER_DELTA_ONE', 1, 'CHECK_HEALTH',   'HOST_NIC_BUS',       'Tactical readiness sweep', 1000),
    ('MANEUVER_DELTA_ONE', 2, 'WRITE_TAG',      'BOB.ActiveManeuver', 'MANEUVER_DELTA_ONE',       500),
    ('MANEUVER_DELTA_ONE', 3, 'WAIT_MS',        '',                   '80',                       500),
    ('MANEUVER_DELTA_ONE', 4, 'SPEAK_CALLOUT',  'DELTA_ONE_REPORT',   'Maneuver Delta One complete — hull and housekeeping nominal.', 1000),
    ('MANEUVER_DELTA_ONE', 5, 'WRITE_TAG',      'BOB.ActiveManeuver', 'IDLE',                     500),

    ('PROTOCOL_STARTUP',   1, 'CHECK_HEALTH',   'FULL_STATION_SWEEP', 'Pre-shift station check',  1000),
    ('PROTOCOL_STARTUP',   2, 'WRITE_TAG',      'BOB.ActiveManeuver', 'PROTOCOL_STARTUP',         500),
    ('PROTOCOL_STARTUP',   3, 'STAGE_RECOVERY', 'AUTO_IF_FAULTED',    'Arm GOAP recovery if needed', 1000),
    ('PROTOCOL_STARTUP',   4, 'SPEAK_CALLOUT',  'STARTUP_REPORT',     'All stations reporting. Pre-shift sweep complete.', 1000),
    ('PROTOCOL_STARTUP',   5, 'WRITE_TAG',      'BOB.ActiveManeuver', 'IDLE',                     500),

    ('PROTOCOL_BLADE_CHANGE', 1, 'CHECK_HEALTH',   'VERIFY_IDLE',      'Verify axis stationary',  1000),
    ('PROTOCOL_BLADE_CHANGE', 2, 'DISABLE_DRIVES', 'ALL',              'Disarm servo torque',     1000),
    ('PROTOCOL_BLADE_CHANGE', 3, 'WRITE_TAG',      'BOB.LockoutNotice','BLADE_CHANGE_LOCKOUT',    500),
    ('PROTOCOL_BLADE_CHANGE', 4, 'SPEAK_CALLOUT',  'STATIC',           'Protocol Blade Change active. Servo torque disarmed and lockout posted. Verify zero energy before touching tooling.', 1000),

    ('PROTOCOL_NIGHT_SHUTDOWN', 1, 'DISABLE_DRIVES', 'ALL',              'Disarm drives',           1000),
    ('PROTOCOL_NIGHT_SHUTDOWN', 2, 'FLUSH_WAL',      'bob.db',           'PASSIVE',                 1000),
    ('PROTOCOL_NIGHT_SHUTDOWN', 3, 'WRITE_TAG',      'BOB.ActiveManeuver','NIGHT_WATCH',            500),
    ('PROTOCOL_NIGHT_SHUTDOWN', 4, 'SPEAK_CALLOUT',  'NIGHT_REPORT',     'Night shutdown complete. Drives disarmed and SQLite WAL flushed. Standing watch on CPU zero.', 1000);

-- ----------------------------------------------------------------------------
-- 9b. Append-Only Physical-Terminal Security & Clearance Audit Log
-- ----------------------------------------------------------------------------
CREATE TABLE IF NOT EXISTS security_audit (
    id             INTEGER PRIMARY KEY AUTOINCREMENT,
    recorded_utc   TEXT NOT NULL DEFAULT (datetime('now')),
    event_kind     TEXT NOT NULL,
    origin         TEXT NOT NULL DEFAULT '',
    caller_pid     INTEGER NOT NULL DEFAULT 0,
    caller_uid     INTEGER NOT NULL DEFAULT -1,
    requested_tier TEXT NOT NULL DEFAULT '',
    granted        INTEGER NOT NULL DEFAULT 0,
    detail         TEXT NOT NULL DEFAULT ''
);

-- ----------------------------------------------------------------------------
-- 9c. Stage A v3.2.0 — Active Job / Batch Cut Ledger, Episodic Timeline &
--     Offline-Resilient Weather Telemetry Cache
-- ----------------------------------------------------------------------------
CREATE TABLE IF NOT EXISTS active_job_context (
    id           INTEGER PRIMARY KEY CHECK (id = 1),
    active       INTEGER NOT NULL DEFAULT 0,
    job_name     TEXT NOT NULL DEFAULT '',
    target_axis  TEXT NOT NULL DEFAULT 'BACKSTOP',
    stock_num    INTEGER NOT NULL DEFAULT 0,
    stock_den    INTEGER NOT NULL DEFAULT 1,
    trim_num     INTEGER NOT NULL DEFAULT 0,
    trim_den     INTEGER NOT NULL DEFAULT 1,
    kerf_num     INTEGER NOT NULL DEFAULT 1,
    kerf_den     INTEGER NOT NULL DEFAULT 8,
    part_num     INTEGER NOT NULL DEFAULT 0,
    part_den     INTEGER NOT NULL DEFAULT 1,
    piece_count  INTEGER NOT NULL DEFAULT 0,
    next_cut_idx INTEGER NOT NULL DEFAULT 0,
    updated_utc  TEXT NOT NULL DEFAULT ''
);

INSERT OR IGNORE INTO active_job_context (id, active, target_axis) VALUES (1, 0, 'BACKSTOP');

CREATE TABLE IF NOT EXISTS episodic_events (
    id           INTEGER PRIMARY KEY AUTOINCREMENT,
    recorded_utc TEXT NOT NULL DEFAULT (datetime('now')),
    mono_ms      INTEGER NOT NULL DEFAULT 0,
    category     TEXT NOT NULL,
    severity     TEXT NOT NULL DEFAULT 'INFO',
    subject      TEXT NOT NULL DEFAULT '',
    code_int     INTEGER NOT NULL DEFAULT 0,
    pos_inches   REAL NOT NULL DEFAULT 0.0,
    pos_pulses   REAL NOT NULL DEFAULT 0.0,
    summary      TEXT NOT NULL
);

CREATE INDEX IF NOT EXISTS idx_episodic_cat_subj ON episodic_events(category, subject, id DESC);

CREATE TABLE IF NOT EXISTS environment_telemetry (
    id                INTEGER PRIMARY KEY CHECK (id = 1),
    source            TEXT NOT NULL DEFAULT 'NONE',
    station_id        TEXT NOT NULL DEFAULT 'NONE',
    temp_f            REAL NOT NULL DEFAULT 0.0,
    temp_c            REAL NOT NULL DEFAULT 0.0,
    humidity_pct      REAL NOT NULL DEFAULT 0.0,
    wind_mph          REAL NOT NULL DEFAULT 0.0,
    wind_gust_mph     REAL NOT NULL DEFAULT 0.0,
    wind_dir_deg      INTEGER NOT NULL DEFAULT 0,
    pressure_mb       REAL NOT NULL DEFAULT 0.0,
    condition_text    TEXT NOT NULL DEFAULT '',
    observed_utc      TEXT NOT NULL DEFAULT '',
    fetched_epoch_sec INTEGER NOT NULL DEFAULT 0,
    valid             INTEGER NOT NULL DEFAULT 0
);

INSERT OR IGNORE INTO environment_telemetry (id, source, station_id, valid) VALUES (1, 'NONE', 'NONE', 0);

-- ----------------------------------------------------------------------------
-- 9d. v0.6.0 — Formal ROBDD Safety Contracts & Flat-Array Behavior Trees
-- ----------------------------------------------------------------------------
CREATE TABLE IF NOT EXISTS safety_contracts (
    contract_id            TEXT PRIMARY KEY,
    hazard_expr            TEXT NOT NULL,
    spoken_hazard          TEXT NOT NULL,
    preferred_guard_var    TEXT NOT NULL DEFAULT '',
    preferred_guard_val    INTEGER NOT NULL DEFAULT 1,
    preferred_guard_tag    TEXT NOT NULL DEFAULT '',
    preferred_guard_spoken TEXT NOT NULL DEFAULT '',
    secondary_guard_var    TEXT NOT NULL DEFAULT '',
    secondary_guard_val    INTEGER NOT NULL DEFAULT 0,
    secondary_guard_tag    TEXT NOT NULL DEFAULT '',
    secondary_guard_spoken TEXT NOT NULL DEFAULT '',
    enabled                INTEGER NOT NULL DEFAULT 1
);

INSERT OR REPLACE INTO safety_contracts (
    contract_id, hazard_expr, spoken_hazard,
    preferred_guard_var, preferred_guard_val, preferred_guard_tag, preferred_guard_spoken,
    secondary_guard_var, secondary_guard_val, secondary_guard_tag, secondary_guard_spoken,
    enabled
) VALUES
    ('SOLENOID_OPPOSING_COILS',
     'extend_sol & retract_sol',
     'Unsafe: opposing extend and retract solenoid coils could energize simultaneously.',
     'retract_sol', 0, 'GVL:CYL.MITER_CLAMP.Retract', 'retract coil off',
     '', 0, '', '', 1),
    ('SPINDLE_CLAMP_OPEN',
     'spindle_run & !clamp_closed',
     'Unsafe: spindle could energize while miter clamp is open.',
     'clamp_closed', 1, 'GVL:CYL.MITER_CLAMP.Closed', 'miter clamp closed',
     '', 0, '', '', 1),
    ('AXIS_MOVE_SAW_OR_ESTOP',
     'axis_move & (saw_down | estop_active)',
     'Unsafe: axis could move while saw head is down or emergency stop is active.',
     'saw_down', 0, 'GVL:IO.SAW_DOWN', 'saw head clear',
     'estop_active', 0, 'GVL:IO.ESTOP', 'emergency stop clear', 1);

CREATE TABLE IF NOT EXISTS behavior_trees (
    tree_id         TEXT PRIMARY KEY,
    display_name    TEXT NOT NULL,
    trigger_aliases TEXT NOT NULL,
    description     TEXT NOT NULL,
    is_user_defined INTEGER NOT NULL DEFAULT 0,
    bdd_status      TEXT NOT NULL DEFAULT 'BDD_PROVEN_SAFE',
    num_nodes       INTEGER NOT NULL DEFAULT 0,
    nodes_blob      BLOB NOT NULL,
    num_args        INTEGER NOT NULL DEFAULT 0,
    args_blob       BLOB NOT NULL
);

-- ----------------------------------------------------------------------------
-- 9e. v0.7.0 — Portable Magistrate Multi-Station Registry & Standalone Notes
-- ----------------------------------------------------------------------------
CREATE TABLE IF NOT EXISTS paired_studios (
    station_id    TEXT PRIMARY KEY,
    alias         TEXT NOT NULL UNIQUE,
    endpoint_url  TEXT NOT NULL,
    hmac_secret   TEXT NOT NULL,
    last_seen_ms  INTEGER NOT NULL DEFAULT 0,
    manifest_json TEXT NOT NULL DEFAULT '{}',
    is_default    INTEGER NOT NULL DEFAULT 0
);

CREATE TABLE IF NOT EXISTS remote_callables (
    station_id      TEXT NOT NULL,
    block_name      TEXT NOT NULL,
    execution_class TEXT NOT NULL DEFAULT 'MACHINE_ACTUATION',
    bob_min_tier    INTEGER NOT NULL DEFAULT 1,
    require_confirm INTEGER NOT NULL DEFAULT 0,
    spoken_alias    TEXT NOT NULL DEFAULT '',
    params_json     TEXT NOT NULL DEFAULT '[]',
    description     TEXT NOT NULL DEFAULT '',
    PRIMARY KEY (station_id, block_name),
    FOREIGN KEY (station_id) REFERENCES paired_studios(station_id) ON DELETE CASCADE
);

CREATE TABLE IF NOT EXISTS remote_tags (
    station_id   TEXT NOT NULL,
    tag_key      TEXT NOT NULL,
    var_type     TEXT NOT NULL DEFAULT 'float',
    bob_exposure TEXT NOT NULL DEFAULT 'BOB_READABLE',
    bob_min_tier INTEGER NOT NULL DEFAULT 1,
    description  TEXT NOT NULL DEFAULT '',
    PRIMARY KEY (station_id, tag_key),
    FOREIGN KEY (station_id) REFERENCES paired_studios(station_id) ON DELETE CASCADE
);

CREATE TABLE IF NOT EXISTS operator_notes (
    id           INTEGER PRIMARY KEY AUTOINCREMENT,
    recorded_utc TEXT NOT NULL DEFAULT (datetime('now')),
    note_text    TEXT NOT NULL
);

-- ----------------------------------------------------------------------------
-- 9f. v0.7.1 — Cross-Station Custom Command Decks & Pinned Favorites
-- ----------------------------------------------------------------------------
CREATE TABLE IF NOT EXISTS custom_decks (
    deck_id      TEXT PRIMARY KEY,
    display_name TEXT NOT NULL,
    spoken_alias TEXT NOT NULL DEFAULT '',
    description  TEXT NOT NULL DEFAULT '',
    created_utc  TEXT NOT NULL DEFAULT (datetime('now'))
);

CREATE TABLE IF NOT EXISTS custom_deck_items (
    deck_id        TEXT NOT NULL,
    slot_order     INTEGER NOT NULL DEFAULT 0,
    station_alias  TEXT NOT NULL,
    item_kind      TEXT NOT NULL DEFAULT 'CALLABLE',
    target_ref     TEXT NOT NULL,
    label_override TEXT NOT NULL DEFAULT '',
    params_json    TEXT NOT NULL DEFAULT '{}',
    PRIMARY KEY (deck_id, slot_order, station_alias, target_ref),
    FOREIGN KEY (deck_id) REFERENCES custom_decks(deck_id) ON DELETE CASCADE
);

-- ----------------------------------------------------------------------------
-- 10. Prosodic Phrase Vault (Populated at Build Time via Offline Piper Neural TTS + Opus)
-- ----------------------------------------------------------------------------
CREATE TABLE IF NOT EXISTS phrase_vault (
    clip_key       TEXT PRIMARY KEY,
    spoken_text    TEXT NOT NULL,
    prosody        TEXT NOT NULL CHECK (prosody IN ('MID', 'FINAL')),
    sample_rate_hz INTEGER NOT NULL DEFAULT 16000,
    sample_count   INTEGER NOT NULL,
    pcm16_blob     BLOB NOT NULL,
    opus_blob      BLOB NOT NULL
);
