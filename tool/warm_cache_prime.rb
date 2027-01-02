#!/usr/bin/env ruby
# frozen_string_literal: true

# Primes the analysis cache's `rbs.environment` slot for `rigor check <PATH...>`, without analysing anything.
#
# CI's warm self-check arm (`Self-check (warm)`, issue #427) must meet one condition: `rbs.environment` restored
# across a process boundary and a real analysis on top of it. When the analysis-cache restore misses (every PR that
# touches `lib/`), the arm used to prime with a whole `rigor check lib`, about six minutes, then drop the whole-run
# slot it had just written and analyse a second time. The slot the warm arm needs is the environment alone, and
# building it is seconds: this script runs the same project pre-passes and environment build that `Runner` runs for
# the target paths, into the configured cache store, so the measured run that follows serves `rbs.environment` from
# cache (`tool/warm_cache_assertion.rb` holds the run to exactly that).
#
# Pass the exact path spelling the subsequent `rigor check` passes (e.g. `lib`): `plugin.source_rbs_synthesizer`
# and `virtual_rbs` record the path as expanded, so relative `lib` and absolute `$PWD/lib` produce different
# `rbs.environment` keys when any file carries inline RBS.
#
# Usage: bundle exec ruby tool/warm_cache_prime.rb [PATH...]   (default: the configuration's `paths:`)

$LOAD_PATH.unshift(File.expand_path("../lib", __dir__))
require "rigor"
require "rigor/analysis/runner"
require "rigor/cache/file_digest"
require "rigor/cache/store"
require "rigor/source/project_parse"

# Builds the runner's `rbs.environment` slot for `paths` in `configuration`'s cache store.
module WarmCachePrime
  PRODUCER = "rbs.environment"

  module_function

  def run(paths: nil, config_path: nil, out: $stdout)
    configuration = Rigor::Configuration.load(config_path)
    targets = paths && !paths.empty? ? paths : configuration.paths
    store = Rigor::Cache::Store.new(root: configuration.cache_path, max_bytes: configuration.cache_max_bytes)
    counts = prime(configuration, store, targets, out)
    out.puts("warm_cache_prime: #{PRODUCER} primed (#{counts[:hits]} hit(s), " \
             "#{counts[:misses]} miss(es), #{counts[:writes]} write(s))")
    0
  end

  # Wraps the build in the same run-scoped file-digest and target-ruby contexts `Runner#run` installs so
  # `plugin.source_rbs_synthesizer` keys match the subsequent `rigor check` instead of leaving orphan entries.
  def prime(configuration, store, targets, _out)
    Rigor::Cache::FileDigest.with_run(strict: configuration.cache_validation_strict?) do
      Rigor::Source::ProjectParse.with_target(configuration.target_ruby) do
        runner = Rigor::Analysis::Runner.new(configuration: configuration, cache_store: store)
        expansion = runner.send(:expand_paths, targets)
        files = expansion.fetch(:files)
        abort("warm_cache_prime: no Ruby files under #{targets.join(', ')}") if files.empty?

        runner.send(:run_project_pre_passes, expansion: expansion)
        runner.instance_variable_get(:@pool_coordinator).resolve_sequential_environment(source_files: files)
        store.evict!
        assert_primed!(store)
      end
    end
  end

  # Require every miss to have written to disk so a failed write masked by `@memo` cannot pass vacuously.
  def assert_primed!(store)
    counts = store.stats.dig(:by_producer, PRODUCER)
    return counts if counts && (counts[:hits] + counts[:writes]).positive? && counts[:writes] >= counts[:misses]

    abort("warm_cache_prime: #{PRODUCER} was not primed on disk (stats: #{store.stats.inspect})")
  end
end

exit WarmCachePrime.run(paths: ARGV) if $PROGRAM_NAME == __FILE__
