{
  config,
  lib,
  pkgs,
  ...
}:
let
  cfg = config.hardware.m-flasher;
in
{
  options.hardware.m-flasher = {
    enable = lib.mkEnableOption "udev rules and package for m-flasher compatible M-VAVE synthesizers";

    m-flasherPackage = lib.mkOption {
      type = lib.types.package;
      default = pkgs.m-flasher;
      defaultText = lib.literalExpression "pkgs.m-flasher";
      description = "The m-flasher package to use.";
    };
  };

  config = lib.mkIf cfg.enable {
    # M-Flasher talks to the synth in download mode via SCSI generic passthrough (SG_IO).
    boot.kernelModules = [ "sg" ];
    services.udev.packages = [ cfg.m-flasherPackage ];
    environment.systemPackages = [ cfg.m-flasherPackage ];
  };
}
