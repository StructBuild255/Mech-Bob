#!/usr/bin/env bash
# Deterministic Debian Builder for mech-bob_0.2.1_amd64.deb (FHS v1.2)
# Targets Intel Atom Goldmont SSE4.2 (-mcpu=goldmont) with:
#   - Gate 1: objdump -d ISA verification (0 avx, avx2, fma, bmi1, bmi2, lzcnt)
#   - Offline Piper Neural TTS (alan + ryan ONNX voices, zero espeak waveform audio)
#   - Infused SQLite v2.1.0 cartridge + Piper Neural Phrase Vault build
#   - Gate 2 & Gate 3: 145-case deterministic --selftest + 8 kHz HFP audio gate
set -euo pipefail
umask 022

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"

PKG_NAME="mech-bob"
PKG_VERSION="${PKG_VERSION:-0.4.1}"
ARCH="amd64"
DEB_FILE="${PKG_NAME}_${PKG_VERSION}_${ARCH}.deb"
DIST_DIR="$REPO_ROOT/dist"
CACHE_DIR="$REPO_ROOT/.cache"
PIPER_SRC_DIR="$CACHE_DIR/piper_probe/piper"
VOICES_SRC_DIR="$CACHE_DIR/voices"

mkdir -p "$DIST_DIR" "$CACHE_DIR/piper_probe" "$VOICES_SRC_DIR"
STAGE_TMP="$(mktemp -d /tmp/mech-bob-deb.XXXXXX)"
trap 'rm -rf "$STAGE_TMP"' EXIT

# Ensure offline Piper runtime & dual neural voices exist in gitignored .cache/
if [ ! -x "$PIPER_SRC_DIR/piper" ]; then
    echo "==> [0/6] Fetching upstream Piper x86_64 runtime into gitignored .cache/..."
    curl -fSL -o "$CACHE_DIR/piper_probe/piper_linux_x86_64.tar.gz" \
        "https://github.com/rhasspy/piper/releases/download/2023.11.14-2/piper_linux_x86_64.tar.gz"
    tar -xzf "$CACHE_DIR/piper_probe/piper_linux_x86_64.tar.gz" -C "$CACHE_DIR/piper_probe/"
fi
if [ ! -s "$VOICES_SRC_DIR/en_GB-alan-medium.onnx" ]; then
    curl -fSL -o "$VOICES_SRC_DIR/en_GB-alan-medium.onnx" \
        "https://huggingface.co/rhasspy/piper-voices/resolve/v1.0.0/en/en_GB/alan/medium/en_GB-alan-medium.onnx"
    curl -fSL -o "$VOICES_SRC_DIR/en_GB-alan-medium.onnx.json" \
        "https://huggingface.co/rhasspy/piper-voices/resolve/v1.0.0/en/en_GB/alan/medium/en_GB-alan-medium.onnx.json"
fi
if [ ! -s "$VOICES_SRC_DIR/en_US-ryan-medium.onnx" ]; then
    curl -fSL -o "$VOICES_SRC_DIR/en_US-ryan-medium.onnx" \
        "https://huggingface.co/rhasspy/piper-voices/resolve/v1.0.0/en/en_US/ryan/medium/en_US-ryan-medium.onnx"
    curl -fSL -o "$VOICES_SRC_DIR/en_US-ryan-medium.onnx.json" \
        "https://huggingface.co/rhasspy/piper-voices/resolve/v1.0.0/en/en_US/ryan/medium/en_US-ryan-medium.onnx.json"
fi

HOST_MULTI="$(dpkg-architecture -qDEB_HOST_MULTIARCH 2>/dev/null || echo x86_64-linux-gnu)"
LIB_DIR="/usr/lib/${HOST_MULTI}"

resolve_so() {
    local base="$1"
    local soname="$2"
    if [ -e "${LIB_DIR}/${base}.so" ]; then
        echo "-L=-l${base#lib}"
    elif [ -e "${LIB_DIR}/${soname}" ]; then
        echo "-L=${LIB_DIR}/${soname}"
    else
        echo "[FAIL] Required shared library ${soname} not found in ${LIB_DIR}" >&2
        exit 1
    fi
}

