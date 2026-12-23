require "minitest/autorun"
require "tempfile"
require "fileutils"
require "tmpdir"
require_relative "validate-dashboards"
require_relative "validate-dashboard-provisioning"

class DashboardValidationTest < Minitest::Test
  def panel(id, y = 0)
    {
      "id" => id, "title" => "Count", "type" => "timeseries",
      "gridPos" => { "x" => 0, "y" => y, "w" => 12, "h" => 8 },
      "datasource" => { "type" => "loki", "uid" => "loki" },
      "interval" => "5m", "maxDataPoints" => 300,
      "targets" => [{ "refId" => "A", "expr" => 'sum(count_over_time({job="test"}[$__interval]))' }]
    }
  end

  def errors(panels, variables = [])
    DashboardValidation.check("uid" => "test", "title" => "Test", "panels" => panels,
                              "templating" => { "list" => variables }).first
  end

  def variable(name, query)
    { "name" => name, "type" => "query", "query" => query,
      "datasource" => { "type" => "loki", "uid" => "loki" } }
  end

  def test_units_match_the_query_scale
    cpu = "rate(process_cpu_seconds_total[5m])"
    mean = "sum(rate(x_seconds_sum[5m])) / sum(rate(x_seconds_count[5m]))"
    { ["opm", "sum(rate(x_total[5m]))"] => 1, ["opm", "sum(rate(x_total[5m])) * 60"] => 0, ["opm", "x_failing"] => 0,
      ["opm", "60 * rate(x_total[5m])"] => 0, ["opm", "sum(60 * rate(x_total[5m]))"] => 0,
      ["opm", "rate(x_total[5m]) * 600"] => 1, ["opm", "rate(x_total[5m]) / 60"] => 1, ["opm", "rate(x_total[5m]) / 60 * y"] => 1,
      ["percent", "clamp_max(#{cpu}, 100)"] => 1, ["percent", "#{cpu} > 100"] => 1, ["percent", "#{cpu} / 100"] => 1,
      ["percent", "100 - (avg(#{cpu}) * 100)"] => 0, ["ms", "x_seconds * 1000.5"] => 1,
      ["ms", mean] => 1, ["ms", "1000 * x"] => 0, ["s", mean] => 0,
      ["percent", cpu] => 1, ["percent", "#{cpu} * 100"] => 0, ["percent", "100 * #{cpu}"] => 0, ["percentunit", cpu] => 0 }
      .each do |(unit, expression), count|
      prometheus = panel(1).merge("datasource" => { "type" => "prometheus", "uid" => "vm" },
                                  "fieldConfig" => { "defaults" => { "unit" => unit } },
                                  "targets" => [{ "refId" => "A", "expr" => expression }])
      assert_equal count, errors([prometheus]).length, "#{unit}: #{expression}"
    end
  end

  def with_yaml_documents(*documents)
    Tempfile.create(["dashboard-validation-", ".yaml"]) do |file|
      documents.each { |document| file.write(YAML.dump(document)) }
      file.flush
      yield file.path
    end
  end

  def with_temp_dashboard(dashboard)
    Tempfile.create(["dashboard-", ".json"]) do |file|
      file.write(JSON.generate(dashboard))
      file.flush
      yield file.path
    end
  end

  def provisioning_tree(name = "fixture")
    { name: name, kustomization: "tree", dashboards: "tree/dashboards" }
  end

  def provisioning_source(name, dashboard)
    { path: "/fixtures/#{name}", name: name, dashboard: dashboard }
  end

  def provisioning_dashboard(uid)
    { "uid" => uid, "title" => uid, "panels" => [] }
  end

  def provisioning_configmap(name:, key:, dashboard:, folder: "Security", namespace: "monitoring",
                             labels: { "grafana_dashboard" => "1" }, data: {})
    {
      "apiVersion" => "v1", "kind" => "ConfigMap",
      "metadata" => { "name" => name, "namespace" => namespace, "labels" => labels,
                      "annotations" => { "grafana_folder" => folder } },
      "data" => { key => JSON.generate(dashboard) }.merge(data)
    }
  end

  def with_kustomize_fixture(resources)
    Dir.mktmpdir("dashboard-provisioning-") do |directory|
      FileUtils.mkdir_p(File.join(directory, "tree", "dashboards"))
      File.write(File.join(directory, "tree", "dashboards", "fixture.json"),
                 JSON.generate(provisioning_dashboard("fixture")))
      File.write(File.join(directory, "tree", "dashboards", "kustomization.yaml"), <<~YAML)
        apiVersion: kustomize.config.k8s.io/v1beta1
        kind: Kustomization
        namespace: monitoring
        configMapGenerator:
          - name: fixture-dashboard
            files:
              - fixture.json
            options:
              disableNameSuffixHash: true
              annotations:
                grafana_folder: Fixture
              labels:
                grafana_dashboard: "1"
      YAML
      File.write(File.join(directory, "tree", "other.yaml"), <<~YAML)
        apiVersion: v1
        kind: ConfigMap
        metadata:
          name: other
          namespace: monitoring
      YAML
      File.write(File.join(directory, "tree", "kustomization.yaml"),
                 "apiVersion: kustomize.config.k8s.io/v1beta1\nkind: Kustomization\nresources:\n" +
                 resources.map { |resource| "  - #{resource}\n" }.join)
      yield directory
    end
  end

  # Keep these small transport stubs independent of optional Minitest mock gems.
  def with_method_stub(receiver, name, replacement)
    original = receiver.method(name)
    receiver.define_singleton_method(name, &replacement)
    yield
  ensure
    receiver.define_singleton_method(name, original)
  end

  def test_rejects_unknown_variables_in_targets_and_chained_variable_queries
    invalid = panel(1)
    invalid["targets"][0]["expr"] = 'sum(count_over_time({application=~"$applcation"}[$__interval]))'
    variables = [variable("application", 'label_values({job="coraza-waf"}, application)'),
                 variable("pod", 'label_values({application=~"${applcation:regex}"}, pod)')]
    failures = errors([invalid], variables)
    assert_equal 2, failures.count { |error| error.include?("undefined dashboard variable $applcation") }
    assert failures.any? { |error| error.include?('variable "pod"') }
    assert failures.any? { |error| error.include?("panel 1") }
  end

  def test_accepts_grafana_reference_forms_and_go_template_locals
    expression = '$application ${application} ${application:regex} [[application]] [[application:regex]] ${__user.login} $__interval'
    assert_empty DashboardValidation.reference_errors(expression, ["application"], "loki")
    expression = '{{ $suffix := .application }}{{ range $index, $item := .items }}{{ printf "%s" $suffix }}{{ $index }}{{ $item }}{{ end }}'
    assert_empty DashboardValidation.reference_errors(expression, [], "loki")
    assert_empty DashboardValidation.reference_errors('$__rate_interval', [], "prometheus")
    assert_empty DashboardValidation.reference_errors('label_replace(up, "w", "$1", "pod", "(.+)-x")', [], "prometheus")
    assert_equal ["undefined dashboard variable $1"], DashboardValidation.reference_errors('$1', [], "loki")
    assert_equal ["undefined dashboard variable $__intrval"], DashboardValidation.reference_errors('$__intrval', [], "loki")
  end

  def test_label_values_splitter_preserves_quoted_commas_delimiters_and_escapes
    selector = %q({job="coraza,waf", note="escaped \"quote\", brace } and comma ,", application=~"${application:regex}"})
    assert_equal selector, DashboardValidation.label_values_selector("label_values(#{selector}, pod)")
    selector = '{note=`comma , and brace }`, job="coraza-waf"}'
    assert_equal selector, DashboardValidation.label_values_selector("label_values(#{selector}, pod)")
    assert_nil DashboardValidation.label_values_selector("label_values(application)")
  end

  def test_rejects_malformed_label_values_wrappers
    ['label_values({job="waf"}, pod', 'label_values({job="waf}, pod)',
     'label_values({job="waf"}, pod, extra)', 'label_values({job="waf"}, )'].each do |query|
      assert_raises(RuntimeError) { DashboardValidation.label_values_selector(query) }
    end
    assert errors([], [variable("application", 'label_values({job="waf"}, )')]).any? { |error|
      error.include?('variable "application"') && error.include?("label_values")
    }
  end

  def test_collects_variable_selectors_for_real_parser_validation
    selector = '{job="coraza-waf", application=~"$application"}'
    variables = [variable("application", 'label_values({job="coraza-waf"}, application)'),
                 variable("pod", { "query" => "label_values(#{selector}, pod)" })]
    failures, queries = DashboardValidation.check("uid" => "test", "title" => "Test", "panels" => [],
                                                  "templating" => { "list" => variables })
    assert_empty failures
    assert_equal [selector], queries.select { |context, _expression| context.include?('variable "pod"') }.map(&:last)
    assert_equal 2, queries.length
  end

  def test_missing_panel_ids_and_target_refs_do_not_produce_duplicate_errors
    first = panel(1)
    second = panel(2, 8)
    [first, second].each { |item| item.delete("id") }
    first["targets"] = [{ "expr" => "up" }, { "expr" => "up" }]
    failures = errors([first, second])
    assert_equal 2, failures.count { |error| error.include?("id must be a positive integer") }
    assert_equal 2, failures.count { |error| error.include?("missing refId") }
    refute failures.any? { |error| error.include?("duplicate") }
  end

  def test_missing_dashboard_uids_do_not_produce_duplicate_errors
    documents = 2.times.map do |index|
      { "kind" => "ConfigMap", "metadata" => { "name" => "test-#{index}", "labels" => { "grafana_dashboard" => "1" } },
        "data" => { "test.json" => JSON.generate("title" => "Test", "panels" => []) } }
    end
    with_yaml_documents(*documents) do |path|
      error = assert_raises(RuntimeError) { DashboardValidation.run(path) }
      assert_equal 2, error.message.scan("missing dashboard uid").length
      refute_includes error.message, "duplicate dashboard uid"
    end
  end

  def test_json_inputs_are_loaded_from_bare_files
    with_temp_dashboard("uid" => "json-uid", "title" => "JSON", "panels" => []) do |path|
      out, = capture_io { DashboardValidation.run([path]) }
      assert_includes out, "1 dashboards"
    end
  end

  def test_multiple_paths_detect_cross_file_duplicate_uids
    with_temp_dashboard("uid" => "dup-uid", "title" => "One", "panels" => []) do |first|
      with_temp_dashboard("uid" => "dup-uid", "title" => "Two", "panels" => []) do |second|
        error = assert_raises(RuntimeError) { DashboardValidation.run([first, second]) }
        assert_includes error.message, "duplicate dashboard uid \"dup-uid\""
      end
    end
  end

  def test_transport_failure_has_query_context_and_stops_after_first_request
    calls = 0
    context = 'taskflow-waf-dashboard/taskflow-waf.json: panel 7 target "A"'
    transport = lambda do |*_arguments|
      calls += 1
      raise Errno::ECONNREFUSED, "fixture server unavailable"
    end
    with_method_stub(DashboardValidation, :get, transport) do
      error = assert_raises(RuntimeError) do
        DashboardValidation.parse_queries("http://127.0.0.1:3100", [[context, '{job="test"}'], ["second query", '{job="other"}']])
      end
      assert_includes error.message, context
      assert_includes error.message, "transport failure"
      assert_equal 1, calls
    end
  end

  def test_chart_version_changes_resolve_the_corresponding_app_version
    index = { "entries" => { "loki" => [{ "version" => "18.13.7", "appVersion" => "3.7.8" },
                                          { "version" => "18.14.0", "appVersion" => "3.8.0" }] } }
    assert_equal "3.7.8", LokiVersionValidation.app_version(index, "loki", "18.13.7")
    assert_equal "3.8.0", LokiVersionValidation.app_version(index, "loki", "18.14.0")
    assert_raises(RuntimeError) { LokiVersionValidation.app_version(index, "loki", "unknown") }
    index["entries"]["loki"].first.delete("appVersion")
    assert_raises(RuntimeError) { LokiVersionValidation.app_version(index, "loki", "18.13.7") }
  end

  def test_release_repository_resolution_and_explicit_image_tag
    release = { "kind" => "HelmRelease", "metadata" => { "name" => "loki", "namespace" => "monitoring" },
                "spec" => { "chart" => { "spec" => { "chart" => "loki", "version" => "18.13.7",
                                                    "sourceRef" => { "kind" => "HelmRepository", "name" => "grafana" } } } } }
    repository = { "kind" => "HelmRepository", "metadata" => { "name" => "grafana", "namespace" => "monitoring" },
                   "spec" => { "url" => "https://example.test/charts" } }
    index = YAML.dump("entries" => { "loki" => [{ "version" => "18.13.7", "appVersion" => "3.7.8" }] })
    requested = []
    with_method_stub(LokiVersionValidation, :get, ->(url) { requested << url; index }) do
      with_yaml_documents(release) do |release_path|
        with_yaml_documents(repository) do |repo_path|
          assert_equal "3.7.8", LokiVersionValidation.deployment_version(release_path, repo_path)
        end
      end
      release["spec"]["values"] = { "loki" => { "image" => { "tag" => "3.8.0" } } }
      with_yaml_documents(release) do |release_path|
        with_yaml_documents(repository) do |repo_path|
          assert_equal "3.8.0", LokiVersionValidation.deployment_version(release_path, repo_path)
        end
      end
    end
    assert_equal ["https://example.test/charts/index.yaml"], requested
  end

  def test_runtime_version_mismatch_requires_explicit_migration_override
    with_method_stub(LokiVersionValidation, :get, ->(_url, **_options) { JSON.generate("version" => "3.7.8") }) do
      assert_equal "3.7.8", LokiVersionValidation.check_runtime("http://127.0.0.1:3100", "v3.7.8")
      error = assert_raises(RuntimeError) { LokiVersionValidation.check_runtime("http://127.0.0.1:3100", "3.8.0") }
      assert_includes error.message, "does not match deployed version 3.8.0"
      _out, err = capture_io do
        assert_equal "3.7.8", LokiVersionValidation.check_runtime("http://127.0.0.1:3100", "3.8.0", allow_mismatch: true)
      end
      assert_includes err, "Migration override"
    end
  end

  def test_rejects_duplicate_ids_inside_collapsed_rows
    child = panel(1, 1)
    row = { "id" => 2, "title" => "Detail", "type" => "row", "collapsed" => true,
            "gridPos" => { "x" => 0, "y" => 0, "w" => 24, "h" => 1 }, "panels" => [child] }
    assert errors([row, panel(1, 1)]).any? { |error| error.include?("duplicate panel id") }
  end

  def test_collapsed_row_children_do_not_overlap_top_level_layout
    row = { "id" => 1, "title" => "Detail", "type" => "row", "collapsed" => true,
            "gridPos" => { "x" => 0, "y" => 0, "w" => 24, "h" => 1 }, "panels" => [panel(2, 1)] }
    assert_empty errors([row, panel(3, 1)])
  end

  def test_top_level_panels_must_be_stored_in_grid_order
    row = { "id" => 10, "title" => "Section", "type" => "row", "collapsed" => false,
            "gridPos" => { "x" => 0, "y" => 8, "w" => 24, "h" => 1 }, "panels" => [] }
    below = panel(2, 9)
    out_of_order = errors([panel(1), below, row])
    assert_equal 1, out_of_order.length
    assert_match(/panel 10 \(Section\): stored after panel 2 \(Count\) but placed above or left of it \(y=8, x=0\)/, out_of_order.first)
    assert_empty errors([panel(1), row, below])
    side_by_side = [panel(1), panel(2).merge("gridPos" => { "x" => 12, "y" => 0, "w" => 12, "h" => 8 })]
    assert_empty errors(side_by_side)
    assert_equal 1, errors(side_by_side.reverse).length
  end

  def test_rejects_sibling_overlap_and_out_of_bounds
    assert errors([panel(1), panel(2, 7)]).any? { |error| error.include?("grid overlaps") }
    invalid = panel(3)
    invalid["gridPos"]["x"] = 20
    assert errors([invalid]).any? { |error| error.include?("invalid gridPos") }
  end

  def test_rejects_legacy_loki_instant_flag_and_duplicate_targets
    invalid = panel(1)
    invalid["targets"][0]["instant"] = true
    invalid["targets"] << invalid["targets"][0].dup
    failures = errors([invalid])
    assert failures.any? { |error| error.include?("use queryType") }
    assert failures.any? { |error| error.include?("duplicate refId") }
  end

  def test_rejects_range_summary_even_when_query_type_is_omitted
    invalid = panel(1)
    invalid["targets"][0]["expr"] = 'sum(count_over_time({job="test"}[$__range]))'
    assert errors([invalid]).any? { |error| error.include?("summaries must be instant") }
    invalid["targets"][0]["expr"] = 'sum(count_over_time({job="test"}[${__range:raw}]))'
    assert errors([invalid]).any? { |error| error.include?("summaries must be instant") }
  end

  def test_requires_interval_and_point_budget_but_accepts_latency_resolution
    invalid = panel(1)
    invalid.delete("interval")
    invalid.delete("maxDataPoints")
    assert_equal 2, errors([invalid]).length
    invalid["targets"][0]["expr"] = 'sum(count_over_time({job="test"}[${__interval:raw}]))'
    assert_equal 2, errors([invalid]).length
    latency = panel(2)
    latency["interval"] = "1m"
    assert_empty errors([latency])
  end

  def test_metric_queries_must_filter_json_parse_errors
    unguarded = panel(1)
    unguarded["targets"][0]["expr"] = 'sum(count_over_time({job="test"} | json status="status" | status=429 [$__interval]))'
    assert errors([unguarded]).any? { |error| error.include?("without filtering parse errors") }

    guarded = panel(1)
    guarded["targets"][0]["expr"] = 'sum(count_over_time({job="test"} | json status="status" | __error__="" | status=429 [$__interval]))'
    assert_empty errors([guarded])

    second_unguarded = panel(1)
    second_unguarded["targets"][0]["expr"] =
      'sum(count_over_time({job="a"} | json | __error__="" [$__interval])) / sum(count_over_time({job="b"} | json [$__interval]))'
    assert errors([second_unguarded]).any? { |error| error.include?("without filtering parse errors") }

    evidence = panel(1)
    evidence["type"] = "logs"
    evidence["targets"][0] = { "refId" => "A", "expr" => '{job="test"} | json status="status"', "queryType" => "range" }
    assert_empty errors([evidence]), "log panels may keep malformed records visible"
  end

  def test_rejects_line_filters_a_request_header_value_can_satisfy
    probe = panel(1)
    probe["targets"][0]["expr"] = 'sum(count_over_time({job="test"} |= "\"handled request\"" != "\"/waf-healthz\"" | json status="status" | __error__="" [$__interval]))'
    assert errors([probe]).any? { |error| error.include?("/waf-healthz") && error.include?("forged") }
    audit = panel(1)
    audit["targets"][0]["expr"] = 'sum(count_over_time({job="test"} |= "\"transaction\"" | json status="status" | __error__="" [$__interval]))'
    assert errors([audit]).any? { |error| error.include?("transaction") && error.include?("forged") }

    anchored = panel(1)
    anchored["targets"][0]["expr"] =
      'sum(count_over_time({job="test"} |= "\"handled request\"" != "\"uri\":\"/waf-healthz\"" |= "\"transaction\":{" | json status="status" | __error__="" [$__interval]))'
    assert_empty errors([anchored])
  end

  def test_allows_prometheus_instant_flags_but_not_loki_query_type
    prometheus = panel(1)
    prometheus["datasource"]["type"] = "prometheus"
    prometheus["targets"][0] = { "refId" => "A", "expr" => "up", "instant" => true, "range" => false }
    assert_empty errors([prometheus])
    prometheus["targets"][0]["queryType"] = "instant"
    assert errors([prometheus]).any? { |error| error.include?("not a Prometheus option") }
  end

  def waf_dashboard_files
    Dir[File.expand_path("../../gitops/monitoring/logging/dashboards/taskflow-*.json", __dir__)].sort
  end

  def test_actual_evidence_panels_are_lazy_and_do_not_rewrite_lines
    files = waf_dashboard_files
    assert_equal 3, files.length
    evidence_count = 0
    files.each do |file|
      dashboard = JSON.parse(File.read(file))
      row = dashboard["panels"].find { |item| item["title"] == "Raw JSON evidence" }
      refute_nil row, "#{File.basename(file)} needs an evidence row"
      assert_equal true, row["collapsed"]
      row["panels"].each do |raw|
        evidence_count += 1
        assert_equal "logs", raw["type"]
        raw["targets"].each do |target|
          assert_equal "range", target["queryType"]
          assert_equal 100, target["maxLines"]
          refute_match(/\|\s*(?:line_format|unpack)\b/, target["expr"])
        end
      end
    end
    assert_equal 4, evidence_count
  end

  # Retention in days from the VMSingle and Loki HelmReleases, so the coverage
  # text the WAF dashboards show cannot drift from the settings.
  def retention_days
    vm = YAML.load_file(File.expand_path("../../gitops/monitoring/platform/release.yaml", __dir__))
             .dig("spec", "values", "vmsingle", "spec", "retentionPeriod").to_s
    loki = YAML.load_file(File.expand_path("../../gitops/monitoring/logging/loki-release.yaml", __dir__))
               .dig("spec", "values", "loki", "limits_config", "retention_period").to_s
    days = lambda do |value, unit_days|
      match = /\A(\d+)([hdwy]?)\z/.match(value) or flunk "unsupported retention #{value.inspect}"
      count = Integer(match[1]) * unit_days.fetch(match[2])
      assert_equal 0, count % 1, "retention #{value} is not a whole number of days"
      count.to_i
    end
    # VictoriaMetrics: a bare number is months; Loki: Prometheus-style duration.
    [days.call(vm, { "d" => 1, "w" => 7, "y" => 365, "" => 31 }),
     days.call(loki, { "h" => 1 / 24r, "d" => 1, "w" => 7, "y" => 365 })]
  end

  def test_waf_dashboards_expose_metric_coverage_and_filter_scope
    metric_days, log_days = retention_days
    %w[taskflow-rate-limits taskflow-waf].each do |name|
      dashboard = fixture_dashboard(name)
      heading = dashboard["panels"].find { |item| item["id"] == 100 }.fetch("title")
      assert_includes heading, "all clients"
      assert_includes heading, "metrics cover the last #{metric_days} days, logs #{log_days}"
      assert_includes heading, "Client IP filter"
      notes = dashboard["panels"].find { |item| item["title"] == "Scope, coverage, and limits" && item["type"] == "text" }
      assert_includes notes.dig("options", "content"), "which keeps **#{metric_days} days**"
      assert_includes notes.dig("options", "content"), "which keeps **#{log_days} days**"
      assert_includes notes.dig("options", "content"), "longer than #{metric_days} days"
      assert_includes notes.dig("options", "content"), "increase_pure()"
      assert_includes notes.dig("options", "content"), "healthy scrape alone does not prove"
    end
    waf = fixture_dashboard("taskflow-waf")
    empty_labels = waf["panels"].select { |p| [3, 4].include?(p["id"]) }.map { |p| p.dig("fieldConfig", "defaults", "noValue") }
    assert_equal ["No matching detections"] * 2, empty_labels
  end

  def test_blocked_sources_counts_are_neutral_and_sparse_charts_do_not_bridge_gaps
    path = File.expand_path("../../gitops/monitoring/app/dashboards/blocked-sources.json", __dir__)
    dashboard = JSON.parse(File.read(path))
    items = dashboard["panels"].to_h { |p| [p["id"], p] }
    [1, 4].each do |id|
      assert_equal "value", items[id].dig("options", "colorMode")
      assert_equal "fixed", items[id].dig("fieldConfig", "defaults", "color", "mode")
      refute items[id].dig("fieldConfig", "defaults").key?("thresholds")
    end
    [2, 3].each { |id| assert items[id].dig("fieldConfig", "defaults").key?("thresholds") }
    [5, 6].each do |id|
      assert_equal "bars", items[id].dig("fieldConfig", "defaults", "custom", "drawStyle")
      assert_equal false, items[id].dig("fieldConfig", "defaults", "custom", "spanNulls")
    end
    wrapping = items[12].dig("fieldConfig", "overrides").find { |o| o["matcher"] == { "id" => "byType", "options" => "string" } }
    assert_includes wrapping.fetch("properties"), { "id" => "custom.wrapText", "value" => true }
    assert_includes wrapping.fetch("properties"), { "id" => "custom.inspect", "value" => true }
    assert_equal 100, items[12].dig("options", "maxRowHeight")
  end

  def test_real_parser_rejects_invalid_logql_with_balanced_delimiters
    url = ENV["LOKI_URL"]
    skip "LOKI_URL required for parser integration" unless url
    assert_nil DashboardValidation.parse_query(url, 'sum(count_over_time({job="test"}[$__range]))')
    refute_nil DashboardValidation.parse_query(url, 'sum(count_over_time({job="test"}[5m])) + invalid()')
    # Structurally valid label_values wrappers still need LogQL parsing to
    # detect missing commas between matcher expressions.
    selector = DashboardValidation.label_values_selector('label_values({job="test" application="backend"}, application)')
    refute_nil DashboardValidation.parse_query(url, selector)
    assert_nil DashboardValidation.parse_query(url, 'sum(count_over_time({job="test"}[${__range:raw}]))')
  end

  def test_raw_queries_preserve_stored_json_and_exclude_unrelated_records
    url = ENV["LOKI_URL"]
    skip "LOKI_URL required for evidence integration" unless url
    access = lambda do |uri, status, ip, zone = nil|
      # Caddy writes the resolved client IP in request.client_ip on every record and also as a
      # top-level field on the proxied (non-probe) routes.
      record = { "msg" => "handled request", "request" => { "uri" => uri, "method" => "GET", "client_ip" => ip },
                 "status" => status, "client_ip" => ip, "extra_evidence" => "preserve this field" }
      record["rate_limit_zone"] = zone if zone
      record["resp_headers"] = { "Retry-After" => ["60"] } if zone
      JSON.generate(record)
    end
    audit = JSON.generate("transaction" => { "client_ip" => "198.51.100.1" },
                          "messages" => [{ "error_message" => "fixture detection" }],
                          "extra_evidence" => "preserve this field")
    limiter = access.call("/api/v1/auth/login", 429, "198.51.100.1", "authentication")
    upstream = access.call("/api/upstream", 429, "198.51.100.2")
    identity = access.call("/", 200, "10.42.0.17")
    probe = access.call("/waf-healthz", 200, "10.42.0.18")
    timestamp = (Time.now.to_r * 1_000_000_000).to_i
    labels = { "job" => "coraza-waf", "container" => "waf",
               "application" => "dashboard-validation", "pod" => "dashboard-validation-waf" }
    values = [audit, limiter, upstream, identity, probe].each_with_index.map do |line, index|
      [(timestamp + index).to_s, line]
    end
    # A different application must not leak through the evidence panel filter.
    payload = { "streams" => [{ "stream" => labels, "values" => values },
                              { "stream" => labels.merge("application" => "other-application"),
                                "values" => [[timestamp.to_s, limiter]] }] }
    uri = URI.join(url, "/loki/api/v1/push")
    http = Net::HTTP.new(uri.host, uri.port, nil)
    http.open_timeout = 2
    http.read_timeout = 10
    pushed = http.post(uri.request_uri, JSON.generate(payload), "Content-Type" => "application/json")
    assert_equal "204", pushed.code, pushed.body

    expected = {
      "Raw WAF detection records" => [audit],
      "Raw access records" => [limiter, upstream, identity],
      "Raw rate-limited access records" => [limiter],
      "Raw pod-CIDR identity records" => [identity]
    }
    waf_dashboard_files.each do |file|
      row = JSON.parse(File.read(file))["panels"].find { |item| item["title"] == "Raw JSON evidence" }
      row["panels"].each do |raw|
        query = raw["targets"].first["expr"].gsub("$application", "dashboard-validation").gsub("$pod", "dashboard-validation-waf").gsub("$client_ip", ".*")
        response = DashboardValidation.get(url, "/loki/api/v1/query_range",
                                           "query" => query, "start" => (timestamp - 60_000_000_000).to_s,
                                           "end" => (timestamp + 1_000_000_000).to_s, "limit" => "100")
        assert_equal "200", response.code, response.body
        lines = JSON.parse(response.body).fetch("data").fetch("result").flat_map do |stream|
          stream.fetch("values").map(&:last)
        end
        assert_equal expected.fetch(raw["title"]).sort, lines.sort, raw["title"]
      end
    end
  end

  FIXTURE_APPLICATION = "dashboard-fixture-app"

  def fixture_dashboard(name)
    JSON.parse(File.read(File.expand_path("../../gitops/monitoring/logging/dashboards/#{name}.json", __dir__)))
  end

  def fixture_panel_expr(dashboard, id, ref = "A")
    panel = dashboard["panels"].find { |p| p["id"] == id } ||
            dashboard["panels"].flat_map { |p| p["panels"] || [] }.find { |p| p["id"] == id }
    raise "panel #{id} missing" unless panel
    panel["targets"].find { |t| t["refId"] == ref }.fetch("expr")
  end

  def fixture_query(dashboard, id, replacements)
    replacements.reduce(fixture_panel_expr(dashboard, id)) { |expr, (key, value)| expr.gsub(key, value) }
  end

  def fixture_base_query
    { "$__range" => "1h", "$__interval" => "1m", "$application" => FIXTURE_APPLICATION, "$pod" => ".*" }
  end

  def instant_vector(url, expr, context)
    response = DashboardValidation.get(url, "/loki/api/v1/query", "query" => expr)
    parsed = JSON.parse(response.body)
    raise "#{context}: query failed: #{parsed['error']}" unless parsed["status"] == "success"
    parsed.dig("data", "result").to_h do |row|
      [row["metric"].reject { |key, _| key == "__name__" }, row.dig("value", 1).to_f]
    end
  rescue JSON::ParserError
    raise "#{context}: non-JSON response: #{response.body[0, 200]}"
  end

  def push_access_fixtures(url)
    base_ts = Time.now.to_i * 1_000_000_000
    sequence = 0
    lines = []
    add = lambda do |client_ip, status, uri, zone, user_agent, with_ua: true|
      sequence += 1
      record = {
        "level" => "info", "msg" => "handled request", "seq" => sequence,
        "request" => { "method" => "GET", "host" => "www.jokelab.dev", "uri" => uri, "client_ip" => client_ip,
                       "headers" => with_ua ? { "User-Agent" => [user_agent] } : {} },
        "status" => status, "client_ip" => client_ip, "duration" => 0.001
      }
      record["rate_limit_zone"] = zone if zone
      lines << [(base_ts + sequence * 1000).to_s, JSON.generate(record)]
    end
    120.times { add.call("198.51.100.10", 429, "/j2ee.zip", "general", "scan-bot/1.0") }
    2.times { add.call("198.51.100.10", 200, "/api/v1/appointments", nil, "scan-bot/1.0") }
    add.call("198.51.100.10", 403, "/login.php", nil, "scan-bot/1.0")
    3.times { add.call("198.51.100.20", 429, "/other", nil, nil, with_ua: false) }
    sequence += 1
    audit1 = {
      "msg" => "audit", "seq" => sequence,
      "transaction" => { "client_ip" => "198.51.100.10", "is_interrupted" => true,
                         "request" => { "method" => "GET", "uri" => "/j2ee.zip" } },
      "messages" => [{ "error_message" => '[client "198.51.100.10"] Coraza: Warning. Restricted File Access Attempt [file "@owasp_crs/..."] [id "930130"] [msg "Restricted File Access Attempt"]' }]
    }
    sequence += 1
    audit2 = {
      "msg" => "audit", "seq" => sequence,
      "transaction" => { "client_ip" => "198.51.100.10", "is_interrupted" => false,
                         "request" => { "method" => "GET", "uri" => "/api/login" } },
      "messages" => [{ "error_message" => '[client "198.51.100.10"] Coraza: Warning. SQL Injection Attempt [file "@owasp_crs/..."] [id "942100"] [msg "SQL Injection Attempt"]' }]
    }
    sequence += 1
    lines << [(base_ts + sequence * 1000).to_s, '{"msg":"handled request","status":429']

    labels = { "job" => "coraza-waf", "container" => "waf",
               "application" => FIXTURE_APPLICATION, "pod" => "dashboard-fixture-waf" }
    audit_labels1 = { "job" => "coraza-waf", "application" => FIXTURE_APPLICATION,
                      "pod" => "dashboard-fixture-waf", "rule_id" => "930130" }
    audit_labels2 = { "job" => "coraza-waf", "application" => FIXTURE_APPLICATION,
                      "pod" => "dashboard-fixture-waf", "rule_id" => "942100" }

    payload = { "streams" => [
      { "stream" => labels, "values" => lines },
      { "stream" => audit_labels1, "values" => [[(base_ts + (sequence - 2) * 1000).to_s, JSON.generate(audit1)]] },
      { "stream" => audit_labels2, "values" => [[(base_ts + (sequence - 1) * 1000).to_s, JSON.generate(audit2)]] }
    ] }
    uri = URI.join(url, "/loki/api/v1/push")
    http = Net::HTTP.new(uri.host, uri.port, nil)
    http.open_timeout = 2
    http.read_timeout = 10
    pushed = http.post(uri.request_uri, JSON.generate(payload), "Content-Type" => "application/json")
    assert_equal "204", pushed.code, pushed.body
  end

  def test_dashboard_queries_with_fixtures
    url = ENV["LOKI_URL"]
    skip "LOKI_URL required for fixture query integration" unless url
    push_access_fixtures(url)

    rate = fixture_dashboard("taskflow-rate-limits")
    access = fixture_dashboard("taskflow-access-logs")
    waf = fixture_dashboard("taskflow-waf")

    totals = instant_vector(url, fixture_query(rate, 101, fixture_base_query.merge("$client_ip" => ".*")), "rate-limits total")
    assert_equal 126.0, totals.fetch({}), "totals must exclude the malformed record via the __error__ guard"

    only_a = instant_vector(url, fixture_query(rate, 101, fixture_base_query.merge("$client_ip" => "198.51.100.10")), "rate-limits total filtered")
    assert_equal 123.0, only_a.fetch({})

    statuses = instant_vector(url, fixture_query(rate, 20, fixture_base_query.merge("$client_ip" => ".*")), "status breakdown")
    assert_equal 2.0, statuses.fetch({ "status" => "200" })
    assert_equal 1.0, statuses.fetch({ "status" => "403" })
    assert_equal 123.0, statuses.fetch({ "status" => "429" })

    zones = instant_vector(url, fixture_query(rate, 21, fixture_base_query.merge("$client_ip" => ".*")), "zone breakdown")
    assert_equal 120.0, zones.values.sum, "only zone-carrying 429s count as Caddy rejections"
    assert_equal({ { "zone" => "#{FIXTURE_APPLICATION} / general" } => 120.0 }, zones, "zone bars must name application and zone")

    categories = instant_vector(url, fixture_query(rate, 22, fixture_base_query.merge("$client_ip" => ".*")), "path categories")
    assert_equal 120.0, categories.fetch({ "category" => "Archive/backup" })
    assert_equal 3.0, categories.fetch({ "category" => "Other" })

    agents = instant_vector(url, fixture_query(rate, 23, fixture_base_query.merge("$client_ip" => ".*")), "user agents")
    assert_equal 120.0, agents.fetch({ "user_agent" => "scan-bot/1.0" })
    assert_equal 3.0, agents.fetch({ "user_agent" => "(missing)" })

    access_status = instant_vector(url, fixture_query(access, 3, fixture_base_query.merge("$client_ip" => "198.51.100.20")), "access status filtered")
    assert_equal 3.0, access_status.fetch({ "status" => "429" })

    waf_detections = instant_vector(url, fixture_query(waf, 101, fixture_base_query.merge("$client_ip" => "198.51.100.10")), "waf detections")
    assert_equal 2.0, waf_detections.fetch({})

    waf_interrupted = instant_vector(url, fixture_query(waf, 102, fixture_base_query.merge("$client_ip" => "198.51.100.10")), "waf interrupted")
    assert_equal 1.0, waf_interrupted.fetch({})

    waf_not_interrupted = instant_vector(url, fixture_query(waf, 103, fixture_base_query.merge("$client_ip" => "198.51.100.10")), "waf not interrupted")
    assert_equal 1.0, waf_not_interrupted.fetch({})

    waf_share = instant_vector(url, fixture_query(waf, 16, fixture_base_query.merge("$client_ip" => "198.51.100.10")), "waf interruption rate")
    assert_equal 50.0, waf_share.fetch({})

    waf_rules = instant_vector(url, fixture_query(waf, 3, fixture_base_query.merge("$client_ip" => "198.51.100.10")), "waf rules")
    assert_equal 1.0, waf_rules.fetch({ "rule" => "930130: Restricted File Access Attempt" })
    assert_equal 1.0, waf_rules.fetch({ "rule" => "942100: SQL Injection Attempt" })

    waf_categories = instant_vector(url, fixture_query(waf, 4, fixture_base_query.merge("$client_ip" => "198.51.100.10")), "waf categories")
    assert_equal 1.0, waf_categories.fetch({ "category" => "File access / LFI (930xxx)" })
    assert_equal 1.0, waf_categories.fetch({ "category" => "SQL injection" })

    waf_ips = instant_vector(url, fixture_query(waf, 6, fixture_base_query.merge("$client_ip" => "198.51.100.10")), "waf source IPs")
    assert_equal 2.0, waf_ips.fetch({ "client_ip" => "198.51.100.10" })

    raw_expr = fixture_query(access, 10, fixture_base_query.merge("$client_ip" => ".*"))
    response = DashboardValidation.get(url, "/loki/api/v1/query_range",
                                       "query" => raw_expr,
                                       "start" => ((Time.now.to_i - 3600).to_s + "000000000"),
                                       "end" => ((Time.now.to_i + 1).to_s + "000000000"),
                                       "limit" => "100")
    parsed = JSON.parse(response.body)
    assert_equal "success", parsed["status"], parsed["error"]
    entries = parsed.dig("data", "result").sum { |stream| stream["values"].length }
    assert_equal 100, entries, "evidence panels display at most 100 records while totals count all matches"
  end

  SPOOF_APPLICATION = "dashboard-spoof-app"

  # Caddy logs every request header value verbatim (as a JSON string array). A client that sends a
  # header whose value is "/waf-healthz" or "transaction" must neither disappear from the access-log
  # and rate-limit panels nor inflate the WAF audit-record series, while real probes stay excluded.
  def push_spoof_fixtures(url)
    base_ts = Time.now.to_i * 1_000_000_000
    sequence = 0
    lines = []
    access = lambda do |client_ip, uri, status, headers: {}, zone: nil, top_level_ip: true|
      sequence += 1
      record = {
        "level" => "info", "msg" => "handled request", "seq" => sequence,
        "request" => { "remote_ip" => "127.0.0.1", "client_ip" => client_ip, "method" => "GET", "host" => "www.jokelab.dev",
                       "uri" => uri, "headers" => headers },
        "status" => status, "duration" => 0.001
      }
      # The /waf-healthz handler has no log_append, so its records carry no top-level client_ip.
      record["client_ip"] = client_ip if top_level_ip
      record["rate_limit_zone"] = zone if zone
      lines << [(base_ts + sequence * 1000).to_s, JSON.generate(record)]
    end
    access.call("198.51.100.1", "/", 200, headers: { "User-Agent" => ["Mozilla/5.0"] })
    access.call("203.0.113.66", "/api?q=1+UNION+SELECT+1", 403, headers: { "X-Probe" => ["/waf-healthz"] })
    access.call("203.0.113.66", "/api/v1/auth/login", 429, headers: { "Referer" => ["/waf-healthz"] }, zone: "authentication")
    access.call("10.42.0.77", "/", 200, headers: { "Referer" => ["/waf-healthz"] })
    access.call("203.0.113.54", "/waf-healthz?x=1", 200, top_level_ip: false)
    access.call("203.0.113.67", "/", 200, headers: { "User-Agent" => ["transaction"] })
    access.call("10.42.0.1", "/waf-healthz", 200, top_level_ip: false) # the kubelet probe
    sequence += 1
    audit = { "transaction" => { "client_ip" => "203.0.113.99", "is_interrupted" => true,
                                 "request" => { "method" => "GET", "uri" => "/x" } },
              "messages" => [{ "error_message" => '[client "203.0.113.99"] Coraza: Warning. X [id "942100"] [msg "SQL"]' }] }
    lines << [(base_ts + (sequence + 1) * 1000).to_s, JSON.generate(audit)]
    labels = { "job" => "coraza-waf", "container" => "waf", "application" => SPOOF_APPLICATION, "pod" => "dashboard-spoof-waf" }
    uri = URI.join(url, "/loki/api/v1/push")
    http = Net::HTTP.new(uri.host, uri.port, nil)
    http.open_timeout = 2
    http.read_timeout = 10
    pushed = http.post(uri.request_uri, JSON.generate("streams" => [{ "stream" => labels, "values" => lines }]),
                       "Content-Type" => "application/json")
    assert_equal "204", pushed.code, pushed.body
  end

  def test_client_headers_cannot_hide_requests_or_inflate_the_audit_series
    url = ENV["LOKI_URL"]
    skip "LOKI_URL required for fixture query integration" unless url
    push_spoof_fixtures(url)
    rate = fixture_dashboard("taskflow-rate-limits")
    access = fixture_dashboard("taskflow-access-logs")
    waf = fixture_dashboard("taskflow-waf")
    base = { "$__range" => "1h", "$__interval" => "1h", "$application" => SPOOF_APPLICATION, "$pod" => ".*" }

    all = base.merge("$client_ip" => ".*")
    # Six client requests; the kubelet probe is the only record that is not counted.
    assert_equal 6.0, instant_vector(url, fixture_query(rate, 101, all), "total requests").fetch({})
    statuses = instant_vector(url, fixture_query(rate, 20, all), "status breakdown")
    assert_equal({ { "status" => "200" } => 4.0, { "status" => "403" } => 1.0, { "status" => "429" } => 1.0 }, statuses)
    outcomes = instant_vector(url, fixture_query(access, 6, all), "access outcomes")
    assert_equal 6.0, outcomes.values.sum
    ips = instant_vector(url, fixture_query(access, 7, all), "top client IPs")
    assert_equal({ { "client_ip" => "203.0.113.66" } => 2.0, { "client_ip" => "198.51.100.1" } => 1.0,
                   { "client_ip" => "10.42.0.77" } => 1.0, { "client_ip" => "203.0.113.54" } => 1.0,
                   { "client_ip" => "203.0.113.67" } => 1.0 }, ips,
                 "clients with a /waf-healthz header value stay visible; /waf-healthz?x=1 carries request.client_ip; probes are excluded")
    routes = instant_vector(url, fixture_query(access, 5, all), "route groups")
    assert_equal 6.0, routes.values.sum, "the route-group panel filters probes like the others"

    spoofer = base.merge("$client_ip" => "203.0.113.66")
    assert_equal 2.0, instant_vector(url, fixture_query(rate, 101, spoofer), "spoofer total").fetch({})
    assert_equal 50.0, instant_vector(url, fixture_query(rate, 204, spoofer), "spoofer rate-limit share").fetch({})
    assert_equal 1.0, instant_vector(url, fixture_query(rate, 11, all), "identity drift").fetch({}),
                 "an in-cluster client with a /waf-healthz header must still count; the probe from 10.42.0.1 must not"

    # Only the one real audit record counts. The access lines with a "transaction" User-Agent do not.
    series = instant_vector(url, fixture_query(waf, 1, all), "audit series")
    assert_equal({ { "application" => SPOOF_APPLICATION } => 1.0 }, series)
    assert_equal 1.0, instant_vector(url, fixture_query(waf, 101, all), "detections").fetch({})
  end

  def test_provisioning_accepts_matching_render
    source = provisioning_source("one.json", provisioning_dashboard("one"))
    configmap = provisioning_configmap(name: "one-dashboard", key: "one.json", dashboard: source.fetch(:dashboard))
    assert_empty DashboardProvisioningValidation.check([source], [configmap], "fixture")
  end

  def test_provisioning_rejects_unprovisioned_sources
    source = provisioning_source("one.json", provisioning_dashboard("one"))
    failures = DashboardProvisioningValidation.check([source], [], "fixture")
    assert failures.any? { |error| error.include?("one.json") && error.include?("not provisioned") }
  end

  def test_provisioning_rejects_content_drift_and_wrong_namespace
    source = provisioning_source("one.json", provisioning_dashboard("one"))
    configmap = provisioning_configmap(name: "one-dashboard", key: "one.json",
                                       dashboard: provisioning_dashboard("drifted"), namespace: "default")
    failures = DashboardProvisioningValidation.check([source], [configmap], "fixture")
    assert failures.any? { |error| error.include?("does not match") }
    assert failures.any? { |error| error.include?("monitoring namespace") }
  end

  def test_provisioning_rejects_missing_label_bundled_json_and_stray_dashboards
    source = provisioning_source("one.json", provisioning_dashboard("one"))
    unlabeled = provisioning_configmap(name: "one-dashboard", key: "one.json",
                                       dashboard: source.fetch(:dashboard), labels: {})
    assert DashboardProvisioningValidation.check([source], [unlabeled], "fixture").any? { |error|
      error.include?("not provisioned")
    }

    bundled = provisioning_configmap(name: "one-dashboard", key: "one.json",
                                     dashboard: source.fetch(:dashboard), data: { "extra.json" => "{}" })
    assert DashboardProvisioningValidation.check([source], [bundled], "fixture").any? { |error|
      error.include?("exactly one dashboard JSON entry")
    }

    stray = provisioning_configmap(name: "stray", key: "stray.json", dashboard: provisioning_dashboard("stray"))
    assert DashboardProvisioningValidation.check([source], [stray], "fixture").any? { |error|
      error.include?("no source file provides it")
    }
  end

  def test_provisioning_rejects_invalid_folder_annotations
    source = provisioning_source("one.json", provisioning_dashboard("one"))
    ["", " Security", "/Security", "../Security", "Security/", "Security\\Nested"].each do |folder|
      configmap = provisioning_configmap(name: "one-dashboard", key: "one.json",
                                         dashboard: source.fetch(:dashboard), folder: folder)
      assert DashboardProvisioningValidation.check([source], [configmap], "fixture").any? { |error|
        error.include?("grafana_folder")
      }, "expected #{folder.inspect} to be rejected"
    end
    nested = provisioning_configmap(name: "one-dashboard", key: "one.json",
                                    dashboard: source.fetch(:dashboard), folder: "Security/Nested")
    assert_empty DashboardProvisioningValidation.check([source], [nested], "fixture")
  end

  def test_provisioning_rejects_duplicate_rendering
    source = provisioning_source("one.json", provisioning_dashboard("one"))
    first = provisioning_configmap(name: "a-dashboard", key: "one.json", dashboard: source.fetch(:dashboard))
    second = provisioning_configmap(name: "b-dashboard", key: "one.json", dashboard: source.fetch(:dashboard))
    assert DashboardProvisioningValidation.check([source], [first, second], "fixture").any? { |error|
      error.include?("more than once")
    }
  end

  def test_provisioning_integration_passes_when_dashboards_directory_is_wired
    with_kustomize_fixture(["dashboards", "other.yaml"]) do |directory|
      out, = capture_io { DashboardProvisioningValidation.run(directory, [provisioning_tree]) }
      assert_includes out, "1 dashboards"
    end
  end

  def test_provisioning_integration_fails_when_parent_omits_dashboards
    with_kustomize_fixture(["other.yaml"]) do |directory|
      error = assert_raises(RuntimeError) { DashboardProvisioningValidation.run(directory, [provisioning_tree]) }
      assert_includes error.message, "fixture.json"
      assert_includes error.message, "not provisioned"
    end
  end

  def test_provisioning_reports_kustomize_failures
    with_kustomize_fixture(["missing.yaml"]) do |directory|
      error = assert_raises(RuntimeError) { DashboardProvisioningValidation.run(directory, [provisioning_tree]) }
      assert_includes error.message, "kubectl kustomize failed"
    end
  end
end
