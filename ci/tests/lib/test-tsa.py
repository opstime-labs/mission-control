"""A small RFC 3161 timestamp server for tests (MCO-97). Throwaway keys; never use it for a real image.

    test-tsa.py init <dir>          root and timestamp certificate; <dir>/root.crt is the trust anchor
    test-tsa.py stamp <dir> <file> <out>   timestamp a file, without a server
    test-tsa.py serve <dir> <port>  answers POST /; POST /slow waits 4 seconds first
"""
import http.server
import os
import subprocess
import sys
import time

CONF = """[tsa]
default_tsa = t
[t]
serial = {0}/serial
signer_cert = {0}/tsa.crt
signer_key = {0}/tsa.key
certs = {0}/root.crt
signer_digest = sha256
default_policy = 1.2.3.4
digests = sha256
ess_cert_id_alg = sha256
"""
EC = ["-newkey", "ec", "-pkeyopt", "ec_paramgen_curve:P-256", "-nodes"]


def openssl(*args):
    subprocess.run(["openssl", *args], check=True, stderr=subprocess.DEVNULL)


def init(d):
    os.makedirs(d, exist_ok=True)
    openssl("req", "-x509", *EC, "-keyout", f"{d}/root.key", "-days", "30", "-subj", "/CN=Test TSA root", "-out", f"{d}/root.crt")
    openssl("req", *EC, "-keyout", f"{d}/tsa.key", "-subj", "/CN=Test TSA", "-out", f"{d}/tsa.csr")
    with open(f"{d}/ext", "w", encoding="ascii") as f:
        f.write("keyUsage=critical,digitalSignature\nextendedKeyUsage=critical,timeStamping\n")
    openssl("x509", "-req", "-in", f"{d}/tsa.csr", "-CA", f"{d}/root.crt", "-CAkey", f"{d}/root.key", "-set_serial", "2",
            "-days", "30", "-extfile", f"{d}/ext", "-out", f"{d}/tsa.crt")
    with open(f"{d}/serial", "w", encoding="ascii") as f:
        f.write("01\n")
    with open(f"{d}/conf", "w", encoding="ascii") as f:
        f.write(CONF.format(os.path.abspath(d)))


def reply(d, query, out):
    openssl("ts", "-reply", "-config", f"{d}/conf", "-queryfile", query, "-out", out)


def serve(d, port):
    class Handler(http.server.BaseHTTPRequestHandler):
        def do_POST(self):
            with open(f"{d}/q", "wb") as f:
                f.write(self.rfile.read(int(self.headers["Content-Length"])))
            if self.path == "/slow":
                time.sleep(4)
            reply(d, f"{d}/q", f"{d}/r")
            with open(f"{d}/r", "rb") as f:
                body = f.read()
            self.send_response(200)
            self.send_header("Content-Type", "application/timestamp-reply")
            self.send_header("Content-Length", str(len(body)))
            self.end_headers()
            self.wfile.write(body)

        def log_message(self, *args):
            pass

    http.server.HTTPServer(("127.0.0.1", int(port)), Handler).serve_forever()


if __name__ == "__main__":
    cmd, folder = sys.argv[1], sys.argv[2]
    if cmd == "init":
        init(folder)
    elif cmd == "stamp":
        openssl("ts", "-query", "-data", sys.argv[3], "-sha256", "-cert", "-out", f"{folder}/q")
        reply(folder, f"{folder}/q", sys.argv[4])
    elif cmd == "serve":
        serve(folder, sys.argv[3])
    else:
        sys.exit(__doc__)
