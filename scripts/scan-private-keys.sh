#!/usr/bin/env bash
set -euo pipefail

# Fail-closed private key leak scanner for directories (phase1-graph, ccache, out/, staging)
# and zip archives (ROM .zip). Zero false positives on public .x509.pem / APK certs.
#
# Usage:
#   scan-private-keys.sh [--out-mode] <target_path> [keys_ref_dir]
#
# Modes:
#   default     : follows symlinks, fails closed on broken symlinks (for phase1-graph, ccache, staging)
#   --out-mode  : parallel multi-core scan for Android out/ (500k+ files); does not follow symlinks
#                 (matching tar without -h), instead inspects every symlink target string and fails closed
#                 if any symlink points to .pk8 / infinity-priv/keys / /build/keys.

OUT_MODE=0
if [ "${1:-}" = "--out-mode" ]; then
  OUT_MODE=1
  shift
fi

TARGET="${1:?usage: $0 [--out-mode] <target_path> [keys_ref_dir]}"
KEYS_REF_DIR="${2:-}"

python3 - "$TARGET" "$KEYS_REF_DIR" "$OUT_MODE" <<'PY'
from concurrent.futures import ProcessPoolExecutor
import hashlib
import os
import re
import sys
import zipfile

target = sys.argv[1]
keys_ref_dir = sys.argv[2]
out_mode = sys.argv[3] == "1"

PEM_FAST_NEEDLE = b"PRIVATE KEY-----"
PEM_PRIV_RE = re.compile(
    rb"-----BEGIN (?:RSA |EC |DSA |OPENSSH |ENCRYPTED )?PRIVATE KEY-----"
)
# In --out-mode, require a real PEM block (Base64 body + END marker) so parser string
# literals in compiled ELF/JAR .rodata (e.g. ssh/pem libraries) do not false-positive.
PEM_PRIV_BLOCK_RE = re.compile(
    rb"-----BEGIN (?:RSA |EC |DSA |OPENSSH |ENCRYPTED )?PRIVATE KEY-----\r?\n"
    rb"[A-Za-z0-9+/=\r\n]{40,}-----END (?:RSA |EC |DSA |OPENSSH |ENCRYPTED )?PRIVATE KEY-----"
)
ACTIVE_PEM_RE = PEM_PRIV_BLOCK_RE if out_mode else PEM_PRIV_RE
# Exact PKCS#8 PrivateKeyInfo DER prefix (version=0 + rsaEncryption / id-ecPublicKey OID)
PKCS8_DER_SIGNATURES = (
    b"\x02\x01\x00\x30\x0d\x06\x09\x2a\x86\x48\x86\xf7\x0d\x01\x01\x01",  # RSA PKCS#8
    b"\x02\x01\x00\x30\x13\x06\x07\x2a\x86\x48\xce\x3d\x02\x01",          # EC PKCS#8
)
FORBIDDEN_EXTS = (".pk8",)
FORBIDDEN_LINK_SUBSTRS = (".pk8", "infinity-priv/keys", "/build/keys")

ref_hashes = set()
if keys_ref_dir and os.path.isdir(keys_ref_dir):
    for root, _, files in os.walk(keys_ref_dir):
        for fn in files:
            if fn.lower().endswith(".pk8"):
                p = os.path.join(root, fn)
                with open(p, "rb") as f:
                    ref_hashes.add(hashlib.sha256(f.read()).hexdigest())

_WORKER_REF_HASHES = frozenset(ref_hashes)


def check_bytes(label: str, data: bytes, rhashes):
    out = []
    if PEM_FAST_NEEDLE in data and ACTIVE_PEM_RE.search(data):
        out.append(f"PEM private key block in {label}")
    head256 = data[:256]
    for sig in PKCS8_DER_SIGNATURES:
        if sig in head256:
            out.append(f"PKCS#8 DER private key signature in {label}")
            break
    if rhashes and len(data) <= 65536:
        if hashlib.sha256(data).hexdigest() in rhashes:
            out.append(f"Exact SHA-256 match to signing .pk8 key in {label}")
    return out


def scan_zip_file(zip_path: str, rhashes):
    out = []
    try:
        with zipfile.ZipFile(zip_path, "r") as zf:
            for info in zf.infolist():
                if info.is_dir():
                    continue
                name_low = info.filename.lower()
                if any(name_low.endswith(ext) for ext in FORBIDDEN_EXTS):
                    out.append(f"Forbidden key filename in zip {zip_path}: {info.filename}")
                    continue
                if info.file_size <= 262144:
                    out.extend(check_bytes(f"{zip_path}!{info.filename}", zf.read(info), rhashes))
    except Exception as e:
        return [f"__FATAL__ inspecting zip {zip_path}: {e}"]
    return out


