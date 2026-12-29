#!/usr/bin/env python3
"""Write fixture WAF logs (Caddy access records, kubelet probes, Coraza audit records) with exactly
known counts, and the expected metric values, for validate-alloy-metrics.sh.
usage: validate-alloy-metrics-fixtures.py <logs dir> <truth.json>"""
import collections, copy, json, pathlib, random, re, sys

out_dir, truth_path = sys.argv[1:3]
random.seed(11)
BUCKETS = [0.005, 0.01, 0.025, 0.05, 0.1, 0.25, 0.5, 1, 2.5, 5, 10]
APPS = {"taskflow-frontend": "frontend.log", "taskflow-backend": "backend.log"}
ZONES = {"taskflow-frontend": ["general"], "taskflow-backend": ["api", "authentication"]}
RULE_IDS = ["930130", "942100", "913100", "920350", "949110"]
# The method is client controlled: everything outside the usual set must collapse to OTHER.
METHODS = ["GET"] * 60 + ["POST"] * 20 + ["PUT", "PATCH", "DELETE", "HEAD", "OPTIONS"] * 2 + ["PROPFIND", "XYZZY", "get", "CONNECT"]
USUAL = ("GET", "POST", "PUT", "PATCH", "DELETE", "HEAD", "OPTIONS")


def goq(text):
    """Go's %q for the printable text used here: Coraza quotes [data ...] and [uri ...] with it."""
    return '"' + text.replace("\\", "\\\\").replace('"', '\\"') + '"'


def go_json(obj):
    """encoding/json with HTML escaping, as Coraza's audit writer emits it: & < > become \\u0026 \\u003c \\u003e."""
    text = json.dumps(obj, separators=(",", ":"), ensure_ascii=False)
    return text.replace("&", "\\u0026").replace("<", "\\u003c").replace(">", "\\u003e")


def coraza_message(rule, title, data, uri):
    """The error_message Coraza builds for one matched rule (see writeDetails in coraza internal/corazarules)."""
    return (f'[client "192.0.2.1"] Coraza: Warning. {title} [file "@owasp_crs/REQUEST-942-APPLICATION-ATTACK-SQLI.conf"] [line "1"] '
            f'[id "{rule}"] [rev ""] [msg "{title}"] [data {goq(data)}] [severity "critical"] [ver "OWASP_CRS/4.25.0"] '
            '[maturity "0"] [accuracy "0"] [tag "attack-sqli"] [tag "paranoia-level/1"] [hostname ""]'
            + (f" [uri {goq(uri)}]" if uri is not None else "") + ' [unique_id "fixtureuniqueid"]')


requests, limited, audit, detections, rules = (collections.Counter() for _ in range(5))
hist = {app: {"count": 0, "sum": 0.0, "buckets": [0] * len(BUCKETS)} for app in APPS}
security = {}
spoofs = {}  # spoof fixture id -> the rule_id label Loki must carry ("" = none)
# Client-controlled header KEYS and values that mimic the audit needles. Coraza lowercases
# request header names into transaction.request.headers (before the top-level messages
# array), so "Messages: ..." becomes "messages":["..."] there. Only the top-level
# `},"messages":[{` array may count as a detection or supply a rule ID.
SPOOF_HEADERS = {
    "messages": ['[id "999001"] [msg "Injected rule"] [tag "paranoia-level/4"]'],
    "user-agent": ['x combined=999999999999 [id "999002"] [msg "spoofed"] [tag "paranoia-level/4"]'],
    "stopwatch": ["1 2; combined=999999999999"],
}

