# frozen_string_literal: true

require_relative "incremental"

module Rigor
  module Analysis
    # Issue #3535 (ADR-134 slice F2) — the `pre_eval:` constant publication as a carried part of the incremental
    # snapshot: the publication the session's cached files were analysed under, and the diff that says which of
    # them a later run may no longer serve.
    #
    # A `pre_eval:` constant is typed under a project-seeded scope ({Inference::PreEvalConstants}), so
    # `LIMIT = Builder.limit` publishes whatever `Builder.limit` returns in the analysed tree. The snapshot
    # fingerprint digests the listed file's bytes, which an edit to `lib/builder.rb` does not move, and no
    # dependency edge runs from a reader of `LIMIT` to `lib/builder.rb`. So the publication itself is stored and
    # compared: `{qualified name => key}`, the key being the published type's {Cache::ValueDigest.exact_digest}
    # ({Runner#pre_eval_publication_keys}), nil for a type with none.
    #
    # The publication is typed inside a run, so the comparison is made after one ({#settle}). `keys` is nil when
    # the publication is unknown: a payload written without it, or a runner whose pre-pass never ran.
    class PreEvalPublication
      # The publication `runner` typed.
      def self.of(runner)
        new(runner.pre_eval_publication_keys)
      end

      attr_reader :keys

      def initialize(keys)
        @keys = keys
      end

      # Makes a narrowed run, and makes it again with a larger closure, until it serves no file that read a
      # constant whose published type moved. The block takes the closure and answers the run as
      # `[affected, analyze_set, runner, merged, reused]`, or nil when the files it served cannot be trusted for a
      # reason of the caller's. Each round takes at least one file out of the served set, so the rounds end.
      #
      # @param affected — the closure the first run analyses.
      # @param negative_dependents — `"kind:name"` => the files whose last analysis recorded that name edge.
      # @return the last run, or nil when the block answered nil or either publication is unknown while a file
      #   was served: no diff can be made, so nothing served is proven current.
      def settle(affected, negative_dependents)
        loop do
          run = yield(affected)
          return nil if run.nil?

          stale = stale_readers(run[2], run[4], negative_dependents)
          return nil if stale.nil?
          return run if stale.empty?

          # The termination guard is `& served.to_set` in {#stale_readers}: without it a moved name's readers stay
          # stale after they are analysed, and the rounds never end.
          affected = (run[0] | stale).freeze
        end
      end

      # The files in `served` whose cached rows read a constant that is not what it was when they were analysed: a
      # name whose key differs between this publication and the one `runner` typed, that either side lacks, or
      # whose type has no key (nil proves nothing, so equal non-nil keys are the only "unmoved"). A reader records
      # `constant:<last segment>` at every constant reference, resolved or not (issue #644), under the file being
      # analysed, so the readers are the negative dependents of that key. nil when either publication is unknown
      # and something was served.
      def stale_readers(runner, served, negative_dependents)
        return Set.new if served.empty?

        fresh = runner.pre_eval_publication_keys
        return nil if fresh.nil? || @keys.nil?

        moved = (fresh.keys | @keys.keys).reject { |name| !fresh[name].nil? && fresh[name] == @keys[name] }
        edges = moved.map { |name| "constant:#{name.split('::').last}" }
        Incremental.negative_closure(edges, negative_dependents) & served.to_set
      end
    end
  end
end
