# frozen_string_literal: true

require_relative "../cache/file_digest"
require_relative "../inference/def_node_resolver"
require_relative "../run_scoped_slots"

module Rigor
  module LanguageServer
    # Issue #3493 — the run scope one editor request types in. `Analysis::Runner#run` installs a
    # {Cache::FileDigest} run and a {Inference::DefNodeResolver} run around its analysis; a position request types a
    # buffer through the same seeded scope and `ScopeIndexer` chain, so it installs the same two, and releases the
    # calling thread's run-scoped slots ({RunScopedSlots}) when it ends.
    #
    # Inside the scope each file a discovery handle names is parsed once per request, where outside it every
    # resolution re-parsed its file. The scope is per request: nothing it memoises outlives the request, so a
    # file edited on disk between two requests is read again by the next one, and no parse is reused across
    # buffer versions.
    module RequestScope
      # Runs the block inside a fresh request scope and returns its value. `configuration` (nil for a server built
      # without a project context) selects the digest validation mode as it does for `rigor check`.
      def self.run(configuration, &)
        strict = configuration.nil? ? false : configuration.cache_validation_strict?
        Cache::FileDigest.with_run(strict: strict) do
          Inference::DefNodeResolver.with_run(&)
        end
      ensure
        RunScopedSlots.release
      end
    end
  end
end