for app, filename in APPS.items():
    lines = []
    for i in range(6000):
        method = random.choice(METHODS)
        status = random.choices([200, 304, 401, 403, 404, 429, 500, 502], [70, 6, 3, 3, 8, 6, 2, 2])[0]
        zone = random.choice(ZONES[app]) if status == 429 and random.random() < 0.8 else ""
        duration = round(random.lognormvariate(-4.0, 1.2), 6)
        record = {
            "level": "info", "ts": 1.0 + i, "logger": "http.log.access.log0", "msg": "handled request",
            "request": {"client_ip": "203.0.113.%d" % random.randint(1, 250), "method": method,
                        "host": "www.jokelab.dev", "uri": random.choice(["/", "/api/v1/appointments?page=1", "/assets/a.js", "/.env", "/login"])},
            "duration": duration, "size": 10, "status": status, "client_ip": "203.0.113.9",
            # Caddy logs an unset log_append placeholder as null. Empty and missing
            # values are mixed in so none of the three shapes counts as a rejection.
            "rate_limit_zone": zone or random.choices([None, "", "missing"], [90, 5, 5])[0],
        }
        if record["rate_limit_zone"] == "missing":
            del record["rate_limit_zone"]
        lines.append(json.dumps(record, separators=(",", ":")))
        requests[(app, str(status), method if method in USUAL else "OTHER")] += 1
        if zone:
            limited[(app, zone)] += 1
        h = hist[app]
        h["count"] += 1
        h["sum"] += duration
        for j, bound in enumerate(BUCKETS):
            if duration <= bound:
                h["buckets"][j] += 1
    for _ in range(300):  # kubelet probes (marked by the probe handler's log_append) must not be counted
        lines.append(json.dumps({"level": "info", "msg": "handled request", "request": {"method": "GET", "uri": "/waf-healthz", "host": "10.0.0.1:8080"},
                                 "duration": 0.0001, "status": 200, "probe": "true"}, separators=(",", ":")))
    # /waf-healthz through the Gateway goes through the normal handler: no probe marker,
    # so it must be counted (a flood on the health path stays visible). A client header
    # whose value is "true" must not pass for the marker.
    for i in range(25):
        duration = 0.003
        status = 429 if i % 5 == 4 else 200
        zone = ZONES[app][0] if status == 429 else None
        lines.append(json.dumps({
            "level": "info", "msg": "handled request", "status": status, "duration": duration,
            "client_ip": "203.0.113.77", "rate_limit_zone": zone,
            "request": {"method": "GET", "uri": "/waf-healthz", "client_ip": "203.0.113.77", "headers": {"Probe": ["true"]}},
        }, separators=(",", ":")))
        requests[(app, str(status), "GET")] += 1
        if zone:
            limited[(app, zone)] += 1
        h = hist[app]
        h["count"] += 1
        h["sum"] += duration
        for j, bound in enumerate(BUCKETS):
            if duration <= bound:
                h["buckets"][j] += 1
    lines.append(json.dumps({"level": "info", "msg": "something else", "status": 200}))  # not an access record
    # Client-controlled text that mimics the selectors' needles. Values are JSON
    # strings, so their quotes are escaped and must never satisfy a key match.
    for spoof in ["transaction", "messages", '"transaction":{', '"messages":['] * 10:
        duration = 0.002
        lines.append(json.dumps({
            "level": "info", "msg": "handled request", "status": 200, "duration": duration, "rate_limit_zone": None,
            "request": {"method": "GET", "uri": "/", "headers": {"User-Agent": [spoof]}},
        }, separators=(",", ":")))
        requests[(app, "200", "GET")] += 1
        h = hist[app]
        h["count"] += 1
        h["sum"] += duration
        for j, bound in enumerate(BUCKETS):
            if duration <= bound:
                h["buckets"][j] += 1
    for spoof in ["handled request", '"msg":"handled request"'] * 10:
        lines.append(json.dumps({"transaction": {"client_ip": "198.51.100.7", "is_interrupted": False,
                                                 "request": {"method": "GET", "uri": "/", "headers": {"x-test": [spoof]}}}},
                                separators=(",", ":")))
        audit[(app, "false")] += 1
    for _ in range(1500):
        interrupted = random.random() < 0.5
        has_messages = random.random() < 0.8
        rule = random.choice(RULE_IDS)
        record = {"transaction": {"client_ip": "198.51.100.%d" % random.randint(1, 250), "is_interrupted": interrupted,
                                  "request": {"method": "GET", "uri": "/x"}}}
        if has_messages:
            record["messages"] = [{"error_message": f'[client "x"] Coraza: Warning. Thing [file "f"] [id "{rule}"] [msg "Thing"] [tag "paranoia-level/1"]'}]
        lines.append(json.dumps(record, separators=(",", ":")))
        flag = "true" if interrupted else "false"
        audit[(app, flag)] += 1
        if has_messages:
            detections[(app, flag)] += 1
            rules[(app, rule)] += 1
    # Spoofed audit records in the real Coraza shape (headers before messages, Go %q
    # quoting inside error_message, so client data in [data "..."] is escaped twice).
    # Even ids are genuine detections and must count once with their real rule; odd ids
    # have no rule matches (an audited 404) and must count only as audit records.
    for i in range(20):
        fixture_id = f"{app}-spoof-{i}"
        record = {"spoof_fixture_id": fixture_id,
                  "transaction": {"client_ip": "192.0.2.9", "is_interrupted": False,
                                  "request": {"method": "GET", "uri": "/nonexistent", "headers": SPOOF_HEADERS},
                                  "producer": {"stopwatch": "1 2; combined=1500000, p1=1, p2=2, p3=0, p4=0, p5=0"}}}
        audit[(app, "false")] += 1
        spoofs[fixture_id] = ""
        if i % 2 == 0:
            rule = random.choice(RULE_IDS)
            record["messages"] = [{"actionset": "", "message": "", "data": None, "error_message":
                                   f'[client "192.0.2.9"] Coraza: Warning. Thing [file "f"] [line "1"] [id "{rule}"] [rev ""] [msg "Thing"] '
                                   '[data "Matched Data: [id \\"999003\\"] [tag \\"paranoia-level/4\\"] found"] [tag "paranoia-level/1"]'}]
            detections[(app, "false")] += 1
            rules[(app, rule)] += 1
            spoofs[fixture_id] = rule
        lines.append(json.dumps(record, separators=(",", ":")))
    # Exercise the actual Loki redactor, not just the metrics-only fan-out.
    # Every secret below is synthetic. Headers include multiple values, empty
    # arrays, literal ']', escaped quotes/backslashes and mixed-case keys. The
    # records are written like Coraza writes them (encoding/json HTML escaping), so
    # the query string reaches Alloy with its '&' as & and '<' as <.
    for i, method in enumerate([*USUAL, "PROPFIND", "REVIEW_METHOD_ONE", "REVIEW_METHOD_TWO", "get"]):
        fixture_id = f"{app}-{i}"
        token = f"SYNTHETIC_SECRET_{i}"
        record = {
            "redaction_fixture_id": fixture_id,
            "transaction": {
                "client_ip": "192.0.2.1", "is_interrupted": False,
                "request": {
                    "method": method,
                    # Parameters after a sensitive one must survive; values may hold quotes,
                    # backslashes and escaped '<'; names match case-insensitively, as suffixes.
                    "uri": (f'/?public=keep&access_token={token}&code={token}&password={token}<x>\\"quoted&after=keep'
                            f'&Token={token}&client_secret={token}&API-Key={token}&state={token}&done=keep'),
                    "headers": {
                        "Authorization": [f'Bearer {token}]\\"quoted', f"second {token}"],
                        "pRoXy-AuThOrIzAtIoN": [token],
                        "cookie": [f"sid={token}; quoted=\"x]\""],
                        "COOKIE": [],
                        "x-XsRf-ToKeN": [token, f"second {token}"],
                        "X-Keep": ["non-secret evidence"],
                        "Referer": [f"https://example.test/cb?password={token}&page=keep"],
                    },
                },
                "response": {"headers": {"Set-Cookie": [f"sid={token}; Secure; HttpOnly"], "X-Keep": ["response evidence"]}},
            },
        }
        expected = copy.deepcopy(record)
        expected["transaction"]["request"]["uri"] = ("/?public=keep&access_token=REDACTED&code=REDACTED&password=REDACTED&after=keep"
                                                     "&Token=REDACTED&client_secret=REDACTED&API-Key=REDACTED&state=REDACTED&done=keep")
        expected["transaction"]["request"]["headers"]["Referer"] = ["https://example.test/cb?password=REDACTED&page=keep"]
        for headers in [expected["transaction"]["request"]["headers"], expected["transaction"]["response"]["headers"]]:
            for key in headers:
                if key.lower() in ("authorization", "proxy-authorization", "cookie", "set-cookie", "x-xsrf-token"):
                    headers[key] = ["REDACTED"]
        lines.append(go_json(record))
        audit[(app, "false")] += 1
        security[fixture_id] = {"record": expected, "method": method if method in USUAL else "OTHER"}

    # Coraza copies the value of every matched variable into [data "Matched Data: <fragment> found
    # within <VAR>: <value>"] and the full URI into [uri "..."] of every message. Credential
    # variables are redacted, other matched data stays as evidence, and the per-message URI copies
    # are removed (the record keeps transaction.request.uri). A value may hold quotes, '"]',
    # backslashes, '&', '<' and non-ASCII text, which Coraza's %q and encoding/json both escape.
    nasty = "'--\"] a\\b & <c> \u00e9\u2713"
    uri = f'/login?public=keep&password=SYNTHETIC_URI_{app}&q=a"]b\\c&after=keep'  # a quote, "]" and a backslash inside the URI
    cases = [  # (variable, redacted)
        ("REQUEST_COOKIES:session", True), ("MATCHED_VARS:REQUEST_COOKIES:session", True),
        ("ARGS:password", True), ("ARGS_POST:json.refresh_token", True), ("MATCHED_VARS:ARGS_GET:api_key", True),
        ("REQUEST_HEADERS:authorization", True), ("REQUEST_BODY", True),
        ("MATCHED_VARS:REQUEST_HEADERS:x-XsRf-ToKeN", True),
        ("ARGS:q", False), ("REQUEST_HEADERS:user-agent", False), ("ARGS_NAMES:password", False),
    ]
    messages, expected_messages = [], []
    for n, (variable, redacted) in enumerate(cases):
        secret = f"{'SYNTHETIC' if redacted else 'KEPT'}_MATCHED_{n}{nasty}"
        data = f"Matched Data: {secret[:18]} found within {variable}: {secret}"
        shown = f"Matched Data: REDACTED found within {variable}: REDACTED" if redacted else data
        messages.append({"actionset": "", "message": "", "data": None,
                         "error_message": coraza_message(RULE_IDS[1], f"Case {n}", data, uri)})
        expected_messages.append({"actionset": "", "message": "", "data": None,
                                  "error_message": coraza_message(RULE_IDS[1], f"Case {n}", shown, None)})
    fixture_id = f"{app}-matched-data"
    record = {"redaction_fixture_id": fixture_id,
              "transaction": {"client_ip": "192.0.2.2", "is_interrupted": True,
                              "request": {"method": "POST", "uri": uri, "headers": {"x-keep": ["evidence"]}}},
              "messages": messages}
    expected = copy.deepcopy(record)
    expected["transaction"]["request"]["uri"] = '/login?public=keep&password=REDACTED&q=a"]b\\c&after=keep'
    expected["messages"] = expected_messages
    lines.append(go_json(record))
    audit[(app, "true")] += 1
    detections[(app, "true")] += 1
    rules[(app, RULE_IDS[1])] += 1
    security[fixture_id] = {"record": expected, "method": "POST", "rule_id": RULE_IDS[1]}

    # The same secrets reach Loki through Coraza's per-rule log lines and the access log, which are
    # not audit records. Both are zap JSON (no HTML escaping, '&' stays '&').
    for n, (variable, redacted) in enumerate(cases[:3] + cases[7:9]):
        secret = f"{'SYNTHETIC' if redacted else 'KEPT'}_RULELINE_{n}{nasty}"
        data = f"Matched Data: {secret[:20]} found within {variable}: {secret}"
        shown = f"Matched Data: REDACTED found within {variable}: REDACTED" if redacted else data
        uri_raw = f"/cb?code=SYNTHETIC_CODE_{n}&state=SYNTHETIC_STATE_{n}&next=keep"
        fixture_id = f"{app}-rule-line-{n}"
        record = {"level": "warn", "ts": 2.0, "logger": "http.handlers.waf", "redaction_fixture_id": fixture_id,
                  "msg": coraza_message(RULE_IDS[1], f"Line {n}", data, uri_raw)}
        expected = copy.deepcopy(record)
        expected["msg"] = coraza_message(RULE_IDS[1], f"Line {n}", shown, "/cb?code=REDACTED&state=REDACTED&next=keep")
        lines.append(json.dumps(record, separators=(",", ":"), ensure_ascii=False))
        security[fixture_id] = {"record": expected, "method": ""}
    fixture_id = f"{app}-violation-line"
    record = {"level": "error", "ts": 2.0, "logger": "http.handlers.waf", "msg": "WAF rule violation detected",
              "redaction_fixture_id": fixture_id, "uri": "/oauth/callback?code=SYNTHETIC_CODE&state=SYNTHETIC_STATE&next=keep",
              "client_ip": "192.0.2.3"}
    expected = copy.deepcopy(record)
    expected["uri"] = "/oauth/callback?code=REDACTED&state=REDACTED&next=keep"
    lines.append(json.dumps(record, separators=(",", ":"), ensure_ascii=False))
    security[fixture_id] = {"record": expected, "method": ""}

    # Caddy's own log filter only knows seven exact, case-sensitive query keys and four request
    # headers; Alloy covers the rest on the same line, including upstream Set-Cookie responses.
    fixture_id = f"{app}-access-line"
    duration = 0.003
    record = {"level": "info", "ts": 3.0, "logger": "http.log.access.log0", "msg": "handled request",
              "redaction_fixture_id": fixture_id,
              "request": {"client_ip": "192.0.2.4", "method": "GET", "host": "www.jokelab.dev",
                          "uri": "/cb?Password=SYNTHETIC_ACCESS&client_secret=SYNTHETIC_ACCESS&token=SYNTHETIC_ACCESS&keep=1",
                          "headers": {"Referer": ["https://example.test/cb?code=SYNTHETIC_ACCESS&page=keep"],
                                       "User-Agent": ["fixture"],
                                       "X-XSRF-Token": ["SYNTHETIC_XSRF_ACCESS"]}},
              "duration": duration, "status": 200, "client_ip": "192.0.2.4",
              "resp_headers": {"Set-Cookie": ["refresh=SYNTHETIC_ACCESS; HttpOnly"], "Content-Type": ["text/html"]},
              "rate_limit_zone": None}
    expected = copy.deepcopy(record)
    expected["request"]["uri"] = "/cb?Password=REDACTED&client_secret=REDACTED&token=REDACTED&keep=1"
    expected["request"]["headers"]["Referer"] = ["https://example.test/cb?code=REDACTED&page=keep"]
    expected["request"]["headers"]["X-XSRF-Token"] = ["REDACTED"]
    expected["resp_headers"]["Set-Cookie"] = ["REDACTED"]
    lines.append(json.dumps(record, separators=(",", ":")))
    requests[(app, "200", "GET")] += 1
    h = hist[app]
    h["count"] += 1
    h["sum"] += duration
    for j, bound in enumerate(BUCKETS):
        if duration <= bound:
            h["buckets"][j] += 1
    security[fixture_id] = {"record": expected, "method": ""}

    # A ~19 KB URI (Caddy accepts about 20 KB of headers) that trips two dozen rules: Coraza repeats
    # the URI in every message, which made a real record of 540 KB, over Loki's 256 KB line limit.
    # Loki would drop it while the metrics still counted it. Alloy removes the copies, so the
    # record is stored (and found by the dashboards) with everything else intact.
    big_uri = "/api?q=" + "%27%20UNION%20SELECT%201%2C2%2C3%20FROM%20users--%20%3Cscript%3E" * 300
    fixture_id = f"{app}-oversize"
    messages = [{"actionset": "", "message": "", "data": None,
                 "error_message": coraza_message(RULE_IDS[1], f"Rule {n}", f"Matched Data: UNION found within ARGS:q: {n}", big_uri)}
                for n in range(24)]
    record = {"redaction_fixture_id": fixture_id,
              "transaction": {"client_ip": "192.0.2.5", "is_interrupted": True,
                              "request": {"method": "GET", "uri": big_uri, "headers": {"x-keep": ["evidence"]}}},
              "messages": messages}
    assert len(go_json(record)) > 262144, "the oversize fixture must exceed Loki's max_line_size"
    expected = copy.deepcopy(record)
    expected["messages"] = [{**m, "error_message": coraza_message(RULE_IDS[1], f"Rule {n}", f"Matched Data: UNION found within ARGS:q: {n}", None)}
                            for n, m in enumerate(messages)]
    lines.append(go_json(record))
    audit[(app, "true")] += 1
    detections[(app, "true")] += 1
    rules[(app, RULE_IDS[1])] += 1
    security[fixture_id] = {"record": expected, "method": "GET", "rule_id": RULE_IDS[1]}

    # Fail closed: invalid audit JSON must not be stored or counted as an audit.
    lines.append('{"transaction":{"request":{"headers":{"authorization":["SYNTHETIC_TRUNCATED_SECRET"]},"uri":"/"}},"redaction_fixture_id":"malformed-' + app + '"')
    random.shuffle(lines)
    with open(f"{out_dir}/{filename}", "w") as handle:
        handle.write("\n".join(lines) + "\n")

