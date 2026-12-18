#!/usr/bin/env bash
set -euo pipefail

# Persist and restore a large (20G+) ccache via a rolling GitHub Release using
# truly atomic generation-versioned 1.8 GiB streaming split chunks.
#
# Atomicity & safety guarantees:
# - New chunks are named ccache-<gen>.tar.part.NNN and uploaded BEFORE manifest switch
#   (zero corruption window if upload aborts mid-way).
# - Previous manifest is preserved as ccache-manifest.prev.txt (with its chunks kept)
#   so restore automatically falls back to previous generation before falling back to cold cache.
# - Monotonic shrink guard refuses to clobber a larger healthy rolling cache with a tiny partial cache
#   (override with FORCE_CCACHE_SAVE=1 if intentional).
# - Fail-closed private key scan runs before any public upload.
#
# Usage:
#   ccache-release.sh restore <repo> <tag> <ccache_dir>
#   ccache-release.sh save    <repo> <tag> <ccache_dir>

MODE="${1:?usage: $0 <restore|save> <repo> <tag> <ccache_dir>}"
REPO="${2:?missing repo}"
TAG="${3:?missing tag}"
CCACHE_DIR="${4:?missing ccache_dir}"

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
BASE_URL="https://github.com/${REPO}/releases/download/${TAG}"
MANIFEST_NAME="ccache-manifest.txt"
PREV_MANIFEST_NAME="ccache-manifest.prev.txt"
PART_REGEX='^ccache(-[A-Za-z0-9_.-]+)?\.tar\.part\.[0-9]+$'

