# End-to-end test: a device logs in, enrolls and reaches a resource through a gateway.
# Run it with `mise run nix:e2e`. The subtests at the bottom are what it proves.
#
#   idp           fake Entra ID, fake GCE metadata server and Secret Manager
#   controlplane  apiserver (same module as the GCE image), plus the enroller
#   gateway       gateway-agent (same module as the GCE image)
#   resource      a web page only reachable through the gateway
#   device        naisdevice helper and agent, logging in as alice
#
#   vlan 1: idp, controlplane, gateway, device
#   vlan 2: gateway, resource
#
# The test driver and QEMU run on hostPkgs: Linux with KVM, or macOS with Apple's hypervisor.
{
  self,
  hostPkgs,
}: let
  pkgs = hostPkgs.pkgsLinux; # for the VMs
  inherit (self.packages.${pkgs.stdenv.hostPlatform.system}) controlplane fakeidp;
  secrets = pkgs.callPackage ./e2e-secrets.nix {};

  apiserverTunnelIP = "10.255.240.1";
  prometheusTunnelIP = "10.255.240.2";
  accessGroup = "e2e-group";
  resourceBody = "hello from the e2e resource";

  # Each controlplane VM fetches its settings from a fake GCE metadata server and Secret Manager
  # on idp, like the GCE images do. A node's secret is these files joined, with its IP filled in.
  configSecrets = {
    controlplane = [
      (pkgs.writeText "apiserver.env" ''
        APISERVER_DEVICEAUTHENTICATIONPROVIDER=azure
        APISERVER_WIREGUARDENABLED=true
        APISERVER_WIREGUARDIP=${apiserverTunnelIP}/21
        APISERVER_WIREGUARDIPV6=fd00:e2e::1/64
        APISERVER_WIREGUARDPRIVATEKEYPATH=${secrets}/apiserver.key
        APISERVER_ENDPOINT=@controlplane@:51820
        APISERVER_GRPCBINDADDRESS=${apiserverTunnelIP}:8099
        APISERVER_PROMETHEUSTUNNELIP=${prometheusTunnelIP}
        APISERVER_AUTOENROLLENABLED=true
        APISERVER_AUTOENROLLMENTSURL=http://127.0.0.1:8081/enrollments
        APISERVER_GATEWAYCONFIGURER=file
        APISERVER_GATEWAYCONFIGFILE=/etc/naisdevice/gateways.json
        APISERVER_CONTROLPLANEAUTHENTICATIONENABLED=true
        OTEL_SDK_DISABLED=true
      '')
      "${secrets}/apiserver.env"
    ];
    gateway = [
      (pkgs.writeText "gateway-agent.env" ''
        GATEWAY_AGENT_ENABLEROUTING=true
        GATEWAY_AGENT_APISERVERENDPOINT=@controlplane@:51820
        GATEWAY_AGENT_APISERVERPRIVATEIP=${apiserverTunnelIP}
        GATEWAY_AGENT_APISERVERURL=${apiserverTunnelIP}:8099
        GATEWAY_AGENT_PROMETHEUSTUNNELIP=${prometheusTunnelIP}
      '')
      "${secrets}/gateway-agent.env"
    ];
  };

  fakeMetadata = pkgs.writers.writePython3 "fake-gce-metadata" {} (builtins.readFile ./fake-gce-metadata.py);

  controlplaneRole = name: role: {
    imports = [self.nixosModules.controlplane];
    services.naisdevice-controlplane = {
      inherit role;
      configSecret = {
        enable = true;
        metadataURL = "http://idp:8080/${name}/computeMetadata/v1";
        secretManagerURL = "http://idp:8080/secretmanager";
      };
    };
  };

  trustFakeIdP = {nodes, ...}: {
    networking.hosts.${nodes.idp.networking.primaryIPAddress} = ["login.microsoftonline.com"];
    security.pki.certificateFiles = ["${secrets}/ca.pem"];
  };
