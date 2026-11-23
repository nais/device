# Controlplane GCE images

Each controlplane role has its own NixOS image: `apiserver`, `gateway-agent` and
`prometheus-agent`. Releases ship as new images; deploying means recreating the VM from the
newest image in its family. Nothing is updated in place.

- Module: `packaging/nix/controlplane/module.nix` (shared with the e2e test)
- GCE layer: `packaging/nix/controlplane/gce.nix`
- Build: `nix build .#gce-image-<role>` (x86_64 Linux with KVM)
- Boot check: `nix build .#checks.x86_64-linux.gce-image-<role>-boot`
- CI: `.github/workflows/gce-images.yaml` builds, boot-checks and uploads all three on `main`,
  as images named `naisdevice-<role>-<date>-<sha>` in family `naisdevice-<role>`.

## What a VM needs

| What | Value |
| --- | --- |
| Image | latest in family `naisdevice-<role>` |
| Metadata `naisdevice-config-secret` | `projects/<project>/secrets/<secret>/versions/latest` |
| Service account | `roles/secretmanager.secretAccessor` on that secret |
| Firewall | GCE firewall rules; the image's host firewall is off |
| apiserver only | a persistent disk attached with device name `apiserver-state` |

The secret holds the service's environment file, the same `KEY=value` lines as
`/etc/default/<role>` on the Debian VMs. The service fetches it on every start, so a changed
secret takes effect on the next restart.

The apiserver keeps its database and WireGuard private key on the `apiserver-state` disk,
mounted at `/var/lib/apiserver`; an empty disk is formatted on first boot. Defaults point
there (`APISERVER_DBPATH`, `APISERVER_WIREGUARDPRIVATEKEYPATH`); don't override them in the
secret.

Gateways with `GATEWAY_AGENT_AUTOENROLL=true` keep no state: a recreated gateway generates a
new WireGuard key and enrolls again under the same name, replacing its old key.

## Moving an existing apiserver

1. Create the `apiserver-state` disk, attach it to a temporary VM, format it as ext4, and copy
   the old VM's database and `/etc/apiserver/private.key` onto it as `apiserver.db` and
   `private.key`.
2. Remove `APISERVER_DBPATH` and `APISERVER_WIREGUARDPRIVATEKEYPATH` from the settings before
   storing them in the secret.
3. Create the new VM with the disk and metadata above, keeping the old VM's internal and
   external IP addresses.
