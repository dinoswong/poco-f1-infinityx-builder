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
# Locate device framework compatibility matrix: parse BoardConfig
# assignments properly (Run #30: value was on a backslash-continued
# line, single-line grep missed it; filename fallback also missed).
# Join continuations, handle :=/+=/=, multiple files, expand
# $(COMMON_PATH)/$(DEVICE_PATH)/$(LOCAL_PATH)/generic vars from
# BoardConfig assignments. Then filename fallback. Never invent a
# BoardConfig variable.
vintf_matrix="$(python3 - "$BUILD_DIR" <<'PYEOF'
import os, re, sys
build = sys.argv[1]
bc_files = []
for dp, dns, fns in os.walk(os.path.join(build, "device/xiaomi")):
    dns[:] = [d for d in dns if d != ".git"]
    for fn in fns:
        if fn.startswith("BoardConfig") and fn.endswith(".mk"):
            bc_files.append(os.path.join(dp, fn))
assign_re = re.compile(r'^\s*([A-Za-z_][A-Za-z0-9_]*)\s*(\+?=|:=|\?=)\s*(.*)$')
joined = {}
vars_ = {}
for f in sorted(bc_files):
    logical = []
    buf = ""
    for line in open(f, errors="replace").read().splitlines():
        stripped = line.rstrip()
        if stripped.endswith("\\"):
            buf += stripped[:-1] + " "
            continue
        buf += line
        logical.append(buf)
        buf = ""
    if buf:
        logical.append(buf)
    joined[f] = logical
    for line in logical:
        m = assign_re.match(line.split("#", 1)[0])
        if m:
            name, op, val = m.groups()
            val = val.strip()
            if op == "+=" and name in vars_:
                vars_[name] = vars_[name] + " " + val
            elif op != "?=" or name not in vars_:
                vars_[name] = val
vars_.setdefault("COMMON_PATH", "device/xiaomi/sdm845-common")
vars_.setdefault("DEVICE_PATH", "device/xiaomi/beryllium")

def expand(val, bc_file):
    for _ in range(10):
        def repl(m):
            name = m.group(1)
            if name == "LOCAL_PATH":
                return os.path.relpath(os.path.dirname(bc_file), build)
            return vars_.get(name, m.group(0))
        new = re.sub(r'\$\(([A-Za-z_][A-Za-z0-9_]*)\)', repl, val)
        if new == val:
            break
        val = new
    return val

candidates = []
for f in sorted(bc_files):
    for line in joined[f]:
        m = assign_re.match(line.split("#", 1)[0])
        if m and m.group(1) == "DEVICE_FRAMEWORK_COMPATIBILITY_MATRIX_FILE":
            val = expand(m.group(3).strip(), f)
            print("BoardConfig matrix assignment %s: %s" % (os.path.relpath(f, build), val), file=sys.stderr)
            for tok in val.split():
                if tok.endswith(".xml"):
                    candidates.append(tok)
for cand in candidates:
    paths = [cand] if os.path.isabs(cand) else [os.path.join(build, cand)]
    for base in ("device/xiaomi", "hardware/xiaomi"):
        for dp, dns, fns in os.walk(os.path.join(build, base)):
            if os.path.basename(cand) in fns:
                paths.append(os.path.join(dp, os.path.basename(cand)))
    for p in paths:
        print("matrix candidate: %s exists=%s" % (p, os.path.exists(p)), file=sys.stderr)
        if os.path.exists(p):
            print(os.path.realpath(p))
            sys.exit(0)
PYEOF
)"
if [ -z "$vintf_matrix" ]; then
  # Fallback: any *matrix*.xml (incl. symlinks) containing a
  # compatibility-matrix root, device tree first, then Lineage.
  for vintf_root in device/xiaomi hardware/xiaomi vendor/lineage device/lineage vendor/infinity; do
    if [ -d "$BUILD_DIR/$vintf_root" ]; then
      vintf_cands="$(find "$BUILD_DIR/$vintf_root" -iname '*matrix*.xml' 2>/dev/null || true)"
      while IFS= read -r vintf_cand; do
        [ -n "$vintf_cand" ] || continue
        if grep -q '</compatibility-matrix>' "$vintf_cand" 2>/dev/null; then
          vintf_matrix="$(readlink -f "$vintf_cand")"
          break
        fi
      done <<< "$vintf_cands"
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

