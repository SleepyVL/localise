#!/usr/bin/env python3
#Pretend llama-server, with pretend engine folders and a pretend model
#Usage: python3 stub_engine.py --make <data folder> [what goes wrong]
#The STUB_ settings in an engine's environment choose how it behaves
import base64
import hashlib
import json
import os
import re
import signal
import struct
import sys
import threading
import time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

NAME = os.environ.get("STUB_NAME", "stub")
DIES = os.environ.get("STUB_DIES", "")
HELP = ["-m, --model FNAME   model", "-c, --ctx-size N   context", "-t, --threads N   threads", "-fa, --flash-attn [on|off|auto]   flash",
        "-dev, --device <dev>   devices", "-ngl, --gpu-layers, --n-gpu-layers N   layers", "-cmoe, --cpu-moe   experts in memory",
        "--host HOST   host", "--port PORT   port", "--jinja, --no-jinja   template", "--context-shift, --no-context-shift   shift",
        "-np, --parallel N   slots", "--no-webui   no page",
        "-mm, --mmproj FILE   picture file", "--mmproj-offload, --no-mmproj-offload   picture file on the card", "--image-max-tokens N   picture size"]
SEES = "--mmproj" in sys.argv
reading = threading.Lock() #Held while a picture is read. As in a real engine, nothing else is begun meanwhile, whoever hangs up.
known = [] #The pictures of the latest request, as SHA-256: these are not read again


THINKING_OFF = {"offRequestBody": {"chat_template_kwargs": {"enable_thinking": False}}, "budgetRequestKey": "reasoning_budget_tokens", "budgetMessageKey": "reasoning_budget_message"}
TEMPLATE = ("{% if reasoning_effort is not none and reasoning_effort not in ('low', 'high', 'xhigh') %}{% endif %}"
            "{% set effort = reasoning_effort if reasoning_effort is not none else 'high' %}"
            "{% if tools %}{{ tools }}{% endif %}{{ messages }}{% if enable_thinking %}<think>{% endif %}")
THOUGHT = "The user wants to see one of everything. " * 12
EVERYTHING = """## One of everything

A paragraph with **bold**, *italic*, `inline code` and a [link](https://example.com), long enough to wrap on to a second line in a window of the usual size.

1. First, a numbered list
2. with a second point
   - and one inside it

```python
def running_total(costs, currency="GBP", places=2, separator=", ", heading="Everything that was paid for on the trip, in order"):
    total = 0
    for name, cost in costs.items():
        total += cost
        print(f"{name:<20}{cost:>10.{places}f} {currency}{separator}{total:>10.{places}f}")
    return round(total, places)

@CALLS@
```

| Way to run it | Prose | Code | Card memory | What it is like |
| --- | ---: | ---: | --- | --- |
| Processor | 9 | 11 | none | steady, and leaves the graphics card free for other things |
| Card shared | 4.5 | 7.5 | some | can pause for seconds |
| Experts shared | 25 | 30 | all of it | the quickest |

```html
<!DOCTYPE html>
<html><head><title>A small page</title></head>
<body><h1>Hello</h1></body></html>
```

> A quotation to finish with.
""".replace("@CALLS@", "\n".join("print(running_total({'item %d': %d}))" % (number, number) for number in range(24)))


def record(what):
    path = os.environ.get("STUB_RECORD")
    if path:
        with open(path, "a") as file:
            file.write("%s %s\n" % (NAME, what))


def recorded(what):
    path = os.environ.get("STUB_RECORD")
    if not path or not os.path.exists(path):
        return False
    with open(path) as file:
        return ("%s %s\n" % (NAME, what)) in file.read()


FAILED_BEFORE = recorded("failed") #By an earlier start of this engine
broken = FAILED_BEFORE and DIES == "compute" #Nothing can be calculated any more
COMPUTE_ERROR = {"error": {"code": 500, "message": "Compute error.", "type": "server_error"}}


SAMPLING = {"temperature": 0.6000000238418579, "top_p": 0.949999988079071, "top_k": 20, "min_p": 0.0, "repeat_penalty": 1.0499999523162842, "repeat_last_n": 64}


