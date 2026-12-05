#!/usr/bin/env ruby
# frozen_string_literal: true

# ADR-50 WD4 — perf-regression benchmark for `make bench-perf` / the release gate.
#
# Runs THIS checkout's `rigor check` in-process over one or more targets of a frozen corpus, measures wall time, total
# allocated objects, and peak RSS (Linux only), then gates against a committed baseline within a tunable tolerance
# band (bench/thresholds.yml).
#
# First run (baseline uncalibrated): writes a SUGGESTED baseline to a `.updated.json` sibling and passes — the same
# calibrate-on-first-run pattern as tool/oss_sweep_compare.rb. The committed baseline is never overwritten implicitly;
# commit a CI-measured baseline to activate the gate.
#
# ## Corpus: the previous release's tree (#1507)
#
# The analysed tree is not this checkout but the revision `bench/baseline.json` names as `corpus`, a release tag.
# Rigor's own `lib` grows with every pull request (ADR-50 WD4 records by how much), so a band on this checkout's `lib`
# mixes corpus growth with engine cost at any width. On a frozen tree the delta is the engine's alone, which is what
# makes a tight band and a refresh after every improvement meaningful. At a cut the gate measures the release
# candidate's engine over the previous release's tree; after tagging, the corpus advances to the new tag and the
# baseline is recalibrated on it.
#
# The method is `tool/engine_alloc_ab.rb`'s, and so is the code that unpacks the tree: `git archive` the revision into
# a scratch directory, start each child in the repository root so Bundler resolves this checkout's bundle, then
# change into the corpus (config discovery is cwd-based) and run the engine there. The fidelity limits are in
# `bench/README.md` ("The corpus"): no gem-shipped `sig/` loads, the core RBS comes from the running bundle and Ruby,
# and a user-global `BUNDLE_PATH` can still reach the run. A revision this clone lacks, a target the corpus lacks, a
# `rigor check` exit other than 0 or 1, unparseable output, and a Rigor file loaded from anywhere but this checkout's
# `lib` all abort: a gate that measured a partial run, or the corpus's own old engine, would read as an improvement.
#
# ## Configuration: the corpus's gates file when it has one
#
# From v0.4.9 the corpus's `.rigor.dist.yml` turns `parameter_inference` on (#3353), which #3324 measured at about
# three times the cost. The series before it was measured with the key off, so a corpus that ships `.rigor.gates.yml`
# (the same configuration with the key off, the file `make coverage` reads) is run with `--config .rigor.gates.yml`.
# A corpus without one keeps cwd-based discovery, as every corpus before v0.4.9 did. Effect collection is on by
# default from v0.5.0 (#409), so when the chosen configuration writes no `effects:` key the run uses a generated
# `.rigor.effects-off.yml` that includes it and writes `effects: false`: every corpus up to v0.4.9 was calibrated
# with collection off. The run prints which it used, and the suggested baseline records it as `"config"`.
#
# ## Sampling: every rep is a FRESH PROCESS (#987)
#
# `make bench-perf` is still ONE command. This process spawns itself — `ruby tool/bench.rb --measure TARGET
# --corpus-dir DIR` — once per rep, and each child does exactly what the whole script used to do: one in-process
# `Rigor::CLI` run over one target, printing its metrics as a single JSON object on stdout. The parent unpacks the
# corpus once, reduces the reps and gates. `--no-cache` writes nothing into the corpus, so every rep reads the same
# tree.
#
# A rep cannot be a second loop inside one process, for two independent reasons:
#
#   * `peak_rss_kb` is `/proc/self/status`'s `VmHWM`, a per-process HIGH-WATER mark. A second in-process run can
#     never report a lower number than the first, so in-process reps do not sample RSS at all — they report the
#     running maximum, which is the one statistic repetition was supposed to defend against.
#   * the committed baseline is a COLD run. Wall time in a warm process (parsed sources cached, RBS environment
#     built, YJIT possibly already enabled mid-flight by `Runtime::Jit.enable_after`) is not comparable with it, so
#     a warm rep's "lower" wall is a different measurement, not a quieter one.
#
# Spawning also keeps the gate's YJIT handling untouched: the child inherits the environment
# (`RIGOR_DISABLE_YJIT`, `RUBY_YJIT_ENABLE`, `RUBYOPT`, `BUNDLE_GEMFILE`), so it decides about YJIT exactly as the
# single-run gate did, and each rep pays the same deferred-enable deadline from zero.
#
# ## Reduction: lower-of-N on the noisy axes only
#
# `wall_s` and `peak_rss_kb` take the LOWER of the reps. Host interference on a shared runner can only ever ADD
# time and resident pages, so the minimum is the sample least contaminated by the runner — and #987 measured ±7%
# spread on `peak_rss_kb` against a +10% band, i.e. noise nearly as wide as the gate itself.
#
# `allocations` and `diagnostics` stay SINGLE-SAMPLE (the first rep). Allocations are deterministic to a few hundred
# objects and diagnostics are a count of a deterministic analysis; reducing them would buy nothing and would hide
# a real nondeterminism behind a min().
#
# Usage:
#   ruby tool/bench.rb [--target PATH ...] [--reps N] \
#     [--baseline PATH] [--thresholds PATH] [--write-baseline PATH]
#   ruby tool/bench.rb --measure PATH --corpus-dir DIR [--config FILE]   # internal: one rep, JSON on stdout

