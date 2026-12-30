# frozen_string_literal: true

# Gates `bin/rigor-worktree --with-references`: the worktree's own `bin/sync-references` runs, and a failure
# there fails the script. A worktree reported ready without the checkout is one whose reference-reading gates
# SKIP while `make docs-check` reads green.

require "spec_helper"
require "fileutils"
require "open3"
require "tmpdir"

RSpec.describe "bin/rigor-worktree --with-references" do
  let(:tmp) { File.realpath(Dir.mktmpdir("rigor-worktree-refs")) }
  let(:main) { File.join(tmp, "main") }
  let(:env) do
    { "GIT_CONFIG_GLOBAL" => File::NULL, "GIT_CONFIG_SYSTEM" => File::NULL, "GIT_CONFIG_COUNT" => "1",
      "GIT_CONFIG_KEY_0" => "maintenance.auto", "GIT_CONFIG_VALUE_0" => "false",
      "RIGOR_WT_ROOT" => File.join(tmp, "wt") }
  end

  after { FileUtils.remove_entry(tmp, true) }

  def git(*args)
    out, status = Open3.capture2e(env, "git", "-C", main, *args)
    raise "git #{args.join(' ')}: #{out}" unless status.success?
  end

  # A main clone holding the shipped script and, when given, a stand-in `bin/sync-references`.
  def build_main(sync_body)
    FileUtils.mkdir_p([File.join(main, "bin"), File.join(main, "vendor/bundle")])
    File.write(File.join(main, ".gitignore"), "/vendor/\n/references/\n/.bundle/\n")
    if sync_body
      File.write(File.join(main, "bin/sync-references"), "#!/usr/bin/env bash\n#{sync_body}\n")
      File.chmod(0o755, File.join(main, "bin/sync-references"))
    end
    git("init", "-q", "-b", "trunk")
    git("add", "--all")
    git("-c", "user.name=t", "-c", "user.email=t@example.invalid", "commit", "-qm", "seed")
  end

  def create(*flags)
    script = File.expand_path("../../bin/rigor-worktree", __dir__)
    Open3.capture2e(env, script, *flags, "topic", "trunk", chdir: main)
  end

  it "runs the new worktree's own sync" do
    build_main('mkdir -p "$(dirname "$0")/../references/ruby"')
    out, status = create("--with-references")
    expect(status).to be_success, out
    expect(File.directory?(File.join(tmp, "wt/topic/references/ruby"))).to be(true)
    expect(File.exist?(File.join(main, "references"))).to be(false)
  end

  it "fails when the sync fails" do
    build_main("exit 1")
    out, status = create("--with-references")
    expect(status).not_to be_success
    expect(out).not_to include("Worktree ready")
  end

  it "fails on a branch that predates the script" do
    build_main(nil)
    out, status = create("--with-references")
    expect(status).not_to be_success
    expect(out).to include("predates bin/sync-references")
  end

  it "says references/ is absent when the flag is not given" do
    build_main("exit 1")
    out, status = create
    expect(status).to be_success, out
    expect(out).to include("references/ is NOT populated")
  end
end
