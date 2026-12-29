package main

import (
	"os"
	"path/filepath"
	"testing"
)

// The parsers must reject these, or the dashboard check proves nothing.
func TestRejectsInvalidQueries(t *testing.T) {
	cases := []Query{
		{Where: "unbalanced parenthesis", Kind: MetricsQL, Expr: `sum by (pod) (rate(x[5m])`},
		{Where: "unknown function", Kind: MetricsQL, Expr: `sum(no_such_function(x[5m]))`},
		{Where: "range aggregation without range", Kind: LogQL, Expr: `sum(count_over_time({job="a"} | json))`},
		{Where: "unknown parser stage", Kind: LogQL, Expr: `sum(count_over_time({job="a"} | jsonx [5m]))`},
		{Where: "sum_over_time without unwrap", Kind: LogQL, Expr: `sum(sum_over_time({job="a"} | json [5m]))`},
		{Where: "metric query in a logs panel", Kind: LogQL, Selector: true, Expr: `sum(count_over_time({job="a"}[5m]))`},
		{Where: "truncated line filter", Kind: LogQL, Selector: true, Expr: `{job="a"} |= `},
		{Where: "invalid LogQL annotation", Kind: LogQL, Annotation: true, Expr: `{job="a"} |= `},
	}
	for _, q := range cases {
		if Parse(q) == nil {
			t.Errorf("%s: parsed, want an error: %s", q.Where, q.Expr)
		}
	}
}

// MetricsQL extensions the dashboards rely on must stay accepted (a PromQL
// parser would reject them), and Grafana variables must be substituted.
func TestAcceptsMetricsQLExtensionsAndVariables(t *testing.T) {
	cases := []Query{
		{Where: "increase_pure/topk_max", Kind: MetricsQL, Expr: `topk_max(3, increase_pure(x{pod=~"$pod"}[$__range]))`},
		{Where: "rate interval ms", Kind: MetricsQL, Expr: `sum(increase(x[$__rate_interval])) / ($__rate_interval_ms / 1000)`},
		{Where: "braced variable with format", Kind: MetricsQL, Expr: `sum(x{namespace=~"${namespace:regex}"})`},
		{Where: "LogQL with variables", Kind: LogQL, Expr: "sum by (status) (count_over_time({job=\"a\", application=~\"$application\"} | json status=\"status\", client_ip=\"request.client_ip\" | client_ip=~`$client_ip` [$__interval]))"},
		{Where: "log selector", Kind: LogQL, Selector: true, Expr: `{job="a"} |= "x" | json | line_format "{{.status}}"`},
	}
	for _, q := range cases {
		if err := Parse(q); err != nil {
			t.Errorf("%s: %v", q.Where, err)
		}
	}
}

// The repository's dashboards, so `go test` alone also guards them.
func TestRepositoryDashboardsParse(t *testing.T) {
	files, err := filepath.Glob(filepath.Join("..", "..", "..", "gitops", "monitoring", "*", "dashboards", "*.json"))
	if err != nil || len(files) == 0 {
		t.Fatalf("no dashboards found: %v", err)
	}
	total := 0
	for _, f := range files {
		queries, err := Extract(f)
		if err != nil {
			t.Fatal(err)
		}
		if len(queries) == 0 {
			t.Errorf("%s: no queries extracted", f)
		}
		for _, q := range queries {
			total++
			if err := Parse(q); err != nil {
				t.Errorf("%s: %v\n  %s", q.Where, err, q.Expr)
			}
		}
	}
	t.Logf("%d queries from %d dashboards", total, len(files))
}

// Collapsed-row panels, annotations and label_values() selectors are part of
// the extraction, not only top-level targets.
func TestExtractCoversRowsAnnotationsAndVariables(t *testing.T) {
	dir := t.TempDir()
	path := filepath.Join(dir, "d.json")
	body := `{
  "panels": [
    {"id": 1, "type": "row", "collapsed": true, "panels": [
      {"id": 2, "type": "logs", "datasource": {"type": "loki", "uid": "${lokiDatasource}"},
       "targets": [{"refId": "A", "expr": "{job=\"a\"}"}, {"refId": "B", "expr": "{job=\"b\"}", "hide": true}]}
    ]}
  ],
  "annotations": {"list": [
    {"name": "rollouts", "datasource": {"type": "prometheus", "uid": "VictoriaMetrics"}, "expr": "changes(x[5m]) > 0"},
    {"name": "deployment logs", "datasource": {"type": "loki"}, "expr": "{job=\"a\"} |= \"started\""},
    {"name": "deployment count", "datasource": {"type": "loki"}, "expr": "count_over_time({job=\"a\"}[5m])"}
  ]},
  "templating": {"list": [
    {"name": "application", "type": "query", "datasource": {"type": "loki", "uid": "${lokiDatasource}"}, "query": "label_values({job=\"variable\"}, application)"},
    {"name": "pod", "type": "query", "datasource": {"type": "prometheus", "uid": "${datasource}"}, "query": {"query": "label_values(up{namespace=~\"$namespace\"}, pod)"}},
    {"name": "job", "type": "query", "query": "label_values(job)"}
  ]}
}`
	if err := os.WriteFile(path, []byte(body), 0o600); err != nil {
		t.Fatal(err)
	}
	queries, err := Extract(path)
	if err != nil {
		t.Fatal(err)
	}
	want := map[string]Query{
		`{job="a"}`:                      {Kind: LogQL, Selector: true},
		`{job="variable"}`:               {Kind: LogQL, Selector: true},
		`changes(x[5m]) > 0`:             {Kind: MetricsQL, Annotation: true},
		`{job="a"} |= "started"`:         {Kind: LogQL, Annotation: true},
		`count_over_time({job="a"}[5m])`: {Kind: LogQL, Annotation: true},
		`up{namespace=~"$namespace"}`:    {Kind: MetricsQL},
	}
	if len(queries) != len(want) {
		t.Fatalf("got %d queries, want %d (hidden target and one-argument label_values skipped): %+v", len(queries), len(want), queries)
	}
	for _, q := range queries {
		w, ok := want[q.Expr]
		if !ok {
			t.Errorf("unexpected query: %+v", q)
			continue
		}
		delete(want, q.Expr)
		if q.Kind != w.Kind || q.Selector != w.Selector || q.Annotation != w.Annotation {
			t.Errorf("%s: kind=%s selector=%v annotation=%v, want kind=%s selector=%v annotation=%v",
				q.Where, q.Kind, q.Selector, q.Annotation, w.Kind, w.Selector, w.Annotation)
		}
		if err := Parse(q); err != nil {
			t.Errorf("%s: %v", q.Where, err)
		}
	}
}
