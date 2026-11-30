# Fake GCE metadata server and Secret Manager for the e2e test.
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
