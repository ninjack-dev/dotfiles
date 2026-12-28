{
  lib,
  pkgs,
  inputs,
  config,
  ...
}:
{
  boot = {
    kernelPackages = pkgs.linuxKernel.packages.linux_zen;
    kernelParams = [
      # CLx re-enable on resume races USB3 tunnel reactivation, breaking USB3 and all
      # DP tunnels on my CalDigit Element 5 Hub / Intel Barlow Ridge setup.
      # See Pi session 01a2adff-a6c6-7695-ac65-5e44801f0896
      "thunderbolt.clx=0"
    ];
    kernel = {
      sysctl."kernel.sysrq" = 1;
    };
    loader = {
      efi.canTouchEfiVariables = true;
      grub.enable = true;
      grub.device = "nodev";
      grub.efiSupport = true;
      grub.useOSProber = true;
      grub.configurationLimit = 5;
    };
    tmp.cleanOnBoot = true;

  };
}
