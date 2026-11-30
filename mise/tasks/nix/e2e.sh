#!/usr/bin/env bash
#MISE description="Run the NixOS VM end-to-end test; --debug shows raw logs (on macOS, start `nix run .#linux-builder` first)"
exec nix run .#e2e -- "$@"
