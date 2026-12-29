// Command query-parse parses every query in the Grafana dashboard JSON files
// with the parsers the cluster runs: VictoriaMetrics' MetricsQL parser for the
// VictoriaMetrics (Prometheus-type) datasource and Loki's LogQL parser for the
// Loki datasource. It needs neither Docker nor a cluster.
//
// Covered: panel targets (including panels inside collapsed rows), annotation
// queries and the selectors of label_values() template variables. Grafana
// variables are replaced with representative values before parsing (see
// substitute). Hidden targets are skipped.
//
// Usage:
//
//	go run . <dashboard.json>...
//	go run . -print-versions   # parser module versions, for the pin check
package main

import (
	"encoding/json"
	"flag"
	"fmt"
	"os"
	"path/filepath"
	"regexp"
	"runtime/debug"
	"strings"

	"github.com/VictoriaMetrics/metricsql"
	"github.com/grafana/loki/v3/pkg/logql/syntax"
)

// Kind is the query language of a query.
type Kind string

const (
	MetricsQL Kind = "metricsql"
	LogQL     Kind = "logql"
)

// Query is one expression found in a dashboard.
type Query struct {
	Where string
	Kind  Kind
	// Selector is true for LogQL log queries and label_values() selectors,
	// which are log selectors rather than sample (metric) expressions.
	Selector bool
	// Annotation queries can be either log selectors or sample expressions.
	Annotation bool
	Expr       string
}

// builtins are Grafana's global variables. Values are representative of the
// default 6h range; the parsers only need syntactically valid durations and
// numbers.
var builtins = map[string]string{
	"__range":            "6h",
	"__range_s":          "21600",
	"__range_ms":         "21600000",
	"__interval":         "5m",
	"__interval_ms":      "300000",
	"__rate_interval":    "2m",
	"__rate_interval_ms": "120000",
	"__auto":             "1m",
}

var variableRef = regexp.MustCompile(`\$\{([A-Za-z_][A-Za-z0-9_]*)(?::[^}]*)?\}|\$([A-Za-z_][A-Za-z0-9_]*)`)

// substitute replaces Grafana variable references. Dashboard variables are
// only used inside regex matchers and LogQL regex filters here, so `.*` is the
// value Grafana itself would send for "All".
func substitute(expr string) string {
	return variableRef.ReplaceAllStringFunc(expr, func(ref string) string {
		m := variableRef.FindStringSubmatch(ref)
		name := m[1] + m[2]
		if v, ok := builtins[name]; ok {
			return v
		}
		return ".*"
	})
}

// Parse returns the parser error for q, or nil.
func Parse(q Query) error {
	expr := substitute(q.Expr)
	switch {
	case q.Kind == MetricsQL:
		_, err := metricsql.Parse(expr)
		return err
	case q.Selector:
		_, err := syntax.ParseLogSelector(expr, true)
		return err
	case q.Annotation:
		_, err := syntax.ParseExpr(expr)
		return err
	default:
		_, err := syntax.ParseSampleExpr(expr)
		return err
	}
}

type datasource struct {
	Type string `json:"type"`
	UID  string `json:"uid"`
}

// UnmarshalJSON also accepts the legacy string form ("-- Grafana --" or a
// datasource name) that older dashboards store.
func (d *datasource) UnmarshalJSON(b []byte) error {
	var name string
	if json.Unmarshal(b, &name) == nil {
		*d = datasource{UID: name}
		return nil
	}
	type plain datasource
	return json.Unmarshal(b, (*plain)(d))
}

// kindOf maps a datasource reference to a query language. The dashboards use
// the `${datasource}`/`${lokiDatasource}` variables or, in annotations, the
// literal VictoriaMetrics uid; only Loki datasources are LogQL.
func kindOf(ds *datasource) Kind {
	if ds != nil && (ds.Type == "loki" || strings.Contains(strings.ToLower(ds.UID), "loki")) {
		return LogQL
	}
	return MetricsQL
}

type target struct {
	RefID      string      `json:"refId"`
	Expr       string      `json:"expr"`
	Hide       bool        `json:"hide"`
	Datasource *datasource `json:"datasource"`
}

type panel struct {
	ID         int         `json:"id"`
	Type       string      `json:"type"`
	Title      string      `json:"title"`
	Datasource *datasource `json:"datasource"`
	Targets    []target    `json:"targets"`
	Panels     []panel     `json:"panels"`
}

