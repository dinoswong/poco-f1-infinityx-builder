#!/usr/bin/env bash
# VINTF fix for Run #27 frontier (see workflow Configure step history):
# target-level 6->7 + optional bluetooth.audio/contexthub/light matrix entries.
# Env: BUILD_DIR (required), IS_RO_OFFLOAD (1 = bind-mount via patches-src).
set -euo pipefail
: "${BUILD_DIR:?BUILD_DIR required}"
bind_patches_src_file() {
  local rel="$1"
  if [ "${IS_RO_OFFLOAD:-0}" -eq 1 ]; then
    local dst="/build/patches-src/$rel"
    mkdir -p "$(dirname "$dst")"
    cp -a "$BUILD_DIR/$rel" "$dst"
    chmod u+w "$dst"
    sudo mount --bind "$dst" "$BUILD_DIR/$rel"
  fi
}

# Patch VINTF compatibility (Run #27 frontier failure):
# check_vintf_compatible INCOMPATIBLE at 1482/3720: device manifest
# target-level=6 but framework ships no FCM 6 matrix (7/8/202404+),
# and bluetooth.audio@2.1 / contexthub@1.0 / light@2.0 instances
# are absent from every FCM>=6 matrix. Bump target-level 6->7 (oldest
# shipped) AND add the three HALs as optional entries to the device
# framework compatibility matrix (manifest/services untouched, no
# runtime change). Edits via /build/patches-src, PHASE1_KEY valid;
# touch to now so ninja reruns vintf checks vs restored out/.
echo "=== VINTF diagnostics (Run #27 frontier) ==="
grep -rn 'target-level' "$BUILD_DIR/device/xiaomi" --include='manifest*.xml' 2>/dev/null | head -n 40 || true
grep -rn 'DEVICE_MANIFEST_FILE\|DEVICE_FRAMEWORK_COMPATIBILITY_MATRIX_FILE' "$BUILD_DIR/device/xiaomi" --include='BoardConfig*.mk' 2>/dev/null | head -n 40 || true
vintf_manifests="$(grep -rl 'target-level="6"' "$BUILD_DIR/device/xiaomi" --include='manifest*.xml' 2>/dev/null || true)"
if [ -z "$vintf_manifests" ]; then
  if grep -rq 'target-level="7"' "$BUILD_DIR/device/xiaomi" --include='manifest*.xml' 2>/dev/null; then
    echo "Device manifest already target-level=7; skipping bump"
  else
    echo "::error::VINTF fix: no device manifest with target-level 6 or 7 found under device/xiaomi"
    exit 1
  fi
else
  while IFS= read -r vintf_file; do
    [ -n "$vintf_file" ] || continue
    vintf_rel="${vintf_file#"$BUILD_DIR/"}"
    bind_patches_src_file "$vintf_rel"
    python3 - "$vintf_file" <<'PY'
import sys
p = sys.argv[1]
s = open(p).read()
assert 'target-level="6"' in s, "target-level=6 not found"
open(p, "w").write(s.replace('target-level="6"', 'target-level="7"'))
print("target-level 6 -> 7")
PY
    touch "$vintf_file"
    echo "Patched $vintf_rel: target-level 6 -> 7"
  done <<< "$vintf_manifests"
fi
# Locate device framework compatibility matrix: BoardConfig value
# first, then filename search under device/xiaomi, then Lineage
# product matrix fallback. Never invent a BoardConfig variable.
vintf_matrix=""
vintf_bc_vals="$(grep -rh 'DEVICE_FRAMEWORK_COMPATIBILITY_MATRIX_FILE' "$BUILD_DIR/device/xiaomi" --include='BoardConfig*.mk' 2>/dev/null | grep -oE '[A-Za-z0-9_./$(){}-]+\.xml' || true)"
for vintf_cand in $vintf_bc_vals; do
  vintf_try="${vintf_cand##*)/}"
  vintf_try="${vintf_try#./}"
  if [ -f "$BUILD_DIR/$vintf_try" ]; then vintf_matrix="$BUILD_DIR/$vintf_try"; break; fi
  vintf_found="$(find "$BUILD_DIR/device/xiaomi" -name "$(basename "$vintf_try")" -type f 2>/dev/null | head -n 1)"
  if [ -n "$vintf_found" ]; then vintf_matrix="$vintf_found"; break; fi
done
if [ -z "$vintf_matrix" ]; then
  vintf_matrix="$(find "$BUILD_DIR/device/xiaomi" -iname '*compatibility_matrix*.xml' -type f 2>/dev/null | head -n 1)"
fi
if [ -z "$vintf_matrix" ]; then
  for vintf_root in vendor/lineage device/lineage vendor/infinity; do
    if [ -d "$BUILD_DIR/$vintf_root" ]; then
      vintf_matrix="$(find "$BUILD_DIR/$vintf_root" -iname '*compatibility_matrix*.xml' -type f 2>/dev/null | head -n 1)"
      [ -n "$vintf_matrix" ] && break
    fi
  done
fi
if [ -z "$vintf_matrix" ] || [ ! -f "$vintf_matrix" ]; then
  echo "::error::VINTF fix: no device/Lineage compatibility matrix file found"
  exit 1
fi
vintf_matrix_rel="${vintf_matrix#"$BUILD_DIR/"}"
echo "VINTF matrix file: $vintf_matrix_rel"
grep -n 'bluetooth.audio\|contexthub\|hardware.light' "$vintf_matrix" || true
bind_patches_src_file "$vintf_matrix_rel"
python3 - "$vintf_matrix" <<'PY'
import sys
p = sys.argv[1]
s = open(p).read()
entries = [
    ("android.hardware.bluetooth.audio", "2.1", "IBluetoothAudioProvidersFactory", "default"),
    ("android.hardware.contexthub", "1.0", "IContexthub", "default"),
    ("android.hardware.light", "2.0", "ILight", "default"),
]
add = ""
for name, ver, iface, inst in entries:
    if name in s:
        print(f"{name} already in matrix; skipping")
        continue
    add += (
        f'    <hal format="hidl" optional="true">\n'
        f'        <name>{name}</name>\n'
        f'        <version>{ver}</version>\n'
        f'        <interface>\n'
        f'            <name>{iface}</name>\n'
        f'            <instance>{inst}</instance>\n'
        f'        </interface>\n'
        f'    </hal>\n'
    )
    print(f"adding optional {name}@{ver}::{iface}/{inst}")
if add:
    assert "</compatibility-matrix>" in s, "matrix closing tag not found"
    s = s.replace("</compatibility-matrix>", add + "</compatibility-matrix>", 1)
    open(p, "w").write(s)
PY
touch "$vintf_matrix"
echo "Patched $vintf_matrix_rel: optional bluetooth.audio/contexthub/light entries"
grep -rn 'target-level' "$BUILD_DIR/device/xiaomi" --include='manifest*.xml' 2>/dev/null | head -n 20 || true
grep -n 'bluetooth.audio\|contexthub\|hardware.light' "$vintf_matrix" || true
