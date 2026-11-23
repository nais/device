# End-to-end test: a device logs in, enrolls and reaches a resource through a gateway.
#
#   vlan 1: idp, controlplane, gateway, device
#   vlan 2: gateway, resource (only reachable from the device through the gateway)
#
# hostPkgs runs the test driver and QEMU: Linux with KVM, or macOS with Apple's hypervisor.
# pkgs is for the aarch64/x86_64 Linux guests.
{
  hostPkgs,
  pkgs,
  controlplane,
  fakeidp,
  naisdeviceModule,
  controlplaneModule,
}: let
  secrets = pkgs.callPackage ./e2e-secrets.nix {};

  apiserverTunnelIP = "10.255.240.1";
  accessGroup = "e2e-group";
  resourceBody = "hello from the e2e resource";

  # Stand-in for the GCE metadata server and Secret Manager, so the controlplane VMs fetch their
  # settings the same way the GCE images do. Each node gets its own URL prefix.
  configSecrets = {
    controlplane = pkgs.writeText "apiserver.env" ''
      APISERVER_DEVICEAUTHENTICATIONPROVIDER=azure
      APISERVER_WIREGUARDENABLED=true
      APISERVER_WIREGUARDIP=${apiserverTunnelIP}/21
      APISERVER_WIREGUARDIPV6=fd00:e2e::1/64
      APISERVER_WIREGUARDPRIVATEKEYPATH=${secrets}/apiserver.key
      APISERVER_ENDPOINT=@controlplane@:51820
      APISERVER_GRPCBINDADDRESS=${apiserverTunnelIP}:8099
      APISERVER_PROMETHEUSTUNNELIP=10.255.240.2
      APISERVER_AUTOENROLLENABLED=true
      APISERVER_AUTOENROLLMENTSURL=http://127.0.0.1:8081/enrollments
      APISERVER_GATEWAYCONFIGURER=file
      APISERVER_GATEWAYCONFIGFILE=/etc/naisdevice/gateways.json
      APISERVER_CONTROLPLANEAUTHENTICATIONENABLED=true
      OTEL_SDK_DISABLED=true
    '';
    gateway = pkgs.writeText "gateway-agent.env" ''
      GATEWAY_AGENT_ENABLEROUTING=true
      GATEWAY_AGENT_APISERVERENDPOINT=@controlplane@:51820
      GATEWAY_AGENT_APISERVERPRIVATEIP=${apiserverTunnelIP}
      GATEWAY_AGENT_APISERVERURL=${apiserverTunnelIP}:8099
      GATEWAY_AGENT_PROMETHEUSTUNNELIP=10.255.240.2
    '';
  };
  secretFiles = {
    controlplane = "${secrets}/apiserver.env";
    gateway = "${secrets}/gateway-agent.env";
  };

  fakeMetadata = pkgs.writers.writePython3 "fake-gce-metadata" {} ''
    import base64
    import json
    import sys
    from http.server import BaseHTTPRequestHandler, HTTPServer

    controlplane_ip = sys.argv[1]
    secrets = json.loads(sys.argv[2])


    def secret(node):
        files = secrets[node]
        text = "".join(open(f).read() for f in files)
        return text.replace("@controlplane@", controlplane_ip)


    class Handler(BaseHTTPRequestHandler):
        def reply(self, body):
            self.send_response(200)
            self.end_headers()
            self.wfile.write(body.encode())

        def do_GET(self):
            parts = self.path.strip("/").split("/", 1)
            if parts[0] == "secretmanager":
                node = parts[1].removeprefix("v1/").removesuffix(":access")
                auth = self.headers.get("Authorization")
                if node not in secrets or auth != "Bearer fake-token":
                    return self.send_error(403)
                data = base64.b64encode(secret(node).encode()).decode()
                return self.reply(json.dumps({"payload": {"data": data}}))
            if self.headers.get("Metadata-Flavor") != "Google":
                return self.send_error(403)
            node, path = parts[0], parts[1].removeprefix("computeMetadata/v1/")
            if path == "instance/attributes/naisdevice-config-secret":
                return self.reply(node)
            if path == "instance/service-accounts/default/token":
                return self.reply(json.dumps({"access_token": "fake-token"}))
            self.send_error(404)


    HTTPServer(("", 8080), Handler).serve_forever()
  '';

  fetchesConfigFromFakeGCE = name: {
    services.naisdevice-controlplane = {
      package = controlplane;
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
          serviceConfig.ExecStart = "${fakeMetadata} ${nodes.controlplane.networking.primaryIPAddress} ${
            pkgs.lib.escapeShellArg (builtins.toJSON (pkgs.lib.mapAttrs (node: file: [file secretFiles.${node}]) configSecrets))
          }";
        };
      };

      controlplane = {
        imports = [trustFakeIdP controlplaneModule (fetchesConfigFromFakeGCE "controlplane")];
        services.naisdevice-controlplane.role = "apiserver";
        environment.systemPackages = [controlplane pkgs.wireguard-tools];
        networking.firewall.allowedTCPPorts = [8090];

        environment.etc."naisdevice/gateways.json".text = builtins.toJSON {
          gateway = {
            routes = [{cidr = "192.168.2.0/24";}];
            access_group_ids = [accessGroup];
          };
        };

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
        imports = [controlplaneModule (fetchesConfigFromFakeGCE "gateway")];
        services.naisdevice-controlplane.role = "gateway-agent";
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
        imports = [trustFakeIdP naisdeviceModule];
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
          for machine, unit in [(controlplane, "apiserver"), (controlplane, "enroller"), (gateway, "gateway-agent"), (idp, "fakeidp")]:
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
