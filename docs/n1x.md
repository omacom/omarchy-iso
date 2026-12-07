# Omarchy on the NVIDIA RTX Spark laptop

The NVIDIA RTX Spark is an aarch64 laptop platform with an on-package Blackwell GPU. Omarchy runs on it with its own kernel and a few platform settings. It is validated on the ASUS ProArt P14 (H7407BA); the Dell XPS 16 (DX16263), the first RTX Spark laptop, uses the same image.

There are two images:

| Image | File name | Use it for |
| --- | --- | --- |
| Normal | `omarchy-<date>-aarch64-local.iso` | Everyday installs. No remote access, like any Omarchy ISO; the installed system leaves sshd off. |
| Dev | `omarchy-<date>-aarch64-devssh-local.iso` | Debugging. Adds key-only SSH for the public key it was built with, on the live USB and the installed system, and verbose installer output. |

Both install the same Omarchy. Only the dev image opens remote access, so do not hand a dev image, or a machine installed from one, to anyone else.

## What is different from stock Omarchy

- **Kernel:** `linux-omarchy`, the `linux-omarchy` kernel with NVIDIA's RTX Spark platform support and Omarchy's RTX Spark patches (see `pkgbuilds/linux-omarchy` in omarchy-pkgs).
- **GPU:** the NVIDIA open driver from Omarchy's aarch64 repository, loaded early so the disk passphrase prompt and the desktop are drawn by the GPU. On the Dell's pre-release firmware (0.x) the driver stays unloaded and the desktop renders in software.
- **Console:** every boot entry carries `console=tty0 acpi=nospcr`. Without it the firmware's serial console takes over and the screen stays black, the disk passphrase prompt included.
- **Boot splash:** Omarchy's own, as on every machine but Apple Silicon, with the panel lit for the passphrase prompt.
- **Sleep:** suspend to idle. The firmware's deep sleep returns at once.
- **USB4:** docks, displays and PCIe devices such as 10 GbE adapters work through the USB4 ports. A dock or adapter plugged in while you are logged in and unlocked is approved once, with a notification, and connects on every plug after that. One plugged in at the lock screen, or already connected at boot the first time, stays without its PCIe devices (a dock's Ethernet, for one) until it is plugged in again after unlocking. A dock's monitors light up again by themselves when the dock is plugged back in or a monitor drops out as it wakes from standby. On the ProArt P14 the three USB4 PCIe ports are kept out of runtime suspend, because a dock that comes up behind a suspended port never shows its PCIe devices; a kernel fix that wakes the port instead would give back their idle power.
- **RAM:** most of the memory the firmware reserves for Windows' GPU is given to Linux, about 119 GiB of 128 on the ProArt P14. The 3.9 GiB next to the GPU firmware's own memory stay reserved, because the firmware writes into them when it drives a large external display.
- **Memory:** swap on zram and the same memory tuning as x86_64.
- **ProArt P14:** the speakers get ASUS's amplifier tuning.
- **Dell XPS 16:** a sound profile for its speakers, headphones and microphones, the battery reading and the mic-mute key, and brightness keys that change its OLED panel.
- **Wired and Wi-Fi together:** each interface answers ARP only for its own address (`/etc/sysctl.d/90-omarchy-arp.conf`), so a dock's Ethernet on the same network as the Wi-Fi keeps its routes and becomes the default route.
- **Packages:** everything else comes from Omarchy's aarch64 repository (`pkgs.omarchy.org/edge/aarch64`) and Arch Linux ARM. OBS Studio is not installed; it has no aarch64 build.

## Installing

1. Write the image to a USB stick of 8 GB or more, replacing `/dev/sdX` with the stick (check with `lsblk`; everything on it is erased):

   ```bash
   sudo dd if=omarchy-<date>-aarch64-local.iso of=/dev/sdX bs=4M status=progress oflag=sync
   ```

2. Plug the stick into the laptop, power it on, open the firmware's boot menu and pick the stick. It boots straight into the installer; the internal keyboard works there.
3. Install as usual. The disk is encrypted, as every install is, so you type the passphrase at every boot.
4. Remove the stick when asked and reboot.

The first boot lands on the Omarchy login screen, drawn by the NVIDIA GPU.

## Boot menus

The **USB stick** shows the boot menu briefly and boots **Install** automatically after a few seconds. On an RTX Spark image the menu also offers:

- **RTX Spark recovery shell (hardware probe, no installer)**. Records the GPU, display, input and network state to `/var/log/omarchy-n1x-live-probe.log` and leaves you at a root prompt, without touching the disk.

The **installed system** boots systemd-boot, straight into the desktop. Hold Space while it starts for its menu:

- **Omarchy**, the normal desktop. It boots by default.
- **Snapshots**, once Omarchy has taken some, each its own entry.
- **Reboot Into Firmware Interface**, for the firmware setup.

An install into existing partitions, or from an image built with `OMARCHY_ISO_BOOT_LOADER=limine`, boots Limine instead, which shows its menu (the normal desktop and **Snapshots**) at every start.

`sudo omarchy-n1x-probe` records hardware and boot details to `/var/log/omarchy-n1x-probe.log` on demand.

## Dev image: remote access

The dev image carries the public key passed to `--dev-ssh` when it was built. Password and keyboard-interactive logins are refused everywhere; only that key works.

**On the live USB**, sshd starts on boot and root accepts the key. Find the address on the laptop with `ip -4 -brief address` or from your router's DHCP leases. The live system is called `archiso`, so this also works where mDNS reaches:

```bash
ssh root@<address>
ssh root@archiso.local
```

**On a system installed from the dev image**, sshd is enabled, port 22 is open in the firewall, and both root and the user you created accept the key.

### Removing dev access from an installed machine

```bash
sudo rm /etc/ssh/sshd_config.d/05-omarchy-n1x-dev-ssh.conf
sudo nvim /root/.ssh/authorized_keys ~/.ssh/authorized_keys   # delete the dev key
sudo systemctl disable --now sshd
sudo ufw delete allow ssh
```

## Known limitations

- **USB4 devices across suspend** are not validated yet.
- **The Dell XPS 16's embedded controller sends no events:** AC and battery changes are not reported, and the lid and suspend are not tested yet.
- **Docks on the Dell XPS 16** don't get the ProArt's USB4 port fix yet, so a dock plugged in some time after boot may not show its Ethernet.

## Building the images

Builds run natively on an aarch64 host with Docker, from sibling checkouts of omarchy, omarchy-pkgs and this repository. The kernel and the RTX Spark packages come from the edge aarch64 repository.

```bash
# Normal image
bin/omarchy-iso-make --arch aarch64 --local-source ../omarchy-installer ../omarchy-pkgs

# Dev image: adds key-only SSH for your public key and verbose installer output
bin/omarchy-iso-make --arch aarch64 --dev-ssh ~/.ssh/id_ed25519.pub --debug \
  --local-source ../omarchy-installer ../omarchy-pkgs
```

To build on packages the repository doesn't have yet, such as a kernel under test, put them in a directory with a `SHA256SUMS` covering them and add `--package-dir <dir>`. They take precedence over the repositories.

The images land in `release/`. On an aarch64 host, `bin/omarchy-iso-boot` boots them in a KVM virtual machine. The VM installs Omarchy like any aarch64 machine; the RTX Spark-specific setup only runs on RTX Spark hardware.
