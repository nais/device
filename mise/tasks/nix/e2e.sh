#!/usr/bin/env bash
#MISE description="Run the NixOS VM end-to-end test (on macOS, start `nix run .#linux-builder` first)"
set -o errexit -o nounset -o pipefail

if [ "$(uname)" = Darwin ]; then
	exec nix run .#e2e -- "$@"
fi
exec nix build --print-build-logs ".#checks.$(nix eval --raw --impure --expr builtins.currentSystem).e2e" "$@"
