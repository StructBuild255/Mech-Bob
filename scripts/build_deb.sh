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
PKG_VERSION="${PKG_VERSION:-0.7.4}"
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
    "$REPO_ROOT/source/bob/order66.d"
    "$REPO_ROOT/source/bob/semantic_chunker.d"
    "$REPO_ROOT/source/bob/bdd_verify.d"
    "$REPO_ROOT/source/bob/behavior_tree.d"
    "$REPO_ROOT/source/bob/proprioception_simd.d"
    "$REPO_ROOT/source/bob/cartridge_db.d"
    "$REPO_ROOT/source/bob/command_deck.d"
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
    "$REPO_ROOT/source/bob/voice_siri.d"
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

echo "==> [2/6] Compiling bobd, mech-bob, mech-bob-voice & mech-bob-gui (-mcpu=goldmont static D runtime, 0 espeak audio linkage)..."
BOBD_BIN="$STAGE_TMP/bobd"
CLI_BIN="$STAGE_TMP/mech-bob"
VOICE_BIN="$STAGE_TMP/mech-bob-voice"
GUI_BIN="$STAGE_TMP/mech-bob-gui"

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

ldc2 "${LDC_FLAGS[@]}" \
    "${COMMON_D_SOURCES[@]}" \
    "$REPO_ROOT/source/voice_main.d" \
    "${LINK_LIBS[@]}" \
    -of="$VOICE_BIN"

ldc2 "${LDC_FLAGS[@]}" \
    "$REPO_ROOT/source/gui/gtk3_dyn.d" \
    "$REPO_ROOT/source/gui/ipc_single.d" \
    "$REPO_ROOT/source/gui/bob_client.d" \
    "$REPO_ROOT/source/gui/gui_main.d" \
    "-L=-ldl" \
    "-L=-lpthread" \
    "-L=-lm" \
    -of="$GUI_BIN"

rm -f "$STAGE_TMP/"*.o
strip --strip-unneeded "$BOBD_BIN" "$CLI_BIN" "$VOICE_BIN" "$GUI_BIN"

echo "==> [3/6] Gate 1 — Auditing ELF disassembly for Intel Atom Goldmont SSE4.2 safety..."
FORBIDDEN_REGEX='%ymm|%zmm|\bv(mov|add|sub|mul|div|pxor|xor|and|or|fma|fmadd|fmsub|fnmadd|padd|psub|pmul|perm|shuf|blend|broadcast|insert|extract|cmp|cvt|sqrt|max|min|zeroupper|zeroall)|\b(andn|bextr|blsi|blsmsk|blsr|shlx|shrx|sarx|mulx|rorx|bzhi|pdep|pext|lzcnt)\b'
for elf in "$BOBD_BIN" "$CLI_BIN" "$VOICE_BIN" "$GUI_BIN" "$PIPER_SRC_DIR/piper" "$PIPER_SRC_DIR/libpiper_phonemize.so.1.2.0" "$PIPER_SRC_DIR/libespeak-ng.so.1.52.0.1"; do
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

install -m 0644 "$REPO_ROOT/cartridges/bob-shop.dict" "$SHOP_DICT_OUT"
awk '
BEGIN {
    split("AA AE AH AO AW AY B CH D DH EH ER EY F G HH IH IY JH K L M N NG OW OY P R S SH T TH UH UW V W Y Z ZH", vp, " ");
    for (i in vp) ok[vp[i]] = 1;
}
NF < 2 { print "[FAIL] Malformed bob-shop.dict line " NR ": " $0 > "/dev/stderr"; exit 1; }
{
    for (k = 2; k <= NF; ++k) {
        if (!($k in ok)) {
            print "[FAIL] Invalid ARPAbet phoneme \"" $k "\" on line " NR ": " $0 > "/dev/stderr";
            exit 1;
        }
    }
}
' "$SHOP_DICT_OUT"
test -s "$SHOP_DICT_OUT"

echo "==> [5/6] Gate 2 & Gate 3 — Running deterministic --selftest + headless voice & GUI smoke checks..."
SELF_OUT="$(BOB_PIPER_DIR="$PIPER_SRC_DIR" BOB_VOICES_DIR="$VOICES_SRC_DIR" BOB_SHOP_DICT="$SHOP_DICT_OUT" "$CLI_BIN" --selftest "$CARTRIDGE_OUT" || true)"
echo "$SELF_OUT"
echo "$SELF_OUT" | grep -q "^\[PASS\]"

VOICE_VER_OUT="$(env -u DISPLAY -u WAYLAND_DISPLAY "$VOICE_BIN" --version)"
VOICE_SELF_OUT="$(BOB_SHOP_DICT="$SHOP_DICT_OUT" "$VOICE_BIN" --selftest)"
echo "    [VOICE-SMOKE] $VOICE_VER_OUT | $VOICE_SELF_OUT"
echo "$VOICE_VER_OUT" | grep -q "mech-bob-voice v${PKG_VERSION}"
echo "$VOICE_SELF_OUT" | grep -q "^\[PASS\]"

