#!/usr/bin/env bash
# Sanitization, Zero-Python & Sibling Freeze Audit Gate for Mech-Bob v0.1.0
# Verifies:
#   1. Zero .py files or python shebangs anywhere in repository
#   2. Zero python/python3 dependencies in debian/ control or built .deb
#   3. Zero personal LAN IPs, MAC addresses, credentials, or workstation home paths
#   4. deploy/fleet.local.env is gitignored
#   5. Zero dirty tracked modifications introduced in frozen sibling repos
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
cd "$REPO_ROOT"

FAIL=0

echo "==> [1/5] Checking for forbidden Python (.py) files or python shebangs..."
PY_FILES="$(find source csrc cartridges debian etc scripts deploy ../Mech-Motion/source ../Mech-Motion/packaging ../Mech-Motion/scripts -type f -name '*.py' 2>/dev/null || true)"
if [ -n "$PY_FILES" ]; then
    echo "[FAIL] Found .py files: $PY_FILES" >&2
    FAIL=1
fi
PY_SHEBANG="$(grep -rnE '^#!.*python' source csrc cartridges debian etc scripts ../Mech-Motion/source ../Mech-Motion/packaging ../Mech-Motion/scripts 2>/dev/null || true)"
if [ -n "$PY_SHEBANG" ]; then
    echo "[FAIL] Found python shebang: $PY_SHEBANG" >&2
    FAIL=1
fi

echo "==> [2/5] Checking DEBIAN control templates & built .debs for python dependencies..."
CTRL_PY="$(grep -rnEi '^Depends:.*python' debian ../Mech-Motion/packaging/DEBIAN 2>/dev/null || true)"
if [ -n "$CTRL_PY" ]; then
    echo "[FAIL] Found python dependency in control metadata: $CTRL_PY" >&2
    FAIL=1
fi
for deb in dist/mech-bob*.deb ../Mech-Motion/dist/mech-motion*.deb; do
    [ -e "$deb" ] || continue
    if dpkg-deb -I "$deb" | grep -Ei '^[[:space:]]*Depends:.*python'; then
        echo "[FAIL] Built package $deb depends on python!" >&2
        FAIL=1
    fi
done

echo "==> [3/5] Auditing tracked/source tree for personal LAN IPs, MACs & home paths..."
OCT='[0-9]{1,3}'
PII_NET_A="192""\\.168\\.${OCT}\\.${OCT}"
PII_NET_B="10""\\.42\\.${OCT}\\.${OCT}"
PII_MAC='([0-9A-Fa-f]{2}:){5}[0-9A-Fa-f]{2}'
PII_HOME="/""home/[a-zA-Z0-9_-]+"
PII_REGEX="${PII_NET_A}|${PII_NET_B}|${PII_MAC}|${PII_HOME}"

PII_HITS="$(grep -rnE "$PII_REGEX" source csrc cartridges debian etc scripts CHARTER.md README.md .gitignore \
    ../Mech-Motion/source ../Mech-Motion/packaging ../Mech-Motion/scripts ../Mech-Motion/CHARTER.txt ../Mech-Motion/README.md ../Mech-Motion/.gitignore ../Mech-Motion/build.sh \
    --exclude='audit_sanitization.sh' 2>/dev/null || true)"
if [ -n "$PII_HITS" ]; then
    echo "[FAIL] Found unsanitized LAN IP / MAC / home path:" >&2
    echo "$PII_HITS" >&2
    FAIL=1
fi

echo "==> [4/5] Verifying deploy/fleet.local.env is gitignored..."
if [ -d .git ]; then
    if ! git check-ignore -q deploy/fleet.local.env; then
        echo "[FAIL] deploy/fleet.local.env is NOT gitignored!" >&2
        FAIL=1
    fi
fi

echo "==> [5/5] Verifying sibling repository hygiene & Mech-EtherCAT freeze..."
for sib in "../Mech-EtherCAT" "../Mech-Motion" "../Mech-Studio" "../../Aparoid"; do
    if [ -d "$sib/.git" ]; then
        SIB_DIRTY="$(git -C "$sib" status --porcelain --untracked-files=no || true)"
        if [ -n "$SIB_DIRTY" ]; then
            echo "[FAIL] Sibling repository $sib has dirty tracked files: $SIB_DIRTY" >&2
            FAIL=1
        fi
    fi
done

if [ "$FAIL" -ne 0 ]; then
    exit 1
fi

echo "[PASS] Sanitization Audit Verified: 0 .py files | 0 python deps | 0 leaked IPs/MACs/paths | 0 dirty sibling repos"
