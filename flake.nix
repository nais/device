{
  description = "naisdevice";

  inputs.nixpkgs.url = "github:NixOS/nixpkgs/nixos-unstable";

  outputs = {
    self,
    nixpkgs,
  }: let
    inherit (nixpkgs) lib;
    forAllSystems = f: lib.genAttrs ["x86_64-linux" "aarch64-linux" "aarch64-darwin"] (system: f nixpkgs.legacyPackages.${system});
  in {
    # nix build .#<name>
    packages = forAllSystems (pkgs: import ./nix/packages.nix {inherit self pkgs;});

    # nix flake check, or nix build .#checks.<system>.<name>
    checks = forAllSystems (pkgs: let
      packages = self.packages.${pkgs.stdenv.hostPlatform.system};
      imageBootChecks = lib.mapAttrs' (name: image: {
        name = "${name}-boot";
        value = pkgs.callPackage ./nix/tests/image-boot.nix {
          inherit image;
          role = lib.removePrefix "gce-image-" name;
        };
      }) (lib.filterAttrs (name: _: lib.hasPrefix "gce-image-" name) packages);
    in
      {
        formatting = pkgs.runCommand "nix-formatting" {} "${lib.getExe pkgs.alejandra} --check ${./flake.nix} ${./nix} && touch $out";
        help-text = pkgs.callPackage ./nix/tests/help-text.nix {inherit (packages) naisdevice;};
        e2e = import ./nix/tests/e2e.nix {
          inherit self;
          hostPkgs = pkgs;
        };
      }
      // imageBootChecks);

    # nix fmt
    formatter = forAllSystems (pkgs: pkgs.alejandra);

    devShells = forAllSystems (pkgs: {
      default = pkgs.mkShell {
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
    });

    nixosModules = {
      default = self.nixosModules.naisdevice;
      naisdevice = import ./nix/naisdevice.nix self;
      controlplane = import ./nix/controlplane.nix self;
    };
  };
}
