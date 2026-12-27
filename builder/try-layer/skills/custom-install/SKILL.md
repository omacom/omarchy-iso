---
name: custom-install
description: >
  Perform a custom or dual-boot Omarchy Linux installation directly from a live
  Try Omarchy session alongside any existing operating system (Windows, another
  Linux distribution, macOS on Intel/T2 Macs, or a secondary/custom disk layout).
  Use when the user asks to install Omarchy from Try Omarchy, shrink or resize
  an existing partition, dual-boot Omarchy, share or create an EFI partition, or
  integrate Omarchy with GRUB, systemd-boot, or Limine.
---

# Custom & Dual-Boot Omarchy Install (from Try Omarchy)

This Try Omarchy session runs in RAM over the live ISO and exposes the official
Omarchy installer read-only (`/usr/local/bin/omarchy-iso-install`,
`/usr/share/omarchy-iso`, live ISO tools in `/usr/local/lib/omarchy-live/usr/bin`,
and the boot medium at `/usr/local/lib/omarchy-live/bootmnt`). Always hand the
actual OS installation to `omarchy-iso-install` rather than pacstrapping by hand
so the installed system gets Omarchy's pre-built root image, hardware layers,
kernel selection, boot validation, and `@factory` snapshot.

## 1. Inspect the machine first (strictly read-only)

Never mutate any disk before inspecting the full layout and getting explicit user
approval on a concrete Before/After plan:

- Identify and **never touch** the live boot medium:
  `findmnt -no SOURCE /usr/local/lib/omarchy-live/bootmnt` (or `/run/archiso/bootmnt`)
  and `lsblk -no PKNAME <src>`.
- Inspect firmware, disks, partition tables, filesystems, and existing boot entries:
  - `ls /sys/firmware/efi` (UEFI vs BIOS) and `efibootmgr -v`
  - `lsblk -bpno NAME,TYPE,SIZE,MODEL,TRAN,PTTYPE,FSTYPE,LABEL,PARTLABEL,PARTUUID,UUID,MOUNTPOINT`
  - `sudo sfdisk -d /dev/<disk>` (exact sector spans and unallocated gaps)
- Inspect existing ESPs read-only (`mount -t vfat -o ro /dev/<esp> /tmp/esp`) to
  see what is already installed (Windows Boot Manager, GRUB, `systemd-boot`,
  Limine, rEFInd, Apple) and how much free space the ESP has.
- Inspect existing Linux partitions read-only (`-o ro,noload` for ext4,
  `-o ro,norecovery` for btrfs/xfs) to check `/etc/os-release` and whether the
  host distro owns `/boot/grub/grub.cfg` + `/etc/grub.d/40_custom`.

Summarize what you found in plain language and present clear layout options
(dedicated 2 GiB Omarchy ESP vs. sharing a large existing ESP, partition sizes,
bootloader strategy). Note that Omarchy enforces LUKS2 full-volume encryption on
every install.

## 2. Making space safely (OS-agnostic)

Live ISO partitioning/resize tools (`ntfsresize`, `sgdisk`, `parted`, `arch-chroot`,
etc.) are available by adding `/usr/local/lib/omarchy-live/usr/bin` to `PATH` and
`/usr/local/lib/omarchy-live/usr/lib` to `LD_LIBRARY_PATH`:
```bash
export PATH="$PATH:/usr/local/lib/omarchy-live/usr/bin"
export LD_LIBRARY_PATH="${LD_LIBRARY_PATH:+$LD_LIBRARY_PATH:}/usr/local/lib/omarchy-live/usr/lib"
```

**Golden rules:**
- Confirm the exact target disk, partition, old size, and new size with the user
  before running any mutating command.
- Always leave at least **32 GiB** for Omarchy root (plus **2 GiB** if creating a
  dedicated Omarchy ESP), aligned to 1 MiB boundaries (`1048576` bytes).
