# frozen_string_literal: true

module GitIndex
  def self.without_deleted(files)
    return files if files.empty?

    # Treat a rename as deletion of the old path and addition of the new one.
    deleted = IO.popen(%w[git diff --cached --no-renames --name-only --diff-filter=D -z], &:read)
    abort "ERROR cannot read staged deletions" unless $?.success?

    files - deleted.split("\0")
  end
end
