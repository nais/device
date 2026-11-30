# NixOS module for devices: runs naisdevice-helper. Enable with `services.naisdevice.enable = true;`.
self: {
  config,
  lib,
  pkgs,
  ...
}: let
  cfg = config.services.naisdevice;
in {
  options.services.naisdevice = {
    enable = lib.mkEnableOption "naisdevice-helper service";
    package = lib.mkOption {
      type = lib.types.package;
      default = self.packages.${pkgs.stdenv.hostPlatform.system}.naisdevice;
      defaultText = lib.literalExpression "naisdevice.packages.\${system}.naisdevice";
      description = "The naisdevice package to use.";
    };
  };

  config = lib.mkIf cfg.enable {
    systemd.services.naisdevice-helper = {
      description = "naisdevice-helper service";
      wantedBy = ["multi-user.target"];
      serviceConfig.ExecStart = "${cfg.package}/bin/naisdevice-helper";
      serviceConfig.Restart = "always";
    };
  };
}
