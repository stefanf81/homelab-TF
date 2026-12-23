# Regression checks for the cluster's telemetry and security noise filters.
# Run with: ruby scripts/check-observability-config.rb
require 'ipaddr'
require 'minitest/autorun'
require 'yaml'

class ObservabilityConfigTest < Minitest::Test
  ROOT = File.expand_path('..', __dir__)

  def values(path)
    YAML.load_file(File.join(ROOT, path)).fetch('spec').fetch('values')
  end

  # The synchronizer must never block a Cloudflare edge address (proxied visitors
  # reach the Gateway from them). Its protected list carries the same snapshot as
  # the WAFs' trusted_proxies; fail when either side changes alone.
  def test_abuseipdb_protects_the_waf_cloudflare_ranges
    trusted = %w[backend frontend].map do |waf|
      caddyfile = YAML.load_stream(File.read(File.join(ROOT, "gitops/apps/taskflow/#{waf}-waf.yaml")))
                      .compact.find { |d| d['kind'] == 'ConfigMap' && d.dig('data', 'Caddyfile') }
                      .dig('data', 'Caddyfile')
      block = caddyfile[/trusted_proxies static (.*?)\n\s*trusted_proxies_strict/m, 1]
      refute_nil block, "#{waf}-waf: trusted_proxies list not found"
      # The one private entry is the node's Envoy peer (it changes with the node, see
      # docs/TASKFLOW_WAF_RUNBOOK.md Stage 0); the rest is the Cloudflare snapshot.
      block.scan(%r{[0-9a-f:.]+/\d+}).partition { |cidr| IPAddr.new(cidr).private? }
    end
    peers, waf_ranges = trusted.transpose
    assert_equal 1, peers[0].length, 'the WAFs must trust exactly one in-cluster peer'
    assert peers[0].first.end_with?('/32'), 'trust the Envoy peer address only, not a range pods can use'
    assert_equal peers[0], peers[1], 'the two WAFs trust different Envoy peers'
    assert_equal waf_ranges[0].sort, waf_ranges[1].sort, 'the two WAF Cloudflare lists differ'
    files = YAML.load_stream(File.read(File.join(ROOT, 'gitops/platform/abuseipdb/config.yaml')))
                .compact.find { |d| d.dig('metadata', 'name') == 'abuseipdb-sync-files' }
    protected = files.dig('data', 'protected-cidrs.txt').lines.map { |l| l.sub(/#.*/, '').strip }.reject(&:empty?)
    assert_empty waf_ranges[0] - protected, 'Cloudflare ranges missing from abuseipdb protected-cidrs.txt'
    cloudflare_in_protected = protected.select { |c| c.include?('/') && !c.start_with?('10.') } - waf_ranges[0]
    assert_empty cloudflare_in_protected, 'protected-cidrs.txt lists ranges the WAF snapshot does not (update both)'
  end

  def test_apiserver_drops_duplicate_kubelet_metrics_only
    config = values('gitops/monitoring/platform/release.yaml')
    endpoint = config.dig('kubeApiServer', 'vmScrape', 'spec', 'endpoints').first
    rule = endpoint.fetch('metricRelabelConfigs').find { |r| r['regex'] == 'kubelet_.+' }
    refute_nil rule
    assert_equal 'drop', rule['action']
    assert_equal ['__name__'], rule['source_labels']
    pattern = Regexp.new("\\A(?:#{rule.fetch('regex')})\\z")
    %w[kubelet_volume_stats_used_bytes kubelet_volume_stats_capacity_bytes kubelet_running_pods].each do |metric|
      assert_match pattern, metric
    end
    %w[apiserver_request_total apiserver_request_sli_duration_seconds_bucket etcd_request_duration_seconds_count].each do |metric|
      refute_match pattern, metric
    end
    kubelet_rules = config.dig('kubelet', 'vmScrape', 'spec', 'metricRelabelConfigs')
    refute kubelet_rules.any? { |r| r['action'] == 'drop' && Regexp.new("\\A(?:#{r['regex']})\\z").match?('kubelet_volume_stats_used_bytes') }
  end

  # vmagent checks the raw body against max_scrape_size before metricRelabelConfigs
  # drop anything. k3s serves the same, uptime-growing registry on both endpoints;
  # with the 16 MiB default both scrapes failed from 2026-11-19 to 2026-11-24.
  def test_k3s_metrics_scrapes_allow_large_bodies
    config = values('gitops/monitoring/platform/release.yaml')
    sizes = {
      'kubeApiServer' => config.dig('kubeApiServer', 'vmScrape', 'spec', 'endpoints').first['max_scrape_size'],
      'kubelet' => config.dig('kubelet', 'vmScrape', 'spec', 'max_scrape_size')
    }
    sizes.each do |job, size|
      match = /\A(\d+)MiB\z/.match(size.to_s)
      refute_nil match, "#{job}: max_scrape_size must be set in MiB, got #{size.inspect}"
      assert_operator match[1].to_i, :>=, 32, "#{job}: max_scrape_size below 32MiB"
    end
  end

  # k3s disabled-metrics may only turn off apiserver histograms whose buckets the
  # apiserver scrape already drops; the SLI histogram feeds the burn-rate rules and
  # apiserver_request_duration_seconds _sum/_count feed the dashboards.
  def test_k3s_disabled_metrics_are_already_unused
    snippet = File.read(File.join(ROOT, 'modules/proxmox/templates/cloud-init.yaml.tftpl'))
    flag = snippet[/"disabled-metrics=([^"]+)"/, 1]
    refute_nil flag, 'disabled-metrics not found in modules/proxmox/templates/cloud-init.yaml.tftpl'
    disabled = flag.split(',')
    assert_equal disabled.uniq, disabled
    endpoint = values('gitops/monitoring/platform/release.yaml').dig('kubeApiServer', 'vmScrape', 'spec', 'endpoints').first
    bucket_drop = endpoint.fetch('metricRelabelConfigs').find { |r| r['action'] == 'drop' && r['regex'].end_with?('_bucket') }
    refute_nil bucket_drop
    pattern = Regexp.new("\\A(?:#{bucket_drop.fetch('regex')})\\z")
    disabled.each do |family|
      assert_match pattern, "#{family}_bucket", "#{family} is disabled at the source but its buckets are still scraped"
    end
    refute_includes disabled, 'apiserver_request_sli_duration_seconds'
    refute_includes disabled, 'apiserver_request_duration_seconds'
  end

  # The apiserver bucket drop must cover the unused histograms and spare the ones
  # the burn-rate rules and the apiserver dashboard read (and all _sum/_count).
  # Grafana basic auth is off (SEC-23), so nothing may call its admin reload API:
  # dashboards are re-read by the file provider, datasources are written by an init
  # container and Reloader restarts Grafana when any datasource ConfigMap changes.
  def test_grafana_basic_auth_off_without_reload_api
    grafana = values('gitops/monitoring/platform/release.yaml').fetch('grafana')
    assert_equal false, grafana.dig('grafana.ini', 'auth.basic', 'enabled')
    assert_equal true, grafana.dig('sidecar', 'dashboards', 'skipReload')
    assert_equal true, grafana.dig('sidecar', 'datasources', 'skipReload')
    assert_equal true, grafana.dig('sidecar', 'datasources', 'initDatasources')
    # The init container inherits watchMethod; WATCH never exits and Grafana never starts.
    assert_equal 'LIST', grafana.dig('sidecar', 'datasources', 'watchMethod')

    datasource_maps = Dir[File.join(ROOT, 'gitops/**/*.yaml')].flat_map do |file|
      YAML.load_stream(File.read(file)).compact.select do |doc|
        doc.is_a?(Hash) && doc['kind'] == 'ConfigMap' && doc.dig('metadata', 'labels', 'grafana_datasource') == '1'
      end.map { |doc| doc.dig('metadata', 'name') }
    end
    datasource_maps << 'victoria-metrics-k8s-stack-grafana-ds' # rendered by the chart
    reloads = grafana.dig('annotations', 'configmap.reloader.stakater.com/reload').to_s.split(',')
    assert_equal datasource_maps.sort, reloads.sort, 'every grafana_datasource ConfigMap must restart Grafana'

    reloader = values('gitops/infrastructure/controllers/reloader/release.yaml').fetch('reloader')
    assert_includes reloader.fetch('namespaces'), 'monitoring'
  end

  # SEC-27: the unauthenticated admin APIs of VMSingle and Loki stay closed to the
  # pods that can reach them (including the internet-facing Grafana).
  VMSINGLE_AUTH_FLAGS = %w[deleteAuthKey snapshotAuthKey forceMergeAuthKey forceFlushAuthKey
                           search.resetCacheAuthKey metricNamesStatsResetAuthKey reloadAuthKey
                           pprofAuthKey].freeze

  def test_vmsingle_admin_endpoints_need_the_mounted_auth_key
    spec = values('gitops/monitoring/platform/release.yaml').dig('vmsingle', 'spec')
    assert_includes spec.fetch('secrets'), 'vmsingle-admin'
    VMSINGLE_AUTH_FLAGS.each do |flag|
      assert_equal 'file:///etc/vm/secrets/vmsingle-admin/auth-key', spec.fetch('extraArgs')[flag], "#{flag} must read the mounted key"
    end
    secret = YAML.load_file(File.join(ROOT, 'gitops/monitoring/platform/vmsingle-secrets.yaml'))
    assert_equal 'vmsingle-admin', secret.dig('metadata', 'name')
    assert secret.fetch('stringData').key?('auth-key')
    assert_includes File.read(File.join(ROOT, 'gitops/monitoring/platform/kustomization.yaml')), 'vmsingle-secrets.yaml'
  end

  def test_loki_delete_api_is_disabled
    limits = values('gitops/monitoring/logging/loki-release.yaml').dig('loki', 'limits_config')
    assert_equal 'disabled', limits.fetch('deletion_mode')
  end

  # SEC-13: metrics-server verifies the kubelet serving certificate.
  def test_metrics_server_verifies_kubelet_tls
    args = values('gitops/monitoring/platform/metrics-server-release.yaml').fetch('args')
    refute_includes args, '--kubelet-insecure-tls'
    assert_includes args, '--kubelet-certificate-authority=/var/run/secrets/kubernetes.io/serviceaccount/ca.crt'
  end

  # SEC-08: every admin UI route sets the same security headers as the shop.
  def test_admin_ui_routes_set_security_headers
    %w[gitops/monitoring/platform/routes.yaml gitops/platform/hubble-ui/route.yaml
       gitops/platform/policy-reporter/route.yaml].each do |path|
      route = YAML.load_file(File.join(ROOT, path))
      route.dig('spec', 'rules').each do |rule|
        set = (rule['filters'] || []).select { |f| f['type'] == 'ResponseHeaderModifier' }
                                     .flat_map { |f| f.dig('responseHeaderModifier', 'set') }
                                     .to_h { |h| [h['name'], h['value']] }
        assert_equal 'max-age=31536000; includeSubDomains', set['Strict-Transport-Security'], path
        assert_equal 'nosniff', set['X-Content-Type-Options'], path
        assert_equal 'strict-origin-when-cross-origin', set['Referrer-Policy'], path
      end
    end
  end

  # SEC-03: `postgres` only through the pod itself; pg_hba is first-match, so order matters.
  def test_postgres_hba_rejects_superuser_over_the_network
    cm = YAML.load_file(File.join(ROOT, 'gitops/apps/taskflow/postgres-hba.yaml'))
    rules = cm.dig('data', 'pg_hba.conf').lines.map(&:split).reject { |r| r.empty? || r.first.start_with?('#') }
    hosts = rules.select { |r| r.first == 'host' }
    loopback = hosts.select { |r| %w[127.0.0.1/32 ::1/128].include?(r[3]) }
    refute loopback.empty?
    loopback.each { |r| assert_equal 'scram-sha-256', r[4], "loopback (port-forward) must need a password: #{r.join(' ')}" }
    reject_su = hosts.index { |r| r[2] == 'postgres' && r[3] == 'all' && r[4] == 'reject' }
    pod_net = hosts.index { |r| r[3] == '10.42.0.0/16' }
    refute_nil reject_su, 'postgres must be rejected over the network'
    refute_nil pod_net
    assert_operator reject_su, :<, pod_net, 'the postgres reject must come before the pod-network rule'
    refute_includes hosts[pod_net][2].split(','), 'postgres'
    refute_includes hosts[pod_net][2], 'all'
    assert_equal %w[host all all all reject], hosts.last, 'the file must end with a catch-all reject'

    deploy = YAML.load_stream(File.read(File.join(ROOT, 'gitops/apps/taskflow/postgres-db.yaml'))).compact.find { |d| d['kind'] == 'Deployment' }
    pod = deploy.dig('spec', 'template', 'spec')
    container = pod['containers'].first
    assert_includes container['args'], 'hba_file=/etc/postgresql/hba/pg_hba.conf'
    assert(container['volumeMounts'].any? { |m| m['mountPath'] == '/etc/postgresql/hba' })
    assert(pod['volumes'].any? { |v| v.dig('configMap', 'name') == 'postgres-hba' })
    assert_includes File.read(File.join(ROOT, 'gitops/apps/taskflow/kustomization.yaml')), 'postgres-hba.yaml'
  end

  def test_apiserver_bucket_drop_keeps_used_histograms
    endpoint = values('gitops/monitoring/platform/release.yaml').dig('kubeApiServer', 'vmScrape', 'spec', 'endpoints').first
    rule = endpoint.fetch('metricRelabelConfigs').find { |r| r['action'] == 'drop' && r['regex'].end_with?('_bucket') }
    refute_nil rule
    pattern = Regexp.new("\\A(?:#{rule.fetch('regex')})\\z")
    %w[scheduler_plugin_execution_duration_seconds_bucket workqueue_work_duration_seconds_bucket].each do |name|
      assert_match pattern, name, "#{name} should be dropped"
    end
    %w[apiserver_request_sli_duration_seconds_bucket workqueue_queue_duration_seconds_bucket
       workqueue_work_duration_seconds_sum workqueue_work_duration_seconds_count
       scheduler_plugin_execution_duration_seconds_count].each do |name|
      refute_match pattern, name, "#{name} is used and must be kept"
    end
  end

  def test_falco_exceptions_are_exact_client_tuples_on_one_rule
    config = values('gitops/infrastructure/controllers/falco/release.yaml')
    rules = YAML.safe_load(config.fetch('customRules').fetch('homelab-api-clients.yaml'))
    assert_equal 1, rules.length
    rule = rules.first
    assert_equal 'Contact K8S API Server From Container', rule['rule']
    assert_equal({ 'exceptions' => 'append' }, rule['override'])
    refute rule.key?('enabled')
    exception = rule.fetch('exceptions').first
    assert_equal ['k8s.ns.name', 'container.image.repository', 'proc.exepath'], exception['fields']
    assert_equal ['=', '=', '='], exception['comps']
    clients = exception.fetch('values')
    refute_empty clients
    assert_equal clients.uniq, clients
    clients.each do |ns, image, executable|
      assert_match(/\A[a-z0-9-]+\z/, ns)
      assert_match(/\A[a-z0-9.\/-]+\z/, image)
      assert executable.start_with?('/'), executable
      refute_includes %w[/bin/sh /bin/bash /usr/bin/curl /usr/bin/wget], executable
      # A shell in a trusted image, a foreign image or another namespace must
      # not inherit the controller's API-access exception.
      refute_includes clients, [ns, image, '/bin/sh']
      refute_includes clients, [ns, 'docker.io/library/alpine', executable]
      refute_includes clients, ['untrusted-namespace', image, executable]
    end
  end

  def test_kyverno_exceptions_disabled_without_disabling_policies
    config = values('gitops/infrastructure/controllers/kyverno/release.yaml')
    assert_equal false, config.dig('features', 'policyExceptions', 'enabled')
    assert_equal 'kyverno', config.dig('features', 'policyExceptions', 'namespace')
    assert_equal true, config.dig('features', 'autoUpdateWebhooks', 'enabled')
    Dir.glob(File.join(ROOT, 'gitops/apps/kyverno-policies/*.yaml')).each do |path|
      policy = YAML.load_file(path)
      next if policy['kind'] == 'Kustomization'
      assert_equal 'policies.kyverno.io/v1', policy['apiVersion']
      assert_includes %w[ValidatingPolicy ImageValidatingPolicy], policy['kind'], path
      actions = policy.dig('spec', 'validationActions')
      if policy['kind'] == 'ImageValidatingPolicy'
        # Image verification is rolled out Audit -> Deny (docs/KYVERNO_POLICY_ENGINE.md §8).
        assert_includes [['Audit'], ['Deny']], actions, path
      else
        assert_includes actions, 'Deny', path
      end
    end
  end

  # The TaskFlow image policies trust exactly one signer: the publish workflow of
  # stefanf81/taskflow-enterprise run from main. A regexp identity, another ref or
  # a wider image glob would let other workflows' images through.
  TASKFLOW_SIGNER = {
    'subject' => 'https://github.com/stefanf81/taskflow-enterprise/.github/workflows/pushdockerimage.yml@refs/heads/main',
    'issuer' => 'https://token.actions.githubusercontent.com'
  }.freeze
  TASKFLOW_IMAGE_GLOBS = %w[backend frontend].flat_map do |component|
    ["ghcr.io/stefanf81/taskflow-#{component}:*", "ghcr.io/stefanf81/taskflow-#{component}@*"]
  end.freeze

  def test_taskflow_image_policies_pin_the_release_workflow
    policies = %w[verify-taskflow-images require-taskflow-image-scan].to_h do |name|
      [name, YAML.load_file(File.join(ROOT, "gitops/apps/kyverno-policies/#{name}.yaml"))]
    end
    policies.each do |name, policy|
      spec = policy.fetch('spec')
      assert_equal name, policy.dig('metadata', 'name')
      assert_equal TASKFLOW_IMAGE_GLOBS, spec.fetch('matchImageReferences').map { |m| m.fetch('glob') }, name
      assert_equal ['taskflow'], [spec.dig('matchConstraints', 'namespaceSelector', 'matchLabels', 'kubernetes.io/metadata.name')], name
      # Digest pinning and the "every matched image was verified" check stay on.
      (spec['validationConfigurations'] || {}).each_value { |enabled| refute_equal false, enabled, name }
      spec.fetch('attestors').each do |attestor|
        keyless = attestor.dig('cosign', 'keyless')
        assert_equal [TASKFLOW_SIGNER], keyless.fetch('identities'), "#{name}/#{attestor['name']}"
        assert_equal ['identities'], keyless.keys, "#{name}/#{attestor['name']}: no extra roots"
        refute attestor.dig('cosign', 'ctlog', 'insecureIgnoreTlog'), name
        refute attestor.dig('cosign', 'ctlog', 'insecureIgnoreSCT'), name
      end
    end

    verify = policies.fetch('verify-taskflow-images').fetch('spec')
    scanned = verify.fetch('attestors').find { |a| a['name'] == 'scannedRelease' }
    assert_equal({ 'scan' => 'passed' }, scanned.dig('cosign', 'annotations'))
    assert_equal ['https://slsa.dev/provenance/v1'], verify.fetch('attestations').map { |a| a.dig('intoto', 'type') }
    scan = policies.fetch('require-taskflow-image-scan').fetch('spec')
    assert_equal ['https://cosign.sigstore.dev/attestation/vuln/v1'], scan.fetch('attestations').map { |a| a.dig('intoto', 'type') }
  end

  # The images built here are signed by the reusable publish workflow (its
  # certificate names publish-image.yaml, not the calling build workflow).
  HOMELAB_SIGNER = {
    'subject' => 'https://github.com/stefanf81/homelab-TF/.github/workflows/publish-image.yaml@refs/heads/main',
    'issuer' => 'https://token.actions.githubusercontent.com'
  }.freeze
  HOMELAB_IMAGE_GLOBS = %w[taskflow-caddy-coraza abuseipdb-sync].flat_map do |image|
    ["ghcr.io/stefanf81/#{image}:*", "ghcr.io/stefanf81/#{image}@*"]
  end.freeze

  def test_homelab_image_policy_pins_the_publish_workflow
    policy = YAML.load_file(File.join(ROOT, 'gitops/apps/kyverno-policies/verify-homelab-images.yaml'))
    spec = policy.fetch('spec')
    assert_equal 'verify-homelab-images', policy.dig('metadata', 'name')
    assert_equal HOMELAB_IMAGE_GLOBS, spec.fetch('matchImageReferences').map { |m| m.fetch('glob') }
    selector = spec.dig('matchConstraints', 'namespaceSelector', 'matchExpressions')
    assert_equal [{ 'key' => 'kubernetes.io/metadata.name', 'operator' => 'In', 'values' => %w[taskflow abuseipdb] }], selector
    (spec['validationConfigurations'] || {}).each_value { |enabled| refute_equal false, enabled }
    spec.fetch('attestors').each do |attestor|
      keyless = attestor.dig('cosign', 'keyless')
      assert_equal [HOMELAB_SIGNER], keyless.fetch('identities'), attestor['name']
      assert_equal ['identities'], keyless.keys, "#{attestor['name']}: no extra roots"
      refute attestor.dig('cosign', 'ctlog', 'insecureIgnoreTlog')
      refute attestor.dig('cosign', 'ctlog', 'insecureIgnoreSCT')
    end
    scanned = spec.fetch('attestors').find { |a| a['name'] == 'scannedRelease' }
    assert_equal({ 'scan' => 'passed' }, scanned.dig('cosign', 'annotations'))
    # The WAF package is private; Kyverno reads it with kyverno/ghcr-pull-secret.
    assert_equal({ 'secrets' => ['ghcr-pull-secret'] }, spec['credentials'])
    assert_equal %w[https://slsa.dev/provenance/v1 https://cosign.sigstore.dev/attestation/vuln/v1],
                 spec.fetch('attestations').map { |a| a.dig('intoto', 'type') }

    # The identity only holds while every caller (both build workflows and the
    # publish canary) calls this file locally (same repository, same ref) and its
    # promote job alone can sign.
    %w[build-taskflow-caddy-coraza build-abuseipdb-sync publish-canary].each do |workflow|
      text = File.read(File.join(ROOT, ".github/workflows/#{workflow}.yaml"))
      assert_includes text, "    uses: ./.github/workflows/publish-image.yaml\n", workflow
      refute_match(/^\s+(id-token|attestations): write/, text.split("\n  publish:\n").first, "#{workflow}: only the publish job may sign")
    end
    # The canary's prune job deletes package versions; it must not be able to sign.
    canary = YAML.load_file(File.join(ROOT, '.github/workflows/publish-canary.yaml')).fetch('jobs')
    assert_equal({ 'packages' => 'write', 'attestations' => 'read' }, canary.dig('prune', 'permissions'))
    publish = YAML.load_file(File.join(ROOT, '.github/workflows/publish-image.yaml'))
    assert_equal({}, publish['permissions'])
    assert_equal 'none', publish['cache-mode']
    signers = publish.fetch('jobs').select { |_, job| job.dig('permissions', 'id-token') == 'write' }.keys
    assert_equal ['promote'], signers
    assert_equal({ 'contents' => 'read', 'packages' => 'read' }, publish.dig('jobs', 'scan', 'permissions'))
  end

  def documents(path)
    YAML.load_stream(File.read(File.join(ROOT, path))).compact.select { |d| d.is_a?(Hash) }
  end

  def test_taskflow_monitoring_scrapes_allow_only_vmagent_per_port
    docs = documents('gitops/apps/taskflow/namespace-default-deny.yaml')
    refute docs.any? { |d| d.dig('metadata', 'name') == 'allow-monitoring-scrape' },
           'legacy namespace-wide allow-monitoring-scrape must not return'

    expected = {
      'allow-vmagent-to-backend' => ['taskflow-backend', '8080'],
      'allow-vmagent-to-postgres-exporter' => ['postgres-exporter', '9187'],
      'allow-vmagent-to-redis-exporter' => ['redis-exporter', '9121']
    }
    expected.each do |policy_name, (app, port)|
      pol = docs.find { |d| d['kind'] == 'CiliumNetworkPolicy' && d.dig('metadata', 'name') == policy_name }
      refute_nil pol, "missing CiliumNetworkPolicy #{policy_name}"
      assert_equal({ 'app' => app }, pol.dig('spec', 'endpointSelector', 'matchLabels'))
      ingress = pol.dig('spec', 'ingress')
      assert_equal 1, ingress.length
      from = ingress.first.fetch('fromEndpoints')
      assert_equal 1, from.length
      labels = from.first.fetch('matchLabels')
      assert_equal 'monitoring', labels['k8s:io.kubernetes.pod.namespace']
      assert_equal 'vmagent', labels['k8s:app.kubernetes.io/name']
      ports = ingress.first.fetch('toPorts').flat_map { |tp| tp.fetch('ports') }
      assert_equal [{ 'port' => port, 'protocol' => 'TCP' }], ports
      # No L7 HTTP rule on backend:8080 so WAF -> backend stays on eBPF fast path.
      assert ingress.first.fetch('toPorts').none? { |tp| tp.key?('rules') }
    end
  end

  def test_oauth2_proxies_use_distinct_host_only_cookies_and_exact_whitelists
    proxies = {
      'gitops/platform/hubble-ui/release.yaml' => ['__Host-o2p-hubble', 'hubble.${DOMAIN}'],
      'gitops/platform/policy-reporter/oauth2-proxy-release.yaml' => ['__Host-o2p-kyverno', 'kyverno.${DOMAIN}']
    }
    cookie_names = []
    proxies.each do |path, (expected_cookie, expected_host)|
      cfg = values(path).dig('config', 'configFile')
      refute_nil cfg
      refute_match(/^\s*cookie_domains\s*=/, cfg, "#{path} must omit cookie_domains for host-only __Host- cookies")
      assert_match(/^\s*cookie_name\s*=\s*"#{Regexp.escape(expected_cookie)}"\s*$/, cfg)
      assert_match(/^\s*cookie_secure\s*=\s*true\s*$/, cfg)
      assert_match(/^\s*cookie_samesite\s*=\s*"lax"\s*$/, cfg)
      assert_match(/^\s*whitelist_domains\s*=\s*\["#{Regexp.escape(expected_host)}"\]\s*$/, cfg)
      cookie_names << expected_cookie
    end
    assert_equal cookie_names.uniq, cookie_names
  end

  def test_oauth2_proxy_upstreams_are_isolated_on_pod_network
    polr_docs = documents('gitops/platform/policy-reporter/oauth2-proxy-network-policy.yaml')
    polr_deny = polr_docs.find { |d| d['kind'] == 'CiliumNetworkPolicy' && d.dig('metadata', 'name') == 'policy-reporter-ingress-default-deny' }
    refute_nil polr_deny
    assert_equal({}, polr_deny.dig('spec', 'endpointSelector'))

    polr_scrape = polr_docs.find { |d| d['kind'] == 'CiliumNetworkPolicy' && d.dig('metadata', 'name') == 'allow-vmagent-to-policy-reporter' }
    refute_nil polr_scrape
    assert_equal 'vmagent', polr_scrape.dig('spec', 'ingress', 0, 'fromEndpoints', 0, 'matchLabels', 'k8s:app.kubernetes.io/name')

    hubble_ns_docs = documents('gitops/platform/hubble-ui/network-policy.yaml')
    assert hubble_ns_docs.any? { |d| d['kind'] == 'CiliumNetworkPolicy' && d.dig('spec', 'endpointSelector') == {} }

    kube_docs = documents('gitops/infrastructure/configs/cilium/hubble-isolation.yaml')
    ui_pol = kube_docs.find { |d| d.dig('metadata', 'name') == 'restrict-hubble-ui-ingress' }
    relay_pol = kube_docs.find { |d| d.dig('metadata', 'name') == 'restrict-hubble-relay-ingress' }
    refute_nil ui_pol
    refute_nil relay_pol
    assert_equal 'kube-system', ui_pol.dig('metadata', 'namespace')
    assert_equal 'kube-system', relay_pol.dig('metadata', 'namespace')
    assert_equal({ 'k8s-app' => 'hubble-ui' }, ui_pol.dig('spec', 'endpointSelector', 'matchLabels'))
    assert_equal '8081', ui_pol.dig('spec', 'ingress', 0, 'toPorts', 0, 'ports', 0, 'port')
    assert_equal({ 'k8s-app' => 'hubble-relay' }, relay_pol.dig('spec', 'endpointSelector', 'matchLabels'))
    assert_equal '4245', relay_pol.dig('spec', 'ingress', 0, 'toPorts', 0, 'ports', 0, 'port')
  end
end