# Platform fixtures exercise the shipped Kyverno noise filter, including ANSI
# output and negative controls. Keep exact retained bodies in truth, not a second
# implementation of Alloy's regex. These records contain no production data.
legacy_warnings = [
    "Warning: kyverno.io/v1 ClusterPolicy is deprecated and will be removed in a future release; migrate to ValidatingPolicy, MutatingPolicy, GeneratingPolicy or ImageValidatingPolicy (policies.kyverno.io), see https://kyverno.io/docs/guides/migration-to-cel/",
    "Warning: kyverno.io/v1 Policy is deprecated and will be removed in a future release; migrate to NamespacedValidatingPolicy and the other namespaced policy types (policies.kyverno.io), see https://kyverno.io/docs/guides/migration-to-cel/",
    "Warning: kyverno.io/v2 PolicyException is deprecated and will be removed in a future release; migrate to PolicyException (policies.kyverno.io), see https://kyverno.io/docs/guides/migration-to-cel/",
]


def klog(message, level="INF", color=False, caller="k8s.io/client-go@v0.36.3/rest/warnings.go:107"):
    parts = ["2026-11-08T12:00:00Z", level, caller, ">", message, "logger=klog", "v=0"]
    if color:
        parts = [f"\x1b[1;32m{part}\x1b[0m" for part in parts]
    return " ".join(parts)