- Always shrink the **filesystem first** to slightly below or equal to the new
  partition size, then shrink the **partition table entry** (`sfdisk --no-reread -N <num> /dev/<disk>`),
  then `partprobe` + `udevadm settle`. Never shrink a partition smaller than its
  filesystem.

**Per-OS / per-filesystem rules:**
- **Unallocated free space already exists:** use it directly with `free_space_plan`.
- **Windows (NTFS):**
  - Check for BitLocker first (`blkid -p -s TYPE -o value <part>` or `-FVE-FS-`
    in the first 512 bytes). If BitLocker is enabled, **stop** and instruct the
    user to decrypt in Windows first.
  - Run `ntfsresize --info --force --no-progress-bar <part>` and
    `ntfsresize --no-action --force --size <bytes> <part>`. If Windows
    hibernation / Fast Startup or a dirty volume is reported, **stop** and tell
    the user to boot Windows, run `chkdsk /f` or `shutdown /s /f /t 0`, and retry.
  - Shrink with `ntfsresize --force --size <bytes> <part>`, then shrink the
    partition with `sfdisk -N <num>`, leaving the Windows ESP and Recovery
    partitions untouched.
  - If a Recovery partition sits after `C:`, shrinking `C:` creates a clean
    contiguous unallocated region between `C:` and Recovery — pass that exact
    byte range (`efi_start_b..root_end_b`) to `free_space_plan` without moving
    the Recovery partition.
- **Existing Linux (`ext4` / `ext3` / `ext2`):**
  - Ensure unmounted; run `e2fsck -f -p <part>` and `resize2fs -P <part>` to
    check minimum size (leave at least 2 GiB headroom).
  - Run `resize2fs <part> <size_k>K`, shrink the partition with `sfdisk -N <num>`,
    then `resize2fs <part>` to fill the exact new boundary.
- **Existing Linux (`btrfs`):**
  - Mount temporarily, check `btrfs inspect-internal min-dev-size <mnt>`, run
    `btrfs filesystem resize <bytes> <mnt>`, unmount, shrink with `sfdisk -N <num>`,
    then remount briefly and run `btrfs filesystem resize max <mnt>`.
- **Existing Linux (`xfs`):**
  - XFS **cannot be shrunk**. Tell the user clearly and suggest installing to
    another disk, existing free space, or backing up and recreating the partition.
- **Existing Linux (`LUKS` / `LVM`):**
  - Shrinking encrypted/LVM stacks requires shrinking inner FS → LV / cryptsetup
    → PV → partition in exact order. Warn the user carefully and prefer using
    existing free space, a separate disk, or shrinking inside the host OS first.
- **macOS (APFS on Intel / T2 Macs):**
  - Linux **cannot safely shrink APFS containers**. Tell the user to resize their
    APFS container in macOS Disk Utility to leave unallocated free space, then
    boot back into Omarchy to install into that free space.
  - Note: Intel T2 Macs use `linux-t2` + Limine (not `systemd-boot`). Apple
    Silicon Macs install from macOS via `omacom/omarchy-mac-installer` instead of
    this ISO.

## 3. Passwords & credentials (never collect secrets in chat)

Never ask the user to type their Linux password or LUKS passphrase into the AI
chat. Instead, generate `/root/user_credentials.json` (mode `0600`) by having the
user enter their password/passphrase directly in a local terminal prompt (`read -rs`)
and hashing the user/root password with `openssl passwd -6 -stdin`.

Required credentials schema (`/root/user_credentials.json`):
```json
{
  "encryption_password": "<LUKS2 disk encryption passphrase>",
  "root_enc_password": "<$6$... hash from openssl passwd -6>",
  "users": [
    {
      "enc_password": "<$6$... hash from openssl passwd -6>",
      "groups": [],
      "sudo": true,
      "username": "<username>"
    }
  ]
}
```

## 4. Hand off to `omarchy-iso-install`

