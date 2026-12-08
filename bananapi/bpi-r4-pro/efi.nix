{
  config,
  lib,
  pkgs,
  ...
}:

# Boot NixOS through a UEFI firmware and stock systemd-boot.
#
# The firmware is selected by {option}`hardware.bananapi.bpi-r4-pro.firmware`:
# U-Boot (the default, with `CONFIG_EFI_LOADER`) or the MT7988 EDK2 port.
# systemd-boot is unchanged in both cases; it is the boot manager that reads
# the generation entries.
#
# With {option}`hardware.bananapi.bpi-r4-pro.directUefiBoot`, U-Boot's
# environment and boot menu are removed from the path: the boot command is
# compiled into U-Boot, which hands off straight to the ESP.
#
# WHY THIS REPLACES THE FIT
# -------------------------
# The board used to boot a raw FIT out of the `production` GPT partition.  A
# FIT carries its kernel command line *inside the image*, and our bootargs
# contained
#
#   init=/nix/var/nix/profiles/system/init
#
# i.e. an absolute pointer to whatever generation existed when the FIT was
# built.  U-Boot's image_setup_libfdt() overwrites /chosen/bootargs from its env,
# so the FIT had to be reflashed on every generation change -- that is what
# ./fit.nix's `fit-sync` unit did.  Whenever it lagged, the board booted an old
# kernel against new `kernel-modules`, came up with no network, and could only be
# fixed over the serial console.  Flashing a trial generation made it worse:
# the FIT pinned every reboot to the trial.
#
# An ESP removes the entire problem.  systemd-boot reads
#
#   <esp>/loader/entries/nixos-generation-<N>.conf
#
# and *that* file carries the `init=` for its own generation.  `nixos-rebuild
# boot` writes a new entry; the previous ones stay selectable; nothing needs to
# be reflashed and no bootloader is owned by a stale image.
#
# There are no persistent EFI variables on this board (U-Boot keeps them in
# RAM, and the EDK2 port uses `PcdEmuVariableNvModeEnable`; the ESP is a fixed
# partition), so systemd-boot is installed with --no-variables and the ESP is
# populated at IMAGE BUILD time rather than by running `bootctl install` on the
# device.
let
  cfg = config.hardware.bananapi.bpi-r4-pro;

  # Where the ESP lives inside the SD image.  It is a normal GPT partition; the
  # board's BL2/U-Boot find it by PARTLABEL, not by fixed sector.
  espLabel = "ESP";
in
{
  options.hardware.bananapi.bpi-r4-pro.efiBoot = lib.mkOption {
    type = lib.types.bool;
    default = true;
    description = ''
      Boot via a UEFI firmware (U-Boot or EDK2) + systemd-boot on an ESP
      partition, instead of a vendor firmware loading a raw FIT.

      Requires {option}`hardware.bananapi.bpi-r4-pro.buildFirmware`.  The
      BL33 provider is selected by
      {option}`hardware.bananapi.bpi-r4-pro.firmware`.

      Set {option}`hardware.bananapi.bpi-r4-pro.directUefiBoot` to bypass the
      U-Boot environment and boot menu entirely (U-Boot only): U-Boot then
      goes straight to the ESP, with its boot command compiled into the
      binary.
    '';
  };

  config = lib.mkIf (cfg.enable && cfg.efiBoot) {
    assertions = [
      {
        assertion = cfg.buildFirmware;
        message = ''
          hardware.bananapi.bpi-r4-pro.efiBoot needs buildFirmware: the EFI
          boot environment (EFI loader, boot manager, no persistent EFI
          variables) is part of our own BL33 build.  The vendor firmware's
          default environment boots a raw FIT, not the ESP.
        '';
      }
    ];

    # --- systemd-boot ---------------------------------------------------
    #
    # CONTRIBUTING.md: use `mkDefault` for anything the user might reasonably
    # want to override, and in particular do not force a bootloader choice.  A
    # board that boots through U-Boot's EFI loader needs an EFI-capable loader,
    # but that is a default, not an opinion this profile gets to impose -- a
    # user who wants a different one may set it.  The spacemit/k3-pico-itx
    # profile, which is the closest precedent, uses mkDefault for all of these.
    boot.loader.systemd-boot.enable = lib.mkDefault true;
    # No EFI variables on this board: U-Boot's variable store is in RAM and
    # the EDK2 port uses `PcdEmuVariableNvModeEnable`, so bootctl must not try
    # to write BootOrder/Boot####.
    boot.loader.efi.canTouchEfiVariables = lib.mkDefault false;
    # The kernel + initrd live on the ESP so the UEFI firmware can find them
    # without a Linux-visible root filesystem.  The ESP is a dedicated VFAT
    # partition created by ./sd-image.nix and mounted here; systemd-boot treats
    # this as efiSysMountPoint.
    boot.loader.efi.efiSysMountPoint = lib.mkDefault "/boot";

    # Keep a healthy number of generations so a bad upgrade is always rollable
    # from the systemd-boot menu on the serial console.
    boot.loader.systemd-boot.configurationLimit = lib.mkDefault 20;

    # The FIT used to disable every NixOS loader; that was correct then and is
    # exactly wrong now.  grub/extlinux stay off by default: systemd-boot is the
    # loader this profile ships, and `mkDefault` lets the user choose another.
    boot.loader.grub.enable = lib.mkDefault false;
    boot.loader.generic-extlinux-compatible.enable = lib.mkDefault false;

    # --- the ESP must exist and be labelled -----------------------------
    fileSystems."/boot" = {
      device = "/dev/disk/by-partlabel/${espLabel}";
      fsType = "vfat";
      options = [
        "fmask=0077"
        "dmask=0077"
      ];
    };

    # systemd-boot's own package is used by the installer path; on this board we
    # pre-populate instead (see ./sd-image.nix), so make sure the `bootctl`
    # semantics are right for a variable-less install.
    boot.loader.systemd-boot.graceful = lib.mkDefault true;
  };
}