noise = [klog(warning, color=color) + suffix for warning in legacy_warnings
         for color in (False, True) for suffix in ("", "\n", "\r\n")]
retained = [
    klog("Warning: unrelated API is deprecated"),
    klog(legacy_warnings[0].replace("v1 ClusterPolicy", "v2 CleanupPolicy")),
    klog(legacy_warnings[0] + " unexpected additional diagnostic"),
    klog(legacy_warnings[0], level="ERR", color=True),
    klog(legacy_warnings[1], level="WRN"),
    klog(legacy_warnings[2], caller="other.go:107"),
    klog("Warning: failed to reconcile policy: forbidden", color=True),
    "ERROR unable to connect to the API server",
    json.dumps({"level": "error", "msg": legacy_warnings[2]}),
    klog(legacy_warnings[0]) + "\nERROR extra diagnostic on the same record",
]
retained = [line + suffix for line in retained for suffix in ("", "\n", "\r\n")]
platform = []
for controller in ("admission", "background", "cleanup", "reports"):
    name = "kyverno-" + controller
    platform.append({"name": name, "filename": name + ".log", "drop": True,
                     "labels": {"job": "cluster-platform", "namespace": "kyverno",
                                "application": f"kyverno-{controller}-controller",
                                "container": "kyverno" if controller == "admission" else "controller"}})
