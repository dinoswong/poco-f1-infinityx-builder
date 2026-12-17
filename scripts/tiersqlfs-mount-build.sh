#!/usr/bin/env bash
set -euo pipefail

# Mount an immutable TierSQLFS GitHub Release source snapshot read-only with
# local writable bind-mounts for out/, vendor/infinity-priv/keys/, and patched files.
#
# Required env:
#   GITHUB_REPO        e.g. dinoswong/poco-f1-infinityx-builder
#   SNAPSHOT_TAG       e.g. src-<manifest-hash>
#   MOUNT_DIR          e.g. /build/rom
# Optional env:
#   OUT_RW_DIR         default /build/out
#   KEYS_RW_DIR        default /build/keys
#   HTTP_CACHE_DIR     default /build/http-cache
#   T3_CACHE_DIR       default /build/t3-cache
#   META_DIR           default /build/tiersqlfs-meta
#   TOOLS_DIR          default /usr/local/bin
#   LISTEN_PORT        default 18080
#   PRELOAD_LIMIT      default 0 (disables partial preload to prevent truncated dir_children on 2M-entry Android meta.db)
#   HTTP_CACHE_MAX_MB  default 16384
#   T3_CACHE_MAX_MB    default 4096

: "${GITHUB_REPO:?GITHUB_REPO is required}"
: "${SNAPSHOT_TAG:?SNAPSHOT_TAG is required}"
: "${MOUNT_DIR:?MOUNT_DIR is required}"

OUT_RW_DIR="${OUT_RW_DIR:-/build/out}"
KEYS_RW_DIR="${KEYS_RW_DIR:-/build/keys}"
HTTP_CACHE_DIR="${HTTP_CACHE_DIR:-/build/http-cache}"
T3_CACHE_DIR="${T3_CACHE_DIR:-/build/t3-cache}"
META_DIR="${META_DIR:-/build/tiersqlfs-meta}"
TOOLS_DIR="${TOOLS_DIR:-/usr/local/bin}"
LISTEN_PORT="${LISTEN_PORT:-18080}"
PRELOAD_LIMIT="${PRELOAD_LIMIT:-0}"
HTTP_CACHE_MAX_MB="${HTTP_CACHE_MAX_MB:-16384}"
T3_CACHE_MAX_MB="${T3_CACHE_MAX_MB:-24576}"

BASE_URL="https://github.com/${GITHUB_REPO}/releases/download/${SNAPSHOT_TAG}"

mkdir -p "$MOUNT_DIR" "$OUT_RW_DIR" "$KEYS_RW_DIR" "$HTTP_CACHE_DIR" "$T3_CACHE_DIR" "$META_DIR"

echo "=== [1/4] Downloading meta.db.zst + manifest.json from $SNAPSHOT_TAG ==="
curl -fsSL "$BASE_URL/manifest.json" -o "$META_DIR/manifest.json"
curl -fsSL "$BASE_URL/meta.db.zst" -o "$META_DIR/meta.db.zst"
zstd -d -f "$META_DIR/meta.db.zst" -o "$META_DIR/meta.db"
rm -f "$META_DIR/meta.db.zst"
python3 - "$META_DIR/meta.db" <<'PY'
import sqlite3, sys
db = sqlite3.connect(sys.argv[1])
row = db.execute("SELECT mtime_ns FROM inodes WHERE mtime_ns > 0 ORDER BY id LIMIT 1").fetchone()
ts = int(row[0]) if row and row[0] else 1760000000000000000
cur = db.execute(
    "UPDATE inodes "
    "SET mtime_ns = CASE WHEN mtime_ns <= 0 THEN ? ELSE mtime_ns END, "
    "    ctime_ns = CASE WHEN ctime_ns <= 0 THEN ? ELSE ctime_ns END "
    "WHERE mtime_ns <= 0 OR ctime_ns <= 0",
    (ts, ts),
)
db.commit()
db.execute("PRAGMA wal_checkpoint(TRUNCATE)")
db.execute("PRAGMA journal_mode=DELETE")
db.close()
print(f"Patched {cur.rowcount} zero-timestamp inode(s) in meta.db (ts={ts})")
PY
ls -lh "$META_DIR/meta.db" "$META_DIR/manifest.json"

echo "=== [2/4] Starting tiersqlfs-http-blobd sidecar proxy on 127.0.0.1:${LISTEN_PORT} ==="
cat > "$META_DIR/tiersqlfs.toml" <<EOF
[cold]
cold_dir = "$META_DIR/empty-cold"

[remote_nodes.github]
enabled = true
url = "http://127.0.0.1:${LISTEN_PORT}"
fallback_url = ""
encrypt = false
coalesce_bytes = 524288
local_cache_dir = "$T3_CACHE_DIR"
local_cache_mb = ${T3_CACHE_MAX_MB}
timeout_ms = 120000
breaker_failure_threshold = 6
breaker_cooldown_ms = 2000
EOF
mkdir -p "$META_DIR/empty-cold"

