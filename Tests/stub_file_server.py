#!/usr/bin/env python3
#Pretend file server for the download tests
#Usage: python3 stub_file_server.py <file> <log file>
#       python3 stub_file_server.py --hub <folder> <log file>
#faults.json in the folder makes it misbehave
import hashlib
import json
import os
import sys
import threading
import time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from urllib.parse import parse_qs, quote, unquote, urlparse

HUB = len(sys.argv) > 1 and sys.argv[1] == "--hub"
ROOT = sys.argv[2] if HUB else None
FILE_PATH = None if HUB else sys.argv[1]
LOG_PATH = sys.argv[3] if HUB else sys.argv[2]
CHUNK = 16 * 1024
ETAG = '"stub-etag-1"'

lock = threading.Lock()
counts = {"stamp": None, "downloads": 0, "drops": 0, "statuses": 0}
sums = {}


def note(line):
    with lock:
        with open(LOG_PATH, "a") as log:
            log.write(line + "\n")


def faults():
    path = os.path.join(ROOT, "faults.json")
    try:
        stamp = os.stat(path).st_mtime_ns
        with open(path) as file:
            found = json.load(file)
    except (OSError, ValueError):
        stamp = None
        found = {}
    with lock:
        if counts["stamp"] != stamp:
            counts.update({"stamp": stamp, "downloads": 0, "drops": 0, "statuses": 0})
    return found


def sha256(path):
    key = (path, os.path.getsize(path), os.stat(path).st_mtime_ns)
    with lock:
        if key in sums:
            return sums[key]
    digest = hashlib.sha256()
    with open(path, "rb") as file:
        for block in iter(lambda: file.read(1 << 20), b""):
            digest.update(block)
    with lock:
        sums[key] = digest.hexdigest()
    return sums[key]


def repositories():
    found = []
    for publisher in sorted(os.listdir(ROOT)):
        folder = os.path.join(ROOT, publisher)
        if not os.path.isdir(folder):
            continue
        for name in sorted(os.listdir(folder)):
            if os.path.isdir(os.path.join(folder, name)):
                found.append(publisher + "/" + name)
    return found


def inside(path):
    #Never serves anything outside the folder
    full = os.path.realpath(os.path.join(ROOT, path))
    return full if full.startswith(os.path.realpath(ROOT) + os.sep) and os.path.isfile(full) else None