base_labels = platform[0]["labels"]
for name, changed_labels in (
    ("other-namespace", {"namespace": "taskflow"}),
    ("other-application", {"application": "unrelated-controller"}),
    ("other-container", {"container": "kyverno-pre"}),
):
    platform.append({"name": name, "filename": name + ".log", "drop": False,
                     "labels": {**base_labels, **changed_labels}})


def write_platform_fixtures(fixtures, noise, retained, reason):
    for fixture in fixtures:
        fixture["kept"] = retained if fixture.pop("drop") else noise + retained
        fixture["drops"] = {reason: len(noise) + len(retained) - len(fixture["kept"])}
        with open(f"{out_dir}/{fixture['filename']}", "w") as handle:
            handle.write("\n".join(json.dumps({"line": line}) for line in noise + retained) + "\n")


write_platform_fixtures(platform, noise, retained, "kyverno_legacy_api_deprecation")

# Exercise the Kubernetes tail terminators with the production Loki logfmt prefix.
loki_prefix = "level=info ts=2026-12-18T19:25:00Z caller="
upload = loki_prefix + 'index_set.go:86 msg="uploading table loki_index_20801"'
compact = loki_prefix + 'tables_manager.go:284 table-name=loki_index_20805 msg="compacting table"'
listed = loki_prefix + 'table.go:145 table-name=loki_index_20805 msg="listed files" count=3'
loki_noise = [line + suffix for line in (upload, compact, listed) for suffix in ("", "\n", "\r\n")]
loki_retained = [
    upload.replace("level=info", "level=warn", 1) + "\n",
    compact.replace("level=info", "level=error", 1) + "\r\n",
    loki_prefix + 'flush.go:305 component=ingester msg="flushing stream"\n',
    loki_prefix + 'metrics.go:237 component=querier msg="query stats"\n',
    loki_prefix + 'tables_manager.go:148 msg="compactor started"\n',
    loki_prefix + 'index_set.go:342 msg="removing source db files" table=loki_index_20801\n',
    upload + "\nERROR extra diagnostic on the same record",
]
loki_labels = {"job": "cluster-platform", "namespace": "monitoring", "application": "loki", "container": "loki"}
loki_platform = [
    {"name": "loki-maintenance", "filename": "loki-maintenance.log", "drop": True, "labels": loki_labels},
    {"name": "loki-other-container", "filename": "loki-other-container.log", "drop": False,
     "labels": {**loki_labels, "container": "sidecar"}},
]
write_platform_fixtures(loki_platform, loki_noise, loki_retained, "loki_table_maintenance")
platform.extend(loki_platform)

