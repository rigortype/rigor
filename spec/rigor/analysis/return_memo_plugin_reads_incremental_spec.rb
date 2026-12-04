# frozen_string_literal: true

require "spec_helper"
require "fileutils"
require "tmpdir"
require "rigor/analysis/incremental_session"
require "rigor/plugin/base"

# ADR-134 WD6 / I9 (#3200) — a plugin read made while a def's return is computed is an input of that return. The
# ADR-84 return memo serves the return to every later caller in the run without evaluating the body again, so the
# read set a memo entry keeps carries the plugin boundary rows its computation read, and a hit hands them to the
# file it serves. Before #3200 only the file that computed the entry was credited with the read: a second reader
# kept its answer after the read file changed.
#
# `Cfg.get(k)` types to the Integer in `policy.txt`, read through the plugin's boundary at every call.
# `incremental_state_fingerprint` keeps the plugin non-opaque (ADR-88 WD1), so a recheck can serve a reader. The
# analysed files are taken in path order with no worker pool, so `r1.rb` computes each entry it reaches first and
# the readers after it hit.
RSpec.describe "IncrementalSession: a return-memo hit carries the plugin reads of its miss (#3200)" do
  around do |example|
    Dir.mktmpdir("rigor-memo-plugin-reads-") do |raw|
      # Realpath'd so the plugin's reads stay inside the trusted-read root (`Dir.pwd`; see #959).
      Dir.chdir(File.realpath(raw)) { example.run }
    end
  end

  before do
    Rigor::Plugin.unregister!
    stub_const("MemoPolicyPlugin", policy_plugin)
  end

  after { Rigor::Plugin.unregister! }

  let(:cache_root) { File.join(Dir.pwd, ".rigor", "cache") }

  let(:policy_plugin) do
    Class.new(Rigor::Plugin::Base) do
      manifest(id: "memo-policy", version: "0.1.0")

      dynamic_return receivers: ["singleton(Cfg)"], methods: %i[get] do |_call_node, _scope|
        Rigor::Type::Combinator.constant_of(io_boundary.read_file("policy.txt").strip.to_i)
      end

      def incremental_state_fingerprint = "static-memo-policy"
    end
  end

  def requirer
    lambda do |_name|
      Rigor::Plugin.register(MemoPolicyPlugin)
      true
    end
  end

  def config
    Rigor::Configuration.new(Rigor::Configuration::DEFAULTS.merge("paths" => ["lib"], "plugins" => ["memo-policy"]))
  end

  def write(files)
    FileUtils.mkdir_p("lib")
    files.each { |name, text| File.write(name.include?("/") ? name : File.join("lib", name), text) }
  end

  def cold
    Rigor::Plugin.unregister!
    runner = Rigor::Analysis::Runner.new(configuration: config, cache_store: nil, plugin_requirer: requirer)
    guarded_run(runner).diagnostics
  end

  def sorted(diagnostics) = diagnostics.map { |d| [d.path, d.line, d.column, d.rule, d.message] }.sort
  def basenames(paths) = paths.map { |path| File.basename(path) }.sort

  # The call sites' own answers: `c.rb` reports its comparison of `Cfg.get(k)` as well.
  def truthy_readers(diagnostics)
    basenames(diagnostics.select { |d| d.message.include?("always truthy") }.map(&:path)) - ["c.rb"]
  end

  # `u.rb` reaches `A.v` without the plugin call: nothing it reads moves when `policy.txt` does.
  def tree
    { "./policy.txt" => "6\n",
      "a.rb" => "class A; def self.v(k) = k == 5 ? k + 1 : k + 2; end\n",
      "cfg.rb" => "class Cfg; end\n",
      "c.rb" => "class C; def self.w(k) = Cfg.get(k) == 6 ? A.v(k) : 0; end\n",
      "r1.rb" => "puts 'hit' if C.w(2) == 4\n",
      "r2.rb" => "puts 'hit' if C.w(2) == 4\n",
      "u.rb" => "puts 'hit' if A.v(2) == 4\n" }
  end

  # One in-memory session: the baseline over `files`, then the recheck after `policy.txt` moves to `7`.
  def recheck_after_policy_edit(files)
    write(files)
    session = Rigor::Analysis::IncrementalSession.new(configuration: config, plugin_requirer: requirer)
    baseline = guarded_baseline(session)
    write("./policy.txt" => "7\n")
    recheck = guarded_recheck(session)
    expect(sorted(recheck.diagnostics)).to eq(sorted(cold))
    [baseline, recheck]
  end

  it "re-checks every reader of the memoised def when the file its plugin call read changes, and no other file" do
    baseline, recheck = recheck_after_policy_edit(tree)

    expect(truthy_readers(baseline)).to eq(%w[r1.rb r2.rb u.rb])
    expect(truthy_readers(recheck.diagnostics)).to eq(%w[u.rb])
    # `c.rb` makes the plugin call while its own body is checked. `a.rb`, `cfg.rb` and `u.rb` are not re-checked.
    expect(basenames(recheck.affected)).to eq(%w[c.rb r1.rb r2.rb])
  end

  # `D.x` is computed for `r2.rb` around a hit of `C.w`'s entry, so its own entry holds the rows only if the hit
  # filed them into the window open around it; `r3.rb` then hits `D.x`'s entry.
  it "re-checks a reader served by an entry that was computed around a hit" do
    nested = tree.merge("d.rb" => "class D; def self.x(k) = C.w(k); end\n",
                        "r2.rb" => "puts 'hit' if D.x(2) == 4\n", "r3.rb" => "puts 'hit' if D.x(2) == 4\n")
    baseline, recheck = recheck_after_policy_edit(nested)

    expect(truthy_readers(baseline)).to eq(%w[r1.rb r2.rb r3.rb u.rb])
    expect(truthy_readers(recheck.diagnostics)).to eq(%w[u.rb])
    expect(basenames(recheck.affected)).to eq(%w[c.rb d.rb r1.rb r2.rb r3.rb])
  end

  # `r1.rb` is credited with `C.w`'s rows by its second call, a hit, before it computes `D.x` around a third:
  # the window `D.x` is computed in still lacks the rows, although the file's sink holds them. `r2.rb` then hits
  # `D.x`'s entry.
  it "re-checks a reader served by an entry computed around a hit its own file was already credited with" do
    credited = tree.merge("d.rb" => "class D; def self.x(k) = C.w(k); end\n",
                          "r1.rb" => "puts 'a' if C.w(2) == 4\nputs 'b' if C.w(2) == 4\nputs 'c' if D.x(2) == 4\n",
                          "r2.rb" => "puts 'hit' if D.x(2) == 4\n")
    baseline, recheck = recheck_after_policy_edit(credited)

    expect(truthy_readers(baseline).uniq).to eq(%w[r1.rb r2.rb u.rb])
    expect(truthy_readers(recheck.diagnostics)).to eq(%w[u.rb])
    expect(basenames(recheck.affected)).to eq(%w[c.rb d.rb r1.rb r2.rb])
  end

  # I9's second clause: the rows a file holds after a hit are the rows computing the entry gave the file that
  # missed. A `:stat` row carries its recording instant, so the rows are compared by what they name.
  it "credits a file served by a hit with the rows the miss was credited with" do
    write(tree)
    runner = Rigor::Analysis::Runner.new(configuration: config, cache_store: nil, plugin_requirer: requirer,
                                         record_dependencies: true)
    guarded_run(runner)
    named = runner.analysis_reads.to_h do |path, rows|
      [File.basename(path), rows.map { |row| [File.basename(row.path), row.comparator] }.uniq]
    end

    expect(named).to eq("c.rb" => [["policy.txt", :stat]], "r1.rb" => [["policy.txt", :stat]],
                        "r2.rb" => [["policy.txt", :stat]])
  end

  describe "across processes (`rigor check --incremental`, the snapshot on disk)" do
    def fingerprint
      Rigor::Cache::IncrementalSnapshot.fingerprint(configuration: config, roots: config.paths)
    end

    # One `rigor check --incremental` process. Returns `[diagnostics, warm, session]`.
    def incremental_run
      Rigor::Plugin.unregister!
      session = Rigor::Analysis::IncrementalSession.new(
        configuration: config, cache_store: Rigor::Cache::Store.new(root: cache_root), plugin_requirer: requirer
      )
      diagnostics, warm = guarded_run_incremental(
        session, snapshot: Rigor::Cache::IncrementalSnapshot.new(root: cache_root), fingerprint: fingerprint
      )
      [diagnostics, warm, session]
    end

    it "answers a warm run as a cold one after the read file changes, re-checking both readers" do
      write(tree)
      primed, warm, = incremental_run
      expect(warm).to be(false)
      expect(truthy_readers(primed)).to eq(%w[r1.rb r2.rb u.rb])

      write("./policy.txt" => "7\n")
      diagnostics, warm, session = incremental_run

      expect(warm).to be(true)
      expect(sorted(diagnostics)).to eq(sorted(cold))
      expect(truthy_readers(diagnostics)).to eq(%w[u.rb])
      expect(basenames(session.last_recheck.affected)).to eq(%w[c.rb r1.rb r2.rb])
    end
  end
end
