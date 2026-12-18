#!/usr/bin/env bash
set -euo pipefail

# Persist and restore rolling incremental Android /build/out checkpoints via GitHub Release
# using PAX nanosecond mtimes, zstd -T0 -3 streaming 1.8 GiB split chunks, verified 1-chunk
# lookahead streaming restore (max ~3.6 GiB temp disk), monotonic progress guard, atomic
# manifest switch, and fail-closed parallel private-key scanning.
#
# Usage:
#   out-checkpoint-release.sh restore <repo> <tag> <phase1_key> <out_dir> [patches_src_dir]
#   out-checkpoint-release.sh save    <repo> <tag> <phase1_key> <out_dir> <cur_actions> <tot_actions> [patches_src_dir]

MODE="${1:?usage: $0 <restore|save> ...}"
shift

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

compute_patches_src_hash() {
  local dir="${1:-}"
  if [ -n "$dir" ] && [ -d "$dir" ]; then
    local list
    list="$(cd "$dir" && find . -type f | LC_ALL=C sort)"
    if [ -n "$list" ]; then
      (cd "$dir" && printf '%s\n' "$list" | xargs sha256sum) | sha256sum | awk '{print $1}'
      return 0
    fi
  fi
  echo "none"
}

upload_with_retry() {
  local repo="$1"
  local tag="$2"
  local file="$3"
  local attempt
  for attempt in 1 2 3; do
    if gh release upload "$tag" "$file" -R "$repo" --clobber; then
      return 0
    fi
    echo "[out-ckpt] Upload $(basename "$file") attempt $attempt failed; retrying in $((attempt * 5))s..." >&2
    sleep $((attempt * 5))
  done
  echo "[out-ckpt] Upload $(basename "$file") failed after 3 attempts" >&2
  return 1
}