### Option A — Dedicated Omarchy ESP in free space (recommended for dual-boot)
Safest alongside Windows, macOS, or small (<512 MiB) existing ESPs: `omarchy-iso-install`
validates that the free-space byte range does not overlap any existing partition,
creates a 2 GiB FAT32 `OMARCHY_EFI` + LUKS2 Btrfs `OMARCHY_ROOT` (`@`, `@home`,
`@log`, `@pkg`), installs Omarchy with Limine, and rolls back only the partitions
it created if anything fails.

Write `/root/user_configuration.json` (reading `OMARCHY_RUNTIME_PACKAGE` and
`OMARCHY_SETTINGS_PACKAGE` from `/usr/share/omarchy-iso/package-targets`, and
using `limine_aa64.efi` / `https://arm-mirror.omarchy.org/$arch/$repo` on aarch64):
```json
{
  "app_config": null,
  "archinstall-language": "English",
  "auth_config": {},
  "audio_config": { "audio": "pipewire" },
  "bootloader_config": { "bootloader": "Limine", "uki": false, "removable": false },
  "custom_commands": [],
  "omarchy_install": {
    "input_method": "none",
    "input_xkb_layout": "",
    "language": "en",
    "mode": "protected",
    "target_mount": "/mnt",
    "boot": {
      "esp_mount": "/boot",
      "esp_path": "/EFI/limine",
      "efi_binary": "limine_x64.efi",
      "enable_fallback": true
    },
    "storage": {
      "esp_device": null,
      "root_device": null,
      "root_mapper": null,
      "luks_uuid": null,
      "kernel": "linux-omarchy"
    },
    "free_space_plan": {
      "disk": "/dev/<disk>",
      "needs_mklabel": false,
      "efi_start_b": 0,
      "efi_end_b": 0,
      "root_start_b": 0,
      "root_end_b": 0
    }
  },
  "disk_config": {
    "config_type": "pre_mounted_config",
    "mountpoint": "/mnt"
  },
  "hostname": "<hostname>",
  "kernels": ["linux-omarchy"],
  "network_config": { "type": "iso" },
  "ntp": true,
  "parallel_downloads": 8,
  "script": null,
  "services": [],
  "swap": true,
  "timezone": "<Region/City>",
  "locale_config": {
    "kb_layout": "us",
    "sys_enc": "UTF-8",
    "sys_lang": "en_US.UTF-8"
  },
  "mirror_config": {
    "custom_repositories": [],
    "custom_servers": [
      { "url": "https://mirror.omarchy.org/$repo/os/$arch" }
    ],
    "mirror_regions": {},
    "optional_repositories": []
  },
  "packages": [
    "base-devel",
    "git",
    "omarchy-keyring",
    "<OMARCHY_SETTINGS_PACKAGE>",
    "<OMARCHY_RUNTIME_PACKAGE>"
  ],
  "profile_config": {
    "gfx_driver": null,
    "greeter": null,
    "profile": {}
  },
  "version": "3.0.9"
}
```
Note: `efi_start_b`, `efi_end_b`, `root_start_b`, and `root_end_b` are strict
integers in **bytes**, 1 MiB-aligned, with `efi_end_b - efi_start_b == 2147483648`
(2 GiB) and `efi_end_b == root_start_b < root_end_b`. Leave `/mnt` unmounted
when using `free_space_plan` (the orchestrator creates, encrypts, formats, and
mounts it).

### Option B — Sharing an existing large ESP or custom multi-disk layout
Before using Option B, inspect the shared ESP read-only for an existing
`limine.conf` or `/EFI/limine/` directory: `omarchy-iso-install` replaces
`limine.conf` with Omarchy's template and overwrites `/EFI/limine/limine_*.efi`
even when `enable_fallback` is `false`.
- If the existing ESP **already contains Limine**, prefer **Option A**
  (dedicated 2 GiB Omarchy ESP) so the other OS's Limine binary and menu are
  never touched. If the user explicitly wants to share a Limine ESP anyway,
  back up `<esp>/limine.conf` and `<esp>/EFI/limine/` first, choose a distinct
  `esp_path` (e.g. `/EFI/omarchy-limine`) if keeping the other distro's Limine
  binary, and merge the backed-up OS entries back into `limine.conf` after
  `omarchy-iso-install` finishes and before unmounting `/mnt`.
