module bob.abi;

// ============================================================================
// Mech-Bob v0.1.0 — Read-Only Mech-ABI v3 SHM & :51998 Aux Wire Contracts
// Strictly respects the Mech-Studio v1.7.1 & Aparoid v2.0.1 binary ABIs.
// ============================================================================

import core.atomic : atomicLoad, MemoryOrder;
import core.stdc.string : memcpy, memset, strlen;
import core.sys.posix.time : clock_gettime, timespec, CLOCK_MONOTONIC;

version (LittleEndian) {} else {
    static assert(false, "Mech-Bob requires a little-endian target (x86_64 / aarch64).");
}

ulong monoNs() @nogc nothrow {
    timespec ts;
    if (clock_gettime(CLOCK_MONOTONIC, &ts) == 0 && ts.tv_sec >= 0) {
        return cast(ulong)ts.tv_sec * 1_000_000_000UL + cast(ulong)ts.tv_nsec;
    }
    return 0UL;
}

ulong monoMs() @nogc nothrow {
    return monoNs() / 1_000_000UL;
}

// ----------------------------------------------------------------------------
// 1. /dev/shm/mech_gvl v3 Read-Only Contract (1,637,632 bytes)
// ----------------------------------------------------------------------------
enum string DEFAULT_MECH_GVL_PATH = "/dev/shm/mech_gvl";
enum uint   MECH_GVL_MAGIC        = 0x4D454348u; // "MECH"
enum uint   MECH_GVL_VERSION      = 3u;
enum size_t MECH_GVL_MAX_GLOBALS  = 4096;
enum size_t MECH_GVL_MIN_MAP_SIZE = 1024 + 4096 * 360; // Header + 4096 slots = 1,475,584 B

enum ubyte GVL_TYPE_FLOAT = 0;
enum ubyte GVL_TYPE_INT   = 1;
enum ubyte GVL_TYPE_BOOL  = 2;
enum ubyte GVL_TYPE_STR   = 3;

enum ubyte GVL_QUALITY_GOOD  = 0;
enum ubyte GVL_QUALITY_STALE = 1;
enum ubyte GVL_QUALITY_FAULT = 2;

align(8) struct MechGvlHeader {
    uint         magic;
    uint         version_;
    shared(uint) num_globals;
    shared(uint) schema_gen;
    ulong        engine_heartbeat_ns;
    int[64]      di_state;
    int[64]      do_state;
    double[29]   ai_val;
    double[29]   ao_val;
    shared(uint) sim_mode;
    shared(uint) interlock_trip_count;
    uint         total_bytes;
    uint         slot_bytes;
    ubyte[8]     reserved;
}
static assert(MechGvlHeader.sizeof == 1024);
static assert(MechGvlHeader.engine_heartbeat_ns.offsetof == 16);
static assert(MechGvlHeader.sim_mode.offsetof == 1000);
static assert(MechGvlHeader.interlock_trip_count.offsetof == 1004);
static assert(MechGvlHeader.total_bytes.offsetof == 1008);
static assert(MechGvlHeader.slot_bytes.offsetof == 1012);
static assert(MechGvlHeader.reserved.offsetof == 1016);

align(8) struct MechGvlSlot {
    char[48]      name;
    char[32]      family;
    ubyte         var_type;
    ubyte         dirty;
    ubyte         quality;
    ubyte         persistent;
    shared(ubyte) write_lock;
    shared(ubyte) forced;
    ubyte         is_time_str;
    ubyte         read_only;
    shared(uint)  seq;
    shared(uint)  aux_u32;
    double        num_val;
    long          int_val;
    ulong         updated_ns;
    char[240]     str_val;
}
static assert(MechGvlSlot.sizeof == 360);
static assert(MechGvlSlot.seq.offsetof == 88);
static assert(MechGvlSlot.num_val.offsetof == 96);
static assert(MechGvlSlot.int_val.offsetof == 104);
static assert(MechGvlSlot.updated_ns.offsetof == 112);
static assert(MechGvlSlot.str_val.offsetof == 120);

struct GvlSlotSnapshot {
    char[48]  name       = 0;
    char[32]  family     = 0;
    ubyte     var_type   = 0;
    ubyte     quality    = GVL_QUALITY_STALE;
    uint      seq        = 0;
    uint      aux_u32    = 0;
    double    num_val    = 0.0;
    long      int_val    = 0;
    ulong     updated_ns = 0;
    char[240] str_val    = 0;
}