case "$MODE" in
  restore)
    REPO="${1:?repo required}"
    TAG="${2:?tag required}"
    KEY="${3:?phase1_key required}"
    OUT_DIR="${4:?out_dir required}"
    PATCHES_SRC_DIR="${5:-/build/patches-src}"

    BASE_URL="https://github.com/${REPO}/releases/download/${TAG}"
    MANIFEST_NAME="out-ckpt-${KEY}.manifest.txt"
    PART_REGEX="^out-ckpt-${KEY}(-[A-Za-z0-9_.-]+)?\\.tar\\.zst\\.part\\.[0-9]+$"

    WORK_BASE="/tmp"
    [ -d "/build/tmp" ] && WORK_BASE="/build/tmp"
    WORK="$(mktemp -d "${WORK_BASE}/out-ckpt-restore.XXXXXX")"
    trap 'rm -rf "$WORK"' EXIT

    if ! curl -fsSL --retry 3 --retry-delay 2 "$BASE_URL/$MANIFEST_NAME" -o "$WORK/$MANIFEST_NAME" 2>/dev/null; then
      echo "[out-ckpt] No checkpoint manifest for key=${KEY} at ${REPO}@${TAG} (cache miss)"
      exit 2
    fi

    MANIFEST_KEY="$(awk -F= '/^# phase1_key=/{print $2; exit}' "$WORK/$MANIFEST_NAME" || true)"
    MANIFEST_RUN_ID="$(awk -F= '/^# run_id=/{print $2; exit}' "$WORK/$MANIFEST_NAME" || true)"
    MANIFEST_CUR="$(awk -F= '/^# cur_actions=/{print $2; exit}' "$WORK/$MANIFEST_NAME" || true)"
    MANIFEST_TOT="$(awk -F= '/^# tot_actions=/{print $2; exit}' "$WORK/$MANIFEST_NAME" || true)"
    MANIFEST_REM="$(awk -F= '/^# remaining_actions=/{print $2; exit}' "$WORK/$MANIFEST_NAME" || true)"
    MANIFEST_PSRC="$(awk -F= '/^# patches_src_sha256=/{print $2; exit}' "$WORK/$MANIFEST_NAME" || true)"

    if [ "$MANIFEST_KEY" != "$KEY" ]; then
      echo "::warning::[out-ckpt] Manifest phase1_key mismatch (manifest='${MANIFEST_KEY}', expected='${KEY}'); ignoring checkpoint."
      exit 2
    fi

    grep -v '^#' "$WORK/$MANIFEST_NAME" | awk 'NF==2 {print $1 "  " $2}' | grep -E "^[0-9a-fA-F]{64}  ${PART_REGEX#^}" > "$WORK/parts.txt" || true
    PART_COUNT="$(wc -l < "$WORK/parts.txt" | tr -dc '0-9')"
    if [ "${PART_COUNT:-0}" -eq 0 ]; then
      echo "::warning::[out-ckpt] Empty/invalid manifest $MANIFEST_NAME at ${REPO}@${TAG}; ignoring checkpoint."
      exit 2
    fi

    echo "[out-ckpt] Checkpoint HIT for key=${KEY} (run_id=${MANIFEST_RUN_ID:-?}, cur=${MANIFEST_CUR:-?}/${MANIFEST_TOT:-?}, remaining=${MANIFEST_REM:-?}, chunks=${PART_COUNT})"
    echo "[out-ckpt] Streaming verified restore (1-chunk prefetch, PAX nanosecond mtimes) into ${OUT_DIR}..."

    mkdir -p "$OUT_DIR"
    rm -rf "${OUT_DIR:?}"/* "${OUT_DIR:?}"/.[!.]* "${OUT_DIR:?}"/..?* 2>/dev/null || true

    set +e
    python3 - "$BASE_URL" "$WORK" "$WORK/parts.txt" <<'PY' \
      | zstd -d -T0 \
      | tar -C "$OUT_DIR" -xpf -
from concurrent.futures import ThreadPoolExecutor
import hashlib
import os
import subprocess
import sys
import time

base_url, work_dir, parts_file = sys.argv[1], sys.argv[2], sys.argv[3]
parts = []
with open(parts_file, "r", encoding="utf-8") as f:
    for line in f:
        line = line.strip()
        if not line:
            continue
        sha, name = line.split(None, 1)
        parts.append((sha.lower(), name))

def download_chunk(idx, expected_sha, name):
    dst = os.path.join(work_dir, name)
    url = f"{base_url}/{name}"
    for attempt in range(1, 4):
        if os.path.exists(dst):
            os.unlink(dst)
        cmd = ["curl", "-fsSL", "--retry", "4", "--retry-delay", "2", url, "-o", dst]
        res = subprocess.run(cmd, stdout=subprocess.DEVNULL, stderr=subprocess.PIPE, text=True)
        if res.returncode == 0 and os.path.isfile(dst):
            h = hashlib.sha256()
            with open(dst, "rb") as fh:
                while True:
                    buf = fh.read(4 * 1024 * 1024)
                    if not buf:
                        break
                    h.update(buf)
            got = h.hexdigest().lower()
            if got == expected_sha:
                size_mb = os.path.getsize(dst) / 1048576.0
                print(
                    f"[out-ckpt] Verified chunk {idx+1}/{len(parts)}: {name} ({size_mb:.1f} MiB)",
                    file=sys.stderr,
                    flush=True,
                )
                return dst
            print(
                f"[out-ckpt] SHA-256 mismatch on {name} (attempt {attempt}/3): got {got}, expected {expected_sha}",
                file=sys.stderr,
                flush=True,
            )
        else:
            print(
                f"[out-ckpt] Download failed for {name} (attempt {attempt}/3): {res.stderr.strip()}",
                file=sys.stderr,
                flush=True,
            )
        time.sleep(attempt * 5)
    raise RuntimeError(f"Failed to download/verify chunk {name} after 3 attempts")

stdout_buf = sys.stdout.buffer
with ThreadPoolExecutor(max_workers=1) as pool:
    pending = pool.submit(download_chunk, 0, parts[0][0], parts[0][1])
    for i in range(len(parts)):
        cur_path = pending.result()
        if i + 1 < len(parts):
            pending = pool.submit(download_chunk, i + 1, parts[i + 1][0], parts[i + 1][1])
        else:
            pending = None
        try:
            with open(cur_path, "rb") as fh:
                while True:
                    buf = fh.read(4 * 1024 * 1024)
                    if not buf:
                        break
                    stdout_buf.write(buf)
            stdout_buf.flush()
        finally:
            if os.path.exists(cur_path):
                os.unlink(cur_path)
PY
    restore_rc=$?
    set -e

    if [ "$restore_rc" -ne 0 ] || [ ! -d "$OUT_DIR/soong" ]; then
      echo "::warning::[out-ckpt] Streaming restore failed (rc=${restore_rc}); wiping partial ${OUT_DIR} and falling back to Phase 1 graph."
      rm -rf "${OUT_DIR:?}"/* "${OUT_DIR:?}"/.[!.]* "${OUT_DIR:?}"/..?* 2>/dev/null || true
      exit 2
    fi

    CUR_PSRC="$(compute_patches_src_hash "$PATCHES_SRC_DIR")"
    if [ -n "$MANIFEST_PSRC" ] && [ "$CUR_PSRC" != "$MANIFEST_PSRC" ] && [ -d "$PATCHES_SRC_DIR" ]; then
      echo "[out-ckpt] /build/patches-src changed (${MANIFEST_PSRC:0:12} -> ${CUR_PSRC:0:12}); touching patched source files so Ninja incrementally rebuilds only affected targets."
      find "$PATCHES_SRC_DIR" -type f -exec touch {} +
    fi

    echo "[out-ckpt] Restored $(du -sh "$OUT_DIR" | awk '{print $1}') into ${OUT_DIR} (prev remaining=${MANIFEST_REM:-?})."
    ;;

  save)
    : "${GITHUB_TOKEN:?GITHUB_TOKEN is required for save}"
    REPO="${1:?repo required}"
    TAG="${2:?tag required}"
    KEY="${3:?phase1_key required}"
    OUT_DIR="${4:?out_dir required}"
    CUR_ACTIONS="${5:?cur_actions required}"
    TOT_ACTIONS="${6:?tot_actions required}"
    PATCHES_SRC_DIR="${7:-/build/patches-src}"

    if [ ! -d "$OUT_DIR/soong" ] || [ ! -f "$OUT_DIR/.ninja_log" ]; then
      echo "[out-ckpt] ${OUT_DIR}/soong or .ninja_log missing; skipping checkpoint save."
      exit 0
    fi

    if [ "${TOT_ACTIONS:-0}" -le 0 ] || { [ "${FORCE_OUT_SAVE:-0}" != "1" ] && [ "${CUR_ACTIONS:-0}" -lt 2000 ]; }; then
      echo "[out-ckpt] Progress too small (cur=${CUR_ACTIONS}, tot=${TOT_ACTIONS}); skipping checkpoint save."
      exit 0
    fi

    REM_ACTIONS=$(( TOT_ACTIONS - CUR_ACTIONS ))
    [ "$REM_ACTIONS" -lt 0 ] && REM_ACTIONS=0

    BASE_URL="https://github.com/${REPO}/releases/download/${TAG}"
    MANIFEST_NAME="out-ckpt-${KEY}.manifest.txt"
    PART_REGEX="^out-ckpt-${KEY}(-[A-Za-z0-9_.-]+)?\\.tar\\.zst\\.part\\.[0-9]+$"

    # Stop lingering build processes before scanning & archiving out/
    echo "[out-ckpt] Stopping any lingering compiler/build processes before archiving ${OUT_DIR}..."
    BUILD_PROCS=(soong_ui soong_build ninja ccache clang clang++ ld.lld lld rustc javac java dex2oat)
    for p in "${BUILD_PROCS[@]}"; do
      pkill -TERM -x "$p" 2>/dev/null || true
    done
    sleep 3
    for p in "${BUILD_PROCS[@]}"; do
      pkill -KILL -x "$p" 2>/dev/null || true
    done
    sleep 1
    sync

    # Reclaim /swapfile on / so /tmp has ample headroom for single 1.8 GiB streaming chunks
    sudo swapoff /swapfile 2>/dev/null || true
    sudo rm -f /swapfile 2>/dev/null || true

    WORK="$(mktemp -d /tmp/out-ckpt-save.XXXXXX)"
    trap 'rm -rf "$WORK"' EXIT

    # Monotonic progress guard: compare remaining_actions against remote checkpoint
    REMOTE_REM=""
    if curl -fsSL "$BASE_URL/$MANIFEST_NAME" -o "$WORK/remote.manifest.txt" 2>/dev/null; then
      REMOTE_REM="$(awk -F= '/^# remaining_actions=/{print $2; exit}' "$WORK/remote.manifest.txt" || true)"
    fi
    if [ "${FORCE_OUT_SAVE:-0}" != "1" ] && [ -n "$REMOTE_REM" ] && [ "$REM_ACTIONS" -ge "$REMOTE_REM" ]; then
      echo "::warning::[out-ckpt] Refusing to overwrite further-along checkpoint (local remaining=${REM_ACTIONS} >= remote remaining=${REMOTE_REM}). Set FORCE_OUT_SAVE=1 to override."
      exit 0
    fi

    # Fail-closed parallel private-key scan on out/ before any public Release upload
    echo "[out-ckpt] Running fail-closed parallel private-key scan on ${OUT_DIR}..."
    chmod +x "$SCRIPT_DIR/scan-private-keys.sh"
    "$SCRIPT_DIR/scan-private-keys.sh" --out-mode "$OUT_DIR" /build/keys

    if ! gh release view "$TAG" -R "$REPO" >/dev/null 2>&1; then
      gh release create "$TAG" -R "$REPO" \
        --prerelease \
        --title "Rolling Incremental out/ Checkpoint ($TAG)" \
        --notes "Automated rolling incremental Android out/ checkpoints (PAX nanosecond mtimes, zstd split chunks, scanned zero private key material)."
    fi

    GEN="${GITHUB_RUN_ID:-$(date -u +%Y%m%d%H%M%S)}"
    PART_PREFIX="out-ckpt-${KEY}-${GEN}.tar.zst.part."
    MANIFEST="$WORK/$MANIFEST_NAME"
    PSRC_HASH="$(compute_patches_src_hash "$PATCHES_SRC_DIR")"
    {
      echo "# phase1_key=${KEY}"
      echo "# run_id=${GEN}"
      echo "# cur_actions=${CUR_ACTIONS}"
      echo "# tot_actions=${TOT_ACTIONS}"
      echo "# remaining_actions=${REM_ACTIONS}"
      echo "# patches_src_sha256=${PSRC_HASH}"
      echo "# created_utc=$(date -u +%Y-%m-%dT%H:%M:%SZ)"
    } > "$MANIFEST"

    export WORK REPO TAG MANIFEST
    echo "[out-ckpt] Streaming ${OUT_DIR} (PAX mtimes + zstd -T0 -3, gen=${GEN}, cur=${CUR_ACTIONS}/${TOT_ACTIONS}, rem=${REM_ACTIONS}) in 1.8 GiB chunks to ${REPO}@${TAG}..."
    tar -C "$OUT_DIR" --format=pax \
      --exclude='./.lock' \
      --exclude='./soong/.lock' \
      --exclude='./*.log*' \
      --exclude='./verbose.log*' \
      --exclude='./build.trace*' \
      --exclude='./soong/soong_metrics*' \
      -cf - . \
      | zstd -T0 -3 \
      | split -b 1800m -d -a 3 \
        --filter='
          set -euo pipefail
          PART="$(basename "$FILE")"
          TMP_PART="$WORK/$PART"
          cat > "$TMP_PART"
          SHA="$(sha256sum "$TMP_PART" | awk "{print \$1}")"
          echo "$SHA  $PART" >> "$MANIFEST"
          echo "[out-ckpt] Uploading $PART ($(du -h "$TMP_PART" | awk "{print \$1}"))..."
          ok=0
          for attempt in 1 2 3; do
            if gh release upload "$TAG" "$TMP_PART" -R "$REPO" --clobber; then
              ok=1
              break
            fi
            echo "[out-ckpt] Upload $PART attempt $attempt failed; retrying in $((attempt * 5))s..." >&2
            sleep $((attempt * 5))
          done
          [ "$ok" -eq 1 ] || { echo "[out-ckpt] Upload $PART failed after 3 attempts" >&2; exit 1; }
          rm -f "$TMP_PART"
        ' \
        - "$PART_PREFIX"

    # Atomic switch: publish new manifest LAST (old manifest & old chunks stay intact until this succeeds)
    upload_with_retry "$REPO" "$TAG" "$MANIFEST"

    # Prune superseded chunks after successful atomic switch to keep Release storage at 1x
    mapfile -t KEEP_PARTS < <(grep -v '^#' "$MANIFEST" | awk '{print $2}' | grep -E "$PART_REGEX" | sort -u || true)
    mapfile -t REMOTE_PARTS < <(gh release view "$TAG" -R "$REPO" --json assets --jq '.assets[].name' | grep -E "$PART_REGEX" || true)
    for rp in "${REMOTE_PARTS[@]}"; do
      keep=0
      for kp in "${KEEP_PARTS[@]}"; do
        if [ "$rp" = "$kp" ]; then
          keep=1
          break
        fi
      done
      if [ "$keep" -eq 0 ]; then
        echo "[out-ckpt] Pruning superseded chunk $rp..."
        gh release delete-asset "$TAG" "$rp" -R "$REPO" --yes || true
      fi
    done

    CHUNK_TOTAL="$(grep -v '^#' "$MANIFEST" | wc -l | tr -dc '0-9')"
    echo "[out-ckpt] Atomically published gen=${GEN} (${CHUNK_TOTAL} chunks, remaining=${REM_ACTIONS}) to ${REPO}@${TAG}."
    ;;

  *)
    echo "Unknown mode: $MODE (expected restore or save)" >&2
    exit 1
    ;;
esac
