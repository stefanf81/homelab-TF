#!/usr/bin/env ruby
# frozen_string_literal: true

# Resolve the chart a Flux HelmRelease installs, offline, from its Git pins:
#   spec.chartRef  -> an OCIRepository (url, ref.tag, ref.digest)
#   spec.chart.spec -> a HelmRepository (url) + chart name + version
# and render it with `helm template` the way the validators need it.
#
# The OCI render uses the tag: Helm 4.3 rejects a digest-pinned chart reference
# (it compares the manifest digest with the chart layer's). That the digest is the
# tagged chart is checked by validate-dashboard-versions.rb (oci_pin), and Flux
# verifies it on pull.
#
# CLI (for the Python validators): ruby chart_source.rb helm-args RELEASE SOURCES [NAME]
# prints the chart arguments of `helm template` as a JSON array.
require "json"
require "open3"
require "tempfile"
require "uri"
require "yaml"

module ChartSource
  Pin = Struct.new(:kind, :chart, :version, :url, :digest, :source_path, keyword_init: true)

  def self.documents(path)
    YAML.load_stream(File.read(path)).compact.select { |document| document.is_a?(Hash) }
  end

  # The HelmRelease in `path` (the one named `name` if the file has several).
  def self.release(path, name = nil)
    releases = documents(path).select do |document|
      document["kind"] == "HelmRelease" && (name.nil? || document.dig("metadata", "name") == name)
    end
    raise "expected one HelmRelease#{" named #{name}" if name} in #{path}, found #{releases.length}" unless releases.length == 1

    releases.first
  end

  def self.pin(release, sources_path)
    namespace = release.dig("metadata", "namespace")
    if (ref = release.dig("spec", "chartRef"))
      raise "chartRef kind #{ref['kind']} is not supported" unless ref["kind"] == "OCIRepository"

      spec = source(sources_path, "OCIRepository", ref.fetch("name"), ref["namespace"] || namespace).fetch("spec")
      tag = spec.dig("ref", "tag") or raise "#{sources_path}: OCIRepository #{ref['name']} has no ref.tag"
      url = spec.fetch("url")
      raise "#{sources_path}: OCIRepository #{ref['name']} url must be oci://" unless URI(url).scheme == "oci"

      Pin.new(kind: :oci, chart: File.basename(URI(url).path), version: tag.to_s, url: url,
              digest: spec.dig("ref", "digest"), source_path: sources_path)
    elsif (chart = release.dig("spec", "chart", "spec"))
      ref = chart.fetch("sourceRef")
      raise "chart.spec.sourceRef kind #{ref['kind']} is not supported" unless ref["kind"] == "HelmRepository"

      url = source(sources_path, "HelmRepository", ref.fetch("name"), ref["namespace"] || namespace).dig("spec", "url")
      raise "#{sources_path}: HelmRepository #{ref['name']} must use HTTP(S)" unless %w[http https].include?(URI(url).scheme)

      Pin.new(kind: :helm, chart: chart.fetch("chart"), version: chart.fetch("version").to_s, url: url,
              source_path: sources_path)
    else
      raise "HelmRelease #{namespace}/#{release.dig('metadata', 'name')} has neither spec.chartRef nor spec.chart"
    end
  end

  def self.source(path, kind, name, namespace)
    documents(path).find do |document|
      document["kind"] == kind && document.dig("metadata", "name") == name &&
        (document.dig("metadata", "namespace") || namespace) == namespace
    end or raise "#{kind} #{namespace}/#{name} not found in #{path}"
  end

  # The chart arguments of `helm template NAME <these> ...`.
  def self.helm_args(pin)
    if pin.kind == :oci
      [pin.url, "--version", pin.version]
    else
      [pin.chart, "--repo", pin.url, "--version", pin.version]
    end
  end

  # helm template with the release's own values; returns [release, rendered documents].
  def self.render(release_path, sources_path, name: nil, namespace: nil)
    release = release(release_path, name)
    args = helm_args(pin(release, sources_path))
    Tempfile.create(["chart-values-", ".yaml"]) do |values|
      values.write((release.dig("spec", "values") || {}).to_yaml)
      values.flush
      output, error, status = Open3.capture3(
        "helm", "template", release.dig("metadata", "name"), *args,
        "--namespace", namespace || release.dig("metadata", "namespace"), "--values", values.path
      )
      raise "helm template failed for #{release_path}: #{error}" unless status.success?

      [release, YAML.load_stream(output).compact]
    end
  end
end

if $PROGRAM_NAME == __FILE__
  command, release_path, sources_path, name = ARGV
  unless command == "helm-args" && release_path && sources_path
    abort "usage: #{File.basename(__FILE__)} helm-args RELEASE SOURCES [NAME]"
  end
  puts JSON.generate(ChartSource.helm_args(ChartSource.pin(ChartSource.release(release_path, name), sources_path)))
end
