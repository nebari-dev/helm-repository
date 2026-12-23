"""Cases for chart/tests/audit-collector.sh: OTLP requests made from the
format's test events and from cases the test events do not cover, the answer
expected for each, and the check of what the audit Loki stored.

  cases.py build FORMAT_FILE OUT_DIR [BASE_NS]
      Writes OUT_DIR/<n>.json, one OTLP/HTTP JSON request per case, and
      OUT_DIR/cases.json, and prints one line per case:
      n <TAB> app <TAB> expect <TAB> name
      where expect is "store", "refused" (the audit Loki answers 400) or the
      rule the collector must record. With BASE_NS, every time that is set is
      moved to BASE_NS plus a second per case, keeping its fraction, so that a
      real Loki takes it; without it, times are as written.

  cases.py compare OUT_DIR LOKI_JSON
      Checks a Loki query_range answer (categorize-labels encoding) against
      the cases: every case expected to be stored is there once per distinct
      body, under its app, with the body the collector writes and exactly the
      format's fields as structured metadata, and nothing else is there.
      Prints case names and field names on a mismatch, never a value.

  cases.py logcheck OUT_DIR LOG_FILE BASELINE_FILE
      Fails when the collector's log holds any text value of 8 characters or
      more that a case sent (as sent, or escaped as JSON writes it), other
      than one the collector already logs before any event (BASELINE_FILE,
      its log from start to ready, such as the word connector). Prints how
      many values it checked and found, and where a found one was sent,
      never a value.

Standard library only.
"""

import base64
import copy
import datetime
import hashlib
import json
import os
import sys

# The format's fields, in its order (time is the record's timestamp).
FIELDS = [
    "audit_version", "id", "action", "result", "outcome", "operation",
    "count", "bytes", "actor.kind", "actor.component", "actor.subject",
    "via.kind", "via.token_id", "object.kind", "object.id",
    "object.owner_subject", "source_ip",
]
INTEGERS = {"audit_version", "count", "bytes"}
OPTIONAL_TEXT = {
    "outcome", "operation", "actor.component", "actor.subject",
    "via.token_id", "object.id", "object.owner_subject", "source_ip",
}


def nanos(text):
    """RFC 3339 UTC time to Unix nanoseconds, exactly."""
    whole, _, frac = text.rstrip("Z").partition(".")
    t = datetime.datetime.strptime(whole, "%Y-%m-%dT%H:%M:%S")
    seconds = int(t.replace(tzinfo=datetime.timezone.utc).timestamp())
    return seconds * 10**9 + int((frac + "000000000")[:9])


def any_value(field, v):
    if field in INTEGERS and isinstance(v, int) and not isinstance(v, bool):
        return {"intValue": str(v)}
    return {"stringValue": v}


class Case:
    def __init__(self, name, event, expect, app="tapas"):
        self.name = name
        self.app = app
        self.expect = expect
        # time_ns: None when absent. attrs: [key, AnyValue] in sending order.
        self.time_ns = nanos(event["time"]) if "time" in event else None
        self.attrs = [["audit." + f, any_value(f, event[f])] for f in FIELDS if f in event]
        self.body = None
        self.resource = []
        self.scope = None
        self.extra_record = {}
        self.same_time_as = None
        # [resource, scope] within a batch request; None for a case sent alone.
        self.batch = None

    def get(self, key):
        return [v for k, v in self.attrs if k == key]

    def put(self, key, value):
        """Replace every value of key with one, or add it."""
        self.attrs = [a for a in self.attrs if a[0] != key] + [[key, value]]

    def add(self, key, value):
        self.attrs.append([key, value])

    def drop(self, key):
        self.attrs = [a for a in self.attrs if a[0] != key]

    def request(self):
        record = {"attributes": [{"key": k, "value": v} for k, v in self.attrs]}
        if self.time_ns is not None:
            record["timeUnixNano"] = str(self.time_ns)
        if self.body is not None:
            record["body"] = {"stringValue": self.body}
        record.update(self.extra_record)
        scope_logs = {"logRecords": [record]}
        if self.scope:
            scope_logs["scope"] = self.scope
        resource_logs = {"scopeLogs": [scope_logs]}
        if self.resource:
            resource_logs["resource"] = {"attributes": self.resource}
        return {"resourceLogs": [resource_logs]}

    def kept(self):
        """The fields the collector keeps, as {field: text}, for a stored case."""
        out = {}
        for f in FIELDS:
            values = self.get("audit." + f)
            if not values:
                continue
            v = values[0]
            text = v["intValue"] if "intValue" in v else v["stringValue"]
            if f in OPTIONAL_TEXT and text == "":
                continue
            out[f] = text
        return out

    def stored_body(self):
        """The body the collector writes: the id, a space, and the SHA-256 of
        app, the time and the fields in the format's order, joined with |,
        an absent field written <nil>."""
        kept = self.kept()
        parts = [self.app, str(self.time_ns)] + [kept.get(f, "<nil>") for f in FIELDS]
        return kept["id"] + " " + hashlib.sha256("|".join(parts).encode()).hexdigest()


