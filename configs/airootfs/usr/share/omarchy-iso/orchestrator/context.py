"""Install context: parsed configurator output, invocation paths, and a
mutable `state` dict for objects that live across phases (e.g., the
archinstall config handler and mirror list handler)."""

from __future__ import annotations
import platform

import copy
import json
import os
import secrets
import subprocess
from dataclasses import dataclass, field
from pathlib import Path
from typing import Any

from .keyboard import validate_input_selection
from .region import GLOBAL, resolve_region

LANGUAGES = Path("/usr/share/omarchy/default/i18n/locales.json")


def validate_language(language: Any, registry: Path | None = None) -> None:
    """The installer's language is a registry code, checked before any disk is
    touched; the target only ever reads it back as data."""
    registry = registry or LANGUAGES
    if language is None or language in ("", "en"):
        return
    if not isinstance(language, str) or not registry.is_file() or language not in json.loads(registry.read_text()):
        raise RuntimeError(f"Unsupported language: {language!r}")


@dataclass
class InstallContext:
    config_path: Path
    creds_path: Path
    authorized_keys_path: Path | None
    tailscale_authkey_path: Path | None

    user_configuration: dict
    user_credentials: dict
    arch_config_path: Path
    omarchy_install: dict[str, Any]
    defer_provisioning: bool = False
    # Whether the root is formatted as LUKS2. On unless the configurator (or an
    # autoinstall config) sets omarchy_install.encrypt to false.
    encrypt: bool = True
    # An OEM's bundle (omarchy-iso-make --oem-config, --oem-script). Its
    # branding and agreement are for the owner a deferred install hands the
    # machine to, so no other install takes it.
    oem_dir: Path | None = None
    region: str = GLOBAL

    target: Path = Path("/mnt")
    omarchy_path: Path = Path("/usr/share/omarchy")
    state_dir: Path = Path("/run/omarchy-install")
    log_path: Path = Path("/var/log/omarchy-install.log")
    target_log_path: Path = Path("/mnt/var/log/omarchy-install.log")

    # Mutable per-run state shared across phases (e.g., 'arch_config_handler',
    # 'mirror_handler'). Phases populate as needed; later phases read.
    state: dict[str, Any] = field(default_factory=dict)

    @classmethod
    def from_env(cls) -> "InstallContext":
        config_str = os.environ.get("OMARCHY_INSTALL_CONFIG")
        creds_str = os.environ.get("OMARCHY_INSTALL_CREDS")
        if not config_str or not creds_str:
            raise RuntimeError("OMARCHY_INSTALL_CONFIG and OMARCHY_INSTALL_CREDS must be set")

        config_path = Path(config_str)
        creds_path = Path(creds_str)
        user_configuration = json.loads(config_path.read_text())
        omarchy_install = user_configuration.get("omarchy_install") or _default_omarchy_install(user_configuration)

        # Autoinstall configs may omit kernels, which makes archinstall default
        # to stock linux. Apply the same hardware default as the configurator,
        # while honoring an explicit selection (including storage-only configs).
        if not user_configuration.get("kernels"):
            kernel = (omarchy_install.get("storage") or {}).get("kernel") or _default_kernel()
            user_configuration["kernels"] = [kernel]

        validate_input_selection(omarchy_install.get("input_method"), omarchy_install.get("input_xkb_layout", ""))
        validate_language(omarchy_install.get("language"))

        # Deferred provisioning: the whole system installs but user creation is deferred to
        # first boot. Selected by the configurator (omarchy_install.defer_provisioning) or by
        # an `defer-provisioning` marker file on an autoinstall drive, which also replaces the
        # user_credentials.json requirement.
        defer_provisioning_marker = _optional_path(os.environ.get("OMARCHY_INSTALL_DEFER_PROVISIONING_FILE"))
        defer_provisioning = bool(omarchy_install.get("defer_provisioning")) or defer_provisioning_marker is not None
        omarchy_install["defer_provisioning"] = defer_provisioning

        # Resolved before any disk is touched, so an autoinstall naming a
        # region this ISO lacks fails without wiping anything. A deferred
        # install's timezone is a placeholder, so it takes the media's region
        # and its owner's timezone settles it at first boot.
        encrypt = _encryption_choice(omarchy_install, user_configuration, defer_provisioning)
        omarchy_install["encrypt"] = encrypt

        region = resolve_region(omarchy_install, None if defer_provisioning else user_configuration.get("timezone"))

        if creds_path.exists():
            user_credentials = json.loads(creds_path.read_text())
        elif defer_provisioning:
            user_credentials = {"users": []}
        else:
            raise RuntimeError(f"credentials file missing: {creds_path}")

        if defer_provisioning:
            # Deferred provisioning promises no account until first boot. A supplied
            # credentials file (a rig handing over its LUKS passphrase) must
            # not smuggle in users or a root password.
            encryption_password = user_credentials.get("encryption_password")
            user_credentials = {"users": []}
            if encryption_password:
                user_credentials["encryption_password"] = encryption_password

        if defer_provisioning:
            # Deferred-provisioning installs have no user password to protect LUKS
            # with. Generate a throwaway passphrase (staged for first-boot
            # re-key by the stage_provisioning_state phase) and hand it to archinstall
            # through both places it may look: the disk_encryption block and
            # the credentials file.
            _inject_provisioning_encryption_password(user_configuration, user_credentials)

        # Keep the persistent identity from cidata for cleanup/support, but
        # feed archinstall canonical /dev names. Archinstall indexes its
        # BlockDevice objects by canonical kernel path and silently drops a
        # layout whose device is a valid /dev/disk/by-id symlink.
        arch_configuration = copy.deepcopy(user_configuration)
        arch_configuration.pop("omarchy_install", None)
        _canonicalize_install_devices(arch_configuration)

        if defer_provisioning:
            # The userless invariant covers the archinstall config too: a
            # combined/legacy config could carry account authentication that
            # archinstall would still act on (users, a root password). Strip
            # every such field so no account is created before first boot.
            _strip_account_fields(arch_configuration)

        state_dir = Path(os.environ.get("OMARCHY_INSTALL_STATE_DIR", "/run/omarchy-install"))
        state_dir.mkdir(parents=True, exist_ok=True)

        if defer_provisioning:
            creds_path = state_dir / "provisioning-user_credentials.json"
            creds_path.write_text(json.dumps(user_credentials, indent=2) + "\n")
            creds_path.chmod(0o600)

        arch_config_path = state_dir / "archinstall-user_configuration.json"
        arch_config_path.write_text(json.dumps(arch_configuration, indent=2) + "\n")

        ctx = cls(
            config_path=config_path,
            creds_path=creds_path,
            authorized_keys_path=_optional_path(os.environ.get("OMARCHY_INSTALL_AUTHORIZED_KEYS_FILE")),
            tailscale_authkey_path=_optional_path(os.environ.get("OMARCHY_INSTALL_TAILSCALE_AUTHKEY_FILE")),
            user_configuration=user_configuration,
            user_credentials=user_credentials,
            arch_config_path=arch_config_path,
            omarchy_install=omarchy_install,
            defer_provisioning=defer_provisioning,
            encrypt=encrypt,
            oem_dir=_optional_path(os.environ.get("OMARCHY_INSTALL_OEM_DIR")) if defer_provisioning else None,
            region=region,
            state_dir=state_dir,
        )
        disk_config = user_configuration.get("disk_config", {})
        target_mount = omarchy_install.get("target_mount") or disk_config.get("mountpoint")
        if target_mount:
            ctx.target = Path(target_mount)
        return ctx

    @property
    def username(self) -> str:
        users = self.user_credentials.get("users") or []
        if users:
            return users[0]["username"]
        if self.defer_provisioning:
            return ""
        raise RuntimeError("user_credentials.json contains no users")

    @property
    def mode(self) -> str:
        if mode := self.omarchy_install.get("mode"):
            return mode
        cfg_type = self.user_configuration.get("disk_config", {}).get("config_type")
        return "protected" if cfg_type == "pre_mounted_config" else "full_disk"

    @property
    def is_protected(self) -> bool:
        return self.mode == "protected"


