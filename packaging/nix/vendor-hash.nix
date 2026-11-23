# `go mod vendor` output differs between macOS and Linux for this module, so each needs its own hash.
{stdenv}:
if stdenv.hostPlatform.isDarwin
then "sha256-Ztwu8aR4HhkukPqKJuuqjN2rK1M4iYtDp6ZMMhZN8tw="
else "sha256-Kq+nJF8bkYmam+WlLpxRyZuzgJv6vPug1j/RKycQ8s4="
