# Omarchy on NVIDIA Jetson AGX Thor

The NVIDIA Jetson AGX Thor (T5000, Tegra264) is an aarch64 developer kit whose
display, GPU and power stack comes from NVIDIA's L4T kernel and userspace
packages instead of the in-tree `linux-omarchy` kernel. The port's packages
(`raytone-thor-linux`, `raytone-thor-core`, `raytone-thor-graphics`,
`raytone-thor-firmware`, `raytone-thor-leetop-nic`, `raytone-thor-nft-modules`
and `raytone-thor-omarchy`) are supplied as a local package bundle to
`--package-dir`; `--thor` makes the unified aarch64 image boot and install
them on a Thor while keeping the plain `aarch64` image's `linux-omarchy` boot
on DGX Spark, RTX Spark and other ARM boards.

## Building

Build natively on an aarch64 host with Docker:

```bash
./bin/omarchy-iso-make --arch aarch64 --thor --package-dir /path/to/thor-bundle
# faster, uncompressed-package build:
./bin/omarchy-iso-make --arch aarch64 --fast --thor --package-dir /path/to/thor-bundle
```

The directory passed to `--package-dir` must hold the `raytone-thor-*` packages
and a `SHA256SUMS` covering every package; its packages are mounted read-only
as `/packages` and indexed as the `[platform]` repository. `--thor` cannot be
combined with `--snapdragon`, `--cix` or `--local-source`. The output is
`omarchy-<date>-aarch64-thor[-fast]-<channel>.iso`.

Use `--thor` for every aarch64 build that should also install on a Thor. The
image still carries the platform lists and hardware setup for DGX Spark (GB10),
RTX Spark (N1X) and other supported aarch64 boards; only the Thor kernel,
detector wrapper and package list are added.

## What is different from stock Omarchy

- **Kernel:** the live image carries both `linux-omarchy` and
  `raytone-thor-linux` (L4T, 6.8.12-1021-tegra). GRUB reads the SMBIOS product
  string (type 1, string 5), matches the measured Thor value
  `NVIDIA Jetson AGX Thor Developer Kit` with `regexp 'NVIDIA Jetson AGX Thor'`,
  and boots `raytone-thor-linux` on that board; on Thor the installer selects
  `raytone-thor-linux` as the target kernel and skips its missing `-headers`
  package. On other boards the same `Install` entry boots `linux-omarchy`.
- **Forced kernel entry:** the `--thor` GRUB menu shows for 5 s and carries a
  separate **Install (Jetson AGX Thor L4T kernel)** entry (`archlinux-thor`,
  in both `grub.cfg` and `loopback.cfg`) that always boots the L4T kernel, so a
  board whose SMBIOS string differs can still install. The generic `Install`
  entry and **Troubleshooting: Install on console (no kmscon)** stay available.
- **Live display:** `nv-load-display-modules.service` (from
  `raytone-thor-core`) is linked into the live airootfs and ordered before
  `getty@tty1.service`/`display-manager.service`, so `nvidia-drm` replaces the
  firmware framebuffer before kmscon draws the installer. The `--thor` GRUB
  menu also exposes **Install on console (no kmscon)** (`omarchy.nokmscon=1`).
- **Installation:** `raytone-omarchy-apply-system` runs Omarchy's system setup
  with the Thor overrides when present; on a Thor target the installer fails
  early if the target has no `/usr/bin/raytone-omarchy-apply-system` instead of
  silently falling back to the upstream setup, and also if the target lacks
  the PSEQ RTC blacklist and cmdline drop-in that `raytone-thor-omarchy`
  0.1.0-22+ ships (see the PSEQ RTC bullet). The same three files are checked
  in the image's `raytone-thor-omarchy` package in the offline mirror before
  the disk is touched, so an older bundle stops the install there rather than
  in the system finalizer after the disk has been repartitioned. The installed system boots
  `raytone-thor-linux` through systemd-boot UKIs. The port's
  `raytone-thor-omarchy` package enables the `raytone-thor-core` display, GPU,
  fan and power units (`nv-load-display-modules`, `nv-load-gpu-libs`,
  `nvfancontrol`, `nvpmodel`, `nvpower`, …) in the target during setup.
