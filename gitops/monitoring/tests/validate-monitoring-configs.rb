#!/usr/bin/env ruby
# Render the pinned Helm charts, not just the values YAML. This catches unknown
# value paths, Helm tpl failures, and missing operator CR wiring. No cluster I/O.
require "yaml"
require "tempfile"
require "open3"

ROOT = File.expand_path("../../..", __dir__)

def assert(condition, message)
  raise message unless condition
end

def render(release_path, repository_path)
  release = YAML.load_file(File.join(ROOT, release_path))
  chart = release.fetch("spec").fetch("chart").fetch("spec")
  repos = YAML.load_stream(File.read(File.join(ROOT, repository_path))).compact
  repository = repos.find { |r| r.dig("metadata", "name") == chart.dig("sourceRef", "name") }
  raise "repository not found for #{release_path}" unless repository
  Tempfile.create(["monitoring-values-", ".yaml"]) do |values|
    values.write(release.fetch("spec").fetch("values").to_yaml)
    values.flush
    output, error, status = Open3.capture3(
      "helm", "template", release.dig("metadata", "name"), chart.fetch("chart"),
      "--repo", repository.dig("spec", "url"), "--version", chart.fetch("version"),
      "--namespace", release.dig("metadata", "namespace"), "--values", values.path
    )
    raise "Helm render failed for #{release_path}: #{error}" unless status.success?
    [release, YAML.load_stream(output).compact]
  end
end

def resource(documents, kind, name)
  documents.find { |d| d["kind"] == kind && d.dig("metadata", "name") == name } or
    raise "rendered #{kind}/#{name} not found"
end

