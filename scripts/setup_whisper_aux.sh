#!/usr/bin/env bash
# Optional AVX2 whisper.cpp Local Ear Provisioner for Mech-Bob v0.7.0+ Magistrate Hosts
# Compiles upstream whisper-server locally on AVX2-capable x86_64 tablets/workstations
# into /var/lib/mech/mech-bob/whisper/ bound strictly to 127.0.0.1:12088, while keeping
# Goldmont PocketSphinx Gear-0 active for sub-20ms STOP / HALT / ORDER 66 interrupts.
set -euo pipefail
umask 022

WHISPER_ROOT="${WHISPER_ROOT:-/var/lib/mech/mech-bob/whisper}"
WHISPER_MODEL_NAME="${WHISPER_MODEL_NAME:-ggml-base.en.bin}"
WHISPER_PORT="${WHISPER_PORT:-12088}"
BOB_CONF="${BOB_CONF:-/etc/mech/bob.conf}"

if [ "${1:-}" = "--help" ] || [ "${1:-}" = "-h" ]; then
    echo "Usage: setup_whisper_aux.sh [--check-only]"
    echo "  Provisions a local 127.0.0.1:${WHISPER_PORT} AVX2 whisper.cpp worker in ${WHISPER_ROOT}."
    exit 0
fi

echo "==> [1/4] Verifying host CPU AVX2 capability..."
if ! grep -qw "avx2" /proc/cpuinfo; then
    echo "[SKIP] Host CPU does not advertise AVX2; keeping lightweight Goldmont PocketSphinx 3-Gear ASR only." >&2
    exit 2
fi
echo "    [OK] AVX2 confirmed on host CPU."

if [ "${1:-}" = "--check-only" ]; then
    exit 0
fi

for tool in git cmake g++ curl; do
    if ! command -v "$tool" >/dev/null 2>&1; then
        echo "[FAIL] Missing required build tool '$tool' (sudo apt-get install -y git cmake build-essential curl)" >&2
        exit 1
    fi
done

mkdir -p "$WHISPER_ROOT/models"
SRC_DIR="$WHISPER_ROOT/whisper.cpp"

echo "==> [2/4] Fetching & building whisper.cpp (whisper-server with AVX2 + FMA)..."
if [ ! -d "$SRC_DIR/.git" ]; then
    git clone --depth 1 https://github.com/ggerganov/whisper.cpp.git "$SRC_DIR"
fi

cmake -S "$SRC_DIR" -B "$SRC_DIR/build" \
    -DCMAKE_BUILD_TYPE=Release \
    -DGGML_AVX2=ON \
    -DGGML_FMA=ON \
    -DWHISPER_BUILD_SERVER=ON \
    -DWHISPER_BUILD_EXAMPLES=ON
cmake --build "$SRC_DIR/build" --config Release -j"$(nproc)"

SERVER_BIN=""
for cand in "$SRC_DIR/build/bin/whisper-server" "$SRC_DIR/build/bin/server"; do
    if [ -x "$cand" ]; then
        SERVER_BIN="$cand"
        break
    fi
done
if [ -z "$SERVER_BIN" ]; then
    echo "[FAIL] whisper-server binary not produced under $SRC_DIR/build/bin" >&2
    exit 1
fi
install -m 0755 "$SERVER_BIN" "$WHISPER_ROOT/whisper-server"

echo "==> [3/4] Ensuring offline quantized English acoustic model ($WHISPER_MODEL_NAME)..."
MODEL_PATH="$WHISPER_ROOT/models/$WHISPER_MODEL_NAME"
if [ ! -s "$MODEL_PATH" ]; then
    curl -fSL -o "$MODEL_PATH" \
        "https://huggingface.co/ggerganov/whisper.cpp/resolve/main/${WHISPER_MODEL_NAME}"
fi

# Generate dynamic launcher script seeded from bob.db vocabulary (`mech-bob --whisper-prompt`)
cat > "$WHISPER_ROOT/run-whisper-aux.sh" <<EOF
#!/usr/bin/env bash
set -euo pipefail
PROMPT_TEXT="Mech-Bob, Mech-Studio, Order 66, backstop, miter clamp, sixteenth."
if [ -x /usr/bin/mech-bob ]; then
    PROMPT_TEXT="\$(/usr/bin/mech-bob --whisper-prompt 2>/dev/null || echo "\$PROMPT_TEXT")"
fi
exec "$WHISPER_ROOT/whisper-server" \\
    --host 127.0.0.1 \\
    --port "${WHISPER_PORT}" \\
    --model "$MODEL_PATH" \\
    --threads 4 \\
    --prompt "\$PROMPT_TEXT"
EOF
chmod 0755 "$WHISPER_ROOT/run-whisper-aux.sh"

if id -u mech-bob >/dev/null 2>&1; then
    chown -R mech-bob:mech "$WHISPER_ROOT" 2>/dev/null || true
fi

echo "==> [4/4] Wiring MECH_WHISPER_AUX_URL=http://127.0.0.1:${WHISPER_PORT}/inference in ${BOB_CONF}..."
if [ -w "$BOB_CONF" ]; then
    if grep -q '^MECH_WHISPER_AUX_URL=' "$BOB_CONF"; then
        sed -i "s|^MECH_WHISPER_AUX_URL=.*|MECH_WHISPER_AUX_URL=http://127.0.0.1:${WHISPER_PORT}/inference|" "$BOB_CONF"
    else
        printf '\n# Local AVX2 whisper.cpp inference endpoint (PocketSphinx Gear-0 stays active for <20ms STOP/HALT/ORDER_66)\nMECH_WHISPER_AUX_URL=http://127.0.0.1:%s/inference\n' "${WHISPER_PORT}" >> "$BOB_CONF"
    fi
fi

echo "[PASS] Provisioned AVX2 whisper-server at $WHISPER_ROOT/whisper-server (127.0.0.1:${WHISPER_PORT})."
echo "       Enable with: sudo systemctl enable --now mech-bob-whisper.service && sudo systemctl restart mech-bob.service"
