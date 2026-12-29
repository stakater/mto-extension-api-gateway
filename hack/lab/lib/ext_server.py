#!/usr/bin/env python3
"""A backend outside the mesh, for the external backend checks (ADR-0014). Runs in the lab's team-a-outside namespace, outside the mesh
(mounted from a ConfigMap). Standard library only.

  ext_server.py <cert dir>

Serves plain HTTP on 8080, HTTPS on 8443 (no client certificate) and HTTPS on 9443 (a client certificate signed by
the lab's client CA is required). Every answer is JSON: the port, the method, the path (url), the request headers, and
the client certificate's subject on 9443.
"""
import http.server, json, os, ssl, sys, threading


class Echo(http.server.BaseHTTPRequestHandler):
    def do_GET(self):
        client = None
        try:
            cert = self.connection.getpeercert()
            if cert:
                client = dict(x[0] for x in cert.get("subject", ()))
        except AttributeError:  # plain HTTP
            pass
        body = json.dumps({"port": self.server.server_address[1], "method": self.command, "url": self.path,
                           "headers": {k.lower(): v for k, v in self.headers.items()}, "client": client}).encode()
        self.send_response(200)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def log_message(self, *args):
        pass


def serve(port, ctx=None):
    srv = http.server.ThreadingHTTPServer(("", port), Echo)
    if ctx:
        srv.socket = ctx.wrap_socket(srv.socket, server_side=True)
    threading.Thread(target=srv.serve_forever, daemon=True).start()


def main():
    d = sys.argv[1]
    simple = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
    simple.load_cert_chain(os.path.join(d, "tls.crt"), os.path.join(d, "tls.key"))
    mutual = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
    mutual.load_cert_chain(os.path.join(d, "tls.crt"), os.path.join(d, "tls.key"))
    mutual.load_verify_locations(os.path.join(d, "client-ca.crt"))
    mutual.verify_mode = ssl.CERT_REQUIRED
    serve(8080)
    serve(8443, simple)
    serve(9443, mutual)
    threading.Event().wait()


if __name__ == "__main__":
    main()
