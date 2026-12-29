# frozen_string_literal: true

require "fileutils"
require "open3"
require "rbconfig"
require "tmpdir"

root = File.expand_path("..", __dir__)
Dir.mktmpdir("staged-validators-") do |repo|
  Dir.chdir(repo) do
    FileUtils.mkdir_p(%w[scripts gitops])
    %w[.sops.yaml scripts/git-index.rb scripts/check-sops-secrets.rb scripts/check-syntax.rb].each do |path|
      FileUtils.cp(File.join(root, path), path)
    end
    git = lambda do |*args|
      _, stderr, status = Open3.capture3("git", *args)
      abort "fixture setup failed: #{stderr}" unless status.success?
    end
    check = lambda do |script, paths, success|
      output, status = Open3.capture2e(RbConfig.ruby, "scripts/#{script}.rb", "--staged", *paths)
      abort "#{script}: unexpected result for #{paths.join(', ')}: #{output}" unless status.success? == success
    end
    git.call("init", "--quiet")
    old = "gitops/old config.yaml"
    renamed = "gitops/new config.yaml"
    deleted = "gitops/deleted.yaml"
    File.write(old, "kind: ConfigMap\n")
    File.write(deleted, "kind: ConfigMap\n")
    git.call("add", old, deleted)
    git.call("-c", "user.name=Test", "-c", "user.email=test@example.invalid",
             "-c", "commit.gpgsign=false", "-c", "core.hooksPath=/dev/null", "commit", "--quiet", "-m", "fixture")
    git.call("mv", old, renamed)
    git.call("rm", "--quiet", deleted)
    validators = %w[check-sops-secrets check-syntax]
    validators.each { |script| check.call(script, [old, renamed, deleted], true) }

    File.write(renamed, "kind: [\n")
    git.call("add", renamed)
    File.write(renamed, "kind: ConfigMap\n")
    validators.each { |script| check.call(script, [old, renamed, deleted], false) }

    File.write(renamed, "kind: ConfigMap\n---\nkind: Secret\nstringData:\n  example: example\n")
    git.call("add", renamed)
    check.call("check-syntax", [renamed], true)
    check.call("check-sops-secrets", [renamed], false)

    File.write(renamed, "kind: ConfigMap\n---\nkind: ConfigMap\nvalue: !ruby/object:Object {}\n")
    git.call("add", renamed)
    check.call("check-syntax", [renamed], true)
    check.call("check-sops-secrets", [renamed], false)
  end
end
puts "OK staged validators preserve rename, deletion and multi-document handling"