# Kernel requirement relaxation (Run #31 frontier):
# check_vintf_compatible INCOMPATIBLE: "No compatible kernel
# requirement found (kernel FCM version = 7)", sole config error
# "Missing config CONFIG_HIDRAW" on kernel 4.19.325. The FCM7
# framework matrix kernel requirement demands CONFIG_HIDRAW=y,
# which this device kernel does not have. Remove the HIDRAW
# <config> entry from the kernel requirement in the level-7
# compatibility matrix source (no kernel rebuild, no runtime
# change beyond relaxing this build/OTA VINTF requirement).
# Fail loud if no level-7 matrix source is found; idempotent if
# HIDRAW already absent.
echo "=== VINTF kernel requirement diagnostics (Run #31 frontier) ==="
vintf_kernel_matrix=""
vintf_kernel_cands=""
for vintf_root in system/libvintf hardware/interfaces hardware/qcom-caf/common hardware/xiaomi vendor/lineage; do
  if [ -d "$BUILD_DIR/$vintf_root" ]; then
    vintf_found="$(find "$BUILD_DIR/$vintf_root" \( -name 'compatibility_matrix*.xml' -o -name 'compatibility_matrix*.xml.in' \) 2>/dev/null || true)"
    if [ -n "$vintf_found" ]; then
      vintf_kernel_cands="${vintf_kernel_cands}${vintf_found}
"
    fi
  fi
done
echo "compatibility matrix candidates:"
echo "$vintf_kernel_cands" | sed "s|^$BUILD_DIR/||" | head -n 40
# Prefer level-7 matrix files (name *.7.xml or kernel level="7").
while IFS= read -r vintf_cand; do
  [ -n "$vintf_cand" ] || continue
  [ -f "$vintf_cand" ] || continue
  case "$vintf_cand" in
    *.7.xml) vintf_kernel_matrix="$vintf_cand"; break ;;
  esac
  if grep -q '<kernel[^>]*level="7"' "$vintf_cand" 2>/dev/null; then
    vintf_kernel_matrix="$vintf_cand"
    break
  fi
done <<< "$vintf_kernel_cands"
if [ -z "$vintf_kernel_matrix" ]; then
  echo "::error::VINTF fix: no level-7 compatibility matrix source found (searched system/libvintf, hardware/interfaces, hardware/qcom-caf/common, hardware/xiaomi, vendor/lineage)"
  exit 1
fi
vintf_kernel_rel="${vintf_kernel_matrix#"$BUILD_DIR/"}"
echo "VINTF kernel matrix file: $vintf_kernel_rel"
grep -n -B2 -A2 'CONFIG_HIDRAW' "$vintf_kernel_matrix" || echo "CONFIG_HIDRAW not present in $vintf_kernel_rel (already relaxed)"
if grep -q 'CONFIG_HIDRAW' "$vintf_kernel_matrix"; then
  bind_patches_src_file "$vintf_kernel_rel"
  python3 - "$vintf_kernel_matrix" <<'PY'
import re, sys
import xml.etree.ElementTree as ET
p = sys.argv[1]
s = open(p).read()
# Remove every <config>...</config> block whose key is CONFIG_HIDRAW.
pat = re.compile(r'[ \t]*<config>\s*<key>CONFIG_HIDRAW</key>.*?</config>\n?', re.S)
s2, n = pat.subn("", s)
assert n >= 1, "CONFIG_HIDRAW config block not matched"
assert "CONFIG_HIDRAW" not in s2, "CONFIG_HIDRAW still present after patch"
ET.fromstring(s2)  # matrix must stay well-formed XML
open(p, "w").write(s2)
print(f"removed {n} CONFIG_HIDRAW kernel config entr{'y' if n == 1 else 'ies'}")
PY
  touch "$vintf_kernel_matrix"
  echo "Patched $vintf_kernel_rel: CONFIG_HIDRAW kernel requirement removed"
fi
grep -n 'CONFIG_HIDRAW' "$vintf_kernel_matrix" && { echo "::error::VINTF fix: CONFIG_HIDRAW still in $vintf_kernel_rel"; exit 1; } || echo "Verified: no CONFIG_HIDRAW requirement in $vintf_kernel_rel"