def value(flag, usual=""):
    return sys.argv[sys.argv.index(flag) + 1] if flag in sys.argv else usual


def pictures_in(body):
    found = []
    for message in body.get("messages", []):
        content = message.get("content")
        for part in content if isinstance(content, list) else []:
            if part.get("type") == "text":
                continue
            if part.get("type") != "image_url":
                raise ValueError("unsupported content[].type")
            address = part["image_url"]["url"]
            if not address.startswith("data:image/") or ";base64," not in address:
                raise ValueError("Invalid url value")
            data = base64.b64decode(address.split(",", 1)[1], validate=True)
            kind, size = measure(data)
            if address[11:].split(";")[0] != kind:
                raise ValueError("The picture is not of the kind its address says")
            found.append((kind, size, hashlib.sha256(data).hexdigest()))
    return found


def measure(data):
    if data[:8] == b"\x89PNG\r\n\x1a\n":
        return "png", struct.unpack(">II", data[16:24])
    if data[:2] == b"\xff\xd8":
        place = 2
        while place + 9 < len(data):
            marker, length = data[place + 1], struct.unpack(">H", data[place + 2:place + 4])[0]
            if 0xC0 <= marker <= 0xCF and marker not in (0xC4, 0xC8, 0xCC):
                height, width = struct.unpack(">HH", data[place + 5:place + 9])
                return "jpeg", (width, height)
            place += 2 + length
    raise ValueError("Failed to load image or audio file")


def words_of(message):
    content = message.get("content") or ""
    return content if isinstance(content, str) else " ".join(part.get("text", "") for part in content)