def _strip_account_fields(arch_configuration: dict) -> None:
    """Remove every field archinstall reads to create users or set a root
    password, so it cannot ship a hidden provisioning account.
    Encryption material lives elsewhere (disk_config.disk_encryption) and is
    untouched."""
    for key in ("!users", "!root-password", "root_enc_password", "users"):
        arch_configuration.pop(key, None)

    auth = arch_configuration.get("auth_config")
    if isinstance(auth, dict):
        for key in ("users", "root_enc_password"):
            auth.pop(key, None)


def _canonicalize_install_devices(arch_configuration: dict) -> None:
    """Resolve persistent disk aliases before handing JSON to archinstall.

    Cidata deliberately names a stable /dev/disk/by-id path.  Keep that value
    in ``user_configuration`` for diagnostics, but archinstall needs the
    canonical runtime name (for example /dev/nvme0n1 or /dev/vda).
    """
    modifications = (
        (arch_configuration.get("disk_config") or {}).get("device_modifications") or []
    )
    for modification in modifications:
        device = modification.get("device")
        if not device:
            continue
        path = Path(device)
        try:
            canonical = path.resolve(strict=True)
        except FileNotFoundError as exc:
            raise RuntimeError(f"install device does not exist: {device}") from exc
        except OSError as exc:
            raise RuntimeError(f"cannot resolve install device {device}: {exc.strerror or exc}") from exc
        if not canonical.is_block_device():
            raise RuntimeError(f"install device is not a block device: {device} -> {canonical}")
        modification["device"] = str(canonical)


