# Audit collector test data

`format-v1.json` is a copy of the audit event format's test events, from
nebari-dev/tapas commit `dff22d73` (`internal/audit/testdata/format-v1.json`),
unchanged. `chart/tests/audit-collector.sh` posts every one of them to the
audit collector and expects the file's answer.

sha256: `1d8efafa7492fc2712f448cc3a27360871b536f1a83cef3ab67a258e180b904d`

The script refuses to run when the copy's hash is not the one above. To take a
newer version of the test events, copy the file from Tapas, put its commit and
its hash here, and run the script.

The other files serve the script: `cases.py` makes the OTLP requests and checks
what the audit Loki stored, and `loki-standin.py` answers in the audit Loki's
place with a status the script sets, and reports the attribute keys of the records
it got (never their values).

`keycloak-lines.txt` is Keycloak 26.8.1's console log with made-up people, each
line with what the Keycloak reader (not the collector: a DaemonSet of its own,
`templates/audit/keycloak-reader.yaml`) must make of it; its header says how it
was captured. `chart/tests/audit-keycloak.sh` writes those lines to a node
folder and runs the rendered reader on it, and `keycloak.py` plans them and
checks what the audit Loki stored and what the reader logged. It uses
`loki-standin.py` too, and Prometheus to evaluate the reader's stuck and
no-log alerts. It runs under bash 3.2 or later.