def build(format_file, base_ns):
    with open(format_file) as fh:
        tests = json.load(fh)
    cases = []
    for t in tests:
        expect = "store" if t["valid"] else t["rule"]
        cases.append(Case("format: " + t["name"], t["event"], expect))

    required = next(t["event"] for t in tests if t["name"] == "only the required fields")
    n = [0]

    def variant(name, expect, change, marked=True, app="tapas"):
        n[0] += 1
        c = Case(name, copy.deepcopy(required), expect, app=app)
        if marked:
            # Values a log must never show: valid, so the event's own rule decides.
            c.put("audit.id", {"stringValue": "mk-id-%03d" % n[0]})
            c.put("audit.actor.subject", {"stringValue": "mk-subject-%03d" % n[0]})
            c.put("audit.object.id", {"stringValue": "mk-object-%03d" % n[0]})
        change(c)
        cases.append(c)
        return c

    s = lambda v: {"stringValue": v}
    i = lambda v: {"intValue": str(v)}
    d = lambda v: {"doubleValue": v}
    b = lambda v: {"boolValue": v}
    lst = lambda *v: {"arrayValue": {"values": list(v)}}
    kv = lambda k, v: {"kvlistValue": {"values": [{"key": k, "value": v}]}}

    # Values of the wrong type break the field's own rule (the format's Rules).
    wrong = [
        ("audit_version as the text 1", "audit.audit_version", s("1"), "audit_version.value"),
        ("audit_version as the double 1.0", "audit.audit_version", d(1.0), "audit_version.value"),
        ("audit_version as a boolean", "audit.audit_version", b(True), "audit_version.value"),
        ("audit_version as a list", "audit.audit_version", lst(i(1)), "audit_version.value"),
        ("count as text", "audit.count", s("5"), "count.range"),
        ("count with a decimal point", "audit.count", d(5.0), "count.range"),
        ("count as a boolean", "audit.count", b(True), "count.range"),
        ("count as a list", "audit.count", lst(i(5)), "count.range"),
        ("bytes as text", "audit.bytes", s("5"), "bytes.range"),
        ("bytes with a decimal point", "audit.bytes", d(5.5), "bytes.range"),
        ("a number in id", "audit.id", i(5), "id.pattern"),
        ("bytes in id", "audit.id", {"bytesValue": base64.b64encode(b"mk-bytes").decode()}, "id.pattern"),
        ("a number in action", "audit.action", i(5), "action.pattern"),
        ("a number in result", "audit.result", i(1), "result.value"),
        ("a boolean in outcome", "audit.outcome", b(True), "outcome.pattern"),
        ("a number in operation", "audit.operation", i(5), "operation.pattern"),
        ("a list in actor.kind", "audit.actor.kind", lst(s("person")), "actor.kind.value"),
        ("a list in actor.subject", "audit.actor.subject", lst(s("mk-list-subject")), "actor.subject.pattern"),
        ("a number in via.kind", "audit.via.kind", i(1), "via.kind.value"),
        ("a map in via.token_id", "audit.via.token_id", kv("k", s("mk-map-token")), "via.token_id.pattern"),
        ("a number in object.kind", "audit.object.kind", i(5), "object.kind.pattern"),
        ("a number in object.id", "audit.object.id", i(5), "object.id.pattern"),
        ("a double in object.owner_subject", "audit.object.owner_subject", d(1.5), "object.owner_subject.pattern"),
        ("a number in source_ip", "audit.source_ip", i(3221225985), "source_ip.address"),
    ]
    for name, key, value, rule in wrong:
        variant("type: " + name, rule, lambda c, k=key, v=value: c.put(k, v))
    variant("type: a number in actor.component of a system actor", "actor.component.pattern",
            lambda c: (c.put("audit.actor.kind", s("system")), c.put("audit.actor.component", i(5))))

    # The IP addresses the spike's pattern let through (Task 18's review).
    variant("ip: 192.0.2.256", "source_ip.address", lambda c: c.put("audit.source_ip", s("192.0.2.256")))
    variant("ip: 192.0.2.010", "source_ip.address", lambda c: c.put("audit.source_ip", s("192.0.2.010")))
    variant("ip: 192.0.2.10 is stored", "store", lambda c: c.put("audit.source_ip", s("192.0.2.10")))

    # An attribute given twice is two values, which breaks the field's own
    # rule as a list does, whatever the two values are and in either order.
    def twice(key, first, second):
        def change(c):
            c.drop(key)
            c.add(key, first)
            c.add(key, second)
        return change
    variant("twice: id, the same value", "id.pattern", twice("audit.id", s("mk-twice-1"), s("mk-twice-1")), marked=False)
    variant("twice: object.kind, the second bad", "object.kind.pattern", twice("audit.object.kind", s("app"), s("BAD")))
    variant("twice: object.kind, the first bad", "object.kind.pattern", twice("audit.object.kind", s("BAD"), s("app")))
    variant("twice: outcome, both good", "outcome.pattern", twice("audit.outcome", s("ok"), s("ok")))
    variant("twice: count", "count.range", twice("audit.count", i(1), i(2)))
    variant("twice: audit_version", "audit_version.value", twice("audit.audit_version", i(1), i(1)))
    variant("twice: actor.kind, a component on a person", "actor.kind.value",
            lambda c: (twice("audit.actor.kind", s("person"), s("system"))(c), c.put("audit.actor.component", s("cli"))))

    # Empty optional text counts as absent: stored, and with the same body as
    # the event without it, so Loki keeps one entry for the two.
    without = variant("empty: the event without optional fields", "store", lambda c: None)

    def empties(c):
        c.put("audit.id", without.get("audit.id")[0])
        for f in sorted(OPTIONAL_TEXT):
            c.put("audit." + f, s(""))
    variant("empty: the same event with every optional text field empty", "store", empties,
            marked=False).same_time_as = without
    variant("empty: an empty actor.component on a person", "store",
            lambda c: c.put("audit.actor.component", s("")))
    variant("empty: an empty required field still breaks its rule", "object.kind.pattern",
            lambda c: c.put("audit.object.kind", s("")))

    # What the sender says beyond the fields is not kept.
    def extras(c):
        c.add("audit.extra", s("mk-extra-attribute"))
        c.add("other.key", s("mk-other-attribute"))
        c.add("app", s("mk-sent-app"))
        c.add("audit.app", s("mk-sent-audit-app"))
        c.add("audit.time", s("mk-sent-time"))
        c.resource = [{"key": "app", "value": s("mk-resource-app")},
                      {"key": "service.name", "value": s("mk-service-name")},
                      {"key": "k8s.namespace.name", "value": s("mk-namespace")}]
        c.scope = {"name": "mk-scope-name", "version": "mk-scope-version",
                   "attributes": [{"key": "scope.key", "value": s("mk-scope-attr")}]}
        c.body = "mk-a body the sender chose"
        c.extra_record = {"severityText": "mk-severity", "severityNumber": 9,
                          "traceId": "5b8efff798038103d269b633813fc60c",
                          "spanId": "eee19b7ec3c1b174", "flags": 1,
                          "observedTimeUnixNano": "1797413400000000000",
                          "droppedAttributesCount": 3}
    variant("extras: unknown attributes, a sent app, a body and the record's other parts", "store", extras)

    # app is a constant of the port: an event on the other source's port is
    # stored under that source's name, whatever it carries.
    def as_tapas(c):
        c.add("app", s("tapas"))
        c.resource = [{"key": "app", "value": s("tapas")}]
    variant("port: an event on the other source's port", "store", as_tapas, app="other")

    # One request with several records, across two resources and three
    # scopes, valid and rejected mixed: the sender gets 2xx for the request,
    # the valid ones are stored and each reject is counted under its rule.
    batch = [
        ("batch: valid, first resource, first scope", "store", lambda c: None, [0, 0]),
        ("batch: bad action, first resource, first scope", "action.pattern",
         lambda c: c.put("audit.action", s("BAD")), [0, 0]),
        ("batch: valid, first resource, second scope", "store",
         lambda c: c.put("audit.outcome", s("ok")), [0, 1]),
        ("batch: negative count, second resource", "count.range",
         lambda c: c.put("audit.count", i(-1)), [1, 0]),
        ("batch: valid, second resource", "store",
         lambda c: c.put("audit.count", i(3)), [1, 0]),
        ("batch: audit_version 1.0, second resource", "audit_version.value",
         lambda c: c.put("audit.audit_version", d(1.0)), [1, 0]),
        ("batch: valid, second resource, last", "store",
         lambda c: c.put("audit.result", s("refused")), [1, 0]),
    ]
    for name, expect, change, where in batch:
        variant(name, expect, change).batch = where

    if base_ns is not None:
        for k, c in enumerate(cases):
            if c.time_ns:
                c.time_ns = base_ns + k * 10**9 + c.time_ns % 10**9
        for c in cases:
            if c.same_time_as is not None:
                c.time_ns = c.same_time_as.time_ns

        # Only against a real Loki: what Loki keeps and refuses.
        original = next(c for c in cases if c.name == "format: a person in a browser session")
        again = copy.deepcopy(original)
        again.name = "loki: the same event again"
        again.body = "mk-another body the sender chose"
        cases.append(again)
        changed = copy.deepcopy(original)
        changed.name = "loki: the same id and time with one field changed"
        changed.put("audit.outcome", s("changed"))
        cases.append(changed)
        n[0] += 1
        old = Case("loki: an event older than the audit Loki keeps", copy.deepcopy(required), "refused")
        old.put("audit.id", s("mk-id-old"))
        old.put("audit.actor.subject", s("mk-subject-old"))
        old.put("audit.object.id", s("mk-object-old"))
        old.time_ns = base_ns - 400 * 86400 * 10**9
        cases.append(old)
    return cases


