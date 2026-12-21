# frozen_string_literal: true

# Read a Helm chart's metadata (Chart.yaml) from an OCI registry at a pinned
# reference, anonymously, verifying the manifest and config digests. Shared by
# validate-dashboard-versions.rb and validate-loki-version.rb; it requires neither,
# so either can run as a script.
require "digest"
require "json"
require "net/http"
require "uri"

module OciChart
  # The pinned chart and its appVersion; fails unless the digest is the tagged chart.
  def self.pin(url, tag, digest, path, fetch: method(:metadata))
    metadata = fetch.call(url, digest || tag, digest)
    app = metadata["appVersion"]
    raise "#{path}: chart metadata has no appVersion" unless app.is_a?(String) && !app.strip.empty?
    if metadata["version"].to_s.delete_prefix("v") != tag.to_s.delete_prefix("v")
      raise "#{path}: digest #{digest} is chart #{metadata['version']}, not the pinned tag #{tag}"
    end
    { chart: tag.to_s.delete_prefix("v"), app: app.delete_prefix("v") }
  end

  # Helm stores Chart.yaml as JSON in the OCI manifest's config blob.
  def self.metadata(url, reference, digest)
    uri = URI(url)
    raise "#{url}: expected an oci:// URL" unless uri.scheme == "oci"
    registry = "https://#{uri.host}#{":#{uri.port}" if uri.port}"
    repository = uri.path.delete_prefix("/")
    token = nil
    accept = "application/vnd.oci.image.manifest.v1+json"
    manifest_url = "#{registry}/v2/#{repository}/manifests/#{reference}"
    response = request(manifest_url, accept: accept)
    if response.code == "401"
      token = registry_token(response["www-authenticate"], url)
      response = request(manifest_url, accept: accept, token: token)
    end
    raise "HTTP #{response.code} fetching #{manifest_url}" unless response.is_a?(Net::HTTPSuccess)
    verify_digest(response.body, digest, manifest_url) if digest
    config = JSON.parse(response.body).fetch("config")
    unless config["mediaType"] == "application/vnd.cncf.helm.config.v1+json"
      raise "#{url}@#{reference} is not a Helm chart (config #{config['mediaType']})"
    end
    blob_url = "#{registry}/v2/#{repository}/blobs/#{config.fetch('digest')}"
    blob = request(blob_url, token: token)
    raise "HTTP #{blob.code} fetching #{blob_url}" unless blob.is_a?(Net::HTTPSuccess)
    verify_digest(blob.body, config.fetch("digest"), blob_url)
    JSON.parse(blob.body)
  end

  def self.verify_digest(body, digest, url)
    algorithm, expected = digest.split(":", 2)
    raise "#{url}: unsupported digest #{digest}" unless algorithm == "sha256"
    actual = Digest::SHA256.hexdigest(body)
    raise "#{url}: content digest sha256:#{actual} does not match #{digest}" unless actual == expected
  end

  # Anonymous pull token for a Bearer challenge (public charts only).
  def self.registry_token(challenge, url)
    raise "#{url}: registry requires authentication without a Bearer challenge" unless challenge&.start_with?("Bearer ")
    fields = challenge.delete_prefix("Bearer ").scan(/(\w+)="([^"]*)"/).to_h
    realm = URI(fields.fetch("realm") { raise "#{url}: Bearer challenge has no realm" })
    realm.query = URI.encode_www_form(fields.slice("service", "scope"))
    response = request(realm.to_s)
    raise "HTTP #{response.code} fetching an anonymous token for #{url}" unless response.is_a?(Net::HTTPSuccess)
    body = JSON.parse(response.body)
    body["token"] || body["access_token"] or raise "#{url}: token response has no token"
  end

  # GET with redirects. The registry token is not forwarded to another host
  # (blob downloads redirect to signed CDN URLs that reject extra credentials).
  def self.request(url, accept: nil, token: nil, redirects: 5)
    uri = URI(url)
    http = Net::HTTP.new(uri.host, uri.port, :ENV)
    http.use_ssl = uri.scheme == "https"
    http.open_timeout = 10
    http.read_timeout = 30
    get = Net::HTTP::Get.new(uri.request_uri)
    get["Accept"] = accept if accept
    get["Authorization"] = "Bearer #{token}" if token
    response = http.request(get)
    if response.is_a?(Net::HTTPRedirection) && response["location"]
      raise "too many redirects fetching #{url}" unless redirects.positive?
      target = URI.join(url, response["location"])
      return request(target.to_s, accept: accept, token: target.host == uri.host ? token : nil,
                                  redirects: redirects - 1)
    end
    response
  end
end