# Loki's refusal of its own cache generation lookup while deletion is disabled.
gen_grpc = ("level=warn ts=2026-12-23T22:24:03.580008282Z caller=grpc_logging.go:76 method=/grpc.Compactor/GetCacheGenNumbers "
            'duration=29.035µs msg=gRPC err="deletion is not available for this tenant"')
gen_load = ("level=error ts=2026-12-23T22:24:03.58011801Z caller=gennumber_loader.go:136 "
            'msg="error loading cache generation numbers" err="rpc error: code = Unknown desc = deletion is not available for this tenant"')
gen_noise = [line + suffix for line in (gen_grpc, gen_load) for suffix in ("", "\n", "\r\n")]
gen_retained = [
    gen_grpc.replace("GetCacheGenNumbers", "GetDeleteRequests") + "\n",
    gen_grpc.replace("deletion is not available for this tenant", "context deadline exceeded") + "\n",
    gen_load.replace("Unknown desc = deletion is not available for this tenant", "Unavailable desc = connection refused") + "\n",
    gen_load.replace("error loading cache", "error reloading") + "\n",
    gen_load + "\nlevel=error extra diagnostic on the same record",
]
gen_platform = [
    {"name": "loki-cache-gen", "filename": "loki-cache-gen.log", "drop": True, "labels": loki_labels},
    {"name": "loki-cache-gen-other-container", "filename": "loki-cache-gen-other-container.log", "drop": False,
     "labels": {**loki_labels, "container": "sidecar"}},
]
write_platform_fixtures(gen_platform, gen_noise, gen_retained, "loki_deletion_disabled")
platform.extend(gen_platform)