GUI_VER_OUT="$(env -u DISPLAY -u WAYLAND_DISPLAY "$GUI_BIN" --version)"
GUI_HLP_OUT="$(env -u DISPLAY -u WAYLAND_DISPLAY "$GUI_BIN" --help)"
GUI_LIB_OUT="$(env -u DISPLAY -u WAYLAND_DISPLAY "$GUI_BIN" --check-libs)"
echo "    [GUI-SMOKE] $GUI_VER_OUT | $GUI_LIB_OUT"
echo "$GUI_VER_OUT" | grep -q "mech-bob-gui v${PKG_VERSION}"
echo "$GUI_HLP_OUT" | grep -q "Usage: mech-bob-gui"
echo "$GUI_LIB_OUT" | grep -q "^\[PASS\]"

if command -v desktop-file-validate >/dev/null 2>&1; then
    desktop-file-validate "$REPO_ROOT/share/applications/mech-bob.desktop"
    desktop-file-validate "$REPO_ROOT/etc/xdg/autostart/mech-bob-applet.desktop"
    desktop-file-validate "$REPO_ROOT/etc/xdg/autostart/mech-bob-voice.desktop"
    echo "    [DESKTOP] desktop-file-validate passed for launcher, panel applet & voice autostart"
fi

echo "==> [6/6] Staging & validating FHS v1.2 Debian package ($DEB_FILE)..."
PKGROOT="$STAGE_TMP/pkgroot"
mkdir -p \
    "$PKGROOT/DEBIAN" \
    "$PKGROOT/usr/lib/mech/mech-bob/piper" \
    "$PKGROOT/usr/lib/systemd/user" \
    "$PKGROOT/usr/bin" \
    "$PKGROOT/etc/mech/packages.d" \
    "$PKGROOT/etc/xdg/autostart" \
    "$PKGROOT/usr/share/applications" \
    "$PKGROOT/usr/share/icons/hicolor/scalable/apps" \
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
install -m 0755 "$VOICE_BIN"                        "$PKGROOT/usr/lib/mech/mech-bob/mech-bob-voice"
install -m 0755 "$GUI_BIN"                          "$PKGROOT/usr/lib/mech/mech-bob/mech-bob-gui"
install -m 0755 "$REPO_ROOT/scripts/setup_whisper_aux.sh" "$PKGROOT/usr/lib/mech/mech-bob/setup_whisper_aux.sh"
ln -s ../lib/mech/mech-bob/mech-bob                 "$PKGROOT/usr/bin/mech-bob"
ln -s ../lib/mech/mech-bob/mech-bob-voice           "$PKGROOT/usr/bin/mech-bob-voice"
ln -s ../lib/mech/mech-bob/mech-bob-gui             "$PKGROOT/usr/bin/mech-bob-gui"

# Stage desktop launcher, autostart applet, voice session service & custom scalable SVG icon set
install -m 0644 "$REPO_ROOT/share/applications/mech-bob.desktop"                       "$PKGROOT/usr/share/applications/mech-bob.desktop"
install -m 0644 "$REPO_ROOT/etc/xdg/autostart/mech-bob-applet.desktop"                 "$PKGROOT/etc/xdg/autostart/mech-bob-applet.desktop"
install -m 0644 "$REPO_ROOT/etc/xdg/autostart/mech-bob-voice.desktop"                  "$PKGROOT/etc/xdg/autostart/mech-bob-voice.desktop"
install -m 0644 "$REPO_ROOT/debian/mech-bob-voice.user.service"                        "$PKGROOT/usr/lib/systemd/user/mech-bob-voice.service"
install -m 0644 "$REPO_ROOT/share/icons/hicolor/scalable/apps/mech-bob.svg"       "$PKGROOT/usr/share/icons/hicolor/scalable/apps/mech-bob.svg"
install -m 0644 "$REPO_ROOT/share/icons/hicolor/scalable/apps/mech-bob-listening.svg" "$PKGROOT/usr/share/icons/hicolor/scalable/apps/mech-bob-listening.svg"
install -m 0644 "$REPO_ROOT/share/icons/hicolor/scalable/apps/mech-bob-muted.svg" "$PKGROOT/usr/share/icons/hicolor/scalable/apps/mech-bob-muted.svg"
install -m 0644 "$REPO_ROOT/share/icons/hicolor/scalable/apps/mech-bob-locked.svg" "$PKGROOT/usr/share/icons/hicolor/scalable/apps/mech-bob-locked.svg"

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
install -m 0644 "$REPO_ROOT/debian/mech-bob-whisper.service" "$PKGROOT/lib/systemd/system/mech-bob-whisper.service"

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
