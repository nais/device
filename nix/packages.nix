# Everything `nix build .#<name>` or `nix run .#<name>` can build or run.
{
  self,
  pkgs,
}: let
  inherit (pkgs) lib stdenv;
  isMac = stdenv.hostPlatform.system == "aarch64-darwin";
  macBuilder = import ./mac-builder.nix pkgs;

  # Only what the Go build reads, so other changes (docs, CI, Nix) don't rebuild the binaries.
  src = lib.fileset.toSource {
    root = ../.;
    fileset = lib.fileset.unions [../go.mod ../go.sum ../assets ../cmd ../internal ../pkg ../test];
  };
  # Identifies the source instead of the commit, so the same code gives the same binaries.
  sourceHash = builtins.substring 0 8 (builtins.unsafeDiscardStringContext (baseNameOf src));
  version = "nix-${sourceHash}";

  goPackage = pname: subPackages:
    pkgs.buildGoLatestModule {
      inherit pname version subPackages src;
      # Hash of the Go module downloads. Kept up to date by `mise run nix:vendor-hash`, and on
      # pull requests by .github/workflows/vendor-hash.yaml.
      proxyVendor = true; # same downloads on every platform, so one hash fits all
      vendorHash = lib.fileContents ./vendor-hash.txt;
      ldflags = [
        "-X github.com/nais/device/internal/version.Revision=${sourceHash}"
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
