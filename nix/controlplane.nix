# NixOS module for controlplane VMs: runs one role, e.g.
#   services.naisdevice-controlplane.role = "gateway-agent";
# The service reads its settings from /etc/default/<role>, like the Debian packages. With
# configSecret.enable (GCE images), that file is fetched from Secret Manager before each start.
self: {
  config,
  lib,
  pkgs,
  ...
}: let
  cfg = config.services.naisdevice-controlplane;
  inherit (cfg) role;
  envFile = "/etc/default/${role}";

  perRole = {
    apiserver = {
      environment = {
        APISERVER_DBPATH = "/var/lib/apiserver/apiserver.db";
        APISERVER_WIREGUARDPRIVATEKEYPATH = "/var/lib/apiserver/private.key";
      };
      serviceConfig.StateDirectory = "apiserver";
    };
    gateway-agent = {
      path = [pkgs.iptables];
      environment.GATEWAY_AGENT_CONFIGDIR = "/var/lib/gateway-agent";
      serviceConfig.StateDirectory = "gateway-agent";
    };
    prometheus-agent = {};
  };

  # Secret Manager secret named by the metadata attribute `naisdevice-config-secret`,
  # e.g. projects/<project>/secrets/<secret>/versions/latest.
  fetchConfig = pkgs.writeShellApplication {
    name = "naisdevice-fetch-config";
    runtimeInputs = [pkgs.coreutils pkgs.curl pkgs.jq];
    text = ''
      get() { curl --fail --silent --show-error --retry 10 --retry-connrefused "$@"; }
      metadata() { get --header "Metadata-Flavor: Google" "${cfg.configSecret.metadataURL}/$1"; }

      secret=$(metadata instance/attributes/naisdevice-config-secret)
      token=$(metadata instance/service-accounts/default/token | jq -r .access_token)

      umask 077
      mkdir -p /etc/default
      get --header "Authorization: Bearer $token" "${cfg.configSecret.secretManagerURL}/v1/$secret:access" \
        | jq -r .payload.data | base64 -d > ${envFile}.tmp
      mv ${envFile}.tmp ${envFile}
    '';
  };
in {
  options.services.naisdevice-controlplane = {
    role = lib.mkOption {
      type = lib.types.nullOr (lib.types.enum (lib.attrNames perRole));
      default = null;
      description = "Which controlplane service this machine runs.";
    };
    package = lib.mkOption {
      type = lib.types.package;
      default = self.packages.${pkgs.stdenv.hostPlatform.system}.controlplane;
      defaultText = lib.literalExpression "naisdevice.packages.\${system}.controlplane";
      description = "Package with the controlplane binaries.";
    };
    configSecret = {
      enable = lib.mkEnableOption "fetching /etc/default/<role> from Secret Manager before each start";
      metadataURL = lib.mkOption {
        type = lib.types.str;
        default = "http://metadata.google.internal/computeMetadata/v1";
      };
      secretManagerURL = lib.mkOption {
        type = lib.types.str;
        default = "https://secretmanager.googleapis.com";
      };
    };
  };

  config = lib.mkIf (role != null) {
    networking.firewall = {
      allowedUDPPorts = [51820];
      trustedInterfaces = ["wg0"];
    };
    boot.kernel.sysctl = lib.mkIf (role == "gateway-agent") {"net.ipv4.ip_forward" = 1;};

    systemd.services.${role} = lib.mkMerge [
      perRole.${role}
      {
        description = "naisdevice ${role}";
        wantedBy = ["multi-user.target"];
        after = ["network-online.target"];
        wants = ["network-online.target"];
        serviceConfig = {
          ExecStart = "${cfg.package}/bin/${role}";
          Restart = "always";
          RestartSteps = 4;
          RestartMaxDelaySec = "30s";
        };
      }
      (lib.mkIf (!cfg.configSecret.enable) {serviceConfig.EnvironmentFile = envFile;})
      (lib.mkIf cfg.configSecret.enable {
        # systemd reads the file after ExecStartPre has run, so each restart picks up changes.
        serviceConfig.ExecStartPre = lib.getExe fetchConfig;
        serviceConfig.EnvironmentFile = "-${envFile}";
      })
    ];
  };
}