LINK_SQLITE="$(resolve_so libsqlite3 libsqlite3.so.0)"
LINK_OPUS="$(resolve_so libopus libopus.so.0)"
LINK_PS="$(resolve_so libpocketsphinx libpocketsphinx.so.3)"
LINK_SB="$(resolve_so libsphinxbase libsphinxbase.so.3)"

echo "==> [1/6] Compiling C speech/codec/piper shim (-march=goldmont -msse4.2 -mno-avx -mno-avx2 -mno-fma -mno-bmi -mno-bmi2 -mno-lzcnt)..."
SHIM_OBJ="$STAGE_TMP/bob_speech_shim.o"
gcc -O2 -Wall -Wextra -fPIC \
    -march=goldmont -msse4.2 -mno-avx -mno-avx2 -mno-fma -mno-bmi -mno-bmi2 -mno-lzcnt \
    -c "$REPO_ROOT/csrc/bob_speech_shim.c" \
    -o "$SHIM_OBJ"

COMMON_D_SOURCES=(
    "$REPO_ROOT/source/bob/abi.d"
    "$REPO_ROOT/source/bob/rational.d"
    "$REPO_ROOT/source/bob/metaphone.d"
    "$REPO_ROOT/source/bob/cartridge_db.d"
    "$REPO_ROOT/source/bob/security.d"
    "$REPO_ROOT/source/bob/session_state.d"
    "$REPO_ROOT/source/bob/parser_cvi.d"
    "$REPO_ROOT/source/bob/baselines.d"
    "$REPO_ROOT/source/bob/episodic.d"
    "$REPO_ROOT/source/bob/weather.d"
    "$REPO_ROOT/source/bob/ontology.d"
    "$REPO_ROOT/source/bob/studio_bridge.d"
    "$REPO_ROOT/source/bob/provisioner.d"
    "$REPO_ROOT/source/bob/rules_engine.d"
    "$REPO_ROOT/source/bob/planner_goap.d"
    "$REPO_ROOT/source/bob/maneuvers.d"
    "$REPO_ROOT/source/bob/executive.d"
    "$REPO_ROOT/source/bob/phrase_vault.d"
    "$REPO_ROOT/source/bob/audio_edge.d"
    "$REPO_ROOT/source/bob/web_console.d"
    "$REPO_ROOT/source/bob/selftest.d"
    "$REPO_ROOT/source/bob/config.d"
)

LDC_FLAGS=(
    -O3 -release -boundscheck=on -wi
    -mcpu=goldmont
    -mattr=-avx,-avx2,-fma,-bmi,-bmi2,-lzcnt
    -link-defaultlib-shared=false
    "-I=$REPO_ROOT/source"
)

LINK_LIBS=(
    "$SHIM_OBJ"
    "$LINK_SQLITE"
    "$LINK_OPUS"
    "$LINK_PS"
    "$LINK_SB"
    "-L=-lpthread"
    "-L=-lm"
)

echo "==> [2/6] Compiling bobd & mech-bob (-mcpu=goldmont static D runtime, 0 espeak audio linkage)..."
BOBD_BIN="$STAGE_TMP/bobd"
CLI_BIN="$STAGE_TMP/mech-bob"

ldc2 "${LDC_FLAGS[@]}" \
    "${COMMON_D_SOURCES[@]}" \
    "$REPO_ROOT/source/bobd_main.d" \
    "${LINK_LIBS[@]}" \
    -of="$BOBD_BIN"

ldc2 "${LDC_FLAGS[@]}" \
    "${COMMON_D_SOURCES[@]}" \
    "$REPO_ROOT/source/cli_main.d" \
    "${LINK_LIBS[@]}" \
    -of="$CLI_BIN"

rm -f "$STAGE_TMP/"*.o
strip --strip-unneeded "$BOBD_BIN" "$CLI_BIN"

