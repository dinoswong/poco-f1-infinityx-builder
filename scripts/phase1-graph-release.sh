#!/usr/bin/env bash
set -euo pipefail

# Persist & restore Phase 1 (m nothing / soong_build + ckati) /build/out graph
# via GitHub Release assets (auto-split into <=1.8 GiB chunks, PAX nanosecond mtimes).
#
# Subcommands:
#   pin-mtimes <patches_dir> <keys_dir> [epoch]
#   key        <patches_dir> <keys_dir>
#   restore    <repo> <release_tag> <key> <out_dir>
#   save       <repo> <release_tag> <key> <out_dir>

CMD="${1:?usage: $0 <pin-mtimes|key|restore|save> ...}"
shift

CHUNK_BYTES=1932735283 # 1.8 GiB (under GitHub 2 GiB single-asset limit)

case "$CMD" in
  pin-mtimes)
    PATCHES_DIR="${1:?patches_dir required}"
    KEYS_DIR="${2:?keys_dir required}"
    EPOCH="${3:-1760000000}"

    if [ -d "$PATCHES_DIR" ]; then
      find "$PATCHES_DIR" -type f -exec touch -d "@${EPOCH}" {} +
    fi
    if [ -d "$KEYS_DIR" ]; then
      find "$KEYS_DIR" \( -type f -o -type d \) -exec touch -d "@${EPOCH}" {} +
    fi
    echo "[phase1-graph] Pinned mtimes to @${EPOCH} (patches files + keys files/dirs)"
    ;;

  key)
    PATCHES_DIR="${1:?patches_dir required}"
    KEYS_DIR="${2:?keys_dir required}"

    {
      echo "v1"
      echo "SOURCE_SNAPSHOT_REPO=${SOURCE_SNAPSHOT_REPO:-}"
      echo "SOURCE_SNAPSHOT_TAG=${SOURCE_SNAPSHOT_TAG:-}"
      echo "ROM_BRANCH=${ROM_BRANCH:-}"
      echo "BUILD_TYPE=${BUILD_TYPE:-}"
      echo "WITH_GAPPS=${WITH_GAPPS:-}"
      echo "TRIM_ANDROID=${TRIM_ANDROID:-}"
      echo "SKIP_ABI_CHECKS=${SKIP_ABI_CHECKS:-}"
      echo "ALLOW_MISSING_DEPENDENCIES=${ALLOW_MISSING_DEPENDENCIES:-}"
      echo "CC_WRAPPER=${CC_WRAPPER:-}"
      echo "SOONG_NINJA=${SOONG_NINJA:-}"
      echo "BUILD_USERNAME=${BUILD_USERNAME:-}"
      echo "BUILD_HOSTNAME=${BUILD_HOSTNAME:-}"

      if [ -d "$PATCHES_DIR" ]; then
        echo "--- PATCHES ---"
        (cd "$PATCHES_DIR" && find . -type f | LC_ALL=C sort | xargs -r sha256sum)
      fi

      if [ -d "$KEYS_DIR" ]; then
        echo "--- KEYS_DEFS ---"
        for f in keys.mk Android.bp BUILD.bazel; do
          if [ -f "$KEYS_DIR/$f" ]; then
            (cd "$KEYS_DIR" && sha256sum "$f")
          fi
        done
      fi
    } | sha256sum | cut -c1-12
    ;;

  restore)
    REPO="${1:?repo required}"
    TAG="${2:?release_tag required}"
    KEY="${3:?key required}"
    OUT_DIR="${4:?out_dir required}"

    PREFIX="phase1-graph-${KEY}"
    MANIFEST="${PREFIX}.manifest.txt"
    WORK="$(mktemp -d /tmp/phase1-restore.XXXXXX)"
    trap 'rm -rf "$WORK"' EXIT

    if ! gh release download "$TAG" -R "$REPO" -p "$MANIFEST" -D "$WORK" >/dev/null 2>&1; then
      echo "[phase1-graph] No cached graph for key=${KEY} in ${REPO}@${TAG} (cache miss)"
      exit 2
    fi

    echo "[phase1-graph] Cache HIT for key=${KEY} in ${REPO}@${TAG}; downloading chunk(s)..."
    dl_ok=0
    for attempt in 1 2 3; do
      if gh release download "$TAG" -R "$REPO" -p "${PREFIX}.tar.zst.part-*" -D "$WORK" --clobber; then
        dl_ok=1
        break
      fi
      echo "[phase1-graph] Download failed (attempt $attempt/3); retrying in $((attempt * 5))s..."
      sleep $((attempt * 5))
    done
    if [ "$dl_ok" -ne 1 ]; then
      echo "[phase1-graph] ERROR: failed to download graph chunk(s) after 3 attempts" >&2
      exit 1
    fi

    (cd "$WORK" && sha256sum -c "$MANIFEST")
    mkdir -p "$OUT_DIR"

    # Extract preserving nanosecond PAX mtimes & permissions (never pass -m)
    cat "$WORK/${PREFIX}.tar.zst.part-"* | zstd -d -T0 | tar -C "$OUT_DIR" -xpf -
    echo "[phase1-graph] Restored $(du -sh "$OUT_DIR" | awk '{print $1}') into $OUT_DIR"
    ;;

  save)
    REPO="${1:?repo required}"
    TAG="${2:?release_tag required}"
    KEY="${3:?key required}"
    OUT_DIR="${4:?out_dir required}"

    if [ ! -d "$OUT_DIR/soong" ]; then
      echo "[phase1-graph] ERROR: $OUT_DIR/soong missing; refusing to save incomplete graph" >&2
      exit 1
    fi

    echo "[phase1-graph] Security scan: verifying zero private key material in $OUT_DIR..."
    PK8_HITS="$(find "$OUT_DIR" -name '*.pk8' 2>/dev/null || true)"
    if [ -n "$PK8_HITS" ]; then
      echo "[phase1-graph] SECURITY ABORT: found .pk8 file(s) in $OUT_DIR:" >&2
      echo "$PK8_HITS" >&2
      exit 1
    fi
    if grep -rnI 'BEGIN .*PRIVATE KEY' "$OUT_DIR" >/dev/null 2>&1; then
      echo "[phase1-graph] SECURITY ABORT: found PRIVATE KEY header in $OUT_DIR!" >&2
      exit 1
    fi
    echo "[phase1-graph] Security scan PASSED (zero .pk8 / PRIVATE KEY material)."

    PREFIX="phase1-graph-${KEY}"
    MANIFEST="${PREFIX}.manifest.txt"
    WORK="$(mktemp -d /tmp/phase1-save.XXXXXX)"
    trap 'rm -rf "$WORK"' EXIT

    echo "[phase1-graph] Archiving $OUT_DIR (PAX nanosecond mtimes + zstd -3) to $WORK..."
    tar -C "$OUT_DIR" --format=pax --exclude='./.lock' --exclude='./*.log*' -cf - . \
      | zstd -T0 -3 \
      | split -b "$CHUNK_BYTES" -d -a 3 - "$WORK/${PREFIX}.tar.zst.part-"

    (cd "$WORK" && sha256sum "${PREFIX}.tar.zst.part-"* > "$MANIFEST")
    ls -lh "$WORK/${PREFIX}."*

    if ! gh release view "$TAG" -R "$REPO" >/dev/null 2>&1; then
      gh release create "$TAG" -R "$REPO" \
        --title "Phase 1 Soong/Kati Graph Cache ($TAG)" \
        --notes "Immutable Phase 1 (m nothing) /build/out ninja graphs keyed by input hash. Verified zero private key material." \
        --prerelease || true
    fi

    upload_with_retry() {
      local file="$1"
      local attempt
      for attempt in 1 2 3; do
        if gh release upload "$TAG" -R "$REPO" "$file" --clobber; then
          return 0
        fi
        echo "[phase1-graph] Upload failed for $(basename "$file") (attempt $attempt/3); retrying in $((attempt * 5))s..."
        sleep $((attempt * 5))
      done
      echo "[phase1-graph] ERROR: failed to upload $(basename "$file") after 3 attempts" >&2
      return 1
    }

    for part in "$WORK/${PREFIX}.tar.zst.part-"*; do
      upload_with_retry "$part"
    done
    upload_with_retry "$WORK/$MANIFEST"

    echo "[phase1-graph] Saved graph key=${KEY} to ${REPO}@${TAG} successfully."
    ;;

  *)
    echo "[phase1-graph] Unknown subcommand: $CMD" >&2
    exit 1
    ;;
esac
