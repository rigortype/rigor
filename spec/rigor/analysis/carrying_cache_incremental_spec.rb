# frozen_string_literal: true

require "spec_helper"
require "fileutils"
require "tmpdir"
require "rigor/analysis/incremental_session"

# ADR-134 WD5 / I6 (#1654) — a cache hit made while an ADR-84 capture window is open leaves the window holding what
# the cache's miss filed. The run-wide return memo keeps the window's read set and replays it into every other file
# it serves, so a hit that files nothing gives those files an answer with no edge to what it was computed from.
#
# `Util#check` calls `Media.new.fail_with`, which `Base` defines. `a_caller.rb`'s first line resolves that definer
# before it computes `Util#check`'s return, so the computation hits the per-file definer memo; `b_caller.rb` is then
# served `Util#check`'s entry.
RSpec.describe "IncrementalSession: a cache hit inside a capture window carries its miss's edges (#1654)" do
  around do |example|
    Dir.mktmpdir("rigor-carrying-cache-") do |raw|
      Dir.chdir(File.realpath(raw)) { example.run }
    end
  end

  let(:extra_config) { {} }

  def config
    Rigor::Configuration.new(Rigor::Configuration::DEFAULTS.merge("paths" => ["lib"]).merge(extra_config))
  end

  def write(files)
    FileUtils.mkdir_p("lib")
    files.each { |name, text| File.write(File.join("lib", name), text) }
  end

  def cold
    guarded_run(Rigor::Analysis::Runner.new(configuration: config, cache_store: nil)).diagnostics
  end

  def sorted(diagnostics) = diagnostics.map { |d| [d.path, d.line, d.column, d.rule, d.message] }.sort
  def basenames(paths) = paths.map { |path| File.basename(path) }.sort

  def tree(pre_resolving_line: true, media: "class Media < Base; end\n")
    { "base.rb" => "class Root; end\nclass Base < Root\n  def fail_with(m) = raise(m)\nend\n",
      "media.rb" => media,
      "util.rb" => "class Util\n  def check(v)\n    Media.new.fail_with(\"no\") unless v\n    v\n  end\nend\n",
      "a_caller.rb" => "#{'Media.new.fail_with("warm") if ENV["Z"]' if pre_resolving_line}\n" \
                       "Util.new.check([1, nil].sample).succ\n",
      "b_caller.rb" => "r = Util.new.check([1, nil].sample)\nr.succ\n" }
  end

  def recheck_after_body_edit(files)
    write(files)
    session = Rigor::Analysis::IncrementalSession.new(configuration: config)
    guarded_baseline(session)
    write("base.rb" => "class Root; end\nclass Base < Root\n  def fail_with(m) = nil\nend\n")
    recheck = guarded_recheck(session)
    [recheck, cold]
  end

  it "re-checks a file served by the return memo when the definer its entry hit a memo for changes" do
    recheck, fresh = recheck_after_body_edit(tree)

    expect(sorted(fresh).map { |row| [File.basename(row[0]), row[1], row[3]] })
      .to include(["b_caller.rb", 2, "call.possible-nil-receiver"])
    expect(sorted(recheck.diagnostics)).to eq(sorted(fresh))
    expect(basenames(recheck.affected)).to include("a_caller.rb", "b_caller.rb")
  end

  it "re-checks it without the pre-resolving line (the control: the memo misses inside the window)" do
    recheck, fresh = recheck_after_body_edit(tree(pre_resolving_line: false))

    expect(sorted(recheck.diagnostics)).to eq(sorted(fresh))
    expect(basenames(recheck.affected)).to include("a_caller.rb", "b_caller.rb")
  end

  # The `pre_eval:` pre-pass types `boot.rb`'s constant with nothing recording, computing `Util#check`'s return
  # before any file is analysed. It used to store that return in the run-wide memo with no read set, and the
  # analysed files were served it without its edges. It now types in a return-memo bucket of its own, so a file
  # analysed afterwards computes the entry in a window. `SIZE` is 1 whatever `Util#check` returns, so no other
  # channel re-checks `b_caller.rb`.
  context "when a `pre_eval:` file computes the entry first" do
    let(:extra_config) { { "pre_eval" => ["lib/boot.rb"] } }

    it "re-checks a file that reached the entry under a recording" do
      boot = { "boot.rb" => "SIZE = [Util.new.check([1, nil].sample)].size\n" }
      recheck, fresh = recheck_after_body_edit(tree(pre_resolving_line: false).merge(boot))

      expect(sorted(fresh).map { |row| [File.basename(row[0]), row[1], row[3]] })
        .to include(["b_caller.rb", 2, "call.possible-nil-receiver"])
      expect(sorted(recheck.diagnostics)).to eq(sorted(fresh))
      expect(basenames(recheck.affected)).to include("a_caller.rb", "b_caller.rb")
    end

    # `boot.rb` asks `Util#lim` before `B` is published, so the pre-pass computes the return without `B`'s type; an
    # analysed file computes it with `B` an Integer. A run that records (`--incremental`) and one that does not
    # (`--no-cache`) must both answer what the analysed file computes.
    it "answers the analysed files' return in a run that records and in one that does not" do
      write("builder.rb" => "class Builder\n  def self.limit = 5\nend\n",
            "util.rb" => "class Util\n  def lim = B\nend\n",
            "boot.rb" => "A = Util.new.lim\nB = Builder.limit\n",
            "consumer.rb" => "x = Util.new.lim\nx.ctl\n")
      recorded = guarded_baseline(Rigor::Analysis::IncrementalSession.new(configuration: config))

      expect(sorted(cold).map { |row| [File.basename(row[0]), row[1], row[3]] })
        .to include(["consumer.rb", 2, "call.undefined-method"])
      expect(sorted(recorded)).to eq(sorted(cold))
    end
  end
end