def batch_request(members):
    """One request holding the members' records, grouped by [resource, scope]."""
    resources = {}
    for c in members:
        r, sc = c.batch
        record = c.request()["resourceLogs"][0]["scopeLogs"][0]["logRecords"][0]
        resources.setdefault(r, {}).setdefault(sc, []).append(record)
    out = []
    for r in sorted(resources):
        scopes = [{"scope": {"name": "mk-batch-scope-%d-%d" % (r, sc)}, "logRecords": recs}
                  for sc, recs in sorted(resources[r].items())]
        out.append({"resource": {"attributes": [
            {"key": "service.name", "value": {"stringValue": "mk-batch-resource-%d" % r}}]},
            "scopeLogs": scopes})
    return {"resourceLogs": out}


def cmd_build(format_file, out_dir, base=None):
    cases = build(format_file, int(base) if base else None)
    meta = []
    members = []
    for k, c in enumerate(cases, 1):
        entry = {"n": "%03d" % k, "name": c.name, "app": c.app, "expect": c.expect}
        if c.expect == "store":
            entry["time"] = str(c.time_ns)
            entry["body"] = c.stored_body()
            entry["metadata"] = {"audit_" + f.replace(".", "_"): v for f, v in c.kept().items()}
            entry["attributes"] = sorted("audit." + f for f in c.kept())
        if c.batch is not None:
            entry["batch"] = True
            members.append(c)
        else:
            with open(os.path.join(out_dir, "%03d.json" % k), "w") as fh:
                json.dump(c.request(), fh)
            print("%03d\t%s\t%s\t%s" % (k, c.app, c.expect, c.name))
        meta.append(entry)
    if members:
        k = len(cases) + 1
        with open(os.path.join(out_dir, "%03d.json" % k), "w") as fh:
            json.dump(batch_request(members), fh)
        name = "batch: %d records in one request" % len(members)
        meta.append({"n": "%03d" % k, "name": name, "app": "tapas", "expect": "batch",
                     "members": [m["n"] for m in meta if m.get("batch")]})
        print("%03d\t%s\t%s\t%s" % (k, "tapas", "batch", name))
    with open(os.path.join(out_dir, "cases.json"), "w") as fh:
        json.dump(meta, fh)


