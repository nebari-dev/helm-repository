"""Keycloak lines for chart/tests/audit-keycloak.sh: the node's log lines to
write, the events the audit Loki must then hold, and the checks that nothing
personal is stored or logged.

  keycloak.py plan LINES_FILE OUT_PREFIX BASE_NS [N,N,...]
      Takes the Keycloak lines of LINES_FILE (all, or the ones numbered N,
      counted from 1) and writes OUT_PREFIX.cri, one container log line each
      (containerd's format, stream stdout, the time BASE_NS plus a millisecond
      per line), and OUT_PREFIX.json, what each must give. Prints how many
      lines it planned and how many must be stored.

  keycloak.py compare APP LOKI_JSON PLAN_JSON...
      Checks a Loki query_range answer (categorize-labels encoding) against
      the plans: every line planned "store" is there once, under APP, with
      the body the reader writes and exactly its fields as structured
      metadata, and nothing else is there. A plan whose name ends in
      .dropped.json is expected not to be stored. Prints line numbers and
      field names on a mismatch, never a value.

  keycloak.py markers LINES_FILE FILE...
      Fails when any FILE holds a marker of LINES_FILE (a word containing
      zx81, in any case). Prints how many markers it looked for.

  keycloak.py logcheck LOG_FILE BASELINE_FILE PLAN_JSON...
      Fails when the reader's log holds a field value of 8 characters or
      more that a planned event stores, other than one it logs before any
      line (BASELINE_FILE). Prints where a found one was planned, never a
      value.

Standard library only.
"""

import hashlib
import json
import os
import re
import sys
import time

sys.dont_write_bytecode = True
sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from cases import FIELDS, read_log  # noqa: E402

# What every stored Keycloak event has besides its own fields (an expectation
# may name another value, as an admin event does for via.kind).
CONSTANT = {"audit_version": "1", "actor.kind": "person", "via.kind": "session"}
MARKER = re.compile(r"[^\s\"',=]*zx81[^\s\"',=]*", re.IGNORECASE)


def read_lines(path):
    """[(number, expect, line)], numbered from 1 in file order."""
    out = []
    expect = None
    with open(path, encoding="utf-8") as fh:
        for raw in fh:
            raw = raw.rstrip("\n")
            if raw.startswith("#= "):
                if expect is not None:
                    sys.exit("%s: two expectations in a row" % path)
                expect = raw[3:]
                continue
            if raw.startswith("#"):
                continue
            if expect is None:
                sys.exit("%s: Keycloak line %d has no expectation" % (path, len(out) + 1))
            out.append((len(out) + 1, expect, raw))
            expect = None
    return out


def parse_expect(expect):
    kind, _, rest = expect.partition(" ")
    if kind == "store":
        fields = dict(CONSTANT)
        for pair in rest.split():
            k, _, v = pair.partition("=")
            if k not in FIELDS:
                sys.exit("unknown field in expectation: %s" % k)
            fields[k] = v
        return {"kind": "store", "fields": fields}
    if kind == "reject":
        return {"kind": "reject", "rule": rest}
    if kind == "ignore":
        return {"kind": "ignore"}
    sys.exit("unknown expectation: %s" % kind)


def event_id(time_ns, message):
    return hashlib.sha256(("%d %s" % (time_ns, message)).encode()).hexdigest()


def stored_body(app, time_ns, fields):
    """The body the reader writes, as cases.Case.stored_body does."""
    parts = [app, str(time_ns)] + [fields.get(f, "<nil>") for f in FIELDS]
    return fields["id"] + " " + hashlib.sha256("|".join(parts).encode()).hexdigest()


def cmd_plan(lines_file, out_prefix, base_ns, select=None):
    lines = read_lines(lines_file)
    if select:
        wanted = [int(n) for n in select.split(",")]
        lines = [lines[n - 1] for n in wanted]
    base = int(base_ns)
    plan = []
    with open(out_prefix + ".cri", "w", encoding="utf-8") as cri:
        for k, (n, expect, message) in enumerate(lines):
            time_ns = base + k * 10**6
            secs, frac = divmod(time_ns, 10**9)
            stamp = time.strftime("%Y-%m-%dT%H:%M:%S", time.gmtime(secs)) + ".%09dZ" % frac
            cri.write("%s stdout F %s\n" % (stamp, message))
            entry = {"n": n, "time": time_ns, "expect": parse_expect(expect)}
            if entry["expect"]["kind"] == "store":
                entry["expect"]["fields"]["id"] = event_id(time_ns, message)
            plan.append(entry)
    with open(out_prefix + ".json", "w") as fh:
        json.dump(plan, fh)
    print("%d lines planned, %d to be stored" % (len(plan), sum(1 for p in plan if p["expect"]["kind"] == "store")))


