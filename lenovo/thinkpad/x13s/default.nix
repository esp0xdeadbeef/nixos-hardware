{
  config,
  lib,
  pkgs,
  ...
}:

let
  deviceTree = config.hardware.deviceTree;
  modemmanager = config.networking.modemmanager;

  # Based on RFC 9542 and SLAP.
  macFrom =
    salt:
    lib.throwIfNot (builtins.match "[a-z0-9-]+" salt != null)
      "macFrom: salt must match [a-z0-9-]+, got ${builtins.toJSON salt}"
      (
        pkgs.writeShellScript "mac-from-${salt}" ''
          hash=$(printf '%s:%s' "$(< /etc/machine-id)" "${salt}" \
            | ${pkgs.coreutils}/bin/sha256sum)

          printf '%s:%s:%s:%s:%s:%s\n' \
            "''${hash:0:1}2" "''${hash:2:2}" \
            "''${hash:4:2}" "''${hash:6:2}" \
            "''${hash:8:2}" "''${hash:10:2}"
        ''
      );

  cfg = config.hardware.lenovo.x13s;
in
{
  imports = [
    ../.
    ../../../common/pc/laptop
    ./patches.nix
  ];

  options.hardware.lenovo.x13s = {
    wifiMAC = lib.mkOption {
      type = lib.types.nullOr (lib.types.strMatching "([0-9a-f]{2}(:[0-9a-f]{2}){5}|)");
      description = ''
        Wi-Fi MAC address to set on boot. When not set a random MAC
        address is assigned. Expects lowercase. Set to an empty string
        to have the system automatically generate the MAC address.
      '';
      default = null;
    };

    bluetoothMACWaitSeconds = lib.mkOption {
      type = lib.types.ints.positive;
      default = 20;
      description = ''
        How long to wait for the Bluetooth adapter to register with the
        kernel mgmt layer before setting the MAC address. With
        `bluetoothMACRebind` enabled this is the budget for each of the two
        waits (before and after the rebind).
      '';
    };

    bluetoothMACRebind = lib.mkOption {
      type = lib.types.bool;
      default = false;
      description = ''
        Recover from the X13s serdev attach race by unbinding and rebinding
        `hci_uart_qca` when no mgmt index appears within
        `bluetoothMACWaitSeconds`.

        Off by default because unbinding `qca_serdev` is not safe on every
        kernel: on 6.18.x the remove path takes a kernel oops
        (`qca_close` -> `debugfs_remove` -> `simple_recursive_removal`,
        `down_write` with `preempt_count` 1), which kills the unit with
        SIGSEGV and leaves the controller unbound for the rest of the boot.
        Enabling this trades "the MAC could not be set this boot" for "try
        to force the attach, possibly wedging the driver".
      '';
    };

    bluetoothMAC = lib.mkOption {
      type = lib.types.nullOr (lib.types.strMatching "([0-9A-F]{2}(:[0-9A-F]{2}){5})");
      description = ''
        Bluetooth MAC address to set on boot. If null, the MAC is
        generated using /etc/machine-id to seed the random generator.
        When not set, bluetooth.service fails to start. Expects
        upper case.
      '';
      default = null;
    };
  };

  config = lib.mkMerge ([

    # Wi-Fi
    (lib.mkIf (cfg.wifiMAC != null && cfg.wifiMAC != "") {
      # https://github.com/jhovold/linux/wiki/X13s#wi-fi
      services.udev.extraRules = builtins.concatStringsSep ", " [
        ''ACTION=="add"''
        ''SUBSYSTEM=="net"''
        ''KERNELS=="0006:01:00.0"''
        ''RUN+="${pkgs.iproute2}/bin/ip link set dev $name address ${cfg.wifiMAC}"''
      ];
    })
    (lib.mkIf (cfg.wifiMAC == null) {
      # https://github.com/jhovold/linux/wiki/X13s#wi-fi
      services.udev.extraRules = builtins.concatStringsSep ", " [
        ''ACTION=="add"''
        ''SUBSYSTEM=="net"''
        ''KERNELS=="0006:01:00.0"''
        ''PROGRAM="${macFrom "wifi"}"''
        ''RUN+="${pkgs.iproute2}/bin/ip link set dev $name address %c"''
      ];
    })

    # Bluetooth
    (lib.mkIf config.hardware.bluetooth.enable {
      # https://github.com/jhovold/linux/wiki/X13s#bluetooth
      systemd.services.bluetooth-x13s-mac = {
        wantedBy = [ "bluetooth.target" ];
        before = [ "bluetooth.service" ];
        requiredBy = [ "bluetooth.service" ];
        after = [ "sys-subsystem-bluetooth-devices-hci0.device" ];
        bindsTo = [ "sys-subsystem-bluetooth-devices-hci0.device" ];
        stopIfChanged = false;
        restartIfChanged = false;

        script = ''
          BT_MGMT=${config.hardware.bluetooth.package}/bin/btmgmt

          BLUETOOTH_MAC="${lib.optionalString (cfg.bluetoothMAC != null) cfg.bluetoothMAC}"

          if [ "$BLUETOOTH_MAC" = "" ] ; then
            BLUETOOTH_MAC="$(${macFrom "bluetooth"})"
          fi
          BLUETOOTH_MAC="''${BLUETOOTH_MAC^^}"

          echo "Waiting for Adapter"

          # Wait for the controller to be *registered with the mgmt layer*.
          #
          # Do not grep btmon output for a progress message: on the X13s the
          # serdev attach (hci_uart_qca -> hci_register_dev) can complete
          # before or after this unit starts, and btmon only replays its ring
          # buffer, so the text it prints depends purely on how late we look.
          # The old `grep -q -m 1 "Unconfigured Index Ad" || true` therefore
          # blocked until TimeoutSec whenever the adapter was already up, and
          # the `|| true` turned a missing match into a hang instead of an
          # error.
          #
          # The one thing that actually matters is whether `btmgmt` can see
          # index 0. Poll for that with a bounded deadline.
          deadline=$((SECONDS + ${toString cfg.bluetoothMACWaitSeconds}))
          until $BT_MGMT info 2>/dev/null | grep -q '^Index list with [1-9]'; do
            if [ "$SECONDS" -ge "$deadline" ]; then
              if [ "${if cfg.bluetoothMACRebind then "1" else "0"}" != "1" ]; then
                # Not recovering: see `bluetoothMACRebind`. Report and fail,
                # so bluetooth.service does not start against a missing
                # adapter.
                echo "Bluetooth adapter never registered; cannot set MAC." >&2
                exit 1
              fi
              # The controller did not register. On this board that is the
              # known serdev probe race: the QCA firmware is up but
              # hci_register_dev never ran, so no mgmt index exists and the
              # MAC cannot be set. Rebinding the serdev driver re-runs the
              # attach -- but see `bluetoothMACRebind`: this is unsafe on
              # kernels whose `qca_serdev_remove` path oopses (6.18.x).
              echo "No mgmt index after $SECONDS s; rebinding hci_uart_qca" >&2
              driver=/sys/bus/serial/drivers/hci_uart_qca
              if [ -w "$driver/bind" ]; then
                # Find the serdev node itself rather than walking from
                # /sys/class/bluetooth/hci0: once the device failed to
                # register, that symlink is dangling and names nothing.
                # Only unbind a node that is currently bound -- writing an
                # unbound name to `unbind` returns ENODEV.
                serdev=$(ls /sys/bus/serial/devices 2>/dev/null \
                  | grep -m1 -x 'serial[0-9]*-[0-9]*')
                if [ -n "$serdev" ]; then
                  echo "rebinding $serdev" >&2
                  if [ -e "$driver/$serdev" ]; then
                    echo "$serdev" > "$driver/unbind" 2>/dev/null || true
                  fi
                  sleep 1
                  echo "$serdev" > "$driver/bind" 2>/dev/null || true
                fi
              fi
              deadline=$((SECONDS + ${toString cfg.bluetoothMACWaitSeconds}))
              until $BT_MGMT info 2>/dev/null | grep -q '^Index list with [1-9]'; do
                if [ "$SECONDS" -ge "$deadline" ]; then
                  echo "Bluetooth adapter never registered; cannot set MAC." >&2
                  exit 1
                fi
                sleep 1
              done
              break
            fi
            sleep 1
          done

          # `public-addr` is a one-shot per power cycle: the controller rejects
          # it once an address is already set (0x0b Rejected). Rebinding after
          # a failed register therefore leaves the chip on the address we
          # wanted anyway, so only issue the command when the running address
          # differs. This keeps the unit idempotent instead of failing on the
          # exact boot it was meant to fix.
          current=$($BT_MGMT --index 0 info 2>/dev/null \
            | sed -n 's/^[[:space:]]*addr \([0-9A-Fa-f:]*\).*/\1/p' \
            | tr '[:lower:]' '[:upper:]')

          if [ "$current" = "$BLUETOOTH_MAC" ]; then
            echo "MAC already set to $BLUETOOTH_MAC; nothing to do"
            exit 0
          fi

          echo "Assigning MAC: $BLUETOOTH_MAC"

          if ! $BT_MGMT --index 0 public-addr "$BLUETOOTH_MAC"; then
            # A rejected set is only an error if the address is still wrong.
            current=$($BT_MGMT --index 0 info 2>/dev/null \
              | sed -n 's/^[[:space:]]*addr \([0-9A-Fa-f:]*\).*/\1/p' \
              | tr '[:lower:]' '[:upper:]')
            if [ "$current" = "$BLUETOOTH_MAC" ]; then
              echo "MAC already set to $BLUETOOTH_MAC"
              exit 0
            fi
            echo "Failed to set Bluetooth MAC (current=${current:-none})" >&2
            exit 1
          fi
          exit 0
        '';

        serviceConfig = {
          Type = "oneshot";
          PrivateTmp = "true";
          RemainAfterExit = true;
          # The unit now owns its own bounded wait (and a rebind retry), so the
          # systemd timeout only has to be larger than the script's deadline.
          TimeoutSec = "${toString (cfg.bluetoothMACWaitSeconds * 3)}s";
        };
      };
    })

    # Modem
    (lib.mkIf (modemmanager.enable) {
      # https://github.com/jhovold/linux/wiki/X13s#modem
      networking.modemmanager.fccUnlockScripts = [
        {
          id = "105b:e0c3";
          path = "${modemmanager.package}/share/ModemManager/fcc-unlock.available.d/105b";
        }
      ];
    })

    # Camera
    {
      # https://github.com/jhovold/linux/wiki/X13s#camera
      services.udev.extraRules = ''
        ACTION=="add", SUBSYSTEM=="dma_heap", KERNEL=="linux,cma", GROUP="video", MODE="0660"
        ACTION=="add", SUBSYSTEM=="dma_heap", KERNEL=="system", GROUP="video", MODE="0660"
      '';
    }

    # USB runtime PM
    {
      # dwc3 forbids runtime PM at probe and leaves the policy to userspace.
      # Left forbidden, each idle controller keeps its GDSC at nominal on CX
      # and a 1 GB/s (avg) / 2.5 GB/s (peak) DDR vote, awake and across
      # s2idle. Allowing it lets idle controllers suspend; remote wakeup
      # stays enabled. "bind" because probe resets power/control; "add" for
      # coldplug, as the glue binds before udev starts.
      services.udev.extraRules = ''
        ACTION=="add|bind", SUBSYSTEM=="platform", DRIVER=="dwc3-qcom|dwc3-qcom-legacy|dwc3|xhci-hcd", TEST=="power/control", ATTR{power/control}="auto"
      '';
    }

    # Minimum requirements for a running system
    {
      hardware = {
        enableRedistributableFirmware = lib.mkDefault true;
        deviceTree = {
          enable = true;
          filter = lib.mkDefault "sc8280xp-lenovo-thinkpad-x13s*.dtb";
          name = lib.mkDefault "qcom/sc8280xp-lenovo-thinkpad-x13s.dtb";
        };
      };

      boot = {
        # https://github.com/jhovold/linux/wiki/X13s#kernel-command-line
        kernelParams = [
          "clk_ignore_unused"
          "pd_ignore_unused"
          "arm64.nopauth"
          # "efi=noruntime"
        ];

        initrd.availableKernelModules = [
          "nvme"
          "phy-qcom-qmp-pcie"

          "i2c-core"
          "i2c-hid"
          "i2c-hid-of"
          "i2c-qcom-geni"

          "leds_qcom_lpg"
          "pwm_bl"
          "qrtr"
          "pmic_glink_altmode"
          "gpio_sbu_mux"
          "phy-qcom-qmp-combo"
          "gpucc_sc8280xp"
          "dispcc_sc8280xp"
          "phy_qcom_edp"
          "panel-edp"
        ]
        ++ lib.optionals (lib.versionOlder config.boot.kernelPackages.kernel.version "7") [ "msm" ]
        ++ lib.optionals (lib.versionAtLeast config.boot.kernelPackages.kernel.version "7") [
          "pwrseq-qcom-wcn"
          "pci-pwrctrl-pwrseq"
        ];
      };
    }

    # boot loader needs to know about and handle the dtb for the system. systemd-boot handles this
    # automagically when hardware.deviceTree.enable is true since 24.11
    (lib.mkIf
      (
        config.boot.loader.systemd-boot.enable
        && deviceTree.enable
        && (lib.versionOlder config.system.nixos.release "24.11")
      )
      {
        assertions =
          let
            dtbParams = lib.filter (lib.hasPrefix "dtb=") config.boot.kernelParams;
          in
          [
            {
              assertion = lib.length dtbParams == 1;
              message = ''
                The kernelParam `dtb=` is now handled by the x13s module. Remove it from your configuration to continue.
              '';
            }
          ];

        boot = {
          loader.systemd-boot.extraFiles = {
            "dtbs/${deviceTree.kernelPackage.version}" = "${deviceTree.package}";
          };

          kernelParams = [ "dtb=dtbs/${deviceTree.kernelPackage.version}/${deviceTree.name}" ];
        };
      }
    )

    (lib.mkIf
      (
        config.boot.loader.systemd-boot.enable
        && deviceTree.enable
        && (lib.versionAtLeast config.system.nixos.release "24.11")
      )
      {
        assertions =
          let
            dtbParams = lib.filter (lib.hasPrefix "dtb=") config.boot.kernelParams;
          in
          [
            {
              assertion = lib.length dtbParams == 0;
              message = ''
                The devicetree is handled by the systemd-boot module. Remove the `dtb=` kernelParam from your configuration to continue.
              '';
            }
          ];
      }
    )

    # GRUB does not handle device tree yet
    (lib.mkIf (config.boot.loader.grub.enable) {
      warnings = lib.optional (
        !config.boot.loader.grub.efiSupport
      ) "grub.efiSupport is required for Lenovo Thinkpad x13s";
      boot = {
        loader.grub = {
          extraPerEntryConfig = ''
            devicetree /dtbs/${deviceTree.kernelPackage.version}/${deviceTree.name}
          '';
          extraFiles =
            let
              deviceTrees = lib.map (lib.removePrefix "${deviceTree.package}/") (
                lib.filesystem.listFilesRecursive "${deviceTree.package}"
              );
            in
            lib.listToAttrs (
              lib.map (dt: {
                # It's alright to throw away the context here. We still have context through the value
                # and the context is not needed to generate paths based on filenames in the device tree
                name = builtins.unsafeDiscardStringContext "dtbs/${deviceTree.kernelPackage.version}/${dt}";
                value = "${deviceTree.package}/${dt}";
              }) deviceTrees
            );
        };
      };
    })

  ]);
}