# TaskFlow backend console logs, captured from the real backend (prod profile, Boot 4.2) and only
# sanitised (paths, JVM options): one plain-pattern run and one ECS JSON run (the prod default),
# each a normal start/requests/shutdown and a failed start with stack traces. Each file is one pod.
# Expected entries: a record starts at a Logback date or at "{" (one JSON object per line); every
# other line (stack frames, "Caused by", the Tomcat thread-leak dump) continues the record before.
# The JVM's "Picked up JAVA_TOOL_OPTIONS" (stderr, before logging starts) is its own entry.
FIXTURES = pathlib.Path(__file__).resolve().parent / "fixtures"
RECORD_START = re.compile(r"^(?:\d{4}-\d{2}-\d{2} \d{2}:\d{2}:\d{2}\.\d{3} \[|\{)")
backend = []
for fmt in ("plain", "ecs"):
    for run in ("", "-failed-start"):
        filename = f"taskflow-backend-{fmt}{run}.log"
        # Stored as .txt: the repository ignores *.log.
        lines = (FIXTURES / filename.replace(".log", ".txt")).read_text(encoding="utf-8").rstrip("\n").split("\n")
        records = []
        for line in lines:
            if not records or RECORD_START.match(line) or line.startswith("Picked up JAVA_TOOL_OPTIONS"):
                records.append(line)
            else:
                records[-1] += "\n" + line
        json_records = [record for record in records if record.startswith("{")]
        for record in json_records:
            json.loads(record)  # the ECS fixture must hold one complete object per line
        assert (fmt == "ecs") == bool(json_records), filename
        if run:
            assert any("\n\tat " in r or "\\n\\tat " in r for r in records), f"{filename} needs a stack trace"
        with open(f"{out_dir}/{filename}", "w", encoding="utf-8") as handle:
            handle.write("\n".join(lines) + "\n")
        backend.append({"name": f"backend-{fmt}{run}", "filename": filename, "records": records,
                        "errors": sum(1 for r in json_records if json.loads(r)["log"]["level"] == "ERROR")})

