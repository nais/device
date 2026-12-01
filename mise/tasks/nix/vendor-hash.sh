#!/usr/bin/env bash
#MISE description="Update nix/vendor-hash.txt after go.mod or go.sum changes"
set -o errexit -o nounset -o pipefail

file=nix/vendor-hash.txt
if nix build --no-link .#naisdevice.goModules 2>/dev/null; then
	echo "$file is up to date"
	exit 0
fi

echo "sha256-AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA=" >"$file"
hash=$( (nix build --no-link .#naisdevice.goModules 2>&1 || true) | sed -n 's/.*got: *\(sha256-[^ ]*\).*/\1/p' | head -1 || true)
if [ -z "$hash" ]; then
	git checkout -- "$file"
	echo "could not compute the hash; run: nix build .#naisdevice.goModules" >&2
	exit 1
fi
echo "$hash" >"$file"
echo "updated $file: $hash"