- **Firmware packaging:** `raytone-thor-firmware` owns
  `nvidia/tegra264/vic.bin`, which `linux-firmware-nvidia` also ships. On
  `--thor` builds the shared aarch64 lists use the other `linux-firmware-*`
  splits without `linux-firmware-nvidia`, and the RTX Spark / DGX Spark lists
  request `linux-firmware-nvidia` explicitly. `builder/thor/linux-firmware-splits`
  is installed into the image and is the only signal the installer's base delta
  uses to stand those splits in for the `linux-firmware` meta package; plain
  images have no such marker and keep upstream behaviour. The base delta adds
  `linux-firmware-nvidia` back on every target that is not a Thor (the other
  boards installed from the `--thor` image have no `raytone-thor-firmware` to
  conflict with, and a generic aarch64 board with an NVIDIA GPU needs its
  Nouveau firmware); only a Jetson AGX Thor target takes the splits without
  it. The live root cannot
  install `linux-firmware-nvidia` next to `raytone-thor-firmware`, so on
  `--thor` images `build-iso.sh` stages the package file in the live airootfs
  and `customize_airootfs.sh` unpacks its NVIDIA firmware (nouveau's GSP files
  for GB10 / RTX Spark) from it, leaving the Tegra firmware `raytone-thor-firmware`
  brings for the running L4T kernel.
- **Initramfs and squashfs:** the L4T kernel has no `cdrom`, `dm_snapshot`,
  `dm_integrity` modules and no `SQUASHFS_ZSTD`; `--thor` makes those
  mkinitcpio modules optional and builds the live, root and Try layers as xz
  squashfs. The root image is mounted/installed from the sfs rather than
  sealed zstd image. xz builds take more CPU time and temporary space than the
  zstd path.
- **Try Omarchy:** the `--thor` medium still carries the xz Try layer for the
  other boards, but the welcome offers Install only on a Thor. The Try session
  runs the live L4T kernel over the generic root image, which carries neither
  the Thor firmware nor the graphics userspace (`raytone-thor-graphics`) the
  desktop needs; `omarchy-try` refuses a Thor with that reason.
- **Initcpio hooks:** `raytone-thor-core` carries `fix-initcpio-l4t-modules.sh`
  (installed by the builder) to make the modules above optional for future
  kernel updates.
- **in-tree btusb for Thor Bluetooth (raytone-thor-omarchy 0.1.0-29):**
  the Realtek out-of-tree rtk_btusb that the NVIDIA BSP prefers fails to establish LE
  links for some BLE HID keyboards (HCI 0x3E). The Thor package blacklists rtk_btusb,
  comments out the BSP install btusb rule (kept commented again by an alpm hook),
  runs the in-tree btusb + btrtl (rtl_bt/rtl8852bu_fw.bin), keeps the BT USB device and
  its hub from autosuspending, and tells Omarchy's brightness path the Thor connectors
  have no DDC channel (no ddcutil probing).
- **Bluetooth recovery and silent module loads (raytone-thor-omarchy 0.1.0-30):**
  the RTL8852BU Bluetooth half can keep a wedged state across a warm reboot, so the
  next boot's btrtl firmware download times out ("hci0: command 0xfc20 tx timeout")
  and bluetoothd has no controller; `raytone-thor-bt-recover.service` (enabled, best
  effort, TimeoutStartSec=300) rebinds the USB device when no controller registers at
  boot. The package also masks the `ntsync` and `pkcs8_key_parser` module loads, which
  the L4T kernel does not provide.
