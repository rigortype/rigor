# frozen_string_literal: true

# Gate #2754: `.github/workflows/release-lockfile.yml` resolves the release lockfile and installs it frozen under the
# Ruby series its `ruby-version:` lines name, hard-coded as `"4.0"`. Nothing else ties that series to
# `rigortype.gemspec`'s `required_ruby_version`, so a gemspec that moves to Ruby 4.1 would leave the release
# workflow locking and verifying on a Ruby the released gem refuses. Each series is read as its `.0` release, which
# the gemspec's range must admit. The same pairing for the VS Code extension is
# spec/docs/vscode_required_ruby_sync_spec.rb (#2755).
require "spec_helper"
require "rubygems"
require "yaml"

RELEASE_LOCKFILE_REPO_ROOT = File.expand_path("../..", __dir__)
RELEASE_LOCKFILE_WORKFLOW = File.join(RELEASE_LOCKFILE_REPO_ROOT, ".github", "workflows", "release-lockfile.yml")

RSpec.describe "release-lockfile.yml Ruby series sync with rigortype.gemspec (#2754)" do
  def workflow_series
    YAML.load_file(RELEASE_LOCKFILE_WORKFLOW).fetch("jobs").values.flat_map do |job|
      job.fetch("steps", []).filter_map { |step| step.dig("with", "ruby-version")&.to_s }
    end
  end

  def gemspec_requirement
    Gem::Specification.load(File.join(RELEASE_LOCKFILE_REPO_ROOT, "rigortype.gemspec")).required_ruby_version
  end

  it "reads a series from each job that sets up Ruby (guards a format change that would yield nothing)" do
    expect(workflow_series.size).to be >= 2
    expect(workflow_series).to all(match(/\A\d+\.\d+\z/))
  end

  it "names only series whose first release rigortype.gemspec's required_ruby_version admits" do
    refused = workflow_series.uniq.reject { |series| gemspec_requirement.satisfied_by?(Gem::Version.new("#{series}.0")) }
    expect(refused).to be_empty, <<~MESSAGE
      .github/workflows/release-lockfile.yml sets up Ruby #{refused.join(', ')}, which rigortype.gemspec's
      required_ruby_version (#{gemspec_requirement}) does not admit. Move its `ruby-version:` lines to the series the
      gemspec names.
    MESSAGE
  end
end
