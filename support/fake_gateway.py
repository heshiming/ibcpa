#!/usr/bin/env python3
"""A stand-in for the gateway, so state transitions can be driven off host.

Dev only, and never in the image. Serves the five endpoints the maintenance
cycle calls from a scripted scenario, plus a small control API, so a silent
drop-off, a 503 from IB's edge, a competing session, an expiry that is about to
pass, and a gateway that stops answering are all reproducible without
credentials, a JVM, docker, or sudo.

    usage: fake_gateway.py PORT SCENARIO [SCENARIO_DIR]

A scenario is a timeline of steps plus rules. The timeline advances one step
every `GET /v1/api/iserver/auth/status` call, and the last step lasts forever,
so a case is decided by how many polls it takes rather than by wall clock. Each
step carries the response for any endpoint it cares about; anything it leaves
out keeps answering with what it answered before, which is what lets a step say
only "the session dropped".

    { "steps": [ { "ticks": 3, "status": [200, {"authenticated": true}] },
                 { "code": 503 } ],
      "rules": [ { "on": "reauthenticate", "answer": [200, {"status": true}],
                   "set": { "status": [200, {"authenticated": true}] } } ] }

`code` answers every endpoint with that status, `hang` never replies (so curl's
--max-time fires), `close` drops the connection without a response, which is how
a wedged JVM looks to curl, and `ticks` is how many polls a step lasts. A rule
answers one endpoint and rewrites the table, which is how a revival or a logout
can have a consequence: the timeline cannot, because it only ever moves forward.
"""

import http.server
import json
import os
import sys
import threading
import time
import urllib.parse

# What an endpoint answers before any scenario says otherwise. Defaults are a
# ready session with plenty of lifetime left, so a scenario only has to describe
# the thing that is going wrong.
DEFAULTS = {
    "status": (200, {"authenticated": True, "connected": True,
                     "competing": False, "userInfo": {"username": "devuser"}}),
    "tickle": (200, {"status": "success", "session": "s1", "ssoExpires": 2700000,
                     "tier": "IBKR Pro", "affiliateId": ""}),
    "validate": (200, {"RESULT": "success", "AUTH": {"USERID": "devuser", "APP": "ibgateway"}}),
    "logout": (200, {"status": True}),
    "reauthenticate": (401, {"error": {"code": "NOT_LOGGED_IN"}}),
}

ENDPOINTS = (
    ("GET", "/v1/api/iserver/auth/status", "status"),
    ("POST", "/v1/api/tickle", "tickle"),
    ("GET", "/v1/portal/sso/validate", "validate"),
    ("POST", "/v1/api/logout", "logout"),
    ("POST", "/v1/portal/iserver/reauthenticate", "reauthenticate"),
)

# Long enough that curl's --max-time always wins, short enough that a case that
# left a thread behind does not hold the port for an hour.
HANG_SECONDS = float(os.environ.get("FAKE_HANG_SECONDS", "120"))


def endpoint_of(method, path):
    for endpoint_method, prefix, name in ENDPOINTS:
        if method == endpoint_method and path.startswith(prefix):
            return name
    return None


def normalize(response):
    """Accept [code, body] with the body as an object or a string."""
    code = 200
    body = None
    if isinstance(response, (list, tuple)):
        if len(response) > 0 and response[0] is not None:
            code = int(response[0])
        if len(response) > 1:
            body = response[1]
    else:
        body = response
    if body is None:
        payload = b""
    elif isinstance(body, (dict, list)):
        payload = (json.dumps(body) + "\n").encode()
    else:
        payload = str(body).encode()
    return code, payload


