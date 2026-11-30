# GCE image layer on top of controlplane.nix. Settings come from Secret Manager (see configSecret),
# and the apiserver keeps its database and WireGuard key on a persistent disk attached with
# device name `apiserver-state`, so a VM can be recreated from a newer image without losing them.
{
  config,
  lib,
  modulesPath,
  ...
}: {
  imports = [(modulesPath + "/virtualisation/google-compute-image.nix")];

  system.stateVersion = "26.11";
  image.baseName = "naisdevice-${config.services.naisdevice-controlplane.role}-${config.system.nixos.label}";

  services.naisdevice-controlplane.configSecret.enable = true;

  fileSystems."/var/lib/apiserver" = lib.mkIf (config.services.naisdevice-controlplane.role == "apiserver") {
    device = "/dev/disk/by-id/google-apiserver-state";
    fsType = "ext4";
    autoFormat = true;
  };

  # VMs are replaced by newer images, never rebuilt in place.
  nix.enable = false;
}