def scan_single_file(path: str, rhashes, follow_links: bool):
    base = os.path.basename(path).lower()
    if any(base.endswith(ext) for ext in FORBIDDEN_EXTS):
        return [f"Forbidden key filename: {path}"]
    try:
        st = os.stat(path) if follow_links else os.lstat(path)
    except OSError as e:
        return [f"__FATAL__ stating {path}: {e}"]
    if os.path.islink(path) and not follow_links:
        try:
            link_target = os.readlink(path).lower()
        except OSError as e:
            return [f"__FATAL__ readlink {path}: {e}"]
        if any(sub in link_target for sub in FORBIDDEN_LINK_SUBSTRS):
            return [f"Forbidden private key symlink {path} -> {link_target}"]
        return []
    if not os.path.isfile(path):
        return []
    size = st.st_size
    if base.endswith(".zip") and size > 10 * 1024 * 1024:
        return scan_zip_file(path, rhashes)
    try:
        with open(path, "rb") as f:
            if size <= 1048576:
                return check_bytes(path, f.read(), rhashes)
            out = []
            head = f.read(65536)
            for sig in PKCS8_DER_SIGNATURES:
                if sig in head[:256]:
                    out.append(f"PKCS#8 DER private key signature in {path}")
                    break
            if PEM_FAST_NEEDLE in head and ACTIVE_PEM_RE.search(head):
                out.append(f"PEM private key block in {path}")
            else:
                tail = head[-8192:]
                while True:
                    chunk = f.read(1048576)
                    if not chunk:
                        break
                    if PEM_FAST_NEEDLE in chunk or PEM_FAST_NEEDLE in (tail + chunk[:256]):
                        if ACTIVE_PEM_RE.search(tail + chunk):
                            out.append(f"PEM private key block in {path}")
                            break
                    tail = chunk[-8192:]
            return out
    except OSError as e:
        return [f"__FATAL__ reading {path}: {e}"]


def _scan_batch(batch):
    findings = []
    for p in batch:
        res = scan_single_file(p, _WORKER_REF_HASHES, False)
        if res:
            findings.extend(res)
    return findings


if not os.path.exists(target):
    print(f"[scan-private-keys] FAIL-CLOSED ERROR: target does not exist: {target}", file=sys.stderr)
    sys.exit(1)

findings = []
scanned = 0

if os.path.isfile(target):
    if target.lower().endswith(".zip"):
        findings.extend(scan_zip_file(target, _WORKER_REF_HASHES))
    else:
        findings.extend(scan_single_file(target, _WORKER_REF_HASHES, True))
    scanned = 1
elif out_mode:
    def on_walk_error(err):
        print(f"[scan-private-keys] FAIL-CLOSED ERROR walking {target}: {err}", file=sys.stderr)
        sys.exit(1)

    all_paths = []
    for root, dirs, files in os.walk(target, followlinks=False, onerror=on_walk_error):
        for d in dirs:
            dp = os.path.join(root, d)
            if os.path.islink(dp):
                try:
                    lt = os.readlink(dp).lower()
                except OSError as e:
                    print(f"[scan-private-keys] FAIL-CLOSED ERROR readlink {dp}: {e}", file=sys.stderr)
                    sys.exit(1)
                if any(sub in lt for sub in FORBIDDEN_LINK_SUBSTRS):
                    findings.append(f"Forbidden private key dir symlink {dp} -> {lt}")
        for fn in files:
            all_paths.append(os.path.join(root, fn))

    scanned = len(all_paths)
    batch_size = 512
    batches = [all_paths[i:i + batch_size] for i in range(0, scanned, batch_size)]
    workers = max(1, min(os.cpu_count() or 2, 8))
    if workers > 1 and len(batches) > 1:
        with ProcessPoolExecutor(max_workers=workers) as ex:
            for res in ex.map(_scan_batch, batches):
                if res:
                    findings.extend(res)
    else:
        for b in batches:
            findings.extend(_scan_batch(b))
else:
    visited_dirs = set()
    def on_walk_error(err):
        print(f"[scan-private-keys] FAIL-CLOSED ERROR walking {target}: {err}", file=sys.stderr)
        sys.exit(1)

    for root, dirs, files in os.walk(target, followlinks=True, onerror=on_walk_error):
        real_root = os.path.realpath(root)
        if real_root in visited_dirs:
            dirs[:] = []
            continue
        visited_dirs.add(real_root)
        for d in list(dirs):
            dp = os.path.join(root, d)
            if os.path.islink(dp) and not os.path.exists(dp):
                print(f"[scan-private-keys] FAIL-CLOSED ERROR: broken symlink {dp}", file=sys.stderr)
                sys.exit(1)
        for fn in files:
            fp = os.path.join(root, fn)
            if os.path.islink(fp) and not os.path.exists(fp):
                print(f"[scan-private-keys] FAIL-CLOSED ERROR: broken symlink {fp}", file=sys.stderr)
                sys.exit(1)
            findings.extend(scan_single_file(fp, _WORKER_REF_HASHES, True))
            scanned += 1

fatals = [x for x in findings if x.startswith("__FATAL__")]
if fatals:
    for item in fatals[:20]:
        print(f"[scan-private-keys] FAIL-CLOSED ERROR: {item[10:]}", file=sys.stderr)
    sys.exit(1)

if findings:
    print(f"[scan-private-keys] SECURITY ABORT: {len(findings)} private key finding(s) in {target}:", file=sys.stderr)
    for item in findings[:20]:
        print(f"  - {item}", file=sys.stderr)
    sys.exit(1)

mode_label = "out-mode/parallel" if out_mode else "strict"
print(f"[scan-private-keys] PASSED ({mode_label}, {scanned} item(s) scanned, {len(ref_hashes)} ref .pk8 hash(es), zero leaks).")
PY