def _encryption_choice(omarchy_install: dict, user_configuration: dict, defer_provisioning: bool) -> bool:
    """Read omarchy_install.encrypt, checked before any disk is touched.

    An unencrypted install must not also ask archinstall for LUKS, and a
    deferred-provisioning install is always encrypted: first boot re-keys the
    LUKS volume with the password the new owner picks."""
    encrypt = omarchy_install.get("encrypt", True)
    if not isinstance(encrypt, bool):
        raise RuntimeError(f"omarchy_install.encrypt must be true or false, not {encrypt!r}")
    if encrypt:
        return True
    if defer_provisioning:
        raise RuntimeError("a deferred-provisioning install is always encrypted; omarchy_install.encrypt cannot be false")
    if (user_configuration.get("disk_config") or {}).get("disk_encryption"):
        raise RuntimeError("omarchy_install.encrypt is false, but disk_config.disk_encryption asks for LUKS")
    return False


def _inject_provisioning_encryption_password(user_configuration: dict, user_credentials: dict) -> None:
    """Ensure a full-disk deferred-provisioning install has a LUKS passphrase archinstall can
    use. Reuse one the input already carries (an autoinstall rig may supply
    its own); otherwise generate a throwaway. Mutates user_configuration before
    arch_configuration is copied from it, so both archinstall and
    stage_provisioning_state see the effective passphrase. A pre-mounted
    target has no disk_encryption block: its LUKS volume exists already, and
    the rig hands over the passphrase it was formatted with."""
    disk_encryption = (user_configuration.get("disk_config") or {}).get("disk_encryption")
    if disk_encryption is None:
        return

    password = disk_encryption.get("encryption_password") or user_credentials.get("encryption_password")
    if not password:
        password = secrets.token_urlsafe(24)

    disk_encryption["encryption_password"] = password
    user_credentials["encryption_password"] = password


# One aarch64 image serves every board, so the installer asks the machine which
# one it is. build-iso.sh ships the runtime's own detector beside the package
# lists; it names aarch64, aarch64-qualcomm, aarch64-n1x or aarch64-gb10.
# x86_64 images carry none.
HW_PLATFORM_DETECTOR = Path("/usr/share/omarchy-iso/omarchy-hw-platform")


def hw_platform(detector: Path = HW_PLATFORM_DETECTOR) -> str:
    if not detector.is_file():
        return ""
    # The detector refuses a Bash that was not started in privileged mode.
    result = subprocess.run(["/bin/bash", "-p", str(detector)], capture_output=True, text=True)
    if result.returncode != 0:
        return ""
    return result.stdout.strip()


# build-iso.sh records the kernel an aarch64 image installs; x86_64 images
# carry an empty file and pick per machine.
ISO_KERNEL_FILE = Path("/root/omarchy_kernel")


def iso_kernel(path: Path = ISO_KERNEL_FILE) -> str:
    try:
        return path.read_text().strip()
    except OSError:
        return ""


def _default_kernel(pci_devices: Path = Path("/sys/bus/pci/devices"), platform_kernel: str | None = None) -> str:
    # An aarch64 image boots and installs one kernel and nothing else boots;
    # the configurator's detect_kernel makes the same choice.
    platform_kernel = iso_kernel() if platform_kernel is None else platform_kernel
    if platform_kernel:
        return platform_kernel
    for device in pci_devices.glob("*"):
        try:
            vendor = (device / "vendor").read_text().strip().lower()
            device_id = (device / "device").read_text().strip().lower()
        except OSError:
            continue
        if vendor == "0x106b" and device_id in {"0x1801", "0x1802"}:
            return "linux-t2"
    return "linux-omarchy"


def _default_omarchy_install(user_configuration: dict) -> dict[str, Any]:
    disk_config = user_configuration.get("disk_config", {})
    mode = "protected" if disk_config.get("config_type") == "pre_mounted_config" else "full_disk"
    return {
        "mode": mode,
        "target_mount": disk_config.get("mountpoint") or "/mnt",
        "boot": {
            "esp_mount": "/boot",
            "esp_path": "/EFI/limine",
            "efi_binary": "limine_aa64.efi" if platform.machine() == "aarch64" else "limine_x64.efi",
            # Only a full-disk install is known to own its ESP; a
            # pre-mounted target's may be shared. See _boot_intent.
            "enable_fallback": mode == "full_disk",
        },
        "storage": {},
    }


def _optional_path(path: str | None) -> Path | None:
    """A path the caller always passes but that need not exist. The live ISO
    passes --authorized-keys-file on every install; only autoinstall drives put
    a file there."""
    if not path:
        return None
    p = Path(path)
    return p if p.exists() else None
