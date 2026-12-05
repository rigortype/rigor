# frozen_string_literal: true

module Rigor
  class Scope
    class ResolutionChain
      # Issue #3581 — the `:class_mixed` mark every chain carries while some `include` or `prepend` outside a hook, on a
      # receiver that is no constant and no lexical `self` (`k = Page; k.prepend(Loud)`), mixes a module the project
      # declares into a class or module no table names ({DiscoveryIndex::ENVELOPE_CLASS_MIXED_MARK}). The call may have
      # put the module ahead of any chain's own definers, so the mark lists each such module, rooted (`"::Loud"`), and
      # {Relevance} discharges it for a name only when none of their closures can answer it: a read of `greet` that
      # `Loud` defines declines on every chain, a read of any other name stands. A marked name the project does not
      # declare as a module (a class, or a library's constant) is not listed: a class cannot be mixed in, and the mark
      # is the project's own modules' to place.
      #
      # It is not an order mark ({HOOK_MARK_KINDS}): a reader that does not decline keeps the chain's order. The
      # candidate-set read (the declining {ResolutionChain#settle}) and the class-side typing read ({.open?})
      # narrow it per name.
      module ClassMixed
        KIND = :class_mixed
        # The dependency key a read files ({ResolutionChain#record_beyond}) and `IncrementalSession#mark_affected` fires
        # when the project's set of marked modules moves.
        KEY = "<class-mixed>"

        module_function

        # A linearisation (`Builder#lin_for`'s `[entries, starts, classes, forks, marks, retro_ok]`) with the {.mark}
        # among its marks.
        def marked(lin, discovery, bucket)
          mixed = mark(discovery, bucket)
          return lin if mixed.nil?

          lin.dup.tap { |copy| copy[4] = (copy[4] | [mixed]).freeze }
        end

        # The `:class_mixed` {Mark}, one per discovery index and flavor, or nil when no module is listed. The mark names
        # no node: its names are rooted, so they resolve from anywhere.
        def mark(discovery, bucket)
          bucket.fetch(:class_mixed) do
            listed = listed_modules(discovery)
            bucket[:class_mixed] =
              listed.empty? ? nil : Mark.new(node: nil, kind: KIND, listed: listed, multi_file: false)
          end
        end

        # Whether the `:class_mixed` mark on `chain` is not discharged for `name`: a reader that walks the chain itself
        # rather than settling it (the class-side typing read, `CallLadder::ProjectSingleton`) asks this. It files
        # {KEY}, whichever way it answers.
        def open?(scope, chain, name)
          Analysis::DependencyRecorder.read_name(:mark, KEY) if Analysis::DependencyRecorder.active?
          mark = chain.class_mixed_mark
          !mark.nil? && !Relevance.discharged?(scope, chain, mark, name)
        end

        # The rooted names of the marked modules the project declares, sorted. `Hash#each` with two block parameters
        # yields no pair array, which an `Enumerable` method over the table would allocate per entry, per bucket.
        def listed_modules(discovery)
          mixed = DiscoveryIndex::ENVELOPE_CLASS_MIXED_MARK
          declared = DiscoveryIndex::ENVELOPE_MODULE_MARK
          listed = []
          discovery.discovered_parameter_envelopes.each do |owner, bucket|
            listed << "::#{owner}" if bucket.key?(mixed) && bucket.key?(declared)
          end
          listed.sort!.freeze
        end
      end
    end
  end
end
