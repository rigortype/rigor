# frozen_string_literal: true

require "spec_helper"
require "fileutils"
require "tmpdir"
require "rigor/analysis/incremental_run_slot/write_guard"

# ADR-45 WD2 (#1507) — the write guard's mark on a filesystem with a coarse change-time tick (ext4, tmpfs), which
# a fine-grained macOS APFS run never meets. The clock is coarsened in the spec, so the examples do not depend on
# the filesystem the suite runs on.
RSpec.describe Rigor::Analysis::IncrementalRunSlot::WriteGuard do
  # Coprime to a second: a first stamp on a whole second is declined as a filesystem too coarse to wait out, and
  # a tick that divides a second would reach one every so often.
  let(:tick_ns) { 49_999_999 }
  let(:cache_root) { File.join(Dir.pwd, ".rigor", "cache") }
  let(:configuration) do
    Rigor::Configuration.new(Rigor::Configuration::DEFAULTS.merge({ "paths" => ["lib"] }))
  end

  around do |example|
    Dir.mktmpdir("rigor-write-guard-") do |raw|
      Dir.chdir(File.realpath(raw)) { example.run }
    end
  end

  before do
    stub_const("#{described_class}::TICK_WAIT_LIMIT", 0.5)
    allow(Rigor::Cache::FileDigest).to receive(:ns_of).and_wrap_original do |original, time|
      original.call(time) / tick_ns * tick_ns
    end
    write("lib/a.rb", "class Widget\nend\n")
  end

  def write(path, text)
    FileUtils.mkdir_p(File.dirname(path))
    File.write(path, text)
  end

  def start
    described_class.start(
      configuration: configuration, roots: ["lib"], cache_root: cache_root,
      fingerprint: Rigor::Cache::IncrementalSnapshot.fingerprint(configuration: configuration, roots: ["lib"])
    )
  end

  def rows_for(path)
    Rigor::Cache::Descriptor.new(
      files: [Rigor::Cache::Descriptor::FileEntry.stat(path: path, digest: Rigor::Cache::FileDigest.hexdigest(path))]
    )
  end

  # Leaves the clock early in a tick, so a write and the stamp that follows it share the tick, as they do on a
  # filesystem whose tick is longer than the gap between them.
  def at_tick_start
    loop do
      break if (Time.now.to_r * 1_000_000_000).to_i % tick_ns < tick_ns / 5

      sleep(0.001)
    end
  end

  it "admits a file saved just before the mark, in the tick of the first stamp" do
    at_tick_start
    write("lib/a.rb", "class Widget\n  def go\n  end\nend\n")
    expect(start.admits?(rows_for("lib/a.rb"))).to be(true)
  end

  it "refuses a file saved right after the mark, in the tick the mark closes" do
    guard = start
    write("lib/a.rb", "class Widget\n  def go\n  end\nend\n")
    expect(guard.admits?(rows_for("lib/a.rb"))).to be(false)
  end

  it "admits a lockfile written just before the mark, and refuses one written right after" do
    at_tick_start
    write("Gemfile.lock", "GEM\n  specs:\n")
    guard = start
    expect(guard.admits?(rows_for("lib/a.rb"))).to be(true)

    write("Gemfile.lock", "GEM\n  specs:\n\n")
    expect(guard.admits?(rows_for("lib/a.rb"))).to be(false)
  end

  # Issue #1814 — the opted-in gems' resolved versions are in the slot's key, which is computed when the run ends; a
  # version that moved after the mark would key the old run's answer by the new version.
  it "refuses the write when an opted-in gem's resolved version moved after the mark" do
    resolver = Rigor::Analysis::DependencySourceInference::GemResolver
    row = lambda do |version|
      [Rigor::Cache::Descriptor::DependencyEntry.new(gem_name: "shouty", gem_version: version, mode: :when_missing)]
    end
    allow(resolver).to receive(:dependency_entries).and_return(row.call("1.0.0"))
    guard = start
    expect(guard.admits?(rows_for("lib/a.rb"))).to be(true)

    allow(resolver).to receive(:dependency_entries).and_return(row.call("1.1.0"))
    expect(guard.admits?(rows_for("lib/a.rb"))).to be(false)
  end

  it "takes no mark when the opted-in gems cannot be resolved at the mark" do
    resolver = Rigor::Analysis::DependencySourceInference::GemResolver
    fingerprint = Rigor::Cache::IncrementalSnapshot.fingerprint(configuration: configuration, roots: ["lib"])
    allow(resolver).to receive(:dependency_entries).and_raise(StandardError, "boom")

    expect(described_class.start(configuration: configuration, roots: ["lib"], cache_root: cache_root,
                                 fingerprint: fingerprint)).to be_nil
  end

  # The guard must watch the lockfile the run reads. A `~/` lockfile setting is the home directory's, not a
  # directory called `~` under the working directory.
  context "with `~/` lockfile settings" do
    let(:home) { File.join(Dir.pwd, "home") }
    let(:configuration) do
      Rigor::Configuration.new(
        Rigor::Configuration::DEFAULTS.merge(
          { "paths" => ["lib"], "bundler" => { "lockfile" => "~/x.lock" },
            "rbs_collection" => { "lockfile" => "~/c.lock.yaml" } }
        )
      )
    end

    before do
      FileUtils.mkdir_p(home)
      allow(Dir).to receive(:home).and_return(home)
    end

    it "watches the same lockfile paths the resolvers read" do
      watched = described_class.send(:lockfile_paths, configuration)
      expect(watched).to include(
        Rigor::Environment::LockfileResolver.configured_lockfile_path(configuration.bundler_lockfile),
        Rigor::Environment::RbsCollectionDiscovery.configured_lockfile_path(configuration.rbs_collection_lockfile)
      )
      expect(watched).to include(File.join(home, "x.lock"), File.join(home, "c.lock.yaml"))
      expect(watched.grep(%r{/~/})).to be_empty
    end

    it "refuses the write when the home lockfile is rewritten after the mark" do
      at_tick_start
      write(File.join(home, "x.lock"), "GEM\n  specs:\n")
      guard = start
      expect(guard.admits?(rows_for("lib/a.rb"))).to be(true)

      write(File.join(home, "x.lock"), "GEM\n  specs:\n\n")
      expect(guard.admits?(rows_for("lib/a.rb"))).to be(false)
    end
  end

  # An analysed path is taken as written: the shell has expanded any `~` before it arrives, so `~drafts/b.rb` is a
  # directory called `~drafts`, not the home of a user that does not exist (#1510).
  it "starts on a root whose first segment is ~name without raising" do
    write("~drafts/b.rb", "class Draft\nend\n")
    expect do
      described_class.start(
        configuration: configuration, roots: ["~drafts/b.rb"], cache_root: cache_root,
        fingerprint: Rigor::Cache::IncrementalSnapshot.fingerprint(
          configuration: configuration, roots: ["~drafts/b.rb"]
        )
      )
    end.not_to raise_error
  end

  it "takes no mark when the change time never ticks within the wait" do
    stub_const("#{described_class}::TICK_WAIT_LIMIT", 0.02)
    device = File.stat(Dir.pwd).dev
    allow(described_class).to receive(:write_stamp).and_return([1, device])
    expect(start).to be_nil
    expect(described_class).to have_received(:write_stamp).at_least(:twice)
  end

  it "takes no mark when the first stamp lands on a whole second, a filesystem too coarse to wait out" do
    device = File.stat(Dir.pwd).dev
    allow(described_class).to receive(:write_stamp).and_return([3_000_000_000, device])
    expect(start).to be_nil
    expect(described_class).to have_received(:write_stamp).once
  end

  it "takes no mark on native Windows, where a change time is the creation time" do
    allow(Gem).to receive(:win_platform?).and_return(true)
    expect(start).to be_nil
  end

  it "refuses the write once the clock reads earlier than the mark" do
    guard = start
    expect(guard.admits?(rows_for("lib/a.rb"))).to be(true)

    allow(described_class).to receive(:write_stamp).and_return([1, File.stat(Dir.pwd).dev])
    expect(guard.admits?(rows_for("lib/a.rb"))).to be(false)
  end

  it "refuses the write when the closing stamp cannot be written" do
    guard = start
    allow(described_class).to receive(:write_stamp).and_return(nil)
    expect(guard.admits?(rows_for("lib/a.rb"))).to be(false)
  end

  # `derived` carries a kind row for every `pre_eval:` entry (#1977), and the baseline a content row for the same
  # path when it is outside the analysed files. The row that comes first must not hide the other.
  context "with a `pre_eval:` file that is a kind row and a content row" do
    let(:configuration) do
      Rigor::Configuration.new(Rigor::Configuration::DEFAULTS.merge({ "paths" => ["lib"],
                                                                      "pre_eval" => ["support/pre.rb"] }))
    end

    before { write("support/pre.rb", "PRE = 1\n") }

    def presence_row(path) = Rigor::Cache::Descriptor::FileEntry.kind(path: File.expand_path(path))

    def content_row(path)
      absolute = File.expand_path(path)
      Rigor::Cache::Descriptor::FileEntry.stat(path: absolute, digest: Rigor::Cache::FileDigest.hexdigest(absolute))
    end

    it "refuses the write for an edit after the mark, whichever row comes first" do
      guard = start
      write("support/pre.rb", "PRE = 2\n")
      both = Rigor::Cache::Descriptor.new(files: [presence_row("support/pre.rb"), content_row("support/pre.rb")])
      expect(guard.admits?(Rigor::Cache::Descriptor.new(files: [content_row("support/pre.rb")]))).to be(false)
      expect(guard.admits?(both)).to be(false)
    end
  end

  # #1977 — an analysis root's `:kind` row is judged against what the path was at the mark, not by change times:
  # the root's kind moving refuses the write, and an editor's lock file coming and going inside it does not.
  context "with an analysis root's kind row" do
    def kind_rows = Rigor::Cache::Descriptor.new(files: [Rigor::Cache::Descriptor::FileEntry.kind(path: "lib")])

    it "refuses the write when the root is removed after the mark" do
      guard = start
      FileUtils.rm_rf("lib")
      expect(guard.admits?(kind_rows)).to be(false)
    end

    it "refuses the write when the root turns from a directory into a file after the mark" do
      guard = start
      FileUtils.rm_rf("lib")
      File.write("lib", "")
      expect(guard.admits?(kind_rows)).to be(false)
    end

    # An existence row first must not hide the kind row for the same path, which alone sees this change.
    it "refuses the write when an existence row for the root comes before its kind row" do
      guard = start
      FileUtils.rm_rf("lib")
      File.write("lib", "")
      both = Rigor::Cache::Descriptor.new(
        files: [Rigor::Cache::Descriptor::FileEntry.present(path: "lib"), *kind_rows.files]
      )
      expect(guard.admits?(both)).to be(false)
    end

    it "admits the write when a file comes and goes inside the root after the mark" do
      guard = start
      File.write("lib/.#a.rb", "")
      FileUtils.rm_f("lib/.#a.rb")
      expect(guard.admits?(kind_rows)).to be(true)
    end
  end

  # Issue #1619 — the signature roots the mark watches are the same candidates the runner's kind rows name
  # ({Environment.project_signature_root_candidates}): the configured `signature_paths:` or the
  # auto-detected `sig`, whether or not it exists yet. A churn inside the root leaves its kind alone, so the
  # write is admitted only when the mark recorded the root itself rather than falling back to change times.
  context "with a signature root's kind row" do
    def signature_kind_rows(path)
      Rigor::Cache::Descriptor.new(
        files: [Rigor::Cache::Descriptor::FileEntry.kind(path: File.absolute_path(path))]
      )
    end

    it "admits the write when a file comes and goes inside the auto-detected sig/ after the mark" do
      write("sig/widget.rbs", "class Widget\nend\n")
      guard = start
      write("sig/.#widget.rbs", "")
      FileUtils.rm_f("sig/.#widget.rbs")
      expect(guard.admits?(signature_kind_rows("sig"))).to be(true)
    end

    # The mark takes its roots from Environment, not from a spelling of its own: a root only Environment
    # names is watched, so a call site that hard-codes `signature_paths || ["sig"]` again fails here.
    it "watches the roots Environment names, not a default of its own" do
      allow(Rigor::Environment).to receive(:project_signature_root_candidates)
        .with(configuration.signature_paths).and_return(["elsewhere"])
      write("elsewhere/widget.rbs", "class Widget\nend\n")
      guard = start
      write("elsewhere/.#widget.rbs", "")
      FileUtils.rm_f("elsewhere/.#widget.rbs")
      expect(guard.admits?(signature_kind_rows("elsewhere"))).to be(true)
    end

    context "with configured signature_paths" do
      let(:configuration) do
        Rigor::Configuration.new(Rigor::Configuration::DEFAULTS.merge(
                                   { "paths" => ["lib"], "signature_paths" => ["types"] }
                                 ))
      end

      it "admits the write when a file comes and goes inside the configured root after the mark" do
        write("types/widget.rbs", "class Widget\nend\n")
        guard = start
        write("types/.#widget.rbs", "")
        FileUtils.rm_f("types/.#widget.rbs")
        expect(guard.admits?(signature_kind_rows("types"))).to be(true)
      end
    end
  end

  # A row recorded as the run read carries the instant the run began. On a coarse clock a same-size save after the
  # read keeps the stat tuple, so the row must turn racy for every mtime at or after the mark.
  describe "#mark_racy" do
    def instant_of(descriptor)
      descriptor.files.map { |entry| entry.value.split.last.to_i }
    end

    it "lowers a row's recording instant to the mark, and leaves an earlier one and other rows alone" do
      guard = start
      mark = guard.instance_variable_get(:@started_ns)
      stat = Rigor::Cache::Descriptor::FileEntry.stat(path: File.expand_path("lib/a.rb"), digest: "d" * 64)
      late = Rigor::Cache::Descriptor::FileEntry.new(
        path: "/x", comparator: :stat, value: stat.value.split[0..4].push((mark + 1_000).to_s).join(" ")
      )
      early = Rigor::Cache::Descriptor::FileEntry.new(
        path: "/y", comparator: :stat, value: stat.value.split[0..4].push((mark - 1_000).to_s).join(" ")
      )
      presence = Rigor::Cache::Descriptor::FileEntry.present(path: "/z")
      racy = guard.mark_racy(Rigor::Cache::Descriptor.new(files: [late, early, presence]))
      expect(instant_of(Rigor::Cache::Descriptor.new(files: racy.files.first(2)))).to eq([mark, mark - 1_000])
      expect(racy.files.last).to eq(presence)
    end
  end

  # #1959 — the guard re-lists a glob row's directory under its root; a root spelled `fx[1]` was read as a pattern,
  # matched no directory, and admitted a write that raced a file added under it.
  it "refuses the write once a file appears under a glob row's root spelled with metacharacters" do
    at_tick_start
    write("fx[1]/lib/a.rb", "")
    root = File.join(Dir.pwd, "fx[1]")
    rows = Rigor::Cache::Descriptor.new(
      globs: [Rigor::Cache::Descriptor::GlobEntry.compute(root: root, pattern: "lib/*.rb", mode: :names)]
    )
    guard = start
    expect(guard.admits?(rows)).to be(true)

    write("fx[1]/lib/b.rb", "")
    expect(guard.admits?(rows)).to be(false)
  end

  # Issue #3481 (review) — the collection listing row's own root is named at the mark: a gem
  # directory leaving it mid-run moves the root's change time, and removing the root itself is
  # caught against the recorded presence. Either once admitted a slot vouching for a tree the
  # analysis never saw.
  it "refuses the write once a gem directory leaves the collection root (#3481)" do
    write("rbs_collection.lock.yaml", "---\npath: \".gem_rbs_collection\"\ngems: []\n")
    FileUtils.mkdir_p(".gem_rbs_collection/bargem/1.0")
    rows = Rigor::Cache::Descriptor.new(
      globs: [Rigor::Cache::Descriptor::GlobEntry.compute(
        root: File.join(Dir.pwd, ".gem_rbs_collection"), pattern: "*/*", mode: :kinds
      )]
    )
    guard = start
    expect(guard.admits?(rows)).to be(true)

    FileUtils.rm_rf(".gem_rbs_collection/bargem")
    expect(guard.admits?(rows)).to be(false)
  end

  it "refuses the write once the collection root itself is removed (#3481)" do
    write("rbs_collection.lock.yaml", "---\npath: \".gem_rbs_collection\"\ngems: []\n")
    FileUtils.mkdir_p(".gem_rbs_collection/bargem/1.0")
    rows = Rigor::Cache::Descriptor.new(
      globs: [Rigor::Cache::Descriptor::GlobEntry.compute(
        root: File.join(Dir.pwd, ".gem_rbs_collection"), pattern: "*/*", mode: :kinds
      )]
    )
    guard = start
    expect(guard.admits?(rows)).to be(true)

    FileUtils.rm_rf(".gem_rbs_collection")
    expect(guard.admits?(rows)).to be(false)
  end

  # Round 3 — the root watch isolated: with an empty listing at the mark the snapshot
  # compares equal (`{}` == `{}`), so only the named-root watch refuses a removed root.
  it "refuses the write once an empty collection root is removed (#3481 review)" do
    write("rbs_collection.lock.yaml", "---\npath: \".gem_rbs_collection\"\ngems: []\n")
    FileUtils.mkdir_p(".gem_rbs_collection")
    rows = Rigor::Cache::Descriptor.new(
      globs: [Rigor::Cache::Descriptor::GlobEntry.compute(
        root: File.join(Dir.pwd, ".gem_rbs_collection"), pattern: "*/*", mode: :kinds
      )]
    )
    guard = start
    expect(guard.admits?(rows)).to be(true)

    FileUtils.rm_rf(".gem_rbs_collection")
    expect(guard.admits?(rows)).to be(false)
  end

  # Issue #3481 (round 2) — a version symlink whose target is removed mid-run moves no
  # change time the guard reads (the link itself is untouched): the mark snapshots the
  # followed kinds of the listing, so the flip refuses the write.
  it "refuses the write once a collection version symlink loses its target (#3481)" do
    write("rbs_collection.lock.yaml", "---\npath: \".gem_rbs_collection\"\ngems: []\n")
    FileUtils.mkdir_p(".gem_rbs_collection/bargem")
    FileUtils.mkdir_p("elsewhere")
    File.symlink(File.join(Dir.pwd, "elsewhere"), ".gem_rbs_collection/bargem/1.0")
    rows = Rigor::Cache::Descriptor.new(
      globs: [Rigor::Cache::Descriptor::GlobEntry.compute(
        root: File.join(Dir.pwd, ".gem_rbs_collection"), pattern: "*/*", mode: :kinds
      )]
    )
    guard = start
    expect(guard.admits?(rows)).to be(true)

    FileUtils.rm_rf("elsewhere")
    expect(guard.admits?(rows)).to be(false)
  end
end
