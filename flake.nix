{
  description = "naisdevice";

  inputs = {
    nixpkgs.url = "github:NixOS/nixpkgs/nixos-unstable";

    flake-parts.url = "github:hercules-ci/flake-parts";
    flake-root.url = "github:srid/flake-root";

    devshell.url = "github:numtide/devshell";
    devshell.inputs.nixpkgs.follows = "nixpkgs";
  };

  outputs = inputs:
    inputs.flake-parts.lib.mkFlake {inherit inputs;} {
      imports = [inputs.flake-root.flakeModule];
      systems = [
        "x86_64-linux"
        "aarch64-linux"
        "aarch64-darwin"
        "x86_64-darwin"
      ];
      perSystem = {
        config,
        pkgs,
        system,
        ...
      }: let
        controlplaneRoles = ["apiserver" "gateway-agent" "prometheus-agent"];
        # GCE images, one per controlplane role: gce-image-apiserver, ...
        gceImages = pkgs.lib.optionalAttrs (system == "x86_64-linux") (pkgs.lib.genAttrs' controlplaneRoles (role:
          pkgs.lib.nameValuePair "gce-image-${role}"
          (inputs.nixpkgs.lib.nixosSystem {
            modules = [
              inputs.self.nixosModules.controlplane
              ./packaging/nix/controlplane/gce.nix
              {
                nixpkgs.pkgs = pkgs;
                services.naisdevice-controlplane = {
                  inherit role;
                  package = config.packages.controlplane;
                };
              }
            ];
          })
          .config
          .system
          .build
          .googleComputeImage));
      in {
        _module.args.pkgs = import inputs.nixpkgs {
          inherit system;
          overlays = [
            (import ./packaging/nix/naisdevice/overlay.nix) # Allows referencing new versions of go before landed in channel
          ];
        };
        legacyPackages = pkgs;
        packages =
          {
            default = config.packages.naisdevice;
            naisdevice = pkgs.callPackage ./packaging/nix/naisdevice/package.nix {
              inherit (inputs) self;
            };
            apiserver = pkgs.callPackage ./packaging/nix/controlplane/package.nix {
              inherit (inputs) self;
              pname = "apiserver";
              subPackages = ["cmd/apiserver"];
            };
          }
          // pkgs.lib.optionalAttrs (system == "aarch64-darwin") (
            removeAttrs (pkgs.callPackage ./packaging/nix/linux-builder.nix {}) ["override" "overrideDerivation"]
          )
          // pkgs.lib.optionalAttrs pkgs.stdenv.hostPlatform.isLinux {
            controlplane = pkgs.callPackage ./packaging/nix/controlplane/package.nix {
              inherit (inputs) self;
              pname = "naisdevice-controlplane";
              subPackages = ["cmd/apiserver" "cmd/enroller" "cmd/gateway-agent" "cmd/prometheus-agent" "cmd/controlplane-cli"];
            };
          }
          // gceImages;
        checks =
          {
            naisdevice = pkgs.callPackage ./packaging/nix/naisdevice/test.nix {
              inherit (config.packages) naisdevice;
            };
          }
          // pkgs.lib.mapAttrs' (name: image:
            pkgs.lib.nameValuePair "${name}-boot" (pkgs.callPackage ./packaging/nix/controlplane/image-boot-check.nix {
              inherit image;
              role = pkgs.lib.removePrefix "gce-image-" name;
            }))
          gceImages
          // pkgs.lib.optionalAttrs (pkgs.stdenv.hostPlatform.isLinux || system == "aarch64-darwin") {
            # On macOS the VMs run on the Mac itself; only the Linux guests come from a builder.
            e2e = let
              guestSystem =
                if pkgs.stdenv.hostPlatform.isLinux
                then system
                else "aarch64-linux";
              guestPkgs = inputs.self.legacyPackages.${guestSystem};
            in
              import ./packaging/nix/tests/e2e.nix {
                hostPkgs = pkgs;
                pkgs = guestPkgs;
                inherit (inputs.self.packages.${guestSystem}) controlplane;
                fakeidp = guestPkgs.callPackage ./packaging/nix/controlplane/package.nix {
                  inherit (inputs) self;
                  pname = "fakeidp";
                  subPackages = ["test/e2e/fakeidp"];
                };
                naisdeviceModule = inputs.self.nixosModules.naisdevice;
                controlplaneModule = inputs.self.nixosModules.controlplane;
              };
          };
        devShells.default = pkgs.mkShell {
          packages = with pkgs; [
            gcc # needed for sqlite3-go
            gnumake
            go_latest
            gopls
            graphviz
            imagemagick
            protobuf
            sqlite-interactive # -interactive gives readline / ncurses
          ];
        };
      };
      flake = {
        nixosModules = rec {
          default = naisdevice;
          controlplane = ./packaging/nix/controlplane/module.nix;
          naisdevice = {
            pkgs,
            lib,
            config,
            ...
          }:
            import ./packaging/nix/naisdevice/module.nix {
              inherit (inputs) self;
              inherit
                lib
                pkgs
                config
                ;
            };
        };
      };
    };
}
