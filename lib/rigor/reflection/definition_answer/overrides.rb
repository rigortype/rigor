# frozen_string_literal: true

module Rigor
  module Reflection
    module DefinitionAnswer
      # #143 S4 (issue #3564) — the definers that stand ahead of a candidate set's own: a class macro that names the
      # method on an entry ahead of the first hit, and, for a receiver whose class is only its static class, the
      # definers a project subclass or includer puts ahead of that class. Falsifier F-11 found both on Redmine's
      # explicit receivers: `alias_attribute :name, :lastname` in `Group` ahead of `Principal#name`, and
      # `IssueQuery#build_from_params` over `Query#build_from_params` for a receiver typed `Query`.
      module Overrides
        OPAQUE = Source::ParameterEnvelope::OPAQUE
        REMOVED = Scope::DiscoveryIndex::ENVELOPE_REMOVED_KIND
        private_constant :OPAQUE, :REMOVED

        module_function

        # Whether a project entry of `chain` ahead of index `stop` names the method in a call no table reads as a
        # definer (a class macro with a literal name: `delegate :name`, `alias_attribute :name, :other`): it files
        # an opaque envelope for the name and no `def` or existence row, and Ruby may call what it defines.
        def macro_ahead?(chain, stop, name, scope)
          chain.entries.first(stop).any? do |entry|
            !entry.external? && macro_named?(scope, entry, name)
          end
        end

        # The definers a project class or module whose `side` chain holds `class_name` puts ahead of it for `name`,
        # as {SymbolId}s, or the refusal reason where one of them may answer from outside the tables: an external
        # entry that may define the name, or a class macro that names it.
        def descendants(class_name, name, side, scope)
          found = []
          scope.discovered_classes.each_key do |owner|
            next if owner == class_name

            ahead = ahead_of(Scope::ResolutionChain.for(scope, owner, side, :methods), class_name, side, scope)
            ahead.each do |entry|
              reason = standing(entry, name, scope)
              return reason if reason.is_a?(Symbol)

              found << SymbolId.new(owner: entry.name, name: name, side: entry.side) if reason
            end
          end
          found.uniq.freeze
        end

        # The entries of `chain` ahead of `class_name`'s own on `side`, none where the chain does not hold it. The
        # chain holds a class the project does not declare, or declares with no body, as an external entry.
        def ahead_of(chain, class_name, side, scope)
          at = chain.entries.index { |entry| entry.side == side && names?(entry, class_name, scope) }
          at ? chain.entries.first(at) : []
        end

        def names?(entry, class_name, scope)
          return entry.name == class_name unless entry.external?

          entry.candidates.include?(class_name) || entry.declared_name(scope) == class_name
        end

        # What an entry ahead of the class says of `name`: true where it records it, nil where it does not, or the
        # refusal reason where it may define it out of the tables' sight.
        def standing(entry, name, scope)
          if entry.external?
            relevance = Scope::ResolutionChain::Relevance
            return nil if relevance.external_lacks_on?(scope, entry.candidates, entry.side, name)

            known = entry.candidates.any? { |candidate| Reflection.rbs_class_known?(candidate, scope: scope) }
            return known ? :rbs_site_unavailable : :external_unknown
          end
          return true if Inference::DefinerCandidates.records?(scope, entry, name)

          :site_unrecoverable if macro_named?(scope, entry, name)
        end

        # The test `Inference::DefinerCandidates` reads for the `dynamic_surface` taint (`unrecorded_name?`): an
        # entry that removes the name or records it answers for itself. Ahead of the first hit an entry records the
        # name only as a singleton-side copy the walk passes over, so the second test is that one's.
        def macro_named?(scope, entry, name)
          bucket = scope.parameter_envelopes_of(entry.name)
          return false if bucket.key?([REMOVED, name]) || Inference::DefinerCandidates.records?(scope, entry, name)

          bucket[[:instance, name]] == OPAQUE || bucket[[:singleton, name]] == OPAQUE
        end

        private_class_method :ahead_of, :names?, :standing, :macro_named?
      end
    end
  end
end