/// Lock-free @nogc seqlock snapshot read on a single PROT_READ ShmVarSlot
bool readGvlSlotSeqlock(const(MechGvlSlot)* slot, out GvlSlotSnapshot dst) @nogc nothrow {
    dst = GvlSlotSnapshot.init;
    if (slot is null) return false;
    for (int spin = 0; spin < 64; ++spin) {
        uint s1 = atomicLoad!(MemoryOrder.acq)(slot.seq);
        if ((s1 & 1u) != 0) continue; // Writer active
        memcpy(dst.name.ptr, slot.name.ptr, 48);
        memcpy(dst.family.ptr, slot.family.ptr, 32);
        dst.var_type   = slot.var_type;
        dst.quality    = slot.quality;
        dst.seq        = s1;
        dst.aux_u32    = atomicLoad!(MemoryOrder.acq)(slot.aux_u32);
        dst.num_val    = slot.num_val;
        dst.int_val    = slot.int_val;
        dst.updated_ns = slot.updated_ns;
        memcpy(dst.str_val.ptr, slot.str_val.ptr, 240);
        dst.name[47]    = 0;
        dst.family[31]  = 0;
        dst.str_val[239]= 0;
        uint s2 = atomicLoad!(MemoryOrder.acq)(slot.seq);
        if (s1 == s2) return true;
    }
    return false;
}

// ----------------------------------------------------------------------------
// 2. Mech-Voice :51998 2-Lane Aux Socket Wire Contract
// ----------------------------------------------------------------------------
enum ushort MECH_AUX_DEFAULT_PORT   = 51998;
enum uint   MECH_AUX_SEND_MAGIC     = 0x5358554Du; // "MUXS" LE
enum uint   MECH_AUX_RET_MAGIC      = 0x5258554Du; // "MUXR" LE
enum ubyte  MECH_AUX_VERSION        = 2;

enum ubyte  AUX_FMT_PCM16_16K       = 1; // 320 samples / 20 ms = 640 B
enum ubyte  AUX_FMT_PCM16_48K       = 2; // 960 samples / 20 ms = 1920 B

enum ubyte  AUX_SPEAKER_SUMMED_BUS  = 0xFE;
enum ubyte  LANE_PRIORITY_VOICE     = 1; // Un-ducked 0 dB priority lane for B.O.B.
enum ubyte  LANE_BACKGROUND_MEDIA   = 2;

align(1) struct MechAuxSendFrame {
align(1):
    uint   magic                = MECH_AUX_SEND_MAGIC;
    ubyte  version_             = MECH_AUX_VERSION;
    ubyte  format               = AUX_FMT_PCM16_16K;
    ubyte  speaker_slot         = 0;
    ubyte  channel_group        = 1;
    uint   speaker_token        = 0;
    ushort active_speakers_mask = 0;
    ushort seq                  = 0;
    ushort rms_q15              = 0;
    ushort sample_rate          = 16_000;
    ushort payload_len          = 640;
    ushort reserved             = 0;
}
static assert(MechAuxSendFrame.sizeof == 24);

align(1) struct MechAuxReturnFrame {
align(1):
    uint   magic         = MECH_AUX_RET_MAGIC;
    ubyte  version_      = MECH_AUX_VERSION;
    ubyte  format        = AUX_FMT_PCM16_48K;
    ubyte  lane          = LANE_PRIORITY_VOICE;
    ubyte  channel_group = 0;
    ushort seq           = 0;
    ushort sample_rate   = 48_000;
    ushort payload_len   = 1920;
    ushort reserved      = 0;
}
static assert(MechAuxReturnFrame.sizeof == 16);

// ----------------------------------------------------------------------------
// 3. @nogc Fixed-Buffer String Helpers
// ----------------------------------------------------------------------------
const(char)[] cstrSlice(const(char)* p, size_t maxLen) @nogc nothrow pure {
    if (p is null || maxLen == 0) return null;
    size_t i = 0;
    while (i < maxLen && p[i] != 0) ++i;
    return p[0 .. i];
}

void copyFixed(size_t N)(ref char[N] dst, const(char)[] src) @nogc nothrow pure {
    size_t n = src.length < (N - 1) ? src.length : (N - 1);
    for (size_t i = 0; i < n; ++i) dst[i] = src[i];
    for (size_t i = n; i < N; ++i) dst[i] = 0;
}

bool eqIgnoreCase(const(char)[] a, const(char)[] b) @nogc nothrow pure {
    if (a.length != b.length) return false;
    for (size_t i = 0; i < a.length; ++i) {
        char ca = (a[i] >= 'A' && a[i] <= 'Z') ? cast(char)(a[i] + 32) : a[i];
        char cb = (b[i] >= 'A' && b[i] <= 'Z') ? cast(char)(b[i] + 32) : b[i];
        if (ca != cb) return false;
    }
    return true;
}
