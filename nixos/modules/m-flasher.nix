{
  pkgs,
  ...
}:
{
  imports = [
    ../nixosModules/m-flasher.nix
  ];

  nixpkgs.overlays = [
    (final: prev: prev.lib.callPackageWith prev ../packages/m-flasher.nix { })
  ];

  hardware.m-flasher = {
    enable = true;
    m-flasherPackage = pkgs.m-flasher.override { prebuilt = true; };
  };
}
