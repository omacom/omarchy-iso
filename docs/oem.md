# OEM ISO

Build factory installation media with `./bin/omarchy-iso-make --oem --edge --no-boot-offer` (drop `--edge` for the stable channel). The output is named `omarchy-oem-<date>-<architecture>-<ref>.iso`, separate from the ordinary interactive ISO, and `omarchy-iso-release` never publishes one. Add the usual architecture options when needed.

Booting this ISO immediately erases and installs onto the sole eligible internal disk, without a wizard, credentials, a cidata drive, or any key presses. It keeps the install dashboard, uses the encrypted full-disk "for another user" flow, and reboots automatically after a successful install. The next boot runs the existing owner setup, where the owner chooses their account, password, language, keyboard and timezone, and the hostname is made from their username and the machine (`dhh-dell-xps14`). Installation defaults are English, US keyboard, UTC and hostname `omarchy`.

An eligible disk is writable, unmounted, neither removable nor hotplug, not connected by USB or FireWire, and at least 32 GiB. Mounted descendants, including the boot medium and active swap, exclude the entire disk. If zero or multiple eligible disks exist, installation stops without changing any disk; disconnect extra internal disks before trying again. Existing unmounted partitions on the selected disk are erased. Configure firmware to boot the internal disk before the installation medium so the completed machine boots into owner setup instead of reinstalling from the OEM ISO.

## The OEM's agreement

An OEM ISO can carry an agreement for the machine's owner to accept at first boot:

```bash
./bin/omarchy-iso-make --oem --edge --no-boot-offer \
  --oem-config acme/oem.json
```

`--oem-config` takes a JSON file. `name` and `eula.file` are required, and paths are relative to the file:

```json
{
  "name": "Acme Computers",
  "eula": {
    "title": "Acme Computers License Agreement",
    "file": "eula.txt"
  }
}
```

| Key | What first-boot setup does with it |
| --- | --- |
| `name` | Names the OEM: in the title of an agreement that has none of its own, and in the record of its acceptance. |
| `eula.file` | The agreement's text. Accepting it is setup's last question. |
| `eula.title` | The heading the agreement is shown under. |

The agreement is all an OEM adds to setup: the logo, the tagline and the colours are Omarchy's. First-boot setup runs in kmscon before there is a desktop (using the same terminal launcher as the installer), and falls back to the Linux console if run directly on a plain VT.

The agreement is UTF-8 text in what the plain console's font covers: Latin, Greek and Cyrillic, with their punctuation. Setup wraps it to its column. `builder/oem-bundle.py` checks the whole bundle before the build starts and names the first character it rejects, so a mistake stops the build and not a machine's first boot.

The agreement comes after the owner has reviewed their account and before anything is created. It scrolls with the arrow, Page Up, Page Down, Home and End keys, with Accept in focus. Declining offers to shut the machine down, with going back to the agreement in focus; a machine whose owner declines is left as it was shipped, and asks again at its next boot. Accepting records the OEM's name, the SHA-256 of the text, the account and the time in `/var/lib/omarchy/oem/eula-accepted.json`. Showing it needs a runtime with `install/provisioning/oem.sh`; the install stops if the one this ISO bundles lacks it, or if `/etc/omarchy/oem` is not what the build checked. The agreement is in the factory snapshot, so the owner after a factory reset is asked again.

[`test/unit/fixtures/oem/`](../test/unit/fixtures/oem/) is a complete bundle.
