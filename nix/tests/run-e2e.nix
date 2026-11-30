# `nix run .#e2e`: runs checks.<system>.e2e and shows each VM's state instead of the logs.
# `nix run .#e2e -- --debug` shows the raw build and test logs instead.
{
  pkgs,
  setup ? "", # shell code that may set the nixFlags array
}: let
  progress = pkgs.writers.writePython3 "e2e-progress" {flakeIgnore = ["E501"];} (builtins.readFile ./e2e-progress.py);
in
  pkgs.writeShellApplication {
    name = "e2e";
    runtimeInputs = [pkgs.coreutils];
    text = ''
      nixFlags=()
      ${setup}
      build=(nix build --no-link ".#checks.${pkgs.stdenv.hostPlatform.system}.e2e" "''${nixFlags[@]}")

      if [ "''${1-}" = --debug ]; then
        shift
        exec "''${build[@]}" --print-build-logs "$@"
      fi

      logDir="''${XDG_STATE_HOME:-$HOME/.local/state}/naisdevice"
      mkdir -p "$logDir"
      exec ${progress} "$logDir/e2e.log" "''${build[@]}" --log-format internal-json --print-build-logs "$@"
    '';
  }
