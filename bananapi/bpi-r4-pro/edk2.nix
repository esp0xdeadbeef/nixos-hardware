{
  lib,
  stdenv,
  fetchFromGitHub,
  bc,
  bison,
  flex,
  python3,
  buildPackages,
  # The board DT to embed in the FD.  The EDK2 port installs it as the UEFI
  # configuration table; systemd-boot may override it with its own
  # `devicetree` entry.
  dtb,
  ...
}:

# EDK2 (UEFI) BL33 for the BPI-R4 / BPI-R4 Pro (MediaTek MT7988A).
#
# This packages the public MT7988 port from
#   https://github.com/c-po/bpi-r4-edk2  (branch master)
#
# It is NOT part of Tianocore's edk2-platforms: the platform and silicon
# package live in that repository.  The port provides:
#
#   Platform/BananaPi/BpiR4        BDS, console, DT loader, MAC setup
#   Silicon/MediaTek/MT7988Pkg     MtkMsdcDxe (SD/eMMC), MtkXhciDxe (USB),
#                                  boot-medium detection, I2C/EEPROM MACs
#
# The FD is linked at 0x41E00000, which is the MT7988 ATF BL33_BASE, and is
# packed into the FIP as --nt-fw (see ./fip.nix).  systemd-boot then runs from
# the ESP exactly as it does on a board with vendor UEFI.
#
# The repository is BPI-R4-specific.  For the BPI-R4 Pro 4E we embed the Pro
# 4E DT; the MAC/EEPROM and port-table fixups may log errors if the Pro board
# differs, but they do not block booting.  Validate on hardware before
# treating this as production firmware.

let
  # The exact commits the public port pins in .gitmodules.  The edk2 hash is
  # the same tree nixpkgs uses for its `edk2` package, but we build the
  # platform ourselves rather than using that package's prebuilt BaseTools.
  edk2 = fetchFromGitHub {
    owner = "tianocore";
    repo = "edk2";
    rev = "2970e5699ba6267f3384ffab20f96647578aebc8";
    hash = "sha256-LRq5SGAcqMl9PlSaV/Q2qE1HLMXHghozwgZP4A3FCts=";
    fetchSubmodules = true;
  };

  edk2-platforms = fetchFromGitHub {
    owner = "tianocore";
    repo = "edk2-platforms";
    rev = "a46be4f60a0dd7b6aae0f46e6237a398a5f4151a";
    hash = "sha256-/SxPsoaX3rDBqiJ9YzW469GjX/s+OOo2JlcEwX6w90E=";
  };

  bpi-r4-edk2 = fetchFromGitHub {
    owner = "c-po";
    repo = "bpi-r4-edk2";
    # `master` is the implementation; the default `main` branch only has the
    # licence, which is why a naive tree listing makes the port look empty.
    rev = "bcebebd14b8721795b87ef3e6cdec23ec885c43a";
    hash = "sha256-wM7956MZrnV9NTtw7IR7zi4J+SrtRsa0/ncDh8LvGRc=";
  };
in
stdenv.mkDerivation {
  pname = "edk2-bpi-r4";
  version = "0.1";

  dontUnpack = true;

  nativeBuildInputs = [
    bc
    bison
    flex
    python3
    buildPackages.stdenv.cc
  ];

  # BaseTools are host tools.  They link against the native libuuid; the
  # target toolchain is only used by build.py for the AArch64 modules.
  depsBuildBuild = [
    buildPackages.openssl
    buildPackages.util-linux
  ];

  buildPhase = ''
    runHook preBuild

    mkdir -p workspace
    cp -r ${edk2} workspace/edk2
    cp -r ${edk2-platforms} workspace/edk2-platforms
    cp -r ${bpi-r4-edk2}/edk2/bpi-r4-platform workspace/bpi-r4-platform
    chmod -R u+w workspace

    install -m644 ${dtb} workspace/bpi-r4-platform/Platform/BananaPi/BpiR4/BpiR4-sd.dtb
    install -m644 ${dtb} workspace/bpi-r4-platform/Platform/BananaPi/BpiR4/BpiR4-emmc.dtb

    cd workspace
    ( cd edk2 && patch -p1 < ${bpi-r4-edk2}/patches/edk2-xhci-mtk-sch.patch )

    # The tree's wrappers and Python tools have `#!/usr/bin/env ...` shebangs;
    # the Nix build sandbox has no /usr/bin/env.
    patchShebangs edk2/BaseTools/BinWrappers/PosixLike edk2/BaseTools/Source/Python

    export WORKSPACE=$PWD
    export EDK_TOOLS_PATH=$PWD/edk2/BaseTools
    export PACKAGES_PATH=$PWD/edk2:$PWD/edk2-platforms:$PWD/bpi-r4-platform
    export GCC_AARCH64_PREFIX=${stdenv.cc.targetPrefix}
    export PYTHON_COMMAND=${python3}/bin/python3
    export PYTHONPATH=$EDK_TOOLS_PATH/Source/Python
    export PATH=$EDK_TOOLS_PATH/BinWrappers/PosixLike:$EDK_TOOLS_PATH/Source/C/bin:$PATH

    # BaseTools are built for the build host, not the target.  Use the native
    # compiler and native libuuid/openssl; the cross compiler is picked up by
    # build.py through GCC_AARCH64_PREFIX.
    export CC=${buildPackages.stdenv.cc}/bin/cc
    export CXX=${buildPackages.stdenv.cc}/bin/c++
    export AR=${buildPackages.stdenv.cc.bintools}/bin/ar
    export LD=${buildPackages.stdenv.cc.bintools}/bin/ld
    export RANLIB=${buildPackages.stdenv.cc.bintools}/bin/ranlib
    export LIBRARY_PATH=${lib.getLib buildPackages.util-linux}/lib:${lib.getLib buildPackages.openssl}/lib
    export CPATH=${lib.getDev buildPackages.util-linux}/include:${lib.getDev buildPackages.openssl}/include

    # BaseTools' default target also runs its own test suite, which has two
    # known failures in this tree.  Build just the host tools we need.
    make -C edk2/BaseTools -j$NIX_BUILD_CORES Source/C Source/Python

    # edksetup.sh would normally create these; call build.py directly so the
    # script cannot reset WORKSPACE/PACKAGES_PATH.
    mkdir -p Conf
    cp edk2/BaseTools/Conf/tools_def.template Conf/tools_def.txt
    cp edk2/BaseTools/Conf/target.template Conf/target.txt
    cp edk2/BaseTools/Conf/build_rule.template Conf/build_rule.txt

    python3 $EDK_TOOLS_PATH/Source/Python/build/build.py \
      -a AARCH64 -t GCC -b DEBUG -n $NIX_BUILD_CORES \
      -p Platform/BananaPi/BpiR4/BpiR4.dsc

    runHook postBuild
  '';

  installPhase = ''
    runHook preInstall
    mkdir -p $out
    install -m644 Build/BpiR4/DEBUG_GCC/FV/BPI_R4_EFI.fd $out/BPI_R4_EFI.fd
    runHook postInstall
  '';

  dontStrip = true;

  meta = with lib; {
    description = "EDK2 UEFI (BL33) for the Banana Pi BPI-R4 / BPI-R4 Pro (MT7988A)";
    homepage = "https://github.com/c-po/bpi-r4-edk2";
    license = licenses.bsd2Patent;
    platforms = [
      "aarch64-linux"
      "x86_64-linux"
    ];
  };
}