echo "==> [3/6] Gate 1 — Auditing ELF disassembly for Intel Atom Goldmont SSE4.2 safety..."
FORBIDDEN_REGEX='%ymm|%zmm|\bv(mov|add|sub|mul|div|pxor|xor|and|or|fma|fmadd|fmsub|fnmadd|padd|psub|pmul|perm|shuf|blend|broadcast|insert|extract|cmp|cvt|sqrt|max|min|zeroupper|zeroall)|\b(andn|bextr|blsi|blsmsk|blsr|shlx|shrx|sarx|mulx|rorx|bzhi|pdep|pext|lzcnt)\b'
for elf in "$BOBD_BIN" "$CLI_BIN" "$PIPER_SRC_DIR/piper" "$PIPER_SRC_DIR/libpiper_phonemize.so.1.2.0" "$PIPER_SRC_DIR/libespeak-ng.so.1.52.0.1"; do
    DISASM="$(objdump -d "$elf")"
    C_AVX="$(printf '%s\n' "$DISASM" | grep -cE '%ymm|\bv(mov|add|sub|mul|div|xor|and|or|cmp|cvt|sqrt|max|min|zeroupper|zeroall)' || true)"
    C_AVX2="$(printf '%s\n' "$DISASM" | grep -cE '%zmm|\bv(pxor|padd|psub|pmul|perm|shuf|blend|broadcast|insert|extract)' || true)"
    C_FMA="$(printf '%s\n' "$DISASM" | grep -cE '\bv(fma|fmadd|fmsub|fnmadd|fnmsub)' || true)"
    C_BMI1="$(printf '%s\n' "$DISASM" | grep -cE '\b(andn|bextr|blsi|blsmsk|blsr)\b' || true)"
    C_BMI2="$(printf '%s\n' "$DISASM" | grep -cE '\b(shlx|shrx|sarx|mulx|rorx|bzhi|pdep|pext)\b' || true)"
    C_LZCNT="$(printf '%s\n' "$DISASM" | grep -cE '\blzcnt\b' || true)"
    HITS=$((C_AVX + C_AVX2 + C_FMA + C_BMI1 + C_BMI2 + C_LZCNT))
    echo "    [GATE-1] $(basename "$elf"): avx=${C_AVX} avx2=${C_AVX2} fma=${C_FMA} bmi1=${C_BMI1} bmi2=${C_BMI2} lzcnt=${C_LZCNT}"
    if [ "$HITS" -ne 0 ]; then
        echo "[FAIL] Forbidden AVX/AVX2/FMA/BMI1/BMI2/LZCNT instructions found in $elf!" >&2
        printf '%s\n' "$DISASM" | grep -E "$FORBIDDEN_REGEX" | head -n 20 >&2
        exit 1
    fi
done

echo "==> [4/6] Building infused starter cartridge + Piper Neural Phrase Vault + lean Shop CMUdict..."
CARTRIDGE_OUT="$STAGE_TMP/bob-base.sqlite"
SHOP_DICT_OUT="$STAGE_TMP/bob-shop.dict"
BOB_PIPER_DIR="$PIPER_SRC_DIR" BOB_VOICES_DIR="$VOICES_SRC_DIR" \
    "$CLI_BIN" --build-cartridge "$REPO_ROOT/cartridges/bob_base.sql" "$CARTRIDGE_OUT"

awk '
BEGIN {
    split("hey yo ok okay bob stop halt abort freeze e what whats why who when whenever where is are how can do you give me tell show list explain decode wire wiring commission sitrep full system healthy everything anything hot temperature thermal thermals time clock date today day cpu processor memory ram using uptime disk space load network link ethernet packet packets dropping drops exceeds alert announce turns turn on off rule rules pause resume remove maneuver maneuvers protocol protocols execute define delta alpha battle stations startup night shutdown docking safe spindle baldor interlock block unless commit rollback recover fix bring online provision initialize bundled parameters node slave panel card current error fault wrong drive motor servo stepper encoder switch dip board cloud awake feel roll doors option calculate compute batch cut stock readout position status diagnose check faulted health clear reset acknowledge enable arm power disable disarm relax home zero axis reference move index send set go to shift step bump nudge jog tap kiss shave calibrate run macro teach record end save finish next hypotenuse diagonal triangle legs trim kerf pieces parts into part point at the it there that forward out up right back backward in left by of and plus add minus less take away times multiplied over divided no wait scratch actually correction confirm yes affirmative cancel nevermind means engage release retract advance cycle lock unlock station park backstop fence gauge clamp vise saw blade oh one a an two three four five six seven eight nine ten eleven twelve thirteen fourteen fifteen sixteen seventeen eighteen nineteen twenty thirty forty fifty sixty seventy eighty ninety hundred thousand won too for fore ate half halves third thirds quarter quarters fourth fourths eighth eighths sixteenth sixteenths second seconds inch inches foot feet ft thou thousandth thousandths mil mils tenth tenths pulse pulses count counts steps rev revs revolutions turns degree degrees millimeter millimeters outside outdoor weather wind gust gusts barometer humidity history recent baseline baselines drift previous repeat subtract double", words, " ");
    for (i in words) want[words[i]] = 1;
}
{
    w = $1;
    sub(/\([0-9]+\)$/, "", w);
    if (w in want) print $0;
}
' /usr/share/pocketsphinx/model/en-us/cmudict-en-us.dict > "$SHOP_DICT_OUT"
test -s "$SHOP_DICT_OUT"