try_restore_manifest() {
  local mname="$1"
  local work="$2"
  rm -rf "$work"/*
  if ! curl -fsSL --retry 3 --retry-delay 2 "$BASE_URL/$mname" -o "$work/$mname" 2>/dev/null; then
    return 2
  fi
  mapfile -t PARTS < <(awk '{print $2}' "$work/$mname" | grep -E "$PART_REGEX" || true)
  if [ "${#PARTS[@]}" -eq 0 ]; then
    echo "::warning::[ccache-release] Empty/invalid manifest $mname at $REPO@$TAG"
    return 1
  fi
  echo "[ccache-release] Downloading ${#PARTS[@]} ccache chunks from $REPO@$TAG ($mname) in parallel..."
  if ! printf '%s\n' "${PARTS[@]}" | xargs -P 4 -I {} bash -euo pipefail -c \
      'curl -fsSL --retry 4 --retry-delay 2 "'"$BASE_URL"'/{}" -o "'"$work"'/{}"'; then
    echo "::warning::[ccache-release] Failed downloading chunks for $mname"
    return 1
  fi
  echo "[ccache-release] Verifying SHA-256 checksums ($mname)..."
  if ! (cd "$work" && sha256sum -c "$mname"); then
    echo "::warning::[ccache-release] SHA-256 checksum mismatch for $mname"
    return 1
  fi
  rm -rf "${CCACHE_DIR:?}"/*
  mkdir -p "$CCACHE_DIR"
  echo "[ccache-release] Extracting chunks into $CCACHE_DIR..."
  if ! (cd "$work" && cat "${PARTS[@]}" | tar -xf - -C "$CCACHE_DIR"); then
    echo "::warning::[ccache-release] Tar extraction failed for $mname"
    rm -rf "${CCACHE_DIR:?}"/*
    return 1
  fi
  du -sh "$CCACHE_DIR"
  echo "[ccache-release] Restore complete ($mname)."
  return 0
}

upload_with_retry() {
  local file="$1"
  local attempt
  for attempt in 1 2 3; do
    if gh release upload "$TAG" "$file" -R "$REPO" --clobber; then
      return 0
    fi
    echo "[ccache-release] Upload $(basename "$file") attempt $attempt failed; retrying in $((attempt * 5))s..." >&2
    sleep $((attempt * 5))
  done
  echo "[ccache-release] Upload $(basename "$file") failed after 3 attempts" >&2
  return 1
}

case "$MODE" in
  restore)
    mkdir -p "$CCACHE_DIR"
    TMP_DIR="$(mktemp -d)"
    trap 'rm -rf "$TMP_DIR"' EXIT

    if try_restore_manifest "$MANIFEST_NAME" "$TMP_DIR"; then
      exit 0
    fi
    echo "[ccache-release] Primary manifest unavailable or corrupt; trying previous generation ($PREV_MANIFEST_NAME)..."
    if try_restore_manifest "$PREV_MANIFEST_NAME" "$TMP_DIR"; then
      exit 0
    fi
    echo "::warning::[ccache-release] No valid ccache manifest at $REPO@$TAG; falling back to cold cache."
    rm -rf "${CCACHE_DIR:?}"/*
    exit 2
    ;;

  save)
    : "${GITHUB_TOKEN:?GITHUB_TOKEN is required for save}"
    if [ ! -d "$CCACHE_DIR" ]; then
      echo "[ccache-release] $CCACHE_DIR does not exist; skipping save."
      exit 0
    fi

    # Terminate any lingering compiler/build child processes by exact comm (-x)
    echo "[ccache-release] Stopping any lingering compiler/build processes before archiving ccache..."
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

    SIZE_BYTES="$(du -sb "$CCACHE_DIR" | awk '{print $1}')"
    SIZE_MB=$(( SIZE_BYTES / 1048576 ))
    if [ "${SIZE_MB:-0}" -lt 5 ]; then
      echo "[ccache-release] $CCACHE_DIR is only ${SIZE_MB}M; skipping save."
      exit 0
    fi

    # Fail-closed private key scan before publishing to public Release
    chmod +x "$SCRIPT_DIR/scan-private-keys.sh"
    "$SCRIPT_DIR/scan-private-keys.sh" "$CCACHE_DIR" /build/keys

    # Reclaim disk space on / (/tmp) before streaming 1.8 GiB temp chunks (leave TierSQLFS caches untouched)
    sudo swapoff /swapfile 2>/dev/null || true
    sudo rm -f /swapfile 2>/dev/null || true

    WORK="$(mktemp -d)"
    trap 'rm -rf "$WORK"' EXIT

    # Monotonic shrink guard: compare against current remote manifest's total chunk bytes
    PREV_MANIFEST="$WORK/$PREV_MANIFEST_NAME"
    HAS_PREV=0
    REMOTE_BYTES=0
    if curl -fsSL "$BASE_URL/$MANIFEST_NAME" -o "$PREV_MANIFEST" 2>/dev/null; then
      HAS_PREV=1
      mapfile -t OLD_PARTS < <(awk '{print $2}' "$PREV_MANIFEST" | grep -E "$PART_REGEX" || true)
      if [ "${#OLD_PARTS[@]}" -gt 0 ] && gh release view "$TAG" -R "$REPO" --json assets > "$WORK/assets.json" 2>/dev/null; then
        REMOTE_BYTES="$(python3 - "$WORK/assets.json" "${OLD_PARTS[@]}" <<'PY'
import json, sys
assets = {a["name"]: a["size"] for a in json.load(open(sys.argv[1])).get("assets", [])}
print(sum(assets.get(p, 0) for p in sys.argv[2:]))
PY
        )"
      fi
    fi

    if [ "${FORCE_CCACHE_SAVE:-0}" != "1" ] && [ "${REMOTE_BYTES:-0}" -gt 52428800 ]; then
      MIN_ALLOWED=$(( REMOTE_BYTES * 80 / 100 ))
      if [ "$SIZE_BYTES" -lt "$MIN_ALLOWED" ]; then
        echo "::warning::[ccache-release] Refusing to overwrite healthy remote ccache ($(( REMOTE_BYTES / 1048576 )) MiB) with smaller local cache (${SIZE_MB} MiB < 80% threshold). Set FORCE_CCACHE_SAVE=1 to override."
        exit 0
      fi
    fi

    # Ensure rolling prerelease exists
    if ! gh release view "$TAG" -R "$REPO" >/dev/null 2>&1; then
      gh release create "$TAG" -R "$REPO" \
        --prerelease \
        --title "Rolling ccache ($TAG)" \
        --notes "Automated atomic rolling 20G ccache split chunks (public build artifacts only; zero secrets)."
    fi

    GEN="${GITHUB_RUN_ID:-$(date -u +%Y%m%d%H%M%S)}"
    PART_PREFIX="ccache-${GEN}.tar.part."
    MANIFEST="$WORK/$MANIFEST_NAME"
    : > "$MANIFEST"

    export WORK REPO TAG MANIFEST
    echo "[ccache-release] Streaming $CCACHE_DIR (${SIZE_MB} MiB, gen=${GEN}) in 1.8 GiB chunks to $REPO@$TAG..."
    tar -C "$CCACHE_DIR" -cf - . | split -b 1800m -d -a 3 \
      --filter='
        set -euo pipefail
        PART="$(basename "$FILE")"
        TMP_PART="$WORK/$PART"
        cat > "$TMP_PART"
        SHA="$(sha256sum "$TMP_PART" | awk "{print \$1}")"
        echo "$SHA  $PART" >> "$MANIFEST"
        echo "[ccache-release] Uploading $PART ($(du -h "$TMP_PART" | awk "{print \$1}"))..."
        ok=0
        for attempt in 1 2 3; do
          if gh release upload "$TAG" "$TMP_PART" -R "$REPO" --clobber; then
            ok=1
            break
          fi
          echo "[ccache-release] Upload $PART attempt $attempt failed; retrying in $((attempt * 5))s..." >&2
          sleep $((attempt * 5))
        done
        [ "$ok" -eq 1 ] || { echo "[ccache-release] Upload $PART failed after 3 attempts" >&2; exit 1; }
        rm -f "$TMP_PART"
      ' \
      - "$PART_PREFIX"

    # Preserve previous manifest as fallback pointer BEFORE switching primary manifest atomically
    if [ "$HAS_PREV" -eq 1 ]; then
      upload_with_retry "$PREV_MANIFEST"
    fi

    # Atomic switch: upload new primary manifest last (only after all new chunks succeeded)
    upload_with_retry "$MANIFEST"

    # Prune chunks not referenced by EITHER current or previous generation manifest
    mapfile -t KEEP_PARTS < <(
      {
        awk '{print $2}' "$MANIFEST"
        [ "$HAS_PREV" -eq 1 ] && awk '{print $2}' "$PREV_MANIFEST"
      } | grep -E "$PART_REGEX" | sort -u || true
    )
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
        echo "[ccache-release] Pruning stale asset $rp..."
        gh release delete-asset "$TAG" "$rp" -R "$REPO" --yes || true
      fi
    done

    echo "[ccache-release] Atomically published gen=${GEN} (${SIZE_MB} MiB) to $REPO@$TAG (previous gen preserved as fallback)."
    ;;

  *)
    echo "Unknown mode: $MODE (expected restore or save)" >&2
    exit 1
    ;;
esac
