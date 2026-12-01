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
| `mise run nix:vendor-hash` | after changing `go.mod` or `go.sum` (CI does it on pull requests too) |
| `mise run nix:e2e` | run the VM test (on a Mac, start `nix run .#linux-builder` first); shows each VM's state, logs go to `~/.local/state/naisdevice/e2e.log`; `-- --debug` shows the raw logs |

CI (`.github/workflows/nix.yaml`) runs the same tasks.

## The e2e test

`tests/e2e.nix` boots five VMs and checks that a device can log in, connect and reach a
protected resource, using the same NixOS modules as the GCE images.

```
    vlan 1                                                         vlan 2
    ══╤═════════════════╤═════════════════╤═════════════════╤══    ══╤════════╤══
      │                 │                 │                 │        │        │
  ┌───┴───────────┐ ┌───┴───────────┐ ┌───┴───────────┐ ┌───┴────────┴──┐ ┌───┴───────────┐
  │ idp           │ │ controlplane  │ │ device        │ │ gateway       │ │ resource      │
  │ fakeidp       │ │ apiserver     │ │ helper        │ │ gateway-agent │ │ web page      │
  │ fake GCE      │ │ enroller      │ │ agent         │ │               │ │               │
  └───────────────┘ └───────────────┘ └───────────────┘ └───────────────┘ └───────────────┘

  WireGuard tunnels once everything is connected:
    gateway ══▶ apiserver                gateway gets its peers and routes
    device  ══▶ apiserver                device gets its gateways
    device  ══▶ gateway ──▶ resource     the traffic being protected
```

What each step proves, in order:

| Step | What happens | Subtest |
| --- | --- | --- |
| 1 | apiserver and gateway-agent fetch their settings from the fake Secret Manager, like on GCE | (boot) |
| 2 | `controlplane-cli` enrolls the gateway; gateway-agent connects to the apiserver over WireGuard | gateway enrolls and connects |
| 3 | Before the agent connects, the device can't reach the resource | device cannot reach the resource before connecting |
| 4 | The agent logs in at the fake Entra ID (no browser), enrolls through the enroller, and the helper connects to the apiserver | device logs in and connects without a browser |
| 5 | The device reaches the resource through the gateway | device reaches the resource through the gateway |

What's real and what's a stand-in:

| Machine | Same as production | Stand-in for the test |
| --- | --- | --- |
| idp | | `fakeidp` for Entra ID; `fake-gce-metadata.py` for GCE metadata and Secret Manager |
| controlplane | apiserver from `controlplane.nix` | enroller runs here instead of Cloud Run; gateways come from a file |
| gateway | gateway-agent from `controlplane.nix` | enrolled by the test instead of through GCE metadata |
| device | helper from `naisdevice.nix`, the real agent | `xdg-open` fetches the login page instead of opening a browser; the serial number comes from QEMU |
| resource | | any internal service |

Not covered here: prometheus-agent, gateway auto-enrollment, device health checks, JITA, and
real Entra ID or Google logins. Whether the GCE images boot is checked separately
(`tests/image-boot.nix`).

## How to

- **Add a binary:** add its `cmd/...` path to a `goPackage` line in `packages.nix`.
- **Change how a service runs:** edit its module. The GCE images and the e2e test both use the
  modules, so the test covers the change.
- **Add a test:** copy the shape of `tests/e2e.nix` (header saying what it proves and which
  machines exist, named subtests, logs dumped on failure) and add one line under `checks` in
  `flake.nix`.
- **Version in Nix builds:** binaries report `nix-<hash>`, a hash of the Go source, not the
  commit, so unchanged code isn't rebuilt. Only `go.mod`, `go.sum`, `assets/`, `cmd/`,
  `internal/`, `pkg/` and `test/` are part of that source (`src` in `packages.nix`).
- **After changing `go.mod` or `go.sum`:** run `mise run nix:vendor-hash`, which updates
  `vendor-hash.txt`. If you forget, `.github/workflows/vendor-hash.yaml` commits it to your pull
  request.
