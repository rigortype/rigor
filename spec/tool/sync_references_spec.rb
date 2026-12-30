# frozen_string_literal: true

# Gates `bin/sync-references`, which checks CRuby source out at the commit `tool/ruby_reference.pin` names.
#
# A gate that reads references/ruby SKIPs when it is absent, so a sync that reports success on a wrong or
# partial checkout would let that gate pass without checking. The shipped script runs here in a scratch
# root, against a local repository standing in for ruby/ruby.

require "spec_helper"
require "fileutils"
require "open3"
require "tmpdir"

RSpec.describe "bin/sync-references" do
  let(:repo_root) { File.expand_path("../..", __dir__) }
  let(:tmp) { Dir.mktmpdir("sync-references") }
  let(:root) { File.join(tmp, "rigor") }
  let(:upstream) { File.join(tmp, "ruby") }
  let!(:first) do
    commit_upstream("set.c" => "one\n", "object.c" => "o\n", "vm.c" => "v\n", "ext/set.c" => "nested\n")
  end
  let(:checkout) { File.join(root, "references", "ruby") }
  # The developer's git config must not reach the fixture, and auto-maintenance must not outlive a command.
  let(:env) do
    {
      "GIT_CONFIG_GLOBAL" => File::NULL, "GIT_CONFIG_SYSTEM" => File::NULL, "GIT_CONFIG_COUNT" => "2",
      "GIT_CONFIG_KEY_0" => "maintenance.auto", "GIT_CONFIG_VALUE_0" => "false",
      "GIT_CONFIG_KEY_1" => "uploadpack.allowFilter", "GIT_CONFIG_VALUE_1" => "true"
    }
  end

  after { FileUtils.remove_entry(tmp, true) }

  def git(dir, *args)
    out, status = Open3.capture2e(env, "git", "-C", dir, *args)
    raise "git #{args.join(' ')}: #{out}" unless status.success?

    out.strip
  end

  def commit_upstream(files)
    FileUtils.mkdir_p(upstream)
    git(upstream, "init", "-q") unless File.directory?(File.join(upstream, ".git"))
    files.each do |path, body|
      FileUtils.mkdir_p(File.dirname(File.join(upstream, path)))
      File.write(File.join(upstream, path), body)
    end
    git(upstream, "add", "--all")
    git(upstream, "-c", "user.name=t", "-c", "user.email=t@example.invalid", "commit", "-qm", "c")
    git(upstream, "rev-parse", "HEAD")
  end

  def write_pin(commit)
    File.write(File.join(root, "tool/ruby_reference.pin"), "url file://#{upstream}\nbranch b\ncommit #{commit}\n")
  end

  def sync(*, with: {}) = Open3.capture2e(env.merge(with), File.join(root, "bin/sync-references"), *)

  # Makes the scratch root a repository of its own, as the Rigor clone around references/ is.
  def build_enclosing_repository
    File.write(File.join(root, ".gitignore"), "/references/\n")
    git(root, "init", "-q")
    git(root, "config", "remote.origin.url", "https://example.invalid/rigor.git")
    git(root, "add", "--all")
    git(root, "-c", "user.name=t", "-c", "user.email=t@example.invalid", "commit", "-qm", "rigor")
  end

  def enclosing_state
    { config: File.read(File.join(root, ".git/config")), head: git(root, "rev-parse", "HEAD"),
      status: git(root, "status", "--porcelain"), index: git(root, "ls-files"),
      files: (Dir.children(root) - ["references"]).sort }
  end

  def present = Dir.glob("**/*", base: checkout).select { |rel| File.file?(File.join(checkout, rel)) }.sort

  before do
    %w[bin tool].each { |dir| FileUtils.mkdir_p(File.join(root, dir)) }
    FileUtils.cp(File.join(repo_root, "bin/sync-references"), File.join(root, "bin"))
    File.write(File.join(root, "tool/extract_builtin_catalog.rb"), <<~RUBY)
      ruby_c_path: "references/ruby/set.c", c_index_paths: %w[references/ruby/set.c references/ruby/object.c]
    RUBY
    write_pin(first)
  end

  it "checks out exactly the files the extractor names, at the pinned commit" do
    out, status = sync
    expect(status).to be_success, out
    expect(present).to eq(%w[object.c set.c])
    expect(git(checkout, "rev-parse", "HEAD")).to eq(first)
  end

  it "follows a moved pin, and only the pin" do
    sync
    second = commit_upstream("set.c" => "two\n")
    sync
    expect(File.read(File.join(checkout, "set.c"))).to eq("one\n")
    write_pin(second)
    out, status = sync
    expect(status).to be_success, out
    expect(File.read(File.join(checkout, "set.c"))).to eq("two\n")
  end

  it "adds requested paths, or the whole tree" do
    sync("./vm.c")
    expect(present).to eq(%w[object.c set.c vm.c])
    sync("--full")
    expect(present).to eq(%w[ext/set.c object.c set.c vm.c])
  end

  it "fails when the pinned commit lacks a file the extractor names" do
    File.write(File.join(root, "tool/extract_builtin_catalog.rb"), '"references/ruby/gone.c"')
    out, status = sync
    expect(status).not_to be_success
    expect(out).to include("gone.c")
  end

  it "refuses a locally edited or deleted file instead of reporting the checkout as good" do
    sync
    File.write(File.join(checkout, "set.c"), "edited\n")
    out, status = sync
    expect(status).not_to be_success
    expect(out).to include("local changes")
    git(checkout, "checkout", "--", ".")
    File.delete(File.join(checkout, "object.c"))
    expect(sync.last).not_to be_success
  end

  it "does not count an untracked file as upstream's" do
    File.write(File.join(root, "tool/extract_builtin_catalog.rb"), '"references/ruby/gone.c"')
    sync
    File.write(File.join(checkout, "gone.c"), "not upstream\n")
    expect(sync.last).not_to be_success
  end

  it "needs no upstream once the checkout is right" do
    sync
    FileUtils.rm_rf(upstream)
    out, status = sync
    expect(status).to be_success, out
  end

  it "refuses a directory that is not a git checkout, and a pin that is not a full SHA" do
    write_pin(first[0, 12])
    expect(sync.first).to include("not a full 40-digit SHA")
    write_pin(first)
    FileUtils.mkdir_p(checkout)
    File.write(File.join(checkout, "mine.txt"), "keep\n")
    out, status = sync
    expect(status).not_to be_success
    expect(out).to include("not a git checkout")
    expect(Dir.children(checkout)).to eq(["mine.txt"])
  end

  # git looks for a repository upwards, so a references/ruby that is not one resolves to the Rigor clone. The
  # first version of the script then re-pointed that clone's origin and checked CRuby out over it.
  describe "the repository around references/" do
    before { build_enclosing_repository }

    it "is untouched by a first run" do
      expect { sync }.not_to(change { enclosing_state })
      expect(present).to eq(%w[object.c set.c])
    end

    it "is untouched when references/ruby/.git is empty, as an interrupted init leaves it" do
      FileUtils.mkdir_p(File.join(checkout, ".git"))
      expect { expect(sync.last).not_to be_success }.not_to(change { enclosing_state })
    end

    it "is untouched when a finished checkout loses its HEAD" do
      sync
      File.delete(File.join(checkout, ".git/HEAD"))
      expect { expect(sync.last).not_to be_success }.not_to(change { enclosing_state })
    end

    it "is untouched when a git hook's environment names it" do
      hook = { "GIT_DIR" => File.join(root, ".git"), "GIT_WORK_TREE" => root,
               "GIT_INDEX_FILE" => File.join(root, ".git/index"), "GIT_CONFIG" => File.join(root, ".git/config") }
      expect { expect(sync(with: hook).last).to be_success }.not_to(change { enclosing_state })
      expect(present).to eq(%w[object.c set.c])
    end
  end

  # Another worktree's references/, or the developer's own CRuby clone, is not this script's to move.
  it "refuses a symbolic link at references or references/ruby, leaving its target alone" do
    head = git(upstream, "rev-parse", "--abbrev-ref", "HEAD")
    config = File.read(File.join(upstream, ".git/config"))
    { checkout => upstream, File.join(root, "references") => tmp,
      File.join(checkout, ".git") => File.join(upstream, ".git") }.each do |link, target|
      FileUtils.rm_rf(File.join(root, "references"))
      FileUtils.mkdir_p(File.dirname(link))
      File.symlink(target, link)
      out, status = sync
      expect(status).not_to be_success
      expect(out).to include("is a symbolic link")
      expect(git(upstream, "rev-parse", "--abbrev-ref", "HEAD")).to eq(head)
      expect(File.read(File.join(upstream, ".git/config"))).to eq(config)
    end
  end

  # The `mv` stand-in lets another run finish between this run's check for references/ruby and its rename.
  it "leaves nothing inside a checkout that another run finished first" do
    shim = File.join(tmp, "shim")
    real_mv = Open3.capture2("sh", "-c", "command -v mv").first.strip
    FileUtils.mkdir_p(shim)
    File.write(File.join(shim, "mv"), "#!/bin/sh\nmkdir -p \"$2/.git\"\nexec #{real_mv} \"$@\"\n", perm: 0o755)
    out, status = sync(with: { "PATH" => "#{shim}:#{ENV.fetch('PATH')}" })
    expect(status).not_to be_success
    expect(out).to include("another run")
    expect(Dir.children(checkout)).to eq([".git"])
  end

  it "refuses the old submodule checkout, leaving it in place" do
    FileUtils.mkdir_p(checkout)
    File.write(File.join(checkout, ".git"), "gitdir: ../../.git/modules/references/ruby\n")
    out, status = sync
    expect(status).not_to be_success
    expect(out).to include("submodule checkout this script replaced")
    expect(File.file?(File.join(checkout, ".git"))).to be(true)
  end

  it "names a full commit and existing upstream fields in the shipped pin" do
    pin = File.readlines(File.join(repo_root, "tool/ruby_reference.pin")).grep_v(/^#/).to_h(&:split)
    expect(pin).to match("url" => "https://github.com/ruby/ruby.git", "branch" => /\Aruby_\d+_\d+\z/,
                         "commit" => /\A\h{40}\z/)
  end
end