- **Clock and the PSEQ RTC:** the L4T `nvvrs-pseq-rtc` module registers as
  `rtc0` several seconds into boot and sets the system clock from the board RTC
  (often 1970 when unset), undoing the `/usr/lib/clock-epoch` seed. On the live
  image gpg then rejects 2026 signing keys ("created in the future") and the
  installer's per-machine pacman keyring fails. `--thor` GRUB entries pass
  `module_blacklist=nvvrs-pseq-rtc,nvvrs_pseq_rtc` and the live root ships
  `/etc/modprobe.d/blacklist-nvvrs-pseq-rtc.conf`; the target-side blacklist
  (`/etc/modprobe.d/99-raytone-thor-rtc.conf`) and
  `/etc/cmdline.d/99-raytone-thor-rtc.conf` come from
  `raytone-thor-omarchy` 0.1.0-22, so the installer refuses a Thor target that
  lacks them (an older bundle whose installed system would reset its clock to
  1970 on reboot): the preflight checks the image's `raytone-thor-omarchy`
  package in the offline mirror before the disk is touched, and the system
  finalizer re-checks the installed target.
- **Hardware detection:** the live image's
  `/usr/share/omarchy-iso/omarchy-hw-platform` wrapper returns `aarch64-thor`
  for a device tree naming `nvidia,tegra264` and delegates all other boards to
  the runtime's own detector shipped beside it as
  `/usr/share/omarchy-iso/omarchy-hw-platform-core`.

## Target detector contract

The ISO only guarantees the live detector (`omarchy-hw-platform` wrapper and
`omarchy-hw-platform-core` under `/usr/share/omarchy-iso/`, which is installer
state). The package installed into the target from the runtime still reports
the upstream value (`aarch64`) until either Omarchy's main repository detects
Thor or the port's `raytone-thor-omarchy` package provides a target-side
`/usr/bin/omarchy-hw-platform`. The ISO does not copy its live wrapper into
the target, does not depend on `/usr/share/omarchy-iso/omarchy-hw-platform-core`
existing there, and does not have two packages own the same detector file.
Verified with the port package `raytone-thor-omarchy 0.1.0-20`; the installer
checks that the detector helper exists, not a package version, so the build
does not reject an older bundle that brings it (the system finalizer separately
requires the PSEQ RTC files added in 0.1.0-22, see above).

## USB boot

Write the ISO to a USB stick as usual (DD mode is the tested path; Ventoy did
not reliably pass the kernel command line on Thor) and press F11 at power-on to
pick the USB device. The GRUB menu shows the unified **Install** entry for 5 s;
a Thor selects its L4T kernel automatically by SMBIOS product name, the forced
`archlinux-thor` entry is available by hand, and the console troubleshooting
entry is available if kmscon does not repaint.

## Verified combination and known issues

- Verified ISO: `omarchy-2026.12.17-aarch64-thor-fast-quattro.iso`
  (sha256 `b22a3ccc31f84e41ce24a79ef3b97e7f7a4dd5a2c4bc2a778b96d5db7205b373`),
  built from the v17 ISO tree with `raytone-thor-omarchy 0.1.0-20` and
  `raytone-thor-core 39.2.1-5` in the bundle (bundle `SHA256SUMS` sha256
  `c9cbe8f68f651ac18d0e77a16c563a31952cd3b108a0ff53cf40f53c4b909468`).
  Installed from USB on a Thor; reboot reaches the Hyprland desktop.
- Known issue in that verified bundle: `nv-graphics.service` exits 1 because
  `/etc/X11/xorg.conf.pci` is absent (`nv-graphics.sh` copies it for X11).
  It does not affect the Wayland desktop; the port should conditionalise or
  disable that unit.
- That bundle predates the target-side PSEQ RTC files added in
  `raytone-thor-omarchy` 0.1.0-22: the system finalizer now refuses a Thor
  target that lacks them (see the PSEQ RTC bullet) instead of installing a
  system that would reboot to a 1970 clock. Use a 0.1.0-22+ bundle.
- The root and Try layers are xz squashfs and the root image is not sealed as
  zstd; expect a longer build than a plain aarch64 ISO.

## Notes

- The `--package-dir` bundle is external to this repository; build and test the
  Thor packages in the port repository (`raytone-lab/Omarchy-Thor-T5000`).
