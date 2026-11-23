# A local aarch64-linux builder for the Linux side of the NixOS VM tests on Apple silicon, and a
# runner that uses it. The test VMs themselves run on the Mac.
# Everything is passed on the command line, so nothing under /etc needs changing.
# Usage: doc/local/linux-builder.md
{
  lib,
  pkgs,
  writeShellApplication,
  openssh,
  coreutils,
}: let
  stateDir = ''"$HOME/.local/share/naisdevice/linux-builder"'';
  hostPort = 31022;

  # Same construction as nixpkgs' darwin.linux-builder-vz.
  builder = import "${pkgs.path}/nixos" {
    configuration = {
      imports = ["${pkgs.path}/nixos/modules/profiles/nix-builder-vz-vm.nix"];
      nixpkgs.hostPlatform = "aarch64-linux";
      # Determinate Nix on the Mac forwards its ssl-cert-file setting to the builder.
      environment.etc."nix/macos-keychain.crt".source = "/etc/ssl/certs/ca-certificates.crt";
      virtualisation = {
        host = {inherit pkgs;};
        cores = 8;
        darwin-builder = {
          memorySize = 8 * 1024;
          diskSize = 60 * 1024;
          inherit hostPort;
        };
        vz.rosetta.enable = false;
      };
    };
    system = null;
  };

  # The host key is fixed and public in nixpkgs; the builder only listens on localhost.
  hostKey = "${pkgs.path}/nixos/modules/profiles/keys/ssh_host_ed25519_key.pub";
in {
  linux-builder = writeShellApplication {
    name = "linux-builder";
    runtimeInputs = [openssh];
    text = ''
      dir=${stateDir}
      mkdir -p "$dir/keys"
      cd "$dir"
      if [ ! -e keys/builder_ed25519 ]; then
        ssh-keygen -q -t ed25519 -N "" -C builder@localhost -f keys/builder_ed25519
      fi

      # Only the public key goes to the VM (and the store).
      mkdir -p authorized-keys
      cp keys/builder_ed25519.pub authorized-keys/
      KEYS="$(nix-store --add authorized-keys)"
      export KEYS
      exec ${lib.getExe builder.config.system.build.vm}
    '';
  };

  e2e = writeShellApplication {
    name = "e2e";
    runtimeInputs = [coreutils];
    text = ''
      key=${stateDir}/keys/builder_ed25519
      if [ ! -e "$key" ]; then
        echo "no builder key at $key; start the builder first: nix run .#linux-builder" >&2
        exit 1
      fi

      nix build --print-build-logs .#checks.aarch64-darwin.e2e \
        --option external-builders '[]' \
        --option builders-use-substitutes true \
        --option builders "ssh-ng://builder@localhost:${toString hostPort} aarch64-linux $key 8 - benchmark,big-parallel - $(base64 -w0 ${hostKey})" \
        "$@"
      echo "e2e passed (no test output means the result was cached)"
    '';
  };
}