- Otherwise (no existing Limine on the shared ESP), create the Omarchy root
  partition (`OMARCHY_ROOT`), LUKS2-encrypt and open it as
  `/dev/mapper/omarchy_root`, format btrfs with subvolumes `@`, `@home`, `@log`,
  `@pkg`, mount them under `/mnt`, mount the existing ESP at `/mnt/boot`, omit
  `free_space_plan`, set `"enable_fallback": false` (so the existing OS's
  `EFI/BOOT/BOOTX64.EFI` is never overwritten), and populate
  `omarchy_install.storage.{esp_device,root_device,root_mapper,luks_uuid,kernel}`.

### Running the official installer
```bash
sudo bash -c '
  set -euo pipefail
  export OMARCHY_MIRROR=$(cat /root/omarchy_mirror)
  [[ -f /root/omarchy_iso_ref ]] && export OMARCHY_ISO_REF=$(cat /root/omarchy_iso_ref)
  [[ -f /usr/share/omarchy-iso/package-targets ]] && source /usr/share/omarchy-iso/package-targets
  export OMARCHY_RUNTIME_PACKAGE OMARCHY_SETTINGS_PACKAGE OMARCHY_NVIM_PACKAGE
  export OMARCHY_PATH=/usr/share/omarchy
  export OMARCHY_INSTALL=$OMARCHY_PATH/install
  export OMARCHY_INSTALL_LOG_FILE=/var/log/omarchy-install.log
  /usr/local/bin/omarchy-iso-install \
    --config /root/user_configuration.json \
    --creds /root/user_credentials.json \
    --authorized-keys-file /root/authorized_keys \
    --tailscale-authkey-file /root/tailscale_authkey \
    --defer-provisioning-file /root/defer-provisioning \
    --oem-dir /usr/share/omarchy-iso/oem
'
```

## 5. Dual-boot bootloader integration (before unmounting `/mnt`)

Choose what matches the machine's bootloaders:

- **Limine (`/mnt/boot/limine.conf` on Omarchy's ESP):**
  Set `timeout: 5` and `quiet: no`, and add chainload entries for any other EFI
  OS using its ESP's **PARTUUID** (`blkid -s PARTUUID -o value /dev/<other_esp>`):
  ```ini
  /Windows
      protocol: efi
      path: guid(<OTHER_ESP_PARTUUID>):/EFI/Microsoft/Boot/bootmgfw.efi
  ```
  (Works the same for another Linux distro's GRUB or `systemd-boot` EFI binary,
  e.g. `path: guid(<PARTUUID>):/EFI/ubuntu/grubx64.efi`.)
- **`systemd-boot` (`<esp>/loader/loader.conf`):**
  Ensure `timeout 5` (non-zero) so the boot picker shows all OS entries.
- **Existing Linux GRUB:**
  Mount the host Linux root, back up `boot/grub/grub.cfg` to
  `grub.cfg.omarchy-bak`, and append an idempotent `menuentry 'Omarchy Linux'`
  using `search --no-floppy --fs-uuid --set=root <OMARCHY_ESP_FS_UUID>` +
  `chainloader /EFI/limine/limine_x64.efi` (or `/EFI/systemd/systemd-bootx64.efi`)
  to **both** `/etc/grub.d/40_custom` (so future `grub-mkconfig`/`update-grub`
  keeps it) and `boot/grub/grub.cfg` (or `boot/grub2/grub.cfg`).
- **UEFI firmware boot menu:**
  `omarchy-iso-install` registers a dedicated UEFI boot entry automatically
  without removing existing Windows/Linux/macOS NVRAM entries.

Finally, cleanly unmount `/mnt` (`sudo umount -R /mnt && sync`), close the LUKS
mapping (`sudo cryptsetup close omarchy_root`), remind the user to remove/eject
the live USB/ISO, and confirm before rebooting.
