#!/usr/bin/env bash
set -euo pipefail

# Persist and restore a large (20G+) ccache via a rolling GitHub Release using
# 1.8 GiB streaming split chunks (peak temp disk = 1.8 GiB, bypasses 10 GB actions/cache cap).
#
# Usage:
#   ccache-release.sh restore <repo> <tag> <ccache_dir>
#   ccache-release.sh save    <repo> <tag> <ccache_dir>

MODE="${1:?usage: ccache-release.sh <restore|save> <repo> <tag> <ccache_dir>}"
REPO="${2:?missing repo}"
TAG="${3:?missing tag}"
CCACHE_DIR="${4:?missing ccache_dir}"

BASE_URL="https://github.com/${REPO}/releases/download/${TAG}"
MANIFEST_NAME="ccache-manifest.txt"

case "$MODE" in
  restore)
    mkdir -p "$CCACHE_DIR"
    TMP_DIR="$(mktemp -d)"
    trap 'rm -rf "$TMP_DIR"' EXIT

    if ! curl -fsSL "$BASE_URL/$MANIFEST_NAME" -o "$TMP_DIR/$MANIFEST_NAME" 2>/dev/null; then
      echo "[ccache-release] No existing release manifest at $REPO@$TAG (first run or cold cache)."
      exit 2
    fi

    mapfile -t PARTS < <(awk '{print $2}' "$TMP_DIR/$MANIFEST_NAME" | grep -E '^ccache\.tar\.part\.[0-9]+$' || true)
    if [ "${#PARTS[@]}" -eq 0 ]; then
      echo "[ccache-release] Empty manifest at $REPO@$TAG."
      exit 2
    fi

    echo "[ccache-release] Downloading ${#PARTS[@]} ccache chunks from $REPO@$TAG in parallel..."
    printf '%s\n' "${PARTS[@]}" | xargs -P 4 -I {} bash -euo pipefail -c \
      'curl -fsSL --retry 4 --retry-delay 2 "'"$BASE_URL"'/{}" -o "'"$TMP_DIR"'/{}"'

    echo "[ccache-release] Verifying SHA-256 checksums..."
    (cd "$TMP_DIR" && sha256sum -c "$MANIFEST_NAME")

    echo "[ccache-release] Extracting chunks into $CCACHE_DIR..."
    (cd "$TMP_DIR" && cat "${PARTS[@]}" | tar -xf - -C "$CCACHE_DIR")
    du -sh "$CCACHE_DIR"
    echo "[ccache-release] Restore complete."
    ;;

  save)
    : "${GITHUB_TOKEN:?GITHUB_TOKEN is required for save}"
    if [ ! -d "$CCACHE_DIR" ]; then
      echo "[ccache-release] $CCACHE_DIR does not exist; skipping save."
      exit 0
    fi

    # Terminate any lingering compiler/build child processes by exact comm (-x) so we never match ccache-release.sh itself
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

    SIZE_MB="$(du -sm "$CCACHE_DIR" | awk '{print $1}')"
    if [ "${SIZE_MB:-0}" -lt 5 ]; then
      echo "[ccache-release] $CCACHE_DIR is only ${SIZE_MB}M; skipping save."
      exit 0
    fi

    # Reclaim disk space on / (/tmp) before streaming 1.8 GiB temp chunks (leave TierSQLFS caches untouched)
    sudo swapoff /swapfile 2>/dev/null || true
    sudo rm -f /swapfile 2>/dev/null || true

    # Ensure rolling prerelease exists
    if ! gh release view "$TAG" -R "$REPO" >/dev/null 2>&1; then
      gh release create "$TAG" -R "$REPO" \
        --prerelease \
        --title "Rolling ccache ($TAG)" \
        --notes "Automated rolling 20G ccache split chunks (public build artifacts only; zero secrets)."
    fi

    WORK="$(mktemp -d)"
    trap 'rm -rf "$WORK"' EXIT
    MANIFEST="$WORK/$MANIFEST_NAME"
    : > "$MANIFEST"

    export WORK REPO TAG MANIFEST
    echo "[ccache-release] Streaming $CCACHE_DIR (${SIZE_MB}M) in 1.8 GiB chunks to $REPO@$TAG..."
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
      - ccache.tar.part.

    # Upload atomic manifest last (with retries) so restores only read consistent chunk sets
    ok=0
    for attempt in 1 2 3; do
      if gh release upload "$TAG" "$MANIFEST" -R "$REPO" --clobber; then
        ok=1
        break
      fi
      echo "[ccache-release] Manifest upload attempt $attempt failed; retrying in $((attempt * 5))s..." >&2
      sleep $((attempt * 5))
    done
    [ "$ok" -eq 1 ] || { echo "[ccache-release] Manifest upload failed after 3 attempts" >&2; exit 1; }

    # Delete stale trailing parts from larger previous runs if any
    mapfile -t KEEP_PARTS < <(awk '{print $2}' "$MANIFEST")
    mapfile -t REMOTE_PARTS < <(gh release view "$TAG" -R "$REPO" --json assets --jq '.assets[].name' | grep -E '^ccache\.tar\.part\.[0-9]+$' || true)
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

    echo "[ccache-release] Saved ${#KEEP_PARTS[@]} chunks + $MANIFEST_NAME to $REPO@$TAG."
    ;;

  *)
    echo "Unknown mode: $MODE (expected restore or save)" >&2
    exit 1
    ;;
esac
