"""ZAP hook (--hook): record what ZAP really reached.

Writes one line per path in openapi.json to /zap/wrk/zap-coverage.txt:

    covered /health
    missed /healthz

"covered" means ZAP got a 2xx answer from that path. verify-and-recover.sh reads the file and
fails when nothing is covered: ZAP itself passes a scan in which every request was a 404.
"""
import json
from urllib.parse import urlparse

SPEC = "/zap/api/openapi.json"   # the mount in verify-and-recover.sh; ZAP loads hooks without __file__
REPORT = "/zap/wrk/zap-coverage.txt"


def reached_paths(messages):
    """Paths that answered 2xx. The first header lines are 'GET <url> HTTP/1.1' and 'HTTP/1.1 200 OK'."""
    reached = set()
    for message in messages:
        request = message.get("requestHeader", "").split()
        response = message.get("responseHeader", "").split()
        if len(request) > 1 and len(response) > 1 and response[1].startswith("2"):
            reached.add(urlparse(request[1]).path)
    return reached


def zap_pre_shutdown(zap):
    with open(SPEC, encoding="utf-8") as spec:
        paths = json.load(spec)["paths"]
    reached = reached_paths(zap.core.messages())
    with open(REPORT, "w", encoding="utf-8") as report:
        for path in paths:
            report.write(f"{'covered' if path in reached else 'missed'} {path}\n")
