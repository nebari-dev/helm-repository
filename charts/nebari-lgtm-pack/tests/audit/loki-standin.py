"""A stand-in for the audit Loki's OTLP endpoint, for chart/tests/audit-collector.sh
and chart/tests/audit-keycloak.sh.

POST /otlp/v1/logs answers the status last set with GET /control/<status>
(at start 200, or the environment variable STANDIN_STATUS) and counts the
requests. GET /control/once/<status> makes the next request alone get that
status. GET /control/count gives the count.
GET /control/records gives, for the last request, one entry per log record:
the keys of its attributes, and those whose value is empty (no type). It
keeps no value and logs nothing.
"""

import http.server
import json
import os

state = {"status": int(os.environ.get("STANDIN_STATUS", "200")), "once": None, "count": 0, "records": []}


def fields(buf):
    """The fields of one protobuf message: (number, wire type, value), where a
    length-delimited value is its bytes."""
    i = 0
    while i < len(buf):
        key, i = varint(buf, i)
        number, wire = key >> 3, key & 7
        if wire == 0:
            value, i = varint(buf, i)
        elif wire == 1:
            value, i = buf[i:i + 8], i + 8
        elif wire == 2:
            size, i = varint(buf, i)
            value, i = buf[i:i + size], i + size
        elif wire == 5:
            value, i = buf[i:i + 4], i + 4
        else:
            raise ValueError("wire type %d" % wire)
        yield number, wire, value


def varint(buf, i):
    out = shift = 0
    while True:
        b = buf[i]
        i += 1
        out |= (b & 0x7F) << shift
        shift += 7
        if not b & 0x80:
            return out, i


def records(body):
    """ExportLogsServiceRequest: resource_logs = 1, scope_logs = 2,
    log_records = 2, attributes = 6 (KeyValue: key = 1, value = 2)."""
    out = []
    for n1, _, rl in fields(body):
        if n1 != 1:
            continue
        for n2, _, sl in fields(rl):
            if n2 != 2:
                continue
            for n3, _, lr in fields(sl):
                if n3 != 2:
                    continue
                keys, empty = [], []
                for n4, _, kv in fields(lr):
                    if n4 != 6:
                        continue
                    key, value = "", b""
                    for n5, _, v in fields(kv):
                        if n5 == 1:
                            key = v.decode()
                        elif n5 == 2:
                            value = v
                    keys.append(key)
                    if not value:
                        empty.append(key)
                out.append({"keys": sorted(keys), "empty": sorted(empty)})
    return out


class Handler(http.server.BaseHTTPRequestHandler):
    def log_message(self, *args):
        pass

    def answer(self, status, text, kind="text/plain"):
        body = text.encode()
        self.send_response(status)
        self.send_header("Content-Type", kind)
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def do_GET(self):
        parts = self.path.strip("/").split("/")
        if len(parts) == 2 and parts[0] == "control":
            if parts[1] == "count":
                self.answer(200, str(state["count"]))
                return
            if parts[1] == "records":
                self.answer(200, json.dumps(state["records"]), "application/json")
                return
            if parts[1].isdigit():
                state["status"] = int(parts[1])
                self.answer(200, "ok")
                return
        if len(parts) == 3 and parts[0] == "control" and parts[1] == "once" and parts[2].isdigit():
            state["once"] = int(parts[2])
            self.answer(200, "ok")
            return
        self.answer(404, "not found")

    def do_POST(self):
        length = int(self.headers.get("Content-Length", "0"))
        body = self.rfile.read(length)
        if self.path != "/otlp/v1/logs":
            self.answer(404, "not found")
            return
        state["count"] += 1
        state["records"] = records(body)
        status = state["status"]
        if state["once"] is not None:
            status, state["once"] = state["once"], None
        if status == 200:
            # An empty ExportLogsServiceResponse: full success.
            self.answer(200, "", "application/x-protobuf")
        else:
            self.answer(status, "stand-in answer %d" % status)


http.server.ThreadingHTTPServer(("0.0.0.0", 3100), Handler).serve_forever()
