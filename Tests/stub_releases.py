#!/usr/bin/env python3
#Pretend GitHub with three releases, for the update check
#Usage: python3 stub_releases.py [status]
import json
import sys
from http.server import BaseHTTPRequestHandler, HTTPServer

STATUS = int(sys.argv[1]) if len(sys.argv) > 1 else 200
PAGE = "https://github.com/SleepyVL/localise/releases/"
INSTALL = "\r\n\r\nFor Intel and Apple silicon Macs with macOS 15 or later. Everything it needs is inside.\r\n\r\n1. Open the file"


def release(version, body, **more):
    return {"tag_name": "v" + version, "html_url": PAGE + "tag/v" + version, "body": body + INSTALL, "draft": False, "prerelease": False,
            "assets": [{"browser_download_url": PAGE + "download/v%s/Localise-%s.dmg" % (version, version)}], **more}


RELEASES = [release("0.3.0", "Older than this one."),
            release("98.0", "- **Fixes a small thing.** It was small."),
            release("99.0", "- **Reads long messages twice as fast.** It keeps more of the model in memory while it reads, and gives it back after.\r\n"
                            "- **Talks to more kinds of model.** Three were added.\r\n- **Smaller download.** Now 30 MB."),
            release("100.0", "Not out yet.", draft=True)]


class Handler(BaseHTTPRequestHandler):
    def do_GET(self):
        body = json.dumps(RELEASES).encode()
        self.send_response(STATUS)
        self.send_header("Content-Length", str(len(body)))
        self.send_header("X-Agent", self.headers.get("User-Agent", ""))
        self.end_headers()
        self.wfile.write(body)

    def log_message(self, *args):
        pass


server = HTTPServer(("127.0.0.1", 0), Handler)
print("READY %d" % server.server_port, flush=True)
server.serve_forever()