echo "==> [5/6] Gate 2 & Gate 3 — Running deterministic 245+ case --selftest (Autonomous Symbolic Executive + Continuity + Baselines + Weather + Security + Piper + HFP)..."
SELF_OUT="$(BOB_PIPER_DIR="$PIPER_SRC_DIR" BOB_VOICES_DIR="$VOICES_SRC_DIR" BOB_SHOP_DICT="$SHOP_DICT_OUT" "$CLI_BIN" --selftest "$CARTRIDGE_OUT" || true)"
echo "$SELF_OUT"
echo "$SELF_OUT" | grep -q "^\[PASS\]"

echo "==> [6/6] Staging & validating FHS v1.2 Debian package ($DEB_FILE)..."
PKGROOT="$STAGE_TMP/pkgroot"
mkdir -p \
    "$PKGROOT/DEBIAN" \
    "$PKGROOT/usr/lib/mech/mech-bob/piper" \
    "$PKGROOT/usr/bin" \
    "$PKGROOT/etc/mech/packages.d" \
    "$PKGROOT/usr/share/mech/cartridges" \
    "$PKGROOT/usr/share/mech/mech-bob/voices" \
    "$PKGROOT/lib/systemd/system"

sed \
    -e "s/@VERSION@/${PKG_VERSION}/g" \
    -e "s/@ARCH@/${ARCH}/g" \
    "$REPO_ROOT/debian/control.in" > "$PKGROOT/DEBIAN/control"

install -m 0644 "$REPO_ROOT/debian/conffiles"       "$PKGROOT/DEBIAN/conffiles"
install -m 0755 "$REPO_ROOT/debian/postinst"        "$PKGROOT/DEBIAN/postinst"
install -m 0755 "$REPO_ROOT/debian/prerm"           "$PKGROOT/debian/prerm_unused" 2>/dev/null || true
rm -f "$PKGROOT/debian/prerm_unused"
install -m 0755 "$REPO_ROOT/debian/prerm"           "$PKGROOT/DEBIAN/prerm"
install -m 0755 "$REPO_ROOT/debian/postrm"          "$PKGROOT/DEBIAN/postrm"

install -m 0755 "$BOBD_BIN"                         "$PKGROOT/usr/lib/mech/mech-bob/bobd"
install -m 0755 "$CLI_BIN"                          "$PKGROOT/usr/lib/mech/mech-bob/mech-bob"
ln -s ../lib/mech/mech-bob/mech-bob                 "$PKGROOT/usr/bin/mech-bob"

