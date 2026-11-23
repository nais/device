# One controlplane role per machine. Shared by the GCE images and the e2e test.
# Each service reads its settings from /etc/default/<role>, like the Debian packages.
{
  config,
  lib,
  pkgs,
  ...
}: let
  cfg = config.services.naisdevice-controlplane;
  inherit (cfg) role;

  services = {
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

  fetchConfig = pkgs.writeShellApplication {
    name = "naisdevice-fetch-config";
    runtimeInputs = [pkgs.coreutils pkgs.curl pkgs.jq];
    text = ''
      metadata() {
        curl --fail --silent --show-error --retry 10 --retry-connrefused \
          --header "Metadata-Flavor: Google" "${cfg.configSecret.metadataURL}/$1"
      }

      secret=$(metadata instance/attributes/naisdevice-config-secret)
      token=$(metadata instance/service-accounts/default/token | jq -r .access_token)

      umask 077
      mkdir -p "$(dirname ${cfg.environmentFile})"
      curl --fail --silent --show-error --retry 10 --retry-connrefused \
        --header "Authorization: Bearer $token" \
        "${cfg.configSecret.secretManagerURL}/v1/$secret:access" \
        | jq -r .payload.data | base64 -d > ${cfg.environmentFile}.tmp
      mv ${cfg.environmentFile}.tmp ${cfg.environmentFile}
    '';
  };
in {
  options.services.naisdevice-controlplane = {
    role = lib.mkOption {
      type = lib.types.nullOr (lib.types.enum (lib.attrNames services));
      default = null;
      description = "Which controlplane service this machine runs.";
    };

    package = lib.mkOption {
      type = lib.types.package;
      description = "Package with the controlplane binaries.";
    };

    environmentFile = lib.mkOption {
      type = lib.types.str;
      default = "/etc/default/${role}";
      defaultText = lib.literalExpression ''"/etc/default/''${role}"'';
      description = "Environment file with the service's settings. Overrides the defaults set here.";
    };

    configSecret = {
      enable = lib.mkEnableOption ''
        fetching the environment file at boot from the Secret Manager secret version named in the
        instance metadata attribute `naisdevice-config-secret`
        (`projects/<project>/secrets/<secret>/versions/<version>`)
      '';

      metadataURL = lib.mkOption {
        type = lib.types.str;
        default = "http://metadata.google.internal/computeMetadata/v1";
        description = "Base URL of the GCE metadata server.";
      };

      secretManagerURL = lib.mkOption {
        type = lib.types.str;
        default = "https://secretmanager.googleapis.com";
        description = "Base URL of the Secret Manager API.";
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
      services.${role}
      (lib.mkIf cfg.configSecret.enable {
        # Fetched on every (re)start; systemd reads the file only after this has run.
        serviceConfig.ExecStartPre = lib.getExe fetchConfig;
      })
      {
        description = "naisdevice ${role}";
        wantedBy = ["multi-user.target"];
        after = ["network-online.target"];
        wants = ["network-online.target"];
        serviceConfig = {
          ExecStart = "${cfg.package}/bin/${role}";
          EnvironmentFile = "${lib.optionalString cfg.configSecret.enable "-"}${cfg.environmentFile}";
          Restart = "always";
          RestartSteps = 4;
          RestartMaxDelaySec = "30s";
        };
      }
    ];
  };
}
