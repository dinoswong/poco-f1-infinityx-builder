#!/usr/bin/env bash
set -euo pipefail

# Apply B-layer (compiled ROM bloat + locales) and C-layer (heavy Pixel GApps bloat)
# trimming cleanly for POCO F1 (beryllium) Infinity-X Android 17.
# Fully compatible with both normal RW /build/rom and TierSQLFS RO mount (via bind-mount).
#
# Preserves: Core GMS (Play Services/Store/GSF/WebView/Gboard for banking & Google apps),
# 32-bit (armeabi-v7a), Dolby, MIUI Camera, and all core system/framework dependencies.
#
# Required env:
#   BUILD_DIR        e.g. /build/rom
# Optional env:
#   IS_RO_OFFLOAD    0 or 1 (default 0)

: "${BUILD_DIR:?BUILD_DIR is required}"
IS_RO_OFFLOAD="${IS_RO_OFFLOAD:-0}"

ensure_writable_file() {
  local rel="$1"
  local full="$BUILD_DIR/$rel"
  [ -f "$full" ] || return 0
  if [ "$IS_RO_OFFLOAD" -eq 1 ] && ! mountpoint -q "$full" 2>/dev/null; then
    local dst="/build/patches/$rel"
    mkdir -p "$(dirname "$dst")"
    cp -a "$full" "$dst"
    sudo mount --bind "$dst" "$full"
  fi
}

echo "=== [Trim B-Layer] Locales, unused compiled apps (incl. FaceUnlock/GameSpace/Nfc/Themes) ==="
DT_MK_REL="device/xiaomi/beryllium/infinity_beryllium.mk"
ensure_writable_file "$DT_MK_REL"
if [ -f "$BUILD_DIR/$DT_MK_REL" ] && ! grep -q '# === TRIM_ANDROID_BC ===' "$BUILD_DIR/$DT_MK_REL"; then
  cat >> "$BUILD_DIR/$DT_MK_REL" <<'EOF'

# === TRIM_ANDROID_BC ===
# Restrict locales from 80+ down to English + Chinese (HK/TW/CN) to cut aapt2 build time & APK size
PRODUCT_LOCALES := en_US zh_HK zh_TW zh_CN
CUSTOM_LOCALES :=

# Filter out unused compiled AOSP/Infinity-X packages (POCO F1 has no NFC; user uses GCam/Google Messages)
TRIM_DROP_PACKAGES := \
    GameSpace \
    Aperture \
    Glimpse \
    BCR \
    Camelot \
    Recorder \
    AudioFX \
    Updater \
    UpdaterGMSOverlay \
    OmniJaws \
    OmniStyle \
    AxSandbox \
    AxQuickLook \
    AxThemeStore \
    MagicPortraitWallpapers \
    ColumbusService \
    FaceUnlock \
    NfcNci \
    NfcOverlay \
    messaging \
    Stk

PRODUCT_PACKAGES := $(filter-out $(TRIM_DROP_PACKAGES), $(PRODUCT_PACKAGES))
PRODUCT_DEXPREOPT_SPEED_APPS := $(filter-out $(TRIM_DROP_PACKAGES), $(PRODUCT_DEXPREOPT_SPEED_APPS))
EOF
  echo "Applied B-layer package/locale trim to $DT_MK_REL"
fi

COMMON_MK_REL="vendor/infinity/config/common.mk"
if [ -f "$BUILD_DIR/$COMMON_MK_REL" ]; then
  ensure_writable_file "$COMMON_MK_REL"
  python3 - "$BUILD_DIR/$COMMON_MK_REL" <<'PYEOF'
import sys

path = sys.argv[1]
lines = open(path, "r", encoding="utf-8").readlines()
targets = (
    "include packages/overlays/Themes/themes.mk",
    "vendor/pixel/themepicker/products/themepicker.mk",
    "vendor/pixel/sounds/products/sounds.mk",
)
changed = 0
out = []
for line in lines:
    stripped = line.strip()
    if not stripped.startswith("#") and any(t in stripped for t in targets) and not stripped.endswith("\\"):
        out.append("# [TRIM_ANDROID] " + line)
        changed += 1
    else:
        out.append(line)
open(path, "w", encoding="utf-8").writelines(out)
print(f"Commented out {changed} standalone bloat includes in {path}")
PYEOF
fi

echo "=== [Trim C-Layer] Strip heavy Pixel GApps bloat while preserving Core GMS ==="
GMS_MK_REL="vendor/pixel/gms/common/common-vendor.mk"
if [ -f "$BUILD_DIR/$GMS_MK_REL" ]; then
  ensure_writable_file "$GMS_MK_REL"
  python3 - "$BUILD_DIR/$GMS_MK_REL" <<'PYEOF'
import sys

path = sys.argv[1]
lines = open(path, "r", encoding="utf-8").readlines()

# Prefix list of heavy non-core Pixel GApps to drop (~750-900 MB on /product).
# Core GMS (PrebuiltGmsCore, Phonesky, GoogleServicesFramework, GoogleExtServices,
# WebViewGoogle, TrichromeLibrary, LatinIMEGooglePrebuilt, SetupWizard) is preserved.
drop_prefixes = (
    "Velvet",
    "DevicePersonalization",
    "GoogleTTS",
    "talkback",
    "SwitchAccess",
    "DeviceIntelligence",
    "Wellbeing",
    "DevicePolicy",
    "SettingsIntelligence",
    "WallpaperAI",
    "WallpaperEmoji",
    "Chrome",
    "PrebuiltDeskClockGoogle",
    "GoogleContacts",
    "AndroidAutoStub",
)

removed = []
out = []
for line in lines:
    stripped = line.strip()
    token = stripped.rstrip("\\").strip()
    is_pkg_line = (
        token
        and not token.startswith("#")
        and "=" not in token
        and ":" not in token
        and "/" not in token
        and " " not in token
        and any(token.startswith(p) for p in drop_prefixes)
    )
    if is_pkg_line:
        had_cont = stripped.endswith("\\")
        removed.append(token)
        # If this removed line terminated a continuation block (no trailing '\'),
        # strip the trailing '\' from the previous emitted non-empty line so Make stays valid.
        if not had_cont:
            for i in range(len(out) - 1, -1, -1):
                prev = out[i]
                ps = prev.rstrip("\r\n")
                if not ps.strip() or ps.strip().startswith("#"):
                    continue
                if ps.rstrip().endswith("\\"):
                    out[i] = ps.rstrip()[:-1].rstrip() + "\n"
                break
        continue
    out.append(line)

open(path, "w", encoding="utf-8").writelines(out)
print(f"Trimmed {len(removed)} heavy Pixel GApps entries from {path}: {', '.join(removed)}")
PYEOF
else
  echo "Notice: $GMS_MK_REL not found; skipping C-layer GApps trim."
fi

echo "=== Android B+C trim complete ==="