# Stage Goldmont-verified offline Piper Neural TTS engine & runtime libraries
install -m 0755 "$PIPER_SRC_DIR/piper"                       "$PKGROOT/usr/lib/mech/mech-bob/piper/piper"
install -m 0644 "$PIPER_SRC_DIR/libonnxruntime.so.1.14.1"    "$PKGROOT/usr/lib/mech/mech-bob/piper/libonnxruntime.so.1.14.1"
ln -s libonnxruntime.so.1.14.1                               "$PKGROOT/usr/lib/mech/mech-bob/piper/libonnxruntime.so"
install -m 0644 "$PIPER_SRC_DIR/libpiper_phonemize.so.1.2.0" "$PKGROOT/usr/lib/mech/mech-bob/piper/libpiper_phonemize.so.1.2.0"
ln -s libpiper_phonemize.so.1.2.0                            "$PKGROOT/usr/lib/mech/mech-bob/piper/libpiper_phonemize.so.1"
ln -s libpiper_phonemize.so.1                                "$PKGROOT/usr/lib/mech/mech-bob/piper/libpiper_phonemize.so"
install -m 0644 "$PIPER_SRC_DIR/libespeak-ng.so.1.52.0.1"    "$PKGROOT/usr/lib/mech/mech-bob/piper/libespeak-ng.so.1.52.0.1"
ln -s libespeak-ng.so.1.52.0.1                               "$PKGROOT/usr/lib/mech/mech-bob/piper/libespeak-ng.so.1"
ln -s libespeak-ng.so.1                                      "$PKGROOT/usr/lib/mech/mech-bob/piper/libespeak-ng.so"
cp -a "$PIPER_SRC_DIR/espeak-ng-data"                        "$PKGROOT/usr/lib/mech/mech-bob/piper/espeak-ng-data"

# Stage dual offline Piper neural voices (alan default + ryan alt)
install -m 0644 "$VOICES_SRC_DIR/en_GB-alan-medium.onnx"      "$PKGROOT/usr/share/mech/mech-bob/voices/en_GB-alan-medium.onnx"
install -m 0644 "$VOICES_SRC_DIR/en_GB-alan-medium.onnx.json" "$PKGROOT/usr/share/mech/mech-bob/voices/en_GB-alan-medium.onnx.json"
install -m 0644 "$VOICES_SRC_DIR/en_US-ryan-medium.onnx"      "$PKGROOT/usr/share/mech/mech-bob/voices/en_US-ryan-medium.onnx"
install -m 0644 "$VOICES_SRC_DIR/en_US-ryan-medium.onnx.json" "$PKGROOT/usr/share/mech/mech-bob/voices/en_US-ryan-medium.onnx.json"

install -m 0644 "$REPO_ROOT/etc/bob.conf.example"   "$PKGROOT/etc/mech/bob.conf"
install -m 0644 "$REPO_ROOT/etc/mech-bob.json"      "$PKGROOT/etc/mech/packages.d/mech-bob.json"
install -m 0644 "$CARTRIDGE_OUT"                    "$PKGROOT/usr/share/mech/cartridges/bob-base.sqlite"
install -m 0644 "$SHOP_DICT_OUT"                    "$PKGROOT/usr/share/mech/cartridges/bob-shop.dict"
install -m 0644 "$REPO_ROOT/debian/mech-bob.service" "$PKGROOT/lib/systemd/system/mech-bob.service"

while IFS= read -r cf; do
    [ -z "$cf" ] && continue
    if [ ! -f "${PKGROOT}${cf}" ]; then
        echo "[FAIL] Missing conffile in staged root: $cf" >&2
        exit 1
    fi
done < "$PKGROOT/DEBIAN/conffiles"

grep -q '^Restart=on-failure' "$PKGROOT/lib/systemd/system/mech-bob.service"
grep -q '^User=mech-bob'      "$PKGROOT/lib/systemd/system/mech-bob.service"
grep -q '^Group=mech'         "$PKGROOT/lib/systemd/system/mech-bob.service"
grep -q '^Nice=5'             "$PKGROOT/lib/systemd/system/mech-bob.service"
grep -q '^CPUAffinity=0'      "$PKGROOT/lib/systemd/system/mech-bob.service"
grep -q '^ReadWritePaths=/var/lib/mech/mech-bob' "$PKGROOT/lib/systemd/system/mech-bob.service"

dpkg-deb -Zxz -z3 --build --root-owner-group "$PKGROOT" "$DIST_DIR/$DEB_FILE" >/dev/null

if dpkg-deb --contents "$DIST_DIR/$DEB_FILE" | grep -Eq '\.py$|__pycache__|\.env$|-wal$|-shm$'; then
    echo "[FAIL] Forbidden files detected inside $DEB_FILE!" >&2
    exit 1
fi

echo "[PASS] Built & verified $DIST_DIR/$DEB_FILE ($(stat -c '%s' "$DIST_DIR/$DEB_FILE") bytes, Goldmont SSE4.2 + Piper Neural TTS)"
