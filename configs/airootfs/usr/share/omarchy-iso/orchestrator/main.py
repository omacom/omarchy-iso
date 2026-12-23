"""Omarchy install orchestrator.

Single tool that owns the full install phase ordering, with archinstall used as
a library subsystem (not as the top-level installer).

The live-ISO wrapper consumes CLI args and passes configuration paths via
OMARCHY_INSTALL_* environment variables before Python starts. This keeps
archinstall's import-time CLI parsing from seeing Omarchy-specific flags.
"""

from __future__ import annotations

import sys
from .context import InstallContext
from . import luks_calibration
from .phases import PhaseError, run
from .ui import error, info


def build_phases(ctx: InstallContext):
    """Phase order. Each entry is (display name, callable taking InstallContext).

    The ordering is the whole point of this orchestrator: the root image
    unpack, package-install hooks (limine-mkinitcpio-hook, in particular) and
    useradd happen at points where their prerequisites are guaranteed to be
    in place.

    Full-disk and protected installs use the same phase sequence. The
    configurator only changes the JSON input: full-disk asks archinstall to
    create/mount the layout, while protected provides an already-mounted target
    and the partition details Omarchy needs for boot/fstab generation.
    """
    from .phases_impl import (
        prepare_live,
        prepare_install_target,
        arch_install_system,
        run_system_finalizer,
        needs_provisioning_staging,
        stage_provisioning_state,
        finalize_boot_and_user,
        configure_dns_resolver,
        configure_login,
        configure_ssh_access,
        configure_dev_ssh,
        DEV_SSH_SCRIPT,
        configure_tailscale,
        oem_scripts,
        run_oem_setup,
        validate_boot,
        create_factory_snapshot,
        should_enroll_tpm2_disk_unlock,
        enroll_tpm2_disk_unlock,
    )

    return [
        ("Preparing live environment", prepare_live),
        ("Preparing install target",   prepare_install_target),
        ("Installing Arch + Omarchy",  arch_install_system),
        ("Configuring system",         run_system_finalizer),
        # Before finalize_limine_boot: the deferred-provisioning cryptkey drop-in and keyfile
        # must be in place for the final UKI build. Listed only when needed.
        *([("Staging provisioning", stage_provisioning_state)] if needs_provisioning_staging(ctx) else []),
        # Limine (ESP, UKI, boot entry) and the user's own setup (home,
        # theme, mise) touch disjoint parts of the target and run together;
        # OMARCHY_SERIAL_FINALIZE=1 runs them one after the other.
        ("Finalizing boot and user",   finalize_boot_and_user),
        ("Configuring login",          configure_login),
        *([("Configuring SSH access", configure_ssh_access)] if ctx.authorized_keys_path is not None else []),
        # DEV ONLY (RTX Spark bring-up): listed only on images that carry the script.
        *([("DEV ONLY: RTX Spark debug SSH", configure_dev_ssh)] if DEV_SSH_SCRIPT.exists() else []),
        *([("Configuring Tailscale", configure_tailscale)] if ctx.tailscale_authkey_path is not None else []),
        ("Configuring DNS resolver",   configure_dns_resolver),
        # Listed only where an OEM ISO's build was given scripts. Last before
        # the checks, so they run in the finished system and it is still
        # validated, and snapshotted, with what they did to it.
        *([("Running OEM setup", run_oem_setup)] if oem_scripts(ctx) else []),
        ("Validating boot setup",      validate_boot),
        ("Creating factory snapshot",  create_factory_snapshot),
        # Enrolled after @factory so the factory snapshot never carries this
        # owner's /var/lib/omarchy/tpm2 state. Deferred installs enroll in
        # omarchy-provision-owner on first boot instead.
        *([("Securing disk unlock", enroll_tpm2_disk_unlock)] if should_enroll_tpm2_disk_unlock(ctx) else []),
    ]


def _run_main() -> int:
    try:
        ctx = InstallContext.from_env()
    except RuntimeError as e:
        error(f"Configuration error: {e}")
        return 2

    who = ctx.username or "deferred provisioning (user created at first boot)"
    info(f"Installing Omarchy for {who} → {ctx.target}")

    from .phases_impl import (
        boost_cpu_governor,
        cleanup_bind_mounts,
        cleanup_protected_state,
        cleanup_target_hook_masks,
        restore_cpu_governors,
        stop_efi_boot_register,
        stop_library_warmup,
        stop_luks_keyslot_enroll,
        stop_target_keyring_init,
        stage_first_boot_trim,
    )

    governors = boost_cpu_governor()

    success = False
    try:
        try:
            run(ctx, build_phases(ctx))
            success = True
        except PhaseError:
            error("Installation halted.")
            return 1
        except KeyboardInterrupt:
            error("Installation interrupted.")
            return 130

        # Enable fstrim.timer with an overdue stamp so the install finishes
        # immediately without blocking on a synchronous fstrim.
        stage_first_boot_trim(ctx)
        info("Installation complete.")
        return 0
    finally:
        restore_cpu_governors(governors)
        # No-op after a completed install (create_factory_snapshot joined it);
        # on a failure it ends the unit before the target is torn down.
        stop_target_keyring_init(ctx)
        stop_luks_keyslot_enroll(ctx)
        stop_efi_boot_register(ctx)
        stop_library_warmup(ctx)
        cleanup_bind_mounts(ctx)
        cleanup_target_hook_masks(ctx)
        if not success:
            cleanup_protected_state(ctx)


def main() -> int:
    try:
        return _run_main()
    finally:
        try:
            luks_calibration.cleanup_prebaked_header()
        except OSError:
            pass


if __name__ == "__main__":
    sys.exit(main())