begin
  alloy_release, alloy = render("gitops/monitoring/logging/alloy-release.yaml", "gitops/monitoring/logging/repositories.yaml")
  assert(alloy_release.dig("spec", "upgrade", "serverSideApply") == "disabled", "Alloy strategy migration requires strategic merge, not SSA")
  deployment = resource(alloy, "Deployment", "alloy")
  assert(deployment.dig("spec", "replicas") == 1, "Alloy must have one PVC writer")
  assert(deployment.dig("spec", "strategy", "type") == "Recreate", "Alloy must not surge with a shared WAL")
  assert(!deployment.dig("spec", "strategy").key?("rollingUpdate"), "Recreate must not retain rollingUpdate fields")
  config = resource(alloy, "ConfigMap", "alloy").fetch("data").fetch("config.alloy")
  assert(config.include?("drop_malformed = true"), "audit parsing must fail closed")
  assert(!config.include?("$1=REDACTED"), "redaction must replace values, not names")
  container = deployment.dig("spec", "template", "spec", "containers").find { |c| c["name"] == "alloy" }
  assert(container.fetch("args").include?("--disable-reporting"), "Alloy must not send usage statistics to Grafana Labs")
  puts "  OK rendered Alloy: exclusive WAL writer, Helm tpl, audit safety guards, no usage reporting"

  _, loki = render("gitops/monitoring/logging/loki-release.yaml", "gitops/monitoring/logging/repositories.yaml")
  loki_config = YAML.safe_load(resource(loki, "ConfigMap", "loki").fetch("data").fetch("config.yaml"))
  assert(loki_config.dig("analytics", "reporting_enabled") == false, "Loki must not send usage statistics to Grafana Labs")
  puts "  OK rendered Loki: no usage reporting"

  release, stack = render("gitops/monitoring/platform/release.yaml", "gitops/monitoring/platform/repository.yaml")
  name = release.dig("metadata", "name")
  tsdb = resource(stack, "VMSingle", name).fetch("spec")
  assert(tsdb.dig("extraArgs", "memory.allowedBytes") == "384MiB", "TSDB caches must leave recovery/query headroom")
  assert(!tsdb.fetch("extraArgs").key?("memory.allowedPercent"), "use a fixed cache budget, not a share of the limit")
  assert(tsdb.dig("extraArgs", "search.maxConcurrentRequests") == "4", "TSDB query concurrency must be bounded")
  assert(tsdb.dig("extraArgs", "search.maxMemoryPerQuery") == "64MiB", "TSDB per-query memory must be bounded")
  assert(release.dig("spec", "upgrade", "serverSideApply") == "disabled", "Grafana strategy migration requires strategic merge, not SSA")
  evaluator = resource(stack, "VMAlert", name).fetch("spec")
  assert(!evaluator.fetch("extraArgs", {}).key?("notifier.blackhole"), "notifier.blackhole would discard every alert (REL-01)")
  notifiers = evaluator.fetch("notifiers", [])
  assert(notifiers.length == 1 && notifiers.first["url"].include?("vmalertmanager-#{name}"), "vmalert must notify the stack's VMAlertmanager")
  assert(evaluator["selectAllByDefault"] == true, "recording rules must be selected")
  assert(evaluator.dig("datasource", "url").end_with?("/vmsingle"), "rule queries must use the VMSingle prefix")
  assert(evaluator.dig("remoteWrite", "url").end_with?("/vmsingle/api/v1/write"), "recording results need a remote-write target")
  assert(evaluator.dig("extraArgs", "remoteWrite.disablePathAppend") == "true", "do not append a second API path")
  alertmanager = resource(stack, "VMAlertmanager", name).fetch("spec")
  assert(alertmanager["replicaCount"] == 1, "one Alertmanager replica on a single node")
  assert(alertmanager["secrets"] == ["alertmanager-receivers"], "receiver URLs must come from the SOPS Secret")
  assert(alertmanager.dig("resources", "limits", "memory"), "Alertmanager needs a memory limit")
  am_config = release.dig("spec", "values", "alertmanager", "config")
  assert(am_config.dig("route", "receiver") == "blackhole", "untuned bundled alerts must not page by default")
  urls = am_config.fetch("receivers").flat_map { |r| r.fetch("webhook_configs", []) }
  assert(urls.all? { |w| w["url_file"]&.start_with?("/etc/vm/secrets/alertmanager-receivers/") && !w.key?("url") },
         "receiver URLs must be read from the mounted Secret, never written into Git")
  assert(am_config.dig("route", "routes").first["receiver"] == "blackhole", "Watchdog must not page until a dead-man's switch exists")
  assert(release.dig("spec", "values", "defaultRules", "enabled") != false, "bundled recording rules must remain enabled")

  agent = resource(stack, "VMAgent", name).fetch("spec")
  storage = agent.dig("statefulStorage", "volumeClaimTemplate", "spec")
  assert(agent["statefulMode"] == true, "vmagent queue must survive pod replacement")
  assert(storage && storage["storageClassName"] == "proxmox-csi", "queue PVC storage class missing")
  assert(storage["accessModes"] == ["ReadWriteOnce"], "queue PVC access mode missing")
  assert(storage.dig("resources", "requests", "storage") == "2Gi", "queue PVC must leave room above the 1Gi queue cap")
  assert(agent.dig("extraArgs", "remoteWrite.maxDiskUsagePerURL") == "1073741824", "queue must be byte-bounded")
  assert(agent.dig("extraArgs", "memory.allowedBytes") == "128MiB", "vmagent internal memory must leave process headroom")
  assert(agent.dig("resources", "limits", "memory") == "512Mi", "vmagent needs startup/backlog memory headroom")

  grafana = resource(stack, "Deployment", "#{name}-grafana")
  assert(grafana.dig("spec", "strategy", "type") == "Recreate", "SQLite PVC must not have overlapping Grafana writers")
  assert(!grafana.dig("spec", "strategy").key?("rollingUpdate"), "Grafana Recreate must not retain rollingUpdate fields")
  ini = resource(stack, "ConfigMap", "#{name}-grafana").fetch("data").fetch("grafana.ini")
  security = ini[/^\[security\]\n(.*?)(?=^\[|\z)/m, 1].to_s
  assert(security.match?(/^cookie_secure = true$/), "Grafana HTTPS cookies must be Secure")
  assert(security.match?(/^cookie_samesite = lax$/), "GitHub OAuth requires a compatible SameSite policy")
  metrics = ini[/^\[metrics\]\n(.*?)(?=^\[|\z)/m, 1].to_s
  assert(metrics.match?(/^enabled = false$/), "Grafana /metrics is reachable through the public HTTPRoute; keep it off (or authenticated)")
  assert(stack.none? { |d| d["kind"] == "VMServiceScrape" && d.dig("metadata", "name") == "#{name}-grafana" }, "do not scrape a disabled Grafana /metrics endpoint")
  public_dashboards = ini[/^\[public_dashboards\]\n(.*?)(?=^\[|\z)/m, 1].to_s
  assert(public_dashboards.match?(/^enabled = false$/), "public dashboards would serve dashboards and their data without a login")
  analytics = ini[/^\[analytics\]\n(.*?)(?=^\[|\z)/m, 1].to_s
  %w[reporting_enabled check_for_updates check_for_plugin_updates].each do |key|
    assert(analytics.match?(/^#{key} = false$/), "Grafana analytics.#{key} must stay off (no calls to Grafana Labs)")
  end
  puts "  OK rendered stack: rule evaluator/write path, persistent bounded queue, SQLite rollout, secure cookies, no public dashboards or usage reporting"
rescue StandardError => error
  warn error.message
  exit 1
end