def cmd_compare(app, loki_json, *plans):
    want = {}
    for path in plans:
        with open(path) as fh:
            plan = json.load(fh)
        if path.endswith(".dropped.json"):
            continue
        for p in plan:
            if p["expect"]["kind"] != "store":
                continue
            fields = p["expect"]["fields"]
            key = (app, str(p["time"]), stored_body(app, p["time"], fields))
            want[key] = (p["n"], {"audit_" + f.replace(".", "_"): v for f, v in fields.items()})
    with open(loki_json) as fh:
        answer = json.load(fh)
    got = {}
    problems = []
    for stream in answer["data"]["result"]:
        labels = stream.get("stream", {})
        if sorted(labels) != ["app"]:
            problems.append("a stream has labels other than app: %s" % sorted(labels))
        if labels.get("app") != app:
            continue
        for value in stream["values"]:
            md = (value[2] if len(value) > 2 else {}).get("structuredMetadata", {})
            got.setdefault((labels.get("app"), value[0], value[1]), []).append(md)
    for key, (n, metadata) in want.items():
        entries = got.get(key, [])
        if len(entries) != 1:
            problems.append("line %d: %d entries with its time and body, expected 1" % (n, len(entries)))
            continue
        md = entries[0]
        if sorted(md) != sorted(metadata):
            problems.append("line %d: structured metadata keys differ: missing %s, extra %s" % (
                n, sorted(set(metadata) - set(md)), sorted(set(md) - set(metadata))))
        elif any(md[k] != metadata[k] for k in md):
            problems.append("line %d: structured metadata values differ in %s" % (
                n, sorted(k for k in md if md[k] != metadata[k])))
    extra = [k for k in got if k not in want]
    if extra:
        problems.append("%d entries under app %s match no line planned to be stored" % (len(extra), app))
    for p in problems:
        print(p)
    print("%d entries stored under %s, %d expected" % (sum(len(v) for v in got.values()), app, len(want)))
    sys.exit(1 if problems else 0)


def cmd_markers(lines_file, *files):
    markers = set()
    for _, _, line in read_lines(lines_file):
        markers.update(m.lower() for m in MARKER.findall(line))
    if not markers:
        sys.exit("no markers found in %s" % lines_file)
    found = 0
    for path in files:
        with open(path, encoding="utf-8", errors="replace") as fh:
            text = fh.read().lower()
        if "zx81" in text:
            found += 1
            print("a marker is in %s" % os.path.basename(path))
    print("%d markers looked for in %d files, found in %d" % (len(markers), len(files), found))
    sys.exit(1 if found else 0)


def cmd_logcheck(log_file, baseline_file, *plans):
    values = {}
    for path in plans:
        with open(path) as fh:
            for p in json.load(fh):
                if p["expect"]["kind"] != "store":
                    continue
                for f, v in p["expect"]["fields"].items():
                    if len(v) >= 8:
                        values.setdefault(v, "line %d, %s" % (p["n"], f))
    log = read_log(log_file)
    baseline = read_log(baseline_file)
    found = skipped = 0
    for v, where in values.items():
        if v in baseline:
            skipped += 1
            continue
        if v in log:
            found += 1
            print("in the log: the value of %s" % where)
    print("%d values checked, %d found in the reader's log (%d skipped: logged before any line)" % (
        len(values) - skipped, found, skipped))
    sys.exit(1 if found or not values else 0)


if __name__ == "__main__":
    cmd, args = sys.argv[1], sys.argv[2:]
    {"plan": cmd_plan, "compare": cmd_compare, "markers": cmd_markers, "logcheck": cmd_logcheck}[cmd](*args)
