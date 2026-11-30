# Everything `nix build .#<name>` or `nix run .#<name>` can build or run.
{
  self,
  pkgs,
}: let
  inherit (pkgs) lib stdenv;
  isMac = stdenv.hostPlatform.system == "aarch64-darwin";
  macBuilder = import ./mac-builder.nix pkgs;
  version = builtins.substring 0 8 (self.lastModifiedDate or "19700101");

  goPackage = pname: subPackages:
    pkgs.buildGoLatestModule {
      inherit pname version subPackages;
      src = self;
      # After changing go.mod, set this to lib.fakeHash and build: the error shows the new hash.
      # `go mod vendor` differs between macOS and Linux for this module, hence two hashes.
      vendorHash =
        if stdenv.hostPlatform.isDarwin
        then "sha256-Ztwu8aR4HhkukPqKJuuqjN2rK1M4iYtDp6ZMMhZN8tw="
        else "sha256-Kq+nJF8bkYmam+WlLpxRyZuzgJv6vPug1j/RKycQ8s4=";
      ldflags = [
        "-X github.com/nais/device/internal/version.Revision=${self.rev or "dirty"}"
        "-X github.com/nais/device/internal/version.Version=${version}"
        "-X github.com/nais/device/internal/otel.endpointURL=https://collector-internet.nav.cloud.nais.io"
      ];
      meta.license = lib.licenses.mit;
    };

  # GCE image for one controlplane role; see doc/gce-images.md.
  gceImage = role:
    (self.inputs.nixpkgs.lib.nixosSystem {
      modules = [
        self.nixosModules.controlplane
        ./gce.nix
        {
          nixpkgs.pkgs = pkgs;
          services.naisdevice-controlplane.role = role;
        }
      ];
    }).config.system.build.googleComputeImage;
in
  {
    default = self.packages.${stdenv.hostPlatform.system}.naisdevice;
    naisdevice = goPackage "naisdevice" ["cmd/naisdevice-helper" "cmd/naisdevice-systray" "cmd/naisdevice-agent"];
  }
  // lib.optionalAttrs stdenv.hostPlatform.isLinux {
    controlplane = goPackage "naisdevice-controlplane" ["cmd/apiserver" "cmd/enroller" "cmd/gateway-agent" "cmd/prometheus-agent" "cmd/controlplane-cli"];
    fakeidp = goPackage "fakeidp" ["test/e2e/fakeidp"]; # stands in for Entra ID in the e2e test
  }
  // lib.optionalAttrs (stdenv.hostPlatform.system == "x86_64-linux") {
    gce-image-apiserver = gceImage "apiserver";
    gce-image-gateway-agent = gceImage "gateway-agent";
    gce-image-prometheus-agent = gceImage "prometheus-agent";
  }
  // lib.optionalAttrs (stdenv.hostPlatform.isLinux || isMac) {
    e2e = import ./tests/run-e2e.nix {
      inherit pkgs;
      setup = lib.optionalString isMac macBuilder.e2eSetup;
    };
  }
  // lib.optionalAttrs isMac {inherit (macBuilder) linux-builder;}
