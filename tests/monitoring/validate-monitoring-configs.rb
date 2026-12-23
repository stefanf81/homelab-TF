#!/usr/bin/env ruby
# Render the pinned Helm charts, not just the values YAML. This catches unknown
# value paths, Helm tpl failures, and missing operator CR wiring. No cluster I/O.
require "yaml"
require "tempfile"
require "open3"
require_relative "chart_source"

ROOT = File.expand_path("../..", __dir__)

def assert(condition, message)
  raise message unless condition
end

# The release's chart, from its HelmRepository or OCIRepository (chart_source.rb).
def render(release_path, sources_path)
  ChartSource.render(File.join(ROOT, release_path), File.join(ROOT, sources_path))
end

def resource(documents, kind, name)
  documents.find { |d| d["kind"] == kind && d.dig("metadata", "name") == name } or
    raise "rendered #{kind}/#{name} not found"
end

def build(path)
  output, error, status = Open3.capture3("kubectl", "kustomize", File.join(ROOT, path))
  assert(status.success?, "kubectl kustomize #{path} failed: #{error}")
  YAML.load_stream(output).compact
end

begin
  cluster = build("gitops/clusters/taskflow")
  platform = resource(cluster, "Kustomization", "monitoring").fetch("spec")
  app = resource(cluster, "Kustomization", "monitoring-app").fetch("spec")
  assert(platform["wait"] == true && app.fetch("dependsOn").any? { |dep| dep == { "name" => "monitoring" } },
         "monitoring-app must wait for monitoring to install the VictoriaMetrics CRDs")
  platform_docs = build(platform.fetch("path"))
  resource(platform_docs, "HelmRelease", "victoria-metrics-k8s-stack")
  assert(platform_docs.none? { |doc| doc["apiVersion"].start_with?("operator.victoriametrics.com/") },
         "the monitoring platform cannot apply custom resources from the CRDs it installs")
  app_docs = build(app.fetch("path"))
  %w[apiserver-dashboard container-memory].each { |name| resource(app_docs, "VMRule", name) }
  puts "  OK Flux monitoring: VictoriaMetrics rules are applied after the platform CRDs"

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
  grafana_pod = grafana.dig("spec", "template", "spec")
  grafana_namespace = grafana.dig("metadata", "namespace")
  grafana_sa = resource(stack, "ServiceAccount", grafana_pod.fetch("serviceAccountName"))
  assert(grafana_sa.dig("metadata", "namespace") == grafana_namespace, "Grafana must use its service account in monitoring")
  assert(grafana_pod["automountServiceAccountToken"] == true, "Grafana provisioning containers need Kubernetes API credentials")

  bindings = (stack + platform_docs).select do |doc|
    %w[RoleBinding ClusterRoleBinding].include?(doc["kind"]) && doc.fetch("subjects", []).any? do |subject|
      subject["kind"] == "ServiceAccount" && subject["name"] == grafana_pod["serviceAccountName"] &&
        (subject["namespace"] || doc.dig("metadata", "namespace")) == grafana_namespace
    end
  end
  binding = resource(bindings, "RoleBinding", "grafana-provisioning")
  assert(bindings == [binding] && binding.dig("metadata", "namespace") == grafana_namespace,
         "Grafana must have only the namespaced provisioning binding")
  assert(binding.dig("roleRef", "kind") == "Role", "Grafana provisioning must bind a namespaced Role")
  role = resource(platform_docs, "Role", binding.dig("roleRef", "name"))
  assert(role.dig("metadata", "namespace") == grafana_namespace &&
         role.fetch("rules") == [{ "apiGroups" => [""], "resources" => ["configmaps"], "verbs" => %w[get list watch] }],
         "Grafana provisioning may only read ConfigMaps in monitoring")

  dashboard_sidecar = grafana_pod.fetch("containers").find { |c| c["name"] == "grafana-sc-dashboard" }
  datasource_init = grafana_pod.fetch("initContainers").find { |c| c["name"] == "grafana-init-sc-datasources" }
  [dashboard_sidecar, datasource_init].each do |container|
    assert(container, "Grafana needs the dashboard sidecar and the datasource init container")
    env = container.fetch("env").to_h { |entry| [entry["name"], entry["value"]] }
    assert(env["RESOURCE"] == "configmap" && env["NAMESPACE"] == grafana_namespace,
           "#{container.fetch('name')} must discover only ConfigMaps in monitoring")
  end
  # Grafana collects datasources once, before it starts, and Reloader ignores new
  # ConfigMaps: each hand-written one must be applied together with the release.
  resource(platform_docs, "ConfigMap", "taskflow-waf-loki-datasource")
  other_docs = %w[monitoring-app monitoring-logging].flat_map do |layer|
    build(resource(cluster, "Kustomization", layer).dig("spec", "path"))
  end
  late = other_docs.select { |doc| doc.dig("metadata", "labels", "grafana_datasource") }
  assert(late.empty?, "datasource ConfigMaps must be in the monitoring platform layer: #{late.map { |doc| doc.dig('metadata', 'name') }}")
  reloader = resource(cluster, "Kustomization", "reloader").fetch("spec")
  reloader_release = resource(build(reloader.fetch("path")), "HelmRelease", "reloader")
  assert(reloader_release.dig("spec", "values", "reloader", "namespaces").include?(grafana_namespace), "Reloader must watch monitoring")
  assert(reloader.fetch("dependsOn").any? { |dep| dep["name"] == "monitoring" && dep["readyExpr"].to_s.include?("inventory") },
         "Reloader needs the monitoring namespace to exist, not a healthy monitoring stack")
  puts "  OK Grafana provisioning: dashboard and datasource containers read only ConfigMaps in monitoring"

  ini = resource(stack, "ConfigMap", "#{name}-grafana").fetch("data").fetch("grafana.ini")
  security = ini[/^\[security\]\n(.*?)(?=^\[|\z)/m, 1].to_s
  assert(security.match?(/^cookie_secure = true$/), "Grafana HTTPS cookies must be Secure")
  assert(security.match?(/^cookie_samesite = lax$/), "GitHub OAuth requires a compatible SameSite policy")
  github = ini[/^\[auth\.github\]\n(.*?)(?=^\[|\z)/m, 1].to_s
  assert(github.match?(/^allow_sign_up = true$/), "an empty Grafana database needs GitHub sign-up; no other login is enabled")
  assert(github.match?(/^role_attribute_strict = true$/) &&
         github.include?("role_attribute_path = [to_string(id)=='17823566'][0] && 'GrafanaAdmin'\n") &&
         !github.match?(/^(org_mapping|skip_org_role_sync) = /),
         "GitHub sign-up is only safe while the strict role rule admits a single account ID")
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
