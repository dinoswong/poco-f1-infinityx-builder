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
    chmod u+w "$dst"
    sudo mount --bind "$dst" "$full"
  fi
}

LOCALES_KEEP="en_US zh_HK zh_TW zh_CN th_TH"

echo "=== [Trim B-Layer] Locales (en/zh/th) + unused compiled apps (incl. FaceUnlock/GameSpace/Nfc/Themes) ==="
DT_MK_REL="device/xiaomi/beryllium/infinity_beryllium.mk"
ensure_writable_file "$DT_MK_REL"
if [ -f "$BUILD_DIR/$DT_MK_REL" ] && ! grep -q '# === TRIM_ANDROID_BC ===' "$BUILD_DIR/$DT_MK_REL"; then
  cat >> "$BUILD_DIR/$DT_MK_REL" <<EOF

# === TRIM_ANDROID_BC ===
# Restrict default locales to English + Chinese (HK/TW/CN) + Thai
PRODUCT_LOCALES := ${LOCALES_KEEP}
CUSTOM_LOCALES :=
EOF
  echo "Applied B-layer locale override to $DT_MK_REL"
fi

# Override inherited AOSP languages_*.mk directly so deferred inherit-product does not append 75+ extra locales
for lang_mk in \
  "build/make/target/product/languages_full.mk" \
  "build/make/target/product/languages_default.mk"; do
  if [ -f "$BUILD_DIR/$lang_mk" ]; then
    ensure_writable_file "$lang_mk"
    python3 - "$BUILD_DIR/$lang_mk" "$LOCALES_KEEP" <<'PYEOF'
import sys

path, locales = sys.argv[1], sys.argv[2]
lines = open(path, "r", encoding="utf-8").readlines()
out = []
in_locales = False
replaced = False
for line in lines:
    stripped = line.strip()
    if in_locales:
        if not stripped.endswith("\\"):
            in_locales = False
        continue
    if not stripped.startswith("#") and stripped.startswith("PRODUCT_LOCALES") and ("=" in stripped):
        out.append(f"PRODUCT_LOCALES := {locales}\n")
        replaced = True
        if stripped.endswith("\\"):
            in_locales = True
        continue
    out.append(line)
if not replaced:
    out.append(f"\nPRODUCT_LOCALES := {locales}\n")
open(path, "w", encoding="utf-8").writelines(out)
print(f"Trimmed PRODUCT_LOCALES in {path} -> {locales}")
PYEOF
  fi
done

# Directly strip unused compiled packages and bloat includes from inherited vendor/device .mk files
# (AOSP inherit-product is deferred, so filter-out inside infinity_beryllium.mk cannot strip inherited packages)
B_LAYER_MK_CANDIDATES=(
  "vendor/infinity/config/common.mk"
  "vendor/infinity/config/common_full_phone.mk"
  "vendor/infinity/config/common_mobile.mk"
  "vendor/infinity/config/common_mobile_full.mk"
  "vendor/infinity/config/common_full.mk"
  "device/xiaomi/sdm845-common/sdm845.mk"
)

for mk_rel in "${B_LAYER_MK_CANDIDATES[@]}"; do
  [ -f "$BUILD_DIR/$mk_rel" ] || continue
  ensure_writable_file "$mk_rel"
  python3 - "$BUILD_DIR/$mk_rel" <<'PYEOF'
import sys

path = sys.argv[1]
lines = open(path, "r", encoding="utf-8").readlines()

drop_includes = (
    "include packages/overlays/Themes/themes.mk",
    "vendor/pixel/themepicker/products/themepicker.mk",
    "vendor/pixel/sounds/products/sounds.mk",
)

# Exact package tokens to drop (Dolby, MIUI Camera, Core GMS, 32-bit are preserved)
drop_pkgs = {
    "GameSpace",
    "Aperture",
    "Glimpse",
    "BCR",
    "Camelot",
    "Recorder",
    "AudioFX",
    "Updater",
    "UpdaterGMSOverlay",
    "OmniJaws",
    "OmniStyle",
    "AxSandbox",
    "AxQuickLook",
    "AxThemeStore",
    "MagicPortraitWallpapers",
    "ColumbusService",
    "FaceUnlock",
    "NfcNci",
    "NfcOverlay",
    "messaging",
    "Stk",
}

removed_pkgs = []
commented_includes = 0
out = []
for line in lines:
    stripped = line.strip()
    if not stripped.startswith("#") and any(t in stripped for t in drop_includes) and not stripped.endswith("\\"):
        out.append("# [TRIM_ANDROID] " + line)
        commented_includes += 1
        continue

    token = stripped.rstrip("\\").strip()
    is_pkg_line = (
        token
        and not token.startswith("#")
        and "=" not in token
        and ":" not in token
        and "/" not in token
        and " " not in token
        and token in drop_pkgs
    )
    if is_pkg_line:
        had_cont = stripped.endswith("\\")
        removed_pkgs.append(token)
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

if removed_pkgs or commented_includes:
    open(path, "w", encoding="utf-8").writelines(out)
    print(f"Trimmed {path}: includes={commented_includes}, packages={len(removed_pkgs)} ({', '.join(removed_pkgs)})")
PYEOF
done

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