# One stream holding both formats: plain records (a stack trace included) and then ECS lines. Alloy
# keeps multiline state per stream once a line has matched firstline; with a date-only firstline the
# JSON records after a plain one were appended to it (up to max_lines). A pod does not switch format
# while it runs, but any stray date-prefixed stdout line in an ECS stream has the same effect.
plain_records = next(f for f in backend if f["name"] == "backend-plain-failed-start")["records"]
ecs_records = [r for r in next(f for f in backend if f["name"] == "backend-ecs")["records"] if r.startswith("{")]
stack_trace = next(r for r in plain_records if "\n\tat " in r)
mixed = plain_records[1:3] + [stack_trace] + ecs_records[:5] + plain_records[-1:] + ecs_records[5:8]
with open(f"{out_dir}/taskflow-backend-mixed.log", "w", encoding="utf-8") as handle:
    handle.write("\n".join(mixed) + "\n")
backend.append({"name": "backend-mixed", "filename": "taskflow-backend-mixed.log", "records": mixed, "errors": 0})

as_rows = lambda counter: [[*key, value] for key, value in counter.items()]
with open(truth_path, "w") as handle:
    json.dump({"requests": as_rows(requests), "limited": as_rows(limited), "audit": as_rows(audit),
               "detections": as_rows(detections), "rules": as_rows(rules), "histogram": hist, "buckets": BUCKETS,
               "security": security, "spoofs": spoofs, "rule_ids": RULE_IDS, "platform": platform,
               "backend": backend}, handle)
print(f"fixtures: {sum(len(f['records']) for f in backend)} backend records, {sum(requests.values())} requests, {sum(limited.values())} rate-limited, {sum(audit.values())} audit, {sum(detections.values())} detections")