class Handler(BaseHTTPRequestHandler):
    def log_message(self, format, *args):
        pass

    def answer(self, payload, status=200):
        body = json.dumps(payload).encode()
        self.send_response(status)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def do_GET(self):
        if self.path == "/props":
            self.answer({"model_path": value("--model"), "total_slots": 1, "modalities": {"vision": SEES, "video": SEES, "audio": False}, "default_generation_settings": {"n_ctx": int(value("--ctx-size", "0")), "params": SAMPLING}})
        else:
            self.answer({"status": "ok"})

    def do_POST(self):
        global broken
        sent = self.rfile.read(int(self.headers.get("Content-Length", "0")))
        if os.environ.get("STUB_RECORD"):
            with open(os.environ["STUB_RECORD"] + ".body", "wb") as file:
                file.write(sent)
        body = json.loads(sent or b"{}")
        if broken:
            record("failed")
            self.answer(COMPUTE_ERROR, 500)
            return
        try:
            pictures = pictures_in(body)
        except ValueError as problem:
            self.answer({"error": {"code": 400, "message": str(problem), "type": "invalid_request_error"}}, 400)
            return
        if body.get("response_format") and body.get("tools"):
            self.answer({"error": {"code": 400, "message": "Cannot use response_format or json_schema with tools.", "type": "invalid_request_error"}}, 400)
            return
        #A token is a word here
        if self.path == "/tokenize":
            self.answer({"tokens": [0] * len(body.get("content", "").split())})
            return
        tokens = 10 + sum(4 + len(words_of(message).split()) for message in body.get("messages", []))
        if self.path.endswith("/input_tokens"):
            self.answer({"input_tokens": tokens})
            return
        room = int(value("--ctx-size", "0") or 0)
        if room and tokens > room:
            self.answer({"error": {"code": 400, "message": "request (%d tokens) exceeds the available context size (%d tokens), try increasing it" % (tokens, room),
                                   "type": "exceed_context_size_error", "n_prompt_tokens": tokens, "n_ctx": room}}, 400)
            return
        if "<document " in json.dumps(body.get("messages", [])):
            self.read = tokens #So that the app can tell how fast this engine reads
        if pictures and not SEES:
            self.answer({"error": {"code": 500, "message": "image input is not supported - hint: if this is unexpected, you may need to provide the mmproj", "type": "server_error"}}, 500)
            return
        self.send_response(200)
        self.send_header("Content-Type", "text/event-stream")
        self.send_header("Connection", "close")
        self.end_headers()
        try:
            if pictures:
                self.look(pictures)
                return
            with reading:
                known.clear()
            if DIES != "reply" and self.scripted(body):
                return
        except (BrokenPipeError, ConnectionResetError):
            return #The app hung up, which is what Stop does
        words = ["This ", "reply ", "came ", "from ", NAME]
        for number, word in enumerate(words):
            if DIES == "reply" and number == 3:
                time.sleep(0.2)
                print("ggml_metal: command buffer 0 failed", flush=True)
                record("died")
                os.kill(os.getpid(), signal.SIGABRT)
                time.sleep(5) #Never reached for long: the signal ends every thread
            if DIES.startswith("compute") and not FAILED_BEFORE and number == 3:
                broken = True
                print("srv        decode: Compute error. off = 0, n_batch = 1, ret = -3", flush=True)
                record("failed")
                self.event(COMPUTE_ERROR)
                return
            self.event({"choices": [{"index": 0, "delta": {"content": word}, "finish_reason": None}]})
            time.sleep(0.05)
        self.event({"choices": [{"index": 0, "delta": {}, "finish_reason": "stop"}],
                    "timings": {"cache_n": 0, "prompt_n": 5, "prompt_ms": 10.0, "predicted_n": 5, "predicted_ms": 100.0, "predicted_per_second": 50.0}})
        self.wfile.write(b"data: [DONE]\n\n")

    def look(self, pictures):
        new = [picture for picture in pictures if picture[2] not in known]
        with reading:
            time.sleep(float(os.environ.get("STUB_READ_TIME", "1")) * len(new))
        known[:] = [picture[2] for picture in pictures]
        record("read %d of %d pictures" % (len(new), len(pictures)))
        self.say("%d pictures: %s." % (len(pictures), ", ".join("%s %d by %d %s" % (kind, size[0], size[1], digest[:12]) for kind, size, digest in pictures)), 0.02)
        self.finish("stop")

    def scripted(self, body):
        messages = body.get("messages", [])
        asked = next((words_of(message) for message in reversed(messages) if message.get("role") == "user"), "")
        thinks = (body.get("chat_template_kwargs") or {}).get("enable_thinking") is not False
        documents = re.findall(r'<document (\w+) name="([^"]*)" length="([^"]*)">\n(.*?)\n</document \1>', "\n".join(words_of(message) for message in messages), re.S)
        if documents and not body.get("response_format"):
            record("documents " + json.dumps([words_of(message) for message in messages if message.get("role") == "user"]))
            self.say("I was given %s." % ", ".join("%s (%s, ending in %s)" % (name, length, text.split()[-1]) for mark, name, length, text in documents), 0.02)
            self.finish("stop")
            return True
        tool = next((entry["function"]["name"] for entry in body.get("tools", []) if "secret_word" in entry["function"]["name"]), None)
        if body.get("response_format"):
            if thinks:
                self.say("The user wants JSON. ", 0.02, "reasoning_content")
            if "ignore the format" in asked:
                self.say("Certainly! Here is what you asked for.", 0.02)
            else:
                rows = 400 if "long list" in asked else 3
                self.say("{\n  \"trip_name\": \"To the *coast*\",\n  \"stops\": [\n    " + ",\n    ".join("{\"town_%d\": %d}" % (row, row) for row in range(rows)) + "\n  ]\n}", 0.03)
            self.finish("stop")
        elif re.match(r"Use \w+ \{", asked):
            if messages[-1].get("role") == "tool":
                self.say("It said: " + (messages[-1].get("content") or "nothing"), 0.01)
                self.finish("stop")
            else:
                name, arguments = asked[4:].split(" ", 1)
                self.event({"choices": [{"index": 0, "delta": {"tool_calls": [{"index": 0, "id": "call_1", "type": "function",
                            "function": {"name": name, "arguments": arguments}}]}, "finish_reason": None}]})
                self.finish("tool_calls")
        elif "secret word" in asked and tool:
            if messages[-1].get("role") == "tool":
                self.say("The secret word is **%s**." % (messages[-1].get("content") or "missing").strip().split()[-1].strip("."), 0.03)
                self.finish("stop")
            else:
                self.event({"choices": [{"index": 0, "delta": {"tool_calls": [{"index": 0, "id": "call_1", "type": "function",
                            "function": {"name": tool, "arguments": "{}"}}]}, "finish_reason": None}]})
                self.finish("tool_calls")
        elif "order code" in asked and any(entry["function"]["name"] == "load_skill" for entry in body.get("tools", [])):
            if messages[-1].get("role") == "tool":
                #Comes from the skill's own text, so it proves the text arrived
                found = re.search(r"code for today is (\S+?)\.", messages[-1].get("content") or "")
                self.say(found.group(1) if found else "No code was in the skill", 0.03)
                self.finish("stop")
            else:
                self.event({"choices": [{"index": 0, "delta": {"tool_calls": [{"index": 0, "id": "call_1", "type": "function",
                            "function": {"name": "load_skill", "arguments": "{\"name\": \"order-code\"}"}}]}, "finish_reason": None}]})
                self.finish("tool_calls")
        elif "capital of France" in asked:
            self.say("The capital of France is Paris.", 0.03)
            self.finish("stop")
        elif "everything" in asked:
            if thinks:
                self.say(THOUGHT, 0.02, "reasoning_content")
            self.say(EVERYTHING, 0.012)
            self.finish("stop")
        elif "whole book" in asked:
            for processed in (40000, 50000, 60000, 70000):
                self.event({"choices": [{"index": 0, "delta": {"role": "assistant", "content": None}, "finish_reason": None}],
                            "prompt_progress": {"total": 80000, "cache": 40000, "processed": processed, "time_ms": (processed - 40000) * 25}})
                time.sleep(0.4)
            self.say("The book was read.", 0.02)
            self.finish("stop")
        elif "never stop thinking" in asked:
            limit = body.get("reasoning_budget_tokens", 5000)
            count = 0
            while count < limit:
                self.say("Row %d is nineteen wide, or is it? " % count, 0.004, "reasoning_content")
                count += 8
            self.say(body.get("reasoning_budget_message", ""), 0.004, "reasoning_content")
            self.say("Here is the answer.", 0.02)
            self.finish("stop")
        elif "very long" in asked:
            for number in range(100000):
                self.say("Line %d of a story that goes on until it is stopped.\n\n" % (number + 1), 0.004)
        elif "Romans" in asked:
            for number in range(int(body.get("max_tokens") or 300) // 10):
                self.say("The road ran on over the hill to the%s" % (" next town.\n\n" if number % 6 == 5 else " far camp, "), 0.045)
            self.finish("stop")
        elif "pineapple" in asked or "French" in asked:
            self.say("pineapple" if "pineapple" in asked else "Bonjour !", 0.02)
            self.finish("stop")
        else:
            return False
        return True

    def say(self, text, pause, field="content"):
        for word in re.findall(r"\s*\S+|\s+$", text):
            self.said = getattr(self, "said", 0) + 1
            self.event({"choices": [{"index": 0, "delta": {field: word}, "finish_reason": None}],
                        "timings": {"cache_n": 0, "prompt_n": 20, "prompt_ms": 50.0, "predicted_n": self.said,
                                    "predicted_ms": self.said * 1000 * pause, "predicted_per_second": 1 / pause}})
            time.sleep(pause)

    def finish(self, reason):
        self.event({"choices": [{"index": 0, "delta": {}, "finish_reason": reason}],
                    "timings": {"cache_n": 0, "prompt_n": getattr(self, "read", 20), "prompt_ms": getattr(self, "read", 20) * 2.5, "predicted_n": getattr(self, "said", 0), "predicted_ms": 6000.0, "predicted_per_second": 50.0}})
        self.wfile.write(b"data: [DONE]\n\n")

    def event(self, payload):
        self.wfile.write(("data: " + json.dumps(payload) + "\n\n").encode())
        self.wfile.flush()


def serve():
    if "--help" in sys.argv:
        if DIES == "help":
            print("Illegal instruction")
            sys.exit(4)
        print("\n".join(HELP + [option + " N   extra" for option in os.environ.get("STUB_OPTIONS", "").split()]))
        return

    def stop(number, frame):
        time.sleep(0.4) #A real engine takes a moment to give its memory back
        record("stopped")
        os._exit(0)

    signal.signal(signal.SIGTERM, stop)
    record("started")
    print("args: " + " ".join(sys.argv[1:]), flush=True)
    if DIES == "loading":
        time.sleep(0.2)
        print("tier: could not set up the expert store", flush=True)
        record("died")
        sys.exit(3)
    if DIES == "memory" and int(value("--ctx-size", "0")) > 8192:
        print("ggml_vulkan: Device memory allocation of size 987654321 failed.\nvk::Device::allocateMemory: ErrorOutOfDeviceMemory", flush=True)
        record("died")
        sys.exit(1)
    if DIES == "unknown":
        print("llama_model_load: error loading model: error loading model architecture: unknown model architecture: 'zebra9moe'", flush=True)
        record("died")
        sys.exit(1)
    if DIES == "pictures" and SEES:
        print("srv    load_model: failed to load multimodal model, '%s'" % value("--mmproj"), flush=True)
        record("died")
        sys.exit(1)
    time.sleep(float(os.environ.get("STUB_SLOW_LOAD", "0")))
    ThreadingHTTPServer((value("--host", "127.0.0.1"), int(value("--port"))), Handler).serve_forever()



def write_engine(root, folder, manifest, environment):
    path = os.path.join(root, "Engines", folder)
    os.makedirs(path, exist_ok=True)
    manifest["arch"] = os.uname().machine
    manifest["server"] = "llama-server"
    manifest["env"] = dict(environment, STUB_RECORD=os.path.join(root, "record.txt"), STUB_NAME=manifest["id"])
    with open(os.path.join(path, "engine.json"), "w") as file:
        json.dump(manifest, file, indent=2)
    server = os.path.join(path, "llama-server")
    with open(server, "w") as file:
        file.write("#!/bin/sh\nexec /usr/bin/python3 '%s' \"$@\"\n" % os.path.abspath(__file__))
    os.chmod(server, 0o755)


#Looks like 400 MiB but is only a few KB on disk
def write_model(root):
    def text(value):
        return struct.pack("<Q", len(value)) + value.encode()

    numbers = {"block_count": 4, "context_length": 32768, "embedding_length": 1024, "attention.head_count": 16, "attention.head_count_kv": 2,
               "expert_count": 32, "expert_used_count": 2, "nextn_predict_layers": 1}
    pairs = [text("general.architecture") + struct.pack("<I", 8) + text("qwen4exp")]
    pairs += [text("qwen4exp." + key) + struct.pack("<II", 4, number) for key, number in numbers.items()]
    pairs += [text("tokenizer.chat_template") + struct.pack("<I", 8) + text(TEMPLATE)]
    shapes = [("token_embd.weight", [1024, 100])]
    for block in range(4):
        shapes += [("blk.%d.attn_q.weight" % block, [1024, 1024]), ("blk.%d.ffn_up_exps.weight" % block, [1024, 800, 32])]
    shapes += [("output_norm.weight", [1024]), ("output.weight", [1024, 100])]
    table = b""
    offset = 0
    for name, shape in shapes:
        size = 4
        for length in shape:
            size *= length
        table += text(name) + struct.pack("<I", len(shape)) + b"".join(struct.pack("<Q", length) for length in shape) + struct.pack("<IQ", 0, offset)
        offset += (size + 31) // 32 * 32
    header = b"GGUF" + struct.pack("<IQQ", 3, len(shapes), len(pairs)) + b"".join(pairs) + table
    header += b"\0" * (-len(header) % 32)
    folder = os.path.join(root, "models", "stub", "Stub-MoE-GGUF")
    os.makedirs(folder, exist_ok=True)
    with open(os.path.join(folder, "Stub-MoE-Q4_K_M.gguf"), "wb") as file:
        file.write(header)
        file.truncate(len(header) + offset)


def write_picture_file(root):
    def text(value):
        return struct.pack("<Q", len(value)) + value.encode()

    numbers = {"projection_dim": 1024, "image_size": 768, "patch_size": 16, "spatial_merge_size": 2, "attention.head_count": 16, "feed_forward_length": 4304, "block_count": 27}
    pairs = [text("general.architecture") + struct.pack("<I", 8) + text("clip"), text("clip.projector_type") + struct.pack("<I", 8) + text("qwen3vl_merger"),
             text("clip.has_vision_encoder") + struct.pack("<IB", 7, 1)]
    pairs += [text("clip.vision." + key) + struct.pack("<II", 4, number) for key, number in numbers.items()]
    table = text("v.blk.0.attn_out.weight") + struct.pack("<IQQIQ", 2, 1024, 44000, 30, 0)
    header = b"GGUF" + struct.pack("<IQQ", 3, 1, len(pairs)) + b"".join(pairs) + table
    header += b"\0" * (-len(header) % 32)
    with open(os.path.join(root, "models", "stub", "Stub-MoE-GGUF", "mmproj-BF16.gguf"), "wb") as file:
        file.write(header)
        file.truncate(len(header) + 1024 * 44000 * 2)


MAIN_DIES = {"pictures-die": "pictures", "out-of-memory": "memory", "unknown-kind": "unknown"}


def make(root, variant):
    second = {"STUB_OPTIONS": "" if variant == "bad-help" else "--tier-mib", "STUB_DIES": "loading" if variant == "dies-loading" else variant if variant.startswith("compute") else "reply"}
    layouts = [
        {"id": "processor", "name": "Processor", "args": ["--device", "none", "--gpu-layers", "0"], "strategy": "processor"},
        {"id": "steady", "name": "Steady", "args": ["--gpu-layers", "99", "--tier-mib", "${TIER_MB}"], "strategy": "tiered", "engine": "steady-second"},
        {"id": "tiered", "name": "Tiered", "summary": "The fast one", "args": ["--gpu-layers", "99", "--tier-mib", "${TIER_MB}"],
         "env": {"TIER_HOME": "${ENGINE_DIR}/tier"}, "strategy": "tiered", "experimental": True, "engine": "fast-second"}]
    #Named so the second engines come first, but they must not be picked
    write_engine(root, "b-main", {"id": "main", "backend": "vulkan", "gpu": {"vramMB": 2048, "safeBudgetMB": 300},
                 "reasoning": THINKING_OFF,
                 "architectures": {"qwen4exp": {"defaultLayout": "processor", "preferredLayout": "cpuOnly", "layouts": layouts}}}, {"STUB_DIES": MAIN_DIES[variant]} if variant in MAIN_DIES else {})
    write_engine(root, "a-steady", {"id": "steady-second", "name": "Steady Metal", "onlyForLayouts": True, "backend": "metal",
                 "gpu": {"vramMB": 8176, "safeBudgetMB": 7000}, "defaultArgs": ["--parallel", "1"],
                 "reasoning": THINKING_OFF}, {"STUB_OPTIONS": "--tier-mib", "STUB_SLOW_LOAD": "1.5"})
    if variant != "missing":
        write_engine(root, "a-second", {"id": "fast-second", "name": "Fast Metal", "onlyForLayouts": True, "backend": "metal",
                     "gpu": {"vramMB": 8176, "safeBudgetMB": 7000}}, second)
    write_model(root)
    if variant.startswith("pictures"):
        write_picture_file(root)


if __name__ == "__main__":
    if len(sys.argv) > 2 and sys.argv[1] == "--make":
        make(os.path.abspath(sys.argv[2]), sys.argv[3] if len(sys.argv) > 3 else "")
    else:
        serve()
