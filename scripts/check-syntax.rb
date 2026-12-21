#!/usr/bin/env ruby
# frozen_string_literal: true

# Parse YAML (every document) and JSON files; fail on the first syntax error in each.
# Used by the pre-commit hook (.lefthook.yml) on staged files, so a broken manifest,
# dashboard or workflow is caught before CI renders it.
# Usage: ruby scripts/check-syntax.rb FILE...
require "json"
require "yaml"

errors = ARGV.filter_map do |file|
  next unless File.file?(file)

  text = File.read(file, encoding: "UTF-8")
  file.end_with?(".json") ? JSON.parse(text) : YAML.load_stream(text)
  nil
rescue JSON::ParserError, Psych::Exception => e
  "#{file}: #{e.message.lines.first.strip}"
end

warn errors.map { |e| "ERROR #{e}" } unless errors.empty?
exit(errors.empty? ? 0 : 1)