class Gate:
    """The scenario as state: a timeline, the rules, and what each endpoint answers."""

    def __init__(self, doc):
        self.name = doc.get("name", "unnamed")
        self.steps = doc.get("steps", [])
        self.rules = dict((rule["on"], rule) for rule in doc.get("rules", []))
        self.table = dict((name, normalize(response))
                          for name, response in DEFAULTS.items())
        self.tick = 0
        self.applied = -1
        self.hits = {}

    def step_index(self):
        if not self.steps:
            return -1
        elapsed = self.tick
        for index, step in enumerate(self.steps):
            span = int(step.get("ticks", 1))
            if elapsed < span:
                return index
            elapsed -= span
        return len(self.steps) - 1

    def current(self):
        index = self.step_index()
        return self.steps[index] if index >= 0 else {}

    def advance(self):
        """Apply the step that is now current, once per step."""
        index = self.step_index()
        if index != self.applied:
            self.applied = index
            step = self.steps[index]
            for name in DEFAULTS:
                if name in step:
                    self.table[name] = normalize(step[name])

    def hit(self, name):
        self.hits[name] = self.hits.get(name, 0) + 1

    def call(self, name):
        """Serve one scripted endpoint, honoring the step's transport keys."""
        step = self.current()
        self.hit(name)
        if step.get("hang"):
            time.sleep(HANG_SECONDS)
            return "close", None, None
        if step.get("close"):
            return "close", None, None
        if step.get("code") is not None:
            return "response", normalize([step["code"], ""]), None
        rule = self.rules.get(name)
        if rule is not None:
            if rule.get("once"):
                self.rules.pop(name)
            for target, response in (rule.get("set") or {}).items():
                self.table[target] = normalize(response)
            if "answer" in rule:
                return "response", normalize(rule["answer"]), rule
        return "response", self.table[name], rule


class Handler(http.server.BaseHTTPRequestHandler):
    gate = None
    directory = None

    def do_GET(self):
        self.serve("GET")

    def do_POST(self):
        self.serve("POST")

    def parsed(self):
        parts = urllib.parse.urlsplit(self.path)
        return parts.path, urllib.parse.parse_qs(parts.query)

    def serve(self, method):
        path, query = self.parsed()
        if path.startswith("/__ctl/"):
            self.control(method, path, query)
            return
        name = endpoint_of(method, path)
        if name is None:
            self.respond(404, {"error": "not in the scenario: %s %s" % (method, path)})
            return
        if method == "POST":
            self.drain_body()
        gate = self.gate
        with self.lock:
            if name == "status":
                gate.advance()
            kind, payload, _ = gate.call(name)
            tick = gate.tick
            if name == "status":
                gate.tick += 1
        if kind == "close":
            self.close_connection = True
            return
        code, body = payload
        self.respond(code, body)

    def control(self, method, path, query):
        if path == "/__ctl/tick":
            gate = self.gate
            with self.lock:
                self.respond(200, {"scenario": gate.name, "tick": gate.tick,
                                   "step": gate.step_index(), "hits": gate.hits})
            return
        if path == "/__ctl/scenario" and method == "POST":
            name = (query.get("name") or [""])[0]
            try:
                self.server.load(name, self.directory)
            except Exception as error:            # noqa: BLE001 - report, never traceback a dev tool
                self.respond(500, {"error": str(error)})
                return
            self.respond(200, {"loaded": name})
            return
        self.respond(404, {"error": "no such control: %s" % path})

    def drain_body(self):
        length = int(self.headers.get("Content-Length") or 0)
        if length > 0:
            self.rfile.read(length)

    def respond(self, code, body):
        if isinstance(body, (dict, list)):
            body = json.dumps(body) + "\n"
        if isinstance(body, str):
            body = body.encode()
        self.send_response(code)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(body or b"")))
        self.end_headers()
        if body:
            self.wfile.write(body)

    def log_message(self, fmt, *args):
        sys.stderr.write("%s %s\n" % (self.gate.name, fmt % args))
        sys.stderr.flush()


class Server(http.server.ThreadingHTTPServer):
    daemon_threads = True
    allow_reuse_address = True

    def __init__(self, port, scenario, directory):
        http.server.ThreadingHTTPServer.__init__(self, ("127.0.0.1", port), Handler)
        self.lock = threading.Lock()
        Handler.lock = self.lock
        self.directory = directory
        Handler.directory = directory
        self.load(scenario, directory)

    def load(self, name, directory):
        path = name if os.path.isfile(name) else os.path.join(directory, name + ".json")
        with open(path) as handle:
            doc = json.load(handle)
        with self.lock:
            Handler.gate = Gate(doc)
            self.gate = Handler.gate
        sys.stderr.write("loaded scenario %s from %s\n" % (doc.get("name"), path))
        sys.stderr.flush()


def main(argv):
    if len(argv) < 3:
        sys.stderr.write("usage: fake_gateway.py PORT SCENARIO [SCENARIO_DIR]\n")
        return 2
    port = int(argv[1])
    scenario = argv[2]
    directory = argv[3] if len(argv) > 3 else os.path.dirname(os.path.abspath(__file__))
    server = Server(port, scenario, directory)
    sys.stderr.write("listening on 127.0.0.1:%d\n" % port)
    sys.stderr.flush()
    try:
        server.serve_forever()
    except KeyboardInterrupt:
        pass
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
