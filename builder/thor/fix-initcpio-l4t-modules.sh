#!/bin/bash
# RaytoneOS Thor: make the modules the Jetson AGX Thor L4T kernel lacks optional
# in mkinitcpio's hook scripts. mkinitcpio-archiso's archiso hook adds "cdrom"
# and "dm-snapshot"; mkinitcpio's encrypt and sd-encrypt hooks add "dm-integrity".
# The L4T kernel has none of the three (CONFIG_BLK_DEV_SR, CONFIG_DM_SNAPSHOT and
# CONFIG_DM_INTEGRITY unset), so without the "?" mkinitcpio fails the build with
# "module not found" and the 90-mkinitcpio-install alpm hook reports "command
# failed to execute correctly". None of the three is needed on Thor: USB live
# boot uses uas/nvme + built-in iso9660/squashfs/loop/overlay, and plain LUKS2
# uses dm-crypt, not dm-integrity.
set -euo pipefail
d=/usr/lib/initcpio/install
if [[ -f $d/archiso ]]; then
  sed -i -e 's/add_module "cdrom"$/add_module "cdrom?"/' \
         -e 's/add_module "dm-snapshot"$/add_module "dm-snapshot?"/' "$d/archiso"
fi
for f in encrypt sd-encrypt; do
  [[ -f $d/$f ]] && sed -i "s/'dm-integrity'/'dm-integrity?'/" "$d/$f"
done
exit 0