class Handler(BaseHTTPRequestHandler):
    def log_message(self, format, *args):
        pass

    def answer(self, status, body=b"", headers=None):
        self.send_response(status)
        for key, value in (headers or {}).items():
            self.send_header(key, value)
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def answer_json(self, value, headers=None):
        merged = {"Content-Type": "application/json"}
        merged.update(headers or {})
        self.answer(200, json.dumps(value).encode(), merged)

    def do_GET(self):
        if HUB:
            self.hub()
        else:
            self.send_file(FILE_PATH, ETAG, {"slow": 0.02} if self.path.startswith("/slow") else {})

    def send_file(self, path, etag, rules, label=""):
        size = os.path.getsize(path)
        rangeHeader = self.headers.get("Range", "")
        ifRange = self.headers.get("If-Range", "")
        line = "GET " + (label or self.path) + " range=" + rangeHeader + " if-range=" + ifRange

        start = 0
        wantsRange = rangeHeader.startswith("bytes=") and not rules.get("norange")
        if wantsRange and ifRange and ifRange != etag:
            wantsRange = False #The file changed since the partial copy was made: send it all
        if wantsRange:
            start = int(rangeHeader[6:].split("-")[0])
            if start >= size:
                #Nothing left to send
                note(line + " -> 416")
                self.send_response(416)
                self.send_header("Content-Range", "bytes */" + str(size))
                self.end_headers()
                return
            note(line + " -> 206")
            self.send_response(206)
            self.send_header("Content-Range", "bytes %d-%d/%d" % (start, size - 1, size))
        else:
            note(line + " -> 200")
            self.send_response(200)
        extra = 7 if rules.get("grow") and rules["grow"] in path else 0
        self.send_header("Content-Length", str(size - start + extra))
        self.send_header("ETag", etag)
        self.send_header("Accept-Ranges", "bytes")
        self.end_headers()

        slow = rules.get("slow", 0)
        chunk = int(rules.get("chunk", CHUNK))
        dropAfter = rules.get("drop_after")
        if dropAfter is not None and "drop_times" in rules:
            with lock:
                if counts["drops"] >= rules["drop_times"]:
                    dropAfter = None
                else:
                    counts["drops"] += 1
        spoil = rules.get("corrupt") and rules["corrupt"] in path
        sent = 0
        with open(path, "rb") as source:
            source.seek(start)
            while True:
                block = source.read(chunk)
                if not block and extra:
                    block = b"x" * extra
                    extra = 0
                if not block:
                    break
                position = start + sent
                if spoil and position <= size // 2 < position + len(block):
                    spot = size // 2 - position
                    block = block[:spot] + bytes([block[spot] ^ 0xFF]) + block[spot + 1:]
                if dropAfter is not None and sent + len(block) > dropAfter:
                    block = block[:max(0, dropAfter - sent)]
                try:
                    self.wfile.write(block)
                    self.wfile.flush()
                except (BrokenPipeError, ConnectionResetError):
                    return #The client paused or cancelled
                sent += len(block)
                if dropAfter is not None and sent >= dropAfter:
                    self.close_connection = True
                    return #Hang up part-way, as a failing line would
                if slow:
                    time.sleep(slow)

    def hub(self):
        rules = faults()
        url = urlparse(self.path)
        path = unquote(url.path)
        query = parse_qs(url.query)

        if path.startswith("/api/"):
            if rules.get("api_status"):
                note("GET " + self.path + " -> " + str(rules["api_status"]))
                headers = {"Retry-After": str(rules["retry_after"])} if "retry_after" in rules else {}
                self.answer(rules["api_status"], b"{}", headers)
                return
            note("GET " + self.path + " -> 200")
            self.api(path, query, rules)
            return

        pieces = path.strip("/").split("/")
        cdn = pieces[0] == "cdn"
        if cdn:
            pieces = pieces[1:]
        elif len(pieces) > 4 and pieces[2] == "resolve":
            pieces = pieces[:2] + pieces[4:]
        else:
            self.answer(404)
            return
        repo = "/".join(pieces[:2])
        relative = "/".join(pieces)
        full = inside(relative)
        if full is None:
            note("GET " + self.path + " -> 404")
            self.answer(404)
            return
        if repo in rules.get("gated", []):
            note("GET " + self.path + " -> 401")
            self.answer(401)
            return
        if rules.get("redirect") and not cdn:
            target = "http://localhost:%d/cdn/%s" % (self.server.server_address[1], quote(relative))
            note("GET " + self.path + " range=" + self.headers.get("Range", "") + " -> 302")
            self.answer(302, b"", {"Location": target})
            return

        applies = rules if rules.get("only", "") in relative else {}
        if applies.get("status"):
            with lock:
                number = counts["downloads"]
                counts["downloads"] += 1
                due = number >= applies.get("status_from", 0)
                if due and "status_times" in applies:
                    due = counts["statuses"] < applies["status_times"]
                if due:
                    counts["statuses"] += 1
            if due:
                note("GET " + relative + " range=" + self.headers.get("Range", "") + " -> " + str(applies["status"]))
                headers = {"Retry-After": str(applies["retry_after"])} if "retry_after" in applies else {}
                self.answer(applies["status"], b"", headers)
                return
        self.send_file(full, '"' + sha256(full) + '"', applies, label=("cdn " if cdn else "") + relative)

    def api(self, path, query, rules):
        pieces = path.strip("/").split("/")
        if pieces == ["api", "models"]:
            words = query.get("search", [""])[0].lower()
            found = []
            for repo in repositories():
                if words in repo.lower():
                    entry = {"id": repo, "modelId": repo, "downloads": 1000, "likes": 10, "tags": ["gguf", "license:apache-2.0"]}
                    if repo in rules.get("gated", []):
                        entry["gated"] = "auto"
                    found.append(entry)
            self.answer_json(found)
            return
        if len(pieces) < 4 or "/".join(pieces[2:4]) not in repositories():
            self.answer(404, b"{}")
            return
        repo = "/".join(pieces[2:4])
        folder = os.path.join(ROOT, repo)
        if len(pieces) == 4:
            self.answer_json({"id": repo, "gated": "auto" if repo in rules.get("gated", []) else False, "private": False,
                              "tags": ["gguf", "license:apache-2.0"], "cardData": {"license": "apache-2.0"},
                              "pipeline_tag": "text-generation", "gguf": {"architecture": "llama", "context_length": 4096}})
            return
        entries = []
        for base, folders, names in os.walk(folder):
            folders.sort()
            for name in sorted(folders):
                entries.append({"type": "directory", "size": 0, "path": os.path.relpath(os.path.join(base, name), folder)})
            for name in sorted(names):
                full = os.path.join(base, name)
                size = os.path.getsize(full)
                entry = {"type": "file", "size": size, "path": os.path.relpath(full, folder)}
                if name.endswith(".gguf"):
                    entry["lfs"] = {"oid": sha256(full), "size": size, "pointerSize": 135}
                entries.append(entry)
        page = int(rules.get("page", 0))
        start = int(query.get("cursor", ["0"])[0])
        headers = {}
        if page and start + page < len(entries):
            headers["Link"] = '<http://127.0.0.1:%d%s?recursive=true&cursor=%d>; rel="next"' % (self.server.server_address[1], quote(path), start + page)
        self.answer_json(entries[start:start + page] if page else entries, headers)


if __name__ == "__main__":
    server = ThreadingHTTPServer(("127.0.0.1", 0), Handler)
    server.daemon_threads = True
    print("READY " + str(server.server_address[1]), flush=True)
    server.serve_forever()
