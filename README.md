# POCO F1 (`beryllium`) — Project Infinity-X (Android 17) Builder

GitHub Actions cloud build pipeline for **Project Infinity-X (Android 17, GApps)** targeting **Xiaomi POCO F1 (`beryllium`)** with Retrofit Dynamic Partitions and FBE v2 (`aes-256-xts:aes-256-cts:v2`).

## Architecture & Files
- [`manifests/beryllium.xml`](manifests/beryllium.xml): Local manifest referencing matched Android 17 / Kernel 4.19 `Pruthvik007` device (`infinity-17`), vendor (`lineage-23.2`), kernel (`17.0`), `hardware/xiaomi` (`lineage-24.0`), MIUI Camera, and Sony Dolby trees.
- [`.github/workflows/build-infinityx.yml`](.github/workflows/build-infinityx.yml): Manual (`workflow_dispatch`) single-concurrency build pipeline featuring:
  - **TierSQLFS RO Source Offload** (`scripts/tiersqlfs-mount-build.sh`): Mounts immutable 2.09M-entry Android 17 source snapshot (`dinoswong/poco-f1-infinityx-source@src-a17-f9f1af981f8c`) read-only via pinned SHA-256 `tiersqlfs-tools-v3`, 24 GiB local `t3-cache` + 2 GiB fallback `http-cache`, skipping ~22 min `repo sync` and freeing >90 GiB on `/build`.
  - **Phase 1 Soong/Kati Graph Cache** (`scripts/phase1-graph-release.sh`): Persists and restores `/build/out` after `m nothing` (`soong-graph-beryllium-a17`), verified with `SOONG_ENFORCE_NO_REANALYSIS=true` in Run #15 (`50067173330`, 45s `m nothing`).
  - **Atomic Rolling 20 GiB `ccache`** (`scripts/ccache-release.sh`): Generation-versioned 1.8 GiB streaming chunks in `ccache-beryllium-a17` with atomic manifest switch, previous-generation rollback fallback, and monotonic shrink protection (Run #16 `50118684761` recorded 72.32% hit rate across 42,201 calls up to 52% progress).
  - **Memory & Swap Tuning**: `zswap` (`zstd`, `max_pool_percent=40`) + `36G` raw `/swapfile` directly on `/` + `SetGCPercent(60)` / `SetMemoryLimit(36GiB)` in `soong_build/main.go` + `_JAVA_OPTIONS="-Xmx4g"` + `-j4` Phase 2 compilation + 5h15m wall-clock soft timeout (`exit 124`).
  - **B+C Android Trimming** (`scripts/trim-android.sh`): Keeps `en_US zh_HK zh_TW zh_CN th_TH`, Core GMS, 32-bit, Dolby, and MIUI Camera while dropping unused compiled ROM apps and heavy Pixel AI GApps.
  - **Security Hardening** (`scripts/scan-private-keys.sh`): `persist-credentials: false`, zero `GITHUB_TOKEN` in build steps, pinned SHA-256 tools tarball & manifest verification, and fail-closed private key scanning (`.pk8` / PEM / PKCS#8 DER / exact key SHA-256 match) before uploading `phase1-graph`, `ccache`, or ROM releases.

## Signing Keys Architecture (Mandatory)
To dirty-flash all future monthly security patch builds without wiping `/data`, all **65** official Project Infinity-X private RSA keys (`keys.mk`, `Android.bp`, `BUILD.bazel`, **10×** 2048-bit core keys, **55×** 4096-bit APEX override keys) are required:

- Stored exclusively in the private repository **`dinoswong/poco-f1-signing-keys`**.
- Accessed via a **read-only SSH Deploy Key** stored in the encrypted Actions Secret **`SIGNING_KEYS_DEPLOY_KEY`** (mandatory — builds fail fast if unset).
- Never commit private keys or device `/data/system/packages.xml` into this public repository.

## Running a Build
Go to **Actions → Build Infinity-X (POCO F1 beryllium) → Run workflow** and confirm inputs:
- `rom_branch`: `17`
- `with_gapps`: `true` (must match existing GApps installation if migrating without reset)
- `build_type`: `userdebug` (or `user`)
- `trim_android`: `true`
- `jobs`: `4`
- `ccache_size_gb`: `20`
- `source_snapshot_repo`: `dinoswong/poco-f1-infinityx-source`
- `source_snapshot_tag`: `src-a17-f9f1af981f8c`
- `tools_tag`: `tiersqlfs-tools-v3`
- `build_target`: `bacon` (or `nothing` with `enforce_no_reanalysis=true` for cache-hit verification)

## Build Outputs
Successful `bacon` builds upload `Project_Infinity-X-*.zip`, `boot.img`, and `build-certs.txt` to **GitHub Releases** (`beryllium-a17-<run_id>`) after passing the fail-closed private key scan.
