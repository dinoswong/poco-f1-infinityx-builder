#!/usr/bin/env bash
set -euo pipefail

# Fail-closed private key leak scanner for directories (phase1-graph, ccache, staging)
# and zip archives (ROM .zip). Zero false positives on public .x509.pem / APK certs.
#
# Usage:
#   scan-private-keys.sh <target_path> [keys_ref_dir]

TARGET="${1:?usage: $0 <target_path> [keys_ref_dir]}"
KEYS_REF_DIR="${2:-}"

python3 - "$TARGET" "$KEYS_REF_DIR" <<'PY'
import hashlib
import os
import re
import sys
import zipfile

target = sys.argv[1]
keys_ref_dir = sys.argv[2]

PEM_PRIV_RE = re.compile(
    rb"-----BEGIN (?:RSA |EC |DSA |OPENSSH |ENCRYPTED )?PRIVATE KEY-----"
)
# Exact PKCS#8 PrivateKeyInfo DER prefix (version=0 + rsaEncryption / id-ecPublicKey OID)
PKCS8_DER_SIGNATURES = (
    b"\x02\x01\x00\x30\x0d\x06\x09\x2a\x86\x48\x86\xf7\x0d\x01\x01\x01",  # RSA PKCS#8
    b"\x02\x01\x00\x30\x13\x06\x07\x2a\x86\x48\xce\x3d\x02\x01",          # EC PKCS#8
)
FORBIDDEN_EXTS = (".pk8",)

ref_hashes = set()
if keys_ref_dir and os.path.isdir(keys_ref_dir):
    for root, _, files in os.walk(keys_ref_dir):
        for fn in files:
            if fn.lower().endswith(".pk8"):
                p = os.path.join(root, fn)
                with open(p, "rb") as f:
                    ref_hashes.add(hashlib.sha256(f.read()).hexdigest())

findings = []

def check_bytes(label: str, data: bytes):
    if PEM_PRIV_RE.search(data):
        findings.append(f"PEM private key header in {label}")
    for sig in PKCS8_DER_SIGNATURES:
        if sig in data[:256]:
            findings.append(f"PKCS#8 DER private key signature in {label}")
            break
    if ref_hashes and len(data) <= 65536:
        h = hashlib.sha256(data).hexdigest()
        if h in ref_hashes:
            findings.append(f"Exact SHA-256 match to signing .pk8 key in {label}")

def scan_file(path: str):
    base = os.path.basename(path).lower()
    if any(base.endswith(ext) for ext in FORBIDDEN_EXTS):
        findings.append(f"Forbidden key filename: {path}")
        return
    try:
        st = os.stat(path)  # follows symlinks; raises on broken symlink (fail-closed)
    except OSError as e:
        print(f"[scan-private-keys] FAIL-CLOSED ERROR stating {path}: {e}", file=sys.stderr)
        sys.exit(1)
    if not os.path.isfile(path):
        return
    size = st.st_size
    try:
        with open(path, "rb") as f:
            if size <= 1048576:
                check_bytes(path, f.read())
            else:
                # For large files (>1 MiB), scan head + streaming chunks with overlap for PEM headers
                head = f.read(65536)
                for sig in PKCS8_DER_SIGNATURES:
                    if sig in head[:256]:
                        findings.append(f"PKCS#8 DER private key signature in {path}")
                        break
                if PEM_PRIV_RE.search(head):
                    findings.append(f"PEM private key header in {path}")
                tail = head[-128:]
                while True:
                    chunk = f.read(1048576)
                    if not chunk:
                        break
                    if PEM_PRIV_RE.search(tail + chunk):
                        findings.append(f"PEM private key header in {path}")
                        break
                    tail = chunk[-128:]
    except OSError as e:
        print(f"[scan-private-keys] FAIL-CLOSED ERROR reading {path}: {e}", file=sys.stderr)
        sys.exit(1)

def scan_zip(zip_path: str):
    try:
        with zipfile.ZipFile(zip_path, "r") as zf:
            for info in zf.infolist():
                if info.is_dir():
                    continue
                name_low = info.filename.lower()
                if any(name_low.endswith(ext) for ext in FORBIDDEN_EXTS):
                    findings.append(f"Forbidden key filename in zip {zip_path}: {info.filename}")
                    continue
                # Only read small entries (<= 256 KiB) inside ROM zip to catch any leaked key file fast
                if info.file_size <= 262144:
                    data = zf.read(info)
                    check_bytes(f"{zip_path}!{info.filename}", data)
    except Exception as e:
        print(f"[scan-private-keys] FAIL-CLOSED ERROR inspecting zip {zip_path}: {e}", file=sys.stderr)
        sys.exit(1)

if not os.path.exists(target):
    print(f"[scan-private-keys] FAIL-CLOSED ERROR: target does not exist: {target}", file=sys.stderr)
    sys.exit(1)

scanned = 0
if os.path.isfile(target):
    if target.lower().endswith(".zip"):
        scan_zip(target)
    else:
        scan_file(target)
    scanned = 1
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
            if fn.lower().endswith(".zip") and os.path.isfile(fp) and os.path.getsize(fp) > 10 * 1024 * 1024:
                scan_zip(fp)
            else:
                scan_file(fp)
            scanned += 1

if findings:
    print(f"[scan-private-keys] SECURITY ABORT: {len(findings)} private key finding(s) in {target}:", file=sys.stderr)
    for item in findings[:20]:
        print(f"  - {item}", file=sys.stderr)
    sys.exit(1)

print(f"[scan-private-keys] PASSED ({scanned} item(s) scanned, {len(ref_hashes)} ref .pk8 hash(es), zero leaks).")
PY
