# Local Linux builder (Apple silicon)

On macOS, the NixOS VM test (`checks.aarch64-darwin.e2e`) runs its VMs on the Mac itself, with
QEMU on Apple's hypervisor. The Linux guests it boots are built by an `aarch64-linux` builder.
This flake provides one, plus a runner that passes all builder settings on the command line,
so nothing under `/etc` needs changing.

Needs Apple silicon and your user in `trusted-users` (Determinate Nix sets this up by default).

## Running the tests

In one terminal, start the builder and leave it running:

```sh
nix run .#linux-builder
```

It runs on Apple's Virtualization.framework, listens on `localhost:31022`, and keeps its disk
and SSH key in `~/.local/share/naisdevice/linux-builder`. Stop it by ending the process
(Ctrl-C); its disk is kept.

In another terminal, from this repository:

```sh
mise run nix:e2e
```

This runs `nix run .#e2e`, which shows the build and each VM's state and keeps the logs in
`~/.local/state/naisdevice/e2e.log`. Add `-- --debug` for the raw logs. Other arguments are
passed on to `nix build`, e.g. `mise run nix:e2e -- --keep-failed`.

A passing result is cached, so a second run without changes says so and finishes at once.

`nix run .#e2e` turns off Determinate Nix's built-in Linux builder for the run
(`external-builders = []`). That builder can't run these tests: its builds see macOS's
case-renamed store paths, and NixOS VM images fail on a missing `ncurses`
`share/terminfo/l/linux`.

## First start

Building the builder itself needs an `aarch64-linux` builder. With Determinate Nix, its
built-in builder handles that. Otherwise, bootstrap once with the cached default builder
from nixpkgs, configured as described in the nixpkgs manual (`darwin.linux-builder`), then
run `nix build .#linux-builder`.
