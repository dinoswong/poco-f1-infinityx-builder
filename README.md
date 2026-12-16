# POCO F1 (`beryllium`) — Project Infinity-X (Android 17) Builder

GitHub Actions cloud build pipeline for **Project Infinity-X (Android 17, GApps)** targeting **Xiaomi POCO F1 (`beryllium`)** with Retrofit Dynamic Partitions and FBE v2 (`aes-256-xts:aes-256-cts:v2`).

## Files
- [`manifests/beryllium.xml`](manifests/beryllium.xml): Local manifest referencing `PocoF1-Resources` device, vendor, 4.19 kernel (`17.0`), and `hardware_xiaomi` (`17.0`) trees.
- [`.github/workflows/build-infinityx.yml`](.github/workflows/build-infinityx.yml): Manual (`workflow_dispatch`) build pipeline with disk cleanup, 24 GB swap, JVM memory cap, automatic `infinity_beryllium` rebranding, optional private signing keys, cert manifest export, and GitHub Releases upload.

## Signing Keys Architecture
To dirty-flash all future monthly security patch builds without wiping `/data` (while preserving all 68 official Infinity-X core + APEX override RSA keys, which exceed GitHub's 48 KB single-secret limit):

- All 68 private keys (`keys.mk`, `Android.bp`, `BUILD.bazel`, 10x 2048-bit core keys, 58x 4096-bit APEX override keys) are stored in the private repository **`dinoswong/poco-f1-signing-keys`**.
- This public builder accesses them exclusively via a **read-only SSH Deploy Key** stored in the encrypted Actions Secret **`SIGNING_KEYS_DEPLOY_KEY`**.
- Never commit private keys into this public repository.

## Running a Build
Go to **Actions → Build Infinity-X (POCO F1 beryllium) → Run workflow** and confirm inputs:
- `rom_branch`: `17`
- `with_gapps`: `true` (must match an existing GApps installation if migrating without reset)
- `build_type`: `userdebug` (or `user`)
- `jobs`: `2` (recommended on 16 GB GitHub runners to avoid linker/R8 OOM)

## Notes on Standard GitHub Runner Disk & RAM Limits
- Free GitHub runners provide **4 vCPU / 16 GB RAM** and limited root disk space (expanded to ~65–75 GB after cleanup, plus `/mnt` ephemeral SSD).
- The workflow allocates a 24 GB swapfile, caps `_JAVA_OPTIONS="-Xmx4g"`, runs shallow `--depth=1` sync, and prunes `.repo` git objects if free space gets tight before `m bacon`.
- **Persistent `ccache`**: Enabled with a `6G` compressed cap (fits within GitHub's 10 GB repo cache limit) via `actions/cache/restore@v4` + `if: always()` `actions/cache/save@v4`. `m bacon` runs under a `290m` soft timeout so even if a cold build approaches the 6-hour limit or hits a mid-build error, compiled objects are still saved for the next retry.
- Build outputs (`Project_Infinity-X-*.zip`, `boot.img`, and `build-certs.txt`) are uploaded to **GitHub Releases** automatically using the built-in `GITHUB_TOKEN`.
