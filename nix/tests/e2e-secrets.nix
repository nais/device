# Test-only keys and certificates for the VM tests. Never use these outside tests.
{
  openssl,
  runCommand,
  wireguard-tools,
}:
runCommand "naisdevice-e2e-secrets" {nativeBuildInputs = [openssl wireguard-tools];} ''
  mkdir -p $out

  # A CA, and a certificate letting the fake identity provider pose as Entra ID.
  openssl req -x509 -newkey rsa:2048 -nodes -days 3650 -subj "/CN=naisdevice e2e CA" \
    -keyout ca-key.pem -out $out/ca.pem
  openssl req -newkey rsa:2048 -nodes -subj "/CN=login.microsoftonline.com" \
    -keyout $out/idp-key.pem -out idp.csr
  printf 'subjectAltName=DNS:login.microsoftonline.com\n' > idp.ext
  openssl x509 -req -in idp.csr -CA $out/ca.pem -CAkey ca-key.pem -CAcreateserial \
    -days 3650 -extfile idp.ext -out $out/idp.pem

  wg genkey | tee $out/apiserver.key | wg pubkey > apiserver.pub
  wg genkey | wg pubkey > prometheus.pub

  cat > $out/apiserver.env <<EOF
  APISERVER_ADMINCREDENTIALENTRIES=admin:admin-password
  APISERVER_PROMETHEUSCREDENTIALENTRIES=prometheus:prometheus-password
  APISERVER_PROMETHEUSPUBLICKEY=$(cat prometheus.pub)
  EOF
  cat > $out/gateway-agent.env <<EOF
  GATEWAY_AGENT_APISERVERPUBLICKEY=$(cat apiserver.pub)
  GATEWAY_AGENT_PROMETHEUSPUBLICKEY=$(cat prometheus.pub)
  EOF
''