type dashboard struct {
	Panels      []panel `json:"panels"`
	Annotations struct {
		List []struct {
			Name       string      `json:"name"`
			Expr       string      `json:"expr"`
			Datasource *datasource `json:"datasource"`
		} `json:"list"`
	} `json:"annotations"`
	Templating struct {
		List []struct {
			Name       string          `json:"name"`
			Type       string          `json:"type"`
			Query      json.RawMessage `json:"query"`
			Datasource *datasource     `json:"datasource"`
		} `json:"list"`
	} `json:"templating"`
}

// labelValues matches label_values(<selector>, <label>); the one-argument
// form label_values(<label>) has no expression to parse.
var labelValues = regexp.MustCompile(`(?s)^\s*label_values\((.*),\s*[A-Za-z_][A-Za-z0-9_]*\s*\)\s*$`)

// Extract returns every query of one dashboard file.
func Extract(path string) ([]Query, error) {
	raw, err := os.ReadFile(path)
	if err != nil {
		return nil, err
	}
	var d dashboard
	if err := json.Unmarshal(raw, &d); err != nil {
		return nil, fmt.Errorf("%s: %w", path, err)
	}
	name := filepath.Base(path)
	var out []Query
	var walk func([]panel)
	walk = func(ps []panel) {
		for _, p := range ps {
			for _, t := range p.Targets {
				if t.Expr == "" || t.Hide {
					continue
				}
				ds := t.Datasource
				if ds == nil {
					ds = p.Datasource
				}
				kind := kindOf(ds)
				out = append(out, Query{
					Where:    fmt.Sprintf("%s panel %d %q [%s]", name, p.ID, p.Title, t.RefID),
					Kind:     kind,
					Selector: kind == LogQL && p.Type == "logs",
					Expr:     t.Expr,
				})
			}
			walk(p.Panels)
		}
	}
	walk(d.Panels)
	for _, a := range d.Annotations.List {
		if a.Expr == "" {
			continue
		}
		out = append(out, Query{
			Where:      fmt.Sprintf("%s annotation %q", name, a.Name),
			Kind:       kindOf(a.Datasource),
			Annotation: true,
			Expr:       a.Expr,
		})
	}
	for _, v := range d.Templating.List {
		if v.Type != "query" || len(v.Query) == 0 {
			continue
		}
		var q string
		if json.Unmarshal(v.Query, &q) != nil {
			var obj struct {
				Query string `json:"query"`
			}
			if err := json.Unmarshal(v.Query, &obj); err != nil {
				return nil, fmt.Errorf("%s variable %s: unreadable query: %w", name, v.Name, err)
			}
			q = obj.Query
		}
		m := labelValues.FindStringSubmatch(q)
		if m == nil {
			continue
		}
		kind := kindOf(v.Datasource)
		out = append(out, Query{Where: fmt.Sprintf("%s variable $%s", name, v.Name), Kind: kind, Selector: kind == LogQL, Expr: m[1]})
	}
	return out, nil
}

func moduleVersion(path string) string {
	info, ok := debug.ReadBuildInfo()
	if !ok {
		return "unknown"
	}
	for _, dep := range info.Deps {
		if dep.Path == path {
			if dep.Replace != nil {
				return dep.Replace.Version
			}
			return dep.Version
		}
	}
	return "unknown"
}

func main() {
	printVersions := flag.Bool("print-versions", false, "print the Loki and MetricsQL module versions and exit")
	flag.Parse()
	if *printVersions {
		fmt.Printf("loki %s\nmetricsql %s\n", moduleVersion("github.com/grafana/loki/v3"), moduleVersion("github.com/VictoriaMetrics/metricsql"))
		return
	}
	if flag.NArg() == 0 {
		fmt.Fprintln(os.Stderr, "usage: query-parse <dashboard.json>...")
		os.Exit(2)
	}
	counts := map[Kind]int{}
	failures := 0
	for _, path := range flag.Args() {
		queries, err := Extract(path)
		if err != nil {
			fmt.Fprintln(os.Stderr, "ERROR", err)
			os.Exit(1)
		}
		for _, q := range queries {
			counts[q.Kind]++
			if err := Parse(q); err != nil {
				failures++
				fmt.Printf("FAIL %s (%s)\n  %v\n  %s\n", q.Where, q.Kind, err, q.Expr)
			}
		}
	}
	fmt.Printf("  parsed %d MetricsQL and %d LogQL queries from %d dashboards (Loki %s, metricsql %s)\n",
		counts[MetricsQL], counts[LogQL], flag.NArg(), moduleVersion("github.com/grafana/loki/v3"), moduleVersion("github.com/VictoriaMetrics/metricsql"))
	if failures > 0 {
		fmt.Printf("  %d queries failed to parse\n", failures)
		os.Exit(1)
	}
}
