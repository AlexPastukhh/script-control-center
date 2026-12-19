#!/usr/bin/env python3
"""Test-only mock for docker.exe. Never used by the production pilot."""
import base64
import json
import os
import re
import sys
import time

HERE = os.path.dirname(os.path.abspath(__file__))

with open(os.path.join(HERE, "control.json"), "r", encoding="utf-8") as f:
    control = json.load(f)

args = sys.argv[1:]
entry = {
    "event": "start",
    "pid": os.getpid(),
    "args": args,
    "env": {str(k): str(v) for k, v in os.environ.items()},
    "time": time.time(),
}
fd = os.open(control["log"], os.O_WRONLY | os.O_CREAT | os.O_APPEND, 0o600)
try:
    os.write(fd, (json.dumps(entry, sort_keys=True) + "\n").encode("utf-8"))
finally:
    os.close(fd)

mode = control.get("mode", "normal")
if mode == "exit":
    sys.exit(7)
if mode == "hang":
    while True:
        time.sleep(10)

if mode != "normal":
    sys.stderr.write("unsupported mock mode\n")
    sys.exit(64)

try:
    epos = args.index("-e")
    eval_arg = args[epos + 1]
except (ValueError, IndexError):
    sys.stderr.write("mock docker: missing -e argument\n")
    sys.exit(64)

match = re.fullmatch(
    r"eval\(Buffer\.from\('([A-Za-z0-9+/=]+)','base64'\)\.toString\('utf8'\)\)",
    eval_arg,
)
if not match:
    sys.stderr.write("mock docker: unexpected eval argument shape\n")
    sys.exit(65)

source = base64.b64decode(match.group(1)).decode("utf-8")
needle = "net.connect(4096,'127.0.0.1')"
if needle not in source:
    sys.stderr.write("mock docker: fixed upstream destination missing from relay code\n")
    sys.exit(66)
source = source.replace(needle, "net.connect(%d,'127.0.0.1')" % int(control["upstreamPort"]))

node_path = control.get("nodePath", "/usr/local/bin/node")
os.execv(node_path, [node_path, "-e", source])
