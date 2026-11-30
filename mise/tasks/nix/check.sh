#!/usr/bin/env bash
#MISE description="Evaluate all Nix outputs for every system, and check Nix formatting"
set -o errexit -o nounset -o pipefail

nix flake check --no-build --all-systems
nix build --no-link ".#checks.$(nix eval --raw --impure --expr builtins.currentSystem).formatting"