BLOBD_CMD=(
  "$TOOLS_DIR/tiersqlfs-http-blobd"
  --listen "127.0.0.1:${LISTEN_PORT}"
  --base-url "$BASE_URL"
  --manifest "$META_DIR/manifest.json"
  --cache-dir "$HTTP_CACHE_DIR"
  --cache-max-mb "$HTTP_CACHE_MAX_MB"
  --threads 16
)

USE_TOKEN=0
if [ -n "${GITHUB_TOKEN:-}" ]; then
  PROBE_CODE="$(curl -sS -o /dev/null -w '%{http_code}' -H "Authorization: Bearer ${GITHUB_TOKEN}" "$BASE_URL/manifest.json" || echo 000)"
  if [ "$PROBE_CODE" = "200" ] || [ "$PROBE_CODE" = "302" ]; then
    BLOBD_CMD+=(--upstream-token-env GITHUB_TOKEN)
    USE_TOKEN=1
    echo "GITHUB_TOKEN probe succeeded (HTTP ${PROBE_CODE}); enabling --upstream-token-env GITHUB_TOKEN"
  else
    echo "GITHUB_TOKEN cross-repo probe returned HTTP ${PROBE_CODE}; falling back to anonymous CDN download"
  fi
fi

if command -v systemd-run >/dev/null 2>&1 && systemctl is-system-running >/dev/null 2>&1; then
  if [ "$USE_TOKEN" -eq 1 ]; then
    sudo --preserve-env=GITHUB_TOKEN systemd-run --unit=tiersqlfs-http-blobd \
      -E GITHUB_TOKEN \
      -p MemoryHigh=512M -p MemoryMax=1G -p OOMScoreAdjust=-500 \
      "${BLOBD_CMD[@]}"
  else
    sudo systemd-run --unit=tiersqlfs-http-blobd \
      -p MemoryHigh=512M -p MemoryMax=1G -p OOMScoreAdjust=-500 \
      "${BLOBD_CMD[@]}"
  fi
else
  nohup "${BLOBD_CMD[@]}" > "$META_DIR/http-blobd.log" 2>&1 </dev/null &
  echo $! > "$META_DIR/http-blobd.pid"
  disown || true
fi

for _ in $(seq 1 30); do
  if curl -fsS "http://127.0.0.1:${LISTEN_PORT}/health" >/dev/null 2>&1; then
    break
  fi
  sleep 0.25
done
curl -fsS "http://127.0.0.1:${LISTEN_PORT}/health" >/dev/null

echo "=== [3/4] Mounting RO TierSQLFS (--compile-profile, MemoryHigh=1536M, MemoryMax=2G) ==="
MOUNT_CMD=(
  "$TOOLS_DIR/tiersqlfs-mount"
  --hot-db "$META_DIR/meta.db"
  --policy "$META_DIR/tiersqlfs.toml"
  --mount-sock "$META_DIR/mount.sock"
  --read-cids "$META_DIR/read_cids.bin"
  --compile-profile
  --preload-limit "$PRELOAD_LIMIT"
  --lru-mb 32
  --compressed-cache-mb 0
  --ro-cache-mb 0
  "$MOUNT_DIR"
)

if command -v systemd-run >/dev/null 2>&1 && systemctl is-system-running >/dev/null 2>&1; then
  sudo systemd-run --unit=tiersqlfs-rom-src \
    -p MemoryHigh=1536M -p MemoryMax=2G -p OOMScoreAdjust=-500 \
    "${MOUNT_CMD[@]}"
else
  sudo nohup "${MOUNT_CMD[@]}" > "$META_DIR/tiersqlfs-mount.log" 2>&1 </dev/null &
  echo $! > "$META_DIR/tiersqlfs-mount.pid"
  disown || true
fi

for _ in $(seq 1 60); do
  mountpoint -q "$MOUNT_DIR" && break
  sleep 0.25
done
mountpoint -q "$MOUNT_DIR"
ROOT_MTIME=$(stat -c '%Y' "$MOUNT_DIR")
echo "Mounted root stat: $(stat -c '%n mtime=%Y ctime=%Z' "$MOUNT_DIR")"
[ "$ROOT_MTIME" -gt 0 ] || { echo "ERROR: mounted root mtime is still 0 (soong finder will fail)" >&2; exit 1; }

echo "=== [4/4] Bind-mounting writable out/ and vendor/infinity-priv/keys/ ==="
sudo mount --bind "$OUT_RW_DIR" "$MOUNT_DIR/out"
sudo mount --bind "$KEYS_RW_DIR" "$MOUNT_DIR/vendor/infinity-priv/keys"
mountpoint -q "$MOUNT_DIR/out"
mountpoint -q "$MOUNT_DIR/vendor/infinity-priv/keys"

echo "=== TierSQLFS RO source mounted at $MOUNT_DIR (out -> $OUT_RW_DIR, keys -> $KEYS_RW_DIR) ==="