def cmd_compare(out_dir, loki_json):
    with open(os.path.join(out_dir, "cases.json")) as fh:
        meta = json.load(fh)
    with open(loki_json) as fh:
        answer = json.load(fh)
    want = {}
    for m in meta:
        if m["expect"] != "store":
            continue
        key = (m["app"], m["time"], m["body"])
        want.setdefault(key, []).append(m)
    got = {}
    problems = []
    for stream in answer["data"]["result"]:
        labels = stream.get("stream", {})
        if sorted(labels) != ["app"]:
            problems.append("a stream has labels other than app: %s" % sorted(labels))
        for value in stream["values"]:
            ts, line = value[0], value[1]
            extra = value[2] if len(value) > 2 else {}
            md = extra.get("structuredMetadata", {})
            parsed = extra.get("parsed", {})
            if parsed:
                problems.append("an entry has parsed labels: %s" % sorted(parsed))
            key = (labels.get("app"), ts, line)
            got.setdefault(key, []).append(md)
    for key, cases in want.items():
        names = ", ".join(sorted({m["name"] for m in cases}))
        entries = got.get(key, [])
        if len(entries) != 1:
            problems.append("%s: %d entries with its app, time and body, expected 1" % (names, len(entries)))
            continue
        md = entries[0]
        for m in cases:
            if sorted(md) != sorted(m["metadata"]):
                missing = sorted(set(m["metadata"]) - set(md))
                extra = sorted(set(md) - set(m["metadata"]))
                problems.append("%s: structured metadata keys differ: missing %s, extra %s" % (m["name"], missing, extra))
            elif any(md[k] != m["metadata"][k] for k in md):
                problems.append("%s: structured metadata values differ in %s" % (
                    m["name"], sorted(k for k in md if md[k] != m["metadata"][k])))
    for key in got:
        if key not in want:
            problems.append("an entry under app %s matches no case expected to be stored" % key[0])
    for p in problems:
        print(p)
    print("%d entries stored, %d expected" % (sum(len(v) for v in got.values()), len(want)))
    sys.exit(1 if problems else 0)