in
  hostPkgs.testers.runNixOSTest {
    name = "naisdevice-e2e";

    nodes = {
      idp = {nodes, ...}: {
        networking.firewall.allowedTCPPorts = [443 8080];
        systemd.services.fakeidp = {
          wantedBy = ["multi-user.target"];
          serviceConfig.ExecStart = "${fakeidp}/bin/fakeidp -cert ${secrets}/idp.pem -key ${secrets}/idp-key.pem -email alice@example.com -groups ${accessGroup}";
        };
        systemd.services.fake-gce-metadata = {
          wantedBy = ["multi-user.target"];
          serviceConfig.ExecStart = "${fakeMetadata} ${nodes.controlplane.networking.primaryIPAddress} ${pkgs.lib.escapeShellArg (builtins.toJSON configSecrets)}";
        };
      };

      controlplane = {
        imports = [trustFakeIdP (controlplaneRole "controlplane" "apiserver")];
        environment.systemPackages = [controlplane pkgs.wireguard-tools];
        networking.firewall.allowedTCPPorts = [8090];

        environment.etc."naisdevice/gateways.json".text = builtins.toJSON {
          gateway = {
            routes = [{cidr = "192.168.2.0/24";}];
            access_group_ids = [accessGroup];
          };
        };

        # Runs on Cloud Run in production.
        systemd.services.enroller = {
          wantedBy = ["multi-user.target"];
          environment = {
            PORT = "8090";
            ENROLLER_AZUREENABLED = "true";
            ENROLLER_LOCALLISTENADDR = "127.0.0.1:8081";
          };
          serviceConfig = {
            ExecStart = "${controlplane}/bin/enroller";
            Restart = "always";
            RestartSec = 1;
          };
        };
      };

      gateway = {
        nodes,
        lib,
        ...
      }: {
        imports = [(controlplaneRole "gateway" "gateway-agent")];
        virtualisation.vlans = [1 2];
        # QEMU's user-mode network adds a second default route via DHCP; a real gateway has one.
        networking.useDHCP = lib.mkForce false;
        environment.systemPackages = [pkgs.wireguard-tools];
        networking.defaultGateway = {
          address = nodes.resource.networking.primaryIPAddress;
          interface = "eth2";
        };

        # Production gateways enroll themselves through GCE metadata; here the test enrolls it.
        systemd.services.gateway-agent = {
          wantedBy = lib.mkForce [];
          serviceConfig.EnvironmentFile = lib.mkForce ["-/etc/default/gateway-agent" "/etc/gateway-agent/enrollment.env"];
        };
      };

      resource = {
        virtualisation.vlans = [2];
        networking.firewall.allowedTCPPorts = [80];
        systemd.services.resource = {
          wantedBy = ["multi-user.target"];
          serviceConfig.ExecStart = "${pkgs.python3}/bin/python3 -m http.server 80 --directory ${pkgs.writeTextDir "index.html" resourceBody}";
        };
      };

      device = {nodes, ...}: {
        imports = [trustFakeIdP self.nixosModules.naisdevice];
        services.naisdevice.enable = true;
        environment.systemPackages = [pkgs.curl pkgs.jq pkgs.wireguard-tools];
        systemd.services.naisdevice-helper.environment.OTEL_SDK_DISABLED = "true";
        # The helper reads the serial from SMBIOS, which only firmware provides on aarch64.
        virtualisation.useEFIBoot = true;
        virtualisation.qemu.options = ["-smbios type=1,serial=e2e-device"];
        users.users.alice.isNormalUser = true;

        systemd.services.naisdevice-agent = {
          after = ["naisdevice-helper.service"];
          # The agent opens the login page with xdg-open. Fetching it is all the fake identity provider needs.
          path = [
            (pkgs.writeShellScriptBin "xdg-open" ''${pkgs.curl}/bin/curl --silent --location --output /dev/null "$1" || true'')
          ];
          environment.OTEL_SDK_DISABLED = "true";
          serviceConfig = {
            User = "alice";
            ExecStartPre = "${pkgs.writeShellScript "agent-autoconnect" ''
              mkdir -p ~/.config/naisdevice
              echo '{"AutoConnect": true}' > ~/.config/naisdevice/agent-config.json
            ''}";
            ExecStart = "${nodes.device.services.naisdevice.package}/bin/naisdevice-agent --log-level debug --custom-enroll-url http://${nodes.controlplane.networking.primaryIPAddress}:8090/enroll";
          };
        };
      };
    };

    testScript = {nodes, ...}: let
      resourceIP = nodes.resource.networking.primaryIPAddress;
      gatewayIP = nodes.gateway.networking.primaryIPAddress;
    in ''
      def dump_logs():
          device.execute("cat /home/alice/.config/naisdevice/logs/* >&2")
          for machine in [device, gateway]:
              machine.execute("ip addr >&2; ip route >&2; wg show >&2")
          gateway.execute("iptables -S >&2; iptables -t nat -S >&2; sysctl net.ipv4.ip_forward >&2")
          for machine, unit in [(controlplane, "apiserver"), (controlplane, "enroller"), (gateway, "gateway-agent"), (idp, "fakeidp"), (idp, "fake-gce-metadata")]:
              machine.execute(f"journalctl --no-pager -u {unit} >&2")

      start_all()
      for machine in [idp, controlplane, resource, gateway, device]:
          machine.wait_for_unit("multi-user.target")

      idp.wait_for_open_port(443)
      controlplane.wait_for_open_port(8099, "${apiserverTunnelIP}")
      controlplane.wait_for_open_port(8090)
      resource.wait_for_open_port(80)

      try:
          with subtest("gateway enrolls and connects"):
              enrollment = controlplane.succeed(
                  "controlplane-cli --apiserver ${apiserverTunnelIP}:8099 --admin-password admin-password"
                  " gateway enroll --name gateway --endpoint ${gatewayIP}:51820"
              )
              gateway.succeed(f"install -D -m 600 /dev/stdin /etc/gateway-agent/enrollment.env <<'EOF'\n{enrollment}EOF")
              gateway.systemctl("start gateway-agent.service")
              gateway.wait_until_succeeds("ping -c 1 -W 1 ${apiserverTunnelIP}", timeout=60)

          with subtest("device cannot reach the resource before connecting"):
              device.wait_for_unit("naisdevice-helper.service")
              device.fail("curl --fail --max-time 3 http://${resourceIP}/")

          with subtest("device logs in and connects without a browser"):
              device.systemctl("start naisdevice-agent.service")
              device.wait_until_succeeds(
                  "jq -e '.connectionState == \"Connected\"' /home/alice/.config/naisdevice/agent-status.json",
                  timeout=180,
              )

          with subtest("device reaches the resource through the gateway"):
              device.wait_until_succeeds(
                  "curl --fail --max-time 3 http://${resourceIP}/ | grep -q '${resourceBody}'",
                  timeout=120,
              )
      except Exception:
          dump_logs()
          raise
    '';
  }
