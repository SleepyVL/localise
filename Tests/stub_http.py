#!/usr/bin/env python3
#Two small HTTP servers for the engine tests
#Usage: python3 stub_http.py squatter|toolcalls
import json
import sys
import threading
import os
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

mode = sys.argv[1]
chatRequests = 0


def event(payload):
    return ("data: " + json.dumps(payload) + "\n\n").encode()


class Handler(BaseHTTPRequestHandler):
    def log_message(self, *args):
        pass

    def sendJSON(self, payload):
        body = json.dumps(payload).encode()
        self.send_response(200)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def do_GET(self):
        if self.path == "/health":
            self.sendJSON({"status": "ok"})
        elif self.path == "/props":
            self.sendJSON({"default_generation_settings": {"n_ctx": 4096}, "model_path": "/some/other/model.gguf", "total_slots": 1})
        else:
            self.send_response(404)
            self.end_headers()

    def do_POST(self):
        global chatRequests
        length = int(self.headers.get("Content-Length", "0"))
        self.rfile.read(length)
        chatRequests += 1
        self.send_response(200)
        self.send_header("Content-Type", "text/event-stream")
        self.send_header("Connection", "close")
        self.end_headers()
        if chatRequests == 1:
            for index, name in enumerate(["first", "second"]):
                call = {"index": index, "id": "call_" + name, "type": "function", "function": {"name": name, "arguments": "{}"}}
                self.wfile.write(event({"choices": [{"index": 0, "delta": {"tool_calls": [call]}}]}))
            self.wfile.write(event({"choices": [{"index": 0, "delta": {}, "finish_reason": "tool_calls"}]}))
        else:
            self.wfile.write(event({"choices": [{"index": 0, "delta": {"content": "done"}}]}))
            self.wfile.write(event({"choices": [{"index": 0, "delta": {}, "finish_reason": "stop"}]}))
        self.wfile.write(b"data: [DONE]\n\n")
        self.wfile.flush()


server = ThreadingHTTPServer(("127.0.0.1", 0), Handler)
threading.Timer(60, lambda: os._exit(0)).start() #Never outlive the test by much
print("READY " + str(server.server_address[1]), flush=True)
server.serve_forever()
