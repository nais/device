{
  pname,
  subPackages,
  pkgs,
  self,
  ...
}: let
  version = builtins.substring 0 8 (self.lastModifiedDate or self.lastModified or "19700101");
  rev = self.rev or "dirty";
in
  pkgs.buildGoLatestModule {
    inherit pname subPackages version;
    src = self;
    vendorHash = pkgs.callPackage ../vendor-hash.nix {};

    ldflags = [
      "-X github.com/nais/device/internal/version.Revision=${rev}"
      "-X github.com/nais/device/internal/version.Version=${version}"
      "-X github.com/nais/device/internal/otel.endpointURL=https://collector-internet.nav.cloud.nais.io"
    ];

    meta = with pkgs.lib; {
      description = "naisdevice ${pname}";
      homepage = "https://github.com/nais/device";
      license = licenses.mit;
    };
  }