def cmd_logcheck(out_dir, log_file, baseline_file):
    seen = {}
    for name in sorted(os.listdir(out_dir)):
        if not name[0].isdigit():
            continue
        with open(os.path.join(out_dir, name)) as fh:
            walk(json.load(fh), seen, name.split(".")[0], "")
    log = read_log(log_file)
    baseline = read_log(baseline_file)
    found = skipped = 0
    for v, where in seen.items():
        forms = {v, json.dumps(v)[1:-1], json.dumps(v, ensure_ascii=False)[1:-1]}
        if any(f in baseline for f in forms):
            # A word the collector logs on its own, before any event.
            skipped += 1
            continue
        if any(f in log for f in forms):
            found += 1
            print("in the log: the value of %s" % where)
    print("%d values checked, %d found in the collector's log (%d skipped: the collector logs them before any event)" % (
        len(seen) - skipped, found, skipped))
    sys.exit(1 if found or not seen else 0)


def read_log(path):
    """The log's text, without the stack traces of its JSON lines: those are
    Go code locations, such as connector/routingconnector, never a value."""
    lines = []
    with open(path, encoding="utf-8", errors="replace") as fh:
        for line in fh:
            try:
                entry = json.loads(line)
            except ValueError:
                lines.append(line)
                continue
            if isinstance(entry, dict):
                entry.pop("stacktrace", None)
            lines.append(json.dumps(entry, ensure_ascii=False))
    return "\n".join(lines)


def walk(node, seen, case, where):
    """Collects text values of 8 characters or more, each with the first case
    and attribute that sends it."""
    if isinstance(node, dict):
        if isinstance(node.get("key"), str):
            where = "attribute " + node["key"]
        for k, v in node.items():
            if k in ("stringValue", "name", "version") and isinstance(v, str) and len(v) >= 8:
                seen.setdefault(v, "case %s, %s" % (case, where or k))
            walk(v, seen, case, where)
    elif isinstance(node, list):
        for v in node:
            walk(v, seen, case, where)


if __name__ == "__main__":
    cmd, args = sys.argv[1], sys.argv[2:]
    {"build": cmd_build, "compare": cmd_compare, "logcheck": cmd_logcheck}[cmd](*args)
