# Nix

`flake.nix` lists every output; this directory holds what they're made of.

| File | What it is |
| --- | --- |
| `packages.nix` | Everything `nix build .#<name>` builds: Go binaries, GCE images, Mac tools |
| `naisdevice.nix` | NixOS module for devices (`services.naisdevice`) |
| `controlplane.nix` | NixOS module for controlplane VMs (`services.naisdevice-controlplane.role`) |
| `gce.nix` | GCE image layer on top of `controlplane.nix`; see `doc/gce-images.md` |
| `mac-builder.nix` | Linux builder and test runner for Apple silicon; see `doc/local/linux-builder.md` |
| `tests/` | Checks: one file per test, listed under `checks` in `flake.nix` |

## Commands

| Command | Use it |
| --- | --- |
| `mise run nix:check` | after any Nix change: evaluates all outputs for every system and checks formatting (seconds) |
| `mise run nix:fmt` | format Nix files |
| `mise run nix:e2e` | run the VM test (on a Mac, start `nix run .#linux-builder` first) |

CI (`.github/workflows/nix.yaml`) runs the same tasks.

## How to

- **Add a binary:** add its `cmd/...` path to a `goPackage` line in `packages.nix`.
- **Change how a service runs:** edit its module. The GCE images and the e2e test both use the
  modules, so the test covers the change.
- **Add a test:** copy the shape of `tests/e2e.nix` (header saying what it proves and which
  machines exist, named subtests, logs dumped on failure) and add one line under `checks` in
  `flake.nix`.
- **After changing `go.mod`:** the vendorHash in `packages.nix` must change too. Set the hash
  for your platform to `lib.fakeHash`, build, and copy the hash from the error. macOS and Linux
  each have their own hash; CI reports the Linux one if you can't build it.
