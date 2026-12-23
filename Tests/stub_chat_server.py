#!/usr/bin/env python3
#Pretend chat server for the chat loop tests
#A message starting "scenario:<name>" picks what happens
#Usage: python3 stub_chat_server.py <log file>
import json
import os
import sys
import threading
import time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

LOG_PATH = sys.argv[1]
TIMINGS = {"cache_n": 100, "prompt_n": 20, "prompt_ms": 50.0, "predicted_n": 5, "predicted_ms": 100.0, "predicted_per_second": 50.0}
lock = threading.Lock()


def event(payload):
    return ("data: " + json.dumps(payload) + "\n\n").encode()


def delta(fields, finish=None, timings=True):
    payload = {"choices": [{"index": 0, "delta": fields, "finish_reason": finish}]}
    if timings:
        payload["timings"] = TIMINGS
    return event(payload)


def call(index, name, arguments):
    return {"index": index, "id": "call_" + name, "type": "function", "function": {"name": name, "arguments": arguments}}


class Handler(BaseHTTPRequestHandler):
    def log_message(self, format, *args):
        pass

    def stream(self):
        self.send_response(200)
        self.send_header("Content-Type", "text/event-stream")
        self.send_header("Connection", "close")
        self.end_headers()

    def send(self, data, pause=0.0):
        self.wfile.write(data)
        self.wfile.flush()
        if pause:
            time.sleep(pause)

    def plain(self, status, kind, text):
        body = text.encode()
        self.send_response(status)
        self.send_header("Content-Type", kind)
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def do_POST(self):
        length = int(self.headers.get("Content-Length", "0"))
        body = json.loads(self.rfile.read(length) or b"{}")
        with lock:
            with open(LOG_PATH, "a") as log:
                log.write(json.dumps(body) + "\n")
        if self.path == "/tokenize":
            self.plain(200, "application/json", json.dumps({"tokens": list(range(len(body.get("content", "").split())))}))
            return
        messages = body.get("messages", [])
        if self.path.endswith("/input_tokens"):
            #Older engines answer 404
            if "scenario:old" in json.dumps(messages):
                self.plain(404, "application/json", '{"error": {"code": 404, "message": "File Not Found"}}')
            else:
                self.plain(200, "application/json", json.dumps({"input_tokens": 7 + sum(len(m["content"].split()) for m in messages)}))
            return
        first = next((m.get("content", "") for m in messages if m.get("role") == "user"), "")
        scenario = first[9:].split()[0] if first.startswith("scenario:") else "plain"
        answered = sum(1 for m in messages if m.get("role") == "tool")
        try:
            self.run(scenario, answered)
        except (BrokenPipeError, ConnectionResetError):
            pass #The app hung up, which is what Stop does

    def run(self, scenario, answered):
        if scenario == "overflow":
            self.plain(400, "application/json", json.dumps({"error": {
                "code": 400, "message": "request (9000 tokens) exceeds the available context size (8192 tokens), try increasing it",
                "type": "exceed_context_size_error", "n_prompt_tokens": 9000, "n_ctx": 8192}}))
        elif scenario == "html-error":
            self.plain(502, "text/html", "<html><body><h1>Bad Gateway</h1></body></html>")
        elif scenario == "json-reply":
            self.plain(200, "application/json", json.dumps({"choices": [{"index": 0, "finish_reason": "stop",
                       "message": {"role": "assistant", "content": "all at once"}}], "timings": TIMINGS}))
        elif scenario == "json-error":
            self.plain(200, "application/json", json.dumps({"error": {"message": "model is busy", "code": 503}}))
        elif scenario == "die":
            self.stream()
            self.send(delta({"role": "assistant", "content": "The first half"}))
            self.send(delta({"content": " of the reply"}), pause=0.05)
            self.connection.close()
        elif scenario in ("compute-error", "compute-error-later"):
            error = {"error": {"code": 500, "message": "Compute error.", "type": "server_error"}}
            if scenario == "compute-error":
                self.plain(500, "application/json", json.dumps(error))
                return
            self.stream()
            self.send(delta({"content": "Before the error"}))
            self.send(event(error))
        elif scenario == "error-event":
            self.stream()
            self.send(delta({"content": "Before the error"}))
            self.send(b'error: {"message": "the slot failed", "code": 500}\n\n')
        elif scenario == "error-data":
            self.stream()
            self.send(delta({"content": "Some text"}))
            self.send(event({"error": {"message": "request (9000 tokens) exceeds the available context size (8192 tokens)",
                                       "type": "exceed_context_size_error", "n_prompt_tokens": 9000, "n_ctx": 8192}}))
        elif scenario == "slow":
            self.stream()
            for number in range(400):
                self.send(delta({"content": "word%d " % number}), pause=0.02)
        elif scenario == "split":
            #Cuts an event inside a character and inside a line ending
            self.stream()
            whole = ("data: " + json.dumps({"choices": [{"index": 0, "delta": {"content": "caf\u00e9 na\u00efve"}, "finish_reason": None}]}, ensure_ascii=False) + "\r\n\r\n").encode()
            cut = whole.index("\u00e9".encode()) + 1
            self.send(whole[:cut], pause=0.05)
            self.send(whole[cut:-3], pause=0.05)
            self.send(whole[-3:-1], pause=0.05)
            self.send(whole[-1:], pause=0.05)
            self.send(delta({}, finish="stop"))
            self.send(b"data: [DONE]\n\n")
            self.send(delta({"content": " after done"}))
        elif scenario == "two-tools" and answered == 0:
            self.stream()
            self.send(delta({"reasoning_content": "I need both."}))
            self.send(delta({"tool_calls": [call(0, "first", "")]}))
            self.send(delta({"tool_calls": [{"index": 0, "function": {"arguments": "{\"a\":"}}]}))
            self.send(delta({"tool_calls": [{"index": 0, "function": {"arguments": "1}"}}, call(1, "second", "{}")]}))
            self.send(delta({}, finish="tool_calls"))
            self.send(b"data: [DONE]\n\n")
        elif scenario == "bad-arguments" and answered == 0:
            self.stream()
            self.send(delta({"tool_calls": [call(0, "first", "{\"path\": \"notes")]}))
            self.send(delta({}, finish="tool_calls"))
            self.send(b"data: [DONE]\n\n")
        elif scenario == "think-only":
            self.stream()
            for piece in ["The user ", "wants a story. ", "Let me plan"]:
                self.send(delta({"reasoning_content": piece}))
            self.send(delta({}, finish="length"))
            self.send(b"data: [DONE]\n\n")
        elif scenario == "tools-for-ever":
            self.stream()
            self.send(delta({"tool_calls": [call(0, "first", "{}")]}))
            self.send(delta({}, finish="tool_calls"))
            self.send(b"data: [DONE]\n\n")
        else:
            self.stream()
            self.send(delta({"role": "assistant", "content": None}))
            for piece in ["Hel", "lo ", "there"]:
                self.send(delta({"content": piece}))
            self.send(delta({}, finish="stop"))
            self.send(b"data: [DONE]\n\n")


server = ThreadingHTTPServer(("127.0.0.1", 0), Handler)
threading.Timer(120, lambda: os._exit(0)).start() #Never outlive the tests by much
print("READY " + str(server.server_address[1]), flush=True)
server.serve_forever()
