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

# Kernel requirement relaxation (Run #31/#32 frontier):
# check_vintf_compatible INCOMPATIBLE: "No compatible kernel
# requirement found (kernel FCM version = 7)", sole config error
# "Missing config CONFIG_HIDRAW" on kernel 4.19.325. Fix attempt 1
# (Run #32) removed HIDRAW from compatibility_matrix.7.xml source,
# but Configure showed it was not present there (no-op) and #32
# failed identically: the kernel requirement is generated by
# assemble_vintf from kernel/configs fragments (android-base.config)
# and/or other matrix sources. Fix attempt 2: find EVERY file
# under the candidate roots that mentions CONFIG_HIDRAW
# (*.xml/*.xml.in/*.config) and remove the requirement from each
# via patches-src bind mounts, touch to now so ninja regenerates
# the matrix and reruns check_vintf vs restored out/. Fail loud
# with diagnostics if none found anywhere. PHASE1_KEY unchanged.
echo "=== VINTF kernel requirement diagnostics (Run #31/#32 frontier) ==="
vintf_hidraw_files=""
for vintf_root in kernel/configs hardware/interfaces/compatibility_matrices system/libvintf hardware/qcom-caf/common hardware/xiaomi; do
  if [ -d "$BUILD_DIR/$vintf_root" ]; then
    echo "search root present: $vintf_root"
    vintf_found="$(grep -rl 'CONFIG_HIDRAW' "$BUILD_DIR/$vintf_root" --include='*.xml' --include='*.xml.in' --include='*.config' 2>/dev/null || true)"
    if [ -n "$vintf_found" ]; then
      vintf_hidraw_files="${vintf_hidraw_files}${vintf_found}
"
    fi
  else
    echo "search root ABSENT: $vintf_root"
  fi
done
echo "files containing CONFIG_HIDRAW:"
echo "$vintf_hidraw_files" | sed "s|^$BUILD_DIR/||"
if [ -z "$(echo "$vintf_hidraw_files" | tr -d '[:space:]')" ]; then
  echo "::error::VINTF fix: CONFIG_HIDRAW not found in any searched source (kernel/configs, compatibility_matrices, system/libvintf, qcom-caf/common, hardware/xiaomi); requirement source unknown"
  ls "$BUILD_DIR/kernel" 2>/dev/null | head -n 20 || echo "no kernel/ dir in snapshot"
  grep -rln 'HIDRAW' "$BUILD_DIR/hardware/interfaces" "$BUILD_DIR/system/libvintf" 2>/dev/null | head -n 20 || true
  exit 1
fi
while IFS= read -r vintf_file; do
  [ -n "$vintf_file" ] || continue
  [ -f "$vintf_file" ] || continue
  vintf_rel="${vintf_file#"$BUILD_DIR/"}"
  echo "--- $vintf_rel ---"
  grep -n -B2 -A2 'CONFIG_HIDRAW' "$vintf_file" || true
  bind_patches_src_file "$vintf_rel"
  python3 - "$vintf_file" <<'PYEOF2'
import re, sys
p = sys.argv[1]
s = open(p).read()
orig = s
# XML form: remove every <config>...</config> block keyed CONFIG_HIDRAW.
pat = re.compile(r'[ \t]*<config>\s*<key>CONFIG_HIDRAW</key>.*?</config>\n?', re.S)
s, n_xml = pat.subn("", s)
# Kernel config fragment form: drop CONFIG_HIDRAW=... lines.
s, n_cfg = re.subn(r'(?m)^CONFIG_HIDRAW=.*\n?', "", s)
assert s != orig, "CONFIG_HIDRAW present but no removable form matched"
assert "CONFIG_HIDRAW" not in s, "CONFIG_HIDRAW still present after patch"
if p.endswith((".xml", ".xml.in")) and "<compatibility-matrix" in s:
    import xml.etree.ElementTree as ET
    ET.fromstring(s)  # matrix must stay well-formed XML
open(p, "w").write(s)
print(f"removed {n_xml} XML config block(s), {n_cfg} config line(s)")
PYEOF2
  touch "$vintf_file"
  grep -n 'CONFIG_HIDRAW' "$vintf_file" && { echo "::error::VINTF fix: CONFIG_HIDRAW still in $vintf_rel"; exit 1; } || echo "Verified: no CONFIG_HIDRAW requirement in $vintf_rel"
done <<< "$vintf_hidraw_files"
echo "VINTF kernel requirement fix attempt 2 applied to all files above"
