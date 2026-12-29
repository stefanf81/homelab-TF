#!/usr/bin/env ruby
# frozen_string_literal: true

# Parse YAML (every document) and JSON files; fail on the first syntax error in each.
# Used by the pre-commit hook (.lefthook.yml) on staged files, so a broken manifest,
# dashboard or workflow is caught before CI renders it.
# Usage: ruby scripts/check-syntax.rb [--staged] FILE...
# With --staged, check the content in the index (what the commit will contain), not
# the working tree. Runs on the Ruby 2.6 that macOS ships, like the other hook script.
require "json"
require "yaml"
require_relative "git-index"

staged = ARGV.first == "--staged"
files = staged ? GitIndex.without_deleted(ARGV.drop(1)) : ARGV

errors = files.map do |file|
  if staged
    # Relative to the repository root, as lefthook passes them.
    text = IO.popen(["git", "show", ":#{file}"], external_encoding: "UTF-8", &:read)
    next "#{file}: cannot read the staged content" unless $?.success?
  else
    next unless File.file?(file)

    text = File.read(file, encoding: "UTF-8")
  end
  file.end_with?(".json") ? JSON.parse(text) : YAML.parse_stream(text)
  nil
rescue JSON::ParserError, Psych::Exception => e
  "#{file}: #{e.message.lines.first.strip}"
end.compact

warn errors.map { |e| "ERROR #{e}" } unless errors.empty?
exit(errors.empty? ? 0 : 1)
