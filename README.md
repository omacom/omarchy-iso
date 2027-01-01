# Omarchy ISO

[![Nightly ISO Build](https://github.com/omacom/omarchy-iso/actions/workflows/nightly-build.yml/badge.svg?branch=quattro)](https://github.com/omacom/omarchy-iso/actions/workflows/nightly-build.yml?query=branch%3Aquattro)

The Omarchy ISO is the supported way to install Omarchy on x86_64 and non-Apple aarch64 machines (Apple Silicon Macs install from macOS instead). It boots into the Omarchy Configurator to install a pre-built Arch Linux + Omarchy system, or — on x86_64 — lets you **Just try** Omarchy live without touching any drive.

## Get Omarchy

1. [Download the ISO](https://omarchy.org).
2. Write it to a USB stick. Use [balenaEtcher](https://etcher.balena.io/) on Mac or Windows, or [caligula](https://github.com/ifd3f/caligula) on Linux.
3. Turn off Secure Boot in the BIOS (leave TPM 2.0 enabled for automatic hardware-bound disk unlock).
4. Boot from the stick.
5. Press Return to start the install (or Space on x86_64 to try Omarchy live), then answer the configuration questions and select a drive.

The install takes seconds on fast modern hardware and up to 5 minutes on an older computer.

### Verify the download

Verify the ISO before you write it to the stick. The live ISO checks the BLAKE3 checksums of its bundled mirror and root image at boot and refuses a corrupt medium before touching the disk; verifying upfront saves flashing a bad stick and catches corruption in the live boot files too.

Every release ISO has a `.sha256` file and a `.sig` file next to it. Run these commands to download and verify the ISO of the latest release of [omacom/omarchy](https://github.com/omacom/omarchy/releases):

```bash
version=$(curl -fsSL https://api.github.com/repos/omacom/omarchy/releases/latest | jq -r .tag_name)
version=${version#v}
iso=omarchy-$version-x86.iso
curl -fLO "https://iso.omarchy.org/$iso"
curl -fsSLO "https://iso.omarchy.org/$iso.sha256"
sha256sum -c "$iso.sha256"
```

The checksum only catches a corrupted download. The `.sig` file proves that Omarchy built the ISO. Fetch the Omarchy signing key by its full fingerprint, then verify the ISO with GnuPG:

```bash
gpg --keyserver hkps://keys.openpgp.org --recv-keys 40DFB630FF42BCFFB047046CF0134EE680CAC571
curl -fsSLO "https://iso.omarchy.org/$iso.sig"
gpg --verify "$iso.sig" "$iso"
```

The output must say `Good signature from "Omarchy <pkgs@omarchy.org>"` and show the key `40DFB630FF42BCFFB047046CF0134EE680CAC571`. A warning that the key is not certified with a trusted signature is expected. It means only that you have not signed the key yourself.

### Reproduce a release ISO

Release ISOs built by CI ship a `<iso>.buildinfo` sidecar recording the `omarchy-iso` commit, channel, platform flags, `SOURCE_DATE_EPOCH`, and repository database SHA-256 digests. While the channel's mirror snapshot still matches the `db` hashes in `.buildinfo`, anyone can rebuild the ISO and verify the exact same SHA-256:

```bash
curl -fsSLO "https://iso.omarchy.org/$iso.buildinfo"
git checkout "$(awk -F= '$1=="commit"{print $2}' "$iso.buildinfo")"
SOURCE_DATE_EPOCH="$(awk -F= '$1=="source_date_epoch"{print $2}' "$iso.buildinfo")" \
  TZ=UTC LC_ALL=C.UTF-8 ./bin/omarchy-iso-make --arch x86_64 --no-cache --no-boot-offer
rebuilt=$(ls -t release/omarchy-*.iso | head -n1)
printf '%s  %s\n' "$(awk -F= '$1=="sha256"{print $2}' "$iso.buildinfo")" "$rebuilt" | sha256sum -c -
```

Pass `--rc` for a release candidate, `--arch aarch64` or `--snapdragon` for ARM images, and `--preset <code>` when `.buildinfo` lists a preset.

### More in the manual

- [Getting started](https://omarchy.org/manual/getting-started/): the install step by step, and installing for another owner.
- [Dual-boot install](https://omarchy.org/manual/dual-boot-install/): install Omarchy in the free space of a drive, beside Windows or another OS.
- [Unattended installs](https://omarchy.org/manual/unattended-installs/): let the ISO install itself from a configuration on a second drive, with no keyboard and no wizard.

# For maintainers

The rest of this file covers how to build, test, and publish the ISO, and how the installer works.

## Creating the ISO

The builder image is pinned by digest in `bin/omarchy-iso-make`; update it through review and build on a disposable host without credentials (pinning does not remove the container's `--privileged` access).

Run `./bin/omarchy-iso-make` to build into `./release`. By default it installs `omarchy` and `omarchy-settings` from the stable mirror. Pass `--edge` (or `--dev`) for `omarchy-dev` and `omarchy-settings-dev` tracking `quattro` from the edge mirror, `--rc` for the release-candidate channel, or `--fast` for minimal zstd compression (`-fast-<ref>.iso`, never selected by `omarchy-iso-release`). For local development against sibling checkouts:

```bash
./bin/omarchy-iso-make --local-source ../omarchy-installer ../omarchy-pkgs
```

Despite the folder name, the first argument is the Omarchy runtime checkout (commands, configs, themes, shell, migrations); the installer itself lives in this repository.

### Preset ISOs

`--preset <code>` builds `omarchy-<code>-*.iso` from `presets/<code>.json` (ISO 3166-1 alpha-2 code) to pre-answer installer questions. Each key is optional:

| Key | Value | Effect |
| --- | --- | --- |
| `language` | Omarchy language code (e.g. `zh-CN`, `da`) | Skips the language screen and runs the installer in that language. |
| `keyboard` | Setup-form keyboard label (e.g. `Chinese (Simplified, Pinyin)`) | Skips the keyboard screen and loads that layout for the disk password. |
| `timezone` | tzdata zone (e.g. `Asia/Shanghai`) | Skips the timezone question. |
| `region` | Omarchy region (`default/regions/<code>/`, currently `cn`) | Sets `/etc/omarchy/region` so `omarchy-apply-pacman` prefers that region's mirrors with `.org` as fallback. A timezone matching another profile — or Hong Kong, Macau, or Taiwan — still overrides it. |

The pre-disk summary lists only answers the user gave (and is skipped if only username and password remain). `presets/cn.json` builds the China ISO (Chinese, Pinyin/fcitx5 on a US layout, `Asia/Shanghai`, x86-only `*.omarchy.cn` mirrors); `test/unit/test_installer_i18n.py` validates every preset. Presets combine with channel flags and `--oem` (`--oem --preset cn` builds `omarchy-oem-cn-*.iso`, opening first-boot setup in Chinese). A preset language also removes the Ctrl+C owner-prep shortcut, and `omarchy-iso-release` publishes only `omarchy-[0-9]*` so preset ISOs are never released as the global image.

### aarch64

```bash
./bin/omarchy-iso-make --arch aarch64 --local-source ../omarchy-installer ../omarchy-pkgs
./bin/omarchy-iso-make --snapdragon --local-source ../omarchy-installer ../omarchy-pkgs
./bin/omarchy-iso-make --cix --local-source ../omarchy-installer ../omarchy-pkgs
```

The plain image (`--arch aarch64`) serves NVIDIA boards, Raspberry Pi, and other USB-booting hardware, and pre-packs the RTX Spark NVIDIA stack as a platform layer beside the root image. The Snapdragon image (`--snapdragon`, released as `omarchy-<version>-snapdragon.iso`) adds the Snapdragon live UKI (GRUB boots it on Snapdragon and `systemd-stub` matches the SMBIOS device tree; other boards boot the kernel directly), `linux-firmware-qcom`, `qcom-firmware-extract`, baked Qualcomm platform packages, and >1 GiB of OEM signed firmware. The CIX image (`--cix`) boots `linux-omarchy-cix` for Radxa Orion O6 / O6N boards and keeps board-specific early display modules, CMA/clock boot flags, and Mali firmware off the plain `aarch64` image (see [docs/radxa.md](docs/radxa.md)). Apple Silicon Macs install from macOS instead.

All aarch64 images default to the stable channel (`--rc` or `--edge` selects another via `configs/pacman-online-aarch64-<channel>.conf` and `arm-*mirror.omarchy.org`); plain and Snapdragon images build on `linux-omarchy` while `--cix` builds on `linux-omarchy-cix`, and `--package-dir` can place a test kernel or pinned packages ahead of the channel (see [docs/n1x.md](docs/n1x.md) and [docs/radxa.md](docs/radxa.md)). At install time, `omarchy-hw-platform` detects the board, extracts any matching platform layer, installs remaining platform packages from the offline mirror, and — on Snapdragon machines with Windows — copies vendor-signed firmware off the Windows partition before touching the disk. The build refuses a runtime missing the platform detector or the selected variant's hardware setup.

## Testing the ISO

- **Unit tests:** `./test/all` runs the fast, VM-free suite under `test/unit/` (cidata autoinstall, orchestrator phases, ISO builds, OEM bundles, boot/UKI setup, LUKS calibration, release tooling). Pass `--strict-skips` (enabled automatically when `CI` is set) to fail on any skipped test. CI runs the full suite with zero skips under both `LC_ALL=C.UTF-8` and `LC_ALL=tr_TR.UTF-8`. Requires `shellcheck` (`test/unit/shellcheck-test.sh`) and `aria2` (`test/unit/test_nsc_iso_artifact.py`).
- **Interactive VM boot:** `./bin/omarchy-iso-boot [release/omarchy.iso]`.
- **Dual-boot fixture:** `./bin/omarchy-iso-test-windows-disk [release/omarchy.iso]` builds a synthetic `/tmp` disk with an ESP, data partition, and unallocated space (no Windows) to exercise partition preservation.

### Acceptance testing

`./bin/omarchy-iso-test [release/omarchy.iso]` drives the real interactive install in a headless VM (QMP screendumps + OCR + virtual keystrokes), boots the installed system, and runs `test/acceptance` synced from `$OMARCHY_PATH`. Visual checkpoints (`success-<step>.png` / `failure-<step>.png`) and logs land in `test-runs/<iso>/runs/<timestamp>/` and open in `imv` (skip with `--no-preview`).

```bash
./bin/omarchy-iso-test release/omarchy.iso --install-only                              # build reusable base
./bin/omarchy-iso-test release/omarchy.iso --provision --install-only                  # deferred first-boot owner setup (also runs in CI)
./bin/omarchy-iso-test release/omarchy.iso --reuse-base --sync-omarchy ../omarchy      # iterate on tests
./bin/omarchy-iso-test release/omarchy-oem-*.iso --oem --oem-config acme/oem.json --install-only
```

With `--provision` (run in CI as `x86_64: deferred provisioning`), the harness installs without creating an owner account, drives first-boot setup on reboot, and checks the applied LUKS sector size and hostname. With `--oem`, it waits for the unattended factory install to reboot, drives first-boot owner setup (and the EULA flow when `--oem-config` is passed), and verifies the OEM bundle and acceptance record (`oem-setup.txt`).

### Integration testing

Scenarios in `test/integration.d/` install the ISO once (unattended via cidata) into a reusable base image and boot throwaway overlays with isolated firmware NVRAM (shared harness in `test/integration.d/base-test.sh`; artifacts in `test-runs/<iso>-integration-luks/runs/<timestamp>-<scenario>/`; every install is LUKS-encrypted and the harness types the passphrase at each boot; supports `--no-preview`).

```bash
./test/integration release/omarchy.iso                   # install once, run all scenarios
./test/integration release/omarchy.iso --reuse-base      # rerun against saved base
./test/integration release/omarchy.iso factory-reset     # single named scenario
```

- `factory-reset` fixtures Windows and foreign Linux boot entries on the ESP (and Limine entries on BIOS), runs `omarchy-system-factory-reset`, and asserts foreign entries survive while the old Omarchy identity is retired.
- `snapshot` creates a snapshot, mutates the root, boots into the read-only snapshot overlay on `systemd-boot` (or restores via `limine-snapper-restore` on Limine), restores, and verifies zero failed units.
- `boot-switch` tests reverting and completing the two-boot Limine to `systemd-boot` migration (`omarchy-boot-switch`) on UEFI, then enables Secure Boot on the migrated machine.
- `secure-boot` boots under SMM-enforced OVMF (`OVMF_CODE.secboot.4m.fd`), `swtpm` TPM 2.0, and Intel IOMMU to test `omarchy-boot-secure` Setup Mode, User Mode append, unsigned-kernel rejection, `sbctl` untracking, snapshots under Secure Boot, Windows ESP preservation, and teardown.
- `corrupt-image` flips one byte inside `omarchy-root.sfs` (located via `xorriso`) and checks that a failed `omarchy-root-image-verify.service` halts pre-flight with "re-flash" and leaves a disk containing an existing filesystem byte-for-byte unchanged (runs standalone with `OMARCHY_INTEGRATION_ISO`).

### Docker to Podman migration

This scenario needs an ISO built with the matching Podman runtime and settings, not the published Docker image. It runs in a disposable guest with Redis, PostgreSQL and a custom unprivileged worker. It checks that unsupported workloads abort preflight before any transfer, then verifies data, hard links, ACLs, resource limits, firewall backups and restart behavior. Run it explicitly against the local build:

```bash
./bin/omarchy-iso-make --local-source ../omarchy ../omarchy-pkgs --no-boot-offer
./test/integration release/omarchy-*-x86_64-local.iso local-source/podman-migration --no-preview
```

### Upgrade testing

`test/upgrade-test` types the disk passphrase at the installed system's first boot, turns on Passwordless Login (before the update, or after it when only the target channel has it), switches the system to another channel via `omarchy-channel-set`, reboots, and checks exit status, skipped migrations, channel and Omarchy package updates, booted kernel, failed units, desktop/shell theme, wallpaper, and `systemd-boot` or Limine boot config, writing `report.md` and before/after screenshots to the evidence folder.

```bash
./test/integration release/omarchy.iso boot                                # pass --release-iso for shipped ISOs
./test/upgrade-test test-runs/omarchy-integration-luks edge upgrade-evidence    # edge or rc
./test/upgrade-test --secure-boot test-runs/omarchy-integration-luks rc upgrade-evidence
gh workflow run upgrade-test.yml -f to=edge                                # add -f from=<version> for older releases
gh workflow run upgrade-test.yml -f to=rc -f from=4.5.0 -f secure_boot=true
```

Pass `--secure-boot` (or `-f secure_boot=true` in `upgrade-test.yml`) to verify the post-upgrade Secure Boot path. That mode requires `swtpm` and `OVMF_CODE.secboot.4m.fd`, adds two boots to switch from Limine to `systemd-boot` when needed, boots SMM OVMF with TPM 2.0 and Intel IOMMU in Setup Mode to run `omarchy-boot-secure enable --yes`, and reboots once more under enforcing Secure Boot to assert all 14 `omarchy-boot-secure status` checks and zero failed units.

Pass `--release-iso` to `test/integration` when starting from a shipped release (such as `4.0.6`) so legacy first-boot `ConditionNeedsUpdate=` units are noted rather than failed. The workflow posts and updates a PR comment when run on a PR branch.

### Release rehearsal and RC validation

Twice a day, "Install test" builds `quattro`'s tip as a release using `test/rehearsal-pins` (`bin/omarchy-pkgs release rc`, lockstep `omarchy-boot-systemd`, `--local-source --rehearsal` producing `*-rehearsal.iso`, all other packages from edge) and runs every install job. Trigger or build it manually:

```bash
gh workflow run install-test.yml --ref <branch> -f channel=rehearsal
./test/rehearsal-pins x86_64 /path/to/rehearsal && ./bin/omarchy-iso-make --local-source /path/to/rehearsal/omarchy /path/to/rehearsal/omarchy-pkgs --rehearsal
```

Validate a feature release candidate cut from `quattro` in this order (example `4.6.0-rc1`):

```bash
gh workflow run install-test.yml -R omacom/omarchy-iso --ref quattro -f channel=rehearsal  # 1. before cutting RC
gh workflow run install-test.yml -R omacom/omarchy-iso --ref quattro -f channel=rc         # 2. fresh x86_64 + aarch64 RC install
gh workflow run upgrade-test.yml -R omacom/omarchy-iso --ref quattro -f to=rc -f from=4.5.0 # 3. latest release -> RC (wait to finish)
gh workflow run upgrade-test.yml -R omacom/omarchy-iso --ref quattro -f to=rc -f from=4.0.6 # 4. older supported series & prior RC
```

Finish the fresh `rc` install and upgrade runs before publishing the next candidate to `rc`. Always pass `from`, and run one upgrade workflow at a time (a new run on the same branch cancels the one in progress). `upgrade-test.yml` tests x86_64 only, with Passwordless Login on so the reboot unlocks by itself — verify an aarch64 upgrade, and an upgrade that unlocks at the passphrase prompt, manually in a VM.

## Releasing and publishing

- **Build all 6 release ISOs in CI:** Run **Build release ISOs** (`gh workflow run build-release-isos.yml -R omacom/omarchy-iso --ref <branch> -f channel=rc -f version=4.6.0rc2`) to resolve `SOURCE_DATE_EPOCH` from `/lastsync` and `omarchy.db`, build `x86_64`, `aarch64`, and Snapdragon (global + `--preset cn`) natively in parallel on Namespace, record `<iso>.buildinfo` alongside `<iso>.sha256`, and store them privately in the workspace (`nsc artifact download --namespace github --resume --unpack ...`).
- **Full release:** `./bin/omarchy-iso-release VERSION` builds, signs, checksums, and uploads an x86_64 ISO (does not run tests). Pass `--arch aarch64`, `--snapdragon`, `--preset cn`, `--rc`, or `--no-make` (publishes the latest existing build).
- **Sign:** `./bin/omarchy-iso-sign <release/omarchy.iso> [iso...]` writes `<iso>.sig` for each ISO using a single read of the signing key from the shared Omarchy 1Password vault.
- **Upload:** `./bin/omarchy-iso-upload <release/omarchy.iso>` uploads the ISO plus adjacent `.sig`, `.sha256`, and optional `.buildinfo` sidecars to R2 (configure rclone first via `./bin/omarchy-iso-rclone-config`). Uploads are write-once: re-uploading the same bytes succeeds and keeps the first published signature, while different bytes under an existing name are refused so CDN-cached images and checksums cannot drift.

### What is published, and where

| What | Where | When |
| --- | --- | --- |
| Release ISO | `https://iso.omarchy.org/omarchy[-<preset>]-<version>-{x86,aarch64,snapdragon}.iso` (before 4.5.0: `omarchy-<version>.iso`) | Each release |
| Edge ISO | `https://nightly.omarchy.org/edge/<version>/omarchy-edge-<version>.iso`, `.../edge-aarch64/<version>/omarchy-edge-<version>-aarch64.iso` and `.../edge-snapdragon/<version>/omarchy-edge-<version>-snapdragon.iso` | Every night |
| VM image of edge (x86_64) | `https://nightly.omarchy.org/edge/<version>/omarchy-edge-<version>.qcow2` | Every night |
| VM image of the latest release | `https://nightly.omarchy.org/stable/<version>/<run>/omarchy-<version>.qcow2` | Once per release |
| Cloud images (`edge`, `rc`, `stable`) | `https://nightly.omarchy.org/cloud-<track>[-aarch64]/<release>/omarchy-cloud-<track>-<version>-<arch>.{qcow2,raw.zst}` | Nightly + hourly when `omarchy` / `omarchy-dev` changes |
| `latest.json` | `https://nightly.omarchy.org/<channel>/latest.json` (`edge`, `edge-aarch64`, `edge-snapdragon`, `stable`, `cloud-edge{,-aarch64}`, `cloud-rc{,-aarch64}`, `cloud-stable{,-aarch64}`) | With each published build |

Every ISO and VM image ships with a `.sha256` sidecar (release ISOs also have `.sig` and optional `.buildinfo`; sealed VM images have an `unpacked/` folder). On `nightly.omarchy.org`, published files are immutable; only `latest.json` updates, written last after CDN readback verification.

### Nightly builds and `latest.json`

`.github/workflows/nightly-build.yml` runs daily at `00:01 UTC` across ten lanes — `edge` (x86_64 ISO + VM image from `omarchy-dev`), `edge-aarch64` (`--arch aarch64 --edge`, ISO only, plus RTX Spark install test), `edge-snapdragon` (`--snapdragon --edge`, ISO only), `stable` (downloads and GPG-verifies the latest release ISO from `iso.omarchy.org` to seal a VM image), and six cloud lanes (`cloud-edge`, `cloud-rc`, and `cloud-stable`, each for `x86_64` and `aarch64`). An hourly `*:17` schedule (and the `cloud_only` manual dispatch input) checks `pkgs.omarchy.org/{edge,rc,stable}/{x86_64,aarch64}/omarchy.db` against each channel's `latest.json` and rebuilds only the cloud lanes whose Omarchy package version changed.

Every ISO passes the PR install test, and x86_64 channels also pass `test/vm-image/vm-seal` and `test/vm-image/vm-verify` before publishing. The image's disk is encrypted like any install, and `vm-seal` turns on Passwordless Login so it boots without a prompt; its passphrase and key are public, so that encryption protects nothing. Only the separate publish job holds the bucket key, and it runs only on `quattro` (on schedule, or manually when `publish` is enabled; default `false`). `test/vm-image/nightly-plan` and `test/vm-image/nightly-layout` drive the layout and `latest.json`, tested by `test/unit/nightly-test.sh`.

| Field | What it is |
| --- | --- |
| `version`, `channel`, `arch` | Date + run number (`2026.10.09.431`) or release (`4.0.4`); channel name; `arch: "aarch64"` on ARM channels (omitted on x86_64). |
| `built_at`, `url`, `sha256`, `size` | UTC write timestamp; installed ISO URL (nightly or `iso.omarchy.org`), SHA-256, and byte size. |
| `iso_commit`, `omarchy_version`, `omarchy_commit`, `kernel` | `omarchy-iso` commit, Omarchy package version, Omarchy commit (empty on `stable`), and `uname -r`. |
| `vm.url`, `vm.sha256`, `vm.size`, `vm.unpacked`, `vm.unpacked_files` | VM `.qcow2` metadata and `unpacked/` folder URL + file list (`edge` and `stable` only). |
| `vm.user`, `vm.password`, `vm.ssh` | Desktop/`sudo` credentials and key-only SSH notice (`edge` and `stable` only). |

## How the install works

- **Live boot & Just try:** Interactive media boot into the Omarchy Configurator inside `kmscon`. On x86_64 consumer ISOs, the welcome screen also offers **Just try**, which soft-reboots (`systemctl soft-reboot`) into a live Omarchy desktop over a tmpfs + `omarchy-root.sfs` + `omarchy-try.sfs` overlay without touching any disk.
- **Background prep units:** Once the greeter draws its logo (`omarchy-greeter-ready.service`, released immediately on unattended and OEM paths), background units verify the medium's BLAKE3 checksums (`omarchy-mirror-verify.service`, `omarchy-root-image-verify.service`), calibrate LUKS Argon2id (`omarchy-luks-calibrate.service`), pre-build a per-machine pacman keyring, and warm the page cache.
- **Disk, encryption, and root image:** During interactive installs, once the user confirms the account passphrase, the configurator pre-bakes a 16 MiB inline LUKS2 header in `/run` while disk selection and confirmation continue. Before touching any disk, the orchestrator checks the verification verdicts, partitions the target, and encrypts it. When a validated pre-baked header matches the passphrase and target policy (full-disk or free-space), the orchestrator writes that header directly, opens the mapper with its volume key, and deletes the temporary files right away. Unattended installs, deferred provisioning, low-RAM hosts, and mismatches fall back to formatting on target using cached LUKS Argon2id calibration when valid. On capable machines (at least 4 CPUs, 4 GiB usable RAM, and 2.5 GiB available RAM), full-disk fallback defers slot-0 Argon2id enrollment to a background thread in parallel with the rest of the install and removes the temporary slot before `@factory`. The orchestrator then writes the pre-built Arch Linux + Omarchy btrfs root image (`omarchy-root.sfs`) in parallel with `omarchy-image-write`.
- **System setup, boot, and handoff:** The orchestrator assigns a fresh filesystem ID, grows the filesystem and reshapes its subvolumes, extracts any matching pre-packed hardware/platform layer and installs remaining per-machine packages from the bundled offline mirror, creates the user, and runs `omarchy-apply-system` in the chroot. Boot setup (`systemd-boot` on UEFI, Limine on BIOS, Intel T2 Macs and installs into partitions made beforehand; a free-space install beside Windows gets systemd-boot on Windows' own ESP, which lists Windows by itself, with its boot images on an XBOOTLDR partition of its own) then runs in parallel with `omarchy-provision-user` (or defers user setup to first boot), followed by boot validation, a read-only `@factory` btrfs snapshot, optional TPM2+PIN disk-unlock enrollment (on non-deferred TPM 2.0 installs), and target unmount/close so the stick can be removed before rebooting.

## Guides

- [USB boot](docs/usb-boot.md) — the ISO's partition layout, which firmware offers a fixed-disk stick, and what to do when a stick doesn't boot.
- [VM images](docs/vm-images.md) — booting nightly and release `.qcow2` images with QEMU, `vm-boot`, or libvirt, and injecting SSH keys via SMBIOS credentials.
- [Autoinstall](docs/autoinstall.md) — unattended installs from a `cidata` drive, SSH and Tailscale provisioning, region selection, and Proxmox setup.
- [OEM ISO](docs/oem.md) — factory installation media, and the OEM's license agreement.
- [Translations](docs/translations.md) — installer language catalogs, `kmscon` XKB/CJK rendering, and Terminus console fallbacks.
- [NVIDIA RTX Spark laptops](docs/n1x.md) — normal and dev-SSH aarch64 builds, platform differences, and hardware notes for RTX Spark laptops.
- [Radxa Orion O6 / O6N](docs/radxa.md) — CIX Sky1 `--cix` image builds on `linux-omarchy-cix`, firmware/BIOS settings, and serial debug notes.