require "json"
require "open3"
require "optparse"
require "rbconfig"
require "stringio"
require "tmpdir"
require "yaml"

# The A/B's tree unpacking and completed-run checks. Requiring it defines {EngineAllocAB} without running anything
# (the `$PROGRAM_NAME` guard at its bottom).
require_relative "engine_alloc_ab"

# Namespaced so the reducer can be unit-tested (`spec/tool/bench_sampling_spec.rb` requires this file; the
# `$PROGRAM_NAME` guard at the bottom is what keeps requiring it from running a benchmark).
module Bench
  ROOT = File.expand_path("..", __dir__)

  # Reps per target. Two is the cheapest number that can defend against a single contaminated sample; the gate job
  # pays one extra cold analysis per target for it.
  DEFAULT_REPS = 2

  # The noisy axes — reduced by `min` across the reps. See the header for why "lower" is the right reducer here
  # rather than a median (interference is one-sided).
  LOWER_OF_REPS = %w[wall_s peak_rss_kb].freeze

  # The deterministic axes — taken from the first rep, unreduced.
  SINGLE_SAMPLE = %w[allocations diagnostics].freeze

  # A one-sided gate loses its teeth silently. The band is a percentage OF THE BASELINE, so a real improvement that
  # is never folded back in leaves the ceiling anchored at the old cost: after `lib` allocations fell 32.40M →
  # 23.52M (a `sig/` correctness fix removed a whole `stub_missing_referenced_types` pass), the +5% band still
  # permitted 34.02M — +44% over the real cost, and no run said so. This notice is the counterweight. It never
  # fails the build: an improvement is not a regression, and the only action it asks for is a reviewed baseline
  # commit.
  #
  # Allocations only, deliberately. It is the deterministic signal (`thresholds.yml`); wall and RSS drift with
  # runner noise, and a staleness notice that fires on noise is one people learn to scroll past — the same
  # false-positive cost the analyzer's own rules are held to.
  STALENESS_METRIC = "allocations"

  # The band when `thresholds.yml` or one of its keys is missing. It mirrors the committed values, so a deleted key
  # cannot silently loosen the gate.
  DEFAULT_BAND = { "wall_pct" => 20.0, "allocations_pct" => 2.0, "rss_pct" => 10.0, "stale_pct" => 1.0 }.freeze

  # The engine under measurement. The corpus holds a complete older `lib/rigor`, so a load that resolved there would
  # measure the old engine and still print plausible numbers.
  CHECKOUT_CLI = File.join(ROOT, "lib", "rigor", "cli.rb")

  # The corpus's key-off configuration (see "Configuration" in the header), relative to the corpus root.
  GATES_CONFIG = EngineAllocAB::GATES_CONFIG

  # What the suggested baseline and the output say when the corpus has no gates file.
  DEFAULT_DISCOVERY = EngineAllocAB.config_label(nil)

  module_function

  # Peak RSS is read from /proc on Linux (the CI runner, which is the authoritative measurement host). On macOS /
  # other hosts there is no /proc/self/status, so RSS is reported nil and the gate skips it — local
  # `make bench-perf` still measures wall + allocations, which are portable.
  def peak_rss_kb
    status = "/proc/self/status"
    return nil unless File.readable?(status)

    File.read(status)[/VmHWM:\s+(\d+)\s+kB/, 1]&.to_i
  end

  # ONE rep, in THIS process. Only ever called in a `--measure` child, so the process it measures has done nothing
  # else first. The child starts in the repository root (Bundler has resolved by now) and runs inside the corpus.
  def measure(target, corpus_dir, config = nil)
    $LOAD_PATH.unshift(File.join(ROOT, "lib")) unless $LOAD_PATH.include?(File.join(ROOT, "lib"))
    require "rigor/cli"

    out = StringIO.new
    err = StringIO.new
    Dir.chdir(corpus_dir) do
      GC.start
      before = GC.stat(:total_allocated_objects)
      t0 = Process.clock_gettime(Process::CLOCK_MONOTONIC)
      status = EngineAllocAB.run_check(target, out, err, config: config)
      wall = Process.clock_gettime(Process::CLOCK_MONOTONIC) - t0
      allocated = GC.stat(:total_allocated_objects) - before
      diagnostics = EngineAllocAB.diagnostic_count(out.string)
      assert_completed(status, diagnostics, err.string)
      assert_engine_loads(corpus_dir)
      {
        "wall_s" => wall.round(3),
        "allocations" => allocated,
        "peak_rss_kb" => peak_rss_kb,
        "diagnostics" => diagnostics
      }
    end
  end

  # A run that did not complete (a usage error is 64, an internal error 70) or whose output does not parse measured
  # something other than the corpus's analysis, and its smaller numbers would pass the gate.
  def assert_completed(status, diagnostics, stderr)
    return if EngineAllocAB::COMPLETED_EXITS.include?(status) && diagnostics

    abort("rigor check exited #{status.inspect} with #{diagnostics.nil? ? 'unparseable' : 'parseable'} " \
          "output:\n#{stderr}")
  end

  # Every Rigor file the run loaded came from this checkout: `rigor/cli` from `ROOT/lib`, and nothing from the corpus.
  def assert_engine_loads(corpus_dir, features = $LOADED_FEATURES)
    from_corpus = features.select { |feature| feature.start_with?(File.join(corpus_dir, "")) }
    unless from_corpus.empty?
      abort("loaded from the corpus instead of this checkout:\n#{from_corpus.first(5).join("\n")}")
    end

    cli = features.grep(%r{/rigor/cli\.rb\z}).first
    abort("rigor/cli loaded from #{cli.inspect}, not #{CHECKOUT_CLI}") unless cli && same_file?(cli, CHECKOUT_CLI)
  end

  def same_file?(path, other)
    File.realpath(path) == File.realpath(other)
  rescue SystemCallError
    false
  end

  # Collapse the reps into the single metric hash the gate and the suggested baseline both consume — the shape is
  # exactly what one rep returns, so nothing downstream learns that sampling happened.
  #
  # A metric that is nil in every rep (peak RSS off Linux) stays nil, which is what makes the gate skip it; a
  # metric nil in SOME reps reduces over the reps that have it rather than poisoning the result.
  def reduce_samples(samples)
    raise ArgumentError, "no samples to reduce" if samples.nil? || samples.empty?

    reduced = samples.first.dup
    LOWER_OF_REPS.each do |metric|
      values = samples.filter_map { |sample| sample[metric] }
      reduced[metric] = values.empty? ? nil : values.min
    end
    reduced
  end

  # The child's output and exit status. Its own method so the failure paths below are reachable from a spec without
  # spawning anything. The child starts in the repository root so Bundler resolves this checkout's bundle.
  def popen_rep(cmd)
    raw = IO.popen(cmd, chdir: ROOT, &:read)
    [raw, $?]
  end

  # One rep = one fresh child of this script. Anything short of a clean, parseable rep aborts: a gate that silently
  # falls back to fewer samples than it claims is worse than one that stops.
  #
  # `status.inspect` rather than `exitstatus`, because a child killed by a signal (the OOM killer is the realistic
  # case for a benchmark) has a nil exit status and would otherwise print "exited nil".
  def measure_in_fresh_process(target, corpus_dir, config = nil)
    cmd = [RbConfig.ruby, File.expand_path(__FILE__), "--measure", target, "--corpus-dir", corpus_dir]
    cmd += ["--config", config] if config
    raw, status = popen_rep(cmd)
    abort("bench rep for #{target} failed (#{status.inspect}) — no sample to reduce") unless status&.success?

    begin
      JSON.parse(raw)
    rescue JSON::ParserError
      abort("bench rep for #{target} produced unparseable output: #{raw.inspect}")
    end
  end

  # Each rep's own numbers go to stderr before they are reduced. Without them a reader sees only the reduced value
  # and cannot tell a quiet host from a wide spread — which is the exact question #987 was opened to answer.
  def run_reps(target, reps, corpus_dir, config = nil)
    files = ruby_files(corpus_dir, target)
    abort("the corpus has no Ruby files under #{target}; nothing to measure") if files.zero?

    warn "Target #{target}: #{files} Ruby files in the corpus"
    (1..reps).map do |rep|
      warn "Benchmarking: rigor check #{target} (rep #{rep}/#{reps}, fresh process)"
      sample = measure_in_fresh_process(target, corpus_dir, config)
      warn format("  rep %d: wall_s=%s allocations=%s peak_rss_kb=%s diagnostics=%s",
                  rep, sample["wall_s"], sample["allocations"], sample["peak_rss_kb"].inspect, sample["diagnostics"])
      sample
    end
  end

  # The zero-work guard (`docs/agents/measurement.md`): a target the corpus lacks, or one with no Ruby in it, would
  # finish fast and read as a large improvement.
  def ruby_files(corpus_dir, target)
    path = File.join(corpus_dir, target)
    File.file?(path) ? 1 : Dir.glob("**/*.rb", base: path).size
  end

  # `.rigor.gates.yml` when the corpus ships one, else nil (cwd-based discovery), with `effects: false` pinned when the
  # corpus's configuration says nothing about effects (#409). See "Configuration" in the header. The per-PR A/B's
  # rule (`EngineAllocAB.measured_config`), so the two series read one configuration.
  def corpus_config(corpus_dir) = EngineAllocAB.measured_config(corpus_dir)

  # The committed baseline, read BEFORE measuring: it names the corpus. Unreadable used to mean "uncalibrated, pass";
  # now it would mean "measure some other tree", so it stops instead.
  def load_baseline(path)
    JSON.parse(File.read(path, encoding: "UTF-8"))
  rescue SystemCallError, JSON::ParserError => e
    abort("cannot read the perf baseline #{path}: #{e.message}")
  end

  # The corpus revision the baseline was measured on. There is no fallback to this checkout's tree: that is the
  # growing corpus the gate moved away from, and a silent fallback would compare two different trees.
  def corpus_revision(baseline, path)
    revision = baseline["corpus"]
    return revision if revision.is_a?(String) && !revision.strip.empty?

    abort("#{path} names no corpus revision; set \"corpus\" to the release tag the baseline was measured on")
  end

  # The commit the revision names, or an abort that says why. A tag missing from a shallow CI checkout is the
  # realistic failure, so the message names the fix.
  def resolve_corpus(revision)
    out, status = Open3.capture2("git", "-C", ROOT, "rev-parse", "--verify", "--quiet", "#{revision}^{commit}")
    return out.strip if status.success?

    abort("corpus revision #{revision.inspect} is not a commit in this clone; fetch it " \
          "(a CI checkout needs `fetch-depth: 0` to see tags)")
  end

  # The corpus unpacked into a scratch directory for the duration of the block. The directory is realpath'd so the
  # engine sees one spelling of it (macOS `/tmp` is `/private/tmp`).
  def with_corpus(revision)
    commit = resolve_corpus(revision)
    Dir.mktmpdir("rigor-bench-corpus") do |scratch|
      corpus_dir = File.join(File.realpath(scratch), "corpus")
      EngineAllocAB.materialise(commit, corpus_dir)
      warn "Corpus: #{revision} (#{commit[0, 12]}), unpacked to #{corpus_dir}"
      yield corpus_dir
    end
  end

  # The band keys of `thresholds.yml`, as Floats so a `1.5` is not truncated. Other keys (the per-PR A/B's) are
  # ignored; a band key that is not a number stops the run.
  def load_thresholds(path)
    band = DEFAULT_BAND.dup
    return band unless File.readable?(path)

    (YAML.safe_load_file(path) || {}).each do |key, value|
      next unless band.key?(key)

      band[key] = Float(value)
    rescue ArgumentError, TypeError
      abort("#{path}: #{key} is not a number (#{value.inspect})")
    end
    band
  end

  # `2.0` prints as `2`, `1.5` as `1.5`.
  def pct_label(pct) = format("%g", pct)

  # The notice text, or nil when the metric is not the deterministic one or the drop is inside `stale_pct`.
  # `headroom` is what actually matters to a reader: how far the current cost could grow before the unrefreshed
  # band notices.
  def staleness_notice(target, metric, now_value, base_value, pct, limit, stale_pct)
    return nil unless metric == STALENESS_METRIC
    return nil unless now_value < base_value * (1 - (stale_pct / 100.0))

    drop = ((1 - (now_value.to_f / base_value)) * 100).round(1)
    headroom = (((limit / now_value.to_f) - 1) * 100).round
    "STALE #{target} #{metric}: #{now_value} is #{drop}% below baseline #{base_value}; " \
      "the +#{pct_label(pct)}% band still permits #{limit.round} (+#{headroom}% over the real cost)"
  end

  def parse_options(argv)
    options = {
      targets: [],
      baseline: File.join(ROOT, "bench", "baseline.json"),
      thresholds: File.join(ROOT, "bench", "thresholds.yml"),
      write: nil,
      reps: DEFAULT_REPS,
      measure: nil,
      corpus_dir: nil,
      config: nil
    }
    OptionParser.new do |o|
      o.on("--target PATH") { |v| options[:targets] << v }
      o.on("--baseline PATH") { |v| options[:baseline] = v }
      o.on("--thresholds PATH") { |v| options[:thresholds] = v }
      o.on("--write-baseline PATH") { |v| options[:write] = v }
      o.on("--reps N", Integer) { |v| options[:reps] = v }
      o.on("--measure PATH") { |v| options[:measure] = v }
      o.on("--corpus-dir DIR") { |v| options[:corpus_dir] = v }
      o.on("--config FILE") { |v| options[:config] = v }
    end.parse!(argv)
    options[:targets] = ["lib"] if options[:targets].empty?
    raise ArgumentError, "--reps must be >= 1" if options[:reps] < 1
    raise ArgumentError, "--measure needs --corpus-dir" if options[:measure] && !options[:corpus_dir]

    options
  end

  def main(argv)
    options =
      begin
        parse_options(argv)
      rescue ArgumentError => e
        abort(e.message)
      end

    # Child mode: one rep, one JSON object on stdout, no gating. Nothing else may be printed to stdout here.
    if options[:measure]
      puts JSON.generate(measure(options[:measure], options[:corpus_dir], options[:config]))
      exit 0
    end

    baseline = load_baseline(options[:baseline])
    corpus = corpus_revision(baseline, options[:baseline])
    results = with_corpus(corpus) do |corpus_dir|
      config = corpus_config(corpus_dir)
      options[:config] = config
      options[:config_record] = EngineAllocAB.stable_config_label(corpus_dir, config)
      warn "Config: #{config_label(config)}"
      options[:targets].to_h do |target|
        [target, reduce_samples(run_reps(target, options[:reps], corpus_dir, config))]
      end
    end

    gate(results, baseline, corpus, options)
  end

  def config_label(config) = EngineAllocAB.config_label(config)

  def gate(results, baseline, corpus, options)
    band = load_thresholds(options[:thresholds])

    # The suggestion sibling is written on EVERY run, not only an uncalibrated one. `bench/baseline.json`'s own
    # refresh instructions say to trigger release-gate.yml and commit the uploaded artifact's targets — and that
    # produced nothing whenever the baseline was calibrated, i.e. in the only state a refresh is ever wanted, with
    # the workflow's `if-no-files-found: ignore` swallowing the gap. Writing it unconditionally is what makes the
    # documented procedure work; the file is gitignored, so a local run still never touches the committed baseline.
    # It names the corpus it measured, so committing it cannot pair one tree's numbers with another tree's name.
    suggested = {
      "calibrated" => true,
      "calibrated_at" => Time.now.utc.strftime("%Y-%m-%dT%H:%M:%SZ"),
      "corpus" => corpus,
      # #409 — a stable description, never the generated `.rigor.effects-off.yml` path.
      "config" => options[:config_record] || options[:config] || DEFAULT_DISCOVERY,
      "reps" => options[:reps],
      "targets" => results
    }
    out_path = options[:write] || "#{options[:baseline].sub(/\.json\z/, '')}.updated.json"
    File.write(out_path, "#{JSON.pretty_generate(suggested)}\n")

    unless baseline["calibrated"]
      puts "First run — baseline uncalibrated; suggested baseline for corpus #{corpus} written to #{out_path}:"
      puts JSON.pretty_generate(results)
      puts "(Commit a CI-measured baseline as bench/baseline.json to activate the gate.)"
      exit 0
    end

    regressions = []
    stale = []
    results.each do |target, now|
      base = baseline.dig("targets", target)
      unless base
        warn "No baseline for target #{target} — skipping (recalibrate to add it)."
        next
      end

      {
        "wall_s" => band["wall_pct"],
        "allocations" => band["allocations_pct"],
        "peak_rss_kb" => band["rss_pct"]
      }.each do |metric, pct|
        b = base[metric]
        n = now[metric]
        next if b.nil? || n.nil? || b.zero?

        limit = b * (1 + (pct / 100.0))
        if n > limit
          delta = (((n.to_f / b) - 1) * 100).round(1)
          regressions << "FAIL #{target} #{metric}: #{n} > #{limit.round} " \
                         "(+#{delta}% vs baseline #{b}, band +#{pct_label(pct)}%)"
        else
          puts "OK   #{target} #{metric}: #{n} ≤ #{limit.round} (baseline #{b})"
          notice = staleness_notice(target, metric, n, b, pct, limit, band["stale_pct"])
          stale << notice if notice
        end
      end
    end

    unless stale.empty?
      warn "Perf-benchmark baseline looks stale:"
      stale.each { |s| warn "  #{s}" }
      warn "  Recalibrate from a Linux CI run: commit #{out_path}'s targets as #{options[:baseline]}."
    end

    if regressions.empty?
      puts "All perf-benchmark checks passed (corpus #{corpus}, #{config_label(options[:config])})."
      exit 0
    else
      warn "Perf-benchmark regressions detected (corpus #{corpus}, #{config_label(options[:config])}):"
      regressions.each { |r| warn "  #{r}" }
      exit 1
    end
  end
end

Bench.main(ARGV) if File.expand_path($PROGRAM_NAME) == File.expand_path(__FILE__)
